"""Bounded MAX task fan-out with ordered, selected-R result custody."""
from std.utils import Variant
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from .durable_branch import DurableBranch
from .durable_retry import DurableRetry, DurableRetryError, DurableRetryPolicy
from .typed_activity import ActivityRunError, ActivityAttempt
from .identity import WorkflowRunId, WorkflowActivityId
from .types import HasWorkflowEngine
from ..core.computation import Effect, EffectConstruction, HasMemory, Exit
from ..core.outcome import (
    Outcome,
    FailureReason,
    Refusal,
    Defect,
    LibraryDefect,
)
from ..core.iteration import iterate_with_storage
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import PreparedMemory, MemoryError, SharedSlot
from ..memory.buffer import PreparedValues
from ..runtime.shared_fork import (
    HasTaskSpawner,
    fork_shared_effect_recipe_with_storage,
)
from ..runtime.max_cpu import RawEffectFiberOperation
from ..runtime.parallel import PositiveWidth
from ..runtime.poll import PendingOperation, RunContext
from ..scope.owner import OwnedFiber
from ..scope.shared import SharedScope
from ..scope.execution import PreparedScopedExecution
from ..scope.scoped import scoped_with_storage


@fieldwise_init
struct DurableParallelError[EE: Movable & Deinitable, BE: Movable & Deinitable](
    Movable
):
    var activity: Outcome[WorkflowActivityId, MemoryError]
    var source: ActivityRunError[Self.EE, Self.BE]

    @staticmethod
    def branch(
        var activity: WorkflowActivityId,
        var source: ActivityRunError[Self.EE, Self.BE],
    ) -> Self:
        return Self(
            Outcome[WorkflowActivityId, MemoryError].success(activity^), source^
        )


@fieldwise_init
struct _Plain[
    EE: Movable & Deinitable, B: Movable & Deinitable, T: Movable & Deinitable
](Movable):
    var map: def(var DurableParallelError[Self.EE, Self.B]) thin -> Self.T


@fieldwise_init
struct _Retry[
    EE: Movable & Deinitable, B: Movable & Deinitable, T: Movable & Deinitable
](Movable):
    var policy: DurableRetryPolicy
    var map: def(var DurableRetryError[Self.EE, Self.B]) thin -> Self.T


struct _Mode[
    EE: Movable & Deinitable, B: Movable & Deinitable, T: Movable & Deinitable
](Movable, UnsafeAuditedCapture):
    var arm: Variant[
        _Plain[Self.EE, Self.B, Self.T], _Retry[Self.EE, Self.B, Self.T]
    ]

    def __init__(
        out self,
        var arm: Variant[
            _Plain[Self.EE, Self.B, Self.T], _Retry[Self.EE, Self.B, Self.T]
        ],
    ):
        self.arm = arm^

    @staticmethod
    def plain(
        map: def(var DurableParallelError[Self.EE, Self.B]) thin -> Self.T
    ) -> Self:
        return Self(_Plain[Self.EE, Self.B, Self.T](map))

    @staticmethod
    def retry(
        policy: DurableRetryPolicy,
        map: def(var DurableRetryError[Self.EE, Self.B]) thin -> Self.T,
    ) -> Self:
        return Self(_Retry[Self.EE, Self.B, Self.T](policy, map))

    def is_retry(self) -> Bool:
        return self.arm.isa[_Retry[Self.EE, Self.B, Self.T]]()

    def try_clone(self) -> Self:
        if self.is_retry():
            return Self.retry(
                self.arm[_Retry[Self.EE, Self.B, Self.T]].policy,
                self.arm[_Retry[Self.EE, Self.B, Self.T]].map,
            )
        return Self.plain(self.arm[_Plain[Self.EE, Self.B, Self.T]].map)

    @staticmethod
    @inline(.always)
    def audit_capture():
        # A checked scalar retry policy and thin function addresses carry no
        # environment or application-value borrow in either closed arm.
        pass


comptime Fiber[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    T: Movable & Deinitable,
    R: HasTaskSpawner & Deinitable,
] = OwnedFiber[RawEffectFiberOperation[Outcome[A, E], T, R, R.task_width], T]


@fieldwise_init
struct _Map[
    EE: Movable & Deinitable,
    B: Movable & Deinitable,
    T: Movable & Deinitable,
    R: HasMemory,
](Movable, UnsafeAuditedCapture):
    var activity: WorkflowActivityId
    var map: def(var DurableParallelError[Self.EE, Self.B]) thin -> Self.T
    var construction: EffectConstruction[Self.T, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[WorkflowActivityId]()
        require_owned_capture[EffectConstruction[Self.T, Self.R]]()
        # map is a thin function address; it retains no borrowed state.


def _map[
    EE: Movable & Deinitable,
    B: Movable & Deinitable,
    T: Movable & Deinitable,
    R: HasMemory,
](capture: _Map[EE, B, T, R], var source: ActivityRunError[EE, B]) -> T:
    try:
        return capture.map(
            DurableParallelError[EE, B].branch(
                capture.activity.try_clone(), source^
            )
        )
    except error:
        # Identity retention must not replace the original typed branch error.
        return capture.map(
            DurableParallelError[EE, B](
                Outcome[WorkflowActivityId, MemoryError].failure(error^),
                source^,
            )
        )


def _child[
    T: Movable & Deinitable, R: HasTaskSpawner & Deinitable
](unused: NoneType, environment: R) raises FailureReason[T] -> R:
    try:
        return environment.task_environment()
    except error:
        raise FailureReason[T].refused(
            Refusal(error.requested, error.available, 0, error.code)
        )


@fieldwise_init
struct _Join[
    Value: Movable & Deinitable,
    Domain: Movable & Deinitable,
    Target: Movable & Deinitable,
    Environment: HasTaskSpawner & Deinitable,
](PendingOperation):
    comptime A = Outcome[Self.Value, Self.Domain]
    comptime E = FailureReason[Self.Target]
    var fiber: Fiber[Self.Value, Self.Domain, Self.Target, Self.Environment]
    var done: Bool

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.done:
            return None
        try:
            var ready = self.fiber.poll(context)
            if ready:
                self.done = True
            return ready^
        except error:
            self.done = True
            return Outcome[Self.A, Self.E].failure(
                Self.E.defected(
                    Defect.library(LibraryDefect.MissingInterpreterOutcome)
                )
            )

    def request_interrupt(mut self):
        self.fiber.request_interrupt()

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))

    def settle_driver_loss(mut self) -> Self.E:
        self.fiber.request_interrupt()
        try:
            var ready = self.fiber.join()
            if ready:
                try:
                    _ = ready.take().take()
                except reason:
                    return reason^
        except error:
            return self.driver_lost()
        return self.driver_lost()


@fieldwise_init
struct _JoinCapture[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    T: Movable & Deinitable,
    R: HasTaskSpawner & Deinitable,
](Movable):
    var fiber: Fiber[Self.A, Self.E, Self.T, Self.R]


def _join[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    T: Movable & Deinitable,
    R: HasTaskSpawner & Deinitable,
](
    capture: _JoinCapture[A, E, T, R], mut env: R, context: RunContext
) raises MemoryError -> _Join[A, E, T, R]:
    return _Join[A, E, T, R](capture.fiber.try_clone(), False)


struct _Cell[S: Movable & Deinitable](Movable):
    var gate: BlockingSpinLock
    var state: Optional[Self.S]

    def __init__(out self, var state: Self.S):
        self.gate = BlockingSpinLock()
        self.state = Optional[Self.S](value=state^)


@fieldwise_init
struct _State[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasTaskSpawner & HasWorkflowEngine & Deinitable,
    F: def() -> Effect[Outcome[A, E], B, R],
    T: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    var remaining: PreparedValues[
        DurableBranch[Self.A, Self.E, Self.B, Self.R, Self.F]
    ]
    var active: PreparedValues[Fiber[Self.A, Self.E, Self.T, Self.R]]
    var output: PreparedValues[Outcome[Self.A, Self.E]]
    var run: WorkflowRunId
    var attempt: ActivityAttempt
    var width: PositiveWidth
    var scope: SharedScope[Self.T]
    var construction: EffectConstruction[Self.T, Self.R]
    var mode: _Mode[Self.R.Engine.Error, Self.B, Self.T]

    def finish(deinit self) -> PreparedValues[Outcome[Self.A, Self.E]]:
        return self.output^

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[
            PreparedValues[
                DurableBranch[Self.A, Self.E, Self.B, Self.R, Self.F]
            ]
        ]()
        require_owned_capture[
            PreparedValues[Fiber[Self.A, Self.E, Self.T, Self.R]]
        ]()
        require_owned_capture[PreparedValues[Outcome[Self.A, Self.E]]]()
        require_owned_capture[WorkflowRunId]()
        require_owned_capture[SharedScope[Self.T]]()
        require_owned_capture[EffectConstruction[Self.T, Self.R]]()
        # Remaining fields are scalar policies and a thin mapper address.


@fieldwise_init
struct _Advance[S: Movable & Deinitable, T: Movable & Deinitable, R: HasMemory](
    Movable
):
    var cell: SharedSlot[_Cell[Self.S]]
    var construction: EffectConstruction[Self.T, Self.R]


def _forked[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasTaskSpawner & HasWorkflowEngine & Deinitable,
    F: def() -> Effect[Outcome[A, E], B, R],
    T: Movable & Deinitable,
](
    capture: _Advance[_State[A, E, B, R, F, T], T, R],
    var fiber: Fiber[A, E, T, R],
    mut env: R,
) -> Effect[_State[A, E, B, R, F, T], T, R]:
    var pointer = capture.cell._unsafe_mut_pointer()
    var state: Optional[_State[A, E, B, R, F, T]] = None
    with BlockingScopedLock(Pointer(to=pointer[].gate)):
        if pointer[].state:
            state = pointer[].state.take()
    if not state:
        return .from_exit_once_with_storage(
            capture.construction,
            .failure(
                FailureReason[T].defected(
                    Defect.library(LibraryDefect.MissingInterpreterOutcome)
                )
            ),
        )
    try:
        state.value().active.append(fiber^)
    except error:
        return .construction_refused(capture.construction, error^)
    return .from_result_once_with_storage(
        capture.construction, .success(state.take())
    )


def _joined[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasTaskSpawner & HasWorkflowEngine & Deinitable,
    F: def() -> Effect[Outcome[A, E], B, R],
    T: Movable & Deinitable,
](
    capture: _Advance[_State[A, E, B, R, F, T], T, R],
    var value: Outcome[A, E],
    mut env: R,
) -> Effect[_State[A, E, B, R, F, T], T, R]:
    var pointer = capture.cell._unsafe_mut_pointer()
    var state: Optional[_State[A, E, B, R, F, T]] = None
    with BlockingScopedLock(Pointer(to=pointer[].gate)):
        if pointer[].state:
            state = pointer[].state.take()
    if not state:
        return .from_exit_once_with_storage(
            capture.construction,
            .failure(
                FailureReason[T].defected(
                    Defect.library(LibraryDefect.MissingInterpreterOutcome)
                )
            ),
        )
    try:
        state.value().output.append(value^)
    except error:
        return .construction_refused(capture.construction, error^)
    return .from_result_once_with_storage(
        capture.construction, .success(state.take())
    )


def _condition[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasTaskSpawner & HasWorkflowEngine & Deinitable,
    F: def() -> Effect[Outcome[A, E], B, R],
    T: Movable & Deinitable,
](state: _State[A, E, B, R, F, T], env: R) -> Bool:
    return len(state.remaining) != 0 or len(state.active) != 0


def _step[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasTaskSpawner & HasWorkflowEngine & Deinitable,
    F: def() -> Effect[Outcome[A, E], B, R],
    T: Movable & Deinitable,
](var state: _State[A, E, B, R, F, T], mut env: R) -> Effect[
    _State[A, E, B, R, F, T], T, R
]:
    comptime S = _State[A, E, B, R, F, T]
    var selected: EffectConstruction[T, R]
    try:
        selected = state.construction.try_clone()
    except error:
        return .refused(error^, state.construction._on_memory)
    try:
        var holder = (
            selected.memory()
            .reserve[_Cell[S]]()
            .initialize(_Cell[S](state^))
            .share()
        )
        var next = _Advance[S, T, R](holder.try_clone(), selected.try_clone())
        var pointer = holder._unsafe_mut_pointer()
        # Only this invocation owns S between child continuations. No gate is
        # held during factories, MAX admission, polling or application cleanup.
        if (
            len(pointer[].state.value().remaining)
            and len(pointer[].state.value().active)
            < pointer[].state.value().width.value()
        ):
            var branch = pointer[].state.value().remaining.pop_front()
            var child: Effect[Outcome[A, E], T, R]
            ref mode = pointer[].state.value().mode
            if mode.is_retry():
                ref retry = mode.arm[_Retry[R.Engine.Error, B, T]]
                child = DurableRetry.run_mapped[A, E, B, R, F, T](
                    pointer[].state.value().run.try_clone(),
                    branch.take(),
                    retry.policy,
                    selected,
                    retry.map,
                )
            else:
                var activity = EffectConstruction[
                    ActivityRunError[R.Engine.Error, B], R
                ](
                    selected.memory().try_clone(),
                    ActivityRunError[R.Engine.Error, B].memory,
                )
                var program = branch.value()._into_effect(
                    pointer[].state.value().run.try_clone(),
                    pointer[].state.value().attempt,
                    activity,
                )
                var mapped = _Map[R.Engine.Error, B, T, R](
                    branch.value().id().try_clone(),
                    mode.arm[_Plain[R.Engine.Error, B, T]].map,
                    selected.try_clone(),
                )
                child = program^.map_error_with_storage[
                    _Map[R.Engine.Error, B, T, R],
                    T,
                    _map[R.Engine.Error, B, T, R],
                ](selected, mapped^)
            var fork = fork_shared_effect_recipe_with_storage[
                NoneType, Outcome[A, E], T, R, R, _child[T, R]
            ](selected, None, child^, pointer[].state.value().scope)
            return fork^.flat_map_with_storage[
                _Advance[S, T, R], S, _forked[A, E, B, R, F, T]
            ](selected, next^)
        var fiber = pointer[].state.value().active.pop_front()
        var joined = Effect[Outcome[A, E], T, R].pending_reason_with_storage[
            _JoinCapture[A, E, T, R], _Join[A, E, T, R], _join[A, E, T, R]
        ](selected, _JoinCapture[A, E, T, R](fiber.take()))
        return joined^.flat_map_with_storage[
            _Advance[S, T, R], S, _joined[A, E, B, R, F, T]
        ](selected, next^)
    except error:
        return .construction_refused(selected, error^)


@fieldwise_init
struct _Plan[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasTaskSpawner & HasWorkflowEngine & Deinitable,
    F: def() -> Effect[Outcome[A, E], B, R],
    T: Movable & Deinitable,
](Movable, UnsafeAuditedCapture):
    var branches: PreparedValues[
        DurableBranch[Self.A, Self.E, Self.B, Self.R, Self.F]
    ]
    var run: WorkflowRunId
    var attempt: ActivityAttempt
    var width: PositiveWidth
    var construction: EffectConstruction[Self.T, Self.R]
    var mode: _Mode[Self.R.Engine.Error, Self.B, Self.T]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[
            PreparedValues[
                DurableBranch[Self.A, Self.E, Self.B, Self.R, Self.F]
            ]
        ]()
        require_owned_capture[WorkflowRunId]()
        require_owned_capture[EffectConstruction[Self.T, Self.R]]()
        # The mapper is thin; attempt and width are checked scalar policies.


def _finish[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasTaskSpawner & HasWorkflowEngine & Deinitable,
    F: def() -> Effect[Outcome[A, E], B, R],
    T: Movable & Deinitable,
](unused: NoneType, var state: _State[A, E, B, R, F, T]) -> PreparedValues[
    Outcome[A, E]
]:
    return state^.finish()


def _make[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasTaskSpawner & HasWorkflowEngine & Deinitable,
    F: def() -> Effect[Outcome[A, E], B, R],
    T: Movable & Deinitable,
](
    capture: _Plan[A, E, B, R, F, T], scope: SharedScope[T], mut env: R
) raises FailureReason[T] -> Effect[PreparedValues[Outcome[A, E]], T, R]:
    comptime S = _State[A, E, B, R, F, T]
    try:
        var branches = PreparedValues[DurableBranch[A, E, B, R, F]](
            capture.construction.memory(), len(capture.branches)
        )
        for index in range(len(capture.branches)):
            ref branch = capture.branches.as_span()[index]
            branches.append(branch.try_clone())
        var state = S(
            branches^,
            PreparedValues[Fiber[A, E, T, R]](
                capture.construction.memory(),
                min(capture.width.value(), len(capture.branches)),
            ),
            PreparedValues[Outcome[A, E]](
                capture.construction.memory(), len(capture.branches)
            ),
            capture.run.try_clone(),
            capture.attempt,
            capture.width,
            scope.try_clone(),
            capture.construction.try_clone(),
            capture.mode.try_clone(),
        )
        var initial = Effect[S, T, R].from_result_once_with_storage(
            capture.construction, .success(state^)
        )
        var loop = iterate_with_storage[
            S, T, R, _condition[A, E, B, R, F, T], _step[A, E, B, R, F, T]
        ](capture.construction, initial^)
        return loop^.map_with_storage[
            NoneType, PreparedValues[Outcome[A, E]], _finish[A, E, B, R, F, T]
        ](capture.construction, None)
    except error:
        raise FailureReason[T].refused(
            Refusal(error.requested, error.available, 0, error.code)
        )


struct DurableParallel:
    @staticmethod
    def all_mapped[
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
    ) -> Effect[PreparedValues[Outcome[A, E]], T, R]:
        return _all_selected[A, E, B, R, F, T](
            construction,
            execution,
            run^,
            attempt,
            width,
            branches^,
            _Mode[R.Engine.Error, B, T].plain(map_branch),
        )

    @staticmethod
    def all_retry_mapped[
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
    ) -> Effect[PreparedValues[Outcome[A, E]], T, R]:
        try:
            return _all_selected[A, E, B, R, F, T](
                construction,
                execution,
                run^,
                ActivityAttempt(1),
                width,
                branches^,
                _Mode[R.Engine.Error, B, T].retry(policy, map_retry),
            )
        except error:
            return .construction_refused(construction, error^)

    @staticmethod
    def all_retry[
        A: Movable & Deinitable,
        E: Movable & Deinitable,
        B: Movable & Deinitable,
        R: HasTaskSpawner & HasWorkflowEngine & Deinitable,
        F: def() -> Effect[Outcome[A, E], B, R],
    ](
        construction: EffectConstruction[
            DurableRetryError[R.Engine.Error, B], R
        ],
        execution: PreparedScopedExecution[
            DurableRetryError[R.Engine.Error, B]
        ],
        var run: WorkflowRunId,
        width: PositiveWidth,
        policy: DurableRetryPolicy,
        var branches: PreparedValues[DurableBranch[A, E, B, R, F]],
    ) -> Effect[
        PreparedValues[Outcome[A, E]], DurableRetryError[R.Engine.Error, B], R
    ]:
        return DurableParallel.all_retry_mapped[
            A,
            E,
            B,
            R,
            F,
            DurableRetryError[R.Engine.Error, B],
            _retry_identity[R.Engine.Error, B],
        ](construction, execution, run^, width, policy, branches^)

    @staticmethod
    def all[
        A: Movable & Deinitable,
        E: Movable & Deinitable,
        B: Movable & Deinitable,
        R: HasTaskSpawner & HasWorkflowEngine & Deinitable,
        F: def() -> Effect[Outcome[A, E], B, R],
    ](
        construction: EffectConstruction[
            DurableParallelError[R.Engine.Error, B], R
        ],
        execution: PreparedScopedExecution[
            DurableParallelError[R.Engine.Error, B]
        ],
        var run: WorkflowRunId,
        attempt: ActivityAttempt,
        width: PositiveWidth,
        var branches: PreparedValues[DurableBranch[A, E, B, R, F]],
    ) -> Effect[
        PreparedValues[Outcome[A, E]],
        DurableParallelError[R.Engine.Error, B],
        R,
    ]:
        return DurableParallel.all_mapped[
            A,
            E,
            B,
            R,
            F,
            DurableParallelError[R.Engine.Error, B],
            _identity[R.Engine.Error, B],
        ](construction, execution, run^, attempt, width, branches^)


def _identity[
    EE: Movable & Deinitable, B: Movable & Deinitable
](var error: DurableParallelError[EE, B]) -> DurableParallelError[EE, B]:
    return error^


def _retry_identity[
    EE: Movable & Deinitable, B: Movable & Deinitable
](var error: DurableRetryError[EE, B]) -> DurableRetryError[EE, B]:
    return error^


def _all_selected[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasTaskSpawner & HasWorkflowEngine & Deinitable,
    F: def() -> Effect[Outcome[A, E], B, R],
    T: Movable & Deinitable,
](
    construction: EffectConstruction[T, R],
    execution: PreparedScopedExecution[T],
    var run: WorkflowRunId,
    attempt: ActivityAttempt,
    width: PositiveWidth,
    var branches: PreparedValues[DurableBranch[A, E, B, R, F]],
    var mode: _Mode[R.Engine.Error, B, T],
) -> Effect[PreparedValues[Outcome[A, E]], T, R]:
    try:
        var capture = _Plan[A, E, B, R, F, T](
            branches^, run^, attempt, width, construction.try_clone(), mode^
        )
        return scoped_with_storage[
            _Plan[A, E, B, R, F, T],
            PreparedValues[Outcome[A, E]],
            T,
            R,
            _make[A, E, B, R, F, T],
        ](construction, capture^, 0, execution.try_clone())
    except error:
        return .construction_refused(construction, error^)
