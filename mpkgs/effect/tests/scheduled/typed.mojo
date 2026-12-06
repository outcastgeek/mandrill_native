"""Typed retry/repeat consume the actual attempt input without requiring random."""
from std.atomic import Atomic
from std.testing import assert_equal
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.core.computation import Effect, HasMemory
from effect.core.outcome import Defect
from effect.memory.storage import PreparedMemory, SharedSlot, MemoryError
from effect.time.clock_wait import PreparedClock, ClockSleep
from effect.time.schedule import Duration
from effect.time.random import UnitInterval
from effect.time.policies.core import TypedSchedule, TypedScheduleDecision
from effect.time.policies.sampling import ScheduleSampling
from effect.time.scheduled import retry, repeat
from runtime import (
    Counts,
    Environment,
    Policy,
    wait,
    on_memory,
    failing,
    successful,
    failure_of,
    success_of,
    reset,
)


@fieldwise_init
struct Observed(Movable):
    var decisions: Atomic[Int64]
    var last: Atomic[Int64]
    var sampled: Atomic[Int64]


@fieldwise_init
struct Cursor(Movable, UnsafeAuditedCapture):
    var observed: SharedSlot[Observed]
    var remaining: Int

    @staticmethod
    def audit_capture():
        require_owned_capture[SharedSlot[Observed]]()


def decide(
    cursor: Cursor,
    input: Int,
    elapsed: Duration,
    sample: Optional[UnitInterval],
    memory: PreparedMemory,
) raises MemoryError -> TypedScheduleDecision[Int, Int]:
    _ = cursor.observed._unsafe_mut_pointer()[].decisions.fetch_add(1)
    cursor.observed._unsafe_mut_pointer()[].last.store(Int64(input))
    cursor.observed._unsafe_mut_pointer()[].sampled.store(Int64(Bool(sample)))
    if cursor.remaining == 0:
        return TypedScheduleDecision[Int, Int].stop(input)
    var next = TypedSchedule[Int, Int].new_checked[Cursor, decide](
        memory, Cursor(cursor.observed.try_clone(), cursor.remaining - 1)
    )
    return TypedScheduleDecision[Int, Int].success(
        (input, Optional((Duration(), next^)))
    )


def main() raises:
    var construction = PreparedMemory(64, 8192)
    var frames = PreparedMemory(64, 8192)
    var counts = frames.reserve[Counts]().initialize(Counts()).share()
    var observed = (
        frames.reserve[Observed]()
        .initialize(
            Observed(Atomic(Int64(0)), Atomic(Int64(0)), Atomic(Int64(0)))
        )
        .share()
    )
    var clock = PreparedClock(frames)
    var env = Environment(frames^, clock^, counts^)
    var series = TypedSchedule[Int, Int].new_checked[Cursor, decide](
        construction, Cursor(observed.try_clone(), 1)
    )
    var source = Effect[Int, Int, Environment].leaf[Int, failing, on_memory](
        5, construction
    )
    var retried = retry[
        Int, Int, Environment, ClockSleep[Int], wait, on_memory
    ](source^, series^, construction)
    assert_equal(env.counts.value().calls.load(), 0)
    assert_equal(observed.value().decisions.load(), 0)
    assert_equal(failure_of(retried.run(env, Policy())), 6)
    assert_equal(observed.value().decisions.load(), 2)
    assert_equal(observed.value().last.load(), 6)
    assert_equal(observed.value().sampled.load(), 0)
    assert_equal(env.counts.value().waits.load(), 1)

    reset(env)
    observed._unsafe_mut_pointer()[].decisions.store(0)
    var repetition = TypedSchedule[Int, Int].new_checked[Cursor, decide](
        construction, Cursor(observed.try_clone(), 2)
    )
    var success = Effect[Int, Int, Environment].leaf[
        Int, successful, on_memory
    ](10, construction)
    var repeated = repeat[
        Int, Int, Environment, ClockSleep[Int], wait, on_memory
    ](success^, repetition^, construction)
    assert_equal(success_of(repeated.run(env, Policy())), 12)
    assert_equal(observed.value().decisions.load(), 3)
    assert_equal(observed.value().last.load(), 12)
    assert_equal(observed.value().sampled.load(), 0)
    assert_equal(env.counts.value().waits.load(), 2)

    custom_sampling(construction, env, observed)


struct CustomSampling(ImplicitlyCopyable, ScheduleSampling):
    comptime requires_random = False

    @staticmethod
    def sample[
        R: HasMemory
    ](mut environment: R) raises Defect -> Optional[UnitInterval]:
        return UnitInterval(0.25)


def custom_decide(
    cursor: Cursor,
    input: Int,
    elapsed: Duration,
    sample: Optional[UnitInterval],
    memory: PreparedMemory,
) raises MemoryError -> TypedScheduleDecision[Int, Int, CustomSampling]:
    guard case .some(unit) = sample else:
        return .failure(Defect(71, "custom sampler was bypassed"))
    _ = cursor.observed._unsafe_mut_pointer()[].decisions.fetch_add(1)
    cursor.observed._unsafe_mut_pointer()[].sampled.store(
        Int64(unit.get() * 100)
    )
    return .stop(input)


def custom_sampling(
    mut construction: PreparedMemory,
    mut env: Environment,
    observed: SharedSlot[Observed],
) raises:
    # R deliberately has no HasRandom. The custom marker supplies the value.
    reset(env)
    observed._unsafe_mut_pointer()[].decisions.store(0)
    var policy = TypedSchedule[Int, Int, CustomSampling].new_checked[
        Cursor, custom_decide
    ](construction, Cursor(observed.try_clone(), 0))
    var source = Effect[Int, Int, Environment].leaf[Int, failing, on_memory](
        5, construction
    )
    var retried = retry[
        Int, Int, Environment, ClockSleep[Int], wait, on_memory
    ](source^, policy^, construction)
    assert_equal(observed.value().decisions.load(), 0)
    assert_equal(failure_of(retried.run(env, Policy())), 5)
    assert_equal(observed.value().decisions.load(), 1)
    assert_equal(observed.value().sampled.load(), 25)
    assert_equal(env.counts.value().waits.load(), 0)
    reset(env)
    var repetition = TypedSchedule[Int, Int, CustomSampling].new_checked[
        Cursor, custom_decide
    ](construction, Cursor(observed.try_clone(), 0))
    var success = Effect[Int, Int, Environment].leaf[
        Int, successful, on_memory
    ](10, construction)
    var repeated = repeat[
        Int, Int, Environment, ClockSleep[Int], wait, on_memory
    ](success^, repetition^, construction)
    assert_equal(success_of(repeated.run(env, Policy())), 10)
    assert_equal(observed.value().decisions.load(), 2)
    assert_equal(observed.value().sampled.load(), 25)
    assert_equal(env.counts.value().waits.load(), 0)
