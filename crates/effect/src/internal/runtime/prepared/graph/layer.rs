//! Typed existing Layer grammar over one canonical resource Scope.
use super::environment::Publisher;
use super::resource::{Closing, ResourceValue};
use super::{
    AssertUnwindSafe, Bytes, Consume, Continuation, Defect, Demand, Description, Environment, Exit,
    Finish, FramePool, FrameReservation, Layout, MemoryError, Once, PhantomData, PreparedMemory,
    PreparedRunContext, RegionId, Spec, Step, Transition, catch_unwind, output_origin_reserve,
    output_origin_shape,
};
use crate::{PreparedScope, PreparedScopeLimits, PreparedScopePool};
/// Concrete layer composition and environment transfer.
///
mod composition;
/// Layer constructors retaining their checked callback backing.
///
mod construct;
pub use construct::{Checked, Construct, Infallible, construct, try_construct};
/// Prepared scopes whose ownership is retained by layer acquisition.
///
mod scoped;
pub use composition::{Merge, Provide, merge, provide};
pub(super) use scoped::Execution as ScopedExecution;
pub use scoped::{Scoped, scoped};
/// Sealing traits for the concrete descriptions accepted by this module.
mod sealed {
    use super::{
        Bytes, Continuation, Demand, Environment, FramePool, Layout, MemoryError, PreparedMemory,
        PreparedRunContext, PreparedScope, RegionId, Transition,
    };
    /// Sealed layer contract accounting for concrete storage and finalizers before reserving work in a canonical resource scope.
    pub trait LayerSpec: Send + Sized + 'static {
        /// Environment consumed by the layer during construction.
        type Input: Send + Sync + 'static;
        /// Typed expected failure carried by this computation.
        type Error: Send + 'static;
        /// Value produced by the layer or operation.
        type Output: Send + 'static;
        /// Reusable provisioned storage shared across admitted invocations.
        type Storage: Send + Sync + 'static;
        /// Concrete per-invocation reservations consumed when dispatch starts.
        type Admission<V: Send + 'static>: Send + 'static;
        /// Compute the number of finalizer entries required by this layer's construction tree.
        fn finalizers() -> Result<usize, MemoryError>;
        /// Provision this description's reusable storage for the requested run capacity in the selected memory region.
        fn provision<V: Send + 'static>(
            memory: &PreparedMemory<'static>,
            region: RegionId,
            capacity: usize,
            frames: &FramePool<'static>,
            cleanup: Option<&crate::PreparedCleanupConfig<Self::Error>>,
        ) -> Result<Self::Storage, MemoryError>;
        /// Compute additional reusable-storage bytes for the selected capacity and frame layout, reporting arithmetic overflow.
        fn storage_bytes<V: Send + 'static>(
            capacity: usize,
            layout: Layout,
        ) -> Result<Bytes, MemoryError>;
        /// Compute the concrete per-run frame and diagnostic demand for this description and root output type.
        fn shape<V: Send + 'static>() -> Result<Demand, MemoryError>;
        /// Reserve the concrete owners required by this operation, returning a memory error when the selected capacity is unavailable.
        fn reserve<V: Send + 'static>(
            frames: &FramePool<'static>,
            storage: &Self::Storage,
            environment: &Environment<Self::Input>,
            context: &PreparedRunContext<V, Self::Error>,
            scope: &PreparedScope<Self::Error>,
            protected: &PreparedRunContext<V, Self::Error>,
        ) -> Result<Self::Admission<V>, MemoryError>;
        /// Consume the description and its matching admission to produce the next common-runtime transition.
        fn dispatch<V: Send + 'static>(
            self,
            admission: Self::Admission<V>,
            finish: Continuation<Self::Output, Self::Error>,
        ) -> Transition;
    }
}
pub(super) use sealed::LayerSpec;
/// Concrete layer description whose storage, admission and dispatch follow the sealed layer contract.
pub trait LayerDescription: LayerSpec {}
/// Lower the layer-side state to the runtime relationship used for execution.
fn lower<L: LayerDescription, V: Send + 'static>(
    layer: L,
    admission: L::Admission<V>,
    finish: Finish<L::Output, L::Error>,
) -> Step {
    layer.dispatch(admission, Continuation(finish)).0
}
/// Continuation that retains its guard through result publication.
struct Guarded<A: Send + 'static, E: Send + 'static, V: Send + 'static> {
    /// Owned exit retained for transfer to the next consumer.
    outcome: Exit<A, E>,
    /// Continuation that receives the completed operation outcome.
    finish: Finish<A, E>,
    /// Execution context kept alive until this payload retires.
    _context: PreparedRunContext<V, E>,
}
impl<A: Send + 'static, E: Send + 'static, V: Send + 'static> Consume<(), Step>
    for Guarded<A, E, V>
{
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, (): ()) -> Step {
        self.finish.call(self.outcome).unwrap_or(Step::Done)
    }
}
/// Construct a layer recipe representing a failure before dispatch.
fn failure<A, B, E>(value: Exit<A, E>) -> Result<A, Exit<B, E>> {
    match value {
        Exit::Success(value) => Ok(value),
        Exit::Fail(error) => Err(Exit::Fail(error)),
        Exit::Die(defect) => Err(Exit::Die(defect)),
        Exit::Interrupted => Err(Exit::Interrupted),
        Exit::FinalizationFailed(details) => Err(Exit::FinalizationFailed(details)),
    }
}
/// Layer description constructing a program from the canonical prepared resource scope.
pub struct Build<B, D> {
    /// Callback used to construct admitted execution state.
    build: B,
    /// Tracks type relationships without storing an additional value.
    marker: PhantomData<fn() -> D>,
}
/// Construct a layer description whose factory receives the canonical prepared scope.
pub fn build<B, D>(build: B) -> Build<B, D>
where
    D: Description,
    B: FnOnce(PreparedScope<D::Error>) -> D + Send + 'static,
{
    Build {
        build,
        marker: PhantomData,
    }
}
/// Reserved builder entry, child admission and failure publication state for layer construction.
pub struct BuildAdmission<B: Send + 'static, D: Description, V: Send + 'static> {
    /// Entry backing used when dispatch starts the operation.
    entry: FrameReservation<'static, BuildEntry<B, D, V>>,
    /// Concrete reservations retained until execution or abandonment.
    admission: D::Admission<V>,
    /// Scope authority retained through this operation.
    scope: PreparedScope<D::Error>,
    /// Reserved publication backing used when this phase fails.
    failed: FrameReservation<'static, Guarded<D::Value, D::Error, V>>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, D::Error>,
    /// Optional reservation for a panic diagnostic from this operation.
    panic: Option<crate::PreparedPanicReservation>,
}
/// Entry control for invoking the selected factory with admitted backing.
struct BuildEntry<B, D: Description, V: Send + 'static> {
    /// Callback used to construct admitted execution state.
    build: B,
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
impl<B, D, V> Consume<(), Step> for BuildEntry<B, D, V>
where
    D: Description,
    B: FnOnce(PreparedScope<D::Error>) -> D + Send + 'static,
    V: Send + 'static,
{
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, (): ()) -> Step {
        let produced = if self.context.is_cancelled() {
            Err(Exit::Interrupted)
        } else {
            catch_unwind(AssertUnwindSafe(|| (self.build)(self.scope)))
                .map_err(|panic| Exit::Die(super::super::panic_defect(self.panic, panic)))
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
impl<B, D> LayerDescription for Build<B, D>
where
    D: Description,
    B: FnOnce(PreparedScope<D::Error>) -> D + Send + 'static,
{
}
impl<B, D> LayerSpec for Build<B, D>
where
    D: Description,
    B: FnOnce(PreparedScope<D::Error>) -> D + Send + 'static,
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
    type Admission<V: Send + 'static> = BuildAdmission<B, D, V>;
    /// Compute the number of finalizers needed by this execution.
    fn finalizers() -> Result<usize, MemoryError> {
        D::scope_finalizers()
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
                .add(Demand::cell::<BuildEntry<B, D, V>>(false))?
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
            Ok(BuildAdmission {
                entry: frames.reserve()?,
                admission: D::reserve_scoped(
                    frames,
                    storage,
                    environment,
                    context,
                    scope,
                    protected,
                )?,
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
            BuildEntry {
                build: self.build,
                admission: admission.admission,
                scope: admission.scope,
                failed: admission.failed,
                finish: finish.0,
                context: admission.context,
                panic: admission.panic,
            },
        )))
    }
}
/// Description building a layer and providing its output to a nested program.
pub struct WithLayer<L, D> {
    /// Selected layer description or its provisioned backing.
    layer: L,
    /// Concrete program to execute when this state is dispatched.
    program: D,
}
/// Construct a description that provides a built layer's output to the nested program.
pub const fn with_layer<L, D>(layer: L, program: D) -> WithLayer<L, D>
where
    L: LayerDescription,
    L::Output: Sync,
    D: Description<Env = L::Output, Error = L::Error>,
{
    WithLayer { layer, program }
}
/// Reusable provisioned backing for layer execution.
pub struct Storage<LS, DS, E: Send + 'static> {
    /// Selected layer description or its provisioned backing.
    layer: LS,
    /// Concrete program to execute when this state is dispatched.
    program: DS,
    /// Provisioned backing for scopes opened by this operation.
    scopes: PreparedScopePool<E>,
}
/// Concrete per-invocation reservations for layer execution.
pub struct Admission<
    L: LayerDescription,
    D: Description<Env = L::Output, Error = L::Error>,
    V: Send + 'static,
> where
    L::Output: Sync,
{
    /// Entry backing used when dispatch starts the operation.
    entry: FrameReservation<'static, Entry<L, D, V>>,
    /// Admitted state handed off when the operation becomes ready.
    ready: Ready<L, D, V>,
}
/// Admitted state ready to transfer into its execution phase.
struct Ready<
    L: LayerDescription,
    D: Description<Env = L::Output, Error = L::Error>,
    V: Send + 'static,
> where
    L::Output: Sync,
{
    /// Selected layer description or its provisioned backing.
    layer: L::Admission<V>,
    /// Concrete program to execute when this state is dispatched.
    program: D::Admission<V>,
    /// Exclusive publishing authority for an admitted value.
    publisher: Publisher<L::Output>,
    /// Reserved backing for publishing the constructed value.
    built: FrameReservation<'static, Built<L, D, V>>,
    /// Reserved publication backing used when this phase fails.
    failed: FrameReservation<'static, Guarded<D::Value, D::Error, V>>,
    /// State and controls for driving scope closure.
    closing: Closing<D, V>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, D::Error>,
}
/// Owns the description or value retained at this entry point.
struct Entry<
    L: LayerDescription,
    D: Description<Env = L::Output, Error = L::Error>,
    V: Send + 'static,
> where
    L::Output: Sync,
{
    /// Concrete executable description selected for this phase.
    description: WithLayer<L, D>,
    /// Continuation that receives the completed operation outcome.
    finish: Finish<D::Value, D::Error>,
    /// Concrete reservations retained until execution or abandonment.
    admission: Ready<L, D, V>,
}
/// Owns the constructed result and controls needed to publish it.
struct Built<
    L: LayerDescription,
    D: Description<Env = L::Output, Error = L::Error>,
    V: Send + 'static,
> where
    L::Output: Sync,
{
    /// Concrete program to execute when this state is dispatched.
    program: D,
    /// Concrete reservations retained until execution or abandonment.
    admission: D::Admission<V>,
    /// Exclusive publishing authority for an admitted value.
    publisher: Publisher<L::Output>,
    /// Reserved publication backing used when this phase fails.
    failed: FrameReservation<'static, Guarded<D::Value, D::Error, V>>,
    /// Continuation that receives the completed operation outcome.
    finish: Finish<D::Value, D::Error>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, D::Error>,
}
impl<L, D, V> Consume<(), Step> for Entry<L, D, V>
where
    L: LayerDescription,
    L::Output: Sync,
    D: Description<Env = L::Output, Error = L::Error>,
    V: Send + 'static,
{
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, (): ()) -> Step {
        let admission = self.admission;
        let finish = admission.closing.continuation(self.finish);
        let built = Once::prepared(
            admission.built,
            Built::<L, D, V> {
                program: self.description.program,
                admission: admission.program,
                publisher: admission.publisher,
                failed: admission.failed,
                finish,
                context: admission.context,
            },
        );
        lower(self.description.layer, admission.layer, built)
    }
}
impl<L, D, V> Consume<Exit<L::Output, L::Error>, Step> for Built<L, D, V>
where
    L: LayerDescription,
    L::Output: Sync,
    D: Description<Env = L::Output, Error = L::Error>,
    V: Send + 'static,
{
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, result: Exit<L::Output, L::Error>) -> Step {
        match failure(result) {
            Ok(output) => {
                if self.context.is_cancelled() {
                    return Step::More(Once::prepared(
                        self.failed,
                        Guarded {
                            outcome: Exit::Interrupted,
                            finish: self.finish,
                            _context: self.context,
                        },
                    ));
                }
                self.publisher.install(output);
                self.program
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
impl<L, D> Description for WithLayer<L, D>
where
    L: LayerDescription,
    L::Output: Sync,
    D: Description<Env = L::Output, Error = L::Error>,
{
}
impl<L, D> Spec for WithLayer<L, D>
where
    L: LayerDescription,
    L::Output: Sync,
    D: Description<Env = L::Output, Error = L::Error>,
{
    /// Success value produced by this description.
    type Value = D::Value;
    /// Expected failure type carried by this description.
    type Error = D::Error;
    /// Environment required by this description.
    type Env = L::Input;
    /// Reusable provisioned backing required by this description.
    type Storage = Storage<L::Storage, D::Storage, D::Error>;
    /// Per-invocation ownership reserved before dispatch.
    type Admission<V: Send + 'static> = Admission<L, D, V>;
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
            finalizers: L::finalizers()?,
            segments: 0,
        };
        let scopes = crate::effect_scope! { prepare_pool; memory: memory,metadata: region,scopes: capacity,limits: limits,callbacks: frames.try_clone()?, }?;
        let scopes = scopes.with_cleanup(
            cleanup
                .ok_or(MemoryError::UnsupportedRunContract)?
                .try_clone()?,
        );
        Ok(Storage {
            layer: L::provision::<V>(memory, region, capacity, frames, cleanup)?,
            program: D::provision::<V>(memory, region, capacity, frames, cleanup)?,
            scopes,
        })
    }
    /// Compute the bytes needed for the selected backing capacity.
    fn storage_bytes<V: Send + 'static>(
        capacity: usize,
        layout: Layout,
    ) -> Result<Bytes, MemoryError> {
        L::storage_bytes::<V>(capacity, layout)?
            .checked_add(D::storage_bytes::<V>(capacity, layout)?)?
            .checked_add(
                PreparedScopeLimits {
                    finalizers: L::finalizers()?,
                    segments: 0,
                }
                .pool_demand::<D::Error>(capacity)?
                .storage_payload,
            )
    }
    /// Compute the concrete per-invocation storage demand for this description.
    fn shape<V: Send + 'static>() -> Result<Demand, MemoryError> {
        let demand: Result<Demand, MemoryError> = (|| {
            L::shape::<V>()?
                .add(D::shape::<V>()?)?
                .add(Environment::<L::Output>::demand::<V, D::Error>())?
                .add(Closing::<D, V>::shape(L::finalizers()?)?)?
                .add(Demand::cell::<Entry<L, D, V>>(false))?
                .add(Demand::cell::<Built<L, D, V>>(true))?
                .add(Demand::cell::<Guarded<D::Value, D::Error, V>>(true))
        })();
        demand?.add(output_origin_shape::<Self::Env, V, Self::Error>())
    }
    /// Count the finalizer entries needed from the enclosing scope.
    fn scope_finalizers() -> Result<usize, MemoryError> {
        D::scope_finalizers()
    }
    /// Admit the operation using the enclosing scope and its cleanup context.
    fn reserve_scoped<V: Send + 'static>(
        frames: &FramePool<'static>,
        storage: &Self::Storage,
        environment: &Environment<Self::Env>,
        context: &PreparedRunContext<V, Self::Error>,
        enclosing: &crate::PreparedScope<Self::Error>,
        enclosing_cleanup: &PreparedRunContext<V, Self::Error>,
    ) -> Result<Self::Admission<V>, MemoryError> {
        let origin =
            output_origin_reserve::<Self::Env, V, Self::Error>(frames, environment, context)?;
        let admitted = (|| {
            let owner = storage.scopes.checkout()?;
            let owner = match &context.root.panic_pool {
                Some(pool) => owner.with_panic_diagnostics(pool.try_clone()?)?,
                None => owner,
            };
            let scope = owner.handle()?;
            let protected = context.protected()?;
            let (publisher, output_environment) =
                Environment::<L::Output>::reserve(frames, context)?;
            let layer = L::reserve(
                frames,
                &storage.layer,
                environment,
                context,
                &scope,
                &protected,
            )?;
            let program = D::reserve_scoped(
                frames,
                &storage.program,
                &output_environment,
                context,
                enclosing,
                enclosing_cleanup,
            )?;
            let closing = Closing::reserve(owner, frames, context, &protected)?;
            Ok(Admission {
                entry: frames.reserve()?,
                ready: Ready {
                    layer,
                    program,
                    publisher,
                    built: frames.reserve()?,
                    failed: frames.reserve()?,
                    closing,
                    context: context.try_clone()?,
                },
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
            let owner = storage.scopes.checkout()?;
            let owner = match &context.root.panic_pool {
                Some(pool) => owner.with_panic_diagnostics(pool.try_clone()?)?,
                None => owner,
            };
            let scope = owner.handle()?;
            let protected = context.protected()?;
            let (publisher, output_environment) =
                Environment::<L::Output>::reserve(frames, context)?;
            let layer = L::reserve(
                frames,
                &storage.layer,
                environment,
                context,
                &scope,
                &protected,
            )?;
            let program = D::reserve(frames, &storage.program, &output_environment, context)?;
            let closing = Closing::reserve(owner, frames, context, &protected)?;
            Ok(Admission {
                entry: frames.reserve()?,
                ready: Ready {
                    layer,
                    program,
                    publisher,
                    built: frames.reserve()?,
                    failed: frames.reserve()?,
                    closing,
                    context: context.try_clone()?,
                },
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
        finish: Continuation<Self::Value, Self::Error>,
    ) -> Transition {
        // Move the pre-held entry separately; no post-factory reservation.
        Transition(Step::More(Once::prepared(
            admission.entry,
            Entry {
                description: self,
                admission: admission.ready,
                finish: finish.0,
            },
        )))
    }
}
