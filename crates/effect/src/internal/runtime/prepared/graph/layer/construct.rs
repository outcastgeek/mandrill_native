//! Additive finite construction contract. P is independent of executed D.
use super::{
    AssertUnwindSafe, Bytes, Consume, Continuation, Demand, Description, Environment, Exit, Finish,
    FramePool, FrameReservation, Guarded, LayerDescription, LayerSpec, Layout, MemoryError, Once,
    PhantomData, PreparedMemory, PreparedRunContext, PreparedScope, RegionId, Step, Transition,
    catch_unwind, output_origin_reserve, output_origin_shape,
};
use crate::internal::runtime::prepared::graph::scope_binding::Construction;
/// Sealing trait for the supported layer factory wrappers.
mod factory_sealed {
    /// Private implementation boundary preventing external implementations of this contract.
    pub trait Sealed {}
}
/// Contract invoking an explicitly selected layer-construction callback.
pub trait Factory<P: Construction, D: Description>:
    factory_sealed::Sealed + Send + 'static
{
    /// Invoke the selected constructor and normalize its native return into a typed result.
    fn invoke(
        self,
        scope: PreparedScope<D::Error>,
        permits: P::Permits<D::Error>,
    ) -> Result<D, D::Error>;
}
/// Layer-construction callback whose native return value cannot fail with a typed error.
pub struct Infallible<B>(#[doc = "Constructor that returns the bound layer directly."] B);
/// Layer-construction callback returning a typed `Result`.
pub struct Checked<B>(#[doc = "Constructor that may refuse to return a bound layer."] B);
impl<B> factory_sealed::Sealed for Infallible<B> {}
impl<B> factory_sealed::Sealed for Checked<B> {}
impl<B, P, D> Factory<P, D> for Infallible<B>
where
    P: Construction,
    D: Description,
    B: FnOnce(PreparedScope<D::Error>, P::Permits<D::Error>) -> D + Send + 'static,
{
    /// Invoke the selected callback with its retained state.
    fn invoke(
        self,
        scope: PreparedScope<D::Error>,
        permits: P::Permits<D::Error>,
    ) -> Result<D, D::Error> {
        Ok((self.0)(scope, permits))
    }
}
impl<B, P, D> Factory<P, D> for Checked<B>
where
    P: Construction,
    D: Description,
    B: FnOnce(PreparedScope<D::Error>, P::Permits<D::Error>) -> Result<D, D::Error>
        + Send
        + 'static,
{
    /// Invoke the selected callback with its retained state.
    fn invoke(
        self,
        scope: PreparedScope<D::Error>,
        permits: P::Permits<D::Error>,
    ) -> Result<D, D::Error> {
        (self.0)(scope, permits)
    }
}
/// Layer description invoking a native constructor with the selected failure convention.
pub struct Construct<B, D, P> {
    /// Callback used to construct admitted execution state.
    build: B,
    /// Construction authority retained for the lifetime of the operation.
    _construction: P,
    /// Tracks type relationships without storing an additional value.
    marker: PhantomData<fn() -> D>,
}
/// Construct a layer description using an infallible native callback.
pub fn construct<B, D, P>(build: B, construction: P) -> Construct<Infallible<B>, D, P>
where
    P: Construction,
    D: Description,
    B: FnOnce(PreparedScope<D::Error>, P::Permits<D::Error>) -> D + Send + 'static,
{
    Construct {
        build: Infallible(build),
        _construction: construction,
        marker: PhantomData,
    }
}
/// Construct a layer description using a native callback with typed expected failure.
pub fn try_construct<B, D, P>(build: B, construction: P) -> Construct<Checked<B>, D, P>
where
    P: Construction,
    D: Description,
    B: FnOnce(PreparedScope<D::Error>, P::Permits<D::Error>) -> Result<D, D::Error>
        + Send
        + 'static,
{
    Construct {
        build: Checked(build),
        _construction: construction,
        marker: PhantomData,
    }
}
/// Concrete per-invocation reservations for construct execution.
pub struct Admission<B: Factory<P, D>, D: Description, P: Construction, V: Send + 'static> {
    /// Entry backing used when dispatch starts the operation.
    entry: FrameReservation<'static, Entry<B, D, P, V>>,
    /// Permissions reserved for the protected work.
    permits: P::Permits<D::Error>,
    /// Retained state for the nested execution.
    nested: D::Admission<V>,
    /// Scope authority retained through this operation.
    scope: PreparedScope<D::Error>,
    /// Reserved publication backing used when this phase fails.
    failed: FrameReservation<'static, Guarded<D::Value, D::Error, V>>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, D::Error>,
    /// Optional reservation for a panic diagnostic from this operation.
    panic: Option<crate::PreparedPanicReservation>,
}
/// Owns the description or value retained at this entry point.
struct Entry<B, D: Description, P: Construction, V: Send + 'static> {
    /// Callback used to construct admitted execution state.
    build: B,
    /// Permissions reserved for the protected work.
    permits: P::Permits<D::Error>,
    /// Concrete reservations retained until execution or abandonment.
    admission: D::Admission<V>,
    /// Scope authority retained through this operation.
    scope: PreparedScope<D::Error>,
    /// Reserved publication backing used when this phase fails.
    failed: FrameReservation<'static, Guarded<D::Value, D::Error, V>>,
    /// Continuation that receives the completed operation outcome.
    finish: Finish<D::Value, D::Error>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, D::Error>,
    /// Optional reservation for a panic diagnostic from this operation.
    panic: Option<crate::PreparedPanicReservation>,
}
impl<B, D, P, V> Consume<(), Step> for Entry<B, D, P, V>
where
    P: Construction,
    D: Description,
    B: Factory<P, D>,
    V: Send + 'static,
{
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, (): ()) -> Step {
        let produced = if self.context.is_cancelled() {
            Err(Exit::Interrupted)
        } else {
            match catch_unwind(AssertUnwindSafe(|| {
                self.build.invoke(self.scope, self.permits)
            })) {
                Ok(Ok(description)) => Ok(description),
                Ok(Err(error)) => Err(Exit::Fail(error)),
                Err(panic) => Err(Exit::Die(super::super::super::panic_defect(
                    self.panic, panic,
                ))),
            }
        };
        match produced {
            Ok(description) => {
                description
                    .dispatch(self.admission, Continuation(self.finish))
                    .0
            }
            Err(outcome) => Step::More(Once::prepared(
                self.failed,
                Guarded {
                    outcome,
                    finish: self.finish,
                    _context: self.context,
                },
            )),
        }
    }
}
impl<B, D, P> LayerDescription for Construct<B, D, P>
where
    P: Construction,
    D: Description,
    B: Factory<P, D>,
{
}
impl<B, D, P> LayerSpec for Construct<B, D, P>
where
    P: Construction,
    D: Description,
    B: Factory<P, D>,
{
    /// Input accepted by this operation.
    type Input = D::Env;
    /// Expected failure type carried by this description.
    type Error = D::Error;
    /// Value returned when the operation completes.
    type Output = D::Value;
    /// Reusable provisioned backing required by this description.
    type Storage = D::Storage;
    /// Per-invocation ownership reserved before dispatch.
    type Admission<V: Send + 'static> = Admission<B, D, P, V>;
    /// Compute the number of finalizers needed by this execution.
    fn finalizers() -> Result<usize, MemoryError> {
        P::count()?
            .checked_add(D::scope_finalizers()?)
            .ok_or(MemoryError::ArithmeticOverflow)
    }
    /// Provision reusable backing for the selected invocation capacity.
    fn provision<V: Send + 'static>(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: usize,
        frames: &FramePool<'static>,
        cleanup: Option<&crate::PreparedCleanupConfig<Self::Error>>,
    ) -> Result<Self::Storage, MemoryError> {
        let _ = cleanup;
        D::provision::<V>(memory, region, capacity, frames, cleanup)
    }
    /// Compute the bytes needed for the selected backing capacity.
    fn storage_bytes<V: Send + 'static>(
        capacity: usize,
        layout: Layout,
    ) -> Result<Bytes, MemoryError> {
        D::storage_bytes::<V>(capacity, layout)
    }
    /// Compute the concrete per-invocation storage demand for this description.
    fn shape<V: Send + 'static>() -> Result<Demand, MemoryError> {
        let demand: Result<Demand, MemoryError> = (|| {
            D::shape::<V>()?
                .add(Demand::cell::<Entry<B, D, P, V>>(false))?
                .add(Demand::cell::<Guarded<D::Value, D::Error, V>>(true))?
                .add(Demand::panic_sites(1))
        })();
        demand?.add(output_origin_shape::<Self::Input, V, Self::Error>())
    }
    /// Reserve the concrete backing needed to admit this operation.
    fn reserve<V: Send + 'static>(
        frames: &FramePool<'static>,
        storage: &Self::Storage,
        environment: &Environment<Self::Input>,
        context: &PreparedRunContext<V, Self::Error>,
        scope: &PreparedScope<Self::Error>,
        protected: &PreparedRunContext<V, Self::Error>,
    ) -> Result<Self::Admission<V>, MemoryError> {
        let origin =
            output_origin_reserve::<Self::Input, V, Self::Error>(frames, environment, context)?;
        let admitted = (|| {
            let permits = P::reserve(scope)?;
            let admission =
                D::reserve_scoped(frames, storage, environment, context, scope, protected)?;
            Ok(Admission {
                entry: frames.reserve()?,
                permits,
                nested: admission,
                scope: scope.try_clone()?,
                failed: frames.reserve()?,
                context: context.try_clone()?,
                panic: context.reserve_panic()?,
            })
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
    /// Start the description with its matching admission and result continuation.
    fn dispatch<V: Send + 'static>(
        self,
        admission: Self::Admission<V>,
        finish: Continuation<Self::Output, Self::Error>,
    ) -> Transition {
        Transition(Step::More(Once::prepared(
            admission.entry,
            Entry {
                build: self.build,
                permits: admission.permits,
                admission: admission.nested,
                scope: admission.scope,
                failed: admission.failed,
                finish: finish.0,
                context: admission.context,
                panic: admission.panic,
            },
        )))
    }
}
