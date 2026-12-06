//! Linear construction permits: actual retained target/vacancy, not copied IDs.
//! Construction capacity is distinct from the returned execution tree's demand.
use super::layer::{LayerSpec, Scoped, ScopedExecution};
use super::{
    Bytes, Continuation, Demand, Description, Environment, FramePool, Layout, MemoryError,
    PhantomData, PreparedMemory, PreparedRunContext, RegionId, Spec, Success, Transition,
    output_origin_reserve,
};
use crate::{PreparedScope, PrimaryOutcomeRef, scope::PreparedScopeEntry};

/// Linear ownership of a reserved entry in one actual prepared scope.
pub struct ScopePermit<E: Send + 'static> {
    /// Reserved entry retained under the actual prepared scope.
    entry: PreparedScopeEntry<E>,
}
/// Acquisition description and primary-aware release factory awaiting an actual scope permit.
pub struct ScopedRecipe<A, F, C> {
    /// Acquisition description or backing used before publication.
    acquire: A,
    /// Release callback or reserved release state for the acquired value.
    release: F,
    /// Tracks type relationships without storing an additional value.
    marker: PhantomData<fn() -> C>,
}
/// Scoped recipe bound to the retained ownership of its actual target entry.
pub struct BoundScoped<A: Description, F, C> {
    // User recipe/captures drop before their actual target ownership.
    /// Retained description used to construct the execution state.
    recipe: ScopedRecipe<A, F, C>,
    /// Permission retained until the protected work finishes or retires.
    permit: ScopePermit<A::Error>,
}
/// Rejected scope binding returning both the untouched recipe and its retained permit.
pub struct TargetMismatch<E: Send + 'static, A, F, C> {
    /// Untouched acquisition and release recipe returned after target mismatch.
    pub recipe: ScopedRecipe<A, F, C>,
    /// Retained scope-entry permit returned after target mismatch.
    pub permit: ScopePermit<E>,
}
/// Construct an acquisition and primary-aware release recipe awaiting a scope permit.
pub fn recipe<A, F, C>(acquire: A, release: F) -> ScopedRecipe<A, F, C>
where
    A: Description,
    A::Value: Sync,
    C: Description<Value = (), Error = A::Error, Env = A::Env>,
    F: for<'a> FnOnce(A::Value, PrimaryOutcomeRef<'a, A::Error>) -> C + Send + 'static,
{
    ScopedRecipe {
        acquire,
        release,
        marker: PhantomData,
    }
}
/// Scoped recipe whose acquisition succeeds with unit before the finalizer factory runs.
pub type FinalizerRecipe<C, F> =
    ScopedRecipe<Success<(), <C as Spec>::Error, <C as Spec>::Env>, F, C>;
/// Checked target-binding result preserving recipe and permit on a target mismatch.
pub type CheckedBound<E, A, F, C> = Result<BoundScoped<A, F, C>, TargetMismatch<E, A, F, C>>;
/// One-shot primary-aware factory constructing a unit-valued cleanup description.
pub trait FinalizerFactory<C: Description<Value = ()>>:
    for<'a> FnOnce((), PrimaryOutcomeRef<'a, C::Error>) -> C + Send + 'static
{
}
impl<C, F> FinalizerFactory<C> for F
where
    C: Description<Value = ()>,
    F: for<'a> FnOnce((), PrimaryOutcomeRef<'a, C::Error>) -> C + Send + 'static,
{
}
/// Construct a cleanup-only scoped recipe whose factory runs when finalization begins.
pub fn finalizer_recipe<F, C>(factory: F) -> FinalizerRecipe<C, impl FinalizerFactory<C>>
where
    C: Description<Value = ()>,
    F: FnOnce() -> C + Send + 'static,
{
    ScopedRecipe {
        acquire: Success {
            value: (),
            marker: PhantomData,
        },
        release: move |(), _primary: PrimaryOutcomeRef<'_, C::Error>| factory(),
        marker: PhantomData,
    }
}
impl<E: Send + 'static> ScopePermit<E> {
    /// Consume the permit and transfer its actual scope entry.
    pub(super) fn into_entry(self) -> PreparedScopeEntry<E> {
        self.entry
    }
    /// Explicit host/pre-business target reservation. Never clones at bind time.
    pub fn reserve(scope: &PreparedScope<E>) -> Result<Self, MemoryError> {
        Self::preflight(scope)
    }
    /// Check the bound scope owner before transferring the recipe or entry.
    fn preflight(scope: &PreparedScope<E>) -> Result<Self, MemoryError> {
        Ok(Self {
            entry: scope.reserve_entry_preflight()?,
        })
    }
    /// Bind the recipe to this actual scope-entry permit without cloning target ownership.
    pub const fn bind<A, F, C>(self, recipe: ScopedRecipe<A, F, C>) -> BoundScoped<A, F, C>
    where
        A: Description<Error = E>,
        A::Value: Sync,
        C: Description<Value = (), Error = E, Env = A::Env>,
        F: for<'a> FnOnce(A::Value, PrimaryOutcomeRef<'a, E>) -> C + Send + 'static,
    {
        BoundScoped {
            recipe,
            permit: self,
        }
    }
    /// Bind the recipe only when the permit belongs to the supplied scope; return both owners on mismatch.
    pub fn try_bind<A, F, C>(
        self,
        scope: &PreparedScope<E>,
        recipe: ScopedRecipe<A, F, C>,
    ) -> CheckedBound<E, A, F, C>
    where
        A: Description<Error = E>,
        A::Value: Sync,
        C: Description<Value = (), Error = E, Env = A::Env>,
        F: for<'a> FnOnce(A::Value, PrimaryOutcomeRef<'a, E>) -> C + Send + 'static,
    {
        if self.entry.matches(scope) {
            Ok(self.bind(recipe))
        } else {
            Err(TargetMismatch {
                recipe,
                permit: self,
            })
        }
    }
}
impl<A: Description, F, C> BoundScoped<A, F, C> {
    /// Recover the actual scope permit and untouched acquisition/release recipe.
    pub fn unbind(self) -> (ScopePermit<A::Error>, ScopedRecipe<A, F, C>) {
        (self.permit, self.recipe)
    }
}
/// Sealing trait for constructing scope-bound descriptions.
mod construction_sealed {
    /// Private implementation boundary preventing external implementations of this contract.
    pub trait Sealed {}
}
/// Closed finite construction shape; values contain no invocation permits.
pub trait Construction: construction_sealed::Sealed + Send + Sync + 'static {
    /// Linear scope-entry ownership matching this construction shape.
    type Permits<E: Send + 'static>: Send + 'static;
    /// Compute the number of linear permits required by the closed construction shape.
    fn count() -> Result<usize, MemoryError>;
    /// Reserve the concrete owners required by this operation, returning a memory error when the selected capacity is unavailable.
    fn reserve<E: Send + 'static>(
        scope: &PreparedScope<E>,
    ) -> Result<Self::Permits<E>, MemoryError>;
}
/// Finite construction shape reserving one actual scope-entry permit.
#[derive(Clone, Copy, Debug)]
pub struct ScopeConstruction;
/// Construct the closed shape representing one actual scope-entry permit.
#[must_use]
pub const fn construction() -> ScopeConstruction {
    ScopeConstruction
}
impl construction_sealed::Sealed for ScopeConstruction {}
impl Construction for ScopeConstruction {
    /// Scope permissions admitted before execution.
    type Permits<E: Send + 'static> = ScopePermit<E>;
    /// Report the count tracked by this state.
    fn count() -> Result<usize, MemoryError> {
        Ok(1)
    }
    /// Reserve the concrete backing needed to admit this operation.
    fn reserve<E: Send + 'static>(
        scope: &PreparedScope<E>,
    ) -> Result<Self::Permits<E>, MemoryError> {
        ScopePermit::preflight(scope)
    }
}
impl construction_sealed::Sealed for () {}
impl Construction for () {
    /// Scope permissions admitted before execution.
    type Permits<E: Send + 'static> = ();
    /// Report the count tracked by this state.
    fn count() -> Result<usize, MemoryError> {
        Ok(0)
    }
    /// Reserve the concrete backing needed to admit this operation.
    fn reserve<E: Send + 'static>(_scope: &PreparedScope<E>) -> Result<(), MemoryError> {
        Ok(())
    }
}
impl<L: Construction, R: Construction> construction_sealed::Sealed for (L, R) {}
impl<L: Construction, R: Construction> Construction for (L, R) {
    /// Scope permissions admitted before execution.
    type Permits<E: Send + 'static> = (L::Permits<E>, R::Permits<E>);
    /// Report the count tracked by this state.
    fn count() -> Result<usize, MemoryError> {
        L::count()?
            .checked_add(R::count()?)
            .ok_or(MemoryError::ArithmeticOverflow)
    }
    /// Reserve the concrete backing needed to admit this operation.
    fn reserve<E: Send + 'static>(
        scope: &PreparedScope<E>,
    ) -> Result<Self::Permits<E>, MemoryError> {
        Ok((L::reserve(scope)?, R::reserve(scope)?))
    }
}
impl<A, F, C> Description for BoundScoped<A, F, C>
where
    A: Description,
    A::Value: Sync,
    C: Description<Value = (), Error = A::Error, Env = A::Env>,
    F: for<'a> FnOnce(A::Value, PrimaryOutcomeRef<'a, A::Error>) -> C + Send + 'static,
{
}
impl<A, F, C> Spec for BoundScoped<A, F, C>
where
    A: Description,
    A::Value: Sync,
    C: Description<Value = (), Error = A::Error, Env = A::Env>,
    F: for<'a> FnOnce(A::Value, PrimaryOutcomeRef<'a, A::Error>) -> C + Send + 'static,
{
    /// Success value produced by this description.
    type Value = super::ResourceValue<A::Value>;
    /// Expected failure type carried by this description.
    type Error = A::Error;
    /// Environment required by this description.
    type Env = A::Env;
    /// Reusable provisioned backing required by this description.
    type Storage = <Scoped<A, F, C> as LayerSpec>::Storage;
    /// Per-invocation ownership reserved before dispatch.
    type Admission<V: Send + 'static> = ScopedExecution<A, F, C, V>;
    /// Provision reusable backing for the selected invocation capacity.
    fn provision<V: Send + 'static>(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: usize,
        frames: &FramePool<'static>,
        cleanup: Option<&crate::PreparedCleanupConfig<Self::Error>>,
    ) -> Result<Self::Storage, MemoryError> {
        let _ = cleanup;
        <Scoped<A, F, C> as LayerSpec>::provision::<V>(memory, region, capacity, frames, cleanup)
    }
    /// Compute the bytes needed for the selected backing capacity.
    fn storage_bytes<V: Send + 'static>(
        capacity: usize,
        layout: Layout,
    ) -> Result<Bytes, MemoryError> {
        <Scoped<A, F, C> as LayerSpec>::storage_bytes::<V>(capacity, layout)
    }
    // The descriptor owns its ACTUAL construction permit. Never reserve a
    // second independently selected target/promise in this execution admission.
    /// Count the finalizer entries needed from the enclosing scope.
    fn scope_finalizers() -> Result<usize, MemoryError> {
        Ok(0)
    }
    /// Compute the concrete per-invocation storage demand for this description.
    fn shape<V: Send + 'static>() -> Result<Demand, MemoryError> {
        <Scoped<A, F, C> as LayerSpec>::shape::<V>()
    }
    /// Reserve the concrete backing needed to admit this operation.
    fn reserve<V: Send + 'static>(
        frames: &FramePool<'static>,
        storage: &Self::Storage,
        environment: &Environment<Self::Env>,
        context: &PreparedRunContext<V, Self::Error>,
    ) -> Result<Self::Admission<V>, MemoryError> {
        let origin =
            output_origin_reserve::<Self::Env, V, Self::Error>(frames, environment, context)?;
        let admitted = (|| {
            let protected = context.protected()?;
            Scoped::<A, F, C>::reserve_execution(frames, storage, environment, context, &protected)
        })();
        match admitted {
            Ok(admitted) => {
                origin
                    .attach(environment.try_clone()?)
                    .map_err(|(error, _)| error)?;
                Ok(admitted)
            }
            Err(error) => Err(error),
        }
    }
    /// Admit the operation using the enclosing scope and its cleanup context.
    fn reserve_scoped<V: Send + 'static>(
        frames: &FramePool<'static>,
        storage: &Self::Storage,
        environment: &Environment<Self::Env>,
        context: &PreparedRunContext<V, Self::Error>,
        _enclosing: &PreparedScope<Self::Error>,
        enclosing_cleanup: &PreparedRunContext<V, Self::Error>,
    ) -> Result<Self::Admission<V>, MemoryError> {
        let origin =
            output_origin_reserve::<Self::Env, V, Self::Error>(frames, environment, context)?;
        let admitted = Scoped::<A, F, C>::reserve_execution(
            frames,
            storage,
            environment,
            context,
            enclosing_cleanup,
        );
        match admitted {
            Ok(admitted) => {
                origin
                    .attach(environment.try_clone()?)
                    .map_err(|(error, _)| error)?;
                Ok(admitted)
            }
            Err(error) => Err(error),
        }
    }
    /// Start the description with its matching admission and result continuation.
    fn dispatch<V: Send + 'static>(
        self,
        admission: Self::Admission<V>,
        finish: Continuation<Self::Value, Self::Error>,
    ) -> Transition {
        let recipe = self.recipe;
        Transition(Scoped::<A, F, C>::execute_recipe(
            recipe.acquire,
            recipe.release,
            admission,
            self.permit.entry,
            finish.0,
        ))
    }
}
