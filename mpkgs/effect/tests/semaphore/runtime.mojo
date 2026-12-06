from effect.concurrent.semaphore import (
    PreparedSemaphore,
    PositiveWeight,
    SemaphoreError,
)
from effect.memory.storage import PreparedMemory
from effect.runtime.poll import RunContext
from std.testing import assert_equal, assert_true


def main() raises:
    var memory = PreparedMemory(1, 512)
    var waiters = PreparedMemory(2, 512)
    var semaphore = PreparedSemaphore(memory, PositiveWeight(3), 3)
    assert_equal(semaphore.available_now(), 3)
    var first_ready = semaphore.try_acquire_now(PositiveWeight(2))
    var first = first_ready.take()
    assert_equal(semaphore.available_now(), 1)
    assert_true(not semaphore.try_acquire_now(PositiveWeight(2)))
    var large = semaphore.acquire(PositiveWeight(3), waiters)
    var small = semaphore.acquire(PositiveWeight(1), waiters)
    assert_true(not semaphore.try_acquire_now(PositiveWeight(1)))
    var context = RunContext()
    assert_true(not small.poll(context))
    assert_true(first.release_now())
    assert_true(not first.release_now())
    assert_equal(semaphore.available_now(), 3)
    var large_ready = large.poll(context)
    var large_result = large_ready.take()
    var large_permit = large_result^.take()
    assert_equal(semaphore.available_now(), 0)
    assert_true(not small.poll(context))
    assert_true(large_permit.release_now())
    var small_ready = small.poll(context)
    var small_result = small_ready.take()
    var small_permit = small_result^.take()
    assert_equal(semaphore.available_now(), 2)
    assert_true(small_permit.release_now())
    assert_equal(semaphore.available_now(), 3)
    assert_equal(waiters.usage().active, 0)
    print("weighted FIFO saturation, release, and retry passed")
