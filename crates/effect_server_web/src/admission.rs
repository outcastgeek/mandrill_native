//! Local maintenance, scoped session admission, finite deadlines and core rate decisions.
//!
//! A local write hold is not distributed authority. Rejection bodies are selected
//! by application Effects; capacity/backend/uncertain failures are distinct from
//! policy denial. Session reservations are registered with the request/body scope.

use crate::WebError;
use crate::{
    effect_finalizer, effect_future, effect_map_error, effect_resource, effect_sync,
    effect_try_sync, effect_using,
};
use effect::persistence::{
    HasRateLimitStore, RateLimitDecision, RateLimitError, RateLimitStore, RateLimiter, UtcMillis,
};
use effect::{
    AdmissionCapacity, AdmissionError, AdmissionPermit, Effect, Exit, HasClock, HasTaskSpawner,
    ProviderAdmission, Scope,
};
use effect::{KeyDomain, StableKey};
#[cfg(any(feature = "identity", feature = "otel"))]
use effect::{PreparedAdmissionError, PreparedProviderAdmission};
use effect::{effect, effect_timeout};
use http::{HeaderMap, HeaderName, HeaderValue};
use std::num::{NonZeroU64, NonZeroUsize};
use std::sync::atomic::{AtomicU8, Ordering};
use std::sync::{Arc, Mutex};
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
/// Shared local selection. State reads are lock-free atomic loads;
/// no lock is held while awaiting an Effect or body delivery.
#[derive(Clone)]
#[must_use]
pub struct Maintenance {
    /// Process-local selected mode encoded via `MaintenanceMode::to_u8`.
    state: Arc<AtomicU8>,
    /// Deliberate policy value used for denial guidance.
    retry_after: RetryAfter,
}
impl Maintenance {
    /// Construct a local control with explicit initial state and retry policy.
    pub fn new(initial: MaintenanceMode, retry_after: RetryAfter) -> Self {
        Self {
            state: Arc::new(AtomicU8::new(initial.to_u8())),
            retry_after,
        }
    }
    /// Read current local selection without acquiring application/global authority.
    pub fn mode(&self) -> MaintenanceMode {
        MaintenanceMode::from_u8(self.state.load(Ordering::Acquire))
    }
    /// Lazily publish local mode; the application retains authority to call this handle.
    pub fn set<E: Send + 'static, R: Send + Sync + 'static>(
        &self,
        mode: MaintenanceMode,
    ) -> Effect<(), E, R> {
        let control = self.clone();
        effect_sync! {
            body: move || {
                control.state.store(mode.to_u8(), Ordering::Release);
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
        class: AdmissionClass,
        admitted: impl Fn() -> Effect<A, E, R> + Send + Sync + 'static,
        reject: impl Fn(MaintenanceRejection) -> Effect<A, E, R> + Send + Sync + 'static,
    ) -> Effect<A, E, R> {
        let control = self.clone();
        effect! {
        bind;
        program: effect_sync! { body { control.decision(class) }, },
        body: move |decision| match decision {
                       Ok(()) => admitted(),
                       Err(decision) => reject(decision),
                   },
        }
    }
    /// Local traffic readiness reports drain state; dependency probes remain separate.
    pub fn traffic_ready<E: Send + 'static, R: Send + Sync + 'static>(&self) -> Effect<bool, E, R> {
        let control = self.clone();
        effect_sync! { body: move || control.mode() != MaintenanceMode::Draining, }
    }
}
/// Session admission delegates immediate reservation/draining to the core provider.
#[must_use]
pub struct SessionAdmission {
    /// Existing provider admission owner; no second semaphore.
    owner: ProviderAdmission,
}
impl SessionAdmission {
    /// Retain this operation owner before publishing another handle.
    ///
    /// # Errors
    /// Returns the actual memory refusal if session admission ownership cannot be retained.
    pub fn try_clone(&self) -> Result<Self, effect::memory::MemoryError> {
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
    /// Count sessions whose request/body cleanup has not yet released its reservation.
    #[must_use]
    pub fn active(&self) -> usize {
        self.owner.active()
    }
    /// Register one permit in the actual request/body scope before endpoint work.
    /// A closed scope releases immediately through protected core finalization.
    pub fn acquire<E: Send + 'static, R: Send + Sync + 'static>(
        &self,
        scope: Scope<E>,
        on_error: impl Fn(AdmissionError) -> E + Send + Sync + 'static,
    ) -> Effect<(), E, R> {
        let owner = match self.owner.try_clone() {
            Ok(owner) => owner,
            Err(error) => return effect::effect_die! { defect: effect::Defect::from(error), },
        };
        effect! {
        bind;
        program: effect_try_sync! { body: move || owner.admit(), on_error: on_error, },
        body: move |permit| {
                   let permit = Arc::new(Mutex::new(Some(permit)));
                   effect_finalizer! {
                       release;
                       scope: scope,
                       release: move || {
                       let permit = permit
                           .lock()
                           .unwrap_or_else(std::sync::PoisonError::into_inner)
                           .take();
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
    ) -> effect::ResourceBinding<Result<AdmissionPermit, AdmissionError>, E, R> {
        let acquire = match self.owner.try_clone() {
            Ok(owner) => effect_sync! { body: move || owner.admit() },
            Err(error) => effect::effect_die! { defect: effect::Defect::from(error), },
        };
        effect_using! { binding; acquire: acquire, }
    }
    /// Close new local sessions and join every already owned reservation.
    pub fn shutdown<E: Send + 'static, R: Send + Sync + 'static>(&self) -> Effect<(), E, R> {
        let owner = match self.owner.try_clone() {
            Ok(owner) => owner,
            Err(error) => return effect::effect_die! { defect: effect::Defect::from(error), },
        };
        effect_future! {
            exit_with_context; body: move |_, _| {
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
        }, }
    }
}
/// Apply a deadline only to deliberately finite work. Core timeout cancels and
/// joins the loser including asynchronous cleanup; no detached native future.
///
/// # Errors
/// Returns a configuration error if the finite-work deadline is zero.
pub fn finite<A, E, R>(
    storage: &effect::EffectConstruction<R, E>,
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
pub fn enforce_rate<A, E, R, D>(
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
    effect! {
    bind;
    program: effect_map_error! {
        program: limiter
           .acquire(partition, now, cost), map: on_error, },
    body: move |decision| match decision {
               RateLimitDecision::Allowed { .. } => allowed(),
               RateLimitDecision::Denied { .. }
               | RateLimitDecision::ImpossibleCost { .. }
               | RateLimitDecision::AdaptationRequired { .. } => reject(decision),
           },
    }
}
/// Execute one independent finite producer with an existing core reservation held
/// until its Effect and nested cleanup finish. Used by disabled origin caches.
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
pub(crate) fn retained<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static>(
    value: Result<A, effect::memory::MemoryError>,
) -> Effect<A, E, R> {
    effect! { from_exit_once; exit: match value {
        Ok(value) => Exit::Success(value),
        Err(error) => Exit::Die(effect::Defect::from(error)),
    }, }
}

/// Admit prepared controls before invoking the selected stage. The permit
/// lives in the driver until the existing stage returns its complete outcome.
#[cfg(any(feature = "identity", feature = "otel"))]
pub(crate) fn prepared_independent<
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
>(
    owner: Arc<PreparedProviderAdmission>,
    work: impl Fn() -> Effect<A, E, R> + Send + Sync + 'static,
    capacity: impl Fn(PreparedAdmissionError) -> E + Send + Sync + 'static,
) -> Effect<A, E, R> {
    effect_using! {
        acquire: effect_try_sync! { body { owner.admit() }, on_error: capacity, },
        body: move |_permit| work(),
    }
}
