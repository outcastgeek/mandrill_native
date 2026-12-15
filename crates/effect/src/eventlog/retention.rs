//! Compaction permissions and history-retention policies.

use super::{JournalCursor, JournalStream};
use crate::memory::{
    Bytes, FixedVector, MemoryError, PreparedMemory, RegionId, SharedSlot, SlotPool,
};
use crate::{KeyDomain, StableKey};
use std::alloc::Layout;
use std::collections::BTreeMap;
use std::sync::{Arc, Mutex, MutexGuard};

#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
/// Stable identity used by eventlog retention operations.
pub struct RetentionConsumerId(Arc<[u8]>);

impl RetentionConsumerId {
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
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
/// The replay policy that determines which journal history must remain available.
pub enum ReplayRetention {
    /// The state was reconstructed from a recorded snapshot. Contains `JournalCursor`.
    Snapshot(JournalCursor),
    /// Discard eligible retained history after authorization.
    DiscardHistory,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
/// A missing authority, unsafe boundary, or invalid compaction request.
pub enum RetentionError {
    /// The proposed consumer moves backward from recorded state.
    ConsumerRegression,
    /// The proposed snapshot moves backward from recorded state.
    SnapshotRegression,
    /// The required replay policy is missing.
    MissingReplayPolicy,
    /// A required consumer has not advanced beyond the proposed compaction boundary.
    ConsumerBehind,
    /// The replay cursor precedes retained journal history.
    ReplayBehind,
    /// Prepared retention storage reached its configured stream or consumer capacity.
    CapacityExceeded,
    /// Prepared retention ownership could not be retained.
    Memory(MemoryError),
}

#[derive(Default)]
/// Typed retention state used by eventlog retention.
pub struct RetentionState {
    /// Consumer checkpoints indexed by journal stream and stable consumer identity.
    pub consumers: BTreeMap<JournalStream, BTreeMap<RetentionConsumerId, JournalCursor>>,
    /// Replay-retention policy currently selected for each journal stream.
    pub replay: BTreeMap<JournalStream, ReplayRetention>,
}

/// Prepared retention tracking for one journal stream inside fixed regional storage.
struct PreparedStreamRetention {
    /// Bound stream identity when this slot is in use.
    stream: Option<JournalStream>,
    /// Replay policy registered for this stream.
    replay: Option<ReplayRetention>,
    /// Consumer checkpoints bounded by the configured consumer limit per stream.
    consumers: FixedVector<'static, (RetentionConsumerId, JournalCursor)>,
}

/// Region-backed retention state shared by a prepared `MemoryRetentionAuthority`.
pub struct PreparedRetentionState {
    /// Pre-allocated stream retention entries bounded by the journal stream count.
    streams: FixedVector<'static, PreparedStreamRetention>,
}

impl PreparedRetentionState {
    fn find(&self, stream: &JournalStream) -> Option<&PreparedStreamRetention> {
        self.streams
            .as_slice()
            .iter()
            .find(|entry| entry.stream.as_ref() == Some(stream))
    }

    fn entry_mut(
        &mut self,
        stream: JournalStream,
    ) -> Result<&mut PreparedStreamRetention, RetentionError> {
        if let Some(index) = self
            .streams
            .as_slice()
            .iter()
            .position(|entry| entry.stream.as_ref() == Some(&stream))
        {
            return self
                .streams
                .as_mut_slice()
                .get_mut(index)
                .ok_or(RetentionError::CapacityExceeded);
        }
        let free = self
            .streams
            .as_mut_slice()
            .iter_mut()
            .find(|entry| entry.stream.is_none())
            .ok_or(RetentionError::CapacityExceeded)?;
        free.stream = Some(stream);
        free.replay = None;
        free.consumers.clear();
        Ok(free)
    }

    pub(crate) fn validate(
        &self,
        stream: &JournalStream,
        through: JournalCursor,
    ) -> Result<(), RetentionError> {
        let Some(entry) = self.find(stream) else {
            return Err(RetentionError::MissingReplayPolicy);
        };
        match entry.replay {
            None => return Err(RetentionError::MissingReplayPolicy),
            Some(ReplayRetention::Snapshot(checkpoint)) if checkpoint < through => {
                return Err(RetentionError::ReplayBehind);
            }
            Some(ReplayRetention::Snapshot(_) | ReplayRetention::DiscardHistory) => {}
        }
        if entry
            .consumers
            .as_slice()
            .iter()
            .any(|(_, checkpoint)| *checkpoint < through)
        {
            return Err(RetentionError::ConsumerBehind);
        }
        Ok(())
    }
}

/// Ordinary heap or prepared regional ownership of retention state.
enum RetentionOwner {
    Ordinary(Arc<Mutex<RetentionState>>),
    Prepared(SharedSlot<'static, Mutex<PreparedRetentionState>>),
    Refused(MemoryError),
}

impl Clone for RetentionOwner {
    fn clone(&self) -> Self {
        match self {
            Self::Ordinary(state) => Self::Ordinary(Arc::clone(state)),
            Self::Prepared(state) => state.try_clone().map_or_else(Self::Refused, Self::Prepared),
            Self::Refused(error) => Self::Refused(*error),
        }
    }
}

impl RetentionOwner {
    fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(match self {
            Self::Ordinary(state) => Self::Ordinary(Arc::clone(state)),
            Self::Prepared(state) => Self::Prepared(state.try_clone()?),
            Self::Refused(error) => return Err(*error),
        })
    }

    fn same_authority(&self, other: &Self) -> bool {
        match (self, other) {
            (Self::Ordinary(left), Self::Ordinary(right)) => Arc::ptr_eq(left, right),
            (Self::Prepared(left), Self::Prepared(right)) => left.same_slot(right),
            (Self::Ordinary(_), Self::Prepared(_) | Self::Refused(_))
            | (Self::Prepared(_), Self::Ordinary(_) | Self::Refused(_))
            | (Self::Refused(_), _) => false,
        }
    }
}

/// Guard holding the retention state lock across a validated compaction step.
pub enum RetentionGuard<'a> {
    Ordinary {
        _guard: MutexGuard<'a, RetentionState>,
    },
    Prepared {
        _guard: MutexGuard<'a, PreparedRetentionState>,
    },
}

/// Registration is authoritative for this memory journal's compaction gate.
///
/// Every projection and replica that needs old entries must register before
/// compaction; a future consumer starts from an acknowledged snapshot or gets
/// an explicit truncated-history result.
#[derive(Clone)]
pub struct MemoryRetentionAuthority {
    owner: RetentionOwner,
}

impl Default for MemoryRetentionAuthority {
    ///
    /// # Returns
    /// Type: `Self`.
    fn default() -> Self {
        Self::new()
    }
}

impl MemoryRetentionAuthority {
    #[must_use]
    /// Construct a `MemoryRetentionAuthority` from its required inputs and explicit policies.
    ///
    /// # Returns
    /// Type: `Self`.
    pub fn new() -> Self {
        Self {
            owner: RetentionOwner::Ordinary(Arc::new(Mutex::new(RetentionState::default()))),
        }
    }

    /// Checked regional storage demand for a prepared retention authority.
    ///
    /// # Errors
    /// Returns an invalid-layout or arithmetic-overflow error if the requested bounds cannot be represented.
    pub fn storage_bytes(
        streams: usize,
        consumers_per_stream: usize,
    ) -> Result<Bytes, MemoryError> {
        let stream_entries = Layout::array::<PreparedStreamRetention>(streams)
            .map(|layout| Bytes::new(layout.size()))
            .map_err(|_| MemoryError::InvalidLayout)?;
        let consumer_entries =
            Layout::array::<(RetentionConsumerId, JournalCursor)>(consumers_per_stream)
                .map(|layout| Bytes::new(layout.size()))
                .map_err(|_| MemoryError::InvalidLayout)?;
        SlotPool::<Mutex<PreparedRetentionState>>::storage_bytes(1)?
            .checked_add(stream_entries)?
            .checked_add(consumer_entries.checked_mul(streams)?)
    }

    /// Provision a bounded regional retention authority inside the caller's prepared region.
    ///
    /// # Errors
    /// Returns a memory error if the region cannot back the retention state or stream consumer tables.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        streams: usize,
        consumers_per_stream: usize,
    ) -> Result<Self, MemoryError> {
        Self::storage_bytes(streams, consumers_per_stream)?;
        let mut entries = FixedVector::prepare(memory.allocator(region)?, streams)?;
        for _ in 0..streams {
            entries.push_reserved(PreparedStreamRetention {
                stream: None,
                replay: None,
                consumers: FixedVector::prepare(memory.allocator(region)?, consumers_per_stream)?,
            });
        }
        let mut state = Some(Mutex::new(PreparedRetentionState { streams: entries }));
        let pool = memory.slots(region, 1, |_| state.take().ok_or(MemoryError::NoSlot))?;
        Ok(Self {
            owner: RetentionOwner::Prepared(pool.checkout()?.share()),
        })
    }

    /// Retain another handle to this retention authority with checked regional ownership.
    ///
    /// # Errors
    /// Returns `MemoryError::OwnerLimit` if a prepared retention slot cannot retain another handle.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            owner: self.owner.try_clone()?,
        })
    }

    /// Register the supplied definition, rejecting an identity or compatibility conflict.
    ///
    /// # Parameters
    /// - `stream` (`JournalStream`): Scoped source of ordered chunks or events.
    /// - `consumer` (`RetentionConsumerId`): The consumer supplied to this operation.
    /// - `checkpoint` (`JournalCursor`): The checkpoint supplied to this operation.
    ///
    /// # Returns
    /// Type: `Result<(), RetentionError>`.
    ///
    /// # Errors
    /// Returns `RetentionError::ConsumerRegression` if the consumer checkpoint would move backward,
    /// or `RetentionError::CapacityExceeded` if a prepared authority has no stream or consumer slot.
    pub fn register(
        &self,
        stream: JournalStream,
        consumer: RetentionConsumerId,
        checkpoint: JournalCursor,
    ) -> Result<(), RetentionError> {
        match &self.owner {
            RetentionOwner::Ordinary(state) => {
                let mut state = state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                let registered = state.consumers.entry(stream).or_default();
                if registered
                    .get(&consumer)
                    .is_some_and(|prior| checkpoint < *prior)
                {
                    return Err(RetentionError::ConsumerRegression);
                }
                registered.insert(consumer, checkpoint);
                drop(state);
                Ok(())
            }
            RetentionOwner::Prepared(state) => {
                let mut state = state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                let entry = state.entry_mut(stream)?;
                if let Some((_, prior)) = entry
                    .consumers
                    .as_mut_slice()
                    .iter_mut()
                    .find(|(id, _)| *id == consumer)
                {
                    if checkpoint < *prior {
                        return Err(RetentionError::ConsumerRegression);
                    }
                    *prior = checkpoint;
                } else {
                    entry
                        .consumers
                        .push((consumer, checkpoint))
                        .map_err(|_| RetentionError::CapacityExceeded)?;
                }
                drop(state);
                Ok(())
            }
            RetentionOwner::Refused(error) => Err(RetentionError::Memory(*error)),
        }
    }

    /// Return the retention rule required by registered replay consumers.
    ///
    /// # Parameters
    /// - `stream` (`JournalStream`): Scoped source of ordered chunks or events.
    /// - `policy` (`ReplayRetention`): The caller-supplied behavior policy.
    ///
    /// # Returns
    /// Type: `Result<(), RetentionError>`.
    ///
    /// # Errors
    /// Returns `RetentionError::SnapshotRegression` if the selected replay snapshot would move backward,
    /// or `RetentionError::CapacityExceeded` if a prepared authority has no stream slot.
    pub fn replay_policy(
        &self,
        stream: JournalStream,
        policy: ReplayRetention,
    ) -> Result<(), RetentionError> {
        match &self.owner {
            RetentionOwner::Ordinary(state) => {
                let mut state = state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                if let (Some(ReplayRetention::Snapshot(previous)), ReplayRetention::Snapshot(next)) =
                    (state.replay.get(&stream), policy)
                    && next < *previous
                {
                    return Err(RetentionError::SnapshotRegression);
                }
                state.replay.insert(stream, policy);
                drop(state);
                Ok(())
            }
            RetentionOwner::Prepared(state) => {
                let mut state = state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                let entry = state.entry_mut(stream)?;
                if let (Some(ReplayRetention::Snapshot(previous)), ReplayRetention::Snapshot(next)) =
                    (entry.replay, policy)
                    && next < previous
                {
                    return Err(RetentionError::SnapshotRegression);
                }
                entry.replay = Some(policy);
                drop(state);
                Ok(())
            }
            RetentionOwner::Refused(error) => Err(RetentionError::Memory(*error)),
        }
    }

    #[must_use]
    /// Issue a compaction permit only when required consumers can still replay.
    ///
    /// # Parameters
    /// - `stream` (`JournalStream`): Scoped source of ordered chunks or events.
    /// - `through` (`JournalCursor`): Last cursor or sequence included in this bounded operation.
    ///
    /// # Returns
    /// Type: `CompactionPermit`.
    pub fn permit(&self, stream: JournalStream, through: JournalCursor) -> CompactionPermit {
        CompactionPermit {
            owner: self.owner.clone(),
            stream,
            through,
        }
    }
}

/// An authority-issued permission to compact journal history through one boundary.
pub struct CompactionPermit {
    owner: RetentionOwner,
    pub(crate) stream: JournalStream,
    pub(crate) through: JournalCursor,
}

impl CompactionPermit {
    /// Check whether this permit was issued by the supplied retention authority.
    pub(crate) fn same_authority(&self, authority: &MemoryRetentionAuthority) -> bool {
        self.owner.same_authority(&authority.owner)
    }

    /// Lock the issuing authority and validate this permit, returning the active guard.
    pub(crate) fn lock_and_validate(&self) -> Result<RetentionGuard<'_>, RetentionError> {
        match &self.owner {
            RetentionOwner::Ordinary(state) => {
                let guard = state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                guard.validate(&self.stream, self.through)?;
                Ok(RetentionGuard::Ordinary { _guard: guard })
            }
            RetentionOwner::Prepared(state) => {
                let guard = state
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                guard.validate(&self.stream, self.through)?;
                Ok(RetentionGuard::Prepared { _guard: guard })
            }
            RetentionOwner::Refused(error) => Err(RetentionError::Memory(*error)),
        }
    }
}

impl RetentionState {
    /// # Parameters
    /// - `stream` (`&JournalStream`): Scoped source of ordered chunks or events.
    /// - `through` (`JournalCursor`): Last cursor or sequence included in this bounded operation.
    ///
    /// # Returns
    /// Type: `Result<(), RetentionError>`.
    pub(crate) fn validate(
        &self,
        stream: &JournalStream,
        through: JournalCursor,
    ) -> Result<(), RetentionError> {
        match self.replay.get(stream) {
            None => return Err(RetentionError::MissingReplayPolicy),
            Some(ReplayRetention::Snapshot(checkpoint)) if *checkpoint < through => {
                return Err(RetentionError::ReplayBehind);
            }
            _ => {}
        }
        if self
            .consumers
            .get(stream)
            .is_some_and(|consumers| consumers.values().any(|checkpoint| *checkpoint < through))
        {
            return Err(RetentionError::ConsumerBehind);
        }
        Ok(())
    }
}
