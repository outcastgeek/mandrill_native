"""Caller-clock deadline waits recorded before workflow suspension."""
from std.builtin.rebind import rebind_var
from std.utils import Variant
from .snapshot import WorkflowSnapshot
from ..core.identity import _ErasedIdentity
from .types import (
    WorkflowStoredValue,
    StoredDeadlineWake as _Wake,
    StoredDeadlineClear as _Clear,
)
from ..core.computation import Effect
from ..core.outcome import Outcome
from ..memory.storage import HasMemory, PreparedMemory, MemoryError
from ..time.duration import UtcMillis
from .identity import WorkflowRunId
from .wait import RecordedDeadline
from .types import (
    HasWorkflowEngine,
    WorkflowError,
    DeadlineWait,
    StoredRecordedDeadline as _Deadline,
)
from .typed import _check, _raw_run


def _wait[
    R: HasMemory & HasWorkflowEngine,
    on_memory: def(MemoryError) thin -> R.Engine.Error,
](
    value: Tuple[WorkflowRunId, RecordedDeadline, UtcMillis], mut env: R
) -> Outcome[DeadlineWait, R.Engine.Error]:
    _check[R]()
    var run: WorkflowRunId
    var deadline: RecordedDeadline
    try:
        run = value[0].try_clone()
        deadline = value[1].try_clone()
    except error:
        return Outcome[DeadlineWait, R.Engine.Error].failure(on_memory(error))
    # SAFETY: the typed-provider check fixes the exact key layout.
    var raw = rebind_var[_Deadline[R.Engine.Key]](deadline^._erase())
    try:
        return Outcome[DeadlineWait, R.Engine.Error].success(
            env.workflow_engine().wait_deadline_now(
                _raw_run[R](run^), raw, value[2]
            )
        )
    except error:
        return Outcome[DeadlineWait, R.Engine.Error].failure(error^)


def wait_deadline[
    R: HasMemory & HasWorkflowEngine,
    on_memory: def(MemoryError) thin -> R.Engine.Error,
](
    var run: WorkflowRunId,
    var deadline: RecordedDeadline,
    now: UtcMillis,
    mut construction: PreparedMemory,
) -> Effect[DeadlineWait, R.Engine.Error, R]:
    _check[R]()
    return Effect[DeadlineWait, R.Engine.Error, R].leaf[
        Tuple[WorkflowRunId, RecordedDeadline, UtcMillis],
        _wait[R, on_memory],
        on_memory,
    ]((run^, deadline^, now), construction)


@fieldwise_init
struct _Changed[B: WorkflowStoredValue](Movable):
    var snapshot: WorkflowSnapshot[Self.B]

    def into_snapshot(deinit self) -> WorkflowSnapshot[Self.B]:
        return self.snapshot^


@fieldwise_init
struct _Unchanged[B: WorkflowStoredValue](Movable):
    var snapshot: WorkflowSnapshot[Self.B]

    def into_snapshot(deinit self) -> WorkflowSnapshot[Self.B]:
        return self.snapshot^


struct DeadlineClear[B: WorkflowStoredValue](Movable):
    var _arm: Variant[_Changed[Self.B], _Unchanged[Self.B]]

    def __init__(
        out self, *, var arm: Variant[_Changed[Self.B], _Unchanged[Self.B]]
    ):
        self._arm = arm^

    @staticmethod
    def cleared(var snapshot: WorkflowSnapshot[Self.B]) -> Self:
        return Self(
            arm=Variant[_Changed[Self.B], _Unchanged[Self.B]](
                _Changed(snapshot^)
            )
        )

    @staticmethod
    def unchanged(var snapshot: WorkflowSnapshot[Self.B]) -> Self:
        return Self(
            arm=Variant[_Changed[Self.B], _Unchanged[Self.B]](
                _Unchanged(snapshot^)
            )
        )

    @staticmethod
    def project(
        var decision: _Clear[_ErasedIdentity, Self.B], memory: PreparedMemory
    ) raises Variant[WorkflowError, MemoryError] -> Self:
        var changed, raw = decision^.into_parts()
        var snapshot = WorkflowSnapshot[Self.B].project(raw^, memory)
        if changed:
            return Self.cleared(snapshot^)
        return Self.unchanged(snapshot^)

    def is_cleared(self) -> Bool:
        return self._arm.isa[_Changed[Self.B]]()

    def is_unchanged(self) -> Bool:
        return self._arm.isa[_Unchanged[Self.B]]()

    def into_snapshot(deinit self) -> WorkflowSnapshot[Self.B]:
        if self._arm.isa[_Changed[Self.B]]():
            return self._arm^.unwrap[_Changed[Self.B]]().into_snapshot()
        return self._arm^.unwrap[_Unchanged[Self.B]]().into_snapshot()


struct DeadlineWake[B: WorkflowStoredValue](Movable):
    var _arm: Variant[_Changed[Self.B], _Unchanged[Self.B]]

    def __init__(
        out self, *, var arm: Variant[_Changed[Self.B], _Unchanged[Self.B]]
    ):
        self._arm = arm^

    @staticmethod
    def woken(var snapshot: WorkflowSnapshot[Self.B]) -> Self:
        return Self(
            arm=Variant[_Changed[Self.B], _Unchanged[Self.B]](
                _Changed(snapshot^)
            )
        )

    @staticmethod
    def unchanged(var snapshot: WorkflowSnapshot[Self.B]) -> Self:
        return Self(
            arm=Variant[_Changed[Self.B], _Unchanged[Self.B]](
                _Unchanged(snapshot^)
            )
        )

    @staticmethod
    def project(
        var decision: _Wake[_ErasedIdentity, Self.B], memory: PreparedMemory
    ) raises Variant[WorkflowError, MemoryError] -> Self:
        var changed, raw = decision^.into_parts()
        var snapshot = WorkflowSnapshot[Self.B].project(raw^, memory)
        if changed:
            return Self.woken(snapshot^)
        return Self.unchanged(snapshot^)

    def is_woken(self) -> Bool:
        return self._arm.isa[_Changed[Self.B]]()

    def is_unchanged(self) -> Bool:
        return self._arm.isa[_Unchanged[Self.B]]()

    def into_snapshot(deinit self) -> WorkflowSnapshot[Self.B]:
        if self._arm.isa[_Changed[Self.B]]():
            return self._arm^.unwrap[_Changed[Self.B]]().into_snapshot()
        return self._arm^.unwrap[_Unchanged[Self.B]]().into_snapshot()
