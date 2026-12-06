from effect import start_effect
from effect.core.computation import Effect, EffectConstruction, HasMemory
from effect.core.outcome import (
    Defect,
    FailurePolicy,
    Finalization,
    ProviderFailure,
    Refusal,
)
from effect.memory.storage import MemoryError, PreparedMemory, SharedSlot
from effect.time.clock_wait import ClockTick, PreparedClock, ClockAdvance
from effect.time.schedule import Duration, HasClock
from effect.time.sleep_clock import (
    PreparedSleepClock,
    sleep_tick_with_storage,
    sleep_with_storage,
)
from effect.scope.finalization import ensuring
from std.testing import assert_equal, assert_true, assert_false


@fieldwise_init
struct Environment(HasClock, HasMemory):
    comptime ClockType = PreparedSleepClock
    var storage: PreparedMemory
    var selected: PreparedSleepClock

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage

    def clock(ref self) -> ref[self] PreparedSleepClock:
        return self.selected


struct Policy(FailurePolicy):
    comptime E = Int

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> Int:
        return -reason.code

    def interruption(self) -> Int:
        return -100

    def provider_failure(self, reason: ProviderFailure) -> Int:
        return -200

    def defect(self, var reason: Defect) -> Int:
        return -300

    def finalization(self, var reason: Finalization[Int]) -> Int:
        return -400


def capacity(error: MemoryError) -> Int:
    return -error.code


def discard_tick(var tick: ClockTick):
    pass


def exercise(cancelled: Bool) raises:
    var memory = PreparedMemory(32, 4096)
    var clock = PreparedClock(memory)
    var construction_memory = PreparedMemory(4, 4096)
    var construction = EffectConstruction[Int, Environment].from_pool(
        construction_memory, capacity
    )
    var recipe = sleep_tick_with_storage[Environment, Int](
        construction, Duration(5)
    )
    assert_equal(clock.pending(), 0)
    var environment = Environment(
        memory.try_clone(), PreparedSleepClock(clock.try_clone())
    )
    var admitted = start_effect(Policy(), recipe^, environment^)
    var driver, observer = admitted^.take()
    assert_equal(clock.pending(), 0)
    assert_false(driver.poll())
    assert_equal(clock.pending(), 1)
    var advance = clock.advance(memory, Duration(10))
    assert_false(advance.poll())
    assert_equal(clock.now(), Duration(5))
    if cancelled:
        driver.request_cancel()
    assert_true(driver.poll())
    var observed = observer.poll()
    var outcome = observed.take()
    if cancelled:
        var interrupted = False
        try:
            _ = outcome^.take()
        except error:
            interrupted = error == -100
        assert_true(interrupted)
    else:
        var tick = outcome^.take()
        assert_false(advance.poll())
        discard_tick(tick^)
    assert_true(advance.poll())
    assert_equal(clock.now(), Duration(10))
    assert_equal(clock.pending(), 0)


@fieldwise_init
struct UnitEnvironment(HasClock, HasMemory):
    comptime ClockType = PreparedSleepClock
    var storage: PreparedMemory
    var selected: PreparedSleepClock
    var advance: SharedSlot[ClockAdvance]
    var early: SharedSlot[Bool]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage

    def clock(ref self) -> ref[self] PreparedSleepClock:
        return self.selected


def register_second(
    unused: NoneType, mut env: UnitEnvironment
) -> Effect[NoneType, Int, UnitEnvironment]:
    # SAFETY: this deterministic fixture polls the shared advance serially.
    # Probe inside the success continuation before the second registration.
    try:
        env.early._unsafe_mut_pointer()[] = (
            env.advance._unsafe_mut_pointer()[].poll()
        )
    except:
        env.early._unsafe_mut_pointer()[] = True
    try:
        var construction = EffectConstruction[Int, UnitEnvironment].from_pool(
            env.memory(), capacity
        )
        return sleep_with_storage[UnitEnvironment, Int](
            construction, Duration(5)
        )
    except error:
        return Effect[NoneType, Int, UnitEnvironment].refused(error^, capacity)


def second_sleep(
    var unused: NoneType, mut env: UnitEnvironment
) -> Effect[NoneType, Int, UnitEnvironment]:
    return Effect[NoneType, Int, UnitEnvironment].defer[
        NoneType, register_second, capacity
    ](None, env.storage)


def keep_unit(var value: NoneType) -> NoneType:
    return None


def unit_frontier(quantum: Bool = False, cleanup: Bool = False) raises:
    var memory = PreparedMemory(128, 4096)
    var clock = PreparedClock(memory)
    var advance = (
        memory.reserve[ClockAdvance]()
        .initialize(clock.advance(memory, Duration(10)))
        .share()
    )
    var early = memory.reserve[Bool]().initialize(False).share()
    var construction_memory = PreparedMemory(4096 if quantum else 16, 4096)
    var construction = EffectConstruction[Int, UnitEnvironment].from_pool(
        construction_memory, capacity
    )
    var first = sleep_with_storage[UnitEnvironment, Int](
        construction, Duration(5)
    )
    if quantum:
        # Synchronous work crossing a quantum is not a native suspension.
        for _ in range(1025):
            first = first^.map[NoneType, keep_unit, capacity](
                construction_memory
            )
    var recipe: Effect[NoneType, Int, UnitEnvironment]
    if cleanup:
        var finalizer = Effect[NoneType, Int, UnitEnvironment].defer[
            NoneType, register_second, capacity
        ](None, construction_memory)
        recipe = ensuring[NoneType, Int, UnitEnvironment, capacity](
            first^, finalizer^, construction_memory
        )
    else:
        recipe = first^.bind[NoneType, second_sleep, capacity](
            construction_memory
        )
    var env = UnitEnvironment(
        memory.try_clone(),
        PreparedSleepClock(clock.try_clone()),
        advance.try_clone(),
        early.try_clone(),
    )
    var admitted = start_effect(Policy(), recipe^, env^)
    var driver, observer = admitted^.take()
    assert_false(driver.poll())
    assert_false(advance._unsafe_mut_pointer()[].poll())
    assert_equal(clock.now(), Duration(5))
    assert_false(driver.poll())
    assert_false(early.value())
    if quantum:
        assert_equal(clock.pending(), 0)
        assert_false(advance._unsafe_mut_pointer()[].poll())
        assert_equal(clock.now(), Duration(5))
        for _ in range(8):
            if clock.pending() == 1:
                break
            assert_false(driver.poll())
    assert_equal(clock.pending(), 1)
    assert_false(advance._unsafe_mut_pointer()[].poll())
    assert_equal(clock.now(), Duration(10))
    assert_true(driver.poll())
    var observed = observer.poll()
    var outcome = observed.take()
    _ = outcome^.take()
    assert_true(advance._unsafe_mut_pointer()[].poll())
    _ = advance^
    _ = early^


def main() raises:
    exercise(False)
    exercise(True)
    unit_frontier()
    unit_frontier(quantum=True)
    unit_frontier(cleanup=True)
