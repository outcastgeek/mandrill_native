//! Prepared storage adapter for canonical `ScopeLink::begin_close/DrainGuard`.
//! All transitions, retained settlement, close waiter and terminal are physically
//! acquired before body entry. Phase/release order/outcomes use the SAME engine.
use super::closed::CloseContext;
use super::{PreparedCloseWait, PreparedScopeOwner, Scope, ScopeCloseStatus, ScopeLink};
use crate::internal::runtime::prepared_graph::{Continuation, Transition};
use crate::internal::runtime::{Finish, Step};
use crate::internal::runtime_storage::{Consume, ConsumeWithFrame, FutureReservation, Once};
use crate::memory::{FramePool, FrameReservation, MemoryError, RecycledFrame, RuntimeFrame};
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
    /// Reusable dispatch frame for sequential LIFO finalizer execution.
    drain: FrameReservation<'static, Drain<A, E, V>>,
    /// Reusable continuation frame receiving each completed finalizer's outcome.
    resume: FrameReservation<'static, Resume<A, E, V>>,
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
/// One reverse-order canonical finalizer dispatch with its retained scope guard.
struct Drain<A: Send + 'static, E: Send + 'static, V: Send + 'static> {
    /// Original operation outcome preserved while cleanup failures are appended.
    primary: Exit<A, E>,
    /// Pre-admitted cleanup configuration or accumulator retained for this operation.
    cleanup: PreparedCleanupAccumulator<(), E>,
    /// Pre-reserved continuation storage used after the current finalizer settles.
    resume: FrameReservation<'static, Resume<A, E, V>>,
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
    /// Recycled dispatch frame previously validated for `Drain<A, E, V>`.
    drain: RecycledFrame<'static>,
    /// One-shot continuation invoked after this operation's settlement work completes.
    finish: Finish<A, E>,
    /// Exclusive canonical drain ownership retaining the scope and remaining finalizers.
    guard: DrainGuard<E>,
    /// Canonical owner and terminal controls retained until final close settlement.
    done: Done<A, E, V>,
    /// Consumed callback frame kept alive through the terminal continuation or abandonment.
    retained: Option<RuntimeFrame>,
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
impl<A: Send + 'static, E: Send + 'static, V: Send + 'static> ConsumeWithFrame<(), Step>
    for Drain<A, E, V>
{
    /// Dispatches the next LIFO finalizer while recycling this `Drain` slot into `Resume`.
    fn consume_with_frame(mut self, drain_frame: FrameReservation<'static, Self>, (): ()) -> Step {
        match self.guard.work.pop() {
            Some(finalizer) => {
                let drain = drain_frame.into_recycled();
                finalizer.execute_prepared_with(move |frame| {
                    Once::prepared_recycling(
                        self.resume,
                        Resume {
                            primary: self.primary,
                            cleanup: self.cleanup,
                            drain,
                            finish: self.finish,
                            guard: self.guard,
                            done: self.done,
                            retained: frame,
                        },
                    )
                })
            }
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
impl<A: Send + 'static, E: Send + 'static, V: Send + 'static> ConsumeWithFrame<Exit<(), E>, Step>
    for Resume<A, E, V>
{
    /// Appends the completed cleanup outcome and recycles this `Resume` slot back into `Drain`.
    fn consume_with_frame(
        mut self,
        resume: FrameReservation<'static, Self>,
        result: Exit<(), E>,
    ) -> Step {
        self.cleanup.append_cleanup(result);
        let step = if self.guard.work.is_empty() {
            finish_drain(
                self.guard,
                self.done,
                self.primary,
                self.cleanup,
                self.finish,
            )
        } else {
            // SAFETY: `self.drain` originated from `frames.reserve::<Drain<A, E, V>>()?`
            // in `reserve_close_context` and was emptied before conversion into `RecycledFrame`.
            let drain = unsafe { self.drain.into_reservation_unchecked::<Drain<A, E, V>>() };
            Step::More(Once::prepared_recycling(
                drain,
                Drain {
                    primary: self.primary,
                    cleanup: self.cleanup,
                    resume,
                    finish: self.finish,
                    guard: self.guard,
                    done: self.done,
                },
            ))
        };
        drop(self.retained);
        step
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
    pub fn demand(_finalizers: usize) -> Result<PreparedScopeCloseDemand, MemoryError> {
        /// Cleanup accumulators reserved for canonical scope close (close drain + body merge).
        const CLEANUP_ACCUMULATOR_SITES: usize = 2;
        /// Panic-capture slots reserved for canonical scope close.
        const CLOSE_PANIC_SITES: usize = 1;
        let (pending, complete) =
            FutureReservation::<WaitOutcome<E>, ScopeCloseStatus, E>::layouts();
        let [body_complete, close_complete] = super::start::CloseFrames::<A, E>::layouts();
        let layouts = [
            Layout::new::<Drain<A, E, V>>(),
            Layout::new::<Resume<A, E, V>>(),
            Layout::new::<Terminal<A, E, V>>(),
            Layout::new::<Join<A, E, V>>(),
            PreparedCloseWait::<E>::layout::<V>(),
            pending,
            complete,
            body_complete,
            close_complete,
        ];
        let size = layouts.iter().map(Layout::size).max().unwrap_or(0);
        let align = layouts.iter().map(Layout::align).max().unwrap_or(1);
        let frame_layout = Layout::from_size_align(size, align)
            .map_err(|_| MemoryError::InvalidLayout)?
            .pad_to_align();
        // O(1) physical frames: 1 Drain + 1 Resume (reused across all sequential LIFO
        // finalizers) + 1 waiter + 2 waiting (pending/complete) + 1 joined + 1 terminal +
        // 2 CloseFrames continuations (BodyComplete/CloseComplete).
        let frames = layouts.len();
        Ok(PreparedScopeCloseDemand {
            frame_layout,
            frames,
            cleanup_sites: CLEANUP_ACCUMULATOR_SITES,
            panic_sites: CLOSE_PANIC_SITES,
            cleanup_frame_layout: crate::PreparedCleanupPool::<E>::frame_layout(),
        })
    }
    /// Opaque continuation authority is created only by existing runtime/macro
    /// lowering. No public raw Step/Finish constructor is exposed by this bridge.
    pub fn dispatch(self, primary: Exit<A, E>, continuation: Continuation<A, E>) -> Transition {
        let primary = self.done.context.publish(primary);
        let finish = continuation.0;
        let step = match self.closing.begin_close() {
            Ok(guard) => {
                if guard.work.is_empty() {
                    finish_drain(guard, self.done, primary, self.cleanup, finish)
                } else {
                    Step::More(Once::prepared_recycling(
                        self.drain,
                        Drain {
                            primary,
                            cleanup: self.cleanup,
                            resume: self.resume,
                            finish,
                            guard,
                            done: self.done,
                        },
                    ))
                }
            }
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
        let drain = frames.reserve::<Drain<A, E, V>>()?;
        let resume = frames.reserve::<Resume<A, E, V>>()?;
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
            drain,
            resume,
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

#[cfg(test)]
mod tests {
    use super::*;
    use crate::memory::{Bytes, MemoryPlan, Partition, PreparedMemory, RegionId, RunFrames};
    use crate::{
        Effect, EffectConstruction, PreparedCleanupConfig, PreparedCleanupPool,
        PreparedScopeLimits, PreparedScopePool, PreparedScopedExecution,
    };
    use std::sync::{Arc, Mutex};

    /// Pre-admitted regional scope and frame pools for O(1) scope-close verification.
    struct CloseTestPools {
        /// Prepared scope pool configured for 16 LIFO finalizers.
        scopes: PreparedScopePool<MemoryError>,
        /// Execution and bounded 30-slot cleanup frame pools.
        frames: RunFrames,
        /// Cloned callback pool handle retained for failure diagnostics.
        callbacks_diag: FramePool<'static>,
    }

    /// Prepares the regional scope pool and bounded 30-slot cleanup `RunFrames`.
    fn prepare_close_test_pools(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        layout: Layout,
    ) -> Result<CloseTestPools, MemoryError> {
        let cleanup = PreparedCleanupConfig::new(
            PreparedCleanupPool::prepare(memory, region, 32, 16)?,
            memory.frames(
                region,
                32,
                PreparedCleanupPool::<MemoryError>::frame_layout(),
            )?,
        );
        let callbacks = memory.frames(region, 80, layout)?;
        let panic_pool = crate::PreparedPanicPool::prepare(
            memory,
            region,
            crate::PreparedPanicConfig {
                slots: 64,
                bytes_per_message: Bytes::new(128),
                overflow: crate::PanicMessageOverflow::Utf8Prefix,
            },
        )?;
        let callbacks_diag = callbacks.try_clone()?;
        let scopes = crate::effect_scope! {
            prepare_pool;
            memory: memory,
            metadata: region,
            scopes: 2,
            limits: PreparedScopeLimits {
                finalizers: 16,
                segments: 1,
            },
            panic_diagnostics: panic_pool,
            callbacks: callbacks,
            cleanup: cleanup,
        }?;
        // Only 30 cleanup frames total: enough for 9 O(1) PreparedScopeClose frames +
        // 16 live finalizer operation frames + scratch, and far below the old 56 + 16 = 72+ demand!
        let frames = RunFrames::new(
            memory.frames(region, 256, layout)?,
            memory.frames(region, 30, layout)?,
        )?
        .with_cancellation(memory, region, 64, 16)?;
        Ok(CloseTestPools {
            scopes,
            frames,
            callbacks_diag,
        })
    }

    /// Builds a scoped `Effect` registering `count` LIFO finalizers onto the active scope.
    fn lifo_finalizers_program(
        storage: &EffectConstruction<(), MemoryError>,
        execution: &PreparedScopedExecution<MemoryError>,
        recorded: &Arc<Mutex<Vec<usize>>>,
        count: usize,
    ) -> Effect<usize, MemoryError> {
        let recorded = Arc::clone(recorded);
        crate::effect_scope! {
            storage: storage,
            execution: execution,
            body: move |scope| {
                let mut program: Effect<usize, MemoryError> =
                    crate::effect_sync! { body: move || count, };
                for idx in (0..count).rev() {
                    let log = Arc::clone(&recorded);
                    let Ok(handle) = scope.try_clone() else {
                        return crate::effect_fail! { error: MemoryError::OwnerLimit, };
                    };
                    let reg = crate::effect_finalizer! {
                        release;
                        scope: handle,
                        release: move || {
                            log.lock()
                                .unwrap_or_else(std::sync::PoisonError::into_inner)
                                .push(idx);
                            crate::effect_resource! { release_sync; body: || (), }
                        },
                    };
                    let next = program;
                    program = crate::effect! {
                        bind;
                        program: reg,
                        body: move |()| next.clone(),
                    };
                }
                program
            },
        }
    }

    #[test]
    fn prepared_scope_close_reuses_o1_frames_across_many_lifo_finalizers() -> Result<(), MemoryError>
    {
        let demand_zero = PreparedScopeClose::<(), MemoryError, ()>::demand(0)?;
        let demand_many = PreparedScopeClose::<(), MemoryError, ()>::demand(64)?;
        assert_eq!(demand_zero.frames, 9);
        assert_eq!(demand_many.frames, 9);

        let region = RegionId::named("o1-scope-close");
        let bytes = Bytes::new(4 * 1024 * 1024);
        let memory = MemoryPlan::new(
            bytes,
            &[Partition {
                id: region,
                capacity: bytes,
            }],
        )?
        .metadata(region)?
        .alignment(64)?
        .prepare()?;
        let layout = Layout::from_size_align(4096, 64).map_err(|_| MemoryError::InvalidLayout)?;
        let recipes = memory.frames(region, 64, layout)?;
        let storage: EffectConstruction<(), MemoryError> =
            crate::effect! { construction; pool: &recipes, on_capacity: std::convert::identity, }?;
        let CloseTestPools {
            scopes,
            frames,
            callbacks_diag,
        } = prepare_close_test_pools(&memory, region, layout)?;
        let execution = crate::effect_scope! {
            prepare_execution;
            scopes: &scopes,
            frames: &frames,
        }?;

        // Case 1: 0 finalizers (fast path skips Drain/Resume initialization completely)
        let zero: Effect<usize, MemoryError> = crate::effect_scope! {
            storage: &storage,
            execution: &execution,
            body: |_scope| crate::effect_sync! { body: || 7usize, },
        };
        let exit =
            futures_executor::block_on(zero.run_with_frames(Arc::new(()), frames.try_clone()?));
        assert_eq!(exit, Exit::Success(7));
        assert_eq!(scopes.active(), 0);
        assert_eq!(frames.usage().cleanup.active, 0);

        // Case 2: 16 LIFO finalizers ping-ponging across the 2 reusable Drain/Resume frames
        let order = Arc::new(Mutex::new(Vec::new()));
        let many = lifo_finalizers_program(&storage, &execution, &order, 16);
        let exit =
            futures_executor::block_on(many.run_with_frames(Arc::new(()), frames.try_clone()?));
        assert_eq!(
            exit,
            Exit::Success(16),
            "frames={:?} recipes={:?} callbacks={:?} order={:?}",
            frames.usage(),
            recipes.usage(),
            callbacks_diag.usage(),
            order
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
        );
        let expected: Vec<usize> = (0..16).rev().collect();
        assert_eq!(
            *order
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner),
            expected
        );
        assert_eq!(scopes.active(), 0);
        assert_eq!(frames.usage().cleanup.active, 0);
        assert!(
            frames.usage().cleanup.high_water_active <= 24,
            "high water exceeded 24: {:?}",
            frames.usage().cleanup
        );
        Ok(())
    }
}
