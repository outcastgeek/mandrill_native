"""Atomic bounded journal with ID tombstones and authority-checked compaction."""
from std.utils.lock import BlockingSpinLock
from .types import (
    JournalError,
    JournalStream,
    JournalCursor,
    EventEnvelope,
    EventId,
    JournalEntry,
    AppendDecision,
    EventInspection,
)
from .journal import JournalRead, JournalReadOutcome, CompactionOutcome
from .provider import (
    JournalCompaction,
    JournalRequest,
    JournalResponse,
    AppendReceipt,
)
from ..runtime.poll import PendingOperation, RunContext
from ..core.outcome import Outcome, FailureReason, Defect, LibraryDefect
from .retention import (
    MemoryRetentionAuthority,
    CompactionPermit,
    _AuthorityGate,
    _validate,
)
from ..memory.storage import PreparedMemory, SharedSlot, MemoryError
from ..memory.buffer import PreparedValues
from ..core.capture import UnsafeAuditedCapture, require_owned_capture


@fieldwise_init
struct _IdLocation(Movable):
    var id: EventId
    var compacted: Bool
    var slot: Int


struct _Stream[entry_capacity: Int, tombstones: Int](
    Movable, UnsafeAuditedCapture
):
    var key: JournalStream
    var entries: Array[Optional[JournalEntry], Self.entry_capacity]
    var ids: Array[Optional[_IdLocation], Self.entry_capacity + Self.tombstones]
    var cursor: UInt64
    var first_available: UInt64
    var tombstone_count: Int

    def __init__(out self, var key: JournalStream):
        self.key = key^
        self.entries = Array[Optional[JournalEntry], Self.entry_capacity]()
        self.ids = Array[
            Optional[_IdLocation], Self.entry_capacity + Self.tombstones
        ]()
        self.cursor = 0
        self.first_available = 1
        self.tombstone_count = 0

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[JournalStream]()
        require_owned_capture[JournalEntry]()
        require_owned_capture[EventId]()


struct _JournalState[stream_capacity: Int, entries: Int, tombstones: Int](
    Movable, UnsafeAuditedCapture
):
    var lock: BlockingSpinLock
    var streams: Array[
        Optional[_Stream[Self.entries, Self.tombstones]], Self.stream_capacity
    ]

    def __init__(out self):
        comptime assert (
            Self.stream_capacity > 0
            and Self.entries > 0
            and Self.tombstones > 0
        ), "journal capacities must be positive"
        self.lock = BlockingSpinLock()
        self.streams = Array[
            Optional[_Stream[Self.entries, Self.tombstones]],
            Self.stream_capacity,
        ]()

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[JournalStream]()
        require_owned_capture[JournalEntry]()
        require_owned_capture[EventId]()


struct _JournalGate[
    streams: Int, entries: Int, tombstones: Int, origin: ImmOrigin
](Movable):
    var state: Pointer[
        _JournalState[Self.streams, Self.entries, Self.tombstones],
        MutUnsafeUntrackedOrigin,
    ]
    var owner: ImmPointer[
        SharedSlot[_JournalState[Self.streams, Self.entries, Self.tombstones]],
        Self.origin,
    ]
    var token: Int

    def __init__(
        out self,
        owner: ImmPointer[
            SharedSlot[
                _JournalState[Self.streams, Self.entries, Self.tombstones]
            ],
            Self.origin,
        ],
    ):
        self.owner = owner
        self.state = owner[]._unsafe_mut_pointer()
        var marker = 0
        self.token = Int(Pointer(to=marker)) | 1
        self.state[].lock.lock(self.token)

    def __deinit__(deinit self):
        _ = self.state[].lock.unlock(self.token)
        _ = self.owner[]._unsafe_index


def _stream_index[
    streams: Int, entries: Int, tombstones: Int
](
    state: _JournalState[streams, entries, tombstones], stream: JournalStream
) -> Int:
    for index in range(streams):
        if case .some(stored) = state.streams[index]:
            if stored.key.equals(stream):
                return index
    return -1


def _id_index[
    entries: Int, tombstones: Int
](stream: _Stream[entries, tombstones], id: EventId) -> Int:
    for index in range(entries + tombstones):
        if case .some(location) = stream.ids[index]:
            if location.id == id:
                return index
    return -1


def _copy_entry(entry: JournalEntry) raises JournalError -> JournalEntry:
    try:
        return entry.try_clone()
    except error:
        raise JournalError.memory(error)


struct FixedPreparedMemoryEventJournal[
    streams: Int,
    entries: Int,
    tombstones: Int,
    retention_streams: Int,
    consumers: Int,
](JournalCompaction, UnsafeAuditedCapture):
    comptime Error = JournalError
    comptime Operation = FixedMemoryJournalOperation[
        Self.streams,
        Self.entries,
        Self.tombstones,
        Self.retention_streams,
        Self.consumers,
    ]
    comptime Permit = CompactionPermit[Self.retention_streams, Self.consumers]
    comptime CompactionOperation = FixedMemoryCompactionOperation[
        Self.streams,
        Self.entries,
        Self.tombstones,
        Self.retention_streams,
        Self.consumers,
    ]
    var _state: SharedSlot[
        _JournalState[Self.streams, Self.entries, Self.tombstones]
    ]
    var _retention: MemoryRetentionAuthority[
        Self.retention_streams, Self.consumers
    ]

    def __init__(
        out self,
        var state: SharedSlot[
            _JournalState[Self.streams, Self.entries, Self.tombstones]
        ],
        var retention: MemoryRetentionAuthority[
            Self.retention_streams, Self.consumers
        ],
    ):
        self._state = state^
        self._retention = retention^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[JournalStream]()
        require_owned_capture[JournalEntry]()
        require_owned_capture[EventId]()

    @staticmethod
    def prepare(
        memory: PreparedMemory,
        var retention: MemoryRetentionAuthority[
            Self.retention_streams, Self.consumers
        ],
    ) raises MemoryError -> Self:
        return Self(
            memory.reserve[
                _JournalState[Self.streams, Self.entries, Self.tombstones]
            ]()
            .initialize(
                _JournalState[Self.streams, Self.entries, Self.tombstones]()
            )
            .share(),
            retention^,
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._state.try_clone(), self._retention.try_clone())

    def retention_authority(
        self,
    ) raises MemoryError -> MemoryRetentionAuthority[
        Self.retention_streams, Self.consumers
    ]:
        return self._retention.try_clone()

    def start(
        self, var request: JournalRequest
    ) raises MemoryError -> Self.Operation:
        return Self.Operation(
            self._state.try_clone(),
            self._retention.try_clone(),
            request^,
            False,
        )

    def start_compact(
        self, var permit: Self.Permit
    ) raises MemoryError -> Self.CompactionOperation:
        return Self.CompactionOperation(
            self._state.try_clone(), self._retention.try_clone(), permit^, False
        )

    def append(
        self, var event: EventEnvelope, expected: JournalCursor
    ) raises JournalError -> AppendDecision:
        var key: JournalStream
        try:
            key = event.stream()
        except error:
            raise JournalError.memory(error)
        var gate = _JournalGate(Pointer(to=self._state))
        var index = _stream_index(gate.state[], key)
        if index < 0:
            if expected.value() != 0:
                return AppendDecision.stale_cursor(JournalCursor(0))
            for offset in range(Self.streams):
                if not gate.state[].streams[offset]:
                    index = offset
                    break
            if index < 0:
                raise JournalError(JournalError.StreamCapacity)
        var entry_slot = 0
        var id_slot = 0
        var cursor = UInt64(0)
        if gate.state[].streams[index]:
            ref stream = gate.state[].streams[index].value()
            var known = _id_index(stream, event.id)
            if known >= 0:
                ref location = stream.ids[known].value()
                if location.compacted:
                    return AppendDecision.compacted_event_id()
                if (
                    location.slot < 0
                    or location.slot >= Self.entries
                    or not stream.entries[location.slot]
                ):
                    raise JournalError(JournalError.CorruptIndex)
                ref existing = stream.entries[location.slot].value()
                if existing.event.equals(event):
                    return AppendDecision.duplicate(_copy_entry(existing))
                return AppendDecision.conflicting_event_id()
            cursor = stream.cursor
            if expected.value() != cursor:
                return AppendDecision.stale_cursor(JournalCursor(cursor))
            entry_slot = -1
            id_slot = -1
            for offset in range(Self.entries):
                if not stream.entries[offset]:
                    entry_slot = offset
                    break
            if entry_slot < 0:
                raise JournalError(JournalError.EntryCapacity)
            for offset in range(Self.entries + Self.tombstones):
                if not stream.ids[offset]:
                    id_slot = offset
                    break
            if id_slot < 0:
                raise JournalError(JournalError.CorruptIndex)
        if cursor == UInt64.max:
            raise JournalError(JournalError.SequenceExhausted)
        var next = cursor + 1
        var echoed: EventEnvelope
        var id: EventId
        try:
            echoed = event.try_clone()
            id = event.id.try_clone()
        except error:
            raise JournalError.memory(error)
        # Every fallible retention completes before installing stream or entry.
        if not gate.state[].streams[index]:
            gate.state[].streams[index] = _Stream[
                Self.entries, Self.tombstones
            ](key^)
        var stream = Pointer(to=gate.state[].streams[index].value())
        stream[].entries[entry_slot] = JournalEntry(next, event^)
        stream[].ids[id_slot] = _IdLocation(id^, False, entry_slot)
        stream[].cursor = next
        _ = gate^
        return AppendDecision.committed(JournalEntry(next, echoed^))

    def inspect(
        self, key: JournalStream, id: EventId
    ) raises JournalError -> EventInspection:
        var gate = _JournalGate(Pointer(to=self._state))
        var index = _stream_index(gate.state[], key)
        if index < 0:
            return EventInspection.missing()
        ref stream = gate.state[].streams[index].value()
        var known = _id_index(stream, id)
        if known < 0:
            return EventInspection.missing()
        ref location = stream.ids[known].value()
        if location.compacted:
            return EventInspection.compacted()
        if (
            location.slot < 0
            or location.slot >= Self.entries
            or not stream.entries[location.slot]
        ):
            raise JournalError(JournalError.CorruptIndex)
        var entry = _copy_entry(stream.entries[location.slot].value())
        _ = gate^
        return EventInspection.present(entry^)

    def cursor(self, key: JournalStream) -> JournalCursor:
        var gate = _JournalGate(Pointer(to=self._state))
        var index = _stream_index(gate.state[], key)
        if index < 0:
            return JournalCursor(0)
        return JournalCursor(gate.state[].streams[index].value().cursor)

    def read(
        self,
        key: JournalStream,
        after: JournalCursor,
        limit: Int,
        output: PreparedMemory,
    ) raises JournalError -> JournalReadOutcome:
        if limit <= 0:
            raise JournalError(JournalError.InvalidLimit)
        var page: PreparedValues[JournalEntry]
        try:
            page = PreparedValues[JournalEntry](
                output, min(limit, Self.entries)
            )
        except error:
            raise JournalError.memory(error)
        var gate = _JournalGate(Pointer(to=self._state))
        var index = _stream_index(gate.state[], key)
        if index < 0:
            if after.value() != 0:
                return JournalReadOutcome.cursor_ahead(JournalCursor(0))
            return JournalReadOutcome.complete(JournalRead(page^, after, False))
        ref stream = gate.state[].streams[index].value()
        if after.value() > stream.cursor:
            return JournalReadOutcome.cursor_ahead(JournalCursor(stream.cursor))
        if after.value() < stream.first_available - 1:
            return JournalReadOutcome.history_truncated(
                JournalCursor(stream.first_available)
            )
        var cursor = after.value()
        while len(page) < min(limit, Self.entries):
            var selected = -1
            for offset in range(Self.entries):
                if case .some(entry) = stream.entries[offset]:
                    if entry.sequence > cursor:
                        if (
                            selected < 0
                            or entry.sequence
                            < stream.entries[selected].value().sequence
                        ):
                            selected = offset
            if selected < 0:
                break
            ref original = stream.entries[selected].value()
            if cursor == UInt64.max or original.sequence != cursor + 1:
                raise JournalError(JournalError.CorruptIndex)
            var copied = _copy_entry(original)
            try:
                page.append(copied^)
            except error:
                raise JournalError.memory(error)
            cursor = original.sequence
        var more = cursor < stream.cursor
        if more and len(page) == 0:
            raise JournalError(JournalError.CorruptIndex)
        _ = gate^
        return JournalReadOutcome.complete(
            JournalRead(page^, JournalCursor(cursor), more)
        )

    def compact(
        self, permit: CompactionPermit[Self.retention_streams, Self.consumers]
    ) raises JournalError -> CompactionOutcome:
        if (
            Int(permit._authority._unsafe_header)
            != Int(self._retention._state._unsafe_header)
            or permit._authority._unsafe_index
            != self._retention._state._unsafe_index
        ):
            raise JournalError(JournalError.WrongRetentionAuthority)
        var discarded = Array[Optional[JournalEntry], Self.entries]()
        var authority = _AuthorityGate(Pointer(to=permit._authority))
        try:
            _validate(authority.state[], permit.stream, permit.through)
        except error:
            raise JournalError(JournalError.Retention, error.code)
        var gate = _JournalGate(Pointer(to=self._state))
        var index = _stream_index(gate.state[], permit.stream)
        if index < 0:
            return CompactionOutcome(False, 0, JournalCursor(0))
        var stream = Pointer(to=gate.state[].streams[index].value())
        if permit.through.value() > stream[].cursor:
            raise JournalError(JournalError.CompactionBeyondHead)
        if permit.through.value() == UInt64.max:
            raise JournalError(JournalError.CompactionBoundaryExhausted)
        var boundary = permit.through.value() + 1
        if boundary <= stream[].first_available:
            return CompactionOutcome(
                False, 0, JournalCursor(stream[].first_available)
            )
        var count = 0
        for offset in range(Self.entries):
            if case .some(entry) = stream[].entries[offset]:
                if entry.sequence <= permit.through.value():
                    count += 1
        if count > Self.tombstones - stream[].tombstone_count:
            raise JournalError(JournalError.TombstoneCapacity)
        for offset in range(Self.entries):
            if case .some(entry) = stream[].entries[offset]:
                if entry.sequence <= permit.through.value():
                    var id = _id_index(stream[], entry.event.id)
                    if id < 0:
                        raise JournalError(JournalError.CorruptIndex)
        # Validation above completes before changing any retained history.
        for offset in range(Self.entries):
            if case .some(entry) = stream[].entries[offset]:
                if entry.sequence <= permit.through.value():
                    var id = _id_index(stream[], entry.event.id)
                    var changed = stream[].ids[id].take()
                    changed.compacted = True
                    stream[].ids[id] = changed^
                    discarded[offset] = stream[].entries[offset].take()
        stream[].tombstone_count += count
        stream[].first_available = boundary
        _ = gate^
        _ = authority^
        _ = discarded^
        return CompactionOutcome(True, count, JournalCursor(boundary))


@fieldwise_init
struct FixedMemoryJournalOperation[
    streams: Int,
    entries: Int,
    tombstones: Int,
    retention_streams: Int,
    consumers: Int,
](PendingOperation, UnsafeAuditedCapture):
    comptime A = JournalResponse
    comptime E = FailureReason[JournalError]
    var state: Optional[
        SharedSlot[_JournalState[Self.streams, Self.entries, Self.tombstones]]
    ]
    var retention: Optional[
        MemoryRetentionAuthority[Self.retention_streams, Self.consumers]
    ]
    var request: Optional[JournalRequest]
    var done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[JournalRequest]()
        require_owned_capture[JournalEntry]()

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[JournalResponse, Self.E]]:
        if self.done:
            return None
        self.done = True
        if context.interrupted():
            return Outcome[JournalResponse, Self.E].failure(
                Self.E.interrupted()
            )
        if not self.state or not self.retention or not self.request:
            return Outcome[JournalResponse, Self.E].failure(
                Self.E.expected(JournalError(JournalError.InputConsumed))
            )
        var journal = FixedPreparedMemoryEventJournal[
            Self.streams,
            Self.entries,
            Self.tombstones,
            Self.retention_streams,
            Self.consumers,
        ](self.state.take(), self.retention.take())
        var input = self.request.take()
        var result = JournalResponse(input.kind)
        try:
            if input.kind == JournalRequest.Append and input.event:
                result.receipt = AppendReceipt.decided(
                    journal.append(input.event.take(), input.expected)
                )
            elif (
                input.kind == JournalRequest.Inspect
                and input.stream
                and input.id
            ):
                result.inspection = journal.inspect(
                    input.stream.value(), input.id.value()
                )
            elif (
                input.kind == JournalRequest.Read
                and input.stream
                and input.output
            ):
                result.page = journal.read(
                    input.stream.value(),
                    input.after,
                    input.limit,
                    input.output.value(),
                )
            elif input.kind == JournalRequest.Cursor and input.stream:
                result.cursor_value = journal.cursor(input.stream.value())
            else:
                return Outcome[JournalResponse, Self.E].failure(
                    Self.E.expected(JournalError(JournalError.InputConsumed))
                )
            return Outcome[JournalResponse, Self.E].success(result^)
        except error:
            return Outcome[JournalResponse, Self.E].failure(
                Self.E.expected(error^)
            )


@fieldwise_init
struct FixedMemoryCompactionOperation[
    streams: Int,
    entries: Int,
    tombstones: Int,
    retention_streams: Int,
    consumers: Int,
](PendingOperation, UnsafeAuditedCapture):
    comptime A = CompactionOutcome
    comptime E = FailureReason[JournalError]
    var state: Optional[
        SharedSlot[_JournalState[Self.streams, Self.entries, Self.tombstones]]
    ]
    var retention: Optional[
        MemoryRetentionAuthority[Self.retention_streams, Self.consumers]
    ]
    var permit: Optional[
        CompactionPermit[Self.retention_streams, Self.consumers]
    ]
    var done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[JournalEntry]()
        require_owned_capture[JournalStream]()

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[CompactionOutcome, Self.E]]:
        if self.done:
            return None
        self.done = True
        if context.interrupted():
            return Outcome[CompactionOutcome, Self.E].failure(
                Self.E.interrupted()
            )
        if not self.state or not self.retention or not self.permit:
            return Outcome[CompactionOutcome, Self.E].failure(
                Self.E.expected(JournalError(JournalError.InputConsumed))
            )
        var journal = FixedPreparedMemoryEventJournal[
            Self.streams,
            Self.entries,
            Self.tombstones,
            Self.retention_streams,
            Self.consumers,
        ](self.state.take(), self.retention.take())
        try:
            return Outcome[CompactionOutcome, Self.E].success(
                journal.compact(self.permit.value())
            )
        except error:
            return Outcome[CompactionOutcome, Self.E].failure(
                Self.E.expected(error^)
            )


# Preserve the fixed-capacity module API.
comptime PreparedMemoryEventJournal = FixedPreparedMemoryEventJournal
comptime MemoryJournalOperation = FixedMemoryJournalOperation
comptime MemoryCompactionOperation = FixedMemoryCompactionOperation
