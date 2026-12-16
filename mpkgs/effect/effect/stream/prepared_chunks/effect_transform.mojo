"""One owned environment and canonical Effect cursor per serial batch value."""
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.computation import Effect, Exit, _GraphState
from ...memory.storage import HasMemory
from ...runtime.poll import RunContext
from .transform import PreparedBatchTransform


struct EffectBatchTransform[
    A: Movable & Deinitable,
    B: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    transform: def(var A, mut R) thin -> Effect[B, E, R],
](PreparedBatchTransform, UnsafeAuditedCapture):
    """Serial mapping; start follows settlement of the preceding value.

    The enclosing batch pull drains poll_close before retiring this owner.
    Effect construction stays cold until poll_value uses the caller's context.
    """

    comptime Input = Self.A
    comptime Output = Self.B
    comptime Error = Self.E
    var _environment: Self.R
    var _recipe: Optional[Effect[Self.B, Self.E, Self.R]]
    var _state: Optional[_GraphState[Self.B, Self.E, Self.R]]
    var _interrupt_delivered: Bool
    var _closed: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[Self.B]()
        require_owned_capture[Self.E]()
        require_owned_capture[Self.R]()

    def __init__(out self, var environment: Self.R):
        Self.audit_capture()
        self._environment = environment^
        self._recipe = None
        self._state = None
        self._interrupt_delivered = False
        self._closed = False

    def __deinit__(deinit self):
        # As in MapEffectPull, the cursor's borrowed recipe/R retire last.
        _ = self._state^
        _ = self._recipe^
        _ = self._environment^

    def start(mut self, var input: Self.Input):
        if self._state or self._closed:
            return
        self._recipe = Self.transform(input^, self._environment)
        self._state = _GraphState[Self.B, Self.E, Self.R]()
        self._interrupt_delivered = False

    def request_interrupt(mut self):
        if not self._closed and not self._interrupt_delivered:
            self._interrupt_delivered = True
            if case .some(ref state) = self._state:
                state._request_interrupt()

    def poll_value(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.Output, Self.Error]]:
        if self._closed or not self._state:
            return None
        var ready = self._state.value()._unsafe_poll(
            self._recipe.value(), self._environment, context
        )
        if ready:
            self._state = None
            self._recipe = None
        return ready^

    def poll_close(
        mut self, mut context: RunContext
    ) -> Optional[Exit[NoneType, Self.Error]]:
        if self._closed:
            return Exit[NoneType, Self.Error].success(None)
        if self._state:
            self.request_interrupt()
            # Preserve selected authorities/readiness while cancelling this
            # graph. Its own internal mask still protects accepted cleanup.
            var cancelled = context.cancellation_requested
            var depth = context.mask_depth
            context.cancellation_requested = True
            context.mask_depth = 0
            var ready = self._state.value()._unsafe_poll(
                self._recipe.value(), self._environment, context
            )
            context.mask_depth = depth
            context.cancellation_requested = cancelled
            if not ready:
                return None
            self._state = None
            self._recipe = None
            self._closed = True
            try:
                _ = ready.take().take()
            except reason:
                # A bare cancellation acknowledges close; a structured reason
                # retains its complete owned cleanup custody unchanged.
                if not reason.is_interrupted():
                    return Exit[NoneType, Self.Error].failure(reason^)
        self._closed = True
        return Exit[NoneType, Self.Error].success(None)
