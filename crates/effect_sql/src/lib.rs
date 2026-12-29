//! Composable SQL Effects over this workspace's native `SQLx`/Turso provider.
//!
//! `SqlClient` is inert shared configuration. Each lazy operation obtains a fresh
//! pool lease; transactions/savepoints retain one exclusive owner through ordered
//! cleanup. Native Identity stores call `SqlKernel` directly with operation-owned
//! transactions. Tokio is the local provider's reactor, selected by the application;
//! this crate creates no runtime and core Effect remains provider-neutral.
//!
//! Start with [`SqlClient::query`] for decoded reads and prepare its staging,
//! output, and diagnostic backing with [`PreparedSqlQueryMemory::prepare`].
//! Use [`SqlClient::query_into_rows_atomic`] for a bounded read in a
//! transaction, or [`SqlClient::transaction`] to compose operations on a
//! shared [`SqlTransaction`].
//! The `cafe_orders` example prepares memory at startup and uses both a
//! transaction and bounded reads. Run it with
//! `DATABASE_URL=turso::memory: cargo +1.100.0 run -p effect-sql --features turso,macros --example cafe_orders`.
//!
//! Construct moved statements inside an Effect body, or supply a fresh statement
//! factory to reusable client operations. `Sql::execute/query/first` and explicit
//! `*_once` APIs and owned `StatementSource` inputs transfer a payload once; a second execution reports consumption
//! rather than cloning business data. `SQLx`'s checked macros/offline metadata remain
//! available through the re-exported native facade. Dynamic DSL statements retain
//! typed binding/identifier validation and native SQL execution diagnostics.
//!
//! SQL text, parameters, credentials and connection strings are excluded from
//! completion observations. Rich error diagnostics are for trusted callers and
//! should be mapped to application-safe errors at HTTP/log boundaries.
//!
//! `PreparedSqlRowsPool<A>` provides finite inline result slots, independent
//! of the native driver's row/value allocations and any pointees owned by `A`.
//! Given an existing prepared memory and region, configure it explicitly:
//!
//! ```ignore
//! let capacity = effect_sql::PreparedSqlRowsCapacity { outputs: 4, rows_per_output: 32 };
//! let bytes = capacity.demand::<MyRow>()?;
//! let rows: effect_sql::PreparedSqlRowsPool<MyRow> = effect_sql::sql! {
//!     prepared_rows; memory: memory, region: region, capacity: capacity,
//! }?;
//! let mut output = rows.reserve()?;
//! output.try_push(my_row).map_err(|row| /* retain or handle row */ row)?;
//! let owned = output.finish();
//! for row in owned.iter() { /* use row */ }
//! ```
//! Demand excludes allocator rounding/overhead and any caller-owned outer `Arc`.
//! This storage alone does not prepare query, decoder or native driver backing.
//! Row programs require explicit startup storage:
//! `row! { capacity(memory, region, simultaneous_runs, execution); /* body */ }` returns
//! `Result<RowDecoder<_, _>, MemoryError>`. The concrete pending future, driver,
//! completion slot and retained owner are admitted before the factory runs;
//! exhausted run capacity produces `RowError::Memory(NoSlot)`. Derived
//! `row_decoder(&memory, region, simultaneous_runs, &execution)` has the same contract.
//! `execution` is an explicit `PreparedScopedExecution<RowError>` prepared from
//! the caller's scope pool and independent run-frame pools; run slots do not
//! choose finalizer or cleanup limits. Retain decoders through checked `try_clone()`.
//! Regional resource rows accept ordinary `ResourceBinding` and preserve its
//! checked `ResourceValue` output. `binding_future; storage: ...` admits the
//! concrete cleanup future and release controls before acquisition. Prepared
//! binding companions retain their separate prepared-value output contract.
//! Program decoding retains its native row in a checked regional frame and uses
//! the caller-supplied `PreparedScopedExecution` for scope and interpreter frames.
//! Borrowed projections run through the current context without a row-owner
//! allocation. Codec internals, owned column names and returned-value pointees
//! remain separate from decoder carrier storage.
//! Captured borrowed projections use `row! { project: callback, memory: memory,
//! region: region, }` and one checked regional owner. Noncapturing projections
//! use a function pointer and need no dynamic descriptor storage.
//! A `RowDecoder::pure` (including `row! { project: ... }`) also exposes its
//! original synchronous borrowed projection through `decode_ref`; effectful
//! row programs do not acquire that witness. The caller owns panic/context
//! handling, and both native input-row backing and returned-value pointees
//! remain separate from prepared output slots.
//!
//! `query_into_rows_atomic` explicitly selects a transaction for `SqlClient`,
//! or a savepoint for `SqlTransaction`. It admits the output before invoking
//! the statement factory, requires a genuine borrowed decoder, and checks one
//! further native row after the output fills to distinguish EOF from overflow.
//! The cursor is dropped before transaction settlement. For example, given an
//! `Arc<PreparedSqlRowsPool<MyRow>>` and a pure `RowDecoder`:
//!
//! ```ignore
//! let query = effect_sql::sql! {
//!     atomic_query; client: client, statement: make_statement,
//!     decoder: decoder, rows: rows,
//! };
//! // Run `query` in the application's existing Effect environment.
//! ```
//! Projection callbacks run in row order and may have external side effects;
//! those effects and transaction-control SQL are governed by the existing
//! transaction contract. Native VM, parser, row, argument and returned-value
//! pointee allocations are not bounded by the prepared output vector.
//!
//! A genuine environment-aware projection can retain a fixed buffer from the
//! selected `R`. Given a startup-prepared pool of buffer slots:
//!
//! ```ignore
//! use effect_sql::sqlx::Row;
//! struct Services {
//!     names: effect::memory::SlotPool<'static, effect::memory::Buffer<'static>>,
//! }
//! let decoder = effect_sql::row! {
//!     project_with_env: |row: &effect_sql::sqlx::TursoRow, env: &Services| {
//!         let name: &str = row.try_get(0).map_err(|source| effect_sql::RowError::Native {
//!             column: effect_sql::ColumnKey::Ordinal(0), source,
//!         })?;
//!         let mut bytes = env.names.checkout().map_err(effect_sql::RowError::Memory)?;
//!         bytes.clear();
//!         bytes.extend_from_slice(name.as_bytes()).map_err(effect_sql::RowError::Memory)?;
//!         Ok(bytes)
//!     },
//! };
//! ```
//! The result owns that region-backed slot. The native input row, startup
//! service/control metadata and any caller-owned `Arc` remain separate.

extern crate self as effect_sql;

#[cfg(feature = "sync")]
use zstd as _;

/// Typed callback blocks using this facade's existing Effect dependency.
pub use effect::{
    EffectEnvironment, codec, effect_all, effect_all_concurrent, effect_blocking, effect_cpu,
    effect_die, effect_fail, effect_finalizer, effect_for_each, effect_for_each_concurrent,
    effect_from_option, effect_from_result, effect_future, effect_map, effect_map_error,
    effect_on_interrupt, effect_permit, effect_provide_some, effect_provided, effect_race,
    effect_recover, effect_ref, effect_repeat, effect_resource, effect_retry, effect_sandbox,
    effect_schema_parse, effect_scope, effect_scope_acquire, effect_socket, effect_stream_for_each,
    effect_sync, effect_timeout, effect_try_blocking, effect_try_cpu, effect_try_future,
    effect_try_sync, effect_uninterruptible, effect_using, effect_with_layer, layer, pool,
    request_resolver, schedule, sink, weak_cache,
};

#[cfg(feature = "turso")]
/// Checked partition-byte and layout math shared by prepared SQL demand calculators.
pub(crate) mod demand_math {
    use effect::memory::{Bytes, FramePool, MemoryError, RegionAllocator, SlotPool};
    use std::alloc::Layout;

    /// Exact worst-case partition bytes for one allocation placed sequentially in a shared region.
    ///
    /// Delegates to [`RegionAllocator::fresh_partition_capacity`] and adds only the mathematical
    /// worst-case alignment slack when `layout.align() > align_of::<usize>()`.
    pub fn sequential_partition_bytes(layout: Layout) -> Result<Bytes, MemoryError> {
        if layout.size() == 0 {
            return Ok(Bytes::new(0));
        }
        let base = RegionAllocator::fresh_partition_capacity(layout)?;
        let slack = layout.align().saturating_sub(std::mem::align_of::<usize>());
        base.checked_add(Bytes::new(slack))
    }

    /// Exact partition bytes for one `SlotPool<'static, T>` slab with `count` slots.
    pub fn slot_pool_partition_bytes<T>(count: usize) -> Result<Bytes, MemoryError> {
        let storage = SlotPool::<T>::storage_bytes(count)?;
        let align = std::mem::align_of::<T>().max(std::mem::align_of::<usize>());
        let layout = Layout::from_size_align(storage.get(), align)
            .map_err(|_| MemoryError::InvalidLayout)?;
        sequential_partition_bytes(layout)
    }

    /// Exact partition bytes for one `FramePool<'static>` of `count` frames of `layout`.
    pub fn frame_pool_partition_bytes(count: usize, layout: Layout) -> Result<Bytes, MemoryError> {
        // `FramePool::storage_bytes(count, Layout::new::<()>())` yields the exact `SlotPool<Cell>` slab bytes.
        let cells_bytes = FramePool::storage_bytes(count, Layout::new::<()>())?;
        let cells_layout =
            Layout::from_size_align(cells_bytes.get(), std::mem::align_of::<usize>())
                .map_err(|_| MemoryError::InvalidLayout)?;
        let cells_part = sequential_partition_bytes(cells_layout)?;
        let frames_part = sequential_partition_bytes(layout)?.checked_mul(count)?;
        cells_part.checked_add(frames_part)
    }

    /// Smallest padded `Layout` accommodating either `a` or `b`.
    pub fn max_layout(a: Layout, b: Layout) -> Result<Layout, MemoryError> {
        let size = a.size().max(b.size());
        let align = a.align().max(b.align());
        Layout::from_size_align(size, align)
            .map(|layout| layout.pad_to_align())
            .map_err(|_| MemoryError::InvalidLayout)
    }

    /// Exact recipe-pool `Layout` reserved by `Effect::from_exit_future_with_context_with_storage`
    /// for a contextual future factory `F` and error type `E`.
    #[must_use]
    pub const fn context_future_recipe_layout<F, E>(_: &F) -> Layout {
        Layout::new::<(F, fn(MemoryError) -> E)>()
    }

    /// Named trait alias allowing shared contextual future factory builders to return an opaque
    /// `Fn(Arc<R>, NativeContext) -> Future` accepted by both `effect_future!` and
    /// `Effect::stored_exit_future_with_context_layouts`.
    pub trait ContextFutureFactory<A, E, R>:
        Fn(std::sync::Arc<R>, effect::NativeContext) -> Self::Future + Send + Sync + 'static
    {
        /// Concrete future returned on each invocation.
        type Future: std::future::Future<Output = effect::Exit<A, E>> + Send + 'static;
    }

    impl<A, E, R, F, P> ContextFutureFactory<A, E, R> for F
    where
        F: Fn(std::sync::Arc<R>, effect::NativeContext) -> P + Send + Sync + 'static,
        P: std::future::Future<Output = effect::Exit<A, E>> + Send + 'static,
    {
        type Future = P;
    }
}

#[cfg(feature = "turso")]
/// Exact recipe-pool frame count and uniform frame layout required to construct one SQL `Effect`.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct PreparedSqlRecipeDemand {
    /// Exact number of recipe frames reserved simultaneously while the constructed `Effect` is live.
    pub frame_count: usize,
    /// Smallest uniform `Layout` accommodating every recipe frame reserved by this operation.
    pub frame_layout: std::alloc::Layout,
}

#[cfg(feature = "turso")]
impl PreparedSqlRecipeDemand {
    /// Construct a checked recipe demand from exact frame count and uniform layout.
    #[must_use]
    pub const fn new(frame_count: usize, frame_layout: std::alloc::Layout) -> Self {
        Self {
            frame_count,
            frame_layout,
        }
    }

    /// Combine two recipe demands into the larger frame count and smallest uniform layout covering either.
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if the combined layout overflows.
    pub fn union(self, other: Self) -> Result<Self, effect::memory::MemoryError> {
        Ok(Self {
            frame_count: self.frame_count.max(other.frame_count),
            frame_layout: demand_math::max_layout(self.frame_layout, other.frame_layout)?,
        })
    }

    /// Exact recipe-pool storage bytes for `instances` simultaneous recipes (excluding allocator overhead).
    ///
    /// # Errors
    /// Returns a layout or arithmetic-overflow error if the combined footprint cannot be represented.
    pub fn storage_bytes(
        self,
        instances: usize,
    ) -> Result<effect::memory::Bytes, effect::memory::MemoryError> {
        let frames = self
            .frame_count
            .checked_mul(instances)
            .ok_or(effect::memory::MemoryError::ArithmeticOverflow)?;
        effect::memory::FramePool::storage_bytes(frames, self.frame_layout)
    }

    /// Exact recipe-pool partition bytes (including `RegionAllocator::fresh_partition_capacity`
    /// headers and padding) for `instances` simultaneous recipes.
    ///
    /// # Errors
    /// Returns a layout or arithmetic-overflow error if the combined footprint cannot be represented.
    pub fn partition_bytes(
        self,
        instances: usize,
    ) -> Result<effect::memory::Bytes, effect::memory::MemoryError> {
        let frames = self
            .frame_count
            .checked_mul(instances)
            .ok_or(effect::memory::MemoryError::ArithmeticOverflow)?;
        demand_math::frame_pool_partition_bytes(frames, self.frame_layout)
    }
}

#[cfg(feature = "turso")]
/// Exact upfront work-frame and recipe-frame demand for a contextual SQL `Effect`.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct PreparedSqlOperationDemand {
    /// Outer pending future work-frame layout.
    pub outer_pending: std::alloc::Layout,
    /// Outer completion transition work-frame layout.
    pub outer_completion: std::alloc::Layout,
    /// Exact recipe-pool frame count and uniform layout consumed during `Effect` construction.
    pub recipe: PreparedSqlRecipeDemand,
}

#[cfg(feature = "turso")]
impl PreparedSqlOperationDemand {
    /// Combine two operation demands into the smallest layouts covering either operation.
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if any combined layout overflows.
    pub fn union(self, other: Self) -> Result<Self, effect::memory::MemoryError> {
        Ok(Self {
            outer_pending: demand_math::max_layout(self.outer_pending, other.outer_pending)?,
            outer_completion: demand_math::max_layout(
                self.outer_completion,
                other.outer_completion,
            )?,
            recipe: self.recipe.union(other.recipe)?,
        })
    }

    /// Smallest uniform work-frame layout accommodating both `outer_pending` and `outer_completion`.
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if the combined layout overflows.
    pub fn maximum_work_layout(&self) -> Result<std::alloc::Layout, effect::memory::MemoryError> {
        demand_math::max_layout(self.outer_pending, self.outer_completion)
    }
}

#[cfg(feature = "turso")]
/// SQL client effects and row/batch execution orchestration.
mod client;
/// Retained column keys and allocation-conscious row lookup.
mod column_identity;

#[cfg(feature = "aws-lc-allocator")]
/// Native allocator hooks that route supported provider allocations through prepared memory.
pub mod native_allocator;
#[cfg(feature = "turso")]
fn try_prepared_lock<T>(
    mutex: &std::sync::Mutex<T>,
) -> Result<std::sync::MutexGuard<'_, T>, effect::memory::MemoryError> {
    match mutex.try_lock() {
        Ok(guard) => Ok(guard),
        Err(std::sync::TryLockError::Poisoned(error)) => Ok(error.into_inner()),
        Err(std::sync::TryLockError::WouldBlock) => Err(effect::memory::MemoryError::Busy),
    }
}
#[cfg(feature = "turso")]
/// Typed SQL failures and conversion into effect exits.
mod error;
#[cfg(feature = "turso")]
/// Connection/session ownership, cursor execution, and transaction cleanup beneath SQL effects.
pub mod kernel;
#[cfg(feature = "turso")]
/// Migration catalogs, journals, and maintenance authority.
mod migration;
#[cfg(feature = "turso")]
/// Fixed prepared statement batches and materialization ownership.
mod prepared_batch;
#[cfg(feature = "turso")]
/// Fixed result storage and native cursor row lanes.
mod prepared_rows;
/// Staged ordinary-query execution and decoded result ownership.
mod query;
pub use query::{
    PreparedSqlQueryCapacity, PreparedSqlQueryDemand, PreparedSqlQueryMemory, PreparedSqlQueryRows,
    PreparedSqlQueryRowsIntoIter, QUERY_CLEANUP_BUFFERS_PER_RUN, QUERY_PANIC_SLOTS_PER_RUN,
};
#[cfg(feature = "turso")]
/// Prepared SQL text, bindings, and materialization backing.
mod prepared_statement;
#[cfg(feature = "turso")]
/// Row decoder projections and scoped row programs.
mod row;
#[cfg(feature = "turso")]
/// Trusted syntax, identifier quoting, and owned native bindings.
mod statement;
#[cfg(feature = "turso")]
/// SQL operation metadata that excludes statement and binding payloads.
mod telemetry;
#[cfg(feature = "turso")]
/// Ephemeral `:memory:` Turso migration and query verification Effect.
mod verifier;

#[cfg(feature = "turso")]
pub use client::{
    BatchResult, HasSqlClient, PreparedSqlBatchEffect, PreparedSqlBytesKind,
    PreparedSqlFrameDemand, ROOT_TRANSACTION_PANIC_SLOTS, SAVEPOINT_PANIC_SLOTS, Sql, SqlClient,
    SqlSession, SqlTransaction, StatementSource, sql_with,
};
#[cfg(feature = "turso")]
pub use error::{MigrationPhase, RowError, SqlError, SqlStartupError};
#[cfg(feature = "turso")]
pub use kernel::{
    NativeCursor, NativeFuture, NativeOperation, NativeSession, PreparedSqlSessionCapacity,
    PreparedSqlSessionDemand, PreparedSqlSessionPool, PreparedSqlSessionReservation, SqlKernel,
};
#[cfg(feature = "turso")]
pub use migration::{
    DIRTY_METADATA, DirtyMigration, DownPlan, MaintenanceGuard, MaintenanceProvider,
    MigrationCatalog, MigrationDirection, MigrationStep, RecoveryDecision, Rollback, SQLX_JOURNAL,
    SqlMigrator,
};
#[cfg(feature = "turso")]
pub use prepared_batch::{
    PreparedSqlBatch, PreparedSqlBatchBuilder, PreparedSqlBatchCapacity, PreparedSqlBatchItem,
    PreparedSqlBatchPool,
};
#[cfg(feature = "turso")]
pub use prepared_rows::{
    PreparedNativeRowsError, PreparedSqlRowLanes, PreparedSqlRowLanesDemand, PreparedSqlRows,
    PreparedSqlRowsBuilder, PreparedSqlRowsCapacity, PreparedSqlRowsPool, prepare_native_rows,
    prepare_native_rows_partition_demand,
};
#[cfg(feature = "turso")]
pub use prepared_statement::{
    PreparedSqlBindingRef, PreparedSqlStatement, PreparedSqlStatementBuilder,
    PreparedSqlStatementCapacity, PreparedSqlStatementError, PreparedSqlStatementPool,
};
#[cfg(feature = "turso")]
pub use row::{
    CellCodec, ColumnKey, PreparedRowDecoderDemand, RowContext, RowDecoder, RowRead, RowStep,
    choice_text, column, native_column, native_column_ref, optional_column, refine, validate,
};
#[cfg(feature = "turso")]
pub use statement::{
    Identifier, MutationBuilder, SqlPredicate, SqlStatement, StatementBuilder, TrustedSql,
};
#[cfg(feature = "turso")]
pub use sqlx::TursoTransactionMode as SqlTransactionMode;
#[cfg(feature = "turso")]
pub use telemetry::{
    SqlBusinessCompletion, SqlCompletion, SqlObservation, SqlOperation, observe, observe_demand,
    observe_frame_demand, observe_recipe_demand,
};
#[cfg(feature = "turso")]
pub use verifier::{SqlVerificationQuery, SqlVerificationReport, SqlVerifier};

/// Native `SQLx` facade retaining checked macros, Type/Decode and direct executor interoperation.
#[cfg(feature = "turso")]
pub use sqlx;

/// Build an inert statement with text/identifier/fragment/where/param operations.
/// Returns Result; literals are trusted syntax and values always use native bindings.
#[cfg(feature = "turso")]
pub use effect_macros::sql;
/// Build a checked nonempty INSERT with repeated value(column, `native_value`) entries.
#[cfg(feature = "turso")]
pub use effect_macros::sql_insert;
/// Build a checked nonempty UPDATE with set entries and exactly one typed where predicate.
#[cfg(feature = "turso")]
pub use effect_macros::sql_update;
/// Project a SQL Effect with select/handle/project and explicit optional error mapping.
#[cfg(feature = "turso")]
pub use effect_macros::sql_with;
/// Construct a reusable native row program with scoped column reads and Effect validation.
/// `row! { project: callback }` adapts an extracted borrowed native row projection.
#[cfg(feature = "turso")]
pub use effect_macros::{EffectSqlRow, row};

/// Narrow expansion surface resolved through renamed effect-sql dependencies.
#[doc(hidden)]
pub mod __private {
    #[cfg(feature = "turso")]
    /// Row operations are scoped to the row-program carrier constructed by D05.
    pub use crate::{choice_text, column, native_column, optional_column, refine, validate};
    /// Existing interpreter and macro lowering; never a separate SQL runtime.
    pub use effect;
    #[cfg(feature = "turso")]
    pub use sqlx::TursoConnection;
}

/// Inferred statement ownership markers; no runtime values or authority are carried.
#[doc(hidden)]
#[cfg(feature = "turso")]
pub use client::{FreshStatement, OwnedStatement};
