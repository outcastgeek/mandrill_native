"""Rust format 1: version octet and big-endian u64 payload length."""
from .bytes import PreparedBytePool, PreparedBytes, ByteBuffer
from .batch import PreparedBatch
from ..schema.prepared_array import PreparedJsonArray, PreparedJsonArrayPool
from .result_sink import AppendableResults
from std.builtin.rebind import rebind_var
from ..memory.storage import PreparedMemory, MemoryError
from ..core.outcome import Outcome

comptime FRAME_HEADER_LENGTH = 9


@fieldwise_init
struct FrameError(Copyable, Movable, Writable):
    var code: Int
    var actual: Int
    var expected: Int
    var memory: Optional[MemoryError]

    comptime unsupported_version = 1
    comptime length_overflow = 2
    comptime payload_too_large = 3
    comptime truncated = 4
    comptime invalid_policy = 5
    comptime backing_refused = 6
    comptime internal_bounds = 7

    @staticmethod
    def protocol(code: Int, actual: Int = 0, expected: Int = 0) -> Self:
        return Self(code, actual, expected, None)

    @staticmethod
    def backing(error: MemoryError) -> Self:
        return Self(
            Self.backing_refused, error.requested, error.available, error.copy()
        )


struct FramePolicy(Copyable, Movable):
    var maximum_payload: Int

    def __init__(out self, maximum_payload: Int) raises FrameError:
        if maximum_payload <= 0:
            raise FrameError.protocol(FrameError.invalid_policy)
        self.maximum_payload = maximum_payload


def _length(
    header: Span[mut=False, UInt8, _], policy: FramePolicy
) raises FrameError -> Int:
    if header[0] != UInt8(1):
        raise FrameError.protocol(
            FrameError.unsupported_version, Int(header[0]), 1
        )
    var length = UInt64(0)
    for index in range(1, FRAME_HEADER_LENGTH):
        length = (length << 8) | UInt64(header[index])
    if length > UInt64(Int.max):
        raise FrameError.protocol(FrameError.length_overflow)
    var count = Int(length)
    if count > policy.maximum_payload:
        raise FrameError.protocol(
            FrameError.payload_too_large, count, policy.maximum_payload
        )
    return count


@fieldwise_init
struct CompleteFrames[origin: ImmOrigin](Movable):
    """0 missing, 1 one borrowed payload, 2 at least two valid frames."""

    var count: Int
    var payload: Span[mut=False, UInt8, Self.origin]


def complete_frames[
    origin: ImmOrigin
](
    input: Span[mut=False, UInt8, origin],
    policy: FramePolicy,
) raises FrameError -> CompleteFrames[origin]:
    var offset = 0
    var result = CompleteFrames[origin](0, Span[mut=False, UInt8, origin]())
    while offset < len(input):
        if len(input) - offset < FRAME_HEADER_LENGTH:
            raise FrameError.protocol(
                FrameError.truncated, len(input) - offset, FRAME_HEADER_LENGTH
            )
        var length = _length(
            input[offset : offset + FRAME_HEADER_LENGTH], policy
        )
        offset += FRAME_HEADER_LENGTH
        if len(input) - offset < length:
            raise FrameError.protocol(
                FrameError.truncated, len(input) - offset, length
            )
        if result.count == 0:
            result.payload = input[offset : offset + length]
        result.count = min(result.count + 1, 2)
        offset += length
    return result^


trait _FrameOutput(Sized):
    def capacity(self) -> Int:
        ...

    def extend(mut self, input: Span[mut=False, UInt8, _]) raises MemoryError:
        ...


__extension PreparedBytes(_FrameOutput):
    pass


__extension ByteBuffer(_FrameOutput):
    pass


def _encode_frame_into[
    Output: _FrameOutput
](
    payload: Span[mut=False, UInt8, _],
    mut output: Output,
    policy: FramePolicy,
) raises FrameError:
    if len(payload) > policy.maximum_payload:
        raise FrameError.protocol(
            FrameError.payload_too_large, len(payload), policy.maximum_payload
        )
    if len(payload) > Int.max - FRAME_HEADER_LENGTH:
        raise FrameError.protocol(FrameError.length_overflow)
    var total = len(payload) + FRAME_HEADER_LENGTH
    if len(output) > Int.max - total:
        raise FrameError.protocol(FrameError.length_overflow)
    total += len(output)
    if total > output.capacity():
        raise FrameError.backing(
            MemoryError(
                MemoryError.ValueTooLarge,
                total,
                output.capacity(),
            )
        )
    var header = Array[UInt8, FRAME_HEADER_LENGTH](fill=0)
    header[0] = 1
    var length = UInt64(len(payload))
    for index in range(8):
        header[8 - index] = UInt8(length & 255)
        length >>= 8
    # All capacity checks precede writes; no fallible caller callback occurs.
    try:
        output.extend(Span(header))
        output.extend(payload)
    except error:
        raise FrameError.backing(error)


@fieldwise_init
struct PreparedFrameError(Copyable, Movable, Writable):
    var kind: Int
    var framing: Optional[FrameError]
    var memory: Optional[MemoryError]
    var code: Int
    var actual: Int
    var expected: Int

    comptime Framing = 1
    comptime Memory = 2

    @staticmethod
    def from_error(error: FrameError) -> Self:
        if error.memory:
            return Self(
                Self.Memory,
                None,
                error.memory.value().copy(),
                error.code,
                error.actual,
                error.expected,
            )
        return Self(
            Self.Framing,
            error.copy(),
            None,
            error.code,
            error.actual,
            error.expected,
        )


def encode_frame_into(
    payload: Span[mut=False, UInt8, _],
    mut output: PreparedBytes,
    policy: FramePolicy,
) raises PreparedFrameError:
    try:
        _encode_frame_into(payload, output, policy)
    except error:
        raise PreparedFrameError.from_error(error)


def encode_frame_into(
    payload: Span[mut=False, UInt8, _],
    mut output: ByteBuffer,
    policy: FramePolicy,
) raises PreparedFrameError:
    try:
        _encode_frame_into(payload, output, policy)
    except error:
        raise PreparedFrameError.from_error(error)


@fieldwise_init
struct _FrameDecodeFailure[A: Movable & Deinitable](Movable, Writable):
    var completed: Optional[Self.A]
    var error: PreparedFrameError

    def write_to(self, mut writer: Some[Writer]):
        writer.write("PreparedFrameDecodeFailure(", self.error, ")")


comptime PreparedFrameDecodeFailure = _FrameDecodeFailure[
    PreparedJsonArray[PreparedBytes]
]
comptime FixedFrameDecodeFailure[capacity: Int] = _FrameDecodeFailure[
    PreparedBatch[PreparedBytes, capacity]
]


struct PreparedFrameDecoder(Movable):
    var _pool: PreparedBytePool
    var _policy: FramePolicy
    var _header: Array[UInt8, FRAME_HEADER_LENGTH]
    var _header_used: Int
    var _expected: Int
    var _payload: Optional[PreparedBytes]
    var _poison: Optional[FrameError]

    def __init__(
        out self, policy: FramePolicy, pool: PreparedBytePool
    ) raises MemoryError:
        self._pool = pool.try_clone()
        self._policy = policy.copy()
        self._header = Array[UInt8, FRAME_HEADER_LENGTH](fill=0)
        self._header_used = 0
        self._expected = -1
        self._payload = None
        self._poison = None

    @staticmethod
    def prepare(
        policy: FramePolicy, pool: PreparedBytePool
    ) raises MemoryError -> Self:
        return Self(policy, pool)

    def _failed[
        A: Movable & Deinitable
    ](
        mut self,
        var batch: A,
        var error: FrameError,
    ) -> Outcome[
        A,
        _FrameDecodeFailure[A],
    ]:
        self._poison = error.copy()
        self._payload = None
        return Outcome[
            A,
            _FrameDecodeFailure[A],
        ].failure(
            _FrameDecodeFailure[A](batch^, PreparedFrameError.from_error(error))
        )

    def _process[
        A: AppendableResults
    ](mut self, input: Span[mut=False, UInt8, _], var batch: A) -> Outcome[
        A, _FrameDecodeFailure[A]
    ] where (A.Item == PreparedBytes):
        comptime Result = Outcome[A, _FrameDecodeFailure[A]]
        for byte in input:
            if self._expected < 0:
                self._header[self._header_used] = byte
                self._header_used += 1
                if self._header_used != FRAME_HEADER_LENGTH:
                    continue
                try:
                    self._expected = _length(Span(self._header), self._policy)
                except error:
                    return self._failed[A](batch^, error^)
                self._header_used = 0
                try:
                    if self._expected == 0:
                        batch.append(rebind_var[A.Item](PreparedBytes()))
                        self._expected = -1
                    else:
                        self._payload = self._pool.checkout()
                        var capacity = self._payload.value().capacity()
                        if self._expected > capacity:
                            raise MemoryError(
                                MemoryError.ValueTooLarge,
                                self._expected,
                                capacity,
                            )
                except error:
                    return self._failed[A](batch^, FrameError.backing(error))
            else:
                try:
                    self._payload.value().append(byte)
                    if len(self._payload.value()) == self._expected:
                        batch.append(rebind_var[A.Item](self._payload.take()))
                        self._expected = -1
                except error:
                    return self._failed[A](batch^, FrameError.backing(error))
        return Result.success(batch^)

    def push[
        capacity: Int
    ](
        mut self,
        input: Span[mut=False, UInt8, _],
        results: PreparedMemory,
    ) -> Outcome[
        PreparedBatch[PreparedBytes, capacity],
        FixedFrameDecodeFailure[capacity],
    ]:
        comptime Result = Outcome[
            PreparedBatch[PreparedBytes, capacity],
            FixedFrameDecodeFailure[capacity],
        ]
        if case .some(ref poison) = self._poison:
            return Result.failure(
                FixedFrameDecodeFailure[capacity](
                    None, PreparedFrameError.from_error(poison)
                )
            )
        var batch: PreparedBatch[PreparedBytes, capacity]
        try:
            batch = PreparedBatch[PreparedBytes, capacity](results)
        except error:
            # No input consumed; result-array admission alone is retryable.
            return Result.failure(
                FixedFrameDecodeFailure[capacity](
                    None,
                    PreparedFrameError.from_error(FrameError.backing(error)),
                )
            )
        return self._process[PreparedBatch[PreparedBytes, capacity]](
            input, batch^
        )

    def push(
        mut self,
        input: Span[mut=False, UInt8, _],
        results: PreparedJsonArrayPool[PreparedBytes],
    ) -> Outcome[PreparedJsonArray[PreparedBytes], PreparedFrameDecodeFailure]:
        comptime Result = Outcome[
            PreparedJsonArray[PreparedBytes], PreparedFrameDecodeFailure
        ]
        if self._poison:
            return Result.failure(
                PreparedFrameDecodeFailure(
                    None, PreparedFrameError.from_error(self._poison.value())
                )
            )
        var batch: PreparedJsonArray[PreparedBytes]
        try:
            batch = results.reserve()
        except error:
            return Result.failure(
                PreparedFrameDecodeFailure(
                    None,
                    PreparedFrameError.from_error(FrameError.backing(error)),
                )
            )
        return self._process[PreparedJsonArray[PreparedBytes]](input, batch^)

    def _finish(self) raises FrameError:
        if case .some(ref poison) = self._poison:
            raise poison.copy()
        if self._expected >= 0:
            raise FrameError.protocol(
                FrameError.truncated, len(self._payload.value()), self._expected
            )
        if self._header_used != 0:
            raise FrameError.protocol(
                FrameError.truncated, self._header_used, FRAME_HEADER_LENGTH
            )

    def finish(self) raises PreparedFrameError:
        try:
            self._finish()
        except error:
            raise PreparedFrameError.from_error(error)
