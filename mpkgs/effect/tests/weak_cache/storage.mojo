"""Prepared weak-cache defaults and independent association/retirement backing."""
from std.testing import assert_equal, assert_true
from effect.cache.weak.storage import (
    PreparedWeakCacheCapacity,
    PreparedWeakCacheStorage,
)
from effect.cache.weak.construction import loader_demand_for
from effect.cache.policy import CacheCapacity
from effect.memory.storage import MemoryPlan, MemoryError
from support import Services


def capacity_derivation() raises:
    var selected = PreparedWeakCacheCapacity(3, 2, 4, 5, 6)
    var cache = selected.cache()
    assert_true(cache.retention == CacheCapacity.no_retention())
    assert_equal(cache.active, 2)
    assert_equal(cache.lookups, 4)
    assert_equal(cache.diagnostics, 5)
    assert_equal(cache.observers, 6)
    assert_equal(cache.keys, 9)
    assert_equal(cache.entries, 5)
    assert_equal(cache.values, 5)
    assert_equal(cache.errors, 77)
    assert_equal(cache.cleanup_outcomes, 11)
    assert_equal(cache.maintenance_outcomes, 4)
    assert_equal(cache.cleanup_entries, 5)
    var invalid = False
    try:
        _ = PreparedWeakCacheCapacity(-1, 1, 1, 1, 1).cache()
    except error:
        invalid = error.code == MemoryError.InvalidRange
    assert_true(invalid)
    var overflow = False
    try:
        _ = PreparedWeakCacheCapacity(Int.max, 1, 1, 1, 1).cache()
    except error:
        overflow = error.code == MemoryError.ArithmeticOverflow
    assert_true(overflow)


def independent_domains() raises:
    comptime Storage = PreparedWeakCacheStorage[Int, Int, Int]
    var capacity = PreparedWeakCacheCapacity(3, 2, 4, 5, 6)
    var demand = loader_demand_for[Int, Int, Int, Services]()
    var plan = MemoryPlan(16 * 1024 * 1024)
    var before = plan.assigned()
    var storage = Storage.prepare(plan, capacity, demand)
    assert_equal(
        plan.assigned() - before, Storage.storage_bytes(capacity, demand)
    )
    assert_equal(
        storage.cache.payloads.loader.usage().capacity,
        demand.cells(capacity.active),
    )
    var alias = storage.try_clone()
    var cache, associations, retirement, active = alias^.take_parts()
    assert_equal(active, 2)
    var rows = associations.try_checkout()
    assert_equal(rows.value().capacity(), 3)
    assert_equal(len(rows.value()), 0)
    var refused = False
    try:
        _ = storage.associations.try_checkout()
    except error:
        refused = error.code == MemoryError.NoSlot
    assert_true(refused)
    var retired = retirement.try_checkout()
    assert_equal(retired.value().capacity(), 3)
    _ = retired^
    _ = rows^
    var reused = storage.associations.try_checkout()
    assert_equal(len(reused.value()), 0)
    _ = reused^
    _ = cache^
    var explicit_capacity = capacity.cache()
    before = plan.assigned()
    var explicit = Storage.prepare_with_cache(
        plan, 1, explicit_capacity, demand
    )
    assert_equal(
        plan.assigned() - before,
        Storage.storage_bytes_with_cache(1, explicit_capacity, demand),
    )
    var explicit_rows = explicit.associations.try_checkout()
    assert_equal(explicit_rows.value().capacity(), 1)
    explicit_capacity.retention = CacheCapacity.bounded(1)
    var unsupported = False
    try:
        _ = Storage.storage_bytes_with_cache(1, explicit_capacity, demand)
    except error:
        unsupported = error.code == MemoryError.UnsupportedRunContract
    assert_true(unsupported)


def main() raises:
    capacity_derivation()
    independent_domains()
    print(
        "WeakCache prepared capacity and physical association/retirement"
        " domains: PASS"
    )
