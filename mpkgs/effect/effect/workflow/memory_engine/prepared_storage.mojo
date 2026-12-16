"""Caller-funded independent tables, per-run histories and retained page rows."""
from ...core.encoded import EncodedValue
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...memory.storage import MemoryPlan, MemoryError, SlotPool, _checked_add
from ...memory.buffer import PreparedValues
from ...cache.index import CacheList, _row_bytes, _prepare_rows
from ..types import (
    StoredWorkflowRegistration as WorkflowRegistration,
    StoredRecordedActivity as RecordedActivity,
    StoredRecordedChild as RecordedChild,
    StoredRecordedSignal as RecordedSignal,
    StoredRecordedCompensation as RecordedCompensation,
    StoredRecordedRace as RecordedRace,
)
from ..history import StoredWorkflowHistoryRecord as WorkflowHistoryRecord
from .state import _Run
from .capacity import PreparedWorkflowCapacity


struct _Definitions:
    pass


struct _Runs:
    pass


struct _Activities:
    pass


struct _Children:
    pass


struct _Signals:
    pass


struct _Compensations:
    pass


struct _Races:
    pass


struct _Pages:
    pass


struct _Descendants:
    pass


@fieldwise_init
struct PreparedWorkflowHistories[K: EncodedValue, B: EncodedValue](Movable):
    var activities: CacheList[RecordedActivity[Self.K, Self.B]]
    var children: CacheList[RecordedChild[Self.K, Self.B]]
    var signals: CacheList[RecordedSignal[Self.K, Self.B]]
    var compensations: CacheList[RecordedCompensation[Self.K, Self.B]]
    var races: CacheList[RecordedRace[Self.K]]

    def into_parts(
        deinit self,
    ) -> Tuple[
        CacheList[RecordedActivity[Self.K, Self.B]],
        CacheList[RecordedChild[Self.K, Self.B]],
        CacheList[RecordedSignal[Self.K, Self.B]],
        CacheList[RecordedCompensation[Self.K, Self.B]],
        CacheList[RecordedRace[Self.K]],
    ]:
        return (
            self.activities^,
            self.children^,
            self.signals^,
            self.compensations^,
            self.races^,
        )


@fieldwise_init
struct PreparedWorkflowStorage[K: EncodedValue, B: EncodedValue](
    Movable, UnsafeAuditedCapture
):
    var capacity: PreparedWorkflowCapacity
    var definitions: Optional[
        SlotPool[PreparedValues[WorkflowRegistration[Self.K, Self.B]]]
    ]
    var runs: Optional[SlotPool[PreparedValues[_Run[Self.K, Self.B]]]]
    var activities: SlotPool[PreparedValues[RecordedActivity[Self.K, Self.B]]]
    var children: SlotPool[PreparedValues[RecordedChild[Self.K, Self.B]]]
    var signals: SlotPool[PreparedValues[RecordedSignal[Self.K, Self.B]]]
    var compensations: SlotPool[
        PreparedValues[RecordedCompensation[Self.K, Self.B]]
    ]
    var races: SlotPool[PreparedValues[RecordedRace[Self.K]]]
    var pages: SlotPool[PreparedValues[WorkflowHistoryRecord[Self.K, Self.B]]]
    var descendants: SlotPool[PreparedValues[Self.K]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.K]()
        require_owned_capture[Self.B]()

    @staticmethod
    def storage_bytes(
        capacity: PreparedWorkflowCapacity,
    ) raises MemoryError -> Int:
        capacity.validate()
        var total = 0
        total = _checked_add(
            total,
            _row_bytes[WorkflowRegistration[Self.K, Self.B]](
                1, capacity.definitions
            ),
        )
        total = _checked_add(
            total, _row_bytes[_Run[Self.K, Self.B]](1, capacity.runs)
        )
        total = _checked_add(
            total,
            _row_bytes[RecordedActivity[Self.K, Self.B]](
                capacity.runs, capacity.activities_per_run
            ),
        )
        total = _checked_add(
            total,
            _row_bytes[RecordedChild[Self.K, Self.B]](
                capacity.runs, capacity.children_per_run
            ),
        )
        total = _checked_add(
            total,
            _row_bytes[RecordedSignal[Self.K, Self.B]](
                capacity.runs, capacity.signals_per_run
            ),
        )
        total = _checked_add(
            total,
            _row_bytes[RecordedCompensation[Self.K, Self.B]](
                capacity.runs, capacity.compensations_per_run
            ),
        )
        total = _checked_add(
            total,
            _row_bytes[RecordedRace[Self.K]](
                capacity.runs, capacity.races_per_run
            ),
        )
        total = _checked_add(
            total,
            _row_bytes[WorkflowHistoryRecord[Self.K, Self.B]](
                capacity.pages, capacity.records_per_page
            ),
        )
        total = _checked_add(
            total, _row_bytes[Self.K](1, capacity.descendant_capacity())
        )
        return total

    @staticmethod
    def prepare(
        plan: MemoryPlan, capacity: PreparedWorkflowCapacity
    ) raises MemoryError -> Self:
        _ = Self.storage_bytes(capacity)
        var definitions = _prepare_rows[
            WorkflowRegistration[Self.K, Self.B], _Definitions
        ](plan, 1, capacity.definitions)
        var runs = _prepare_rows[_Run[Self.K, Self.B], _Runs](
            plan, 1, capacity.runs
        )
        var activities = _prepare_rows[
            RecordedActivity[Self.K, Self.B], _Activities
        ](plan, capacity.runs, capacity.activities_per_run)
        var children = _prepare_rows[RecordedChild[Self.K, Self.B], _Children](
            plan, capacity.runs, capacity.children_per_run
        )
        var signals = _prepare_rows[RecordedSignal[Self.K, Self.B], _Signals](
            plan, capacity.runs, capacity.signals_per_run
        )
        var compensations = _prepare_rows[
            RecordedCompensation[Self.K, Self.B], _Compensations
        ](plan, capacity.runs, capacity.compensations_per_run)
        var races = _prepare_rows[RecordedRace[Self.K], _Races](
            plan, capacity.runs, capacity.races_per_run
        )
        var pages = _prepare_rows[
            WorkflowHistoryRecord[Self.K, Self.B], _Pages
        ](plan, capacity.pages, capacity.records_per_page)
        var descendants = _prepare_rows[Self.K, _Descendants](
            plan, 1, capacity.descendant_capacity()
        )
        return Self(
            capacity.copy(),
            Optional(value=definitions^),
            Optional(value=runs^),
            activities^,
            children^,
            signals^,
            compensations^,
            races^,
            pages^,
            descendants^,
        )

    def try_clone(self) raises MemoryError -> Self:
        var definitions: Optional[
            SlotPool[PreparedValues[WorkflowRegistration[Self.K, Self.B]]]
        ] = None
        if self.definitions:
            definitions = self.definitions.value().try_clone()
        var runs: Optional[
            SlotPool[PreparedValues[_Run[Self.K, Self.B]]]
        ] = None
        if self.runs:
            runs = self.runs.value().try_clone()
        return Self(
            self.capacity.copy(),
            definitions^,
            runs^,
            self.activities.try_clone(),
            self.children.try_clone(),
            self.signals.try_clone(),
            self.compensations.try_clone(),
            self.races.try_clone(),
            self.pages.try_clone(),
            self.descendants.try_clone(),
        )

    def take_definitions(
        mut self,
    ) raises MemoryError -> CacheList[WorkflowRegistration[Self.K, Self.B]]:
        if not self.definitions:
            raise MemoryError(MemoryError.NoSlot)
        var row = self.definitions.value().try_checkout()
        self.definitions = None
        return CacheList[WorkflowRegistration[Self.K, Self.B]](loan=row^)

    def take_runs(
        mut self,
    ) raises MemoryError -> CacheList[_Run[Self.K, Self.B]]:
        if not self.runs:
            raise MemoryError(MemoryError.NoSlot)
        var row = self.runs.value().try_checkout()
        self.runs = None
        return CacheList[_Run[Self.K, Self.B]](loan=row^)

    def histories(
        self,
    ) raises MemoryError -> PreparedWorkflowHistories[Self.K, Self.B]:
        var activities = CacheList[RecordedActivity[Self.K, Self.B]].checkout(
            self.activities
        )
        var children = CacheList[RecordedChild[Self.K, Self.B]].checkout(
            self.children
        )
        var signals = CacheList[RecordedSignal[Self.K, Self.B]].checkout(
            self.signals
        )
        var compensations = CacheList[
            RecordedCompensation[Self.K, Self.B]
        ].checkout(self.compensations)
        var races = CacheList[RecordedRace[Self.K]].checkout(self.races)
        return PreparedWorkflowHistories[Self.K, Self.B](
            activities^, children^, signals^, compensations^, races^
        )
