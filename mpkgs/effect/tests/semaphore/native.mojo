"""Native FIFO wake, closed wait and preparation lifetime using the same engine."""
from effect.concurrent.semaphore import (
    PreparedSemaphore,
    PreparedSemaphoreAcquire,
    PreparedSemaphorePermit,
    PositiveWeight,
    SemaphoreError,
)
from effect.memory import PreparedMemory
from effect.core.outcome import Outcome
from std.runtime._asyncrt import create_raising_task
from std.utils.lock import BlockingScopedLock
from std.time import monotonic, sleep
from std.testing import assert_equal, assert_true


__async def receive(
    mut acquisition: PreparedSemaphoreAcquire,
) raises -> Optional[Outcome[PreparedSemaphorePermit, SemaphoreError]]:
    return __await acquisition


def registered(acquisition: PreparedSemaphoreAcquire) -> Bool:
    var state = acquisition._unsafe_state.value()._unsafe_mut_pointer()
    var record = Pointer(to=acquisition._unsafe_record.value().value())
    var ready = False
    var deadline = monotonic() + 5_000_000_000
    while not ready and monotonic() < deadline:
        with BlockingScopedLock(state[].gate):
            ready = Bool(record[].native)
        if not ready:
            sleep(0.000001)
    _ = acquisition
    return ready


def main() raises:
    var memory = PreparedMemory(1, 8192)
    var semaphore = PreparedSemaphore.prepare(memory, PositiveWeight(3), 1, 2)
    var held = semaphore.try_acquire_now(PositiveWeight(1))
    var permit = held.take()
    var front = semaphore.acquire(PositiveWeight(3))
    var back = semaphore.acquire(PositiveWeight(1))
    semaphore.add_permits_now(PositiveWeight(2))
    var front_task = create_raising_task(receive(front))
    var front_waiting = registered(front)
    _ = permit^
    var first = front_task^.wait()
    var first_result = first.take()
    var first_permit = first_result^.take()
    var available = semaphore.available_now()
    var back_task = create_raising_task(receive(back))
    var back_waiting = registered(back)
    _ = first_permit^
    var second = back_task^.wait()
    var second_result = second.take()
    var second_permit = second_result^.take()
    assert_true(front_waiting and back_waiting)
    assert_equal(available, 0)
    assert_equal(semaphore.available_now(), 2)
    _ = second_permit^
    assert_equal(semaphore.available_now(), 3)
    _ = front^
    _ = back^
    var all = semaphore.try_acquire_now(PositiveWeight(3))
    var pending = semaphore.acquire(PositiveWeight(1))
    var closed_task = create_raising_task(receive(pending))
    var closure_waiting = registered(pending)
    var first_close = semaphore.close_now()
    var closed = closed_task^.wait()
    assert_true(closure_waiting and first_close)
    var closed_code = 0
    try:
        _ = closed.take().take()
    except error:
        closed_code = error.code
    assert_equal(closed_code, SemaphoreError.closed)
    _ = all^
    assert_equal(semaphore.available_now(), 3)
    _ = pending^
    _ = semaphore^
    assert_equal(memory.usage().active, 0)
    print(
        "semaphore: prepared native FIFO, close wake and backing retirement"
        " passed"
    )
