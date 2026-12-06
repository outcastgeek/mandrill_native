"""Incremental RPC decoding over the canonical caller-funded frame decoder."""
from ..encoding.frame import FrameError
from ..encoding.frame_decoder import FrameDecoder, _append
from ..encoding.owned import EncodingBytes
from ..memory.buffer import PreparedValues
from ..memory.storage import PreparedMemory, MemoryError
from ..core.outcome import Outcome
from .wire import RpcEnvelope, RpcEnvelopePolicy, RpcWireError, decode_envelope


@fieldwise_init
struct RpcWireFailure(Movable):
    var completed: PreparedValues[RpcEnvelope]
    var error: RpcWireError

    def into_parts(
        deinit self,
    ) -> Tuple[PreparedValues[RpcEnvelope], RpcWireError]:
        return self.completed^, self.error^


struct RpcEnvelopeDecoder(Movable):
    var _frames: FrameDecoder
    var _policy: RpcEnvelopePolicy
    var _memory: PreparedMemory
    var _poisoned: Bool

    def __init__(
        out self, policy: RpcEnvelopePolicy, memory: PreparedMemory
    ) raises MemoryError:
        self._frames = FrameDecoder(policy.frame, memory)
        self._policy = policy.copy()
        self._memory = memory.try_clone()
        self._poisoned = False

    @staticmethod
    def new(
        policy: RpcEnvelopePolicy, memory: PreparedMemory
    ) raises MemoryError -> Self:
        return Self(policy, memory)

    def push(
        mut self, bytes: Span[mut=False, UInt8, _]
    ) -> Outcome[PreparedValues[RpcEnvelope], RpcWireFailure]:
        comptime Result = Outcome[PreparedValues[RpcEnvelope], RpcWireFailure]
        var completed = PreparedValues[RpcEnvelope].empty()
        if self._poisoned:
            return Result.failure(
                RpcWireFailure(completed^, RpcWireError.poisoned())
            )
        var frames = PreparedValues[EncodingBytes].empty()
        var frame_error: Optional[FrameError] = None
        var batch = self._frames.push(bytes)
        try:
            frames = batch^.take()
        except failure:
            var prefix, error = failure^.into_parts()
            frames = prefix^
            frame_error = error^
        while case .some(var frame) = frames.pop_front():
            var envelope: RpcEnvelope
            try:
                envelope = decode_envelope(
                    frame.as_slice(), self._policy, self._memory
                )
            except error:
                self._poisoned = True
                return Result.failure(RpcWireFailure(completed^, error^))
            try:
                _append(completed, envelope^, self._memory)
            except error:
                self._poisoned = True
                return Result.failure(
                    RpcWireFailure(completed^, RpcWireError.memory(error))
                )
        if case .some(var error) = frame_error^:
            self._poisoned = True
            return Result.failure(
                RpcWireFailure(completed^, RpcWireError.frame(error^))
            )
        return Result.success(completed^)
