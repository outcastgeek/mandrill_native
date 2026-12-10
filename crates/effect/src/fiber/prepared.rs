use super::{Fiber, FiberOwner, FramedOutcome, Inner, Produced};
use crate::cancellation::PreparedCancellationBank;
use crate::execution::PreparedTaskCompletion;
use crate::internal::runtime::{
    self, Context as EffectContext, Finish, ParallelContextReservation, Step,
};
use crate::internal::runtime_storage::{Consume, Pending, ReservedOnce, ReservedOnceReservation};
use crate::memory::{
    Bytes, FramePool, FrameReservation, FrameVacancy, InitializedSharedSlot, MemoryError,
    PreparedMemory, PreparedUnitFuture, RegionId, SharedSlot, SlotLease, SlotPool,
};
use crate::scope::Registered;
use crate::{Cancellation, Exit, ScheduledTask, Scope};
use std::alloc::Layout;
use std::future::Future;
use std::mem::MaybeUninit;
use std::pin::Pin;
use std::task::{Context, Poll};

/// Regional pool of vacant fiber records initialized on admission.
type FiberRecords<E> = SlotPool<'static, MaybeUninit<Inner<(), E>>>;

/// Prepared pools admitting unit fiber records, finalizers, outcomes, and native tasks.
pub struct PreparedUnitForks<E: Send + 'static> {
    /// Slots that retain shared fiber state until the last owner retires.
    fibers: FiberRecords<E>,
    /// Frames holding prepared release, abandonment, and cleanup waits.
    finalizers: FramePool<'static>,
    /// Frames for sharing the fiber's terminal outcome.
    outcomes: FramePool<'static>,
    /// Optional backing for prepared task dispatch and scheduler completion.
    tasks: Option<PreparedTaskPool>,
}

/// Prepared backing for concrete fork tasks and their child cancellation tokens.
struct PreparedTaskPool {
    /// Frames sized for runnable futures, notices, and origin reservations.
    frames: FramePool<'static>,
    /// Detached cancellation slots provisioned for launched children.
    cancellations: PreparedCancellationBank,
}

impl PreparedTaskPool {
    /// Retain the same task frames and cancellation inventory.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            frames: self.frames.try_clone()?,
            cancellations: self.cancellations.try_clone()?,
        })
    }
}

/// Exclusive admission of one unit fiber with its cleanup and outcome storage.
pub struct PreparedUnitFork<E: Send + 'static> {
    /// Vacant slot reserved for the initialized fiber record.
    fiber: SlotLease<'static, MaybeUninit<Inner<(), E>>>,
    /// Preadmitted controls for joining or abandoning the fiber during cleanup.
    cleanup: CleanupReservation<(), E, SharedSlot<'static, ()>>,
    /// Frame reserved for publishing the terminal outcome.
    outcome: FrameReservation<'static, FramedOutcome<(), E>>,
    /// Optional prepared scheduler task controls.
    pub(super) task: Option<PreparedForkTask<E>>,
}

/// Admitted fork together with its observer and ownership permits.
pub struct PreparedForkDispatch<E: Send + 'static> {
    /// Admitted fiber, outcome, and cleanup backing.
    pub(crate) fork: PreparedUnitFork<E>,
    /// Prepared notification backing for independent observers.
    pub(crate) observers: super::PreparedObservers<E>,
    /// Capacity tokens retained by task and settlement owners.
    pub(crate) permits: (SharedSlot<'static, ()>, SharedSlot<'static, ()>),
}

impl<E: Send + 'static> PreparedUnitForks<E> {
    /// Compute the count and common layout for fiber cleanup frames.
    fn frames(count: usize) -> Result<(usize, Layout), MemoryError> {
        let layouts = [
            Layout::new::<Release<(), E, SharedSlot<'static, ()>>>(),
            Layout::new::<Abandon<(), E>>(),
            Layout::new::<CleanupWait<(), E, SharedSlot<'static, ()>>>(),
        ];
        let size = layouts.iter().map(Layout::size).max().unwrap_or_default();
        let align = layouts.iter().map(Layout::align).max().unwrap_or(1);
        let layout =
            Layout::from_size_align(size, align).map_err(|_| MemoryError::InvalidLayout)?;
        let count = count
            .checked_mul(layouts.len())
            .ok_or(MemoryError::ArithmeticOverflow)?;
        Ok((count, layout))
    }

    /// Size the fiber record, cleanup, and terminal outcome backing.
    pub(crate) fn storage_bytes(count: usize) -> Result<Bytes, MemoryError> {
        let (frames, layout) = Self::frames(count)?;
        FiberRecords::<E>::storage_bytes(count)?
            .checked_add(FramePool::storage_bytes(frames, layout)?)?
            .checked_add(FramePool::storage_bytes(
                count,
                Layout::new::<FramedOutcome<(), E>>(),
            )?)
    }

    /// Prepare the regional fiber pools for the selected capacity.
    pub(crate) fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        count: usize,
    ) -> Result<Self, MemoryError> {
        let (frames, layout) = Self::frames(count)?;
        Ok(Self {
            fibers: memory.slots(region, count, |_| Ok(MaybeUninit::uninit()))?,
            finalizers: memory.frames(region, frames, layout)?,
            outcomes: memory.frames(region, count, Layout::new::<FramedOutcome<(), E>>())?,
            tasks: None,
        })
    }

    /// Retain the same backing pools without provisioning new fiber storage.
    pub(crate) fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            fibers: self.fibers.try_clone()?,
            finalizers: self.finalizers.try_clone()?,
            outcomes: self.outcomes.try_clone()?,
            tasks: self
                .tasks
                .as_ref()
                .map(PreparedTaskPool::try_clone)
                .transpose()?,
        })
    }

    /// Size the optional task frames and cancellation backing.
    pub(crate) fn task_storage_bytes(
        count: usize,
        cancellation_listeners: usize,
        body: Layout,
    ) -> Result<Bytes, MemoryError> {
        let (frames, layout) = PreparedForkTask::<E>::frames(count, body)?;
        FramePool::storage_bytes(frames, layout)?.checked_add(
            PreparedCancellationBank::detached_storage_bytes(count, cancellation_listeners)?,
        )
    }

    /// Prepare dispatch frames and detached cancellation slots for the selected tasks.
    pub(crate) fn prepare_tasks(
        &mut self,
        memory: &PreparedMemory<'static>,
        region: RegionId,
        count: usize,
        cancellation_listeners: usize,
        body: Layout,
    ) -> Result<(), MemoryError> {
        let (frames, layout) = PreparedForkTask::<E>::frames(count, body)?;
        self.tasks = Some(PreparedTaskPool {
            frames: memory.frames(region, frames, layout)?,
            cancellations: PreparedCancellationBank::prepare_detached(
                memory,
                region,
                count,
                cancellation_listeners,
            )?,
        });
        Ok(())
    }

    /// Reserve a fiber record and its complete cleanup and outcome backing before launch.
    pub(crate) fn reserve(
        &self,
        task_layout: Option<Layout>,
    ) -> Result<PreparedUnitFork<E>, MemoryError> {
        let task = if let Some(layout) = task_layout {
            Some(PreparedForkTask::reserve(
                self.tasks
                    .as_ref()
                    .ok_or(MemoryError::MissingRuntimeStorage)?,
                layout,
            )?)
        } else {
            None
        };
        Ok(PreparedUnitFork {
            fiber: self.fibers.checkout()?,
            cleanup: CleanupReservation::reserve(&self.finalizers)?,
            outcome: self.outcomes.reserve()?,
            task,
        })
    }
}

/// Preheld scheduler and protected-context controls for a prepared child.
pub(super) struct PreparedForkTask<E: Send + 'static> {
    /// Vacant backing sized for the concrete worker body.
    body: FrameVacancy<'static>,
    /// Reserved completion callback that publishes scheduler settlement.
    notice: ReservedOnceReservation<ForkNotice<E>, PreparedTaskCompletion, ()>,
    /// Parallel origin backing reserved for the child context.
    origin: ParallelContextReservation,
    /// Detached cancellation token transferred into the child.
    cancellation: Cancellation,
}

impl<E: Send + 'static> PreparedForkTask<E> {
    /// Compute the frame count and shared layout of the body, notice, and origin.
    fn frames(count: usize, body: Layout) -> Result<(usize, Layout), MemoryError> {
        let layouts = [
            body,
            ReservedOnce::<PreparedTaskCompletion, ()>::layout::<ForkNotice<E>>(),
            ParallelContextReservation::layout(),
        ];
        let size = layouts.iter().map(Layout::size).max().unwrap_or_default();
        let align = layouts.iter().map(Layout::align).max().unwrap_or(1);
        let layout =
            Layout::from_size_align(size, align).map_err(|_| MemoryError::InvalidLayout)?;
        Ok((
            count
                .checked_mul(layouts.len())
                .ok_or(MemoryError::ArithmeticOverflow)?,
            layout,
        ))
    }

    /// Admit all physical controls needed to launch one concrete fork body.
    fn reserve(pool: &PreparedTaskPool, body: Layout) -> Result<Self, MemoryError> {
        let frames = &pool.frames;
        Ok(Self {
            body: frames.reserve_layout(body)?,
            notice: ReservedOnce::reserve(frames)?,
            origin: ParallelContextReservation::reserve(frames)?,
            cancellation: pool.cancellations.reserve_detached()?,
        })
    }

    /// Derive the child context and preserve the admitted scheduler-facing controls.
    pub(super) fn prepare_start(
        self,
        parent: &EffectContext,
    ) -> Result<(EffectContext, PreparedTaskStart<E>), MemoryError> {
        let child = parent.child_prepared(self.cancellation, self.origin)?;
        Ok((
            child,
            PreparedTaskStart {
                body: self.body,
                notice: self.notice,
            },
        ))
    }
}

/// Compute the native fork-task frame layout from the selected future factory type.
pub fn prepared_fork_task_layout<I, F, E>(_: fn(I) -> F) -> Layout
where
    F: Future<Output = Exit<(), E>> + Send + 'static,
    E: Send + 'static,
{
    /// Determine a task future's layout without invoking its factory.
    fn layout<I, F: Future<Output = ()>>(_: fn(I) -> F) -> Layout {
        Layout::new::<F>()
    }
    layout(ForkTask::<F, E>::run)
}

/// Owned scheduler controls ready to hold the selected child future.
pub(super) struct PreparedTaskStart<E: Send + 'static> {
    /// Vacant frame supplied to the concrete worker body.
    body: FrameVacancy<'static>,
    /// Notice backing held until scheduler completion is published.
    notice: ReservedOnceReservation<ForkNotice<E>, PreparedTaskCompletion, ()>,
}

impl<E: Send + 'static> PreparedTaskStart<E> {
    /// Package the child future and one-shot notice into a prepared scheduler task.
    pub(super) fn schedule<F: Future<Output = Exit<(), E>> + Send + 'static>(
        self,
        work: F,
        context: EffectContext,
        fiber: Fiber<(), E>,
        notice_fiber: Fiber<(), E>,
        permit: SharedSlot<'static, ()>,
    ) -> Result<ScheduledTask, MemoryError> {
        let future = ForkTask {
            work,
            context,
            fiber,
            _permit: permit,
        }
        .run();
        let frame = match self.body.typed(&future) {
            Ok(frame) => frame,
            Err(error) => {
                if let Err(payload) =
                    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| drop(future)))
                {
                    crate::defect::retire_panic_payload(payload);
                }
                if let Err(payload) =
                    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| drop(notice_fiber)))
                {
                    crate::defect::retire_panic_payload(payload);
                }
                if let Err(payload) =
                    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| drop(self.notice)))
                {
                    crate::defect::retire_panic_payload(payload);
                }
                return Err(error);
            }
        };
        let notice = self
            .notice
            .initialize(ForkNotice(notice_fiber), ForkNotice::complete);
        Ok(ScheduledTask::prepared(
            PreparedUnitFuture::initialize(frame, future),
            notice,
        ))
    }
}

/// Concrete runnable retaining its fiber and task permit through execution.
struct ForkTask<F, E: Send + 'static> {
    /// Child future producing the typed fiber outcome.
    work: F,
    /// Child execution and cancellation context used to publish the result.
    context: EffectContext,
    /// Fiber receiving the start signal and produced outcome.
    fiber: Fiber<(), E>,
    /// Permit retained until this task owner retires.
    _permit: SharedSlot<'static, ()>,
}

impl<F: Future<Output = Exit<(), E>>, E: Send + 'static> ForkTask<F, E> {
    /// Mark execution started and store the produced outcome for scheduler settlement.
    async fn run(self) {
        self.fiber.started();
        let outcome = runtime::publish(self.work.await, &self.context);
        *self.fiber.inner.produced.lock() = Some(Produced {
            outcome,
            protected: self.context.was_protected(),
        });
    }
}

/// One-shot scheduler notice for an admitted fiber.
struct ForkNotice<E: Send + 'static>(
    /** Fiber retained until the final provider notice. */ Fiber<(), E>,
);

impl<E: Send + 'static> ForkNotice<E> {
    /// Publish task completion or loss through the fiber's settlement path.
    fn complete(self, event: PreparedTaskCompletion) {
        self.0.publish_task_completion(event);
    }
}

impl<E: Send + 'static> PreparedUnitFork<E> {
    /// Initialize the reserved fiber with its outcome and registered cleanup backing.
    pub(super) fn initialize(
        self,
        scope: &Scope<E>,
        cancellation: Cancellation,
        observers: super::PreparedObservers<E>,
        permit: SharedSlot<'static, ()>,
    ) -> Result<(Fiber<(), E>, Registered<E>), MemoryError> {
        let mut record = Fiber::initialize(cancellation, Some(observers));
        *record.prepared_outcome.get_mut() = Some(self.outcome);
        let fiber = Fiber {
            inner: FiberOwner::Prepared(InitializedSharedSlot::new(self.fiber, record)),
        };
        let tag = fiber.retirement_tag();
        fiber.inner.state.lock().retirement = Some(scope.unit_retirement(tag)?);
        let mut finalizer = self.cleanup.initialize(&fiber, permit)?;
        finalizer.set_retirement_tag(tag);
        Ok((fiber, finalizer))
    }
}

/// Three preadmitted controls for structured child retirement.
pub(super) struct CleanupReservation<A: Send + 'static, E: Send + 'static, O: Send + 'static> {
    /// Frame for the release callback that starts the cleanup wait.
    release: FrameReservation<'static, Release<A, E, O>>,
    /// Frame for the abandonment callback that cancels the child.
    abandon: FrameReservation<'static, Abandon<A, E>>,
    /// Frame reserved for the suspended cleanup wait.
    wait: FrameReservation<'static, CleanupWait<A, E, O>>,
}

impl<A: Send + 'static, E: Send + 'static, O: Send + 'static> CleanupReservation<A, E, O> {
    /// Reserve release, abandonment and wait backing before a child can execute.
    pub(super) fn reserve(frames: &FramePool<'static>) -> Result<Self, MemoryError> {
        Ok(Self {
            release: frames.reserve()?,
            abandon: frames.reserve()?,
            wait: frames.reserve()?,
        })
    }

    /// Register cleanup with independent fiber owners for release and abandonment.
    pub(super) fn initialize(
        self,
        fiber: &Fiber<A, E>,
        owner: O,
    ) -> Result<Registered<E>, MemoryError> {
        let release_fiber = fiber.try_clone()?;
        let abandon_fiber = fiber.try_clone()?;
        Ok(Registered::with_prepared_abandon(
            self.release,
            Release {
                fiber: release_fiber,
                wait: self.wait,
                owner,
            },
            self.abandon,
            Abandon {
                fiber: abandon_fiber,
            },
        ))
    }
}

/// Release callback retaining the child and owner until cleanup completes.
struct Release<A: Send + 'static, E: Send + 'static, O: Send + 'static> {
    /// Child whose terminal cleanup must be observed.
    fiber: Fiber<A, E>,
    /// Reserved frame for suspending until cleanup settlement.
    wait: FrameReservation<'static, CleanupWait<A, E, O>>,
    /// Caller-owned backing retained through the cleanup wait.
    owner: O,
}

impl<A: Send + 'static, E: Send + 'static, O: Send + 'static> Consume<Finish<(), E>, Step>
    for Release<A, E, O>
{
    /// Transfer release state into a suspended wait with the existing reserved frame.
    fn consume(self, finish: Finish<(), E>) -> Step {
        let Self { fiber, wait, owner } = self;
        Step::Suspended(Pending::prepared(
            wait,
            CleanupWait {
                fiber,
                finish: Some(finish),
                cancelled: false,
                _owner: owner,
            },
        ))
    }
}

/// Abandonment callback that requests cancellation without starting a wait.
struct Abandon<A: Send + 'static, E: Send + 'static> {
    /// Retained fiber to cancel if the registered release is abandoned.
    fiber: Fiber<A, E>,
}

impl<A: Send + 'static, E: Send + 'static> Consume<(), ()> for Abandon<A, E> {
    /// Request cancellation when the abandoned registration is consumed.
    fn consume(self, (): ()) {
        self.fiber.cancel();
    }
}

/// Prepared future that requests cancellation once and waits for cleanup settlement.
struct CleanupWait<A: Send + 'static, E: Send + 'static, O: Send + 'static> {
    /// Child fiber whose cleanup result is being observed.
    fiber: Fiber<A, E>,
    /// One-shot interpreter continuation published when cleanup completes.
    finish: Option<Finish<(), E>>,
    /// Tracks whether this wait has already requested child cancellation.
    cancelled: bool,
    /// Retained caller backing kept alive until observation retires.
    _owner: O,
}

// CleanupWait never projects a pinned reference to any field.
impl<A: Send + 'static, E: Send + 'static, O: Send + 'static> Unpin for CleanupWait<A, E, O> {}

impl<A: Send + 'static, E: Send + 'static, O: Send + 'static> Future for CleanupWait<A, E, O> {
    /// Interpreter step produced after publishing the cleanup result.
    type Output = Step;

    /// Request cancellation once, poll child cleanup, and publish its complete outcome.
    fn poll(self: Pin<&mut Self>, context: &mut Context<'_>) -> Poll<Self::Output> {
        let this = self.get_mut();
        if !this.cancelled {
            this.cancelled = true;
            this.fiber.cancel();
        }
        this.fiber.inner.cleanup_waker.register(context.waker());
        let Some(outcome) = this.fiber.cleanup_ready() else {
            return Poll::Pending;
        };
        crate::defect::drop_observer_waker(this.fiber.inner.cleanup_waker.take());
        Poll::Ready(
            this.finish
                .take()
                .and_then(|finish| finish.call(outcome))
                .unwrap_or(Step::Done),
        )
    }
}

impl<A: Send + 'static, E: Send + 'static, O: Send + 'static> Drop for CleanupWait<A, E, O> {
    /// Remove this wait's observer waker when the prepared frame retires.
    fn drop(&mut self) {
        crate::defect::drop_observer_waker(self.fiber.inner.cleanup_waker.take());
    }
}
