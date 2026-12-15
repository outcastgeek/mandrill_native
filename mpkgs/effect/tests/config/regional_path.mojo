"""Ordinary paths own their encoded segment payload in selected memory."""
from std.sys import size_of
from std.testing import assert_equal, assert_true
from effect.services.config import ConfigPath, ConfigPathError
from effect.encoding.bytes import PreparedBytePool, ByteBuffer
from effect.memory.storage import PreparedMemory, MemoryError, Region, RegionKey


struct Keys:
    pass


def make_path(memory: PreparedMemory) raises ConfigPathError -> ConfigPath:
    # These native inputs are transient; only regional immutable bytes escape.
    var input: List[String] = [String(" server "), String("pört")]
    return ConfigPath(input^, memory)


def refuses(memory: PreparedMemory, expected: Int) raises:
    var before = memory.usage().active
    var refused = False
    try:
        var unexpected = make_path(memory)
        _ = unexpected^
    except error:
        assert_equal(error.code, ConfigPathError.Storage)
        assert_true(Bool(error.memory))
        assert_equal(error.memory.value().code, expected)
        refused = True
    assert_true(refused)
    assert_equal(memory.usage().active, before)


def main() raises:
    var memory = PreparedMemory(2, 1024)
    var sibling = PreparedMemory(2, 1024)
    var path = make_path(memory)
    assert_equal(memory.usage().active, 2)
    assert_equal(path.count(), 2)
    assert_equal(path.segment(0).value(), StringSpan(" server "))
    assert_equal(path.segment(1).value(), StringSpan("pört"))
    assert_equal(Bool(path.segment(-1)), False)
    assert_equal(Bool(path.segment(2)), False)
    var seen = 0
    for segment in path.segments():
        assert_equal(segment, path.segment(seen).value())
        seen += 1
    assert_equal(seen, 2)
    var alias = path.try_clone()
    assert_true(alias == path)
    refuses(memory, MemoryError.NoSlot)
    assert_equal(sibling.usage().active, 0)

    var controls = PreparedMemory(4, 1024)
    var keys = PreparedBytePool(
        Region[Keys](RegionKey[Keys](), 1, size_of[ByteBuffer]()),
        PreparedMemory(1, 64),
        controls,
        64,
    )
    var segments: Array[StaticString, 2] = [" server ", "pört"]
    var prepared = ConfigPath.prepare(Span(segments), keys, controls)
    assert_true(path == prepared)
    assert_equal(path < prepared, False)
    var later_input: List[String] = [String(" server "), String("z")]
    var later = ConfigPath(later_input^, sibling)
    assert_true(path < later)
    _ = path^
    assert_equal(memory.usage().active, 2)
    assert_equal(alias.segment(1).value(), StringSpan("pört"))
    _ = alias^
    assert_equal(memory.usage().active, 0)

    # One available cell can hold bytes but cannot also publish the owner.
    var blocker = memory.allocate_bytes(1)
    refuses(memory, MemoryError.NoSlot)
    _ = blocker^
    var retried = make_path(memory)
    memory.close()
    refuses(memory, MemoryError.Closed)
    assert_equal(retried.segment(0).value(), StringSpan(" server "))
    _ = retried^
    assert_equal(memory.usage().active, 0)

    var invalid_memory = PreparedMemory(0, 512)
    var empty: List[String] = []
    var empty_rejected = False
    try:
        _ = ConfigPath(empty^, invalid_memory)
    except error:
        empty_rejected = (
            error.code == ConfigPathError.EmptyPath and not error.memory
        )
    assert_true(empty_rejected)
    var blank: List[String] = [String("\u00a0")]
    var blank_rejected = False
    try:
        _ = ConfigPath(blank^, invalid_memory)
    except error:
        blank_rejected = (
            error.code == ConfigPathError.EmptySegment and not error.memory
        )
    assert_true(blank_rejected)
    assert_equal(invalid_memory.usage().active, 0)
