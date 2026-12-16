"""Recorded bounded retries; only inner domain outcomes trigger another attempt."""
from std.utils import Variant
from .durable_branch import DurableBranch
from .typed_activity import ActivityRunError, ActivityAttempt
from .identity import WorkflowRunId, WorkflowActivityId
from .types import HasWorkflowEngine
from ..core.computation import Effect, EffectConstruction, HasMemory
from ..core.outcome import Outcome
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..memory.storage import MemoryError


@fieldwise_init
struct _Branch[EE: Movable & Deinitable, BE: Movable & Deinitable](Movable):
    var activity: WorkflowActivityId
    var source: ActivityRunError[Self.EE, Self.BE]


@fieldwise_init
struct _Exhausted(Movable):
    pass


struct DurableRetryError[EE: Movable & Deinitable, BE: Movable & Deinitable](
    Movable
):
    comptime Branch = 1
    comptime AttemptExhausted = 2
    var _arm: Variant[_Branch[Self.EE, Self.BE], _Exhausted]

    def __init__(
        out self, var arm: Variant[_Branch[Self.EE, Self.BE], _Exhausted]
    ):
        self._arm = arm^

    @staticmethod
    def branch(
        var activity: WorkflowActivityId,
        var source: ActivityRunError[Self.EE, Self.BE],
    ) -> Self:
        return Self(_Branch[Self.EE, Self.BE](activity^, source^))

    @staticmethod
    def attempt_exhausted() -> Self:
        return Self(_Exhausted())

    def kind(self) -> Int:
        if self._arm.isa[_Branch[Self.EE, Self.BE]]():
            return Self.Branch
        return Self.AttemptExhausted

    def source(
        ref self,
    ) -> ref[self._arm[_Branch[Self.EE, Self.BE]].source] ActivityRunError[
        Self.EE, Self.BE
    ]:
        return self._arm[_Branch[Self.EE, Self.BE]].source


@fieldwise_init
struct _RetryFailure[EE: Movable & Deinitable, BE: Movable & Deinitable](
    Movable
):
    var error: DurableRetryError[Self.EE, Self.BE]

    def take(deinit self) -> DurableRetryError[Self.EE, Self.BE]:
        return self.error^


@fieldwise_init
struct _MemoryFailure(Movable):
    var error: MemoryError

    def take(deinit self) -> MemoryError:
        return self.error^


struct _Failure[EE: Movable & Deinitable, BE: Movable & Deinitable](Movable):
    comptime Arm = Variant[_RetryFailure[Self.EE, Self.BE], _MemoryFailure]
    var _arm: Self.Arm

    def __init__(out self, var arm: Self.Arm):
        self._arm = arm^

    @staticmethod
    def retry(var error: DurableRetryError[Self.EE, Self.BE]) -> Self:
        return Self(_RetryFailure[Self.EE, Self.BE](error^))

    @staticmethod
    def memory(error: MemoryError) -> Self:
        return Self(_MemoryFailure(error.copy()))

    def is_memory(self) -> Bool:
        return self._arm.isa[_MemoryFailure]()

    def take_memory(deinit self) -> MemoryError:
        var arm = self._arm^.unwrap[_MemoryFailure]()
        return arm^.take()

    def take_retry(deinit self) -> DurableRetryError[Self.EE, Self.BE]:
        var arm = self._arm^.unwrap[_RetryFailure[Self.EE, Self.BE]]()
        return arm^.take()


struct DurableRetryPolicy(ImplicitlyCopyable):
    var _maximum: UInt32
    var retry_domain_errors: Bool

    def __init__(
        out self, max_attempts: UInt32, retry_domain_errors: Bool
    ) raises MemoryError:
        if max_attempts == 0:
            raise MemoryError(MemoryError.InvalidRange)
        self._maximum = max_attempts
        self.retry_domain_errors = retry_domain_errors

    def max_attempts(self) -> UInt32:
        return self._maximum


@fieldwise_init
struct _Map[EE: Movable & Deinitable, BE: Movable & Deinitable, R: HasMemory](
    Movable
):
    var activity: WorkflowActivityId
    var construction: EffectConstruction[_Failure[Self.EE, Self.BE], Self.R]


def _failure[
    EE: Movable & Deinitable, BE: Movable & Deinitable, R: HasMemory
](capture: _Map[EE, BE, R], var source: ActivityRunError[EE, BE]) -> _Failure[
    EE, BE
]:
    try:
        return .retry(
            DurableRetryError[EE, BE].branch(
                capture.activity.try_clone(), source^
            )
        )
    except error:
        return capture.construction.capacity_error(error)


@fieldwise_init
struct _Step[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory & HasWorkflowEngine,
    F: def() -> Effect[Outcome[A, E], B, R],
](Movable):
    var run: WorkflowRunId
    var branch: DurableBranch[Self.A, Self.E, Self.B, Self.R, Self.F]
    var policy: DurableRetryPolicy
    var attempt: UInt32
    var construction: EffectConstruction[
        _Failure[Self.R.Engine.Error, Self.B], Self.R
    ]

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            self.run.try_clone(),
            self.branch.try_clone(),
            self.policy,
            self.attempt,
            self.construction.try_clone(),
        )


def _unit(unused: NoneType) -> NoneType:
    return None


def _description[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory & HasWorkflowEngine,
    F: def() -> Effect[Outcome[A, E], B, R],
](var step: _Step[A, E, B, R, F]) -> Effect[
    Outcome[A, E], _Failure[R.Engine.Error, B], R
]:
    var construction: EffectConstruction[_Failure[R.Engine.Error, B], R]
    try:
        construction = step.construction.try_clone()
    except error:
        return .construction_refused(step.construction, error^)
    var seed = Effect[
        NoneType, _Failure[R.Engine.Error, B], R
    ].sync_with_storage[NoneType, _unit](construction, None)
    return seed^.flat_map_with_storage[
        _Step[A, E, B, R, F], Outcome[A, E], _start[A, E, B, R, F]
    ](construction, step^)


def _start[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory & HasWorkflowEngine,
    F: def() -> Effect[Outcome[A, E], B, R],
](step: _Step[A, E, B, R, F], var unused: NoneType, mut env: R) -> Effect[
    Outcome[A, E], _Failure[R.Engine.Error, B], R
]:
    try:
        var activity = EffectConstruction[
            ActivityRunError[R.Engine.Error, B], R
        ](
            step.construction.memory().try_clone(),
            ActivityRunError[R.Engine.Error, B].memory,
        )
        var mapped = _Map[R.Engine.Error, B, R](
            step.branch.id().try_clone(), step.construction.try_clone()
        )
        var next = step.try_clone()
        var program = step.branch._into_effect(
            step.run.try_clone(), ActivityAttempt(step.attempt), activity
        )
        var classified = program^.map_error_with_storage[
            _Map[R.Engine.Error, B, R],
            _Failure[R.Engine.Error, B],
            _failure[R.Engine.Error, B, R],
        ](step.construction, mapped^)
        return classified^.flat_map_with_storage[
            _Step[A, E, B, R, F], Outcome[A, E], _continue[A, E, B, R, F]
        ](step.construction, next^)
    except error:
        return .construction_refused(step.construction, error^)


def _continue[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    B: Movable & Deinitable,
    R: HasMemory & HasWorkflowEngine,
    F: def() -> Effect[Outcome[A, E], B, R],
](step: _Step[A, E, B, R, F], var result: Outcome[A, E], mut env: R) -> Effect[
    Outcome[A, E], _Failure[R.Engine.Error, B], R
]:
    if (
        result.is_failure()
        and step.policy.retry_domain_errors
        and step.attempt < step.policy.max_attempts()
    ):
        if step.attempt == UInt32.max:
            return .from_result_once_with_storage(
                step.construction,
                .failure(
                    _Failure[R.Engine.Error, B].retry(
                        DurableRetryError[R.Engine.Error, B].attempt_exhausted()
                    )
                ),
            )
        try:
            var next = step.try_clone()
            next.attempt += 1
            return _description[A, E, B, R, F](next^)
        except error:
            return .construction_refused(step.construction, error^)
    return .from_result_once_with_storage(step.construction, .success(result^))


@fieldwise_init
struct _TargetMap[
    EE: Movable & Deinitable,
    BE: Movable & Deinitable,
    T: Movable & Deinitable,
    R: HasMemory,
](Movable, UnsafeAuditedCapture):
    var construction: EffectConstruction[Self.T, Self.R]
    var apply: def(var DurableRetryError[Self.EE, Self.BE]) thin -> Self.T

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[EffectConstruction[Self.T, Self.R]]()
        # apply is an exact typed thin address, with no captured owner/origin.


def _target[
    EE: Movable & Deinitable,
    BE: Movable & Deinitable,
    T: Movable & Deinitable,
    R: HasMemory,
](capture: _TargetMap[EE, BE, T, R], var error: _Failure[EE, BE]) -> T:
    if error.is_memory():
        return capture.construction.capacity_error(error^.take_memory())
    return capture.apply(error^.take_retry())


def _identity[
    EE: Movable & Deinitable, BE: Movable & Deinitable
](var error: DurableRetryError[EE, BE]) -> DurableRetryError[EE, BE]:
    return error^


struct DurableRetry:
    @staticmethod
    def run[
        A: Movable & Deinitable,
        E: Movable & Deinitable,
        B: Movable & Deinitable,
        R: HasMemory & HasWorkflowEngine,
        F: def() -> Effect[Outcome[A, E], B, R],
    ](
        var run: WorkflowRunId,
        var branch: DurableBranch[A, E, B, R, F],
        policy: DurableRetryPolicy,
        construction: EffectConstruction[
            DurableRetryError[R.Engine.Error, B], R
        ],
    ) -> Effect[Outcome[A, E], DurableRetryError[R.Engine.Error, B], R]:
        return Self.run_mapped[
            A, E, B, R, F, DurableRetryError[R.Engine.Error, B]
        ](run^, branch^, policy, construction, _identity[R.Engine.Error, B])

    @staticmethod
    def run_mapped[
        A: Movable & Deinitable,
        E: Movable & Deinitable,
        B: Movable & Deinitable,
        R: HasMemory & HasWorkflowEngine,
        F: def() -> Effect[Outcome[A, E], B, R],
        T: Movable & Deinitable,
    ](
        var run: WorkflowRunId,
        var branch: DurableBranch[A, E, B, R, F],
        policy: DurableRetryPolicy,
        construction: EffectConstruction[T, R],
        map_retry: def(var DurableRetryError[R.Engine.Error, B]) thin -> T,
    ) -> Effect[Outcome[A, E], T, R]:
        var internal: EffectConstruction[_Failure[R.Engine.Error, B], R]
        var mapped: _TargetMap[R.Engine.Error, B, T, R]
        try:
            internal = EffectConstruction[_Failure[R.Engine.Error, B], R](
                construction.memory().try_clone(),
                _Failure[R.Engine.Error, B].memory,
            )
            mapped = _TargetMap[R.Engine.Error, B, T, R](
                construction.try_clone(), map_retry
            )
        except error:
            return .construction_refused(construction, error^)
        var program = _description[A, E, B, R, F](
            _Step[A, E, B, R, F](run^, branch^, policy, 1, internal^)
        )
        return program^.map_error_with_storage[
            _TargetMap[R.Engine.Error, B, T, R],
            T,
            _target[R.Engine.Error, B, T, R],
        ](construction, mapped^)
