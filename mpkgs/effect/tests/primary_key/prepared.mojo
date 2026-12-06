"""Fixed key-output reuse and retention through the final counted alias."""
from std.collections import Array
from std.sys import size_of
from std.testing import assert_equal, assert_true
from effect.data.primary_key import (
    KeyDomain,
    KeyNamespace,
    StableKey,
    KeySegmentRef,
    KeySegments,
    PreparedKeyPool,
    PreparedStableKey,
    PreparedKeyError,
    KeyError,
)
from effect.encoding.bytes import ByteBuffer, PreparedBytes
from runtime import Broken
from effect.memory.storage import PreparedMemory, Region, RegionKey, MemoryError


struct App(KeyDomain):
    comptime TAG = "app"


struct Keys:
    pass


def main() raises:
    assert_true(PreparedKeyPool.storage_bytes(1, 128) > 128)
    assert_true(PreparedKeyPool.storage_bytes(1, 0) > 0)
    var overflow = 0
    try:
        _ = PreparedKeyPool.storage_bytes(Int.max, 128)
    except error:
        overflow = error.code
    assert_equal(overflow, MemoryError.ArithmeticOverflow)
    var names = PreparedMemory(2, 256)
    var name: Array[UInt8, 2] = [110, 115]
    var namespace = KeyNamespace[App](Span(name).as_imm(), names)
    var payload: Array[UInt8, 2] = [104, 105]
    var bytes = Span(payload).as_imm()
    comptime Segment = KeySegmentRef[origin_of(payload)]
    var parts = KeySegments[origin_of(payload), 2](
        [Segment.text(bytes), Segment.number(42)]
    )
    var backing = PreparedMemory(1, 128)
    var controls = PreparedMemory(2, 512)
    var slots = Region[Keys](RegionKey[Keys](), 1, size_of[ByteBuffer]())
    var pool = PreparedKeyPool(slots^, backing, controls, 128)
    var first = pool.encode(namespace, parts)
    var alias = first.try_clone()
    assert_true(first.equals(alias))
    assert_true(String(first).byte_length() > len(first.as_bytes()))
    var encoded_owner = first^.into_bytes()
    var before = controls.usage().attempts
    var checked = PreparedStableKey[App].from_encoded(encoded_owner^)
    assert_equal(controls.usage().attempts, before)
    assert_true(checked.equals(alias))
    var code = 0
    try:
        _ = pool.encode(namespace, parts)
    except error:
        code = error.memory.value().code
    assert_equal(code, MemoryError.NoSlot)
    _ = checked^
    code = 0
    try:
        _ = pool.encode(namespace, parts)
    except error:
        code = error.memory.value().code
    assert_equal(code, MemoryError.NoSlot)
    _ = alias^
    var reused = pool.encode(namespace, parts)
    assert_equal(reused.as_bytes()[0], 1)
    _ = reused^
    var text_key = pool.encode(namespace, "hi")
    assert_equal(text_key.as_bytes()[30], 1)
    _ = text_key^
    var owned_text = String("hi")
    var text_owned_key = pool.encode(namespace, owned_text)
    assert_equal(text_owned_key.as_bytes()[30], 1)
    _ = text_owned_key^
    var text_span_key = pool.encode(namespace, StringSpan(owned_text))
    assert_equal(text_span_key.as_bytes()[30], 1)
    _ = text_span_key^
    var array_key = pool.encode(namespace, payload)
    assert_equal(array_key.as_bytes()[30], 2)
    _ = array_key^
    var list: List[UInt8] = [104, 105]
    var list_key = pool.encode(namespace, list)
    assert_equal(list_key.as_bytes()[30], 2)
    _ = list_key^
    var slice_key = pool.encode(namespace, bytes)
    assert_equal(slice_key.as_bytes()[30], 2)
    _ = slice_key^
    var number_key = pool.encode(namespace, UInt64(42))
    assert_equal(number_key.as_bytes()[30], 3)
    _ = number_key^
    var attempts = controls.usage().attempts
    var invalid_parts = 0
    try:
        _ = pool.encode(namespace, Broken())
    except error:
        invalid_parts = error.key.value().code
    assert_equal(invalid_parts, KeyError.AllocationFailed)
    assert_equal(controls.usage().attempts, attempts)
    assert_equal(controls.usage().active, 1)
    var invalid_bytes = PreparedBytes()
    var invalid_owner = invalid_bytes^.share(controls)
    var invalid_code = 0
    try:
        _ = PreparedStableKey[App].from_encoded(invalid_owner^)
    except error:
        invalid_code = error.code
    assert_equal(invalid_code, KeyError.Truncated)
    assert_equal(controls.usage().active, 1)
    var live = pool.encode(namespace, "hi")
    var pool_alias = pool.try_clone()
    _ = pool_alias^
    pool.close()
    assert_equal(backing.usage().active, 1)
    assert_equal(live.as_bytes()[30], 1)
    _ = pool^
    assert_equal(controls.usage().active, 1)
    assert_equal(live.as_bytes()[30], 1)
    _ = live^
    assert_equal(backing.usage().active, 0)
    assert_equal(controls.usage().active, 0)
    var empty_backing = PreparedMemory(1, 1)
    var empty_slots = Region[Keys](RegionKey[Keys](), 1, size_of[ByteBuffer]())
    var empty = PreparedKeyPool(empty_slots^, empty_backing, controls, 0)
    var too_small = 0
    var capacity = -1
    try:
        _ = empty.encode(namespace, UInt64(42))
    except error:
        too_small = error.memory.value().code
        capacity = error.memory.value().available
    assert_equal(too_small, MemoryError.ValueTooLarge)
    assert_equal(capacity, 0)
    empty.close()
    _ = empty^
    assert_equal(empty_backing.usage().active, 0)
    assert_equal(controls.usage().active, 0)
    _ = namespace^
    assert_equal(names.usage().active, 0)
    print(
        "prepared keys: physical reuse only after last alias; refused demand"
        " returns typed memory; pool closes: PASS"
    )
