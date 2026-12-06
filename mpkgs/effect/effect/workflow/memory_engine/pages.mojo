"""Revision-fenced pages retain their own selected prepared row after engine writes."""
from std.utils.lock import BlockingScopedLock
from ...core.encoded import EncodedValue
from ...memory.storage import MemoryError, WeakSlot, _checked_add
from ...cache.index import CacheList
from ..types import WorkflowError
from ..history import (
    StoredWorkflowHistoryRecord as WorkflowHistoryRecord,
    PreparedWorkflowHistoryError,
    _PageTooWide,
    _CursorMismatch,
    _HistoryChanged,
    _Record,
)
from .state import _State
from .runtime import MemoryWorkflowEngine
from .journal import find


@fieldwise_init
struct PreparedWorkflowHistoryCursor[K: EncodedValue, B: EncodedValue](Movable):
    var engine: WeakSlot[_State[Self.K, Self.B]]
    var run: Self.K
    var revision: UInt64
    var next: Int

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.engine.try_clone(),
            self.run.try_clone(),
            self.revision,
            self.next,
        )


@fieldwise_init
struct PreparedWorkflowHistoryPage[K: EncodedValue, B: EncodedValue](Movable):
    var _records: CacheList[WorkflowHistoryRecord[Self.K, Self.B]]
    var next: Optional[PreparedWorkflowHistoryCursor[Self.K, Self.B]]

    def into_parts(
        deinit self,
    ) -> Tuple[
        CacheList[WorkflowHistoryRecord[Self.K, Self.B]],
        Optional[PreparedWorkflowHistoryCursor[Self.K, Self.B]],
    ]:
        return self._records^, self.next^

    def records(
        ref self,
    ) -> Span[
        mut=False, WorkflowHistoryRecord[Self.K, Self.B], origin_of(self)
    ]:
        var view = self._records.prepared.value().value().as_span()
        return Span(
            unsafe_ptr=Pointer[
                WorkflowHistoryRecord[Self.K, Self.B], origin_of(self)
            ](unsafe_from_address=Int(view.unsafe_ptr())),
            length=len(view),
        )

    def next_cursor(
        ref self,
    ) -> ref[self] Optional[PreparedWorkflowHistoryCursor[Self.K, Self.B]]:
        return self.next

    def into_next_cursor(
        deinit self,
    ) -> Optional[PreparedWorkflowHistoryCursor[Self.K, Self.B]]:
        return self.next.take() if self.next else None


def _copy[
    T: _Record, K: EncodedValue, B: EncodedValue
](
    source: CacheList[T],
    mut records: CacheList[WorkflowHistoryRecord[K, B]],
    mut skipped: Int,
    offset: Int,
    width: Int,
) raises MemoryError:
    for index in range(len(source)):
        if skipped >= offset and len(records) < width:
            records.push_reserved(
                WorkflowHistoryRecord[K, B](source.get(index).try_clone())
            )
        skipped += 1


def read_history_page[
    K: EncodedValue, B: EncodedValue
](
    engine: MemoryWorkflowEngine[K, B],
    run: K,
    cursor: Optional[PreparedWorkflowHistoryCursor[K, B]],
    limit: Int,
) raises PreparedWorkflowHistoryError -> PreparedWorkflowHistoryPage[K, B]:
    if limit <= 0:
        raise PreparedWorkflowHistoryError(
            MemoryError(MemoryError.InvalidRange)
        )
    var weak: WeakSlot[_State[K, B]]
    try:
        weak = engine._state.downgrade()
    except error:
        raise PreparedWorkflowHistoryError(error^)
    if cursor:
        ref prior = cursor.value()
        if (
            prior.engine._unsafe_header != engine._state._unsafe_header
            or prior.engine._unsafe_index != engine._state._unsafe_index
            or prior.engine._unsafe_generation != weak._unsafe_generation
            or not prior.run.equals(run)
        ):
            raise PreparedWorkflowHistoryError(_CursorMismatch())
    var state = engine._state._unsafe_mut_pointer()
    with BlockingScopedLock(Pointer(to=state[].gate)):
        var index = find(state[], run)
        if index < 0:
            raise PreparedWorkflowHistoryError(
                WorkflowError(WorkflowError.MissingRun)
            )
        ref current = state[].runs.get(index)
        if cursor and cursor.value().revision != current.revision:
            raise PreparedWorkflowHistoryError(_HistoryChanged())
        if not state[].prepared:
            raise PreparedWorkflowHistoryError(
                MemoryError(MemoryError.UnsupportedRunContract)
            )
        ref storage = state[].prepared.value()
        if limit > storage.capacity.records_per_page:
            raise PreparedWorkflowHistoryError(
                _PageTooWide(limit, storage.capacity.records_per_page)
            )
        var total = 0
        try:
            total = _checked_add(total, len(current.activities))
            total = _checked_add(total, len(current.children))
            total = _checked_add(total, len(current.signals))
            total = _checked_add(total, len(current.compensations))
            total = _checked_add(total, len(current.races))
        except error:
            raise PreparedWorkflowHistoryError(error^)
        var offset = cursor.value().next if cursor else 0
        if offset < 0 or offset > total:
            raise PreparedWorkflowHistoryError(_CursorMismatch())
        var width = min(limit, total - offset)
        try:
            var records = CacheList[WorkflowHistoryRecord[K, B]].checkout(
                storage.pages
            )
            var skipped = 0
            _copy(current.activities, records, skipped, offset, width)
            _copy(current.children, records, skipped, offset, width)
            _copy(current.signals, records, skipped, offset, width)
            _copy(current.compensations, records, skipped, offset, width)
            _copy(current.races, records, skipped, offset, width)
            var next: Optional[PreparedWorkflowHistoryCursor[K, B]] = None
            if offset + width < total:
                next = PreparedWorkflowHistoryCursor[K, B](
                    weak^, run.try_clone(), current.revision, offset + width
                )
            return PreparedWorkflowHistoryPage[K, B](records^, next^)
        except error:
            raise PreparedWorkflowHistoryError(error^)


# Public role-checked projection retains the exact raw prepared row. A borrowed
# records view projects one requested owner through the existing canonical
# conversion; it never reinterprets unlike layouts or admits another page pool.
from ...core.identity import _ErasedIdentity
from ..identity import WorkflowRunId
from ..snapshot import WorkflowHistoryRecord as TypedHistoryRecord


@fieldwise_init
struct MemoryWorkflowHistoryCursor[B: EncodedValue](Movable):
    var _raw: PreparedWorkflowHistoryCursor[_ErasedIdentity, Self.B]

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._raw.try_clone())


@fieldwise_init
struct MemoryWorkflowHistoryRecords[B: EncodedValue, origin: ImmOrigin](
    Movable, Sized
):
    var _raw: Span[
        mut=False, WorkflowHistoryRecord[_ErasedIdentity, Self.B], Self.origin
    ]

    def __len__(self) -> Int:
        return len(self._raw)

    def get(
        self, index: Int
    ) raises WorkflowError -> TypedHistoryRecord[Self.B]:
        if index < 0 or index >= len(self._raw):
            raise WorkflowError.from_memory(
                MemoryError(MemoryError.InvalidRange)
            )
        var owned: WorkflowHistoryRecord[_ErasedIdentity, Self.B]
        try:
            owned = self._raw[index].try_clone()
        except error:
            raise WorkflowError.from_memory(error)
        return TypedHistoryRecord[Self.B]._from_raw(owned^)


@fieldwise_init
struct MemoryWorkflowHistoryPage[B: EncodedValue](Movable):
    var _records: CacheList[WorkflowHistoryRecord[_ErasedIdentity, Self.B]]
    var _next: Optional[MemoryWorkflowHistoryCursor[Self.B]]

    def records(
        ref self,
    ) -> MemoryWorkflowHistoryRecords[Self.B, origin_of(self)]:
        var raw = self._records.prepared.value().value().as_span()
        var borrowed = Span(
            unsafe_ptr=Pointer[
                WorkflowHistoryRecord[_ErasedIdentity, Self.B], origin_of(self)
            ](unsafe_from_address=Int(raw.unsafe_ptr())),
            length=len(raw),
        )
        return MemoryWorkflowHistoryRecords[Self.B, origin_of(self)](borrowed)

    def next_cursor(
        ref self,
    ) -> ref[self] Optional[MemoryWorkflowHistoryCursor[Self.B]]:
        return self._next

    def into_next_cursor(
        deinit self,
    ) -> Optional[MemoryWorkflowHistoryCursor[Self.B]]:
        return self._next.take() if self._next else None


def read_memory_history_page[
    B: EncodedValue
](
    engine: MemoryWorkflowEngine[_ErasedIdentity, B],
    run: WorkflowRunId,
    cursor: Optional[MemoryWorkflowHistoryCursor[B]],
    limit: Int,
) raises PreparedWorkflowHistoryError -> MemoryWorkflowHistoryPage[B]:
    var raw_cursor: Optional[
        PreparedWorkflowHistoryCursor[_ErasedIdentity, B]
    ] = None
    var raw_run: _ErasedIdentity
    try:
        raw_run = _ErasedIdentity.from_stable[WorkflowRunId.RoleType, 1](
            run.try_clone()
        )
        if cursor:
            raw_cursor = cursor.value()._raw.try_clone()
    except error:
        raise PreparedWorkflowHistoryError(error^)
    var raw = read_history_page(engine, raw_run, raw_cursor, limit)
    var records, next = raw^.into_parts()
    var typed_next: Optional[MemoryWorkflowHistoryCursor[B]] = None
    if next:
        typed_next = MemoryWorkflowHistoryCursor[B](next.take())
    return MemoryWorkflowHistoryPage[B](records^, typed_next^)
