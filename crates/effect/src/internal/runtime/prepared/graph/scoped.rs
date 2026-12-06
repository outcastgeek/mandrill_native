//! Generated scope bodies use the canonical prepared Scope/Closing protocol.
//! Construction promises and the whole body/close tree precede user factories.
use super::resource::Closing;
use super::scope_binding::Construction;
use super::{
    AssertUnwindSafe, Bytes, Consume, Continuation, Demand, Description, Environment, Exit, Finish,
    FramePool, FrameReservation, Layout, MemoryError, Once, PhantomData, PreparedMemory,
    PreparedRunContext, RegionId, Spec, Step, Transition, catch_unwind, output_origin_reserve,
    output_origin_shape,
};
use crate::{PreparedScope, PreparedScopeLimits, PreparedScopePool};

/// Sealing traits for the concrete descriptions accepted by this module.
mod sealed {
    /// Private implementation boundary preventing external implementations of this contract.
    pub trait Sealed {}
}
/// Factory contract producing the concrete description run inside a prepared scope.
pub trait ScopeBody<N: Description, P: Construction>: sealed::Sealed + Send + 'static {
    /// Build the concrete scope body from its selected prepared scope and construction permits.
    fn build(self, scope: PreparedScope<N::Error>, permits: P::Permits<N::Error>) -> N;
}
/// Adapter treating a supplied callback as a prepared scope body factory.
pub struct ScopeFactory<F>(#[doc = "Factory invoked with the admitted scope."] F);
/// Adapter for constructing a prepared scope body with explicit construction authority.
pub struct ScopeConstructor<F>(#[doc = "Constructor used to bind the program to the scope."] F);
/// Adapter retaining a concrete program description as the prepared scope body.
pub struct ProgramBody<N>(#[doc = "Concrete description retained as the scope body."] N);
impl<F> sealed::Sealed for ScopeFactory<F> {}
impl<F> sealed::Sealed for ScopeConstructor<F> {}
impl<N> sealed::Sealed for ProgramBody<N> {}
impl<F, N> ScopeBody<N, ()> for ScopeFactory<F>
where
    N: Description,
    F: FnOnce(PreparedScope<N::Error>) -> N + Send + 'static,
{
    /// Construct the concrete state using the admitted backing.
    fn build(self, scope: PreparedScope<N::Error>, (): ()) -> N {
        (self.0)(scope)
    }
}
impl<F, N, P> ScopeBody<N, P> for ScopeConstructor<F>
where
    N: Description,
    P: Construction,
    F: FnOnce(PreparedScope<N::Error>, P::Permits<N::Error>) -> N + Send + 'static,
{
    /// Construct the concrete state using the admitted backing.
    fn build(self, scope: PreparedScope<N::Error>, permits: P::Permits<N::Error>) -> N {
        (self.0)(scope, permits)
    }
}
impl<N: Description> ScopeBody<N, ()> for ProgramBody<N> {
    /// Construct the concrete state using the admitted backing.
    fn build(self, _scope: PreparedScope<N::Error>, (): ()) -> N {
        self.0
    }
}
/// Description whose execution owns a prepared scope and ordered finalization.
pub struct Scoped<B, N: Description, P: Construction> {
    /// Operation or admitted storage for the body phase.
    body: B,
    /// Tracks type relationships without storing an additional value.
    marker: PhantomData<fn() -> (N, P)>,
}
/// Prepared scoped description wrapping an existing concrete program body.
pub type ScopedProgram<N> = Scoped<ProgramBody<N>, N, ()>;
/// Construct a prepared scoped program from its body factory.
#[must_use]
pub fn scope<F, N>(body: F) -> Scoped<ScopeFactory<F>, N, ()>
where
    N: Description,
    F: FnOnce(PreparedScope<N::Error>) -> N + Send + 'static,
{
    Scoped {
        body: ScopeFactory(body),
        marker: PhantomData,
    }
}
/// Construct a prepared scope body with explicit finite construction permits.
#[must_use]
pub fn scope_construct<F, N, P>(body: F, _construction: P) -> Scoped<ScopeConstructor<F>, N, P>
where
    N: Description,
    P: Construction,
    F: FnOnce(PreparedScope<N::Error>, P::Permits<N::Error>) -> N + Send + 'static,
{
    Scoped {
        body: ScopeConstructor(body),
        marker: PhantomData,
    }
}
/// Pair the scoped program with the backing selected for execution.
#[must_use]
pub(super) fn scope_program<N: Description>(program: N) -> ScopedProgram<N> {
    Scoped {
        body: ProgramBody(program),
        marker: PhantomData,
    }
}
/// Reusable provisioned backing for scoped execution.
pub struct Storage<S, E: Send + 'static> {
    /// Operation or admitted storage for the body phase.
    body: S,
    /// Provisioned backing for scopes opened by this operation.
    scopes: PreparedScopePool<E>,
}
impl<E: Send + 'static> Storage<(), E> {
    /// Construct a scoped program from a single concrete description.
    pub(super) const fn for_leaf(scopes: PreparedScopePool<E>) -> Self {
        Self { body: (), scopes }
    }
}
/// Concrete per-invocation reservations for scoped execution.
pub struct Admission<B: ScopeBody<N, P>, N: Description, P: Construction, V: Send + 'static> {
    /// Entry backing used when dispatch starts the operation.
    entry: FrameReservation<'static, Entry<B, N, P, V>>,
    /// Operation or admitted storage for the body phase.
    body: N::Admission<V>,
    /// Scope authority retained through this operation.
    scope: PreparedScope<N::Error>,
    /// Permissions reserved for the protected work.
    permits: P::Permits<N::Error>,
    /// State and controls for driving scope closure.
    closing: Closing<N, V>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, N::Error>,
    /// Optional reservation for a panic diagnostic from this operation.
    panic: Option<crate::PreparedPanicReservation>,
}
/// Owns the description or value retained at this entry point.
struct Entry<B: ScopeBody<N, P>, N: Description, P: Construction, V: Send + 'static> {
    /// Operation or admitted storage for the body phase.
    body: B,
    /// Concrete reservations retained until execution or abandonment.
    admission: N::Admission<V>,
    /// Scope authority retained through this operation.
    scope: PreparedScope<N::Error>,
    /// Permissions reserved for the protected work.
    permits: P::Permits<N::Error>,
    /// State and controls for driving scope closure.
    closing: Closing<N, V>,
    /// Continuation that receives the completed operation outcome.
    finish: Finish<N::Value, N::Error>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, N::Error>,
    /// Optional reservation for a panic diagnostic from this operation.
    panic: Option<crate::PreparedPanicReservation>,
}
impl<B, N, P, V> Consume<(), Step> for Entry<B, N, P, V>
where
    B: ScopeBody<N, P>,
    N: Description,
    P: Construction,
    V: Send + 'static,
{
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, (): ()) -> Step {
        let finish = self.closing.continuation(self.finish);
        if self.context.is_cancelled() {
            return finish.call(Exit::Interrupted).unwrap_or(Step::Done);
        }
        match catch_unwind(AssertUnwindSafe(|| {
            self.body.build(self.scope, self.permits)
        })) {
            Ok(body) => body.dispatch(self.admission, Continuation(finish)).0,
            Err(payload) => finish
                .call(Exit::Die(super::super::panic_defect(self.panic, payload)))
                .unwrap_or(Step::Done),
        }
    }
}
/// Report the finalizer demand of the enclosed description.
fn finalizers<N: Description, P: Construction>() -> Result<usize, MemoryError> {
    N::scope_finalizers()?
        .checked_add(P::count()?)
        .ok_or(MemoryError::ArithmeticOverflow)
}
impl<B, N, P> Description for Scoped<B, N, P>
where
    B: ScopeBody<N, P>,
    N: Description,
    P: Construction,
{
}
impl<B, N, P> Spec for Scoped<B, N, P>
where
    B: ScopeBody<N, P>,
    N: Description,
    P: Construction,
{
    /// Success value produced by this description.
    type Value = N::Value;
    /// Expected failure type carried by this description.
    type Error = N::Error;
    /// Environment required by this description.
    type Env = N::Env;
    /// Reusable provisioned backing required by this description.
    type Storage = Storage<N::Storage, N::Error>;
    /// Per-invocation ownership reserved before dispatch.
    type Admission<V: Send + 'static> = Admission<B, N, P, V>;
    /// Provision reusable backing for the selected invocation capacity.
    fn provision<V: Send + 'static>(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: usize,
        frames: &FramePool<'static>,
        cleanup: Option<&crate::PreparedCleanupConfig<Self::Error>>,
    ) -> Result<Self::Storage, MemoryError> {
        let _ = cleanup;
        let limits = PreparedScopeLimits {
            finalizers: finalizers::<N, P>()?,
            segments: 0,
        };
        let scopes = crate::effect_scope! {prepare_pool;memory:memory,metadata:region,scopes:capacity,limits:limits,callbacks:frames.try_clone()?,}?;
        let scopes = scopes.with_cleanup(
            cleanup
                .ok_or(MemoryError::UnsupportedRunContract)?
                .try_clone()?,
        );
        Ok(Storage {
            body: N::provision::<V>(memory, region, capacity, frames, cleanup)?,
            scopes,
        })
    }
    /// Compute the bytes needed for the selected backing capacity.
    fn storage_bytes<V: Send + 'static>(
        capacity: usize,
        layout: Layout,
    ) -> Result<Bytes, MemoryError> {
        N::storage_bytes::<V>(capacity, layout)?.checked_add(
            PreparedScopeLimits {
                finalizers: finalizers::<N, P>()?,
                segments: 0,
            }
            .pool_demand::<N::Error>(capacity)?
            .storage_payload,
        )
    }
    /// Compute the concrete per-invocation storage demand for this description.
    fn shape<V: Send + 'static>() -> Result<Demand, MemoryError> {
        N::shape::<V>()?
            .add(Closing::<N, V>::shape(finalizers::<N, P>()?)?)?
            .add(Demand::cell::<Entry<B, N, P, V>>(false))?
            .add(Demand::panic_sites(1))?
            .add(output_origin_shape::<N::Env, V, N::Error>())
    }
    /// Count the finalizer entries needed from the enclosing scope.
    fn scope_finalizers() -> Result<usize, MemoryError> {
        Ok(0)
    }
    /// Admit the operation using the enclosing scope and its cleanup context.
    fn reserve_scoped<V: Send + 'static>(
        frames: &FramePool<'static>,
        storage: &Self::Storage,
        environment: &Environment<N::Env>,
        context: &PreparedRunContext<V, N::Error>,
        _scope: &PreparedScope<N::Error>,
        _cleanup: &PreparedRunContext<V, N::Error>,
    ) -> Result<Self::Admission<V>, MemoryError> {
        Self::reserve(frames, storage, environment, context)
    }
    /// Reserve the concrete backing needed to admit this operation.
    fn reserve<V: Send + 'static>(
        frames: &FramePool<'static>,
        storage: &Self::Storage,
        environment: &Environment<N::Env>,
        context: &PreparedRunContext<V, N::Error>,
    ) -> Result<Self::Admission<V>, MemoryError> {
        let origin = output_origin_reserve::<N::Env, V, N::Error>(frames, environment, context)?;
        let owner = storage.scopes.checkout()?;
        let owner = match &context.root.panic_pool {
            Some(pool) => owner.with_panic_diagnostics(pool.try_clone()?)?,
            None => owner,
        };
        let scope = owner.handle()?;
        let protected = context.protected()?;
        let permits = P::reserve(&scope)?;
        let admission = Admission {
            entry: frames.reserve()?,
            body: N::reserve_scoped(
                frames,
                &storage.body,
                environment,
                context,
                &scope,
                &protected,
            )?,
            scope,
            permits,
            closing: Closing::reserve(owner, frames, context, &protected)?,
            context: context.try_clone()?,
            panic: context.reserve_panic()?,
        };
        origin
            .attach(environment.try_clone()?)
            .map_err(|(error, _)| error)?;
        Ok(admission)
    }
    /// Start the description with its matching admission and result continuation.
    fn dispatch<V: Send + 'static>(
        self,
        admission: Self::Admission<V>,
        finish: Continuation<N::Value, N::Error>,
    ) -> Transition {
        Transition(Step::More(Once::prepared(
            admission.entry,
            Entry {
                body: self.body,
                admission: admission.body,
                scope: admission.scope,
                permits: admission.permits,
                closing: admission.closing,
                finish: finish.0,
                context: admission.context,
                panic: admission.panic,
            },
        )))
    }
}
