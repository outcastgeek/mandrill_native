//! Builds the inert `effect_server::Server<AsgiBridgeError, AsgiBridgeEnv>` and
//! `PreparedServer` completely funded by the consumer's dedicated Rust segment.

use crate::abi::{
    ASGI_PROTO_HTTP1, ASGI_PROTO_HTTP1_AND_HTTP2, ASGI_PROTO_HTTP2, ASGI_SCOPE_HTTP,
    ASGI_SCOPE_WEBSOCKET, AsgiAppVTable, AsgiHostCapacities, AsgiQuickReply, AsgiStatus,
    AsgiTokioConfig,
};
use crate::demand::{HTTP2_MAX_WINDOW_BYTES, map_config_or_memory, validate_host_capacities};
use crate::driver_future::MojoEffectFuture;
use crate::extension_hooks::{
    AsgiBridgeEnv, AsgiBridgeError, AsgiExtensionList, MatchedRouteId, OwnedExtensionEntry,
    attach_multi_set_cookie_preservation, stash_extra_set_cookies,
};
use crate::http_bridge::{
    AsgiInvocation, BorrowedScope, CommittedResponse, HttpInvocation, ScopeMetadata,
    SyncFastInvocation, build_quick_reply_response, drop_unused_quick_reply,
};
use crate::input_bridge::input_child_task_layouts;
use crate::memory_bridge::{REGION_BODIES, REGION_HOST_META, REGION_REQUESTS};
use crate::routing::{MatchedRouteCaptures, RouteCaptureValues, attach_matched_route_id_promoter};
use crate::wake_bridge::WakeBridge;
use crate::ws_bridge::{
    AsgiUpgradeSlot, WsConnectionCounter, WsInvocation, install_catch_all_ws_extractor,
    prepare_websocket_options,
};
use core::future::Future;
use core::pin::Pin;
use core::task::Poll;
use effect::memory::{
    Bytes as MemBytes, MemoryError, PreparedMemory, RegionAllocator, RegionalOwner, RunFrames,
};
use effect::{
    Cancellation, Effect, EffectConstruction, Exit, NativeContext, PanicMessageOverflow,
    PreparedCleanupConfig, PreparedCleanupPool, PreparedPanicConfig, PreparedPanicPool,
    PreparedScopeClose, PreparedScopeLimits, PreparedScopePool, PreparedScopedExecution,
    PreparedSemaphore, ProviderAdmission, effect, effect_drop_guard, effect_from_result,
    effect_future, effect_map, effect_scope, effect_sync, service,
};
use effect_server::native::axum::body::Body;
use effect_server::native::axum::extract::ws::WebSocketUpgrade;
use effect_server::native::bytes::Bytes;
use effect_server::native::http::{self, StatusCode};
use effect_server::{
    BodyPolicy, BodyStatus, Endpoint, HostPolicy, HttpProtocols, PreparedConnectionTaskDemand,
    PreparedEndpointBytePools, PreparedHostCapacity, PreparedHostExecutionDemand,
    PreparedHttp1Limits, PreparedHttp2Limits, PreparedHttpLimits, PreparedHttpTimeouts,
    PreparedNativeBytesCapacity, PreparedNativeBytesPool, PreparedRequestControlCapacity,
    PreparedRequestStorageCapacity, PreparedRequestStoragePool, PreparedResponseHeadersPool,
    PreparedResponseLimits, PreparedServer, Reply, Request, ServerError, StaticOverloadReply,
    WebSocketOptions, endpoint, reply, router, server,
};
use effect_tokio::{RuntimeOwner, TokioProviders};
use mojo_effect_bridge::allocator::StackIpBuf;
use std::alloc::Layout;
use std::net::SocketAddr;
use std::num::NonZeroUsize;
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Duration;
use tokio::sync::oneshot;

/// Concurrent request records per HTTP/1.1 connection per RFC 9112 §9.3
/// (1 active request + 1 keep-alive draining/retiring request).
const HTTP1_KEEPALIVE_REQUESTS_PER_CONNECTION: usize = 2;
/// Exact frames reserved from `PreparedScopePool::callbacks` by `PreparedScopeOwner::scoped_with`
/// (`CloseFrames::reserve` in `crates/effect/src/scope/prepared/start.rs`: `body`, `close`,
/// `waiter.pending`, `waiter.wait`).
const PREPARED_OWNER_CLOSE_FRAMES: usize = 4;
/// Additional prepared cancellation listeners attached per request by ASGI's own drivers and
/// middleware beyond `PreparedHostExecutionDemand::cancellation_listeners_per_slot`:
/// `1` (`MojoEffectFuture::start_driver`) + `1` (`run_remaining_driver` in `fork_streaming_driver`)
/// + `1` (`run_asgi_endpoint` `effect_future!`) + `1` (request-scoped middleware/OTel `effect_future!`).
const ASGI_EXTRA_CANCEL_LISTENERS_PER_SLOT: usize = 4;
/// Work frames for one forked ASGI streaming/WebSocket driver scope:
/// `3` (`scope::fork`) + `7` (`drive_forked_asgi_driver` `prepare_native` + `FutureReservation`)
/// + `7` (`run_finish_work` `prepare_native` + `FutureReservation`).
const ASGI_DRIVER_WORK_FRAMES: usize = 17;
/// Protected cleanup frames for one forked ASGI streaming/WebSocket driver teardown (`run_finish_work`).
const ASGI_DRIVER_CLEANUP_FRAMES: usize = 7;
/// Unprotected work frames for the host-runner `wait_and_drain` + `effect_map!` wrapper
/// (`7` `wait_and_drain` future + `2` `effect_map!` + `2` `flat_map` = `11`), active even when
/// `enable_lifespan == 0`.
const ASGI_HOST_RUNNER_WAIT_WORK_FRAMES: usize = 11;
/// Additional unprotected work frames when `enable_lifespan == 1` (`effect_scope!` `7`
/// + `fork_lifespan` `3` + `ls_effect` `7` + 2 `flat_map` `4` = `21`).
const ASGI_LIFESPAN_WORK_FRAMES: usize = 21;
/// Per-request recipe frame for one scoped input child `Effect` task (`native_once_in_args`: form,
/// accounted multipart, or streaming multipart — mutually exclusive under `BodyClaimed`).
const ASGI_INPUT_CHILD_RECIPES: usize = 1;
/// Per-request `RunFrames::work` frames for one scoped input child `Effect` task running via
/// `run_cancellable_with_frames` (`3` runner frames + `7` `prepare_native` + `FutureReservation`).
const ASGI_INPUT_CHILD_WORK_FRAMES: usize = 10;
/// Per-request `RunFrames::cleanup` frames for one scoped input child `Effect` task teardown.
const ASGI_INPUT_CHILD_CLEANUP_FRAMES: usize = 4;
/// Per-request detached cancellation slot checked out by `run_cancellable_with_frames`.
const ASGI_INPUT_CHILD_DETACHED_CANCELS: usize = 1;

/// Combine layouts into the minimal padded envelope layout covering every input size and alignment.
///
/// # Errors
/// Returns `MemoryError::InvalidLayout` if the resulting size/alignment cannot form a valid `Layout`.
pub(crate) fn layout_envelope(layouts: &[Layout]) -> Result<Layout, MemoryError> {
    let mut size = 0usize;
    let mut align = 1usize;
    for layout in layouts {
        if layout.size() > size {
            size = layout.size();
        }
        if layout.align() > align {
            align = layout.align();
        }
    }
    Layout::from_size_align(size, align)
        .map(|layout| layout.pad_to_align())
        .map_err(|_| MemoryError::InvalidLayout)
}

/// Compiler-derived `(pending, complete)` `RunFrames::work` layouts for a named contextual `async fn`.
pub(crate) const fn stored_future_layouts<Arg, Out, P>(
    _: fn(Arg, Arc<AsgiBridgeEnv>, NativeContext) -> P,
) -> [Layout; 2]
where
    Arg: Send + 'static,
    Out: Send + 'static,
    P: Future<Output = Exit<Out, AsgiBridgeError>> + Send + 'static,
{
    #[allow(clippy::empty_loop)]
    const fn witness<Out, P>(_: Arc<AsgiBridgeEnv>, _: NativeContext) -> P
    where
        Out: Send + 'static,
        P: Future<Output = Exit<Out, AsgiBridgeError>> + Send + 'static,
    {
        loop {}
    }
    let (pending, complete) =
        Effect::<Out, AsgiBridgeError, AsgiBridgeEnv>::stored_exit_future_with_context_layouts(
            &(witness::<Out, P> as fn(Arc<AsgiBridgeEnv>, NativeContext) -> P),
        );
    #[allow(clippy::tuple_array_conversions)]
    [pending, complete]
}

/// Compute bounded `PreparedHostCapacity` deterministically from validated `AsgiHostCapacities`
/// without silent clamps or hardcoded stream limits.
///
/// # Errors
/// Returns `MemoryError::InvalidLayout` for invalid capacities or `MemoryError::ArithmeticOverflow`.
pub fn prepared_host_capacity(
    cap: &AsgiHostCapacities,
) -> Result<PreparedHostCapacity, MemoryError> {
    validate_host_capacities(cap)?;
    let connections =
        usize::try_from(cap.max_connections).map_err(|_| MemoryError::ArithmeticOverflow)?;
    let max_reqs = usize::try_from(cap.max_concurrent_requests)
        .map_err(|_| MemoryError::ArithmeticOverflow)?;
    let h2_enabled = (cap.protocols & ASGI_PROTO_HTTP2) != 0;
    let requests_per_connection = if h2_enabled {
        max_reqs
    } else if max_reqs == 1 {
        1
    } else {
        HTTP1_KEEPALIVE_REQUESTS_PER_CONNECTION
    };
    let request_slots = connections
        .checked_mul(requests_per_connection)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let children_per_connection = requests_per_connection
        .checked_mul(PreparedConnectionTaskDemand::MIN_CONTEXTS)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let terminal_origins = if request_slots >= max_reqs {
        request_slots
    } else {
        max_reqs
    };
    Ok(PreparedHostCapacity {
        connections,
        requests_per_connection,
        children_per_connection,
        terminal_origins,
    })
}

/// Compute explicit `PreparedRequestControlCapacity` paired with `PreparedHostCapacity` for
/// `server! { ... request_controls: ..., }` and `demand.rs`.
///
/// # Errors
/// Returns `MemoryError::ArithmeticOverflow` if request-slot or body-record counts overflow.
pub fn prepared_request_control_capacity(
    host_cap: PreparedHostCapacity,
) -> Result<PreparedRequestControlCapacity, MemoryError> {
    let request_slots = host_cap
        .connections
        .checked_mul(host_cap.requests_per_connection)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let body_records = request_slots
        .checked_mul(PreparedHostExecutionDemand::BODY_RECORDS_PER_REQUEST)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    Ok(PreparedRequestControlCapacity {
        inner_responses: 1,
        classification_receivers: 3,
        classification_versions: 3,
        selection_receivers: 2,
        selection_versions: 2,
        body_records,
        body_listeners: PreparedConnectionTaskDemand::MIN_LISTENERS,
    })
}

/// Compute validated `PreparedHttp2Limits` from consumer capacities, rejecting RFC 9113 §6.9.1
/// flow-control window overflow instead of silently clamping.
///
/// # Errors
/// Returns `MemoryError::InvalidLayout` if stream or connection windows exceed `HTTP2_MAX_WINDOW_BYTES`.
pub(crate) fn compute_http2_limits(
    cap: &AsgiHostCapacities,
    host_cap: PreparedHostCapacity,
) -> Result<Option<PreparedHttp2Limits>, MemoryError> {
    if (cap.protocols & ASGI_PROTO_HTTP2) == 0 {
        return Ok(None);
    }
    let chunk_u32 = cap.max_body_chunk_bytes;
    let stream_window_u64 = u64::from(chunk_u32)
        .checked_mul(u64::from(cap.body_frames_per_request))
        .ok_or(MemoryError::InvalidLayout)?;
    if stream_window_u64 > u64::from(HTTP2_MAX_WINDOW_BYTES) {
        return Err(MemoryError::InvalidLayout);
    }
    let stream_window_bytes =
        u32::try_from(stream_window_u64).map_err(|_| MemoryError::InvalidLayout)?;
    let reqs_per_conn =
        u64::try_from(host_cap.requests_per_connection).map_err(|_| MemoryError::InvalidLayout)?;
    let conn_window_u64 = u64::from(stream_window_bytes)
        .checked_mul(reqs_per_conn)
        .ok_or(MemoryError::InvalidLayout)?;
    if conn_window_u64 > u64::from(HTTP2_MAX_WINDOW_BYTES) {
        return Err(MemoryError::InvalidLayout);
    }
    let connection_window_bytes =
        u32::try_from(conn_window_u64).map_err(|_| MemoryError::InvalidLayout)?;
    let max_send_buffer_bytes =
        usize::try_from(stream_window_bytes).map_err(|_| MemoryError::InvalidLayout)?;
    Ok(Some(PreparedHttp2Limits {
        max_header_list_bytes: cap.max_response_header_bytes,
        max_frame_bytes: chunk_u32,
        stream_window_bytes,
        connection_window_bytes,
        max_send_buffer_bytes,
    }))
}

/// Single-source-of-truth slot counts and compiler-derived frame layouts for `HostExecutionStorage`,
/// derived from `PreparedServer::host_execution_demand` and shared by `demand.rs` and
/// `HostExecutionStorage::prepare` with zero magic numbers.
#[derive(Clone, Copy, Debug)]
pub(crate) struct HostExecutionCounts {
    /// Total simultaneous scopes in `PreparedScopePool`.
    pub(crate) scopes_count: usize,
    /// Root finalizer and detached segment limits per scope.
    pub(crate) scope_limits: PreparedScopeLimits,
    /// `EffectConstruction` recipe frame count.
    pub(crate) recipe_slots: usize,
    /// `RunFrames::work` frame count.
    pub(crate) work_slots: usize,
    /// `RunFrames::cleanup` frame count.
    pub(crate) cleanup_frame_slots: usize,
    /// `PreparedScopePool` callback frame count.
    pub(crate) callback_slots: usize,
    /// Shared `PreparedCleanupPool` buffer & frame count (shared between scopes and `PreparedServer`).
    pub(crate) cleanup_buffers: usize,
    /// Retained failure entries per cleanup buffer.
    pub(crate) cleanup_entries_per_buffer: usize,
    /// Return listeners subscribed on `PreparedCleanupConfig`.
    pub(crate) cleanup_return_listeners: usize,
    /// Detached cancellation slots in `RunFrames`.
    pub(crate) detached_cancel_slots: usize,
    /// Child cancellation nodes in `RunFrames`.
    pub(crate) child_cancel_nodes: usize,
    /// Child cancellation parent groups in `RunFrames`.
    pub(crate) child_cancel_groups: usize,
    /// Child cancellation links per parent group in `RunFrames`.
    pub(crate) child_cancel_links_per_group: usize,
    /// Cancellation listeners per slot in `RunFrames`.
    pub(crate) cancel_listeners_per_slot: usize,
    /// `PreparedPanicPool` diagnostic slots.
    pub(crate) panic_slots: usize,
    /// UTF-8 byte budget per panic slot derived from `AsgiTokioConfig::diag_bytes_per_message`.
    pub(crate) panic_message_bytes: usize,
    /// Result frames for `PreparedServer::with_host`.
    pub(crate) result_frames: usize,
    /// Exact compiler-derived recipe frame layout.
    pub(crate) recipe_frame_layout: Layout,
    /// Exact compiler-derived `RunFrames::work` frame layout.
    pub(crate) work_frame_layout: Layout,
    /// Exact compiler-derived `RunFrames::cleanup` frame layout.
    pub(crate) cleanup_run_frame_layout: Layout,
    /// Exact compiler-derived `PreparedScopePool` callback frame layout.
    pub(crate) scope_callback_frame_layout: Layout,
    /// Exact `PreparedCleanupPool::<AsgiBridgeError>::frame_layout()`.
    pub(crate) cleanup_frame_layout: Layout,
    /// Exact `PreparedServer::result_frame_layout::<()>()`.
    pub(crate) result_frame_layout: Layout,
}

/// Compiler-derived frame layout bundle combining `effect_server` host layouts with ASGI futures.
struct ExecutionLayoutSet {
    /// Combined `EffectConstruction` recipe frame layout.
    recipe: Layout,
    /// Combined `RunFrames::work` frame layout.
    work: Layout,
    /// Combined `RunFrames::cleanup` frame layout.
    cleanup_run: Layout,
    /// Combined `PreparedScopePool` callback frame layout.
    scope_callback: Layout,
}

/// Combine `PreparedHostExecutionDemand` layouts with compiler-measured ASGI endpoint and host-runner
/// future layouts.
fn compute_execution_layouts(
    base: &PreparedHostExecutionDemand,
) -> Result<ExecutionLayoutSet, MemoryError> {
    let (ep_work, ep_cleanup) = endpoint_execution_layouts()?;
    let (in_recipe, in_work) = input_child_task_layouts()?;
    let (hr_work, hr_cleanup) = crate::host_runner::host_runner_execution_layouts()?;
    let status_close = PreparedScopeClose::<AsgiStatus, AsgiBridgeError, ()>::demand(
        base.scope_limits.finalizers,
    )?;
    let [status_work_pending, status_work_complete] =
        Effect::<AsgiStatus, AsgiBridgeError, AsgiBridgeEnv>::owned_run_work_layouts();
    let recipe = layout_envelope(&[
        base.recipe_frame_layout,
        Effect::<AsgiStatus, AsgiBridgeError, AsgiBridgeEnv>::owned_run_frame_layout(),
        crate::host_runner::lifespan_scope_capture_layout(),
        in_recipe,
    ])?;
    let work = layout_envelope(&[
        base.work_frame_layout,
        ep_work,
        in_work,
        hr_work,
        status_close.frame_layout,
        status_work_pending,
        status_work_complete,
    ])?;
    let cleanup_run = layout_envelope(&[
        base.cleanup_run_frame_layout,
        work,
        ep_cleanup,
        hr_cleanup,
        status_close.cleanup_frame_layout,
        status_close.frame_layout,
    ])?;
    let scope_callback =
        layout_envelope(&[base.scope_callback_frame_layout, status_close.frame_layout])?;
    Ok(ExecutionLayoutSet {
        recipe,
        work,
        cleanup_run,
        scope_callback,
    })
}

/// Derive the request-gated `PreparedHostCapacity` used for `HostExecutionStorage` sizing.
fn execution_host_capacity(conns: usize, reqs: usize) -> Result<PreparedHostCapacity, MemoryError> {
    // `PreparedRequestStoragePool` and `PreparedResponseHeadersPool` gate admission to at most
    // `reqs` simultaneous active requests across all `conns` connections.
    let exec_reqs_per_conn = reqs.div_ceil(conns);
    let exec_request_slots = conns
        .checked_mul(exec_reqs_per_conn)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let exec_children_per_conn = exec_reqs_per_conn
        .checked_mul(PreparedConnectionTaskDemand::MIN_CONTEXTS)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    Ok(PreparedHostCapacity {
        connections: conns,
        requests_per_connection: exec_reqs_per_conn,
        children_per_connection: exec_children_per_conn,
        terminal_origins: exec_request_slots,
    })
}

/// Additional slot deltas required for ASGI streaming driver scopes and optional lifespan scope.
struct AsgiExtraScopeDeltas {
    /// Additional scopes beyond `PreparedHostExecutionDemand::scopes`.
    scopes: usize,
    /// Additional recipe frames for ASGI drivers and lifespan.
    recipes: usize,
    /// Additional `RunFrames::work` frames for ASGI drivers and lifespan.
    work: usize,
    /// Additional `RunFrames::cleanup` frames for ASGI drivers and lifespan.
    cleanup_frames: usize,
    /// Additional `PreparedScopePool` callback frames for ASGI drivers and lifespan.
    callbacks: usize,
    /// Additional shared cleanup buffers for ASGI scopes.
    cleanup_buffers: usize,
    /// Additional detached cancellation slots for scoped per-request input child tasks.
    detached_cancels: usize,
    /// Additional child cancellation nodes for ASGI drivers and lifespan.
    child_cancel_nodes: usize,
    /// Additional panic slots for ASGI scopes.
    panic_slots: usize,
}

/// Compute exact ASGI streaming-driver, input child-task, and lifespan slot deltas from
/// `PreparedScopeClose`.
fn compute_asgi_extra_deltas(
    reqs: usize,
    driver_scopes: usize,
    lifespan_scopes: usize,
    finalizers: usize,
) -> Result<AsgiExtraScopeDeltas, MemoryError> {
    let close_demand = PreparedScopeClose::<(), AsgiBridgeError, ()>::demand(finalizers)?;
    let extra_scopes = driver_scopes
        .checked_add(lifespan_scopes)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let child_recipes = reqs
        .checked_mul(ASGI_INPUT_CHILD_RECIPES)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let child_work = reqs
        .checked_mul(ASGI_INPUT_CHILD_WORK_FRAMES)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let child_cleanup = reqs
        .checked_mul(ASGI_INPUT_CHILD_CLEANUP_FRAMES)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let detached_cancels = reqs
        .checked_mul(ASGI_INPUT_CHILD_DETACHED_CANCELS)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let recipes = driver_scopes
        .checked_mul(2)
        .and_then(|v| v.checked_add(lifespan_scopes.checked_mul(4)?))
        .and_then(|v| v.checked_add(child_recipes))
        .ok_or(MemoryError::ArithmeticOverflow)?;
    // Host-runner outer `effect_scope!` + lifespan runs on the unprotected `use_host` context
    // (`RunFrames::work`), while per-request `driver_scopes` are forked inside `run_asgi_endpoint`
    // under `connection`'s protected `effect_uninterruptible!` context (`RunFrames::cleanup`).
    let per_lifespan_work = close_demand
        .frames
        .checked_add(ASGI_LIFESPAN_WORK_FRAMES)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let work = ASGI_HOST_RUNNER_WAIT_WORK_FRAMES
        .checked_add(
            lifespan_scopes
                .checked_mul(per_lifespan_work)
                .ok_or(MemoryError::ArithmeticOverflow)?,
        )
        .and_then(|v| v.checked_add(child_work))
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let per_driver_cleanup = close_demand
        .frames
        .checked_add(ASGI_DRIVER_WORK_FRAMES)
        .and_then(|v| v.checked_add(ASGI_DRIVER_CLEANUP_FRAMES))
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let per_lifespan_cleanup = close_demand
        .frames
        .checked_add(ASGI_DRIVER_CLEANUP_FRAMES)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let cleanup_frames = driver_scopes
        .checked_mul(per_driver_cleanup)
        .and_then(|v| v.checked_add(lifespan_scopes.checked_mul(per_lifespan_cleanup)?))
        .and_then(|v| v.checked_add(child_cleanup))
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let callbacks = driver_scopes
        .checked_mul(PREPARED_OWNER_CLOSE_FRAMES)
        .and_then(|v| v.checked_add(lifespan_scopes.checked_mul(2)?))
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let cleanup_buffers = extra_scopes
        .checked_mul(close_demand.cleanup_sites)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let child_cancel_nodes = driver_scopes
        .checked_add(
            lifespan_scopes
                .checked_mul(2)
                .ok_or(MemoryError::ArithmeticOverflow)?,
        )
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let panic_per_extra = 2usize
        .checked_add(close_demand.panic_sites)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let panic_slots = extra_scopes
        .checked_mul(panic_per_extra)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    Ok(AsgiExtraScopeDeltas {
        scopes: extra_scopes,
        recipes,
        work,
        cleanup_frames,
        callbacks,
        cleanup_buffers,
        detached_cancels,
        child_cancel_nodes,
        panic_slots,
    })
}

impl HostExecutionCounts {
    /// Compute exact execution slot counts and compiler-derived layouts from consumer capacities
    /// and `PreparedServer::host_execution_demand`.
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` or `MemoryError::ArithmeticOverflow` on invalid counts.
    pub(crate) fn compute(
        tokio_cfg: &AsgiTokioConfig,
        cap: &AsgiHostCapacities,
        host_cap: PreparedHostCapacity,
    ) -> Result<Self, MemoryError> {
        let reqs = usize::try_from(cap.max_concurrent_requests)
            .map_err(|_| MemoryError::ArithmeticOverflow)?;
        let ws_conns = if cap.enable_websockets != 0 {
            usize::try_from(cap.max_ws_connections).map_err(|_| MemoryError::ArithmeticOverflow)?
        } else {
            0
        };
        let observers = usize::try_from(cap.max_scope_extensions)
            .map_err(|_| MemoryError::ArithmeticOverflow)?;
        crate::demand::validate_tokio_config(tokio_cfg)?;
        let panic_message_bytes = usize::try_from(tokio_cfg.diag_bytes_per_message)
            .map_err(|_| MemoryError::ArithmeticOverflow)?;

        let exec_host_cap = execution_host_capacity(host_cap.connections, reqs)?;
        let exec_controls = prepared_request_control_capacity(exec_host_cap)?;
        let base = PreparedServer::<AsgiBridgeError, AsgiBridgeEnv>::host_execution_demand_with_concurrency::<()>(
            exec_host_cap,
            exec_controls,
            observers,
            reqs,
        )?;
        let driver_scopes = reqs
            .checked_add(ws_conns)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let lifespan_scopes = usize::from(cap.enable_lifespan != 0);
        let extra = compute_asgi_extra_deltas(
            reqs,
            driver_scopes,
            lifespan_scopes,
            base.scope_limits.finalizers,
        )?;
        let layouts = compute_execution_layouts(&base)?;

        Ok(Self {
            scopes_count: base
                .scopes
                .checked_add(extra.scopes)
                .ok_or(MemoryError::ArithmeticOverflow)?,
            scope_limits: base.scope_limits,
            recipe_slots: base
                .recipe_frames
                .checked_add(extra.recipes)
                .ok_or(MemoryError::ArithmeticOverflow)?,
            work_slots: base
                .work_frames
                .checked_add(extra.work)
                .ok_or(MemoryError::ArithmeticOverflow)?,
            cleanup_frame_slots: base
                .cleanup_run_frames
                .checked_add(extra.cleanup_frames)
                .ok_or(MemoryError::ArithmeticOverflow)?,
            callback_slots: base
                .scope_callback_frames
                .checked_add(extra.callbacks)
                .ok_or(MemoryError::ArithmeticOverflow)?,
            cleanup_buffers: base
                .cleanup_buffers
                .checked_add(extra.cleanup_buffers)
                .ok_or(MemoryError::ArithmeticOverflow)?,
            cleanup_entries_per_buffer: base.cleanup_entries_per_buffer,
            cleanup_return_listeners: base.cleanup_return_listeners,
            detached_cancel_slots: base
                .detached_cancellation_slots
                .checked_add(extra.detached_cancels)
                .ok_or(MemoryError::ArithmeticOverflow)?,
            child_cancel_nodes: base
                .child_cancellation_nodes
                .checked_add(extra.child_cancel_nodes)
                .ok_or(MemoryError::ArithmeticOverflow)?,
            child_cancel_groups: base
                .child_cancellation_groups
                .checked_add(extra.scopes)
                .ok_or(MemoryError::ArithmeticOverflow)?,
            child_cancel_links_per_group: base.child_cancellation_links_per_group,
            cancel_listeners_per_slot: base
                .cancellation_listeners_per_slot
                .checked_add(ASGI_EXTRA_CANCEL_LISTENERS_PER_SLOT)
                .ok_or(MemoryError::ArithmeticOverflow)?,
            panic_slots: base
                .panic_slots
                .checked_add(extra.panic_slots)
                .ok_or(MemoryError::ArithmeticOverflow)?,
            panic_message_bytes,
            result_frames: base.result_frames,
            recipe_frame_layout: layouts.recipe,
            work_frame_layout: layouts.work,
            cleanup_run_frame_layout: layouts.cleanup_run,
            scope_callback_frame_layout: layouts.scope_callback,
            cleanup_frame_layout: base.cleanup_frame_layout,
            result_frame_layout: base.result_frame_layout,
        })
    }
}

/// Prepared host Effect storage & execution authority living inside consumer's `REGION_HOST_META`.
pub struct HostExecutionStorage {
    /// Regional recipe frame pool for `EffectConstruction`.
    pub construction: EffectConstruction<AsgiBridgeEnv, AsgiBridgeError>,
    /// Regional scoped execution authority combining `PreparedScopePool` and `RunFrames`.
    pub execution: PreparedScopedExecution<AsgiBridgeError>,
    /// Regional work/cleanup/cancellation frame bank.
    pub frames: RunFrames,
    /// Shared regional cleanup pool and destruction frames used by `PreparedServer` and scopes.
    pub host_cleanup: PreparedCleanupConfig<AsgiBridgeError>,
    /// Regional frame pool retaining `PreparedHostResult`.
    pub result_frames: effect::memory::FramePool<'static>,
    /// Retained handle to `recipes` for diagnostic usage summaries.
    recipes_pool: effect::memory::FramePool<'static>,
    /// Retained handle to `callbacks` for diagnostic usage summaries.
    callbacks_pool: effect::memory::FramePool<'static>,
    /// Prepared scope pool shared with streaming HTTP/WebSocket drivers.
    scopes: effect::PreparedScopePool<AsgiBridgeError>,
    /// Consumer-selected diagnostic message byte limit from `AsgiTokioConfig`.
    diag_bytes_per_message: usize,
}

/// Prepare regional `RunFrames` work, cleanup, and cancellation pools inside `REGION_HOST_META`.
fn prepare_host_run_frames(
    memory: &PreparedMemory<'static>,
    counts: &HostExecutionCounts,
) -> Result<RunFrames, MemoryError> {
    let parent_groups =
        NonZeroUsize::new(counts.child_cancel_groups).ok_or(MemoryError::InvalidLayout)?;
    let links_per_parent =
        NonZeroUsize::new(counts.child_cancel_links_per_group).ok_or(MemoryError::InvalidLayout)?;
    RunFrames::new(
        memory.frames(
            REGION_HOST_META,
            counts.work_slots,
            counts.work_frame_layout,
        )?,
        memory.frames(
            REGION_HOST_META,
            counts.cleanup_frame_slots,
            counts.cleanup_run_frame_layout,
        )?,
    )?
    .with_cancellation(
        memory,
        REGION_HOST_META,
        counts.detached_cancel_slots,
        counts.cancel_listeners_per_slot,
    )?
    .with_child_cancellation_groups(
        memory,
        REGION_HOST_META,
        counts.child_cancel_nodes,
        counts.cancel_listeners_per_slot,
        parent_groups,
        links_per_parent,
    )
}

impl HostExecutionStorage {
    /// Format a compact diagnostic summary of runtime frame and scope usage.
    #[must_use]
    pub fn diag_summary(&self) -> String {
        format!(
            "frames={:?} recipes={:?} callbacks={:?} scopes_active={}",
            self.frames.usage(),
            self.recipes_pool.usage(),
            self.callbacks_pool.usage(),
            self.scopes.active(),
        )
    }

    /// Return the number of currently checked-out scopes in `PreparedScopePool`.
    #[must_use]
    pub fn scopes_active(&self) -> usize {
        self.scopes.active()
    }

    /// Return the consumer-configured diagnostic message byte limit from `AsgiTokioConfig`.
    #[must_use]
    pub(crate) const fn diag_bytes_per_message(&self) -> usize {
        self.diag_bytes_per_message
    }

    /// Prepare Effect execution frames, scope pool, ONE shared cleanup pool, and result frames
    /// inside `REGION_HOST_META`.
    ///
    /// # Errors
    /// Propagates any `MemoryError` from consumer's `asgi.host.meta` partition.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        tokio_cfg: &AsgiTokioConfig,
        cap: &AsgiHostCapacities,
    ) -> Result<Self, MemoryError> {
        let host_cap = prepared_host_capacity(cap)?;
        let counts = HostExecutionCounts::compute(tokio_cfg, cap, host_cap)?;

        let recipes = memory.frames(
            REGION_HOST_META,
            counts.recipe_slots,
            counts.recipe_frame_layout,
        )?;
        let construction = effect! {
            construction;
            pool: &recipes,
            on_capacity: |err| AsgiBridgeError::Server(ServerError::Memory(err)),
        }?;
        let frames = prepare_host_run_frames(memory, &counts)?;

        let panic_overflow = if counts.panic_message_bytes == 0 {
            PanicMessageOverflow::Summary
        } else {
            PanicMessageOverflow::Utf8Prefix
        };
        let panic_pool = PreparedPanicPool::prepare(
            memory,
            REGION_HOST_META,
            PreparedPanicConfig {
                slots: counts.panic_slots,
                bytes_per_message: MemBytes::new(counts.panic_message_bytes),
                overflow: panic_overflow,
            },
        )?;
        let callbacks = memory.frames(
            REGION_HOST_META,
            counts.callback_slots,
            counts.scope_callback_frame_layout,
        )?;
        let cleanup_pool = PreparedCleanupPool::<AsgiBridgeError>::prepare_with_return_listeners(
            memory,
            REGION_HOST_META,
            counts.cleanup_buffers,
            counts.cleanup_entries_per_buffer,
            counts.cleanup_return_listeners,
        )?;
        let cleanup_frames = memory.frames_with_return_listeners(
            REGION_HOST_META,
            counts.cleanup_buffers,
            counts.cleanup_frame_layout,
            counts.cleanup_return_listeners,
        )?;
        let shared_cleanup = PreparedCleanupConfig::new(cleanup_pool, cleanup_frames);
        let host_cleanup = shared_cleanup.try_clone()?;

        let callbacks_diag = callbacks.try_clone()?;
        let scopes = effect_scope! {
            prepare_pool;
            memory: memory,
            metadata: REGION_HOST_META,
            scopes: counts.scopes_count,
            limits: counts.scope_limits,
            panic_diagnostics: panic_pool,
            callbacks: callbacks,
            cleanup: shared_cleanup,
        }?;
        let execution = effect_scope! {
            prepare_execution;
            scopes: &scopes,
            frames: &frames,
        }?;
        let result_frames = memory.frames(
            REGION_HOST_META,
            counts.result_frames,
            counts.result_frame_layout,
        )?;

        Ok(Self {
            construction,
            execution,
            frames,
            host_cleanup,
            result_frames,
            recipes_pool: recipes,
            callbacks_pool: callbacks_diag,
            scopes,
            diag_bytes_per_message: counts.panic_message_bytes,
        })
    }
}

/// Construct a static HTTP 500 Internal Server Error response.
#[must_use]
fn internal_error_response() -> http::Response<Body> {
    let mut resp = http::Response::new(Body::from(Bytes::from_static(b"Internal Server Error")));
    *resp.status_mut() = StatusCode::INTERNAL_SERVER_ERROR;
    resp
}

/// Construct a static HTTP 503 Service Unavailable response.
#[must_use]
fn service_unavailable_response() -> http::Response<Body> {
    let mut resp = http::Response::new(Body::from(Bytes::from_static(b"Service Unavailable")));
    *resp.status_mut() = StatusCode::SERVICE_UNAVAILABLE;
    resp
}

/// Construct a static HTTP 400 Bad Request response.
#[must_use]
fn bad_request_response() -> http::Response<Body> {
    let mut resp = http::Response::new(Body::from(Bytes::from_static(b"Bad Request")));
    *resp.status_mut() = StatusCode::BAD_REQUEST;
    resp
}

/// Construct a static HTTP 403 Forbidden response.
#[must_use]
fn forbidden_response() -> http::Response<Body> {
    let mut resp = http::Response::new(Body::from(Bytes::from_static(b"Forbidden")));
    *resp.status_mut() = StatusCode::FORBIDDEN;
    resp
}

/// Construct a static HTTP 404 Not Found response.
#[must_use]
fn not_found_response() -> http::Response<Body> {
    let mut resp = http::Response::new(Body::from(Bytes::from_static(b"Not Found")));
    *resp.status_mut() = StatusCode::NOT_FOUND;
    resp
}

/// Rollback payload held in `effect_drop_guard!` for a forked streaming HTTP/WebSocket driver.
type FinishDriverPayload = (Effect<(), AsgiBridgeError, AsgiBridgeEnv>, Cancellation);
/// Concrete drop-guard type protecting a forked streaming driver before `finish_work` runs.
type FinishDriverGuard = core::mem::DropGuard<FinishDriverPayload, fn(FinishDriverPayload)>;

/// Synchronous rollback callback for `effect_drop_guard!` protecting a forked streaming
/// HTTP or duplex WebSocket Mojo driver if `Reply::native_owned` drops before `finish_work` runs.
fn cancel_unstarted_driver((close_eff, cancel): FinishDriverPayload) {
    let _ = cancel.request();
    drop(close_eff);
}

/// Cached stack-formatted bound listener IP and port.
struct PreformattedServerAddr {
    /// Stack-formatted IP string bytes.
    ip_buf: StackIpBuf,
    /// Bound TCP port.
    port: u16,
}

/// Consolidated per-endpoint shared state replacing per-request `Vec` + multiple `Arc` clones
/// and caching the stack-formatted server IP bytes once after listener bind.
struct AsgiEndpointShared {
    /// Validated host capacities.
    capacities: AsgiHostCapacities,
    /// Maximum scope extension entries allowed per request.
    max_scope_extensions: usize,
    /// Monomorphized Mojo application vtable.
    app: AsgiAppVTable,
    /// Registered Rust-side extension hooks.
    extensions: AsgiExtensionList,
    /// Listener bound address published after `ServerHost` binds.
    bound_addr: Arc<OnceLock<SocketAddr>>,
    /// Stack-formatted configured bind IP used before `bound_addr` is published.
    fallback_ip: StackIpBuf,
    /// Configured bind port used before `bound_addr` is published.
    fallback_port: u16,
    /// Lazily populated stack-formatted bound address cache.
    server_addr_cache: OnceLock<PreformattedServerAddr>,
    /// ASGI `root_path` prefix bytes.
    root_path: Arc<[u8]>,
    /// Regional WebSocket connection admission counter and shutdown token.
    ws_counter: WsConnectionCounter,
    /// Optional regional WebSocket options.
    ws_options: Option<RegionalOwner<WebSocketOptions, RegionAllocator<'static>>>,
    /// Regional recipe construction pool shared with forked driver scopes and input child tasks.
    construction: EffectConstruction<AsgiBridgeEnv, AsgiBridgeError>,
    /// Regional work/cleanup/cancellation frame bank shared with scoped input child tasks.
    frames: RunFrames,
    /// Optional `PreparedNativeBytesPool` inside `REGION_BODIES` for SSE framing.
    native_bytes_pool: Option<PreparedNativeBytesPool>,
    /// Regional scope pool shared with forked streaming HTTP/WebSocket drivers.
    scopes: PreparedScopePool<AsgiBridgeError>,
}

impl AsgiEndpointShared {
    /// Return the stack-formatted server host IP bytes and TCP port.
    #[inline]
    fn server_host_and_port(&self) -> (&[u8], u16) {
        if let Some(cached) = self.server_addr_cache.get() {
            return (cached.ip_buf.as_bytes(), cached.port);
        }
        if let Some(&addr) = self.bound_addr.get() {
            let cached = self
                .server_addr_cache
                .get_or_init(|| PreformattedServerAddr {
                    ip_buf: StackIpBuf::format_ip(addr.ip()),
                    port: addr.port(),
                });
            return (cached.ip_buf.as_bytes(), cached.port);
        }
        (self.fallback_ip.as_bytes(), self.fallback_port)
    }
}

/// Cached root environment handles populated once on first request so subsequent
/// `request_binding` calls run via checked regional handle retention with zero `service!` hop.
struct RootEnvHandles {
    /// Cloned regional Tokio runtime owner.
    runtime: RuntimeOwner,
    /// Cloned regional Tokio providers owner.
    providers: RegionalOwner<TokioProviders, RegionAllocator<'static>>,
    /// Cloned task admission gate.
    task_admission: ProviderAdmission,
    /// Cloned regional `PreparedMemory<'static>` owner.
    memory: RegionalOwner<PreparedMemory<'static>, RegionAllocator<'static>>,
    /// Cloned OpenTelemetry backend when `otel` is enabled.
    #[cfg(feature = "otel")]
    otel: Arc<effect_otel::OtelBackend>,
    /// Cloned Effect tracer when `otel` is enabled.
    #[cfg(feature = "otel")]
    tracer: Arc<effect::Tracer>,
}

/// Arguments transferred into the named `drive_forked_asgi_driver` future.
struct ForkedDriverArgs {
    /// In-flight Mojo driver future outliving head commitment.
    driver: MojoEffectFuture<AsgiInvocation>,
    /// Invocation handle notified on host WebSocket shutdown.
    invocation_for_shutdown: Arc<AsgiInvocation>,
    /// Per-request cancellation token forwarded into Mojo on fiber cancel or grace expiry.
    driver_cancel_for_fiber: Cancellation,
    /// Optional host-shutdown WebSocket cancellation token.
    ws_shutdown_cancel: Option<Cancellation>,
    /// Graceful close timeout before forcing WebSocket cancellation.
    ws_shutdown_grace: Duration,
}

/// Attempt the 1-FFI synchronous HTTP fast path strictly on the call stack (outside any `async`
/// state machine so `AsgiQuickReply` and `BorrowedScope` never bloat `RunFrames::work`).
fn try_fast_sync_reply(
    shared: &AsgiEndpointShared,
    request: &Request,
    projected_ext: &[OwnedExtensionEntry],
) -> Option<Exit<Reply<AsgiBridgeError, AsgiBridgeEnv>, AsgiBridgeError>> {
    let fast_sync = shared.app.fast_sync?;
    let (server_host, server_port) = shared.server_host_and_port();
    let borrowed = BorrowedScope::from_request_preformatted(
        ASGI_SCOPE_HTTP,
        request,
        server_host,
        server_port,
        &shared.root_path,
        projected_ext,
    );
    let view = borrowed.header_view();
    let sync_inv = SyncFastInvocation::new(view, request, projected_ext);
    let mut quick_reply = AsgiQuickReply::empty();
    // SAFETY: `borrowed` and `sync_inv` stay pinned on stack across the synchronous FFI call.
    let code = unsafe {
        fast_sync(
            shared.app.app_ctx,
            sync_inv.as_ptr(),
            &raw const view,
            &raw mut quick_reply,
        )
    };
    match AsgiStatus::from_code(code) {
        AsgiStatus::DoneQuickReply => {
            let is_head = *request.method() == http::Method::HEAD;
            // SAFETY: `quick_reply` was populated synchronously by `fast_sync`.
            let Ok(resp) =
                (unsafe { build_quick_reply_response(&quick_reply, is_head, &shared.capacities) })
            else {
                return Some(Exit::Success(reply! { native(internal_error_response()), }));
            };
            if !shared.extensions.is_empty() {
                stash_extra_set_cookies(request, &resp);
            }
            Some(Exit::Success(reply! { native(resp), }))
        }
        AsgiStatus::Pending => {
            drop_unused_quick_reply(&quick_reply);
            None
        }
        AsgiStatus::Ok
        | AsgiStatus::Invalid
        | AsgiStatus::MemoryNoSlot
        | AsgiStatus::MemoryTooLarge
        | AsgiStatus::MemoryBudget
        | AsgiStatus::MemoryClosed
        | AsgiStatus::MemoryBusy
        | AsgiStatus::Disconnected
        | AsgiStatus::Protocol
        | AsgiStatus::OutputLimit
        | AsgiStatus::Cancelled
        | AsgiStatus::Defect
        | AsgiStatus::Config => {
            drop_unused_quick_reply(&quick_reply);
            Some(Exit::Success(reply! { native(internal_error_response()), }))
        }
    }
}

/// Prepared invocation tuple handed to `MojoEffectFuture`.
type PreparedInvocation = (
    u8,
    Arc<AsgiInvocation>,
    Arc<WakeBridge>,
    oneshot::Receiver<CommittedResponse>,
);

/// Prepare a WebSocket `AsgiInvocation` bounded by `WsConnectionCounter`.
fn prepare_ws_invocation(
    shared: &AsgiEndpointShared,
    env: &AsgiBridgeEnv,
    upgrade: WebSocketUpgrade,
    projected_ext: Vec<OwnedExtensionEntry>,
) -> Result<Option<PreparedInvocation>, AsgiBridgeError> {
    let Some(permit) = shared.ws_counter.try_acquire() else {
        return Ok(None);
    };
    let inv_memory = env
        .memory
        .try_clone()
        .map_err(|err| AsgiBridgeError::Server(ServerError::Memory(err)))?;
    let ws_options = match &shared.ws_options {
        Some(opts) => Some(
            opts.try_clone()
                .map_err(|err| AsgiBridgeError::Server(ServerError::Memory(err)))?,
        ),
        None => None,
    };
    let (server_host, server_port) = shared.server_host_and_port();
    let scope = ScopeMetadata::from_request_with_server_host(
        ASGI_SCOPE_WEBSOCKET,
        &env.request,
        server_host,
        server_port,
        &shared.root_path,
        projected_ext,
    );
    let wake_bridge = Arc::new(WakeBridge::new());
    let (head_tx, head_rx) = oneshot::channel();
    let ws_inv = WsInvocation::new(
        inv_memory,
        shared.capacities,
        upgrade,
        ws_options,
        head_tx,
        Arc::clone(&wake_bridge),
        permit,
    );
    Ok(Some((
        ASGI_SCOPE_WEBSOCKET,
        Arc::new(AsgiInvocation::new_websocket(scope, ws_inv)),
        wake_bridge,
        head_rx,
    )))
}

/// Prepare a lazy-body HTTP `AsgiInvocation` retaining the cloned `effect_server::Request`
/// without eagerly claiming the inbound body.
fn prepare_http_invocation(
    shared: &AsgiEndpointShared,
    env: &Arc<AsgiBridgeEnv>,
    projected_ext: Vec<OwnedExtensionEntry>,
) -> Result<PreparedInvocation, AsgiBridgeError> {
    let request = env
        .request
        .try_clone()
        .map_err(|err| AsgiBridgeError::Server(ServerError::Memory(err)))?;
    let frames = shared
        .frames
        .try_clone()
        .map_err(|err| AsgiBridgeError::Server(ServerError::Memory(err)))?;
    let construction = shared
        .construction
        .try_clone()
        .map_err(|err| AsgiBridgeError::Server(ServerError::Memory(err)))?;
    let inv_memory = env
        .memory
        .try_clone()
        .map_err(|err| AsgiBridgeError::Server(ServerError::Memory(err)))?;
    let native_bytes_pool = match &shared.native_bytes_pool {
        Some(pool) => Some(
            pool.try_clone()
                .map_err(|err| AsgiBridgeError::Server(ServerError::Memory(err)))?,
        ),
        None => None,
    };
    let (server_host, server_port) = shared.server_host_and_port();
    let scope = ScopeMetadata::from_request_with_server_host(
        ASGI_SCOPE_HTTP,
        &env.request,
        server_host,
        server_port,
        &shared.root_path,
        projected_ext,
    );
    let wake_bridge = Arc::new(WakeBridge::new());
    let (head_tx, head_rx) = oneshot::channel();
    let http_inv = HttpInvocation::new(
        request,
        Arc::clone(env),
        frames,
        construction,
        inv_memory,
        native_bytes_pool,
        shared.capacities,
        head_tx,
        Arc::clone(&wake_bridge),
    );
    Ok((
        ASGI_SCOPE_HTTP,
        Arc::new(AsgiInvocation::new_http(scope, http_inv)),
        wake_bridge,
        head_rx,
    ))
}

/// Named `async fn` driving an in-flight streaming HTTP or duplex WebSocket Mojo driver after
/// response head commitment (measured directly by `stored_future_layouts`).
async fn drive_forked_asgi_driver(
    args: ForkedDriverArgs,
    fiber_cancel: Cancellation,
) -> AsgiStatus {
    let ForkedDriverArgs {
        mut driver,
        invocation_for_shutdown,
        driver_cancel_for_fiber,
        ws_shutdown_cancel,
        ws_shutdown_grace,
    } = args;
    let mut cancel_wait = if fiber_cancel.is_requested() {
        None
    } else {
        match fiber_cancel.reserve_prepared_wait_owned() {
            Ok(wait) => Some(wait),
            Err(err) => {
                let _ = driver_cancel_for_fiber.request();
                return AsgiStatus::from_memory(err);
            }
        }
    };
    // Declared strictly after `driver` and `invocation_for_shutdown` so LIFO drop order frees
    // the prepared listener slot before `WsConnectionPermit` returns to `PreparedSemaphore`.
    let mut ws_shutdown_wait = ws_shutdown_cancel.as_ref().and_then(|c| {
        if c.is_requested() {
            None
        } else {
            c.reserve_prepared_wait_owned().ok()
        }
    });
    let mut forwarded = false;
    let mut ws_shutdown_sent = false;
    let mut grace_sleep = core::pin::pin!(tokio::time::sleep(Duration::ZERO));
    let mut grace_armed = false;
    core::future::poll_fn(|cx| {
        if !ws_shutdown_sent && let Some(ref ws_stop) = ws_shutdown_cancel {
            let stop_fired = ws_stop.is_requested()
                || ws_shutdown_wait
                    .as_mut()
                    .is_some_and(|w| core::pin::pin!(w.wait_ref()).poll(cx).is_ready());
            if stop_fired {
                ws_shutdown_sent = true;
                ws_shutdown_wait = None;
                invocation_for_shutdown.request_ws_shutdown();
                grace_sleep
                    .as_mut()
                    .reset(tokio::time::Instant::now() + ws_shutdown_grace);
                grace_armed = true;
            }
        }
        if !forwarded {
            let grace_expired = grace_armed && grace_sleep.as_mut().poll(cx).is_ready();
            let fired = grace_expired
                || fiber_cancel.is_requested()
                || cancel_wait
                    .as_mut()
                    .is_some_and(|w| core::pin::pin!(w.wait_ref()).poll(cx).is_ready());
            if fired {
                forwarded = true;
                cancel_wait = None;
                grace_armed = false;
                let _ = driver_cancel_for_fiber.request();
            }
        }
        Pin::new(&mut driver).poll(cx)
    })
    .await
}

/// Witness wrapping `drive_forked_asgi_driver` for compiler-derived layout measurement.
async fn drive_forked_asgi_driver_witness(
    args: ForkedDriverArgs,
    _env: Arc<AsgiBridgeEnv>,
    ctx: NativeContext,
) -> Exit<AsgiStatus, AsgiBridgeError> {
    let cancel = match ctx.cancellation().and_then(Cancellation::try_clone) {
        Ok(c) => c,
        Err(err) => return Exit::Fail(AsgiBridgeError::Server(ServerError::Memory(err))),
    };
    Exit::Success(drive_forked_asgi_driver(args, cancel).await)
}

/// Named `async fn` running the post-response settlement `Effect` for a forked streaming driver
/// (measured directly by `stored_future_layouts`).
async fn run_finish_work(
    guard_slot: Arc<Mutex<Option<FinishDriverGuard>>>,
    env: Arc<AsgiBridgeEnv>,
    ctx: NativeContext,
) -> Exit<(), AsgiBridgeError> {
    let maybe_guard = guard_slot
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .take();
    if let Some(guard) = maybe_guard {
        let (close_eff, _cancel) = core::mem::DropGuard::dismiss(guard);
        let _ = effect! {
            run_in_context;
            context: ctx,
            program: close_eff,
            environment: env,
        }
        .await;
    }
    Exit::Success(())
}

/// Checkout a prepared scope owner and `Scope` handle for a forked streaming driver.
fn checkout_driver_scope(
    shared: &AsgiEndpointShared,
) -> Result<
    (
        effect::PreparedScopeOwner<AsgiBridgeError>,
        effect::Scope<AsgiBridgeError>,
    ),
    AsgiBridgeError,
> {
    let owner = shared
        .scopes
        .checkout()
        .map_err(|err| AsgiBridgeError::Server(ServerError::Memory(err)))?;
    let prepared_scope = owner
        .handle()
        .map_err(|err| AsgiBridgeError::Server(ServerError::Memory(err)))?;
    let driver_scope = effect_scope! {
        from_prepared;
        scope: prepared_scope,
        storage: &shared.construction,
    }
    .map_err(|err| AsgiBridgeError::Server(ServerError::Memory(err)))?;
    Ok((owner, driver_scope))
}

/// Fork a still-active streaming HTTP or WebSocket Mojo driver onto a prepared `Scope` and wrap
/// its settlement inside `Reply::native_owned` protected by `effect_drop_guard!`.
async fn fork_streaming_driver(
    shared: &AsgiEndpointShared,
    env: &Arc<AsgiBridgeEnv>,
    ctx: NativeContext,
    scope_kind: u8,
    response: http::Response<Body>,
    driver: MojoEffectFuture<AsgiInvocation>,
    invocation_for_shutdown: Arc<AsgiInvocation>,
) -> Exit<Reply<AsgiBridgeError, AsgiBridgeEnv>, AsgiBridgeError> {
    let (owner, driver_scope) = match checkout_driver_scope(shared) {
        Ok(pair) => pair,
        Err(err) => return Exit::Fail(err),
    };
    let driver_cancel_for_fiber = match env.request.cancellation().try_clone() {
        Ok(c) => c,
        Err(err) => return Exit::Fail(AsgiBridgeError::Server(ServerError::Memory(err))),
    };
    let ws_shutdown_cancel = if scope_kind == ASGI_SCOPE_WEBSOCKET {
        match shared.ws_counter.shutdown_cancellation() {
            Ok(opt) => opt,
            Err(err) => return Exit::Fail(AsgiBridgeError::Server(ServerError::Memory(err))),
        }
    } else {
        None
    };
    let args = ForkedDriverArgs {
        driver,
        invocation_for_shutdown,
        driver_cancel_for_fiber,
        ws_shutdown_cancel,
        ws_shutdown_grace: Duration::from_millis(u64::from(shared.capacities.drain_timeout_ms)),
    };
    let driver_effect: Effect<AsgiStatus, AsgiBridgeError, AsgiBridgeEnv> = effect_future! {
        once;
        body: move |fiber_cancel| drive_forked_asgi_driver(args, fiber_cancel),
    };
    let fork_eff = effect_scope! {
        fork;
        scope: &driver_scope,
        program: driver_effect,
    };
    let fiber = match effect! {
        run_in_context;
        context: ctx,
        program: fork_eff,
        environment: Arc::clone(env),
    }
    .await
    {
        Exit::Success(fiber) => fiber,
        Exit::Fail(err) => return Exit::Fail(err),
        Exit::Interrupted => return Exit::Interrupted,
        Exit::Die(defect) => return Exit::Die(defect),
        Exit::FinalizationFailed(finalization) => return Exit::FinalizationFailed(finalization),
    };
    drop(driver_scope);

    let join_cancel = match env.request.cancellation().try_clone() {
        Ok(c) => c,
        Err(err) => return Exit::Fail(AsgiBridgeError::Server(ServerError::Memory(err))),
    };
    let close_eff = match effect_scope! {
        prepared;
        owner: owner,
        body: move |_scope| effect_map! {
            program: effect_scope! {
                join;
                fiber: fiber,
            },
            map: |_status| (),
        },
    } {
        Ok(eff) => eff,
        Err(err) => {
            let _ = join_cancel.request();
            return Exit::Fail(AsgiBridgeError::Server(ServerError::Memory(err)));
        }
    };
    let driver_guard = effect_drop_guard! {
        value: (close_eff, join_cancel),
        cleanup: cancel_unstarted_driver as fn(FinishDriverPayload),
    };
    let guard_slot = Arc::new(Mutex::new(Some(driver_guard)));
    let finish_work: Effect<(), AsgiBridgeError, AsgiBridgeEnv> = effect_future! {
        exit_with_context;
        body: move |env: Arc<AsgiBridgeEnv>, ctx| run_finish_work(Arc::clone(&guard_slot), env, ctx),
    };
    Exit::Success(reply! { native_owned(response, finish_work), })
}

/// Named `async fn` executing the catch-all ASGI endpoint for one incoming request
/// (measured directly by `stored_future_layouts`).
async fn run_asgi_endpoint(
    shared: Arc<AsgiEndpointShared>,
    env: Arc<AsgiBridgeEnv>,
    ctx: NativeContext,
) -> Exit<Reply<AsgiBridgeError, AsgiBridgeEnv>, AsgiBridgeError> {
    let request = &env.request;
    let projected_ext = if shared.extensions.is_empty() {
        Vec::new()
    } else {
        match shared
            .extensions
            .collect_scope_extensions(request, shared.max_scope_extensions)
        {
            Ok(ext) => ext,
            Err(err) => return Exit::Fail(AsgiBridgeError::Server(ServerError::Memory(err))),
        }
    };

    let ws_upgrade = if shared.capacities.enable_websockets != 0
        && request
            .headers()
            .contains_key(http::header::SEC_WEBSOCKET_KEY)
    {
        request.with_extensions(|ext| ext.get::<AsgiUpgradeSlot>().and_then(AsgiUpgradeSlot::take))
    } else {
        None
    };

    if ws_upgrade.is_none()
        && let Some(fast_exit) = try_fast_sync_reply(&shared, request, &projected_ext)
    {
        return fast_exit;
    }

    let driver_cancel = match request.cancellation().try_clone() {
        Ok(c) => c,
        Err(err) => return Exit::Fail(AsgiBridgeError::Server(ServerError::Memory(err))),
    };

    let (scope_kind, invocation, wake_bridge, mut head_rx) = if let Some(upgrade) = ws_upgrade {
        match prepare_ws_invocation(&shared, &env, upgrade, projected_ext) {
            Ok(Some(prepared)) => prepared,
            Ok(None) => return Exit::Success(reply! { native(service_unavailable_response()), }),
            Err(err) => return Exit::Fail(err),
        }
    } else {
        match prepare_http_invocation(&shared, &env, projected_ext) {
            Ok(prepared) => prepared,
            Err(err) => return Exit::Fail(err),
        }
    };

    let invocation_for_shutdown = Arc::clone(&invocation);
    let mut driver = MojoEffectFuture::new(
        shared.app,
        scope_kind,
        invocation,
        wake_bridge,
        driver_cancel,
    );

    let mut driver_done = false;
    let committed = core::future::poll_fn(|cx| {
        if let Poll::Ready(head) = Pin::new(&mut head_rx).poll(cx) {
            let Ok(resp) = head else {
                return Poll::Ready(CommittedResponse::Native(internal_error_response()));
            };
            return Poll::Ready(resp);
        }
        if !driver_done {
            if Pin::new(&mut driver).poll(cx).is_ready() {
                driver_done = true;
            }
            if let Poll::Ready(head) = Pin::new(&mut head_rx).poll(cx) {
                let Ok(resp) = head else {
                    return Poll::Ready(CommittedResponse::Native(internal_error_response()));
                };
                return Poll::Ready(resp);
            }
        }
        Poll::Pending
    })
    .await;

    match committed {
        CommittedResponse::Native(response) => {
            if !shared.extensions.is_empty() {
                stash_extra_set_cookies(request, &response);
            }
            if driver_done {
                return Exit::Success(reply! { native(response), });
            }
            fork_streaming_driver(
                &shared,
                &env,
                ctx,
                scope_kind,
                response,
                driver,
                invocation_for_shutdown,
            )
            .await
        }
        CommittedResponse::Reply(file_reply) => {
            if !driver_done {
                let _ = driver.await;
            }
            Exit::Success(*file_reply)
        }
    }
}

/// Compiler-derived `(work_layout, cleanup_layout)` envelope for all ASGI endpoint futures.
fn endpoint_execution_layouts() -> Result<(Layout, Layout), MemoryError> {
    let [ep_w0, ep_w1] = stored_future_layouts(run_asgi_endpoint);
    let [drv_w0, drv_w1] = stored_future_layouts(drive_forked_asgi_driver_witness);
    let [fin_w0, fin_w1] = stored_future_layouts(run_finish_work);
    let work = layout_envelope(&[ep_w0, ep_w1, drv_w0, drv_w1, fin_w0, fin_w1])?;
    let cleanup = layout_envelope(&[fin_w0, fin_w1])?;
    Ok((work, cleanup))
}

/// Build the catch-all ASGI fallback `Endpoint` sharing `shared`.
#[must_use]
fn make_asgi_fallback_endpoint(
    shared: Arc<AsgiEndpointShared>,
) -> Endpoint<AsgiBridgeError, AsgiBridgeEnv> {
    let body_effect = effect_future! {
        exit_with_context;
        body: move |env: Arc<AsgiBridgeEnv>, ctx| run_asgi_endpoint(Arc::clone(&shared), env, ctx),
    };
    endpoint! { effect(body_effect) }
}

/// Build a route-matched ASGI `Endpoint` carrying `route_id` and decoded `captures`.
#[must_use]
fn make_asgi_route_endpoint(
    shared: Arc<AsgiEndpointShared>,
    route_id: u32,
    captures: RouteCaptureValues,
) -> Endpoint<AsgiBridgeError, AsgiBridgeEnv> {
    let body_effect = effect_future! {
        exit_with_context;
        body: move |env: Arc<AsgiBridgeEnv>, ctx| {
            env.request.insert_extension(MatchedRouteId(route_id));
            env.request.insert_extension(MatchedRouteCaptures(captures.clone()));
            run_asgi_endpoint(Arc::clone(&shared), env, ctx)
        },
    };
    endpoint! { effect(body_effect) }
}

/// Map an [`AsgiBridgeError`] onto its canonical HTTP error status code.
fn classify_bridge_error_status(err: &AsgiBridgeError) -> StatusCode {
    match err {
        AsgiBridgeError::Server(ServerError::Memory(mem)) => {
            if matches!(
                mem,
                MemoryError::Busy
                    | MemoryError::NoSlot
                    | MemoryError::Exhausted { .. }
                    | MemoryError::CapacityExceeded { .. }
            ) {
                StatusCode::SERVICE_UNAVAILABLE
            } else {
                StatusCode::INTERNAL_SERVER_ERROR
            }
        }
        AsgiBridgeError::Server(
            ServerError::Invalid(_) | ServerError::Missing(_) | ServerError::Duplicate(_),
        ) => StatusCode::BAD_REQUEST,
        AsgiBridgeError::Server(ServerError::Io(io_err)) => {
            if io_err.kind() == std::io::ErrorKind::NotFound {
                StatusCode::NOT_FOUND
            } else if io_err.kind() == std::io::ErrorKind::PermissionDenied {
                StatusCode::FORBIDDEN
            } else {
                StatusCode::INTERNAL_SERVER_ERROR
            }
        }
        AsgiBridgeError::Server(
            ServerError::Limit(_)
            | ServerError::OutputLimit(_)
            | ServerError::BodyClaimed
            | ServerError::FormPolicyConflict
            | ServerError::Disconnected
            | ServerError::Provider(_)
            | ServerError::Transport(_)
            | ServerError::WebSocketUpgrade(_)
            | ServerError::Multipart(_)
            | ServerError::MultipartRejection(_)
            | ServerError::SharedInput(_)
            | ServerError::Schema(_)
            | ServerError::Configuration(_)
            | ServerError::StaticConfiguration(_),
        )
        | AsgiBridgeError::Bridge(_)
        | AsgiBridgeError::Configuration(_)
        | AsgiBridgeError::ShortCircuit(_) => StatusCode::INTERNAL_SERVER_ERROR,
    }
}

/// Construct the canonical plain HTTP response for a classified bridge error status.
fn make_bridge_error_response(status: StatusCode) -> http::Response<Body> {
    if status == StatusCode::SERVICE_UNAVAILABLE {
        service_unavailable_response()
    } else if status == StatusCode::BAD_REQUEST {
        bad_request_response()
    } else if status == StatusCode::NOT_FOUND {
        not_found_response()
    } else if status == StatusCode::FORBIDDEN {
        forbidden_response()
    } else {
        internal_error_response()
    }
}

/// Record a 500 diagnostic message into the bounded diagnostic sink.
fn record_internal_error_diag(
    diag_sink: &Arc<Mutex<Option<String>>>,
    diag_bytes_limit: usize,
    err: &AsgiBridgeError,
) {
    if diag_bytes_limit == 0 {
        return;
    }
    let mut slot = diag_sink
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    let msg = format!("on_error({err:?})");
    if let Some(prev) = slot.as_mut() {
        if prev.len() < diag_bytes_limit {
            prev.push_str(" | ");
            prev.push_str(&msg);
        }
    } else {
        *slot = Some(msg);
    }
}

/// Build `effect_server::ServerPolicy` using consumer-configured body/drain limits and diagnostic cap.
fn build_server_policy(
    capacities: &AsgiHostCapacities,
    diag_sink: &Arc<Mutex<Option<String>>>,
    diag_bytes_limit: usize,
) -> Result<effect_server::ServerPolicy<AsgiBridgeError, AsgiBridgeEnv>, AsgiStatus> {
    let frames = NonZeroUsize::new(
        usize::try_from(capacities.body_frames_per_request).map_err(|_| AsgiStatus::Config)?,
    )
    .ok_or(AsgiStatus::Config)?;
    let chunk_bytes = NonZeroUsize::new(
        usize::try_from(capacities.max_body_chunk_bytes).map_err(|_| AsgiStatus::Config)?,
    )
    .ok_or(AsgiStatus::Config)?;
    let body_policy = BodyPolicy {
        frames,
        chunk_bytes,
    };
    let host_policy = HostPolicy {
        drain: Duration::from_millis(u64::from(capacities.drain_timeout_ms)),
    };
    let diag_on_err = Arc::clone(diag_sink);
    Ok(server! {
        policy;
        body_policy: body_policy,
        host_policy: host_policy,
        native_error: AsgiBridgeError::Server,
        on_error: move |err: AsgiBridgeError| {
            if let AsgiBridgeError::ShortCircuit(resp) = err {
                return effect_sync! {
                    once;
                    body: move || reply! { native(*resp), },
                };
            }
            let mapped_status = classify_bridge_error_status(&err);
            if mapped_status == StatusCode::INTERNAL_SERVER_ERROR {
                record_internal_error_diag(&diag_on_err, diag_bytes_limit, &err);
            }
            #[cfg(feature = "otel")]
            {
                let log_msg = format!(
                    "asgi.server.on_error status={} err={err:?}",
                    mapped_status.as_u16()
                );
                effect::effect_map! {
                    program: effect_otel::otel! {
                        log;
                        level: effect::LogLevel::Error,
                        message: log_msg,
                    },
                    map |()| {
                        let resp = make_bridge_error_response(mapped_status);
                        reply! { native(resp), }
                    },
                }
            }
            #[cfg(not(feature = "otel"))]
            {
                effect_sync! {
                    body {
                        let resp = make_bridge_error_response(mapped_status);
                        reply! { native(resp), }
                    }
                }
            }
        },
    })
}

/// Build the per-request `RequestBinding` cloning checked regional handles from the root environment.
fn build_request_binding() -> effect_server::RequestBinding<AsgiBridgeError, AsgiBridgeEnv> {
    let binding_root: Arc<OnceLock<RootEnvHandles>> = Arc::new(OnceLock::new());
    server! {
        request_binding;
        body: move |req: Request| {
            if let Some(root) = binding_root.get() {
                let res = (|| -> Result<Arc<AsgiBridgeEnv>, AsgiBridgeError> {
                    Ok(Arc::new(AsgiBridgeEnv {
                        runtime: root
                            .runtime
                            .try_clone()
                            .map_err(|err| AsgiBridgeError::Server(ServerError::Memory(err)))?,
                        providers: root
                            .providers
                            .try_clone()
                            .map_err(|err| AsgiBridgeError::Server(ServerError::Memory(err)))?,
                        task_admission: root
                            .task_admission
                            .try_clone()
                            .map_err(|err| AsgiBridgeError::Server(ServerError::Memory(err)))?,
                        request: req,
                        memory: root
                            .memory
                            .try_clone()
                            .map_err(|err| AsgiBridgeError::Server(ServerError::Memory(err)))?,
                        #[cfg(feature = "otel")]
                        otel: Arc::clone(&root.otel),
                        #[cfg(feature = "otel")]
                        tracer: Arc::clone(&root.tracer),
                    }))
                })();
                return effect_from_result! { once; result: res, };
            }
            let req_slot = Mutex::new(Some(req));
            let root_cache = Arc::clone(&binding_root);
            service! {
                select: move |env: &AsgiBridgeEnv| {
                    if let (Ok(runtime), Ok(providers), Ok(task_admission), Ok(memory)) = (
                        env.runtime.try_clone(),
                        env.providers.try_clone(),
                        env.task_admission.try_clone(),
                        env.memory.try_clone(),
                    ) {
                        let _ = root_cache.set(RootEnvHandles {
                            runtime,
                            providers,
                            task_admission,
                            memory,
                            #[cfg(feature = "otel")]
                            otel: Arc::clone(&env.otel),
                            #[cfg(feature = "otel")]
                            tracer: Arc::clone(&env.tracer),
                        });
                    }
                    let request = req_slot
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner)
                        .take();
                    request.map_or_else(
                        || Err(AsgiBridgeError::Bridge("request binding already consumed")),
                        |request| {
                            env.try_for_request(request)
                                .map_err(|err| AsgiBridgeError::Server(ServerError::Memory(err)))
                        },
                    )
                },
                run: |res| effect_from_result! { once; result: res, },
            }
        },
    }
}

/// Install optional extension-configured endpoint byte pools inside `REGION_BODIES`.
fn configure_endpoint_byte_pools(
    mut prepared: PreparedServer<AsgiBridgeError, AsgiBridgeEnv>,
    memory: &PreparedMemory<'static>,
    extensions: &AsgiExtensionList,
) -> Result<PreparedServer<AsgiBridgeError, AsgiBridgeEnv>, AsgiStatus> {
    let Some(pool_cfg) = extensions.endpoint_byte_pools() else {
        return Ok(prepared);
    };
    let mut pools_opt: Option<PreparedEndpointBytePools> = None;
    if pool_cfg.encoded_buffers > 0
        && pool_cfg.encoded_bytes > 0
        && pool_cfg.decoded_buffers > 0
        && pool_cfg.decoded_bytes > 0
        && pool_cfg.output_buffers > 0
        && pool_cfg.output_bytes > 0
    {
        let body = memory
            .buffers(
                REGION_BODIES,
                pool_cfg.encoded_buffers,
                MemBytes::new(pool_cfg.encoded_bytes),
            )
            .map_err(AsgiStatus::from_memory)?;
        let decoded = memory
            .buffers(
                REGION_BODIES,
                pool_cfg.decoded_buffers,
                MemBytes::new(pool_cfg.decoded_bytes),
            )
            .map_err(AsgiStatus::from_memory)?;
        let output = memory
            .buffers(
                REGION_BODIES,
                pool_cfg.output_buffers,
                MemBytes::new(pool_cfg.output_bytes),
            )
            .map_err(AsgiStatus::from_memory)?;
        pools_opt = Some(PreparedEndpointBytePools::new(body, decoded, output));
    } else if pool_cfg.encoded_buffers > 0 && pool_cfg.encoded_bytes > 0 {
        let body = memory
            .buffers(
                REGION_BODIES,
                pool_cfg.encoded_buffers,
                MemBytes::new(pool_cfg.encoded_bytes),
            )
            .map_err(AsgiStatus::from_memory)?;
        pools_opt = Some(PreparedEndpointBytePools::body_only(body));
    }
    if pool_cfg.response_header_buffers > 0 && pool_cfg.response_header_bytes > 0 {
        let hdr_pool = memory
            .buffers(
                REGION_BODIES,
                pool_cfg.response_header_buffers,
                MemBytes::new(pool_cfg.response_header_bytes),
            )
            .map_err(AsgiStatus::from_memory)?;
        pools_opt = Some(match pools_opt {
            Some(p) => p.with_response_header_buffer(hdr_pool),
            None => PreparedEndpointBytePools::response_headers_only(hdr_pool),
        });
    }
    if let Some(pools) = pools_opt {
        prepared = server! {
            prepared_configure;
            source: prepared,
            request_byte_pools(Arc::new(pools)),
        }
        .map_err(AsgiStatus::from_memory)?;
    }
    Ok(prepared)
}

/// Install prepared request storage, response headers, optional endpoint byte pools, and optional
/// FIFO admission queue onto `prepared` strictly inside `REGION_REQUESTS` / `REGION_BODIES`.
fn configure_prepared_pools(
    mut prepared: PreparedServer<AsgiBridgeError, AsgiBridgeEnv>,
    memory: &PreparedMemory<'static>,
    capacities: &AsgiHostCapacities,
    extensions: &AsgiExtensionList,
) -> Result<PreparedServer<AsgiBridgeError, AsgiBridgeEnv>, AsgiStatus> {
    let reqs =
        usize::try_from(capacities.max_concurrent_requests).map_err(|_| AsgiStatus::Config)?;
    let snapshot_slots = PreparedRequestStorageCapacity::builtin_snapshots_for(reqs)
        .map_err(AsgiStatus::from_memory)?;
    let req_storage = PreparedRequestStoragePool::prepare(
        memory,
        REGION_REQUESTS,
        PreparedRequestStorageCapacity {
            requests: reqs,
            snapshots: snapshot_slots,
        },
    )
    .map_err(AsgiStatus::from_memory)?;
    prepared = server! {
        prepared_configure;
        source: prepared,
        request_storage(req_storage),
    }
    .map_err(AsgiStatus::from_memory)?;

    let resp_headers = PreparedResponseHeadersPool::prepare(memory, REGION_REQUESTS, reqs)
        .map_err(AsgiStatus::from_memory)?;
    prepared = server! {
        prepared_configure;
        source: prepared,
        response_headers_pool(Arc::new(resp_headers)),
    };
    prepared = configure_endpoint_byte_pools(prepared, memory, extensions)?;

    if capacities.max_queued_requests > 0 {
        let permits = NonZeroUsize::new(reqs).ok_or(AsgiStatus::Config)?;
        let waiters =
            usize::try_from(capacities.max_queued_requests).map_err(|_| AsgiStatus::Config)?;
        let gate = PreparedSemaphore::prepare(memory, REGION_REQUESTS, permits, reqs, waiters)
            .map_err(|_| AsgiStatus::MemoryBudget)?;
        let wait = Duration::from_millis(u64::from(capacities.queue_wait_ms));
        prepared = server! {
            prepared_configure;
            source: prepared,
            request_queue(Arc::new(gate), wait),
        };
    }

    Ok(prepared)
}

/// Install exact caller-supplied HTTP/1, HTTP/2, timeout, and response limits without clamping.
fn configure_http_limits_and_timeouts(
    mut prepared: PreparedServer<AsgiBridgeError, AsgiBridgeEnv>,
    capacities: &AsgiHostCapacities,
    host_cap: PreparedHostCapacity,
) -> Result<PreparedServer<AsgiBridgeError, AsgiBridgeEnv>, AsgiStatus> {
    let http1_limits = if (capacities.protocols & ASGI_PROTO_HTTP1) != 0 {
        Some(PreparedHttp1Limits {
            max_headers: usize::try_from(capacities.max_response_header_fields)
                .map_err(|_| AsgiStatus::Config)?,
            read_buffer_bytes: usize::try_from(capacities.max_body_chunk_bytes)
                .map_err(|_| AsgiStatus::Config)?,
        })
    } else {
        None
    };
    let http2_limits = compute_http2_limits(capacities, host_cap).map_err(map_config_or_memory)?;
    let limits = PreparedHttpLimits {
        http1: http1_limits,
        http2: http2_limits,
    };
    prepared = server! {
        prepared_configure;
        source: prepared,
        http_limits(limits),
    }
    .map_err(|_| AsgiStatus::Config)?;

    let first_head = if capacities.http1_header_timeout_ms > 0 {
        Some(Duration::from_millis(u64::from(
            capacities.http1_header_timeout_ms,
        )))
    } else {
        None
    };
    let idle = if capacities.idle_timeout_ms > 0 {
        Some(Duration::from_millis(u64::from(capacities.idle_timeout_ms)))
    } else {
        None
    };
    if first_head.is_some() || idle.is_some() {
        let timeouts = PreparedHttpTimeouts { first_head, idle };
        prepared = server! {
            prepared_configure;
            source: prepared,
            http_timeouts(timeouts),
        };
    }

    let max_fields =
        usize::try_from(capacities.max_response_header_fields).map_err(|_| AsgiStatus::Config)?;
    let max_bytes =
        usize::try_from(capacities.max_response_header_bytes).map_err(|_| AsgiStatus::Config)?;
    let response_limits = PreparedResponseLimits {
        head_fields: max_fields,
        head_bytes: max_bytes,
        data_frame_bytes: usize::MAX,
        trailer_fields: max_fields,
        trailer_bytes: max_bytes,
    };
    Ok(server! {
        prepared_configure;
        source: prepared,
        response_limits(response_limits),
    })
}

/// Construct the shared ASGI endpoint state backed by consumer's prepared regional pools.
#[allow(clippy::too_many_arguments)]
fn build_endpoint_shared(
    memory: &PreparedMemory<'static>,
    storage: &HostExecutionStorage,
    listen: SocketAddr,
    root_path: Arc<[u8]>,
    capacities: AsgiHostCapacities,
    app: AsgiAppVTable,
    extensions: &AsgiExtensionList,
    bound_addr: Arc<OnceLock<SocketAddr>>,
    ws_counter: WsConnectionCounter,
) -> Result<Arc<AsgiEndpointShared>, AsgiStatus> {
    let ws_options = if capacities.enable_websockets != 0 && capacities.max_ws_connections > 0 {
        Some(prepare_websocket_options(memory, &capacities).map_err(AsgiStatus::from_memory)?)
    } else {
        None
    };
    let native_bytes_pool =
        if capacities.native_byte_buffers > 0 && capacities.native_bytes_per_buffer > 0 {
            let buffers =
                usize::try_from(capacities.native_byte_buffers).map_err(|_| AsgiStatus::Config)?;
            let bytes_per_buffer = usize::try_from(capacities.native_bytes_per_buffer)
                .map_err(|_| AsgiStatus::Config)?;
            Some(
                PreparedNativeBytesPool::prepare(
                    memory,
                    REGION_BODIES,
                    PreparedNativeBytesCapacity {
                        buffers,
                        bytes_per_buffer,
                    },
                )
                .map_err(AsgiStatus::from_memory)?,
            )
        } else {
            None
        };
    let max_scope_extensions =
        usize::try_from(capacities.max_scope_extensions).map_err(|_| AsgiStatus::Config)?;
    Ok(Arc::new(AsgiEndpointShared {
        capacities,
        max_scope_extensions,
        app,
        extensions: extensions.clone(),
        bound_addr,
        fallback_ip: StackIpBuf::format_ip(listen.ip()),
        fallback_port: listen.port(),
        server_addr_cache: OnceLock::new(),
        root_path,
        ws_counter,
        ws_options,
        construction: storage
            .construction
            .try_clone()
            .map_err(AsgiStatus::from_memory)?,
        frames: storage
            .frames
            .try_clone()
            .map_err(AsgiStatus::from_memory)?,
        native_bytes_pool,
        scopes: storage
            .scopes
            .try_clone()
            .map_err(AsgiStatus::from_memory)?,
    }))
}

/// Assemble the inert `effect_server::Server` with catch-all ASGI fallback, optional WebSocket
/// extractor, HTTP/1 header timeout, and extension hooks before regional table preparation.
#[allow(clippy::too_many_arguments)]
fn build_inert_server(
    memory: &PreparedMemory<'static>,
    storage: &HostExecutionStorage,
    listen: SocketAddr,
    root_path: Arc<[u8]>,
    capacities: AsgiHostCapacities,
    app: AsgiAppVTable,
    extensions: &AsgiExtensionList,
    bound_addr: Arc<OnceLock<SocketAddr>>,
    ws_counter: WsConnectionCounter,
    diag_sink: &Arc<Mutex<Option<String>>>,
) -> Result<effect_server::Server<AsgiBridgeError, AsgiBridgeEnv>, AsgiStatus> {
    let protocols = match capacities.protocols {
        ASGI_PROTO_HTTP1 => HttpProtocols::Http1,
        ASGI_PROTO_HTTP2 => HttpProtocols::Http2,
        ASGI_PROTO_HTTP1_AND_HTTP2 => HttpProtocols::Http1And2,
        _ => return Err(AsgiStatus::Config),
    };
    let policy = build_server_policy(&capacities, diag_sink, storage.diag_bytes_per_message())?;
    let binding = build_request_binding();
    let shared = build_endpoint_shared(
        memory, storage, listen, root_path, capacities, app, extensions, bound_addr, ws_counter,
    )?;
    let has_route_table = extensions.route_table().is_some();
    let routes = if let Some(table) = extensions.route_table() {
        let shared_for_routes = Arc::clone(&shared);
        let fallback = if table.enable_asgi_fallback() {
            Some(make_asgi_fallback_endpoint(shared))
        } else {
            None
        };
        table.build_router(
            move |route_id, captures| {
                make_asgi_route_endpoint(Arc::clone(&shared_for_routes), route_id, captures)
            },
            fallback,
        )?
    } else {
        let fallback = make_asgi_fallback_endpoint(shared);
        router! { fallback(fallback); }.map_err(|_| AsgiStatus::Config)?
    };
    let overload_status =
        BodyStatus::new(StatusCode::SERVICE_UNAVAILABLE).map_err(|_| AsgiStatus::Config)?;
    let overload_reply = StaticOverloadReply::new(overload_status, b"Service Unavailable");
    let mut srv = server! {
        policy: policy,
        environment: binding,
        listen: listen,
        protocols: protocols,
        routes: routes,
        overload: overload_reply,
    }
    .map_err(|_| AsgiStatus::Config)?;

    if capacities.enable_websockets != 0 {
        srv = server! {
            source: srv,
            configure_app: |router| Ok(install_catch_all_ws_extractor(router)),
        };
    }
    if (capacities.protocols & ASGI_PROTO_HTTP1) != 0 && capacities.http1_header_timeout_ms > 0 {
        let timeout = Duration::from_millis(u64::from(capacities.http1_header_timeout_ms));
        srv = server! {
            source: srv,
            http1_header_timeout: timeout,
        };
    }
    if has_route_table {
        srv = attach_matched_route_id_promoter(srv);
    }
    srv = extensions.apply_all(srv).map_err(|_| AsgiStatus::Config)?;
    if !extensions.is_empty() {
        srv = attach_multi_set_cookie_preservation(srv);
    }
    Ok(srv)
}

/// Construct a fully configured `PreparedServer<AsgiBridgeError, AsgiBridgeEnv>` wired to the
/// consumer's dedicated Rust segment partitions (`host.meta`, `host.requests`).
///
/// # Errors
/// Returns `AsgiStatus` on invalid protocol/capacity configuration or partition refusal.
#[allow(clippy::too_many_arguments)]
pub fn build_prepared_server(
    memory: &PreparedMemory<'static>,
    storage: &HostExecutionStorage,
    listen: SocketAddr,
    root_path: Arc<[u8]>,
    capacities: AsgiHostCapacities,
    app: AsgiAppVTable,
    extensions: &AsgiExtensionList,
    bound_addr: Arc<OnceLock<SocketAddr>>,
    ws_counter: WsConnectionCounter,
    diag_sink: &Arc<Mutex<Option<String>>>,
) -> Result<PreparedServer<AsgiBridgeError, AsgiBridgeEnv>, AsgiStatus> {
    validate_host_capacities(&capacities).map_err(map_config_or_memory)?;
    let srv = build_inert_server(
        memory, storage, listen, root_path, capacities, app, extensions, bound_addr, ws_counter,
        diag_sink,
    )?;

    let host_cap = prepared_host_capacity(&capacities).map_err(map_config_or_memory)?;
    let request_controls =
        prepared_request_control_capacity(host_cap).map_err(AsgiStatus::from_memory)?;
    let result_frames = storage
        .result_frames
        .try_clone()
        .map_err(AsgiStatus::from_memory)?;
    let cleanup = storage
        .host_cleanup
        .try_clone()
        .map_err(AsgiStatus::from_memory)?;
    let prepared = server! {
        source: srv,
        memory: memory,
        region: REGION_HOST_META,
        capacity: host_cap,
        result_frames: result_frames,
        cleanup: cleanup,
        request_controls: request_controls,
    }
    .map_err(|err| {
        if let ServerError::Memory(mem) = err {
            AsgiStatus::from_memory(mem)
        } else {
            AsgiStatus::Config
        }
    })?;

    let prepared = configure_prepared_pools(prepared, memory, &capacities, extensions)?;
    configure_http_limits_and_timeouts(prepared, &capacities, host_cap)
}
