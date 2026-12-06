//! Acquisition, use, and awaited release of scoped resources.
mod primary;
pub use primary::PrimaryCarrier;

use crate::LibraryDefect;
use crate::internal::destruction::FlatDrop;
use crate::internal::outcome;
use crate::internal::runtime::{self, Context, Finish, Step};
use crate::internal::workflow::{self, Workflow};
use crate::scope::{Registered, Scope};
use crate::{Cancellation, Defect, Effect, Exit, PrimaryOutcomeRef};
use futures_util::FutureExt;
use std::future::Future;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::{Arc, RwLock};

/// Awaited, single-use cleanup. Its factories can consume an owned resource
/// without requiring Clone or constructing a reusable future around it.
#[must_use = "a release must be returned to its resource binding"]
///
/// # Type parameters
/// - `E`: Domain-error type. Bound or type: `Send + 'static`.
/// - `R`: Environment type. Bound or type: `Send + Sync + 'static = ()`.
pub struct Release<E: Send + 'static, R: Send + Sync + 'static = ()> {
    workflow: Workflow<(), E, R>,
}

impl<E: Send + 'static, R: Send + Sync + 'static> Release<E, R> {
    /// Describe a single-use synchronous release callback for an owned resource.
    ///
    /// # Type parameters
    /// - `E`: Domain-error type. Bound: `Send + 'static`.
    /// - `R`: Environment type. Bound: `Send + Sync + 'static`.
    ///
    /// # Parameters
    /// - `callback` (`impl FnOnce() + Send + 'static`): The callback invoked by this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn sync(callback: impl FnOnce() + Send + 'static) -> Self {
        Self::try_sync(move || {
            callback();
            Ok(())
        })
    }

    /// Describe a single-use synchronous release that can return an expected error.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bound: `Send + Sync + 'static`.
    /// - `E`: Domain-error type.
    ///
    /// # Parameters
    /// - `callback` (`impl FnOnce() -> Result<(), E> + Send + 'static`): The callback invoked by this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn try_sync(callback: impl FnOnce() -> Result<(), E> + Send + 'static) -> Self {
        Self {
            workflow: Workflow::new(move |_, _, finish| {
                let result = catch_unwind(AssertUnwindSafe(callback));
                runtime::finish(
                    finish,
                    match result {
                        Ok(Ok(())) => Exit::Success(()),
                        Ok(Err(error)) => Exit::Fail(error),
                        Err(panic) => Exit::Die(Defect::from_panic(panic)),
                    },
                )
            }),
        }
    }

    /// Create a single-use release from a future factory, preserving resource ownership.
    ///
    /// # Type parameters
    /// - `E`: Domain-error type. Bound: `Send + 'static`.
    /// - `R`: Environment type. Bound: `Send + Sync + 'static`.
    /// - `F`: Bounds: `Future<Output = ()> + Send + 'static`.
    ///
    /// # Parameters
    /// - `factory` (`impl FnOnce(Cancellation) -> F + Send + 'static`): Factory invoked to create fresh data for an execution.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn from_future<F: Future<Output = ()> + Send + 'static>(
        factory: impl FnOnce(Cancellation) -> F + Send + 'static,
    ) -> Self {
        Self::try_future(move |token| async move {
            factory(token).await;
            Ok(())
        })
    }

    /// Create a single-use fallible release from a future factory.
    ///
    /// # Type parameters
    /// - `E`: Domain-error type. Bound: `Send + 'static`.
    /// - `R`: Environment type. Bound: `Send + Sync + 'static`.
    /// - `F`: Bounds: `Future<Output = Result<(), E>> + Send + 'static`.
    ///
    /// # Parameters
    /// - `factory` (`impl FnOnce(Cancellation) -> F + Send + 'static`): Factory invoked to create fresh data for an execution.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn try_future<F: Future<Output = Result<(), E>> + Send + 'static>(
        factory: impl FnOnce(Cancellation) -> F + Send + 'static,
    ) -> Self {
        Self {
            workflow: Workflow::new(move |_, context, finish| {
                match catch_unwind(AssertUnwindSafe(|| factory(context.cancellation))) {
                    Err(panic) => runtime::finish(finish, Exit::Die(Defect::from_panic(panic))),
                    Ok(pending) => Step::suspended(Box::pin(async move {
                        let result = AssertUnwindSafe(pending).catch_unwind().await;
                        runtime::finish(
                            finish,
                            match result {
                                Ok(Ok(())) => Exit::Success(()),
                                Ok(Err(error)) => Exit::Fail(error),
                                Err(panic) => Exit::Die(Defect::from_panic(panic)),
                            },
                        )
                    })),
                }
            }),
        }
    }

    /// Adapt an existing Effect while preserving its typed outcome channels.
    ///
    /// # Type parameters
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `program` (`Effect<(), E, R>`): Lazy Effect description executed or transformed here.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn from_effect(program: Effect<(), E, R>) -> Self {
        Self {
            workflow: Workflow::new(move |env, context, finish| {
                program.execute(env, context, finish)
            }),
        }
    }

    /// # Type parameters
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    ///
    /// # Parameters
    /// - `env` (`Arc<R>`): The environment supplying this operation's capabilities.
    /// - `context` (`Context`): Execution context carrying cancellation, scope, and trace state.
    /// - `finish` (`Finish<(), E>`): Continuation receiving the complete terminal outcome.
    ///
    /// # Returns
    /// Type: `Step`.
    pub(crate) fn execute(self, env: Arc<R>, context: Context, finish: Finish<(), E>) -> Step {
        self.workflow.execute(env, context, finish)
    }
}

/// Access handle valid only until the binding's body finishes. Retaining or
/// returning this handle does not extend the underlying resource lifetime.
///
/// # Type parameters
/// - `T`: Value or item type.
pub struct ResourceValue<T> {
    value: ValueStorage<T>,
}

enum ValueStorage<T> {
    Ordinary(Arc<RwLock<Option<T>>>),
    Regional {
        owner: crate::memory::ErasedSharedFrame,
        project: fn(&crate::memory::ErasedSharedFrame) -> &RwLock<Option<T>>,
    },
}

impl<T> ResourceValue<T> {
    /// Retain this resource generation with checked regional owner admission.
    ///
    /// # Errors
    ///
    /// Returns a memory refusal if regional ownership cannot be retained.
    /// The original handle and its recorded value remain unchanged.
    pub fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            value: match &self.value {
                ValueStorage::Ordinary(value) => ValueStorage::Ordinary(Arc::clone(value)),
                ValueStorage::Regional { owner, project } => ValueStorage::Regional {
                    owner: owner.try_clone()?,
                    project: *project,
                },
            },
        })
    }
    fn cell(&self) -> &RwLock<Option<T>> {
        match &self.value {
            ValueStorage::Ordinary(value) => value,
            ValueStorage::Regional { owner, project } => project(owner),
        }
    }
    pub(crate) fn install(&self, value: T) {
        let previous = self
            .cell()
            .write()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .replace(value);
        drop(previous);
    }

    ///
    /// # Type parameters
    /// - `T`: Value or item type.
    ///
    /// # Parameters
    /// - `value` (`T`): Value read, transformed, encoded, or stored by this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    const fn ordinary(value: Arc<RwLock<Option<T>>>) -> Self {
        Self {
            value: ValueStorage::Ordinary(value),
        }
    }

    /// Synchronous, short access. A borrowed reference cannot escape this call.
    /// Never wait for resource release while inside this callback.
    ///
    /// # Type parameters
    /// - `A`: Application value type.
    /// - `T`: Value or item type.
    ///
    /// # Parameters
    /// - `access` (`impl FnOnce(&T) -> A`): The access supplied to this operation.
    ///
    /// # Returns
    /// Type: `Result<A, Defect>`.
    ///
    /// # Errors
    ///
    /// Returns `ResourceScopeEnded` if the resource has been invalidated.
    /// The access callback runs only while the value is present under its read gate.
    pub fn with<A>(&self, access: impl FnOnce(&T) -> A) -> Result<A, Defect> {
        let value = self
            .cell()
            .read()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        value.as_ref().map_or_else(
            || Err(Defect::from(LibraryDefect::ResourceScopeEnded)),
            |value| Ok(access(value)),
        )
    }

    ///
    /// # Type parameters
    /// - `T`: Value or item type.
    ///
    /// # Returns
    /// Type: `Option<T>`.
    /// Returns the value when present, or `None`.
    pub(crate) fn invalidate(&self) -> Option<T> {
        self.cell()
            .write()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take()
    }
}

impl<T: Send + Sync + 'static> ResourceValue<T> {
    pub(crate) fn regional(
        frame: crate::memory::FrameReservation<'static, RwLock<Option<T>>>,
    ) -> Self {
        Self {
            value: ValueStorage::Regional {
                owner: frame.initialize_shared(RwLock::new(None)).into_erased(),
                project: |owner| {
                    // SAFETY: this dispatch pointer is installed only alongside
                    // the frame initialized above with RwLock<Option<T>>.
                    unsafe { owner.typed_ref_unchecked::<RwLock<Option<T>>>() }
                },
            },
        }
    }

    /// Effectful access reports a closed handle as a defect. Copy owned data
    /// while inside the callback; references cannot cross an async suspension.
    ///
    /// # Type parameters
    /// - `A`: Application value type. Additional bound: `Send + 'static`.
    /// - `E`: Domain-error type. Additional bound: `Send + 'static`.
    /// - `R`: Environment type. Additional bound: `Send + Sync + 'static`.
    /// - `T`: Value or item type.
    ///
    /// # Parameters
    /// - `access` (`impl Fn(&T) -> A + Send + Sync + 'static`): The access supplied to this operation.
    ///
    /// # Returns
    /// Type: `Effect<A, E, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn access<A, E, R>(
        &self,
        storage: &crate::EffectConstruction<R, E>,
        access: impl Fn(&T) -> A + Send + Sync + 'static,
    ) -> Effect<A, E, R>
    where
        A: Send + 'static,
        E: Send + 'static,
        R: Send + Sync + 'static,
    {
        let handle = match self.try_clone() {
            Ok(handle) => handle,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        Effect::new_in(storage, move |_, _, finish| {
            let result = match handle.with(&access) {
                Ok(value) => Exit::Success(value),
                Err(defect) => Exit::Die(defect),
            };
            finish.call(result).unwrap_or(Step::Done)
        })
        .with_empty_cleanup()
    }
}

// Abandonment cannot await release, but must invalidate every escaped handle
// and relinquish the owned value. Run/scope guards report ownership loss.
/// Typed resource owner used by resource.
///
/// # Type parameters
/// - `T`: Value or item type.
struct ResourceOwner<T> {
    handle: ResourceValue<T>,
}

impl<T> ResourceOwner<T> {
    ///
    /// # Type parameters
    /// - `T`: Value or item type.
    ///
    /// # Parameters
    /// - `handle` (`ResourceValue<T>`): Owned or borrowed capability handle kept live through this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    const fn new(handle: ResourceValue<T>) -> Self {
        Self { handle }
    }

    ///
    /// # Type parameters
    /// - `T`: Value or item type.
    ///
    /// # Returns
    /// Type: `Option<T>`.
    /// Returns the value when present, or `None`.
    fn take(&self) -> Option<T> {
        self.handle.invalidate()
    }
}

impl<T> Drop for ResourceOwner<T> {
    ///
    /// # Returns
    /// Type: `()`.
    fn drop(&mut self) {
        drop(self.take());
    }
}

type OrdinaryRelease<T, E, R> =
    Arc<dyn for<'a> Fn(T, PrimaryOutcomeRef<'a, E>) -> Release<E, R> + Send + Sync>;
type RegionalMake<T, E, R> = for<'a> fn(
    &crate::memory::ErasedSharedFrame,
    T,
    PrimaryOutcomeRef<'a, E>,
    Arc<R>,
    Context,
) -> Release<E, R>;
type RegionalReserve<T, E, R> = fn(
    &crate::memory::ErasedSharedFrame,
    ResourceValue<T>,
    Arc<R>,
    Context,
    Option<crate::PreparedPanicReservation>,
    Option<PrimaryCarrier<E>>,
    &crate::memory::FramePool<'static>,
) -> Result<Registered<E>, crate::memory::MemoryError>;

/// Release recipe ownership, including regional construction and preserved admission refusal.
pub enum Releaser<T: Send + Sync + 'static, E: Send + 'static, R: Send + Sync + 'static> {
    /// Shared ordinary callback used to construct a release operation.
    Ordinary(OrdinaryRelease<T, E, R>),
    /// Region-owned callback and reserved registration construction.
    Regional {
        /// Retained physical callback capture.
        owner: crate::memory::ErasedSharedFrame,
        /// Constructs a release using the captured callback.
        make: RegionalMake<T, E, R>,
        /// Reserves registered cleanup ownership before resource use.
        reserve: RegionalReserve<T, E, R>,
        /// Maps actual regional capacity refusal into the domain error.
        on_capacity: fn(crate::memory::MemoryError) -> E,
    },
    /// Construction refusal retained together with its application error mapper.
    Refused(
        crate::memory::MemoryError,
        fn(crate::memory::MemoryError) -> E,
    ),
}
impl<T: Send + Sync + 'static, E: Send + 'static, R: Send + Sync + 'static> Releaser<T, E, R> {
    pub(crate) fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        Ok(match self {
            Self::Ordinary(release) => Self::Ordinary(Arc::clone(release)),
            Self::Regional {
                owner,
                make,
                reserve,
                on_capacity,
            } => Self::Regional {
                owner: owner.try_clone()?,
                make: *make,
                reserve: *reserve,
                on_capacity: *on_capacity,
            },
            Self::Refused(error, mapper) => Self::Refused(*error, *mapper),
        })
    }
    pub(crate) fn make(
        &self,
        value: T,
        primary: PrimaryOutcomeRef<'_, E>,
        environment: Arc<R>,
        context: Context,
    ) -> Release<E, R> {
        match self {
            Self::Ordinary(release) => release(value, primary),
            Self::Regional { owner, make, .. } => make(owner, value, primary, environment, context),
            Self::Refused(error, mapper) => {
                let error = mapper(*error);
                crate::effect_resource! {release_try_sync; body: move || Err(error),}
            }
        }
    }
}
impl<T: Send + Sync + 'static, E: Send + 'static, R: Send + Sync + 'static> Clone
    for Releaser<T, E, R>
{
    fn clone(&self) -> Self {
        match self.try_clone() {
            Ok(release) => release,
            Err(error) => match self {
                Self::Regional { on_capacity, .. } => Self::Refused(error, *on_capacity),
                Self::Ordinary(release) => Self::Ordinary(Arc::clone(release)),
                Self::Refused(error, mapper) => Self::Refused(*error, *mapper),
            },
        }
    }
}

/// Declares acquisition and release together before work begins.
/// The body receives an invalidatable handle, not an escaping `Arc<T>`.
#[must_use = "use the resource binding to establish its release obligation"]
///
/// # Type parameters
/// - `T`: Value or item type. Bound or type: `Send + Sync + 'static`.
/// - `E`: Domain-error type. Bound or type: `Send + 'static`.
/// - `R`: Environment type. Bound or type: `Send + Sync + 'static = ()`.
pub struct ResourceBinding<
    T: Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static = (),
> {
    pub(crate) acquire: Effect<T, E, R>,
    pub(crate) release: Releaser<T, E, R>,
}

/// Admission description bound to the asynchronous macro's existing Scope.
/// Binding it reserves cleanup/registration controls, without starting acquire.
pub struct ResourceAdmission<T: Send + Sync + 'static, E: Send + 'static, R: Send + Sync + 'static>
{
    recipe: AdmissionRecipe<T, E, R>,
}
enum AdmissionRecipe<T: Send + Sync + 'static, E: Send + 'static, R: Send + Sync + 'static> {
    Ready {
        binding: ResourceBinding<T, E, R>,
        storage: crate::EffectConstruction<R, E>,
        cleanup: crate::PreparedCleanupConfig<E>,
    },
    Refused(Effect<crate::AdmittedScopedAcquisition<T, E, R>, E, R>),
}
impl<T: Send + Sync + 'static, E: Send + 'static, R: Send + Sync + 'static>
    ResourceAdmission<T, E, R>
{
    pub(crate) fn into_effect(
        self,
        scope: Scope<E>,
    ) -> Effect<crate::AdmittedScopedAcquisition<T, E, R>, E, R> {
        match self.recipe {
            AdmissionRecipe::Refused(effect) => effect,
            AdmissionRecipe::Ready {
                binding,
                storage,
                cleanup,
            } => {
                let on_capacity = storage.on_capacity;
                Effect::new_in(&storage, move |environment, context, finish| {
                    let scope = match scope.try_clone() {
                        Ok(scope) => scope,
                        Err(error) => {
                            return finish
                                .call(runtime::capacity_failure(on_capacity, error))
                                .unwrap_or(Step::Done);
                        }
                    };
                    let outcome = match crate::scope::prepared::admit_with_ordinary_scope(
                        &binding,
                        scope,
                        &cleanup,
                        environment,
                        context,
                        on_capacity,
                    ) {
                        Ok(admitted) => Exit::Success(admitted),
                        Err(crate::PreparedScopeAdmissionError::Memory(error)) => {
                            runtime::capacity_failure(on_capacity, error)
                        }
                        Err(crate::PreparedScopeAdmissionError::Defect(defect)) => {
                            Exit::Die(defect)
                        }
                    };
                    finish.call(outcome).unwrap_or(Step::Done)
                })
            }
        }
    }
}

impl<T: Send + Sync + 'static, E: Send + 'static, R: Send + Sync + 'static> Clone
    for ResourceBinding<T, E, R>
{
    ///
    /// # Returns
    /// Type: `Self`.
    fn clone(&self) -> Self {
        Self {
            acquire: self.acquire.clone(),
            release: self.release.clone(),
        }
    }
}

impl<T: Send + Sync + 'static, E: Send + 'static, R: Send + Sync + 'static>
    ResourceBinding<T, E, R>
{
    /// Retain acquisition and release ownership with an explicit refusal.
    ///
    /// # Errors
    ///
    /// Returns checked acquisition or release-description ownership refusal.
    /// The original binding remains unchanged and no acquisition runs.
    pub fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        let acquire = self.acquire.try_clone_preserving_refusal()?;
        Ok(Self {
            acquire,
            release: self.release.try_clone()?,
        })
    }
    /// Construct a binding with a concrete cleanup future whose complete working
    /// set can be admitted before resource acquisition.
    pub fn from_future_with_storage<F, P>(
        storage: &crate::EffectConstruction<R, E>,
        acquire: Effect<T, E, R>,
        release: F,
    ) -> Self
    where
        F: for<'a> Fn(T, PrimaryOutcomeRef<'a, E>, Arc<R>, crate::NativeContext) -> P
            + Send
            + Sync
            + 'static,
        P: Future<Output = Exit<(), E>> + Send + 'static,
    {
        let release = crate::scope::prepared::ordinary_releaser(storage, release);
        Self { acquire, release }
    }
    /// Consume an ordinary binding in a regional scope. Ownership and completion
    /// control are reserved before acquisition, with typed capacity refusal.
    pub async fn run_scoped_in_context(
        self,
        scope: crate::PreparedScope<E>,
        native: crate::NativeContext,
        environment: Arc<R>,
        on_capacity: fn(crate::memory::MemoryError) -> E,
    ) -> Exit<ResourceValue<T>, E> {
        crate::scope::prepared::run_ordinary(self, scope, native, environment, on_capacity).await
    }
    /// Construct a `ResourceBinding` from its required inputs and explicit policies.
    ///
    /// # Type parameters
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    /// - `T`: Value or item type.
    ///
    /// # Parameters
    /// - `acquire` (`Effect<T, E, R>`): Description that obtains the resource before its body runs.
    /// - `release` (`impl for<'outcome> Fn(T, PrimaryOutcomeRef<'outcome, E>) -> Release<E, R> + Send + Sync + 'static`): The release supplied to this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn new(
        acquire: Effect<T, E, R>,
        release: impl for<'outcome> Fn(T, PrimaryOutcomeRef<'outcome, E>) -> Release<E, R>
        + Send
        + Sync
        + 'static,
    ) -> Self {
        Self {
            acquire,
            release: Releaser::Ordinary(Arc::new(release)),
        }
    }

    /// Acquire an owned resource lazily, run its body, then execute protected release.
    ///
    /// `use_resource` receives a checked `ResourceValue` handle, not the underlying
    /// payload. Release consumes that payload and receives the body's borrowed primary
    /// outcome. Construction panics, body interruption and release failures preserve
    /// primary/cleanup channels; no payload cloning is required.
    pub fn use_with<A: Send + 'static>(
        self,
        use_resource: impl Fn(ResourceValue<T>) -> Effect<A, E, R> + Send + Sync + 'static,
    ) -> Effect<A, E, R> {
        let use_resource = Arc::new(use_resource);
        workflow::reusable(move || {
            let use_resource = Arc::clone(&use_resource);
            self.clone().bind_run(move |handle| {
                let body = use_resource(handle);
                Workflow::new(move |env, context, finish| body.execute(env, context, finish))
            })
        })
    }

    fn storage_refusal<A: Send + 'static>(
        &self,
        storage: &crate::EffectConstruction<R, E>,
    ) -> Option<Effect<A, E, R>> {
        match &self.release {
            Releaser::Refused(error, mapper) => Some(Effect::capacity_refused(*error, *mapper)),
            Releaser::Ordinary(_) => Some(Effect::construction_refused(
                storage,
                crate::memory::MemoryError::UnsupportedRunContract,
            )),
            Releaser::Regional { .. } => None,
        }
    }

    /// Compose a binding using explicit recipe, scope and cleanup authority.
    /// The callback, scope retirement, acquisition finalizer and typed body
    /// completion are physically admitted before acquisition is polled.
    pub fn use_with_storage<A, F>(
        self,
        storage: &crate::EffectConstruction<R, E>,
        execution: &crate::PreparedScopedExecution<E>,
        use_resource: F,
    ) -> Effect<A, E, R>
    where
        A: Send + 'static,
        F: Fn(ResourceValue<T>) -> Effect<A, E, R> + Send + Sync + 'static,
    {
        if let Some(refusal) = self.storage_refusal(storage) {
            return refusal;
        }
        let callback = match storage.recipes.reserve::<F>() {
            Ok(reservation) => reservation.initialize_shared(use_resource),
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let execution = match execution.try_clone() {
            Ok(execution) => execution,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        // Every terminal cleanup merge below uses this selected ledger. The
        // exposed bound follows its physical tail capacity, including paths
        // that fail before the body publishes an outcome.
        let output_bound = match execution.cleanup_config() {
            Ok(cleanup) => cleanup.retained_entries(),
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let on_capacity = storage.on_capacity;
        crate::effect_future! {exit_with_context;storage:storage,body:move|environment,native:crate::NativeContext| {
            let admitted=(|| {
                let binding=self.try_clone()?;
                Ok::<_,crate::memory::MemoryError>((binding,callback.try_clone()?,execution.try_clone()?))
            })();
            async move {
                let (binding,callback,execution)=match admitted {
                    Ok(admitted)=>admitted,Err(error)=>return runtime::capacity_failure(on_capacity,error),
                };
                let context=match native.admitted(){Ok(context)=>context,Err(error)=>return runtime::capacity_failure(on_capacity,error)};
                let prepare=(|| {
                    let pool=context.frames().ok_or(crate::memory::MemoryError::MissingRuntimeStorage)?;
                    let primary=pool.reserve::<crate::internal::destruction::MetadataLock<Option<Exit<A,E>>>>()?
                        .initialize_shared(crate::internal::destruction::MetadataLock::new(None));
                    let carrier=PrimaryCarrier::new(primary.try_clone()?);
                    let body_primary=primary.try_clone()?;
                    let cleanup=execution.cleanup_config()?.reserve_failures()?;
                    let publish_panic=execution.reserve_panic()?;
                    let cleanup_panic=execution.reserve_panic()?;
                    Ok::<_,crate::memory::MemoryError>((primary,body_primary,carrier,cleanup,publish_panic,cleanup_panic))
                })();
                let (primary,body_primary,carrier,cleanup,publish_panic,cleanup_panic)=match prepare {
                    Ok(prepared)=>prepared,Err(error)=>return runtime::capacity_failure(on_capacity,error),
                };
                let closing=native.run_scoped_neutral(&execution,on_capacity,move|scope,native|async move {
                    let context=match native.admitted(){Ok(context)=>context,Err(error)=>return runtime::capacity_failure(on_capacity,error)};
                    let prepare=(|| {
                        let pool=context.frames().ok_or(crate::memory::MemoryError::MissingRuntimeStorage)?;
                        let terminal=runtime::PreparedNestedReservation::<A,E>::reserve(pool)?;
                        let factory_panic=scope.reserve_panic()?;
                        let publish_panic=scope.reserve_panic()?;
                        Ok::<_,crate::memory::MemoryError>((terminal,factory_panic,publish_panic,context.try_capture()?,context.try_capture()?))
                    })();
                    let (terminal,factory_panic,publish_panic,acquisition_context,body_context)=match prepare {
                        Ok(prepared)=>prepared,Err(error)=>return runtime::capacity_failure(on_capacity,error),
                    };
                    // This lexical scope never escapes to the acquisition or
                    // body factory. Its promised entry cannot be closed/replaced
                    // before commit; rejection cannot invoke release before the
                    // body exit carrier is installed.
                    let acquisition=match crate::scope::prepared::admit_with_prepared_scope(&binding,&scope,Arc::clone(&environment),acquisition_context,on_capacity,Some(carrier)) {
                        Ok(acquisition)=>acquisition,
                        Err(crate::PreparedScopeAdmissionError::Memory(error))=>return runtime::capacity_failure(on_capacity,error),
                        Err(crate::PreparedScopeAdmissionError::Defect(defect))=>return Exit::Die(defect),
                    };
                    let outcome=match acquisition.run().await.into_failure() {
                        Ok(resource)=>{
                            match catch_unwind(AssertUnwindSafe(||(callback.value())(resource))) {
                                Ok(body)=>runtime::evaluate_context_reserved(context,terminal,|finish| {
                                    body.execute(environment,body_context,finish)
                                }).await,
                                Err(payload)=>Exit::Die(runtime::panic_defect(factory_panic,payload)),
                            }
                        }
                        Err(failure)=>failure,
                    };
                    let outcome=match catch_unwind(AssertUnwindSafe(||runtime::publish(outcome,context))) {
                        Ok(outcome)=>outcome,Err(payload)=>Exit::Die(runtime::panic_defect(publish_panic,payload)),
                    };
                    let displaced=body_primary.value().lock().replace(outcome);
                    drop(displaced);
                    Exit::Success(())
                }).await;
                let original=primary.value().lock().take();
                match original {
                    Some(original)=>{
                        let original=match catch_unwind(AssertUnwindSafe(||runtime::publish(original,context))) {
                            Ok(original)=>original,Err(payload)=>Exit::Die(runtime::panic_defect(publish_panic,payload)),
                        };
                        let mut accumulator=crate::PreparedCleanupAccumulator::from_reserved(original,cleanup);
                        if let Err(payload)=catch_unwind(AssertUnwindSafe(||accumulator.append_cleanup(closing))) {
                            accumulator.append_cleanup(Exit::Die(runtime::panic_defect(cleanup_panic,payload)));
                        }
                        accumulator.finish()
                    }
                    None=>match closing.into_failure() {
                        Ok(())=>Exit::Die(LibraryDefect::MissingInterpreterOutcome.into()),
                        Err(failure)=>failure,
                    },
                }
            }
        },}.with_cleanup_bound(Some(output_bound))
    }

    fn refuse_acquisition<A: Send + 'static>(
        &self,
        finish: runtime::Finish<A, E>,
        error: crate::memory::MemoryError,
    ) -> runtime::Step {
        runtime::finish(
            finish,
            runtime::frame_capacity_failure(self.acquire.capacity_mapper(), error),
        )
    }

    fn capture_use_contexts(
        context: &runtime::Context,
        protected: &runtime::Context,
    ) -> Result<(runtime::Context, runtime::Context, runtime::Context), crate::memory::MemoryError>
    {
        Ok((
            context.try_capture()?,
            context.try_capture()?,
            protected.try_capture()?,
        ))
    }

    /// # Type parameters
    /// - `A`: Application value type. Bounds: `Send + 'static`.
    /// - `E`: Domain-error type.
    /// - `R`: Environment type.
    /// - `T`: Value or item type.
    ///
    /// # Parameters
    /// - `use_resource` (`impl FnOnce(ResourceValue<T>) -> Workflow<A, E, R> + Send + 'static`): The use resource supplied to this operation.
    ///
    /// # Returns
    /// Type: `Workflow<A, E, R>`.
    pub(crate) fn bind_run<A: Send + 'static>(
        self,
        use_resource: impl FnOnce(ResourceValue<T>) -> Workflow<A, E, R> + Send + 'static,
    ) -> Workflow<A, E, R> {
        Workflow::new(move |env, context, finish| {
            if let Releaser::Refused(error, mapper) = &self.release {
                return runtime::finish(finish, runtime::capacity_failure(*mapper, *error));
            }
            let protected = match context.try_protected_context() {
                Ok(context) => context,
                Err(error) => {
                    return self.refuse_acquisition(finish, error);
                }
            };
            let contexts = Self::capture_use_contexts(&context, &protected);
            let (acquire_context, release_context, factory_context) = match contexts {
                Ok(contexts) => contexts,
                Err(error) => {
                    return self.refuse_acquisition(finish, error);
                }
            };
            let release = self.release;
            let use_resource = FlatDrop::new(Box::new(use_resource));
            self.acquire.execute(
                Arc::clone(&env),
                acquire_context,
                runtime::continuation(move |acquired| {
                    match acquired.into_failure() {
                        Err(failure) => runtime::finish(finish, failure),
                        Ok(resource) => {
                            // Ownership is installed before checking cancellation
                            // or invoking the user body factory after raw success.
                            let cell = Arc::new(RwLock::new(Some(resource)));
                            let handle = ResourceValue::ordinary(Arc::clone(&cell));
                            let owner = ResourceOwner::new(ResourceValue::ordinary(cell));
                            let release_env = Arc::clone(&env);
                            let after_body = runtime::continuation(move |result| {
                                let result = runtime::publish(result, &release_context);
                                let cleanup = catch_unwind(AssertUnwindSafe(|| {
                                    owner.take().map(|value| {
                                        release.make(
                                            value,
                                            result.primary(),
                                            release_env.clone(),
                                            factory_context,
                                        )
                                    })
                                }));
                                let cleanup = match cleanup {
                                    Ok(Some(cleanup)) => cleanup,
                                    Ok(None) => {
                                        return runtime::finish(
                                            finish,
                                            outcome::append_cleanup(
                                                result,
                                                Exit::Die(Defect::from(
                                                    LibraryDefect::ResourceReleasedTwice,
                                                )),
                                            ),
                                        );
                                    }
                                    Err(panic) => {
                                        return runtime::finish(
                                            finish,
                                            outcome::append_cleanup(
                                                result,
                                                Exit::Die(Defect::from_panic(panic)),
                                            ),
                                        );
                                    }
                                };
                                cleanup.execute(
                                    release_env,
                                    protected,
                                    runtime::continuation(move |cleanup| {
                                        let result = runtime::publish(result, &release_context);
                                        runtime::finish(
                                            finish,
                                            outcome::append_cleanup(result, cleanup),
                                        )
                                    }),
                                )
                            });
                            if context.cancelled() {
                                return runtime::finish(after_body, Exit::Interrupted);
                            }
                            match catch_unwind(AssertUnwindSafe(|| {
                                use_resource.take().map(|use_resource| use_resource(handle))
                            })) {
                                Ok(Some(body)) => body.execute(env, context, after_body),
                                Ok(None) => runtime::finish(
                                    after_body,
                                    Exit::Die(Defect::from(LibraryDefect::ResourceBodyConsumed)),
                                ),
                                Err(panic) => runtime::finish(
                                    after_body,
                                    Exit::Die(Defect::from_panic(panic)),
                                ),
                            }
                        }
                    }
                }),
            )
        })
    }

    /// Acquire a concrete-future binding into an ordinary scope using explicit
    /// recipe and rejection-cleanup authority. All cleanup/control reservations
    /// precede acquisition; a closed scope still awaits exactly one release.
    pub fn acquire_scoped_with_storage(
        self,
        storage: &crate::EffectConstruction<R, E>,
        cleanup: &crate::PreparedCleanupConfig<E>,
        scope: Scope<E>,
    ) -> Effect<ResourceValue<T>, E, R> {
        // Acquisition failures pass through unchanged. After acquisition,
        // rejected-registration cleanup is merged into this selected ledger.
        // These are disjoint terminal paths, so their maximum is the bound;
        // an unknown acquisition bound remains unknown.
        let output_bound = self
            .acquire
            .cleanup_bound()
            .map(|bound| bound.max(cleanup.retained_entries()));
        let cleanup = match cleanup.try_clone() {
            Ok(cleanup) => cleanup,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let on_capacity = storage.on_capacity;
        Effect::new_in(storage, move |environment, context, finish| {
            let scope = match scope.try_clone() {
                Ok(scope) => scope,
                Err(error) => {
                    return finish
                        .call(runtime::capacity_failure(on_capacity, error))
                        .unwrap_or(Step::Done);
                }
            };
            crate::scope::prepared::acquire_with_ordinary_scope(
                &self,
                scope,
                &cleanup,
                environment,
                context,
                finish,
                on_capacity,
            )
        })
        .with_cleanup_bound(output_bound)
    }

    /// Admit ownership and concrete release controls without starting acquire.
    /// The affine token retains this request's environment and native context.
    ///
    /// # Errors
    ///
    /// Returns context-capture, scope, frame, cleanup or release admission
    /// refusal before invoking resource acquisition.
    pub fn admit_scoped_in_context(
        &self,
        storage: &crate::EffectConstruction<R, E>,
        cleanup: &crate::PreparedCleanupConfig<E>,
        scope: Scope<E>,
        environment: Arc<R>,
        native: &crate::NativeContext,
    ) -> Result<crate::AdmittedScopedAcquisition<T, E, R>, crate::PreparedScopeAdmissionError> {
        crate::scope::prepared::admit_with_ordinary_scope(
            self,
            scope,
            cleanup,
            environment,
            native
                .admitted()
                .and_then(runtime::Context::try_capture)
                .map_err(crate::PreparedScopeAdmissionError::Memory)?,
            storage.on_capacity,
        )
    }

    /// Reserve all acquisition and release controls in an explicit prepared
    /// scope without polling acquisition. Dropping the affine token releases
    /// those reservations; run and settle use the existing scope commit engine.
    ///
    /// # Errors
    ///
    /// Returns context-capture, prepared-scope, frame, cleanup or release
    /// admission refusal before invoking resource acquisition.
    pub fn admit_in_prepared_context(
        &self,
        scope: &crate::PreparedScope<E>,
        environment: Arc<R>,
        native: &crate::NativeContext,
        on_capacity: fn(crate::memory::MemoryError) -> E,
    ) -> Result<crate::AdmittedScopedAcquisition<T, E, R>, crate::PreparedScopeAdmissionError> {
        crate::scope::prepared::admit_with_prepared_scope(
            self,
            scope,
            environment,
            native
                .admitted()
                .and_then(runtime::Context::try_capture)
                .map_err(crate::PreparedScopeAdmissionError::Memory)?,
            on_capacity,
            None,
        )
    }

    /// Describe split admission into the asynchronous macro's actual scope.
    /// The resulting affine token may be moved into deferred native work.
    #[must_use]
    pub fn admit_scoped(
        self,
        storage: &crate::EffectConstruction<R, E>,
        cleanup: &crate::PreparedCleanupConfig<E>,
    ) -> ResourceAdmission<T, E, R> {
        let selected = match storage.try_clone() {
            Ok(selected) => selected,
            Err(error) => {
                return ResourceAdmission {
                    recipe: AdmissionRecipe::Refused(Effect::construction_refused(storage, error)),
                };
            }
        };
        let cleanup = match cleanup.try_clone() {
            Ok(cleanup) => cleanup,
            Err(error) => {
                return ResourceAdmission {
                    recipe: AdmissionRecipe::Refused(Effect::construction_refused(storage, error)),
                };
            }
        };
        ResourceAdmission {
            recipe: AdmissionRecipe::Ready {
                binding: self,
                storage: selected,
                cleanup,
            },
        }
    }

    /// Transfer acquisition into scope ownership before publishing a checked handle; construct and execute release in protected cleanup, preserving defects.
    pub(crate) fn acquire_scoped(self, scope: Scope<E>) -> Effect<ResourceValue<T>, E, R> {
        let Some((recipes, mapper)) = scope.authority() else {
            return crate::effect_die! { defect: Defect::from(LibraryDefect::RuntimeStorageRefused), };
        };
        let storage = match crate::effect! { construction; pool: recipes, on_capacity: mapper, } {
            Ok(storage) => storage,
            Err(error) => {
                return crate::effect_fail! { pool: recipes, error: error, on_capacity: mapper, };
            }
        };
        let cleanup = match scope.prepared_handle().map(|prepared| {
            prepared
                .cleanup_config()
                .and_then(crate::PreparedCleanupConfig::try_clone)
        }) {
            Some(Ok(cleanup)) => cleanup,
            Some(Err(error)) => return Effect::construction_refused(&storage, error),
            None => {
                return Effect::construction_refused(
                    &storage,
                    crate::memory::MemoryError::MissingRuntimeStorage,
                );
            }
        };
        self.acquire_scoped_with_storage(&storage, &cleanup, scope)
    }
}

impl<E: Send + 'static, R: Send + Sync + 'static> Release<E, R> {
    /// An owned cleanup future that can preserve several failures and all Exit
    /// families. Factory/poll unwinds become release defects under protection.
    ///
    /// # Type parameters
    /// - `E`: Domain-error type. Bound: `Send + 'static`.
    /// - `R`: Environment type. Bound: `Send + Sync + 'static`.
    /// - `F`: Bounds: `Future<Output = Exit<(), E>> + Send + 'static`.
    ///
    /// # Parameters
    /// - `factory` (`impl FnOnce(Cancellation) -> F + Send + 'static`): Factory invoked to create fresh data for an execution.
    ///
    /// # Returns
    /// Type: `Self`.
    /// Owned prepared cleanup leaf. Pending and completion frames are acquired
    /// from protected run storage before invoking the `FnOnce` factory; capacity
    /// remains explicit and there is no system-future fallback. Description and
    /// mapped-refusal routing still use their disclosed legacy domains.
    pub fn from_prepared_exit_future<F: Future<Output = Exit<(), E>> + Send + 'static>(
        factory: impl FnOnce(Cancellation) -> F + Send + 'static,
        on_capacity: impl FnOnce(crate::memory::MemoryError) -> E + Send + 'static,
    ) -> Self {
        Self {
            workflow: Workflow::new(move |_, context, finish| {
                let failed = move |finish, error| {
                    let outcome = catch_unwind(AssertUnwindSafe(|| on_capacity(error)))
                        .map_or_else(|panic| Exit::Die(Defect::from_panic(panic)), Exit::Fail);
                    runtime::finish(finish, outcome)
                };
                let cancellation = match context.cancellation.try_clone() {
                    Ok(cancellation) => cancellation,
                    Err(error) => return failed(finish, error),
                };
                let Some(pool) = context.frames() else {
                    return failed(finish, crate::memory::MemoryError::MissingRuntimeStorage);
                };
                match crate::internal::runtime_storage::prepare_future(
                    pool,
                    || factory(cancellation),
                    finish,
                ) {
                    Ok(step) => step,
                    Err((error, finish)) => failed(finish, error),
                }
            }),
        }
    }
    /// Existing system-stored owned cleanup future, preserving all Exit families.
    /// Unlike the explicitly prepared companion, this leaf uses its normal domain.
    pub fn from_exit_future<F: Future<Output = Exit<(), E>> + Send + 'static>(
        factory: impl FnOnce(Cancellation) -> F + Send + 'static,
    ) -> Self {
        Self {
            workflow: Workflow::new(move |_, context, finish| {
                Step::suspended(Box::pin(async move {
                    let result = AssertUnwindSafe(async { factory(context.cancellation).await })
                        .catch_unwind()
                        .await
                        .unwrap_or_else(|panic| Exit::Die(Defect::from_panic(panic)));
                    runtime::finish(finish, result)
                }))
            }),
        }
    }
}

/// Adapt an existing Effect cleanup description into a single-use protected release.
/// This conversion does not run cleanup or change expected-error/defect channels.
impl<E: Send + 'static, R: Send + Sync + 'static> From<Effect<(), E, R>> for Release<E, R> {
    /// Preserve the Effect description until protected release execution.
    fn from(program: Effect<(), E, R>) -> Self {
        Self::from_effect(program)
    }
}

#[cfg(test)]
mod storage_tests;
