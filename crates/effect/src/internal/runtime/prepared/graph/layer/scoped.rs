//! `Layer::scoped` retains acquisition in the enclosing Layer Scope, not an
//! already-closed lexical Using wrapper. Canonical entry promises precede the
//! body; raw success commits under the phase gate or awaits pre-held refusal cleanup.
use super::{
    AssertUnwindSafe, Bytes, Consume, Continuation, Defect, Demand, Description, Environment, Exit,
    Finish, FramePool, FrameReservation, Guarded, LayerDescription, LayerSpec, Layout, MemoryError,
    Once, PhantomData, PreparedMemory, PreparedRunContext, PreparedScope, Publisher, RegionId,
    ResourceValue, Step, Transition, catch_unwind, failure, output_origin_reserve,
    output_origin_shape,
};
use crate::PrimaryOutcomeRef;
use crate::internal::runtime::prepared::graph::resource::{Abandon, Slot, ValueOwner};
use crate::internal::runtime_storage::Settlement;
use crate::memory::RuntimeFrame;
use crate::scope::{PreparedScopeEntry, Registered};
/// Description whose execution owns a prepared scope and ordered finalization.
pub struct Scoped<A, F, C> {
    /// Acquisition description or backing used before publication.
    acquire: A,
    /// Release callback or reserved release state for the acquired value.
    release: F,
    /// Tracks type relationships without storing an additional value.
    marker: PhantomData<fn() -> C>,
}
/// Construct a scoped layer retaining acquisition and primary-aware release descriptions.
pub fn scoped<A, F, C>(acquire: A, release: F) -> Scoped<A, F, C>
where
    A: Description,
    A::Value: Sync,
    C: Description<Value = (), Error = A::Error, Env = A::Env>,
    F: for<'a> FnOnce(A::Value, PrimaryOutcomeRef<'a, A::Error>) -> C + Send + 'static,
{
    Scoped {
        acquire,
        release,
        marker: PhantomData,
    }
}
/// Reusable provisioned backing for scoped execution.
pub struct Storage<AS, CS, E: Send + 'static> {
    /// Acquisition description or backing used before publication.
    acquire: AS,
    /// Cleanup authority retained through completion or abandonment.
    cleanup: CS,
    /// Configuration used to admit cleanup and failure storage.
    cleanup_config: crate::PreparedCleanupConfig<E>,
}
/// Retains acquisition and cleanup controls while the scope entry is promised separately.
pub struct Execution<
    A: Description,
    F: Send + 'static,
    C: Description<Value = (), Error = A::Error, Env = A::Env>,
    V: Send + 'static,
> where
    A::Value: Sync,
{
    /// Entry backing used when dispatch starts the operation.
    entry: FrameReservation<'static, Entry<A, F, C, V>>,
    /// Admitted state handed off when the operation becomes ready.
    ready: Ready<A, F, V>,
    /// Tracks type relationships without storing an additional value.
    marker: PhantomData<fn() -> C>,
}
/// Concrete per-invocation reservations for scoped execution.
pub struct Admission<
    A: Description,
    F: Send + 'static,
    C: Description<Value = (), Error = A::Error, Env = A::Env>,
    V: Send + 'static,
> where
    A::Value: Sync,
{
    /// Promised scope entry consumed when ownership is published.
    promise: PreparedScopeEntry<A::Error>,
    /// Admitted state used to execute this description.
    execution: Execution<A, F, C, V>,
}
/// Admitted state ready to transfer into its execution phase.
struct Ready<A: Description, F: Send + 'static, V: Send + 'static>
where
    A::Value: Sync,
{
    /// Acquisition description or backing used before publication.
    acquire: A::Admission<V>,
    /// Callback that constructs the next concrete operation.
    factory: Slot<F>,
    /// Owned value or retained view used by this state.
    value: Publisher<A::Value>,
    /// Retained handle used to access the owned operation or value.
    handle: ResourceValue<A::Value>,
    /// Resource value or retained state after acquisition succeeds.
    acquired: FrameReservation<'static, Acquired<A, V>>,
    /// Backing for terminal publication after the operation finishes.
    terminal: FrameReservation<'static, Guarded<ResourceValue<A::Value>, A::Error, V>>,
    /// Retained controls used when admission or publication is refused.
    refused: FrameReservation<'static, Refused<A, V>>,
    /// Registered finalizer retained for scope cleanup.
    finalizer: Registered<A::Error>,
    /// Admitted buffer for retaining cleanup failures.
    cleanup_buffer: crate::CleanupFailures<A::Error>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, A::Error>,
}
/// Owns the description or value retained at this entry point.
struct Entry<
    A: Description,
    F: Send + 'static,
    C: Description<Value = (), Error = A::Error, Env = A::Env>,
    V: Send + 'static,
> where
    A::Value: Sync,
{
    /// Concrete executable description selected for this phase.
    description: Scoped<A, F, C>,
    /// Continuation that receives the completed operation outcome.
    finish: Finish<ResourceValue<A::Value>, A::Error>,
    /// Promised scope entry consumed when ownership is published.
    promise: PreparedScopeEntry<A::Error>,
    /// Admitted state handed off when the operation becomes ready.
    ready: Ready<A, F, V>,
}
/// Carries ownership produced by a successful acquisition into publication.
struct Acquired<A: Description, V: Send + 'static>
where
    A::Value: Sync,
{
    /// Owned value or retained view used by this state.
    value: Publisher<A::Value>,
    /// Retained handle used to access the owned operation or value.
    handle: ResourceValue<A::Value>,
    /// Backing for terminal publication after the operation finishes.
    terminal: FrameReservation<'static, Guarded<ResourceValue<A::Value>, A::Error, V>>,
    /// Retained controls used when admission or publication is refused.
    refused: FrameReservation<'static, Refused<A, V>>,
    /// Promised scope entry consumed when ownership is published.
    promise: PreparedScopeEntry<A::Error>,
    /// Registered finalizer retained for scope cleanup.
    finalizer: Registered<A::Error>,
    /// Continuation that receives the completed operation outcome.
    finish: Finish<ResourceValue<A::Value>, A::Error>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, A::Error>,
    /// Admitted buffer for retaining cleanup failures.
    cleanup_buffer: crate::CleanupFailures<A::Error>,
}
impl<A: Description, V: Send + 'static> Consume<Exit<A::Value, A::Error>, Step> for Acquired<A, V>
where
    A::Value: Sync,
{
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, result: Exit<A::Value, A::Error>) -> Step {
        let outcome = match failure(result) {
            Ok(value) => {
                self.value.install(value);
                match self.promise.commit_prepared(self.finalizer) {
                    Ok(()) => self.context.publish(Exit::Success(self.handle)),
                    Err(finalizer) => {
                        return finalizer.execute_prepared_with(move |retained| {
                            Once::prepared(
                                self.refused,
                                Refused::<A, V> {
                                    handle: self.handle,
                                    terminal: self.terminal,
                                    finish: self.finish,
                                    context: self.context,
                                    cleanup_buffer: self.cleanup_buffer,
                                    _retained: retained,
                                },
                            )
                        });
                    }
                }
            }
            Err(outcome) => outcome,
        };
        Step::More(Once::prepared(
            self.terminal,
            Guarded {
                outcome,
                finish: self.finish,
                _context: self.context,
            },
        ))
    }
}
/// Retains the refusal outcome and controls needed to settle it.
struct Refused<A: Description, V: Send + 'static>
where
    A::Value: Sync,
{
    /// Retained handle used to access the owned operation or value.
    handle: ResourceValue<A::Value>,
    /// Backing for terminal publication after the operation finishes.
    terminal: FrameReservation<'static, Guarded<ResourceValue<A::Value>, A::Error, V>>,
    /// Continuation that receives the completed operation outcome.
    finish: Finish<ResourceValue<A::Value>, A::Error>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, A::Error>,
    /// Admitted buffer for retaining cleanup failures.
    cleanup_buffer: crate::CleanupFailures<A::Error>,
    /// Backing retained for the lifetime of this operation.
    _retained: Option<RuntimeFrame>,
}
impl<A: Description, V: Send + 'static> Consume<Exit<(), A::Error>, Step> for Refused<A, V>
where
    A::Value: Sync,
{
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, cleanup: Exit<(), A::Error>) -> Step {
        drop(self.handle);
        let mut accumulator = crate::PreparedCleanupAccumulator::from_reserved(
            Exit::Die(Defect::from(crate::LibraryDefect::ScopeRegistrationClosed)),
            self.cleanup_buffer,
        );
        accumulator.append_cleanup(cleanup);
        let outcome = accumulator.finish();
        Step::More(Once::prepared(
            self.terminal,
            Guarded {
                outcome,
                finish: self.finish,
                _context: self.context,
            },
        ))
    }
}
/// Owns the release operation and any finalizer backing it still needs.
struct Release<
    A: Description,
    F: Send + 'static,
    C: Description<Value = (), Error = A::Error, Env = A::Env>,
    V: Send + 'static,
> where
    A::Value: Sync,
{
    /// Owned value or retained view used by this state.
    value: Publisher<A::Value>,
    /// Callback that constructs the next concrete operation.
    factory: Slot<F>,
    /// Cleanup authority retained through completion or abandonment.
    cleanup: C::Admission<V>,
    /// Reserved publication backing used when this phase fails.
    failed: FrameReservation<'static, Guarded<(), A::Error, V>>,
    /// Execution context retained across this operation.
    context: PreparedRunContext<V, A::Error>,
    /// Optional reservation for a panic diagnostic from this operation.
    panic: Option<crate::PreparedPanicReservation>,
}
impl<A, F, C, V> Consume<Finish<(), A::Error>, Step> for Release<A, F, C, V>
where
    A: Description,
    A::Value: Sync,
    C: Description<Value = (), Error = A::Error, Env = A::Env>,
    F: for<'a> FnOnce(A::Value, PrimaryOutcomeRef<'a, A::Error>) -> C + Send + 'static,
    V: Send + 'static,
{
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, finish: Finish<(), A::Error>) -> Step {
        let Some(value) = self.value.take() else {
            return Step::More(Once::prepared(
                self.failed,
                Guarded {
                    outcome: Exit::Success(()),
                    finish,
                    _context: self.context,
                },
            ));
        };
        let produced = match self.factory.take() {
            Ok(Some(factory)) => catch_unwind(AssertUnwindSafe(|| {
                factory(value, PrimaryOutcomeRef::Succeeded)
            }))
            .map_err(|panic| super::super::super::panic_defect(self.panic, panic)),
            Ok(None) => Err(Defect::from(crate::LibraryDefect::FutureFactoryConsumed)),
            Err(defect) => Err(defect),
        };
        match produced {
            Ok(cleanup) => cleanup.dispatch(self.cleanup, Continuation(finish)).0,
            Err(defect) => Step::More(Once::prepared(
                self.failed,
                Guarded {
                    outcome: Exit::Die(defect),
                    finish,
                    _context: self.context,
                },
            )),
        }
    }
}
impl<A, F, C, V> Consume<(), Step> for Entry<A, F, C, V>
where
    A: Description,
    A::Value: Sync,
    C: Description<Value = (), Error = A::Error, Env = A::Env>,
    F: for<'a> FnOnce(A::Value, PrimaryOutcomeRef<'a, A::Error>) -> C + Send + 'static,
    V: Send + 'static,
{
    /// Consume this retained state and perform its typed handoff.
    fn consume(self, (): ()) -> Step {
        let ready = self.ready;
        if ready.context.is_cancelled() {
            return Step::More(Once::prepared(
                ready.terminal,
                Guarded {
                    outcome: Exit::Interrupted,
                    finish: self.finish,
                    _context: ready.context,
                },
            ));
        }
        if let Err(defect) = ready.factory.put(self.description.release) {
            return Step::More(Once::prepared(
                ready.terminal,
                Guarded {
                    outcome: Exit::Die(defect),
                    finish: self.finish,
                    _context: ready.context,
                },
            ));
        }
        let acquired = Once::prepared(
            ready.acquired,
            Acquired::<A, V> {
                value: ready.value,
                handle: ready.handle,
                terminal: ready.terminal,
                refused: ready.refused,
                promise: self.promise,
                finalizer: ready.finalizer,
                finish: self.finish,
                context: ready.context,
                cleanup_buffer: ready.cleanup_buffer,
            },
        );
        self.description
            .acquire
            .dispatch(ready.acquire, Continuation(acquired))
            .0
    }
}
impl<A, F, C> LayerDescription for Scoped<A, F, C>
where
    A: Description,
    A::Value: Sync,
    C: Description<Value = (), Error = A::Error, Env = A::Env>,
    F: for<'a> FnOnce(A::Value, PrimaryOutcomeRef<'a, A::Error>) -> C + Send + 'static,
{
}
impl<A, F, C> LayerSpec for Scoped<A, F, C>
where
    A: Description,
    A::Value: Sync,
    C: Description<Value = (), Error = A::Error, Env = A::Env>,
    F: for<'a> FnOnce(A::Value, PrimaryOutcomeRef<'a, A::Error>) -> C + Send + 'static,
{
    /// Input accepted by this operation.
    type Input = A::Env;
    /// Expected failure type carried by this description.
    type Error = A::Error;
    /// Value returned when the operation completes.
    type Output = ResourceValue<A::Value>;
    /// Reusable provisioned backing required by this description.
    type Storage = Storage<A::Storage, C::Storage, A::Error>;
    /// Per-invocation ownership reserved before dispatch.
    type Admission<V: Send + 'static> = Admission<A, F, C, V>;
    /// Compute the number of finalizers needed by this execution.
    fn finalizers() -> Result<usize, MemoryError> {
        Ok(1)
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
        Ok(Storage {
            acquire: A::provision::<V>(memory, region, capacity, frames, cleanup)?,
            cleanup: C::provision::<V>(memory, region, capacity, frames, cleanup)?,
            cleanup_config: cleanup
                .ok_or(MemoryError::UnsupportedRunContract)?
                .try_clone()?,
        })
    }
    /// Compute the bytes needed for the selected backing capacity.
    fn storage_bytes<V: Send + 'static>(
        capacity: usize,
        layout: Layout,
    ) -> Result<Bytes, MemoryError> {
        A::storage_bytes::<V>(capacity, layout)?
            .checked_add(C::storage_bytes::<V>(capacity, layout)?)
    }
    /// Compute the concrete per-invocation storage demand for this description.
    fn shape<V: Send + 'static>() -> Result<Demand, MemoryError> {
        let demand: Result<Demand, MemoryError> = (|| {
            A::shape::<V>()?
                .add(C::shape::<V>()?)?
                .add(Environment::<A::Value>::demand::<V, A::Error>())?
                .add(Environment::<std::sync::Mutex<Option<F>>>::demand::<
                    V,
                    A::Error,
                >())?
                .add(Demand::cell::<Entry<A, F, C, V>>(false))?
                .add(Demand::cell::<Acquired<A, V>>(true))?
                .add(Demand::cell::<Refused<A, V>>(true))?
                .add(Demand::cell::<Guarded<ResourceValue<A::Value>, A::Error, V>>(true))?
                .add(Demand::cell::<
                    Settlement<Release<A, F, C, V>, ValueOwner<A::Value>>,
                >(true))?
                .add(Demand::cell::<Abandon<A::Value>>(true))?
                .add(Demand::cell::<Guarded<(), A::Error, V>>(true))
        })();
        demand?
            .add(Demand::cleanup(1))?
            .add(Demand::panic_sites(1))?
            .add(output_origin_shape::<Self::Input, V, Self::Error>())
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
            let promise = scope.reserve_entry_preflight()?;
            Ok(Admission {
                promise,
                execution: Self::reserve_execution(
                    frames,
                    storage,
                    environment,
                    context,
                    protected,
                )?,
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
        Transition(self.execute_bound(admission.execution, admission.promise, finish.0))
    }
}

impl<A, F, C> Scoped<A, F, C>
where
    A: Description,
    A::Value: Sync,
    C: Description<Value = (), Error = A::Error, Env = A::Env>,
    F: for<'a> FnOnce(A::Value, PrimaryOutcomeRef<'a, A::Error>) -> C + Send + 'static,
{
    /// Admit the entry, acquisition, and release controls for scoped layer execution.
    pub(in crate::internal::runtime::prepared::graph) fn reserve_execution<V: Send + 'static>(
        frames: &FramePool<'static>,
        storage: &Storage<A::Storage, C::Storage, A::Error>,
        environment: &Environment<A::Env>,
        context: &PreparedRunContext<V, A::Error>,
        protected: &PreparedRunContext<V, A::Error>,
    ) -> Result<Execution<A, F, C, V>, MemoryError> {
        let (value, view) = Environment::<A::Value>::reserve(frames, context)?;
        let factory = Slot::<F>::prepare(frames, context)?;
        let operation =
            frames.reserve::<Settlement<Release<A, F, C, V>, ValueOwner<A::Value>>>()?;
        let abandon = frames.reserve::<Abandon<A::Value>>()?;
        let release = Release::<A, F, C, V> {
            value: value.try_clone()?,
            factory: factory.try_clone()?,
            cleanup: C::reserve(frames, &storage.cleanup, environment, protected)?,
            failed: frames.reserve()?,
            context: protected.try_clone()?,
            panic: protected.reserve_panic()?,
        };
        let finalizer = Registered::from_prepared_settlement(
            operation,
            Settlement {
                operation: release,
                guard: ValueOwner {
                    value: value.try_clone()?,
                },
            },
            abandon,
            Abandon {
                value: value.try_clone()?,
            },
        );
        Ok(Execution {
            entry: frames.reserve()?,
            ready: Ready {
                acquire: A::reserve(frames, &storage.acquire, environment, context)?,
                factory,
                value,
                handle: ResourceValue { view },
                acquired: frames.reserve()?,
                terminal: frames.reserve()?,
                refused: frames.reserve()?,
                cleanup_buffer: storage
                    .cleanup_config
                    .pool
                    .reserve(&storage.cleanup_config.frames)?,
                finalizer,
                context: context.try_clone()?,
            },
            marker: PhantomData,
        })
    }
    /// Admit and dispatch a scoped recipe using its retained target and backing.
    pub(in crate::internal::runtime::prepared::graph) fn execute_recipe<V: Send + 'static>(
        acquire: A,
        release: F,
        execution: Execution<A, F, C, V>,
        promise: PreparedScopeEntry<A::Error>,
        finish: Finish<ResourceValue<A::Value>, A::Error>,
    ) -> Step {
        Self {
            acquire,
            release,
            marker: PhantomData,
        }
        .execute_bound(execution, promise, finish)
    }
    /// Dispatch a scope-bound recipe with ownership of the actual target entry.
    pub(in crate::internal::runtime::prepared::graph) fn execute_bound<V: Send + 'static>(
        self,
        execution: Execution<A, F, C, V>,
        promise: PreparedScopeEntry<A::Error>,
        finish: Finish<ResourceValue<A::Value>, A::Error>,
    ) -> Step {
        Step::More(Once::prepared(
            execution.entry,
            Entry {
                description: self,
                finish,
                promise,
                ready: execution.ready,
            },
        ))
    }
}
