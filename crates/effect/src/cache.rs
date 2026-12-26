//! Scoped in-memory cache lookup, ownership, and invalidation.

use crate::cancellation::{LoaderCancellation, OwnedCancellationWait};
use crate::execution::{PreparedTaskCompletion, TaskEvent};
use crate::internal::notification::{FramedNotification, FramedRegistration, notify_all};
use crate::internal::runtime::{self, Context, Finish, Step};
use crate::internal::runtime_storage::{Consume, FutureReservation, Once, Pending, ReservedOnce};
use crate::internal::work_list::WorkList as CacheList;
use crate::memory::{
    Bytes, ErasedSharedFrame, FixedVector, FramePool, FrameReservation, MemoryError, MetadataLock,
    PreparedMemory, PreparedUnitFuture, RegionId, SharedFrameValue, SlotLease, SlotPool,
    WeakFrameValue, WeakSlot, prepared_notification,
};
use crate::scope::Registered;
use crate::{
    Cancellation, CleanupFailure, Clock, Defect, Effect, Exit, Finalization, HasClock,
    HasTaskSpawner, LibraryDefect, PreparedCleanupAccumulator, PrimaryOutcome, ScheduledTask,
    Scope, TaskSpawner,
};
use crate::{cache, effect, effect_sync, effect_uninterruptible};
use event_listener::Event;
use futures_util::{
    FutureExt,
    future::{Either, select},
};
use std::alloc::Layout;
use std::future::Future;
use std::mem::MaybeUninit;
use std::num::NonZeroUsize;
use std::ops::Deref;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, Weak};
use std::time::Duration;

/// Prepared key, entry, outcome, and retirement storage used by the same cache lifecycle engine.
mod prepared;
pub use prepared::{CacheKey, PreparedCacheCapacity, PreparedCacheStorage};
use prepared::{Cell, CellLease, Cleanup, OutcomeStorage, Payloads};
pub use prepared::{PreparedOutcomeCapacity, PreparedOutcomePool};

/// Shared ownership of a payload without requiring `T: Clone`.
///
/// Cloning shares one protected value. [`Self::with`] borrows it for a synchronous
/// inspection; [`Self::try_into_owned`] transfers it only when this is the last
/// owner. Debug output is opaque and does not inspect the application payload.
pub struct SharedValue<T: Send + 'static> {
    /// Stored payload or retained ownership accessed through this storage adapter.
    value: SharedStorage<T>,
}
/// Backend-specific shared ownership preserving the same protected application payload.
enum SharedStorage<T: Send + 'static> {
    /// Ordinary ownership/storage preserving its existing allocation and lifecycle semantics.
    Ordinary(
        /** Guarded shared payload retained until the last owner releases or extracts it. */
        Arc<MetadataLock<T>>,
    ),
    /// Counted caller-provisioned storage retaining the same physical generation through its final owner.
    Prepared(
        /** Guarded shared payload retained until the last owner releases or extracts it. */
        Cell<MetadataLock<T>>,
    ),
    /// Actual prepared region-frame ownership paired with its exact typed access shim.
    Regional(
        /** Guarded shared payload retained until the last owner releases or extracts it. */
        SharedValueCell<T>,
    ),
}
/// Counted region frame containing a guarded shared payload and its retirement tail.
type SharedValueCell<T> = SharedFrameValue<MetadataLock<RegionalValue<T>>>;
/// Exact frame reservation acquired before installing a regional shared value.
type SharedValueFrame<T> = FrameReservation<'static, MetadataLock<RegionalValue<T>>>;

/// Regional shared-value payload with an explicit nonrecursive retained-owner tail.
struct RegionalValue<T: Send + 'static> {
    /// Optional application payload taken before returning its regional owner backing.
    payload: Option<T>,
    /// Retained next owner used for explicit nonrecursive retirement traversal.
    next: Option<crate::memory::ErasedSharedFrame>,
}

/// Startup-prepared cells for independently retained shared values.
pub struct PreparedSharedValuePool<T: Send + 'static> {
    /// Provisioned physical shared-value cells checked out before publication.
    cells: SlotPool<'static, MaybeUninit<MetadataLock<T>>>,
}

/// One preadmitted shared value cell, empty until publication.
pub struct PreparedSharedValueReservation<T: Send + 'static> {
    /// Exclusive pre-admitted cell that becomes shared only after its payload is installed.
    cell: SlotLease<'static, MaybeUninit<MetadataLock<T>>>,
}

impl<T: Send + 'static> PreparedSharedValuePool<T> {
    /// Selected region bytes excluding allocator overhead.
    ///
    /// # Errors
    ///
    /// Returns arithmetic overflow or invalid layout for an unrepresentable cell count.
    pub fn storage_bytes(capacity: usize) -> Result<Bytes, MemoryError> {
        SlotPool::<MaybeUninit<MetadataLock<T>>>::storage_bytes(capacity)
    }

    /// Provision the actual cells before work that may retain a shared value.
    ///
    /// # Errors
    ///
    /// Propagates allocation, layout and slot-pool failures from the selected region.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: usize,
    ) -> Result<Self, MemoryError> {
        Ok(Self {
            cells: memory.slots(region, capacity, |_| Ok(MaybeUninit::uninit()))?,
        })
    }

    /// Reserve one physical cell before constructing its value.
    ///
    /// # Errors
    ///
    /// Returns the slot checkout refusal if no value cell can be admitted.
    pub fn reserve(&self) -> Result<PreparedSharedValueReservation<T>, MemoryError> {
        Ok(PreparedSharedValueReservation {
            cell: self.cells.checkout()?,
        })
    }
}

impl<T: Send + 'static> PreparedSharedValueReservation<T> {
    /// Transfer the value into the cell retained by all shared readers.
    #[must_use]
    pub fn publish(self, value: T) -> SharedValue<T> {
        SharedValue::from_reserved(self.cell, value)
    }
}
impl<T: Send + 'static> std::fmt::Debug for SharedValue<T> {
    /// Writes opaque shared-value debug output without borrowing or formatting the application payload.
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter
            .debug_struct("SharedValue")
            .finish_non_exhaustive()
    }
}
impl<T: Send + 'static> SharedValue<T> {
    /// Share the recorded payload while propagating regional owner refusal.
    ///
    /// # Errors
    ///
    /// Returns the regional ownership refusal if the stored payload cannot be retained.
    /// The original payload and owner remain unchanged.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        let value = match &self.value {
            SharedStorage::Ordinary(value) => SharedStorage::Ordinary(Arc::clone(value)),
            SharedStorage::Prepared(value) => SharedStorage::Prepared(value.try_clone()?),
            SharedStorage::Regional(value) => SharedStorage::Regional(value.try_clone()?),
        };
        Ok(Self { value })
    }

    #[must_use]
    /// Construct a `SharedValue` from its required inputs and explicit policies.
    ///
    /// # Type parameters
    /// - `T`: Value or item type.
    ///
    /// # Parameters
    /// - `value` (`T`): Value read, transformed, encoded, or stored by this operation.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn new(value: T) -> Self {
        Self {
            value: SharedStorage::Ordinary(Arc::new(MetadataLock::new(value))),
        }
    }

    /// Region bytes for one startup-provisioned value and its cell metadata.
    ///
    /// # Errors
    ///
    /// Returns a layout or storage-demand error if the cell representation cannot
    /// be represented.
    pub fn prepared_storage_bytes() -> Result<Bytes, MemoryError> {
        SlotPool::<MaybeUninit<MetadataLock<T>>>::storage_bytes(1)
    }

    /// Provision one shared value in startup-owned memory. The last handle
    /// keeps its cell checked out until the stored value is removed or dropped.
    ///
    /// # Errors
    ///
    /// Propagates selected-region allocation or initial slot checkout failure.
    pub fn prepare_region(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        value: T,
    ) -> Result<Self, MemoryError> {
        let slots = memory.slots(region, 1, |_| Ok(MaybeUninit::uninit()))?;
        Ok(Self::from_reserved(slots.checkout()?, value))
    }

    /// Reserve a shared value's physical owner before the value is produced.
    ///
    /// # Errors
    ///
    /// Returns the selected recipe frame reservation refusal before a value is produced.
    pub fn reserve_with_construction<R, E>(
        storage: &crate::EffectConstruction<R, E>,
    ) -> Result<impl FnOnce(T) -> Self + Send + 'static + use<T, R, E>, MemoryError> {
        let frame = storage.recipes.reserve()?;
        Ok(move |value| Self::from_frame(frame, value))
    }

    /// Installs the protected payload into its pre-admitted physical cell and publishes shared ownership.
    pub(crate) fn from_reserved(
        slot: SlotLease<'static, MaybeUninit<MetadataLock<T>>>,
        value: T,
    ) -> Self {
        Self {
            value: SharedStorage::Prepared(Cell::publish(slot, MetadataLock::new(value))),
        }
    }

    /// Installs the payload and empty retirement tail into the exact pre-admitted shared frame.
    fn from_frame(frame: SharedValueFrame<T>, value: T) -> Self {
        Self {
            value: SharedStorage::Regional(frame.initialize_shared(MetadataLock::new(
                RegionalValue {
                    payload: Some(value),
                    next: None,
                },
            ))),
        }
    }
    /// Borrow the contained value only for the duration of the supplied callback.
    ///
    /// # Type parameters
    /// - `A`: Application value type.
    /// - `T`: Value or item type.
    ///
    /// # Parameters
    /// - `inspect` (`impl FnOnce(&T) -> A`): The inspect supplied to this operation.
    ///
    /// # Returns
    /// Type: `Result<A, Defect>`.
    ///
    /// # Errors
    ///
    /// Returns a defect if the regional payload is unavailable or `inspect` panics.
    /// The callback runs while the payload is borrowed under its value gate.
    pub fn with<A>(&self, inspect: impl FnOnce(&T) -> A) -> Result<A, Defect> {
        let value = match &self.value {
            SharedStorage::Ordinary(value) => &**value,
            SharedStorage::Prepared(value) => &**value,
            SharedStorage::Regional(value) => {
                let value = value.value().lock();
                let value = value
                    .payload
                    .as_ref()
                    .ok_or_else(|| Defect::from(LibraryDefect::MissingInterpreterOutcome))?;
                return catch_unwind(AssertUnwindSafe(|| inspect(value)))
                    .map_err(Defect::from_panic);
            }
        }
        .lock();
        catch_unwind(AssertUnwindSafe(|| inspect(&value))).map_err(Defect::from_panic)
    }
    /// Take the guarded value when no other shared views retain it.
    ///
    /// # Type parameters
    /// - `T`: Value or item type.
    ///
    /// # Returns
    /// Type: `Result<T, Self>`.
    ///
    /// # Errors
    ///
    /// Returns this shared view if another owner retains the payload or if a
    /// regional payload is unavailable; no replacement value is fabricated.
    pub fn try_into_owned(self) -> Result<T, Self> {
        let value = match self.value {
            SharedStorage::Ordinary(value) => {
                Arc::try_unwrap(value).map_err(SharedStorage::Ordinary)
            }
            SharedStorage::Prepared(value) => {
                value.try_into_inner().map_err(SharedStorage::Prepared)
            }
            SharedStorage::Regional(value) => {
                if value.is_unique()
                    && let Some(payload) = value.value().lock().payload.take()
                {
                    return Ok(payload);
                }
                return Err(Self {
                    value: SharedStorage::Regional(value),
                });
            }
        }
        .map_err(|value| Self { value })?;
        Ok(value.into_inner())
    }
}
#[derive(Clone, Copy)]
/// Explicit resource bounds for cache.
pub enum CacheCapacity {
    /// No explicit capacity bound is imposed.
    Unbounded,
    /// The supplied positive capacity bound is enforced. Contains `NonZeroUsize`.
    Bounded(/** Strictly positive selected resource or retention bound. */ NonZeroUsize),
    /// No retention is available.
    NoRetention,
}
/// Type alias for equality in cache.
///
/// # Type parameters
/// - `K`: Key type used for identity or lookup.
type Equality<K> = Arc<dyn Fn(&K, &K) -> bool + Send + Sync>;
/// The equality, expiry, capacity, and failure-retention policies for a cache.
///
/// # Type parameters
/// - `K`: Key type used for identity or lookup.
/// - `E`: Domain-error type.
pub struct CacheConfig<K, E> {
    /// Key equality function used to identify cache entries. Type: `Equality<K>`.
    pub equal: Equality<K>,
    /// Time for which the stored value remains valid. Type: `Option<Duration>`.
    pub ttl: Option<Duration>,
    /// Settled-entry retention capacity; active producer admission is controlled separately.
    pub capacity: CacheCapacity,
    /// Predicate selecting expected errors that remain cached. Type: `Arc<dyn Fn(&E) -> bool + Send + Sync>`.
    pub cache_failure: Arc<dyn Fn(&E) -> bool + Send + Sync>,
}
impl<K, E> Clone for CacheConfig<K, E> {
    ///
    /// # Returns
    /// Type: `Self`.
    fn clone(&self) -> Self {
        Self {
            equal: Arc::clone(&self.equal),
            ttl: self.ttl,
            capacity: self.capacity,
            cache_failure: Arc::clone(&self.cache_failure),
        }
    }
}

/// Cache retention and callbacks for construction with explicit options.
pub struct CachePolicy<K, E> {
    /// Selected retention or physical-admission policy for this owner.
    capacity: CacheCapacity,
    /// Equality and failure-retention callbacks stored using the selected ownership backend.
    callbacks: PolicyCallbacks<K, E>,
}

/// Shared-capture or stateless function-pointer implementations of the same cache policies.
enum PolicyCallbacks<K, E> {
    /// Callbacks with shared captured ownership retained by the policy.
    Shared {
        /// Key-equivalence callback invoked outside the cache state gate.
        equal: Equality<K>,
        /// Caller-selected policy deciding which expected loader failures remain retainable.
        cache_failure: Arc<dyn Fn(&E) -> bool + Send + Sync>,
    },
    /// Stateless function pointers stored directly without shared capture allocation.
    Functions {
        /// Key-equivalence callback invoked outside the cache state gate.
        equal: fn(&K, &K) -> bool,
        /// Caller-selected policy deciding which expected loader failures remain retainable.
        cache_failure: fn(&E) -> bool,
    },
}

impl<K, E> CachePolicy<K, E> {
    /// Retain stateless callbacks directly in the cache owner.
    #[must_use]
    pub fn functions(
        capacity: CacheCapacity,
        equal: fn(&K, &K) -> bool,
        cache_failure: fn(&E) -> bool,
    ) -> Self {
        Self {
            capacity,
            callbacks: PolicyCallbacks::Functions {
                equal,
                cache_failure,
            },
        }
    }

    /// Applies the selected key-equivalence callback without changing key ownership.
    fn equal(&self, left: &K, right: &K) -> bool {
        match &self.callbacks {
            PolicyCallbacks::Shared { equal, .. } => equal(left, right),
            PolicyCallbacks::Functions { equal, .. } => equal(left, right),
        }
    }

    /// Applies the caller's expected-error retention policy to a settled loader failure.
    fn cache_failure(&self, error: &E) -> bool {
        match &self.callbacks {
            PolicyCallbacks::Shared { cache_failure, .. } => cache_failure(error),
            PolicyCallbacks::Functions { cache_failure, .. } => cache_failure(error),
        }
    }
}

impl<K, E> From<CacheConfig<K, E>> for CachePolicy<K, E> {
    /// Transfers configuration into the equivalent policy or storage representation without invoking business work.
    fn from(config: CacheConfig<K, E>) -> Self {
        Self {
            capacity: config.capacity,
            callbacks: PolicyCallbacks::Shared {
                equal: config.equal,
                cache_failure: config.cache_failure,
            },
        }
    }
}

impl<K, E> Clone for CachePolicy<K, E> {
    /// Retains the same callback and ownership identity rather than cloning stored application payloads.
    fn clone(&self) -> Self {
        match &self.callbacks {
            PolicyCallbacks::Shared {
                equal,
                cache_failure,
            } => Self {
                capacity: self.capacity,
                callbacks: PolicyCallbacks::Shared {
                    equal: Arc::clone(equal),
                    cache_failure: Arc::clone(cache_failure),
                },
            },
            PolicyCallbacks::Functions {
                equal,
                cache_failure,
            } => Self::functions(self.capacity, *equal, *cache_failure),
        }
    }
}
/// The lookup path selected atomically when a key is acquired by [`Cache::get_observed`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CacheObservation {
    /// A fresh settled value was reused without dispatching a producer.
    Retained,
    /// The lookup joined already active producer work for an equivalent key.
    Shared,
    /// The lookup admitted new producer work for this key.
    Loaded,
}
/// A shared successful payload and its acquisition classification; no payload clone is required.
pub struct CacheLookup<A: Send + 'static> {
    /// Shared ownership of the successful cached payload.
    pub value: SharedValue<A>,
    /// How this acquisition found or started work, even if completion races with observation.
    pub observation: CacheObservation,
}
/// Outcome-aware expiry callback invoked after producer settlement outside the cache gate.
type OutcomeTtl<A, E> = Arc<dyn Fn(&Exit<A, E>) -> Result<Option<Duration>, Defect> + Send + Sync>;
/// Retention lifetime selected after producer settlement, using the environment clock.
///
/// Expiry affects retained reuse, not execution cancellation. None means no expiry;
/// failure retention still depends on [`CacheConfig::cache_failure`].
pub enum CacheTtl<A, E> {
    /// Use one optional duration for all retainable outcomes; None retains without time expiry.
    Fixed(/** Optional retention duration; absence selects no time expiry. */ Option<Duration>),
    /// Compute an optional duration from the full settled outcome outside the cache gate; callback errors remain defects.
    Outcome(
        /** Caller-selected callback with captures retained for this policy or operation. */
        OutcomeTtl<A, E>,
    ),
}
impl<A, E> Clone for CacheTtl<A, E> {
    /// Retains the same callback and ownership identity rather than cloning stored application payloads.
    fn clone(&self) -> Self {
        match self {
            Self::Fixed(ttl) => Self::Fixed(*ttl),
            Self::Outcome(callback) => Self::Outcome(Arc::clone(callback)),
        }
    }
}
/// Admission limit for independent active producers, checked before task-provider dispatch.
pub enum CacheAdmission<E> {
    /// Allow independent active producers without an explicit admission count bound.
    Unbounded,
    /// Reject new independent work at the supplied active bound; waiters joining existing work consume no additional slot.
    Bounded {
        /// Maximum admitted independent producer count.
        maximum: NonZeroUsize,
        /// Factory producing the typed rejection when active admission is exhausted.
        capacity_error: Arc<dyn Fn() -> E + Send + Sync>,
    },
}
impl<E> Clone for CacheAdmission<E> {
    /// Retains the same callback and ownership identity rather than cloning stored application payloads.
    fn clone(&self) -> Self {
        match self {
            Self::Unbounded => Self::Unbounded,
            Self::Bounded {
                maximum,
                capacity_error,
            } => Self::Bounded {
                maximum: *maximum,
                capacity_error: Arc::clone(capacity_error),
            },
        }
    }
}
impl<E> CacheAdmission<E> {
    /// Returns the configured independent-admission bound, if one is selected.
    const fn maximum(&self) -> Option<NonZeroUsize> {
        match self {
            Self::Unbounded => None,
            Self::Bounded { maximum, .. } => Some(*maximum),
        }
    }
}
/// Outcome expiry and active admission settings used by [`Cache::make_with_options`].
pub struct CacheOptions<A, E> {
    /// Retention lifetime selection; overrides the legacy fixed TTL in `CacheConfig`.
    pub ttl: CacheTtl<A, E>,
    /// Active producer bound, independent of settled retention capacity.
    pub admission: CacheAdmission<E>,
}
impl<A, E> Clone for CacheOptions<A, E> {
    /// Retains the same callback and ownership identity rather than cloning stored application payloads.
    fn clone(&self) -> Self {
        Self {
            ttl: self.ttl.clone(),
            admission: self.admission.clone(),
        }
    }
}
/// Failure selecting a cache entry, distinguishing defects from mapped capacity refusal.
pub enum CacheSelectionError<E: Send + 'static> {
    /// Selection failed outside the expected application error channel.
    Defect(/** Retained defect with its original diagnostic ownership. */ Defect),
    /// The application mapped a physical capacity refusal into its error type.
    Capacity(
        /** Shared success or expected-error ownership retained for this outcome. */ SharedValue<E>,
    ),
}
impl<E: Send + 'static> CacheSelectionError<E> {
    /// Converts a typed selection defect or capacity refusal into its corresponding result channel.
    pub(crate) fn exit<A>(self) -> Exit<A, SharedValue<E>> {
        match self {
            Self::Defect(defect) => Exit::Die(defect),
            Self::Capacity(error) => Exit::Fail(error),
        }
    }
}

/// Complete result with shared success and expected-error ownership, preserving non-Clone payloads.
type SharedOutcome<A, E> = Exit<SharedValue<A>, SharedValue<E>>;

/// Retain an observed outcome and merge invalidation cleanup without cloning payload values.
///
/// # Errors
/// Returns the exact owner-retention refusal encountered while preserving the outcome.
pub fn clone_observed<A: Send + 'static, E: Send + 'static>(
    outcome: &SharedOutcome<A, E>,
    invalidated: bool,
    cleanup: &mut Option<Cleanup<E>>,
) -> Result<SharedOutcome<A, E>, MemoryError> {
    /// Fallibly retains shared error or defect ownership for one cleanup failure entry.
    fn clone_failure<E: Send + 'static>(
        failure: &CleanupFailure<SharedValue<E>>,
    ) -> Result<CleanupFailure<SharedValue<E>>, MemoryError> {
        Ok(match failure {
            CleanupFailure::ReleaseFailure(error) => {
                CleanupFailure::ReleaseFailure(error.try_clone()?)
            }
            CleanupFailure::ReleaseDefect(defect) => {
                CleanupFailure::ReleaseDefect(defect.try_clone()?)
            }
            CleanupFailure::ReleaseInterrupted => CleanupFailure::ReleaseInterrupted,
        })
    }
    Ok(match outcome {
        Exit::FinalizationFailed(details) => {
            let primary = if invalidated {
                PrimaryOutcome::WasInterrupted
            } else {
                match &details.primary {
                    PrimaryOutcome::Succeeded => PrimaryOutcome::Succeeded,
                    PrimaryOutcome::Failed(error) => PrimaryOutcome::Failed(error.try_clone()?),
                    PrimaryOutcome::Defected(defect) => {
                        PrimaryOutcome::Defected(defect.try_clone()?)
                    }
                    PrimaryOutcome::WasInterrupted => PrimaryOutcome::WasInterrupted,
                }
            };
            let first = clone_failure(&details.first)?;
            let mut rest = cleanup.take().unwrap_or_default();
            for failure in &details.rest {
                match clone_failure(failure) {
                    Ok(failure) => rest.push(failure),
                    Err(error) => {
                        rest.clear();
                        *cleanup = Some(rest);
                        return Err(error);
                    }
                }
            }
            Exit::FinalizationFailed(Finalization {
                primary,
                first,
                rest,
            })
        }
        Exit::Success(value) => {
            if invalidated {
                Exit::Interrupted
            } else {
                Exit::Success(value.try_clone()?)
            }
        }
        Exit::Fail(error) => {
            if invalidated {
                Exit::Interrupted
            } else {
                Exit::Fail(error.try_clone()?)
            }
        }
        Exit::Die(defect) => {
            if invalidated {
                Exit::Interrupted
            } else {
                Exit::Die(defect.try_clone()?)
            }
        }
        Exit::Interrupted => Exit::Interrupted,
    })
}

/// Primary-aware cleanup accumulator and waiter ownership retained through cache entry retirement.
struct Retirement<E: Send + 'static> {
    /// Retained complete result including primary and cleanup failure channels.
    outcome: PreparedCleanupAccumulator<(), SharedValue<E>>,
    /// Pre-admitted ordinary or prepared notification registration retained through the wait.
    notification: Option<prepared_notification::Registration>,
    /// Frame-backed notification registration selected by the current execution authority.
    framed: Option<FramedRegistration>,
}

/// Entry snapshots, diagnostic records, and cleanup controls selected before canonical shutdown.
struct ShutdownSelection<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> {
    /// Snapshot of entries selected for retirement or replacement.
    selected: CacheIndex<K, A, E>,
    /// Retained loss/cleanup diagnostic records awaiting their designated observation.
    diagnostics: CacheList<Diagnostic<K, A, E>>,
    /// Retained entry owners or physical controls kept alive through publication or cleanup.
    retained: CacheIndex<K, A, E>,
    /// Pre-admitted cleanup failure storage retained across the protected operation.
    cleanup: Option<RetirementReservation<E>>,
}

/// Notification and cleanup ownership retained by the cache shutdown driver.
struct ShutdownStorage<E: Send + 'static> {
    /// Pre-admitted ordinary or prepared notification registration retained through the wait.
    notification: Option<prepared_notification::Registration>,
    /// Frame-backed notification registration selected by the current execution authority.
    framed: Option<FramedRegistration>,
    /// Pre-admitted cleanup failure storage retained across the protected operation.
    cleanup: Option<Cleanup<E>>,
}

/// Independent cleanup accumulator and notification acquired before invalidation or shutdown.
struct RetirementReservation<E: Send + 'static> {
    /// Pre-admitted cleanup failure storage retained across the protected operation.
    cleanup: Cleanup<E>,
    /// Pre-admitted ordinary or prepared notification registration retained through the wait.
    notification: prepared_notification::Registration,
}

impl<E: Send + 'static> RetirementReservation<E> {
    /// Checks out physical operation ownership before payload construction or business dispatch.
    fn reserve<K: Send + Sync + 'static, A: Send + 'static>(
        payloads: &Payloads<K, A, E>,
    ) -> Result<Self, MemoryError> {
        Ok(Self {
            cleanup: payloads.reserve_retirement()?,
            notification: payloads.changed.listen()?,
        })
    }
}

impl<E: Send + 'static> Retirement<E> {
    /// Takes both notification registrations and destroys them outside their ownership fields, preserving cleanup unwind handling.
    fn release_waiters(&mut self) {
        let notification = self.notification.take();
        let framed = self.framed.take();
        let mut failures = crate::defect::CleanupUnwinds::new();
        failures.capture(|| drop(notification));
        failures.capture(|| drop(framed));
        failures.finish();
    }

    /// Initializes the selected ownership or state adapter from its supplied inputs.
    fn new(reservation: Option<RetirementReservation<E>>) -> Self {
        Self::from_primary(reservation, Exit::Success(()))
    }

    /// Creates retirement accumulation from the supplied primary outcome and optional reserved cleanup storage.
    fn from_primary(
        reservation: Option<RetirementReservation<E>>,
        primary: Exit<(), SharedValue<E>>,
    ) -> Self {
        let (cleanup, notification) = reservation.map_or_else(
            || (Cleanup::default(), None),
            |reservation| (reservation.cleanup, Some(reservation.notification)),
        );
        Self {
            outcome: PreparedCleanupAccumulator::from_reserved(primary, cleanup),
            notification,
            framed: None,
        }
    }

    /// Retains the observed primary failure for retirement; owner-retention refusal remains a separate memory result.
    fn with_primary<A: Send + 'static>(
        reservation: Option<RetirementReservation<E>>,
        outcome: &SharedOutcome<A, E>,
    ) -> (Self, Option<MemoryError>) {
        let primary = match outcome.primary() {
            crate::PrimaryOutcomeRef::Succeeded => Exit::Success(()),
            crate::PrimaryOutcomeRef::Failed(error) => match error.try_clone() {
                Ok(error) => Exit::Fail(error),
                Err(error) => return (Self::new(reservation), Some(error)),
            },
            crate::PrimaryOutcomeRef::Defected(defect) => match defect.try_clone() {
                Ok(defect) => Exit::Die(defect),
                Err(error) => return (Self::new(reservation), Some(error)),
            },
            crate::PrimaryOutcomeRef::WasInterrupted => Exit::Interrupted,
        };
        let mut retirement = Self::from_primary(reservation, primary);
        match retirement.append_exit(outcome) {
            Ok(()) => (retirement, None),
            Err(error) => (retirement, Some(error)),
        }
    }

    /// Adds an observed entry outcome to retirement accumulation without discarding its primary or cleanup failures.
    fn append_exit<A: Send + 'static>(
        &mut self,
        outcome: &SharedOutcome<A, E>,
    ) -> Result<(), MemoryError> {
        if let Exit::FinalizationFailed(details) = outcome {
            for failure in std::iter::once(&details.first).chain(details.rest.iter()) {
                let failure = match failure {
                    CleanupFailure::ReleaseFailure(error) => Exit::Fail(error.try_clone()?),
                    CleanupFailure::ReleaseDefect(defect) => Exit::Die(defect.try_clone()?),
                    CleanupFailure::ReleaseInterrupted => Exit::Interrupted,
                };
                self.outcome.append_cleanup(failure);
            }
        }
        Ok(())
    }

    /// Returns the complete accumulated result after the retained cleanup work has been appended.
    fn finish(self) -> Exit<(), SharedValue<E>> {
        self.outcome.finish()
    }
}

/// Key ownership selected by the cache storage backend.
pub enum EntryKey<K: Send + Sync + 'static> {
    /// Native shared key owner.
    Ordinary(
        /** Shared key ownership preserving identity through lookup and loader execution. */ Arc<K>,
    ),
    /// Key retained in a prepared cache cell.
    Prepared(
        /** Retained key owner preserving identity through lookup and producer execution. */
        CacheKey<K>,
    ),
    /// Key retained by a shared region frame.
    Regional(
        /** Counted regional key frame retained through lookup and loader execution. */
        crate::memory::SharedFrameValue<K>,
    ),
}
impl<K: Send + Sync + 'static> Deref for EntryKey<K> {
    /// Borrowed retained payload or canonical state exposed by this storage adapter.
    type Target = K;

    /// Borrows the payload or canonical state retained by this storage owner without changing generation identity.
    fn deref(&self) -> &K {
        match self {
            Self::Ordinary(key) => key,
            Self::Prepared(key) => key,
            Self::Regional(key) => key.value(),
        }
    }
}
impl<K: Send + Sync + 'static> EntryKey<K> {
    /// Fallibly retains the same backing and generation without duplicating the application payload.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        match self {
            Self::Ordinary(key) => Ok(Self::Ordinary(Arc::clone(key))),
            Self::Prepared(key) => key.try_clone().map(Self::Prepared),
            Self::Regional(key) => key.try_clone().map(Self::Regional),
        }
    }
}

/// Key recipe before physical key admission or after ownership has been installed.
enum RecipeKey<K: Send + Sync + 'static> {
    /// Work or key admission remains pending; provisional data cannot yet become a committed outcome.
    Pending(/** Unadmitted key taken once when physical key ownership is installed. */ Option<K>),
    /// Physical key ownership has been admitted and retained for reuse.
    Admitted(
        /** Retained key owner preserving identity through lookup and producer execution. */
        CacheKey<K>,
    ),
}

/// Retained key, deferred admission recipe, or exact prior admission refusal.
enum LookupKey<K: Send + Sync + 'static> {
    /// Key ownership is already retained and does not require deferred key admission.
    Owned(
        /** Retained key owner preserving identity through lookup and producer execution. */
        EntryKey<K>,
    ),
    /// Work or key admission remains pending; provisional data cannot yet become a committed outcome.
    Pending(
        /** Shared deferred key recipe reused only after physical key admission succeeds. */
        Arc<Mutex<RecipeKey<K>>>,
        /** Business-lookup or maintenance purpose governing deferred admission. */ KeyPurpose,
    ),
    /// Original admission refusal retained for the selected application mapper.
    Refused(/** Exact physical admission refusal reason. */ MemoryError),
}
#[derive(Clone, Copy)]
/// Distinguishes business lookup key admission from maintenance-only key use.
enum KeyPurpose {
    /// Business lookup selection, subject to normal open-cache admission.
    Lookup,
    /// Maintenance selection used for invalidation or replacement without starting independent producer work.
    Maintenance,
}
impl<K: Send + Sync + 'static> Clone for LookupKey<K> {
    /// Retains the same callback and ownership identity rather than cloning stored application payloads.
    fn clone(&self) -> Self {
        match self {
            Self::Owned(key) => match key.try_clone() {
                Ok(key) => Self::Owned(key),
                Err(error) => Self::Refused(error),
            },
            Self::Pending(key, purpose) => Self::Pending(Arc::clone(key), *purpose),
            Self::Refused(error) => Self::Refused(*error),
        }
    }
}

/// Caller predicate receiving the key, optional shared success, and pending-state indication.
type InvalidationPredicate<K, A> =
    Arc<dyn Fn(&K, Option<SharedValue<A>>, bool) -> bool + Send + Sync>;
/// Either a caller-selected predicate or an exact key used to select retirement candidates.
enum Invalidation<K, A: Send + 'static, Q> {
    /// Caller-supplied selection predicate evaluated against retained snapshot data outside the state gate.
    Predicate(
        /** Caller-selected callback with captures retained for this policy or operation. */
        InvalidationPredicate<K, A>,
    ),
    /// Exact key selection using the caller's configured equivalence policy.
    Key(/** Exact key selected for this invalidation operation. */ Q),
}
impl<K, A: Send + 'static, Q: Clone> Clone for Invalidation<K, A, Q> {
    /// Retains the same callback and ownership identity rather than cloning stored application payloads.
    fn clone(&self) -> Self {
        match self {
            Self::Predicate(predicate) => Self::Predicate(Arc::clone(predicate)),
            Self::Key(key) => Self::Key(key.clone()),
        }
    }
}
/// Typed entry state used by cache.
///
/// # Type parameters
/// - `A`: Application value type. Bound or type: `Send + 'static`.
/// - `E`: Domain-error type. Bound or type: `Send + 'static`.
struct EntryState<A: Send + 'static, E: Send + 'static> {
    /// Retained complete result including primary and cleanup failure channels.
    outcome: Option<SharedOutcome<A, E>>,
    /// Absolute clock deadline after which a settled entry cannot be reused; absent means no expiry.
    expires: Option<Duration>,
    /// Whether this entry has been invalidated and must no longer publish a reusable value.
    invalidated: bool,
    /// Whether final retirement has claimed this entry's outcome and cleanup ownership.
    retiring: bool,
    /// Whether an outcome observer has acknowledged this entry's retained diagnostic state.
    observed: bool,
    /// Pre-held diagnostic permit retained until loss is recorded or observation retires it.
    diagnostic: Option<SlotLease<'static, ()>>,
}
/// Typed entry used by cache.
///
/// # Type parameters
/// - `K`: Key type used for identity or lookup. Bound or type: `Send + Sync + 'static`.
/// - `A`: Application value type. Bound or type: `Send + 'static`.
/// - `E`: Domain-error type. Bound or type: `Send + 'static`.
pub struct Entry<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> {
    /// Retained key identity used for equality checks and loader invocation.
    pub(crate) key: EntryKey<K>,
    /// Mutex-protected lifecycle state shared by publication and observation.
    state: Mutex<EntryState<A, E>>,
    /// Lock-free mirror of `state.invalidated` updated under `state` lock.
    invalidated: AtomicBool,
    /// Pre-admitted success/error ownership installed when the producer result is published.
    outcome_storage: Mutex<Option<OutcomeStorage<A, E>>>,
    /// Raw producer result held until the scheduled-task settlement notice publishes it.
    produced: MetadataLock<Option<Exit<A, E>>>,
    /// Acceptance handshake preventing completion or loss from publishing before dispatch commits.
    submission: Mutex<Submission>,
    /// Notification source used after lifecycle or capacity predicates change.
    changed: Option<Event>,
    /// Frame-backed notification source for entry outcome observers.
    framed_changed: FramedNotification,
    /// Retained cancellation authority governing the admitted producer or resource operation.
    cancellation: Cancellation,
}

/// Strong ownership of a cache entry across supported storage backends.
pub enum IndexEntry<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> {
    /// Native shared entry owner.
    Ordinary(
        /** Strong entry owner preventing reuse of this physical generation. */ Arc<Entry<K, A, E>>,
    ),
    /// Prepared entry-cell owner.
    Prepared(
        /** Strong entry owner preventing reuse of this physical generation. */
        Cell<Entry<K, A, E>>,
    ),
    /// Region-frame entry owner.
    Regional(
        /** Strong entry owner preventing reuse of this physical generation. */
        crate::memory::SharedFrameValue<Entry<K, A, E>>,
    ),
}
/// Exclusive prepared cache-entry lease before publication creates shared ownership.
type EntryLease<K, A, E> = CellLease<Entry<K, A, E>>;

impl<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> Deref for IndexEntry<K, A, E> {
    /// Borrowed retained payload or canonical state exposed by this storage adapter.
    type Target = Entry<K, A, E>;

    /// Borrows the payload or canonical state retained by this storage owner without changing generation identity.
    fn deref(&self) -> &Self::Target {
        match self {
            Self::Ordinary(entry) => entry,
            Self::Prepared(entry) => entry,
            Self::Regional(entry) => entry.value(),
        }
    }
}

impl<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> IndexEntry<K, A, E> {
    /// Fallibly retains the same backing and generation without duplicating the application payload.
    pub(crate) fn try_clone(&self) -> Result<Self, MemoryError> {
        match self {
            Self::Ordinary(entry) => Ok(Self::Ordinary(Arc::clone(entry))),
            Self::Prepared(entry) => entry.try_clone().map(Self::Prepared),
            Self::Regional(entry) => entry.try_clone().map(Self::Regional),
        }
    }

    /// Installs the entry in its pre-admitted prepared cell, or wraps it in ordinary shared ownership when no cell was selected.
    fn publish(lease: Option<EntryLease<K, A, E>>, entry: Entry<K, A, E>) -> Self {
        match lease {
            Some(lease) => Self::Prepared(Cell::publish(lease, entry)),
            None => Self::Ordinary(Arc::new(entry)),
        }
    }

    /// Compares storage identity so different generations or physical entries cannot match by payload equality.
    pub(crate) fn same_entry(&self, other: &Self) -> bool {
        match (self, other) {
            (Self::Ordinary(left), Self::Ordinary(right)) => Arc::ptr_eq(left, right),
            (Self::Prepared(left), Self::Prepared(right)) => left.same_cell(right),
            (Self::Regional(left), Self::Regional(right)) => left.same_owner(right),
            _ => false,
        }
    }

    /// Creates weak identity for the same entry or cache without retaining its strong lifetime.
    pub(crate) fn downgrade(&self) -> Result<WeakIndexEntry<K, A, E>, MemoryError> {
        match self {
            Self::Ordinary(entry) => Ok(WeakIndexEntry::Ordinary(Arc::downgrade(entry))),
            Self::Prepared(entry) => entry.downgrade().map(WeakIndexEntry::Prepared),
            Self::Regional(entry) => entry.downgrade().map(WeakIndexEntry::Regional),
        }
    }
}

/// Non-owning cache index link preserving the entry backend identity.
pub enum WeakIndexEntry<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> {
    /// Weak native shared entry link.
    Ordinary(
        /** Strong entry owner preventing reuse of this physical generation. */
        Weak<Entry<K, A, E>>,
    ),
    /// Weak prepared entry-cell link.
    Prepared(
        /** Strong entry owner preventing reuse of this physical generation. */
        WeakSlot<'static, MaybeUninit<Entry<K, A, E>>>,
    ),
    /// Weak regional frame link.
    Regional(
        /** Strong entry owner preventing reuse of this physical generation. */
        WeakFrameValue<Entry<K, A, E>>,
    ),
}

impl<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> WeakIndexEntry<K, A, E> {
    /// Checks whether this weak handle denotes the given retained entry generation.
    pub(crate) fn matches_entry(&self, entry: &IndexEntry<K, A, E>) -> bool {
        match (self, entry) {
            (Self::Ordinary(weak), IndexEntry::Ordinary(entry)) => {
                std::ptr::eq(weak.as_ptr(), Arc::as_ptr(entry))
            }
            (Self::Prepared(weak), IndexEntry::Prepared(entry)) => entry.matches_weak(weak),
            (Self::Regional(weak), IndexEntry::Regional(entry)) => weak.matches_owner(entry),
            _ => false,
        }
    }

    /// Compares storage identity so different generations or physical entries cannot match by payload equality.
    pub(crate) fn same_entry(&self, other: &Self) -> bool {
        match (self, other) {
            (Self::Ordinary(left), Self::Ordinary(right)) => left.ptr_eq(right),
            (Self::Prepared(left), Self::Prepared(right)) => left.same_slot(right),
            (Self::Regional(left), Self::Regional(right)) => left.same_owner(right),
            _ => false,
        }
    }

    /// Retains the original backing if it is still live, otherwise reports that the owner is gone.
    pub(crate) fn upgrade(&self) -> Option<IndexEntry<K, A, E>> {
        match self {
            Self::Ordinary(entry) => entry.upgrade().map(IndexEntry::Ordinary),
            Self::Prepared(entry) => entry.upgrade().map(|entry| {
                // SAFETY: this weak reference originates only from a live
                // published Cell::downgrade. Upgrade checks the same live
                // slot generation and excludes exclusive retirement/take.
                IndexEntry::Prepared(unsafe { Cell::from_published(entry) })
            }),
            Self::Regional(entry) => entry.upgrade().map(IndexEntry::Regional),
        }
    }

    /// Checks whether this weak identity still has live strong backing.
    pub(crate) fn is_live(&self) -> bool {
        match self {
            Self::Ordinary(entry) => entry.strong_count() != 0,
            Self::Prepared(entry) => entry.is_live(),
            Self::Regional(entry) => entry.is_live(),
        }
    }
}
/// Fixed-capacity row retaining cache entry generations during indexing or snapshots.
type IndexTable<K, A, E> = FixedVector<'static, IndexEntry<K, A, E>>;

/// Finite retained-cache index and lookup snapshots with interchangeable backing.
pub struct PreparedCacheIndex<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> {
    /// Provisioned physical index/snapshot rows checked out for independent observations.
    slots: SlotPool<'static, IndexTable<K, A, E>>,
    /// Independent active-producer owners retained until their work settles.
    active: SlotPool<'static, IndexTable<K, A, E>>,
    /// Pre-provisioned index rows used for invalidation and replacement snapshots.
    maintenance: SlotPool<'static, IndexTable<K, A, E>>,
    /// Canonical shutdown state or independently held shutdown storage for this owner.
    shutdown: SlotPool<'static, IndexTable<K, A, E>>,
    /// Retained loss/cleanup diagnostic records awaiting their designated observation.
    diagnostics: SlotPool<'static, FixedVector<'static, Diagnostic<K, A, E>>>,
    /// Physical permits bounding retained diagnostic records before work is admitted.
    diagnostic_permits: SlotPool<'static, ()>,
    /// Pre-provisioned notification observers or physical observation permits.
    observers: SlotPool<'static, ()>,
    /// Maximum number of entry owners each prepared index row can hold.
    width: usize,
    /// Physical upper bound on simultaneous independent producer entries.
    maximum_active: NonZeroUsize,
}
impl<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> PreparedCacheIndex<K, A, E> {
    /// Caller-region bytes for the indexes and lookup table metadata.
    ///
    /// # Errors
    ///
    /// Returns arithmetic overflow or invalid layout when the selected retention,
    /// active-work, observation or diagnostic capacities cannot be represented.
    pub fn storage_bytes(
        retention: CacheCapacity,
        active: NonZeroUsize,
        concurrent_lookups: NonZeroUsize,
        diagnostics: NonZeroUsize,
        observers: NonZeroUsize,
    ) -> Result<Bytes, MemoryError> {
        let width = prepared_index_width(retention, active)?;
        let maintenance = width
            .checked_add(active.get())
            .and_then(|width| width.checked_add(diagnostics.get()))
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let tables = concurrent_lookups
            .get()
            .checked_add(1)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let width = std::alloc::Layout::array::<IndexEntry<K, A, E>>(width)
            .map_err(|_| MemoryError::InvalidLayout)?;
        let active = std::alloc::Layout::array::<IndexEntry<K, A, E>>(active.get())
            .map_err(|_| MemoryError::InvalidLayout)?;
        let records = std::alloc::Layout::array::<Diagnostic<K, A, E>>(diagnostics.get())
            .map_err(|_| MemoryError::InvalidLayout)?;
        let maintenance = std::alloc::Layout::array::<IndexEntry<K, A, E>>(maintenance)
            .map_err(|_| MemoryError::InvalidLayout)?;
        SlotPool::<IndexTable<K, A, E>>::storage_bytes(tables)?
            .checked_add(Bytes::new(width.size()).checked_mul(tables)?)?
            .checked_add(SlotPool::<IndexTable<K, A, E>>::storage_bytes(1)?)?
            .checked_add(Bytes::new(active.size()))?
            .checked_add(SlotPool::<IndexTable<K, A, E>>::storage_bytes(1)?)?
            .checked_add(Bytes::new(active.size()))?
            .checked_add(SlotPool::<IndexTable<K, A, E>>::storage_bytes(1)?)?
            .checked_add(Bytes::new(maintenance.size()))?
            .checked_add(SlotPool::<FixedVector<'static, Diagnostic<K, A, E>>>::storage_bytes(2)?)?
            .checked_add(Bytes::new(records.size()).checked_mul(2)?)?
            .checked_add(SlotPool::<()>::storage_bytes(diagnostics.get())?)?
            .checked_add(SlotPool::<()>::storage_bytes(observers.get())?)
    }
    /// Provision a live retained index and the selected concurrent lookup snapshots.
    /// Pending producers count toward membership even when settled retention is disabled.
    ///
    /// # Errors
    ///
    /// Propagates selected-region allocation, layout and pool-construction failures.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        retention: CacheCapacity,
        active: NonZeroUsize,
        concurrent_lookups: NonZeroUsize,
        diagnostics: NonZeroUsize,
        observers: NonZeroUsize,
    ) -> Result<Self, MemoryError> {
        let _ = Self::storage_bytes(
            retention,
            active,
            concurrent_lookups,
            diagnostics,
            observers,
        )?;
        let width = prepared_index_width(retention, active)?;
        let maintenance_width = width
            .checked_add(active.get())
            .and_then(|width| width.checked_add(diagnostics.get()))
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let tables = concurrent_lookups
            .get()
            .checked_add(1)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let slots = memory.slots(region, tables, |_| {
            FixedVector::prepare(memory.allocator(region)?, width)
        })?;
        let active_slots = memory.slots(region, 1, |_| {
            FixedVector::prepare(memory.allocator(region)?, active.get())
        })?;
        let shutdown = memory.slots(region, 1, |_| {
            FixedVector::prepare(memory.allocator(region)?, active.get())
        })?;
        let maintenance = memory.slots(region, 1, |_| {
            FixedVector::prepare(memory.allocator(region)?, maintenance_width)
        })?;
        let diagnostic_slots = memory.slots(region, 2, |_| {
            FixedVector::prepare(memory.allocator(region)?, diagnostics.get())
        })?;
        let diagnostic_permits = memory.slots(region, diagnostics.get(), |_| Ok(()))?;
        let observers = memory.slots(region, observers.get(), |_| Ok(()))?;
        Ok(Self {
            slots,
            active: active_slots,
            maintenance,
            shutdown,
            diagnostics: diagnostic_slots,
            diagnostic_permits,
            observers,
            width,
            maximum_active: active,
        })
    }

    /// Checks out physical operation ownership before payload construction or business dispatch.
    fn reserve(&self) -> Result<CacheIndex<K, A, E>, MemoryError> {
        CacheIndex::checkout(&self.slots)
    }

    /// Checks out the dedicated active-producer index before producer admission.
    fn reserve_active(&self) -> Result<CacheIndex<K, A, E>, MemoryError> {
        CacheIndex::checkout(&self.active)
    }

    /// Checks out the dedicated maintenance snapshot row before invalidation or replacement.
    fn reserve_maintenance(&self) -> Result<CacheIndex<K, A, E>, MemoryError> {
        CacheIndex::checkout(&self.maintenance)
    }

    /// Checks out the dedicated shutdown owner row before accepted work must be observed.
    fn reserve_shutdown(&self) -> Result<CacheIndex<K, A, E>, MemoryError> {
        CacheIndex::checkout(&self.shutdown)
    }

    /// Checks out bounded diagnostic-record storage before retirement can produce records.
    fn reserve_diagnostics(&self) -> Result<CacheList<Diagnostic<K, A, E>>, MemoryError> {
        CacheList::checkout(&self.diagnostics)
    }
}

/// Adds settled retention capacity to the active-producer bound; rejects unbounded prepared retention and arithmetic overflow.
fn prepared_index_width(
    retention: CacheCapacity,
    active: NonZeroUsize,
) -> Result<usize, MemoryError> {
    let settled = match retention {
        CacheCapacity::Bounded(capacity) => capacity.get(),
        CacheCapacity::NoRetention => 0,
        CacheCapacity::Unbounded => return Err(MemoryError::UnsupportedRunContract),
    };
    settled
        .checked_add(active.get())
        .ok_or(MemoryError::ArithmeticOverflow)
}

/// Entry-owner work list used by ordinary and prepared cache storage adapters.
type CacheIndex<K, A, E> = CacheList<IndexEntry<K, A, E>>;

/// Initial retained, active, diagnostic, shutdown, and close-notification ownership bundle.
type InitialCacheIndex<K, A, E> = (
    CacheIndex<K, A, E>,
    CacheIndex<K, A, E>,
    CacheList<Diagnostic<K, A, E>>,
    CacheIndex<K, A, E>,
    Option<RetirementReservation<E>>,
    Option<prepared_notification::Registration>,
);

/// Old and newly published entry owners transferred out of the replacement commit.
type ReplacementEntries<K, A, E> = (IndexEntry<K, A, E>, IndexEntry<K, A, E>);
/// Replacement commit decision retaining cancellation or the old/new entry owners.
type ReplacementPublicationResult<K, A, E> =
    std::ops::ControlFlow<Cancellation, ReplacementEntries<K, A, E>>;

/// Versioned snapshot references and physical payload promises needed to atomically replace an entry.
struct ReplacementPublication<'a, K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> {
    /// Monotonic membership version checked before committing an external snapshot decision.
    revision: &'a CacheRevision,
    /// Snapshot of entries selected for retirement or replacement.
    selected: &'a CacheIndex<K, A, E>,
    /// Retained loss/cleanup diagnostic records awaiting their designated observation.
    diagnostics: &'a mut CacheList<Diagnostic<K, A, E>>,
    /// Pre-held physical cache-entry cell, consumed when a new generation is published.
    entry_lease: &'a mut Option<EntryLease<K, A, E>>,
    /// Pre-admitted success/error ownership installed when the producer result is published.
    outcome_storage: &'a mut Option<OutcomeStorage<A, E>>,
}

/// Complete new-entry admission or its typed selection refusal.
type ObservedEntryAdmission<'a, K, A, E, Loader> =
    Result<AdmittedObservedEntry<'a, K, A, E, Loader>, CacheSelectionError<E>>;

/// Partially admitted entry controls with explicit rollback outside the cache state gate.
struct EntryReservationProgress<
    'a,
    K: Send + Sync + 'static,
    A: Send + 'static,
    E: Send + 'static,
    F,
> {
    /// Retained cancellation authority governing the admitted producer or resource operation.
    cancellation: Option<Cancellation>,
    /// One-shot loader dispatch or admission captures retained before publication.
    loader: Option<F>,
    /// Optional exact prepared frame reserved for the new cache-entry generation.
    entry_frame: Option<FrameReservation<'static, Entry<K, A, E>>>,
    /// Retained lease/control ownership or physical entry cell selected for this operation.
    lease: Option<EntryLease<K, A, E>>,
    /// Pre-admitted success/error ownership installed when the producer result is published.
    outcome_storage: Option<OutcomeStorage<A, E>>,
    /// Pre-held diagnostic permit retained until loss is recorded or observation retires it.
    diagnostic: Option<SlotLease<'static, ()>>,
    /// Observation or transition controls acquired before committing shared state.
    reservation: ObservationReservation<E>,
    /// Mutex-protected lifecycle state shared by publication and observation.
    state: std::sync::MutexGuard<'a, CacheState<K, A, E>>,
    /// Snapshot owners assembled outside the gate and installed only if the revision still matches.
    fresh: CacheIndex<K, A, E>,
}

/// Complete entry ownership bundle admitted before a new loader can be published.
struct AdmittedObservedEntry<'a, K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static, F>
{
    /// Retained cancellation authority governing the admitted producer or resource operation.
    cancellation: Cancellation,
    /// One-shot loader dispatch or admission captures retained before publication.
    loader: Option<F>,
    /// Optional exact prepared frame reserved for the new cache-entry generation.
    entry_frame: Option<FrameReservation<'static, Entry<K, A, E>>>,
    /// Retained lease/control ownership or physical entry cell selected for this operation.
    lease: Option<EntryLease<K, A, E>>,
    /// Pre-admitted success/error ownership installed when the producer result is published.
    outcome_storage: OutcomeStorage<A, E>,
    /// Pre-held diagnostic permit retained until loss is recorded or observation retires it.
    diagnostic: Option<SlotLease<'static, ()>>,
    /// Observation or transition controls acquired before committing shared state.
    reservation: ObservationReservation<E>,
    /// Mutex-protected lifecycle state shared by publication and observation.
    state: std::sync::MutexGuard<'a, CacheState<K, A, E>>,
    /// Snapshot owners assembled outside the gate and installed only if the revision still matches.
    fresh: CacheIndex<K, A, E>,
}

impl<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static, F>
    EntryReservationProgress<'_, K, A, E, F>
{
    /// Releases the state gate before dropping every partially admitted owner, then applies the original memory-refusal mapper.
    fn refuse(self, cache: &Cache<K, A, E>, error: MemoryError) -> CacheSelectionError<E> {
        let Self {
            state,
            fresh,
            reservation,
            diagnostic,
            outcome_storage,
            lease,
            entry_frame,
            loader,
            cancellation,
        } = self;
        drop(state);
        drop(fresh);
        drop(reservation);
        drop(diagnostic);
        drop(outcome_storage);
        drop(lease);
        drop(entry_frame);
        drop(loader);
        drop(cancellation);
        cache.index_error(error)
    }
}

/// Selected entry plus loader dispatch and displaced owners transferred after commit.
type CommittedCacheObservation<K, A, E> = (
    SelectedCacheEntry<K, A, E>,
    Option<LoaderDispatch<K, A, E>>,
    CacheIndex<K, A, E>,
    Option<ScheduledTask>,
);

/// Publication transaction retaining its state guard, observer, loader task, and replaced snapshot owners.
struct EntryPublication<'a, K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> {
    /// Observation or transition controls acquired before committing shared state.
    reservation: ObservationReservation<E>,
    /// Retained entry owner to install at the MRU back, or `None` when retained membership and LRU order are unchanged.
    retained: Option<IndexEntry<K, A, E>>,
    /// Prepared task or refusal-mapping authority selected before dispatch.
    prepared: Option<ScheduledTask>,
    /// Deferred loader invocation released only after entry publication commits.
    dispatch: Option<LoaderDispatch<K, A, E>>,
    /// Whether this observation admitted new independent producer work.
    loaded: bool,
    /// Retained entry identity whose generation cannot be recycled while this owner exists.
    entry: IndexEntry<K, A, E>,
    /// Mutex-protected lifecycle state shared by publication and observation.
    state: std::sync::MutexGuard<'a, CacheState<K, A, E>>,
    /// Snapshot owners assembled outside the gate and installed only if the revision still matches.
    fresh: CacheIndex<K, A, E>,
}

/// Snapshot-derived candidate and revision used to revalidate equality decisions before commit.
struct ObservedCacheCandidates<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> {
    /// Monotonic membership version checked before committing an external snapshot decision.
    revision: CacheRevision,
    /// Snapshot owners assembled outside the gate and installed only if the revision still matches.
    fresh: CacheIndex<K, A, E>,
    /// Equivalent reusable entry found in the versioned snapshot, if any.
    found: Option<IndexEntry<K, A, E>>,
    /// Whether selecting `found` leaves retained membership and LRU order unchanged.
    unchanged: bool,
}

/// Versioned strong entry snapshot allowing user key comparisons outside the cache gate.
struct CacheSnapshot<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> {
    /// Monotonic membership version checked before committing an external snapshot decision.
    revision: CacheRevision,
    /// Strong entry owners retained by the snapshot until validation or retirement completes.
    entries: CacheIndex<K, A, E>,
}
/// Observer permit, cleanup buffer, notification, and cancellation wait acquired before observation.
struct ObservationReservation<E: Send + 'static> {
    /// Physical permit retained for this active outcome observation.
    observer: Option<SlotLease<'static, ()>>,
    /// Pre-admitted cleanup failure storage retained across the protected operation.
    cleanup: Option<Cleanup<E>>,
    /// Pre-admitted ordinary or prepared notification registration retained through the wait.
    notification: Option<prepared_notification::Registration>,
    /// Frame-backed notification registration selected by the current execution authority.
    framed: Option<FramedRegistration>,
    /// Owned cancellation wait reserved before beginning outcome observation.
    cancelled: Option<OwnedCancellationWait>,
}

/// Selected cache entry and ownership needed by one observation or load.
pub struct SelectedCacheEntry<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> {
    /// Retained entry identity whose generation cannot be recycled while this owner exists.
    pub(crate) entry: IndexEntry<K, A, E>,
    /// Lookup classification captured atomically with entry selection.
    observation: CacheObservation,
    /// Observation or transition controls acquired before committing shared state.
    reservation: ObservationReservation<E>,
    /// Pre-admitted standalone producer task retained until dispatch or observation drop.
    independent_task: Option<ScheduledTask>,
}
/// Lookup or maintenance selection policy controlling admission after cache closure.
enum SnapshotKind {
    /// Business lookup selection, subject to normal open-cache admission.
    Lookup,
    /// Maintenance selection used for invalidation or replacement without starting independent producer work.
    Maintenance {
        /** Whether maintenance may inspect entries after admission closes. */
        allow_closed: bool,
    },
}

/// Keeps only chosen unique entry identities in their original order, dropping rejected snapshot owners.
fn retain_selected<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static>(
    entries: &mut CacheIndex<K, A, E>,
    mut choose: impl FnMut(&IndexEntry<K, A, E>) -> bool,
) {
    entries.retain(|entry| choose(entry));
    let mut index = 0usize;
    while let Some(ptr) = entries
        .get(index)
        .map(|entry| std::ptr::from_ref::<Entry<K, A, E>>(entry))
    {
        let mut position = 0usize;
        entries.retain(|entry| {
            let current = position;
            position += 1;
            current <= index || std::ptr::from_ref::<Entry<K, A, E>>(entry) != ptr
        });
        index += 1;
    }
}

/// Physical index/payload configuration and distinct memory/active-saturation refusal policies.
struct PreparedIndexSelection<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> {
    /// Prepared live-index and snapshot authority used by selection.
    index: PreparedCacheIndex<K, A, E>,
    /// Optional prepared key, entry, outcome, and retirement payload pools.
    payloads: Option<Payloads<K, A, E>>,
    /// Explicit mapper from physical storage/control refusal to the application error channel.
    on_error: Arc<dyn Fn(MemoryError) -> SharedValue<E> + Send + Sync>,
    /// Optional separately selected error factory for active-producer saturation.
    on_active: Option<Arc<dyn Fn() -> SharedValue<E> + Send + Sync>>,
    /// Optional application-selected independent producer bound overriding default admission.
    active_limit: Option<NonZeroUsize>,
    /// Whether prepared loader dispatch admits independently owned scheduled work.
    independent: bool,
}
impl<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static>
    PreparedIndexSelection<K, A, E>
{
    /// Returns the configured independent-admission bound, if one is selected.
    fn maximum(&self, admission: &CacheAdmission<E>) -> Option<NonZeroUsize> {
        self.active_limit.or_else(|| admission.maximum())
    }
}

/// Prebuilt refusal callbacks for independent memory and active-load limits.
/// A callback can clone a startup-provisioned shared value for its exact reason.
pub struct PreparedCacheRefusals<E: Send + 'static> {
    /// Prebuilt shared-result mapper retaining the original physical refusal reason.
    memory: Arc<dyn Fn(MemoryError) -> SharedValue<E> + Send + Sync>,
    /// Independent active-producer owners retained until their work settles.
    active: Arc<dyn Fn() -> SharedValue<E> + Send + Sync>,
}

impl<E: Send + 'static> Clone for PreparedCacheRefusals<E> {
    /// Retains the same callback and ownership identity rather than cloning stored application payloads.
    fn clone(&self) -> Self {
        Self {
            memory: Arc::clone(&self.memory),
            active: Arc::clone(&self.active),
        }
    }
}

impl<E: Send + 'static> PreparedCacheRefusals<E> {
    /// Select already shared results for the distinct refusal channels.
    #[must_use]
    pub fn new(
        memory: impl Fn(MemoryError) -> SharedValue<E> + Send + Sync + 'static,
        active: impl Fn() -> SharedValue<E> + Send + Sync + 'static,
    ) -> Self {
        Self {
            memory: Arc::new(memory),
            active: Arc::new(active),
        }
    }

    /// Apply the caller's shared memory-refusal policy to the original reason.
    #[must_use]
    pub fn memory(&self, reason: MemoryError) -> SharedValue<E> {
        (self.memory)(reason)
    }
}

#[derive(Clone, Copy)]
/// Monotonic snapshot version that permanently stops matching after counter exhaustion.
enum CacheRevision {
    /// Finite monotonic membership version used to validate an external snapshot before commit.
    Version(/** Monotonic snapshot membership version. */ u128),
    /// Version counter can no longer advance; snapshots never match and new admission closes.
    Exhausted,
}
impl CacheRevision {
    /// Returns true only for equal, nonexhausted snapshot revisions.
    fn matches(&self, other: &Self) -> bool {
        match (self, other) {
            (Self::Version(left), Self::Version(right)) => left == right,
            _ => false,
        }
    }

    /// Advances the snapshot version or permanently marks exhaustion on counter overflow.
    fn next(&self) -> Self {
        match self {
            Self::Version(version) => version
                .checked_add(1)
                .map_or(Self::Exhausted, Self::Version),
            Self::Exhausted => Self::Exhausted,
        }
    }
}
/// Type alias for diagnostic in cache.
///
/// # Type parameters
/// - `K`: Key type used for identity or lookup.
/// - `A`: Application value type.
/// - `E`: Domain-error type.
struct Diagnostic<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> {
    /// Retained entry identity whose generation cannot be recycled while this owner exists.
    entry: IndexEntry<K, A, E>,
    /// Reserved diagnostic capacity retained until this record is observed or destroyed.
    _permit: Option<SlotLease<'static, ()>>,
}
/// Detaches diagnostic records matching selected entry identities into the caller's admitted retirement list.
fn take_diagnostics<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static>(
    pending: &mut CacheList<Diagnostic<K, A, E>>,
    selected: &CacheIndex<K, A, E>,
    removed: &mut CacheList<Diagnostic<K, A, E>>,
) {
    let mut index = 0;
    while let Some(diagnostic) = pending.get(index) {
        if selected
            .iter()
            .any(|entry| entry.same_entry(&diagnostic.entry))
            && let Some(diagnostic) = pending.remove(index)
        {
            removed.push_reserved(diagnostic);
        } else {
            index += 1;
        }
    }
}
/// Variants of submission used by cache.
enum Submission {
    /// Work or key admission remains pending; provisional data cannot yet become a committed outcome.
    Pending(
        /** Provisional task-loss defect retained until provider acceptance commits. */
        Option<Defect>,
    ),
    /// Provider accepted the task; completion may now publish its terminal outcome.
    Accepted,
    /// Submission settlement already published and cannot be replaced by later notices.
    Finished,
}
/// Type alias for start load in cache.
///
/// # Type parameters
/// - `K`: Key type used for identity or lookup.
/// - `A`: Application value type.
/// - `E`: Domain-error type.
type StartLoad<K, A, E> = Arc<
    dyn Fn(IndexEntry<K, A, E>, WeakCache<K, A, E>, Context, Option<ScheduledTask>) + Send + Sync,
>;
/// Type-matched loader-start shim borrowing its actual erased capture frame.
type DriverStart<K, A, E> = fn(&ErasedSharedFrame, LoaderInput<K, A, E>, Option<ScheduledTask>);

/// Ordinary or regional loader-start and clock callbacks retaining their actual capture storage.
enum CacheDriver<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> {
    /// Ordinary ownership/storage preserving its existing allocation and lifecycle semantics.
    Ordinary {
        /// Type-matched loader-start callback paired with its retained captures.
        start: StartLoad<K, A, E>,
        /// Environment-selected monotonic clock used for expiry and resource-return timestamps.
        now: Arc<dyn Fn() -> Duration + Send + Sync>,
    },
    /// Actual prepared region-frame ownership paired with its exact typed access shim.
    Regional {
        /// Retained strong or weak originating-owner identity used during dispatch and settlement.
        owner: ErasedSharedFrame,
        /// Type-matched loader-start callback paired with its retained captures.
        start: DriverStart<K, A, E>,
        /// Environment-selected monotonic clock used for expiry and resource-return timestamps.
        now: fn(&ErasedSharedFrame) -> Duration,
    },
}

impl<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> CacheDriver<K, A, E> {
    /// Initializes the selected ownership or state adapter from its supplied inputs.
    fn new<F, N>(frames: Option<&FramePool<'static>>, start: F, now: N) -> Result<Self, MemoryError>
    where
        F: Fn(IndexEntry<K, A, E>, WeakCache<K, A, E>, Context, Option<ScheduledTask>)
            + Send
            + Sync
            + 'static,
        N: Fn() -> Duration + Send + Sync + 'static,
    {
        let Some(frames) = frames else {
            return Ok(Self::Ordinary {
                start: Arc::new(start),
                now: Arc::new(now),
            });
        };
        let owner = frames
            .reserve()?
            .initialize_shared((start, now))
            .into_erased();
        Ok(Self::Regional {
            owner,
            start: |owner, input, task| {
                // SAFETY: this shim and the clock shim are paired with (F, N) above.
                let (start, _) = unsafe { owner.typed_ref_unchecked::<(F, N)>() };
                start(input.entry, input.owner, input.context, task);
            },
            now: |owner| {
                // SAFETY: this shim is paired with the exact initialized (F, N).
                let (_, now) = unsafe { owner.typed_ref_unchecked::<(F, N)>() };
                now()
            },
        })
    }

    /// Invokes the environment-selected clock callback through its matching capture backend.
    fn now(&self) -> Duration {
        match self {
            Self::Ordinary { now, .. } => now(),
            Self::Regional { owner, now, .. } => now(owner),
        }
    }

    /// Transfers admitted entry and context ownership into the selected loader-start callback.
    fn start(&self, input: LoaderInput<K, A, E>, task: Option<ScheduledTask>) {
        match self {
            Self::Ordinary { start, .. } => start(input.entry, input.owner, input.context, task),
            Self::Regional { owner, start, .. } => start(owner, input, task),
        }
    }
}
/// Typed reusable loader callback receiving key, context, and result continuation.
type LoadCallback<K, A, E> = dyn Fn(&EntryKey<K>, &Context, Finish<A, E>) -> Step + Send + Sync;
/// Type-matched regional loader shim borrowing actual stored callback captures.
type StoredLoad<K, A, E> = fn(&ErasedSharedFrame, &EntryKey<K>, &Context, Finish<A, E>) -> Step;

/// Loader callback stored either in ordinary shared ownership or a prepared region frame.
enum LoadEffect<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> {
    /// Ordinary ownership/storage preserving its existing allocation and lifecycle semantics.
    Ordinary(
        /** Caller-selected callback with captures retained for this policy or operation. */
        Arc<LoadCallback<K, A, E>>,
    ),
    /// Actual prepared region-frame ownership paired with its exact typed access shim.
    Regional(
        /** Actual counted regional capture backing retained through matching callback dispatch. */
        ErasedSharedFrame,
        /** Matching typed dispatch shim for the retained regional loader capture. */
        StoredLoad<K, A, E>,
    ),
}

impl<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> LoadEffect<K, A, E> {
    /// Initializes the selected ownership or state adapter from its supplied inputs.
    fn new<F>(frames: Option<&FramePool<'static>>, load: F) -> Result<Self, MemoryError>
    where
        F: Fn(&EntryKey<K>, &Context, Finish<A, E>) -> Step + Send + Sync + 'static,
    {
        let Some(frames) = frames else {
            return Ok(Self::Ordinary(Arc::new(load)));
        };
        let owner = frames.reserve()?.initialize_shared(load).into_erased();
        Ok(Self::Regional(
            owner,
            |owner, key, context, finish| match owner.downcast_ref::<F>() {
                Some(load) => load(key, context, finish),
                None => runtime::finish(
                    finish,
                    Exit::Die(LibraryDefect::MissingInterpreterOutcome.into()),
                ),
            },
        ))
    }

    /// Fallibly retains the same backing and generation without duplicating the application payload.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        match self {
            Self::Ordinary(load) => Ok(Self::Ordinary(Arc::clone(load))),
            Self::Regional(owner, load) => Ok(Self::Regional(owner.try_clone()?, *load)),
        }
    }

    /// Executes the retained admitted loader or population operation with its selected controls.
    fn run(&self, key: &EntryKey<K>, context: &Context, finish: Finish<A, E>) -> Step {
        match self {
            Self::Ordinary(load) => load(key, context, finish),
            Self::Regional(owner, load) => load(owner, key, context, finish),
        }
    }
}

/// Admitted loader future retaining entry identity, execution authority, and nested terminal storage.
struct PreparedLoader<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> {
    /// Retained entry identity whose generation cannot be recycled while this owner exists.
    entry: IndexEntry<K, A, E>,
    /// Execution authority retained through callback execution and terminal publication.
    context: Context,
    /// Pre-reserved nested evaluation controls for the concrete loader result.
    evaluate: runtime::PreparedNestedReservation<A, E>,
    /// Reusable typed loader recipe retained without invoking business work during admission.
    load: LoadEffect<K, A, E>,
}

impl<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> PreparedLoader<K, A, E> {
    /// Executes the retained admitted loader or population operation with its selected controls.
    async fn run(self) {
        let context = self.context;
        let outcome = AssertUnwindSafe(runtime::evaluate_context_reserved(
            &context,
            self.evaluate,
            |finish| self.load.run(&self.entry.key, &context, finish),
        ))
        .catch_unwind()
        .await
        .unwrap_or_else(|panic| Exit::Die(Defect::from_panic(panic)));
        *self.entry.produced.lock() = Some(outcome);
    }
}

/// One-shot task settlement notice retaining entry and diagnostic identity after worker execution.
struct LoaderNotice<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> {
    /// Retained entry identity whose generation cannot be recycled while this owner exists.
    entry: IndexEntry<K, A, E>,
    /// Pre-held diagnostic permit retained until loss is recorded or observation retires it.
    diagnostic: IndexEntry<K, A, E>,
    /// Retained strong or weak originating-owner identity used during dispatch and settlement.
    owner: WeakCache<K, A, E>,
}

/// Deferred producer dispatch ownership released only after entry publication commits.
struct LoaderDispatch<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> {
    /// Retained strong or weak originating-owner identity used during dispatch and settlement.
    owner: WeakCache<K, A, E>,
    /// Retained entry identity whose generation cannot be recycled while this owner exists.
    entry: IndexEntry<K, A, E>,
    /// Execution authority retained through callback execution and terminal publication.
    context: Context,
}

/// Entry, weak cache owner, and execution authority transferred into the loader driver.
struct LoaderInput<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> {
    /// Retained entry identity whose generation cannot be recycled while this owner exists.
    entry: IndexEntry<K, A, E>,
    /// Retained strong or weak originating-owner identity used during dispatch and settlement.
    owner: WeakCache<K, A, E>,
    /// Execution authority retained through callback execution and terminal publication.
    context: Context,
}

impl<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> LoaderNotice<K, A, E> {
    /// Consumes the prepared task notice and publishes its retained produced result or loss defect exactly once.
    fn complete(self, event: PreparedTaskCompletion) {
        let outcome = self.entry.produced.with(Option::take);
        match event {
            PreparedTaskCompletion::Ready => {
                let outcome = outcome.unwrap_or_else(|| {
                    Exit::Die(Defect::from(LibraryDefect::MissingInterpreterOutcome))
                });
                settle(&self.entry, &self.owner, outcome, self.diagnostic);
            }
            PreparedTaskCompletion::Lost(defect) => {
                self.lost(defect);
                drop(outcome);
            }
        }
    }

    /// Defers loss during pending submission, or publishes it once after acceptance without replacing a finished outcome.
    fn lost(self, defect: Defect) {
        let publish = {
            let mut admission = self
                .entry
                .submission
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            let terminal = match &mut *admission {
                Submission::Pending(pending) => {
                    *pending = Some(defect);
                    None
                }
                Submission::Accepted => {
                    *admission = Submission::Finished;
                    Some(defect)
                }
                Submission::Finished => None,
            };
            drop(admission);
            terminal
        };
        if let Some(defect) = publish {
            settle(&self.entry, &self.owner, Exit::Die(defect), self.diagnostic);
        }
    }
}

/// Returns the concrete loader future/completion layout without running loader work.
fn loader_layout<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static>()
-> Result<Layout, MemoryError> {
    /// Derives the concrete future layout from its constructor type without invoking that constructor.
    fn future_layout<I, F: Future<Output = ()>>(_: fn(I) -> F) -> Layout {
        Layout::new::<F>()
    }
    let (result, finish) = runtime::PreparedNestedReservation::<A, E>::layouts();
    let origin = runtime::ParallelContextReservation::layout();
    let future = future_layout(PreparedLoader::<K, A, E>::run);
    let notification =
        ReservedOnce::<PreparedTaskCompletion, ()>::layout::<LoaderNotice<K, A, E>>();
    let size = result
        .size()
        .max(finish.size())
        .max(origin.size())
        .max(future.size())
        .max(notification.size());
    let alignment = result
        .align()
        .max(finish.align())
        .max(origin.align())
        .max(future.align())
        .max(notification.align());
    Layout::from_size_align(size, alignment).map_err(|_| MemoryError::InvalidLayout)
}

/// Checks out and validates exact future storage before constructing the operation future.
fn reserve_future<I, F: Future + Send + 'static>(
    frames: &FramePool<'static>,
    _: fn(I) -> F,
) -> Result<FrameReservation<'static, F>, MemoryError> {
    frames.reserve()
}

/// Scheduled-task admission result retaining the original physical refusal reason.
type LoaderTaskResult = Result<ScheduledTask, MemoryError>;
/// Pre-admitted task-construction callback or its original memory refusal.
type LoaderTaskAdmission<F> = Result<F, MemoryError>;
/// Canonical shutdown owner, physical wait storage, and terminal continuation bundle.
type ShutdownInvocation<K, A, E> = (
    Cache<K, A, E>,
    ShutdownStorage<E>,
    Finish<(), SharedValue<E>>,
    Option<FrameReservation<'static, ShutdownFinish<E>>>,
);

/// Pre-admitted terminal continuation carrying canonical cache shutdown completion.
struct ShutdownFinish<E: Send + 'static> {
    /// One-shot continuation receiving the complete terminal outcome.
    finish: Finish<(), SharedValue<E>>,
    /// Retained complete result including primary and cleanup failure channels.
    outcome: Exit<(), SharedValue<E>>,
}

impl<E: Send + 'static> Consume<(), Step> for ShutdownFinish<E> {
    /// Invokes this one-shot admitted transition and transfers its retained outcome into the terminal continuation.
    fn consume(self, (): ()) -> Step {
        self.finish.call(self.outcome).unwrap_or(Step::Done)
    }
}

/// Reserves loader future, completion notice, nested evaluation, and parallel origin before constructing a scheduled producer.
fn admit_loader<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static>(
    frames: &FramePool<'static>,
    load: LoadEffect<K, A, E>,
) -> LoaderTaskAdmission<impl FnOnce(LoaderInput<K, A, E>) -> LoaderTaskResult + use<K, A, E>> {
    let future = reserve_future(frames, PreparedLoader::<K, A, E>::run)?;
    let notice =
        ReservedOnce::<PreparedTaskCompletion, ()>::reserve::<LoaderNotice<K, A, E>>(frames)?;
    let evaluate = runtime::PreparedNestedReservation::reserve(frames)?;
    let origin = runtime::ParallelContextReservation::reserve(frames)?;
    Ok(
        move |LoaderInput {
                  entry,
                  owner,
                  context,
              }| {
            let runner_entry = entry.try_clone()?;
            let diagnostic = entry.try_clone()?;
            let context = context.parallel_prepared(entry.cancellation.try_clone()?, origin)?;
            let runner = PreparedLoader {
                entry: runner_entry,
                context,
                evaluate,
                load,
            };
            Ok(ScheduledTask::prepared(
                PreparedUnitFuture::initialize(future, runner.run()),
                notice.initialize(
                    LoaderNotice {
                        entry,
                        diagnostic,
                        owner,
                    },
                    LoaderNotice::complete,
                ),
            ))
        },
    )
}
/// Typed cache state used by cache.
///
/// # Type parameters
/// - `K`: Key type used for identity or lookup. Bound or type: `Send + Sync + 'static`.
/// - `A`: Application value type. Bound or type: `Send + 'static`.
/// - `E`: Domain-error type. Bound or type: `Send + 'static`.
struct CacheState<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> {
    /// Whether admission has been closed independently of accepted work still settling.
    closed: bool,
    /// Monotonic membership version checked before committing an external snapshot decision.
    revision: CacheRevision,
    /// Retained entry owners or physical controls kept alive through publication or cleanup.
    retained: CacheIndex<K, A, E>,
    /// Independent active-producer owners retained until their work settles.
    active: CacheIndex<K, A, E>,
    /// Retained loss/cleanup diagnostic records awaiting their designated observation.
    diagnostics: CacheList<Diagnostic<K, A, E>>,
    /// Canonical shutdown state or independently held shutdown storage for this owner.
    shutdown: CacheShutdown<E>,
    /// Pre-held entry-owner row that can retain every active producer during shutdown.
    shutdown_index: CacheIndex<K, A, E>,
    /// Pre-admitted retirement accumulator and observation held for canonical shutdown.
    shutdown_retirement: Option<RetirementReservation<E>>,
    /// Retained owner-loss defect preventing abandoned shutdown from reporting success.
    owner_loss: Option<Defect>,
}
impl<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> CacheState<K, A, E> {
    /// Reserves active, diagnostic, and shutdown list room before accepting another ordinary producer.
    fn reserve_ordinary_producer(&mut self) -> Result<(), MemoryError> {
        let outstanding = self
            .active
            .len()
            .checked_add(1)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        self.active.try_reserve_additional(1)?;
        // Each admitted producer can contribute one diagnostic at settlement,
        // and shutdown must be able to copy every still-active entry.
        self.diagnostics.try_reserve_additional(outstanding)?;
        self.shutdown_index.try_reserve_additional(outstanding)
    }

    /// Advances the membership revision; exhaustion closes admission so stale snapshots can never commit.
    fn advance_revision(&mut self) {
        self.revision = self.revision.next();
        if matches!(self.revision, CacheRevision::Exhausted) {
            self.closed = true;
        }
    }
}
/// Variants of cache shutdown used by cache.
///
/// # Type parameters
/// - `E`: Domain-error type. Bound or type: `Send + 'static`.
enum CacheShutdown<E: Send + 'static> {
    /// New operations may still be admitted and no canonical shutdown has claimed execution.
    Open,
    /// Canonical shutdown/return is running and concurrent callers must join its settlement.
    Closing,
    /// Canonical shutdown/return settled; optional retained outcome is available to its designated consumer.
    Closed(
        /** Shared success or expected-error ownership retained for this outcome. */
        Option<Exit<(), SharedValue<E>>>,
    ),
}
/// Typed inner used by cache.
///
/// # Type parameters
/// - `K`: Key type used for identity or lookup. Bound or type: `Send + Sync + 'static`.
/// - `A`: Application value type. Bound or type: `Send + 'static`.
/// - `E`: Domain-error type. Bound or type: `Send + 'static`.
struct Inner<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> {
    /// Mutex-protected lifecycle state shared by publication and observation.
    state: Mutex<CacheState<K, A, E>>,
    /// Notification source used after lifecycle or capacity predicates change.
    changed: Option<Event>,
    /// Frame-backed notification source for canonical cache shutdown completion.
    framed_closed: FramedNotification,
    /// Loader cancellation link attached to the containing execution or scope.
    parent: LoaderCancellation,
    /// Caller-selected key-equivalence, retention, and failure policy.
    config: CachePolicy<K, E>,
    /// Outcome TTL and independent active-admission policies selected by the application.
    options: CacheOptions<A, E>,
    /// Stored loader dispatch and clock callbacks over their selected ownership backend.
    driver: CacheDriver<K, A, E>,
    /// Retained loader description callback used by both ordinary and prepared dispatch.
    load_effect: LoadEffect<K, A, E>,
    /// Optional prepared index/admission configuration retained by the cache owner.
    prepared_index: Option<Arc<PreparedIndexSelection<K, A, E>>>,
    /// Optional physical recipe frames used to retain keys before business execution.
    key_frames: Option<FramePool<'static>>,
    /// Selected retention or physical-admission policy for this owner.
    capacity: Option<fn(MemoryError) -> SharedValue<E>>,
    /// Selected prepared failure storage for shared outcome accumulation.
    outcome_cleanup: Option<crate::PreparedCleanupConfig<SharedValue<E>>>,
}

/// Reserved canonical owner frame paired with its fully admitted installation payload.
type CacheOwnerInstallation<K, A, E> = (
    Option<FrameReservation<'static, Inner<K, A, E>>>,
    CacheInnerInstallation<K, A, E>,
);

/// Fully admitted cache runtime controls ready for installation into their owner backing.
struct CacheInnerInstallation<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> {
    /// Stored loader dispatch and clock callbacks over their selected ownership backend.
    driver: CacheDriver<K, A, E>,
    /// Retained loader description callback used by both ordinary and prepared dispatch.
    load_effect: LoadEffect<K, A, E>,
    /// Loader cancellation link attached to the containing execution or scope.
    parent: LoaderCancellation,
    /// Notification source used after lifecycle or capacity predicates change.
    changed: Option<Event>,
    /// Pre-admitted shutdown notification registration retained until close settles.
    shutdown_wait: Option<prepared_notification::Registration>,
    /// Mutex-protected lifecycle state shared by publication and observation.
    state: CacheState<K, A, E>,
    /// Optional physical recipe frames used to retain keys before business execution.
    key_frames: Option<FramePool<'static>>,
    /// Selected prepared failure storage for shared outcome accumulation.
    outcome_cleanup: Option<crate::PreparedCleanupConfig<SharedValue<E>>>,
}

/// Borrowed construction recipe selecting scope, loader, policy, and physical ownership authority.
struct CacheConstruction<
    'a,
    K: Send + Sync + 'static,
    A: Send + 'static,
    E: Send + 'static,
    F: Send + Sync + 'static,
> {
    /// Containing scope whose finalizer owns canonical cache or lease cleanup.
    scope: &'a Scope<SharedValue<E>>,
    /// Selected retention or physical-admission policy for this owner.
    capacity: Option<fn(MemoryError) -> SharedValue<E>>,
    /// Optional prepared index/admission configuration retained by the cache owner.
    prepared_index: &'a Option<Arc<PreparedIndexSelection<K, A, E>>>,
    /// Optional physical recipe frames used to retain keys before business execution.
    key_frames: &'a Option<FramePool<'static>>,
    /// Reusable typed loader recipe retained without invoking business work during admission.
    load: &'a LoaderRecipe<F>,
    /// Caller-selected key-equivalence, retention, and failure policy.
    config: &'a CachePolicy<K, E>,
    /// Outcome TTL and independent active-admission policies selected by the application.
    options: &'a CacheOptions<A, E>,
}

/// Initial cancellation, notification, and index owners reserved before cache publication.
struct InitialCacheState<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> {
    /// Loader cancellation link attached to the containing execution or scope.
    parent: LoaderCancellation,
    /// Notification source used after lifecycle or capacity predicates change.
    changed: Option<Event>,
    /// Complete initial retained, active, diagnostic, shutdown, and retirement storage bundle.
    indices: InitialCacheIndex<K, A, E>,
}

/// Pre-held loader, key, outcome, owner-frame, and refusal-cleanup authority for construction.
struct CacheOwnerBacking<
    K: Send + Sync + 'static,
    A: Send + 'static,
    E: Send + 'static,
    F: Send + Sync + 'static,
> {
    /// Retained loader recipe used by the prepared scheduled-task path.
    prepared_load: LoaderRecipe<F>,
    /// Reusable typed loader recipe retained without invoking business work during admission.
    load: LoaderRecipe<F>,
    /// Optional physical recipe frames used to retain keys before business execution.
    key_frames: Option<FramePool<'static>>,
    /// Selected prepared failure storage for shared outcome accumulation.
    outcome_cleanup: Option<crate::PreparedCleanupConfig<SharedValue<E>>>,
    /// Optional pre-admitted frame for the canonical cache owner state.
    owner_frame: Option<FrameReservation<'static, Inner<K, A, E>>>,
    /// Reserved cleanup-failure tail held before owner registration can be refused.
    rejection_tail: crate::CleanupFailures<SharedValue<E>>,
}

/// Reusable loader captures held by ordinary or counted regional ownership.
enum LoaderRecipe<F: Send + Sync + 'static> {
    /// Ordinary ownership/storage preserving its existing allocation and lifecycle semantics.
    Ordinary(/** Reusable loader captures retained by the selected storage owner. */ Arc<F>),
    /// Typed callback captures retained in an actual prepared shared frame.
    Stored(
        /** Reusable loader captures retained by the selected storage owner. */
        crate::memory::SharedFrameValue<F>,
    ),
}

impl<F: Send + Sync + 'static> LoaderRecipe<F> {
    /// Fallibly retains the same backing and generation without duplicating the application payload.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        match self {
            Self::Ordinary(load) => Ok(Self::Ordinary(Arc::clone(load))),
            Self::Stored(load) => load.try_clone().map(Self::Stored),
        }
    }

    /// Borrows the retained loader recipe through its ordinary or regional capture backend.
    fn value(&self) -> &F {
        match self {
            Self::Ordinary(load) => load,
            Self::Stored(load) => load.value(),
        }
    }
}
/// A scoped cache that shares in-flight loads and retains their outcomes under an explicit policy.
///
/// # Type parameters
/// - `K`: Key type used for identity or lookup. Bound or type: `Send + Sync + 'static`.
/// - `A`: Application value type. Bound or type: `Send + 'static`.
/// - `E`: Domain-error type. Bound or type: `Send + 'static`.
pub struct Cache<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> {
    /// Shared canonical owner or control state retained by this public handle.
    inner: CacheOwner<K, A, E>,
}

/// Strong ordinary or regional ownership of the canonical cache state.
enum CacheOwner<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> {
    /// Ordinary ownership/storage preserving its existing allocation and lifecycle semantics.
    Ordinary(
        /** Strong ownership of canonical state for this cache or pool generation. */
        Arc<Inner<K, A, E>>,
    ),
    /// Actual prepared region-frame ownership paired with its exact typed access shim.
    Regional(
        /** Strong ownership of canonical state for this cache or pool generation. */
        SharedFrameValue<Inner<K, A, E>>,
    ),
}

/// Non-owning cache identity used by producers without extending canonical cache ownership.
enum WeakCache<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> {
    /// Ordinary ownership/storage preserving its existing allocation and lifecycle semantics.
    Ordinary(
        /** Weak identity that does not extend the original owner's strong lifetime. */
        Weak<Inner<K, A, E>>,
    ),
    /// Actual prepared region-frame ownership paired with its exact typed access shim.
    Regional(
        /** Weak identity that does not extend the original owner's strong lifetime. */
        WeakFrameValue<Inner<K, A, E>>,
    ),
}

impl<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> CacheOwner<K, A, E> {
    /// Creates weak identity for the same entry or cache without retaining its strong lifetime.
    fn downgrade(&self) -> Result<WeakCache<K, A, E>, MemoryError> {
        match self {
            Self::Ordinary(owner) => Ok(WeakCache::Ordinary(Arc::downgrade(owner))),
            Self::Regional(owner) => owner.downgrade().map(WeakCache::Regional),
        }
    }
}

impl<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> WeakCache<K, A, E> {
    /// Retains the original backing if it is still live, otherwise reports that the owner is gone.
    fn upgrade(&self) -> Option<CacheOwner<K, A, E>> {
        match self {
            Self::Ordinary(owner) => owner.upgrade().map(CacheOwner::Ordinary),
            Self::Regional(owner) => owner.upgrade().map(CacheOwner::Regional),
        }
    }

    /// Fallibly retains the same backing and generation without duplicating the application payload.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        match self {
            Self::Ordinary(owner) => Ok(Self::Ordinary(owner.clone())),
            Self::Regional(owner) => owner.try_clone().map(Self::Regional),
        }
    }
}

impl<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> Deref for CacheOwner<K, A, E> {
    /// Borrowed retained payload or canonical state exposed by this storage adapter.
    type Target = Inner<K, A, E>;

    /// Borrows the payload or canonical state retained by this storage owner without changing generation identity.
    fn deref(&self) -> &Self::Target {
        match self {
            Self::Ordinary(owner) => owner,
            Self::Regional(owner) => owner.value(),
        }
    }
}
impl<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> Cache<K, A, E> {
    /// Retains the cache's selected physical-refusal mapping callbacks without allocating replacement controls.
    pub(crate) fn memory_mapper(&self) -> CacheMemoryMapper<E> {
        CacheMemoryMapper {
            prepared: self
                .inner
                .prepared_index
                .as_ref()
                .map(|selection| Arc::clone(&selection.on_error)),
            ordinary: self.inner.capacity,
        }
    }

    /// Retain this cache's selected ownership without terminating on refusal.
    ///
    /// # Errors
    ///
    /// Returns a regional ownership refusal if this cache cannot be retained.
    /// The original cache and its recorded outcomes remain unchanged.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        let inner = match &self.inner {
            CacheOwner::Ordinary(owner) => CacheOwner::Ordinary(Arc::clone(owner)),
            CacheOwner::Regional(owner) => CacheOwner::Regional(owner.try_clone()?),
        };
        Ok(Self { inner })
    }
}
// Reusable factories retain their selected cache or defer its exact refusal.
// These descriptors reuse existing mapper controls and allocate no storage.
/// Reusable factory capture retaining either a cache owner or its exact retention refusal.
pub enum CacheCapture<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> {
    /// Cache ownership was retained successfully.
    Ready(/** Retained canonical cache owner captured by the reusable operation. */ Cache<K, A, E>),
    /// Retention failed and the original mapping authority is retained.
    Refused(
        /** Original retention refusal and its unchanged application mapping authority. */
        CacheRefusal<E>,
    ),
}
/// Capacity-error mapping authority retained without allocating new callback controls.
pub struct CacheMemoryMapper<E: Send + 'static> {
    /// Prepared task or refusal-mapping authority selected before dispatch.
    prepared: Option<Arc<dyn Fn(MemoryError) -> SharedValue<E> + Send + Sync>>,
    /// Ordinary function-pointer mapping authority retained without another callback allocation.
    ordinary: Option<fn(MemoryError) -> SharedValue<E>>,
}
impl<E: Send + 'static> Clone for CacheMemoryMapper<E> {
    /// Retains the same callback and ownership identity rather than cloning stored application payloads.
    fn clone(&self) -> Self {
        Self {
            prepared: self.prepared.as_ref().map(Arc::clone),
            ordinary: self.ordinary,
        }
    }
}
impl<E: Send + 'static> CacheMemoryMapper<E> {
    /// Applies the original capacity mapper, preserving physical refusal versus defect channels.
    pub(crate) fn map(&self, error: MemoryError) -> CacheSelectionError<E> {
        if let Some(mapper) = &self.prepared {
            return CacheSelectionError::Capacity(mapper(error));
        }
        self.ordinary.map_or_else(
            || CacheSelectionError::Defect(Defect::from(error)),
            |mapper| match catch_unwind(AssertUnwindSafe(|| mapper(error))) {
                Ok(error) => CacheSelectionError::Capacity(error),
                Err(panic) => CacheSelectionError::Defect(Defect::from_panic(panic)),
            },
        )
    }
}
/// Deferred cache retention refusal with its original application mapping callbacks.
pub struct CacheRefusal<E: Send + 'static> {
    /// Exact refusal reason retained until the original mapping policy is applied.
    error: MemoryError,
    /// Prepared task or refusal-mapping authority selected before dispatch.
    prepared: Option<Arc<dyn Fn(MemoryError) -> SharedValue<E> + Send + Sync>>,
    /// Ordinary function-pointer mapping authority retained without another callback allocation.
    ordinary: Option<fn(MemoryError) -> SharedValue<E>>,
}
impl<E: Send + 'static> CacheRefusal<E> {
    /// Applies the original capacity mapper, preserving physical refusal versus defect channels.
    fn map(&self, error: MemoryError) -> CacheSelectionError<E> {
        if let Some(mapper) = &self.prepared {
            return CacheSelectionError::Capacity(mapper(error));
        }
        self.ordinary.map_or_else(
            || CacheSelectionError::Defect(Defect::from(error)),
            |mapper| match catch_unwind(AssertUnwindSafe(|| mapper(error))) {
                Ok(error) => CacheSelectionError::Capacity(error),
                Err(panic) => CacheSelectionError::Defect(Defect::from_panic(panic)),
            },
        )
    }
}
impl<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> CacheCapture<K, A, E> {
    /// Initializes the selected ownership or state adapter from its supplied inputs.
    pub(crate) fn new(cache: &Cache<K, A, E>) -> Self {
        match cache.try_clone() {
            Ok(cache) => Self::Ready(cache),
            Err(error) => Self::Refused(CacheRefusal {
                error,
                prepared: cache
                    .inner
                    .prepared_index
                    .as_ref()
                    .map(|selection| Arc::clone(&selection.on_error)),
                ordinary: cache.inner.capacity,
            }),
        }
    }
    /// Fallibly retains this captured cache or maps its previously recorded refusal with the original authority.
    fn retain(&self) -> Result<Cache<K, A, E>, CacheSelectionError<E>> {
        match self {
            Self::Ready(cache) => cache.try_clone().map_err(|error| cache.index_error(error)),
            Self::Refused(refused) => Err(refused.map(refused.error)),
        }
    }
    /// Returns the retained cache through success or the original mapped selection-failure channel.
    pub(crate) fn retained_exit(&self) -> Exit<Cache<K, A, E>, SharedValue<E>> {
        match self.retain() {
            Ok(cache) => Exit::Success(cache),
            Err(error) => error.exit(),
        }
    }
    /// Maps index/ownership refusal using this cache's selected application refusal policy.
    fn index_error(&self, error: MemoryError) -> CacheSelectionError<E> {
        match self {
            Self::Ready(cache) => cache.index_error(error),
            Self::Refused(refused) => refused.map(error),
        }
    }
}
impl<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> Clone
    for CacheCapture<K, A, E>
{
    /// Retains the same callback and ownership identity rather than cloning stored application payloads.
    fn clone(&self) -> Self {
        match self {
            Self::Ready(cache) => Self::new(cache),
            Self::Refused(refused) => Self::Refused(CacheRefusal {
                error: refused.error,
                prepared: refused.prepared.as_ref().map(Arc::clone),
                ordinary: refused.ordinary,
            }),
        }
    }
}

///
/// # Type parameters
/// - `A`: Bounds: `Send + 'static`.
/// - `E`: Bounds: `Send + 'static`.
///
/// # Parameters
/// - `outcome` (`Exit<A, E>`): Complete terminal outcome, including expected errors and cleanup failures.
///
/// # Returns
/// Type: `SharedOutcome<A, E>`.
/// Returns `SharedOutcome<A, E>`.
fn share<A: Send + 'static, E: Send + 'static>(outcome: Exit<A, E>) -> SharedOutcome<A, E> {
    share_with(outcome, SharedValue::new, SharedValue::new)
}

/// Transforms owned success and expected errors into shared owners while preserving every outcome family.
fn share_with<A: Send + 'static, E: Send + 'static>(
    outcome: Exit<A, E>,
    share_value: impl FnOnce(A) -> SharedValue<A>,
    share_error: impl FnMut(E) -> SharedValue<E>,
) -> SharedOutcome<A, E> {
    let outcome = outcome.map_error(share_error);
    match outcome {
        Exit::Success(value) => Exit::Success(share_value(value)),
        Exit::Fail(error) => Exit::Fail(error),
        Exit::Die(defect) => Exit::Die(defect),
        Exit::Interrupted => Exit::Interrupted,
        Exit::FinalizationFailed(details) => Exit::FinalizationFailed(details),
    }
}
///
/// # Type parameters
/// - `K`: Bounds: `Send + Sync + 'static`.
/// - `A`: Bounds: `Send + 'static`.
/// - `E`: Bounds: `Send + 'static`.
///
/// # Parameters
/// - `entry` (`&IndexEntry<K, A, E>`): Stored record or event selected for this transition.
/// - `owner` (`&WeakCache<K, A, E>`): Worker or scope identity used to fence stale operations.
/// - `original` (`Exit<A, E>`): The original supplied to this operation.
///
/// # Returns
/// Type: `()`.
fn settle<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static>(
    entry: &IndexEntry<K, A, E>,
    owner: &WeakCache<K, A, E>,
    original: Exit<A, E>,
    diagnostic: IndexEntry<K, A, E>,
) {
    let result = catch_unwind(AssertUnwindSafe(|| {
        let keep = match &original {
            Exit::Success(_) => true,
            Exit::Fail(error) => owner
                .upgrade()
                .is_some_and(|owner| owner.config.cache_failure(error)),
            Exit::Die(_) | Exit::Interrupted | Exit::FinalizationFailed(_) => false,
        };
        let expires = match owner.upgrade() {
            Some(owner) if keep => {
                let ttl = match &owner.options.ttl {
                    CacheTtl::Fixed(ttl) => *ttl,
                    CacheTtl::Outcome(callback) => callback(&original)?,
                };
                ttl.map(|ttl| {
                    owner
                        .driver
                        .now()
                        .checked_add(ttl)
                        .ok_or_else(|| Defect::from(LibraryDefect::ClockDeadlineOverflow))
                })
                .transpose()?
            }
            Some(_) | None => None,
        };
        Ok::<_, Defect>((keep, expires))
    }));
    let (ttl_failure, mut keep, expires) = match result {
        Ok(Ok((keep, expires))) => (None, keep, expires),
        Ok(Err(defect)) => (Some(defect), false, None),
        Err(panic) => (Some(Defect::from_panic(panic)), false, None),
    };
    let storage = entry
        .outcome_storage
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
        .take();
    let Some(storage) = storage else { return };
    let outcome = catch_unwind(AssertUnwindSafe(|| storage.publish(original, ttl_failure)))
        .unwrap_or_else(|panic| {
            keep = false;
            Exit::Die(Defect::from_panic(panic))
        });
    publish_settlement(
        entry,
        owner,
        CachePublication::settled(outcome, diagnostic),
        keep,
        expires,
    );
}

/// Shared-result representation preserving all primary and cleanup outcome families.
enum CachePublication<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> {
    /// Shared successful producer value retained without cloning the application payload.
    Success(
        /** Shared success or expected-error ownership retained for this outcome. */ SharedValue<A>,
    ),
    /// Shared expected application failure preserving the producer's error channel.
    Fail(
        /** Shared success or expected-error ownership retained for this outcome. */ SharedValue<E>,
    ),
    /// Defect outcome retained independently of expected application errors.
    Die(/** Retained defect with its original diagnostic ownership. */ Defect),
    /// Cancellation or interrupted admission preserved without fabricating an application error.
    Interrupted,
    /// Primary outcome and appended cleanup failures preserved together.
    Finalization(
        /** Shared success or expected-error ownership retained for this outcome. */
        Finalization<SharedValue<E>>,
        /** Strong entry owner preventing reuse of this physical generation. */ IndexEntry<K, A, E>,
    ),
}
impl<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> CachePublication<K, A, E> {
    /// Converts a settled shared outcome into its publication branch, retaining diagnostic entry ownership only for appended finalization failures.
    fn settled(outcome: SharedOutcome<A, E>, diagnostic: IndexEntry<K, A, E>) -> Self {
        match outcome {
            Exit::Success(value) => Self::Success(value),
            Exit::Fail(error) => Self::Fail(error),
            Exit::Die(defect) => Self::Die(defect),
            Exit::Interrupted => Self::Interrupted,
            Exit::FinalizationFailed(details) => Self::Finalization(details, diagnostic),
        }
    }
}

/// Publishes dispatch refusal without allowing a provisional task completion to override it.
fn publish_refusal<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static>(
    entry: &IndexEntry<K, A, E>,
    owner: &WeakCache<K, A, E>,
    mapper: Option<fn(MemoryError) -> SharedValue<E>>,
    error: MemoryError,
) {
    let publication = mapper.map_or_else(
        || CachePublication::Die(Defect::from(error)),
        |mapper| match catch_unwind(AssertUnwindSafe(|| mapper(error))) {
            Ok(error) => CachePublication::Fail(error),
            Err(panic) => CachePublication::Die(Defect::from_panic(panic)),
        },
    );
    publish_settlement(entry, owner, publication, false, None);
}

/// Publishes the producer result, retention deadline, and diagnostic ownership while preserving invalidation and submission races.
fn publish_settlement<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static>(
    entry: &IndexEntry<K, A, E>,
    owner: &WeakCache<K, A, E>,
    publication: CachePublication<K, A, E>,
    keep: bool,
    expires: Option<Duration>,
) {
    let independent = owner.upgrade().is_some_and(|owner| {
        owner
            .prepared_index
            .as_ref()
            .is_some_and(|selection| selection.independent)
    });
    // Retain a refused publication here until the owner's state gate is released.
    let mut publication = Some(publication);
    let mut publish = || {
        let mut state = entry
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if state.outcome.is_some() {
            return None;
        }
        let publication = publication.take()?;
        let eligible = !independent && !state.retiring && !state.observed;
        let (outcome, diagnostic) = match publication {
            CachePublication::Success(value) => (Exit::Success(value), None),
            CachePublication::Fail(error) => (Exit::Fail(error), None),
            CachePublication::Die(defect) => (Exit::Die(defect), None),
            CachePublication::Interrupted => (Exit::Interrupted, None),
            CachePublication::Finalization(details, backup) => (
                Exit::FinalizationFailed(details),
                eligible.then_some(backup),
            ),
        };
        state.outcome = Some(outcome);
        state.expires = expires;
        Some((state.invalidated, diagnostic, state.diagnostic.take()))
    };
    if let Some(owner) = owner.upgrade() {
        // Serialize publication against eviction. Each transition can add only one
        // completed retained element, so at most one element must retire.
        let mut state = owner
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let Some((invalidated, diagnostic, mut permit)) = publish() else {
            drop(state);
            drop(publication);
            return;
        };
        // Both admission paths install one active owner before dispatch. First
        // publication removes it; duplicate publications were rejected above.
        // Retiring/draining entries suppress diagnostics. A completed notice
        // nevertheless supplies its own admitted owner for defensive recovery.
        let active_position = state
            .active
            .iter()
            .position(|candidate| candidate.same_entry(entry));
        let active = active_position.and_then(|index| state.active.remove(index));
        state
            .active
            .retain(|candidate| !candidate.same_entry(entry));
        let mut released_active = active;
        if let Some(backup) = diagnostic {
            state.diagnostics.push_reserved(Diagnostic {
                entry: released_active.take().unwrap_or(backup),
                _permit: permit.take(),
            });
        }
        let drop_current = !keep
            || invalidated
            || state.closed
            || matches!(owner.config.capacity, CacheCapacity::NoRetention);
        let discarded_position = settlement_discard_position(
            &state.retained,
            entry,
            owner.config.capacity,
            drop_current,
        );
        let discarded = discarded_position.and_then(|position| state.retained.remove(position));
        state.advance_revision();
        drop(state);
        let mut failures = crate::defect::CleanupUnwinds::new();
        failures.capture(|| drop(discarded));
        failures.capture(|| drop(released_active));
        failures.capture(|| drop(permit));
        failures.capture(|| notify_entry(entry));
        if let Some(payloads) = owner
            .prepared_index
            .as_ref()
            .and_then(|selection| selection.payloads.as_ref())
        {
            failures.capture(|| payloads.changed.notify_all());
        }
        if let Some(changed) = &owner.changed {
            failures.capture(|| notify_all(changed));
        }
        failures.finish();
    } else if publish().is_some() {
        notify_entry(entry);
    }
}

/// Finds the retained index position of the entry that must be discarded after settlement policy is applied.
fn settlement_discard_position<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static>(
    retained: &CacheIndex<K, A, E>,
    entry: &IndexEntry<K, A, E>,
    capacity: CacheCapacity,
    drop_current: bool,
) -> Option<usize> {
    if drop_current {
        retained
            .iter()
            .position(|candidate| candidate.same_entry(entry))
    } else if let CacheCapacity::Bounded(capacity) = capacity {
        let mut completed = retained
            .iter()
            .enumerate()
            .filter_map(|(index, candidate)| {
                candidate
                    .state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .outcome
                    .is_some()
                    .then_some(index)
            });
        let oldest = completed.next();
        if completed.count() >= capacity.get() {
            oldest
        } else {
            None
        }
    } else {
        None
    }
}

/// Notifies entry and cache waiters after publication, outside the cache and entry state gates.
fn notify_entry<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static>(
    entry: &IndexEntry<K, A, E>,
) {
    let mut failures = crate::defect::CleanupUnwinds::new();
    failures.capture(|| entry.cancellation.unlink());
    failures.capture(|| entry.framed_changed.notify_all());
    if let Some(changed) = &entry.changed {
        failures.capture(|| notify_all(changed));
    }
    failures.finish();
}
impl<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> Cache<K, A, E> {
    /// Exact compiler-derived `RunFrames::work` frame `Layout` covering the cache owner
    /// (`Inner<K, A, E>`), prepared loader frames, and canonical shutdown future/settlement frames.
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if the combined layout cannot be represented.
    pub fn work_frame_layout() -> Result<Layout, MemoryError> {
        const fn future_layout<I, F: Future>(_: fn(I) -> F) -> Layout {
            Layout::new::<F>()
        }
        let inner = Layout::new::<Inner<K, A, E>>();
        let loader = loader_layout::<K, A, E>()?;
        let shutdown_finish = Layout::new::<ShutdownFinish<E>>();
        let shutdown_future = future_layout(Self::finish_shutdown);
        let size = inner
            .size()
            .max(loader.size())
            .max(shutdown_finish.size())
            .max(shutdown_future.size());
        let align = inner
            .align()
            .max(loader.align())
            .max(shutdown_finish.align())
            .max(shutdown_future.align());
        Layout::from_size_align(size, align)
            .map(|layout| layout.pad_to_align())
            .map_err(|_| MemoryError::InvalidLayout)
    }

    /// Lazily construct a scoped cache with legacy fixed TTL and unbounded active admission.
    ///
    /// R supplies clock and task spawner. Retention still follows config.capacity and
    /// `cache_failure`. Use `make_with_options` for explicit active admission and outcome
    /// TTL. Scope closure cancels and joins owned producers.
    pub fn make<R: HasClock + HasTaskSpawner + Send + Sync + 'static>(
        scope: Scope<SharedValue<E>>,
        config: CacheConfig<K, E>,
        load: impl Fn(&K) -> Effect<A, E, R> + Send + Sync + 'static,
    ) -> Effect<Self, SharedValue<E>, R> {
        let options = CacheOptions {
            ttl: CacheTtl::Fixed(config.ttl),
            admission: CacheAdmission::Unbounded,
        };
        cache! {
            scope: scope,
            config: config,
            options: options,
            load: load,
        }
    }

    /// Lazily create a scoped cache with explicit retention, expiry and active admission.
    ///
    /// `R` supplies clock and task-spawner capabilities and is retained by the engine.
    /// Equivalent keys share one producer. Active capacity is checked before dispatch;
    /// outcome TTL and failure-retention callbacks run outside the state gate. The
    /// scope owns shutdown and joins producer cleanup, including abandonment.
    pub fn make_with_options<R: HasClock + HasTaskSpawner + Send + Sync + 'static>(
        scope: Scope<SharedValue<E>>,
        config: CacheConfig<K, E>,
        options: CacheOptions<A, E>,
        load: impl Fn(&K) -> Effect<A, E, R> + Send + Sync + 'static,
    ) -> Effect<Self, SharedValue<E>, R> {
        Self::make_with_shared_key(scope, config, options, move |key| load(&key))
    }

    /// Create the same scoped cache using a shared owned key for a deferred loader body.
    /// Sharing the engine's existing Arc key avoids a hidden key Clone requirement and
    /// permits the loader to retain it across asynchronous Effect binds. Policies and
    /// producer ownership are identical to `make_with_options`; no payload is copied.
    pub fn make_with_shared_key<R: HasClock + HasTaskSpawner + Send + Sync + 'static>(
        scope: Scope<SharedValue<E>>,
        config: CacheConfig<K, E>,
        options: CacheOptions<A, E>,
        load: impl Fn(Arc<K>) -> Effect<A, E, R> + Send + Sync + 'static,
    ) -> Effect<Self, SharedValue<E>, R> {
        Self::make_with_index(
            scope,
            config,
            options,
            None,
            None,
            Self::ordinary_loader(load),
        )
    }

    /// Retain the cache construction and loader recipes in the caller's storage.
    pub fn make_with_storage<R: HasClock + HasTaskSpawner + Send + Sync + 'static>(
        storage: &crate::EffectConstruction<R, SharedValue<E>>,
        scope: Scope<SharedValue<E>>,
        config: CacheConfig<K, E>,
        options: CacheOptions<A, E>,
        load: impl Fn(Arc<K>) -> Effect<A, E, R> + Send + Sync + 'static,
    ) -> Effect<Self, SharedValue<E>, R> {
        Self::make_with_index(
            scope,
            config,
            options,
            None,
            Some((storage, false)),
            Self::ordinary_loader(load),
        )
    }

    /// Construct a cache in caller storage whose loader borrows its key.
    pub fn make_borrowed_with_storage<R: HasClock + HasTaskSpawner + Send + Sync + 'static>(
        storage: &crate::EffectConstruction<R, SharedValue<E>>,
        scope: Scope<SharedValue<E>>,
        config: impl Into<CachePolicy<K, E>>,
        options: CacheOptions<A, E>,
        load: impl Fn(&K) -> Effect<A, E, R> + Send + Sync + 'static,
    ) -> Effect<Self, SharedValue<E>, R> {
        Self::make_with_index(
            scope,
            config,
            options,
            None,
            Some((storage, true)),
            move |key| load(key),
        )
    }

    /// Select a physically prepared membership index and fixed lookup snapshots
    /// with an Arc-key loader. [`Self::make_prepared`] also selects inline
    /// key and outcome storage.
    pub fn make_with_prepared_index<R: HasClock + HasTaskSpawner + Send + Sync + 'static>(
        scope: Scope<SharedValue<E>>,
        config: CacheConfig<K, E>,
        options: CacheOptions<A, E>,
        index: PreparedCacheIndex<K, A, E>,
        on_error: impl Fn(MemoryError) -> E + Send + Sync + 'static,
        load: impl Fn(Arc<K>) -> Effect<A, E, R> + Send + Sync + 'static,
    ) -> Effect<Self, SharedValue<E>, R> {
        Self::make_with_index(
            scope,
            config,
            options,
            Some(Arc::new(PreparedIndexSelection {
                index,
                payloads: None,
                on_error: Arc::new(move |error| SharedValue::new(on_error(error))),
                on_active: None,
                active_limit: None,
                independent: false,
            })),
            None,
            Self::ordinary_loader(load),
        )
    }

    /// Create a cache with region-backed indexes and inline key and outcome storage.
    /// The loader receives a shared key handle it may retain across asynchronous work.
    pub fn make_prepared<R: HasClock + HasTaskSpawner + Send + Sync + 'static>(
        scope: Scope<SharedValue<E>>,
        config: CacheConfig<K, E>,
        options: CacheOptions<A, E>,
        storage: PreparedCacheStorage<K, A, E>,
        on_capacity: impl Fn(MemoryError) -> E + Send + Sync + 'static,
        load: impl Fn(CacheKey<K>) -> Effect<A, E, R> + Send + Sync + 'static,
    ) -> Effect<Self, SharedValue<E>, R> {
        Self::make_prepared_inner(
            scope,
            config,
            options,
            PreparedIndexSelection {
                index: storage.index,
                payloads: Some(storage.payloads),
                on_error: Arc::new(move |error| SharedValue::new(on_capacity(error))),
                on_active: None,
                active_limit: None,
                independent: false,
            },
            load,
        )
    }

    /// Create a prepared cache with shared results for memory and active-limit refusals.
    pub fn make_prepared_with_refusals<R: HasClock + HasTaskSpawner + Send + Sync + 'static>(
        scope: Scope<SharedValue<E>>,
        config: CacheConfig<K, E>,
        options: CacheOptions<A, E>,
        storage: PreparedCacheStorage<K, A, E>,
        refusals: PreparedCacheRefusals<E>,
        load: impl Fn(CacheKey<K>) -> Effect<A, E, R> + Send + Sync + 'static,
    ) -> Effect<Self, SharedValue<E>, R> {
        Self::make_prepared_inner(
            scope,
            config,
            options,
            PreparedIndexSelection {
                index: storage.index,
                payloads: Some(storage.payloads),
                on_error: refusals.memory,
                on_active: Some(refusals.active),
                active_limit: None,
                independent: false,
            },
            load,
        )
    }

    /// Prepare independent calls with no retained membership. Closing drains
    /// accepted loaders and caller cancellation still joins their owned cleanup.
    pub fn make_prepared_independent<R: HasClock + HasTaskSpawner + Send + Sync + 'static>(
        scope: Scope<SharedValue<E>>,
        admission: CacheAdmission<E>,
        storage: PreparedCacheStorage<K, A, E>,
        refusals: PreparedCacheRefusals<E>,
        load: impl Fn(CacheKey<K>) -> Effect<A, E, R> + Send + Sync + 'static,
    ) -> Effect<Self, SharedValue<E>, R> {
        Self::make_prepared_inner(
            scope,
            CacheConfig {
                equal: Arc::new(|_, _| false),
                ttl: None,
                capacity: CacheCapacity::NoRetention,
                cache_failure: Arc::new(|_| false),
            },
            CacheOptions {
                ttl: CacheTtl::Fixed(None),
                admission,
            },
            PreparedIndexSelection {
                index: storage.index,
                payloads: Some(storage.payloads),
                on_error: refusals.memory,
                on_active: Some(refusals.active),
                active_limit: None,
                independent: true,
            },
            load,
        )
    }

    /// Builds a prepared cache using independently selected physical-memory and active-saturation refusal callbacks.
    pub(crate) fn make_prepared_with_active_refusals<
        R: HasClock + HasTaskSpawner + Send + Sync + 'static,
    >(
        scope: Scope<SharedValue<E>>,
        config: CacheConfig<K, E>,
        ttl: CacheTtl<A, E>,
        active: NonZeroUsize,
        storage: PreparedCacheStorage<K, A, E>,
        refusals: PreparedCacheRefusals<E>,
        load: impl Fn(CacheKey<K>) -> Effect<A, E, R> + Send + Sync + 'static,
    ) -> Effect<Self, SharedValue<E>, R> {
        Self::make_prepared_inner(
            scope,
            config,
            CacheOptions {
                ttl,
                admission: CacheAdmission::Unbounded,
            },
            PreparedIndexSelection {
                index: storage.index,
                payloads: Some(storage.payloads),
                on_error: refusals.memory,
                on_active: Some(refusals.active),
                active_limit: Some(active),
                independent: false,
            },
            load,
        )
    }

    /// Constructs the prepared cache owner only after selected index, payload, and refusal controls are admitted.
    fn make_prepared_inner<R: HasClock + HasTaskSpawner + Send + Sync + 'static>(
        scope: Scope<SharedValue<E>>,
        config: CacheConfig<K, E>,
        options: CacheOptions<A, E>,
        selection: PreparedIndexSelection<K, A, E>,
        load: impl Fn(CacheKey<K>) -> Effect<A, E, R> + Send + Sync + 'static,
    ) -> Effect<Self, SharedValue<E>, R> {
        Self::make_with_index(
            scope,
            config,
            options,
            Some(Arc::new(selection)),
            None,
            move |key| match key {
                EntryKey::Prepared(key) => match key.try_clone() {
                    Ok(key) => load(key),
                    Err(error) => crate::effect_die! { defect: Defect::from(error), },
                },
                EntryKey::Ordinary(_) | EntryKey::Regional(_) => {
                    crate::effect_die! { defect: Defect::from(LibraryDefect::MissingInterpreterOutcome), }
                }
            },
        )
    }

    /// Builds the ordinary scheduled loader while preserving its existing task-provider and settlement behavior.
    fn ordinary_loader<R: Send + Sync + 'static>(
        load: impl Fn(Arc<K>) -> Effect<A, E, R> + Send + Sync + 'static,
    ) -> impl Fn(&EntryKey<K>) -> Effect<A, E, R> + Send + Sync + 'static {
        move |key| match key {
            EntryKey::Ordinary(key) => load(Arc::clone(key)),
            EntryKey::Prepared(_) | EntryKey::Regional(_) => {
                crate::effect_die! { defect: Defect::from(LibraryDefect::MissingInterpreterOutcome), }
            }
        }
    }

    /// Constructs the selected ordinary or prepared producer task from already-admitted entry ownership.
    fn cache_loader_task<R, F>(
        load: LoaderRecipe<F>,
        env: Arc<R>,
        context: Context,
        completed: IndexEntry<K, A, E>,
        completed_owner: WeakCache<K, A, E>,
        completed_diagnostic: IndexEntry<K, A, E>,
        mut lost: Option<LoaderNotice<K, A, E>>,
    ) -> ScheduledTask
    where
        R: Send + Sync + 'static,
        F: Fn(&EntryKey<K>) -> Effect<A, E, R> + Send + Sync + 'static,
    {
        ScheduledTask::new(
            move |settlement| {
                Box::pin(async move {
                    let outcome = AssertUnwindSafe(async {
                        let program = load.value()(&completed.key);
                        runtime::evaluate_context(program, env, &context).await
                    })
                    .catch_unwind()
                    .await
                    .unwrap_or_else(|panic| Exit::Die(Defect::from_panic(panic)));
                    settlement.release();
                    settle(&completed, &completed_owner, outcome, completed_diagnostic);
                })
            },
            move |event| {
                // ScheduledTask::publish_loss takes its notification
                // before this sole terminal call; Started retains it.
                if let TaskEvent::Lost(defect) = event
                    && let Some(lost) = lost.take()
                {
                    lost.lost(defect);
                }
            },
        )
    }

    /// Commits provider acceptance or refusal, then releases any provisional completion exactly once.
    fn complete_cache_submission(
        entry: &IndexEntry<K, A, E>,
        submission_owner: &WeakCache<K, A, E>,
        submission_diagnostic: IndexEntry<K, A, E>,
        submitted: Result<(), Defect>,
    ) {
        let (failure, discarded) = {
            let mut admission = entry
                .submission
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            match submitted {
                Ok(()) => {
                    let failure = match std::mem::replace(&mut *admission, Submission::Accepted) {
                        Submission::Pending(pending) => pending,
                        Submission::Accepted | Submission::Finished => None,
                    };
                    drop(admission);
                    (failure, None)
                }
                Err(defect) => {
                    let discarded = std::mem::replace(&mut *admission, Submission::Finished);
                    drop(admission);
                    (Some(defect), Some(discarded))
                }
            }
        };
        if let Some(defect) = failure {
            settle(
                entry,
                submission_owner,
                Exit::Die(defect),
                submission_diagnostic,
            );
        }
        // Retire losing provisional state outside the submission gate,
        // after canonical settlement so destruction cannot strand it.
        drop(discarded);
    }

    /// Submits the selected producer task and resolves its acceptance handshake before publishing completion or rejection.
    fn dispatch_cache_load<R, F>(
        capacity: Option<fn(MemoryError) -> SharedValue<E>>,
        load: &LoaderRecipe<F>,
        load_env: &Arc<R>,
        entry: &IndexEntry<K, A, E>,
        owner: WeakCache<K, A, E>,
        context: Context,
        prepared: Option<ScheduledTask>,
    ) where
        R: HasTaskSpawner + Send + Sync + 'static,
        F: Fn(&EntryKey<K>) -> Effect<A, E, R> + Send + Sync + 'static,
    {
        let submission_owner = match owner.try_clone() {
            Ok(owner) => owner,
            Err(error) => {
                let reserved = entry
                    .outcome_storage
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .take();
                drop(reserved);
                publish_refusal(entry, &owner, capacity, error);
                return;
            }
        };
        let refuse = |error| {
            let reserved = entry
                .outcome_storage
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take();
            drop(reserved);
            publish_refusal(entry, &submission_owner, capacity, error);
        };
        let submission_diagnostic = match entry.try_clone() {
            Ok(entry) => entry,
            Err(error) => {
                refuse(error);
                return;
            }
        };
        let task = if let Some(task) = prepared {
            task
        } else {
            let load = match load.try_clone() {
                Ok(load) => load,
                Err(error) => {
                    refuse(error);
                    return;
                }
            };
            let completed_diagnostic = match entry.try_clone() {
                Ok(entry) => entry,
                Err(error) => {
                    refuse(error);
                    return;
                }
            };
            let lost_diagnostic = match entry.try_clone() {
                Ok(entry) => entry,
                Err(error) => {
                    refuse(error);
                    return;
                }
            };
            let env = Arc::clone(load_env);
            let completed = match entry.try_clone() {
                Ok(entry) => entry,
                Err(error) => {
                    refuse(error);
                    return;
                }
            };
            let completed_owner = match owner.try_clone() {
                Ok(owner) => owner,
                Err(error) => {
                    refuse(error);
                    return;
                }
            };
            let lost_entry = match entry.try_clone() {
                Ok(entry) => entry,
                Err(error) => {
                    refuse(error);
                    return;
                }
            };
            let lost = Some(LoaderNotice {
                entry: lost_entry,
                diagnostic: lost_diagnostic,
                owner,
            });
            Self::cache_loader_task(
                load,
                env,
                context,
                completed,
                completed_owner,
                completed_diagnostic,
                lost,
            )
        };
        let submitted = catch_unwind(AssertUnwindSafe(|| load_env.task_spawner().spawn(task)));
        let submitted = submitted.unwrap_or_else(|panic| Err(Defect::from_panic(panic)));
        Self::complete_cache_submission(entry, &submission_owner, submission_diagnostic, submitted);
    }

    /// Checks out all live, active, diagnostic, shutdown, and retirement rows before cache installation.
    fn reserve_initial_index(
        selection: &PreparedIndexSelection<K, A, E>,
        config: &CachePolicy<K, E>,
        admission: &CacheAdmission<E>,
    ) -> Result<InitialCacheIndex<K, A, E>, MemoryError> {
        let required = match selection.maximum(admission) {
            Some(maximum) if maximum <= selection.index.maximum_active => {
                prepared_index_width(config.capacity, maximum)
            }
            Some(_) => Err(MemoryError::NoSlot),
            None => Err(MemoryError::UnsupportedRunContract),
        };
        required.and_then(|required| {
            if required > selection.index.width {
                return Err(MemoryError::NoSlot);
            }
            Ok((
                selection.index.reserve()?,
                selection.index.reserve_active()?,
                selection.index.reserve_diagnostics()?,
                selection.index.reserve_shutdown()?,
                selection
                    .payloads
                    .as_ref()
                    .map(RetirementReservation::reserve)
                    .transpose()?,
                selection
                    .payloads
                    .as_ref()
                    .map(|payloads| payloads.closed.listen())
                    .transpose()?,
            ))
        })
    }

    /// Maps construction refusal with the supplied authority and resumes the original continuation.
    fn finish_cache_capacity(
        finish: Finish<Self, SharedValue<E>>,
        capacity: Option<fn(MemoryError) -> SharedValue<E>>,
        error: MemoryError,
    ) -> Step {
        runtime::finish(finish, runtime::frame_capacity_failure(capacity, error))
    }

    /// Reserves actual cache owner and loader backing before initial business work.
    fn admit_cache_owner<R, F, N>(
        construction: &CacheConstruction<'_, K, A, E, F>,
        next: N,
        context: Context,
        finish: Finish<Self, SharedValue<E>>,
    ) -> Step
    where
        R: Send + Sync + 'static,
        F: Fn(&EntryKey<K>) -> Effect<A, E, R> + Send + Sync + 'static,
        N: FnOnce(CacheOwnerBacking<K, A, E, F>, Context, Finish<Self, SharedValue<E>>) -> Step,
    {
        // Reverse parameter retirement keeps context ahead of the environment-owning next.
        let CacheConstruction {
            scope,
            capacity,
            prepared_index,
            key_frames,
            load,
            ..
        } = construction;
        let capacity = *capacity;
        let rejection_tail = match scope.reserve_registration_cleanup() {
            Ok(tail) => tail,
            Err(error) => {
                let mapper = capacity.or_else(|| scope.authority().map(|(_, mapper)| mapper));
                return runtime::finish(finish, runtime::frame_capacity_failure(mapper, error));
            }
        };
        let owner_frame = match context.frames().map(FramePool::reserve).transpose() {
            Ok(frame) => frame,
            Err(error) => {
                return Self::finish_cache_capacity(finish, capacity, error);
            }
        };
        let outcome_cleanup = if prepared_index.is_none() && context.frames().is_some() {
            scope
                .prepared_handle()
                .and_then(|scope| scope.cleanup_config().ok())
                .map(crate::PreparedCleanupConfig::try_clone)
                .transpose()
        } else {
            Ok(None)
        };
        let outcome_cleanup = match outcome_cleanup {
            Ok(cleanup) => cleanup,
            Err(error) => {
                return Self::finish_cache_capacity(finish, capacity, error);
            }
        };
        let key_frames = match key_frames.as_ref().map(FramePool::try_clone).transpose() {
            Ok(frames) => frames,
            Err(error) => {
                return Self::finish_cache_capacity(finish, capacity, error);
            }
        };
        let (load, prepared_load) = match load
            .try_clone()
            .and_then(|selected| Ok((selected, load.try_clone()?)))
        {
            Ok(loads) => loads,
            Err(error) => {
                let outcome = capacity.map_or_else(
                    || Exit::Die(Defect::from(error)),
                    |map| runtime::capacity_failure(map, error),
                );
                return runtime::finish(finish, outcome);
            }
        };
        next(
            CacheOwnerBacking {
                prepared_load,
                load,
                key_frames,
                outcome_cleanup,
                owner_frame,
                rejection_tail,
            },
            context,
            finish,
        )
    }

    /// Attaches cache loader cancellation to the current execution using pre-admitted authority.
    fn bind_cache_parent(
        selection: Option<&PreparedIndexSelection<K, A, E>>,
        context: &Context,
    ) -> Result<LoaderCancellation, MemoryError> {
        match selection {
            Some(selection) if let Some(payloads) = &selection.payloads => {
                payloads.cancellation.bind(&context.cancellation)
            }
            Some(_) | None if context.frames().is_some() => context.reserve_loader_cancellation(),
            Some(_) | None => LoaderCancellation::ordinary(&context.cancellation),
        }
    }

    /// Runs initial cache construction through the selected admitted loader path.
    fn run_initial_cache_load<R, F>(
        load: &LoaderRecipe<F>,
        env: &Arc<R>,
        key: &EntryKey<K>,
        context: &Context,
        finish: Finish<A, E>,
    ) -> Step
    where
        R: Send + Sync + 'static,
        F: Fn(&EntryKey<K>) -> Effect<A, E, R> + Send + Sync + 'static,
    {
        let entry_context = match context.try_capture() {
            Ok(context) => context,
            Err(error) => return runtime::finish(finish, Exit::Die(Defect::from(error))),
        };
        let program = load.value()(key);
        program.execute(Arc::clone(env), entry_context, finish)
    }

    /// Stores loader-start and clock callbacks in their selected ordinary or regional backing.
    fn create_initial_cache_driver<R, F>(
        frames: Option<&FramePool<'static>>,
        capacity: Option<fn(MemoryError) -> SharedValue<E>>,
        load: LoaderRecipe<F>,
        load_env: Arc<R>,
        now_env: Arc<R>,
    ) -> Result<CacheDriver<K, A, E>, MemoryError>
    where
        R: HasClock + HasTaskSpawner + Send + Sync + 'static,
        F: Fn(&EntryKey<K>) -> Effect<A, E, R> + Send + Sync + 'static,
    {
        CacheDriver::new(
            frames,
            move |entry, owner, context, prepared| {
                Self::dispatch_cache_load(
                    capacity, &load, &load_env, &entry, owner, context, prepared,
                );
            },
            move || now_env.clock().now(),
        )
    }

    /// Constructs empty canonical cache state from the complete admitted index bundle.
    const fn initial_cache_state(
        retained: CacheIndex<K, A, E>,
        active: CacheIndex<K, A, E>,
        diagnostics: CacheList<Diagnostic<K, A, E>>,
        shutdown_index: CacheIndex<K, A, E>,
        shutdown_retirement: Option<RetirementReservation<E>>,
    ) -> CacheState<K, A, E> {
        CacheState {
            closed: false,
            revision: CacheRevision::Version(0),
            retained,
            active,
            diagnostics,
            shutdown: CacheShutdown::Open,
            shutdown_index,
            shutdown_retirement,
            owner_loss: None,
        }
    }

    /// Installs canonical cache state and registers its shutdown authority in the containing scope.
    fn install_cache<F: Send + Sync + 'static>(
        owner: CacheOwnerInstallation<K, A, E>,
        construction: &CacheConstruction<'_, K, A, E, F>,
        frames: Option<&FramePool<'static>>,
        rejection_tail: crate::CleanupFailures<SharedValue<E>>,
        finish: Finish<Self, SharedValue<E>>,
        capacity: Option<fn(MemoryError) -> SharedValue<E>>,
    ) -> Step {
        // Owner locals retire before the previously admitted rejection tail.
        let (
            owner_frame,
            CacheInnerInstallation {
                outcome_cleanup,
                key_frames,
                state,
                shutdown_wait,
                changed,
                parent,
                load_effect,
                driver,
            },
        ) = owner;
        let inner = Inner {
            state: Mutex::new(state),
            changed,
            framed_closed: FramedNotification::new(),
            parent,
            config: construction.config.clone(),
            options: construction.options.clone(),
            prepared_index: construction.prepared_index.clone(),
            key_frames,
            capacity,
            outcome_cleanup,
            load_effect,
            driver,
        };
        let cache = Self {
            inner: match owner_frame {
                Some(frame) => CacheOwner::Regional(frame.initialize_shared(inner)),
                None => CacheOwner::Ordinary(Arc::new(inner)),
            },
        };
        let finalizer = match cache.shutdown_finalizer(frames, shutdown_wait) {
            Ok(finalizer) => finalizer,
            Err(error) => return Self::finish_cache_capacity(finish, capacity, error),
        };
        construction
            .scope
            .register_or_release(finalizer, cache, rejection_tail, finish)
    }

    /// Selects and reserves initial prepared index rows before publishing the cache owner.
    fn admit_cache_index<R, F, N>(
        construction: &CacheConstruction<'_, K, A, E, F>,
        env: Arc<R>,
        context: Context,
        next: N,
        finish: Finish<Self, SharedValue<E>>,
    ) -> Step
    where
        R: Send + Sync + 'static,
        F: Fn(&EntryKey<K>) -> Effect<A, E, R> + Send + Sync + 'static,
        N: FnOnce(
            InitialCacheState<K, A, E>,
            Arc<R>,
            Context,
            Finish<Self, SharedValue<E>>,
        ) -> Step,
    {
        let CacheConstruction {
            capacity,
            prepared_index,
            config,
            options,
            ..
        } = construction;
        let capacity = *capacity;
        let (retained, active, diagnostics, shutdown_index, shutdown_retirement, shutdown_wait) =
            match prepared_index {
                Some(selection) => {
                    match Self::reserve_initial_index(selection, config, &options.admission) {
                        Ok(retained) => retained,
                        Err(error) => {
                            return runtime::finish(
                                finish,
                                Exit::Fail((selection.on_error)(error)),
                            );
                        }
                    }
                }
                None => Default::default(),
            };
        let changed = shutdown_wait.is_none().then(Event::new);
        let parent = match Self::bind_cache_parent(prepared_index.as_deref(), &context) {
            Ok(parent) => parent,
            Err(error) => {
                if let Some(selection) = prepared_index
                    && selection.payloads.is_some()
                {
                    return runtime::finish(finish, Exit::Fail((selection.on_error)(error)));
                }
                return Self::finish_cache_capacity(finish, capacity, error);
            }
        };
        next(
            InitialCacheState {
                indices: (
                    retained,
                    active,
                    diagnostics,
                    shutdown_index,
                    shutdown_retirement,
                    shutdown_wait,
                ),
                changed,
                parent,
            },
            env,
            context,
            finish,
        )
    }

    /// Admits owner, loader, cancellation, and shutdown controls before constructing the scoped cache.
    fn construct_cache<R, F>(
        construction: &CacheConstruction<'_, K, A, E, F>,
        env: Arc<R>,
        context: Context,
        finish: Finish<Self, SharedValue<E>>,
    ) -> Step
    where
        R: HasClock + HasTaskSpawner + Send + Sync + 'static,
        F: Fn(&EntryKey<K>) -> Effect<A, E, R> + Send + Sync + 'static,
    {
        let &CacheConstruction { capacity, .. } = construction;
        Self::admit_cache_owner(
            construction,
            move |backing, context, finish| {
                Self::admit_cache_index(
                    construction,
                    env,
                    context,
                    move |initial, env, context, finish| {
                        let CacheOwnerBacking {
                            rejection_tail,
                            owner_frame,
                            outcome_cleanup,
                            key_frames,
                            load,
                            prepared_load,
                        } = backing;
                        let InitialCacheState {
                            indices:
                                (
                                    retained,
                                    active,
                                    diagnostics,
                                    shutdown_index,
                                    shutdown_retirement,
                                    shutdown_wait,
                                ),
                            changed,
                            parent,
                        } = initial;
                        let load_env = Arc::clone(&env);
                        let prepared_env = Arc::clone(&env);
                        let now_env = env;
                        let load_effect =
                            LoadEffect::new(context.frames(), move |key, context, finish| {
                                Self::run_initial_cache_load(
                                    &prepared_load,
                                    &prepared_env,
                                    key,
                                    context,
                                    finish,
                                )
                            });
                        let load_effect = match load_effect {
                            Ok(load) => load,
                            Err(error) => {
                                return Self::finish_cache_capacity(finish, capacity, error);
                            }
                        };
                        let driver = Self::create_initial_cache_driver(
                            context.frames(),
                            capacity,
                            load,
                            load_env,
                            now_env,
                        );
                        let driver = match driver {
                            Ok(driver) => driver,
                            Err(error) => {
                                return Self::finish_cache_capacity(finish, capacity, error);
                            }
                        };
                        let installation = CacheInnerInstallation {
                            state: Self::initial_cache_state(
                                retained,
                                active,
                                diagnostics,
                                shutdown_index,
                                shutdown_retirement,
                            ),
                            changed,
                            parent,
                            shutdown_wait,
                            key_frames,
                            outcome_cleanup,
                            load_effect,
                            driver,
                        };
                        Self::install_cache(
                            (owner_frame, installation),
                            construction,
                            context.frames(),
                            rejection_tail,
                            finish,
                            capacity,
                        )
                    },
                    finish,
                )
            },
            context,
            finish,
        )
    }

    /// Builds a scoped cache with explicitly selected index storage and existing loader policies.
    fn make_with_index<R: HasClock + HasTaskSpawner + Send + Sync + 'static>(
        scope: Scope<SharedValue<E>>,
        config: impl Into<CachePolicy<K, E>>,
        options: CacheOptions<A, E>,
        prepared_index: Option<Arc<PreparedIndexSelection<K, A, E>>>,
        storage: Option<(&crate::EffectConstruction<R, SharedValue<E>>, bool)>,
        load: impl Fn(&EntryKey<K>) -> Effect<A, E, R> + Send + Sync + 'static,
    ) -> Effect<Self, SharedValue<E>, R> {
        let config = config.into();
        let regional_keys = storage.is_some_and(|(_, regional_keys)| regional_keys);
        let storage = storage.map(|(storage, _)| storage);
        let key_frames = match storage.filter(|_| regional_keys) {
            Some(storage) => match storage.recipes.try_clone() {
                Ok(frames) => Some(frames),
                Err(error) => return Effect::construction_refused(storage, error),
            },
            None => None,
        };
        let load = match storage {
            None => LoaderRecipe::Ordinary(Arc::new(load)),
            Some(storage) => match storage.capture(load) {
                Ok(load) => LoaderRecipe::Stored(load),
                Err(error) => return Effect::construction_refused(storage, error),
            },
        };
        let capacity = storage.map(|storage| storage.on_capacity);
        let construct = move |env: Arc<R>, context: Context, finish| {
            Self::construct_cache(
                &CacheConstruction {
                    scope: &scope,
                    capacity,
                    prepared_index: &prepared_index,
                    key_frames: &key_frames,
                    load: &load,
                    config: &config,
                    options: &options,
                },
                env,
                context,
                finish,
            )
        };
        match storage {
            Some(storage) => Effect::new_in(storage, construct),
            None => Effect::new(construct),
        }
    }
    /// # Type parameters
    /// - `K`: Key type used for identity or lookup. Bound: `Send + Sync + 'static`.
    /// - `A`: Application value type. Bound: `Send + 'static`.
    /// - `E`: Domain-error type. Bound: `Send + 'static`.
    ///
    /// # Returns
    /// Type: `bool`.
    /// Returns whether the requested condition holds.
    pub(crate) fn is_closed(&self) -> bool {
        self.inner
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .closed
    }
    ///
    /// # Returns
    /// Type: `()`.
    fn abandon(&self) {
        {
            let mut state = self
                .inner
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            state.closed = true;
            state.owner_loss = Some(Defect::from(LibraryDefect::ScopeOwnerDropped));
            state.advance_revision();
            for entry in state.active.iter().chain(state.retained.iter()) {
                let mut entry_state = entry
                    .state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                entry.invalidated.store(true, Ordering::Release);
                entry_state.invalidated = true;
            }
        }
        let _ = self.inner.parent.request();
        self.notify_shutdown();
    }
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `K`: Type supplied by the enclosing impl or trait.
    ///
    /// # Parameters
    /// - `key` (`EntryKey<K>`): Stable key used to locate or identify the selected value.
    /// - `context` (`&Context`): Execution context carrying cancellation, scope, and trace state.
    ///
    /// # Returns
    /// Type: `Result<Option<SelectedCacheEntry<K, A, E>>, CacheSelectionError<E>>`.
    pub(crate) async fn select_entry(
        &self,
        key: EntryKey<K>,
        context: &Context,
    ) -> Result<Option<SelectedCacheEntry<K, A, E>>, CacheSelectionError<E>> {
        self.select_observed_entry(key, context).await
    }

    /// Borrows the optional selected prepared payload pools without creating another owner.
    fn payloads(&self) -> Option<&Payloads<K, A, E>> {
        self.inner.prepared_index.as_ref()?.payloads.as_ref()
    }

    /// Admit a key into this cache's selected memory. A refusal returns the
    /// original key. The returned handle may be reused with [`Self::get_prepared`].
    ///
    /// # Errors
    ///
    /// Returns the original key with `Closed`, `UnsupportedRunContract` or the
    /// selected key-slot reservation refusal. No key is published on refusal.
    pub fn prepare_key(&self, key: K) -> Result<CacheKey<K>, (MemoryError, K)> {
        if self.is_closed() {
            return Err((MemoryError::Closed, key));
        }
        match self
            .payloads()
            .ok_or(MemoryError::UnsupportedRunContract)
            .and_then(|payloads| payloads.reserve_key().map(|lease| (payloads, lease)))
        {
            Ok((_, lease)) => Ok(Payloads::<K, A, E>::publish_key(lease, key)),
            Err(error) => Err((error, key)),
        }
    }

    /// Wraps a lookup key for deferred admission using the selected key-storage backend.
    fn lookup_key(&self, key: K) -> LookupKey<K> {
        self.lookup_key_for(key, KeyPurpose::Lookup)
    }

    /// Retains or defers key ownership according to whether the operation is lookup or maintenance.
    fn lookup_key_for(&self, key: K, purpose: KeyPurpose) -> LookupKey<K> {
        if self.payloads().is_some() {
            LookupKey::Pending(Arc::new(Mutex::new(RecipeKey::Pending(Some(key)))), purpose)
        } else {
            match self.own_key(key) {
                Ok(key) => LookupKey::Owned(key),
                Err(error) => LookupKey::Refused(error),
            }
        }
    }

    /// Admits owned key storage without invoking the producer.
    fn own_key(&self, key: K) -> Result<EntryKey<K>, MemoryError> {
        match &self.inner.key_frames {
            Some(frames) => Ok(EntryKey::Regional(frames.reserve()?.initialize_shared(key))),
            None => Ok(EntryKey::Ordinary(Arc::new(key))),
        }
    }

    /// Places the supplied key into selected physical ownership before lookup can publish a new entry.
    fn admit_key(&self, key: LookupKey<K>) -> Result<EntryKey<K>, CacheSelectionError<E>> {
        self.admit_lookup_key(key, false)
    }

    /// Resolves owned, deferred, or previously refused lookup-key ownership into the typed selection result.
    fn admit_lookup_key(
        &self,
        key: LookupKey<K>,
        allow_closed: bool,
    ) -> Result<EntryKey<K>, CacheSelectionError<E>> {
        let key = match key {
            LookupKey::Owned(key) => key,
            LookupKey::Refused(error) => return Err(self.index_error(error)),
            LookupKey::Pending(key, purpose) => {
                if !allow_closed && self.is_closed() {
                    return Err(self.closed_error());
                }
                self.admit_recipe_key(&key, purpose)
                    .map_err(|error| self.index_error(error))?
            }
        };
        self.validate_key(&key)?;
        Ok(key)
    }

    /// Consumes a pending key at most once, installs admitted key ownership, and retains it for reusable descriptions.
    fn admit_recipe_key(
        &self,
        key: &Mutex<RecipeKey<K>>,
        purpose: KeyPurpose,
    ) -> Result<EntryKey<K>, MemoryError> {
        let payloads = self.payloads().ok_or(MemoryError::UnsupportedRunContract)?;
        let mut recipe = key
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if let RecipeKey::Pending(pending) = &mut *recipe {
            let lease = match purpose {
                KeyPurpose::Lookup => payloads.reserve_key()?,
                KeyPurpose::Maintenance => payloads.reserve_maintenance_key()?,
            };
            let value = pending.take().ok_or(MemoryError::UnsupportedRunContract)?;
            *recipe = RecipeKey::Admitted(Payloads::<K, A, E>::publish_key(lease, value));
        }
        match &*recipe {
            RecipeKey::Admitted(key) => key.try_clone().map(EntryKey::Prepared),
            RecipeKey::Pending(_) => Err(MemoryError::UnsupportedRunContract),
        }
    }

    /// Checks that admitted key ownership is valid for the selected cache storage.
    fn validate_key(&self, key: &EntryKey<K>) -> Result<(), CacheSelectionError<E>> {
        match (key, self.payloads()) {
            (EntryKey::Ordinary(_) | EntryKey::Regional(_), None) => Ok(()),
            (EntryKey::Prepared(key), Some(payloads)) if payloads.owns_key(key) => Ok(()),
            _ => Err(self.index_error(MemoryError::UnsupportedRunContract)),
        }
    }

    /// Reserves a physical entry cell or owner frame before a new entry is published.
    fn reserve_entry(&self) -> Result<Option<EntryLease<K, A, E>>, MemoryError> {
        self.payloads().map(Payloads::reserve_entry).transpose()
    }

    /// Reserves shared success, expected-error, and cleanup ownership before the producer can run.
    fn reserve_outcome(
        &self,
        frames: Option<&FramePool<'static>>,
    ) -> Result<OutcomeStorage<A, E>, MemoryError> {
        match (self.payloads(), frames) {
            (Some(payloads), _) => payloads.reserve_outcome(),
            (None, Some(frames)) => {
                OutcomeStorage::reserve_regional(frames, self.inner.outcome_cleanup.as_ref())
            }
            (None, None) => Ok(OutcomeStorage::Ordinary),
        }
    }

    /// Shares the expected application error using the selected outcome backend.
    pub(crate) fn share_expected_error(&self, error: E) -> Result<SharedValue<E>, MemoryError> {
        if let Some(payloads) = self.payloads() {
            Ok(SharedValue::from_reserved(payloads.reserve_error()?, error))
        } else {
            Ok(SharedValue::new(error))
        }
    }

    /// Reserves independent cleanup-failure ownership before lookup, acquisition, or maintenance enters work.
    fn reserve_cleanup(&self) -> Result<Option<Cleanup<E>>, MemoryError> {
        self.payloads().map(Payloads::reserve_cleanup).transpose()
    }
    /// Checks out one prepared observer permit before joining an entry outcome.
    fn try_observer(&self) -> Result<Option<SlotLease<'static, ()>>, MemoryError> {
        self.inner
            .prepared_index
            .as_ref()
            .map(|selection| selection.index.observers.checkout())
            .transpose()
    }

    /// Selects an equivalent existing entry without admitting independent producer work.
    pub(crate) fn select_existing(
        &self,
        entry: IndexEntry<K, A, E>,
        cancellation: &Cancellation,
    ) -> Result<SelectedCacheEntry<K, A, E>, CacheSelectionError<E>> {
        let (pending, compound) = {
            let state = entry
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            (
                state.outcome.is_none(),
                matches!(state.outcome, Some(Exit::FinalizationFailed(_))),
            )
        };
        let reservation = self
            .reserve_observation(pending, compound, cancellation, None)
            .map_err(|error| self.index_error(error))?;
        let observation = if pending {
            CacheObservation::Shared
        } else {
            CacheObservation::Retained
        };
        Ok(SelectedCacheEntry {
            entry,
            observation,
            reservation,
            independent_task: None,
        })
    }

    /// Reserves observer, cleanup, notification, and cancellation controls before committing entry selection.
    fn reserve_observation(
        &self,
        pending: bool,
        compound: bool,
        cancellation: &Cancellation,
        observer_frames: Option<&FramePool<'static>>,
    ) -> Result<ObservationReservation<E>, MemoryError> {
        let observer = if pending { self.try_observer()? } else { None };
        let cleanup = if pending || compound {
            match (self.payloads(), &self.inner.outcome_cleanup) {
                (None, Some(config)) => Some(config.reserve_failures()?),
                _ => self.reserve_cleanup()?,
            }
        } else {
            None
        };
        let notification = if pending {
            self.payloads()
                .map(|payloads| payloads.changed.listen())
                .transpose()?
        } else {
            None
        };
        let framed = if pending && self.payloads().is_none() {
            observer_frames
                .map(FramedRegistration::reserve)
                .transpose()?
        } else {
            None
        };
        let cancelled = if pending && (self.payloads().is_some() || framed.is_some()) {
            Some(cancellation.reserve_prepared_wait_owned()?)
        } else {
            None
        };
        Ok(ObservationReservation {
            observer,
            cleanup,
            notification,
            framed,
            cancelled,
        })
    }

    /// Reports whether this cache's selected prepared driver owns independently scheduled producer work.
    fn independent(&self) -> bool {
        self.inner
            .prepared_index
            .as_ref()
            .is_some_and(|selection| selection.independent)
    }

    /// Returns the existing closed-cache defect without fabricating an application error.
    fn closed_error(&self) -> CacheSelectionError<E> {
        if self.independent() {
            self.index_error(MemoryError::Closed)
        } else {
            CacheSelectionError::Defect(Defect::from(LibraryDefect::CacheClosed))
        }
    }

    /// Returns the selected physical or application independent-producer bound.
    fn active_limit(&self) -> Option<NonZeroUsize> {
        let admission = &self.inner.options.admission;
        self.inner.prepared_index.as_ref().map_or_else(
            || admission.maximum(),
            |selection| selection.maximum(admission),
        )
    }

    /// Invokes the separately selected active-saturation error policy without treating it as physical memory refusal.
    fn active_refusal(&self) -> CacheSelectionError<E> {
        if let Some(shared) = self
            .inner
            .prepared_index
            .as_ref()
            .and_then(|selection| selection.on_active.as_ref())
        {
            return CacheSelectionError::Capacity(shared());
        }
        match &self.inner.options.admission {
            CacheAdmission::Bounded { capacity_error, .. } => {
                CacheSelectionError::Capacity(SharedValue::new(capacity_error()))
            }
            CacheAdmission::Unbounded => {
                CacheSelectionError::Defect(Defect::from(LibraryDefect::MissingInterpreterOutcome))
            }
        }
    }

    /// Maps index/ownership refusal using this cache's selected application refusal policy.
    fn index_error(&self, error: MemoryError) -> CacheSelectionError<E> {
        match &self.inner.prepared_index {
            Some(selection) => CacheSelectionError::Capacity((selection.on_error)(error)),
            None if let Some(mapper) = self.inner.capacity => {
                match catch_unwind(AssertUnwindSafe(|| mapper(error))) {
                    Ok(error) => CacheSelectionError::Capacity(error),
                    Err(panic) => CacheSelectionError::Defect(Defect::from_panic(panic)),
                }
            }
            None => CacheSelectionError::Defect(Defect::from(
                LibraryDefect::PreparedConstructionUnbound,
            )),
        }
    }

    /// Reserves room to retain selected diagnostic owners before retirement is committed.
    fn reserve_retired_diagnostics(
        &self,
    ) -> Result<CacheList<Diagnostic<K, A, E>>, CacheSelectionError<E>> {
        self.inner.prepared_index.as_ref().map_or_else(
            || Ok(CacheList::default()),
            |selection| {
                selection
                    .index
                    .reserve_diagnostics()
                    .map_err(|error| self.index_error(error))
            },
        )
    }

    /// Retains a versioned entry snapshot so key comparisons and predicates can run outside the cache state gate.
    fn snapshot_index(
        &self,
        kind: &SnapshotKind,
    ) -> Result<CacheSnapshot<K, A, E>, CacheSelectionError<E>> {
        let (maintenance, allow_closed) = match kind {
            SnapshotKind::Lookup => (false, false),
            SnapshotKind::Maintenance { allow_closed } => (true, *allow_closed),
        };
        let mut fresh = match &self.inner.prepared_index {
            Some(selection) => match if maintenance {
                selection.index.reserve_maintenance()
            } else {
                selection.index.reserve()
            } {
                Ok(fresh) => fresh,
                Err(_) if !allow_closed && self.is_closed() => {
                    return Err(self.closed_error());
                }
                Err(error) => return Err(self.index_error(error)),
            },
            None => CacheIndex::default(),
        };
        let state = self
            .inner
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if (state.closed && !allow_closed) || matches!(state.revision, CacheRevision::Exhausted) {
            drop(state);
            return Err(self.closed_error());
        }
        let required = if maintenance {
            state
                .retained
                .len()
                .checked_add(state.active.len())
                .and_then(|count| count.checked_add(state.diagnostics.len()))
        } else {
            Some(state.retained.len())
        };
        let reservation = required
            .ok_or(MemoryError::ArithmeticOverflow)
            .and_then(|required| fresh.try_reserve_additional(required));
        if let Err(error) = reservation {
            drop(state);
            drop(fresh);
            return Err(self.index_error(error));
        }
        let retain = |fresh: &mut CacheIndex<K, A, E>, entry: &IndexEntry<K, A, E>| {
            fresh.push_reserved(entry.try_clone()?);
            Ok::<_, MemoryError>(())
        };
        let retained = (|| {
            for entry in state.retained.iter() {
                retain(&mut fresh, entry)?;
            }
            if maintenance {
                for entry in state.active.iter() {
                    retain(&mut fresh, entry)?;
                }
                for diagnostic in state.diagnostics.iter() {
                    retain(&mut fresh, &diagnostic.entry)?;
                }
            }
            Ok::<_, MemoryError>(())
        })();
        if let Err(error) = retained {
            drop(state);
            drop(fresh);
            return Err(self.index_error(error));
        }
        Ok(CacheSnapshot {
            revision: state.revision,
            entries: fresh,
        })
    }

    /// Evaluates snapshot freshness and key equivalence outside the gate, retaining the candidate with its membership revision.
    fn observe_cache_candidates(
        &self,
        key: &EntryKey<K>,
    ) -> Result<ObservedCacheCandidates<K, A, E>, CacheSelectionError<E>> {
        let CacheSnapshot {
            revision,
            entries: mut fresh,
        } = self.snapshot_index(&SnapshotKind::Lookup)?;
        let initial_len = fresh.len();
        if matches!(self.inner.options.ttl, CacheTtl::Fixed(None)) {
            fresh.retain(|entry| !entry.invalidated.load(Ordering::Acquire));
        } else {
            let now = self.inner.driver.now();
            fresh.retain(|entry| {
                if entry.invalidated.load(Ordering::Acquire) {
                    return false;
                }
                let state = entry
                    .state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                !state.invalidated && state.expires.is_none_or(|expires| now < expires)
            });
        }
        let filtered = fresh.len() != initial_len;
        let found_position = fresh
            .iter()
            .position(|entry| self.inner.config.equal(&entry.key, key));
        let lru_unchanged = matches!(self.inner.config.capacity, CacheCapacity::Unbounded)
            || found_position.is_some_and(|position| position + 1 == fresh.len());
        let unchanged = !filtered && found_position.is_some() && lru_unchanged;
        let found = found_position
            .and_then(|position| fresh.get(position))
            .map(IndexEntry::try_clone)
            .transpose()
            .map_err(|error| self.index_error(error))?;
        Ok(ObservedCacheCandidates {
            revision,
            fresh,
            found,
            unchanged,
        })
    }

    /// Acquires cancellation, loader, entry, outcome, diagnostic, and observation ownership before admitting a new producer.
    fn reserve_observed_entry<'a>(
        &'a self,
        state: std::sync::MutexGuard<'a, CacheState<K, A, E>>,
        fresh: CacheIndex<K, A, E>,
        reservation: ObservationReservation<E>,
        context: &Context,
    ) -> ObservedEntryAdmission<
        'a,
        K,
        A,
        E,
        impl Consume<LoaderInput<K, A, E>, LoaderTaskResult> + use<K, A, E>,
    > {
        let mut admitted = EntryReservationProgress {
            state,
            fresh,
            reservation,
            diagnostic: None,
            outcome_storage: None,
            lease: None,
            entry_frame: None,
            loader: None,
            cancellation: None,
        };
        let reserved = (|| {
            admitted.diagnostic = match &self.inner.prepared_index {
                Some(selection) if !selection.independent => {
                    Some(selection.index.diagnostic_permits.checkout()?)
                }
                Some(_) | None => None,
            };
            admitted.outcome_storage = Some(self.reserve_outcome(context.frames())?);
            admitted.lease = self.reserve_entry()?;
            admitted.entry_frame = if admitted.lease.is_none() {
                context.frames().map(FramePool::reserve).transpose()?
            } else {
                None
            };
            let loader_frames = self
                .payloads()
                .map(|payloads| &payloads.loader)
                .or_else(|| context.frames());
            admitted.loader = loader_frames
                .map(|frames| {
                    self.inner
                        .load_effect
                        .try_clone()
                        .and_then(|load| admit_loader(frames, load))
                })
                .transpose()?;
            admitted.cancellation = Some(self.inner.parent.child()?);
            Ok::<_, MemoryError>(())
        })();
        if let Err(error) = reserved {
            return Err(admitted.refuse(self, error));
        }
        match admitted {
            EntryReservationProgress {
                state,
                fresh,
                reservation,
                diagnostic,
                outcome_storage: Some(outcome_storage),
                lease,
                entry_frame,
                loader,
                cancellation: Some(cancellation),
            } => Ok(AdmittedObservedEntry {
                cancellation,
                loader,
                entry_frame,
                lease,
                outcome_storage,
                diagnostic,
                reservation,
                state,
                fresh,
            }),
            admitted => Err(admitted.refuse(self, MemoryError::UnsupportedRunContract)),
        }
    }

    /// Pre-admits the selected producer task and its dispatch ownership before publishing its entry.
    fn admit_loader_dispatch(
        entry: &IndexEntry<K, A, E>,
        owner: WeakCache<K, A, E>,
        context: &Context,
        prepared: bool,
    ) -> Result<LoaderDispatch<K, A, E>, MemoryError> {
        let dispatch_entry = entry.try_clone()?;
        let dispatch = if prepared {
            context.try_capture()
        } else {
            entry
                .cancellation
                .try_clone()
                .and_then(|token| context.parallel(token))
        }?;
        Ok::<_, MemoryError>(LoaderDispatch {
            owner,
            entry: dispatch_entry,
            context: dispatch,
        })
    }

    /// Initializes empty outcome and pending submission state in the admitted entry backing.
    fn initialize_observed_entry(
        entry_key: EntryKey<K>,
        outcome_storage: OutcomeStorage<A, E>,
        diagnostic: Option<SlotLease<'static, ()>>,
        cancellation: Cancellation,
        lease: Option<EntryLease<K, A, E>>,
        entry_frame: Option<FrameReservation<'static, Entry<K, A, E>>>,
    ) -> IndexEntry<K, A, E> {
        let changed = lease.is_none().then(Event::new);
        let record = Entry {
            key: entry_key,
            outcome_storage: Mutex::new(Some(outcome_storage)),
            produced: MetadataLock::new(None),
            submission: Mutex::new(Submission::Pending(None)),
            state: Mutex::new(EntryState {
                outcome: None,
                expires: None,
                invalidated: false,
                retiring: false,
                observed: false,
                diagnostic,
            }),
            invalidated: AtomicBool::new(false),
            changed,
            framed_changed: FramedNotification::new(),
            cancellation,
        };
        match entry_frame {
            Some(frame) => IndexEntry::Regional(frame.initialize_shared(record)),
            None => IndexEntry::publish(lease, record),
        }
    }

    /// Constructs the new entry only after its full admission bundle is held; refusal rolls back outside the state gate.
    fn construct_observed_entry<'a, Loader>(
        &'a self,
        admitted: AdmittedObservedEntry<'a, K, A, E, Loader>,
        key: &EntryKey<K>,
        context: &Context,
    ) -> Result<EntryPublication<'a, K, A, E>, CacheSelectionError<E>>
    where
        Loader: Consume<LoaderInput<K, A, E>, LoaderTaskResult>,
    {
        let AdmittedObservedEntry {
            fresh,
            mut state,
            reservation,
            diagnostic,
            outcome_storage,
            lease,
            entry_frame,
            loader,
            cancellation,
        } = admitted;
        let owners = self.inner.downgrade().and_then(|owner| {
            let loader_owner = loader.as_ref().map(|_| owner.try_clone()).transpose()?;
            Ok((owner, loader_owner))
        });
        let (owner, loader_owner) = match owners {
            Ok(owners) => owners,
            Err(error) => {
                drop(state);
                drop(fresh);
                return Err(self.index_error(error));
            }
        };
        let entry_key = match key.try_clone() {
            Ok(key) => key,
            Err(error) => {
                drop(state);
                drop(fresh);
                return Err(self.index_error(error));
            }
        };
        let entry = Self::initialize_observed_entry(
            entry_key,
            outcome_storage,
            diagnostic,
            cancellation,
            lease,
            entry_frame,
        );
        let prepared = loader
            .zip(loader_owner)
            .map(|(loader, owner)| {
                loader.consume(LoaderInput {
                    entry: entry.try_clone()?,
                    owner,
                    context: context.try_capture()?,
                })
            })
            .transpose();
        let prepared = match prepared {
            Ok(prepared) => prepared,
            Err(error) => {
                drop(state);
                drop(fresh);
                return Err(self.index_error(error));
            }
        };
        let active = match entry.try_clone() {
            Ok(entry) => entry,
            Err(error) => {
                drop(state);
                drop(fresh);
                return Err(self.index_error(error));
            }
        };
        let retained = match entry.try_clone() {
            Ok(entry) => entry,
            Err(error) => {
                drop(state);
                drop(fresh);
                return Err(self.index_error(error));
            }
        };
        let dispatch = if self.independent() {
            None
        } else {
            let admitted = Self::admit_loader_dispatch(&entry, owner, context, prepared.is_some());
            match admitted {
                Ok(dispatch) => Some(dispatch),
                Err(error) => {
                    drop(state);
                    drop(fresh);
                    return Err(self.index_error(error));
                }
            }
        };
        state.active.push_reserved(active);
        Ok(EntryPublication {
            fresh,
            state,
            entry,
            dispatch,
            loaded: true,
            prepared,
            retained: Some(retained),
            reservation,
        })
    }

    /// Reserves an observation of the retained existing candidate without claiming another active-producer slot.
    fn admit_existing_observation<'a>(
        &'a self,
        state: std::sync::MutexGuard<'a, CacheState<K, A, E>>,
        mut fresh: CacheIndex<K, A, E>,
        entry: IndexEntry<K, A, E>,
        reservation: ObservationReservation<E>,
        unchanged: bool,
    ) -> Result<EntryPublication<'a, K, A, E>, CacheSelectionError<E>> {
        let retained = if unchanged {
            None
        } else {
            let retained = match entry.try_clone() {
                Ok(entry) => entry,
                Err(error) => {
                    drop(state);
                    drop(fresh);
                    return Err(self.index_error(error));
                }
            };
            fresh.retain(|candidate| !candidate.same_entry(&entry));
            Some(retained)
        };
        Ok(EntryPublication {
            fresh,
            state,
            entry,
            dispatch: None,
            loaded: false,
            prepared: None,
            retained,
            reservation,
        })
    }

    /// Installs the already-validated candidate and fresh index, advances membership revision, and transfers displaced owners outside the gate.
    fn commit_observed_entry(
        publication: EntryPublication<'_, K, A, E>,
    ) -> CommittedCacheObservation<K, A, E> {
        let EntryPublication {
            mut fresh,
            mut state,
            entry,
            dispatch,
            loaded,
            prepared,
            retained,
            reservation,
        } = publication;
        let old = if let Some(retained) = retained {
            fresh.push_reserved(retained);
            let old = std::mem::replace(&mut state.retained, fresh);
            state.advance_revision();
            old
        } else {
            fresh
        };
        let observation = if loaded {
            CacheObservation::Loaded
        } else if entry
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .outcome
            .is_some()
        {
            CacheObservation::Retained
        } else {
            CacheObservation::Shared
        };
        drop(state);
        (
            SelectedCacheEntry {
                entry,
                observation,
                reservation,
                independent_task: None,
            },
            dispatch,
            old,
            prepared,
        )
    }

    /// Retries versioned snapshot selection until existing or new entry admission can be committed consistently.
    async fn select_observed_entry(
        &self,
        key: EntryKey<K>,
        context: &Context,
    ) -> Result<Option<SelectedCacheEntry<K, A, E>>, CacheSelectionError<E>> {
        self.validate_key(&key)?;
        loop {
            if context.cancelled() {
                return Ok(None);
            }
            let ObservedCacheCandidates {
                revision,
                mut fresh,
                found,
                unchanged,
            } = self.observe_cache_candidates(&key)?;
            let (selection, stale) = {
                let mut state = self
                    .inner
                    .state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                if state.closed {
                    drop(state);
                    return Err(self.closed_error());
                }
                if state.revision.matches(&revision) {
                    if found.is_none() {
                        if self
                            .active_limit()
                            .is_some_and(|maximum| state.active.len() >= maximum.get())
                        {
                            drop(state);
                            drop(fresh);
                            return Err(self.active_refusal());
                        }
                        let reservation = fresh.try_reserve_additional(1).and_then(|()| {
                            if self.inner.prepared_index.is_none() {
                                state.reserve_ordinary_producer()
                            } else {
                                state.active.try_reserve_additional(1)
                            }
                        });
                        if let Err(error) = reservation {
                            drop(state);
                            drop(fresh);
                            return Err(self.index_error(error));
                        }
                    }
                    let (pending, compound) = found.as_ref().map_or((true, false), |entry| {
                        let state = entry
                            .state
                            .lock()
                            .unwrap_or_else(std::sync::PoisonError::into_inner);
                        (
                            state.outcome.is_none(),
                            matches!(&state.outcome, Some(Exit::FinalizationFailed(_))),
                        )
                    });
                    let reservation = match self.reserve_observation(
                        pending,
                        compound,
                        &context.cancellation,
                        context.frames(),
                    ) {
                        Ok(reservation) => reservation,
                        Err(error) => {
                            drop(state);
                            drop(fresh);
                            return Err(self.index_error(error));
                        }
                    };
                    let publication = if let Some(entry) = found {
                        self.admit_existing_observation(
                            state,
                            fresh,
                            entry,
                            reservation,
                            unchanged,
                        )?
                    } else {
                        let admitted =
                            self.reserve_observed_entry(state, fresh, reservation, context)?;
                        self.construct_observed_entry(admitted, &key, context)?
                    };
                    (Some(Self::commit_observed_entry(publication)), None)
                } else {
                    (None, Some(fresh))
                }
            };
            if let Some((mut selected, dispatch, old, prepared)) = selection {
                self.start_selected_loader(&mut selected, dispatch, old, prepared);
                return Ok(Some(selected));
            }
            drop(stale);
            cooperative_retry().await;
        }
    }

    /// Starts new producer dispatch only for the observation that successfully published the entry.
    fn start_selected_loader(
        &self,
        selected: &mut SelectedCacheEntry<K, A, E>,
        dispatch: Option<LoaderDispatch<K, A, E>>,
        old: CacheIndex<K, A, E>,
        prepared: Option<ScheduledTask>,
    ) {
        let old = if prepared.is_none() {
            drop(old);
            None
        } else {
            Some(old)
        };
        if let Some(LoaderDispatch {
            owner,
            entry,
            context,
        }) = dispatch
        {
            self.inner.driver.start(
                LoaderInput {
                    entry,
                    owner,
                    context,
                },
                prepared,
            );
        } else if selected.observation == CacheObservation::Loaded && self.independent() {
            *selected
                .entry
                .submission
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner) = Submission::Accepted;
            selected.independent_task = prepared;
        }
        drop(old);
    }

    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `K`: Type supplied by the enclosing impl or trait.
    ///
    /// # Parameters
    /// - `entry` (`&IndexEntry<K, A, E>`): Stored record or event selected for this transition.
    /// - `cancellation` (`Cancellation`): The cancellation token for this operation.
    ///
    /// # Returns
    /// Type: `SharedOutcome<A, E>`.
    async fn observe_with_cleanup(
        &self,
        entry: &IndexEntry<K, A, E>,
        cancellation: Cancellation,
        reservation: ObservationReservation<E>,
        independent: bool,
    ) -> SharedOutcome<A, E> {
        let ObservationReservation {
            observer: _observer,
            mut cleanup,
            notification,
            framed,
            cancelled,
        } = reservation;
        let mut ready = || {
            let state = entry
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if !independent && cancellation.is_requested() {
                return Some(Ok(Exit::Interrupted));
            }
            state
                .outcome
                .as_ref()
                .map(|outcome| clone_observed(outcome, state.invalidated, &mut cleanup))
        };
        if let Some(result) = ready() {
            return match result {
                Ok(outcome) => outcome,
                Err(error) => self.index_error(error).exit(),
            };
        }
        let framed = framed.map(|registration| entry.framed_changed.listen(registration));
        let mut cancelled = std::pin::pin!(async {
            if let Some(cancelled) = cancelled {
                cancelled.wait().await;
                Ok(())
            } else {
                cancellation.cancelled().await
            }
        });
        let mut cancellation_forwarded = false;
        loop {
            if independent && !cancellation_forwarded && cancellation.is_requested() {
                let _ = entry.cancellation.request();
                cancellation_forwarded = true;
            }
            let ordinary = notification.as_ref().map_or_else(
                || {
                    if framed.is_none() {
                        entry.changed.as_ref().map(Event::listen)
                    } else {
                        None
                    }
                },
                |notification| {
                    notification.reset();
                    None
                },
            );
            if let Some(result) = ready() {
                return match result {
                    Ok(outcome) => outcome,
                    Err(error) => self.index_error(error).exit(),
                };
            }
            let changed = async {
                if let Some(notification) = &notification {
                    std::future::poll_fn(|context| notification.poll(context)).await;
                } else if let Some(framed) = &framed {
                    std::future::poll_fn(|context| framed.poll(context)).await;
                } else if let Some(ordinary) = ordinary {
                    ordinary.await;
                }
            };
            let changed = std::pin::pin!(changed);
            if cancellation_forwarded {
                changed.await;
                continue;
            }
            match select(changed, cancelled.as_mut()).await {
                Either::Left(((), _)) => {}
                Either::Right((Err(error), _)) => return self.index_error(error).exit(),
                Either::Right((Ok(()), _)) if independent => {
                    let _ = entry.cancellation.request();
                    cancellation_forwarded = true;
                }
                Either::Right((Ok(()), _)) => return Exit::Interrupted,
            }
        }
    }
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `K`: Type supplied by the enclosing impl or trait.
    ///
    /// # Parameters
    /// - `entry` (`&IndexEntry<K, A, E>`): Stored record or event selected for this transition.
    /// - `cancellation` (`Cancellation`): The cancellation token for this operation.
    ///
    /// # Returns
    /// Type: `SharedOutcome<A, E>`.
    pub(crate) async fn observe_selected(
        &self,
        selected: SelectedCacheEntry<K, A, E>,
        cancellation: Cancellation,
    ) -> SharedOutcome<A, E> {
        let SelectedCacheEntry {
            entry,
            reservation,
            independent_task,
            ..
        } = selected;
        if independent_task.is_some() && cancellation.is_requested() {
            let _ = entry.cancellation.request();
        }
        let observe = self.observe_value_with_cleanup(&entry, cancellation, reservation);
        if let Some(task) = independent_task {
            // Disabled Web loads stay in their caller. The cache tracks the
            // settlement for drain, while this caller drives the prepared work.
            let (outcome, ()) = futures_util::future::join(observe, task).await;
            outcome
        } else {
            observe.await
        }
    }

    /// Waits for the selected entry with admitted cancellation/notification controls and merges retained invalidation cleanup.
    async fn observe_value_with_cleanup(
        &self,
        entry: &IndexEntry<K, A, E>,
        cancellation: Cancellation,
        reservation: ObservationReservation<E>,
    ) -> SharedOutcome<A, E> {
        let independent = self.independent();
        let cleanup = std::mem::DropGuard::new(entry, |entry| {
            if independent {
                let _ = entry.cancellation.request();
            }
        });
        let result = self
            .observe_with_cleanup(entry, cancellation, reservation, independent)
            .await;
        let _ = std::mem::DropGuard::dismiss(cleanup);
        if matches!(result, Exit::FinalizationFailed(_)) {
            entry
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .observed = true;
            let discarded = {
                let mut state = self
                    .inner
                    .state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                let position = state
                    .diagnostics
                    .iter()
                    .position(|diagnostic| diagnostic.entry.same_entry(entry));
                let discarded = position.and_then(|position| state.diagnostics.remove(position));
                if discarded.is_some() {
                    state.advance_revision();
                }
                discarded
            };
            drop(discarded);
        }
        result
    }
    /// Lazily get or load one key, sharing producer work and successful/error ownership for equivalent keys; use `get_observed` for acquisition classification.
    /// A recipe for a prepared cache retains its admitted key for subsequent runs.
    pub fn get<R: Send + Sync + 'static>(
        &self,
        key: K,
    ) -> Effect<SharedValue<A>, SharedValue<E>, R> {
        self.get_key(self.lookup_key(key))
    }

    /// Lazily get or load a key admitted by [`Self::prepare_key`]. Reusing this
    /// handle consumes no additional key slot, including when the lookup hits.
    pub fn get_prepared<R: Send + Sync + 'static>(
        &self,
        key: CacheKey<K>,
    ) -> Effect<SharedValue<A>, SharedValue<E>, R> {
        self.get_key(LookupKey::Owned(EntryKey::Prepared(key)))
    }

    /// Lazily acquire a key and report Retained, Shared or Loaded with its shared success.
    ///
    /// Classification is selected with the cache entry; all equivalent waiters observe
    /// one producer outcome. Cancelling one observer does not cancel work still owned
    /// by other observers or retention. Typed loader errors are shared, not cloned.
    #[doc(alias = "getObserved")]
    pub fn get_observed<R: Send + Sync + 'static>(
        &self,
        key: K,
    ) -> Effect<CacheLookup<A>, SharedValue<E>, R> {
        let key = self.lookup_key(key);
        self.lookup_effect(key, |value, observation| CacheLookup { value, observation })
    }

    /// Lazily inspect only a fresh retained success without registering or dispatching work.
    ///
    /// Returns None for absent, expired, active or failed entries. Payload handles share
    /// ownership; this call never joins an active producer.
    pub fn try_get<R: Send + Sync + 'static>(
        &self,
        key: K,
    ) -> Effect<Option<SharedValue<A>>, SharedValue<E>, R> {
        self.try_get_key(self.lookup_key(key))
    }

    /// Inspect a fresh retained success using an already admitted lookup key.
    pub fn try_get_prepared<R: Send + Sync + 'static>(
        &self,
        key: CacheKey<K>,
    ) -> Effect<Option<SharedValue<A>>, SharedValue<E>, R> {
        self.try_get_key(LookupKey::Owned(EntryKey::Prepared(key)))
    }

    /// Performs a checked lookup returning a shared result and its original selection classification.
    fn try_get_key<R: Send + Sync + 'static>(
        &self,
        key: LookupKey<K>,
    ) -> Effect<Option<SharedValue<A>>, SharedValue<E>, R> {
        let cache = CacheCapture::new(self);
        Effect::new(move |_, context, finish| {
            let cache = match cache.retain() {
                Ok(cache) => cache,
                Err(error) => return runtime::finish(finish, error.exit()),
            };
            let key = key.clone();
            Step::suspended(Box::pin(async move {
                let work = async {
                    if context.cancelled() {
                        return Exit::Interrupted;
                    }
                    let key = match cache.admit_key(key) {
                        Ok(key) => key,
                        Err(error) => return error.exit(),
                    };
                    loop {
                        if context.cancelled() {
                            return Exit::Interrupted;
                        }
                        let CacheSnapshot { revision, entries } =
                            match cache.snapshot_index(&SnapshotKind::Lookup) {
                                Ok(snapshot) => snapshot,
                                Err(error) => return error.exit(),
                            };
                        let now = cache.inner.driver.now();
                        let found = entries
                            .iter()
                            .find(|entry| cache.inner.config.equal(&entry.key, &key));
                        let value = found.and_then(|entry| {
                            let state = entry
                                .state
                                .lock()
                                .unwrap_or_else(std::sync::PoisonError::into_inner);
                            if state.invalidated
                                || state.expires.is_some_and(|expires| now >= expires)
                            {
                                None
                            } else {
                                match &state.outcome {
                                    Some(Exit::Success(value)) => Some(value.try_clone()),
                                    _ => None,
                                }
                            }
                        });
                        let value = match value.transpose() {
                            Ok(value) => value,
                            Err(error) => return cache.index_error(error).exit(),
                        };
                        let current = {
                            let state = cache
                                .inner
                                .state
                                .lock()
                                .unwrap_or_else(std::sync::PoisonError::into_inner);
                            state.revision.matches(&revision)
                        };
                        if current {
                            return Exit::Success(value);
                        }
                        drop(entries);
                        cooperative_retry().await;
                    }
                };
                let result = AssertUnwindSafe(work)
                    .catch_unwind()
                    .await
                    .unwrap_or_else(|panic| Exit::Die(Defect::from_panic(panic)));
                runtime::finish(finish, result)
            }))
        })
    }

    /// Returns shared success ownership without requiring the application value to implement `Clone`.
    pub(crate) fn get_shared<R: Send + Sync + 'static>(
        &self,
        key: Arc<K>,
    ) -> Effect<SharedValue<A>, SharedValue<E>, R> {
        self.get_key(LookupKey::Owned(EntryKey::Ordinary(key)))
    }

    /// Builds lookup using the admitted key and selected loader controls.
    fn get_key<R: Send + Sync + 'static>(
        &self,
        key: LookupKey<K>,
    ) -> Effect<SharedValue<A>, SharedValue<E>, R> {
        self.lookup_effect(key, |value, _| value)
    }

    /// Constructs reusable lookup execution preserving captured key/cache retention refusals.
    fn lookup_effect<B: Send + 'static, R: Send + Sync + 'static>(
        &self,
        key: LookupKey<K>,
        project: fn(SharedValue<A>, CacheObservation) -> B,
    ) -> Effect<B, SharedValue<E>, R> {
        let cache = CacheCapture::new(self);
        let run = move |_, context: Context, finish| {
            let reservation = match context.frames().map(FutureReservation::reserve).transpose() {
                Ok(reservation) => reservation,
                Err(error) => return runtime::finish(finish, cache.index_error(error).exit()),
            };
            let cache = match cache.retain() {
                Ok(cache) => cache,
                Err(error) => return runtime::finish(finish, error.exit()),
            };
            let key = key.clone();
            let work = async move {
                if context.cancelled() {
                    return Exit::Interrupted;
                }
                let cancellation = match context.cancellation.try_clone() {
                    Ok(cancellation) => cancellation,
                    Err(error) => return cache.index_error(error).exit(),
                };
                let key = match cache.admit_key(key) {
                    Ok(key) => key,
                    Err(error) => return error.exit(),
                };
                let selected = match cache.select_observed_entry(key, &context).await {
                    Ok(Some(selected)) => selected,
                    Ok(None) => return Exit::Interrupted,
                    Err(error) => return error.exit(),
                };
                let observation = selected.observation;
                match cache
                    .observe_selected(selected, cancellation)
                    .await
                    .into_failure()
                {
                    Ok(value) => Exit::Success(project(value, observation)),
                    Err(failure) => failure,
                }
            };
            match reservation {
                Some(reservation) => reservation.start(|| work, finish),
                None => Step::suspended(Box::pin(async move {
                    let outcome = AssertUnwindSafe(work)
                        .catch_unwind()
                        .await
                        .unwrap_or_else(|panic| Exit::Die(Defect::from_panic(panic)));
                    runtime::finish(finish, outcome)
                })),
            }
        };
        match (self.inner.key_frames.as_ref(), self.inner.capacity) {
            (Some(frames), Some(on_capacity)) => {
                match crate::effect! { construction; pool: frames, on_capacity: on_capacity, } {
                    Ok(storage) => Effect::new_in(&storage, run),
                    Err(error) => Effect::capacity_refused(error, on_capacity),
                }
            }
            _ => Effect::new(run),
        }
    }

    ///
    /// # Type parameters
    /// - `A`: Success or application-value type.
    /// - `E`: Domain-error type.
    /// - `K`: Type supplied by the enclosing impl or trait.
    ///
    /// # Parameters
    /// - `selected` (`Vec<Arc<Entry<K, A, E>>>`): The selected supplied to this operation.
    /// - `earlier` (`Vec<SharedOutcome<A, E>>`): The earlier supplied to this operation.
    ///
    /// # Returns
    /// Type: `Exit<(), SharedValue<E>>`.
    /// Returns `Exit<(), SharedValue<E>>`.
    async fn retire(
        &self,
        mut selected: CacheIndex<K, A, E>,
        earlier: impl Iterator<Item = Diagnostic<K, A, E>> + Send,
        ignore_selected_diagnostics: bool,
        cancel: bool,
        mut cleanup: Retirement<E>,
    ) -> Retirement<E> {
        if cancel {
            for entry in selected.iter() {
                let _ = entry.cancellation.request();
            }
        }
        self.append_earlier_diagnostics(
            &selected,
            earlier,
            ignore_selected_diagnostics,
            &mut cleanup,
        );
        for entry in selected.drain() {
            loop {
                if let Some(registration) = cleanup.framed.take() {
                    let listener = {
                        let state = entry
                            .state
                            .lock()
                            .unwrap_or_else(std::sync::PoisonError::into_inner);
                        if let Some(outcome) = &state.outcome {
                            let appended = if cancel {
                                cleanup.append_exit(outcome)
                            } else {
                                Ok(())
                            };
                            cleanup.framed = Some(registration);
                            drop(state);
                            if let Err(error) = appended {
                                cleanup
                                    .outcome
                                    .append_cleanup(self.index_error(error).exit::<()>());
                            }
                            break;
                        }
                        entry.framed_changed.listen(registration)
                    };
                    std::future::poll_fn(|context| listener.poll(context)).await;
                    match listener.recycle() {
                        Ok(registration) => cleanup.framed = Some(registration),
                        Err(error) => {
                            cleanup
                                .outcome
                                .append_cleanup(self.index_error(error).exit::<()>());
                            return cleanup;
                        }
                    }
                    continue;
                }
                let ordinary = if let Some(notification) = &cleanup.notification {
                    notification.reset();
                    None
                } else {
                    entry.changed.as_ref().map(Event::listen)
                };
                {
                    let state = entry
                        .state
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner);
                    if let Some(outcome) = &state.outcome {
                        let appended = if cancel {
                            cleanup.append_exit(outcome)
                        } else {
                            Ok(())
                        };
                        drop(state);
                        if let Err(error) = appended {
                            cleanup
                                .outcome
                                .append_cleanup(self.index_error(error).exit::<()>());
                        }
                        break;
                    }
                }
                if let Some(notification) = &cleanup.notification {
                    std::future::poll_fn(|context| notification.poll(context)).await;
                } else if let Some(ordinary) = ordinary {
                    ordinary.await;
                }
            }
        }
        cleanup
    }

    /// Merges diagnostic failures from earlier retired entries before returning the current maintenance outcome.
    fn append_earlier_diagnostics(
        &self,
        selected: &CacheIndex<K, A, E>,
        earlier: impl Iterator<Item = Diagnostic<K, A, E>>,
        ignore_selected_diagnostics: bool,
        cleanup: &mut Retirement<E>,
    ) {
        for diagnostic in earlier {
            if !ignore_selected_diagnostics
                || !selected
                    .iter()
                    .any(|entry| entry.same_entry(&diagnostic.entry))
            {
                let state = diagnostic
                    .entry
                    .state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                let appended = state
                    .outcome
                    .as_ref()
                    .map(|outcome| cleanup.append_exit(outcome));
                drop(state);
                if let Some(Err(error)) = appended {
                    cleanup
                        .outcome
                        .append_cleanup(self.index_error(error).exit::<()>());
                }
            }
        }
    }

    /// Pre-admits retirement accumulation and notification before invalidation or shutdown detaches entries.
    fn reserve_retirement(
        &self,
    ) -> Result<Option<RetirementReservation<E>>, CacheSelectionError<E>> {
        self.payloads()
            .map(RetirementReservation::reserve)
            .transpose()
            .map_err(|error| self.index_error(error))
    }
    /// Mark the selected cached or reactive state stale for its consumers.
    ///
    /// # Type parameters
    /// - `A`: Application value type. Bound: `Send + 'static`.
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    /// - `E`: Domain-error type.
    /// - `K`: Type supplied by the enclosing impl or trait.
    ///
    /// # Parameters
    /// - `key` (`K`): Stable key used to locate or identify the selected value.
    ///
    /// # Returns
    /// Type: `Effect<(), SharedValue<E>, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn invalidate<R: Send + Sync + 'static>(&self, key: K) -> Effect<(), SharedValue<E>, R> {
        self.invalidate_selected(
            Invalidation::Key(self.lookup_key_for(key, KeyPurpose::Maintenance)),
            || {},
        )
    }

    /// Invalidate one key using its already admitted region handle.
    pub fn invalidate_prepared<R: Send + Sync + 'static>(
        &self,
        key: CacheKey<K>,
    ) -> Effect<(), SharedValue<E>, R> {
        self.invalidate_selected(
            Invalidation::Key(LookupKey::Owned(EntryKey::Prepared(key))),
            || {},
        )
    }

    /// # Type parameters
    /// - `A`: Application value type. Bound: `Send + 'static`.
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    /// - `E`: Domain-error type.
    /// - `K`: Type supplied by the enclosing impl or trait.
    ///
    /// # Parameters
    /// - `key` (`Arc<K>`): Stable key used to locate or identify the selected value.
    ///
    /// # Returns
    /// Type: `Effect<(), SharedValue<E>, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub(crate) fn invalidate_shared<R: Send + Sync + 'static>(
        &self,
        key: Arc<K>,
    ) -> Effect<(), SharedValue<E>, R> {
        let policy = self.inner.config.clone();
        self.invalidate_matching(move |candidate, _, _| policy.equal(candidate, &key))
    }

    /// Selects matching entries outside the state gate and retires them under version-checked invalidation.
    pub(crate) fn invalidate_matching<R: Send + Sync + 'static>(
        &self,
        predicate: impl Fn(&K, Option<SharedValue<A>>, bool) -> bool + Send + Sync + 'static,
    ) -> Effect<(), SharedValue<E>, R> {
        self.invalidate_matching_committed(predicate, || {})
    }

    /// Commits a validated invalidation snapshot before awaiting selected producer retirement.
    pub(crate) fn invalidate_matching_committed<R: Send + Sync + 'static>(
        &self,
        predicate: impl Fn(&K, Option<SharedValue<A>>, bool) -> bool + Send + Sync + 'static,
        on_commit: impl Fn() + Send + Sync + 'static,
    ) -> Effect<(), SharedValue<E>, R> {
        self.invalidate_selected(Invalidation::Predicate(Arc::new(predicate)), on_commit)
    }

    /// Cancels and observes selected invalidated entries while retaining their cleanup and diagnostic owners.
    fn invalidate_selected<R: Send + Sync + 'static>(
        &self,
        query: Invalidation<K, A, LookupKey<K>>,
        on_commit: impl Fn() + Send + Sync + 'static,
    ) -> Effect<(), SharedValue<E>, R> {
        let on_commit = Arc::new(on_commit);
        let cache = CacheCapture::new(self);
        let program = Effect::new(move |_, _, finish| {
            let cache = match cache.retain() {
                Ok(cache) => cache,
                Err(error) => return runtime::finish(finish, error.exit()),
            };
            let query = query.clone();
            let on_commit = Arc::clone(&on_commit);
            Step::suspended(Box::pin(async move {
                let work = async {
                    let query = match query {
                        Invalidation::Predicate(predicate) => Invalidation::Predicate(predicate),
                        Invalidation::Key(key) => match cache.admit_lookup_key(key, true) {
                            Ok(key) => Invalidation::Key(key),
                            Err(error) => return error.exit(),
                        },
                    };
                    loop {
                        let CacheSnapshot {
                            revision,
                            entries: mut selected,
                        } = match cache
                            .snapshot_index(&SnapshotKind::Maintenance { allow_closed: true })
                        {
                            Ok(snapshot) => snapshot,
                            Err(error) => return error.exit(),
                        };
                        let mut discarded = match cache.reserve_retired_diagnostics() {
                            Ok(discarded) => discarded,
                            Err(error) => return error.exit(),
                        };
                        let mut refusal = None;
                        retain_selected(&mut selected, |entry| {
                            if refusal.is_some() {
                                return true;
                            }
                            match &query {
                                Invalidation::Key(key) => cache.inner.config.equal(&entry.key, key),
                                Invalidation::Predicate(predicate) => {
                                    let (value, pending) = {
                                        let state = entry
                                            .state
                                            .lock()
                                            .unwrap_or_else(std::sync::PoisonError::into_inner);
                                        let value = match &state.outcome {
                                            Some(Exit::Success(value)) => Some(value.try_clone()),
                                            _ => None,
                                        };
                                        (value, state.outcome.is_none())
                                    };
                                    let value = match value.transpose() {
                                        Ok(value) => value,
                                        Err(error) => {
                                            refusal = Some(error);
                                            return true;
                                        }
                                    };
                                    predicate(&entry.key, value, pending)
                                }
                            }
                        });
                        if let Some(error) = refusal {
                            return cache.index_error(error).exit();
                        }
                        let retirement = match cache.reserve_invalidation_retirement(&selected) {
                            Ok(retirement) => retirement,
                            Err(error) => return error.exit(),
                        };
                        let committed =
                            match cache.commit_invalidation(&revision, &selected, &mut discarded) {
                                Ok(committed) => committed,
                                Err(error) => return cache.index_error(error).exit(),
                            };
                        // The selected canonical outcomes are joined below.
                        drop(discarded);
                        if committed {
                            let committed = catch_unwind(AssertUnwindSafe(|| on_commit()));
                            let mut retirement = cache
                                .retire(selected, std::iter::empty(), false, true, retirement)
                                .await;
                            if let Err(panic) = committed {
                                retirement
                                    .outcome
                                    .append_cleanup(Exit::Die(Defect::from_panic(panic)));
                            }
                            return retirement.finish();
                        }
                        drop(selected);
                        cooperative_retry().await;
                    }
                };
                let outcome = AssertUnwindSafe(work)
                    .catch_unwind()
                    .await
                    .unwrap_or_else(|panic| Exit::Die(Defect::from_panic(panic)));
                runtime::finish(finish, outcome)
            }))
        });
        effect_uninterruptible! { program: program, }
    }
    /// Reserves maintenance snapshot and cleanup ownership before invalidation commits.
    fn reserve_invalidation_retirement(
        &self,
        selected: &CacheIndex<K, A, E>,
    ) -> Result<Retirement<E>, CacheSelectionError<E>> {
        if selected.len() == 0 {
            Ok(Retirement::new(None))
        } else {
            self.reserve_retirement().map(Retirement::new)
        }
    }

    /// Marks selected entry identities invalidated only when the observed membership revision still matches.
    fn commit_invalidation(
        &self,
        revision: &CacheRevision,
        selected: &CacheIndex<K, A, E>,
        discarded: &mut CacheList<Diagnostic<K, A, E>>,
    ) -> Result<bool, MemoryError> {
        let mut state = self
            .inner
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if state.revision.matches(revision) {
            let matching = state
                .diagnostics
                .iter()
                .filter(|diagnostic| {
                    selected
                        .iter()
                        .any(|entry| entry.same_entry(&diagnostic.entry))
                })
                .count();
            discarded.try_reserve_additional(matching)?;
            for entry in selected.iter() {
                let mut entry_state = entry
                    .state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                entry_state.invalidated = true;
                entry.invalidated.store(true, Ordering::Release);
                entry_state.retiring = true;
            }
            state
                .retained
                .retain(|entry| !selected.iter().any(|candidate| candidate.same_entry(entry)));
            take_diagnostics(&mut state.diagnostics, selected, discarded);
            state.advance_revision();
            drop(state);
            Ok(true)
        } else {
            Ok(false)
        }
    }

    /// Lazily evict all entries, fence active generations, and join their owned cleanup.
    ///
    /// Eviction commits before cancellation/destruction outside the gate. Cleanup
    /// failures remain in the effect outcome; the cache remains open for later loads.
    pub fn clear<R: Send + Sync + 'static>(&self) -> Effect<(), SharedValue<E>, R> {
        self.invalidate_matching(|_, _, _| true)
    }

    /// Lazily replace a key with one owned success, fencing older producer generations.
    ///
    /// Publishes the replacement under the gate, then cancels and joins old work
    /// outside it. A late producer cannot overwrite the new value. Retention/TTL rules
    /// still apply, and the stored input is consumed once without cloning.
    pub fn set<R: Send + Sync + 'static>(&self, key: K, value: A) -> Effect<(), SharedValue<E>, R> {
        let cache = CacheCapture::new(self);
        let input = effect_sync! { once; body: move || (key, value), };
        effect! {
            let input = input.clone();
            let checked_cache = cache.retained_exit();
            let cache = crate::effect! { from_exit_once; exit: checked_cache, }?;
            let input = input?;
            let input = Arc::new(Mutex::new(Some(input)));
            let replacement = Effect::new(move |_, _, finish| {
                let cache = match cache.try_clone() {
                    Ok(cache) => cache,
                    Err(error) => return runtime::finish(finish, cache.index_error(error).exit()),
                };
                let input = Arc::clone(&input);
                Step::suspended(Box::pin(async move {
                    let work = async {
                        let input = input
                            .lock()
                            .unwrap_or_else(std::sync::PoisonError::into_inner)
                            .take();
                        let Some((key, value)) = input else {
                            return Exit::Die(Defect::from(LibraryDefect::CacheClosed));
                        };
                        let key = match cache.own_replacement_key(key) {
                            Ok(key) => key,
                            Err(error) => return error.exit(),
                        };
                        let mut entry_lease = match cache.reserve_entry() {
                            Ok(lease) => lease,
                            Err(error) => return cache.index_error(error).exit(),
                        };
                        let mut outcome_storage = match cache.payloads().map_or(Ok(OutcomeStorage::Ordinary), Payloads::reserve_success) {
                            Ok(storage) => Some(storage),
                            Err(error) => return cache.index_error(error).exit(),
                        };
                        let retirement_cleanup = match cache.reserve_retirement() {
                            Ok(cleanup) => cleanup,
                            Err(error) => return error.exit(),
                        };
                        let owner = match cache.inner.downgrade() {
                            Ok(owner) => owner,
                            Err(error) => return cache.index_error(error).exit(),
                        };
                        loop {
                            let CacheSnapshot { revision, entries: mut selected } = match
                                cache.snapshot_index(&SnapshotKind::Maintenance { allow_closed: false })
                            {
                                Ok(snapshot) => snapshot,
                                Err(error) => return error.exit(),
                            };
                            let mut diagnostics = match cache.reserve_retired_diagnostics() {
                                Ok(diagnostics) => diagnostics,
                                Err(error) => return error.exit(),
                            };
                            retain_selected(&mut selected, |entry| cache.inner.config.equal(&entry.key, &key));
                            let cancellation = match cache.inner.parent.child() {
                                Ok(cancellation) => cancellation,
                                Err(error) => return cache.index_error(error).exit(),
                            };
                            let installed = match cache.publish_replacement(&key, &mut ReplacementPublication {
                                revision: &revision,
                                selected: &selected,
                                diagnostics: &mut diagnostics,
                                entry_lease: &mut entry_lease,
                                outcome_storage: &mut outcome_storage,
                            }, cancellation) {
                                Ok(installed) => installed,
                                Err(error) => return error.exit(),
                            };
                            let cancellation = match installed {
                                std::ops::ControlFlow::Continue((entry, settlement_diagnostic)) => {
                                settle(&entry, &owner, Exit::Success(value), settlement_diagnostic);
                                let (mut retirement, error) = {
                                    let entry = entry.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
                                    let missing = Exit::Die(Defect::from(LibraryDefect::MissingInterpreterOutcome));
                                    Retirement::with_primary(retirement_cleanup, entry.outcome.as_ref().unwrap_or(&missing))
                                };
                                if let Some(error) = error {
                                    retirement.outcome.append_cleanup(cache.index_error(error).exit::<()>());
                                }
                                let earlier = std::iter::from_fn(move || diagnostics.pop_front());
                                return cache.retire(selected, earlier, false, true, retirement).await.finish();
                                }
                                std::ops::ControlFlow::Break(cancellation) => cancellation,
                            };
                            drop(diagnostics);
                            drop(selected);
                            cooperative_retry().await;
                            drop(cancellation);
                        }
                    };
                    let result = AssertUnwindSafe(work)
                        .catch_unwind()
                        .await
                        .unwrap_or_else(|panic| Exit::Die(Defect::from_panic(panic)));
                    runtime::finish(finish, result)
                }))
            });
            effect_uninterruptible! { program: replacement, }?
        }
    }

    /// Admits replacement key ownership before modifying retained membership.
    fn own_replacement_key(&self, key: K) -> Result<EntryKey<K>, CacheSelectionError<E>> {
        if self.payloads().is_some() {
            match self.prepare_key(key) {
                Ok(key) => Ok(EntryKey::Prepared(key)),
                Err((MemoryError::Closed, _key)) => Err(CacheSelectionError::Defect(
                    LibraryDefect::CacheClosed.into(),
                )),
                Err((error, _key)) => Err(self.index_error(error)),
            }
        } else {
            self.own_key(key).map_err(|error| self.index_error(error))
        }
    }

    /// Publishes replacement under the validated revision and returns displaced ownership for retirement outside the gate.
    fn publish_replacement(
        &self,
        key: &EntryKey<K>,
        attempt: &mut ReplacementPublication<'_, K, A, E>,
        cancellation: Cancellation,
    ) -> Result<ReplacementPublicationResult<K, A, E>, CacheSelectionError<E>> {
        let selected = attempt.selected;
        let diagnostics = &mut *attempt.diagnostics;

        let mut state = self
            .inner
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if state.revision.matches(attempt.revision) {
            let reservation = self.reserve_replacement_index(&mut state, selected, diagnostics);
            if let Err(error) = reservation {
                drop(state);
                return Err(self.index_error(error));
            }
            let entry_key = match key.try_clone() {
                Ok(key) => key,
                Err(error) => {
                    drop(state);
                    return Err(self.index_error(error));
                }
            };
            let changed = attempt.entry_lease.is_none().then(Event::new);
            let entry = IndexEntry::publish(
                attempt.entry_lease.take(),
                Entry {
                    key: entry_key,
                    outcome_storage: Mutex::new(attempt.outcome_storage.take()),
                    produced: MetadataLock::new(None),
                    submission: Mutex::new(Submission::Finished),
                    state: Mutex::new(EntryState {
                        outcome: None,
                        expires: None,
                        invalidated: false,
                        retiring: false,
                        observed: true,
                        diagnostic: None,
                    }),
                    invalidated: AtomicBool::new(false),
                    changed,
                    framed_changed: FramedNotification::new(),
                    cancellation,
                },
            );
            let aliases = entry
                .try_clone()
                .and_then(|retained| Ok((retained, entry.try_clone()?, entry.try_clone()?)));
            let (retained, active, settlement_diagnostic) = match aliases {
                Ok(aliases) => aliases,
                Err(error) => {
                    drop(state);
                    return Err(self.index_error(error));
                }
            };
            for entry in selected.iter() {
                let mut state = entry
                    .state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                state.invalidated = true;
                entry.invalidated.store(true, Ordering::Release);
                state.retiring = true;
            }
            take_diagnostics(&mut state.diagnostics, selected, diagnostics);
            state
                .retained
                .retain(|entry| !selected.iter().any(|candidate| candidate.same_entry(entry)));
            state.retained.push_reserved(retained);
            state.active.push_reserved(active);
            state.advance_revision();
            drop(state);
            Ok(std::ops::ControlFlow::Continue((
                entry,
                settlement_diagnostic,
            )))
        } else {
            Ok(std::ops::ControlFlow::Break(cancellation))
        }
    }

    /// Reserves the fresh index row before committing replacement membership.
    fn reserve_replacement_index(
        &self,
        state: &mut CacheState<K, A, E>,
        selected: &CacheIndex<K, A, E>,
        diagnostics: &mut CacheList<Diagnostic<K, A, E>>,
    ) -> Result<(), MemoryError> {
        if self.inner.prepared_index.is_none() {
            state.reserve_ordinary_producer()
        } else {
            state.active.try_reserve_additional(1)
        }
        .and_then(|()| {
            let replaces_retained = state
                .retained
                .iter()
                .any(|candidate| selected.iter().any(|entry| entry.same_entry(candidate)));
            if !replaces_retained {
                state.retained.try_reserve_additional(1)?;
            }
            let matching = state
                .diagnostics
                .iter()
                .filter(|diagnostic| {
                    selected
                        .iter()
                        .any(|entry| entry.same_entry(&diagnostic.entry))
                })
                .count();
            diagnostics.try_reserve_additional(matching)
        })
    }

    /// Closes new admission and claims canonical shutdown while preserving all already-accepted producer owners.
    async fn shutdown_start(&self, storage: ShutdownStorage<E>) {
        let ShutdownStorage {
            notification,
            framed,
            cleanup: mut framed_cleanup,
        } = storage;
        let cancel = !self.independent();
        let selected = self.select_shutdown_entries(cancel);
        if let Some(ShutdownSelection {
            selected,
            mut diagnostics,
            retained,
            mut cleanup,
        }) = selected
        {
            let mut guard = CacheShutdownDriver {
                cache: self,
                settled: false,
            };
            if cancel {
                Self::mark_retained_invalidated(&retained);
            }
            let mut failures = crate::defect::CleanupUnwinds::new();
            failures.capture(|| drop(retained));
            if cancel {
                failures.capture(|| {
                    let _ = self.inner.parent.request();
                });
            }
            failures.finish();
            let cleanup = framed.map_or_else(
                || Retirement::new(cleanup.take()),
                |framed| Retirement {
                    outcome: PreparedCleanupAccumulator::from_reserved(
                        Exit::Success(()),
                        framed_cleanup.take().unwrap_or_default(),
                    ),
                    notification: None,
                    framed: Some(framed),
                },
            );
            let mut retirement = self
                .retire(selected, diagnostics.drain(), true, cancel, cleanup)
                .await;
            drop(diagnostics);
            retirement.release_waiters();
            let mut state = self
                .inner
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if let Some(defect) = state.owner_loss.take() {
                retirement.outcome.append_cleanup(Exit::Die(defect));
            }
            state.shutdown = CacheShutdown::Closed(Some(retirement.finish()));
            drop(state);
            guard.settled = true;
            let mut failures = crate::defect::CleanupUnwinds::new();
            failures.capture(|| self.inner.parent.unlink());
            failures.capture(|| self.notify_shutdown());
            failures.finish();
        } else {
            let framed = framed.map(|registration| self.inner.framed_closed.listen(registration));
            loop {
                let ordinary = notification.as_ref().map_or_else(
                    || {
                        if framed.is_none() {
                            self.inner.changed.as_ref().map(Event::listen)
                        } else {
                            None
                        }
                    },
                    |notification| {
                        notification.reset();
                        None
                    },
                );
                if matches!(
                    self.inner
                        .state
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner)
                        .shutdown,
                    CacheShutdown::Closed(_)
                ) {
                    break;
                }
                if let Some(notification) = &notification {
                    std::future::poll_fn(|context| notification.poll(context)).await;
                } else if let Some(framed) = &framed {
                    std::future::poll_fn(|context| framed.poll(context)).await;
                } else if let Some(ordinary) = ordinary {
                    ordinary.await;
                }
            }
        }
    }

    /// Marks retained entries invalidated before detaching their ownership for shutdown retirement.
    fn mark_retained_invalidated(retained: &CacheIndex<K, A, E>) {
        for entry in retained.iter() {
            let mut entry_state = entry
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            entry.invalidated.store(true, Ordering::Release);
            entry_state.invalidated = true;
        }
    }

    /// Selects unique retained and active entries into pre-held shutdown storage.
    fn select_shutdown_entries(&self, cancel: bool) -> Option<ShutdownSelection<K, A, E>> {
        {
            let mut state = self
                .inner
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            match state.shutdown {
                CacheShutdown::Open => {
                    state.closed = true;
                    state.shutdown = CacheShutdown::Closing;
                    state.advance_revision();
                    let mut selected = std::mem::take(&mut state.shutdown_index);
                    // Move active ownership into the drain; under this same
                    // gate all entries are marked retiring before settlement.
                    for entry in state.active.drain() {
                        selected.push_reserved(entry);
                    }
                    for entry in selected.iter() {
                        let mut entry_state = entry
                            .state
                            .lock()
                            .unwrap_or_else(std::sync::PoisonError::into_inner);
                        entry_state.invalidated = cancel;
                        entry.invalidated.store(cancel, Ordering::Release);
                        entry_state.retiring = true;
                    }
                    let diagnostics = std::mem::take(&mut state.diagnostics);
                    let retained = std::mem::take(&mut state.retained);
                    Some(ShutdownSelection {
                        selected,
                        diagnostics,
                        retained,
                        cleanup: state.shutdown_retirement.take(),
                    })
                }
                CacheShutdown::Closing | CacheShutdown::Closed(_) => None,
            }
        }
    }

    /// Publishes close notifications after canonical shutdown state changes, outside lifecycle locks.
    fn notify_shutdown(&self) {
        let mut failures = crate::defect::CleanupUnwinds::new();
        if let Some(payloads) = self.payloads() {
            failures.capture(|| payloads.closed.notify_all());
        }
        if let Some(changed) = &self.inner.changed {
            failures.capture(|| notify_all(changed));
        }
        failures.capture(|| self.inner.framed_closed.notify_all());
        failures.finish();
    }

    /// Acquires close observation storage before the shutdown operation can enter waiting.
    fn reserve_close_wait(
        &self,
    ) -> Result<Option<prepared_notification::Registration>, MemoryError> {
        let Some(payloads) = self.payloads() else {
            return Ok(None);
        };
        let closed = matches!(
            self.inner
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .shutdown,
            CacheShutdown::Closed(_)
        );
        if closed {
            return Ok(None);
        }
        payloads.closed.listen().map(Some)
    }

    /// Acquires notification and cleanup ownership before claiming canonical shutdown.
    fn reserve_shutdown_storage(
        &self,
        observer_frames: Option<&FramePool<'static>>,
        notification: Option<prepared_notification::Registration>,
    ) -> Result<ShutdownStorage<E>, MemoryError> {
        let observer_frames = observer_frames.filter(|_| self.payloads().is_none());
        let framed = observer_frames
            .map(FramedRegistration::reserve)
            .transpose()?;
        let cleanup = if framed.is_some() {
            self.inner
                .outcome_cleanup
                .as_ref()
                .map(crate::PreparedCleanupConfig::reserve_failures)
                .transpose()?
        } else {
            None
        };
        Ok(ShutdownStorage {
            notification,
            framed,
            cleanup,
        })
    }

    /// Constructs canonical cache shutdown release retaining its required notification and cleanup controls.
    fn shutdown_finalizer(
        &self,
        frames: Option<&FramePool<'static>>,
        notification: Option<prepared_notification::Registration>,
    ) -> Result<Registered<SharedValue<E>>, MemoryError> {
        let storage = self.reserve_shutdown_storage(frames, notification)?;
        let close = self.try_clone()?;
        let abandoned = self.try_clone()?;
        match frames {
            Some(frames) => {
                let future = reserve_future(frames, Self::finish_shutdown)?;
                let settlement = frames.reserve()?;
                let release = frames.reserve()?;
                let abandon = frames.reserve()?;
                Ok(Registered::with_prepared_abandon(
                    release,
                    move |finish| {
                        Step::Suspended(Pending::prepared(
                            future,
                            Self::finish_shutdown((close, storage, finish, Some(settlement))),
                        ))
                    },
                    abandon,
                    move |()| abandoned.abandon(),
                ))
            }
            None => Ok(Registered::with_abandon(
                move |finish| {
                    Step::suspended(Box::pin(Self::finish_shutdown((
                        close, storage, finish, None,
                    ))))
                },
                move || abandoned.abandon(),
            )),
        }
    }

    /// Stores canonical terminal shutdown outcome and wakes all waiting observers.
    async fn finish_shutdown(
        (cache, storage, finish, settlement): ShutdownInvocation<K, A, E>,
    ) -> Step {
        let outcome = cache.shutdown_owned(storage).await;
        match settlement {
            Some(settlement) => Step::More(Once::prepared(
                settlement,
                ShutdownFinish { finish, outcome },
            )),
            None => runtime::finish(finish, outcome),
        }
    }

    /// Drives canonical shutdown once, preserving accepted producer ownership until cancellation and retirement settle.
    async fn shutdown_owned(&self, storage: ShutdownStorage<E>) -> Exit<(), SharedValue<E>> {
        self.shutdown_start(storage).await;
        let mut state = self
            .inner
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        match &mut state.shutdown {
            CacheShutdown::Closed(outcome) => outcome.take().unwrap_or(Exit::Success(())),
            CacheShutdown::Open | CacheShutdown::Closing => {
                Exit::Die(Defect::from(LibraryDefect::CacheShutdownDriverDropped))
            }
        }
    }
    /// Stop accepting new work and describe the settlement of owned work.
    ///
    /// # Type parameters
    /// - `K`: Key type used for identity or lookup. Bound: `Send + Sync + 'static`.
    /// - `A`: Application value type. Bound: `Send + 'static`.
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    /// - `E`: Domain-error type.
    ///
    /// # Returns
    /// Type: `Effect<crate::PoolEndStatus, SharedValue<E>, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn shutdown<R: Send + Sync + 'static>(
        &self,
    ) -> Effect<crate::PoolEndStatus, SharedValue<E>, R> {
        let cache = CacheCapture::new(self);
        effect_uninterruptible! { program: Effect::new(move |_, context, finish| {
            let cache = match cache.retain() {
                Ok(cache) => cache,
                Err(error) => return runtime::finish(finish, error.exit()),
            };
            let storage = match cache.reserve_close_wait()
                .and_then(|notification| cache.reserve_shutdown_storage(context.frames(), notification))
            {
                Ok(storage) => storage,
                Err(error) => return runtime::finish(finish, cache.index_error(error).exit()),
            };
            Step::suspended(Box::pin(async move {
                cache.shutdown_start(storage).await;
                let status = {
                    let state = cache
                        .inner
                        .state
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner);
                    match &state.shutdown {
                        CacheShutdown::Closed(Some(Exit::Success(())) | None) => crate::PoolEndStatus::Clean,
                        CacheShutdown::Open
                        | CacheShutdown::Closing
                        | CacheShutdown::Closed(Some(
                            Exit::Fail(_)
                            | Exit::Die(_)
                            | Exit::Interrupted
                            | Exit::FinalizationFailed(_),
                        )) => crate::PoolEndStatus::Failed,
                    }
                };
                runtime::finish(finish, Exit::Success(status))
            }))
        }), }
    }
}
/// Typed cache shutdown driver used by cache.
///
/// # Type parameters
/// - `K`: Key type used for identity or lookup. Bound or type: `Send + Sync + 'static`.
/// - `A`: Application value type. Bound or type: `Send + 'static`.
/// - `E`: Domain-error type. Bound or type: `Send + 'static`.
struct CacheShutdownDriver<'a, K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> {
    /// Retained cache owner needed to complete lookup, publication, or shutdown.
    cache: &'a Cache<K, A, E>,
    /// Whether this affine driver reached canonical settlement before being dropped.
    settled: bool,
}
impl<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> Drop
    for CacheShutdownDriver<'_, K, A, E>
{
    ///
    /// # Returns
    /// Type: `()`.
    fn drop(&mut self) {
        if !self.settled {
            self.cache
                .inner
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .shutdown = CacheShutdown::Closed(Some(Exit::Die(Defect::from(
                LibraryDefect::CacheShutdownDriverDropped,
            ))));
            self.cache.notify_shutdown();
        }
    }
}

impl<K: Send + Sync + 'static, A: Send + 'static, E: Send + 'static> Entry<K, A, E> {
    /// # Type parameters
    /// - `K`: Key type used for identity or lookup. Bound: `Send + Sync + 'static`.
    /// - `A`: Application value type. Bound: `Send + 'static`.
    /// - `E`: Domain-error type. Bound: `Send + 'static`.
    ///
    /// # Returns
    /// Type: `()`.
    pub(crate) fn invalidate_association(&self) {
        let mut state = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        self.invalidated.store(true, Ordering::Release);
        state.invalidated = true;
    }
    /// # Type parameters
    /// - `K`: Key type used for identity or lookup. Bound: `Send + Sync + 'static`.
    /// - `A`: Application value type. Bound: `Send + 'static`.
    /// - `E`: Domain-error type. Bound: `Send + 'static`.
    ///
    /// # Returns
    /// Type: `bool`.
    /// Returns whether the requested condition holds.
    pub(crate) fn is_invalidated(&self) -> bool {
        self.invalidated.load(Ordering::Acquire)
    }
}

// One handoff per failed optimistic selection; no arbitrary retry batch.
///
/// # Returns
/// Type: `()`.
async fn cooperative_retry() {
    let mut yielded = false;
    std::future::poll_fn(|cx| {
        if yielded {
            std::task::Poll::Ready(())
        } else {
            yielded = true;
            cx.waker().wake_by_ref();
            std::task::Poll::Pending
        }
    })
    .await;
}
