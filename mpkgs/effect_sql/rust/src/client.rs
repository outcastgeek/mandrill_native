//! Regional `SqlBridgeClient` wrapping untouched `crates/effect_sql::SqlClient` & `SqlKernel`.
//!
//! Prepares all 7 disjoint SQL partitions inside the consumer's dedicated `Region[SqlSegment]`,
//! shares an injected `SharedTokioHandle` (zero duplicate Tokio thread pools), enforces
//! `SqlClient::validate_native_memory` honesty, stages ANY number of typed C-ABI parameters
//! directly into `PreparedSqlStatement` via `sql! { prepared_statement; ... }` (zero heap
//! fallback, zero magic arity limits), wires native Turso MVCC / encryption / sync /
//! experimental features, attaches redacted `effect_sql::observe` telemetry, and exposes direct
//! Rust `&SqlKernel` / `&SqlClient` accessors for sibling Rust bridges.

use crate::abi::{
    SQL_EXP_ATTACH, SQL_EXP_CUSTOM_TYPES, SQL_EXP_GENERATED_COLUMNS, SQL_EXP_INDEX_METHOD,
    SQL_EXP_KNOWN_MASK, SQL_EXP_MATERIALIZED_VIEWS, SQL_EXP_MULTIPROCESS_WAL,
    SQL_EXP_MVCC_PASSIVE_CHECKPOINT, SQL_EXP_VACUUM, SQL_EXP_WITHOUT_ROWID, SQL_PARAM_BLOB,
    SQL_PARAM_FLOAT64, SQL_PARAM_INT64, SQL_PARAM_NULL, SQL_PARAM_TEXT, SqlCapacities,
    SqlCompletionRecord, SqlConnectOptions, SqlErrorMeta, SqlMemoryReport, SqlObserverCallbacks,
    SqlParam, SqlSegmentBudget, SqlStatus, obs_op_code,
};
use crate::demand::{
    RUN_CLEANUP_CANCELLATION_LISTENERS, batch_capacity, batch_results_capacity, compute_sql_demand,
    panic_config, recipe_frame_layout, result_rows_capacity, run_cleanup_cancellation_count,
    run_cleanup_frame_count, run_cleanup_frame_layout, run_frame_layout, run_work_frame_count,
    session_capacity, sql_frame_demand, statement_capacity, turso_rows_capacity,
    validate_sql_budget,
};
use crate::memory::{
    REGION_SQL_BATCHES, REGION_SQL_CLEANUP, REGION_SQL_META, REGION_SQL_ROW_LANES, REGION_SQL_ROWS,
    REGION_SQL_SESSIONS, REGION_SQL_STATEMENTS, prepare_sql_segment, snapshot_sql_memory,
};
use core::ffi::c_void;
use effect::memory::{
    FramePool, MemoryError, MemoryPolicy, PreparedMemory, RegionAllocator, RegionId, RegionalOwner,
    RunFrames, SlotLease, SlotPool,
};
use effect::{
    Cancellation, Defect, Effect, EffectConstruction, EffectEnvironment, Exit,
    PreparedCleanupConfig, PreparedCleanupPool, PreparedPanicPool, effect, effect_future,
    effect_try_future, memory_vec,
};
use effect_sql::kernel::SqlKernel;
use effect_sql::sqlx::{
    TursoConnectOptions, TursoEncryptionOptions, TursoExperimentalFeature, TursoPool,
    TursoPoolOptions, TursoRow,
};
use effect_sql::{
    PreparedNativeRowsError, PreparedSqlBatchItem, PreparedSqlBatchPool, PreparedSqlBindingRef,
    PreparedSqlRowLanes, PreparedSqlRowsPool, PreparedSqlSessionPool, PreparedSqlStatement,
    PreparedSqlStatementPool, SqlClient, SqlCompletion, SqlError, SqlObservation, SqlOperation,
    observe, sql,
};
use mojo_effect_bridge::abi::MojoAllocatorVTable;
use mojo_effect_bridge::allocator::{VTableDropGuard, regional_into_raw, regional_owner_in};
use mojo_effect_bridge::tokio_runtime::{SharedTokioHandle, TokioClock, TokioProviders};
use std::alloc::Layout;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, OnceLock};
use std::time::Duration;

/// No-op observer returned only if `select_sql_observer` is evaluated before registration.
struct NoopSqlObserver;

impl SqlObservation for NoopSqlObserver {
    fn completed(&self, _completion: SqlCompletion) {}
    fn diagnostic(&self, _defect: Defect) {}
}

/// Redacted C-ABI SQL observer backed by consumer-supplied callback pointers.
pub struct CallbackSqlObserver {
    callbacks: SqlObserverCallbacks,
    armed: AtomicBool,
}

// SAFETY: consumer guarantees `callbacks.ctx`, `on_completed`, and `drop_ctx` are safe to
// invoke from any Tokio worker thread while the owning `SqlBridgeClient` is alive.
unsafe impl Send for CallbackSqlObserver {}
// SAFETY: same thread-safety contract as `Send` above.
unsafe impl Sync for CallbackSqlObserver {}

impl CallbackSqlObserver {
    /// Wrap validated consumer callback pointers.
    #[must_use]
    pub const fn new(callbacks: SqlObserverCallbacks) -> Self {
        Self {
            callbacks,
            armed: AtomicBool::new(true),
        }
    }

    /// Disarm `drop_ctx` when observer registration is rejected so caller retains ownership.
    pub fn disarm(&self) {
        self.armed.store(false, Ordering::Release);
    }
}

impl SqlObservation for CallbackSqlObserver {
    fn completed(&self, completion: SqlCompletion) {
        if let Some(cb) = self.callbacks.on_completed {
            let duration_nanos = u64::try_from(completion.duration.as_nanos()).unwrap_or(u64::MAX);
            let (has_count, count) = completion.result_count.map_or((0, 0), |c| (1, c));
            let record = SqlCompletionRecord {
                operation: obs_op_code(completion.operation),
                succeeded: u8::from(completion.business.succeeded),
                defected: u8::from(completion.business.defected),
                interrupted: u8::from(completion.business.interrupted),
                cleanup_failed: u8::from(completion.cleanup_failed),
                has_result_count: has_count,
                pad: [0; 2],
                duration_nanos,
                result_count: count,
            };
            // SAFETY: consumer guarantees `callbacks.ctx` and `cb` are valid while registered.
            unsafe { cb(self.callbacks.ctx, &raw const record) };
        }
    }

    fn diagnostic(&self, _defect: Defect) {}
}

impl Drop for CallbackSqlObserver {
    fn drop(&mut self) {
        if self.armed.load(Ordering::Acquire)
            && let Some(drop_fn) = self.callbacks.drop_ctx
        {
            // SAFETY: consumer transferred `callbacks.ctx` ownership to this observer.
            unsafe { drop_fn(self.callbacks.ctx) };
        }
    }
}

/// Shared observer selector function pointer used by both `maybe_observe` and upfront demand math.
pub(crate) fn select_sql_observer(env: &SqlEffectEnv) -> Arc<dyn SqlObservation> {
    env.observer()
        .unwrap_or_else(|| Arc::new(NoopSqlObserver))
}

/// Shared zero-count projector for operations without a scalar row count.
pub(crate) const fn count_none<A>(_value: &A) -> Option<u64> {
    None
}

/// Shared row/affected count projector for `u64` SQL results.
#[allow(clippy::trivially_copy_pass_by_ref, clippy::unnecessary_wraps)]
pub(crate) const fn count_u64(value: &u64) -> Option<u64> {
    Some(*value)
}

/// Lightweight Effect environment forwarding host cancellation, monotonic `TokioClock`, and
/// optional redacted SQL observer from `SharedTokioHandle`.
#[derive(EffectEnvironment)]
#[effect_environment(
    cancellation = cancellation,
    clock(provider = TokioClock, get = &self.providers.clock)
)]
pub struct SqlEffectEnv {
    /// Cooperative host cancellation token shared from `SharedTokioHandle`.
    cancellation: Cancellation,
    /// Shared regional `TokioProviders` supplying monotonic `TokioClock` for `effect_sql::observe`.
    providers: RegionalOwner<TokioProviders, RegionAllocator<'static>>,
    /// Lock-free once-initialized redacted SQL observer registered by the consumer.
    observer: OnceLock<Arc<dyn SqlObservation>>,
}

impl SqlEffectEnv {
    /// Construct the SQL Effect environment from the host's cooperative `Cancellation` and `TokioProviders`.
    #[must_use]
    pub const fn new(
        cancellation: Cancellation,
        providers: RegionalOwner<TokioProviders, RegionAllocator<'static>>,
    ) -> Self {
        Self {
            cancellation,
            providers,
            observer: OnceLock::new(),
        }
    }

    /// Register a redacted SQL observer once (lock-free; rejects duplicate registration).
    ///
    /// # Errors
    /// Returns `SqlStatus::Consumed` if an observer is already registered.
    pub fn set_observer(&self, observer: Arc<dyn SqlObservation>) -> Result<(), SqlStatus> {
        self.observer.set(observer).map_err(|_| SqlStatus::Consumed)
    }

    /// Return `true` if a redacted SQL observer has already been registered.
    #[must_use]
    pub fn has_observer(&self) -> bool {
        self.observer.get().is_some()
    }

    /// Read the registered SQL observer without locking.
    #[must_use]
    pub fn observer(&self) -> Option<Arc<dyn SqlObservation>> {
        self.observer.get().cloned()
    }
}

/// Convert a settled Effect `Exit<A, SqlError>` back into `Result<A, SqlError>`.
///
/// Preserves `Interrupted`, `Die`, and `FinalizationFailed` (including `outcome_uncertain()`).
///
/// # Errors
/// Returns the underlying `SqlError` on `Exit::Fail`, or `SqlError::NativeInvocation` on
/// interruption, defect, or finalization failure.
#[allow(clippy::result_large_err)]
pub fn exit_to_sql_result<A>(exit: Exit<A, SqlError>) -> Result<A, SqlError> {
    match exit {
        Exit::Success(val) => Ok(val),
        Exit::Fail(err) => Err(err),
        Exit::Interrupted => Err(SqlError::NativeInvocation(Box::new(Exit::Interrupted))),
        Exit::Die(defect) => Err(SqlError::NativeInvocation(Box::new(Exit::Die(defect)))),
        Exit::FinalizationFailed(details) => Err(SqlError::NativeInvocation(Box::new(
            Exit::FinalizationFailed(details),
        ))),
    }
}

/// Move-only regional vector of `PreparedSqlStatement`s in `REGION_SQL_BATCHES` used for
/// in-session batches, draining cleanly on drop before returning its `SlotLease` (ZERO `Mutex`).
pub struct RegionalBatchVec {
    vec: SlotLease<'static, Vec<PreparedSqlStatement, RegionAllocator<'static>>>,
    limit: usize,
    reversed: bool,
}

impl RegionalBatchVec {
    /// Wrap a checked-out regional vector lease with its explicit consumer statement cap.
    #[must_use]
    pub const fn new(
        vec: SlotLease<'static, Vec<PreparedSqlStatement, RegionAllocator<'static>>>,
        limit: usize,
    ) -> Self {
        Self {
            vec,
            limit,
            reversed: false,
        }
    }

    /// Push one statement within fixed pre-reserved capacity (never reallocates after seal).
    ///
    /// # Errors
    /// Returns `MemoryError::NoSlot` if the regional batch vector has reached its limit.
    pub fn try_push(&mut self, stmt: PreparedSqlStatement) -> Result<(), MemoryError> {
        if self.vec.len() >= self.limit || self.vec.len() >= self.vec.capacity() {
            return Err(MemoryError::NoSlot);
        }
        self.vec.push(stmt);
        Ok(())
    }

    /// Pop the next statement in FIFO order in O(1) amortized time.
    pub fn pop_front(&mut self) -> Option<PreparedSqlStatement> {
        if !self.reversed {
            self.vec.as_mut_slice().reverse();
            self.reversed = true;
        }
        self.vec.pop()
    }
}

impl Drop for RegionalBatchVec {
    fn drop(&mut self) {
        self.vec.clear();
        self.reversed = false;
    }
}

/// Internal shared state keeping all 7 regional SQL pools alive until all handles retire.
///
/// Field declaration order guarantees EVERY pool, `RunFrames`, and `SqlClient` drops BEFORE
/// `memory`, so `MojoRegionAllocator::deallocate` and `drop_ctx` observe 0 active allocations.
pub struct SqlBridgeInner {
    /// Underlying untouched `effect_sql::SqlClient`.
    pub client: SqlClient,
    /// Regional `RunFrames` work, cleanup, and detached cancellation pools.
    pub run_frames: RunFrames,
    /// Shared Effect environment forwarding host cancellation, monotonic clock, and observer.
    pub effect_env: Arc<SqlEffectEnv>,
    /// Regional pool for prepared SQL statements in `REGION_SQL_STATEMENTS`.
    pub statements: Arc<PreparedSqlStatementPool>,
    /// Regional pool for prepared SQL batches in `REGION_SQL_BATCHES`.
    pub batches: Arc<PreparedSqlBatchPool>,
    /// Regional pool for row-returning atomic batch outputs in `REGION_SQL_BATCHES`.
    pub batch_results: Arc<PreparedSqlRowsPool<PreparedSqlBatchItem<TursoRow>>>,
    /// Regional batch vectors for in-session batches (where `PreparedSqlBatch::take_first` is `pub(crate)`).
    pub session_batches: SlotPool<'static, Vec<PreparedSqlStatement, RegionAllocator<'static>>>,
    /// Regional pool for materialized row sets in `REGION_SQL_ROWS`.
    pub rows_pool: Arc<PreparedSqlRowsPool<TursoRow>>,
    /// Regional pool for native Turso row lanes in `REGION_SQL_ROW_LANES`.
    pub row_lanes: Arc<PreparedSqlRowLanes>,
    /// Regional pool for SQL sessions and nested transaction frames in `REGION_SQL_SESSIONS`.
    pub session_pool: Arc<PreparedSqlSessionPool>,
    /// Regional cleanup pool and frame configuration in `REGION_SQL_CLEANUP`.
    pub cleanup_config: Arc<PreparedCleanupConfig<SqlError>>,
    /// Regional panic diagnostic pool in `REGION_SQL_CLEANUP`.
    pub panic_pool: Arc<PreparedPanicPool>,
    /// Injected shared Tokio runtime handle (zero duplicate thread pools).
    pub tokio: SharedTokioHandle,
    /// Consumer-supplied SQL capacity limits validated at open.
    pub capacities: SqlCapacities,
    /// Exact upfront `PreparedSqlFrameDemand::maximum_layout()` for atomic queries and batches.
    pub atomic_frame_layout: Layout,
    /// `true` when connected as a synchronized Turso replica.
    pub is_sync_replica: bool,
    /// `true` when connected in read-only mode.
    pub is_read_only: bool,
    /// Idempotent close guard preventing duplicate pool shutdown.
    pub closed: AtomicBool,
    /// Consumer-backed 7-partition `PreparedMemory` (declared LAST so all pools drop first).
    pub memory: Arc<PreparedMemory<'static>>,
}

impl SqlBridgeInner {
    /// Borrow a checked regional `EffectConstruction` handle funded by this client's recipe pool.
    ///
    /// # Errors
    /// Propagates `MemoryError` if the underlying recipe pool handle cannot be cloned.
    pub fn construction(&self) -> Result<EffectConstruction<SqlEffectEnv, SqlError>, MemoryError> {
        self.client.construction::<SqlEffectEnv>()
    }

    /// Wrap `program` in `effect_sql::observe` when the consumer has registered an observer.
    pub fn maybe_observe<A: Send + 'static>(
        &self,
        operation: SqlOperation,
        program: Effect<A, SqlError, SqlEffectEnv>,
        count: fn(&A) -> Option<u64>,
    ) -> Effect<A, SqlError, SqlEffectEnv> {
        if self.effect_env.observer().is_none() {
            return program;
        }
        let Ok(storage) = self.construction() else {
            return program;
        };
        observe(&storage, program, operation, select_sql_observer, count)
    }

    /// Gracefully close the underlying `TursoPool` asynchronously (idempotent).
    pub async fn close_async(&self) {
        if !self.closed.swap(true, Ordering::AcqRel) {
            self.client.kernel().pool().close().await;
        }
    }

    /// Gracefully close the underlying `TursoPool` synchronously via `effect_future!` on
    /// this client's regional `RunFrames`.
    pub fn close_blocking(&self) {
        if self.closed.swap(true, Ordering::AcqRel) {
            return;
        }
        let pool = self.client.kernel().pool().clone();
        if let Ok(frames) = self.run_frames.try_clone() {
            let close_program: Effect<(), SqlError, SqlEffectEnv> = effect_future! {
                once;
                body: move |_cancel| async move {
                    pool.close().await;
                },
            };
            let _ = self.tokio.block_on_safe(effect! {
                run_with_frames;
                program: close_program,
                environment: Arc::clone(&self.effect_env),
                frames: frames,
            });
        } else {
            self.tokio.block_on_safe(pool.close());
        }
    }

    /// Snapshot per-partition memory metrics across all 7 SQL partitions.
    ///
    /// # Errors
    /// Propagates `MemoryError` if a partition id cannot be queried.
    pub fn memory_report(&self) -> Result<SqlMemoryReport, MemoryError> {
        snapshot_sql_memory(&self.memory)
    }

    /// Stage SQL text with `?` positional placeholders and ANY number of typed C-ABI params
    /// directly into `PreparedSqlStatement` inside `REGION_SQL_STATEMENTS` (zero heap fallback).
    ///
    /// # Errors
    /// Returns `SqlStatus` on memory refusal, invalid SQL, placeholder mismatch, or invalid UTF-8.
    pub fn prepare_statement(
        &self,
        sql_text: &str,
        params: &[SqlParam],
    ) -> Result<PreparedSqlStatement, SqlStatus> {
        prepare_statement_in_pool(&self.statements, sql_text, params)
    }

    /// Run a lazy `Effect<A, SqlError, SqlEffectEnv>` on this client's regional `RunFrames`
    /// with cooperative host cancellation from `SharedTokioHandle`.
    ///
    /// # Errors
    /// Propagates `SqlError` from frame retention or the settled Effect outcome.
    #[allow(clippy::result_large_err)]
    pub async fn run_sql_effect<A: Send + 'static>(
        &self,
        program: Effect<A, SqlError, SqlEffectEnv>,
    ) -> Result<A, SqlError> {
        let frames = self.run_frames.try_clone().map_err(SqlError::Memory)?;
        let exit = effect! {
            run_cancellable_with_frames;
            program: program,
            environment: Arc::clone(&self.effect_env),
            frames: frames,
        }
        .await;
        exit_to_sql_result(exit)
    }

    /// Run a lazy `Effect<A, SqlError, SqlEffectEnv>` synchronously on this client's regional
    /// `RunFrames` via the injected `SharedTokioHandle`.
    ///
    /// # Errors
    /// Propagates `SqlError` from frame retention or the settled Effect outcome.
    #[allow(clippy::result_large_err)]
    pub fn run_sql_effect_blocking<A: Send + 'static>(
        &self,
        program: Effect<A, SqlError, SqlEffectEnv>,
    ) -> Result<A, SqlError> {
        self.tokio.block_on_safe(self.run_sql_effect(program))
    }

    /// Allocate an opaque FFI handle directly inside `region` (zero global-heap `Box::new`).
    ///
    /// # Errors
    /// Returns `SqlStatus` if `region` cannot admit `RegionalNode<T>`.
    pub fn into_regional<T>(&self, value: T, region: RegionId) -> Result<*mut T, SqlStatus> {
        let alloc = self
            .memory
            .allocator(region)
            .map_err(SqlStatus::from_memory)?;
        regional_into_raw(value, alloc, region)
            .map(<*mut c_void>::cast::<T>)
            .map_err(SqlStatus::from_memory)
    }

    /// Allocate a shared regional owner directly inside `region` (zero global-heap `Arc::new`).
    ///
    /// # Errors
    /// Returns `SqlStatus` if `region` cannot admit `RegionalOwner<T, RegionAllocator<'static>>`.
    pub fn alloc_regional_owner<T>(
        &self,
        value: T,
        region: RegionId,
    ) -> Result<RegionalOwner<T, RegionAllocator<'static>>, SqlStatus> {
        let alloc = self
            .memory
            .allocator(region)
            .map_err(SqlStatus::from_memory)?;
        regional_owner_in(value, alloc).map_err(SqlStatus::from_memory)
    }
}

impl Drop for SqlBridgeInner {
    fn drop(&mut self) {
        self.close_blocking();
    }
}

/// Top-level SQL bridge client owned by Mojo (or a Rust bundle consumer).
pub struct SqlBridgeClient {
    /// Shared inner bridge state retaining all 7 regional partitions and handles.
    inner: Arc<SqlBridgeInner>,
}

/// Prepared cleanup, panic diagnostic, session, and row-lane pools for `SqlBridgeClient::open`.
struct PreparedRuntimePools {
    /// Regional cleanup-failure configuration in `REGION_SQL_CLEANUP`.
    cleanup_config: Arc<PreparedCleanupConfig<SqlError>>,
    /// Regional panic diagnostic pool in `REGION_SQL_CLEANUP`.
    panic_pool: Arc<PreparedPanicPool>,
    /// Regional session/transaction pool in `REGION_SQL_SESSIONS`.
    session_pool: Arc<PreparedSqlSessionPool>,
    /// Regional native Turso row-lane slabs in `REGION_SQL_ROW_LANES`.
    row_lanes: Arc<PreparedSqlRowLanes>,
}

/// Prepared regional SQL pools allocated inside the consumer's 7 disjoint partitions.
struct PreparedBridgePools {
    /// Regional Effect recipe pool in `REGION_SQL_META`.
    recipes: FramePool<'static>,
    /// Regional prepared-statement pool in `REGION_SQL_STATEMENTS`.
    statements: Arc<PreparedSqlStatementPool>,
    /// Regional prepared-batch pool in `REGION_SQL_BATCHES`.
    batches: Arc<PreparedSqlBatchPool>,
    /// Regional atomic row-returning batch output pool in `REGION_SQL_BATCHES`.
    batch_results: Arc<PreparedSqlRowsPool<PreparedSqlBatchItem<TursoRow>>>,
    /// Regional batch-vector slot pool for in-session batches in `REGION_SQL_BATCHES`.
    session_batches: SlotPool<'static, Vec<PreparedSqlStatement, RegionAllocator<'static>>>,
    /// Regional query result-row pool in `REGION_SQL_ROWS`.
    rows_pool: Arc<PreparedSqlRowsPool<TursoRow>>,
    /// Regional native Turso row-lane slabs in `REGION_SQL_ROW_LANES`.
    row_lanes: Arc<PreparedSqlRowLanes>,
    /// Regional session/transaction pool in `REGION_SQL_SESSIONS`.
    session_pool: Arc<PreparedSqlSessionPool>,
    /// Regional cleanup-failure configuration in `REGION_SQL_CLEANUP`.
    cleanup_config: Arc<PreparedCleanupConfig<SqlError>>,
    /// Regional panic diagnostic pool in `REGION_SQL_CLEANUP`.
    panic_pool: Arc<PreparedPanicPool>,
}

/// Convert `MemoryError` into plain C-ABI `SqlErrorMeta`.
const fn mem_err_meta(mem: MemoryError) -> SqlErrorMeta {
    SqlErrorMeta {
        status: SqlStatus::from_memory(mem),
        migration_phase: 0,
        outcome_uncertain: 0,
        migration_version: None,
    }
}

/// Prepare cleanup, panic diagnostic, session, and native row-lane pools in their partitions.
fn prepare_runtime_sql_pools(
    memory: &PreparedMemory<'static>,
    capacities: &SqlCapacities,
) -> Result<PreparedRuntimePools, SqlErrorMeta> {
    let cleanup_buffers = usize::try_from(capacities.cleanup_buffers)
        .map_err(|_| mem_err_meta(MemoryError::ArithmeticOverflow))?;
    let cleanup_entries = usize::try_from(capacities.cleanup_retained_entries)
        .map_err(|_| mem_err_meta(MemoryError::ArithmeticOverflow))?;
    let cleanup_pool = PreparedCleanupPool::<SqlError>::prepare(
        memory,
        REGION_SQL_CLEANUP,
        cleanup_buffers,
        cleanup_entries,
    )
    .map_err(mem_err_meta)?;
    let cleanup_frames = memory
        .frames(
            REGION_SQL_CLEANUP,
            cleanup_buffers,
            PreparedCleanupPool::<SqlError>::frame_layout(),
        )
        .map_err(mem_err_meta)?;
    let cleanup_config = Arc::new(PreparedCleanupConfig::new(cleanup_pool, cleanup_frames));

    let panic_pool = Arc::new(
        PreparedPanicPool::prepare(
            memory,
            REGION_SQL_CLEANUP,
            panic_config(capacities).map_err(mem_err_meta)?,
        )
        .map_err(mem_err_meta)?,
    );

    let sess_cap = session_capacity(capacities).map_err(mem_err_meta)?;
    let session_pool = Arc::new(
        sql! {
            prepared_session_pool;
            memory: memory,
            region: REGION_SQL_SESSIONS,
            capacity: sess_cap,
        }
        .map_err(mem_err_meta)?
        .with_cleanup(Arc::clone(&cleanup_config)),
    );

    let (lanes, turso_rows_cap) = turso_rows_capacity(capacities).map_err(mem_err_meta)?;
    let row_lanes = Arc::new(
        sql! {
            prepared_native_rows;
            memory: memory,
            region: REGION_SQL_ROW_LANES,
            lanes: lanes,
            capacity: turso_rows_cap,
        }
        .map_err(|err| match err {
            PreparedNativeRowsError::Region(mem) => mem_err_meta(mem),
            PreparedNativeRowsError::Rows(r) => SqlErrorMeta {
                status: SqlStatus::from_prepared_row_mem(r),
                migration_phase: 0,
                outcome_uncertain: 0,
                migration_version: None,
            },
        })?,
    );
    Ok(PreparedRuntimePools {
        cleanup_config,
        panic_pool,
        session_pool,
        row_lanes,
    })
}

/// Prepare the 7 subsystem pools inside their dedicated disjoint partitions.
fn prepare_bridge_pools(
    memory: &PreparedMemory<'static>,
    capacities: &SqlCapacities,
) -> Result<PreparedBridgePools, SqlErrorMeta> {
    let recipe_frames = usize::try_from(capacities.recipe_frames)
        .map_err(|_| mem_err_meta(MemoryError::ArithmeticOverflow))?;
    let recipes = memory
        .frames(
            REGION_SQL_META,
            recipe_frames,
            recipe_frame_layout().map_err(mem_err_meta)?,
        )
        .map_err(mem_err_meta)?;

    let PreparedRuntimePools {
        cleanup_config,
        panic_pool,
        session_pool,
        row_lanes,
    } = prepare_runtime_sql_pools(memory, capacities)?;

    let stmt_cap = statement_capacity(capacities).map_err(mem_err_meta)?;
    let statements = Arc::new(
        sql! {
            prepared_statement_pool;
            memory: memory,
            region: REGION_SQL_STATEMENTS,
            capacity: stmt_cap,
        }
        .map_err(mem_err_meta)?,
    );

    let batch_cap = batch_capacity(capacities).map_err(mem_err_meta)?;
    let batches = Arc::new(
        sql! {
            prepared_batch_pool;
            memory: memory,
            region: REGION_SQL_BATCHES,
            capacity: batch_cap,
        }
        .map_err(mem_err_meta)?,
    );
    let batch_res_cap = batch_results_capacity(capacities).map_err(mem_err_meta)?;
    let batch_results: Arc<PreparedSqlRowsPool<PreparedSqlBatchItem<TursoRow>>> = Arc::new(
        sql! {
            prepared_rows;
            memory: memory,
            region: REGION_SQL_BATCHES,
            capacity: batch_res_cap,
        }
        .map_err(mem_err_meta)?,
    );
    let session_batches = memory
        .slots(REGION_SQL_BATCHES, batch_cap.batches, |_| {
            memory_vec! {
                allocator: memory.allocator(REGION_SQL_BATCHES)?,
                capacity: batch_cap.statements_per_batch,
            }
        })
        .map_err(mem_err_meta)?;

    let rows_cap = result_rows_capacity(capacities).map_err(mem_err_meta)?;
    let rows_pool: Arc<PreparedSqlRowsPool<TursoRow>> = Arc::new(
        sql! {
            prepared_rows;
            memory: memory,
            region: REGION_SQL_ROWS,
            capacity: rows_cap,
        }
        .map_err(mem_err_meta)?,
    );

    Ok(PreparedBridgePools {
        recipes,
        statements,
        batches,
        batch_results,
        session_batches,
        rows_pool,
        row_lanes,
        session_pool,
        cleanup_config,
        panic_pool,
    })
}

/// Prepare regional `RunFrames` sized strictly from upfront Stage 3C frame demand.
fn prepare_run_frames(
    memory: &PreparedMemory<'static>,
    capacities: &SqlCapacities,
) -> Result<(RunFrames, Layout), SqlErrorMeta> {
    let atomic_frame_layout = sql_frame_demand()
        .map_err(mem_err_meta)?
        .maximum_layout()
        .map_err(mem_err_meta)?;
    let work_frame_layout = run_frame_layout().map_err(mem_err_meta)?;
    let cleanup_frame_layout = run_cleanup_frame_layout().map_err(mem_err_meta)?;
    let work_frame_count = run_work_frame_count(capacities).map_err(mem_err_meta)?;
    let cleanup_frame_count = run_cleanup_frame_count(capacities).map_err(mem_err_meta)?;
    let cleanup_cancel_count = run_cleanup_cancellation_count(capacities).map_err(mem_err_meta)?;
    let run_frames = RunFrames::new(
        memory
            .frames(REGION_SQL_META, work_frame_count, work_frame_layout)
            .map_err(mem_err_meta)?,
        memory
            .frames(
                REGION_SQL_CLEANUP,
                cleanup_frame_count,
                cleanup_frame_layout,
            )
            .map_err(mem_err_meta)?,
    )
    .map_err(mem_err_meta)?
    .with_cancellation(
        memory,
        REGION_SQL_CLEANUP,
        cleanup_cancel_count,
        RUN_CLEANUP_CANCELLATION_LISTENERS,
    )
    .map_err(mem_err_meta)?;
    Ok((run_frames, atomic_frame_layout))
}

impl SqlBridgeClient {
    /// Open a regional `SqlBridgeClient` inside the consumer's dedicated `Region[SqlSegment]`.
    ///
    /// # Errors
    /// Returns `SqlErrorMeta` preserving `NativeMemoryUnacknowledged`, memory budget refusals,
    /// invalid configuration, unsupported feature flags, or Turso connection failures.
    pub fn open(
        vtable: MojoAllocatorVTable,
        tokio: SharedTokioHandle,
        capacities: SqlCapacities,
        budget: SqlSegmentBudget,
        options: &SqlConnectOptions,
    ) -> Result<Self, SqlErrorMeta> {
        let vtable_guard = VTableDropGuard::new(vtable);

        // 1. Validate consumer capacities & budget strictly before taking any backing or opening I/O.
        let demand = compute_sql_demand(&capacities).map_err(mem_err_meta)?;
        validate_sql_budget(&demand, &budget).map_err(mem_err_meta)?;

        // 2. Enforce untouched `SqlClient::validate_native_memory` honesty invariant before region alloc.
        let native_memory_policy = if options.acknowledge_native_turso_memory == 0 {
            Some(MemoryPolicy::BoundedAllocation)
        } else {
            None
        };
        if let Err(startup_err) = SqlClient::validate_native_memory(native_memory_policy) {
            return Err(SqlStatus::classify_startup_error(&startup_err));
        }

        // 3. Build explicit TursoConnectOptions (native MVCC, encryption, sync, experimental features).
        let (turso_opts, is_sync_replica, is_read_only) = build_turso_connect_options(options)
            .map_err(|status| SqlErrorMeta {
                status,
                migration_phase: 0,
                outcome_uncertain: 0,
                migration_version: None,
            })?;

        // 4. Prepare the 7 physically disjoint partitions, subsystem pools, and regional `RunFrames`.
        let memory =
            Arc::new(prepare_sql_segment(vtable_guard.disarm(), &budget).map_err(mem_err_meta)?);
        let pools = prepare_bridge_pools(&memory, &capacities)?;
        let (run_frames, atomic_frame_layout) = prepare_run_frames(&memory, &capacities)?;
        let host_cancel = tokio.cancellation.try_clone().map_err(mem_err_meta)?;
        let providers = tokio.providers.try_clone().map_err(mem_err_meta)?;
        let effect_env = Arc::new(SqlEffectEnv::new(host_cancel, providers));

        // 5. Connect Turso pool on regional `RunFrames` and construct `SqlClient` ONCE via `sql!`.
        let max_conns = capacities.max_connections;
        let connect_program: Effect<TursoPool, SqlError, SqlEffectEnv> = effect_try_future! {
            once;
            body: move |_cancel| async move {
                TursoPoolOptions::new()
                    .max_connections(max_conns)
                    .connect_with(turso_opts)
                    .await
            },
            on_error: SqlError::Provider,
        };
        let connect_frames = run_frames.try_clone().map_err(mem_err_meta)?;
        let connect_exit = tokio.block_on_safe(effect! {
            run_cancellable_with_frames;
            program: connect_program,
            environment: Arc::clone(&effect_env),
            frames: connect_frames,
        });
        let pool =
            exit_to_sql_result(connect_exit).map_err(|err| SqlStatus::classify_sql_error(&err))?;

        let client = sql! {
            client;
            pool: pool,
            recipes: pools.recipes,
            row_lanes: Arc::clone(&pools.row_lanes),
            session_pool: Arc::clone(&pools.session_pool),
        }
        .map_err(mem_err_meta)?
        .with_prepared_panic_diagnostics(Arc::clone(&pools.panic_pool));

        Ok(Self {
            inner: Arc::new(SqlBridgeInner {
                client,
                run_frames,
                effect_env,
                statements: pools.statements,
                batches: pools.batches,
                batch_results: pools.batch_results,
                session_batches: pools.session_batches,
                rows_pool: pools.rows_pool,
                row_lanes: pools.row_lanes,
                session_pool: pools.session_pool,
                cleanup_config: pools.cleanup_config,
                panic_pool: pools.panic_pool,
                tokio,
                capacities,
                atomic_frame_layout,
                is_sync_replica,
                is_read_only,
                closed: AtomicBool::new(false),
                memory,
            }),
        })
    }

    /// Borrow the untouched `effect_sql::kernel::SqlKernel` directly.
    #[must_use]
    pub fn kernel(&self) -> &SqlKernel {
        self.inner.client.kernel()
    }

    /// Borrow the untouched `effect_sql::SqlClient` directly.
    #[must_use]
    pub fn client(&self) -> &SqlClient {
        &self.inner.client
    }

    /// Borrow the consumer-backed 7-partition `PreparedMemory`.
    #[must_use]
    pub fn memory(&self) -> &Arc<PreparedMemory<'static>> {
        &self.inner.memory
    }

    /// Borrow the shared internal state handle.
    #[must_use]
    pub const fn inner(&self) -> &Arc<SqlBridgeInner> {
        &self.inner
    }

    /// Borrow the injected `SharedTokioHandle`.
    #[must_use]
    pub fn shared_tokio(&self) -> &SharedTokioHandle {
        &self.inner.tokio
    }

    /// Return the exact upfront `PreparedSqlFrameDemand::maximum_layout()` computed for
    /// atomic queries and atomic batches in this build.
    #[must_use]
    pub fn atomic_frame_layout(&self) -> Layout {
        self.inner.atomic_frame_layout
    }

    /// Snapshot per-partition memory metrics across all 7 SQL partitions.
    ///
    /// # Errors
    /// Propagates `MemoryError` if a partition cannot be read.
    pub fn memory_report(&self) -> Result<SqlMemoryReport, MemoryError> {
        self.inner.memory_report()
    }

    /// Gracefully close the underlying `TursoPool` before dropping.
    pub fn close(&self) {
        self.inner.close_blocking();
    }
}

/// Apply Turso experimental feature flags and optional remote sync options.
fn apply_turso_experimental_and_sync_options(
    mut turso_opts: TursoConnectOptions,
    options: &SqlConnectOptions,
    sync_url: &str,
    sync_token: &str,
    sync_client_name: &str,
) -> Result<(TursoConnectOptions, bool), SqlStatus> {
    let wants_index_method = options.experimental_fts != 0
        || (options.experimental_features_mask & SQL_EXP_INDEX_METHOD) != 0;
    if wants_index_method {
        #[cfg(feature = "fts")]
        {
            turso_opts = turso_opts.experimental_feature(TursoExperimentalFeature::IndexMethod, true);
        }
        #[cfg(not(feature = "fts"))]
        {
            return Err(SqlStatus::UnsupportedFeature);
        }
    }

    let feature_table: [(u32, TursoExperimentalFeature); 8] = [
        (SQL_EXP_ATTACH, TursoExperimentalFeature::Attach),
        (SQL_EXP_CUSTOM_TYPES, TursoExperimentalFeature::CustomTypes),
        (
            SQL_EXP_GENERATED_COLUMNS,
            TursoExperimentalFeature::GeneratedColumns,
        ),
        (
            SQL_EXP_MATERIALIZED_VIEWS,
            TursoExperimentalFeature::MaterializedViews,
        ),
        (
            SQL_EXP_MULTIPROCESS_WAL,
            TursoExperimentalFeature::MultiprocessWal,
        ),
        (
            SQL_EXP_MVCC_PASSIVE_CHECKPOINT,
            TursoExperimentalFeature::MvccPassiveCheckpoint,
        ),
        (SQL_EXP_VACUUM, TursoExperimentalFeature::Vacuum),
        (
            SQL_EXP_WITHOUT_ROWID,
            TursoExperimentalFeature::WithoutRowid,
        ),
    ];
    for (bit, feature) in feature_table {
        if (options.experimental_features_mask & bit) != 0 {
            turso_opts = turso_opts.experimental_feature(feature, true);
        }
    }

    let is_sync = !sync_url.is_empty();
    if is_sync {
        #[cfg(feature = "sync")]
        {
            let mut sync_opts = effect_sql::sqlx::TursoSyncOptions::new(sync_url)
                .with_bootstrap_if_empty(options.sync_bootstrap_if_empty != 0);
            if !sync_token.is_empty() {
                sync_opts = sync_opts.with_auth_token(sync_token);
            }
            if !sync_client_name.is_empty() {
                sync_opts = sync_opts.with_client_name(sync_client_name);
            }
            if options.sync_long_poll_timeout_ms > 0 {
                sync_opts = sync_opts
                    .with_long_poll_timeout(Duration::from_millis(options.sync_long_poll_timeout_ms));
            }
            if options.sync_logical_mvcc_pull == 0 {
                sync_opts = sync_opts.with_logical_mvcc_pull(false);
            } else if options.sync_logical_mvcc_pull == 1 {
                sync_opts = sync_opts.with_logical_mvcc_pull(true);
            }
            turso_opts = turso_opts.with_sync_options(sync_opts);
        }
        #[cfg(not(feature = "sync"))]
        {
            return Err(SqlStatus::UnsupportedFeature);
        }
    }
    #[cfg(not(feature = "sync"))]
    let _ = (sync_token, sync_client_name);

    Ok((turso_opts, is_sync))
}

/// Convert C-ABI `SqlConnectOptions` into native `TursoConnectOptions` (MVCC, encryption, sync,
/// and all `TursoExperimentalFeature` flags).
fn build_turso_connect_options(
    options: &SqlConnectOptions,
) -> Result<(TursoConnectOptions, bool, bool), SqlStatus> {
    if (options.experimental_features_mask & !SQL_EXP_KNOWN_MASK) != 0 {
        return Err(SqlStatus::Config);
    }
    if !matches!(options.sync_logical_mvcc_pull, -1..=1) {
        return Err(SqlStatus::Config);
    }

    // SAFETY: caller guarantees `MojoSlice` pointers are valid for `len` bytes during `open`.
    let path_bytes = unsafe { options.url_or_path.as_bytes() }.ok_or(SqlStatus::Invalid)?;
    let path_str = core::str::from_utf8(path_bytes).map_err(|_| SqlStatus::Invalid)?;
    // SAFETY: validated non-null or empty slice.
    let sync_url_bytes = unsafe { options.sync_remote_url.as_bytes() }.ok_or(SqlStatus::Invalid)?;
    let sync_url = core::str::from_utf8(sync_url_bytes).map_err(|_| SqlStatus::Invalid)?;
    // SAFETY: validated non-null or empty slice.
    let sync_token_bytes =
        unsafe { options.sync_auth_token.as_bytes() }.ok_or(SqlStatus::Invalid)?;
    let sync_token = core::str::from_utf8(sync_token_bytes).map_err(|_| SqlStatus::Invalid)?;
    // SAFETY: validated non-null or empty slice.
    let enc_cipher_bytes =
        unsafe { options.encryption_cipher.as_bytes() }.ok_or(SqlStatus::Invalid)?;
    let enc_cipher = core::str::from_utf8(enc_cipher_bytes).map_err(|_| SqlStatus::Invalid)?;
    // SAFETY: validated non-null or empty slice.
    let enc_hexkey_bytes =
        unsafe { options.encryption_hexkey.as_bytes() }.ok_or(SqlStatus::Invalid)?;
    let enc_hexkey = core::str::from_utf8(enc_hexkey_bytes).map_err(|_| SqlStatus::Invalid)?;
    // SAFETY: validated non-null or empty slice.
    let sync_client_bytes =
        unsafe { options.sync_client_name.as_bytes() }.ok_or(SqlStatus::Invalid)?;
    let sync_client_name =
        core::str::from_utf8(sync_client_bytes).map_err(|_| SqlStatus::Invalid)?;

    let use_in_memory = options.in_memory != 0
        || path_str.is_empty()
        || path_str == ":memory:"
        || path_str == "turso::memory:";

    let mut turso_opts = if use_in_memory {
        TursoConnectOptions::new().in_memory(true)
    } else if let Some(trimmed) = path_str.strip_prefix("turso://") {
        TursoConnectOptions::new()
            .filename(trimmed)
            .create_if_missing(options.create_if_missing != 0)
    } else {
        TursoConnectOptions::new()
            .filename(path_str)
            .create_if_missing(options.create_if_missing != 0)
    };

    let is_read_only = options.read_only != 0;
    turso_opts = turso_opts
        .read_only(is_read_only)
        .statement_cache_capacity(
            usize::try_from(options.statement_cache_capacity).map_err(|_| SqlStatus::Config)?,
        )
        .busy_timeout(Duration::from_millis(u64::from(options.busy_timeout_ms)));

    if options.foreign_keys != 0 {
        turso_opts = turso_opts.pragma("foreign_keys", Some("ON".to_owned()));
    } else {
        turso_opts = turso_opts.pragma("foreign_keys", Some("OFF".to_owned()));
    }

    if options.mvcc != 0 {
        turso_opts = turso_opts.mvcc(true);
    }

    if !enc_cipher.is_empty() || !enc_hexkey.is_empty() {
        let enc = TursoEncryptionOptions::new(enc_cipher, enc_hexkey)
            .map_err(|_| SqlStatus::Config)?;
        turso_opts = turso_opts.encryption_options(enc);
    }

    let (turso_opts, is_sync) = apply_turso_experimental_and_sync_options(
        turso_opts,
        options,
        sync_url,
        sync_token,
        sync_client_name,
    )?;

    Ok((turso_opts, is_sync, is_read_only))
}

/// Decode one C-ABI `SqlParam` into a validated zero-copy `PreparedSqlBindingRef`.
fn decode_param(param: &SqlParam) -> Result<PreparedSqlBindingRef<'_>, SqlStatus> {
    match param.kind {
        SQL_PARAM_NULL => Ok(PreparedSqlBindingRef::Null),
        SQL_PARAM_INT64 => Ok(PreparedSqlBindingRef::Integer(param.i64_val)),
        SQL_PARAM_FLOAT64 => Ok(PreparedSqlBindingRef::Real(param.f64_val)),
        SQL_PARAM_TEXT => {
            // SAFETY: caller guarantees `param.bytes` is readable during FFI call.
            let raw = unsafe { param.bytes.as_bytes() }.ok_or(SqlStatus::Invalid)?;
            let text = core::str::from_utf8(raw).map_err(|_| SqlStatus::Binding)?;
            Ok(PreparedSqlBindingRef::Text(text))
        }
        SQL_PARAM_BLOB => {
            // SAFETY: caller guarantees `param.bytes` is readable during FFI call.
            let raw = unsafe { param.bytes.as_bytes() }.ok_or(SqlStatus::Invalid)?;
            Ok(PreparedSqlBindingRef::Blob(raw))
        }
        _ => Err(SqlStatus::Binding),
    }
}

/// Count unquoted `?` positional placeholders in `sql_text` (respecting quotes and SQL comments).
fn count_placeholders(sql_text: &str) -> Result<usize, SqlStatus> {
    let bytes = sql_text.as_bytes();
    let n = bytes.len();
    let mut i = 0usize;
    let mut count = 0usize;

    while i < n {
        let b = bytes.get(i).copied().ok_or(SqlStatus::Invalid)?;
        if b == b'\'' || b == b'"' {
            let quote = b;
            i += 1;
            while i < n {
                let c = bytes.get(i).copied().ok_or(SqlStatus::Invalid)?;
                if c == quote {
                    if bytes.get(i + 1).copied() == Some(quote) {
                        i += 2;
                        continue;
                    }
                    i += 1;
                    break;
                }
                i += 1;
            }
            continue;
        }
        if b == b'-' && bytes.get(i + 1).copied() == Some(b'-') {
            i += 2;
            while i < n && bytes.get(i).copied() != Some(b'\n') {
                i += 1;
            }
            continue;
        }
        if b == b'/' && bytes.get(i + 1).copied() == Some(b'*') {
            i += 2;
            while i + 1 < n {
                if bytes.get(i).copied() == Some(b'*') && bytes.get(i + 1).copied() == Some(b'/') {
                    i += 2;
                    break;
                }
                i += 1;
            }
            continue;
        }
        if b == b'?' {
            count = count.checked_add(1).ok_or(SqlStatus::Binding)?;
        }
        i += 1;
    }

    Ok(count)
}

/// Stage SQL text and C-ABI parameters into `PreparedSqlStatement` in `REGION_SQL_STATEMENTS`.
///
/// Supports arbitrary arity up to `capacities.statement_bindings` via
/// `sql! { prepared_statement; ... }` with ZERO heap fallback and ZERO magic arity caps.
///
/// # Errors
/// Returns `SqlStatus` on memory refusal, invalid SQL, placeholder/param count mismatch, or invalid UTF-8.
pub fn prepare_statement_in_pool(
    pool: &PreparedSqlStatementPool,
    sql_text: &str,
    params: &[SqlParam],
) -> Result<PreparedSqlStatement, SqlStatus> {
    if sql_text.trim().is_empty() || sql_text.contains('\0') {
        return Err(SqlStatus::Invalid);
    }

    if params.is_empty() {
        return sql! {
            prepared_statement;
            pool: pool,
            text(sql_text);
        }
        .map_err(SqlStatus::from_prepared_stmt_err);
    }

    let ph_count = count_placeholders(sql_text)?;
    if ph_count != params.len() {
        return Err(SqlStatus::Binding);
    }
    for param in params {
        let _ = decode_param(param)?;
    }

    let iter = params.iter().filter_map(|p| decode_param(p).ok());
    sql! {
        prepared_statement;
        pool: pool,
        text(sql_text);
        bindings(iter);
    }
    .map_err(SqlStatus::from_prepared_stmt_err)
}
