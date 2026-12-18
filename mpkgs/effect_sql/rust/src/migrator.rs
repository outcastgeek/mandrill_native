//! Bridge over untouched `effect_sql::SqlMigrator` and `effect_sql::SqlVerifier`.
//!
//! Covers `_sqlx_migrations`, SHA-384 checksums, `initialize`, `plan_up`, two-phase
//! `plan_down -> DownPlan -> down`, async `inspect_dirty`, real locked-transaction async
//! `recover` (`SqlRecoverySessionHandle` executing live SQL inspection queries on the
//! exclusive migration `SqlTransaction` before deciding `StepApplied | StepNotApplied | Abort`),
//! explicit opt-in single-node `MaintenanceProvider` for `no_tx` steps, and runtime
//! `SqlVerifier::verify_catalog_and_queries_effect`.

use crate::abi::{
    DIRTY_MIGRATION_CHECKSUM_BUF_LEN, DIRTY_MIGRATION_NAME_BUF_LEN, SQL_MIGRATION_DIR_DOWN,
    SQL_MIGRATION_DIR_UP, SQL_RECOVERY_ABORT, SQL_RECOVERY_STEP_APPLIED,
    SQL_RECOVERY_STEP_NOT_APPLIED, SqlDirtyMigrationInfo, SqlErrorMeta, SqlMigrationEntry,
    SqlStatus, SqlVerificationQueryEntry, SqlVerificationSummary,
};
use crate::client::{SqlBridgeInner, SqlEffectEnv};
use crate::ops::SqlRowSet;
use core::mem::MaybeUninit;
use core::sync::atomic::AtomicBool;
use effect::memory::{Bytes, MemoryError};
use effect::{
    Effect, EffectConstruction, effect, effect_fail, effect_from_result, effect_sync,
    effect_try_future,
};
use effect_sql::sqlx::migrate::{Migration, MigrationType};
use effect_sql::sqlx::{AssertSqlSafe, Row, SqlSafeStr, TursoRow};
use effect_sql::{
    ColumnKey, DirtyMigration, DownPlan, MaintenanceGuard, MaintenanceProvider, MigrationCatalog,
    MigrationDirection, MigrationStep, NativeFuture, PreparedSqlOperationDemand,
    PreparedSqlRecipeDemand, PreparedSqlStatement, RecoveryDecision, Rollback, RowDecoder,
    RowError, SQLX_JOURNAL, SqlError, SqlKernel, SqlMigrator, SqlTransaction,
    SqlVerificationQuery, SqlVerificationReport, SqlVerifier, row, sql,
};
use std::alloc::Layout;
use std::borrow::Cow;
use std::sync::{Arc, Mutex};

/// Explicit single-node local exclusive maintenance guard for `no_tx = true` migration steps.
///
/// Only installed when the consumer explicitly opts into local maintenance on an authoritative
/// non-replicated database (`allow_local_maintenance == 1`).
struct LocalExclusiveMaintenanceGuard {
    _guard: tokio::sync::OwnedMutexGuard<()>,
}

impl MaintenanceGuard for LocalExclusiveMaintenanceGuard {
    fn release(self: Box<Self>) -> NativeFuture<'static, ()> {
        Box::pin(async move {
            drop(self);
            Ok(())
        })
    }
}

/// Explicit single-node local exclusive maintenance provider for `no_tx` migrations.
struct LocalExclusiveMaintenanceProvider {
    lock: Arc<tokio::sync::Mutex<()>>,
}

impl LocalExclusiveMaintenanceProvider {
    fn new() -> Self {
        Self {
            lock: Arc::new(tokio::sync::Mutex::new(())),
        }
    }
}

impl MaintenanceProvider for LocalExclusiveMaintenanceProvider {
    fn acquire(&self, kernel: SqlKernel) -> NativeFuture<'static, Box<dyn MaintenanceGuard>> {
        let lock = Arc::clone(&self.lock);
        Box::pin(async move {
            kernel.require_authoritative()?;
            let guard = lock.lock_owned().await;
            let boxed: Box<dyn MaintenanceGuard> =
                Box::new(LocalExclusiveMaintenanceGuard { _guard: guard });
            Ok(boxed)
        })
    }
}

/// Owned handle wrapping untouched `effect_sql::SqlMigrator`.
pub struct SqlMigratorHandle {
    /// Underlying `effect_sql::SqlMigrator` instance.
    pub migrator: SqlMigrator,
    /// Shared SQL bridge inner state retaining regional pools and `RunFrames`.
    pub client: Arc<SqlBridgeInner>,
}

/// Owned regional list of pending migration versions returned by `plan_up`.
pub struct SqlVersionList {
    versions: Vec<i64>,
    _client: Arc<SqlBridgeInner>,
}

impl SqlVersionList {
    /// Wrap planned versions alongside the owning client inner handle.
    #[must_use]
    pub const fn new(versions: Vec<i64>, client: Arc<SqlBridgeInner>) -> Self {
        Self {
            versions,
            _client: client,
        }
    }

    /// Number of pending versions.
    #[must_use]
    pub const fn len(&self) -> usize {
        self.versions.len()
    }

    /// Returns `true` when zero versions are pending.
    #[must_use]
    pub const fn is_empty(&self) -> bool {
        self.versions.is_empty()
    }

    /// Borrow version at ordinal `idx`.
    #[must_use]
    pub fn version_at(&self, idx: usize) -> Option<i64> {
        self.versions.get(idx).copied()
    }
}

/// Owned linear regional handle wrapping a preflighted `effect_sql::DownPlan`.
pub struct SqlDownPlanHandle {
    plan: DownPlan,
    versions: Vec<i64>,
    _client: Arc<SqlBridgeInner>,
}

impl SqlDownPlanHandle {
    /// Wrap a preflighted `DownPlan`, caching rollback versions in rollback order.
    #[must_use]
    pub fn new(plan: DownPlan, client: Arc<SqlBridgeInner>) -> Self {
        let versions = plan.versions().collect();
        Self {
            plan,
            versions,
            _client: client,
        }
    }

    /// Number of steps scheduled in this down plan.
    #[must_use]
    pub const fn len(&self) -> usize {
        self.plan.count()
    }

    /// Returns `true` when zero steps are scheduled in this down plan.
    #[must_use]
    pub const fn is_empty(&self) -> bool {
        self.plan.count() == 0
    }

    /// Return the version at rollback ordinal `idx`.
    #[must_use]
    pub fn version_at(&self, idx: usize) -> Option<i64> {
        self.versions.get(idx).copied()
    }

    /// Consume this handle linearly and extract the underlying `DownPlan`.
    pub fn into_plan(self) -> DownPlan {
        self.plan
    }
}

/// Regional handle holding an asynchronously inspected `SqlDirtyMigrationInfo`.
pub struct SqlDirtyMigrationHandle {
    /// Projected dirty migration info (raw binary SHA-384 checksum preserved intact).
    pub info: SqlDirtyMigrationInfo,
    _client: Arc<SqlBridgeInner>,
}

impl SqlDirtyMigrationHandle {
    /// Wrap projected dirty migration metadata alongside the owning client handle.
    #[must_use]
    pub const fn new(info: SqlDirtyMigrationInfo, client: Arc<SqlBridgeInner>) -> Self {
        Self {
            info,
            _client: client,
        }
    }
}

/// Commands dispatched from Mojo into the live exclusive `SqlMigrator::recover_effect` transaction.
enum RecoveryCommand {
    QueryRows {
        stmt: PreparedSqlStatement,
        reply: tokio::sync::oneshot::Sender<Result<SqlRowSet, SqlError>>,
    },
    ScalarI64 {
        stmt: PreparedSqlStatement,
        reply: tokio::sync::oneshot::Sender<Result<i64, SqlError>>,
    },
    Execute {
        stmt: PreparedSqlStatement,
        reply: tokio::sync::oneshot::Sender<Result<u64, SqlError>>,
    },
    Settle {
        decision_code: u8,
    },
}

/// Live exclusive-transaction migration recovery session holding `SqlMigrator::recover_effect`.
///
/// Allows Mojo to inspect the dirty migration and run async SQL queries on the locked migration
/// transaction before committing `StepApplied`, `StepNotApplied`, or `Abort`.
pub struct SqlRecoverySessionHandle {
    /// Dirty migration metadata read under the exclusive migration lock.
    pub dirty: SqlDirtyMigrationInfo,
    cmd_tx: tokio::sync::mpsc::Sender<RecoveryCommand>,
    done_rx: tokio::sync::oneshot::Receiver<Result<(), SqlError>>,
    /// Shared SQL bridge inner state retaining regional pools until this session drops.
    pub client: Arc<SqlBridgeInner>,
}

impl SqlRecoverySessionHandle {
    /// Execute a query on the locked exclusive migration recovery transaction.
    pub fn query_rows_effect(
        &self,
        stmt: PreparedSqlStatement,
    ) -> Effect<SqlRowSet, SqlError, SqlEffectEnv> {
        let tx = self.cmd_tx.clone();
        effect_try_future! {
            once;
            body: move |_cancel| async move {
                let (reply_tx, reply_rx) = tokio::sync::oneshot::channel();
                tx.send(RecoveryCommand::QueryRows {
                    stmt,
                    reply: reply_tx,
                })
                .await
                .map_err(|_| SqlError::InactiveSession)?;
                reply_rx.await.map_err(|_| SqlError::InactiveSession)?
            },
        }
    }

    /// Execute a scalar `i64` query on the locked exclusive migration recovery transaction.
    pub fn scalar_i64_effect(
        &self,
        stmt: PreparedSqlStatement,
    ) -> Effect<i64, SqlError, SqlEffectEnv> {
        let tx = self.cmd_tx.clone();
        effect_try_future! {
            once;
            body: move |_cancel| async move {
                let (reply_tx, reply_rx) = tokio::sync::oneshot::channel();
                tx.send(RecoveryCommand::ScalarI64 {
                    stmt,
                    reply: reply_tx,
                })
                .await
                .map_err(|_| SqlError::InactiveSession)?;
                reply_rx.await.map_err(|_| SqlError::InactiveSession)?
            },
        }
    }

    /// Execute a statement on the locked exclusive migration recovery transaction.
    pub fn execute_effect(
        &self,
        stmt: PreparedSqlStatement,
    ) -> Effect<u64, SqlError, SqlEffectEnv> {
        let tx = self.cmd_tx.clone();
        effect_try_future! {
            once;
            body: move |_cancel| async move {
                let (reply_tx, reply_rx) = tokio::sync::oneshot::channel();
                tx.send(RecoveryCommand::Execute {
                    stmt,
                    reply: reply_tx,
                })
                .await
                .map_err(|_| SqlError::InactiveSession)?;
                reply_rx.await.map_err(|_| SqlError::InactiveSession)?
            },
        }
    }

    /// Settle the locked exclusive recovery session (`StepApplied`, `StepNotApplied`, or `Abort`)
    /// and await final migration journal commit/rollback completion.
    pub fn settle_effect(self, decision_code: u8) -> Effect<(), SqlError, SqlEffectEnv> {
        effect_try_future! {
            once;
            body: move |_cancel| async move {
                if !matches!(
                    decision_code,
                    SQL_RECOVERY_ABORT | SQL_RECOVERY_STEP_APPLIED | SQL_RECOVERY_STEP_NOT_APPLIED
                ) {
                    return Err(SqlError::Configuration(
                        "invalid migration recovery decision code".into(),
                    ));
                }
                let _ = self.cmd_tx.send(RecoveryCommand::Settle { decision_code }).await;
                self.done_rx.await.map_err(|_| SqlError::InactiveSession)?
            },
        }
    }
}

/// Decode one C-ABI `SqlMigrationEntry` into a validated `MigrationStep`.
///
/// # Safety
/// Caller guarantees `entry.name`, `entry.up_sql`, and `entry.down_sql` slices remain
/// readable for the duration of this call.
pub(crate) unsafe fn parse_migration_entry(
    entry: &SqlMigrationEntry,
) -> Result<MigrationStep, SqlErrorMeta> {
    let invalid = || SqlErrorMeta {
        status: SqlStatus::Invalid,
        migration_phase: 0,
        outcome_uncertain: 0,
        migration_version: Some(entry.version),
    };
    // SAFETY: caller guarantees slices are readable for the duration of `parse_migration_entry`.
    let name_bytes = unsafe { entry.name.as_bytes() }.ok_or_else(invalid)?;
    let name_str = core::str::from_utf8(name_bytes)
        .map_err(|_| invalid())?
        .to_owned();
    // SAFETY: caller guarantees slices are readable for the duration of `parse_migration_entry`.
    let up_bytes = unsafe { entry.up_sql.as_bytes() }.ok_or_else(invalid)?;
    let up_str = core::str::from_utf8(up_bytes)
        .map_err(|_| invalid())?
        .to_owned();
    // SAFETY: caller guarantees slices are readable for the duration of `parse_migration_entry`.
    let down_bytes = unsafe { entry.down_sql.as_bytes() }.ok_or_else(invalid)?;
    let down_str = core::str::from_utf8(down_bytes)
        .map_err(|_| invalid())?
        .to_owned();

    let no_tx = entry.no_tx != 0;
    let rollback = if down_str.is_empty() {
        Rollback::Irreversible
    } else {
        Rollback::Reversible(Migration::new(
            entry.version,
            Cow::Owned(name_str.clone()),
            MigrationType::ReversibleDown,
            AssertSqlSafe(down_str).into_sql_str(),
            no_tx,
        ))
    };
    let up_type = if matches!(rollback, Rollback::Reversible(_)) {
        MigrationType::ReversibleUp
    } else {
        MigrationType::Simple
    };
    let up = Migration::new(
        entry.version,
        Cow::Owned(name_str),
        up_type,
        AssertSqlSafe(up_str).into_sql_str(),
        no_tx,
    );
    Ok(MigrationStep::new(up, rollback))
}

/// Build a validated `MigrationCatalog` from C-ABI entries.
///
/// # Safety
/// Caller guarantees all `entries` slices are valid for the duration of this call.
pub(crate) unsafe fn build_migration_catalog(
    journal: &str,
    entries: &[SqlMigrationEntry],
) -> Result<MigrationCatalog, SqlErrorMeta> {
    let journal_name = if journal.is_empty() {
        SQLX_JOURNAL.to_owned()
    } else {
        journal.to_owned()
    };

    let mut steps = Vec::new();
    steps
        .try_reserve_exact(entries.len())
        .map_err(|_| SqlErrorMeta {
            status: SqlStatus::from_memory(MemoryError::CollectionReservationFailed),
            migration_phase: 0,
            outcome_uncertain: 0,
            migration_version: None,
        })?;
    for entry in entries {
        // SAFETY: caller guarantees entry slices are readable for the duration of this call.
        steps.push(unsafe { parse_migration_entry(entry) }?);
    }

    MigrationCatalog::new(journal_name, steps).map_err(|err| SqlStatus::classify_sql_error(&err))
}

/// Decode C-ABI `SqlVerificationQueryEntry` slices into owned `SqlVerificationQuery`s.
///
/// # Safety
/// Caller guarantees all `queries` slices are valid for the duration of this call.
pub(crate) unsafe fn parse_verification_queries(
    queries: &[SqlVerificationQueryEntry],
) -> Result<Vec<SqlVerificationQuery>, SqlErrorMeta> {
    let invalid = || SqlErrorMeta {
        status: SqlStatus::Invalid,
        migration_phase: 0,
        outcome_uncertain: 0,
        migration_version: None,
    };
    let mut out = Vec::new();
    out.try_reserve_exact(queries.len())
        .map_err(|_| SqlErrorMeta {
            status: SqlStatus::from_memory(MemoryError::CollectionReservationFailed),
            migration_phase: 0,
            outcome_uncertain: 0,
            migration_version: None,
        })?;
    for q in queries {
        // SAFETY: caller guarantees slices are readable for the duration of this call.
        let name_bytes = unsafe { q.name.as_bytes() }.ok_or_else(invalid)?;
        let name = core::str::from_utf8(name_bytes)
            .map_err(|_| invalid())?
            .to_owned();
        // SAFETY: caller guarantees slices are readable for the duration of this call.
        let sql_bytes = unsafe { q.sql.as_bytes() }.ok_or_else(invalid)?;
        let sql_str = core::str::from_utf8(sql_bytes)
            .map_err(|_| invalid())?
            .to_owned();
        let expected = if q.expected_params < 0 {
            None
        } else {
            Some(usize::try_from(q.expected_params).map_err(|_| invalid())?)
        };
        out.push(SqlVerificationQuery::owned(name, sql_str, expected));
    }
    Ok(out)
}

impl SqlMigratorHandle {
    /// Validate journal name and migration entries via untouched `MigrationCatalog::new`
    /// and construct `SqlMigrator::new` (rejecting synced replicas with `ReplicaNotAuthoritative`).
    ///
    /// # Errors
    /// Returns `SqlErrorMeta` preserving `ReplicaNotAuthoritative`, validation phases, or invalid UTF-8.
    pub fn create(
        client: Arc<SqlBridgeInner>,
        journal: &str,
        entries: &[SqlMigrationEntry],
        allow_local_maintenance: bool,
    ) -> Result<Self, SqlErrorMeta> {
        // SAFETY: `entries` slices are valid for the duration of `create`.
        let catalog = unsafe { build_migration_catalog(journal, entries) }?;
        let kernel = client.client.kernel().clone();
        let mut migrator = sql! {
            migrator;
            kernel: kernel,
            catalog: catalog,
        }
        .map_err(|err| SqlStatus::classify_sql_error(&err))?;
        if allow_local_maintenance {
            migrator = migrator.with_maintenance(Arc::new(LocalExclusiveMaintenanceProvider::new()));
        }
        Ok(Self { migrator, client })
    }

    /// Run `SqlMigrator::up_effect()` on regional `RunFrames` and return applied migration count.
    ///
    /// # Errors
    /// Propagates untouched `SqlError`.
    #[allow(clippy::result_large_err)]
    pub async fn up(&self) -> Result<usize, SqlError> {
        run_migrator_up(&self.client, &self.migrator).await
    }

    /// Preflight `plan_down_effect(count)` and execute `down_effect(plan)` on regional `RunFrames`.
    ///
    /// # Errors
    /// Propagates untouched `SqlError`.
    #[allow(clippy::result_large_err)]
    pub async fn down(&self, count: usize) -> Result<usize, SqlError> {
        run_migrator_down(&self.client, &self.migrator, count).await
    }

    /// Inspect dirty migration marker via `SqlMigrator::inspect_dirty_effect()` on regional `RunFrames`.
    ///
    /// # Errors
    /// Propagates untouched `SqlError`.
    #[allow(clippy::result_large_err)]
    pub async fn inspect_dirty(&self) -> Result<SqlDirtyMigrationInfo, SqlError> {
        run_migrator_inspect_dirty(&self.client, &self.migrator).await
    }

    /// Resolve a dirty migration via `SqlMigrator::recover_effect()` on regional `RunFrames`.
    ///
    /// # Errors
    /// Returns `SqlError::Configuration` on invalid decision code, or untouched `SqlError`.
    #[allow(clippy::result_large_err)]
    pub async fn recover(&self, decision_code: u8) -> Result<(), SqlError> {
        run_migrator_recover(&self.client, &self.migrator, decision_code).await
    }
}

/// Shared direct recovery assessment callback builder (used by both `migrator_recover_effect` and demand).
fn build_recover_assess(
    state: Option<(EffectConstruction<SqlEffectEnv, SqlError>, bool)>,
) -> impl Fn(DirtyMigration, SqlTransaction) -> Effect<RecoveryDecision, SqlError, SqlEffectEnv>
+ Send
+ Sync
+ 'static {
    move |_dirty: DirtyMigration, _tx: SqlTransaction| {
        if let Some((storage, applied)) = &state {
            let decision = if *applied {
                RecoveryDecision::StepApplied
            } else {
                RecoveryDecision::StepNotApplied
            };
            effect_sync! {
                once;
                storage: storage,
                body: move || decision,
            }
        } else {
            effect_fail! {
                error: SqlError::Memory(MemoryError::MissingRuntimeStorage),
            }
        }
    }
}

/// Interactive channel-driven recovery assessment state shared with `SqlMigrator::recover_effect`.
type InteractiveRecoverState = (
    Arc<SqlBridgeInner>,
    Mutex<Option<tokio::sync::oneshot::Sender<Result<(SqlDirtyMigrationInfo, tokio::sync::mpsc::Sender<RecoveryCommand>), SqlError>>>>,
);

/// Execute one recovery command against the live locked `SqlTransaction` inside `recover_effect`.
async fn dispatch_recovery_command(
    client: &Arc<SqlBridgeInner>,
    tx: &SqlTransaction,
    cmd: RecoveryCommand,
) -> Option<Result<RecoveryDecision, SqlError>> {
    match cmd {
        RecoveryCommand::Settle { decision_code } => match decision_code {
            SQL_RECOVERY_STEP_APPLIED => Some(Ok(RecoveryDecision::StepApplied)),
            SQL_RECOVERY_STEP_NOT_APPLIED => Some(Ok(RecoveryDecision::StepNotApplied)),
            _ => Some(Err(SqlError::Configuration(
                "migration recovery aborted by operator".into(),
            ))),
        },
        RecoveryCommand::Execute { stmt, reply } => {
            let res = match client.construction() {
                Ok(storage) => {
                    let prog = sql! {
                        execute;
                        client: tx,
                        storage: &storage,
                        statement: stmt,
                    };
                    client.run_sql_effect(prog).await
                }
                Err(mem) => Err(SqlError::Memory(mem)),
            };
            let _ = reply.send(res);
            None
        }
        RecoveryCommand::QueryRows { stmt, reply } => {
            let res = match client.construction() {
                Ok(storage) => {
                    #[allow(clippy::result_large_err)]
                    let decoder: RowDecoder<TursoRow, SqlEffectEnv> = row! {
                        project: |r: &TursoRow| Ok::<TursoRow, RowError>(r.clone()),
                    };
                    let (prog, _demand) = tx.query_into_rows_atomic_with_frames(
                        &storage,
                        stmt,
                        decoder,
                        Arc::clone(&client.rows_pool),
                    );
                    client
                        .run_sql_effect(prog)
                        .await
                        .map(|rows| SqlRowSet::new(rows, Arc::clone(client)))
                }
                Err(mem) => Err(SqlError::Memory(mem)),
            };
            let _ = reply.send(res);
            None
        }
        RecoveryCommand::ScalarI64 { stmt, reply } => {
            let res = match client.construction() {
                Ok(storage) => {
                    #[allow(clippy::result_large_err)]
                    let decoder: RowDecoder<TursoRow, SqlEffectEnv> = row! {
                        project: |r: &TursoRow| Ok::<TursoRow, RowError>(r.clone()),
                    };
                    let (prog, _demand) = tx.query_into_rows_atomic_with_frames(
                        &storage,
                        stmt,
                        decoder,
                        Arc::clone(&client.rows_pool),
                    );
                    match client.run_sql_effect(prog).await {
                        Ok(rows) => match rows.as_slice() {
                            [first, ..] => first.try_get::<i64, _>(0).map_err(|source| {
                                SqlError::Decode(RowError::Native {
                                    column: ColumnKey::Ordinal(0),
                                    source,
                                })
                            }),
                            [] => Err(SqlError::RowAbsent),
                        },
                        Err(err) => Err(err),
                    }
                }
                Err(mem) => Err(SqlError::Memory(mem)),
            };
            let _ = reply.send(res);
            None
        }
    }
}

/// Shared interactive recovery assessment closure builder used by both `begin_recovery_session`
/// and upfront zero-allocation `SqlMigrator::recover_effect_demand`.
fn build_interactive_recover_assess(
    state: Option<InteractiveRecoverState>,
) -> impl Fn(DirtyMigration, SqlTransaction) -> Effect<RecoveryDecision, SqlError, SqlEffectEnv>
+ Send
+ Sync
+ 'static {
    move |dirty: DirtyMigration, tx: SqlTransaction| {
        let Some((client, ready_lock)) = &state else {
            return effect_fail! {
                error: SqlError::Memory(MemoryError::MissingRuntimeStorage),
            };
        };
        let client = Arc::clone(client);
        let ready_tx = match ready_lock.lock() {
            Ok(mut guard) => guard.take(),
            Err(poisoned) => poisoned.into_inner().take(),
        };
        effect_try_future! {
            once;
            body: move |_cancel| async move {
                let info = project_dirty(&dirty)?;
                let (cmd_tx, mut cmd_rx) = tokio::sync::mpsc::channel::<RecoveryCommand>(1);
                let Some(ready_tx) = ready_tx else {
                    return Err(SqlError::Consumed);
                };
                if ready_tx.send(Ok((info, cmd_tx))).is_err() {
                    return Err(SqlError::Configuration(
                        "migration recovery caller dropped before session handoff".into(),
                    ));
                }
                while let Some(cmd) = cmd_rx.recv().await {
                    if let Some(decision) = dispatch_recovery_command(&client, &tx, cmd).await {
                        return decision;
                    }
                }
                Err(SqlError::Configuration(
                    "migration recovery session closed without decision".into(),
                ))
            },
        }
    }
}

/// Start an interactive locked-transaction recovery session on `migrator`.
///
/// # Errors
/// Propagates `SqlError` if no dirty migration exists or starting the recovery transaction fails.
#[allow(clippy::result_large_err)]
pub async fn begin_recovery_session(
    migrator: SqlMigrator,
    client: Arc<SqlBridgeInner>,
) -> Result<SqlRecoverySessionHandle, SqlError> {
    let (ready_tx, ready_rx) = tokio::sync::oneshot::channel();
    let (done_tx, done_rx) = tokio::sync::oneshot::channel();
    let bg_client = Arc::clone(&client);
    let _bg_handle = client.tokio.runtime.spawn(async move {
        let outcome = match bg_client.construction() {
            Ok(storage) => {
                let assess = build_interactive_recover_assess(Some((
                    Arc::clone(&bg_client),
                    Mutex::new(Some(ready_tx)),
                )));
                let prog = migrator.recover_effect(&storage, assess);
                bg_client.run_sql_effect(prog).await
            }
            Err(mem) => Err(SqlError::Memory(mem)),
        };
        let _ = done_tx.send(outcome);
    });

    match ready_rx.await {
        Ok(Ok((dirty, cmd_tx))) => Ok(SqlRecoverySessionHandle {
            dirty,
            cmd_tx,
            done_rx,
            client,
        }),
        Ok(Err(err)) => Err(err),
        Err(_) => match done_rx.await {
            Ok(Err(err)) => Err(err),
            Ok(Ok(())) | Err(_) => Err(SqlError::InactiveSession),
        },
    }
}

/// Extract exact Stage 3C `SqlMigrator::recover_effect_demand` for the concrete closure type `F`.
fn recover_demand_for<F>(_assess: &F) -> Result<PreparedSqlOperationDemand, MemoryError>
where
    F: Fn(DirtyMigration, SqlTransaction) -> Effect<RecoveryDecision, SqlError, SqlEffectEnv>
        + Send
        + Sync
        + 'static,
{
    SqlMigrator::recover_effect_demand::<F, SqlEffectEnv>()
}

/// Exact upfront work-frame and recipe-frame demand across all bridge `SqlMigrator` operations
/// (ZERO probing, ZERO heap allocations).
///
/// # Errors
/// Propagates `MemoryError` if any combined layout overflows.
pub(crate) fn migrator_operations_demand() -> Result<PreparedSqlOperationDemand, MemoryError> {
    let assess = build_recover_assess(None);
    let interactive_assess = build_interactive_recover_assess(None);
    let mut demand = SqlMigrator::initialize_effect_demand::<SqlEffectEnv>()
        .union(SqlMigrator::plan_up_effect_demand::<SqlEffectEnv>())?
        .union(SqlMigrator::up_effect_demand::<SqlEffectEnv>())?
        .union(SqlMigrator::plan_down_effect_demand::<SqlEffectEnv>())?
        .union(SqlMigrator::down_effect_demand::<SqlEffectEnv>()?)?
        .union(SqlMigrator::inspect_dirty_effect_demand::<SqlEffectEnv>())?
        .union(recover_demand_for(&assess)?)?
        .union(recover_demand_for(&interactive_assess)?)?;

    let down_bind_layout = Layout::new::<(
        Effect<DownPlan, SqlError, SqlEffectEnv>,
        (SqlMigrator, EffectConstruction<SqlEffectEnv, SqlError>),
        fn(MemoryError) -> SqlError,
    )>();
    let inspect_bind_layout = Layout::new::<(
        Effect<Option<DirtyMigration>, SqlError, SqlEffectEnv>,
        EffectConstruction<SqlEffectEnv, SqlError>,
        fn(MemoryError) -> SqlError,
    )>();
    let inspect_result_layout = Layout::new::<(
        (
            AtomicBool,
            MaybeUninit<Result<SqlDirtyMigrationInfo, SqlError>>,
        ),
        fn(MemoryError) -> SqlError,
    )>();
    let recover_sync_layout = Layout::new::<RecoveryDecision>();
    let recover_fail_layout = Layout::new::<((), fn(MemoryError) -> SqlError)>();

    demand.recipe = demand
        .recipe
        .union(PreparedSqlRecipeDemand::new(4, down_bind_layout))?
        .union(PreparedSqlRecipeDemand::new(3, inspect_bind_layout))?
        .union(PreparedSqlRecipeDemand::new(3, inspect_result_layout))?
        .union(PreparedSqlRecipeDemand::new(3, recover_sync_layout))?
        .union(PreparedSqlRecipeDemand::new(1, recover_fail_layout))?;
    Ok(demand)
}

/// Construct the lazy `Effect` for `SqlMigrator::initialize_effect()`.
pub fn migrator_initialize_effect(
    migrator: &SqlMigrator,
    storage: &EffectConstruction<SqlEffectEnv, SqlError>,
) -> Effect<(), SqlError, SqlEffectEnv> {
    migrator.initialize_effect(storage)
}

/// Construct the lazy `Effect` for `SqlMigrator::plan_up_effect()`.
pub fn migrator_plan_up_effect(
    migrator: &SqlMigrator,
    storage: &EffectConstruction<SqlEffectEnv, SqlError>,
) -> Effect<Vec<i64>, SqlError, SqlEffectEnv> {
    migrator.plan_up_effect(storage)
}

/// Construct the lazy `Effect` for `SqlMigrator::plan_down_effect(count)`.
pub fn migrator_plan_down_effect(
    migrator: &SqlMigrator,
    storage: &EffectConstruction<SqlEffectEnv, SqlError>,
    count: usize,
) -> Effect<DownPlan, SqlError, SqlEffectEnv> {
    migrator.plan_down_effect(storage, count)
}

/// Construct the lazy `Effect` for `SqlMigrator::down_effect(plan)` consuming a preflighted `DownPlan`.
pub fn migrator_down_with_plan_effect(
    migrator: &SqlMigrator,
    storage: &EffectConstruction<SqlEffectEnv, SqlError>,
    plan: DownPlan,
) -> Effect<usize, SqlError, SqlEffectEnv> {
    migrator.down_effect(storage, plan)
}

/// Construct the lazy `Effect` for `SqlMigrator::up_effect()`.
pub fn migrator_up_effect(
    migrator: &SqlMigrator,
    storage: &EffectConstruction<SqlEffectEnv, SqlError>,
) -> Effect<usize, SqlError, SqlEffectEnv> {
    migrator.up_effect(storage)
}

/// Construct ONE composed lazy `Effect` binding `plan_down_effect(count)` directly into
/// `down_effect(plan)` via `effect! { bind; storage: ..., ... }` (single interpreter execution).
pub fn migrator_down_effect(
    migrator: &SqlMigrator,
    storage: &EffectConstruction<SqlEffectEnv, SqlError>,
    count: usize,
) -> Effect<usize, SqlError, SqlEffectEnv> {
    let body_storage = match storage.try_clone() {
        Ok(cloned) => cloned,
        Err(err) => return Effect::construction_refused(storage, err),
    };
    let mig = migrator.clone();
    effect! {
        bind;
        storage: storage,
        program: migrator.plan_down_effect(storage, count),
        body: move |plan| mig.down_effect(&body_storage, plan),
    }
}

/// Construct the lazy `Effect` inspecting dirty migration state and projecting to C-ABI metadata.
#[allow(clippy::result_large_err)]
pub fn migrator_inspect_dirty_effect(
    migrator: &SqlMigrator,
    storage: &EffectConstruction<SqlEffectEnv, SqlError>,
) -> Effect<SqlDirtyMigrationInfo, SqlError, SqlEffectEnv> {
    let body_storage = match storage.try_clone() {
        Ok(cloned) => cloned,
        Err(err) => return Effect::construction_refused(storage, err),
    };
    effect! {
        bind;
        storage: storage,
        program: migrator.inspect_dirty_effect(storage),
        body: move |dirty: Option<DirtyMigration>| {
            let projected = dirty.map_or_else(
                || Ok(SqlDirtyMigrationInfo::default()),
                |d| project_dirty(&d),
            );
            effect_from_result! {
                once;
                storage: &body_storage,
                result: projected,
            }
        },
    }
}

/// Construct the lazy `Effect` resolving a dirty migration using an explicit operator decision code.
pub fn migrator_recover_effect(
    migrator: &SqlMigrator,
    storage: &EffectConstruction<SqlEffectEnv, SqlError>,
    decision_code: u8,
) -> Effect<(), SqlError, SqlEffectEnv> {
    let applied = match decision_code {
        SQL_RECOVERY_STEP_APPLIED => true,
        SQL_RECOVERY_STEP_NOT_APPLIED => false,
        _ => {
            return effect_fail! {
                storage: storage,
                error: SqlError::Configuration(
                    "invalid migration recovery decision code".into(),
                ),
            };
        }
    };
    let assess_storage = match storage.try_clone() {
        Ok(cloned) => cloned,
        Err(err) => return Effect::construction_refused(storage, err),
    };
    migrator.recover_effect(
        storage,
        build_recover_assess(Some((assess_storage, applied))),
    )
}

/// Construct the lazy `Effect` running ephemeral `:memory:` Turso `SqlVerifier`.
pub fn verifier_catalog_effect(
    storage: &EffectConstruction<SqlEffectEnv, SqlError>,
    catalog: MigrationCatalog,
    queries: Vec<SqlVerificationQuery>,
    verify_reversibility: bool,
) -> Effect<SqlVerificationSummary, SqlError, SqlEffectEnv> {
    effect::effect_map! {
        program: SqlVerifier::verify_catalog_and_queries_effect(
            storage,
            catalog,
            queries,
            verify_reversibility,
        ),
        map: |report: SqlVerificationReport| SqlVerificationSummary {
            migrations_applied: report.migrations_applied,
            queries_verified: report.queries_verified,
            reversibility_verified: u8::from(report.reversibility_verified),
            pad: [0; 7],
        },
    }
}

/// Run `SqlMigrator::up_effect()` on `client`'s regional `RunFrames`.
///
/// # Errors
/// Propagates untouched `SqlError`.
#[allow(clippy::result_large_err)]
pub async fn run_migrator_up(
    client: &SqlBridgeInner,
    migrator: &SqlMigrator,
) -> Result<usize, SqlError> {
    let storage = client.construction().map_err(SqlError::Memory)?;
    client
        .run_sql_effect(migrator_up_effect(migrator, &storage))
        .await
}

/// Run `SqlMigrator::plan_down_effect(count)` + `down_effect(plan)` as one composed `Effect`
/// on `client`'s regional `RunFrames`.
///
/// # Errors
/// Propagates untouched `SqlError`.
#[allow(clippy::result_large_err)]
pub async fn run_migrator_down(
    client: &SqlBridgeInner,
    migrator: &SqlMigrator,
    count: usize,
) -> Result<usize, SqlError> {
    let storage = client.construction().map_err(SqlError::Memory)?;
    client
        .run_sql_effect(migrator_down_effect(migrator, &storage, count))
        .await
}

/// Run `SqlMigrator::inspect_dirty_effect()` on `client`'s regional `RunFrames`.
///
/// # Errors
/// Propagates untouched `SqlError`.
#[allow(clippy::result_large_err)]
pub async fn run_migrator_inspect_dirty(
    client: &SqlBridgeInner,
    migrator: &SqlMigrator,
) -> Result<SqlDirtyMigrationInfo, SqlError> {
    let storage = client.construction().map_err(SqlError::Memory)?;
    client
        .run_sql_effect(migrator_inspect_dirty_effect(migrator, &storage))
        .await
}

/// Run `SqlMigrator::recover_effect(...)` on `client`'s regional `RunFrames`.
///
/// # Errors
/// Returns `SqlError::Configuration` on invalid decision code, or untouched `SqlError`.
#[allow(clippy::result_large_err)]
pub async fn run_migrator_recover(
    client: &SqlBridgeInner,
    migrator: &SqlMigrator,
    decision_code: u8,
) -> Result<(), SqlError> {
    let storage = client.construction().map_err(SqlError::Memory)?;
    client
        .run_sql_effect(migrator_recover_effect(migrator, &storage, decision_code))
        .await
}

/// Project an untouched `DirtyMigration` record into fixed-size C-ABI `SqlDirtyMigrationInfo`.
#[allow(clippy::result_large_err)]
fn project_dirty(dirty: &DirtyMigration) -> Result<SqlDirtyMigrationInfo, SqlError> {
    let name_bytes = dirty.name().as_bytes();
    if name_bytes.len() > DIRTY_MIGRATION_NAME_BUF_LEN {
        return Err(SqlError::Memory(MemoryError::ValueTooLarge {
            requested: Bytes::new(name_bytes.len()),
            capacity: Bytes::new(DIRTY_MIGRATION_NAME_BUF_LEN),
        }));
    }
    let checksum = dirty.checksum();
    if checksum.len() > DIRTY_MIGRATION_CHECKSUM_BUF_LEN {
        return Err(SqlError::Memory(MemoryError::ValueTooLarge {
            requested: Bytes::new(checksum.len()),
            capacity: Bytes::new(DIRTY_MIGRATION_CHECKSUM_BUF_LEN),
        }));
    }
    let mut info = SqlDirtyMigrationInfo {
        version: dirty.version(),
        present: 1,
        direction: match dirty.direction() {
            MigrationDirection::Up => SQL_MIGRATION_DIR_UP,
            MigrationDirection::Down => SQL_MIGRATION_DIR_DOWN,
        },
        pad: [0; 6],
        name_len: name_bytes.len(),
        checksum_len: checksum.len(),
        name_buf: [0; DIRTY_MIGRATION_NAME_BUF_LEN],
        checksum_buf: [0; DIRTY_MIGRATION_CHECKSUM_BUF_LEN],
    };
    if let Some(dst) = info.name_buf.get_mut(..name_bytes.len()) {
        dst.copy_from_slice(name_bytes);
    }
    if let Some(dst) = info.checksum_buf.get_mut(..checksum.len()) {
        dst.copy_from_slice(checksum);
    }
    Ok(info)
}
