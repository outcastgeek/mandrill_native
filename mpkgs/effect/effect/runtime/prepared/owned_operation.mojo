"""Owned projected-environment callbacks over MAX and prepared oneshot custody."""
from std.collections import Array
from ..prepared_blocking import PreparedBlocking
from ..max_cpu import HasMAXBlockingProvider
from ..parallel import ParallelJob, CancellationView, TaskStatus, ParallelReport
from ..poll import PendingOperation, RunContext
from ...core.computation import Exit
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.outcome import (
    Outcome,
    FailureReason,
    CleanupCustody,
    CleanupRecord,
    CleanupFailure,
    ReadyCleanup,
    PrimaryOutcome,
    Finalization,
    Defect,
    LibraryDefect,
)
from ...memory.storage import HasMemory, SharedSlot, SlotLease, Reservation
from ...concurrent.oneshot import PreparedSender, PreparedReceiver


@fieldwise_init
struct _OwnedCallbackJob[
    C: Movable & Deinitable,
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasMAXBlockingProvider & Deinitable,
    apply: def(var C, mut R) thin -> Outcome[A, E],
](ParallelJob, UnsafeAuditedCapture):
    comptime Base = PreparedBlocking[
        Self,
        Self,
        NoneType,
        Self.E,
        Self.R,
        Self._prepare,
        Self._finish,
        Self._cleanup,
    ]
    var capture: Optional[Self.C]
    var environment: SharedSlot[Self.R]
    var sender: Optional[PreparedSender[Exit[Self.A, Self.E]]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.C]()
        require_owned_capture[Self.A]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()

    @staticmethod
    def _prepare(var job: Self, environment: Self.R) -> Self:
        return job^

    @staticmethod
    def _finish(
        var jobs: SlotLease[Array[Self, 1]], report: ParallelReport
    ) -> Outcome[NoneType, Self.E]:
        _ = jobs^
        return .success(None)

    @staticmethod
    def _cleanup(
        mut jobs: SlotLease[Array[Self, 1]], report: ParallelReport
    ) -> CleanupCustody[Self.E]:
        return CleanupCustody[Self.E]()

    def execute[
        origin: ImmOrigin
    ](mut self, cancellation: CancellationView[origin]) -> TaskStatus:
        var outcome: Exit[Self.A, Self.E]
        if cancellation.is_requested():
            self.capture = None
            outcome = .failure(FailureReason[Self.E].interrupted())
        elif not self.capture:
            outcome = .failure(
                FailureReason[Self.E].defected(
                    Defect.library(LibraryDefect.JobCallbackConsumed)
                )
            )
        else:
            # This is an owned projected R, never the executing parent's R.
            # The parent retains an alias solely for lifetime custody and may
            # not access its data until this worker has joined.
            var result = Self.apply(
                self.capture.take(), self.environment._unsafe_mut_pointer()[]
            )
            try:
                outcome = .success(result^.take())
            except error:
                outcome = .failure(FailureReason[Self.E].expected(error^))
        if not self.sender:
            _ = outcome^
            return .job_failed
        var delivery = self.sender.take().send(outcome^)
        try:
            _ = delivery^.take()
        except undelivered:
            # A retired receiver gives ownership back; dropping that complete
            # exit is ordinary abandonment, not a worker abort.
            _ = undelivered^
        return .success


struct OwnedBlockingOperation[
    C: Movable & Deinitable,
    Value: Movable & Deinitable,
    ErrorType: Movable & Deinitable,
    R: HasMemory & HasMAXBlockingProvider & Deinitable,
    apply: def(var C, mut R) thin -> Outcome[Value, ErrorType],
    retiring: Bool = False,
](PendingOperation, UnsafeAuditedCapture):
    comptime A = Self.Value
    comptime E = FailureReason[Self.ErrorType]
    comptime Job = _OwnedCallbackJob[
        Self.C, Self.Value, Self.ErrorType, Self.R, Self.apply
    ]
    comptime Base = Self.Job.Base
    comptime Retirement = Reservation[
        CleanupRecord[Self.ErrorType]
    ] if Self.retiring else NoneType
    var inner: Optional[Self.Base.Operation]
    var receiver: Optional[PreparedReceiver[Exit[Self.Value, Self.ErrorType]]]
    var environment: Optional[SharedSlot[Self.R]]
    var retirement: Optional[Reservation[CleanupRecord[Self.ErrorType]]]
    var done: Bool

    def __init__(
        out self,
        var inner: Self.Base.Operation,
        var receiver: PreparedReceiver[Exit[Self.Value, Self.ErrorType]],
        var environment: SharedSlot[Self.R],
        var retirement: Self.Retirement,
    ):
        self.inner = inner^
        self.receiver = receiver^
        self.environment = environment^
        comptime if Self.retiring:
            self.retirement = retirement^
        else:
            self.retirement = None
        self.done = False

    @staticmethod
    @inline(.always)
    def audit_capture():
        Self.Job.audit_capture()
        Self.Base.Operation.audit_capture()

    def __deinit__(deinit self):
        if self.inner:
            _ = self.inner.value().settle_driver_loss()
        _ = self.inner^
        _ = self.receiver^
        _ = self.environment^
        _ = self.retirement^

    def _retire_environment(mut self) -> Optional[Defect]:
        comptime if Self.retiring:
            if self.environment:
                var unique, remaining = (
                    self.environment.take().try_into_unique()
                )
                if unique:
                    _ = unique.take()
                else:
                    self.environment = remaining.take()
                    return Defect.library(
                        LibraryDefect.MissingInterpreterOutcome
                    )
        return None

    def _complete(
        mut self, var outcome: Exit[Self.A, Self.ErrorType]
    ) -> Exit[Self.A, Self.ErrorType]:
        # inner.poll or settlement joined native work before this boundary.
        self.inner = None
        self.receiver = None
        self.done = True
        var defect = self._retire_environment()
        if defect:
            # Retiring descriptions pre-admit this ticket before projection.
            # Preserve the original complete outcome and append the retirement
            # defect after any existing cleanup children without allocation.
            var primary = PrimaryOutcome[Self.ErrorType].succeeded()
            var custody = CleanupCustody[Self.ErrorType]()
            try:
                _ = outcome^.take()
            except reason:
                try:
                    primary = reason^.into_primary()
                except compound:
                    var earlier_primary, earlier = compound^._take_parts()
                    primary = earlier_primary^
                    custody = earlier^
            custody.append(
                ReadyCleanup(
                    self.retirement.take(),
                    CleanupFailure[Self.ErrorType].defect(defect.take()),
                )
            )
            return .failure(
                Self.E.finalization_failed(
                    Finalization(
                        primary=primary^, transferred_cleanups=custody^
                    )
                )
            )
        self.retirement = None
        return outcome^

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.A, Self.ErrorType]]:
        if self.done:
            return None
        var finished = self.inner.value().poll(context)
        if not finished:
            return None
        try:
            _ = finished.take().take()
        except reason:
            return self._complete(.failure(reason^))
        # A successful Base terminal has joined and dropped its job, including
        # the sender and worker's R alias. No channel wait is needed afterward.
        self.inner = None
        var received = self.receiver.value().poll()
        if not received:
            return self._complete(
                .failure(
                    Self.E.defected(
                        Defect.library(LibraryDefect.MissingInterpreterOutcome)
                    )
                )
            )
        var outcome: Exit[Self.A, Self.ErrorType]
        try:
            outcome = received.take().take()
        except closed:
            return self._complete(
                .failure(
                    Self.E.defected(
                        Defect.library(LibraryDefect.MissingInterpreterOutcome)
                    )
                )
            )
        return self._complete(outcome^)

    def request_interrupt(mut self):
        if self.inner:
            self.inner.value().request_interrupt()

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        if self.inner:
            return self.inner.value().driver_lost()
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))

    def settle_driver_loss(mut self) -> Self.E:
        if self.done:
            return self.driver_lost()
        var reason = self.driver_lost()
        if self.inner:
            reason = self.inner.value().settle_driver_loss()
        var outcome = self._complete(.failure(reason^))
        try:
            _ = outcome^.take()
        except failure:
            return failure^
        return self.driver_lost()

    def settle_driver_loss_outcome(mut self) -> Exit[Self.A, Self.ErrorType]:
        return .failure(self.settle_driver_loss())
