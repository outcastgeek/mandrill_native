use effect::{Cancellation, Clock, ClockError, ClockFuture, ClockTick};
use effect::memory::{FramePool, MemoryError};
use std::future::{Future, poll_fn};
use std::pin::pin;
use std::sync::{
    Arc, Mutex,
    atomic::{AtomicBool, Ordering},
};
use std::task::{Poll, Waker};
use std::thread::{self, JoinHandle, Thread};
use std::time::{Duration, Instant};

/// Shared timer state connecting the native thread and its waiting future.
struct Signal {
    /// Set when the worker reaches the selected deadline.
    elapsed: AtomicBool,
    /// Set when the future retires and the worker should stop.
    stopped: AtomicBool,
    /// Pending scheduler wake taken by the timer at the deadline.
    waker: Mutex<Option<Waker>>,
}

/// Owns the native timer thread for the duration of the sleep.
struct TimerWorker {
    /// Signal through which retirement asks the timer thread to stop.
    signal: Arc<Signal>,
    /// Thread reference used to wake a parked worker early.
    thread: Thread,
    /// Join handle consumed when the sleep retires.
    handle: Option<JoinHandle<()>>,
}

impl Drop for TimerWorker {
    /// Requests the worker stop, unparks it, and joins it before returning.
    fn drop(&mut self) {
        self.signal.stopped.store(true, Ordering::Release);
        self.thread.unpark();
        if let Some(handle) = self.handle.take() {
            let _ = handle.join();
        }
    }
}

/// Consumer-authored monotonic clock whose native timer worker is joined on retirement.
pub struct HostClock {
    /// Monotonic reference point for this clock's elapsed durations.
    origin: Instant,
}

impl HostClock {
    /// Start a fixture clock whose elapsed time is measured from construction.
    pub fn new() -> Self {
        Self {
            origin: Instant::now(),
        }
    }
}

impl Clock for HostClock {
    /// Returns the monotonic time elapsed since the fixture clock was created.
    fn now(&self) -> Duration {
        self.origin.elapsed()
    }

    /// Sleeps in a prepared frame and joins the timer after elapsed, interrupted, or abandoned work.
    fn sleep(&self, duration: Duration, cancellation: Cancellation, frames: Option<&FramePool<'static>>) -> Result<ClockFuture, MemoryError> {
        ClockFuture::in_frames(frames.ok_or(MemoryError::MissingRuntimeStorage)?, async move {
            if cancellation.is_requested() {
                return Err(ClockError::Interrupted);
            }
            let deadline = Instant::now()
                .checked_add(duration)
                .ok_or(ClockError::Overflow)?;
            let signal = Arc::new(Signal {
                elapsed: AtomicBool::new(false),
                stopped: AtomicBool::new(false),
                waker: Mutex::new(None),
            });
            let worker_signal = Arc::clone(&signal);
            let handle = thread::spawn(move || {
                while !worker_signal.stopped.load(Ordering::Acquire) {
                    let remaining = deadline.saturating_duration_since(Instant::now());
                    if remaining.is_zero() {
                        worker_signal.elapsed.store(true, Ordering::Release);
                        if let Some(waker) = worker_signal
                            .waker
                            .lock()
                            .unwrap_or_else(std::sync::PoisonError::into_inner)
                            .take()
                        {
                            waker.wake();
                        }
                        return;
                    }
                    thread::park_timeout(remaining);
                }
            });
            let worker = TimerWorker {
                signal: Arc::clone(&signal),
                thread: handle.thread().clone(),
                handle: Some(handle),
            };
            let cancelled = cancellation.cancelled();
            let mut cancelled = pin!(cancelled);
            let result = poll_fn(|context| {
                if cancelled.as_mut().poll(context).is_ready() {
                    return Poll::Ready(Err(ClockError::Interrupted));
                }
                if signal.elapsed.load(Ordering::Acquire) {
                    return Poll::Ready(Ok(ClockTick::elapsed()));
                }
                *signal
                    .waker
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner) =
                    Some(context.waker().clone());
                if signal.elapsed.load(Ordering::Acquire) {
                    Poll::Ready(Ok(ClockTick::elapsed()))
                } else {
                    Poll::Pending
                }
            })
            .await;
            drop(worker);
            result
        })
    }
}
