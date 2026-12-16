"""Ordered prepared batches adapted to the existing singleton pull contract."""
from ...core.capture import require_owned_capture, UnsafeAuditedCapture
from ...core.computation import Exit
from ...core.outcome import FailureReason
from ...runtime.poll import RunContext
from ..protocol import PreparedStreamPull
from .protocol import PreparedBatchPull
from .storage import PreparedChunkValues


struct FlattenPreparedBatches[P: PreparedBatchPull](
    PreparedStreamPull, UnsafeAuditedCapture
):
    """Retain one checked-out batch until every ordered item has transferred."""

    comptime Item = Self.P.Item
    comptime Error = Self.P.Error
    var _source: Self.P
    var _batch: Optional[PreparedChunkValues[Self.Item]]
    var _ended: Bool
    var _closed: Bool
    var _interrupted: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.P]()
        require_owned_capture[Self.Item]()
        require_owned_capture[Self.Error]()
        require_owned_capture[PreparedChunkValues[Self.Item]]()

    def __init__(out self, var source: Self.P):
        Self.audit_capture()
        self._source = source^
        self._batch = None
        self._ended = False
        self._closed = False
        self._interrupted = False

    def request_interrupt(mut self):
        if not self._closed and not self._interrupted:
            self._interrupted = True
            self._source.request_interrupt()

    def poll_next(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Optional[Self.Item], Self.Error]]:
        if self._closed or self._ended:
            return Exit[Optional[Self.Item], Self.Error].success(None)
        if context.interrupted():
            self.request_interrupt()
            return Exit[Optional[Self.Item], Self.Error].failure(
                FailureReason[Self.Error].interrupted()
            )
        if self._batch:
            var item = self._batch.value().pop_front()
            if not self._batch.value().is_empty():
                return Exit[Optional[Self.Item], Self.Error].success(item^)
            self._batch = None
            if item:
                return Exit[Optional[Self.Item], Self.Error].success(item^)
            return None
        var pending = self._source.poll_chunk(context)
        guard case .some(var ready) = pending^ else:
            return None
        try:
            var chunk = ready^.take()
            if chunk.is_end():
                self._ended = True
                return Exit[Optional[Self.Item], Self.Error].success(None)
            self._batch = chunk^.take_values()
            var item = self._batch.value().pop_front()
            if self._batch.value().is_empty():
                self._batch = None
            if item:
                return Exit[Optional[Self.Item], Self.Error].success(item^)
            # Empty Values owns a real slot but does not end this source.
            return None
        except reason:
            return Exit[Optional[Self.Item], Self.Error].failure(reason^)

    def poll_close(
        mut self, mut context: RunContext
    ) -> Optional[Exit[NoneType, Self.Error]]:
        if self._closed:
            return Exit[NoneType, Self.Error].success(None)
        if context.interrupted():
            self.request_interrupt()
        # Dropping the batch retires unread items before its pool slot returns.
        self._batch = None
        var settled = self._source.poll_close(context)
        if settled:
            self._closed = True
        return settled^
