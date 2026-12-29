//! Owned concurrent Effect execution and result observation.

use crate::execution::{PreparedTaskCompletion, TaskEvent};
use crate::internal::notification::{
    FramedListener, FramedNotification, FramedRegistration, notify_all,
};
use crate::internal::outcome;
use crate::internal::runtime::{self, Context, Finish, Step};
use crate::internal::runtime_storage::{FutureReservation, ReservedOnce};
use crate::memory::{
    FramePool, FrameReservation, InitializedSharedSlot, MemoryError, MetadataLock,
    PreparedUnitFuture, SharedFrameValue, prepared_notification,
};
use crate::scope::Registered;
use crate::{
    Cancellation, Defect, Effect, Exit, HasTaskSpawner, LibraryDefect, ScheduledTask, Scope,
    TaskSpawner,
};
use event_listener::Event;
use futures_util::future::select;
use std::future::{Future, poll_fn};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::pin::{Pin, pin};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::task::{Context as TaskContext, Poll, Waker};

/// Prepared fiber admission, observation, and cleanup reservations.
mod prepared;
pub use prepared::{
    PreparedForkDispatch, PreparedUnitFork, PreparedUnitForks, prepared_fork_task_layout,
};

/// Next publication sequence for a fiber with a waiting batch join.
static JOIN_ORDER: AtomicU64 = AtomicU64::new(0);

/// Regression tests for fiber cleanup, notification, and observer storage.
#[cfg(test)]
mod cleanup_tests {
    use super::*;
    use crate::telemetry::counted_test_allocations;
    use std::sync::atomic::AtomicUsize;
    use std::task::Wake;

    /// Test waker that counts notifications.
    struct WakeCount(
        /// Number of wake calls observed.
        AtomicUsize,
    );

    impl Wake for WakeCount {
        /// Record one wake notification.
        fn wake(self: Arc<Self>) {
            self.0.fetch_add(1, Ordering::Relaxed);
        }
    }

    /// Test waker whose destructor panics.
    struct JoinObserverDropPanics(
        /// Number of destructor calls observed.
        Arc<AtomicUsize>,
    );
    impl Wake for JoinObserverDropPanics {
        /// Fail loudly if a join observer that only tests destruction is woken.
        fn wake(self: Arc<Self>) {
            std::panic::resume_unwind(Box::new("unexpected join observer wake"));
        }
    }
    impl Drop for JoinObserverDropPanics {
        /// Record destruction before raising the test panic.
        fn drop(&mut self) {
            self.0.fetch_add(1, Ordering::Relaxed);
            std::panic::resume_unwind(Box::new("join observer destructor panic"));
        }
    }
    /// Test guard that clears a fiber's join waker during unwinding.
    struct ClearJoinOnDrop<'a>(
        /// Fiber whose join registration the guard clears.
        &'a Fiber<(), ()>,
    );
    impl Drop for ClearJoinOnDrop<'_> {
        /// Remove the join waker when the test guard is dropped.
        fn drop(&mut self) {
            self.0.clear_join_waker();
        }
    }

    /// Verify observer destruction cannot replace the original panic during join cleanup.
    #[test]
    fn clear_join_waker_keeps_primary_unwind_when_observer_drop_panics() -> Result<(), MemoryError>
    {
        let fiber = Fiber::<(), ()>::new(Cancellation::try_new()?);
        fiber.admitted(Admission::Accepted);
        let drops = Arc::new(AtomicUsize::new(0));
        let primary = catch_unwind(AssertUnwindSafe(|| {
            let _clear = ClearJoinOnDrop(&fiber);
            let waker = Waker::from(Arc::new(JoinObserverDropPanics(Arc::clone(&drops))));
            assert!(fiber.join_ready(&waker).is_none());
            drop(waker);
            std::panic::resume_unwind(Box::new("primary join unwind"));
        }));
        assert_eq!(
            primary
                .err()
                .and_then(|payload| payload.downcast::<&str>().ok())
                .as_deref(),
            Some(&"primary join unwind")
        );
        assert_eq!(drops.load(Ordering::Relaxed), 1);
        assert!(fiber.inner.join_waker.take().is_none());
        Ok(())
    }

    /// Verify cleanup and settled fiber observations avoid allocating listeners.
    #[test]
    fn cleanup_and_settled_fast_path_use_no_listener_allocation() -> Result<(), MemoryError> {
        let fiber = Fiber::<(), ()>::new(Cancellation::try_new()?);
        fiber.admitted(Admission::Accepted);
        let wake = Arc::new(WakeCount(AtomicUsize::new(0)));
        let waker = Waker::from(Arc::clone(&wake));
        let mut context = TaskContext::from_waker(&waker);

        {
            let mut abandoned = pin!(fiber.cleanup());
            let (outcome, allocations) =
                counted_test_allocations(|| abandoned.as_mut().poll(&mut context));
            assert!(outcome.is_pending());
            assert_eq!(allocations, 0);
        }
        assert_eq!(Arc::strong_count(&wake), 2);

        let mut cleanup = pin!(fiber.cleanup());
        let (outcome, allocations) =
            counted_test_allocations(|| cleanup.as_mut().poll(&mut context));
        assert!(outcome.is_pending());
        assert_eq!(allocations, 0);
        fiber.publish(Completion::Ready(Exit::Success(())), false);
        assert_eq!(wake.0.load(Ordering::Relaxed), 1);
        let (outcome, allocations) =
            counted_test_allocations(|| cleanup.as_mut().poll(&mut context));
        assert!(matches!(outcome, Poll::Ready(Exit::Success(()))));
        assert_eq!(allocations, 0);
        assert_eq!(Arc::strong_count(&wake), 2);

        let (outcome, allocations) =
            counted_test_allocations(|| pin!(fiber.settled()).as_mut().poll(&mut context));
        assert!(matches!(outcome, Poll::Ready(Ok(FiberStatus::Succeeded))));
        assert_eq!(allocations, 0);
        Ok(())
    }

    /// Verify prepared observation reports exhausted capacity and wakes after registration is admitted.
    #[test]
    fn prepared_observation_refuses_then_wakes_on_admission_without_allocating()
    -> Result<(), MemoryError> {
        use crate::memory::{Bytes, MemoryPlan, Partition, RegionId};

        let region = RegionId::named("fiber-observer-test");
        let bytes = Bytes::new(16 * 1024);
        let memory = MemoryPlan::new(
            bytes,
            &[Partition {
                id: region,
                capacity: bytes,
            }],
        )?
        .metadata(region)?
        .prepare()?;
        let observers = PreparedObservers {
            event: prepared_notification::Event::prepare(&memory, region, 1)?,
            on_capacity: Arc::new(std::convert::identity),
        };
        let fiber = Fiber::<u8, MemoryError> {
            inner: FiberOwner::Ordinary(Arc::new(Fiber::initialize(
                Cancellation::try_new()?,
                Some(observers),
            ))),
        };
        let cancellation = Cancellation::try_new()?;
        let wake = Arc::new(WakeCount(AtomicUsize::new(0)));
        let waker = Waker::from(Arc::clone(&wake));
        let mut context = TaskContext::from_waker(&waker);
        let mut first = pin!(fiber.observe(
            &cancellation,
            ObservationMode::Owner,
            Ownership::Owned,
            None
        ));
        let (status, allocations) = counted_test_allocations(|| first.as_mut().poll(&mut context));
        assert!(status.is_pending());
        assert_eq!(allocations, 0);
        let (status, allocations) =
            counted_test_allocations(|| pin!(fiber.settled()).as_mut().poll(&mut context));
        assert!(matches!(status, Poll::Ready(Err(MemoryError::NoSlot))));
        assert_eq!(allocations, 0);

        let mut refused = pin!(fiber.observe(
            &cancellation,
            ObservationMode::Owner,
            Ownership::Owned,
            None
        ));
        let (status, allocations) =
            counted_test_allocations(|| refused.as_mut().poll(&mut context));
        assert!(matches!(
            status,
            Poll::Ready(Err(ObservationError::Capacity(MemoryError::NoSlot)))
        ));
        assert_eq!(allocations, 0);

        fiber.publish(Completion::Ready(Exit::Success(7)), false);
        assert!(first.as_mut().poll(&mut context).is_pending());
        let before_admission = wake.0.load(Ordering::Relaxed);
        fiber.admitted(Admission::Accepted);
        assert_eq!(wake.0.load(Ordering::Relaxed), before_admission + 1);
        let (status, allocations) = counted_test_allocations(|| first.as_mut().poll(&mut context));
        assert!(matches!(
            status,
            Poll::Ready(Ok(Some(Observed::Owned(Exit::Success(7)))))
        ));
        assert_eq!(allocations, 0);
        Ok(())
    }

    /// Verify an ordinary fiber releases the observer frame borrowed from the observing run.
    #[test]
    fn ordinary_fiber_wait_uses_and_returns_the_observing_runs_frame() -> Result<(), MemoryError> {
        use crate::memory::{Bytes, MemoryPlan, Partition, RegionId};

        let region = RegionId::named("fiber-caller-observer-test");
        let bytes = Bytes::new(16 * 1024);
        let memory = MemoryPlan::new(
            bytes,
            &[Partition {
                id: region,
                capacity: bytes,
            }],
        )?
        .metadata(region)?
        .alignment(64)?
        .prepare()?;
        let frames = memory.frames(
            region,
            1,
            std::alloc::Layout::from_size_align(1024, 64)
                .map_err(|_| MemoryError::InvalidLayout)?,
        )?;
        let _memory = memory.seal();
        let child = Fiber::<u8, ()>::new(Cancellation::try_new()?);
        child.admitted(Admission::Accepted);
        let cancellation = Cancellation::try_new()?;
        let wake_count = Arc::new(WakeCount(AtomicUsize::new(0)));
        let waker = Waker::from(Arc::clone(&wake_count));
        let mut context = TaskContext::from_waker(&waker);

        let ((), allocations) = counted_test_allocations(|| {
            let mut observer = pin!(child.observe(
                &cancellation,
                ObservationMode::Owner,
                Ownership::Owned,
                Some(&frames)
            ));
            assert!(observer.as_mut().poll(&mut context).is_pending());
            let mut refused = pin!(child.observe(
                &cancellation,
                ObservationMode::Owner,
                Ownership::Owned,
                Some(&frames)
            ));
            assert!(
                matches!(refused.as_mut().poll(&mut context), Poll::Ready(Err(ObservationError::Defect(defect)))
                if defect.kind() == crate::DefectKind::Library(LibraryDefect::RuntimeStorageRefused))
            );
        });
        assert_eq!(allocations, 0);
        assert_eq!(frames.active(), 0);
        assert_eq!(Arc::strong_count(&wake_count), 2);

        let mut retry = pin!(child.observe(
            &cancellation,
            ObservationMode::Owner,
            Ownership::Owned,
            Some(&frames)
        ));
        let (status, allocations) = counted_test_allocations(|| retry.as_mut().poll(&mut context));
        assert!(status.is_pending());
        assert_eq!(allocations, 0);
        child.publish(Completion::Ready(Exit::Success(8)), false);
        assert_eq!(wake_count.0.load(Ordering::Relaxed), 1);
        assert!(matches!(
            retry.as_mut().poll(&mut context),
            Poll::Ready(Ok(Some(Observed::Owned(Exit::Success(8)))))
        ));
        assert_eq!(frames.active(), 0);
        Ok(())
    }
}

// Field order keeps the owner through destruction of the future and all its
// captures, including when destruction unwinds. Ready does not release it.
/// Keep the task owner alive until after the wrapped future and all its captures drop.
struct OwnedTaskFuture<F, O> {
    /// Pinned task future whose captures are dropped before the owner.
    future: F,
    /// Backing ownership retained throughout destruction of the task future.
    _owner: O,
}

/// Fiber handle and matching reservation for its scoped cleanup.
type ForkAdmission<A, E, O> = (Fiber<A, E>, prepared::CleanupReservation<A, E, Option<O>>);

/// Child, registered cleanup, and task factory ready for scheduler submission.
struct ForkSubmission<A: Send + 'static, E: Send + 'static, T> {
    /// New child handle to report if the scheduler accepts the task.
    fiber: Fiber<A, E>,
    /// Scope registration that supervises the child after submission.
    finalizer: Registered<E>,
    /// Factory that builds the scheduled task once submission can proceed.
    task: T,
}
impl<F: Future, O> Future for OwnedTaskFuture<F, O> {
    /// Exit value produced by the wrapped task future.
    type Output = F::Output;

    /// Poll the pinned future while its backing owner stays retained.
    fn poll(self: Pin<&mut Self>, context: &mut TaskContext<'_>) -> Poll<Self::Output> {
        // SAFETY: the future is structurally pinned and is never moved or
        // replaced; the owner is not projected or taken while polling.
        let this = unsafe { self.get_unchecked_mut() };
        unsafe { Pin::new_unchecked(&mut this.future) }.poll(context)
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
/// Variants of admission used by fiber.
enum Admission {
    /// Scheduler admission is still in progress.
    Submitting,
    /// The scheduler accepted the child.
    Accepted,
    /// The scheduler returned a submission error.
    Rejected,
    /// The scheduler panicked during submission.
    Panicked,
}

/// Variants of completion used by fiber.
///
/// # Type parameters
/// - `A`: Application value type. Bound or type: `Send + 'static`.
/// - `E`: Domain-error type. Bound or type: `Send + 'static`.
enum Completion<A: Send + 'static, E: Send + 'static> {
    /// The child has not published a terminal outcome.
    Pending,
    /// The terminal exit is available for owned observation.
    Ready(
        /// Complete published exit before sharing or consumption.
        Exit<A, E>,
    ),
    /// At least one shareable handle refers to the completed exit.
    Shared(
        /// Shareable ownership of the completed exit without cloning its payload.
        SharedExit<A, E>,
    ),
    /// The driver was lost before delivering an exit.
    Lost(
        /// Defect explaining why the driver lost the outcome.
        Defect,
    ),
    /// The owned outcome has already been removed.
    Consumed,
}

/// Registration and publication order for the owned batch join.
#[derive(Clone, Copy)]
enum JoinInterest {
    /// No batch join has registered interest.
    Unregistered,
    /// A batch join is waiting for terminal publication.
    Waiting,
    /// A waiting batch join was assigned a publication sequence.
    Ordered(
        /// Monotonic sequence used to order observed outcomes.
        u64,
    ),
}

/// Publication preference of an observable batch-join outcome.
#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum JoinPublication {
    /// The outcome was ready before the batch join registered interest.
    AlreadyReady,
    /// Publication order assigned after batch join interest was registered.
    Published(
        /// Sequence assigned when the child published its exit.
        u64,
    ),
}

/// Typed state used by fiber.
///
/// # Type parameters
/// - `A`: Application value type. Bound or type: `Send + 'static`.
/// - `E`: Domain-error type. Bound or type: `Send + 'static`.
struct State<A: Send + 'static, E: Send + 'static> {
    /// Latest task-spawner admission decision.
    admission: Admission,
    /// Whether the task entered its user program.
    started: bool,
    /// Terminal exit or ownership state of the exit.
    completion: Completion<A, E>,
    /// Terminal classification retained after the exit is consumed.
    status: Option<FiberStatus>,
    /// Batch join registration and assigned publication order.
    join_interest: JoinInterest,
    /// Whether an observer has already handled the outcome.
    observed: bool,
    /// Whether the child delivered its exit from a protected region.
    protected: bool,
    /// Source of a published or synthesized exit.
    origin: Option<JoinedOrigin>,
    /// Scope retirement handle taken when this child's cleanup can be retired.
    retirement: Option<crate::scope::UnitRetirement<E>>,
}

#[derive(Clone, Copy)]
/// Variants of joined origin used by fiber.
pub enum JoinedOrigin {
    /// Outcome produced by the child program itself.
    Program,
    /// Outcome synthesized because the child driver was lost.
    DriverLost,
    /// Outcome synthesized because observing the child failed.
    ObservationFailed,
}

/// Typed joined used by fiber.
///
/// # Type parameters
/// - `A`: Application value type.
/// - `E`: Domain-error type.
pub struct Joined<A, E> {
    /// Complete outcome delivered by the child or synthesized during observation.
    pub(crate) outcome: Exit<A, E>,
    /// Whether the child produced this outcome from a protected region.
    pub(crate) protected: bool,
    /// Source of the recorded result.
    pub(crate) origin: JoinedOrigin,
}

/// Typed inner used by fiber.
///
/// # Type parameters
/// - `A`: Application value type. Bound or type: `Send + 'static`.
/// - `E`: Domain-error type. Bound or type: `Send + 'static`.
struct Inner<A: Send + 'static, E: Send + 'static> {
    /// Cancellation token shared with the child execution context.
    cancellation: Cancellation,
    /// Admission, completion, and observer state protected by a single lock.
    state: MetadataLock<State<A, E>>,
    /// Notification used by ordinary listeners without regional registration.
    changed: Event,
    /// Notification that accepts registrations backed by caller frames.
    framed_changed: FramedNotification,
    /// Prepared notification pool and capacity mapper, when configured.
    prepared_observers: Option<PreparedObservers<E>>,
    /// Reserved frame for sharing the complete prepared outcome.
    prepared_outcome: MetadataLock<Option<FrameReservation<'static, FramedOutcome<A, E>>>>,
    /// Regional frame pool and failure mapper for framed observers.
    framed_observers: Option<FramedObservers<E>>,
    /// Waker installed by the owned batch join.
    join_waker: futures_util::task::AtomicWaker,
    /// Waker installed by scope cleanup.
    cleanup_waker: futures_util::task::AtomicWaker,
    /// Exit staged by execution until the task completion notification is committed.
    produced: MetadataLock<Option<Produced<A, E>>>,
}

/// Prepared notification backing and refusal mapper retained for fiber observers.
pub struct PreparedObservers<E> {
    /// Notification event backed by prepared observer storage.
    pub(crate) event: prepared_notification::Event,
    /// Mapper returning an expected error when a listener cannot be admitted.
    pub(crate) on_capacity: Arc<dyn Fn(MemoryError) -> E + Send + Sync>,
}

/// Registered completion listener backed by prepared storage or caller frames.
enum FiberListener<'a> {
    /// Listener borrowed from the prepared notification pool.
    Prepared(
        /// Active prepared notification registration.
        prepared_notification::Registration,
    ),
    /// Listener linked into the fiber's framed notification.
    Framed(
        /// Active registration backed by its frame reservation.
        FramedListener<'a>,
    ),
}

impl FiberListener<'_> {
    /// Wait until the underlying completion registration is notified.
    async fn wait(self) {
        match self {
            Self::Prepared(listener) => poll_fn(|context| listener.poll(context)).await,
            Self::Framed(listener) => poll_fn(|context| listener.poll(context)).await,
        }
    }
}

/// Wait for a notification or, when provided, the observer's cancellation token.
async fn wait_for_notification(
    changed: impl Future<Output = ()>,
    cancellation: Option<&Cancellation>,
) -> Result<(), MemoryError> {
    if let Some(cancellation) = cancellation {
        let cancelled = cancellation.try_cancelled()?;
        let _ = select(pin!(changed), pin!(cancelled)).await;
    } else {
        changed.await;
    }
    Ok(())
}

/// Frame authority and capacity policy for observing a regional fiber.
struct FramedObservers<E> {
    /// Pool supplying registration and shared outcome frames.
    frames: FramePool<'static>,
    /// Caller's mapper for frame allocation failures.
    on_capacity: fn(MemoryError) -> E,
}

/// Failure to inspect an exit, separated into defect and expected capacity error.
enum ObservationError<E> {
    /// Observation cannot proceed because of an infrastructure defect.
    Defect(
        /// Defect to report outside the expected error channel.
        Defect,
    ),
    /// Observer storage admission was refused and mapped into the expected error type.
    Capacity(
        /// Mapped capacity failure.
        E,
    ),
}

impl<E> ObservationError<E> {
    /// Preserve whether observation failed through the expected error or defect channel.
    fn into_exit<A>(self) -> Exit<A, E> {
        match self {
            Self::Defect(defect) => Exit::Die(defect),
            Self::Capacity(error) => Exit::Fail(error),
        }
    }
}

/// Child exit staged before the scheduled task commits or loses the outcome.
struct Produced<A, E> {
    /// Exit produced by the child program.
    outcome: Exit<A, E>,
    /// Whether the exit was produced while interruption was protected.
    protected: bool,
}

/// Terminal classification. Observing it does not consume or recover errors.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum OutcomeStatus {
    /// The operation completed successfully.
    Succeeded,
    /// The operation completed with a failure.
    Failed,
    /// The operation ended in a defect outside its expected-error channel.
    Defected,
    /// Execution was interrupted.
    Interrupted,
    /// Cleanup failed after the primary operation settled.
    FinalizationFailed,
}

/// Terminal classification used by fiber status observations.
pub type FiberStatus = OutcomeStatus;

impl OutcomeStatus {
    ///
    /// # Type parameters
    /// - `A`: Successful application-value type.
    /// - `E`: Expected application-error type.
    ///
    /// # Parameters
    /// - `outcome` (`&Exit<A, E>`): Complete terminal outcome, including expected errors and cleanup failures.
    ///
    /// # Returns
    /// Type: `Self`.
    const fn of<A, E>(outcome: &Exit<A, E>) -> Self {
        match outcome {
            Exit::Success(_) => Self::Succeeded,
            Exit::Fail(_) => Self::Failed,
            Exit::Die(_) => Self::Defected,
            Exit::Interrupted => Self::Interrupted,
            Exit::FinalizationFailed(_) => Self::FinalizationFailed,
        }
    }
}

/// Shared ownership of one complete outcome, without cloning A or E.
///
/// Inspection borrows under a data gate and cannot return escaping references.
/// Callbacks are synchronous and must not re-enter inspection of the same data.
/// This data gate is separate from its producer's completion/status gate. Handles
/// keep the outcome alive after scope closure or Deferred destruction. This wrapper holds only the
/// outcome/status, with no additional environment or provider reference.
#[must_use = "inspect the shared outcome to handle its complete exit"]
///
/// # Type parameters
/// - `A`: Application value type. Bound or type: `Send + 'static`.
/// - `E`: Domain-error type. Bound or type: `Send + 'static`.
pub struct SharedExit<A: Send + 'static, E: Send + 'static> {
    /// Ownership handle for the stored exit.
    outcome: SharedOutcome<A, E>,
    /// Classification available independently of the outcome lock.
    status: OutcomeStatus,
}

/// Locked regional cell that can relinquish its exit once.
type FramedOutcome<A, E> = MetadataLock<Option<Exit<A, E>>>;
/// An owned outcome and the optional regional frame retained after its transfer.
type OwnedOutcomeWithFrame<A, E> = (Exit<A, E>, Option<SharedFrameValue<FramedOutcome<A, E>>>);
/// Frame whose storage remains held until the caller releases the fiber state lock.
type ReleasedOutcomeFrame<A, E> = Option<SharedFrameValue<FramedOutcome<A, E>>>;
/// Reserved backing for publishing the shared exit.
type ObservationFrame<A, E> = Option<FrameReservation<'static, FramedOutcome<A, E>>>;

/// Storage backing a shared exit.
enum SharedOutcome<A: Send + 'static, E: Send + 'static> {
    /// Share the exit through a reference-counted lock.
    Ordinary(
        /// Allocated lock protecting the complete exit.
        Arc<Mutex<Exit<A, E>>>,
    ),
    /// Share the exit through an owned regional frame.
    Framed(
        /// Regional frame containing the removable exit.
        SharedFrameValue<FramedOutcome<A, E>>,
    ),
}

impl<A: Send + std::fmt::Debug + 'static, E: Send + std::fmt::Debug + 'static> std::fmt::Debug
    for SharedExit<A, E>
{
    /// Format the recorded status and inspect the outcome under its backing lock.
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let mut info = formatter.debug_struct("SharedExit");
        info.field("status", &self.status);
        match &self.outcome {
            SharedOutcome::Ordinary(outcome) => info.field("outcome", outcome).finish(),
            SharedOutcome::Framed(outcome) => {
                info.field("outcome", &*outcome.value().lock()).finish()
            }
        }
    }
}

impl<A: Send + 'static, E: Send + 'static> SharedExit<A, E> {
    /// Retain the complete outcome without cloning its value or error.
    ///
    /// # Errors
    ///
    /// Returns a memory refusal if regional ownership cannot be retained.
    /// The original handle and its recorded value remain unchanged.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            outcome: match &self.outcome {
                SharedOutcome::Ordinary(outcome) => SharedOutcome::Ordinary(Arc::clone(outcome)),
                SharedOutcome::Framed(outcome) => SharedOutcome::Framed(outcome.try_clone()?),
            },
            status: self.status,
        })
    }
}

impl<A: Send + 'static, E: Send + 'static> SharedExit<A, E> {
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `outcome` (`Exit<A, E>`): Complete terminal outcome, including expected errors and cleanup failures.
    ///
    /// # Returns
    /// Type: `Self`.
    pub(crate) fn new(outcome: Exit<A, E>) -> Self {
        Self {
            status: OutcomeStatus::of(&outcome),
            outcome: SharedOutcome::Ordinary(Arc::new(Mutex::new(outcome))),
        }
    }

    /// Initialize a reserved regional frame with the exit and record its classification.
    fn from_frame(
        outcome: Exit<A, E>,
        frame: FrameReservation<'static, FramedOutcome<A, E>>,
    ) -> Self {
        Self {
            status: OutcomeStatus::of(&outcome),
            outcome: SharedOutcome::Framed(
                frame.initialize_shared(MetadataLock::new(Some(outcome))),
            ),
        }
    }

    #[must_use]
    /// # Type parameters
    /// - `A`: Application value type. Bound: `Send + 'static`.
    /// - `E`: Domain-error type. Bound: `Send + 'static`.
    ///
    /// # Returns
    /// Type: `OutcomeStatus`.
    pub const fn status(&self) -> OutcomeStatus {
        self.status
    }

    /// Borrow the outcome without cloning or moving its payloads. Panicking
    /// inspection becomes a defect and leaves the canonical outcome intact.
    ///
    /// # Type parameters
    /// - `B`: Transformed value type.
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `inspect` (`impl FnOnce(&Exit<A, E>) -> B`): The inspect supplied to this operation.
    ///
    /// # Returns
    /// Type: `Result<B, Defect>`.
    ///
    /// # Errors
    ///
    /// Returns a defect if the observation payload is unavailable or `inspect`
    /// panics. The callback borrows the recorded exit under its outcome gate.
    pub fn with<B>(&self, inspect: impl FnOnce(&Exit<A, E>) -> B) -> Result<B, Defect> {
        match &self.outcome {
            SharedOutcome::Ordinary(outcome) => {
                let outcome = outcome
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                catch_unwind(AssertUnwindSafe(|| inspect(&outcome))).map_err(Defect::from_panic)
            }
            SharedOutcome::Framed(outcome) => {
                let outcome = outcome.value().lock();
                let outcome = outcome
                    .as_ref()
                    .ok_or_else(|| Defect::from(LibraryDefect::FiberOutcomeConsumed))?;
                catch_unwind(AssertUnwindSafe(|| inspect(outcome))).map_err(Defect::from_panic)
            }
        }
    }

    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    ///
    /// # Returns
    /// Type: `Result<Exit<A, E>, Self>`.
    pub(crate) fn into_owned(self) -> Result<Exit<A, E>, Self> {
        self.take_owned().map(|(value, _frame)| value)
    }

    /// Extract the exit when ownership is unique, retaining any backing frame for deferred release.
    fn take_owned(self) -> Result<OwnedOutcomeWithFrame<A, E>, Self> {
        match self.outcome {
            SharedOutcome::Ordinary(outcome) => Arc::try_unwrap(outcome)
                .map(|outcome| {
                    (
                        outcome
                            .into_inner()
                            .unwrap_or_else(std::sync::PoisonError::into_inner),
                        None,
                    )
                })
                .map_err(|outcome| Self {
                    outcome: SharedOutcome::Ordinary(outcome),
                    status: self.status,
                }),
            SharedOutcome::Framed(outcome) if outcome.is_unique() => {
                match outcome.value().with(Option::take) {
                    Some(value) => Ok((value, Some(outcome))),
                    None => Err(Self {
                        outcome: SharedOutcome::Framed(outcome),
                        status: self.status,
                    }),
                }
            }
            SharedOutcome::Framed(outcome) => Err(Self {
                outcome: SharedOutcome::Framed(outcome),
                status: self.status,
            }),
        }
    }
}

/// A child owned by its scope and driven by the task provider selected in R.
///
/// Owned observations transfer the outcome once, without Clone/Sync bounds on
/// A or E. Shared observations are repeatable and retain the same payloads.
/// Owned transfer after sharing succeeds only when all shared handles are gone.
/// Cloning a Fiber or `SharedExit` clones Arc ownership, never result/error data.
///
/// # Type parameters
/// - `A`: Application value type. Bound or type: `Send + 'static`.
/// - `E`: Domain-error type. Bound or type: `Send + 'static`.
pub struct Fiber<A: Send + 'static, E: Send + 'static> {
    /// Handle retaining the child's shared fiber state.
    inner: FiberOwner<A, E>,
}

/// Prepared slot storing the complete fiber state.
type FiberSlot<A, E> = InitializedSharedSlot<'static, Inner<A, E>>;

/// Reference to fiber metadata with ordinary, prepared, or framed backing.
enum FiberOwner<A: Send + 'static, E: Send + 'static> {
    /// Fiber state retained through ordinary shared ownership.
    Ordinary(
        /// Reference-counted ordinary metadata.
        Arc<Inner<A, E>>,
    ),
    /// Fiber state retained in a prepared slot.
    Prepared(
        /// Prepared slot holding the shared metadata.
        FiberSlot<A, E>,
    ),
    /// Fiber state retained in a caller-owned frame.
    Framed(
        /// Shared regional frame holding the metadata.
        SharedFrameValue<Inner<A, E>>,
    ),
}

impl<A: Send + 'static, E: Send + 'static> FiberOwner<A, E> {
    /// Retain access to the same fiber, reporting regional reference capacity refusal.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        match self {
            Self::Ordinary(inner) => Ok(Self::Ordinary(Arc::clone(inner))),
            Self::Framed(inner) => Ok(Self::Framed(inner.try_clone()?)),
            Self::Prepared(inner) => Ok(Self::Prepared(inner.try_clone()?)),
        }
    }
}

impl<A: Send + 'static, E: Send + 'static> std::ops::Deref for FiberOwner<A, E> {
    /// Fiber metadata accessible through each of the backing forms.
    type Target = Inner<A, E>;

    /// Borrow the fiber metadata from the corresponding backing.
    fn deref(&self) -> &Self::Target {
        match self {
            Self::Ordinary(inner) => inner,
            Self::Framed(inner) => inner.value(),
            Self::Prepared(inner) => inner,
        }
    }
}

impl<A: Send + 'static, E: Send + 'static> Fiber<A, E> {
    /// Retain the same child without cloning its result or error.
    ///
    /// # Errors
    ///
    /// Returns a memory refusal if regional ownership cannot be retained.
    /// The original handle and its recorded value remain unchanged.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            inner: self.inner.try_clone()?,
        })
    }
}

#[derive(Clone, Copy)]
/// Variants of observation mode used by fiber.
enum ObservationMode {
    /// Observe a child while respecting cancellation of the waiting caller.
    Await,
    /// Request child cancellation before observing the outcome.
    Interrupt,
    /// Observe as the cleanup owner, waiting for the child to settle.
    Owner,
}

#[derive(Clone, Copy)]
/// Variants of ownership used by fiber.
enum Ownership {
    /// Request transfer of the complete exit.
    Owned,
    /// Request a shared handle to the complete exit.
    Shared,
}

/// Variants of observed used by fiber.
///
/// # Type parameters
/// - `A`: Application value type. Bound or type: `Send + 'static`.
/// - `E`: Domain-error type. Bound or type: `Send + 'static`.
enum Observed<A: Send + 'static, E: Send + 'static> {
    /// Observation transferred the complete exit to the caller.
    Owned(
        /// Complete exit removed from fiber state.
        Exit<A, E>,
    ),
    /// Observation retained a shared handle without transferring the payload.
    Shared(
        /// Shareable exit handle retained for the observer.
        SharedExit<A, E>,
    ),
}

/// Variants of cleanup used by fiber.
///
/// # Type parameters
/// - `A`: Application value type. Bound or type: `Send + 'static`.
/// - `E`: Domain-error type. Bound or type: `Send + 'static`.
enum Cleanup<A: Send + 'static, E: Send + 'static> {
    /// An observer already handled the child outcome.
    Observed,
    /// Cleanup owns an unobserved terminal outcome.
    Outcome(
        /// Complete exit to interpret as a cleanup result.
        Exit<A, E>,
    ),
    /// The driver was lost, with reporting determined by whether it accepted or ran the task.
    Loss {
        /// Defect recorded by the lost driver.
        defect: Defect,
        /// Whether scope cleanup should surface the loss.
        report: bool,
    },
}

impl<A: Send + 'static, E: Send + 'static> Fiber<A, E> {
    ///
    /// # Parameters
    /// - `cancellation` (`Cancellation`): The cancellation token for this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    fn new(cancellation: Cancellation) -> Self {
        Self {
            inner: FiberOwner::Ordinary(Arc::new(Self::initialize(cancellation, None))),
        }
    }

    /// Initialize pending fiber metadata around the supplied child cancellation and observer storage.
    const fn initialize(
        cancellation: Cancellation,
        prepared_observers: Option<PreparedObservers<E>>,
    ) -> Inner<A, E> {
        Inner {
            cancellation,
            state: MetadataLock::new(State {
                admission: Admission::Submitting,
                started: false,
                completion: Completion::Pending,
                status: None,
                join_interest: JoinInterest::Unregistered,
                observed: false,
                protected: false,
                origin: None,
                retirement: None,
            }),
            changed: Event::new(),
            framed_changed: FramedNotification::new(),
            prepared_observers,
            prepared_outcome: MetadataLock::new(None),
            framed_observers: None,
            join_waker: futures_util::task::AtomicWaker::new(),
            cleanup_waker: futures_util::task::AtomicWaker::new(),
            produced: MetadataLock::new(None),
        }
    }

    /// Return a stable identity for matching this fiber to its scope retirement registration.
    fn retirement_tag(&self) -> usize {
        (&raw const *self.inner).addr()
    }

    ///
    /// # Returns
    /// Type: `()`.
    fn started(&self) {
        self.inner.state.lock().started = true;
    }

    ///
    /// # Parameters
    /// - `admission` (`Admission`): The admission supplied to this operation.
    ///
    /// # Returns
    /// Type: `()`.
    fn admitted(&self, admission: Admission) {
        // A provider may complete synchronously before spawn returns. Either
        // this transition or publication takes the one weak retirement hook.
        let (retirement, completed) = {
            let mut state = self.inner.state.lock();
            state.admission = admission;
            (self.take_retirement(&mut state), state.status.is_some())
        };
        if let Some(retirement) = retirement {
            retirement.retire();
        }
        if completed {
            self.inner.framed_changed.notify_all();
        }
        if self.inner.changed.total_listeners() != 0 {
            // Admission is committed; observer failure cannot replace it or
            // prevent the independent join and cleanup notifications.
            notify_committed_observers(|| notify_all(&self.inner.changed));
        }
        if completed && let Some(observers) = &self.inner.prepared_observers {
            notify_committed_observers(|| observers.event.notify_all());
        }
        crate::defect::wake_observer(&self.inner.join_waker);
        crate::defect::wake_observer(&self.inner.cleanup_waker);
    }

    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `completion` (`Completion<A, E>`): The completion supplied to this operation.
    /// - `protected` (`bool`): The protected supplied to this operation.
    ///
    /// # Returns
    /// Type: `()`.
    fn publish(&self, completion: Completion<A, E>, protected: bool) {
        let retirement = {
            let mut state = self.inner.state.lock();
            if !matches!(state.completion, Completion::Pending) {
                return;
            }
            state.status = match &completion {
                Completion::Ready(outcome) => Some(FiberStatus::of(outcome)),
                Completion::Lost(_) => Some(FiberStatus::Defected),
                Completion::Shared(shared) => Some(shared.status()),
                Completion::Pending | Completion::Consumed => None,
            };
            state.protected = protected;
            state.origin = match &completion {
                Completion::Ready(_) | Completion::Shared(_) => Some(JoinedOrigin::Program),
                Completion::Lost(_) => Some(JoinedOrigin::DriverLost),
                Completion::Pending | Completion::Consumed => None,
            };
            state.completion = completion;
            if matches!(
                state.join_interest,
                JoinInterest::Waiting | JoinInterest::Ordered(_)
            ) {
                state.join_interest =
                    JoinInterest::Ordered(JOIN_ORDER.fetch_add(1, Ordering::Relaxed));
            }
            self.take_retirement(&mut state)
        };
        if let Some(retirement) = retirement {
            retirement.retire();
        }
        self.inner.framed_changed.notify_all();
        if self.inner.changed.total_listeners() != 0 {
            // The terminal outcome remains observable after external wake failure.
            notify_committed_observers(|| notify_all(&self.inner.changed));
        }
        crate::defect::wake_observer(&self.inner.join_waker);
        if let Some(observers) = &self.inner.prepared_observers {
            notify_committed_observers(|| observers.event.notify_all());
        }
        crate::defect::wake_observer(&self.inner.cleanup_waker);
    }

    /// Commit the staged outcome after scheduler completion or publish the returned loss.
    fn publish_task_completion(self, event: PreparedTaskCompletion) {
        let produced = self.inner.produced.with(Option::take);
        match event {
            PreparedTaskCompletion::Ready => {
                let Produced { outcome, protected } = produced.unwrap_or_else(|| Produced {
                    outcome: Exit::Die(Defect::from(LibraryDefect::MissingInterpreterOutcome)),
                    protected: false,
                });
                self.publish(Completion::Ready(outcome), protected);
            }
            PreparedTaskCompletion::Lost(defect) => {
                self.publish(Completion::Lost(defect), false);
                drop(produced);
            }
        }
    }

    /// Take the scope retirement handle when the admission and outcome make cleanup redundant.
    fn take_retirement(&self, state: &mut State<A, E>) -> Option<crate::scope::UnitRetirement<E>> {
        let status = state.status?;
        let accepted = state.admission == Admission::Accepted;
        let succeeded = accepted && status == FiberStatus::Succeeded;
        let prepared_settled = self.inner.prepared_observers.is_some()
            && (accepted && (state.observed || status == FiberStatus::Interrupted)
                || matches!(state.admission, Admission::Rejected | Admission::Panicked)
                    && !state.started
                    && matches!(state.origin, Some(JoinedOrigin::DriverLost)));
        if succeeded || prepared_settled {
            state.retirement.take()
        } else {
            None
        }
    }

    /// Await classification without marking an error observed.
    ///
    /// # Type parameters
    /// - `A`: Application value type. Bound: `Send + 'static`.
    /// - `E`: Domain-error type. Bound: `Send + 'static`.
    ///
    /// # Returns
    /// A prepared fiber reports listener capacity refusal through its error
    /// channel. An already published status needs no listener.
    ///
    /// # Errors
    ///
    /// Returns the mapped observer-admission error if waiting cannot reserve
    /// the selected observation controls.
    pub async fn settled(&self) -> Result<FiberStatus, E> {
        loop {
            if let Some(status) = self.settled_status() {
                return Ok(status);
            }
            if let Some(listener) = self.listen() {
                let listener = listener?;
                if self.settled_status().is_none() {
                    listener.wait().await;
                }
            } else {
                event_listener::listener!(self.inner.changed => listener);
                if self.settled_status().is_none() {
                    listener.await;
                }
            }
        }
    }

    /// Use the fiber's configured capacity mapper, falling back to a defect for ordinary storage.
    fn observation_capacity_error(&self, error: MemoryError) -> ObservationError<E> {
        self.inner.framed_observers.as_ref().map_or_else(
            || {
                self.inner.prepared_observers.as_ref().map_or_else(
                    || ObservationError::Defect(Defect::from(error)),
                    |observers| ObservationError::Capacity((observers.on_capacity)(error)),
                )
            },
            |observers| ObservationError::Capacity((observers.on_capacity)(error)),
        )
    }

    /// Register a regional listener when configured, reporting any storage refusal.
    fn listen(&self) -> Option<Result<FiberListener<'_>, E>> {
        if let Some(observers) = &self.inner.framed_observers {
            return Some(
                FramedRegistration::reserve(&observers.frames)
                    .map(|reservation| {
                        FiberListener::Framed(self.inner.framed_changed.listen(reservation))
                    })
                    .map_err(observers.on_capacity),
            );
        }
        self.inner.prepared_observers.as_ref().map(|observers| {
            observers
                .event
                .listen()
                .map(FiberListener::Prepared)
                .map_err(|error| (observers.on_capacity)(error))
        })
    }

    /// Register before checking readiness, then wait for notification or caller cancellation.
    async fn wait_for_change(
        &self,
        ready: impl FnOnce() -> bool,
        cancellation: Option<&Cancellation>,
    ) -> Result<(), ObservationError<E>> {
        if let Some(listener) = self.listen() {
            let listener = listener.map_err(ObservationError::Capacity)?;
            if !ready() {
                wait_for_notification(listener.wait(), cancellation)
                    .await
                    .map_err(|error| self.observation_capacity_error(error))?;
            }
        } else {
            event_listener::listener!(self.inner.changed => listener);
            if !ready() {
                wait_for_notification(listener, cancellation)
                    .await
                    .map_err(|error| self.observation_capacity_error(error))?;
            }
        }
        Ok(())
    }

    /// Read the terminal classification without consuming the outcome.
    pub(crate) fn settled_status(&self) -> Option<FiberStatus> {
        self.inner.state.lock().status
    }

    /// Register the owned batch join and return the publication order if the
    /// outcome is observable. Registration precedes the state check.
    pub(crate) fn join_ready(&self, waker: &Waker) -> Option<JoinPublication> {
        self.inner.join_waker.register(waker);
        let mut state = self.inner.state.lock();
        if state.admission != Admission::Submitting && state.status.is_some() {
            return Some(match state.join_interest {
                JoinInterest::Ordered(order) => JoinPublication::Published(order),
                JoinInterest::Unregistered | JoinInterest::Waiting => JoinPublication::AlreadyReady,
            });
        }
        if matches!(state.join_interest, JoinInterest::Unregistered) {
            state.join_interest = JoinInterest::Waiting;
        }
        None
    }

    /// Take and retire the registered batch-join waker.
    pub(crate) fn clear_join_waker(&self) {
        crate::defect::drop_observer_waker(self.inner.join_waker.take());
    }

    // The resolver uses this after its preadmitted observer sees readiness.
    // Inspect only with internal structural access to the retained outcome.
    /// Inspect an already-published exit under the state gate and retire eligible scope cleanup.
    pub(crate) fn observe_ready<T>(
        &self,
        inspect: impl FnOnce(&Exit<A, E>) -> T,
    ) -> Result<Option<T>, Defect> {
        let (observed, retirement) = {
            let mut state = self.inner.state.lock();
            if state.admission == Admission::Submitting {
                return Ok(None);
            }
            let observed = match &state.completion {
                Completion::Pending => return Ok(None),
                Completion::Ready(outcome) => Ok(inspect(outcome)),
                Completion::Lost(defect) => defect
                    .try_clone()
                    .map_err(Defect::from)
                    .map(|defect| inspect(&Exit::Die(defect))),
                Completion::Shared(outcome) => outcome.with(inspect),
                Completion::Consumed => Err(Defect::from(LibraryDefect::FiberOutcomeConsumed)),
            };
            state.observed |= observed.is_ok();
            let retirement = self.take_retirement(&mut state);
            (observed, retirement)
        };
        if let Some(retirement) = retirement {
            retirement.retire();
        }
        observed.map(Some)
    }

    /// # Type parameters
    /// - `A`: Application value type. Bound: `Send + 'static`.
    /// - `E`: Domain-error type. Bound: `Send + 'static`.
    ///
    /// # Returns
    /// Type: `()`.
    pub(crate) fn cancel(&self) {
        let _ = self.inner.cancellation.request();
    }

    /// A parallel operation owns every branch and joins even after cancellation.
    /// Payloads move once; no observer or extra shared-data allocation is needed.
    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    ///
    /// # Returns
    /// Type: `Joined<A, E>`.
    pub(crate) async fn take_owned(&self) -> Joined<A, E> {
        let outcome = match self
            .observe(
                &self.inner.cancellation,
                ObservationMode::Owner,
                Ownership::Owned,
                None,
            )
            .await
        {
            Ok(Some(Observed::Owned(outcome))) => outcome,
            Ok(Some(Observed::Shared(_)) | None) => {
                Exit::Die(Defect::from(LibraryDefect::FiberObservationOwnership))
            }
            Err(error) => {
                return Joined {
                    outcome: error.into_exit(),
                    protected: false,
                    origin: JoinedOrigin::ObservationFailed,
                };
            }
        };
        let state = self.inner.state.lock();
        Joined {
            outcome,
            protected: state.protected,
            origin: state.origin.unwrap_or(JoinedOrigin::ObservationFailed),
        }
    }

    /// Transfer the complete child outcome once. Cancellation leaves the child
    /// unobserved; its scope continues to own it and retains its failures.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    ///
    /// # Returns
    /// Type: `Effect<Exit<A, E>, E, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn await_exit<R: Send + Sync + 'static>(&self) -> Effect<Exit<A, E>, E, R> {
        self.owned_observation(ObservationMode::Await)
    }

    /// Transfer the child outcome directly into the caller's E channel once.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    ///
    /// # Returns
    /// Type: `Effect<A, E, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn join<R: Send + Sync + 'static>(&self) -> Effect<A, E, R> {
        self.observation(
            ObservationMode::Await,
            Ownership::Owned,
            |observed| match observed {
                Observed::Owned(outcome) => outcome,
                Observed::Shared(_) => {
                    Exit::Die(Defect::from(LibraryDefect::FiberObservationOwnership))
                }
            },
        )
    }

    /// Request interruption, then join even if the caller is cancelled while
    /// waiting. A cancelled caller leaves the joined outcome unobserved.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    ///
    /// # Returns
    /// Type: `Effect<Exit<A, E>, E, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn interrupt<R: Send + Sync + 'static>(&self) -> Effect<Exit<A, E>, E, R> {
        self.owned_observation(ObservationMode::Interrupt)
    }

    /// Repeatable shared observation. A and E are retained without cloning.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    ///
    /// # Returns
    /// Type: `Effect<SharedExit<A, E>, E, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn await_exit_shared<R: Send + Sync + 'static>(&self) -> Effect<SharedExit<A, E>, E, R> {
        self.shared_observation(ObservationMode::Await)
    }

    /// Repeatable cancel-and-join with shared ownership of the same outcome.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    ///
    /// # Returns
    /// Type: `Effect<SharedExit<A, E>, E, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn interrupt_shared<R: Send + Sync + 'static>(&self) -> Effect<SharedExit<A, E>, E, R> {
        self.shared_observation(ObservationMode::Interrupt)
    }

    ///
    /// # Type parameters
    /// - `R`: Bounds: `Send + Sync + 'static`.
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `mode` (`ObservationMode`): Selected behavior for this operation.
    ///
    /// # Returns
    /// Type: `Effect<Exit<A, E>, E, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    fn owned_observation<R: Send + Sync + 'static>(
        &self,
        mode: ObservationMode,
    ) -> Effect<Exit<A, E>, E, R> {
        self.observation(mode, Ownership::Owned, |observed| match observed {
            Observed::Owned(outcome) => Exit::Success(outcome),
            Observed::Shared(_) => {
                Exit::Die(Defect::from(LibraryDefect::FiberObservationOwnership))
            }
        })
    }

    ///
    /// # Type parameters
    /// - `R`: Bounds: `Send + Sync + 'static`.
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `mode` (`ObservationMode`): Selected behavior for this operation.
    ///
    /// # Returns
    /// Type: `Effect<SharedExit<A, E>, E, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    fn shared_observation<R: Send + Sync + 'static>(
        &self,
        mode: ObservationMode,
    ) -> Effect<SharedExit<A, E>, E, R> {
        self.observation(mode, Ownership::Shared, |observed| match observed {
            Observed::Shared(outcome) => Exit::Success(outcome),
            Observed::Owned(_) => Exit::Die(Defect::from(LibraryDefect::FiberObservationOwnership)),
        })
    }

    /// Construct an effect that retains the fiber and projects a requested observation.
    fn observation<B, R>(
        &self,
        mode: ObservationMode,
        ownership: Ownership,
        project: fn(Observed<A, E>) -> Exit<B, E>,
    ) -> Effect<B, E, R>
    where
        B: Send + 'static,
        R: Send + Sync + 'static,
    {
        let fiber = match self.try_clone() {
            Ok(fiber) => fiber,
            Err(error) => {
                return crate::effect! { from_exit_once; exit: self.observation_capacity_error(error).into_exit(), };
            }
        };
        let on_capacity = self
            .inner
            .framed_observers
            .as_ref()
            .map(|observers| observers.on_capacity);
        let invoke = move |_: Arc<R>, context: Context, finish| {
            let reservation = context.frames().map(FutureReservation::reserve).transpose();
            let retained = match fiber.try_clone() {
                Ok(retained) => retained,
                Err(error) => {
                    return runtime::finish(
                        finish,
                        fiber.observation_capacity_error(error).into_exit(),
                    );
                }
            };
            let pending = || retained.observe_projected(context, mode, ownership, project);
            match reservation {
                Ok(Some(reservation)) => reservation.start(pending, finish),
                Ok(None) if on_capacity.is_none() => {
                    let pending = pending();
                    Step::suspended(Box::pin(
                        async move { runtime::finish(finish, pending.await) },
                    ))
                }
                Ok(None) => runtime::finish(
                    finish,
                    runtime::frame_capacity_failure(
                        on_capacity,
                        MemoryError::MissingRuntimeStorage,
                    ),
                ),
                Err(error) => {
                    runtime::finish(finish, runtime::frame_capacity_failure(on_capacity, error))
                }
            }
        };
        if let Some(observers) = &self.inner.framed_observers {
            let on_capacity = observers.on_capacity;
            let storage = match crate::effect! { construction; pool: &observers.frames, on_capacity: on_capacity, }
            {
                Ok(storage) => storage,
                Err(error) => return Effect::capacity_refused(error, on_capacity),
            };
            Effect::new_in(&storage, invoke)
        } else {
            Effect::new(invoke)
        }
    }

    /// Request cancellation for interrupt mode, then project the observed result.
    async fn observe_projected<B>(
        self,
        context: Context,
        mode: ObservationMode,
        ownership: Ownership,
        project: fn(Observed<A, E>) -> Exit<B, E>,
    ) -> Exit<B, E> {
        if matches!(mode, ObservationMode::Interrupt) {
            self.cancel();
        }
        match self
            .observe(&context.cancellation, mode, ownership, context.frames())
            .await
        {
            Ok(Some(observed)) => project(observed),
            Ok(None) => Exit::Interrupted,
            Err(error) => error.into_exit(),
        }
    }

    /// Attempt exclusive extraction and restore the shared completion when other owners remain.
    fn take_observed_shared(
        state: &mut State<A, E>,
        shared: SharedExit<A, E>,
        released_frame: &mut ReleasedOutcomeFrame<A, E>,
    ) -> Result<Observed<A, E>, Defect> {
        match shared.take_owned() {
            Ok((outcome, frame)) => {
                // Return backing only after the caller releases the state gate.
                *released_frame = frame;
                Ok(Observed::Owned(outcome))
            }
            Err(shared) => {
                state.completion = Completion::Shared(shared);
                Err(Defect::from(LibraryDefect::FiberOutcomeShared))
            }
        }
    }

    /// Check whether completion or cancellation allows the requested observation to proceed.
    fn observation_ready(&self, cancellation: &Cancellation, mode: ObservationMode) -> bool {
        let state = self.inner.state.lock();
        (state.admission != Admission::Submitting
            && !matches!(state.completion, Completion::Pending))
            || (cancellation.is_requested()
                && (matches!(mode, ObservationMode::Await)
                    || (matches!(mode, ObservationMode::Interrupt) && state.status.is_some())))
    }

    /// Reserve storage only when a newly shared ready or lost outcome needs backing.
    fn reserve_observation_frame(
        &self,
        completion: &Completion<A, E>,
        ownership: Ownership,
    ) -> Result<ObservationFrame<A, E>, MemoryError> {
        match (completion, ownership, &self.inner.framed_observers) {
            (Completion::Ready(_) | Completion::Lost(_), Ownership::Shared, Some(observers)) => {
                observers.frames.reserve::<FramedOutcome<A, E>>().map(Some)
            }
            (Completion::Ready(_) | Completion::Lost(_), Ownership::Shared, None) => {
                Ok(self.inner.prepared_outcome.with(Option::take))
            }
            _ => Ok(None),
        }
    }

    /// Retain a shared exit for the observer and restore the original in fiber state.
    fn retain_observed_shared(
        state: &mut State<A, E>,
        shared: SharedExit<A, E>,
    ) -> Result<Observed<A, E>, MemoryError> {
        let observed = shared.try_clone();
        state.completion = Completion::Shared(shared);
        observed.map(Observed::Shared)
    }

    /// Wait for readiness using the observing run's frames when the fiber lacks its own storage.
    async fn wait_for_observation(
        &self,
        ready: impl Fn() -> bool,
        interruptible: Option<&Cancellation>,
        frames: Option<&FramePool<'static>>,
    ) -> Result<(), ObservationError<E>> {
        let uses_fiber_storage =
            self.inner.framed_observers.is_some() || self.inner.prepared_observers.is_some();
        if let Some(frames) = frames.filter(|_| !uses_fiber_storage) {
            let storage_refused =
                |_| ObservationError::Defect(LibraryDefect::RuntimeStorageRefused.into());
            let registration = match FramedRegistration::reserve(frames) {
                Ok(registration) => registration,
                Err(_) if ready() => return Ok(()),
                Err(error) => return Err(storage_refused(error)),
            };
            let listener = FiberListener::Framed(self.inner.framed_changed.listen(registration));
            if !ready() {
                if let Some(cancellation) = interruptible {
                    let waiter = match cancellation.reserve_prepared_wait_owned() {
                        Ok(waiter) => waiter,
                        Err(_) if ready() => return Ok(()),
                        Err(error) => return Err(storage_refused(error)),
                    };
                    let _ = select(pin!(listener.wait()), pin!(waiter.wait())).await;
                } else {
                    listener.wait().await;
                }
            }
        } else {
            self.wait_for_change(ready, interruptible).await?;
        }
        Ok(())
    }

    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `cancellation` (`Cancellation`): The cancellation token for this operation.
    /// - `mode` (`ObservationMode`): Selected behavior for this operation.
    /// - `ownership` (`Ownership`): The ownership supplied to this operation.
    ///
    /// # Returns
    /// Type: `Result<Option<Observed<A, E>>, ObservationError<E>>`.
    async fn observe(
        &self,
        cancellation: &Cancellation,
        mode: ObservationMode,
        ownership: Ownership,
        frames: Option<&FramePool<'static>>,
    ) -> Result<Option<Observed<A, E>>, ObservationError<E>> {
        loop {
            let mut released_frame = None;
            let mut unused_frame = None;
            let (available, retirement) = {
                let mut state = self.inner.state.lock();
                // Interrupt waits through settlement, then checks the caller's
                // token before marking observation, like the source's observe.
                if cancellation.is_requested()
                    && (matches!(mode, ObservationMode::Await)
                        || (matches!(mode, ObservationMode::Interrupt) && state.status.is_some()))
                {
                    return Ok(None);
                }
                if state.admission == Admission::Submitting
                    || matches!(state.completion, Completion::Pending)
                {
                    (None, None)
                } else {
                    let frame = match self.reserve_observation_frame(&state.completion, ownership) {
                        Ok(frame) => frame,
                        Err(error) => {
                            drop(state);
                            return Err(self.observation_capacity_error(error));
                        }
                    };
                    let share = |outcome| match frame {
                        Some(frame) => SharedExit::from_frame(outcome, frame),
                        None => SharedExit::new(outcome),
                    };
                    let completion = std::mem::replace(&mut state.completion, Completion::Consumed);
                    let result = match (completion, ownership) {
                        (Completion::Ready(outcome), Ownership::Owned) => {
                            unused_frame = self.inner.prepared_outcome.with(Option::take);
                            Ok(Observed::Owned(outcome))
                        }
                        (Completion::Lost(defect), Ownership::Owned) => {
                            unused_frame = self.inner.prepared_outcome.with(Option::take);
                            Ok(Observed::Owned(Exit::Die(defect)))
                        }
                        (Completion::Ready(outcome), Ownership::Shared) => {
                            let shared = share(outcome);
                            match Self::retain_observed_shared(&mut state, shared) {
                                Ok(observed) => Ok(observed),
                                Err(error) => {
                                    drop(state);
                                    return Err(self.observation_capacity_error(error));
                                }
                            }
                        }
                        (Completion::Lost(defect), Ownership::Shared) => {
                            let shared = share(Exit::Die(defect));
                            match Self::retain_observed_shared(&mut state, shared) {
                                Ok(observed) => Ok(observed),
                                Err(error) => {
                                    drop(state);
                                    return Err(self.observation_capacity_error(error));
                                }
                            }
                        }
                        (Completion::Shared(shared), Ownership::Shared) => {
                            match Self::retain_observed_shared(&mut state, shared) {
                                Ok(observed) => Ok(observed),
                                Err(error) => {
                                    drop(state);
                                    return Err(self.observation_capacity_error(error));
                                }
                            }
                        }
                        (Completion::Shared(shared), Ownership::Owned) => {
                            Self::take_observed_shared(&mut state, shared, &mut released_frame)
                        }
                        (Completion::Consumed, Ownership::Owned | Ownership::Shared) => {
                            Err(Defect::from(LibraryDefect::FiberOutcomeConsumed))
                        }
                        (Completion::Pending, Ownership::Owned | Ownership::Shared) => {
                            state.completion = Completion::Pending;
                            Err(Defect::from(LibraryDefect::FiberObservationOwnership))
                        }
                    };
                    state.observed |= result.is_ok();
                    let retirement = self.take_retirement(&mut state);
                    (Some(result), retirement)
                }
            };
            let mut failures = crate::defect::CleanupUnwinds::new();
            failures.capture(|| drop(released_frame));
            failures.capture(|| drop(unused_frame));
            if let Some(retirement) = retirement {
                failures.capture(|| retirement.retire());
            }
            failures.finish();
            if let Some(result) = available {
                return result.map(Some).map_err(ObservationError::Defect);
            }
            let ready = || self.observation_ready(cancellation, mode);
            let interruptible = matches!(mode, ObservationMode::Await).then_some(cancellation);
            self.wait_for_observation(ready, interruptible, frames)
                .await?;
        }
    }

    ///
    /// # Type parameters
    /// - `E`: Domain-error type.
    ///
    /// # Returns
    /// Type: `Exit<(), E>`.
    /// Returns `Exit<(), E>`.
    async fn cleanup(&self) -> Exit<(), E> {
        let _ = self.inner.cancellation.request();
        if let Some(outcome) = self.cleanup_ready() {
            return outcome;
        }
        // The scope owns the sole cleanup observer. Recheck after registering
        // in case admission or completion changed between the two reads.
        let wake = std::mem::DropGuard::new(&self.inner.cleanup_waker, |wake| {
            crate::defect::drop_observer_waker(wake.take());
        });
        poll_fn(|context| {
            wake.register(context.waker());
            self.cleanup_ready().map_or(Poll::Pending, Poll::Ready)
        })
        .await
    }

    /// Consume an eligible unobserved exit and translate it into a scope cleanup result.
    fn cleanup_ready(&self) -> Option<Exit<(), E>> {
        let completed = {
            let mut state = self.inner.state.lock();
            if state.admission == Admission::Submitting || state.status.is_none() {
                None
            } else if state.observed {
                Some(Cleanup::Observed)
            } else {
                match std::mem::replace(&mut state.completion, Completion::Consumed) {
                    Completion::Ready(outcome) => Some(Cleanup::Outcome(outcome)),
                    Completion::Lost(defect) => Some(Cleanup::Loss {
                        defect,
                        report: state.admission == Admission::Accepted || state.started,
                    }),
                    Completion::Consumed | Completion::Shared(_) => Some(Cleanup::Observed),
                    Completion::Pending => {
                        state.completion = Completion::Pending;
                        None
                    }
                }
            }
        };
        let completed = completed?;
        if matches!(&completed, Cleanup::Outcome(_) | Cleanup::Loss { .. }) {
            drop(self.inner.prepared_outcome.with(Option::take));
        }
        self.inner.cancellation.unlink();
        Some(match completed {
            Cleanup::Outcome(Exit::Success(value)) => {
                match catch_unwind(AssertUnwindSafe(|| drop(value))) {
                    Ok(()) => Exit::Success(()),
                    Err(panic) => Exit::Die(Defect::from_panic(panic)),
                }
            }
            Cleanup::Observed | Cleanup::Outcome(Exit::Interrupted) => Exit::Success(()),
            Cleanup::Outcome(failure) => match failure.into_failure() {
                Ok(_) => Exit::Success(()),
                Err(failure) => failure,
            },
            Cleanup::Loss { defect, report } => {
                if report {
                    Exit::Die(defect)
                } else {
                    Exit::Success(())
                }
            }
        })
    }
}

impl<E: Send + 'static> Scope<E> {
    /// Start a prepared unit child and return its admission exit.
    pub(crate) fn start_prepared_fork<R, F>(
        &self,
        env: &Arc<R>,
        parent: &Context,
        dispatch: PreparedForkDispatch<E>,
        work: impl FnOnce(Arc<R>, Context) -> F,
    ) -> Exit<Fiber<(), E>, E>
    where
        R: HasTaskSpawner + Send + Sync + 'static,
        F: Future<Output = Exit<(), E>> + Send + 'static,
    {
        let PreparedForkDispatch {
            mut fork,
            observers,
            permits: (scope_owner, task_owner),
        } = dispatch;
        let Some(task) = fork.task.take() else {
            return Exit::Die(Defect::from(LibraryDefect::PreparedConstructionUnbound));
        };
        // The preceding protected fork used an independent cancellation
        // source. The reserved child has that same ancestry, plus a typed
        // fiber origin carrying the caller's trace and instrumentation.
        let on_capacity = Arc::clone(&observers.on_capacity);
        let (context, task) = match task.prepare_start(parent) {
            Ok(prepared) => prepared,
            Err(error) => return Exit::Fail(on_capacity(error)),
        };
        let cancellation = match context.cancellation.try_clone() {
            Ok(cancellation) => cancellation,
            Err(error) => return Exit::Fail(on_capacity(error)),
        };
        let (fiber, finalizer) = match fork.initialize(self, cancellation, observers, scope_owner) {
            Ok(admitted) => admitted,
            Err(error) => return Exit::Fail(on_capacity(error)),
        };
        let (task_fiber, notice_fiber) =
            match (|| Ok::<_, MemoryError>((fiber.try_clone()?, fiber.try_clone()?)))() {
                Ok(retained) => retained,
                Err(error) => return Exit::Fail(on_capacity(error)),
            };
        let work_context = match context.try_capture() {
            Ok(context) => context,
            Err(error) => return Exit::Fail(on_capacity(error)),
        };
        if let Err(finalizer) = self.try_register(finalizer) {
            return rejected_fork(&fiber, finalizer);
        }
        let future = work(Arc::clone(env), work_context);
        let scheduled = match task.schedule(future, context, task_fiber, notice_fiber, task_owner) {
            Ok(scheduled) => scheduled,
            Err(error) => {
                if let Err(payload) = catch_unwind(AssertUnwindSafe(|| {
                    fiber.publish(Completion::Lost(error.into()), false);
                })) {
                    crate::defect::retire_panic_payload(payload);
                }
                if let Err(payload) =
                    catch_unwind(AssertUnwindSafe(|| fiber.admitted(Admission::Rejected)))
                {
                    crate::defect::retire_panic_payload(payload);
                }
                return Exit::Fail(on_capacity(error));
            }
        };
        start_scheduled(fiber, env, scheduled)
    }

    /// Register ownership before submitting through the current R. Closing
    /// rejects without accessing the provider. Cleanup cancels and joins every
    /// submitted task, including provider rejection/panic and cancellation races.
    ///
    /// # Type parameters
    /// - `A`: Application value type. Additional bound: `Send + 'static`.
    /// - `R`: Environment type. Additional bound: `HasTaskSpawner + Send + Sync + 'static`.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `program` (`Effect<A, E, R>`): Lazy Effect description executed or transformed here.
    ///
    /// # Returns
    /// Type: `Effect<Fiber<A, E>, E, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn fork<A, R>(&self, program: Effect<A, E, R>) -> Effect<Fiber<A, E>, E, R>
    where
        A: Send + 'static,
        R: HasTaskSpawner + Send + Sync + 'static,
    {
        self.fork_with_child(program, None)
    }

    /// Fork a worker with a child from the run's selected cancellation tree.
    /// Refuse before entering the provider when the selected child or origin cannot be admitted.
    pub fn fork_with_prepared_child<A, R>(
        &self,
        program: Effect<A, E, R>,
        on_capacity: fn(MemoryError) -> E,
    ) -> Effect<Fiber<A, E>, E, R>
    where
        A: Send + 'static,
        R: HasTaskSpawner + Send + Sync + 'static,
    {
        self.fork_with_child(program, Some(on_capacity))
    }

    /// Build a scoped fork using the requested or inherited storage refusal mapper.
    fn fork_with_child<A, R>(
        &self,
        program: Effect<A, E, R>,
        on_capacity: Option<fn(MemoryError) -> E>,
    ) -> Effect<Fiber<A, E>, E, R>
    where
        A: Send + 'static,
        R: HasTaskSpawner + Send + Sync + 'static,
    {
        let child_capacity = on_capacity.or_else(|| self.authority().map(|(_, mapper)| mapper));
        let scope =
            match self.try_clone() {
                Ok(scope) => scope,
                Err(error) => return child_capacity.map_or_else(
                    || {
                        crate::effect_die! { defect: LibraryDefect::RuntimeStorageRefused.into(), }
                    },
                    |mapper| Effect::capacity_refused(error, mapper),
                ),
            };
        let invoke = move |env: Arc<R>, context: Context, finish| {
            let child = match child_capacity {
                Some(on_capacity) => match context.child_with_selected_storage() {
                    Ok(child) => child,
                    Err(error) => {
                        return runtime::finish(
                            finish,
                            runtime::capacity_failure(on_capacity, error),
                        );
                    }
                },
                None => match context.try_child() {
                    Ok(child) => child,
                    Err(error) => {
                        return runtime::finish(
                            finish,
                            runtime::frame_capacity_failure(None, error),
                        );
                    }
                },
            };
            scope.submit(program.clone(), &env, child, finish)
        };
        if let Some((recipes, on_capacity)) = self.authority() {
            let storage = match crate::effect! { construction; pool: recipes, on_capacity: on_capacity, }
            {
                Ok(storage) => storage,
                Err(error) => return Effect::capacity_refused(error, on_capacity),
            };
            Effect::new_in(&storage, invoke)
        } else {
            Effect::new(invoke)
        }
    }

    // Publish the admission outcome in the same transition as provider submission.
    /// Submit a prepared unit child and record its scheduler admission exit.
    pub(crate) fn fork_recording_admission<R>(
        &self,
        program: Effect<(), E, R>,
        env: &Arc<R>,
        context: &Context,
        dispatch: PreparedForkDispatch<E>,
        record: impl FnOnce(Exit<Fiber<(), E>, E>),
    ) where
        R: HasTaskSpawner + Send + Sync + 'static,
    {
        let PreparedForkDispatch {
            fork,
            observers,
            permits: (scope_owner, task_owner),
        } = dispatch;
        let on_capacity = Arc::clone(&observers.on_capacity);
        let admit = || {
            let child = context.try_protected_fork()?;
            let cancellation = child.cancellation.try_clone()?;
            let (fiber, finalizer) = fork.initialize(self, cancellation, observers, scope_owner)?;
            let task = prepare_task(program, env, &child, &fiber, Some(task_owner))?;
            let task_fiber = fiber.try_clone()?;
            let outcome = match self.try_register(finalizer) {
                Ok(()) => {
                    let scheduled = task(task_fiber, Arc::clone(env));
                    start_scheduled(fiber, env, scheduled)
                }
                Err(finalizer) => rejected_fork(&fiber, finalizer),
            };
            Ok::<_, MemoryError>(outcome)
        };
        let outcome = admit().unwrap_or_else(|error| {
            catch_unwind(AssertUnwindSafe(|| Exit::Fail(on_capacity(error))))
                .unwrap_or_else(|panic| Exit::Die(Defect::from_panic(panic)))
        });
        record(outcome);
    }

    /// Fork a unit task whose successful, accepted registration may retire early.
    /// The supplied owner remains in the scope cleanup until it settles or the
    /// accepted task succeeds. Other outcomes retain normal scope reporting.
    /// Ordinary scope checkpoints keep their registration boundary when
    /// a successful child retires.
    pub fn fork_unit_with_owner<R, O>(
        &self,
        program: Effect<(), E, R>,
        owner: O,
    ) -> Effect<Fiber<(), E>, E, R>
    where
        R: HasTaskSpawner + Send + Sync + 'static,
        O: Clone + Send + Sync + 'static,
    {
        self.fork_unit_with_task_guard(program, owner, ())
    }

    /// Retain an additional guard in the scheduled future. The finalizer
    /// retains the diagnostic owner independently of that guard.
    #[doc(hidden)]
    pub fn fork_unit_with_task_guard<R, O, G>(
        &self,
        program: Effect<(), E, R>,
        owner: O,
        guard: G,
    ) -> Effect<Fiber<(), E>, E, R>
    where
        R: HasTaskSpawner + Send + Sync + 'static,
        O: Clone + Send + Sync + 'static,
        G: Clone + Send + Sync + 'static,
    {
        let authority = self.authority();
        let on_capacity = authority.map(|(_, on_capacity)| on_capacity);
        let scope =
            match self.try_clone() {
                Ok(scope) => scope,
                Err(error) => return on_capacity.map_or_else(
                    || {
                        crate::effect_die! { defect: LibraryDefect::RuntimeStorageRefused.into(), }
                    },
                    |mapper| Effect::capacity_refused(error, mapper),
                ),
            };
        let invoke = move |env: Arc<R>, context: Context, finish| {
            let program = program.clone();
            let child = match on_capacity {
                Some(on_capacity) => match context.child_with_selected_storage() {
                    Ok(child) => child,
                    Err(error) => {
                        return runtime::finish(
                            finish,
                            runtime::capacity_failure(on_capacity, error),
                        );
                    }
                },
                None => match context.try_child() {
                    Ok(child) => child,
                    Err(error) => {
                        return runtime::finish(
                            finish,
                            runtime::frame_capacity_failure(None, error),
                        );
                    }
                },
            };
            let finalizer_owner = owner.clone();
            let task_owner = (finalizer_owner.clone(), guard.clone());
            scope.submit_with_owner(
                program,
                &env,
                child,
                finish,
                Some((finalizer_owner, task_owner)),
            )
        };
        if let Some((recipes, on_capacity)) = authority {
            let storage = match crate::effect! { construction; pool: recipes, on_capacity: on_capacity, }
            {
                Ok(storage) => storage,
                Err(error) => return Effect::capacity_refused(error, on_capacity),
            };
            Effect::new_in(&storage, invoke)
        } else {
            Effect::new(invoke)
        }
    }

    /// Already-entered parallel operations finish admission and own joining
    /// regardless of a later parent request. R still supplies the only provider.
    ///
    /// # Type parameters
    /// - `A`: Application value type. Additional bound: `Send + 'static`.
    /// - `R`: Environment type. Additional bound: `HasTaskSpawner + Send + Sync + 'static`.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `program` (`Effect<A, E, R>`): Lazy Effect description executed or transformed here.
    /// - `env` (`&Arc<R>`): The environment supplying this operation's capabilities.
    /// - `context` (`Context`): Execution context carrying cancellation, scope, and trace state.
    /// - `finish` (`Finish<Fiber<A, E>, E>`): Continuation receiving the complete terminal outcome.
    ///
    /// # Returns
    /// Type: `Step`.
    pub(crate) fn start_parallel<A, R>(
        &self,
        program: Effect<A, E, R>,
        env: &Arc<R>,
        context: Context,
        finish: Finish<Fiber<A, E>, E>,
    ) -> Step
    where
        A: Send + 'static,
        R: HasTaskSpawner + Send + Sync + 'static,
    {
        self.submit(program, env, context, finish)
    }

    ///
    /// # Type parameters
    /// - `A`: Successful application-value type. Additional bound: `Send + 'static`.
    /// - `R`: Environment type supplying required capabilities. Additional bound: `HasTaskSpawner + Send + Sync + 'static`.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `program` (`Effect<A, E, R>`): Lazy Effect description executed or transformed here.
    /// - `env` (`&Arc<R>`): The environment supplying this operation's capabilities.
    /// - `child_context` (`Context`): The child context supplied to this operation.
    /// - `finish` (`Finish<Fiber<A, E>, E>`): Continuation receiving the complete terminal outcome.
    ///
    /// # Returns
    /// Type: `Step`.
    /// Returns `Step`.
    fn submit<A, R>(
        &self,
        program: Effect<A, E, R>,
        env: &Arc<R>,
        child_context: Context,
        finish: Finish<Fiber<A, E>, E>,
    ) -> Step
    where
        A: Send + 'static,
        R: HasTaskSpawner + Send + Sync + 'static,
    {
        self.submit_with_owner(program, env, child_context, finish, None::<((), ())>)
    }

    /// Prepare child storage and cleanup before submitting a task with retained owners.
    fn submit_with_owner<A, R, O, T>(
        &self,
        program: Effect<A, E, R>,
        env: &Arc<R>,
        child_context: Context,
        finish: Finish<Fiber<A, E>, E>,
        owners: Option<(O, T)>,
    ) -> Step
    where
        A: Send + 'static,
        R: HasTaskSpawner + Send + Sync + 'static,
        O: Send + 'static,
        T: Send + 'static,
    {
        let (owner, task_owner) = owners.unzip();
        if let Some((_, on_capacity)) = self.authority() {
            let (fiber, cleanup) =
                match Self::reserve_submitted_fiber::<A, O>(&child_context, on_capacity) {
                    Ok(admitted) => admitted,
                    Err(error) => {
                        return runtime::finish(
                            finish,
                            runtime::capacity_failure(on_capacity, error),
                        );
                    }
                };
            let task = match prepare_task(program, env, &child_context, &fiber, task_owner) {
                Ok(task) => task,
                Err(error) => {
                    let mut failures = crate::defect::CleanupUnwinds::new();
                    failures.capture(|| drop(cleanup));
                    failures.capture(|| drop(fiber));
                    failures.finish();
                    return runtime::finish(finish, runtime::capacity_failure(on_capacity, error));
                }
            };
            let retains_owner = owner.is_some();
            let mut finalizer = match cleanup.initialize(&fiber, owner) {
                Ok(finalizer) => finalizer,
                Err(error) => {
                    return runtime::finish(finish, runtime::capacity_failure(on_capacity, error));
                }
            };
            if retains_owner && let Err(error) = self.set_fork_retirement(&fiber, &mut finalizer) {
                return runtime::finish(finish, runtime::capacity_failure(on_capacity, error));
            }
            let submission = ForkSubmission {
                fiber,
                finalizer,
                task,
            };
            return self.submit_registered(submission, env, finish, |_| {});
        }

        let cancellation = match child_context.cancellation.try_clone() {
            Ok(cancellation) => cancellation,
            Err(error) => {
                return runtime::finish(finish, runtime::frame_capacity_failure(None, error));
            }
        };
        let fiber = Fiber::new(cancellation);
        let (cleanup, abandon) =
            match (|| Ok::<_, MemoryError>((fiber.try_clone()?, fiber.try_clone()?)))() {
                Ok(retained) => retained,
                Err(error) => {
                    return runtime::finish(
                        finish,
                        fiber.observation_capacity_error(error).into_exit(),
                    );
                }
            };
        let retains_owner = owner.is_some();
        let mut finalizer = Registered::with_abandon(
            move |finish| {
                Step::suspended(Box::pin(async move {
                    let outcome = cleanup.cleanup().await;
                    drop(owner);
                    runtime::finish(finish, outcome)
                }))
            },
            move || {
                let _ = abandon.inner.cancellation.request();
            },
        );
        if retains_owner && let Err(error) = self.set_fork_retirement(&fiber, &mut finalizer) {
            return runtime::finish(finish, runtime::frame_capacity_failure(None, error));
        }
        let notification = match fiber.try_clone() {
            Ok(retained) => retained,
            Err(error) => {
                return runtime::finish(
                    finish,
                    fiber.observation_capacity_error(error).into_exit(),
                );
            }
        };
        let task = move |fiber, env| {
            ordinary_task(program, env, child_context, fiber, notification, task_owner)
        };
        let submission = ForkSubmission {
            fiber,
            finalizer,
            task,
        };
        self.submit_registered(submission, env, finish, |_| {})
    }

    /// Reserve fiber state and cleanup storage using the child's runtime frame pools.
    fn reserve_submitted_fiber<A: Send + 'static, O: Send + 'static>(
        child_context: &Context,
        on_capacity: fn(MemoryError) -> E,
    ) -> Result<ForkAdmission<A, E, O>, MemoryError> {
        let frames = child_context
            .frames()
            .ok_or(MemoryError::MissingRuntimeStorage)?;
        let prepared = (|| {
            let cleanup_frames = child_context
                .cleanup_frames()
                .ok_or(MemoryError::MissingRuntimeStorage)?;
            Ok::<_, MemoryError>((
                frames.reserve()?,
                frames.try_clone()?,
                child_context.cancellation.try_clone()?,
                prepared::CleanupReservation::reserve(cleanup_frames)?,
            ))
        })();
        let (record, observers, cancellation, cleanup) = prepared?;
        let mut inner = Fiber::initialize(cancellation, None);
        inner.framed_observers = Some(FramedObservers {
            frames: observers,
            on_capacity,
        });
        let fiber = Fiber {
            inner: FiberOwner::Framed(record.initialize_shared(inner)),
        };
        Ok((fiber, cleanup))
    }

    /// Pair the fiber retirement handle and registered finalizer using the same identity.
    fn set_fork_retirement<A: Send + 'static>(
        &self,
        fiber: &Fiber<A, E>,
        finalizer: &mut Registered<E>,
    ) -> Result<(), MemoryError> {
        let tag = fiber.retirement_tag();
        let retirement = self.unit_retirement(tag)?;
        fiber.inner.state.lock().retirement = Some(retirement);
        finalizer.set_retirement_tag(tag);
        Ok(())
    }

    /// Submit the prepared child after registering its scope cleanup and pass along admission.
    fn submit_registered<A, R, T>(
        &self,
        submission: ForkSubmission<A, E, T>,
        env: &Arc<R>,
        finish: Finish<Fiber<A, E>, E>,
        record: impl FnOnce(&Exit<Fiber<A, E>, E>) + Send + 'static,
    ) -> Step
    where
        A: Send + 'static,
        R: HasTaskSpawner + Send + Sync + 'static,
        T: FnOnce(Fiber<A, E>, Arc<R>) -> ScheduledTask,
    {
        let ForkSubmission {
            fiber,
            finalizer,
            task,
        } = submission;
        let task_fiber = match fiber.try_clone() {
            Ok(retained) => retained,
            Err(error) => {
                let outcome = fiber.observation_capacity_error(error).into_exit();
                record(&outcome);
                return runtime::finish(finish, outcome);
            }
        };
        if let Err(finalizer) = self.try_register(finalizer) {
            if matches!(
                &fiber.inner,
                FiberOwner::Framed(_) | FiberOwner::Prepared(_)
            ) {
                let outcome = rejected_fork(&fiber, finalizer);
                record(&outcome);
                return runtime::finish(finish, outcome);
            }
            fiber.admitted(Admission::Rejected);
            fiber.publish(Completion::Ready(Exit::Interrupted), false);
            return finalizer.execute(runtime::continuation(move |cleanup| {
                let outcome = outcome::append_cleanup(
                    Exit::Die(Defect::from(LibraryDefect::ScopeRegistrationClosed)),
                    cleanup,
                );
                record(&outcome);
                runtime::finish(finish, outcome)
            }));
        }
        let task = task(task_fiber, Arc::clone(env));
        let outcome = start_scheduled(fiber, env, task);
        record(&outcome);
        runtime::finish(finish, outcome)
    }
}

/// Settle a rejected fiber and append its cleanup to the scope-registration defect.
fn rejected_fork<A: Send + 'static, E: Send + 'static>(
    fiber: &Fiber<A, E>,
    finalizer: Registered<E>,
) -> Exit<Fiber<A, E>, E> {
    fiber.admitted(Admission::Rejected);
    fiber.publish(Completion::Ready(Exit::Interrupted), false);
    drop(finalizer);
    let cleanup = fiber
        .cleanup_ready()
        .unwrap_or_else(|| Exit::Die(Defect::from(LibraryDefect::MissingInterpreterOutcome)));
    outcome::append_cleanup(
        Exit::Die(Defect::from(LibraryDefect::ScopeRegistrationClosed)),
        cleanup,
    )
}

// The state transition is already published. An external observer's wake panic
// cannot retract it or prevent delivery to independent observer channels.
/// Notify observers after committing state, retiring notification panics without replacing that state.
fn notify_committed_observers(notify: impl FnOnce()) {
    if let Err(payload) = catch_unwind(AssertUnwindSafe(notify)) {
        crate::defect::retire_panic_payload(payload);
    }
}

/// Call the task spawner and record whether admission succeeded, failed, or panicked.
fn start_scheduled<A: Send + 'static, E: Send + 'static, R: HasTaskSpawner>(
    fiber: Fiber<A, E>,
    env: &Arc<R>,
    task: ScheduledTask,
) -> Exit<Fiber<A, E>, E> {
    match catch_unwind(AssertUnwindSafe(|| env.task_spawner().spawn(task))) {
        Ok(Ok(())) => {
            fiber.admitted(Admission::Accepted);
            Exit::Success(fiber)
        }
        Ok(Err(defect)) => {
            fiber.admitted(Admission::Rejected);
            Exit::Die(defect)
        }
        Err(panic) => {
            fiber.admitted(Admission::Panicked);
            Exit::Die(Defect::from_panic(panic))
        }
    }
}

/// Reserve backing for a task factory before handing the child to the scheduler.
fn prepare_task<A, E, R, O>(
    program: Effect<A, E, R>,
    env: &Arc<R>,
    context: &Context,
    fiber: &Fiber<A, E>,
    owner: Option<O>,
) -> Result<impl FnOnce(Fiber<A, E>, Arc<R>) -> ScheduledTask + use<A, E, R, O>, MemoryError>
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    O: Send + 'static,
{
    let frames = context.frames().ok_or(MemoryError::MissingRuntimeStorage)?;
    let result = runtime::PreparedNestedReservation::reserve(frames)?;
    let notice = ReservedOnce::reserve(frames)?;
    let task_fiber = fiber.try_clone()?;
    let task_env = Arc::clone(env);
    let task_context = context.try_capture()?;
    let execution_context = context.try_capture()?;
    let pending = OwnedTaskFuture {
        future: async move {
            task_fiber.started();
            let outcome = runtime::evaluate_context_reserved(&task_context, result, |finish| {
                program.execute(task_env, execution_context, finish)
            })
            .await;
            *task_fiber.inner.produced.lock() = Some(Produced {
                outcome,
                protected: task_context.was_protected(),
            });
        },
        _owner: owner,
    };
    let frame = frames.reserve()?;
    Ok(move |fiber, _env| {
        ScheduledTask::prepared(
            PreparedUnitFuture::initialize(frame, pending),
            notice.initialize(fiber, Fiber::publish_task_completion),
        )
    })
}

/// Build an ordinary scheduled task that stages its exit and retains task ownership.
fn ordinary_task<
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    O: Send + 'static,
>(
    program: Effect<A, E, R>,
    env: Arc<R>,
    child_context: Context,
    completed: Fiber<A, E>,
    notification: Fiber<A, E>,
    task_owner: Option<O>,
) -> ScheduledTask {
    ScheduledTask::new(
        move |settlement| {
            Box::pin(OwnedTaskFuture {
                future: async move {
                    let outcome = runtime::evaluate_context(program, env, &child_context).await;
                    settlement.release();
                    completed.publish(Completion::Ready(outcome), child_context.was_protected());
                },
                _owner: task_owner,
            })
        },
        move |event| match event {
            TaskEvent::Started => notification.started(),
            TaskEvent::Lost(defect) => notification.publish(Completion::Lost(defect), false),
        },
    )
}
