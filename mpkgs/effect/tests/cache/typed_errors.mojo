"""Captured typed capacity mapping admits publication before invoking business policy."""
from std.testing import assert_equal, assert_true
from effect.cache.errors import CacheMemoryMapper
from effect.cache.config import CacheConfig, CacheOptions
from effect.cache.policy import (
    CacheCapacity,
    CachePolicy,
    CacheTtl,
    CacheAdmission,
)
from effect.cache.shared import SharedValue
from effect.core.outcome import Defect, LibraryDefect, Outcome, FailureReason
from effect.memory.storage import PreparedMemory, MemoryError, SharedSlot
from effect.time.schedule import Duration


@fieldwise_init
struct DomainError(Movable):
    var code: Int
    var requested: Int
    var available: Int


@fieldwise_init
struct Mapper(Movable, def(MemoryError) -> DomainError):
    var calls: SharedSlot[Int]
    var offset: Int

    def __call__(self, error: MemoryError) -> DomainError:
        self.calls._unsafe_mut_pointer()[] += 1
        return DomainError(
            error.code, error.requested + self.offset, error.available
        )


def facts(value: SharedValue[DomainError]) -> Tuple[Int, Int, Int]:
    return value.with_value(
        lambda (error: DomainError) -> Tuple[Int, Int, Int]: (
            error.code,
            error.requested,
            error.available,
        )
    )


def capacity_error() -> DomainError:
    return DomainError(71, 2, 2)


def captured_capacity(code: SharedSlot[Int]) -> DomainError:
    return DomainError(code.value(), 3, 3)


def policy_roles() raises:
    var unbounded = CacheCapacity.unbounded()
    var bounded = CacheCapacity.bounded(2)
    var disabled = CacheCapacity.no_retention()
    assert_true(not unbounded.maximum())
    assert_equal(bounded.maximum().or_else(0), UInt(2))
    assert_equal(disabled.maximum().or_else(9), UInt(0))
    assert_true(unbounded != bounded)
    assert_true(disabled != unbounded)
    assert_true(bounded == bounded.copy())
    var unlimited = CacheAdmission[DomainError].unbounded().try_clone()
    assert_true(not unlimited.maximum())
    var unbounded_defect = False
    try:
        _ = unlimited.capacity_error()
    except defect:
        unbounded_defect = defect == Defect.library(
            LibraryDefect.MissingInterpreterOutcome
        )
    assert_true(unbounded_defect)
    var fixed = CacheAdmission[DomainError].bounded(2, capacity_error)
    var fixed_alias = fixed.try_clone()
    assert_equal(fixed_alias.maximum().or_else(0), UInt(2))
    assert_equal(fixed_alias.capacity_error().code, 71)
    var controls = PreparedMemory(4, 1024)
    var code = controls.reserve[Int]().initialize(73).share()
    var captured = CacheAdmission[DomainError].captured[
        SharedSlot[Int], captured_capacity
    ](3, code^, controls)
    var captured_alias = captured.try_clone()
    _ = captured^
    assert_equal(captured_alias.maximum().or_else(0), UInt(3))
    assert_equal(captured_alias.capacity_error().code, 73)
    var config = CacheConfig[Int, DomainError](
        CachePolicy[Int, DomainError].functions(
            bounded,
            lambda (left: Int, right: Int) -> Bool: left == right,
            lambda (error: DomainError) -> Bool: error.code == 71,
        ),
        Duration(9),
    )
    var config_alias = config.try_clone()
    assert_true(config_alias.equal(5, 5))
    assert_true(config_alias.cache_failure(capacity_error()))
    var options = CacheOptions[Int, DomainError](
        CacheTtl[Int, DomainError].fixed(Duration(0)), fixed_alias^
    ).try_clone()
    assert_equal(options.admission.maximum().or_else(0), UInt(2))
    var selected = options.ttl.select(
        Outcome[Int, FailureReason[DomainError]].success(4)
    )
    assert_true(selected.is_success())


def main() raises:
    policy_roles()
    var counters = PreparedMemory(1, 128)
    var calls = counters.reserve[Int]().initialize(0).share()
    # One callback owner and one retained published error exhaust this region.
    var controls = PreparedMemory(2, 1024)
    var mapper = CacheMemoryMapper[DomainError].from_error(
        Mapper(calls.try_clone(), 100), controls
    )
    var alias = mapper.try_clone()
    _ = mapper^
    var first = alias.map(MemoryError(MemoryError.ValueTooLarge, 99, 3))
    assert_equal(calls.value(), 1)
    var original = first.visit(
        lambda (defect: Defect) -> Tuple[Int, Int, Int]: (-1, -1, -1), facts
    )
    assert_equal(original, (MemoryError.ValueTooLarge, 199, 3))
    var refused = alias.map(MemoryError(MemoryError.NoSlot, 7, 0))
    assert_equal(calls.value(), 1)
    var actual = refused.visit(
        lambda (defect: Defect) -> Optional[MemoryError]: defect.memory_error(),
        lambda (value: SharedValue[DomainError]) -> Optional[MemoryError]: None,
    )
    assert_true(Bool(actual))
    assert_equal(actual.value().code, MemoryError.NoSlot)
    assert_equal(actual.value().requested, 0)
    assert_equal(actual.value().available, 0)
    _ = first^
    var retry = alias.map(MemoryError(MemoryError.ValueTooLarge, 77, 5))
    assert_equal(calls.value(), 2)
    var retried = retry.visit(
        lambda (defect: Defect) -> Tuple[Int, Int, Int]: (-1, -1, -1), facts
    )
    assert_equal(retried, (MemoryError.ValueTooLarge, 177, 5))
    _ = retry^
    _ = alias^
    assert_equal(controls.usage().active, 0)
