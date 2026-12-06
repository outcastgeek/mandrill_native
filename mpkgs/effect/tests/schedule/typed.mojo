"""Typed policy branches, composition and ordinary finite step admission."""
from std.atomic import Atomic
from std.testing import assert_equal
from effect.core.outcome import Defect, LibraryDefect
from effect.memory.storage import (
    PreparedMemory,
    MemoryError,
    SharedSlot,
    SlotLease,
)
from effect.time.schedule import Duration
from effect.time.random import UnitInterval
from effect.time.policies.core import TypedSchedule, TypedScheduleDecision
from effect.time.policies.sampling import (
    ScheduleSampling,
    Deterministic,
    Randomized,
)
from effect.time.policies.combinators import (
    PreparedScheduleTransition,
    unfold_with_storage,
    up_to,
    intersect,
)


@fieldwise_init
struct Input(Movable):
    var payload: SlotLease[Int]


@fieldwise_init
struct Output(Movable):
    var number: Int


@fieldwise_init
struct State(Movable):
    var index: Int
    var remaining: Int


@fieldwise_init
struct Probe(Movable):
    var calls: Atomic[Int64]
    var order: Atomic[Int64]


@fieldwise_init
struct Capture(Movable):
    var probe: SharedSlot[Probe]
    var delay: Duration
    var tag: Int
    var fail: Bool


def transition(
    capture: Capture,
    state: State,
    input: Input,
    elapsed: Duration,
    sample: Optional[UnitInterval],
) -> PreparedScheduleTransition[State, Output]:
    var seen = capture.probe._unsafe_mut_pointer()
    _ = seen[].calls.fetch_add(1)
    seen[].order.store(seen[].order.load() * 10 + Int64(capture.tag))
    if capture.fail:
        return PreparedScheduleTransition[State, Output].failure(
            Defect(70 + capture.tag, "typed transition")
        )
    var output = Output(input.payload.value() + state.index)
    if state.remaining == 0:
        var stopped: Optional[Tuple[Duration, State]] = None
        return PreparedScheduleTransition[State, Output].success(
            (output^, stopped^)
        )
    return PreparedScheduleTransition[State, Output].success(
        (
            output^,
            Optional(
                (capture.delay, State(state.index + 1, state.remaining - 1))
            ),
        )
    )


def policy(
    memory: PreparedMemory,
    seen: SharedSlot[Probe],
    delay: Duration,
    remaining: Int = 1,
    tag: Int = 1,
    fail: Bool = False,
) raises -> TypedSchedule[Input, Output]:
    return unfold_with_storage[Input, Output, State, Capture, transition](
        memory, State(0, remaining), Capture(seen.try_clone(), delay, tag, fail)
    )


def take[
    I: Movable & Deinitable, O: Movable & Deinitable, S: ScheduleSampling
](var decision: TypedScheduleDecision[I, O, S]) raises -> Tuple[
    O, Optional[Tuple[Duration, TypedSchedule[I, O, S]]]
]:
    try:
        return decision^.take()
    except defect:
        raise Error("unexpected typed schedule defect")


def defect_code[
    I: Movable & Deinitable, O: Movable & Deinitable, S: ScheduleSampling
](var decision: TypedScheduleDecision[I, O, S]) -> Int:
    try:
        _ = decision^.take()
    except defect:
        return defect.code
    return 0


def branches(
    memory: PreparedMemory, seen: SharedSlot[Probe], input: Input
) raises:
    var original = policy(memory, seen, Duration(3))
    var output, continuation = take(original.step(input, Duration()))
    assert_equal(output.number, 5)
    var delay, next_policy = continuation.take()
    assert_equal(delay, Duration(3))
    var next_output, stopped = take(next_policy.step(input, Duration(3)))
    assert_equal(next_output.number, 6)
    assert_equal(Bool(stopped), False)
    var repeated, repeated_next = take(original.step(input, Duration()))
    assert_equal(repeated.number, 5)
    assert_equal(Bool(repeated_next), True)
    assert_equal(input.payload.value(), 5)


def bounds(
    memory: PreparedMemory, seen: SharedSlot[Probe], input: Input
) raises:
    var exact = up_to(memory, policy(memory, seen, Duration(4)), Duration(10))
    var equal_output, equal_next = take(exact.step(input, Duration(6)))
    assert_equal(equal_output.number, 5)
    assert_equal(Bool(equal_next), True)
    var later_output, later_next = take(exact.step(input, Duration(7)))
    assert_equal(later_output.number, 5)
    assert_equal(Bool(later_next), False)
    var overflow = up_to(
        memory, policy(memory, seen, Duration(1)), Duration(UInt64.max)
    )
    assert_equal(
        defect_code(overflow.step(input, Duration(UInt64.max))),
        LibraryDefect.ClockDeadlineOverflow.code(),
    )


def intersections(
    memory: PreparedMemory, seen: SharedSlot[Probe], input: Input
) raises:
    seen._unsafe_mut_pointer()[].order.store(0)
    var both = intersect(
        memory,
        policy(memory, seen, Duration(2), tag=1),
        policy(memory, seen, Duration(5), tag=2),
    )
    var pair, continuation = take(both.step(input, Duration()))
    var left, right = pair^
    assert_equal(left.number, 5)
    assert_equal(right.number, 5)
    var delay, next_policy = continuation.take()
    assert_equal(delay, Duration(5))
    assert_equal(seen._unsafe_mut_pointer()[].order.load(), 12)
    var next_pair, stopped = take(next_policy.step(input, Duration(5)))
    var next_left, next_right = next_pair^
    assert_equal(next_left.number, 6)
    assert_equal(next_right.number, 6)
    assert_equal(Bool(stopped), False)
    seen._unsafe_mut_pointer()[].order.store(0)
    var stop = intersect(
        memory,
        policy(memory, seen, Duration(2), remaining=0, tag=1),
        policy(memory, seen, Duration(5), tag=2),
    )
    var stopped_pair, no_next = take(stop.step(input, Duration()))
    assert_equal(Bool(no_next), False)
    assert_equal(seen._unsafe_mut_pointer()[].order.load(), 12)
    seen._unsafe_mut_pointer()[].order.store(0)
    var failures = intersect(
        memory,
        policy(memory, seen, Duration(), tag=1, fail=True),
        policy(memory, seen, Duration(), tag=2, fail=True),
    )
    assert_equal(defect_code(failures.step(input, Duration())), 71)
    assert_equal(seen._unsafe_mut_pointer()[].order.load(), 12)


struct SelectedSampling(ImplicitlyCopyable, ScheduleSampling):
    comptime requires_random = False


def sampled_transition(
    tag: Int,
    state: Int,
    input: Int,
    elapsed: Duration,
    sample: Optional[UnitInterval],
) -> PreparedScheduleTransition[Int, Int]:
    guard case .some(selected) = sample else:
        return .failure(Defect.library(LibraryDefect.InvalidRandomSample))
    var output = tag + state + input + Int(selected.get() * 100)
    if state == 1:
        var stopped: Optional[Tuple[Duration, Int]] = None
        return .success((output, stopped^))
    return .success((output, Optional((Duration(1), state + 1))))


def selected_intersection(memory: PreparedMemory) raises:
    var left = unfold_with_storage[
        Int, Int, Int, Int, sampled_transition, Deterministic
    ](memory, 0, 100)
    var right = unfold_with_storage[
        Int, Int, Int, Int, sampled_transition, Randomized
    ](memory, 0, 200)
    var combined: TypedSchedule[
        Int, Tuple[Int, Int], SelectedSampling
    ] = intersect[Int, Int, Int, Deterministic, Randomized, SelectedSampling](
        memory, left^, right^
    )
    var first_sample: UnitInterval
    var second_sample: UnitInterval
    try:
        first_sample = UnitInterval(0.25)
        second_sample = UnitInterval(0.75)
    except defect:
        raise Error("valid supplied sample rejected")
    var output, continuation = take(combined.step(0, Duration(), first_sample))
    assert_equal(output[0], 125)
    assert_equal(output[1], 225)
    var delay, next_policy = continuation.take()
    assert_equal(delay, Duration(1))
    var retained: TypedSchedule[Int, Tuple[Int, Int], SelectedSampling] = (
        next_policy^
    )
    var next_output, stopped = take(
        retained.step(0, Duration(1), second_sample)
    )
    assert_equal(next_output[0], 176)
    assert_equal(next_output[1], 276)
    assert_equal(Bool(stopped), False)


def continuation_refusal(seen: SharedSlot[Probe], input: Input) raises:
    var memory = PreparedMemory(3, 1024)
    var original = policy(memory, seen, Duration(), remaining=1)
    var held = memory.reserve[Int]().initialize(9)
    var before = seen._unsafe_mut_pointer()[].calls.load()
    var code = 0
    try:
        _ = original.step_checked(input, Duration())
    except error:
        code = error.code
    assert_equal(code, MemoryError.NoSlot)
    assert_equal(seen._unsafe_mut_pointer()[].calls.load(), before + 1)
    assert_equal(input.payload.value(), 5)
    _ = held^
    var output, continuation = take(original.step(input, Duration()))
    assert_equal(output.number, 5)
    assert_equal(Bool(continuation), True)
    assert_equal(seen._unsafe_mut_pointer()[].calls.load(), before + 2)


def main() raises:
    var records = PreparedMemory(2, 1024)
    var seen = (
        records.reserve[Probe]()
        .initialize(Probe(Atomic[Int64](0), Atomic[Int64](0)))
        .share()
    )
    var input = Input(records.reserve[Int]().initialize(5))
    var memory = PreparedMemory(64, 4096)
    branches(memory, seen, input)
    bounds(memory, seen, input)
    intersections(memory, seen, input)
    selected_intersection(memory)
    continuation_refusal(seen, input)
