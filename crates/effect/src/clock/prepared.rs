//! Fixed timed registrations and clock-driving records.

use super::ClockError;
use crate::internal::runtime::prepared_graph::FutureContext;
use crate::memory::{
    Bytes, FixedVector, MemoryError, PreparedMemory, RegionId, SharedSlot, SlotId, SlotPool,
};
use crate::{Cancellation, Defect};
use futures_util::future::{Either, select};
use std::alloc::Layout;
use std::future::Future;
use std::num::NonZeroUsize;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::pin::{Pin, pin};
use std::sync::{Mutex, PoisonError};
use std::task::{Context, Poll, Waker};
use std::time::Duration;

/// Startup limits for a selected prepared virtual clock.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PreparedClockCapacity {
    /// Registered or elapsed timers whose wait owner has yet to consume them.
    pub timers: NonZeroUsize,
    /// Advancements, including withdrawn advancements whose tick is still held.
    pub advances: NonZeroUsize,
}

impl PreparedClockCapacity {
    /// Layout demand for timer and advance slots and their fixed indexes.
    /// Allocator headers and alignment padding belong to the enclosing plan.
    ///
    /// # Errors
    /// Returns a memory error if a timer/advance layout or combined regional storage demand overflows.
    pub fn storage_bytes(self) -> Result<Bytes, MemoryError> {
        let timers = Layout::array::<Scheduled>(self.timers.get())
            .map_err(|_| MemoryError::InvalidLayout)?;
        let advances = Layout::array::<AdvanceRef>(self.advances.get())
            .map_err(|_| MemoryError::InvalidLayout)?;
        SlotPool::<Core>::storage_bytes(1)?
            .checked_add(SlotPool::<Timer>::storage_bytes(self.timers.get())?)?
            .checked_add(SlotPool::<Advance>::storage_bytes(self.advances.get())?)?
            .checked_add(Bytes::new(timers.size()))?
            .checked_add(Bytes::new(advances.size()))
    }
}

/// Clock failure or refusal from the selected physical timer owners.
#[derive(Debug)]
pub enum PreparedClockError {
    /// The selected physical storage could not admit the operation.
    Memory(MemoryError),
    /// Time, interruption or a wake failure.
    Clock(ClockError),
}

impl From<MemoryError> for PreparedClockError {
    fn from(error: MemoryError) -> Self {
        Self::Memory(error)
    }
}

impl From<ClockError> for PreparedClockError {
    fn from(error: ClockError) -> Self {
        Self::Clock(error)
    }
}

/// Shared ownership of a timer slot retained by its waiter and deadline queue.
type TimerRef = SharedSlot<'static, Timer>;
/// Shared ownership of an advancement retained until all issued ticks settle.
type AdvanceRef = SharedSlot<'static, Advance>;

/// Deadline index entry retaining the timer until it fires or is unlinked.
struct Scheduled {
    /// Virtual instant at which this registration becomes due.
    deadline: Duration,
    /// Timer slot shared with the future consuming its tick.
    timer: TimerRef,
}

/// One-shot registration lifecycle protected by the timer mutex.
enum TimerPhase {
    /// The deadline has not yet published a tick.
    Waiting,
    /// A fired tick awaiting consumption by the waiter.
    Elapsed(PreparedClockTick),
    /// The registration has been consumed or retired.
    Closed,
}

/// Published timer phase and the latest waiter notification target.
struct TimerState {
    /// Current one-shot registration state.
    phase: TimerPhase,
    /// Latest task to notify when this record makes progress.
    wake: Option<Waker>,
}

/// Mutex-protected timer record reused by the prepared slot pool.
struct Timer(Mutex<TimerState>);

impl Timer {
    /// Create an unpolled registration waiting for its deadline.
    const fn new() -> Self {
        Self(Mutex::new(TimerState {
            phase: TimerPhase::Waiting,
            wake: None,
        }))
    }

    /// Consume a published tick or replace the pending waiter's waker.
    fn poll_tick(
        &self,
        waker: &Waker,
    ) -> (
        Poll<Result<PreparedClockTick, PreparedClockError>>,
        Option<Waker>,
    ) {
        let mut state = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        match std::mem::replace(&mut state.phase, TimerPhase::Closed) {
            TimerPhase::Waiting => {
                state.phase = TimerPhase::Waiting;
                let retired = if state
                    .wake
                    .as_ref()
                    .is_some_and(|existing| existing.will_wake(waker))
                {
                    None
                } else {
                    state.wake.replace(waker.clone())
                };
                (Poll::Pending, retired)
            }
            TimerPhase::Elapsed(tick) => (Poll::Ready(Ok(tick)), state.wake.take()),
            TimerPhase::Closed => (
                Poll::Ready(Err(ClockError::Interrupted.into())),
                state.wake.take(),
            ),
        }
    }

    /// Publish a tick once, returning any unconsumed tick and retired waker.
    fn fire(&self, tick: PreparedClockTick) -> (Option<Waker>, Option<PreparedClockTick>) {
        let mut state = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        if matches!(state.phase, TimerPhase::Waiting) {
            state.phase = TimerPhase::Elapsed(tick);
            (state.wake.take(), None)
        } else {
            (None, Some(tick))
        }
    }

    /// Retire the registration and return its phase and waker for release.
    fn close(&self) -> (TimerPhase, Option<Waker>) {
        let mut state = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        (
            std::mem::replace(&mut state.phase, TimerPhase::Closed),
            state.wake.take(),
        )
    }
}

/// Continuation acknowledgement and notification for one advancement.
#[derive(Default)]
struct AdvanceState {
    /// Whether the latest issued tick has acknowledged its continuation.
    settled: bool,
    /// Latest task to notify when this record makes progress.
    wake: Option<Waker>,
}

/// Pooled advancement record synchronized with tick acknowledgements.
#[derive(Default)]
struct Advance(Mutex<AdvanceState>);

impl Advance {
    /// Replace the advancement waker and report whether its tick has settled.
    fn register(&self, cx: &Context<'_>) -> bool {
        let waker = cx.waker();
        let (settled, retired) = {
            let mut state = self.0.lock().unwrap_or_else(PoisonError::into_inner);
            let retired = if state
                .wake
                .as_ref()
                .is_some_and(|existing| existing.will_wake(waker))
            {
                None
            } else {
                state.wake.replace(waker.clone())
            };
            (state.settled, retired)
        };
        drop(retired);
        settled
    }

    /// Require a fresh acknowledgement before issuing another tick.
    fn arm(&self) {
        self.0
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .settled = false;
    }

    /// Remove the stored task notification without changing settlement.
    fn take_wake(&self) -> Option<Waker> {
        self.0
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .wake
            .take()
    }

    /// Mark the issued tick settled and return the advancement's waker.
    fn acknowledge(&self) -> Option<Waker> {
        let mut state = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        state.settled = true;
        state.wake.take()
    }
}

/// Invoke a retired waker outside storage locks and convert panics to defects.
fn invoke_wake(wake: Option<Waker>) -> Result<(), ClockError> {
    if let Some(wake) = wake {
        catch_unwind(AssertUnwindSafe(|| wake.wake()))
            .map_err(|panic| ClockError::Defect(Defect::from_panic(panic)))?;
    }
    Ok(())
}

/// Clock time and bounded registration indexes behind the clock gate.
struct State {
    /// Current virtual time published by the active advancement.
    now: Duration,
    /// Pending timers ordered descending by deadline (earliest due at back; equal deadlines pop in registration order).
    timers: FixedVector<'static, Scheduled>,
    /// Advancements in the order they were admitted.
    advances: FixedVector<'static, AdvanceRef>,
}

/// Shared clock gate and prepared pools backing all registrations.
struct Core {
    /// Serializes virtual time changes and queue updates.
    state: Mutex<State>,
    /// Reusable storage for outstanding timer ownership.
    timers: SlotPool<'static, Timer>,
    /// Reusable storage for outstanding advancement ownership.
    advances: SlotPool<'static, Advance>,
}

/// A selected reusable virtual clock with bounded native waits and advancement.
pub struct PreparedTestClock(SharedSlot<'static, Core>);

impl PreparedTestClock {
    /// Retain another handle to this prepared virtual clock with checked regional ownership.
    ///
    /// # Errors
    /// Returns `MemoryError::OwnerLimit` if the regional clock control cannot retain another handle.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self(self.0.try_clone()?))
    }

    /// Provision indexes and timer/advance records before sealing the region.
    ///
    /// # Errors
    /// Returns a memory error if the layout or selected region cannot provide timer/advance indexes, state slots or retained allocator owners.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        initial: Duration,
        capacity: PreparedClockCapacity,
    ) -> Result<Self, MemoryError> {
        capacity.storage_bytes()?;
        let mut core = Some(Core {
            state: Mutex::new(State {
                now: initial,
                timers: FixedVector::prepare(memory.allocator(region)?, capacity.timers.get())?,
                advances: FixedVector::prepare(memory.allocator(region)?, capacity.advances.get())?,
            }),
            timers: memory.slots(region, capacity.timers.get(), |_| Ok(Timer::new()))?,
            advances: memory.slots(region, capacity.advances.get(), |_| Ok(Advance::default()))?,
        });
        let pool = memory.slots(region, 1, |_| core.take().ok_or(MemoryError::NoSlot))?;
        Ok(Self(pool.checkout()?.share()))
    }

    /// Observe the current virtual time.
    #[must_use]
    pub fn now(&self) -> Duration {
        self.0
            .state
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .now
    }

    /// Count registrations still waiting to become due.
    #[must_use]
    pub fn pending(&self) -> usize {
        self.0
            .state
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .timers
            .len()
    }

    /// Register a native timer immediately. Dropping its future unlinks it.
    /// Equal deadlines settle in registration order.
    ///
    /// # Errors
    /// Returns a clock overflow error if the deadline cannot be represented, or a memory error if timer ownership or queue capacity cannot be admitted.
    pub fn sleep(&self, duration: Duration) -> Result<PreparedClockWait, PreparedClockError> {
        if duration.is_zero() {
            return Ok(PreparedClockWait {
                state: Some(Wait::Immediate),
            });
        }
        let mut timer = self.0.timers.checkout()?;
        *timer = Timer::new();
        let timer = timer.share();
        let queue = timer.try_clone()?;
        let mut state = self.0.state.lock().unwrap_or_else(PoisonError::into_inner);
        let deadline = state
            .now
            .checked_add(duration)
            .ok_or(ClockError::Overflow)?;
        let index = state
            .timers
            .as_slice()
            .partition_point(|timer| timer.deadline > deadline);
        state
            .timers
            .push(Scheduled {
                deadline,
                timer: queue,
            })
            .map_err(|_| MemoryError::NoSlot)?;
        state
            .timers
            .as_mut_slice()
            .split_at_mut(index)
            .1
            .rotate_right(1);
        let clock = self.try_clone()?;
        drop(state);
        Ok(PreparedClockWait {
            state: Some(Wait::Timed { clock, timer }),
        })
    }

    /// Queue a finite clock advancement. Its cutoff is relative to the time
    /// when it becomes active and is first polled.
    ///
    /// # Errors
    /// Returns a memory error if the advance state, retained queue owner or queue capacity cannot be admitted.
    pub fn advance(&self, duration: Duration) -> Result<PreparedClockAdvance, PreparedClockError> {
        let mut entry = self.0.advances.checkout()?;
        *entry = Advance::default();
        let entry = entry.share();
        let queue = entry.try_clone()?;
        let mut state = self.0.state.lock().unwrap_or_else(PoisonError::into_inner);
        state
            .advances
            .push(queue)
            .map_err(|_| MemoryError::NoSlot)?;
        let clock = self.try_clone()?;
        drop(state);
        Ok(PreparedClockAdvance {
            clock,
            entry: Some(entry),
            duration,
            target: None,
            awaiting: false,
        })
    }

    /// Remove a dropped wait's deadline entry and release it outside the gate.
    fn unlink(&self, id: SlotId) {
        let removed = {
            let mut state = self.0.state.lock().unwrap_or_else(PoisonError::into_inner);
            state
                .timers
                .as_slice()
                .iter()
                .position(|scheduled| scheduled.timer.id() == id)
                .and_then(|index| state.timers.remove_at(index))
        };
        drop(removed);
    }

    /// Remove an advancement and return the next queued task's notification.
    fn remove_advance(&self, id: SlotId) -> Option<Waker> {
        let (removed, wake) = {
            let mut state = self.0.state.lock().unwrap_or_else(PoisonError::into_inner);
            let position = state
                .advances
                .as_slice()
                .iter()
                .position(|entry| entry.id() == id)?;
            let removed = state.advances.remove_at(position);
            let wake = if position == 0 {
                state
                    .advances
                    .as_slice()
                    .first()
                    .and_then(|entry| entry.take_wake())
            } else {
                None
            };
            (removed, wake)
        };
        drop(removed);
        wake
    }

    /// Advance to the next due deadline or cutoff when this entry owns the queue.
    fn select_due(
        &self,
        active: &AdvanceRef,
        target: &mut Option<Duration>,
        duration: Duration,
    ) -> Result<Selection, PreparedClockError> {
        let mut state = self.0.state.lock().unwrap_or_else(PoisonError::into_inner);
        if state
            .advances
            .as_slice()
            .first()
            .is_none_or(|entry| entry.id() != active.id())
        {
            return Ok(Selection::Queued);
        }
        let cutoff = if let Some(target) = *target {
            target
        } else {
            let cutoff = state
                .now
                .checked_add(duration)
                .ok_or(ClockError::Overflow)?;
            *target = Some(cutoff);
            cutoff
        };
        if state
            .timers
            .as_slice()
            .last()
            .is_some_and(|scheduled| scheduled.deadline <= cutoff)
        {
            let settlement = active.try_clone()?;
            let scheduled = state.timers.pop().ok_or(MemoryError::InvalidRange)?;
            active.arm();
            state.now = scheduled.deadline;
            let (wake, abandoned) = scheduled.timer.fire(PreparedClockTick(Some(settlement)));
            // Waiters observe the published phase under this same clock gate.
            // Retire our timed-record alias before they can consume the tick.
            drop(scheduled);
            drop(state);
            Ok(Selection::Due { wake, abandoned })
        } else {
            state.now = cutoff;
            drop(state);
            Ok(Selection::Complete)
        }
    }
}

/// Progress selected for the advancement currently being polled.
enum Selection {
    /// An earlier advancement still owns virtual time progression.
    Queued,
    /// The requested cutoff was reached without another due timer.
    Complete,
    /// A due timer received a tick that must settle before further progress.
    Due {
        /// Task waiting for the newly published timer tick.
        wake: Option<Waker>,
        /// Tick rejected by an already retired timer, released by the caller.
        abandoned: Option<PreparedClockTick>,
    },
}

/// A settled wait's acknowledgement. Keep it through the continuation to its
/// next native suspension or terminal outcome, then drop it.
#[must_use = "retain the tick until the clock-driven continuation settles"]
pub struct PreparedClockTick(Option<AdvanceRef>);

impl Drop for PreparedClockTick {
    fn drop(&mut self) {
        if let Some(settlement) = self.0.take() {
            let wake = settlement.acknowledge();
            drop(settlement);
            let _ = invoke_wake(wake);
        }
    }
}

/// Immediate completion or ownership of a registered timed wait.
enum Wait {
    /// Zero-duration waits require no timer slot or advancement.
    Immediate,
    /// A timer registration linked into the retained clock.
    Timed {
        /// Clock responsible for removing the registration when dropped.
        clock: PreparedTestClock,
        /// Timer slot shared with the deadline queue.
        timer: TimerRef,
    },
}

/// A native wait with one actual timed registration until it settles or drops.
#[must_use = "drive or retire the prepared timer registration"]
pub struct PreparedClockWait {
    /// Registration ownership, cleared after a terminal poll.
    state: Option<Wait>,
}

impl PreparedClockWait {
    /// Use the enclosing prepared graph's already-reserved cancellation listener.
    ///
    /// # Errors
    /// Returns the timer's error, or `Interrupted` if the enclosing execution requests cancellation before or during the wait.
    pub async fn with_context<E: Send + 'static>(
        self,
        context: &mut FutureContext<E>,
    ) -> Result<PreparedClockTick, PreparedClockError> {
        if context.is_requested() {
            return Err(ClockError::Interrupted.into());
        }
        if matches!(self.state, Some(Wait::Immediate)) {
            return self.await;
        }
        let result = {
            let cancelled = pin!(context.cancelled());
            match select(cancelled, self).await {
                Either::Left((_, wait)) => {
                    drop(wait);
                    return Err(ClockError::Interrupted.into());
                }
                Either::Right((result, _)) => result,
            }
        };
        if context.is_requested() {
            Err(ClockError::Interrupted.into())
        } else {
            result
        }
    }

    /// Use the supplied cancellation token, admitting its listener before polling.
    ///
    /// # Errors
    /// Returns a cancellation-listener admission error, the timer's error, or `Interrupted` if the supplied token requests cancellation.
    pub async fn with_cancellation(
        self,
        cancellation: Cancellation,
    ) -> Result<PreparedClockTick, PreparedClockError> {
        if cancellation.is_requested() {
            return Err(ClockError::Interrupted.into());
        }
        if matches!(self.state, Some(Wait::Immediate)) {
            return self.await;
        }
        let notified = cancellation.reserve_prepared_wait_owned()?;
        let notified = pin!(notified.wait());
        match select(notified, self).await {
            Either::Left(((), wait)) => {
                drop(wait);
                Err(ClockError::Interrupted.into())
            }
            Either::Right((result, _)) if !cancellation.is_requested() => result,
            Either::Right(_) => Err(ClockError::Interrupted.into()),
        }
    }
}

impl Future for PreparedClockWait {
    type Output = Result<PreparedClockTick, PreparedClockError>;

    fn poll(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        let this = self.get_mut();
        let poll = match this.state.as_ref() {
            Some(Wait::Immediate) => Poll::Ready(Ok(PreparedClockTick(None))),
            Some(Wait::Timed { clock, timer }) => {
                let (poll, retired) = {
                    let _gate = clock.0.state.lock().unwrap_or_else(PoisonError::into_inner);
                    timer.poll_tick(cx.waker())
                };
                drop(retired);
                poll
            }
            None => Poll::Ready(Err(MemoryError::UnsupportedRunContract.into())),
        };
        if poll.is_ready() {
            // The tick owns advance settlement and can outlive this timer slot.
            this.state = None;
        }
        poll
    }
}

impl Drop for PreparedClockWait {
    fn drop(&mut self) {
        if let Some(Wait::Timed { clock, timer }) = self.state.take() {
            clock.unlink(timer.id());
            let (phase, wake) = timer.close();
            drop(timer);
            drop(phase);
            drop(wake);
        }
    }
}

/// A queued native advancement which waits for each elapsed continuation.
#[must_use = "poll the prepared advancement to move virtual time"]
pub struct PreparedClockAdvance {
    /// Clock whose advancement queue owns this operation.
    clock: PreparedTestClock,
    /// Admitted advancement slot, cleared when finished or retired.
    entry: Option<AdvanceRef>,
    /// Requested distance from the time this advancement becomes active.
    duration: Duration,
    /// Cutoff fixed on the first poll that owns clock progression.
    target: Option<Duration>,
    /// Whether a previously issued tick must acknowledge its continuation.
    awaiting: bool,
}

impl PreparedClockAdvance {
    /// Retire the queue entry and notify the next admitted advancement.
    fn finish(&mut self) {
        if let Some(entry) = self.entry.take() {
            let next = self.clock.remove_advance(entry.id());
            let retired = entry.take_wake();
            drop(entry);
            let _ = invoke_wake(next);
            drop(retired);
        }
    }
}

impl Future for PreparedClockAdvance {
    type Output = Result<(), PreparedClockError>;

    fn poll(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        let this = self.get_mut();
        loop {
            let Some(entry) = this.entry.as_ref() else {
                return Poll::Ready(Ok(()));
            };
            if !entry.register(cx) && this.awaiting {
                return Poll::Pending;
            }
            this.awaiting = false;
            match this
                .clock
                .select_due(entry, &mut this.target, this.duration)
            {
                Ok(Selection::Queued) => return Poll::Pending,
                Ok(Selection::Complete) => {
                    this.finish();
                    return Poll::Ready(Ok(()));
                }
                Ok(Selection::Due { wake, abandoned }) => {
                    this.awaiting = true;
                    drop(abandoned);
                    if let Err(error) = invoke_wake(wake) {
                        this.finish();
                        return Poll::Ready(Err(error.into()));
                    }
                }
                Err(error) => {
                    this.finish();
                    return Poll::Ready(Err(error));
                }
            }
        }
    }
}

impl Drop for PreparedClockAdvance {
    fn drop(&mut self) {
        self.finish();
    }
}
