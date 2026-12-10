//! Native tag/restore storage adapters, consumed by the existing Step evaluator.
//! Concrete reservations are held before work; no allocation fallback at use.
use super::{Consume, Once, Pending};
use crate::Exit;
use crate::internal::runtime::{self, Context, Finish, Step};
use crate::memory::{FramePool, FrameReservation, MemoryError, RuntimeFrame};
use std::alloc::Layout;

/// Runtime step paired with the contextual metadata required to restore execution state.
pub enum TaggedStep {
    /// Next one-shot operation to run through the trampoline.
    More(#[doc = "Owned continuation that produces the next transition."] Once<(), Step>),
    /// Pending future to poll before the trampoline can continue.
    Suspended(#[doc = "Future polled before the next transition."] Pending),
    /// Nested asynchronous evaluation using the common runtime driver.
    Composed(#[doc = "Future that drives the nested evaluation."] Pending),
    /// Concrete runtime-frame storage paired with its matching typed invocation functions.
    Reserved(
        #[doc = "Exclusive frame holding the unpinned `Step` until restoration."] RuntimeFrame,
    ),
}
impl TaggedStep {
    /// Construct the owner using explicitly admitted backing.
    pub(crate) fn prepared(reservation: FrameReservation<'static, Step>, step: Step) -> Self {
        Self::Reserved(reservation.erase(step))
    }
    /// Transfer the stored value out of its owner.
    pub(crate) fn take(self) -> Step {
        match self {
            Self::More(next) => Step::More(next),
            Self::Suspended(pending) => Step::Suspended(pending),
            Self::Composed(pending) => Step::Composed(pending),
            Self::Reserved(mut frame) => {
                // SAFETY: only prepared() creates this variant, with exact Step;
                // the tag is data, never pinned or projected before moving out.
                let step = unsafe { frame.take::<Step>() };
                drop(frame);
                step
            }
        }
    }
}
/// Retained context and callback used to restore native execution state.
struct Restore<A: Send + 'static, E: Send + 'static> {
    /// Execution context retained across this operation.
    context: Context,
    /// Frame reserved for invoking the retained callback.
    invoke: FrameReservation<'static, Invoke<A, E>>,
    /// Reserved backing for tagging the transition with its context.
    tag: Option<FrameReservation<'static, Step>>,
    // Retain terminal settlement ownership through all restored captures.
    /// Callback retained until the enclosing operation invokes it.
    callback: Finish<A, E>,
}
/// Retains the owned outcome and callback until invocation.
struct Invoke<A: Send + 'static, E: Send + 'static> {
    /// Owned exit retained for transfer to the next consumer.
    outcome: Exit<A, E>,
    /// Callback retained until the enclosing operation invokes it.
    callback: Finish<A, E>,
}
impl<A: Send + 'static, E: Send + 'static> Consume<(), Step> for Invoke<A, E> {
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, (): ()) -> Step {
        self.callback.call(self.outcome).unwrap_or(Step::Done)
    }
}
impl<A: Send + 'static, E: Send + 'static> Consume<Exit<A, E>, Step> for Restore<A, E> {
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, outcome: Exit<A, E>) -> Step {
        let next = Step::More(Once::prepared(
            self.invoke,
            Invoke {
                callback: self.callback,
                outcome,
            },
        ));
        match self.tag {
            Some(tag) => runtime::instrument_step_reserved(next, self.context, tag),
            None => runtime::instrument_step(next, self.context),
        }
    }
}

/// Inline restoration state carried with a native contextual transition.
pub struct InlineRestore<A: Send + 'static, E: Send + 'static> {
    /// State used to restore the previous execution context.
    restore: FrameReservation<'static, Restore<A, E>>,
    /// Frame reserved for invoking the retained callback.
    invoke: FrameReservation<'static, Invoke<A, E>>,
}

impl<A: Send + 'static, E: Send + 'static> InlineRestore<A, E> {
    /// Admit the concrete backing required by this operation.
    pub(crate) fn reserve(pool: &FramePool<'static>) -> Result<Self, MemoryError> {
        Ok(Self {
            restore: pool.reserve()?,
            invoke: pool.reserve()?,
        })
    }

    /// Complete this phase and transfer its outcome or backing.
    pub(crate) fn finish(self, callback: Finish<A, E>, context: Context) -> Finish<A, E> {
        // Restore only schedules the reserved, context-tagged invocation.
        Once::prepared_yielding(
            self.restore,
            Restore {
                callback,
                context,
                invoke: self.invoke,
                tag: None,
            },
        )
    }
}
/// Actual metadata layouts consumed by the native entry/restore protocol.
///
/// These
/// are compiler layouts, not callback execution or a bound on transitive native
/// allocations, shared context pointees or arbitrary nested callbacks.
#[derive(Clone, Copy, Debug)]
pub struct PreparedContextualDemand {
    /// Tag identifying the operation entry whose context must be restored.
    pub entry_tag: Layout,
    /// Owned state used to restore the selected execution context.
    pub restore: Layout,
    /// Typed invocation function paired with the retained contextual operation.
    pub invoke: Layout,
    /// Tag selecting the matching context-restoration path.
    pub restore_tag: Layout,
}
impl PreparedContextualDemand {
    ///
    /// # Errors
    /// Returns `InvalidLayout` if the maximum required size and alignment cannot form a valid padded layout.
    pub fn maximum_layout(self) -> Result<Layout, MemoryError> {
        let layouts = [self.entry_tag, self.restore, self.invoke, self.restore_tag];
        let size = layouts.iter().map(Layout::size).max().unwrap_or(0);
        let align = layouts.iter().map(Layout::align).max().unwrap_or(1);
        Layout::from_size_align(size, align)
            .map(|layout| layout.pad_to_align())
            .map_err(|_| MemoryError::InvalidLayout)
    }
}
/// Reserved entry and completion cells for an instrumented runtime transition.
pub struct InstrumentationReservation<A: Send + 'static, E: Send + 'static> {
    /// Entry backing used when dispatch starts the operation.
    entry: FrameReservation<'static, Step>,
    /// State used to restore the previous execution context.
    restore: FrameReservation<'static, Restore<A, E>>,
    /// Frame reserved for invoking the retained callback.
    invoke: FrameReservation<'static, Invoke<A, E>>,
    /// Reserved backing for tagging the transition with its context.
    tag: FrameReservation<'static, Step>,
}
impl<A: Send + 'static, E: Send + 'static> InstrumentationReservation<A, E> {
    /// Compute the layouts needed to reserve the concrete backing.
    pub(crate) const fn layouts() -> PreparedContextualDemand {
        PreparedContextualDemand {
            entry_tag: Layout::new::<Step>(),
            restore: Layout::new::<Restore<A, E>>(),
            invoke: Layout::new::<Invoke<A, E>>(),
            restore_tag: Layout::new::<Step>(),
        }
    }
    /// Admit the concrete backing required by this operation.
    pub(crate) fn reserve(pool: &FramePool<'static>) -> Result<Self, MemoryError> {
        let entry = pool.reserve::<Step>()?;
        let restore = pool.reserve::<Restore<A, E>>()?;
        let invoke = pool.reserve::<Invoke<A, E>>()?;
        let tag = pool.reserve::<Step>()?;
        Ok(Self {
            entry,
            restore,
            invoke,
            tag,
        })
    }
    /// Complete this phase and transfer its outcome or backing.
    pub(crate) fn finish(
        self,
        callback: Finish<A, E>,
        context: Context,
    ) -> (Finish<A, E>, FrameReservation<'static, Step>) {
        (
            Once::prepared_yielding(
                self.restore,
                Restore {
                    callback,
                    context,
                    invoke: self.invoke,
                    tag: Some(self.tag),
                },
            ),
            self.entry,
        )
    }
}
