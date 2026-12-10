//! Regional invalidation publication and revision tracking.

use super::InvalidationKey;
use crate::memory::{
    Bytes, FixedVector, MemoryError, PreparedMemory, RegionId, SharedSlot, SlotPool,
};
use crate::{
    CallbackOverflow, PreparedChunkPool, PreparedChunkValues, PreparedPanicPool, PreparedPubSub,
    PreparedPubSubCapacity, PreparedPubSubError, PreparedSubscription, PubSubOptions,
    PubSubOverflow, PubSubShutdown, PublishReport, ReplayPolicy,
};
use std::alloc::Layout;
use std::num::{NonZeroU64, NonZeroUsize};
use std::sync::{Mutex, MutexGuard, PoisonError};

/// Capacity and delivery policy for selected invalidation.
/// Lagging subscribers must resnapshot their dependencies.
#[derive(Clone, Copy, Debug)]
pub struct PreparedInvalidationCapacity {
    /// Distinct keys whose last committed revisions can be remembered.
    pub keys: NonZeroUsize,
    /// Distinct keys in a single publication after deduplication.
    pub keys_per_batch: NonZeroUsize,
    /// Maximum length of each stable identity retained from the caller.
    pub bytes_per_key: Bytes,
    /// Physical publication and subscriber capacity.
    pub delivery: PreparedPubSubCapacity,
    /// Per-subscriber logical queue length.
    pub buffer: NonZeroUsize,
    /// Queue policy on lag. Publication never waits while holding graph state.
    pub overflow: CallbackOverflow,
    /// Committed batches offered to new subscribers.
    pub replay: ReplayPolicy,
}

impl PreparedInvalidationCapacity {
    const fn options(self) -> PubSubOptions {
        PubSubOptions {
            capacity: self.buffer,
            overflow: match self.overflow {
                CallbackOverflow::DropNewest => PubSubOverflow::DropNewest,
                CallbackOverflow::DropOldest => PubSubOverflow::DropOldest,
            },
            replay: self.replay,
        }
    }

    fn batches(self) -> Result<NonZeroUsize, MemoryError> {
        NonZeroUsize::new(self.delivery.payloads).ok_or(MemoryError::InvalidLayout)
    }

    /// Region bytes for revision records, fanout and retained batches. Caller
    /// key pointees, panic storage and allocator overhead are separate.
    ///
    /// # Errors
    ///
    /// Returns layout/arithmetic, selected delivery-policy or pub/sub demand
    /// errors when the configured physical storage cannot be represented.
    pub fn storage_bytes(self) -> Result<Bytes, PreparedInvalidationError> {
        let revisions = Layout::array::<KeyRevision>(self.keys.get())
            .map_err(|_| MemoryError::InvalidLayout)?;
        let delivery = PreparedPubSub::<PreparedInvalidationBatch>::demand(
            self.options(),
            self.delivery,
            false,
        )?;
        Ok(SlotPool::<Mutex<RevisionState>>::storage_bytes(1)?
            .checked_add(Bytes::new(revisions.size()))?
            .checked_add(PreparedChunkPool::<InvalidationKey>::storage_bytes(
                self.batches()?,
                self.keys_per_batch,
            )?)?
            .checked_add(delivery.region_bytes)?)
    }
}

/// Refusal before graph mutation and invalidation publication.
#[derive(Debug)]
pub enum PreparedInvalidationError {
    /// Physical or configured identity capacity.
    Memory(MemoryError),
    /// Prepared delivery policy or lifecycle failure.
    Delivery(crate::PubSubError),
    /// All representable revision numbers have been used.
    RevisionExhausted,
}

impl From<MemoryError> for PreparedInvalidationError {
    fn from(error: MemoryError) -> Self {
        Self::Memory(error)
    }
}

impl From<PreparedPubSubError> for PreparedInvalidationError {
    fn from(error: PreparedPubSubError) -> Self {
        match error {
            PreparedPubSubError::Memory(error) => Self::Memory(error),
            PreparedPubSubError::Policy(error) => Self::Delivery(error),
        }
    }
}

/// One committed revision and its region-backed, deduplicated key list.
pub struct PreparedInvalidationBatch {
    /// Revision visible to dependency snapshots before subscribers wake.
    pub revision: NonZeroU64,
    keys: PreparedChunkValues<InvalidationKey>,
}

impl PreparedInvalidationBatch {
    /// Stable keys in sorted order. The delivery owner retains the batch slot.
    #[must_use]
    pub fn keys(&self) -> &[InvalidationKey] {
        self.keys.as_slice()
    }
}

struct KeyRevision {
    key: InvalidationKey,
    revision: NonZeroU64,
}

struct RevisionState {
    next: Option<NonZeroU64>,
    keys: FixedVector<'static, KeyRevision>,
}

/// Prepared invalidation hub and its bounded per-key committed revision index.
pub struct PreparedInvalidationRegistry {
    hub: PreparedPubSub<PreparedInvalidationBatch>,
    state: SharedSlot<'static, Mutex<RevisionState>>,
    batches: PreparedChunkPool<InvalidationKey>,
    bytes_per_key: Bytes,
}

impl PreparedInvalidationRegistry {
    /// Prepare physical revision, batch and delivery storage before sealing.
    ///
    /// # Errors
    ///
    /// Propagates selected-region layout, allocation, key/batch/delivery pool
    /// and retained panic-storage preparation failures.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: PreparedInvalidationCapacity,
        panics: &PreparedPanicPool,
    ) -> Result<Self, PreparedInvalidationError> {
        capacity.storage_bytes()?;
        let states = memory.slots(region, 1, |_| {
            Ok(Mutex::new(RevisionState {
                next: Some(NonZeroU64::MIN),
                keys: FixedVector::prepare(memory.allocator(region)?, capacity.keys.get())?,
            }))
        })?;
        let state = states.checkout()?.share();
        let batches = PreparedChunkPool::prepare(
            memory,
            region,
            capacity.batches()?,
            capacity.keys_per_batch,
        )?;
        let hub = PreparedPubSub::prepare(
            memory,
            region,
            capacity.options(),
            capacity.delivery,
            false,
            panics,
        )?;
        Ok(Self {
            hub,
            state,
            batches,
            bytes_per_key: capacity.bytes_per_key,
        })
    }

    /// Fallibly retain the same revision and delivery authority.
    ///
    /// # Errors
    ///
    /// Returns a memory refusal if any retained ownership handle cannot be copied.
    /// The original owner and its stored state remain unchanged.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            hub: self.hub.try_clone()?,
            state: self.state.try_clone()?,
            batches: self.batches.try_clone()?,
            bytes_per_key: self.bytes_per_key,
        })
    }

    /// Register for future changes and the configured replay.
    ///
    /// # Errors
    ///
    /// Returns the pub/sub subscription admission refusal, including a closed
    /// hub or exhausted selected subscription storage.
    pub fn subscribe(
        &self,
    ) -> Result<PreparedSubscription<PreparedInvalidationBatch>, PreparedInvalidationError> {
        Ok(self.hub.subscribe()?)
    }

    /// Snapshot the highest revision for these dependencies in one gate.
    #[must_use]
    pub fn revision_of(&self, keys: &[InvalidationKey]) -> Option<NonZeroU64> {
        let state = self.state.lock().unwrap_or_else(PoisonError::into_inner);
        let entries = state.keys.as_slice();
        let revision = keys
            .iter()
            .filter_map(|key| {
                entries
                    .binary_search_by(|entry| entry.key.cmp(key))
                    .ok()
                    .and_then(|index| entries.get(index))
                    .map(|entry| entry.revision)
            })
            .max();
        drop(state);
        revision
    }

    /// Publish one batch and update all of its remembered revisions together.
    /// An empty slice is a no-op and consumes no revision.
    ///
    /// # Errors
    ///
    /// Returns revision exhaustion, key-size/capacity or publication/delivery
    /// failure. Admission refusal precedes revision updates; a delivery failure
    /// after commit does not roll back the committed revision or keys.
    pub fn invalidate(
        &self,
        keys: &[InvalidationKey],
    ) -> Result<Option<PublishReport>, PreparedInvalidationError> {
        self.publish_guarded(keys.iter().cloned(), || {})
    }

    /// Stop accepting publications and settle existing deliveries.
    ///
    /// # Errors
    /// Returns `ConstructionUnbound` if the open hub has lost its preheld shutdown scratch.
    /// Concurrent or repeated shutdown returns `Ok(false)` once the hub is closed.
    pub fn shutdown_now(&self, mode: PubSubShutdown) -> Result<bool, MemoryError> {
        self.hub.shutdown_now(mode)
    }

    // Trusted callers preflight graph mutation and move its guard into commit.
    // The commit releases that guard before subscriber notification.
    pub(crate) fn publish_guarded(
        &self,
        keys: impl IntoIterator<Item = InvalidationKey>,
        commit: impl FnOnce(),
    ) -> Result<Option<PublishReport>, PreparedInvalidationError> {
        let mut keys = keys.into_iter();
        let Some(first) = keys.next() else {
            commit();
            return Ok(None);
        };
        let mut batch = self.batches.try_checkout()?;
        for key in std::iter::once(first).chain(keys) {
            let requested = Bytes::new(key.as_bytes().len());
            if requested > self.bytes_per_key {
                return Err(MemoryError::ValueTooLarge {
                    requested,
                    capacity: self.bytes_per_key,
                }
                .into());
            }
            if let Err(index) = batch.as_slice().binary_search(&key) {
                batch
                    .try_push(key)
                    .map_err(|_| MemoryError::CollectionReservationFailed)?;
                if let Some(tail) = batch.as_mut_slice().get_mut(index..)
                    && tail.len() > 1
                {
                    tail.rotate_right(1);
                }
            }
        }

        let publication = self.hub.admit_publication_mode(false)?;
        let (batch, commit) = revision_commit(
            batch,
            self.state.lock().unwrap_or_else(PoisonError::into_inner),
            commit,
        )?;
        let report = publication
            .publish_committed(batch, commit)
            .map_err(PreparedInvalidationError::Delivery)?;
        Ok(Some(report))
    }
}

// Own the revision gate through admission checks and the publication commit.
// The returned commit releases it before subscriber notification.
fn revision_commit<'a>(
    keys: PreparedChunkValues<InvalidationKey>,
    mut state: MutexGuard<'a, RevisionState>,
    commit: impl FnOnce() + 'a,
) -> Result<
    (
        PreparedInvalidationBatch,
        impl FnOnce(&PreparedInvalidationBatch) + 'a,
    ),
    PreparedInvalidationError,
> {
    let Some(revision) = state.next else {
        drop(state);
        return Err(PreparedInvalidationError::RevisionExhausted);
    };
    let entries = state.keys.as_slice();
    let missing = keys
        .as_slice()
        .iter()
        .filter(|key| {
            entries
                .binary_search_by(|entry| entry.key.cmp(key))
                .is_err()
        })
        .count();
    if missing > state.keys.capacity() - state.keys.len() {
        drop(state);
        return Err(MemoryError::CollectionReservationFailed.into());
    }
    Ok((
        PreparedInvalidationBatch { revision, keys },
        move |batch: &PreparedInvalidationBatch| {
            state.next = revision.get().checked_add(1).and_then(NonZeroU64::new);
            for key in batch.keys() {
                match state
                    .keys
                    .as_slice()
                    .binary_search_by(|entry| entry.key.cmp(key))
                {
                    Ok(index) => {
                        if let Some(entry) = state.keys.as_mut_slice().get_mut(index) {
                            entry.revision = revision;
                        }
                    }
                    Err(index) => {
                        state.keys.push_reserved(KeyRevision {
                            key: key.clone(),
                            revision,
                        });
                        if let Some(tail) = state.keys.as_mut_slice().get_mut(index..)
                            && tail.len() > 1
                        {
                            tail.rotate_right(1);
                        }
                    }
                }
            }
            commit();
            drop(state);
        },
    ))
}
