"""The source ordinary journal: logical bounds with R-grown owned storage."""
from std.utils import Variant
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from .types import MemoryJournalCapacity, MemoryJournalError, JournalReadLimit
from .retention import (
    MemoryRetentionAuthority,
    CompactionPermit,
    RetentionError,
)
from ..types import (
    JournalStream,
    JournalCursor,
    EventId,
    EventEnvelope,
    JournalEntry,
    AppendDecision,
    EventInspection,
)
from ..journal import JournalRead, JournalReadOutcome, CompactionOutcome
from ..provider import (
    JournalCompaction,
    JournalRequest,
    JournalResponse,
    AppendReceipt,
)
from ...memory.storage import PreparedMemory, MemoryError, SharedSlot
from ...memory.buffer import PreparedValues
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.outcome import (
    Outcome,
    FailureReason,
    Refusal,
    Defect,
    LibraryDefect,
)
from ...runtime.poll import PendingOperation, RunContext


def _reserve_geometric[
    T: Movable & Deinitable
](
    mut values: PreparedValues[T], memory: PreparedMemory, required: Int
) raises MemoryError:
    if required < 0:
        raise MemoryError(MemoryError.InvalidRange)
    var cap = values.capacity()
    if required <= cap:
        return
    var doubled = cap * 2 if cap <= Int.max // 2 else required
    var target = max(required, doubled)
    if target > required:
        try:
            values.reserve_capacity(memory, target)
            return
        except:
            pass
    values.reserve_capacity(memory, required)


@fieldwise_init
struct _Location(Movable):
    var id: EventId
    var index: Int
    var compacted: Bool


@fieldwise_init
struct _Stream(Movable):
    var key: JournalStream
    var entries: PreparedValues[JournalEntry]
    var ids: PreparedValues[_Location]
    var cursor: UInt64
    var first_available: UInt64
    var tombstones: Int

    @staticmethod
    def new(
        var key: JournalStream, memory: PreparedMemory
    ) raises MemoryError -> Self:
        return Self(
            key^,
            PreparedValues[JournalEntry](memory, 0),
            PreparedValues[_Location](memory, 0),
            0,
            1,
            0,
        )

    def find(self, id: EventId) -> Int:
        for index in range(len(self.ids)):
            if self.ids.as_span()[index].id == id:
                return index
        return -1


struct _State(Movable):
    var gate: BlockingSpinLock
    var streams: PreparedValues[_Stream]
    var memory: PreparedMemory
    var capacity: MemoryJournalCapacity

    def __init__(
        out self, capacity: MemoryJournalCapacity, memory: PreparedMemory
    ) raises MemoryError:
        self.gate = BlockingSpinLock()
        self.streams = PreparedValues[_Stream](memory, 0)
        self.memory = memory.try_clone()
        self.capacity = capacity

    def find(self, stream: JournalStream) -> Int:
        for index in range(len(self.streams)):
            if self.streams.as_span()[index].key.equals(stream):
                return index
        return -1


@fieldwise_init
struct MemoryEventJournal(JournalCompaction, UnsafeAuditedCapture):
    comptime Error = MemoryJournalError
    comptime Operation = MemoryJournalOperation
    comptime Permit = CompactionPermit
    comptime CompactionOperation = MemoryCompactionOperation
    var _state: SharedSlot[_State]
    var _retention: MemoryRetentionAuthority

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[JournalStream]()
        require_owned_capture[JournalEntry]()
        require_owned_capture[EventId]()

    @staticmethod
    def new(
        capacity: MemoryJournalCapacity, memory: PreparedMemory
    ) raises MemoryError -> Self:
        var state = (
            memory.reserve[_State]()
            .initialize(_State(capacity, memory))
            .share()
        )
        return Self(state^, MemoryRetentionAuthority.new(memory))

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._state.try_clone(), self._retention.try_clone())

    def retention_authority(
        self,
    ) raises MemoryError -> MemoryRetentionAuthority:
        return self._retention.try_clone()

    def start(
        self, var request: JournalRequest
    ) raises MemoryError -> MemoryJournalOperation:
        return MemoryJournalOperation(self.try_clone(), request^, False)

    def start_compact(
        self, var permit: CompactionPermit
    ) raises MemoryError -> MemoryCompactionOperation:
        return MemoryCompactionOperation(self.try_clone(), permit^, False)

    def compact(
        self, permit: CompactionPermit
    ) raises Variant[MemoryJournalError, MemoryError] -> CompactionOutcome:
        if (
            permit._authority._unsafe_header
            != self._retention._state._unsafe_header
            or permit._authority._unsafe_index
            != self._retention._state._unsafe_index
        ):
            raise MemoryJournalError.wrong_retention_authority()
        var retired = PreparedValues[JournalEntry]()
        var authority = permit._authority._unsafe_mut_pointer()
        var result: CompactionOutcome
        with BlockingScopedLock(authority[].gate):
            result = self._compact_authorized(permit, retired)
        # Application payload owners retire after both authority and journal gates.
        _ = retired^
        return result

    def _compact_authorized(
        self,
        permit: CompactionPermit,
        mut retired: PreparedValues[JournalEntry],
    ) raises Variant[MemoryJournalError, MemoryError] -> CompactionOutcome:
        try:
            permit._authority.value().validate(permit.stream, permit.through)
        except error:
            raise Variant[MemoryJournalError, MemoryError](
                MemoryJournalError.retention(error)
            )
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(state[].gate):
            return self._compact_locked(
                state[], permit.stream, permit.through, retired
            )

    def _compact_locked(
        self,
        mut state: _State,
        key: JournalStream,
        through: JournalCursor,
        mut retired: PreparedValues[JournalEntry],
    ) raises Variant[MemoryJournalError, MemoryError] -> CompactionOutcome:
        var index = state.find(key)
        if index < 0:
            return CompactionOutcome(False, 0, JournalCursor(0))
        ref stream = state.streams._unsafe_at(index)
        if through.value() > stream.cursor:
            raise MemoryJournalError.compaction_beyond_head()
        if through.value() == UInt64.max:
            raise MemoryJournalError.compaction_boundary_exhausted()
        var boundary = through.value() + 1
        if boundary <= stream.first_available:
            return CompactionOutcome(False, 0, JournalCursor(0))
        var count = 0
        while (
            count < len(stream.entries)
            and stream.entries.as_span()[count].sequence <= through.value()
        ):
            count += 1
        if count > state.capacity.tombstones_per_stream - stream.tombstones:
            raise MemoryJournalError.tombstone_capacity()
        # Complete every fallible admission and index check before detaching any entry.
        for offset in range(len(stream.entries)):
            var location = stream.find(
                stream.entries.as_span()[offset].event.id
            )
            if location < 0:
                raise MemoryJournalError.corrupt_index()
        retired.reserve_capacity(state.memory, count)
        for _ in range(count):
            var first = stream.entries.pop_front()
            var entry = first.take()
            var location = stream.find(entry.event.id)
            ref identity = stream.ids._unsafe_at(location)
            identity.compacted = True
            identity.index = -1
            retired._unsafe_append_reserved(entry^)
        for offset in range(len(stream.entries)):
            var location = stream.find(
                stream.entries.as_span()[offset].event.id
            )
            stream.ids._unsafe_at(location).index = offset
        stream.tombstones += count
        stream.first_available = boundary
        return CompactionOutcome(True, count, JournalCursor(boundary))

    def append(
        self, var event: EventEnvelope, expected: JournalCursor
    ) raises Variant[MemoryJournalError, MemoryError] -> AppendDecision:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(state[].gate):
            return self._append_locked(state[], event^, expected)

    def _append_locked(
        self,
        mut state: _State,
        var event: EventEnvelope,
        expected: JournalCursor,
    ) raises Variant[MemoryJournalError, MemoryError] -> AppendDecision:
        var key = event.stream()
        var index = state.find(key)
        if index < 0:
            if expected.value() != 0:
                return AppendDecision.stale_cursor(JournalCursor(0))
            if len(state.streams) >= state.capacity.streams:
                raise MemoryJournalError.stream_capacity()
            var stream = _Stream.new(key^, state.memory)
            var echoed = event.try_clone()
            var id = event.id.try_clone()
            stream.entries.reserve_capacity(state.memory, 1)
            stream.ids.reserve_capacity(state.memory, 1)
            _reserve_geometric(
                state.streams, state.memory, len(state.streams) + 1
            )
            stream.ids.append(_Location(id^, 0, False))
            stream.entries.append(JournalEntry(1, event^))
            stream.cursor = 1
            state.streams.append(stream^)
            return AppendDecision.committed(JournalEntry(1, echoed^))
        ref stream = state.streams._unsafe_at(index)
        var known = stream.find(event.id)
        if known >= 0:
            ref location = stream.ids.as_span()[known]
            if location.compacted:
                return AppendDecision.compacted_event_id()
            if location.index < 0 or location.index >= len(stream.entries):
                raise MemoryJournalError.corrupt_index()
            ref prior = stream.entries.as_span()[location.index]
            if prior.event.equals(event):
                return AppendDecision.duplicate(prior.try_clone())
            return AppendDecision.conflicting_event_id()
        if expected.value() != stream.cursor:
            return AppendDecision.stale_cursor(JournalCursor(stream.cursor))
        if len(stream.entries) >= state.capacity.entries_per_stream:
            raise MemoryJournalError.entry_capacity()
        if stream.cursor == UInt64.max:
            raise MemoryJournalError.sequence_exhausted()
        var next = stream.cursor + 1
        var echoed = event.try_clone()
        var id = event.id.try_clone()
        _reserve_geometric(
            stream.entries, state.memory, len(stream.entries) + 1
        )
        _reserve_geometric(stream.ids, state.memory, len(stream.ids) + 1)
        stream.ids.append(_Location(id^, len(stream.entries), False))
        stream.entries.append(JournalEntry(next, event^))
        stream.cursor = next
        return AppendDecision.committed(JournalEntry(next, echoed^))

    def inspect(
        self, key: JournalStream, id: EventId
    ) raises Variant[MemoryJournalError, MemoryError] -> EventInspection:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(state[].gate):
            return self._inspect_locked(state[], key, id)

    def _inspect_locked(
        self, mut state: _State, key: JournalStream, id: EventId
    ) raises Variant[MemoryJournalError, MemoryError] -> EventInspection:
        var index = state.find(key)
        if index < 0:
            return EventInspection.missing()
        ref stream = state.streams.as_span()[index]
        var known = stream.find(id)
        if known < 0:
            return EventInspection.missing()
        ref location = stream.ids.as_span()[known]
        if location.compacted:
            return EventInspection.compacted()
        if location.index < 0 or location.index >= len(stream.entries):
            raise MemoryJournalError.corrupt_index()
        return EventInspection.present(
            stream.entries.as_span()[location.index].try_clone()
        )

    def cursor(self, key: JournalStream) -> JournalCursor:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(state[].gate):
            var index = state[].find(key)
            return JournalCursor(
                0 if index < 0 else state[].streams.as_span()[index].cursor
            )

    def read(
        self,
        key: JournalStream,
        after: JournalCursor,
        limit: JournalReadLimit,
        output: PreparedMemory,
    ) raises MemoryError -> JournalReadOutcome:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(state[].gate):
            var index = state[].find(key)
            if index < 0:
                if after.value() != 0:
                    return JournalReadOutcome.cursor_ahead(JournalCursor(0))
                return JournalReadOutcome.complete(
                    JournalRead(
                        PreparedValues[JournalEntry](output, 0), after, False
                    )
                )
            ref stream = state[].streams.as_span()[index]
            if after.value() > stream.cursor:
                return JournalReadOutcome.cursor_ahead(
                    JournalCursor(stream.cursor)
                )
            if after.value() < stream.first_available - 1:
                return JournalReadOutcome.history_truncated(
                    JournalCursor(stream.first_available)
                )
            var start = 0
            while (
                start < len(stream.entries)
                and stream.entries.as_span()[start].sequence <= after.value()
            ):
                start += 1
            var count = min(limit.value(), len(stream.entries) - start)
            var entries = PreparedValues[JournalEntry](output, count)
            for offset in range(count):
                entries.append(
                    stream.entries.as_span()[start + offset].try_clone()
                )
            var next = after if count == 0 else JournalCursor(
                entries.as_span()[count - 1].sequence
            )
            return JournalReadOutcome.complete(
                JournalRead(entries^, next, len(stream.entries) - start > count)
            )


@fieldwise_init
struct MemoryJournalOperation(PendingOperation, UnsafeAuditedCapture):
    comptime A = JournalResponse
    comptime E = FailureReason[MemoryJournalError]
    var journal: MemoryEventJournal
    var request: Optional[JournalRequest]
    var done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[MemoryEventJournal]()
        require_owned_capture[JournalRequest]()

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        pass

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.done:
            return None
        self.done = True
        if context.interrupted():
            return Outcome[Self.A, Self.E].failure(self.cancelled())
        if not self.request:
            return Outcome[Self.A, Self.E].failure(
                Self.E.expected(MemoryJournalError.input_consumed())
            )
        var request = self.request.take()
        var response = JournalResponse(request.kind)
        if request.kind == JournalRequest.Append and request.event:
            try:
                var decision = self.journal.append(
                    request.event.take(), request.expected
                )
                response.receipt = AppendReceipt.decided(decision^)
            except error:
                if error.isa[MemoryJournalError]():
                    return Outcome[Self.A, Self.E].failure(
                        Self.E.expected(error[MemoryJournalError])
                    )
                return Outcome[Self.A, Self.E].failure(
                    Self.E.refused(Refusal.from_memory(error[MemoryError]))
                )
        elif (
            request.kind == JournalRequest.Inspect
            and request.stream
            and request.id
        ):
            try:
                response.inspection = self.journal.inspect(
                    request.stream.value(), request.id.value()
                )
            except error:
                if error.isa[MemoryJournalError]():
                    return Outcome[Self.A, Self.E].failure(
                        Self.E.expected(error[MemoryJournalError])
                    )
                return Outcome[Self.A, Self.E].failure(
                    Self.E.refused(Refusal.from_memory(error[MemoryError]))
                )
        elif (
            request.kind == JournalRequest.Read
            and request.stream
            and request.output
            and request.limit > 0
        ):
            var limit: JournalReadLimit
            try:
                limit = JournalReadLimit(request.limit)
            except invalid:
                return Outcome[Self.A, Self.E].failure(
                    Self.E.defected(
                        Defect.library(LibraryDefect.MissingInterpreterOutcome)
                    )
                )
            try:
                response.page = self.journal.read(
                    request.stream.value(),
                    request.after,
                    limit,
                    request.output.value(),
                )
            except error:
                return Outcome[Self.A, Self.E].failure(
                    Self.E.refused(Refusal.from_memory(error))
                )
        elif request.kind == JournalRequest.Cursor and request.stream:
            response.cursor_value = self.journal.cursor(request.stream.value())
        else:
            return Outcome[Self.A, Self.E].failure(
                Self.E.defected(
                    Defect.library(LibraryDefect.MissingInterpreterOutcome)
                )
            )
        return Outcome[Self.A, Self.E].success(response^)


@fieldwise_init
struct MemoryCompactionOperation(PendingOperation, UnsafeAuditedCapture):
    comptime A = CompactionOutcome
    comptime E = FailureReason[MemoryJournalError]
    var journal: MemoryEventJournal
    var permit: Optional[CompactionPermit]
    var done: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[MemoryEventJournal]()

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        pass

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.done:
            return None
        self.done = True
        if context.interrupted():
            return Outcome[Self.A, Self.E].failure(self.cancelled())
        if not self.permit:
            return Outcome[Self.A, Self.E].failure(
                Self.E.expected(.input_consumed())
            )
        var permit = self.permit.take()
        try:
            return Outcome[Self.A, Self.E].success(self.journal.compact(permit))
        except error:
            if error.isa[MemoryJournalError]():
                return Outcome[Self.A, Self.E].failure(
                    Self.E.expected(error[MemoryJournalError])
                )
            return Outcome[Self.A, Self.E].failure(
                Self.E.refused(Refusal.from_memory(error[MemoryError]))
            )
