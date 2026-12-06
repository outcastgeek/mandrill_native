"""Native entry consumer: typed graph results and bounded runtime admission."""

from std.testing import assert_equal, assert_true
from effect import Effect, Outcome, PreparedMemory
from effect.memory.storage import MemoryError, Reservation
from native import (
    outcome_succeeded,
    NATIVE_SLOTS,
    NativeEnvironment,
    NativeError,
    NativePolicy,
    build_native_program,
    evaluate_native,
    native_layout,
)


def storage() raises MemoryError -> PreparedMemory:
    var layout = native_layout()
    return PreparedMemory(
        NATIVE_SLOTS, layout.size(), max(64, layout.alignment())
    )


def success(var result: Outcome[Int32, NativeError]) raises -> Int32:
    try:
        return result^.take()
    except error:
        raise Error("native graph unexpectedly failed")


def failure(var result: Outcome[Int32, NativeError]) raises -> NativeError:
    try:
        _ = result^.take()
    except error:
        return error^
    raise Error("native graph unexpectedly succeeded")


def typed_results() raises:
    var accepted = NativeEnvironment(storage(), 0)
    var ready: Outcome[Int32, NativeError] = evaluate_native(accepted)
    assert_equal(success(ready^), 1)
    assert_equal(accepted.visits, 1)
    assert_equal(accepted.backing.usage().active, 0)

    var denied = NativeEnvironment(storage(), -7)
    var rejected: Outcome[Int32, NativeError] = evaluate_native(denied)
    var domain = failure(rejected^)
    assert_equal(domain.kind, NativeError.Expected)
    assert_equal(domain.value, -7)
    assert_true(not domain.refusal)
    assert_equal(denied.visits, 1)
    assert_equal(denied.backing.usage().active, 0)


def bounded_runtime_admission() raises:
    var construction = storage()
    var graph: Effect[
        Int32, NativeError, NativeEnvironment
    ] = build_native_program(construction)
    var environment = NativeEnvironment(storage(), 0)
    var held = List[Reservation[Int32]]()
    for _ in range(NATIVE_SLOTS):
        held.append(environment.backing.reserve[Int32]())
    assert_equal(environment.backing.usage().active, NATIVE_SLOTS)

    var rejected: Outcome[Int32, NativeError] = graph.run(
        environment, NativePolicy()
    )
    var admission = failure(rejected^)
    assert_equal(admission.kind, NativeError.Refused)
    assert_equal(environment.visits, 0)
    guard case .some(reason) = admission.refusal^ else:
        raise Error("native admission failure lost refusal facts")
    assert_equal(reason.code, MemoryError.NoSlot)
    assert_equal(environment.backing.usage().active, NATIVE_SLOTS)

    held.clear()
    assert_equal(environment.backing.usage().active, 0)
    var recovered: Outcome[Int32, NativeError] = graph.run(
        environment, NativePolicy()
    )
    assert_equal(success(recovered^), 1)
    assert_equal(environment.visits, 1)
    assert_equal(environment.backing.usage().active, 0)
    _ = graph^
    assert_equal(construction.usage().active, 0)


def main() raises:
    typed_results()
    bounded_runtime_admission()
    # This predicate intentionally projects the richer A/E/R contract to C.
    assert_equal(outcome_succeeded(0), 1)
    assert_equal(outcome_succeeded(7), 0)
    assert_equal(outcome_succeeded(-7), 0)
