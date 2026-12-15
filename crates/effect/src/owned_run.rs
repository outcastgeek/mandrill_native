//! Separation of an execution owner from result observers.

use crate::LibraryDefect;
use crate::internal::destruction::MetadataLock;
use crate::memory::{FramePool, MemoryError, RuntimeFrame, SharedFrameValue};
use crate::{Defect, Exit};
use futures_util::task::AtomicWaker;
use std::future::Future;
use std::pin::Pin;
use std::task::{Context, Poll};

/// Type alias for run future in owned run.
///
/// # Type parameters
/// - `A`: Application value type.
/// - `E`: Domain-error type.
type PollRun<A, E> = fn(&mut RuntimeFrame, &mut Context<'_>) -> Poll<Exit<A, E>>;

/// Type-erased pending future retaining its actual stable execution frame.
struct RunFuture<A, E> {
    /// Owned frame initialized with the exact future type.
    frame: RuntimeFrame,
    /// Poll dispatcher paired with that concrete future at construction.
    poll: PollRun<A, E>,
}

impl<A, E> RunFuture<A, E> {
    /// Dispatch polling to the future stored at the stable frame address.
    fn poll(&mut self, context: &mut Context<'_>) -> Poll<Exit<A, E>> {
        (self.poll)(&mut self.frame, context)
    }
}

/// Typed completion used by owned run.
///
/// # Type parameters
/// - `A`: Application value type.
/// - `E`: Domain-error type.
struct Completion<A, E> {
    /// Terminal outcome published once and moved to one observer.
    outcome: MetadataLock<Option<Exit<A, E>>>,
    /// Waker registered by the outcome observer.
    observer: AtomicWaker,
}

impl<A, E> Completion<A, E> {
    /// Create an unpublished completion cell with no observer registered.
    const fn new() -> Self {
        Self {
            outcome: MetadataLock::new(None),
            observer: AtomicWaker::new(),
        }
    }

    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `outcome` (`Exit<A, E>`): Complete terminal outcome, including expected errors and cleanup failures.
    ///
    /// # Returns
    /// Type: `()`.
    fn publish(&self, outcome: Exit<A, E>) {
        *self.outcome.lock() = Some(outcome);
        self.observer.wake();
    }

    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    ///
    /// # Returns
    /// Type: `Option<Exit<A, E>>`.
    /// Returns the value when present, or `None`.
    fn take(&self) -> Option<Exit<A, E>> {
        self.outcome.with(Option::take)
    }
}

/// Explicit execution owner, separate from the observer of its result.
///
/// The host must keep polling this driver through settlement. Dropping its
/// observer does not abandon execution. Dropping the driver before settlement
/// reports a defect to its observer and cannot promise asynchronous cleanup.
#[must_use = "keep driving the owned run through settlement"]
///
/// # Type parameters
/// - `A`: Application value type.
/// - `E`: Domain-error type.
pub struct RunDriver<A: Send + 'static, E: Send + 'static> {
    /// Pending execution retired before completion ownership is released.
    pending: Option<RunFuture<A, E>>,
    /// Shared physical completion cell observed by the consumer.
    completion: SharedFrameValue<Completion<A, E>>,
    /// Whether a terminal outcome was already published.
    settled: bool,
}

/// Single-consumer observation of a run's complete outcome, without a Clone
/// or Sync requirement on success/error values. The host retains its driver.
#[must_use = "await the observer to handle the complete run outcome"]
///
/// # Type parameters
/// - `A`: Application value type.
/// - `E`: Domain-error type.
pub struct RunObserver<A: Send + 'static, E: Send + 'static> {
    /// Completion cell retained independently of the host driver.
    completion: SharedFrameValue<Completion<A, E>>,
    /// Whether this observer already moved the terminal outcome.
    consumed: bool,
}

/// Driver and single-consumer observer sharing one completion owner.
type RunPair<A, E> = (RunDriver<A, E>, RunObserver<A, E>);

/// Exact layout of the shared completion cell reserved by `owned_in` for `(A, E)`.
#[must_use]
pub const fn completion_layout<A, E>() -> std::alloc::Layout {
    std::alloc::Layout::new::<Completion<A, E>>()
}

/// Reserve the future and completion storage, returning its driver and outcome observer.
///
/// # Errors
/// Returns the actual frame reservation or shared-owner retention refusal.
pub fn owned_in<A, E, F>(
    frames: &FramePool<'static>,
    pending: F,
) -> Result<RunPair<A, E>, MemoryError>
where
    A: Send + 'static,
    E: Send + 'static,
    F: Future<Output = Exit<A, E>> + Send + 'static,
{
    /// Poll the exact future type installed in the paired reserved runtime frame.
    fn poll_frame<A, E, F>(frame: &mut RuntimeFrame, context: &mut Context<'_>) -> Poll<Exit<A, E>>
    where
        F: Future<Output = Exit<A, E>> + Send + 'static,
    {
        // SAFETY: owned_in pairs this poll function with the exact F at its
        // stable frame address. The driver exclusively borrows it until drop.
        unsafe { Pin::new_unchecked(&mut *frame.pointer().cast::<F>().as_ptr()) }.poll(context)
    }

    let future = frames.reserve::<F>()?;
    let completion = frames.reserve()?.initialize_shared(Completion::new());
    let observer = completion.try_clone()?;
    Ok((
        RunDriver {
            pending: Some(RunFuture {
                frame: future.erase(pending),
                poll: poll_frame::<A, E, F>,
            }),
            completion,
            settled: false,
        },
        RunObserver {
            completion: observer,
            consumed: false,
        },
    ))
}

impl<A: Send + 'static, E: Send + 'static> Future for RunDriver<A, E> {
    /// Type alias for output in owned run.
    type Output = ();

    ///
    /// # Parameters
    /// - `cx` (`&mut Context<'_>`): Rust task context used to register the current waker.
    ///
    /// # Returns
    /// Type: `Poll<()>`.
    /// Returns `Poll<()>`.
    fn poll(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<()> {
        let this = self.get_mut();
        let Some(pending) = &mut this.pending else {
            return Poll::Ready(());
        };
        match pending.poll(cx) {
            Poll::Pending => Poll::Pending,
            Poll::Ready(outcome) => {
                this.settled = true;
                this.pending = None;
                this.completion.value().publish(outcome);
                Poll::Ready(())
            }
        }
    }
}

impl<A: Send + 'static, E: Send + 'static> Drop for RunDriver<A, E> {
    ///
    /// # Returns
    /// Type: `()`.
    fn drop(&mut self) {
        if !self.settled {
            drop(self.pending.take());
            self.completion
                .value()
                .publish(Exit::Die(Defect::from(LibraryDefect::RunDriverDropped)));
        }
    }
}

impl<A: Send + 'static, E: Send + 'static> Future for RunObserver<A, E> {
    /// Type alias for output in owned run.
    type Output = Exit<A, E>;

    ///
    /// # Parameters
    /// - `cx` (`&mut Context<'_>`): Rust task context used to register the current waker.
    ///
    /// # Returns
    /// Type: `Poll<Self::Output>`.
    /// Returns `Poll<Self::Output>`.
    fn poll(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        let this = self.get_mut();
        if this.consumed {
            return Poll::Ready(Exit::Die(Defect::from(LibraryDefect::RunOutcomeConsumed)));
        }
        let completion = this.completion.value();
        completion.observer.register(cx.waker());
        let Some(outcome) = completion.take() else {
            return Poll::Pending;
        };
        this.consumed = true;
        drop(completion.observer.take());
        Poll::Ready(outcome)
    }
}

impl<A: Send + 'static, E: Send + 'static> Drop for RunObserver<A, E> {
    /// Retire the observer waker before releasing completion ownership.
    fn drop(&mut self) {
        drop(self.completion.value().observer.take());
    }
}

#[cfg(test)]
/// Reservation rollback tests for owned run construction.
mod tests {
    use super::*;
    use crate::memory::{Bytes, MemoryPlan, Partition, RegionId};
    use std::alloc::Layout;

    #[test]
    /// Verify failed completion admission releases the already reserved future frame.
    fn completion_refusal_returns_the_reserved_future_frame() -> Result<(), MemoryError> {
        let region = RegionId::named("owned-run-admission-test");
        let capacity = Bytes::new(16 * 1024);
        let memory = MemoryPlan::new(
            capacity,
            &[Partition {
                id: region,
                capacity,
            }],
        )?
        .metadata(region)?
        .prepare()?;
        let frames = memory.frames(region, 1, Layout::new::<Completion<(), ()>>())?;
        let _memory = memory.seal();

        let (result, allocations) = crate::telemetry::counted_test_allocations(|| {
            owned_in(&frames, std::future::ready(Exit::<(), ()>::Success(())))
        });
        assert!(matches!(result, Err(MemoryError::NoSlot)));
        assert_eq!(allocations, 0);
        assert_eq!(frames.active(), 0);
        Ok(())
    }
}
