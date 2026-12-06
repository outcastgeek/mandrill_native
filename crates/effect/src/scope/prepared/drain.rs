//! Prepared storage adapter for canonical `ScopeLink::begin_close/DrainGuard`.
//! All transitions, retained settlement, close waiter and terminal are physically
//! acquired before body entry. Phase/release order/outcomes use the SAME engine.
use super::closed::CloseContext;
use super::{PreparedCloseWait, PreparedScopeOwner, Scope, ScopeCloseStatus, ScopeLink};
use crate::internal::runtime::prepared_graph::{Continuation, Transition};
use crate::internal::runtime::{Finish, Step};
use crate::internal::runtime_storage::{Consume, FutureReservation, Once};
use crate::memory::{FramePool, FrameReservation, MemoryError, RuntimeFrame};
use crate::scope::DrainGuard;
use crate::{CleanupFailures, Exit, PreparedCleanupAccumulator, PreparedRunContext};
use std::alloc::Layout;
use std::future::Future;
use std::pin::Pin;
use std::task::{Context, Poll};

#[derive(Clone, Copy, Debug)]
/// Concrete transition, waiter, cleanup-buffer, and diagnostic demand for scope close.
pub struct PreparedScopeCloseDemand {
    /// Largest concrete frame layout needed by the admitted close transitions.
    pub frame_layout: Layout,
    /// Number of physical frames required by the selected concrete operation demand.
    pub frames: usize,
    /// Independent buffers: finalizer accumulation and terminal merge.
    pub cleanup_sites: usize,
    /// One diagnostic for the concrete close waiter factory or poll.
    pub panic_sites: usize,
    /// Required layout in the separate cleanup frame pool.
    pub cleanup_frame_layout: Layout,
}
/// Canonical close authority with drain, join, and terminal ownership admitted before body entry.
pub struct PreparedScopeClose<A: Send + 'static, E: Send + 'static, V: Send + 'static> {
    /// Pre-admitted transition chain retained until dispatch or abandonment.
    controls: Option<RuntimeFrame>,
    /// Pre-held close observer or waiter state retained until readiness or abandonment.
    waiter: PreparedCloseWait<E>,
    /// Pre-reserved future storage used to join canonical close already in progress.
    waiting: FutureReservation<WaitOutcome<E>, ScopeCloseStatus, E>,
    /// Pre-reserved transition invoked after an already-running close settles.
    joined: FrameReservation<'static, Join<A, E, V>>,
    /// Retained scope link used to claim canonical close or join its existing drain.
    closing: ScopeLink<E>,
    /// Canonical owner and terminal controls retained until final close settlement.
    done: Done<A, E, V>,
    /// Pre-admitted cleanup configuration or accumulator retained for this operation.
    cleanup: PreparedCleanupAccumulator<(), E>,
}
/// Canonical owner and final merge/acknowledgment controls retained through close settlement.
struct Done<A: Send + 'static, E: Send + 'static, V: Send + 'static> {
    /// Pre-reserved terminal transition holding the merged outcome and its continuation.
    terminal: FrameReservation<'static, Terminal<A, E, V>>,
    /// Canonical ownership retained until this operation settles or is abandoned.
    owner: PreparedScopeOwner<E>,
    /// Execution context retained for cleanup dispatch and outcome publication.
    context: CloseContext<V, E>,
    /// Independent reserved buffer used to merge primary and settled cleanup outcomes.
    terminal_buffer: CleanupFailures<E>,
    /// Whether terminal completion observes settlement without consuming the cleanup outcome.
    acknowledge_only: bool,
}
/// Terminal continuation retaining publication context until the merged outcome is delivered.
struct Terminal<A: Send + 'static, E: Send + 'static, V: Send + 'static> {
    /// Owned terminal outcome retained until its designated consumer takes it.
    outcome: Exit<A, E>,
    /// One-shot continuation invoked after this operation's settlement work completes.
    finish: Finish<A, E>,
    /// Context ownership kept alive through waiter or terminal destruction.
    _context: CloseContext<V, E>,
}
impl<A: Send + 'static, E: Send + 'static, V: Send + 'static> Consume<(), Step>
    for Terminal<A, E, V>
{
    /// Invokes the retained terminal continuation with the already-merged outcome.
    fn consume(self, (): ()) -> Step {
        self.finish.call(self.outcome).unwrap_or(Step::Done)
    }
}
/// One pre-admitted link containing the dispatch/resume reservations for a cleanup step.
struct Control<A: Send + 'static, E: Send + 'static, V: Send + 'static> {
    /// Pre-reserved transition frame for the next finalizer dispatch.
    more: FrameReservation<'static, Drain<A, E, V>>,
    /// Pre-reserved continuation storage used after the current finalizer settles.
    resume: FrameReservation<'static, Resume<A, E, V>>,
    /// Next pre-admitted control link retained until the current finalizer settles.
    next: Option<RuntimeFrame>,
}
/// One reverse-order canonical finalizer dispatch with its retained scope guard.
struct Drain<A: Send + 'static, E: Send + 'static, V: Send + 'static> {
    /// Original operation outcome preserved while cleanup failures are appended.
    primary: Exit<A, E>,
    /// Pre-admitted cleanup configuration or accumulator retained for this operation.
    cleanup: PreparedCleanupAccumulator<(), E>,
    /// Pre-reserved continuation storage used after the current finalizer settles.
    resume: FrameReservation<'static, Resume<A, E, V>>,
    /// Next pre-admitted control link retained until the current finalizer settles.
    next: Option<RuntimeFrame>,
    /// One-shot continuation invoked after this operation's settlement work completes.
    finish: Finish<A, E>,
    /// Exclusive canonical drain ownership retaining the scope and remaining finalizers.
    guard: DrainGuard<E>,
    /// Canonical owner and terminal controls retained until final close settlement.
    done: Done<A, E, V>,
}
/// Continuation state retaining the remaining finalizers and appending one cleanup outcome.
struct Resume<A: Send + 'static, E: Send + 'static, V: Send + 'static> {
    /// Original operation outcome preserved while cleanup failures are appended.
    primary: Exit<A, E>,
    /// Pre-admitted cleanup configuration or accumulator retained for this operation.
    cleanup: PreparedCleanupAccumulator<(), E>,
    /// Next pre-admitted control link retained until the current finalizer settles.
    next: Option<RuntimeFrame>,
    /// One-shot continuation invoked after this operation's settlement work completes.
    finish: Finish<A, E>,
    /// Exclusive canonical drain ownership retaining the scope and remaining finalizers.
    guard: DrainGuard<E>,
    /// Canonical owner and terminal controls retained until final close settlement.
    done: Done<A, E, V>,
    /// Consumed callback frame kept alive through the terminal continuation or abandonment.
    _retained: Option<RuntimeFrame>,
}
/// Pre-admitted continuation resuming after another owner's canonical close completes.
struct Join<A: Send + 'static, E: Send + 'static, V: Send + 'static> {
    /// Original operation outcome preserved while cleanup failures are appended.
    primary: Exit<A, E>,
    /// One-shot continuation invoked after this operation's settlement work completes.
    finish: Finish<A, E>,
    /// Canonical owner and terminal controls retained until final close settlement.
    done: Done<A, E, V>,
}
/// Adapter exposing canonical close status through the cleanup future result protocol.
struct WaitOutcome<E: Send + 'static> {
    /// Pre-held close observer or waiter state retained until readiness or abandonment.
    waiter: PreparedCloseWait<E>,
}
impl<E: Send + 'static> Future for WaitOutcome<E> {
    /// Terminal `Exit<ScopeCloseStatus, E>` value produced when this future becomes ready.
    type Output = Exit<ScopeCloseStatus, E>;
    /// Polls the retained future or close observation without replacing its physical reservation.
    fn poll(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        Pin::new(&mut self.get_mut().waiter)
            .poll(cx)
            .map(Exit::Success)
    }
}
/// Publishes the primary result, appends settled cleanup failures, and schedules the pre-reserved terminal continuation.
fn terminal<A: Send + 'static, E: Send + 'static, V: Send + 'static>(
    done: Done<A, E, V>,
    primary: Exit<A, E>,
    cleanup: Exit<(), E>,
    finish: Finish<A, E>,
) -> Step {
    let mut accumulator = PreparedCleanupAccumulator::from_reserved(
        done.context.publish(primary),
        done.terminal_buffer,
    );
    accumulator.append_cleanup(cleanup);
    let outcome = accumulator.finish();
    Step::More(Once::prepared(
        done.terminal,
        Terminal {
            outcome,
            finish,
            _context: done.context,
        },
    ))
}
/// Marks the canonical owner settled and merges its cleanup outcome unless this close only acknowledges status.
fn settled<A: Send + 'static, E: Send + 'static, V: Send + 'static>(
    mut done: Done<A, E, V>,
    primary: Exit<A, E>,
    finish: Finish<A, E>,
) -> Step {
    let cleanup = if done.acknowledge_only {
        Exit::Success(())
    } else {
        Scope::<E>::take_scoped_outcome_inner(&done.owner.scope.inner)
    };
    done.owner.settled = true;
    terminal(done, primary, cleanup, finish)
}
/// Publishes accumulated cleanup through the canonical scope, marks and drops the drain guard, then completes owner settlement.
fn finish_drain<A: Send + 'static, E: Send + 'static, V: Send + 'static>(
    mut guard: DrainGuard<E>,
    done: Done<A, E, V>,
    primary: Exit<A, E>,
    cleanup: PreparedCleanupAccumulator<(), E>,
    finish: Finish<A, E>,
) -> Step {
    guard.scope.settle(cleanup.finish());
    guard.settled = true;
    drop(guard);
    settled(done, primary, finish)
}
/// Consumes the next physical control link and dispatches the drain without a new frame claim.
fn next<A: Send + 'static, E: Send + 'static, V: Send + 'static>(
    mut control: RuntimeFrame,
    guard: DrainGuard<E>,
    done: Done<A, E, V>,
    primary: Exit<A, E>,
    cleanup: PreparedCleanupAccumulator<(), E>,
    finish: Finish<A, E>,
) -> Step {
    // SAFETY: only reserve_close creates this metadata chain with exact Control;
    // it is never pinned/projected. Empty-cell retirement remains intrusive.
    let Control { more, resume, next } = unsafe { control.take::<Control<A, E, V>>() };
    drop(control);
    Step::More(Once::prepared(
        more,
        Drain {
            primary,
            cleanup,
            resume,
            next,
            finish,
            guard,
            done,
        },
    ))
}
impl<A: Send + 'static, E: Send + 'static, V: Send + 'static> Consume<(), Step> for Drain<A, E, V> {
    /// Appends the completed cleanup outcome while preserving primary failure and retained ownership through the continuation.
    fn consume(mut self, (): ()) -> Step {
        match self.guard.work.pop() {
            Some(finalizer) => finalizer.execute_prepared_with(move |frame| {
                Once::prepared(
                    self.resume,
                    Resume {
                        primary: self.primary,
                        cleanup: self.cleanup,
                        next: self.next,
                        finish: self.finish,
                        guard: self.guard,
                        done: self.done,
                        _retained: frame,
                    },
                )
            }),
            None => finish_drain(
                self.guard,
                self.done,
                self.primary,
                self.cleanup,
                self.finish,
            ),
        }
    }
}
impl<A: Send + 'static, E: Send + 'static, V: Send + 'static> Consume<Exit<(), E>, Step>
    for Resume<A, E, V>
{
    /// Appends the completed cleanup outcome while preserving primary failure and retained ownership through the continuation.
    fn consume(self, result: Exit<(), E>) -> Step {
        let mut cleanup = self.cleanup;
        cleanup.append_cleanup(result);
        match self.next {
            Some(control) => next(
                control,
                self.guard,
                self.done,
                self.primary,
                cleanup,
                self.finish,
            ),
            // reserve_close derives capacity from this finite prepared batch and
            // builds capacity+1 controls. No caller-supplied counter can reduce it.
            // The final empty-work transition is therefore always pre-held.
            None => finish_drain(self.guard, self.done, self.primary, cleanup, self.finish),
        }
    }
}
impl<A: Send + 'static, E: Send + 'static, V: Send + 'static>
    Consume<Exit<ScopeCloseStatus, E>, Step> for Join<A, E, V>
{
    /// Consumes this one-shot transition and transfers its admitted captures into the next cleanup or terminal step.
    fn consume(self, result: Exit<ScopeCloseStatus, E>) -> Step {
        match result {
            Exit::Success(_) => settled(self.done, self.primary, self.finish),
            Exit::Fail(error) => terminal(self.done, self.primary, Exit::Fail(error), self.finish),
            Exit::Die(defect) => terminal(self.done, self.primary, Exit::Die(defect), self.finish),
            Exit::Interrupted => terminal(self.done, self.primary, Exit::Interrupted, self.finish),
            Exit::FinalizationFailed(failure) => terminal(
                self.done,
                self.primary,
                Exit::FinalizationFailed(failure),
                self.finish,
            ),
        }
    }
}
impl<A: Send + 'static, E: Send + 'static, V: Send + 'static> PreparedScopeClose<A, E, V> {
    ///
    /// # Errors
    ///
    /// Returns layout or arithmetic errors when typed close controls or
    /// finalizer demand cannot be represented.
    pub fn demand(finalizers: usize) -> Result<PreparedScopeCloseDemand, MemoryError> {
        let (pending, complete) =
            FutureReservation::<WaitOutcome<E>, ScopeCloseStatus, E>::layouts();
        let layouts = [
            Layout::new::<Control<A, E, V>>(),
            Layout::new::<Drain<A, E, V>>(),
            Layout::new::<Resume<A, E, V>>(),
            Layout::new::<Terminal<A, E, V>>(),
            Layout::new::<Join<A, E, V>>(),
            PreparedCloseWait::<E>::layout::<V>(),
            pending,
            complete,
        ];
        let size = layouts.iter().map(Layout::size).max().unwrap_or(0);
        let align = layouts.iter().map(Layout::align).max().unwrap_or(1);
        let frame_layout = Layout::from_size_align(size, align)
            .map_err(|_| MemoryError::InvalidLayout)?
            .pad_to_align();
        let frames = finalizers
            .checked_add(1)
            .and_then(|count| count.checked_mul(3))
            .and_then(|count| count.checked_add(5))
            .ok_or(MemoryError::ArithmeticOverflow)?;
        Ok(PreparedScopeCloseDemand {
            frame_layout,
            frames,
            cleanup_sites: 2,
            panic_sites: 1,
            cleanup_frame_layout: crate::PreparedCleanupPool::<E>::frame_layout(),
        })
    }
    /// Opaque continuation authority is created only by existing runtime/macro
    /// lowering. No public raw Step/Finish constructor is exposed by this bridge.
    pub fn dispatch(self, primary: Exit<A, E>, continuation: Continuation<A, E>) -> Transition {
        let primary = self.done.context.publish(primary);
        let finish = continuation.0;
        let step = match self.closing.begin_close() {
            Ok(guard) => match self.controls {
                Some(control) => next(control, guard, self.done, primary, self.cleanup, finish),
                // A zero-capacity batch still owns its one empty transition.
                None => finish_drain(guard, self.done, primary, self.cleanup, finish),
            },
            Err(_scope) => self.waiting.start(
                move || WaitOutcome {
                    waiter: self.waiter,
                },
                Once::prepared(
                    self.joined,
                    Join {
                        primary,
                        finish,
                        done: self.done,
                    },
                ),
            ),
        };
        Transition(step)
    }
}
impl<E: Send + 'static> PreparedScopeOwner<E> {
    /// Consume canonical ownership into a full prepared close vector before
    /// body/acquisition work. Failure drops this owner through normal abandon.
    ///
    /// # Errors
    ///
    /// Returns context retention, close-control, wait, cleanup or frame
    /// reservation refusal before returning the admitted close operation.
    pub fn reserve_close<A: Send + 'static, V: Send + 'static>(
        self,
        frames: &FramePool<'static>,
        context: &PreparedRunContext<V, E>,
    ) -> Result<PreparedScopeClose<A, E, V>, MemoryError> {
        self.reserve_close_context(frames, CloseContext::Prepared(context.try_clone()?), false)
    }
    /// Reserves canonical close transitions and observations for ordinary-context execution before body entry.
    pub(crate) fn reserve_close_ordinary<A: Send + 'static>(
        self,
        frames: &FramePool<'static>,
        context: &crate::internal::runtime::Context,
    ) -> Result<PreparedScopeClose<A, E, ()>, MemoryError> {
        self.reserve_close_context(
            frames,
            CloseContext::Ordinary(context.try_capture()?),
            false,
        )
    }
    /// Reserves canonical close transitions, wait state, and terminal cleanup merging in the selected context.
    fn reserve_close_context<A: Send + 'static, V: Send + 'static>(
        self,
        frames: &FramePool<'static>,
        context: CloseContext<V, E>,
        acknowledge_only: bool,
    ) -> Result<PreparedScopeClose<A, E, V>, MemoryError> {
        let cleanup_config = self
            .scope
            .cleanup
            .as_ref()
            .ok_or(MemoryError::UnsupportedRunContract)?;
        let cleanup = cleanup_config
            .reserve(Exit::Success(()))
            .map_err(|(error, _)| error)?;
        let terminal_buffer = cleanup_config.pool.reserve(&cleanup_config.frames)?;
        let capacity = self.scope.inner.state.lock().finalizers.capacity();
        let count = capacity
            .checked_add(1)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let mut controls = None;
        for _ in 0..count {
            let record = frames.reserve::<Control<A, E, V>>()?;
            let more = frames.reserve::<Drain<A, E, V>>()?;
            let resume = frames.reserve::<Resume<A, E, V>>()?;
            controls = Some(record.erase(Control {
                more,
                resume,
                next: controls,
            }));
        }
        let closing = ScopeLink::Prepared(self.scope.inner.try_clone()?);
        let waiter = PreparedCloseWait::prepare_context(
            ScopeLink::Prepared(self.scope.inner.try_clone()?),
            frames,
            &context,
        )?;
        let waiting = FutureReservation::<WaitOutcome<E>, ScopeCloseStatus, E>::reserve(frames)?
            .with_panic(context.reserve_panic()?);
        let joined = frames.reserve::<Join<A, E, V>>()?;
        let terminal = frames.reserve::<Terminal<A, E, V>>()?;
        Ok(PreparedScopeClose {
            controls,
            waiter,
            waiting,
            joined,
            closing,
            done: Done {
                terminal,
                owner: self,
                context,
                terminal_buffer,
                acknowledge_only,
            },
            cleanup,
        })
    }
}

impl<E: Send + 'static> super::PreparedScope<E> {
    /// Pre-admits close observation and terminal acknowledgment without consuming canonical cleanup errors.
    pub(crate) fn reserve_acknowledgement(
        &self,
        frames: &FramePool<'static>,
        context: &crate::internal::runtime::Context,
    ) -> Result<PreparedScopeClose<(), E, ()>, MemoryError> {
        // This is an observer, not another canonical cleanup owner. A failed
        // admission/drop must not abandon a scope owned by the enclosing run.
        let observer = PreparedScopeOwner {
            scope: self.try_clone()?,
            settled: true,
        };
        observer.reserve_close_context(frames, CloseContext::Ordinary(context.try_capture()?), true)
    }
}
