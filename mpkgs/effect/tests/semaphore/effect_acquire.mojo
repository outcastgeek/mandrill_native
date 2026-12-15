from std.testing import assert_equal, assert_false, assert_true

from effect.runtime.async_run import start_effect
from effect.memory.storage import MemoryError, PreparedMemory
from effect.core.outcome import (
    Defect,
    FailurePolicy,
    Finalization,
    ProviderFailure,
    Refusal,
)
from effect.concurrent.semaphore import (
    HasSemaphore,
    PositiveWeight,
    PreparedSemaphore,
    SemaphoreError,
    acquire_permit,
)


@fieldwise_init
struct Environment(HasSemaphore):
    var work: PreparedMemory
    var waiters: PreparedMemory
    var selected: PreparedSemaphore

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.work

    def semaphore(ref self) -> ref[self] PreparedSemaphore:
        return self.selected

    def semaphore_waiters(ref self) -> ref[self] PreparedMemory:
        return self.waiters


struct Errors(FailurePolicy):
    comptime E = SemaphoreError

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> SemaphoreError:
        return SemaphoreError(100 + reason.code, None)

    def interruption(self) -> SemaphoreError:
        return SemaphoreError(201, None)

    def defect(self, var reason: Defect) -> SemaphoreError:
        return SemaphoreError(202, None)

    def provider_failure(self, reason: ProviderFailure) -> SemaphoreError:
        return SemaphoreError(203, None)

    def finalization(
        self, var reason: Finalization[SemaphoreError]
    ) -> SemaphoreError:
        return SemaphoreError(204, None)


def main() raises:
    var work = PreparedMemory(12, 1024)
    var slots = PreparedMemory(1, 512)
    var flags = PreparedMemory(1, 256)
    var construction = PreparedMemory(3, 512)
    var weight = PositiveWeight(1)
    var semaphore = PreparedSemaphore(flags, weight, 1)
    var recipe = acquire_permit[Environment](weight, construction)
    var held = semaphore.try_acquire_now(weight)
    assert_true(Bool(held))
    var initial = held.take()

    var no_waiters = Environment(
        work.try_clone(), PreparedMemory(0, 512), semaphore.try_clone()
    )
    var refusal = 0
    try:
        _ = recipe.run(no_waiters, Errors()).take()
    except error:
        refusal = error.code
    assert_equal(refusal, 100 + MemoryError.NoSlot)

    var grant = recipe.try_clone_recipe(construction)
    var environment = Environment(
        work.try_clone(), slots.try_clone(), semaphore.try_clone()
    )
    var driver, observer = start_effect(Errors(), grant^, environment^).take()
    assert_false(driver.poll())
    assert_equal(slots.usage().active, 1)
    assert_true(initial.release_now())
    assert_true(driver.poll())
    var result = observer.poll()
    var permit = result.take().take()
    assert_equal(semaphore.available_now(), 0)
    assert_equal(slots.usage().active, 0)
    assert_true(permit.release_now())
    assert_equal(semaphore.available_now(), 1)
    _ = driver^
    _ = observer^

    var block = semaphore.try_acquire_now(weight)
    var blocked = Environment(
        work.try_clone(), slots.try_clone(), semaphore.try_clone()
    )
    var cursor, observed = start_effect(Errors(), recipe^, blocked^).take()
    assert_false(cursor.poll())
    cursor.request_cancel()
    assert_true(cursor.poll())
    var stopped = observed.poll()
    var interrupted = 0
    try:
        _ = stopped.take().take()
    except error:
        interrupted = error.code
    assert_equal(interrupted, 201)
    assert_equal(slots.usage().active, 0)
    _ = block^
    assert_equal(semaphore.available_now(), 1)
    print(
        "semaphore Effect: physical refusal, pending grant, interruption and"
        " exact permit refund"
    )
