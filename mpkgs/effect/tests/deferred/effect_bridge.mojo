from effect.core.outcome import (
    FailureReason,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from effect.concurrent.deferred import (
    Deferred,
    DeferredErrors,
    DeferredError,
    HasDeferred,
    SharedExit,
    await_shared_effect,
)
from effect.runtime.async_run import start_effect
from effect.memory.storage import PreparedMemory, MemoryError
from effect.core.outcome import (
    Outcome,
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from std.testing import assert_equal


struct Errors(DeferredErrors, FailurePolicy):
    comptime E = Int

    def __init__(out self):
        pass

    @staticmethod
    def cancelled() -> Int:
        return -1

    @staticmethod
    def driver_lost() -> Int:
        return -2

    @staticmethod
    def deferred(error: DeferredError) -> Int:
        return -10 - error.code

    def interruption(self) -> Int:
        return -1

    def refusal(self, var reason: Refusal) -> Int:
        return -100 - reason.code

    def provider_failure(self, reason: ProviderFailure) -> Int:
        return -200

    def defect(self, var reason: Defect) -> Int:
        return -300

    def finalization(self, var reason: Finalization[Int]) -> Int:
        return -400


struct Env(HasDeferred):
    comptime Value = Int
    comptime Failure = Int
    var backing: PreparedMemory
    var listeners: PreparedMemory
    var completion: Deferred[Int, Int]

    def __init__(
        out self, var completion: Deferred[Int, Int], listeners: Int = 1
    ) raises MemoryError:
        self.backing = PreparedMemory(16, 1024)
        self.listeners = PreparedMemory(listeners, 512)
        self.completion = completion^

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.backing

    def deferred(ref self) -> ref[self] Deferred[Int, Int]:
        return self.completion

    def deferred_listeners(ref self) -> ref[self] PreparedMemory:
        return self.listeners


def on_memory(error: MemoryError) -> Int:
    return -100 - error.code


def number(input: Int) -> Int:
    return input


def inspect(var result: Outcome[SharedExit[Int, Int], Int]) -> Int:
    try:
        var shared = result^.take()
        return shared.visit(number, observed_reason)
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
    var memory = PreparedMemory(1, 512)
    var construction = PreparedMemory(8, 512)
    var deferred = Deferred[Int, Int].prepare(memory)
    var recipe = await_shared_effect[Env, Errors, on_memory](construction)
    var env = Env(deferred.try_clone())
    assert_equal(env.listeners.usage().active, 0)
    var admitted = start_effect(Errors(), recipe^, env^)
    var (driver, observer) = admitted^.take()
    assert_equal(driver.poll(), False)
    _ = deferred.publish_expected_outcome(Outcome[Int, Int].failure(57))
    assert_equal(driver.poll(), True)
    var delivered = observer.poll()
    assert_equal(inspect(delivered.take()), 57)

    var refused_recipe = await_shared_effect[Env, Errors, on_memory](
        construction
    )
    var refused_env = Env(deferred.try_clone(), 0)
    var refused = refused_recipe.run(refused_env, Errors())
    assert_equal(inspect(refused^), -100 - MemoryError.NoSlot)
    print(
        "Deferred Effect: cold service selection, genuine pending, stored"
        " failure as shared data, listener refusal"
    )
