"""Actual return/close notification, fixed quota and native readiness ownership."""
from effect.memory.storage import (
    PreparedMemory,
    MemoryPlan,
    Partition,
    Region,
    RegionKey,
    MemoryError,
    ReturnListenerPool,
    ReturnSubscription,
    ReturnWaker,
    SlotPool,
    SlotLease,
    SharedSlot,
)
from effect.runtime.wake import _RunWake
from std.builtin._coroutine import AnyCoroutine, _suspend_async
from std.runtime._asyncrt import create_raising_task
from std.testing import assert_equal


struct Listeners:
    pass


struct Watched:
    pass


@fieldwise_init
struct Counts(Movable):
    var notified: Int
    var destroyed: Int
    var saw_free: Bool
    var target_retired: Int


@fieldwise_init
struct Probe(Movable):
    var counts: SharedSlot[Counts]
    var watched: PreparedMemory


def notify(probe: Probe):
    # A notification may reenter admission: both metadata gates must be free.
    var active = probe.watched.usage().active
    probe.counts._unsafe_mut_pointer()[].notified += 1
    probe.counts._unsafe_mut_pointer()[].saw_free = active == 0
    try:
        var admitted = probe.watched.reserve[Int]()
        _ = admitted^
    except:
        pass
    _ = probe.counts


@fieldwise_init
struct Payload(Movable):
    var counts: SharedSlot[Counts]

    def __deinit__(deinit self):
        self.counts._unsafe_mut_pointer()[].destroyed += 1
        _ = self.counts^


@fieldwise_init
struct DropProbe(Movable):
    var watched: PreparedMemory
    var counts: SharedSlot[Counts]

    def __deinit__(deinit self):
        # Replacing a target must retire it after BOTH gates have unlocked.
        _ = self.watched.usage()
        self.counts._unsafe_mut_pointer()[].target_retired += 1
        _ = self.counts^
        _ = self.watched^


def ignored(probe: DropProbe):
    pass


def notify_closed(probe: Probe):
    probe.counts._unsafe_mut_pointer()[].notified += 1
    probe.counts._unsafe_mut_pointer()[].saw_free = (
        probe.counts.value().destroyed == 1
    )
    _ = probe.counts


def listener_bank(count: Int) raises MemoryError -> ReturnListenerPool:
    var region = Region[Listeners](
        RegionKey[Listeners](), count, ReturnListenerPool.layout().size()
    )
    return ReturnListenerPool.prepare(region^)


def ordinary() raises:
    var controls = PreparedMemory(4, 1024)
    var counts = (
        controls.reserve[Counts]().initialize(Counts(0, 0, False, 0)).share()
    )
    var watched = PreparedMemory(1, 1024)
    watched.prepare_return_listeners(listener_bank(2))
    var first = watched.subscribe_returns()
    var second = watched.subscribe_returns()
    var full = False
    try:
        _ = watched.subscribe_returns()
    except error:
        full = error.code == MemoryError.NoSlot
    assert_equal(full, True)
    _ = second^
    var reused = watched.subscribe_returns()
    var probe = (
        controls.reserve[Probe]()
        .initialize(Probe(counts.try_clone(), watched.try_clone()))
        .share()
    )
    var held = (
        watched.reserve[Payload]()
        .initialize(Payload(counts.try_clone()))
        .share()
    )
    var alias = held.try_clone()
    var epoch = first.reset()
    first.register(
        ReturnWaker.from_shared[Probe, notify](probe.try_clone()), epoch
    )
    _ = held^
    assert_equal(counts.value().notified, 0)
    _ = alias^
    assert_equal(counts.value().destroyed, 1)
    assert_equal(counts.value().notified, 1)
    assert_equal(counts.value().saw_free, True)
    # Publication between the failed probe and registration cannot be lost.
    var another = watched.reserve[Int]().initialize(7)
    epoch = first.reset()
    _ = another^
    first.register(
        ReturnWaker.from_shared[Probe, notify](probe.try_clone()), epoch
    )
    assert_equal(counts.value().notified, 2)
    # Cancellation removes the preheld target before any later actual return.
    var cancellation = watched.reserve[Int]().initialize(8)
    epoch = first.reset()
    first.register(
        ReturnWaker.from_shared[Probe, notify](probe.try_clone()), epoch
    )
    var detached = first.take_waker()
    _ = detached^
    _ = cancellation^
    assert_equal(counts.value().notified, 2)
    epoch = first.reset()
    var old_target = (
        controls.reserve[DropProbe]()
        .initialize(DropProbe(watched.try_clone(), counts.try_clone()))
        .share()
    )
    first.register(
        ReturnWaker.from_shared[DropProbe, ignored](old_target^), epoch
    )
    first.register(
        ReturnWaker.from_shared[Probe, notify](probe.try_clone()), epoch
    )
    assert_equal(counts.value().target_retired, 1)
    _ = first.take_waker()
    epoch = first.reset()
    first.register(
        ReturnWaker.from_shared[Probe, notify](probe.try_clone()), epoch
    )
    watched.close()
    assert_equal(counts.value().notified, 3)
    # Closed is also noticed when registration happens after close broadcast.
    epoch = first.reset()
    first.register(
        ReturnWaker.from_shared[Probe, notify](probe.try_clone()), epoch
    )
    assert_equal(counts.value().notified, 4)
    _ = first^
    _ = reused^
    _ = probe^
    _ = counts^
    assert_equal(controls.usage().active, 0)


def initialized(index: Int) raises MemoryError -> Int:
    return index


def pooled_lifetime() raises:
    var backing = PreparedMemory(1, 16384)
    var plan = MemoryPlan(8192, backing=backing)
    var watched = plan.partition(Partition[Watched](1, 128)).prepare_pool[Int](
        initialized
    )
    var listeners = plan.partition(
        Partition[Listeners](2, ReturnListenerPool.layout().size())
    )
    watched.prepare_return_listeners(ReturnListenerPool.prepare(listeners^))
    var listener = watched.subscribe_returns()
    var held = watched.try_checkout()
    _ = plan^
    _ = watched^
    assert_equal(backing.usage().active, 1)
    _ = held^
    assert_equal(backing.usage().active, 1)
    _ = listener^
    assert_equal(backing.usage().active, 0)
    var limited = PreparedMemory(1, 128, owner_limit=2)
    limited.prepare_return_listeners(listener_bank(2))
    var admitted = limited.subscribe_returns()
    var owner_refused = False
    try:
        _ = limited.subscribe_returns()
    except error:
        owner_refused = error.code == MemoryError.OwnerLimit
    assert_equal(owner_refused, True)
    _ = admitted^


__async def native_return(
    mut subscription: ReturnSubscription,
    mut wake: _RunWake,
    mut held: Optional[SlotLease[Int]],
    early: Bool,
) raises -> Bool:
    var epoch = subscription.reset()
    subscription.register(wake.return_waker(), epoch)

    @inline(.always)
    def register(handle: AnyCoroutine) {mut wake, mut held, early}:
        if early:
            var retired = held.take()
            _ = retired^
        wake._register(handle)
        if not early:
            var retired = held.take()
            _ = retired^

    _suspend_async(register)
    return True


def native() raises:
    var watched = PreparedMemory(1, 128)
    watched.prepare_return_listeners(listener_bank(1))
    var controls = PreparedMemory(1, 1024)
    var wake = _RunWake.prepare(controls)
    var subscription = watched.subscribe_returns()
    var held: Optional[SlotLease[Int]] = watched.reserve[Int]().initialize(1)
    var task = create_raising_task(
        native_return(subscription, wake, held, False)
    )
    assert_equal(task^.wait(), True)
    var before_register: Optional[SlotLease[Int]] = watched.reserve[
        Int
    ]().initialize(2)
    var raced = create_raising_task(
        native_return(subscription, wake, before_register, True)
    )
    assert_equal(raced^.wait(), True)
    _ = subscription^
    _ = wake^
    assert_equal(controls.usage().active, 0)


def capacity_observations() raises:
    var memory = PreparedMemory(1, 128)
    assert_equal(memory.reusable_capacity(), 1)
    assert_equal(memory.available(), 1)
    var held = memory.reserve[Int]().initialize(7).share()
    var alias = held.try_clone()
    assert_equal(memory.available(), 0)
    assert_equal(memory.reusable_capacity(), 1)
    _ = held^
    assert_equal(memory.available(), 0)
    _ = alias^
    assert_equal(memory.available(), 1)
    memory.close()
    var closed = False
    try:
        _ = memory.available()
    except error:
        closed = error.code == MemoryError.Closed
    assert_equal(closed, True)

    var region = Region[Watched](RegionKey[Watched](), 2, 128)
    var pool = region^.prepare_pool[Int](initialized)
    assert_equal(pool.reusable_capacity(), 2)
    assert_equal(pool.available(), 2)
    var retired = pool.try_checkout()
    assert_equal(pool.available(), 1)
    retired^.retire()
    assert_equal(pool.reusable_capacity(), 1)
    assert_equal(pool.available(), 1)
    var last = pool.try_checkout().share()
    var retained = last.try_clone()
    assert_equal(pool.available(), 0)
    _ = last^
    assert_equal(pool.available(), 0)
    _ = retained^
    assert_equal(pool.available(), 1)
    pool.close()
    closed = False
    try:
        _ = pool.available()
    except error:
        closed = error.code == MemoryError.Closed
    assert_equal(closed, True)


def close_retires_before_notification() raises:
    var controls = PreparedMemory(3, 1024)
    var counts = (
        controls.reserve[Counts]().initialize(Counts(0, 0, False, 0)).share()
    )
    var region = Region[Watched](RegionKey[Watched](), 1, 128)

    def initialize(index: Int) raises MemoryError {counts} -> Payload:
        return Payload(counts.try_clone())

    var pool = region^.prepare_pool[Payload](initialize)
    pool.prepare_return_listeners(listener_bank(1))
    var listener = pool.subscribe_returns()
    var probe = (
        controls.reserve[Probe]()
        .initialize(Probe(counts.try_clone(), controls.try_clone()))
        .share()
    )
    var epoch = listener.reset()
    listener.register(
        ReturnWaker.from_shared[Probe, notify_closed](probe^), epoch
    )
    pool.close()
    assert_equal(counts.value().destroyed, 1)
    assert_equal(counts.value().notified, 1)
    assert_equal(counts.value().saw_free, True)
    _ = listener^
    _ = counts^
    assert_equal(controls.usage().active, 0)


def main() raises:
    ordinary()
    pooled_lifetime()
    native()
    capacity_observations()
    close_retires_before_notification()
    print(
        "return listeners: fixed quota, final return/close, cancellation,"
        " lifetime and native wake: PASS"
    )
