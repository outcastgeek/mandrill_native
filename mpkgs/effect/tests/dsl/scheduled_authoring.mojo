"""Scheduling authoring infers source roles and retains selected capabilities."""
from std.atomic import Atomic
from std.testing import assert_equal
from effect.authoring.scheduling import retry, repeat, timeout
from effect.core.computation import Effect
from effect.core.outcome import (
    Outcome,
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from effect.memory.storage import PreparedMemory, SharedSlot, MemoryError
from effect.time.schedule import Duration, Schedule
from effect.time.scheduled import ScheduledEnvironment
from effect.time.clock_wait import PreparedClock, HasPreparedClock
from effect.time.random import HasRandom, Random, UnitInterval
from effect.time.jitter import JitteredSchedule
from effect.time.policies.core import TypedSchedule
from effect.time.policies.sampling import Randomized


@fieldwise_init
struct Counts(Movable):
    var calls: Atomic[Int64]
    var samples: Atomic[Int64]


@fieldwise_init
struct Environment(HasPreparedClock, ScheduledEnvironment):
    comptime ClockType = PreparedClock
    var storage: PreparedMemory
    var timing: PreparedClock
    var counts: SharedSlot[Counts]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage

    def clock(ref self) -> ref[self] PreparedClock:
        return self.timing

    def wait_clock(ref self) -> ref[self] PreparedClock:
        return self.timing

    def retain(self) raises MemoryError -> Self:
        var clock: PreparedClock
        try:
            clock = self.timing.try_clone()
        except error:
            raise MemoryError(
                error.memory_code, error.requested, error.available
            )
        return Self(self.storage.try_clone(), clock^, self.counts.try_clone())


@fieldwise_init
struct Samples(Random):
    var counts: SharedSlot[Counts]

    def sample(mut self) raises Defect -> UnitInterval:
        _ = self.counts._unsafe_mut_pointer()[].samples.fetch_add(1)
        return UnitInterval(0.5)


@fieldwise_init
struct RandomEnvironment(HasPreparedClock, HasRandom, ScheduledEnvironment):
    comptime ClockType = PreparedClock
    comptime RandomType = Samples
    var base: Environment
    var sampling: Samples

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.base.storage

    def clock(ref self) -> ref[self] PreparedClock:
        return self.base.timing

    def wait_clock(ref self) -> ref[self] PreparedClock:
        return self.base.timing

    def random[origin: MutOrigin](ref[origin] self) -> ref[origin] Samples:
        return self.sampling

    def retain(self) raises MemoryError -> Self:
        return Self(
            self.base.retain(), Samples(self.sampling.counts.try_clone())
        )


struct Policy(Copyable, FailurePolicy):
    comptime E = Int

    def __init__(out self):
        pass

    def refusal(self, var error: Refusal) -> Int:
        return 90

    def interruption(self) -> Int:
        return 91

    def provider_failure(self, error: ProviderFailure) -> Int:
        return 92

    def defect(self, var error: Defect) -> Int:
        return error.code

    def finalization(self, var error: Finalization[Int]) -> Int:
        return 93


def capacity(error: MemoryError) -> Int:
    return 90


def expired() -> Int:
    return 91


def successful(value: Int, mut env: Environment) -> Outcome[Int, Int]:
    _ = env.counts._unsafe_mut_pointer()[].calls.fetch_add(1)
    return Outcome[Int, Int].success(value + 1)


def failing(value: Int, mut env: Environment) -> Outcome[Int, Int]:
    _ = env.counts._unsafe_mut_pointer()[].calls.fetch_add(1)
    return Outcome[Int, Int].failure(value)


def random_success(value: Int, mut env: RandomEnvironment) -> Outcome[Int, Int]:
    return successful(value, env.base)


def random_failure(value: Int, mut env: RandomEnvironment) -> Outcome[Int, Int]:
    return failing(value, env.base)


def result(var value: Outcome[Int, Int]) -> Int:
    try:
        return value^.take()
    except error:
        return error


def jitter() raises -> JitteredSchedule:
    try:
        return JitteredSchedule(Schedule.recurs(0), 0.5, 1.0)
    except:
        raise Error("valid jitter policy was refused")


def main() raises:
    var frames = PreparedMemory(256, 16384)
    var construction = PreparedMemory(128, 16384)
    var counts = (
        frames.reserve[Counts]()
        .initialize(Counts(Atomic(Int64(0)), Atomic(Int64(0))))
        .share()
    )
    var clock: PreparedClock
    try:
        clock = PreparedClock(frames)
    except:
        raise Error("clock preparation refused")
    var env = Environment(frames.try_clone(), clock^, counts.try_clone())
    var random_env = RandomEnvironment(
        env.retain(), Samples(counts.try_clone())
    )
    var legacy_retry = retry[capacity](
        Effect[Int, Int, Environment].leaf[Int, failing, capacity](
            7, construction
        ),
        Schedule.recurs(0),
        construction,
    )
    var legacy_repeat = repeat[capacity](
        Effect[Int, Int, Environment].leaf[Int, successful, capacity](
            10, construction
        ),
        Schedule.recurs(0),
        construction,
    )
    var typed_retry = retry[capacity](
        Effect[Int, Int, Environment].leaf[Int, failing, capacity](
            7, construction
        ),
        TypedSchedule[Int, UInt].recurs(0),
        construction,
    )
    var typed_repeat = repeat[capacity](
        Effect[Int, Int, Environment].leaf[Int, successful, capacity](
            10, construction
        ),
        TypedSchedule[Int, UInt].recurs(0),
        construction,
    )
    var timed = timeout[expired, capacity](
        Effect[Int, Int, Environment].leaf[Int, successful, capacity](
            10, construction
        ),
        Duration(),
        construction,
    )
    var jitter_retry = retry[capacity](
        Effect[Int, Int, RandomEnvironment].leaf[Int, random_failure, capacity](
            7, construction
        ),
        jitter(),
        construction,
    )
    var jitter_repeat = repeat[capacity](
        Effect[Int, Int, RandomEnvironment].leaf[Int, random_success, capacity](
            10, construction
        ),
        jitter(),
        construction,
    )
    var random_retry = retry[capacity](
        Effect[Int, Int, RandomEnvironment].leaf[Int, random_failure, capacity](
            7, construction
        ),
        TypedSchedule[Int, UInt, Randomized].recurs(0),
        construction,
    )
    var random_repeat = repeat[capacity](
        Effect[Int, Int, RandomEnvironment].leaf[Int, random_success, capacity](
            10, construction
        ),
        TypedSchedule[Int, UInt, Randomized].recurs(0),
        construction,
    )
    assert_equal(counts.value().calls.load(), 0)
    assert_equal(counts.value().samples.load(), 0)
    assert_equal(result(legacy_retry.run(env, Policy())), 7)
    assert_equal(result(legacy_repeat.run(env, Policy())), 11)
    assert_equal(result(typed_retry.run(env, Policy())), 7)
    assert_equal(result(typed_repeat.run(env, Policy())), 11)
    assert_equal(result(timed.run(env, Policy())), 11)
    assert_equal(result(jitter_retry.run(random_env, Policy())), 7)
    assert_equal(result(jitter_repeat.run(random_env, Policy())), 11)
    assert_equal(result(random_retry.run(random_env, Policy())), 7)
    assert_equal(result(random_repeat.run(random_env, Policy())), 11)
    assert_equal(counts.value().calls.load(), 9)
    assert_equal(counts.value().samples.load(), 4)
