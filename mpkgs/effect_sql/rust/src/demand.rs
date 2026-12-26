//! Exact checked lower-bound SQL memory demand calculator (ZERO probing, ZERO global-heap allocs).
//!
//! Delegates directly to untouched Stage 3C `crates/effect_sql` and `crates/effect` upfront
//! calculators (`SqlClient::*_demand`, `SqlTransaction::*_demand`, `SqlMigrator::*_effect_demand`,
//! `SqlSession::native_demand`, `observe_demand`, `PreparedSql*::partition_demand`,
//! `PreparedSqlRecipeDemand::partition_bytes`, `RunFrames::cancellation_partition_bytes`,
//! `Effect::sync_execution_layout()`, `RegionalOwner::layout()`, and
//! `mojo_effect_bridge::allocator::*`).
//!
//! ZERO `OnceLock` layout probes, ZERO `std::alloc::System`, ZERO magic cushions, ZERO silent
//! floor clamps, and NEVER chooses a consumer's memory budget or invents default capacities.

use crate::abi::{
    SqlCapacities, SqlDemand, SqlDirtyMigrationInfo, SqlOpOutcome, SqlSegmentBudget,
    SqlVerificationSummary,
};
use crate::client::{SqlBridgeClient, SqlEffectEnv};
use crate::memory::{
    REGION_SQL_BATCHES, REGION_SQL_CLEANUP, REGION_SQL_META, REGION_SQL_ROW_LANES, REGION_SQL_ROWS,
    REGION_SQL_SESSIONS, REGION_SQL_STATEMENTS, build_sql_partitions,
};
use crate::migrator::{
    SqlDirtyMigrationHandle, SqlDownPlanHandle, SqlMigratorHandle, SqlRecoverySessionHandle,
    SqlVersionList, migrator_operations_demand,
};
use crate::ops::{
    SqlAsyncOp, SqlBatchResultSet, SqlCursorHandle, SqlRowSet, SqlSessionHandle,
    async_op_state_owner_layout,
};
use effect::memory::{
    Bytes, MemoryError, MemoryPolicy, Partition, RegionAllocator, RunFrames, SlotPool,
};
use effect::{
    Effect, PanicMessageOverflow, PreparedCleanupPool, PreparedPanicConfig, PreparedPanicPool,
};
use effect_sql::kernel::{NativeCursor, NativeSession};
use effect_sql::sqlx::{PreparedTursoRowsCapacity, TursoPool, TursoRow};
use effect_sql::{
    DirtyMigration, DownPlan, OwnedStatement, PreparedNativeRowsError, PreparedSqlBatchCapacity,
    PreparedSqlBatchItem, PreparedSqlFrameDemand, PreparedSqlOperationDemand,
    PreparedSqlRecipeDemand, PreparedSqlRowLanes, PreparedSqlRowsCapacity,
    PreparedSqlSessionCapacity, PreparedSqlStatement, PreparedSqlStatementCapacity,
    RecoveryDecision, SqlClient, SqlError, SqlObservation, SqlTransaction, observe_demand,
};
pub use effect_sql::{
    QUERY_CLEANUP_BUFFERS_PER_RUN, QUERY_PANIC_SLOTS_PER_RUN, ROOT_TRANSACTION_PANIC_SLOTS,
    SAVEPOINT_PANIC_SLOTS,
};
use mojo_effect_bridge::allocator::{
    align_up, allocation_charge, allocation_overhead, plan_control_layout_in_mojo,
    plan_layout_in_mojo, regional_node_layout, word_allocation_overhead,
};
use effect::memory::MetadataLock;
use std::alloc::Layout;
use std::sync::Arc;

/// Minimum cache-line alignment for consumer's `Region[SqlSegment]`.
pub const SQL_REQUIRED_ALIGN: usize = 64;
/// Listener slots per detached cleanup cancellation state provisioned on `RunFrames`.
///
/// Protected SQL cleanup regions (`effect_resource!` / `effect_using!`) only poll
/// `Cancellation::is_requested()` and never register async cancellation waiters.
pub const RUN_CLEANUP_CANCELLATION_LISTENERS: usize = 0;
/// Exact `RunFrames.cleanup` frames consumed by one protected acquire/release step
/// (`effect_resource!` in `ops.rs`).
pub const CLEANUP_FRAMES_PER_PROTECTED_OP: usize = 5;
/// Outer frames inside `PreparedSqlFrameDemand::work_frames()` (`outer_pending` + `outer_completion`)
/// that are held before acquiring a DB connection; the remaining frames are nested cursor frames.
const ATOMIC_OUTER_FRAME_SLOTS: usize = 2;
/// Exact peak outer work frames per concurrent SQL operation
/// (`evaluate_frames` + optional `observe` wrapper + bridge `effect_map!` / `effect_resource!` / `bind`).
const OUTER_WORK_FRAMES_PER_OP: usize = 26;

/// Concrete function-pointer type used by `effect_sql::observe` demand calculation.
type ObserveSelectFn = fn(&SqlEffectEnv) -> Arc<dyn SqlObservation>;

/// Convert a C-ABI `u32` capacity into `usize` with overflow reporting.
fn to_usize(v: u32) -> Result<usize, MemoryError> {
    usize::try_from(v).map_err(|_| MemoryError::ArithmeticOverflow)
}

/// Exact worst-case physical partition bytes consumed by `count` independent regional
/// allocations of `layout`.
fn charged_count_bytes(layout: Layout, count: usize) -> Result<Bytes, MemoryError> {
    allocation_charge(layout)?.checked_mul(count)
}

/// Combine two `Layout`s into the smallest aligned `Layout` accommodating either.
///
/// # Errors
/// Returns `MemoryError::InvalidLayout` if the combined layout overflows.
pub fn max_layout(a: Layout, b: Layout) -> Result<Layout, MemoryError> {
    let size = a.size().max(b.size());
    let align = a.align().max(b.align());
    Layout::from_size_align(size, align)
        .map(|layout| layout.pad_to_align())
        .map_err(|_| MemoryError::InvalidLayout)
}

/// Combine a slice of `Layout`s into the smallest aligned `Layout` accommodating every entry.
fn layout_envelope(layouts: &[Layout]) -> Result<Layout, MemoryError> {
    let mut acc = Layout::new::<()>();
    for &layout in layouts {
        acc = max_layout(acc, layout)?;
    }
    Ok(acc)
}

/// Map `PreparedNativeRowsError` into `MemoryError` during demand calculation.
#[allow(clippy::needless_pass_by_value)]
const fn map_native_rows_err(err: PreparedNativeRowsError) -> MemoryError {
    match err {
        PreparedNativeRowsError::Region(mem) => mem,
        PreparedNativeRowsError::Rows(row_err) => match row_err {
            effect_sql::sqlx::PreparedTursoRowMemoryError::ArithmeticOverflow => {
                MemoryError::ArithmeticOverflow
            }
            effect_sql::sqlx::PreparedTursoRowMemoryError::NoSlot => MemoryError::NoSlot,
            effect_sql::sqlx::PreparedTursoRowMemoryError::Capacity
            | effect_sql::sqlx::PreparedTursoRowMemoryError::Allocation => {
                MemoryError::InvalidLayout
            }
        },
    }
}

/// Exact upfront panic-slot floor for concurrent SQL transactions, savepoints, and queries.
///
/// # Errors
/// Returns `MemoryError::ArithmeticOverflow` if the combined slot count overflows `usize`.
pub const fn minimum_panic_slots(
    concurrent_transactions: usize,
    concurrent_savepoints: usize,
    concurrent_queries: usize,
) -> Result<usize, MemoryError> {
    let Some(tx_slots) = concurrent_transactions.checked_mul(ROOT_TRANSACTION_PANIC_SLOTS) else {
        return Err(MemoryError::ArithmeticOverflow);
    };
    let Some(sp_slots) = concurrent_savepoints.checked_mul(SAVEPOINT_PANIC_SLOTS) else {
        return Err(MemoryError::ArithmeticOverflow);
    };
    let Some(q_slots) = concurrent_queries.checked_mul(QUERY_PANIC_SLOTS_PER_RUN) else {
        return Err(MemoryError::ArithmeticOverflow);
    };
    let Some(sum_ab) = tx_slots.checked_add(sp_slots) else {
        return Err(MemoryError::ArithmeticOverflow);
    };
    match sum_ab.checked_add(q_slots) {
        Some(total) => Ok(total),
        None => Err(MemoryError::ArithmeticOverflow),
    }
}

/// Exact upfront `PreparedSqlFrameDemand` for SQL atomic queries and atomic batches
/// (ZERO probing, ZERO allocations).
///
/// # Errors
/// Returns `MemoryError::InvalidLayout` if any combined layout overflows.
pub fn sql_frame_demand() -> Result<PreparedSqlFrameDemand, MemoryError> {
    let query_demand = SqlClient::query_into_rows_atomic_frame_demand::<TursoRow, SqlEffectEnv>();
    let tx_query_demand =
        SqlTransaction::query_into_rows_atomic_frame_demand::<TursoRow, SqlEffectEnv>();
    let batch_demand = SqlClient::batch_into_rows_atomic_frame_demand::<TursoRow, SqlEffectEnv>();
    query_demand.union(tx_query_demand)?.union(batch_demand)
}

/// Exact upfront `PreparedSqlOperationDemand` across all bridge `SqlClient`, `SqlTransaction`,
/// `SqlMigrator`, `observe`, and `SqlSession` operations (ZERO probing, ZERO allocations).
///
/// # Errors
/// Returns `MemoryError` if any combined layout overflows.
pub fn sql_operation_demand() -> Result<PreparedSqlOperationDemand, MemoryError> {
    let demand = SqlClient::execute_demand::<OwnedStatement, PreparedSqlStatement, SqlEffectEnv>()?
        .union(SqlTransaction::execute_demand::<
            OwnedStatement,
            PreparedSqlStatement,
            SqlEffectEnv,
        >()?)?
        .union(SqlClient::first_prepared_read_demand::<
            OwnedStatement,
            PreparedSqlStatement,
            i64,
            SqlEffectEnv,
        >()?)?
        .union(SqlClient::first_prepared_read_demand::<
            OwnedStatement,
            PreparedSqlStatement,
            f64,
            SqlEffectEnv,
        >()?)?
        .union(SqlClient::first_prepared_read_demand::<
            OwnedStatement,
            PreparedSqlStatement,
            TursoRow,
            SqlEffectEnv,
        >()?)?
        .union(observe_demand::<
            SqlOpOutcome,
            SqlError,
            SqlEffectEnv,
            ObserveSelectFn,
            fn(&SqlOpOutcome) -> Option<u64>,
        >()?)?
        .union(observe_demand::<
            u64,
            SqlError,
            SqlEffectEnv,
            ObserveSelectFn,
            fn(&u64) -> Option<u64>,
        >()?)?
        .union(observe_demand::<
            SqlRowSet,
            SqlError,
            SqlEffectEnv,
            ObserveSelectFn,
            fn(&SqlRowSet) -> Option<u64>,
        >()?)?
        .union(observe_demand::<
            Option<SqlRowSet>,
            SqlError,
            SqlEffectEnv,
            ObserveSelectFn,
            fn(&Option<SqlRowSet>) -> Option<u64>,
        >()?)?
        .union(observe_demand::<
            SqlBatchResultSet,
            SqlError,
            SqlEffectEnv,
            ObserveSelectFn,
            fn(&SqlBatchResultSet) -> Option<u64>,
        >()?)?
        .union(migrator_operations_demand()?)?;

    #[cfg(feature = "sync")]
    let demand = demand.union(crate::ops::sync_operations_demand()?)?;

    Ok(demand)
}

/// Exact upfront `PreparedSqlRecipeDemand` across all SQL client, transaction, migrator, sync,
/// observer, and bridge recipe captures (ZERO probing, ZERO allocations).
///
/// # Errors
/// Returns `MemoryError` if any combined layout overflows.
pub fn sql_recipe_demand() -> Result<PreparedSqlRecipeDemand, MemoryError> {
    let query_prep = SqlClient::query_into_rows_atomic_recipe_demand::<
        OwnedStatement,
        PreparedSqlStatement,
        TursoRow,
        SqlEffectEnv,
    >()?;
    let tx_query_prep = SqlTransaction::query_into_rows_atomic_recipe_demand::<
        OwnedStatement,
        PreparedSqlStatement,
        TursoRow,
        SqlEffectEnv,
    >()?;
    let batch = SqlClient::batch_into_rows_atomic_recipe_demand::<TursoRow, SqlEffectEnv>()?;
    let ops = sql_operation_demand()?.recipe;
    let stmt_capture = PreparedSqlRecipeDemand::new(
        1,
        Layout::new::<MetadataLock<Option<PreparedSqlStatement>>>(),
    );
    let sql_error = PreparedSqlRecipeDemand::new(1, Layout::new::<SqlError>());

    query_prep
        .union(tx_query_prep)?
        .union(batch)?
        .union(ops)?
        .union(stmt_capture)?
        .union(sql_error)
}

/// Exact uniform work-frame layout computed upfront from Stage 3C `sql_frame_demand()`,
/// `sql_operation_demand()`, and `Effect::sync_execution_layout()` (ZERO probing).
///
/// # Errors
/// Propagates `MemoryError` on layout failure.
pub fn run_frame_layout() -> Result<Layout, MemoryError> {
    let frame_max = sql_frame_demand()?.maximum_layout()?;
    let op_max = sql_operation_demand()?.maximum_work_layout()?;
    let work = layout_envelope(&[
        frame_max,
        op_max,
        Effect::<SqlOpOutcome, SqlError, SqlEffectEnv>::sync_execution_layout()?,
        Effect::<TursoPool, SqlError, SqlEffectEnv>::sync_execution_layout()?,
        Effect::<SqlDirtyMigrationInfo, SqlError, SqlEffectEnv>::sync_execution_layout()?,
        Effect::<Option<DirtyMigration>, SqlError, SqlEffectEnv>::sync_execution_layout()?,
        Effect::<RecoveryDecision, SqlError, SqlEffectEnv>::sync_execution_layout()?,
        Effect::<SqlCursorHandle, SqlError, SqlEffectEnv>::sync_execution_layout()?,
        Effect::<SqlRowSet, SqlError, SqlEffectEnv>::sync_execution_layout()?,
        Effect::<Option<SqlRowSet>, SqlError, SqlEffectEnv>::sync_execution_layout()?,
        Effect::<SqlBatchResultSet, SqlError, SqlEffectEnv>::sync_execution_layout()?,
        Effect::<SqlSessionHandle, SqlError, SqlEffectEnv>::sync_execution_layout()?,
        Effect::<SqlVersionList, SqlError, SqlEffectEnv>::sync_execution_layout()?,
        Effect::<SqlDownPlanHandle, SqlError, SqlEffectEnv>::sync_execution_layout()?,
        Effect::<SqlDirtyMigrationHandle, SqlError, SqlEffectEnv>::sync_execution_layout()?,
        Effect::<SqlRecoverySessionHandle, SqlError, SqlEffectEnv>::sync_execution_layout()?,
        Effect::<SqlVerificationSummary, SqlError, SqlEffectEnv>::sync_execution_layout()?,
        Effect::<DownPlan, SqlError, SqlEffectEnv>::sync_execution_layout()?,
        Effect::<Vec<i64>, SqlError, SqlEffectEnv>::sync_execution_layout()?,
        Effect::<(Option<NativeCursor>, Option<NativeSession>), SqlError, SqlEffectEnv>::sync_execution_layout()?,
        Effect::<NativeSession, SqlError, SqlEffectEnv>::sync_execution_layout()?,
        Effect::<PreparedSqlStatement, SqlError, SqlEffectEnv>::sync_execution_layout()?,
        Effect::<usize, SqlError, SqlEffectEnv>::sync_execution_layout()?,
        Effect::<f64, SqlError, SqlEffectEnv>::sync_execution_layout()?,
        Effect::<(), SqlError, SqlEffectEnv>::sync_execution_layout()?,
    ])?;

    #[cfg(feature = "sync")]
    let work = max_layout(
        work,
        Effect::<crate::abi::SqlSyncStats, SqlError, SqlEffectEnv>::sync_execution_layout()?,
    )?;

    Ok(work)
}

/// Exact cleanup-frame layout for `RunFrames.cleanup`, derived upfront from
/// `Effect::sync_execution_layout()`, `sql_frame_demand()`, and `sql_operation_demand()`.
///
/// # Errors
/// Propagates `MemoryError` on layout failure.
pub fn run_cleanup_frame_layout() -> Result<Layout, MemoryError> {
    let frame_demand = sql_frame_demand()?;
    let op_demand = sql_operation_demand()?;
    layout_envelope(&[
        Effect::<SqlOpOutcome, SqlError, SqlEffectEnv>::sync_execution_layout()?,
        Effect::<NativeSession, SqlError, SqlEffectEnv>::sync_execution_layout()?,
        Effect::<PreparedSqlStatement, SqlError, SqlEffectEnv>::sync_execution_layout()?,
        Effect::<SqlRowSet, SqlError, SqlEffectEnv>::sync_execution_layout()?,
        Effect::<SqlBatchResultSet, SqlError, SqlEffectEnv>::sync_execution_layout()?,
        Effect::<SqlCursorHandle, SqlError, SqlEffectEnv>::sync_execution_layout()?,
        Effect::<(), SqlError, SqlEffectEnv>::sync_execution_layout()?,
        frame_demand.outer_completion,
        frame_demand.cursor_instrumentation.maximum_layout()?,
        op_demand.outer_completion,
    ])
}

/// Exact recipe `FramePool` layout used by `SqlClient::open` (derived upfront, ZERO probing).
///
/// # Errors
/// Returns `MemoryError` if recipe layout calculation overflows.
pub fn recipe_frame_layout() -> Result<Layout, MemoryError> {
    Ok(sql_recipe_demand()?.frame_layout)
}

/// Number of regional work frames provisioned in `REGION_SQL_META` for `RunFrames`.
///
/// # Errors
/// Propagates `MemoryError::ArithmeticOverflow` on overflow.
pub fn run_work_frame_count(cap: &SqlCapacities) -> Result<usize, MemoryError> {
    let demand = sql_frame_demand()?;
    let sessions = to_usize(cap.sessions)?;
    let max_conns = to_usize(cap.max_connections)?;
    let nested_per_conn = demand
        .work_frames()
        .saturating_sub(ATOMIC_OUTER_FRAME_SLOTS);
    let concurrent_ops = max_conns.max(sessions);
    let active_nested = max_conns
        .checked_mul(nested_per_conn)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let outer_total = concurrent_ops
        .checked_mul(OUTER_WORK_FRAMES_PER_OP)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    active_nested
        .checked_add(outer_total)
        .ok_or(MemoryError::ArithmeticOverflow)
}

/// Number of detached cleanup cancellation slots provisioned in `REGION_SQL_CLEANUP`
/// for `RunFrames::with_cancellation` (exact `cleanup_buffers`, zero silent clamps).
///
/// # Errors
/// Propagates `MemoryError::ArithmeticOverflow` on overflow.
pub fn run_cleanup_cancellation_count(cap: &SqlCapacities) -> Result<usize, MemoryError> {
    to_usize(cap.cleanup_buffers)
}

/// Number of independent cleanup frames provisioned in `REGION_SQL_CLEANUP` for `RunFrames`.
///
/// # Errors
/// Propagates `MemoryError::ArithmeticOverflow` on overflow.
pub fn run_cleanup_frame_count(cap: &SqlCapacities) -> Result<usize, MemoryError> {
    to_usize(cap.cleanup_buffers)?
        .checked_mul(CLEANUP_FRAMES_PER_PROTECTED_OP)
        .ok_or(MemoryError::ArithmeticOverflow)
}

/// Exact concurrent regional `SqlAsyncOp` slots budgeted in `REGION_SQL_META`.
///
/// # Errors
/// Propagates `MemoryError::ArithmeticOverflow` on overflow.
pub fn async_op_handle_capacity(cap: &SqlCapacities) -> Result<usize, MemoryError> {
    to_usize(cap.sessions)?
        .checked_add(to_usize(cap.prepared_statements)?)
        .and_then(|v| v.checked_add(to_usize(cap.result_outputs).ok()?))
        .ok_or(MemoryError::ArithmeticOverflow)
}

/// Exact concurrent regional migrator/plan/recovery slots budgeted in `REGION_SQL_META`.
///
/// # Errors
/// Propagates `MemoryError::ArithmeticOverflow` on overflow.
pub fn migrator_handle_capacity(cap: &SqlCapacities) -> Result<usize, MemoryError> {
    to_usize(cap.sessions)
}

/// Concurrent regional `SqlSessionHandle` slots budgeted in `REGION_SQL_SESSIONS`.
///
/// # Errors
/// Propagates `MemoryError::ArithmeticOverflow` on overflow.
pub fn session_handle_capacity(cap: &SqlCapacities) -> Result<usize, MemoryError> {
    let sessions = to_usize(cap.sessions)?;
    let frames = to_usize(cap.frames_per_session)?
        .checked_add(1)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    sessions
        .checked_mul(frames)
        .ok_or(MemoryError::ArithmeticOverflow)
}

/// Convert `SqlCapacities` into untouched `PreparedSqlSessionCapacity`.
///
/// # Errors
/// Returns `InvalidLayout` if `sessions == 0` or `frames_per_session == 0`.
pub fn session_capacity(cap: &SqlCapacities) -> Result<PreparedSqlSessionCapacity, MemoryError> {
    let sessions = to_usize(cap.sessions)?;
    let frames_per_session = to_usize(cap.frames_per_session)?;
    if sessions == 0 || frames_per_session == 0 {
        return Err(MemoryError::InvalidLayout);
    }
    Ok(PreparedSqlSessionCapacity {
        sessions,
        frames_per_session,
    })
}

/// Convert `SqlCapacities` into untouched `PreparedTursoRowsCapacity` for each row lane.
///
/// # Errors
/// Returns `InvalidLayout` if `row_lanes == 0`, `rows_per_lane == 0`, or `max_columns_per_row == 0`.
pub fn turso_rows_capacity(
    cap: &SqlCapacities,
) -> Result<(usize, PreparedTursoRowsCapacity), MemoryError> {
    let lanes = to_usize(cap.row_lanes)?;
    let rows = to_usize(cap.rows_per_lane)?;
    let max_columns = to_usize(cap.max_columns_per_row)?;
    let bytes_per_row = to_usize(cap.bytes_per_row)?;
    let column_name_bytes = to_usize(cap.column_name_bytes)?;
    let column_type_bytes = to_usize(cap.column_type_bytes)?;
    if lanes == 0 || rows == 0 || max_columns == 0 {
        return Err(MemoryError::InvalidLayout);
    }
    Ok((
        lanes,
        PreparedTursoRowsCapacity {
            rows,
            max_columns,
            bytes_per_row,
            column_name_bytes,
            column_type_bytes,
        },
    ))
}

/// Convert `SqlCapacities` into untouched `PreparedSqlStatementCapacity`.
///
/// # Errors
/// Returns `InvalidLayout` if `prepared_statements == 0` or `statement_sql_bytes == 0`.
pub fn statement_capacity(
    cap: &SqlCapacities,
) -> Result<PreparedSqlStatementCapacity, MemoryError> {
    let statements = to_usize(cap.prepared_statements)?;
    let sql_bytes = to_usize(cap.statement_sql_bytes)?;
    let bindings = to_usize(cap.statement_bindings)?;
    let binding_bytes = to_usize(cap.statement_binding_bytes)?;
    if statements == 0 || sql_bytes == 0 {
        return Err(MemoryError::InvalidLayout);
    }
    Ok(PreparedSqlStatementCapacity {
        statements,
        sql_bytes,
        bindings,
        binding_bytes,
    })
}

/// Convert `SqlCapacities` into untouched `PreparedSqlBatchCapacity`.
///
/// # Errors
/// Returns `InvalidLayout` if `prepared_batches == 0` or `statements_per_batch == 0`.
pub fn batch_capacity(cap: &SqlCapacities) -> Result<PreparedSqlBatchCapacity, MemoryError> {
    let batches = to_usize(cap.prepared_batches)?;
    let statements_per_batch = to_usize(cap.statements_per_batch)?;
    if batches == 0 || statements_per_batch == 0 {
        return Err(MemoryError::InvalidLayout);
    }
    Ok(PreparedSqlBatchCapacity {
        batches,
        statements_per_batch,
    })
}

/// Output capacity for row-returning `batch_with_results` items (`TursoQueryResult` + `TursoRow`).
///
/// # Errors
/// Returns `InvalidLayout` or `ArithmeticOverflow` on invalid batch/row capacities.
pub fn batch_results_capacity(cap: &SqlCapacities) -> Result<PreparedSqlRowsCapacity, MemoryError> {
    let batch_cap = batch_capacity(cap)?;
    let rows_cap = result_rows_capacity(cap)?;
    let rows_per_output = batch_cap
        .statements_per_batch
        .checked_add(rows_cap.rows_per_output)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    Ok(PreparedSqlRowsCapacity {
        outputs: batch_cap.batches,
        rows_per_output,
    })
}

/// Convert `SqlCapacities` into untouched `PreparedSqlRowsCapacity`.
///
/// # Errors
/// Returns `InvalidLayout` if `result_outputs == 0` or `rows_per_output == 0`.
pub fn result_rows_capacity(cap: &SqlCapacities) -> Result<PreparedSqlRowsCapacity, MemoryError> {
    let outputs = to_usize(cap.result_outputs)?;
    let rows_per_output = to_usize(cap.rows_per_output)?;
    if outputs == 0 || rows_per_output == 0 {
        return Err(MemoryError::InvalidLayout);
    }
    Ok(PreparedSqlRowsCapacity {
        outputs,
        rows_per_output,
    })
}

/// Convert `SqlCapacities` into untouched `PreparedPanicConfig`.
///
/// # Errors
/// Returns `InvalidLayout` if `panic_slots > 0` and `panic_bytes_per_message == 0`.
pub fn panic_config(cap: &SqlCapacities) -> Result<PreparedPanicConfig, MemoryError> {
    let slots = to_usize(cap.panic_slots)?;
    let bytes = to_usize(cap.panic_bytes_per_message)?;
    if slots > 0 && bytes == 0 {
        return Err(MemoryError::InvalidLayout);
    }
    Ok(PreparedPanicConfig {
        slots,
        bytes_per_message: Bytes::new(bytes),
        overflow: PanicMessageOverflow::Utf8Prefix,
    })
}

/// Align raw partition bytes up to `SQL_REQUIRED_ALIGN` including partition-start rounding slack.
fn align_partition(raw: Bytes, slack: Bytes) -> Result<usize, MemoryError> {
    align_up(raw.checked_add(slack)?.get(), SQL_REQUIRED_ALIGN)
        .ok_or(MemoryError::ArithmeticOverflow)
}

/// Compute exact minimum aligned bytes for `REGION_SQL_BATCHES`.
fn min_batches_partition_bytes(
    batch_cap: PreparedSqlBatchCapacity,
    batch_res_cap: PreparedSqlRowsCapacity,
    slack: Bytes,
) -> Result<usize, MemoryError> {
    let batch_demand = batch_cap.partition_demand()?;
    let batch_results_demand = batch_res_cap.partition_demand::<PreparedSqlBatchItem<TursoRow>>()?;
    let session_elem_layout = Layout::array::<PreparedSqlStatement>(batch_cap.statements_per_batch)
        .map_err(|_| MemoryError::InvalidLayout)?;
    let slot_bytes = SlotPool::<Vec<PreparedSqlStatement, RegionAllocator<'static>>>::storage_bytes(
        batch_cap.batches,
    )?
    .get();
    let slot_align = core::mem::align_of::<Vec<PreparedSqlStatement, RegionAllocator<'static>>>()
        .max(core::mem::align_of::<usize>());
    let slot_layout =
        Layout::from_size_align(slot_bytes, slot_align).map_err(|_| MemoryError::InvalidLayout)?;
    let session_batch_bytes = allocation_charge(slot_layout)?.checked_add(charged_count_bytes(
        session_elem_layout,
        batch_cap.batches,
    )?)?;
    let batch_result_nodes =
        charged_count_bytes(regional_node_layout::<SqlBatchResultSet>(), batch_res_cap.outputs)?;
    align_partition(
        batch_demand
            .checked_add(batch_results_demand)?
            .checked_add(session_batch_bytes)?
            .checked_add(batch_result_nodes)?,
        slack,
    )
}

/// Compute exact minimum aligned bytes for `REGION_SQL_CLEANUP`.
fn min_cleanup_partition_bytes(
    cap: &SqlCapacities,
    cleanup_layout: Layout,
    word: Bytes,
    slack: Bytes,
) -> Result<usize, MemoryError> {
    let cleanup_buffers = to_usize(cap.cleanup_buffers)?;
    let cleanup_entries = to_usize(cap.cleanup_retained_entries)?;
    let panic_cfg = panic_config(cap)?;

    let cleanup_pool_allocs = 1usize
        .checked_add(cleanup_buffers)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let cleanup_pool_bytes =
        PreparedCleanupPool::<SqlError>::storage_bytes(cleanup_buffers, cleanup_entries)?
            .checked_add(word.checked_mul(cleanup_pool_allocs)?)?;
    let cleanup_frames_bytes =
        PreparedSqlRecipeDemand::new(1, PreparedCleanupPool::<SqlError>::frame_layout())
            .partition_bytes(cleanup_buffers)?;
    let run_cleanup_bytes = PreparedSqlRecipeDemand::new(1, cleanup_layout)
        .partition_bytes(run_cleanup_frame_count(cap)?)?;
    let run_cancel_bytes = RunFrames::cancellation_partition_bytes(
        run_cleanup_cancellation_count(cap)?,
        RUN_CLEANUP_CANCELLATION_LISTENERS,
    )?;
    let panic_demand = PreparedPanicPool::demand(panic_cfg)?;
    let panic_bytes = if panic_cfg.slots == 0 {
        panic_demand.region_payload.checked_add(word)?
    } else {
        let control_allocs = 2usize
            .checked_add(panic_cfg.slots)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let msg_layout = Layout::array::<u8>(panic_cfg.bytes_per_message.get())
            .map_err(|_| MemoryError::InvalidLayout)?;
        let msg_overhead = allocation_overhead(msg_layout)?.checked_mul(panic_cfg.slots)?;
        panic_demand
            .region_payload
            .checked_add(word.checked_mul(control_allocs)?)?
            .checked_add(msg_overhead)?
    };

    align_partition(
        cleanup_pool_bytes
            .checked_add(cleanup_frames_bytes)?
            .checked_add(run_cleanup_bytes)?
            .checked_add(run_cancel_bytes)?
            .checked_add(panic_bytes)?,
        slack,
    )
}

/// Compute exact minimum aligned bytes for `REGION_SQL_META`.
fn min_meta_partition_bytes(
    cap: &SqlCapacities,
    recipe_layout: Layout,
    work_layout: Layout,
) -> Result<usize, MemoryError> {
    let zero_partitions = [
        Partition {
            id: REGION_SQL_META,
            capacity: Bytes::new(0),
        },
        Partition {
            id: REGION_SQL_SESSIONS,
            capacity: Bytes::new(0),
        },
        Partition {
            id: REGION_SQL_ROW_LANES,
            capacity: Bytes::new(0),
        },
        Partition {
            id: REGION_SQL_STATEMENTS,
            capacity: Bytes::new(0),
        },
        Partition {
            id: REGION_SQL_BATCHES,
            capacity: Bytes::new(0),
        },
        Partition {
            id: REGION_SQL_ROWS,
            capacity: Bytes::new(0),
        },
        Partition {
            id: REGION_SQL_CLEANUP,
            capacity: Bytes::new(0),
        },
    ];
    let root_control_layout = plan_control_layout_in_mojo(
        SQL_REQUIRED_ALIGN,
        &zero_partitions,
        REGION_SQL_META,
        MemoryPolicy::BoundedAllocation,
    )?;
    let root_control_bytes = Bytes::new(
        align_up(root_control_layout.size(), SQL_REQUIRED_ALIGN)
            .ok_or(MemoryError::ArithmeticOverflow)?,
    );
    let recipe_bytes = PreparedSqlRecipeDemand::new(1, recipe_layout)
        .partition_bytes(to_usize(cap.recipe_frames)?)?;
    let run_work_bytes =
        PreparedSqlRecipeDemand::new(1, work_layout).partition_bytes(run_work_frame_count(cap)?)?;
    let client_handle_bytes = allocation_charge(regional_node_layout::<SqlBridgeClient>())?;
    let op_cap = async_op_handle_capacity(cap)?;
    let async_op_nodes = charged_count_bytes(regional_node_layout::<SqlAsyncOp>(), op_cap)?;
    let async_op_states = charged_count_bytes(async_op_state_owner_layout(), op_cap)?;
    let mig_cap = migrator_handle_capacity(cap)?;
    let migrator_nodes = charged_count_bytes(regional_node_layout::<SqlMigratorHandle>(), mig_cap)?;
    let version_list_nodes =
        charged_count_bytes(regional_node_layout::<SqlVersionList>(), mig_cap)?;
    let down_plan_nodes =
        charged_count_bytes(regional_node_layout::<SqlDownPlanHandle>(), mig_cap)?;
    let dirty_nodes =
        charged_count_bytes(regional_node_layout::<SqlDirtyMigrationHandle>(), mig_cap)?;
    let recovery_nodes =
        charged_count_bytes(regional_node_layout::<SqlRecoverySessionHandle>(), mig_cap)?;
    let verify_nodes =
        charged_count_bytes(regional_node_layout::<SqlVerificationSummary>(), mig_cap)?;

    align_up(
        root_control_bytes
            .checked_add(recipe_bytes)?
            .checked_add(run_work_bytes)?
            .checked_add(client_handle_bytes)?
            .checked_add(async_op_nodes)?
            .checked_add(async_op_states)?
            .checked_add(migrator_nodes)?
            .checked_add(version_list_nodes)?
            .checked_add(down_plan_nodes)?
            .checked_add(dirty_nodes)?
            .checked_add(recovery_nodes)?
            .checked_add(verify_nodes)?
            .get(),
        SQL_REQUIRED_ALIGN,
    )
    .ok_or(MemoryError::ArithmeticOverflow)
}

/// Compute exact checked minimum physical bytes for all 7 disjoint SQL partitions.
///
/// # Errors
/// Returns `InvalidLayout` if any required capacity is zero/invalid, or `ArithmeticOverflow`
/// on size calculation overflow.
#[allow(clippy::too_many_lines)]
pub fn compute_sql_demand(cap: &SqlCapacities) -> Result<SqlDemand, MemoryError> {
    if cap.max_connections == 0 || cap.recipe_frames == 0 || cap.cleanup_buffers == 0 {
        return Err(MemoryError::InvalidLayout);
    }

    let sess_cap = session_capacity(cap)?;
    let (lanes, turso_rows_cap) = turso_rows_capacity(cap)?;
    let stmt_cap = statement_capacity(cap)?;
    let batch_cap = batch_capacity(cap)?;
    let batch_res_cap = batch_results_capacity(cap)?;
    let rows_cap = result_rows_capacity(cap)?;
    let recipe_layout = recipe_frame_layout()?;
    let work_layout = run_frame_layout()?;
    let cleanup_layout = run_cleanup_frame_layout()?;
    let word = word_allocation_overhead()?;
    let slack = Bytes::new(SQL_REQUIRED_ALIGN - 1);

    let min_sessions = align_partition(
        sess_cap
            .partition_demand()?
            .checked_add(charged_count_bytes(
                regional_node_layout::<SqlSessionHandle>(),
                session_handle_capacity(cap)?,
            )?)?,
        slack,
    )?;
    let min_row_lanes = align_partition(
        PreparedSqlRowLanes::partition_demand(lanes, turso_rows_cap)
            .map_err(map_native_rows_err)?
            .checked_add(charged_count_bytes(
                regional_node_layout::<SqlCursorHandle>(),
                lanes,
            )?)?,
        slack,
    )?;
    let min_statements = align_partition(stmt_cap.partition_demand()?, slack)?;
    let min_batches = min_batches_partition_bytes(batch_cap, batch_res_cap, slack)?;
    let min_rows = align_partition(
        rows_cap
            .partition_demand::<TursoRow>()?
            .checked_add(charged_count_bytes(
                regional_node_layout::<SqlRowSet>(),
                rows_cap.outputs,
            )?)?,
        slack,
    )?;
    let min_cleanup = min_cleanup_partition_bytes(cap, cleanup_layout, word, slack)?;
    let min_meta = min_meta_partition_bytes(cap, recipe_layout, work_layout)?;

    let prelim_total = min_meta
        .checked_add(min_sessions)
        .and_then(|v| v.checked_add(min_row_lanes))
        .and_then(|v| v.checked_add(min_statements))
        .and_then(|v| v.checked_add(min_batches))
        .and_then(|v| v.checked_add(min_rows))
        .and_then(|v| v.checked_add(min_cleanup))
        .ok_or(MemoryError::ArithmeticOverflow)?;

    let partitions = [
        Partition {
            id: REGION_SQL_META,
            capacity: Bytes::new(min_meta),
        },
        Partition {
            id: REGION_SQL_SESSIONS,
            capacity: Bytes::new(min_sessions),
        },
        Partition {
            id: REGION_SQL_ROW_LANES,
            capacity: Bytes::new(min_row_lanes),
        },
        Partition {
            id: REGION_SQL_STATEMENTS,
            capacity: Bytes::new(min_statements),
        },
        Partition {
            id: REGION_SQL_BATCHES,
            capacity: Bytes::new(min_batches),
        },
        Partition {
            id: REGION_SQL_ROWS,
            capacity: Bytes::new(min_rows),
        },
        Partition {
            id: REGION_SQL_CLEANUP,
            capacity: Bytes::new(min_cleanup),
        },
    ];
    let layout = plan_layout_in_mojo(
        prelim_total,
        SQL_REQUIRED_ALIGN,
        &partitions,
        REGION_SQL_META,
        MemoryPolicy::BoundedAllocation,
    )?;
    let required_alignment = layout.align().max(SQL_REQUIRED_ALIGN);
    let min_total_bytes =
        align_up(layout.size(), required_alignment).ok_or(MemoryError::ArithmeticOverflow)?;

    Ok(SqlDemand {
        min_total_bytes,
        required_alignment,
        min_meta_bytes: min_meta,
        min_sessions_bytes: min_sessions,
        min_row_lanes_bytes: min_row_lanes,
        min_statements_bytes: min_statements,
        min_batches_bytes: min_batches,
        min_rows_bytes: min_rows,
        min_cleanup_bytes: min_cleanup,
    })
}

/// Validate consumer's `SqlSegmentBudget` against computed `SqlDemand`.
///
/// # Errors
/// Returns `MemoryError::UnsupportedAlignment`, `MemoryError::BudgetExceeded`, or
/// `MemoryError::ArithmeticOverflow` when undersized or malformed.
pub fn validate_sql_budget(
    demand: &SqlDemand,
    budget: &SqlSegmentBudget,
) -> Result<(), MemoryError> {
    if !budget.alignment.is_power_of_two() || budget.alignment < demand.required_alignment {
        return Err(MemoryError::UnsupportedAlignment {
            requested: budget.alignment,
            supported: demand.required_alignment,
        });
    }
    let checks = [
        (demand.min_total_bytes, budget.total_segment_bytes),
        (demand.min_meta_bytes, budget.meta_bytes),
        (demand.min_sessions_bytes, budget.sessions_bytes),
        (demand.min_row_lanes_bytes, budget.row_lanes_bytes),
        (demand.min_statements_bytes, budget.statements_bytes),
        (demand.min_batches_bytes, budget.batches_bytes),
        (demand.min_rows_bytes, budget.rows_bytes),
        (demand.min_cleanup_bytes, budget.cleanup_bytes),
    ];
    for (required, available) in checks {
        if available < required {
            return Err(MemoryError::BudgetExceeded {
                required: Bytes::new(required),
                available: Bytes::new(available),
            });
        }
    }
    let Some(sub_sum) = budget.sub_partition_sum() else {
        return Err(MemoryError::ArithmeticOverflow);
    };
    if sub_sum > budget.total_segment_bytes {
        return Err(MemoryError::BudgetExceeded {
            required: Bytes::new(sub_sum),
            available: Bytes::new(budget.total_segment_bytes),
        });
    }
    let partitions = build_sql_partitions(budget);
    let _ = plan_layout_in_mojo(
        budget.total_segment_bytes,
        budget.alignment,
        &partitions,
        REGION_SQL_META,
        MemoryPolicy::BoundedAllocation,
    )?;
    Ok(())
}
