"""Prepared volatile journal: actual stream, payload and retained-page pools."""
from std.sys import size_of, align_of
from std.utils.lock import BlockingScopedLock
from ...memory.storage import (
    CACHE_LINE_ALIGNMENT,
    PreparedMemory,
    MemoryPlan,
    Partition,
    RegionKey,
    SharedSlot,
    WeakSlot,
    SlotPool,
    PoolLease,
    Reservation,
    MemoryError,
    _checked_add,
    _checked_mul,
    _aligned,
    _record,
)
from ...memory.buffer import PreparedValues
from ...encoding.bytes import (
    PreparedBytes,
    PreparedBytePool,
    ByteBuffer,
    SharedPreparedBytes,
)
from ...cache.index import _prepare_rows, _row_bytes
from ...core.encoded import EncodedBytes
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ..types import JournalCursor, JournalStream, EventId, EventOutcomeKind
from .types import MemoryJournalError
from .retention import MemoryRetentionAuthority, CompactionPermit
from ..journal import CompactionOutcome
from .prepared_types import (
    PreparedJournalError,
    PreparedMemoryJournalCapacity,
    PreparedEventHeader,
    PreparedEncodedEventOutcome,
    PreparedJournalEntry,
    PreparedAppendDecision,
    PreparedEventInspection,
    PreparedJournalRead,
    PreparedJournalReadOutcome,
)
from .prepared_state import (
    PreparedState,
    PreparedStream,
    StreamRecord,
    IdentityRecord,
)


struct _Streams:
    pass


struct _Entries:
    pass


struct _Identities:
    pass


struct _Directory:
    pass


struct _Payloads:
    pass


struct _PayloadBytes:
    pass


struct _Pages:
    pass


@fieldwise_init
struct PreparedEventAppend(Movable):
    var owner: WeakSlot[PreparedState]
    var _payload: PreparedBytes
    var _outcome: Optional[PreparedBytes]
    var payload_header: Reservation[PreparedBytes]
    var outcome_header: Optional[Reservation[PreparedBytes]]

    def payload_mut(ref self) -> ref[self] PreparedBytes:
        return self._payload

    def has_outcome(self) -> Bool:
        return Bool(self._outcome)

    def outcome_mut(ref self) -> ref[self._outcome.value()] PreparedBytes:
        return self._outcome.value()

    def extend_payload(
        mut self, bytes: Span[mut=False, UInt8, _]
    ) raises MemoryError:
        self._payload.extend(bytes)

    def extend_outcome(
        mut self, bytes: Span[mut=False, UInt8, _]
    ) raises MemoryError:
        if not self._outcome:
            raise MemoryError(MemoryError.UnsupportedRunContract)
        self._outcome.value().extend(bytes)

    def payload(ref self) -> Span[mut=False, UInt8, origin_of(self._payload)]:
        return self._payload.as_span()

    def into_parts(
        deinit self,
    ) -> Tuple[
        WeakSlot[PreparedState],
        PreparedBytes,
        Optional[PreparedBytes],
        Reservation[PreparedBytes],
        Optional[Reservation[PreparedBytes]],
    ]:
        return (
            self.owner^,
            self._payload^,
            self._outcome^,
            self.payload_header^,
            self.outcome_header^,
        )


@fieldwise_init
struct PreparedMemoryEventJournal(Movable, UnsafeAuditedCapture):
    var _state: SharedSlot[PreparedState]
    var _streams: SlotPool[PreparedStream]
    var _payloads: PreparedBytePool
    var _pages: SlotPool[PreparedValues[PreparedJournalEntry]]
    var _retention: MemoryRetentionAuthority
    var _controls: PreparedMemory
    var _identity_bytes: Int
    var _page_width: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[PreparedState]()
        require_owned_capture[PreparedJournalEntry]()
        require_owned_capture[MemoryRetentionAuthority]()

    @staticmethod
    def storage_bytes(
        capacity: PreparedMemoryJournalCapacity,
    ) raises MemoryError -> Int:
        capacity.validate()
        var count = capacity.journal.streams
        var identities = _checked_add(
            capacity.journal.entries_per_stream,
            capacity.journal.tombstones_per_stream,
        )
        var total = PreparedMemory.storage_bytes(0, 0)
        total = _checked_add(
            _aligned(total, CACHE_LINE_ALIGNMENT),
            Partition[_Entries](
                count,
                _checked_mul(
                    capacity.journal.entries_per_stream,
                    size_of[PreparedJournalEntry](),
                ),
            ).storage_bytes(),
        )
        total = _checked_add(
            _aligned(total, CACHE_LINE_ALIGNMENT),
            Partition[_Identities](
                count, _checked_mul(identities, size_of[IdentityRecord]())
            ).storage_bytes(),
        )
        total = _checked_add(
            _aligned(total, CACHE_LINE_ALIGNMENT),
            Partition[_Streams](
                count, size_of[PreparedStream]()
            ).storage_bytes(),
        )
        total = _checked_add(
            _aligned(total, CACHE_LINE_ALIGNMENT),
            Partition[_Directory](
                1, _checked_mul(count, size_of[StreamRecord]())
            ).storage_bytes(),
        )
        total = _checked_add(
            _aligned(total, CACHE_LINE_ALIGNMENT),
            Partition[_PayloadBytes](
                capacity.payloads, capacity.bytes_per_payload
            ).storage_bytes(),
        )
        total = _checked_add(
            _aligned(total, CACHE_LINE_ALIGNMENT),
            Partition[_Payloads](
                capacity.payloads, size_of[ByteBuffer]()
            ).storage_bytes(),
        )
        return _checked_add(
            _aligned(total, CACHE_LINE_ALIGNMENT),
            _row_bytes[PreparedJournalEntry](
                capacity.pages, capacity.entries_per_page
            ),
        )

    @staticmethod
    def prepare(
        plan: MemoryPlan,
        controls: PreparedMemory,
        capacity: PreparedMemoryJournalCapacity,
    ) raises MemoryError -> Self:
        _ = Self.storage_bytes(capacity)
        var count = capacity.journal.streams
        var width = capacity.journal.entries_per_stream
        var ids = _checked_add(width, capacity.journal.tombstones_per_stream)
        var entry_region = plan.partition(
            Partition[_Entries](
                count, _checked_mul(width, size_of[PreparedJournalEntry]())
            )
        )
        var entry_memory = entry_region.select(
            RegionKey[_Entries]()
        ).try_clone()
        var id_region = plan.partition(
            Partition[_Identities](
                count, _checked_mul(ids, size_of[IdentityRecord]())
            )
        )
        var id_memory = id_region.select(RegionKey[_Identities]()).try_clone()

        def initialize(
            index: Int,
        ) raises MemoryError {
            entry_memory, id_memory, width, ids
        } -> PreparedStream:
            return PreparedStream(
                PreparedValues[PreparedJournalEntry](entry_memory, width),
                PreparedValues[IdentityRecord](id_memory, ids),
                0,
                0,
                1,
            )

        var streams = plan.partition(
            Partition[_Streams](count, size_of[PreparedStream]())
        ).prepare_pool[PreparedStream](initialize)
        var directory = plan.partition(
            Partition[_Directory](
                1, _checked_mul(count, size_of[StreamRecord]())
            )
        )
        var values = PreparedValues[StreamRecord](
            directory.select(RegionKey[_Directory]()), count
        )
        var state = (
            controls.reserve[PreparedState]()
            .initialize(PreparedState(values^))
            .share()
        )
        var payload_memory = plan.partition(
            Partition[_PayloadBytes](
                capacity.payloads, capacity.bytes_per_payload
            )
        )
        var payloads = PreparedBytePool(
            plan.partition(
                Partition[_Payloads](capacity.payloads, size_of[ByteBuffer]())
            ),
            payload_memory.select(RegionKey[_PayloadBytes]()),
            controls,
            capacity.bytes_per_payload,
        )
        var pages = _prepare_rows[PreparedJournalEntry, _Pages](
            plan, capacity.pages, capacity.entries_per_page
        )
        return Self(
            state^,
            streams^,
            payloads^,
            pages^,
            MemoryRetentionAuthority.new(controls),
            controls.try_clone(),
            capacity.bytes_per_identity,
            capacity.entries_per_page,
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self._state.try_clone(),
            self._streams.try_clone(),
            self._payloads.try_clone(),
            self._pages.try_clone(),
            self._retention.try_clone(),
            self._controls.try_clone(),
            self._identity_bytes,
            self._page_width,
        )

    def retention_authority(
        self,
    ) raises MemoryError -> MemoryRetentionAuthority:
        return self._retention.try_clone()

    def reserve_append(
        self, with_outcome: Bool
    ) raises PreparedJournalError -> PreparedEventAppend:
        try:
            var owner = self._state.downgrade()
            var payload = self._payloads.checkout()
            var header = self._controls.reserve[PreparedBytes]()
            var outcome: Optional[PreparedBytes] = None
            var outcome_header: Optional[Reservation[PreparedBytes]] = None
            if with_outcome:
                outcome = self._payloads.checkout()
                outcome_header = self._controls.reserve[PreparedBytes]()
            return PreparedEventAppend(
                owner^, payload^, outcome^, header^, outcome_header^
            )
        except error:
            raise PreparedJournalError.memory(error)

    def append_prepared(
        self,
        var header: PreparedEventHeader,
        expected: JournalCursor,
        var bytes: PreparedEventAppend,
        kind: Optional[EventOutcomeKind],
    ) raises PreparedJournalError -> PreparedAppendDecision:
        if (
            bytes.owner._unsafe_header != self._state._unsafe_header
            or bytes.owner._unsafe_index != self._state._unsafe_index
            or bytes.owner._unsafe_generation
            != _record(
                self._state._unsafe_header, self._state._unsafe_index
            )[].generation
        ):
            raise PreparedJournalError.memory(
                MemoryError(MemoryError.UnsupportedRunContract)
            )
        if kind and not bytes.has_outcome():
            raise PreparedJournalError.memory(
                MemoryError(MemoryError.UnsupportedRunContract)
            )
        var _, payload, outcome, payload_header, outcome_header = (
            bytes^.into_parts()
        )
        var encoded = EncodedBytes(
            SharedPreparedBytes(
                unsafe_bytes=payload_header^.initialize(payload^).share()
            )
        )
        var encoded_outcome: Optional[PreparedEncodedEventOutcome] = None
        if kind:
            var value = outcome.take()
            var selected = outcome_header.take()
            encoded_outcome = PreparedEncodedEventOutcome(
                kind.value(),
                EncodedBytes(
                    SharedPreparedBytes(
                        unsafe_bytes=selected^.initialize(value^).share()
                    )
                ),
            )
        var key: JournalStream
        try:
            key = header.stream()
        except error:
            raise PreparedJournalError.memory(error)
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            var position = state[].stream_position(key)
            if position >= 0:
                return self._append_existing(
                    state[].streams._unsafe_at(position).stream.value(),
                    header^,
                    expected,
                    encoded^,
                    encoded_outcome^,
                )
            if expected.value() != 0:
                return .stale(JournalCursor(0))
            if len(state[].streams) == state[].streams.capacity():
                raise PreparedJournalError.journal(.stream_capacity())
            var stream: PoolLease[PreparedStream]
            try:
                stream = self._streams.try_checkout()
            except error:
                raise PreparedJournalError.memory(error)
            var decision = self._append_existing(
                stream.value(), header^, expected, encoded^, encoded_outcome^
            )
            # Fixed directory capacity was checked before the stream mutation.
            state[].streams._unsafe_append_reserved(StreamRecord(key^, stream^))
            return decision^

    def _append_existing(
        self,
        mut stream: PreparedStream,
        var header: PreparedEventHeader,
        expected: JournalCursor,
        var payload: EncodedBytes,
        var outcome: Optional[PreparedEncodedEventOutcome],
    ) raises PreparedJournalError -> PreparedAppendDecision:
        var known = stream.id_position(header.id)
        if known >= 0:
            ref location = stream.identities.as_span()[known]
            if location.compacted:
                return .compacted()
            var position = stream.entry_position(location.sequence)
            if position < 0:
                raise PreparedJournalError.journal(.corrupt_index())
            ref entry = stream.entries.as_span()[position]
            if entry.matches(header, payload, outcome):
                try:
                    return .duplicate(entry.try_clone())
                except error:
                    raise PreparedJournalError.memory(error)
            return .conflicting()
        if expected.value() != stream.cursor:
            return .stale(JournalCursor(stream.cursor))
        if len(stream.entries) == stream.entries.capacity():
            raise PreparedJournalError.journal(.entry_capacity())
        if len(stream.identities) == stream.identities.capacity():
            raise PreparedJournalError.journal(.corrupt_index())
        if expected.value() == UInt64.max:
            raise PreparedJournalError.journal(.sequence_exhausted())
        var next = expected.value() + 1
        var entry: PreparedJournalEntry
        var echoed: PreparedJournalEntry
        var id: EventId
        try:
            header.check_identities(self._identity_bytes)
            id = header.id.try_clone()
            entry = PreparedJournalEntry(next, header^, payload^, outcome^)
            echoed = entry.try_clone()
        except error:
            raise PreparedJournalError.memory(error)
        stream.entries._unsafe_append_reserved(entry^)
        stream.identities._unsafe_append_reserved(
            IdentityRecord(id^, next, False)
        )
        stream.cursor = next
        return .committed(echoed^)

    def inspect_prepared(
        self, key: JournalStream, id: EventId
    ) raises PreparedJournalError -> PreparedEventInspection:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            var position = state[].stream_position(key)
            if position < 0:
                return .missing()
            ref stream = state[].streams._unsafe_at(position).stream.value()
            var known = stream.id_position(id)
            if known < 0:
                return .missing()
            ref location = stream.identities.as_span()[known]
            if location.compacted:
                return .compacted()
            var entry = stream.entry_position(location.sequence)
            if entry < 0:
                raise PreparedJournalError.journal(.corrupt_index())
            try:
                return .present(stream.entries.as_span()[entry].try_clone())
            except error:
                raise PreparedJournalError.memory(error)

    def cursor_prepared(self, key: JournalStream) -> JournalCursor:
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            var position = state[].stream_position(key)
            if position < 0:
                return JournalCursor(0)
            return JournalCursor(
                state[].streams._unsafe_at(position).stream.value().cursor
            )

    def read_prepared(
        self, key: JournalStream, after: JournalCursor, limit: Int
    ) raises PreparedJournalError -> PreparedJournalReadOutcome:
        if limit < 1:
            raise PreparedJournalError.memory(
                MemoryError(MemoryError.InvalidRange)
            )
        var state = self._state._unsafe_mut_pointer()
        with BlockingScopedLock(Pointer(to=state[].gate)):
            var position = state[].stream_position(key)
            var head = UInt64(0)
            if position >= 0:
                head = (
                    state[].streams._unsafe_at(position).stream.value().cursor
                )
            if after.value() > head:
                return .ahead(JournalCursor(head))
            if (
                position >= 0
                and after.value()
                < state[]
                .streams._unsafe_at(position)
                .stream.value()
                .first_available
                - 1
            ):
                return .truncated(
                    JournalCursor(
                        state[]
                        .streams._unsafe_at(position)
                        .stream.value()
                        .first_available
                    )
                )
            if limit > self._page_width:
                raise PreparedJournalError.memory(
                    MemoryError(MemoryError.CollectionReservationFailed)
                )
            var page: PoolLease[PreparedValues[PreparedJournalEntry]]
            try:
                page = self._pages.try_checkout()
            except error:
                raise PreparedJournalError.memory(error)
            var result = PreparedJournalRead(page^, after, False)
            if position >= 0:
                ref entries = (
                    state[].streams._unsafe_at(position).stream.value().entries
                )
                for index in range(len(entries)):
                    ref entry = entries.as_span()[index]
                    if entry.sequence <= after.value():
                        continue
                    if len(result) >= limit:
                        result.has_more = True
                        break
                    try:
                        result._entries.value().append(entry.try_clone())
                    except error:
                        raise PreparedJournalError.memory(error)
                    result.next = JournalCursor(entry.sequence)
            return .complete(result^)

    def compact_prepared(
        self, permit: CompactionPermit
    ) raises PreparedJournalError -> CompactionOutcome:
        if (
            permit._authority._unsafe_header
            != self._retention._state._unsafe_header
            or permit._authority._unsafe_index
            != self._retention._state._unsafe_index
        ):
            raise PreparedJournalError.journal(.wrong_retention_authority())
        var retention = permit._authority._unsafe_mut_pointer()
        # Source lock order: retention registration/fences, then journal state.
        with BlockingScopedLock(Pointer(to=retention[].gate)):
            try:
                retention[].validate(permit.stream, permit.through)
            except error:
                raise PreparedJournalError.journal(.retention(error))
            var state = self._state._unsafe_mut_pointer()
            with BlockingScopedLock(Pointer(to=state[].gate)):
                var position = state[].stream_position(permit.stream)
                if position < 0:
                    return CompactionOutcome(False, 0, JournalCursor(0))
                ref stream = state[].streams._unsafe_at(position).stream.value()
                if permit.through.value() > stream.cursor:
                    raise PreparedJournalError.journal(
                        .compaction_beyond_head()
                    )
                if permit.through.value() == UInt64.max:
                    raise PreparedJournalError.journal(
                        .compaction_boundary_exhausted()
                    )
                var boundary = permit.through.value() + 1
                if boundary <= stream.first_available:
                    return CompactionOutcome(
                        False, 0, JournalCursor(stream.first_available)
                    )
                var removed = 0
                while (
                    removed < len(stream.entries)
                    and stream.entries.as_span()[removed].sequence
                    <= permit.through.value()
                ):
                    removed += 1
                var maximum = (
                    stream.identities.capacity() - stream.entries.capacity()
                )
                if removed > maximum - stream.tombstones:
                    raise PreparedJournalError.journal(.tombstone_capacity())
                # Every authority, arithmetic and capacity check precedes mutation.
                for index in range(len(stream.identities)):
                    ref location = stream.identities._unsafe_at(index)
                    if (
                        not location.compacted
                        and location.sequence <= permit.through.value()
                    ):
                        location.compacted = True
                var entries = stream.entries._unsafe_ptr()
                var previous = len(stream.entries)
                for index in range(removed):
                    var retired = entries.unsafe_offset(
                        index
                    ).unsafe_take_pointee()
                    _ = retired^
                for index in range(removed, previous):
                    entries.unsafe_offset(index - removed).unsafe_write(
                        entries.unsafe_offset(index).unsafe_take_pointee()
                    )
                stream.entries._unsafe_length = previous - removed
                stream.tombstones += removed
                stream.first_available = boundary
                return CompactionOutcome(True, removed, JournalCursor(boundary))
