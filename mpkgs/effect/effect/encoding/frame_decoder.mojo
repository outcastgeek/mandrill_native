"""Ordinary incremental frames with growing caller-funded payload/results."""
from .owned import EncodingBytes
from .frame import FramePolicy, FrameError, FRAME_HEADER_LENGTH, _length
from ..memory.buffer import PreparedValues
from ..memory.storage import PreparedMemory, MemoryError, _checked_add
from ..core.outcome import Outcome


@fieldwise_init
struct FrameDecodeFailure(Movable, Writable):
    var completed: PreparedValues[EncodingBytes]
    var error: FrameError

    def into_parts(
        deinit self,
    ) -> Tuple[PreparedValues[EncodingBytes], FrameError]:
        return self.completed^, self.error^

    def write_to(self, mut writer: Some[Writer]):
        writer.write("FrameDecodeFailure(", self.error, ")")


def _append[
    T: Movable & Deinitable
](
    mut values: PreparedValues[T], var value: T, memory: PreparedMemory
) raises MemoryError:
    if len(values) == values.capacity():
        var required = _checked_add(len(values), 1)
        var grown = max(required, 4)
        if values.capacity() <= Int.max // 2:
            grown = max(grown, values.capacity() * 2)
        try:
            values.reserve_capacity(memory, grown)
        except error:
            if grown > required:
                values.reserve_capacity(memory, required)
            else:
                raise error^
    values.append(value^)


struct FrameDecoder(Movable):
    var _memory: PreparedMemory
    var _policy: FramePolicy
    var _header: Array[UInt8, FRAME_HEADER_LENGTH]
    var _used: Int
    var _expected: Int
    var _payload: Optional[EncodingBytes]
    var _poison: Optional[FrameError]

    def __init__(
        out self, policy: FramePolicy, memory: PreparedMemory
    ) raises MemoryError:
        self._memory = memory.try_clone()
        self._policy = policy.copy()
        self._header = Array[UInt8, FRAME_HEADER_LENGTH](fill=0)
        self._used = 0
        self._expected = -1
        self._payload = None
        self._poison = None

    @staticmethod
    def new(
        policy: FramePolicy, memory: PreparedMemory
    ) raises MemoryError -> Self:
        return Self(policy, memory)

    def _failed(
        mut self,
        var completed: PreparedValues[EncodingBytes],
        error: FrameError,
    ) -> Outcome[PreparedValues[EncodingBytes], FrameDecodeFailure]:
        self._poison = error.copy()
        self._payload = None
        return Outcome[
            PreparedValues[EncodingBytes], FrameDecodeFailure
        ].failure(FrameDecodeFailure(completed^, error.copy()))

    def push(
        mut self, input: Span[mut=False, UInt8, _]
    ) -> Outcome[PreparedValues[EncodingBytes], FrameDecodeFailure]:
        comptime Result = Outcome[
            PreparedValues[EncodingBytes], FrameDecodeFailure
        ]
        # Empty vectors allocate no backing; all subsequent growth is selected
        # by the retained application memory, without a fixed result-count cap.
        var completed = PreparedValues[EncodingBytes].empty()
        if self._poison:
            return Result.failure(
                FrameDecodeFailure(completed^, self._poison.value().copy())
            )
        for byte in input:
            if self._expected < 0:
                self._header[self._used] = byte
                self._used += 1
                if self._used < FRAME_HEADER_LENGTH:
                    continue
                try:
                    self._expected = _length(Span(self._header), self._policy)
                except error:
                    return self._failed(completed^, error)
                self._used = 0
                try:
                    self._payload = EncodingBytes(self._memory)
                    self._payload.value().reserve_exact(self._expected)
                    if self._expected == 0:
                        _append(completed, self._payload.take(), self._memory)
                        self._expected = -1
                except error:
                    return self._failed(completed^, FrameError.backing(error))
            else:
                try:
                    self._payload.value().append(byte)
                    if len(self._payload.value()) == self._expected:
                        _append(completed, self._payload.take(), self._memory)
                        self._expected = -1
                except error:
                    return self._failed(completed^, FrameError.backing(error))
        return Result.success(completed^)

    def finish(self) raises FrameError:
        if self._poison:
            raise self._poison.value().copy()
        if self._expected >= 0:
            var received = 0
            if self._payload:
                received = len(self._payload.value())
            raise FrameError.protocol(
                FrameError.truncated, received, self._expected
            )
        if self._used:
            raise FrameError.protocol(
                FrameError.truncated, self._used, FRAME_HEADER_LENGTH
            )
