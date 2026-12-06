"""Prepared dependency cells retain ordered move-only identities through their last owner."""
from std.testing import assert_equal, assert_true, assert_false
from effect.cache.dependency.prepared_values import (
    PreparedDependencyPool,
    PreparedDependencyWriter,
    PreparedDependencies,
    PreparedDependencyValue,
)
from effect.cache.shared import SharedValue
from effect.cache.dependency.prepared_storage import (
    PreparedDependencyStorage,
    PreparedDependencyPayloadIndex,
)
from effect.cache.dependency.policy import (
    DependencyCachePolicy,
    DependencyCacheCoalescingPolicy,
    PreparedDependencyPolicy,
    DependencyEqual,
    DependencyFailurePolicy,
)
from effect.cache.dependency.values import DependencyValue
from effect.cache.dependency.errors import DependencyCacheError
from effect.cache.config import CacheConfig, CacheOptions
from effect.cache.policy import (
    CacheCapacity,
    CachePolicy,
    CacheTtl,
    CacheAdmission,
)
from effect.cache.prepared import PreparedCacheCapacity
from effect.cache.loader_layout import CacheLoaderDemand
from effect.memory.layout import MemoryLayout
from effect.memory.storage import (
    MemoryPlan,
    PreparedMemory,
    SlotLease,
    MemoryError,
)


def number(value: Int) -> Int:
    return value


def no_writer(pool: PreparedDependencyPool[SlotLease[Int]], code: Int) raises:
    var refused = False
    try:
        _ = pool.try_writer()
    except error:
        refused = error.code == code
    assert_true(refused)


def retained_cells() raises:
    var plan = MemoryPlan(1024 * 1024)
    var payloads = PreparedMemory(3, 128)
    var before = plan.assigned()
    var pool = PreparedDependencyPool[SlotLease[Int]].prepare(plan, 1, 2)
    assert_equal(
        plan.assigned() - before,
        PreparedDependencyPool[SlotLease[Int]].storage_bytes(1, 2),
    )
    var pool_alias = pool.try_clone()
    var writer = pool.try_writer()
    assert_true(pool.accepts(writer))
    assert_true(pool_alias.accepts(writer))
    var first_id = writer.id()
    assert_true(Bool(first_id))
    no_writer(pool, MemoryError.NoSlot)
    writer.push(payloads.reserve[Int]().initialize(7))
    writer.push(payloads.reserve[Int]().initialize(11))
    var dependencies = writer^.finish()
    assert_equal(len(dependencies), 2)
    assert_equal(dependencies.as_slice()[0].value(), 7)
    assert_equal(dependencies.as_span()[1].value(), 11)
    var retained = dependencies.try_clone()
    _ = dependencies^
    no_writer(pool, MemoryError.NoSlot)
    assert_equal(payloads.usage().active, 2)
    _ = retained^
    assert_equal(payloads.usage().active, 0)
    var reused = pool.try_writer()
    assert_true(reused.id().value() != first_id.value())
    reused.push(payloads.reserve[Int]().initialize(13))
    _ = reused^
    assert_equal(payloads.usage().active, 0)
    var overflow = pool.try_writer()
    overflow.push(payloads.reserve[Int]().initialize(17))
    overflow.push(payloads.reserve[Int]().initialize(19))
    for value in [23, 29]:
        var refused = False
        try:
            overflow.push(payloads.reserve[Int]().initialize(value))
        except error:
            refused = error.code == MemoryError.NoSlot
        assert_true(refused)
    assert_equal(overflow.maximum, 2)
    assert_equal(overflow.observed, 4)
    var refused_finish = False
    try:
        _ = overflow^.finish()
    except error:
        refused_finish = error.code == MemoryError.NoSlot
    assert_true(refused_finish)
    assert_equal(payloads.usage().active, 0)
    var final_writer = pool.try_writer()
    final_writer.push(payloads.reserve[Int]().initialize(31))
    var escaped = final_writer^.finish()
    pool.close()
    no_writer(pool_alias, MemoryError.Closed)
    assert_equal(escaped.as_span()[0].value(), 31)
    _ = pool^
    _ = pool_alias^
    assert_equal(escaped.as_slice()[0].value(), 31)
    _ = escaped^
    assert_equal(payloads.usage().active, 0)


def identities_and_payload() raises:
    var plan = MemoryPlan(1024 * 1024)
    var memory = PreparedMemory(4, 512)
    var pool = PreparedDependencyPool[Int].prepare(plan, 1, 0)
    var other = PreparedDependencyPool[Int].prepare(plan, 1, 0)
    var writer = pool.try_writer()
    assert_false(other.accepts(writer))
    var dependencies = writer^.finish()
    assert_equal(len(dependencies), 0)
    var value = PreparedDependencyValue[Int, Int](
        SharedValue[Int].prepare(memory, 41), dependencies^
    )
    var alias = value.try_clone()
    _ = value^
    assert_equal(alias.value.with_value(number), 41)
    assert_equal(len(alias.dependencies.as_slice()), 0)
    _ = alias^
    var logical = pool^.with_logical_width_errors()
    assert_true(logical.logical_width)
    var empty_writer = logical.try_writer()
    _ = empty_writer^
    logical.close()
    other.close()
    assert_equal(memory.usage().active, 0)
    var empty = PreparedDependencyPool[Int].prepare(plan, 0, 1)
    var refused = False
    try:
        _ = empty.try_writer()
    except error:
        refused = error.code == MemoryError.NoSlot
    assert_true(refused)
    for slots, identities in [(-1, 1), (1, -1)]:
        var invalid = False
        try:
            _ = PreparedDependencyPool[Int].storage_bytes(slots, identities)
        except error:
            invalid = error.code == MemoryError.InvalidRange
        assert_true(invalid)


def equal_number(left: Int, right: Int) -> Bool:
    return left == right


def expected_failure(error: Int) -> Bool:
    return error == 9


def captured_equal(offset: Int, left: Int, right: Int) -> Bool:
    return left + offset == right + offset


def captured_failure(expected: Int, error: Int) -> Bool:
    return error == expected


def wrapped_failure(error: DependencyCacheError[Int]) -> Bool:
    return error.with_load(expected_failure).or_else(False)


def policy_specializations() raises:
    comptime Error = DependencyCacheError[Int]
    comptime Ordinary = DependencyValue[Int, Int]
    comptime Prepared = PreparedDependencyValue[Int, Int]
    var controls = PreparedMemory(32, 4096)
    var selected = DependencyCachePolicy[Int, Int, Int, Int].functions(
        1,
        1,
        2,
        equal_number,
        equal_number,
        expected_failure,
        CacheTtl[Ordinary, Error].fixed(),
    )
    var config, options, equality, maximum = selected^.into_cache_parts(
        controls
    )
    assert_equal(maximum, 2)
    assert_true(config.equal(3, 3))
    assert_true(config.cache_failure(Error.load(9)))
    assert_false(
        config.cache_failure(Error.memory(MemoryError(MemoryError.NoSlot)))
    )
    assert_true(equality.equal(4, 4))
    var coalescing = DependencyCacheCoalescingPolicy[Int, Int].functions(
        1, 2, equal_number, equal_number
    )
    var transient, transient_options, transient_equal, transient_maximum = (
        coalescing^.into_cache_parts[Int, Int](controls)
    )
    assert_equal(transient_maximum, 2)
    assert_false(transient.cache_failure(Error.load(9)))
    assert_true(transient.capacity() == CacheCapacity.no_retention())
    var key_equal = DependencyEqual[Int].captured[Int, captured_equal](
        4, controls
    )
    var failures = DependencyFailurePolicy[Int].captured[Int, captured_failure](
        9, controls
    )
    assert_true(key_equal.equal(5, 5))
    assert_true(failures.cache_failure(9))
    var captured = DependencyCachePolicy[Int, Int, Int, Int](
        1,
        1,
        2,
        key_equal^,
        DependencyEqual[Int].functions(equal_number),
        failures^,
        CacheTtl[Ordinary, Error].fixed(),
    )
    var captured_config, captured_options, captured_dependencies, captured_maximum = captured^.into_cache_parts(
        controls
    )
    assert_true(captured_config.cache_failure(Error.load(9)))
    var prepared = PreparedDependencyPolicy[Int, Int, Int, Int](
        CacheConfig(
            CachePolicy[Int, Error].functions(
                CacheCapacity.bounded(1), equal_number, wrapped_failure
            ),
            None,
        ),
        CacheOptions(
            CacheTtl[Prepared, Error].fixed(), CacheAdmission[Error].unbounded()
        ),
        DependencyEqual[Int].functions(equal_number),
    )
    var prepared_config, prepared_options, prepared_equal = (
        prepared^.into_cache_parts()
    )
    assert_true(prepared_config.cache_failure(Error.load(9)))
    assert_true(prepared_equal.equal(7, 7))
    assert_true(transient_equal.equal(5, 5))
    assert_true(captured_dependencies.equal(6, 6))
    assert_equal(captured_maximum, 2)
    _ = options^
    _ = transient_options^
    _ = captured_options^
    _ = prepared_options^


def cache_storage_specialization() raises:
    comptime Storage = PreparedDependencyStorage[Int, Int, Int, Int]
    var plan = MemoryPlan(4 * 1024 * 1024)
    var capacity = PreparedCacheCapacity(
        CacheCapacity.bounded(1), 1, 1, 1, 1, 2, 2, 2, 2, 2, 2, 0
    )
    # This fixture admits physical inventory only. Service-specific loader
    # layout is supplied by the real driver in constructor integration.
    var demand = CacheLoaderDemand(MemoryLayout.of[Int](), 20)
    var before = plan.assigned()
    var backing = Storage.prepare(plan, capacity, 1, demand)
    assert_equal(
        plan.assigned() - before, Storage.storage_bytes(capacity, 1, demand)
    )
    var index: PreparedDependencyPayloadIndex[
        Int, Int, Int, Int
    ] = backing.cache.index.try_clone()
    _ = index^
    var alias = backing.try_clone()
    var reservation = alias.reserve_value()
    var refused = False
    try:
        _ = backing.reserve_value()
    except error:
        refused = error.code == MemoryError.NoSlot
    assert_true(refused)
    var shared = reservation^.publish(53)
    var retained = shared.try_clone()
    _ = shared^
    assert_equal(alias.values._memory.usage().active, 1)
    assert_equal(
        backing.cache.payloads.outcomes.values._memory.usage().active, 0
    )
    _ = retained^
    var reused = backing.reserve_value()
    _ = reused^
    assert_equal(alias.values._memory.usage().active, 0)
    var bad = False
    try:
        _ = Storage.storage_bytes(capacity, 0, demand)
    except error:
        bad = error.code == MemoryError.InvalidRange
    assert_true(bad)
    var transferred_cache, transferred_values = alias^.take_parts()
    assert_equal(transferred_values._memory.usage().active, 0)
    _ = transferred_cache^


def main() raises:
    retained_cells()
    identities_and_payload()
    policy_specializations()
    cache_storage_specialization()
    print(
        "DependencyCache prepared dependency ownership and writer bounds: PASS"
    )
