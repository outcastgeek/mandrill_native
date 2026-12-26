//! Thin C-ABI export of `crates/effect_sql` + native Turso MVCC (`BEGIN CONCURRENT`,
//! reversible `SqlMigrator`, `Identifier`-validated savepoints, `CommitOutcomeUnknown`
//! preservation, and unified framed `Effect<A, E, R>` execution for both sync and async APIs).

use crate::abi::{
    MandrillEvent, MandrillEventKind, MandrillSqlCell, MandrillSqlMigrationSpec, MandrillSqlParam,
    MandrillSqlParamKind, MandrillStatus,
};
use crate::ffi::{BridgeResult, map_memory_status, read_slice, read_slice_utf8};
use crate::memory::REGION_SQL;
use crate::runtime::{MandrillRuntimeEnv, MandrillRuntimeInner};
use effect::memory::{Bytes as MemBytes, MemoryError, MemoryPlan, MetadataLock, Partition, RegionId};
use effect::{Effect, effect, effect_try_future};
use effect_sql::sqlx::migrate::{Migration, MigrationType};
use effect_sql::sqlx::{
    AssertSqlSafe, Column, Executor, Row, SqlSafeStr, Turso, TursoConnectOptions, TursoConnection,
    TursoPool, TursoPoolOptions, TursoRow, TypeInfo, ValueRef,
};
use effect_sql::{
    Identifier, MigrationCatalog, MigrationStep, RecoveryDecision, Rollback, SQLX_JOURNAL,
    SqlClient, SqlError, SqlKernel, SqlTransactionMode, sql,
};
use std::alloc::Layout;
use std::borrow::Cow;
use std::collections::BTreeMap;
use std::error::Error as StdError;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;
use tokio::sync::{mpsc, oneshot};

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

/// Owned migration declaration decoded from C-ABI `MandrillSqlMigrationSpec`.
#[derive(Clone)]
pub struct OwnedMigrationSpec {
    pub version: i64,
    pub reversible: bool,
    pub description: String,
    pub up_sql: String,
    pub down_sql: String,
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

/// Retained migration preflight plan until `mandrill_sql_take_migration_plan`.
#[derive(Clone, Copy)]
pub struct SqlMigrationPlanSnapshot {
    pub pending_count: usize,
    pub has_dirty: bool,
    pub dirty_version: i64,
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
        reply: oneshot::Sender<Result<SqlExecSummary, MandrillStatus>>,
    },
    Query {
        sql: String,
        params: Vec<OwnedSqlParam>,
        reply: oneshot::Sender<Result<SqlRowset, MandrillStatus>>,
    },
    Savepoint {
        name: String,
        op: SavepointOp,
        reply: oneshot::Sender<Result<(), MandrillStatus>>,
    },
    Commit {
        reply: oneshot::Sender<Result<(), MandrillStatus>>,
    },
    Rollback {
        reply: oneshot::Sender<Result<(), MandrillStatus>>,
    },
}

struct LivePool {
    client: SqlClient,
    pool: TursoPool,
    _recipe_mem: Option<effect::memory::Memory<'static>>,
}

/// Complete `effect_sql` state owned by `MandrillRuntimeInner`.
pub struct SqlState {
    env: Arc<MandrillRuntimeEnv>,
    pools: MetadataLock<BTreeMap<u64, LivePool>>,
    txs: MetadataLock<BTreeMap<u64, (u64, mpsc::Sender<TxCommand>)>>,
    rowsets: MetadataLock<BTreeMap<u64, Arc<SqlRowset>>>,
    exec_summaries: MetadataLock<BTreeMap<u64, SqlExecSummary>>,
    migration_plans: MetadataLock<BTreeMap<u64, SqlMigrationPlanSnapshot>>,
    next_id: AtomicU64,
}

impl SqlState {
    #[must_use]
    pub const fn new(env: Arc<MandrillRuntimeEnv>) -> Self {
        Self {
            env,
            pools: MetadataLock::new(BTreeMap::new()),
            txs: MetadataLock::new(BTreeMap::new()),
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

    /// Deterministically roll back open transactions and close all Turso pools before leak audit.
    pub fn shutdown(&self) {
        // Dropping senders causes every active `SqlKernel::transaction_with_mode` task to run async ROLLBACK.
        self.txs.with(BTreeMap::clear);
        self.rowsets.with(BTreeMap::clear);
        self.exec_summaries.with(BTreeMap::clear);
        self.migration_plans.with(BTreeMap::clear);
        let pools: Vec<LivePool> = self
            .pools
            .with(|m| core::mem::take(m).into_values().collect());
        for live in pools {
            let pool = live.pool.clone();
            self.env.tasks.runtime().block_on(async move {
                let _ = tokio::time::timeout(Duration::from_secs(3), pool.close()).await;
            });
            drop(live);
        }
    }

    /// Open a native Turso pool via `effect_sql::sql! { open; ... }` with optional MVCC mode.
    pub fn pool_open(
        &self,
        rt: &MandrillRuntimeInner,
        url: &str,
        max_connections: u32,
        enable_mvcc: bool,
    ) -> BridgeResult<u64> {
        if url.trim().is_empty() || max_connections == 0 {
            return Err((
                MandrillStatus::InvalidArg,
                "SQL pool URL must be non-empty and max_connections > 0",
            ));
        }
        let (recipes, recipe_mem) = prepare_sql_recipe_pool(rt)?;
        let options = build_turso_options(url, enable_mvcc);
        let eff = effect_try_future! {
            once;
            body: move |_cancel| async move {
                let client = sql! {
                    open;
                    memory: None,
                    recipes: recipes,
                    pool: move || async move {
                        TursoPoolOptions::new()
                            .max_connections(max_connections)
                            .connect_with(options)
                            .await
                            .map_err(SqlError::Provider)
                    },
                }
                .await
                .map_err(|_| MandrillStatus::IoError)?;
                let pool = client.kernel().pool().clone();
                Ok::<(SqlClient, TursoPool), MandrillStatus>((client, pool))
            },
            on_error: core::convert::identity,
        };
        let (client, pool) = rt.run_sync_effect(&eff, "SQL pool open failed")?;
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        self.pools.with(|m| {
            let _ = m.insert(
                id,
                LivePool {
                    client,
                    pool,
                    _recipe_mem: recipe_mem,
                },
            );
        });
        Ok(id)
    }

    /// Close an open Turso pool cleanly via framed `Effect`.
    pub fn pool_close(&self, rt: &MandrillRuntimeInner, pool_id: u64) -> BridgeResult<()> {
        let live = self
            .pools
            .with(|m| m.remove(&pool_id))
            .ok_or((MandrillStatus::NotFound, "SQL pool not found"))?;
        // ACL2 Domain 11: drop all active tx senders on `pool_id` BEFORE `pool.close().await`
        // so open tx actors run implicit async ROLLBACK and return connections without deadlocking.
        self.txs.with(|m| m.retain(|_, (pid, _)| *pid != pool_id));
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
    // Unified Framed `Effect` Builders (Shared 1-for-1 by Sync & Async C-ABI)
    // -----------------------------------------------------------------------

    /// Build ONE `Effect` applying forward migrations via `effect_sql::SqlMigrator`.
    pub fn make_migrate_up_effect(
        &self,
        pool_id: u64,
        specs: &[OwnedMigrationSpec],
    ) -> BridgeResult<Effect<usize, MandrillStatus, MandrillRuntimeEnv>> {
        let kernel = self.pool_kernel(pool_id)?;
        let catalog = build_migration_catalog(specs)?;
        let migrator = sql! { migrator; kernel: kernel, catalog: catalog }
            .map_err(|e| (map_sql_error(&e), "SqlMigrator::new failed"))?;
        Ok(effect_try_future! {
            once;
            body: move |_cancel| async move {
                sql! { migrate_up; migrator: migrator }
                    .await
                    .map_err(|e| map_sql_error(&e))
            },
            on_error: core::convert::identity,
        })
    }

    /// Build ONE `Effect` reverting migrations down to `target_version` (or exact `step_count`).
    pub fn make_migrate_down_effect(
        &self,
        pool_id: u64,
        specs: &[OwnedMigrationSpec],
        target_version: Option<i64>,
        step_count: Option<usize>,
    ) -> BridgeResult<Effect<usize, MandrillStatus, MandrillRuntimeEnv>> {
        let kernel = self.pool_kernel(pool_id)?;
        let catalog = build_migration_catalog(specs)?;
        let migrator = sql! { migrator; kernel: kernel, catalog: catalog.clone() }
            .map_err(|e| (map_sql_error(&e), "SqlMigrator::new failed"))?;
        Ok(effect_try_future! {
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
        })
    }

    /// Build ONE `Effect` inspecting pending & dirty migrations via `effect_sql::SqlMigrator`.
    pub fn make_migrate_plan_effect(
        self: &Arc<Self>,
        pool_id: u64,
        specs: &[OwnedMigrationSpec],
    ) -> BridgeResult<Effect<u64, MandrillStatus, MandrillRuntimeEnv>> {
        let kernel = self.pool_kernel(pool_id)?;
        let catalog = build_migration_catalog(specs)?;
        let migrator = sql! { migrator; kernel: kernel, catalog: catalog }
            .map_err(|e| (map_sql_error(&e), "SqlMigrator::new failed"))?;
        let state = Arc::clone(self);
        Ok(effect_try_future! {
            once;
            body: move |_cancel| async move {
                let dirty = migrator
                    .inspect_dirty()
                    .await
                    .map_err(|e| map_sql_error(&e))?;
                let snap = if let Some(d) = dirty {
                    SqlMigrationPlanSnapshot {
                        pending_count: 0,
                        has_dirty: true,
                        dirty_version: d.version(),
                    }
                } else {
                    let pending = migrator.plan_up().await.map_err(|e| map_sql_error(&e))?;
                    SqlMigrationPlanSnapshot {
                        pending_count: pending.len(),
                        has_dirty: false,
                        dirty_version: 0,
                    }
                };
                let plan_id = state.next_id.fetch_add(1, Ordering::Relaxed);
                state.migration_plans.with(|m| {
                    let _ = m.insert(plan_id, snap);
                });
                Ok(plan_id)
            },
            on_error: core::convert::identity,
        })
    }

    /// Build ONE `Effect` reconciling a dirty migration via `effect_sql::SqlMigrator::recover`.
    pub fn make_migrate_recover_effect(
        &self,
        pool_id: u64,
        specs: &[OwnedMigrationSpec],
        step_applied: bool,
    ) -> BridgeResult<Effect<(), MandrillStatus, MandrillRuntimeEnv>> {
        let kernel = self.pool_kernel(pool_id)?;
        let catalog = build_migration_catalog(specs)?;
        let migrator = sql! { migrator; kernel: kernel, catalog: catalog }
            .map_err(|e| (map_sql_error(&e), "SqlMigrator::new failed"))?;
        Ok(effect_try_future! {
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
        })
    }

    /// Build ONE `Effect` executing a direct pool DML/DDL statement via `sql! { kernel_connection; ... }`.
    pub fn make_pool_exec_effect(
        &self,
        pool_id: u64,
        sql_text: String,
        params: Vec<OwnedSqlParam>,
    ) -> BridgeResult<Effect<SqlExecSummary, MandrillStatus, MandrillRuntimeEnv>> {
        let kernel = self.pool_kernel(pool_id)?;
        Ok(effect_try_future! {
            once;
            body: move |_cancel| async move {
                sql! {
                    kernel_connection;
                    kernel: kernel,
                    body: move |conn| Box::pin(async move {
                        exec_on_conn(conn, &sql_text, &params).await
                    }),
                }
                .await
                .map_err(|e| map_sql_error(&e))
            },
            on_error: core::convert::identity,
        })
    }

    /// Build ONE `Effect` executing a direct pool query via `sql! { kernel_connection; ... }`.
    pub fn make_pool_query_effect(
        self: &Arc<Self>,
        pool_id: u64,
        sql_text: String,
        params: Vec<OwnedSqlParam>,
    ) -> BridgeResult<Effect<u64, MandrillStatus, MandrillRuntimeEnv>> {
        let kernel = self.pool_kernel(pool_id)?;
        let state = Arc::clone(self);
        Ok(effect_try_future! {
            once;
            body: move |_cancel| async move {
                let rowset = sql! {
                    kernel_connection;
                    kernel: kernel,
                    body: move |conn| Box::pin(async move {
                        query_on_conn(conn, &sql_text, &params).await
                    }),
                }
                .await
                .map_err(|e| map_sql_error(&e))?;
                Ok(state.insert_rowset(rowset))
            },
            on_error: core::convert::identity,
        })
    }

    /// Build ONE `Effect` opening an `effect_sql::SqlKernel::transaction_with_mode` actor.
    pub fn make_tx_begin_effect(
        self: &Arc<Self>,
        pool_id: u64,
        mode_raw: u32,
    ) -> BridgeResult<Effect<u64, MandrillStatus, MandrillRuntimeEnv>> {
        let mode = parse_tx_mode(mode_raw)?;
        let kernel = self.pool_kernel(pool_id)?;
        let state = Arc::clone(self);
        Ok(effect_try_future! {
            once;
            body: move |_cancel| async move {
                let (cmd_tx, mut cmd_rx) = mpsc::channel::<TxCommand>(32);
                let (ready_tx, ready_rx) = oneshot::channel::<Result<(), MandrillStatus>>();
                let tx_id = state.next_id.fetch_add(1, Ordering::Relaxed);
                let frames = state
                    .env
                    .run_frames
                    .try_clone()
                    .map_err(map_memory_status)?;
                let env = Arc::clone(&state.env);
                let state_clean = Arc::clone(&state);

                let actor = effect_try_future! {
                    once;
                    body: move |_c| async move {
                        let ready_slot = Arc::new(MetadataLock::new(Some(ready_tx)));
                        let commit_slot = Arc::new(MetadataLock::new(
                            None::<oneshot::Sender<Result<(), MandrillStatus>>>,
                        ));
                        let rb_slot = Arc::new(MetadataLock::new(
                            None::<oneshot::Sender<Result<(), MandrillStatus>>>,
                        ));
                        let ready_inner = Arc::clone(&ready_slot);
                        let commit_inner = Arc::clone(&commit_slot);
                        let rb_inner = Arc::clone(&rb_slot);

                        let tx_res = kernel
                            .transaction_with_mode(mode, move |conn| {
                                Box::pin(async move {
                                    if let Some(tx) = ready_inner.with(Option::take) {
                                        let _ = tx.send(Ok(()));
                                    }
                                    drive_tx_commands(conn, &mut cmd_rx, &commit_inner, &rb_inner)
                                        .await
                                })
                            })
                            .await;

                        if let Some(tx) = ready_slot.with(Option::take) {
                            let st = tx_res.as_ref().err().map_or(MandrillStatus::Closed, map_sql_error);
                            let _ = tx.send(Err(st));
                        }
                        if let Some(reply) = commit_slot.with(Option::take) {
                            let _ = reply.send(tx_res.map_err(|e| map_sql_error(&e)));
                        } else if let Some(reply) = rb_slot.with(Option::take) {
                            let _ = reply.send(Ok(()));
                        }
                        state_clean.txs.with(|m| {
                            let _ = m.remove(&tx_id);
                        });
                        Ok::<(), MandrillStatus>(())
                    },
                    on_error: core::convert::identity,
                };
                let (trace_hi, trace_lo, span_id) = state.env.current_trace_ids();
                state
                    .env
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

                ready_rx.await.map_err(|_| MandrillStatus::Closed)??;
                state.txs.with(|m| {
                    let _ = m.insert(tx_id, (pool_id, cmd_tx));
                });
                Ok(tx_id)
            },
            on_error: core::convert::identity,
        })
    }

    pub fn make_tx_exec_effect(
        &self,
        tx_id: u64,
        sql_text: String,
        params: Vec<OwnedSqlParam>,
    ) -> BridgeResult<Effect<SqlExecSummary, MandrillStatus, MandrillRuntimeEnv>> {
        let sender = self.tx_sender(tx_id)?;
        Ok(effect_try_future! {
            once;
            body: move |_cancel| async move {
                let (reply_tx, reply_rx) = oneshot::channel();
                sender
                    .send(TxCommand::Exec {
                        sql: sql_text,
                        params,
                        reply: reply_tx,
                    })
                    .await
                    .map_err(|_| MandrillStatus::Closed)?;
                reply_rx.await.map_err(|_| MandrillStatus::Closed)?
            },
            on_error: core::convert::identity,
        })
    }

    pub fn make_tx_query_effect(
        self: &Arc<Self>,
        tx_id: u64,
        sql_text: String,
        params: Vec<OwnedSqlParam>,
    ) -> BridgeResult<Effect<u64, MandrillStatus, MandrillRuntimeEnv>> {
        let sender = self.tx_sender(tx_id)?;
        let state = Arc::clone(self);
        Ok(effect_try_future! {
            once;
            body: move |_cancel| async move {
                let (reply_tx, reply_rx) = oneshot::channel();
                sender
                    .send(TxCommand::Query {
                        sql: sql_text,
                        params,
                        reply: reply_tx,
                    })
                    .await
                    .map_err(|_| MandrillStatus::Closed)?;
                let rowset = reply_rx.await.map_err(|_| MandrillStatus::Closed)??;
                Ok(state.insert_rowset(rowset))
            },
            on_error: core::convert::identity,
        })
    }

    pub fn make_tx_savepoint_effect(
        &self,
        tx_id: u64,
        name: &str,
        op: SavepointOp,
    ) -> BridgeResult<Effect<(), MandrillStatus, MandrillRuntimeEnv>> {
        // Validate savepoint identifier strictly via `effect_sql::Identifier::new` (zero hand-rolled validator!).
        let validated = Identifier::new(name)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid SQL savepoint identifier"))?;
        let quoted = validated.quoted().to_owned();
        let sender = self.tx_sender(tx_id)?;
        Ok(effect_try_future! {
            once;
            body: move |_cancel| async move {
                let (reply_tx, reply_rx) = oneshot::channel();
                sender
                    .send(TxCommand::Savepoint {
                        name: quoted,
                        op,
                        reply: reply_tx,
                    })
                    .await
                    .map_err(|_| MandrillStatus::Closed)?;
                reply_rx.await.map_err(|_| MandrillStatus::Closed)?
            },
            on_error: core::convert::identity,
        })
    }

    pub fn make_tx_settle_effect(
        &self,
        tx_id: u64,
        commit: bool,
    ) -> BridgeResult<Effect<(), MandrillStatus, MandrillRuntimeEnv>> {
        let (_, sender) = self
            .txs
            .with(|m| m.remove(&tx_id))
            .ok_or((MandrillStatus::NotFound, "SQL transaction not found"))?;
        Ok(effect_try_future! {
            once;
            body: move |_cancel| async move {
                let (reply_tx, reply_rx) = oneshot::channel();
                let cmd = if commit {
                    TxCommand::Commit { reply: reply_tx }
                } else {
                    TxCommand::Rollback { reply: reply_tx }
                };
                sender.send(cmd).await.map_err(|_| MandrillStatus::Closed)?;
                reply_rx.await.map_err(|_| MandrillStatus::Closed)?
            },
            on_error: core::convert::identity,
        })
    }

    /// Spawn ANY unified SQL `Effect` onto `rt.env.tasks` using `effect! { run_with_frames; ... }`
    /// and deliver ONE `MandrillEventKind::SqlOpComplete` onto `EventRing` tagged with `event_flags`
    /// so cancelled CL waiters deterministically release the exact Rust handle (ACL2 Domain 7).
    pub fn spawn_sql_effect<A: Send + 'static>(
        self: &Arc<Self>,
        op_id: u64,
        event_flags: u32,
        program: Effect<A, MandrillStatus, MandrillRuntimeEnv>,
        on_success: impl FnOnce(&Self, A) -> (u64, u64) + Send + 'static,
    ) -> BridgeResult<()> {
        let env = Arc::clone(&self.env);
        let state = Arc::clone(self);
        let frames = self
            .env
            .run_frames
            .try_clone()
            .map_err(|e| (map_memory_status(e), "RunFrames clone refused"))?;
        let (trace_hi, trace_lo, span_id) = self.env.current_trace_ids();
        let label = match event_flags {
            crate::abi::MANDRILL_EVENT_FLAG_SQL_ROWSET => "query",
            crate::abi::MANDRILL_EVENT_FLAG_SQL_TX => "tx_begin",
            crate::abi::MANDRILL_EVENT_FLAG_SQL_EXEC_SUMMARY => "exec",
            crate::abi::MANDRILL_EVENT_FLAG_SQL_MIGRATION_PLAN => "migrate",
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
                let exit = effect! {
                    run_with_frames;
                    program: program,
                    environment: Arc::clone(&env),
                    frames: frames,
                }
                .await;
                let (status, resource_id, aux_id) = match exit {
                    effect::Exit::Success(val) => {
                        let (res, aux) = on_success(&state, val);
                        (MandrillStatus::Ok, res, aux)
                    }
                    effect::Exit::Fail(st) => (st, 0, 0),
                    effect::Exit::Interrupted => (MandrillStatus::Cancelled, 0, 0),
                    effect::Exit::Die(_) | effect::Exit::FinalizationFailed(_) => {
                        (MandrillStatus::InternalDefect, 0, 0)
                    }
                };
                let flags = if status == MandrillStatus::Ok { event_flags } else { 0 };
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
        Ok(match cell {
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
        })
    }

    pub fn rowset_release(&self, rowset_id: u64) -> BridgeResult<()> {
        let existed = self.rowsets.with(|m| m.remove(&rowset_id).is_some());
        if existed {
            Ok(())
        } else {
            Err((MandrillStatus::NotFound, "SQL rowset not found"))
        }
    }

    fn tx_sender(&self, tx_id: u64) -> BridgeResult<mpsc::Sender<TxCommand>> {
        self.txs.with(|m| {
            m.get(&tx_id)
                .map(|(_, s)| s.clone())
                .ok_or((MandrillStatus::NotFound, "SQL transaction not found"))
        })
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

// ---------------------------------------------------------------------------
// Internal Native Execution Helpers (Running Strictly Inside `effect_sql`)
// ---------------------------------------------------------------------------

type SettleReplySlot = Arc<MetadataLock<Option<oneshot::Sender<Result<(), MandrillStatus>>>>>;

#[expect(
    clippy::result_large_err,
    reason = "retains effect_sql::SqlError across native kernel callback boundary"
)]
async fn drive_tx_commands(
    conn: &mut TursoConnection,
    cmd_rx: &mut mpsc::Receiver<TxCommand>,
    commit_slot: &SettleReplySlot,
    rb_slot: &SettleReplySlot,
) -> Result<(), SqlError> {
    while let Some(cmd) = cmd_rx.recv().await {
        match cmd {
            TxCommand::Exec { sql, params, reply } => {
                let res = exec_on_conn(conn, &sql, &params)
                    .await
                    .map_err(|e| map_sql_error(&e));
                let _ = reply.send(res);
            }
            TxCommand::Query { sql, params, reply } => {
                let res = query_on_conn(conn, &sql, &params)
                    .await
                    .map_err(|e| map_sql_error(&e));
                let _ = reply.send(res);
            }
            TxCommand::Savepoint { name, op, reply } => {
                let stmt = match op {
                    SavepointOp::Create => format!("SAVEPOINT {name}"),
                    SavepointOp::Release => format!("RELEASE SAVEPOINT {name}"),
                    SavepointOp::RollbackTo => format!("ROLLBACK TO SAVEPOINT {name}"),
                };
                let res = conn
                    .execute(AssertSqlSafe(stmt))
                    .await
                    .map(|_| ())
                    .map_err(|e| map_sql_error(&SqlError::Provider(e)));
                let _ = reply.send(res);
            }
            TxCommand::Commit { reply } => {
                commit_slot.with(|slot| *slot = Some(reply));
                return Ok(());
            }
            TxCommand::Rollback { reply } => {
                rb_slot.with(|slot| *slot = Some(reply));
                return Err(SqlError::InactiveSession);
            }
        }
    }
    Err(SqlError::InactiveSession)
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
) -> Result<SqlRowset, SqlError> {
    let mut query = effect_sql::sqlx::query::<Turso>(AssertSqlSafe(sql_text.to_owned()));
    for p in params {
        query = bind_param(query, p);
    }
    let raw_rows: Vec<TursoRow> = query.fetch_all(conn).await.map_err(SqlError::Provider)?;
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

#[expect(
    clippy::result_large_err,
    reason = "retains effect_sql::SqlError across native kernel callback boundary"
)]
fn extract_cell(row: &TursoRow, idx: usize) -> Result<OwnedSqlCell, SqlError> {
    let raw = row.try_get_raw(idx).map_err(SqlError::Provider)?;
    if raw.is_null() {
        return Ok(OwnedSqlCell::Null);
    }
    let type_name = raw.type_info().name().to_ascii_uppercase();
    if (type_name == "BOOLEAN" || type_name == "BOOL")
        && let Ok(b) = row.try_get::<bool, _>(idx)
    {
        return Ok(OwnedSqlCell::Bool(b));
    }
    if type_name.contains("INT")
        && let Ok(v) = row.try_get::<i64, _>(idx)
    {
        return Ok(OwnedSqlCell::Int64(v));
    }
    if (type_name.contains("REAL") || type_name.contains("FLOAT") || type_name.contains("DOUB"))
        && let Ok(v) = row.try_get::<f64, _>(idx)
    {
        return Ok(OwnedSqlCell::Float64(v));
    }
    if type_name.contains("BLOB")
        && let Ok(v) = row.try_get::<Vec<u8>, _>(idx)
    {
        return Ok(OwnedSqlCell::Blob(v.into_boxed_slice()));
    }
    if let Ok(s) = row.try_get::<String, _>(idx) {
        return Ok(OwnedSqlCell::Text(s.into_bytes().into_boxed_slice()));
    }
    if let Ok(v) = row.try_get::<i64, _>(idx) {
        return Ok(OwnedSqlCell::Int64(v));
    }
    if let Ok(v) = row.try_get::<f64, _>(idx) {
        return Ok(OwnedSqlCell::Float64(v));
    }
    let blob = row.try_get::<Vec<u8>, _>(idx).map_err(SqlError::Provider)?;
    Ok(OwnedSqlCell::Blob(blob.into_boxed_slice()))
}

fn build_turso_options(url: &str, enable_mvcc: bool) -> TursoConnectOptions {
    let trimmed = url.trim();
    let base = if trimmed == ":memory:" || trimmed == "turso::memory:" {
        TursoConnectOptions::new().in_memory(true)
    } else {
        let path_str = trimmed
            .strip_prefix("turso://")
            .or_else(|| trimmed.strip_prefix("file:"))
            .unwrap_or(trimmed);
        TursoConnectOptions::new()
            .filename(PathBuf::from(path_str))
            .create_if_missing(true)
    };
    base.mvcc(enable_mvcc)
        .pragma("foreign_keys", Some(String::from("ON")))
        .busy_timeout(Duration::from_secs(5))
}

const REGION_SQL_RECIPES: RegionId = RegionId::named("mandrill.sql.recipes");

fn prepare_sql_recipe_pool(
    rt: &MandrillRuntimeInner,
) -> BridgeResult<(
    effect::memory::FramePool<'static>,
    Option<effect::memory::Memory<'static>>,
)> {
    let map_mem = |e: MemoryError| (map_memory_status(e), "SQL recipe pool refused");
    let layout = Layout::from_size_align(4096, 64)
        .map_err(|_| (MandrillStatus::InvalidConfig, "invalid SQL recipe layout"))?;
    if rt.config.sql_bytes > 0
        && let Ok(pool) = rt.memory.frames(REGION_SQL, 8, layout)
    {
        return Ok((pool, None));
    }
    let bytes = MemBytes::new(128 * 1024);
    let partitions = [Partition {
        id: REGION_SQL_RECIPES,
        capacity: bytes,
    }];
    let plan = MemoryPlan::new(bytes, &partitions)
        .and_then(|p| p.metadata(REGION_SQL_RECIPES)?.alignment(64))
        .map_err(map_mem)?;
    let mem = match crate::memory::GLOBAL.active_region_allocator() {
        Some(alloc) => plan.prepare_in(alloc.try_clone().map_err(map_mem)?),
        None => plan.prepare(),
    }
    .map_err(map_mem)?;
    let pool = mem.frames(REGION_SQL_RECIPES, 8, layout).map_err(map_mem)?;
    Ok((pool, Some(mem.seal())))
}

fn build_migration_catalog(specs: &[OwnedMigrationSpec]) -> BridgeResult<MigrationCatalog> {
    let mut steps = Vec::with_capacity(specs.len());
    for s in specs {
        let up = Migration::new(
            s.version,
            Cow::Owned(s.description.clone()),
            MigrationType::ReversibleUp,
            AssertSqlSafe(s.up_sql.clone()).into_sql_str(),
            false,
        );
        let rollback = if s.reversible && !s.down_sql.trim().is_empty() {
            Rollback::Reversible(Migration::new(
                s.version,
                Cow::Owned(s.description.clone()),
                MigrationType::ReversibleDown,
                AssertSqlSafe(s.down_sql.clone()).into_sql_str(),
                false,
            ))
        } else {
            Rollback::Irreversible
        };
        steps.push(MigrationStep::new(up, rollback));
    }
    MigrationCatalog::new(SQLX_JOURNAL, steps)
        .map_err(|e| (map_sql_error(&e), "invalid SQL migration catalog"))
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

/// Map `effect_sql::SqlError` (preserving `CommitOutcomeUnknown` & constraint violations) to `MandrillStatus`.
pub fn map_sql_error(err: &SqlError) -> MandrillStatus {
    match err {
        SqlError::CommitOutcomeUnknown(_) => MandrillStatus::CommitOutcomeUnknown,
        SqlError::Memory(m) => map_memory_status(*m),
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
        SqlError::Decode(_)
        | SqlError::PreparedRow(_)
        | SqlError::RowLimit { .. }
        | SqlError::MaintenanceRequired
        | SqlError::ReplicaNotAuthoritative
        | SqlError::NativeInvocation(_) => MandrillStatus::ProtocolError,
    }
}

fn classify_sqlx_error(err: &effect_sql::sqlx::Error) -> MandrillStatus {
    if is_conflict_in_chain(err) {
        MandrillStatus::Conflict
    } else {
        MandrillStatus::ProtocolError
    }
}

/// Inspect the `Error::source()` chain for UNIQUE/PRIMARY/MVCC write-conflict violations.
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

/// Decode C-ABI `MandrillSqlMigrationSpec` array into owned specs.
///
/// # Safety
/// `ptr..count` and all referenced byte slices must be readable for the call.
pub unsafe fn read_migration_specs(
    ptr: *const MandrillSqlMigrationSpec,
    count: usize,
) -> Result<Vec<OwnedMigrationSpec>, MandrillStatus> {
    if count == 0 {
        return Ok(Vec::new());
    }
    if ptr.is_null() {
        return Err(MandrillStatus::InvalidArg);
    }
    // SAFETY: caller guarantees `ptr..count` is readable.
    let raw = unsafe { core::slice::from_raw_parts(ptr, count) };
    let mut out = Vec::with_capacity(count);
    for &m in raw {
        // SAFETY: caller guarantees slices valid.
        let description = unsafe { read_slice_utf8(m.description)? }.to_owned();
        // SAFETY: caller guarantees slices valid.
        let up_sql = unsafe { read_slice_utf8(m.up_sql)? }.to_owned();
        // SAFETY: caller guarantees slices valid.
        let down_sql = unsafe { read_slice_utf8(m.down_sql)? }.to_owned();
        out.push(OwnedMigrationSpec {
            version: m.version,
            reversible: m.reversible != 0,
            description,
            up_sql,
            down_sql,
        });
    }
    Ok(out)
}
