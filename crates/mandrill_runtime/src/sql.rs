//! Thin C-ABI export of `crates/effect_sql` + native Turso MVCC:
//! - Full `TursoConnectOptions` / `TursoPoolOptions` funded strictly from `REGION_SQL`
//! - `NativeSession` transaction/savepoint actors (ZERO raw `SAVEPOINT` SQL strings)
//! - True streaming `NativeCursor` with row-by-row pulling, `RowLimit`, and linearity
//! - Full `SqlMigrator` v2 (`no_tx`, custom journals, `MaintenanceProvider`, `DownPlan`)
//! - Non-interfering `effect_sql::observe` + redacted `SqlObservation` telemetry
//! - Ephemeral `:memory:` `SqlVerifier` catalog verification.

use crate::abi::{
    MANDRILL_EVENT_FLAG_SQL_CURSOR, MANDRILL_EVENT_FLAG_SQL_EXEC_SUMMARY,
    MANDRILL_EVENT_FLAG_SQL_MIGRATION_PLAN, MANDRILL_EVENT_FLAG_SQL_ROWSET,
    MANDRILL_EVENT_FLAG_SQL_TX, MandrillBorrowedSlice, MandrillEvent, MandrillEventKind,
    MandrillSqlCell, MandrillSqlDirtyMigrationInfo, MandrillSqlObservationSnapshot,
    MandrillSqlParam, MandrillSqlParamKind, MandrillSqlVerificationReport, MandrillStatus,
};
use crate::ffi::{BridgeResult, RegionalHandleTable, map_memory_status, read_slice, read_slice_utf8};
use crate::runtime::{MandrillRuntimeEnv, MandrillRuntimeInner};
use crate::sql_config::{
    AssembledSqlClient, PreparedSqlRegionBundle, ValidatedPoolConfig, assemble_sql_client,
    build_pool_options, connect_turso_pool_effect, prepare_sql_region_bundle,
    validate_legacy_pool_open,
};
use crate::sql_cursor::{
    ActorQueueSpec, CursorCommand, LiveCursorEntry, RegionalActorQueue, SqlCursorOtel,
    collect_cursor_rowset_effect, drive_cursor_actor_effect, exit_to_result, extract_single_row,
    request_actor_effect, take_prepared_command_effect, try_build_sql_statement,
    try_stage_prepared_sql_statement,
};
use crate::sql_migrate::{
    MigrationLogEntry, OwnedMigrationSpec, RuntimeMaintenanceProvider, SqlMigrationPlanSnapshot,
    build_migration_catalog, dirty_migration_to_abi, log_migration_applied, log_migration_failed,
    verify_catalog_effect,
};
use crate::sql_telemetry::{
    MandrillSqlObserver, SqlOpTelemetryMeta, mandrill_status_code_str, wrap_observed,
};
use crate::tokio_ops::await_with_prepared_timeout;
use effect::memory::{MetadataLock, RegionAllocator, RegionId, RunFrames};
use effect::{
    Deferred, Effect, EffectConstruction, Exit, LogLevel, PreparedQueue, effect, effect_future,
    effect_map, effect_map_error, effect_try_future, effect_try_sync,
};
use effect_sql::sqlx::{
    PreparedTursoRowMemoryError, TursoConnectOptions, TursoPool, TursoPoolOptions,
};
use effect_sql::{
    Identifier, NativeSession, PreparedSqlBatchItem, PreparedSqlBatchPool,
    PreparedSqlRowsPool, PreparedSqlStatementPool, RecoveryDecision,
    SqlClient, SqlError, SqlKernel, SqlOperation, SqlStatement, SqlTransactionMode,
    SqlVerificationQuery, sql,
};
use effect_tracing::SinkFieldValue;
use std::error::Error as StdError;
use std::num::NonZeroUsize;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::{Duration, Instant};

const SQL_CURSOR_OP_BASE: u64 = 0x8100_0000_0000_0000;
const REGION_SQL_TX_QUEUE: RegionId = RegionId::named("mandrill.sql.tx_queue");
const REGION_SQL_CURSOR_QUEUE: RegionId = RegionId::named("mandrill.sql.cursor_queue");
const TX_QUEUE_CAPACITY: NonZeroUsize = NonZeroUsize::MIN.saturating_add(15);
const TX_QUEUE_PRODUCERS: usize = 8;
const CURSOR_QUEUE_CAPACITY: NonZeroUsize = NonZeroUsize::MIN.saturating_add(7);
const CURSOR_QUEUE_PRODUCERS: usize = 4;

fn close_actor_queue<T: Send + 'static>(q: RegionalActorQueue<T>) {
    q.close();
}

/// Owned typed SQL parameter decoded from C-ABI `MandrillSqlParam`.
#[derive(Clone)]
pub enum OwnedSqlParam {
    Null,
    Int64(i64),
    Float64(f64),
    Bool(bool),
    Text(String),
    Blob(Vec<u8>),
}

/// Owned SQL result cell with stable backing bytes for `MandrillSqlCell.bytes`.
pub enum OwnedSqlCell {
    Null,
    Int64(i64),
    Float64(f64),
    Bool(bool),
    Text(Box<[u8]>),
    Blob(Box<[u8]>),
}

/// Dynamic single-cell SQL scalar decoded via `SqlClient::scalar` (`sql! { scalar; ... }`).
pub struct DynamicSqlScalar(pub OwnedSqlCell);

impl effect_sql::sqlx::Type<effect_sql::sqlx::Turso> for DynamicSqlScalar {
    fn type_info() -> effect_sql::sqlx::TursoTypeInfo {
        effect_sql::sqlx::TursoTypeInfo::new("ANY")
    }

    fn compatible(_ty: &effect_sql::sqlx::TursoTypeInfo) -> bool {
        true
    }
}

impl<'r> effect_sql::sqlx::Decode<'r, effect_sql::sqlx::Turso> for DynamicSqlScalar {
    fn decode(
        value: effect_sql::sqlx::TursoValueRef<'r>,
    ) -> Result<Self, effect_sql::sqlx::error::BoxDynError> {
        use effect_sql::sqlx::{Decode, Turso, TypeInfo, ValueRef};
        if value.is_null() {
            return Ok(Self(OwnedSqlCell::Null));
        }
        let type_name = value.type_info().name().to_ascii_uppercase();
        if (type_name == "BOOLEAN" || type_name == "BOOL")
            && let Ok(b) = <bool as Decode<'r, Turso>>::decode(value)
        {
            return Ok(Self(OwnedSqlCell::Bool(b)));
        }
        if type_name.contains("INT")
            && let Ok(v) = <i64 as Decode<'r, Turso>>::decode(value)
        {
            return Ok(Self(OwnedSqlCell::Int64(v)));
        }
        if (type_name.contains("REAL")
            || type_name.contains("FLOAT")
            || type_name.contains("DOUB"))
            && let Ok(v) = <f64 as Decode<'r, Turso>>::decode(value)
        {
            return Ok(Self(OwnedSqlCell::Float64(v)));
        }
        if type_name.contains("BLOB")
            && let Ok(v) = <Vec<u8> as Decode<'r, Turso>>::decode(value)
        {
            return Ok(Self(OwnedSqlCell::Blob(v.into_boxed_slice())));
        }
        if let Ok(s) = <String as Decode<'r, Turso>>::decode(value) {
            return Ok(Self(OwnedSqlCell::Text(s.into_bytes().into_boxed_slice())));
        }
        if let Ok(v) = <i64 as Decode<'r, Turso>>::decode(value) {
            return Ok(Self(OwnedSqlCell::Int64(v)));
        }
        if let Ok(v) = <f64 as Decode<'r, Turso>>::decode(value) {
            return Ok(Self(OwnedSqlCell::Float64(v)));
        }
        let blob = <Vec<u8> as Decode<'r, Turso>>::decode(value)?;
        Ok(Self(OwnedSqlCell::Blob(blob.into_boxed_slice())))
    }
}

/// Retained immutable rowset until `mandrill_sql_rowset_release`.
pub struct SqlRowset {
    pub col_names: Vec<String>,
    pub rows: Vec<Vec<OwnedSqlCell>>,
}

/// Retained DML/DDL execution summary until `mandrill_sql_take_exec_summary`.
#[derive(Clone, Copy)]
pub struct SqlExecSummary {
    pub rows_affected: u64,
    pub last_insert_rowid: i64,
}

#[derive(Clone, Copy)]
pub enum SavepointOp {
    Create,
    Release,
    RollbackTo,
}

enum TxCommand {
    Exec {
        sql: String,
        params: Vec<OwnedSqlParam>,
        reply: Deferred<SqlExecSummary, MandrillStatus>,
    },
    Query {
        sql: String,
        params: Vec<OwnedSqlParam>,
        reply: Deferred<SqlRowset, MandrillStatus>,
    },
    CloneActiveSession {
        reply: Deferred<NativeSession, MandrillStatus>,
    },
    Savepoint {
        name: String,
        op: SavepointOp,
        reply: Deferred<(), MandrillStatus>,
    },
    Commit {
        reply: Deferred<(), MandrillStatus>,
    },
    Rollback {
        reply: Deferred<(), MandrillStatus>,
    },
}

/// Unified observed SQL `Effect` paired with its pool's `REGION_SQL` `RunFrames`.
pub struct ObservedSqlEffect<A: Send + 'static> {
    pub program: Effect<A, MandrillStatus, MandrillRuntimeEnv>,
    pub frames: RunFrames,
}

struct LivePool {
    client: SqlClient,
    pool: TursoPool,
    obs_storage: EffectConstruction<MandrillRuntimeEnv, MandrillStatus>,
    obs_run_frames: RunFrames,
    statement_pool: Option<Arc<PreparedSqlStatementPool>>,
    batch_pool: Option<Arc<PreparedSqlBatchPool>>,
    batch_rows_pool: Option<Arc<PreparedSqlRowsPool<PreparedSqlBatchItem<()>>>>,
    maintenance_lock: Arc<AtomicBool>,
    is_read_only: bool,
    is_replica: bool,
    max_rows_limit: usize,
}

struct PoolExecContext {
    client: SqlClient,
    kernel: SqlKernel,
    obs_storage: Option<EffectConstruction<MandrillRuntimeEnv, MandrillStatus>>,
    obs_run_frames: RunFrames,
    statement_pool: Option<Arc<PreparedSqlStatementPool>>,
    batch_pool: Option<Arc<PreparedSqlBatchPool>>,
    batch_rows_pool: Option<Arc<PreparedSqlRowsPool<PreparedSqlBatchItem<()>>>>,
    maintenance_lock: Arc<AtomicBool>,
    is_read_only: bool,
    is_replica: bool,
    max_rows_limit: usize,
}

struct LiveTxEntry {
    pool_id: u64,
    queue: RegionalActorQueue<TxCommand>,
}

/// Complete `effect_sql` state owned by `MandrillRuntimeInner`, backed strictly by `REGION_SQL`.
pub struct SqlState {
    env: Arc<MandrillRuntimeEnv>,
    alloc: Option<RegionAllocator<'static>>,
    observer: Arc<MandrillSqlObserver>,
    pools: RegionalHandleTable<LivePool>,
    txs: RegionalHandleTable<LiveTxEntry>,
    cursors: RegionalHandleTable<LiveCursorEntry>,
    rowsets: RegionalHandleTable<Arc<SqlRowset>>,
    exec_summaries: RegionalHandleTable<SqlExecSummary>,
    migration_plans: RegionalHandleTable<SqlMigrationPlanSnapshot>,
    next_id: AtomicU64,
}

struct PreparedMigrator {
    migrator: effect_sql::SqlMigrator,
    catalog: effect_sql::MigrationCatalog,
    obs_storage: Option<EffectConstruction<MandrillRuntimeEnv, MandrillStatus>>,
    obs_run_frames: RunFrames,
}

struct TxPoolObs {
    pool_id: u64,
    queue: RegionalActorQueue<TxCommand>,
    obs: Option<EffectConstruction<MandrillRuntimeEnv, MandrillStatus>>,
    frames: RunFrames,
}

type LaunchedTxActor = (
    u64,
    Deferred<(), MandrillStatus>,
    RegionalActorQueue<TxCommand>,
);

type PoolObsParts = (
    Option<EffectConstruction<MandrillRuntimeEnv, MandrillStatus>>,
    RunFrames,
);

struct TxActorSpec {
    pool_id: u64,
    kernel: SqlKernel,
    mode: SqlTransactionMode,
    max_rows_limit: usize,
    tx_id: u64,
    cmd_rx: RegionalActorQueue<TxCommand>,
    ready_for_actor: Deferred<(), MandrillStatus>,
}

struct TxSessionMeta {
    pool_id: u64,
    tx_id: u64,
    tx_started: Instant,
    max_rows_limit: usize,
}

struct LaunchedCursorActor {
    cursor_id: u64,
    pool_id: u64,
    tx_id: u64,
    ready: Deferred<(), MandrillStatus>,
    cmd_queue: RegionalActorQueue<CursorCommand>,
}

struct CursorActorSpec {
    pool_id: u64,
    tx_id: u64,
    session: NativeSession,
    owns_session: bool,
    stmt: effect_sql::SqlStatement,
    max_rows: usize,
}

impl SqlState {
    #[must_use]
    pub fn new(env: Arc<MandrillRuntimeEnv>, alloc: Option<RegionAllocator<'static>>) -> Self {
        let observer = Arc::new(MandrillSqlObserver::new(Arc::clone(&env)));
        Self {
            env,
            alloc,
            observer,
            pools: RegionalHandleTable::new(),
            txs: RegionalHandleTable::new(),
            cursors: RegionalHandleTable::new(),
            rowsets: RegionalHandleTable::new(),
            exec_summaries: RegionalHandleTable::new(),
            migration_plans: RegionalHandleTable::new(),
            next_id: AtomicU64::new(1),
        }
    }

    const fn require_alloc(&self) -> BridgeResult<&RegionAllocator<'static>> {
        match &self.alloc {
            Some(alloc) => Ok(alloc),
            None => Err((MandrillStatus::SubsystemDisabled, "sql partition disabled")),
        }
    }

    /// Borrow an open `SqlKernel` for cross-subsystem reuse (`identity.rs`).
    pub fn pool_kernel(&self, pool_id: u64) -> BridgeResult<SqlKernel> {
        self.pools
            .get_with(&pool_id, |p| p.client.kernel().clone())
            .ok_or((MandrillStatus::NotFound, "SQL pool not found"))
    }

    /// Snapshot redacted `SqlObservation` counters atomically.
    #[must_use]
    pub fn telemetry_snapshot(&self) -> MandrillSqlObservationSnapshot {
        self.observer.snapshot()
    }

    fn pool_context(&self, pool_id: u64) -> BridgeResult<PoolExecContext> {
        self.pools
            .get_with(&pool_id, |p| {
                let obs_run_frames = p
                    .obs_run_frames
                    .try_clone()
                    .map_err(|e| (map_memory_status(e), "SQL obs_run_frames clone refused"))?;
                Ok(PoolExecContext {
                    client: p.client.clone(),
                    kernel: p.client.kernel().clone(),
                    obs_storage: p.obs_storage.try_clone().ok(),
                    obs_run_frames,
                    statement_pool: p.statement_pool.clone(),
                    batch_pool: p.batch_pool.clone(),
                    batch_rows_pool: p.batch_rows_pool.clone(),
                    maintenance_lock: Arc::clone(&p.maintenance_lock),
                    is_read_only: p.is_read_only,
                    is_replica: p.is_replica,
                    max_rows_limit: p.max_rows_limit,
                })
            })
            .ok_or((MandrillStatus::NotFound, "SQL pool not found"))?
    }

    fn pool_obs_parts(&self, pool_id: u64) -> BridgeResult<PoolObsParts> {
        let from_pool = self.pools.get_with(&pool_id, |p| {
            (p.obs_storage.try_clone().ok(), p.obs_run_frames.try_clone())
        });
        match from_pool {
            Some((obs, Ok(frames))) => Ok((obs, frames)),
            Some((_, Err(e))) => Err((map_memory_status(e), "SQL obs_run_frames clone refused")),
            None => {
                let frames = self
                    .env
                    .run_frames
                    .try_clone()
                    .map_err(|e| (map_memory_status(e), "SQL fallback RunFrames clone refused"))?;
                Ok((None, frames))
            }
        }
    }

    fn has_open_cursor_for_tx(&self, tx_id: u64) -> bool {
        self.cursors
            .with_entries(|entries| entries.iter().any(|(_, entry)| entry.tx_id == tx_id))
    }

    fn has_open_cursor_for_pool(&self, pool_id: u64) -> bool {
        self.cursors
            .with_entries(|entries| entries.iter().any(|(_, entry)| entry.pool_id == pool_id))
    }

    fn close_pool_bounded(&self, pool: TursoPool) {
        let Ok(sleep) = self.env.prepared_clock.reserve_sleep(Duration::from_secs(3)) else {
            return;
        };
        let eff: Effect<(), MandrillStatus, MandrillRuntimeEnv> = effect_try_future! {
            once;
            body: move |cancel| async move {
                let _ = await_with_prepared_timeout(pool.close(), sleep, cancel).await;
                Ok::<(), MandrillStatus>(())
            },
            on_error: core::convert::identity,
        };
        let _ = self.env.block_on_framed(&eff);
    }

    /// Deterministically close cursors, roll back open transactions, release regional tables,
    /// and close all Turso pools before `PreparedMemory::seal()`.
    pub fn shutdown(&self) {
        self.cursors.drain_each(|_, entry| entry.queue.close());
        self.txs.drain_each(|_, entry| entry.queue.close());
        self.rowsets.clear_and_release();
        self.exec_summaries.clear_and_release();
        self.migration_plans.clear_and_release();
        self.pools.drain_each(|_, live| {
            self.close_pool_bounded(live.pool.clone());
            drop(live);
        });
    }

    /// Open a native Turso pool with legacy defaults, strictly budgeted from `REGION_SQL`.
    pub fn pool_open(
        &self,
        rt: &MandrillRuntimeInner,
        url: &str,
        max_connections: u32,
        enable_mvcc: bool,
    ) -> BridgeResult<u64> {
        let cfg = validate_legacy_pool_open(url, max_connections, enable_mvcc)?;
        self.pool_open_validated(rt, cfg)
    }

    /// Open a native Turso pool with full validated R13 options strictly budgeted from `REGION_SQL`.
    pub fn pool_open_validated(
        &self,
        rt: &MandrillRuntimeInner,
        cfg: ValidatedPoolConfig,
    ) -> BridgeResult<u64> {
        let alloc = self.require_alloc()?;
        let is_read_only = cfg.is_read_only();
        let is_replica = cfg.is_replica();
        let is_wal = cfg.is_wal();
        let is_encrypted = cfg.is_encrypted();
        let max_conns = cfg.max_connections;
        let max_rows_limit = cfg.max_rows_limit;
        let assembled = self.connect_and_assemble_pool(
            rt,
            prepare_sql_region_bundle(rt, &cfg)?,
            build_pool_options(&cfg),
            cfg.connect_options,
        )?;
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let live = {
            let pool = assembled.client.kernel().pool().clone();
            LivePool {
                client: assembled.client,
                pool,
                obs_storage: assembled.obs_storage,
                obs_run_frames: assembled.obs_run_frames,
                statement_pool: assembled.statement_pool,
                batch_pool: assembled.batch_pool,
                batch_rows_pool: assembled.batch_rows_pool,
                maintenance_lock: Arc::new(AtomicBool::new(false)),
                is_read_only,
                is_replica,
                max_rows_limit,
            }
        };
        if let Err((st, msg, rejected)) = self.pools.try_insert_in(
            alloc,
            self.env.handle_capacity(),
            id,
            live,
            "SQL pool handle table capacity exhausted",
        ) {
            self.close_pool_bounded(rejected.pool.clone());
            drop(rejected);
            return Err((st, msg));
        }
        self.env.otel_emit_borrowed(
            LogLevel::Info,
            "effect_sql::client",
            "sql.pool.opened",
            &[
                (
                    "pool",
                    SinkFieldValue::I64(i64::try_from(id).unwrap_or(i64::MAX)),
                ),
                ("max_conns", SinkFieldValue::I64(i64::from(max_conns))),
                ("wal", SinkFieldValue::Bool(is_wal)),
                ("encrypted", SinkFieldValue::Bool(is_encrypted)),
            ],
        );
        Ok(id)
    }

    fn connect_and_assemble_pool(
        &self,
        rt: &MandrillRuntimeInner,
        bundle: PreparedSqlRegionBundle,
        pool_opts: TursoPoolOptions,
        connect_options: TursoConnectOptions,
    ) -> BridgeResult<AssembledSqlClient> {
        let connect_eff = connect_turso_pool_effect(pool_opts, connect_options);
        let pool_on_err = rt.run_sync_effect(&connect_eff, "SQL pool open failed")?;
        drop(connect_eff);
        let res = assemble_sql_client(pool_on_err.clone(), bundle);
        match res {
            Ok(a) => {
                drop(pool_on_err);
                Ok(a)
            }
            Err(st) => {
                self.close_pool_bounded(pool_on_err);
                Err((st, "SQL client assembly failed"))
            }
        }
    }

    /// Close an open Turso pool cleanly (rejecting with `Conflict` if any cursors remain open).
    pub fn pool_close(&self, _rt: &MandrillRuntimeInner, pool_id: u64) -> BridgeResult<()> {
        if self.has_open_cursor_for_pool(pool_id) {
            return Err((
                MandrillStatus::Conflict,
                "cannot close SQL pool while cursors are open",
            ));
        }
        let live = self
            .pools
            .remove(&pool_id)
            .ok_or((MandrillStatus::NotFound, "SQL pool not found"))?;
        loop {
            let next_tx = self.txs.with_entries(|entries| {
                entries
                    .iter()
                    .find_map(|(id, entry)| (entry.pool_id == pool_id).then_some(*id))
            });
            let Some(tx_id) = next_tx else {
                break;
            };
            if let Some(tx_entry) = self.txs.remove(&tx_id) {
                tx_entry.queue.close();
            }
        }
        let frames = live
            .obs_run_frames
            .try_clone()
            .map_err(|e| (map_memory_status(e), "SQL obs_run_frames clone refused"))?;
        let pool = live.pool.clone();
        let eff = effect_try_future! {
            once;
            body: move |_cancel| async move {
                pool.close().await;
                Ok::<(), MandrillStatus>(())
            },
            on_error: core::convert::identity,
        };
        self.run_sql_sync(
            ObservedSqlEffect {
                program: eff,
                frames,
            },
            "SQL pool close failed",
        )?;
        self.env.otel_emit_borrowed(
            LogLevel::Info,
            "effect_sql::client",
            "sql.pool.closed",
            &[(
                "pool",
                SinkFieldValue::I64(i64::try_from(pool_id).unwrap_or(i64::MAX)),
            )],
        );
        drop(live);
        Ok(())
    }

    // -----------------------------------------------------------------------
    // Unified Framed `Effect` Builders — Migrations (v1 & v2) & SqlVerifier
    // -----------------------------------------------------------------------

    fn prepare_migrator(
        &self,
        pool_id: u64,
        journal: &str,
        specs: &[OwnedMigrationSpec],
        allow_maintenance: bool,
    ) -> BridgeResult<PreparedMigrator> {
        let ctx = self.pool_context(pool_id)?;
        if ctx.is_read_only || ctx.is_replica {
            return Err((
                MandrillStatus::ReplicaNotAuthoritative,
                "read-only or replica SQL pool cannot execute migrations",
            ));
        }
        let catalog = build_migration_catalog(journal, specs, map_sql_error)?;
        let mut migrator = sql! { migrator; kernel: ctx.kernel, catalog: catalog.clone() }
            .map_err(|e| (map_sql_error(&e), "SqlMigrator::new failed"))?;
        if allow_maintenance {
            migrator = migrator.with_maintenance(Arc::new(RuntimeMaintenanceProvider::new(
                ctx.maintenance_lock,
            )));
        }
        Ok(PreparedMigrator {
            migrator,
            catalog,
            obs_storage: ctx.obs_storage,
            obs_run_frames: ctx.obs_run_frames,
        })
    }

    /// Build ONE observed `Effect` applying forward migrations via `effect_sql::SqlMigrator`.
    pub fn make_migrate_up_effect(
        &self,
        pool_id: u64,
        journal: &str,
        specs: &[OwnedMigrationSpec],
        allow_maintenance: bool,
    ) -> BridgeResult<ObservedSqlEffect<usize>> {
        let PreparedMigrator {
            migrator,
            obs_storage,
            obs_run_frames,
            ..
        } = self.prepare_migrator(pool_id, journal, specs, allow_maintenance)?;
        let entries: Vec<MigrationLogEntry> = specs
            .iter()
            .map(|s| MigrationLogEntry {
                version: s.version,
                name: s.description.clone(),
                no_tx: s.no_tx,
            })
            .collect();
        let env_log = Arc::clone(&self.env);
        let inner = effect_try_future! {
            once;
            body: move |_cancel| async move {
                let started = Instant::now();
                let pending_versions = migrator.plan_up().await.ok();
                match sql! { migrate_up; migrator: migrator }.await {
                    Ok(applied_count) => {
                        let dur_ms = started.elapsed().as_secs_f64() * 1_000.0;
                        if applied_count > 0 {
                            if let Some(pending) = pending_versions {
                                for ver in pending.into_iter().take(applied_count) {
                                    if let Some(entry) = entries.iter().find(|e| e.version == ver) {
                                        log_migration_applied(&env_log, "up", entry, dur_ms);
                                    }
                                }
                            } else if let Some(entry) = entries.last() {
                                log_migration_applied(&env_log, "up", entry, dur_ms);
                            }
                        }
                        Ok(applied_count)
                    }
                    Err(e) => {
                        let st = map_sql_error(&e);
                        let dur_ms = started.elapsed().as_secs_f64() * 1_000.0;
                        let first_entry = pending_versions
                            .as_ref()
                            .and_then(|p| p.first())
                            .and_then(|ver| entries.iter().find(|entry| entry.version == *ver))
                            .or_else(|| entries.first());
                        log_migration_failed(&env_log, "up", first_entry, st, dur_ms);
                        Err(st)
                    }
                }
            },
            on_error: core::convert::identity,
        };
        let mut meta = SqlOpTelemetryMeta::minimal(pool_id, 0, "migrate.up");
        meta.suppress_failure_log = true;
        Ok(ObservedSqlEffect {
            program: wrap_observed(
                obs_storage.as_ref(),
                &self.observer,
                SqlOperation::Migration,
                meta,
                inner,
                |n| u64::try_from(*n).ok(),
            ),
            frames: obs_run_frames,
        })
    }

    /// Build ONE observed `Effect` reverting migrations via `effect_sql::SqlMigrator::down`.
    pub fn make_migrate_down_effect(
        &self,
        pool_id: u64,
        journal: &str,
        specs: &[OwnedMigrationSpec],
        target_version: Option<i64>,
        step_count: Option<usize>,
        allow_maintenance: bool,
    ) -> BridgeResult<ObservedSqlEffect<usize>> {
        let PreparedMigrator {
            migrator,
            catalog,
            obs_storage,
            obs_run_frames,
        } = self.prepare_migrator(pool_id, journal, specs, allow_maintenance)?;
        let entries: Vec<MigrationLogEntry> = specs
            .iter()
            .map(|s| MigrationLogEntry {
                version: s.version,
                name: s.description.clone(),
                no_tx: s.no_tx,
            })
            .collect();
        let env_log = Arc::clone(&self.env);
        let inner = effect_try_future! {
            once;
            body: move |_cancel| async move {
                run_migrate_down_async(
                    migrator,
                    catalog,
                    &entries,
                    target_version,
                    step_count,
                    &env_log,
                )
                .await
            },
            on_error: core::convert::identity,
        };
        let mut meta = SqlOpTelemetryMeta::minimal(pool_id, 0, "migrate.down");
        meta.suppress_failure_log = true;
        Ok(ObservedSqlEffect {
            program: wrap_observed(
                obs_storage.as_ref(),
                &self.observer,
                SqlOperation::Migration,
                meta,
                inner,
                |n| u64::try_from(*n).ok(),
            ),
            frames: obs_run_frames,
        })
    }

    /// Build ONE observed `Effect` inspecting pending, dirty detail, and `DownPlan::versions()`.
    pub fn make_migrate_plan_effect(
        self: &Arc<Self>,
        pool_id: u64,
        journal: &str,
        specs: &[OwnedMigrationSpec],
        down_count: usize,
    ) -> BridgeResult<ObservedSqlEffect<u64>> {
        let _ = self.require_alloc()?;
        let PreparedMigrator {
            migrator,
            obs_storage,
            obs_run_frames,
            ..
        } = self.prepare_migrator(pool_id, journal, specs, false)?;
        let state = Arc::clone(self);
        let inner = effect_try_future! {
            once;
            body: move |_cancel| async move {
                let dirty = migrator
                    .inspect_dirty()
                    .await
                    .map_err(|e| map_sql_error(&e))?;
                let snap = if let Some(d) = dirty {
                    SqlMigrationPlanSnapshot {
                        pending_count: 0,
                        dirty: dirty_migration_to_abi(&d),
                        down_versions: Vec::new(),
                    }
                } else {
                    let pending = migrator.plan_up().await.map_err(|e| map_sql_error(&e))?;
                    let down_versions = if down_count > 0 {
                        let down_plan = migrator
                            .plan_down(down_count)
                            .await
                            .map_err(|e| map_sql_error(&e))?;
                        down_plan.versions().collect()
                    } else {
                        Vec::new()
                    };
                    SqlMigrationPlanSnapshot {
                        pending_count: pending.len(),
                        dirty: MandrillSqlDirtyMigrationInfo::empty(),
                        down_versions,
                    }
                };
                state.insert_migration_plan(snap)
            },
            on_error: core::convert::identity,
        };
        Ok(ObservedSqlEffect {
            program: wrap_observed(
                obs_storage.as_ref(),
                &self.observer,
                SqlOperation::Migration,
                SqlOpTelemetryMeta::minimal(pool_id, 0, "migrate.plan"),
                inner,
                |_| None,
            ),
            frames: obs_run_frames,
        })
    }

    /// Build ONE observed `Effect` reconciling a dirty migration via `SqlMigrator::recover`.
    pub fn make_migrate_recover_effect(
        &self,
        pool_id: u64,
        journal: &str,
        specs: &[OwnedMigrationSpec],
        step_applied: bool,
    ) -> BridgeResult<ObservedSqlEffect<()>> {
        let PreparedMigrator {
            migrator,
            obs_storage,
            obs_run_frames,
            ..
        } = self.prepare_migrator(pool_id, journal, specs, false)?;
        let inner = effect_try_future! {
            once;
            body: move |_cancel| async move {
                let decision = if step_applied {
                    RecoveryDecision::StepApplied
                } else {
                    RecoveryDecision::StepNotApplied
                };
                migrator
                    .recover(move |_dirty, _conn| Box::pin(async move { Ok(decision) }))
                    .await
                    .map_err(|e| map_sql_error(&e))
            },
            on_error: core::convert::identity,
        };
        Ok(ObservedSqlEffect {
            program: wrap_observed(
                obs_storage.as_ref(),
                &self.observer,
                SqlOperation::Migration,
                SqlOpTelemetryMeta::minimal(pool_id, 0, "migrate.recover"),
                inner,
                |()| None,
            ),
            frames: obs_run_frames,
        })
    }

    /// Verify a migration catalog and queries against an ephemeral `:memory:` Turso DB via `SqlVerifier`.
    pub fn verify_catalog(
        rt: &MandrillRuntimeInner,
        journal: &str,
        specs: &[OwnedMigrationSpec],
        queries: Vec<SqlVerificationQuery>,
        verify_reversibility: bool,
    ) -> BridgeResult<MandrillSqlVerificationReport> {
        let catalog = build_migration_catalog(journal, specs, map_sql_error)?;
        let sql_frames = rt.sql.pools.with_entries(|entries| {
            entries
                .first()
                .and_then(|(_, pool)| pool.obs_run_frames.try_clone().ok())
        });
        let eff = verify_catalog_effect(
            catalog,
            queries,
            verify_reversibility,
            Arc::clone(&rt.env),
        );
        match sql_frames {
            Some(frames) => rt.sql.run_sql_sync(
                ObservedSqlEffect {
                    program: eff,
                    frames,
                },
                "SQL catalog verification failed",
            ),
            None => rt.run_sync_effect(&eff, "SQL catalog verification failed"),
        }
    }

    // -----------------------------------------------------------------------
    // Direct Pool Execution & Query Effects (`NativeSession` + `SqlObservation`)
    // -----------------------------------------------------------------------

    /// Build ONE observed `Effect` executing a direct pool DML/DDL statement with
    /// guaranteed `NativeSession::close` across all 5 `Exit` channels.
    pub fn make_pool_exec_effect(
        &self,
        pool_id: u64,
        sql_text: String,
        params: Vec<OwnedSqlParam>,
    ) -> BridgeResult<ObservedSqlEffect<SqlExecSummary>> {
        let ctx = self.pool_context(pool_id)?;
        let meta = SqlOpTelemetryMeta {
            pool_id,
            tx_id: 0,
            name: "pool.exec",
            stmt_sql: Some(sql_text.clone()),
            param_count: params.len(),
            suppress_failure_log: false,
        };
        let inner = with_pool_session_effect(ctx.kernel, move |session| {
            exec_on_session_effect(session, sql_text, params)
        });
        Ok(ObservedSqlEffect {
            program: wrap_observed(
                ctx.obs_storage.as_ref(),
                &self.observer,
                SqlOperation::Execute,
                meta,
                inner,
                |s| Some(s.rows_affected),
            ),
            frames: ctx.obs_run_frames,
        })
    }

    /// Build ONE observed `Effect` executing a direct pool query honoring `max_rows_limit`
    /// with guaranteed `NativeSession::close` across all 5 `Exit` channels.
    pub fn make_pool_query_effect(
        self: &Arc<Self>,
        pool_id: u64,
        sql_text: String,
        params: Vec<OwnedSqlParam>,
    ) -> BridgeResult<ObservedSqlEffect<u64>> {
        let _ = self.require_alloc()?;
        let ctx = self.pool_context(pool_id)?;
        let max_rows = ctx.max_rows_limit;
        let cursor_otel = Some(SqlCursorOtel {
            env: Arc::clone(&self.env),
            cursor_id: 0,
        });
        let meta = SqlOpTelemetryMeta {
            pool_id,
            tx_id: 0,
            name: "pool.query",
            stmt_sql: Some(sql_text.clone()),
            param_count: params.len(),
            suppress_failure_log: false,
        };
        let state = Arc::clone(self);
        let inner = with_pool_session_effect(ctx.kernel, move |session| {
            let query_eff = query_on_session_effect(session, sql_text, params, max_rows, cursor_otel);
            effect! {
                bind;
                program: query_eff,
                body: move |rowset: SqlRowset| {
                    let state_ins = Arc::clone(&state);
                    effect_try_sync! {
                        once;
                        body: move || state_ins.insert_rowset(rowset),
                        on_error: core::convert::identity,
                    }
                },
            }
        });
        let state_cnt = Arc::clone(self);
        Ok(ObservedSqlEffect {
            program: wrap_observed(
                ctx.obs_storage.as_ref(),
                &self.observer,
                SqlOperation::Query,
                meta,
                inner,
                move |rs_id| {
                    state_cnt
                        .rowset_dims(*rs_id)
                        .ok()
                        .map(|(rows, _)| u64::from(rows))
                },
            ),
            frames: ctx.obs_run_frames,
        })
    }

    /// Build ONE observed `Effect` executing an optional single-row pool query, staging through
    /// `PreparedSqlStatementPool` when enabled on the pool and streaming strictly via `NativeCursor`.
    pub fn make_pool_query_first_effect(
        self: &Arc<Self>,
        pool_id: u64,
        sql_text: &str,
        params: &[OwnedSqlParam],
    ) -> BridgeResult<ObservedSqlEffect<Option<u64>>> {
        let _ = self.require_alloc()?;
        let ctx = self.pool_context(pool_id)?;
        let stmt = if let Some(pool) = ctx.statement_pool.as_deref() {
            match try_stage_prepared_sql_statement(pool, sql_text, params)
                .map_err(|st| (st, "invalid SQL first query statement"))?
            {
                Some(prepared) => prepared
                    .materialize()
                    .map_err(|e| (map_sql_error(&e), "prepared SQL materialize failed"))?,
                None => try_build_sql_statement(sql_text, params)
                    .map_err(|st| (st, "invalid SQL first query statement"))?,
            }
        } else {
            try_build_sql_statement(sql_text, params)
                .map_err(|st| (st, "invalid SQL first query statement"))?
        };
        let cursor_otel = Some(SqlCursorOtel {
            env: Arc::clone(&self.env),
            cursor_id: 0,
        });
        let meta = SqlOpTelemetryMeta {
            pool_id,
            tx_id: 0,
            name: "pool.first",
            stmt_sql: Some(sql_text.to_owned()),
            param_count: params.len(),
            suppress_failure_log: false,
        };
        let state = Arc::clone(self);
        let inner = with_pool_session_effect(ctx.client.kernel().clone(), move |session| {
            let state_ins = Arc::clone(&state);
            let open_cursor = effect_try_future! {
                once;
                body: move |_cancel| async move {
                    session
                        .incremental_cursor(stmt)
                        .await
                        .map_err(|e| map_sql_error(&e))
                },
                on_error: core::convert::identity,
            };
            effect! {
                bind;
                program: open_cursor,
                body: move |mut cursor: effect_sql::NativeCursor| {
                    let state_row = Arc::clone(&state_ins);
                    let row_otel = cursor_otel.as_ref().map(SqlCursorOtel::clone_shared);
                    effect_try_future! {
                        once;
                        body: move |_cancel| async move {
                            let next = cursor.next_row().await;
                            let _ = cursor.close().await;
                            let row_opt = match next {
                                Ok(Some(row)) => Some(extract_single_row(&row, row_otel.as_ref())?),
                                Ok(None) => None,
                                Err(e) => return Err(map_sql_error(&e)),
                            };
                            row_opt.map(|rs| state_row.insert_rowset(rs)).transpose()
                        },
                        on_error: core::convert::identity,
                    }
                },
            }
        });
        Ok(ObservedSqlEffect {
            program: wrap_observed(
                ctx.obs_storage.as_ref(),
                &self.observer,
                SqlOperation::First,
                meta,
                inner,
                |opt| Some(u64::from(opt.is_some())),
            ),
            frames: ctx.obs_run_frames,
        })
    }

    /// Build ONE observed `Effect` executing a required ordinal-0 scalar pool query strictly via
    /// `SqlClient::scalar` (`sql! { scalar; ... }`), staging through `PreparedSqlStatementPool`
    /// when enabled on the pool.
    pub fn make_pool_query_scalar_effect(
        self: &Arc<Self>,
        pool_id: u64,
        sql_text: &str,
        params: &[OwnedSqlParam],
    ) -> BridgeResult<ObservedSqlEffect<u64>> {
        let _ = self.require_alloc()?;
        let ctx = self.pool_context(pool_id)?;
        let staged = match ctx.statement_pool.as_deref() {
            Some(pool) => try_stage_prepared_sql_statement(pool, sql_text, params)
                .map_err(|st| (st, "invalid SQL scalar query statement"))?,
            None => None,
        };
        let raw_eff: Effect<Option<DynamicSqlScalar>, SqlError, MandrillRuntimeEnv> =
            if let Some(prepared_stmt) = staged {
                sql! {
                    scalar;
                    client: ctx.client,
                    statement: prepared_stmt,
                }
            } else {
                let stmt = try_build_sql_statement(sql_text, params)
                    .map_err(|st| (st, "invalid SQL scalar query statement"))?;
                sql! {
                    scalar;
                    client: ctx.client,
                    statement: stmt,
                }
            };
        let mapped = effect_map_error! {
            program: raw_eff,
            map: |e: SqlError| map_sql_error(&e),
        };
        let state = Arc::clone(self);
        let inner = effect! {
            bind;
            program: mapped,
            body: move |scalar: Option<DynamicSqlScalar>| {
                let state_ins = Arc::clone(&state);
                effect_try_sync! {
                    once;
                    body: move || {
                        let cell = scalar.map_or(OwnedSqlCell::Null, |s| s.0);
                        state_ins.insert_rowset(SqlRowset {
                            col_names: vec![String::from("scalar")],
                            rows: vec![vec![cell]],
                        })
                    },
                    on_error: core::convert::identity,
                }
            },
        };
        let meta = SqlOpTelemetryMeta {
            pool_id,
            tx_id: 0,
            name: "pool.scalar",
            stmt_sql: Some(sql_text.to_owned()),
            param_count: params.len(),
            suppress_failure_log: false,
        };
        Ok(ObservedSqlEffect {
            program: wrap_observed(
                ctx.obs_storage.as_ref(),
                &self.observer,
                SqlOperation::Scalar,
                meta,
                inner,
                |_| Some(1),
            ),
            frames: ctx.obs_run_frames,
        })
    }

    /// Build ONE observed `Effect` executing an ordered batch of bound statements, staging
    /// statements through `PreparedSqlStatementPool` when enabled on the pool.
    pub fn make_pool_exec_batch_effect(
        &self,
        pool_id: u64,
        statements: &[(String, Vec<OwnedSqlParam>)],
    ) -> BridgeResult<ObservedSqlEffect<SqlExecSummary>> {
        let ctx = self.pool_context(pool_id)?;
        let built = build_batch_sql_statements(statements, ctx.statement_pool.as_deref())
            .map_err(|e| (map_sql_error(&e), "invalid SQL batch statement"))?;
        let batch_len = built.len();
        let env_log = Arc::clone(&self.env);
        let inner = with_pool_session_effect(ctx.client.kernel().clone(), move |session| {
            effect_try_future! {
                once;
                body: move |_cancel| async move {
                    let mut rows_affected: u64 = 0;
                    let mut last_insert_rowid: i64 = 0;
                    for (idx, stmt) in built.into_iter().enumerate() {
                        match session.execute(stmt).await {
                            Ok(res) => {
                                rows_affected = rows_affected.saturating_add(res.rows_affected());
                                last_insert_rowid = res.last_insert_rowid();
                            }
                            Err(e) => {
                                let st = map_sql_error(&e);
                                log_batch_failed(&env_log, pool_id, batch_len, idx, st);
                                return Err(st);
                            }
                        }
                    }
                    Ok(SqlExecSummary {
                        rows_affected,
                        last_insert_rowid,
                    })
                },
                on_error: core::convert::identity,
            }
        });
        let mut meta = SqlOpTelemetryMeta::minimal(pool_id, 0, "pool.batch");
        meta.suppress_failure_log = true;
        Ok(ObservedSqlEffect {
            program: wrap_observed(
                ctx.obs_storage.as_ref(),
                &self.observer,
                SqlOperation::Batch,
                meta,
                inner,
                |s| Some(s.rows_affected),
            ),
            frames: ctx.obs_run_frames,
        })
    }

    /// Build ONE observed `Effect` executing an atomic prepared SQL batch strictly via
    /// `PreparedSqlStatementPool` + `PreparedSqlBatchPool` + `SqlTransactionMode::Concurrent`
    /// (`sql! { prepared_batch; ... }`).
    pub fn make_pool_exec_batch_atomic_effect(
        &self,
        pool_id: u64,
        statements: &[(String, Vec<OwnedSqlParam>)],
    ) -> BridgeResult<ObservedSqlEffect<SqlExecSummary>> {
        let ctx = self.pool_context(pool_id)?;
        let (Some(stmt_pool), Some(batch_pool), Some(_batch_rows_pool)) =
            (ctx.statement_pool, ctx.batch_pool, ctx.batch_rows_pool)
        else {
            return Err((
                MandrillStatus::InvalidConfig,
                "atomic prepared SQL batch requires prepared_sessions > 0 in MandrillSqlPoolOpenConfig",
            ));
        };
        let mut staged = Vec::with_capacity(statements.len());
        let mut materialized = Vec::with_capacity(statements.len());
        for (sql_text, params) in statements {
            let Some(stmt) = try_stage_prepared_sql_statement(&stmt_pool, sql_text, params)
                .map_err(|st| (st, "invalid SQL atomic batch statement"))?
            else {
                return Err((
                    MandrillStatus::NoSlot,
                    "PreparedSqlStatementPool capacity exhausted for atomic SQL batch",
                ));
            };
            materialized.push(
                stmt.materialize()
                    .map_err(|e| (map_sql_error(&e), "prepared batch materialize failed"))?,
            );
            staged.push(stmt);
        }
        let batch = sql! {
            prepared_batch;
            pool: batch_pool,
            statements(staged);
        }
        .map_err(|e| {
            (
                map_sql_error(&SqlError::PreparedStatement(e)),
                "PreparedSqlBatchPool capacity exhausted",
            )
        })?;
        let env_log = Arc::clone(&self.env);
        let inner = with_pool_session_effect(ctx.client.kernel().clone(), move |session| {
            effect_try_future! {
                once;
                body: move |_cancel| async move {
                    let _batch_guard = batch;
                    exec_atomic_batch_on_session(&session, pool_id, materialized, &env_log).await
                },
                on_error: core::convert::identity,
            }
        });
        let mut meta = SqlOpTelemetryMeta::minimal(pool_id, 0, "pool.batch_atomic");
        meta.suppress_failure_log = true;
        Ok(ObservedSqlEffect {
            program: wrap_observed(
                ctx.obs_storage.as_ref(),
                &self.observer,
                SqlOperation::Batch,
                meta,
                inner,
                |s| Some(s.rows_affected),
            ),
            frames: ctx.obs_run_frames,
        })
    }

    // -----------------------------------------------------------------------
    // Transaction & Savepoint Actor (`NativeSession`, ZERO Raw Savepoint SQL)
    // -----------------------------------------------------------------------

    fn build_tx_actor_effect(
        self: &Arc<Self>,
        spec: TxActorSpec,
    ) -> Effect<(), MandrillStatus, MandrillRuntimeEnv> {
        let state_clean = Arc::clone(self);
        let actor_state = Arc::new(MetadataLock::new(Some(spec)));
        effect_future! {
            exit_with_context;
            body: move |env_tx: Arc<MandrillRuntimeEnv>, ctx| {
                let state_clean = Arc::clone(&state_clean);
                let actor_state = Arc::clone(&actor_state);
                async move {
                    let Some(spec) = actor_state.with(Option::take) else {
                        return Exit::Fail(MandrillStatus::Closed);
                    };
                    let TxActorSpec {
                        pool_id,
                        kernel,
                        mode,
                        max_rows_limit,
                        tx_id,
                        cmd_rx,
                        ready_for_actor,
                    } = spec;
                    let Ok(root) = kernel.session().await.map_err(|e| {
                        let _ = env_tx.complete_deferred_now(&ready_for_actor, Exit::Fail(map_sql_error(&e)));
                    }) else {
                        drop(ready_for_actor);
                        let _ = state_clean.txs.remove(&tx_id);
                        cmd_rx.close();
                        return Exit::Success(());
                    };
                    let tx_started = Instant::now();
                    let (settle_reply, settle_res) = {
                        let tx = match root.begin_with_mode(mode).await {
                            Ok(t) => t,
                            Err(e) => {
                                let _ = root.close().await;
                                drop(root);
                                let _ = env_tx.complete_deferred_now(&ready_for_actor, Exit::Fail(map_sql_error(&e)));
                                drop(ready_for_actor);
                                let _ = state_clean.txs.remove(&tx_id);
                                cmd_rx.close();
                                return Exit::Success(());
                            }
                        };
                        log_tx_begin(&env_tx, pool_id, tx_id, mode);
                        let _ = env_tx.complete_deferred_now(&ready_for_actor, Exit::Success(()));
                        drop(ready_for_actor);
                        let tx_meta = TxSessionMeta {
                            pool_id,
                            tx_id,
                            tx_started,
                            max_rows_limit,
                        };
                        match cmd_rx.queue.try_clone() {
                            Ok(rx_q) => {
                                let drive_exit = effect! {
                                    run_in_context;
                                    context: ctx,
                                    program: drive_tx_session_effect(tx, tx_meta, rx_q),
                                    environment: Arc::clone(&env_tx),
                                }
                                .await;
                                exit_to_result(drive_exit).unwrap_or_else(|st| (None, Err(st)))
                            }
                            Err(e) => {
                                let _ = tx.rollback().await;
                                drop(tx);
                                (None, Err(map_memory_status(e)))
                            }
                        }
                    };
                    let _ = root.close().await;
                    drop(root);
                    if let Some(reply) = settle_reply {
                        finish_tx_reply(&env_tx, &reply, settle_res);
                        drop(reply);
                    }
                    let _ = state_clean.txs.remove(&tx_id);
                    cmd_rx.close();
                    Exit::Success(())
                }
            },
        }
    }

    /// Build ONE observed `Effect` opening a `NativeSession` transaction actor.
    pub fn make_tx_begin_effect(
        self: &Arc<Self>,
        pool_id: u64,
        mode_raw: u32,
    ) -> BridgeResult<ObservedSqlEffect<u64>> {
        let _ = self.require_alloc()?;
        let mode = parse_tx_mode(mode_raw)?;
        let ctx = self.pool_context(pool_id)?;
        let actor_frames = ctx
            .obs_run_frames
            .try_clone()
            .map_err(|e| (map_memory_status(e), "SQL obs_run_frames clone refused"))?;
        let state = Arc::clone(self);
        let kernel = ctx.kernel;
        let max_rows = ctx.max_rows_limit;
        let inner = effect_try_future! {
            once;
            body: move |cancel| async move {
                let (tx_id, ready, cmd_queue) = state.launch_tx_actor(
                    pool_id,
                    kernel,
                    mode,
                    max_rows,
                    actor_frames,
                )?;
                let cmd_q = {
                    let queue_guard = effect::effect_drop_guard! {
                        value: cmd_queue,
                        cleanup: close_actor_queue::<TxCommand>,
                    };
                    exit_to_result(state.env.await_deferred(&ready, cancel).await)?;
                    core::mem::DropGuard::dismiss(queue_guard)
                };
                let alloc = state.require_alloc().map_err(|(st, _)| st)?;
                if let Err((st, _, rejected)) = state.txs.try_insert_in(
                    alloc,
                    state.env.handle_capacity(),
                    tx_id,
                    LiveTxEntry {
                        pool_id,
                        queue: cmd_q,
                    },
                    "SQL transaction handle table capacity exhausted",
                ) {
                    rejected.queue.close();
                    return Err(st);
                }
                Ok(tx_id)
            },
            on_error: core::convert::identity,
        };
        Ok(ObservedSqlEffect {
            program: wrap_observed(
                ctx.obs_storage.as_ref(),
                &self.observer,
                SqlOperation::Transaction,
                SqlOpTelemetryMeta::minimal(pool_id, 0, "tx.begin"),
                inner,
                |_| None,
            ),
            frames: ctx.obs_run_frames,
        })
    }

    fn launch_tx_actor(
        self: &Arc<Self>,
        pool_id: u64,
        kernel: SqlKernel,
        mode: SqlTransactionMode,
        max_rows: usize,
        actor_frames: RunFrames,
    ) -> Result<LaunchedTxActor, MandrillStatus> {
        let alloc = self.require_alloc().map_err(|(st, _)| st)?;
        let cmd_queue = RegionalActorQueue::<TxCommand>::prepare(
            alloc,
            ActorQueueSpec {
                region: REGION_SQL_TX_QUEUE,
                capacity: TX_QUEUE_CAPACITY,
                producers: TX_QUEUE_PRODUCERS,
                takers: 1,
                label: "SQL tx queue memory refused",
            },
        )?;
        let ready = Deferred::<(), MandrillStatus>::new();
        let tx_id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let env = Arc::clone(&self.env);
        let actor = self.build_tx_actor_effect(TxActorSpec {
            pool_id,
            kernel,
            mode,
            max_rows_limit: max_rows,
            tx_id,
            cmd_rx: match cmd_queue.try_clone() {
                Ok(q) => q,
                Err(st) => {
                    cmd_queue.close();
                    return Err(st);
                }
            },
            ready_for_actor: ready.clone(),
        });
        let ready_on_exit = ready.clone();
        let env_on_exit = Arc::clone(&env);
        let (trace_hi, trace_lo, span_id) = crate::otel::call_trace_triplet();
        if let Err((st, _)) = self.env.spawn_tracked_async_op_with_trace(
            crate::event_ring::InFlightMeta {
                op_id: crate::event_ring::SQL_TX_OP_BASE | tx_id,
                subsystem: "sql",
                label: "tx_actor",
                resource_id: tx_id,
                trace_id_hi: trace_hi,
                trace_id_lo: trace_lo,
                span_id,
            },
            async move {
                let exit = effect! {
                    run_with_frames;
                    program: actor,
                    environment: env,
                    frames: actor_frames,
                }
                .await;
                let fail_status = match exit {
                    Exit::Success(()) => MandrillStatus::Closed,
                    Exit::Fail(st) => st,
                    Exit::Interrupted => MandrillStatus::Cancelled,
                    Exit::Die(d) => d
                        .memory_error()
                        .map_or(MandrillStatus::InternalDefect, map_memory_status),
                    Exit::FinalizationFailed(_) => MandrillStatus::InternalDefect,
                };
                let _ = env_on_exit.complete_deferred_now(&ready_on_exit, Exit::Fail(fail_status));
            },
        ) {
            cmd_queue.close();
            return Err(st);
        }
        Ok((tx_id, ready, cmd_queue))
    }

    fn tx_pool_obs(&self, tx_id: u64) -> BridgeResult<TxPoolObs> {
        let (pool_id, queue) = self
            .txs
            .get_with(&tx_id, |entry| {
                entry
                    .queue
                    .try_clone()
                    .map(|q| (entry.pool_id, q))
                    .map_err(|st| (st, "SQL tx queue clone refused"))
            })
            .ok_or((MandrillStatus::NotFound, "SQL transaction not found"))??;
        let (obs, frames) = self.pool_obs_parts(pool_id)?;
        Ok(TxPoolObs {
            pool_id,
            queue,
            obs,
            frames,
        })
    }

    pub fn make_tx_exec_effect(
        &self,
        tx_id: u64,
        sql_text: String,
        params: Vec<OwnedSqlParam>,
    ) -> BridgeResult<ObservedSqlEffect<SqlExecSummary>> {
        let TxPoolObs {
            pool_id,
            queue,
            obs,
            frames,
        } = self.tx_pool_obs(tx_id)?;
        let meta = SqlOpTelemetryMeta {
            pool_id,
            tx_id,
            name: "tx.exec",
            stmt_sql: Some(sql_text.clone()),
            param_count: params.len(),
            suppress_failure_log: false,
        };
        let reply = Deferred::<SqlExecSummary, MandrillStatus>::new();
        let inner = request_actor_effect(
            Arc::clone(&self.env),
            queue,
            TxCommand::Exec {
                sql: sql_text,
                params,
                reply: reply.clone(),
            },
            reply,
        )
        .map_err(|st| (st, "SQL tx queue clone refused"))?;
        Ok(ObservedSqlEffect {
            program: wrap_observed(
                obs.as_ref(),
                &self.observer,
                SqlOperation::Execute,
                meta,
                inner,
                |s| Some(s.rows_affected),
            ),
            frames,
        })
    }

    pub fn make_tx_query_effect(
        self: &Arc<Self>,
        tx_id: u64,
        sql_text: String,
        params: Vec<OwnedSqlParam>,
    ) -> BridgeResult<ObservedSqlEffect<u64>> {
        let _ = self.require_alloc()?;
        let TxPoolObs {
            pool_id,
            queue,
            obs,
            frames,
        } = self.tx_pool_obs(tx_id)?;
        let meta = SqlOpTelemetryMeta {
            pool_id,
            tx_id,
            name: "tx.query",
            stmt_sql: Some(sql_text.clone()),
            param_count: params.len(),
            suppress_failure_log: false,
        };
        let state = Arc::clone(self);
        let reply = Deferred::<SqlRowset, MandrillStatus>::new();
        let req = request_actor_effect(
            Arc::clone(&self.env),
            queue,
            TxCommand::Query {
                sql: sql_text,
                params,
                reply: reply.clone(),
            },
            reply,
        )
        .map_err(|st| (st, "SQL tx queue clone refused"))?;
        let inner = effect! {
            bind;
            program: req,
            body: move |rowset: SqlRowset| {
                let state_ins = Arc::clone(&state);
                effect_try_sync! {
                    once;
                    body: move || state_ins.insert_rowset(rowset),
                    on_error: core::convert::identity,
                }
            },
        };
        let state_cnt = Arc::clone(self);
        Ok(ObservedSqlEffect {
            program: wrap_observed(
                obs.as_ref(),
                &self.observer,
                SqlOperation::Query,
                meta,
                inner,
                move |rs_id| {
                    state_cnt
                        .rowset_dims(*rs_id)
                        .ok()
                        .map(|(rows, _)| u64::from(rows))
                },
            ),
            frames,
        })
    }

    pub fn make_tx_savepoint_effect(
        &self,
        tx_id: u64,
        name: &str,
        op: SavepointOp,
    ) -> BridgeResult<ObservedSqlEffect<()>> {
        let validated = Identifier::new(name)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid SQL savepoint identifier"))?;
        let quoted = validated.quoted().to_owned();
        let TxPoolObs {
            pool_id,
            queue,
            obs,
            frames,
        } = self.tx_pool_obs(tx_id)?;
        let reply = Deferred::<(), MandrillStatus>::new();
        let inner = request_actor_effect(
            Arc::clone(&self.env),
            queue,
            TxCommand::Savepoint {
                name: quoted,
                op,
                reply: reply.clone(),
            },
            reply,
        )
        .map_err(|st| (st, "SQL tx queue clone refused"))?;
        let op_name = match op {
            SavepointOp::Create => "tx.savepoint.create",
            SavepointOp::Release => "tx.savepoint.release",
            SavepointOp::RollbackTo => "tx.savepoint.rollback_to",
        };
        Ok(ObservedSqlEffect {
            program: wrap_observed(
                obs.as_ref(),
                &self.observer,
                SqlOperation::Savepoint,
                SqlOpTelemetryMeta::minimal(pool_id, tx_id, op_name),
                inner,
                |()| None,
            ),
            frames,
        })
    }

    pub fn make_tx_settle_effect(
        &self,
        tx_id: u64,
        commit: bool,
    ) -> BridgeResult<ObservedSqlEffect<()>> {
        if self.has_open_cursor_for_tx(tx_id) {
            return Err((
                MandrillStatus::Conflict,
                "cannot settle SQL transaction while cursors are open",
            ));
        }
        let LiveTxEntry { pool_id, queue } = self
            .txs
            .remove(&tx_id)
            .ok_or((MandrillStatus::NotFound, "SQL transaction not found"))?;
        let (obs, frames) = self.pool_obs_parts(pool_id)?;
        let req = {
            let reply = Deferred::<(), MandrillStatus>::new();
            let cmd = if commit {
                TxCommand::Commit {
                    reply: reply.clone(),
                }
            } else {
                TxCommand::Rollback {
                    reply: reply.clone(),
                }
            };
            request_actor_effect(Arc::clone(&self.env), queue, cmd, reply)
                .map_err(|st| (st, "SQL tx queue clone refused"))?
        };
        let op_name = if commit { "tx.commit" } else { "tx.rollback" };
        let program = wrap_observed(
            obs.as_ref(),
            &self.observer,
            SqlOperation::Transaction,
            SqlOpTelemetryMeta::minimal(pool_id, tx_id, op_name),
            req,
            |()| None,
        );
        drop(obs);
        Ok(ObservedSqlEffect { program, frames })
    }

    // -----------------------------------------------------------------------
    // True Streaming `NativeCursor` Operations (Row-by-Row, Zero `fetch_all`)
    // -----------------------------------------------------------------------

    fn resolve_cursor_target(
        &self,
        pool_id: u64,
        tx_id: u64,
    ) -> BridgeResult<(u64, Option<RegionalActorQueue<TxCommand>>, PoolExecContext)> {
        if tx_id == 0 {
            let ctx = self.pool_context(pool_id)?;
            return Ok((pool_id, None, ctx));
        }
        let (tx_pool_id, queue) = self
            .txs
            .get_with(&tx_id, |entry| {
                entry
                    .queue
                    .try_clone()
                    .map(|q| (entry.pool_id, q))
                    .map_err(|st| (st, "SQL tx queue clone refused"))
            })
            .ok_or((MandrillStatus::NotFound, "SQL transaction not found"))??;
        if pool_id != 0 && pool_id != tx_pool_id {
            return Err((
                MandrillStatus::InvalidArg,
                "cursor pool_id does not match active tx_id",
            ));
        }
        let ctx = self.pool_context(tx_pool_id)?;
        Ok((tx_pool_id, Some(queue), ctx))
    }

    fn acquire_cursor_session_effect(
        &self,
        kernel: SqlKernel,
        tx_queue: Option<RegionalActorQueue<TxCommand>>,
    ) -> Result<Effect<(NativeSession, bool), MandrillStatus, MandrillRuntimeEnv>, MandrillStatus>
    {
        if let Some(q) = tx_queue {
            let reply = Deferred::<NativeSession, MandrillStatus>::new();
            let req = request_actor_effect(
                Arc::clone(&self.env),
                q,
                TxCommand::CloneActiveSession {
                    reply: reply.clone(),
                },
                reply,
            )?;
            Ok(effect_map! {
                program: req,
                map: |cloned| (cloned, false),
            })
        } else {
            Ok(effect_try_future! {
                once;
                body: move |_cancel| async move {
                    let s = kernel.session().await.map_err(|e| map_sql_error(&e))?;
                    Ok((s, true))
                },
                on_error: core::convert::identity,
            })
        }
    }

    /// Open a streaming `effect_sql::NativeCursor` on a pool (`tx_id == 0`) or transaction (`tx_id != 0`).
    pub fn make_cursor_open_effect(
        self: &Arc<Self>,
        pool_id: u64,
        tx_id: u64,
        sql_text: &str,
        params: &[OwnedSqlParam],
        max_rows: u64,
    ) -> BridgeResult<ObservedSqlEffect<u64>> {
        let _ = self.require_alloc()?;
        let (effective_pool_id, tx_queue, ctx) = self.resolve_cursor_target(pool_id, tx_id)?;
        let actor_frames = ctx
            .obs_run_frames
            .try_clone()
            .map_err(|e| (map_memory_status(e), "SQL obs_run_frames clone refused"))?;
        let req_limit = usize::try_from(max_rows)
            .map_err(|_| (MandrillStatus::InvalidArg, "cursor max_rows overflow"))?;
        let effective_limit = if req_limit > 0 {
            req_limit
        } else {
            ctx.max_rows_limit
        };
        let stmt = try_build_sql_statement(sql_text, params)
            .map_err(|st| (st, "invalid cursor SQL statement"))?;
        let acquire_eff = self
            .acquire_cursor_session_effect(ctx.kernel, tx_queue)
            .map_err(|st| (st, "SQL cursor session acquisition refused"))?;
        let state = Arc::clone(self);
        let open_parts = Arc::new(MetadataLock::new(Some((stmt, actor_frames))));
        let inner = effect! {
            bind;
            program: acquire_eff,
            body: move |(session, owns_session): (NativeSession, bool)| {
                let Some((stmt, actor_frames)) = open_parts.with(Option::take) else {
                    return effect_try_sync! {
                        once;
                        body: move || Err::<u64, MandrillStatus>(MandrillStatus::Closed),
                        on_error: core::convert::identity,
                    };
                };
                state.spawn_cursor_actor_effect(
                    CursorActorSpec {
                        pool_id: effective_pool_id,
                        tx_id,
                        session,
                        owns_session,
                        stmt,
                        max_rows: effective_limit,
                    },
                    actor_frames,
                )
            },
        };
        let meta = SqlOpTelemetryMeta {
            pool_id: effective_pool_id,
            tx_id,
            name: "cursor.open",
            stmt_sql: Some(sql_text.to_owned()),
            param_count: params.len(),
            suppress_failure_log: false,
        };
        Ok(ObservedSqlEffect {
            program: wrap_observed(
                ctx.obs_storage.as_ref(),
                &self.observer,
                SqlOperation::Fold,
                meta,
                inner,
                |_| None,
            ),
            frames: ctx.obs_run_frames,
        })
    }

    fn build_cursor_actor_effect(
        self: &Arc<Self>,
        cursor_id: u64,
        spec: CursorActorSpec,
        cmd_rx: RegionalActorQueue<CursorCommand>,
        ready_actor: Deferred<(), MandrillStatus>,
    ) -> Effect<(), MandrillStatus, MandrillRuntimeEnv> {
        let state_clean = Arc::clone(self);
        let actor_state = Arc::new(MetadataLock::new(Some((spec, cmd_rx, ready_actor))));
        effect_future! {
            exit_with_context;
            body: move |env_cur: Arc<MandrillRuntimeEnv>, ctx| {
                let state_clean = Arc::clone(&state_clean);
                let actor_state = Arc::clone(&actor_state);
                async move {
                    let Some((spec, cmd_rx, ready_actor)) = actor_state.with(Option::take) else {
                        return Exit::Fail(MandrillStatus::Closed);
                    };
                    let CursorActorSpec {
                        session,
                        owns_session,
                        stmt,
                        max_rows,
                        ..
                    } = spec;
                    let Ok(rx_q) = cmd_rx.queue.try_clone() else {
                        if owns_session {
                            let _ = session.close().await;
                        }
                        drop(session);
                        let _ = env_cur.complete_deferred_now(&ready_actor, Exit::Fail(MandrillStatus::Closed));
                        drop(ready_actor);
                        let _ = state_clean.cursors.remove(&cursor_id);
                        cmd_rx.close();
                        return Exit::Success(());
                    };
                    let cursor_otel = Some(SqlCursorOtel {
                        env: Arc::clone(&env_cur),
                        cursor_id,
                    });
                    match session.incremental_cursor(stmt).await {
                        Ok(cursor) => {
                            let _ = env_cur.complete_deferred_now(&ready_actor, Exit::Success(()));
                            drop(ready_actor);
                            let _ = effect! {
                                run_in_context;
                                context: ctx,
                                program: drive_cursor_actor_effect(
                                    cursor,
                                    owns_session.then_some(session),
                                    max_rows,
                                    rx_q,
                                    cursor_otel,
                                ),
                                environment: Arc::clone(&env_cur),
                            }
                            .await;
                        }
                        Err(e) => {
                            if owns_session {
                                let _ = session.close().await;
                            }
                            drop(session);
                            let _ = env_cur
                                .complete_deferred_now(&ready_actor, Exit::Fail(map_sql_error(&e)));
                            drop(ready_actor);
                        }
                    }
                    let _ = state_clean.cursors.remove(&cursor_id);
                    cmd_rx.close();
                    Exit::Success(())
                }
            },
        }
    }

    fn launch_cursor_actor(
        self: &Arc<Self>,
        spec: CursorActorSpec,
        actor_frames: RunFrames,
    ) -> Result<LaunchedCursorActor, MandrillStatus> {
        let alloc = self.require_alloc().map_err(|(st, _)| st)?;
        let pool_id = spec.pool_id;
        let tx_id = spec.tx_id;
        let cmd_queue = RegionalActorQueue::<CursorCommand>::prepare(
            alloc,
            ActorQueueSpec {
                region: REGION_SQL_CURSOR_QUEUE,
                capacity: CURSOR_QUEUE_CAPACITY,
                producers: CURSOR_QUEUE_PRODUCERS,
                takers: 1,
                label: "SQL cursor queue memory refused",
            },
        )?;
        let actor_queue = match cmd_queue.try_clone() {
            Ok(q) => q,
            Err(st) => {
                cmd_queue.close();
                return Err(st);
            }
        };
        let ready = Deferred::<(), MandrillStatus>::new();
        let cursor_id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let env = Arc::clone(&self.env);
        let actor =
            self.build_cursor_actor_effect(cursor_id, spec, actor_queue, ready.clone());
        let (trace_hi, trace_lo, span_id) = crate::otel::call_trace_triplet();
        if let Err((st, _)) = self.env.spawn_tracked_async_op_with_trace(
            crate::event_ring::InFlightMeta {
                op_id: SQL_CURSOR_OP_BASE | cursor_id,
                subsystem: "sql",
                label: "cursor_actor",
                resource_id: cursor_id,
                trace_id_hi: trace_hi,
                trace_id_lo: trace_lo,
                span_id,
            },
            async move {
                let _ = effect! {
                    run_with_frames;
                    program: actor,
                    environment: env,
                    frames: actor_frames,
                }
                .await;
            },
        ) {
            cmd_queue.close();
            return Err(st);
        }
        Ok(LaunchedCursorActor {
            cursor_id,
            pool_id,
            tx_id,
            ready,
            cmd_queue,
        })
    }

    fn spawn_cursor_actor_effect(
        self: &Arc<Self>,
        spec: CursorActorSpec,
        actor_frames: RunFrames,
    ) -> Effect<u64, MandrillStatus, MandrillRuntimeEnv> {
        let state = Arc::clone(self);
        let launch_res = self.launch_cursor_actor(spec, actor_frames);
        effect_try_future! {
            once;
            body: move |cancel| async move {
                let LaunchedCursorActor {
                    cursor_id,
                    pool_id,
                    tx_id,
                    ready,
                    cmd_queue,
                } = launch_res?;
                let cmd_q = {
                    let queue_guard = effect::effect_drop_guard! {
                        value: cmd_queue,
                        cleanup: close_actor_queue::<CursorCommand>,
                    };
                    exit_to_result(state.env.await_deferred(&ready, cancel).await)?;
                    core::mem::DropGuard::dismiss(queue_guard)
                };
                let alloc = state.require_alloc().map_err(|(st, _)| st)?;
                if let Err((st, _, rejected)) = state.cursors.try_insert_in(
                    alloc,
                    state.env.handle_capacity(),
                    cursor_id,
                    LiveCursorEntry {
                        pool_id,
                        tx_id,
                        queue: cmd_q,
                    },
                    "SQL cursor handle table capacity exhausted",
                ) {
                    rejected.queue.close();
                    return Err(st);
                }
                Ok(cursor_id)
            },
            on_error: core::convert::identity,
        }
    }

    /// Pull ONE row from an open streaming `NativeCursor` (`Ok(Some(rowset_id))` or `Ok(None)` EOF).
    pub fn make_cursor_next_effect(
        self: &Arc<Self>,
        cursor_id: u64,
    ) -> BridgeResult<ObservedSqlEffect<Option<u64>>> {
        let _ = self.require_alloc()?;
        let (pool_id, queue) = self
            .cursors
            .get_with(&cursor_id, |entry| {
                entry
                    .queue
                    .try_clone()
                    .map(|q| (entry.pool_id, q))
                    .map_err(|st| (st, "SQL cursor queue clone refused"))
            })
            .ok_or((MandrillStatus::NotFound, "SQL cursor not found"))??;
        let (obs, frames) = self.pool_obs_parts(pool_id)?;
        let state = Arc::clone(self);
        let reply = Deferred::<Option<SqlRowset>, MandrillStatus>::new();
        let req = request_actor_effect(
            Arc::clone(&self.env),
            queue,
            CursorCommand::Next {
                reply: reply.clone(),
            },
            reply,
        )
        .map_err(|st| (st, "SQL cursor queue clone refused"))?;
        let inner = effect! {
            bind;
            program: req,
            body: move |opt_row: Option<SqlRowset>| {
                let state_ins = Arc::clone(&state);
                effect_try_sync! {
                    once;
                    body: move || opt_row.map(|rs| state_ins.insert_rowset(rs)).transpose(),
                    on_error: core::convert::identity,
                }
            },
        };
        Ok(ObservedSqlEffect {
            program: wrap_observed(
                obs.as_ref(),
                &self.observer,
                SqlOperation::Fold,
                SqlOpTelemetryMeta::minimal(pool_id, 0, "cursor.next"),
                inner,
                |opt| Some(u64::from(opt.is_some())),
            ),
            frames,
        })
    }

    /// Close an open streaming `NativeCursor` synchronously and release its session/lane guard.
    pub fn cursor_close(&self, _rt: &MandrillRuntimeInner, cursor_id: u64) -> BridgeResult<()> {
        let entry = self
            .cursors
            .remove(&cursor_id)
            .ok_or((MandrillStatus::NotFound, "SQL cursor not found"))?;
        let (_, frames) = self.pool_obs_parts(entry.pool_id)?;
        let reply = Deferred::<(), MandrillStatus>::new();
        let eff = request_actor_effect(
            Arc::clone(&self.env),
            entry.queue,
            CursorCommand::Close {
                reply: reply.clone(),
            },
            reply,
        )
        .map_err(|st| (st, "SQL cursor queue clone refused"))?;
        self.run_sql_sync(
            ObservedSqlEffect {
                program: eff,
                frames,
            },
            "SQL cursor close failed",
        )
    }

    // -----------------------------------------------------------------------
    // Unified EventRing Async Dispatcher & Retained Result Tables
    // -----------------------------------------------------------------------

    /// Execute a unified observed SQL `Effect` synchronously on its `REGION_SQL` `RunFrames`.
    pub fn run_sql_sync<A: Send + 'static>(
        &self,
        observed: ObservedSqlEffect<A>,
        label: &'static str,
    ) -> BridgeResult<A> {
        let ObservedSqlEffect { program, frames } = observed;
        match self.env.block_on_with_frames(&program, frames) {
            Exit::Success(val) => Ok(val),
            Exit::Fail(st) => Err((st, label)),
            Exit::Interrupted => Err((MandrillStatus::Cancelled, label)),
            Exit::Die(d) => Err((
                d.memory_error()
                    .map_or(MandrillStatus::InternalDefect, map_memory_status),
                label,
            )),
            Exit::FinalizationFailed(_) => Err((MandrillStatus::InternalDefect, label)),
        }
    }

    /// Spawn ANY unified SQL `Effect` onto `rt.env.tasks` using its `REGION_SQL` `RunFrames`
    /// and deliver ONE `MandrillEventKind::SqlOpComplete` onto `EventRing`.
    pub fn spawn_sql_effect<A: Send + 'static>(
        self: &Arc<Self>,
        op_id: u64,
        event_flags: u32,
        observed: ObservedSqlEffect<A>,
        on_success: impl FnOnce(&Self, A) -> (u64, u64) + Send + 'static,
    ) -> BridgeResult<()> {
        let ObservedSqlEffect { program, frames } = observed;
        let env = Arc::clone(&self.env);
        let state = Arc::clone(self);
        let (trace_hi, trace_lo, span_id) = crate::otel::call_trace_triplet();
        let label = match event_flags {
            MANDRILL_EVENT_FLAG_SQL_ROWSET => "query",
            MANDRILL_EVENT_FLAG_SQL_TX => "tx_begin",
            MANDRILL_EVENT_FLAG_SQL_EXEC_SUMMARY => "exec",
            MANDRILL_EVENT_FLAG_SQL_MIGRATION_PLAN => "migrate",
            MANDRILL_EVENT_FLAG_SQL_CURSOR => "cursor",
            _ => "op",
        };
        self.env.spawn_tracked_async_op_with_trace(
            crate::event_ring::InFlightMeta {
                op_id,
                subsystem: "sql",
                label,
                resource_id: 0,
                trace_id_hi: trace_hi,
                trace_id_lo: trace_lo,
                span_id,
            },
            async move {
                let exit = {
                    let run_program = program;
                    effect! {
                        run_with_frames;
                        program: run_program,
                        environment: Arc::clone(&env),
                        frames: frames,
                    }
                    .await
                };
                let (status, resource_id, aux_id) = match exit {
                    Exit::Success(val) => {
                        let (res, aux) = on_success(&state, val);
                        (MandrillStatus::Ok, res, aux)
                    }
                    Exit::Fail(st) => (st, 0, 0),
                    Exit::Interrupted => (MandrillStatus::Cancelled, 0, 0),
                    Exit::Die(d) => (
                        d.memory_error()
                            .map_or(MandrillStatus::InternalDefect, map_memory_status),
                        0,
                        0,
                    ),
                    Exit::FinalizationFailed(_) => (MandrillStatus::InternalDefect, 0, 0),
                };
                let flags = if status == MandrillStatus::Ok && resource_id != 0 {
                    event_flags
                } else {
                    0
                };
                let _ = env
                    .event_ring
                    .push_async(&env, MandrillEvent {
                        kind: MandrillEventKind::SqlOpComplete as u32,
                        status: status.as_i32(),
                        op_id,
                        resource_id,
                        aux_id,
                        flags,
                        trace_id_hi: trace_hi,
                        trace_id_lo: trace_lo,
                        ..MandrillEvent::empty()
                    })
                    .await;
            },
        )
    }

    pub fn store_exec_summary(&self, op_id: u64, summary: SqlExecSummary) {
        if let Some(alloc) = self.alloc.as_ref() {
            let _ = self.exec_summaries.insert_in(
                alloc,
                self.env.handle_capacity(),
                op_id,
                summary,
                "SQL exec summary table capacity exhausted",
            );
        }
    }

    pub fn take_exec_summary(&self, op_id: u64) -> BridgeResult<SqlExecSummary> {
        self.exec_summaries
            .remove(&op_id)
            .ok_or((MandrillStatus::NotFound, "SQL exec summary not found"))
    }

    pub fn take_migration_plan(&self, plan_id: u64) -> BridgeResult<SqlMigrationPlanSnapshot> {
        self.migration_plans
            .remove(&plan_id)
            .ok_or((MandrillStatus::NotFound, "SQL migration plan not found"))
    }

    /// Two-phase safe read of a full migration plan snapshot (retains entry if `cap` is too small).
    pub fn take_migration_plan_detail(
        &self,
        plan_id: u64,
        versions_cap: usize,
    ) -> BridgeResult<(SqlMigrationPlanSnapshot, bool)> {
        let too_large = self
            .migration_plans
            .get_with(&plan_id, |snap| {
                if versions_cap < snap.down_versions.len() {
                    Some(snap.clone())
                } else {
                    None
                }
            })
            .ok_or((MandrillStatus::NotFound, "SQL migration plan not found"))?;
        if let Some(snap) = too_large {
            Ok((snap, false))
        } else {
            let owned = self
                .migration_plans
                .remove(&plan_id)
                .ok_or((MandrillStatus::NotFound, "SQL migration plan not found"))?;
            Ok((owned, true))
        }
    }

    pub fn rowset_dims(&self, rowset_id: u64) -> BridgeResult<(u32, u32)> {
        let rs = self.get_rowset(rowset_id)?;
        let rows = u32::try_from(rs.rows.len()).unwrap_or(u32::MAX);
        let cols = u32::try_from(rs.col_names.len()).unwrap_or(u32::MAX);
        Ok((rows, cols))
    }

    pub fn rowset_col_name(&self, rowset_id: u64, col_idx: u32) -> BridgeResult<String> {
        let rs = self.get_rowset(rowset_id)?;
        let idx = usize::try_from(col_idx).map_err(|_| (MandrillStatus::InvalidArg, "col_idx"))?;
        rs.col_names
            .get(idx)
            .cloned()
            .ok_or((MandrillStatus::NotFound, "SQL column index out of bounds"))
    }

    pub fn rowset_cell(
        &self,
        rowset_id: u64,
        row_idx: u32,
        col_idx: u32,
    ) -> BridgeResult<MandrillSqlCell> {
        let rs = self.get_rowset(rowset_id)?;
        let r = usize::try_from(row_idx).map_err(|_| (MandrillStatus::InvalidArg, "row_idx"))?;
        let c = usize::try_from(col_idx).map_err(|_| (MandrillStatus::InvalidArg, "col_idx"))?;
        let cell = rs
            .rows
            .get(r)
            .and_then(|row| row.get(c))
            .ok_or((MandrillStatus::NotFound, "SQL cell out of bounds"))?;
        Ok(owned_cell_to_abi(cell))
    }

    pub fn rowset_release(&self, rowset_id: u64) -> BridgeResult<()> {
        if self.rowsets.remove(&rowset_id).is_some() {
            Ok(())
        } else {
            Err((MandrillStatus::NotFound, "SQL rowset not found"))
        }
    }

    fn insert_rowset(&self, rowset: SqlRowset) -> Result<u64, MandrillStatus> {
        let alloc = self.require_alloc().map_err(|(st, _)| st)?;
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        self.rowsets
            .insert_in(
                alloc,
                self.env.handle_capacity(),
                id,
                Arc::new(rowset),
                "SQL rowset handle table capacity exhausted",
            )
            .map_err(|(st, _)| st)?;
        Ok(id)
    }

    fn insert_migration_plan(&self, snap: SqlMigrationPlanSnapshot) -> Result<u64, MandrillStatus> {
        let alloc = self.require_alloc().map_err(|(st, _)| st)?;
        let plan_id = self.next_id.fetch_add(1, Ordering::Relaxed);
        self.migration_plans
            .insert_in(
                alloc,
                self.env.handle_capacity(),
                plan_id,
                snap,
                "SQL migration plan handle table capacity exhausted",
            )
            .map_err(|(st, _)| st)?;
        Ok(plan_id)
    }

    fn get_rowset(&self, rowset_id: u64) -> BridgeResult<Arc<SqlRowset>> {
        self.rowsets
            .get_with(&rowset_id, Arc::clone)
            .ok_or((MandrillStatus::NotFound, "SQL rowset not found"))
    }
}

fn owned_cell_to_abi(cell: &OwnedSqlCell) -> MandrillSqlCell {
    match cell {
        OwnedSqlCell::Null => MandrillSqlCell {
            kind: MandrillSqlParamKind::Null as u32,
            bool_val: 0,
            int_val: 0,
            float_val: 0.0,
            bytes: native_interop::BorrowedSlice::from_slice(&[]),
        },
        OwnedSqlCell::Int64(v) => MandrillSqlCell {
            kind: MandrillSqlParamKind::Int64 as u32,
            bool_val: 0,
            int_val: *v,
            float_val: 0.0,
            bytes: native_interop::BorrowedSlice::from_slice(&[]),
        },
        OwnedSqlCell::Float64(v) => MandrillSqlCell {
            kind: MandrillSqlParamKind::Float64 as u32,
            bool_val: 0,
            int_val: 0,
            float_val: *v,
            bytes: native_interop::BorrowedSlice::from_slice(&[]),
        },
        OwnedSqlCell::Bool(v) => MandrillSqlCell {
            kind: MandrillSqlParamKind::Bool as u32,
            bool_val: u32::from(*v),
            int_val: 0,
            float_val: 0.0,
            bytes: native_interop::BorrowedSlice::from_slice(&[]),
        },
        OwnedSqlCell::Text(b) => MandrillSqlCell {
            kind: MandrillSqlParamKind::Text as u32,
            bool_val: 0,
            int_val: 0,
            float_val: 0.0,
            bytes: native_interop::BorrowedSlice::from_slice(b),
        },
        OwnedSqlCell::Blob(b) => MandrillSqlCell {
            kind: MandrillSqlParamKind::Blob as u32,
            bool_val: 0,
            int_val: 0,
            float_val: 0.0,
            bytes: native_interop::BorrowedSlice::from_slice(b),
        },
    }
}

// ---------------------------------------------------------------------------
// Internal Native Execution Effects (`NativeSession` + `sql!`)
// ---------------------------------------------------------------------------

/// Acquire a pool `NativeSession`, compose `body_fn(session)`, and guarantee `NativeSession::close()`
/// across all 5 `Exit` channels (`Success`, `Fail`, `Die`, `Interrupted`, `FinalizationFailed`).
fn with_pool_session_effect<A, F>(
    kernel: SqlKernel,
    body_fn: F,
) -> Effect<A, MandrillStatus, MandrillRuntimeEnv>
where
    A: Send + 'static,
    F: FnOnce(NativeSession) -> Effect<A, MandrillStatus, MandrillRuntimeEnv> + Send + 'static,
{
    let once_body = Arc::new(MetadataLock::new(Some(body_fn)));
    effect_future! {
        exit_with_context;
        body: move |env: Arc<MandrillRuntimeEnv>, ctx| {
            let kernel = kernel.clone();
            let once_body = Arc::clone(&once_body);
            async move {
                let session = match kernel.session().await {
                    Ok(s) => s,
                    Err(e) => return Exit::Fail(map_sql_error(&e)),
                };
                let mut close_handle = session.try_clone().ok();
                let body_eff = once_body.with(Option::take).map_or_else(
                    || {
                        effect_try_sync! {
                            once;
                            body: move || Err::<A, MandrillStatus>(MandrillStatus::Closed),
                            on_error: core::convert::identity,
                        }
                    },
                    |run| run(session),
                );
                let exit = effect! {
                    run_in_context;
                    context: ctx,
                    program: body_eff,
                    environment: env,
                }
                .await;
                if let Some(sess) = close_handle.take() {
                    let _ = sess.close().await;
                }
                drop(close_handle);
                exit
            }
        },
    }
}

fn finish_tx_reply<T: Send + 'static>(
    env: &Arc<MandrillRuntimeEnv>,
    reply: &Deferred<T, MandrillStatus>,
    res: Result<T, MandrillStatus>,
) {
    let exit = match res {
        Ok(v) => Exit::Success(v),
        Err(st) => Exit::Fail(st),
    };
    let _ = env.complete_deferred_now(reply, exit);
}

fn clone_active_tx_session(
    savepoints: &[(String, NativeSession)],
    tx: &NativeSession,
) -> Result<NativeSession, MandrillStatus> {
    savepoints
        .last()
        .map_or(tx, |(_, s)| s)
        .try_clone()
        .map_err(map_memory_status)
}

fn tx_exec_active_effect(
    savepoints: &[(String, NativeSession)],
    tx: &NativeSession,
    sql_text: String,
    params: Vec<OwnedSqlParam>,
) -> Effect<SqlExecSummary, MandrillStatus, MandrillRuntimeEnv> {
    match clone_active_tx_session(savepoints, tx) {
        Ok(sess) => exec_on_session_effect(sess, sql_text, params),
        Err(st) => effect_try_sync! {
            once;
            body: move || Err::<SqlExecSummary, MandrillStatus>(st),
            on_error: core::convert::identity,
        },
    }
}

fn tx_query_active_effect(
    savepoints: &[(String, NativeSession)],
    tx: &NativeSession,
    sql_text: String,
    params: Vec<OwnedSqlParam>,
    max_rows_limit: usize,
    cursor_otel: Option<SqlCursorOtel>,
) -> Effect<SqlRowset, MandrillStatus, MandrillRuntimeEnv> {
    match clone_active_tx_session(savepoints, tx) {
        Ok(sess) => query_on_session_effect(sess, sql_text, params, max_rows_limit, cursor_otel),
        Err(st) => effect_try_sync! {
            once;
            body: move || Err::<SqlRowset, MandrillStatus>(st),
            on_error: core::convert::identity,
        },
    }
}

fn tx_take_next_command_effect(
    cmd_rx: &PreparedQueue<TxCommand>,
) -> Effect<TxCommand, MandrillStatus, MandrillRuntimeEnv> {
    match cmd_rx.try_clone() {
        Ok(q) => take_prepared_command_effect(q),
        Err(e) => {
            let st = map_memory_status(e);
            effect_try_sync! {
                once;
                body: move || Err::<TxCommand, MandrillStatus>(st),
                on_error: core::convert::identity,
            }
        }
    }
}

type TxSessionOutcome = (Option<Deferred<(), MandrillStatus>>, Result<(), MandrillStatus>);

fn log_batch_failed(
    env: &MandrillRuntimeEnv,
    pool_id: u64,
    batch_len: usize,
    failed_index: usize,
    st: MandrillStatus,
) {
    let code = mandrill_status_code_str(st);
    env.otel_emit_borrowed(
        LogLevel::Error,
        "effect_sql::prepared_batch",
        "sql.batch.failed",
        &[
            (
                "pool",
                SinkFieldValue::I64(i64::try_from(pool_id).unwrap_or(i64::MAX)),
            ),
            (
                "batch_len",
                SinkFieldValue::I64(i64::try_from(batch_len).unwrap_or(i64::MAX)),
            ),
            (
                "failed_index",
                SinkFieldValue::I64(i64::try_from(failed_index).unwrap_or(i64::MAX)),
            ),
            ("code", SinkFieldValue::Str(code)),
            ("err", SinkFieldValue::Str(code)),
        ],
    );
}

async fn exec_atomic_batch_on_session(
    session: &NativeSession,
    pool_id: u64,
    materialized: Vec<SqlStatement>,
    env_log: &MandrillRuntimeEnv,
) -> Result<SqlExecSummary, MandrillStatus> {
    let batch_len = materialized.len();
    let mut rows_affected: u64 = 0;
    let mut last_insert_rowid: i64 = 0;
    let tx = match session.begin_with_mode(SqlTransactionMode::Concurrent).await {
        Ok(t) => t,
        Err(e) => {
            let st = map_sql_error(&e);
            log_batch_failed(env_log, pool_id, batch_len, 0, st);
            return Err(st);
        }
    };
    for (idx, stmt) in materialized.into_iter().enumerate() {
        match tx.execute(stmt).await {
            Ok(res) => {
                rows_affected = rows_affected.saturating_add(res.rows_affected());
                last_insert_rowid = res.last_insert_rowid();
            }
            Err(e) => {
                let _ = tx.rollback().await;
                let st = map_sql_error(&e);
                log_batch_failed(env_log, pool_id, batch_len, idx, st);
                return Err(st);
            }
        }
    }
    if let Err(e) = tx.commit().await {
        let st = map_sql_error(&e);
        log_batch_failed(env_log, pool_id, batch_len, batch_len, st);
        return Err(st);
    }
    drop(tx);
    Ok(SqlExecSummary {
        rows_affected,
        last_insert_rowid,
    })
}

async fn run_migrate_down_async(
    migrator: effect_sql::SqlMigrator,
    catalog: effect_sql::MigrationCatalog,
    entries: &[MigrationLogEntry],
    target_version: Option<i64>,
    step_count: Option<usize>,
    env_log: &MandrillRuntimeEnv,
) -> Result<usize, MandrillStatus> {
    let started = Instant::now();
    let count = if let Some(n) = step_count {
        n
    } else {
        let target = target_version.unwrap_or(0);
        let pending = match migrator.plan_up().await {
            Ok(p) => p,
            Err(e) => {
                let st = map_sql_error(&e);
                log_migration_failed(
                    env_log,
                    "down",
                    entries.first(),
                    st,
                    started.elapsed().as_secs_f64() * 1_000.0,
                );
                return Err(st);
            }
        };
        let applied = catalog.steps().len().saturating_sub(pending.len());
        catalog
            .steps()
            .iter()
            .take(applied)
            .filter(|s| s.up.version > target)
            .count()
    };
    if count == 0 {
        return Ok(0);
    }
    let plan = match migrator.plan_down(count).await {
        Ok(p) => p,
        Err(e) => {
            let st = map_sql_error(&e);
            log_migration_failed(
                env_log,
                "down",
                entries.first(),
                st,
                started.elapsed().as_secs_f64() * 1_000.0,
            );
            return Err(st);
        }
    };
    let versions: Vec<i64> = plan.versions().collect();
    match migrator.down(plan).await {
        Ok(reverted) => {
            let dur_ms = started.elapsed().as_secs_f64() * 1_000.0;
            for ver in versions.into_iter().take(reverted) {
                if let Some(entry) = entries.iter().find(|e| e.version == ver) {
                    log_migration_applied(env_log, "down", entry, dur_ms);
                }
            }
            Ok(reverted)
        }
        Err(e) => {
            let st = map_sql_error(&e);
            let first_entry = versions
                .first()
                .and_then(|ver| entries.iter().find(|entry| entry.version == *ver))
                .or_else(|| entries.first());
            log_migration_failed(
                env_log,
                "down",
                first_entry,
                st,
                started.elapsed().as_secs_f64() * 1_000.0,
            );
            Err(st)
        }
    }
}

fn log_tx_begin(env: &MandrillRuntimeEnv, pool_id: u64, tx_id: u64, mode: SqlTransactionMode) {
    env.otel_emit_borrowed(
        LogLevel::Debug,
        "effect_sql::kernel",
        "sql.tx.begin",
        &[
            (
                "pool",
                SinkFieldValue::I64(i64::try_from(pool_id).unwrap_or(i64::MAX)),
            ),
            (
                "tx",
                SinkFieldValue::I64(i64::try_from(tx_id).unwrap_or(i64::MAX)),
            ),
            ("mode", SinkFieldValue::Str(tx_mode_label(mode))),
        ],
    );
}

fn log_tx_settled(env: &MandrillRuntimeEnv, meta: &TxSessionMeta, event_name: &'static str) {
    let dur_ms = meta.tx_started.elapsed().as_secs_f64() * 1_000.0;
    env.otel_emit_borrowed(
        LogLevel::Debug,
        "effect_sql::kernel",
        event_name,
        &[
            (
                "pool",
                SinkFieldValue::I64(i64::try_from(meta.pool_id).unwrap_or(i64::MAX)),
            ),
            (
                "tx",
                SinkFieldValue::I64(i64::try_from(meta.tx_id).unwrap_or(i64::MAX)),
            ),
            ("dur_ms", SinkFieldValue::F64(dur_ms)),
        ],
    );
}

fn drive_tx_session_effect(
    tx: NativeSession,
    meta: TxSessionMeta,
    cmd_rx: PreparedQueue<TxCommand>,
) -> Effect<TxSessionOutcome, MandrillStatus, MandrillRuntimeEnv> {
    let state = Arc::new(MetadataLock::new(Some((tx, meta, cmd_rx))));
    effect_future! {
        exit_with_context;
        body: move |env: Arc<MandrillRuntimeEnv>, ctx| {
            let state = Arc::clone(&state);
            async move {
                let Some((tx, meta, cmd_rx)) = state.with(Option::take) else {
                    return Exit::Fail(MandrillStatus::Closed);
                };
                let mut savepoints: Vec<(String, NativeSession)> = Vec::new();
                loop {
                    let cmd_exit = effect! { run_in_context; context: ctx, program: tx_take_next_command_effect(&cmd_rx), environment: Arc::clone(&env) }.await;
                    let cmd = match exit_to_result(cmd_exit) {
                        Ok(c) => c,
                        Err(st) => {
                            let _ = effect! { run_in_context; context: ctx, program: rollback_all_frames_effect(savepoints, tx), environment: Arc::clone(&env) }.await;
                            log_tx_settled(&env, &meta, "sql.tx.rollback");
                            return Exit::Success((None, Err(st)));
                        }
                    };
                    match cmd {
                        TxCommand::Exec { sql, params, reply } => {
                            let prog = tx_exec_active_effect(&savepoints, &tx, sql, params);
                            let exit = effect! { run_in_context; context: ctx, program: prog, environment: Arc::clone(&env) }.await;
                            finish_tx_reply(&env, &reply, exit_to_result(exit));
                        }
                        TxCommand::Query { sql, params, reply } => {
                            let cursor_otel = Some(SqlCursorOtel {
                                env: Arc::clone(&env),
                                cursor_id: 0,
                            });
                            let prog = tx_query_active_effect(&savepoints, &tx, sql, params, meta.max_rows_limit, cursor_otel);
                            let exit = effect! { run_in_context; context: ctx, program: prog, environment: Arc::clone(&env) }.await;
                            finish_tx_reply(&env, &reply, exit_to_result(exit));
                        }
                        TxCommand::CloneActiveSession { reply } => {
                            finish_tx_reply(&env, &reply, clone_active_tx_session(&savepoints, &tx));
                        }
                        TxCommand::Savepoint { name, op, reply } => {
                            let Ok(tx_ref) = tx.try_clone() else {
                                finish_tx_reply(&env, &reply, Err(MandrillStatus::NoSlot));
                                continue;
                            };
                            let sp_exit = effect! { run_in_context; context: ctx, program: handle_savepoint_op_effect(tx_ref, savepoints, name, op), environment: Arc::clone(&env) }.await;
                            match exit_to_result(sp_exit) {
                                Ok((next_sp, res)) => { savepoints = next_sp; finish_tx_reply(&env, &reply, res); }
                                Err(st) => {
                                    finish_tx_reply(&env, &reply, Err(st));
                                    let _ = tx.rollback().await;
                                    log_tx_settled(&env, &meta, "sql.tx.rollback");
                                    return Exit::Success((None, Err(st)));
                                }
                            }
                        }
                        TxCommand::Commit { reply } => {
                            let res = exit_to_result(effect! { run_in_context; context: ctx, program: commit_all_frames_effect(savepoints, tx), environment: Arc::clone(&env) }.await);
                            if res.is_ok() { log_tx_settled(&env, &meta, "sql.tx.committed"); }
                            return Exit::Success((Some(reply), res));
                        }
                        TxCommand::Rollback { reply } => {
                            let _ = effect! { run_in_context; context: ctx, program: rollback_all_frames_effect(savepoints, tx), environment: Arc::clone(&env) }.await;
                            log_tx_settled(&env, &meta, "sql.tx.rollback");
                            return Exit::Success((Some(reply), Ok(())));
                        }
                    }
                }
            }
        },
    }
}

type SavepointFrames = Vec<(String, NativeSession)>;
type SavepointOpOutcome = (SavepointFrames, Result<(), MandrillStatus>);

fn handle_savepoint_op_effect(
    tx: NativeSession,
    mut savepoints: SavepointFrames,
    name: String,
    op: SavepointOp,
) -> Effect<SavepointOpOutcome, MandrillStatus, MandrillRuntimeEnv> {
    effect_try_future! {
        once;
        body: move |_cancel| async move {
            let res = match op {
                SavepointOp::Create => {
                    match savepoints
                        .last()
                        .map_or(&tx, |(_, s)| s)
                        .begin_savepoint()
                        .await
                    {
                        Ok(sp) => {
                            savepoints.push((name, sp));
                            Ok(())
                        }
                        Err(e) => Err(map_sql_error(&e)),
                    }
                }
                SavepointOp::Release => {
                    let found = savepoints.iter().rposition(|(n, _)| n == &name);
                    if let Some(idx) = found {
                        let mut out = Ok(());
                        while savepoints.len() > idx {
                            if let Some((_, sp)) = savepoints.pop()
                                && let Err(e) = sp.commit().await
                            {
                                out = Err(map_sql_error(&e));
                                break;
                            }
                        }
                        out
                    } else {
                        Err(MandrillStatus::ProtocolError)
                    }
                }
                SavepointOp::RollbackTo => {
                    let found = savepoints.iter().rposition(|(n, _)| n == &name);
                    if let Some(idx) = found {
                        let mut out = Ok(());
                        while savepoints.len() > idx {
                            if let Some((_, sp)) = savepoints.pop()
                                && let Err(e) = sp.rollback().await
                            {
                                out = Err(map_sql_error(&e));
                                break;
                            }
                        }
                        if out.is_ok() {
                            // Re-establish the rolled-back savepoint frame so SQL semantics
                            // (`ROLLBACK TO` keeps the savepoint active for subsequent `RELEASE`)
                            // match ACL2 Domain 11.
                            match savepoints
                                .last()
                                .map_or(&tx, |(_, s)| s)
                                .begin_savepoint()
                                .await
                            {
                                Ok(sp) => savepoints.push((name, sp)),
                                Err(e) => out = Err(map_sql_error(&e)),
                            }
                        }
                        out
                    } else {
                        Err(MandrillStatus::ProtocolError)
                    }
                }
            };
            Ok((savepoints, res))
        },
        on_error: core::convert::identity,
    }
}

fn commit_all_frames_effect(
    mut savepoints: Vec<(String, NativeSession)>,
    tx: NativeSession,
) -> Effect<(), MandrillStatus, MandrillRuntimeEnv> {
    effect_try_future! {
        once;
        body: move |_cancel| async move {
            while let Some((_, sp)) = savepoints.pop() {
                sp.commit().await.map_err(|e| map_sql_error(&e))?;
            }
            tx.commit().await.map_err(|e| map_sql_error(&e))
        },
        on_error: core::convert::identity,
    }
}

fn rollback_all_frames_effect(
    mut savepoints: Vec<(String, NativeSession)>,
    tx: NativeSession,
) -> Effect<(), MandrillStatus, MandrillRuntimeEnv> {
    effect_try_future! {
        once;
        body: move |_cancel| async move {
            while let Some((_, sp)) = savepoints.pop() {
                let _ = sp.rollback().await;
            }
            let _ = tx.rollback().await;
            Ok(())
        },
        on_error: core::convert::identity,
    }
}

/// Build a lazy `Effect` executing a parameterized statement strictly via `sql!` + `NativeSession::execute`
/// (ZERO `AssertSqlSafe` / raw `sqlx::query` bypass; fails closed with `InvalidArg` on malformed placeholders).
fn exec_on_session_effect(
    session: NativeSession,
    sql_text: String,
    params: Vec<OwnedSqlParam>,
) -> Effect<SqlExecSummary, MandrillStatus, MandrillRuntimeEnv> {
    effect_try_future! {
        once;
        body: move |_cancel| async move {
            let stmt = try_build_sql_statement(&sql_text, &params)?;
            let res = session
                .execute(stmt)
                .await
                .map_err(|e| map_sql_error(&e))?;
            Ok(SqlExecSummary {
                rows_affected: res.rows_affected(),
                last_insert_rowid: res.last_insert_rowid(),
            })
        },
        on_error: core::convert::identity,
    }
}

/// Build a lazy `Effect` streaming rows strictly row-by-row via `NativeCursor::next_row()`,
/// enforcing `max_rows_limit` (`MandrillStatus::RowLimit`) BEFORE buffering unbounded rows
/// (ZERO `query.fetch_all`, ZERO `AssertSqlSafe`).
fn query_on_session_effect(
    session: NativeSession,
    sql_text: String,
    params: Vec<OwnedSqlParam>,
    max_rows_limit: usize,
    cursor_otel: Option<SqlCursorOtel>,
) -> Effect<SqlRowset, MandrillStatus, MandrillRuntimeEnv> {
    let open_cursor: Effect<effect_sql::NativeCursor, MandrillStatus, MandrillRuntimeEnv> =
        effect_try_future! {
            once;
            body: move |_cancel| async move {
                let stmt = try_build_sql_statement(&sql_text, &params)?;
                session
                    .incremental_cursor(stmt)
                    .await
                    .map_err(|e| map_sql_error(&e))
            },
            on_error: core::convert::identity,
        };
    effect! {
        bind;
        program: open_cursor,
        body: move |cursor| {
            collect_cursor_rowset_effect(
                cursor,
                max_rows_limit,
                cursor_otel.as_ref().map(SqlCursorOtel::clone_shared),
            )
        },
    }
}

const fn tx_mode_label(mode: SqlTransactionMode) -> &'static str {
    match mode {
        SqlTransactionMode::Concurrent => "concurrent",
        SqlTransactionMode::Deferred => "deferred",
        SqlTransactionMode::Immediate => "immediate",
        SqlTransactionMode::Exclusive => "exclusive",
    }
}

const fn parse_tx_mode(raw: u32) -> BridgeResult<SqlTransactionMode> {
    match raw {
        0 => Ok(SqlTransactionMode::Concurrent),
        1 => Ok(SqlTransactionMode::Deferred),
        2 => Ok(SqlTransactionMode::Immediate),
        3 => Ok(SqlTransactionMode::Exclusive),
        _ => Err((MandrillStatus::InvalidArg, "invalid MandrillSqlTxMode")),
    }
}

/// Map `effect_sql::SqlError` to distinct `MandrillStatus` codes (NEVER collapsing
/// `RowLimit`, `MaintenanceRequired`, `ReplicaNotAuthoritative`, `CommitOutcomeUnknown`, or `Conflict`).
#[must_use]
pub fn map_sql_error(err: &SqlError) -> MandrillStatus {
    match err {
        SqlError::CommitOutcomeUnknown(_) => MandrillStatus::CommitOutcomeUnknown,
        SqlError::RowLimit { .. } => MandrillStatus::RowLimit,
        SqlError::MaintenanceRequired => MandrillStatus::MaintenanceRequired,
        SqlError::ReplicaNotAuthoritative => MandrillStatus::ReplicaNotAuthoritative,
        SqlError::Memory(m) => map_memory_status(*m),
        SqlError::PreparedRow(pr) => match pr {
            PreparedTursoRowMemoryError::NoSlot => MandrillStatus::NoSlot,
            PreparedTursoRowMemoryError::Capacity | PreparedTursoRowMemoryError::Allocation => {
                MandrillStatus::MemoryUnderbudget
            }
            PreparedTursoRowMemoryError::ArithmeticOverflow => MandrillStatus::InvalidConfig,
        },
        SqlError::RowAbsent => MandrillStatus::NotFound,
        SqlError::InactiveSession | SqlError::Consumed => MandrillStatus::Closed,
        SqlError::Configuration(_) | SqlError::Identifier(_) | SqlError::PreparedStatement(_) => {
            MandrillStatus::InvalidArg
        }
        SqlError::Provider(db_err) => classify_sqlx_error(db_err),
        SqlError::Binding(source) => {
            if is_conflict_in_chain(source.as_ref()) {
                MandrillStatus::Conflict
            } else {
                MandrillStatus::InvalidArg
            }
        }
        SqlError::Migration { source, .. } => map_sql_error(source),
        SqlError::Cleanup { primary, cleanup } => primary
            .as_deref()
            .map_or_else(|| map_sql_error(cleanup), map_sql_error),
        SqlError::Decode(_) | SqlError::NativeInvocation(_) => MandrillStatus::ProtocolError,
    }
}

fn classify_sqlx_error(err: &effect_sql::sqlx::Error) -> MandrillStatus {
    if matches!(err, effect_sql::sqlx::Error::PoolTimedOut) {
        return MandrillStatus::Timeout;
    }
    if matches!(err, effect_sql::sqlx::Error::PoolClosed) {
        return MandrillStatus::Closed;
    }
    if matches!(err, effect_sql::sqlx::Error::RowNotFound) {
        return MandrillStatus::NotFound;
    }
    if matches!(err, effect_sql::sqlx::Error::Configuration(_)) {
        return MandrillStatus::InvalidConfig;
    }
    if is_conflict_in_chain(err) {
        MandrillStatus::Conflict
    } else {
        MandrillStatus::ProtocolError
    }
}

/// Inspect the `Error::source()` chain for UNIQUE/PRIMARY/MVCC write-conflict violations.
#[must_use]
pub fn is_conflict_in_chain(mut err: &(dyn StdError + 'static)) -> bool {
    loop {
        let msg = err.to_string().to_ascii_lowercase();
        if msg.contains("unique")
            || msg.contains("constraint")
            || msg.contains("conflict")
            || msg.contains("write-write")
            || msg.contains("busy")
        {
            return true;
        }
        match err.source() {
            Some(next) => err = next,
            None => return false,
        }
    }
}

/// Decode C-ABI `MandrillSqlParam` array into owned parameters.
///
/// # Safety
/// `ptr..count` and all referenced byte slices must be readable for the call.
pub unsafe fn read_sql_params(
    ptr: *const MandrillSqlParam,
    count: usize,
) -> Result<Vec<OwnedSqlParam>, MandrillStatus> {
    if count == 0 {
        return Ok(Vec::new());
    }
    if ptr.is_null() {
        return Err(MandrillStatus::InvalidArg);
    }
    // SAFETY: caller guarantees `ptr..count` is readable.
    let raw = unsafe { core::slice::from_raw_parts(ptr, count) };
    let mut out = Vec::with_capacity(count);
    for &p in raw {
        let owned = match p.kind {
            0 => OwnedSqlParam::Null,
            1 => OwnedSqlParam::Int64(p.int_val),
            2 => OwnedSqlParam::Float64(p.float_val),
            3 => OwnedSqlParam::Bool(p.bool_val != 0),
            4 => {
                // SAFETY: caller guarantees slice valid.
                let text = unsafe { read_slice_utf8(p.bytes)? };
                OwnedSqlParam::Text(text.to_owned())
            }
            5 => {
                // SAFETY: caller guarantees slice valid.
                let bytes = unsafe { read_slice(p.bytes)? };
                OwnedSqlParam::Blob(bytes.to_vec())
            }
            _ => return Err(MandrillStatus::InvalidArg),
        };
        out.push(owned);
    }
    Ok(out)
}

fn build_batch_sql_statements(
    specs: &[(String, Vec<OwnedSqlParam>)],
    stmt_pool: Option<&PreparedSqlStatementPool>,
) -> Result<Vec<SqlStatement>, Box<SqlError>> {
    let mut out = Vec::with_capacity(specs.len());
    for (sql_text, params) in specs {
        if let Some(pool) = stmt_pool {
            match try_stage_prepared_sql_statement(pool, sql_text, params) {
                Ok(Some(prepared)) => {
                    out.push(prepared.materialize().map_err(Box::new)?);
                    continue;
                }
                Ok(None) => {}
                Err(_) => {
                    return Err(Box::new(SqlError::Configuration(String::from(
                        "invalid SQL batch statement",
                    ))));
                }
            }
        }
        let stmt = try_build_sql_statement(sql_text, params).map_err(|_| {
            Box::new(SqlError::Configuration(String::from(
                "invalid SQL batch statement",
            )))
        })?;
        out.push(stmt);
    }
    Ok(out)
}

/// Decode C-ABI batch statement slices and optional flattened per-statement parameter arrays.
///
/// # Safety
/// `statements_ptr..statement_count`, each inner UTF-8 slice, and (when `param_counts_ptr` is
/// non-null) `param_counts_ptr..statement_count` and `params_ptr..sum(param_counts)` must be valid.
pub unsafe fn read_sql_batch_statements(
    statements_ptr: *const MandrillBorrowedSlice,
    statement_count: usize,
    params_ptr: *const MandrillSqlParam,
    param_counts_ptr: *const usize,
) -> Result<Vec<(String, Vec<OwnedSqlParam>)>, MandrillStatus> {
    if statement_count == 0 {
        return Ok(Vec::new());
    }
    if statements_ptr.is_null() {
        return Err(MandrillStatus::InvalidArg);
    }
    // SAFETY: caller guarantees `statements_ptr..statement_count` is readable.
    let slices = unsafe { core::slice::from_raw_parts(statements_ptr, statement_count) };
    let counts: Option<&[usize]> = if param_counts_ptr.is_null() {
        None
    } else {
        // SAFETY: caller guarantees `param_counts_ptr..statement_count` is readable.
        Some(unsafe { core::slice::from_raw_parts(param_counts_ptr, statement_count) })
    };
    let mut param_offset: usize = 0;
    let mut out = Vec::with_capacity(statement_count);
    for (idx, &slice) in slices.iter().enumerate() {
        // SAFETY: caller guarantees each statement slice is readable.
        let sql_text = unsafe { read_slice_utf8(slice)? }.to_owned();
        let params = match counts {
            Some(cnts) => {
                let cnt = cnts.get(idx).copied().unwrap_or(0);
                if cnt == 0 {
                    Vec::new()
                } else {
                    if params_ptr.is_null() {
                        return Err(MandrillStatus::InvalidArg);
                    }
                    // SAFETY: caller guarantees `params_ptr..param_offset + cnt` is readable.
                    let sub_ptr = unsafe { params_ptr.add(param_offset) };
                    param_offset = param_offset
                        .checked_add(cnt)
                        .ok_or(MandrillStatus::InvalidArg)?;
                    // SAFETY: caller guarantees `sub_ptr..cnt` is readable.
                    unsafe { read_sql_params(sub_ptr, cnt)? }
                }
            }
            None => Vec::new(),
        };
        out.push((sql_text, params));
    }
    Ok(out)
}
