from effect.concurrent.semaphore import (
    PreparedSemaphore,
    PreparedSemaphorePermit,
    PositiveWeight,
    SemaphoreError,
)
from effect.memory.storage import PreparedMemory, MemoryError
from effect.runtime.poll import RunContext
from std.testing import assert_equal, assert_true


def drop_permit(semaphore: PreparedSemaphore) raises SemaphoreError:
    var ready = semaphore.try_acquire_now(PositiveWeight(2))
    var permit = ready.take()
    _ = permit^


def drop_granted(
    semaphore: PreparedSemaphore, waiters: PreparedMemory
) raises SemaphoreError:
    var acquisition = semaphore.acquire(PositiveWeight(2), waiters)
    _ = acquisition^


def drop_queued(
    semaphore: PreparedSemaphore, waiters: PreparedMemory
) raises SemaphoreError:
    var acquisition = semaphore.acquire(PositiveWeight(2), waiters)
    _ = acquisition^


def escaped_permit() raises -> PreparedSemaphorePermit:
    var storage = PreparedMemory(1, 512)
    var semaphore = PreparedSemaphore(storage, PositiveWeight(1), 1)
    var ready = semaphore.try_acquire_now(PositiveWeight(1))
    return ready.take()


def main() raises:
    var state_memory = PreparedMemory(1, 512)
    var waiters = PreparedMemory(1, 512)
    var semaphore = PreparedSemaphore(state_memory, PositiveWeight(2), 2)
    drop_permit(semaphore)
    assert_equal(semaphore.available_now(), 2)
    drop_granted(semaphore, waiters)
    assert_equal(semaphore.available_now(), 2)
    var held_ready = semaphore.try_acquire_now(PositiveWeight(2))
    var held = held_ready.take()
    drop_queued(semaphore, waiters)
    assert_equal(waiters.usage().active, 0)

    var cancelled = semaphore.acquire(PositiveWeight(2), waiters)
    var refusal_code = 0
    var memory_code = 0
    try:
        _ = semaphore.acquire(PositiveWeight(1), waiters)
    except error:
        refusal_code = error.code
        if case .some(reason) = error.memory:
            memory_code = reason.code
    assert_equal(refusal_code, SemaphoreError.memory_refused)
    assert_equal(memory_code, MemoryError.NoSlot)
    assert_equal(semaphore.available_now(), 0)
    var cancellation = RunContext()
    cancelled.request_interrupt()
    var cancelled_ready = cancelled.poll(cancellation)
    assert_true(Bool(cancelled_ready))
    var cancelled_outcome = cancelled_ready.take()
    try:
        _ = cancelled_outcome^.take()
    except error:
        assert_equal(error.code, SemaphoreError.interrupted)
    assert_true(not cancelled.poll(cancellation))
    assert_equal(waiters.usage().active, 0)
    assert_equal(cancellation.interrupted(), False)
    assert_true(held.release_now())
    assert_equal(semaphore.available_now(), 2)

    var empty = PreparedSemaphore(
        state_memory_for_close(), PositiveWeight(2), 0
    )
    var closing = empty.acquire(PositiveWeight(1), waiters)
    assert_true(empty.close_now())
    assert_true(not empty.close_now())
    var context = RunContext()
    var closed_ready = closing.poll(context)
    var closed_outcome = closed_ready.take()
    try:
        _ = closed_outcome^.take()
    except error:
        assert_equal(error.code, SemaphoreError.closed)
    assert_equal(waiters.usage().active, 0)

    var error_code = 0
    try:
        _ = PositiveWeight(0)
    except error:
        error_code = error.code
    assert_equal(error_code, SemaphoreError.invalid_weight)
    error_code = 0
    try:
        _ = semaphore.try_acquire_now(PositiveWeight(3))
    except error:
        error_code = error.code
    assert_equal(error_code, SemaphoreError.exceeds_capacity)
    error_code = 0
    try:
        semaphore.add_permits_now(PositiveWeight(1))
    except error:
        error_code = error.code
    assert_equal(error_code, SemaphoreError.capacity_exceeded)
    var retained = escaped_permit()
    assert_true(retained.release_now())
    assert_true(not retained.release_now())
    var final_owner = escaped_permit()
    _ = final_owner^
    var shared = semaphore.try_clone()
    assert_equal(shared.available_now(), 2)
    var startup = PreparedMemory(0, 512)
    error_code = 0
    try:
        _ = PreparedSemaphore(startup, PositiveWeight(1), 1)
    except error:
        error_code = error.code
    assert_equal(error_code, SemaphoreError.memory_refused)
    var initially_empty = PreparedSemaphore(
        state_memory_for_close(), PositiveWeight(2), 0
    )
    initially_empty.add_permits_now(PositiveWeight(2))
    assert_equal(initially_empty.available_now(), 2)
    print(
        "permit/drop refund, bounded waiter refusal, cancellation, close,"
        " checked weights passed"
    )


def state_memory_for_close() raises -> PreparedMemory:
    return PreparedMemory(1, 512)
