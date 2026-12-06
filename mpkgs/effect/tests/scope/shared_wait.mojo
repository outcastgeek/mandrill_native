"""Native close observers wait for the one protected canonical drain."""
from shared import ReleaseCapture, ReleaseOp, pending_release
from effect.scope.shared import (
    SharedScope,
    ScopeClosedWait,
    ScopeCloseStatus,
    await_closed,
    close_scope,
    close_scope_execution_layout,
)
from effect.core.computation import HasMemory
from effect.core.outcome import PrimaryOutcome, FailureReason, Refusal
from effect.memory.storage import PreparedMemory, MemoryError, SharedSlot
from effect.runtime.poll import RunContext
from effect.runtime.async_run import start_effect
from policy import Policy
from std.atomic import Atomic
from std.runtime._asyncrt import create_raising_task
from std.time import sleep
from std.testing import assert_equal


@fieldwise_init
struct Env(HasMemory):
    var backing: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.backing


def refusal(error: MemoryError) -> Int:
    return -error.code


__async def observe(
    mut waiter: ScopeClosedWait[Int], count: SharedSlot[Atomic[Int64]]
) raises -> Int:
    count._unsafe_mut_pointer()[].store(1)
    var status = __await waiter
    count._unsafe_mut_pointer()[].store(2)
    return status.kind


def main() raises:
    var memory = PreparedMemory(48, 8192)
    var recipes = PreparedMemory(16, 8192)
    var ready = (
        memory.reserve[Atomic[Int64]]().initialize(Atomic[Int64](0)).share()
    )
    var count = (
        memory.reserve[Atomic[Int64]]().initialize(Atomic[Int64](0)).share()
    )
    var release_count = (
        memory.reserve[Atomic[Int64]]().initialize(Atomic[Int64](0)).share()
    )
    var scope = SharedScope[Int].prepare(memory, 2)
    var refused_layout = close_scope_execution_layout[Int, Env]()
    var refused_waiters = PreparedMemory(
        0, refused_layout.size(), alignment=max(64, refused_layout.alignment())
    )
    var refused = False
    try:
        var unavailable = scope.close_operation(refused_waiters)
        _ = unavailable^
    except error:
        refused = error.code == MemoryError.NoSlot
    assert_equal(refused, True)
    assert_equal(scope.is_open(), True)
    var context = RunContext()
    var registration = scope.register_release[
        ReleaseCapture, ReleaseOp, pending_release
    ](memory, ReleaseCapture(ready.try_clone(), release_count.try_clone()))
    _ = registration.poll(context)
    _ = registration^
    var nested_scope = scope.try_clone()
    var nested_memory = memory.try_clone()
    var nested_count = release_count.try_clone()

    def reenter(
        primary: PrimaryOutcome[Int],
    ) raises FailureReason[Int] {
        var nested_scope^, var nested_memory^, var nested_count^
    }:
        try:
            var nested = nested_scope.close_operation(nested_memory)
            var context = RunContext()
            var observed = nested.poll(context)
            _ = nested^
            if not observed:
                _ = nested_count._unsafe_mut_pointer()[].fetch_add(100)
        except error:
            raise FailureReason[Int].refused(
                Refusal(error.requested, error.available, 0, error.code)
            )

    try:
        scope.add_finalizer(memory, reenter^)
    except:
        raise Error("reentrant observer admission failed")
    var before = memory.usage().active
    var abandoned_wait = scope.closed_wait(memory)
    _ = abandoned_wait^
    assert_equal(memory.usage().active, before)
    assert_equal(scope.is_open(), True)
    var waiter = scope.closed_wait(memory)
    # A second owning observer follows the Effect driver/wake path.
    var observing = scope.closed_effect[Env, refusal](recipes)
    var observer_driver, observer = start_effect(
        Policy(), observing^, Env(memory.try_clone()), wake=True
    ).take()
    _ = observer_driver.poll()
    var closing = scope.close[Env, refusal](recipes)
    var close_driver, acknowledgement = start_effect(
        Policy(), closing^, Env(memory.try_clone()), wake=True
    ).take()
    var task = create_raising_task(observe(waiter, count))
    for _ in range(10000):
        if count.value().load() == 1:
            break
        sleep(0.0001)
    _ = close_driver.poll()
    close_driver.request_cancel()
    _ = close_driver.poll()
    var early_ack = acknowledgement.poll()
    var stayed_pending = (
        count.value().load() == 1 and not scope.closed() and not early_ack
    )
    ready._unsafe_mut_pointer()[].store(1)
    while not close_driver.poll():
        sleep(0.0001)
    var debug_ack = acknowledgement.poll()
    var native_status = task^.wait()
    assert_equal(stayed_pending, True)
    assert_equal(native_status, ScopeCloseStatus.Failed)
    assert_equal(count.value().load(), Int64(2))
    assert_equal(observer_driver.poll(), True)
    var observed = observer.poll()
    assert_equal(observed.take().take().kind, ScopeCloseStatus.Failed)
    var closed = debug_ack^
    assert_equal(closed.take().take().kind, ScopeCloseStatus.Failed)
    assert_equal(release_count.value().load(), Int64(111))
    var report = scope._unsafe_take_report()
    assert_equal(report.value().cleanups.count(), 1)
    _ = report^
    _ = observed^
    _ = closed^
    _ = observer_driver^
    _ = observer^
    _ = close_driver^
    _ = acknowledgement^
    _ = waiter^
    _ = scope^
    _ = ready^
    _ = count^
    _ = release_count^
    assert_equal(memory.usage().active, 0)
    assert_equal(recipes.usage().active, 0)
