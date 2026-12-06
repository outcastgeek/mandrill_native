"""Grant a physically queued permit across a real Mojo worker boundary."""

from std.atomic import Atomic
from std.runtime._asyncrt import create_raising_task
from std.testing import assert_equal, assert_true
from std.time import monotonic, sleep

from effect.memory.storage import PreparedMemory, SharedSlot
from effect.runtime.poll import RunContext
from effect.concurrent.semaphore import PositiveWeight, PreparedSemaphore


struct Signals(Movable):
    var queued: Atomic[Int64]

    def __init__(out self):
        self.queued = Atomic(Int64(0))


__async def acquire_on_worker(
    semaphore: PreparedSemaphore,
    memory: PreparedMemory,
    signals: SharedSlot[Signals],
    weight: PositiveWeight,
) raises -> Bool:
    var waiting = semaphore.acquire(weight, memory)
    var context = RunContext()
    var ready = waiting.poll(context)
    if ready:
        return False
    signals._unsafe_mut_pointer()[].queued.store(1)
    var deadline = monotonic() + 5_000_000_000
    while not ready and monotonic() < deadline:
        sleep(0.000001)
        ready = waiting.poll(context)
    if not ready:
        return False
    var outcome = ready.take()
    var permit = outcome^.take()
    return permit.release_now()


def main() raises:
    var memory = PreparedMemory(3, 1024)
    var signals = memory.reserve[Signals]().initialize(Signals()).share()
    var weight = PositiveWeight(1)
    var semaphore = PreparedSemaphore(memory, weight, 1)
    var initial = semaphore.try_acquire_now(weight)
    if not initial:
        raise Error("initial permit unavailable")
    var permit = initial.take()
    var task = create_raising_task(
        acquire_on_worker(semaphore, memory, signals, weight)
    )
    var deadline = monotonic() + 5_000_000_000
    while signals.value().queued.load() == 0 and monotonic() < deadline:
        sleep(0.000001)
    var worker_queued = signals.value().queued.load() == 1
    var while_held = semaphore.available_now()
    var occupied = memory.usage().active
    var released = False
    try:
        released = permit.release_now()
    except:
        pass
    _ = permit^
    var worker_returned = task^.wait()
    assert_true(worker_queued)
    assert_equal(while_held, 0)
    assert_equal(occupied, 3)
    assert_true(released)
    assert_true(worker_returned)
    assert_equal(semaphore.available_now(), 1)
    assert_equal(memory.usage().active, 2)
    _ = semaphore^
    _ = signals^
    assert_equal(memory.usage().active, 0)
    print(
        "semaphore: queued worker receives and returns the host's permit"
        " exactly once"
    )
