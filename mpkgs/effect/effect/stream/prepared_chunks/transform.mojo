"""Owned serial transforms for one prepared batch value at a time."""
from std.builtin.rebind import rebind_var
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.computation import Exit
from ...core.outcome import FailureReason
from ...runtime.poll import PendingOperation, RunContext


trait PreparedBatchTransform(Deinitable, Movable):
    """Retain accepted input until its complete value or close exit settles."""

    comptime Input: Movable & Deinitable
    comptime Output: Movable & Deinitable
    comptime Error: Movable & Deinitable

    def start(mut self, var input: Self.Input):
        """Accept one item only while idle and before close; the engine enforces this.
        """
        ...

    def poll_value(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.Output, Self.Error]]:
        ...

    def poll_close(
        mut self, mut context: RunContext
    ) -> Optional[Exit[NoneType, Self.Error]]:
        ...

    def request_interrupt(mut self):
        pass


struct NativeBatchTransform[
    InputType: Movable & Deinitable,
    ErrorType: Movable & Deinitable,
    Op: PendingOperation,
    Factory: def(var InputType) -> Op,
](PreparedBatchTransform, UnsafeAuditedCapture):
    """Own a reusable native operation factory and its one accepted operation.
    """

    comptime Input = Self.InputType
    comptime Output = Self.Op.A
    comptime Error = Self.ErrorType

    var _factory: Self.Factory
    var _operation: Optional[Self.Op]
    var _interrupted: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self.Op.E == FailureReason[Self.Error]
        ), "batch operation must preserve the complete failure reason"
        require_owned_capture[Self.Factory]()
        require_owned_capture[Self.Input]()
        require_owned_capture[Self.Output]()
        require_owned_capture[Self.Error]()
        require_owned_capture[Self.Op]()
        require_owned_capture[Self.Op.E]()

    def __init__(out self, var factory: Self.Factory):
        Self.audit_capture()
        self._factory = factory^
        self._operation = None
        self._interrupted = False

    def __deinit__(deinit self):
        if self._operation:
            _ = self._operation.value().settle_driver_loss_outcome()
        _ = self._operation^

    def start(mut self, var input: Self.Input):
        """Start only while inactive; the serial batch engine enforces this.

        A direct caller violating this precondition cannot replace accepted
        work: its existing operation remains owned until value/close settlement.
        """
        if self._operation:
            return
        self._operation = self._factory(input^)
        self._interrupted = False

    def poll_value(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.Output, Self.Error]]:
        if not self._operation:
            return None
        var ready = self._operation.value().poll(context)
        if not ready:
            return None
        self._operation = None
        return rebind_var[Exit[Self.Output, Self.Error]](ready.take())

    def request_interrupt(mut self):
        if self._operation and not self._interrupted:
            self._interrupted = True
            self._operation.value().request_interrupt()

    def poll_close(
        mut self, mut context: RunContext
    ) -> Optional[Exit[NoneType, Self.Error]]:
        comptime Closed = Exit[NoneType, Self.Error]
        if not self._operation:
            return Closed.success(None)
        self.request_interrupt()
        var depth = context.mask_depth
        var cancelled = context.cancellation_requested
        # The caller protects retirement, but the accepted operation must see
        # closure even when its request_interrupt role uses the default no-op.
        # Its own cleanup phases retain responsibility for their own masking.
        context.mask_depth = 0
        context.cancellation_requested = True
        var ready = self._operation.value().poll(context)
        context.mask_depth = depth
        context.cancellation_requested = cancelled
        if not ready:
            return None
        self._operation = None
        var settled = rebind_var[Exit[Self.Output, Self.Error]](ready.take())
        try:
            _ = settled^.take()
        except reason:
            if not reason.is_interrupted():
                return Closed.failure(reason^)
        return Closed.success(None)
