//! Caller-funded native release registration on the existing Scope engine.
use super::{Registered, RegistrationError, Scope};
use crate::internal::runtime::{self, Finish, Step};
use crate::internal::runtime_storage::{Consume, FutureReservation, Once, Settlement};
use crate::memory::{MemoryError, RuntimeFrame, SharedFrameValue};
use crate::{
    Effect, EffectConstruction, Exit, LibraryDefect, NativeContext, PreparedCleanupConfig,
};
use std::future::Future;
use std::sync::Arc;

/// Admitted release operation retaining resource ownership and its execution captures.
struct Operation<
    F: Send + Sync + 'static,
    P: Future<Output = Exit<(), E>> + Send + 'static,
    E: Send + 'static,
    R,
> {
    /// Owned or counted callback captures retained until cleanup dispatch.
    factory: SharedFrameValue<F>,
    /// Pending and completion storage reserved before the release factory is invoked.
    future: FutureReservation<P, (), E>,
    /// Retained application environment passed into acquisition or cleanup.
    environment: Arc<R>,
    /// Execution context retained for cleanup dispatch and outcome publication.
    context: NativeContext,
}
impl<F, P, E, R> Consume<Finish<(), E>, Step> for Operation<F, P, E, R>
where
    E: Send + 'static,
    R: Send + Sync + 'static,
    P: Future<Output = Exit<(), E>> + Send + 'static,
    F: Fn(Arc<R>, NativeContext) -> P + Send + Sync + 'static,
{
    /// Appends the completed cleanup outcome while preserving primary failure and retained ownership through the continuation.
    fn consume(self, finish: Finish<(), E>) -> Step {
        self.future.start_composed(
            || (self.factory.value())(self.environment, self.context),
            finish,
        )
    }
}

/// Cleanup continuation preserving rejected registration as primary while appending cleanup failures.
struct Rejected<E: Send + 'static> {
    /// Original operation outcome preserved while cleanup failures are appended.
    primary: Exit<(), E>,
    /// Pre-admitted cleanup configuration or accumulator retained for this operation.
    cleanup: crate::CleanupFailures<E>,
    /// One-shot continuation invoked after this operation's settlement work completes.
    finish: Finish<(), E>,
    /// Consumed callback frame kept alive through the terminal continuation or abandonment.
    _retained: Option<RuntimeFrame>,
}
impl<E: Send + 'static> Consume<Exit<(), E>, Step> for Rejected<E> {
    /// Appends the completed cleanup outcome while preserving primary failure and retained ownership through the continuation.
    fn consume(self, cleanup: Exit<(), E>) -> Step {
        let mut result =
            crate::PreparedCleanupAccumulator::from_reserved(self.primary, self.cleanup);
        result.append_cleanup(cleanup);
        self.finish.call(result.finish()).unwrap_or(Step::Done)
    }
}

/// Retain a reusable release factory and its registration controls in the
/// scope's selected storage.
pub(super) fn register_factory<E, R, F>(
    scope: &Scope<E>,
    storage: &EffectConstruction<R, E>,
    factory: F,
) -> Effect<(), E, R>
where
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: Fn() -> crate::Release<E, R> + Send + Sync + 'static,
{
    let factory = match storage.capture(factory) {
        Ok(factory) => factory,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let scope = match scope.try_clone() {
        Ok(scope) => scope,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let on_capacity = storage.on_capacity;
    Effect::new_in(storage, move |environment, context, finish| {
        let reserve = || {
            let context = context.try_protected()?;
            let frames = context.frames().ok_or(MemoryError::MissingRuntimeStorage)?;
            let factory = factory.try_clone()?;
            let panic_diagnostic = scope
                .prepared_handle()
                .ok_or(MemoryError::MissingRuntimeStorage)?
                .reserve_panic()?
                .ok_or(MemoryError::MissingRuntimeStorage)?;
            let release_context = context.try_capture()?;
            let callback =
                move |finish| match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                    (factory.value())()
                })) {
                    Ok(release) => release.execute(environment, release_context, finish),
                    Err(panic) => runtime::finish(
                        finish,
                        Exit::Die(runtime::panic_defect(Some(panic_diagnostic), panic)),
                    ),
                };
            let operation = frames.reserve()?;
            let rejection = frames.reserve::<Rejected<E>>()?;
            let cleanup = scope
                .prepared_handle()
                .ok_or(MemoryError::MissingRuntimeStorage)?
                .reserve_cleanup_buffer()?;
            Ok::<_, MemoryError>((
                Registered::from_prepared(operation, callback),
                rejection,
                cleanup,
            ))
        };
        let (finalizer, rejection, cleanup) = match reserve() {
            Ok(reserved) => reserved,
            Err(error) => {
                return runtime::finish(finish, runtime::capacity_failure(on_capacity, error));
            }
        };
        match Scope::register_inner(&scope.inner, finalizer) {
            Ok(()) => runtime::finish(finish, Exit::Success(())),
            Err(error) => {
                let (finalizer, primary) = match error {
                    RegistrationError::Closed(finalizer) => (
                        finalizer,
                        Exit::Die(LibraryDefect::ScopeRegistrationClosed.into()),
                    ),
                    RegistrationError::Full(finalizer) => (
                        finalizer,
                        runtime::capacity_failure(on_capacity, MemoryError::NoSlot),
                    ),
                };
                finalizer.execute_prepared_with(|retained| {
                    Once::prepared(
                        rejection,
                        Rejected {
                            primary,
                            cleanup,
                            finish,
                            _retained: retained,
                        },
                    )
                })
            }
        }
    })
}

/// Admits callback, future, and refusal-cleanup controls before registering the native release; rejection awaits that release immediately.
pub(super) fn register<E, R, F, P>(
    scope: &Scope<E>,
    storage: &EffectConstruction<R, E>,
    cleanup: &PreparedCleanupConfig<E>,
    factory: F,
    tag: Option<usize>,
) -> Effect<(), E, R>
where
    E: Send + 'static,
    R: Send + Sync + 'static,
    P: Future<Output = Exit<(), E>> + Send + 'static,
    F: Fn(Arc<R>, NativeContext) -> P + Send + Sync + 'static,
{
    let cleanup = match cleanup.try_clone() {
        Ok(cleanup) => cleanup,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let factory = match storage.recipes.reserve::<F>() {
        Ok(frame) => frame.initialize_shared(factory),
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let scope = match scope.try_clone() {
        Ok(scope) => scope,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let on_capacity = storage.on_capacity;
    Effect::new_in(storage, move |environment, context, finish| {
        let reserve = || {
            let context = context.try_protected()?;
            let frames = context.frames().ok_or(MemoryError::MissingRuntimeStorage)?;
            let operation = frames.reserve::<Settlement<Operation<F, P, E, R>, ()>>()?;
            let abandoned = |()| ();
            let abandon = frames.reserve()?;
            let future = FutureReservation::<P, (), E>::reserve(frames)?;
            let rejection = frames.reserve::<Rejected<E>>()?;
            let cleanup = cleanup.reserve_failures()?;
            let factory = factory.try_clone()?;
            let mut finalizer = Registered::from_prepared_settlement(
                operation,
                Settlement {
                    operation: Operation {
                        factory,
                        future,
                        environment: Arc::clone(&environment),
                        context: NativeContext::from_context(context),
                    },
                    guard: (),
                },
                abandon,
                abandoned,
            );
            if let Some(tag) = tag {
                finalizer.set_retirement_tag(tag);
            }
            Ok::<_, MemoryError>((finalizer, rejection, cleanup))
        };
        let (finalizer, rejection, cleanup) = match reserve() {
            Ok(reserved) => reserved,
            Err(error) => {
                return finish
                    .call(runtime::capacity_failure(on_capacity, error))
                    .unwrap_or(Step::Done);
            }
        };
        match Scope::register_inner(&scope.inner, finalizer) {
            Ok(()) => finish.call(Exit::Success(())).unwrap_or(Step::Done),
            Err(error) => {
                let (finalizer, primary) = match error {
                    RegistrationError::Closed(finalizer) => (
                        finalizer,
                        Exit::Die(LibraryDefect::ScopeRegistrationClosed.into()),
                    ),
                    RegistrationError::Full(finalizer) => (
                        finalizer,
                        runtime::capacity_failure(on_capacity, MemoryError::NoSlot),
                    ),
                };
                finalizer.execute_prepared_with(|retained| {
                    Once::prepared(
                        rejection,
                        Rejected {
                            primary,
                            cleanup,
                            finish,
                            _retained: retained,
                        },
                    )
                })
            }
        }
    })
}

#[cfg(test)]
/// Contract checks for registration sequence, retirement, and primary/cleanup failure preservation.
mod tests {
    use super::super::{FinalizerBatch, Phase};
    use super::*;
    use crate::memory::{
        Bytes, FramePool, MemoryPlan, Partition, PreparedMemory, RegionId, RunFrames,
    };
    use crate::{Cancellation, HasCancellation, effect, effect_finalizer};
    use futures_executor::block_on;
    use std::alloc::Layout;
    use std::future::{Future, poll_fn};
    use std::sync::{
        Mutex,
        atomic::{AtomicBool, AtomicUsize, Ordering},
    };
    use std::task::{Context, Poll, Waker};

    /// Region identifier used by the fixture's explicitly provisioned memory.
    const REGION: RegionId = RegionId::named("typed-scope-registration");
    #[derive(Debug, PartialEq, Eq)]
    /// Fixture error separating capacity refusal from cleanup failure.
    enum Error {
        /// Physical capacity refusal preserved in its explicit memory/error channel.
        Capacity(
            /** Owned payload whose lifetime is retained by this variant or adapter. */ MemoryError,
        ),
        /// Fixture application error distinguishing cleanup failure from capacity refusal.
        Cleanup,
    }
    /// Shared test callbacks, cancellation state, storage, and ordering observations.
    struct Environment {
        /// Counted frame pool used for concrete callback recipe storage.
        recipes: FramePool<'static>,
        /// Cooperative cancellation capability passed to the admitted job.
        cancellation: Cancellation,
        /// Shared invocation count used to check one-shot or wake behavior.
        calls: AtomicUsize,
        /// Shared flag indicating whether the cleanup factory was entered.
        entered: AtomicBool,
        /// Wake flag consumed by workers when deciding whether an entry needs another poll.
        ready: AtomicBool,
        /// Shared record of callback invocation order used to check cleanup sequencing.
        order: Mutex<Vec<usize>>,
    }
    impl HasCancellation for Environment {
        /// Borrows the fixture cancellation capability used by the ordinary cleanup test.
        fn cancellation(&self) -> &Cancellation {
            &self.cancellation
        }
    }
    /// Prepared storage and execution owners retained for the complete registration-test lifecycle.
    struct Fixture {
        /// Prepared memory owner retained for the complete lifetime of the fixture.
        _memory: PreparedMemory<'static>,
        /// Shared fixture environment retaining callback counters and selected storage.
        env: Arc<Environment>,
        /// Retained construction storage used to build descriptions without changing their domain.
        storage: EffectConstruction<Environment, Error>,
        /// Pre-admitted cleanup configuration or accumulator retained for this operation.
        cleanup: PreparedCleanupConfig<Error>,
        /// Physical frame demand or frame pool retained for the selected transition payloads.
        frames: RunFrames,
        /// Finalizer batch retained and popped in reverse registration order.
        work: FramePool<'static>,
        /// Pre-admitted pending-future storage or concrete future-type witness.
        pending: FramePool<'static>,
        /// Three pre-admitted provider event leases associated with this submission.
        diagnostics: FramePool<'static>,
    }
    impl Fixture {
        // These engine tests deliberately seed Closed and zero-capacity Full
        // states. Build their private state directly rather than bypassing the
        // public DSL constructor rule or nesting an executor in a scoped body.
        /// Constructs a test scope with the requested phase and finalizer adapter so rejection paths can be checked directly.
        fn scope(phase: Phase, finalizers: FinalizerBatch<Error>) -> Scope<Error> {
            let inner = Scope::new_inner(finalizers);
            inner.state.lock().phase = phase;
            Scope {
                inner: crate::scope::owner::Owner::System(Arc::new(inner)),
            }
        }
        /// Creates the value from the supplied owners without starting its deferred business callback.
        fn new() -> Result<Self, MemoryError> {
            let bytes = Bytes::new(2 * 1024 * 1024);
            let memory = MemoryPlan::new(
                bytes,
                &[Partition {
                    id: REGION,
                    capacity: bytes,
                }],
            )?
            .metadata(REGION)?
            .alignment(64)?
            .prepare()?;
            let layout =
                Layout::from_size_align(4096, 64).map_err(|_| MemoryError::InvalidLayout)?;
            let env = Arc::new(Environment {
                recipes: memory.frames(REGION, 16, layout)?,
                cancellation: Cancellation::try_new()?,
                calls: AtomicUsize::new(0),
                entered: AtomicBool::new(false),
                ready: AtomicBool::new(false),
                order: Mutex::new(Vec::new()),
            });
            let storage = effect! { construction; environment: &*env, select: |env: &Environment| &env.recipes, on_capacity: Error::Capacity, }?;
            let work = memory.frames(REGION, 64, layout)?;
            let pending = memory.frames(REGION, 32, layout)?;
            let frames = RunFrames::new(work.try_clone()?, pending.try_clone()?)?
                .with_cancellation(&memory, REGION, 16, 0)?;
            let diagnostics = memory.frames(
                REGION,
                2,
                crate::PreparedCleanupPool::<Error>::frame_layout(),
            )?;
            let cleanup = PreparedCleanupConfig::new(
                crate::PreparedCleanupPool::prepare(&memory, REGION, 2, 2)?,
                diagnostics.try_clone()?,
            );
            Ok(Self {
                _memory: memory,
                env,
                storage,
                cleanup,
                frames,
                work,
                pending,
                diagnostics,
            })
        }
        /// Asserts that work, pending-future, and panic-diagnostic pools have no active reservations.
        fn settled(&self) {
            assert_eq!(self.work.active(), 0);
            assert_eq!(self.pending.active(), 0);
            assert_eq!(self.diagnostics.active(), 0);
        }
    }

    #[test]
    /// Verifies prepared factory capture refunds on refusal before invocation.
    fn prepared_factory_capture_refunds_on_refusal_before_invocation() -> Result<(), MemoryError> {
        let fixture = Fixture::new()?;
        let callbacks = fixture._memory.frames(
            REGION,
            8,
            Layout::from_size_align(4096, 64).map_err(|_| MemoryError::InvalidLayout)?,
        )?;
        let pool = crate::effect_scope! { prepare_pool; memory: &fixture._memory, metadata: REGION, scopes: 1,
        limits: crate::PreparedScopeLimits { finalizers: 1, segments: 0 }, callbacks: callbacks,
        cleanup: fixture.cleanup.try_clone()?, }?;
        let owner = pool.checkout()?;
        let scope = crate::effect_scope! { from_prepared; scope: owner.handle()?, storage: &fixture.storage, }?;
        let before = fixture.env.recipes.active();
        let calls = Arc::clone(&fixture.env);
        let (program, allocations) = crate::telemetry::counted_test_allocations(|| {
            crate::effect_finalizer! { release; scope: scope, release: move || {
                calls.calls.fetch_add(1, Ordering::SeqCst);
                crate::effect_resource! { release_sync; body: || (), }
            }, }
        });
        assert_eq!(allocations, 0);
        assert!(fixture.env.recipes.active() > before);
        // The fixture supplies no factory panic diagnostic authority. Refuse
        // registration instead of constructing a global diagnostic on panic.
        let held = (0..2)
            .map(|_| fixture.cleanup.reserve_failures())
            .collect::<Result<Vec<_>, _>>()?;
        let outcome = block_on(
            program.run_with_frames(Arc::clone(&fixture.env), fixture.frames.try_clone()?),
        );
        assert!(matches!(
            outcome,
            Exit::Fail(Error::Capacity(MemoryError::MissingRuntimeStorage))
        ));
        assert_eq!(fixture.env.calls.load(Ordering::SeqCst), 0);
        assert!(scope.inner.state.lock().finalizers.is_empty());
        drop(program);
        assert_eq!(fixture.env.recipes.active(), before);
        drop(held);
        fixture.settled();
        Ok(())
    }

    #[test]
    /// Verifies closed registration runs cleanup once and preserves both channels.
    fn closed_registration_runs_cleanup_once_and_preserves_both_channels() -> Result<(), MemoryError>
    {
        for fail in [false, true] {
            let fixture = Fixture::new()?;
            let scope = Fixture::scope(Phase::Closed, FinalizerBatch::system());
            let program = effect_finalizer! { future; storage: &fixture.storage, cleanup: &fixture.cleanup, scope: scope,
                release: move |env, native| async move {
                    let cancellation = match native.cancellation() {Ok(cancellation)=>cancellation,Err(error)=>return Exit::Fail(Error::Capacity(error))};
                    assert!(!cancellation.is_requested());
                    env.calls.fetch_add(1, Ordering::SeqCst);
                    if fail { Exit::Fail(Error::Cleanup) } else { Exit::Success(()) }
                },
            };
            let outcome = block_on(
                program.run_with_frames(Arc::clone(&fixture.env), fixture.frames.try_clone()?),
            );
            if fail {
                assert!(
                    matches!(&outcome, Exit::FinalizationFailed(crate::Finalization {
                    primary: crate::PrimaryOutcome::Defected(defect), first: crate::CleanupFailure::ReleaseFailure(Error::Cleanup), ..
                }) if defect == &crate::Defect::from(LibraryDefect::ScopeRegistrationClosed))
                );
            } else {
                assert!(
                    matches!(&outcome, Exit::Die(defect) if defect == &crate::Defect::from(LibraryDefect::ScopeRegistrationClosed))
                );
            }
            assert_eq!(fixture.env.calls.load(Ordering::SeqCst), 1);
            drop(outcome);
            fixture.settled();
        }
        Ok(())
    }

    #[test]
    /// Verifies full registration is typed capacity and still owns cleanup.
    fn full_registration_is_typed_capacity_and_still_owns_cleanup() -> Result<(), MemoryError> {
        for fail in [false, true] {
            let fixture = Fixture::new()?;
            let scope = Fixture::scope(Phase::Open, FinalizerBatch::Empty);
            let program = effect_finalizer! { future; storage: &fixture.storage, cleanup: &fixture.cleanup, scope: scope,
                release: move |env, native| async move {
                    let cancellation = match native.cancellation() {Ok(cancellation)=>cancellation,Err(error)=>return Exit::Fail(Error::Capacity(error))};
                        assert!(!cancellation.is_requested()); env.calls.fetch_add(1, Ordering::SeqCst);
                    if fail { Exit::Fail(Error::Cleanup) } else { Exit::Success(()) }
                },
            };
            let outcome = block_on(
                program.run_with_frames(Arc::clone(&fixture.env), fixture.frames.try_clone()?),
            );
            if fail {
                assert!(matches!(
                    &outcome,
                    Exit::FinalizationFailed(crate::Finalization {
                        primary: crate::PrimaryOutcome::Failed(Error::Capacity(
                            MemoryError::NoSlot
                        )),
                        first: crate::CleanupFailure::ReleaseFailure(Error::Cleanup),
                        ..
                    })
                ));
            } else {
                assert!(matches!(
                    &outcome,
                    Exit::Fail(Error::Capacity(MemoryError::NoSlot))
                ));
            }
            assert_eq!(fixture.env.calls.load(Ordering::SeqCst), 1);
            drop(outcome);
            fixture.settled();
        }
        Ok(())
    }

    #[test]
    /// Verifies rejection control refusal does not register or invoke factory.
    fn rejection_control_refusal_does_not_register_or_invoke_factory() -> Result<(), MemoryError> {
        let fixture = Fixture::new()?;
        let scope = Fixture::scope(Phase::Open, FinalizerBatch::system());
        let program = effect_finalizer! { future; storage: &fixture.storage, cleanup: &fixture.cleanup, scope: scope,
            release: |env, _native| async move { env.calls.fetch_add(1, Ordering::SeqCst); Exit::Success(()) },
        };
        // Operation, abandonment and pending/completion fit; the separate
        // rejection continuation must still be acquired before registration.
        let held = (0..28)
            .map(|_| fixture.pending.reserve::<u8>())
            .collect::<Result<Vec<_>, _>>()?;
        let outcome = block_on(
            program.run_with_frames(Arc::clone(&fixture.env), fixture.frames.try_clone()?),
        );
        assert!(matches!(outcome, Exit::Fail(Error::Capacity(_))));
        assert_eq!(fixture.env.calls.load(Ordering::SeqCst), 0);
        assert!(scope.inner.state.lock().finalizers.is_empty());
        drop(held);
        fixture.settled();
        Ok(())
    }

    #[test]
    /// Verifies closed factory panic is retained as cleanup defect.
    fn closed_factory_panic_is_retained_as_cleanup_defect() -> Result<(), MemoryError> {
        #[expect(
            clippy::panic,
            reason = "exercise the reserved future factory panic boundary"
        )]
        /// Builds the fixture's concrete cleanup future and records its invocation.
        fn factory(
            env: Arc<Environment>,
            _native: NativeContext,
        ) -> std::future::Ready<Exit<(), Error>> {
            env.calls.fetch_add(1, Ordering::SeqCst);
            std::panic::panic_any(17_usize)
        }
        let fixture = Fixture::new()?;
        let scope = Fixture::scope(Phase::Closed, FinalizerBatch::system());
        let program = effect_finalizer! { future; storage: &fixture.storage, cleanup: &fixture.cleanup, scope: scope, release: factory, };
        let outcome = block_on(
            program.run_with_frames(Arc::clone(&fixture.env), fixture.frames.try_clone()?),
        );
        assert!(
            matches!(&outcome, Exit::FinalizationFailed(crate::Finalization {
            primary: crate::PrimaryOutcome::Defected(defect), first: crate::CleanupFailure::ReleaseDefect(_), ..
        }) if defect == &crate::Defect::from(LibraryDefect::ScopeRegistrationClosed))
        );
        assert_eq!(fixture.env.calls.load(Ordering::SeqCst), 1);
        drop(outcome);
        fixture.settled();
        Ok(())
    }

    #[test]
    /// Verifies ordinary scope keeps lifo and masks pending cleanup after cancellation.
    fn ordinary_scope_keeps_lifo_and_masks_pending_cleanup_after_cancellation()
    -> Result<(), MemoryError> {
        let fixture = Fixture::new()?;
        let callbacks = fixture._memory.frames(
            REGION,
            8,
            Layout::from_size_align(4096, 64).map_err(|_| MemoryError::InvalidLayout)?,
        )?;
        let pool = crate::effect_scope! {
            prepare_pool; memory: &fixture._memory, metadata: REGION, scopes: 1,
            limits: crate::PreparedScopeLimits { finalizers: 2, segments: 0 },
            callbacks: callbacks, cleanup: fixture.cleanup.try_clone()?,
        }?;
        let owner = pool.checkout()?;
        let scope = crate::effect_scope! {
            from_prepared; scope: owner.handle()?, storage: &fixture.storage,
        }?;
        for index in [1, 2] {
            let program = effect_finalizer! { future; storage: &fixture.storage, cleanup: &fixture.cleanup, scope: scope,
                release: move |env, native| {
                    let mut entered = false;
                    poll_fn(move |_cx| {
                        let cancellation = match native.cancellation() {Ok(cancellation)=>cancellation,Err(error)=>return Poll::Ready(Exit::Fail(Error::Capacity(error)))};
                        assert!(!cancellation.is_requested());
                        if !entered { entered = true; env.entered.store(true, Ordering::SeqCst); }
                        if !env.ready.load(Ordering::SeqCst) { return Poll::Pending; }
                        env.order.lock().unwrap_or_else(std::sync::PoisonError::into_inner).push(index);
                        Poll::Ready(Exit::Success(()))
                    })
                },
            };
            assert!(matches!(
                block_on(program.run_cancellable_with_frames(
                    Arc::clone(&fixture.env),
                    fixture.frames.try_clone()?
                )),
                Exit::Success(())
            ));
        }
        assert!(fixture.env.cancellation.request());
        let mut closing = Box::pin(
            scope
                .close::<Environment>()
                .run_with_frames(Arc::clone(&fixture.env), fixture.frames.try_clone()?),
        );
        let mut context = Context::from_waker(Waker::noop());
        for _ in 0..128 {
            assert!(closing.as_mut().poll(&mut context).is_pending());
            if fixture.env.entered.load(Ordering::SeqCst) {
                break;
            }
        }
        assert!(fixture.env.entered.load(Ordering::SeqCst));
        fixture.env.ready.store(true, Ordering::SeqCst);
        assert!(matches!(
            block_on(closing),
            Exit::Success(crate::ScopeCloseStatus::Clean)
        ));
        assert_eq!(
            *fixture
                .env
                .order
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner),
            vec![2, 1]
        );
        drop(scope);
        drop(owner);
        fixture.settled();
        Ok(())
    }
}
