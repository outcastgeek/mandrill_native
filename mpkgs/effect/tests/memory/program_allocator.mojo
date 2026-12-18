from effect.memory.program import ProgramAllocator
from effect.memory.storage import (
    MemoryError,
    MemoryPlan,
    Partition,
    PreparedMemory,
    RegionKey,
)
from std.testing import assert_equal, assert_true
from std.atomic import Atomic
from std.runtime._asyncrt import create_raising_task
from std.time import perf_counter, sleep


def resize_attempt(
    allocator: ProgramAllocator, pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin]
) -> Int:
    try:
        return Int(allocator.unsafe_resize(pointer, 2 * 1024 * 1024, 64))
    except error:
        return -error.code


__async def competing_resize(
    allocator: ProgramAllocator,
    pointer: Pointer[UInt8, MutUnsafeUntrackedOrigin],
    arrived: Pointer[Atomic[Int64], MutUnsafeUntrackedOrigin],
    release: Pointer[Atomic[Int64], MutUnsafeUntrackedOrigin],
) raises -> Int:
    arrived[].store(1)
    while release[].load() == 0:
        sleep(0.0001)
    return resize_attempt(allocator, pointer)


__async def start_resize_worker() raises -> Int:
    return 0


def verify_competing_resize() raises:
    var memory = PreparedMemory(2, 2 * 1024 * 1024, 64)
    memory.seal()
    var allocator = ProgramAllocator(memory)
    var original = allocator.unsafe_allocate(1024 * 1024, 64)
    original[unsafe_offset=0] = 19
    original[unsafe_offset=1024 * 1024 - 1] = 73
    var arrived = Atomic[Int64](0)
    var release = Atomic[Int64](0)
    var arrived_pointer = Pointer[Atomic[Int64], MutUnsafeUntrackedOrigin](
        unsafe_from_address=Int(Pointer(to=arrived))
    )
    var release_pointer = Pointer[Atomic[Int64], MutUnsafeUntrackedOrigin](
        unsafe_from_address=Int(Pointer(to=release))
    )
    var startup = create_raising_task(start_resize_worker())
    var worker = create_raising_task(
        competing_resize(allocator, original, arrived_pointer, release_pointer)
    )
    var deadline = perf_counter() + 5.0
    while arrived.load() == 0 and perf_counter() < deadline:
        sleep(0.0001)
    var independently_started = arrived.load()
    release.store(1)
    var host_result = resize_attempt(allocator, original)
    var worker_result = 0
    var failed = False
    try:
        worker_result = worker^.wait()
    except _:
        failed = True
    try:
        _ = startup^.wait()
    except _:
        failed = True
    assert_true(not failed)
    assert_equal(independently_started, 1)
    assert_equal(Int(host_result > 0) + Int(worker_result > 0), 1)
    var winner = max(host_result, worker_result)
    var loser = min(host_result, worker_result)
    assert_true(
        loser == -MemoryError.Busy or loser == -MemoryError.InvalidRange
    )
    var retained = Pointer[UInt8, MutUnsafeUntrackedOrigin](
        unsafe_from_address=winner
    )
    assert_equal(retained[unsafe_offset=0], 19)
    assert_equal(retained[unsafe_offset=1024 * 1024 - 1], 73)
    assert_equal(memory.usage().active, 1)
    allocator.unsafe_deallocate(retained)
    assert_equal(memory.usage().active, 0)
    _ = allocator
    _ = arrived
    _ = release


struct BootstrapRegion:
    pass


struct ActiveRegion:
    pass


struct ControlRegion:
    pass


def verify_resize_alignment() raises:
    var plan = MemoryPlan(8192, alignment=128)
    var startup_region = plan.partition(
        Partition[BootstrapRegion](1, 256, alignment=128)
    )
    var active_region = plan.partition(
        Partition[ActiveRegion](1, 256, alignment=64)
    )
    var control_region = plan.partition(Partition[ControlRegion](1, 1024))
    var sealed = plan^.seal()
    ref bootstrap = startup_region.select(RegionKey[BootstrapRegion]())
    ref active = active_region.select(RegionKey[ActiveRegion]())
    ref control = control_region.select(RegionKey[ControlRegion]())
    var allocator = ProgramAllocator.with_bootstrap(bootstrap, control)
    var original = allocator.unsafe_allocate(32, 128)
    original[unsafe_offset=31] = 87
    allocator.activate(active)
    var code = 0
    try:
        var moved = allocator.unsafe_resize(original, 64)
        allocator.unsafe_deallocate(moved)
    except error:
        code = error.code
    assert_equal(code, MemoryError.UnsupportedAlignment)
    assert_equal(original[unsafe_offset=31], 87)
    assert_equal(bootstrap.usage().active, 1)
    assert_equal(active.usage().active, 0)
    allocator.unsafe_deallocate(original)
    assert_equal(bootstrap.usage().active, 0)
    _ = sealed


def verify_bootstrap_activation() raises:
    var plan = MemoryPlan(8192)
    var bootstrap_region = plan.partition(Partition[BootstrapRegion](2, 256))
    var active_region = plan.partition(Partition[ActiveRegion](1, 256))
    var control_region = plan.partition(Partition[ControlRegion](1, 1024))
    var sealed = plan^.seal()
    ref bootstrap = bootstrap_region.select(RegionKey[BootstrapRegion]())
    ref active = active_region.select(RegionKey[ActiveRegion]())
    ref control = control_region.select(RegionKey[ControlRegion]())
    var allocator = ProgramAllocator.with_bootstrap(bootstrap, control)
    assert_true(not allocator.active_region())
    assert_equal(control.usage().active, 1)
    var old = allocator.unsafe_allocate(32, 64)
    for index in range(32):
        old[unsafe_offset=index] = UInt8(index + 1)
    assert_equal(bootstrap.usage().active, 1)

    var unsealed = PreparedMemory(1, 256)
    var invalid_refused = False
    try:
        allocator.activate(unsealed)
    except error:
        assert_equal(error.code, MemoryError.Sealed)
        invalid_refused = True
    assert_true(invalid_refused)
    var old_second = allocator.unsafe_allocate(32, 64)
    assert_equal(bootstrap.usage().active, 2)
    allocator.activate(active)
    var selected = allocator.active_region()
    assert_true(selected.value().same_backing(active))
    assert_true(allocator.owns_address(old))
    assert_true(allocator.owns_address(old_second))
    allocator.unsafe_deallocate(old_second)
    assert_equal(bootstrap.usage().active, 1)
    var current = allocator.unsafe_allocate(32, 64)
    assert_equal(active.usage().active, 1)
    assert_equal(bootstrap.usage().active, 1)

    # Free bootstrap capacity cannot satisfy an activated allocation.
    var exhausted = False
    try:
        _ = allocator.unsafe_allocate(1, 1)
    except error:
        assert_equal(error.code, MemoryError.NoSlot)
        exhausted = True
    assert_true(exhausted)
    var resize_refused = False
    try:
        _ = allocator.unsafe_resize(old, 64, 64)
    except error:
        assert_equal(error.code, MemoryError.NoSlot)
        resize_refused = True
    assert_true(resize_refused)
    assert_equal(bootstrap.usage().active, 1)
    assert_equal(active.usage().active, 1)
    for index in range(32):
        assert_equal(old[unsafe_offset=index], UInt8(index + 1))

    allocator.unsafe_deallocate(current)
    var previous_address = Int(old)
    var resized = allocator.unsafe_resize(old, 64, 64)
    assert_true(Int(resized) != previous_address)
    assert_equal(bootstrap.usage().active, 0)
    assert_equal(active.usage().active, 1)
    for index in range(32):
        assert_equal(resized[unsafe_offset=index], UInt8(index + 1))
    var repeated_refused = False
    try:
        allocator.activate(active)
    except error:
        assert_equal(error.code, MemoryError.Busy)
        repeated_refused = True
    assert_true(repeated_refused)
    bootstrap.close()
    active.close()
    allocator.unsafe_deallocate(resized)
    assert_equal(active.usage().active, 0)
    _ = allocator
    assert_equal(control.usage().active, 0)
    _ = sealed


def retained_allocator() raises MemoryError -> (
    Tuple[ProgramAllocator, Pointer[UInt8, MutUnsafeUntrackedOrigin]]
):
    # Return only allocator custody; all public plan/region owners retire here.
    var plan = MemoryPlan(8192)
    var bootstrap = plan.partition(Partition[BootstrapRegion](1, 256))
    var active = plan.partition(Partition[ActiveRegion](1, 256))
    var control = plan.partition(Partition[ControlRegion](1, 1024))
    var sealed = plan^.seal()
    var allocator = ProgramAllocator.with_bootstrap(
        bootstrap.select(RegionKey[BootstrapRegion]()),
        control.select(RegionKey[ControlRegion]()),
    )
    var old = allocator.unsafe_allocate(32, 64)
    old[unsafe_offset=31] = 19
    allocator.activate(active.select(RegionKey[ActiveRegion]()))
    _ = sealed
    return allocator^, old


def verify_retained_regions() raises:
    var allocator, old = retained_allocator()
    assert_true(allocator.owns_address(old))
    assert_equal(old[unsafe_offset=31], 19)
    allocator.unsafe_deallocate(old)
    var value = allocator.unsafe_allocate(32, 64)
    assert_true(allocator.owns_address(value))
    value[unsafe_offset=31] = 73
    assert_equal(value[unsafe_offset=31], 73)
    allocator.unsafe_deallocate(value)


def verify_program_allocator() raises:
    verify_resize_alignment()
    # Keep a view for accounting and closure; the allocator owns the other view.
    var memory = PreparedMemory(2, 256, 64)
    memory.seal()
    var allocator = ProgramAllocator(memory)
    var first = allocator.unsafe_allocate(32, 64)
    var second = allocator.unsafe_allocate(32, 64)
    assert_true(allocator.owns_address(first))
    assert_true(allocator.owns_address(second))
    assert_equal(Int(first) % 64, 0)
    assert_equal(Int(second) % 64, 0)
    assert_true(Int(first) != Int(second))
    for index in range(32):
        first[unsafe_offset=index] = UInt8(index + 1)
        second[unsafe_offset=index] = UInt8(100 + index)
    var occupied = memory.usage().active
    assert_equal(occupied, 2)

    var refused = False
    try:
        _ = allocator.unsafe_allocate(1, 1)
    except error:
        assert_equal(error.code, MemoryError.NoSlot)
        refused = True
    assert_true(refused)
    assert_equal(memory.usage().active, occupied)

    var resize_refused = False
    try:
        _ = allocator.unsafe_resize(first, 2048, 64)
    except error:
        assert_equal(error.code, MemoryError.NoSlot)
        resize_refused = True
    assert_true(resize_refused)
    assert_true(allocator.owns_address(first))
    assert_equal(memory.usage().active, occupied)
    for index in range(32):
        assert_equal(first[unsafe_offset=index], UInt8(index + 1))
        assert_equal(second[unsafe_offset=index], UInt8(100 + index))

    var local = UInt8(73)
    var unrelated = Pointer[UInt8, MutUnsafeUntrackedOrigin](
        unsafe_from_address=Int(Pointer(to=local))
    )
    assert_true(not allocator.owns_address(unrelated))
    var unrelated_refused = False
    try:
        allocator.unsafe_deallocate(unrelated)
    except error:
        assert_equal(error.code, MemoryError.InvalidRange)
        unrelated_refused = True
    assert_true(unrelated_refused)
    assert_equal(local, 73)

    var interior_refused = False
    try:
        allocator.unsafe_deallocate(first.unsafe_offset(1))
    except error:
        assert_equal(error.code, MemoryError.InvalidRange)
        interior_refused = True
    assert_true(interior_refused)
    var interior_resize_refused = False
    try:
        _ = allocator.unsafe_resize(first.unsafe_offset(1), 16, 1)
    except error:
        assert_equal(error.code, MemoryError.InvalidRange)
        interior_resize_refused = True
    assert_true(interior_resize_refused)
    assert_equal(memory.usage().active, occupied)
    assert_equal(first[unsafe_offset=0], 1)

    allocator.unsafe_deallocate(second)
    assert_equal(memory.usage().active, 1)
    var double_free_refused = False
    try:
        allocator.unsafe_deallocate(second)
    except error:
        assert_equal(error.code, MemoryError.InvalidRange)
        double_free_refused = True
    assert_true(double_free_refused)
    var previous_address = Int(first)
    first = allocator.unsafe_resize(first, 64, 64)
    assert_true(Int(first) != previous_address)
    assert_equal(Int(first) % 64, 0)
    assert_true(allocator.owns_address(first))
    assert_equal(memory.usage().active, 1)
    for index in range(32):
        assert_equal(first[unsafe_offset=index], UInt8(index + 1))
    var retry = allocator.unsafe_allocate(32, 64)
    assert_true(allocator.owns_address(retry))
    retry[unsafe_offset=0] = 91
    assert_equal(memory.usage().active, occupied)

    memory.close()
    var closed_refused = False
    try:
        _ = allocator.unsafe_allocate(1, 1)
    except error:
        assert_equal(error.code, MemoryError.Closed)
        closed_refused = True
    assert_true(closed_refused)
    assert_equal(first[unsafe_offset=31], 32)
    assert_equal(retry[unsafe_offset=0], 91)
    allocator.unsafe_deallocate(first)
    allocator.unsafe_deallocate(retry)
    assert_equal(memory.usage().active, 0)
    verify_bootstrap_activation()
    verify_retained_regions()
    verify_competing_resize()
    print(
        "bounded program allocation, activation, resize rollback and late free"
        " passed"
    )


def main() raises:
    verify_program_allocator()
