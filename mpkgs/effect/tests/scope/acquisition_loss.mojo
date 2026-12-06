"""A native acquire finishing during driver loss transfers T into scope custody."""
from acquisition import Events, Env, Control, Release, release, refusal
from policy import Policy
from effect.core.computation import Effect
from effect.scope.acquisition import acquire_effect
from effect.scope.shared import SharedScope, ScopeCloseStatus
from effect.runtime.async_run import start_effect
from effect.runtime.native_future import (
    FutureFactory,
    FutureContext,
    FutureCancellation,
)
from effect.memory.storage import PreparedMemory, MemoryError
from std.builtin._coroutine import Coroutine
from std.atomic import Atomic
from std.testing import assert_equal
from std.time import sleep


__async def acquire_late(
    control: Control, mut cancellation: FutureCancellation
) -> Int:
    control._unsafe_mut_pointer()[].started.store(1)
    _ = __await cancellation
    control._unsafe_mut_pointer()[].acquired.store(1)
    return 42


@fieldwise_init
struct NativeAcquire(FutureFactory):
    comptime Value = Int
    comptime Environment = Env
    var control: Control

    def make(
        ref self, ref environment: Env, mut context: FutureContext
    ) raises MemoryError -> Coroutine[
        Int, origin_of(self, environment, context)._mlir_origin
    ]:
        return acquire_late(self.control, context.cancellation)


def main() raises:
    var memory = PreparedMemory(32, 8192)
    var construction = PreparedMemory(12, 8192)
    var control = (
        memory.reserve[Events]()
        .initialize(
            Events(
                Atomic[Int64](0),
                Atomic[Int64](0),
                Atomic[Int64](0),
                Atomic[Int64](0),
                Atomic[Int64](0),
                Atomic[Int64](1),
            )
        )
        .share()
    )
    var scope = SharedScope[Int].prepare(memory, 1)
    var env = Env(memory.try_clone(), scope.try_clone())
    var inner = Effect[Int, Int, Env].from_future[NativeAcquire, refusal](
        NativeAcquire(control.try_clone()), construction
    )
    var recipe = acquire_effect[Control, Int, Env, Release, release, refusal](
        inner^, control.try_clone(), construction
    )
    var driver, observer = start_effect(
        Policy(), recipe^, env^, wake=True
    ).take()
    _ = driver.poll()
    for _ in range(10000):
        if control.value().started.load() == 1:
            break
        sleep(0.0001)
    assert_equal(control.value().started.load(), Int64(1))
    # Loss joins the coroutine, which returns successful T after cancellation.
    _ = driver^
    assert_equal(control.value().acquired.load(), Int64(1))
    assert_equal(control.value().release_started.load(), Int64(0))
    from effect.runtime.poll import RunContext

    var context = RunContext()
    assert_equal(
        scope.poll_close(context).value().kind, ScopeCloseStatus.Failed
    )
    assert_equal(control.value().release_started.load(), Int64(1))
    assert_equal(control.value().released.load(), Int64(1))
    var report = scope._unsafe_take_report()
    _ = report^
    _ = observer^
    _ = scope^
    _ = control^
    assert_equal(memory.usage().active, 0)
    assert_equal(construction.usage().active, 0)
