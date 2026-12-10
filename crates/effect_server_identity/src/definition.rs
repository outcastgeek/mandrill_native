//! Inert Identity definitions and whole-operation lazy native lifts.

use crate::{
    IdentityError,
    authority::{
        AuthorityIdentity, GrantPolicy, IdentityAuthority, IdentityClock, PendingLoginGrant,
        RecentSelfGrant, SelfGrant,
    },
    capabilities::{NativeBackend, StoreSelection},
    components::PreparedPasswordWork,
};
use crate::{effect_future, effect_sync, effect_try_sync, effect_uninterruptible, identity};
use effect::{Effect, Exit, PreparedAdmissionPermit, PreparedProviderAdmission};
use std::{
    future::Future,
    marker::PhantomData,
    num::NonZeroUsize,
    sync::{Arc, Mutex},
};

/// Typed selected native factory.
///
/// It receives the real invocation-scoped backend,
/// explicit native-compatible clock and retained policy generation. Factories
/// preserve selected validators/crypto/session/principal/transport components;
/// they must not reacquire defaults or perform I/O during pure construction.
pub trait IdentityComponents<B: NativeBackend, P>: Send + Sync + 'static {
    /// Actual owned native user/sign-in/role composition used by the workflow.
    type Native: Send + Sync + 'static;
    /// Bind only the invocation's actual store into the selected native services.
    ///
    /// # Errors
    ///
    /// Returns the selected native composition factory error for this backend, clock and policy generation.
    fn construct(
        &self,
        backend: B,
        clock: IdentityClock,
        policies: Arc<P>,
    ) -> Result<Self::Native, IdentityError>;

    /// Reserve selected shared password work before constructing a manager.
    ///
    /// # Errors
    ///
    /// Returns the selected password-work reservation error; implementations without prepared work return `Ok(None)`.
    fn reserve_password_work(&self) -> Result<Option<PreparedPasswordWork>, IdentityError> {
        Ok(None)
    }

    /// Use the already-admitted worker ownership when composing the manager.
    ///
    /// # Errors
    ///
    /// Rejects unsupported supplied work and propagates the selected composition factory error.
    fn construct_with_password_work(
        &self,
        backend: B,
        clock: IdentityClock,
        policies: Arc<P>,
        work: Option<PreparedPasswordWork>,
    ) -> Result<Self::Native, IdentityError> {
        if work.as_ref().is_some_and(PreparedPasswordWork::is_admitted) {
            return Err(IdentityError::WrongConfiguration);
        }
        self.construct(backend, clock, policies)
    }
}
/// Retained application/native configuration and its typed pure composition factory.
pub struct ConfiguredComponents<C, F, N> {
    /// Selected configuration retained once without a blanket Clone requirement.
    configuration: Arc<C>,
    /// Actual factory, called lazily for the invocation-owned store replacement.
    factory: F,
    /// Native result identity without owning/cloning any native request payload.
    native: PhantomData<fn() -> N>,
}
impl<C, F, N> ConfiguredComponents<C, F, N> {
    /// Retain selected components and an extracted pure native factory without I/O.
    pub fn new(configuration: C, factory: F) -> Self {
        Self {
            configuration: Arc::new(configuration),
            factory,
            native: PhantomData,
        }
    }
}
impl<B: NativeBackend, P, C: Send + Sync + 'static, F, N: Send + Sync + 'static>
    IdentityComponents<B, P> for ConfiguredComponents<C, F, N>
where
    F: Fn(Arc<C>, B, IdentityClock, Arc<P>) -> Result<N, IdentityError> + Send + Sync + 'static,
{
    /// The concrete native composition produced by this selected factory.
    type Native = N;
    /// Supply retained component/policy handles and the exact invocation backend.
    fn construct(
        &self,
        backend: B,
        clock: IdentityClock,
        policies: Arc<P>,
    ) -> Result<N, IdentityError> {
        (self.factory)(self.configuration.clone(), backend, clock, policies)
    }
}
/// A retained native factory whose input types are inferred from the installed definition.
///
/// Construction is inert; the same actual invocation backend, clock and policies
/// reach every native operation without boxing or selecting another provider.
pub struct NativeComponents<F, N> {
    /// Reusable caller-owned native constructor.
    factory: F,
    /// Preserve the concrete native service result without storing an instance.
    native: PhantomData<fn() -> N>,
}
impl<B: NativeBackend, P, F, N: Send + Sync + 'static> IdentityComponents<B, P>
    for NativeComponents<F, N>
where
    F: Fn(B, IdentityClock, Arc<P>) -> Result<N, IdentityError> + Send + Sync + 'static,
{
    /// The concrete native composition produced by this selected factory.
    type Native = N;
    /// Invoke the retained pure factory with this execution's exact backend and policies.
    fn construct(
        &self,
        backend: B,
        clock: IdentityClock,
        policies: Arc<P>,
    ) -> Result<N, IdentityError> {
        (self.factory)(backend, clock, policies)
    }
}
/// Typed macro boundary infers native inputs from the selected storage/policy bundle.
#[doc(hidden)]
pub fn definition_with_factory<S, P, M, F, N, E>(
    storage: S,
    factory: F,
    policies: P,
    errors: M,
    clock: IdentityClock,
    grants: GrantPolicy,
    admission: NonZeroUsize,
) -> Result<IdentityDefinition<S, NativeComponents<F, N>, P, M>, IdentityError>
where
    S: StoreSelection,
    P: Send + Sync + 'static,
    M: Fn(IdentityError) -> E + Send + Sync + 'static,
    F: Fn(S::Backend, IdentityClock, Arc<P>) -> Result<N, IdentityError> + Send + Sync + 'static,
    N: Send + Sync + 'static,
{
    IdentityDefinition::new(
        storage,
        NativeComponents {
            factory,
            native: PhantomData,
        },
        policies,
        errors,
        clock,
        grants,
        admission,
    )
}
/// Give an inline pure error role its real IdentityError input during Rust inference.
#[doc(hidden)]
#[must_use]
pub const fn error_mapper<M, E>(mapper: M) -> M
where
    M: Fn(IdentityError) -> E,
{
    mapper
}
#[derive(Clone)]
/// Selected workflow gate: awaited native semaphore or finite prepared admission.
enum WorkflowAdmission {
    /// Awaited ordinary workflow semaphore.
    Ordinary(#[doc = "Selected shared ordinary workflow gate."] Arc<tokio::sync::Semaphore>),
    /// Immediate prepared workflow gate.
    Prepared(
        #[doc = "Selected fixed-capacity workflow admission owner."] Arc<PreparedProviderAdmission>,
    ),
}

/// Owned workflow permit retained until the complete native invocation settles.
enum WorkflowPermit {
    /// Ordinary owned workflow permit.
    Ordinary {
        /// Workflow admission retained until native invocation settlement.
        _permit: tokio::sync::OwnedSemaphorePermit,
    },
    /// Prepared workflow admission permit.
    Prepared {
        /// Workflow admission retained until native invocation settlement.
        _permit: PreparedAdmissionPermit,
    },
}

/// Invocation-scoped backend and workflow permit without reserving password-crypto capacity.
struct ScopedInvocation<B: NativeBackend> {
    /// Fresh invocation-scoped backend retaining diagnostic and storage identity.
    backend: B,
    /// Workflow admission retained until invocation settlement.
    _permit: WorkflowPermit,
}

/// One affine, definition-bound admission for an internal non-password Identity invocation.
/// Owns workflow and invocation-store controls without claiming password-crypto permits.
pub(crate) struct PreparedNonPasswordInvocation<B: NativeBackend> {
    /// Admitted backend and workflow permit awaiting owned input.
    invocation: ScopedInvocation<B>,
    /// Exact definition identity used to reject cross-definition token use.
    identity: Arc<AuthorityIdentity>,
    /// Exact prepared gate identity used to reject unrelated workflow tokens.
    admission: Arc<PreparedProviderAdmission>,
}

/// Invocation-scoped backend, selected password-work token and workflow permit.
struct Invocation<B: NativeBackend> {
    /// Fresh invocation-scoped backend retaining diagnostic and storage identity.
    backend: B,
    /// Optional preadmitted password-worker token consumed by native construction.
    password: Option<PreparedPasswordWork>,
    /// Workflow admission retained until native invocation settlement.
    _permit: WorkflowPermit,
}

/// One affine, definition-bound admission for a prepared Identity invocation.
/// This owns workflow, selected password capacity and invocation-store controls.
pub struct PreparedIdentityInvocation<B: NativeBackend> {
    /// Admitted backend and workflow/worker capacity awaiting owned input.
    invocation: Invocation<B>,
    /// Exact definition identity used to reject cross-definition token use.
    identity: Arc<AuthorityIdentity>,
    /// Exact prepared gate identity used to reject unrelated workflow tokens.
    admission: Arc<PreparedProviderAdmission>,
}

impl WorkflowAdmission {
    /// Acquire the selected workflow gate. Ordinary admission waits for a permit;
    /// prepared admission returns its immediate typed refusal.
    async fn acquire(&self) -> Result<WorkflowPermit, IdentityError> {
        match self {
            Self::Ordinary(semaphore) => semaphore
                .clone()
                .acquire_owned()
                .await
                .map(|permit| WorkflowPermit::Ordinary { _permit: permit })
                .map_err(|_| IdentityError::Configuration("identity admission closed")),
            Self::Prepared(owner) => owner
                .admit()
                .map(|permit| WorkflowPermit::Prepared { _permit: permit })
                .map_err(IdentityError::Admission),
        }
    }
}

/// Inert typed definition retaining native selections and application error mapping.
/// Clone copies configuration handles only; request/credential inputs move per invocation.
pub struct IdentityDefinition<S: StoreSelection, C, P, M> {
    /// D17 storage/capability generation, selected once.
    storage: Arc<S>,
    /// Native manager/component composition selected once.
    components: Arc<C>,
    /// Typed optional policy generation available to every native factory/workflow.
    policies: Arc<P>,
    /// Application-owned typed Identity error mapping.
    errors: Arc<M>,
    /// Private authority retaining one definition generation and explicit freshness.
    authority: IdentityAuthority<S::Backend>,
    /// Explicit shared whole-workflow admission; native manager work limits remain selected separately.
    admission: WorkflowAdmission,
}
impl<S: StoreSelection, C, P, M> Clone for IdentityDefinition<S, C, P, M> {
    /// Retain installed service handles without cloning storage/request/credential values.
    fn clone(&self) -> Self {
        Self {
            storage: self.storage.clone(),
            components: self.components.clone(),
            policies: self.policies.clone(),
            errors: self.errors.clone(),
            authority: self.authority.clone(),
            admission: self.admission.clone(),
        }
    }
}
impl<
    S: StoreSelection,
    C: Send + Sync + 'static,
    P: Send + Sync + 'static,
    M: Send + Sync + 'static,
> IdentityDefinition<S, C, P, M>
{
    /// Select all definition services without acquiring SQL, issuing tickets, reading
    /// the clock or invoking provider callbacks. Actual operations remain lazy.
    ///
    /// # Errors
    ///
    /// Rejects an unsupported admission bound, incompatible backend clock or invalid grant policy.
    pub fn new(
        storage: S,
        components: C,
        policies: P,
        errors: M,
        clock: IdentityClock,
        grants: GrantPolicy,
        admission: NonZeroUsize,
    ) -> Result<Self, IdentityError> {
        if admission.get() > tokio::sync::Semaphore::MAX_PERMITS {
            return Err(IdentityError::Configuration("identity admission bound"));
        }
        let authority = IdentityAuthority::new(storage.backend().clone(), clock, grants)?;
        Ok(Self {
            storage: Arc::new(storage),
            components: Arc::new(components),
            policies: Arc::new(policies),
            errors: Arc::new(errors),
            authority,
            admission: WorkflowAdmission::Ordinary(Arc::new(tokio::sync::Semaphore::new(
                admission.get(),
            ))),
        })
    }
    /// Select prepared controls for all native invocations of this definition.
    /// Admission precedes construction of the invocation-specific native services.
    #[must_use]
    pub fn with_prepared_admission(mut self, owner: Arc<PreparedProviderAdmission>) -> Self {
        self.admission = WorkflowAdmission::Prepared(owner);
        self
    }
    /// Borrow the selected optional capabilities; missing results stay typed.
    pub fn storage(&self) -> &S {
        &self.storage
    }
    /// Retain definition-owned selected service handles for one lazy capability workflow.
    pub(crate) fn retained_storage(&self) -> Arc<S> {
        self.storage.clone()
    }
    /// Borrow exactly the selected policy/component generation.
    pub fn policies(&self) -> &P {
        &self.policies
    }
    /// Borrow private grant issuance/revalidation over this real backend generation.
    pub const fn authority(&self) -> &IdentityAuthority<S::Backend> {
        &self.authority
    }

    /// Reserve the complete selected invocation before decoding request data.
    ///
    /// # Errors
    ///
    /// Rejects ordinary admission and propagates prepared admission or invocation-construction failures.
    pub fn reserve_prepared_invocation(
        &self,
    ) -> Result<PreparedIdentityInvocation<S::Backend>, IdentityError>
    where
        C: IdentityComponents<S::Backend, P>,
    {
        let WorkflowAdmission::Prepared(owner) = &self.admission else {
            return Err(IdentityError::Configuration(
                "prepared identity admission required",
            ));
        };
        let permit = owner.admit().map_err(IdentityError::Admission)?;
        Ok(PreparedIdentityInvocation {
            invocation: self.invocation(WorkflowPermit::Prepared { _permit: permit })?,
            identity: Arc::clone(&self.authority.identity),
            admission: Arc::clone(owner),
        })
    }

    /// Reserve prepared workflow and scoped-store admission without claiming password-crypto permits.
    pub(crate) fn reserve_prepared_non_password_invocation(
        &self,
    ) -> Result<PreparedNonPasswordInvocation<S::Backend>, IdentityError> {
        let WorkflowAdmission::Prepared(owner) = &self.admission else {
            return Err(IdentityError::Configuration(
                "prepared identity admission required",
            ));
        };
        let permit = owner.admit().map_err(IdentityError::Admission)?;
        Ok(PreparedNonPasswordInvocation {
            invocation: self.scoped_invocation(WorkflowPermit::Prepared { _permit: permit })?,
            identity: Arc::clone(&self.authority.identity),
            admission: Arc::clone(owner),
        })
    }

    /// Report whether this definition was configured with prepared workflow admission.
    pub(crate) const fn is_prepared(&self) -> bool {
        matches!(self.admission, WorkflowAdmission::Prepared(_))
    }

    /// Apply the definition's selected pure mapper to an expected Identity error.
    pub(crate) fn map_error<E>(&self, error: IdentityError) -> E
    where
        M: Fn(IdentityError) -> E,
    {
        (self.errors)(error)
    }

    /// Obtain a fresh invocation-scoped backend under a workflow permit without password work.
    fn scoped_invocation(
        &self,
        permit: WorkflowPermit,
    ) -> Result<ScopedInvocation<S::Backend>, IdentityError> {
        let backend = self.storage.backend().try_scoped()?;
        Ok(ScopedInvocation {
            backend,
            _permit: permit,
        })
    }

    /// Accept only a non-password prepared admission minted by this exact definition and gate.
    fn accept_prepared_non_password(
        &self,
        admitted: PreparedNonPasswordInvocation<S::Backend>,
    ) -> Result<ScopedInvocation<S::Backend>, IdentityError> {
        if !Arc::ptr_eq(&admitted.identity, &self.authority.identity)
            || !matches!(&self.admission, WorkflowAdmission::Prepared(owner) if Arc::ptr_eq(owner, &admitted.admission))
        {
            return Err(IdentityError::WrongConfiguration);
        }
        Ok(admitted.invocation)
    }

    /// Run a scoped authority/storage callback without constructing `C::Native` or reserving password permits.
    async fn run_scoped_invocation<A, F, Fut>(
        &self,
        invocation: ScopedInvocation<S::Backend>,
        operation: F,
    ) -> Result<A, IdentityError>
    where
        F: FnOnce(IdentityAuthority<S::Backend>, Arc<P>) -> Fut,
        Fut: Future<Output = Result<A, IdentityError>>,
    {
        let ScopedInvocation { backend, _permit } = invocation;
        let result = operation(
            self.authority.with_backend(backend.clone()),
            Arc::clone(&self.policies),
        )
        .await;
        backend.capture_outcome(result)
    }

    /// Construct native components for a non-password workflow without reserving password-crypto permits.
    async fn run_non_password_invocation<A, F, Fut>(
        &self,
        invocation: ScopedInvocation<S::Backend>,
        operation: F,
    ) -> Result<A, IdentityError>
    where
        C: IdentityComponents<S::Backend, P>,
        F: FnOnce(C::Native, IdentityAuthority<S::Backend>, Arc<P>) -> Fut,
        Fut: Future<Output = Result<A, IdentityError>>,
    {
        let ScopedInvocation { backend, _permit } = invocation;
        let native = self.components.construct_with_password_work(
            backend.clone(),
            self.authority.clock(),
            Arc::clone(&self.policies),
            Some(PreparedPasswordWork::non_password()),
        )?;
        let result = operation(
            native,
            self.authority.with_backend(backend.clone()),
            Arc::clone(&self.policies),
        )
        .await;
        backend.capture_outcome(result)
    }

    /// Reserve optional password capacity and obtain a fresh invocation-scoped backend.
    /// Earlier admissions retire if a subsequent reservation fails.
    fn invocation(&self, permit: WorkflowPermit) -> Result<Invocation<S::Backend>, IdentityError>
    where
        C: IdentityComponents<S::Backend, P>,
    {
        let password = self.components.reserve_password_work()?;
        let backend = self.storage.backend().try_scoped()?;
        Ok(Invocation {
            backend,
            password,
            _permit: permit,
        })
    }

    /// Accept only admission minted by this exact definition and prepared gate.
    /// A mismatched token is rejected before invoking native components.
    fn accept_prepared(
        &self,
        admitted: PreparedIdentityInvocation<S::Backend>,
    ) -> Result<Invocation<S::Backend>, IdentityError> {
        if !Arc::ptr_eq(&admitted.identity, &self.authority.identity)
            || !matches!(&self.admission, WorkflowAdmission::Prepared(owner) if Arc::ptr_eq(owner, &admitted.admission))
        {
            return Err(IdentityError::WrongConfiguration);
        }
        Ok(admitted.invocation)
    }

    /// Construct the selected native components and run one callback while retaining
    /// workflow and password capacity, then restore any captured backend outcome.
    async fn run_invocation<A, F, Fut>(
        &self,
        invocation: Invocation<S::Backend>,
        operation: F,
    ) -> Result<A, IdentityError>
    where
        C: IdentityComponents<S::Backend, P>,
        F: FnOnce(C::Native, IdentityAuthority<S::Backend>, Arc<P>) -> Fut,
        Fut: Future<Output = Result<A, IdentityError>>,
    {
        let Invocation {
            backend,
            password,
            _permit,
        } = invocation;
        let native = self.components.construct_with_password_work(
            backend.clone(),
            self.authority.clock(),
            Arc::clone(&self.policies),
            password,
        )?;
        let result = operation(
            native,
            self.authority.with_backend(backend.clone()),
            Arc::clone(&self.policies),
        )
        .await;
        backend.capture_outcome(result)
    }
    /// Lift one whole native async operation lazily with fresh environment-selected
    /// inputs. Every native store call settles its own transaction; no nested runtime
    /// or cross-business transaction is claimed. Defects/interruption/cleanup are restored.
    pub fn invoke<A, E, R, F, Fut>(&self, operation: F) -> Effect<A, E, R>
    where
        A: Send + 'static,
        E: Send + 'static,
        R: Send + Sync + 'static,
        C: IdentityComponents<S::Backend, P>,
        M: Fn(IdentityError) -> E,
        F: Fn(C::Native, Arc<R>, IdentityAuthority<S::Backend>, Arc<P>) -> Fut
            + Send
            + Sync
            + 'static,
        Fut: Future<Output = Result<A, IdentityError>> + Send + 'static,
    {
        let definition = self.clone();
        let operation = Arc::new(operation);
        effect_uninterruptible! {
            program: effect_future! {
                exit_with_context; body: move |env: Arc<R>, _| {
                    let definition = definition.clone();
                    let operation = operation.clone();
                    async move {
                        let result = async {
                            let invocation =
                                definition.invocation(definition.admission.acquire().await?)?;
                            definition
                                .run_invocation(invocation, |native, authority, policies| {
                                    operation(native, env, authority, policies)
                                })
                                .await
                        }
                        .await;
                        match result {
                            Ok(value) => Exit::Success(value),
                            Err(error) => error
                                .into_exit()
                                .map_error(|error| (definition.errors)(error)),
                        }
                    }
                },
            },
        }
    }
    /// Run a typed native authorization block against this invocation's scoped authority.
    /// Request and resource grants remain minted/revalidated by `IdentityAuthority`;
    /// this adapter only omits the unused native manager from the callback signature.
    pub fn authorize_once<I, A, E, R, F, Fut>(&self, input: I, authorize: F) -> Effect<A, E, R>
    where
        I: Send + 'static,
        A: Send + 'static,
        E: Send + 'static,
        R: Send + Sync + 'static,
        C: IdentityComponents<S::Backend, P>,
        M: Fn(IdentityError) -> E,
        F: Fn(I, IdentityAuthority<S::Backend>, Arc<P>) -> Fut + Send + Sync + 'static,
        Fut: Future<Output = Result<A, IdentityError>> + Send + 'static,
    {
        self.invoke_scoped_once(input, authorize)
    }
    /// Run a one-shot scoped authority/policy operation without constructing `C::Native`
    /// or reserving password-crypto permits.
    pub(crate) fn invoke_scoped_once<I, A, E, R, F, Fut>(
        &self,
        input: I,
        operation: F,
    ) -> Effect<A, E, R>
    where
        I: Send + 'static,
        A: Send + 'static,
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        F: Fn(I, IdentityAuthority<S::Backend>, Arc<P>) -> Fut + Send + Sync + 'static,
        Fut: Future<Output = Result<A, IdentityError>> + Send + 'static,
    {
        let definition = self.clone();
        let pending = Mutex::new(Some((input, operation)));
        effect_uninterruptible! {
            program: effect_future! { exit_with_context; body: move |_: Arc<R>, _| {
                let candidate = pending
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .take();
                let definition = definition.clone();
                async move {
                    let Some((input, operation)) = candidate else {
                        return Exit::Die(effect::Defect::from(
                            effect::LibraryDefect::FutureFactoryConsumed,
                        ));
                    };
                    let result = async {
                        let invocation = definition
                            .scoped_invocation(definition.admission.acquire().await?)?;
                        definition
                            .run_scoped_invocation(invocation, |authority, policies| {
                                operation(input, authority, policies)
                            })
                            .await
                    }
                    .await;
                    match result {
                        Ok(value) => Exit::Success(value),
                        Err(error) => error
                            .into_exit()
                            .map_error(|error| (definition.errors)(error)),
                    }
                }
            }, },
        }
    }
    /// Run a one-shot capability workflow without constructing `C::Native` or reserving password permits.
    pub(crate) fn invoke_scoped_capability_once<I, A, E, R, F, Fut>(
        &self,
        input: I,
        operation: F,
    ) -> Effect<A, E, R>
    where
        I: Send + 'static,
        A: Send + 'static,
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        F: Fn(Arc<S>, I, IdentityAuthority<S::Backend>, Arc<P>) -> Fut + Send + Sync + 'static,
        Fut: Future<Output = Result<A, IdentityError>> + Send + 'static,
    {
        let storage = self.storage.clone();
        self.invoke_scoped_once(input, move |input, authority, policies| {
            operation(storage.clone(), input, authority, policies)
        })
    }
    /// Run a one-shot non-password native workflow without reserving password-crypto permits.
    pub(crate) fn invoke_non_password_once<I, A, E, R, F, Fut>(
        &self,
        input: I,
        operation: F,
    ) -> Effect<A, E, R>
    where
        I: Send + 'static,
        A: Send + 'static,
        E: Send + 'static,
        R: Send + Sync + 'static,
        C: IdentityComponents<S::Backend, P>,
        M: Fn(IdentityError) -> E,
        F: Fn(C::Native, I, IdentityAuthority<S::Backend>, Arc<P>) -> Fut + Send + Sync + 'static,
        Fut: Future<Output = Result<A, IdentityError>> + Send + 'static,
    {
        self.invoke_non_password_once_with(None, input, operation)
    }
    /// Consume a prepared non-password invocation without reserving password-crypto permits.
    pub(crate) fn invoke_non_password_prepared_once<I, A, E, R, F, Fut>(
        &self,
        admission: PreparedNonPasswordInvocation<S::Backend>,
        input: I,
        operation: F,
    ) -> Effect<A, E, R>
    where
        I: Send + 'static,
        A: Send + 'static,
        E: Send + 'static,
        R: Send + Sync + 'static,
        C: IdentityComponents<S::Backend, P>,
        M: Fn(IdentityError) -> E,
        F: Fn(C::Native, I, IdentityAuthority<S::Backend>, Arc<P>) -> Fut + Send + Sync + 'static,
        Fut: Future<Output = Result<A, IdentityError>> + Send + 'static,
    {
        self.invoke_non_password_once_with(Some(admission), input, operation)
    }
    /// Move owned input, callback and optional non-password prepared admission into one lazy run.
    fn invoke_non_password_once_with<I, A, E, R, F, Fut>(
        &self,
        admission: Option<PreparedNonPasswordInvocation<S::Backend>>,
        input: I,
        operation: F,
    ) -> Effect<A, E, R>
    where
        I: Send + 'static,
        A: Send + 'static,
        E: Send + 'static,
        R: Send + Sync + 'static,
        C: IdentityComponents<S::Backend, P>,
        M: Fn(IdentityError) -> E,
        F: Fn(C::Native, I, IdentityAuthority<S::Backend>, Arc<P>) -> Fut + Send + Sync + 'static,
        Fut: Future<Output = Result<A, IdentityError>> + Send + 'static,
    {
        let definition = self.clone();
        let pending = Mutex::new(Some((input, admission, operation)));
        effect_uninterruptible! {
            program: effect_future! { exit_with_context; body: move |_: Arc<R>, _| {
                let candidate = pending
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .take();
                let definition = definition.clone();
                async move {
                    let Some((input, admission, operation)) = candidate else {
                        return Exit::Die(effect::Defect::from(
                            effect::LibraryDefect::FutureFactoryConsumed,
                        ));
                    };
                    let result = async {
                        let invocation = match admission {
                            Some(admitted) => definition.accept_prepared_non_password(admitted)?,
                            None => definition
                                .scoped_invocation(definition.admission.acquire().await?)?,
                        };
                        definition
                            .run_non_password_invocation(
                                invocation,
                                |native, authority, policies| {
                                    operation(native, input, authority, policies)
                                },
                            )
                            .await
                    }
                    .await;
                    match result {
                        Ok(value) => Exit::Success(value),
                        Err(error) => error
                            .into_exit()
                            .map_error(|error| (definition.errors)(error)),
                    }
                }
            }, },
        }
    }
    /// Move one owned credential/request/grant into its single native execution;
    /// repeated execution yields core's consumed-factory defect instead of copying it.
    pub fn invoke_once<I, A, E, R, F, Fut>(&self, input: I, operation: F) -> Effect<A, E, R>
    where
        I: Send + 'static,
        A: Send + 'static,
        E: Send + 'static,
        R: Send + Sync + 'static,
        C: IdentityComponents<S::Backend, P>,
        M: Fn(IdentityError) -> E,
        F: Fn(C::Native, I, IdentityAuthority<S::Backend>, Arc<P>) -> Fut + Send + Sync + 'static,
        Fut: Future<Output = Result<A, IdentityError>> + Send + 'static,
    {
        self.invoke_once_with(None, input, operation)
    }

    /// Consume the exact predecode admission without acquiring a second slot.
    pub fn invoke_prepared_once<I, A, E, R, F, Fut>(
        &self,
        admission: PreparedIdentityInvocation<S::Backend>,
        input: I,
        operation: F,
    ) -> Effect<A, E, R>
    where
        I: Send + 'static,
        A: Send + 'static,
        E: Send + 'static,
        R: Send + Sync + 'static,
        C: IdentityComponents<S::Backend, P>,
        M: Fn(IdentityError) -> E,
        F: Fn(C::Native, I, IdentityAuthority<S::Backend>, Arc<P>) -> Fut + Send + Sync + 'static,
        Fut: Future<Output = Result<A, IdentityError>> + Send + 'static,
    {
        self.invoke_once_with(Some(admission), input, operation)
    }

    /// Move the input, callback and optional prepared token into one lazy invocation.
    /// The existing consumed-factory defect prevents replay of owned credential inputs.
    fn invoke_once_with<I, A, E, R, F, Fut>(
        &self,
        admission: Option<PreparedIdentityInvocation<S::Backend>>,
        input: I,
        operation: F,
    ) -> Effect<A, E, R>
    where
        I: Send + 'static,
        A: Send + 'static,
        E: Send + 'static,
        R: Send + Sync + 'static,
        C: IdentityComponents<S::Backend, P>,
        M: Fn(IdentityError) -> E,
        F: Fn(C::Native, I, IdentityAuthority<S::Backend>, Arc<P>) -> Fut + Send + Sync + 'static,
        Fut: Future<Output = Result<A, IdentityError>> + Send + 'static,
    {
        let definition = self.clone();
        let pending = Mutex::new(Some((input, admission, operation)));
        effect_uninterruptible! {
            program: effect_future! { exit_with_context; body: move |_: Arc<R>, _| {
            let candidate = pending
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take();
            let definition = definition.clone();
            async move {
                let Some((input, admission, operation)) = candidate else {
                    return Exit::Die(effect::Defect::from(
                        effect::LibraryDefect::FutureFactoryConsumed,
                    ));
                };
                let result = async {
                    let invocation = match admission {
                        Some(admitted) => definition.accept_prepared(admitted)?,
                        None => definition.invocation(definition.admission.acquire().await?)?,
                    };
                    definition
                        .run_invocation(invocation, |native, authority, policies| {
                            operation(native, input, authority, policies)
                        })
                        .await
                }
                .await;
                match result {
                    Ok(value) => Exit::Success(value),
                    Err(error) => error
                        .into_exit()
                        .map_error(|error| (definition.errors)(error)),
                }
            }
        }, }, }
    }
    /// Lift an application/native operation over this exact retained D17 selection.
    /// Typed getters preserve explicit absence and actual configuration ownership;
    /// callbacks execute lazily and compose through the existing Effect runtime.
    pub fn invoke_capability_once<I, A, E, R, F, Fut>(
        &self,
        input: I,
        operation: F,
    ) -> Effect<A, E, R>
    where
        I: Send + 'static,
        A: Send + 'static,
        E: Send + 'static,
        R: Send + Sync + 'static,
        C: IdentityComponents<S::Backend, P>,
        M: Fn(IdentityError) -> E,
        F: Fn(Arc<S>, C::Native, I, IdentityAuthority<S::Backend>, Arc<P>) -> Fut
            + Send
            + Sync
            + 'static,
        Fut: Future<Output = Result<A, IdentityError>> + Send + 'static,
    {
        let storage = self.storage.clone();
        identity! {
            identity: self, invoke_once(input),
            native: move |native, input, authority, policies| {
                operation(storage.clone(), native, input, authority, policies)
            },
        }
    }
    /// Execute a public native HTTP service under one invocation-owned native store
    /// and restore its original narrowed SQL outcome. Native protocols with private
    /// codecs, including external pending metadata, can retain those native handlers
    /// while application callbacks select their actual state/mode/router service.
    ///
    /// Move the single native body; copy only HTTP method/URI/version/header metadata.
    /// Arbitrary ticket/user extensions are not forwarded as authentication evidence.
    /// The callback receives current private authority and selected policy handles;
    /// any host external-evidence resolver remains an explicit trusted application service.
    /// Render the result with Server `Reply::native`, preserving its original body.
    /// Native handler work must settle before returning; streaming application work
    /// follows Server's existing owned-body Effect integration instead.
    pub fn native_http<E, R, F, Fut>(
        &self,
        request: effect_server::Request,
        operation: F,
    ) -> Effect<http::Response<axum::body::Body>, E, R>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        C: IdentityComponents<S::Backend, P>,
        M: Fn(IdentityError) -> E,
        F: Fn(
                C::Native,
                http::Request<axum::body::Body>,
                IdentityAuthority<S::Backend>,
                Arc<P>,
            ) -> Fut
            + Send
            + Sync
            + 'static,
        Fut: Future<Output = Result<http::Response<axum::body::Body>, IdentityError>>
            + Send
            + 'static,
    {
        let operation = Arc::new(operation);
        identity! {
            identity: self, invoke_once(request),
            native: move |native, request, authority, policies| {
                let operation = operation.clone();
                async move {
                    let method = request.method().clone();
                    let uri = request.uri().clone();
                    let version = request.version();
                    let headers = request.headers().clone();
                    request
                        .with_native_body(move |body| async move {
                            let mut request = http::Request::new(body);
                            *request.method_mut() = method;
                            *request.uri_mut() = uri;
                            *request.version_mut() = version;
                            *request.headers_mut() = headers;
                            Ok(operation(native, request, authority, policies).await)
                        })
                        .await
                        .map_err(IdentityError::Input)?
                }
            },
        }
    }
    /// Build a trusted request authentication stage over the selected native access
    /// provider. Invalid/missing proof is false; backend/provider errors remain E.
    /// Only this verified private grant is installed, never arbitrary native ticket extensions.
    pub fn bearer_stage<E, R, T>(
        &self,
        provider: T,
    ) -> impl Fn(effect_server::Request) -> Effect<bool, E, R> + Send + Sync + 'static
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        T: identity_rs::identity::tokens::UserTokenProvider<
                identity_rs::identity::models::IdentityUser,
            > + 'static,
    {
        let definition = self.clone();
        let provider = Arc::new(provider);
        move |request: effect_server::Request| {
            match bearer_header_preflight(&request) {
                BearerHeaderPreflight::Ignore => return effect_sync! { body: || false, },
                BearerHeaderPreflight::Duplicate => {
                    let definition = definition.clone();
                    return effect_try_sync! {
                        body: move || Err(IdentityError::Policy(http::StatusCode::BAD_REQUEST)),
                        on_error: move |error| definition.map_error(error),
                    };
                }
                BearerHeaderPreflight::InvalidUtf8 => {
                    let definition = definition.clone();
                    return effect_try_sync! {
                        body: move || Err(IdentityError::Unauthorized),
                        on_error: move |error| definition.map_error(error),
                    };
                }
                BearerHeaderPreflight::Bearer => {}
            }
            let definition = definition.clone();
            let provider = provider.clone();
            effect_uninterruptible! {
                program: effect_future! {
                exit_with_context; body: move |_: Arc<R>, _| {
                let definition = definition.clone();
                let provider = provider.clone();
                let request = request.try_clone();
                async move {
                    let request = match request {
                        Ok(request) => request,
                        Err(error) => return Exit::Fail((definition.errors)(IdentityError::Input(
                            effect_server::ServerError::Memory(error),
                        ))),
                    };
                    let result = async {
                        let Some(header) = request.headers().get(http::header::AUTHORIZATION) else {
                            return Ok(false);
                        };
                        let text = header.to_str().map_err(|_| IdentityError::Unauthorized)?;
                        let Some((scheme, token)) = text.split_once(' ') else {
                            return Ok(false);
                        };
                        if !scheme.eq_ignore_ascii_case("Bearer") {
                            return Ok(false);
                        }
                        let (grant, user, epoch_before) = match definition
                            .authority
                            .bearer_with_user(provider.as_ref(), token)
                            .await
                        {
                            Ok(Some(verified)) => verified,
                            Ok(None)
                            | Err(IdentityError::Bearer(
                                identity_rs::identity::tokens::BearerTokenError::InvalidToken,
                            )) => return Ok(false),
                            Err(error) => return Err(error),
                        };
                        definition
                            .authority
                            .cache_request_user(&request, user, epoch_before, false);
                        request.insert_extension(grant);
                        Ok(true)
                    }
                    .await;
                    match result {
                        Ok(value) => Exit::Success(value),
                        Err(error) => error
                            .into_exit()
                            .map_error(|error| (definition.errors)(error)),
                    }
                }
            }, }, }
        }
    }
    /// Build the selected native server-backed CSRF stage after trusted authentication.
    /// Safe methods need no mutation proof; unsafe requests install a private request binding.
    pub fn antiforgery_stage<E, R, B>(
        &self,
        browser: B,
    ) -> impl Fn(effect_server::Request) -> Effect<bool, E, R> + Send + Sync + 'static
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        B: identity_rs::identity::axum::browser::BrowserRequestSecurity,
    {
        let definition = self.clone();
        let browser = Arc::new(browser);
        move |request: effect_server::Request| {
            if matches!(
                *request.method(),
                http::Method::GET | http::Method::HEAD | http::Method::OPTIONS
            ) {
                return effect_sync! { body: || true, };
            }
            let definition = definition.clone();
            let browser = browser.clone();
            effect_uninterruptible! {
                program: effect_future! {
                exit_with_context; body: move |_: Arc<R>, _| {
                let definition = definition.clone();
                let browser = browser.clone();
                let request = request.try_clone();
                async move {
                    let request = match request {
                        Ok(request) => request,
                        Err(error) => return Exit::Fail((definition.errors)(IdentityError::Input(
                            effect_server::ServerError::Memory(error),
                        ))),
                    };
                    let result: Result<bool, IdentityError> = async {
                        let actor = request
                            .with_extensions(|extensions| extensions.get::<SelfGrant>().cloned())
                            .ok_or(IdentityError::Unauthorized)?;
                        let proof = definition
                            .authority
                            .protect_request_cached(&actor, &request, browser.as_ref())
                            .await?;
                        request.insert_extension(proof);
                        Ok(true)
                    }
                    .await;
                    match result {
                        Ok(value) => Exit::Success(value),
                        Err(error) => error
                            .into_exit()
                            .map_error(|error| (definition.errors)(error)),
                    }
                }
            }, }, }
        }
    }
}

/// Synchronous header preflight outcome for `IdentityDefinition::bearer_stage`.
enum BearerHeaderPreflight {
    /// Missing header, missing space, or non-Bearer scheme; bypass without boxing.
    Ignore,
    /// Repeated `Authorization` header values.
    Duplicate,
    /// Non-UTF-8 `Authorization` header value.
    InvalidUtf8,
    /// Single UTF-8 `Bearer ...` header ready for async token verification.
    Bearer,
}

/// Inspect `Authorization` header presence and scheme synchronously before boxing.
fn bearer_header_preflight(request: &effect_server::Request) -> BearerHeaderPreflight {
    let mut values = request
        .headers()
        .get_all(http::header::AUTHORIZATION)
        .iter();
    let Some(header) = values.next() else {
        return BearerHeaderPreflight::Ignore;
    };
    if values.next().is_some() {
        return BearerHeaderPreflight::Duplicate;
    }
    let Ok(text) = header.to_str() else {
        return BearerHeaderPreflight::InvalidUtf8;
    };
    let Some((scheme, _)) = text.split_once(' ') else {
        return BearerHeaderPreflight::Ignore;
    };
    if !scheme.eq_ignore_ascii_case("Bearer") {
        return BearerHeaderPreflight::Ignore;
    }
    BearerHeaderPreflight::Bearer
}

/// Owned registration input; password and prepared native credential state are never Debug/Clone.
pub struct RegistrationInput {
    /// Validated application-prepared identity; HTTP callers must not accept trusted confirmation fields.
    pub user: identity_rs::identity::models::IdentityUser,
    /// Fresh secret moved once into native bounded verification/hash work.
    pub password: String,
}
/// Native password sign-in request; no arbitrary assurance/pending proof fields exist.
pub struct LoginInput {
    /// Native selected normalizer resolves this bounded application input.
    pub user_name: String,
    /// Secret moved into this execution only.
    pub password: String,
    /// Explicit selected persistence preference.
    pub persistent: bool,
    /// Explicit selected failed-attempt participation.
    pub lockout_on_failure: bool,
}
/// Native authentication result with privately minted, version-bound workflow authority.
pub enum LoginOutcome {
    /// Native rejected result preserved as the original session value.
    Rejected(
        #[doc = "Original rejected native sign-in session."]
        Arc<identity_rs::identity::SignInSession>,
    ),
    /// Owned primary evidence, never accepted as completed self authority.
    Pending(
        #[doc = "Primary verification evidence awaiting native second-factor completion."]
        PendingLoginGrant,
    ),
    /// Verified completion, current self authority and tighter sensitive freshness.
    Completed {
        /// Original native completion/ticket result retained without payload cloning.
        session: Arc<identity_rs::identity::SignInSession>,
        /// Version-bound ordinary actor grant.
        actor: SelfGrant,
        /// Fresh verification grant unavailable to refresh-only authentication.
        recent: RecentSelfGrant,
    },
}
/// Convert only the real native sign-in outcome; no ticket-to-proof constructor is used.
pub(crate) async fn complete_login<B: NativeBackend>(
    authority: &IdentityAuthority<B>,
    session: identity_rs::identity::SignInSession,
) -> Result<LoginOutcome, IdentityError> {
    let session = Arc::new(session);
    if let Some(completed) = session.completed() {
        let actor = authority.from_completed(completed).await?;
        let recent = authority.recent_from_actor(completed, actor.clone())?;
        return Ok(LoginOutcome::Completed {
            session,
            actor,
            recent,
        });
    }
    if session.pending().is_some() {
        return Ok(LoginOutcome::Pending(authority.pending(session)?));
    }
    Ok(LoginOutcome::Rejected(session))
}
