"""Prepared incremental line framing with the Rust NDJSON policies."""
from .bytes import PreparedBytePool, PreparedBytes
from .batch import PreparedBatch
from .result_sink import AppendableResults
from ..schema.prepared_array import PreparedJsonArray, PreparedJsonArrayPool
from std.builtin.rebind import rebind_var
from ..memory.storage import PreparedMemory, MemoryError
from ..core.outcome import Outcome


@fieldwise_init
struct NewlinePolicy(ImplicitlyCopyable):
    var allows_crlf: Bool

    @staticmethod
    def lf() -> Self:
        return Self(False)

    @staticmethod
    def accept_crlf() -> Self:
        return Self(True)


@fieldwise_init
struct BlankLinePolicy(ImplicitlyCopyable):
    var skips: Bool

    @staticmethod
    def reject() -> Self:
        return Self(False)

    @staticmethod
    def skip() -> Self:
        return Self(True)


@fieldwise_init
struct FinalLinePolicy(ImplicitlyCopyable):
    var allows_eof: Bool

    @staticmethod
    def require_newline() -> Self:
        return Self(False)

    @staticmethod
    def accept_eof() -> Self:
        return Self(True)


@fieldwise_init
struct NdjsonError(Copyable, Movable, Writable):
    var code: Int
    var maximum: Int
    var observed: Int
    var memory: Optional[MemoryError]

    comptime line_too_long = 1
    comptime length_overflow = 2
    comptime blank_line = 3
    comptime invalid_carriage_return = 4
    comptime truncated_line = 5
    comptime invalid_policy = 6
    comptime backing_refused = 7
    comptime internal_bounds = 8

    @staticmethod
    def framing(code: Int, maximum: Int = 0, observed: Int = 0) -> Self:
        return Self(code, maximum, observed, None)

    @staticmethod
    def backing(error: MemoryError) -> Self:
        return Self(
            Self.backing_refused, error.available, error.requested, error.copy()
        )


struct NdjsonPolicy(ImplicitlyCopyable):
    var maximum_line: Int
    var newline: NewlinePolicy
    var blank: BlankLinePolicy
    var final_line: FinalLinePolicy

    def __init__(
        out self,
        maximum_line: Int,
        newline: NewlinePolicy,
        blank: BlankLinePolicy,
        final_line: FinalLinePolicy,
    ) raises NdjsonError:
        if maximum_line <= 0:
            raise NdjsonError.framing(NdjsonError.invalid_policy)
        self.maximum_line = maximum_line
        self.newline = newline
        self.blank = blank
        self.final_line = final_line


@fieldwise_init
struct PreparedNdjsonError(Copyable, Movable, Writable):
    var kind: Int
    var framing: Optional[NdjsonError]
    var memory: Optional[MemoryError]
    var code: Int
    var maximum: Int
    var observed: Int

    comptime Framing = 1
    comptime Memory = 2

    @staticmethod
    def from_error(error: NdjsonError) -> Self:
        if error.memory:
            return Self(
                Self.Memory,
                None,
                error.memory.value().copy(),
                error.code,
                error.maximum,
                error.observed,
            )
        return Self(
            Self.Framing,
            error.copy(),
            None,
            error.code,
            error.maximum,
            error.observed,
        )


@fieldwise_init
struct _NdjsonDecodeFailure[A: Movable & Deinitable](Movable, Writable):
    var completed: Optional[Self.A]
    var error: PreparedNdjsonError

    def write_to(self, mut writer: Some[Writer]):
        writer.write("PreparedNdjsonDecodeFailure(", self.error, ")")


comptime PreparedNdjsonDecodeFailure = _NdjsonDecodeFailure[
    PreparedJsonArray[PreparedBytes]
]
comptime FixedNdjsonDecodeFailure[capacity: Int] = _NdjsonDecodeFailure[
    PreparedBatch[PreparedBytes, capacity]
]


struct PreparedNdjsonDecoder(Movable):
    var _pool: PreparedBytePool
    var _policy: NdjsonPolicy
    var _pending: Optional[PreparedBytes]
    var _poison: Optional[NdjsonError]

    def __init__(
        out self, policy: NdjsonPolicy, pool: PreparedBytePool
    ) raises MemoryError:
        self._pool = pool.try_clone()
        self._policy = policy
        self._pending = None
        self._poison = None

    @staticmethod
    def prepare(
        policy: NdjsonPolicy, pool: PreparedBytePool
    ) raises MemoryError -> Self:
        return Self(policy, pool)

    def _failed[
        A: Movable & Deinitable
    ](
        mut self,
        var complete: A,
        var error: NdjsonError,
    ) -> Outcome[
        A,
        _NdjsonDecodeFailure[A],
    ]:
        self._poison = error.copy()
        self._pending = None
        return Outcome[
            A,
            _NdjsonDecodeFailure[A],
        ].failure(
            _NdjsonDecodeFailure[A](
                complete^, PreparedNdjsonError.from_error(error)
            )
        )

    def _process[
        A: AppendableResults
    ](mut self, input: Span[mut=False, UInt8, _], var complete: A) -> Outcome[
        A, _NdjsonDecodeFailure[A]
    ] where (A.Item == PreparedBytes):
        comptime Result = Outcome[A, _NdjsonDecodeFailure[A]]
        var start = 0
        for index in range(len(input)):
            if input[index] == UInt8(10):
                try:
                    self._extend(input[start:index])
                except error:
                    return self._failed(complete^, error.copy())
                var count = 0
                if case .some(ref line) = self._pending:
                    count = len(line)
                    if count != 0 and line.as_span()[count - 1] == UInt8(13):
                        if not self._policy.newline.allows_crlf:
                            return self._failed(
                                complete^,
                                NdjsonError.framing(
                                    NdjsonError.invalid_carriage_return
                                ),
                            )
                        try:
                            line.truncate(count - 1)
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
                        complete.append(
                            rebind_var[A.Item](self._pending.take())
                        )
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
                    self._pending = self._pool.checkout()
                self._pending.value().extend(input)
            except error:
                raise NdjsonError.backing(error)

    def push[
        capacity: Int
    ](
        mut self, input: Span[mut=False, UInt8, _], results: PreparedMemory
    ) -> Outcome[
        PreparedBatch[PreparedBytes, capacity],
        FixedNdjsonDecodeFailure[capacity],
    ]:
        comptime Result = Outcome[
            PreparedBatch[PreparedBytes, capacity],
            FixedNdjsonDecodeFailure[capacity],
        ]
        if self._poison:
            return Result.failure(
                FixedNdjsonDecodeFailure[capacity](
                    None, PreparedNdjsonError.from_error(self._poison.value())
                )
            )
        var complete: PreparedBatch[PreparedBytes, capacity]
        try:
            complete = PreparedBatch[PreparedBytes, capacity](results)
        except error:
            return Result.failure(
                FixedNdjsonDecodeFailure[capacity](
                    None,
                    PreparedNdjsonError.from_error(NdjsonError.backing(error)),
                )
            )
        return self._process[PreparedBatch[PreparedBytes, capacity]](
            input, complete^
        )

    def push(
        mut self,
        input: Span[mut=False, UInt8, _],
        results: PreparedJsonArrayPool[PreparedBytes],
    ) -> Outcome[PreparedJsonArray[PreparedBytes], PreparedNdjsonDecodeFailure]:
        comptime Result = Outcome[
            PreparedJsonArray[PreparedBytes], PreparedNdjsonDecodeFailure
        ]
        if self._poison:
            return Result.failure(
                PreparedNdjsonDecodeFailure(
                    None, PreparedNdjsonError.from_error(self._poison.value())
                )
            )
        var complete: PreparedJsonArray[PreparedBytes]
        try:
            complete = results.reserve()
        except error:
            return Result.failure(
                PreparedNdjsonDecodeFailure(
                    None,
                    PreparedNdjsonError.from_error(NdjsonError.backing(error)),
                )
            )
        return self._process[PreparedJsonArray[PreparedBytes]](input, complete^)

    def _finish(deinit self) raises NdjsonError -> Optional[PreparedBytes]:
        if case .some(ref poison) = self._poison:
            raise poison.copy()
        if not self._pending or len(self._pending.value()) == 0:
            return None
        if not self._policy.final_line.allows_eof:
            raise NdjsonError.framing(NdjsonError.truncated_line)
        ref line = self._pending.value()
        if line.as_span()[len(line) - 1] == UInt8(13):
            raise NdjsonError.framing(NdjsonError.invalid_carriage_return)
        if len(line) > self._policy.maximum_line:
            raise NdjsonError.framing(
                NdjsonError.line_too_long, self._policy.maximum_line, len(line)
            )
        return self._pending.take()

    def finish(
        deinit self,
    ) raises PreparedNdjsonError -> Optional[PreparedBytes]:
        try:
            return self^._finish()
        except error:
            raise PreparedNdjsonError.from_error(error)
