//! Non-blocking async SQL operations driven on `SharedTokioHandle` + `MojoWakeSlot`,
//! zero-copy borrowed `SqlRowSet` & streaming `SqlCursorHandle`, and session/transaction handles.
//!
//! Standalone operations route directly through `sql! { execute; ... }`,
//! `sql! { first_prepared; ... }`, `SqlClient::query_into_rows_atomic_with_frames`, and
//! `SqlClient::batch_into_rows_atomic_with_frames` on regional `RunFrames` using
//! `PreparedSqlStatement` and `PreparedSqlBatch` (zero `Mutex<Option<SqlStatement>>`,
//! zero global-heap FFI `Box` handles).

#[cfg(not(feature = "sync"))]
use crate::abi::SqlErrorMeta;
#[cfg(feature = "sync")]
use crate::abi::SqlSyncStats;
use crate::abi::{SqlBatchStatement, SqlOpOutcome, SqlParam, SqlStatus};
use crate::client::{RegionalBatchVec, SqlBridgeInner, SqlEffectEnv, StagedSqlStatement};
use crate::memory::REGION_SQL_META;
#[cfg(feature = "sync")]
use effect::EffectConstruction;
#[cfg(feature = "sync")]
use effect::memory::MemoryError;
use effect::memory::{RegionAllocator, RegionalOwner};
use effect::{
    Effect, PrimaryOutcomeRef, ResourceValue, effect, effect_fail, effect_from_option, effect_map,
    effect_resource, effect_sync, effect_try_future, effect_using,
};
use effect_sql::kernel::{NativeCursor, NativeSession};
#[cfg(feature = "sync")]
use effect_sql::sqlx::TursoConnection;
use effect_sql::sqlx::{AssertSqlSafe, Column, Row, TursoRow, ValueRef};
use effect_sql::{
    ColumnKey, PreparedSqlBatch, PreparedSqlBatchPool, PreparedSqlRows, PreparedSqlStatement,
    RowDecoder, RowError, SqlError, row, sql,
};
#[cfg(feature = "sync")]
use effect_sql::{NativeFuture, PreparedSqlOperationDemand, SqlClient, SqlSession};
use mojo_effect_bridge::abi::{MojoSlice, MojoWakeFn};
use mojo_effect_bridge::allocator::{regional_as_ref, regional_from_raw};
use mojo_effect_bridge::wake::{MojoWakeSlot, MojoWaker};
use std::alloc::Layout;
use std::ffi::c_void;
use std::future::Future;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};

/// Lock a mutex while preserving inner state if a prior thread panicked while holding it.
fn lock_unpoisoned<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    match mutex.lock() {
        Ok(guard) => guard,
        Err(poisoned) => poisoned.into_inner(),
    }
}

/// Maximum statement count handled directly via static-arity `sql! { prepared_batch; ... }`.
///
/// Kept bounded at 8 so static `sql! { prepared_batch; ... }` expansions stay small under `-O3`;
/// larger batches seamlessly take the regional `StagedBatch::Regional(RegionalBatchVec)` path.
const MAX_PREPARED_BATCH_ARITY: usize = 8;

/// Borrowed zero-copy result set retaining `PreparedSqlRows<TursoRow>` inside `REGION_SQL_ROWS`
/// and row cells inside `REGION_SQL_ROW_LANES`.
///
/// Field drop order releases `rows` back to `REGION_SQL_ROWS` and `REGION_SQL_ROW_LANES`
/// BEFORE `_client` can drop `PreparedMemory`.
pub struct SqlRowSet {
    rows: PreparedSqlRows<TursoRow>,
    _client: Arc<SqlBridgeInner>,
}

impl SqlRowSet {
    /// Wrap a regional `PreparedSqlRows<TursoRow>` alongside the owning client inner handle.
    #[must_use]
    pub const fn new(rows: PreparedSqlRows<TursoRow>, client: Arc<SqlBridgeInner>) -> Self {
        Self {
            rows,
            _client: client,
        }
    }

    /// Number of materialized rows retained in this result set.
    #[must_use]
    pub fn len(&self) -> usize {
        self.rows.len()
    }

    /// Returns `true` when this result set contains zero rows.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.rows.is_empty()
    }

    /// Borrow row at ordinal `idx` without copying.
    #[must_use]
    pub fn row(&self, idx: usize) -> Option<&TursoRow> {
        self.rows.as_slice().get(idx)
    }
}

/// Read borrowed zero-copy column metadata or values directly from a `TursoRow` slab.
#[must_use]
pub fn row_column_count(row: &TursoRow) -> usize {
    row.columns().len()
}

/// Borrow zero-copy UTF-8 column name slice directly from `TursoRow` metadata.
///
/// # Errors
/// Returns `SqlStatus::Decode` if `col_idx` is out of bounds.
pub fn row_column_name(row: &TursoRow, col_idx: usize) -> Result<MojoSlice, SqlStatus> {
    let col = row.columns().get(col_idx).ok_or(SqlStatus::Decode)?;
    Ok(MojoSlice::from_bytes(col.name().as_bytes()))
}

/// Look up column ordinal by UTF-8 name without allocation.
///
/// # Errors
/// Returns `SqlStatus::Decode` if the column name is absent.
pub fn row_column_index(row: &TursoRow, name: &str) -> Result<usize, SqlStatus> {
    row.column_index(name).ok_or(SqlStatus::Decode)
}

/// Check whether cell `col_idx` is SQL `NULL`.
///
/// # Errors
/// Returns `SqlStatus::Decode` if `col_idx` is out of bounds.
pub fn row_is_null(row: &TursoRow, col_idx: usize) -> Result<bool, SqlStatus> {
    let raw = row.try_get_raw(col_idx).map_err(|_| SqlStatus::Decode)?;
    Ok(raw.is_null())
}

/// Read `INTEGER` (`i64`) cell.
///
/// # Errors
/// Returns `SqlStatus::Decode` if out of bounds, NULL, or wrong storage class.
pub fn row_get_i64(row: &TursoRow, col_idx: usize) -> Result<i64, SqlStatus> {
    row.try_get::<i64, _>(col_idx)
        .map_err(|_| SqlStatus::Decode)
}

/// Read `REAL` (`f64`) cell (accepts INTEGER or REAL per SQLite semantics).
///
/// # Errors
/// Returns `SqlStatus::Decode` if out of bounds, NULL, or wrong storage class.
pub fn row_get_f64(row: &TursoRow, col_idx: usize) -> Result<f64, SqlStatus> {
    row.try_get::<f64, _>(col_idx)
        .map_err(|_| SqlStatus::Decode)
}

/// Borrow zero-copy UTF-8 `TEXT` slice directly inside `PreparedTursoRowsPool`'s `RowBytes` slab.
///
/// # Errors
/// Returns `SqlStatus::Decode` if out of bounds, NULL, or wrong storage class.
pub fn row_get_text(row: &TursoRow, col_idx: usize) -> Result<MojoSlice, SqlStatus> {
    let s = row
        .try_get::<&str, _>(col_idx)
        .map_err(|_| SqlStatus::Decode)?;
    Ok(MojoSlice::from_bytes(s.as_bytes()))
}

/// Borrow zero-copy `BLOB` slice directly inside `PreparedTursoRowsPool`'s `RowBytes` slab.
///
/// # Errors
/// Returns `SqlStatus::Decode` if out of bounds, NULL, or wrong storage class.
pub fn row_get_blob(row: &TursoRow, col_idx: usize) -> Result<MojoSlice, SqlStatus> {
    let b = row
        .try_get::<&[u8], _>(col_idx)
        .map_err(|_| SqlStatus::Decode)?;
    Ok(MojoSlice::from_bytes(b))
}

/// Active SQL session, transaction (`depth == 1`), or nested savepoint (`depth >= 2`) handle.
///
/// Field drop order drops `session` BEFORE `client`.
pub struct SqlSessionHandle {
    /// Underlying pooled `NativeSession`, transaction, or savepoint handle.
    pub session: NativeSession,
    /// Nesting depth (`0` = root session, `1` = transaction, `>= 2` = savepoint).
    pub depth: u32,
    /// Shared SQL bridge inner state retaining regional pools until this handle drops.
    pub client: Arc<SqlBridgeInner>,
}

/// Streaming incremental cursor holding at most ONE live `TursoRow` cell at a time.
///
/// Advancing drops the previous `current_row` cell immediately before fetching the next row,
/// enabling arbitrarily large `fold_rows` scans over a tiny fixed `rows_per_lane = 2` pool!
pub struct SqlCursorHandle {
    cursor: tokio::sync::Mutex<Option<NativeCursor>>,
    current_row: Mutex<Option<TursoRow>>,
    owned_session: Option<NativeSession>,
    /// Shared SQL bridge inner state retaining regional pools until this cursor drops.
    pub client: Arc<SqlBridgeInner>,
}

impl SqlCursorHandle {
    /// Borrow the currently loaded row (if any) without copying.
    ///
    /// # Errors
    /// Returns `SqlStatus::RowAbsent` if no row is currently loaded.
    #[allow(clippy::significant_drop_tightening)]
    pub fn with_current_row<R>(
        &self,
        f: impl FnOnce(&TursoRow) -> Result<R, SqlStatus>,
    ) -> Result<R, SqlStatus> {
        let guard = lock_unpoisoned(&self.current_row);
        let row = guard.as_ref().ok_or(SqlStatus::RowAbsent)?;
        f(row)
    }

    /// Clear current row cell immediately (returns cell to `PreparedTursoRowsPool`).
    pub fn clear_current_row(&self) {
        let mut guard = lock_unpoisoned(&self.current_row);
        *guard = None;
    }

    /// Store newly fetched row.
    fn set_current_row(&self, row: Option<TursoRow>) {
        let mut guard = lock_unpoisoned(&self.current_row);
        *guard = row;
    }

    /// Close cursor and any cursor-owned session asynchronously via `Effect` cleanup semantics.
    ///
    /// # Errors
    /// Propagates `SqlError` if closing the cursor or its owned session fails.
    #[allow(clippy::result_large_err, clippy::significant_drop_tightening)]
    pub async fn close_async(&self) -> Result<(), SqlError> {
        self.clear_current_row();
        let cursor_opt = {
            let mut guard = self.cursor.lock().await;
            guard.take()
        };
        let program = close_cursor_and_session_effect(cursor_opt, self.owned_session.clone());
        self.client.run_sql_effect(program).await
    }
}

/// Non-blocking async SQL operation state stored in `REGION_SQL_META` via `RegionalOwner`.
struct AsyncOpState {
    done: AtomicBool,
    cancelled: AtomicBool,
    outcome: Mutex<Option<SqlOpOutcome>>,
    wake: MojoWakeSlot,
}

/// Exact allocation layout for `RegionalOwner<AsyncOpState, RegionAllocator<'static>>`
/// used by `demand.rs`.
#[must_use]
pub const fn async_op_state_owner_layout() -> Layout {
    RegionalOwner::<AsyncOpState, RegionAllocator<'static>>::layout()
}

/// Ensures `state` (`RegionalOwner` in `REGION_SQL_META`) ALWAYS drops BEFORE `_client`
/// (`PreparedMemory`), even if the spawned Tokio task is aborted.
struct TaskOpGuard {
    state: RegionalOwner<AsyncOpState, RegionAllocator<'static>>,
    _client: Arc<SqlBridgeInner>,
}

/// Opaque async SQL operation handle polled by Mojo's `PendingOperation`.
///
/// Field drop order: `handle` -> `state` -> `_client`, guaranteeing `state` returns to
/// `REGION_SQL_META` strictly before `_client` can drop `PreparedMemory`.
pub struct SqlAsyncOp {
    handle: Option<tokio::task::JoinHandle<()>>,
    state: RegionalOwner<AsyncOpState, RegionAllocator<'static>>,
    /// Kept alive only so `destroy()` / `cancel()` never leaves a dangling regional handle.
    handle_dropper: Option<unsafe fn(*mut c_void)>,
    taken: AtomicBool,
    _client: Arc<SqlBridgeInner>,
}

impl SqlAsyncOp {
    /// Spawn a typed `Effect<SqlOpOutcome, SqlError, SqlEffectEnv>` on `client.tokio.runtime`,
    /// running it through `client.run_sql_effect` (regional `RunFrames` + cooperative cancellation)
    /// at a single interpreter boundary and notifying `MojoWakeSlot` upon settlement.
    ///
    /// # Errors
    /// Returns `SqlStatus` if `REGION_SQL_META` cannot admit `AsyncOpState`.
    pub fn spawn_effect(
        client: &Arc<SqlBridgeInner>,
        mojo_wake_ctx: *mut c_void,
        mojo_wake_fn: MojoWakeFn,
        handle_dropper: Option<unsafe fn(*mut c_void)>,
        program: Effect<SqlOpOutcome, SqlError, SqlEffectEnv>,
    ) -> Result<Self, SqlStatus> {
        let task_client = Arc::clone(client);
        Self::spawn(
            client,
            mojo_wake_ctx,
            mojo_wake_fn,
            handle_dropper,
            async move {
                match task_client.run_sql_effect(program).await {
                    Ok(outcome) => outcome,
                    Err(err) => sql_err_outcome(&err),
                }
            },
        )
    }

    /// Spawn a future on `client.tokio.runtime` with regional `AsyncOpState` in `REGION_SQL_META`
    /// and notify `MojoWakeSlot` upon completion.
    ///
    /// # Errors
    /// Returns `SqlStatus` if `REGION_SQL_META` cannot admit `AsyncOpState`.
    pub fn spawn<F>(
        client: &Arc<SqlBridgeInner>,
        mojo_wake_ctx: *mut c_void,
        mojo_wake_fn: MojoWakeFn,
        handle_dropper: Option<unsafe fn(*mut c_void)>,
        fut: F,
    ) -> Result<Self, SqlStatus>
    where
        F: Future<Output = SqlOpOutcome> + Send + 'static,
    {
        let state = client.alloc_regional_owner(
            AsyncOpState {
                done: AtomicBool::new(false),
                cancelled: AtomicBool::new(false),
                outcome: Mutex::new(None),
                wake: MojoWakeSlot::new(),
            },
            REGION_SQL_META,
        )?;
        state.wake.set(MojoWaker::new(mojo_wake_ctx, mojo_wake_fn));
        let task_guard = TaskOpGuard {
            state: state.try_clone().map_err(SqlStatus::from_memory)?,
            _client: Arc::clone(client),
        };
        let handle = client.tokio.runtime.spawn(async move {
            let result = fut.await;
            if task_guard.state.cancelled.load(Ordering::Acquire) {
                if !result.handle.is_null()
                    && let Some(dropper) = handle_dropper
                {
                    // SAFETY: `result.handle` was created by the paired regional allocator for `dropper`.
                    unsafe { dropper(result.handle) };
                }
                return;
            }
            {
                let mut guard = lock_unpoisoned(&task_guard.state.outcome);
                *guard = Some(result);
            }
            task_guard.state.done.store(true, Ordering::Release);
            task_guard.state.wake.notify();
        });
        Ok(Self {
            handle: Some(handle),
            state,
            handle_dropper,
            taken: AtomicBool::new(false),
            _client: Arc::clone(client),
        })
    }

    /// Poll the operation once; returns `None` while pending, or `Some(outcome)` exactly once.
    #[must_use]
    pub fn poll(&self) -> Option<SqlOpOutcome> {
        if self.state.cancelled.load(Ordering::Acquire) {
            return Some(SqlOpOutcome::from_status(SqlStatus::Cancelled));
        }
        if !self.state.done.load(Ordering::Acquire) {
            return None;
        }
        if self.taken.swap(true, Ordering::AcqRel) {
            return Some(SqlOpOutcome::from_status(SqlStatus::Consumed));
        }
        let mut guard = lock_unpoisoned(&self.state.outcome);
        guard.take()
    }

    /// Cancel the in-flight operation and disarm its Mojo wake callback.
    pub fn cancel(&mut self) {
        self.state.cancelled.store(true, Ordering::Release);
        self.state.wake.clear();
        if let Some(handle) = self.handle.take() {
            handle.abort();
        }
        self.reclaim_unconsumed_handle();
    }

    /// Reclaim any settled but unconsumed regional handle on cancel or drop.
    fn reclaim_unconsumed_handle(&self) {
        if self.taken.swap(true, Ordering::AcqRel) {
            return;
        }
        let mut guard = lock_unpoisoned(&self.state.outcome);
        if let Some(outcome) = guard.take()
            && !outcome.handle.is_null()
            && let Some(dropper) = self.handle_dropper
        {
            // SAFETY: `outcome.handle` was created by the paired regional allocator for `dropper`.
            unsafe { dropper(outcome.handle) };
        }
    }
}

impl Drop for SqlAsyncOp {
    fn drop(&mut self) {
        self.state.cancelled.store(true, Ordering::Release);
        self.state.wake.clear();
        if let Some(handle) = self.handle.take() {
            handle.abort();
        }
        self.reclaim_unconsumed_handle();
    }
}

/// Dropper helper for regional `*mut SqlRowSet`.
///
/// # Safety
/// `ptr` must be null or a unique live pointer produced by `regional_into_raw::<SqlRowSet>`.
pub unsafe fn drop_row_set(ptr: *mut c_void) {
    if !ptr.is_null() {
        // SAFETY: `ptr` was allocated via `regional_into_raw::<SqlRowSet>`.
        drop(unsafe { regional_from_raw::<SqlRowSet>(ptr) });
    }
}

/// Dropper helper for regional `*mut SqlSessionHandle`.
///
/// # Safety
/// `ptr` must be null or a unique live pointer produced by `regional_into_raw::<SqlSessionHandle>`.
pub unsafe fn drop_session_handle(ptr: *mut c_void) {
    if !ptr.is_null() {
        // SAFETY: `ptr` was allocated via `regional_into_raw::<SqlSessionHandle>`.
        drop(unsafe { regional_from_raw::<SqlSessionHandle>(ptr) });
    }
}

/// Dropper helper for regional `*mut SqlCursorHandle`.
///
/// # Safety
/// `ptr` must be null or a unique live pointer produced by `regional_into_raw::<SqlCursorHandle>`.
pub unsafe fn drop_cursor_handle(ptr: *mut c_void) {
    if !ptr.is_null() {
        // SAFETY: `ptr` was allocated via `regional_into_raw::<SqlCursorHandle>`.
        drop(unsafe { regional_from_raw::<SqlCursorHandle>(ptr) });
    }
}

/// Retain a `REGION_SQL_STATEMENTS` slot across an `Effect` execution via `effect_using!`,
/// automatically releasing the slot on success, error, defect, or interruption.
fn with_statement_slot<A: Send + 'static>(
    slot: PreparedSqlStatement,
    program: Effect<A, SqlError, SqlEffectEnv>,
) -> Effect<A, SqlError, SqlEffectEnv> {
    effect_using! {
        acquire: effect_sync! {
            once;
            body: move || slot,
        },
        body: move |_slot| program.clone(),
    }
}

/// Build an `Effect` executing a staged statement via `sql! { execute; ... }` (standalone)
/// or `NativeSession::execute` (inside an active session/transaction/savepoint).
pub fn execute_effect(
    client: &SqlBridgeInner,
    session_opt: Option<NativeSession>,
    staged: StagedSqlStatement,
) -> Effect<u64, SqlError, SqlEffectEnv> {
    if let Some(session) = session_opt {
        return effect_try_future! {
            once;
            body: move |_cancel| async move {
                let (stmt, _slot) = staged.into_materialized()?;
                let res = session.execute(stmt).await?;
                Ok(res.rows_affected())
            },
        };
    }
    match staged {
        StagedSqlStatement::Prepared(prepared) => sql! {
            execute;
            client: client.client,
            statement: prepared,
        },
        StagedSqlStatement::Dynamic { statement, slot } => with_statement_slot(
            slot,
            sql! {
                execute;
                client: client.client,
                statement: statement,
            },
        ),
    }
}

/// Execute a staged statement via `sql! { execute; ... }` (standalone) or `NativeSession::execute`.
///
/// # Errors
/// Propagates `SqlError` from materialization, session checkout, execution, or cleanup.
#[allow(clippy::result_large_err)]
pub async fn run_execute(
    client: Arc<SqlBridgeInner>,
    session_opt: Option<NativeSession>,
    staged: StagedSqlStatement,
) -> Result<u64, SqlError> {
    let program = execute_effect(&client, session_opt, staged);
    client.run_sql_effect(program).await
}

/// Build an `Effect` reading a single `i64` scalar from column 0 of the first row.
///
/// Uses `sql! { first_prepared; ... }` + `row! { project: ... }` + `effect! { bind; ... }`
/// + `effect_from_option!` for standalone calls, or `NativeSession::first` inside a session.
#[allow(clippy::result_large_err)]
pub fn scalar_i64_effect(
    client: &SqlBridgeInner,
    session_opt: Option<NativeSession>,
    staged: StagedSqlStatement,
) -> Effect<i64, SqlError, SqlEffectEnv> {
    if let Some(session) = session_opt {
        return effect_try_future! {
            once;
            body: move |_cancel| async move {
                let (stmt, _slot) = staged.into_materialized()?;
                let row = session.first(stmt).await?.ok_or(SqlError::RowAbsent)?;
                row.try_get::<i64, _>(0).map_err(|source| {
                    SqlError::Decode(RowError::Native {
                        column: ColumnKey::Ordinal(0),
                        source,
                    })
                })
            },
        };
    }
    let decoder: RowDecoder<i64, SqlEffectEnv> = row! {
        project: |row: &TursoRow| {
            row.try_get::<i64, _>(0).map_err(|source| RowError::Native {
                column: ColumnKey::Ordinal(0),
                source,
            })
        },
    };
    let first_opt = match staged {
        StagedSqlStatement::Prepared(prepared) => sql! {
            first_prepared;
            client: client.client,
            statement: prepared,
            decoder: decoder,
        },
        StagedSqlStatement::Dynamic { statement, slot } => with_statement_slot(
            slot,
            sql! {
                first_prepared;
                client: client.client,
                statement: statement,
                decoder: decoder,
            },
        ),
    };
    effect! {
        bind;
        program: first_opt,
        body: |opt: Option<i64>| effect_from_option! {
            once;
            value: opt,
            missing: || SqlError::RowAbsent,
        },
    }
}

/// Execute a query and return a single `i64` scalar from column 0 of the first row.
///
/// Uses `sql! { first_prepared; ... }` for standalone calls (backed by `PreparedSqlRowLanes`
/// and `PreparedCleanupConfig`) or `NativeSession::first` when running inside a session.
///
/// # Errors
/// Returns `SqlError::RowAbsent` if no rows match, `SqlError::Decode` on type mismatch, or provider errors.
#[allow(clippy::result_large_err)]
pub async fn run_scalar_i64(
    client: Arc<SqlBridgeInner>,
    session_opt: Option<NativeSession>,
    staged: StagedSqlStatement,
) -> Result<i64, SqlError> {
    let program = scalar_i64_effect(&client, session_opt, staged);
    client.run_sql_effect(program).await
}

/// Fetch rows on a live `NativeSession` into `PreparedSqlRows<TursoRow>` with explicit EOF probing.
#[allow(clippy::result_large_err)]
async fn query_rows_on_session(
    client: &SqlBridgeInner,
    session: &NativeSession,
    staged: StagedSqlStatement,
) -> Result<PreparedSqlRows<TursoRow>, SqlError> {
    let mut builder = client.rows_pool.reserve().map_err(SqlError::Memory)?;
    let (stmt, _slot) = staged.into_materialized()?;
    let mut cursor = session.incremental_cursor(stmt).await?;
    while let Some(row) = cursor.next_row().await? {
        if builder.try_push(row).is_err() {
            return Err(SqlError::RowLimit {
                limit: builder.capacity(),
            });
        }
        if builder.remaining() == 0 {
            if cursor.next_row().await?.is_some() {
                return Err(SqlError::RowLimit {
                    limit: builder.capacity(),
                });
            }
            break;
        }
    }
    drop(cursor);
    Ok(builder.finish())
}

/// Build an `Effect` executing a query into `SqlRowSet`.
///
/// Uses `SqlClient::query_into_rows_atomic_with_frames` for standalone authoritative clients,
/// `effect_resource!` acquiring/releasing a `NativeSession` for standalone read-only/replica
/// queries, or `NativeSession::incremental_cursor` for in-session queries.
#[allow(clippy::result_large_err)]
pub fn query_rows_effect(
    client: Arc<SqlBridgeInner>,
    session_opt: Option<NativeSession>,
    staged: StagedSqlStatement,
) -> Effect<SqlRowSet, SqlError, SqlEffectEnv> {
    if let Some(session) = session_opt {
        return effect_try_future! {
            once;
            body: move |_cancel| async move {
                let rows = query_rows_on_session(&client, &session, staged).await?;
                Ok(SqlRowSet::new(rows, client))
            },
        };
    }
    if !client.is_sync_replica && !client.is_read_only {
        let decoder: RowDecoder<TursoRow, SqlEffectEnv> = row! {
            project: |row: &TursoRow| Ok::<TursoRow, RowError>(row.clone()),
        };
        let rows_program = match staged {
            StagedSqlStatement::Prepared(prepared) => {
                let (program, _demand) = client.client.query_into_rows_atomic_with_frames(
                    prepared,
                    decoder,
                    Arc::clone(&client.rows_pool),
                );
                program
            }
            StagedSqlStatement::Dynamic { statement, slot } => {
                let (program, _demand) = client.client.query_into_rows_atomic_with_frames(
                    statement,
                    decoder,
                    Arc::clone(&client.rows_pool),
                );
                with_statement_slot(slot, program)
            }
        };
        let row_client = Arc::clone(&client);
        return effect_map! {
            program: rows_program,
            map: move |rows| SqlRowSet::new(rows, Arc::clone(&row_client)),
        };
    }
    let storage = match client.construction() {
        Ok(storage) => storage,
        Err(err) => {
            return effect_fail! {
                error: SqlError::Memory(err),
            };
        }
    };
    let staged_cell = match storage.capture(Mutex::new(Some(staged))) {
        Ok(cell) => cell,
        Err(err) => return Effect::construction_refused(&storage, err),
    };
    let acquire_client = Arc::clone(&client);
    effect_resource! {
        acquire: effect_try_future! {
            body: move |_cancel| {
                let kernel = Arc::clone(&acquire_client).client.kernel().clone();
                async move { kernel.session().await }
            },
        },
        body: move |session_handle: ResourceValue<NativeSession>| {
            let body_client = Arc::clone(&client);
            let body_staged = match staged_cell.try_clone() {
                Ok(cell) => cell,
                Err(err) => return Effect::construction_refused(&storage, err),
            };
            effect_try_future! {
                once;
                body: move |_cancel| async move {
                    let session = session_handle
                        .with(Clone::clone)
                        .map_err(|_| SqlError::InactiveSession)?;
                    let staged = lock_unpoisoned(body_staged.value())
                        .take()
                        .ok_or(SqlError::Consumed)?;
                    let rows = query_rows_on_session(&body_client, &session, staged).await?;
                    Ok(SqlRowSet::new(rows, body_client))
                },
            }
        },
        release: move |session: NativeSession, _primary: PrimaryOutcomeRef<'_, SqlError>| {
            effect_resource! {
                release_try_future;
                body: move |_cancel| async move { session.close().await },
            }
        },
    }
}

/// Execute a query into `PreparedSqlRows<TursoRow>`.
///
/// Uses `SqlClient::query_into_rows_atomic_with_frames` for standalone authoritative clients,
/// or `NativeSession::incremental_cursor` for in-session and read-only/replica queries.
///
/// # Errors
/// Returns `SqlError::RowLimit` if rows exceed `rows_per_output`, `SqlError::Memory` on slot refusal, or provider errors.
#[allow(clippy::result_large_err)]
pub async fn run_query_rows(
    client: Arc<SqlBridgeInner>,
    session_opt: Option<NativeSession>,
    staged: StagedSqlStatement,
) -> Result<SqlRowSet, SqlError> {
    let program = query_rows_effect(Arc::clone(&client), session_opt, staged);
    client.run_sql_effect(program).await
}

/// Staged SQL batch stored strictly in `REGION_SQL_BATCHES` + `REGION_SQL_STATEMENTS`.
pub enum StagedBatch {
    /// Standalone atomic batch using `sql! { prepared_batch; ... }` -> `PreparedSqlBatch` ->
    /// `SqlClient::batch_into_rows_atomic_with_frames`.
    Prepared(PreparedSqlBatch),
    /// Regional batch vector in `REGION_SQL_BATCHES` for in-session batches or dynamic `>= 3`-param / `> 8`-stmt batches.
    Regional(RegionalBatchVec),
}

/// Generate one `#[inline(never)]` static-arity `sql! { prepared_batch; ... }` helper per arity `0..=8`
/// so LLVM optimizes tiny independent CFGs under `-O3` rather than one merged mega-CFG.
macro_rules! define_prepared_batch_arity_fn {
    ($fn_name:ident $(, $idx:literal)*) => {
        #[inline(never)]
        fn $fn_name(
            pool: &PreparedSqlBatchPool,
            items: &mut [Option<PreparedSqlStatement>; MAX_PREPARED_BATCH_ARITY],
        ) -> Result<PreparedSqlBatch, SqlStatus> {
            let _ = items;
            sql! {
                prepared_batch;
                pool: pool,
                $(statement(
                    items
                        .get_mut($idx)
                        .and_then(Option::take)
                        .ok_or(effect_sql::PreparedSqlStatementError::InvalidSql)?
                );)*
            }
            .map_err(SqlStatus::from_prepared_stmt_err)
        }
    };
}

define_prepared_batch_arity_fn!(build_prepared_batch_0);
define_prepared_batch_arity_fn!(build_prepared_batch_1, 0);
define_prepared_batch_arity_fn!(build_prepared_batch_2, 0, 1);
define_prepared_batch_arity_fn!(build_prepared_batch_3, 0, 1, 2);
define_prepared_batch_arity_fn!(build_prepared_batch_4, 0, 1, 2, 3);
define_prepared_batch_arity_fn!(build_prepared_batch_5, 0, 1, 2, 3, 4);
define_prepared_batch_arity_fn!(build_prepared_batch_6, 0, 1, 2, 3, 4, 5);
define_prepared_batch_arity_fn!(build_prepared_batch_7, 0, 1, 2, 3, 4, 5, 6);
define_prepared_batch_arity_fn!(build_prepared_batch_8, 0, 1, 2, 3, 4, 5, 6, 7);

/// Dispatch static-arity `0..=8` `PreparedSqlBatch` assembly without merging LLVM CFGs.
#[inline(never)]
fn build_prepared_batch(
    pool: &PreparedSqlBatchPool,
    len: usize,
    items: &mut [Option<PreparedSqlStatement>; MAX_PREPARED_BATCH_ARITY],
) -> Result<PreparedSqlBatch, SqlStatus> {
    match len {
        0 => build_prepared_batch_0(pool, items),
        1 => build_prepared_batch_1(pool, items),
        2 => build_prepared_batch_2(pool, items),
        3 => build_prepared_batch_3(pool, items),
        4 => build_prepared_batch_4(pool, items),
        5 => build_prepared_batch_5(pool, items),
        6 => build_prepared_batch_6(pool, items),
        7 => build_prepared_batch_7(pool, items),
        8 => build_prepared_batch_8(pool, items),
        _ => Err(SqlStatus::RowLimit),
    }
}

/// Stage a slice of C-ABI `SqlBatchStatement`s into `REGION_SQL_BATCHES` and `REGION_SQL_STATEMENTS`.
///
/// Builds a `PreparedSqlBatch` directly via `sql! { prepared_batch; ... }` for standalone `0..=8`
/// prepared statements, or a `RegionalBatchVec` for in-session, `> 8`-statement, or dynamic `>= 3`-parameter batches.
///
/// # Errors
/// Returns `SqlStatus` on memory refusal in `REGION_SQL_BATCHES` or `REGION_SQL_STATEMENTS`,
/// invalid SQL, row limit overflow, or parameter mismatch.
pub fn stage_batch_statements(
    client: &SqlBridgeInner,
    has_session: bool,
    entries: &[SqlBatchStatement],
) -> Result<StagedBatch, SqlStatus> {
    let max_per_batch = usize::try_from(client.capacities.statements_per_batch)
        .map_err(|_| SqlStatus::MemoryTooLarge)?;
    if entries.len() > max_per_batch {
        return Err(SqlStatus::RowLimit);
    }

    if !has_session && entries.len() <= MAX_PREPARED_BATCH_ARITY {
        let mut prepared_arr: [Option<PreparedSqlStatement>; MAX_PREPARED_BATCH_ARITY] =
            core::array::from_fn(|_| None);
        let mut prepared_len = 0usize;
        let mut fallback: Option<RegionalBatchVec> = None;

        for entry in entries {
            let staged = stage_single_batch_entry(client, entry)?;
            if let Some(ref mut vec) = fallback {
                if vec.try_push(staged).is_err() {
                    return Err(SqlStatus::RowLimit);
                }
                continue;
            }
            match staged {
                StagedSqlStatement::Prepared(prep) => {
                    if let Some(slot) = prepared_arr.get_mut(prepared_len) {
                        *slot = Some(prep);
                        prepared_len += 1;
                    } else {
                        return Err(SqlStatus::RowLimit);
                    }
                }
                dynamic @ StagedSqlStatement::Dynamic { .. } => {
                    let mut vec = RegionalBatchVec::new(
                        client
                            .fallback_batches
                            .checkout()
                            .map_err(SqlStatus::from_memory)?,
                        max_per_batch,
                    );
                    for prev in prepared_arr.iter_mut().take(prepared_len) {
                        if let Some(p) = prev.take()
                            && vec.try_push(StagedSqlStatement::Prepared(p)).is_err()
                        {
                            return Err(SqlStatus::RowLimit);
                        }
                    }
                    if vec.try_push(dynamic).is_err() {
                        return Err(SqlStatus::RowLimit);
                    }
                    fallback = Some(vec);
                }
            }
        }

        if let Some(vec) = fallback {
            return Ok(StagedBatch::Regional(vec));
        }
        return build_prepared_batch(&client.batches, prepared_len, &mut prepared_arr)
            .map(StagedBatch::Prepared);
    }

    let mut vec = RegionalBatchVec::new(
        client
            .fallback_batches
            .checkout()
            .map_err(SqlStatus::from_memory)?,
        max_per_batch,
    );
    for entry in entries {
        let staged = stage_single_batch_entry(client, entry)?;
        if vec.try_push(staged).is_err() {
            return Err(SqlStatus::RowLimit);
        }
    }
    Ok(StagedBatch::Regional(vec))
}

/// Decode and stage one `SqlBatchStatement` entry into `REGION_SQL_STATEMENTS`.
fn stage_single_batch_entry(
    client: &SqlBridgeInner,
    entry: &SqlBatchStatement,
) -> Result<StagedSqlStatement, SqlStatus> {
    // SAFETY: caller guarantees `entry.sql` is valid during FFI call.
    let sql_bytes = unsafe { entry.sql.as_bytes() }.ok_or(SqlStatus::Invalid)?;
    let sql_str = core::str::from_utf8(sql_bytes).map_err(|_| SqlStatus::Invalid)?;
    let params: &[SqlParam] = if entry.param_count == 0 {
        &[]
    } else if entry.params.is_null() {
        return Err(SqlStatus::Invalid);
    } else {
        // SAFETY: caller guarantees `entry.params` holds `entry.param_count` valid items.
        unsafe { core::slice::from_raw_parts(entry.params, entry.param_count) }
    };
    client.prepare_statement(sql_str, params)
}

/// Build an `Effect` executing a staged SQL batch.
///
/// Runs atomically via `SqlClient::batch_into_rows_atomic_with_frames` (standalone prepared batch),
/// `effect_try_future!` wrapping `sql! { kernel_transaction; ... }` (standalone regional batch),
/// or sequentially inside an active session/transaction/savepoint.
#[allow(clippy::result_large_err)]
pub fn batch_effect(
    client: Arc<SqlBridgeInner>,
    session_opt: Option<NativeSession>,
    staged: StagedBatch,
) -> Effect<u64, SqlError, SqlEffectEnv> {
    match (session_opt, staged) {
        (None, StagedBatch::Prepared(batch)) => {
            let decoder: RowDecoder<(), SqlEffectEnv> = row! {
                project: |_row: &TursoRow| Ok::<(), RowError>(()),
            };
            let (program, _demand) = client.client.batch_into_rows_atomic_with_frames(
                batch,
                decoder,
                Arc::clone(&client.batch_results),
            );
            effect_map! {
                program: program,
                map: |items| {
                    let mut total_affected = 0u64;
                    for item in items.as_slice() {
                        if let Some(res) = item.value.as_ref().left() {
                            total_affected = total_affected.saturating_add(res.rows_affected());
                        }
                    }
                    total_affected
                },
            }
        }
        (None, StagedBatch::Regional(mut batch)) => effect_try_future! {
            once;
            body: move |_cancel| async move {
                sql! {
                    kernel_transaction;
                    kernel: client.client.kernel(),
                    body: move |conn| {
                        Box::pin(async move {
                            let mut total_affected = 0u64;
                            while let Some(item) = batch.pop_front() {
                                let (stmt, _slot) = item.into_materialized()?;
                                let (sql_text, args) = stmt.into_parts();
                                let res = effect_sql::sqlx::query_with(AssertSqlSafe(sql_text), args)
                                    .execute(&mut *conn)
                                    .await
                                    .map_err(SqlError::Provider)?;
                                total_affected = total_affected.saturating_add(res.rows_affected());
                            }
                            Ok(total_affected)
                        })
                    },
                }
                .await
            },
        },
        (Some(session), StagedBatch::Regional(mut batch)) => effect_try_future! {
            once;
            body: move |_cancel| async move {
                let mut total_affected = 0u64;
                while let Some(item) = batch.pop_front() {
                    let (stmt, _slot) = item.into_materialized()?;
                    let res = session.execute(stmt).await?;
                    total_affected = total_affected.saturating_add(res.rows_affected());
                }
                Ok(total_affected)
            },
        },
        (Some(_), StagedBatch::Prepared(_)) => effect_fail! {
            error: SqlError::Configuration("mismatched batch staging mode".into()),
        },
    }
}

/// Execute a staged batch of SQL statements.
///
/// Runs atomically via `SqlClient::batch_into_rows_atomic_with_frames` (standalone prepared batch),
/// `sql! { kernel_transaction; ... }` (standalone dynamic batch), or sequentially inside an
/// active session/transaction/savepoint.
///
/// # Errors
/// Propagates `SqlError` from statement execution, transaction settlement, or cleanup.
#[allow(clippy::result_large_err)]
pub async fn run_batch(
    client: Arc<SqlBridgeInner>,
    session_opt: Option<NativeSession>,
    staged: StagedBatch,
) -> Result<u64, SqlError> {
    let program = batch_effect(Arc::clone(&client), session_opt, staged);
    client.run_sql_effect(program).await
}

/// Compose closing an optional `NativeCursor` and always closing any cursor-owned `NativeSession`
/// via `effect_resource! { ensuring_release; ... }`.
fn close_cursor_and_session_effect(
    cursor_opt: Option<NativeCursor>,
    owned_session: Option<NativeSession>,
) -> Effect<(), SqlError, SqlEffectEnv> {
    let close_cursor: Effect<(), SqlError, SqlEffectEnv> = effect_try_future! {
        once;
        body: move |_cancel| async move {
            if let Some(cursor) = cursor_opt {
                cursor.close().await?;
            }
            Ok(())
        },
    };
    match owned_session {
        Some(session) => effect_resource! {
            ensuring_release;
            program: close_cursor,
            release: move |_primary: PrimaryOutcomeRef<'_, SqlError>| {
                let session = session.clone();
                effect_resource! {
                    release_try_future;
                    body: move |_cancel| async move { session.close().await },
                }
            },
        },
        None => close_cursor,
    }
}

/// Build an `Effect` opening an incremental streaming cursor holding 1 row cell at a time.
///
/// Standalone cursors use primary-aware `effect_resource!` so any failure, defect, or
/// interruption while opening the cursor closes the acquired `NativeSession` cleanly.
pub fn cursor_open_effect(
    client: Arc<SqlBridgeInner>,
    session_opt: Option<NativeSession>,
    staged: StagedSqlStatement,
) -> Effect<SqlCursorHandle, SqlError, SqlEffectEnv> {
    if let Some(session) = session_opt {
        return effect_try_future! {
            once;
            body: move |_cancel| async move {
                let (stmt, _slot) = staged.into_materialized()?;
                let cursor = session.incremental_cursor(stmt).await?;
                Ok(SqlCursorHandle {
                    cursor: tokio::sync::Mutex::new(Some(cursor)),
                    current_row: Mutex::new(None),
                    owned_session: None,
                    client,
                })
            },
        };
    }
    let storage = match client.construction() {
        Ok(storage) => storage,
        Err(err) => {
            return effect_fail! {
                error: SqlError::Memory(err),
            };
        }
    };
    let staged_cell = match storage.capture(Mutex::new(Some(staged))) {
        Ok(cell) => cell,
        Err(err) => return Effect::construction_refused(&storage, err),
    };
    let acquire_client = Arc::clone(&client);
    effect_resource! {
        acquire: effect_try_future! {
            body: move |_cancel| {
                let kernel = Arc::clone(&acquire_client).client.kernel().clone();
                async move { kernel.session().await }
            },
        },
        body: move |session_handle: ResourceValue<NativeSession>| {
            let body_client = Arc::clone(&client);
            let body_staged = match staged_cell.try_clone() {
                Ok(cell) => cell,
                Err(err) => return Effect::construction_refused(&storage, err),
            };
            effect_try_future! {
                once;
                body: move |_cancel| async move {
                    let staged = lock_unpoisoned(body_staged.value())
                        .take()
                        .ok_or(SqlError::Consumed)?;
                    let (stmt, _slot) = staged.into_materialized()?;
                    let session = session_handle
                        .with(Clone::clone)
                        .map_err(|_| SqlError::InactiveSession)?;
                    let cursor = session.incremental_cursor(stmt).await?;
                    Ok(SqlCursorHandle {
                        cursor: tokio::sync::Mutex::new(Some(cursor)),
                        current_row: Mutex::new(None),
                        owned_session: Some(session),
                        client: body_client,
                    })
                },
            }
        },
        release: move |session: NativeSession, primary: PrimaryOutcomeRef<'_, SqlError>| match primary {
            PrimaryOutcomeRef::Succeeded => effect_resource! {
                release_sync;
                body: move || drop(session),
            },
            PrimaryOutcomeRef::Failed(_)
            | PrimaryOutcomeRef::Defected(_)
            | PrimaryOutcomeRef::WasInterrupted => effect_resource! {
                release_try_future;
                body: move |_cancel| async move { session.close().await },
            },
        },
    }
}

/// Open an incremental streaming cursor holding 1 row cell at a time via `PreparedSqlRowLanes`.
///
/// # Errors
/// Propagates `SqlError` from session acquisition or cursor open.
#[allow(clippy::result_large_err)]
pub async fn run_cursor_open(
    client: Arc<SqlBridgeInner>,
    session_opt: Option<NativeSession>,
    staged: StagedSqlStatement,
) -> Result<SqlCursorHandle, SqlError> {
    let program = cursor_open_effect(Arc::clone(&client), session_opt, staged);
    client.run_sql_effect(program).await
}

/// Build an `Effect` advancing a caller-pinned regional `SqlCursorHandle` to its next row.
///
/// # Safety
/// `cursor_addr` must remain a live regional `*const SqlCursorHandle` until this Effect settles.
pub unsafe fn cursor_next_from_raw_effect(
    cursor_addr: usize,
) -> Effect<bool, SqlError, SqlEffectEnv> {
    effect_try_future! {
        once;
        body: move |_cancel| async move {
            // SAFETY: caller guarantees `cursor` outlives this in-flight operation.
            let Some(cursor_ref) = (unsafe {
                regional_as_ref::<SqlCursorHandle>((cursor_addr as *const c_void).cast())
            }) else {
                return Err(SqlError::InactiveSession);
            };
            run_cursor_next(cursor_ref).await
        },
    }
}

/// Build an `Effect` closing a caller-pinned regional `SqlCursorHandle` and its owned session.
///
/// # Safety
/// `cursor_addr` must remain a live regional `*const SqlCursorHandle` until this Effect settles.
pub unsafe fn cursor_close_from_raw_effect(
    cursor_addr: usize,
) -> Effect<(), SqlError, SqlEffectEnv> {
    let take_parts: Effect<(Option<NativeCursor>, Option<NativeSession>), SqlError, SqlEffectEnv> = effect_try_future! {
        once;
        body: move |_cancel| async move {
            // SAFETY: caller guarantees `cursor` outlives this close operation.
            let Some(cursor_ref) = (unsafe {
                regional_as_ref::<SqlCursorHandle>((cursor_addr as *const c_void).cast())
            }) else {
                return Err(SqlError::InactiveSession);
            };
            cursor_ref.clear_current_row();
            let cursor_opt = {
                let mut guard = cursor_ref.cursor.lock().await;
                guard.take()
            };
            Ok((cursor_opt, cursor_ref.owned_session.clone()))
        },
    };
    effect! {
        bind;
        program: take_parts,
        body: |(cursor_opt, owned_session)| {
            close_cursor_and_session_effect(cursor_opt, owned_session)
        },
    }
}

/// Pull the next row into `cursor.current_row`, dropping the previous cell first.
///
/// # Errors
/// Returns `SqlError::InactiveSession` if closed, or cursor/row backing errors.
#[allow(clippy::result_large_err)]
pub async fn run_cursor_next(cursor_handle: &SqlCursorHandle) -> Result<bool, SqlError> {
    cursor_handle.clear_current_row();
    let mut guard = cursor_handle.cursor.lock().await;
    let cursor = guard.as_mut().ok_or(SqlError::InactiveSession)?;
    let next = cursor.next_row().await?;
    drop(guard);
    Ok(next.is_some_and(|row| {
        cursor_handle.set_current_row(Some(row));
        true
    }))
}

/// Build an `Effect` acquiring a pooled `NativeSession` and wrapping it in `SqlSessionHandle`.
pub fn session_open_effect(
    client: Arc<SqlBridgeInner>,
) -> Effect<SqlSessionHandle, SqlError, SqlEffectEnv> {
    let handle_client = Arc::clone(&client);
    let open_session: Effect<NativeSession, SqlError, SqlEffectEnv> = effect_try_future! {
        once;
        body: move |_cancel| async move { client.client.kernel().session().await },
    };
    effect_map! {
        program: open_session,
        map: move |session| SqlSessionHandle {
            session,
            depth: 0,
            client: Arc::clone(&handle_client),
        },
    }
}

/// Build an `Effect` closing a root `NativeSession`.
pub fn session_close_effect(session: NativeSession) -> Effect<(), SqlError, SqlEffectEnv> {
    effect_try_future! {
        once;
        body: move |_cancel| async move { session.close().await },
    }
}

/// Build an `Effect` beginning an authoritative `BEGIN IMMEDIATE` transaction on `session`.
pub fn tx_begin_effect(
    session: NativeSession,
    client: Arc<SqlBridgeInner>,
) -> Effect<SqlSessionHandle, SqlError, SqlEffectEnv> {
    let begin_tx: Effect<NativeSession, SqlError, SqlEffectEnv> = effect_try_future! {
        once;
        body: move |_cancel| async move { session.begin().await },
    };
    effect_map! {
        program: begin_tx,
        map: move |tx_session| SqlSessionHandle {
            session: tx_session,
            depth: 1,
            client: Arc::clone(&client),
        },
    }
}

/// Build an `Effect` committing a transaction (or releasing a savepoint).
pub fn tx_commit_effect(session: NativeSession) -> Effect<(), SqlError, SqlEffectEnv> {
    effect_try_future! {
        once;
        body: move |_cancel| async move { session.commit().await },
    }
}

/// Build an `Effect` rolling back a transaction (or rolling back to & releasing a savepoint).
pub fn tx_rollback_effect(session: NativeSession) -> Effect<(), SqlError, SqlEffectEnv> {
    effect_try_future! {
        once;
        body: move |_cancel| async move { session.rollback().await },
    }
}

/// Build an `Effect` opening a nested savepoint on an active transaction or savepoint.
pub fn savepoint_begin_effect(
    session: NativeSession,
    parent_depth: u32,
    client: Arc<SqlBridgeInner>,
) -> Effect<SqlSessionHandle, SqlError, SqlEffectEnv> {
    let begin_sp: Effect<NativeSession, SqlError, SqlEffectEnv> = effect_try_future! {
        once;
        body: move |_cancel| async move { session.begin_savepoint().await },
    };
    effect_map! {
        program: begin_sp,
        map: move |sp_session| SqlSessionHandle {
            session: sp_session,
            depth: parent_depth.saturating_add(1),
            client: Arc::clone(&client),
        },
    }
}

/// Native Turso `sync_push` callback invoked inside `sql! { native; ... }`.
#[cfg(feature = "sync")]
fn sync_push_native(conn: &mut TursoConnection) -> NativeFuture<'_, ()> {
    Box::pin(async move { conn.sync_push().await.map_err(SqlError::Provider) })
}

/// Native Turso `sync_pull` callback invoked inside `sql! { native; ... }`.
#[cfg(feature = "sync")]
fn sync_pull_native(conn: &mut TursoConnection) -> NativeFuture<'_, bool> {
    Box::pin(async move { conn.sync_pull().await.map_err(SqlError::Provider) })
}

/// Native Turso `sync_checkpoint` callback invoked inside `sql! { native; ... }`.
#[cfg(feature = "sync")]
fn sync_checkpoint_native(conn: &mut TursoConnection) -> NativeFuture<'_, ()> {
    Box::pin(async move { conn.sync_checkpoint().await.map_err(SqlError::Provider) })
}

/// Native Turso `sync_stats` callback projecting directly into C-ABI `SqlSyncStats`.
#[cfg(feature = "sync")]
fn sync_stats_native(conn: &mut TursoConnection) -> NativeFuture<'_, SqlSyncStats> {
    Box::pin(async move {
        let stats = conn.sync_stats().await.map_err(SqlError::Provider)?;
        let (has_pull, pull_ts) = stats.last_pull_unix_time.map_or((0, 0), |ts| (1, ts));
        let (has_push, push_ts) = stats.last_push_unix_time.map_or((0, 0), |ts| (1, ts));
        Ok(SqlSyncStats {
            cdc_operations: stats.cdc_operations,
            main_wal_bytes: stats.main_wal_size,
            revert_wal_bytes: stats.revert_wal_size,
            last_pull_unix_seconds: pull_ts,
            last_push_unix_seconds: push_ts,
            network_sent_bytes: stats.network_sent_bytes,
            network_received_bytes: stats.network_received_bytes,
            has_last_pull: has_pull,
            has_last_push: has_push,
            pad: [0; 6],
        })
    })
}

/// Shared session-body builder for Turso sync operations threading `storage` into `sql! { native; ... }`.
#[cfg(feature = "sync")]
fn build_sync_session_body<A, NativeFn>(
    storage: Option<EffectConstruction<SqlEffectEnv, SqlError>>,
    native_fn: NativeFn,
) -> impl Fn(SqlSession) -> Effect<A, SqlError, SqlEffectEnv> + Send + Sync + 'static
where
    A: Send + 'static,
    NativeFn:
        for<'a> Fn(&'a mut TursoConnection) -> NativeFuture<'a, A> + Copy + Send + Sync + 'static,
{
    move |session: SqlSession| {
        let Some(storage) = storage.as_ref() else {
            return effect_fail! {
                error: SqlError::Memory(MemoryError::MissingRuntimeStorage),
            };
        };
        sql! {
            native;
            client: session,
            storage: storage,
            body: native_fn,
        }
    }
}

/// Extract exact Stage 3C `with_session_demand` + `native_demand` for a concrete sync callback pair.
#[cfg(feature = "sync")]
fn sync_op_demand_for<A, NativeFn, BodyFn>(
    _native: &NativeFn,
    _body: &BodyFn,
) -> Result<PreparedSqlOperationDemand, MemoryError>
where
    A: Send + 'static,
    NativeFn: for<'a> Fn(&'a mut TursoConnection) -> NativeFuture<'a, A> + Send + Sync + 'static,
    BodyFn: Fn(SqlSession) -> Effect<A, SqlError, SqlEffectEnv> + Send + Sync + 'static,
{
    let outer = SqlClient::with_session_demand::<BodyFn, A, SqlEffectEnv>()?;
    let inner = SqlSession::native_demand::<NativeFn, A, SqlEffectEnv>()?;
    let mut combined = outer.union(inner)?;
    combined.recipe.frame_count = outer
        .recipe
        .frame_count
        .checked_add(inner.recipe.frame_count)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    Ok(combined)
}

/// Exact upfront work-frame and recipe-frame demand across all Turso `sync` bridge operations
/// (ZERO probing, ZERO heap allocations).
///
/// # Errors
/// Propagates `MemoryError` if any combined layout overflows.
#[cfg(feature = "sync")]
pub(crate) fn sync_operations_demand() -> Result<PreparedSqlOperationDemand, MemoryError> {
    let push_body = build_sync_session_body::<(), _>(None, sync_push_native);
    let pull_body = build_sync_session_body::<bool, _>(None, sync_pull_native);
    let cp_body = build_sync_session_body::<(), _>(None, sync_checkpoint_native);
    let stats_body = build_sync_session_body::<SqlSyncStats, _>(None, sync_stats_native);
    sync_op_demand_for::<(), _, _>(&sync_push_native, &push_body)?
        .union(sync_op_demand_for::<bool, _, _>(
            &sync_pull_native,
            &pull_body,
        )?)?
        .union(sync_op_demand_for::<(), _, _>(
            &sync_checkpoint_native,
            &cp_body,
        )?)?
        .union(sync_op_demand_for::<SqlSyncStats, _, _>(
            &sync_stats_native,
            &stats_body,
        )?)
}

/// Build an `Effect` pushing local Turso sync changes via `sql! { session; ... }` + `sql! { native; ... }`.
#[cfg(feature = "sync")]
pub fn sync_push_effect(client: &SqlBridgeInner) -> Effect<(), SqlError, SqlEffectEnv> {
    let storage = match client.construction() {
        Ok(storage) => storage,
        Err(err) => {
            return effect_fail! {
                error: SqlError::Memory(err),
            };
        }
    };
    sql! {
        session;
        client: client.client,
        body: build_sync_session_body::<(), _>(Some(storage), sync_push_native),
    }
}

/// Turso `sync` push under `--features sync` via `sync_push_effect` on regional `RunFrames`.
///
/// # Errors
/// Propagates `SqlError` from native sync push or session close.
#[cfg(feature = "sync")]
#[allow(clippy::result_large_err)]
pub async fn run_sync_push(client: Arc<SqlBridgeInner>) -> Result<(), SqlError> {
    client.run_sql_effect(sync_push_effect(&client)).await
}

/// Build an `Effect` pulling remote Turso sync changes via `sql! { session; ... }` + `sql! { native; ... }`.
#[cfg(feature = "sync")]
pub fn sync_pull_effect(client: &SqlBridgeInner) -> Effect<bool, SqlError, SqlEffectEnv> {
    let storage = match client.construction() {
        Ok(storage) => storage,
        Err(err) => {
            return effect_fail! {
                error: SqlError::Memory(err),
            };
        }
    };
    sql! {
        session;
        client: client.client,
        body: build_sync_session_body::<bool, _>(Some(storage), sync_pull_native),
    }
}

/// Pull remote sync changes.
///
/// # Errors
/// Propagates `SqlError` from native sync pull or session close.
#[cfg(feature = "sync")]
#[allow(clippy::result_large_err)]
pub async fn run_sync_pull(client: Arc<SqlBridgeInner>) -> Result<bool, SqlError> {
    client.run_sql_effect(sync_pull_effect(&client)).await
}

/// Build an `Effect` checkpointing synced WAL via `sql! { session; ... }` + `sql! { native; ... }`.
#[cfg(feature = "sync")]
pub fn sync_checkpoint_effect(client: &SqlBridgeInner) -> Effect<(), SqlError, SqlEffectEnv> {
    let storage = match client.construction() {
        Ok(storage) => storage,
        Err(err) => {
            return effect_fail! {
                error: SqlError::Memory(err),
            };
        }
    };
    sql! {
        session;
        client: client.client,
        body: build_sync_session_body::<(), _>(Some(storage), sync_checkpoint_native),
    }
}

/// Checkpoint synced WAL.
///
/// # Errors
/// Propagates `SqlError` from native checkpoint or session close.
#[cfg(feature = "sync")]
#[allow(clippy::result_large_err)]
pub async fn run_sync_checkpoint(client: Arc<SqlBridgeInner>) -> Result<(), SqlError> {
    client.run_sql_effect(sync_checkpoint_effect(&client)).await
}

/// Build an `Effect` sampling safe native sync stats via `sql! { session; ... }` + `sql! { native; ... }`.
#[cfg(feature = "sync")]
pub fn sync_stats_effect(client: &SqlBridgeInner) -> Effect<SqlSyncStats, SqlError, SqlEffectEnv> {
    let storage = match client.construction() {
        Ok(storage) => storage,
        Err(err) => {
            return effect_fail! {
                error: SqlError::Memory(err),
            };
        }
    };
    sql! {
        session;
        client: client.client,
        body: build_sync_session_body::<SqlSyncStats, _>(Some(storage), sync_stats_native),
    }
}

/// Sample safe native sync stats.
///
/// # Errors
/// Propagates `SqlError` from native `sync_stats` or session close.
#[cfg(feature = "sync")]
#[allow(clippy::result_large_err)]
pub async fn run_sync_stats(client: Arc<SqlBridgeInner>) -> Result<SqlSyncStats, SqlError> {
    client.run_sql_effect(sync_stats_effect(&client)).await
}

/// Error metadata returned when a Turso `sync` FFI entry point is invoked without `--features sync`.
#[cfg(not(feature = "sync"))]
#[must_use]
pub const fn sync_unsupported() -> SqlErrorMeta {
    SqlErrorMeta {
        status: SqlStatus::UnsupportedFeature,
        migration_phase: 0,
        outcome_uncertain: 0,
        migration_version: None,
    }
}

/// Helper to wrap `Result<T, SqlError>` into `SqlOpOutcome`.
#[must_use]
pub fn sql_err_outcome(err: &SqlError) -> SqlOpOutcome {
    SqlOpOutcome::from_meta(SqlStatus::classify_sql_error(err))
}
