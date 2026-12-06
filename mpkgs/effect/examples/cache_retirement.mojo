"""Repeated cache-report observation, capacity refusal and admission reuse.

This focused consumer uses the public cache observation entry point directly.
Each observed report owns its cleanup errors independently of the original.
"""
from effect.memory import MemoryPlan, Partition, RegionKey, PreparedMemory
from effect.memory.cleanup import PreparedCleanupReservation
from effect.core.computation import HasMemory
from effect.core.outcome import (
    Outcome,
    FailureReason,
    CleanupRecord,
    Finalization,
    CleanupFailure,
    Defect,
    Refusal,
    ProviderFailure,
)
from effect.cache import SharedValue, CacheCleanup, clone_observed
from effect.scope.owner import finish_cleanup

comptime Reason = FailureReason[SharedValue[Int]]
comptime Report = Outcome[SharedValue[Int], Reason]


struct Controls:
    pass


struct Errors:
    pass


@fieldwise_init
struct Application(HasMemory):
    var controls: PreparedMemory
    var errors: PreparedMemory

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.controls


def number(value: Int) -> Int:
    return value


def retained_report(application: Application) raises -> Report:
    # Represent interrupted cache work with three release diagnostics. Use the
    # normal composition API so the report owns every original cleanup cell.
    var report = Report.failure(Reason.interrupted())
    var error = SharedValue[Int].prepare(application.errors, 19)
    for _ in range(3):
        var release = Outcome[NoneType, Reason].failure(
            Reason.expected(error.try_clone())
        )
        report = finish_cleanup(
            report^,
            release^,
            application.controls.reserve[CleanupRecord[SharedValue[Int]]](),
        )
    return report^


def print_finalization(report: Finalization[SharedValue[Int]]):
    print("primary interrupted:", report.primary.is_interrupted())

    def print_cleanup(item: CleanupFailure[SharedValue[Int]]):
        var code = item.visit(
            lambda (error: SharedValue[Int]) -> Int: error.with_value(number),
            lambda (error: Defect) -> Int: -1,
            lambda () -> Int: -2,
            lambda (error: Refusal) -> Int: -3,
            lambda (error: ProviderFailure) -> Int: -4,
        )
        print("cleanup diagnostic:", code)

    report.cleanups.visit(print_cleanup)


def print_report(var report: Report):
    try:
        _ = report^.take()
    except reason:
        reason.visit(
            lambda (error: SharedValue[Int]): print(
                "expected:", error.with_value(number)
            ),
            lambda (error: Refusal): print("refused:", error.code),
            lambda (): print("interrupted"),
            lambda (error: ProviderFailure): print("provider:", error.code),
            lambda (error: Defect): print("defect:", error.code),
            print_finalization,
        )
    # This observation and all of its cleanup owners retire on return.


def observe(application: Application, report: Report) raises:
    var cleanup: Optional[CacheCleanup[Int]] = None
    print_report(clone_observed(report, False, cleanup, application.controls))
    _ = cleanup^


def main() raises:
    var plan = MemoryPlan(256 * 1024)
    var controls = plan.partition(Partition[Controls](6, 8192))
    var errors = plan.partition(Partition[Errors](1, 8192))
    var application = Application(
        controls.select(RegionKey[Controls]()).try_clone(),
        errors.select(RegionKey[Errors]()).try_clone(),
    )
    var backing = plan^.seal()
    var report = retained_report(application)
    observe(application, report)
    observe(application, report)
    # Three original cells plus this ordinary reservation leave only two
    # observation cells. Copying the third cleanup refuses without changing
    # the original; the carrier retains its admission for a later retry.
    var held = application.controls.reserve[Int]()
    var cleanup: Optional[
        PreparedCleanupReservation[SharedValue[Int]]
    ] = PreparedCleanupReservation[SharedValue[Int]](
        application.controls.reserve[CleanupRecord[SharedValue[Int]]]()
    )
    try:
        print_report(
            clone_observed(report, False, cleanup, application.controls)
        )
    except error:
        print("observation capacity refusal:", error.code)
    _ = held^
    print_report(clone_observed(report, False, cleanup, application.controls))
    _ = cleanup^
    _ = report^
    print("records after report release:", application.controls.usage().active)
    print(
        "error owners after report release:", application.errors.usage().active
    )
    _ = application^
    _ = controls^
    _ = errors^
    _ = backing^
