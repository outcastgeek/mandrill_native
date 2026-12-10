//! Non-blocking `AsgiRustHost` lifecycle and outer Mojo `Effect` blocking runner.
//!
//! Coordinates Lifespan startup, `PreparedServer::with_host`, graceful drain, Lifespan
//! shutdown, and 0%-idle-CPU execution via `effect_tokio::RuntimeOwner::block_on`.

use crate::abi::{
    ASGI_SCOPE_LIFESPAN, AsgiAppVTable, AsgiBoundAddr, AsgiDriverCancelFn, AsgiDriverDestroyFn,
    AsgiDriverInstallWakerFn, AsgiDriverPollFn, AsgiHostCapacities, AsgiStatus, AsgiWakeFn,
};
use crate::driver_future::MojoEffectFuture;
use crate::extension_hooks::{AsgiBridgeEnv, AsgiExtensionList};
use crate::http_bridge::AsgiInvocation;
use crate::lifespan_bridge::{LifespanInvocation, LifespanStartupResult};
use crate::memory_bridge::{REGION_BRIDGE, validate_rust_segment_budget};
use crate::demand::compute_rust_demand;
use crate::server::{HostExecutionStorage, build_prepared_server};
use crate::tokio_runtime::AsgiRustRuntime;
use crate::wake_bridge::{MojoWakeSlot, MojoWaker, WakeBridge};
use crate::ws_bridge::WsConnectionCounter;
use axum::body::Body;
use effect::{Cancellation, Exit};
use effect_server::{Request, ServerHost, native_once};
use std::ffi::c_void;
use std::future::Future;
use std::net::SocketAddr;
use std::pin::Pin;
use std::sync::{Arc, Mutex, OnceLock};
use std::task::{Context, Poll};
use std::time::Duration;
use tokio::sync::{Notify, oneshot};

enum HostLifecycleState {
    Starting,
    Ready(SocketAddr),
    Failed(AsgiStatus),
    ShutdownDone(AsgiStatus),
}

struct SharedHostState {
    lifecycle: Mutex<HostLifecycleState>,
    last_error: Mutex<Option<String>>,
    ready_wake: MojoWakeSlot,
    shutdown_wake: MojoWakeSlot,
    shutdown_notify: Notify,
}

impl SharedHostState {
    fn new(ready_waker: MojoWaker) -> Self {
        let ready_wake = MojoWakeSlot::new();
        ready_wake.set(ready_waker);
        Self {
            lifecycle: Mutex::new(HostLifecycleState::Starting),
            last_error: Mutex::new(None),
            ready_wake,
            shutdown_wake: MojoWakeSlot::new(),
            shutdown_notify: Notify::new(),
        }
    }

    #[allow(clippy::print_stderr)]
    fn record_error(&self, msg: String) {
        if std::env::var_os("ASGI_LOG_ERRORS").is_some() {
            eprintln!("[asgi_host] {msg}");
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

    fn set_ready(&self, addr: SocketAddr) {
        let mut guard = self
            .lifecycle
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        *guard = HostLifecycleState::Ready(addr);
        drop(guard);
        self.ready_wake.notify();
    }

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

type LifespanHandle = (
    Arc<AsgiInvocation>,
    oneshot::Receiver<crate::lifespan_bridge::LifespanShutdownResult>,
    tokio::task::JoinHandle<AsgiStatus>,
    Cancellation,
);

/// Live ASGI host running `PreparedServer::with_host` inside `effect_tokio`'s regional runtime.
pub struct AsgiRustHost {
    shared: Arc<SharedHostState>,
    diag_sink: Arc<Mutex<Option<String>>>,
    frames_diag: effect::memory::RunFrames,
    host_stop: Cancellation,
    task: Option<tokio::task::JoinHandle<()>>,
}

impl AsgiRustHost {
    /// Start Lifespan (if enabled) and `PreparedServer::with_host` asynchronously on `rt`.
    /// Wakes `mojo_wake_fn(mojo_wake_ctx)` as soon as the TCP listener is bound or startup fails.
    ///
    /// # Errors
    /// Returns `AsgiStatus` synchronously for invalid bind address, invalid capacities,
    /// or insufficient consumer `AsgiRustSegmentBudget`.
    #[allow(clippy::too_many_lines, clippy::too_many_arguments)]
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
        let floor = compute_rust_demand(&rt.config, &capacities).map_err(AsgiStatus::from_memory)?;
        validate_rust_segment_budget(&rt.budget, &floor).map_err(AsgiStatus::from_memory)?;

        let storage = HostExecutionStorage::prepare(&rt.memory, &capacities)
            .map_err(AsgiStatus::from_memory)?;
        let frames_diag = storage.frames.try_clone().map_err(AsgiStatus::from_memory)?;

        let bound_addr_slot = Arc::new(OnceLock::new());
        let ws_max = usize::try_from(capacities.max_ws_connections).unwrap_or(0);
        let ws_counter = Arc::new(WsConnectionCounter::new(ws_max));

        let shared = Arc::new(SharedHostState::new(MojoWaker::new(
            mojo_wake_ctx,
            mojo_wake_fn,
        )));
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
        // Keep root_cancel distinct from `host_stop` so graceful `request_shutdown` drains
        // connections via `host.stop()` + `host.drained().await` without prematurely interrupting
        // active scopes mid-drain.
        let root_cancel = Cancellation::try_new().map_err(AsgiStatus::from_memory)?;
        let placeholder_req = Request::from_native(
            http::Request::new(Body::empty()),
            root_cancel,
        )
        .map_err(AsgiStatus::from_memory)?;

        let root_env = Arc::new(AsgiBridgeEnv {
            runtime: Arc::new(rt.runtime.try_clone().map_err(AsgiStatus::from_memory)?),
            providers: Arc::clone(&rt.providers),
            request: placeholder_req,
            memory: Arc::clone(&rt.memory),
        });

        let shared_task = Arc::clone(&shared);
        let task_stop = host_stop.try_clone().map_err(AsgiStatus::from_memory)?;
        let drain_timeout = Duration::from_millis(u64::from(capacities.drain_timeout_ms.max(100)));
        let enable_lifespan = capacities.enable_lifespan != 0;

        // Reserve an `owned_run` frame in `REGION_BRIDGE` to prove bridge partition accounting.
        let bridge_frame_layout =
            std::alloc::Layout::from_size_align(256, 64).map_err(|_| AsgiStatus::Invalid)?;
        let bridge_marker = rt
            .memory
            .frames(REGION_BRIDGE, 1, bridge_frame_layout)
            .and_then(|pool| pool.reserve::<u64>())
            .map_err(AsgiStatus::from_memory)?;

        let runtime_handle = rt.runtime.try_clone().map_err(AsgiStatus::from_memory)?;
        let task = rt.runtime.spawn(async move {
            let _bridge_marker = bridge_marker;

            // 1. ASGI 3.0 Lifespan startup BEFORE binding the TCP listener.
            let mut lifespan_handle: Option<LifespanHandle> = None;

            if enable_lifespan {
                let wake_bridge = Arc::new(WakeBridge::new());
                let (ls_inv, startup_rx, shutdown_rx) =
                    LifespanInvocation::new(Arc::clone(&wake_bridge));
                let invocation = Arc::new(AsgiInvocation::new_lifespan(ls_inv));
                let Ok(ls_cancel) = Cancellation::try_new() else {
                    shared_task.set_failed(AsgiStatus::MemoryBudget);
                    return;
                };
                let ls_driver_cancel = match ls_cancel.try_clone() {
                    Ok(c) => c,
                    Err(e) => {
                        shared_task.set_failed(AsgiStatus::from_memory(e));
                        return;
                    }
                };
                let ls_future = MojoEffectFuture::new(
                    app,
                    ASGI_SCOPE_LIFESPAN,
                    Arc::clone(&invocation),
                    wake_bridge,
                    ls_driver_cancel,
                );
                let ls_task = runtime_handle.spawn(ls_future);
                match startup_rx.await {
                    Ok(LifespanStartupResult::Complete) => {
                        lifespan_handle = Some((invocation, shutdown_rx, ls_task, ls_cancel));
                    }
                    Ok(LifespanStartupResult::Unsupported) => {
                        let _ = ls_task.await;
                    }
                    Ok(LifespanStartupResult::Failed(_)) | Err(_) => {
                        let _ = ls_cancel.request();
                        let _ = tokio::time::timeout(drain_timeout, ls_task).await;
                        shared_task.set_failed(AsgiStatus::Defect);
                        return;
                    }
                }
            }

            // 2. Run untouched `PreparedServer::with_host` using caller's regional storage.
            let shared_use = Arc::clone(&shared_task);
            let stop_use = match task_stop.try_clone() {
                Ok(c) => c,
                Err(e) => {
                    shared_task.set_failed(AsgiStatus::from_memory(e));
                    return;
                }
            };
            let bound_slot_use = Arc::clone(&bound_addr_slot);

            let host_effect = match effect_server::server! {
                with_host;
                source: prepared,
                storage: &storage.construction,
                execution: &storage.execution,
                body: move |host: ServerHost| {
                    let shared_inner = Arc::clone(&shared_use);
                    let stop_inner = stop_use.try_clone();
                    let bound_slot_inner = Arc::clone(&bound_slot_use);
                    native_once(move |_env: Arc<AsgiBridgeEnv>, _ctx| async move {
                        let _ = bound_slot_inner.set(host.address);
                        shared_inner.set_ready(host.address);

                        // Park at 0% idle CPU until Mojo calls `asgi_host_request_shutdown`
                        // or OS SIGINT/SIGTERM triggers `rt.host_cancellation`.
                        if let Ok(stop_tok) = stop_inner {
                            tokio::select! {
                                () = shared_inner.shutdown_notify.notified() => {}
                                () = stop_tok.cancelled() => {}
                            }
                        } else {
                            shared_inner.shutdown_notify.notified().await;
                        }
                        host.stop();
                        host.drained().await;
                        Exit::Success(())
                    })
                },
            } {
                Ok(eff) => eff,
                Err(err) => {
                    shared_task.record_error(format!("PreparedServer::with_host failed: {err:?}"));
                    if let Some((inv, shutdown_rx, ls_task, ls_cancel)) = lifespan_handle {
                        if let crate::http_bridge::InvocationBody::Lifespan(ls) = &inv.body {
                            ls.trigger_shutdown();
                        }
                        let _ = tokio::time::timeout(drain_timeout, shutdown_rx).await;
                        let _ = ls_cancel.request();
                        let _ = tokio::time::timeout(drain_timeout, ls_task).await;
                    }
                    shared_task.set_failed(AsgiStatus::from_memory(err));
                    return;
                }
            };

            let run_frames = match storage.frames.try_clone() {
                Ok(f) => f,
                Err(e) => {
                    shared_task.set_failed(AsgiStatus::from_memory(e));
                    return;
                }
            };
            let exit = host_effect.run_with_frames(root_env, run_frames).await;
            let host_status = match exit {
                Exit::Success(result) => match &*result {
                    Exit::Success(()) | Exit::Interrupted => AsgiStatus::Ok,
                    Exit::Fail(err) => {
                        shared_task.record_error(format!(
                            "host run failed: {err:?}; {}",
                            storage.diag_summary()
                        ));
                        match err {
                            crate::extension_hooks::AsgiBridgeError::Server(
                                effect_server::ServerError::Memory(mem),
                            ) => AsgiStatus::from_memory(*mem),
                            crate::extension_hooks::AsgiBridgeError::Server(
                                effect_server::ServerError::Io(_),
                            ) => AsgiStatus::Invalid,
                            crate::extension_hooks::AsgiBridgeError::Server(_)
                            | crate::extension_hooks::AsgiBridgeError::Configuration(_)
                            | crate::extension_hooks::AsgiBridgeError::Bridge(_) => {
                                AsgiStatus::Config
                            }
                        }
                    }
                    Exit::Die(d) => {
                        shared_task.record_error(format!(
                            "host run defect: {d:?}; {}",
                            storage.diag_summary()
                        ));
                        AsgiStatus::Defect
                    }
                    Exit::FinalizationFailed(f) => {
                        match &f.primary {
                            effect::PrimaryOutcome::Succeeded
                            | effect::PrimaryOutcome::WasInterrupted => AsgiStatus::Ok,
                            effect::PrimaryOutcome::Failed(err) => {
                                shared_task.record_error(format!(
                                    "host primary failed with finalization: {err:?}; {}",
                                    storage.diag_summary()
                                ));
                                AsgiStatus::Config
                            }
                            effect::PrimaryOutcome::Defected(d) => {
                                shared_task.record_error(format!(
                                    "host primary defected with finalization: {d:?}; {}",
                                    storage.diag_summary()
                                ));
                                AsgiStatus::Defect
                            }
                        }
                    }
                },
                Exit::Interrupted => AsgiStatus::Ok,
                Exit::Die(d) => {
                    shared_task.record_error(format!("outer host defect: {d:?}"));
                    AsgiStatus::Defect
                }
                Exit::FinalizationFailed(f) => {
                    shared_task.record_error(format!("outer host finalization: {f:?}"));
                    AsgiStatus::Defect
                }
            };

            // 3. ASGI 3.0 Lifespan shutdown STRICTLY AFTER `ServerHost::drained()`.
            let mut final_status = host_status;
            if let Some((inv, shutdown_rx, ls_task, ls_cancel)) = lifespan_handle {
                if let crate::http_bridge::InvocationBody::Lifespan(ls) = &inv.body {
                    ls.trigger_shutdown();
                }
                match tokio::time::timeout(drain_timeout, shutdown_rx).await {
                    Ok(Ok(crate::lifespan_bridge::LifespanShutdownResult::Complete)) => {}
                    Ok(Ok(crate::lifespan_bridge::LifespanShutdownResult::Failed(_)) | Err(_))
                    | Err(_) => {
                        if final_status == AsgiStatus::Ok {
                            final_status = AsgiStatus::Defect;
                        }
                    }
                }
                let _ = ls_cancel.request();
                let _ = tokio::time::timeout(drain_timeout, ls_task).await;
            }

            shared_task.set_shutdown_done(final_status);
        });

        Ok(Self {
            shared,
            diag_sink,
            frames_diag,
            host_stop,
            task: Some(task),
        })
    }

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

    pub fn request_shutdown(&self) {
        self.shared.shutdown_notify.notify_waiters();
    }

    pub fn poll_shutdown(&self, mojo_wake_ctx: *mut c_void, mojo_wake_fn: AsgiWakeFn) -> AsgiStatus {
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

    pub fn destroy(&mut self) {
        self.shared.ready_wake.clear();
        self.shared.shutdown_wake.clear();
        self.request_shutdown();
        let _ = self.host_stop.request();
        if let Some(handle) = self.task.take() {
            handle.abort();
        }
    }
}

impl Drop for AsgiRustHost {
    fn drop(&mut self) {
        self.destroy();
    }
}

#[must_use]
fn encode_bound_addr(addr: SocketAddr) -> AsgiBoundAddr {
    let mut out = AsgiBoundAddr::default();
    let ip_str = addr.ip().to_string();
    let bytes = ip_str.as_bytes();
    let len = bytes.len().min(out.ip_bytes.len());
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
    mojo_driver: *mut c_void,
    poll_fn: AsgiDriverPollFn,
    cancel_fn: AsgiDriverCancelFn,
    destroy_fn: AsgiDriverDestroyFn,
    install_waker_fn: AsgiDriverInstallWakerFn,
    wake_bridge: Arc<WakeBridge>,
    host_cancel: Cancellation,
    cancel_wait: Option<Pin<Box<dyn Future<Output = ()> + Send>>>,
    waker_installed: bool,
    cancel_forwarded: bool,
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
                (this.install_waker_fn)(
                    this.mojo_driver,
                    wake_ptr,
                    WakeBridge::notify_from_mojo,
                );
            }
        }

        for _ in 0..64 {
            if !this.cancel_forwarded {
                let mut fired = this.host_cancel.is_requested();
                if !fired
                    && let Some(wait) = this.cancel_wait.as_mut()
                    && wait.as_mut().poll(cx).is_ready()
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

            this.wake_bridge.arm_before_poll();
            // SAFETY: `mojo_driver` is live and exclusively polled here.
            let code = unsafe { (this.poll_fn)(this.mojo_driver) };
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
    let wake_bridge = Arc::new(WakeBridge::new());
    let Ok(host_cancel) = rt.host_cancellation.try_clone() else {
        return AsgiStatus::MemoryClosed;
    };
    let cancel_wait: Option<Pin<Box<dyn Future<Output = ()> + Send>>> = host_cancel
        .try_clone()
        .ok()
        .map(|wait_cancel| Box::pin(async move { wait_cancel.cancelled().await }) as _);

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
    rt.runtime.block_on(fut)
}
