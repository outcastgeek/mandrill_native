from std.testing import assert_equal, assert_true
from std.collections import Array
from effect.memory.storage import PreparedMemory
from effect.core.outcome import FailureReason, Finalization, ErrorMapAdmission
from map_reasons import (
    Owned,
    Expanded,
    source,
    small,
    large,
    succeeded,
    defect_code,
    interrupted,
    refused,
    provider,
)


def main() raises:
    var memory = PreparedMemory(2, 512)
    var target_memory = PreparedMemory(2, 512)
    var target = ErrorMapAdmission[Expanded, 2](target_memory)
    var prefix = 1000
    var calls = 0

    def mapper(var value: Owned) {imm prefix, mut calls} -> Expanded:
        calls += 1
        return Expanded(prefix + value.value, Array[UInt64, 16](fill=13))

    var original = source(memory)
    var mapped: Optional[FailureReason[Expanded]]
    try:
        mapped = original^.map_error_target_with[
            ErrorMapAdmission[Expanded, 2]
        ](mapper, target)
    except refused_map:
        _ = refused_map^
        raise Error("admitted captured mapping refused")
    assert_equal(calls, 3)
    assert_equal(memory.usage().active, 0)
    var report: Optional[Finalization[Expanded]] = None
    try:
        _ = mapped.take().into_primary()
    except details:
        report = details^
    var details = report.take()
    assert_equal(
        details.primary.visit[Int](
            succeeded, large, defect_code, interrupted, refused, provider
        ),
        1013,
    )
    var first = details.cleanups.pop()
    var second = details.cleanups.pop()
    assert_equal(
        first.take().visit[Int](
            large, defect_code, interrupted, refused, provider
        ),
        1017,
    )
    assert_equal(
        second.take().visit[Int](
            large, defect_code, interrupted, refused, provider
        ),
        1019,
    )
    _ = details^
    assert_equal(target_memory.usage().active, 0)
    var insufficient = ErrorMapAdmission[Expanded, 0](target_memory)
    var unchanged = source(memory)
    var retained: Optional[FailureReason[Owned]] = None
    try:
        _ = unchanged^.map_error_with[Expanded, 0](mapper, insufficient)
    except refusal:
        retained = refusal^.take_source()
    assert_true(Bool(retained))
    assert_equal(calls, 3)
    assert_equal(retained.value().cleanup_count(), 2)
    _ = retained^
    var same = source(memory)

    def same_mapper(var value: Owned) {mut calls} -> Owned:
        calls += 1
        return Owned(value.value + 1)

    var before = memory.usage().attempts
    var reused = same^._map_error_reusing_with(same_mapper)
    assert_equal(calls, 6)
    assert_equal(memory.usage().attempts, before)
    _ = reused^
    assert_equal(memory.usage().active, 0)
    print(
        "captured reason mapping: complete primary/cleanup, no callbacks on"
        " refusal and same-E cell reuse passed"
    )
