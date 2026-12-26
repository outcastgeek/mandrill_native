//! One common ownership handoff for dedicated and reusable prepared scopes.
use super::{PreparedScope, PreparedScopeOwner};
use crate::internal::runtime::{self, Context, Finish, Step};
use crate::internal::runtime_storage::{Consume, Once};
use crate::memory::{FramePool, FrameReservation, MemoryError};
use crate::scope::{
    Scope,
    link::{PreparedJoin, ScopeLink},
};
use crate::{Effect, Exit};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::Arc;

/// Complete pre-body scope owner, observer, cleanup-buffer, diagnostic, and transition reservation bundle.
type AdmittedScope<A, E> = (
    PreparedScopeOwner<E>,
    PreparedScope<E>,
    ScopeLink<E>,
    crate::CleanupFailures<E>,
    crate::CleanupFailures<E>,
    Option<crate::PreparedPanicReservation>,
    CloseFrames<A, E>,
);

/// Body-completion, close-completion, and join reservations acquired before entering a scope body.
pub(super) struct CloseFrames<A: Send + 'static, E: Send + 'static> {
    /// Pre-reserved continuation frame installed before entering the scoped body.
    body: FrameReservation<'static, BodyComplete<A, E>>,
    /// Canonical child-close authority or its pre-admitted completion state.
    close: FrameReservation<'static, CloseComplete<A, E>>,
    /// Pre-held close observer or waiter state retained until readiness or abandonment.
    waiter: PreparedJoin<A, E>,
}

impl<A: Send + 'static, E: Send + 'static> CloseFrames<A, E> {
    /// Exact compiler-derived `Layout`s for pre-body/close continuations reserved on `RunFrames::work`.
    pub(super) const fn layouts() -> [std::alloc::Layout; 2] {
        [
            std::alloc::Layout::new::<BodyComplete<A, E>>(),
            std::alloc::Layout::new::<CloseComplete<A, E>>(),
        ]
    }

    /// Acquires the operation's physical entry, frame, and owner promises before invoking its business callback.
    pub(super) fn reserve(
        closing: &ScopeLink<E>,
        frames: &FramePool<'static>,
    ) -> Result<Self, MemoryError> {
        Ok(Self {
            body: frames.reserve()?,
            close: frames.reserve()?,
            waiter: closing.reserve_prepared_join(frames)?,
        })
    }
}

/// Continuation that publishes the body outcome then claims or joins canonical close.
struct BodyComplete<A: Send + 'static, E: Send + 'static> {
    /// Retained scope link used to claim canonical close or join its existing drain.
    closing: ScopeLink<E>,
    /// Reserved accumulator for failures produced by canonical scope close.
    close_buffer: crate::CleanupFailures<E>,
    /// Pre-reserved frame for the close-completion continuation.
    close_frame: FrameReservation<'static, CloseComplete<A, E>>,
    /// Canonical child-close authority or its pre-admitted completion state.
    close: CloseComplete<A, E>,
    /// Pre-held close observer or waiter state retained until readiness or abandonment.
    waiter: PreparedJoin<A, E>,
}

impl<A: Send + 'static, E: Send + 'static> Consume<Exit<A, E>, Step> for BodyComplete<A, E> {
    /// Consumes canonical settled cleanup once, marks the owner complete, and merges cleanup with the primary result.
    fn consume(self, result: Exit<A, E>) -> Step {
        let Self {
            closing,
            close_buffer,
            close_frame,
            close,
            waiter,
        } = self;
        let result = runtime::publish(result, &close.context);
        closing.join_close_prepared(
            result,
            Once::prepared(close_frame, close),
            close_buffer,
            move |_, primary, finish| waiter.start(primary, finish),
        )
    }
}

/// Continuation that consumes settled cleanup once before retiring the canonical owner.
struct CloseComplete<A: Send + 'static, E: Send + 'static> {
    /// Canonical ownership retained until this operation settles or is abandoned.
    owner: PreparedScopeOwner<E>,
    /// Reserved storage for collecting cleanup failures without replacing the primary outcome.
    cleanup_buffer: crate::CleanupFailures<E>,
    /// Execution context retained for cleanup dispatch and outcome publication.
    context: Context,
    /// One-shot continuation invoked after this operation's settlement work completes.
    finish: Finish<A, E>,
}

impl<A: Send + 'static, E: Send + 'static> Consume<Exit<A, E>, Step> for CloseComplete<A, E> {
    /// Appends the completed cleanup outcome while preserving primary failure and retained ownership through the continuation.
    fn consume(self, result: Exit<A, E>) -> Step {
        let Self {
            mut owner,
            cleanup_buffer,
            context,
            finish,
        } = self;
        let cleanup = Scope::<E>::take_outcome_inner(&owner.scope.inner, false);
        owner.settled = true;
        drop(owner);
        let mut accumulator = crate::PreparedCleanupAccumulator::from_reserved(
            runtime::publish(result, &context),
            cleanup_buffer,
        );
        accumulator.append_cleanup(cleanup);
        runtime::finish(finish, accumulator.finish())
    }
}

/// Installs pre-admitted body/close continuations, invokes the body once, and routes failure or panic through canonical close.
pub(super) fn start<A, E, R>(
    admitted: AdmittedScope<A, E>,
    body: impl FnOnce(PreparedScope<E>) -> Result<Effect<A, E, R>, Exit<A, E>>,
    environment: Arc<R>,
    context: Context,
    finish: Finish<A, E>,
    refuse: impl FnOnce(MemoryError) -> Exit<A, E>,
) -> Step
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    let (owner, handle, closing, cleanup_buffer, close_buffer, panic, frames) = admitted;
    let body_context = context.try_capture();
    let after_body = Once::prepared(
        frames.body,
        BodyComplete {
            closing,
            close_buffer,
            close_frame: frames.close,
            close: CloseComplete {
                owner,
                cleanup_buffer,
                context,
                finish,
            },
            waiter: frames.waiter,
        },
    );
    let body_context = match body_context {
        Ok(context) => context,
        Err(error) => return runtime::finish(after_body, refuse(error)),
    };
    match catch_unwind(AssertUnwindSafe(|| body(handle))) {
        Ok(Ok(body)) => body.execute(environment, body_context, after_body),
        Ok(Err(outcome)) => runtime::finish(after_body, outcome),
        Err(payload) => runtime::finish(
            after_body,
            Exit::Die(crate::internal::runtime::panic_defect(panic, payload)),
        ),
    }
}
