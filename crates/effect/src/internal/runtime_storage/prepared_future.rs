//! Checked leaf storage beneath the existing interpreter. Both the pending frame
//! and its completion transition are physically acquired before factory invocation.
use super::{Consume, Once, Pending};
use crate::Exit;
use crate::internal::runtime::{Finish, Step};
use crate::memory::{FramePool, FrameReservation, MemoryError};
use std::future::Future;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::pin::Pin;
use std::task::{Context, Poll};

/// Ownership used to publish or observe terminal completion.
struct Completion<A: Send + 'static, E: Send + 'static> {
    // Keep terminal callback guards through user outcome destruction.
    /// Owned exit retained for transfer to the next consumer.
    outcome: Exit<A, E>,
    /// Continuation that receives the completed operation outcome.
    finish: Finish<A, E>,
}
impl<A: Send + 'static, E: Send + 'static> Consume<(), Step> for Completion<A, E> {
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, (): ()) -> Step {
        self.finish.call(self.outcome).unwrap_or(Step::Done)
    }
}
/// Owned outcome waiting for the next settlement phase.
struct PendingExit<F, A: Send + 'static, E: Send + 'static> {
    /// Future retained until the active step can make progress.
    pending: F,
    /// Continuation that receives the completed operation outcome.
    finish: Option<Finish<A, E>>,
    /// Completion result or retained notification authority.
    completion: Option<FrameReservation<'static, Completion<A, E>>>,
    /// Optional reservation for a panic diagnostic from this operation.
    panic: Option<crate::PreparedPanicReservation>,
}
impl<F: Future<Output = Exit<A, E>> + Send + 'static, A: Send + 'static, E: Send + 'static> Future
    for PendingExit<F, A, E>
{
    /// Value returned when the operation completes.
    type Output = Step;
    /// Poll the active state, retaining unfinished work for the next wake.
    fn poll(self: Pin<&mut Self>, context: &mut Context<'_>) -> Poll<Step> {
        // SAFETY: PendingExit is pinned in its private initialized cell. Only
        // pending is projected as pinned; the Option control fields are Unpin and
        // may be taken. No path moves F after its first placement/poll.
        let this = unsafe { self.get_unchecked_mut() };
        let outcome = match catch_unwind(AssertUnwindSafe(|| {
            // SAFETY: same stable F field, exclusively polled through this frame.
            unsafe { Pin::new_unchecked(&mut this.pending).poll(context) }
        })) {
            Ok(Poll::Pending) => return Poll::Pending,
            Ok(Poll::Ready(outcome)) => outcome,
            Err(payload) => Exit::Die(crate::internal::runtime::panic_defect(
                this.panic.take(),
                payload,
            )),
        };
        match (this.finish.take(), this.completion.take()) {
            (Some(finish), Some(reservation)) => Poll::Ready(Step::More(Once::prepared(
                reservation,
                Completion { outcome, finish },
            ))),
            // The evaluator never repolls a completed frame. Retain its existing
            // missing-outcome invariant behavior if an internal caller violates it.
            (Some(_) | None, None) | (None, Some(_)) => Poll::Ready(Step::Done),
        }
    }
}

/// Uninitialized concrete pending/completion ownership acquired as one rollback
/// bundle. It can be held across resource acquisition; start cannot need capacity.
pub struct FutureReservation<F, A, E>
where
    F: Future<Output = Exit<A, E>> + Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
{
    /// Completion result or retained notification authority.
    completion: FrameReservation<'static, Completion<A, E>>,
    /// Future retained until the active step can make progress.
    pending: FrameReservation<'static, PendingExit<F, A, E>>,
    /// Optional reservation for a panic diagnostic from this operation.
    panic: Option<crate::PreparedPanicReservation>,
}
impl<F, A, E> FutureReservation<F, A, E>
where
    F: Future<Output = Exit<A, E>> + Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
{
    /// Compute the layouts needed to reserve the concrete backing.
    pub(crate) const fn layouts() -> (std::alloc::Layout, std::alloc::Layout) {
        (
            std::alloc::Layout::new::<PendingExit<F, A, E>>(),
            std::alloc::Layout::new::<Completion<A, E>>(),
        )
    }
    /// Admit the concrete backing required by this operation.
    pub(crate) fn reserve(pool: &FramePool<'static>) -> Result<Self, MemoryError> {
        let completion = pool.reserve::<Completion<A, E>>()?;
        let pending = pool.reserve::<PendingExit<F, A, E>>()?;
        Ok(Self {
            completion,
            pending,
            panic: None,
        })
    }
    /// Attach a panic reservation before starting the prepared future.
    pub(crate) fn with_panic(mut self, panic: Option<crate::PreparedPanicReservation>) -> Self {
        self.panic = panic;
        self
    }
    /// Publish the completed operation and notify its consumer.
    pub(crate) fn complete(self, outcome: Exit<A, E>, finish: Finish<A, E>) -> Step {
        Step::More(Once::prepared(
            self.completion,
            Completion { outcome, finish },
        ))
    }
    /// Start the operation with its admitted state.
    pub(crate) fn start(self, factory: impl FnOnce() -> F, finish: Finish<A, E>) -> Step {
        self.start_with(factory, finish, false)
    }
    /// Initialize a future for nested evaluation using the reserved context.
    pub(crate) fn start_composed(self, factory: impl FnOnce() -> F, finish: Finish<A, E>) -> Step {
        self.start_with(factory, finish, true)
    }
    /// Start the reserved future or publish a defect returned by its factory.
    pub(crate) fn start_try(
        self,
        factory: impl FnOnce() -> Result<F, crate::Defect>,
        finish: Finish<A, E>,
    ) -> Step {
        self.start_result_with(factory, finish, false)
    }
    /// Start the reserved future using the selected suspension mode.
    fn start_with(self, factory: impl FnOnce() -> F, finish: Finish<A, E>, composed: bool) -> Step {
        self.start_result_with(|| Ok(factory()), finish, composed)
    }
    /// Invoke the factory and initialize its future, publishing an early defect on refusal.
    fn start_result_with(
        self,
        factory: impl FnOnce() -> Result<F, crate::Defect>,
        finish: Finish<A, E>,
        composed: bool,
    ) -> Step {
        let Self {
            completion,
            pending,
            panic,
        } = self;
        match catch_unwind(AssertUnwindSafe(factory)) {
            Ok(Ok(future)) => {
                let pending = Pending::prepared(
                    pending,
                    PendingExit {
                        pending: future,
                        finish: Some(finish),
                        completion: Some(completion),
                        panic,
                    },
                );
                if composed {
                    Step::Composed(pending)
                } else {
                    Step::Suspended(pending)
                }
            }
            Ok(Err(defect)) => Step::More(Once::prepared(
                completion,
                Completion {
                    finish,
                    outcome: Exit::Die(defect),
                },
            )),
            Err(payload) => Step::More(Once::prepared(
                completion,
                Completion {
                    finish,
                    outcome: Exit::Die(crate::internal::runtime::panic_defect(panic, payload)),
                },
            )),
        }
    }
}

/// Place the concrete future and its matching polling function into reserved frame storage.
pub fn prepare_future<F, A, E>(
    pool: &FramePool<'static>,
    factory: impl FnOnce() -> F,
    finish: Finish<A, E>,
) -> Result<Step, (MemoryError, Finish<A, E>)>
where
    F: Future<Output = Exit<A, E>> + Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
{
    match FutureReservation::<F, A, E>::reserve(pool) {
        Ok(reservation) => Ok(reservation.start(factory, finish)),
        Err(error) => Err((error, finish)),
    }
}

/// A future that drives an inner interpreter owns its continuation across Pending.
pub fn prepare_composed_future<F, A, E>(
    pool: &FramePool<'static>,
    factory: impl FnOnce() -> F,
    finish: Finish<A, E>,
) -> Result<Step, (MemoryError, Finish<A, E>)>
where
    F: Future<Output = Exit<A, E>> + Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
{
    match FutureReservation::<F, A, E>::reserve(pool) {
        Ok(reservation) => Ok(reservation.start_composed(factory, finish)),
        Err(error) => Err((error, finish)),
    }
}
