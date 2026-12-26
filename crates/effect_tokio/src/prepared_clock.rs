//! Typed region storage for the selected Tokio timer payload.

use crate::{RuntimeOwner, WeakRuntimeOwner};
use effect::__private::prepared_graph::FutureContext;
use effect::memory::{
    Bytes, FramePool, FrameReservation, MemoryError, PinnedValue, PreparedMemory, RegionId,
};
use effect::{ClockError, ClockTick};
use std::alloc::Layout;
use std::future::Future;
use std::num::NonZeroUsize;
use std::pin::Pin;
use std::task::{Context, Poll};
use std::time::{Duration, Instant};
use tokio::time::{Instant as TokioInstant, Sleep};

/// Refusal at the physical frame or clock-provider boundary.
#[derive(Debug)]
pub enum PreparedTokioClockError {
    /// The selected timer backing could not admit another wait.
    Memory(#[doc = "Original typed cause retained for this failure."] MemoryError),
    /// Cancellation or a checked deadline overflow.
    Clock(#[doc = "Original typed cause retained for this failure."] ClockError),
}

impl From<MemoryError> for PreparedTokioClockError {
    /// Wrap the source value in its corresponding adapter representation without discarding its error or ownership information.
    fn from(error: MemoryError) -> Self {
        Self::Memory(error)
    }
}

impl From<ClockError> for PreparedTokioClockError {
    /// Wrap the source value in its corresponding adapter representation without discarding its error or ownership information.
    fn from(error: ClockError) -> Self {
        Self::Clock(error)
    }
}

/// Tokio timer adapter providing real fixed storage for native Sleep values.
///
/// The supplied runtime owns its time driver and other Tokio resources.
/// Keep the runtime alive until admitted waits settle, and enable its time driver
/// as for the ordinary Tokio clock.
pub struct PreparedTokioClock {
    /// Prepared frame pool storing real pinned Tokio Sleep payloads.
    timers: FramePool<'static>,
    /// Selected native runtime owner; its lifetime covers admitted work and timer retirement.
    runtime: RuntimeOwner,
    /// Monotonic origin used to report elapsed time from adapter construction.
    origin: Instant,
}

/// An opaque, process-local deadline in the supplying Tokio runtime's time domain.
/// It does not reserve a timer frame or keep the runtime running.
pub struct PreparedTokioDeadline {
    /// Opaque deadline instant in the supplying Tokio runtime’s time domain.
    instant: TokioInstant,
    /// Non-owning identity handle for the supplying runtime.
    runtime: WeakRuntimeOwner,
}

impl PreparedTokioDeadline {
    /// Compare against the clock that fixed this instant, including paused
    /// time. `None` means that runtime has already been dropped.
    #[must_use]
    pub fn has_elapsed(&self) -> Option<bool> {
        let runtime = self.runtime.upgrade()?;
        let _entered = runtime.enter();
        Some(TokioInstant::now() >= self.instant)
    }
}

impl PreparedTokioClock {
    /// Exact compile-time `Layout` of one pinned regional `tokio::time::Sleep` timer frame.
    #[must_use]
    pub const fn frame_layout() -> Layout {
        Layout::new::<Sleep>()
    }

    /// Physical timer frame demand excluding region allocator overhead and the
    /// enclosing graph's independent cancellation listener storage.
    ///
    /// # Errors
    /// Returns a memory error if the frame storage layout cannot be represented.
    pub fn storage_bytes(timers: NonZeroUsize) -> Result<Bytes, MemoryError> {
        FramePool::storage_bytes(timers.get(), Layout::new::<Sleep>())
    }

    /// Provision fixed native timer frames in the selected region and establish this clock’s monotonic origin.
    pub(super) fn prepare(
        runtime: RuntimeOwner,
        memory: &PreparedMemory<'static>,
        region: RegionId,
        timers: NonZeroUsize,
    ) -> Result<Self, MemoryError> {
        Self::storage_bytes(timers)?;
        Ok(Self {
            timers: memory.frames(region, timers.get(), Layout::new::<Sleep>())?,
            runtime,
            origin: Instant::now(),
        })
    }

    /// Observe elapsed monotonic time since this adapter was prepared.
    #[must_use]
    pub fn now(&self) -> Duration {
        self.origin.elapsed()
    }

    /// Observe the supplied runtime's Tokio time now and fix a deadline
    /// `duration` later. Call before any work that should count toward the wait.
    /// A paused runtime's time advances only as Tokio drives or advances it.
    ///
    /// # Errors
    /// Returns [`ClockError::Overflow`] if the deadline cannot be represented,
    /// or a [`MemoryError`] if a regional runtime owner cannot create a weak handle.
    pub fn deadline_after(
        &self,
        duration: Duration,
    ) -> Result<PreparedTokioDeadline, PreparedTokioClockError> {
        let runtime = self.runtime.downgrade()?;
        let _entered = self.runtime.enter();
        let instant = TokioInstant::now()
            .checked_add(duration)
            .ok_or(ClockError::Overflow)?;
        Ok(PreparedTokioDeadline { instant, runtime })
    }

    /// Reserve the actual native timer frame. Polling establishes the deadline
    /// and constructs the timer under the supplied runtime.
    ///
    /// # Errors
    /// Returns a memory error if no timer frame can be reserved. Deadline overflow
    /// is reported when the reserved wait is polled.
    pub fn reserve_sleep(
        &self,
        duration: Duration,
    ) -> Result<PreparedTokioSleep, PreparedTokioClockError> {
        self.reserve_wait(WaitDeadline::Relative(duration))
    }

    /// Reserve a native timer frame for an already observed deadline. Polling
    /// constructs the timer for that exact instant, even if it has already
    /// passed. The deadline must come from a clock backed by the same supplied
    /// runtime.
    ///
    /// # Errors
    /// Returns `MemoryError::UnsupportedRunContract` for a foreign runtime before
    /// reserving a timer frame, or a memory error if no timer frame is available.
    pub fn reserve_sleep_until(
        &self,
        deadline: &PreparedTokioDeadline,
    ) -> Result<PreparedTokioSleep, PreparedTokioClockError> {
        if !deadline.runtime.matches_owner(&self.runtime) {
            return Err(MemoryError::UnsupportedRunContract.into());
        }
        self.reserve_wait(WaitDeadline::Absolute(deadline.instant))
    }

    /// Reserve a native Sleep frame before publishing a wait, retaining the runtime until timer retirement.
    fn reserve_wait(
        &self,
        deadline: WaitDeadline,
    ) -> Result<PreparedTokioSleep, PreparedTokioClockError> {
        let runtime = self.runtime.try_clone()?;
        let frame = self.timers.reserve::<Sleep>()?;
        Ok(PreparedTokioSleep {
            timer: Timer::Reserved(frame),
            runtime: Some(runtime),
            deadline,
        })
    }
}

/// Deadline specification retained until the reserved Tokio timer is initialized.
enum WaitDeadline {
    /// Establish a deadline this duration after the timer’s first poll.
    Relative(#[doc = "Delay measured from the reserved timer’s first poll."] Duration),
    /// Use an already observed native deadline without resetting its elapsed budget.
    Absolute(
        #[doc = "Previously observed deadline in the supplying runtime’s time domain."]
        TokioInstant,
    ),
}

/// Lifecycle of a native timer frame from reservation through pinned execution to retirement.
enum Timer {
    /// Own an unused timer frame that has not registered native work.
    Reserved(
        #[doc = "Exclusive unused frame retained until initialization or reservation rollback."]
        FrameReservation<'static, Sleep>,
    ),
    /// Own a pinned native timer registered with the supplied runtime.
    Running(
        #[doc = "Pinned native Sleep retained until completion or withdrawal."]
        PinnedValue<'static, Sleep>,
    ),
    /// Timer backing has retired and no native wait remains.
    Complete,
}

/// An affine native timer. The real Tokio Sleep remains pinned in its region
/// until completion or withdrawal. Dropping it deregisters an active timer.
#[must_use = "drive or retire the prepared Tokio wait"]
pub struct PreparedTokioSleep {
    // Any native timer is destroyed before its owning runtime.
    /// Reserved, running, or retired native timer frame.
    timer: Timer,
    /// Selected native runtime owner; its lifetime covers admitted work and timer retirement.
    runtime: Option<RuntimeOwner>,
    /// Relative or absolute deadline used when initializing the native timer.
    deadline: WaitDeadline,
}

// Moving the wait moves only an empty reservation or a pinned storage handle.
impl Unpin for PreparedTokioSleep {}

/// Named future driving a `PreparedTokioSleep` against an enclosing `FutureContext`.
#[must_use = "drive or retire the prepared Tokio wait"]
pub struct PreparedTokioSleepWithContext<'a, E: Send + 'static> {
    /// Reserved or running Tokio timer retired immediately upon cancellation or completion.
    sleep: Option<PreparedTokioSleep>,
    /// Enclosing prepared graph context lending its pre-admitted cancellation listener.
    context: &'a mut FutureContext<E>,
}

impl<E: Send + 'static> Unpin for PreparedTokioSleepWithContext<'_, E> {}

impl<E: Send + 'static> Future for PreparedTokioSleepWithContext<'_, E> {
    type Output = Result<ClockTick, PreparedTokioClockError>;

    fn poll(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        let this = self.get_mut();
        if this.context.is_requested() || this.context.poll_cancelled(cx).is_ready() {
            drop(this.sleep.take());
            return Poll::Ready(Err(ClockError::Interrupted.into()));
        }
        let Some(sleep) = this.sleep.as_mut() else {
            return Poll::Ready(Err(MemoryError::UnsupportedRunContract.into()));
        };
        match Pin::new(sleep).poll(cx) {
            Poll::Pending => Poll::Pending,
            Poll::Ready(outcome) => {
                drop(this.sleep.take());
                if outcome.is_ok() && this.context.is_requested() {
                    Poll::Ready(Err(ClockError::Interrupted.into()))
                } else {
                    Poll::Ready(outcome)
                }
            }
        }
    }
}

impl PreparedTokioSleep {
    /// Wait using the enclosing prepared graph's admitted cancellation listener.
    /// Cancellation wins both before attempting native work and if it races
    /// with a ready timer. The graph lends the listener for this wait.
    pub const fn with_context<E: Send + 'static>(
        self,
        context: &mut FutureContext<E>,
    ) -> PreparedTokioSleepWithContext<'_, E> {
        PreparedTokioSleepWithContext {
            sleep: Some(self),
            context,
        }
    }

    /// Initialize the reserved Sleep in place under its runtime, checking relative deadline overflow before registration.
    fn start(&mut self) -> Result<(), PreparedTokioClockError> {
        let Timer::Reserved(frame) = std::mem::replace(&mut self.timer, Timer::Complete) else {
            return Err(MemoryError::UnsupportedRunContract.into());
        };
        let runtime = self
            .runtime
            .as_ref()
            .ok_or(MemoryError::UnsupportedRunContract)?;
        let timer = {
            let _entered = runtime.enter();
            let deadline = match self.deadline {
                WaitDeadline::Relative(duration) => TokioInstant::now()
                    .checked_add(duration)
                    .ok_or(ClockError::Overflow)?,
                WaitDeadline::Absolute(instant) => instant,
            };
            tokio::time::sleep_until(deadline)
        };
        self.timer = Timer::Running(frame.initialize(timer));
        Ok(())
    }

    /// Destroy the native timer before releasing the retained runtime owner.
    fn retire(&mut self) {
        self.timer = Timer::Complete;
        drop(self.runtime.take());
    }
}

impl Future for PreparedTokioSleep {
    /// Completion value produced by polling this prepared future.
    type Output = Result<ClockTick, PreparedTokioClockError>;

    /// Advance the pinned native operation and return its terminal value only when the underlying future is ready.
    fn poll(self: Pin<&mut Self>, context: &mut Context<'_>) -> Poll<Self::Output> {
        let this = self.get_mut();
        if matches!(this.timer, Timer::Reserved(_))
            && let Err(error) = this.start()
        {
            this.retire();
            return Poll::Ready(Err(error));
        }
        let Timer::Running(timer) = &mut this.timer else {
            return Poll::Ready(Err(MemoryError::UnsupportedRunContract.into()));
        };
        match timer.as_pin_mut().poll(context) {
            Poll::Pending => Poll::Pending,
            Poll::Ready(()) => {
                this.retire();
                Poll::Ready(Ok(ClockTick::elapsed()))
            }
        }
    }
}
