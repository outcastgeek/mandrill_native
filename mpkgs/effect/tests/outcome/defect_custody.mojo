from std.testing import assert_equal, assert_true
from effect.core.outcome import (
    FailureReason,
    PrimaryOutcome,
    CleanupFailure,
    CleanupCustody,
    CleanupRecord,
    ReadyCleanup,
    Finalization,
    ErrorMapAdmission,
    FailurePolicy,
    Refusal,
    ProviderFailure,
    classify,
)
from effect.core.defect import Defect, LibraryDefect
from effect.memory.storage import PreparedMemory
from effect.memory.storage import MemoryError


@fieldwise_init
struct ErrorValue(Movable):
    var defect: Defect


struct Policy(FailurePolicy):
    comptime E = ErrorValue

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> Self.E:
        return ErrorValue(Defect.static_message("refused"))

    def interruption(self) -> Self.E:
        return ErrorValue(Defect.static_message("interrupted"))

    def provider_failure(self, reason: ProviderFailure) -> Self.E:
        return ErrorValue(Defect.static_message("provider"))

    def defect(self, var reason: Defect) -> Self.E:
        return ErrorValue(reason^)

    def finalization(self, var reason: Finalization[Self.E]) -> Self.E:
        _ = reason^
        return ErrorValue(Defect.static_message("finalized"))


def mapped(var value: Int) -> Int:
    return value + 1


def copy_int(value: Int) raises MemoryError -> Int:
    return value


def main() raises:
    var memory = PreparedMemory(4, 512)
    var cleanup_storage = PreparedMemory(2, 512)
    var text = Defect.from_io_string(
        String("exact owned I/O diagnostic"), memory
    )
    var before = memory.usage().attempts
    var reason = FailureReason[ErrorValue].defected(text^)
    var retained = classify[Policy](reason^, Policy())
    assert_equal(memory.usage().attempts, before)
    assert_equal(retained.defect.message(), "exact owned I/O diagnostic")
    assert_true(
        retained.defect.kind().reason.value() == LibraryDefect.ExternalIoFailure
    )
    _ = retained^
    assert_equal(memory.usage().active, 0)

    var primary = Defect.from_string(String("primary dynamic defect"), memory)
    var secondary = Defect.from_string(
        String("secondary dynamic defect"), memory
    )
    var cleanups = CleanupCustody[Int]()
    cleanups.append(
        ReadyCleanup[Int](
            cleanup_storage.reserve[CleanupRecord[Int]](),
            CleanupFailure[Int].defect(secondary^),
        )
    )
    var combined = FailureReason[Int].finalization_failed(
        Finalization[Int](
            primary=PrimaryOutcome[Int].defected(primary^),
            transferred_cleanups=cleanups^,
        )
    )
    var target = ErrorMapAdmission[Int, 1](cleanup_storage)
    var rewritten: FailureReason[Int]
    try:
        rewritten = combined^.map_error[Int, mapped, 1](target)
    except refused:
        _ = refused^
        raise Error("admitted mapping refused")
    var details: Optional[Finalization[Int]] = None
    try:
        _ = rewritten^.into_primary()
    except report:
        details = report^
    var report = details.take()
    var complete_primary, complete_cleanups = report^._take_parts()
    var primary_reason = complete_primary^.into_reason()
    var first_defect: Defect
    try:
        first_defect = primary_reason.take().take_defect()
    except reason:
        _ = reason^
        raise Error("primary defect was lost")
    assert_equal(first_defect.message(), "primary dynamic defect")
    _ = first_defect^
    var cleanup = complete_cleanups.pop()
    var cleanup_reason = cleanup.take().into_reason()
    var second_defect: Defect
    try:
        second_defect = cleanup_reason^.take_defect()
    except reason:
        _ = reason^
        raise Error("cleanup defect was lost")
    assert_equal(second_defect.message(), "secondary dynamic defect")
    _ = second_defect^
    _ = complete_cleanups^
    _ = target^
    assert_equal(memory.usage().active, 0)
    assert_equal(cleanup_storage.usage().active, 0)
    var limited = PreparedMemory(2, 256, owner_limit=5)
    var limited_defect = Defect.from_string(
        String("owner-limited diagnostic"), limited
    )
    var original = FailureReason[Int].defected(limited_defect^)
    var no_cleanup = ErrorMapAdmission[Int, 0](cleanup_storage)
    var retained_reason = original.try_clone_target_with[
        ErrorMapAdmission[Int, 0]
    ](copy_int, no_cleanup)
    var denied = False
    try:
        _ = original.try_clone_target_with[ErrorMapAdmission[Int, 0]](
            copy_int, no_cleanup
        )
    except error:
        denied = error.code == MemoryError.OwnerLimit
    assert_true(denied)
    _ = retained_reason^
    var retry = original.try_clone_target_with[ErrorMapAdmission[Int, 0]](
        copy_int, no_cleanup
    )
    _ = retry^
    var actual: Defect
    try:
        actual = original^.take_defect()
    except reason:
        _ = reason^
        raise Error("owner refusal changed original defect")
    assert_equal(actual.message(), "owner-limited diagnostic")
    _ = actual^
    assert_equal(limited.usage().active, 0)
    print(
        "Defect custody: consuming exhaustive policy retains exact owner,"
        " primary and cleanup mapping preserve dynamic diagnostics without new"
        " admission"
    )
