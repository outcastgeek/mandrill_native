"""Role-checked public replay records; raw journal identities remain internal."""
from std.utils import Variant
from ..core.encoded import EncodedValue
from ..core.identity import _ErasedIdentity
from ..memory.storage import PreparedMemory, MemoryError
from ..memory.buffer import PreparedValues
from .identity import WorkflowCompensationId, WorkflowRaceId, WorkflowActivityId
from .typed import WorkflowHead, RecordedActivity
from .children import RecordedChild
from .signals import RecordedSignal
from .types import WorkflowError, CompensationState, StoredWorkflowHead as _Head
from .lifecycle_types import WorkflowCheckpoint
from .types import (
    StoredRecordedActivity as _Activity,
    StoredRecordedChild as _Child,
    StoredRecordedSignal as _Signal,
    StoredRecordedCompensation as _Compensation,
    StoredRecordedRace as _Race,
)
from .history import (
    StoredWorkflowSnapshot as _Snapshot,
    StoredWorkflowHistoryRecord as _History,
)


def _take_compensation[
    B: EncodedValue
](var raw: _Compensation[_ErasedIdentity, B]) -> Tuple[
    _ErasedIdentity, Int, CompensationState[B]
]:
    return raw^.into_parts()


def _take_race(
    var raw: _Race[_ErasedIdentity],
) -> Tuple[_ErasedIdentity, _ErasedIdentity, Int]:
    return raw^.into_parts()


def _take_history[
    B: EncodedValue
](var raw: _History[_ErasedIdentity, B]) -> Variant[
    _Activity[_ErasedIdentity, B],
    _Child[_ErasedIdentity, B],
    _Signal[_ErasedIdentity, B],
    _Compensation[_ErasedIdentity, B],
    _Race[_ErasedIdentity],
]:
    return raw^.into_value()


def _take_snapshot[
    B: EncodedValue
](var raw: _Snapshot[_ErasedIdentity, B]) -> Tuple[
    _Head[_ErasedIdentity, B],
    PreparedValues[_Activity[_ErasedIdentity, B]],
    PreparedValues[_Child[_ErasedIdentity, B]],
    PreparedValues[_Signal[_ErasedIdentity, B]],
    PreparedValues[_Compensation[_ErasedIdentity, B]],
    PreparedValues[_Race[_ErasedIdentity]],
]:
    return raw^.into_parts()


struct RecordedCompensation[B: EncodedValue](Movable):
    var identity: WorkflowCompensationId
    var _order: UInt32
    var state: CompensationState[Self.B]

    def __init__(
        out self,
        *,
        var unsafe_identity: WorkflowCompensationId,
        checked_order: UInt32,
        var state: CompensationState[Self.B],
    ):
        self.identity = unsafe_identity^
        self._order = checked_order
        self.state = state^

    @staticmethod
    def new(
        var identity: WorkflowCompensationId,
        order: UInt32,
        var state: CompensationState[Self.B],
    ) raises WorkflowError -> Self:
        if order == 0:
            raise WorkflowError(WorkflowError.InvalidIdentity)
        return Self(
            unsafe_identity=identity^, checked_order=order, state=state^
        )

    def order(self) -> UInt32:
        return self._order

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            unsafe_identity=self.identity.try_clone(),
            checked_order=self._order,
            state=self.state.try_clone(),
        )

    @staticmethod
    def _from_raw(
        var raw: _Compensation[_ErasedIdentity, Self.B]
    ) raises WorkflowError -> Self:
        var identity, order, state = _take_compensation(raw^)
        if order <= 0 or order > Int(UInt32.max):
            raise WorkflowError(WorkflowError.InvalidIdentity)
        try:
            var typed = (
                identity^.into_stable[WorkflowCompensationId.RoleType, 6]()
            )
            return Self(
                unsafe_identity=typed^,
                checked_order=UInt32(order),
                state=state^,
            )
        except error:
            raise WorkflowError(WorkflowError.InvalidIdentity)

    def _erase(deinit self) -> _Compensation[_ErasedIdentity, Self.B]:
        var order = Int(self._order)
        return _Compensation(
            _ErasedIdentity.from_stable[WorkflowCompensationId.RoleType, 6](
                self.identity^
            ),
            order,
            self.state^,
        )


struct RecordedRace(Movable):
    var identity: WorkflowRaceId
    var winner: WorkflowActivityId
    var _attempt: UInt32

    def __init__(
        out self,
        *,
        var unsafe_identity: WorkflowRaceId,
        var winner: WorkflowActivityId,
        checked_attempt: UInt32,
    ):
        self.identity = unsafe_identity^
        self.winner = winner^
        self._attempt = checked_attempt

    @staticmethod
    def new(
        var identity: WorkflowRaceId,
        var winner: WorkflowActivityId,
        attempt: UInt32,
    ) raises WorkflowError -> Self:
        if attempt == 0:
            raise WorkflowError(WorkflowError.InvalidIdentity)
        return Self(
            unsafe_identity=identity^, winner=winner^, checked_attempt=attempt
        )

    def attempt(self) -> UInt32:
        return self._attempt

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            unsafe_identity=self.identity.try_clone(),
            winner=self.winner.try_clone(),
            checked_attempt=self._attempt,
        )

    @staticmethod
    def _from_raw(var raw: _Race[_ErasedIdentity]) raises WorkflowError -> Self:
        var identity, winner, attempt = _take_race(raw^)
        if attempt <= 0 or attempt > Int(UInt32.max):
            raise WorkflowError(WorkflowError.InvalidIdentity)
        try:
            var typed_identity = (
                identity^.into_stable[WorkflowRaceId.RoleType, 7]()
            )
            var typed_winner = (
                winner^.into_stable[WorkflowActivityId.RoleType, 3]()
            )
            return Self(
                unsafe_identity=typed_identity^,
                winner=typed_winner^,
                checked_attempt=UInt32(attempt),
            )
        except error:
            raise WorkflowError(WorkflowError.InvalidIdentity)

    def _erase(deinit self) -> _Race[_ErasedIdentity]:
        var attempt = Int(self._attempt)
        return _Race(
            _ErasedIdentity.from_stable[WorkflowRaceId.RoleType, 7](
                self.identity^
            ),
            _ErasedIdentity.from_stable[WorkflowActivityId.RoleType, 3](
                self.winner^
            ),
            attempt,
        )


@fieldwise_init
struct WorkflowHistoryRecord[B: EncodedValue](Movable):
    var value: Variant[
        RecordedActivity[Self.B],
        RecordedChild[Self.B],
        RecordedSignal[Self.B],
        RecordedCompensation[Self.B],
        RecordedRace,
    ]

    @staticmethod
    def _from_raw(
        var raw: _History[_ErasedIdentity, Self.B]
    ) raises WorkflowError -> Self:
        var value = _take_history(raw^)
        if value.isa[_Activity[_ErasedIdentity, Self.B]]():
            return Self(
                RecordedActivity[Self.B]._from_raw(
                    value^.unwrap[_Activity[_ErasedIdentity, Self.B]]()
                )
            )
        if value.isa[_Child[_ErasedIdentity, Self.B]]():
            return Self(
                RecordedChild[Self.B]._from_raw(
                    value^.unwrap[_Child[_ErasedIdentity, Self.B]]()
                )
            )
        if value.isa[_Signal[_ErasedIdentity, Self.B]]():
            return Self(
                RecordedSignal[Self.B]._from_raw(
                    value^.unwrap[_Signal[_ErasedIdentity, Self.B]]()
                )
            )
        if value.isa[_Compensation[_ErasedIdentity, Self.B]]():
            return Self(
                RecordedCompensation[Self.B]._from_raw(
                    value^.unwrap[_Compensation[_ErasedIdentity, Self.B]]()
                )
            )
        return Self(
            RecordedRace._from_raw(value^.unwrap[_Race[_ErasedIdentity]]())
        )


@fieldwise_init
struct WorkflowSnapshot[B: EncodedValue](Movable):
    var header: WorkflowHead[Self.B]
    var activities: PreparedValues[RecordedActivity[Self.B]]
    var children: PreparedValues[RecordedChild[Self.B]]
    var signals: PreparedValues[RecordedSignal[Self.B]]
    var compensations: PreparedValues[RecordedCompensation[Self.B]]
    var races: PreparedValues[RecordedRace]

    def checkpoint(self) raises MemoryError -> WorkflowCheckpoint[Self.B]:
        return self.header.checkpoint()

    def into_head(deinit self) -> WorkflowHead[Self.B]:
        return self.header^

    def into_parts(
        deinit self,
    ) -> Tuple[
        WorkflowHead[Self.B],
        PreparedValues[RecordedActivity[Self.B]],
        PreparedValues[RecordedChild[Self.B]],
        PreparedValues[RecordedSignal[Self.B]],
        PreparedValues[RecordedCompensation[Self.B]],
        PreparedValues[RecordedRace],
    ]:
        return (
            self.header^,
            self.activities^,
            self.children^,
            self.signals^,
            self.compensations^,
            self.races^,
        )

    def _erase(
        deinit self, memory: PreparedMemory
    ) raises WorkflowError -> _Snapshot[_ErasedIdentity, Self.B]:
        # Admit every raw vector before transferring any typed record owner.
        var activities: PreparedValues[_Activity[_ErasedIdentity, Self.B]]
        var children: PreparedValues[_Child[_ErasedIdentity, Self.B]]
        var signals: PreparedValues[_Signal[_ErasedIdentity, Self.B]]
        var compensations: PreparedValues[
            _Compensation[_ErasedIdentity, Self.B]
        ]
        var races: PreparedValues[_Race[_ErasedIdentity]]
        try:
            activities = PreparedValues[_Activity[_ErasedIdentity, Self.B]](
                memory, len(self.activities)
            )
            children = PreparedValues[_Child[_ErasedIdentity, Self.B]](
                memory, len(self.children)
            )
            signals = PreparedValues[_Signal[_ErasedIdentity, Self.B]](
                memory, len(self.signals)
            )
            compensations = PreparedValues[
                _Compensation[_ErasedIdentity, Self.B]
            ](memory, len(self.compensations))
            races = PreparedValues[_Race[_ErasedIdentity]](
                memory, len(self.races)
            )
        except error:
            raise WorkflowError.from_memory(error)
        var header, typed_activities, typed_children, typed_signals, typed_compensations, typed_races = (
            self^.into_parts()
        )
        while case .some(var value) = typed_activities.pop_front():
            activities._unsafe_append_reserved(value^._erase())
        while case .some(var value) = typed_children.pop_front():
            children._unsafe_append_reserved(value^._erase())
        while case .some(var value) = typed_signals.pop_front():
            signals._unsafe_append_reserved(value^._erase())
        while case .some(var value) = typed_compensations.pop_front():
            compensations._unsafe_append_reserved(value^._erase())
        while case .some(var value) = typed_races.pop_front():
            races._unsafe_append_reserved(value^._erase())
        return _Snapshot(
            header^._erase(),
            activities^,
            children^,
            signals^,
            compensations^,
            races^,
        )

    @staticmethod
    def _from_raw(
        var raw: _Snapshot[_ErasedIdentity, Self.B], memory: PreparedMemory
    ) raises WorkflowError -> Self:
        try:
            return Self.project(raw^, memory)
        except error:
            if error.isa[MemoryError]():
                raise WorkflowError.from_memory(error^.unwrap[MemoryError]())
            raise error^.unwrap[WorkflowError]()

    @staticmethod
    def project(
        var raw: _Snapshot[_ErasedIdentity, Self.B], memory: PreparedMemory
    ) raises Variant[WorkflowError, MemoryError] -> Self:
        var header, raw_activities, raw_children, raw_signals, raw_compensations, raw_races = _take_snapshot(
            raw^
        )
        # Admit all result vectors before transferring any raw application owner.
        var activities: PreparedValues[RecordedActivity[Self.B]]
        var children: PreparedValues[RecordedChild[Self.B]]
        var signals: PreparedValues[RecordedSignal[Self.B]]
        var compensations: PreparedValues[RecordedCompensation[Self.B]]
        var races: PreparedValues[RecordedRace]
        activities = PreparedValues[RecordedActivity[Self.B]](
            memory, len(raw_activities)
        )
        children = PreparedValues[RecordedChild[Self.B]](
            memory, len(raw_children)
        )
        signals = PreparedValues[RecordedSignal[Self.B]](
            memory, len(raw_signals)
        )
        compensations = PreparedValues[RecordedCompensation[Self.B]](
            memory, len(raw_compensations)
        )
        races = PreparedValues[RecordedRace](memory, len(raw_races))
        while case .some(var value) = raw_activities.pop_front():
            activities._unsafe_append_reserved(
                RecordedActivity[Self.B]._from_raw(value^)
            )
        while case .some(var value) = raw_children.pop_front():
            children._unsafe_append_reserved(
                RecordedChild[Self.B]._from_raw(value^)
            )
        while case .some(var value) = raw_signals.pop_front():
            signals._unsafe_append_reserved(
                RecordedSignal[Self.B]._from_raw(value^)
            )
        while case .some(var value) = raw_compensations.pop_front():
            compensations._unsafe_append_reserved(
                RecordedCompensation[Self.B]._from_raw(value^)
            )
        while case .some(var value) = raw_races.pop_front():
            races._unsafe_append_reserved(RecordedRace._from_raw(value^))
        var typed_header = WorkflowHead[Self.B]._from_raw(header^)
        return Self(
            typed_header^,
            activities^,
            children^,
            signals^,
            compensations^,
            races^,
        )
