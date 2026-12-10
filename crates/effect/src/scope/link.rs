//! Ownership links for the scope phase and close engine. Scope joins reserve
//! their observer and pending transition before waiting.
use super::{DrainGuard, Inner, Phase, Scope, ScopeCloseStatus, drain_prepared};
use crate::Exit;
use crate::internal::runtime::{self, Finish, Step};
use crate::internal::runtime_storage::Pending;
use crate::memory::{FramePool, FrameReservation, MemoryError, SharedSlot};
use std::future::Future;
use std::pin::Pin;
use std::sync::Arc;
use std::task::{Context, Poll};

/// Close waiter and pending transition reserved before joining another canonical drain.
pub(in crate::scope) struct PreparedJoin<A: Send + 'static, E: Send + 'static> {
    /// Pre-admitted pending-future storage or concrete future-type witness.
    pending: FrameReservation<'static, CloseJoin<A, E>>,
    /// Physically reserved observation of canonical scope close status.
    wait: super::prepared::PreparedCloseWait<E>,
}

/// Pending close future retaining the original outcome and its continuation until readiness.
struct CloseJoin<A: Send + 'static, E: Send + 'static> {
    /// Physically reserved observation of canonical scope close status.
    wait: super::prepared::PreparedCloseWait<E>,
    /// Primary outcome and one-shot continuation retained while close is pending.
    completion: Option<(Exit<A, E>, Finish<A, E>)>,
}

// The fields stay owned by the join, and polling never pins the outcome.
impl<A: Send + 'static, E: Send + 'static> Unpin for CloseJoin<A, E> {}

impl<A: Send + 'static, E: Send + 'static> Future for CloseJoin<A, E> {
    /// Terminal `Step` value produced when this future becomes ready.
    type Output = Step;

    /// Waits for canonical scope close, then invokes the retained continuation with the unchanged primary outcome.
    fn poll(self: Pin<&mut Self>, context: &mut Context<'_>) -> Poll<Step> {
        let this = self.get_mut();
        if Pin::new(&mut this.wait).poll(context).is_pending() {
            return Poll::Pending;
        }
        Poll::Ready(match this.completion.take() {
            Some((primary, finish)) => runtime::finish(finish, primary),
            None => Step::Done,
        })
    }
}

impl<A: Send + 'static, E: Send + 'static> PreparedJoin<A, E> {
    /// Transfers the admitted join and original outcome into its already-reserved pending frame.
    pub(in crate::scope) fn start(self, primary: Exit<A, E>, finish: Finish<A, E>) -> Step {
        Step::Suspended(Pending::prepared(
            self.pending,
            CloseJoin {
                wait: self.wait,
                completion: Some((primary, finish)),
            },
        ))
    }
}

/// System or counted-prepared ownership of the same canonical scope phase/close engine.
pub(super) enum ScopeLink<E: Send + 'static> {
    /// Ordinary shared backing retaining its existing allocation and ownership behavior.
    System(
        /** Owned payload whose lifetime is retained by this variant or adapter. */ Arc<Inner<E>>,
    ),
    /// Counted prepared backing retaining the selected physical generation.
    Prepared(
        /** Owned payload whose lifetime is retained by this variant or adapter. */
        SharedSlot<'static, Inner<E>>,
    ),
}
impl<E: Send + 'static> ScopeLink<E> {
    /// Borrows the canonical scope state retained by this ownership adapter.
    pub(super) fn inner(&self) -> &Inner<E> {
        match self {
            Self::System(inner) => inner,
            Self::Prepared(inner) => inner,
        }
    }
    /// Publishes the canonical cleanup outcome through the shared scope settlement engine.
    pub(super) fn settle(&self, outcome: Exit<(), E>) {
        Scope::<E>::settle_inner(self.inner(), outcome);
    }
    /// Observes the current canonical close phase without claiming the cleanup outcome.
    pub(super) fn status(&self) -> ScopeCloseStatus {
        Scope::<E>::status_inner(self.inner())
    }
    /// Claim canonical close work once. Storage adapters consume this SAME
    /// phase transition/DrainGuard; a failed claim retains the link for joining.
    pub(super) fn begin_close(self) -> Result<DrainGuard<E>, Self> {
        let work = {
            let mut state = self.inner().state.lock();
            match state.phase {
                Phase::Open => {
                    state.phase = Phase::Closing;
                    Some(std::mem::take(&mut state.finalizers))
                }
                Phase::Closing | Phase::Closed => None,
            }
        };
        match work {
            Some(work) => Ok(DrainGuard {
                scope: self,
                work,
                settled: false,
            }),
            None => Err(self),
        }
    }
    /// Claims canonical draining if still open, otherwise joins the existing close with the retained primary outcome.
    pub(super) fn join_close_prepared<A: Send + 'static>(
        self,
        primary: Exit<A, E>,
        finish: Finish<A, E>,
        buffer: crate::CleanupFailures<E>,
        join: impl FnOnce(Self, Exit<A, E>, Finish<A, E>) -> Step,
    ) -> Step {
        match self.begin_close() {
            Ok(guard) => drain_prepared(
                guard,
                primary,
                crate::PreparedCleanupAccumulator::from_reserved(Exit::Success(()), buffer),
                finish,
            ),
            Err(scope) => join(scope, primary, finish),
        }
    }
    /// Finishes immediately if already closed; otherwise reserves and starts a close join, mapping reservation refusal explicitly.
    pub(in crate::scope) fn join_existing_prepared<A: Send + 'static>(
        self,
        primary: Exit<A, E>,
        finish: Finish<A, E>,
        frames: &FramePool<'static>,
        refuse: impl FnOnce(MemoryError) -> Exit<A, E>,
    ) -> Step {
        if Scope::<E>::closed_status(self.inner()).is_some() {
            return runtime::finish(finish, primary);
        }
        match self.reserve_prepared_join(frames) {
            Ok(join) => join.start(primary, finish),
            Err(error) => runtime::finish(finish, refuse(error)),
        }
    }

    /// Retains scope identity and reserves both the waiter and pending join transition before waiting.
    pub(in crate::scope) fn reserve_prepared_join<A: Send + 'static>(
        &self,
        frames: &FramePool<'static>,
    ) -> Result<PreparedJoin<A, E>, MemoryError> {
        let scope = match self {
            Self::System(inner) => Self::System(Arc::clone(inner)),
            Self::Prepared(inner) => Self::Prepared(inner.try_clone()?),
        };
        Ok(PreparedJoin {
            pending: frames.reserve()?,
            wait: super::prepared::PreparedCloseWait::prepare_join(scope, frames)?,
        })
    }
}
