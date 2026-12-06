"""Timeout preserves an actual retained-environment quota refusal."""

from std.testing import assert_equal
from effect.core.computation import Effect
from effect.core.outcome import (
    Outcome,
    Refusal,
    Defect,
    Finalization,
    ProviderFailure,
)
from effect.memory.storage import PreparedMemory, MemoryError, SharedSlot
from effect.memory.resource_admission import (
    Admission,
    AdmissionBundle,
    ResourceCapacity,
)
from effect.time.schedule import Duration
from effect.time.clock_wait import PreparedClock, HasPreparedClock
from effect.time.scheduled import ScheduledEnvironment
from effect.time.timeout import timeout


@fieldwise_init
struct Environment(HasPreparedClock, ScheduledEnvironment):
    comptime ClockType = PreparedClock
    var frames: PreparedMemory
    var timing: PreparedClock
    var admission: Admission[2]
    var permit: Optional[AdmissionBundle[2]]
    var calls: SharedSlot[Int]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.frames

    def clock(ref self) -> ref[self] PreparedClock:
        return self.timing

    def wait_clock(ref self) -> ref[self] PreparedClock:
        return self.timing

    def retain(self) raises MemoryError -> Self:
        # A retained environment owns its control permit for its whole lifetime.
        var permit = self.admission.reserve_control([0, 1])
        var timing: PreparedClock
        try:
            timing = self.timing.try_clone()
        except error:
            raise MemoryError(
                error.memory_code,
                error.requested,
                error.available,
                resource=error.resource,
                control=error.control,
                key=error.key,
                region=error.region,
            )
        return Self(
            self.frames.try_clone(),
            timing^,
            self.admission.try_clone(),
            permit^,
            self.calls.try_clone(),
        )


def source(value: Int, mut env: Environment) -> Outcome[Int, Int]:
    # The fixture drives one operation synchronously and retains this counter.
    env.calls._unsafe_mut_pointer()[] += 1
    return Outcome[Int, Int].success(value)


def expired() -> Int:
    return 77


def on_memory(error: MemoryError) -> Int:
    return -error.code


def exact_refusal(reason: Refusal) -> Int:
    return Int(
        reason.code == MemoryError.CapacityExceeded
        and reason.requested_bytes == 1
        and reason.available_bytes == 0
        and reason.resource == 1
        and reason.control
    )


def main() raises:
    var construction = PreparedMemory(16, 4096)
    var frames = PreparedMemory(16, 4096)
    var timing = PreparedClock(frames)
    var limits: Array[ResourceCapacity, 2] = [
        ResourceCapacity(.Slots, 1, 1),
        ResourceCapacity(.Frames, 1, 0),
    ]
    var admission = Admission[2].prepare(frames, limits)
    var calls = frames.reserve[Int]().initialize(0).share()
    var env = Environment(
        frames.try_clone(),
        timing.try_clone(),
        admission.try_clone(),
        None,
        calls.try_clone(),
    )
    var baseline = frames.usage().active
    var cold = Effect[Int, Int, Environment].leaf[Int, source, on_memory](
        42, construction
    )
    var timed = timeout[Int, Int, Environment, expired, on_memory](
        cold^, Duration(1), construction
    )
    var observed = 0
    var terminal = timed._unsafe_run_exit(env)
    try:
        _ = terminal^.take()
    except reason:
        observed = reason.visit(
            lambda (value: Int) -> Int: 0,
            exact_refusal,
            lambda () -> Int: 0,
            lambda (value: ProviderFailure) -> Int: 0,
            lambda (value: Defect) -> Int: 0,
            lambda (value: Finalization[Int]) -> Int: 0,
        )
    assert_equal(observed, 1)
    assert_equal(calls.value(), 0)
    assert_equal(timing.pending(), 0)
    assert_equal(admission.usage().rejected_control, 1)
    assert_equal(frames.usage().active, baseline)
    _ = env^
    _ = timing^
    _ = admission^
    _ = calls^
    print("timeout: retained-environment control refusal preserves identity")
