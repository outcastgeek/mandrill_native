"""The retained prepared clock consumes separate, fixed physical regions."""
from std.testing import assert_equal, assert_true, assert_false
from std.runtime._asyncrt import create_raising_task
from effect.time.prepared_clock import (
    PreparedClockCapacity,
    PreparedTestClock,
    HasPreparedTestClock,
    prepared_sleep_tick,
)
from effect.time.clock_wait import (
    ClockTick,
    ClockWait,
    ClockAdvance,
    ClockWaitError,
)
from effect.time.schedule import Duration
from effect.memory.storage import (
    MemoryPlan,
    PreparedMemory,
    MemoryError,
    Partition,
    RegionKey,
)
from effect.core.computation import HasMemory
from effect.core.outcome import (
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from effect.runtime.async_run import start_effect
from effect.runtime.poll import RunContext


@fieldwise_init
struct Environment(HasMemory, HasPreparedTestClock):
    var backing: PreparedMemory
    var clock: PreparedTestClock

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.backing

    def prepared_clock(ref self) -> ref[self] PreparedTestClock:
        return self.clock


def classify(error: MemoryError) -> Int:
    return -error.code


@fieldwise_init
struct Policy(FailurePolicy):
    comptime E = Int

    def refusal(self, var reason: Refusal) -> Int:
        return -reason.code

    def interruption(self) -> Int:
        return -20

    def provider_failure(self, reason: ProviderFailure) -> Int:
        return -30

    def defect(self, var reason: Defect) -> Int:
        return -40

    def finalization(self, var reason: Finalization[Int]) -> Int:
        return -50


struct SpareRegion:
    pass


def discard_tick(var tick: ClockTick):
    pass


def discard_wait(var wait: ClockWait):
    pass


__async def await_advance(mut advance: ClockAdvance) raises -> NoneType:
    __await advance
    return None


__async def await_tick(mut wait: ClockWait) raises -> ClockTick:
    var outcome = __await wait
    return outcome^.take()


def assert_timer_full(clock: PreparedTestClock) raises:
    var refused = False
    try:
        _ = clock.sleep(Duration(1))
    except error:
        refused = True
        assert_equal(error.code, ClockWaitError.Memory)
        assert_equal(error.memory_code, MemoryError.NoSlot)
    assert_true(refused)


def exercise_effect(
    clock: PreparedTestClock, mut construction: PreparedMemory
) raises:
    var environment = Environment(PreparedMemory(32, 2048), clock.try_clone())
    var recipe = prepared_sleep_tick[Environment, Int, classify](
        Duration(1), construction
    )
    var admitted = start_effect(Policy(), recipe^, environment^)
    var driver, observer = admitted^.take()
    assert_false(driver.poll())
    assert_equal(clock.pending(), 1)
    # The run's independent spare records cannot replace the selected timer cell.
    assert_timer_full(clock)
    var advance = clock.advance(Duration(2))
    assert_false(advance.poll())
    assert_true(driver.poll())
    var observed = observer.poll()
    var outcome = observed.take()
    var tick = outcome^.take()
    assert_false(advance.poll())
    discard_tick(tick^)
    assert_true(advance.poll())
    assert_equal(clock.pending(), 0)


def main() raises:
    var invalid = False
    try:
        _ = PreparedClockCapacity(0, 1)
    except error:
        invalid = True
        assert_equal(error.code, MemoryError.InvalidLayout)
    assert_true(invalid)
    var capacity = PreparedClockCapacity(1, 1)
    var plan = MemoryPlan(65536)
    var clock = PreparedTestClock.prepare(plan, Duration(), capacity)
    var spare = plan.partition(Partition[SpareRegion](8, 1024))
    var sealed = plan^.seal()
    var construction = PreparedMemory(4, 2048)
    var recipe = prepared_sleep_tick[Environment, Int, classify](
        Duration(1), construction
    )
    assert_equal(clock.pending(), 0)
    _ = recipe^
    assert_equal(construction.usage().active, 0)
    var wait = clock.sleep(Duration(5))
    assert_equal(clock.pending(), 1)
    assert_timer_full(clock)
    discard_wait(wait^)
    assert_equal(clock.pending(), 0)
    var next = clock.sleep(Duration(5))
    var advance = clock.advance(Duration(10))
    assert_false(advance.poll())
    assert_equal(clock.now(), Duration(5))
    assert_equal(clock.pending(), 0)
    # An elapsed but unconsumed timer still owns the only timer slot.
    assert_timer_full(clock)
    var context = RunContext()
    var ready = next.poll(context)
    var outcome = ready.take()
    var tick = outcome^.take()
    var following = clock.sleep(Duration(5))
    _ = advance^
    var refused = False
    try:
        _ = clock.advance(Duration(1))
    except error:
        refused = True
        assert_equal(error.code, ClockWaitError.Memory)
        assert_equal(error.memory_code, MemoryError.NoSlot)
    assert_true(refused)
    # A held tick retains the withdrawn advancement's only slot.
    discard_tick(tick^)
    var fresh = clock.advance(Duration(5))
    assert_false(fresh.poll())
    ready = following.poll(context)
    outcome = ready.take()
    discard_tick(outcome^.take())
    assert_true(fresh.poll())
    assert_equal(clock.now(), Duration(10))
    # Spare physical storage cannot serve timer or advance overflow.
    assert_equal(spare.select(RegionKey[SpareRegion]()).usage().active, 0)
    var native_wait = clock.sleep(Duration(2))
    var native_advance = clock.advance(Duration(4))
    var waiting = create_raising_task(await_tick(native_wait))
    var advancing = create_raising_task(await_advance(native_advance))
    var native_tick: ClockTick
    try:
        native_tick = waiting^.wait()
    except error:
        # The second native task is linear even when its peer fails.
        try:
            _ = advancing^.wait()
        except:
            pass
        raise error^
    var elapsed = clock.now()
    discard_tick(native_tick^)
    _ = advancing^.wait()
    assert_equal(elapsed, Duration(12))
    assert_equal(clock.now(), Duration(14))
    exercise_effect(clock, construction)
    assert_equal(clock.now(), Duration(16))
    _ = native_wait^
    _ = native_advance^
    _ = next^
    _ = following^
    _ = fresh^
    _ = clock^
    _ = spare^
    _ = sealed^
