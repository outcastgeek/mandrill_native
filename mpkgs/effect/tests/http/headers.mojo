from effect.http.headers import (
    HttpHeadersMemory,
    HttpHeadersCapacity,
    HttpHeaders,
    _HeaderCell,
)
from effect.memory.storage import PreparedMemory, Region, RegionKey, MemoryError
from std.testing import assert_equal, assert_true, assert_false
from std.sys import size_of


struct Headers:
    pass


def field(headers: HttpHeaders, key: StringSpan, expected: StringSpan) raises:
    guard case .some(value) = headers.get(key) else:
        raise Error("expected stored header")
    assert_equal(value, expected)


def replacement_and_copy() raises:
    var slots = Region[Headers](RegionKey[Headers](), 2, size_of[_HeaderCell]())
    var backing = PreparedMemory(2, 256)
    var controls = PreparedMemory(16, 512)
    var memory = HttpHeadersMemory.prepare(
        slots^, backing, controls, HttpHeadersCapacity(2, 2, 8, 8)
    )
    var builder = memory.builder()
    builder.insert("b", "one")
    builder.insert("A", "two")
    builder.insert("b", "three")
    var full = False
    try:
        builder.insert("c", "value")
    except error:
        full = error.code == MemoryError.NoSlot
    assert_true(full)
    var original = builder^.finish()
    assert_equal(len(original), 2)
    assert_equal(original.key_at(0), "A")
    field(original, "b", "three")
    assert_false(Bool(original.get("a")))
    var stage = memory.copy(original)
    stage.insert("b", "éééé")
    var too_wide = False
    try:
        stage.insert("b", "ééééé")
    except error:
        too_wide = (
            error.code == MemoryError.ValueTooLarge
            and error.requested == 10
            and error.available == 8
        )
    assert_true(too_wide)
    _ = stage^
    field(original, "b", "three")
    var replacement = memory.copy(original)
    replacement.insert("b", "éééé")
    var committed = replacement^.finish()
    field(committed, "b", "éééé")
    field(original, "b", "three")
    _ = original^
    _ = committed^
    var reused = memory.builder()
    var cleared = reused^.finish()
    assert_true(cleared.is_empty())


def empty_fields() raises:
    var empty = HttpHeadersMemory.prepare(
        Region[Headers](RegionKey[Headers](), 1, size_of[_HeaderCell]()),
        PreparedMemory(1, 64),
        PreparedMemory(4, 512),
        HttpHeadersCapacity(1, 1, 0, 0),
    )
    var builder = empty.builder()
    builder.insert("", "")
    builder.insert("", "")
    var headers = builder^.finish()
    assert_equal(len(headers), 1)
    assert_true(Bool(headers.get("")))
    field(headers, "", "")


def main() raises:
    replacement_and_copy()
    empty_fields()
    var slots = Region[Headers](RegionKey[Headers](), 1, size_of[_HeaderCell]())
    var backing = PreparedMemory(1, 256)
    var controls = PreparedMemory(4, 512)
    var memory = HttpHeadersMemory.prepare(
        slots^, backing, controls, HttpHeadersCapacity(1, 2, 8, 8)
    )
    var builder = memory.builder()
    builder.insert("z", "last")
    builder.insert("a", "first")
    var refused = False
    try:
        builder.insert("a", "too-long-value")
    except error:
        refused = error.code == MemoryError.ValueTooLarge
    assert_true(refused)
    var headers = builder^.seal()
    assert_equal(headers.key_at(0), "a")
    assert_equal(headers.value_at(0), "first")
    var count = 0
    for key, value in headers:
        assert_equal(key.byte_length(), 1)
        assert_true(value.byte_length() > 0)
        count += 1
    assert_equal(count, 2)
    var retained = headers.try_clone()
    _ = headers^
    var saturated = False
    try:
        _ = memory.builder()
    except error:
        saturated = error.code == MemoryError.NoSlot
    assert_true(saturated)
    memory.close()
    _ = memory^
    assert_equal(retained.key_at(1), "z")
    _ = retained^
    assert_equal(backing.usage().active, 0)
    assert_equal(controls.usage().active, 0)
    print(
        "HTTP immutable headers physical saturation, transactional refusal,"
        " sorted borrow and escaped owner: PASS"
    )
