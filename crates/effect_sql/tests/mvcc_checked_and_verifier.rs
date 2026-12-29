//! Integration tests for Turso native MVCC `SqlTransactionMode::Concurrent`, direct
//! `execute_checked` / `fetch_*_checked` (`sqlx`) bridges, and `SqlVerifier`.
#![cfg(feature = "turso")]
#![expect(
    clippy::result_large_err,
    reason = "integration tests retain unboxed native SqlError"
)]
#![expect(
    clippy::significant_drop_tightening,
    reason = "integration tests retain prepared memory, pools, and sessions until close"
)]

use effect::memory::{Bytes, FramePool, MemoryPlan, Partition, RegionId, RunFrames};
use effect::{EffectConstruction, Exit, effect};
use effect_sql::sqlx::{
    AssertSqlSafe, Row, SqlSafeStr, Turso, TursoConnectOptions, TursoPoolOptions,
    migrate::{Migration, MigrationType},
};
use effect_sql::{
    MigrationCatalog, MigrationStep, Rollback, SQLX_JOURNAL, SqlClient, SqlError,
    SqlTransactionMode, SqlVerificationQuery, SqlVerifier,
};
use std::alloc::Layout;
use std::borrow::Cow;
use std::sync::Arc;

/// Prepared regional recipe + execution frames for `effect_sql` tests.
struct SqlTestRuntime {
    _memory: effect::memory::Memory<'static>,
    recipes: FramePool<'static>,
    run_frames: RunFrames,
}

impl SqlTestRuntime {
    fn new(name: &'static str) -> Result<Self, SqlError> {
        let region = RegionId::named(name);
        let total = Bytes::new(8 * 1024 * 1024);
        let memory = MemoryPlan::new(
            total,
            &[Partition {
                id: region,
                capacity: total,
            }],
        )
        .and_then(|plan| plan.metadata(region))
        .and_then(|plan| plan.alignment(64))
        .and_then(MemoryPlan::prepare)
        .map_err(SqlError::Memory)?;
        let layout = Layout::from_size_align(32 * 1024, 16)
            .map_err(|_| SqlError::Memory(effect::memory::MemoryError::InvalidLayout))?;
        let recipes = memory.frames(region, 64, layout).map_err(SqlError::Memory)?;
        let work = memory.frames(region, 32, layout).map_err(SqlError::Memory)?;
        let cleanup = memory.frames(region, 32, layout).map_err(SqlError::Memory)?;
        let run_frames = RunFrames::new(work, cleanup)
            .and_then(|frames| frames.with_cancellation(&memory, region, 16, 0))
            .map_err(SqlError::Memory)?;
        Ok(Self {
            _memory: memory.seal(),
            recipes,
            run_frames,
        })
    }

    fn construction(&self) -> Result<EffectConstruction<(), SqlError>, SqlError> {
        effect! { construction; pool: &self.recipes, on_capacity: SqlError::Memory, }
            .map_err(SqlError::Memory)
    }

    fn frames(&self) -> Result<RunFrames, SqlError> {
        self.run_frames.try_clone().map_err(SqlError::Memory)
    }
}

/// Extract `Exit::Success` or propagate the exact `SqlError`.
fn unwrap_exit<A>(exit: Exit<A, SqlError>) -> Result<A, SqlError> {
    match exit {
        Exit::Success(val) => Ok(val),
        Exit::Fail(err) => Err(err),
        Exit::Die(defect) => Err(SqlError::Configuration(format!(
            "unexpected defect: {defect:?}"
        ))),
        Exit::Interrupted => Err(SqlError::Configuration(String::from(
            "unexpected interruption",
        ))),
        Exit::FinalizationFailed(failure) => Err(SqlError::Configuration(format!(
            "unexpected finalization failure: {failure:?}"
        ))),
    }
}

/// Drive an asynchronous MVCC/verifier test on an explicit current-thread Tokio reactor.
fn run_async<T>(
    future: impl std::future::Future<Output = Result<T, SqlError>>,
) -> Result<T, SqlError> {
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|error| SqlError::Configuration(error.to_string()))?;
    runtime.block_on(future)
}

#[test]
fn turso_mvcc_concurrent_transaction_and_checked_queries_succeed() -> Result<(), SqlError> {
    run_async(async {
        let runtime = SqlTestRuntime::new("mvcc_checked")?;
        let options = TursoConnectOptions::new()
            .in_memory(true)
            .mvcc(true)
            .pragma("foreign_keys", Some("ON".to_owned()));
        let pool = TursoPoolOptions::new()
            .max_connections(4)
            .connect_with(options)
            .await
            .map_err(SqlError::Provider)?;
        let client = SqlClient::new(
            pool.clone(),
            runtime.recipes.try_clone().map_err(SqlError::Memory)?,
        );
        let storage = runtime.construction()?;
        let env = Arc::new(());

        // 1. Direct checked DDL via SqlClient::execute_checked.
        let ddl = client.execute_checked::<_, ()>(|| {
            effect_sql::sqlx::query::<Turso>(
                "CREATE TABLE cafe_drinks (id INTEGER PRIMARY KEY, slug TEXT NOT NULL, price_cents INTEGER NOT NULL)",
            )
        });
        let _ = unwrap_exit(
            effect! { run_with_frames; frames: runtime.frames()?, program: ddl, environment: Arc::clone(&env), }
                .await,
        )?;

        // 2. Native Turso MVCC BEGIN CONCURRENT via SqlClient::transaction_with_mode + tx.execute_checked + fetch_one_checked.
        let tx_storage = storage.try_clone().map_err(SqlError::Memory)?;
        let tx_prog = client.transaction_with_mode::<(String, i64), ()>(
            SqlTransactionMode::Concurrent,
            move |tx| {
                let storage = effect! { retain_construction; storage: &tx_storage, };
                effect! {
                    let tx = tx.clone();
                    let storage = storage.clone();
                    let storage = storage?;
                    tx.execute_checked(&storage, || {
                        effect_sql::sqlx::query::<Turso>(
                            "INSERT INTO cafe_drinks (id, slug, price_cents) VALUES (?1, ?2, ?3)",
                        )
                        .bind(1_i64)
                        .bind("cortado")
                        .bind(475_i64)
                    })?;
                    let pair = tx.fetch_one_checked(&storage, || {
                        effect_sql::sqlx::query::<Turso>(
                            "SELECT slug, price_cents FROM cafe_drinks WHERE id = ?1",
                        )
                        .bind(1_i64)
                        .try_map(|row: effect_sql::sqlx::TursoRow| {
                            Ok((
                                row.try_get::<String, _>("slug")?,
                                row.try_get::<i64, _>("price_cents")?,
                            ))
                        })
                    })?;
                    pair
                }
            },
        );
        let (slug, price) = unwrap_exit(
            effect! { run_with_frames; frames: runtime.frames()?, program: tx_prog, environment: Arc::clone(&env), }
                .await,
        )?;
        assert_eq!(slug, "cortado");
        assert_eq!(price, 475);

        // 3. SqlClient::fetch_optional_checked and fetch_all_checked.
        let opt_prog = client.fetch_optional_checked::<_, String, ()>(|| {
            effect_sql::sqlx::query::<Turso>("SELECT slug FROM cafe_drinks WHERE id = ?1")
                .bind(999_i64)
                .try_map(|row: effect_sql::sqlx::TursoRow| row.try_get::<String, _>("slug"))
        });
        let absent = unwrap_exit(
            effect! { run_with_frames; frames: runtime.frames()?, program: opt_prog, environment: Arc::clone(&env), }
                .await,
        )?;
        assert_eq!(absent, None);

        let all_prog = client.fetch_all_checked::<_, String, ()>(|| {
            effect_sql::sqlx::query::<Turso>("SELECT slug FROM cafe_drinks ORDER BY id")
                .try_map(|row: effect_sql::sqlx::TursoRow| row.try_get::<String, _>("slug"))
        });
        let all = unwrap_exit(
            effect! { run_with_frames; frames: runtime.frames()?, program: all_prog, environment: env, }
                .await,
        )?;
        assert_eq!(all, vec![String::from("cortado")]);

        pool.close().await;
        Ok(())
    })
}

#[test]
fn sql_verifier_validates_migrations_reversibility_and_rejects_bad_sql() -> Result<(), SqlError> {
    run_async(async {
        let runtime = SqlTestRuntime::new("sql_verifier")?;
        let storage = runtime.construction()?;
        let env = Arc::new(());

        let step1 = MigrationStep::new(
            Migration::new(
                1,
                Cow::Borrowed("create_orders"),
                MigrationType::ReversibleUp,
                AssertSqlSafe(String::from(
                    "CREATE TABLE orders (id INTEGER PRIMARY KEY, status TEXT NOT NULL);",
                ))
                .into_sql_str(),
                false,
            ),
            Rollback::Reversible(Migration::new(
                1,
                Cow::Borrowed("create_orders"),
                MigrationType::ReversibleDown,
                AssertSqlSafe(String::from("DROP TABLE orders;")).into_sql_str(),
                false,
            )),
        );
        let step2 = MigrationStep::new(
            Migration::new(
                2,
                Cow::Borrowed("add_notes_col"),
                MigrationType::ReversibleUp,
                AssertSqlSafe(String::from("ALTER TABLE orders ADD COLUMN notes TEXT;"))
                    .into_sql_str(),
                false,
            ),
            Rollback::Reversible(Migration::new(
                2,
                Cow::Borrowed("add_notes_col"),
                MigrationType::ReversibleDown,
                AssertSqlSafe(String::from("ALTER TABLE orders DROP COLUMN notes;"))
                    .into_sql_str(),
                false,
            )),
        );
        let catalog = MigrationCatalog::new(SQLX_JOURNAL, vec![step1, step2])?;

        // Valid catalog + native Turso ALTER TABLE DROP COLUMN down_sql + valid query succeed.
        let valid_queries = vec![SqlVerificationQuery::new(
            "find_order",
            "SELECT id, status, notes FROM orders WHERE id = ?1",
            Some(1),
        )];
        let ok_prog = SqlVerifier::verify_catalog_and_queries_effect(
            &storage,
            catalog.clone(),
            valid_queries,
            true,
        );
        let report = unwrap_exit(
            effect! { run_with_frames; frames: runtime.frames()?, program: ok_prog, environment: Arc::clone(&env), }
                .await,
        )?;
        assert_eq!(report.migrations_applied, 2);
        assert!(report.reversibility_verified);
        assert_eq!(report.queries_verified, 1);

        // Invalid column fails verification!
        let bad_col_queries = vec![SqlVerificationQuery::new(
            "bad_col",
            "SELECT bogus_col FROM orders",
            Some(0),
        )];
        let bad_col_prog = SqlVerifier::verify_catalog_and_queries_effect(
            &storage,
            catalog.clone(),
            bad_col_queries,
            false,
        );
        let bad_col_res = unwrap_exit(
            effect! { run_with_frames; frames: runtime.frames()?, program: bad_col_prog, environment: Arc::clone(&env), }
                .await,
        );
        assert!(bad_col_res.is_err());

        // Wrong expected parameter count fails verification!
        let bad_params_queries = vec![SqlVerificationQuery::new(
            "bad_params",
            "SELECT id FROM orders WHERE id = ?1",
            Some(2),
        )];
        let bad_params_prog = SqlVerifier::verify_catalog_and_queries_effect(
            &storage,
            catalog,
            bad_params_queries,
            false,
        );
        let bad_params_res = unwrap_exit(
            effect! { run_with_frames; frames: runtime.frames()?, program: bad_params_prog, environment: env, }
                .await,
        );
        assert!(bad_params_res.is_err());
        Ok(())
    })
}
