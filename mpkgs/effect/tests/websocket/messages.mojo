"""Move-only native and regional payloads, exact fragment assembly and errors."""
from std.testing import assert_equal, assert_true, assert_false
from effect.memory.storage import PreparedMemory, MemoryPlan, MemoryError
from effect.memory.buffer import PreparedValues
from effect.cache.index import _prepare_rows
from effect.core.outcome import Outcome, FailureReason, Defect
from effect.websocket.values import (
    WebSocketNativeBytes,
    WebSocketBytes,
    WebSocketText,
    WebSocketMessage,
    WebSocketReceive,
    WebSocketFrame,
    WebSocketDataFrame,
    WebSocketCloseInfo,
    WebSocketLimits,
    WebSocketFragmentKind,
    MessageBuffer,
    append_message_fragment,
    finish_message,
)
from effect.websocket.errors import (
    WebSocketError,
    WebSocketTransportError,
    WebSocketOperation,
    InvalidWebSocketMessage,
)
from effect.time.schedule import Duration


struct Bytes:
    pass


def native_ownership() raises:
    var frames = PreparedMemory(16, 4096)
    var source = List[UInt8](capacity=2)
    source.append(65)
    source.append(66)
    var address = Int(Span(source).unsafe_ptr())
    var bytes = WebSocketBytes.from_owned(source^)
    var refused = False
    try:
        _ = bytes.try_clone()
    except error:
        refused = error.code == MemoryError.MissingRuntimeStorage
    assert_true(refused)
    var native: WebSocketNativeBytes
    try:
        native = bytes^.try_into_native_bytes()
    except original:
        raise Error("exact-capacity native payload should transfer")
    assert_equal(Int(native.as_span().unsafe_ptr()), address)
    var transported = WebSocketBytes.from_transport(native^)
    var admitted = transported^.admit(frames)
    var alias = admitted.try_clone()
    _ = admitted^
    # Admission snapshots the payload into the selected region, not its header.
    assert_true(Int(alias.as_span().unsafe_ptr()) != address)
    assert_equal(alias.as_span()[1], UInt8(66))
    var roomy = List[UInt8](capacity=8)
    roomy.append(7)
    var roomy_address = Int(Span(roomy).unsafe_ptr())
    var nonexact = WebSocketBytes.from_owned(roomy^)
    var retained: Optional[WebSocketBytes] = None
    try:
        _ = nonexact^.try_into_native_bytes()
    except original:
        retained = original^
    assert_true(Bool(retained))
    assert_equal(Int(retained.value().as_span().unsafe_ptr()), roomy_address)
    var shared = retained.take().admit(frames)
    assert_equal(shared.as_span()[0], UInt8(7))
    var text = WebSocketText.from_owned("é")
    var no_text_clone = False
    try:
        _ = text.try_clone()
    except error:
        no_text_clone = error.code == MemoryError.MissingRuntimeStorage
    assert_true(no_text_clone)
    var exact_text: Optional[WebSocketText] = None
    var encoded: Optional[WebSocketNativeBytes] = None
    try:
        encoded = text^.try_into_native_bytes()
    except original:
        exact_text = original^
    if encoded:
        assert_equal(len(encoded.value()), 2)
    if exact_text:
        var selected = exact_text.take().admit(frames)
        var selected_alias = selected.try_clone()
        assert_equal(selected_alias.as_str(), "é")


def regional_retirement() raises:
    var plan = MemoryPlan(1024 * 1024)
    var pool = _prepare_rows[UInt8, Bytes](plan, 1, 4)
    var cell = pool.try_checkout()
    cell.value().append(4)
    cell.value().append(5)
    var bytes = WebSocketBytes.from_regional(cell^)
    var alias = bytes.try_clone()
    _ = bytes^
    var full = False
    try:
        _ = pool.try_checkout()
    except error:
        full = error.code == MemoryError.NoSlot
    assert_true(full)
    assert_equal(alias.as_span()[1], UInt8(5))
    _ = alias^
    var reused = pool.try_checkout()
    assert_equal(len(reused.value()), 0)


def shared_native_owners() raises:
    var frames = PreparedMemory(8, 4096)
    var no_frames = PreparedMemory(0, 0)
    var source: List[UInt8] = [1, 2]
    var address = Int(Span(source).unsafe_ptr())
    var owner = frames.reserve[List[UInt8]]().initialize(source^).share()
    var bytes = WebSocketBytes.from_native(owner^)
    var before = no_frames.usage().attempts
    var admitted = bytes^.admit(no_frames)
    assert_equal(no_frames.usage().attempts, before)
    var original: Optional[WebSocketBytes] = None
    try:
        _ = admitted^.try_into_native_bytes()
    except retained:
        original = retained^
    assert_true(Bool(original))
    assert_equal(Int(original.value().as_span().unsafe_ptr()), address)
    var alias = original.value().try_clone()
    original = None
    assert_equal(alias.as_span()[1], UInt8(2))
    var text = WebSocketText.from_native(
        frames.reserve[String]().initialize(String("shared")).share()
    )
    var shared_text = text^.admit(no_frames)
    var text_alias = shared_text.try_clone()
    _ = shared_text^
    assert_equal(text_alias.as_str(), "shared")
    assert_equal(no_frames.usage().attempts, before)
    var roomy = List[UInt8](capacity=8)
    roomy.append(7)
    var roomy_address = Int(Span(roomy).unsafe_ptr())
    var transported = WebSocketBytes.from_transport(
        WebSocketNativeBytes.from_list(roomy^)
    )
    var native: WebSocketNativeBytes
    try:
        native = transported^.try_into_native_bytes()
    except retained:
        raise Error(
            "existing transport owner should transfer regardless of spare"
            " capacity"
        )
    assert_equal(Int(native.as_span().unsafe_ptr()), roomy_address)
    var empty = WebSocketMessage.binary(WebSocketBytes.empty()).admit(no_frames)
    var empty_alias = empty.try_clone()
    assert_equal(len(empty_alias), 0)
    assert_equal(no_frames.usage().attempts, before)


def expected(
    var outcome: Outcome[WebSocketReceive, FailureReason[WebSocketError]]
) raises -> WebSocketError:
    try:
        _ = outcome^.take()
    except reason:
        try:
            return reason^.take_expected()
        except other:
            raise Error("expected typed message failure")
    raise Error("expected failure")


def assembly() raises:
    var plan = MemoryPlan(1024 * 1024)
    var pool = _prepare_rows[UInt8, Bytes](plan, 2, 8)
    var buffer = MessageBuffer(pool.try_checkout())
    var kind: Optional[WebSocketFragmentKind] = None
    var lead = WebSocketBytes.from_owned([0xC3])
    var trail = WebSocketBytes.from_owned([0xA9])
    append_message_fragment(kind, WebSocketFragmentKind.Text, buffer, lead, 8)
    append_message_fragment(
        kind, WebSocketFragmentKind.Continuation, buffer, trail, 8
    )
    var complete = finish_message(buffer^, kind)
    var received: WebSocketReceive
    try:
        received = complete^.take()
    except reason:
        raise Error("UTF8 is checked after final assembly")
    var event = received^.into_parts()
    var message = event^.unwrap[WebSocketMessage]()
    var payload = message^.into_parts()
    assert_true(payload.isa[WebSocketText]())
    assert_equal(payload[WebSocketText].as_str(), "é")
    var invalid = MessageBuffer(pool.try_checkout())
    var none: Optional[WebSocketFragmentKind] = None
    var unexpected = False
    try:
        append_message_fragment(
            none, WebSocketFragmentKind.Continuation, invalid, trail, 8
        )
    except error:
        unexpected = error.invalid_reason() == Optional(
            InvalidWebSocketMessage.UnexpectedContinuation
        )
    assert_true(unexpected)
    assert_false(Bool(none))
    append_message_fragment(
        none, WebSocketFragmentKind.Binary, invalid, trail, 8
    )
    var restarted = False
    try:
        append_message_fragment(
            none, WebSocketFragmentKind.Text, invalid, lead, 8
        )
    except error:
        restarted = error.invalid_reason() == Optional(
            InvalidWebSocketMessage.UnexpectedMessageStart
        )
    assert_true(restarted)
    assert_equal(len(invalid.values()), 1)
    var excessive = WebSocketBytes.from_owned([1, 2, 3, 4])
    var too_large = False
    try:
        append_message_fragment(
            none, WebSocketFragmentKind.Continuation, invalid, excessive, 4
        )
    except error:
        too_large = (
            error.kind() == WebSocketError.MessageTooLarge
            and error.limit() == Optional(4)
        )
    assert_true(too_large)
    assert_equal(len(invalid.values()), 1)
    _ = payload^
    _ = invalid^
    var bad_utf8 = MessageBuffer(pool.try_checkout())
    var text_kind: Optional[WebSocketFragmentKind] = None
    var malformed = WebSocketBytes.from_owned([0xFF])
    append_message_fragment(
        text_kind, WebSocketFragmentKind.Text, bad_utf8, malformed, 8
    )
    var error = expected(finish_message(bad_utf8^, text_kind))
    assert_true(
        error.invalid_reason() == Optional(InvalidWebSocketMessage.InvalidUtf8)
    )
    var absent = MessageBuffer(None)
    var no_buffer = expected(finish_message(absent^, None))
    assert_equal(
        no_buffer.memory_error().or_else(MemoryError(0)).code,
        MemoryError.UnsupportedRunContract,
    )


def exact_and_empty_binary() raises:
    var plan = MemoryPlan(1024 * 1024)
    var pool = _prepare_rows[UInt8, Bytes](plan, 1, 4)
    var buffer = MessageBuffer(pool.try_checkout())
    var kind: Optional[WebSocketFragmentKind] = None
    var data = WebSocketBytes.from_owned([0xFF, 0, 1, 2])
    append_message_fragment(kind, WebSocketFragmentKind.Binary, buffer, data, 4)
    var complete = finish_message(buffer^, kind)
    var received: WebSocketReceive
    try:
        received = complete^.take()
    except reason:
        raise Error("binary bytes at the exact bound should succeed")
    var event = received^.into_parts()
    var message = event^.unwrap[WebSocketMessage]()
    var content = message^.into_parts()
    assert_equal(content[WebSocketBytes].as_span()[0], UInt8(0xFF))
    assert_equal(len(content[WebSocketBytes]), 4)
    _ = content^
    var empty_buffer = MessageBuffer(pool.try_checkout())
    var empty_kind: Optional[WebSocketFragmentKind] = None
    var empty_bytes = WebSocketBytes.empty()
    append_message_fragment(
        empty_kind, WebSocketFragmentKind.Binary, empty_buffer, empty_bytes, 4
    )
    var empty_outcome = finish_message(empty_buffer^, empty_kind)
    var empty_received: WebSocketReceive
    try:
        empty_received = empty_outcome^.take()
    except reason:
        raise Error("empty binary message should succeed")
    var empty_event = empty_received^.into_parts()
    var empty_message = empty_event^.unwrap[WebSocketMessage]()
    assert_equal(len(empty_message), 0)
    var held = False
    try:
        _ = pool.try_checkout()
    except error:
        held = error.code == MemoryError.NoSlot
    assert_true(held)
    _ = empty_message^
    var reused = pool.try_checkout()
    assert_equal(len(reused.value()), 0)


def frames_and_errors() raises:
    var frame = WebSocketFrame.data(
        WebSocketFragmentKind.Binary, WebSocketBytes.empty(), True
    )
    var arm = frame^.into_parts()
    var data = arm^.unwrap[WebSocketDataFrame]()
    var kind, bytes, end = data^.into_parts()
    assert_true(kind == WebSocketFragmentKind.Binary)
    assert_true(end)
    assert_equal(len(bytes), 0)
    var close = WebSocketFrame.close(WebSocketCloseInfo(UInt16(0), None))
    var closed = close^.into_parts()
    assert_equal(closed[WebSocketCloseInfo].status, Optional(UInt16(0)))
    var error = WebSocketError.transport(
        WebSocketOperation.Dispose, Defect(71, "dispose")
    )
    var operation = error.with_transport(
        lambda (
            operation: WebSocketOperation, cause: Defect
        ) -> Int: operation.code()
    )
    assert_equal(operation.or_else(-1), WebSocketOperation.Dispose.code())
    var native = WebSocketTransportError.memory(
        MemoryError(MemoryError.NoSlot, 7, 3)
    )
    assert_equal(native.memory_error().or_else(MemoryError(0)).requested, 7)
    var limits = WebSocketLimits(1, 1, Duration())
    assert_equal(limits.max_message_bytes, 1)
    assert_equal(limits.receive_buffer_bytes, 1)


def main() raises:
    native_ownership()
    regional_retirement()
    shared_native_owners()
    assembly()
    exact_and_empty_binary()
    frames_and_errors()
