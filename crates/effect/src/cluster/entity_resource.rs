//! Resources owned by one entity activation.

use super::ClusterOwner;
use crate::{Effect, ResourceValue, Scope};
use crate::{
    effect, effect_map, effect_map_error, effect_provide_some, effect_scope_acquire, effect_sync,
    service,
};
use std::sync::Arc;

/// Type alias for entity acquire in cluster entity resource.
///
/// # Type parameters
/// - `T`: Value or item type.
/// - `E`: Domain-error type.
/// - `R`: Environment type.
type EntityAcquire<T, E, R> = dyn Fn(&ClusterOwner) -> Effect<T, E, R> + Send + Sync;

/// Scoped live state for one activation.
///
/// The descriptor is reusable, while
/// every open reacquires a fresh T and registers exactly one awaited release.
/// T is never placed in a message-store record or activation token.
///
/// # Type parameters
/// - `T`: Value or item type.
/// - `E`: Domain-error type.
/// - `R`: Environment type.
pub struct EntityResource<T, E, R>
where
    T: Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    acquire: Arc<EntityAcquire<T, E, R>>,
    release: Arc<dyn Fn(T) -> Effect<(), E, R> + Send + Sync>,
}

impl<T, E, R> Clone for EntityResource<T, E, R>
where
    T: Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    ///
    /// # Returns
    /// Type: `Self`.
    fn clone(&self) -> Self {
        Self {
            acquire: Arc::clone(&self.acquire),
            release: Arc::clone(&self.release),
        }
    }
}

impl<T, E, R> EntityResource<T, E, R>
where
    T: Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    /// Describe owner-dependent acquisition and owned release callbacks without acquiring a resource; open later rechecks activation before exposing it.
    #[must_use]
    pub fn new(
        acquire: impl Fn(&ClusterOwner) -> Effect<T, E, R> + Send + Sync + 'static,
        release: impl Fn(T) -> Effect<(), E, R> + Send + Sync + 'static,
    ) -> Self {
        Self {
            acquire: Arc::new(acquire),
            release: Arc::new(release),
        }
    }
}

/// Acquisition, release, clock or activation-store failures while opening a fenced resource.
pub enum EntityResourceError<E, S> {
    /// Resource acquisition/release or the supplied time effect failed in its original typed channel.
    Resource(E),
    /// The activation store failed while checking the owner after acquisition.
    Store(S),
    /// Acquisition completed after activation ownership expired or was replaced; the scope still owns disposal.
    StaleOwnership,
}
impl<T: Send + Sync + 'static, E: Send + 'static, R: Send + Sync + 'static>
    EntityResource<T, E, R>
{
    /// Lazily acquire into scope, then recheck the exact activation owner before exposing live state.
    ///
    /// `now` supplies the check time in R. A stale or failed check never publishes the
    /// resource to the caller; scope ownership still guarantees its eventual protected
    /// release. Store and resource failures remain distinct typed channels.
    pub fn open<S: Send + 'static>(
        &self,
        scope: &Scope<EntityResourceError<E, S>>,
        owner: ClusterOwner,
        now: impl Fn() -> Effect<crate::UtcMillis, E, R> + Send + Sync + 'static,
    ) -> Effect<ResourceValue<T>, EntityResourceError<E, S>, R>
    where
        R: super::HasClusterActivationStore,
        R::Store: super::ClusterActivationStore<Error = S>,
    {
        use super::ClusterActivationStore;
        let acquire = Arc::clone(&self.acquire);
        let release = Arc::clone(&self.release);
        let check_owner = owner.clone();
        let now = Arc::new(now);
        {
            let __dsl_program = effect_scope_acquire! {
            scope: scope, acquire: effect_map_error! { program: { let __dsl_factory = move || acquire(&owner); effect! { __dsl_factory()? } }, map: EntityResourceError::Resource, }, release: move |value| {
                                effect_map_error! { program: release(value), map: EntityResourceError::Resource, }
                            },
            };
            effect! { let check_owner = check_owner.clone(); let now = now.clone(); let value = __dsl_program.clone()?; {
                let owner = check_owner.clone();
                let check_owner = check_owner.clone();
                let now = Arc::clone(&now);
                { let __dsl_program = { let __dsl_left_program = effect_map_error! { program: { let __dsl_factory = move || now(); effect! { __dsl_factory()? } }, map: EntityResourceError::Resource, }; let __dsl_right_program = crate::effect_from_result! { once; result: Ok(value), }; effect! { let __dsl_right_program = __dsl_right_program.clone(); let __dsl_left_program = __dsl_left_program.clone(); let __dsl_left = __dsl_left_program?; let __dsl_right = __dsl_right_program?; (__dsl_left, __dsl_right) } }; effect! { let check_owner = check_owner.clone(); let owner = owner.clone(); let (now , value) = __dsl_program.clone()?; {
                        let owner = owner.clone();
                        let check_owner = check_owner;
                        { let __dsl_program = { let __dsl_left_program = { let __dsl_program = service! { env: |env: &R| env.cluster_activation_store(), }; effect! { let owner = owner.clone(); let store = __dsl_program.clone()?; {
                                effect_provide_some! { program: effect_map_error! { program: store
                                    .inspect_activation(owner.address), map: EntityResourceError::Store, }, project: |_: &R| (), }
                            }? } }; let __dsl_right_program = crate::effect_from_result! { once; result: Ok(value), }; effect! { let __dsl_right_program = __dsl_right_program.clone(); let __dsl_left_program = __dsl_left_program.clone(); let __dsl_left = __dsl_left_program?; let __dsl_right = __dsl_right_program?; (__dsl_left, __dsl_right) } }; effect! { let check_owner = check_owner.clone(); let (status , value) = __dsl_program.clone()?; {
                                crate::effect_from_result! { once; result: if status.is_some_and(|status| {
                                        status.phase == super::ActivationPhase::Active
                                            && status.lease.owner == check_owner
                                            && now < status.lease.lease_until
                                    }) {
                                        Ok(value)
                                    } else {
                                        Err(EntityResourceError::StaleOwnership)
                                    }, }
                            }? } }
                    }? } }
            }? }
        }
    }
}

/// Reusable acquisition factory sharing the activation's owner and scope.
type PlanAcquire<A, E, R> = dyn Fn(Scope<E>, ClusterOwner) -> Effect<A, E, R> + Send + Sync;

type StoredInvoke<A, E, R> =
    fn(&crate::memory::ErasedSharedFrame, Scope<E>, ClusterOwner) -> Effect<A, E, R>;

enum PlanFactory<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> {
    Ordinary(Arc<PlanAcquire<A, E, R>>),
    Stored {
        recipe: crate::memory::ErasedSharedFrame,
        invoke: StoredInvoke<A, E, R>,
        on_capacity: fn(crate::memory::MemoryError) -> E,
    },
    Refused(
        crate::memory::MemoryError,
        fn(crate::memory::MemoryError) -> E,
    ),
}

/// A reusable activation-owned resource program.
///
/// Construction is inert; `acquire` executes
/// under the supplied scope. Nested plans retain that same owner, and cleanup belongs to
/// the activation rather than the lexical block which assembles its live state.
pub struct EntityResourcePlan<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> {
    /// Factory retaining typed acquisition and cleanup errors in one scope channel.
    acquire: PlanFactory<A, E, R>,
}
impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> Clone
    for EntityResourcePlan<A, E, R>
{
    /// Share the plan description without copying acquired values.
    fn clone(&self) -> Self {
        let acquire = match &self.acquire {
            PlanFactory::Ordinary(factory) => PlanFactory::Ordinary(Arc::clone(factory)),
            PlanFactory::Stored {
                recipe,
                invoke,
                on_capacity,
            } => match recipe.try_clone() {
                Ok(recipe) => PlanFactory::Stored {
                    recipe,
                    invoke: *invoke,
                    on_capacity: *on_capacity,
                },
                Err(error) => PlanFactory::Refused(error, *on_capacity),
            },
            PlanFactory::Refused(error, on_capacity) => PlanFactory::Refused(*error, *on_capacity),
        };
        Self { acquire }
    }
}
impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> EntityResourcePlan<A, E, R> {
    /// Describe acquisition into an existing activation scope; the callback must retain that owner.
    pub fn new(
        acquire: impl Fn(Scope<E>, ClusterOwner) -> Effect<A, E, R> + Send + Sync + 'static,
    ) -> Self {
        Self {
            acquire: PlanFactory::Ordinary(Arc::new(acquire)),
        }
    }
    fn from_stored<F>(storage: &crate::EffectConstruction<R, E>, factory: F) -> Self
    where
        F: Fn(Scope<E>, ClusterOwner) -> Effect<A, E, R> + Send + Sync + 'static,
    {
        fn invoke<A, E, R, F>(
            recipe: &crate::memory::ErasedSharedFrame,
            scope: Scope<E>,
            owner: ClusterOwner,
        ) -> Effect<A, E, R>
        where
            A: Send + 'static,
            E: Send + 'static,
            R: Send + Sync + 'static,
            F: Fn(Scope<E>, ClusterOwner) -> Effect<A, E, R> + Send + Sync + 'static,
        {
            // SAFETY: from_stored pairs this dispatcher with a frame containing exactly F.
            let factory = unsafe { recipe.typed_ref_unchecked::<F>() };
            factory(scope, owner)
        }
        let on_capacity = storage.on_capacity;
        let acquire = match storage.capture(factory) {
            Ok(recipe) => PlanFactory::Stored {
                recipe: recipe.into_erased(),
                invoke: invoke::<A, E, R, F>,
                on_capacity,
            },
            Err(error) => PlanFactory::Refused(error, on_capacity),
        };
        Self { acquire }
    }
    /// Execute lazily in the supplied scope. Partial acquisition remains protected by its owner.
    pub fn acquire(&self, scope: Scope<E>, owner: ClusterOwner) -> Effect<A, E, R> {
        match &self.acquire {
            PlanFactory::Ordinary(acquire) => {
                let acquire = Arc::clone(acquire);
                let factory = move || match scope.try_clone() {
                    Ok(retained) => acquire(retained, owner.clone()),
                    Err(error) => {
                        crate::effect! { from_exit_once; exit: crate::internal::runtime::frame_capacity_failure(scope.authority().map(|(_, mapper)| mapper), error), }
                    }
                };
                effect! { factory()? }
            }
            PlanFactory::Stored { recipe, invoke, .. } => invoke(recipe, scope, owner),
            PlanFactory::Refused(error, on_capacity) => {
                Effect::capacity_refused(*error, *on_capacity)
            }
        }
    }
    /// Lift an ordinary Effect without replacing the enclosing activation scope.
    #[must_use]
    pub fn from_effect(effect: Effect<A, E, R>) -> Self {
        Self::new(move |_, _| effect.clone())
    }
    /// Reconstruct a helper on every acquisition rather than eagerly creating its locals.
    pub fn defer(factory: impl Fn() -> Self + Send + Sync + 'static) -> Self {
        Self::new(move |scope, owner| factory().acquire(scope, owner))
    }
    /// Produce a fresh value on acquisition, with no payload Clone requirement.
    pub fn succeed_with(value: impl Fn() -> A + Send + Sync + 'static) -> Self {
        Self::from_effect(effect_sync! { body: value, })
    }
    /// Transform live state while retaining the existing resource owner.
    pub fn map<B: Send + 'static>(
        self,
        map: impl Fn(A) -> B + Send + Sync + 'static,
    ) -> EntityResourcePlan<B, E, R> {
        let map = Arc::new(map);
        EntityResourcePlan::new(move |scope, owner| {
            let map = Arc::clone(&map);
            effect_map! { program: self.acquire(scope, owner), map: move |value| map(value), }
        })
    }
    /// Compose dependent acquisitions under the same activation and scope.
    pub fn flat_map<B: Send + 'static>(
        self,
        next: impl Fn(A) -> EntityResourcePlan<B, E, R> + Send + Sync + 'static,
    ) -> EntityResourcePlan<B, E, R> {
        let next = Arc::new(next);
        EntityResourcePlan::new(move |scope, owner| {
            let next = Arc::clone(&next);
            {
                let retained = match scope.try_clone() {
                    Ok(retained) => retained,
                    Err(error) => {
                        return crate::effect! { from_exit_once; exit: crate::internal::runtime::frame_capacity_failure(scope.authority().map(|(_, mapper)| mapper), error), };
                    }
                };
                let acquired = self.acquire(retained, owner.clone());
                crate::effect! { bind; program: acquired, body: move |value| {
                    let retained = match scope.try_clone() {
                        Ok(retained) => retained,
                        Err(error) => return crate::effect! { from_exit_once; exit: crate::internal::runtime::frame_capacity_failure(scope.authority().map(|(_, mapper)| mapper), error), },
                    };
                    next(value).acquire(retained, owner.clone())
                }, }
            }
        })
    }
    /// Map acquisition and registered finalizer failures together, before changing the scope type.
    ///
    /// A child scope retains the original error type and registers one protected close in the
    /// parent scope. Already registered finalizers are never moved to an incompatible owner.
    pub fn map_error<F: Send + 'static>(
        self,
        storage: &crate::EffectConstruction<R, E>,
        target: &crate::EffectConstruction<R, F>,
        execution: &crate::PreparedScopedExecution<E>,
        map: impl Fn(E) -> F + Send + Sync + 'static,
    ) -> EntityResourcePlan<A, F, R> {
        let admitted = (|| {
            Ok::<_, crate::memory::MemoryError>((
                crate::scope::child::Authority::retain(storage, execution)?,
                target.try_clone()?,
                target.capture(map)?,
            ))
        })();
        let (authority, target_selected, map) = match admitted {
            Ok(admitted) => admitted,
            Err(error) => {
                let on_capacity = target.on_capacity;
                return EntityResourcePlan {
                    acquire: PlanFactory::Refused(error, on_capacity),
                };
            }
        };
        EntityResourcePlan::from_stored(target, move |parent, owner| {
            let cleanup = match parent
                .prepared_handle()
                .ok_or(crate::memory::MemoryError::MissingRuntimeStorage)
                .and_then(|scope| scope.cleanup_config())
                .and_then(crate::PreparedCleanupConfig::try_clone)
            {
                Ok(cleanup) => cleanup,
                Err(error) => return Effect::construction_refused(&target_selected, error),
            };
            let map_child = match map.try_clone() {
                Ok(map) => map,
                Err(error) => return Effect::construction_refused(&target_selected, error),
            };
            let child = Scope::<E>::make_child(
                &authority.storage,
                &target_selected,
                &authority.execution,
                parent,
                move |error| (map_child.value())(error),
            );
            let source = self.clone();
            let target = match target_selected.try_clone() {
                Ok(storage) => storage,
                Err(error) => return Effect::construction_refused(&target_selected, error),
            };
            let map = match map.try_clone() {
                Ok(map) => map,
                Err(error) => return Effect::construction_refused(&target_selected, error),
            };
            crate::effect! {bind;storage:&target_selected,program:child,body:move|child| {
                let map=match map.try_clone(){Ok(map)=>map,Err(error)=>return Effect::construction_refused(&target,error)};
                crate::scope::child::map_program(source.acquire(child,owner.clone()),&target,&cleanup,move|error|(map.value())(error))
            },}
        })
    }
    /// Generated native body bridge. Resources remain in the externally supplied activation scope.
    #[doc(hidden)]
    pub fn from_body<F>(
        factory: impl Fn(EntityPlanContext<E, R>) -> F + Send + Sync + 'static,
    ) -> Self
    where
        F: std::future::Future<Output = Result<A, crate::Exit<A, E>>> + Send + 'static,
    {
        let factory = Arc::new(factory);
        Self::new(move |scope, owner| {
            let factory = Arc::clone(&factory);
            Effect::new(move |env, context, finish| {
                use crate::internal::runtime::{self, Step};
                use futures_util::FutureExt;
                let retained = match scope.try_clone() {
                    Ok(retained) => retained,
                    Err(error) => {
                        return runtime::finish(
                            finish,
                            runtime::frame_capacity_failure(
                                scope.authority().map(|(_, mapper)| mapper),
                                error,
                            ),
                        );
                    }
                };
                let bridge =
                    crate::internal::macro_future::MacroContext::with_scope(env, context, retained);
                let owner = owner.clone();
                let factory = Arc::clone(&factory);
                Step::composed(Box::pin(async move {
                    let result = std::panic::AssertUnwindSafe(async {
                        factory(EntityPlanContext {
                            context: bridge,
                            owner,
                        })
                        .await
                    })
                    .catch_unwind()
                    .await;
                    runtime::finish(
                        finish,
                        match result {
                            Ok(Ok(value)) => crate::Exit::Success(value),
                            Ok(Err(failure)) => failure,
                            Err(panic) => crate::Exit::Die(crate::Defect::from_panic(panic)),
                        },
                    )
                }))
            })
        })
    }
}
impl<T: Send + Sync + 'static, E: Send + 'static, R: Send + Sync + 'static>
    EntityResource<T, E, R>
{
    /// Adapt a fenced resource with an explicitly typed check-time Effect. Both acquisition
    /// and release use `EntityResourceError`, retaining the post-acquisition ownership check.
    pub fn plan<S: Send + 'static>(
        self,
        now: impl Fn() -> Effect<crate::UtcMillis, E, R> + Send + Sync + 'static,
    ) -> EntityResourcePlan<ResourceValue<T>, EntityResourceError<E, S>, R>
    where
        R: super::HasClusterActivationStore,
        R::Store: super::ClusterActivationStore<Error = S>,
    {
        let now = Arc::new(now);
        EntityResourcePlan::new(move |scope, owner| {
            let now = Arc::clone(&now);
            self.open(&scope, owner, move || now())
        })
    }
}

/// Admission is sealed to existing Effects, resources and nested activation plans.
mod plan_sealed {
    /// Prevents consumers from installing an alternate evaluator through macro binding.
    pub trait Sealed {}
    impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> Sealed
        for super::EntityResourcePlan<A, E, R>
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
    impl<T: Send + Sync + 'static, E: Send + 'static, R: Send + Sync + 'static> Sealed
        for super::EntityResource<T, E, R>
    {
    }
}
/// Typed activation macro bridge retaining the owner, scope and failure channel.
#[doc(hidden)]
pub trait EntityPlanBindable<E: Send + 'static, R: Send + Sync + 'static>:
    plan_sealed::Sealed
{
    /// Value moved out of successful acquisition.
    type Value: Send + 'static;
    /// Execute under the current owner and scope, registering cleanup before publishing resources.
    fn in_activation(self, scope: Scope<E>, owner: ClusterOwner) -> Effect<Self::Value, E, R>;
}
impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> EntityPlanBindable<E, R>
    for EntityResourcePlan<A, E, R>
{
    /// Nested plan success value.
    type Value = A;
    /// Reuse rather than replace the owning activation scope.
    fn in_activation(self, scope: Scope<E>, owner: ClusterOwner) -> Effect<A, E, R> {
        self.acquire(scope, owner)
    }
}
impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> EntityPlanBindable<E, R>
    for Effect<A, E, R>
{
    /// Ordinary Effect success value.
    type Value = A;
    /// Execute ordinary initialization without ending the activation's resource lifetime.
    fn in_activation(self, _: Scope<E>, _: ClusterOwner) -> Self {
        self
    }
}
impl<T: Send + Sync + 'static, E: Send + 'static, R: Send + Sync + 'static> EntityPlanBindable<E, R>
    for crate::ResourceBinding<T, E, R>
{
    /// Checked resource handle sharing only ownership metadata.
    type Value = ResourceValue<T>;
    /// Register the binding exactly once in the externally owned scope.
    fn in_activation(self, scope: Scope<E>, _: ClusterOwner) -> Effect<Self::Value, E, R> {
        self.acquire_scoped(scope)
    }
}
impl<T, E, S, R> EntityPlanBindable<EntityResourceError<E, S>, R> for EntityResource<T, E, R>
where
    T: Send + Sync + 'static,
    E: Send + 'static,
    S: Send + 'static,
    R: super::HasClusterActivationStore + crate::HasWallClock + Send + Sync + 'static,
    R::Store: super::ClusterActivationStore<Error = S>,
    R::Clock: crate::WallClock<Error = E>,
{
    /// Fenced resource handle; state itself is not copied.
    type Value = ResourceValue<T>;
    /// Use the environment's wall clock for the existing post-acquisition fencing check.
    fn in_activation(
        self,
        scope: Scope<EntityResourceError<E, S>>,
        owner: ClusterOwner,
    ) -> Effect<Self::Value, EntityResourceError<E, S>, R> {
        self.open(&scope, owner, Effect::wall_now)
    }
}
/// Generated-code context which retains activation ownership throughout dependent binds.
#[doc(hidden)]
pub struct EntityPlanContext<E: Send + 'static, R: Send + Sync + 'static> {
    /// Existing runtime, trace context and externally owned scope.
    context: crate::internal::macro_future::MacroContext<E, R>,
    /// Fencing identity shared by all nested acquisitions.
    owner: ClusterOwner,
}
impl<E: Send + 'static, R: Send + Sync + 'static> EntityPlanContext<E, R> {
    /// Bind only supported operations while sharing this activation's owner and scope.
    ///
    /// # Errors
    /// Returns scope retention refusal through the selected capacity mapper, or the complete bound operation failure without losing its cleanup outcome.
    pub async fn bind<P: EntityPlanBindable<E, R>, A: Send + 'static>(
        &self,
        program: P,
    ) -> Result<P::Value, crate::Exit<A, E>> {
        let scope = self.context.scope().map_err(|error| {
            crate::internal::runtime::frame_capacity_failure(
                self.context
                    .scope_ref()
                    .authority()
                    .map(|(_, mapper)| mapper),
                error,
            )
        })?;
        self.context
            .bind(program.in_activation(scope, self.owner.clone()))
            .await
    }
    /// Observe interruption between native loop iterations without releasing activation resources.
    ///
    /// # Errors
    /// Returns the complete cooperation failure, including interruption and runtime storage refusal.
    pub async fn cooperate<A: Send + 'static>(&self) -> Result<(), crate::Exit<A, E>> {
        self.context.cooperate().await
    }
}

#[cfg(test)]
mod mapped_plan_tests {
    use super::*;
    use crate::memory::{Bytes, MemoryError, MemoryPlan, Partition, RegionId, RunFrames};
    use std::alloc::Layout;

    #[test]
    fn mapped_plan_construction_and_refusal_use_only_supplied_recipes() -> Result<(), MemoryError> {
        let region = RegionId::named("mapped-plan-construction");
        let capacity = Bytes::new(128 * 1024);
        let memory = MemoryPlan::new(
            capacity,
            &[Partition {
                id: region,
                capacity,
            }],
        )?
        .metadata(region)?
        .alignment(64)?
        .prepare()?;
        let layout = Layout::from_size_align(4096, 64).map_err(|_| MemoryError::InvalidLayout)?;
        let recipes = memory.frames(region, 2, layout)?;
        let one_recipe = memory.frames(region, 1, layout)?;
        let frames = RunFrames::new(
            memory.frames(region, 1, layout)?,
            memory.frames(region, 1, layout)?,
        )?;
        let scopes = crate::effect_scope! { prepare_pool;
            memory: &memory, metadata: region, scopes: 1,
            limits: crate::PreparedScopeLimits { finalizers: 0, segments: 0 },
            callbacks: memory.frames(region, 1, layout)?,
        }?;
        let execution =
            crate::effect_scope! { prepare_execution; scopes: &scopes, frames: &frames, }?;
        let storage =
            effect! { construction; pool: &recipes, on_capacity: std::convert::identity, }?;
        let limited =
            effect! { construction; pool: &one_recipe, on_capacity: std::convert::identity, }?;
        let source: EntityResourcePlan<(), MemoryError, ()> = crate::entity_resource! { () };
        let (mapped, allocations) = crate::telemetry::counted_test_allocations(|| {
            source
                .clone()
                .map_error(&storage, &storage, &execution, std::convert::identity)
        });
        assert_eq!(allocations, 0);
        assert_eq!(recipes.active(), 2);
        let alias = mapped.clone();
        drop(mapped);
        assert_eq!(recipes.active(), 2);
        let ((), allocations) = crate::telemetry::counted_test_allocations(|| drop(alias));
        assert_eq!(allocations, 0);
        assert_eq!(recipes.active(), 0);

        let (refused, allocations) = crate::telemetry::counted_test_allocations(|| {
            source.map_error(&storage, &limited, &execution, std::convert::identity)
        });
        assert!(matches!(
            refused.acquire,
            PlanFactory::Refused(MemoryError::NoSlot, _)
        ));
        assert_eq!(allocations, 0);
        assert_eq!(
            one_recipe.active(),
            0,
            "failed plan admission retained its mapper"
        );
        Ok(())
    }
}
