"""Selected regional byte owners preserve identity, policy and physical charge."""
from std.testing import assert_equal, assert_false, assert_true
from effect.core.computation import HasMemory
from effect.memory.storage import (
    MemoryPlan,
    Partition,
    PreparedMemory,
    RegionKey,
    MemoryError,
)
from effect import (
    RegionAllocator,
    RegionAllocation,
    RegionAllocationDemand,
    MemoryLayout,
)


struct Work:
    pass


struct Sibling:
    pass


struct Preparation:
    pass


@fieldwise_init
struct Env(HasMemory):
    var region: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.region


def retained_output() raises MemoryError -> RegionAllocation:
    var plan = MemoryPlan(16384)
    var region = plan.partition(Partition[Work](1, 256, alignment=64))
    var sealed = plan^.seal()
    _ = sealed.committed()
    var env = Env(region.select(RegionKey[Work]()).try_clone())
    var allocator = RegionAllocator(env.memory())
    var output = allocator.allocate_bytes(64, 32)
    output.fill(23)
    return output^.retain()


def inspect_aligned(value: RegionAllocation) raises:
    var bytes = value.as_span()
    assert_equal(Int(Pointer(to=bytes[0])) % 32, 0)
    assert_equal(bytes[0], UInt8(17))


def change_second(mut value: RegionAllocation):
    var bytes = value.mutable_span()
    bytes[1] = 18


def selected_identity_and_reuse() raises:
    var plan = MemoryPlan(32768)
    var work = plan.partition(Partition[Work](4, 256, alignment=64))
    var sibling = plan.partition(Partition[Sibling](2, 256, alignment=64))
    var sealed = plan^.seal()
    _ = sealed.committed()
    var allocator = RegionAllocator(work.select(RegionKey[Work]()))
    var clone = allocator.try_clone()
    var adjacent = RegionAllocator(sibling.select(RegionKey[Sibling]()))
    assert_true(allocator.same_owner(clone))
    assert_false(allocator.same_owner(adjacent))
    assert_true(allocator.memory().usage().sealed)
    var zero = allocator.allocate_bytes(0, 64)
    assert_equal(len(zero), 0)
    assert_equal(zero.alignment(), 64)
    assert_equal(allocator.memory().usage().active, 0)
    assert_equal(allocator.memory().usage().active_backing, 0)
    _ = zero^

    var value = clone.allocate_bytes(96, 32)
    assert_equal(len(value), 96)
    assert_equal(value.alignment(), 32)
    assert_equal(allocator.memory().usage().active, 1)
    assert_equal(allocator.memory().usage().active_payload, 96)
    assert_equal(allocator.memory().usage().active_backing, 256)
    for index in range(len(value)):
        assert_equal(value.get(index), UInt8(0))
    value.fill(9)
    value.set(0, 17)
    inspect_aligned(value)
    change_second(value)
    assert_equal(value.get(1), UInt8(18))
    value.resize(300, 64)
    assert_equal(len(value), 300)
    assert_equal(value.alignment(), 64)
    assert_equal(value.get(0), UInt8(17))
    assert_equal(value.get(1), UInt8(18))
    for index in range(96, len(value)):
        assert_equal(value.get(index), UInt8(0))
    assert_equal(allocator.memory().usage().active, 1)
    assert_equal(allocator.memory().usage().active_backing, 512)
    value.resize(48, 32)
    assert_equal(len(value), 48)
    assert_equal(value.get(0), UInt8(17))
    _ = value^
    assert_equal(allocator.memory().usage().active, 0)
    var reused = allocator.allocate_bytes(48, 32)
    for index in range(len(reused)):
        assert_equal(reused.get(index), UInt8(0))
    var retained = reused^.retain()
    assert_equal(allocator.memory().usage().retained_payload, 48)
    assert_equal(allocator.memory().usage().retained_backing, 256)
    var retained_again = retained^.retain()
    var retained_usage = allocator.memory().usage()
    assert_equal(retained_usage.retained_payload, 48)
    assert_equal(retained_usage.retained_backing, 256)
    assert_true(
        retained_usage.retained_payload <= retained_usage.active_payload
    )
    assert_true(
        retained_usage.retained_backing <= retained_usage.active_backing
    )
    _ = retained_again^
    assert_equal(allocator.memory().usage().retained_payload, 0)
    assert_equal(allocator.memory().usage().retained_backing, 0)
    assert_equal(allocator.memory().usage().active, 0)

    var occupied = allocator.allocate_bytes(1024, 64)
    var refusals = allocator.memory().usage().refusals
    var refused = False
    try:
        _ = clone.allocate_bytes(1)
    except error:
        assert_equal(error.code, MemoryError.NoSlot)
        refused = True
    assert_true(refused)
    assert_equal(allocator.memory().usage().refusals, refusals + 1)
    assert_equal(allocator.memory().usage().rejected(MemoryError.NoSlot), 1)
    var independent = adjacent.allocate_bytes(64, 64)
    independent.set(0, 31)
    assert_equal(independent.get(0), UInt8(31))
    assert_equal(allocator.memory().usage().active, 1)
    assert_equal(adjacent.memory().usage().active, 1)
    _ = occupied^
    var retry = clone.allocate_bytes(1)
    assert_equal(retry.get(0), UInt8(0))
    _ = retry^
    _ = independent^
    assert_equal(allocator.memory().usage().active, 0)
    assert_equal(adjacent.memory().usage().active, 0)
    assert_equal(allocator.memory().usage().active_backing, 0)
    assert_equal(adjacent.memory().usage().active_backing, 0)


def sealing_policy() raises:
    var plan = MemoryPlan(32768)
    var fixed = plan.partition(Partition[Work](2, 256, alignment=64))
    var preparation = plan.partition(
        Partition[Preparation](2, 256, alignment=64, bounded=False)
    )
    var not_sealed = False
    try:
        _ = RegionAllocator(fixed.select(RegionKey[Work]()))
    except error:
        assert_equal(error.code, MemoryError.NotSealed)
        not_sealed = True
    assert_true(not_sealed)
    var startup = RegionAllocator.preparing(
        preparation.select(RegionKey[Preparation]())
    )
    var startup_alias = startup.try_clone()
    var accepted = startup.allocate_bytes(16, 16)
    accepted.fill(7)
    var sealed = plan^.seal()
    _ = sealed.committed()
    var bounded = RegionAllocator(fixed.select(RegionKey[Work]()))
    var prepared_only = False
    try:
        _ = RegionAllocator(preparation.select(RegionKey[Preparation]()))
    except error:
        assert_equal(error.code, MemoryError.PreparedOnly)
        prepared_only = True
    assert_true(prepared_only)
    var after_seal = bounded.allocate_bytes(16, 16)
    assert_equal(len(after_seal), 16)
    var refused = False
    try:
        _ = startup_alias.allocate_bytes(16, 16)
    except error:
        assert_equal(error.code, MemoryError.Sealed)
        refused = True
    assert_true(refused)
    assert_equal(accepted.get(0), UInt8(7))
    accepted.set(0, 8)
    var resize_refused = False
    try:
        accepted.resize(32, 16)
    except error:
        assert_equal(error.code, MemoryError.Sealed)
        resize_refused = True
    assert_true(resize_refused)
    assert_equal(len(accepted), 16)
    assert_equal(accepted.get(0), UInt8(8))
    _ = accepted^
    _ = after_seal^
    assert_equal(startup.memory().usage().active, 0)
    assert_equal(bounded.memory().usage().active, 0)


def demand_error(layout: MemoryLayout) raises -> Int:
    try:
        _ = RegionAllocationDemand.for_layout(layout, 256, 64)
    except error:
        return error.code
    raise Error("expected regional demand refusal")


def demand() raises:
    var layout = MemoryLayout(96, 32)
    var measured = RegionAllocationDemand.for_layout(layout, 256, 64)
    assert_equal(measured.payload_bytes(), 96)
    assert_equal(measured.cells(), 1)
    assert_equal(measured.charged_bytes(), 256)
    assert_equal(measured.alignment(), 64)
    assert_equal(
        measured.storage_bytes(), PreparedMemory.storage_bytes(1, 256, 64)
    )
    var empty = RegionAllocationDemand.for_layout(MemoryLayout(0, 64), 256, 64)
    assert_equal(empty.cells(), 0)
    assert_equal(empty.charged_bytes(), 0)
    assert_equal(demand_error(MemoryLayout(-1, 1)), MemoryError.InvalidLayout)
    assert_equal(
        demand_error(MemoryLayout(1, 128)), MemoryError.UnsupportedAlignment
    )
    assert_equal(
        demand_error(MemoryLayout(Int.max, 1)), MemoryError.ArithmeticOverflow
    )


def main() raises:
    demand()
    selected_identity_and_reuse()
    sealing_policy()
    var output = retained_output()
    assert_equal(len(output), 64)
    assert_equal(output.get(0), UInt8(23))
    output.set(0, 29)
    assert_equal(output.get(0), UInt8(29))
