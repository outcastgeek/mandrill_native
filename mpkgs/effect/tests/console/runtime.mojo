"""Prepared console staging, selected providers and lazy Effect delivery."""
from effect import (
    Effect,
    HasMemory,
    PreparedMemory,
    MemoryPlan,
    Partition,
    RegionKey,
    MemoryError,
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
    DefectKind,
    LibraryDefect,
)
from effect.services.console import (
    Console,
    ConsoleChannel,
    ConsoleFormatError,
    HasConsole,
    PreparedConsole,
    PreparedConsoleError,
    StandardConsole,
    ConsoleOutput,
    console_write,
)
from effect.services.text import PreparedText
from effect.encoding.bytes import PreparedBytePool
from effect.memory.storage import Region
from effect.encoding.bytes import ByteBuffer
from std.sys import size_of
from std.testing import assert_equal


@fieldwise_init
struct Recorder(Console):
    var calls: Int
    var checksum: Int
    var channel: ConsoleChannel
    var reject: Bool

    def write(
        mut self, channel: ConsoleChannel, message: StringSpan
    ) raises Defect:
        self.calls += 1
        if self.reject:
            raise Defect(7, "selected console refused")
        self.channel = channel
        self.checksum = 0
        for byte in message.as_bytes():
            self.checksum += Int(byte)


@fieldwise_init
struct Environment(HasConsole, HasMemory):
    comptime ConsoleType = Recorder
    var storage: PreparedMemory
    var selected: Recorder

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage

    def console(ref self) -> ref[self] Recorder:
        return self.selected


struct Errors(FailurePolicy):
    comptime E = Int

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> Int:
        return -reason.code

    def interruption(self) -> Int:
        return -100

    def provider_failure(self, reason: ProviderFailure) -> Int:
        return -200

    def defect(self, var reason: Defect) -> Int:
        if reason.kind() == DefectKind.Library(LibraryDefect.InvalidUtf8):
            if case .some(error) = reason.utf8_error():
                if error.valid_up_to == 0 and error.error_length == UInt(1):
                    return 901
            return -901
        return reason.code

    def finalization(self, var reason: Finalization[Int]) -> Int:
        return -400


struct MessageSlots:
    pass


struct MessageBytes:
    pass


struct Controls:
    pass


def on_memory(error: MemoryError) -> Int:
    return -error.code


def format(mut text: PreparedText) raises ConsoleFormatError:
    t"value {7}".write_to(text)


def formatter_refused(mut text: PreparedText) raises ConsoleFormatError:
    text.write_string("incomplete")
    raise ConsoleFormatError(9)


def overflow_then_refuse(mut text: PreparedText) raises ConsoleFormatError:
    text.write_string("this exceeds the admitted message buffer")
    raise ConsoleFormatError(10)


def main() raises:
    var plan = MemoryPlan(32768)
    var slots = plan.partition(Partition[MessageSlots](1, 256))
    var backing = plan.partition(Partition[MessageBytes](1, 64))
    var controls = plan.partition(Partition[Controls](2, 256))
    assert_equal(
        PreparedConsole.storage_bytes(1, 16),
        PreparedBytePool.storage_bytes(1, 16),
    )
    var prepared = PreparedConsole.prepare(
        slots^,
        backing.select(RegionKey[MessageBytes]()),
        controls.select(RegionKey[Controls]()),
        16,
    )
    _ = plan^.seal()
    var recorder = Recorder(0, 0, .output, False)
    try:
        prepared.write_fmt(recorder, .output, format)
    except:
        raise Error("unexpected prepared write failure")
    assert_equal(recorder.calls, 1)
    assert_equal(recorder.checksum, 628)
    var refused = 0
    try:
        prepared.write_fmt(recorder, .output, formatter_refused)
    except error:
        refused = error.kind
        assert_equal(error.formatter().value().code, 9)
    assert_equal(refused, PreparedConsoleError.Formatter)
    assert_equal(recorder.calls, 1)
    try:
        prepared.write(
            recorder,
            .output,
            StringSpan("this message exceeds its physical buffer").as_bytes(),
        )
    except error:
        refused = error.kind
        assert_equal(error.memory().value().code, MemoryError.ValueTooLarge)
    assert_equal(refused, PreparedConsoleError.Memory)
    assert_equal(recorder.calls, 1)
    try:
        prepared.write_fmt(recorder, .output, overflow_then_refuse)
    except error:
        assert_equal(error.kind, PreparedConsoleError.Memory)
        assert_equal(error.memory().value().code, MemoryError.ValueTooLarge)
    assert_equal(recorder.calls, 1)
    var held = prepared.messages.checkout()
    var alias = prepared.try_clone()
    try:
        alias.write(recorder, .output, StringSpan("held").as_bytes())
    except error:
        refused = error.kind
        assert_equal(error.memory().value().code, MemoryError.NoSlot)
    assert_equal(refused, PreparedConsoleError.Memory)
    assert_equal(recorder.calls, 1)
    _ = held^
    recorder.reject = True
    try:
        prepared.write(recorder, .error, StringSpan("refused").as_bytes())
    except error:
        refused = error.kind
        assert_equal(error.output().value().code, 7)
    assert_equal(refused, PreparedConsoleError.Output)
    recorder.reject = False
    try:
        prepared.write(recorder, .error, StringSpan("ok").as_bytes())
    except:
        raise Error("unexpected write after reclamation failure")
    assert_equal(recorder.calls, 3)
    assert_equal(recorder.channel.code, ConsoleChannel.error.code)
    try:
        prepared.write_fmt(recorder, .output, t"item {13}")
    except:
        raise Error("unexpected Writable format failure")
    assert_equal(recorder.calls, 4)
    assert_equal(recorder.checksum, 563)
    var empty_prepared = PreparedConsole(
        Region[MessageSlots](
            RegionKey[MessageSlots](), 1, size_of[ByteBuffer]()
        ),
        PreparedMemory(1, 0),
        controls.select(RegionKey[Controls]()),
        0,
    )
    try:
        empty_prepared.write(recorder, .output, StringSpan(""))
    except:
        raise Error("unexpected zero-capacity empty write failure")
    assert_equal(recorder.calls, 5)
    assert_equal(recorder.checksum, 0)
    try:
        empty_prepared.write(recorder, .output, StringSpan("x"))
    except error:
        assert_equal(error.kind, PreparedConsoleError.Memory)
    assert_equal(recorder.calls, 5)
    var invalid_utf8 = Array[UInt8, 1](fill=255)
    try:
        prepared.write(recorder, .output, Span(invalid_utf8))
    except error:
        assert_equal(error.kind, PreparedConsoleError.Formatter)
    assert_equal(recorder.calls, 5)

    var construction = PreparedMemory(12, 2048)
    var env = Environment(
        PreparedMemory(12, 2048), Recorder(0, 0, .output, False)
    )
    var program = console_write[Int, Environment, on_memory](
        .output, String("lazy"), construction
    )
    assert_equal(env.selected.calls, 0)
    try:
        _ = program.run(env, Errors()).take()
        _ = program.run(env, Errors()).take()
    except:
        raise Error("unexpected Effect console failure")
    assert_equal(env.selected.calls, 2)
    env.selected.reject = True
    try:
        _ = program.run(env, Errors()).take()
    except error:
        assert_equal(error, 7)
    assert_equal(env.selected.calls, 3)
    env.selected.reject = False
    var bytes = prepared.messages.checkout()
    bytes.extend(StringSpan("shared").as_bytes())
    var shared_controls = PreparedMemory(2, 1024)
    var shared = bytes^.share(shared_controls)
    var prepared_program = console_write[Int, Environment, on_memory](
        .error, shared^, construction
    )
    assert_equal(env.selected.calls, 3)
    try:
        _ = prepared_program.run(env, Errors()).take()
        _ = prepared_program.run(env, Errors()).take()
    except:
        raise Error("unexpected shared prepared Effect failure")
    assert_equal(env.selected.calls, 5)
    assert_equal(env.selected.channel.code, ConsoleChannel.error.code)
    assert_equal(env.selected.checksum, 631)
    _ = prepared_program^
    var invalid_message = prepared.messages.checkout()
    invalid_message.extend(Span(invalid_utf8).as_imm())
    var invalid_shared = invalid_message^.share(shared_controls)
    var invalid_program = console_write[Int, Environment, on_memory](
        .error, invalid_shared^, construction
    )
    var invalid_code = 0
    try:
        _ = invalid_program.run(env, Errors()).take()
    except error:
        invalid_code = error
    assert_equal(invalid_code, 901)
    assert_equal(env.selected.calls, 5)
    _ = invalid_program^
    var native_controls = PreparedMemory(3, 2048)
    var output = ConsoleOutput(native_controls)
    var native = StandardConsole(output.try_clone())
    var other_provider = StandardConsole(output.try_clone())
    var native_alias = native.try_clone()
    try:
        native.write(.output, StringSpan("effect selected stdout"))
        other_provider.write(.error, StringSpan("effect selected stderr"))
        native_alias.write(.error, StringSpan("effect retained stderr"))
        native.write_fmt(.output, t"effect formatted stdout {7}")
    except:
        raise Error("unexpected standard console failure")
    assert_equal(native_controls.usage().active, 1)
    var held_diagnostic1 = native_controls.reserve[String]()
    var held_diagnostic2 = native_controls.reserve[String]()
    var native_refused = False
    try:
        native.write(.output, StringSpan("must not be delivered"))
    except error:
        native_refused = True
        assert_equal(error.memory_error().value().code, MemoryError.NoSlot)
    assert_equal(native_refused, True)
    _ = held_diagnostic1^
    _ = held_diagnostic2^
    assert_equal(native_controls.usage().active, 1)
    _ = native^
    _ = native_alias^
    _ = other_provider^
    _ = output^
    assert_equal(native_controls.usage().active, 0)
    assert_equal(env.storage.usage().active, 0)
    print(
        "console: prepared bytes, formatting refusal, output defect and lazy R"
        " selection: PASS"
    )
