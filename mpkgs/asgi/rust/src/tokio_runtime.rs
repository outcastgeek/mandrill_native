//! Caller-owned regional `effect_tokio` runtime, providers, OS signal cancellation,
//! and optional timer / blocking bridges backed by the consumer's `host.tokio` partition.

use crate::abi::{
    AsgiAllocatorVTable, AsgiBlockingJobFn, AsgiRustSegmentBudget, AsgiStatus, AsgiTokioConfig,
    AsgiWakeFn,
};
use crate::memory_bridge::{REGION_TOKIO, prepare_rust_segment};
use crate::wake_bridge::{MojoWakeSlot, MojoWaker};
use effect::memory::{MemoryError, PreparedMemory};
use effect::{
    AdmissionCapacity, Cancellation, Defect, DiagnosticCapacity, DiagnosticOverflow, Diagnostics,
    ProviderAdmission,
};
use effect_tokio::{PreparedTokioClock, RuntimeOwner, TokioProviders};
use std::alloc::Layout;
use std::ffi::c_void;
use std::num::NonZeroUsize;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicI32, Ordering};
use std::time::Duration;

fn install_os_signal_listener(
    runtime: &RuntimeOwner,
    host_cancellation: &Cancellation,
) -> Result<tokio::sync::oneshot::Sender<()>, AsgiStatus> {
    let (stop_tx, stop_rx) = tokio::sync::oneshot::channel::<()>();
    let cancel = host_cancellation
        .try_clone()
        .map_err(AsgiStatus::from_memory)?;
    #[cfg(unix)]
    {
        // Reset any pre-existing native runtime handler (e.g. LLVM/Mojo signal hooks)
        // to `SIG_DFL` before registering Tokio's Unix signal listeners so
        // `signal-hook-registry` does not chain back into a process-terminating handler.
        unsafe extern "C" {
            fn signal(sig: i32, handler: usize) -> usize;
        }
        const SIGINT: i32 = 2;
        const SIGTERM: i32 = 15;
        const SIG_DFL: usize = 0;
        // SAFETY: Setting standard POSIX signal disposition to `SIG_DFL` before
        // installing Tokio's signal-hook handlers.
        unsafe {
            let _ = signal(SIGINT, SIG_DFL);
            let _ = signal(SIGTERM, SIG_DFL);
        }
        let (mut sigint, mut sigterm) = {
            let _enter = runtime.handle().enter();
            let s_int = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::interrupt())
                .map_err(|_| AsgiStatus::Defect)?;
            let s_term = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
                .map_err(|_| AsgiStatus::Defect)?;
            (s_int, s_term)
        };
        drop(runtime.spawn(async move {
            tokio::select! {
                _ = stop_rx => {}
                _ = sigint.recv() => {
                    let _ = cancel.request();
                }
                _ = sigterm.recv() => {
                    let _ = cancel.request();
                }
            }
        }));
    }
    #[cfg(not(unix))]
    {
        drop(runtime.spawn(async move {
            tokio::select! {
                _ = stop_rx => {}
                res = tokio::signal::ctrl_c() => {
                    if res.is_ok() {
                        let _ = cancel.request();
                    }
                }
            }
        }));
    }
    Ok(stop_tx)
}

/// Caller-owned regional Tokio runtime and Effect providers inside consumer's Rust segment.
pub struct AsgiRustRuntime {
    pub memory: Arc<PreparedMemory<'static>>,
    pub budget: AsgiRustSegmentBudget,
    pub config: AsgiTokioConfig,
    pub runtime: RuntimeOwner,
    pub providers: Arc<TokioProviders>,
    pub prepared_clock: Option<PreparedTokioClock>,
    pub host_cancellation: Cancellation,
    signal_stop: Option<tokio::sync::oneshot::Sender<()>>,
}

impl AsgiRustRuntime {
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
        if config.worker_threads < 2
            || config.task_admission_limit == 0
            || config.blocking_admission_limit == 0
        {
            return Err(AsgiStatus::Config);
        }

        let memory = prepare_rust_segment(vtable, &budget).map_err(AsgiStatus::from_memory)?;
        let rt_frame = memory
            .frames(REGION_TOKIO, 1, Layout::new::<tokio::runtime::Runtime>())
            .and_then(|pool| pool.reserve())
            .map_err(AsgiStatus::from_memory)?;

        let workers = usize::try_from(config.worker_threads).map_err(|_| AsgiStatus::Config)?;
        let max_blocking = usize::try_from(config.max_blocking_threads.max(1))
            .map_err(|_| AsgiStatus::Config)?;
        let raw_rt = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(workers)
            .max_blocking_threads(max_blocking)
            .enable_all()
            .build()
            .map_err(|_| AsgiStatus::Defect)?;

        let runtime = RuntimeOwner::Regional(rt_frame.initialize_shared(raw_rt));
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
        let task_adm = ProviderAdmission::reserve(&memory, REGION_TOKIO, 1)
            .map_err(AsgiStatus::from_memory)?
            .initialize(task_cap);
        let blocking_adm = ProviderAdmission::reserve(&memory, REGION_TOKIO, 1)
            .map_err(AsgiStatus::from_memory)?
            .initialize(blocking_cap);

        let diag_cap = NonZeroUsize::new(64).ok_or(AsgiStatus::Config)?;
        let diagnostics = Diagnostics::new(
            DiagnosticCapacity::Bounded(diag_cap),
            DiagnosticOverflow::DiscardOldest,
        );
        let providers = Arc::new(
            TokioProviders::with_admissions(
                runtime.try_clone().map_err(AsgiStatus::from_memory)?,
                task_adm,
                blocking_adm,
                diagnostics,
            )
            .map_err(|_: Defect| AsgiStatus::Defect)?,
        );

        if config.prepared_timers > 0 {
            let _count = NonZeroUsize::new(
                usize::try_from(config.prepared_timers).map_err(|_| AsgiStatus::Config)?,
            )
            .ok_or(AsgiStatus::Config)?;
        }
        let prepared_clock = None;

        let host_cancellation =
            Cancellation::try_new().map_err(AsgiStatus::from_memory)?;

        let signal_stop = if config.install_os_signal_cancel != 0 {
            Some(install_os_signal_listener(&runtime, &host_cancellation)?)
        } else {
            None
        };

        Ok(Self {
            memory: Arc::new(memory),
            budget,
            config,
            runtime,
            providers,
            prepared_clock,
            host_cancellation,
            signal_stop,
        })
    }

    pub fn request_cancel(&self) {
        let _ = self.host_cancellation.request();
    }

    #[must_use]
    pub fn is_cancelled(&self) -> bool {
        self.host_cancellation.is_requested()
    }

    /// Drain `TokioTasks` and `TokioBlocking` before releasing the regional runtime.
    pub fn drain_providers(&mut self) {
        if let Some(stop_tx) = self.signal_stop.take() {
            let _ = stop_tx.send(());
        }
        let task_drain = self.providers.tasks.stop();
        let blocking_drain = self.providers.blocking.stop();
        self.runtime.block_on(async {
            if let Ok(drain) = task_drain {
                let _ = drain.wait().await;
            }
            if let Ok(drain) = blocking_drain {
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

/// Non-blocking timer bridge backed by `effect_tokio`'s runtime, waking Mojo via `ReturnWaker`.
pub struct AsgiRustTimer {
    done: Arc<AtomicBool>,
    cancelled: Arc<AtomicBool>,
    wake: Arc<MojoWakeSlot>,
    handle: Option<tokio::task::JoinHandle<()>>,
}

impl AsgiRustTimer {
    #[must_use]
    pub fn start(
        rt: &AsgiRustRuntime,
        duration_ms: u64,
        mojo_wake_ctx: *mut c_void,
        mojo_wake_fn: AsgiWakeFn,
    ) -> Self {
        let done = Arc::new(AtomicBool::new(false));
        let cancelled = Arc::new(AtomicBool::new(false));
        let wake = Arc::new(MojoWakeSlot::new());
        wake.set(MojoWaker::new(mojo_wake_ctx, mojo_wake_fn));
        let done_task = Arc::clone(&done);
        let wake_task = Arc::clone(&wake);
        let handle = rt.runtime.spawn(async move {
            tokio::time::sleep(Duration::from_millis(duration_ms)).await;
            done_task.store(true, Ordering::Release);
            wake_task.notify();
        });
        Self {
            done,
            cancelled,
            wake,
            handle: Some(handle),
        }
    }

    #[must_use]
    pub fn poll_status(&self) -> AsgiStatus {
        if self.cancelled.load(Ordering::Acquire) {
            return AsgiStatus::Cancelled;
        }
        if self.done.load(Ordering::Acquire) {
            AsgiStatus::Ok
        } else {
            AsgiStatus::Pending
        }
    }

    pub fn cancel(&mut self) {
        self.cancelled.store(true, Ordering::Release);
        self.wake.clear();
        if let Some(handle) = self.handle.take() {
            handle.abort();
        }
    }
}

impl Drop for AsgiRustTimer {
    fn drop(&mut self) {
        self.cancel();
    }
}

/// Non-blocking blocking-pool job bridge backed by `effect_tokio`'s blocking executor.
pub struct AsgiRustBlocking {
    done: Arc<AtomicBool>,
    result: Arc<AtomicI32>,
    wake: Arc<MojoWakeSlot>,
    handle: Option<tokio::task::JoinHandle<()>>,
}

#[derive(Clone, Copy)]
struct SendJob {
    ctx: *mut c_void,
    job_fn: AsgiBlockingJobFn,
}

// SAFETY: Caller passes an owned job slot synchronized across threads.
unsafe impl Send for SendJob {}

impl SendJob {
    fn run(self) -> i32 {
        // SAFETY: caller guarantees `ctx` is valid for `job_fn`.
        unsafe { (self.job_fn)(self.ctx) }
    }
}

impl AsgiRustBlocking {
    #[must_use]
    pub fn start(
        rt: &AsgiRustRuntime,
        job_ctx: *mut c_void,
        job_fn: AsgiBlockingJobFn,
        mojo_wake_ctx: *mut c_void,
        mojo_wake_fn: AsgiWakeFn,
    ) -> Self {
        let done = Arc::new(AtomicBool::new(false));
        let result = Arc::new(AtomicI32::new(0));
        let wake = Arc::new(MojoWakeSlot::new());
        wake.set(MojoWaker::new(mojo_wake_ctx, mojo_wake_fn));
        let done_task = Arc::clone(&done);
        let result_task = Arc::clone(&result);
        let wake_task = Arc::clone(&wake);
        let job = SendJob {
            ctx: job_ctx,
            job_fn,
        };
        let handle = rt.runtime.spawn_blocking(move || {
            let code = job.run();
            result_task.store(code, Ordering::Release);
            done_task.store(true, Ordering::Release);
            wake_task.notify();
        });
        Self {
            done,
            result,
            wake,
            handle: Some(handle),
        }
    }

    #[must_use]
    pub fn poll_result(&self) -> Option<i32> {
        if self.done.load(Ordering::Acquire) {
            Some(self.result.load(Ordering::Acquire))
        } else {
            None
        }
    }
}

impl Drop for AsgiRustBlocking {
    fn drop(&mut self) {
        self.wake.clear();
        // Blocking jobs cannot be forcibly killed safely; drop join handle cleanly.
        drop(self.handle.take());
    }
}

/// Convert `MemoryError` to `AsgiStatus` helper re-exported for sibling modules.
#[must_use]
pub const fn map_mem_err(err: MemoryError) -> AsgiStatus {
    AsgiStatus::from_memory(err)
}
