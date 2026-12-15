//! Cancellation-safe permits for bounded concurrency.

use crate::internal::notification::notify_all;
use crate::{Cancellation, Defect, Effect, Exit, ResourceValue, Scope};
use crate::{effect_sync, effect_try_sync};
use event_listener::Event;
use futures_util::{FutureExt, future::select};
use std::collections::BTreeMap;
use std::num::{NonZeroU64, NonZeroUsize};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::pin::pin;
use std::sync::{Arc, Mutex};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
/// A typed failure to acquire or use a semaphore permit.
pub enum SemaphoreError {
    /// Caller-selected recipe or cleanup storage refused admission.
    Memory(crate::memory::MemoryError),
    /// The initial permits failed validation.
    InvalidInitialPermits,
    /// The configured capacity bound was exceeded.
    CapacityExceeded,
    /// The request needs more permits than the semaphore can hold.
    RequestExceedsCapacity,
    /// No further waiter id can be allocated without exceeding its range.
    WaiterIdExhausted,
    /// A permit would be released or consumed inconsistently.
    PermitAccountingViolation,
    /// The partition key was already moved into an earlier execution.
    PartitionKeyConsumed,
    /// The provider has closed admission for new work.
    Closed,
}

impl std::fmt::Display for SemaphoreError {
    ///
    /// # Parameters
    /// - `formatter` (`&mut std::fmt::Formatter<'_>`): Destination formatter used by the Rust formatting trait.
    ///
    /// # Returns
    /// Type: `std::fmt::Result`.
    /// Returns `std::fmt::Result`.
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        std::fmt::Debug::fmt(self, formatter)
    }
}

impl std::error::Error for SemaphoreError {}

/// Typed state used by semaphore.
struct State {
    available: usize,
    issued: usize,
    waiters: BTreeMap<u64, NonZeroUsize>,
    next_id: Option<u64>,
    closed: bool,
}

/// Typed inner used by semaphore.
struct Inner {
    state: Mutex<State>,
    changed: Event,
    capacity: NonZeroUsize,
}

mod regional;
pub use regional::SemaphoreMemory;

/// One semaphore API with ordinary or explicitly provisioned FIFO controls.
pub struct Semaphore {
    backend: Backend,
}
enum Backend {
    Ordinary(OrdinarySemaphore),
    Regional(regional::RegionalHandle),
}
impl Semaphore {
    /// Retain the selected owner, reporting bounded regional alias refusal.
    ///
    /// # Errors
    /// Returns a memory error if retaining the selected regional owner fails.
    pub fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            backend: match &self.backend {
                Backend::Ordinary(value) => Backend::Ordinary(value.clone()),
                Backend::Regional(value) => Backend::Regional(value.try_clone()?),
            },
        })
    }
    #[must_use]
    /// Create a semaphore with every permit initially available.
    pub fn full(capacity: NonZeroUsize) -> Self {
        Self {
            backend: Backend::Ordinary(OrdinarySemaphore::full(capacity)),
        }
    }
    ///
    /// # Errors
    /// Returns a semaphore error if the initially available permits exceed the declared capacity.
    pub fn new(capacity: NonZeroUsize, initially_available: usize) -> Result<Self, SemaphoreError> {
        OrdinarySemaphore::new(capacity, initially_available).map(|ordinary| Self {
            backend: Backend::Ordinary(ordinary),
        })
    }
    /// Create from preprovisioned physical controls; no preparation occurs here.
    ///
    /// # Errors
    /// Returns a semaphore error if the initial permit count is invalid or the selected physical controls cannot be admitted.
    pub fn new_with_memory(
        initially_available: usize,
        memory: &SemaphoreMemory,
    ) -> Result<Self, SemaphoreError> {
        memory.create(initially_available)
    }
    /// Describe construction of a semaphore with the supplied initial permit count.
    pub fn make<R: Send + Sync + 'static>(
        capacity: NonZeroUsize,
        initially_available: usize,
    ) -> Effect<Self, SemaphoreError, R> {
        OrdinarySemaphore::make(capacity, initially_available)
    }
    #[must_use]
    /// Return the fixed total number of permits.
    pub fn capacity(&self) -> NonZeroUsize {
        match &self.backend {
            Backend::Ordinary(value) => value.capacity(),
            Backend::Regional(value) => value.capacity(),
        }
    }
    pub(crate) fn is_idle_indexed(&self) -> bool {
        match &self.backend {
            Backend::Ordinary(value) => value.is_idle_indexed(),
            Backend::Regional(value) => value.is_idle_indexed(),
        }
    }
    /// Observe the number of currently available permits.
    pub fn available<R: Send + Sync + 'static>(&self) -> Effect<usize, SemaphoreError, R> {
        match &self.backend {
            Backend::Ordinary(value) => value.available(),
            Backend::Regional(value) => regional::available(value),
        }
    }
    /// Add available permits, rejecting a count beyond the fixed capacity.
    pub fn add_permits<R: Send + Sync + 'static>(
        &self,
        count: NonZeroUsize,
    ) -> Effect<(), SemaphoreError, R> {
        match &self.backend {
            Backend::Ordinary(value) => value.add_permits(count),
            Backend::Regional(value) => regional::add_permits(value, count),
        }
    }
    /// Acquire permits immediately, returning `None` when they are unavailable.
    pub fn try_acquire<R: Send + Sync + 'static>(
        &self,
        count: NonZeroUsize,
    ) -> Effect<Option<SemaphorePermit>, SemaphoreError, R> {
        match &self.backend {
            Backend::Ordinary(value) => value.try_acquire(count),
            Backend::Regional(value) => regional::try_acquire(value, count),
        }
    }
    /// Wait until the requested permits are available or the semaphore closes.
    pub fn acquire<R: Send + Sync + 'static>(
        &self,
        count: NonZeroUsize,
    ) -> Effect<SemaphorePermit, SemaphoreError, R> {
        match &self.backend {
            Backend::Ordinary(value) => value.acquire(count),
            Backend::Regional(value) => regional::acquire(value, count),
        }
    }
    /// Acquire permits and register their return in the supplied scope.
    pub fn acquire_scoped<R: Send + Sync + 'static>(
        &self,
        scope: &Scope<SemaphoreError>,
        storage: &crate::EffectConstruction<R, SemaphoreError>,
        cleanup: &crate::PreparedCleanupConfig<SemaphoreError>,
        count: NonZeroUsize,
    ) -> Effect<ResourceValue<SemaphorePermit>, SemaphoreError, R> {
        if let Backend::Ordinary(value) = &self.backend {
            return value.acquire_scoped(scope, storage, cleanup, count);
        }
        crate::effect_scope_acquire! {future;storage: storage,cleanup: cleanup,scope: scope,
            acquire: self.acquire(count),
            release: |mut permit,_,_,_| {
                let released=permit.release_now().map(|_|());
                std::future::ready(match released {Ok(())=>Exit::Success(()),Err(error)=>Exit::Fail(error)})
            },
        }
    }
    /// Close admission, returning whether this call changed the open state.
    pub fn close<R: Send + Sync + 'static>(&self) -> Effect<bool, SemaphoreError, R> {
        match &self.backend {
            Backend::Ordinary(value) => value.close(),
            Backend::Regional(value) => regional::close(value),
        }
    }
    pub(crate) fn close_now(&self) -> bool {
        match &self.backend {
            Backend::Ordinary(value) => value.close_now(),
            Backend::Regional(value) => value.close_now(),
        }
    }
}

/// Runtime-neutral counting semaphore. Requests acquire in registration order;
/// a large front request can intentionally hold later smaller requests. No
/// executor, polling interval or admission batch is created by this type.
#[derive(Clone)]
struct OrdinarySemaphore {
    inner: Arc<Inner>,
}

/// Exclusive ownership of a selected number of permits. Dropping this guard
/// returns them once; no application value or error needs Clone.
pub struct SemaphorePermit {
    inner: Option<Arc<Inner>>,
    regional: Option<regional::RegionalPermit>,
    count: NonZeroUsize,
}

impl OrdinarySemaphore {
    #[must_use]
    /// Create a semaphore with every permit initially available.
    ///
    /// # Parameters
    /// - `capacity` (`NonZeroUsize`): The caller-supplied capacity bound.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn full(capacity: NonZeroUsize) -> Self {
        Self::with_available(capacity, capacity.get())
    }

    ///
    /// # Parameters
    /// - `capacity` (`NonZeroUsize`): The caller-supplied capacity bound.
    /// - `available` (`usize`): The available supplied to this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    fn with_available(capacity: NonZeroUsize, available: usize) -> Self {
        Self {
            inner: Arc::new(Inner {
                state: Mutex::new(State {
                    available,
                    issued: available,
                    waiters: BTreeMap::new(),
                    next_id: Some(u64::default()),
                    closed: false,
                }),
                changed: Event::new(),
                capacity,
            }),
        }
    }

    /// Construct a `Semaphore` from its required inputs and explicit policies.
    ///
    /// # Parameters
    /// - `capacity` (`NonZeroUsize`): The caller-supplied capacity bound.
    /// - `initially_available` (`usize`): The initially available supplied to this operation.
    ///
    /// # Returns
    /// Type: `Result<Self, SemaphoreError>`.
    pub fn new(capacity: NonZeroUsize, initially_available: usize) -> Result<Self, SemaphoreError> {
        if initially_available > capacity.get() {
            return Err(SemaphoreError::InvalidInitialPermits);
        }
        Ok(Self::with_available(capacity, initially_available))
    }

    /// Create a `Semaphore` through the declared Effect and environment capabilities.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    ///
    /// # Parameters
    /// - `capacity` (`NonZeroUsize`): The caller-supplied capacity bound.
    /// - `initially_available` (`usize`): The initially available supplied to this operation.
    ///
    /// # Returns
    /// Type: `Effect<Self, SemaphoreError, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn make<R: Send + Sync + 'static>(
        capacity: NonZeroUsize,
        initially_available: usize,
    ) -> Effect<Semaphore, SemaphoreError, R> {
        effect_try_sync! { body: move || Self::new(capacity, initially_available).map(|ordinary| Semaphore { backend: Backend::Ordinary(ordinary) }), on_error: |error| error, }
    }

    #[must_use]
    /// Return the configured maximum number of permits.
    ///
    /// # Returns
    /// Type: `NonZeroUsize`.
    pub fn capacity(&self) -> NonZeroUsize {
        self.inner.capacity
    }

    /// # Returns
    /// Type: `bool`.
    /// Returns whether the requested condition holds.
    pub(crate) fn is_idle_indexed(&self) -> bool {
        if Arc::strong_count(&self.inner) != NonZeroUsize::MIN.get() {
            return false;
        }
        let state = self
            .inner
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        state.available == self.inner.capacity.get() && state.waiters.is_empty()
    }

    /// Report the capacity currently available for new work.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    ///
    /// # Returns
    /// Type: `Effect<usize, SemaphoreError, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn available<R: Send + Sync + 'static>(&self) -> Effect<usize, SemaphoreError, R> {
        let semaphore = self.clone();
        effect_sync! { body: move || {
            semaphore
                .inner
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .available
        }, }
    }

    /// Mint permits only within the caller-declared capacity. This can open a
    /// semaphore constructed with fewer initially available permits.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    ///
    /// # Parameters
    /// - `count` (`NonZeroUsize`): Caller-selected number of iterations, values, or permits.
    ///
    /// # Returns
    /// Type: `Effect<(), SemaphoreError, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn add_permits<R: Send + Sync + 'static>(
        &self,
        count: NonZeroUsize,
    ) -> Effect<(), SemaphoreError, R> {
        let semaphore = self.clone();
        Effect::ready(move |_, context| {
            let mut state = semaphore
                .inner
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if context.cancelled() {
                return Exit::Interrupted;
            }
            if state.closed {
                return Exit::Fail(SemaphoreError::Closed);
            }
            let Some(issued) = state.issued.checked_add(count.get()) else {
                return Exit::Fail(SemaphoreError::CapacityExceeded);
            };
            if issued > semaphore.inner.capacity.get() {
                return Exit::Fail(SemaphoreError::CapacityExceeded);
            }
            state.issued = issued;
            state.available += count.get();
            let notify = state
                .waiters
                .first_key_value()
                .is_some_and(|(_, needed)| needed.get() <= state.available);
            drop(state);
            if notify {
                notify_all(&semaphore.inner.changed);
            }
            Exit::Success(())
        })
    }

    /// Attempt to take a permit immediately without waiting.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    ///
    /// # Parameters
    /// - `count` (`NonZeroUsize`): Caller-selected number of iterations, values, or permits.
    ///
    /// # Returns
    /// Type: `Effect<Option<SemaphorePermit>, SemaphoreError, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn try_acquire<R: Send + Sync + 'static>(
        &self,
        count: NonZeroUsize,
    ) -> Effect<Option<SemaphorePermit>, SemaphoreError, R> {
        let semaphore = self.clone();
        Effect::ready(move |_, context| {
            if count > semaphore.inner.capacity {
                return Exit::Fail(SemaphoreError::RequestExceedsCapacity);
            }
            let mut state = semaphore
                .inner
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if context.cancelled() {
                return Exit::Interrupted;
            }
            if state.closed {
                return Exit::Fail(SemaphoreError::Closed);
            }
            if !state.waiters.is_empty() || state.available < count.get() {
                return Exit::Success(None);
            }
            state.available -= count.get();
            drop(state);
            Exit::Success(Some(SemaphorePermit {
                inner: Some(Arc::clone(&semaphore.inner)),
                regional: None,
                count,
            }))
        })
    }

    /// Acquire a resource and register the matching release obligation.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    ///
    /// # Parameters
    /// - `count` (`NonZeroUsize`): Caller-selected number of iterations, values, or permits.
    ///
    /// # Returns
    /// Type: `Effect<SemaphorePermit, SemaphoreError, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn acquire<R: Send + Sync + 'static>(
        &self,
        count: NonZeroUsize,
    ) -> Effect<SemaphorePermit, SemaphoreError, R> {
        let semaphore = self.clone();
        crate::effect_future! {
            exit_with_context; body: move |_, native: crate::NativeContext| {
                let semaphore = semaphore.clone();
                let cancellation = native.cancellation().and_then(Cancellation::try_clone);
                async move {
                    let cancellation = match cancellation {
                        Ok(cancellation) => cancellation,
                        Err(error) => return Exit::Fail(SemaphoreError::Memory(error)),
                    };
                    AssertUnwindSafe(semaphore.acquire_owned(count, cancellation))
                        .catch_unwind().await
                        .unwrap_or_else(|panic| Exit::Die(Defect::from_panic(panic)))
                }
            },
        }
    }

    /// Acquire the resource under a scope that owns its release.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    ///
    /// # Parameters
    /// - `scope` (`&Scope<SemaphoreError>`): Owner that joins child work and releases resources at close.
    /// - `count` (`NonZeroUsize`): Caller-selected number of iterations, values, or permits.
    ///
    /// # Returns
    /// Type: `Effect<ResourceValue<SemaphorePermit>, SemaphoreError, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn acquire_scoped<R: Send + Sync + 'static>(
        &self,
        scope: &Scope<SemaphoreError>,
        storage: &crate::EffectConstruction<R, SemaphoreError>,
        cleanup: &crate::PreparedCleanupConfig<SemaphoreError>,
        count: NonZeroUsize,
    ) -> Effect<ResourceValue<SemaphorePermit>, SemaphoreError, R> {
        crate::effect_scope_acquire! {future;storage: storage,cleanup: cleanup,scope: scope,
            acquire: self.acquire(count),
            release: |mut permit,_,_,_| {
                let released=permit.release_now().map(|_|());
                std::future::ready(match released {Ok(())=>Exit::Success(()),Err(error)=>Exit::Fail(error)})
            },
        }
    }

    /// Closing rejects pending/new acquisition, but already acquired guards
    /// retain ownership and can release normally. The first close wins.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    ///
    /// # Returns
    /// Type: `Effect<bool, SemaphoreError, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn close<R: Send + Sync + 'static>(&self) -> Effect<bool, SemaphoreError, R> {
        let semaphore = self.clone();
        effect_sync! { body: move || semaphore.close_now(), }
    }

    /// # Returns
    /// Type: `bool`.
    /// Returns whether the requested condition holds.
    pub(crate) fn close_now(&self) -> bool {
        let first = {
            let mut state = self
                .inner
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if state.closed {
                false
            } else {
                state.closed = true;
                state.waiters.clear();
                true
            }
        };
        if first {
            notify_all(&self.inner.changed);
        }
        first
    }

    ///
    /// # Parameters
    /// - `count` (`NonZeroUsize`): Caller-selected number of iterations, values, or permits.
    /// - `cancellation` (`Cancellation`): The cancellation token for this operation.
    ///
    /// # Returns
    /// Type: `Exit<SemaphorePermit, SemaphoreError>`.
    /// Returns `Exit<SemaphorePermit, SemaphoreError>`.
    async fn acquire_owned(
        &self,
        count: NonZeroUsize,
        cancellation: Cancellation,
    ) -> Exit<SemaphorePermit, SemaphoreError> {
        if count > self.inner.capacity {
            return Exit::Fail(SemaphoreError::RequestExceedsCapacity);
        }
        let id = {
            let mut state = self
                .inner
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if cancellation.is_requested() {
                return Exit::Interrupted;
            }
            if state.closed {
                return Exit::Fail(SemaphoreError::Closed);
            }
            if state.waiters.is_empty() && state.available >= count.get() {
                state.available -= count.get();
                return Exit::Success(SemaphorePermit {
                    inner: Some(Arc::clone(&self.inner)),
                    regional: None,
                    count,
                });
            }
            let Some(id) = state.next_id else {
                return Exit::Fail(SemaphoreError::WaiterIdExhausted);
            };
            state.next_id = id.checked_add(NonZeroU64::MIN.get());
            state.waiters.insert(id, count);
            id
        };
        let mut registration = WaitRegistration {
            inner: Arc::clone(&self.inner),
            id: Some(id),
        };
        loop {
            let changed = self.inner.changed.listen();
            let (result, notify) = {
                let mut state = self
                    .inner
                    .state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                let selected = if cancellation.is_requested() {
                    state.waiters.remove(&id);
                    Some(Exit::Interrupted)
                } else if state.closed {
                    state.waiters.remove(&id);
                    Some(Exit::Fail(SemaphoreError::Closed))
                } else if state
                    .waiters
                    .first_key_value()
                    .is_some_and(|(first, _)| *first == id)
                    && state.available >= count.get()
                {
                    state.waiters.remove(&id);
                    state.available -= count.get();
                    Some(Exit::Success(SemaphorePermit {
                        inner: Some(Arc::clone(&self.inner)),
                        regional: None,
                        count,
                    }))
                } else {
                    None
                };
                let notify = selected.is_some()
                    && state
                        .waiters
                        .first_key_value()
                        .is_some_and(|(_, needed)| needed.get() <= state.available);
                drop(state);
                (selected, notify)
            };
            if let Some(result) = result {
                registration.id = None;
                if notify {
                    notify_all(&self.inner.changed);
                }
                return result;
            }
            let changed = pin!(changed);
            let cancelled = match cancellation.try_cancelled() {
                Ok(cancelled) => cancelled,
                Err(error) => return Exit::Fail(SemaphoreError::Memory(error)),
            };
            let _ = select(changed, pin!(cancelled)).await;
        }
    }
}

/// Typed wait registration used by semaphore.
struct WaitRegistration {
    inner: Arc<Inner>,
    id: Option<u64>,
}

impl Drop for WaitRegistration {
    ///
    /// # Returns
    /// Type: `()`.
    fn drop(&mut self) {
        if let Some(id) = self.id.take() {
            let notify = {
                let mut state = self
                    .inner
                    .state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                state.waiters.remove(&id).is_some()
                    && state
                        .waiters
                        .first_key_value()
                        .is_some_and(|(_, needed)| needed.get() <= state.available)
            };
            if notify
                && let Err(payload) =
                    catch_unwind(AssertUnwindSafe(|| notify_all(&self.inner.changed)))
            {
                crate::defect::retire_panic_payload(payload);
            }
        }
    }
}

impl SemaphorePermit {
    /// Return a permit to the semaphore without awaiting another operation.
    ///
    /// # Returns
    /// Type: `Result<bool, SemaphoreError>`.
    ///
    /// # Errors
    /// Returns the selected backend's permit-return error, including `PermitAccountingViolation` if the return would overflow or exceed the issued count. The permit remains retained for retry.
    pub fn release_now(&mut self) -> Result<bool, SemaphoreError> {
        if let Some(permit) = &mut self.regional {
            let result = permit.release_now();
            if result.is_ok() {
                self.regional = None;
            }
            return result;
        }
        let Some(inner) = self.inner.take() else {
            return Ok(false);
        };
        let notify = {
            let mut state = inner
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            let Some(available) = state.available.checked_add(self.count.get()) else {
                self.inner = Some(Arc::clone(&inner));
                return Err(SemaphoreError::PermitAccountingViolation);
            };
            if available > state.issued {
                self.inner = Some(Arc::clone(&inner));
                return Err(SemaphoreError::PermitAccountingViolation);
            }
            state.available = available;
            state
                .waiters
                .first_key_value()
                .is_some_and(|(_, needed)| needed.get() <= state.available)
        };
        if notify {
            notify_all(&inner.changed);
        }
        Ok(true)
    }
}

impl Drop for SemaphorePermit {
    ///
    /// # Returns
    /// Type: `()`.
    fn drop(&mut self) {
        if let Err(payload) = catch_unwind(AssertUnwindSafe(|| self.release_now())) {
            crate::defect::retire_panic_payload(payload);
        }
    }
}
