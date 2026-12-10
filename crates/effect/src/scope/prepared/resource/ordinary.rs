//! Compatibility admission for ordinary bindings using the same scope engine.
use super::{
    Arc, AssertUnwindSafe, Consume, Context, Defect, Effect, Entry, Exit, Finish, FrameReservation,
    LibraryDefect, MemoryError, Once, PreflightError, PreparedScope, PrimaryOutcomeRef, Registered,
    RegistrationError, Release, RuntimeFrame, RwLock, Settlement, Step, capacity_outcome,
    catch_unwind, runtime,
};
use crate::ResourceValue;
use crate::resource::Releaser;

/// Resource owner that synchronously invalidates any still-present value on abandonment.
struct Guard<T> {
    /// Checked resource ownership invalidated before release or synchronous abandonment.
    value: ResourceValue<T>,
}
impl<T> Drop for Guard<T> {
    /// Retires this affine owner, withdrawing observation or invalidating abandoned state before its backing is released.
    fn drop(&mut self) {
        drop(self.value.invalidate());
    }
}
/// One-shot callback invalidating an ordinary resource without claiming asynchronous completion.
struct Abandoned<T> {
    /// Checked resource ownership invalidated before release or synchronous abandonment.
    value: ResourceValue<T>,
}
impl<T> Consume<(), ()> for Abandoned<T> {
    /// Takes and invalidates the owned resource before release dispatch or synchronous abandonment; repeated release cannot recover a second value.
    fn consume(self, (): ()) {
        drop(self.value.invalidate());
    }
}
/// Admitted release operation retaining resource ownership and its execution captures.
struct Operation<T: Send + Sync + 'static, E: Send + 'static, R: Send + Sync + 'static> {
    /// Checked resource ownership invalidated before release or synchronous abandonment.
    value: ResourceValue<T>,
    /// Typed release recipe invoked only after acquiring and invalidating the resource value.
    release: Releaser<T, E, R>,
    /// Retained application environment passed into acquisition or cleanup.
    environment: Arc<R>,
    /// Execution context retained for cleanup dispatch and outcome publication.
    context: Context,
    /// Context passed to the cleanup factory independently of cleanup execution.
    factory_context: Context,
    /// Pre-admitted panic ownership for catching callback construction or execution failure.
    panic: Option<crate::PreparedPanicReservation>,
}
impl<T: Send + Sync + 'static, E: Send + 'static, R: Send + Sync + 'static>
    Consume<Finish<(), E>, Step> for Operation<T, E, R>
{
    /// Takes and invalidates the owned resource before release dispatch or synchronous abandonment; repeated release cannot recover a second value.
    fn consume(self, finish: Finish<(), E>) -> Step {
        match catch_unwind(AssertUnwindSafe(|| {
            self.value.invalidate().map(|value| {
                self.release.make(
                    value,
                    PrimaryOutcomeRef::Succeeded,
                    self.environment.clone(),
                    self.factory_context,
                )
            })
        })) {
            Ok(Some(release)) => release.execute(self.environment, self.context, finish),
            Ok(None) => finish
                .call(Exit::Die(LibraryDefect::ResourceReleasedTwice.into()))
                .unwrap_or(Step::Done),
            Err(payload) => finish
                .call(Exit::Die(runtime::panic_defect(self.panic, payload)))
                .unwrap_or(Step::Done),
        }
    }
}
/// Awaited rejection-cleanup state preserving the primary registration failure and resource backing.
struct Refused<T: Send + Sync + 'static, E: Send + 'static> {
    /// Observer retained until installation, publication, or awaited refusal cleanup completes.
    output: ResourceValue<T>,
    /// Original operation outcome preserved while cleanup failures are appended.
    primary: Exit<ResourceValue<T>, E>,
    /// One-shot continuation invoked after this operation's settlement work completes.
    finish: Finish<ResourceValue<T>, E>,
    /// Pre-admitted cleanup configuration or accumulator retained for this operation.
    cleanup: crate::CleanupFailures<E>,
    /// Callback or resource owner retained until refusal cleanup and continuation complete.
    retained: Option<RuntimeFrame>,
}
impl<T: Send + Sync + 'static, E: Send + 'static> Consume<Exit<(), E>, Step> for Refused<T, E> {
    /// Appends the completed cleanup outcome while preserving primary failure and retained ownership through the continuation.
    fn consume(self, cleanup: Exit<(), E>) -> Step {
        let mut result =
            crate::PreparedCleanupAccumulator::from_reserved(self.primary, self.cleanup);
        result.append_cleanup(cleanup);
        drop(self.output);
        let _retained = self.retained;
        self.finish.call(result.finish()).unwrap_or(Step::Done)
    }
}
/// Drives the admitted acquisition or detached notification list while preserving its pre-held owners.
pub async fn run<T, E, R>(
    binding: crate::ResourceBinding<T, E, R>,
    scope: PreparedScope<E>,
    native: crate::NativeContext,
    environment: Arc<R>,
    on_capacity: fn(MemoryError) -> E,
) -> Exit<ResourceValue<T>, E>
where
    T: Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    if let Releaser::Refused(error, mapper) = &binding.release {
        return capacity_outcome(*error, mapper);
    }
    let context = match native.into_admitted() {
        Ok(context) => context,
        Err(error) => return capacity_outcome(error, &on_capacity),
    };
    match admit_with_prepared_scope(&binding, &scope, environment, context, on_capacity, None) {
        Ok(admitted) => admitted.run().await,
        Err(crate::PreparedScopeAdmissionError::Memory(error)) => {
            capacity_outcome(error, &on_capacity)
        }
        Err(crate::PreparedScopeAdmissionError::Defect(defect)) => Exit::Die(defect),
    }
}

/// Entry, observer, finalizer, and refusal controls admitted before acquisition starts.
struct AcquireValues<T: Send + Sync + 'static, E: Send + 'static> {
    /// Pre-admitted entry ownership or transition storage consumed by this operation.
    entry: Entry<E>,
    /// Observer retained until installation, publication, or awaited refusal cleanup completes.
    output: ResourceValue<T>,
    /// One-shot release operation and its abandonment/retirement ownership.
    finalizer: Registered<E>,
    /// Pre-reserved continuation storage for awaited registration-refusal cleanup.
    refusal: FrameReservation<'static, Refused<T, E>>,
    /// Pre-admitted cleanup configuration or accumulator retained for this operation.
    cleanup: crate::CleanupFailures<E>,
    /// Explicit mapper from storage refusal into the application error type.
    on_capacity: fn(MemoryError) -> E,
}
/// Continuation that installs a successful resource before registration and publication.
struct AfterAcquire<T: Send + Sync + 'static, E: Send + 'static> {
    /// Physical resource cells or admitted acquisition controls owned by this operation.
    values: AcquireValues<T, E>,
    /// One-shot continuation invoked after this operation's settlement work completes.
    finish: Finish<ResourceValue<T>, E>,
}
impl<T: Send + Sync + 'static, E: Send + 'static> Consume<Exit<T, E>, Step> for AfterAcquire<T, E> {
    /// Installs successful acquisition before registration, publishing only after commit or awaited rejection cleanup.
    fn consume(self, acquired: Exit<T, E>) -> Step {
        let Self { values, finish } = self;
        let AcquireValues {
            entry,
            output,
            finalizer,
            refusal,
            cleanup,
            on_capacity,
        } = values;
        match acquired.into_failure() {
            Err(failure) => finish.call(failure).unwrap_or(Step::Done),
            Ok(value) => {
                output.install(value);
                match entry.commit(finalizer) {
                    Ok(()) => finish.call(Exit::Success(output)).unwrap_or(Step::Done),
                    Err(error) => {
                        let (finalizer, primary) = match error {
                            RegistrationError::Closed(finalizer) => (
                                finalizer,
                                Exit::Die(LibraryDefect::ScopeRegistrationClosed.into()),
                            ),
                            RegistrationError::Full(finalizer) => (
                                finalizer,
                                capacity_outcome(MemoryError::NoSlot, &on_capacity),
                            ),
                        };
                        finalizer.execute_prepared_with(move |retained| {
                            Once::prepared(
                                refusal,
                                Refused {
                                    output,
                                    primary,
                                    finish,
                                    cleanup,
                                    retained,
                                },
                            )
                        })
                    }
                }
            }
        }
    }
}
/// Acquisition description paired with its already-admitted completion controls.
struct PendingAcquire<T: Send + Sync + 'static, E: Send + 'static, R: Send + Sync + 'static> {
    /// Reusable acquisition description retained without invoking business work during preparation.
    acquire: Effect<T, E, R>,
    /// Pre-admitted continuation that installs successful acquisition before publication.
    after: FrameReservation<'static, AfterAcquire<T, E>>,
    /// Physical resource cells or admitted acquisition controls owned by this operation.
    values: AcquireValues<T, E>,
}
impl<T: Send + Sync + 'static, E: Send + 'static, R: Send + Sync + 'static>
    PendingAcquire<T, E, R>
{
    /// Dispatches the already-admitted operation using its retained owners and terminal continuation.
    fn execute(
        self,
        environment: Arc<R>,
        context: Context,
        finish: Finish<ResourceValue<T>, E>,
    ) -> Step {
        self.acquire.execute(
            environment,
            context,
            Once::prepared(
                self.after,
                AfterAcquire {
                    values: self.values,
                    finish,
                },
            ),
        )
    }
}
/// Prepared or ordinary scope identity selected before resource-acquisition admission.
enum AdmissionScope<'a, E: Send + 'static> {
    /// Counted prepared backing retaining the selected physical generation.
    Prepared(
        /** Owned payload whose lifetime is retained by this variant or adapter. */
        &'a PreparedScope<E>,
    ),
    /// Ordinary scope/context ownership using the same canonical lifecycle protocol.
    Ordinary(
        /** Ordinary scope whose existing phase behavior is preserved. */ &'a crate::Scope<E>,
        /** Cleanup configuration admitted before the acquisition body. */
        &'a crate::PreparedCleanupConfig<E>,
    ),
}
/// Retains scope and resource ownership and promises entry/cleanup controls before acquisition starts.
fn prepare_admission<T, E, R>(
    binding: &crate::ResourceBinding<T, E, R>,
    target: &AdmissionScope<'_, E>,
    environment: &Arc<R>,
    context: &Context,
    on_capacity: fn(MemoryError) -> E,
    primary: Option<crate::resource::PrimaryCarrier<E>>,
) -> Result<PendingAcquire<T, E, R>, PreflightError>
where
    T: Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    if let Releaser::Refused(error, _) = &binding.release {
        return Err((*error).into());
    }
    let pool = context.frames().ok_or(MemoryError::MissingRuntimeStorage)?;
    let ordinary =
        matches!(target,AdmissionScope::Ordinary(scope,_) if scope.prepared_handle().is_none());
    let (entry, cleanup, panic, callbacks) = match target {
        AdmissionScope::Prepared(scope) => (
            Entry::reserve(scope)?,
            scope.reserve_cleanup_buffer()?,
            scope.reserve_panic()?,
            &scope.callbacks,
        ),
        AdmissionScope::Ordinary(scope, cleanup) => match scope.prepared_handle() {
            Some(prepared) => (
                Entry::reserve_ordinary(scope)?,
                cleanup.pool.reserve(&cleanup.frames)?,
                prepared.reserve_panic()?,
                &prepared.callbacks,
            ),
            None => (
                Entry::reserve_ordinary(scope)?,
                cleanup.pool.reserve(&cleanup.frames)?,
                None,
                pool,
            ),
        },
    };
    let refusal = pool.reserve::<Refused<T, E>>()?;
    let after = pool.reserve::<AfterAcquire<T, E>>()?;
    let protected = context.try_protected()?;
    let value = ResourceValue::regional(pool.reserve::<RwLock<Option<T>>>()?);
    let output = value.try_clone()?;
    let finalizer = match &binding.release {
        Releaser::Regional { owner, reserve, .. } => reserve(
            owner,
            value,
            Arc::clone(environment),
            protected,
            panic,
            primary,
            callbacks,
        )?,
        Releaser::Refused(error, _) => return Err((*error).into()),
        Releaser::Ordinary(_) => {
            if ordinary {
                return Err(MemoryError::UnsupportedRunContract.into());
            }
            let guard = value.try_clone()?;
            let abandoned = value.try_clone()?;
            let operation = callbacks.reserve::<Settlement<Operation<T, E, R>, Guard<T>>>()?;
            let abandon = callbacks.reserve::<Abandoned<T>>()?;
            Registered::from_prepared_settlement(
                operation,
                Settlement {
                    operation: Operation {
                        value,
                        release: binding.release.try_clone()?,
                        environment: Arc::clone(environment),
                        factory_context: protected.try_capture()?,
                        context: protected,
                        panic,
                    },
                    guard: Guard { value: guard },
                },
                abandon,
                Abandoned { value: abandoned },
            )
        }
    };
    let acquire = binding.acquire.try_clone_preserving_refusal()?;
    Ok(PendingAcquire {
        acquire,
        after,
        values: AcquireValues {
            entry,
            output,
            finalizer,
            refusal,
            cleanup,
            on_capacity,
        },
    })
}

/// An affine acquisition and all of its already-owned cleanup/registration
/// controls. Dropping it releases its reservations without polling acquisition.
#[must_use = "consume the admitted acquisition with run, or drop it to return its reservations"]
pub struct AdmittedScopedAcquisition<
    T: Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
> {
    /// Pre-admitted pending-future storage or concrete future-type witness.
    pending: PendingAcquire<T, E, R>,
    /// Pre-reserved terminal evaluation or continuation storage for this operation.
    terminal: runtime::PreparedNestedReservation<ResourceValue<T>, E>,
    /// Retained application environment passed into acquisition or cleanup.
    environment: Arc<R>,
    /// Execution context retained for cleanup dispatch and outcome publication.
    context: Context,
    /// Separately retained execution context passed into the admitted acquisition.
    execution_context: Context,
}
impl<T: Send + Sync + 'static, E: Send + 'static, R: Send + Sync + 'static>
    AdmittedScopedAcquisition<T, E, R>
{
    /// Consume the single cleanup/registration admission and execute its source.
    /// The source Effect still performs its own work admission; use settle when
    /// a native producer has already admitted and produced the raw acquisition.
    pub async fn run(self) -> Exit<ResourceValue<T>, E> {
        let Self {
            pending,
            terminal,
            environment,
            context,
            execution_context,
        } = self;
        runtime::evaluate_composed_reserved(&context, terminal, |finish| {
            pending.execute(environment, execution_context, finish)
        })
        .await
    }
    /// Transfer a raw native result through already-admitted ownership and
    /// registration controls, without entering another acquisition recipe.
    pub async fn settle(self, acquired: Exit<T, E>) -> Exit<ResourceValue<T>, E> {
        let Self {
            pending,
            terminal,
            context,
            ..
        } = self;
        let PendingAcquire { after, values, .. } = pending;
        runtime::evaluate_composed_reserved(&context, terminal, |finish| {
            Once::prepared(after, AfterAcquire { values, finish })
                .call(acquired)
                .unwrap_or(Step::Done)
        })
        .await
    }
}
/// Pre-admits the ordinary binding's complete acquisition ownership bundle against the selected prepared scope.
pub fn admit_with_prepared_scope<T, E, R>(
    binding: &crate::ResourceBinding<T, E, R>,
    scope: &PreparedScope<E>,
    environment: Arc<R>,
    context: Context,
    on_capacity: fn(MemoryError) -> E,
    primary: Option<crate::resource::PrimaryCarrier<E>>,
) -> Result<AdmittedScopedAcquisition<T, E, R>, crate::PreparedScopeAdmissionError>
where
    T: Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    let pool = context
        .frames()
        .ok_or(crate::PreparedScopeAdmissionError::Memory(
            MemoryError::MissingRuntimeStorage,
        ))?;
    let terminal = runtime::PreparedNestedReservation::reserve(pool)
        .map_err(crate::PreparedScopeAdmissionError::Memory)?;
    let pending = prepare_admission(
        binding,
        &AdmissionScope::Prepared(scope),
        &environment,
        &context,
        on_capacity,
        primary,
    )
    .map_err(|error| match error {
        PreflightError::Capacity(error) => crate::PreparedScopeAdmissionError::Memory(error),
        PreflightError::Closed => crate::PreparedScopeAdmissionError::Defect(
            LibraryDefect::ScopeRegistrationClosed.into(),
        ),
    })?;
    let execution_context = context
        .try_capture()
        .map_err(crate::PreparedScopeAdmissionError::Memory)?;
    Ok(AdmittedScopedAcquisition {
        pending,
        terminal,
        environment,
        context,
        execution_context,
    })
}

/// Pre-admits the ordinary binding's acquisition controls while preserving the ordinary scope's closed-registration behavior.
pub fn admit_with_ordinary_scope<T, E, R>(
    binding: &crate::ResourceBinding<T, E, R>,
    scope: impl std::borrow::Borrow<crate::Scope<E>>,
    cleanup: &crate::PreparedCleanupConfig<E>,
    environment: Arc<R>,
    context: Context,
    on_capacity: fn(MemoryError) -> E,
) -> Result<AdmittedScopedAcquisition<T, E, R>, crate::PreparedScopeAdmissionError>
where
    T: Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    let scope: &crate::Scope<E> = std::borrow::Borrow::borrow(&scope);
    let pool = context
        .frames()
        .ok_or(crate::PreparedScopeAdmissionError::Memory(
            MemoryError::MissingRuntimeStorage,
        ))?;
    let terminal = runtime::PreparedNestedReservation::reserve(pool)
        .map_err(crate::PreparedScopeAdmissionError::Memory)?;
    let pending = prepare_admission(
        binding,
        &AdmissionScope::Ordinary(scope, cleanup),
        &environment,
        &context,
        on_capacity,
        None,
    )
    .map_err(|error| match error {
        PreflightError::Capacity(error) => crate::PreparedScopeAdmissionError::Memory(error),
        PreflightError::Closed => crate::PreparedScopeAdmissionError::Defect(
            LibraryDefect::ScopeRegistrationClosed.into(),
        ),
    })?;
    let execution_context = context
        .try_capture()
        .map_err(crate::PreparedScopeAdmissionError::Memory)?;
    Ok(AdmittedScopedAcquisition {
        pending,
        terminal,
        environment,
        context,
        execution_context,
    })
}

/// Immediate and split execution share this one preflight implementation.
pub fn acquire_with_ordinary_scope<T, E, R>(
    binding: &crate::ResourceBinding<T, E, R>,
    scope: impl std::borrow::Borrow<crate::Scope<E>>,
    cleanup: &crate::PreparedCleanupConfig<E>,
    environment: Arc<R>,
    context: Context,
    finish: Finish<ResourceValue<T>, E>,
    on_capacity: fn(MemoryError) -> E,
) -> Step
where
    T: Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    let scope: &crate::Scope<E> = std::borrow::Borrow::borrow(&scope);
    if let Releaser::Refused(error, mapper) = &binding.release {
        return finish
            .call(capacity_outcome(*error, mapper))
            .unwrap_or(Step::Done);
    }
    match prepare_admission(
        binding,
        &AdmissionScope::Ordinary(scope, cleanup),
        &environment,
        &context,
        on_capacity,
        None,
    ) {
        Ok(pending) => pending.execute(environment, context, finish),
        Err(PreflightError::Capacity(error)) => finish
            .call(capacity_outcome(error, &on_capacity))
            .unwrap_or(Step::Done),
        Err(PreflightError::Closed) => finish
            .call(Exit::Die(LibraryDefect::ScopeRegistrationClosed.into()))
            .unwrap_or(Step::Done),
    }
}

/// Typed cleanup-future factory retained by the ordinary resource binding.
struct FutureRecipe<F> {
    /// Typed release recipe invoked only after acquiring and invalidating the resource value.
    release: F,
}
/// Admitted native cleanup dispatch retaining all pending, invocation, and restoration storage.
struct FutureOperation<
    T: Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    P: Future<Output = Exit<(), E>> + Send + 'static,
> {
    /// Checked resource ownership invalidated before release or synchronous abandonment.
    value: ResourceValue<T>,
    /// Canonical ownership retained until this operation settles or is abandoned.
    owner: crate::memory::ErasedSharedFrame,
    /// Retained application environment passed into acquisition or cleanup.
    environment: Arc<R>,
    /// Execution context retained for cleanup dispatch and outcome publication.
    context: crate::NativeContext,
    /// Pre-admitted pending/completion ownership used to start cleanup without a late claim.
    reservation: crate::internal::runtime_storage::FutureReservation<P, (), E>,
    /// Pre-reserved resource-bearing transition that invokes the cleanup future factory.
    start: FrameReservation<'static, FutureStart<T, E, R, P>>,
    /// Pre-held native-context entry and restore ownership for cleanup execution.
    instrumentation: crate::internal::runtime_storage::InstrumentationReservation<(), E>,
    /// Pre-held context for cleanup completion and native-context restoration.
    finish_context: Context,
    /// Pre-held context for the cleanup invocation transition.
    step_context: Context,
    /// Original operation outcome preserved while cleanup failures are appended.
    primary: Option<crate::resource::PrimaryCarrier<E>>,
    /// Type-matched cleanup invocation shim used by the reserved future-release path.
    invoke: InvokeFuture<T, E, R, P>,
}
/// Typed native cleanup invocation shim for the concrete future and resource owners.
type InvokeFuture<T, E, R, P> = fn(
    &crate::memory::ErasedSharedFrame,
    T,
    Arc<R>,
    crate::NativeContext,
    Option<&crate::resource::PrimaryCarrier<E>>,
) -> Result<P, Defect>;

/// Owned resource and reserved controls passed into the concrete cleanup-future factory.
struct FutureStart<
    T: Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    P: Future<Output = Exit<(), E>> + Send + 'static,
> {
    /// Acquired value moved into the concrete cleanup factory exactly once.
    resource: T,
    /// Canonical ownership retained until this operation settles or is abandoned.
    owner: crate::memory::ErasedSharedFrame,
    /// Retained application environment passed into acquisition or cleanup.
    environment: Arc<R>,
    /// Execution context retained for cleanup dispatch and outcome publication.
    context: crate::NativeContext,
    /// Pre-admitted pending/completion ownership used to start cleanup without a late claim.
    reservation: crate::internal::runtime_storage::FutureReservation<P, (), E>,
    /// One-shot continuation invoked after this operation's settlement work completes.
    finish: Finish<(), E>,
    /// Original operation outcome preserved while cleanup failures are appended.
    primary: Option<crate::resource::PrimaryCarrier<E>>,
    /// Type-matched cleanup invocation shim used by the reserved future-release path.
    invoke: InvokeFuture<T, E, R, P>,
}
impl<
    T: Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    P: Future<Output = Exit<(), E>> + Send + 'static,
> Consume<(), Step> for FutureStart<T, E, R, P>
{
    /// Takes and invalidates the owned resource before release dispatch or synchronous abandonment; repeated release cannot recover a second value.
    fn consume(self, (): ()) -> Step {
        self.reservation.start_try(
            move || {
                (self.invoke)(
                    &self.owner,
                    self.resource,
                    self.environment,
                    self.context,
                    self.primary.as_ref(),
                )
            },
            self.finish,
        )
    }
}
impl<
    T: Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    P: Future<Output = Exit<(), E>> + Send + 'static,
> Consume<Finish<(), E>, Step> for FutureOperation<T, E, R, P>
{
    /// Takes and invalidates the owned resource before release dispatch or synchronous abandonment; repeated release cannot recover a second value.
    fn consume(self, finish: Finish<(), E>) -> Step {
        let context = self.step_context;
        let (finish, tag) = self.instrumentation.finish(finish, self.finish_context);
        let step = match self.value.invalidate() {
            Some(resource) => Step::More(Once::prepared(
                self.start,
                FutureStart {
                    resource,
                    owner: self.owner,
                    environment: self.environment,
                    context: self.context,
                    reservation: self.reservation,
                    finish,
                    invoke: self.invoke,
                    primary: self.primary,
                },
            )),
            None => self.reservation.complete(
                Exit::Die(LibraryDefect::ResourceReleasedTwice.into()),
                finish,
            ),
        };
        runtime::instrument_step_reserved(step, context, tag)
    }
}
/// Invokes the concrete native release factory using already-reserved pending and completion storage.
fn invoke_future_release<T, E, R, F, P>(
    owner: &crate::memory::ErasedSharedFrame,
    value: T,
    environment: Arc<R>,
    context: crate::NativeContext,
    primary: Option<&crate::resource::PrimaryCarrier<E>>,
) -> Result<P, Defect>
where
    T: Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: for<'a> Fn(T, PrimaryOutcomeRef<'a, E>, Arc<R>, crate::NativeContext) -> P
        + Send
        + Sync
        + 'static,
    P: Future<Output = Exit<(), E>> + Send + 'static,
{
    // SAFETY: these dispatch pointers are installed only with FutureRecipe<F>.
    let recipe = unsafe { owner.typed_ref_unchecked::<FutureRecipe<F>>() };
    match primary {
        Some(primary) => {
            primary.inspect(|primary| (recipe.release)(value, primary, environment, context))
        }
        None => Ok((recipe.release)(
            value,
            PrimaryOutcomeRef::Succeeded,
            environment,
            context,
        )),
    }
}
/// Constructs native release ownership from the typed factory and selected execution captures.
fn make_future_release<T, E, R, F, P>(
    owner: &crate::memory::ErasedSharedFrame,
    value: T,
    primary: PrimaryOutcomeRef<'_, E>,
    environment: Arc<R>,
    context: Context,
) -> Release<E, R>
where
    T: Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: for<'a> Fn(T, PrimaryOutcomeRef<'a, E>, Arc<R>, crate::NativeContext) -> P
        + Send
        + Sync
        + 'static,
    P: Future<Output = Exit<(), E>> + Send + 'static,
{
    // SAFETY: these dispatch pointers are installed only with FutureRecipe<F>.
    let recipe = unsafe { owner.typed_ref_unchecked::<FutureRecipe<F>>() };
    let pending = (recipe.release)(
        value,
        primary,
        environment,
        crate::NativeContext::from_context(context),
    );
    crate::effect_resource! {release_exit_future; body: move |_| pending,}
}
/// Reserves native release invocation, future, and context-restoration controls before acquisition.
fn reserve_future_release<T, E, R, F, P>(
    owner: &crate::memory::ErasedSharedFrame,
    value: ResourceValue<T>,
    environment: Arc<R>,
    context: Context,
    panic: Option<crate::PreparedPanicReservation>,
    primary: Option<crate::resource::PrimaryCarrier<E>>,
    callbacks: &crate::memory::FramePool<'static>,
) -> Result<Registered<E>, MemoryError>
where
    T: Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: for<'a> Fn(T, PrimaryOutcomeRef<'a, E>, Arc<R>, crate::NativeContext) -> P
        + Send
        + Sync
        + 'static,
    P: Future<Output = Exit<(), E>> + Send + 'static,
{
    let owner = owner.try_clone()?;
    let finish_context = context.try_capture()?;
    let step_context = context.try_capture()?;
    let guard = value.try_clone()?;
    let abandon = value.try_clone()?;
    let operation = callbacks.reserve::<Settlement<FutureOperation<T, E, R, P>, Guard<T>>>()?;
    let abandon_frame = callbacks.reserve::<Abandoned<T>>()?;
    let pool = context.frames().ok_or(MemoryError::MissingRuntimeStorage)?;
    let reservation =
        crate::internal::runtime_storage::FutureReservation::<P, (), E>::reserve(pool)?
            .with_panic(panic);
    let start = pool.reserve::<FutureStart<T, E, R, P>>()?;
    let instrumentation =
        crate::internal::runtime_storage::InstrumentationReservation::<(), E>::reserve(pool)?;
    Ok(Registered::from_prepared_settlement(
        operation,
        Settlement {
            operation: FutureOperation {
                value,
                owner,
                environment,
                context: crate::NativeContext::from_context(context),
                reservation,
                start,
                instrumentation,
                finish_context,
                step_context,
                invoke: invoke_future_release::<T, E, R, F, P>,
                primary,
            },
            guard: Guard { value: guard },
        },
        abandon_frame,
        Abandoned { value: abandon },
    ))
}

/// Builds the ordinary resource releaser over the same pre-admitted native cleanup protocol.
pub fn releaser<T, E, R, F, P>(
    storage: &crate::EffectConstruction<R, E>,
    release: F,
) -> Releaser<T, E, R>
where
    T: Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: for<'a> Fn(T, PrimaryOutcomeRef<'a, E>, Arc<R>, crate::NativeContext) -> P
        + Send
        + Sync
        + 'static,
    P: Future<Output = Exit<(), E>> + Send + 'static,
{
    match storage.recipes.reserve::<FutureRecipe<F>>() {
        Ok(frame) => Releaser::Regional {
            owner: frame
                .initialize_shared(FutureRecipe { release })
                .into_erased(),
            make: make_future_release::<T, E, R, F, P>,
            reserve: reserve_future_release::<T, E, R, F, P>,
            on_capacity: storage.on_capacity,
        },
        Err(error) => Releaser::Refused(error, storage.on_capacity),
    }
}
