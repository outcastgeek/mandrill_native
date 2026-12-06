"""Preserve PubSub expected failures and runtime reasons at Effect boundaries."""
from std.builtin.rebind import rebind_var
from ..core.outcome import Outcome, FailureReason, Defect, LibraryDefect
from ..runtime.poll import (
    PendingOperation,
    ComposedOperation,
    RunContext,
    _poll_operation,
)
from .pub_sub import PubSubError


def _reason(var error: PubSubError) -> FailureReason[PubSubError]:
    if error.code == PubSubError.interrupted:
        return .interrupted()
    if error.code == PubSubError.driver_lost:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))
    # Rust Memory and PublishValueConsumed are expected PubSub failures.
    return .expected(error^)


struct _PubSubReasonOperation[Op: PendingOperation](ComposedOperation):
    comptime A = Self.Op.A
    comptime E = FailureReason[PubSubError]
    var operation: Optional[Self.Op]
    var error: Optional[PubSubError]
    var done: Bool

    def __init__(out self, var operation: Self.Op):
        comptime assert (
            Self.Op.E == PubSubError
        ), "PubSub operation error must match"
        self.operation = operation^
        self.error = None
        self.done = False

    def __init__(out self, var error: PubSubError):
        self.operation = None
        self.error = error^
        self.done = False

    @staticmethod
    def _lift(
        var result: Outcome[Self.A, Self.Op.E]
    ) -> Outcome[Self.A, Self.E]:
        try:
            return .success(result^.take())
        except error:
            return .failure(_reason(rebind_var[PubSubError](error^)))

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Outcome[Self.A, Self.E]]:
        if self.done:
            return None
        if self.error:
            self.done = True
            return Outcome[Self.A, Self.E].failure(_reason(self.error.take()))
        var ready = _poll_operation(self.operation.value(), context)
        if not ready:
            return None
        self.done = True
        return Self._lift(ready.take())

    def request_interrupt(mut self):
        if self.operation:
            self.operation.value().request_interrupt()

    def cancelled(self) -> Self.E:
        return .interrupted()

    def driver_lost(self) -> Self.E:
        return .defected(Defect.library(LibraryDefect.RunDriverDropped))

    def settle_driver_loss_outcome(mut self) -> Outcome[Self.A, Self.E]:
        if self.error:
            return .failure(_reason(self.error.take()))
        if self.operation:
            return Self._lift(
                self.operation.value().settle_driver_loss_outcome()
            )
        return .failure(self.driver_lost())
