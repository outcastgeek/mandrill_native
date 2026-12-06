"""Owned-state schedule transitions and persistent storage-backed composition."""
from ...core.capture import require_owned_capture
from ...core.outcome import Defect, LibraryDefect, Outcome
from ...memory.storage import MemoryError, PreparedMemory, SharedSlot
from ..random import UnitInterval
from ..schedule import Duration
from .core import TypedSchedule, TypedScheduleDecision
from .sampling import CombinedSampling, Deterministic, ScheduleSampling


comptime PreparedScheduleTransition[
    State: Movable & Deinitable, O: Movable & Deinitable
] = Outcome[Tuple[O, Optional[Tuple[Duration, State]]], Defect]


@fieldwise_init
struct _UnfoldState[State: Movable & Deinitable, C: Movable & Deinitable](
    Movable
):
    var state: Self.State
    var transition: SharedSlot[Self.C]


def _unfold_checked[
    I: Movable & Deinitable,
    O: Movable & Deinitable,
    S: ScheduleSampling,
    State: Movable & Deinitable,
    C: Movable & Deinitable,
    transition: def(
        C, State, I, Duration, Optional[UnitInterval]
    ) thin -> PreparedScheduleTransition[State, O],
](
    memory: PreparedMemory, var state: State, var capture: SharedSlot[C]
) raises MemoryError -> TypedSchedule[I, O, S]:
    return TypedSchedule[I, O, S].new_checked[
        _UnfoldState[State, C], _unfold_step[I, O, S, State, C, transition]
    ](memory, _UnfoldState[State, C](state^, capture^))


def _unfold_step[
    I: Movable & Deinitable,
    O: Movable & Deinitable,
    S: ScheduleSampling,
    State: Movable & Deinitable,
    C: Movable & Deinitable,
    transition: def(
        C, State, I, Duration, Optional[UnitInterval]
    ) thin -> PreparedScheduleTransition[State, O],
](
    capture: _UnfoldState[State, C],
    input: I,
    elapsed: Duration,
    sample: Optional[UnitInterval],
    memory: PreparedMemory,
) raises MemoryError -> TypedScheduleDecision[I, O, S]:
    var decision = transition(
        capture.transition.value(), capture.state, input, elapsed, sample
    )
    var parts: Tuple[O, Optional[Tuple[Duration, State]]]
    try:
        parts = decision^.take()
    except defect:
        return .failure(defect^)
    var output, continuation = parts^
    if not continuation:
        return .stop(output^)
    var delay, next_state = continuation.take()
    var next = _unfold_checked[I, O, S, State, C, transition](
        memory, next_state^, capture.transition.try_clone()
    )
    return .success((output^, Optional((delay, next^))))


def unfold_with_storage[
    I: Movable & Deinitable,
    O: Movable & Deinitable,
    State: Movable & Deinitable,
    C: Movable & Deinitable,
    transition: def(
        C, State, I, Duration, Optional[UnitInterval]
    ) thin -> PreparedScheduleTransition[State, O],
    S: ScheduleSampling = Deterministic,
](memory: PreparedMemory, var state: State, var capture: C) -> TypedSchedule[
    I, O, S
]:
    """Share the transition once and admit each owned state in selected memory.

    State is borrowed by each transition; no State or output copy is required.
    A continuation admits its fresh state before publishing the current decision.
    """
    require_owned_capture[I]()
    require_owned_capture[O]()
    require_owned_capture[State]()
    require_owned_capture[C]()
    try:
        var owner = memory.reserve[C]().initialize(capture^).share()
        return _unfold_checked[I, O, S, State, C, transition](
            memory, state^, owner^
        )
    except error:
        return TypedSchedule[I, O, S].refused(error^)


def unfold[
    I: Movable & Deinitable,
    O: Movable & Deinitable,
    State: Movable & Deinitable,
    C: Movable & Deinitable,
    transition: def(
        C, State, I, Duration, Optional[UnitInterval]
    ) thin -> PreparedScheduleTransition[State, O],
    S: ScheduleSampling = Deterministic,
](memory: PreparedMemory, var state: State, var capture: C) -> TypedSchedule[
    I, O, S
]:
    """Build an unfold policy using explicit application-selected memory."""
    return unfold_with_storage[I, O, State, C, transition, S](
        memory, state^, capture^
    )


@fieldwise_init
struct _UpTo[
    I: Movable & Deinitable, O: Movable & Deinitable, S: ScheduleSampling
](Movable):
    var policy: TypedSchedule[Self.I, Self.O, Self.S]
    var limit: Duration


def _up_to_checked[
    I: Movable & Deinitable, O: Movable & Deinitable, S: ScheduleSampling
](
    memory: PreparedMemory,
    var policy: TypedSchedule[I, O, S],
    limit: Duration,
) raises MemoryError -> TypedSchedule[I, O, S]:
    return TypedSchedule[I, O, S].new_checked[
        _UpTo[I, O, S], _up_to_step[I, O, S]
    ](memory, _UpTo[I, O, S](policy^, limit))


def _up_to_step[
    I: Movable & Deinitable, O: Movable & Deinitable, S: ScheduleSampling
](
    capture: _UpTo[I, O, S],
    input: I,
    elapsed: Duration,
    sample: Optional[UnitInterval],
    memory: PreparedMemory,
) raises MemoryError -> TypedScheduleDecision[I, O, S]:
    var decision = capture.policy.step_checked(input, elapsed, sample)
    var parts: Tuple[O, Optional[Tuple[Duration, TypedSchedule[I, O, S]]]]
    try:
        parts = decision^.take()
    except defect:
        return .failure(defect^)
    var output, continuation = parts^
    if not continuation:
        return .stop(output^)
    var delay, next_policy = continuation.take()
    var deadline: Duration
    try:
        deadline = elapsed.checked_add(delay)
    except:
        return .failure(Defect.library(LibraryDefect.ClockDeadlineOverflow))
    if capture.limit < deadline:
        return .stop(output^)
    var next = _up_to_checked(memory, next_policy^, capture.limit)
    return .success((output^, Optional((delay, next^))))


def up_to[
    I: Movable & Deinitable, O: Movable & Deinitable, S: ScheduleSampling
](
    memory: PreparedMemory,
    var policy: TypedSchedule[I, O, S],
    limit: Duration,
) -> TypedSchedule[I, O, S]:
    """Keep current output and continue only through the checked elapsed bound.
    """
    try:
        return _up_to_checked(memory, policy^, limit)
    except error:
        return TypedSchedule[I, O, S].refused(error^)


@fieldwise_init
struct _Intersection[
    I: Movable & Deinitable,
    O: Movable & Deinitable,
    P: Movable & Deinitable,
    L: ScheduleSampling,
    R: ScheduleSampling,
](Movable):
    var left: TypedSchedule[Self.I, Self.O, Self.L]
    var right: TypedSchedule[Self.I, Self.P, Self.R]


def _intersect_checked[
    I: Movable & Deinitable,
    O: Movable & Deinitable,
    P: Movable & Deinitable,
    L: ScheduleSampling,
    R: ScheduleSampling,
    S: ScheduleSampling,
](
    memory: PreparedMemory,
    var left: TypedSchedule[I, O, L],
    var right: TypedSchedule[I, P, R],
) raises MemoryError -> TypedSchedule[I, Tuple[O, P], S]:
    return TypedSchedule[I, Tuple[O, P], S].new_checked[
        _Intersection[I, O, P, L, R], _intersect_step[I, O, P, L, R, S]
    ](memory, _Intersection[I, O, P, L, R](left^, right^))


def _intersect_step[
    I: Movable & Deinitable,
    O: Movable & Deinitable,
    P: Movable & Deinitable,
    L: ScheduleSampling,
    R: ScheduleSampling,
    S: ScheduleSampling,
](
    capture: _Intersection[I, O, P, L, R],
    input: I,
    elapsed: Duration,
    sample: Optional[UnitInterval],
    memory: PreparedMemory,
) raises MemoryError -> TypedScheduleDecision[I, Tuple[O, P], S]:
    # Evaluate both checked physical transitions before inspecting logical arms.
    # A right-side physical refusal preempts an already produced left defect.
    var left = capture.left.step_checked(input, elapsed, sample)
    var right = capture.right.step_checked(input, elapsed, sample)
    var left_parts: Tuple[O, Optional[Tuple[Duration, TypedSchedule[I, O, L]]]]
    var right_parts: Tuple[P, Optional[Tuple[Duration, TypedSchedule[I, P, R]]]]
    try:
        left_parts = left^.take()
    except defect:
        return .failure(defect^)
    try:
        right_parts = right^.take()
    except defect:
        return .failure(defect^)
    var left_output, left_next = left_parts^
    var right_output, right_next = right_parts^
    if not left_next or not right_next:
        return .stop((left_output^, right_output^))
    var left_delay, left_policy = left_next.take()
    var right_delay, right_policy = right_next.take()
    var delay = right_delay if left_delay < right_delay else left_delay
    var next = _intersect_checked[I, O, P, L, R, S](
        memory, left_policy^, right_policy^
    )
    return .success(((left_output^, right_output^), Optional((delay, next^))))


def intersect[
    I: Movable & Deinitable,
    O: Movable & Deinitable,
    P: Movable & Deinitable,
    L: ScheduleSampling,
    R: ScheduleSampling,
    S: ScheduleSampling = CombinedSampling[L, R],
](
    memory: PreparedMemory,
    var left: TypedSchedule[I, O, L],
    var right: TypedSchedule[I, P, R],
) -> TypedSchedule[I, Tuple[O, P], S]:
    """Combine outputs left-to-right, with max delay and persistent next policy.
    """
    try:
        return _intersect_checked[I, O, P, L, R, S](memory, left^, right^)
    except error:
        return TypedSchedule[I, Tuple[O, P], S].refused(error^)
