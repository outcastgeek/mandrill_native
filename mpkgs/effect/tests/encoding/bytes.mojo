from effect.encoding.bytes import (
    ByteBuffer,
    PreparedBytePool,
    PreparedBytes,
    SharedPreparedBytes,
)
from effect.core.capture import require_owned_capture
from effect.memory.storage import PreparedMemory, Region, RegionKey, MemoryError
from std.sys import size_of
from std.testing import assert_equal


struct Payloads:
    pass


def main() raises:
    require_owned_capture[ByteBuffer]()
    require_owned_capture[PreparedBytePool]()
    require_owned_capture[PreparedBytes]()
    require_owned_capture[SharedPreparedBytes]()
    var backing = PreparedMemory(2, 64)
    var controls = PreparedMemory(3, 512)
    var slots = Region[Payloads](
        RegionKey[Payloads](), 2, size_of[ByteBuffer]()
    )
    var pool = PreparedBytePool(slots^, backing, controls, 32)
    assert_equal(backing.usage().active, 2)
    var first = pool.checkout()
    var data: Array[UInt8, 3] = [UInt8(1), UInt8(2), UInt8(3)]
    first.extend(Span(data))
    assert_equal(len(first), 3)
    assert_equal(first.as_span()[2], UInt8(3))
    var replacement: Array[UInt8, 2] = [UInt8(9), UInt8(8)]
    first.replace_range(1, 2, Span(replacement))
    assert_equal(len(first), 4)
    assert_equal(first.get(3), UInt8(3))
    var empty = Array[UInt8, 0]()
    first.replace_range(1, 3, Span(empty))
    first.set(1, UInt8(42))
    assert_equal(len(first), 2)
    assert_equal(first.get(1), UInt8(42))
    var oversized = Array[UInt8, 64](fill=0)
    var capacity_error = 0
    try:
        first.replace_range(0, 1, Span(oversized))
    except error:
        capacity_error = error.code
    assert_equal(capacity_error, MemoryError.ValueTooLarge)
    assert_equal(len(first), 2)
    assert_equal(first.get(0), UInt8(1))
    var second = pool.checkout()
    var code = 0
    try:
        _ = pool.checkout()
    except error:
        code = error.code
    assert_equal(code, MemoryError.NoSlot)
    _ = first^
    var reused = pool.checkout()
    assert_equal(len(reused), 0)
    reused.append(UInt8(42))
    var shared = reused^.share(controls)
    var retained = shared.try_clone()
    _ = shared^
    pool.close()
    _ = pool^
    assert_equal(retained.as_span()[0], UInt8(42))
    _ = second^
    _ = retained^
    assert_equal(backing.usage().active, 0)
    var empty_pool = PreparedBytePool(
        Region[Payloads](RegionKey[Payloads](), 1, size_of[ByteBuffer]()),
        PreparedMemory(1, 0),
        controls,
        0,
    )
    var empty_bytes = empty_pool.checkout()
    assert_equal(len(empty_bytes), 0)
    assert_equal(empty_bytes.capacity(), 0)
    try:
        empty_bytes.append(UInt8(1))
    except error:
        assert_equal(error.code, MemoryError.ValueTooLarge)
    assert_equal(len(empty_bytes), 0)
    print(
        "encoding bytes: startup backing, physical saturation/reuse and"
        " retained output after pool close PASS"
    )
