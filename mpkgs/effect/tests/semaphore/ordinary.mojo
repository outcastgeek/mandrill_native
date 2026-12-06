"""Ordinary cold Effects and provisioned instance/permit lifetime."""
from effect.concurrent.semaphore import (
    Semaphore,
    SemaphoreMemory,
    SemaphoreError,
    PositiveWeight,
)
from effect.memory import (
    PreparedMemory,
    MemoryPlan,
    Partition,
    RegionKey,
    HasMemory,
    MemoryError,
)
from effect.core.outcome import (
    FailurePolicy,
    Defect,
    Refusal,
    ProviderFailure,
    Finalization,
    PrimaryOutcome,
)
from effect.runtime.async_run import start_effect
from effect.runtime.poll import RunContext
from effect.scope.shared import SharedScope
from std.testing import assert_equal, assert_true


@fieldwise_init
struct Env(HasMemory):
    var work: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.work


struct Errors(FailurePolicy):
    comptime E = SemaphoreError

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> Self.E:
        return Self.E(Self.E.memory_refused, MemoryError(reason.code))

    def interruption(self) -> Self.E:
        return Self.E(Self.E.interrupted, None)

    def defect(self, var reason: Defect) -> Self.E:
        return Self.E(Self.E.driver_lost, None)

    def provider_failure(self, reason: ProviderFailure) -> Self.E:
        return Self.E(Self.E.driver_lost, None)

    def finalization(self, var reason: Finalization[Self.E]) -> Self.E:
        return Self.E(Self.E.accounting_violation, None)


struct Instances:
    pass


def main() raises:
    var work = PreparedMemory(64, 4096)
    var construction = PreparedMemory(48, 2048)
    var env = Env(work.try_clone())
    var one = PositiveWeight(1)
    var two = PositiveWeight(2)
    var make = Semaphore.make[Env](two, 1, construction)
    assert_equal(work.usage().active, 0)
    var first = make.run(env, Errors()).take()
    var second = make.run(env, Errors()).take()
    assert_equal(
        first.available[Env](construction).run(env, Errors()).take(), 1
    )
    _ = first.add_permits[Env](one, construction).run(env, Errors()).take()
    assert_equal(second.available_now(), 1)
    var available = (
        first.try_acquire[Env](two, construction).run(env, Errors()).take()
    )
    var permit = available.take()
    var queued = first.acquire[Env](one, construction)
    var driver, observer = start_effect(
        Errors(), queued^, Env(work.try_clone())
    ).take()
    assert_true(not driver.poll())
    _ = permit^
    assert_true(driver.poll())
    var ready = observer.poll()
    var granted = ready.take().take()
    assert_equal(first.available_now(), 1)
    _ = granted^
    assert_equal(first.available_now(), 2)
    assert_true(first.close[Env](construction).run(env, Errors()).take())
    assert_true(not first.close[Env](construction).run(env, Errors()).take())
    _ = driver^
    _ = observer^
    _ = first^
    _ = second^
    assert_equal(work.usage().active, 0)

    var scoped = Semaphore.full(work, two)
    var scope = SharedScope[SemaphoreError].prepare(work, 1)
    var acquisition = scoped.acquire_scoped[Env](scope, two, construction)
    var view = acquisition.run(env, Errors()).take()
    assert_true(view.is_open())
    assert_equal(scoped.available_now(), 0)
    _ = scope._unsafe_begin_close(PrimaryOutcome[SemaphoreError].succeeded())
    var context = RunContext()
    assert_true(Bool(scope.poll_close(context)))
    assert_true(not view.is_open())
    assert_equal(scoped.available_now(), 2)
    _ = view^
    _ = acquisition^
    _ = scope^
    _ = scoped^
    assert_equal(work.usage().active, 0)

    var plan = MemoryPlan(16384)
    var states = plan.partition(Partition[Instances](1, 256))
    var backing = PreparedMemory(1, 8192)
    var inventory = SemaphoreMemory.prepare(
        states^, backing, two, 2, construction
    )
    var retained = inventory.try_clone()
    _ = plan^.seal()
    var selected = Semaphore.new_with_memory(2, inventory)
    var issued_ready = selected.try_acquire_now(two)
    var issued = issued_ready.take()
    _ = selected^
    var exhausted = False
    try:
        _ = Semaphore.new_with_memory(0, retained)
    except error:
        exhausted = error.code == SemaphoreError.memory_refused
    assert_true(exhausted)
    _ = issued^
    var fresh = Semaphore.new_with_memory(0, retained)
    assert_equal(fresh.available_now(), 0)
    _ = fresh^
    _ = inventory^
    _ = retained^
    assert_equal(backing.usage().active, 0)
    print(
        "semaphore: reusable ordinary Effects, scoped refund and fresh"
        " provisioned instances passed"
    )
