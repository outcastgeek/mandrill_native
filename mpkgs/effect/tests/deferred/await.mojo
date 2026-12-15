from effect.concurrent.deferred import Deferred, DeferredWait
from effect.memory.storage import PreparedMemory
from effect.core.outcome import Outcome
from std.builtin._coroutine import AnyCoroutine, _suspend_async
from std.runtime._asyncrt import create_raising_task
from std.testing import assert_equal
from std.time import monotonic, sleep


__async def observe(mut waiter: DeferredWait[Int, Int]) raises -> Bool:
    return __await waiter


__async def register_after_publish(
    mut waiter: DeferredWait[Int, Int],
    deferred: Deferred[Int, Int],
) raises -> Bool:
    @inline(.always)
    def register(handle: AnyCoroutine) {mut waiter, deferred}:
        _ = deferred.publish_expected_outcome(Outcome[Int, Int].success(17))
        waiter._register(handle)

    _suspend_async(register)
    return True


def wait_for_registration(waiter: DeferredWait[Int, Int]) -> Bool:
    var state = waiter._unsafe_state._unsafe_mut_pointer()
    var record = waiter._unsafe_record._unsafe_mut_pointer()
    var deadline = monotonic() + 5_000_000_000
    while monotonic() < deadline:
        state[].acquire()
        var registered = Bool(record[].handle)
        state[].release()
        if registered:
            return True
        sleep(0.000001)
    return False


def main() raises:
    var memory = PreparedMemory(8, 512)
    var deferred = Deferred[Int, Int].prepare(memory)
    var waiter = deferred.wait(memory)
    var task = create_raising_task(observe(waiter))
    var registered = wait_for_registration(waiter)
    _ = deferred.publish_expected_outcome(Outcome[Int, Int].success(42))
    var opened = task^.wait()
    assert_equal(registered, True)
    assert_equal(opened, True)

    var pending = Deferred[Int, Int].prepare(memory)
    var cancelled_wait = pending.wait(memory)
    var cancellation = cancelled_wait.cancellation()
    var cancelled_task = create_raising_task(observe(cancelled_wait))
    var cancel_registered = wait_for_registration(cancelled_wait)
    cancellation.cancel()
    var cancelled_ready = cancelled_task^.wait()
    assert_equal(cancel_registered, True)
    assert_equal(cancelled_ready, False)
    var still_pending = pending.try_share()
    assert_equal(Bool(still_pending), False)
    _ = pending.publish_expected_outcome(Outcome[Int, Int].success(9))

    var raced = Deferred[Int, Int].prepare(memory)
    var raced_wait = raced.wait(memory)
    var raced_task = create_raising_task(
        register_after_publish(raced_wait, raced)
    )
    assert_equal(raced_task^.wait(), True)
    print(
        "Deferred: native suspension, independent cancellation,"
        " publication-registration race"
    )
