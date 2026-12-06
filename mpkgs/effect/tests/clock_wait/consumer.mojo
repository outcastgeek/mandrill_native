from std.runtime._asyncrt import create_raising_task
from std.time import monotonic, sleep
from std.utils.lock import BlockingScopedLock
from std.testing import assert_equal, assert_true, assert_false
from effect import (
    HasMemory,
    PreparedMemory,
    Outcome,
    RunDriver,
    start_effect,
    observe_run,
)
from effect.time.clock_wait import (
    ClockAdvance,
    ClockWait,
    PreparedClock,
    HasPreparedClock,
    ClockTick,
    sleep_tick,
)
from effect.time.schedule import Duration
from effect.memory.storage import MemoryError
from effect.core.outcome import (
    FailurePolicy,
    Refusal,
    Defect,
    ProviderFailure,
    Finalization,
    FailureReason,
    PrimaryOutcome,
)
from effect.scope.owner import ScopeOwner, ScopedFiber, ScopeFinalization
from effect.runtime.poll import PendingOperation, RunContext
from effect.runtime.async_run import owned_run
from effect.runtime.wake import _RunWake


@fieldwise_init
struct Environment(HasMemory, HasPreparedClock):
    var backing: PreparedMemory
    var clock: PreparedClock

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.backing

    def wait_clock(ref self) -> ref[self] PreparedClock:
        return self.clock


struct Policy(FailurePolicy):
    comptime E = Int

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> Int:
        return -100 - reason.code

    def interruption(self) -> Int:
        return -1

    def provider_failure(self, reason: ProviderFailure) -> Int:
        return -200 - reason.code

    def defect(self, var reason: Defect) -> Int:
        return -300 - reason.code

    def finalization(self, var reason: Finalization[Int]) -> Int:
        return -400


def on_memory(error: MemoryError) -> Int:
    return -100 - error.code


def discard(var tick: ClockTick):
    pass


__async def drive_on_ready[
    Op: PendingOperation
](mut driver: RunDriver[Op]) raises -> Bool:
    if driver.poll():
        return False
    var ready = __await driver
    return ready and driver.poll()


def fire(mut advance: ClockAdvance) -> Bool:
    try:
        return not advance.poll()
    except:
        return False


def wait_until_parked(event: _RunWake) -> Bool:
    var cell = event._owner._unsafe_mut_pointer()
    var deadline = monotonic() + 5_000_000_000
    while monotonic() < deadline:
        with BlockingScopedLock(cell[].gate):
            if cell[].waiter:
                return True
        sleep(0.000001)
    return False


def exercise_ready_driver(memory: PreparedMemory, cancelled: Bool) raises:
    var clock = PreparedClock(memory)
    var construction = PreparedMemory(4, 2048)
    var recipe = sleep_tick[Environment, Int, on_memory](
        Duration(5), construction
    )
    var environment = Environment(memory.try_clone(), clock.try_clone())
    var driver, observer = start_effect(
        Policy(), recipe^, environment^, wake=True
    ).take()
    var cancellation = driver.cancellation_handle()
    var event = driver._context.value().value()._wake.value().try_clone()
    var advance = clock.advance(memory, Duration(10))
    var task = create_raising_task(drive_on_ready(driver))
    var registered = wait_until_parked(event)
    var woke = cancellation.request() if cancelled else fire(advance)
    var completed = task^.wait()
    assert_true(registered)
    assert_true(woke)
    assert_true(completed)
    assert_false(cancellation.request())
    var observation = observer.poll()
    var outcome = observation.take()
    if cancelled:
        var code = 0
        try:
            _ = outcome^.take()
        except error:
            code = error
        assert_equal(code, -1)
        assert_equal(clock.pending(), 0)
        assert_equal(clock.now(), Duration())
    else:
        var tick = outcome^.take()
        assert_equal(clock.now(), Duration(5))
        discard(tick^)
        assert_true(advance.poll())
        assert_equal(clock.now(), Duration(10))
    _ = cancellation^
    _ = event^


@fieldwise_init
struct ChildCleanup(PendingOperation):
    comptime A = NoneType
    comptime E = FailureReason[Int]
    var timer: ClockWait

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Self.E]]:
        var mask = context.mask_depth
        context.mask_depth = max(mask, 1)
        var ready = self.timer.poll(context)
        context.mask_depth = mask
        if case .some(var outcome) = ready^:
            try:
                _ = outcome^.take()
                return Outcome[NoneType, Self.E].success(None)
            except error:
                return Outcome[NoneType, Self.E].failure(
                    Self.E.expected(error.code)
                )
        return None

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect(1, "child timer lost"))


@fieldwise_init
struct ScopeClose(PendingOperation):
    comptime A = NoneType
    comptime E = FailureReason[Int]
    var memory: PreparedMemory
    var scope: ScopeOwner[Int]
    var child: Optional[ChildCleanup]
    var report: ScopeFinalization[Int]

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[NoneType, Self.E]]:
        var child = self.child^
        self.child = None
        if child:

            def start() raises Self.E {mut child} -> ChildCleanup:
                return child.take()

            try:
                _ = self.scope.fork(self.memory, context, start)
            except error:
                return Outcome[NoneType, Self.E].failure(error^)
        if not self.scope.poll_close(self.report, context):
            return None
        var report = self.report^
        self.report = ScopeFinalization[Int](PrimaryOutcome[Int].succeeded())
        if case .some(var failure) = report^.into_reason():
            return Outcome[NoneType, Self.E].failure(failure^)
        return Outcome[NoneType, Self.E].success(None)

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect(1, "parent driver lost"))


def exercise_scope_wake(memory: PreparedMemory) raises:
    var clock = PreparedClock(memory)
    var child = ChildCleanup(clock.sleep(memory, Duration(5)))
    var operation = ScopeClose(
        memory.try_clone(),
        ScopeOwner[Int](suspending_releases=True),
        child^,
        ScopeFinalization[Int](PrimaryOutcome[Int].succeeded()),
    )
    var driver, observer = owned_run(memory, operation^)
    driver.enable_wakes(memory)
    var event = driver._context.value().value()._wake.value().try_clone()
    var advance = clock.advance(memory, Duration(10))
    var task = create_raising_task(drive_on_ready(driver))
    var registered = wait_until_parked(event)
    var fired = fire(advance)
    assert_true(task^.wait())
    assert_true(registered)
    assert_true(fired)
    var result = observer.poll()
    var outcome = result.take()
    assert_true(outcome.is_success())
    assert_true(advance.poll())
    assert_equal(clock.now(), Duration(10))
    _ = event^


__async def join_clock_child[
    origin: Origin
](
    mut fiber: ScopedFiber[ChildCleanup, origin],
    mut context: RunContext,
) raises -> Bool:
    if fiber.poll(context) or not context._wake_armed:
        return False
    var ready = __await context._wake.value()
    var result = fiber.poll(context)
    return ready and Bool(result) and result.value().is_success()


def exercise_scope_join_wake(memory: PreparedMemory) raises:
    var clock = PreparedClock(memory)
    var child = Optional(ChildCleanup(clock.sleep(memory, Duration(5))))
    var scope = ScopeOwner[Int](suspending_releases=True)
    var context = RunContext()
    context._wake = _RunWake.prepare(memory)
    var event = context._wake.value().try_clone()
    var advance = clock.advance(memory, Duration(10))

    def start() raises FailureReason[Int] {mut child} -> ChildCleanup:
        return child.take()

    var fiber: ScopedFiber[ChildCleanup, origin_of(scope)]
    try:
        fiber = scope.fork(memory, context, start)
    except:
        raise Error("scoped timer admission failed")
    var task = create_raising_task(join_clock_child(fiber, context))
    var registered = wait_until_parked(event)
    var fired = fire(advance)
    var joined = task^.wait()
    assert_true(registered)
    assert_true(fired)
    assert_true(joined)
    assert_true(
        not scope.close_collect(PrimaryOutcome[Int].succeeded()).has_failures()
    )


def exercise(memory: PreparedMemory, cancelled: Bool) raises:
    var clock = PreparedClock(memory)
    var construction = PreparedMemory(8, 2048)
    var recipe = sleep_tick[Environment, Int, on_memory](
        Duration(5), construction
    )
    var environment = Environment(memory.try_clone(), clock.try_clone())
    var admitted = start_effect(Policy(), recipe^, environment^)
    var (driver, observer) = admitted^.take()
    assert_false(driver.poll())
    assert_equal(clock.pending(), 1)
    var advance = clock.advance(memory, Duration(10))
    var fired = advance.poll()
    var task = create_raising_task(observe_run(observer))
    var cell = observer._completion._unsafe_mut_pointer()
    var registered = False
    while not registered:
        cell[].acquire()
        registered = Bool(cell[].waiter)
        cell[].release()
        if not registered:
            sleep(0.0001)
    if cancelled:
        driver.request_cancel()
    var completed = driver.poll()
    var result = task^.wait()
    assert_false(fired)
    assert_true(completed)
    var outcome = result.take()
    if cancelled:
        assert_true(outcome.is_failure())
        var failed = False
        try:
            _ = outcome^.take()
        except error:
            assert_equal(error, -1)
            failed = True
        assert_true(failed)
        assert_true(advance.poll())
    else:
        var tick = outcome^.take()
        assert_false(advance.poll())
        discard(tick^)
        assert_true(advance.poll())
    assert_equal(clock.pending(), 0)
    assert_equal(clock.now(), Duration(10))
    _ = clock


def main() raises:
    var memory = PreparedMemory(32, 4096)
    exercise(memory, False)
    assert_equal(memory.usage().active, 0)
    exercise(memory, True)
    assert_equal(memory.usage().active, 0)
    exercise_ready_driver(memory, False)
    assert_equal(memory.usage().active, 0)
    exercise_ready_driver(memory, True)
    assert_equal(memory.usage().active, 0)
    exercise_scope_wake(memory)
    assert_equal(memory.usage().active, 0)
    exercise_scope_join_wake(memory)
    assert_equal(memory.usage().active, 0)
    print(
        "R-selected admitted timer -> linear native await -> held tick/cancel"
        " settlement -> all records retired: PASS"
    )
