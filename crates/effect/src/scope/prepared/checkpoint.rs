//! Affine, pre-admitted checkpoint cleanup on ordinary regional execution.
use super::{PreparedCheckpoint, PreparedScope};
use crate::internal::runtime::{Finish, Step};
use crate::internal::runtime_storage::{ConsumeWithFrame, Once};
use crate::memory::{FramePool, FrameReservation, MemoryError, RecycledFrame, RuntimeFrame};
use crate::scope::FinalizerBatch;
use crate::{Exit, LibraryDefect, PreparedCleanupAccumulator};

/// Affine checkpoint with its suffix destination and O(1) reusable cleanup transitions pre-admitted.
pub struct ReservedCheckpoint<E: Send + 'static> {
    /// Checkpoint sequence, retained scope, and suffix destination acquired before body entry.
    checkpoint: PreparedCheckpoint<E>,
    /// Reusable dispatch frame for sequential LIFO finalizer execution.
    entry: FrameReservation<'static, Entry<E>>,
    /// Reusable continuation frame receiving each completed finalizer's outcome.
    resume: FrameReservation<'static, Resume<E>>,
    /// Pre-admitted cleanup configuration or accumulator retained for this operation.
    cleanup: PreparedCleanupAccumulator<(), E>,
}
/// Affine root-entry promise or checkpoint dispatch retaining its pre-admitted cleanup controls.
struct Entry<E: Send + 'static> {
    /// Finalizer batch retained and popped in reverse registration order.
    work: FinalizerBatch<E>,
    /// Pre-admitted cleanup configuration or accumulator retained for this operation.
    cleanup: PreparedCleanupAccumulator<(), E>,
    /// Pre-reserved continuation storage used after the current finalizer settles.
    resume: FrameReservation<'static, Resume<E>>,
    /// One-shot continuation invoked after this operation's settlement work completes.
    finish: Finish<(), E>,
}
/// Continuation state retaining the remaining finalizers and appending one cleanup outcome.
struct Resume<E: Send + 'static> {
    /// Finalizer batch retained and popped in reverse registration order.
    work: FinalizerBatch<E>,
    /// Pre-admitted cleanup configuration or accumulator retained for this operation.
    cleanup: PreparedCleanupAccumulator<(), E>,
    /// Recycled dispatch frame previously validated for `Entry<E>`.
    entry: RecycledFrame<'static>,
    /// One-shot continuation invoked after this operation's settlement work completes.
    finish: Finish<(), E>,
    /// Consumed callback frame kept alive through the terminal continuation or abandonment.
    retained: Option<RuntimeFrame>,
}
impl<E: Send + 'static> ConsumeWithFrame<(), Step> for Entry<E> {
    /// Dispatches the next LIFO finalizer while recycling this `Entry` slot into `Resume`.
    fn consume_with_frame(
        mut self,
        entry_frame: FrameReservation<'static, Self>,
        (): (),
    ) -> Step {
        match self.work.pop() {
            Some(finalizer) => {
                let entry = entry_frame.into_recycled();
                finalizer.execute_prepared_with(move |frame| {
                    Once::prepared_recycling(
                        self.resume,
                        Resume {
                            work: self.work,
                            cleanup: self.cleanup,
                            entry,
                            finish: self.finish,
                            retained: frame,
                        },
                    )
                })
            }
            None => self
                .finish
                .call(self.cleanup.finish())
                .unwrap_or(Step::Done),
        }
    }
}
impl<E: Send + 'static> ConsumeWithFrame<Exit<(), E>, Step> for Resume<E> {
    /// Appends the completed cleanup outcome and recycles this `Resume` slot back into `Entry`.
    fn consume_with_frame(
        mut self,
        resume: FrameReservation<'static, Self>,
        result: Exit<(), E>,
    ) -> Step {
        self.cleanup.append_cleanup(result);
        let step = if self.work.is_empty() {
            self.finish
                .call(self.cleanup.finish())
                .unwrap_or(Step::Done)
        } else {
            // SAFETY: `self.entry` originated from `frames.reserve::<Entry<E>>()?`
            // in `reserve_checkpoint` and was emptied before conversion into `RecycledFrame`.
            let entry = unsafe { self.entry.into_reservation_unchecked::<Entry<E>>() };
            Step::More(Once::prepared_recycling(
                entry,
                Entry {
                    work: self.work,
                    cleanup: self.cleanup,
                    resume,
                    finish: self.finish,
                },
            ))
        };
        drop(self.retained);
        step
    }
}
impl<E: Send + 'static> PreparedScope<E> {
    /// Reserves the suffix batch, cleanup accumulator, and O(1) reusable dispatch/resume pair before the nested body.
    pub(crate) fn reserve_checkpoint(
        &self,
        frames: &FramePool<'static>,
    ) -> Result<ReservedCheckpoint<E>, MemoryError> {
        let cleanup = PreparedCleanupAccumulator::from_reserved(
            Exit::Success(()),
            self.reserve_cleanup_buffer()?,
        );
        let checkpoint = self.checkpoint()?;
        let entry = frames.reserve::<Entry<E>>()?;
        let resume = frames.reserve::<Resume<E>>()?;
        Ok(ReservedCheckpoint {
            checkpoint,
            entry,
            resume,
            cleanup,
        })
    }
}
impl<E: Send + 'static> ReservedCheckpoint<E> {
    /// Dispatches the already-admitted operation using its retained owners and terminal continuation.
    pub(crate) fn execute(self, finish: Finish<(), E>) -> Step {
        let Self {
            checkpoint,
            entry,
            resume,
            cleanup,
        } = self;
        match checkpoint.take_suffix() {
            Ok(work) => {
                if work.is_empty() {
                    finish.call(cleanup.finish()).unwrap_or(Step::Done)
                } else {
                    Step::More(Once::prepared_recycling(
                        entry,
                        Entry {
                            work,
                            cleanup,
                            resume,
                            finish,
                        },
                    ))
                }
            }
            Err(_) => finish
                .call(Exit::Die(LibraryDefect::ScopeRegistrationClosed.into()))
                .unwrap_or(Step::Done),
        }
    }
}
