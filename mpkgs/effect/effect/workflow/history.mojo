"""Generic stored snapshots and fixed-engine history pages.

Stored records retain provider keys; snapshot.mojo projects checked public
identity roles. FixedWorkflowHistory* pages/cursors belong to the engine whose
capacities are type parameters; memory_engine.pages retains its distinct
runtime-capacity engine cursors and page ownership.
"""
from std.utils import Variant
from std.utils.lock import BlockingScopedLock
from ..memory.storage import (
    PreparedMemory,
    MemoryError,
    Region,
    SlotPool,
    PoolLease,
    WeakSlot,
    _checked_add,
)
from ..memory.buffer import PreparedValues
from .types import (
    WorkflowStoredValue,
    StoredWorkflowHead as WorkflowHead,
    StoredWorkflowCheckpoint as WorkflowCheckpoint,
    WorkflowError,
    StoredRecordedActivity,
    StoredRecordedChild,
    StoredRecordedSignal,
    StoredRecordedCompensation,
    StoredRecordedRace,
    StoredRecordedDeadline as RecordedDeadline,
    StoredWorkflowWait as WorkflowWait,
    StoredWorkflowWakeReason as WorkflowWakeReason,
    EncodedWorkflowOutcome,
)
from .engine import PreparedWorkflowEngine
from .journal.state import _State, _Run


trait _Record(Deinitable, Movable):
    def try_clone(self) raises MemoryError -> Self:
        ...


__extension StoredRecordedActivity(_Record):
    pass


__extension StoredRecordedChild(_Record):
    pass


__extension StoredRecordedSignal(_Record):
    pass


__extension StoredRecordedCompensation(_Record):
    pass


__extension StoredRecordedRace(_Record):
    pass


def _copy_sequence[
    T: _Record, K: WorkflowStoredValue, B: WorkflowStoredValue, count: Int
](
    sequence: Array[Optional[T], count],
    mut output: PreparedValues[StoredWorkflowHistoryRecord[K, B]],
    mut visited: Int,
    offset: Int,
    width: Int,
) raises MemoryError:
    for index in range(count):
        if sequence[index]:
            if visited >= offset and len(output) < width:
                output.append(
                    StoredWorkflowHistoryRecord[K, B](
                        sequence[index].value().try_clone()
                    )
                )
            visited += 1


@fieldwise_init
struct StoredWorkflowHistoryRecord[
    K: WorkflowStoredValue, B: WorkflowStoredValue
](Movable):
    var value: Variant[
        StoredRecordedActivity[Self.K, Self.B],
        StoredRecordedChild[Self.K, Self.B],
        StoredRecordedSignal[Self.K, Self.B],
        StoredRecordedCompensation[Self.K, Self.B],
        StoredRecordedRace[Self.K],
    ]

    def into_value(
        deinit self,
    ) -> Variant[
        StoredRecordedActivity[Self.K, Self.B],
        StoredRecordedChild[Self.K, Self.B],
        StoredRecordedSignal[Self.K, Self.B],
        StoredRecordedCompensation[Self.K, Self.B],
        StoredRecordedRace[Self.K],
    ]:
        return self.value^

    def try_clone(self) raises MemoryError -> Self:
        if self.value.isa[StoredRecordedActivity[Self.K, Self.B]]():
            return Self(
                self.value[StoredRecordedActivity[Self.K, Self.B]].try_clone()
            )
        if self.value.isa[StoredRecordedChild[Self.K, Self.B]]():
            return Self(
                self.value[StoredRecordedChild[Self.K, Self.B]].try_clone()
            )
        if self.value.isa[StoredRecordedSignal[Self.K, Self.B]]():
            return Self(
                self.value[StoredRecordedSignal[Self.K, Self.B]].try_clone()
            )
        if self.value.isa[StoredRecordedCompensation[Self.K, Self.B]]():
            return Self(
                self.value[
                    StoredRecordedCompensation[Self.K, Self.B]
                ].try_clone()
            )
        if self.value.isa[StoredRecordedRace[Self.K]]():
            return Self(self.value[StoredRecordedRace[Self.K]].try_clone())
        raise MemoryError(MemoryError.UnsupportedRunContract)


@fieldwise_init
struct StoredWorkflowSnapshot[K: WorkflowStoredValue, B: WorkflowStoredValue](
    Movable
):
    var header: WorkflowHead[Self.K, Self.B]
    var activities: PreparedValues[StoredRecordedActivity[Self.K, Self.B]]
    var children: PreparedValues[StoredRecordedChild[Self.K, Self.B]]
    var signals: PreparedValues[StoredRecordedSignal[Self.K, Self.B]]
    var compensations: PreparedValues[
        StoredRecordedCompensation[Self.K, Self.B]
    ]
    var races: PreparedValues[StoredRecordedRace[Self.K]]

    def into_parts(
        deinit self,
    ) -> Tuple[
        WorkflowHead[Self.K, Self.B],
        PreparedValues[StoredRecordedActivity[Self.K, Self.B]],
        PreparedValues[StoredRecordedChild[Self.K, Self.B]],
        PreparedValues[StoredRecordedSignal[Self.K, Self.B]],
        PreparedValues[StoredRecordedCompensation[Self.K, Self.B]],
        PreparedValues[StoredRecordedRace[Self.K]],
    ]:
        return (
            self.header^,
            self.activities^,
            self.children^,
            self.signals^,
            self.compensations^,
            self.races^,
        )

    def checkpoint(self) -> WorkflowCheckpoint:
        return self.header.checkpoint()

    def head(self) raises MemoryError -> WorkflowHead[Self.K, Self.B]:
        var outcome: Optional[EncodedWorkflowOutcome[Self.B]] = None
        var deadline: Optional[RecordedDeadline[Self.K]] = None
        var waiting: Optional[WorkflowWait[Self.K]] = None
        var wake: Optional[WorkflowWakeReason[Self.K]] = None
        if self.header.outcome:
            outcome = self.header.outcome.value().try_clone()
        if self.header.deadline:
            deadline = self.header.deadline.value().try_clone()
        if self.header.waiting_on:
            waiting = self.header.waiting_on.value().try_clone()
        if self.header.wake_reason:
            wake = self.header.wake_reason.value().try_clone()
        return WorkflowHead(
            self.header.handle.try_clone(),
            self.header.compatibility.try_clone(),
            self.header.encoded_input.try_clone(),
            outcome^,
            self.header.status,
            self.header.execution,
            self.header.history_revision,
            waiting^,
            wake^,
            deadline^,
        )

    def into_head(deinit self) -> WorkflowHead[Self.K, Self.B]:
        return self.header^


def _snapshot_sequence[
    T: _Record, count: Int
](
    sequence: Array[Optional[T], count], memory: PreparedMemory
) raises MemoryError -> PreparedValues[T]:
    var length = 0
    for index in range(count):
        length += Int(Bool(sequence[index]))
    var result = PreparedValues[T](memory, length)
    for index in range(count):
        if sequence[index]:
            result.append(sequence[index].value().try_clone())
    return result^


def snapshot_record[
    K: WorkflowStoredValue, B: WorkflowStoredValue, history: Int
](
    record: _Run[K, B, history],
    memory: PreparedMemory,
) raises MemoryError -> StoredWorkflowSnapshot[K, B]:
    """Read a record while its caller holds the engine gate; never mutate it."""
    var header = record.head()
    var activities = _snapshot_sequence(record.activities, memory)
    var children = _snapshot_sequence(record.children, memory)
    var signals = _snapshot_sequence(record.signals, memory)
    var compensations = _snapshot_sequence(record.compensations, memory)
    var races = _snapshot_sequence(record.races, memory)
    return StoredWorkflowSnapshot[K, B](
        header^, activities^, children^, signals^, compensations^, races^
    )


def read_snapshot_now[
    K: WorkflowStoredValue,
    B: WorkflowStoredValue,
    definitions: Int,
    runs: Int,
    history: Int,
](
    engine: PreparedWorkflowEngine[K, B, definitions, runs, history],
    run: K,
    memory: PreparedMemory,
) raises WorkflowError -> Optional[StoredWorkflowSnapshot[K, B]]:
    var state = engine._state._unsafe_mut_pointer()
    with BlockingScopedLock(Pointer(to=state[].gate)):
        if state[].closed:
            raise WorkflowError(WorkflowError.EngineShutdown)
        for index in range(runs):
            if case .some(ref record) = state[].run_table[index]:
                if record.handle.run.equals(run):
                    try:
                        return snapshot_record(record, memory)
                    except error:
                        raise WorkflowError.from_memory(error^)
    return None


@fieldwise_init
struct _PageTooWide(ImplicitlyCopyable, Movable):
    var requested: Int
    var capacity: Int


@fieldwise_init
struct _CursorMismatch(ImplicitlyCopyable, Movable):
    pass


@fieldwise_init
struct _HistoryChanged(ImplicitlyCopyable, Movable):
    pass


@fieldwise_init
struct PreparedWorkflowHistoryError(Movable):
    var cause: Variant[
        WorkflowError,
        MemoryError,
        _PageTooWide,
        _CursorMismatch,
        _HistoryChanged,
    ]


@fieldwise_init
struct FixedWorkflowHistoryCursor[
    K: WorkflowStoredValue,
    B: WorkflowStoredValue,
    definitions: Int,
    runs: Int,
    history: Int,
](Movable):
    var engine: WeakSlot[
        _State[Self.K, Self.B, Self.definitions, Self.runs, Self.history]
    ]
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
struct PreparedWorkflowHistoryStorage[
    K: WorkflowStoredValue, B: WorkflowStoredValue
](Movable):
    var pages: SlotPool[
        PreparedValues[StoredWorkflowHistoryRecord[Self.K, Self.B]]
    ]
    var records_per_page: Int

    @staticmethod
    def prepare[
        Tag: AnyType
    ](
        var region: Region[Tag], payloads: PreparedMemory, width: Int
    ) raises MemoryError -> Self:
        if width <= 0:
            raise MemoryError(MemoryError.InvalidRange)

        def initialize(
            index: Int,
        ) raises MemoryError {payloads, width} -> PreparedValues[
            StoredWorkflowHistoryRecord[Self.K, Self.B]
        ]:
            return PreparedValues[StoredWorkflowHistoryRecord[Self.K, Self.B]](
                payloads, width
            )

        return Self(
            region
            ^.prepare_pool[
                PreparedValues[StoredWorkflowHistoryRecord[Self.K, Self.B]]
            ](initialize),
            width,
        )

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.pages.try_clone(), self.records_per_page)


@fieldwise_init
struct FixedWorkflowHistoryPage[
    K: WorkflowStoredValue,
    B: WorkflowStoredValue,
    definitions: Int,
    runs: Int,
    history: Int,
](Movable):
    var _records: PoolLease[
        PreparedValues[StoredWorkflowHistoryRecord[Self.K, Self.B]]
    ]
    var next: Optional[
        FixedWorkflowHistoryCursor[
            Self.K, Self.B, Self.definitions, Self.runs, Self.history
        ]
    ]

    def records(
        ref self,
    ) -> Span[
        mut=False, StoredWorkflowHistoryRecord[Self.K, Self.B], origin_of(self)
    ]:
        var values = self._records.value().as_span()
        # The page owns the checked-out row throughout this borrowed view.
        return Span(
            unsafe_ptr=Pointer[
                StoredWorkflowHistoryRecord[Self.K, Self.B], origin_of(self)
            ](unsafe_from_address=Int(values.unsafe_ptr())),
            length=len(values),
        )

    def into_next_cursor(
        deinit self,
    ) -> Optional[
        FixedWorkflowHistoryCursor[
            Self.K, Self.B, Self.definitions, Self.runs, Self.history
        ]
    ]:
        return self.next.take() if self.next else None

    def __deinit__(deinit self):
        while case .some(var record) = self._records.value().pop():
            _ = record^
        _ = self._records^
        _ = self.next^


def read_history_page[
    K: WorkflowStoredValue,
    B: WorkflowStoredValue,
    definitions: Int,
    runs: Int,
    history: Int,
](
    engine: PreparedWorkflowEngine[K, B, definitions, runs, history],
    run: K,
    cursor: Optional[
        FixedWorkflowHistoryCursor[K, B, definitions, runs, history]
    ],
    limit: Int,
    storage: PreparedWorkflowHistoryStorage[K, B],
) raises PreparedWorkflowHistoryError -> FixedWorkflowHistoryPage[
    K, B, definitions, runs, history
]:
    if limit <= 0:
        raise PreparedWorkflowHistoryError(
            MemoryError(MemoryError.InvalidRange)
        )
    if cursor:
        ref previous = cursor.value()
        if (
            previous.engine._unsafe_header != engine._state._unsafe_header
            or previous.engine._unsafe_index != engine._state._unsafe_index
            or not previous.run.equals(run)
        ):
            raise PreparedWorkflowHistoryError(_CursorMismatch())
    var row: PoolLease[PreparedValues[StoredWorkflowHistoryRecord[K, B]]]
    var weak: WeakSlot[_State[K, B, definitions, runs, history]]
    var owned_run: K
    try:
        weak = engine._state.downgrade()
        owned_run = run.try_clone()
    except error:
        raise PreparedWorkflowHistoryError(error^)
    if (
        cursor
        and cursor.value().engine._unsafe_generation != weak._unsafe_generation
    ):
        raise PreparedWorkflowHistoryError(_CursorMismatch())
    var state = engine._state._unsafe_mut_pointer()
    with BlockingScopedLock(Pointer(to=state[].gate)):
        for index in range(runs):
            if case .some(ref record) = state[].run_table[index]:
                if not record.handle.run.equals(run):
                    continue
                if cursor and cursor.value().revision != record.revision:
                    raise PreparedWorkflowHistoryError(_HistoryChanged())
                if limit > storage.records_per_page:
                    raise PreparedWorkflowHistoryError(
                        _PageTooWide(limit, storage.records_per_page)
                    )
                var total = 0
                try:
                    for i in range(history):
                        total = _checked_add(
                            total, Int(Bool(record.activities[i]))
                        )
                        total = _checked_add(
                            total, Int(Bool(record.children[i]))
                        )
                        total = _checked_add(
                            total, Int(Bool(record.signals[i]))
                        )
                        total = _checked_add(
                            total, Int(Bool(record.compensations[i]))
                        )
                        total = _checked_add(total, Int(Bool(record.races[i])))
                except error:
                    raise PreparedWorkflowHistoryError(error^)
                var offset = cursor.value().next if cursor else 0
                if offset < 0 or offset > total:
                    raise PreparedWorkflowHistoryError(_CursorMismatch())
                var width = min(limit, total - offset)
                var result: FixedWorkflowHistoryPage[
                    K, B, definitions, runs, history
                ]
                try:
                    row = storage.pages.try_checkout()
                    result = FixedWorkflowHistoryPage[
                        K, B, definitions, runs, history
                    ](row^, None)
                    var visited = 0
                    _copy_sequence(
                        record.activities,
                        result._records.value(),
                        visited,
                        offset,
                        width,
                    )
                    _copy_sequence(
                        record.children,
                        result._records.value(),
                        visited,
                        offset,
                        width,
                    )
                    _copy_sequence(
                        record.signals,
                        result._records.value(),
                        visited,
                        offset,
                        width,
                    )
                    _copy_sequence(
                        record.compensations,
                        result._records.value(),
                        visited,
                        offset,
                        width,
                    )
                    _copy_sequence(
                        record.races,
                        result._records.value(),
                        visited,
                        offset,
                        width,
                    )
                    if offset + width < total:
                        result.next = FixedWorkflowHistoryCursor[
                            K, B, definitions, runs, history
                        ](weak^, owned_run^, record.revision, offset + width)
                    return result^
                except error:
                    raise PreparedWorkflowHistoryError(error^)
    raise PreparedWorkflowHistoryError(WorkflowError(WorkflowError.MissingRun))


# Compatibility spellings refer to the same canonical storage/command types.
# Checked public records retain their own role-specific identity and conversions.
comptime WorkflowHistoryRecord = StoredWorkflowHistoryRecord
comptime WorkflowSnapshot = StoredWorkflowSnapshot
comptime PreparedWorkflowHistoryCursor = FixedWorkflowHistoryCursor
comptime PreparedWorkflowHistoryPage = FixedWorkflowHistoryPage
