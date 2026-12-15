//! Coalesced invalidation keys and query reruns.

use crate::pub_sub::{
    PubSub, PubSubError, PubSubOptions, PubSubShutdown, PublishReport, Subscription,
};
use crate::{Effect, KeyDomain, ResourceValue, Scope, Semaphore, SemaphoreError, StableKey};
use crate::{
    effect, effect_map, effect_map_error, effect_resource, effect_scope_acquire, effect_sync,
    effect_try_sync,
};
use std::collections::{BTreeMap, BTreeSet};
use std::num::NonZeroU64;
use std::sync::{Arc, Mutex};

/// A stable namespace/domain key, not a process hash or source-location name.
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct InvalidationKey(
    /** Reference-counted canonical identity bytes, shared when a key is copied. */ Arc<[u8]>,
);

impl InvalidationKey {
    #[must_use]
    /// Wrap a typed stable key while preserving its identity bytes.
    ///
    /// # Type parameters
    /// - `D`: Identity-domain type. Bounds: `KeyDomain`.
    ///
    /// # Parameters
    /// - `key` (`StableKey<D>`): Stable key used to locate or identify the selected value.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn from_stable<D: KeyDomain>(key: StableKey<D>) -> Self {
        Self(key.into_bytes())
    }

    #[must_use]
    /// Borrow the stable encoded bytes without transferring ownership.
    ///
    /// # Returns
    /// Type: `&[u8]`.
    pub fn as_bytes(&self) -> &[u8] {
        &self.0
    }
}

/// Immutable sorted key snapshot retaining its caller-funded physical buffer.
pub struct InvalidationKeys {
    /// Owner of the backing storage for the sorted slice.
    storage: KeyStorage,
}
/// Backing ownership for an immutable snapshot.
enum KeyStorage {
    /// Retains an already shared key slice.
    Ordinary(/** Shared owner of the complete slice. */ Arc<[InvalidationKey]>),
    /// Retains the buffer checked out of the caller's pool.
    Regional(
        /** Shared regional slot emptied by the last snapshot owner before checkout reuse. */
        Option<
            crate::memory::SharedSlot<
                'static,
                crate::memory::FixedVector<'static, InvalidationKey>,
            >,
        >,
    ),
}
impl From<Arc<[InvalidationKey]>> for InvalidationKeys {
    /// Wraps an existing shared slice without copying its keys.
    fn from(value: Arc<[InvalidationKey]>) -> Self {
        Self {
            storage: KeyStorage::Ordinary(value),
        }
    }
}
impl InvalidationKeys {
    #[must_use]
    /// Retain a caller-provided normalized key buffer as an immutable regional snapshot.
    pub fn from_region(
        value: crate::memory::SlotLease<
            'static,
            crate::memory::FixedVector<'static, InvalidationKey>,
        >,
    ) -> Self {
        Self {
            storage: KeyStorage::Regional(Some(value.share())),
        }
    }
    /// Normalize owned keys into a caller-provisioned reusable snapshot buffer.
    /// A failed or panicking input iterator returns cleared storage to its pool.
    ///
    /// # Errors
    ///
    /// Returns `NoSlot` if distinct keys exceed the supplied buffer capacity,
    /// or `Closed` if its affine scratch owner is unavailable. Partial scratch
    /// contents are cleared on drop.
    pub fn from_iter_in<I: IntoIterator<Item = InvalidationKey>>(
        keys: I,
        buffer: crate::memory::SlotLease<
            'static,
            crate::memory::FixedVector<'static, InvalidationKey>,
        >,
    ) -> Result<Self, crate::memory::MemoryError> {
        let mut buffer = KeyScratch(Some(buffer));
        {
            let values = buffer
                .0
                .as_deref_mut()
                .ok_or(crate::memory::MemoryError::Closed)?;
            for key in keys {
                if let Err(index) = values.as_slice().binary_search(&key) {
                    values
                        .push(key)
                        .map_err(|_| crate::memory::MemoryError::NoSlot)?;
                    if let Some(tail) = values.as_mut_slice().get_mut(index..)
                        && tail.len() > 1
                    {
                        tail.rotate_right(1);
                    }
                }
            }
        }
        Ok(Self::from_region(
            buffer.0.take().ok_or(crate::memory::MemoryError::Closed)?,
        ))
    }
    ///
    /// # Errors
    ///
    /// Returns a memory refusal if any retained ownership handle cannot be copied.
    /// The original owner and its stored state remain unchanged.
    pub fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            storage: match &self.storage {
                KeyStorage::Ordinary(value) => KeyStorage::Ordinary(Arc::clone(value)),
                KeyStorage::Regional(value) => KeyStorage::Regional(Some(
                    value
                        .as_ref()
                        .ok_or(crate::memory::MemoryError::Closed)?
                        .try_clone()?,
                )),
            },
        })
    }
}
impl std::ops::Deref for InvalidationKeys {
    /// Ordered key sequence exposed by the snapshot.
    type Target = [InvalidationKey];
    /// Borrows the contents without transferring the storage owner.
    fn deref(&self) -> &[InvalidationKey] {
        match &self.storage {
            KeyStorage::Ordinary(values) => values,
            KeyStorage::Regional(Some(values)) => values.as_slice(),
            KeyStorage::Regional(None) => &[],
        }
    }
}
impl AsRef<[InvalidationKey]> for InvalidationKeys {
    /// Borrows the normalized keys as a slice.
    fn as_ref(&self) -> &[InvalidationKey] {
        self
    }
}
impl Drop for InvalidationKeys {
    /// Clears a regional buffer only when releasing its last shared handle.
    fn drop(&mut self) {
        if let KeyStorage::Regional(value) = &mut self.storage
            && let Some(mut value) = value.take().and_then(crate::memory::SharedSlot::into_last)
        {
            value.clear();
        }
    }
}

/// A set of stable keys published together to mark dependent state stale.
pub struct InvalidationBatch {
    /// The revision assigned to this publication.
    pub revision: NonZeroU64,
    /// Distinct sorted keys whose dependent values must be resnapshotted.
    pub keys: InvalidationKeys,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
/// A capacity or publication failure while sending invalidations.
pub enum InvalidationError {
    /// The publication channel rejected or failed the operation. Retains the `PubSubError` detail.
    PubSub(
        /** Failure reported by the publication hub, including selected-storage errors. */
        PubSubError,
    ),
    /// The provider rejected work before accepting ownership. Retains the `SemaphoreError` detail.
    Admission(/** Failure to acquire the write-order permit. */ SemaphoreError),
    /// No further revision can be allocated without exceeding its range.
    RevisionExhausted,
    /// An owned input was already consumed.
    InputConsumed,
}

/// Stores the most recently committed revision for every known key.
enum RevisionIndex {
    /// Uses a tree index that can grow with the number of keys.
    Ordinary(/** Ordered key-to-revision map. */ BTreeMap<InvalidationKey, NonZeroU64>),
    /// Stores the index in a caller-funded bounded vector.
    Regional(
        /** Exclusive lease on the vector returned when the registry state is dropped. */
        crate::memory::SlotLease<
            'static,
            crate::memory::FixedVector<'static, (InvalidationKey, NonZeroU64)>,
        >,
    ),
}
impl RevisionIndex {
    /// Finds the committed revision for a previously published key.
    fn get(&self, key: &InvalidationKey) -> Option<&NonZeroU64> {
        match self {
            Self::Ordinary(values) => values.get(key),
            Self::Regional(values) => values
                .as_slice()
                .binary_search_by(|(candidate, _)| candidate.cmp(key))
                .ok()
                .and_then(|index| values.as_slice().get(index))
                .map(|(_, value)| value),
        }
    }
    /// Borrows a known key's revision mutably for an in-place update.
    fn get_mut(&mut self, key: &InvalidationKey) -> Option<&mut NonZeroU64> {
        match self {
            Self::Ordinary(values) => values.get_mut(key),
            Self::Regional(values) => {
                let slice = values.as_mut_slice();
                let index = slice
                    .binary_search_by(|(candidate, _)| candidate.cmp(key))
                    .ok()?;
                slice.get_mut(index).map(|(_, value)| value)
            }
        }
    }
    /// Records a revision after the caller has admitted any new regional key.
    fn insert(&mut self, key: InvalidationKey, revision: NonZeroU64) {
        match self {
            Self::Ordinary(values) => {
                values.insert(key, revision);
            }
            Self::Regional(values) => match values
                .as_slice()
                .binary_search_by(|(candidate, _)| candidate.cmp(&key))
            {
                Ok(index) => {
                    if let Some((_, value)) = values.as_mut_slice().get_mut(index) {
                        *value = revision;
                    }
                }
                Err(index) => {
                    values.push_reserved((key, revision));
                    if let Some(tail) = values.as_mut_slice().get_mut(index..)
                        && tail.len() > 1
                    {
                        tail.rotate_right(1);
                    }
                }
            },
        }
    }
    /// Checks that all new distinct keys fit in the remaining index capacity.
    fn accepts(&self, keys: &[InvalidationKey]) -> bool {
        match self {
            Self::Ordinary(_) => true,
            Self::Regional(values) => {
                keys.iter().filter(|key| self.get(key).is_none()).count()
                    <= values.capacity().saturating_sub(values.len())
            }
        }
    }
}
impl Drop for RevisionIndex {
    /// Clears a leased index before returning it to its pool.
    fn drop(&mut self) {
        if let Self::Regional(values) = self {
            values.clear();
        }
    }
}
/// Shared owner of the lock that protects the next revision and key index.
enum RegistryOwner {
    /// Retains an ordinarily allocated state lock.
    Ordinary(/** Shared mutex that guards the registry state. */ Arc<Mutex<RegistryState>>),
    /// Retains a state lock in preallocated shared storage.
    Regional(
        /** Shared frame holding the registry metadata lock. */
        crate::memory::SharedFrameValue<crate::internal::destruction::MetadataLock<RegistryState>>,
    ),
}
/// Keeps the state lock held while an index snapshot or update is in progress.
enum RegistryGuard<'a> {
    /// Holds the ordinary state mutex until dropped.
    Ordinary(
        /** Mutex guard for accessing the registry state. */
        std::sync::MutexGuard<'a, RegistryState>,
    ),
    /// Holds the regional metadata lock until dropped.
    Regional(
        /** Metadata guard for accessing the registry state. */
        crate::internal::destruction::MetadataGuard<'a, RegistryState>,
    ),
}
impl RegistryOwner {
    /// Acquires another state owner through the selected ownership mechanism.
    fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        match self {
            Self::Ordinary(value) => Ok(Self::Ordinary(Arc::clone(value))),
            Self::Regional(value) => value.try_clone().map(Self::Regional),
        }
    }
    /// Acquires the state lock while preserving a poisoned ordinary guard for recovery.
    fn lock(&self) -> std::sync::LockResult<RegistryGuard<'_>> {
        match self {
            Self::Ordinary(value) => value.lock().map(RegistryGuard::Ordinary).map_err(|error| {
                std::sync::PoisonError::new(RegistryGuard::Ordinary(error.into_inner()))
            }),
            Self::Regional(value) => Ok(RegistryGuard::Regional(value.value().lock())),
        }
    }
}
impl std::ops::Deref for RegistryGuard<'_> {
    /// Registry metadata and the protected key index.
    type Target = RegistryState;
    /// Borrows the registry state for a revision lookup.
    fn deref(&self) -> &RegistryState {
        match self {
            Self::Ordinary(value) => value,
            Self::Regional(value) => value,
        }
    }
}
impl std::ops::DerefMut for RegistryGuard<'_> {
    /// Permits updates while keeping the registry state locked.
    fn deref_mut(&mut self) -> &mut RegistryState {
        match self {
            Self::Ordinary(value) => value,
            Self::Regional(value) => value,
        }
    }
}

#[derive(Clone, Copy, Debug)]
/// Physical bounds for invalidation registries, batches, ordering, and publications.
pub struct InvalidationMemoryCapacity {
    /// Maximum separately constructed invalidation registry instances.
    pub instances: usize,
    /// Maximum versioned keys tracked in each registry index.
    pub keys: usize,
    /// Maximum distinct keys retained in each invalidation batch.
    pub keys_per_batch: usize,
    /// Number of simultaneously retained invalidation batch buffers.
    pub batches: usize,
    /// Number of pending write-key buffers admitted by the registry.
    pub pending_writes: usize,
    /// Waiter capacity for serializing invalidation write ordering.
    pub order_waiters: usize,
    /// Prepared hub capacity used to broadcast invalidation batches.
    pub hub: crate::PubSubMemoryCapacity,
    /// Prepared publication workspace for batch delivery.
    pub publications: crate::PubSubPublicationCapacity,
    /// Prepared shutdown workspace for the underlying publication hub.
    pub shutdown: crate::PubSubShutdownCapacity,
}
/// Prepared registry storage for key versions, ordered writes, and invalidation broadcasts.
pub struct InvalidationMemory {
    /// Factory for publisher and subscriber state for each admitted instance.
    hubs: crate::pub_sub::PubSubConstruction<InvalidationBatch>,
    /// Frames for the shared registry metadata locks.
    states: crate::memory::FramePool<'static>,
    /// One bounded key revision index per simultaneously admitted registry.
    indices: crate::memory::SlotPool<
        'static,
        crate::memory::FixedVector<'static, (InvalidationKey, NonZeroU64)>,
    >,
    /// Reusable ring buffers for all prepared hub subscriptions.
    buffers: crate::memory::SlotPool<
        'static,
        crate::memory::FixedVector<'static, crate::PubSubValue<InvalidationBatch>>,
    >,
    /// Workspace reserved for hub writes.
    publications: crate::pub_sub::PubSubPublicationMemory<InvalidationBatch>,
    /// Workspace reserved for hub shutdown.
    shutdown: crate::pub_sub::PubSubShutdownMemory<InvalidationBatch>,
    /// Buffers retained by committed batches until their last owner drops.
    batches: crate::memory::SlotPool<'static, crate::memory::FixedVector<'static, InvalidationKey>>,
    /// Scratch buffers for newly seen keys staged before publication commits.
    pending: crate::memory::SlotPool<'static, crate::memory::FixedVector<'static, InvalidationKey>>,
    /// Storage for the one-permit write semaphore and its waiters.
    order: crate::SemaphoreMemory,
    /// Frames used to construct operations and hold publication commit markers.
    recipes: crate::memory::FramePool<'static>,
    /// Storage selected for scoped subscription cleanup.
    cleanup: crate::PreparedCleanupConfig<InvalidationError>,
}
/// Handles to prepared storage bound to a particular registry and its hub.
struct InvalidationOperations {
    /// Pool from which operation recipes and shared commit markers are constructed.
    recipes: crate::memory::FramePool<'static>,
    /// Hub-bound storage for subscriber buffers.
    subscriptions: crate::PubSubSubscriptionStorage<InvalidationBatch>,
    /// Hub-bound workspace for prepared publication.
    publications: crate::PubSubPublicationStorage<InvalidationBatch>,
    /// Hub-bound workspace for prepared shutdown.
    shutdown: crate::PubSubShutdownStorage<InvalidationBatch>,
    /// Pool for the key vector retained by a published batch.
    batches: crate::memory::SlotPool<'static, crate::memory::FixedVector<'static, InvalidationKey>>,
    /// Pool for keys pending insertion into the revision index.
    pending: crate::memory::SlotPool<'static, crate::memory::FixedVector<'static, InvalidationKey>>,
    /// Cleanup capacity used to close scoped subscriptions.
    cleanup: crate::PreparedCleanupConfig<InvalidationError>,
}
/// Preserves a storage refusal inside the registry's publication error.
const fn memory_error(error: crate::memory::MemoryError) -> InvalidationError {
    InvalidationError::PubSub(PubSubError::Memory(error))
}
impl InvalidationOperations {
    /// Retains a handle to each bound operation pool, propagating retention refusal.
    fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            recipes: self.recipes.try_clone()?,
            subscriptions: self.subscriptions.try_clone()?,
            publications: self.publications.try_clone()?,
            shutdown: self.shutdown.try_clone()?,
            batches: self.batches.try_clone()?,
            pending: self.pending.try_clone()?,
            cleanup: self.cleanup.try_clone()?,
        })
    }
    /// Builds recipe construction authority that maps capacity refusal into a registry error.
    fn construction<R>(
        &self,
    ) -> Result<crate::EffectConstruction<R, InvalidationError>, crate::memory::MemoryError> {
        crate::effect! {construction;pool:&self.recipes,on_capacity:memory_error,}
    }
    /// Builds recipe construction authority that preserves the hub's publication error type.
    fn publication<R>(
        &self,
    ) -> Result<crate::EffectConstruction<R, PubSubError>, crate::memory::MemoryError> {
        crate::effect! {construction;pool:&self.recipes,on_capacity:PubSubError::Memory,}
    }
}
impl InvalidationMemory {
    /// Checked regional storage demand for `InvalidationMemory::prepare`, excluding allocator
    /// headers, alignment padding, and caller-supplied recipe/cleanup pools.
    ///
    /// # Errors
    /// Returns an invalidation error if options are invalid or any pool layout overflows.
    pub fn storage_bytes(
        options: PubSubOptions,
        limits: InvalidationMemoryCapacity,
    ) -> Result<crate::memory::Bytes, InvalidationError> {
        let subscribers = limits
            .instances
            .checked_mul(limits.hub.subscriptions)
            .ok_or_else(|| memory_error(crate::memory::MemoryError::ArithmeticOverflow))?;
        let hubs = crate::pub_sub::PubSubConstruction::<InvalidationBatch>::storage_bytes(
            options,
            limits.hub,
            limits.instances,
        )
        .map_err(InvalidationError::PubSub)?;
        let rest = (|| -> Result<crate::memory::Bytes, crate::memory::MemoryError> {
            crate::memory::FramePool::storage_bytes(
                limits.instances,
                std::alloc::Layout::new::<
                    crate::internal::destruction::MetadataLock<RegistryState>,
                >(),
            )?
            .checked_add(
                crate::memory::SlotPool::<
                    crate::memory::FixedVector<'static, (InvalidationKey, NonZeroU64)>,
                >::storage_bytes(limits.instances)?,
            )?
            .checked_add(
                crate::memory::FixedVector::<'_, (InvalidationKey, NonZeroU64)>::storage_bytes(
                    limits.keys,
                )?
                .checked_mul(limits.instances)?,
            )?
            .checked_add(
                crate::memory::SlotPool::<
                    crate::memory::FixedVector<'static, crate::PubSubValue<InvalidationBatch>>,
                >::storage_bytes(subscribers)?,
            )?
            .checked_add(
                crate::memory::FixedVector::<'_, crate::PubSubValue<InvalidationBatch>>::storage_bytes(
                    options.capacity.get(),
                )?
                .checked_mul(subscribers)?,
            )?
            .checked_add(
                crate::pub_sub::PubSubPublicationMemory::<InvalidationBatch>::storage_bytes(
                    limits.publications,
                )?,
            )?
            .checked_add(
                crate::pub_sub::PubSubShutdownMemory::<InvalidationBatch>::storage_bytes(
                    limits.shutdown,
                )?,
            )?
            .checked_add(
                crate::memory::SlotPool::<crate::memory::FixedVector<'static, InvalidationKey>>::storage_bytes(
                    limits.batches,
                )?,
            )?
            .checked_add(
                crate::memory::FixedVector::<'_, InvalidationKey>::storage_bytes(
                    limits.keys_per_batch,
                )?
                .checked_mul(limits.batches)?,
            )?
            .checked_add(
                crate::memory::SlotPool::<crate::memory::FixedVector<'static, InvalidationKey>>::storage_bytes(
                    limits.pending_writes,
                )?,
            )?
            .checked_add(
                crate::memory::FixedVector::<'_, InvalidationKey>::storage_bytes(
                    limits.keys_per_batch,
                )?
                .checked_mul(limits.pending_writes)?,
            )?
            .checked_add(crate::SemaphoreMemory::storage_bytes(
                limits.instances,
                limits.order_waiters,
            )?)
        })()
        .map_err(memory_error)?;
        hubs.checked_add(rest).map_err(memory_error)
    }
    ///
    /// # Errors
    ///
    /// Propagates mapped layout, arithmetic, selected-region allocation and
    /// publication/subscription/cleanup storage preparation failures.
    pub fn prepare(
        memory: &crate::memory::PreparedMemory<'static>,
        region: crate::memory::RegionId,
        options: PubSubOptions,
        limits: InvalidationMemoryCapacity,
        recipes: &crate::memory::FramePool<'static>,
        cleanup: &crate::PreparedCleanupConfig<InvalidationError>,
    ) -> Result<Self, InvalidationError> {
        let subscribers = limits
            .instances
            .checked_mul(limits.hub.subscriptions)
            .ok_or_else(|| memory_error(crate::memory::MemoryError::ArithmeticOverflow))?;
        Ok(Self {
            hubs: crate::pub_sub::PubSubConstruction::prepare(
                memory,
                region,
                options,
                limits.hub,
                limits.instances,
            )
            .map_err(InvalidationError::PubSub)?,
            states: memory
                .frames(
                    region,
                    limits.instances,
                    std::alloc::Layout::new::<
                        crate::internal::destruction::MetadataLock<RegistryState>,
                    >(),
                )
                .map_err(memory_error)?,
            indices: memory
                .slots(region, limits.instances, |_| {
                    crate::memory::FixedVector::prepare(memory.allocator(region)?, limits.keys)
                })
                .map_err(memory_error)?,
            buffers: memory
                .slots(region, subscribers, |_| {
                    crate::memory::FixedVector::prepare(
                        memory.allocator(region)?,
                        options.capacity.get(),
                    )
                })
                .map_err(memory_error)?,
            publications: crate::pub_sub::PubSubPublicationMemory::prepare(
                memory,
                region,
                limits.publications,
            )
            .map_err(memory_error)?,
            shutdown: crate::pub_sub::PubSubShutdownMemory::prepare(
                memory,
                region,
                limits.shutdown,
            )
            .map_err(memory_error)?,
            batches: memory
                .slots(region, limits.batches, |_| {
                    crate::memory::FixedVector::prepare(
                        memory.allocator(region)?,
                        limits.keys_per_batch,
                    )
                })
                .map_err(memory_error)?,
            pending: memory
                .slots(region, limits.pending_writes, |_| {
                    crate::memory::FixedVector::prepare(
                        memory.allocator(region)?,
                        limits.keys_per_batch,
                    )
                })
                .map_err(memory_error)?,
            order: crate::SemaphoreMemory::prepare(
                memory,
                region,
                std::num::NonZeroUsize::MIN,
                limits.order_waiters,
                limits.instances,
                recipes,
            )
            .map_err(InvalidationError::Admission)?,
            recipes: recipes.try_clone().map_err(memory_error)?,
            cleanup: cleanup.try_clone().map_err(memory_error)?,
        })
    }
    ///
    /// # Errors
    ///
    /// Returns a memory refusal if any retained ownership handle cannot be copied.
    /// The original owner and its stored state remain unchanged.
    pub fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            hubs: self.hubs.try_clone()?,
            states: self.states.try_clone()?,
            indices: self.indices.try_clone()?,
            buffers: self.buffers.try_clone()?,
            publications: self.publications.try_clone()?,
            shutdown: self.shutdown.try_clone()?,
            batches: self.batches.try_clone()?,
            pending: self.pending.try_clone()?,
            order: self.order.try_clone()?,
            recipes: self.recipes.try_clone()?,
            cleanup: self.cleanup.try_clone()?,
        })
    }
}
/// Owns a checked-out vector while a key snapshot is populated.
struct KeyScratch(
    /** Exclusive scratch lease taken when ownership passes to an immutable snapshot. */
    Option<
        crate::memory::SlotLease<'static, crate::memory::FixedVector<'static, InvalidationKey>>,
    >,
);
impl KeyScratch {
    /// Borrows keys that have already been staged in the scratch slot.
    fn values(
        &self,
    ) -> Result<&crate::memory::FixedVector<'static, InvalidationKey>, InvalidationError> {
        self.0
            .as_deref()
            .ok_or_else(|| memory_error(crate::memory::MemoryError::Closed))
    }
    /// Borrows the scratch buffer for staging, sorting, or draining keys.
    fn values_mut(
        &mut self,
    ) -> Result<&mut crate::memory::FixedVector<'static, InvalidationKey>, InvalidationError> {
        self.0
            .as_deref_mut()
            .ok_or_else(|| memory_error(crate::memory::MemoryError::Closed))
    }
    /// Transfers the populated slot to an immutable shared snapshot.
    fn into_keys(mut self) -> Result<InvalidationKeys, InvalidationError> {
        Ok(InvalidationKeys::from_region(self.0.take().ok_or_else(
            || memory_error(crate::memory::MemoryError::Closed),
        )?))
    }
}
impl Drop for KeyScratch {
    /// Clears keys on early return or unwind before releasing the scratch slot.
    fn drop(&mut self) {
        if let Some(values) = self.0.as_mut() {
            values.clear();
        }
    }
}

/// Typed registry state used by reactivity invalidation.
struct RegistryState {
    /// Revision available for the next write, or `None` after revision exhaustion.
    next_revision: Option<NonZeroU64>,
    /// Most recent committed publication for each known key.
    per_key: RevisionIndex,
}

/// A registry's history, publication order and batching are local to this instance.
///
/// Bounded subscribers choose overload behavior through `PubSubOptions`; a lag report requires
/// a query to resnapshot its dependencies.
pub struct InvalidationRegistry {
    /// Delivers committed batches to registered subscribers.
    hub: PubSub<InvalidationBatch>,
    /// Serializes admission and publication of writes through one permit.
    order: Semaphore,
    /// Shared owner of the protected revision history.
    state: RegistryOwner,
    /// Selected operation storage used by the regional registry.
    memory: Option<InvalidationOperations>,
}

impl InvalidationRegistry {
    ///
    /// # Errors
    ///
    /// Returns a memory refusal if any retained ownership handle cannot be copied.
    /// The original owner and its stored state remain unchanged.
    pub fn try_clone(&self) -> Result<Self, crate::memory::MemoryError> {
        Ok(Self {
            hub: self.hub.try_clone()?,
            order: self.order.try_clone()?,
            state: self.state.try_clone()?,
            memory: self
                .memory
                .as_ref()
                .map(InvalidationOperations::try_clone)
                .transpose()?,
        })
    }
}

impl InvalidationRegistry {
    ///
    /// # Errors
    ///
    /// Propagates mapped state/key-buffer checkout, hub, ordering permit or
    /// selected storage-retention refusal before returning the registry.
    pub fn new_with_memory(storage: &InvalidationMemory) -> Result<Self, InvalidationError> {
        let frame = storage
            .states
            .reserve::<crate::internal::destruction::MetadataLock<RegistryState>>()
            .map_err(memory_error)?;
        let index = storage.indices.checkout().map_err(memory_error)?;
        let hub = storage
            .hubs
            .create(None, false)
            .map_err(InvalidationError::PubSub)?;
        let order =
            Semaphore::new_with_memory(1, &storage.order).map_err(InvalidationError::Admission)?;
        let operations = InvalidationOperations {
            recipes: storage.recipes.try_clone().map_err(memory_error)?,
            subscriptions: hub
                .bind_subscriptions(&storage.buffers)
                .map_err(memory_error)?,
            publications: storage.publications.bind(&hub).map_err(memory_error)?,
            shutdown: storage.shutdown.bind(&hub).map_err(memory_error)?,
            batches: storage.batches.try_clone().map_err(memory_error)?,
            pending: storage.pending.try_clone().map_err(memory_error)?,
            cleanup: storage.cleanup.try_clone().map_err(memory_error)?,
        };
        let state = RegistryOwner::Regional(frame.initialize_shared(
            crate::internal::destruction::MetadataLock::new(RegistryState {
                next_revision: Some(NonZeroU64::MIN),
                per_key: RevisionIndex::Regional(index),
            }),
        ));
        Ok(Self {
            hub,
            order,
            state,
            memory: Some(operations),
        })
    }
    /// Reports whether the registry uses region-backed invalidation operations.
    pub(crate) const fn has_stored_invalidation(&self) -> bool {
        self.memory.is_some()
    }

    /// Publish the supplied normalized key snapshot through the invalidation registry.
    pub fn invalidate_keys<R, I>(
        &self,
        keys: I,
    ) -> Effect<Option<PublishReport>, InvalidationError, R>
    where
        R: Send + Sync + 'static,
        I: IntoIterator<Item = InvalidationKey> + Send + 'static,
        I::IntoIter: Send + 'static,
    {
        let Some(memory) = &self.memory else {
            return self.invalidate_native(keys.into_iter().collect());
        };
        let storage = match memory.construction() {
            Ok(storage) => storage,
            Err(error) => return Effect::capacity_refused(error, memory_error),
        };
        let registry = match self.try_clone() {
            Ok(registry) => registry,
            Err(error) => return Effect::construction_refused(&storage, error),
        };
        let keys = crate::internal::destruction::MetadataLock::new(Some(keys.into_iter()));
        crate::effect_future! {exit_with_context;storage:&storage,body:move |environment,native| {
            let admitted=(|| {
                let registry=registry.try_clone().map_err(memory_error)?;
                let memory=registry.memory.as_ref().ok_or_else(||memory_error(crate::memory::MemoryError::MissingRuntimeStorage))?;
                let mut batch=KeyScratch(Some(memory.batches.checkout().map_err(memory_error)?));
                let pending=KeyScratch(Some(memory.pending.checkout().map_err(memory_error)?));
                let keys=keys.lock().take().ok_or(InvalidationError::InputConsumed)?;
                for key in keys {
                    let values=batch.values_mut()?;
                    if let Err(index) = values.as_slice().binary_search(&key) {
                        values.push(key).map_err(|_|memory_error(crate::memory::MemoryError::NoSlot))?;
                        if let Some(tail) = values.as_mut_slice().get_mut(index..) && tail.len() > 1 {
                            tail.rotate_right(1);
                        }
                    }
                }
                Ok::<_,InvalidationError>((registry,batch,pending))
            })();
            async move {
                let (registry,batch,mut pending)=match admitted {Ok(admitted)=>admitted,Err(error)=>return crate::Exit::Fail(error)};
                match batch.values(){Ok(values) if values.is_empty()=>return crate::Exit::Success(None),Ok(_)=>(),Err(error)=>return crate::Exit::Fail(error)}
                let permit=match native.run(crate::effect_permit! {acquire;semaphore: &registry.order,count: std::num::NonZeroUsize::MIN,},environment.clone()).await.into_failure::<Option<PublishReport>>() {Ok(permit)=>permit,Err(failure)=>return failure.map_error(InvalidationError::Admission)};
                let planned=(|| {
                    let memory=registry.memory.as_ref().ok_or_else(||memory_error(crate::memory::MemoryError::MissingRuntimeStorage))?;
                    let publication=memory.publication().map_err(memory_error)?;
                    let values=batch.values()?;
                    let state=registry.state.try_clone().map_err(memory_error)?;
                    let revision={
                        let state=registry.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
                        let revision=state.next_revision.ok_or(InvalidationError::RevisionExhausted)?;
                        if !state.per_key.accepts(values.as_slice()){return Err(memory_error(crate::memory::MemoryError::NoSlot));}
                        for key in values.as_slice() {if state.per_key.get(key).is_none(){pending.values_mut()?.push(key.clone()).map_err(|_|memory_error(crate::memory::MemoryError::NoSlot))?;}}
                        revision
                    };
                    let committed=memory.recipes.reserve::<std::sync::atomic::AtomicBool>().map_err(memory_error)?.initialize_shared(std::sync::atomic::AtomicBool::new(false));
                    let accepted=committed.try_clone().map_err(memory_error)?;
                    let pending=crate::internal::destruction::MetadataLock::new(pending);
                    let value=InvalidationBatch {revision,keys:batch.into_keys()?};
                    let program=registry.hub.publish_with_guard_storage(&publication,&memory.publications,value,move |batch| {
                        let mut state=state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
                        let mut pending_guard=pending.lock();
                        let Ok(pending)=pending_guard.values_mut() else {return false;};
                        if state.next_revision!=Some(batch.revision)||!state.per_key.accepts(batch.keys.as_ref()) {return false;}
                        let required=batch.keys.iter().filter(|key|state.per_key.get(key).is_none()).count();
                        if pending.len()!=required{return false;}
                        for key in batch.keys.iter() {if let Some(value)=state.per_key.get_mut(key){*value=batch.revision;}}
                        while let Some(key)=pending.pop(){state.per_key.insert(key,batch.revision);}
                        state.next_revision=batch.revision.get().checked_add(1).and_then(NonZeroU64::new);
                        accepted.value().store(true,std::sync::atomic::Ordering::Release);
                        drop(pending_guard);
                        drop(state);
                        true
                    });
                    Ok::<_,InvalidationError>((program,committed))
                })();
                let (program,committed)=match planned {Ok(planned)=>planned,Err(error)=>return crate::Exit::Fail(error)};
                let outcome=native.run(program,environment).await.map_error(InvalidationError::PubSub);
                drop(permit);
                match outcome {
                    crate::Exit::Success(report) if committed.value().load(std::sync::atomic::Ordering::Acquire)=>crate::Exit::Success(Some(report)),
                    crate::Exit::Success(_)=>crate::Exit::Fail(memory_error(crate::memory::MemoryError::UnsupportedRunContract)),
                    crate::Exit::Fail(error)=>crate::Exit::Fail(error),
                    crate::Exit::Die(defect)=>crate::Exit::Die(defect),
                    crate::Exit::Interrupted=>crate::Exit::Interrupted,
                    crate::Exit::FinalizationFailed(details)=>crate::Exit::FinalizationFailed(details),
                }
            }
        // This selected branch composes only regional::acquire and
        // PubSub::publish_candidate_with_storage, both proven zero-tail leaves.
        // The private ordering permit returns synchronously; no scope or
        // resource finalizer is introduced by this composition.
        },}.with_cleanup_bound(Some(0))
    }

    /// Construct a `InvalidationRegistry` from its required inputs and explicit policies.
    ///
    /// # Parameters
    /// - `options` (`PubSubOptions`): Caller-selected bounds and behavior for this operation.
    ///
    /// # Returns
    /// Type: `Result<Self, InvalidationError>`.
    ///
    /// # Errors
    ///
    /// Propagates pub/sub construction errors. No invalidation is published.
    pub fn new(options: PubSubOptions) -> Result<Self, InvalidationError> {
        Ok(Self {
            hub: PubSub::new(options).map_err(InvalidationError::PubSub)?,
            order: Semaphore::full(std::num::NonZeroUsize::MIN),
            state: RegistryOwner::Ordinary(Arc::new(Mutex::new(RegistryState {
                next_revision: Some(NonZeroU64::MIN),
                per_key: RevisionIndex::Ordinary(BTreeMap::new()),
            }))),
            memory: None,
        })
    }

    /// Register an observer for future committed changes.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    ///
    /// # Returns
    /// Type: `Effect<Subscription<InvalidationBatch>, InvalidationError, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn subscribe<R: Send + Sync + 'static>(
        &self,
    ) -> Effect<Subscription<InvalidationBatch>, InvalidationError, R> {
        if let Some(memory) = &self.memory {
            let storage = match memory.construction() {
                Ok(storage) => storage,
                Err(error) => return Effect::capacity_refused(error, memory_error),
            };
            let publication = match memory.publication() {
                Ok(storage) => storage,
                Err(error) => return Effect::construction_refused(&storage, error),
            };
            return crate::effect_map_error! {storage:&storage,cleanup:&memory.cleanup,program:self.hub.subscribe_with_storage(&publication,&memory.subscriptions),map:InvalidationError::PubSub,};
        }
        effect_map_error! { program: self.hub.subscribe(), map: InvalidationError::PubSub, }
    }

    /// Register a subscriber owned by the supplied scope.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    ///
    /// # Parameters
    /// - `scope` (`&Scope<InvalidationError>`): Owner that joins child work and releases resources at close.
    ///
    /// # Returns
    /// Type: `Effect<ResourceValue<Subscription<InvalidationBatch>>, InvalidationError, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn subscribe_scoped<R: Send + Sync + 'static>(
        &self,
        scope: &Scope<InvalidationError>,
    ) -> Effect<ResourceValue<Subscription<InvalidationBatch>>, InvalidationError, R> {
        if let Some(memory) = &self.memory {
            let storage = match memory.construction() {
                Ok(storage) => storage,
                Err(error) => return Effect::capacity_refused(error, memory_error),
            };
            return crate::effect_scope_acquire! {future;storage:&storage,cleanup:&memory.cleanup,scope:scope,acquire:self.subscribe(),release:|subscription,_,_,_|{subscription.close_now();drop(subscription);std::future::ready(crate::Exit::Success(()))},};
        }
        effect_scope_acquire! {
        scope: scope, acquire: self.subscribe(), release: |subscription| {
                    crate::Release::sync(move || {
                        subscription.close_now();
                    })
                },
        }
    }

    /// An empty batch is a no-op and consumes no revision. Duplicate keys are
    /// normalized before one serialized publication.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    ///
    /// # Parameters
    /// - `keys` (`Vec<InvalidationKey>`): The keys supplied to this operation.
    ///
    /// # Returns
    /// Type: `Effect<Option<PublishReport>, InvalidationError, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn invalidate<R: Send + Sync + 'static>(
        &self,
        keys: Vec<InvalidationKey>,
    ) -> Effect<Option<PublishReport>, InvalidationError, R> {
        if self.memory.is_some() {
            return self.invalidate_keys(keys);
        }
        self.invalidate_native(keys)
    }
    /// Normalizes an owned key list and publishes it under the ordinary registry's ordering permit.
    fn invalidate_native<R: Send + Sync + 'static>(
        &self,
        keys: Vec<InvalidationKey>,
    ) -> Effect<Option<PublishReport>, InvalidationError, R> {
        let registry = match self.try_clone() {
            Ok(registry) => registry,
            Err(error) => {
                return crate::effect_fail! {error: InvalidationError::PubSub(PubSubError::Memory(error)),};
            }
        };
        let keys = Mutex::new(Some(keys));
        {
            let __dsl_program = effect_try_sync! {
            body: move || {
                let keys = keys
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
                    .take()
                    .ok_or(InvalidationError::InputConsumed)?;
                Ok(keys.into_iter().collect::<BTreeSet<_>>())
            }, on_error: std::convert::identity, };
            effect! {
                           let __dsl_program = __dsl_program.clone(); let registry = crate::effect_from_result! {once;result: registry.try_clone().map_err(|error| InvalidationError::PubSub(PubSubError::Memory(error))),}?; let keys = __dsl_program?; (move || {
                       if keys.is_empty() {
                           return effect_sync! { body: || None, };
                       }
                       let registry = match registry.try_clone() {
                           Ok(registry) => registry,
                           Err(error) => return crate::effect_fail! {error: InvalidationError::PubSub(PubSubError::Memory(error)),},
                       };
                       let keys = Mutex::new(Some(keys));
                       effect! {
            bind;
            program: effect_map_error! {
                program: crate::effect_permit! {acquire;semaphore: &registry.order,count: std::num::NonZeroUsize::MIN,}, map: InvalidationError::Admission, },
            body: move |permit| {
                               let keys = keys
                                   .lock()
                                   .unwrap_or_else(std::sync::PoisonError::into_inner)
                                   .take();
                               let Some(keys) = keys else {
                                   return crate::effect_from_result! { once; result: Err(InvalidationError::InputConsumed), };
                               };
                               let registry = match registry.try_clone() {
                           Ok(registry) => registry,
                           Err(error) => return crate::effect_fail! {error: InvalidationError::PubSub(PubSubError::Memory(error)),},
                       };
                               let revision = {
                                   let mut state = registry
                                       .state
                                       .lock()
                                       .unwrap_or_else(std::sync::PoisonError::into_inner);
                                   let revision = match state.next_revision {
                                       Some(revision) => {
                                           state.next_revision =
                                               revision.get().checked_add(1).and_then(NonZeroU64::new);
                                           Ok(revision)
                                       }
                                       None => Err(InvalidationError::RevisionExhausted),
                                   };
                                   drop(state);
                                   revision
                               };
                               let publication = match revision {
                                   Ok(revision) => {
                                       let keys: Arc<[InvalidationKey]> =
                                           Arc::from(keys.into_iter().collect::<Vec<_>>());
                                       let state = match registry.state.try_clone() {
                                           Ok(state)=>state,
                                           Err(error)=>return crate::effect_fail! {error: InvalidationError::PubSub(PubSubError::Memory(error)),},
                                       };
                                       effect_map! {
                                           program: effect_map_error! {
                                           program: registry
                                           .hub
                                           .publish_with_commit(
                                               InvalidationBatch { revision, keys: keys.into() },
                                               move |batch| {
                                                   let mut state = state
                                                       .lock()
                                                       .unwrap_or_else(std::sync::PoisonError::into_inner);
                                                   for key in batch.keys.iter() {
                                                       state.per_key.insert(key.clone(), batch.revision);
                                                   }
                                               },
                                           ), map: InvalidationError::PubSub, }, map: Some, }
                                   }
                                   Err(error) => crate::effect_from_result! { once; result: Err(error), },
                               };
                               { let __dsl_cleanup = effect_sync! { once; body: move || drop(permit), }; effect_resource! { acquire: effect_sync! { body: || (), }, release: move |(), _| __dsl_cleanup.clone(), body: move |_| publication.clone(), } }
                           },
            }
                   })()? }
        }
    }

    /// Snapshot a dependency set at one registry-state boundary. Query code
    /// uses this before and after evaluation to detect invalidation during a
    /// pending run, even if its subscription buffer reported lag.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    ///
    /// # Parameters
    /// - `keys` (`Arc<[InvalidationKey]>`): The keys supplied to this operation.
    ///
    /// # Returns
    /// Type: `Effect<Option<NonZeroU64>, InvalidationError, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn revision_of<R: Send + Sync + 'static>(
        &self,
        keys: impl Into<InvalidationKeys>,
    ) -> Effect<Option<NonZeroU64>, InvalidationError, R> {
        let keys = keys.into();
        let state = match self.state.try_clone() {
            Ok(state) => state,
            Err(error) => return Effect::capacity_refused(error, memory_error),
        };
        if let Some(memory) = &self.memory {
            let storage = match memory.construction() {
                Ok(storage) => storage,
                Err(error) => return Effect::capacity_refused(error, memory_error),
            };
            return crate::effect_sync! {storage:&storage,body:move || {let state=state.lock().unwrap_or_else(std::sync::PoisonError::into_inner);keys.iter().filter_map(|key|state.per_key.get(key).copied()).max()},};
        }
        effect_sync! {
            body: move || {
            let state = state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            keys.iter()
                .filter_map(|key| state.per_key.get(key).copied())
                .max()
        }, }
    }

    /// Stop accepting new work and describe the settlement of owned work.
    ///
    /// # Type parameters
    /// - `R`: Environment type. Bounds: `Send + Sync + 'static`.
    ///
    /// # Parameters
    /// - `mode` (`PubSubShutdown`): Selected behavior for this operation.
    ///
    /// # Returns
    /// Type: `Effect<bool, InvalidationError, R>`.
    /// Returns a lazy `Effect` with the declared success, error, and environment types.
    pub fn shutdown<R: Send + Sync + 'static>(
        &self,
        mode: PubSubShutdown,
    ) -> Effect<bool, InvalidationError, R> {
        if let Some(memory) = &self.memory {
            let storage = match memory.construction() {
                Ok(storage) => storage,
                Err(error) => return Effect::capacity_refused(error, memory_error),
            };
            let publication = match memory.publication() {
                Ok(storage) => storage,
                Err(error) => return Effect::construction_refused(&storage, error),
            };
            return crate::effect_map_error! {storage:&storage,cleanup:&memory.cleanup,program:self.hub.shutdown_with_storage(&publication,&memory.shutdown,mode),map:InvalidationError::PubSub,};
        }
        effect_map_error! { program: self.hub.shutdown(mode), map: InvalidationError::PubSub, }
    }
}

/// Type alias for invalidation subscription in reactivity invalidation.
pub type InvalidationSubscription = Subscription<InvalidationBatch>;
