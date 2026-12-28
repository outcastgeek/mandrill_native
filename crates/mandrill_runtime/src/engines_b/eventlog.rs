//! Regional `effect::eventlog` engine (`PreparedMemoryEventJournal`,
//! `PreparedMemoryProjectionStore`, `MemoryRetentionAuthority` / `CompactionPermit`).

use crate::abi::MandrillStatus;
use crate::engines_b::{exact_region_demand, prepare_engine_region};
use crate::ffi::{BridgeResult, map_memory_status};
use crate::memory::BASE_ALIGNMENT;
use effect::eventlog::{
    AggregateId, CompactionOutcome, EventGroupId, EventId, EventJournalId, EventTag, EventVersion,
    JournalCursor, JournalStream, MemoryJournalCapacity, MemoryJournalError, MemoryProjectionError,
    PreparedAppendDecision, PreparedEventHeader, PreparedJournalError, PreparedJournalReadOutcome,
    PreparedMemoryEventJournal, PreparedMemoryJournalCapacity, PreparedMemoryProjectionStore,
    PreparedProjectionCapacity, PreparedProjectionError, PreparedProjectionWrite, ProjectionId,
    ProjectionKey, ProjectionVersion, ReplayRetention, RetentionError,
};
use effect::memory::{Bytes, Memory, RegionId};
use effect::{KeyDomain, KeyNamespace, KeySegment, StableKey, UtcMillis};
use std::num::{NonZeroU32, NonZeroUsize};

const EVENTLOG_REGION: RegionId = RegionId::named("mandrill.engines_b.eventlog");
const MAX_EVENTS_CAP: usize = 65_536;
const PAYLOAD_BYTES: usize = 4_096;
const IDENTITY_BYTES: usize = 512;
const PROJECTION_SLOTS: usize = 32;
const PROJECTION_SNAPSHOT_SLOTS: usize = 64;
const PROJECTION_SNAPSHOT_BYTES: usize = 64;

struct MandrillEventLogDomain;

impl KeyDomain for MandrillEventLogDomain {
    const TAG: &'static str = "mandrill.eventlog";
}

const fn map_retention_error(err: RetentionError) -> (MandrillStatus, &'static str) {
    match err {
        RetentionError::ConsumerRegression
        | RetentionError::SnapshotRegression
        | RetentionError::MissingReplayPolicy
        | RetentionError::ConsumerBehind
        | RetentionError::ReplayBehind => {
            (MandrillStatus::Conflict, "eventlog compaction blocked by retention policy")
        }
        RetentionError::CapacityExceeded => (MandrillStatus::NoSlot, "retention capacity exceeded"),
        RetentionError::Memory(m) => (map_memory_status(m), "retention memory error"),
    }
}

const fn map_journal_error(err: PreparedJournalError) -> (MandrillStatus, &'static str) {
    match err {
        PreparedJournalError::Memory(m) => (map_memory_status(m), "eventlog memory refusal"),
        PreparedJournalError::Journal(j) => match j {
            MemoryJournalError::StreamCapacity
            | MemoryJournalError::EntryCapacity
            | MemoryJournalError::TombstoneCapacity => {
                (MandrillStatus::NoSlot, "eventlog journal capacity reached")
            }
            MemoryJournalError::SequenceExhausted
            | MemoryJournalError::CompactionBoundaryExhausted => {
                (MandrillStatus::Conflict, "eventlog sequence exhausted")
            }
            MemoryJournalError::CompactionBeyondHead => {
                (MandrillStatus::Conflict, "compaction boundary beyond journal head")
            }
            MemoryJournalError::Retention(r) => map_retention_error(r),
            MemoryJournalError::WrongRetentionAuthority => {
                (MandrillStatus::Forbidden, "compaction permit from wrong retention authority")
            }
            MemoryJournalError::InputConsumed | MemoryJournalError::CorruptIndex => {
                (MandrillStatus::InternalDefect, "eventlog internal state defect")
            }
        },
    }
}

const fn map_projection_error(err: PreparedProjectionError) -> (MandrillStatus, &'static str) {
    match err {
        PreparedProjectionError::Memory(m) => (map_memory_status(m), "projection memory refusal"),
        PreparedProjectionError::Store(s) => match s {
            MemoryProjectionError::Capacity => {
                (MandrillStatus::NoSlot, "projection store capacity reached")
            }
            MemoryProjectionError::CheckpointRegression
            | MemoryProjectionError::DuplicateSnapshot
            | MemoryProjectionError::KeyMismatch => {
                (MandrillStatus::Conflict, "projection checkpoint conflict or regression")
            }
            MemoryProjectionError::InputConsumed => {
                (MandrillStatus::InternalDefect, "projection input already consumed")
            }
        },
    }
}

/// Live per-handle `EventLog` & Projection store backed by a sealed regional `Memory<'static>`.
pub struct LiveEventLog {
    journal: PreparedMemoryEventJournal,
    projections: PreparedMemoryProjectionStore,
    stream: JournalStream,
    ns_event: KeyNamespace<MandrillEventLogDomain>,
    ns_proj: KeyNamespace<MandrillEventLogDomain>,
    group: EventGroupId,
    max_events: usize,
    reserved_bytes: u64,
    memory: Memory<'static>,
}

impl LiveEventLog {
    /// Allocate and seal a dedicated regional `PreparedMemory` for `max_events`.
    pub fn create(
        alloc: effect::memory::RegionAllocator<'static>,
        max_events: usize,
    ) -> BridgeResult<Self> {
        let Some(entries_nz) = NonZeroUsize::new(max_events) else {
            return Err((MandrillStatus::InvalidArg, "max_events must be >= 1"));
        };
        if max_events > MAX_EVENTS_CAP {
            return Err((MandrillStatus::InvalidConfig, "max_events exceeds 65536"));
        }
        let payloads_count = max_events
            .checked_add(4)
            .and_then(NonZeroUsize::new)
            .ok_or((MandrillStatus::InvalidConfig, "eventlog payload count overflow"))?;
        let journal_cap = PreparedMemoryJournalCapacity {
            journal: MemoryJournalCapacity {
                streams: NonZeroUsize::MIN,
                entries_per_stream: entries_nz,
                tombstones_per_stream: entries_nz,
            },
            payloads: payloads_count,
            bytes_per_payload: Bytes::new(PAYLOAD_BYTES),
            bytes_per_identity: Bytes::new(IDENTITY_BYTES),
            pages: NonZeroUsize::MIN.saturating_add(1),
            entries_per_page: entries_nz,
            retention_consumers_per_stream: 4,
        };
        let proj_cap = PreparedProjectionCapacity {
            projections: NonZeroUsize::MIN.saturating_add(PROJECTION_SLOTS - 1),
            snapshots: NonZeroUsize::MIN.saturating_add(PROJECTION_SNAPSHOT_SLOTS - 1),
            bytes_per_snapshot: Bytes::new(PROJECTION_SNAPSHOT_BYTES),
            identity_bytes_per_key: Bytes::new(IDENTITY_BYTES),
        };
        let map_mem = |e| (map_memory_status(e), "eventlog regional demand failed");
        let payload_bytes = journal_cap
            .storage_bytes()
            .and_then(|j| j.checked_add(proj_cap.storage_bytes()?))
            .map_err(map_mem)?;
        let allocs = 32_usize
            .saturating_add(payloads_count.get())
            .saturating_add(PROJECTION_SNAPSHOT_SLOTS)
            .saturating_add(8);
        let demand = exact_region_demand(payload_bytes, allocs, BASE_ALIGNMENT).map_err(map_mem)?;
        let prepared = prepare_engine_region(alloc, EVENTLOG_REGION, demand)?;
        let journal =
            PreparedMemoryEventJournal::prepare(&prepared, EVENTLOG_REGION, journal_cap)
                .map_err(map_mem)?;
        let projections =
            PreparedMemoryProjectionStore::prepare(&prepared, EVENTLOG_REGION, proj_cap)
                .map_err(map_mem)?;
        let memory = prepared.seal();
        let reserved_bytes = u64::try_from(memory.report().committed.get()).unwrap_or(u64::MAX);
        Self::finish_init(journal, projections, max_events, reserved_bytes, memory)
    }

    fn finish_init(
        journal: PreparedMemoryEventJournal,
        projections: PreparedMemoryProjectionStore,
        max_events: usize,
        reserved_bytes: u64,
        memory: Memory<'static>,
    ) -> BridgeResult<Self> {
        let map_key = |_| (MandrillStatus::InternalDefect, "eventlog stable key init failed");
        let ns_journal = KeyNamespace::<MandrillEventLogDomain>::new("j").map_err(map_key)?;
        let ns_agg = KeyNamespace::<MandrillEventLogDomain>::new("a").map_err(map_key)?;
        let ns_event = KeyNamespace::<MandrillEventLogDomain>::new("e").map_err(map_key)?;
        let ns_proj = KeyNamespace::<MandrillEventLogDomain>::new("p").map_err(map_key)?;
        let journal_id = EventJournalId::from_stable(
            StableKey::new(&ns_journal, [KeySegment::Unsigned(1)]).map_err(map_key)?,
        );
        let aggregate = AggregateId::from_stable(
            StableKey::new(&ns_agg, [KeySegment::Unsigned(1)]).map_err(map_key)?,
        );
        let group = EventGroupId::new("mandrill.eventlog")
            .map_err(|_| (MandrillStatus::InternalDefect, "invalid event group id"))?;
        Ok(Self {
            journal,
            projections,
            stream: JournalStream {
                journal: journal_id,
                aggregate,
            },
            ns_event,
            ns_proj,
            group,
            max_events,
            reserved_bytes,
            memory,
        })
    }

    #[must_use]
    pub const fn reserved_bytes(&self) -> u64 {
        self.reserved_bytes
    }

    /// Release prepared storage before closing the sealed regional memory (0 leaked bytes).
    pub fn close(self) {
        let Self {
            journal,
            projections,
            memory,
            ..
        } = self;
        drop(projections);
        drop(journal);
        memory.close();
    }

    /// Append an event idempotently by `event_id` with monotonic sequence assignment.
    pub fn append(
        &self,
        event_id: &str,
        event_type: &str,
        payload: &[u8],
    ) -> BridgeResult<(u64, bool)> {
        if event_id.is_empty() || event_type.is_empty() {
            return Err((MandrillStatus::InvalidArg, "event_id and event_type must be non-empty"));
        }
        if payload.len() > PAYLOAD_BYTES {
            return Err((MandrillStatus::InvalidArg, "event payload exceeds 4096 bytes"));
        }
        let id = EventId::from_stable(
            StableKey::new(&self.ns_event, [KeySegment::Text(event_id.into())])
                .map_err(|_| (MandrillStatus::InvalidArg, "invalid event_id"))?,
        );
        let tag = EventTag::new(event_type)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid event_type"))?;
        let header = PreparedEventHeader {
            journal: self.stream.journal.clone(),
            aggregate: self.stream.aggregate.clone(),
            id,
            group: self.group.clone(),
            tag,
            version: EventVersion::new(NonZeroU32::MIN),
            occurred_at: UtcMillis::new(0),
        };
        let expected = self.journal.cursor_prepared(&self.stream);
        let mut reservation = self
            .journal
            .reserve_append(false)
            .map_err(map_journal_error)?;
        reservation
            .extend_payload(payload)
            .map_err(|e| (map_memory_status(e), "event payload buffer overflow"))?;
        let decision = self
            .journal
            .append_prepared(header, expected, reservation, None)
            .map_err(map_journal_error)?;
        match decision {
            PreparedAppendDecision::Committed(entry) => Ok((entry.sequence.get(), false)),
            PreparedAppendDecision::Duplicate(entry) => Ok((entry.sequence.get(), true)),
            PreparedAppendDecision::ConflictingEventId => {
                Err((MandrillStatus::Conflict, "event_id already exists with different content"))
            }
            PreparedAppendDecision::CompactedEventId => {
                Err((MandrillStatus::Conflict, "event_id refers to compacted history"))
            }
            PreparedAppendDecision::StaleCursor { .. } => {
                Err((MandrillStatus::Conflict, "stale journal append cursor"))
            }
        }
    }

    /// Read up to `max_items` entries starting at `from_seq` into packed LE binary:
    /// `[count: u32]([seq: u64][tag_len: u32][tag][payload_len: u32][payload])*`.
    pub fn read_from_packed(&self, from_seq: u64, max_items: usize) -> BridgeResult<Vec<u8>> {
        if max_items == 0 {
            return Err((MandrillStatus::InvalidArg, "max_items must be >= 1"));
        }
        let limit_usize = max_items.min(self.max_events);
        let limit = NonZeroUsize::new(limit_usize)
            .ok_or((MandrillStatus::InvalidArg, "max_items must be >= 1"))?;
        let after = JournalCursor::new(from_seq.saturating_sub(1));
        let outcome = self
            .journal
            .read_prepared(&self.stream, after, limit)
            .map_err(map_journal_error)?;
        let read = match outcome {
            PreparedJournalReadOutcome::Complete(read) => read,
            PreparedJournalReadOutcome::HistoryTruncated { .. } => {
                return Err((MandrillStatus::Conflict, "requested sequence already compacted"));
            }
            PreparedJournalReadOutcome::CursorAhead { .. } => {
                return Err((MandrillStatus::InvalidArg, "from_seq exceeds journal head"));
            }
        };
        let entries = read.entries();
        let count_u32 = u32::try_from(entries.len())
            .map_err(|_| (MandrillStatus::InternalDefect, "read count overflow"))?;
        let total_bytes = entries.iter().try_fold(4_usize, |acc, entry| {
            acc.checked_add(16)
                .and_then(|n| n.checked_add(entry.header.tag.as_str().len()))
                .and_then(|n| n.checked_add(entry.payload.as_ref().len()))
        });
        let total_bytes = total_bytes
            .ok_or((MandrillStatus::InternalDefect, "eventlog packed length overflow"))?;
        let mut out = Vec::with_capacity(total_bytes);
        out.extend_from_slice(&count_u32.to_le_bytes());
        for entry in entries {
            let tag_bytes = entry.header.tag.as_str().as_bytes();
            let payload_bytes = entry.payload.as_ref();
            let tag_len = u32::try_from(tag_bytes.len())
                .map_err(|_| (MandrillStatus::InternalDefect, "tag length overflow"))?;
            let payload_len = u32::try_from(payload_bytes.len())
                .map_err(|_| (MandrillStatus::InternalDefect, "payload length overflow"))?;
            out.extend_from_slice(&entry.sequence.get().to_le_bytes());
            out.extend_from_slice(&tag_len.to_le_bytes());
            out.extend_from_slice(tag_bytes);
            out.extend_from_slice(&payload_len.to_le_bytes());
            out.extend_from_slice(payload_bytes);
        }
        Ok(out)
    }

    /// Atomically advance a named projection checkpoint monotonically (`<= head`).
    pub fn projection_advance(&self, proj_name: &str, target_seq: u64) -> BridgeResult<u64> {
        if proj_name.is_empty() {
            return Err((MandrillStatus::InvalidArg, "proj_name must be non-empty"));
        }
        let head = self.journal.cursor_prepared(&self.stream).value();
        if target_seq > head {
            return Err((MandrillStatus::Conflict, "projection target_seq exceeds journal head"));
        }
        let proj_id = ProjectionId::from_stable(
            StableKey::new(&self.ns_proj, [KeySegment::Text(proj_name.into())])
                .map_err(|_| (MandrillStatus::InvalidArg, "invalid projection name"))?,
        );
        let key = ProjectionKey {
            id: proj_id,
            stream: self.stream.clone(),
        };
        let version = ProjectionVersion::new(NonZeroU32::MIN);
        let current = self.projections.load(&key).map_err(map_projection_error)?;
        let current_cp = current.as_ref().map(|snap| snap.checkpoint);
        if let Some(cp) = current_cp {
            if target_seq < cp.value() {
                return Err((MandrillStatus::Conflict, "projection checkpoint cannot regress"));
            }
            if target_seq == cp.value() {
                return Ok(cp.value());
            }
        }
        let mut reservation = self
            .projections
            .reserve_snapshot()
            .map_err(|e| (map_memory_status(e), "projection snapshot slot exhausted"))?;
        reservation
            .extend_from_slice(&target_seq.to_le_bytes())
            .map_err(|e| (map_memory_status(e), "projection snapshot write failed"))?;
        let write = self
            .projections
            .compare_exchange(key, current_cp, version, JournalCursor::new(target_seq), reservation)
            .map_err(map_projection_error)?;
        match write {
            PreparedProjectionWrite::Committed(snap) => Ok(snap.checkpoint.value()),
            PreparedProjectionWrite::Conflict(_) | PreparedProjectionWrite::VersionConflict(_) => {
                Err((MandrillStatus::Conflict, "projection compare_exchange conflict"))
            }
        }
    }

    /// Compact journal entries through `compact_up_to`, enforcing permit presence and
    /// `compact_up_to <= min_retained_seq` through `MemoryRetentionAuthority` + `CompactionPermit`.
    pub fn compact(
        &self,
        compact_up_to: u64,
        min_retained_seq: u64,
        has_permit: bool,
    ) -> BridgeResult<usize> {
        if !has_permit {
            return Err((MandrillStatus::Forbidden, "compaction requires a valid retention permit"));
        }
        if compact_up_to > min_retained_seq {
            return Err((
                MandrillStatus::Conflict,
                "compact_up_to exceeds min_retained_seq retention floor",
            ));
        }
        let authority = self.journal.retention_authority();
        authority
            .replay_policy(
                self.stream.clone(),
                ReplayRetention::Snapshot(JournalCursor::new(min_retained_seq)),
            )
            .map_err(map_retention_error)?;
        let permit = authority.permit(self.stream.clone(), JournalCursor::new(compact_up_to));
        let outcome = self
            .journal
            .compact_prepared(permit)
            .map_err(map_journal_error)?;
        match outcome {
            CompactionOutcome::NoChange => Ok(0),
            CompactionOutcome::Compacted { removed, .. } => Ok(removed),
        }
    }
}
