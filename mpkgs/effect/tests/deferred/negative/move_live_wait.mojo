from effect.concurrent.deferred import Deferred, DeferredWait
from effect.memory.storage import PreparedMemory
from std.builtin._coroutine import _coro_resume_fn


__async def observe(mut waiter: DeferredWait[Int, Int]):
    _ = __await waiter


def main() raises:
    var memory = PreparedMemory(2, 512)
    var deferred = Deferred[Int, Int].prepare(memory)
    var waiter = deferred.wait(memory)
    var control = waiter.cancellation()
    var coroutine = observe(waiter)
    coroutine._set_noop_callback()
    _coro_resume_fn(coroutine._handle)
    # Invalid expression; replace waiter^ with control^ for the valid neighbor.
    var moved = waiter^
    moved.cancel()
    # expected-error: use of uninitialized value 'waiter'
    coroutine^._unsafe_force_deinit()
