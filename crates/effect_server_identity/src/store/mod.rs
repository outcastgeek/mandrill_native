//! Local SQLx persistence replacing native Identity's default stores.
//!
//! Native managers use this same implementation. Each store mutation owns one
//! acknowledged transaction, independently of an ambient application SQL scope.
//! Manager workflows can therefore contain multiple commits. No memory, native
//! Turso or synchronized-replica persistence is selected as a fallback.

/// Versioned account snapshots and conditional account/role mutation persistence.
pub mod accounts;
/// Purpose-bound challenges and acknowledged application request repositories.
pub mod auxiliary;
/// SQL-backed browser context and protection-key component persistence.
pub mod components;
/// Native error narrowing and complete provider diagnostic source retention.
mod error;
/// Lifetime-bound SQL connection helpers and ordered native argument binding.
mod executor;
/// Invocation-private diagnostic ownership and restoration of narrowed native failures.
pub mod invocation;
/// Native Identity store trait implementations over the selected SQL backend.
mod native;
/// Bounded typed private record codecs, revisions and repository adapters.
pub mod records;
/// Explicit schema migration source and versioned security-record codec backing.
pub mod schema;

use effect_sql::{
    MigrationCatalog, MigrationStep, Rollback, SQLX_JOURNAL, SqlError, SqlKernel, sql,
};
use std::sync::Arc;
use time::OffsetDateTime;

/// Explicit store capacity and UTC callable selected by application configuration.
///
/// The native challenge API has no `now`/capacity arguments, so these are retained
/// at installation; they are never reacquired from a hidden default/global clock.
#[derive(Clone, Copy)]
pub struct IdentityStoragePolicy {
    /// Maximum concurrent unexpired passkey ceremonies; zero rejects installation.
    pub challenge_capacity: std::num::NonZeroUsize,
    /// Clock compatible with native fn-pointer setters; arbitrary R captures are
    /// not claimed to fit that upstream signature.
    pub utc_now: fn() -> OffsetDateTime,
}

/// Shared storage configuration identity for selected auxiliary handles and grants.
/// Construction is private: copies share a configuration, never one-use authority.
pub(crate) use crate::capabilities::StorageIdentity;

/// Actual native replacement store over the local shared `SQLx` pool.
#[derive(Clone)]
pub struct SqlxIdentityStore {
    /// Kernel is responsible for authoritative writes and terminal settlement.
    pub(crate) kernel: SqlKernel,
    /// Explicit caller policy retained across every native operation.
    pub(crate) policy: IdentityStoragePolicy,
    /// Optional-capability selection fence, private to this configuration.
    pub(crate) identity: Arc<StorageIdentity>,
    /// Present only on a private invocation clone, never a process/global service.
    pub(crate) invocation: Option<invocation::InvocationOwner>,
    /// Optional startup-prepared private diagnostic carriers for native invocations.
    invocations: Option<Arc<invocation::PreparedIdentityInvocations>>,
    /// Optional startup-prepared security-record lane pool.
    security: Option<Arc<schema::PreparedSecurityRecords>>,
    /// Exact security-record lane selected for this invocation store.
    security_scope: schema::SecurityScope,
}
impl SqlxIdentityStore {
    /// Select an authoritative local pool and explicit policy without I/O.
    ///
    /// Apply the catalog before accepting traffic; this constructor creates no schema.
    ///
    /// # Errors
    /// Returns a SQL configuration error if the pool is non-authoritative or disables foreign keys.
    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    pub fn new(pool: sqlx::TursoPool, policy: IdentityStoragePolicy) -> Result<Self, SqlError> {
        Self::from_kernel(SqlKernel::new(pool), policy)
    }
    /// Retain an application's existing kernel; no nested runtime/pool is created.
    ///
    /// # Errors
    /// Returns a SQL configuration error if the kernel is non-authoritative or disables foreign keys.
    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    pub fn from_kernel(kernel: SqlKernel, policy: IdentityStoragePolicy) -> Result<Self, SqlError> {
        kernel.require_authoritative()?;
        let options = kernel.pool().connect_options();
        let foreign_keys = options
            .pragmas()
            .iter()
            .find(|(name, _)| name.eq_ignore_ascii_case("foreign_keys"))
            .and_then(|(_, value)| value.as_deref());
        if !foreign_keys.is_some_and(|value| {
            let value = value.trim_matches('\'');
            ["ON", "1", "TRUE", "YES"]
                .iter()
                .any(|enabled| value.eq_ignore_ascii_case(enabled))
        }) {
            return Err(SqlError::Configuration(
                "identity persistence requires native foreign-key enforcement".into(),
            ));
        }
        Ok(Self {
            kernel,
            policy,
            identity: Arc::new(StorageIdentity::tracked()),
            invocation: None,
            invocations: None,
            security: None,
            security_scope: schema::SecurityScope::default(),
        })
    }
    /// Share the same store/backend configuration with native browser and selected
    /// extension adapters; this moves no account or credential payload.
    #[must_use]
    pub fn shared_backend(&self) -> Self {
        self.clone()
    }
    /// Fallibly share an already-admitted invocation backend without allocating a new carrier.
    pub(crate) fn try_reuse_invocation(&self) -> Result<Option<Self>, effect::memory::MemoryError> {
        let Some(invocation) = &self.invocation else {
            return Ok(None);
        };
        Ok(Some(Self {
            kernel: self.kernel.clone(),
            policy: self.policy,
            identity: self.identity.clone(),
            invocation: Some(invocation.try_clone()?),
            invocations: self.invocations.clone(),
            security: self.security.clone(),
            security_scope: self.security_scope.try_clone()?,
        }))
    }
    /// Borrow the actual kernel for checked `SQLx` interoperability and migration composition.
    #[must_use]
    pub const fn kernel(&self) -> &SqlKernel {
        &self.kernel
    }
    /// Retain this provider's private composition identity for neutral capability selection.
    #[must_use]
    pub fn configuration(&self) -> crate::capabilities::StorageConfiguration {
        crate::capabilities::StorageConfiguration {
            identity: self.identity.clone(),
        }
    }
    /// Begin a private diagnostic scope. Build selected native components with
    /// its store handle and settle that scope at the outer Effect boundary.
    #[must_use]
    pub fn invocation(&self) -> invocation::StoreInvocation {
        invocation::StoreInvocation::new(self)
    }
    /// Select startup-backed diagnostics for fallible `NativeBackend` scopes.
    #[must_use]
    pub fn with_prepared_invocations(
        mut self,
        pool: Arc<invocation::PreparedIdentityInvocations>,
    ) -> Self {
        self.invocations = Some(pool);
        self
    }

    /// Select the prepared native security codec for this backend and its
    /// invocation clones. Existing native model validators remain in use.
    #[must_use]
    pub fn with_prepared_security_records(
        mut self,
        records: Arc<schema::PreparedSecurityRecords>,
    ) -> Self {
        self.security = Some(records);
        self.security_scope = schema::SecurityScope::default();
        self
    }

    /// Admit the diagnostic carrier before a selected workflow constructs its native manager.
    ///
    /// # Errors
    /// Returns a memory error if the prepared diagnostic or security-record pool has no free slot.
    pub fn try_invocation(
        &self,
    ) -> Result<invocation::StoreInvocation, effect::memory::MemoryError> {
        let security = self.try_security_scope()?;
        let invocation = self.invocations.as_ref().map_or_else(
            || Ok(self.invocation()),
            |pool| invocation::StoreInvocation::new_prepared(self, pool),
        )?;
        Ok(invocation.with_security(security))
    }

    /// Retain an already selected security lane or reserve one from the configured pool.
    /// Only stores without prepared selection return an ordinary empty scope.
    fn try_security_scope(&self) -> Result<schema::SecurityScope, effect::memory::MemoryError> {
        if self.security_scope.is_prepared() {
            return self.security_scope.try_clone();
        }
        self.security.as_ref().map_or_else(
            || Ok(schema::SecurityScope::default()),
            |records| records.reserve(),
        )
    }

    /// Acquire security backing and retain any complete memory refusal before narrowing
    /// to the native store error contract.
    fn security_scope(&self) -> Result<schema::SecurityScope, identity_rs::identity::StoreError> {
        self.try_security_scope()
            .map_err(|error| self.narrow(SqlError::Memory(error)))
    }

    /// Retain the full settled SQL outcome before returning a native category.
    pub(crate) fn narrow(&self, error: SqlError) -> identity_rs::identity::StoreError {
        let category = error::sql_category(&error);
        if let Some(invocation) = &self.invocation {
            invocation.retain(error);
        }
        category
    }
    /// Return this schema's catalog entry for composition with application steps
    /// in the same `SQLx` journal. Identity does not own a parallel migration history.
    pub fn migration_step() -> MigrationStep {
        MigrationStep::transactional(
            schema::SCHEMA_MIGRATION_VERSION,
            "effect identity security schema v1",
            schema::SCHEMA_UP,
            Rollback::Irreversible,
        )
    }
    /// Build the standalone Identity catalog.
    ///
    /// Applications sharing a journal with business SQL should instead include
    /// `migration_step` in their complete catalog.
    ///
    /// # Errors
    /// Returns a SQL error if the migration catalog fails validation.
    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    pub fn migration_catalog() -> Result<MigrationCatalog, SqlError> {
        MigrationCatalog::new(SQLX_JOURNAL, vec![Self::migration_step()])
    }
    /// Apply only the standalone catalog through the shared `SQLx` journal/authority.
    ///
    /// Rejection/dirty history/commit uncertainty is returned without automatic replay.
    ///
    /// # Errors
    /// Returns a SQL error if migration initialization or execution fails.
    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    pub async fn initialize(&self) -> Result<(), SqlError> {
        let migrator =
            sql! { migrator; kernel: self.kernel.clone(), catalog: Self::migration_catalog()?, }?;
        sql! { migrate_initialize; migrator: migrator, }.await?;
        sql! { migrate_up; migrator: migrator, }.await?;
        drop(migrator);
        Ok(())
    }

    /// Initialize the Identity schema, respecting an application's shared `_sqlx_migrations`
    /// journal if `Self::migration_step()` was already applied there, and otherwise isolating
    /// Identity migrations into `fallback_journal` (e.g. `"_effect_identity_migrations"`).
    ///
    /// # Errors
    /// Returns a SQL configuration error if the shared journal contains a dirty or checksum-mismatched
    /// entry for the Identity schema, or propagates migration initialization/execution failures.
    #[expect(
        clippy::result_large_err,
        reason = "retains owned SQL diagnostics without an extra heap allocation"
    )]
    pub async fn initialize_with_journal(&self, fallback_journal: &str) -> Result<(), SqlError> {
        use effect_sql::NativeOperation;
        use sqlx::{AssertSqlSafe, Row};

        /// Presence state of the Identity migration inside the shared `_sqlx_migrations` table.
        enum SharedJournalState {
            Absent,
            AppliedValid,
            Corrupt,
        }

        /// Check `_sqlx_migrations` for an already-applied Identity schema entry.
        struct CheckSharedJournal {
            version: i64,
            expected_checksum: Vec<u8>,
        }

        impl NativeOperation<SharedJournalState> for CheckSharedJournal {
            async fn run<'a>(
                self,
                conn: &'a mut sqlx::TursoConnection,
            ) -> Result<SharedJournalState, SqlError>
            where
                Self: 'a,
            {
                let row_res = sqlx::query(AssertSqlSafe(
                    "SELECT success, checksum FROM _sqlx_migrations WHERE version = ? LIMIT 1",
                ))
                .bind(self.version)
                .fetch_optional(conn)
                .await;
                let Ok(Some(row)) = row_res else {
                    return Ok(SharedJournalState::Absent);
                };
                let success: bool = row.try_get(0).map_err(|_| {
                    SqlError::Configuration("corrupt _sqlx_migrations success column".into())
                })?;
                let checksum: Vec<u8> = row.try_get(1).map_err(|_| {
                    SqlError::Configuration("corrupt _sqlx_migrations checksum column".into())
                })?;
                if success && checksum == self.expected_checksum {
                    Ok(SharedJournalState::AppliedValid)
                } else {
                    Ok(SharedJournalState::Corrupt)
                }
            }
        }

        let step = Self::migration_step();
        let state = sql! {
            connection_operation;
            kernel: self.kernel.clone(),
            operation: CheckSharedJournal {
                version: step.up.version,
                expected_checksum: step.up.checksum.to_vec(),
            },
        }
        .await?;

        match state {
            SharedJournalState::AppliedValid => Ok(()),
            SharedJournalState::Corrupt => Err(SqlError::Configuration(
                "shared _sqlx_migrations entry for effect identity schema is dirty or checksum-mismatched"
                    .into(),
            )),
            SharedJournalState::Absent => {
                let catalog = MigrationCatalog::new(fallback_journal, vec![step])?;
                let migrator = sql! { migrator; kernel: self.kernel.clone(), catalog: catalog, }?;
                sql! { migrate_initialize; migrator: migrator, }.await?;
                sql! { migrate_up; migrator: migrator, }.await?;
                drop(migrator);
                Ok(())
            }
        }
    }
}

/// Server-backed browser store retaining the exact account backend generation.
#[derive(Clone)]
pub struct SqlxBrowserContextStore {
    /// Same `SQLx` store; browser CAS uses its operation-owned transaction path.
    backend: SqlxIdentityStore,
}
impl SqlxBrowserContextStore {
    /// Select the existing backend without creating another native provider.
    #[must_use]
    pub const fn new(backend: SqlxIdentityStore) -> Self {
        Self { backend }
    }
    /// Borrow native interoperation for selected browser request-security services.
    #[must_use]
    pub const fn backend(&self) -> &SqlxIdentityStore {
        &self.backend
    }
}
impl identity_rs::identity::store::BrowserContextStore for SqlxBrowserContextStore {
    /// Delegate capacity/expiry/uniqueness checks to the same SQL transaction owner.
    async fn create_browser_context(
        &self,
        context: identity_rs::identity::store::BrowserContext,
        now: OffsetDateTime,
        capacity: usize,
    ) -> Result<(), identity_rs::identity::StoreError> {
        self.backend
            .create_browser_context(context, now, capacity)
            .await
    }
    /// Read validated unexpired state without treating unavailable storage as absence.
    async fn find_browser_context(
        &self,
        id: uuid::Uuid,
        now: OffsetDateTime,
    ) -> Result<
        Option<identity_rs::identity::store::BrowserContext>,
        identity_rs::identity::StoreError,
    > {
        self.backend.find_browser_context(id, now).await
    }
    /// Compare token and pending proof at the same durable update boundary.
    async fn replace_browser_pending_authentication(
        &self,
        id: uuid::Uuid,
        expected_token: &identity_rs::identity::models::AuthTokenValue,
        expected_pending: Option<&identity_rs::identity::models::AuthTokenValue>,
        value: Option<identity_rs::identity::models::AuthTokenValue>,
        now: OffsetDateTime,
    ) -> Result<bool, identity_rs::identity::StoreError> {
        self.backend
            .replace_browser_pending_authentication(
                id,
                expected_token,
                expected_pending,
                value,
                now,
            )
            .await
    }
    /// Removal acknowledgment is required before a security transition succeeds.
    async fn remove_browser_context(
        &self,
        id: uuid::Uuid,
    ) -> Result<(), identity_rs::identity::StoreError> {
        self.backend.remove_browser_context(id).await
    }
    /// Cleanup is bounded by the installed browser capacity and returns its actual count.
    async fn remove_expired_browser_contexts(
        &self,
        now: OffsetDateTime,
    ) -> Result<usize, identity_rs::identity::StoreError> {
        self.backend.remove_expired_browser_contexts(now).await
    }
}
