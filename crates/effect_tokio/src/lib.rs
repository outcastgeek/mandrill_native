//! Tokio-backed task, blocking, and clock providers.
//!
//! Pass your multithreaded runtime and separate task and blocking limits to
//! [`TokioProviders::new`]. Enable the runtime's timer driver to use [`TokioClock`].
//! Expose the adapters from `R` through `effect::HasTaskSpawner`,
//! `effect::HasBlockingExecutor`, and `effect::HasClock`. For CPU effects,
//! expose a separate adapter such as `effect_rayon::RayonCpu` through `effect::HasCpuExecutor`.
//! After application scopes settle, stop [`TokioTasks`] and [`TokioBlocking`]
//! and await their drains before shutting down the runtime.

/// Region-backed Tokio timer reservations and their cancellation-aware wait implementation.
mod prepared_clock;
pub use prepared_clock::{
    PreparedTokioClock, PreparedTokioClockError, PreparedTokioDeadline, PreparedTokioSleep,
    PreparedTokioSleepWithContext,
};

/// Native Tokio runtime construction types accepted by [`RuntimeOwner`] and `effect_server::HasTokio`.
pub mod native {
    pub use tokio::runtime::{Builder, Handle, Runtime};
}

use effect::memory::{FramePool, MemoryError, SharedFrameValue, WeakFrameValue};
use effect::{
    AdmissionCapacity, BlockingExecutor, Cancellation, Clock, ClockError, ClockFuture, ClockTick,
    Defect, Diagnostics, LibraryDefect, OwnedCancellationWait, ProviderAdmission, ProviderDrain,
    ScheduledJob, ScheduledTask, TaskSpawner,
};
use std::alloc::Layout;
use std::future::Future;
use std::num::NonZeroUsize;
use std::pin::Pin;
use std::sync::{Arc, Weak};
use std::task::{Context, Poll};
use std::time::{Duration, Instant};
use tokio::runtime::{Runtime, RuntimeFlavor};

/// Ordinary Effect providers attached to one caller-owned Tokio runtime.
///
/// Task and blocking admission have independent limits and independent drains.
/// Prepare providers explicitly through [`TokioTasks::prepare`],
/// [`TokioBlocking::prepare`] and [`TokioClock::prepare`].
pub struct TokioProviders {
    /// Task-spawning adapter with independent admission and drain state.
    pub tasks: TokioTasks,
    /// Blocking-job adapter with independent admission and drain state.
    pub blocking: TokioBlocking,
    /// Clock capability bound to the caller-selected Tokio runtime.
    pub clock: TokioClock,
}

/// Ownership of a runtime selected by the host.
pub enum RuntimeOwner {
    /// Runtime retained through an ordinary shared owner.
    Ordinary(
        #[doc = "Caller-selected runtime owner retained for native worker context entry."]
        Arc<Runtime>,
    ),
    /// Runtime retained through a caller-provisioned shared frame.
    Regional(
        #[doc = "Caller-selected runtime owner retained for native worker context entry."]
        effect::memory::SharedFrameValue<Runtime>,
    ),
}

impl RuntimeOwner {
    /// Retain the caller-selected runtime owner.
    ///
    /// # Errors
    /// Returns the regional owner's retention error if another handle cannot
    /// be admitted. The original owner is unchanged.
    #[inline]
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        match self {
            Self::Ordinary(runtime) => Ok(Self::Ordinary(Arc::clone(runtime))),
            Self::Regional(runtime) => runtime.try_clone().map(Self::Regional),
        }
    }
    /// Create a non-owning weak handle to this runtime owner.
    pub(crate) fn downgrade(&self) -> Result<WeakRuntimeOwner, MemoryError> {
        match self {
            Self::Ordinary(runtime) => Ok(WeakRuntimeOwner::Ordinary(Arc::downgrade(runtime))),
            Self::Regional(runtime) => runtime.downgrade().map(WeakRuntimeOwner::Regional),
        }
    }
}

/// Non-owning identity handle for a caller-selected ordinary or regional Tokio runtime.
pub(crate) enum WeakRuntimeOwner {
    /// Weak pointer to an ordinary `Arc<Runtime>`.
    Ordinary(Weak<Runtime>),
    /// Generation-aware weak handle to a regional `SharedFrameValue<Runtime>`.
    Regional(WeakFrameValue<Runtime>),
}

impl WeakRuntimeOwner {
    /// Retain a strong runtime handle if the originating runtime is still alive.
    pub(crate) fn upgrade(&self) -> Option<RuntimeOwner> {
        match self {
            Self::Ordinary(runtime) => runtime.upgrade().map(RuntimeOwner::Ordinary),
            Self::Regional(runtime) => runtime.upgrade().map(RuntimeOwner::Regional),
        }
    }

    /// Compare whether this weak handle refers to the same runtime instance as `owner`.
    pub(crate) fn matches_owner(&self, owner: &RuntimeOwner) -> bool {
        match (self, owner) {
            (Self::Ordinary(weak), RuntimeOwner::Ordinary(strong)) => {
                std::ptr::eq(weak.as_ptr(), Arc::as_ptr(strong))
            }
            (Self::Regional(weak), RuntimeOwner::Regional(strong)) => weak.matches_owner(strong),
            (Self::Ordinary(_), RuntimeOwner::Regional(_))
            | (Self::Regional(_), RuntimeOwner::Ordinary(_)) => false,
        }
    }
}

impl From<Arc<Runtime>> for RuntimeOwner {
    /// Wrap the source value in its corresponding adapter representation without discarding its error or ownership information.
    #[inline]
    fn from(runtime: Arc<Runtime>) -> Self {
        Self::Ordinary(runtime)
    }
}

impl From<SharedFrameValue<Runtime>> for RuntimeOwner {
    /// Wrap a caller-provisioned regional runtime frame in `RuntimeOwner`.
    #[inline]
    fn from(runtime: SharedFrameValue<Runtime>) -> Self {
        Self::Regional(runtime)
    }
}

impl std::ops::Deref for RuntimeOwner {
    /// Native resource exposed when dereferencing this ownership wrapper.
    type Target = Runtime;

    /// Borrow the selected native resource without changing its ownership or admission state.
    #[inline]
    fn deref(&self) -> &Runtime {
        match self {
            Self::Ordinary(runtime) => runtime,
            Self::Regional(runtime) => runtime.value(),
        }
    }
}

impl TokioProviders {
    /// Attach the caller's prepared task and blocking admission owners.
    ///
    /// # Errors
    /// Returns `RuntimeStorageRefused` if a runtime alias cannot be retained, or
    /// `ProviderWorkersInsufficient` if it cannot drive independent child tasks.
    pub fn with_admissions(
        runtime: RuntimeOwner,
        tasks: ProviderAdmission,
        blocking: ProviderAdmission,
        diagnostics: Diagnostics,
    ) -> Result<Self, Defect> {
        let reserve = || {
            runtime
                .try_clone()
                .map_err(|_| Defect::from(LibraryDefect::RuntimeStorageRefused))
        };
        Ok(Self {
            tasks: TokioTasks::with_admission(reserve()?, tasks)?,
            blocking: TokioBlocking::with_admission(reserve()?, blocking, diagnostics),
            clock: TokioClock::new(runtime),
        })
    }

    /// Validate the runtime for independent task execution before attaching the
    /// blocking executor and clock. The caller supplies both admission limits.
    ///
    /// # Errors
    /// Returns `ProviderWorkersInsufficient` if the runtime is not multithreaded
    /// with at least two workers.
    pub fn new(
        runtime: Arc<Runtime>,
        task_admission: AdmissionCapacity,
        blocking_admission: AdmissionCapacity,
        diagnostics: Diagnostics,
    ) -> Result<Self, Defect> {
        let tasks = TokioTasks::new(Arc::clone(&runtime), task_admission)?;
        let blocking = TokioBlocking::new(Arc::clone(&runtime), blocking_admission, diagnostics);
        let clock = TokioClock::new(runtime);
        Ok(Self {
            tasks,
            blocking,
            clock,
        })
    }
}

/// Retains and enters the supplied Tokio runtime on prepared provider workers.
struct TokioPreparedContext(
    #[doc = "Caller-selected runtime owner retained for native worker context entry."] RuntimeOwner,
);
impl effect::prepared_provider::ProviderWorkerContext for TokioPreparedContext {
    /// Scoped native runtime entry restored when the worker finishes the current operation.
    type Guard<'a> = tokio::runtime::EnterGuard<'a>;
    /// Enter the retained runtime on the current prepared worker and return its restoration guard.
    #[inline]
    fn enter(&self) -> Self::Guard<'_> {
        self.0.enter()
    }
    /// Retain another handle to the selected runtime owner with checked regional ownership.
    #[inline]
    fn try_clone(&self) -> Result<Self, MemoryError> {
        self.0.try_clone().map(Self)
    }
}

/// Retains the supplied runtime. Its owner keeps it alive until `stop().wait()`
/// and all application scopes settle. No runtime or worker policy is inferred.
pub struct TokioTasks {
    /// Selected native runtime owner; its lifetime covers admitted work and timer retirement.
    runtime: RuntimeOwner,
    /// Admission control retained until accepted work settles.
    admission: ProviderAdmission,
}
impl TokioTasks {
    /// Retain the same runtime and provider controls before publishing an adapter.
    ///
    /// # Errors
    /// Returns the selected owner or admission storage's retention error if an
    /// additional handle cannot be admitted. The original adapter is unchanged.
    #[inline]
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            runtime: self.runtime.try_clone()?,
            admission: self.admission.try_clone()?,
        })
    }

    /// Prepare a compatible fixed-worker task backend, not Tokio's allocating
    /// spawn path. The supplied runtime is retained and entered on each worker
    /// for reactor-dependent futures; its own storage remains separately
    /// budgeted. Use the separate prepared clock to reserve native timer frames.
    ///
    /// # Errors
    /// Returns a startup error if the selected region, capacity, native envelope,
    /// or working-set contract cannot support the fixed-worker provider. Also
    /// rejects runtimes that are not multithreaded with at least two workers.
    pub fn prepare<F, T, D>(
        runtime: impl Into<RuntimeOwner>,
        memory: &effect::memory::PreparedMemory<'static>,
        region: effect::memory::RegionId,
        capacity: usize,
        native: effect::prepared_provider::ProviderNativeEnvelope,
    ) -> Result<
        effect::prepared_provider::PreparedProvider<F, T, D>,
        effect::prepared_provider::ProviderStartupError,
    >
    where
        F: std::future::Future<Output = T> + Send + 'static,
        T: Send + 'static,
        D: effect::prepared_provider::ProviderWorkingSet,
    {
        let runtime = runtime.into();
        if runtime.handle().runtime_flavor() != RuntimeFlavor::MultiThread
            || runtime.metrics().num_workers() <= NonZeroUsize::MIN.get()
        {
            return Err(
                effect::prepared_provider::ProviderStartupError::Reservation(
                    effect::prepared_provider::ProviderRefusal::InsufficientWorkers,
                ),
            );
        }
        effect::prepared_provider::PreparedProvider::prepare_with_context(
            memory,
            region,
            capacity,
            native,
            TokioPreparedContext(runtime),
        )
    }
    /// Attach a multithread Tokio runtime to Effect task spawning.
    /// Reject runtimes that cannot drive independent child tasks.
    /// # Parameters
    /// - `runtime` (`Arc<Runtime>`): The runtime supplied to this operation.
    /// - `capacity` (`AdmissionCapacity`): The caller-supplied capacity bound.
    ///
    /// # Returns
    /// Type: `Result<Self, Defect>`.
    ///
    /// # Errors
    /// Returns `ProviderWorkersInsufficient` unless the runtime is multithreaded
    /// with at least two workers.
    pub fn new(runtime: Arc<Runtime>, capacity: AdmissionCapacity) -> Result<Self, Defect> {
        Self::validate_runtime(&runtime)?;
        Ok(Self {
            runtime: runtime.into(),
            admission: ProviderAdmission::new(capacity),
        })
    }

    /// Attach a caller-prepared admission owner to this runtime.
    ///
    /// # Errors
    /// Returns `ProviderWorkersInsufficient` unless the runtime is multithreaded
    /// with at least two workers.
    pub fn with_admission(
        runtime: impl Into<RuntimeOwner>,
        admission: ProviderAdmission,
    ) -> Result<Self, Defect> {
        let runtime = runtime.into();
        Self::validate_runtime(&runtime)?;
        Ok(Self { runtime, admission })
    }

    /// Reject runtimes that cannot drive child tasks independently: a multithreaded runtime needs at least two workers.
    fn validate_runtime(runtime: &Runtime) -> Result<(), Defect> {
        if runtime.handle().runtime_flavor() != RuntimeFlavor::MultiThread
            || runtime.metrics().num_workers() <= NonZeroUsize::MIN.get()
        {
            return Err(Defect::from(LibraryDefect::ProviderWorkersInsufficient));
        }
        Ok(())
    }
    /// Borrow the same runtime owner for a synchronous application's entry point.
    /// This exposes no additional provider configuration.
    #[must_use]
    #[inline]
    /// # Returns
    /// Type: `&Runtime`.
    pub fn runtime(&self) -> &Runtime {
        &self.runtime
    }
    /// Reject new tasks and return a drain for already accepted tasks.
    /// # Returns
    /// Type: `Result<ProviderDrain, MemoryError>`.
    ///
    /// # Errors
    /// Returns a retention error if the drain owner cannot be admitted. In that
    /// case the admission state and accepted jobs are unchanged.
    #[inline]
    pub fn stop(&self) -> Result<ProviderDrain, MemoryError> {
        self.admission.stop()
    }
    #[must_use]
    #[inline]
    /// Count tasks currently admitted through this adapter.
    /// # Returns
    /// Type: `usize`.
    pub fn active(&self) -> usize {
        self.admission.active()
    }
}
impl TaskSpawner for TokioTasks {
    ///
    /// # Parameters
    /// - `task` (`ScheduledTask`): The task supplied to this operation.
    ///
    /// # Returns
    /// Type: `Result<(), Defect>`.
    #[inline]
    fn spawn(&self, task: ScheduledTask) -> Result<(), Defect> {
        let permit = self.admission.admit()?;
        let task = permit.task(task);
        drop(self.runtime.spawn(task));
        Ok(())
    }
}
/// Blocking-job executor backed by a caller-owned Tokio runtime.
pub struct TokioBlocking {
    /// Selected native runtime owner; its lifetime covers admitted work and timer retirement.
    runtime: RuntimeOwner,
    /// Admission control retained until accepted work settles.
    admission: ProviderAdmission,
    /// Independent sink receiving provider or instrumentation failures.
    diagnostics: Diagnostics,
}
impl TokioBlocking {
    /// Retain the same runtime and provider controls before publishing an adapter.
    ///
    /// # Errors
    /// Returns the selected owner or admission storage's retention error if an
    /// additional handle cannot be admitted. The original adapter is unchanged.
    #[inline]
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            runtime: self.runtime.try_clone()?,
            admission: self.admission.try_clone()?,
            diagnostics: self.diagnostics.clone(),
        })
    }

    /// Prepare typed blocking jobs on dedicated fixed workers. This does not
    /// submit to Tokio's unprepared `spawn_blocking` pool or borrow poll workers.
    ///
    /// # Errors
    /// Returns a startup error if the selected region, capacity, native envelope,
    /// or working-set contract cannot support the fixed-worker provider.
    pub fn prepare<C, T, D>(
        runtime: impl Into<RuntimeOwner>,
        memory: &effect::memory::PreparedMemory<'static>,
        region: effect::memory::RegionId,
        capacity: usize,
        native: effect::prepared_provider::ProviderNativeEnvelope,
    ) -> Result<
        effect::prepared_provider::PreparedProvider<
            effect::prepared_provider::SynchronousJob<C>,
            T,
            D,
        >,
        effect::prepared_provider::ProviderStartupError,
    >
    where
        C: FnOnce(effect::prepared_provider::PreparedCancellation) -> T + Send + 'static,
        T: Send + 'static,
        D: effect::prepared_provider::ProviderWorkingSet,
    {
        effect::prepared_provider::PreparedProvider::prepare_with_context(
            memory,
            region,
            capacity,
            native,
            TokioPreparedContext(runtime.into()),
        )
    }
    #[must_use]
    /// Attach an existing runtime's blocking pool with explicit admission.
    /// # Parameters
    /// - `runtime` (`Arc<Runtime>`): The runtime supplied to this operation.
    /// - `capacity` (`AdmissionCapacity`): The caller-supplied capacity bound.
    /// - `diagnostics` (`Diagnostics`): Separate sink for instrumentation or provider failures.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn new(
        runtime: Arc<Runtime>,
        capacity: AdmissionCapacity,
        diagnostics: Diagnostics,
    ) -> Self {
        Self::with_admission(runtime, ProviderAdmission::new(capacity), diagnostics)
    }

    /// Attach a caller-prepared admission owner to the blocking pool.
    pub fn with_admission(
        runtime: impl Into<RuntimeOwner>,
        admission: ProviderAdmission,
        diagnostics: Diagnostics,
    ) -> Self {
        Self {
            runtime: runtime.into(),
            admission,
            diagnostics,
        }
    }
    /// Reject new blocking jobs and return a drain for accepted jobs.
    /// # Returns
    /// Type: `Result<ProviderDrain, MemoryError>`.
    ///
    /// # Errors
    /// Returns a retention error if the drain owner cannot be admitted. In that
    /// case the admission state and accepted jobs are unchanged.
    #[inline]
    pub fn stop(&self) -> Result<ProviderDrain, MemoryError> {
        self.admission.stop()
    }
    #[must_use]
    #[inline]
    /// Count blocking jobs currently admitted through this adapter.
    /// # Returns
    /// Type: `usize`.
    pub fn active(&self) -> usize {
        self.admission.active()
    }
}
impl BlockingExecutor for TokioBlocking {
    ///
    /// # Parameters
    /// - `job` (`ScheduledJob`): Owned synchronous callback transferred to a provider.
    ///
    /// # Returns
    /// Type: `Result<(), Defect>`.
    #[inline]
    fn submit(&self, job: ScheduledJob) -> Result<(), Defect> {
        let permit = self.admission.admit()?;
        let job = permit.job(job, self.diagnostics.clone());
        drop(self.runtime.spawn_blocking(move || job.run()));
        Ok(())
    }
}
/// Monotonic clock and cancellable sleep backed by a caller-owned Tokio runtime.
pub struct TokioClock {
    /// Selected native runtime owner; its lifetime covers admitted work and timer retirement.
    runtime: RuntimeOwner,
    /// Monotonic origin used to report elapsed time from adapter construction.
    origin: Instant,
}
impl TokioClock {
    /// Retain the same runtime and monotonic origin before publishing an adapter.
    ///
    /// # Errors
    /// Returns the selected runtime owner's retention error if an
    /// additional handle cannot be admitted. The original adapter is unchanged.
    #[inline]
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            runtime: self.runtime.try_clone()?,
            origin: self.origin,
        })
    }

    /// Exact frame layout of the sleep future reserved in caller frames by `TokioClock::sleep`.
    #[must_use]
    pub const fn sleep_frame_layout() -> Layout {
        Layout::new::<TokioSleepFuture>()
    }

    /// Prepare fixed native timer frames on a caller-owned runtime.
    ///
    /// # Errors
    /// Returns a memory error if timer layout arithmetic overflows or the selected
    /// region cannot reserve the timer frames and their control storage.
    pub fn prepare(
        runtime: impl Into<RuntimeOwner>,
        memory: &effect::memory::PreparedMemory<'static>,
        region: effect::memory::RegionId,
        timers: NonZeroUsize,
    ) -> Result<PreparedTokioClock, effect::memory::MemoryError> {
        PreparedTokioClock::prepare(runtime.into(), memory, region, timers)
    }

    #[must_use]
    #[inline]
    /// Bind sleeps to a caller-owned runtime and establish a monotonic origin.
    /// # Parameters
    /// - `runtime` (`Arc<Runtime>`): The runtime supplied to this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn new(runtime: impl Into<RuntimeOwner>) -> Self {
        Self {
            runtime: runtime.into(),
            origin: Instant::now(),
        }
    }
}
/// State machine for a `TokioClock::sleep` wait stored directly in caller frames.
enum TokioSleepState {
    /// Unstarted wait before the first poll registers the Tokio timer.
    Init {
        runtime: RuntimeOwner,
        duration: Duration,
        cancellation: Cancellation,
        cancelled: OwnedCancellationWait,
    },
    /// Active pinned Tokio sleep; `timer` is declared before `runtime` so it drops first.
    Waiting {
        timer: tokio::time::Sleep,
        _runtime: RuntimeOwner,
        cancellation: Cancellation,
        cancelled: OwnedCancellationWait,
    },
    /// Terminal state after completion, cancellation, or deadline overflow.
    Done,
}

/// Named future stored in caller frames by `TokioClock::sleep` with an exact `Layout`.
struct TokioSleepFuture(TokioSleepState);

impl Future for TokioSleepFuture {
    type Output = Result<ClockTick, ClockError>;

    fn poll(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        // SAFETY: only `Waiting::timer` is structurally pinned; `Init` and `Done`
        // contain no self-references and `Waiting` transitions to `Done` via `Pin::set`.
        let this = unsafe { self.get_unchecked_mut() };
        if matches!(this.0, TokioSleepState::Init { .. }) {
            let TokioSleepState::Init {
                runtime,
                duration,
                cancellation,
                cancelled,
            } = std::mem::replace(&mut this.0, TokioSleepState::Done)
            else {
                return Poll::Ready(Err(ClockError::Defect(Defect::static_message(
                    "clock wait already completed",
                ))));
            };
            if cancellation.is_requested() {
                return Poll::Ready(Err(ClockError::Interrupted));
            }
            let timer = {
                let _entered = runtime.enter();
                let Some(deadline) = tokio::time::Instant::now().checked_add(duration) else {
                    return Poll::Ready(Err(ClockError::Overflow));
                };
                tokio::time::sleep_until(deadline)
            };
            // SAFETY: `this.0` is `Done` (no pinned timer live) and is pinned in place.
            unsafe { Pin::new_unchecked(&mut this.0) }.set(TokioSleepState::Waiting {
                timer,
                _runtime: runtime,
                cancellation,
                cancelled,
            });
        }
        let outcome = match &mut this.0 {
            TokioSleepState::Waiting {
                timer,
                cancellation,
                cancelled,
                ..
            } => {
                if cancellation.is_requested() {
                    Err(ClockError::Interrupted)
                } else {
                    // SAFETY: `timer` remains at this stable address until `Pin::set(Done)`.
                    let timer_ready = unsafe { Pin::new_unchecked(timer) }.poll(cx).is_ready();
                    if timer_ready {
                        if cancellation.is_requested() {
                            Err(ClockError::Interrupted)
                        } else {
                            Ok(ClockTick::elapsed())
                        }
                    } else if cancelled.poll_wait(cx).is_ready() {
                        Err(ClockError::Interrupted)
                    } else {
                        return Poll::Pending;
                    }
                }
            }
            TokioSleepState::Init { .. } | TokioSleepState::Done => Err(ClockError::Defect(
                Defect::static_message("clock wait already completed"),
            )),
        };
        // SAFETY: `Pin::set` drops `Waiting::timer` in place before releasing `_runtime`.
        unsafe { Pin::new_unchecked(&mut this.0) }.set(TokioSleepState::Done);
        Poll::Ready(outcome)
    }
}

impl Clock for TokioClock {
    ///
    /// # Returns
    /// Type: `Duration`.
    /// Returns `Duration`.
    #[inline]
    fn now(&self) -> Duration {
        self.origin.elapsed()
    }
    ///
    /// # Parameters
    /// - `duration` (`Duration`): The elapsed-time duration to use.
    /// - `cancellation` (`Cancellation`): The cancellation token for this operation.
    ///
    /// # Returns
    /// Type: `ClockFuture`.
    /// Returns `ClockFuture`.
    fn sleep(
        &self,
        duration: Duration,
        cancellation: Cancellation,
        frames: Option<&FramePool<'static>>,
    ) -> Result<ClockFuture, MemoryError> {
        if cancellation.is_requested() {
            return Ok(ClockFuture::ready(Err(ClockError::Interrupted)));
        }
        let frames = frames.ok_or(MemoryError::MissingRuntimeStorage)?;
        let cancelled = cancellation.reserve_prepared_wait_owned()?;
        let runtime = self.runtime.try_clone()?;
        ClockFuture::in_frames(
            frames,
            TokioSleepFuture(TokioSleepState::Init {
                runtime,
                duration,
                cancellation,
                cancelled,
            }),
        )
    }
}
