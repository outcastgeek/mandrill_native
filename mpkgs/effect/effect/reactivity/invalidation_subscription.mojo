"""Scope-owned subscription closure over the canonical acquisition cursor."""
from ..concurrent.pub_sub import PreparedSubscription
from .prepared_invalidation import PreparedInvalidationBatch
from .invalidation_error import InvalidationError
from ..core.capture import UnsafeAuditedCapture
from ..core.outcome import (
    Outcome,
    FailureReason,
    PrimaryOutcome,
    Defect,
    LibraryDefect,
)
from ..runtime.poll import PendingOperation, RunContext


@fieldwise_init
struct CloseInvalidationSubscription(PendingOperation, UnsafeAuditedCapture):
    comptime A = NoneType
    comptime E = FailureReason[InvalidationError]
    var subscription: Optional[PreparedSubscription[PreparedInvalidationBatch]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        PreparedSubscription[PreparedInvalidationBatch].audit_capture()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.subscription:
            var subscription = self.subscription.take()
            _ = subscription.close_now()
            _ = subscription^
        return Outcome[Self.A, Self.E].success(None)

    def request_interrupt(mut self):
        pass

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(
            Defect.library(LibraryDefect.ResourceReleasedTwice)
        )


def close_subscription(
    unused: NoneType,
    var subscription: PreparedSubscription[PreparedInvalidationBatch],
    primary: PrimaryOutcome[InvalidationError],
) raises FailureReason[InvalidationError] -> CloseInvalidationSubscription:
    return CloseInvalidationSubscription(subscription^)
