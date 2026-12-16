"""Role-distinct canonical identities and encoded authoritative journal records."""
from ..core.identity import StableIdentity, TextIdentity, IdentityTextError
from ..core.encoded import EncodedBytes
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import MemoryError
from ..time.duration import UtcMillis
from std.utils import Variant


struct _JournalRole:
    pass


struct _AggregateRole:
    pass


struct _EventRole:
    pass


struct _GroupRole:
    pass


struct _TagRole:
    pass


struct _ConsumerRole:
    pass


struct _ProjectionRole:
    pass


struct _ReplicaRole:
    pass


comptime EventJournalId = StableIdentity[_JournalRole]
comptime AggregateId = StableIdentity[_AggregateRole]
comptime EventId = StableIdentity[_EventRole]
comptime EventGroupId = TextIdentity[_GroupRole]
comptime EventTag = TextIdentity[_TagRole]
comptime RetentionConsumerId = StableIdentity[_ConsumerRole]
comptime ProjectionId = StableIdentity[_ProjectionRole]
comptime ReplicaId = StableIdentity[_ReplicaRole]
comptime EventIdentityError = IdentityTextError


struct JournalError(ImplicitlyCopyable, Movable, Writable):
    comptime InvalidVersion = 1
    comptime MemoryRefused = 2
    comptime StreamCapacity = 3
    comptime EntryCapacity = 4
    comptime SequenceExhausted = 5
    comptime WrongRetentionAuthority = 6
    comptime TombstoneCapacity = 7
    comptime CompactionBeyondHead = 8
    comptime CompactionBoundaryExhausted = 9
    comptime CorruptIndex = 10
    comptime Retention = 11
    comptime InvalidLimit = 12
    comptime InputConsumed = 13
    var code: Int
    var detail: Int
    var requested: Int
    var available: Int

    def __init__(
        out self,
        code: Int,
        detail: Int = 0,
        requested: Int = 0,
        available: Int = 0,
    ):
        self.code = code
        self.detail = detail
        self.requested = requested
        self.available = available

    @staticmethod
    def memory(error: MemoryError) -> Self:
        return Self(
            Self.MemoryRefused, error.code, error.requested, error.available
        )


struct EventVersion(Equatable, ImplicitlyCopyable, Movable):
    var _value: UInt32

    def __init__(out self, value: UInt32) raises JournalError:
        if value == 0:
            raise JournalError(JournalError.InvalidVersion)
        self._value = value

    def value(self) -> UInt32:
        return self._value

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value


@fieldwise_init
struct JournalCursor(Equatable, ImplicitlyCopyable, Movable):
    var _value: UInt64

    def value(self) -> UInt64:
        return self._value

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value


@fieldwise_init
struct JournalStream(Movable):
    var journal: EventJournalId
    var aggregate: AggregateId

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.journal.try_clone(), self.aggregate.try_clone())

    def equals(self, other: Self) -> Bool:
        return (
            self.journal == other.journal and self.aggregate == other.aggregate
        )


struct EventOutcomeKind(Equatable, ImplicitlyCopyable, Movable):
    var _succeeded: Bool
    comptime Succeeded = Self(True)
    comptime Failed = Self(False)

    def __init__(out self, succeeded: Bool):
        self._succeeded = succeeded

    def is_succeeded(self) -> Bool:
        return self._succeeded

    def is_failed(self) -> Bool:
        return not self._succeeded

    def code(self) -> Int:
        return 1 if self._succeeded else 2

    def __eq__(self, other: Self) -> Bool:
        return self._succeeded == other._succeeded

    def __ne__(self, other: Self) -> Bool:
        return not self == other


@fieldwise_init
struct EncodedEventOutcome(Movable):
    comptime Succeeded = EventOutcomeKind.Succeeded
    comptime Failed = EventOutcomeKind.Failed
    var kind: EventOutcomeKind
    var payload: EncodedBytes

    @staticmethod
    def succeeded(var payload: EncodedBytes) -> Self:
        return Self(EventOutcomeKind.Succeeded, payload^)

    @staticmethod
    def failed(var payload: EncodedBytes) -> Self:
        return Self(EventOutcomeKind.Failed, payload^)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.kind, self.payload.try_clone())

    def equals(self, other: Self) -> Bool:
        return self.kind == other.kind and self.payload.equals(other.payload)


@fieldwise_init
struct EventEnvelope(Movable, UnsafeAuditedCapture):
    var journal: EventJournalId
    var aggregate: AggregateId
    var id: EventId
    var group: EventGroupId
    var tag: EventTag
    var version: EventVersion
    var payload: EncodedBytes
    var outcome: Optional[EncodedEventOutcome]
    var occurred_at: UtcMillis

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[EventJournalId]()
        require_owned_capture[AggregateId]()
        require_owned_capture[EventId]()
        require_owned_capture[EventGroupId]()
        require_owned_capture[EventTag]()
        require_owned_capture[EncodedEventOutcome]()

    def stream(self) raises MemoryError -> JournalStream:
        return JournalStream(
            self.journal.try_clone(), self.aggregate.try_clone()
        )

    def try_clone(self) raises MemoryError -> Self:
        var outcome: Optional[EncodedEventOutcome] = None
        if self.outcome:
            outcome = self.outcome.value().try_clone()
        return Self(
            self.journal.try_clone(),
            self.aggregate.try_clone(),
            self.id.try_clone(),
            self.group.try_clone(),
            self.tag.try_clone(),
            self.version,
            self.payload.try_clone(),
            outcome^,
            self.occurred_at,
        )

    def equals(self, other: Self) -> Bool:
        if (
            self.journal != other.journal
            or self.aggregate != other.aggregate
            or self.id != other.id
            or self.group != other.group
            or self.tag != other.tag
            or self.version != other.version
            or not self.payload.equals(other.payload)
            or self.occurred_at != other.occurred_at
            or Bool(self.outcome) != Bool(other.outcome)
        ):
            return False
        if self.outcome:
            return self.outcome.value().equals(other.outcome.value())
        return True


@fieldwise_init
struct JournalEntry(Movable):
    var sequence: UInt64
    var event: EventEnvelope

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.sequence, self.event.try_clone())


@fieldwise_init
struct _DecisionEntry[tag: Int](Movable):
    var value: JournalEntry

    def take(deinit self) -> JournalEntry:
        return self.value^


@fieldwise_init
struct _DecisionTag[tag: Int](ImplicitlyCopyable):
    pass


@fieldwise_init
struct _StaleDecision(Movable):
    var cursor: JournalCursor


struct AppendDecision(Movable, UnsafeAuditedCapture):
    comptime Committed = 1
    comptime Duplicate = 2
    comptime ConflictingEventId = 3
    comptime CompactedEventId = 4
    comptime StaleCursor = 5
    var kind: Int
    var entry: Optional[JournalEntry]
    var actual: JournalCursor
    comptime Case = Variant[
        _DecisionEntry[1],
        _DecisionEntry[2],
        _DecisionTag[3],
        _DecisionTag[4],
        _StaleDecision,
    ]

    def __init__(out self, var value: Self.Case):
        self.entry = None
        self.actual = JournalCursor(0)
        if value.isa[_DecisionEntry[1]]():
            self.kind = Self.Committed
            self.entry = value^.unwrap[_DecisionEntry[1]]().take()
        elif value.isa[_DecisionEntry[2]]():
            self.kind = Self.Duplicate
            self.entry = value^.unwrap[_DecisionEntry[2]]().take()
        elif value.isa[_DecisionTag[3]]():
            self.kind = Self.ConflictingEventId
        elif value.isa[_DecisionTag[4]]():
            self.kind = Self.CompactedEventId
        else:
            self.kind = Self.StaleCursor
            self.actual = value^.unwrap[_StaleDecision]().cursor

    @staticmethod
    def committed(var entry: JournalEntry) -> Self:
        return Self(_DecisionEntry[1](entry^))

    @staticmethod
    def duplicate(var entry: JournalEntry) -> Self:
        return Self(_DecisionEntry[2](entry^))

    @staticmethod
    def conflicting_event_id() -> Self:
        return Self(_DecisionTag[3]())

    @staticmethod
    def compacted_event_id() -> Self:
        return Self(_DecisionTag[4]())

    @staticmethod
    def stale_cursor(actual: JournalCursor) -> Self:
        return Self(_StaleDecision(actual))

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[JournalEntry]()


struct EventInspection(Movable, UnsafeAuditedCapture):
    comptime Present = 1
    comptime Compacted = 2
    comptime Missing = 3
    var kind: Int
    var entry: Optional[JournalEntry]
    comptime Case = Variant[_DecisionEntry[1], _DecisionTag[2], _DecisionTag[3]]

    def __init__(out self, var value: Self.Case):
        self.entry = None
        if value.isa[_DecisionEntry[1]]():
            self.kind = Self.Present
            self.entry = value^.unwrap[_DecisionEntry[1]]().take()
        elif value.isa[_DecisionTag[2]]():
            self.kind = Self.Compacted
        else:
            self.kind = Self.Missing

    @staticmethod
    def present(var entry: JournalEntry) -> Self:
        return Self(_DecisionEntry[1](entry^))

    @staticmethod
    def compacted() -> Self:
        return Self(_DecisionTag[2]())

    @staticmethod
    def missing() -> Self:
        return Self(_DecisionTag[3]())

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[JournalEntry]()


@fieldwise_init
struct InvalidJournalReadLimit(Equatable, ImplicitlyCopyable, Writable):
    var value: Int

    def __eq__(self, other: Self) -> Bool:
        return self.value == other.value


struct JournalReadLimit(ImplicitlyCopyable):
    var _value: Int

    def __init__(out self, value: Int) raises InvalidJournalReadLimit:
        if value <= 0:
            raise InvalidJournalReadLimit(value)
        self._value = value

    def value(self) -> Int:
        return self._value
