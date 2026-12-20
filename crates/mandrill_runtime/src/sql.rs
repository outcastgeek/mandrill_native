//! Async Turso MVCC SQL subsystem backed by `crates/effect_sql` and `crates/sqlx_turso`.
//!
//! Enforces:
//! - Turso native MVCC (`PRAGMA journal_mode = 'mvcc'` + `BEGIN CONCURRENT` via typed
//!   `TursoTransactionMode::Concurrent`, NEVER hardcoded to `BEGIN IMMEDIATE`).
//! - Dedicated connection checkout per active transaction with real async `ROLLBACK` on
//!   explicit rollback or runtime shutdown, and strict `CommitOutcomeUnknown` preservation
//!   on uncertain commit acknowledgment (quarantining the connection, NEVER silently retrying).
//! - Zero-JSON binary parameter binding (`MandrillSqlParam`) and owned rowset decoding
//!   (`SqlRowSet` -> `MandrillSqlCell` with borrowed UTF-8/blob slices).
//! - Reversible `effect_sql::SqlMigrator` (`up`, `down`, `plan_up`/`inspect_dirty`, `recover`).
//! - Effect-first async execution (`effect_future!` + `effect! { run; ... }`) delivering
//!   completions onto the regional `PreparedQueue` event ring (zero Tokio -> SBCL callbacks).

use crate::abi::{
    MandrillEvent, MandrillEventKind, MandrillSqlCell, MandrillSqlMigrationSpec, MandrillSqlParam,
    MandrillSqlParamKind, MandrillSqlTxMode, MandrillStatus,
};
use crate::event_ring::EventRing;
use crate::runtime::MandrillRuntimeEnv;
use core::future::Future;
use core::str::FromStr;
use effect::memory::MemoryError;
use effect::{Effect, Exit, effect, effect_future};
use effect_sql::{
    MigrationCatalog, MigrationStep, RecoveryDecision, Rollback, SQLX_JOURNAL, SqlError, SqlKernel,
    sql,
};
use effect_tokio::RuntimeOwner;
use native_interop::BorrowedSlice;
use sqlx::migrate::{Migration, MigrationType};
use sqlx::pool::PoolConnection;
use sqlx::{
    Arguments, AssertSqlSafe, Column, Decode, Executor, Row, SqlSafeStr, TypeInfo, ValueRef,
};
use sqlx_turso::{
    Turso, TursoArguments, TursoConnectOptions, TursoPool, TursoPoolOptions, TursoRow,
    TursoTransactionManager, TursoTransactionMode,
};
use std::borrow::Cow;
use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, PoisonError};

/// Decode a raw `u32` ABI discriminant into a typed [`MandrillSqlTxMode`].
///
/// # Errors
/// Returns [`MandrillStatus::InvalidArg`] for any unrecognized discriminant.
pub const fn tx_mode_from_u32(raw: u32) -> Result<MandrillSqlTxMode, MandrillStatus> {
    match raw {
        0 => Ok(MandrillSqlTxMode::Concurrent),
        1 => Ok(MandrillSqlTxMode::Deferred),
        2 => Ok(MandrillSqlTxMode::Immediate),
        3 => Ok(MandrillSqlTxMode::Exclusive),
        _ => Err(MandrillStatus::InvalidArg),
    }
}

/// Convert a [`MandrillSqlTxMode`] into the exact `sqlx_turso::TursoTransactionMode`.
#[must_use]
const fn to_turso_tx_mode(mode: MandrillSqlTxMode) -> TursoTransactionMode {
    match mode {
        MandrillSqlTxMode::Concurrent => TursoTransactionMode::Concurrent,
        MandrillSqlTxMode::Deferred => TursoTransactionMode::Deferred,
        MandrillSqlTxMode::Immediate => TursoTransactionMode::Immediate,
        MandrillSqlTxMode::Exclusive => TursoTransactionMode::Exclusive,
    }
}

/// Owned, detached SQL bound parameter parsed from zero-JSON [`MandrillSqlParam`].
#[derive(Clone, Debug)]
pub enum OwnedSqlParam {
    /// SQL `NULL`.
    Null,
    /// Signed 64-bit integer.
    Int64(i64),
    /// IEEE-754 64-bit float.
    Float64(f64),
    /// Boolean scalar.
    Bool(bool),
    /// Owned UTF-8 text.
    Text(String),
    /// Owned binary blob.
    Blob(Vec<u8>),
}

impl OwnedSqlParam {
    /// Parse a single C-ABI [`MandrillSqlParam`] into owned storage.
    ///
    /// # Safety
    /// Any `Text` or `Blob` `BorrowedSlice<u8>` in `raw` must be valid for the duration of this call.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidArg`] on unknown kinds, non-boolean `bool_val`, invalid
    /// slice pointers, or invalid UTF-8 in `Text` parameters.
    pub(crate) unsafe fn from_abi(raw: &MandrillSqlParam) -> Result<Self, MandrillStatus> {
        match raw.kind {
            0 => Ok(Self::Null),
            1 => Ok(Self::Int64(raw.int_val)),
            2 => Ok(Self::Float64(raw.float_val)),
            3 => match raw.bool_val {
                0 => Ok(Self::Bool(false)),
                1 => Ok(Self::Bool(true)),
                _ => Err(MandrillStatus::InvalidArg),
            },
            4 => {
                // SAFETY: caller guarantees `raw.bytes` is readable for the duration of `from_abi`.
                let bytes = unsafe { raw.bytes.as_slice() }.map_err(|_| MandrillStatus::InvalidArg)?;
                let text = core::str::from_utf8(bytes).map_err(|_| MandrillStatus::InvalidArg)?;
                Ok(Self::Text(text.to_owned()))
            }
            5 => {
                // SAFETY: caller guarantees `raw.bytes` is readable for the duration of `from_abi`.
                let bytes = unsafe { raw.bytes.as_slice() }.map_err(|_| MandrillStatus::InvalidArg)?;
                Ok(Self::Blob(bytes.to_vec()))
            }
            _ => Err(MandrillStatus::InvalidArg),
        }
    }

    /// Parse a slice of C-ABI [`MandrillSqlParam`] entries into owned parameters.
    ///
    /// # Safety
    /// Every `BorrowedSlice<u8>` embedded in `raw_params` must remain readable during this call.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidArg`] if any element fails validation.
    pub(crate) unsafe fn from_abi_slice(
        raw_params: &[MandrillSqlParam],
    ) -> Result<Vec<Self>, MandrillStatus> {
        let mut out = Vec::with_capacity(raw_params.len());
        for param in raw_params {
            // SAFETY: upheld by caller contract on `raw_params`.
            out.push(unsafe { Self::from_abi(param)? });
        }
        Ok(out)
    }
}

/// Owned decoded SQL cell backing zero-copy [`MandrillSqlCell`] borrows.
#[derive(Clone, Debug)]
pub enum SqlOwnedCell {
    /// SQL `NULL`.
    Null,
    /// Signed 64-bit integer.
    Int64(i64),
    /// IEEE-754 64-bit float.
    Float64(f64),
    /// Boolean scalar.
    Bool(bool),
    /// Owned UTF-8 text.
    Text(String),
    /// Owned binary blob.
    Blob(Vec<u8>),
}

impl SqlOwnedCell {
    /// Borrow this cell as a zero-JSON [`MandrillSqlCell`].
    #[must_use]
    pub(crate) fn as_abi_cell(&self) -> MandrillSqlCell {
        match self {
            Self::Null => MandrillSqlCell {
                kind: MandrillSqlParamKind::Null as u32,
                bool_val: 0,
                int_val: 0,
                float_val: 0.0,
                bytes: BorrowedSlice::from_slice(&[]),
            },
            Self::Int64(v) => MandrillSqlCell {
                kind: MandrillSqlParamKind::Int64 as u32,
                bool_val: 0,
                int_val: *v,
                float_val: 0.0,
                bytes: BorrowedSlice::from_slice(&[]),
            },
            Self::Float64(v) => MandrillSqlCell {
                kind: MandrillSqlParamKind::Float64 as u32,
                bool_val: 0,
                int_val: 0,
                float_val: *v,
                bytes: BorrowedSlice::from_slice(&[]),
            },
            Self::Bool(v) => MandrillSqlCell {
                kind: MandrillSqlParamKind::Bool as u32,
                bool_val: u32::from(*v),
                int_val: i64::from(*v),
                float_val: 0.0,
                bytes: BorrowedSlice::from_slice(&[]),
            },
            Self::Text(s) => MandrillSqlCell {
                kind: MandrillSqlParamKind::Text as u32,
                bool_val: 0,
                int_val: 0,
                float_val: 0.0,
                bytes: BorrowedSlice::from_slice(s.as_bytes()),
            },
            Self::Blob(b) => MandrillSqlCell {
                kind: MandrillSqlParamKind::Blob as u32,
                bool_val: 0,
                int_val: 0,
                float_val: 0.0,
                bytes: BorrowedSlice::from_slice(b.as_slice()),
            },
        }
    }
}

/// Owned tabular query result retaining column names and typed cells for zero-JSON C-ABI access.
#[derive(Clone, Debug)]
pub struct SqlRowSet {
    /// Ordered result column names.
    columns: Vec<String>,
    /// Ordered rows, each containing `columns.len()` cells.
    rows: Vec<Vec<SqlOwnedCell>>,
}

impl SqlRowSet {
    /// Number of decoded result rows.
    #[must_use]
    pub(crate) const fn row_count(&self) -> usize {
        self.rows.len()
    }

    /// Number of decoded result columns.
    #[must_use]
    pub(crate) const fn col_count(&self) -> usize {
        self.columns.len()
    }

    /// Borrow column name at `col`, if within bounds.
    #[must_use]
    pub(crate) fn col_name(&self, col: usize) -> Option<&str> {
        self.columns.get(col).map(String::as_str)
    }

    /// Borrow decoded cell `(row, col)` as a zero-JSON [`MandrillSqlCell`].
    #[must_use]
    pub(crate) fn cell(&self, row: usize, col: usize) -> Option<MandrillSqlCell> {
        self.rows
            .get(row)
            .and_then(|r| r.get(col))
            .map(SqlOwnedCell::as_abi_cell)
    }
}

/// Execution summary for a DML/DDL `exec_async` call.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct SqlExecSummary {
    /// Number of rows affected by the statement.
    pub(crate) rows_affected: u64,
    /// Last inserted row ID reported by Turso (`0` if not applicable).
    pub(crate) last_insert_rowid: i64,
}

/// Execution target for `query_async` / `exec_async`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SqlExecTarget {
    /// Execute directly on an open pool handle (`pool_id`).
    Pool(u64),
    /// Execute inside an active scoped transaction (`tx_id`).
    Transaction(u64),
}

/// Owned migration step parsed from [`MandrillSqlMigrationSpec`].
#[derive(Clone, Debug)]
pub struct OwnedMigrationSpec {
    /// Monotonically increasing positive migration version.
    pub(crate) version: i64,
    /// Whether this migration declares a reversible `down_sql`.
    pub(crate) reversible: bool,
    /// Stable migration description.
    pub(crate) description: String,
    /// Forward SQL script.
    pub(crate) up_sql: String,
    /// Reverse SQL script (required non-empty iff `reversible == true`).
    pub(crate) down_sql: String,
}

impl OwnedMigrationSpec {
    /// Parse a single C-ABI [`MandrillSqlMigrationSpec`] into owned storage.
    ///
    /// # Safety
    /// All embedded `BorrowedSlice<u8>` fields must remain readable during this call.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidArg`] on invalid UTF-8, invalid flags, empty description/SQL,
    /// or mismatch between `reversible` and `down_sql`.
    pub(crate) unsafe fn from_abi(raw: &MandrillSqlMigrationSpec) -> Result<Self, MandrillStatus> {
        let reversible = match raw.reversible {
            0 => false,
            1 => true,
            _ => return Err(MandrillStatus::InvalidArg),
        };
        if raw.version <= 0 {
            return Err(MandrillStatus::InvalidArg);
        }
        // SAFETY: caller guarantees embedded slices remain readable for this call.
        let desc_bytes =
            unsafe { raw.description.as_slice() }.map_err(|_| MandrillStatus::InvalidArg)?;
        // SAFETY: caller guarantees embedded slices remain readable for this call.
        let up_bytes = unsafe { raw.up_sql.as_slice() }.map_err(|_| MandrillStatus::InvalidArg)?;
        // SAFETY: caller guarantees embedded slices remain readable for this call.
        let down_bytes =
            unsafe { raw.down_sql.as_slice() }.map_err(|_| MandrillStatus::InvalidArg)?;

        let description = core::str::from_utf8(desc_bytes)
            .map_err(|_| MandrillStatus::InvalidArg)?
            .to_owned();
        let up_sql = core::str::from_utf8(up_bytes)
            .map_err(|_| MandrillStatus::InvalidArg)?
            .to_owned();
        let down_sql = core::str::from_utf8(down_bytes)
            .map_err(|_| MandrillStatus::InvalidArg)?
            .to_owned();

        if description.trim().is_empty() || up_sql.trim().is_empty() {
            return Err(MandrillStatus::InvalidArg);
        }
        if reversible && down_sql.trim().is_empty() {
            return Err(MandrillStatus::InvalidArg);
        }
        if !reversible && !down_sql.is_empty() {
            return Err(MandrillStatus::InvalidArg);
        }

        Ok(Self {
            version: raw.version,
            reversible,
            description,
            up_sql,
            down_sql,
        })
    }

    /// Parse a slice of C-ABI [`MandrillSqlMigrationSpec`] descriptors.
    ///
    /// # Safety
    /// Every embedded `BorrowedSlice<u8>` in `raw_specs` must remain readable during this call.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidArg`] if any entry fails validation.
    pub(crate) unsafe fn from_abi_slice(
        raw_specs: &[MandrillSqlMigrationSpec],
    ) -> Result<Vec<Self>, MandrillStatus> {
        let mut out = Vec::with_capacity(raw_specs.len());
        for spec in raw_specs {
            // SAFETY: upheld by caller contract.
            out.push(unsafe { Self::from_abi(spec)? });
        }
        Ok(out)
    }
}

/// Snapshot produced by `migrate_plan_async`.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct SqlMigrationPlanResult {
    /// Ordered pending forward migration versions not yet applied.
    pub(crate) pending_versions: Vec<i64>,
    /// Unresolved dirty migration version, if any.
    pub(crate) dirty_version: Option<i64>,
}

/// Active Turso pool entry retaining both the `TursoPool` and `SqlKernel`.
struct SqlPoolEntry {
    /// Underlying `sqlx_turso` pool.
    pool: TursoPool,
    /// `effect_sql::SqlKernel` sharing the same pool for `SqlMigrator` and Identity stores.
    kernel: SqlKernel,
}

/// Active scoped transaction owning a dedicated checked-out Turso connection.
struct ActiveTransaction {
    /// Owning pool ID (for targeted cleanup on `close_pool_async`).
    pool_id: u64,
    /// Dedicated checked-out connection serialized across async operations.
    conn: tokio::sync::Mutex<Option<PoolConnection<Turso>>>,
}

/// SQL subsystem state funded by `REGION_SQL` / `ProgramAllocator`.
pub struct SqlSubsystemState {
    /// Whether `REGION_SQL` was budgeted (`sql_bytes > 0`).
    enabled: bool,
    /// Set once `shutdown_async` starts to reject new handles deterministically.
    closed: AtomicBool,
    /// Monotonic non-zero ID generator for pools, transactions, rowsets, and plan snapshots.
    next_id: AtomicU64,
    /// Open Turso connection pools keyed by `pool_id`.
    pools: Mutex<HashMap<u64, SqlPoolEntry>>,
    /// Open scoped transactions keyed by `tx_id`.
    transactions: Mutex<HashMap<u64, Arc<ActiveTransaction>>>,
    /// Retained query result sets keyed by `rowset_id` until `rowset_release`.
    rowsets: Mutex<HashMap<u64, Arc<SqlRowSet>>>,
    /// Retained `exec_async` summaries keyed by `op_id`.
    exec_summaries: Mutex<HashMap<u64, SqlExecSummary>>,
    /// Retained `migrate_plan_async` snapshots keyed by `plan_id`.
    migration_plans: Mutex<HashMap<u64, SqlMigrationPlanResult>>,
}

impl SqlSubsystemState {
    /// Construct a new SQL subsystem state (`enabled == (cfg.sql_bytes > 0)`).
    #[must_use]
    pub(crate) fn new(enabled: bool) -> Self {
        Self {
            enabled,
            closed: AtomicBool::new(false),
            next_id: AtomicU64::new(1),
            pools: Mutex::new(HashMap::new()),
            transactions: Mutex::new(HashMap::new()),
            rowsets: Mutex::new(HashMap::new()),
            exec_summaries: Mutex::new(HashMap::new()),
            migration_plans: Mutex::new(HashMap::new()),
        }
    }

    /// Check subsystem enabled & open invariants before admitting work.
    fn check_active(&self) -> Result<(), MandrillStatus> {
        if !self.enabled {
            return Err(MandrillStatus::SubsystemDisabled);
        }
        if self.closed.load(Ordering::Acquire) {
            return Err(MandrillStatus::Closed);
        }
        Ok(())
    }

    /// Allocate the next monotonic non-zero handle ID.
    fn alloc_id(&self) -> u64 {
        self.next_id.fetch_add(1, Ordering::Relaxed)
    }

    /// Open a native Turso MVCC connection pool asynchronously.
    ///
    /// - Rejects `max_connections == 0` or empty `url` (zero silent clamps).
    /// - Always enables `PRAGMA foreign_keys = ON`.
    /// - Enables `PRAGMA journal_mode = 'mvcc'` via `TursoConnectOptions::mvcc(true)` when
    ///   `enable_mvcc` is set.
    ///
    /// # Errors
    /// Returns `(MandrillStatus, String)` on disabled subsystem, invalid arguments, or connection error.
    pub(crate) async fn open_pool_async(
        &self,
        url: &str,
        max_connections: u32,
        enable_mvcc: bool,
    ) -> Result<u64, (MandrillStatus, String)> {
        self.check_active()
            .map_err(|status| (status, String::from("SQL subsystem is disabled or closed")))?;
        let trimmed = url.trim();
        if trimmed.is_empty() {
            return Err((
                MandrillStatus::InvalidArg,
                String::from("Turso pool URL must not be empty"),
            ));
        }
        if max_connections == 0 {
            return Err((
                MandrillStatus::InvalidConfig,
                String::from("Turso pool max_connections must be >= 1"),
            ));
        }

        let options = build_turso_connect_options_async(trimmed, enable_mvcc).await?;
        let pool = TursoPoolOptions::new()
            .min_connections(1)
            .max_connections(max_connections)
            .connect_with(options)
            .await
            .map_err(|err| (map_sqlx_error(&err), format!("failed to open Turso pool: {err}")))?;

        let kernel = SqlKernel::new(pool.clone());
        let pool_id = self.alloc_id();
        let inserted = {
            let mut guard = self.pools.lock().unwrap_or_else(PoisonError::into_inner);
            if self.closed.load(Ordering::Acquire) {
                drop(guard);
                false
            } else {
                guard.insert(
                    pool_id,
                    SqlPoolEntry {
                        pool: pool.clone(),
                        kernel,
                    },
                );
                drop(guard);
                true
            }
        };
        if !inserted {
            pool.close().await;
            return Err((MandrillStatus::Closed, String::from("SQL subsystem closed")));
        }
        drop(pool);
        Ok(pool_id)
    }

    /// Open a native Turso MVCC connection pool synchronously using `rt_owner`.
    ///
    /// # Errors
    /// Returns `(MandrillStatus, String)` on invalid config or driver open failure.
    pub(crate) fn open_pool(
        &self,
        rt_owner: &RuntimeOwner,
        url: &str,
        max_connections: u32,
        enable_mvcc: bool,
    ) -> Result<u64, (MandrillStatus, String)> {
        rt_owner.block_on(self.open_pool_async(url, max_connections, enable_mvcc))
    }

    /// Clone the `TursoPool` handle for `pool_id` (used by `IdentitySubsystemState`).
    ///
    /// # Errors
    /// Returns [`MandrillStatus::SubsystemDisabled`], [`MandrillStatus::Closed`], or [`MandrillStatus::NotFound`].
    pub(crate) fn get_pool(&self, pool_id: u64) -> Result<TursoPool, MandrillStatus> {
        self.check_active()?;
        self.pools
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .get(&pool_id)
            .map(|entry| entry.pool.clone())
            .ok_or(MandrillStatus::NotFound)
    }

    /// Clone the `effect_sql::SqlKernel` handle for `pool_id`.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::SubsystemDisabled`], [`MandrillStatus::Closed`], or [`MandrillStatus::NotFound`].
    pub(crate) fn get_kernel(&self, pool_id: u64) -> Result<SqlKernel, MandrillStatus> {
        self.check_active()?;
        self.pools
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .get(&pool_id)
            .map(|entry| entry.kernel.clone())
            .ok_or(MandrillStatus::NotFound)
    }

    /// Close a specific pool, rolling back any active transactions bound to it first.
    pub(crate) async fn close_pool_async(&self, pool_id: u64) -> MandrillStatus {
        let Some(SqlPoolEntry { pool, kernel }) = self
            .pools
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .remove(&pool_id)
        else {
            return MandrillStatus::NotFound;
        };
        drop(kernel);

        // Roll back any lingering active transactions belonging to `pool_id`.
        let orphaned: Vec<Arc<ActiveTransaction>> = {
            let mut tx_guard = self
                .transactions
                .lock()
                .unwrap_or_else(PoisonError::into_inner);
            let matching_ids: Vec<u64> = tx_guard
                .iter()
                .filter_map(|(&id, tx)| (tx.pool_id == pool_id).then_some(id))
                .collect();
            let mut removed = Vec::with_capacity(matching_ids.len());
            for id in matching_ids {
                if let Some(tx) = tx_guard.remove(&id) {
                    removed.push(tx);
                }
            }
            drop(tx_guard);
            removed
        };
        for tx in orphaned {
            rollback_and_release_tx(&tx).await;
        }

        pool.close().await;
        drop(pool);
        MandrillStatus::Ok
    }

    /// Begin a scoped async Turso transaction in `mode` (`BEGIN CONCURRENT`, `BEGIN DEFERRED`,
    /// `BEGIN IMMEDIATE`, or `BEGIN EXCLUSIVE`) and emit `MandrillEventKind::SqlOpComplete`
    /// with `resource_id = tx_id` onto `EventRing`.
    pub(crate) fn tx_begin_async(
        self: &Arc<Self>,
        env: &Arc<MandrillRuntimeEnv>,
        rt_owner: &RuntimeOwner,
        pool_id: u64,
        mode: MandrillSqlTxMode,
        op_id: u64,
    ) -> MandrillStatus {
        if let Err(status) = self.check_active() {
            return status;
        }
        let state = Arc::clone(self);
        let turso_mode = to_turso_tx_mode(mode);
        spawn_sql_event_effect(env, rt_owner, async move {
            let pool = match state.get_pool(pool_id) {
                Ok(p) => p,
                Err(status) => return sql_complete_event(status, op_id, 0, 0),
            };
            let conn = match acquire_and_begin_tx(&pool, turso_mode).await {
                Ok(c) => c,
                Err(status) => return sql_complete_event(status, op_id, 0, 0),
            };
            drop(pool);
            let tx_id = state.alloc_id();
            let active = Arc::new(ActiveTransaction {
                pool_id,
                conn: tokio::sync::Mutex::new(Some(conn)),
            });
            let inserted = {
                let mut guard = state
                    .transactions
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner);
                if state.closed.load(Ordering::Acquire) {
                    false
                } else {
                    guard.insert(tx_id, Arc::clone(&active));
                    true
                }
            };
            if !inserted {
                rollback_and_release_tx(&active).await;
                return sql_complete_event(MandrillStatus::Closed, op_id, 0, 0);
            }
            sql_complete_event(MandrillStatus::Ok, op_id, tx_id, 0)
        })
    }

    /// Create a named savepoint (`SAVEPOINT <name>`) inside an active transaction.
    pub(crate) fn tx_savepoint_async(
        self: &Arc<Self>,
        env: &Arc<MandrillRuntimeEnv>,
        rt_owner: &RuntimeOwner,
        tx_id: u64,
        name: String,
        op_id: u64,
    ) -> MandrillStatus {
        self.tx_savepoint_op_async(env, rt_owner, tx_id, name, SavepointOp::Create, op_id)
    }

    /// Release a named savepoint (`RELEASE SAVEPOINT <name>`) inside an active transaction.
    pub(crate) fn tx_release_savepoint_async(
        self: &Arc<Self>,
        env: &Arc<MandrillRuntimeEnv>,
        rt_owner: &RuntimeOwner,
        tx_id: u64,
        name: String,
        op_id: u64,
    ) -> MandrillStatus {
        self.tx_savepoint_op_async(env, rt_owner, tx_id, name, SavepointOp::Release, op_id)
    }

    /// Roll back to a named savepoint (`ROLLBACK TO SAVEPOINT <name>`) inside an active transaction.
    pub(crate) fn tx_rollback_to_savepoint_async(
        self: &Arc<Self>,
        env: &Arc<MandrillRuntimeEnv>,
        rt_owner: &RuntimeOwner,
        tx_id: u64,
        name: String,
        op_id: u64,
    ) -> MandrillStatus {
        self.tx_savepoint_op_async(env, rt_owner, tx_id, name, SavepointOp::RollbackTo, op_id)
    }

    /// Shared async savepoint execution validating identifier syntax `[A-Za-z_][A-Za-z0-9_]*`.
    fn tx_savepoint_op_async(
        self: &Arc<Self>,
        env: &Arc<MandrillRuntimeEnv>,
        rt_owner: &RuntimeOwner,
        tx_id: u64,
        name: String,
        op: SavepointOp,
        op_id: u64,
    ) -> MandrillStatus {
        if let Err(status) = self.check_active() {
            return status;
        }
        if let Err(status) = validate_sql_identifier(&name) {
            return status;
        }
        let state = Arc::clone(self);
        spawn_sql_event_effect(env, rt_owner, async move {
            let Some(tx) = state.lookup_transaction(tx_id) else {
                return sql_complete_event(MandrillStatus::NotFound, op_id, tx_id, 0);
            };
            let statement = match op {
                SavepointOp::Create => format!("SAVEPOINT {name}"),
                SavepointOp::Release => format!("RELEASE SAVEPOINT {name}"),
                SavepointOp::RollbackTo => format!("ROLLBACK TO SAVEPOINT {name}"),
            };
            let mut conn_guard = tx.conn.lock().await;
            let Some(conn) = conn_guard.as_mut() else {
                return sql_complete_event(MandrillStatus::Closed, op_id, tx_id, 0);
            };
            let exec_res = (&mut **conn)
                .execute(AssertSqlSafe(statement).into_sql_str())
                .await;
            drop(conn_guard);
            match exec_res {
                Ok(_) => sql_complete_event(MandrillStatus::Ok, op_id, tx_id, 0),
                Err(err) => sql_complete_event(map_sqlx_error(&err), op_id, tx_id, 0),
            }
        })
    }

    /// Commit an active scoped transaction asynchronously.
    ///
    /// - Removes `tx_id` linearly so a transaction cannot be double-committed.
    /// - Maps MVCC snapshot/write conflicts to [`MandrillStatus::Conflict`].
    /// - Maps uncertain commit/transport failures to [`MandrillStatus::CommitOutcomeUnknown`],
    ///   quarantining the connection via `close()` and NEVER silently retrying.
    pub(crate) fn tx_commit_async(
        self: &Arc<Self>,
        env: &Arc<MandrillRuntimeEnv>,
        rt_owner: &RuntimeOwner,
        tx_id: u64,
        op_id: u64,
    ) -> MandrillStatus {
        if let Err(status) = self.check_active() {
            return status;
        }
        let state = Arc::clone(self);
        spawn_sql_event_effect(env, rt_owner, async move {
            let Some(tx) = state.remove_transaction(tx_id) else {
                return sql_complete_event(MandrillStatus::NotFound, op_id, tx_id, 0);
            };
            let mut conn_guard = tx.conn.lock().await;
            let Some(mut conn) = conn_guard.take() else {
                return sql_complete_event(MandrillStatus::Closed, op_id, tx_id, 0);
            };
            drop(conn_guard);

            match TursoTransactionManager::commit_owned(&mut conn).await {
                Ok(()) => {
                    drop(conn);
                    sql_complete_event(MandrillStatus::Ok, op_id, tx_id, 0)
                }
                Err(err) => {
                    let status = classify_commit_error(&err);
                    if status == MandrillStatus::Conflict {
                        // Attempt explicit rollback; quarantine connection if rollback fails.
                        if TursoTransactionManager::rollback_owned(&mut conn)
                            .await
                            .is_err()
                        {
                            let _ = conn.close().await;
                        }
                    } else {
                        // Uncertain commit outcome: quarantine connection, NEVER reuse or retry.
                        let _ = conn.close().await;
                    }
                    sql_complete_event(status, op_id, tx_id, 0)
                }
            }
        })
    }

    /// Roll back an active scoped transaction asynchronously before releasing its connection.
    pub(crate) fn tx_rollback_async(
        self: &Arc<Self>,
        env: &Arc<MandrillRuntimeEnv>,
        rt_owner: &RuntimeOwner,
        tx_id: u64,
        op_id: u64,
    ) -> MandrillStatus {
        if let Err(status) = self.check_active() {
            return status;
        }
        let state = Arc::clone(self);
        spawn_sql_event_effect(env, rt_owner, async move {
            let Some(tx) = state.remove_transaction(tx_id) else {
                return sql_complete_event(MandrillStatus::NotFound, op_id, tx_id, 0);
            };
            let status = rollback_and_release_tx(&tx).await;
            sql_complete_event(status, op_id, tx_id, 0)
        })
    }

    /// Execute a zero-JSON parameterized SQL query against a pool or active transaction,
    /// storing the decoded [`SqlRowSet`] and emitting `MandrillEventKind::SqlOpComplete`
    /// with `resource_id = rowset_id` and `aux_id = row_count`.
    pub(crate) fn query_async(
        self: &Arc<Self>,
        env: &Arc<MandrillRuntimeEnv>,
        rt_owner: &RuntimeOwner,
        target: SqlExecTarget,
        sql_text: String,
        params: Vec<OwnedSqlParam>,
        op_id: u64,
    ) -> MandrillStatus {
        if let Err(status) = self.check_active() {
            return status;
        }
        if sql_text.trim().is_empty() {
            return MandrillStatus::InvalidArg;
        }
        let state = Arc::clone(self);
        spawn_sql_event_effect(env, rt_owner, async move {
            let args = match build_turso_arguments(&params) {
                Ok(a) => a,
                Err(status) => return sql_complete_event(status, op_id, 0, 0),
            };
            let rows_res = match target {
                SqlExecTarget::Pool(pool_id) => {
                    let pool = match state.get_pool(pool_id) {
                        Ok(p) => p,
                        Err(status) => return sql_complete_event(status, op_id, 0, 0),
                    };
                    sqlx::query_with(AssertSqlSafe(sql_text).into_sql_str(), args)
                        .fetch_all(&pool)
                        .await
                }
                SqlExecTarget::Transaction(tx_id) => {
                    let Some(tx) = state.lookup_transaction(tx_id) else {
                        return sql_complete_event(MandrillStatus::NotFound, op_id, 0, 0);
                    };
                    let mut conn_guard = tx.conn.lock().await;
                    let Some(conn) = conn_guard.as_mut() else {
                        return sql_complete_event(MandrillStatus::Closed, op_id, 0, 0);
                    };
                    let fetched = sqlx::query_with(AssertSqlSafe(sql_text).into_sql_str(), args)
                        .fetch_all(&mut **conn)
                        .await;
                    drop(conn_guard);
                    fetched
                }
            };
            let rows = match rows_res {
                Ok(r) => r,
                Err(err) => return sql_complete_event(map_sqlx_error(&err), op_id, 0, 0),
            };
            let rowset = match decode_rowset(&rows) {
                Ok(rs) => rs,
                Err(status) => return sql_complete_event(status, op_id, 0, 0),
            };
            let row_count = u64::try_from(rowset.row_count()).unwrap_or(u64::MAX);
            let rowset_id = state.alloc_id();
            let inserted = {
                let mut guard = state.rowsets.lock().unwrap_or_else(PoisonError::into_inner);
                if state.closed.load(Ordering::Acquire) {
                    false
                } else {
                    guard.insert(rowset_id, Arc::new(rowset));
                    true
                }
            };
            if !inserted {
                return sql_complete_event(MandrillStatus::Closed, op_id, 0, 0);
            }
            sql_complete_event(MandrillStatus::Ok, op_id, rowset_id, row_count)
        })
    }

    /// Execute a zero-JSON parameterized DML/DDL statement against a pool or active transaction,
    /// emitting `MandrillEventKind::SqlOpComplete` with `resource_id = rows_affected` and
    /// `aux_id = last_insert_rowid` (and retaining the typed [`SqlExecSummary`] under `op_id`).
    pub(crate) fn exec_async(
        self: &Arc<Self>,
        env: &Arc<MandrillRuntimeEnv>,
        rt_owner: &RuntimeOwner,
        target: SqlExecTarget,
        sql_text: String,
        params: Vec<OwnedSqlParam>,
        op_id: u64,
    ) -> MandrillStatus {
        if let Err(status) = self.check_active() {
            return status;
        }
        if sql_text.trim().is_empty() {
            return MandrillStatus::InvalidArg;
        }
        let state = Arc::clone(self);
        spawn_sql_event_effect(env, rt_owner, async move {
            let args = match build_turso_arguments(&params) {
                Ok(a) => a,
                Err(status) => return sql_complete_event(status, op_id, 0, 0),
            };
            let exec_res = match target {
                SqlExecTarget::Pool(pool_id) => {
                    let pool = match state.get_pool(pool_id) {
                        Ok(p) => p,
                        Err(status) => return sql_complete_event(status, op_id, 0, 0),
                    };
                    sqlx::query_with(AssertSqlSafe(sql_text).into_sql_str(), args)
                        .execute(&pool)
                        .await
                }
                SqlExecTarget::Transaction(tx_id) => {
                    let Some(tx) = state.lookup_transaction(tx_id) else {
                        return sql_complete_event(MandrillStatus::NotFound, op_id, 0, 0);
                    };
                    let mut conn_guard = tx.conn.lock().await;
                    let Some(conn) = conn_guard.as_mut() else {
                        return sql_complete_event(MandrillStatus::Closed, op_id, 0, 0);
                    };
                    let executed = sqlx::query_with(AssertSqlSafe(sql_text).into_sql_str(), args)
                        .execute(&mut **conn)
                        .await;
                    drop(conn_guard);
                    executed
                }
            };
            let result = match exec_res {
                Ok(res) => res,
                Err(err) => return sql_complete_event(map_sqlx_error(&err), op_id, 0, 0),
            };
            let rows_affected = result.rows_affected();
            let last_insert_rowid = result.last_insert_rowid();
            {
                let mut guard = state
                    .exec_summaries
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner);
                if !state.closed.load(Ordering::Acquire) {
                    guard.insert(
                        op_id,
                        SqlExecSummary {
                            rows_affected,
                            last_insert_rowid,
                        },
                    );
                }
            }
            let aux = u64::from_ne_bytes(last_insert_rowid.to_ne_bytes());
            sql_complete_event(MandrillStatus::Ok, op_id, rows_affected, aux)
        })
    }

    /// Take and remove the retained [`SqlExecSummary`] for `op_id`.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::NotFound`] if no summary exists for `op_id`.
    pub(crate) fn take_exec_summary(&self, op_id: u64) -> Result<SqlExecSummary, MandrillStatus> {
        self.exec_summaries
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .remove(&op_id)
            .ok_or(MandrillStatus::NotFound)
    }

    /// Retain a shared reference to a live [`SqlRowSet`] by `rowset_id`.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::NotFound`] if `rowset_id` does not exist or was released.
    pub(crate) fn rowset(&self, rowset_id: u64) -> Result<Arc<SqlRowSet>, MandrillStatus> {
        self.rowsets
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .get(&rowset_id)
            .map(Arc::clone)
            .ok_or(MandrillStatus::NotFound)
    }

    /// Release a retained [`SqlRowSet`] handle, freeing its backing memory deterministically.
    pub(crate) fn rowset_release(&self, rowset_id: u64) -> MandrillStatus {
        let removed = self
            .rowsets
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .remove(&rowset_id)
            .is_some();
        if removed {
            MandrillStatus::Ok
        } else {
            MandrillStatus::NotFound
        }
    }

    /// Apply all pending forward migrations via `effect_sql::SqlMigrator` (`initialize` + `up`).
    ///
    /// Emits `MandrillEventKind::SqlOpComplete` with `resource_id = applied_count`.
    pub(crate) fn migrate_up_async(
        self: &Arc<Self>,
        env: &Arc<MandrillRuntimeEnv>,
        rt_owner: &RuntimeOwner,
        pool_id: u64,
        specs: Vec<OwnedMigrationSpec>,
        op_id: u64,
    ) -> MandrillStatus {
        if let Err(status) = self.check_active() {
            return status;
        }
        let state = Arc::clone(self);
        spawn_sql_event_effect(env, rt_owner, async move {
            let kernel = match state.get_kernel(pool_id) {
                Ok(k) => k,
                Err(status) => return sql_complete_event(status, op_id, 0, 0),
            };
            let catalog = match build_migration_catalog(&specs) {
                Ok(c) => c,
                Err(status) => return sql_complete_event(status, op_id, 0, 0),
            };
            let migrator = match sql! { migrator; kernel: kernel, catalog: catalog, } {
                Ok(m) => m,
                Err(err) => return sql_complete_event(map_effect_sql_error(&err), op_id, 0, 0),
            };
            if let Err(err) = sql! { migrate_initialize; migrator: migrator, }.await {
                return sql_complete_event(map_effect_sql_error(&err), op_id, 0, 0);
            }
            match sql! { migrate_up; migrator: migrator, }.await {
                Ok(applied) => {
                    let count = u64::try_from(applied).unwrap_or(u64::MAX);
                    sql_complete_event(MandrillStatus::Ok, op_id, count, 0)
                }
                Err(err) => sql_complete_event(map_effect_sql_error(&err), op_id, 0, 0),
            }
        })
    }

    /// Revert `count` reversible tail migrations via `effect_sql::SqlMigrator` (`plan_down` + `down`).
    ///
    /// Emits `MandrillEventKind::SqlOpComplete` with `resource_id = reverted_count`.
    pub(crate) fn migrate_down_async(
        self: &Arc<Self>,
        env: &Arc<MandrillRuntimeEnv>,
        rt_owner: &RuntimeOwner,
        pool_id: u64,
        specs: Vec<OwnedMigrationSpec>,
        count: usize,
        op_id: u64,
    ) -> MandrillStatus {
        if let Err(status) = self.check_active() {
            return status;
        }
        if count == 0 {
            return MandrillStatus::InvalidArg;
        }
        let state = Arc::clone(self);
        spawn_sql_event_effect(env, rt_owner, async move {
            let kernel = match state.get_kernel(pool_id) {
                Ok(k) => k,
                Err(status) => return sql_complete_event(status, op_id, 0, 0),
            };
            let catalog = match build_migration_catalog(&specs) {
                Ok(c) => c,
                Err(status) => return sql_complete_event(status, op_id, 0, 0),
            };
            let migrator = match sql! { migrator; kernel: kernel, catalog: catalog, } {
                Ok(m) => m,
                Err(err) => return sql_complete_event(map_effect_sql_error(&err), op_id, 0, 0),
            };
            let plan = match migrator.plan_down(count).await {
                Ok(p) => p,
                Err(err) => return sql_complete_event(map_effect_sql_error(&err), op_id, 0, 0),
            };
            match migrator.down(plan).await {
                Ok(reverted) => {
                    let reverted_u64 = u64::try_from(reverted).unwrap_or(u64::MAX);
                    sql_complete_event(MandrillStatus::Ok, op_id, reverted_u64, 0)
                }
                Err(err) => sql_complete_event(map_effect_sql_error(&err), op_id, 0, 0),
            }
        })
    }

    /// Inspect dirty migration state and compute pending forward migration versions via
    /// `effect_sql::SqlMigrator` (`inspect_dirty` + `plan_up`).
    ///
    /// Emits `MandrillEventKind::SqlOpComplete` with `resource_id = plan_id` and
    /// `aux_id = pending_versions.len()`.
    pub(crate) fn migrate_plan_async(
        self: &Arc<Self>,
        env: &Arc<MandrillRuntimeEnv>,
        rt_owner: &RuntimeOwner,
        pool_id: u64,
        specs: Vec<OwnedMigrationSpec>,
        op_id: u64,
    ) -> MandrillStatus {
        if let Err(status) = self.check_active() {
            return status;
        }
        let state = Arc::clone(self);
        spawn_sql_event_effect(env, rt_owner, async move {
            let kernel = match state.get_kernel(pool_id) {
                Ok(k) => k,
                Err(status) => return sql_complete_event(status, op_id, 0, 0),
            };
            let catalog = match build_migration_catalog(&specs) {
                Ok(c) => c,
                Err(status) => return sql_complete_event(status, op_id, 0, 0),
            };
            let migrator = match sql! { migrator; kernel: kernel, catalog: catalog, } {
                Ok(m) => m,
                Err(err) => return sql_complete_event(map_effect_sql_error(&err), op_id, 0, 0),
            };
            let dirty = match migrator.inspect_dirty().await {
                Ok(d) => d,
                Err(err) => return sql_complete_event(map_effect_sql_error(&err), op_id, 0, 0),
            };
            let result = if let Some(dirty_step) = dirty {
                SqlMigrationPlanResult {
                    pending_versions: Vec::new(),
                    dirty_version: Some(dirty_step.version()),
                }
            } else {
                match migrator.plan_up().await {
                    Ok(pending_versions) => SqlMigrationPlanResult {
                        pending_versions,
                        dirty_version: None,
                    },
                    Err(err) => {
                        return sql_complete_event(map_effect_sql_error(&err), op_id, 0, 0);
                    }
                }
            };
            let pending_len = u64::try_from(result.pending_versions.len()).unwrap_or(u64::MAX);
            let plan_id = state.alloc_id();
            {
                let mut guard = state
                    .migration_plans
                    .lock()
                    .unwrap_or_else(PoisonError::into_inner);
                if state.closed.load(Ordering::Acquire) {
                    return sql_complete_event(MandrillStatus::Closed, op_id, 0, 0);
                }
                guard.insert(plan_id, result);
            }
            sql_complete_event(MandrillStatus::Ok, op_id, plan_id, pending_len)
        })
    }

    /// Take and remove a retained [`SqlMigrationPlanResult`] by `plan_id`.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::NotFound`] if `plan_id` is absent.
    pub(crate) fn take_migration_plan(
        &self,
        plan_id: u64,
    ) -> Result<SqlMigrationPlanResult, MandrillStatus> {
        self.migration_plans
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .remove(&plan_id)
            .ok_or(MandrillStatus::NotFound)
    }

    /// Reconcile a dirty migration marker under database write authority via
    /// `effect_sql::SqlMigrator::recover`, applying the operator's explicit `step_applied` decision.
    pub(crate) fn migrate_recover_async(
        self: &Arc<Self>,
        env: &Arc<MandrillRuntimeEnv>,
        rt_owner: &RuntimeOwner,
        pool_id: u64,
        specs: Vec<OwnedMigrationSpec>,
        step_applied: bool,
        op_id: u64,
    ) -> MandrillStatus {
        if let Err(status) = self.check_active() {
            return status;
        }
        let state = Arc::clone(self);
        spawn_sql_event_effect(env, rt_owner, async move {
            let kernel = match state.get_kernel(pool_id) {
                Ok(k) => k,
                Err(status) => return sql_complete_event(status, op_id, 0, 0),
            };
            let catalog = match build_migration_catalog(&specs) {
                Ok(c) => c,
                Err(status) => return sql_complete_event(status, op_id, 0, 0),
            };
            let migrator = match sql! { migrator; kernel: kernel, catalog: catalog, } {
                Ok(m) => m,
                Err(err) => return sql_complete_event(map_effect_sql_error(&err), op_id, 0, 0),
            };
            let decision = if step_applied {
                RecoveryDecision::StepApplied
            } else {
                RecoveryDecision::StepNotApplied
            };
            match migrator
                .recover(move |_dirty, _conn| Box::pin(async move { Ok(decision) }))
                .await
            {
                Ok(()) => sql_complete_event(MandrillStatus::Ok, op_id, 0, 0),
                Err(err) => sql_complete_event(map_effect_sql_error(&err), op_id, 0, 0),
            }
        })
    }

    /// Synchronous-await helper for `mandrill_sql_tx_begin` (called on host thread via `block_on`).
    pub(crate) async fn tx_begin_now(
        &self,
        pool_id: u64,
        mode: MandrillSqlTxMode,
    ) -> Result<u64, MandrillStatus> {
        self.check_active()?;
        let pool = self.get_pool(pool_id)?;
        let turso_mode = to_turso_tx_mode(mode);
        let conn = acquire_and_begin_tx(&pool, turso_mode).await?;
        drop(pool);
        let tx_id = self.alloc_id();
        let active = Arc::new(ActiveTransaction {
            pool_id,
            conn: tokio::sync::Mutex::new(Some(conn)),
        });
        let inserted = {
            let mut guard = self
                .transactions
                .lock()
                .unwrap_or_else(PoisonError::into_inner);
            if self.closed.load(Ordering::Acquire) {
                false
            } else {
                guard.insert(tx_id, Arc::clone(&active));
                true
            }
        };
        if !inserted {
            rollback_and_release_tx(&active).await;
            return Err(MandrillStatus::Closed);
        }
        Ok(tx_id)
    }

    /// Synchronous-await helper for `mandrill_sql_tx_exec`.
    pub(crate) async fn tx_exec_now(
        &self,
        tx_id: u64,
        sql_text: String,
        params: &[OwnedSqlParam],
    ) -> Result<u64, MandrillStatus> {
        self.check_active()?;
        if sql_text.trim().is_empty() {
            return Err(MandrillStatus::InvalidArg);
        }
        let args = build_turso_arguments(params)?;
        let tx = self.lookup_transaction(tx_id).ok_or(MandrillStatus::NotFound)?;
        let mut conn_guard = tx.conn.lock().await;
        let conn = conn_guard.as_mut().ok_or(MandrillStatus::Closed)?;
        let res = sqlx::query_with(AssertSqlSafe(sql_text).into_sql_str(), args)
            .execute(&mut **conn)
            .await
            .map_err(|e| map_sqlx_error(&e))?;
        drop(conn_guard);
        Ok(res.rows_affected())
    }

    /// Synchronous-await helper for `mandrill_sql_tx_query`.
    pub(crate) async fn tx_query_now(
        &self,
        tx_id: u64,
        sql_text: String,
        params: &[OwnedSqlParam],
    ) -> Result<u64, MandrillStatus> {
        self.check_active()?;
        if sql_text.trim().is_empty() {
            return Err(MandrillStatus::InvalidArg);
        }
        let args = build_turso_arguments(params)?;
        let tx = self.lookup_transaction(tx_id).ok_or(MandrillStatus::NotFound)?;
        let mut conn_guard = tx.conn.lock().await;
        let conn = conn_guard.as_mut().ok_or(MandrillStatus::Closed)?;
        let rows = sqlx::query_with(AssertSqlSafe(sql_text).into_sql_str(), args)
            .fetch_all(&mut **conn)
            .await
            .map_err(|e| map_sqlx_error(&e))?;
        drop(conn_guard);
        let rowset = decode_rowset(&rows)?;
        let rowset_id = self.alloc_id();
        let inserted = {
            let mut guard = self.rowsets.lock().unwrap_or_else(PoisonError::into_inner);
            if self.closed.load(Ordering::Acquire) {
                false
            } else {
                guard.insert(rowset_id, Arc::new(rowset));
                true
            }
        };
        if !inserted {
            return Err(MandrillStatus::Closed);
        }
        Ok(rowset_id)
    }

    /// Synchronous-await helper for `mandrill_sql_tx_commit`.
    pub(crate) async fn tx_commit_now(&self, tx_id: u64) -> MandrillStatus {
        if let Err(status) = self.check_active() {
            return status;
        }
        let Some(tx) = self.remove_transaction(tx_id) else {
            return MandrillStatus::NotFound;
        };
        let mut conn_guard = tx.conn.lock().await;
        let Some(mut conn) = conn_guard.take() else {
            return MandrillStatus::Closed;
        };
        drop(conn_guard);
        match TursoTransactionManager::commit_owned(&mut conn).await {
            Ok(()) => {
                drop(conn);
                MandrillStatus::Ok
            }
            Err(err) => {
                let status = classify_commit_error(&err);
                let _ = conn.close().await;
                status
            }
        }
    }

    /// Synchronous-await helper for `mandrill_sql_tx_rollback`.
    pub(crate) async fn tx_rollback_now(&self, tx_id: u64) -> MandrillStatus {
        if let Err(status) = self.check_active() {
            return status;
        }
        let Some(tx) = self.remove_transaction(tx_id) else {
            return MandrillStatus::NotFound;
        };
        rollback_and_release_tx(&tx).await;
        MandrillStatus::Ok
    }

    /// Synchronous-await helper for `mandrill_sql_migrate_up`.
    pub(crate) async fn migrate_up_now(
        &self,
        pool_id: u64,
        specs: &[OwnedMigrationSpec],
    ) -> Result<u64, MandrillStatus> {
        self.check_active()?;
        let kernel = self.get_kernel(pool_id)?;
        let catalog = build_migration_catalog(specs)?;
        let migrator = sql! { migrator; kernel: kernel, catalog: catalog, }
            .map_err(|e| map_effect_sql_error(&e))?;
        sql! { migrate_initialize; migrator: migrator, }
            .await
            .map_err(|e| map_effect_sql_error(&e))?;
        let applied = sql! { migrate_up; migrator: migrator, }
            .await
            .map_err(|e| map_effect_sql_error(&e))?;
        drop(migrator);
        Ok(u64::try_from(applied).unwrap_or(u64::MAX))
    }

    /// Synchronous-await helper for `mandrill_sql_migrate_down` targeting `target_version`.
    pub(crate) async fn migrate_down_to_version_now(
        &self,
        pool_id: u64,
        specs: &[OwnedMigrationSpec],
        target_version: i64,
    ) -> Result<u64, MandrillStatus> {
        self.check_active()?;
        let kernel = self.get_kernel(pool_id)?;
        let catalog = build_migration_catalog(specs)?;
        let migrator = sql! { migrator; kernel: kernel, catalog: catalog, }
            .map_err(|e| map_effect_sql_error(&e))?;
        let pending = migrator
            .plan_up()
            .await
            .map_err(|e| map_effect_sql_error(&e))?;
        let count = specs
            .iter()
            .filter(|spec| spec.version > target_version && !pending.contains(&spec.version))
            .count();
        if count == 0 {
            drop(migrator);
            return Ok(0);
        }
        let reverted = migrator
            .down(
                migrator
                    .plan_down(count)
                    .await
                    .map_err(|e| map_effect_sql_error(&e))?,
            )
            .await
            .map_err(|e| map_effect_sql_error(&e))?;
        drop(migrator);
        Ok(u64::try_from(reverted).unwrap_or(u64::MAX))
    }

    /// Deterministic shutdown: rolls back every lingering active transaction asynchronously,
    /// releases all retained rowsets/summaries/plans, and closes every open Turso pool.
    pub(crate) async fn shutdown_async(&self) {
        self.closed.store(true, Ordering::Release);

        let active_txs: Vec<Arc<ActiveTransaction>> = self
            .transactions
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .drain()
            .map(|(_, tx)| tx)
            .collect();
        for tx in active_txs {
            rollback_and_release_tx(&tx).await;
        }

        self.rowsets
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clear();
        self.exec_summaries
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clear();
        self.migration_plans
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clear();

        let open_pools: Vec<SqlPoolEntry> = self
            .pools
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .drain()
            .map(|(_, entry)| entry)
            .collect();
        for entry in open_pools {
            entry.pool.close().await;
        }
    }

    /// Look up an active transaction without removing it.
    fn lookup_transaction(&self, tx_id: u64) -> Option<Arc<ActiveTransaction>> {
        self.transactions
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .get(&tx_id)
            .map(Arc::clone)
    }

    /// Linearly remove an active transaction for terminal settlement (`commit` or `rollback`).
    fn remove_transaction(&self, tx_id: u64) -> Option<Arc<ActiveTransaction>> {
        self.transactions
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .remove(&tx_id)
    }
}

/// Internal savepoint command discriminator.
#[derive(Clone, Copy)]
enum SavepointOp {
    /// `SAVEPOINT <name>`.
    Create,
    /// `RELEASE SAVEPOINT <name>`.
    Release,
    /// `ROLLBACK TO SAVEPOINT <name>`.
    RollbackTo,
}

/// Build validated `TursoConnectOptions` with mandatory `foreign_keys = ON` and optional native MVCC.
///
/// For local file-backed databases, retains a single shared `turso::Database` handle inside
/// `TursoConnectOptions::from_native_database` and enables `PRAGMA journal_mode = 'mvcc'` once
/// at pool-open time so connection checkouts reuse the live MVCC database handle without
/// repeatedly reopening the file or replaying the MVCC log on every query.
async fn build_turso_connect_options_async(
    url: &str,
    enable_mvcc: bool,
) -> Result<TursoConnectOptions, (MandrillStatus, String)> {
    if url == ":memory:" || url == "turso::memory:" || url == "turso://:memory:" {
        let mut opts = TursoConnectOptions::new()
            .in_memory(true)
            .pragma("foreign_keys", Some("ON".to_owned()));
        if enable_mvcc {
            opts = opts.mvcc(true);
        }
        return Ok(opts);
    }
    if url.starts_with("turso:") {
        let mut opts = TursoConnectOptions::from_str(url)
            .map_err(|err| (MandrillStatus::InvalidConfig, format!("invalid Turso URL: {err}")))?
            .pragma("foreign_keys", Some("ON".to_owned()));
        if enable_mvcc {
            opts = opts.mvcc(true);
        }
        return Ok(opts);
    }
    let db = sqlx_turso::turso::Builder::new_local(url)
        .build()
        .await
        .map_err(|err| {
            (
                MandrillStatus::IoError,
                format!("failed to open local Turso database '{url}': {err}"),
            )
        })?;
    if enable_mvcc {
        let setup_conn = db.connect().map_err(|err| {
            (
                MandrillStatus::IoError,
                format!("failed to open setup connection for '{url}': {err}"),
            )
        })?;
        setup_conn
            .pragma_update("journal_mode", "'mvcc'")
            .await
            .map_err(|err| {
                (
                    MandrillStatus::ProtocolError,
                    format!("failed to enable Turso MVCC on '{url}': {err}"),
                )
            })?;
        drop(setup_conn);
    }
    Ok(TursoConnectOptions::from_native_database(db)
        .pragma("foreign_keys", Some("ON".to_owned())))
}

/// Validate a SQL identifier strictly against `[A-Za-z_][A-Za-z0-9_]*`.
fn validate_sql_identifier(name: &str) -> Result<(), MandrillStatus> {
    let mut bytes = name.bytes();
    let Some(first) = bytes.next() else {
        return Err(MandrillStatus::InvalidArg);
    };
    if !(first.is_ascii_alphabetic() || first == b'_') {
        return Err(MandrillStatus::InvalidArg);
    }
    for byte in bytes {
        if !(byte.is_ascii_alphanumeric() || byte == b'_') {
            return Err(MandrillStatus::InvalidArg);
        }
    }
    Ok(())
}

/// Bind owned SQL parameters into a `TursoArguments` buffer with zero JSON round-tripping.
fn build_turso_arguments(params: &[OwnedSqlParam]) -> Result<TursoArguments, MandrillStatus> {
    let mut args = TursoArguments::default();
    args.try_reserve_exact(params.len())
        .map_err(|_| MandrillStatus::MemoryUnderbudget)?;
    for param in params {
        let added = match param {
            OwnedSqlParam::Null => args.add(Option::<i64>::None),
            OwnedSqlParam::Int64(v) => args.add(*v),
            OwnedSqlParam::Float64(v) => args.add(*v),
            OwnedSqlParam::Bool(v) => args.add(*v),
            OwnedSqlParam::Text(s) => args.add(s.clone()),
            OwnedSqlParam::Blob(b) => args.add(b.clone()),
        };
        if added.is_err() {
            return Err(MandrillStatus::ProtocolError);
        }
    }
    Ok(args)
}

/// Decode `TursoRow` results into an owned [`SqlRowSet`] inspecting exact storage classes.
fn decode_rowset(rows: &[TursoRow]) -> Result<SqlRowSet, MandrillStatus> {
    let Some(first_row) = rows.first() else {
        return Ok(SqlRowSet {
            columns: Vec::new(),
            rows: Vec::new(),
        });
    };
    let col_defs = first_row.columns();
    let columns: Vec<String> = col_defs
        .iter()
        .map(|col| col.name().to_owned())
        .collect();
    let col_is_bool: Vec<bool> = col_defs
        .iter()
        .map(|col| {
            let name = col.type_info().name();
            name.eq_ignore_ascii_case("BOOLEAN") || name.eq_ignore_ascii_case("BOOL")
        })
        .collect();

    let mut decoded_rows = Vec::with_capacity(rows.len());
    for row in rows {
        let mut cells = Vec::with_capacity(columns.len());
        for (col_idx, &is_bool_col) in col_is_bool.iter().enumerate() {
            let raw = row
                .try_get_raw(col_idx)
                .map_err(|_| MandrillStatus::ProtocolError)?;
            let cell = if raw.is_null() {
                SqlOwnedCell::Null
            } else if let Ok(v) = <i64 as Decode<'_, Turso>>::decode(raw) {
                if is_bool_col && (v == 0 || v == 1) {
                    SqlOwnedCell::Bool(v != 0)
                } else {
                    SqlOwnedCell::Int64(v)
                }
            } else if let Ok(v) = <f64 as Decode<'_, Turso>>::decode(raw) {
                SqlOwnedCell::Float64(v)
            } else if let Ok(v) = <&str as Decode<'_, Turso>>::decode(raw) {
                SqlOwnedCell::Text(v.to_owned())
            } else if let Ok(v) = <&[u8] as Decode<'_, Turso>>::decode(raw) {
                SqlOwnedCell::Blob(v.to_vec())
            } else {
                return Err(MandrillStatus::ProtocolError);
            };
            cells.push(cell);
        }
        decoded_rows.push(cells);
    }

    Ok(SqlRowSet {
        columns,
        rows: decoded_rows,
    })
}

/// Build a validated `effect_sql::MigrationCatalog` over `SQLX_JOURNAL`.
fn build_migration_catalog(specs: &[OwnedMigrationSpec]) -> Result<MigrationCatalog, MandrillStatus> {
    let mut prev_version: Option<i64> = None;
    let mut steps = Vec::with_capacity(specs.len());
    for spec in specs {
        if let Some(prev) = prev_version
            && spec.version <= prev
        {
            return Err(MandrillStatus::InvalidConfig);
        }
        prev_version = Some(spec.version);

        let rollback = if spec.reversible {
            Rollback::Reversible(Migration::new(
                spec.version,
                Cow::Owned(spec.description.clone()),
                MigrationType::ReversibleDown,
                AssertSqlSafe(spec.down_sql.clone()).into_sql_str(),
                false,
            ))
        } else {
            Rollback::Irreversible
        };
        let up_type = if spec.reversible {
            MigrationType::ReversibleUp
        } else {
            MigrationType::Simple
        };
        let up = Migration::new(
            spec.version,
            Cow::Owned(spec.description.clone()),
            up_type,
            AssertSqlSafe(spec.up_sql.clone()).into_sql_str(),
            false,
        );
        steps.push(MigrationStep::new(up, rollback));
    }
    MigrationCatalog::new(SQLX_JOURNAL, steps).map_err(|err| map_effect_sql_error(&err))
}

/// Acquire a dedicated Turso connection from `pool` and start a transaction in `turso_mode`.
async fn acquire_and_begin_tx(
    pool: &TursoPool,
    turso_mode: TursoTransactionMode,
) -> Result<PoolConnection<Turso>, MandrillStatus> {
    let mut conn = pool.acquire().await.map_err(|e| map_sqlx_error(&e))?;
    if let Err(err) = TursoTransactionManager::begin_owned_with_mode(&mut conn, turso_mode).await {
        let status = map_sqlx_error(&err);
        let _ = conn.close().await;
        return Err(status);
    }
    Ok(conn)
}

/// Execute a real async `ROLLBACK` on `tx`'s dedicated connection, quarantining on error.
async fn rollback_and_release_tx(tx: &ActiveTransaction) -> MandrillStatus {
    let mut conn_guard = tx.conn.lock().await;
    let Some(mut conn) = conn_guard.take() else {
        return MandrillStatus::Closed;
    };
    drop(conn_guard);

    match TursoTransactionManager::rollback_owned(&mut conn).await {
        Ok(()) => {
            drop(conn);
            MandrillStatus::Ok
        }
        Err(err) => {
            let status = map_sqlx_error(&err);
            let _ = conn.close().await;
            status
        }
    }
}

/// Classify a commit error: definite MVCC write/constraint conflict vs uncertain commit outcome.
fn classify_commit_error(err: &sqlx::Error) -> MandrillStatus {
    if let sqlx::Error::Database(db_err) = err
        && matches!(
            db_err.code().as_deref(),
            Some("SQLITE_BUSY" | "SQLITE_BUSY_SNAPSHOT" | "SQLITE_CONSTRAINT")
        )
    {
        return MandrillStatus::Conflict;
    }
    MandrillStatus::CommitOutcomeUnknown
}

/// Map a `sqlx::Error` into a stable [`MandrillStatus`] without wildcard-omitting known variants.
fn map_sqlx_error(err: &sqlx::Error) -> MandrillStatus {
    match err {
        sqlx::Error::RowNotFound => MandrillStatus::NotFound,
        sqlx::Error::PoolTimedOut => MandrillStatus::Timeout,
        sqlx::Error::PoolClosed => MandrillStatus::Closed,
        sqlx::Error::Configuration(_) | sqlx::Error::ConfigFile(_) => MandrillStatus::InvalidConfig,
        sqlx::Error::InvalidArgument(_) => MandrillStatus::InvalidArg,
        sqlx::Error::Io(_) | sqlx::Error::Tls(_) => MandrillStatus::IoError,
        sqlx::Error::Database(db_err) => match db_err.code().as_deref() {
            Some("SQLITE_CONSTRAINT" | "SQLITE_BUSY" | "SQLITE_BUSY_SNAPSHOT") => {
                MandrillStatus::Conflict
            }
            Some("TURSO_QUERY_RETURNED_NO_ROWS") => MandrillStatus::NotFound,
            Some(_) | None => MandrillStatus::ProtocolError,
        },
        sqlx::Error::Protocol(_)
        | sqlx::Error::ColumnDecode { .. }
        | sqlx::Error::Decode(_)
        | sqlx::Error::Encode(_)
        | sqlx::Error::ColumnNotFound(_)
        | sqlx::Error::ColumnIndexOutOfBounds { .. }
        | sqlx::Error::TypeNotFound { .. }
        | sqlx::Error::AnyDriverError(_)
        | sqlx::Error::Migrate(_)
        | sqlx::Error::InvalidSavePointStatement
        | sqlx::Error::BeginFailed => MandrillStatus::ProtocolError,
        sqlx::Error::WorkerCrashed | _ => MandrillStatus::InternalDefect,
    }
}

/// Map an `effect_sql::SqlError` into a stable [`MandrillStatus`], preserving `CommitOutcomeUnknown`.
fn map_effect_sql_error(err: &SqlError) -> MandrillStatus {
    match err {
        SqlError::CommitOutcomeUnknown(_)
        | SqlError::Migration {
            uncertain: true, ..
        } => MandrillStatus::CommitOutcomeUnknown,
        SqlError::Configuration(_) | SqlError::MaintenanceRequired | SqlError::ReplicaNotAuthoritative => {
            MandrillStatus::InvalidConfig
        }
        SqlError::Identifier(_) => MandrillStatus::InvalidArg,
        SqlError::RowAbsent => MandrillStatus::NotFound,
        SqlError::Provider(source) => map_sqlx_error(source),
        SqlError::Cleanup { primary, cleanup } => primary
            .as_deref()
            .map_or_else(|| map_effect_sql_error(cleanup), map_effect_sql_error),
        SqlError::Migration {
            uncertain: false,
            source,
            ..
        } => map_effect_sql_error(source),
        SqlError::Memory(_) | SqlError::PreparedRow(_) | SqlError::RowLimit { .. } => {
            MandrillStatus::MemoryUnderbudget
        }
        SqlError::InactiveSession | SqlError::Consumed => MandrillStatus::Closed,
        SqlError::Binding(_)
        | SqlError::Decode(_)
        | SqlError::PreparedStatement(_)
        | SqlError::NativeInvocation(_) => MandrillStatus::ProtocolError,
    }
}

/// Build a `MandrillEventKind::SqlOpComplete` record.
#[must_use]
const fn sql_complete_event(
    status: MandrillStatus,
    op_id: u64,
    resource_id: u64,
    aux_id: u64,
) -> MandrillEvent {
    MandrillEvent {
        kind: MandrillEventKind::SqlOpComplete as u32,
        status: status.as_i32(),
        op_id,
        resource_id,
        aux_id,
        flags: 0,
        payload_len: 0,
        payload_ptr: core::ptr::null(),
        trace_id_hi: 0,
        trace_id_lo: 0,
    }
}

/// Exhaustively map a `MemoryError` from `EventRing::try_clone_queue` into [`MandrillStatus`].
#[must_use]
const fn map_ring_clone_error(err: MemoryError) -> MandrillStatus {
    match err {
        MemoryError::Closed => MandrillStatus::Closed,
        MemoryError::NoSlot
        | MemoryError::OwnerLimit
        | MemoryError::BudgetExceeded { .. }
        | MemoryError::Exhausted { .. } => MandrillStatus::NoSlot,
        MemoryError::ArithmeticOverflow
        | MemoryError::CollectionReservationFailed
        | MemoryError::Busy
        | MemoryError::InvalidUtf8Boundary
        | MemoryError::InvalidRange
        | MemoryError::MissingRuntimeStorage
        | MemoryError::UnsupportedRunContract
        | MemoryError::ConstructionAlreadyBound
        | MemoryError::ConstructionUnbound
        | MemoryError::ConstructionDuplicateKey(_)
        | MemoryError::ConstructionMissingKey(_)
        | MemoryError::ConstructionTypeMismatch(_)
        | MemoryError::ConstructionAlreadyClaimed(_)
        | MemoryError::ControlPoolAlias
        | MemoryError::ValueTooLarge { .. }
        | MemoryError::CapacityExceeded { .. }
        | MemoryError::InvalidLayout
        | MemoryError::DuplicateRegion(_)
        | MemoryError::UnknownRegion(_)
        | MemoryError::BackingAllocationFailed
        | MemoryError::BackingExceedsBudget { .. }
        | MemoryError::UnsupportedAlignment { .. }
        | MemoryError::Sealed
        | MemoryError::NotSealed
        | MemoryError::PreparedOnly => MandrillStatus::InternalDefect,
    }
}

/// Execute an async SQL workflow as an `Effect` on `rt_owner` and post its completion onto `EventRing`.
fn spawn_sql_event_effect<Fut>(
    env: &Arc<MandrillRuntimeEnv>,
    rt_owner: &RuntimeOwner,
    fut: Fut,
) -> MandrillStatus
where
    Fut: Future<Output = MandrillEvent> + Send + 'static,
{
    let queue = match env.event_ring.try_clone_queue() {
        Ok(q) => q,
        Err(err) => return map_ring_clone_error(err),
    };
    let program: Effect<(), core::convert::Infallible, MandrillRuntimeEnv> = effect_future! {
        once;
        body: move |_cancel| {
            async move {
                let event = fut.await;
                let _ = EventRing::push_async(queue, event).await;
            }
        },
    };
    let env_clone = Arc::clone(env);
    env.spawn_tracked(rt_owner, async move {
        let outcome = effect! { run; program: program, environment: env_clone, }.await;
        let _ = matches!(outcome, Exit::Success(()));
    })
}
