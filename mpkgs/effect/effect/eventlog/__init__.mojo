"""Typed event journals, derived projections and explicit retention authority."""
from .types import (
    EventJournalId,
    AggregateId,
    EventId,
    EventGroupId,
    EventTag,
    EventVersion,
    EventIdentityError,
    EventOutcomeKind,
    JournalCursor,
    JournalStream,
    EventEnvelope,
    EncodedEventOutcome,
    JournalEntry,
    AppendDecision,
    EventInspection,
    JournalError,
    JournalReadLimit,
    InvalidJournalReadLimit,
)
from .event_builder import (
    EventCodecError,
    EventShape,
    EventCodecs,
    EventBinaryFormats,
    EventDefinition,
)
from .definition_view import EventDefinitionView
from .group import EventGroup, EventGroupError
from .provider import (
    AppendReceipt,
    EventJournal,
    JournalCompaction,
    HasEventJournal,
    JournalRequest,
    JournalResponse,
)
from .journal import (
    CompactionOutcome,
    JournalRead,
    JournalReadOutcome,
    JournalReadViolation,
)
from .event_log import (
    EventCommitPolicy,
    EventInvocation,
    EventLog,
    EventRunError,
    EventRunOutcome,
)
from .handled_event import AggregateEvent, EventHandlerContext, HandledEvent
from .prepared_event_log import (
    PreparedEventWriter,
    PreparedEventCodec,
    PreparedEventLog,
)
from .memory_journal_parts.ordinary import MemoryEventJournal
from .memory_journal_parts.types import (
    MemoryJournalCapacity,
    MemoryJournalError,
)
from .memory_journal_parts.prepared import (
    PreparedMemoryEventJournal,
    PreparedEventAppend,
)
from .memory_journal_parts.prepared_types import (
    PreparedAppendDecision,
    PreparedEncodedEventOutcome,
    PreparedEventHeader,
    PreparedEventInspection,
    PreparedJournalEntry,
    PreparedJournalError,
    PreparedJournalRead,
    PreparedJournalReadOutcome,
    PreparedMemoryJournalCapacity,
)
from .memory_journal_parts.retention import (
    CompactionPermit,
    MemoryRetentionAuthority,
    ReplayRetention,
    RetentionError,
)
from .types import RetentionConsumerId
from .projection_store import (
    ProjectionId,
    ProjectionVersion,
    ProjectionKey,
    ProjectionSnapshot,
    ProjectionWrite,
    AtomicProjectionStore,
    MemoryProjectionStore,
    ProjectionAccessError,
    ProjectionStoreError as MemoryProjectionError,
    HasProjectionStore,
    HasProjectionStore as HasAtomicProjectionStore,
)
from .memory_projection_store.prepared import (
    PreparedMemoryProjectionStore,
    PreparedProjectionCapacity,
    PreparedProjectionError,
    PreparedProjectionReservation,
    PreparedProjectionSnapshot,
    PreparedProjectionWrite,
)
from .projection import Projection, ProjectionAdvance, ProjectionAdvanceError
from .projection_cases import (
    ProjectionCases,
    ProjectionCasesError,
    ProjectionCaseError,
)
from .prepared_projection import (
    PreparedProjection,
    PreparedProjectionAdvance,
    PreparedProjectionAdvanceError,
    PreparedProjectionFold,
)
from .event_observation import (
    EventObservation,
    EventObservationError,
    EventObservationReport,
)
from .replica_cursor import (
    ReplicaLimit,
    ReplicaCursorKey,
    ReplicaCursorAdvance,
    ReplicaCursorStore,
    HasReplicaCursorStore,
    MemoryReplicaCursorError,
    MemoryReplicaCursorStore,
)
from .event_log_remote import (
    ReplicaId,
    ReplicaBatchError,
    ReplicaBatch,
    ReplicaImportPermit,
    ReplicaExport,
    ReplicaExportError,
    ReplicaImport,
    ReplicaImportError,
    ReplicaSync,
    ReplicaSyncError,
    ReplicaConflict,
    ReplicaConflictHandler,
    HasReplicaConflictHandler,
    EventReplicator,
)
from .replica_protection import (
    ReplicaSessionId,
    ProtectionMetadata,
    ProtectedReplicaPayload,
    ReplicaProtection,
    HasReplicaProtection,
)
from .replica_transfer import (
    ProtectedReplicaTransfer,
    ReplicaTransferError,
    ProtectedReplicaExport,
    ProtectedReplicaExportError,
    ProtectedReplicaImportError,
)
from .event_log_message import EventLogRpc, ReplicaReadRequest
from . import declarations

from .group import EventMetadataView
from .retention import (
    FixedRetentionError,
    FixedReplayRetention,
    FixedCompactionPermit,
    FixedMemoryRetentionAuthority,
)
from .memory_journal import (
    FixedPreparedMemoryEventJournal,
    FixedMemoryJournalOperation,
    FixedMemoryCompactionOperation,
)
