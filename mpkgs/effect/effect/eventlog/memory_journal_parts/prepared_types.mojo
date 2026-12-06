"""Prepared journal metadata and closed append/inspection/read decisions."""
from std.utils import Variant
from ...memory.storage import MemoryError, PoolLease
from ...memory.buffer import PreparedValues
from ...core.encoded import EncodedBytes
from ..types import (
    EventJournalId,
    AggregateId,
    EventId,
    EventGroupId,
    EventTag,
    EventVersion,
    EventOutcomeKind,
    JournalStream,
    JournalCursor,
)
from ...time.duration import UtcMillis
from .types import MemoryJournalError, MemoryJournalCapacity


struct PreparedJournalError(Movable):
    var _arm: Variant[MemoryJournalError, MemoryError]

    def __init__(out self, var arm: Variant[MemoryJournalError, MemoryError]):
        self._arm = arm^

    @staticmethod
    def journal(var error: MemoryJournalError) -> Self:
        return Self(error^)

    @staticmethod
    def memory(error: MemoryError) -> Self:
        return Self(error.copy())

    def is_memory(self) -> Bool:
        return self._arm.isa[MemoryError]()

    def into_parts(deinit self) -> Variant[MemoryJournalError, MemoryError]:
        return self._arm^


@fieldwise_init
struct PreparedMemoryJournalCapacity(Movable):
    var journal: MemoryJournalCapacity
    var payloads: Int
    var bytes_per_payload: Int
    var bytes_per_identity: Int
    var pages: Int
    var entries_per_page: Int

    def validate(self) raises MemoryError:
        if (
            min(
                self.journal.streams,
                self.journal.entries_per_stream,
                self.journal.tombstones_per_stream,
            )
            < 1
        ):
            raise MemoryError(MemoryError.InvalidLayout)
        if (
            min(self.payloads, self.pages, self.entries_per_page) < 1
            or min(self.bytes_per_payload, self.bytes_per_identity) < 0
        ):
            raise MemoryError(MemoryError.InvalidLayout)

    def storage_bytes(self) raises MemoryError -> Int:
        from .prepared import PreparedMemoryEventJournal

        return PreparedMemoryEventJournal.storage_bytes(self)


@fieldwise_init
struct PreparedEventHeader(Movable):
    var journal: EventJournalId
    var aggregate: AggregateId
    var id: EventId
    var group: EventGroupId
    var tag: EventTag
    var version: EventVersion
    var occurred_at: UtcMillis

    def stream(self) raises MemoryError -> JournalStream:
        return JournalStream(
            self.journal.try_clone(), self.aggregate.try_clone()
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.journal.try_clone(),
            self.aggregate.try_clone(),
            self.id.try_clone(),
            self.group.try_clone(),
            self.tag.try_clone(),
            self.version,
            self.occurred_at,
        )

    def equals(self, other: Self) -> Bool:
        return (
            self.journal == other.journal
            and self.aggregate == other.aggregate
            and self.id == other.id
            and self.group == other.group
            and self.tag == other.tag
            and self.version == other.version
            and self.occurred_at == other.occurred_at
        )

    def check_identities(self, maximum: Int) raises MemoryError:
        for length in [
            self.journal.byte_length(),
            self.aggregate.byte_length(),
            self.id.byte_length(),
            self.group.byte_length(),
            self.tag.byte_length(),
        ]:
            if length > maximum:
                raise MemoryError(MemoryError.ValueTooLarge, length, maximum)


@fieldwise_init
struct PreparedEncodedEventOutcome(Movable):
    var kind: EventOutcomeKind
    var payload: EncodedBytes

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.kind, self.payload.try_clone())


@fieldwise_init
struct PreparedJournalEntry(Movable):
    var sequence: UInt64
    var header: PreparedEventHeader
    var payload: EncodedBytes
    var outcome: Optional[PreparedEncodedEventOutcome]

    def try_clone(self) raises MemoryError -> Self:
        var outcome: Optional[PreparedEncodedEventOutcome] = None
        if self.outcome:
            outcome = self.outcome.value().try_clone()
        return Self(
            self.sequence,
            self.header.try_clone(),
            self.payload.try_clone(),
            outcome^,
        )

    def matches(
        self,
        header: PreparedEventHeader,
        payload: EncodedBytes,
        outcome: Optional[PreparedEncodedEventOutcome],
    ) -> Bool:
        if (
            not self.header.equals(header)
            or not self.payload.equals(payload)
            or Bool(self.outcome) != Bool(outcome)
        ):
            return False
        if self.outcome:
            return (
                self.outcome.value().kind == outcome.value().kind
                and self.outcome.value().payload.equals(outcome.value().payload)
            )
        return True


@fieldwise_init
struct _Missing(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _Compacted(ImplicitlyCopyable):
    pass


struct PreparedEventInspection(Movable):
    var _arm: Variant[PreparedJournalEntry, _Compacted, _Missing]

    def __init__(
        out self, var arm: Variant[PreparedJournalEntry, _Compacted, _Missing]
    ):
        self._arm = arm^

    @staticmethod
    def present(var entry: PreparedJournalEntry) -> Self:
        return Self(entry^)

    @staticmethod
    def compacted() -> Self:
        return Self(_Compacted())

    @staticmethod
    def missing() -> Self:
        return Self(_Missing())

    def is_present(self) -> Bool:
        return self._arm.isa[PreparedJournalEntry]()

    def is_compacted(self) -> Bool:
        return self._arm.isa[_Compacted]()

    def is_missing(self) -> Bool:
        return self._arm.isa[_Missing]()

    def entry(
        self,
    ) -> ref[self._arm[PreparedJournalEntry]] PreparedJournalEntry:
        return self._arm[PreparedJournalEntry]

    def take_entry(deinit self) raises Self -> PreparedJournalEntry:
        if not self.is_present():
            raise self^
        return self._arm^.unwrap[PreparedJournalEntry]()


@fieldwise_init
struct _Committed(Movable):
    var entry: PreparedJournalEntry

    def take(deinit self) -> PreparedJournalEntry:
        return self.entry^


@fieldwise_init
struct _Duplicate(Movable):
    var entry: PreparedJournalEntry

    def take(deinit self) -> PreparedJournalEntry:
        return self.entry^


@fieldwise_init
struct _Conflicting(ImplicitlyCopyable):
    pass


@fieldwise_init
struct _Stale(ImplicitlyCopyable):
    var actual: JournalCursor


struct PreparedAppendDecision(Movable):
    var _arm: Variant[_Committed, _Duplicate, _Conflicting, _Compacted, _Stale]

    def __init__(
        out self,
        var arm: Variant[
            _Committed, _Duplicate, _Conflicting, _Compacted, _Stale
        ],
    ):
        self._arm = arm^

    @staticmethod
    def committed(var entry: PreparedJournalEntry) -> Self:
        return Self(_Committed(entry^))

    @staticmethod
    def duplicate(var entry: PreparedJournalEntry) -> Self:
        return Self(_Duplicate(entry^))

    @staticmethod
    def conflicting() -> Self:
        return Self(_Conflicting())

    @staticmethod
    def compacted() -> Self:
        return Self(_Compacted())

    @staticmethod
    def stale(actual: JournalCursor) -> Self:
        return Self(_Stale(actual))

    def is_committed(self) -> Bool:
        return self._arm.isa[_Committed]()

    def is_duplicate(self) -> Bool:
        return self._arm.isa[_Duplicate]()

    def is_conflicting(self) -> Bool:
        return self._arm.isa[_Conflicting]()

    def is_compacted(self) -> Bool:
        return self._arm.isa[_Compacted]()

    def is_stale(self) -> Bool:
        return self._arm.isa[_Stale]()

    def actual(self) -> Optional[JournalCursor]:
        if self.is_stale():
            return self._arm[_Stale].actual
        return None

    def entry(
        self,
    ) -> ref[
        origin_of(self._arm[_Committed].entry, self._arm[_Duplicate].entry)
    ] PreparedJournalEntry:
        if self.is_committed():
            return self._arm[_Committed].entry
        return self._arm[_Duplicate].entry

    def take_entry(deinit self) raises Self -> PreparedJournalEntry:
        if self.is_committed():
            return self._arm^.unwrap[_Committed]().take()
        if self.is_duplicate():
            return self._arm^.unwrap[_Duplicate]().take()
        raise self^


@fieldwise_init
struct PreparedJournalRead(Movable, Sized):
    var _entries: PoolLease[PreparedValues[PreparedJournalEntry]]
    var next: JournalCursor
    var has_more: Bool

    def __deinit__(deinit self):
        while len(self._entries.value()):
            _ = self._entries.value().pop()
        _ = self._entries^

    def __len__(self) -> Int:
        return len(self._entries.value())

    def entries(
        ref self,
    ) -> Span[
        mut=False,
        PreparedJournalEntry,
        PreparedValues[PreparedJournalEntry]._InteriorOrigin[
            origin_of(self._entries)
        ],
    ]:
        return self._entries.value().as_span()


@fieldwise_init
struct _Truncated(ImplicitlyCopyable):
    var boundary: JournalCursor


@fieldwise_init
struct _Ahead(ImplicitlyCopyable):
    var head: JournalCursor


struct PreparedJournalReadOutcome(Movable):
    var _arm: Variant[PreparedJournalRead, _Truncated, _Ahead]

    def __init__(
        out self, var arm: Variant[PreparedJournalRead, _Truncated, _Ahead]
    ):
        self._arm = arm^

    @staticmethod
    def complete(var page: PreparedJournalRead) -> Self:
        return Self(page^)

    @staticmethod
    def truncated(boundary: JournalCursor) -> Self:
        return Self(_Truncated(boundary))

    @staticmethod
    def ahead(head: JournalCursor) -> Self:
        return Self(_Ahead(head))

    def is_complete(self) -> Bool:
        return self._arm.isa[PreparedJournalRead]()

    def is_truncated(self) -> Bool:
        return self._arm.isa[_Truncated]()

    def is_ahead(self) -> Bool:
        return self._arm.isa[_Ahead]()

    def first_available(self) -> Optional[JournalCursor]:
        if self.is_truncated():
            return self._arm[_Truncated].boundary
        return None

    def head(self) -> Optional[JournalCursor]:
        if self.is_ahead():
            return self._arm[_Ahead].head
        return None

    def take_page(deinit self) raises Self -> PreparedJournalRead:
        if not self.is_complete():
            raise self^
        return self._arm^.unwrap[PreparedJournalRead]()
