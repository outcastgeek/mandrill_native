"""Physical single-use channel ownership and listener-backed poll readiness."""
from effect.concurrent.oneshot import (
    PreparedOneshotPool,
    PreparedSender,
    PreparedReceiver,
    PreparedOneshotClosed,
    prepared_oneshot,
    prepared_oneshot_storage_bytes,
)
from effect.memory.storage import (
    MemoryPlan,
    Partition,
    PreparedMemory,
    RegionKey,
    MemoryError,
    SharedSlot,
)
from effect.core.outcome import Outcome
from effect.runtime.async_run import owned_run
from effect.runtime.poll import RunContext
from std.atomic import Atomic
from std.testing import assert_equal, assert_true
from std.utils.lock import BlockingScopedLock
from std.runtime._asyncrt import create_raising_task
from std.time import monotonic, sleep


struct States:
    pass


struct Listeners:
    pass


struct Controls:
    pass


struct Count(Movable):
    var drops: Atomic[Int64]

    def __init__(out self):
        self.drops = Atomic[Int64](0)


@fieldwise_init
struct Payload(Movable):
    var owner: SharedSlot[Count]
    var identity: Int

    def __deinit__(deinit self):
        _ = self.owner._unsafe_mut_pointer()[].drops.fetch_add(1)


def closed_sender() raises:
    var plan = MemoryPlan(8192)
    var states = plan.partition(Partition[States](1, 128))
    var listeners = plan.partition(Partition[Listeners](1, 64))
    var controls = plan.partition(Partition[Controls](1, 128))
    var pool = PreparedOneshotPool[Int].prepare(
        states^, listeners^, controls.select(RegionKey[Controls]())
    )
    var sender, receiver = pool.try_channel()
    assert_true(not receiver.poll())
    _ = sender^
    assert_equal(receiver.notification_count(), 1)
    var ready = receiver.poll()
    assert_true(Bool(ready))
    var delivered = ready.take()
    var closed = False
    try:
        _ = delivered^.take()
    except error:
        closed = True
    assert_true(closed)
    _ = receiver^
    assert_equal(pool.active(), 0)
    assert_equal(pool.active_listeners(), 0)


def exact_backing() raises:
    comptime Pool = PreparedOneshotPool[Int]
    var total = Pool.storage_bytes(2)
    var plan = MemoryPlan(total)
    var states = plan.partition(Partition[States](2, Pool.state_slot_bytes()))
    var listeners = plan.partition(
        Partition[Listeners](2, Pool.listener_slot_bytes())
    )
    var controls = plan.partition(
        Partition[Controls](1, Pool.control_slot_bytes())
    )
    var pool = Pool.prepare(
        states^, listeners^, controls.select(RegionKey[Controls]())
    )
    var report = plan.report()
    assert_equal(report.committed, total)
    assert_equal(report.unassigned, 0)
    assert_equal(report.native_blocks, 1)
    var sealed = plan^.seal()
    var sender, receiver = pool.try_channel()
    var runs = PreparedMemory(8, 1024)
    var driver, observer = owned_run(runs, receiver^.receive_operation())
    driver.enable_wakes(runs)
    assert_true(not driver.poll())
    assert_true(driver._context.value().value()._wake_armed)
    assert_true(sender^.send(9).is_success())
    var wake = (
        driver._context.value()
        .value()
        ._wake.value()
        ._owner._unsafe_mut_pointer()
    )
    with BlockingScopedLock(wake[].gate):
        assert_true(wake[].ready)
    assert_true(driver.poll())
    var ready = observer.poll()
    var result = ready.take()
    var value: Int
    try:
        value = result^.take()
    except error:
        raise Error("oneshot receive failed after delivery")
    assert_equal(value, 9)
    assert_equal(pool.active(), 0)
    assert_equal(pool.active_listeners(), 0)
    var second_sender, second_receiver = pool.try_channel()
    var operation = second_receiver^.receive_operation()
    var context = RunContext()
    assert_true(not operation.poll(context))
    operation.request_interrupt()
    var interrupted = operation.poll(context)
    var stopped = False
    try:
        _ = interrupted.take().take()
    except reason:
        var raw = reason^.into_reason()
        stopped = raw.is_interrupted()
    assert_true(stopped)
    assert_equal(context.interrupted(), False)
    _ = second_sender^
    assert_equal(pool.active(), 0)
    assert_equal(pool.active_listeners(), 0)
    _ = sealed


def main() raises:
    native_waits()
    var plan = MemoryPlan(16384)
    var states = plan.partition(Partition[States](1, 128, bounded=False))
    var listeners = plan.partition(Partition[Listeners](1, 64, bounded=False))
    var controls = plan.partition(Partition[Controls](2, 128))
    var count = (
        controls.select(RegionKey[Controls]())
        .reserve[Count]()
        .initialize(Count())
        .share()
    )
    var pool = PreparedOneshotPool[Payload].prepare(
        states^, listeners^, controls.select(RegionKey[Controls]())
    )
    var copied_pool = pool.try_clone()
    var sealed = plan^.seal()
    var sender, receiver = pool.try_channel()
    assert_equal(pool.active(), 1)
    assert_equal(pool.active_listeners(), 1)
    assert_true(not receiver.poll())
    var refused = False
    try:
        _ = copied_pool.try_channel()
    except error:
        assert_equal(error.code, MemoryError.NoSlot)
        refused = True
    assert_true(refused)
    assert_true(sender^.send(Payload(count.try_clone(), 71)).is_success())
    assert_equal(receiver.notification_count(), 1)
    var ready = receiver.poll()
    assert_true(Bool(ready))
    var value = ready.take()
    var payload = value^.take()
    assert_equal(payload.identity, 71)
    assert_equal(count.value().drops.load(), 0)
    _ = payload^
    assert_equal(count.value().drops.load(), 1)
    # Receiving the value does not retire the endpoint or its actual listener.
    assert_equal(pool.active(), 1)
    _ = receiver^
    assert_equal(pool.active(), 0)
    assert_equal(pool.active_listeners(), 0)
    var rejected_sender, rejected_receiver = pool.try_channel()
    _ = rejected_receiver^.retire()
    var rejected = rejected_sender^.send(Payload(count.try_clone(), 72))
    var original_identity = 0
    try:
        _ = rejected^.take()
    except returned:
        original_identity = returned.identity
        _ = returned^
    assert_equal(original_identity, 72)
    assert_equal(count.value().drops.load(), 2)
    var filtered_sender, filtered_receiver = pool.try_channel()

    def no(candidate: Payload) -> Bool:
        return False

    var filtered = filtered_sender^.send_if(Payload(count.try_clone(), 73), no)
    var filtered_identity = 0
    try:
        _ = filtered^.take()
    except returned:
        filtered_identity = returned.identity
        _ = returned^
    assert_equal(filtered_identity, 73)
    _ = filtered_receiver^
    assert_equal(count.value().drops.load(), 3)
    var abandoned_sender, abandoned_receiver = pool.try_channel()
    assert_true(
        abandoned_sender^.send(Payload(count.try_clone(), 74)).is_success()
    )
    _ = abandoned_receiver^
    assert_equal(count.value().drops.load(), 4)
    var retained_sender, retained_receiver = pool.try_channel()
    _ = pool^
    _ = copied_pool^
    _ = sealed^
    assert_true(
        retained_sender^.send(Payload(count.try_clone(), 75)).is_success()
    )
    var retired = retained_receiver^.retire()
    assert_true(Bool(retired))
    var last = retired.take()
    assert_equal(last.identity, 75)
    _ = last^
    assert_equal(count.value().drops.load(), 5)
    _ = count
    closed_sender()
    exact_backing()
    print(
        "oneshot: move-only send/retire, listener readiness, reuse and owner"
        " lifetime passed"
    )


__async def receive[
    T: Movable & Deinitable
](mut receiver: PreparedReceiver[T]) raises -> Outcome[
    T, PreparedOneshotClosed
]:
    return __await receiver


def registered[T: Movable & Deinitable](receiver: PreparedReceiver[T]) -> Bool:
    var state = receiver._unsafe_state._unsafe_mut_pointer()
    var listener = Pointer(to=receiver._unsafe_listener.value())
    var waiting = False
    var deadline = monotonic() + 5_000_000_000
    while not waiting and monotonic() < deadline:
        with BlockingScopedLock(state[].lock):
            waiting = Bool(listener[].native)
        if not waiting:
            sleep(0.000001)
    _ = receiver
    return waiting


def native_waits() raises:
    var memory = PreparedMemory(1, 8192)
    assert_true(prepared_oneshot_storage_bytes[Int]() > 0)
    var controls = PreparedMemory(1, 128)
    var count = controls.reserve[Count]().initialize(Count()).share()
    var sender, receiver = prepared_oneshot[Payload](memory)
    var payload = Payload(count.try_clone(), 91)
    var task = create_raising_task(receive(receiver))
    var waiting = registered(receiver)
    var sent = sender^.send(payload^)
    var received = task^.wait()
    assert_true(waiting)
    assert_true(sent.is_success())
    var delivered = received^.take()
    assert_equal(delivered.identity, 91)
    assert_equal(count.value().drops.load(), 0)
    _ = receiver^
    assert_equal(memory.usage().active, 0)
    _ = delivered^
    assert_equal(count.value().drops.load(), 1)

    var abandoned, pending = prepared_oneshot[Int](memory)
    var closed_task = create_raising_task(receive(pending))
    var closure_waiting = registered(pending)
    _ = abandoned^
    var closed = closed_task^.wait()
    assert_true(closure_waiting)
    assert_true(closed.is_failure())
    _ = pending^
    assert_equal(memory.usage().active, 0)

    var early, ready = prepared_oneshot[Int](memory)
    var early_send = early^.send(37)
    assert_true(early_send.is_success())
    var ready_task = create_raising_task(receive(ready))
    var immediate = ready_task^.wait()
    assert_equal(immediate^.take(), 37)
    _ = ready^
    assert_equal(memory.usage().active, 0)
