"""Application-selected console output and physically bounded formatting."""
from std.io.error import IOError
from std.sync import Mutex
from std.io.file import _platform_write
from std.sys import stdout, stderr
from .text import PreparedText
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.computation import Effect, Exit, HasMemory
from ..core.outcome import (
    Defect,
    FailureReason,
    Refusal,
    Utf8Diagnostic,
    LibraryDefect,
)
from ..encoding.bytes import PreparedBytePool, SharedPreparedBytes
from ..encoding.owned import EncodingBytes
from ..encoding.text import RegionalText
from ..memory.storage import (
    CACHE_LINE_ALIGNMENT,
    MemoryError,
    PreparedMemory,
    Region,
    RegionKey,
    SharedSlot,
    Reservation,
)


@fieldwise_init
struct ConsoleChannel(Equatable, ImplicitlyCopyable):
    var code: Int
    comptime output = Self(0)
    comptime error = Self(1)

    def __eq__(self, other: Self) -> Bool:
        return self.code == other.code


trait Console(Deinitable, Movable):
    def write(
        mut self, channel: ConsoleChannel, message: StringSpan
    ) raises Defect:
        ...


trait HasConsole(Movable):
    comptime ConsoleType: Console

    def console(ref self) -> ref[self] Self.ConsoleType:
        ...


struct _ConsoleState(Movable, UnsafeAuditedCapture):
    var line: Mutex[Int]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # Stock Mutex owns an inline native mutex and fixed Int, no application borrow.
        pass

    def __init__(out self):
        self.line = Mutex[Int](0)


struct ConsoleOutput(Movable):
    """Stock standard streams; aliases serialize complete lines over one mutex.

    Explicit controls retain provider state and preadmit each I/O diagnostic.
    A refused diagnostic reservation prevents all output for that call.
    """

    var _state: SharedSlot[_ConsoleState]
    var _diagnostics: PreparedMemory

    def __init__(out self, controls: PreparedMemory) raises MemoryError:
        self._diagnostics = controls.try_clone()
        self._state = (
            controls.reserve[_ConsoleState]()
            .initialize(_ConsoleState())
            .share()
        )

    def __init__(
        out self,
        *,
        var state: SharedSlot[_ConsoleState],
        var diagnostics: PreparedMemory,
    ):
        self._state = state^
        self._diagnostics = diagnostics^

    def try_clone(self) raises MemoryError -> Self:
        return Self(
            state=self._state.try_clone(),
            diagnostics=self._diagnostics.try_clone(),
        )

    @staticmethod
    def _write_all(
        channel: ConsoleChannel, message: Span[mut=False, UInt8, _]
    ) raises IOError:
        var selected = stdout if channel == .output else stderr
        var written = 0
        while written < len(message):
            # Stock FileHandle helper borrows the descriptor without closing it.
            var count = Int(_platform_write(selected._value, message[written:]))
            if count < 0:
                raise IOError.last_os_error("write")
            if count == 0:
                raise IOError(
                    .write_zero,
                    "failed to write whole buffer",
                    operation="write",
                )
            written += count

    def write(
        mut self, channel: ConsoleChannel, message: StringSpan
    ) raises Defect:
        self.write_fmt(channel, message)

    def write_fmt[
        T: Writable
    ](mut self, channel: ConsoleChannel, value: T) raises Defect:
        if channel != .output and channel != .error:
            raise Defect.library(LibraryDefect.InvalidConsoleChannel)
        var diagnostic: Reservation[EncodingBytes]
        var diagnostic_bytes: EncodingBytes
        try:
            diagnostic = self._diagnostics.reserve[EncodingBytes]()
            diagnostic_bytes = EncodingBytes(self._diagnostics)
        except error:
            raise Defect.from_memory(error)
        # Interior synchronization only: this retained shared state owns the
        # mutex; its protected Int is never exposed outside the stock guard.
        var pointer = self._state._unsafe_mut_pointer()
        ref state = pointer[]
        var line = state.line.lock()
        var writer = _ConsoleWriter(channel)
        value.write_to(writer)
        var failure: Optional[IOError] = None
        try:
            writer.finish()
        except error:
            failure = error^
        _ = line^
        _ = self._state
        if failure:
            var error = failure.take()
            var text: RegionalText
            try:
                error.write_to(diagnostic_bytes)
                text = RegionalText.from_reserved(
                    diagnostic_bytes^, diagnostic^
                )
            except capacity:
                raise Defect.from_memory(capacity)
            raise Defect.from_io_text(text^)


struct StandardConsole(Console):
    """Standard-stream provider bound to one explicit shared output service."""

    var _output: ConsoleOutput

    def __init__(out self, var output: ConsoleOutput):
        self._output = output^

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._output.try_clone())

    def write(
        mut self, channel: ConsoleChannel, message: StringSpan
    ) raises Defect:
        self._output.write(channel, message)

    def write_fmt[
        T: Writable
    ](mut self, channel: ConsoleChannel, value: T) raises Defect:
        self._output.write_fmt(channel, value)


struct _ConsoleWriter(Writer):
    var channel: ConsoleChannel
    var failure: Optional[IOError]

    def __init__(out self, channel: ConsoleChannel):
        self.channel = channel
        self.failure = None

    def write_bytes(mut self, bytes: Span[mut=False, UInt8, _]):
        if self.failure:
            return
        try:
            ConsoleOutput._write_all(self.channel, bytes)
        except error:
            self.failure = error^

    def write_string(mut self, value: StringSpan):
        self.write_bytes(value.as_bytes())

    def finish(mut self) raises IOError:
        if self.failure:
            raise self.failure.take()
        ConsoleOutput._write_all(self.channel, StringSpan("\n").as_bytes())


@fieldwise_init
struct ConsoleFormatError(ImplicitlyCopyable, Movable):
    var code: Int


struct PreparedConsoleError(Movable, UnsafeAuditedCapture):
    """Staging memory, formatter refusal and output defect remain distinct."""

    var kind: Int
    var _memory: Optional[MemoryError]
    var _formatter: Optional[ConsoleFormatError]
    var _output: Optional[Defect]
    comptime Memory = 1
    comptime Formatter = 2
    comptime Output = 3

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[MemoryError]()
        require_owned_capture[ConsoleFormatError]()
        require_owned_capture[Defect]()

    def __init__(out self, error: MemoryError):
        self.kind = Self.Memory
        self._memory = error.copy()
        self._formatter = None
        self._output = None

    def __init__(out self, error: ConsoleFormatError):
        self.kind = Self.Formatter
        self._memory = None
        self._formatter = error
        self._output = None

    def __init__(out self, var error: Defect):
        self.kind = Self.Output
        self._memory = None
        self._formatter = None
        self._output = error^

    def memory(self) -> Optional[MemoryError]:
        return self._memory.copy()

    def formatter(self) -> Optional[ConsoleFormatError]:
        return self._formatter.copy()

    def output(ref self) -> ref[self] Optional[Defect]:
        return self._output


struct PreparedConsole(Movable):
    var messages: PreparedBytePool

    @staticmethod
    def storage_bytes(
        slots: Int,
        bytes_per_message: Int,
        alignment: Int = CACHE_LINE_ALIGNMENT,
    ) raises MemoryError -> Int:
        if slots <= 0:
            raise MemoryError(MemoryError.InvalidLayout, slots, 1)
        return PreparedBytePool.storage_bytes(
            slots, bytes_per_message, alignment
        )

    @staticmethod
    def prepare[
        Tag: AnyType
    ](
        var slots: Region[Tag],
        backing: PreparedMemory,
        controls: PreparedMemory,
        bytes_per_message: Int,
    ) raises MemoryError -> Self:
        return Self(slots^, backing, controls, bytes_per_message)

    def __init__[
        Tag: AnyType
    ](
        out self,
        var slots: Region[Tag],
        backing: PreparedMemory,
        controls: PreparedMemory,
        bytes_per_message: Int,
    ) raises MemoryError:
        if slots.select(RegionKey[Tag]()).usage().capacity <= 0:
            raise MemoryError(MemoryError.InvalidLayout, 0, 1)
        self.messages = PreparedBytePool(
            slots^, backing, controls, bytes_per_message
        )

    def __init__(out self, var messages: PreparedBytePool):
        self.messages = messages^

    def try_clone(self) raises MemoryError -> Self:
        return Self(self.messages.try_clone())

    def write_fmt[
        C: Console,
        F: def(mut PreparedText) raises ConsoleFormatError -> None,
    ](
        self, mut console: C, channel: ConsoleChannel, formatter: F
    ) raises PreparedConsoleError:
        var text: PreparedText
        try:
            text = PreparedText(self.messages.checkout())
        except error:
            raise PreparedConsoleError(error)
        try:
            formatter(text)
        except error:
            # Checked formatting retains its first physical refusal even when
            # the formatter also reports an independent formatting error.
            try:
                text.check()
            except memory:
                raise PreparedConsoleError(memory)
            raise PreparedConsoleError(error)
        try:
            text.check()
        except error:
            raise PreparedConsoleError(error)
        var message: StringSpan[origin_of(text)]
        try:
            message = text.as_str()
        except error:
            raise PreparedConsoleError(ConsoleFormatError(error.valid_up_to()))
        try:
            console.write(channel, message)
        except error:
            raise PreparedConsoleError(error^)

    def write_fmt[
        C: Console, T: Writable
    ](
        self,
        mut console: C,
        channel: ConsoleChannel,
        value: T,
    ) raises PreparedConsoleError:
        def format(mut text: PreparedText) raises ConsoleFormatError {value}:
            value.write_to(text)

        self.write_fmt(console, channel, format)

    def write[
        C: Console
    ](
        self,
        mut console: C,
        channel: ConsoleChannel,
        message: Span[mut=False, UInt8, _],
    ) raises PreparedConsoleError:
        def format(mut text: PreparedText) raises ConsoleFormatError {message}:
            text.write_bytes(message)

        self.write_fmt(console, channel, format)

    def write[
        C: Console
    ](
        self,
        mut console: C,
        channel: ConsoleChannel,
        message: StringSpan,
    ) raises PreparedConsoleError:
        self.write(console, channel, message.as_bytes())


@fieldwise_init
struct _Message[T: Movable & Deinitable](Movable):
    var channel: ConsoleChannel
    var message: Self.T


def _write_text[
    E: Movable & Deinitable, R: HasMemory & HasConsole
](input: _Message[RegionalText], mut env: R,) -> Exit[NoneType, E]:
    try:
        env.console().write(input.channel, input.message.as_str())
        return Exit[NoneType, E].success(None)
    except error:
        return Exit[NoneType, E].failure(FailureReason[E].defected(error^))


def _write_prepared[
    E: Movable & Deinitable, R: HasMemory & HasConsole
](input: _Message[SharedPreparedBytes], mut env: R,) -> Exit[NoneType, E]:
    var diagnostic: Reservation[EncodingBytes]
    try:
        diagnostic = env.memory().reserve[EncodingBytes]()
    except error:
        return Exit[NoneType, E].failure(
            FailureReason[E].refused(
                Refusal(error.requested, error.available, 0, error.code)
            )
        )
    var message: StringSpan[origin_of(input)]
    try:
        message = StringSpan(from_utf8=input.message.as_span())
    except error:
        if case .some(details) = Utf8Diagnostic.check(input.message.as_span()):
            var text: RegionalText
            try:
                var bytes = EncodingBytes(env.memory())
                error.write_to(bytes)
                text = RegionalText.from_reserved(bytes^, diagnostic^)
            except capacity:
                return Exit[NoneType, E].failure(
                    FailureReason[E].refused(
                        Refusal(
                            capacity.requested,
                            capacity.available,
                            0,
                            capacity.code,
                        )
                    )
                )
            return Exit[NoneType, E].failure(
                FailureReason[E].defected(Defect.from_utf8_text(text^, details))
            )
        return Exit[NoneType, E].failure(
            FailureReason[E].defected(Defect.library(LibraryDefect.InvalidUtf8))
        )
    _ = diagnostic^
    try:
        env.console().write(input.channel, message)
        return Exit[NoneType, E].success(None)
    except error:
        return Exit[NoneType, E].failure(FailureReason[E].defected(error^))


def console_write[
    E: Movable & Deinitable,
    R: HasMemory & HasConsole,
    on_memory: def(MemoryError) thin -> E,
](
    channel: ConsoleChannel, var message: String, mut storage: PreparedMemory
) -> Effect[NoneType, E, R]:
    var regional: RegionalText
    try:
        regional = RegionalText.from_text(StringSpan(message), storage)
    except error:
        return Effect[NoneType, E, R].refused(error^, on_memory)
    return console_write[E, R, on_memory](channel, regional^, storage)


def console_write[
    E: Movable & Deinitable,
    R: HasMemory & HasConsole,
    on_memory: def(MemoryError) thin -> E,
](
    channel: ConsoleChannel,
    var message: RegionalText,
    mut storage: PreparedMemory,
) -> Effect[NoneType, E, R]:
    return Effect[NoneType, E, R].leaf_reason[
        _Message[RegionalText], _write_text[E, R], on_memory
    ](_Message(channel, message^), storage)


def console_write[
    E: Movable & Deinitable,
    R: HasMemory & HasConsole,
    on_memory: def(MemoryError) thin -> E,
](
    channel: ConsoleChannel,
    var message: SharedPreparedBytes,
    mut storage: PreparedMemory,
) -> Effect[NoneType, E, R]:
    return Effect[NoneType, E, R].leaf_reason[
        _Message[SharedPreparedBytes], _write_prepared[E, R], on_memory
    ](_Message(channel, message^), storage)
