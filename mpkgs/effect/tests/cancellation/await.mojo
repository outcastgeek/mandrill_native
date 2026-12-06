from effect.runtime.cancellation import (
    Cancellation,
    CancellationWait,
    OwnedCancellationWait,
    PreparedCancellationPool,
)
from effect.memory.storage import PreparedMemory, MemoryPlan, MemoryError
from std.builtin._coroutine import AnyCoroutine, _suspend_async
from std.runtime._asyncrt import create_raising_task
from std.utils.lock import BlockingScopedLock
from std.testing import assert_true, assert_false, assert_equal
from std.time import monotonic, sleep


__async def observe(
    mut waiter: OwnedCancellationWait, sibling: Cancellation
) raises -> Bool:
    __await waiter
    return sibling.is_requested()


__async def observe_borrowed[
    origin: Origin
](mut waiter: CancellationWait[origin]) raises -> Bool:
    __await waiter
    return waiter.is_ready()


def registered(waiter: OwnedCancellationWait) -> Bool:
    var state = waiter._token._unsafe_state._unsafe_mut_pointer()
    var record = waiter._record.value()._unsafe_mut_pointer()
    var deadline = monotonic() + 5_000_000_000
    while monotonic() < deadline:
        var waiting: Bool
        with BlockingScopedLock(state[].gate):
            waiting = Bool(record[].handle)
        if waiting:
            return True
        sleep(0.000001)
    _ = waiter
    return False


__async def request_during_register(
    mut waiter: OwnedCancellationWait, source: Cancellation
) raises -> Bool:
    @inline(.always)
    def register(handle: AnyCoroutine) {mut waiter, source}:
        _ = source.request()
        waiter._register(handle)

    _suspend_async(register)
    return waiter.is_ready()


def main() raises:
    var memory = PreparedMemory(24, 2048)
    var root = Cancellation.prepare(memory)
    var child = root.try_child(memory)
    var sibling = root.try_child(memory)
    var wait = child.reserve_wait_owned()
    var task = create_raising_task(observe(wait, sibling))
    var parked = registered(wait)
    var before = memory.usage().attempts
    _ = root.request()
    var all_published = task^.wait()
    assert_true(parked)
    assert_true(all_published)
    assert_equal(memory.usage().attempts, before)
    _ = wait^
    _ = sibling^
    _ = child^
    _ = root^
    assert_equal(memory.usage().active, 0)

    var raced = Cancellation.prepare(memory)
    var raced_wait = raced.reserve_wait_owned()
    var raced_task = create_raising_task(
        request_during_register(raced_wait, raced)
    )
    assert_true(raced_task^.wait())
    _ = raced_wait^
    _ = raced^
    assert_equal(memory.usage().active, 0)

    var plan = MemoryPlan(32768)
    var pool = PreparedCancellationPool.prepare(plan, 1, 1)
    var source = pool.reserve()
    var owned = source.reserve_prepared_wait_owned()
    var selected_refused = False
    try:
        _ = source.try_cancelled()
    except error:
        assert_equal(error.code, MemoryError.NoSlot)
        selected_refused = True
    assert_true(selected_refused)
    var fallback = source.cancelled(memory)
    assert_false(fallback.is_ready())
    var borrowed_task = create_raising_task(observe_borrowed(fallback))
    _ = source.request()
    assert_true(borrowed_task^.wait())
    assert_true(fallback.is_ready())
    _ = fallback^
    _ = owned^
    _ = source^
    assert_equal(memory.usage().active, 0)
    assert_equal(pool.usage().active, 0)
    print(
        "Cancellation native: actual suspension, every descendant flag before"
        " wake, register/request race and explicit ordinary observer fallback"
        " passed"
    )
