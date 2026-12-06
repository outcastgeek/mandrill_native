"""Prepared provider capacity, driver drain, listener refusal and idle reuse."""
from std.testing import assert_equal, assert_true, assert_false
from effect.memory.storage import MemoryPlan, PreparedMemory, MemoryError
from effect.runtime.admission.errors import (
    AdmissionError,
    PreparedAdmissionError,
)
from effect.runtime.admission.prepared import PreparedProviderAdmission
from effect.runtime.admission.permits import PreparedAdmissionPermit
from effect.runtime.poll import RunContext


def logical_code(error: PreparedAdmissionError) -> Int:
    return error.visit(
        lambda (memory: MemoryError) -> Int: -memory.code,
        lambda (admission: AdmissionError) -> Int: admission.code,
    )


def admit(
    provider: PreparedProviderAdmission,
) raises -> PreparedAdmissionPermit:
    try:
        return provider.admit()
    except:
        raise Error("expected provider admission")


def refused(
    provider: PreparedProviderAdmission, expected: AdmissionError
) raises:
    var before = provider.active()
    var rejected = False
    try:
        var unexpected = provider.admit()
        _ = unexpected^
    except error:
        assert_equal(logical_code(error), expected.code)
        rejected = True
    assert_true(rejected)
    assert_equal(provider.active(), before)


def busy(mut provider: PreparedProviderAdmission) raises:
    var rejected = False
    try:
        provider.reset_idle()
    except error:
        assert_equal(error.code, MemoryError.Busy)
        rejected = True
    assert_true(rejected)


def typed_errors() raises:
    var physical = PreparedAdmissionError.memory(
        MemoryError(MemoryError.ValueTooLarge, 73, 19)
    )
    assert_equal(
        physical.visit(
            lambda (memory: MemoryError) -> Tuple[Int, Int, Int]: (
                memory.code,
                memory.requested,
                memory.available,
            ),
            lambda (admission: AdmissionError) -> Tuple[Int, Int, Int]: (
                -1,
                -1,
                -1,
            ),
        ),
        (MemoryError.ValueTooLarge, 73, 19),
    )
    var unchanged = physical.to_memory_error()
    assert_equal(
        (unchanged.code, unchanged.requested, unchanged.available),
        (MemoryError.ValueTooLarge, 73, 19),
    )
    for code in [
        AdmissionError.Closed,
        AdmissionError.Full,
        AdmissionError.Overflow,
    ]:
        var logical = PreparedAdmissionError.admission(code)
        assert_equal(logical_code(logical), code.code)
        var legacy = logical.to_memory_error()
        var expected = MemoryError.Closed
        if code.code == AdmissionError.Full.code:
            expected = MemoryError.NoSlot
        elif code.code == AdmissionError.Overflow.code:
            expected = MemoryError.ArithmeticOverflow
        assert_equal(legacy.code, expected)
    assert_true(String(AdmissionError.Full).byte_length() > 0)
    assert_true(String(physical).byte_length() > 0)


def selected_preparation() raises:
    var size = PreparedProviderAdmission.nested_storage_bytes(1)
    var backing = PreparedMemory(1, size)
    var held = backing.allocate_bytes(size)
    held.set(0, UInt8(37))
    var rejected = False
    try:
        var unexpected = PreparedProviderAdmission.prepare(backing, 1, 1)
        _ = unexpected^
    except error:
        assert_equal(error.code, MemoryError.NoSlot)
        rejected = True
    assert_true(rejected)
    assert_equal(backing.usage().active, 1)
    assert_equal(held.get(0), UInt8(37))
    _ = held^
    assert_equal(backing.usage().active, 0)

    # This overload retires its local MemoryPlan before returning these owners.
    var provider = PreparedProviderAdmission.prepare(backing, 1, 1)
    var drain = provider.admit_drain()
    assert_equal(backing.usage().active, 1)
    provider.stop_now()
    _ = provider^
    assert_equal(backing.usage().active, 1)
    var context = RunContext()
    assert_true(drain.poll_ready(context))
    _ = drain^
    assert_equal(backing.usage().active, 0)


def main() raises:
    typed_errors()
    selected_preparation()
    assert_true(PreparedProviderAdmission.storage_bytes(1) > 0)
    assert_true(
        PreparedProviderAdmission.storage_bytes(2)
        > PreparedProviderAdmission.storage_bytes(1)
    )
    var plan = MemoryPlan(1024 * 1024)
    var provider = PreparedProviderAdmission.prepare(plan, 1, 1)
    var context = RunContext()
    assert_true(provider.is_open())
    assert_equal(provider.active(), 0)
    var first = admit(provider)
    assert_equal(provider.active(), 1)
    refused(provider, AdmissionError.Full)
    var capacity, driver = first^.split()
    capacity.retire()
    capacity.retire()
    assert_equal(provider.active(), 0)
    var replacement = admit(provider)
    var next_capacity, next_driver = replacement^.split()
    assert_equal(provider.active(), 1)
    var drain = provider.admit_drain()
    assert_false(drain.poll_ready(context))
    var listener_refused = False
    try:
        var unexpected = provider.admit_drain()
        _ = unexpected^
    except error:
        assert_equal(error.code, MemoryError.NoSlot)
        listener_refused = True
    assert_true(listener_refused)
    assert_equal(provider.active(), 1)
    provider.stop_now()
    provider.stop_now()
    assert_false(provider.is_open())
    refused(provider, AdmissionError.Closed)
    assert_false(drain.poll_ready(context))
    next_capacity.retire()
    assert_equal(provider.active(), 0)
    assert_false(drain.poll_ready(context))
    driver.retire()
    driver.retire()
    assert_false(drain.poll_ready(context))
    next_driver.retire()
    assert_true(drain.poll_ready(context))
    assert_true(drain.poll_ready(context))
    busy(provider)
    assert_false(provider.is_open())
    _ = drain^
    var alias = provider.try_clone()
    busy(provider)
    assert_false(provider.is_open())
    _ = alias^
    provider.reset_idle()
    assert_true(provider.is_open())
    assert_equal(provider.active(), 0)
    var retry = admit(provider)
    var final_capacity, final_driver = retry^.split()
    assert_equal(provider.active(), 1)
    final_capacity.retire()
    final_driver.retire()
    assert_equal(provider.active(), 0)
    var reused = provider.admit_drain()
    assert_false(reused.poll_ready(context))
    provider.stop_now()
    assert_true(reused.poll_ready(context))
    _ = reused^
    provider.reset_idle()
    assert_true(provider.is_open())
