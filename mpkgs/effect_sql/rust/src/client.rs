//! Regional `SqlBridgeClient` wrapping untouched `crates/effect_sql::SqlClient` & `SqlKernel`.
//!
//! Prepares all 7 disjoint SQL partitions inside the consumer's dedicated `Region[SqlSegment]`,
//! shares an injected `SharedTokioHandle` (zero duplicate Tokio thread pools), enforces
//! `SqlClient::validate_native_memory` honesty, stages 0-, 1-, and 2-parameter statements
//! directly into `PreparedSqlStatement` via `sql! { prepared_statement; ... }` (with zero
//! `Mutex` and zero heap copies), drives standalone SQL operations and migrations through
//! `SqlClient` / `SqlMigrator` Effects on regional `RunFrames`, and exposes direct Rust
//! `&SqlKernel` / `&SqlClient` accessors for sibling Rust bridges (`effect_server_identity`,
//! `effect_server_web`).

use crate::abi::{
    SQL_PARAM_BLOB, SQL_PARAM_FLOAT64, SQL_PARAM_INT64, SQL_PARAM_NULL, SQL_PARAM_TEXT,
    SqlCapacities, SqlConnectOptions, SqlErrorMeta, SqlMemoryReport, SqlParam, SqlSegmentBudget,
    SqlStatus,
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
    Cancellation, Effect, EffectConstruction, EffectEnvironment, Exit, PreparedCleanupConfig,
    PreparedCleanupPool, PreparedPanicPool, effect, effect_future, effect_try_future, memory_vec,
};
use effect_sql::kernel::SqlKernel;
use effect_sql::sqlx::{TursoConnectOptions, TursoPool, TursoPoolOptions, TursoRow};
use effect_sql::{
    PreparedNativeRowsError, PreparedSqlBatchItem, PreparedSqlBatchPool, PreparedSqlRowLanes,
    PreparedSqlRowsPool, PreparedSqlSessionPool, PreparedSqlStatement, PreparedSqlStatementPool,
    SqlClient, SqlError, SqlStatement, sql,
};
use mojo_effect_bridge::abi::MojoAllocatorVTable;
use mojo_effect_bridge::allocator::{VTableDropGuard, regional_into_raw, regional_owner_in};
use mojo_effect_bridge::tokio_runtime::SharedTokioHandle;
use std::alloc::Layout;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

/// Maximum parameter count staged directly via `sql! { prepared_statement; ... }` without
/// wrapping a dynamic `SqlStatement` in `with_statement_slot` (`effect_using!`).
pub(crate) const MAX_DIRECT_PREPARED_PARAMS: usize = 2;

/// Lightweight Effect environment forwarding host cancellation from `SharedTokioHandle`.
#[derive(EffectEnvironment)]
#[effect_environment(cancellation = cancellation)]
pub struct SqlEffectEnv {
    /// Cooperative host cancellation token shared from `SharedTokioHandle`.
    cancellation: Cancellation,
}

impl SqlEffectEnv {
    /// Wrap the host cooperative `Cancellation` token for SQL `Effect` execution.
    #[must_use]
    pub const fn new(cancellation: Cancellation) -> Self {
        Self { cancellation }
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

/// Move-only staged SQL statement backed by `REGION_SQL_STATEMENTS` (ZERO `Mutex`).
///
/// - `Prepared`: 0-, 1-, and 2-parameter statements bound directly into
///   `PreparedSqlStatement` via `sql! { prepared_statement; ... }` (zero heap allocs).
/// - `Dynamic`: `>= 3` runtime-typed C-ABI parameters where untouched `sql! { prepared_statement; ... }`
///   cannot loop over dynamic `SqlParam` discriminants under `-F manual-dsl-construction`,
///   retaining the compiled `SqlStatement` alongside its admitted `REGION_SQL_STATEMENTS` slot.
pub enum StagedSqlStatement {
    /// 0-, 1-, or 2-parameter statement stored directly in `REGION_SQL_STATEMENTS`.
    Prepared(PreparedSqlStatement),
    /// Dynamic `>= 3`-parameter statement retaining its admitted `REGION_SQL_STATEMENTS` slot.
    Dynamic {
        /// Compiled parameterized SQL statement.
        statement: SqlStatement,
        /// Admitted statement slot keeping `REGION_SQL_STATEMENTS` capacity enforced.
        slot: PreparedSqlStatement,
    },
}

impl StagedSqlStatement {
    /// Materialize into an owned `(SqlStatement, Option<PreparedSqlStatement>)` retaining the
    /// prepared statement slot in `REGION_SQL_STATEMENTS` until dropped.
    ///
    /// # Errors
    /// Propagates `SqlError` if materializing a `PreparedSqlStatement` fails.
    #[allow(clippy::result_large_err)]
    pub fn into_materialized(
        self,
    ) -> Result<(SqlStatement, Option<PreparedSqlStatement>), SqlError> {
        match self {
            Self::Prepared(prepared) => {
                let stmt = prepared.materialize()?;
                Ok((stmt, Some(prepared)))
            }
            Self::Dynamic { statement, slot } => Ok((statement, Some(slot))),
        }
    }
}

/// Move-only regional vector of `StagedSqlStatement`s in `REGION_SQL_BATCHES` that drains
/// cleanly on drop before returning its `SlotLease` to the pool (ZERO `Mutex`).
pub struct RegionalBatchVec {
    vec: SlotLease<'static, Vec<StagedSqlStatement, RegionAllocator<'static>>>,
    limit: usize,
    reversed: bool,
}

impl RegionalBatchVec {
    /// Wrap a checked-out regional vector lease with its explicit consumer statement cap.
    #[must_use]
    pub const fn new(
        vec: SlotLease<'static, Vec<StagedSqlStatement, RegionAllocator<'static>>>,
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
    pub fn try_push(&mut self, stmt: StagedSqlStatement) -> Result<(), MemoryError> {
        if self.vec.len() >= self.limit || self.vec.len() >= self.vec.capacity() {
            return Err(MemoryError::NoSlot);
        }
        self.vec.push(stmt);
        Ok(())
    }

    /// Pop the next statement in FIFO order in O(1) amortized time.
    pub fn pop_front(&mut self) -> Option<StagedSqlStatement> {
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
    /// Shared Effect environment forwarding host cooperative cancellation.
    pub effect_env: Arc<SqlEffectEnv>,
    /// Regional pool for prepared SQL statements in `REGION_SQL_STATEMENTS`.
    pub statements: Arc<PreparedSqlStatementPool>,
    /// Regional pool for prepared SQL batches in `REGION_SQL_BATCHES`.
    pub batches: Arc<PreparedSqlBatchPool>,
    /// Regional pool for atomic batch result outputs in `REGION_SQL_BATCHES`.
    pub batch_results: Arc<PreparedSqlRowsPool<PreparedSqlBatchItem<()>>>,
    /// Regional batch vectors for in-session batches (where untouched `PreparedSqlBatch::take_first`
    /// and `SqlTransaction::from_native` are `pub(crate)`) and dynamic `>= 3`-param / `> 8`-stmt batches.
    pub fallback_batches: SlotPool<'static, Vec<StagedSqlStatement, RegionAllocator<'static>>>,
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

    /// Stage SQL text with `?` positional placeholders and typed C-ABI params into
    /// `REGION_SQL_STATEMENTS` via `sql! { prepared_statement; ... }`.
    ///
    /// # Errors
    /// Returns `SqlStatus` on memory refusal, invalid SQL, placeholder mismatch, or invalid UTF-8.
    pub fn prepare_statement(
        &self,
        sql_text: &str,
        params: &[SqlParam],
    ) -> Result<StagedSqlStatement, SqlStatus> {
        prepare_statement_in_pool(&self.statements, &self.capacities, sql_text, params)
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
    /// Regional atomic batch result-row pool in `REGION_SQL_BATCHES`.
    batch_results: Arc<PreparedSqlRowsPool<PreparedSqlBatchItem<()>>>,
    /// Regional batch-vector fallback slot pool in `REGION_SQL_BATCHES`.
    fallback_batches: SlotPool<'static, Vec<StagedSqlStatement, RegionAllocator<'static>>>,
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
    let batch_results: Arc<PreparedSqlRowsPool<PreparedSqlBatchItem<()>>> = Arc::new(
        sql! {
            prepared_rows;
            memory: memory,
            region: REGION_SQL_BATCHES,
            capacity: batch_res_cap,
        }
        .map_err(mem_err_meta)?,
    );
    let fallback_batches = memory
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
        fallback_batches,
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
    /// Validates `budget` against exact upfront `compute_sql_demand(&capacities)`, enforces
    /// `SqlClient::validate_native_memory` honesty, prepares all 7 disjoint SQL partitions and
    /// regional `RunFrames`, connects Turso on the injected `SharedTokioHandle` using `RunFrames`,
    /// and constructs `SqlClient` ONCE via `sql! { client; ... }`.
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

        // 3. Build explicit TursoConnectOptions (zero silent defaults).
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
        let effect_env = Arc::new(SqlEffectEnv::new(host_cancel));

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
                fallback_batches: pools.fallback_batches,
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

    /// Borrow the untouched `effect_sql::kernel::SqlKernel` directly (zero FFI hop for
    /// `mpkgs/effect_server_identity` and `mpkgs/effect_server_web`).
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

/// Convert C-ABI `SqlConnectOptions` into untouched `TursoConnectOptions`.
fn build_turso_connect_options(
    options: &SqlConnectOptions,
) -> Result<(TursoConnectOptions, bool, bool), SqlStatus> {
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

    if options.experimental_fts != 0 {
        #[cfg(feature = "fts")]
        {
            turso_opts = turso_opts.experimental_feature(
                effect_sql::sqlx::TursoExperimentalFeature::IndexMethod,
                true,
            );
        }
        #[cfg(not(feature = "fts"))]
        {
            return Err(SqlStatus::UnsupportedFeature);
        }
    }

    let is_sync = !sync_url.is_empty();
    if is_sync {
        #[cfg(feature = "sync")]
        {
            let mut sync_opts = effect_sql::sqlx::TursoSyncOptions::new(sync_url);
            if !sync_token.is_empty() {
                sync_opts = sync_opts.with_auth_token(sync_token);
            }
            turso_opts = turso_opts.with_sync_options(sync_opts);
        }
        #[cfg(not(feature = "sync"))]
        {
            return Err(SqlStatus::UnsupportedFeature);
        }
    }
    #[cfg(not(feature = "sync"))]
    let _ = sync_token;

    Ok((turso_opts, is_sync, is_read_only))
}

/// Borrowed validated C-ABI parameter view avoiding any heap copy during statement staging.
#[derive(Clone, Copy)]
enum BorrowedParam<'a> {
    Null,
    Int64(i64),
    Float64(f64),
    Text(&'a str),
    Blob(&'a [u8]),
}

/// Decode one C-ABI `SqlParam` into a validated zero-copy `BorrowedParam`.
fn decode_param(param: &SqlParam) -> Result<BorrowedParam<'_>, SqlStatus> {
    match param.kind {
        SQL_PARAM_NULL => Ok(BorrowedParam::Null),
        SQL_PARAM_INT64 => Ok(BorrowedParam::Int64(param.i64_val)),
        SQL_PARAM_FLOAT64 => Ok(BorrowedParam::Float64(param.f64_val)),
        SQL_PARAM_TEXT => {
            // SAFETY: caller guarantees `param.bytes` is readable during FFI call.
            let raw = unsafe { param.bytes.as_bytes() }.ok_or(SqlStatus::Invalid)?;
            let text = core::str::from_utf8(raw).map_err(|_| SqlStatus::Binding)?;
            Ok(BorrowedParam::Text(text))
        }
        SQL_PARAM_BLOB => {
            // SAFETY: caller guarantees `param.bytes` is readable during FFI call.
            let raw = unsafe { param.bytes.as_bytes() }.ok_or(SqlStatus::Invalid)?;
            Ok(BorrowedParam::Blob(raw))
        }
        _ => Err(SqlStatus::Binding),
    }
}

/// Scan unquoted `?` placeholder offsets in `sql_text` (respecting quotes and SQL comments).
fn find_first_two_placeholders(sql_text: &str) -> Result<(usize, [usize; 2]), SqlStatus> {
    let bytes = sql_text.as_bytes();
    let n = bytes.len();
    let mut i = 0usize;
    let mut count = 0usize;
    let mut offsets = [0usize; 2];

    while i < n {
        let b = bytes.get(i).copied().ok_or(SqlStatus::Invalid)?;
        if b == b'\'' || b == b'"' {
            let quote = b;
            i += 1;
            while i < n {
                let c = bytes.get(i).copied().ok_or(SqlStatus::Invalid)?;
                if c == quote {
                    if i + 1 < n && bytes.get(i + 1).copied() == Some(quote) {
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
        if b == b'-' && i + 1 < n && bytes.get(i + 1).copied() == Some(b'-') {
            i += 2;
            while i < n && bytes.get(i).copied() != Some(b'\n') {
                i += 1;
            }
            continue;
        }
        if b == b'/' && i + 1 < n && bytes.get(i + 1).copied() == Some(b'*') {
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
            if let Some(slot) = offsets.get_mut(count) {
                *slot = i;
            }
            count += 1;
            i += 1;
            continue;
        }
        i += 1;
    }

    Ok((count, offsets))
}

/// Bind a 1-parameter SQL statement directly into `PreparedSqlStatement` via `sql! { prepared_statement; ... }`.
#[inline(never)]
fn prepare_one_param(
    pool: &PreparedSqlStatementPool,
    s0: &str,
    p0: BorrowedParam<'_>,
    s1: &str,
) -> Result<PreparedSqlStatement, SqlStatus> {
    let res = match p0 {
        BorrowedParam::Null => sql! { prepared_statement; pool: pool, text(s0); null(); text(s1); },
        BorrowedParam::Int64(v) => {
            sql! { prepared_statement; pool: pool, text(s0); integer(v); text(s1); }
        }
        BorrowedParam::Float64(v) => {
            sql! { prepared_statement; pool: pool, text(s0); real(v); text(s1); }
        }
        BorrowedParam::Text(t) => {
            sql! { prepared_statement; pool: pool, text(s0); text_param(t); text(s1); }
        }
        BorrowedParam::Blob(b) => {
            sql! { prepared_statement; pool: pool, text(s0); blob(b); text(s1); }
        }
    };
    res.map_err(SqlStatus::from_prepared_stmt_err)
}

/// Dispatch the second typed parameter of a 2-parameter `sql! { prepared_statement; ... }` call.
macro_rules! prepare_two_param_second {
    ($pool:expr, $s0:expr, $p0_op:ident $(($p0_val:expr))?, $s1:expr, $p1:expr, $s2:expr) => {
        match $p1 {
            BorrowedParam::Null => {
                sql! { prepared_statement; pool: $pool, text($s0); $p0_op($($p0_val)?); text($s1); null(); text($s2); }
            }
            BorrowedParam::Int64(v1) => {
                sql! { prepared_statement; pool: $pool, text($s0); $p0_op($($p0_val)?); text($s1); integer(v1); text($s2); }
            }
            BorrowedParam::Float64(v1) => {
                sql! { prepared_statement; pool: $pool, text($s0); $p0_op($($p0_val)?); text($s1); real(v1); text($s2); }
            }
            BorrowedParam::Text(t1) => {
                sql! { prepared_statement; pool: $pool, text($s0); $p0_op($($p0_val)?); text($s1); text_param(t1); text($s2); }
            }
            BorrowedParam::Blob(b1) => {
                sql! { prepared_statement; pool: $pool, text($s0); $p0_op($($p0_val)?); text($s1); blob(b1); text($s2); }
            }
        }
        .map_err(SqlStatus::from_prepared_stmt_err)
    };
}

/// Bind a 2-parameter statement whose first parameter is SQL `NULL`.
#[inline(never)]
fn prepare_two_params_null(
    pool: &PreparedSqlStatementPool,
    s0: &str,
    s1: &str,
    p1: BorrowedParam<'_>,
    s2: &str,
) -> Result<PreparedSqlStatement, SqlStatus> {
    prepare_two_param_second!(pool, s0, null, s1, p1, s2)
}

/// Bind a 2-parameter statement whose first parameter is `i64`.
#[inline(never)]
fn prepare_two_params_int64(
    pool: &PreparedSqlStatementPool,
    s0: &str,
    v0: i64,
    s1: &str,
    p1: BorrowedParam<'_>,
    s2: &str,
) -> Result<PreparedSqlStatement, SqlStatus> {
    prepare_two_param_second!(pool, s0, integer(v0), s1, p1, s2)
}

/// Bind a 2-parameter statement whose first parameter is `f64`.
#[inline(never)]
fn prepare_two_params_float64(
    pool: &PreparedSqlStatementPool,
    s0: &str,
    v0: f64,
    s1: &str,
    p1: BorrowedParam<'_>,
    s2: &str,
) -> Result<PreparedSqlStatement, SqlStatus> {
    prepare_two_param_second!(pool, s0, real(v0), s1, p1, s2)
}

/// Bind a 2-parameter statement whose first parameter is UTF-8 `TEXT`.
#[inline(never)]
fn prepare_two_params_text(
    pool: &PreparedSqlStatementPool,
    s0: &str,
    t0: &str,
    s1: &str,
    p1: BorrowedParam<'_>,
    s2: &str,
) -> Result<PreparedSqlStatement, SqlStatus> {
    prepare_two_param_second!(pool, s0, text_param(t0), s1, p1, s2)
}

/// Bind a 2-parameter statement whose first parameter is `BLOB`.
#[inline(never)]
fn prepare_two_params_blob(
    pool: &PreparedSqlStatementPool,
    s0: &str,
    b0: &[u8],
    s1: &str,
    p1: BorrowedParam<'_>,
    s2: &str,
) -> Result<PreparedSqlStatement, SqlStatus> {
    prepare_two_param_second!(pool, s0, blob(b0), s1, p1, s2)
}

/// Bind a 2-parameter SQL statement directly into `PreparedSqlStatement` via `sql! { prepared_statement; ... }`.
#[inline(never)]
fn prepare_two_params(
    pool: &PreparedSqlStatementPool,
    s0: &str,
    p0: BorrowedParam<'_>,
    s1: &str,
    p1: BorrowedParam<'_>,
    s2: &str,
) -> Result<PreparedSqlStatement, SqlStatus> {
    match p0 {
        BorrowedParam::Null => prepare_two_params_null(pool, s0, s1, p1, s2),
        BorrowedParam::Int64(v0) => prepare_two_params_int64(pool, s0, v0, s1, p1, s2),
        BorrowedParam::Float64(v0) => prepare_two_params_float64(pool, s0, v0, s1, p1, s2),
        BorrowedParam::Text(t0) => prepare_two_params_text(pool, s0, t0, s1, p1, s2),
        BorrowedParam::Blob(b0) => prepare_two_params_blob(pool, s0, b0, s1, p1, s2),
    }
}

/// Stage SQL text and C-ABI parameters into `REGION_SQL_STATEMENTS` (ZERO `Mutex`).
///
/// - 0, 1, and 2 parameters bind **directly** into `PreparedSqlStatement` via
///   `sql! { prepared_statement; ... }` with zero heap copies.
/// - `>= 3` runtime-typed C-ABI parameters reserve a `PreparedSqlStatement` slot in
///   `REGION_SQL_STATEMENTS` and compile typed bindings via `sql! { fragment(...); text(...); param(...); }`.
///
/// # Errors
/// Returns `SqlStatus` on memory refusal, invalid SQL, placeholder/param count mismatch, or invalid UTF-8.
pub fn prepare_statement_in_pool(
    pool: &PreparedSqlStatementPool,
    capacities: &SqlCapacities,
    sql_text: &str,
    params: &[SqlParam],
) -> Result<StagedSqlStatement, SqlStatus> {
    if sql_text.trim().is_empty() || sql_text.contains('\0') {
        return Err(SqlStatus::Invalid);
    }

    // Fast path 1: 0 parameters -> pure `PreparedSqlStatement` (zero heap copies).
    if params.is_empty() {
        let prepared = sql! {
            prepared_statement;
            pool: pool,
            text(sql_text);
        }
        .map_err(SqlStatus::from_prepared_stmt_err)?;
        return Ok(StagedSqlStatement::Prepared(prepared));
    }

    // Fast path 2 & 3: 1 or 2 parameters -> direct typed `sql! { prepared_statement; ... }`
    // with zero heap `String`/`Vec<u8>` allocations.
    if params.len() <= MAX_DIRECT_PREPARED_PARAMS {
        let (ph_count, offsets) = find_first_two_placeholders(sql_text)?;
        if ph_count != params.len() {
            return Err(SqlStatus::Binding);
        }
        let [pos0, pos1] = offsets;
        if let [p0_raw] = params {
            let p0 = decode_param(p0_raw)?;
            let s0 = sql_text.get(..pos0).ok_or(SqlStatus::Invalid)?;
            let s1 = sql_text.get(pos0 + 1..).ok_or(SqlStatus::Invalid)?;
            return prepare_one_param(pool, s0, p0, s1).map(StagedSqlStatement::Prepared);
        }
        if let [p0_raw, p1_raw] = params {
            let p0 = decode_param(p0_raw)?;
            let p1 = decode_param(p1_raw)?;
            let s0 = sql_text.get(..pos0).ok_or(SqlStatus::Invalid)?;
            let s1 = sql_text.get(pos0 + 1..pos1).ok_or(SqlStatus::Invalid)?;
            let s2 = sql_text.get(pos1 + 1..).ok_or(SqlStatus::Invalid)?;
            return prepare_two_params(pool, s0, p0, s1, p1, s2).map(StagedSqlStatement::Prepared);
        }
    }

    prepare_dynamic_statement(pool, capacities, sql_text, params)
}

/// Stage `>= 3` runtime-typed C-ABI parameters while enforcing exact `statement_bindings` and
/// `statement_binding_bytes` caps and retaining an admitted `REGION_SQL_STATEMENTS` slot.
fn prepare_dynamic_statement(
    pool: &PreparedSqlStatementPool,
    capacities: &SqlCapacities,
    sql_text: &str,
    params: &[SqlParam],
) -> Result<StagedSqlStatement, SqlStatus> {
    let max_bindings =
        usize::try_from(capacities.statement_bindings).map_err(|_| SqlStatus::MemoryTooLarge)?;
    if params.len() > max_bindings {
        return Err(SqlStatus::MemoryNoSlot);
    }
    let max_binding_bytes = usize::try_from(capacities.statement_binding_bytes)
        .map_err(|_| SqlStatus::MemoryTooLarge)?;
    let mut total_binding_bytes = 0usize;
    for p in params {
        if matches!(p.kind, SQL_PARAM_TEXT | SQL_PARAM_BLOB) {
            total_binding_bytes = total_binding_bytes
                .checked_add(p.bytes.len)
                .ok_or(SqlStatus::MemoryTooLarge)?;
            if total_binding_bytes > max_binding_bytes {
                return Err(SqlStatus::MemoryTooLarge);
            }
        }
    }

    let slot = sql! {
        prepared_statement;
        pool: pool,
        text(sql_text);
    }
    .map_err(SqlStatus::from_prepared_stmt_err)?;

    let bytes = sql_text.as_bytes();
    let n = bytes.len();
    let mut i = 0usize;
    let mut seg_start = 0usize;
    let mut param_idx = 0usize;
    let mut acc: Option<SqlStatement> = None;

    while i < n {
        let b = bytes.get(i).copied().ok_or(SqlStatus::Invalid)?;
        if b == b'\'' || b == b'"' {
            i = skip_quoted_literal(bytes, i, b)?;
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
            i = skip_block_comment(bytes, i);
            continue;
        }
        if b == b'?' {
            let seg = sql_text.get(seg_start..i).ok_or(SqlStatus::Invalid)?;
            let param = params.get(param_idx).ok_or(SqlStatus::Binding)?;
            param_idx += 1;
            acc = Some(append_seg_and_param(acc, seg, param)?);
            i += 1;
            seg_start = i;
            continue;
        }
        i += 1;
    }

    if param_idx != params.len() {
        return Err(SqlStatus::Binding);
    }

    let rem = sql_text.get(seg_start..n).ok_or(SqlStatus::Invalid)?;
    let statement = match (acc, rem.is_empty()) {
        (Some(prev), true) => prev,
        (Some(prev), false) => sql! {
            fragment(prev);
            text(rem);
        }
        .map_err(|err| SqlStatus::classify_sql_error(&err).status)?,
        (None, _) => sql! {
            text(rem);
        }
        .map_err(|err| SqlStatus::classify_sql_error(&err).status)?,
    };

    Ok(StagedSqlStatement::Dynamic { statement, slot })
}

/// Advance past a SQL single- or double-quoted literal starting at `start`.
fn skip_quoted_literal(bytes: &[u8], start: usize, quote: u8) -> Result<usize, SqlStatus> {
    let n = bytes.len();
    let mut i = start + 1;
    while i < n {
        let c = bytes.get(i).copied().ok_or(SqlStatus::Invalid)?;
        if c == quote {
            if bytes.get(i + 1).copied() == Some(quote) {
                i += 2;
                continue;
            }
            return Ok(i + 1);
        }
        i += 1;
    }
    Ok(i)
}

/// Advance past a SQL `/* ... */` block comment starting at `start`.
fn skip_block_comment(bytes: &[u8], start: usize) -> usize {
    let n = bytes.len();
    let mut i = start + 2;
    while i + 1 < n {
        if bytes.get(i).copied() == Some(b'*') && bytes.get(i + 1).copied() == Some(b'/') {
            return i + 2;
        }
        i += 1;
    }
    i
}

/// Append one literal SQL segment and one typed C-ABI parameter onto a dynamic `SqlStatement`.
#[allow(clippy::option_if_let_else)]
fn append_seg_and_param(
    acc: Option<SqlStatement>,
    seg: &str,
    param: &SqlParam,
) -> Result<SqlStatement, SqlStatus> {
    let map_err = |err: SqlError| SqlStatus::classify_sql_error(&err).status;
    match decode_param(param)? {
        BorrowedParam::Null => match acc {
            None => sql! { text(seg); param(None::<i64>); },
            Some(prev) => sql! { fragment(prev); text(seg); param(None::<i64>); },
        }
        .map_err(map_err),
        BorrowedParam::Int64(v) => match acc {
            None => sql! { text(seg); param(v); },
            Some(prev) => sql! { fragment(prev); text(seg); param(v); },
        }
        .map_err(map_err),
        BorrowedParam::Float64(v) => match acc {
            None => sql! { text(seg); param(v); },
            Some(prev) => sql! { fragment(prev); text(seg); param(v); },
        }
        .map_err(map_err),
        BorrowedParam::Text(t) => {
            let owned = t.to_owned();
            match acc {
                None => sql! { text(seg); param(owned); },
                Some(prev) => sql! { fragment(prev); text(seg); param(owned); },
            }
            .map_err(map_err)
        }
        BorrowedParam::Blob(b) => {
            let owned = b.to_vec();
            match acc {
                None => sql! { text(seg); param(owned); },
                Some(prev) => sql! { fragment(prev); text(seg); param(owned); },
            }
            .map_err(map_err)
        }
    }
}
