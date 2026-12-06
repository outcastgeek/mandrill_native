from effect.core.outcome import (
    FailureReason,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from effect.concurrent.deferred import (
    Deferred,
    DeferredWaitOperation,
    DeferredErrors,
    DeferredError,
    SharedExit,
)
from effect.runtime.async_run import owned_run, RunObserver
from effect.memory.storage import PreparedMemory
from effect.core.outcome import Outcome
from std.testing import assert_equal


struct Policy(DeferredErrors):
    comptime E = Int

    @staticmethod
    def cancelled() -> Int:
        return -1

    @staticmethod
    def driver_lost() -> Int:
        return -2

    @staticmethod
    def deferred(error: DeferredError) -> Int:
        return -error.code - 10


def value(input: Int) -> Int:
    return input


def inspect(var result: Outcome[SharedExit[Int, Int], Int]) -> Int:
    try:
        var shared = result^.take()
        return shared.visit(value, observed_reason)
    except error:
        return error


def observed_reason(reason: FailureReason[Int]) -> Int:
    return reason.visit(
        lambda (value: Int) -> Int: value,
        lambda (value: Refusal) -> Int: -100,
        lambda () -> Int: -101,
        lambda (value: ProviderFailure) -> Int: -102,
        lambda (value: Defect) -> Int: -103,
        lambda (value: Finalization[Int]) -> Int: -104,
    )


def main() raises:
    var memory = PreparedMemory(16, 1024)
    var deferred = Deferred[Int, Int].prepare(memory)
    var wait = deferred.wait(memory)
    var (driver, observer) = owned_run(
        memory, DeferredWaitOperation[Int, Int, Policy](wait^, False)
    )
    assert_equal(driver.poll(), False)
    assert_equal(Bool(observer.poll()), False)
    _ = deferred.publish_expected_outcome(Outcome[Int, Int].success(37))
    assert_equal(driver.poll(), True)
    var result = observer.poll()
    assert_equal(inspect(result.take()), 37)
    assert_equal(driver.poll(), True)
    var cancelled = Deferred[Int, Int].prepare(memory)
    var cancelled_wait = cancelled.wait(memory)
    var (cancelled_driver, cancelled_observer) = owned_run(
        memory, DeferredWaitOperation[Int, Int, Policy](cancelled_wait^, False)
    )
    assert_equal(cancelled_driver.poll(), False)
    cancelled_driver.request_cancel()
    assert_equal(cancelled_driver.poll(), True)
    var interruption = cancelled_observer.poll()
    assert_equal(inspect(interruption.take()), -1)
    var unchanged = cancelled.try_share()
    assert_equal(Bool(unchanged), False)
    print(
        "Deferred: admitted poll bridge, shared delivery, cancellation"
        " settlement"
    )
