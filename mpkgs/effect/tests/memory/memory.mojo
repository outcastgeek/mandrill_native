from effect.memory.storage import (
    PreparedMemory,
    MemoryError,
    MemoryPlan,
    Partition,
    SlotLease,
    SlotPool,
    _Gate,
)
from std.sys import align_of
from std.testing import assert_equal, assert_true


@fieldwise_init
struct Probe(Movable):
    var count: Pointer[Int, MutUnsafeUntrackedOrigin]
    var value: Int

    def __deinit__(deinit self):
        self.count[] += 1


@fieldwise_init
struct Reenter(Movable):
    var memory: PreparedMemory
    var refused: Pointer[Int, MutUnsafeUntrackedOrigin]

    def __deinit__(deinit self):
        try:
            _ = self.memory.reserve[Int]()
            self.refused[] = -100
        except error:
            if error.code == MemoryError.NoSlot:
                self.refused[] += 1


def produced() raises MemoryError -> SlotLease[Int]:
    var memory = PreparedMemory(1, 512)
    var result = memory.reserve[Int]().initialize(17)
    memory.close()
    return result^


def init_value(index: Int) raises MemoryError -> Int:
    return index + 10


def pair(memory: PreparedMemory) raises MemoryError:
    var first = memory.reserve[Int]()
    var second = memory.reserve[Int]()
    _ = first
    _ = second


def verify_pool_validation() raises:
    var sealed = PreparedMemory(1, 512)
    sealed.seal()
    var refused = False
    try:
        _ = SlotPool[Int](unsafe_memory=sealed^, factory=init_value)
    except error:
        assert_equal(error.code, MemoryError.Sealed)
        refused = True
    assert_true(refused)
    var busy = PreparedMemory(1, 512)
    var alias = busy.try_clone()
    refused = False
    try:
        _ = SlotPool[Int](unsafe_memory=busy^, factory=init_value)
    except error:
        assert_equal(error.code, MemoryError.Busy)
        refused = True
    assert_true(refused)
    assert_equal(alias.usage().active, 0)
    var tiny = PreparedMemory(1, 0)
    refused = False
    try:
        _ = SlotPool[Int](unsafe_memory=tiny^, factory=init_value)
    except error:
        assert_equal(error.code, MemoryError.ValueTooLarge)
        refused = True
    assert_true(refused)
    comptime Wide = SIMD[DType.uint64, 4]
    assert_true(align_of[Wide]() > 8)
    var unaligned = PreparedMemory(1, 256, 8)

    def wide_factory(index: Int) raises MemoryError -> Wide:
        return Wide(0)

    refused = False
    try:
        _ = SlotPool[Wide](unsafe_memory=unaligned^, factory=wide_factory)
    except error:
        assert_equal(error.code, MemoryError.UnsupportedAlignment)
        refused = True
    assert_true(refused)


struct PoolValues:
    pass


def verify_closed_pool_retirement() raises:
    var drops = 0
    var count = Pointer[Int, MutUnsafeUntrackedOrigin](
        unsafe_from_address=Int(Pointer(to=drops))
    )

    def factory(index: Int) raises MemoryError {count} -> Probe:
        return Probe(count, index)

    var pool = SlotPool[Probe](1, factory)
    var first = pool.try_checkout().share()
    var second = first.try_clone()
    pool.close()
    assert_equal(drops, 0)
    assert_true(not first^.into_inner())
    assert_equal(drops, 0)
    assert_true(not second^.into_inner())
    assert_equal(drops, 1)
    assert_equal(pool.usage().active, 0)
    _ = pool^
    assert_equal(drops, 1)
    var plan = MemoryPlan(8192)
    var region = plan.partition(Partition[PoolValues](2, 64))
    var child_pool = region^.prepare_pool[Probe](factory)
    var checked_out = child_pool.try_checkout().share()
    var sealed = plan^.seal()
    sealed.close()
    assert_equal(drops, 2)
    assert_equal(checked_out.value().value, 0)
    assert_true(not checked_out^.into_inner())
    assert_equal(drops, 3)
    assert_equal(child_pool.usage().active, 0)
    sealed.close()
    child_pool.close()
    _ = child_pool^
    assert_equal(drops, 3)


def verify_usage_snapshots() raises:
    var memory = PreparedMemory(1, 512)
    var lease = memory.reserve[Int]().initialize(1)
    var before = memory.usage()
    for _ in range(2):
        try:
            _ = memory.reserve[Int]()
        except error:
            assert_equal(error.code, MemoryError.NoSlot)
    var after = memory.usage()
    assert_equal(before.rejected(MemoryError.NoSlot), 0)
    assert_equal(after.rejected(MemoryError.NoSlot), 2)
    assert_equal(after.rejected(-1), 0)
    assert_equal(after.rejected(12), 0)
    assert_equal(after.active, 1)
    _ = lease^


def verify_weak_slots() raises:
    var memory = PreparedMemory(1, 512)
    var drops = 0
    var count = Pointer[Int, MutUnsafeUntrackedOrigin](
        unsafe_from_address=Int(Pointer(to=drops))
    )
    var strong = memory.reserve[Probe]().initialize(Probe(count, 42)).share()
    var weak = strong.downgrade()
    var alias = weak.upgrade()
    assert_true(Bool(alias))
    assert_equal(alias.value().value().value, 42)
    _ = strong^
    assert_equal(drops, 0)
    _ = alias^
    assert_equal(drops, 1)
    assert_equal(memory.usage().active, 0)
    assert_true(not weak.upgrade())
    var reused = memory.reserve[Probe]().initialize(Probe(count, 73)).share()
    assert_true(not weak.upgrade())
    var current = reused.downgrade()
    _ = reused^
    assert_equal(drops, 2)
    assert_true(not current.upgrade())

    var limited = PreparedMemory(1, 512, owner_limit=3)
    var value = limited.reserve[Int]().initialize(19).share()
    var limited_weak = value.downgrade()
    var refused = False
    try:
        _ = limited_weak.upgrade()
    except error:
        assert_equal(error.code, MemoryError.OwnerLimit)
        refused = True
    assert_true(refused)
    assert_equal(value.value(), 19)
    var transferred = limited_weak^.into_shared()
    assert_true(Bool(transferred))
    assert_equal(transferred.value().value(), 19)
    _ = transferred^
    var retry_weak = value.downgrade()
    _ = limited^
    var retained = retry_weak.upgrade()
    assert_true(Bool(retained))
    _ = retained^
    _ = value^
    assert_true(not retry_weak^.into_shared())

    var ending_memory = PreparedMemory(1, 512)
    var ending_owner = ending_memory.reserve[Int]().initialize(23).share()
    var ending_alias = ending_owner.try_clone()
    var ending_weak = ending_owner.downgrade()
    assert_true(not ending_alias^.into_last())
    var final_owner = ending_owner^.into_last()
    assert_true(Bool(final_owner))
    assert_true(not ending_weak.upgrade())
    assert_equal(final_owner.value().value(), 23)
    _ = final_owner^
    assert_equal(ending_memory.usage().active, 0)

    def initial_int(index: Int) raises MemoryError -> Int:
        return 7

    var ending_pool = SlotPool[Int](1, initial_int)
    var pooled_int = ending_pool.try_checkout().share()
    var last_int = pooled_int^.into_last()
    var unique_int = last_int.take()
    unique_int.value() = 8
    _ = unique_int^
    var next_int = ending_pool.try_checkout()
    assert_equal(next_int.value(), 8)
    _ = next_int^
    assert_equal(ending_pool.usage().active, 0)

    def factory(index: Int) raises MemoryError {count} -> Probe:
        return Probe(count, index)

    var pool = SlotPool[Probe](1, factory)
    var other_pool = pool.try_clone()
    var pooled = pool.try_checkout().share()
    var pooled_weak = pooled.downgrade()
    _ = pool^
    assert_equal(drops, 2)
    assert_true(not other_pool.usage().closed)
    _ = other_pool^
    assert_equal(drops, 2)
    _ = pooled^
    assert_equal(drops, 3)
    assert_true(not pooled_weak.upgrade())
    _ = count


def verify_unwrap_and_diagnostics() raises:
    var memory = PreparedMemory(1, 512)
    var value = memory.reserve[Int]().initialize(37).share()
    var alias = value.try_clone()
    var weak = value.downgrade()
    var missing, retained = value^.try_unwrap()
    assert_true(not missing)
    assert_equal(retained.value().value(), 37)
    assert_equal(alias.value(), 37)
    _ = alias^
    var sole = retained.take()
    var extracted, missing_owner = sole^.try_unwrap()
    assert_equal(extracted.take(), 37)
    assert_true(not missing_owner)
    assert_true(not weak.upgrade())
    assert_equal(memory.usage().active, 0)
    var shared = memory.reserve[Int]().initialize(52).share()
    var observed = shared.downgrade()
    var extra = shared.try_clone()
    var no_unique, preserved = shared^.try_into_unique()
    assert_true(not no_unique)
    assert_equal(preserved.value().value(), 52)
    assert_equal(extra.value(), 52)
    _ = extra^
    var only = preserved.take()
    var unique, no_alias = only^.try_into_unique()
    assert_true(Bool(unique))
    assert_true(not no_alias)
    assert_true(not observed.upgrade())
    assert_equal(memory.usage().retained_payload, 0)
    var exclusive = unique.take()
    var reshared = exclusive^.share()
    var upgraded = observed.upgrade()
    assert_equal(upgraded.value().value(), 52)
    _ = upgraded^
    _ = reshared^
    assert_true(not observed.upgrade())
    assert_equal(memory.usage().active, 0)
    var reason = MemoryError(
        MemoryError.CapacityExceeded, 7, 3, resource=2, control=True
    )
    assert_equal(reason.resource, 2)
    assert_true(reason.control)
    assert_equal(reason.requested, 7)
    assert_equal(reason.available, 3)
    var keyed = MemoryError(MemoryError.ConstructionMissingKey, key=UInt64.max)
    assert_equal(keyed.key, UInt64.max)
    var regional = MemoryError(MemoryError.Exhausted, 19, region=73)
    assert_equal(regional.region, 73)
    assert_equal(memory.usage().rejected(MemoryError.Exhausted), 0)


def verify_nonblocking_pool() raises:
    var pool = SlotPool[Int](1, init_value)
    var held_gate = _Gate(pool._unsafe_memory._unsafe_header)
    var busy = False
    try:
        _ = pool.try_checkout_nonblocking()
    except error:
        busy = error.code == MemoryError.Busy
    _ = held_gate^
    assert_true(busy)
    var held = pool.try_checkout_nonblocking()
    assert_equal(held.value(), 10)
    var full = False
    try:
        _ = pool.try_checkout_nonblocking()
    except error:
        full = error.code == MemoryError.NoSlot
    assert_true(full)
    _ = held^
    var reused = pool.try_checkout_nonblocking()
    assert_equal(reused.value(), 10)
    _ = reused^
    pool.close()
    var closed = False
    try:
        _ = pool.try_checkout_nonblocking()
    except error:
        closed = error.code == MemoryError.Closed
    assert_true(closed)


def main() raises:
    verify_nonblocking_pool()
    verify_unwrap_and_diagnostics()
    verify_pool_validation()
    verify_closed_pool_retirement()
    verify_usage_snapshots()
    verify_weak_slots()
    var memory = PreparedMemory(1, 512)
    var drops = 0
    try:
        var held = memory.reserve[Probe]().initialize(
            Probe(
                Pointer[Int, MutUnsafeUntrackedOrigin](
                    unsafe_from_address=Int(Pointer(to=drops))
                ),
                7,
            )
        )
        assert_equal(memory.usage().active, 1)
        assert_equal(held.value().value, 7)
        var shared = held^.share()
        var second = shared.try_clone()
        assert_equal(second.value().value, 7)
        var refused = False
        try:
            _ = memory.reserve[Int]()
        except error:
            assert_equal(error.code, MemoryError.NoSlot)
            refused = True
        assert_true(refused)
        assert_equal(drops, 0)
        _ = shared
        _ = second
    except _:
        raise Error("unexpected memory failure")
    assert_equal(drops, 1)
    assert_equal(memory.usage().active, 0)
    var next = memory.reserve[Int]().initialize(9)
    assert_equal(next.value(), 9)
    var survives = produced()
    assert_equal(survives.value(), 17)
    var pool = SlotPool[Int](2, init_value)
    var cell = pool.try_checkout()
    assert_equal(cell.value(), 10)
    var address = cell.address()
    _ = cell
    var again = pool.try_checkout()
    assert_equal(again.address(), address)
    assert_equal(again.value(), 10)
    _ = again
    var arena = PreparedMemory(4, 16, 64)
    var bytes = arena.allocate_bytes(129, 64)
    assert_equal(len(bytes), 129)
    assert_equal(bytes.address() % 64, 0)
    assert_equal(arena.usage().active_backing, 192)
    assert_equal(bytes.get(128), 0)
    bytes.fill(9)
    assert_equal(bytes.get(128), 9)
    var scalar = arena.reserve[Int]().initialize(1)
    var refused_bytes = False
    try:
        _ = arena.reserve[Int]()
    except error:
        assert_equal(error.code, MemoryError.NoSlot)
        refused_bytes = True
    assert_true(refused_bytes)
    assert_equal(arena.usage().rejected(MemoryError.NoSlot), 1)
    _ = scalar
    _ = bytes
    assert_equal(arena.usage().active_backing, 0)
    var reused = arena.allocate_bytes(256)
    assert_equal(reused.get(128), 0)
    assert_equal(arena.usage().peak_backing, 256)
    _ = reused
    var limited = PreparedMemory(1, 512, owner_limit=2)
    var shared_limit = limited.reserve[Int]().initialize(2).share()
    var refused_share = False
    try:
        _ = shared_limit.try_clone()
    except error:
        assert_equal(error.code, MemoryError.OwnerLimit)
        refused_share = True
    assert_true(refused_share)
    assert_equal(limited.usage().rejected(MemoryError.OwnerLimit), 1)
    _ = shared_limit
    assert_equal(limited.usage().active, 0)
    var rollback_count = 0
    var count_pointer = Pointer[Int, MutUnsafeUntrackedOrigin](
        unsafe_from_address=Int(Pointer(to=rollback_count))
    )

    def fail_factory(index: Int) raises MemoryError {count_pointer} -> Probe:
        if index == 2:
            raise MemoryError(MemoryError.NoSlot)
        return Probe(count_pointer, index)

    try:
        _ = SlotPool[Probe](4, fail_factory)
    except error:
        assert_equal(error.code, MemoryError.NoSlot)
    assert_equal(rollback_count, 2)
    var bundle = PreparedMemory(1, 512)
    var refused_pair = False
    try:
        pair(bundle)
    except error:
        assert_equal(error.code, MemoryError.NoSlot)
        refused_pair = True
    assert_true(refused_pair)
    assert_equal(bundle.usage().active, 0)
    var ready = PreparedMemory(1, 512, bounded=False)
    var preseal = ready.reserve[Int]()
    ready.seal()
    var refused_seal = False
    try:
        _ = ready.reserve[Int]()
    except error:
        assert_equal(error.code, MemoryError.Sealed)
        refused_seal = True
    assert_true(refused_seal)
    var initialized = preseal^.initialize(19)
    assert_equal(initialized.value(), 19)
    var fragment = PreparedMemory(4, 64)
    var f0 = fragment.reserve[Int]().initialize(0)
    var f1 = fragment.reserve[Int]().initialize(1)
    var f2 = fragment.reserve[Int]().initialize(2)
    var f3 = fragment.reserve[Int]().initialize(3)
    _ = f1
    _ = f3
    var refused_fragment = False
    try:
        _ = fragment.allocate_bytes(128)
    except error:
        assert_equal(error.code, MemoryError.NoSlot)
        refused_fragment = True
    assert_true(refused_fragment)
    _ = f0
    _ = f2
    assert_equal(fragment.usage().active, 0)
    var extracted_drops = 0
    var extraction = PreparedMemory(1, 512)
    var extraction_pointer = Pointer[Int, MutUnsafeUntrackedOrigin](
        unsafe_from_address=Int(Pointer(to=extracted_drops))
    )
    var last_owner = (
        extraction.reserve[Probe]()
        .initialize(Probe(extraction_pointer, 42))
        .share()
    )
    var last_alias = last_owner.try_clone()
    var premature = last_owner^.into_inner()
    assert_true(not premature)
    var transferred = False
    if case .some(var value) = last_alias^.into_inner():
        assert_equal(value.value, 42)
        assert_equal(extracted_drops, 0)
        _ = value
        transferred = True
    assert_true(transferred)
    assert_equal(extracted_drops, 1)
    assert_equal(extraction.usage().active, 0)
    var pooled_shared = pool.try_checkout().share()
    var pooled_extraction = pooled_shared^.into_inner()
    assert_true(not pooled_extraction)
    var preserved = pool.try_checkout()
    assert_equal(preserved.value(), 10)
    var reentrant_refusals = 0
    var reentrant_memory = PreparedMemory(1, 512)
    var reentrant_pointer = Pointer[Int, MutUnsafeUntrackedOrigin](
        unsafe_from_address=Int(Pointer(to=reentrant_refusals))
    )
    var reentrant = reentrant_memory.reserve[Reenter]().initialize(
        Reenter(reentrant_memory.try_clone(), reentrant_pointer)
    )
    _ = reentrant
    assert_equal(reentrant_refusals, 1)
    assert_equal(reentrant_memory.usage().active, 0)
    var after_reentry = reentrant_memory.reserve[Int]().initialize(6)
    assert_equal(after_reentry.value(), 6)
    print("memory ownership passed")
