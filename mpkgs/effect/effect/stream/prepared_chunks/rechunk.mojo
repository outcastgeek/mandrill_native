"""Demand-driven batch splitting with retained pending output and remainder."""
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.computation import Exit
from ...core.outcome import FailureReason
from ...memory.storage import MemoryError
from ...runtime.poll import RunContext
from .storage import PreparedChunkPool, PreparedChunkValues
from .protocol import PreparedBatchPull, PreparedChunk


struct RechunkPreparedBatches[
    P: PreparedBatchPull,
    Mapper: def(MemoryError) -> P.Error,
](PreparedBatchPull, UnsafeAuditedCapture):
    """Retain one source batch; acquire output before touching upstream state.
    """

    comptime Item = Self.P.Item
    comptime Error = Self.P.Error
    var _source: Self.P
    var _memory: PreparedChunkPool[Self.Item]
    var _on_capacity: Self.Mapper
    var _pending: Optional[PreparedChunkValues[Self.Item]]
    var _output: Optional[PreparedChunkValues[Self.Item]]
    var _ended: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.P]()
        require_owned_capture[Self.Item]()
        require_owned_capture[Self.Error]()
        require_owned_capture[Self.Mapper]()
        require_owned_capture[PreparedChunkPool[Self.Item]]()
        require_owned_capture[PreparedChunkValues[Self.Item]]()

    def __init__(
        out self,
        var source: Self.P,
        var memory: PreparedChunkPool[Self.Item],
        var on_capacity: Self.Mapper,
    ):
        Self.audit_capture()
        self._source = source^
        self._memory = memory^
        self._on_capacity = on_capacity^
        self._pending = None
        self._output = None
        self._ended = False

    def __deinit__(deinit self):
        if self._output:
            _ = self._output.take()
        if self._pending:
            _ = self._pending.take()

    def request_interrupt(mut self):
        self._source.request_interrupt()

    def poll_chunk(
        mut self, mut context: RunContext
    ) -> Optional[Exit[PreparedChunk[Self.Item], Self.Error]]:
        comptime Result = Exit[PreparedChunk[Self.Item], Self.Error]
        if self._ended:
            return Result.success(PreparedChunk[Self.Item].end())
        if context.interrupted():
            return Result.failure(FailureReason[Self.Error].interrupted())
        if not self._output:
            try:
                self._output = self._memory.try_checkout()
            except error:
                return Result.failure(
                    FailureReason[Self.Error].expected(self._on_capacity(error))
                )
        if not self._pending:
            var pulled = self._source.poll_chunk(context)
            if not pulled:
                return None
            try:
                var chunk = pulled.take().take()
                if chunk.is_end():
                    self._ended = True
                    self._output = None
                    return Result.success(PreparedChunk[Self.Item].end())
                self._pending = chunk^.take_values()
            except reason:
                self._output = None
                return Result.failure(reason^)
        var output = self._output.take()
        var input = self._pending.take()
        while len(output) < output.capacity() and not input.is_empty():
            var value = input.pop_front()
            _ = output.try_push(value.take())
        if not input.is_empty():
            self._pending = input^
        return Result.success(PreparedChunk[Self.Item].values(output^))

    def poll_close(
        mut self, mut context: RunContext
    ) -> Optional[Exit[NoneType, Self.Error]]:
        self._output = None
        self._pending = None
        self._ended = True
        return self._source.poll_close(context)
