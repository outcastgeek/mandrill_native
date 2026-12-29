//! Reusable tracked programs which carry one evaluation's read context through Effect composition.

use super::{Atom, AtomDependencyError, AtomReadContext, AtomRef, AtomRefError};
use crate::internal::macro_future::{AsyncBindable, MacroContext};
use crate::memory::{ErasedSharedFrame, MemoryError};
use crate::{
    Effect, EffectConstruction, Exit, PreparedCleanupConfig, PreparedScopePool, ResourceBinding,
    SharedValue,
};
use crate::{effect, effect_map, effect_sync};
use std::future::Future;

type Evaluate<A, E, R> =
    fn(&ErasedSharedFrame, AtomReadContext, fn(MemoryError) -> E) -> Effect<A, E, R>;

struct Recipe<F, R, E> {
    storage: EffectConstruction<R, E>,
    run: F,
}

/// A reusable tracked description. Evaluation uses the supplied read context,
/// while the immutable factory and its aliases live in the caller's recipe pool.
pub struct AtomProgram<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> {
    recipe: Result<ErasedSharedFrame, MemoryError>,
    evaluate: Option<Evaluate<A, E, R>>,
    on_capacity: fn(MemoryError) -> E,
}

impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> Clone
    for AtomProgram<A, E, R>
{
    fn clone(&self) -> Self {
        Self {
            recipe: self
                .recipe
                .as_ref()
                .map_err(|error| *error)
                .and_then(ErasedSharedFrame::try_clone),
            evaluate: self.evaluate,
            on_capacity: self.on_capacity,
        }
    }
}

impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> AtomProgram<A, E, R> {
    fn refused(storage: &EffectConstruction<R, E>, error: MemoryError) -> Self {
        Self {
            recipe: Err(error),
            evaluate: None,
            on_capacity: storage.on_capacity,
        }
    }

    /// Describe evaluation under the active read context. Construction performs no reads.
    pub fn new(
        storage: &EffectConstruction<R, E>,
        run: impl Fn(AtomReadContext) -> Effect<A, E, R> + Send + Sync + 'static,
    ) -> Self {
        Self::with_recipe(storage, move |_, context| run(context))
    }

    fn with_recipe<F>(storage: &EffectConstruction<R, E>, run: F) -> Self
    where
        F: Fn(&EffectConstruction<R, E>, AtomReadContext) -> Effect<A, E, R>
            + Send
            + Sync
            + 'static,
    {
        fn evaluate<A, E, R, F>(
            owner: &ErasedSharedFrame,
            context: AtomReadContext,
            on_capacity: fn(MemoryError) -> E,
        ) -> Effect<A, E, R>
        where
            A: Send + 'static,
            E: Send + 'static,
            R: Send + Sync + 'static,
            F: Fn(&EffectConstruction<R, E>, AtomReadContext) -> Effect<A, E, R>
                + Send
                + Sync
                + 'static,
        {
            let Some(recipe) = owner.downcast_ref::<Recipe<F, R, E>>() else {
                return Effect::capacity_refused(MemoryError::InvalidLayout, on_capacity);
            };
            let stored = match owner.try_clone() {
                Ok(stored) => stored,
                Err(error) => return Effect::construction_refused(&recipe.storage, error),
            };
            effect! {
                storage: &recipe.storage;
                let program = stored.downcast_ref::<Recipe<F, R, E>>().map_or_else(
                    || Effect::capacity_refused(MemoryError::InvalidLayout, on_capacity),
                    |recipe| match context.try_clone() {
                        Ok(context) => (recipe.run)(&recipe.storage, context),
                        Err(error) => Effect::construction_refused(&recipe.storage, error),
                    },
                );
                program?
            }
        }
        let captured = (|| {
            storage.capture(Recipe {
                storage: storage.try_clone()?,
                run,
            })
        })();
        match captured {
            Ok(recipe) => Self {
                recipe: Ok(recipe.into_erased()),
                evaluate: Some(evaluate::<A, E, R, F>),
                on_capacity: storage.on_capacity,
            },
            Err(error) => Self::refused(storage, error),
        }
    }

    /// Lazily run with the supplied evaluation context, preserving dependency observations.
    pub fn evaluate(&self, context: AtomReadContext) -> Effect<A, E, R> {
        match (&self.recipe, self.evaluate) {
            (Ok(recipe), Some(evaluate)) => evaluate(recipe, context, self.on_capacity),
            (Err(error), _) => Effect::capacity_refused(*error, self.on_capacity),
            (Ok(_), None) => Effect::capacity_refused(MemoryError::InvalidLayout, self.on_capacity),
        }
    }

    /// Lift an ordinary Effect. Later tracked reads still use the current context.
    #[must_use]
    pub fn from_effect(storage: &EffectConstruction<R, E>, effect: Effect<A, E, R>) -> Self {
        Self::new(storage, move |_| effect.clone())
    }

    /// Produce a fresh value per evaluation without requiring a cloneable payload.
    pub fn succeed_with(
        storage: &EffectConstruction<R, E>,
        value: impl Fn() -> A + Send + Sync + 'static,
    ) -> Self {
        Self::from_effect(storage, effect_sync! { storage: storage, body: value, })
    }

    /// Rebuild a helper description lazily on each evaluation.
    pub fn defer(
        storage: &EffectConstruction<R, E>,
        factory: impl Fn() -> Self + Send + Sync + 'static,
    ) -> Self {
        Self::new(storage, move |context| factory().evaluate(context))
    }

    /// Transform the success channel while retaining the active tracking context.
    pub fn map<B: Send + 'static>(
        self,
        storage: &EffectConstruction<R, E>,
        map: impl Fn(A) -> B + Send + Sync + 'static,
    ) -> AtomProgram<B, E, R> {
        let map = match storage.capture(map) {
            Ok(map) => map,
            Err(error) => return AtomProgram::refused(storage, error),
        };
        AtomProgram::with_recipe(storage, move |storage, context| {
            let map = match map.try_clone() {
                Ok(map) => map,
                Err(error) => return Effect::construction_refused(storage, error),
            };
            effect_map! { storage: storage, program: self.evaluate(context), map: move |value| (map.value())(value), }
        })
    }

    /// Map the expected error channel, preserving defects and interruption.
    /// Cleanup errors retain their ordering and are mapped through the same callback.
    pub fn map_error<F: Send + 'static>(
        self,
        storage: &EffectConstruction<R, F>,
        cleanup: &PreparedCleanupConfig<F>,
        map: impl Fn(E) -> F + Send + Sync + 'static,
    ) -> AtomProgram<A, F, R> {
        let (map, cleanup) =
            match (|| Ok::<_, MemoryError>((storage.capture(map)?, cleanup.try_clone()?)))() {
                Ok(admitted) => admitted,
                Err(error) => return AtomProgram::refused(storage, error),
            };
        AtomProgram::with_recipe(storage, move |storage, context| {
            let map = match map.try_clone() {
                Ok(map) => map,
                Err(error) => return Effect::construction_refused(storage, error),
            };
            crate::scope::child::map_program(
                self.evaluate(context),
                storage,
                &cleanup,
                move |error| (map.value())(error),
            )
        })
    }

    /// Build a dependent helper under the same read context. Only executed reads are tracked.
    pub fn flat_map<B: Send + 'static>(
        self,
        storage: &EffectConstruction<R, E>,
        next: impl Fn(A) -> AtomProgram<B, E, R> + Send + Sync + 'static,
    ) -> AtomProgram<B, E, R> {
        let next = match storage.capture(next) {
            Ok(next) => next,
            Err(error) => return AtomProgram::refused(storage, error),
        };
        AtomProgram::with_recipe(storage, move |storage, context| {
            let next = match next.try_clone() {
                Ok(next) => next,
                Err(error) => return Effect::construction_refused(storage, error),
            };
            let selected = match context.try_clone() {
                Ok(selected) => selected,
                Err(error) => return Effect::construction_refused(storage, error),
            };
            let on_capacity = storage.on_capacity;
            effect! { bind;
                storage: storage, program: self.evaluate(selected),
                body: move |value| match context.try_clone() {
                    Ok(context) => (next.value())(value).evaluate(context),
                    Err(error) => Effect::capacity_refused(error, on_capacity),
                },
            }
        })
    }

    /// Generated native body bridge. Resources remain owned by this evaluation.
    #[doc(hidden)]
    pub fn from_body<F>(
        storage: &EffectConstruction<R, E>,
        scopes: &PreparedScopePool<E>,
        factory: impl Fn(AtomProgramContext<E, R>) -> F + Send + Sync + 'static,
    ) -> Self
    where
        F: Future<Output = Result<A, Exit<A, E>>> + Send + 'static,
    {
        let (scopes, factory) =
            match (|| Ok::<_, MemoryError>((scopes.try_clone()?, storage.capture(factory)?)))() {
                Ok(admitted) => admitted,
                Err(error) => return Self::refused(storage, error),
            };
        let on_capacity = storage.on_capacity;
        Self::with_recipe(storage, move |storage, tracking| {
            let factory = match factory.try_clone() {
                Ok(factory) => factory,
                Err(error) => return Effect::construction_refused(storage, error),
            };
            crate::internal::macro_future::reusable_macro_scoped_in(
                storage,
                &scopes,
                move |context| {
                    let factory = factory.try_clone();
                    let tracking = tracking.try_clone();
                    async move {
                        let tracking = match tracking {
                            Ok(tracking) => tracking,
                            Err(error) => {
                                return crate::internal::runtime::capacity_failure(
                                    on_capacity,
                                    error,
                                );
                            }
                        };
                        let factory = match factory {
                            Ok(factory) => factory,
                            Err(error) => {
                                return crate::internal::runtime::capacity_failure(
                                    on_capacity,
                                    error,
                                );
                            }
                        };
                        match (factory.value())(AtomProgramContext { context, tracking }).await {
                            Ok(value) => Exit::Success(value),
                            Err(failure) => failure,
                        }
                    }
                },
            )
        })
    }
}

impl<A: Send + Sync + 'static, R: Send + Sync + 'static>
    AtomProgram<crate::PubSubValue<A>, AtomRefError, R>
{
    /// Read a source through the active tracking context using the shared-value boundary.
    #[must_use]
    pub fn read(storage: &EffectConstruction<R, AtomRefError>, source: AtomRef<A>) -> Self {
        Self::new(storage, move |context| context.read(&source))
    }
}

impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static>
    AtomProgram<SharedValue<A>, AtomDependencyError<E>, R>
{
    /// Read a derived dependency through the active context with typed dependency failures.
    #[must_use]
    pub fn read_derived(
        storage: &EffectConstruction<R, AtomDependencyError<E>>,
        source: Atom<A, E, R>,
    ) -> Self {
        Self::new(storage, move |context| context.read_derived(&source))
    }
}

/// Sealing keeps macro inputs limited to tracked programs and existing Effect/resource bindings.
mod sealed {
    /// Internal admission marker; consumers cannot introduce untracked interpreters.
    pub trait Sealed {}
    impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> Sealed
        for super::AtomProgram<A, E, R>
    {
    }
    impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> Sealed
        for crate::Effect<A, E, R>
    {
    }
    impl<T: Send + Sync + 'static, E: Send + 'static, R: Send + Sync + 'static> Sealed
        for crate::ResourceBinding<T, E, R>
    {
    }
}
/// Typed macro admission retaining the context for tracked helpers and scope for resources.
#[doc(hidden)]
pub trait AtomBindable<E: Send + 'static, R: Send + Sync + 'static>: sealed::Sealed {
    /// Value moved from the bound operation.
    type Value: Send + 'static;
    /// Convert to an Effect under the active tracking and evaluation scope.
    fn in_context(
        self,
        tracking: AtomReadContext,
        scope: crate::Scope<E>,
    ) -> Effect<Self::Value, E, R>;
}
impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> AtomBindable<E, R>
    for AtomProgram<A, E, R>
{
    /// The tracked helper's success value.
    type Value = A;
    /// Reuse the current observations rather than creating a replacement context.
    fn in_context(self, tracking: AtomReadContext, _: crate::Scope<E>) -> Effect<A, E, R> {
        self.evaluate(tracking)
    }
}
impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> AtomBindable<E, R>
    for Effect<A, E, R>
{
    /// Ordinary Effect success value.
    type Value = A;
    /// Ordinary Effects do not discard observations belonging to subsequent tracked reads.
    fn in_context(self, _: AtomReadContext, _: crate::Scope<E>) -> Self {
        self
    }
}
impl<T: Send + Sync + 'static, E: Send + 'static, R: Send + Sync + 'static> AtomBindable<E, R>
    for ResourceBinding<T, E, R>
{
    /// Checked resource handle, without copying its payload.
    type Value = crate::ResourceValue<T>;
    /// Register cleanup in the evaluation's scope before exposing the handle.
    fn in_context(self, _: AtomReadContext, scope: crate::Scope<E>) -> Effect<Self::Value, E, R> {
        self.into_scoped_effect(scope)
    }
}
/// Generated-code context sharing the existing Effect runtime and active dependency observations.
#[doc(hidden)]
pub struct AtomProgramContext<E: Send + 'static, R: Send + Sync + 'static> {
    /// Existing runtime bridge used for cancellation and scoped execution.
    context: MacroContext<E, R>,
    /// Read observations shared only within this evaluation.
    tracking: AtomReadContext,
}
impl<E: Send + 'static, R: Send + Sync + 'static> AtomProgramContext<E, R> {
    /// Bind a tracked helper or an ordinary Effect without losing observations.
    /// # Errors
    /// Returns checked scope/tracking admission failure or the bound program's non-success exit through the existing runtime mapper.
    pub async fn bind<P: AtomBindable<E, R>, A: Send + 'static>(
        &self,
        program: P,
    ) -> Result<P::Value, Exit<A, E>> {
        let scope = self.context.scope().map_err(|error| {
            let mapper = self
                .context
                .scope_ref()
                .authority()
                .map(|(_, mapper)| mapper);
            crate::internal::runtime::frame_capacity_failure(mapper, error)
        })?;
        let tracking = self.tracking.try_clone().map_err(|error| {
            let mapper = self
                .context
                .scope_ref()
                .authority()
                .map(|(_, mapper)| mapper);
            crate::internal::runtime::frame_capacity_failure(mapper, error)
        })?;
        self.context.bind(program.in_context(tracking, scope)).await
    }
    /// Cooperatively observe interruption between native loop iterations.
    /// # Errors
    /// Returns an interruption or other non-success exit observed at the cooperative boundary.
    pub async fn cooperate<A: Send + 'static>(&self) -> Result<(), Exit<A, E>> {
        self.context.cooperate().await
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::memory::{Bytes, MemoryPlan, Partition, RegionId, RunFrames};
    use crate::{
        PreparedCleanupPool, PreparedScopeLimits, PubSubOptions, PubSubOverflow, ReplayPolicy,
        atom, effect_scope,
    };
    use std::alloc::Layout;
    use std::num::NonZeroUsize;
    use std::sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    };

    struct AtomProgramFixture {
        _memory: crate::memory::PreparedMemory<'static>,
        recipes: crate::memory::FramePool<'static>,
        limited_recipes: crate::memory::FramePool<'static>,
        frames: RunFrames,
        cleanup: PreparedCleanupConfig<MemoryError>,
        scopes: crate::PreparedScopePool<MemoryError>,
        registry: super::super::AtomRegistry,
    }

    fn atom_program_fixture() -> Result<AtomProgramFixture, Box<dyn std::error::Error>> {
        let region = RegionId::named("atom-program-recipes");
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
        let layout = Layout::from_size_align(8192, 64)?;
        let recipes = memory.frames(region, 64, layout)?;
        let limited_recipes = memory.frames(region, 1, layout)?;
        let frames = RunFrames::new(
            memory.frames(region, 128, layout)?,
            memory.frames(region, 64, layout)?,
        )?
        .with_cancellation(&memory, region, 8, 8)?;
        let cleanup = PreparedCleanupConfig::new(
            PreparedCleanupPool::prepare(&memory, region, 16, 4)?,
            memory.frames(
                region,
                16,
                PreparedCleanupPool::<MemoryError>::frame_layout(),
            )?,
        );
        let scopes = effect_scope! { prepare_pool;
            memory: &memory, metadata: region, scopes: 1,
            limits: PreparedScopeLimits { finalizers: 1, segments: 0 },
            callbacks: memory.frames(region, 8, layout)?, cleanup: cleanup.try_clone()?,
        }?;
        let registry = super::super::AtomRegistry::new(PubSubOptions {
            capacity: NonZeroUsize::MIN,
            overflow: PubSubOverflow::DropNewest,
            replay: ReplayPolicy::None,
        })
        .map_err(|error| format!("atom registry: {error:?}"))?;
        Ok(AtomProgramFixture {
            _memory: memory,
            recipes,
            limited_recipes,
            frames,
            cleanup,
            scopes,
            registry,
        })
    }

    fn verify_mapped_error_refund(
        fixture: &AtomProgramFixture,
        storage: &EffectConstruction<(), MemoryError>,
        calls: &Arc<AtomicUsize>,
        run: &impl Fn(&AtomProgram<usize, MemoryError, ()>) -> Result<Exit<usize, MemoryError>, Box<dyn std::error::Error>>,
    ) -> Result<(), Box<dyn std::error::Error>> {
        let observed = Arc::clone(calls);
        let (native, allocations) = crate::telemetry::counted_test_allocations(|| {
            atom! {
                storage: storage; scopes: &fixture.scopes;
                let observed = observed.clone();
                observed.fetch_add(1, Ordering::SeqCst);
                let failure: Effect<usize, MemoryError> = crate::effect_fail! { error: MemoryError::InvalidLayout, };
                failure?
            }
        });
        assert_eq!(allocations, 0);
        let (mapped, allocations) = crate::telemetry::counted_test_allocations(|| {
            atom! {
                map_error; storage: storage, cleanup: &fixture.cleanup, program: native,
                map: |error| match error {
                    MemoryError::InvalidLayout => MemoryError::OwnerLimit,
                    other @ (MemoryError::ArithmeticOverflow
                    | MemoryError::OwnerLimit
                    | MemoryError::NoSlot
                    | MemoryError::CollectionReservationFailed
                    | MemoryError::Busy
                    | MemoryError::InvalidUtf8Boundary
                    | MemoryError::InvalidRange
                    | MemoryError::MissingRuntimeStorage
                    | MemoryError::UnsupportedRunContract
                    | MemoryError::ConstructionAlreadyBound
                    | MemoryError::ConstructionUnbound
                    | MemoryError::ConstructionDuplicateKey(_)
                    | MemoryError::ConstructionMissingKey(_)
                    | MemoryError::ConstructionTypeMismatch(_)
                    | MemoryError::ConstructionAlreadyClaimed(_)
                    | MemoryError::ControlPoolAlias
                    | MemoryError::ValueTooLarge { .. }
                    | MemoryError::CapacityExceeded { .. }
                    | MemoryError::DuplicateRegion(_)
                    | MemoryError::UnknownRegion(_)
                    | MemoryError::BudgetExceeded { .. }
                    | MemoryError::BackingAllocationFailed
                    | MemoryError::BackingExceedsBudget { .. }
                    | MemoryError::UnsupportedAlignment { .. }
                    | MemoryError::Sealed
                    | MemoryError::NotSealed
                    | MemoryError::PreparedOnly
                    | MemoryError::Closed
                    | MemoryError::Exhausted { .. }) => other,
                },
            }
        });
        assert_eq!(allocations, 0);
        let held = fixture.scopes.checkout()?;
        assert_eq!(run(&mapped)?, Exit::Fail(MemoryError::NoSlot));
        assert_eq!(calls.load(Ordering::SeqCst), 2);
        drop(held);
        assert_eq!(run(&mapped)?, Exit::Fail(MemoryError::OwnerLimit));
        assert_eq!(run(&mapped)?, Exit::Fail(MemoryError::OwnerLimit));
        assert_eq!(calls.load(Ordering::SeqCst), 4);
        drop(mapped);
        assert_eq!(fixture.recipes.active(), 0);
        assert_eq!(fixture.scopes.active(), 0);
        Ok(())
    }

    #[test]
    fn atom_program_recipes_refuse_before_callbacks_and_refund_after_repeated_runs()
    -> Result<(), Box<dyn std::error::Error>> {
        let fixture = atom_program_fixture()?;
        let storage: EffectConstruction<(), MemoryError> = effect! {
            construction;
            pool: &fixture.recipes,
            on_capacity: std::convert::identity,
        }?;
        let limited: EffectConstruction<(), MemoryError> = effect! {
            construction;
            pool: &fixture.limited_recipes,
            on_capacity: std::convert::identity,
        }?;
        let run = |program: &AtomProgram<usize, MemoryError, ()>| -> Result<_, Box<dyn std::error::Error>> {
            let tracking = AtomReadContext::new(fixture.registry.try_clone()?)
                .map_err(|error| format!("atom read context: {error:?}"))?;
            Ok(futures_executor::block_on(
                program
                    .evaluate(tracking)
                    .run_with_frames(Arc::new(()), fixture.frames.try_clone()?),
            ))
        };

        let calls = Arc::new(AtomicUsize::new(0));
        let observed = Arc::clone(&calls);
        let (refused, allocations) = crate::telemetry::counted_test_allocations(|| {
            atom! {
                storage: &limited; scopes: &fixture.scopes;
                let observed = observed.clone();
                observed.fetch_add(1, Ordering::SeqCst);
                1usize
            }
        });
        assert_eq!(allocations, 0);
        assert_eq!(
            fixture.limited_recipes.active(),
            0,
            "partial body admission retained the captured callback"
        );
        assert_eq!(run(&refused)?, Exit::Fail(MemoryError::NoSlot));
        assert_eq!(calls.load(Ordering::SeqCst), 0);

        let observed = Arc::clone(&calls);
        let (base, allocations) = crate::telemetry::counted_test_allocations(|| {
            atom! {
                factory; storage: &storage, body: move |_: AtomReadContext| {
                    observed.fetch_add(1, Ordering::SeqCst);
                    effect_sync! { body: || 4usize, }
                },
            }
        });
        assert_eq!(allocations, 0);
        let (mapped, allocations) = crate::telemetry::counted_test_allocations(|| {
            atom! {
                map; storage: &storage, program: base, map: |value| value + 2,
            }
        });
        assert_eq!(allocations, 0);
        assert_eq!(calls.load(Ordering::SeqCst), 0);
        let retained = storage.try_clone()?;
        let (composed, allocations) = crate::telemetry::counted_test_allocations(|| {
            atom! {
                flat_map; storage: &storage, program: mapped,
                next: move |value| AtomProgram::succeed_with(&retained, move || value * 2),
            }
        });
        assert_eq!(allocations, 0);
        let alias = composed.clone();
        drop(composed);
        assert_eq!(run(&alias)?, Exit::Success(12));
        assert_eq!(run(&alias)?, Exit::Success(12));
        assert_eq!(calls.load(Ordering::SeqCst), 2);
        assert!(fixture.recipes.active() > 0);
        drop(alias);
        assert_eq!(fixture.recipes.active(), 0);
        verify_mapped_error_refund(&fixture, &storage, &calls, &run)
    }
}
