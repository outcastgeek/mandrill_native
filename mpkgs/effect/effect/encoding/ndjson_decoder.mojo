"""Ordinary NDJSON framing with growing R-funded line and result vectors."""
from .owned import EncodingBytes
from .frame_decoder import _append
from .ndjson import NdjsonPolicy, NdjsonError
from ..memory.buffer import PreparedValues
from ..memory.storage import PreparedMemory, MemoryError
from ..core.outcome import Outcome


@fieldwise_init
struct NdjsonDecodeFailure(Movable, Writable):
    var completed: PreparedValues[EncodingBytes]
    var error: NdjsonError

    def write_to(self, mut writer: Some[Writer]):
        writer.write("NdjsonDecodeFailure(", self.error, ")")


struct NdjsonDecoder(Movable):
    var _memory: PreparedMemory
    var _policy: NdjsonPolicy
    var _pending: Optional[EncodingBytes]
    var _poison: Optional[NdjsonError]

    def __init__(
        out self, policy: NdjsonPolicy, memory: PreparedMemory
    ) raises MemoryError:
        self._memory = memory.try_clone()
        self._policy = policy
        self._pending = None
        self._poison = None

    @staticmethod
    def new(
        policy: NdjsonPolicy, memory: PreparedMemory
    ) raises MemoryError -> Self:
        return Self(policy, memory)

    def _failed(
        mut self,
        var complete: PreparedValues[EncodingBytes],
        error: NdjsonError,
    ) -> Outcome[PreparedValues[EncodingBytes], NdjsonDecodeFailure]:
        self._poison = error.copy()
        self._pending = None
        return Outcome[
            PreparedValues[EncodingBytes], NdjsonDecodeFailure
        ].failure(NdjsonDecodeFailure(complete^, error.copy()))

    def push(
        mut self, input: Span[mut=False, UInt8, _]
    ) -> Outcome[PreparedValues[EncodingBytes], NdjsonDecodeFailure]:
        comptime Result = Outcome[
            PreparedValues[EncodingBytes], NdjsonDecodeFailure
        ]
        var complete = PreparedValues[EncodingBytes].empty()
        if self._poison:
            return Result.failure(
                NdjsonDecodeFailure(complete^, self._poison.value().copy())
            )
        var start = 0
        for index in range(len(input)):
            if input[index] == UInt8(10):
                try:
                    self._extend(input[start:index])
                except error:
                    return self._failed(complete^, error.copy())
                var count = 0
                if self._pending:
                    count = len(self._pending.value())
                    if count and self._pending.value().as_slice()[
                        count - 1
                    ] == UInt8(13):
                        if not self._policy.newline.allows_crlf:
                            return self._failed(
                                complete^,
                                NdjsonError.framing(
                                    NdjsonError.invalid_carriage_return
                                ),
                            )
                        try:
                            self._pending.value().truncate(count - 1)
                        except error:
                            return self._failed(
                                complete^, NdjsonError.backing(error)
                            )
                        count -= 1
                if count > self._policy.maximum_line:
                    return self._failed(
                        complete^,
                        NdjsonError.framing(
                            NdjsonError.line_too_long,
                            self._policy.maximum_line,
                            count,
                        ),
                    )
                if count == 0:
                    if not self._policy.blank.skips:
                        return self._failed(
                            complete^,
                            NdjsonError.framing(NdjsonError.blank_line),
                        )
                else:
                    try:
                        _append(complete, self._pending.take(), self._memory)
                    except error:
                        return self._failed(
                            complete^, NdjsonError.backing(error)
                        )
                start = index + 1
        try:
            self._extend(input[start:])
        except error:
            return self._failed(complete^, error.copy())
        return Result.success(complete^)

    def _extend(mut self, input: Span[mut=False, UInt8, _]) raises NdjsonError:
        var used = 0
        if self._pending:
            used = len(self._pending.value())
        if len(input) > Int.max - used or (
            self._policy.maximum_line == Int.max
            and self._policy.newline.allows_crlf
        ):
            raise NdjsonError.framing(NdjsonError.length_overflow)
        var length = used + len(input)
        var allowance = self._policy.maximum_line + Int(
            self._policy.newline.allows_crlf
        )
        if length > allowance:
            raise NdjsonError.framing(
                NdjsonError.line_too_long, self._policy.maximum_line, length
            )
        if len(input):
            try:
                if not self._pending:
                    self._pending = EncodingBytes(self._memory)
                self._pending.value().extend(input)
            except error:
                raise NdjsonError.backing(error)

    def finish(deinit self) raises NdjsonError -> Optional[EncodingBytes]:
        if self._poison:
            raise self._poison.value().copy()
        if not self._pending or len(self._pending.value()) == 0:
            return None
        if not self._policy.final_line.allows_eof:
            raise NdjsonError.framing(NdjsonError.truncated_line)
        ref line = self._pending.value()
        if line.as_slice()[len(line) - 1] == UInt8(13):
            raise NdjsonError.framing(NdjsonError.invalid_carriage_return)
        if len(line) > self._policy.maximum_line:
            raise NdjsonError.framing(
                NdjsonError.line_too_long, self._policy.maximum_line, len(line)
            )
        return self._pending.take()
