//! Non-blocking `AsgiRustHost` lifecycle and outer Mojo `Effect` blocking runner.
//!
//! Coordinates Lifespan startup, `PreparedServer::with_host`, graceful drain, Lifespan
//! shutdown, and 0%-idle-CPU execution via `effect_tokio::RuntimeOwner::block_on`.

use crate::abi::{
    ASGI_BOUND_ADDR_IP_BYTES, ASGI_SCOPE_LIFESPAN, AsgiAppVTable, AsgiBoundAddr,
    AsgiDriverCancelFn, AsgiDriverDestroyFn, AsgiDriverInstallWakerFn, AsgiDriverPollFn,
    AsgiHostCapacities, AsgiStatus, AsgiWakeFn,
};
use crate::demand::{compute_rust_demand, map_config_or_memory};
use crate::driver_future::{MAX_SYNC_POLL_QUANTA, MojoEffectFuture};
use crate::extension_hooks::{AsgiBridgeEnv, AsgiBridgeError, AsgiExtensionList};
use crate::http_bridge::AsgiInvocation;
use crate::lifespan_bridge::{LifespanInvocation, LifespanShutdownResult, LifespanStartupResult};
use crate::memory_bridge::{REGION_BRIDGE, REGION_HOST_META, validate_rust_segment_budget};
use crate::server::{
    HostExecutionStorage, build_prepared_server, layout_envelope, stored_future_layouts,
};
use crate::tokio_runtime::AsgiRustRuntime;
use crate::wake_bridge::{MojoWakeSlot, MojoWaker, WakeBridge};
use crate::ws_bridge::WsConnectionCounter;
use effect::memory::MemoryError;
use effect::{
    Cancellation, ConsoleChannel, DefectKind, Effect, Exit, Fiber, NativeContext,
    OwnedCancellationWait, PreparedCancellationPool, PreparedDiagnostics, StandardConsole, effect,
    effect_drop_guard, effect_fail, effect_finalizer, effect_from_result, effect_future,
    effect_map, effect_map_error, effect_scope, effect_sync,
};
use effect_server::native::axum::body::Body;
use effect_server::native::http;
use effect_server::{PreparedHostResult, Request, ServerError, ServerHost};
use mojo_effect_bridge::allocator::{MAX_IP_ADDR_TEXT_BYTES, StackIpBuf};
use mojo_effect_bridge::tokio_runtime::SharedTokioHandle;
use std::alloc::Layout;
use std::ffi::c_void;
use std::future::Future;
use std::net::SocketAddr;
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::task::{Context, Poll};
use std::time::Duration;
use tokio::sync::{Notify, oneshot};

/// Compile-time proof that formatted IPv4/IPv6 text always fits inside `AsgiBoundAddr::ip_bytes`.
const _: () = assert!(MAX_IP_ADDR_TEXT_BYTES <= ASGI_BOUND_ADDR_IP_BYTES);

/// Current lifecycle phase of a running `AsgiRustHost`.
enum HostLifecycleState {
    /// Host is running lifespan startup or binding its TCP listener.
    Starting,
    /// Listener is bound and serving traffic at the recorded socket address.
    Ready(SocketAddr),
    /// Startup or runtime execution failed with a terminal status.
    Failed(AsgiStatus),
    /// Host drained and completed shutdown cleanly or with a shutdown status.
    ShutdownDone(AsgiStatus),
}

/// Shared synchronized host lifecycle state bridged between Rust tasks and Mojo FFI polling.
struct SharedHostState {
    /// Current lifecycle phase.
    lifecycle: Mutex<HostLifecycleState>,
    /// Accumulated diagnostic error string for test/caller inspection.
    last_error: Mutex<Option<String>>,
    /// Optional regional prepared diagnostics ring buffer.
    diagnostics: Option<PreparedDiagnostics>,
    /// Whether `ASGI_LOG_ERRORS` console logging was enabled at host startup.
    log_errors: bool,
    /// Mojo wake slot notified when the listener binds or startup fails.
    ready_wake: MojoWakeSlot,
    /// Mojo wake slot notified when host shutdown completes.
    shutdown_wake: MojoWakeSlot,
    /// Notification waking the host wait loop on `asgi_host_request_shutdown`.
    shutdown_notify: Notify,
}

impl SharedHostState {
    /// Construct initial `Starting` state armed with the caller's readiness waker.
    fn new(ready_waker: MojoWaker, diagnostics: Option<PreparedDiagnostics>) -> Self {
        let ready_wake = MojoWakeSlot::new();
        ready_wake.set(ready_waker);
        // Documented opt-in diagnostic flag in `mpkgs/asgi/README.md` (`ASGI_LOG_ERRORS=1`);
        // `crates/effect` exposes no environment-variable provider, so read once at host startup.
        let log_errors = std::env::var_os("ASGI_LOG_ERRORS").is_some();
        Self {
            lifecycle: Mutex::new(HostLifecycleState::Starting),
            last_error: Mutex::new(None),
            diagnostics,
            log_errors,
            ready_wake,
            shutdown_wake: MojoWakeSlot::new(),
            shutdown_notify: Notify::new(),
        }
    }

    /// Record a diagnostic message in optional `PreparedDiagnostics`, optional stderr console,
    /// and `last_error`.
    fn record_error(&self, msg: String) {
        if let Some(ref diagnostics) = self.diagnostics {
            let _ = diagnostics.try_record(DefectKind::Custom, &msg);
        }
        if self.log_errors {
            let _ =
                StandardConsole.write_fmt(ConsoleChannel::Error, format_args!("[asgi_host] {msg}"));
        }
        let mut slot = self
            .last_error
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if let Some(prev) = slot.as_mut() {
            prev.push_str(" | ");
            prev.push_str(&msg);
        } else {
            *slot = Some(msg);
        }
    }

    /// Transition lifecycle to `Ready(addr)` and wake the Mojo readiness waiter.
    fn set_ready(&self, addr: SocketAddr) {
        let mut guard = self
            .lifecycle
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        *guard = HostLifecycleState::Ready(addr);
        drop(guard);
        self.ready_wake.notify();
    }

    /// Transition lifecycle to `Failed(status)` and wake both readiness and shutdown waiters.
    fn set_failed(&self, status: AsgiStatus) {
        let mut guard = self
            .lifecycle
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        *guard = HostLifecycleState::Failed(status);
        drop(guard);
        self.ready_wake.notify();
        self.shutdown_wake.notify();
    }

    /// Transition lifecycle to `ShutdownDone(status)` and wake both readiness and shutdown waiters.
    fn set_shutdown_done(&self, status: AsgiStatus) {
        let mut guard = self
            .lifecycle
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        *guard = HostLifecycleState::ShutdownDone(status);
        drop(guard);
        self.ready_wake.notify();
        self.shutdown_wake.notify();
    }
}

/// Live ASGI 3.0 lifespan session retained until `lifespan.shutdown` completes on scope close.
struct ActiveLifespan {
    /// Lifespan invocation handle delivering `lifespan.shutdown`.
    invocation: Arc<AsgiInvocation>,
    /// Oneshot receiver awaiting `lifespan.shutdown.complete` / `failed`.
    shutdown_rx: Mutex<Option<oneshot::Receiver<LifespanShutdownResult>>>,
    /// Forked Mojo lifespan fiber interrupted once shutdown settles.
    fiber: Fiber<AsgiStatus, AsgiBridgeError>,
}

/// Terminal outcome of the background host lifecycle task.
enum HostTaskOutcome {
    /// Host failed before or during serving.
    Failed(AsgiStatus),
    /// Host completed graceful shutdown with the resulting status.
    ShutdownDone(AsgiStatus),
}

/// Inputs moved into the background host lifecycle task so all regional handles drop before notify.
struct HostTaskInputs {
    /// Whether ASGI lifespan startup/shutdown is active.
    enable_lifespan: bool,
    /// Monomorphized Mojo application vtable.
    app: AsgiAppVTable,
    /// Lifespan shutdown grace timeout.
    drain_timeout: Duration,
    /// Shared host lifecycle state.
    shared: Arc<SharedHostState>,
    /// Host stop cancellation token linked to `rt.host_cancellation`.
    task_stop: Cancellation,
    /// Regional WebSocket connection counter signaled during graceful shutdown.
    ws_counter: WsConnectionCounter,
    /// Shared slot publishing the bound socket address to endpoints.
    bound_addr_slot: Arc<OnceLock<SocketAddr>>,
    /// Prepared `effect_server::PreparedServer` ready for `with_host`.
    prepared: effect_server::PreparedServer<AsgiBridgeError, AsgiBridgeEnv>,
    /// Regional host execution frame pools and scopes.
    storage: HostExecutionStorage,
    /// Root Effect environment for `run_with_frames`.
    root_env: Arc<AsgiBridgeEnv>,
    /// Typed `REGION_BRIDGE` marker proving bridge partition accounting.
    _bridge_marker: effect::memory::FrameReservation<'static, u64>,
}

/// Compact capture payload passed into the outer lifespan `effect_scope!` body closure.
struct LifespanScopeInputs {
    /// Monomorphized Mojo application vtable.
    app: AsgiAppVTable,
    /// Lifespan shutdown grace timeout.
    drain_timeout: Duration,
    /// Inert `PreparedServer::with_host` effect executed after `lifespan.startup.complete`.
    host_run_effect: Effect<AsgiStatus, AsgiBridgeError, AsgiBridgeEnv>,
    /// Flag set if `lifespan.shutdown` fails or times out during scope close.
    shutdown_failed: Arc<AtomicBool>,
}

/// Exact recipe capture layout for the outer lifespan `effect_scope!` body closure.
#[must_use]
pub(crate) const fn lifespan_scope_capture_layout() -> Layout {
    Layout::new::<Arc<LifespanScopeInputs>>()
}

/// Arguments passed into the named `run_host_wait_and_drain` future.
struct HostWaitArgs {
    /// Bound `ServerHost` stopped and drained on shutdown.
    host: ServerHost,
    /// Shared host state carrying `shutdown_notify`.
    shared_wait: Arc<SharedHostState>,
    /// Optional cloned host-stop cancellation token.
    stop_inner: Result<Cancellation, MemoryError>,
    /// Optional cloned WebSocket counter signaled before `host.stop()`.
    ws_stop_inner: Result<WsConnectionCounter, MemoryError>,
}

/// Arguments passed into the named `run_lifespan_driver` future.
struct LifespanDriverArgs {
    /// Monomorphized Mojo application vtable.
    app: AsgiAppVTable,
    /// Shared lifespan invocation state.
    invocation: Arc<AsgiInvocation>,
    /// Cross-runtime wake bridge.
    wake_bridge: Arc<WakeBridge>,
}

/// Arguments passed into the named `run_lifespan_startup` future.
struct LifespanStartupArgs {
    /// Optional oneshot receiver awaiting `lifespan.startup.complete` / `failed`.
    rx: Option<oneshot::Receiver<LifespanStartupResult>>,
    /// Forked lifespan fiber returned alongside the startup outcome.
    ls_fiber: Fiber<AsgiStatus, AsgiBridgeError>,
}

/// Arguments passed into the named `run_lifespan_shutdown` future.
struct LifespanShutdownArgs {
    /// Active lifespan invocation handle.
    invocation: Arc<AsgiInvocation>,
    /// Optional shutdown completion receiver.
    rx: Option<oneshot::Receiver<LifespanShutdownResult>>,
    /// Graceful shutdown timeout.
    drain_timeout: Duration,
    /// Failure flag updated on timeout or `lifespan.shutdown.failed`.
    shutdown_failed: Arc<AtomicBool>,
}

/// Named `async fn` awaiting host shutdown or OS signal cancellation and draining `ServerHost`
/// (measured directly by `stored_future_layouts`).
async fn run_host_wait_and_drain(args: HostWaitArgs, _cancel: Cancellation) {
    let HostWaitArgs {
        host,
        shared_wait,
        stop_inner,
        ws_stop_inner,
    } = args;
    // Park at 0% idle CPU until Mojo calls `asgi_host_request_shutdown`
    // or OS SIGINT/SIGTERM triggers `rt.host_cancellation`.
    if let Ok(stop_tok) = stop_inner
        && let Ok(cancelled_fut) = stop_tok.try_cancelled()
    {
        let notified = core::pin::pin!(shared_wait.shutdown_notify.notified());
        let cancelled = core::pin::pin!(cancelled_fut);
        let _ = futures_util::future::select(notified, cancelled).await;
    } else {
        shared_wait.shutdown_notify.notified().await;
    }
    // Signal all active upgraded WebSockets (RFC 6455 1001 Going Away) so
    // `host.drained()` completes promptly even with open browser WS tabs.
    if let Ok(ws_counter_stop) = ws_stop_inner {
        ws_counter_stop.request_shutdown();
    }
    host.stop();
    host.drained().await;
}

/// Witness wrapping `run_host_wait_and_drain` for compiler-derived layout measurement.
async fn run_host_wait_and_drain_witness(
    args: HostWaitArgs,
    _env: Arc<AsgiBridgeEnv>,
    ctx: NativeContext,
) -> Exit<(), AsgiBridgeError> {
    let cancel = match ctx.cancellation().and_then(Cancellation::try_clone) {
        Ok(c) => c,
        Err(err) => return Exit::Fail(AsgiBridgeError::Server(ServerError::Memory(err))),
    };
    run_host_wait_and_drain(args, cancel).await;
    Exit::Success(())
}

/// Named `async fn` driving the Mojo ASGI lifespan future (measured directly by `stored_future_layouts`).
async fn run_lifespan_driver(args: LifespanDriverArgs, cancel: Cancellation) -> AsgiStatus {
    MojoEffectFuture::new(
        args.app,
        ASGI_SCOPE_LIFESPAN,
        args.invocation,
        args.wake_bridge,
        cancel,
    )
    .await
}

/// Witness wrapping `run_lifespan_driver` for compiler-derived layout measurement.
async fn run_lifespan_driver_witness(
    args: LifespanDriverArgs,
    _env: Arc<AsgiBridgeEnv>,
    ctx: NativeContext,
) -> Exit<AsgiStatus, AsgiBridgeError> {
    let cancel = match ctx.cancellation().and_then(Cancellation::try_clone) {
        Ok(c) => c,
        Err(err) => return Exit::Fail(AsgiBridgeError::Server(ServerError::Memory(err))),
    };
    Exit::Success(run_lifespan_driver(args, cancel).await)
}

/// Named `async fn` awaiting `lifespan.startup` settlement (measured directly by `stored_future_layouts`).
async fn run_lifespan_startup(
    args: LifespanStartupArgs,
    _cancel: Cancellation,
) -> (
    Option<LifespanStartupResult>,
    Fiber<AsgiStatus, AsgiBridgeError>,
) {
    let outcome = match args.rx {
        Some(rx) => rx.await.ok(),
        None => None,
    };
    (outcome, args.ls_fiber)
}

/// Witness wrapping `run_lifespan_startup` for compiler-derived layout measurement.
async fn run_lifespan_startup_witness(
    args: LifespanStartupArgs,
    _env: Arc<AsgiBridgeEnv>,
    ctx: NativeContext,
) -> Exit<
    (
        Option<LifespanStartupResult>,
        Fiber<AsgiStatus, AsgiBridgeError>,
    ),
    AsgiBridgeError,
> {
    let cancel = match ctx.cancellation().and_then(Cancellation::try_clone) {
        Ok(c) => c,
        Err(err) => return Exit::Fail(AsgiBridgeError::Server(ServerError::Memory(err))),
    };
    Exit::Success(run_lifespan_startup(args, cancel).await)
}

/// Named `async fn` triggering `lifespan.shutdown` and awaiting settlement up to `drain_timeout`
/// (measured directly by `stored_future_layouts`).
async fn run_lifespan_shutdown(args: LifespanShutdownArgs, _cancel: Cancellation) {
    if let crate::http_bridge::InvocationBody::Lifespan(ls) = &args.invocation.body {
        ls.trigger_shutdown();
    }
    match args.rx {
        Some(rx) => match tokio::time::timeout(args.drain_timeout, rx).await {
            Ok(Ok(LifespanShutdownResult::Complete)) => {}
            Ok(Ok(LifespanShutdownResult::Failed(_)) | Err(_)) | Err(_) => {
                args.shutdown_failed.store(true, Ordering::Release);
            }
        },
        None => {
            args.shutdown_failed.store(true, Ordering::Release);
        }
    }
}

/// Witness wrapping `run_lifespan_shutdown` for compiler-derived layout measurement.
async fn run_lifespan_shutdown_witness(
    args: LifespanShutdownArgs,
    _env: Arc<AsgiBridgeEnv>,
    ctx: NativeContext,
) -> Exit<(), AsgiBridgeError> {
    let cancel = match ctx.cancellation().and_then(Cancellation::try_clone) {
        Ok(c) => c,
        Err(err) => return Exit::Fail(AsgiBridgeError::Server(ServerError::Memory(err))),
    };
    run_lifespan_shutdown(args, cancel).await;
    Exit::Success(())
}

/// Compiler-derived `(work_layout, cleanup_layout)` envelope for all host-runner futures.
///
/// # Errors
/// Returns `MemoryError::InvalidLayout` if layout envelopes cannot be represented.
pub(crate) fn host_runner_execution_layouts() -> Result<(Layout, Layout), MemoryError> {
    let [wait_w0, wait_w1] = stored_future_layouts(run_host_wait_and_drain_witness);
    let [drv_w0, drv_w1] = stored_future_layouts(run_lifespan_driver_witness);
    let [start_w0, start_w1] = stored_future_layouts(run_lifespan_startup_witness);
    let [shut_w0, shut_w1] = stored_future_layouts(run_lifespan_shutdown_witness);
    let work = layout_envelope(&[
        wait_w0, wait_w1, drv_w0, drv_w1, start_w0, start_w1, shut_w0, shut_w1,
    ])?;
    let cleanup = layout_envelope(&[shut_w0, shut_w1])?;
    Ok((work, cleanup))
}

/// Map `AsgiBridgeError` into its C-ABI `AsgiStatus` equivalent.
const fn map_bridge_error_status(err: &AsgiBridgeError) -> AsgiStatus {
    match err {
        AsgiBridgeError::Server(ServerError::Memory(mem)) => AsgiStatus::from_memory(*mem),
        AsgiBridgeError::Server(ServerError::Io(_)) => AsgiStatus::Invalid,
        AsgiBridgeError::Server(_)
        | AsgiBridgeError::Configuration(_)
        | AsgiBridgeError::Bridge(_) => AsgiStatus::Config,
        AsgiBridgeError::ShortCircuit(_) => AsgiStatus::Protocol,
    }
}

/// Interpret the guarded `PreparedHostResult` into a terminal `AsgiStatus`.
fn interpret_prepared_host_result(
    result: &PreparedHostResult<(), AsgiBridgeError, AsgiBridgeEnv>,
    shared: &SharedHostState,
) -> AsgiStatus {
    match &**result {
        Exit::Success(()) | Exit::Interrupted => AsgiStatus::Ok,
        Exit::Fail(err) => {
            shared.record_error(format!("host run failed: {err:?}"));
            map_bridge_error_status(err)
        }
        Exit::Die(d) => {
            shared.record_error(format!("host run defect: {d:?}"));
            AsgiStatus::Defect
        }
        Exit::FinalizationFailed(f) => match &f.primary {
            effect::PrimaryOutcome::Succeeded | effect::PrimaryOutcome::WasInterrupted => {
                AsgiStatus::Ok
            }
            effect::PrimaryOutcome::Failed(err) => {
                shared.record_error(format!("host primary failed with finalization: {err:?}"));
                AsgiStatus::Config
            }
            effect::PrimaryOutcome::Defected(d) => {
                shared.record_error(format!("host primary defected with finalization: {d:?}"));
                AsgiStatus::Defect
            }
        },
    }
}

/// Build the typed Lifespan startup `Effect` forked onto `scope` via `HasTaskSpawner` (`TokioTasks`).
fn build_lifespan_acquire_effect(
    scope: &effect::Scope<AsgiBridgeError>,
    app: AsgiAppVTable,
) -> Effect<Option<ActiveLifespan>, AsgiBridgeError, AsgiBridgeEnv> {
    let wake_bridge = Arc::new(WakeBridge::new());
    let (ls_inv, startup_rx, shutdown_rx) = LifespanInvocation::new(Arc::clone(&wake_bridge));
    let invocation = Arc::new(AsgiInvocation::new_lifespan(ls_inv));
    let driver_args = LifespanDriverArgs {
        app,
        invocation: Arc::clone(&invocation),
        wake_bridge,
    };
    let ls_effect: Effect<AsgiStatus, AsgiBridgeError, AsgiBridgeEnv> = effect_future! {
        once;
        body: move |cancel| run_lifespan_driver(driver_args, cancel),
    };
    let fork_lifespan = effect_scope! {
        fork;
        scope: scope,
        program: ls_effect,
    };
    let startup_slot = Arc::new(Mutex::new(Some(startup_rx)));
    let shutdown_slot = Arc::new(Mutex::new(Some(shutdown_rx)));
    effect! {
        bind;
        program: fork_lifespan,
        body: move |ls_fiber| {
            let rx = startup_slot
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take();
            let start_args = LifespanStartupArgs { rx, ls_fiber };
            let await_startup: Effect<
                (
                    Option<LifespanStartupResult>,
                    Fiber<AsgiStatus, AsgiBridgeError>,
                ),
                AsgiBridgeError,
                AsgiBridgeEnv,
            > = effect_future! {
                once;
                body: move |cancel| run_lifespan_startup(start_args, cancel),
            };
            let inv_ok = Arc::clone(&invocation);
            let shutdown_slot_ok = Arc::clone(&shutdown_slot);
            effect! {
                bind;
                program: await_startup,
                body: move |(startup_outcome, fiber)| match startup_outcome {
                    Some(LifespanStartupResult::Complete) => {
                        let active = ActiveLifespan {
                            invocation: Arc::clone(&inv_ok),
                            shutdown_rx: Mutex::new(
                                shutdown_slot_ok
                                    .lock()
                                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                                    .take(),
                            ),
                            fiber,
                        };
                        effect_from_result! { once; result: Ok(Some(active)), }
                    }
                    Some(LifespanStartupResult::Unsupported) => effect_map! {
                        program: effect_scope! {
                            join;
                            fiber: fiber,
                        },
                        map: |_status| None,
                    },
                    Some(LifespanStartupResult::Failed(_)) | None => {
                        let interrupt_ls = effect_scope! {
                            interrupt;
                            fiber: fiber,
                        };
                        effect! {
                            bind;
                            program: interrupt_ls,
                            body: move |_exit| effect_fail! {
                                error: AsgiBridgeError::Bridge("lifespan startup failed"),
                            },
                        }
                    }
                },
            }
        },
    }
}

/// Build the typed Lifespan shutdown finalizer `Effect` executed on `RunFrames::work` strictly
/// AFTER `ServerHost::drained()` completes and BEFORE the lifespan fiber finalizer runs.
fn build_lifespan_shutdown_effect(
    active: ActiveLifespan,
    drain_timeout: Duration,
    shutdown_failed: Arc<AtomicBool>,
) -> Effect<(), AsgiBridgeError, AsgiBridgeEnv> {
    let rx = active
        .shutdown_rx
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .take();
    let args = LifespanShutdownArgs {
        invocation: active.invocation,
        rx,
        drain_timeout,
        shutdown_failed,
    };
    let trigger_and_await_shutdown: Effect<(), AsgiBridgeError, AsgiBridgeEnv> = effect_future! {
        once;
        body: move |cancel| run_lifespan_shutdown(args, cancel),
    };
    let interrupt_fiber = effect_scope! {
        interrupt;
        fiber: active.fiber,
    };
    effect! {
        bind;
        program: trigger_and_await_shutdown,
        body: move |()| effect_map! {
            program: interrupt_fiber.clone(),
            map: |_exit| (),
        },
    }
}

/// Compose the full ASGI 3.0 host lifecycle (optional Lifespan startup -> `with_host` ->
/// Lifespan shutdown) using `effect_finalizer!` + outer `effect_map!` so shutdown runs on
/// `RunFrames::work` and `shutdown_failed` is read strictly after scope close finishes.
fn build_host_lifecycle_effect(
    enable_lifespan: bool,
    app: AsgiAppVTable,
    drain_timeout: Duration,
    storage: &HostExecutionStorage,
    host_run_effect: Effect<AsgiStatus, AsgiBridgeError, AsgiBridgeEnv>,
) -> Effect<HostTaskOutcome, AsgiBridgeError, AsgiBridgeEnv> {
    if !enable_lifespan {
        return effect_map! {
            program: host_run_effect,
            map: HostTaskOutcome::ShutdownDone,
        };
    }
    let shutdown_failed = Arc::new(AtomicBool::new(false));
    let shutdown_failed_outer = Arc::clone(&shutdown_failed);
    let scope_inputs = Arc::new(LifespanScopeInputs {
        app,
        drain_timeout,
        host_run_effect,
        shutdown_failed,
    });
    let scoped_host: Effect<AsgiStatus, AsgiBridgeError, AsgiBridgeEnv> = effect_scope! {
        storage: &storage.construction,
        execution: &storage.execution,
        body: move |scope| {
            let acquire_lifespan = build_lifespan_acquire_effect(&scope, scope_inputs.app);
            // `Scope` is `Send + !Sync`; wrap in `Mutex` so `bind`'s `Fn + Sync` closure can
            // register `effect_finalizer!` cleanly without holding the lock across execution.
            let scope_slot = Mutex::new(scope);
            let inputs_after = Arc::clone(&scope_inputs);
            effect! {
                bind;
                program: acquire_lifespan,
                body: move |maybe_active| {
                    let host_run = inputs_after.host_run_effect.clone();
                    let Some(active) = maybe_active else {
                        return host_run;
                    };
                    let shutdown_eff = build_lifespan_shutdown_effect(
                        active,
                        inputs_after.drain_timeout,
                        Arc::clone(&inputs_after.shutdown_failed),
                    );
                    let register_shutdown = {
                        let scope_guard = scope_slot
                            .lock()
                            .unwrap_or_else(std::sync::PoisonError::into_inner);
                        effect_finalizer! {
                            scope: *scope_guard,
                            body: shutdown_eff,
                        }
                    };
                    effect! {
                        bind;
                        program: register_shutdown,
                        body: move |()| host_run.clone(),
                    }
                },
            }
        },
    };
    effect_map! {
        program: scoped_host,
        map: move |host_status| {
            let final_status = if host_status == AsgiStatus::Ok
                && shutdown_failed_outer.load(Ordering::Acquire)
            {
                AsgiStatus::Defect
            } else {
                host_status
            };
            HostTaskOutcome::ShutdownDone(final_status)
        },
    }
}

/// Execute the full prepared ASGI host lifecycle inside the caller's regional `RunFrames`.
async fn run_host_task(inputs: HostTaskInputs) -> HostTaskOutcome {
    let HostTaskInputs {
        enable_lifespan,
        app,
        drain_timeout,
        shared: shared_task,
        task_stop,
        ws_counter,
        bound_addr_slot,
        prepared,
        storage,
        root_env,
        _bridge_marker,
    } = inputs;

    let shared_use = Arc::clone(&shared_task);
    let stop_use = match task_stop.try_clone() {
        Ok(c) => c,
        Err(e) => return HostTaskOutcome::Failed(AsgiStatus::from_memory(e)),
    };
    let ws_counter_use = match ws_counter.try_clone() {
        Ok(c) => c,
        Err(e) => return HostTaskOutcome::Failed(AsgiStatus::from_memory(e)),
    };
    let bound_slot_use = Arc::clone(&bound_addr_slot);

    let host_effect = match effect_server::server! {
        with_host;
        source: prepared,
        storage: &storage.construction,
        execution: &storage.execution,
        body: move |host: ServerHost| {
            let addr = host.address;
            let shared_ready = Arc::clone(&shared_use);
            let bound_slot_inner = Arc::clone(&bound_slot_use);
            let wait_args = HostWaitArgs {
                host,
                shared_wait: Arc::clone(&shared_use),
                stop_inner: stop_use.try_clone(),
                ws_stop_inner: ws_counter_use.try_clone(),
            };
            let publish_ready: Effect<(), AsgiBridgeError, AsgiBridgeEnv> = effect_sync! {
                once;
                body: move || {
                    let _ = bound_slot_inner.set(addr);
                    shared_ready.set_ready(addr);
                },
            };
            let wait_and_drain: Effect<(), AsgiBridgeError, AsgiBridgeEnv> = effect_future! {
                once;
                body: move |cancel| run_host_wait_and_drain(wait_args, cancel),
            };
            effect! {
                bind;
                program: publish_ready,
                body: move |()| wait_and_drain.clone(),
            }
        },
    } {
        Ok(eff) => eff,
        Err(err) => {
            shared_task.record_error(format!("PreparedServer::with_host failed: {err:?}"));
            return HostTaskOutcome::Failed(AsgiStatus::from_memory(err));
        }
    };

    let shared_host_exit = Arc::clone(&shared_task);
    let host_run_effect: Effect<AsgiStatus, AsgiBridgeError, AsgiBridgeEnv> = effect_map! {
        program: effect_map_error! {
            program: host_effect,
            map: |never| match never {},
        },
        map: move |result| interpret_prepared_host_result(&result, &shared_host_exit),
    };
    let host_lifecycle = build_host_lifecycle_effect(
        enable_lifespan,
        app,
        drain_timeout,
        &storage,
        host_run_effect,
    );

    let run_frames = match storage.frames.try_clone() {
        Ok(f) => f,
        Err(e) => return HostTaskOutcome::Failed(AsgiStatus::from_memory(e)),
    };
    let exit = effect! {
        run_with_frames;
        program: host_lifecycle,
        environment: root_env,
        frames: run_frames,
    }
    .await;

    interpret_outer_exit(exit, &shared_task, &storage)
}

/// Convert the outer `run_with_frames` exit into `HostTaskOutcome`, recording diagnostics on error.
fn interpret_outer_exit(
    exit: Exit<HostTaskOutcome, AsgiBridgeError>,
    shared_task: &SharedHostState,
    storage: &HostExecutionStorage,
) -> HostTaskOutcome {
    match exit {
        Exit::Success(outcome) => {
            if let HostTaskOutcome::ShutdownDone(status) = outcome
                && status != AsgiStatus::Ok
            {
                shared_task.record_error(format!(
                    "host shutdown status={status:?}; {}",
                    storage.diag_summary()
                ));
            }
            outcome
        }
        Exit::Interrupted => HostTaskOutcome::ShutdownDone(AsgiStatus::Ok),
        Exit::Fail(AsgiBridgeError::Bridge("lifespan startup failed")) => {
            HostTaskOutcome::Failed(AsgiStatus::Defect)
        }
        Exit::Fail(err) => {
            shared_task.record_error(format!(
                "outer host lifecycle failed: {err:?}; {}",
                storage.diag_summary()
            ));
            HostTaskOutcome::Failed(map_bridge_error_status(&err))
        }
        Exit::Die(d) => {
            shared_task.record_error(format!(
                "outer host defect: {d:?}; {}",
                storage.diag_summary()
            ));
            HostTaskOutcome::Failed(AsgiStatus::Defect)
        }
        Exit::FinalizationFailed(f) => {
            shared_task.record_error(format!(
                "outer host finalization: {f:?}; {}",
                storage.diag_summary()
            ));
            HostTaskOutcome::Failed(AsgiStatus::Defect)
        }
    }
}

/// Construct the root `AsgiBridgeEnv` carrying regional runtime, provider, memory, and optional `OTel` handles.
fn build_root_bridge_env(
    rt: &AsgiRustRuntime,
    extensions: &AsgiExtensionList,
) -> Result<Arc<AsgiBridgeEnv>, AsgiStatus> {
    // Keep `root_cancel` distinct from `host_stop` in an exact 1-slot prepared regional
    // cancellation pool so graceful `request_shutdown` drains connections via
    // `host.stop()` + `host.drained().await` without prematurely interrupting active scopes.
    let host_cancel_pool = PreparedCancellationPool::prepare(&rt.memory, REGION_HOST_META, 1, 1)
        .map_err(AsgiStatus::from_memory)?;
    let root_cancel = host_cancel_pool
        .reserve()
        .map_err(AsgiStatus::from_memory)?;
    let placeholder_req = Request::from_native(http::Request::new(Body::empty()), root_cancel)
        .map_err(AsgiStatus::from_memory)?;

    #[cfg(feature = "otel")]
    let (otel, tracer) = if let Some(pair) = extensions.otel_backend() {
        pair
    } else {
        crate::extension_hooks::build_fallback_otel_env(&rt.memory, REGION_HOST_META)
            .map_err(AsgiStatus::from_memory)?
    };
    #[cfg(not(feature = "otel"))]
    let _ = extensions;

    Ok(Arc::new(AsgiBridgeEnv {
        runtime: rt.runtime.try_clone().map_err(AsgiStatus::from_memory)?,
        providers: rt.providers.try_clone().map_err(AsgiStatus::from_memory)?,
        task_admission: rt
            .task_admission
            .try_clone()
            .map_err(AsgiStatus::from_memory)?,
        request: placeholder_req,
        memory: rt.memory.try_clone().map_err(AsgiStatus::from_memory)?,
        #[cfg(feature = "otel")]
        otel,
        #[cfg(feature = "otel")]
        tracer,
    }))
}

/// Live ASGI host running `PreparedServer::with_host` inside `effect_tokio`'s regional runtime.
pub struct AsgiRustHost {
    /// Shared lifecycle state and wake slots.
    shared: Arc<SharedHostState>,
    /// Per-request `on_error` diagnostic summary sink.
    diag_sink: Arc<Mutex<Option<String>>>,
    /// Cloned `RunFrames` handle retained for frame-usage inspection.
    frames_diag: effect::memory::RunFrames,
    /// Host cancellation handle linked to `rt.host_cancellation`.
    host_stop: Cancellation,
    /// Cloned shared Tokio handle used to join teardown on drop.
    shared_tokio: SharedTokioHandle,
    /// Background Tokio task running `run_host_task`.
    task: Option<tokio::task::JoinHandle<()>>,
}

/// Spawn the background Tokio lifecycle task so every regional handle drops strictly BEFORE
/// notifying the Mojo caller of failure or shutdown completion.
fn spawn_host_lifecycle_task(
    rt: &AsgiRustRuntime,
    inputs: HostTaskInputs,
    shared_task: Arc<SharedHostState>,
) -> tokio::task::JoinHandle<()> {
    rt.runtime.spawn(async move {
        let outcome = run_host_task(inputs).await;
        match outcome {
            HostTaskOutcome::Failed(status) => shared_task.set_failed(status),
            HostTaskOutcome::ShutdownDone(status) => shared_task.set_shutdown_done(status),
        }
    })
}

impl AsgiRustHost {
    /// Start Lifespan (if enabled) and `PreparedServer::with_host` asynchronously on `rt`.
    /// Wakes `mojo_wake_fn(mojo_wake_ctx)` as soon as the TCP listener is bound or startup fails.
    ///
    /// # Errors
    /// Returns `AsgiStatus` synchronously for invalid bind address, invalid capacities,
    /// or insufficient consumer `AsgiRustSegmentBudget`.
    #[allow(clippy::too_many_arguments)]
    pub fn start(
        rt: &AsgiRustRuntime,
        capacities: AsgiHostCapacities,
        app: AsgiAppVTable,
        bind_addr: SocketAddr,
        root_path: Arc<[u8]>,
        extensions: &AsgiExtensionList,
        mojo_wake_ctx: *mut c_void,
        mojo_wake_fn: AsgiWakeFn,
    ) -> Result<Self, AsgiStatus> {
        let floor = compute_rust_demand(&rt.config, &capacities).map_err(map_config_or_memory)?;
        validate_rust_segment_budget(&rt.budget, &floor).map_err(AsgiStatus::from_memory)?;

        let storage = HostExecutionStorage::prepare(&rt.memory, &rt.config, &capacities)
            .map_err(AsgiStatus::from_memory)?;
        let frames_diag = storage
            .frames
            .try_clone()
            .map_err(AsgiStatus::from_memory)?;

        let bound_addr_slot = Arc::new(OnceLock::new());
        let ws_max = if capacities.enable_websockets != 0 {
            usize::try_from(capacities.max_ws_connections).map_err(|_| AsgiStatus::Config)?
        } else {
            0
        };
        let ws_counter =
            WsConnectionCounter::prepare(&rt.memory, ws_max).map_err(AsgiStatus::from_memory)?;
        let ws_counter_for_task = ws_counter.try_clone().map_err(AsgiStatus::from_memory)?;

        let host_diagnostics = rt
            .diagnostics
            .as_ref()
            .map(PreparedDiagnostics::try_clone)
            .transpose()
            .map_err(AsgiStatus::from_memory)?;
        let shared = Arc::new(SharedHostState::new(
            MojoWaker::new(mojo_wake_ctx, mojo_wake_fn),
            host_diagnostics,
        ));
        let diag_sink = Arc::new(Mutex::new(None));
        let prepared = build_prepared_server(
            &rt.memory,
            &storage,
            bind_addr,
            root_path,
            capacities,
            app,
            extensions,
            Arc::clone(&bound_addr_slot),
            ws_counter,
            &diag_sink,
        )?;

        let host_stop = rt
            .host_cancellation
            .try_child()
            .map_err(AsgiStatus::from_memory)?;
        let root_env = build_root_bridge_env(rt, extensions)?;

        let shared_task = Arc::clone(&shared);
        let task_stop = host_stop.try_clone().map_err(AsgiStatus::from_memory)?;
        let drain_timeout = Duration::from_millis(u64::from(capacities.drain_timeout_ms));
        let enable_lifespan = capacities.enable_lifespan != 0;

        // Reserve a typed `u64` marker frame in `REGION_BRIDGE` to prove bridge partition accounting.
        let bridge_marker = rt
            .memory
            .frames(REGION_BRIDGE, 1, Layout::new::<u64>())
            .and_then(|pool| pool.reserve::<u64>())
            .map_err(AsgiStatus::from_memory)?;

        let shared_tokio = rt.shared_tokio_handle()?;
        let inputs = HostTaskInputs {
            enable_lifespan,
            app,
            drain_timeout,
            shared: Arc::clone(&shared_task),
            task_stop,
            ws_counter: ws_counter_for_task,
            bound_addr_slot,
            prepared,
            storage,
            root_env,
            _bridge_marker: bridge_marker,
        };
        let task = spawn_host_lifecycle_task(rt, inputs, shared_task);

        Ok(Self {
            shared,
            diag_sink,
            frames_diag,
            host_stop,
            shared_tokio,
            task: Some(task),
        })
    }

    /// Format a compact debug string of `RunFrames` work and cleanup utilization.
    #[must_use]
    pub fn frames_usage_debug(&self) -> String {
        let u = self.frames_diag.usage();
        format!(
            "work={}/{}(peak={},att={}) cleanup={}/{}(peak={},att={},ref={})",
            u.work.active,
            u.work.capacity,
            u.work.high_water_active,
            u.work.attempts,
            u.cleanup.active,
            u.cleanup.capacity,
            u.cleanup.high_water_active,
            u.cleanup.attempts,
            u.cleanup.refusals,
        )
    }

    /// Return the combined host and request-level diagnostic error message, if any.
    #[must_use]
    pub fn last_error(&self) -> Option<String> {
        let host_err = self
            .shared
            .last_error
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .clone();
        let req_err = self
            .diag_sink
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .clone();
        match (host_err, req_err) {
            (Some(h), Some(r)) => Some(format!("{h} | {r}")),
            (Some(h), None) => Some(h),
            (None, Some(r)) => Some(r),
            (None, None) => None,
        }
    }

    /// Poll whether the host TCP listener is bound (`Ok`) or still starting (`Pending`).
    pub fn poll_ready(&self, out_addr: &mut AsgiBoundAddr) -> AsgiStatus {
        let guard = self
            .shared
            .lifecycle
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        match *guard {
            HostLifecycleState::Starting => AsgiStatus::Pending,
            HostLifecycleState::Ready(addr) => {
                *out_addr = encode_bound_addr(addr);
                AsgiStatus::Ok
            }
            HostLifecycleState::Failed(status) => status,
            HostLifecycleState::ShutdownDone(status) => {
                if status == AsgiStatus::Ok {
                    AsgiStatus::Cancelled
                } else {
                    status
                }
            }
        }
    }

    /// Request graceful host shutdown, waking the wait loop to stop and drain connections.
    pub fn request_shutdown(&self) {
        self.shared.shutdown_notify.notify_waiters();
    }

    /// Poll whether host drain and lifespan shutdown have settled, arming the Mojo waker if pending.
    pub fn poll_shutdown(
        &self,
        mojo_wake_ctx: *mut c_void,
        mojo_wake_fn: AsgiWakeFn,
    ) -> AsgiStatus {
        let guard = self
            .shared
            .lifecycle
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        match *guard {
            HostLifecycleState::ShutdownDone(status) | HostLifecycleState::Failed(status) => status,
            HostLifecycleState::Starting | HostLifecycleState::Ready(_) => {
                self.shared
                    .shutdown_wake
                    .set(MojoWaker::new(mojo_wake_ctx, mojo_wake_fn));
                drop(guard);
                // Re-check after arming wake slot to eliminate race window.
                let guard2 = self
                    .shared
                    .lifecycle
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                match *guard2 {
                    HostLifecycleState::ShutdownDone(status)
                    | HostLifecycleState::Failed(status) => status,
                    HostLifecycleState::Starting | HostLifecycleState::Ready(_) => {
                        AsgiStatus::Pending
                    }
                }
            }
        }
    }

    /// Stop the host task and join teardown so every regional handle releases before return.
    pub fn destroy(&mut self) {
        self.shared.ready_wake.clear();
        self.shared.shutdown_wake.clear();
        self.request_shutdown();
        let _ = self.host_stop.request();
        if let Some(handle) = self.task.take() {
            handle.abort();
            let _ = self.shared_tokio.block_on_safe(handle);
        }
    }
}

impl Drop for AsgiRustHost {
    fn drop(&mut self) {
        self.destroy();
    }
}

/// Encode a `SocketAddr` into a C-ABI `AsgiBoundAddr` without clamping (proven by compile-time assert).
#[must_use]
fn encode_bound_addr(addr: SocketAddr) -> AsgiBoundAddr {
    let mut out = AsgiBoundAddr::default();
    let ip_buf = StackIpBuf::format_ip(addr.ip());
    let bytes = ip_buf.as_bytes();
    let len = bytes.len();
    if let (Some(dst), Some(src)) = (out.ip_bytes.get_mut(..len), bytes.get(..len)) {
        dst.copy_from_slice(src);
    }
    out.ip_len = len;
    out.port = addr.port();
    out
}

/// Future driving an outer Mojo `Effect[A, E, R]` (`RunDriver`) on `effect_tokio::RuntimeOwner::block_on`
/// at 0% idle CPU (no spin loop; parks on OS reactor via `WakeBridge` + `rt.host_cancellation`).
struct OuterMojoEffectFuture {
    /// Exclusive opaque Mojo driver pointer.
    mojo_driver: *mut c_void,
    /// Mojo poll entrypoint.
    poll_fn: AsgiDriverPollFn,
    /// Mojo cancel entrypoint.
    cancel_fn: AsgiDriverCancelFn,
    /// Mojo destroy entrypoint.
    destroy_fn: AsgiDriverDestroyFn,
    /// Mojo waker installation entrypoint.
    install_waker_fn: AsgiDriverInstallWakerFn,
    /// Cross-runtime wake bridge.
    wake_bridge: Arc<WakeBridge>,
    /// Cloned host cancellation handle observed during blocking execution.
    host_cancel: Cancellation,
    /// Prepared zero-alloc cancellation wait registration.
    cancel_wait: Option<OwnedCancellationWait>,
    /// Whether `install_waker_fn` has been called on the driver.
    waker_installed: bool,
    /// Whether cancellation has already been forwarded to `mojo_driver`.
    cancel_forwarded: bool,
    /// Whether the Mojo driver has settled and been destroyed.
    finished: bool,
}

// SAFETY: Exclusively owned on the `block_on` task; never polled concurrently.
unsafe impl Send for OuterMojoEffectFuture {}

impl Future for OuterMojoEffectFuture {
    type Output = AsgiStatus;

    fn poll(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        let this = self.get_mut();
        if this.finished {
            return Poll::Ready(AsgiStatus::Ok);
        }

        if !this.waker_installed {
            this.waker_installed = true;
            let _ = this.wake_bridge.register(cx.waker());
            let wake_ptr = Arc::as_ptr(&this.wake_bridge).cast_mut().cast::<c_void>();
            // SAFETY: `mojo_driver` is live and `wake_bridge` outlives this future.
            unsafe {
                (this.install_waker_fn)(this.mojo_driver, wake_ptr, WakeBridge::notify_from_mojo);
            }
        }

        for _ in 0..MAX_SYNC_POLL_QUANTA {
            if !this.cancel_forwarded {
                let mut fired = this.host_cancel.is_requested();
                if !fired
                    && let Some(wait) = this.cancel_wait.as_mut()
                    && core::pin::pin!(wait.wait_ref()).poll(cx).is_ready()
                {
                    fired = true;
                }
                if fired {
                    this.cancel_wait = None;
                    this.cancel_forwarded = true;
                    // SAFETY: forward OS/host cancellation into the outer Mojo Effect driver.
                    unsafe { (this.cancel_fn)(this.mojo_driver) };
                }
            }

            let poll_guard = this.wake_bridge.enter_poll();
            // SAFETY: `mojo_driver` is live and exclusively polled here.
            let code = unsafe { (this.poll_fn)(this.mojo_driver) };
            drop(poll_guard);
            let status = AsgiStatus::from_code(code);
            if status != AsgiStatus::Pending {
                this.finished = true;
                let drv = this.mojo_driver;
                this.mojo_driver = core::ptr::null_mut();
                if !drv.is_null() {
                    // SAFETY: destroy outer driver once after settlement.
                    unsafe { (this.destroy_fn)(drv) };
                }
                return Poll::Ready(status);
            }

            if !this.wake_bridge.register(cx.waker()) {
                return Poll::Pending;
            }
        }

        cx.waker().wake_by_ref();
        Poll::Pending
    }
}

impl Drop for OuterMojoEffectFuture {
    fn drop(&mut self) {
        if !self.finished && !self.mojo_driver.is_null() {
            if !self.cancel_forwarded {
                self.cancel_forwarded = true;
                // SAFETY: notify Mojo cancellation before teardown.
                unsafe { (self.cancel_fn)(self.mojo_driver) };
            }
            let drv = self.mojo_driver;
            self.mojo_driver = core::ptr::null_mut();
            // SAFETY: destroy outer driver once on drop.
            unsafe { (self.destroy_fn)(drv) };
            self.finished = true;
        }
    }
}

/// Drive ANY outer Mojo `Effect[A, E, R]` to settlement on `rt.runtime.block_on(...)` at 0% idle CPU.
#[must_use]
pub fn run_mojo_effect_blocking(
    rt: &AsgiRustRuntime,
    mojo_driver: *mut c_void,
    poll_fn: AsgiDriverPollFn,
    cancel_fn: AsgiDriverCancelFn,
    destroy_fn: AsgiDriverDestroyFn,
    install_waker_fn: AsgiDriverInstallWakerFn,
) -> AsgiStatus {
    if mojo_driver.is_null() {
        return AsgiStatus::Invalid;
    }
    let pre_guard = effect_drop_guard! {
        value: mojo_driver,
        cleanup: move |drv: *mut c_void| {
            // SAFETY: caller transferred exclusive ownership of `mojo_driver` to this runner.
            unsafe {
                (cancel_fn)(drv);
                (destroy_fn)(drv);
            }
        },
    };
    let wake_bridge = Arc::new(WakeBridge::new());
    let Ok(host_cancel) = rt.host_cancellation.try_clone() else {
        return AsgiStatus::MemoryClosed;
    };
    let cancel_wait = if host_cancel.is_requested() {
        None
    } else {
        match host_cancel.reserve_prepared_wait_owned() {
            Ok(wait) => Some(wait),
            Err(err) => return AsgiStatus::from_memory(err),
        }
    };
    let mojo_driver = core::mem::DropGuard::dismiss(pre_guard);

    let fut = OuterMojoEffectFuture {
        mojo_driver,
        poll_fn,
        cancel_fn,
        destroy_fn,
        install_waker_fn,
        wake_bridge,
        host_cancel,
        cancel_wait,
        waker_installed: false,
        cancel_forwarded: false,
        finished: false,
    };
    rt.block_on_safe(fut)
}
