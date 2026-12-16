"""Owned prepared batches with a terminal distinct from empty values."""
from ...core.capture import require_owned_capture, UnsafeAuditedCapture
from ...core.computation import Exit
from ...runtime.poll import RunContext
from .storage import PreparedChunkValues


struct PreparedChunk[A: Movable & Deinitable](Movable, UnsafeAuditedCapture):
    """An affine prepared batch or End; an empty checked-out batch is Values."""

    var _values: Optional[PreparedChunkValues[Self.A]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.A]()
        require_owned_capture[PreparedChunkValues[Self.A]]()

    def __init__(out self, var values: PreparedChunkValues[Self.A]):
        Self.audit_capture()
        self._values = values^

    def __init__(out self, *, end: NoneType):
        Self.audit_capture()
        self._values = None

    @staticmethod
    def values(var values: PreparedChunkValues[Self.A]) -> Self:
        return Self(values^)

    @staticmethod
    def end() -> Self:
        return Self(end=None)

    @staticmethod
    def Values(var values: PreparedChunkValues[Self.A]) -> Self:
        return Self.values(values^)

    @staticmethod
    def End() -> Self:
        return Self.end()

    def is_end(self) -> Bool:
        return not Bool(self._values)

    def take_values(deinit self) -> Optional[PreparedChunkValues[Self.A]]:
        """Transfer the same batch; Some(empty) remains distinct from End."""
        return self._values^


trait PreparedBatchPull(Deinitable, Movable):
    """One serial batch pull; None is pending and a successful End is terminal.

    Sources own accepted work through poll_close and retain their selected
    service handles. This protocol uses the caller's existing poll context.
    """

    comptime Item: Movable & Deinitable
    comptime Error: Movable & Deinitable

    def poll_chunk(
        mut self, mut context: RunContext
    ) -> Optional[Exit[PreparedChunk[Self.Item], Self.Error]]:
        ...

    def poll_close(
        mut self, mut context: RunContext
    ) -> Optional[Exit[NoneType, Self.Error]]:
        ...

    def request_interrupt(mut self):
        pass
