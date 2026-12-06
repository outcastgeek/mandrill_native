"""Jittered recurrence uses the running R and forwards active interruption."""
from std.atomic import Atomic
from std.testing import assert_equal, assert_true
from effect.core.computation import Effect, Exit
from effect.core.capture import UnsafeAuditedCapture
from effect.core.outcome import Outcome, FailureReason, Defect
from effect.memory.storage import PreparedMemory, SharedSlot, MemoryError
from effect.runtime.poll import PendingOperation, RunContext
from effect.runtime.async_run import (
    start_effect,
    EffectOperation,
    RunDriver,
    RunObserver,
)
from effect.time.schedule import Duration, Schedule, TestClock
from effect.time.scheduled import ScheduledEnvironment, retry, repeat
from effect.time.random import Random, HasRandom, UnitInterval
from effect.time.jitter import JitteredSchedule
from runtime import Policy


struct Counts(Movable):
    var calls: Atomic[Int64]
    var samples: Atomic[Int64]
    var waits: Atomic[Int64]
    var seconds: Atomic[Int64]
    var signals: Atomic[Int64]

    def __init__(out self):
        self.calls = Atomic[Int64](0)
        self.samples = Atomic[Int64](0)
        self.waits = Atomic[Int64](0)
        self.seconds = Atomic[Int64](0)
        self.signals = Atomic[Int64](0)


@fieldwise_init
struct Samples(Random, UnsafeAuditedCapture):
    var counts: SharedSlot[Counts]

    @staticmethod
    def audit_capture():
        # Counted scalar/atomic-only state, independent of application borrows.
        pass

    def sample(mut self) raises Defect -> UnitInterval:
        _ = self.counts._unsafe_mut_pointer()[].samples.fetch_add(1)
        return UnitInterval(0.5)


@fieldwise_init
struct Environment(HasRandom, ScheduledEnvironment):
    comptime ClockType = TestClock
    comptime RandomType = Samples
    var frames: PreparedMemory
    var timing: TestClock
    var sampling: Samples

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def clock(ref self) -> ref[self] TestClock:
        return self.timing

    def random[origin: MutOrigin](ref[origin] self) -> ref[origin] Samples:
        return self.sampling

    def retain(self) raises MemoryError -> Self:
        return Self(
            self.frames.try_clone(),
            TestClock(self.timing.now()),
            Samples(self.sampling.counts.try_clone()),
        )


@fieldwise_init
struct Wait(PendingOperation):
    comptime A = NoneType
    comptime E = FailureReason[Int]
    var done: Bool

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Self.E]]:
        if self.done:
            return None
        self.done = True
        if context.interrupted():
            return Outcome[NoneType, Self.E].failure(self.cancelled())
        return Outcome[NoneType, Self.E].success(None)

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect(1, "wait owner retired"))


def wait(delay: Duration, mut env: Environment) -> Wait:
    var counts = env.sampling.counts._unsafe_mut_pointer()
    _ = counts[].waits.fetch_add(1)
    _ = counts[].seconds.fetch_add(Int64(delay.as_seconds_f64()))
    return Wait(False)


def on_memory(error: MemoryError) -> Int:
    return -error.code


def attempt(mode: Int, mut env: Environment) -> Outcome[Int, Int]:
    var index = env.sampling.counts._unsafe_mut_pointer()[].calls.fetch_add(1)
    if (mode == 0 and index < 2) or (mode == 1 and index == 2):
        return Outcome[Int, Int].failure(7)
    return Outcome[Int, Int].success(Int(index))


@fieldwise_init
struct Active(PendingOperation, UnsafeAuditedCapture):
    comptime A = Int
    comptime E = FailureReason[Int]
    var counts: Optional[SharedSlot[Counts]]

    @staticmethod
    def audit_capture():
        pass

    def poll(mut self, mut context: RunContext) -> Optional[Exit[Int, Int]]:
        if not self.counts:
            return Exit[Int, Int].failure(self.driver_lost())
        if self.counts.value().value().signals.load() == 0:
            return None
        return Exit[Int, Int].failure(self.cancelled())

    def request_interrupt(mut self):
        if self.counts:
            _ = self.counts.value()._unsafe_mut_pointer()[].signals.fetch_add(1)

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect(1, "active owner retired"))


def active(unused: NoneType, mut env: Environment) -> Active:
    try:
        return Active(env.sampling.counts.try_clone())
    except error:
        return Active(None)


def main() raises:
    var construction = PreparedMemory(16, 4096)
    var frames = PreparedMemory(32, 4096)
    var counts = frames.reserve[Counts]().initialize(Counts()).share()
    var env = Environment(
        frames.try_clone(), TestClock(), Samples(counts.try_clone())
    )
    var policy: JitteredSchedule
    try:
        policy = JitteredSchedule(Schedule.spaced(Duration(2)), 1, 2)
    except error:
        raise Error("valid jitter rejected")
    var source = Effect[Int, Int, Environment].leaf[Int, attempt, on_memory](
        0, construction
    )
    var retried = retry[Int, Int, Environment, Wait, wait, on_memory](
        source^, policy, construction
    )
    assert_equal(counts.value().calls.load(), 0)
    assert_equal(retried.run(env, Policy()).take(), 2)
    assert_equal(counts.value().calls.load(), 3)
    assert_equal(counts.value().samples.load(), 2)
    assert_equal(counts.value().waits.load(), 2)
    assert_equal(counts.value().seconds.load(), 6)

    counts._unsafe_mut_pointer()[].calls.store(0)
    var repeated_source = Effect[Int, Int, Environment].leaf[
        Int, attempt, on_memory
    ](1, construction)
    var repeated = repeat[Int, Int, Environment, Wait, wait, on_memory](
        repeated_source^, policy, construction
    )
    var code = 0
    try:
        _ = repeated.run(env, Policy()).take()
    except error:
        code = error
    assert_equal(code, 7)
    assert_equal(counts.value().calls.load(), 3)
    assert_equal(counts.value().samples.load(), 4)
    assert_equal(counts.value().seconds.load(), 12)

    var pending = Effect[Int, Int, Environment].pending_reason[
        NoneType, Active, active, on_memory
    ](None, construction)
    var cancellable = retry[Int, Int, Environment, Wait, wait, on_memory](
        pending^, policy, construction
    )
    var driver: RunDriver[EffectOperation[Int, Environment, Policy]]
    var observer: RunObserver[Int, Int]
    try:
        driver, observer = start_effect(Policy(), cancellable^, env^).take()
    except error:
        raise Error("scheduled driver admission failed")
    assert_true(not driver.poll())
    driver.request_cancel()
    assert_equal(counts.value().signals.load(), 1)
    assert_true(driver.poll())
    var result = observer.poll()
    try:
        _ = result.take().take()
    except error:
        code = error
    assert_equal(code, -1)
    assert_equal(counts.value().samples.load(), 4)
    print(
        "jittered retry/repeat: R samples, exact delays, cold source and"
        " immediate child interruption passed"
    )
