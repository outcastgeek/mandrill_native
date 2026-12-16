"""Queued prepared blocking work over the existing MAX parallel engine."""
from std.collections import Array
from .poll import PendingOperation, RunContext, _InheritedCancellation
from .parallel import ParallelJob, ParallelReport, TaskStatus
from .max_cpu import MAXParallelOperation, _MAXStartStorage, _EffectErrorDomain
from ..core.capture import UnsafeAuditedCapture
from ..core.outcome import (
    LibraryDefect,
    Outcome,
    FailureReason,
    CleanupCustody,
    Defect,
    Refusal,
    ProviderFailure,
    Finalization,
    PrimaryOutcome,
)
from ..memory.storage import SlotLease


struct PreparedBlockingOperation[
    J: ParallelJob,
    B: Movable & Deinitable,
    ErrorType: Movable & Deinitable,
    width: Int,
    finish: def(var SlotLease[Array[J, 1]], ParallelReport) thin -> Outcome[
        B, ErrorType
    ],
    cleanup: def(
        mut SlotLease[Array[J, 1]], ParallelReport
    ) thin -> CleanupCustody[ErrorType],
](PendingOperation, UnsafeAuditedCapture):
    comptime A = Self.B
    comptime E = FailureReason[Self.ErrorType]
    comptime Worker = MAXParallelOperation[
        Self.J,
        Self.B,
        _EffectErrorDomain[Self.ErrorType],
        1,
        Self.width,
        Self.finish,
        Self.cleanup,
        False,
    ]
    var worker: Optional[Self.Worker]
    var storage: Optional[_MAXStartStorage[Self.J, Self.ErrorType, Self.width]]
    var jobs: Optional[SlotLease[Array[Self.J, 1]]]
    var inherited: Optional[_InheritedCancellation]
    var started: Bool
    var interrupted: Bool
    var done: Bool

    def __init__(
        out self,
        var worker: Self.Worker,
        var storage: Optional[
            _MAXStartStorage[Self.J, Self.ErrorType, Self.width]
        ],
        var jobs: Optional[SlotLease[Array[Self.J, 1]]],
        var inherited: Optional[_InheritedCancellation] = None,
    ):
        self.worker = worker^
        self.storage = storage^
        self.jobs = jobs^
        self.inherited = inherited^
        self.started = False
        self.interrupted = False
        self.done = False

    @staticmethod
    @inline(.always)
    def audit_capture():
        # MAX already audits application jobs/results/errors and owns its
        # admitted native callback metadata. No environment pointer is stored.
        Self.Worker.audit_capture()

    def __deinit__(deinit self):
        if self.worker and not self.done:
            _ = self.worker.value().settle_driver_loss()
        if not self.started and self.jobs:
            _ = Self.cleanup(
                self.jobs.value(), ParallelReport(.worker_lost, -1, 0, 0)
            )
        # Join/settle the worker before any still-queued job or start storage
        # can retire. Accepted jobs have already transferred into the worker.
        _ = self.worker^
        _ = self.jobs^
        _ = self.storage^
        _ = self.inherited^

    def _retire(mut self):
        self.worker = None
        self.jobs = None
        self.storage = None
        self.inherited = None
        self.done = True

    def _poll_worker(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        var result = self.worker.value().poll(context)
        if result:
            var terminal = result.take()
            if not self.started and self.jobs:
                var value: Self.A
                try:
                    value = terminal^.take()
                except reason:
                    return Outcome[Self.A, Self.E].failure(
                        self._queued_failure(reason^)
                    )
                self._retire()
                return Outcome[Self.A, Self.E].success(value^)
            self._retire()
            return terminal^
        return None

    def _queued_failure(mut self, var reason: Self.E) -> Self.E:
        if self.started or not self.jobs:
            self._retire()
            return reason^

        def expected(unused: Self.ErrorType) -> TaskStatus:
            return .job_failed

        def refused(unused: Refusal) -> TaskStatus:
            return .rejected

        def interrupted() -> TaskStatus:
            return .interrupted

        def provider(error: ProviderFailure) -> TaskStatus:
            return TaskStatus(error.code)

        def defected(unused: Defect) -> TaskStatus:
            return .worker_lost

        def finalized(unused: Finalization[Self.ErrorType]) -> TaskStatus:
            return .worker_lost

        var status = reason.visit[TaskStatus](
            expected, refused, interrupted, provider, defected, finalized
        )
        var custody = Self.cleanup(
            self.jobs.value(), ParallelReport(status, -1, 0, 0)
        )
        self._retire()
        if custody.count() == 0:
            return reason^
        var primary: PrimaryOutcome[Self.ErrorType]
        try:
            primary = reason^.into_primary()
        except compound:
            var earlier_primary, earlier = compound^._take_parts()
            earlier.append_custody(custody^)
            return Self.E.finalization_failed(
                Finalization(
                    primary=earlier_primary^, transferred_cleanups=earlier^
                )
            )
        return Self.E.finalization_failed(
            Finalization(primary=primary^, transferred_cleanups=custody^)
        )

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.done:
            return None
        if not self.started:
            if self.worker.value()._initial:
                return self._poll_worker(context)
            if self.interrupted or context.interrupted():
                var reason = self.cancelled()
                return Outcome[Self.A, Self.E].failure(
                    self._queued_failure(reason^)
                )
            if not self.worker.value()._try_claim_queued_lanes():
                if self.worker.value()._initial:
                    return self._poll_worker(context)
                # Contention leaves all admitted custody intact for a later
                # native poll. No job or callback has been submitted.
                return None
            var storage: Optional[
                _MAXStartStorage[Self.J, Self.ErrorType, Self.width]
            ] = None
            var inherited: Optional[_InheritedCancellation] = None
            if self.storage:
                storage = self.storage.take()
            if self.inherited:
                inherited = self.inherited.take()
            self.worker.value()._start_queued_admitted(
                self.jobs.take(), storage^, inherited^
            )
            self.started = True
        return self._poll_worker(context)

    def request_interrupt(mut self):
        self.interrupted = True
        if self.worker:
            self.worker.value().request_interrupt()

    def cancelled(self) -> Self.E:
        if self.worker:
            return self.worker.value().cancelled()
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        if self.worker:
            return self.worker.value().driver_lost()
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def settle_driver_loss(mut self) -> Self.E:
        if not self.worker:
            return self.driver_lost()
        var reason = self.worker.value().settle_driver_loss()
        if not self.started and self.jobs:
            return self._queued_failure(reason^)
        self._retire()
        return reason^

    def settle_driver_loss_outcome(mut self) -> Outcome[Self.A, Self.E]:
        if not self.worker:
            return Outcome[Self.A, Self.E].failure(self.driver_lost())
        if not self.started and self.jobs:
            var reason = self.worker.value().settle_driver_loss()
            return Outcome[Self.A, Self.E].failure(
                self._queued_failure(reason^)
            )
        var result = self.worker.value().settle_driver_loss_outcome()
        self._retire()
        return result^
