//! Best-effort bounded locale preference persistence through one core queue/worker.

use super::{CultureId, LocalizationError};
use crate::{
    effect_finalizer, effect_future, effect_map, effect_map_error, effect_recover, effect_sync,
    effect_try_sync,
};
use effect::memory::{
    Bytes, MemoryError, MetadataLock, PreparedMemory, RegionId, SharedFrameValue, SharedSlot,
    SlotLease, SlotPool,
};
use effect::{
    AdmissionCapacity, AdmissionError, AsyncQueue, Effect, EffectConstruction, Exit, HasClock,
    HasTaskSpawner, PreparedCleanupConfig, PreparedPanicPool, PreparedQueue, PreparedQueueCapacity,
    PreparedQueueItem, PreparedSharedValuePool, ProviderAdmission, QueueCapacity, QueueError,
    QueueShutdown, Scope, SharedValue,
};
use effect::{effect, effect_timeout};
use std::future::{Future, poll_fn};
use std::mem::{ManuallyDrop, MaybeUninit};
use std::num::NonZeroUsize;
use std::ops::Deref;
use std::sync::{Arc, Mutex};
use std::task::Poll;
use std::time::Duration;

/// Deliberate local persistence shutdown semantics. Pending writes are not durable;
/// shutdown/process loss may discard accepted but not yet acknowledged jobs.
#[derive(Clone, Copy)]
#[must_use]
pub enum PreferenceShutdown {
    /// Discard buffered jobs after joining the owned worker's current cleanup.
    DiscardPending,
}
/// Explicit queue/admission/deadline policy; no unbounded hidden submit waiters.
#[derive(Clone, Copy)]
#[must_use]
pub struct PreferencePolicy {
    /// Maximum immutable jobs buffered in the existing core queue.
    pub buffered: NonZeroUsize,
    /// Maximum simultaneous bounded offers admitted before queue suspension.
    pub maximum_offers: NonZeroUsize,
    /// Positive elapsed admission deadline for one queue offer.
    pub offer_deadline: Duration,
    /// Explicit best-effort shutdown loss policy.
    pub shutdown: PreferenceShutdown,
}
impl PreferencePolicy {
    /// Validate a positive admission duration before acquiring any worker.
    ///
    /// # Errors
    /// Returns a definition error if the queue offer deadline is zero.
    pub fn validate(self) -> Result<Self, LocalizationError> {
        if self.offer_deadline.is_zero() {
            return Err(LocalizationError::Definition(
                "preference offer deadline".into(),
            ));
        }
        Ok(self)
    }
}
/// One immutable owned persistence job. No request/context/service references exist.
#[must_use]
pub struct PreferenceJob<U: Send + Sync + 'static> {
    /// Shared immutable user identity selected by the application.
    pub user: Arc<U>,
    /// Validated culture value moved from submission.
    pub culture: CultureId,
}
impl<U: Send + Sync + 'static> Clone for PreferenceJob<U> {
    /// Share the immutable user identity and validated culture without requiring `U: Clone`.
    fn clone(&self) -> Self {
        Self {
            user: self.user.clone(),
            culture: self.culture.clone(),
        }
    }
}
/// Protected expected preference error; writer failures retain typed source ownership.
#[must_use]
pub enum PreferenceError<W: Send + 'static> {
    /// Selected writer failed; details are never automatically sent to HTTP.
    Writer(
        /// Retained writer used to persist the preference update.
        SharedValue<W>,
    ),
    /// Core queue closed or rejected ownership.
    Queue(
        /// Error produced by the preference queue.
        QueueError,
    ),
    /// Bounded offer deadline expired.
    TimedOut,
    /// Immediate core offer admission failed.
    Admission(
        /// Reason the worker could not admit this operation.
        AdmissionError,
    ),
    /// Policy was rejected before worker acquisition.
    Definition(
        /// Localization error from resolving the preference definition.
        LocalizationError,
    ),
    /// The selected prepared preference workspace declined the operation.
    Memory(
        /// Prepared memory error from retaining or publishing the update.
        MemoryError,
    ),
}
/// Local submission acknowledgment, not a persistence durability claim.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[must_use]
pub enum PreferenceSubmission {
    /// Job committed to the local queue; the writer may still fail or be lost at shutdown.
    Accepted,
    /// Immediate admission or bounded queue-offer deadline prevented acceptance.
    Busy,
}
/// Last acknowledged job and retained typed failure. Adjacent successful duplicate
/// suppression compares owned identities/cultures without copying user payloads.
#[must_use]
pub struct PreferenceStatus<U: Send + Sync + 'static, W: Send + 'static> {
    /// Last job whose writer Effect succeeded including its cleanup.
    pub persisted: Option<PreferenceJob<U>>,
    /// Last expected writer failure retained as a shared typed owner.
    pub failure: Option<SharedValue<W>>,
}
impl<U: Send + Sync + 'static, W: Send + 'static> PreferenceStatus<U, W> {
    /// Share immutable jobs/failures without requiring U/W Clone.
    ///
    /// # Errors
    /// Returns the actual memory refusal if the retained writer failure cannot be shared.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            persisted: self.persisted.clone(),
            failure: self
                .failure
                .as_ref()
                .map(SharedValue::try_clone)
                .transpose()?,
        })
    }
}

/// Region-backed state pools for one independently prepared preference worker.
/// Field order ensures `status` drops before `queue` and `failures`.
struct PreparedPreferenceBacking<U: Send + Sync + 'static, W: Send + 'static> {
    /// One-slot pool supplying the active worker's status cell; cleared and returned as soon as all handles drop.
    status: SlotPool<'static, MetadataLock<State<U, W>>>,
    /// Uniquely acquirable prepared preference queue taken when the scoped worker starts.
    queue: MetadataLock<Option<PreparedQueue<PreferenceJob<U>>>>,
    /// Prepared shared cells retaining selected writer errors.
    failures: PreparedSharedValuePool<W>,
}

/// One independently prepared locale preference queue, status cell, and retained writer errors.
#[must_use]
pub struct PreparedLocalePreferences<U: Send + Sync + 'static, W: Send + 'static> {
    /// Region-owned queue slot, status pool, and failure cells shared across recipe clones.
    backing: SharedSlot<'static, PreparedPreferenceBacking<U, W>>,
    /// Explicit queue, offer and shutdown bounds selected at preparation.
    policy: PreferencePolicy,
}

impl<U: Send + Sync + 'static, W: Send + 'static> PreparedLocalePreferences<U, W> {
    /// Region demand for jobs, waiters, status cell, and typed failure payloads.
    ///
    /// In addition to `retained_failures`, reserve slots for the current status
    /// and the next write. Cleanup and panic storage are supplied independently.
    ///
    /// # Errors
    /// Returns a layout or arithmetic error if queue, status, or retained-failure backing cannot be represented.
    pub fn storage_bytes(
        policy: PreferencePolicy,
        retained_failures: NonZeroUsize,
    ) -> Result<Bytes, MemoryError> {
        PreparedQueue::<PreferenceJob<U>>::demand(
            QueueCapacity::Bounded(policy.buffered),
            Self::capacity(policy)?,
        )?
        .region_bytes
        .checked_add(PreparedSharedValuePool::<W>::storage_bytes(
            Self::failure_slots(retained_failures)?,
        )?)?
        .checked_add(SlotPool::<MetadataLock<State<U, W>>>::storage_bytes(1)?)?
        .checked_add(SlotPool::<PreparedPreferenceBacking<U, W>>::storage_bytes(
            1,
        )?)
    }

    /// Exact fresh-partition demand for [`Self::prepare`], including `RegionAllocator` headers and alignment padding.
    /// Cleanup and panic storage are supplied independently.
    ///
    /// # Errors
    /// Returns a layout or arithmetic error if queue, status, or retained-failure backing cannot be represented.
    pub fn partition_demand(
        policy: PreferencePolicy,
        retained_failures: NonZeroUsize,
    ) -> Result<crate::PartitionDemand, MemoryError> {
        let queue_demand = Self::queue_partition_demand(policy)?;
        let failures = crate::slot_pool_partition_demand::<MaybeUninit<MetadataLock<W>>>(
            Self::failure_slots(retained_failures)?,
        )?;
        let status = crate::slot_pool_partition_demand::<MetadataLock<State<U, W>>>(1)?;
        let backing = crate::slot_pool_partition_demand::<PreparedPreferenceBacking<U, W>>(1)?;
        queue_demand
            .checked_add(failures)?
            .checked_add(status)?
            .checked_add(backing)
    }

    /// Prepare the physical jobs, status cell, failure cells, and offer/take controls for one hosted worker.
    ///
    /// # Errors
    /// Returns the actual layout, arithmetic, or regional allocation refusal while provisioning the queue, status, and failures.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        policy: PreferencePolicy,
        retained_failures: NonZeroUsize,
        cleanup: &PreparedCleanupConfig<QueueError>,
        panics: &PreparedPanicPool,
    ) -> Result<Self, MemoryError> {
        let queue = PreparedQueue::prepare(
            memory,
            region,
            QueueCapacity::Bounded(policy.buffered),
            Self::capacity(policy)?,
            cleanup,
            panics,
        )?;
        let failures = PreparedSharedValuePool::prepare(
            memory,
            region,
            Self::failure_slots(retained_failures)?,
        )?;
        let status = memory.slots(region, 1, |_| {
            Ok(MetadataLock::new(State {
                persisted: None,
                failure: None,
            }))
        })?;
        let mut queue = Some(queue);
        let mut status = Some(status);
        let mut failures = Some(failures);
        let backing_pool = memory.slots(region, 1, |_| {
            let status = status.take().ok_or(MemoryError::NoSlot)?;
            let queue = queue.take().ok_or(MemoryError::NoSlot)?;
            let failures = failures.take().ok_or(MemoryError::NoSlot)?;
            Ok(PreparedPreferenceBacking {
                status,
                queue: MetadataLock::new(Some(queue)),
                failures,
            })
        })?;
        let backing = backing_pool.checkout()?.share();
        Ok(Self { backing, policy })
    }

    /// Retain the exact startup-selected prepared preference storage handles.
    ///
    /// # Errors
    /// Returns the actual memory refusal if regional backing ownership cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            backing: self.backing.try_clone()?,
            policy: self.policy,
        })
    }

    /// Compute exact fresh-partition demand for the underlying `PreparedQueue<PreferenceJob<U>>`.
    fn queue_partition_demand(
        policy: PreferencePolicy,
    ) -> Result<crate::PartitionDemand, MemoryError> {
        let capacity = Self::capacity(policy)?;
        let q = PreparedQueue::<PreferenceJob<U>>::demand(
            QueueCapacity::Bounded(policy.buffered),
            capacity,
        )?;
        let operations = capacity
            .producers
            .checked_add(capacity.takers)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let scratch_count = operations
            .checked_add(1)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let discard = capacity
            .producers
            .checked_add(q.buffer_slots)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let panic_slots = q
            .offer_panic_slots
            .max(q.take_panic_slots)
            .max(q.shutdown_panic_slots);
        let event_allocs = operations
            .checked_mul(2)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let per_scratch_vecs = usize::from(operations > 0)
            + usize::from(discard > 0)
            + usize::from(panic_slots > 0) * 2;
        let scratch_vec_allocs = scratch_count
            .checked_mul(per_scratch_vecs)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let state_vecs = usize::from(q.buffer_slots > 0)
            + usize::from(capacity.producers > 0)
            + usize::from(capacity.takers > 0);
        let total_allocs = 5_usize
            .checked_add(event_allocs)
            .and_then(|count| count.checked_add(scratch_vec_allocs))
            .and_then(|count| count.checked_add(state_vecs))
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let word = crate::word_allocation_overhead()?;
        let block_align = std::mem::align_of::<usize>();
        let align = std::mem::align_of::<PreferenceJob<U>>().max(block_align);
        let payload_extra_align = align.saturating_sub(block_align);
        let worst_rounding = (block_align - 1)
            .checked_mul(total_allocs)
            .and_then(|count| count.checked_add(payload_extra_align))
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let bytes = q
            .region_bytes
            .checked_add(word.checked_mul(total_allocs)?)?
            .checked_add(Bytes::new(worst_rounding))?;
        Ok(crate::PartitionDemand {
            bytes,
            alignment: align,
            allocations: total_allocs,
        })
    }

    /// Compute queue payload capacity including buffered offers, suspended producers, the writer and last-success status.
    fn capacity(policy: PreferencePolicy) -> Result<PreparedQueueCapacity, MemoryError> {
        let producers = policy.maximum_offers.get();
        // Besides buffered/suspending offers, one item can be in the writer
        // and one remains in last-success status until a replacement commits.
        let payloads = policy
            .buffered
            .get()
            .checked_add(producers)
            .and_then(|payloads| payloads.checked_add(2))
            .ok_or(MemoryError::ArithmeticOverflow)?;
        Ok(PreparedQueueCapacity {
            payloads,
            producers,
            takers: 1,
        })
    }

    /// Add two internal failure owners to the caller-selected retained-failure capacity with checked arithmetic.
    fn failure_slots(retained_failures: NonZeroUsize) -> Result<usize, MemoryError> {
        retained_failures
            .get()
            .checked_add(2)
            .ok_or(MemoryError::ArithmeticOverflow)
    }
}

/// Preference job retained by ordinary ownership or a prepared queue item lease.
enum OwnedJob<U: Send + Sync + 'static> {
    Ordinary(PreferenceJob<U>),
    Prepared(PreparedQueueItem<PreferenceJob<U>>),
}
impl<U: Send + Sync + 'static> Deref for OwnedJob<U> {
    /// Original user/culture preference job retained by the selected queue owner.
    type Target = PreferenceJob<U>;
    /// Borrow the original preference job while its selected owner remains live.
    fn deref(&self) -> &Self::Target {
        match self {
            Self::Ordinary(job) => job,
            Self::Prepared(job) => job,
        }
    }
}

/// Last acknowledged preference job and most recently retained writer failure.
struct State<U: Send + Sync + 'static, W: Send + 'static> {
    /// Last acknowledged preference job retained for deduplication and status.
    persisted: Option<OwnedJob<U>>,
    /// Last retained writer failure, preventing successful-write deduplication until cleared.
    failure: Option<SharedValue<W>>,
}

/// Counted regional status slot whose final owner clears retained job/failure leases outside the lock before returning the slot.
struct PreparedStatusOwner<U: Send + Sync + 'static, W: Send + 'static>(
    ManuallyDrop<SharedSlot<'static, MetadataLock<State<U, W>>>>,
);
impl<U: Send + Sync + 'static, W: Send + 'static> PreparedStatusOwner<U, W> {
    /// Wrap a newly checked-out regional status slot as a shared owner.
    fn new(slot: SlotLease<'static, MetadataLock<State<U, W>>>) -> Self {
        Self(ManuallyDrop::new(slot.share()))
    }

    /// Retain another handle to the same regional status cell.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self(ManuallyDrop::new(self.0.try_clone()?)))
    }

    /// Perform one short synchronous status inspection or update.
    fn with<A>(&self, access: impl FnOnce(&mut State<U, W>) -> A) -> A {
        self.0.with(access)
    }
}
impl<U: Send + Sync + 'static, W: Send + 'static> Drop for PreparedStatusOwner<U, W> {
    /// On the final owner, clear retained job and failure leases outside the lock before returning the slot.
    fn drop(&mut self) {
        // SAFETY: this destructor consumes the owned SharedSlot handle exactly once.
        let slot = unsafe { ManuallyDrop::take(&mut self.0) };
        if let Some(slot) = slot.into_last() {
            let retired = slot.with(|state| (state.persisted.take(), state.failure.take()));
            let mut cleanup = effect::__private::CleanupUnwinds::new();
            cleanup.capture(|| drop(retired));
            cleanup.capture(|| drop(slot));
            cleanup.finish();
        }
    }
}

/// Ordinary or region-backed shared preference status storage.
enum PreferenceState<U: Send + Sync + 'static, W: Send + 'static> {
    Ordinary(Arc<Mutex<State<U, W>>>),
    Prepared {
        status: PreparedStatusOwner<U, W>,
        backing: SharedSlot<'static, PreparedPreferenceBacking<U, W>>,
    },
}
impl<U: Send + Sync + 'static, W: Send + 'static> PreferenceState<U, W> {
    /// Retain the same status storage without copying retained payloads.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(match self {
            Self::Ordinary(status) => Self::Ordinary(status.clone()),
            Self::Prepared { status, backing } => Self::Prepared {
                status: status.try_clone()?,
                backing: backing.try_clone()?,
            },
        })
    }

    /// Run a short synchronous status inspection or update.
    fn with<A>(&self, access: impl FnOnce(&mut State<U, W>) -> A) -> A {
        match self {
            Self::Ordinary(status) => {
                let mut guard = status
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                access(&mut guard)
            }
            Self::Prepared { status, .. } => status.with(access),
        }
    }

    /// Borrow the prepared shared-value failure pool when operating in prepared mode.
    fn failures(&self) -> Option<&PreparedSharedValuePool<W>> {
        match self {
            Self::Ordinary(_) => None,
            Self::Prepared { backing, .. } => Some(&backing.failures),
        }
    }
}

/// Selected bounded preference queue and its matching producer admission resources.
enum JobQueue<U: Send + Sync + 'static> {
    Ordinary(AsyncQueue<PreferenceJob<U>>, ProviderAdmission),
    Prepared(PreparedQueue<PreferenceJob<U>>),
}
impl<U: Send + Sync + 'static> JobQueue<U> {
    /// Retain the same preference queue and producer admission without copying user payloads.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(match self {
            Self::Ordinary(queue, permit) => Self::Ordinary(queue.clone(), permit.try_clone()?),
            Self::Prepared(queue) => Self::Prepared(queue.try_clone()?),
        })
    }
}

/// Race queue progress with cancellation while preserving the queue operation's complete Exit.
async fn await_queue<A>(
    cancelled: impl Future<Output = ()>,
    queue: impl Future<Output = Exit<A, QueueError>>,
) -> Exit<A, QueueError> {
    let mut cancelled = std::pin::pin!(cancelled);
    let mut queue = std::pin::pin!(queue);
    poll_fn(|context| {
        if cancelled.as_mut().poll(context).is_ready() {
            return Poll::Ready(Exit::Interrupted);
        }
        queue.as_mut().poll(context)
    })
    .await
}

/// Await one prepared preference job directly inside a framed worker future.
async fn take_prepared_job<U: Send + Sync + 'static, W: Send + 'static>(
    queue: &PreparedQueue<PreferenceJob<U>>,
    context: &effect::NativeContext,
) -> Exit<OwnedJob<U>, PreferenceError<W>> {
    let cancelled = match context.try_cancelled() {
        Ok(cancelled) => cancelled,
        Err(error) => return Exit::Fail(PreferenceError::Memory(error)),
    };
    let take = match queue.take_native() {
        Ok(take) => take,
        Err(error) => return Exit::Fail(PreferenceError::Memory(error)),
    };
    let outcome = await_queue(cancelled, take)
        .await
        .map_error(PreferenceError::Queue);
    match outcome.into_failure() {
        Ok(item) => Exit::Success(OwnedJob::Prepared(item)),
        Err(failure) => failure,
    }
}

/// Shared scoped queue/status/admission handle; exactly one worker is acquired.
#[must_use]
pub struct LocalePreferences<U: Send + Sync + 'static, W: Send + 'static> {
    /// Core queue retaining only immutable jobs.
    queue: JobQueue<U>,
    /// Protected last acknowledgment/failure and optional regional failure pool.
    status: PreferenceState<U, W>,
    /// Deliberate local admission/shutdown policy.
    policy: PreferencePolicy,
}
impl<U: Send + Sync + 'static, W: Send + 'static> LocalePreferences<U, W> {
    /// Share the same queue and worker, never acquire another background task.
    ///
    /// # Errors
    /// Returns the actual memory refusal if queue or status ownership cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            queue: self.queue.try_clone()?,
            status: self.status.try_clone()?,
            policy: self.policy,
        })
    }
}
impl<U: Send + Sync + 'static, W: Send + 'static> LocalePreferences<U, W> {
    /// Each execution validates policy and acquires a fresh bounded queue/worker
    /// in the supplied host scope. The writer receives owned immutable jobs; errors
    /// move through the selected injection without requiring payload Clone.
    pub fn scoped<E, R>(
        scope: Scope<E>,
        policy: PreferencePolicy,
        same_user: impl Fn(&U, &U) -> bool + Send + Sync + 'static,
        writer: impl Fn(Arc<U>, CultureId) -> Effect<(), W, R> + Send + Sync + 'static,
        inject: impl Fn(PreferenceError<W>) -> E + Send + Sync + 'static,
    ) -> Effect<Self, E, R>
    where
        E: Send + 'static,
        R: HasTaskSpawner + Send + Sync + 'static,
    {
        Self::scoped_ordinary(scope, policy, same_user, writer, inject)
    }

    /// Run the existing preference policy with queue, status, and error cells from a prepared region,
    /// framing acquisition, shutdown registration, and worker execution in `construction`.
    pub fn scoped_prepared<E, R, S, F, I>(
        construction: &EffectConstruction<R, E>,
        scope: Scope<E>,
        storage: PreparedLocalePreferences<U, W>,
        same_user: S,
        writer: F,
        inject: I,
    ) -> Effect<Self, E, R>
    where
        E: Send + 'static,
        R: HasTaskSpawner + Send + Sync + 'static,
        S: Fn(&U, &U) -> bool + Send + Sync + 'static,
        F: Fn(Arc<U>, CultureId) -> Effect<(), W, R> + Send + Sync + 'static,
        I: Fn(PreferenceError<W>) -> E + Send + Sync + 'static,
    {
        let callbacks = match construction.capture((same_user, writer, inject)) {
            Ok(callbacks) => callbacks,
            Err(error) => return Effect::construction_refused(construction, error),
        };
        let selected = match construction.try_clone() {
            Ok(selected) => selected,
            Err(error) => return Effect::construction_refused(construction, error),
        };
        effect_future! {
            exit_with_context;
            storage: construction,
            body: move |env: Arc<R>, native| {
                let admitted = (|| {
                    Ok::<_, MemoryError>((
                        scope.try_clone()?,
                        storage.try_clone()?,
                        callbacks.try_clone()?,
                        selected.try_clone()?,
                    ))
                })()
                .map_err(|error| selected.capacity_error(error));
                async move {
                    let (scope, storage, callbacks, selected) = match admitted {
                        Ok(admitted) => admitted,
                        Err(error) => return Exit::Fail(error),
                    };
                    Self::acquire_prepared_worker(scope, storage, callbacks, selected, env, native)
                        .await
                }
            },
        }
    }

    /// Open the prepared queue/status slot, register shutdown finalization, and fork its framed worker.
    async fn acquire_prepared_worker<E, R, S, F, I>(
        scope: Scope<E>,
        storage: PreparedLocalePreferences<U, W>,
        callbacks: SharedFrameValue<(S, F, I)>,
        selected: EffectConstruction<R, E>,
        env: Arc<R>,
        native: effect::NativeContext,
    ) -> Exit<Self, E>
    where
        E: Send + 'static,
        R: HasTaskSpawner + Send + Sync + 'static,
        S: Fn(&U, &U) -> bool + Send + Sync + 'static,
        F: Fn(Arc<U>, CultureId) -> Effect<(), W, R> + Send + Sync + 'static,
        I: Fn(PreferenceError<W>) -> E + Send + Sync + 'static,
    {
        let preferences = match Self::open_prepared_queue(&storage) {
            Ok(preferences) => preferences,
            Err(error) => return Exit::Fail((callbacks.value().2)(error)),
        };
        let (close_queue, close_scope, worker_preferences, worker_callbacks, close_callbacks) =
            match (|| {
                let queue = match &preferences.queue {
                    JobQueue::Prepared(queue) => queue.try_clone()?,
                    JobQueue::Ordinary(_, _) => return Err(MemoryError::InvalidLayout),
                };
                Ok::<_, MemoryError>((
                    queue,
                    scope.try_clone()?,
                    preferences.try_clone()?,
                    callbacks.try_clone()?,
                    callbacks.try_clone()?,
                ))
            })() {
                Ok(parts) => parts,
                Err(error) => {
                    return Exit::Fail((callbacks.value().2)(PreferenceError::Memory(error)));
                }
            };
        let close_effect = close_prepared_queue(
            &selected,
            close_queue,
            storage.policy.shutdown,
            close_callbacks,
        );
        let finalizer = effect_finalizer! {
            scope: close_scope,
            body: close_effect,
        };
        if let Err(failure) = native
            .run(finalizer, Arc::clone(&env))
            .await
            .into_failure::<Self>()
        {
            return failure;
        }
        let worker =
            Self::preference_worker_prepared(&selected, worker_preferences, worker_callbacks);
        match native
            .run(
                effect::effect_scope! { fork; scope: scope, program: worker, },
                env,
            )
            .await
            .into_failure::<Self>()
        {
            Ok(_) => Exit::Success(preferences),
            Err(failure) => failure,
        }
    }

    /// Validate policy and acquire an ordinary queue/status handle.
    fn open_ordinary_queue(policy: PreferencePolicy) -> Result<Self, PreferenceError<W>> {
        let policy = policy.validate().map_err(PreferenceError::Definition)?;
        let queue = JobQueue::Ordinary(
            AsyncQueue::new(QueueCapacity::Bounded(policy.buffered)),
            ProviderAdmission::new(AdmissionCapacity::Bounded(policy.maximum_offers)),
        );
        Ok(Self {
            queue,
            status: PreferenceState::Ordinary(Arc::new(Mutex::new(State {
                persisted: None,
                failure: None,
            }))),
            policy,
        })
    }

    /// Validate policy and uniquely acquire the prepared queue and regional status slot.
    fn open_prepared_queue(
        storage: &PreparedLocalePreferences<U, W>,
    ) -> Result<Self, PreferenceError<W>> {
        let policy = storage
            .policy
            .validate()
            .map_err(PreferenceError::Definition)?;
        let status_slot = storage
            .backing
            .status
            .checkout()
            .map_err(PreferenceError::Memory)?;
        let backing = storage
            .backing
            .try_clone()
            .map_err(PreferenceError::Memory)?;
        let queue = storage
            .backing
            .queue
            .with(Option::take)
            .ok_or(PreferenceError::Memory(MemoryError::Busy))?;
        Ok(Self {
            queue: JobQueue::Prepared(queue),
            status: PreferenceState::Prepared {
                status: PreparedStatusOwner::new(status_slot),
                backing,
            },
            policy,
        })
    }

    /// Acquire an ordinary queue and fork its writer in the supplied scope after registering explicit shutdown cleanup.
    fn scoped_ordinary<E, R>(
        scope: Scope<E>,
        policy: PreferencePolicy,
        same_user: impl Fn(&U, &U) -> bool + Send + Sync + 'static,
        writer: impl Fn(Arc<U>, CultureId) -> Effect<(), W, R> + Send + Sync + 'static,
        inject: impl Fn(PreferenceError<W>) -> E + Send + Sync + 'static,
    ) -> Effect<Self, E, R>
    where
        E: Send + 'static,
        R: HasTaskSpawner + Send + Sync + 'static,
    {
        let same_user = Arc::new(same_user);
        let writer = Arc::new(writer);
        let inject = Arc::new(inject);
        let initial_inject = inject.clone();
        let open = effect_try_sync! {
            body: move || Self::open_ordinary_queue(policy),
            on_error: move |error| initial_inject(error),
        };
        effect! {
            bind;
            program: open,
            body: move |preferences: Self| {
                let parts = (|| {
                    let queue = match &preferences.queue {
                        JobQueue::Ordinary(queue, _) => queue.clone(),
                        JobQueue::Prepared(_) => return Err(MemoryError::InvalidLayout),
                    };
                    Ok::<_, MemoryError>((queue, scope.try_clone()?, preferences.try_clone()?))
                })();
                let (queue, fork_scope, worker_preferences) = match parts {
                    Ok(parts) => parts,
                    Err(error) => {
                        return effect::effect_from_result! {
                            once;
                            result: Err(inject(PreferenceError::Memory(error))),
                        };
                    }
                };
                let shutdown_inject = inject.clone();
                let mode = match policy.shutdown {
                    PreferenceShutdown::DiscardPending => QueueShutdown::Discard,
                };
                let close = effect_finalizer! {
                    scope: scope,
                    body: effect_map_error! {
                        program: effect! { queue_shutdown; queue: queue, mode: mode, },
                        map: move |error| shutdown_inject(PreferenceError::Queue(error)),
                    },
                };
                let worker = Self::preference_worker_ordinary(
                    worker_preferences,
                    writer.clone(),
                    same_user.clone(),
                    inject.clone(),
                );
                let inject = inject.clone();
                effect! {
                    bind;
                    program: close,
                    body: move |()| {
                        let admitted = (|| Ok::<_, MemoryError>((preferences.try_clone()?, fork_scope.try_clone()?)))();
                        let (publication, scope) = match admitted {
                            Ok(admitted) => admitted,
                            Err(error) => {
                                return effect::effect_from_result! {
                                    once;
                                    result: Err(inject(PreferenceError::Memory(error))),
                                };
                            }
                        };
                        let worker = worker.clone();
                        let inject = inject.clone();
                        effect! {
                            let publication = publication
                                .try_clone()
                                .map_err(|error| inject(PreferenceError::Memory(error)));
                            let worker = worker.clone();
                            let scope = scope
                                .try_clone()
                                .map_err(|error| inject(PreferenceError::Memory(error)));
                            let publication =
                                effect::effect_from_result! { once; result: publication, }?;
                            let scope = effect::effect_from_result! { once; result: scope, }?;
                            effect::effect_scope! { fork; scope: scope, program: worker, }?;
                            publication
                        }
                    },
                }
            },
        }
    }

    /// Consume preference jobs serially on the prepared path, framed in `construction` with zero per-job heap allocations.
    fn preference_worker_prepared<E, R, S, F, I>(
        construction: &EffectConstruction<R, E>,
        worker_preferences: Self,
        callbacks: SharedFrameValue<(S, F, I)>,
    ) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: HasTaskSpawner + Send + Sync + 'static,
        S: Fn(&U, &U) -> bool + Send + Sync + 'static,
        F: Fn(Arc<U>, CultureId) -> Effect<(), W, R> + Send + Sync + 'static,
        I: Fn(PreferenceError<W>) -> E + Send + Sync + 'static,
    {
        let fallback = match construction.try_clone() {
            Ok(fallback) => fallback,
            Err(error) => return Effect::construction_refused(construction, error),
        };
        effect_future! {
            exit_with_context;
            storage: construction,
            body: move |env: Arc<R>, context| {
                let admitted = (|| {
                    Ok::<_, MemoryError>((
                        worker_preferences.try_clone()?,
                        callbacks.try_clone()?,
                    ))
                })()
                .map_err(|error| fallback.capacity_error(error));
                async move {
                    let (preferences, callbacks) = match admitted {
                        Ok(admitted) => admitted,
                        Err(error) => return Exit::Fail(error),
                    };
                    Self::run_prepared_worker(preferences, callbacks, env, context).await
                }
            },
        }
    }

    /// Drive the serial prepared preference worker loop with pre-reserved regional failure cells.
    async fn run_prepared_worker<E, R, S, F, I>(
        preferences: Self,
        callbacks: SharedFrameValue<(S, F, I)>,
        env: Arc<R>,
        context: effect::NativeContext,
    ) -> Exit<(), E>
    where
        E: Send + 'static,
        R: HasTaskSpawner + Send + Sync + 'static,
        S: Fn(&U, &U) -> bool + Send + Sync + 'static,
        F: Fn(Arc<U>, CultureId) -> Effect<(), W, R> + Send + Sync + 'static,
        I: Fn(PreferenceError<W>) -> E + Send + Sync + 'static,
    {
        let JobQueue::Prepared(ref queue) = preferences.queue else {
            return Exit::Fail((callbacks.value().2)(PreferenceError::Memory(
                MemoryError::InvalidLayout,
            )));
        };
        let Some(failures) = preferences.status.failures() else {
            return Exit::Fail((callbacks.value().2)(PreferenceError::Memory(
                MemoryError::InvalidLayout,
            )));
        };
        loop {
            let job = match take_prepared_job(queue, &context).await {
                Exit::Success(job) => job,
                Exit::Fail(PreferenceError::Queue(QueueError::Shutdown)) => {
                    return Exit::Success(());
                }
                Exit::Fail(error) => return Exit::Fail((callbacks.value().2)(error)),
                Exit::Die(defect) => return Exit::Die(defect),
                Exit::Interrupted => return Exit::Interrupted,
                Exit::FinalizationFailed(failure) => {
                    return Exit::<(), _>::FinalizationFailed(failure)
                        .map_error(|error| (callbacks.value().2)(error));
                }
            };
            let previous_user = preferences.previous_user(&job);
            if previous_user.is_some_and(|previous| (callbacks.value().0)(&previous, &job.user)) {
                continue;
            }
            let mut error_cell = match failures.reserve() {
                Ok(cell) => Some(cell),
                Err(error) => {
                    return Exit::Fail((callbacks.value().2)(PreferenceError::Memory(error)));
                }
            };
            match effect::effect! {
                run_in_context;
                context: context,
                program: (callbacks.value().1)(job.user.clone(), job.culture.clone()),
                environment: env.clone(),
            }
            .await
            {
                Exit::Success(()) => preferences.record_persisted(job),
                Exit::Fail(error) => {
                    let retained = match error_cell.take().ok_or(MemoryError::NoSlot) {
                        Ok(cell) => cell.publish(error),
                        Err(memory_error) => {
                            return Exit::Fail((callbacks.value().2)(PreferenceError::Memory(
                                memory_error,
                            )));
                        }
                    };
                    preferences.record_failure(retained);
                }
                Exit::Die(defect) => return Exit::Die(defect),
                Exit::Interrupted => return Exit::Interrupted,
                Exit::FinalizationFailed(failure) => {
                    return Exit::<(), _>::FinalizationFailed(failure).map_error(|error| {
                        let mapped = if let Some(cell) = error_cell.take() {
                            PreferenceError::Writer(cell.publish(error))
                        } else {
                            match failures.reserve() {
                                Ok(cell) => PreferenceError::Writer(cell.publish(error)),
                                Err(memory_error) => PreferenceError::Memory(memory_error),
                            }
                        };
                        (callbacks.value().2)(mapped)
                    });
                }
            }
        }
    }

    /// Consume preference jobs serially on the ordinary path, apply the selected writer, and retain status.
    fn preference_worker_ordinary<E, R>(
        worker_preferences: Self,
        writer: Arc<impl Fn(Arc<U>, CultureId) -> Effect<(), W, R> + Send + Sync + 'static>,
        same_user: Arc<impl Fn(&U, &U) -> bool + Send + Sync + 'static>,
        worker_inject: Arc<impl Fn(PreferenceError<W>) -> E + Send + Sync + 'static>,
    ) -> Effect<(), E, R>
    where
        E: Send + 'static,
        R: HasTaskSpawner + Send + Sync + 'static,
    {
        effect_future! {
            exit_with_context; body: move |env: Arc<R>, context| {
                let preferences = worker_preferences.try_clone();
                let writer = writer.clone();
                let same_user = same_user.clone();
                let inject = worker_inject.clone();
                async move {
                    let preferences = match preferences {
                        Ok(preferences) => preferences,
                        Err(error) => return Exit::Fail(inject(PreferenceError::Memory(error))),
                    };
                    let JobQueue::Ordinary(ref queue, _) = preferences.queue else {
                        return Exit::Fail(inject(PreferenceError::Memory(
                            MemoryError::InvalidLayout,
                        )));
                    };
                    loop {
                        let job = match effect::effect! {
                            run_in_context;
                            context: context,
                            program: effect! { queue_take; queue: queue, },
                            environment: env.clone(),
                        }
                        .await
                        {
                            Exit::Success(job) => OwnedJob::Ordinary(job),
                            Exit::Fail(QueueError::Shutdown) => return Exit::Success(()),
                            Exit::Die(defect) => return Exit::Die(defect),
                            Exit::Interrupted => return Exit::Interrupted,
                            Exit::FinalizationFailed(failure) => {
                                return Exit::<(), _>::FinalizationFailed(failure)
                                    .map_error(|error| inject(PreferenceError::Queue(error)));
                            }
                        };
                        let previous_user = preferences.previous_user(&job);
                        if previous_user.is_some_and(|previous| same_user(&previous, &job.user)) {
                            continue;
                        }
                        match effect::effect! {
                            run_in_context;
                            context: context,
                            program: writer(job.user.clone(), job.culture.clone()),
                            environment: env.clone(),
                        }
                        .await
                        {
                            Exit::Success(()) => preferences.record_persisted(job),
                            Exit::Fail(error) => {
                                preferences.record_failure(SharedValue::new(error));
                            }
                            Exit::Die(defect) => return Exit::Die(defect),
                            Exit::Interrupted => return Exit::Interrupted,
                            Exit::FinalizationFailed(failure) => {
                                return Exit::<(), _>::FinalizationFailed(failure).map_error(
                                    |error| {
                                        inject(PreferenceError::Writer(SharedValue::new(error)))
                                    },
                                );
                            }
                        }
                    }
                }
            },
        }
    }

    /// Retain the last persisted user for the same culture when no writer failure is present;
    /// the caller's selected identity comparison decides whether the write is redundant.
    fn previous_user(&self, job: &PreferenceJob<U>) -> Option<Arc<U>> {
        self.status.with(|status| {
            status
                .persisted
                .as_ref()
                .filter(|previous| status.failure.is_none() && previous.culture == job.culture)
                .map(|previous| previous.user.clone())
        })
    }

    /// Publish a successfully written preference job as the retained acknowledged status.
    fn record_persisted(&self, job: OwnedJob<U>) {
        let retired = self
            .status
            .with(|status| (status.persisted.replace(job), status.failure.take()));
        drop(retired);
    }

    /// Publish a retained writer failure while dropping any replaced failure outside the status lock.
    fn record_failure(&self, failure: SharedValue<W>) {
        let retired = self.status.with(|status| status.failure.replace(failure));
        drop(retired);
    }

    /// Move one immutable job through bounded immediate/queue admission. Busy is
    /// never presented as a persisted preference; queue shutdown stays typed.
    pub fn submit<R: HasClock + HasTaskSpawner + Send + Sync + 'static>(
        &self,
        storage: &EffectConstruction<R, PreferenceError<W>>,
        execution: &effect::PreparedScopedExecution<PreferenceError<W>>,
        user: Arc<U>,
        culture: CultureId,
    ) -> Effect<PreferenceSubmission, PreferenceError<W>, R> {
        match &self.queue {
            JobQueue::Ordinary(queue, offers) => {
                let offers = match offers.try_clone() {
                    Ok(offers) => offers,
                    Err(error) => {
                        return effect::effect_from_result! { once; storage: storage, result: Err(PreferenceError::Memory(error)), };
                    }
                };
                self.submit_ordinary(storage, execution, queue.clone(), offers, user, culture)
            }
            JobQueue::Prepared(queue) => {
                let queue = match queue.try_clone() {
                    Ok(queue) => queue,
                    Err(error) => {
                        return effect::effect_from_result! { once; storage: storage, result: Err(PreferenceError::Memory(error)), };
                    }
                };
                prepared_offer(
                    storage,
                    execution,
                    queue,
                    user,
                    culture,
                    self.policy.offer_deadline,
                )
            }
        }
    }

    /// Offer an owned preference job under the selected ordinary producer admission and clock policy.
    fn submit_ordinary<R: HasClock + HasTaskSpawner + Send + Sync + 'static>(
        &self,
        storage: &EffectConstruction<R, PreferenceError<W>>,
        execution: &effect::PreparedScopedExecution<PreferenceError<W>>,
        queue: AsyncQueue<PreferenceJob<U>>,
        offers: ProviderAdmission,
        user: Arc<U>,
        culture: CultureId,
    ) -> Effect<PreferenceSubmission, PreferenceError<W>, R> {
        let authority = match (|| storage.capture((storage.try_clone()?, execution.try_clone()?)))()
        {
            Ok(authority) => authority,
            Err(error) => {
                return effect::effect_from_result! {
                    once; storage: storage, result: Err(PreferenceError::Memory(error)),
                };
            }
        };
        let recover_storage = match storage.try_clone() {
            Ok(recover_storage) => recover_storage,
            Err(error) => {
                return effect::effect_from_result! {
                    once; storage: storage, result: Err(PreferenceError::Memory(error)),
                };
            }
        };
        let job = PreferenceJob { user, culture };
        let deadline = self.policy.offer_deadline;
        let program = effect_recover! {
            storage: storage,
            program: crate::admission::independent(
                &offers,
                move || {
                    effect_map! {
                        storage: &authority.value().0,
                        program: effect_timeout! {
                            storage: &authority.value().0,
                            execution: &authority.value().1,
                            program: effect_map_error! {
                                program: effect! {
                                    queue_offer_with;
                                    queue: queue,
                                    factory: {
                                        let job = job.clone();
                                        move || job.clone()
                                    },
                                },
                                map: PreferenceError::Queue,
                            },
                            duration: deadline,
                            on_timeout: || PreferenceError::TimedOut,
                        },
                        map: |()| PreferenceSubmission::Accepted,
                    }
                },
                PreferenceError::Admission,
            ),
            recover: move |error| match error {
                PreferenceError::TimedOut | PreferenceError::Admission(AdmissionError::Full) => {
                    effect_sync! {
                        storage: &recover_storage,
                        body: || PreferenceSubmission::Busy,
                    }
                }
                error @ (PreferenceError::Writer(_)
                | PreferenceError::Queue(_)
                | PreferenceError::Admission(
                    AdmissionError::Closed | AdmissionError::Overflow,
                )
                | PreferenceError::Definition(_)
                | PreferenceError::Memory(_)) => effect::effect_from_result! {
                    once;
                    storage: &recover_storage,
                    result: Err(error),
                },
            },
        };
        drop(offers);
        program
    }

    /// Read protected immutable status without retaining request-scoped capabilities or allocating on the heap.
    ///
    /// # Errors
    /// Returns the actual memory refusal if the retained writer failure cannot be shared.
    pub fn status(&self) -> Result<PreferenceStatus<U, W>, MemoryError> {
        self.status.with(|status| {
            let persisted = status.persisted.as_ref().map(|job| PreferenceJob {
                user: job.user.clone(),
                culture: job.culture.clone(),
            });
            Ok(PreferenceStatus {
                persisted,
                failure: status
                    .failure
                    .as_ref()
                    .map(SharedValue::try_clone)
                    .transpose()?,
            })
        })
    }
}

/// Build the framed prepared-queue shutdown finalizer effect without unframed closures.
fn close_prepared_queue<U, W, E, R, S, F, I>(
    construction: &EffectConstruction<R, E>,
    queue: PreparedQueue<PreferenceJob<U>>,
    shutdown: PreferenceShutdown,
    callbacks: SharedFrameValue<(S, F, I)>,
) -> Effect<(), E, R>
where
    U: Send + Sync + 'static,
    W: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
    S: Fn(&U, &U) -> bool + Send + Sync + 'static,
    F: Fn(Arc<U>, CultureId) -> Effect<(), W, R> + Send + Sync + 'static,
    I: Fn(PreferenceError<W>) -> E + Send + Sync + 'static,
{
    let mode = match shutdown {
        PreferenceShutdown::DiscardPending => QueueShutdown::Discard,
    };
    let fallback = match construction.try_clone() {
        Ok(fallback) => fallback,
        Err(error) => return Effect::construction_refused(construction, error),
    };
    effect_future! {
        exit_with_context;
        storage: construction,
        body: move |_: Arc<R>, _| {
            let admitted = (|| Ok::<_, MemoryError>((queue.try_clone()?, callbacks.try_clone()?)))()
                .map_err(|error| fallback.capacity_error(error));
            async move {
                let (queue, callbacks) = match admitted {
                    Ok(admitted) => admitted,
                    Err(error) => return Exit::Fail(error),
                };
                match queue.shutdown_now(mode) {
                    Ok(exit) => exit.map_error(|error| (callbacks.value().2)(PreferenceError::Queue(error))),
                    Err(error) => Exit::Fail((callbacks.value().2)(PreferenceError::Memory(error))),
                }
            }
        },
    }
}

/// Offer one owned job through prepared queue storage and preserve its refusal or cleanup outcome.
fn prepared_offer<U, W, R>(
    storage: &EffectConstruction<R, PreferenceError<W>>,
    execution: &effect::PreparedScopedExecution<PreferenceError<W>>,
    queue: PreparedQueue<PreferenceJob<U>>,
    user: Arc<U>,
    culture: CultureId,
    deadline: Duration,
) -> Effect<PreferenceSubmission, PreferenceError<W>, R>
where
    U: Send + Sync + 'static,
    W: Send + 'static,
    R: HasClock + HasTaskSpawner + Send + Sync + 'static,
{
    let recover_storage = match storage.try_clone() {
        Ok(recover_storage) => recover_storage,
        Err(error) => return Effect::construction_refused(storage, error),
    };
    let submit = effect_future! {
        exit_with_context;
        storage: storage,
        body: move |_: Arc<R>, context| {
            let queue = queue.try_clone();
            let user = user.clone();
            let culture = culture.clone();
            async move {
                let queue = match queue {
                    Ok(queue) => queue,
                    Err(error) => return Exit::Fail(PreferenceError::Memory(error)),
                };
                let cancelled = match context.try_cancelled() {
                    Ok(cancelled) => cancelled,
                    Err(error) => return Exit::Fail(PreferenceError::Memory(error)),
                };
                let offer = match queue.reserve_native_offer() {
                    Ok(reservation) => reservation.start(move || PreferenceJob { user, culture }),
                    Err(MemoryError::NoSlot | MemoryError::Busy) => {
                        return Exit::Success(PreferenceSubmission::Busy);
                    }
                    Err(error) => return Exit::Fail(PreferenceError::Memory(error)),
                };
                let outcome = await_queue(cancelled, offer)
                    .await
                    .map_error(PreferenceError::Queue);
                match outcome.into_failure() {
                    Ok(()) => Exit::Success(PreferenceSubmission::Accepted),
                    Err(failure) => failure,
                }
            }
        },
    };
    effect_recover! {
        storage: storage,
        program: effect_timeout! {
            storage: storage,
            execution: execution,
            program: submit,
            duration: deadline,
            on_timeout: || PreferenceError::TimedOut,
        },
        recover: move |error| match error {
            PreferenceError::TimedOut => effect_sync! {
                storage: &recover_storage,
                body: || PreferenceSubmission::Busy,
            },
            error @ (PreferenceError::Writer(_)
            | PreferenceError::Queue(_)
            | PreferenceError::Admission(_)
            | PreferenceError::Definition(_)
            | PreferenceError::Memory(_)) => effect::effect_from_result! {
                once;
                storage: &recover_storage,
                result: Err(error),
            },
        },
    }
}
