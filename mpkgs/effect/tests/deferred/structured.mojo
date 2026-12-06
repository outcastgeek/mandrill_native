from effect.core.computation import Exit
from effect.concurrent.deferred import Deferred, DeferredError
from effect.memory.storage import PreparedMemory
from effect.core.outcome import (
    FailureReason,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
    PrimaryOutcome,
    CleanupFailure,
    CleanupRecord,
    ReadyCleanup,
)
from std.testing import assert_equal


def primary(value: PrimaryOutcome[Int]) -> Int:
    return value.visit(
        lambda () -> Int: 0,
        lambda (error: Int) -> Int: error,
        lambda (error: Defect) -> Int: -error.code,
        lambda () -> Int: -1,
        lambda (error: Refusal) -> Int: -error.code,
        lambda (error: ProviderFailure) -> Int: -error.code,
    )


def cleanup(value: CleanupFailure[Int]) -> Int:
    return value.visit(
        lambda (error: Int) -> Int: error,
        lambda (error: Defect) -> Int: -error.code,
        lambda () -> Int: -1,
        lambda (error: Refusal) -> Int: -error.code,
        lambda (error: ProviderFailure) -> Int: -error.code,
    )


def finalized(value: Finalization[Int]) -> Tuple[Int, Int, Int]:
    var ordered = 0

    def inspect(failure: CleanupFailure[Int]) {mut ordered}:
        ordered = ordered * 100 + cleanup(failure)

    value.cleanups.visit(inspect)
    return (6, primary(value.primary), ordered)


def describe(reason: FailureReason[Int]) -> Tuple[Int, Int, Int]:
    return reason.visit(
        lambda (value: Int) -> Tuple[Int, Int, Int]: (1, value, 0),
        lambda (value: Refusal) -> Tuple[Int, Int, Int]: (
            2,
            value.code,
            value.requested_bytes,
        ),
        lambda () -> Tuple[Int, Int, Int]: (3, 0, 0),
        lambda (value: ProviderFailure) -> Tuple[Int, Int, Int]: (
            4,
            value.provider,
            value.code,
        ),
        lambda (value: Defect) -> Tuple[Int, Int, Int]: (5, value.code, 0),
        finalized,
    )


def succeeded(value: Int) -> Tuple[Int, Int, Int]:
    return (0, value, 0)


def verify(
    memory: PreparedMemory,
    var terminal: Exit[Int, Int],
    expected: Tuple[Int, Int, Int],
) raises:
    var deferred = Deferred[Int, Int].prepare(memory)
    var rejected = deferred.publish_now(terminal^)
    assert_equal(Bool(rejected), False)
    var sharing = deferred.try_share()
    var first = sharing.take()
    var second = first.try_clone()
    assert_equal(first.visit(succeeded, describe), expected)
    assert_equal(second.visit(succeeded, describe), expected)
    var duplicate = deferred.publish_now(
        Exit[Int, Int].failure(
            FailureReason[Int].defected(Defect(97, "duplicate"))
        )
    )
    var original_duplicate = duplicate.take()
    assert_equal(original_duplicate.visit(succeeded, describe), (5, 97, 0))
    _ = first^
    _ = second^
    var owned = deferred.try_take_owned()
    var original = owned.take()
    assert_equal(original.visit(succeeded, describe), expected)


def main() raises:
    var memory = PreparedMemory(1, 512)
    verify(
        memory,
        Exit[Int, Int].failure(FailureReason[Int].interrupted()),
        (3, 0, 0),
    )
    verify(
        memory,
        Exit[Int, Int].failure(
            FailureReason[Int].defected(Defect(91, "retained defect"))
        ),
        (5, 91, 0),
    )
    var cleanup_storage = PreparedMemory(2, 512)
    var first = cleanup_storage.reserve[CleanupRecord[Int]]()
    var second = cleanup_storage.reserve[CleanupRecord[Int]]()
    var reasons = Finalization[Int](
        PrimaryOutcome[Int].failed(7),
        ReadyCleanup[Int](first^, CleanupFailure[Int].failure(9)),
    )
    reasons.append_cleanup(
        ReadyCleanup[Int](second^, CleanupFailure[Int].failure(11))
    )
    verify(
        memory,
        Exit[Int, Int].failure(
            FailureReason[Int].finalization_failed(reasons^)
        ),
        (6, 7, 911),
    )
    verify(
        memory,
        Exit[Int, Int].failure(
            FailureReason[Int].refused(Refusal(37, 0, 8, 3))
        ),
        (2, 3, 37),
    )
    verify(
        memory,
        Exit[Int, Int].failure(
            FailureReason[Int].provider_failed(ProviderFailure(2, 13))
        ),
        (4, 2, 13),
    )
    assert_equal(memory.usage().active, 0)
    assert_equal(cleanup_storage.usage().active, 0)
    print(
        "Deferred: interruption, defect, primary/cleanup, refusal and provider"
        " reasons retained unclassified"
    )
