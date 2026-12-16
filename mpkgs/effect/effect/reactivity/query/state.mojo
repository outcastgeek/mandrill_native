"""Per-open query stages share counters without retaining an executing R."""
from std.utils import Variant
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from .errors import ReactiveQueryError
from ..async_result import AsyncResult
from ..invalidation import InvalidationKeys, InvalidationBatch
from ...cache.shared import SharedValue
from ...core.computation import Exit
from ...core.outcome import _Success
from ...memory.storage import SharedSlot, PreparedMemory, MemoryError
from ...concurrent.pub_sub import SubscriptionEvent
from ...core.capture import UnsafeAuditedCapture, require_owned_capture


struct _Stage:
    comptime Initial = 0
    comptime NeedEvaluation = 1
    comptime Evaluating = 2
    comptime EvaluationActive = 3
    comptime Waiting = 4


struct QueryState[A: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    var gate: BlockingSpinLock
    var stage: Int
    var generation: Optional[UInt64]
    var previous_success: Optional[SharedValue[Self.A]]
    var seen_revision: Optional[UInt64]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()

    def __init__(out self):
        self.gate = BlockingSpinLock()
        self.stage = _Stage.Initial
        self.generation = None
        self.previous_success = None
        self.seen_revision = None


@fieldwise_init
struct QueryStep[A: Movable & Deinitable, E: Movable & Deinitable](Movable):
    # The evaluation arm already owns its reset before Active is published.
    var arm: Variant[
        AsyncResult[Self.A, Self.E], EvaluationReset[Self.A], NoneType
    ]

    def take_arm(
        deinit self,
    ) -> Variant[
        AsyncResult[Self.A, Self.E], EvaluationReset[Self.A], NoneType
    ]:
        return self.arm^


def advance[
    A: Movable & Deinitable, E: Movable & Deinitable
](owner: SharedSlot[QueryState[A]]) raises ReactiveQueryError -> QueryStep[
    A, E
]:
    var state = owner._unsafe_mut_pointer()
    with BlockingScopedLock(state[].gate):
        if state[].stage == _Stage.Initial:
            state[].stage = _Stage.NeedEvaluation
            return QueryStep[A, E](
                Variant[AsyncResult[A, E], EvaluationReset[A], NoneType](
                    AsyncResult[A, E].initial()
                )
            )
        if state[].stage == _Stage.NeedEvaluation:
            var generation = UInt64(1)
            if state[].generation:
                if state[].generation.value() == UInt64.max:
                    raise ReactiveQueryError.generation_exhausted()
                generation = state[].generation.value() + 1
            var previous: Optional[SharedValue[A]] = None
            var running: AsyncResult[A, E]
            try:
                if state[].previous_success:
                    previous = state[].previous_success.value().try_clone()
                running = AsyncResult[A, E].running(
                    generation, previous^, Bool(state[].previous_success)
                )
            except error:
                raise ReactiveQueryError.memory(error^)
            state[].generation = generation
            state[].stage = _Stage.Evaluating
            return QueryStep[A, E](
                Variant[AsyncResult[A, E], EvaluationReset[A], NoneType](
                    running^
                )
            )
        if state[].stage == _Stage.Evaluating:
            if not state[].generation:
                raise ReactiveQueryError.concurrent_pull()
            var retained: SharedSlot[QueryState[A]]
            try:
                retained = owner.try_clone()
            except error:
                raise ReactiveQueryError.memory(error^)
            var reset = EvaluationReset[A](
                retained^, state[].generation.value()
            )
            state[].stage = _Stage.EvaluationActive
            return QueryStep[A, E](
                Variant[AsyncResult[A, E], EvaluationReset[A], NoneType](reset^)
            )
        if state[].stage == _Stage.EvaluationActive:
            raise ReactiveQueryError.concurrent_pull()
        var waiting: NoneType = None
        return QueryStep[A, E](
            Variant[AsyncResult[A, E], EvaluationReset[A], NoneType](waiting)
        )


def settle[
    A: Movable & Deinitable, E: Movable & Deinitable
](
    owner: SharedSlot[QueryState[A]],
    generation: UInt64,
    before: Optional[UInt64],
    after: Optional[UInt64],
    var outcome: Exit[SharedValue[A], SharedValue[E]],
    controls: PreparedMemory,
) raises ReactiveQueryError -> Optional[AsyncResult[A, E]]:
    var state = owner._unsafe_mut_pointer()
    var previous: Optional[SharedValue[A]] = None
    var success: Optional[SharedValue[A]] = None
    with BlockingScopedLock(state[].gate):
        if (
            not state[].generation
            or state[].generation.value() != generation
            or state[].stage != _Stage.EvaluationActive
        ):
            return None
        try:
            if state[].previous_success:
                previous = state[].previous_success.value().try_clone()
            if outcome.is_success():
                success = outcome._arm[
                    _Success[SharedValue[A]]
                ].value.try_clone()
        except error:
            raise ReactiveQueryError.memory(error^)
    var settled: AsyncResult[A, E]
    try:
        settled = AsyncResult[A, E].settled(
            generation, outcome^, previous^, controls
        )
    except error:
        raise ReactiveQueryError.memory(error^)
    with BlockingScopedLock(state[].gate):
        if (
            not state[].generation
            or state[].generation.value() != generation
            or state[].stage != _Stage.EvaluationActive
        ):
            return None
        if success:
            state[].previous_success = success^
        state[].seen_revision = after
        state[].stage = (
            _Stage.Waiting if before == after else _Stage.NeedEvaluation
        )
        return settled^


def observe[
    A: Movable & Deinitable
](
    dependencies: InvalidationKeys,
    owner: SharedSlot[QueryState[A]],
    var event: SubscriptionEvent[InvalidationBatch],
) raises ReactiveQueryError:
    if event.is_end():
        raise ReactiveQueryError.subscription_ended()
    var relevant = event.is_lagged()
    var state = owner._unsafe_mut_pointer()
    var seen: Optional[UInt64]
    with BlockingScopedLock(state[].gate):
        seen = state[].seen_revision
    if case .some(var item) = event^.take_item():
        ref batch = item.value()
        if not seen or batch.revision > seen.value():
            for index in range(batch.keys.size()):
                if dependencies.contains(batch.keys._unsafe_key(index)):
                    relevant = True
                    break
    if relevant:
        with BlockingScopedLock(state[].gate):
            state[].stage = _Stage.NeedEvaluation


@fieldwise_init
struct EvaluationReset[A: Movable & Deinitable](Movable):
    var state: SharedSlot[QueryState[Self.A]]
    var generation: UInt64

    def reset_now(self):
        var state = self.state._unsafe_mut_pointer()
        with BlockingScopedLock(state[].gate):
            if (
                state[].generation
                and state[].generation.value() == self.generation
                and state[].stage == _Stage.EvaluationActive
            ):
                state[].stage = _Stage.NeedEvaluation

    def __deinit__(deinit self):
        self.reset_now()
