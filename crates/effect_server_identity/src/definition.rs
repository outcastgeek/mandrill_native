//! Inert Identity definitions and whole-operation lazy native lifts.

use crate::{
    IdentityError,
    authority::{
        AuthorityIdentityOwner, GrantPolicy, IdentityAuthority, IdentityClock, InvocationCache,
        PendingLoginGrant, RecentSelfGrant, SelfGrant,
    },
    capabilities::{NativeBackend, StoreSelection},
    components::PreparedPasswordWork,
    demand::{
        ContextFutureFactory, IdentityOperationDemand, IdentityRecipeDemand, PartitionDemand,
        layout_envelope, max_layout, regional_owner_partition_demand,
        uninterruptible_context_future_demand,
    },
};
use crate::{effect_future, effect_sync, effect_uninterruptible};
use effect::memory::{
    FramePool, MemoryError, MetadataLock, PreparedMemory, RegionAllocator, RegionId, RegionalOwner,
    SharedFrameValue,
};
use effect::{
    Defect, Effect, EffectConstruction, Exit, NativeContext, PreparedAdmissionError,
    PreparedAdmissionPermit, PreparedProviderAdmission,
};
use std::{
    alloc::Layout, future::Future, marker::PhantomData, mem::MaybeUninit, num::NonZeroUsize,
    sync::Arc,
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

/// Startup-provisioned regional backing for [`IdentityDefinition::new_prepared`].
///
/// Supplies the preparation region for definition/authority control owners together
/// with the fixed-capacity workflow admission gate and regional recipe frame pool,
/// avoiding throwaway `tokio::sync::Semaphore` or unnecessary startup `Arc` allocations.
pub struct PreparedIdentityBacking<'a> {
    /// Startup preparation authority for definition and authority control owners.
    pub memory: &'a PreparedMemory<'static>,
    /// Target partition for definition and authority control owners.
    pub region: RegionId,
    /// Fixed-capacity workflow admission owner.
    pub admission: PreparedProviderAdmission,
    /// Regional recipe frame pool for constructing identity `Effect`s.
    pub recipes: FramePool<'static>,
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

/// Typed macro boundary for prepared [`IdentityDefinition::new_prepared`] with inferred native factory.
#[doc(hidden)]
pub fn definition_prepared_with_factory<S, P, M, F, N, E>(
    storage: S,
    factory: F,
    policies: P,
    errors: M,
    clock: IdentityClock,
    grants: GrantPolicy,
    prepared: PreparedIdentityBacking<'_>,
) -> Result<IdentityDefinition<S, NativeComponents<F, N>, P, M>, IdentityError>
where
    S: StoreSelection,
    P: Send + Sync + 'static,
    M: Fn(IdentityError) -> E + Send + Sync + 'static,
    F: Fn(S::Backend, IdentityClock, Arc<P>) -> Result<N, IdentityError> + Send + Sync + 'static,
    N: Send + Sync + 'static,
{
    IdentityDefinition::new_prepared(
        storage,
        NativeComponents {
            factory,
            native: PhantomData,
        },
        policies,
        errors,
        clock,
        grants,
        prepared,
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
/// Selected workflow gate for ordinary definitions: awaited native semaphore or explicit prepared override.
enum WorkflowAdmission {
    /// Awaited ordinary workflow semaphore.
    Ordinary(#[doc = "Selected shared ordinary workflow gate."] Arc<tokio::sync::Semaphore>),
    /// Immediate prepared workflow gate installed via `.with_prepared_admission(...)`.
    Prepared(
        #[doc = "Selected fixed-capacity workflow admission owner."] Arc<PreparedProviderAdmission>,
    ),
}

/// Region-owned control block for [`IdentityDefinition::new_prepared`].
struct PreparedDefinition<C, M> {
    /// Native manager/component composition stored directly in the region owner.
    components: C,
    /// Application-owned typed Identity error mapping stored directly in the region owner.
    errors: M,
    /// Fixed-capacity workflow admission gate (no throwaway `tokio::sync::Semaphore` or `Arc`).
    admission: PreparedProviderAdmission,
    /// Regional recipe frame pool retained for prepared `EffectConstruction`.
    recipes: FramePool<'static>,
    /// Distinct non-ZST field giving this prepared definition's gate a unique live address.
    gate_identity: u8,
}

/// Internal ownership strategy for definition components, error mapper, admission gate, and recipes.
enum DefinitionCore<C, M> {
    /// Ordinary startup ownership preserving [`IdentityDefinition::new`].
    Ordinary {
        /// Native manager/component composition selected once.
        components: Arc<C>,
        /// Application-owned typed Identity error mapping.
        errors: Arc<M>,
        /// Explicit shared whole-workflow admission.
        admission: WorkflowAdmission,
    },
    /// Region-owned prepared startup block eliminating throwaway semaphore and startup `Arc`s.
    Prepared {
        /// Single regional allocation retaining components, error mapper, admission, and recipes.
        owner: RegionalOwner<PreparedDefinition<C, M>, RegionAllocator<'static>>,
        /// Optional explicit admission override installed via `.with_prepared_admission(...)`.
        override_admission: Option<Arc<PreparedProviderAdmission>>,
    },
    /// Deferred ownership refusal recorded when infallible `Clone` could not retain the regional owner.
    Refused(#[doc = "Memory error deferred from infallible clone."] MemoryError),
}

impl<C, M> DefinitionCore<C, M> {
    /// Fallibly retain the core owner without panicking on regional owner-limit exhaustion.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        match self {
            Self::Ordinary {
                components,
                errors,
                admission,
            } => Ok(Self::Ordinary {
                components: Arc::clone(components),
                errors: Arc::clone(errors),
                admission: admission.clone(),
            }),
            Self::Prepared {
                owner,
                override_admission,
            } => Ok(Self::Prepared {
                owner: owner.try_clone()?,
                override_admission: override_admission.clone(),
            }),
            Self::Refused(error) => Err(*error),
        }
    }

    /// Borrow the selected native components or report deferred clone refusal.
    fn components(&self) -> Result<&C, IdentityError> {
        match self {
            Self::Ordinary { components, .. } => Ok(components),
            Self::Prepared { owner, .. } => Ok(&owner.components),
            Self::Refused(error) => Err(IdentityError::Admission(PreparedAdmissionError::Memory(
                *error,
            ))),
        }
    }

    /// Map an expected Identity error through the installed mapper, or preserve deferred clone refusal as a defect.
    fn map_error_exit<A, E>(&self, error: IdentityError) -> Exit<A, E>
    where
        M: Fn(IdentityError) -> E,
    {
        match self {
            Self::Ordinary { errors, .. } => error.into_exit().map_error(|err| (errors)(err)),
            Self::Prepared { owner, .. } => error.into_exit().map_error(|err| (owner.errors)(err)),
            Self::Refused(memory) => Exit::Die(Defect::from(*memory)),
        }
    }

    /// Apply the installed pure mapper when this definition core is live.
    fn try_map_error<E>(&self, error: IdentityError) -> Result<E, MemoryError>
    where
        M: Fn(IdentityError) -> E,
    {
        match self {
            Self::Ordinary { errors, .. } => Ok((errors)(error)),
            Self::Prepared { owner, .. } => Ok((owner.errors)(error)),
            Self::Refused(memory) => Err(*memory),
        }
    }

    /// Report whether prepared workflow admission is installed.
    const fn is_prepared(&self) -> bool {
        matches!(
            self,
            Self::Prepared { .. }
                | Self::Ordinary {
                    admission: WorkflowAdmission::Prepared(_),
                    ..
                }
        )
    }

    /// Acquire the selected workflow gate for an invocation.
    async fn acquire(&self) -> Result<WorkflowPermit, IdentityError>
    where
        C: Sync,
        M: Sync,
    {
        match self {
            Self::Ordinary {
                admission: WorkflowAdmission::Ordinary(semaphore),
                ..
            } => semaphore
                .clone()
                .acquire_owned()
                .await
                .map(|permit| WorkflowPermit::Ordinary { _permit: permit })
                .map_err(|_| IdentityError::Configuration("identity admission closed")),
            Self::Ordinary {
                admission: WorkflowAdmission::Prepared(owner),
                ..
            }
            | Self::Prepared {
                override_admission: Some(owner),
                ..
            } => owner
                .admit()
                .map(|permit| WorkflowPermit::Prepared { _permit: permit })
                .map_err(IdentityError::Admission),
            Self::Prepared {
                owner,
                override_admission: None,
            } => owner
                .admission
                .admit()
                .map(|permit| WorkflowPermit::Prepared { _permit: permit })
                .map_err(IdentityError::Admission),
            Self::Refused(error) => Err(IdentityError::Admission(PreparedAdmissionError::Memory(
                *error,
            ))),
        }
    }

    /// Admit one prepared workflow permit and return its matching gate identity token.
    fn admit_prepared(&self) -> Result<(WorkflowPermit, AdmissionIdentity), IdentityError> {
        match self {
            Self::Ordinary {
                admission: WorkflowAdmission::Ordinary(_),
                ..
            } => Err(IdentityError::Configuration(
                "prepared identity admission required",
            )),
            Self::Ordinary {
                admission: WorkflowAdmission::Prepared(owner),
                ..
            }
            | Self::Prepared {
                override_admission: Some(owner),
                ..
            } => {
                let permit = owner.admit().map_err(IdentityError::Admission)?;
                Ok((
                    WorkflowPermit::Prepared { _permit: permit },
                    AdmissionIdentity::Shared(Arc::clone(owner)),
                ))
            }
            Self::Prepared {
                owner,
                override_admission: None,
            } => {
                let permit = owner.admission.admit().map_err(IdentityError::Admission)?;
                let gate_addr = (&raw const owner.gate_identity) as usize;
                Ok((
                    WorkflowPermit::Prepared { _permit: permit },
                    AdmissionIdentity::Regional(gate_addr),
                ))
            }
            Self::Refused(error) => Err(IdentityError::Admission(PreparedAdmissionError::Memory(
                *error,
            ))),
        }
    }

    /// Check whether an admitted token's gate identity matches this definition's active gate.
    fn matches_admission(&self, admitted: &AdmissionIdentity) -> bool {
        match (self, admitted) {
            (
                Self::Ordinary {
                    admission: WorkflowAdmission::Prepared(owner),
                    ..
                }
                | Self::Prepared {
                    override_admission: Some(owner),
                    ..
                },
                AdmissionIdentity::Shared(token),
            ) => Arc::ptr_eq(owner, token),
            (
                Self::Prepared {
                    owner,
                    override_admission: None,
                },
                AdmissionIdentity::Regional(gate_addr),
            ) => (&raw const owner.gate_identity) as usize == *gate_addr,
            (
                Self::Ordinary { .. } | Self::Prepared { .. } | Self::Refused(_),
                AdmissionIdentity::Shared(_) | AdmissionIdentity::Regional(_),
            ) => false,
        }
    }
}

impl<C, M> Clone for DefinitionCore<C, M> {
    /// Retain core ownership, deferring regional owner-limit exhaustion without panicking.
    fn clone(&self) -> Self {
        self.try_clone().unwrap_or_else(Self::Refused)
    }
}

/// Gate identity fencing a prepared invocation token to its issuing workflow admission owner.
enum AdmissionIdentity {
    /// Explicit shared admission installed via `.with_prepared_admission(...)`.
    Shared(#[doc = "Issuing shared prepared admission owner."] Arc<PreparedProviderAdmission>),
    /// Inline regional gate address inside a live `PreparedDefinition` (paired with live `AuthorityIdentityOwner`).
    Regional(#[doc = "Unique address of the issuing `PreparedDefinition` gate."] usize),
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
    identity: AuthorityIdentityOwner,
    /// Exact prepared gate identity used to reject unrelated workflow tokens.
    admission: AdmissionIdentity,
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
    identity: AuthorityIdentityOwner,
    /// Exact prepared gate identity used to reject unrelated workflow tokens.
    admission: AdmissionIdentity,
}

/// Inert typed definition retaining native selections and application error mapping.
/// Clone copies configuration handles only; request/credential inputs move per invocation.
pub struct IdentityDefinition<S: StoreSelection, C, P, M> {
    /// D17 storage/capability generation, selected once.
    storage: Arc<S>,
    /// Typed optional policy generation available to every native factory/workflow.
    policies: Arc<P>,
    /// Private authority retaining one definition generation and explicit freshness.
    authority: IdentityAuthority<S::Backend>,
    /// Selected components, error mapper, admission gate, and optional regional recipe pool.
    core: DefinitionCore<C, M>,
}
impl<S: StoreSelection, C, P, M> Clone for IdentityDefinition<S, C, P, M> {
    /// Retain installed service handles without cloning storage/request/credential values.
    fn clone(&self) -> Self {
        Self {
            storage: self.storage.clone(),
            policies: self.policies.clone(),
            authority: self.authority.clone(),
            core: self.core.clone(),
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
    /// Exact fresh-partition demand for [`Self::new_prepared`] (one `RegionalOwner` for
    /// prepared definition controls plus one `RegionalOwner` for `IdentityAuthority`).
    ///
    /// # Errors
    /// Returns a layout or arithmetic error if the demand cannot be represented.
    pub fn prepared_partition_demand() -> Result<PartitionDemand, MemoryError> {
        regional_owner_partition_demand::<PreparedDefinition<C, M>>()?
            .checked_add(IdentityAuthority::<S::Backend>::prepared_partition_demand()?)
    }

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
            policies: Arc::new(policies),
            authority,
            core: DefinitionCore::Ordinary {
                components: Arc::new(components),
                errors: Arc::new(errors),
                admission: WorkflowAdmission::Ordinary(Arc::new(tokio::sync::Semaphore::new(
                    admission.get(),
                ))),
            },
        })
    }

    /// Select all definition services over caller-prepared regional storage, admission gate,
    /// and recipe pool without allocating a throwaway `tokio::sync::Semaphore` or unnecessary
    /// startup `Arc`s for components, error mapper, admission owner, or authority identity.
    ///
    /// # Errors
    ///
    /// Rejects incompatible backend clocks, invalid grant policies, or regional allocation failures.
    pub fn new_prepared(
        storage: S,
        components: C,
        policies: P,
        errors: M,
        clock: IdentityClock,
        grants: GrantPolicy,
        prepared: PreparedIdentityBacking<'_>,
    ) -> Result<Self, IdentityError> {
        let authority = IdentityAuthority::new_prepared(
            prepared.memory,
            prepared.region,
            storage.backend().clone(),
            clock,
            grants,
        )?;
        let allocator = prepared
            .memory
            .allocator(prepared.region)
            .map_err(|error| IdentityError::Admission(PreparedAdmissionError::Memory(error)))?;
        let owner = RegionalOwner::try_new_in(
            PreparedDefinition {
                components,
                errors,
                admission: prepared.admission,
                recipes: prepared.recipes,
                gate_identity: 0,
            },
            allocator,
        )
        .map_err(|error| IdentityError::Admission(PreparedAdmissionError::Memory(error)))?;
        Ok(Self {
            storage: Arc::new(storage),
            policies: Arc::new(policies),
            authority,
            core: DefinitionCore::Prepared {
                owner,
                override_admission: None,
            },
        })
    }

    /// Select prepared controls for all native invocations of this definition.
    /// Admission precedes construction of the invocation-specific native services.
    #[must_use]
    pub fn with_prepared_admission(mut self, owner: Arc<PreparedProviderAdmission>) -> Self {
        match &mut self.core {
            DefinitionCore::Ordinary { admission, .. } => {
                *admission = WorkflowAdmission::Prepared(owner);
            }
            DefinitionCore::Prepared {
                override_admission, ..
            } => {
                *override_admission = Some(owner);
            }
            DefinitionCore::Refused(_) => {}
        }
        self
    }

    /// Fallibly retain installed service handles without panicking on regional owner-limit exhaustion.
    ///
    /// # Errors
    /// Returns `MemoryError::OwnerLimit` if the regional definition or authority owner cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            storage: Arc::clone(&self.storage),
            policies: Arc::clone(&self.policies),
            authority: self.authority.try_clone()?,
            core: self.core.try_clone()?,
        })
    }

    /// Borrow the regional recipe frame pool installed by [`Self::new_prepared`], if any.
    #[must_use]
    pub fn recipes(&self) -> Option<&FramePool<'static>> {
        match &self.core {
            DefinitionCore::Prepared { owner, .. } => Some(&owner.recipes),
            DefinitionCore::Ordinary { .. } | DefinitionCore::Refused(_) => None,
        }
    }

    /// Construct a typed [`EffectConstruction`] capability backed by the regional recipe pool
    /// installed by [`Self::new_prepared`].
    ///
    /// # Errors
    /// Returns `MemoryError::MissingRuntimeStorage` if this definition was not constructed with
    /// [`Self::new_prepared`], or the deferred/pool ownership error.
    pub fn construction<E, R>(
        &self,
        on_capacity: fn(MemoryError) -> E,
    ) -> Result<EffectConstruction<R, E>, MemoryError> {
        match &self.core {
            DefinitionCore::Prepared { owner, .. } => {
                effect::effect! { construction; pool: &owner.recipes, on_capacity: on_capacity, }
            }
            DefinitionCore::Ordinary { .. } => Err(MemoryError::MissingRuntimeStorage),
            DefinitionCore::Refused(error) => Err(*error),
        }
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
        let (permit, admission) = self.core.admit_prepared()?;
        let identity = self
            .authority
            .identity
            .try_clone()
            .map_err(|error| IdentityError::Admission(PreparedAdmissionError::Memory(error)))?;
        Ok(PreparedIdentityInvocation {
            invocation: self.invocation(permit)?,
            identity,
            admission,
        })
    }

    /// Reserve prepared workflow and scoped-store admission without claiming password-crypto permits.
    pub(crate) fn reserve_prepared_non_password_invocation(
        &self,
    ) -> Result<PreparedNonPasswordInvocation<S::Backend>, IdentityError> {
        let (permit, admission) = self.core.admit_prepared()?;
        let identity = self
            .authority
            .identity
            .try_clone()
            .map_err(|error| IdentityError::Admission(PreparedAdmissionError::Memory(error)))?;
        Ok(PreparedNonPasswordInvocation {
            invocation: self.scoped_invocation(permit)?,
            identity,
            admission,
        })
    }

    /// Report whether this definition was configured with prepared workflow admission.
    pub(crate) const fn is_prepared(&self) -> bool {
        self.core.is_prepared()
    }

    /// Apply the definition's selected pure mapper to an expected Identity error,
    /// returning the full `Exit` (preserving defects/interruption/cleanup and deferred clone refusal).
    pub(crate) fn map_error_exit<A, E>(&self, error: IdentityError) -> Exit<A, E>
    where
        M: Fn(IdentityError) -> E,
    {
        self.core.map_error_exit(error)
    }

    /// Apply the definition's selected pure mapper when the definition core is live.
    pub(crate) fn try_map_error<E>(&self, error: IdentityError) -> Result<E, MemoryError>
    where
        M: Fn(IdentityError) -> E,
    {
        self.core.try_map_error(error)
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
        self.authority.identity.check_live()?;
        admitted.identity.check_live()?;
        if !self.authority.identity.same_identity(&admitted.identity)
            || !self.core.matches_admission(&admitted.admission)
        {
            return Err(IdentityError::WrongConfiguration);
        }
        Ok(admitted.invocation)
    }

    /// Reserve a regional per-invocation user cache when the backend tracks user epochs.
    fn capture_invocation_cache<E, R>(
        backend: &S::Backend,
        storage: &EffectConstruction<R, E>,
    ) -> Result<InvocationCache, IdentityError> {
        if backend.configuration().identity.user_epoch().is_none() {
            return Ok(InvocationCache::None);
        }
        InvocationCache::capture(storage)
            .map_err(|error| IdentityError::Admission(PreparedAdmissionError::Memory(error)))
    }

    /// Run a scoped authority/storage callback without constructing `C::Native` or reserving password permits.
    async fn run_scoped_invocation<A, E, R, F, Fut>(
        &self,
        storage: &EffectConstruction<R, E>,
        invocation: ScopedInvocation<S::Backend>,
        operation: F,
    ) -> Result<A, IdentityError>
    where
        F: FnOnce(IdentityAuthority<S::Backend>, Arc<P>) -> Fut,
        Fut: Future<Output = Result<A, IdentityError>>,
    {
        let ScopedInvocation { backend, _permit } = invocation;
        let cache = Self::capture_invocation_cache(&backend, storage)?;
        let authority = self
            .authority
            .with_backend_cache(backend.clone(), cache)
            .map_err(|error| IdentityError::Admission(PreparedAdmissionError::Memory(error)))?;
        let result = operation(authority, Arc::clone(&self.policies)).await;
        backend.capture_outcome(result)
    }

    /// Construct native components for a non-password workflow without reserving password-crypto permits.
    async fn run_non_password_invocation<A, E, R, F, Fut>(
        &self,
        storage: &EffectConstruction<R, E>,
        invocation: ScopedInvocation<S::Backend>,
        operation: F,
    ) -> Result<A, IdentityError>
    where
        C: IdentityComponents<S::Backend, P>,
        F: FnOnce(C::Native, IdentityAuthority<S::Backend>, Arc<P>) -> Fut,
        Fut: Future<Output = Result<A, IdentityError>>,
    {
        let ScopedInvocation { backend, _permit } = invocation;
        let cache = Self::capture_invocation_cache(&backend, storage)?;
        let authority = self
            .authority
            .with_backend_cache(backend.clone(), cache)
            .map_err(|error| IdentityError::Admission(PreparedAdmissionError::Memory(error)))?;
        let native = self.core.components()?.construct_with_password_work(
            backend.clone(),
            self.authority.clock(),
            Arc::clone(&self.policies),
            Some(PreparedPasswordWork::non_password()),
        )?;
        let result = operation(native, authority, Arc::clone(&self.policies)).await;
        backend.capture_outcome(result)
    }

    /// Reserve optional password capacity and obtain a fresh invocation-scoped backend.
    /// Earlier admissions retire if a subsequent reservation fails.
    fn invocation(&self, permit: WorkflowPermit) -> Result<Invocation<S::Backend>, IdentityError>
    where
        C: IdentityComponents<S::Backend, P>,
    {
        let password = self.core.components()?.reserve_password_work()?;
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
        self.authority.identity.check_live()?;
        admitted.identity.check_live()?;
        if !self.authority.identity.same_identity(&admitted.identity)
            || !self.core.matches_admission(&admitted.admission)
        {
            return Err(IdentityError::WrongConfiguration);
        }
        Ok(admitted.invocation)
    }

    /// Construct the selected native components and run one callback while retaining
    /// workflow and password capacity, then restore any captured backend outcome.
    async fn run_invocation<A, E, R, F, Fut>(
        &self,
        storage: &EffectConstruction<R, E>,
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
        let cache = Self::capture_invocation_cache(&backend, storage)?;
        let authority = self
            .authority
            .with_backend_cache(backend.clone(), cache)
            .map_err(|error| IdentityError::Admission(PreparedAdmissionError::Memory(error)))?;
        let native = self.core.components()?.construct_with_password_work(
            backend.clone(),
            self.authority.clock(),
            Arc::clone(&self.policies),
            password,
        )?;
        let result = operation(native, authority, Arc::clone(&self.policies)).await;
        backend.capture_outcome(result)
    }

    /// Exact upfront recipe, work, cleanup, and detached-cancellation demand for [`Self::invoke`].
    ///
    /// Includes the retained regional capture of `F` plus the per-invocation user cache frame.
    ///
    /// # Errors
    /// Returns a layout or arithmetic error if the demand cannot be represented.
    pub fn invoke_frame_demand<A, E, R, F, Fut>() -> Result<IdentityOperationDemand, MemoryError>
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
        let factory = build_invoke_factory::<S, C, P, M, A, E, R, F, Fut>(None);
        let extra_layout = max_layout(
            Layout::new::<F>(),
            IdentityAuthority::<S::Backend>::invocation_cache_layout(),
        )?;
        uninterruptible_context_future_demand(&factory, 2, extra_layout)
    }

    /// Lift one whole native async operation lazily with fresh environment-selected
    /// inputs. Every native store call settles its own transaction; no nested runtime
    /// or cross-business transaction is claimed. Defects/interruption/cleanup are restored.
    pub fn invoke<A, E, R, F, Fut>(
        &self,
        storage: &EffectConstruction<R, E>,
        operation: F,
    ) -> Effect<A, E, R>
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
        let definition = match self.try_clone() {
            Ok(definition) => definition,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let run_storage = match storage.try_clone() {
            Ok(cloned) => cloned,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let operation = match storage.capture(operation) {
            Ok(operation) => operation,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let factory = build_invoke_factory(Some((definition, run_storage, operation)));
        effect_uninterruptible! {
            storage: storage,
            program: effect_future! {
                exit_with_context;
                storage: storage,
                body: factory,
            },
        }
    }

    /// Run a typed native authorization block against this invocation's scoped authority.
    /// Request and resource grants remain minted/revalidated by `IdentityAuthority`;
    /// this adapter only omits the unused native manager from the callback signature.
    pub fn authorize_once<I, A, E, R, F, Fut>(
        &self,
        storage: &EffectConstruction<R, E>,
        input: I,
        authorize: F,
    ) -> Effect<A, E, R>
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
        self.invoke_scoped_once(storage, input, authorize)
    }

    /// Exact upfront demand for [`Self::authorize_once`] / scoped one-shot invocations.
    ///
    /// # Errors
    /// Returns a layout or arithmetic error if the demand cannot be represented.
    pub fn invoke_scoped_once_frame_demand<I, A, E, R, F, Fut>()
    -> Result<IdentityOperationDemand, MemoryError>
    where
        I: Send + 'static,
        A: Send + 'static,
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        F: Fn(I, IdentityAuthority<S::Backend>, Arc<P>) -> Fut + Send + Sync + 'static,
        Fut: Future<Output = Result<A, IdentityError>> + Send + 'static,
    {
        let factory = build_invoke_scoped_once_factory::<S, C, P, M, I, A, E, R, F, Fut>(None);
        uninterruptible_context_future_demand(
            &factory,
            1,
            IdentityAuthority::<S::Backend>::invocation_cache_layout(),
        )
    }

    /// Run a one-shot scoped authority/policy operation without constructing `C::Native`
    /// or reserving password-crypto permits.
    pub(crate) fn invoke_scoped_once<I, A, E, R, F, Fut>(
        &self,
        storage: &EffectConstruction<R, E>,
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
        let definition = match self.try_clone() {
            Ok(definition) => definition,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let run_storage = match storage.try_clone() {
            Ok(cloned) => cloned,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let factory = build_invoke_scoped_once_factory(Some((
            definition,
            run_storage,
            MetadataLock::new(Some((input, operation))),
        )));
        effect_uninterruptible! {
            storage: storage,
            program: effect_future! {
                exit_with_context;
                storage: storage,
                body: factory,
            },
        }
    }

    /// Run a one-shot capability workflow without constructing `C::Native` or reserving password permits.
    pub(crate) fn invoke_scoped_capability_once<I, A, E, R, F, Fut>(
        &self,
        storage: &EffectConstruction<R, E>,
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
        let bundle = self.storage.clone();
        self.invoke_scoped_once(storage, input, move |input, authority, policies| {
            operation(bundle.clone(), input, authority, policies)
        })
    }

    /// Exact upfront demand for non-password native invocations (including prepared variants).
    ///
    /// # Errors
    /// Returns a layout or arithmetic error if the demand cannot be represented.
    pub fn invoke_non_password_once_frame_demand<I, A, E, R, F, Fut>()
    -> Result<IdentityOperationDemand, MemoryError>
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
        let factory =
            build_invoke_non_password_once_factory::<S, C, P, M, I, A, E, R, F, Fut>(None);
        uninterruptible_context_future_demand(
            &factory,
            1,
            IdentityAuthority::<S::Backend>::invocation_cache_layout(),
        )
    }

    /// Run a one-shot non-password native workflow without reserving password-crypto permits.
    pub(crate) fn invoke_non_password_once<I, A, E, R, F, Fut>(
        &self,
        storage: &EffectConstruction<R, E>,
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
        self.invoke_non_password_once_with(storage, None, input, operation)
    }

    /// Consume a prepared non-password invocation without reserving password-crypto permits.
    pub(crate) fn invoke_non_password_prepared_once<I, A, E, R, F, Fut>(
        &self,
        storage: &EffectConstruction<R, E>,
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
        self.invoke_non_password_once_with(storage, Some(admission), input, operation)
    }

    /// Move owned input, callback and optional non-password prepared admission into one lazy run.
    fn invoke_non_password_once_with<I, A, E, R, F, Fut>(
        &self,
        storage: &EffectConstruction<R, E>,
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
        let definition = match self.try_clone() {
            Ok(definition) => definition,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let run_storage = match storage.try_clone() {
            Ok(cloned) => cloned,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let factory = build_invoke_non_password_once_factory(Some((
            definition,
            run_storage,
            MetadataLock::new(Some((input, admission, operation))),
        )));
        effect_uninterruptible! {
            storage: storage,
            program: effect_future! {
                exit_with_context;
                storage: storage,
                body: factory,
            },
        }
    }

    /// Exact upfront recipe, work, cleanup, and detached-cancellation demand for
    /// [`Self::invoke_once`] and [`Self::invoke_prepared_once`].
    ///
    /// # Errors
    /// Returns a layout or arithmetic error if the demand cannot be represented.
    pub fn invoke_once_frame_demand<I, A, E, R, F, Fut>()
    -> Result<IdentityOperationDemand, MemoryError>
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
        let factory = build_invoke_once_factory::<S, C, P, M, I, A, E, R, F, Fut>(None);
        uninterruptible_context_future_demand(
            &factory,
            1,
            IdentityAuthority::<S::Backend>::invocation_cache_layout(),
        )
    }

    /// Move one owned credential/request/grant into its single native execution;
    /// repeated execution yields core's consumed-factory defect instead of copying it.
    pub fn invoke_once<I, A, E, R, F, Fut>(
        &self,
        storage: &EffectConstruction<R, E>,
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
        self.invoke_once_with(storage, None, input, operation)
    }

    /// Consume the exact predecode admission without acquiring a second slot.
    pub fn invoke_prepared_once<I, A, E, R, F, Fut>(
        &self,
        storage: &EffectConstruction<R, E>,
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
        self.invoke_once_with(storage, Some(admission), input, operation)
    }

    /// Move the input, callback and optional prepared token into one lazy invocation.
    /// The existing consumed-factory defect prevents replay of owned credential inputs.
    fn invoke_once_with<I, A, E, R, F, Fut>(
        &self,
        storage: &EffectConstruction<R, E>,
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
        let definition = match self.try_clone() {
            Ok(definition) => definition,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let run_storage = match storage.try_clone() {
            Ok(cloned) => cloned,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let factory = build_invoke_once_factory(Some((
            definition,
            run_storage,
            MetadataLock::new(Some((input, admission, operation))),
        )));
        effect_uninterruptible! {
            storage: storage,
            program: effect_future! {
                exit_with_context;
                storage: storage,
                body: factory,
            },
        }
    }

    /// Lift an application/native operation over this exact retained D17 selection.
    /// Typed getters preserve explicit absence and actual configuration ownership;
    /// callbacks execute lazily and compose through the existing Effect runtime.
    pub fn invoke_capability_once<I, A, E, R, F, Fut>(
        &self,
        storage: &EffectConstruction<R, E>,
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
        let bundle = self.storage.clone();
        self.invoke_once(
            storage,
            (bundle, input, operation),
            |native, (bundle, input, operation), authority, policies| {
                operation(bundle, native, input, authority, policies)
            },
        )
    }

    /// Exact upfront demand for [`Self::native_http`].
    ///
    /// # Errors
    /// Returns a layout or arithmetic error if the demand cannot be represented.
    pub fn native_http_frame_demand<E, R, F, Fut>() -> Result<IdentityOperationDemand, MemoryError>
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
        let factory = build_native_http_factory::<S, C, P, M, E, R, F, Fut>(None);
        uninterruptible_context_future_demand(
            &factory,
            1,
            IdentityAuthority::<S::Backend>::invocation_cache_layout(),
        )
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
        storage: &EffectConstruction<R, E>,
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
        let definition = match self.try_clone() {
            Ok(definition) => definition,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let run_storage = match storage.try_clone() {
            Ok(cloned) => cloned,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let factory = build_native_http_factory(Some((
            definition,
            run_storage,
            MetadataLock::new(Some((request, operation))),
        )));
        effect_uninterruptible! {
            storage: storage,
            program: effect_future! {
                exit_with_context;
                storage: storage,
                body: factory,
            },
        }
    }

    /// Exact upfront demand for [`Self::bearer_stage`] covering both the async bearer
    /// verification path (including retained regional capture of `T`) and all synchronous
    /// preflight fast/rejection paths.
    ///
    /// # Errors
    /// Returns a layout or arithmetic error if the demand cannot be represented.
    pub fn bearer_stage_demand<E, R, T>() -> Result<IdentityOperationDemand, MemoryError>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        T: identity_rs::identity::tokens::UserTokenProvider<
                identity_rs::identity::models::IdentityUser,
            > + 'static,
    {
        let factory = build_bearer_stage_factory::<S, C, P, M, E, R, T>(None);
        let async_demand = uninterruptible_context_future_demand(&factory, 1, Layout::new::<T>())?;
        let sync_layout = Effect::<bool, E, R>::sync_execution_layout()?;
        let error_exit_recipe = Layout::new::<(
            MetadataLock<MaybeUninit<Exit<bool, E>>>,
            fn(MemoryError) -> E,
        )>();
        let preflight_demand = IdentityOperationDemand {
            recipe: IdentityRecipeDemand::new(
                2,
                layout_envelope(&[Layout::new::<T>(), error_exit_recipe])?,
            ),
            work_frames: IdentityOperationDemand::SYNC_LEAF_WORK_FRAMES,
            work_layout: sync_layout,
            cleanup_frames: 0,
            cleanup_layout: Layout::new::<()>(),
            detached_cancellations: 0,
        };
        async_demand.union(preflight_demand)
    }

    /// Build a trusted request authentication stage over the selected native access
    /// provider. Invalid/missing proof is false; backend/provider errors remain E.
    /// Only this verified private grant is installed, never arbitrary native ticket extensions.
    pub fn bearer_stage<E, R, T>(
        &self,
        storage: &EffectConstruction<R, E>,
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
        let state = (|| {
            let stage_storage = storage.try_clone()?;
            let provider = stage_storage.capture(provider)?;
            let definition = self.try_clone()?;
            Ok((stage_storage, provider, definition))
        })()
        .map_err(|error| Effect::construction_refused(storage, error));
        move |request: effect_server::Request| {
            let (stage_storage, provider, definition) = match &state {
                Ok(ready) => ready,
                Err(refused) => return refused.clone(),
            };
            match bearer_header_preflight(&request) {
                BearerHeaderPreflight::Ignore => {
                    return effect_sync! { storage: stage_storage, body: || false, };
                }
                BearerHeaderPreflight::Duplicate => {
                    let exit = definition
                        .map_error_exit(IdentityError::Policy(http::StatusCode::BAD_REQUEST));
                    return effect::effect! { from_exit_once; storage: stage_storage, exit: exit, };
                }
                BearerHeaderPreflight::InvalidUtf8 => {
                    let exit = definition.map_error_exit(IdentityError::Unauthorized);
                    return effect::effect! { from_exit_once; storage: stage_storage, exit: exit, };
                }
                BearerHeaderPreflight::Bearer => {}
            }
            let definition = match definition.try_clone() {
                Ok(definition) => definition,
                Err(error) => return Effect::construction_refused(stage_storage, error),
            };
            let provider = match provider.try_clone() {
                Ok(provider) => provider,
                Err(error) => return Effect::construction_refused(stage_storage, error),
            };
            let factory = build_bearer_stage_factory(Some((definition, provider, request)));
            effect_uninterruptible! {
                storage: stage_storage,
                program: effect_future! {
                    exit_with_context;
                    storage: stage_storage,
                    body: factory,
                },
            }
        }
    }

    /// Exact upfront demand for [`Self::antiforgery_stage`] covering both the async browser
    /// verification path (including retained regional capture of `B`) and the safe-method fast path.
    ///
    /// # Errors
    /// Returns a layout or arithmetic error if the demand cannot be represented.
    pub fn antiforgery_stage_demand<E, R, B>() -> Result<IdentityOperationDemand, MemoryError>
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        B: identity_rs::identity::axum::browser::BrowserRequestSecurity,
    {
        let factory = build_antiforgery_stage_factory::<S, C, P, M, E, R, B>(None);
        let async_demand = uninterruptible_context_future_demand(&factory, 1, Layout::new::<B>())?;
        let sync_layout = Effect::<bool, E, R>::sync_execution_layout()?;
        let safe_demand = IdentityOperationDemand {
            recipe: IdentityRecipeDemand::new(2, Layout::new::<B>()),
            work_frames: IdentityOperationDemand::SYNC_LEAF_WORK_FRAMES,
            work_layout: sync_layout,
            cleanup_frames: 0,
            cleanup_layout: Layout::new::<()>(),
            detached_cancellations: 0,
        };
        async_demand.union(safe_demand)
    }

    /// Build the selected native server-backed CSRF stage after trusted authentication.
    /// Safe methods need no mutation proof; unsafe requests install a private request binding.
    pub fn antiforgery_stage<E, R, B>(
        &self,
        storage: &EffectConstruction<R, E>,
        browser: B,
    ) -> impl Fn(effect_server::Request) -> Effect<bool, E, R> + Send + Sync + 'static
    where
        E: Send + 'static,
        R: Send + Sync + 'static,
        M: Fn(IdentityError) -> E,
        B: identity_rs::identity::axum::browser::BrowserRequestSecurity,
    {
        let state = (|| {
            let stage_storage = storage.try_clone()?;
            let browser = stage_storage.capture(browser)?;
            let definition = self.try_clone()?;
            Ok((stage_storage, browser, definition))
        })()
        .map_err(|error| Effect::construction_refused(storage, error));
        move |request: effect_server::Request| {
            let (stage_storage, browser, definition) = match &state {
                Ok(ready) => ready,
                Err(refused) => return refused.clone(),
            };
            if matches!(
                *request.method(),
                http::Method::GET | http::Method::HEAD | http::Method::OPTIONS
            ) {
                return effect_sync! { storage: stage_storage, body: || true, };
            }
            let definition = match definition.try_clone() {
                Ok(definition) => definition,
                Err(error) => return Effect::construction_refused(stage_storage, error),
            };
            let browser = match browser.try_clone() {
                Ok(browser) => browser,
                Err(error) => return Effect::construction_refused(stage_storage, error),
            };
            let factory = build_antiforgery_stage_factory(Some((definition, browser, request)));
            effect_uninterruptible! {
                storage: stage_storage,
                program: effect_future! {
                    exit_with_context;
                    storage: stage_storage,
                    body: factory,
                },
            }
        }
    }
}

/// Shared contextual future factory for [`IdentityDefinition::invoke`] and
/// [`IdentityDefinition::invoke_frame_demand`].
#[allow(clippy::type_complexity)]
fn build_invoke_factory<S, C, P, M, A, E, R, F, Fut>(
    state: Option<(
        IdentityDefinition<S, C, P, M>,
        EffectConstruction<R, E>,
        SharedFrameValue<F>,
    )>,
) -> impl ContextFutureFactory<A, E, R>
where
    S: StoreSelection,
    C: IdentityComponents<S::Backend, P>,
    P: Send + Sync + 'static,
    M: Fn(IdentityError) -> E + Send + Sync + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: Fn(C::Native, Arc<R>, IdentityAuthority<S::Backend>, Arc<P>) -> Fut + Send + Sync + 'static,
    Fut: Future<Output = Result<A, IdentityError>> + Send + 'static,
{
    move |env: Arc<R>, _: NativeContext| {
        let prepared = state.as_ref().map(|(definition, run_storage, operation)| {
            (
                definition.try_clone(),
                run_storage.try_clone(),
                operation.try_clone(),
            )
        });
        async move {
            let Some((definition, run_storage, operation)) = prepared else {
                return Exit::Die(Defect::from(effect::LibraryDefect::FutureFactoryConsumed));
            };
            let definition = match definition {
                Ok(definition) => definition,
                Err(error) => return Exit::Die(Defect::from(error)),
            };
            let run_storage = match run_storage {
                Ok(storage) => storage,
                Err(error) => {
                    return definition.map_error_exit(IdentityError::Admission(
                        PreparedAdmissionError::Memory(error),
                    ));
                }
            };
            let operation = match operation {
                Ok(operation) => operation,
                Err(error) => {
                    return definition.map_error_exit(IdentityError::Admission(
                        PreparedAdmissionError::Memory(error),
                    ));
                }
            };
            let result = async {
                let invocation = definition.invocation(definition.core.acquire().await?)?;
                definition
                    .run_invocation(&run_storage, invocation, |native, authority, policies| {
                        (operation.value())(native, env, authority, policies)
                    })
                    .await
            }
            .await;
            match result {
                Ok(value) => Exit::Success(value),
                Err(error) => definition.map_error_exit(error),
            }
        }
    }
}

/// Shared contextual future factory for [`IdentityDefinition::invoke_scoped_once`] and
/// [`IdentityDefinition::invoke_scoped_once_frame_demand`].
#[allow(clippy::type_complexity)]
fn build_invoke_scoped_once_factory<S, C, P, M, I, A, E, R, F, Fut>(
    state: Option<(
        IdentityDefinition<S, C, P, M>,
        EffectConstruction<R, E>,
        MetadataLock<Option<(I, F)>>,
    )>,
) -> impl ContextFutureFactory<A, E, R>
where
    S: StoreSelection,
    C: Send + Sync + 'static,
    P: Send + Sync + 'static,
    M: Fn(IdentityError) -> E + Send + Sync + 'static,
    I: Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: Fn(I, IdentityAuthority<S::Backend>, Arc<P>) -> Fut + Send + Sync + 'static,
    Fut: Future<Output = Result<A, IdentityError>> + Send + 'static,
{
    move |_: Arc<R>, _: NativeContext| {
        let prepared = state.as_ref().map(|(definition, run_storage, pending)| {
            (
                definition.try_clone(),
                run_storage.try_clone(),
                pending.with(Option::take),
            )
        });
        async move {
            let Some((definition, run_storage, Some((input, operation)))) = prepared else {
                return Exit::Die(Defect::from(effect::LibraryDefect::FutureFactoryConsumed));
            };
            let definition = match definition {
                Ok(definition) => definition,
                Err(error) => return Exit::Die(Defect::from(error)),
            };
            let run_storage = match run_storage {
                Ok(storage) => storage,
                Err(error) => {
                    return definition.map_error_exit(IdentityError::Admission(
                        PreparedAdmissionError::Memory(error),
                    ));
                }
            };
            let result = async {
                let invocation = definition.scoped_invocation(definition.core.acquire().await?)?;
                definition
                    .run_scoped_invocation(&run_storage, invocation, |authority, policies| {
                        operation(input, authority, policies)
                    })
                    .await
            }
            .await;
            match result {
                Ok(value) => Exit::Success(value),
                Err(error) => definition.map_error_exit(error),
            }
        }
    }
}

/// Shared contextual future factory for non-password invocations and their upfront demand.
#[allow(clippy::type_complexity)]
fn build_invoke_non_password_once_factory<S, C, P, M, I, A, E, R, F, Fut>(
    state: Option<(
        IdentityDefinition<S, C, P, M>,
        EffectConstruction<R, E>,
        MetadataLock<Option<(I, Option<PreparedNonPasswordInvocation<S::Backend>>, F)>>,
    )>,
) -> impl ContextFutureFactory<A, E, R>
where
    S: StoreSelection,
    C: IdentityComponents<S::Backend, P>,
    P: Send + Sync + 'static,
    M: Fn(IdentityError) -> E + Send + Sync + 'static,
    I: Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: Fn(C::Native, I, IdentityAuthority<S::Backend>, Arc<P>) -> Fut + Send + Sync + 'static,
    Fut: Future<Output = Result<A, IdentityError>> + Send + 'static,
{
    move |_: Arc<R>, _: NativeContext| {
        let prepared = state.as_ref().map(|(definition, run_storage, pending)| {
            (
                definition.try_clone(),
                run_storage.try_clone(),
                pending.with(Option::take),
            )
        });
        async move {
            let Some((definition, run_storage, Some((input, admission, operation)))) = prepared
            else {
                return Exit::Die(Defect::from(effect::LibraryDefect::FutureFactoryConsumed));
            };
            let definition = match definition {
                Ok(definition) => definition,
                Err(error) => return Exit::Die(Defect::from(error)),
            };
            let run_storage = match run_storage {
                Ok(storage) => storage,
                Err(error) => {
                    return definition.map_error_exit(IdentityError::Admission(
                        PreparedAdmissionError::Memory(error),
                    ));
                }
            };
            let result = async {
                let invocation = match admission {
                    Some(admitted) => definition.accept_prepared_non_password(admitted)?,
                    None => definition.scoped_invocation(definition.core.acquire().await?)?,
                };
                definition
                    .run_non_password_invocation(
                        &run_storage,
                        invocation,
                        |native, authority, policies| operation(native, input, authority, policies),
                    )
                    .await
            }
            .await;
            match result {
                Ok(value) => Exit::Success(value),
                Err(error) => definition.map_error_exit(error),
            }
        }
    }
}

/// Shared contextual future factory for [`IdentityDefinition::invoke_once`],
/// [`IdentityDefinition::invoke_prepared_once`], and [`IdentityDefinition::invoke_once_frame_demand`].
#[allow(clippy::type_complexity)]
fn build_invoke_once_factory<S, C, P, M, I, A, E, R, F, Fut>(
    state: Option<(
        IdentityDefinition<S, C, P, M>,
        EffectConstruction<R, E>,
        MetadataLock<Option<(I, Option<PreparedIdentityInvocation<S::Backend>>, F)>>,
    )>,
) -> impl ContextFutureFactory<A, E, R>
where
    S: StoreSelection,
    C: IdentityComponents<S::Backend, P>,
    P: Send + Sync + 'static,
    M: Fn(IdentityError) -> E + Send + Sync + 'static,
    I: Send + 'static,
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: Fn(C::Native, I, IdentityAuthority<S::Backend>, Arc<P>) -> Fut + Send + Sync + 'static,
    Fut: Future<Output = Result<A, IdentityError>> + Send + 'static,
{
    move |_: Arc<R>, _: NativeContext| {
        let prepared = state.as_ref().map(|(definition, run_storage, pending)| {
            (
                definition.try_clone(),
                run_storage.try_clone(),
                pending.with(Option::take),
            )
        });
        async move {
            let Some((definition, run_storage, Some((input, admission, operation)))) = prepared
            else {
                return Exit::Die(Defect::from(effect::LibraryDefect::FutureFactoryConsumed));
            };
            let definition = match definition {
                Ok(definition) => definition,
                Err(error) => return Exit::Die(Defect::from(error)),
            };
            let run_storage = match run_storage {
                Ok(storage) => storage,
                Err(error) => {
                    return definition.map_error_exit(IdentityError::Admission(
                        PreparedAdmissionError::Memory(error),
                    ));
                }
            };
            let result = async {
                let invocation = match admission {
                    Some(admitted) => definition.accept_prepared(admitted)?,
                    None => definition.invocation(definition.core.acquire().await?)?,
                };
                definition
                    .run_invocation(&run_storage, invocation, |native, authority, policies| {
                        operation(native, input, authority, policies)
                    })
                    .await
            }
            .await;
            match result {
                Ok(value) => Exit::Success(value),
                Err(error) => definition.map_error_exit(error),
            }
        }
    }
}

/// Shared contextual future factory for [`IdentityDefinition::native_http`] and
/// [`IdentityDefinition::native_http_frame_demand`].
#[allow(clippy::type_complexity)]
fn build_native_http_factory<S, C, P, M, E, R, F, Fut>(
    state: Option<(
        IdentityDefinition<S, C, P, M>,
        EffectConstruction<R, E>,
        MetadataLock<Option<(effect_server::Request, F)>>,
    )>,
) -> impl ContextFutureFactory<http::Response<axum::body::Body>, E, R>
where
    S: StoreSelection,
    C: IdentityComponents<S::Backend, P>,
    P: Send + Sync + 'static,
    M: Fn(IdentityError) -> E + Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    F: Fn(C::Native, http::Request<axum::body::Body>, IdentityAuthority<S::Backend>, Arc<P>) -> Fut
        + Send
        + Sync
        + 'static,
    Fut: Future<Output = Result<http::Response<axum::body::Body>, IdentityError>> + Send + 'static,
{
    move |_: Arc<R>, _: NativeContext| {
        let prepared = state.as_ref().map(|(definition, run_storage, pending)| {
            (
                definition.try_clone(),
                run_storage.try_clone(),
                pending.with(Option::take),
            )
        });
        async move {
            let Some((definition, run_storage, Some((request, operation)))) = prepared else {
                return Exit::Die(Defect::from(effect::LibraryDefect::FutureFactoryConsumed));
            };
            let definition = match definition {
                Ok(definition) => definition,
                Err(error) => return Exit::Die(Defect::from(error)),
            };
            let run_storage = match run_storage {
                Ok(storage) => storage,
                Err(error) => {
                    return definition.map_error_exit(IdentityError::Admission(
                        PreparedAdmissionError::Memory(error),
                    ));
                }
            };
            let result = async {
                let invocation = definition.invocation(definition.core.acquire().await?)?;
                definition
                    .run_invocation(
                        &run_storage,
                        invocation,
                        |native, authority, policies| async move {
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
                        },
                    )
                    .await
            }
            .await;
            match result {
                Ok(value) => Exit::Success(value),
                Err(error) => definition.map_error_exit(error),
            }
        }
    }
}

/// Shared contextual future factory for [`IdentityDefinition::bearer_stage`] and
/// [`IdentityDefinition::bearer_stage_demand`].
#[allow(clippy::type_complexity)]
fn build_bearer_stage_factory<S, C, P, M, E, R, T>(
    state: Option<(
        IdentityDefinition<S, C, P, M>,
        SharedFrameValue<T>,
        effect_server::Request,
    )>,
) -> impl ContextFutureFactory<bool, E, R>
where
    S: StoreSelection,
    C: Send + Sync + 'static,
    P: Send + Sync + 'static,
    M: Fn(IdentityError) -> E + Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    T: identity_rs::identity::tokens::UserTokenProvider<
            identity_rs::identity::models::IdentityUser,
        > + 'static,
{
    move |_: Arc<R>, _: NativeContext| {
        let prepared = state.as_ref().map(|(definition, provider, request)| {
            (
                definition.try_clone(),
                provider.try_clone(),
                request.try_clone(),
            )
        });
        async move {
            let Some((definition, provider, request)) = prepared else {
                return Exit::Die(Defect::from(effect::LibraryDefect::FutureFactoryConsumed));
            };
            let definition = match definition {
                Ok(definition) => definition,
                Err(error) => return Exit::Die(Defect::from(error)),
            };
            let provider = match provider {
                Ok(provider) => provider,
                Err(error) => {
                    return definition.map_error_exit(IdentityError::Admission(
                        PreparedAdmissionError::Memory(error),
                    ));
                }
            };
            let request = match request {
                Ok(request) => request,
                Err(error) => {
                    return definition.map_error_exit(IdentityError::Input(
                        effect_server::ServerError::Memory(error),
                    ));
                }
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
                    .bearer_with_user(provider.value(), token)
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
                Err(error) => definition.map_error_exit(error),
            }
        }
    }
}

/// Shared contextual future factory for [`IdentityDefinition::antiforgery_stage`] and
/// [`IdentityDefinition::antiforgery_stage_demand`].
#[allow(clippy::type_complexity)]
fn build_antiforgery_stage_factory<S, C, P, M, E, R, B>(
    state: Option<(
        IdentityDefinition<S, C, P, M>,
        SharedFrameValue<B>,
        effect_server::Request,
    )>,
) -> impl ContextFutureFactory<bool, E, R>
where
    S: StoreSelection,
    C: Send + Sync + 'static,
    P: Send + Sync + 'static,
    M: Fn(IdentityError) -> E + Send + Sync + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    B: identity_rs::identity::axum::browser::BrowserRequestSecurity,
{
    move |_: Arc<R>, _: NativeContext| {
        let prepared = state.as_ref().map(|(definition, browser, request)| {
            (
                definition.try_clone(),
                browser.try_clone(),
                request.try_clone(),
            )
        });
        async move {
            let Some((definition, browser, request)) = prepared else {
                return Exit::Die(Defect::from(effect::LibraryDefect::FutureFactoryConsumed));
            };
            let definition = match definition {
                Ok(definition) => definition,
                Err(error) => return Exit::Die(Defect::from(error)),
            };
            let browser = match browser {
                Ok(browser) => browser,
                Err(error) => {
                    return definition.map_error_exit(IdentityError::Admission(
                        PreparedAdmissionError::Memory(error),
                    ));
                }
            };
            let request = match request {
                Ok(request) => request,
                Err(error) => {
                    return definition.map_error_exit(IdentityError::Input(
                        effect_server::ServerError::Memory(error),
                    ));
                }
            };
            let result: Result<bool, IdentityError> = async {
                let actor = request
                    .with_extensions(|extensions| extensions.get::<SelfGrant>().cloned())
                    .ok_or(IdentityError::Unauthorized)?;
                let proof = definition
                    .authority
                    .protect_request_cached(&actor, &request, browser.value())
                    .await?;
                request.insert_extension(proof);
                Ok(true)
            }
            .await;
            match result {
                Ok(value) => Exit::Success(value),
                Err(error) => definition.map_error_exit(error),
            }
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
#[expect(
    clippy::large_enum_variant,
    reason = "retains regional authority grants inline without extra global-heap Box allocation"
)]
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
