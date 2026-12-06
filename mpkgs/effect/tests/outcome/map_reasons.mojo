from effect.memory.storage import PreparedMemory, MemoryError
from effect.core.outcome import (
    CleanupRecord,
    ReadyCleanup,
    CleanupFailure,
    Defect,
    ErrorMapAdmission,
    FailureReason,
    Finalization,
    PrimaryOutcome,
    ProviderFailure,
    Refusal,
)
from std.collections import Array
from std.testing import assert_equal, assert_true


@fieldwise_init
struct Owned(Movable):
    var value: Int


@fieldwise_init
struct Expanded(Movable):
    var value: Int
    var payload: Array[UInt64, 16]


def expand(var value: Owned) -> Expanded:
    return Expanded(value.value + 1000, Array[UInt64, 16](fill=13))


def small(value: Owned) -> Int:
    return value.value


def large(value: Expanded) -> Int:
    return value.value


def succeeded() -> Int:
    return 0


def defect_code(value: Defect) -> Int:
    return value.code


def interrupted() -> Int:
    return -1


def refused(value: Refusal) -> Int:
    return value.code


def provider(value: ProviderFailure) -> Int:
    return value.code


def source(memory: PreparedMemory) raises MemoryError -> FailureReason[Owned]:
    var first = memory.reserve[CleanupRecord[Owned]]()
    var second = memory.reserve[CleanupRecord[Owned]]()
    var report = Finalization[Owned](
        PrimaryOutcome[Owned].failed(Owned(13)),
        ReadyCleanup[Owned](first^, CleanupFailure[Owned].failure(Owned(17))),
    )
    report.append_cleanup(
        ReadyCleanup[Owned](second^, CleanupFailure[Owned].failure(Owned(19)))
    )
    return FailureReason[Owned].finalization_failed(report^)


def main() raises:
    var input_memory = PreparedMemory(2, 512)
    var target_memory = PreparedMemory(2, 512)
    # Target storage exists before source callbacks/cleanup can produce errors.
    var target = ErrorMapAdmission[Expanded, 2](target_memory)
    var original = source(input_memory)
    var before = target_memory.usage().attempts
    var mapped: Optional[FailureReason[Expanded]] = None
    try:
        mapped = original^.map_error[Expanded, expand, 2](target)
    except refused_map:
        _ = refused_map
    assert_true(mapped)
    assert_equal(input_memory.usage().active, 0)
    assert_equal(target_memory.usage().attempts, before)
    var retained: Optional[Finalization[Expanded]] = None
    try:
        _ = mapped.take().into_primary()
    except details:
        retained = details^
    var report = retained.take()
    assert_equal(
        report.primary.visit[Int](
            succeeded, large, defect_code, interrupted, refused, provider
        ),
        1013,
    )
    var first = report.cleanups.pop()
    var second = report.cleanups.pop()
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
    assert_equal(target_memory.usage().active, 0)

    var limited_memory = PreparedMemory(1, 512)
    var limited = ErrorMapAdmission[Expanded, 1](limited_memory)
    var untouched = source(input_memory)
    var refused_source: Optional[FailureReason[Owned]] = None
    try:
        _ = untouched^.map_error[Expanded, expand, 1](limited)
    except refused_map:
        refused_source = refused_map^.take_source()
    assert_true(refused_source)
    var preserved: Optional[Finalization[Owned]] = None
    try:
        _ = refused_source.take().into_primary()
    except details:
        preserved = details^
    var unchanged = preserved.take()
    assert_equal(
        unchanged.primary.visit[Int](
            succeeded, small, defect_code, interrupted, refused, provider
        ),
        13,
    )
    var untouched_first = unchanged.cleanups.pop()
    var untouched_second = unchanged.cleanups.pop()
    assert_equal(
        untouched_first.take().visit[Int](
            small, defect_code, interrupted, refused, provider
        ),
        17,
    )
    assert_equal(
        untouched_second.take().visit[Int](
            small, defect_code, interrupted, refused, provider
        ),
        19,
    )
    assert_equal(limited.available(), 1)
    assert_equal(input_memory.usage().active, 0)

    var empty = PreparedMemory(0, 512)
    var source_calls = 0
    var error_code = 0
    try:
        var impossible = ErrorMapAdmission[Expanded, 2](empty)
        source_calls += 1
        _ = impossible^
    except error:
        error_code = error.code
    assert_equal(error_code, MemoryError.NoSlot)
    assert_equal(source_calls, 0)
    var partial_memory = PreparedMemory(1, 512)
    try:
        var partial = ErrorMapAdmission[Expanded, 2](partial_memory)
        source_calls += 1
        _ = partial^
    except error:
        error_code = error.code
    assert_equal(error_code, MemoryError.NoSlot)
    assert_equal(source_calls, 0)
    assert_equal(partial_memory.usage().active, 0)
    var zero = ErrorMapAdmission[Expanded, 0](empty)
    var mapped_expected: Optional[FailureReason[Expanded]] = None
    try:
        mapped_expected = (
            FailureReason[Owned]
            .expected(Owned(23))
            .map_error[Expanded, expand, 0](zero)
        )
    except error:
        _ = error
    var expected_value = 0
    try:
        var expanded = mapped_expected.take().take_expected()
        expected_value = expanded.value
    except error:
        _ = error
    assert_equal(expected_value, 1023)
    _ = limited^
    assert_equal(limited_memory.usage().active, 0)
    print("admitted error mapping passed")
