"""Durable-only composition adapters over existing workflow and graph engines."""
from std.builtin.rebind import rebind_var
from ..core.computation import (
    Effect,
    EffectConstruction,
    EffectIterator,
    HasMemory,
)
from ..core.outcome import Outcome
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import PreparedMemory, MemoryError
from ..time.duration import HasWallClock
from .durable import Durable
from .types import HasWorkflowEngine, DeadlineWait
from .identity import WorkflowRunId
from .wait import RecordedDeadline
from .activity_definition import WorkflowActivity
from .typed_activity import ActivityAttempt, ActivityRunError, run_activity
from .durable_deferred import (
    DurableDeferred,
    DurableSignalWait,
    DurableSignalError,
)
from .durable_clock import DurableClock, DurableClockError
from .children import DurableChild, ChildWait, ChildTerminal


@fieldwise_init
struct _OwnedIterator[
    Items: IterableOwned & Movable & Deinitable, A: Movable & Deinitable
](EffectIterator, UnsafeAuditedCapture):
    comptime Item = Self.A
    var iterator: Self.Items.IteratorOwnedType

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self.Items.IteratorOwnedType.Element == Self.A
        ), "owned iterator element must preserve the durable body input"
        # The associated owned iterator is created only by consuming this
        # checked collection; it cannot borrow the discarded collection.
        require_owned_capture[Self.Items]()
        require_owned_capture[Self.A]()

    def next(mut self) -> Optional[Self.A]:
        try:
            return rebind_var[Self.A](self.iterator.__next__())
        except:
            return None


@fieldwise_init
struct _Each[
    C: Movable & Deinitable,
    Items: IterableOwned & Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
](Movable, UnsafeAuditedCapture):
    var capture: Self.C
    var items: def(Self.C) thin -> Self.Items
    var body: def(Self.C, var Self.A) thin -> Durable[NoneType, Self.E, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        comptime assert (
            Self.Items.IteratorOwnedType.Element == Self.A
        ), "for_each body must accept the owned iterable element"

    @staticmethod
    def make(capture: Self, env: Self.R) -> _OwnedIterator[Self.Items, Self.A]:
        var values = capture.items(capture.capture)
        return _OwnedIterator[Self.Items, Self.A](values^.__iter__())

    @staticmethod
    def step(
        capture: Self, var item: Self.A, mut env: Self.R
    ) -> Effect[NoneType, Self.E, Self.R]:
        return capture.body(capture.capture, item^)._into_effect()


def for_each[
    C: Movable & Deinitable,
    Items: IterableOwned & Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    items: def(C) thin -> Items,
    body: def(C, var A) thin -> Durable[NoneType, E, R],
    on_memory: def(MemoryError) thin -> E,
](var capture: C, mut construction: PreparedMemory) -> Durable[NoneType, E, R]:
    """Rebuild an owned iterator each run; the canonical loop awaits each body.
    """
    comptime Capture = _Each[C, Items, A, E, R]
    comptime It = _OwnedIterator[Items, A]
    return Durable[NoneType, E, R]._from_effect(
        Effect[NoneType, E, R].for_each_sequential[
            Capture, It, Capture.make, Capture.step, on_memory
        ](Capture(capture^, items, body), construction)
    )


def activity[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory & HasWorkflowEngine,
    F: def() -> Effect[Outcome[A, E], B, R],
](
    construction: EffectConstruction[ActivityRunError[R.Engine.Error, B], R],
    description: WorkflowActivity[A, E],
    var run: WorkflowRunId,
    attempt: ActivityAttempt,
    var body: F,
) -> Durable[Outcome[A, E], ActivityRunError[R.Engine.Error, B], R]:
    return Durable[
        Outcome[A, E], ActivityRunError[R.Engine.Error, B], R
    ]._from_effect(
        run_activity[A, E, B, R, F](
            description, run^, attempt, body^, construction
        )
    )


def signal[
    A: Movable & Deinitable, R: HasMemory & HasWorkflowEngine
](
    construction: EffectConstruction[DurableSignalError[R.Engine.Error], R],
    token: DurableDeferred[A],
) -> Durable[DurableSignalWait[A], DurableSignalError[R.Engine.Error], R]:
    return Durable[
        DurableSignalWait[A], DurableSignalError[R.Engine.Error], R
    ]._from_effect(token.wait[R](construction))


def deadline[
    R: HasMemory & HasWorkflowEngine & HasWallClock,
    on_memory: def(MemoryError) thin -> R.Engine.Error,
](
    var run: WorkflowRunId,
    var value: RecordedDeadline,
    mut construction: PreparedMemory,
) -> Durable[
    DeadlineWait, DurableClockError[R.Engine.Error, R.WallClockType.Failure], R
]:
    return Durable[
        DeadlineWait,
        DurableClockError[R.Engine.Error, R.WallClockType.Failure],
        R,
    ]._from_effect(
        DurableClock.wait_until[R, on_memory](run^, value^, construction)
    )


def child_wait[
    R: HasMemory & HasWorkflowEngine
](
    construction: EffectConstruction[R.Engine.Error, R],
    var parent: WorkflowRunId,
    var child: WorkflowRunId,
) -> Durable[ChildWait[ChildTerminal[R.Engine.Bytes]], R.Engine.Error, R]:
    return DurableChild.wait[R](construction, parent^, child^)


from .durable_branch import DurableBranch
from .durable_retry import DurableRetry, DurableRetryPolicy, DurableRetryError
from .durable_parallel import DurableParallel, DurableParallelError
from ..memory.buffer import PreparedValues
from ..runtime.shared_fork import HasTaskSpawner
from ..runtime.parallel import PositiveWidth
from ..scope.execution import PreparedScopedExecution


def retry[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory & HasWorkflowEngine,
    F: def() -> Effect[Outcome[A, E], B, R],
](
    construction: EffectConstruction[DurableRetryError[R.Engine.Error, B], R],
    var run: WorkflowRunId,
    var branch: DurableBranch[A, E, B, R, F],
    policy: DurableRetryPolicy,
) -> Durable[Outcome[A, E], DurableRetryError[R.Engine.Error, B], R]:
    return Durable[
        Outcome[A, E], DurableRetryError[R.Engine.Error, B], R
    ]._from_effect(
        DurableRetry.run[A, E, B, R, F](run^, branch^, policy, construction)
    )


def retry_mapped[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory & HasWorkflowEngine,
    F: def() -> Effect[Outcome[A, E], B, R],
    T: Movable & Deinitable,
](
    construction: EffectConstruction[T, R],
    var run: WorkflowRunId,
    var branch: DurableBranch[A, E, B, R, F],
    policy: DurableRetryPolicy,
    map_retry: def(var DurableRetryError[R.Engine.Error, B]) thin -> T,
) -> Durable[Outcome[A, E], T, R]:
    return Durable[Outcome[A, E], T, R]._from_effect(
        DurableRetry.run_mapped[A, E, B, R, F, T](
            run^, branch^, policy, construction, map_retry
        )
    )


def parallel[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasTaskSpawner & HasWorkflowEngine & Deinitable,
    F: def() -> Effect[Outcome[A, E], B, R],
](
    construction: EffectConstruction[
        DurableParallelError[R.Engine.Error, B], R
    ],
    execution: PreparedScopedExecution[DurableParallelError[R.Engine.Error, B]],
    var run: WorkflowRunId,
    attempt: ActivityAttempt,
    width: PositiveWidth,
    var branches: PreparedValues[DurableBranch[A, E, B, R, F]],
) -> Durable[
    PreparedValues[Outcome[A, E]], DurableParallelError[R.Engine.Error, B], R
]:
    return Durable[
        PreparedValues[Outcome[A, E]],
        DurableParallelError[R.Engine.Error, B],
        R,
    ]._from_effect(
        DurableParallel.all[A, E, B, R, F](
            construction, execution, run^, attempt, width, branches^
        )
    )


def parallel_mapped[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasTaskSpawner & HasWorkflowEngine & Deinitable,
    F: def() -> Effect[Outcome[A, E], B, R],
    T: Movable & Deinitable,
    map_branch: def(var DurableParallelError[R.Engine.Error, B]) thin -> T,
](
    construction: EffectConstruction[T, R],
    execution: PreparedScopedExecution[T],
    var run: WorkflowRunId,
    attempt: ActivityAttempt,
    width: PositiveWidth,
    var branches: PreparedValues[DurableBranch[A, E, B, R, F]],
) -> Durable[PreparedValues[Outcome[A, E]], T, R]:
    return Durable[PreparedValues[Outcome[A, E]], T, R]._from_effect(
        DurableParallel.all_mapped[A, E, B, R, F, T, map_branch](
            construction, execution, run^, attempt, width, branches^
        )
    )


def parallel_retry[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasTaskSpawner & HasWorkflowEngine & Deinitable,
    F: def() -> Effect[Outcome[A, E], B, R],
](
    construction: EffectConstruction[DurableRetryError[R.Engine.Error, B], R],
    execution: PreparedScopedExecution[DurableRetryError[R.Engine.Error, B]],
    var run: WorkflowRunId,
    width: PositiveWidth,
    policy: DurableRetryPolicy,
    var branches: PreparedValues[DurableBranch[A, E, B, R, F]],
) -> Durable[
    PreparedValues[Outcome[A, E]], DurableRetryError[R.Engine.Error, B], R
]:
    return Durable[
        PreparedValues[Outcome[A, E]], DurableRetryError[R.Engine.Error, B], R
    ]._from_effect(
        DurableParallel.all_retry[A, E, B, R, F](
            construction, execution, run^, width, policy, branches^
        )
    )


def parallel_retry_mapped[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasTaskSpawner & HasWorkflowEngine & Deinitable,
    F: def() -> Effect[Outcome[A, E], B, R],
    T: Movable & Deinitable,
    map_retry: def(var DurableRetryError[R.Engine.Error, B]) thin -> T,
](
    construction: EffectConstruction[T, R],
    execution: PreparedScopedExecution[T],
    var run: WorkflowRunId,
    width: PositiveWidth,
    policy: DurableRetryPolicy,
    var branches: PreparedValues[DurableBranch[A, E, B, R, F]],
) -> Durable[PreparedValues[Outcome[A, E]], T, R]:
    return Durable[PreparedValues[Outcome[A, E]], T, R]._from_effect(
        DurableParallel.all_retry_mapped[A, E, B, R, F, T, map_retry](
            construction, execution, run^, width, policy, branches^
        )
    )


from .durable_race import DurableRace, DurableRaceError
from .identity import WorkflowRaceId


def race[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasTaskSpawner & HasWorkflowEngine & Deinitable,
    L: def() -> Effect[Outcome[A, E], B, R],
    F: def() -> Effect[Outcome[A, E], B, R],
](
    construction: EffectConstruction[DurableRaceError[R.Engine.Error, B], R],
    execution: PreparedScopedExecution[DurableRaceError[R.Engine.Error, B]],
    var run: WorkflowRunId,
    var race: WorkflowRaceId,
    attempt: ActivityAttempt,
    var left: DurableBranch[A, E, B, R, L],
    var right: DurableBranch[A, E, B, R, F],
) -> Durable[Outcome[A, E], DurableRaceError[R.Engine.Error, B], R]:
    return Durable[
        Outcome[A, E], DurableRaceError[R.Engine.Error, B], R
    ]._from_effect(
        DurableRace.first[A, E, B, R, L, F](
            construction, execution, run^, race^, attempt, left^, right^
        )
    )


def race_mapped[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasTaskSpawner & HasWorkflowEngine & Deinitable,
    L: def() -> Effect[Outcome[A, E], B, R],
    F: def() -> Effect[Outcome[A, E], B, R],
    T: Movable & Deinitable,
    map_race: def(var DurableRaceError[R.Engine.Error, B]) thin -> T,
](
    construction: EffectConstruction[T, R],
    execution: PreparedScopedExecution[T],
    var run: WorkflowRunId,
    var race: WorkflowRaceId,
    attempt: ActivityAttempt,
    var left: DurableBranch[A, E, B, R, L],
    var right: DurableBranch[A, E, B, R, F],
) -> Durable[Outcome[A, E], T, R]:
    return Durable[Outcome[A, E], T, R]._from_effect(
        DurableRace.first_mapped[A, E, B, R, L, F, T, map_race](
            construction, execution, run^, race^, attempt, left^, right^
        )
    )
