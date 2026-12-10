//! Builds the inert `effect_server::Server<AsgiBridgeError, AsgiBridgeEnv>` and
//! `PreparedServer` completely funded by the consumer's dedicated Rust segment.

use crate::abi::{
    ASGI_SCOPE_HTTP, ASGI_SCOPE_WEBSOCKET, AsgiAppVTable, AsgiHostCapacities, AsgiQuickReply,
    AsgiStatus,
};
use crate::driver_future::MojoEffectFuture;
use crate::extension_hooks::{AsgiBridgeEnv, AsgiBridgeError, AsgiExtensionList};
use crate::http_bridge::{
    AsgiInvocation, BorrowedScope, HttpInvocation, ScopeMetadata, SyncFastInvocation,
    build_quick_reply_response, drop_unused_quick_reply,
};
use crate::memory_bridge::{REGION_HOST_META, REGION_REQUESTS};
use crate::wake_bridge::WakeBridge;
use crate::ws_bridge::{
    AsgiUpgradeSlot, WsConnectionCounter, WsInvocation, install_catch_all_ws_extractor,
};
use axum::body::Body;
use bytes::Bytes;
use effect::memory::{Bytes as MemBytes, MemoryError, PreparedMemory, RunFrames};
use effect::{
    Cancellation, Effect, EffectConstruction, Exit, PanicMessageOverflow, PreparedCleanupConfig,
    PreparedCleanupPool, PreparedPanicConfig, PreparedPanicPool, PreparedScopeLimits,
    PreparedScopedExecution, PreparedSemaphore, effect, effect_from_result, effect_future,
    effect_scope, effect_sync, service,
};
use effect_server::{
    BodyPolicy, BodyStatus, Endpoint, HostPolicy, HttpProtocols, PreparedHostCapacity,
    PreparedHttp1Limits, PreparedHttp2Limits, PreparedHttpLimits, PreparedHttpTimeouts,
    PreparedRequestStorageCapacity, PreparedRequestStoragePool, PreparedResponseHeadersPool,
    PreparedResponseLimits, PreparedServer, Request, ServerError, StaticOverloadReply, endpoint,
    native_once, reply, router, server,
};
use effect_tokio::{RuntimeOwner, TokioProviders};
use http::StatusCode;
use std::alloc::Layout;
use std::net::SocketAddr;
use std::num::NonZeroUsize;
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Duration;
use tokio::sync::oneshot;

/// Compute bounded `PreparedHostCapacity` deterministically from consumer's `AsgiHostCapacities`.
#[must_use]
pub fn prepared_host_capacity(cap: &AsgiHostCapacities) -> PreparedHostCapacity {
    let connections = usize::try_from(cap.max_connections.max(1)).unwrap_or(1);
    let max_reqs = usize::try_from(cap.max_concurrent_requests.max(1)).unwrap_or(1);
    let h2_enabled = (cap.protocols & 0b10) != 0;
    let requests_per_connection = if h2_enabled {
        max_reqs.clamp(2, 32)
    } else {
        2.min(max_reqs.max(1))
    };
    let terminal_origins = connections
        .saturating_mul(requests_per_connection)
        .max(max_reqs)
        .max(8);
    PreparedHostCapacity {
        connections,
        requests_per_connection,
        children_per_connection: requests_per_connection.saturating_mul(2).max(4),
        terminal_origins,
    }
}

/// Prepared host Effect storage & execution authority living inside consumer's `REGION_HOST_META`.
pub struct HostExecutionStorage {
    pub construction: EffectConstruction<AsgiBridgeEnv, AsgiBridgeError>,
    pub execution: PreparedScopedExecution<AsgiBridgeError>,
    pub frames: RunFrames,
    pub host_cleanup: PreparedCleanupConfig<AsgiBridgeError>,
    pub result_frames: effect::memory::FramePool<'static>,
    recipes_pool: effect::memory::FramePool<'static>,
    callbacks_pool: effect::memory::FramePool<'static>,
    scopes: effect::PreparedScopePool<AsgiBridgeError>,
}

impl HostExecutionStorage {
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

    #[must_use]
    pub fn scopes_active(&self) -> usize {
        self.scopes.active()
    }

    /// Prepare Effect execution frames, scope pool, cleanup pool, and result frames inside `REGION_HOST_META`.
    ///
    /// # Errors
    /// Propagates any `MemoryError` from consumer's `asgi.host.meta` partition.
    #[allow(clippy::too_many_lines)]
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        cap: &AsgiHostCapacities,
    ) -> Result<Self, MemoryError> {
        let host_cap = prepared_host_capacity(cap);
        let reqs = usize::try_from(cap.max_concurrent_requests.max(1)).unwrap_or(1);
        let conns = host_cap.connections;
        let scopes_count = conns
            .saturating_add(reqs.saturating_mul(2))
            .saturating_add(16)
            .max(64);
        let recipe_slots = conns.saturating_add(reqs.saturating_mul(8)).max(128);
        let work_slots = conns
            .saturating_mul(16)
            .saturating_add(reqs.saturating_mul(32))
            .max(768);
        let cleanup_frame_slots = reqs.saturating_mul(32).max(512);
        let callback_slots = scopes_count.saturating_mul(2).max(128);
        let cleanup_slots = scopes_count.saturating_mul(4).max(256);
        let cancel_slots = scopes_count.saturating_mul(4).max(256);

        let frame_layout =
            Layout::from_size_align(4096, 64).map_err(|_| MemoryError::InvalidLayout)?;
        let cleanup_frame_layout =
            Layout::from_size_align(2048, 64).map_err(|_| MemoryError::InvalidLayout)?;
        let recipes = memory.frames(REGION_HOST_META, recipe_slots, frame_layout)?;
        let construction = effect! {
            construction;
            pool: &recipes,
            on_capacity: |err| AsgiBridgeError::Server(ServerError::Memory(err)),
        }?;

        let parent_groups = NonZeroUsize::new(scopes_count.saturating_mul(2).max(64))
            .ok_or(MemoryError::InvalidLayout)?;
        let links_per_parent = NonZeroUsize::new(cancel_slots).ok_or(MemoryError::InvalidLayout)?;
        let frames = RunFrames::new(
            memory.frames(REGION_HOST_META, work_slots, frame_layout)?,
            memory.frames(REGION_HOST_META, cleanup_frame_slots, cleanup_frame_layout)?,
        )?
        .with_cancellation(memory, REGION_HOST_META, cancel_slots, 16)?
        .with_child_cancellation_groups(
            memory,
            REGION_HOST_META,
            cancel_slots,
            16,
            parent_groups,
            links_per_parent,
        )?;

        let panic_slots = scopes_count.saturating_mul(2).max(64);
        let panic_pool = PreparedPanicPool::prepare(
            memory,
            REGION_HOST_META,
            PreparedPanicConfig {
                slots: panic_slots,
                bytes_per_message: MemBytes::new(256),
                overflow: PanicMessageOverflow::Utf8Prefix,
            },
        )?;
        let callbacks = memory.frames(REGION_HOST_META, callback_slots, frame_layout)?;
        let cleanup_pool = PreparedCleanupPool::<AsgiBridgeError>::prepare_with_return_listeners(
            memory,
            REGION_HOST_META,
            cleanup_slots,
            16,
            4,
        )?;
        let cleanup_frames = memory.frames_with_return_listeners(
            REGION_HOST_META,
            cleanup_slots,
            PreparedCleanupPool::<AsgiBridgeError>::frame_layout(),
            4,
        )?;
        let scope_cleanup = PreparedCleanupConfig::new(cleanup_pool, cleanup_frames);

        let callbacks_diag = callbacks.try_clone()?;
        let scopes = effect_scope! {
            prepare_pool;
            memory: memory,
            metadata: REGION_HOST_META,
            scopes: scopes_count,
            limits: PreparedScopeLimits {
                finalizers: scopes_count.max(64),
                segments: 4,
            },
            panic_diagnostics: panic_pool,
            callbacks: callbacks,
            cleanup: scope_cleanup,
        }?;
        let execution = effect_scope! {
            prepare_execution;
            scopes: &scopes,
            frames: &frames,
        }?;

        let host_cleanup_pool =
            PreparedCleanupPool::<AsgiBridgeError>::prepare_with_return_listeners(
                memory,
                REGION_HOST_META,
                cleanup_slots,
                16,
                4,
            )?;
        let host_cleanup_frames = memory.frames_with_return_listeners(
            REGION_HOST_META,
            cleanup_slots,
            PreparedCleanupPool::<AsgiBridgeError>::frame_layout(),
            4,
        )?;
        let host_cleanup = PreparedCleanupConfig::new(host_cleanup_pool, host_cleanup_frames);

        let result_layout =
            PreparedServer::<AsgiBridgeError, AsgiBridgeEnv>::result_frame_layout::<()>();
        let result_frames = memory.frames(REGION_HOST_META, 2, result_layout)?;

        Ok(Self {
            construction,
            execution,
            frames,
            host_cleanup,
            result_frames,
            recipes_pool: recipes,
            callbacks_pool: callbacks_diag,
            scopes,
        })
    }
}

#[must_use]
fn internal_error_response() -> http::Response<Body> {
    let mut resp = http::Response::new(Body::from(Bytes::from_static(b"Internal Server Error")));
    *resp.status_mut() = StatusCode::INTERNAL_SERVER_ERROR;
    resp
}

#[must_use]
fn service_unavailable_response() -> http::Response<Body> {
    let mut resp = http::Response::new(Body::from(Bytes::from_static(b"Service Unavailable")));
    *resp.status_mut() = StatusCode::SERVICE_UNAVAILABLE;
    resp
}

/// Guard ensuring a forked `MojoEffectFuture` receives cancellation and completes before
/// its owning `effect_server` request scope retires.
struct ScopedDriverJoin {
    handle: Option<tokio::task::JoinHandle<AsgiStatus>>,
    cancel: Cancellation,
}

impl Drop for ScopedDriverJoin {
    fn drop(&mut self) {
        if let Some(handle) = self.handle.take() {
            let _ = self.cancel.request();
            handle.abort();
        }
    }
}

struct PreformattedServerAddr {
    ip_bytes: Box<[u8]>,
    port: u16,
}

/// Consolidated per-endpoint shared state replacing per-request `Vec` + 3× `Arc` clones
/// and caching the pre-formatted server IP bytes once after listener bind.
struct AsgiEndpointShared {
    capacities: AsgiHostCapacities,
    app: AsgiAppVTable,
    extensions: AsgiExtensionList,
    bound_addr: Arc<OnceLock<SocketAddr>>,
    fallback_ip_bytes: Box<[u8]>,
    fallback_port: u16,
    server_addr_cache: OnceLock<PreformattedServerAddr>,
    root_path: Arc<[u8]>,
    ws_counter: Arc<WsConnectionCounter>,
}

impl AsgiEndpointShared {
    #[inline]
    fn server_host_and_port(&self) -> (&[u8], u16) {
        if let Some(cached) = self.server_addr_cache.get() {
            return (&cached.ip_bytes, cached.port);
        }
        if let Some(&addr) = self.bound_addr.get() {
            let cached = self
                .server_addr_cache
                .get_or_init(|| PreformattedServerAddr {
                    ip_bytes: addr.ip().to_string().into_bytes().into_boxed_slice(),
                    port: addr.port(),
                });
            return (&cached.ip_bytes, cached.port);
        }
        (&self.fallback_ip_bytes, self.fallback_port)
    }
}

/// Cached root environment handles populated once on first request so subsequent
/// `request_binding` calls run as a single synchronous `effect_sync! { once; ... }`.
struct RootEnvHandles {
    runtime: Arc<RuntimeOwner>,
    providers: Arc<TokioProviders>,
    memory: Arc<PreparedMemory<'static>>,
}

/// Build the catch-all ASGI fallback `Endpoint` that projects `Request` into HTTP or WebSocket
/// `AsgiInvocation`, drives `MojoEffectFuture` until head commitment, and hands `(response, work)`
/// to `Reply::native_owned` so full-duplex streaming & WebSocket sessions stay owned by the request scope.
#[must_use]
#[allow(clippy::too_many_lines)]
fn build_asgi_fallback_endpoint(
    capacities: AsgiHostCapacities,
    app: AsgiAppVTable,
    extensions: AsgiExtensionList,
    bound_addr: Arc<OnceLock<SocketAddr>>,
    fallback_addr: SocketAddr,
    root_path: Arc<[u8]>,
    ws_counter: Arc<WsConnectionCounter>,
) -> Endpoint<AsgiBridgeError, AsgiBridgeEnv> {
    let shared = Arc::new(AsgiEndpointShared {
        capacities,
        app,
        extensions,
        bound_addr,
        fallback_ip_bytes: fallback_addr
            .ip()
            .to_string()
            .into_bytes()
            .into_boxed_slice(),
        fallback_port: fallback_addr.port(),
        server_addr_cache: OnceLock::new(),
        root_path,
        ws_counter,
    });
    let body_effect = effect_future! {
        exit_with_context;
        body: move |env: Arc<AsgiBridgeEnv>, _ctx| {
            let shared = Arc::clone(&shared);
            async move {
            let request = &env.request;
            let max_ext = usize::try_from(shared.capacities.max_scope_extensions).unwrap_or(0);
            let projected_ext = if shared.extensions.is_empty() || max_ext == 0 {
                Vec::new()
            } else {
                shared.extensions.collect_scope_extensions(request, max_ext)
            };

            let ws_upgrade = if shared.capacities.enable_websockets != 0
                && request.headers().contains_key(http::header::SEC_WEBSOCKET_KEY)
            {
                request.with_extensions(|ext| {
                    ext.get::<AsgiUpgradeSlot>().and_then(AsgiUpgradeSlot::take)
                })
            } else {
                None
            };

            // 1-FFI synchronous fast path: zero HttpInvocation / WakeBridge / oneshot / Box::pin /
            // ScopeMetadata Vec / Request::try_clone allocations when Mojo completes synchronously!
            if ws_upgrade.is_none()
                && let Some(fast_sync) = shared.app.fast_sync
            {
                let (server_host, server_port) = shared.server_host_and_port();
                let borrowed = BorrowedScope::from_request_preformatted(
                    ASGI_SCOPE_HTTP,
                    request,
                    server_host,
                    server_port,
                    &shared.root_path,
                    &projected_ext,
                );
                let view = borrowed.header_view();
                let sync_inv = SyncFastInvocation::new(view, request.headers(), &projected_ext);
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
                        let resp = unsafe {
                            build_quick_reply_response(&quick_reply, is_head, &shared.capacities)
                        }
                        .unwrap_or_else(|_| internal_error_response());
                        return Exit::Success(reply! { native(resp), });
                    }
                    AsgiStatus::Pending => {
                        drop_unused_quick_reply(&quick_reply);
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
                        return Exit::Success(reply! { native(internal_error_response()), });
                    }
                }
            }

            let driver_cancel = match env.request.cancellation().try_clone() {
                Ok(c) => c,
                Err(err) => return Exit::Fail(AsgiBridgeError::Server(ServerError::Memory(err))),
            };

            let (scope_kind, invocation, wake_bridge, mut head_rx) = if let Some(upgrade) =
                ws_upgrade
            {
                let Some(permit) = shared.ws_counter.try_acquire() else {
                    return Exit::Success(reply! { native(service_unavailable_response()), });
                };
                let (server_host, server_port) = shared.server_host_and_port();
                let scope = ScopeMetadata::from_request_with_server_host(
                    ASGI_SCOPE_WEBSOCKET,
                    request,
                    server_host,
                    server_port,
                    &shared.root_path,
                    projected_ext,
                );
                let wake_bridge = Arc::new(WakeBridge::new());
                let (head_tx, head_rx) = oneshot::channel();
                let ws_inv = WsInvocation::new(
                    Arc::clone(&env.memory),
                    shared.capacities,
                    upgrade,
                    head_tx,
                    Arc::clone(&wake_bridge),
                    permit,
                );
                (
                    ASGI_SCOPE_WEBSOCKET,
                    Arc::new(AsgiInvocation::new_websocket(scope, ws_inv)),
                    wake_bridge,
                    head_rx,
                )
            } else {
                let body = match request
                    .with_native_body(|body| async move { Ok(body) })
                    .await
                {
                    Ok(body) => body,
                    Err(err) => return Exit::Fail(AsgiBridgeError::Server(err)),
                };
                let (server_host, server_port) = shared.server_host_and_port();
                let scope = ScopeMetadata::from_request_with_server_host(
                    ASGI_SCOPE_HTTP,
                    request,
                    server_host,
                    server_port,
                    &shared.root_path,
                    projected_ext,
                );
                let wake_bridge = Arc::new(WakeBridge::new());
                let (head_tx, head_rx) = oneshot::channel();
                let http_inv = HttpInvocation::new(
                    Arc::clone(&env.memory),
                    shared.capacities,
                    request.method(),
                    body,
                    head_tx,
                    Arc::clone(&wake_bridge),
                );
                (
                    ASGI_SCOPE_HTTP,
                    Arc::new(AsgiInvocation::new_http(scope, http_inv)),
                    wake_bridge,
                    head_rx,
                )
            };

            // Stack-resident `MojoEffectFuture` (zero `Box::pin`); moves directly into
            // `env.runtime.spawn` only if streaming HTTP or WebSocket outlives head commitment.
            let mut driver = MojoEffectFuture::new(
                shared.app,
                scope_kind,
                invocation,
                wake_bridge,
                driver_cancel,
            );

            let mut driver_done = false;
            let response = loop {
                tokio::select! {
                    biased;
                    head = &mut head_rx => {
                        break head.unwrap_or_else(|_| internal_error_response());
                    }
                    _status = &mut driver, if !driver_done => {
                        driver_done = true;
                        if let Ok(resp) = head_rx.try_recv() {
                            break resp;
                        }
                    }
                }
            };

            if driver_done {
                return Exit::Success(reply! { native(response), });
            }

            // Continue driving the still-active streaming HTTP or duplex WebSocket Mojo driver
            // on the caller's regional Tokio runtime while retaining a scoped join handle so
            // request cleanup and HostPolicy::drain strictly wait for settlement.
            let join_cancel = match env.request.cancellation().try_clone() {
                Ok(c) => c,
                Err(err) => return Exit::Fail(AsgiBridgeError::Server(ServerError::Memory(err))),
            };
            let join_handle = env.runtime.spawn(driver);
            let join_guard = Arc::new(Mutex::new(Some(ScopedDriverJoin {
                handle: Some(join_handle),
                cancel: join_cancel,
            })));
            let finish_work: Effect<(), AsgiBridgeError, AsgiBridgeEnv> =
                native_once(move |_env, _ctx| {
                    let join_guard = Arc::clone(&join_guard);
                    async move {
                        let maybe_guard = join_guard
                            .lock()
                            .unwrap_or_else(std::sync::PoisonError::into_inner)
                            .take();
                        if let Some(mut guard) = maybe_guard
                            && let Some(handle) = guard.handle.take()
                        {
                            let _ = handle.await;
                        }
                        Exit::Success(())
                    }
                });
            Exit::Success(reply! { native_owned(response, finish_work), })
            }
        },
    };
    endpoint! { effect(body_effect) }
}

/// Construct a fully configured `PreparedServer<AsgiBridgeError, AsgiBridgeEnv>` wired to the
/// consumer's dedicated Rust segment partitions (`host.meta`, `host.requests`).
///
/// # Errors
/// Returns `AsgiStatus` on invalid protocol/capacity configuration or partition refusal.
#[allow(clippy::too_many_arguments, clippy::too_many_lines)]
pub fn build_prepared_server(
    memory: &PreparedMemory<'static>,
    storage: &HostExecutionStorage,
    listen: SocketAddr,
    root_path: Arc<[u8]>,
    capacities: AsgiHostCapacities,
    app: AsgiAppVTable,
    extensions: &AsgiExtensionList,
    bound_addr: Arc<OnceLock<SocketAddr>>,
    ws_counter: Arc<WsConnectionCounter>,
    diag_sink: &Arc<Mutex<Option<String>>>,
) -> Result<PreparedServer<AsgiBridgeError, AsgiBridgeEnv>, AsgiStatus> {
    let protocols = match capacities.protocols & 0b11 {
        1 => HttpProtocols::Http1,
        2 => HttpProtocols::Http2,
        3 => HttpProtocols::Http1And2,
        _ => return Err(AsgiStatus::Config),
    };

    let frames = NonZeroUsize::new(
        usize::try_from(capacities.body_frames_per_request.max(1))
            .map_err(|_| AsgiStatus::Config)?,
    )
    .ok_or(AsgiStatus::Config)?;
    let chunk_bytes = NonZeroUsize::new(
        usize::try_from(capacities.max_body_chunk_bytes.max(1)).map_err(|_| AsgiStatus::Config)?,
    )
    .ok_or(AsgiStatus::Config)?;

    let drain = Duration::from_millis(u64::from(capacities.drain_timeout_ms.max(100)));
    let body_policy = BodyPolicy {
        frames,
        chunk_bytes,
    };
    let host_policy = HostPolicy { drain };
    let diag_on_err = Arc::clone(diag_sink);
    let policy = server! {
        policy;
        body_policy: body_policy,
        host_policy: host_policy,
        native_error: AsgiBridgeError::Server,
        on_error: move |err: AsgiBridgeError| {
            let is_busy_or_capacity = matches!(
                err,
                AsgiBridgeError::Server(ServerError::Memory(
                    MemoryError::Busy
                        | MemoryError::NoSlot
                        | MemoryError::Exhausted { .. }
                        | MemoryError::CapacityExceeded { .. }
                ))
            );
            if !is_busy_or_capacity {
                let mut slot = diag_on_err
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                let msg = format!("on_error({err:?})");
                if let Some(prev) = slot.as_mut() {
                    if prev.len() < 1024 {
                        prev.push_str(" | ");
                        prev.push_str(&msg);
                    }
                } else {
                    *slot = Some(msg);
                }
            }
            effect_sync! {
                body {
                    let resp = if is_busy_or_capacity {
                        service_unavailable_response()
                    } else {
                        internal_error_response()
                    };
                    reply! { native(resp), }
                }
            }
        },
    };

    let binding_root: Arc<OnceLock<RootEnvHandles>> = Arc::new(OnceLock::new());
    let binding = server! {
        request_binding;
        body: move |req: Request| {
            if let Some(root) = binding_root.get() {
                let runtime = Arc::clone(&root.runtime);
                let providers = Arc::clone(&root.providers);
                let memory = Arc::clone(&root.memory);
                return effect_sync! {
                    once;
                    body: move || {
                        Arc::new(AsgiBridgeEnv {
                            runtime,
                            providers,
                            request: req,
                            memory,
                        })
                    },
                };
            }
            let req_slot = Mutex::new(Some(req));
            let root_cache = Arc::clone(&binding_root);
            service! {
                select: move |env: &AsgiBridgeEnv| {
                    let _ = root_cache.set(RootEnvHandles {
                        runtime: Arc::clone(&env.runtime),
                        providers: Arc::clone(&env.providers),
                        memory: Arc::clone(&env.memory),
                    });
                    let request = req_slot
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner)
                        .take();
                    request
                        .map(|request| env.for_request(request))
                        .ok_or(AsgiBridgeError::Bridge("request binding already consumed"))
                },
                run: |res| effect_from_result! { once; result: res, },
            }
        },
    };

    let fallback = build_asgi_fallback_endpoint(
        capacities,
        app,
        extensions.clone(),
        bound_addr,
        listen,
        root_path,
        ws_counter,
    );
    let routes = router! { fallback(fallback); }.map_err(|_| AsgiStatus::Config)?;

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
    if (capacities.protocols & 0b01) != 0 && capacities.http1_header_timeout_ms > 0 {
        let timeout = Duration::from_millis(u64::from(capacities.http1_header_timeout_ms));
        srv = server! {
            source: srv,
            http1_header_timeout: timeout,
        };
    }

    srv = extensions.apply_all(srv).map_err(|_| AsgiStatus::Config)?;

    let host_cap = prepared_host_capacity(&capacities);
    let result_frames = storage
        .result_frames
        .try_clone()
        .map_err(AsgiStatus::from_memory)?;
    let cleanup = storage
        .host_cleanup
        .try_clone()
        .map_err(AsgiStatus::from_memory)?;
    let mut prepared = PreparedServer::prepare(
        srv,
        memory,
        REGION_HOST_META,
        host_cap,
        result_frames,
        cleanup,
    )
    .map_err(AsgiStatus::from_memory)?;

    // Install prepared request & response-header storage in consumer's `asgi.host.requests`.
    let reqs = usize::try_from(capacities.max_concurrent_requests.max(1))
        .map_err(|_| AsgiStatus::Config)?;
    let request_slots = host_cap
        .connections
        .saturating_mul(host_cap.requests_per_connection)
        .max(reqs);
    let req_storage = PreparedRequestStoragePool::prepare(
        memory,
        REGION_REQUESTS,
        PreparedRequestStorageCapacity {
            requests: request_slots,
            snapshots: request_slots.saturating_mul(4).max(4),
        },
    )
    .map_err(AsgiStatus::from_memory)?;
    prepared = server! {
        prepared_configure;
        source: prepared,
        request_storage(req_storage),
    }
    .map_err(AsgiStatus::from_memory)?;

    let resp_headers = PreparedResponseHeadersPool::prepare(memory, REGION_REQUESTS, request_slots)
        .map_err(AsgiStatus::from_memory)?;
    prepared = server! {
        prepared_configure;
        source: prepared,
        response_headers_pool(Arc::new(resp_headers)),
    };

    // Install bounded FIFO request admission queue when configured.
    if capacities.max_queued_requests > 0 {
        let permits = NonZeroUsize::new(reqs).ok_or(AsgiStatus::Config)?;
        let waiters =
            usize::try_from(capacities.max_queued_requests).map_err(|_| AsgiStatus::Config)?;
        let gate = PreparedSemaphore::prepare(memory, REGION_REQUESTS, permits, reqs, waiters)
            .map_err(|_| AsgiStatus::MemoryBudget)?;
        let wait = Duration::from_millis(u64::from(capacities.queue_wait_ms.max(1)));
        prepared = server! {
            prepared_configure;
            source: prepared,
            request_queue(Arc::new(gate), wait),
        };
    }

    // Install explicit HTTP parser limits & deadlines.
    let http1_limits = if (capacities.protocols & 0b01) != 0 {
        Some(PreparedHttp1Limits {
            max_headers: usize::try_from(capacities.max_response_header_fields.max(16))
                .unwrap_or(100),
            read_buffer_bytes: usize::try_from(capacities.max_body_chunk_bytes.max(8192))
                .unwrap_or(65_536)
                .max(8192),
        })
    } else {
        None
    };
    let http2_limits = if (capacities.protocols & 0b10) != 0 {
        let chunk_u32 = capacities.max_body_chunk_bytes.clamp(16_384, 16_777_215);
        Some(PreparedHttp2Limits {
            max_header_list_bytes: capacities.max_response_header_bytes.max(16_384),
            max_frame_bytes: chunk_u32,
            stream_window_bytes: chunk_u32.saturating_mul(4).min(16 * 1024 * 1024),
            connection_window_bytes: chunk_u32.saturating_mul(8).min(32 * 1024 * 1024),
            max_send_buffer_bytes: usize::try_from(chunk_u32.saturating_mul(4)).unwrap_or(262_144),
        })
    } else {
        None
    };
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

    let max_fields = usize::try_from(capacities.max_response_header_fields.max(1)).unwrap_or(64);
    let max_bytes = usize::try_from(capacities.max_response_header_bytes.max(64)).unwrap_or(16_384);
    let response_limits = PreparedResponseLimits {
        head_fields: max_fields.saturating_add(16),
        head_bytes: max_bytes.saturating_add(4096),
        data_frame_bytes: usize::MAX,
        trailer_fields: max_fields,
        trailer_bytes: max_bytes,
    };
    prepared = server! {
        prepared_configure;
        source: prepared,
        response_limits(response_limits),
    };

    Ok(prepared)
}
