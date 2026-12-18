//! Ephemeral `:memory:` Turso migration and SQL verification Effect (`SqlVerifier`).
//!
//! Validates a complete [`MigrationCatalog`] (applying `up`, optionally proving trailing
//! reversible migrations round-trip `plan_down -> down -> up`) and runs real
//! `sqlx::Executor::describe` on every declared [`SqlVerificationQuery`] against the live
//! Turso engine.

use crate::{
    MaintenanceGuard, MaintenanceProvider, MigrationCatalog, NativeFuture, Rollback, SqlError,
    SqlKernel, effect_try_future,
};
use effect::Effect;
use sqlx::{AssertSqlSafe, Executor, SqlSafeStr, TursoConnectOptions, TursoPoolOptions};
use std::borrow::Cow;
use std::sync::Arc;

/// One named SQL statement to verify against a migrated ephemeral `:memory:` Turso schema.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct SqlVerificationQuery {
    /// Human-readable query identifier reported in verification errors.
    pub name: Cow<'static, str>,
    /// SQL query text to describe against the migrated Turso database.
    pub sql: Cow<'static, str>,
    /// Optional exact positional parameter count required to match Turso `describe()`.
    pub expected_params: Option<usize>,
}

impl SqlVerificationQuery {
    /// Construct a verification query from static strings.
    #[must_use]
    pub const fn new(
        name: &'static str,
        sql: &'static str,
        expected_params: Option<usize>,
    ) -> Self {
        Self {
            name: Cow::Borrowed(name),
            sql: Cow::Borrowed(sql),
            expected_params,
        }
    }

    /// Construct a verification query from owned runtime strings (e.g., FFI bridge inputs).
    #[must_use]
    pub const fn owned(name: String, sql: String, expected_params: Option<usize>) -> Self {
        Self {
            name: Cow::Owned(name),
            sql: Cow::Owned(sql),
            expected_params,
        }
    }
}

/// Summary report emitted when [`SqlVerifier`] succeeds.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct SqlVerificationReport {
    /// Number of migrations applied from the verified catalog.
    pub migrations_applied: usize,
    /// `true` if trailing reversible migrations were verified through `plan_down -> down -> up`.
    pub reversibility_verified: bool,
    /// Number of SQL queries verified via `sqlx::Executor::describe`.
    pub queries_verified: usize,
}

/// Private exclusive maintenance guard for an isolated `:memory:` verification database.
struct EphemeralMaintenanceGuard;

impl MaintenanceGuard for EphemeralMaintenanceGuard {
    fn release(self: Box<Self>) -> NativeFuture<'static, ()> {
        Box::pin(async { Ok(()) })
    }
}

/// Private exclusive maintenance provider scoped strictly to an ephemeral `:memory:` database.
struct EphemeralMaintenanceProvider;

impl MaintenanceProvider for EphemeralMaintenanceProvider {
    fn acquire(&self, _kernel: SqlKernel) -> NativeFuture<'static, Box<dyn MaintenanceGuard>> {
        Box::pin(async {
            let guard: Box<dyn MaintenanceGuard> = Box::new(EphemeralMaintenanceGuard);
            Ok(guard)
        })
    }
}

/// Ephemeral `:memory:` Turso migration and query verifier.
pub struct SqlVerifier;

impl SqlVerifier {
    /// Apply `catalog` to a fresh ephemeral `:memory:` Turso database, optionally verify trailing
    /// reversible migrations (`plan_down -> down -> up`), and describe every query in `queries`.
    ///
    /// # Errors
    /// Returns [`SqlError`] on migration failure, reversibility mismatch, SQL syntax/schema error,
    /// or parameter-count mismatch.
    #[expect(
        clippy::result_large_err,
        reason = "retains full SqlError diagnostics without extra boxing"
    )]
    pub async fn verify_catalog_and_queries(
        catalog: MigrationCatalog,
        queries: &[SqlVerificationQuery],
        verify_reversibility: bool,
    ) -> Result<SqlVerificationReport, SqlError> {
        let trailing_reversible = catalog
            .steps()
            .iter()
            .rev()
            .take_while(|step| matches!(step.rollback, Rollback::Reversible(_)))
            .count();

        let options = TursoConnectOptions::new()
            .in_memory(true)
            .pragma("foreign_keys", Some("ON".to_owned()));
        let pool = TursoPoolOptions::new()
            .max_connections(1)
            .connect_with(options)
            .await
            .map_err(SqlError::Provider)?;

        let kernel = SqlKernel::new(pool.clone());
        let migrator = crate::sql! { migrator; kernel: kernel, catalog: catalog, }?
            .with_maintenance(Arc::new(EphemeralMaintenanceProvider));

        crate::sql! { migrate_initialize; migrator: &migrator, }.await?;
        let applied = crate::sql! { migrate_up; migrator: &migrator, }.await?;

        let reversibility_verified = if verify_reversibility && trailing_reversible > 0 {
            let _ = migrator
                .down(migrator.plan_down(trailing_reversible).await?)
                .await?;
            let _ = crate::sql! { migrate_up; migrator: &migrator, }.await?;
            true
        } else {
            false
        };
        drop(migrator);

        let mut conn = pool.acquire().await.map_err(SqlError::Provider)?;
        for query in queries {
            if query.sql.trim().is_empty() {
                return Err(SqlError::Configuration(format!(
                    "verification query `{}` has empty SQL",
                    query.name
                )));
            }
            let safe_sql = AssertSqlSafe(query.sql.clone().into_owned()).into_sql_str();
            let described = (&mut *conn)
                .describe(safe_sql)
                .await
                .map_err(SqlError::Provider)?;
            if let Some(expected) = query.expected_params {
                let actual = match &described.parameters {
                    Some(either::Either::Left(types)) => types.len(),
                    Some(either::Either::Right(count)) => *count,
                    None => 0,
                };
                if actual != expected {
                    return Err(SqlError::Configuration(format!(
                        "verification query `{}` expected {expected} parameters, Turso reported {actual}",
                        query.name
                    )));
                }
            }
        }

        drop(conn);
        pool.close().await;
        drop(pool);

        Ok(SqlVerificationReport {
            migrations_applied: applied,
            reversibility_verified,
            queries_verified: queries.len(),
        })
    }

    /// Effectful wrapper over [`Self::verify_catalog_and_queries`] composable inside `Effect<_, SqlError, R>`.
    pub fn verify_catalog_and_queries_effect<R: Send + Sync + 'static>(
        storage: &effect::EffectConstruction<R, SqlError>,
        catalog: MigrationCatalog,
        queries: Vec<SqlVerificationQuery>,
        verify_reversibility: bool,
    ) -> Effect<SqlVerificationReport, SqlError, R> {
        effect_try_future! {
            storage: storage,
            body: move |_cancel| {
                let catalog = catalog.clone();
                let queries = queries.clone();
                async move {
                    Self::verify_catalog_and_queries(catalog, &queries, verify_reversibility).await
                }
            },
        }
    }
}
