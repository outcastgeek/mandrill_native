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
    MANDRILL_EVENT_FLAG_SQL_TX, MandrillEvent, MandrillEventKind, MandrillSqlCell,
    MandrillSqlDirtyMigrationInfo, MandrillSqlObservationSnapshot, MandrillSqlParam,
    MandrillSqlParamKind, MandrillSqlVerificationReport, MandrillStatus,
};
use crate::ffi::{BridgeResult, map_memory_status, read_slice, read_slice_utf8};
use crate::runtime::{MandrillRuntimeEnv, MandrillRuntimeInner, timeout_on_clock};
use crate::sql_config::{
    AssembledSqlClient, ValidatedPoolConfig, assemble_sql_client, build_pool_options,
    connect_turso_pool, prepare_sql_region_bundle, validate_legacy_pool_open,
};
use crate::sql_cursor::{
    CursorCommand, LiveCursorEntry, collect_cursor_rowset, drive_cursor_actor, extract_cell,
    offer_cursor_command, try_build_sql_statement,
};
use crate::sql_migrate::{
    OwnedMigrationSpec, RuntimeMaintenanceProvider, SqlMigrationPlanSnapshot,
    build_migration_catalog, dirty_migration_to_abi, verify_catalog_async,
};
use crate::sql_telemetry::{MandrillSqlObserver, wrap_observed};
use effect::memory::{MetadataLock, RunFrames};
use effect::{
    AsyncQueue, Cancellation, Deferred, Effect, EffectConstruction, Exit, QueueCapacity,
    QueueError, QueueShutdown, effect, effect_try_future,
};
use effect_sql::sqlx::{
    AssertSqlSafe, Column, PreparedTursoRowMemoryError, Row, Turso, TursoConnection, TursoPool,
    TursoRow,
};
use effect_sql::{
    Identifier, NativeSession, RecoveryDecision, SqlClient, SqlError, SqlKernel, SqlOperation,
    SqlTransactionMode, SqlVerificationQuery, sql,
};
use std::collections::BTreeMap;
use std::error::Error as StdError;
use std::num::NonZeroUsize;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::Duration;

const SQL_CURSOR_OP_BASE: u64 = 0x8100_0000_0000_0000;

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
    maintenance_lock: Arc<AtomicBool>,
    is_read_only: bool,
    is_replica: bool,
    max_rows_limit: usize,
}

struct PoolExecContext {
    kernel: SqlKernel,
    obs_storage: Option<EffectConstruction<MandrillRuntimeEnv, MandrillStatus>>,
    obs_run_frames: RunFrames,
    maintenance_lock: Arc<AtomicBool>,
    is_read_only: bool,
    is_replica: bool,
    max_rows_limit: usize,
}

/// Complete `effect_sql` state owned by `MandrillRuntimeInner`.
pub struct SqlState {
    env: Arc<MandrillRuntimeEnv>,
    observer: Arc<MandrillSqlObserver>,
    pools: MetadataLock<BTreeMap<u64, LivePool>>,
    txs: MetadataLock<BTreeMap<u64, (u64, AsyncQueue<TxCommand>)>>,
    cursors: MetadataLock<BTreeMap<u64, LiveCursorEntry>>,
    rowsets: MetadataLock<BTreeMap<u64, Arc<SqlRowset>>>,
    exec_summaries: MetadataLock<BTreeMap<u64, SqlExecSummary>>,
    migration_plans: MetadataLock<BTreeMap<u64, SqlMigrationPlanSnapshot>>,
    next_id: AtomicU64,
}

struct PreparedMigrator {
    migrator: effect_sql::SqlMigrator,
    catalog: effect_sql::MigrationCatalog,
    obs_storage: Option<EffectConstruction<MandrillRuntimeEnv, MandrillStatus>>,
    obs_run_frames: RunFrames,
}

struct TxPoolObs {
    queue: AsyncQueue<TxCommand>,
    obs: Option<EffectConstruction<MandrillRuntimeEnv, MandrillStatus>>,
    frames: RunFrames,
}

type LaunchedTxActor = (u64, Deferred<(), MandrillStatus>, AsyncQueue<TxCommand>);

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
    pub fn new(env: Arc<MandrillRuntimeEnv>) -> Self {
        let observer = Arc::new(MandrillSqlObserver::new(Arc::clone(&env)));
        Self {
            env,
            observer,
            pools: MetadataLock::new(BTreeMap::new()),
            txs: MetadataLock::new(BTreeMap::new()),
            cursors: MetadataLock::new(BTreeMap::new()),
            rowsets: MetadataLock::new(BTreeMap::new()),
            exec_summaries: MetadataLock::new(BTreeMap::new()),
            migration_plans: MetadataLock::new(BTreeMap::new()),
            next_id: AtomicU64::new(1),
        }
    }

    /// Borrow an open `SqlKernel` for cross-subsystem reuse (`identity.rs`).
    pub fn pool_kernel(&self, pool_id: u64) -> BridgeResult<SqlKernel> {
        self.pools.with(|m| {
            m.get(&pool_id)
                .map(|p| p.client.kernel().clone())
                .ok_or((MandrillStatus::NotFound, "SQL pool not found"))
        })
    }

    /// Snapshot redacted `SqlObservation` counters atomically.
    #[must_use]
    pub fn telemetry_snapshot(&self) -> MandrillSqlObservationSnapshot {
        self.observer.snapshot()
    }

    fn pool_context(&self, pool_id: u64) -> BridgeResult<PoolExecContext> {
        self.pools.with(|m| {
            let p = m
                .get(&pool_id)
                .ok_or((MandrillStatus::NotFound, "SQL pool not found"))?;
            let obs_run_frames = p
                .obs_run_frames
                .try_clone()
                .map_err(|e| (map_memory_status(e), "SQL obs_run_frames clone refused"))?;
            Ok(PoolExecContext {
                kernel: p.client.kernel().clone(),
                obs_storage: p.obs_storage.try_clone().ok(),
                obs_run_frames,
                maintenance_lock: Arc::clone(&p.maintenance_lock),
                is_read_only: p.is_read_only,
                is_replica: p.is_replica,
                max_rows_limit: p.max_rows_limit,
            })
        })
    }

    fn pool_obs_parts(
        &self,
        pool_id: u64,
    ) -> BridgeResult<(
        Option<EffectConstruction<MandrillRuntimeEnv, MandrillStatus>>,
        RunFrames,
    )> {
        let from_pool = self.pools.with(|m| {
            m.get(&pool_id)
                .map(|p| (p.obs_storage.try_clone().ok(), p.obs_run_frames.try_clone()))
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
            .with(|m| m.values().any(|entry| entry.tx_id == tx_id))
    }

    fn has_open_cursor_for_pool(&self, pool_id: u64) -> bool {
        self.cursors
            .with(|m| m.values().any(|entry| entry.pool_id == pool_id))
    }

    /// Deterministically close cursors, roll back open transactions, and close all Turso pools.
    pub fn shutdown(&self) {
        let cursor_queues: Vec<AsyncQueue<CursorCommand>> = self
            .cursors
            .with(|m| core::mem::take(m).into_values().map(|e| e.queue).collect());
        for q in cursor_queues {
            self.env.shutdown_queue_now(&q, QueueShutdown::Discard);
        }
        let tx_queues: Vec<AsyncQueue<TxCommand>> = self
            .txs
            .with(|m| core::mem::take(m).into_values().map(|(_, q)| q).collect());
        for q in tx_queues {
            self.env.shutdown_queue_now(&q, QueueShutdown::Discard);
        }
        self.rowsets.with(BTreeMap::clear);
        self.exec_summaries.with(BTreeMap::clear);
        self.migration_plans.with(BTreeMap::clear);
        let pools: Vec<LivePool> = self
            .pools
            .with(|m| core::mem::take(m).into_values().collect());
        for live in pools {
            let pool = live.pool.clone();
            let env = Arc::clone(&self.env);
            self.env.tasks.runtime().block_on(async move {
                if let Ok(c) = Cancellation::try_new() {
                    let _ = timeout_on_clock(
                        &env.prepared_clock,
                        Duration::from_secs(3),
                        c,
                        pool.close(),
                    )
                    .await;
                }
            });
            drop(live);
        }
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
        let bundle = prepare_sql_region_bundle(rt, &cfg)?;
        let pool_opts = build_pool_options(&cfg);
        let connect_opts = cfg.connect_options;
        let eff = effect_try_future! {
            once;
            body: move |_cancel| async move {
                let assembled = assemble_sql_client(
                    connect_turso_pool(pool_opts, connect_opts)
                        .await
                        .map_err(|e| map_sql_error(&e))?,
                    bundle,
                )?;
                let pool_ref = assembled.client.kernel().pool().clone();
                Ok::<(AssembledSqlClient, TursoPool), MandrillStatus>((assembled, pool_ref))
            },
            on_error: core::convert::identity,
        };
        let (assembled, pool) = rt.run_sync_effect(&eff, "SQL pool open failed")?;
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        self.pools.with(|m| {
            let _ = m.insert(
                id,
                LivePool {
                    client: assembled.client,
                    pool,
                    obs_storage: assembled.obs_storage,
                    obs_run_frames: assembled.obs_run_frames,
                    maintenance_lock: Arc::new(AtomicBool::new(false)),
                    is_read_only: cfg.is_read_only,
                    is_replica: cfg.is_replica,
                    max_rows_limit: cfg.max_rows_limit,
                },
            );
        });
        Ok(id)
    }

    /// Close an open Turso pool cleanly (rejecting with `Conflict` if any cursors remain open).
    pub fn pool_close(&self, rt: &MandrillRuntimeInner, pool_id: u64) -> BridgeResult<()> {
        if self.has_open_cursor_for_pool(pool_id) {
            return Err((
                MandrillStatus::Conflict,
                "cannot close SQL pool while cursors are open",
            ));
        }
        let live = self
            .pools
            .with(|m| m.remove(&pool_id))
            .ok_or((MandrillStatus::NotFound, "SQL pool not found"))?;
        let orphaned_txs: Vec<AsyncQueue<TxCommand>> = self.txs.with(|m| {
            let mut removed = Vec::new();
            let ids: Vec<u64> = m
                .iter()
                .filter_map(|(&id, (pid, _))| (*pid == pool_id).then_some(id))
                .collect();
            for id in ids {
                if let Some((_, q)) = m.remove(&id) {
                    removed.push(q);
                }
            }
            removed
        });
        for q in orphaned_txs {
            self.env.shutdown_queue_now(&q, QueueShutdown::Discard);
        }
        let pool = live.pool.clone();
        let eff = effect_try_future! {
            once;
            body: move |_cancel| async move {
                pool.close().await;
                Ok::<(), MandrillStatus>(())
            },
            on_error: core::convert::identity,
        };
        rt.run_sync_effect(&eff, "SQL pool close failed")?;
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
        let inner = effect_try_future! {
            once;
            body: move |_cancel| async move {
                sql! { migrate_up; migrator: migrator }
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
        let inner = effect_try_future! {
            once;
            body: move |_cancel| async move {
                let count = if let Some(n) = step_count {
                    n
                } else {
                    let target = target_version.unwrap_or(0);
                    let pending = migrator.plan_up().await.map_err(|e| map_sql_error(&e))?;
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
                let plan = migrator.plan_down(count).await.map_err(|e| map_sql_error(&e))?;
                migrator.down(plan).await.map_err(|e| map_sql_error(&e))
            },
            on_error: core::convert::identity,
        };
        Ok(ObservedSqlEffect {
            program: wrap_observed(
                obs_storage.as_ref(),
                &self.observer,
                SqlOperation::Migration,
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
                let plan_id = state.next_id.fetch_add(1, Ordering::Relaxed);
                state.migration_plans.with(|m| {
                    let _ = m.insert(plan_id, snap);
                });
                Ok(plan_id)
            },
            on_error: core::convert::identity,
        };
        Ok(ObservedSqlEffect {
            program: wrap_observed(
                obs_storage.as_ref(),
                &self.observer,
                SqlOperation::Migration,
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
        let eff = effect_try_future! {
            once;
            body: move |_cancel| async move {
                verify_catalog_async(catalog, queries, verify_reversibility)
                    .await
                    .map_err(|e| map_sql_error(&e))
            },
            on_error: core::convert::identity,
        };
        rt.run_sync_effect(&eff, "SQL catalog verification failed")
    }

    // -----------------------------------------------------------------------
    // Direct Pool Execution & Query Effects (`NativeSession` + `SqlObservation`)
    // -----------------------------------------------------------------------

    /// Build ONE observed `Effect` executing a direct pool DML/DDL statement.
    pub fn make_pool_exec_effect(
        &self,
        pool_id: u64,
        sql_text: String,
        params: Vec<OwnedSqlParam>,
    ) -> BridgeResult<ObservedSqlEffect<SqlExecSummary>> {
        let ctx = self.pool_context(pool_id)?;
        let kernel = ctx.kernel;
        let inner = effect_try_future! {
            once;
            body: move |_cancel| async move {
                let session = kernel.session().await.map_err(|e| map_sql_error(&e))?;
                let res = exec_on_session(&session, &sql_text, &params)
                    .await
                    .map_err(|e| map_sql_error(&e));
                let _ = session.close().await;
                drop(session);
                res
            },
            on_error: core::convert::identity,
        };
        Ok(ObservedSqlEffect {
            program: wrap_observed(
                ctx.obs_storage.as_ref(),
                &self.observer,
                SqlOperation::Execute,
                inner,
                |s| Some(s.rows_affected),
            ),
            frames: ctx.obs_run_frames,
        })
    }

    /// Build ONE observed `Effect` executing a direct pool query honoring `max_rows_limit`.
    pub fn make_pool_query_effect(
        self: &Arc<Self>,
        pool_id: u64,
        sql_text: String,
        params: Vec<OwnedSqlParam>,
    ) -> BridgeResult<ObservedSqlEffect<u64>> {
        let ctx = self.pool_context(pool_id)?;
        let kernel = ctx.kernel;
        let max_rows = ctx.max_rows_limit;
        let state = Arc::clone(self);
        let inner = effect_try_future! {
            once;
            body: move |_cancel| async move {
                let session = kernel.session().await.map_err(|e| map_sql_error(&e))?;
                let res = query_on_session(&session, &sql_text, &params, max_rows)
                    .await
                    .map_err(|e| map_sql_error(&e));
                let _ = session.close().await;
                drop(session);
                let rowset = res?;
                Ok(state.insert_rowset(rowset))
            },
            on_error: core::convert::identity,
        };
        let state_cnt = Arc::clone(self);
        Ok(ObservedSqlEffect {
            program: wrap_observed(
                ctx.obs_storage.as_ref(),
                &self.observer,
                SqlOperation::Query,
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

    // -----------------------------------------------------------------------
    // Transaction & Savepoint Actor (`NativeSession`, ZERO Raw Savepoint SQL)
    // -----------------------------------------------------------------------

    fn build_tx_actor_effect(
        self: &Arc<Self>,
        kernel: SqlKernel,
        mode: SqlTransactionMode,
        max_rows_limit: usize,
        tx_id: u64,
        cmd_rx: AsyncQueue<TxCommand>,
        ready_for_actor: Deferred<(), MandrillStatus>,
    ) -> Effect<(), MandrillStatus, MandrillRuntimeEnv> {
        let state_clean = Arc::clone(self);
        effect_try_future! {
            once;
            body: move |actor_cancel| async move {
                let env_tx = Arc::clone(&state_clean.env);
                let root = match kernel.session().await {
                    Ok(s) => s,
                    Err(e) => {
                        let _ = env_tx
                            .complete_deferred_now(&ready_for_actor, Exit::Fail(map_sql_error(&e)));
                        state_clean.txs.with(|m| {
                            let _ = m.remove(&tx_id);
                        });
                        return Ok::<(), MandrillStatus>(());
                    }
                };
                let (settle_reply, settle_res) = {
                    let tx = match root.begin_with_mode(mode).await {
                        Ok(t) => t,
                        Err(e) => {
                            let _ = root.close().await;
                            drop(root);
                            let _ = env_tx.complete_deferred_now(
                                &ready_for_actor,
                                Exit::Fail(map_sql_error(&e)),
                            );
                            state_clean.txs.with(|m| {
                                let _ = m.remove(&tx_id);
                            });
                            return Ok::<(), MandrillStatus>(());
                        }
                    };
                    let _ = env_tx.complete_deferred_now(&ready_for_actor, Exit::Success(()));
                    drive_tx_session(&env_tx, tx, max_rows_limit, &cmd_rx, &actor_cancel).await
                };
                let _ = root.close().await;
                drop(root);
                if let Some(reply) = settle_reply {
                    finish_tx_reply(&env_tx, &reply, settle_res);
                }
                state_clean.txs.with(|m| {
                    let _ = m.remove(&tx_id);
                });
                Ok::<(), MandrillStatus>(())
            },
            on_error: core::convert::identity,
        }
    }

    /// Build ONE observed `Effect` opening a `NativeSession` transaction actor.
    pub fn make_tx_begin_effect(
        self: &Arc<Self>,
        pool_id: u64,
        mode_raw: u32,
    ) -> BridgeResult<ObservedSqlEffect<u64>> {
        let mode = parse_tx_mode(mode_raw)?;
        let ctx = self.pool_context(pool_id)?;
        let state = Arc::clone(self);
        let kernel = ctx.kernel;
        let max_rows = ctx.max_rows_limit;
        let inner = effect_try_future! {
            once;
            body: move |cancel| async move {
                let (tx_id, ready, cmd_queue) =
                    state.launch_tx_actor(kernel, mode, max_rows)?;
                if let Err(st) = await_deferred_status(&state.env, &ready, cancel).await {
                    drop(cmd_queue);
                    return Err(st);
                }
                state.txs.with(|m| {
                    let _ = m.insert(tx_id, (pool_id, cmd_queue));
                });
                Ok(tx_id)
            },
            on_error: core::convert::identity,
        };
        Ok(ObservedSqlEffect {
            program: wrap_observed(
                ctx.obs_storage.as_ref(),
                &self.observer,
                SqlOperation::Transaction,
                inner,
                |_| None,
            ),
            frames: ctx.obs_run_frames,
        })
    }

    fn launch_tx_actor(
        self: &Arc<Self>,
        kernel: SqlKernel,
        mode: SqlTransactionMode,
        max_rows: usize,
    ) -> Result<LaunchedTxActor, MandrillStatus> {
        let cmd_queue = AsyncQueue::<TxCommand>::new(QueueCapacity::Bounded(
            NonZeroUsize::MIN.saturating_add(31),
        ));
        let ready = Deferred::<(), MandrillStatus>::new();
        let tx_id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let frames = self.env.run_frames.try_clone().map_err(map_memory_status)?;
        let env = Arc::clone(&self.env);
        let actor = self.build_tx_actor_effect(
            kernel,
            mode,
            max_rows,
            tx_id,
            cmd_queue.clone(),
            ready.clone(),
        );
        let (trace_hi, trace_lo, span_id) = self.env.current_trace_ids();
        self.env
            .spawn_tracked_async_op_with_trace(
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
                    let _ = effect! {
                        run_with_frames;
                        program: actor,
                        environment: env,
                        frames: frames,
                    }
                    .await;
                },
            )
            .map_err(|(st, _)| st)?;
        Ok((tx_id, ready, cmd_queue))
    }

    fn tx_pool_obs(&self, tx_id: u64) -> BridgeResult<TxPoolObs> {
        let (pool_id, queue) = self.txs.with(|m| {
            m.get(&tx_id)
                .map(|(pid, q)| (*pid, q.clone()))
                .ok_or((MandrillStatus::NotFound, "SQL transaction not found"))
        })?;
        let (obs, frames) = self.pool_obs_parts(pool_id)?;
        Ok(TxPoolObs { queue, obs, frames })
    }

    pub fn make_tx_exec_effect(
        &self,
        tx_id: u64,
        sql_text: String,
        params: Vec<OwnedSqlParam>,
    ) -> BridgeResult<ObservedSqlEffect<SqlExecSummary>> {
        let TxPoolObs { queue, obs, frames } = self.tx_pool_obs(tx_id)?;
        let env = Arc::clone(&self.env);
        let inner = effect_try_future! {
            once;
            body: move |cancel| async move {
                let reply = Deferred::<SqlExecSummary, MandrillStatus>::new();
                offer_tx_command(
                    &env,
                    &queue,
                    TxCommand::Exec {
                        sql: sql_text,
                        params,
                        reply: reply.clone(),
                    },
                    cancel.try_clone().map_err(map_memory_status)?,
                )
                .await?;
                await_deferred_status(&env, &reply, cancel).await
            },
            on_error: core::convert::identity,
        };
        Ok(ObservedSqlEffect {
            program: wrap_observed(
                obs.as_ref(),
                &self.observer,
                SqlOperation::Execute,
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
        let TxPoolObs { queue, obs, frames } = self.tx_pool_obs(tx_id)?;
        let state = Arc::clone(self);
        let inner = effect_try_future! {
            once;
            body: move |cancel| async move {
                let reply = Deferred::<SqlRowset, MandrillStatus>::new();
                offer_tx_command(
                    &state.env,
                    &queue,
                    TxCommand::Query {
                        sql: sql_text,
                        params,
                        reply: reply.clone(),
                    },
                    cancel.try_clone().map_err(map_memory_status)?,
                )
                .await?;
                let rowset = await_deferred_status(&state.env, &reply, cancel).await?;
                Ok(state.insert_rowset(rowset))
            },
            on_error: core::convert::identity,
        };
        let state_cnt = Arc::clone(self);
        Ok(ObservedSqlEffect {
            program: wrap_observed(
                obs.as_ref(),
                &self.observer,
                SqlOperation::Query,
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
        let TxPoolObs { queue, obs, frames } = self.tx_pool_obs(tx_id)?;
        let env = Arc::clone(&self.env);
        let inner = effect_try_future! {
            once;
            body: move |cancel| async move {
                let reply = Deferred::<(), MandrillStatus>::new();
                offer_tx_command(
                    &env,
                    &queue,
                    TxCommand::Savepoint {
                        name: quoted,
                        op,
                        reply: reply.clone(),
                    },
                    cancel.try_clone().map_err(map_memory_status)?,
                )
                .await?;
                await_deferred_status(&env, &reply, cancel).await
            },
            on_error: core::convert::identity,
        };
        Ok(ObservedSqlEffect {
            program: wrap_observed(
                obs.as_ref(),
                &self.observer,
                SqlOperation::Savepoint,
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
        let (pool_id, queue) = self
            .txs
            .with(|m| m.remove(&tx_id))
            .ok_or((MandrillStatus::NotFound, "SQL transaction not found"))?;
        let (obs, frames) = self.pool_obs_parts(pool_id)?;
        let env = Arc::clone(&self.env);
        let inner = effect_try_future! {
            once;
            body: move |cancel| async move {
                let reply = Deferred::<(), MandrillStatus>::new();
                offer_tx_command(
                    &env,
                    &queue,
                    if commit {
                        TxCommand::Commit {
                            reply: reply.clone(),
                        }
                    } else {
                        TxCommand::Rollback {
                            reply: reply.clone(),
                        }
                    },
                    cancel.try_clone().map_err(map_memory_status)?,
                )
                .await?;
                await_deferred_status(&env, &reply, cancel).await
            },
            on_error: core::convert::identity,
        };
        Ok(ObservedSqlEffect {
            program: wrap_observed(
                obs.as_ref(),
                &self.observer,
                SqlOperation::Transaction,
                inner,
                |()| None,
            ),
            frames,
        })
    }

    // -----------------------------------------------------------------------
    // True Streaming `NativeCursor` Operations (Row-by-Row, Zero `fetch_all`)
    // -----------------------------------------------------------------------

    fn resolve_cursor_target(
        &self,
        pool_id: u64,
        tx_id: u64,
    ) -> BridgeResult<(u64, Option<AsyncQueue<TxCommand>>, PoolExecContext)> {
        if tx_id == 0 {
            let ctx = self.pool_context(pool_id)?;
            return Ok((pool_id, None, ctx));
        }
        let (tx_pool_id, queue) = self.txs.with(|m| {
            m.get(&tx_id)
                .map(|(pid, q)| (*pid, q.clone()))
                .ok_or((MandrillStatus::NotFound, "SQL transaction not found"))
        })?;
        if pool_id != 0 && pool_id != tx_pool_id {
            return Err((
                MandrillStatus::InvalidArg,
                "cursor pool_id does not match active tx_id",
            ));
        }
        let ctx = self.pool_context(tx_pool_id)?;
        Ok((tx_pool_id, Some(queue), ctx))
    }

    async fn acquire_cursor_session(
        &self,
        kernel: &SqlKernel,
        tx_queue: Option<AsyncQueue<TxCommand>>,
        cancel: &Cancellation,
    ) -> Result<(NativeSession, bool), MandrillStatus> {
        if let Some(q) = tx_queue {
            let reply = Deferred::<NativeSession, MandrillStatus>::new();
            offer_tx_command(
                &self.env,
                &q,
                TxCommand::CloneActiveSession {
                    reply: reply.clone(),
                },
                cancel.try_clone().map_err(map_memory_status)?,
            )
            .await?;
            let cloned = await_deferred_status(
                &self.env,
                &reply,
                cancel.try_clone().map_err(map_memory_status)?,
            )
            .await?;
            Ok((cloned, false))
        } else {
            let s = kernel.session().await.map_err(|e| map_sql_error(&e))?;
            Ok((s, true))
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
        let (effective_pool_id, tx_queue, ctx) = self.resolve_cursor_target(pool_id, tx_id)?;
        let req_limit = usize::try_from(max_rows)
            .map_err(|_| (MandrillStatus::InvalidArg, "cursor max_rows overflow"))?;
        let effective_limit = if req_limit > 0 {
            req_limit
        } else {
            ctx.max_rows_limit
        };
        let stmt = try_build_sql_statement(sql_text, params)
            .map_err(|e| (map_sql_error(&e), "invalid cursor SQL statement"))?
            .ok_or((
                MandrillStatus::InvalidArg,
                "cursor SQL placeholder count must match params length",
            ))?;
        let state = Arc::clone(self);
        let kernel = ctx.kernel;
        let inner = effect_try_future! {
            once;
            body: move |cancel| async move {
                let (session, owns_session) = state
                    .acquire_cursor_session(&kernel, tx_queue, &cancel)
                    .await?;
                state
                    .spawn_cursor_actor(
                        CursorActorSpec {
                            pool_id: effective_pool_id,
                            tx_id,
                            session,
                            owns_session,
                            stmt,
                            max_rows: effective_limit,
                        },
                        cancel,
                    )
                    .await
            },
            on_error: core::convert::identity,
        };
        Ok(ObservedSqlEffect {
            program: wrap_observed(
                ctx.obs_storage.as_ref(),
                &self.observer,
                SqlOperation::Fold,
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
        cmd_rx: AsyncQueue<CursorCommand>,
        ready_actor: Deferred<(), MandrillStatus>,
    ) -> Effect<(), MandrillStatus, MandrillRuntimeEnv> {
        let state_clean = Arc::clone(self);
        let CursorActorSpec {
            session,
            owns_session,
            stmt,
            max_rows,
            ..
        } = spec;
        effect_try_future! {
            once;
            body: move |actor_cancel| async move {
                let env_cur = Arc::clone(&state_clean.env);
                let _yielded = {
                    let cursor = match session.incremental_cursor(stmt).await {
                        Ok(c) => c,
                        Err(e) => {
                            if owns_session {
                                let _ = session.close().await;
                            }
                            drop(session);
                            let _ = env_cur
                                .complete_deferred_now(&ready_actor, Exit::Fail(map_sql_error(&e)));
                            state_clean.cursors.with(|m| {
                                let _ = m.remove(&cursor_id);
                            });
                            return Ok::<(), MandrillStatus>(());
                        }
                    };
                    let _ = env_cur.complete_deferred_now(&ready_actor, Exit::Success(()));
                    drive_cursor_actor(
                        &env_cur,
                        cursor,
                        owns_session.then_some(session),
                        max_rows,
                        &cmd_rx,
                        &actor_cancel,
                    )
                    .await
                };
                state_clean.cursors.with(|m| {
                    let _ = m.remove(&cursor_id);
                });
                Ok::<(), MandrillStatus>(())
            },
            on_error: core::convert::identity,
        }
    }

    async fn spawn_cursor_actor(
        self: &Arc<Self>,
        spec: CursorActorSpec,
        cancel: Cancellation,
    ) -> Result<u64, MandrillStatus> {
        let pool_id = spec.pool_id;
        let tx_id = spec.tx_id;
        let cmd_queue = AsyncQueue::<CursorCommand>::new(QueueCapacity::Bounded(
            NonZeroUsize::MIN.saturating_add(7),
        ));
        let ready = Deferred::<(), MandrillStatus>::new();
        let cursor_id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let frames = self.env.run_frames.try_clone().map_err(map_memory_status)?;
        let env = Arc::clone(&self.env);
        let actor =
            self.build_cursor_actor_effect(cursor_id, spec, cmd_queue.clone(), ready.clone());
        let (trace_hi, trace_lo, span_id) = self.env.current_trace_ids();
        self.env
            .spawn_tracked_async_op_with_trace(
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
                        frames: frames,
                    }
                    .await;
                },
            )
            .map_err(|(st, _)| st)?;
        await_deferred_status(&self.env, &ready, cancel).await?;
        self.cursors.with(|m| {
            let _ = m.insert(
                cursor_id,
                LiveCursorEntry {
                    pool_id,
                    tx_id,
                    queue: cmd_queue,
                },
            );
        });
        Ok(cursor_id)
    }

    /// Pull ONE row from an open streaming `NativeCursor` (`Ok(Some(rowset_id))` or `Ok(None)` EOF).
    pub fn make_cursor_next_effect(
        self: &Arc<Self>,
        cursor_id: u64,
    ) -> BridgeResult<ObservedSqlEffect<Option<u64>>> {
        let (pool_id, queue) = self.cursors.with(|m| {
            m.get(&cursor_id)
                .map(|e| (e.pool_id, e.queue.clone()))
                .ok_or((MandrillStatus::NotFound, "SQL cursor not found"))
        })?;
        let (obs, frames) = self.pool_obs_parts(pool_id)?;
        let state = Arc::clone(self);
        let inner = effect_try_future! {
            once;
            body: move |cancel| async move {
                let reply = Deferred::<Option<SqlRowset>, MandrillStatus>::new();
                offer_cursor_command(
                    &state.env,
                    &queue,
                    CursorCommand::Next {
                        reply: reply.clone(),
                    },
                    cancel.try_clone().map_err(map_memory_status)?,
                )
                .await?;
                let opt_row = await_deferred_status(&state.env, &reply, cancel).await?;
                Ok(opt_row.map(|rs| state.insert_rowset(rs)))
            },
            on_error: core::convert::identity,
        };
        Ok(ObservedSqlEffect {
            program: wrap_observed(
                obs.as_ref(),
                &self.observer,
                SqlOperation::Fold,
                inner,
                |opt| Some(u64::from(opt.is_some())),
            ),
            frames,
        })
    }

    /// Close an open streaming `NativeCursor` synchronously and release its session/lane guard.
    pub fn cursor_close(&self, rt: &MandrillRuntimeInner, cursor_id: u64) -> BridgeResult<()> {
        let entry = self
            .cursors
            .with(|m| m.remove(&cursor_id))
            .ok_or((MandrillStatus::NotFound, "SQL cursor not found"))?;
        let env = Arc::clone(&self.env);
        let queue = entry.queue;
        let eff = effect_try_future! {
            once;
            body: move |cancel| async move {
                let reply = Deferred::<(), MandrillStatus>::new();
                offer_cursor_command(
                    &env,
                    &queue,
                    CursorCommand::Close {
                        reply: reply.clone(),
                    },
                    cancel.try_clone().map_err(map_memory_status)?,
                )
                .await?;
                await_deferred_status(&env, &reply, cancel).await
            },
            on_error: core::convert::identity,
        };
        rt.run_sync_effect(&eff, "SQL cursor close failed")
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
            Exit::Die(_) | Exit::FinalizationFailed(_) => {
                Err((MandrillStatus::InternalDefect, label))
            }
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
        let (trace_hi, trace_lo, span_id) = self.env.current_trace_ids();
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
                    Exit::Die(_) | Exit::FinalizationFailed(_) => {
                        (MandrillStatus::InternalDefect, 0, 0)
                    }
                };
                let flags = if status == MandrillStatus::Ok && resource_id != 0 {
                    event_flags
                } else {
                    0
                };
                let _ = env
                    .event_ring
                    .push_async(MandrillEvent {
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
        self.exec_summaries.with(|m| {
            let _ = m.insert(op_id, summary);
        });
    }

    pub fn take_exec_summary(&self, op_id: u64) -> BridgeResult<SqlExecSummary> {
        self.exec_summaries
            .with(|m| m.remove(&op_id))
            .ok_or((MandrillStatus::NotFound, "SQL exec summary not found"))
    }

    pub fn take_migration_plan(&self, plan_id: u64) -> BridgeResult<SqlMigrationPlanSnapshot> {
        self.migration_plans
            .with(|m| m.remove(&plan_id))
            .ok_or((MandrillStatus::NotFound, "SQL migration plan not found"))
    }

    /// Two-phase safe read of a full migration plan snapshot (retains entry if `cap` is too small).
    pub fn take_migration_plan_detail(
        &self,
        plan_id: u64,
        versions_cap: usize,
    ) -> BridgeResult<(SqlMigrationPlanSnapshot, bool)> {
        self.migration_plans.with(|m| {
            let Some(snap) = m.get(&plan_id) else {
                return Err((MandrillStatus::NotFound, "SQL migration plan not found"));
            };
            if versions_cap < snap.down_versions.len() {
                return Ok((snap.clone(), false));
            }
            let Some(owned) = m.remove(&plan_id) else {
                return Err((MandrillStatus::NotFound, "SQL migration plan not found"));
            };
            Ok((owned, true))
        })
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
        let existed = self.rowsets.with(|m| m.remove(&rowset_id).is_some());
        if existed {
            Ok(())
        } else {
            Err((MandrillStatus::NotFound, "SQL rowset not found"))
        }
    }

    fn insert_rowset(&self, rowset: SqlRowset) -> u64 {
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        self.rowsets.with(|m| {
            let _ = m.insert(id, Arc::new(rowset));
        });
        id
    }

    fn get_rowset(&self, rowset_id: u64) -> BridgeResult<Arc<SqlRowset>> {
        self.rowsets.with(|m| {
            m.get(&rowset_id)
                .cloned()
                .ok_or((MandrillStatus::NotFound, "SQL rowset not found"))
        })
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
// Internal Native Execution Helpers (`NativeSession` + `sql!`)
// ---------------------------------------------------------------------------

async fn offer_tx_command(
    env: &Arc<MandrillRuntimeEnv>,
    queue: &AsyncQueue<TxCommand>,
    cmd: TxCommand,
    cancel: Cancellation,
) -> Result<(), MandrillStatus> {
    match env.offer_queue(queue, cmd, cancel).await {
        Exit::Success(()) => Ok(()),
        Exit::Fail(QueueError::Shutdown) => Err(MandrillStatus::Closed),
        Exit::Interrupted => Err(MandrillStatus::Cancelled),
        Exit::Die(_) | Exit::FinalizationFailed(_) => Err(MandrillStatus::InternalDefect),
    }
}

async fn await_deferred_status<T: Send + 'static>(
    env: &Arc<MandrillRuntimeEnv>,
    deferred: &Deferred<T, MandrillStatus>,
    cancel: Cancellation,
) -> Result<T, MandrillStatus> {
    match env.await_deferred(deferred, cancel).await {
        Exit::Success(val) => Ok(val),
        Exit::Fail(st) => Err(st),
        Exit::Interrupted => Err(MandrillStatus::Cancelled),
        Exit::Die(_) | Exit::FinalizationFailed(_) => Err(MandrillStatus::InternalDefect),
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

async fn drive_tx_session(
    env: &Arc<MandrillRuntimeEnv>,
    tx: NativeSession,
    max_rows_limit: usize,
    cmd_rx: &AsyncQueue<TxCommand>,
    cancel: &Cancellation,
) -> (Option<Deferred<(), MandrillStatus>>, Result<(), MandrillStatus>) {
    let mut savepoints: Vec<(String, NativeSession)> = Vec::new();
    loop {
        let Ok(step_cancel) = cancel.try_clone() else {
            rollback_all_frames(&mut savepoints, &tx).await;
            return (None, Err(MandrillStatus::Cancelled));
        };
        let Exit::Success(cmd) = env.take_queue(cmd_rx, step_cancel).await else {
            rollback_all_frames(&mut savepoints, &tx).await;
            return (None, Err(MandrillStatus::Closed));
        };
        match cmd {
            TxCommand::Exec { sql, params, reply } => {
                let res = exec_on_session(
                    savepoints.last().map_or(&tx, |(_, s)| s),
                    &sql,
                    &params,
                )
                .await
                .map_err(|e| map_sql_error(&e));
                finish_tx_reply(env, &reply, res);
            }
            TxCommand::Query { sql, params, reply } => {
                let res = query_on_session(
                    savepoints.last().map_or(&tx, |(_, s)| s),
                    &sql,
                    &params,
                    max_rows_limit,
                )
                .await
                .map_err(|e| map_sql_error(&e));
                finish_tx_reply(env, &reply, res);
            }
            TxCommand::CloneActiveSession { reply } => {
                let active = savepoints.last().map_or(&tx, |(_, s)| s);
                let res = active.try_clone().map_err(map_memory_status);
                finish_tx_reply(env, &reply, res);
            }
            TxCommand::Savepoint { name, op, reply } => {
                let res = handle_savepoint_op(&tx, &mut savepoints, name, op).await;
                finish_tx_reply(env, &reply, res);
            }
            TxCommand::Commit { reply } => {
                let res = commit_all_frames(&mut savepoints, &tx).await;
                return (Some(reply), res);
            }
            TxCommand::Rollback { reply } => {
                rollback_all_frames(&mut savepoints, &tx).await;
                return (Some(reply), Ok(()));
            }
        }
    }
}

async fn handle_savepoint_op(
    tx: &NativeSession,
    savepoints: &mut Vec<(String, NativeSession)>,
    name: String,
    op: SavepointOp,
) -> Result<(), MandrillStatus> {
    match op {
        SavepointOp::Create => {
            savepoints.push((
                name,
                savepoints
                    .last()
                    .map_or(tx, |(_, s)| s)
                    .begin_savepoint()
                    .await
                    .map_err(|e| map_sql_error(&e))?,
            ));
        }
        SavepointOp::Release => {
            let Some(idx) = savepoints.iter().rposition(|(n, _)| n == &name) else {
                return Err(MandrillStatus::ProtocolError);
            };
            while savepoints.len() > idx {
                if let Some((_, sp)) = savepoints.pop() {
                    sp.commit().await.map_err(|e| map_sql_error(&e))?;
                }
            }
        }
        SavepointOp::RollbackTo => {
            let Some(idx) = savepoints.iter().rposition(|(n, _)| n == &name) else {
                return Err(MandrillStatus::ProtocolError);
            };
            while savepoints.len() > idx {
                if let Some((_, sp)) = savepoints.pop() {
                    sp.rollback().await.map_err(|e| map_sql_error(&e))?;
                }
            }
            // Re-establish the rolled-back savepoint frame so SQL semantics (`ROLLBACK TO`
            // keeps the savepoint active for subsequent `RELEASE`) match ACL2 Domain 11.
            savepoints.push((
                name,
                savepoints
                    .last()
                    .map_or(tx, |(_, s)| s)
                    .begin_savepoint()
                    .await
                    .map_err(|e| map_sql_error(&e))?,
            ));
        }
    }
    Ok(())
}

async fn commit_all_frames(
    savepoints: &mut Vec<(String, NativeSession)>,
    tx: &NativeSession,
) -> Result<(), MandrillStatus> {
    while let Some((_, sp)) = savepoints.pop() {
        sp.commit().await.map_err(|e| map_sql_error(&e))?;
    }
    tx.commit().await.map_err(|e| map_sql_error(&e))
}

async fn rollback_all_frames(savepoints: &mut Vec<(String, NativeSession)>, tx: &NativeSession) {
    while let Some((_, sp)) = savepoints.pop() {
        let _ = sp.rollback().await;
    }
    let _ = tx.rollback().await;
}

#[expect(
    clippy::result_large_err,
    reason = "retains effect_sql::SqlError across NativeSession execution"
)]
async fn exec_on_session(
    session: &NativeSession,
    sql_text: &str,
    params: &[OwnedSqlParam],
) -> Result<SqlExecSummary, SqlError> {
    if let Some(stmt) = try_build_sql_statement(sql_text, params)? {
        let res = session.execute(stmt).await?;
        return Ok(SqlExecSummary {
            rows_affected: res.rows_affected(),
            last_insert_rowid: res.last_insert_rowid(),
        });
    }
    let owned_sql = sql_text.to_owned();
    let owned_params = params.to_vec();
    sql! {
        session_native;
        session: session,
        body: move |conn| Box::pin(async move {
            exec_on_conn(conn, &owned_sql, &owned_params).await
        }),
    }
    .await
}

#[expect(
    clippy::result_large_err,
    reason = "retains effect_sql::SqlError across NativeSession query"
)]
async fn query_on_session(
    session: &NativeSession,
    sql_text: &str,
    params: &[OwnedSqlParam],
    max_rows_limit: usize,
) -> Result<SqlRowset, SqlError> {
    if let Some(stmt) = try_build_sql_statement(sql_text, params)? {
        return collect_cursor_rowset(session.incremental_cursor(stmt).await?, max_rows_limit)
            .await;
    }
    let owned_sql = sql_text.to_owned();
    let owned_params = params.to_vec();
    sql! {
        session_native;
        session: session,
        body: move |conn| Box::pin(async move {
            query_on_conn(conn, &owned_sql, &owned_params, max_rows_limit).await
        }),
    }
    .await
}

#[expect(
    clippy::result_large_err,
    reason = "retains effect_sql::SqlError across native kernel callback boundary"
)]
async fn exec_on_conn(
    conn: &mut TursoConnection,
    sql_text: &str,
    params: &[OwnedSqlParam],
) -> Result<SqlExecSummary, SqlError> {
    let mut query = effect_sql::sqlx::query::<Turso>(AssertSqlSafe(sql_text.to_owned()));
    for p in params {
        query = bind_param(query, p);
    }
    let res = query.execute(conn).await.map_err(SqlError::Provider)?;
    Ok(SqlExecSummary {
        rows_affected: res.rows_affected(),
        last_insert_rowid: res.last_insert_rowid(),
    })
}

#[expect(
    clippy::result_large_err,
    reason = "retains effect_sql::SqlError across native kernel callback boundary"
)]
async fn query_on_conn(
    conn: &mut TursoConnection,
    sql_text: &str,
    params: &[OwnedSqlParam],
    max_rows_limit: usize,
) -> Result<SqlRowset, SqlError> {
    let mut query = effect_sql::sqlx::query::<Turso>(AssertSqlSafe(sql_text.to_owned()));
    for p in params {
        query = bind_param(query, p);
    }
    let raw_rows: Vec<TursoRow> = query.fetch_all(conn).await.map_err(SqlError::Provider)?;
    if max_rows_limit > 0 && raw_rows.len() > max_rows_limit {
        return Err(SqlError::RowLimit {
            limit: max_rows_limit,
        });
    }
    let col_names = raw_rows.first().map_or_else(Vec::new, |first| {
        first
            .columns()
            .iter()
            .map(|c| c.name().to_owned())
            .collect()
    });
    let mut rows = Vec::with_capacity(raw_rows.len());
    for row in &raw_rows {
        let mut cells = Vec::with_capacity(row.len());
        for col_idx in 0..row.len() {
            cells.push(extract_cell(row, col_idx)?);
        }
        rows.push(cells);
    }
    Ok(SqlRowset { col_names, rows })
}

fn bind_param<'q>(
    q: effect_sql::sqlx::query::Query<'q, Turso, effect_sql::sqlx::TursoArguments>,
    param: &'q OwnedSqlParam,
) -> effect_sql::sqlx::query::Query<'q, Turso, effect_sql::sqlx::TursoArguments> {
    match param {
        OwnedSqlParam::Null => q.bind(Option::<i64>::None),
        OwnedSqlParam::Int64(v) => q.bind(*v),
        OwnedSqlParam::Float64(v) => q.bind(*v),
        OwnedSqlParam::Bool(v) => q.bind(*v),
        OwnedSqlParam::Text(s) => q.bind(s.as_str()),
        OwnedSqlParam::Blob(b) => q.bind(b.as_slice()),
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
