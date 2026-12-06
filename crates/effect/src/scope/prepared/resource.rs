//! Actual prepared acquire/register-or-release ownership, not pure finalizer
//! registration. Every physical promise/cell/callback/abandonment/handle is held
//! before entering acquisition; raw success installs ownership before publish.
/// Root registration promises held before native acquisition enters business work.
pub(super) mod entry;
/// Concrete cleanup-future demand and preflight for acquisition-scoped release.
mod future;
/// Ordinary resource compatibility using the same scope admission and cleanup protocol.
mod ordinary;
pub use ordinary::AdmittedScopedAcquisition;
pub use ordinary::{
    acquire_with_ordinary_scope, admit_with_ordinary_scope, admit_with_prepared_scope,
    releaser as ordinary_releaser, run as run_ordinary,
};
/// Checked invalidatable resource generations with counted observer ownership.
mod value;
use super::{PreparedScope, capacity_outcome, capacity_outcome_with};
use crate::internal::runtime::{self, Context, Finish, Step};
use crate::internal::runtime_storage::{Consume, Once, Settlement};
use crate::memory::{
    Bytes, FrameReservation, MemoryError, PreparedMemory, RegionId, RuntimeFrame, SharedSlot,
    SlotPool,
};
use crate::scope::{Inner, Registered, RegistrationError};
use crate::{Defect, Effect, Exit, LibraryDefect, PrimaryOutcomeRef, Release};
use entry::{Entry, PreflightError};
pub use future::{PreparedFutureResourceBinding, PreparedFutureResourcePlan};
use std::alloc::Layout;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::{Arc, RwLock};
pub use value::PreparedResourceValue;
use value::{Cell, Owner};

/// Typed acquisition, release, and capacity callbacks retained in prepared recipe storage.
struct Recipe<T: Send + Sync + 'static, E: Send + 'static, R: Send + Sync + 'static, F, M> {
    /// Reusable acquisition description retained without invoking business work during preparation.
    acquire: Effect<T, E, R>,
    /// Typed release recipe invoked only after acquiring and invalidating the resource value.
    release: F,
    /// Explicit capacity mapper or configured physical allowance for this operation.
    capacity: M,
}
/// Concrete counted preparation demand.
///
/// Callback storage is supplied by the scope, using `callback_layout` and `callback_frames`;
/// description Arcs remain an explicit legacy interpreter domain rather than hidden in these
/// byte totals.
#[derive(Clone, Copy, Debug)]
pub struct PreparedResourceDemand {
    /// Concrete region payload bytes before allocator headers and alignment overhead.
    pub storage_payload: Bytes,
    /// Number of region allocation requests required by the concrete demand.
    pub allocation_requests: usize,
    /// Number of resource cells provisioned for simultaneous retained generations.
    pub maximum_live_resources: usize,
    /// Maximum concrete layout of acquisition-release and abandonment callback payloads.
    pub callback_layout: Layout,
    /// Total callback and abandonment frames required for the selected resource count.
    pub callback_frames: usize,
    /// One independently reserved refusal/cleanup accumulator per resource.
    pub cleanup_accumulators: usize,
    /// Release and refusal-mapper diagnostics per admitted resource.
    pub panic_sites: usize,
    /// Some only when the concrete cleanup future working set is known and
    /// physically acquired in preflight, not at cleanup dispatch.
    pub cleanup: Option<PreparedCleanupDemand>,
}
#[derive(Clone, Copy, Debug)]
/// Compiler-derived pending, completion, invocation, and native-context cleanup demand.
pub struct PreparedCleanupDemand {
    /// Concrete layout of the pending cleanup-future payload.
    pub pending_layout: Layout,
    /// Concrete layout of the cleanup-future completion payload.
    pub completion_layout: Layout,
    /// Concrete layout of the resource-bearing cleanup invocation transition.
    pub start_layout: Layout,
    /// Concrete entry, restore, and instrumentation demand for the native-context boundary.
    pub native_context: crate::memory::PreparedContextualDemand,
    /// Number of physical frames required by the selected concrete operation demand.
    pub frames: usize,
}
impl PreparedCleanupDemand {
    ///
    /// # Errors
    ///
    /// Returns native-context layout failure or invalid combined frame layout.
    pub fn frame_layout(self) -> Result<Layout, MemoryError> {
        let native = self.native_context.maximum_layout()?;
        Layout::from_size_align(
            self.pending_layout
                .size()
                .max(self.completion_layout.size())
                .max(self.start_layout.size())
                .max(native.size()),
            self.pending_layout
                .align()
                .max(self.completion_layout.align())
                .max(self.start_layout.align())
                .max(native.align()),
        )
        .map(|layout| layout.pad_to_align())
        .map_err(|_| MemoryError::InvalidLayout)
    }
}
/// Typed startup recipe: reusable acquisition, primary-aware release and the explicit capacity
/// mapper are held in counted prepared metadata.
///
/// Scoped release receives the same Succeeded marker as ordinary `acquire_scoped`, not a
/// fabricated borrowed body outcome. Constructing the plan does not invoke either factory.
pub struct PreparedResourcePlan<
    T: Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F,
    M,
> {
    /// Reusable acquisition description retained without invoking business work during preparation.
    acquire: Effect<T, E, R>,
    /// Typed release recipe invoked only after acquiring and invalidating the resource value.
    release: F,
    /// Explicit capacity mapper or configured physical allowance for this operation.
    capacity: M,
}
/// Reusable/concurrent resource admission over the same Scope lifecycle engine.
///
/// Native acquisition cannot begin until its physical ownership bundle exists.
/// Counted sharing is fallible; the acquisition Effect's legacy operation Arc is
/// shared only for dispatch, not silently charged as prepared description storage.
pub struct PreparedResourceBinding<
    T: Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: Send + Sync + 'static,
    M: Send + Sync + 'static,
> {
    /// Counted typed acquisition/release/capacity recipe retained throughout the operation.
    recipe: SharedSlot<'static, Recipe<T, E, R, F, M>>,
    /// Provisioned resource cells; retained closed observers prevent reuse of their generation.
    values: SlotPool<'static, Cell<T>>,
}
impl<T, E, R, F, M> PreparedResourcePlan<T, E, R, F, M>
where
    T: Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: for<'a> Fn(T, PrimaryOutcomeRef<'a, E>) -> Release<E, R> + Send + Sync + 'static,
    M: Fn(MemoryError) -> E + Send + Sync + 'static,
{
    /// Creates the value from the supplied owners without starting its deferred business callback.
    pub const fn new(acquire: Effect<T, E, R>, release: F, capacity: M) -> Self {
        Self {
            acquire,
            release,
            capacity,
        }
    }
    ///
    /// # Errors
    ///
    /// Returns layout or arithmetic errors for unrepresentable selected
    /// resource, callback and cleanup demand.
    pub fn demand(&self, resources: usize) -> Result<PreparedResourceDemand, MemoryError> {
        let operation = Layout::new::<Settlement<Operation<T, E, R, F, M>, Owner<T>>>();
        let abandon = Layout::new::<Abandon<T>>();
        let callback_layout = Layout::from_size_align(
            operation.size().max(abandon.size()),
            operation.align().max(abandon.align()),
        )
        .map_err(|_| MemoryError::InvalidLayout)?
        .pad_to_align();
        Ok(PreparedResourceDemand {
            storage_payload: SlotPool::<Cell<T>>::storage_bytes(resources)?
                .checked_add(SlotPool::<Recipe<T, E, R, F, M>>::storage_bytes(1)?)?,
            allocation_requests: 2,
            maximum_live_resources: resources,
            cleanup_accumulators: resources,
            panic_sites: resources
                .checked_mul(2)
                .ok_or(MemoryError::ArithmeticOverflow)?,
            callback_layout,
            cleanup: None,
            callback_frames: resources
                .checked_mul(2)
                .ok_or(MemoryError::ArithmeticOverflow)?,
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
    ) -> Result<PreparedResourceBinding<T, E, R, F, M>, MemoryError> {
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
        });
        let recipes = memory.slots(metadata, 1, |_| recipe.take().ok_or(MemoryError::NoSlot))?;
        let recipe = recipes.try_checkout()?.share();
        Ok(PreparedResourceBinding { recipe, values })
    }
}
/// Admitted release operation retaining resource ownership and its execution captures.
struct Operation<
    T: Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: Send + Sync + 'static,
    M: Send + Sync + 'static,
> {
    /// Checked resource ownership invalidated before release or synchronous abandonment.
    value: PreparedResourceValue<T>,
    /// Counted typed acquisition/release/capacity recipe retained throughout the operation.
    recipe: SharedSlot<'static, Recipe<T, E, R, F, M>>,
    /// Retained application environment passed into acquisition or cleanup.
    environment: Arc<R>,
    /// Execution context retained for cleanup dispatch and outcome publication.
    context: Context,
    /// Pre-admitted panic ownership for catching callback construction or execution failure.
    panic: Option<crate::PreparedPanicReservation>,
}
impl<T, E, R, F, M> Consume<Finish<(), E>, Step> for Operation<T, E, R, F, M>
where
    T: Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: for<'a> Fn(T, PrimaryOutcomeRef<'a, E>) -> Release<E, R> + Send + Sync + 'static,
    M: Fn(MemoryError) -> E + Send + Sync + 'static,
{
    /// Takes and invalidates the owned resource before release dispatch or synchronous abandonment; repeated release cannot recover a second value.
    fn consume(self, finish: Finish<(), E>) -> Step {
        let cleanup = catch_unwind(AssertUnwindSafe(|| {
            self.value
                .invalidate()
                .map(|resource| (self.recipe.release)(resource, PrimaryOutcomeRef::Succeeded))
        }));
        match cleanup {
            Ok(Some(cleanup)) => cleanup.execute(self.environment, self.context, finish),
            Ok(None) => runtime::finish(
                finish,
                Exit::Die(Defect::from(LibraryDefect::ResourceReleasedTwice)),
            ),
            Err(payload) => runtime::finish(
                finish,
                Exit::Die(crate::internal::runtime::panic_defect(self.panic, payload)),
            ),
        }
    }
}
/// One-shot synchronous resource invalidation used when awaited cleanup is abandoned.
struct Abandon<T: Send + Sync + 'static> {
    /// Checked resource ownership invalidated before release or synchronous abandonment.
    value: PreparedResourceValue<T>,
}
impl<T: Send + Sync + 'static> Consume<(), ()> for Abandon<T> {
    /// Takes and invalidates the owned resource before release dispatch or synchronous abandonment; repeated release cannot recover a second value.
    fn consume(self, (): ()) {
        drop(self.value.invalidate());
    }
}
/// Resource admission result separating storage refusal from closed-scope rejection.
type Admission<T, E, R, F, M> = Result<Bundle<T, E, Recipe<T, E, R, F, M>>, PreflightError>;
/// Explicit recipe-level mapping from admission storage refusal into the application error type.
trait Capacity<E> {
    /// Invokes this recipe's explicit mapper from storage refusal to the application error type.
    fn map_capacity(&self, error: MemoryError) -> E;
}
impl<T, E, R, F, M> Capacity<E> for Recipe<T, E, R, F, M>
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
/// Acquisition preflight bundle holding the entry promise, resource owners, callbacks, and refusal controls.
struct Bundle<T: Send + Sync + 'static, E: Send + 'static, Q: Send + Sync + 'static> {
    /// Counted typed acquisition/release/capacity recipe retained throughout the operation.
    recipe: SharedSlot<'static, Q>,
    /// Pre-admitted entry ownership or transition storage consumed by this operation.
    entry: Entry<E>,
    /// One-shot release operation and its abandonment/retirement ownership.
    finalizer: Registered<E>,
    /// Observer retained until installation, publication, or awaited refusal cleanup completes.
    output: PreparedResourceValue<T>,
    /// Retained scope link used to claim canonical close or join its existing drain.
    closing: SharedSlot<'static, Inner<E>>,
    /// Reserved storage for collecting cleanup failures without replacing the primary outcome.
    cleanup_buffer: crate::CleanupFailures<E>,
    /// Pre-admitted diagnostic storage for an unwind from the capacity mapper.
    mapper_panic: Option<crate::PreparedPanicReservation>,
}
impl<T, E, R, F, M> PreparedResourceBinding<T, E, R, F, M>
where
    T: Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: for<'a> Fn(T, PrimaryOutcomeRef<'a, E>) -> Release<E, R> + Send + Sync + 'static,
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
    ) -> Admission<T, E, R, F, M> {
        let cleanup_buffer = scope.reserve_cleanup_buffer()?;
        let entry = Entry::reserve(scope)?;
        let closing = scope.inner.try_clone()?;
        let recipe = self.recipe.try_clone()?;
        let acquisition = self.recipe.try_clone()?;
        let output = PreparedResourceValue {
            cell: self.values.try_checkout()?.share(),
        };
        // All fallible owner acquisition precedes native acquisition. None of
        // these are payload Clone and the caller output is never published early.
        let operation_value = output.try_clone()?;
        let guard_value = output.try_clone()?;
        let abandoned = output.try_clone()?;
        let operation = scope
            .callbacks
            .reserve::<Settlement<Operation<T, E, R, F, M>, Owner<T>>>()?;
        let abandon = scope.callbacks.reserve::<Abandon<T>>()?;
        let finalizer = Registered::from_prepared_settlement(
            operation,
            Settlement {
                operation: Operation {
                    value: operation_value,
                    recipe,
                    environment,
                    context: if regional {
                        context.try_protected()?
                    } else {
                        context.try_protected_context()?
                    },
                    panic: release_panic,
                },
                guard: Owner { value: guard_value },
            },
            abandon,
            Abandon { value: abandoned },
        );
        Ok(Bundle {
            entry,
            finalizer,
            output,
            recipe: acquisition,
            closing,
            cleanup_buffer,
            mapper_panic: None,
        })
    }
    /// Consume this admitted binding in the existing native context. Every
    /// nested output, completion and refusal control is reserved before acquire.
    /// No Effect recipe or ordinary scope is constructed by this adapter.
    pub async fn run_in_context(
        self,
        scope: PreparedScope<E>,
        native: crate::NativeContext,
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
    /// Admit diagnostic authorities before returning one lazy acquisition Effect.
    /// Refusal preserves this binding; no native acquisition runs at admission.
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
                        capacity_outcome_with(error, &binding.recipe.capacity, Some(mapper_panic)),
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
    /// Reserve before acquisition. Preclosed admission reports the existing
    /// registration defect without starting acquisition; a close after admission
    /// transfers raw success into awaited immediate protected cleanup. Full and
    /// other storage refusals map explicitly to E, never a capacity-to-Die cast.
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
/// Installs raw acquisition success before publication, then commits its finalizer or awaits immediate refusal cleanup.
fn complete<T, E, Q>(
    acquired: Exit<T, E>,
    bundle: Bundle<T, E, Q>,
    finish: Finish<PreparedResourceValue<T>, E>,
) -> Step
where
    T: Send + Sync + 'static,
    E: Send + 'static,
    Q: Capacity<E> + Send + Sync + 'static,
{
    complete_with(acquired, bundle, finish, None)
}
/// Processes acquisition through the supplied admission bundle, preserving acquisition failures and protected refusal cleanup.
fn complete_with<T, E, Q>(
    acquired: Exit<T, E>,
    bundle: Bundle<T, E, Q>,
    finish: Finish<PreparedResourceValue<T>, E>,
    reserved: Option<FrameReservation<'static, RefusalCompletion<T, E>>>,
) -> Step
where
    T: Send + Sync + 'static,
    E: Send + 'static,
    Q: Capacity<E> + Send + Sync + 'static,
{
    let regional = reserved.is_some();
    let finish_outcome = |finish: Finish<PreparedResourceValue<T>, E>, outcome| {
        if regional {
            finish.call(outcome).unwrap_or(Step::Done)
        } else {
            runtime::finish(finish, outcome)
        }
    };
    match acquired.into_failure() {
        Err(failure) => finish_outcome(finish, failure),
        Ok(resource) => {
            let Bundle {
                entry,
                finalizer,
                output,
                recipe,
                closing,
                cleanup_buffer,
                mapper_panic,
            } = bundle;
            // Raw ownership precedes cancellation/publication in BOTH adapters.
            output.install(resource);
            match entry.commit(finalizer) {
                Ok(()) => finish_outcome(finish, Exit::Success(output)),
                Err(RegistrationError::Closed(finalizer)) => refused_with(
                    finalizer,
                    output,
                    closing,
                    Exit::Die(Defect::from(LibraryDefect::ScopeRegistrationClosed)),
                    finish,
                    cleanup_buffer,
                    reserved,
                ),
                Err(RegistrationError::Full(finalizer)) => refused_with(
                    finalizer,
                    output,
                    closing,
                    capacity_outcome_with(
                        MemoryError::NoSlot,
                        &|error| recipe.map_capacity(error),
                        mapper_panic,
                    ),
                    finish,
                    cleanup_buffer,
                    reserved,
                ),
            }
        }
    }
}
/// Runs the rejected finalizer immediately and appends cleanup failure while retaining refusal as primary.
fn refused_with<T: Send + Sync + 'static, E: Send + 'static>(
    finalizer: Registered<E>,
    output: PreparedResourceValue<T>,
    closing: SharedSlot<'static, Inner<E>>,
    primary: Exit<PreparedResourceValue<T>, E>,
    finish: Finish<PreparedResourceValue<T>, E>,
    cleanup_buffer: crate::CleanupFailures<E>,
    reserved: Option<FrameReservation<'static, RefusalCompletion<T, E>>>,
) -> Step {
    if let Some(reserved) = reserved {
        return finalizer.execute_prepared_with(move |retained| {
            Once::prepared(
                reserved,
                RefusalCompletion {
                    output,
                    closing,
                    primary,
                    finish,
                    cleanup_buffer,
                    _retained: retained,
                },
            )
        });
    }
    finalizer.execute_with(move |frame| {
        runtime::continuation_retained(
            move |cleanup| {
                drop(output);
                drop(closing);
                let mut accumulator =
                    crate::PreparedCleanupAccumulator::from_reserved(primary, cleanup_buffer);
                accumulator.append_cleanup(cleanup);
                runtime::finish(finish, accumulator.finish())
            },
            frame,
        )
    })
}

/// Awaited immediate-cleanup continuation preserving registration refusal as the primary outcome.
struct RefusalCompletion<T: Send + Sync + 'static, E: Send + 'static> {
    /// Observer retained until installation, publication, or awaited refusal cleanup completes.
    output: PreparedResourceValue<T>,
    /// Retained scope link used to claim canonical close or join its existing drain.
    closing: SharedSlot<'static, Inner<E>>,
    /// Original operation outcome preserved while cleanup failures are appended.
    primary: Exit<PreparedResourceValue<T>, E>,
    /// One-shot continuation invoked after this operation's settlement work completes.
    finish: Finish<PreparedResourceValue<T>, E>,
    /// Reserved storage for collecting cleanup failures without replacing the primary outcome.
    cleanup_buffer: crate::CleanupFailures<E>,
    /// Consumed callback frame kept alive through the terminal continuation or abandonment.
    _retained: Option<RuntimeFrame>,
}
impl<T: Send + Sync + 'static, E: Send + 'static> Consume<Exit<(), E>, Step>
    for RefusalCompletion<T, E>
{
    /// Appends the completed cleanup outcome while preserving primary failure and retained ownership through the continuation.
    fn consume(self, cleanup: Exit<(), E>) -> Step {
        drop(self.output);
        drop(self.closing);
        let mut accumulator =
            crate::PreparedCleanupAccumulator::from_reserved(self.primary, self.cleanup_buffer);
        accumulator.append_cleanup(cleanup);
        self.finish.call(accumulator.finish()).unwrap_or(Step::Done)
    }
}
