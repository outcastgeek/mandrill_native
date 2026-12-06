//! Reuse lexical body/outcome/terminal handoff for a shared Layer scope.
use super::{
    AfterClose, AfterPublication, Bytes, Demand, Description, Environment, Exit, Finish,
    FinishBody, FramePool, FrameReservation, MemoryError, Mutex, Once, PreparedRunContext,
    PreparedScopeClose, PublicationGuards, Slot, Terminal,
};
use crate::PreparedScopeOwner;
/// Admitted state retained while scope closure is in progress.
pub(in crate::internal::runtime::prepared::graph) struct Closing<N: Description, V: Send + 'static>
{
    /// Whether this operation has completed.
    finished: FrameReservation<'static, FinishBody<N, V>>,
    /// Slot retaining the backing for this operation.
    slot: Slot<Exit<N::Value, N::Error>>,
    /// Closure operation or its retained controls.
    close: PreparedScopeClose<(), N::Error, V>,
    /// Transition or retained state reached after this phase.
    after: FrameReservation<'static, AfterClose<N, V>>,
    /// Backing for terminal publication after the operation finishes.
    terminal: FrameReservation<'static, Terminal<N, V>>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, N::Error>,
    /// Admitted buffer for retaining cleanup failures.
    cleanup_buffer: crate::CleanupFailures<N::Error>,
    /// Ownership retained while publishing this result.
    publication: Option<PublicationGuards>,
}
impl<N: Description, V: Send + 'static> Closing<N, V> {
    /// Compute cleanup frame and control demand for closing a prepared resource.
    pub(in crate::internal::runtime::prepared::graph) fn shape(
        finalizers: usize,
    ) -> Result<Demand, MemoryError> {
        let close = PreparedScopeClose::<(), N::Error, V>::demand(finalizers)?;
        Demand {
            frame_layout: close.frame_layout,
            frames_per_run: close.frames,
            continuations: 0,
            descriptions: 0,
            origin_frames: 0,
            environment_origin_frames: 0,
            record_payload: Bytes::new(0),
            cleanup_sites: close
                .cleanup_sites
                .checked_add(1)
                .ok_or(MemoryError::ArithmeticOverflow)?,
            panic_sites: close.panic_sites,
        }
        .add(Environment::<Mutex<Option<Exit<N::Value, N::Error>>>>::demand::<V, N::Error>())?
        .add(Demand::cell::<FinishBody<N, V>>(true))?
        .add(Demand::cell::<AfterClose<N, V>>(true))?
        .add(Demand::cell::<Terminal<N, V>>(true))
    }
    /// Admit the concrete backing required by this operation.
    pub(in crate::internal::runtime::prepared::graph) fn reserve(
        owner: PreparedScopeOwner<N::Error>,
        frames: &FramePool<'static>,
        context: &PreparedRunContext<V, N::Error>,
        protected: &PreparedRunContext<V, N::Error>,
    ) -> Result<Self, MemoryError> {
        let cleanup_buffer = owner.reserve_cleanup_buffer()?;
        let close = crate::effect_scope! { reserve_close; owner: owner,frames: frames,context: protected, }?;
        Ok(Self {
            finished: frames.reserve()?,
            slot: Slot::prepare(frames, context)?,
            close,
            after: frames.reserve()?,
            terminal: frames.reserve()?,
            context: context.try_clone()?,
            cleanup_buffer,
            publication: None,
        })
    }
    /// Keep close and terminal continuations live when cancellation drops a
    /// user-owned value during publication or cleanup aggregation.
    pub(in crate::internal::runtime::prepared::graph) fn guard_publication(
        mut self,
        context: &PreparedRunContext<V, N::Error>,
    ) -> Result<Self, MemoryError> {
        self.publication = Some(PublicationGuards {
            before: context.reserve_panic()?,
            after: AfterPublication {
                publish: context.reserve_panic()?,
                cleanup: context.reserve_panic()?,
            },
        });
        Ok(self)
    }
    /// Build the guarded continuation that resumes after scope closure.
    pub(in crate::internal::runtime::prepared::graph) fn continuation(
        self,
        finish: Finish<N::Value, N::Error>,
    ) -> Finish<N::Value, N::Error> {
        Once::prepared(
            self.finished,
            FinishBody {
                slot: self.slot,
                close: self.close,
                after: self.after,
                terminal: self.terminal,
                finish,
                context: self.context,
                cleanup_buffer: self.cleanup_buffer,
                publication: self.publication,
            },
        )
    }
}
