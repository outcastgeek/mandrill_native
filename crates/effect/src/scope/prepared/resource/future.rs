//! Concrete cleanup futures: reserve BOTH pending and completion payloads during
//! acquisition preflight, never by attempting another capacity claim at release.
use super::super::{PreparedScope, capacity_outcome};
use super::{
    Abandon, Bundle, Capacity, Cell, Entry, Owner, PreflightError, PreparedCleanupDemand,
    PreparedResourceDemand, PreparedResourceValue, RefusalCompletion, complete, complete_with,
};
use crate::internal::runtime::{self, Context, Finish, Step};
use crate::internal::runtime_storage::{
    Consume, FutureReservation, InstrumentationReservation, Once, Settlement,
};
use crate::memory::{
    FrameReservation, MemoryError, PreparedMemory, RegionId, SharedSlot, SlotPool,
};
use crate::scope::Registered;
use crate::{Defect, Effect, Exit, LibraryDefect, NativeContext, PrimaryOutcomeRef};
use std::alloc::Layout;
use std::future::Future;
use std::marker::PhantomData;
use std::sync::{Arc, RwLock};

/// Resource admission result separating storage refusal from closed-scope rejection.
type Admission<T, E, R, F, P, M> = Result<Bundle<T, E, Recipe<T, E, R, F, P, M>>, PreflightError>;
/// Typed acquisition, release, and capacity callbacks retained in prepared recipe storage.
struct Recipe<T: Send + Sync + 'static, E: Send + 'static, R: Send + Sync + 'static, F, P, M> {
    /// Reusable acquisition description retained without invoking business work during preparation.
    acquire: Effect<T, E, R>,
    /// Typed release recipe invoked only after acquiring and invalidating the resource value.
    release: F,
    /// Explicit capacity mapper or configured physical allowance for this operation.
    capacity: M,
    /// Compile-time future-type witness used to compute layouts without constructing cleanup.
    pending: PhantomData<fn() -> P>,
}
/// Concrete-future resource recipe.
///
/// The future type's actual compiler layout and completion payload are known without invoking
/// release or acquiring T. The primary argument follows the existing scoped Succeeded-marker
/// contract.
pub struct PreparedFutureResourcePlan<
    T: Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F,
    P,
    M,
> {
    /// Reusable acquisition description retained without invoking business work during preparation.
    acquire: Effect<T, E, R>,
    /// Typed release recipe invoked only after acquiring and invalidating the resource value.
    release: F,
    /// Explicit capacity mapper or configured physical allowance for this operation.
    capacity: M,
    /// Compile-time future-type witness used to compute layouts without constructing cleanup.
    pending: PhantomData<fn() -> P>,
}
/// Early working-set admission for one concrete cleanup future.
///
/// Callback, abandonment and seven cleanup cells plus resource/entry/shared owners precede
/// native acquisition; native-context entry/restore boundaries remain unchanged while their
/// tag/restore/invoke payloads use physical reserved storage. This is not an automatic
/// transitive demand proof for arbitrary nested native callbacks; complete generated
/// run/context/provider contracts remain separate.
pub struct PreparedFutureResourceBinding<
    T: Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: Send + Sync + 'static,
    P: 'static,
    M: Send + Sync + 'static,
> {
    /// Counted typed acquisition/release/capacity recipe retained throughout the operation.
    recipe: SharedSlot<'static, Recipe<T, E, R, F, P, M>>,
    /// Provisioned resource cells; retained closed observers prevent reuse of their generation.
    values: SlotPool<'static, Cell<T>>,
}
impl<T, E, R, F, P, M> Capacity<E> for Recipe<T, E, R, F, P, M>
where
    T: Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    M: Fn(MemoryError) -> E,
{
    /// Invokes this recipe's explicit mapper from storage refusal to the application error type.
    fn map_capacity(&self, error: MemoryError) -> E {
        (self.capacity)(error)
    }
}
impl<T, E, R, F, P, M> PreparedFutureResourcePlan<T, E, R, F, P, M>
where
    T: Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: for<'a> Fn(T, PrimaryOutcomeRef<'a, E>, Arc<R>, NativeContext) -> P + Send + Sync + 'static,
    P: Future<Output = Exit<(), E>> + Send + 'static,
    M: Fn(MemoryError) -> E + Send + Sync + 'static,
{
    /// Creates the value from the supplied owners without starting its deferred business callback.
    pub fn new(acquire: Effect<T, E, R>, release: F, capacity: M) -> Self {
        Self {
            acquire,
            release,
            capacity,
            pending: PhantomData,
        }
    }
    ///
    /// # Errors
    ///
    /// Returns layout or arithmetic errors for unrepresentable selected
    /// resource, callback and native cleanup demand.
    pub fn demand(&self, resources: usize) -> Result<PreparedResourceDemand, MemoryError> {
        let operation = Layout::new::<Settlement<Operation<T, E, R, F, P, M>, Owner<T>>>();
        let abandon = Layout::new::<Abandon<T>>();
        let callback_layout = Layout::from_size_align(
            operation.size().max(abandon.size()),
            operation.align().max(abandon.align()),
        )
        .map_err(|_| MemoryError::InvalidLayout)?
        .pad_to_align();
        let (pending_layout, completion_layout) = FutureReservation::<P, (), E>::layouts();
        let frames = resources
            .checked_mul(2)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let cleanup_frames = resources
            .checked_mul(7)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let start_layout = Layout::new::<Start<T, E, R, F, P, M>>();
        Ok(PreparedResourceDemand {
            storage_payload: SlotPool::<Cell<T>>::storage_bytes(resources)?
                .checked_add(SlotPool::<Recipe<T, E, R, F, P, M>>::storage_bytes(1)?)?,
            allocation_requests: 2,
            maximum_live_resources: resources,
            cleanup_accumulators: resources,
            panic_sites: resources
                .checked_mul(2)
                .ok_or(MemoryError::ArithmeticOverflow)?,
            callback_layout,
            callback_frames: frames,
            cleanup: Some(PreparedCleanupDemand {
                pending_layout,
                completion_layout,
                start_layout,
                native_context: InstrumentationReservation::<(), E>::layouts(),
                frames: cleanup_frames,
            }),
        })
    }
    ///
    /// # Errors
    ///
    /// Propagates selected-region layout, allocation, resource-cell and factory
    /// pool preparation failures before any resource acquisition.
    pub fn prepare(
        self,
        memory: &PreparedMemory<'static>,
        metadata: RegionId,
        resources: usize,
    ) -> Result<PreparedFutureResourceBinding<T, E, R, F, P, M>, MemoryError> {
        let _demand = self.demand(resources)?;
        let values = memory.slots(metadata, resources, |_| {
            Ok(Cell {
                value: RwLock::new(None),
            })
        })?;
        let mut recipe = Some(Recipe {
            acquire: self.acquire,
            release: self.release,
            capacity: self.capacity,
            pending: PhantomData,
        });
        let recipes = memory.slots(metadata, 1, |_| recipe.take().ok_or(MemoryError::NoSlot))?;
        Ok(PreparedFutureResourceBinding {
            recipe: recipes.try_checkout()?.share(),
            values,
        })
    }
}
/// Admitted release operation retaining resource ownership and its execution captures.
struct Operation<T, E, R, F, P, M>
where
    T: Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: Send + Sync + 'static,
    P: Future<Output = Exit<(), E>> + Send + 'static,
    M: Send + Sync + 'static,
{
    /// Checked resource ownership invalidated before release or synchronous abandonment.
    value: PreparedResourceValue<T>,
    /// Counted typed acquisition/release/capacity recipe retained throughout the operation.
    recipe: SharedSlot<'static, Recipe<T, E, R, F, P, M>>,
    /// Retained application environment passed into acquisition or cleanup.
    environment: Arc<R>,
    /// Execution context retained for cleanup dispatch and outcome publication.
    context: NativeContext,
    /// Pre-admitted pending/completion ownership used to start cleanup without a late claim.
    reservation: FutureReservation<P, (), E>,
    /// Pre-reserved resource-bearing transition that invokes the cleanup future factory.
    start: FrameReservation<'static, Start<T, E, R, F, P, M>>,
    /// Pre-held native-context entry and restore ownership for cleanup execution.
    instrumentation: InstrumentationReservation<(), E>,
    /// Pre-held context for cleanup completion and native-context restoration.
    finish_context: Context,
    /// Pre-held context for the cleanup invocation transition.
    step_context: Context,
}
impl<T, E, R, F, P, M> Consume<Finish<(), E>, Step> for Operation<T, E, R, F, P, M>
where
    T: Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: for<'a> Fn(T, PrimaryOutcomeRef<'a, E>, Arc<R>, NativeContext) -> P + Send + Sync + 'static,
    P: Future<Output = Exit<(), E>> + Send + 'static,
    M: Send + Sync + 'static,
{
    /// Takes and invalidates the owned resource before release dispatch or synchronous abandonment; repeated release cannot recover a second value.
    fn consume(self, finish: Finish<(), E>) -> Step {
        let context = self.step_context;
        let (finish, tag) = self.instrumentation.finish(finish, self.finish_context);
        let step = match self.value.invalidate() {
            Some(resource) => Step::More(Once::prepared(
                self.start,
                Start {
                    resource,
                    recipe: self.recipe,
                    environment: self.environment,
                    context: self.context,
                    reservation: self.reservation,
                    finish,
                },
            )),
            None => self.reservation.complete(
                Exit::Die(Defect::from(LibraryDefect::ResourceReleasedTwice)),
                finish,
            ),
        };
        runtime::instrument_step_reserved(step, context, tag)
    }
}
/// Resource-bearing transition invoking cleanup only from already-owned reservations.
struct Start<T, E, R, F, P, M>
where
    T: Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: Send + Sync + 'static,
    P: Future<Output = Exit<(), E>> + Send + 'static,
    M: Send + Sync + 'static,
{
    /// Acquired value moved into the concrete cleanup factory exactly once.
    resource: T,
    /// Counted typed acquisition/release/capacity recipe retained throughout the operation.
    recipe: SharedSlot<'static, Recipe<T, E, R, F, P, M>>,
    /// Retained application environment passed into acquisition or cleanup.
    environment: Arc<R>,
    /// Execution context retained for cleanup dispatch and outcome publication.
    context: NativeContext,
    /// Pre-admitted pending/completion ownership used to start cleanup without a late claim.
    reservation: FutureReservation<P, (), E>,
    /// One-shot continuation invoked after this operation's settlement work completes.
    finish: Finish<(), E>,
}
impl<T, E, R, F, P, M> Consume<(), Step> for Start<T, E, R, F, P, M>
where
    T: Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: for<'a> Fn(T, PrimaryOutcomeRef<'a, E>, Arc<R>, NativeContext) -> P + Send + Sync + 'static,
    P: Future<Output = Exit<(), E>> + Send + 'static,
    M: Send + Sync + 'static,
{
    /// Consumes this one-shot transition and transfers its admitted captures into the next cleanup or terminal step.
    fn consume(self, (): ()) -> Step {
        let context = match self.context.admitted() {
            Ok(context) => context,
            Err(error) => {
                return self
                    .reservation
                    .complete(Exit::Die(error.into()), self.finish);
            }
        };
        if context.cancelled() {
            return self.reservation.complete(Exit::Interrupted, self.finish);
        }
        self.reservation.start(
            move || {
                (self.recipe.release)(
                    self.resource,
                    PrimaryOutcomeRef::Succeeded,
                    self.environment,
                    self.context,
                )
            },
            self.finish,
        )
    }
}
impl<T, E, R, F, P, M> PreparedFutureResourceBinding<T, E, R, F, P, M>
where
    T: Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: for<'a> Fn(T, PrimaryOutcomeRef<'a, E>, Arc<R>, NativeContext) -> P + Send + Sync + 'static,
    P: Future<Output = Exit<(), E>> + Send + 'static,
    M: Fn(MemoryError) -> E + Send + Sync + 'static,
{
    ///
    /// # Errors
    ///
    /// Returns a memory refusal if any retained ownership handle cannot be copied.
    /// The original owner and its stored state remain unchanged.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            recipe: self.recipe.try_clone()?,
            values: self.values.try_clone()?,
        })
    }
    /// Acquires the operation's physical entry, frame, and owner promises before invoking its business callback.
    fn reserve(
        &self,
        scope: &PreparedScope<E>,
        environment: Arc<R>,
        context: &Context,
        release_panic: Option<crate::PreparedPanicReservation>,
        regional: bool,
    ) -> Admission<T, E, R, F, P, M> {
        let cleanup_buffer = scope.reserve_cleanup_buffer()?;
        let entry = Entry::reserve(scope)?;
        let closing = scope.inner.try_clone()?;
        let recipe = self.recipe.try_clone()?;
        let acquisition = self.recipe.try_clone()?;
        let output = PreparedResourceValue {
            cell: self.values.try_checkout()?.share(),
        };
        let operation_value = output.try_clone()?;
        let guard_value = output.try_clone()?;
        let abandoned = output.try_clone()?;
        let operation = scope
            .callbacks
            .reserve::<Settlement<Operation<T, E, R, F, P, M>, Owner<T>>>()?;
        let abandon = scope.callbacks.reserve::<Abandon<T>>()?;
        let protected = if regional {
            context.try_protected()?
        } else {
            context.try_protected_context()?
        };
        let finish_context = protected.try_capture()?;
        let step_context = protected.try_capture()?;
        let pool = protected
            .frames()
            .ok_or(MemoryError::MissingRuntimeStorage)?;
        let reservation = FutureReservation::<P, (), E>::reserve(pool)?.with_panic(release_panic);
        let start = pool.reserve::<Start<T, E, R, F, P, M>>()?;
        let instrumentation = InstrumentationReservation::<(), E>::reserve(pool)?;
        let finalizer = Registered::from_prepared_settlement(
            operation,
            Settlement {
                operation: Operation {
                    value: operation_value,
                    recipe,
                    environment,
                    context: NativeContext::from_context(protected),
                    reservation,
                    start,
                    instrumentation,
                    finish_context,
                    step_context,
                },
                guard: Owner { value: guard_value },
            },
            abandon,
            Abandon { value: abandoned },
        );
        Ok(Bundle {
            recipe: acquisition,
            entry,
            finalizer,
            output,
            closing,
            cleanup_buffer,
            mapper_panic: None,
        })
    }
    /// Consume the binding using caller-selected context storage. Acquisition
    /// begins only after the original resource bundle and terminal controls exist.
    pub async fn run_in_context(
        self,
        scope: PreparedScope<E>,
        native: NativeContext,
        environment: Arc<R>,
    ) -> Exit<PreparedResourceValue<T>, E> {
        let context = match native.into_admitted() {
            Ok(context) => context,
            Err(error) => return capacity_outcome(error, &self.recipe.capacity),
        };
        let prepare = || {
            let pool = context.frames().ok_or(MemoryError::MissingRuntimeStorage)?;
            let terminal =
                runtime::PreparedNestedReservation::<PreparedResourceValue<T>, E>::reserve(pool)?;
            let refusal = pool.reserve::<RefusalCompletion<T, E>>()?;
            let panic = scope.reserve_panic()?;
            let mapper_panic = scope.reserve_panic()?;
            let acquire = self.recipe.acquire.try_clone_preserving_refusal()?;
            let execution_context = context.try_capture()?;
            let after = pool.reserve()?;
            let mut bundle = self.reserve(&scope, environment.clone(), &context, panic, true)?;
            bundle.mapper_panic = mapper_panic;
            Ok::<_, PreflightError>((terminal, refusal, bundle, acquire, after, execution_context))
        };
        let (terminal, refusal, bundle, acquire, after, execution_context) = match prepare() {
            Ok(reserved) => reserved,
            Err(PreflightError::Capacity(error)) => {
                return capacity_outcome(error, &self.recipe.capacity);
            }
            Err(PreflightError::Closed) => {
                return Exit::Die(LibraryDefect::ScopeRegistrationClosed.into());
            }
        };
        runtime::evaluate_composed_reserved(&context, terminal, |finish| {
            let complete = Once::prepared(after, move |acquired| {
                complete_with(acquired, bundle, finish, Some(refusal))
            });
            acquire.execute(environment, execution_context, complete)
        })
        .await
    }
    /// Admit release and refusal diagnostics before returning one lazy Effect.
    ///
    /// # Errors
    ///
    /// Returns missing panic-storage or checked diagnostic/binding ownership
    /// refusal before returning the lazy acquisition effect.
    pub fn admit_acquire_scoped(
        &self,
        scope: PreparedScope<E>,
    ) -> Result<Effect<PreparedResourceValue<T>, E, R>, MemoryError> {
        let release_panic = scope
            .reserve_panic()?
            .ok_or(MemoryError::UnsupportedRunContract)?;
        let mapper_panic = scope
            .reserve_panic()?
            .ok_or(MemoryError::UnsupportedRunContract)?;
        let binding = self.try_clone()?;
        let candidate = std::sync::Mutex::new(Some((binding, scope, release_panic, mapper_panic)));
        Ok(Effect::new(move |environment, context, finish| {
            let candidate = candidate
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take();
            let Some((binding, scope, release_panic, mapper_panic)) = candidate else {
                return runtime::finish(
                    finish,
                    Exit::Die(Defect::from(LibraryDefect::ScopeOutcomeConsumed)),
                );
            };
            let mut bundle = match binding.reserve(
                &scope,
                Arc::clone(&environment),
                &context,
                Some(release_panic),
                false,
            ) {
                Ok(bundle) => bundle,
                Err(PreflightError::Capacity(error)) => {
                    return runtime::finish(
                        finish,
                        super::super::capacity_outcome_with(
                            error,
                            &binding.recipe.capacity,
                            Some(mapper_panic),
                        ),
                    );
                }
                Err(PreflightError::Closed) => {
                    return runtime::finish(
                        finish,
                        Exit::Die(Defect::from(LibraryDefect::ScopeRegistrationClosed)),
                    );
                }
            };
            bundle.mapper_panic = Some(mapper_panic);
            bundle.recipe.acquire.clone().execute(
                environment,
                context,
                runtime::continuation(move |acquired| complete(acquired, bundle, finish)),
            )
        }))
    }
    /// Admits all resource and concrete cleanup-future ownership before dispatching acquisition into the scope.
    pub fn acquire_scoped(self, scope: PreparedScope<E>) -> Effect<PreparedResourceValue<T>, E, R> {
        Effect::new(move |environment, context, finish| {
            let panic = match scope.reserve_panic() {
                Ok(panic) => panic,
                Err(error) => {
                    return runtime::finish(finish, capacity_outcome(error, &self.recipe.capacity));
                }
            };
            let bundle =
                match self.reserve(&scope, Arc::clone(&environment), &context, panic, false) {
                    Ok(bundle) => bundle,
                    Err(PreflightError::Capacity(error)) => {
                        return runtime::finish(
                            finish,
                            capacity_outcome(error, &self.recipe.capacity),
                        );
                    }
                    Err(PreflightError::Closed) => {
                        return runtime::finish(
                            finish,
                            Exit::Die(Defect::from(LibraryDefect::ScopeRegistrationClosed)),
                        );
                    }
                };
            bundle.recipe.acquire.clone().execute(
                environment,
                context,
                runtime::continuation(move |acquired| complete(acquired, bundle, finish)),
            )
        })
    }
}
