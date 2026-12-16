"""Prepared batch admission before advancing an owned synchronous iterator."""
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.computation import Exit
from ...core.outcome import FailureReason
from ...memory.storage import MemoryError
from ...runtime.poll import RunContext
from ..iterable import OwnedStreamIterator
from .storage import PreparedChunkPool, PreparedChunkValues
from .protocol import PreparedBatchPull, PreparedChunk


struct PreparedBatchIterator[
    Iterator: OwnedStreamIterator,
    E: Movable & Deinitable,
    Mapper: def(MemoryError) -> E,
](PreparedBatchPull, UnsafeAuditedCapture):
    """Checkout precedes next; a refused destination leaves iteration intact."""

    comptime Item = Self.Iterator.Item
    comptime Error = Self.E
    var _iterator: Optional[Self.Iterator]
    var _memory: PreparedChunkPool[Self.Item]
    var _on_capacity: Self.Mapper
    var _ended: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Iterator]()
        require_owned_capture[Self.Item]()
        require_owned_capture[Self.Error]()
        require_owned_capture[Self.Mapper]()
        require_owned_capture[PreparedChunkPool[Self.Item]]()

    def __init__(
        out self,
        var iterator: Self.Iterator,
        var memory: PreparedChunkPool[Self.Item],
        var on_capacity: Self.Mapper,
    ):
        Self.audit_capture()
        self._iterator = iterator^
        self._memory = memory^
        self._on_capacity = on_capacity^
        self._ended = False

    def poll_chunk(
        mut self, mut context: RunContext
    ) -> Optional[Exit[PreparedChunk[Self.Item], Self.Error]]:
        comptime Result = Exit[PreparedChunk[Self.Item], Self.Error]
        if self._ended:
            return Result.success(PreparedChunk[Self.Item].end())
        if context.interrupted():
            return Result.failure(FailureReason[Self.Error].interrupted())
        var output: PreparedChunkValues[Self.Item]
        try:
            output = self._memory.try_checkout()
        except error:
            return Result.failure(
                FailureReason[Self.Error].expected(self._on_capacity(error))
            )
        for _ in range(output.capacity()):
            var value = self._iterator.value().next()
            if not value:
                self._ended = True
                break
            _ = output.try_push(value.take())
        if output.is_empty():
            return Result.success(PreparedChunk[Self.Item].end())
        return Result.success(PreparedChunk[Self.Item].values(output^))

    def poll_close(
        mut self, mut context: RunContext
    ) -> Optional[Exit[NoneType, Self.Error]]:
        self._iterator = None
        self._ended = True
        return Exit[NoneType, Self.Error].success(None)
