from effect.memory.storage import MemoryPlan, Partition, RegionKey, MemoryError
from effect.core.outcome import (
    CleanupRecord,
    ReadyCleanup,
    CleanupFailure,
    CleanupCustody,
    Defect,
    FailurePolicy,
    FailureReason,
    Finalization,
    PrimaryOutcome,
    ProviderFailure,
    Refusal,
    classify,
)
from std.testing import assert_equal, assert_true, assert_false


struct Work:
    pass


struct Cleanup:
    pass


def expected(value: Int) -> Int:
    return value


def succeeded() -> Int:
    return 0


def defect_code(reason: Defect) -> Int:
    return reason.code


def interrupted() -> Int:
    return -1


def refused(reason: Refusal) -> Int:
    return reason.code


def provider(reason: ProviderFailure) -> Int:
    return reason.code


@fieldwise_init
struct Policy(FailurePolicy):
    comptime E = Int

    def refusal(self, var reason: Refusal) -> Int:
        return reason.code

    def interruption(self) -> Int:
        return -1

    def provider_failure(self, reason: ProviderFailure) -> Int:
        return reason.code

    def defect(self, var reason: Defect) -> Int:
        return reason.code

    def finalization(self, var reason: Finalization[Int]) -> Int:
        return reason.primary.visit[Int](
            succeeded, expected, defect_code, interrupted, refused, provider
        )


def main() raises:
    var plan = MemoryPlan(16384)
    var work_region = plan.partition(Partition[Work](1, 512))
    var cleanup_region = plan.partition(Partition[Cleanup](2, 512))
    var work = work_region.select(RegionKey[Work]()).try_clone()
    var cleanup = cleanup_region.select(RegionKey[Cleanup]()).try_clone()
    var sealed = plan^.seal()
    var first_slot = cleanup.reserve[CleanupRecord[Int]]()
    var second_slot = cleanup.reserve[CleanupRecord[Int]]()
    var held_work = work.reserve[Int]().initialize(13)
    var exhausted = 0
    try:
        _ = work.reserve[Int]()
    except reason:
        exhausted = reason.code
    assert_equal(exhausted, MemoryError.NoSlot)
    var cleanup_attempts = cleanup.usage().attempts
    var work_attempts = work.usage().attempts
    var report = Finalization[Int](
        PrimaryOutcome[Int].refused(Refusal(512, 0, 64, MemoryError.NoSlot)),
        ReadyCleanup[Int](first_slot^, CleanupFailure[Int].failure(17)),
    )
    report.append_cleanup(
        ReadyCleanup[Int](second_slot^, CleanupFailure[Int].failure(19))
    )
    assert_equal(report.cleanups.count(), 2)
    var observed = 0

    def observe(reason: CleanupFailure[Int]) {mut observed}:
        observed = observed * 100 + reason.visit[Int](
            expected, defect_code, interrupted, refused, provider
        )

    report.cleanups.visit(observe)
    assert_equal(observed, 1719)
    assert_equal(
        report.primary.visit[Int](
            succeeded, expected, defect_code, interrupted, refused, provider
        ),
        MemoryError.NoSlot,
    )
    var reason = FailureReason[Int].finalization_failed(report^)
    assert_false(reason.is_expected())
    var preserved: Optional[Finalization[Int]] = None
    try:
        _ = reason^.into_primary()
    except compound:
        preserved = compound^
    assert_true(preserved)
    var retained = preserved.take()
    var first = retained.cleanups.pop()
    var second = retained.cleanups.pop()
    assert_equal(
        first.take().visit[Int](
            expected, defect_code, interrupted, refused, provider
        ),
        17,
    )
    assert_equal(
        second.take().visit[Int](
            expected, defect_code, interrupted, refused, provider
        ),
        19,
    )
    assert_equal(cleanup.usage().attempts, cleanup_attempts)
    assert_equal(work.usage().attempts, work_attempts)
    assert_equal(cleanup.usage().active, 0)
    assert_equal(work.usage().active, 1)
    _ = held_work^
    assert_equal(work.usage().active, 0)
    var policy = Policy()
    assert_equal(classify[Policy](FailureReason[Int].expected(23), policy), 23)
    assert_equal(classify[Policy](FailureReason[Int].interrupted(), policy), -1)
    assert_equal(
        classify[Policy](
            FailureReason[Int].provider_failed(ProviderFailure(1, 29)), policy
        ),
        29,
    )
    assert_equal(
        classify[Policy](
            FailureReason[Int].defected(Defect(31, "retained")), policy
        ),
        31,
    )
    _ = sealed
    print("admitted outcome reasons passed")
