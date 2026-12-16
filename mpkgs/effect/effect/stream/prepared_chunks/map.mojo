"""Serial prepared batch mapping with admitted output and protected retirement."""
from std.builtin.rebind import rebind_var
from ...core.capture import UnsafeAuditedCapture, require_owned_capture
from ...core.computation import Exit
from ...core.outcome import FailureReason, CleanupRecord
from ...memory.storage import PreparedMemory, MemoryError, Reservation
from ...runtime.poll import RunContext
from ...scope.owner import finish_cleanup
from .storage import PreparedChunkPool, PreparedChunkValues
from .protocol import PreparedBatchPull, PreparedChunk
from .transform import PreparedBatchTransform


struct MapPreparedBatches[
    P: PreparedBatchPull,
    F: PreparedBatchTransform,
    Mapper: def(MemoryError) -> P.Error,
](PreparedBatchPull, UnsafeAuditedCapture):
    """Map one retained input batch in source order; publish complete output only.
    """

    comptime Output = Self.F.Output
    comptime Item = Self.Output
    comptime Error = Self.P.Error
    var _source: Self.P
    var _memory: PreparedChunkPool[Self.Item]
    var _transform: Self.F
    var _on_capacity: Self.Mapper
    var _input: Optional[PreparedChunkValues[Self.P.Item]]
    var _output: Optional[PreparedChunkValues[Self.Item]]
    var _active: Bool
    var _ended: Bool
    var _closing: Bool
    var _closed: Bool
    var _interrupted: Bool
    var _close_primary: Optional[Exit[NoneType, Self.Error]]
    var _cleanup: Optional[Reservation[CleanupRecord[Self.Error]]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self.P.Item == Self.F.Input
        ), "batch transform input must match source item"
        comptime assert (
            Self.P.Error == Self.F.Error
        ), "batch transform error must match source error"
        require_owned_capture[Self.P]()
        require_owned_capture[Self.F]()
        require_owned_capture[Self.Mapper]()
        require_owned_capture[Self.P.Item]()
        require_owned_capture[Self.Item]()
        require_owned_capture[Self.Error]()
        require_owned_capture[PreparedChunkPool[Self.Item]]()
        require_owned_capture[PreparedChunkValues[Self.P.Item]]()
        require_owned_capture[PreparedChunkValues[Self.Item]]()
        require_owned_capture[Reservation[CleanupRecord[Self.Error]]]()
        require_owned_capture[Exit[NoneType, Self.Error]]()

    def __init__(
        out self,
        var source: Self.P,
        var memory: PreparedChunkPool[Self.Item],
        var transform: Self.F,
        var on_capacity: Self.Mapper,
        var cleanup: Reservation[CleanupRecord[Self.Error]],
    ):
        Self.audit_capture()
        self._source = source^
        self._memory = memory^
        self._transform = transform^
        self._on_capacity = on_capacity^
        self._input = None
        self._output = None
        self._active = False
        self._ended = False
        self._closing = False
        self._closed = False
        self._interrupted = False
        self._close_primary = None
        self._cleanup = cleanup^

    @staticmethod
    def prepare(
        var source: Self.P,
        var memory: PreparedChunkPool[Self.Item],
        var transform: Self.F,
        var on_capacity: Self.Mapper,
        storage: PreparedMemory,
    ) raises MemoryError -> Self:
        var cleanup = storage.reserve[CleanupRecord[Self.Error]]()
        return Self(source^, memory^, transform^, on_capacity^, cleanup^)

    def __deinit__(deinit self):
        # Transform-owned work retires before its retained batch/source owners.
        _ = self._transform^
        _ = self._input^
        _ = self._output^
        _ = self._source^

    def request_interrupt(mut self):
        if not self._closed and not self._interrupted:
            self._interrupted = True
            self._transform.request_interrupt()
            self._source.request_interrupt()

    def poll_chunk(
        mut self, mut context: RunContext
    ) -> Optional[Exit[PreparedChunk[Self.Item], Self.Error]]:
        comptime Result = Exit[PreparedChunk[Self.Item], Self.Error]
        if self._closing and not self._closed:
            return None
        if self._ended:
            return Result.success(PreparedChunk[Self.Item].end())
        if context.interrupted():
            self.request_interrupt()
            return Result.failure(FailureReason[Self.Error].interrupted())
        if not self._output:
            try:
                self._output = self._memory.try_checkout()
            except error:
                return Result.failure(
                    FailureReason[Self.Error].expected(self._on_capacity(error))
                )
        if not self._input:
            var pulled = self._source.poll_chunk(context)
            if not pulled:
                return None
            try:
                var chunk = pulled.take().take()
                if chunk.is_end():
                    self._ended = True
                    self._output = None
                    return Result.success(PreparedChunk[Self.Item].end())
                self._input = chunk^.take_values()
            except reason:
                self._output = None
                return Result.failure(reason^)
        if (
            not self._active
            and len(self._input.value()) > self._output.value().capacity()
        ):
            # Keep the untouched input for retry; no transform has started.
            self._output = None
            return Result.failure(
                FailureReason[Self.Error].expected(
                    self._on_capacity(
                        MemoryError(MemoryError.CollectionReservationFailed)
                    )
                )
            )
        while True:
            if not self._active:
                var next_item = self._input.value().pop_front()
                if not next_item:
                    self._input = None
                    return Result.success(
                        PreparedChunk[Self.Item].values(self._output.take())
                    )
                self._active = True
                self._transform.start(
                    rebind_var[Self.F.Input](next_item.take())
                )
            var mapped = self._transform.poll_value(context)
            if not mapped:
                return None
            self._active = False
            try:
                var value = mapped.take().take()
                # The whole input width was checked before consuming any item.
                _ = self._output.value().try_push(value^)
            except reason:
                self._output = None
                self._input = None
                return Result.failure(
                    rebind_var[FailureReason[Self.Error]](reason^)
                )

    def poll_close(
        mut self, mut context: RunContext
    ) -> Optional[Exit[NoneType, Self.Error]]:
        if self._closed:
            return Exit[NoneType, Self.Error].success(None)
        if not self._closing:
            self._closing = True
            self._ended = True
            self.request_interrupt()
        if not self._close_primary:
            context.mask_depth += 1
            var transformed = self._transform.poll_close(context)
            context.mask_depth -= 1
            if not transformed:
                return None
            self._active = False
            self._close_primary = rebind_var[Exit[NoneType, Self.Error]](
                transformed.take()
            )
        context.mask_depth += 1
        var upstream = self._source.poll_close(context)
        context.mask_depth -= 1
        if not upstream:
            return None
        var settled = finish_cleanup(
            self._close_primary.take(), upstream.take(), self._cleanup.take()
        )
        self._input = None
        self._output = None
        self._closed = True
        return settled^
