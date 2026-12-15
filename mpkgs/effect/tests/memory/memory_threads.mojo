"""Retire shared aliases concurrently on the host and a Mojo AsyncRT worker."""

from effect.memory.storage import (
    MemoryPlan,
    Partition,
    RegionKey,
    SharedSlot,
    MemoryError,
)
from std.atomic import Atomic
from std.runtime._asyncrt import create_raising_task
from std.testing import assert_equal
from std.time import perf_counter, sleep


struct Control(Movable):
    var arrived: Atomic[Int64]
    var release: Atomic[Int64]
    var drops: Atomic[Int64]

    def __init__(out self):
        self.arrived = Atomic[Int64](0)
        self.release = Atomic[Int64](0)
        self.drops = Atomic[Int64](0)


@fieldwise_init
struct Counted(Movable):
    var control: SharedSlot[Control]

    def __deinit__(deinit self):
        # Only atomic fields are accessed through the shared owner.
        var state = self.control._unsafe_mut_pointer()
        _ = state[].drops.fetch_add(1)


__async def retire(
    mut frame: Optional[SharedSlot[Counted]], control: SharedSlot[Control]
) raises -> Int:
    var state = control._unsafe_mut_pointer()
    _ = state[].arrived.fetch_add(1)
    while state[].release.load() == 0:
        sleep(0.0001)
    if not frame:
        return 0
    return extract_last(frame.take())


__async def start_runtime_worker() raises -> Int:
    return 0


def extract_last(var owner: SharedSlot[Counted]) -> Int:
    if case .some(var last) = owner^.into_inner():
        _ = last^
        return 1
    return 0


struct Controls:
    pass


struct Payload:
    pass


@fieldwise_init
struct SlowDrop(Movable):
    var control: SharedSlot[Control]

    def __deinit__(deinit self):
        var state = self.control._unsafe_mut_pointer()
        state[].arrived.store(1)
        while state[].release.load() == 0:
            sleep(0.0001)
        _ = state[].drops.fetch_add(1)
        _ = self.control


__async def retire_slow(
    mut frame: Optional[SharedSlot[SlowDrop]],
) raises -> Int:
    var held = frame.take()
    _ = held^
    return 1


def verify_weak_retirement_race() raises:
    var plan = MemoryPlan(8192)
    var control_region = plan.partition(Partition[Controls](1, 512))
    var payload_region = plan.partition(Partition[Payload](1, 512))
    var sealed = plan^.seal()
    ref controls = control_region.select(RegionKey[Controls]())
    ref memory = payload_region.select(RegionKey[Payload]())
    var control = controls.reserve[Control]().initialize(Control()).share()
    var strong = (
        memory.reserve[SlowDrop]()
        .initialize(SlowDrop(control.try_clone()))
        .share()
    )
    var weak = strong.downgrade()
    var frame = Optional(strong^)
    var startup = create_raising_task(start_runtime_worker())
    var worker = create_raising_task(retire_slow(frame))
    var state = control._unsafe_mut_pointer()
    var deadline = perf_counter() + 5.0
    while state[].arrived.load() == 0 and perf_counter() < deadline:
        sleep(0.0001)
    var started = state[].arrived.load()
    var resurrected: Optional[SharedSlot[SlowDrop]] = None
    var upgrade_failed = False
    try:
        resurrected = weak.upgrade()
    except _:
        upgrade_failed = True
    var refused = False
    try:
        _ = memory.reserve[Int]()
    except error:
        refused = error.code == MemoryError.NoSlot
    state[].release.store(1)
    var failed = False
    var completed = 0
    try:
        completed = worker^.wait()
    except _:
        failed = True
    try:
        _ = startup^.wait()
    except _:
        failed = True
    assert_equal(failed, False)
    assert_equal(started, 1)
    assert_equal(upgrade_failed, False)
    assert_equal(Bool(resurrected), False)
    assert_equal(refused, True)
    assert_equal(completed, 1)
    assert_equal(state[].drops.load(), 1)
    assert_equal(memory.usage().active, 0)
    assert_equal(Bool(weak.upgrade()), False)
    var again = memory.reserve[Int]().initialize(73)
    assert_equal(again.value(), 73)
    assert_equal(Bool(weak.upgrade()), False)
    _ = weak^
    _ = control^
    _ = sealed


def main() raises:
    var plan = MemoryPlan(8192)
    var control_region = plan.partition(Partition[Controls](1, 512))
    var payload_region = plan.partition(Partition[Payload](1, 512))
    var sealed = plan^.seal()
    ref controls = control_region.select(RegionKey[Controls]())
    ref memory = payload_region.select(RegionKey[Payload]())
    var control = controls.reserve[Control]().initialize(Control()).share()
    var first = (
        memory.reserve[Counted]()
        .initialize(Counted(control.try_clone()))
        .share()
    )
    var second = first.try_clone()
    var frame = Optional(first^)
    # One completed task lets AsyncRT dispatch a distinct background worker
    # while the caller still owns the competing alias.
    var startup = create_raising_task(start_runtime_worker())
    var worker = create_raising_task(retire(frame, control))

    var state = control._unsafe_mut_pointer()
    var deadline = perf_counter() + 5.0
    while state[].arrived.load() == 0 and perf_counter() < deadline:
        sleep(0.0001)
    var independently_started = state[].arrived.load()
    state[].release.store(1)
    var ownership_transfers = extract_last(second^)

    # Both linear upstream tasks are consumed before any assertion can raise.
    var task_failed = False
    try:
        ownership_transfers += worker^.wait()
    except error:
        task_failed = True
    try:
        _ = startup^.wait()
    except error:
        task_failed = True

    assert_equal(task_failed, False)
    assert_equal(independently_started, 1)
    assert_equal(ownership_transfers, 1)
    assert_equal(state[].drops.load(), 1)
    assert_equal(memory.usage().active, 0)
    var returned = memory.reserve[Int]().initialize(23)
    assert_equal(returned.value(), 23)
    assert_equal(sealed.report().native_blocks, 1)
    _ = control
    verify_weak_retirement_race()
    print(
        "concurrent strong/weak memory retirement through Mojo AsyncRT passed"
    )
