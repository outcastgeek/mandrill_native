
use effect::effect_sync;
use effect::effect_try_sync;
use effect::Effect;
use effect::persistence::{
    BatchReadItem, KeyValueStore, StoreEntry, StoreRead, StoreRevision, StoredValue, UtcMillis,
};
use std::collections::BTreeMap;
use std::num::NonZeroUsize;
use std::sync::{Arc, Mutex};

#[derive(Debug)]
/// Consumer store refusal preserving record capacity and revision exhaustion separately.
pub enum StoreError {
    /// The selected record capacity cannot admit a new key.
    Capacity,
    /// The next store revision cannot be represented.
    RevisionExhausted,
}

/// Records and revision frontier updated together under the store lock.
struct State {
    /// Entries indexed by exact key bytes, including entries awaiting expiration cleanup.
    entries: BTreeMap<Arc<[u8]>, StoreEntry>,
    /// Last revision assigned by a successful write.
    next_revision: u64,
}

/// A consumer-authored KeyValueStore. It intentionally implements no claim,
/// compare-and-set or durability contract through the ordinary store trait.
pub struct ExternalKeyValueStore {
    /// Shared state retained by each deferred store operation.
    state: Arc<Mutex<State>>,
    /// Maximum number of keys present in the map at one time.
    capacity: NonZeroUsize,
}

impl ExternalKeyValueStore {
    /// Create an empty consumer-authored store with an explicit record bound.
    pub fn new(capacity: NonZeroUsize) -> Self {
        Self {
            state: Arc::new(Mutex::new(State {
                entries: BTreeMap::new(),
                next_revision: 0,
            })),
            capacity,
        }
    }

    /// Classifies one entry at the caller's time without removing expired storage.
    fn classify(entry: Option<&StoreEntry>, now: UtcMillis) -> StoreRead {
        match entry {
            None => StoreRead::Missing,
            Some(entry) if entry.value.expires_at.is_some_and(|at| now >= at) => {
                StoreRead::Expired(entry.clone())
            }
            Some(entry) => StoreRead::Found(entry.clone()),
        }
    }
}

impl KeyValueStore for ExternalKeyValueStore {
    /// Distinguishes the store's record-capacity and revision refusals.
    type Error = StoreError;

    /// Defers a single-key lookup and classifies its expiration at the supplied time.
    fn get(&self, key: Arc<[u8]>, now: UtcMillis) -> Effect<StoreRead, Self::Error> {
        let state = Arc::clone(&self.state);
        effect_sync! { once; body: move || {
            let state = state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            Self::classify(state.entries.get(&key), now)
        }, }
    }

    /// Reads the input keys under a common lock and preserves request order.
    fn get_many(
        &self,
        keys: Vec<Arc<[u8]>>,
        now: UtcMillis,
    ) -> Effect<Vec<BatchReadItem<Self::Error>>, Self::Error> {
        let state = Arc::clone(&self.state);
        effect_sync! { once; body: move || {
            let state = state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            keys.into_iter()
                .map(|key| BatchReadItem {
                    result: Ok(Self::classify(state.entries.get(&key), now)),
                    key,
                })
                .collect()
        }, }
    }

    /// Inserts or replaces a value with the next revision, retiring the displaced entry outside the lock.
    fn put(&self, key: Arc<[u8]>, value: StoredValue) -> Effect<StoreRevision, Self::Error> {
        let state = Arc::clone(&self.state);
        let capacity = self.capacity;
        effect_try_sync! { once; body: move || {
                let (revision, removed) = {
                    let mut state = state
                        .lock()
                        .unwrap_or_else(std::sync::PoisonError::into_inner);
                    if !state.entries.contains_key(&key) && state.entries.len() >= capacity.get() {
                        return Err(StoreError::Capacity);
                    }
                    let next = state
                        .next_revision
                        .checked_add(1)
                        .ok_or(StoreError::RevisionExhausted)?;
                    let revision = StoreRevision::from_recorded(next)
                        .map_err(|_| StoreError::RevisionExhausted)?;
                    state.next_revision = next;
                    let removed = state.entries.insert(key, StoreEntry { value, revision });
                    (revision, removed)
                };
                drop(removed);
                Ok(revision)
            }, on_error: std::convert::identity, }
    }

    /// Removes an entry and transfers it to the caller if present.
    fn remove(&self, key: Arc<[u8]>) -> Effect<Option<StoreEntry>, Self::Error> {
        let state = Arc::clone(&self.state);
        effect_sync! { once; body: move || {
            state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .entries
                .remove(&key)
        }, }
    }

    /// Removes entries at or beyond their deadline and retires their values after unlocking.
    fn cleanup_expired(&self, now: UtcMillis) -> Effect<usize, Self::Error> {
        let state = Arc::clone(&self.state);
        effect_sync! { once; body: move || {
            let expired = {
                let mut state = state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                let keys = state
                    .entries
                    .iter()
                    .filter(|(_, entry)| entry.value.expires_at.is_some_and(|at| now >= at))
                    .map(|(key, _)| Arc::clone(key))
                    .collect::<Vec<_>>();
                keys.into_iter()
                    .filter_map(|key| state.entries.remove(&key))
                    .collect::<Vec<_>>()
            };
            let count = expired.len();
            drop(expired);
            count
        }, }
    }
}
