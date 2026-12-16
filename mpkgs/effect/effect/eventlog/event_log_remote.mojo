"""Validated transport-neutral replica batches and retained import authorization."""
from std.utils import Variant
from .types import ReplicaId, JournalStream, JournalCursor, JournalEntry
from ..memory.storage import MemoryError, SharedSlot
from ..memory.buffer import PreparedValues
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.outcome import Outcome

from .replica_cursor import ReplicaLimit


@fieldwise_init
struct _BatchFailure[tag: Int](ImplicitlyCopyable):
    pass


@fieldwise_init
struct ReplicaBatchError(Movable):
    var _arm: Variant[
        _BatchFailure[0], _BatchFailure[1], _BatchFailure[2], _BatchFailure[3]
    ]

    @staticmethod
    def too_many_entries() -> Self:
        return Self(_BatchFailure[0]())

    @staticmethod
    def wrong_stream() -> Self:
        return Self(_BatchFailure[1]())

    @staticmethod
    def non_contiguous() -> Self:
        return Self(_BatchFailure[2]())

    @staticmethod
    def sequence_exhausted() -> Self:
        return Self(_BatchFailure[3]())

    def is_too_many_entries(self) -> Bool:
        return self._arm.isa[_BatchFailure[0]]()

    def is_wrong_stream(self) -> Bool:
        return self._arm.isa[_BatchFailure[1]]()

    def is_non_contiguous(self) -> Bool:
        return self._arm.isa[_BatchFailure[2]]()

    def is_sequence_exhausted(self) -> Bool:
        return self._arm.isa[_BatchFailure[3]]()


struct ReplicaBatch(Movable, UnsafeAuditedCapture):
    var _source: ReplicaId
    var _stream: JournalStream
    var _after: JournalCursor
    var _entries: SharedSlot[PreparedValues[JournalEntry]]
    var _maximum: ReplicaLimit

    def __init__(
        out self,
        var source: ReplicaId,
        var stream: JournalStream,
        after: JournalCursor,
        var entries: SharedSlot[PreparedValues[JournalEntry]],
        maximum: ReplicaLimit,
    ) raises ReplicaBatchError:
        if len(entries.value()) > maximum.value():
            raise ReplicaBatchError.too_many_entries()
        var previous = after.value()
        for index in range(len(entries.value())):
            ref entry = entries.value()._unsafe_at(index)
            if (
                entry.event.journal != stream.journal
                or entry.event.aggregate != stream.aggregate
            ):
                raise ReplicaBatchError.wrong_stream()
            if previous == UInt64.max:
                raise ReplicaBatchError.sequence_exhausted()
            previous += 1
            if entry.sequence != previous:
                raise ReplicaBatchError.non_contiguous()
        self._source = source^
        self._stream = stream^
        self._after = after
        self._entries = entries^
        self._maximum = maximum

    @staticmethod
    def new(
        var source: ReplicaId,
        var stream: JournalStream,
        after: JournalCursor,
        var entries: SharedSlot[PreparedValues[JournalEntry]],
        maximum: ReplicaLimit,
    ) raises ReplicaBatchError -> Self:
        return Self(source^, stream^, after, entries^, maximum)

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[ReplicaId]()
        require_owned_capture[JournalStream]()
        require_owned_capture[PreparedValues[JournalEntry]]()

    def source(ref self) -> ref[self] ReplicaId:
        return self._source

    def stream(ref self) -> ref[self] JournalStream:
        return self._stream

    def after(self) -> JournalCursor:
        return self._after

    def maximum_entries(self) -> ReplicaLimit:
        return self._maximum

    def validate(self) raises ReplicaBatchError:
        if len(self.entries()) > self._maximum.value():
            raise ReplicaBatchError.too_many_entries()
        var previous = self._after.value()
        for index in range(len(self.entries())):
            ref entry = self.entries()._unsafe_at(index)
            if (
                entry.event.journal != self._stream.journal
                or entry.event.aggregate != self._stream.aggregate
            ):
                raise ReplicaBatchError.wrong_stream()
            if previous == UInt64.max:
                raise ReplicaBatchError.sequence_exhausted()
            previous += 1
            if entry.sequence != previous:
                raise ReplicaBatchError.non_contiguous()

    def entries(self) -> ref[self._entries] PreparedValues[JournalEntry]:
        return self._entries.value()

    def __init__(
        out self,
        *,
        var retained: Tuple[
            ReplicaId,
            JournalStream,
            JournalCursor,
            SharedSlot[PreparedValues[JournalEntry]],
            ReplicaLimit,
        ],
    ):
        var source, stream, after, entries, maximum = retained^
        self._source = source^
        self._stream = stream^
        self._after = after
        self._entries = entries^
        self._maximum = maximum

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            retained=(
                self._source.try_clone(),
                self._stream.try_clone(),
                self._after,
                self._entries.try_clone(),
                self._maximum,
            )
        )

    def into_parts(
        deinit self,
    ) -> Tuple[
        ReplicaId,
        JournalStream,
        JournalCursor,
        SharedSlot[PreparedValues[JournalEntry]],
        ReplicaLimit,
    ]:
        return (
            self._source^,
            self._stream^,
            self._after,
            self._entries^,
            self._maximum,
        )


@fieldwise_init
struct ReplicaImportPermit(Movable, UnsafeAuditedCapture):
    var _source: ReplicaId
    var _stream: JournalStream

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[ReplicaId]()
        require_owned_capture[JournalStream]()

    @staticmethod
    def authorize[
        E: Movable & Deinitable,
        Check: def(ReplicaId, JournalStream) -> Outcome[NoneType, E],
    ](
        var source: ReplicaId, var stream: JournalStream, var check: Check
    ) -> Outcome[Self, E]:
        var checked = check(source, stream)
        try:
            _ = checked^.take()
        except error:
            return .failure(error^)
        return .success(Self(source^, stream^))

    @staticmethod
    def _authenticated(batch: ReplicaBatch) raises MemoryError -> Self:
        return Self(batch.source().try_clone(), batch.stream().try_clone())

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._source.try_clone(), self._stream.try_clone())

    def accepts(self, batch: ReplicaBatch) -> Bool:
        return self._source == batch.source() and self._stream.equals(
            batch.stream()
        )


from .journal import JournalReadViolation, validate_journal_read
from .provider import (
    HasEventJournal,
    JournalRequest,
    JournalResponse,
    journal_request_with_storage,
)
from ..core.computation import Effect, EffectConstruction, HasMemory


@fieldwise_init
struct _ExportBatch(Movable):
    var batch: ReplicaBatch
    var has_more: Bool

    def take(deinit self) -> ReplicaBatch:
        return self.batch^


@fieldwise_init
struct _Truncated(ImplicitlyCopyable):
    var first_available: JournalCursor


@fieldwise_init
struct _Ahead(ImplicitlyCopyable):
    var head: JournalCursor


@fieldwise_init
struct ReplicaExport(Movable, UnsafeAuditedCapture):
    var _arm: Variant[_ExportBatch, _Truncated, _Ahead]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[ReplicaBatch]()

    @staticmethod
    def batch(var batch: ReplicaBatch, has_more: Bool) -> Self:
        return Self(_ExportBatch(batch^, has_more))

    @staticmethod
    def history_truncated(first_available: JournalCursor) -> Self:
        return Self(_Truncated(first_available))

    @staticmethod
    def cursor_ahead(head: JournalCursor) -> Self:
        return Self(_Ahead(head))

    def is_batch(self) -> Bool:
        return self._arm.isa[_ExportBatch]()

    def is_history_truncated(self) -> Bool:
        return self._arm.isa[_Truncated]()

    def is_cursor_ahead(self) -> Bool:
        return self._arm.isa[_Ahead]()

    def has_more(self) -> Bool:
        if self.is_batch():
            return self._arm[_ExportBatch].has_more
        return False

    def take_batch(deinit self) -> Optional[ReplicaBatch]:
        if self.is_batch():
            return self._arm^.unwrap[_ExportBatch]().take()
        return None

    def boundary(self) -> Optional[JournalCursor]:
        if self.is_history_truncated():
            return self._arm[_Truncated].first_available
        if self.is_cursor_ahead():
            return self._arm[_Ahead].head
        return None


@fieldwise_init
struct _JournalError[J: Movable & Deinitable](Movable):
    var error: Self.J


@fieldwise_init
struct _InvalidRead(Movable):
    var error: JournalReadViolation


@fieldwise_init
struct _InvalidBatch(Movable):
    var error: ReplicaBatchError


@fieldwise_init
struct ReplicaExportError[J: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var _arm: Variant[_JournalError[Self.J], _InvalidRead, _InvalidBatch]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.J]()

    @staticmethod
    def journal(var error: Self.J) -> Self:
        return Self(_JournalError[Self.J](error^))

    @staticmethod
    def invalid_journal_read(var error: JournalReadViolation) -> Self:
        return Self(_InvalidRead(error^))

    @staticmethod
    def invalid_journal_batch(var error: ReplicaBatchError) -> Self:
        return Self(_InvalidBatch(error^))

    def is_journal(self) -> Bool:
        return self._arm.isa[_JournalError[Self.J]]()

    def is_invalid_journal_read(self) -> Bool:
        return self._arm.isa[_InvalidRead]()

    def is_invalid_journal_batch(self) -> Bool:
        return self._arm.isa[_InvalidBatch]()


@fieldwise_init
struct _ExportState[R: HasMemory & HasEventJournal, T: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var source: ReplicaId
    var stream: JournalStream
    var after: JournalCursor
    var limit: ReplicaLimit
    var construction: EffectConstruction[Self.T, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[ReplicaId]()
        require_owned_capture[JournalStream]()
        require_owned_capture[EffectConstruction[Self.T, Self.R]]()


def _identity_export[
    J: Movable & Deinitable
](var error: ReplicaExportError[J]) -> ReplicaExportError[J]:
    return error^


def _journal_error[
    R: HasMemory & HasEventJournal,
    T: Movable & Deinitable,
    map: def(var ReplicaExportError[R.Journal.Error]) thin -> T,
](var error: R.Journal.Error) -> T:
    return map(.journal(error^))


def _exported[
    R: HasMemory & HasEventJournal,
    T: Movable & Deinitable,
    map: def(var ReplicaExportError[R.Journal.Error]) thin -> T,
](
    state: SharedSlot[_ExportState[R, T]],
    var response: JournalResponse,
    mut env: R,
) -> Effect[ReplicaExport, T, R]:
    ref selected = state.value()
    var page = response.page.take()
    if page.kind == page.HistoryTruncated:
        return .from_result_once_with_storage(
            selected.construction, .success(.history_truncated(page.boundary))
        )
    if page.kind == page.CursorAhead:
        return .from_result_once_with_storage(
            selected.construction, .success(.cursor_ahead(page.boundary))
        )
    var read = page.read.take()
    try:
        validate_journal_read(
            read, selected.stream, selected.after, selected.limit.value()
        )
    except error:
        return .from_result_once_with_storage(
            selected.construction, .failure(map(.invalid_journal_read(error^)))
        )
    try:
        var values, _, has_more = read^.into_parts()
        var entries = (
            selected.construction.memory()
            .reserve[PreparedValues[JournalEntry]]()
            .initialize(values^)
            .share()
        )
        var source = selected.source.try_clone()
        var stream = selected.stream.try_clone()
        var batch: ReplicaBatch
        try:
            batch = ReplicaBatch.new(
                source^, stream^, selected.after, entries^, selected.limit
            )
        except error:
            return .from_result_once_with_storage(
                selected.construction,
                .failure(map(.invalid_journal_batch(error^))),
            )
        return .from_result_once_with_storage(
            selected.construction, .success(.batch(batch^, has_more))
        )
    except error:
        return .construction_refused(selected.construction, error^)


def _begin_export[
    R: HasMemory, T: Movable & Deinitable
](unused: NoneType, mut env: R, mut context: RunContext) -> Exit[NoneType, T]:
    return .success(None)


def _start_export[
    R: HasMemory & HasEventJournal,
    T: Movable & Deinitable,
    map: def(var ReplicaExportError[R.Journal.Error]) thin -> T,
](
    state: SharedSlot[_ExportState[R, T]], unused: NoneType, mut env: R
) -> Effect[ReplicaExport, T, R]:
    ref selected = state.value()
    try:
        var request = JournalRequest.read(
            selected.stream.try_clone(),
            selected.after,
            selected.limit.value(),
            selected.construction.memory().try_clone(),
        )
        var read = journal_request_with_storage[
            T, R, _journal_error[R, T, map]
        ](selected.construction, request^)
        return read^.flat_map_with_storage[
            SharedSlot[_ExportState[R, T]], ReplicaExport, _exported[R, T, map]
        ](selected.construction, state.try_clone())
    except error:
        return .construction_refused(selected.construction, error^)


struct EventReplicator:
    @staticmethod
    def handle_conflict[
        R: HasMemory & HasReplicaConflictHandler
    ](
        var batch: ReplicaBatch,
        var conflict: ReplicaConflict,
        controls: PreparedMemory,
    ) -> Effect[NoneType, R.Handler.Error, R]:
        try:
            var input = (
                controls.reserve[_ConflictInput]()
                .initialize(_ConflictInput(batch^, conflict^))
                .share()
            )
            return Effect[
                NoneType, R.Handler.Error, R
            ].pending_reason_unclassified[
                SharedSlot[_ConflictInput],
                R.Handler.Handle,
                _handle_conflict[R],
            ](
                input^, controls
            )
        except error:
            return Effect[NoneType, R.Handler.Error, R].refused(error^)

    @staticmethod
    def import_and_ack[
        R: HasMemory & HasEventJournal & HasReplicaCursorStore
    ](
        construction: EffectConstruction[
            ReplicaSyncError[R.Journal.Error, R.Store.Error], R
        ],
        var batch: ReplicaBatch,
        var permit: ReplicaImportPermit,
    ) -> Effect[
        ReplicaSync, ReplicaSyncError[R.Journal.Error, R.Store.Error], R
    ]:
        return Self.import_and_ack_mapped[
            R,
            ReplicaSyncError[R.Journal.Error, R.Store.Error],
            _sync_identity[R.Journal.Error, R.Store.Error],
        ](construction, batch^, permit^)

    @staticmethod
    def import_and_ack_mapped[
        R: HasMemory & HasEventJournal & HasReplicaCursorStore,
        T: Movable & Deinitable,
        map: def(
            var ReplicaSyncError[R.Journal.Error, R.Store.Error]
        ) thin -> T,
    ](
        construction: EffectConstruction[T, R],
        var batch: ReplicaBatch,
        var permit: ReplicaImportPermit,
    ) -> Effect[ReplicaSync, T, R]:
        if not permit.accepts(batch):
            return .from_result_once_with_storage(
                construction, .failure(map(.import_error(.unauthorized())))
            )
        try:
            var key = ReplicaCursorKey(
                batch.source().try_clone(), batch.stream().try_clone()
            )
            var key_for_read = key.try_clone()
            var input = (
                construction.memory()
                .reserve[_SyncInput[R, T]]()
                .initialize(
                    _SyncInput[R, T](
                        batch^, permit^, key^, construction.try_clone()
                    )
                )
                .share()
            )
            var loaded = cursor_load_with_capture[
                SharedSlot[_SyncInput[R, T]],
                T,
                R,
                _cursor_read_error[R, T, map],
            ](construction, key_for_read^, input.try_clone())
            return loaded^.flat_map_with_storage[
                SharedSlot[_SyncInput[R, T]], ReplicaSync, _loaded[R, T, map]
            ](construction, input^)
        except error:
            return .construction_refused(construction, error^)

    @staticmethod
    def import_batch[
        R: HasMemory & HasEventJournal
    ](
        construction: EffectConstruction[
            ReplicaImportError[R.Journal.Error], R
        ],
        var batch: ReplicaBatch,
        permit: ReplicaImportPermit,
    ) -> Effect[ReplicaImport, ReplicaImportError[R.Journal.Error], R]:
        return Self.import_mapped[
            R,
            ReplicaImportError[R.Journal.Error],
            _import_identity[R.Journal.Error],
        ](construction, batch^, permit)

    @staticmethod
    def import_mapped[
        R: HasMemory & HasEventJournal,
        T: Movable & Deinitable,
        map: def(var ReplicaImportError[R.Journal.Error]) thin -> T,
    ](
        construction: EffectConstruction[T, R],
        var batch: ReplicaBatch,
        permit: ReplicaImportPermit,
    ) -> Effect[ReplicaImport, T, R]:
        if not permit.accepts(batch):
            return .from_result_once_with_storage(
                construction, .failure(map(.unauthorized()))
            )
        try:
            batch.validate()
        except:
            return .from_result_once_with_storage(
                construction, .success(.invalid_batch())
            )
        try:
            var input = (
                construction.memory()
                .reserve[_ImportInput[R, T]]()
                .initialize(
                    _ImportInput[R, T](batch^, construction.try_clone())
                )
                .share()
            )
            var begin = Effect[
                SharedSlot[_ImportRun[R, T]], T, R
            ].leaf_context_with_storage[
                SharedSlot[_ImportInput[R, T]], _new_import[R, T]
            ](
                construction, input^
            )
            return begin^.flat_map_with_storage[
                NoneType, ReplicaImport, _import_start[R, T, map]
            ](construction, None)
        except error:
            return .construction_refused(construction, error^)

    @staticmethod
    def export[
        R: HasMemory & HasEventJournal
    ](
        construction: EffectConstruction[
            ReplicaExportError[R.Journal.Error], R
        ],
        var source: ReplicaId,
        var stream: JournalStream,
        after: JournalCursor,
        limit: ReplicaLimit,
    ) -> Effect[ReplicaExport, ReplicaExportError[R.Journal.Error], R]:
        return Self.export_mapped[
            R,
            ReplicaExportError[R.Journal.Error],
            _identity_export[R.Journal.Error],
        ](construction, source^, stream^, after, limit)

    @staticmethod
    def export_mapped[
        R: HasMemory & HasEventJournal,
        T: Movable & Deinitable,
        map: def(var ReplicaExportError[R.Journal.Error]) thin -> T,
    ](
        construction: EffectConstruction[T, R],
        var source: ReplicaId,
        var stream: JournalStream,
        after: JournalCursor,
        limit: ReplicaLimit,
    ) -> Effect[ReplicaExport, T, R]:
        try:
            var state = (
                construction.memory()
                .reserve[_ExportState[R, T]]()
                .initialize(
                    _ExportState[R, T](
                        source^, stream^, after, limit, construction.try_clone()
                    )
                )
                .share()
            )
            var begin = Effect[NoneType, T, R].leaf_context_with_storage[
                NoneType, _begin_export[R, T]
            ](construction, None)
            return begin^.flat_map_with_storage[
                SharedSlot[_ExportState[R, T]],
                ReplicaExport,
                _start_export[R, T, map],
            ](construction, state^)
        except error:
            return .construction_refused(construction, error^)


from .types import EventId, AppendDecision, EventInspection
from .provider import journal_request_with_capture, AppendReceipt
from .replica_cursor import (
    HasReplicaCursorStore,
    ReplicaCursorKey,
    ReplicaCursorAdvance,
    cursor_load_with_capture,
    cursor_advance_with_capture,
)
from ..core.computation import Exit
from ..runtime.poll import RunContext, PendingOperation
from ..memory.storage import PreparedMemory
from ..core.outcome import FailureReason


@fieldwise_init
struct _Applied(ImplicitlyCopyable):
    var cursor: JournalCursor
    var count: UInt


@fieldwise_init
struct _PendingEvent(Movable):
    var event: EventId
    var cursor: JournalCursor


@fieldwise_init
struct _Position[tag: Int](ImplicitlyCopyable):
    var expected: JournalCursor
    var actual: JournalCursor


@fieldwise_init
struct _EventConflict[tag: Int](Movable):
    var event: EventId


@fieldwise_init
struct _Invalid(Movable):
    pass


@fieldwise_init
struct ReplicaImport(Movable, UnsafeAuditedCapture):
    var _arm: Variant[
        _Applied,
        _PendingEvent,
        _Position[0],
        _Position[1],
        _EventConflict[0],
        _EventConflict[1],
        _Invalid,
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[EventId]()

    @staticmethod
    def applied(cursor: JournalCursor, count: UInt) -> Self:
        return Self(_Applied(cursor, count))

    @staticmethod
    def accepted_pending(var event: EventId, cursor: JournalCursor) -> Self:
        return Self(_PendingEvent(event^, cursor))

    @staticmethod
    def gap(expected: JournalCursor, actual: JournalCursor) -> Self:
        return Self(_Position[0](expected, actual))

    @staticmethod
    def diverged(expected: JournalCursor, actual: JournalCursor) -> Self:
        return Self(_Position[1](expected, actual))

    @staticmethod
    def conflicting_event(var event: EventId) -> Self:
        return Self(_EventConflict[0](event^))

    @staticmethod
    def compacted_event(var event: EventId) -> Self:
        return Self(_EventConflict[1](event^))

    @staticmethod
    def invalid_batch() -> Self:
        return Self(_Invalid())

    def is_applied(self) -> Bool:
        return self._arm.isa[_Applied]()

    def is_accepted_pending(self) -> Bool:
        return self._arm.isa[_PendingEvent]()

    def is_gap(self) -> Bool:
        return self._arm.isa[_Position[0]]()

    def is_diverged(self) -> Bool:
        return self._arm.isa[_Position[1]]()

    def is_conflicting_event(self) -> Bool:
        return self._arm.isa[_EventConflict[0]]()

    def is_compacted_event(self) -> Bool:
        return self._arm.isa[_EventConflict[1]]()

    def is_invalid_batch(self) -> Bool:
        return self._arm.isa[_Invalid]()

    def conflict(self) raises MemoryError -> Optional[ReplicaConflict]:
        if self.is_gap():
            return ReplicaConflict.gap(
                self._arm[_Position[0]].expected, self._arm[_Position[0]].actual
            )
        if self.is_diverged():
            return ReplicaConflict.diverged(
                self._arm[_Position[1]].expected, self._arm[_Position[1]].actual
            )
        if self.is_conflicting_event():
            return ReplicaConflict.conflicting_event(
                self._arm[_EventConflict[0]].event.try_clone()
            )
        if self.is_compacted_event():
            return ReplicaConflict.compacted_event(
                self._arm[_EventConflict[1]].event.try_clone()
            )
        return None

    def applied_result(self) -> Optional[Tuple[JournalCursor, UInt]]:
        if self.is_applied():
            return self._arm[_Applied].cursor, self._arm[_Applied].count
        return None


@fieldwise_init
struct _Unauthorized(Movable):
    pass


@fieldwise_init
struct _Uncertain[J: Movable & Deinitable, tag: Int](Movable):
    var event: Outcome[EventId, MemoryError]
    var source: Self.J


@fieldwise_init
struct ReplicaImportError[J: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var _arm: Variant[
        _Unauthorized, _Uncertain[Self.J, 0], _Uncertain[Self.J, 1]
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.J]()
        require_owned_capture[EventId]()

    @staticmethod
    def unauthorized() -> Self:
        return Self(_Unauthorized())

    @staticmethod
    def uncertain_append(
        var event: Outcome[EventId, MemoryError], var source: Self.J
    ) -> Self:
        return Self(_Uncertain[Self.J, 0](event^, source^))

    @staticmethod
    def uncertain_inspection(
        var event: Outcome[EventId, MemoryError], var source: Self.J
    ) -> Self:
        return Self(_Uncertain[Self.J, 1](event^, source^))

    def is_unauthorized(self) -> Bool:
        return self._arm.isa[_Unauthorized]()

    def is_uncertain_append(self) -> Bool:
        return self._arm.isa[_Uncertain[Self.J, 0]]()

    def is_uncertain_inspection(self) -> Bool:
        return self._arm.isa[_Uncertain[Self.J, 1]]()


@fieldwise_init
struct _ImportInput[R: HasMemory & HasEventJournal, T: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var batch: ReplicaBatch
    var construction: EffectConstruction[Self.T, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[ReplicaBatch]()
        require_owned_capture[EffectConstruction[Self.T, Self.R]]()


@fieldwise_init
struct _ImportRun[R: HasMemory & HasEventJournal, T: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var input: SharedSlot[_ImportInput[Self.R, Self.T]]
    var index: Int
    var count: UInt
    var cursor: JournalCursor

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[_ImportInput[Self.R, Self.T]]()


def _import_identity[
    J: Movable & Deinitable
](var error: ReplicaImportError[J]) -> ReplicaImportError[J]:
    return error^


def _new_import[
    R: HasMemory & HasEventJournal, T: Movable & Deinitable
](
    input: SharedSlot[_ImportInput[R, T]], mut env: R, mut context: RunContext
) -> Exit[SharedSlot[_ImportRun[R, T]], T]:
    try:
        var run = (
            input.value()
            .construction.memory()
            .reserve[_ImportRun[R, T]]()
            .initialize(
                _ImportRun[R, T](
                    input.try_clone(), 0, 0, input.value().batch.after()
                )
            )
            .share()
        )
        return .success(run^)
    except error:
        return .failure(
            .expected(input.value().construction.capacity_error(error))
        )


def _event_diagnostic(event: EventId) -> Outcome[EventId, MemoryError]:
    try:
        return .success(event.try_clone())
    except error:
        return .failure(error^)


def _append_error[
    R: HasMemory & HasEventJournal,
    T: Movable & Deinitable,
    map: def(var ReplicaImportError[R.Journal.Error]) thin -> T,
](event: SharedSlot[EventId], var error: R.Journal.Error) -> T:
    return map(.uncertain_append(_event_diagnostic(event.value()), error^))


def _inspect_error[
    R: HasMemory & HasEventJournal,
    T: Movable & Deinitable,
    map: def(var ReplicaImportError[R.Journal.Error]) thin -> T,
](event: SharedSlot[EventId], var error: R.Journal.Error) -> T:
    return map(.uncertain_inspection(_event_diagnostic(event.value()), error^))


def _import_start[
    R: HasMemory & HasEventJournal,
    T: Movable & Deinitable,
    map: def(var ReplicaImportError[R.Journal.Error]) thin -> T,
](
    unused: NoneType, var run: SharedSlot[_ImportRun[R, T]], mut env: R
) -> Effect[ReplicaImport, T, R]:
    return _import_step[R, T, map](run)


def _import_step[
    R: HasMemory & HasEventJournal,
    T: Movable & Deinitable,
    map: def(var ReplicaImportError[R.Journal.Error]) thin -> T,
](run: SharedSlot[_ImportRun[R, T]]) -> Effect[ReplicaImport, T, R]:
    ref state = run.value()
    ref input = state.input.value()
    if state.index >= len(input.batch.entries()):
        return .from_result_once_with_storage(
            input.construction, .success(.applied(state.cursor, state.count))
        )
    ref entry = input.batch.entries()._unsafe_at(state.index)
    try:
        var event = (
            input.construction.memory()
            .reserve[EventId]()
            .initialize(entry.event.id.try_clone())
            .share()
        )
        var request = JournalRequest.append(
            entry.event.try_clone(), JournalCursor(entry.sequence - 1)
        )
        var appended = journal_request_with_capture[
            SharedSlot[EventId], T, R, _append_error[R, T, map]
        ](input.construction, request^, event^)
        return appended^.flat_map_with_storage[
            SharedSlot[_ImportRun[R, T]],
            ReplicaImport,
            _after_append[R, T, map],
        ](input.construction, run.try_clone())
    except error:
        return .construction_refused(input.construction, error^)


def _continued[
    R: HasMemory & HasEventJournal,
    T: Movable & Deinitable,
    map: def(var ReplicaImportError[R.Journal.Error]) thin -> T,
](run: SharedSlot[_ImportRun[R, T]], actual: JournalEntry) -> Effect[
    ReplicaImport, T, R
]:
    ref input = run.value().input.value()
    ref expected = input.batch.entries()._unsafe_at(run.value().index)
    try:
        if not actual.event.equals(expected.event):
            return .from_result_once_with_storage(
                input.construction,
                .success(.conflicting_event(expected.event.id.try_clone())),
            )
        if actual.sequence != expected.sequence:
            return .from_result_once_with_storage(
                input.construction,
                .success(
                    .diverged(
                        JournalCursor(expected.sequence - 1),
                        JournalCursor(actual.sequence),
                    )
                ),
            )
        if run.value().index == Int.max or run.value().count == UInt.max:
            return .from_result_once_with_storage(
                input.construction, .success(.invalid_batch())
            )
        var pointer = run._unsafe_mut_pointer()
        pointer[].index += 1
        pointer[].count += 1
        pointer[].cursor = JournalCursor(actual.sequence)
        return _import_step[R, T, map](run)
    except error:
        return .construction_refused(input.construction, error^)


def _after_append[
    R: HasMemory & HasEventJournal,
    T: Movable & Deinitable,
    map: def(var ReplicaImportError[R.Journal.Error]) thin -> T,
](
    run: SharedSlot[_ImportRun[R, T]], var response: JournalResponse, mut env: R
) -> Effect[ReplicaImport, T, R]:
    ref input = run.value().input.value()
    ref expected = input.batch.entries()._unsafe_at(run.value().index)
    var receipt = response.receipt.take()
    try:
        if receipt.kind == AppendReceipt.Accepted:
            if receipt.event.value() != expected.event.id:
                return .from_result_once_with_storage(
                    input.construction,
                    .success(.conflicting_event(expected.event.id.try_clone())),
                )
            var event = (
                input.construction.memory()
                .reserve[EventId]()
                .initialize(expected.event.id.try_clone())
                .share()
            )
            var request = JournalRequest.inspect(
                input.batch.stream().try_clone(), expected.event.id.try_clone()
            )
            var inspected = journal_request_with_capture[
                SharedSlot[EventId], T, R, _inspect_error[R, T, map]
            ](input.construction, request^, event^)
            return inspected^.flat_map_with_storage[
                SharedSlot[_ImportRun[R, T]],
                ReplicaImport,
                _after_inspect[R, T, map],
            ](input.construction, run.try_clone())
        ref decision = receipt.decision.value()
        if (
            decision.kind == AppendDecision.Committed
            or decision.kind == AppendDecision.Duplicate
        ):
            return _continued[R, T, map](run, decision.entry.value())
        if decision.kind == AppendDecision.ConflictingEventId:
            return .from_result_once_with_storage(
                input.construction,
                .success(.conflicting_event(expected.event.id.try_clone())),
            )
        if decision.kind == AppendDecision.CompactedEventId:
            return .from_result_once_with_storage(
                input.construction,
                .success(.compacted_event(expected.event.id.try_clone())),
            )
        var predecessor = JournalCursor(expected.sequence - 1)
        if decision.actual.value() < predecessor.value():
            return .from_result_once_with_storage(
                input.construction, .success(.gap(predecessor, decision.actual))
            )
        return .from_result_once_with_storage(
            input.construction,
            .success(.diverged(predecessor, decision.actual)),
        )
    except error:
        return .construction_refused(input.construction, error^)


def _after_inspect[
    R: HasMemory & HasEventJournal,
    T: Movable & Deinitable,
    map: def(var ReplicaImportError[R.Journal.Error]) thin -> T,
](
    run: SharedSlot[_ImportRun[R, T]], var response: JournalResponse, mut env: R
) -> Effect[ReplicaImport, T, R]:
    ref input = run.value().input.value()
    ref expected = input.batch.entries()._unsafe_at(run.value().index)
    var inspection = response.inspection.take()
    if inspection.kind == EventInspection.Present:
        return _continued[R, T, map](run, inspection.entry.value())
    try:
        if inspection.kind == EventInspection.Compacted:
            return .from_result_once_with_storage(
                input.construction,
                .success(.compacted_event(expected.event.id.try_clone())),
            )
        return .from_result_once_with_storage(
            input.construction,
            .success(
                .accepted_pending(
                    expected.event.id.try_clone(), run.value().cursor
                )
            ),
        )
    except error:
        return .construction_refused(input.construction, error^)


@fieldwise_init
struct _PendingImport(Movable):
    var imported: ReplicaImport

    def take(deinit self) -> ReplicaImport:
        return self.imported^


@fieldwise_init
struct _CursorConflict(ImplicitlyCopyable):
    var actual: JournalCursor


@fieldwise_init
struct ReplicaSync(Movable, UnsafeAuditedCapture):
    var _arm: Variant[_Applied, _PendingImport, _CursorConflict]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[ReplicaImport]()

    @staticmethod
    def applied(cursor: JournalCursor, count: UInt) -> Self:
        return Self(_Applied(cursor, count))

    @staticmethod
    def pending(var imported: ReplicaImport) -> Self:
        return Self(_PendingImport(imported^))

    @staticmethod
    def cursor_conflict(actual: JournalCursor) -> Self:
        return Self(_CursorConflict(actual))

    def is_applied(self) -> Bool:
        return self._arm.isa[_Applied]()

    def is_pending(self) -> Bool:
        return self._arm.isa[_PendingImport]()

    def is_cursor_conflict(self) -> Bool:
        return self._arm.isa[_CursorConflict]()

    def conflict(self) raises MemoryError -> Optional[ReplicaConflict]:
        if self.is_cursor_conflict():
            return ReplicaConflict.cursor_conflict(
                self._arm[_CursorConflict].actual
            )
        if self.is_pending():
            return self._arm[_PendingImport].imported.conflict()
        return None

    def applied_result(self) -> Optional[Tuple[JournalCursor, UInt]]:
        if self.is_applied():
            return self._arm[_Applied].cursor, self._arm[_Applied].count
        return None

    def take_pending(deinit self) -> Optional[ReplicaImport]:
        if self.is_pending():
            return self._arm^.unwrap[_PendingImport]().take()
        return None


@fieldwise_init
struct _ImportFailure[J: Movable & Deinitable](Movable):
    var source: ReplicaImportError[Self.J]

    def take(deinit self) -> ReplicaImportError[Self.J]:
        return self.source^


@fieldwise_init
struct _CursorFailure[C: Movable & Deinitable, tag: Int](Movable):
    var key: Outcome[ReplicaCursorKey, MemoryError]
    var expected: JournalCursor
    var next: JournalCursor
    var source: Self.C


@fieldwise_init
struct ReplicaSyncError[J: Movable & Deinitable, C: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var _arm: Variant[
        _ImportFailure[Self.J],
        _CursorFailure[Self.C, 0],
        _CursorFailure[Self.C, 1],
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.J]()
        require_owned_capture[Self.C]()
        require_owned_capture[ReplicaCursorKey]()

    @staticmethod
    def import_error(var source: ReplicaImportError[Self.J]) -> Self:
        return Self(_ImportFailure[Self.J](source^))

    @staticmethod
    def cursor_read(
        var key: Outcome[ReplicaCursorKey, MemoryError], var source: Self.C
    ) -> Self:
        return Self(
            _CursorFailure[Self.C, 0](
                key^, JournalCursor(0), JournalCursor(0), source^
            )
        )

    @staticmethod
    def uncertain_cursor_advance(
        var key: Outcome[ReplicaCursorKey, MemoryError],
        expected: JournalCursor,
        next: JournalCursor,
        var source: Self.C,
    ) -> Self:
        return Self(_CursorFailure[Self.C, 1](key^, expected, next, source^))

    def is_import(self) -> Bool:
        return self._arm.isa[_ImportFailure[Self.J]]()

    def take_import(deinit self) -> Optional[ReplicaImportError[Self.J]]:
        if self.is_import():
            return self._arm^.unwrap[_ImportFailure[Self.J]]().take()
        return None

    def is_cursor_read(self) -> Bool:
        return self._arm.isa[_CursorFailure[Self.C, 0]]()

    def is_uncertain_cursor_advance(self) -> Bool:
        return self._arm.isa[_CursorFailure[Self.C, 1]]()


@fieldwise_init
struct _SyncInput[
    R: HasMemory & HasEventJournal & HasReplicaCursorStore,
    T: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    var batch: ReplicaBatch
    var permit: ReplicaImportPermit
    var key: ReplicaCursorKey
    var construction: EffectConstruction[Self.T, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[ReplicaBatch]()
        require_owned_capture[ReplicaImportPermit]()
        require_owned_capture[ReplicaCursorKey]()
        require_owned_capture[EffectConstruction[Self.T, Self.R]]()


def _key_diagnostic(
    key: ReplicaCursorKey,
) -> Outcome[ReplicaCursorKey, MemoryError]:
    try:
        return .success(key.try_clone())
    except error:
        return .failure(error^)


def _sync_identity[
    J: Movable & Deinitable, C: Movable & Deinitable
](var error: ReplicaSyncError[J, C]) -> ReplicaSyncError[J, C]:
    return error^


def _sync_import_error[
    R: HasMemory & HasEventJournal & HasReplicaCursorStore,
    T: Movable & Deinitable,
    map: def(var ReplicaSyncError[R.Journal.Error, R.Store.Error]) thin -> T,
](var error: ReplicaImportError[R.Journal.Error]) -> T:
    return map(.import_error(error^))


def _cursor_read_error[
    R: HasMemory & HasEventJournal & HasReplicaCursorStore,
    T: Movable & Deinitable,
    map: def(var ReplicaSyncError[R.Journal.Error, R.Store.Error]) thin -> T,
](input: SharedSlot[_SyncInput[R, T]], var error: R.Store.Error) -> T:
    return map(.cursor_read(_key_diagnostic(input.value().key), error^))


@fieldwise_init
struct _Ack[
    R: HasMemory & HasEventJournal & HasReplicaCursorStore,
    T: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    var input: SharedSlot[_SyncInput[Self.R, Self.T]]
    var next: JournalCursor
    var count: UInt

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[_SyncInput[Self.R, Self.T]]()


def _cursor_advance_error[
    R: HasMemory & HasEventJournal & HasReplicaCursorStore,
    T: Movable & Deinitable,
    map: def(var ReplicaSyncError[R.Journal.Error, R.Store.Error]) thin -> T,
](ack: SharedSlot[_Ack[R, T]], var error: R.Store.Error) -> T:
    ref input = ack.value().input.value()
    return map(
        .uncertain_cursor_advance(
            _key_diagnostic(input.key),
            input.batch.after(),
            ack.value().next,
            error^,
        )
    )


def _loaded[
    R: HasMemory & HasEventJournal & HasReplicaCursorStore,
    T: Movable & Deinitable,
    map: def(var ReplicaSyncError[R.Journal.Error, R.Store.Error]) thin -> T,
](
    input: SharedSlot[_SyncInput[R, T]], var current: JournalCursor, mut env: R
) -> Effect[ReplicaSync, T, R]:
    ref state = input.value()
    var last = state.batch.after()
    if len(state.batch.entries()):
        last = JournalCursor(
            state.batch.entries()
            ._unsafe_at(len(state.batch.entries()) - 1)
            .sequence
        )
    if current == last:
        return .from_result_once_with_storage(
            state.construction, .success(.applied(current, 0))
        )
    if current != state.batch.after():
        return .from_result_once_with_storage(
            state.construction, .success(.cursor_conflict(current))
        )
    try:
        var imported = EventReplicator.import_mapped[
            R, T, _sync_import_error[R, T, map]
        ](state.construction, state.batch.try_clone(), state.permit)
        return imported^.flat_map_with_storage[
            SharedSlot[_SyncInput[R, T]], ReplicaSync, _acknowledge[R, T, map]
        ](state.construction, input.try_clone())
    except error:
        return .construction_refused(state.construction, error^)


def _acknowledge[
    R: HasMemory & HasEventJournal & HasReplicaCursorStore,
    T: Movable & Deinitable,
    map: def(var ReplicaSyncError[R.Journal.Error, R.Store.Error]) thin -> T,
](
    input: SharedSlot[_SyncInput[R, T]], var imported: ReplicaImport, mut env: R
) -> Effect[ReplicaSync, T, R]:
    ref state = input.value()
    var result = imported.applied_result()
    if not result:
        return .from_result_once_with_storage(
            state.construction, .success(.pending(imported^))
        )
    var next, count = result.take()
    try:
        var ack = (
            state.construction.memory()
            .reserve[_Ack[R, T]]()
            .initialize(_Ack[R, T](input.try_clone(), next, count))
            .share()
        )
        var advanced = cursor_advance_with_capture[
            SharedSlot[_Ack[R, T]], T, R, _cursor_advance_error[R, T, map]
        ](
            state.construction,
            state.key.try_clone(),
            state.batch.after(),
            next,
            ack.try_clone(),
        )
        return advanced^.flat_map_with_storage[
            SharedSlot[_Ack[R, T]], ReplicaSync, _advanced[R, T]
        ](state.construction, ack^)
    except error:
        return .construction_refused(state.construction, error^)


def _advanced[
    R: HasMemory & HasEventJournal & HasReplicaCursorStore,
    T: Movable & Deinitable,
](
    ack: SharedSlot[_Ack[R, T]], var advanced: ReplicaCursorAdvance, mut env: R
) -> Effect[ReplicaSync, T, R]:
    ref state = ack.value()
    if advanced.is_conflict():
        return .from_result_once_with_storage(
            state.input.value().construction,
            .success(.cursor_conflict(advanced.cursor())),
        )
    return .from_result_once_with_storage(
        state.input.value().construction,
        .success(.applied(advanced.cursor(), state.count)),
    )


@fieldwise_init
struct ReplicaConflict(Movable, UnsafeAuditedCapture):
    var _arm: Variant[
        _CursorConflict,
        _Position[0],
        _Position[1],
        _EventConflict[0],
        _EventConflict[1],
    ]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[EventId]()

    @staticmethod
    def cursor_conflict(actual: JournalCursor) -> Self:
        return Self(_CursorConflict(actual))

    @staticmethod
    def gap(expected: JournalCursor, actual: JournalCursor) -> Self:
        return Self(_Position[0](expected, actual))

    @staticmethod
    def diverged(expected: JournalCursor, actual: JournalCursor) -> Self:
        return Self(_Position[1](expected, actual))

    @staticmethod
    def conflicting_event(var event: EventId) -> Self:
        return Self(_EventConflict[0](event^))

    @staticmethod
    def compacted_event(var event: EventId) -> Self:
        return Self(_EventConflict[1](event^))

    def is_cursor_conflict(self) -> Bool:
        return self._arm.isa[_CursorConflict]()

    def is_gap(self) -> Bool:
        return self._arm.isa[_Position[0]]()

    def is_diverged(self) -> Bool:
        return self._arm.isa[_Position[1]]()

    def is_conflicting_event(self) -> Bool:
        return self._arm.isa[_EventConflict[0]]()

    def is_compacted_event(self) -> Bool:
        return self._arm.isa[_EventConflict[1]]()

    def try_clone(self) raises MemoryError -> Self:
        if self.is_cursor_conflict():
            return Self.cursor_conflict(self._arm[_CursorConflict].actual)
        if self.is_gap():
            return Self.gap(
                self._arm[_Position[0]].expected, self._arm[_Position[0]].actual
            )
        if self.is_diverged():
            return Self.diverged(
                self._arm[_Position[1]].expected, self._arm[_Position[1]].actual
            )
        if self.is_conflicting_event():
            return Self.conflicting_event(
                self._arm[_EventConflict[0]].event.try_clone()
            )
        return Self.compacted_event(
            self._arm[_EventConflict[1]].event.try_clone()
        )


trait ReplicaConflictHandler(Movable):
    comptime Error: Movable & Deinitable
    comptime Handle: PendingOperation

    def handle(
        self,
        var batch: ReplicaBatch,
        var conflict: ReplicaConflict,
        controls: PreparedMemory,
    ) raises MemoryError -> Self.Handle:
        ...


trait HasReplicaConflictHandler:
    comptime Handler: ReplicaConflictHandler

    def replica_conflict_handler(ref self) -> ref[self] Self.Handler:
        ...


@fieldwise_init
struct _ConflictInput(Movable, UnsafeAuditedCapture):
    var batch: ReplicaBatch
    var conflict: ReplicaConflict

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[ReplicaBatch]()
        require_owned_capture[ReplicaConflict]()


def _handle_conflict[
    R: HasMemory & HasReplicaConflictHandler
](
    input: SharedSlot[_ConflictInput], mut env: R, context: RunContext
) raises MemoryError -> R.Handler.Handle:
    comptime assert R.Handler.Handle.A == NoneType
    comptime assert R.Handler.Handle.E == FailureReason[R.Handler.Error]
    return env.replica_conflict_handler().handle(
        input.value().batch.try_clone(),
        input.value().conflict.try_clone(),
        env.memory(),
    )
