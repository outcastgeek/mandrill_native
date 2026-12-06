"""Native ready-race, bounded stack, cancellation and single-worker progress."""
from std.atomic import Atomic
from std.builtin._coroutine import AnyCoroutine, _suspend_async
from std.runtime._asyncrt import create_raising_task
from std.testing import assert_equal, assert_false, assert_true
from effect.memory.storage import PreparedMemory, SharedSlot
from effect.core.outcome import Outcome
from effect.runtime.poll import PendingOperation, RunContext
from effect.runtime.wake import _RunWake
from effect.runtime.async_run import unsafe_owned_run, drive_run


__async def ready_loop(mut wake: _RunWake) raises -> Int:
    for _ in range(100000):
        wake.notify()
        _ = __await wake
    return 100000


__async def registration_race(mut wake: _RunWake) raises -> Int:
    # Force notification into the check/register window. Registration must
    # enqueue the continuation and never resume it recursively on this stack.
    def register(handle: AnyCoroutine) {wake}:
        wake.notify()
        wake._register(handle)

    for _ in range(100000):
        _suspend_async(register)
    return 42


__async def close_registered(mut wake: _RunWake) raises -> Bool:
    def register(handle: AnyCoroutine) {wake}:
        wake._register(handle)
        wake.close()

    _suspend_async(register)
    return True


@fieldwise_init
struct InterruptOperation(PendingOperation):
    comptime A = Int
    comptime E = Int
    var interrupts: SharedSlot[Int]

    def poll(mut self, mut context: RunContext) -> Optional[Outcome[Int, Int]]:
        if context.interrupted():
            return Outcome[Int, Int].failure(-1)
        return None

    def request_interrupt(mut self):
        self.interrupts._unsafe_mut_pointer()[] += 1

    def cancelled(self) -> Int:
        return -1

    def driver_lost(self) -> Int:
        return -2


@fieldwise_init
struct CooperativeOperation(PendingOperation):
    comptime A = Int
    comptime E = Int
    var ready: SharedSlot[Atomic[Int64]]

    def poll(mut self, mut context: RunContext) -> Optional[Outcome[Int, Int]]:
        if self.ready.value().load() != 0:
            return Outcome[Int, Int].success(42)
        return None

    def cancelled(self) -> Int:
        return -1

    def driver_lost(self) -> Int:
        return -2


__async def produce(mut ready: SharedSlot[Atomic[Int64]]) raises -> NoneType:
    ready._unsafe_mut_pointer()[].store(1)
    return None


def main() raises:
    var memory = PreparedMemory(16, 1024)
    var wake = _RunWake.prepare(memory)
    var ready_task = create_raising_task(ready_loop(wake))
    assert_equal(ready_task^.wait(), 100000)
    var raced_wake = wake.try_clone()
    var race_task = create_raising_task(registration_race(raced_wake))
    assert_equal(race_task^.wait(), 42)
    _ = raced_wake^
    var parked = create_raising_task(close_registered(wake))
    assert_true(parked^.wait())
    assert_false(wake.request_cancel())
    _ = wake^

    var interrupts = memory.reserve[Int]().initialize(0).share()
    var driver, observer = unsafe_owned_run(
        memory, InterruptOperation(interrupts.try_clone())
    )
    driver._context.value().value().mask_depth = 1
    assert_false(driver.poll())
    driver.request_cancel()
    assert_equal(interrupts.value(), 0)
    driver._context.value().value().mask_depth = 0
    assert_true(driver.poll())
    driver.request_cancel()
    assert_true(driver.poll())
    assert_equal(interrupts.value(), 1)
    var observed_result = observer.poll()
    var result = observed_result.take()
    assert_true(result.is_failure())
    _ = result^
    _ = observer^
    _ = driver^
    _ = interrupts^

    var ready = (
        memory.reserve[Atomic[Int64]]().initialize(Atomic(Int64(0))).share()
    )
    var cooperative, observed = unsafe_owned_run(
        memory, CooperativeOperation(ready.try_clone())
    )
    var producer_owner = ready.try_clone()
    var driving = create_raising_task(drive_run(cooperative))
    var producing = create_raising_task(produce(producer_owner))
    var producer_failed = False
    try:
        _ = producing^.wait()
    except:
        producer_failed = True
    _ = driving^.wait()
    assert_false(producer_failed)
    var completed = observed.poll()
    var value = completed.take()
    assert_equal(value^.take(), 42)
    _ = observed^
    _ = cooperative^
    _ = producer_owner^
    _ = ready^
    assert_equal(memory.usage().active, 0)
    print(
        "ready wake100000; registration race100000; deferred interrupt once;"
        " cooperative native progress: PASS"
    )
