"""Journal-backed invalidation advances a replay cursor only after publication."""
from std.utils import Variant
from .types import JournalEntry, JournalStream, JournalCursor, JournalReadLimit
from .journal import (
    JournalReadOutcome,
    JournalReadViolation,
    validate_journal_read,
)
from .provider import (
    HasEventJournal,
    JournalRequest,
    JournalResponse,
    journal_request_with_storage,
)
from ..core.computation import Effect, EffectConstruction, HasMemory
from ..core.outcome import Outcome, Defect
from ..core.defect import LibraryDefect
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    _checked_add,
)
from ..memory.buffer import PreparedValues
from ..cache.index import CacheList
from ..reactivity.invalidation import (
    InvalidationRegistry,
    InvalidationKey,
    InvalidationKeys,
    InvalidationError,
)
from ..concurrent.pub_sub import PublishReport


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
struct EventObservationReport(Movable):
    var next: JournalCursor
    var has_more: Bool
    var notification: Optional[PublishReport]


@fieldwise_init
struct _Journal[J: Movable & Deinitable](Movable):
    var source: Self.J


@fieldwise_init
struct _Boundary[tag: Int](ImplicitlyCopyable):
    var cursor: JournalCursor


@fieldwise_init
struct _Invalid(Movable):
    var replay_after: JournalCursor
    var issue: JournalReadViolation


@fieldwise_init
struct _Notification(Movable):
    var replay_after: JournalCursor
    var source: InvalidationError


@fieldwise_init
struct _Dropped(ImplicitlyCopyable):
    var replay_after: JournalCursor
    var count: Int


@fieldwise_init
struct EventObservationError[J: Movable & Deinitable](
    Movable, UnsafeAuditedCapture
):
    comptime Arms = Variant[
        _Journal[Self.J],
        _Boundary[0],
        _Boundary[1],
        _Invalid,
        _Notification,
        _Dropped,
    ]
    var _arm: Self.Arms

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.J]()

    @staticmethod
    def journal(var source: Self.J) -> Self:
        return Self(_Journal[Self.J](source^))

    @staticmethod
    def history_truncated(first: JournalCursor) -> Self:
        return Self(_Boundary[0](first))

    @staticmethod
    def cursor_ahead(head: JournalCursor) -> Self:
        return Self(_Boundary[1](head))

    @staticmethod
    def invalid_journal_read(
        after: JournalCursor, issue: JournalReadViolation
    ) -> Self:
        return Self(_Invalid(after, issue))

    @staticmethod
    def notification(
        after: JournalCursor, var source: InvalidationError
    ) -> Self:
        return Self(_Notification(after, source^))

    def kind(self) -> Int:
        if self._arm.isa[_Journal[Self.J]]():
            return 0
        if self._arm.isa[_Boundary[0]]():
            return 1
        if self._arm.isa[_Boundary[1]]():
            return 2
        if self._arm.isa[_Invalid]():
            return 3
        if self._arm.isa[_Notification]():
            return 4
        return 5

    def into_parts(deinit self) -> Self.Arms:
        return self._arm^


@fieldwise_init
struct _Invocation[
    F: def(JournalEntry) raises MemoryError -> CacheList[InvalidationKey],
    R: HasMemory & HasEventJournal,
](Movable):
    var observation: EventObservation[Self.F]
    var stream: JournalStream
    var after: JournalCursor
    var limit: Int
    var construction: EffectConstruction[
        EventObservationError[Self.R.Journal.Error], Self.R
    ]


@fieldwise_init
struct _Publication[J: Movable & Deinitable](Movable):
    var after: JournalCursor
    var next: JournalCursor
    var has_more: Bool


def _journal_error[
    J: Movable & Deinitable
](var source: J) -> EventObservationError[J]:
    return .journal(source^)


def _notification_error[
    J: Movable & Deinitable
](after: JournalCursor, var source: InvalidationError) -> EventObservationError[
    J
]:
    return .notification(after, source^)


def _published[
    J: Movable & Deinitable, R: HasMemory
](
    capture: _Publication[J],
    var notification: Optional[PublishReport],
    mut env: R,
) -> Outcome[EventObservationReport, EventObservationError[J]]:
    if case .some(report) = notification:
        if report.dropped > 0:
            return .failure(
                EventObservationError[J](
                    _Dropped(capture.after, report.dropped)
                )
            )
    return .success(
        EventObservationReport(capture.next, capture.has_more, notification^)
    )


def _observed[
    F: def(JournalEntry) raises MemoryError -> CacheList[InvalidationKey],
    R: HasMemory & HasEventJournal,
](
    capture: SharedSlot[_Invocation[F, R]],
    var response: JournalResponse,
    mut env: R,
) -> Effect[EventObservationReport, EventObservationError[R.Journal.Error], R]:
    comptime Error = EventObservationError[R.Journal.Error]
    ref selected = capture.value().construction
    if response.kind != JournalRequest.Read or not response.page:
        return .die_with_storage(
            selected, Defect.library(LibraryDefect.MissingInterpreterOutcome)
        )
    var read = response.page.take()
    if read.kind == JournalReadOutcome.HistoryTruncated:
        return .from_result_once_with_storage(
            selected, .failure(Error.history_truncated(read.boundary))
        )
    if read.kind == JournalReadOutcome.CursorAhead:
        return .from_result_once_with_storage(
            selected, .failure(Error.cursor_ahead(read.boundary))
        )
    if read.kind != JournalReadOutcome.Complete or not read.read:
        return .die_with_storage(
            selected, Defect.library(LibraryDefect.MissingInterpreterOutcome)
        )
    var page = read.read.take()
    try:
        validate_journal_read(
            page,
            capture.value().stream,
            capture.value().after,
            capture.value().limit,
        )
    except issue:
        return .from_result_once_with_storage(
            selected,
            .failure(Error.invalid_journal_read(capture.value().after, issue)),
        )
    var keys: InvalidationKeys
    try:
        var values = PreparedValues[InvalidationKey]()
        var maximum_bytes = 0
        for index in range(len(page.entries)):
            ref entry = page.entries._unsafe_at(index)
            var part = capture.value().observation._keys.value()(entry)
            while case .some(var key) = part.pop_front():
                maximum_bytes = max(maximum_bytes, len(key.as_bytes()))
                _reserve_geometric(
                    values, env.memory(), _checked_add(len(values), 1)
                )
                values._unsafe_append_reserved(key^)
        keys = InvalidationKeys.prepare(
            values.as_span(), env.memory(), max(1, len(values)), maximum_bytes
        )
    except error:
        return .from_result_once_with_storage(
            selected,
            .failure(
                Error.notification(
                    capture.value().after, InvalidationError.from_memory(error^)
                )
            ),
        )
    var notification = capture.value().observation._registry.invalidate[R](
        keys^
    )
    var mapped = notification^.map_error_with_storage[
        JournalCursor, Error, _notification_error[R.Journal.Error]
    ](selected, capture.value().after)
    var publication = _Publication[R.Journal.Error](
        capture.value().after, page.next, page.has_more
    )
    try:
        return mapped^.flat_map_with_storage[
            Tuple[_Publication[R.Journal.Error], EffectConstruction[Error, R]],
            EventObservationReport,
            _finish_publication[R.Journal.Error, R],
        ](selected, (publication^, selected.try_clone()))
    except error:
        return .construction_refused(selected, error^)


def _finish_publication[
    J: Movable & Deinitable, R: HasMemory
](
    capture: Tuple[
        _Publication[J], EffectConstruction[EventObservationError[J], R]
    ],
    var notification: Optional[PublishReport],
    mut env: R,
) -> Effect[EventObservationReport, EventObservationError[J], R]:
    var result = _published[J, R](capture[0], notification^, env)
    return .from_result_once_with_storage(capture[1], result^)


def _read[
    F: def(JournalEntry) raises MemoryError -> CacheList[InvalidationKey],
    R: HasMemory & HasEventJournal,
](
    capture: SharedSlot[_Invocation[F, R]],
    var unit: NoneType,
    mut env: R,
) -> Effect[EventObservationReport, EventObservationError[R.Journal.Error], R]:
    comptime Error = EventObservationError[R.Journal.Error]
    ref selected = capture.value().construction
    try:
        var request = JournalRequest.read(
            capture.value().stream.try_clone(),
            capture.value().after,
            capture.value().limit,
            env.memory().try_clone(),
        )
        var read = journal_request_with_storage[
            Error, R, _journal_error[R.Journal.Error]
        ](selected, request^)
        return read^.flat_map_with_storage[
            SharedSlot[_Invocation[F, R]],
            EventObservationReport,
            _observed[F, R],
        ](selected, capture.try_clone())
    except error:
        return .construction_refused(selected, error^)


def _unit(unused: NoneType) -> NoneType:
    return None


@fieldwise_init
struct EventObservation[
    F: def(JournalEntry) raises MemoryError -> CacheList[InvalidationKey]
](Movable, UnsafeAuditedCapture):
    var _registry: InvalidationRegistry
    var _keys: SharedSlot[Self.F]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.F]()

    @staticmethod
    def new(
        var registry: InvalidationRegistry,
        var keys: Self.F,
        controls: PreparedMemory,
    ) raises MemoryError -> Self:
        require_owned_capture[Self.F]()
        return Self(
            registry^, controls.reserve[Self.F]().initialize(keys^).share()
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._registry.try_clone(), self._keys.try_clone())

    def reconcile[
        R: HasMemory & HasEventJournal
    ](
        self,
        construction: EffectConstruction[
            EventObservationError[R.Journal.Error], R
        ],
        var stream: JournalStream,
        after: JournalCursor,
        limit: JournalReadLimit,
    ) -> Effect[
        EventObservationReport, EventObservationError[R.Journal.Error], R
    ]:
        """Reconcile one validated page; publication failure retains `after`."""
        comptime Capture = _Invocation[Self.F, R]
        comptime Error = EventObservationError[R.Journal.Error]
        var retained: Self
        try:
            retained = self.try_clone()
        except error:
            return .from_result_once_with_storage(
                construction,
                .failure(
                    Error.notification(
                        after, InvalidationError.from_memory(error^)
                    )
                ),
            )
        try:
            var capture = (
                construction.memory()
                .reserve[Capture]()
                .initialize(
                    Capture(
                        retained^,
                        stream^,
                        after,
                        limit.value(),
                        construction.try_clone(),
                    )
                )
                .share()
            )
            var start = Effect[NoneType, Error, R].sync_with_storage[
                NoneType, _unit
            ](construction, None)
            return start^.flat_map_with_storage[
                SharedSlot[Capture], EventObservationReport, _read[Self.F, R]
            ](construction, capture^)
        except error:
            return .construction_refused(construction, error^)
