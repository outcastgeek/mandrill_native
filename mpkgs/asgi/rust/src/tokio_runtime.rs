//! Caller-owned regional `effect_tokio` runtime, providers, OS signal cancellation,
//! and optional timer / blocking bridges backed by the consumer's `host.tokio` partition.

use crate::abi::{
    AsgiAllocatorVTable, AsgiBlockingJobFn, AsgiRustSegmentBudget, AsgiStatus, AsgiTokioConfig,
    AsgiWakeFn,
};
use crate::demand::{map_config_or_memory, validate_tokio_config};
use crate::memory_bridge::{REGION_HOST_META, REGION_TOKIO, prepare_rust_segment};
use crate::wake_bridge::{MojoWakeSlot, MojoWaker};
use core::future::Future;
use effect::memory::{
    Bytes as MemBytes, FramePool, MemoryError, PreparedMemory, RegionAllocator, RegionalOwner,
};
use effect::{
    AdmissionCapacity, AdmissionError, Cancellation, Clock, Defect, DiagnosticCapacity,
    DiagnosticOverflow, Diagnostics, PreparedCancellationPool, PreparedDiagnosticCapacity,
    PreparedDiagnostics, ProviderAdmission,
};
use effect_tokio::{RuntimeOwner, TokioProviders};
use mojo_effect_bridge::allocator::{VTableDropGuard, regional_into_raw, regional_owner_in};
use mojo_effect_bridge::tokio_runtime::{
    SharedTokioHandle, spawn_os_signal_canceller, timer_frame_layout,
};
use std::alloc::Layout;
use std::ffi::c_void;
use std::num::NonZeroUsize;
use std::sync::atomic::{AtomicBool, AtomicI32, Ordering};
use std::time::Duration;

/// Prepared cancellation listeners reserved per timer slot (`crates/effect_tokio/src/lib.rs`
/// reserves exactly 1 prepared wait per `TokioClock::sleep`).
pub(crate) const TIMER_CANCEL_LISTENERS: usize = 1;

/// Exact prepared cancellation listeners required on `AsgiRustRuntime::host_cancellation`
/// (shared via `SharedTokioHandle::cancellation`): 1 for the outer blocking runner + 1 per
/// prepared timer (`SharedTokioHandle::sleep`) + 1 per concurrently admitted task/host.
///
/// # Errors
/// Returns `MemoryError::ArithmeticOverflow` if the combined count overflows `usize`.
pub(crate) fn host_cancel_listeners(config: &AsgiTokioConfig) -> Result<usize, MemoryError> {
    let timers =
        usize::try_from(config.prepared_timers).map_err(|_| MemoryError::ArithmeticOverflow)?;
    let tasks = usize::try_from(config.task_admission_limit)
        .map_err(|_| MemoryError::ArithmeticOverflow)?;
    timers
        .checked_add(tasks)
        .and_then(|v| v.checked_add(1))
        .ok_or(MemoryError::ArithmeticOverflow)
}

/// Map `effect::AdmissionError` into the C-ABI `AsgiStatus` surface.
#[must_use]
pub const fn map_admission_err(err: AdmissionError) -> AsgiStatus {
    match err {
        AdmissionError::Full => AsgiStatus::MemoryBusy,
        AdmissionError::Closed => AsgiStatus::MemoryClosed,
        AdmissionError::Overflow => AsgiStatus::MemoryNoSlot,
    }
}

/// Exact optional `PreparedDiagnosticCapacity` derived strictly from consumer-supplied
/// `AsgiTokioConfig` diagnostic fields (shared with `demand.rs`; zero library defaults).
///
/// Returns `Ok(None)` when all three diagnostic ring counts (`diag_entries`, `diag_messages`,
/// `diag_snapshots`) are zero, disabling `PreparedDiagnostics` (0 bytes in `REGION_TOKIO`) while
/// allowing `diag_bytes_per_message` to be `0` (`PanicMessageOverflow::Summary`) or positive
/// (`PanicMessageOverflow::Utf8Prefix`).
///
/// # Errors
/// Returns `MemoryError::InvalidLayout` on partial-zero diagnostic configurations (any ring count
/// non-zero while any of the four `diag_*` fields is zero), or `MemoryError::ArithmeticOverflow`
/// if any field cannot be represented as `usize`.
pub fn runtime_diagnostic_capacity(
    config: &AsgiTokioConfig,
) -> Result<Option<PreparedDiagnosticCapacity>, MemoryError> {
    if config.diag_entries == 0 && config.diag_messages == 0 && config.diag_snapshots == 0 {
        let _ = usize::try_from(config.diag_bytes_per_message)
            .map_err(|_| MemoryError::ArithmeticOverflow)?;
        return Ok(None);
    }
    let entries = usize::try_from(config.diag_entries)
        .map_err(|_| MemoryError::ArithmeticOverflow)
        .and_then(|v| NonZeroUsize::new(v).ok_or(MemoryError::InvalidLayout))?;
    let messages = usize::try_from(config.diag_messages)
        .map_err(|_| MemoryError::ArithmeticOverflow)
        .and_then(|v| NonZeroUsize::new(v).ok_or(MemoryError::InvalidLayout))?;
    let bytes_per_message = usize::try_from(config.diag_bytes_per_message)
        .map_err(|_| MemoryError::ArithmeticOverflow)
        .and_then(|v| NonZeroUsize::new(v).ok_or(MemoryError::InvalidLayout))?;
    let snapshots = usize::try_from(config.diag_snapshots)
        .map_err(|_| MemoryError::ArithmeticOverflow)
        .and_then(|v| NonZeroUsize::new(v).ok_or(MemoryError::InvalidLayout))?;
    Ok(Some(PreparedDiagnosticCapacity {
        entries,
        messages,
        bytes_per_message: MemBytes::new(bytes_per_message.get()),
        snapshots,
    }))
}

/// Reset pre-existing native `SIGINT` / `SIGTERM` handlers to `SIG_DFL` before installing
/// Tokio's Unix signal listeners so LLVM/Mojo signal hooks do not chain into process termination.
#[cfg(unix)]
fn reset_unix_signals_to_default() {
    use core::ffi::c_int;
    use tokio::signal::unix::SignalKind;

    unsafe extern "C" {
        /// POSIX `signal(2)` disposition installer.
        fn signal(sig: c_int, handler: *const c_void) -> *const c_void;
    }
    const SIG_DFL: *const c_void = core::ptr::null();
    let sigint = SignalKind::interrupt().as_raw_value();
    let sigterm = SignalKind::terminate().as_raw_value();
    // SAFETY: Setting standard POSIX signal disposition to `SIG_DFL` before
    // installing Tokio's signal-hook handlers via `spawn_os_signal_canceller`.
    unsafe {
        let _ = signal(sigint, SIG_DFL);
        let _ = signal(sigterm, SIG_DFL);
    }
}

/// Bundled regional providers, admission gates, and diagnostics prepared inside `REGION_TOKIO`.
struct PreparedRuntimeProviders {
    /// Regional owner of `effect_tokio::TokioProviders`.
    providers: RegionalOwner<TokioProviders, RegionAllocator<'static>>,
    /// Cloned task admission gate for ASGI timers and bridges.
    task_admission: ProviderAdmission,
    /// Cloned blocking admission gate for ASGI blocking jobs.
    blocking_admission: ProviderAdmission,
    /// Optional prepared diagnostic ring buffer backed by `REGION_TOKIO`.
    diagnostics: Option<PreparedDiagnostics>,
}

/// Prepare bounded task/blocking `ProviderAdmission` gates, optional `PreparedDiagnostics`, and
/// `RegionalOwner<TokioProviders>` strictly inside `REGION_TOKIO`.
fn prepare_runtime_providers(
    memory: &PreparedMemory<'static>,
    runtime: &RuntimeOwner,
    config: &AsgiTokioConfig,
) -> Result<PreparedRuntimeProviders, AsgiStatus> {
    let task_cap = AdmissionCapacity::Bounded(
        NonZeroUsize::new(
            usize::try_from(config.task_admission_limit).map_err(|_| AsgiStatus::Config)?,
        )
        .ok_or(AsgiStatus::Config)?,
    );
    let blocking_cap = AdmissionCapacity::Bounded(
        NonZeroUsize::new(
            usize::try_from(config.blocking_admission_limit).map_err(|_| AsgiStatus::Config)?,
        )
        .ok_or(AsgiStatus::Config)?,
    );
    let task_adm = ProviderAdmission::reserve(memory, REGION_TOKIO, 1)
        .map_err(AsgiStatus::from_memory)?
        .initialize(task_cap);
    let blocking_adm = ProviderAdmission::reserve(memory, REGION_TOKIO, 1)
        .map_err(AsgiStatus::from_memory)?
        .initialize(blocking_cap);
    let task_admission = task_adm.try_clone().map_err(AsgiStatus::from_memory)?;
    let blocking_admission = blocking_adm.try_clone().map_err(AsgiStatus::from_memory)?;

    let (prepared_diagnostics, diag_entries) =
        match runtime_diagnostic_capacity(config).map_err(map_config_or_memory)? {
            Some(diag_cap) => {
                let prepared = PreparedDiagnostics::prepare(
                    memory,
                    REGION_TOKIO,
                    diag_cap,
                    DiagnosticOverflow::DiscardOldest,
                )
                .map_err(AsgiStatus::from_memory)?;
                (Some(prepared), diag_cap.entries)
            }
            None => (None, NonZeroUsize::MIN),
        };
    // `TokioProviders::with_admissions` in `crates/effect_tokio` requires `Diagnostics`.
    let diagnostics = Diagnostics::new(
        DiagnosticCapacity::Bounded(diag_entries),
        DiagnosticOverflow::DiscardOldest,
    );
    let providers_raw = TokioProviders::with_admissions(
        runtime.try_clone().map_err(AsgiStatus::from_memory)?,
        task_adm,
        blocking_adm,
        diagnostics,
    )
    .map_err(|_: Defect| AsgiStatus::Defect)?;
    let providers = regional_owner_in(
        providers_raw,
        memory
            .allocator(REGION_TOKIO)
            .map_err(AsgiStatus::from_memory)?,
    )
    .map_err(AsgiStatus::from_memory)?;

    Ok(PreparedRuntimeProviders {
        providers,
        task_admission,
        blocking_admission,
        diagnostics: prepared_diagnostics,
    })
}

/// Prepare optional regional timer frames and timer cancellation slots inside `REGION_TOKIO`.
fn prepare_timer_pools(
    memory: &PreparedMemory<'static>,
    config: &AsgiTokioConfig,
) -> Result<(Option<FramePool<'static>>, Option<PreparedCancellationPool>), AsgiStatus> {
    let timer_count = usize::try_from(config.prepared_timers).map_err(|_| AsgiStatus::Config)?;
    if timer_count == 0 {
        return Ok((None, None));
    }
    let layout = timer_frame_layout().map_err(AsgiStatus::from_memory)?;
    let frames = memory
        .frames(REGION_TOKIO, timer_count, layout)
        .map_err(AsgiStatus::from_memory)?;
    let cancels = PreparedCancellationPool::prepare(
        memory,
        REGION_TOKIO,
        timer_count,
        TIMER_CANCEL_LISTENERS,
    )
    .map_err(AsgiStatus::from_memory)?;
    Ok((Some(frames), Some(cancels)))
}

/// Caller-owned regional Tokio runtime and Effect providers inside consumer's Rust segment.
///
/// NOTE on `PreparedMemory<'static>` lifecycle: `AsgiRustRuntime::create` intentionally retains
/// `PreparedMemory<'static>` unsealed inside a `RegionalOwner` (in `REGION_HOST_META`) because
/// `asgi_host_start(rt, ...)` runs in a subsequent phase and must invoke
/// `PreparedServer::prepare`, `PreparedRequestStoragePool::prepare`, `PreparedScopePool::prepare`,
/// `PreparedSemaphore::prepare`, etc., all of which require `&PreparedMemory<'static>` before seal.
pub struct AsgiRustRuntime {
    /// Optional OS `SIGINT`/`SIGTERM` watcher task cancelling `host_cancellation`.
    signal_task: Option<tokio::task::JoinHandle<()>>,
    /// Shared handle reused by sibling Rust Effect bridges without duplicating runtimes.
    shared: SharedTokioHandle,
    /// Regional owner of `effect_tokio::TokioProviders`.
    pub providers: RegionalOwner<TokioProviders, RegionAllocator<'static>>,
    /// Bounded task admission authority backed by `REGION_TOKIO`.
    pub task_admission: ProviderAdmission,
    /// Bounded blocking-pool admission authority backed by `REGION_TOKIO`.
    pub blocking_admission: ProviderAdmission,
    /// Optional regional timer frame pool for `TokioClock::sleep`.
    pub timer_frames: Option<FramePool<'static>>,
    /// Optional regional cancellation pool for active `AsgiRustTimer` handles.
    pub timer_cancellations: Option<PreparedCancellationPool>,
    /// Root host cancellation token funded inside `REGION_TOKIO`.
    pub host_cancellation: Cancellation,
    /// Optional regional prepared diagnostics ring buffer funded inside `REGION_TOKIO`.
    pub diagnostics: Option<PreparedDiagnostics>,
    /// Regional Tokio runtime owner backed by `REGION_TOKIO`.
    pub runtime: RuntimeOwner,
    /// Consumer-assigned disjoint segment budget validated at startup.
    pub budget: AsgiRustSegmentBudget,
    /// Consumer-supplied Tokio runtime and diagnostics configuration.
    pub config: AsgiTokioConfig,
    /// Dropped last so all regional handles release before the root Mojo segment drops.
    pub memory: RegionalOwner<PreparedMemory<'static>, RegionAllocator<'static>>,
}

impl AsgiRustRuntime {
    /// Prepare `MemoryPlan` in the consumer's dedicated Rust segment and place `AsgiRustRuntime`
    /// directly inside `REGION_TOKIO` via `regional_into_raw` (zero global-heap `Box::new`).
    ///
    /// # Errors
    /// Returns a typed `AsgiStatus` on invalid config, segment refusal, or runtime startup failure.
    pub fn create_raw(
        vtable: AsgiAllocatorVTable,
        budget: AsgiRustSegmentBudget,
        config: AsgiTokioConfig,
    ) -> Result<*mut Self, AsgiStatus> {
        let rt = Self::create(vtable, budget, config)?;
        let handle_alloc = rt
            .memory
            .allocator(REGION_TOKIO)
            .map_err(AsgiStatus::from_memory)?;
        let raw =
            regional_into_raw(rt, handle_alloc, REGION_TOKIO).map_err(AsgiStatus::from_memory)?;
        Ok(raw.cast::<Self>())
    }

    /// Prepare `MemoryPlan` in the consumer's dedicated Rust segment and construct
    /// `effect_tokio::RuntimeOwner::Regional` + `TokioProviders::with_admissions` inside `host.tokio`.
    ///
    /// # Errors
    /// Returns a typed `AsgiStatus` on invalid config, segment refusal, or runtime startup failure.
    pub fn create(
        vtable: AsgiAllocatorVTable,
        budget: AsgiRustSegmentBudget,
        config: AsgiTokioConfig,
    ) -> Result<Self, AsgiStatus> {
        let guard = VTableDropGuard::new(vtable);
        validate_tokio_config(&config).map_err(map_config_or_memory)?;

        let memory =
            prepare_rust_segment(guard.disarm(), &budget).map_err(AsgiStatus::from_memory)?;
        let rt_frame = memory
            .frames(REGION_TOKIO, 1, Layout::new::<tokio::runtime::Runtime>())
            .and_then(|pool| pool.reserve())
            .map_err(AsgiStatus::from_memory)?;

        let workers = usize::try_from(config.worker_threads).map_err(|_| AsgiStatus::Config)?;
        let max_blocking =
            usize::try_from(config.max_blocking_threads).map_err(|_| AsgiStatus::Config)?;
        let raw_rt = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(workers)
            .max_blocking_threads(max_blocking)
            .enable_all()
            .build()
            .map_err(|_| AsgiStatus::Defect)?;
        let runtime = RuntimeOwner::Regional(rt_frame.initialize_shared(raw_rt));

        let PreparedRuntimeProviders {
            providers,
            task_admission,
            blocking_admission,
            diagnostics: prepared_diagnostics,
        } = prepare_runtime_providers(&memory, &runtime, &config)?;
        let (timer_frames, timer_cancellations) = prepare_timer_pools(&memory, &config)?;

        let host_listeners = host_cancel_listeners(&config).map_err(AsgiStatus::from_memory)?;
        let host_cancel_pool =
            PreparedCancellationPool::prepare(&memory, REGION_TOKIO, 1, host_listeners)
                .map_err(AsgiStatus::from_memory)?;
        let host_cancellation = host_cancel_pool
            .reserve()
            .map_err(AsgiStatus::from_memory)?;

        let signal_task = if config.install_os_signal_cancel != 0 {
            #[cfg(unix)]
            reset_unix_signals_to_default();
            let cancel_sig = host_cancellation
                .try_clone()
                .map_err(AsgiStatus::from_memory)?;
            Some(spawn_os_signal_canceller(&runtime, cancel_sig))
        } else {
            None
        };

        let shared_timer_frames = match &timer_frames {
            Some(pool) => Some(pool.try_clone().map_err(AsgiStatus::from_memory)?),
            None => None,
        };
        let shared = SharedTokioHandle {
            runtime: runtime.try_clone().map_err(AsgiStatus::from_memory)?,
            providers: providers.try_clone().map_err(AsgiStatus::from_memory)?,
            cancellation: host_cancellation
                .try_clone()
                .map_err(AsgiStatus::from_memory)?,
            diagnostics: prepared_diagnostics
                .as_ref()
                .map(PreparedDiagnostics::try_clone)
                .transpose()
                .map_err(AsgiStatus::from_memory)?,
            timer_frames: shared_timer_frames,
            blocking_admission_limit: config.blocking_admission_limit,
            task_admission_limit: config.task_admission_limit,
        };

        let mem_alloc = memory
            .allocator(REGION_HOST_META)
            .map_err(AsgiStatus::from_memory)?;
        let regional_memory =
            regional_owner_in(memory, mem_alloc).map_err(AsgiStatus::from_memory)?;

        Ok(Self {
            signal_task,
            shared,
            providers,
            task_admission,
            blocking_admission,
            timer_frames,
            timer_cancellations,
            host_cancellation,
            diagnostics: prepared_diagnostics,
            runtime,
            budget,
            config,
            memory: regional_memory,
        })
    }

    /// Trigger cooperative cancellation across the host runtime and shared handles.
    pub fn request_cancel(&self) {
        let _ = self.host_cancellation.request();
    }

    /// Report whether cooperative cancellation has been requested on this runtime.
    #[must_use]
    pub fn is_cancelled(&self) -> bool {
        self.host_cancellation.is_requested()
    }

    /// Drive `fut` to completion safely whether already on a Tokio worker (`block_in_place`)
    /// or on an external thread (`runtime.block_on`), delegating to `SharedTokioHandle::block_on_safe`.
    pub fn block_on_safe<F: Future>(&self, fut: F) -> F::Output {
        self.shared.block_on_safe(fut)
    }

    /// Borrow a cloneable `SharedTokioHandle` for sibling Rust Effect bridges (`effect_sql`,
    /// `effect_otel`, `effect_server_identity`, `effect_server_web`) so every package shares
    /// ONE consumer-owned regional Tokio runtime without spawning extra thread pools.
    ///
    /// # Errors
    /// Propagates `AsgiStatus` if regional owner limits are exceeded.
    pub fn shared_tokio_handle(&self) -> Result<SharedTokioHandle, AsgiStatus> {
        self.shared.try_clone()
    }

    /// Stop `TokioTasks` and `TokioBlocking` admission and await settlement using the regional
    /// `ProviderDrain` notification slots prepared in `REGION_TOKIO` (zero global-heap `Effect` /
    /// `Arc` allocations).
    pub fn drain_providers(&mut self) {
        if let Some(task) = self.signal_task.take() {
            task.abort();
        }
        let task_drain = self.providers.tasks.stop().ok();
        let blocking_drain = self.providers.blocking.stop().ok();
        self.shared.block_on_safe(async {
            if let Some(drain) = task_drain {
                let _ = drain.wait().await;
            }
            if let Some(drain) = blocking_drain {
                let _ = drain.wait().await;
            }
        });
    }
}

impl Drop for AsgiRustRuntime {
    fn drop(&mut self) {
        self.drain_providers();
    }
}

/// Synchronized state shared between an `AsgiRustTimer` handle and its Tokio sleep task.
struct TimerState {
    /// Set to `true` when the timer elapses normally.
    done: AtomicBool,
    /// Set to `true` when the timer is cancelled before elapsing.
    cancelled: AtomicBool,
    /// Cross-runtime Mojo waker notified upon completion.
    wake: MojoWakeSlot,
}

/// Exact regional owner layout for one `AsgiRustTimer`'s shared state (used by `demand.rs`).
#[must_use]
pub const fn timer_state_layout() -> Layout {
    RegionalOwner::<TimerState, RegionAllocator<'static>>::layout()
}

/// Non-blocking timer bridge backed by `effect_tokio::TokioClock::sleep` (regional timer frames)
/// and `TokioTasks` `ProviderAdmission`, waking Mojo via `ReturnWaker`.
pub struct AsgiRustTimer {
    /// Regional owner of the synchronized completion state.
    state: RegionalOwner<TimerState, RegionAllocator<'static>>,
    /// Per-timer cancellation token backed by `timer_cancellations`.
    cancel: Cancellation,
    /// Join handle for the spawned sleep task.
    handle: Option<tokio::task::JoinHandle<()>>,
}

impl AsgiRustTimer {
    /// Reserve a regional timer frame + cancellation token + `TokioTasks` admission permit
    /// and start a cancellable `TokioClock::sleep` without unframed heap `Effect` wrappers.
    ///
    /// # Errors
    /// Returns `AsgiStatus` if `prepared_timers == 0`, timer frames/cancellations are exhausted,
    /// `task_admission_limit` is saturated/closed, or `REGION_TOKIO` lacks space.
    pub fn start(
        rt: &AsgiRustRuntime,
        duration_ms: u64,
        mojo_wake_ctx: *mut c_void,
        mojo_wake_fn: AsgiWakeFn,
    ) -> Result<Self, AsgiStatus> {
        let cancel_pool = rt.timer_cancellations.as_ref().ok_or(AsgiStatus::Invalid)?;
        let cancel = cancel_pool.reserve().map_err(AsgiStatus::from_memory)?;
        let sleep_cancel = cancel.try_clone().map_err(AsgiStatus::from_memory)?;
        let sleep_fut = rt
            .providers
            .clock
            .sleep(
                Duration::from_millis(duration_ms),
                sleep_cancel,
                rt.timer_frames.as_ref(),
            )
            .map_err(AsgiStatus::from_memory)?;
        let permit = rt.task_admission.admit().map_err(map_admission_err)?;

        let alloc = rt
            .memory
            .allocator(REGION_TOKIO)
            .map_err(AsgiStatus::from_memory)?;
        let state = regional_owner_in(
            TimerState {
                done: AtomicBool::new(false),
                cancelled: AtomicBool::new(false),
                wake: MojoWakeSlot::new(),
            },
            alloc,
        )
        .map_err(AsgiStatus::from_memory)?;
        state.wake.set(MojoWaker::new(mojo_wake_ctx, mojo_wake_fn));
        let task_state = state.try_clone().map_err(AsgiStatus::from_memory)?;

        let handle = rt.runtime.spawn(async move {
            let _permit = permit;
            if sleep_fut.await.is_ok() {
                task_state.done.store(true, Ordering::Release);
                task_state.wake.notify();
            } else {
                task_state.cancelled.store(true, Ordering::Release);
                task_state.wake.clear();
            }
        });
        Ok(Self {
            state,
            cancel,
            handle: Some(handle),
        })
    }

    /// Observe whether this timer is still pending, elapsed (`Ok`), or `Cancelled`.
    #[must_use]
    pub fn poll_status(&self) -> AsgiStatus {
        if self.state.cancelled.load(Ordering::Acquire) {
            return AsgiStatus::Cancelled;
        }
        if self.state.done.load(Ordering::Acquire) {
            AsgiStatus::Ok
        } else {
            AsgiStatus::Pending
        }
    }

    /// Cooperatively cancel `TokioClock::sleep` via its prepared `OwnedCancellationWait` so
    /// its regional timer frame and `TokioTasks` `AdmissionPermit` retire cleanly.
    pub fn cancel(&mut self) {
        self.state.cancelled.store(true, Ordering::Release);
        self.state.wake.clear();
        let _ = self.cancel.request();
        drop(self.handle.take());
    }
}

impl Drop for AsgiRustTimer {
    fn drop(&mut self) {
        self.cancel();
    }
}

/// Synchronized state shared between an `AsgiRustBlocking` handle and its blocking worker.
struct BlockingState {
    /// Set to `true` once `job_fn` returns and `result` is published.
    done: AtomicBool,
    /// Status code returned by `job_fn`.
    result: AtomicI32,
    /// Cross-runtime Mojo waker notified upon completion.
    wake: MojoWakeSlot,
}

/// Exact regional owner layout for one `AsgiRustBlocking`'s shared state (used by `demand.rs`).
#[must_use]
pub const fn blocking_state_layout() -> Layout {
    RegionalOwner::<BlockingState, RegionAllocator<'static>>::layout()
}

/// Non-blocking blocking-pool job bridge backed by `effect_tokio`'s `TokioBlocking`
/// `ProviderAdmission` + blocking pool, with regional state in `REGION_TOKIO`.
pub struct AsgiRustBlocking {
    /// Regional owner of the synchronized job result state.
    state: RegionalOwner<BlockingState, RegionAllocator<'static>>,
    /// Join handle for the spawned blocking worker task.
    handle: Option<tokio::task::JoinHandle<()>>,
}

/// Sendable C-ABI blocking callback pair transferred once to a Tokio blocking worker.
#[derive(Clone, Copy)]
struct SendJob {
    /// Opaque consumer-owned job context pointer.
    ctx: *mut c_void,
    /// C callback executed on the blocking pool.
    job_fn: AsgiBlockingJobFn,
}

// SAFETY: Caller passes an owned job slot synchronized across threads.
unsafe impl Send for SendJob {}

impl SendJob {
    /// Invoke the consumer's C blocking callback once.
    fn run(self) -> i32 {
        // SAFETY: caller guarantees `ctx` is valid for `job_fn`.
        unsafe { (self.job_fn)(self.ctx) }
    }
}

impl AsgiRustBlocking {
    /// Admit a `TokioBlocking` `ProviderAdmission` permit and dispatch `job_fn(job_ctx)` onto
    /// the caller-owned runtime's blocking pool.
    ///
    /// # Errors
    /// Returns `AsgiStatus` if `blocking_admission_limit` is saturated/closed or `REGION_TOKIO`
    /// lacks space for the regional state handle.
    pub fn start(
        rt: &AsgiRustRuntime,
        job_ctx: *mut c_void,
        job_fn: AsgiBlockingJobFn,
        mojo_wake_ctx: *mut c_void,
        mojo_wake_fn: AsgiWakeFn,
    ) -> Result<Self, AsgiStatus> {
        let permit = rt.blocking_admission.admit().map_err(map_admission_err)?;
        let alloc = rt
            .memory
            .allocator(REGION_TOKIO)
            .map_err(AsgiStatus::from_memory)?;
        let state = regional_owner_in(
            BlockingState {
                done: AtomicBool::new(false),
                result: AtomicI32::new(0),
                wake: MojoWakeSlot::new(),
            },
            alloc,
        )
        .map_err(AsgiStatus::from_memory)?;
        state.wake.set(MojoWaker::new(mojo_wake_ctx, mojo_wake_fn));
        let task_state = state.try_clone().map_err(AsgiStatus::from_memory)?;
        let job = SendJob {
            ctx: job_ctx,
            job_fn,
        };
        let handle = rt.runtime.spawn_blocking(move || {
            let _permit = permit;
            let code = job.run();
            task_state.result.store(code, Ordering::Release);
            task_state.done.store(true, Ordering::Release);
            task_state.wake.notify();
        });
        Ok(Self {
            state,
            handle: Some(handle),
        })
    }

    /// Observe whether the blocking job has settled and return its integer result if ready.
    #[must_use]
    pub fn poll_result(&self) -> Option<i32> {
        if self.state.done.load(Ordering::Acquire) {
            Some(self.state.result.load(Ordering::Acquire))
        } else {
            None
        }
    }
}

impl Drop for AsgiRustBlocking {
    fn drop(&mut self) {
        self.state.wake.clear();
        // Blocking jobs cannot be forcibly killed safely; drop join handle cleanly.
        drop(self.handle.take());
    }
}

/// Convert `MemoryError` to `AsgiStatus` helper re-exported for sibling modules.
#[must_use]
pub const fn map_mem_err(err: MemoryError) -> AsgiStatus {
    AsgiStatus::from_memory(err)
}
