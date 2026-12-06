//! Affine, pre-admitted checkpoint cleanup on ordinary regional execution.
use super::{PreparedCheckpoint, PreparedScope};
use crate::internal::runtime::{Finish, Step};
use crate::internal::runtime_storage::{Consume, Once};
use crate::memory::{FramePool, FrameReservation, MemoryError, RuntimeFrame};
use crate::scope::FinalizerBatch;
use crate::{Exit, LibraryDefect, PreparedCleanupAccumulator};

/// Affine checkpoint with its suffix destination and complete cleanup transition chain pre-admitted.
pub struct ReservedCheckpoint<E: Send + 'static> {
    /// Checkpoint sequence, retained scope, and suffix destination acquired before body entry.
    checkpoint: PreparedCheckpoint<E>,
    /// Pre-admitted transition chain retained until dispatch or abandonment.
    controls: Option<RuntimeFrame>,
    /// Pre-admitted cleanup configuration or accumulator retained for this operation.
    cleanup: PreparedCleanupAccumulator<(), E>,
}
/// One pre-admitted link containing the dispatch/resume reservations for a cleanup step.
struct Control<E: Send + 'static> {
    /// Pre-admitted entry ownership or transition storage consumed by this operation.
    entry: FrameReservation<'static, Entry<E>>,
    /// Pre-reserved continuation storage used after the current finalizer settles.
    resume: FrameReservation<'static, Resume<E>>,
    /// Next pre-admitted control frame or intrusive waiter link in traversal order.
    next: Option<RuntimeFrame>,
}
/// Affine root-entry promise or checkpoint dispatch retaining its pre-admitted cleanup controls.
struct Entry<E: Send + 'static> {
    /// Finalizer batch retained and popped in reverse registration order.
    work: FinalizerBatch<E>,
    /// Pre-admitted cleanup configuration or accumulator retained for this operation.
    cleanup: PreparedCleanupAccumulator<(), E>,
    /// Pre-reserved continuation storage used after the current finalizer settles.
    resume: FrameReservation<'static, Resume<E>>,
    /// Next pre-admitted control frame or intrusive waiter link in traversal order.
    next: Option<RuntimeFrame>,
    /// One-shot continuation invoked after this operation's settlement work completes.
    finish: Finish<(), E>,
}
/// Continuation state retaining the remaining finalizers and appending one cleanup outcome.
struct Resume<E: Send + 'static> {
    /// Finalizer batch retained and popped in reverse registration order.
    work: FinalizerBatch<E>,
    /// Pre-admitted cleanup configuration or accumulator retained for this operation.
    cleanup: PreparedCleanupAccumulator<(), E>,
    /// Next pre-admitted control frame or intrusive waiter link in traversal order.
    next: Option<RuntimeFrame>,
    /// One-shot continuation invoked after this operation's settlement work completes.
    finish: Finish<(), E>,
    /// Consumed callback frame kept alive through the terminal continuation or abandonment.
    _retained: Option<RuntimeFrame>,
}
/// Consumes one admitted checkpoint-control link and schedules its dispatch frame without another reservation.
fn advance<E: Send + 'static>(
    mut control: RuntimeFrame,
    work: FinalizerBatch<E>,
    cleanup: PreparedCleanupAccumulator<(), E>,
    finish: Finish<(), E>,
) -> Step {
    // SAFETY: reserve_checkpoint constructs this chain with the exact Control<E>
    // type; it is never pinned and each link is consumed once.
    let Control {
        entry,
        resume,
        next,
    } = unsafe { control.take::<Control<E>>() };
    drop(control);
    Step::More(Once::prepared(
        entry,
        Entry {
            work,
            cleanup,
            resume,
            next,
            finish,
        },
    ))
}
impl<E: Send + 'static> Consume<(), Step> for Entry<E> {
    /// Appends the completed cleanup outcome while preserving primary failure and retained ownership through the continuation.
    fn consume(mut self, (): ()) -> Step {
        match self.work.pop() {
            Some(finalizer) => finalizer.execute_prepared_with(move |frame| {
                Once::prepared(
                    self.resume,
                    Resume {
                        work: self.work,
                        cleanup: self.cleanup,
                        next: self.next,
                        finish: self.finish,
                        _retained: frame,
                    },
                )
            }),
            None => self
                .finish
                .call(self.cleanup.finish())
                .unwrap_or(Step::Done),
        }
    }
}
impl<E: Send + 'static> Consume<Exit<(), E>, Step> for Resume<E> {
    /// Appends the completed cleanup outcome while preserving primary failure and retained ownership through the continuation.
    fn consume(mut self, result: Exit<(), E>) -> Step {
        self.cleanup.append_cleanup(result);
        match self.next {
            Some(next) => advance(next, self.work, self.cleanup, self.finish),
            None => self
                .finish
                .call(self.cleanup.finish())
                .unwrap_or(Step::Done),
        }
    }
}
impl<E: Send + 'static> PreparedScope<E> {
    /// Reserves the suffix batch, cleanup accumulator, and capacity-plus-one dispatch/resume chain before the nested body.
    pub(crate) fn reserve_checkpoint(
        &self,
        frames: &FramePool<'static>,
    ) -> Result<ReservedCheckpoint<E>, MemoryError> {
        let cleanup = PreparedCleanupAccumulator::from_reserved(
            Exit::Success(()),
            self.reserve_cleanup_buffer()?,
        );
        let checkpoint = self.checkpoint()?;
        let capacity = checkpoint.batch.capacity();
        let mut controls = None;
        for _ in 0..capacity
            .checked_add(1)
            .ok_or(MemoryError::ArithmeticOverflow)?
        {
            let control = frames.reserve::<Control<E>>()?;
            controls = Some(control.erase(Control {
                entry: frames.reserve()?,
                resume: frames.reserve()?,
                next: controls,
            }));
        }
        Ok(ReservedCheckpoint {
            checkpoint,
            controls,
            cleanup,
        })
    }
}
impl<E: Send + 'static> ReservedCheckpoint<E> {
    /// Dispatches the already-admitted operation using its retained owners and terminal continuation.
    pub(crate) fn execute(self, finish: Finish<(), E>) -> Step {
        let Self {
            checkpoint,
            controls,
            cleanup,
        } = self;
        match checkpoint.take_suffix() {
            Ok(work) => match controls {
                Some(control) => advance(control, work, cleanup, finish),
                None => finish
                    .call(Exit::Die(LibraryDefect::ScopeFinalizerConsumed.into()))
                    .unwrap_or(Step::Done),
            },
            Err(_) => finish
                .call(Exit::Die(LibraryDefect::ScopeRegistrationClosed.into()))
                .unwrap_or(Step::Done),
        }
    }
}
