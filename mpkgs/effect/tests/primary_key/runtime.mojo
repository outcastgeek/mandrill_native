"""Canonical Rust-compatible bytes and owner retention/refusal."""
from std.collections import Array
from std.testing import assert_equal, assert_true
from effect.data.primary_key import (
    KeyDomain,
    KeyParts,
    KeyNamespace,
    StableKey,
    KeyError,
    PreparedKeyError,
    KeySegmentRef,
    KeySegments,
    KeySegment,
    OwnedKeySegments,
    PreparedKeySegments,
)
from effect.memory.storage import PreparedMemory, MemoryError


struct App(KeyDomain):
    comptime TAG = "app"


struct Blank(KeyDomain):
    comptime TAG = "　"


struct Other(KeyDomain):
    comptime TAG = "other"


struct Broken(KeyParts):
    def __init__(out self):
        pass

    def segment_count(self) raises KeyError -> Int:
        raise KeyError(KeyError.AllocationFailed)

    def segment_kind(self, segment: Int) -> UInt8:
        return 1

    def segment_length(self, segment: Int) -> Int:
        return 0

    def segment_byte(self, segment: Int, offset: Int) -> UInt8:
        return 0


def invalid(data: Span[mut=False, UInt8, _]) -> Int:
    try:
        StableKey[App].validate_encoded(data)
    except error:
        return error.code
    return 0


def main() raises:
    var memory = PreparedMemory(6, 256)
    var name: Array[UInt8, 2] = [0x6E, 0x73]
    var namespace = KeyNamespace[App](Span(name).as_imm(), memory)
    var encoded: Array[UInt8, 69] = [
        1,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        3,
        97,
        112,
        112,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        2,
        110,
        115,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        3,
        1,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        2,
        104,
        105,
        2,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        2,
        0,
        255,
        3,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        8,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        42,
    ]
    var key = StableKey[App].from_encoded(Span(encoded).as_imm(), memory)
    var payload: Array[UInt8, 4] = [104, 105, 0, 255]
    var bytes = Span(payload).as_imm()
    comptime Segment = KeySegmentRef[origin_of(payload)]
    var parts = KeySegments[origin_of(payload), 3](
        [Segment.text(bytes[:2]), Segment.binary(bytes[2:]), Segment.number(42)]
    )
    var fresh = StableKey[App].new(namespace, parts, memory)
    assert_true(key.equals(fresh))
    _ = fresh^
    var alias = key.try_clone()
    assert_true(key.equals(alias))
    assert_true(key == alias)
    assert_true(String(key).byte_length() > len(encoded))
    assert_equal(hash(key), hash(alias))
    assert_equal(len(key.as_bytes()), len(encoded))
    for index in range(len(encoded)):
        assert_equal(key.as_bytes()[index], encoded[index])
    _ = key^
    assert_equal(memory.usage().active, 4)
    var owner = alias^.into_bytes()
    var recovered = StableKey[App].from_bytes(owner^)
    assert_equal(recovered.as_bytes()[0], 1)
    _ = recovered^
    assert_equal(memory.usage().active, 2)
    var rejected = 0
    try:
        _ = StableKey[Other].from_encoded(Span(encoded).as_imm(), memory)
    except error:
        rejected = error.key.value().code
    assert_equal(rejected, KeyError.WrongDomain)
    var malformed = encoded.copy()
    malformed[0] = 2
    try:
        _ = StableKey[App].from_encoded(Span(malformed).as_imm(), memory)
    except error:
        rejected = error.key.value().code
    assert_equal(rejected, KeyError.UnsupportedVersion)
    malformed[0] = 1
    malformed[20] = 255
    try:
        _ = StableKey[App].from_encoded(Span(malformed).as_imm(), memory)
    except error:
        rejected = error.key.value().code
    assert_equal(rejected, KeyError.InvalidUtf8)
    var segment_memory = PreparedMemory(4, 256)
    var owned_text = KeySegment.text(String("hi"), segment_memory)
    var owned_binary = KeySegment.binary(bytes[2:], segment_memory)
    var owned = OwnedKeySegments[3](
        [owned_text^, owned_binary^, KeySegment.unsigned(42)]
    )
    var owned_key = StableKey[App].new(namespace, owned, memory)
    for index in range(len(encoded)):
        assert_equal(owned_key.as_bytes()[index], encoded[index])
    _ = owned_key^
    _ = owned^
    assert_equal(segment_memory.usage().active, 0)
    assert_equal(invalid(Span(encoded).as_imm()[:68]), KeyError.Truncated)
    var trailing = Array[UInt8, 70](fill=0)
    for index in range(len(encoded)):
        trailing[index] = encoded[index]
    assert_equal(invalid(Span(trailing).as_imm()), KeyError.TrailingBytes)
    malformed = encoded.copy()
    malformed[30] = 4
    assert_equal(invalid(Span(malformed).as_imm()), KeyError.InvalidSegment)
    malformed = encoded.copy()
    malformed[19] = 0
    assert_equal(invalid(Span(malformed).as_imm()), KeyError.EmptyNamespace)
    malformed = encoded.copy()
    for index in range(1, 9):
        malformed[index] = 255
    assert_equal(invalid(Span(malformed).as_imm()), KeyError.LengthOverflow)
    var dynamic_memory = PreparedMemory(5, 512)
    var dynamic = PreparedKeySegments(dynamic_memory, 3)
    dynamic.append(KeySegment.text(bytes[:2], dynamic_memory))
    dynamic.append(KeySegment.binary(bytes[2:], dynamic_memory))
    dynamic.append(KeySegment.unsigned(42))
    var dynamic_key = StableKey[App].new(namespace, dynamic, memory)
    for index in range(len(encoded)):
        assert_equal(dynamic_key.as_bytes()[index], encoded[index])
    _ = dynamic_key^
    _ = dynamic^
    assert_equal(dynamic_memory.usage().active, 0)
    var whitespace: Array[UInt8, 3] = [0xE3, 0x80, 0x80]
    try:
        _ = KeyNamespace[App](Span(whitespace).as_imm(), memory)
    except error:
        rejected = error.key.value().code
    assert_equal(rejected, KeyError.EmptyNamespace)
    try:
        _ = KeyNamespace[Blank](Span(name).as_imm(), memory)
    except error:
        rejected = error.key.value().code
    assert_equal(rejected, KeyError.EmptyDomain)
    malformed = encoded.copy()
    for index in range(1, 9):
        malformed[index] = 0
    malformed[1] = 128
    assert_equal(invalid(Span(malformed).as_imm()), KeyError.Truncated)
    var before_parts = memory.usage().attempts
    rejected = 0
    try:
        _ = StableKey[App].new(namespace, Broken(), memory)
    except error:
        rejected = error.key.value().code
    assert_equal(rejected, KeyError.AllocationFailed)
    assert_equal(memory.usage().attempts, before_parts)
    var text_key = StableKey[App].new(namespace, "hi", memory)
    var text = String("hi")
    var text_copy = StableKey[App].new(namespace, text, memory)
    assert_true(text_key.equals(text_copy))
    _ = text_copy^
    var span_copy = StableKey[App].new(namespace, StringSpan(text), memory)
    assert_true(text_key.equals(span_copy))
    _ = span_copy^
    var text_parts = KeySegmentRef[origin_of(payload)].text(bytes[:2])
    var wrapped_text = StableKey[App].new(namespace, text_parts, memory)
    assert_true(text_key.equals(wrapped_text))
    _ = wrapped_text^
    _ = text_key^
    var number_key = StableKey[App].new(namespace, UInt64(42), memory)
    var number_parts = StableKey[App].new(
        namespace, KeySegment.unsigned(42), memory
    )
    assert_true(number_key.equals(number_parts))
    _ = number_key^
    _ = number_parts^
    var binary_key = StableKey[App].new(namespace, payload, memory)
    var vector: List[UInt8] = [104, 105, 0, 255]
    var vector_key = StableKey[App].new(namespace, vector, memory)
    assert_true(binary_key.equals(vector_key))
    _ = vector_key^
    var binary_span = StableKey[App].new(namespace, bytes, memory)
    assert_true(binary_key.equals(binary_span))
    _ = binary_span^
    _ = binary_key^
    var named = KeyNamespace[App]("ns", memory)
    assert_equal(named.name(), "ns")
    _ = named^
    var tiny = PreparedMemory(1, 256)
    var memory_code = 0
    try:
        _ = StableKey[App].from_encoded(Span(encoded).as_imm(), tiny)
    except error:
        memory_code = error.memory.value().code
    assert_equal(memory_code, MemoryError.NoSlot)
    assert_equal(tiny.usage().active, 0)
    assert_equal(memory.usage().active, 2)
    _ = namespace^
    assert_equal(memory.usage().active, 0)
    print(
        "stable key: canonical text/binary/u64 wire bytes; owner retention;"
        " typed refusal and validation: PASS"
    )
