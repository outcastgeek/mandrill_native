from std.testing import assert_equal, assert_false, assert_true, TestSuite
from effect.concurrent.watch import (
    prepared_watch,
    WatchSender,
    WatchReceiver,
    WatchView,
    WatchError,
)
from effect.memory.storage import PreparedMemory, MemoryError, SlotLease
from effect.runtime.poll import RunContext


def pair(
    control: PreparedMemory,
    listeners: PreparedMemory,
    versions: PreparedMemory,
    initial: Int,
) raises -> Tuple[WatchSender[Int], WatchReceiver[Int]]:
    var prepared = prepared_watch(control, listeners, versions, initial)
    try:
        return prepared^.take()
    except refused:
        raise Error("unexpected watch preparation refusal")


def publish(sender: WatchSender[Int], next: Int) raises:
    var result = sender.publish_retained(next)
    try:
        _ = result^.take()
    except error:
        raise Error("unexpected retained publication refusal")


def expect_closed(mut receiver: WatchReceiver[Int]) raises:
    var context = RunContext()
    var ready = receiver.poll_changed(context)
    assert_true(Bool(ready))
    var outcome = ready.take()
    assert_true(outcome.is_failure())
    var closed = False
    try:
        _ = outcome^.take()
    except error:
        assert_equal(error.code, WatchError.Closed)
        closed = True
    assert_true(closed)


def discard_view[T: Movable & Deinitable](var view: WatchView[T]):
    pass


def discard_sender[T: Movable & Deinitable](var sender: WatchSender[T]):
    pass


def discard_receiver[T: Movable & Deinitable](var receiver: WatchReceiver[T]):
    pass


def test_coalescing_and_final_update_before_close() raises:
    var control = PreparedMemory(1, 1024)
    var listeners = PreparedMemory(2, 128)
    var versions = PreparedMemory(2, 128)
    var (sender, receiver) = pair(control, listeners, versions, 1)
    var context = RunContext()
    assert_false(Bool(receiver.poll_changed(context)))
    var first = receiver.borrow_and_update()
    var initial = first.take()
    var original_id = initial.identity()
    discard_view(initial^)
    publish(sender, 2)
    publish(sender, 3)
    var ready = receiver.poll_changed(context)
    var outcome = ready.take()
    _ = outcome^.take()
    var last = receiver.borrow_and_update()
    var view = last.take()
    assert_equal(view.value(), 3)
    var current_id = view.identity()
    assert_equal(current_id[0], original_id[0])
    assert_true(current_id[1] != original_id[1])
    publish(sender, 4)
    discard_sender(sender^)
    var final_ready = receiver.poll_changed(context)
    var final_outcome = final_ready.take()
    _ = final_outcome^.take()
    var latest = receiver.borrow_and_update()
    var final_view = latest.take()
    assert_equal(final_view.value(), 4)
    expect_closed(receiver)


def test_receiver_clone_admits_distinct_listener_and_seen_cursor() raises:
    var control = PreparedMemory(1, 1024)
    var listeners = PreparedMemory(2, 128)
    var versions = PreparedMemory(2, 128)
    var (sender, receiver) = pair(control, listeners, versions, 1)
    publish(sender, 2)
    var other = receiver.try_clone()
    assert_equal(listeners.usage().active, 2)
    var refused = False
    try:
        _ = receiver.try_clone()
    except error:
        assert_equal(error.code, MemoryError.NoSlot)
        refused = True
    assert_true(refused)
    var context = RunContext()
    var ready = other.poll_changed(context)
    var outcome = ready.take()
    _ = outcome^.take()
    assert_false(Bool(other.poll_changed(context)))
    var original_ready = receiver.poll_changed(context)
    assert_true(Bool(original_ready))
    discard_receiver(other^)
    var recovered = receiver.try_clone()
    assert_equal(listeners.usage().active, 2)
    _ = recovered
    _ = receiver
    _ = sender


def test_retained_views_exhaust_versions_and_factory_stays_cold() raises:
    var control = PreparedMemory(1, 1024)
    var listeners = PreparedMemory(1, 128)
    var versions = PreparedMemory(2, 128)
    var (sender, receiver) = pair(control, listeners, versions, 1)
    var initial = receiver.borrow_and_update()
    var first = initial.take()
    publish(sender, 2)
    var next = receiver.borrow_and_update()
    var second = next.take()
    assert_equal(first.value(), 1)
    assert_equal(second.value(), 2)
    var called = 0

    def factory() {mut called} -> Int:
        called += 1
        return 3

    var refusal = sender.publish_with(factory)
    assert_true(refusal.is_failure())
    assert_equal(called, 0)
    discard_view(first^)
    _ = sender.publish_with(factory).take()
    assert_equal(called, 1)
    assert_equal(second.value(), 2)


def test_reserved_publication_keeps_last_sender_alive() raises:
    var control = PreparedMemory(1, 1024)
    var listeners = PreparedMemory(1, 128)
    var versions = PreparedMemory(2, 128)
    var (sender, receiver) = pair(control, listeners, versions, 1)
    var publication = sender.reserve_publication()
    discard_sender(sender^)
    var context = RunContext()
    assert_false(Bool(receiver.poll_changed(context)))
    publication^.publish(2)
    var ready = receiver.poll_changed(context)
    var outcome = ready.take()
    _ = outcome^.take()
    expect_closed(receiver)


def test_initial_refusal_returns_original_move_only_input() raises:
    var control = PreparedMemory(1, 1024)
    var listeners = PreparedMemory(0, 128)
    var versions = PreparedMemory(2, 128)
    var payloads = PreparedMemory(1, 128)
    var slot = payloads.reserve[Int]()
    var lease = slot^.initialize(77)
    var result = prepared_watch(control, listeners, versions, lease^)
    assert_true(result.is_failure())
    var refused = False
    try:
        _ = result^.take()
    except error:
        assert_equal(error.reason.code, MemoryError.NoSlot)
        var original = error^.take_initial()
        assert_equal(original.value(), 77)
        refused = True
    assert_true(refused)
    assert_equal(control.usage().active, 0)
    assert_equal(versions.usage().active, 0)
    assert_equal(payloads.usage().active, 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
