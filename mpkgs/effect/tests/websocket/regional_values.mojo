"""Actual regional payload admission, refusal, aliases and native adoption."""
from std.testing import assert_equal, assert_true
from effect.core.capture import require_owned_capture
from effect.memory.storage import PreparedMemory, MemoryError, MemoryPlan
from effect.cache.index import _prepare_rows
from effect.websocket.values import (
    WebSocketBytes,
    WebSocketNativeBytes,
    WebSocketText,
    WebSocketMessage,
)


struct ReceiveBytes:
    pass


def caller_bytes(count: Int) -> List[UInt8]:
    var bytes = List[UInt8](capacity=count)
    for index in range(count):
        bytes.append(UInt8(index % 251))
    return bytes^


def escaped() raises -> WebSocketBytes:
    var memory = PreparedMemory(3, 256)
    var payload = WebSocketBytes.from_owned(caller_bytes(257)).admit(memory)
    assert_true(memory.usage().active >= 2)
    var alias = payload.try_clone()
    _ = payload^
    return alias^


def main() raises:
    require_owned_capture[WebSocketMessage]()
    var payload = escaped()
    assert_equal(len(payload), 257)
    assert_equal(payload.as_span()[256], UInt8(5))
    var selected = PreparedMemory(2, 256)
    var sibling = PreparedMemory(4, 256)
    var refused = False
    try:
        _ = WebSocketBytes.from_owned(caller_bytes(257)).admit(selected)
    except error:
        refused = error.code == MemoryError.NoSlot
    assert_true(refused)
    assert_equal(selected.usage().active, 0)
    assert_equal(sibling.usage().active, 0)
    # A native transport owner also snapshots its actual initialized payload.
    var memory = PreparedMemory(8, 256)
    var transported = WebSocketBytes.from_transport(
        WebSocketNativeBytes.from_list(caller_bytes(257))
    )
    var admitted = transported^.admit(memory)
    var alias = admitted.try_clone()
    _ = admitted^
    assert_equal(alias.as_span()[256], UInt8(5))
    _ = alias^
    assert_equal(memory.usage().active, 0)
    var text = WebSocketText.from_owned("regional é").admit(memory)
    var text_alias = text.try_clone()
    _ = text^
    assert_equal(text_alias.as_str(), "regional é")
    assert_equal(len(text_alias), 11)
    _ = text_alias^
    assert_equal(memory.usage().active, 0)
    # Explicit caller-supplied shared native storage is adopted unchanged.
    var no_frames = PreparedMemory(0, 0)
    var native = (
        memory.reserve[List[UInt8]]().initialize(caller_bytes(3)).share()
    )
    var adopted = WebSocketBytes.from_native(native^).admit(no_frames)
    var retained = adopted.try_clone()
    _ = adopted^
    assert_equal(retained.as_span()[2], UInt8(2))
    assert_equal(no_frames.usage().attempts, 0)
    _ = retained^
    # Existing prepared receive cells retain their exact reusable backing.
    var plan = MemoryPlan(1024 * 1024)
    var pool = _prepare_rows[UInt8, ReceiveBytes](plan, 1, 4)
    var cell = pool.try_checkout()
    cell.value().append(42)
    var received = WebSocketBytes.from_regional(cell^)
    var receiver_alias = received.try_clone()
    _ = received^
    assert_equal(receiver_alias.as_span()[0], UInt8(42))
    _ = receiver_alias^
    var reused = pool.try_checkout()
    assert_equal(len(reused.value()), 0)
