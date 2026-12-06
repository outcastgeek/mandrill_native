//! Typed event histories, projections, and replication.
//!
//! The journal is the authority for appended events. Stable event identities
//! reject duplicate deliveries, and cursor compare-and-set rejects stale
//! writers. A projection folds journal entries into a derived state and moves
//! its checkpoint atomically with that state; it can be rebuilt from retained
//! history. Reactive invalidation is a downstream notification, not evidence
//! of an append. In-memory journals do not promise recovery after process loss.

/// Typed event definitions and stable event identities.
mod event;
/// Checked construction of event definitions.
mod event_builder;
/// Registration of distinct event tags and versions.
mod event_group;
/// Journal append, read, and change-stream contracts.
mod event_journal;
/// Event handling and acknowledged journal publication.
mod event_log;
/// Typed messages for replica transfer.
mod event_log_message;
/// Transport-neutral replica exchange.
mod event_log_remote;
/// Committed-event integration with reactive observation.
mod event_observation;
/// Volatile journal storage and ordered replay.
mod memory_event_journal;
/// In-memory projection checkpoints and state.
mod memory_projection_store;
/// Typed `EventLog` execution with preadmitted event and outcome backing.
mod prepared_event_log;
/// Projection replay over leased journal pages and encoded snapshots.
mod prepared_projection;
/// Projection folding, checkpointing, and reconstruction.
mod projection;
/// Replica sequence cursors and resume positions.
mod replica_cursor;
/// Replica session and payload-protection boundaries.
mod replica_protection;
/// Replica import, deduplication, and gap handling.
mod replica_transfer;
/// Compaction permissions and history-retention policies.
mod retention;

pub use event::{
    AggregateId, EncodedEventOutcome, EventEnvelope, EventGroupId, EventId, EventIdentityError,
    EventJournalId, EventOutcomeKind, EventTag, EventVersion, JournalCursor, JournalEntry,
    JournalStream,
};
pub use event_builder::{
    EventBinaryFormats, EventCodecError, EventCodecs, EventDefinition, EventShape,
};
pub use event_group::{EventGroup, EventGroupError};
pub use event_journal::{
    AppendDecision, AppendReceipt, CompactionOutcome, EventInspection, EventJournal,
    HasEventJournal, JournalCompaction, JournalRead, JournalReadOutcome, JournalReadViolation,
};
pub use event_log::{EventCommitPolicy, EventInvocation, EventLog, EventRunError, EventRunOutcome};
pub use event_log_message::{EventLogRpc, ReplicaReadRequest};
pub use event_log_remote::{
    EventReplicator, HasReplicaConflictHandler, ReplicaBatch, ReplicaBatchError, ReplicaConflict,
    ReplicaConflictHandler, ReplicaExport, ReplicaExportError, ReplicaId, ReplicaImport,
    ReplicaImportError, ReplicaImportPermit, ReplicaSync, ReplicaSyncError,
};
pub use event_observation::{EventObservation, EventObservationError, EventObservationReport};
pub use memory_event_journal::{
    MemoryEventJournal, MemoryJournalCapacity, MemoryJournalError, PreparedAppendDecision,
    PreparedEncodedEventOutcome, PreparedEventAppend, PreparedEventHeader, PreparedEventInspection,
    PreparedJournalEntry, PreparedJournalError, PreparedJournalRead, PreparedJournalReadOutcome,
    PreparedMemoryEventJournal, PreparedMemoryJournalCapacity,
};
pub use memory_projection_store::{
    MemoryProjectionError, MemoryProjectionStore, PreparedMemoryProjectionStore,
    PreparedProjectionCapacity, PreparedProjectionError, PreparedProjectionReservation,
    PreparedProjectionSnapshot, PreparedProjectionWrite,
};
pub use prepared_event_log::{PreparedEventCodec, PreparedEventLog, PreparedEventWriter};
pub use prepared_projection::{
    PreparedProjection, PreparedProjectionAdvance, PreparedProjectionAdvanceError,
};
pub use projection::{
    AtomicProjectionStore, HasAtomicProjectionStore, Projection, ProjectionAdvance,
    ProjectionAdvanceError, ProjectionId, ProjectionKey, ProjectionSnapshot, ProjectionVersion,
    ProjectionWrite,
};
pub use replica_cursor::{
    HasReplicaCursorStore, MemoryReplicaCursorError, MemoryReplicaCursorStore,
    ReplicaCursorAdvance, ReplicaCursorKey, ReplicaCursorStore,
};
pub use replica_protection::{
    HasReplicaProtection, ProtectedReplicaPayload, ProtectionMetadata, ReplicaProtection,
    ReplicaSessionId,
};
pub use replica_transfer::{
    ProtectedReplicaExport, ProtectedReplicaExportError, ProtectedReplicaImportError,
    ProtectedReplicaTransfer, ReplicaTransferError,
};
pub use retention::{
    CompactionPermit, MemoryRetentionAuthority, ReplayRetention, RetentionConsumerId,
    RetentionError,
};

/// Typed event metadata, aggregate and handler association.
mod handled_event;
/// Checked decoding and pure fold composition over existing projections.
mod projection_cases;
pub use handled_event::{AggregateEvent, EventDefinitionView, EventHandlerContext, HandledEvent};
pub use projection_cases::{ProjectionCaseError, ProjectionCases, ProjectionCasesError};
