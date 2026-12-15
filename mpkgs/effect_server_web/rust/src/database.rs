//! Optional SQL database readiness and sync observation (`#[cfg(feature = "sqlx-turso")]`).
//!
//! Wraps untouched `crates/effect_server_web::database::{readiness_prepared, sync}` and
//! `effect_sql::kernel::SqlKernel::session` over the shared `SqlClient` / `SqlKernel`
//! borrowed from `mpkgs/effect_sql`:
//! - Zero duplicate pools.
//! - Zero unframed `effect! { run_cancellable; ... }` global-heap execution: every probe runs
//!   on regional `RunFrames` + `EffectConstruction` pre-allocated in `WebRuntimeHandle`'s
//!   `REGION_WEB_HOST_EXT` partition via
//!   `SharedTokioHandle::run_effect_cancellable_blocking_with_frames`.
//! - Zero `Arc<tokio::sync::Mutex<...>>` cursor wrappers or unframed `effect_resource!` in
//!   `probe_sql_kernel_readiness`.

use crate::WebRuntimeHandle;
use crate::abi::{WebSqlSyncObservation, WebStatus};
use crate::demand::{
    cancellation_pool_partition_demand, child_cancellation_groups_partition_demand,
    frame_pool_partition_demand, layout_envelope, slot_pool_partition_demand,
};
use crate::memory::REGION_WEB_HOST_EXT;
use core::future::Future;
use effect::memory::{FramePool, MemoryError, PreparedMemory, RunFrames, SlotPool};
use effect::{
    Cancellation, Effect, EffectConstruction, EffectEnvironment, Exit, NativeContext, effect,
    effect_future,
};
use effect_server_web::PartitionDemand;
use effect_server_web::database::SyncObservation;
use effect_sql::kernel::SqlKernel;
use effect_sql::sqlx::TursoConnection;
use effect_sql::{
    FreshStatement, NativeFuture, SqlClient, SqlError, SqlSession, SqlStatement, native_column_ref,
    sql,
};
use mojo_effect_bridge::tokio_runtime::SharedTokioHandle;
use std::alloc::Layout;
use std::num::NonZeroUsize;
use std::sync::Arc;

/// Exact simultaneous recipe frames consumed by one `probe_sql_kernel_readiness` call.
const SQL_PROBE_RECIPE_FRAMES_PER_OP: usize = 1;

/// Exact outer combinator work frames per SQL probe (`evaluate_frames` 3 + `bind` 3 + `effect_sync!` 5).
const SQL_PROBE_OUTER_WORK_FRAMES: usize = 11;

/// Exact cleanup frames per concurrent SQL probe.
const SQL_PROBE_CLEANUP_FRAMES_PER_OP: usize = 5;

/// Cancellation listener capacity per SQL probe cancellation slot.
const SQL_PROBE_CANCEL_LISTENERS: usize = 1;

/// Function-pointer witness matching `effect_server_web::database::sync`'s native callback signature.
type SyncNativeWitness = for<'a> fn(&'a mut TursoConnection) -> NativeFuture<'a, SyncObservation>;

/// Minimal cancellable Effect environment for SQL readiness and sync probes.
#[derive(EffectEnvironment)]
#[effect_environment(cancellation = cancellation)]
pub(crate) struct SqlProbeEnv {
    cancellation: Cancellation,
}

/// Combine primary SQL operation outcome with cleanup close outcome into a single `SqlError`.
#[allow(clippy::result_large_err)]
fn combine_sql_cleanup<T>(
    primary: Result<T, SqlError>,
    cleanup: Result<(), SqlError>,
) -> Result<T, SqlError> {
    match (primary, cleanup) {
        (Ok(val), Ok(())) => Ok(val),
        (Err(primary_err), Ok(())) => Err(primary_err),
        (Ok(_), Err(cleanup_err)) => Err(SqlError::Cleanup {
            primary: None,
            cleanup: Box::new(cleanup_err),
        }),
        (Err(primary_err), Err(cleanup_err)) => Err(SqlError::Cleanup {
            primary: Some(Box::new(primary_err)),
            cleanup: Box::new(cleanup_err),
        }),
    }
}

/// Acquire a native session, run `SELECT 1 AS ready`, and close cursor then session on every path.
async fn kernel_readiness_future(kernel: SqlKernel) -> Exit<bool, SqlError> {
    let session = match kernel.session().await {
        Ok(s) => s,
        Err(err) => return Exit::Fail(err),
    };
    let query_result = async {
        let statement = sql! { text: "SELECT 1 AS ready", }?;
        let mut cursor = session.incremental_cursor(statement).await?;
        let row_result = cursor.next_row().await;
        let close_cursor = cursor.close().await;
        let ready = match row_result {
            Ok(Some(row)) => native_column_ref::<i64>(&row, "ready")
                .map(|val| val == 1)
                .map_err(SqlError::Decode),
            Ok(None) => Err(SqlError::RowAbsent),
            Err(err) => Err(err),
        };
        combine_sql_cleanup(ready, close_cursor)
    }
    .await;
    let close_session = session.close().await;
    match combine_sql_cleanup(query_result, close_session) {
        Ok(ready) => Exit::Success(ready),
        Err(err) => Exit::Fail(err),
    }
}

/// Exact compiler-derived `(recipe_layout, [pending_layout, completion_layout])` for
/// `kernel_readiness_future` executed via `effect_future! { exit_with_context; storage: ..., ... }`.
fn kernel_readiness_layouts() -> (Layout, [Layout; 2]) {
    fn measure<P>(_: fn(SqlKernel) -> P) -> (Layout, [Layout; 2])
    where
        P: Future<Output = Exit<bool, SqlError>> + Send + 'static,
    {
        #[allow(clippy::empty_loop, clippy::needless_pass_by_value)]
        const fn witness<Fut>(_: Arc<SqlProbeEnv>, _: NativeContext) -> Fut
        where
            Fut: Future<Output = Exit<bool, SqlError>> + Send + 'static,
        {
            loop {}
        }
        let recipe = Layout::new::<(SqlKernel, fn(MemoryError) -> SqlError)>();
        let layouts: [Layout; 2] =
            Effect::<bool, SqlError, SqlProbeEnv>::stored_exit_future_with_context_layouts(
                &(witness::<P> as fn(Arc<SqlProbeEnv>, NativeContext) -> P),
            )
            .into();
        (recipe, layouts)
    }
    measure(kernel_readiness_future)
}

/// Exact compiler-derived work-frame layout for `readiness_prepared`, `sync`, and
/// `probe_sql_kernel_readiness` (zero magic numbers or probing).
///
/// # Errors
/// Returns `MemoryError` if any layout calculation overflows.
pub(crate) fn sql_probe_work_frame_layout() -> Result<Layout, MemoryError> {
    let atomic_frame =
        SqlClient::query_into_rows_atomic_frame_demand::<i64, SqlProbeEnv>().maximum_layout()?;
    let first_read = SqlClient::first_prepared_read_demand::<
        FreshStatement,
        fn() -> Result<SqlStatement, SqlError>,
        i64,
        SqlProbeEnv,
    >()?
    .maximum_work_layout()?;
    let sync_session = SqlClient::with_session_demand::<
        fn(SqlSession) -> Effect<SyncObservation, SqlError, SqlProbeEnv>,
        SyncObservation,
        SqlProbeEnv,
    >()?
    .maximum_work_layout()?;
    let sync_native =
        SqlSession::native_demand::<SyncNativeWitness, SyncObservation, SqlProbeEnv>()?
            .maximum_work_layout()?;
    let (_, [kernel_pending, kernel_completion]) = kernel_readiness_layouts();
    let [owned_bool_driver, owned_bool_completion] =
        Effect::<bool, SqlError, SqlProbeEnv>::owned_run_work_layouts();
    let [owned_sync_driver, owned_sync_completion] =
        Effect::<SyncObservation, SqlError, SqlProbeEnv>::owned_run_work_layouts();
    layout_envelope(&[
        atomic_frame,
        first_read,
        sync_session,
        sync_native,
        kernel_pending,
        kernel_completion,
        owned_bool_driver,
        owned_bool_completion,
        owned_sync_driver,
        owned_sync_completion,
        Effect::<bool, SqlError, SqlProbeEnv>::sync_execution_layout()?,
        Effect::<Option<i64>, SqlError, SqlProbeEnv>::sync_execution_layout()?,
        Effect::<SyncObservation, SqlError, SqlProbeEnv>::sync_execution_layout()?,
        Effect::<(), SqlError, SqlProbeEnv>::sync_execution_layout()?,
    ])
}

/// Exact compiler-derived cleanup-frame layout for SQL probe `RunFrames.cleanup`.
///
/// # Errors
/// Returns `MemoryError` if any layout calculation overflows.
pub(crate) fn sql_probe_cleanup_frame_layout() -> Result<Layout, MemoryError> {
    let atomic_demand = SqlClient::query_into_rows_atomic_frame_demand::<i64, SqlProbeEnv>();
    let first_read = SqlClient::first_prepared_read_demand::<
        FreshStatement,
        fn() -> Result<SqlStatement, SqlError>,
        i64,
        SqlProbeEnv,
    >()?;
    let (_, [kernel_pending, kernel_completion]) = kernel_readiness_layouts();
    layout_envelope(&[
        atomic_demand.outer_completion,
        atomic_demand.cursor_instrumentation.maximum_layout()?,
        first_read.outer_completion,
        kernel_pending,
        kernel_completion,
        Effect::<bool, SqlError, SqlProbeEnv>::sync_execution_layout()?,
        Effect::<SyncObservation, SqlError, SqlProbeEnv>::sync_execution_layout()?,
        Effect::<(), SqlError, SqlProbeEnv>::sync_execution_layout()?,
    ])
}

/// Exact per-probe work frame count derived from `PreparedSqlFrameDemand::work_frames()`.
fn sql_probe_work_frames_per_op() -> Result<usize, MemoryError> {
    SqlClient::query_into_rows_atomic_frame_demand::<i64, SqlProbeEnv>()
        .work_frames()
        .checked_add(SQL_PROBE_OUTER_WORK_FRAMES)
        .ok_or(MemoryError::ArithmeticOverflow)
}

/// Exact fresh-partition demand in `REGION_WEB_HOST_EXT` for `concurrency` simultaneous
/// `effect_web_sql_*` readiness and sync probes (zero magic numbers).
///
/// # Errors
/// Returns `MemoryError` on layout or arithmetic overflow.
pub(crate) fn sql_probe_partition_demand(
    concurrency: usize,
) -> Result<PartitionDemand, MemoryError> {
    let Some(concurrency_nz) = NonZeroUsize::new(concurrency) else {
        return Ok(PartitionDemand::ZERO);
    };
    let (recipe_layout, _) = kernel_readiness_layouts();
    let recipe_frames = concurrency
        .checked_mul(SQL_PROBE_RECIPE_FRAMES_PER_OP)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let work_frames = concurrency
        .checked_mul(sql_probe_work_frames_per_op()?)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let cleanup_frames = concurrency
        .checked_mul(SQL_PROBE_CLEANUP_FRAMES_PER_OP)
        .ok_or(MemoryError::ArithmeticOverflow)?;

    slot_pool_partition_demand::<()>(concurrency)?
        .checked_add(frame_pool_partition_demand(
            recipe_frames,
            recipe_layout,
            0,
        )?)?
        .checked_add(frame_pool_partition_demand(
            work_frames,
            sql_probe_work_frame_layout()?,
            0,
        )?)?
        .checked_add(frame_pool_partition_demand(
            cleanup_frames,
            sql_probe_cleanup_frame_layout()?,
            0,
        )?)?
        .checked_add(cancellation_pool_partition_demand(
            concurrency,
            SQL_PROBE_CANCEL_LISTENERS,
        )?)?
        .checked_add(child_cancellation_groups_partition_demand(
            concurrency,
            SQL_PROBE_CANCEL_LISTENERS,
            concurrency_nz,
            NonZeroUsize::MIN,
        )?)
}

/// Regional `RunFrames` and `EffectConstruction` storage owned by `WebRuntimeHandle`
/// for executing `effect_web_sql_*` probes without global-heap frame allocations.
pub(crate) struct SqlProbeStorage {
    permits: SlotPool<'static, ()>,
    construction: EffectConstruction<SqlProbeEnv, SqlError>,
    frames: RunFrames,
    _recipes: FramePool<'static>,
}

impl SqlProbeStorage {
    /// Prepare regional SQL probe storage inside `REGION_WEB_HOST_EXT` for `concurrency`
    /// simultaneous probes.
    ///
    /// # Errors
    /// Propagates `MemoryError` if `REGION_WEB_HOST_EXT` lacks capacity or `concurrency == 0`.
    pub(crate) fn prepare(
        memory: &PreparedMemory<'static>,
        concurrency: usize,
    ) -> Result<Self, MemoryError> {
        let concurrency_nz = NonZeroUsize::new(concurrency).ok_or(MemoryError::InvalidLayout)?;
        let (recipe_layout, _) = kernel_readiness_layouts();
        let recipe_frames = concurrency
            .checked_mul(SQL_PROBE_RECIPE_FRAMES_PER_OP)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let work_frames = concurrency
            .checked_mul(sql_probe_work_frames_per_op()?)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let cleanup_frames = concurrency
            .checked_mul(SQL_PROBE_CLEANUP_FRAMES_PER_OP)
            .ok_or(MemoryError::ArithmeticOverflow)?;

        let permits = memory.slots(REGION_WEB_HOST_EXT, concurrency, |_| Ok(()))?;
        let recipes = memory.frames(REGION_WEB_HOST_EXT, recipe_frames, recipe_layout)?;
        let construction = effect! {
            construction;
            pool: &recipes,
            on_capacity: SqlError::Memory,
        }?;
        let work = memory.frames(
            REGION_WEB_HOST_EXT,
            work_frames,
            sql_probe_work_frame_layout()?,
        )?;
        let cleanup = memory.frames(
            REGION_WEB_HOST_EXT,
            cleanup_frames,
            sql_probe_cleanup_frame_layout()?,
        )?;
        let frames = RunFrames::new(work, cleanup)?
            .with_cancellation(
                memory,
                REGION_WEB_HOST_EXT,
                concurrency,
                SQL_PROBE_CANCEL_LISTENERS,
            )?
            .with_child_cancellation_groups(
                memory,
                REGION_WEB_HOST_EXT,
                concurrency,
                SQL_PROBE_CANCEL_LISTENERS,
                concurrency_nz,
                NonZeroUsize::MIN,
            )?;
        Ok(Self {
            permits,
            construction,
            frames,
            _recipes: recipes,
        })
    }

    /// Execute an already-constructed SQL `Effect` while the caller holds a permit.
    fn run_permitted<A: Send + 'static>(
        &self,
        tokio: &SharedTokioHandle,
        eff: &Effect<A, SqlError, SqlProbeEnv>,
    ) -> Result<A, WebStatus> {
        let frames = self.frames.try_clone().map_err(WebStatus::from_memory)?;
        let cancellation = tokio
            .cancellation
            .try_clone()
            .map_err(WebStatus::from_memory)?;
        let env = Arc::new(SqlProbeEnv { cancellation });
        match tokio.run_effect_cancellable_blocking_with_frames(eff, env, frames) {
            Exit::Success(val) => Ok(val),
            Exit::Fail(err) => Err(map_sql_error(&err)),
            Exit::Die(_) | Exit::Interrupted | Exit::FinalizationFailed(_) => {
                Err(WebStatus::Defect)
            }
        }
    }
}

/// Map an `effect_sql::SqlError` exhaustively into C-ABI `WebStatus`.
const fn map_sql_error(err: &SqlError) -> WebStatus {
    match err {
        SqlError::Memory(mem) => WebStatus::from_memory(*mem),
        SqlError::Configuration(_)
        | SqlError::Identifier(_)
        | SqlError::Binding(_)
        | SqlError::Provider(_)
        | SqlError::RowAbsent
        | SqlError::Decode(_)
        | SqlError::PreparedRow(_)
        | SqlError::RowLimit { .. }
        | SqlError::PreparedStatement(_)
        | SqlError::InactiveSession
        | SqlError::CommitOutcomeUnknown(_)
        | SqlError::Cleanup { .. }
        | SqlError::Migration { .. }
        | SqlError::MaintenanceRequired
        | SqlError::ReplicaNotAuthoritative
        | SqlError::NativeInvocation(_)
        | SqlError::Consumed => WebStatus::SqlFailed,
    }
}

/// Execute untouched `effect_server_web::database::readiness_prepared` over a shared `&SqlClient`
/// using regional `RunFrames` from `runtime`.
///
/// # Errors
/// Returns `WebStatus::SqlFailed` on SQL/provider error, `WebStatus::Memory*` on regional refusal
/// (including `MemoryNoSlot` when `sql_probe_concurrency == 0`), or `WebStatus::Defect` on
/// interruption/defect.
pub fn probe_sql_client_readiness(
    runtime: &WebRuntimeHandle,
    tokio: &SharedTokioHandle,
    client: &SqlClient,
) -> Result<bool, WebStatus> {
    let storage = runtime.sql_probe_storage().ok_or(WebStatus::MemoryNoSlot)?;
    let _permit = storage
        .permits
        .try_checkout()
        .map_err(WebStatus::from_memory)?;
    let eff = effect_server_web::database::readiness_prepared::<SqlProbeEnv>(client);
    storage.run_permitted(tokio, &eff)
}

/// Execute a framed `SELECT 1 AS ready` readiness probe via `SqlKernel`.
///
/// Uses untouched `SqlKernel::session` and `NativeSession::incremental_cursor` on regional
/// `EffectConstruction` and `RunFrames` from `runtime`.
///
/// # Errors
/// Returns `WebStatus::SqlFailed` or `WebStatus::Memory*` if session acquisition, query
/// execution, decoding, or session close fails.
pub fn probe_sql_kernel_readiness(
    runtime: &WebRuntimeHandle,
    tokio: &SharedTokioHandle,
    kernel: &SqlKernel,
) -> Result<bool, WebStatus> {
    let storage = runtime.sql_probe_storage().ok_or(WebStatus::MemoryNoSlot)?;
    // Declared before `eff` so `eff` releases its recipe frame before `_permit` drops.
    let _permit = storage
        .permits
        .try_checkout()
        .map_err(WebStatus::from_memory)?;
    let owned_kernel = kernel.clone();
    let eff: Effect<bool, SqlError, SqlProbeEnv> = effect_future! {
        exit_with_context;
        storage: &storage.construction,
        body: move |_env: Arc<SqlProbeEnv>, _ctx: NativeContext| {
            kernel_readiness_future(owned_kernel.clone())
        },
    };
    storage.run_permitted(tokio, &eff)
}

/// Execute untouched `effect_server_web::database::sync` over a shared `&SqlClient`
/// using regional `RunFrames` from `runtime`.
///
/// # Errors
/// Returns `WebStatus::SqlFailed` if sync stats are unsupported or fail on the connection,
/// or `WebStatus::Memory*` on regional frame refusal.
pub fn query_sql_sync_observation(
    runtime: &WebRuntimeHandle,
    tokio: &SharedTokioHandle,
    client: &SqlClient,
) -> Result<WebSqlSyncObservation, WebStatus> {
    let storage = runtime.sql_probe_storage().ok_or(WebStatus::MemoryNoSlot)?;
    let _permit = storage
        .permits
        .try_checkout()
        .map_err(WebStatus::from_memory)?;
    let eff = effect_server_web::database::sync::<SqlProbeEnv>(client);
    let obs = storage.run_permitted(tokio, &eff)?;
    let (last_pull_unix_seconds, has_last_pull) =
        obs.last_pull_unix_seconds.map_or((0, 0), |ts| (ts, 1));
    let (last_push_unix_seconds, has_last_push) =
        obs.last_push_unix_seconds.map_or((0, 0), |ts| (ts, 1));
    Ok(WebSqlSyncObservation {
        cdc_operations: obs.cdc_operations,
        main_wal_bytes: obs.main_wal_bytes,
        revert_wal_bytes: obs.revert_wal_bytes,
        network_sent_bytes: obs.network_sent_bytes,
        network_received_bytes: obs.network_received_bytes,
        last_pull_unix_seconds,
        last_push_unix_seconds,
        has_last_pull,
        has_last_push,
        pad0: [0; 6],
    })
}
