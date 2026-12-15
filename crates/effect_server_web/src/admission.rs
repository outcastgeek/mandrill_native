//! Local maintenance, scoped session admission, finite deadlines and core rate decisions.
//!
//! A local write hold is not distributed authority. Rejection bodies are selected
//! by application Effects; capacity/backend/uncertain failures are distinct from
//! policy denial. Session reservations are registered with the request/body scope.

use crate::WebError;
use crate::{
    effect_finalizer, effect_future, effect_resource, effect_sync, effect_try_sync, effect_using,
};
use effect::memory::{
    Bytes, MemoryError, MetadataLock, PreparedMemory, RegionAllocator, RegionId, RegionalOwner,
};
use effect::persistence::{
    HasRateLimitStore, RateLimitDecision, RateLimitError, RateLimitStore, RateLimiter, UtcMillis,
};
use effect::{
    AdmissionCapacity, AdmissionError, AdmissionPermit, Effect, EffectConstruction, Exit, HasClock,
    HasTaskSpawner, ProviderAdmission, Scope,
};
use effect::{KeyDomain, StableKey};
#[cfg(any(feature = "identity", feature = "otel"))]
use effect::{PreparedAdmissionError, PreparedProviderAdmission};
use effect::{effect, effect_timeout};
use http::{HeaderMap, HeaderName, HeaderValue};
use std::num::{NonZeroU64, NonZeroUsize};
use std::sync::Arc;
use std::sync::atomic::{AtomicU8, Ordering};
use std::time::Duration;

/// Response header emitted when local maintenance holds write operations.
static X_WRITE_HOLD: HeaderName = HeaderName::from_static("x-write-hold");

/// Operation classification supplied at route/group declaration, not inferred from
/// an arbitrary method when the application knows it creates a session or write.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[must_use]
pub enum AdmissionClass {
    /// Deliberately read-only business work.
    Read,
    /// Business state mutation.
    Mutation,
    /// New long-lived session creation.
    NewSession,
    /// Explicit operational exclusion selected by the application.
    Operational,
}
/// Process-local maintenance selection; it does not stop another replica or background writer.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[must_use]
pub enum MaintenanceMode {
    /// Normal local admission.
    Open,
    /// Reads/explicit operations proceed; writes/new sessions are held.
    ReadOnly,
    /// New non-operational traffic is rejected while retained work drains.
    Draining,
}
impl MaintenanceMode {
    /// Encode the local maintenance state into its atomic representation.
    const fn to_u8(self) -> u8 {
        match self {
            Self::Open => 0,
            Self::ReadOnly => 1,
            Self::Draining => 2,
        }
    }
    /// Decode an atomic maintenance state written by `to_u8`.
    const fn from_u8(value: u8) -> Self {
        match value {
            0 => Self::Open,
            1 => Self::ReadOnly,
            _ => Self::Draining,
        }
    }
}
/// Explicit whole-second retry guidance; HTTP Retry-After uses seconds rather than
/// an invented default copied from the reference implementation.
#[derive(Clone, Copy)]
#[must_use]
pub struct RetryAfter(NonZeroU64);
impl RetryAfter {
    /// Select positive retry guidance in whole seconds.
    pub const fn seconds(seconds: NonZeroU64) -> Self {
        Self(seconds)
    }
    /// Render the RFC delta-seconds field from the caller's explicit value.
    ///
    /// # Errors
    /// This conversion is infallible: every positive `u64` renders as valid delta-seconds.
    pub fn header(self) -> Result<HeaderValue, WebError> {
        Ok(HeaderValue::from(self.0.get()))
    }
}
/// A typed local rejection decision, supplied to an application renderer.
#[derive(Clone, Copy)]
#[must_use]
pub struct MaintenanceRejection {
    /// Current local mode causing rejection.
    pub mode: MaintenanceMode,
    /// Explicit classification of the rejected operation.
    pub class: AdmissionClass,
    /// Caller-selected whole-second retry guidance.
    pub retry_after: RetryAfter,
}
impl MaintenanceRejection {
    /// Apply native no-store/retry metadata after the application builds its body.
    ///
    /// # Errors
    /// Returns a memory refusal if the response header map is at capacity.
    pub fn headers(self, headers: &mut HeaderMap) -> Result<(), WebError> {
        headers
            .try_insert(
                http::header::CACHE_CONTROL,
                HeaderValue::from_static("no-store"),
            )
            .map_err(|_| {
                WebError::Memory(effect::memory::MemoryError::CollectionReservationFailed)
            })?;
        headers
            .try_insert(http::header::RETRY_AFTER, self.retry_after.header()?)
            .map_err(|_| {
                WebError::Memory(effect::memory::MemoryError::CollectionReservationFailed)
            })?;
        if self.mode == MaintenanceMode::ReadOnly {
            headers
                .try_insert(X_WRITE_HOLD.clone(), HeaderValue::from_static("active"))
                .map_err(|_| {
                    WebError::Memory(effect::memory::MemoryError::CollectionReservationFailed)
                })?;
        }
        Ok(())
    }
}
/// Storage backing for local maintenance state.
enum MaintenanceState {
    /// Ordinary heap-shared atomic backing.
    Ordinary(Arc<AtomicU8>),
    /// Prepared regional atomic backing drawn from a caller-owned partition.
    Prepared(RegionalOwner<AtomicU8, RegionAllocator<'static>>),
}
impl MaintenanceState {
    /// Read the encoded maintenance state with acquire ordering.
    fn load(&self) -> u8 {
        match self {
            Self::Ordinary(state) => state.load(Ordering::Acquire),
            Self::Prepared(state) => state.load(Ordering::Acquire),
        }
    }
    /// Publish an encoded maintenance state with release ordering.
    fn store(&self, value: u8) {
        match self {
            Self::Ordinary(state) => state.store(value, Ordering::Release),
            Self::Prepared(state) => state.store(value, Ordering::Release),
        }
    }
    /// Retain another handle to this maintenance state without allocating.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        match self {
            Self::Ordinary(state) => Ok(Self::Ordinary(Arc::clone(state))),
            Self::Prepared(state) => Ok(Self::Prepared(state.try_clone()?)),
        }
    }
}

/// Shared local selection. State reads are lock-free atomic loads;
/// no lock is held while awaiting an Effect or body delivery.
#[must_use]
pub struct Maintenance {
    /// Process-local selected mode encoded via `MaintenanceMode::to_u8`.
    state: MaintenanceState,
    /// Deliberate policy value used for denial guidance.
    retry_after: RetryAfter,
}
impl Maintenance {
    /// Payload bytes required for [`Self::prepare`] excluding allocator headers and padding.
    #[must_use]
    pub const fn storage_bytes() -> Bytes {
        RegionalOwner::<AtomicU8, RegionAllocator<'static>>::storage_bytes()
    }
    /// Exact fresh-partition demand for [`Self::prepare`], including `RegionAllocator` overhead.
    ///
    /// # Errors
    /// Returns a layout or arithmetic error if the regional owner demand cannot be represented.
    pub fn partition_demand() -> Result<crate::PartitionDemand, MemoryError> {
        crate::regional_owner_partition_demand::<AtomicU8>()
    }
    /// Construct a local control with explicit initial state and retry policy.
    pub fn new(initial: MaintenanceMode, retry_after: RetryAfter) -> Self {
        Self {
            state: MaintenanceState::Ordinary(Arc::new(AtomicU8::new(initial.to_u8()))),
            retry_after,
        }
    }
    /// Prepare a local control backed by a regional atomic owner in `region`.
    ///
    /// # Errors
    /// Returns a memory refusal if `region` cannot back the atomic control state.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        initial: MaintenanceMode,
        retry_after: RetryAfter,
    ) -> Result<Self, MemoryError> {
        let state =
            RegionalOwner::try_new_in(AtomicU8::new(initial.to_u8()), memory.allocator(region)?)?;
        Ok(Self {
            state: MaintenanceState::Prepared(state),
            retry_after,
        })
    }
    /// Retain another handle to this local maintenance control without allocating.
    ///
    /// # Errors
    /// Returns `MemoryError::OwnerLimit` if a prepared owner handle cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            state: self.state.try_clone()?,
            retry_after: self.retry_after,
        })
    }
    /// Read current local selection without acquiring application/global authority.
    pub fn mode(&self) -> MaintenanceMode {
        MaintenanceMode::from_u8(self.state.load())
    }
    /// Lazily publish local mode; the application retains authority to call this handle.
    pub fn set<E: Send + 'static, R: Send + Sync + 'static>(
        &self,
        storage: &EffectConstruction<R, E>,
        mode: MaintenanceMode,
    ) -> Effect<(), E, R> {
        let control = match self.try_clone() {
            Ok(control) => control,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        effect_sync! {
            storage: storage,
            body: move || {
                control.state.store(mode.to_u8());
            },
        }
    }
    /// Classify local policy without synthesizing a user-facing response.
    ///
    /// # Errors
    /// Returns the selected rejection when the current mode excludes this operation class.
    pub fn decision(&self, class: AdmissionClass) -> Result<(), MaintenanceRejection> {
        let mode = self.mode();
        if class == AdmissionClass::Operational
            || mode == MaintenanceMode::Open
            || (mode == MaintenanceMode::ReadOnly && class == AdmissionClass::Read)
        {
            Ok(())
        } else {
            Err(MaintenanceRejection {
                mode,
                class,
                retry_after: self.retry_after,
            })
        }
    }
    /// Select admitted work or application-supplied Effect rejection under the same
    /// interpreter. A rejection Effect's failure remains the original typed outcome.
    pub fn admit<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static>(
        &self,
        storage: &EffectConstruction<R, E>,
        class: AdmissionClass,
        admitted: impl Fn() -> Effect<A, E, R> + Send + Sync + 'static,
        reject: impl Fn(MaintenanceRejection) -> Effect<A, E, R> + Send + Sync + 'static,
    ) -> Effect<A, E, R> {
        let control = match self.try_clone() {
            Ok(control) => control,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let decision = effect_sync! {
            storage: storage,
            body: move || control.decision(class),
        };
        effect! {
            bind;
            storage: storage,
            program: decision,
            body: move |decision| match decision {
                Ok(()) => admitted(),
                Err(decision) => reject(decision),
            },
        }
    }
    /// Local traffic readiness reports drain state; dependency probes remain separate.
    pub fn traffic_ready<E: Send + 'static, R: Send + Sync + 'static>(
        &self,
        storage: &EffectConstruction<R, E>,
    ) -> Effect<bool, E, R> {
        let control = match self.try_clone() {
            Ok(control) => control,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        effect_sync! {
            storage: storage,
            body: move || control.mode() != MaintenanceMode::Draining,
        }
    }
}
/// Session admission delegates immediate reservation/draining to the core provider.
#[must_use]
pub struct SessionAdmission {
    /// Existing provider admission owner; no second semaphore.
    owner: ProviderAdmission,
}
impl SessionAdmission {
    /// Checked regional storage demand for [`Self::prepare`] with `drain_observers`
    /// shutdown listeners, excluding allocator headers and padding.
    ///
    /// # Errors
    /// Returns a layout or arithmetic error if the underlying admission demand cannot be represented.
    pub fn storage_bytes(drain_observers: usize) -> Result<Bytes, MemoryError> {
        ProviderAdmission::storage_bytes(drain_observers)
    }

    /// Exact fresh-partition demand for [`Self::prepare`] with `drain_observers`
    /// shutdown listeners, including every internal `RegionAllocator` header.
    ///
    /// # Errors
    /// Returns a layout or arithmetic error if the partition demand cannot be represented.
    pub fn partition_demand(drain_observers: usize) -> Result<crate::PartitionDemand, MemoryError> {
        let payload = ProviderAdmission::storage_bytes(drain_observers)?;
        let word = crate::word_allocation_overhead()?;
        Ok(crate::PartitionDemand {
            bytes: payload.checked_add(word.checked_mul(4)?)?,
            alignment: std::mem::align_of::<usize>(),
            allocations: 4,
        })
    }

    /// Retain this operation owner before publishing another handle.
    ///
    /// # Errors
    /// Returns the actual memory refusal if session admission ownership cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            owner: self.owner.try_clone()?,
        })
    }

    /// Select a positive local maximum of live sessions, with no arbitrary default.
    pub fn new(maximum: NonZeroUsize) -> Self {
        Self {
            owner: ProviderAdmission::new(AdmissionCapacity::Bounded(maximum)),
        }
    }

    /// Prepare a bounded local session admission owner in `region`.
    ///
    /// # Errors
    /// Returns a regional allocation, frame, or notification-storage refusal if preparation fails.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        maximum: NonZeroUsize,
        drain_observers: usize,
    ) -> Result<Self, MemoryError> {
        Ok(Self {
            owner: ProviderAdmission::prepare(
                memory,
                region,
                AdmissionCapacity::Bounded(maximum),
                drain_observers,
            )?,
        })
    }

    /// Count sessions whose request/body cleanup has not yet released its reservation.
    #[must_use]
    pub fn active(&self) -> usize {
        self.owner.active()
    }
    /// Register one permit in the actual request/body scope before endpoint work.
    /// A closed scope releases immediately through protected core finalization.
    pub fn acquire<E: Send + 'static, R: Send + Sync + 'static>(
        &self,
        storage: &EffectConstruction<R, E>,
        scope: Scope<E>,
        on_error: impl Fn(AdmissionError) -> E + Send + Sync + 'static,
    ) -> Effect<(), E, R> {
        let owner = match self.owner.try_clone() {
            Ok(owner) => owner,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        let admit = effect_try_sync! {
            storage: storage,
            body: move || owner.admit(),
            on_error: on_error,
        };
        effect! {
            bind;
            storage: storage,
            program: admit,
            body: move |permit| {
                let permit = MetadataLock::new(Some(permit));
                effect_finalizer! {
                    release;
                    scope: scope,
                    release: move || {
                        let permit = permit.with(Option::take);
                        effect_resource! { release_sync; body: move || drop(permit) }
                    },
                }
            },
        }
    }
    /// Bind an immediate admission result into the existing endpoint scope. Denial
    /// is a typed value so a caller can execute its finite rejection renderer before
    /// response commitment; accepted permits remain owned until request cleanup.
    pub(crate) fn reservation<E: Send + 'static, R: Send + Sync + 'static>(
        &self,
        storage: &EffectConstruction<R, E>,
    ) -> effect::ResourceBinding<Result<AdmissionPermit, AdmissionError>, E, R> {
        let acquire = match self.owner.try_clone() {
            Ok(owner) => effect_sync! { storage: storage, body: move || owner.admit() },
            Err(error) => Effect::construction_refused(storage, error),
        };
        effect_using! { binding; acquire: acquire, }
    }
    /// Close new local sessions and join every already owned reservation.
    pub fn shutdown<E: Send + 'static, R: Send + Sync + 'static>(
        &self,
        storage: &EffectConstruction<R, E>,
    ) -> Effect<(), E, R> {
        let owner = match self.owner.try_clone() {
            Ok(owner) => owner,
            Err(error) => return Effect::construction_refused(storage, error),
        };
        effect_future! {
            exit_with_context;
            storage: storage,
            body: move |_, _| {
                let drain = owner.stop();
                async move {
                    match drain {
                        Ok(drain) => match drain.wait().await {
                            Ok(()) => Exit::Success(()),
                            Err(error) => Exit::Die(effect::Defect::from(error)),
                        },
                        Err(error) => Exit::Die(effect::Defect::from(error)),
                    }
                }
            },
        }
    }
}
/// Apply a deadline only to deliberately finite work. Core timeout cancels and
/// joins the loser including asynchronous cleanup; no detached native future.
///
/// # Errors
/// Returns a configuration error if the finite-work deadline is zero.
pub fn finite<A, E, R>(
    storage: &EffectConstruction<R, E>,
    execution: &effect::PreparedScopedExecution<E>,
    program: Effect<A, E, R>,
    deadline: Duration,
    on_timeout: impl Fn() -> E + Send + Sync + 'static,
) -> Result<Effect<A, E, R>, WebError>
where
    A: Send + 'static,
    E: Send + 'static,
    R: HasClock + HasTaskSpawner + Send + Sync + 'static,
{
    if deadline.is_zero() {
        return Err(WebError::Configuration("finite deadline".into()));
    }
    Ok(effect_timeout! {
        storage: storage,
        execution: execution,
        program: program,
        duration: deadline,
        on_timeout: on_timeout,
    })
}
/// A rate-limit decision through the selected core store and explicit UTC instant.
///
/// Denied/ImpossibleCost/AdaptationRequired invoke the selected rejection Effect. Store
/// capacity/backend/uncertainty remain typed E via `on_error`.
/// HTTP consumers can select a 429 response for a rate-policy rejection.
#[allow(clippy::too_many_arguments)]
pub fn enforce_rate<A, E, R, D>(
    storage: &EffectConstruction<R, E>,
    limiter: &RateLimiter<D>,
    partition: StableKey<D>,
    now: UtcMillis,
    cost: NonZeroU64,
    on_error: impl Fn(RateLimitError<<R::Store as RateLimitStore>::Error>) -> E + Send + Sync + 'static,
    allowed: impl Fn() -> Effect<A, E, R> + Send + Sync + 'static,
    reject: impl Fn(RateLimitDecision) -> Effect<A, E, R> + Send + Sync + 'static,
) -> Effect<A, E, R>
where
    A: Send + 'static,
    E: Send + 'static,
    R: HasRateLimitStore + Send + Sync + 'static,
    D: KeyDomain,
{
    let acquire = limiter.acquire(partition, now, cost);
    let callbacks = match storage.capture((on_error, allowed, reject)) {
        Ok(callbacks) => callbacks,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let step_storage = match storage.try_clone() {
        Ok(step_storage) => step_storage,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    effect_future! {
        exit_with_context;
        storage: storage,
        body: move |environment, context| {
            let acquire = acquire.try_clone_recipe();
            let callbacks = callbacks.try_clone();
            let step_storage = step_storage.try_clone();
            async move {
                let step_storage = match step_storage {
                    Ok(step_storage) => step_storage,
                    Err(error) => return Exit::Die(effect::Defect::from(error)),
                };
                let acquire = match acquire {
                    Ok(acquire) => acquire,
                    Err(error) => return Exit::Fail(step_storage.capacity_error(error)),
                };
                let callbacks = match callbacks {
                    Ok(callbacks) => callbacks,
                    Err(error) => return Exit::Fail(step_storage.capacity_error(error)),
                };
                let (on_error, allowed, reject) = callbacks.value();
                match effect! {
                    run_in_context;
                    context: context,
                    program: acquire,
                    environment: Arc::clone(&environment),
                }
                .await
                .map_error(on_error)
                {
                    Exit::Success(RateLimitDecision::Allowed { .. }) => {
                        effect! {
                            run_in_context;
                            context: context,
                            program: allowed(),
                            environment: environment,
                        }
                        .await
                    }
                    Exit::Success(
                        decision @ (RateLimitDecision::Denied { .. }
                        | RateLimitDecision::ImpossibleCost { .. }
                        | RateLimitDecision::AdaptationRequired { .. }),
                    ) => {
                        effect! {
                            run_in_context;
                            context: context,
                            program: reject(decision),
                            environment: environment,
                        }
                        .await
                    }
                    Exit::Fail(error) => Exit::Fail(error),
                    Exit::Die(defect) => Exit::Die(defect),
                    Exit::Interrupted => Exit::Interrupted,
                    Exit::FinalizationFailed(failure) => Exit::FinalizationFailed(failure),
                }
            }
        },
    }
}
/// Execute one independent finite producer with an existing core reservation held
/// until its Effect and nested cleanup finish. Used by disabled origin caches.
#[allow(dead_code)]
pub(crate) fn independent<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static>(
    owner: &ProviderAdmission,
    work: impl Fn() -> Effect<A, E, R> + Send + Sync + 'static,
    capacity: impl Fn(AdmissionError) -> E + Send + Sync + 'static,
) -> Effect<A, E, R> {
    let owner = match owner.try_clone() {
        Ok(owner) => owner,
        Err(error) => return effect::effect_die! { defect: effect::Defect::from(error), },
    };
    effect_using! {
        acquire: effect_try_sync! { body { owner.admit() }, on_error: capacity, },
        body: move |_permit| work(),
    }
}

/// Reject ownership retention before entering an operation without a domain mapper.
#[allow(dead_code)]
pub(crate) fn retained<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static>(
    value: Result<A, MemoryError>,
) -> Effect<A, E, R> {
    effect! { from_exit_once; exit: match value {
        Ok(value) => Exit::Success(value),
        Err(error) => Exit::Die(effect::Defect::from(error)),
    }, }
}

/// Reject ownership retention before entering a framed operation without a domain mapper.
#[cfg(feature = "identity")]
pub(crate) fn retained_in<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static>(
    storage: &EffectConstruction<R, E>,
    value: Result<A, MemoryError>,
) -> Effect<A, E, R> {
    effect! {
        from_exit_once;
        storage: storage,
        exit: match value {
            Ok(value) => Exit::Success(value),
            Err(error) => Exit::Die(effect::Defect::from(error)),
        },
    }
}

/// Admit prepared controls before invoking the selected stage. The permit
/// lives in the driver until the existing stage returns its complete outcome.
#[cfg(any(feature = "identity", feature = "otel"))]
pub(crate) fn prepared_independent<
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
>(
    storage: &EffectConstruction<R, E>,
    owner: &PreparedProviderAdmission,
    work: impl Fn() -> Effect<A, E, R> + Send + Sync + 'static,
    capacity: impl Fn(PreparedAdmissionError) -> E + Send + Sync + 'static,
) -> Effect<A, E, R> {
    let owner = match owner.try_clone() {
        Ok(owner) => owner,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let callbacks = match storage.capture((work, capacity)) {
        Ok(callbacks) => callbacks,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let step_storage = match storage.try_clone() {
        Ok(step_storage) => step_storage,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    effect_future! {
        exit_with_context;
        storage: storage,
        body: move |environment, context| {
            let owner = owner.try_clone();
            let callbacks = callbacks.try_clone();
            let step_storage = step_storage.try_clone();
            async move {
                let step_storage = match step_storage {
                    Ok(step_storage) => step_storage,
                    Err(error) => return Exit::Die(effect::Defect::from(error)),
                };
                let owner = match owner {
                    Ok(owner) => owner,
                    Err(error) => return Exit::Fail(step_storage.capacity_error(error)),
                };
                let callbacks = match callbacks {
                    Ok(callbacks) => callbacks,
                    Err(error) => return Exit::Fail(step_storage.capacity_error(error)),
                };
                let (work, capacity) = callbacks.value();
                let permit = match owner.admit() {
                    Ok(permit) => permit,
                    Err(error) => return Exit::Fail(capacity(error)),
                };
                let outcome = effect! {
                    run_in_context;
                    context: context,
                    program: work(),
                    environment: environment,
                }
                .await;
                drop(permit);
                outcome
            }
        },
    }
}
