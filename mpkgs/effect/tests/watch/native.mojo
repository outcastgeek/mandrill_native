from std.runtime._asyncrt import create_raising_task
from std.time import sleep
from std.testing import assert_equal, assert_true, assert_false
from effect.concurrent.watch import (
    prepared_watch,
    WatchError,
    WatchSender,
    WatchReceiver,
)
from effect.memory.storage import PreparedMemory
from effect.runtime.async_run import unsafe_owned_run, observe_run
from effect.runtime.poll import RunContext


def endpoints(
    control: PreparedMemory, listeners: PreparedMemory, versions: PreparedMemory
) raises -> Tuple[WatchSender[Int], WatchReceiver[Int]]:
    var prepared = prepared_watch(control, listeners, versions, 1)
    try:
        return prepared^.take()
    except error:
        raise Error("unexpected watch refusal")


def exercise(cancelled: Bool) raises:
    var control = PreparedMemory(1, 1024)
    var listeners = PreparedMemory(1, 128)
    var versions = PreparedMemory(2, 128)
    var frames = PreparedMemory(3, 1024)
    var sender, receiver = endpoints(control, listeners, versions)
    # The lexical receiver remains live through driver settlement and await.
    var driver, observer = unsafe_owned_run(frames, receiver.changed())
    assert_false(driver.poll())
    var task = create_raising_task(observe_run(observer))
    var cell = observer._completion._unsafe_mut_pointer()
    var registered = False
    while not registered:
        cell[].acquire()
        registered = Bool(cell[].waiter)
        cell[].release()
        if not registered:
            sleep(0.0001)
    var publication = sender.publish_retained(2)
    var published = publication.is_success()
    if cancelled or not published:
        driver.request_cancel()
    var completed = driver.poll()
    _ = driver^
    var result = task^.wait()
    assert_true(published)
    assert_true(completed)
    var outcome = result.take()
    if cancelled:
        assert_true(outcome.is_failure())
        var failed = False
        try:
            _ = outcome^.take()
        except error:
            assert_equal(error.code, WatchError.Interrupted)
            failed = True
        assert_true(failed)
        var context = RunContext()
        var still_unseen = receiver.poll_changed(context)
        var later = still_unseen.take()
        _ = later^.take()
    else:
        _ = outcome^.take()
    var latest = receiver.borrow_and_update()
    var view = latest.take()
    assert_equal(view.value(), 2)
    assert_equal(listeners.usage().active, 1)
    assert_equal(frames.usage().active, 0)
    _ = receiver
    _ = sender


def main() raises:
    exercise(False)
    exercise(True)
    print(
        "admitted lexical watch change -> linear native await; cancellation"
        " preserves unseen version and receiver: PASS"
    )
