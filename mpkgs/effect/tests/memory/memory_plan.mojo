from effect.memory.storage import (
    MemoryPlan,
    Partition,
    PreparedMemory,
    RegionKey,
    MemoryError,
    SlotLease,
)
from effect.memory.program import ProgramAllocator
from std.testing import assert_equal, assert_true
from program_allocator import verify_program_allocator


struct Work:
    pass


struct Control:
    pass


def output() raises MemoryError -> SlotLease[Int]:
    var plan = MemoryPlan(8192)
    var work = plan.partition(Partition[Work](2, 128))
    var control = plan.partition(Partition[Control](1, 64))
    var sealed = plan^.seal()
    var value = work.select(RegionKey[Work]()).reserve[Int]().initialize(55)
    _ = control
    _ = sealed
    return value^


def pool_value(index: Int) raises MemoryError -> Int:
    return index + 20


def verify_plan_from_process_region() raises:
    var backing = PreparedMemory(2, 4096)
    backing.seal()
    var allocator = ProgramAllocator(backing)
    var process_value = allocator.unsafe_allocate(64)
    var active = allocator.active_region()
    var attempts = backing.usage().attempts
    var invalid_owner_limit = False
    try:
        _ = MemoryPlan(4096, backing=active.value(), owner_limit=0)
    except error:
        assert_equal(error.code, MemoryError.InvalidLayout)
        invalid_owner_limit = True
    assert_true(invalid_owner_limit)
    assert_equal(backing.usage().attempts, attempts)
    var nested = MemoryPlan(4096, backing=active.value())
    assert_equal(nested.report().committed, 4096)
    assert_equal(nested.report().native_blocks, 0)
    var work = nested.partition(Partition[Work](1, 512))
    var sealed = nested^.seal()
    ref memory = work.select(RegionKey[Work]())
    assert_true(memory._shares_allocation(backing))
    var control = PreparedMemory(1, 1024)
    control.seal()
    var ambiguous = ProgramAllocator.with_bootstrap(backing, control)
    var overlapping = False
    try:
        ambiguous.activate(memory)
    except error:
        assert_equal(error.code, MemoryError.InvalidLayout)
        overlapping = True
    assert_true(overlapping)
    var result = memory.reserve[Int]().initialize(47)
    assert_equal(backing.usage().active_payload, 4096 + 64)
    var refused = False
    try:
        _ = allocator.unsafe_allocate(1)
    except error:
        assert_equal(error.code, MemoryError.NoSlot)
        refused = True
    assert_true(refused)
    _ = sealed^
    _ = work^
    assert_equal(result.value(), 47)
    assert_equal(backing.usage().active, 2)
    _ = result^
    assert_equal(backing.usage().active_payload, 64)
    var retry = allocator.unsafe_allocate(1)
    allocator.unsafe_deallocate(retry)
    allocator.unsafe_deallocate(process_value)
    assert_equal(backing.usage().active, 0)


def main() raises:
    var plan = MemoryPlan(8192, alignment=512)
    var startup = plan.report()
    assert_true(startup.padding > 0)
    assert_equal(startup.root_control + startup.padding, plan.assigned())
    var work = plan.partition(Partition[Work](2, 128))
    var control = plan.partition(Partition[Control](1, 64))
    assert_equal(plan.committed(), 8192)
    var report = plan.report()
    assert_equal(report.root_control, startup.root_control)
    assert_equal(
        report.root_control
        + report.partition_storage
        + report.padding
        + report.unassigned,
        8192,
    )
    assert_equal(report.native_blocks, 1)
    assert_true(plan.assigned() <= 8192)
    var work_value = (
        work.select(RegionKey[Work]()).reserve[Int]().initialize(11)
    )
    var work_second = (
        work.select(RegionKey[Work]()).reserve[Int]().initialize(12)
    )
    var isolated_refusal = False
    try:
        _ = work.select(RegionKey[Work]()).reserve[Int]()
    except error:
        assert_equal(error.code, MemoryError.NoSlot)
        isolated_refusal = True
    assert_true(isolated_refusal)
    _ = work_second
    var control_value = (
        control.select(RegionKey[Control]()).reserve[Int]().initialize(22)
    )
    assert_true(work_value.address() != control_value.address())
    var before = plan.assigned()
    var refused = False
    try:
        _ = plan.partition(Partition[Work](1000, 1024))
    except error:
        assert_equal(error.code, MemoryError.ValueTooLarge)
        refused = True
    assert_true(refused)
    assert_equal(plan.assigned(), before)
    var alignment_refused = False
    try:
        _ = plan.partition(Partition[Control](1, 512, alignment=1024))
    except error:
        assert_equal(error.code, MemoryError.UnsupportedAlignment)
        alignment_refused = True
    assert_true(alignment_refused)
    assert_equal(plan.assigned(), before)
    var preparation = plan._root.usage()
    assert_equal(preparation.attempts, 4)
    assert_equal(preparation.refusals, 2)
    assert_equal(preparation.rejected(MemoryError.ValueTooLarge), 1)
    assert_equal(preparation.rejected(MemoryError.UnsupportedAlignment), 1)
    var pool_region = plan.partition(Partition[Work](2, 64, bounded=False))
    var pool = pool_region^.prepare_pool[Int](pool_value)
    var sealed = plan^.seal()
    var pooled = pool.try_checkout()
    assert_equal(pooled.value(), 20)
    _ = pooled
    sealed.close()
    var refused_close = False
    try:
        _ = work.select(RegionKey[Work]()).reserve[Int]()
    except error:
        assert_equal(error.code, MemoryError.Closed)
        refused_close = True
    assert_true(refused_close)
    assert_equal(sealed.committed(), 8192)
    assert_equal(work_value.value(), 11)
    assert_equal(control_value.value(), 22)
    _ = sealed
    _ = work
    _ = control
    assert_equal(work_value.value(), 11)
    assert_equal(control_value.value(), 22)
    var retained = output()
    assert_equal(retained.value(), 55)
    var limited_plan = MemoryPlan(4096, owner_limit=2)
    var original = limited_plan.assigned()
    var rejected_invalid = False
    try:
        _ = limited_plan.partition(Partition[Work](1, 512, owner_limit=0))
    except error:
        assert_equal(error.code, MemoryError.InvalidLayout)
        rejected_invalid = True
    assert_true(rejected_invalid)
    assert_equal(limited_plan.assigned(), original)
    var rejected = limited_plan._root.usage()
    assert_equal(rejected.attempts, 1)
    assert_equal(rejected.refusals, 1)
    assert_equal(rejected.rejected(MemoryError.InvalidLayout), 1)
    # A refused child did not leak the root's one available retaining owner.
    var recovered_region = limited_plan.partition(Partition[Work](1, 512))
    var recovered = (
        recovered_region.select(RegionKey[Work]()).reserve[Int]().initialize(31)
    )
    assert_equal(recovered.value(), 31)
    _ = recovered^
    var finished = recovered_region^.finish()
    assert_true(finished.select(RegionKey[Work]()).usage().sealed)
    print("typed one-budget memory plan passed")
    verify_program_allocator()
    verify_plan_from_process_region()
    print("process-backed plan shares capacity and retains outstanding results")
