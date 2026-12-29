//! Injectable monotonic clocks and deterministic test time.

use crate::cancellation::OwnedCancellationWait;
use crate::internal::destruction::MetadataLock;
use crate::internal::runtime::{self, Finish, Step};
use crate::internal::runtime_storage::FutureReservation;
use crate::internal::waiting::{Position, Waiting};
use crate::memory::{FramePool, MemoryError, RuntimeFrame, SharedFrameValue};
use crate::{Cancellation, Defect, Effect, Exit, LibraryDefect, effect_fail};
use futures_util::task::AtomicWaker;
use std::alloc::Layout;
use std::future::Future;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::pin::Pin;
use std::sync::{
    Arc, Mutex,
    atomic::{AtomicBool, Ordering},
};
use std::task::{Context, Poll, Waker};
use std::time::Duration;

mod prepared;
pub use prepared::{
    PreparedClockAdvance, PreparedClockCapacity, PreparedClockError, PreparedClockTick,
    PreparedClockWait, PreparedTestClock,
};

#[derive(Debug)]
/// A failure to schedule or observe time through a clock provider.
pub enum ClockError {
    /// Execution was interrupted.
    Interrupted,
    /// A bounded counter or arithmetic operation overflowed.
    Overflow,
    /// An unexpected defect occurred. Carries `Defect`.
    Defect(Defect),
}

type ClockResult = Result<ClockTick, ClockError>;

/// An owned, object-safe clock wait. A provider may pin its concrete future
/// in the selected execution region before any native timer is registered.
#[must_use = "drive or retire the clock wait"]
pub struct ClockFuture(ClockWait);

enum ClockWait {
    Regional {
        frame: RuntimeFrame,
        poll: fn(&mut RuntimeFrame, &mut Context<'_>) -> Poll<ClockResult>,
    },
    Ready(Option<ClockResult>),
    Immediate(Option<Cancellation>),
}

impl ClockFuture {
    /// Admit a lazy provider future in the caller's selected frames. Refusal
    /// drops the unpolled future and leaves native registration untouched.
    ///
    /// # Errors
    /// Returns a memory error if the selected frame pool cannot admit the concrete provider future. Refusal drops it without polling.
    pub fn in_frames<F>(frames: &FramePool<'static>, future: F) -> Result<Self, MemoryError>
    where
        F: Future<Output = ClockResult> + Send + 'static,
    {
        fn poll_frame<F: Future<Output = ClockResult> + Send + 'static>(
            frame: &mut RuntimeFrame,
            context: &mut Context<'_>,
        ) -> Poll<ClockResult> {
            // SAFETY: admission pairs the concrete future and this poll thunk.
            // Exclusive access pins the stored value at its address until drop.
            unsafe { Pin::new_unchecked(&mut *frame.pointer().cast::<F>().as_ptr()) }.poll(context)
        }
        let frame = frames.reserve::<F>()?.erase(future);
        Ok(Self(ClockWait::Regional {
            frame,
            poll: poll_frame::<F>,
        }))
    }

    /// An immediate clock outcome requires no timer registration or wait slot.
    pub const fn ready(outcome: ClockResult) -> Self {
        Self(ClockWait::Ready(Some(outcome)))
    }

    fn into_immediate(self) -> Result<ClockResult, Self> {
        match self.0 {
            ClockWait::Ready(Some(outcome)) => Ok(outcome),
            ClockWait::Ready(None) | ClockWait::Immediate(None) => Ok(Err(ClockError::Defect(
                Defect::static_message("clock wait already completed"),
            ))),
            ClockWait::Immediate(Some(cancellation)) => Ok(if cancellation.is_requested() {
                Err(ClockError::Interrupted)
            } else {
                Ok(ClockTick::elapsed())
            }),
            wait @ ClockWait::Regional { .. } => Err(Self(wait)),
        }
    }
}

impl Future for ClockFuture {
    type Output = ClockResult;

    fn poll(mut self: Pin<&mut Self>, context: &mut Context<'_>) -> Poll<Self::Output> {
        match &mut self.0 {
            ClockWait::Regional { frame, poll } => poll(frame, context),
            ClockWait::Ready(outcome) => Poll::Ready(outcome.take().unwrap_or_else(|| {
                Err(ClockError::Defect(Defect::static_message(
                    "clock wait already completed",
                )))
            })),
            ClockWait::Immediate(cancellation) => {
                let Some(cancellation) = cancellation.take() else {
                    return Poll::Ready(Err(ClockError::Defect(Defect::static_message(
                        "clock wait already completed",
                    ))));
                };
                Poll::Ready(if cancellation.is_requested() {
                    Err(ClockError::Interrupted)
                } else {
                    Ok(ClockTick::elapsed())
                })
            }
        }
    }
}

/// Supplies monotonic time and cancellable waits for local execution.
/// An environment can use a concrete clock or an object-safe `dyn Clock`;
/// dynamic dispatch occurs only for the latter.
pub trait Clock: Send + Sync + 'static {
    /// # Returns
    /// Type: `Duration`.
    fn now(&self) -> Duration;
    /// Describe a cancellable wait using the caller's selected execution frames.
    /// Providers requiring regional storage return a memory error if those
    /// frames or their cancellation observer cannot admit the wait. A refusal
    /// occurs before the provider registers its timer.
    ///
    /// # Errors
    /// Returns a memory error if the selected execution frames or cancellation observer cannot admit the wait, before timer registration.
    fn sleep(
        &self,
        duration: Duration,
        cancellation: Cancellation,
        frames: Option<&FramePool<'static>>,
    ) -> Result<ClockFuture, MemoryError>;
}
/// Selects a monotonic clock in an application environment.
pub trait HasClock {
    /// Clock selected by this environment.
    type Clock: Clock + ?Sized;
    /// # Returns
    /// Type: `&Self::Clock`.
    fn clock(&self) -> &Self::Clock;
}

/// Typed acknowledgement used by clock.
struct Acknowledgement {
    done: AtomicBool,
    waiter: AtomicWaker,
    next: MetadataLock<Option<SharedFrameValue<Self>>>,
}
impl Default for Acknowledgement {
    fn default() -> Self {
        Self {
            done: AtomicBool::new(false),
            waiter: AtomicWaker::new(),
            next: MetadataLock::new(None),
        }
    }
}
impl Acknowledgement {
    ///
    /// # Returns
    /// Type: `()`.
    fn finish(&self) {
        self.done.store(true, Ordering::Release);
        crate::defect::wake_observer(&self.waiter);
    }
    ///
    /// # Parameters
    /// - `cx` (`&Context<'_>`): Rust task context used to register the current waker.
    ///
    /// # Returns
    /// Type: `Poll<()>`.
    /// Returns `Poll<()>`.
    fn poll(&self, cx: &Context<'_>) -> Poll<()> {
        if self.done.load(Ordering::Acquire) {
            return Poll::Ready(());
        }
        self.waiter.register(cx.waker());
        if self.done.load(Ordering::Acquire) {
            crate::defect::drop_observer_waker(self.waiter.take());
            return Poll::Ready(());
        }
        Poll::Pending
    }
}

/// A timer's elapsed completion. Virtual clocks may retain an acknowledgement
/// until the clock-driven interpreter reaches its next native wait or outcome.
pub struct ClockTick {
    acknowledgement: Option<SharedFrameValue<Acknowledgement>>,
}
impl ClockTick {
    #[must_use]
    /// # Returns
    /// Type: `Self`.
    pub const fn elapsed() -> Self {
        Self {
            acknowledgement: None,
        }
    }
}
impl Drop for ClockTick {
    ///
    /// # Returns
    /// Type: `()`.
    fn drop(&mut self) {
        if let Some(acknowledgement) = self.acknowledgement.take() {
            acknowledgement.value().finish();
        }
    }
}

/// Typed frontier used by clock.
pub struct Frontier {
    pending: MetadataLock<Option<SharedFrameValue<Acknowledgement>>>,
}
impl Frontier {
    /// # Returns
    /// Type: `Self`.
    pub(crate) const fn new() -> Self {
        Self {
            pending: MetadataLock::new(None),
        }
    }
    /// # Parameters
    /// - `tick` (`ClockTick`): The tick supplied to this operation.
    ///
    /// # Returns
    /// Type: `()`.
    pub(crate) fn retain(&self, mut tick: ClockTick) {
        if let Some(acknowledgement) = tick.acknowledgement.take() {
            self.pending.with(|head| {
                *acknowledgement.value().next.lock() = head.take();
                *head = Some(acknowledgement);
            });
        }
    }
    /// # Returns
    /// Type: `()`.
    pub(crate) fn acknowledge(&self) {
        let mut pending = self.pending.with(Option::take);
        let mut ordered = None;
        // Walk the retained records in delivery order. No callback runs while
        // the frontier is locked, so waking can register another timer.
        while let Some(acknowledgement) = pending {
            pending = acknowledgement
                .value()
                .next
                .with(|next| std::mem::replace(next, ordered.take()));
            ordered = Some(acknowledgement);
        }
        while let Some(acknowledgement) = ordered {
            ordered = acknowledgement.value().next.with(Option::take);
            acknowledgement.value().finish();
        }
    }
}

impl Drop for Frontier {
    fn drop(&mut self) {
        self.acknowledge();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::memory::{Bytes, MemoryPlan, Partition, RegionId};
    use std::alloc::Layout;
    use std::sync::atomic::AtomicUsize;
    use std::task::Wake;

    struct RecordWake {
        order: Arc<AtomicUsize>,
        digit: usize,
    }

    impl Wake for RecordWake {
        fn wake(self: Arc<Self>) {
            let _ = self
                .order
                .try_update(Ordering::SeqCst, Ordering::SeqCst, |order| {
                    Some(order * 10 + self.digit)
                });
        }
    }

    #[test]
    fn frontier_drop_acknowledges_regional_ticks_in_order_without_allocating()
    -> Result<(), MemoryError> {
        let region = RegionId::named("clock-frontier-test");
        let capacity = Bytes::new(32 * 1024);
        let memory = MemoryPlan::new(
            capacity,
            &[Partition {
                id: region,
                capacity,
            }],
        )?
        .metadata(region)?
        .prepare()?;
        let records = memory.frames(region, 2, Layout::new::<Acknowledgement>())?;
        let _memory = memory.seal();
        let order = Arc::new(AtomicUsize::new(0));
        let prepare_tick = |digit| -> Result<ClockTick, MemoryError> {
            let acknowledgement = records
                .reserve()?
                .initialize_shared(Acknowledgement::default());
            let waker = Waker::from(Arc::new(RecordWake {
                order: Arc::clone(&order),
                digit,
            }));
            assert!(
                acknowledgement
                    .value()
                    .poll(&Context::from_waker(&waker))
                    .is_pending()
            );
            Ok(ClockTick {
                acknowledgement: Some(acknowledgement),
            })
        };
        let first = prepare_tick(1)?;
        let second = prepare_tick(2)?;
        let ((), allocations) = crate::telemetry::counted_test_allocations(|| {
            let frontier = Frontier::new();
            frontier.retain(first);
            frontier.retain(second);
            assert_eq!(order.load(Ordering::SeqCst), 0);
            drop(frontier);
        });
        assert_eq!(allocations, 0);
        assert_eq!(order.load(Ordering::SeqCst), 12);
        assert_eq!(records.active(), 0);
        Ok(())
    }

    #[test]
    fn regional_sleep_refuses_before_timer_registration_when_cancel_observers_are_full()
    -> Result<(), MemoryError> {
        let region = RegionId::named("clock-wait-admission-test");
        let capacity = Bytes::new(64 * 1024);
        let memory = MemoryPlan::new(
            capacity,
            &[Partition {
                id: region,
                capacity,
            }],
        )?
        .metadata(region)?
        .alignment(64)?
        .prepare()?;
        let frames = memory.frames(
            region,
            3,
            Layout::from_size_align(4096, 64).map_err(|_| MemoryError::InvalidLayout)?,
        )?;
        let cancellations = crate::PreparedCancellationPool::prepare(&memory, region, 1, 1)?;
        let _memory = memory.seal();
        let clock = TestClock::default();
        let cancellation = cancellations.reserve()?;
        let existing = cancellation.reserve_prepared_wait_owned()?;
        let duration = Duration::from_secs(1);

        let (refusal, allocations) = crate::telemetry::counted_test_allocations(|| {
            clock.sleep(duration, cancellation.try_clone()?, Some(&frames))
        });
        assert!(matches!(refusal, Err(MemoryError::NoSlot)));
        assert_eq!(allocations, 0);
        assert_eq!(frames.active(), 0);
        assert_eq!(clock.pending(), 0);

        drop(existing);
        let mut wait = clock.sleep(duration, cancellation.try_clone()?, Some(&frames))?;
        let mut context = Context::from_waker(Waker::noop());
        assert!(Pin::new(&mut wait).poll(&mut context).is_pending());
        assert_eq!(clock.pending(), 1);
        assert!(cancellation.request());
        assert!(matches!(
            Pin::new(&mut wait).poll(&mut context),
            Poll::Ready(Err(ClockError::Interrupted))
        ));
        drop(wait);
        assert_eq!(clock.pending(), 0);
        assert_eq!(frames.active(), 0);
        Ok(())
    }
}

impl<E: Send + 'static, R: HasClock + Send + Sync + 'static> Effect<Duration, E, R> {
    /// Read the monotonic clock selected by the Effect environment.
    ///
    /// # Type parameters
    /// - `E`: Domain-error type. Bound: `Send + 'static`.
    /// - `R`: Environment type. Bound: `HasClock + Send + Sync + 'static`.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn clock_now(storage: &crate::EffectConstruction<R, E>) -> Self {
        Self::service_with_storage(storage, |env| env.clock().now())
    }
}
impl<E: Send + 'static, R: HasClock + Send + Sync + 'static> Effect<(), E, R> {
    /// Regional interpreter storage around the caller-selected clock provider.
    pub fn sleep_with_storage(
        storage: &crate::EffectConstruction<R, E>,
        duration: Duration,
    ) -> Self {
        let mapper = storage.on_capacity;
        Self::from_exit_future_with_context_with_storage(storage, move |env, native| async move {
            let context = match native.admitted() {
                Ok(context) => context,
                Err(error) => return runtime::capacity_failure(mapper, error),
            };
            let cancellation = match context.cancellation.try_clone() {
                Ok(cancellation) => cancellation,
                Err(error) => return runtime::capacity_failure(mapper, error),
            };
            let pending = match env.clock().sleep(duration, cancellation, context.frames()) {
                Ok(pending) => pending,
                Err(error) => return runtime::capacity_failure(mapper, error),
            };
            match pending.await {
                Ok(tick) => {
                    context.clock_tick(tick);
                    Exit::Success(())
                }
                Err(ClockError::Interrupted) => Exit::Interrupted,
                Err(ClockError::Overflow) => Exit::Die(LibraryDefect::ClockDeadlineOverflow.into()),
                Err(ClockError::Defect(defect)) => Exit::Die(defect),
            }
        })
    }
}

/// Drive a single ordinary wait after the interpreter enters its clock boundary.
pub fn start_ordinary_sleep<E, R>(
    duration: Duration,
    env: Arc<R>,
    context: runtime::Context,
    finish: Finish<(), E>,
) -> Step
where
    E: Send + 'static,
    R: HasClock + Send + Sync + 'static,
{
    let Ok(reservation) = context.frames().map(FutureReservation::reserve).transpose() else {
        return runtime::finish(
            finish,
            Exit::Die(LibraryDefect::ProviderCapacityFull.into()),
        );
    };
    let future = match catch_unwind(AssertUnwindSafe(|| {
        env.clock().sleep(
            duration,
            context.cancellation.try_clone()?,
            context.frames(),
        )
    })) {
        Ok(Ok(future)) => future,
        Ok(Err(MemoryError::MissingRuntimeStorage)) => {
            return runtime::finish(
                finish,
                Exit::Die(LibraryDefect::RuntimeStorageRefused.into()),
            );
        }
        Ok(Err(_)) => {
            return runtime::finish(
                finish,
                Exit::Die(LibraryDefect::ProviderCapacityFull.into()),
            );
        }
        Err(panic) => return runtime::finish(finish, Exit::Die(Defect::from_panic(panic))),
    };
    let future = match future.into_immediate() {
        Ok(result) => {
            let outcome = ordinary_clock_outcome(result, &context);
            drop(env);
            return runtime::finish(finish, outcome);
        }
        Err(future) => future,
    };
    let Some(reservation) = reservation else {
        return runtime::finish(
            finish,
            Exit::Die(LibraryDefect::RuntimeStorageRefused.into()),
        );
    };
    let pending = async move {
        let outcome = match futures_util::FutureExt::catch_unwind(AssertUnwindSafe(future)).await {
            Ok(result) => ordinary_clock_outcome(result, &context),
            Err(panic) => Exit::Die(Defect::from_panic(panic)),
        };
        drop(env);
        outcome
    };
    reservation.start(|| pending, finish)
}

fn ordinary_clock_outcome<E>(result: ClockResult, context: &runtime::Context) -> Exit<(), E> {
    match result {
        Ok(tick) => {
            context.clock_tick(tick);
            Exit::Success(())
        }
        Err(ClockError::Interrupted) => Exit::Interrupted,
        Err(ClockError::Overflow) => Exit::Die(LibraryDefect::ClockDeadlineOverflow.into()),
        Err(ClockError::Defect(defect)) => Exit::Die(defect),
    }
}

/// Typed sleeper used by clock.
struct Sleeper {
    outcome: MetadataLock<Option<ClockResult>>,
    wake: AtomicWaker,
    cancellation: Cancellation,
    acknowledgement: MetadataLock<
        Option<(
            SharedFrameValue<Acknowledgement>,
            SharedFrameValue<Acknowledgement>,
        )>,
    >,
    next: MetadataLock<Option<ScheduledSleep>>,
}

struct ScheduledSleep {
    deadline: Duration,
    sleeper: SharedFrameValue<Sleeper>,
}

#[derive(Default)]
struct Sleepers {
    first: Option<ScheduledSleep>,
    len: usize,
}

impl Sleepers {
    fn insert(&mut self, deadline: Duration, sleeper: SharedFrameValue<Sleeper>) {
        // Insert after existing registrations at the same deadline.
        let prefix = self.detach_prefix(|entry| entry.deadline <= deadline);
        *sleeper.value().next.lock() = self.first.take();
        self.first = Some(ScheduledSleep { deadline, sleeper });
        self.restore_prefix(prefix);
        self.len += 1;
    }

    fn remove(
        &mut self,
        deadline: Duration,
        sleeper: &SharedFrameValue<Sleeper>,
    ) -> Option<ScheduledSleep> {
        let prefix = self.detach_prefix(|entry| {
            entry.deadline <= deadline && !entry.sleeper.same_owner(sleeper)
        });
        let removed = if self
            .first
            .as_ref()
            .is_some_and(|entry| entry.sleeper.same_owner(sleeper))
        {
            self.pop_first()
        } else {
            None
        };
        self.restore_prefix(prefix);
        removed
    }

    fn pop_due(&mut self, through: Duration) -> Option<ScheduledSleep> {
        if self.first.as_ref()?.deadline > through {
            return None;
        }
        self.pop_first()
    }

    fn pop_first(&mut self) -> Option<ScheduledSleep> {
        let first = self.first.take()?;
        self.first = first.sleeper.value().next.with(Option::take);
        self.len -= 1;
        Some(first)
    }

    // Reverse the visited links so traversal uses a constant amount of stack
    // and needs no second storage owner. The clock's state gate encloses edits.
    fn detach_prefix(&mut self, take: impl Fn(&ScheduledSleep) -> bool) -> Option<ScheduledSleep> {
        let mut prefix = None;
        while let Some(first) = self.first.take() {
            if !take(&first) {
                self.first = Some(first);
                break;
            }
            self.first = first
                .sleeper
                .value()
                .next
                .with(|next| std::mem::replace(next, prefix.take()));
            prefix = Some(first);
        }
        prefix
    }

    fn restore_prefix(&mut self, mut prefix: Option<ScheduledSleep>) {
        while let Some(first) = prefix {
            prefix = first
                .sleeper
                .value()
                .next
                .with(|next| std::mem::replace(next, self.first.take()));
            self.first = Some(first);
        }
    }
}
impl Sleeper {
    const fn new(
        cancellation: Cancellation,
        acknowledgement: (
            SharedFrameValue<Acknowledgement>,
            SharedFrameValue<Acknowledgement>,
        ),
    ) -> Self {
        Self {
            outcome: MetadataLock::new(None),
            wake: AtomicWaker::new(),
            cancellation,
            acknowledgement: MetadataLock::new(Some(acknowledgement)),
            next: MetadataLock::new(None),
        }
    }

    ///
    /// # Parameters
    /// - `outcome` (`Result<ClockTick, ClockError>`): Complete terminal outcome, including expected errors and cleanup failures.
    ///
    /// # Returns
    /// Type: `Result<(), ClockError>`.
    fn complete(&self, outcome: Result<ClockTick, ClockError>) -> Result<(), ClockError> {
        *self.outcome.lock() = Some(outcome);
        self.wake.take().map_or_else(
            || Ok(()),
            |wake| {
                catch_unwind(AssertUnwindSafe(|| wake.wake()))
                    .map_err(|panic| ClockError::Defect(Defect::from_panic(panic)))
            },
        )
    }
}
#[derive(Default)]
/// Typed advance entry used by clock.
struct AdvanceEntry {
    wake: Mutex<Option<Waker>>,
}
impl AdvanceEntry {
    ///
    /// # Returns
    /// Type: `()`.
    fn wake(&self) {
        let wake = self
            .wake
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take();
        if let Some(wake) = wake
            && let Err(payload) = catch_unwind(AssertUnwindSafe(|| wake.wake()))
        {
            crate::defect::retire_panic_payload(payload);
        }
    }
}
/// Typed virtual state used by clock.
struct VirtualState {
    now: Duration,
    sleepers: Sleepers,
    advances: Waiting<Arc<AdvanceEntry>>,
    active: Option<Arc<AdvanceEntry>>,
}
#[derive(Clone)]
/// A manually advanced clock for deterministic scheduling and timeout behavior.
#[derive(crate::EffectEnvironment)]
#[effect_environment(clock(provider = Self, get = self))]
pub struct TestClock {
    // Time/registration metadata only; wake and user continuation delivery occur
    // after releasing this gate. Inline storage avoids a cold native mutex heap
    // allocation merely to observe now(), including during regional execution.
    state: Arc<MetadataLock<VirtualState>>,
}
impl Default for TestClock {
    ///
    /// # Returns
    /// Type: `Self`.
    fn default() -> Self {
        Self::new(Duration::ZERO)
    }
}
impl TestClock {
    #[must_use]
    /// Construct a `TestClock` from its required inputs and explicit policies.
    ///
    /// # Parameters
    /// - `initial` (`Duration`): Initial value used before any state transition.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn new(initial: Duration) -> Self {
        Self {
            state: Arc::new(MetadataLock::new(VirtualState {
                now: initial,
                sleepers: Sleepers::default(),
                advances: Waiting::default(),
                active: None,
            })),
        }
    }
    #[must_use]
    /// Count test-clock waits registered but not yet completed.
    ///
    /// # Returns
    /// Type: `usize`.
    pub fn pending(&self) -> usize {
        // The retained entries are actual registrations, not generated sequence IDs.
        self.state.lock().sleepers.len
    }
    /// Move the recorded position forward after validating the intervening state.
    ///
    /// # Parameters
    /// - `duration` (`Duration`): The elapsed-time duration to use.
    ///
    /// # Returns
    /// Type: `TestClockAdvance`.
    pub fn advance(&self, duration: Duration) -> TestClockAdvance {
        let entry = Arc::new(AdvanceEntry::default());
        let mut state = self.state.lock();
        let position = state.advances.push_back(Arc::clone(&entry));
        if state.active.is_none() {
            state.active = state.advances.pop_front();
        }
        TestClockAdvance {
            clock: self.clone(),
            entry,
            position,
            duration,
            target: None,
            awaiting: None,
            finished: false,
        }
    }
    ///
    /// # Parameters
    /// - `deadline` (`Duration`): The deadline for the pending operation.
    ///
    /// # Returns
    /// Type: `()`.
    fn remove_sleep(&self, deadline: Duration, sleeper: &SharedFrameValue<Sleeper>) {
        let removed = self.state.lock().sleepers.remove(deadline, sleeper);
        drop(removed);
    }
}
impl TestClock {
    /// Exact frame layout of the sleep future reserved in caller frames by `TestClock::sleep`.
    #[must_use]
    pub const fn sleep_frame_layout() -> Layout {
        Layout::new::<TestClockSleepFuture>()
    }

    /// Exact frame layouts reserved in caller frames by one non-zero `TestClock::sleep` call:
    /// `[acknowledgement, sleeper, sleep_future]`.
    #[must_use]
    pub const fn sleep_frame_layouts() -> [Layout; 3] {
        [
            Layout::new::<Acknowledgement>(),
            Layout::new::<Sleeper>(),
            Self::sleep_frame_layout(),
        ]
    }
}

/// Named future state for `TestClock::sleep` without an unnameable async block.
enum TestClockSleepState {
    Init {
        clock: TestClock,
        duration: Duration,
        cancellation: Cancellation,
        sleeper: SharedFrameValue<Sleeper>,
        registered: SharedFrameValue<Sleeper>,
        observer: OwnedCancellationWait,
    },
    Waiting {
        guard: SleepRegistration,
        cancellation: Cancellation,
        observer: OwnedCancellationWait,
    },
    Done,
}

/// Named future stored directly in caller frames by `TestClock::sleep`.
struct TestClockSleepFuture(TestClockSleepState);

impl Future for TestClockSleepFuture {
    type Output = ClockResult;

    fn poll(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        let this = self.get_mut();
        if matches!(this.0, TestClockSleepState::Init { .. }) {
            let TestClockSleepState::Init {
                clock,
                duration,
                cancellation,
                sleeper,
                registered,
                observer,
            } = std::mem::replace(&mut this.0, TestClockSleepState::Done)
            else {
                return Poll::Ready(Err(ClockError::Defect(Defect::static_message(
                    "clock wait already completed",
                ))));
            };
            if cancellation.is_requested() {
                return Poll::Ready(Err(ClockError::Interrupted));
            }
            let deadline = {
                let mut state = clock.state.lock();
                let Some(deadline) = state.now.checked_add(duration) else {
                    return Poll::Ready(Err(ClockError::Overflow));
                };
                state.sleepers.insert(deadline, registered);
                deadline
            };
            this.0 = TestClockSleepState::Waiting {
                guard: SleepRegistration {
                    clock,
                    sleeper,
                    deadline,
                },
                cancellation,
                observer,
            };
        }
        match &mut this.0 {
            TestClockSleepState::Waiting {
                guard,
                cancellation,
                observer,
            } => {
                if cancellation.is_requested() {
                    this.0 = TestClockSleepState::Done;
                    return Poll::Ready(Err(ClockError::Interrupted));
                }
                guard.sleeper.value().wake.register(cx.waker());
                if let Some(outcome) = guard.sleeper.value().outcome.with(Option::take) {
                    this.0 = TestClockSleepState::Done;
                    return Poll::Ready(outcome);
                }
                if observer.poll_wait(cx).is_ready() {
                    if cancellation.is_requested() {
                        this.0 = TestClockSleepState::Done;
                        return Poll::Ready(Err(ClockError::Interrupted));
                    }
                    cx.waker().wake_by_ref();
                }
                Poll::Pending
            }
            TestClockSleepState::Init { .. } | TestClockSleepState::Done => Poll::Ready(Err(
                ClockError::Defect(Defect::static_message("clock wait already completed")),
            )),
        }
    }
}

impl Clock for TestClock {
    ///
    /// # Returns
    /// Type: `Duration`.
    /// Returns `Duration`.
    fn now(&self) -> Duration {
        self.state.lock().now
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
        if duration.is_zero() {
            return Ok(ClockFuture(ClockWait::Immediate(Some(cancellation))));
        }
        let frames = frames.ok_or(MemoryError::MissingRuntimeStorage)?;
        let sleeper_frame = frames.reserve()?;
        let acknowledgement = frames
            .reserve()?
            .initialize_shared(Acknowledgement::default());
        let advance = acknowledgement.try_clone()?;
        let sleeper = sleeper_frame.initialize_shared(Sleeper::new(
            cancellation.try_clone()?,
            (advance, acknowledgement),
        ));
        let registered = sleeper.try_clone()?;
        let observer = cancellation.reserve_prepared_wait_owned()?;
        let pending = TestClockSleepFuture(TestClockSleepState::Init {
            clock: self.clone(),
            duration,
            cancellation,
            sleeper,
            registered,
            observer,
        });
        ClockFuture::in_frames(frames, pending)
    }
}
/// Typed sleep registration used by clock.
struct SleepRegistration {
    clock: TestClock,
    sleeper: SharedFrameValue<Sleeper>,
    deadline: Duration,
}
impl Drop for SleepRegistration {
    ///
    /// # Returns
    /// Type: `()`.
    fn drop(&mut self) {
        self.clock.remove_sleep(self.deadline, &self.sleeper);
        drop(self.sleeper.value().wake.take());
    }
}

#[must_use = "drive virtual advancement through clock-driven continuation settlement"]
/// The result of moving the test clock through pending deadlines.
pub struct TestClockAdvance {
    clock: TestClock,
    entry: Arc<AdvanceEntry>,
    position: Position,
    duration: Duration,
    target: Option<Duration>,
    awaiting: Option<SharedFrameValue<Acknowledgement>>,
    finished: bool,
}
impl TestClockAdvance {
    ///
    /// # Returns
    /// Type: `()`.
    fn finish(&mut self) {
        if self.finished {
            return;
        }
        self.finished = true;
        let next = {
            let mut state = self.clock.state.lock();
            if state
                .active
                .as_ref()
                .is_some_and(|active| Arc::ptr_eq(active, &self.entry))
            {
                state.active = state.advances.pop_front();
                state.active.as_ref().map(Arc::clone)
            } else {
                let _ = state
                    .advances
                    .remove_where(self.position, |entry| Arc::ptr_eq(entry, &self.entry));
                None
            }
        };
        if let Some(next) = next {
            next.wake();
        }
    }
}
impl Future for TestClockAdvance {
    /// Type alias for output in clock.
    type Output = Result<(), ClockError>;
    ///
    /// # Parameters
    /// - `cx` (`&mut Context<'_>`): Rust task context used to register the current waker.
    ///
    /// # Returns
    /// Type: `Poll<Self::Output>`.
    /// Returns `Poll<Self::Output>`.
    fn poll(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        let this = self.get_mut();
        if this.finished {
            return Poll::Ready(Ok(()));
        }
        loop {
            if let Some(awaiting) = &this.awaiting {
                if awaiting.value().poll(cx).is_pending() {
                    return Poll::Pending;
                }
                this.awaiting = None;
            }
            *this
                .entry
                .wake
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(cx.waker().clone());
            let ready = {
                let mut state = this.clock.state.lock();
                if !state
                    .active
                    .as_ref()
                    .is_some_and(|entry| Arc::ptr_eq(entry, &this.entry))
                {
                    return Poll::Pending;
                }
                let target = match this.target {
                    Some(target) => target,
                    None => {
                        if let Some(target) = state.now.checked_add(this.duration) {
                            this.target = Some(target);
                            target
                        } else {
                            drop(state);
                            this.finish();
                            return Poll::Ready(Err(ClockError::Overflow));
                        }
                    }
                };
                if let Some(ready) = state.sleepers.pop_due(target) {
                    state.now = ready.deadline;
                    Some(ready.sleeper)
                } else {
                    state.now = target;
                    None
                }
            };
            let Some(sleeper) = ready else {
                this.finish();
                return Poll::Ready(Ok(()));
            };
            let sleeper = sleeper.value();
            if sleeper.cancellation.is_requested() {
                if let Err(error) = sleeper.complete(Err(ClockError::Interrupted)) {
                    this.finish();
                    return Poll::Ready(Err(error));
                }
            } else {
                let Some((advance, acknowledgement)) = sleeper.acknowledgement.with(Option::take)
                else {
                    this.finish();
                    return Poll::Ready(Err(ClockError::Defect(Defect::static_message(
                        "due sleep acknowledgement already consumed",
                    ))));
                };
                this.awaiting = Some(advance);
                let tick = ClockTick {
                    acknowledgement: Some(acknowledgement),
                };
                if let Err(error) = sleeper.complete(Ok(tick)) {
                    this.finish();
                    return Poll::Ready(Err(error));
                }
            }
        }
    }
}
impl Drop for TestClockAdvance {
    ///
    /// # Returns
    /// Type: `()`.
    fn drop(&mut self) {
        self.finish();
    }
}

impl<
    A: Send + 'static,
    E: Send + 'static,
    R: HasClock + crate::HasTaskSpawner + Send + Sync + 'static,
> Effect<A, E, R>
{
    /// The timeout owns cancellation and joining of its loser, including cleanup.
    /// It does not drop a native future or a running worker callback to detach it.
    ///
    /// # Type parameters
    /// - `A`: Application value type. Bound: `Send + 'static`.
    /// - `R`: Environment type. Bound: `HasClock + crate::HasTaskSpawner + Send + Sync + 'static`.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `duration` (`Duration`): The elapsed-time duration to use.
    /// - `on_timeout` (`impl Fn() -> E + Send + Sync + 'static`): The on timeout supplied to this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn timeout(
        self,
        storage: &crate::EffectConstruction<R, E>,
        execution: &crate::PreparedScopedExecution<E>,
        duration: Duration,
        on_timeout: impl Fn() -> E + Send + Sync + 'static,
    ) -> Self {
        let expired = effect_fail! { storage: storage, error: on_timeout(), };
        if let Some(error) = expired.construction_error() {
            return Self::construction_refused(storage, error);
        }
        let sleep = crate::effect! { sleep; storage: storage, duration: duration, };
        if let Some(error) = sleep.construction_error() {
            return Self::construction_refused(storage, error);
        }
        let timer = crate::effect! {
            bind; storage: storage,
            program: sleep,
            body: move |()| expired.clone(),
        };
        if let Some(error) = timer.construction_error() {
            return Self::construction_refused(storage, error);
        }
        crate::effect_race! {
            storage: storage, execution: execution,
            program: self,
            right: timer,
        }
    }
}
