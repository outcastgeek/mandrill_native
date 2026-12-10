//! Typed region storage for the selected Tokio timer payload.

use effect::__private::prepared_graph::FutureContext;
use effect::memory::{
    Bytes, FramePool, FrameReservation, MemoryError, PinnedValue, PreparedMemory, RegionId,
};
use effect::{ClockError, ClockTick};
use futures_util::future::{Either, select};
use std::alloc::Layout;
use std::future::Future;
use std::num::NonZeroUsize;
use std::pin::{Pin, pin};
use std::sync::{Arc, Weak};
use std::task::{Context, Poll};
use std::time::{Duration, Instant};
use tokio::runtime::Runtime;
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
    runtime: Arc<Runtime>,
    /// Monotonic origin used to report elapsed time from adapter construction.
    origin: Instant,
}

/// An opaque, process-local deadline in the supplying Tokio runtime's time domain.
/// It does not reserve a timer frame or keep the runtime running.
pub struct PreparedTokioDeadline {
    /// Opaque deadline instant in the supplying Tokio runtime’s time domain.
    instant: TokioInstant,
    /// Selected native runtime owner; its lifetime covers admitted work and timer retirement.
    runtime: Weak<Runtime>,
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
        runtime: Arc<Runtime>,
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
    /// Returns [`ClockError::Overflow`] if the deadline cannot be represented.
    pub fn deadline_after(&self, duration: Duration) -> Result<PreparedTokioDeadline, ClockError> {
        let _entered = self.runtime.enter();
        let instant = TokioInstant::now()
            .checked_add(duration)
            .ok_or(ClockError::Overflow)?;
        Ok(PreparedTokioDeadline {
            instant,
            runtime: Arc::downgrade(&self.runtime),
        })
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
        // The Weak keeps the Arc allocation from being reused even after the
        // original runtime has shut down. No runtime is retained by the token.
        if !std::ptr::eq(deadline.runtime.as_ptr(), Arc::as_ptr(&self.runtime)) {
            return Err(MemoryError::UnsupportedRunContract.into());
        }
        self.reserve_wait(WaitDeadline::Absolute(deadline.instant))
    }

    /// Reserve a native Sleep frame before publishing a wait, retaining the runtime until timer retirement.
    fn reserve_wait(
        &self,
        deadline: WaitDeadline,
    ) -> Result<PreparedTokioSleep, PreparedTokioClockError> {
        let frame = self.timers.reserve::<Sleep>()?;
        Ok(PreparedTokioSleep {
            timer: Timer::Reserved(frame),
            runtime: Some(Arc::clone(&self.runtime)),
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
    runtime: Option<Arc<Runtime>>,
    /// Relative or absolute deadline used when initializing the native timer.
    deadline: WaitDeadline,
}

// Moving the wait moves only an empty reservation or a pinned storage handle.
impl Unpin for PreparedTokioSleep {}

impl PreparedTokioSleep {
    /// Wait using the enclosing prepared graph's admitted cancellation listener.
    /// Cancellation wins both before attempting native work and if it races
    /// with a ready timer. The graph lends the listener for this wait.
    ///
    /// # Errors
    /// Returns `ClockError::Interrupted` on cancellation, `ClockError::Overflow`
    /// if a relative deadline cannot be represented, or a memory error if the
    /// timer's reserved state is invalid.
    pub async fn with_context<E: Send + 'static>(
        self,
        context: &mut FutureContext<E>,
    ) -> Result<ClockTick, PreparedTokioClockError> {
        if context.is_requested() {
            return Err(ClockError::Interrupted.into());
        }
        let outcome = {
            let cancelled = pin!(context.cancelled());
            match select(cancelled, self).await {
                Either::Left((_, timer)) => {
                    drop(timer);
                    return Err(ClockError::Interrupted.into());
                }
                Either::Right((outcome, _)) => outcome,
            }
        };
        if outcome.is_ok() && context.is_requested() {
            Err(ClockError::Interrupted.into())
        } else {
            outcome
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
