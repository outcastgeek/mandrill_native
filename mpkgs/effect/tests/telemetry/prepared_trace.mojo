"""Prepared trace merge order, sticky refusal and independently retained views."""
from effect.services.prepared_trace import (
    PreparedTracePool,
    PreparedTraceCapacity,
    PreparedTraceAnnotations,
)
from effect.runtime.trace import TraceContext
from effect.memory.storage import PreparedMemory, Region, RegionKey, MemoryError
from effect.encoding.bytes import ByteBuffer
from std.testing import assert_equal


struct Snapshots:
    pass


struct Zero:
    pass


struct Empty:
    pass


def main() raises:
    var controls = PreparedMemory(12, 1024)
    var backing = PreparedMemory(3, 256)
    var region = Region[Snapshots](RegionKey[Snapshots](), 3, 1024)
    var pool = PreparedTracePool.prepare(
        region^, backing, controls, PreparedTraceCapacity(3, 3, 248)
    )
    var input: Array[Tuple[StaticString, StaticString], 4] = [
        Tuple[StaticString, StaticString]("z", "old"),
        Tuple[StaticString, StaticString]("a", "first"),
        Tuple[StaticString, StaticString]("z", "last"),
        Tuple[StaticString, StaticString]("m", "middle"),
    ]
    var snapshot = pool.try_store(Optional[StaticString]("parent"), Span(input))
    assert_equal(snapshot.count(), 3)
    assert_equal(snapshot.span().value(), "parent")
    assert_equal(snapshot.entry(0).value()[0], "a")
    assert_equal(snapshot.get("z").value(), "last")
    var inherited = snapshot.to_context()
    var overlays: Array[Tuple[StaticString, StaticString], 2] = [
        Tuple[StaticString, StaticString]("a", "replacement"),
        Tuple[StaticString, StaticString]("m", "new"),
    ]
    var merged = pool.try_store_with_context(inherited, Span(overlays))
    assert_equal(merged.get("a").value(), "replacement")
    assert_equal(merged.get("z").value(), "last")
    assert_equal(merged.span().value(), "parent")
    var clone = merged.try_clone()
    _ = merged^
    _ = snapshot^
    _ = inherited^
    assert_equal(clone.get("a").value(), "replacement")

    def write(mut output: PreparedTraceAnnotations) -> Int:
        try:
            output.push("z", "first")
            output.push("z", "second")
        except:
            return -1
        return 7

    var result = pool.try_write(Optional[StaticString](None), write)
    assert_equal(result[1], 7)
    assert_equal(result[0].count(), 2)
    assert_equal(result[0].get("z").value(), "first")
    var runtime_duplicate = result[0].to_context()
    assert_equal(runtime_duplicate.annotations.count(), 1)
    assert_equal(runtime_duplicate.annotations.get("z").value(), "first")
    _ = runtime_duplicate^

    def ignores(mut output: PreparedTraceAnnotations) -> Int:
        for _ in range(4):
            try:
                output.push("key", "value")
            except:
                pass
        return 9

    var refused = False
    try:
        _ = pool.try_write(Optional[StaticString](None), ignores)
    except error:
        refused = error.code == MemoryError.CapacityExceeded
    assert_equal(refused, True)
    _ = result^
    _ = clone^
    _ = pool^
    assert_equal(backing.usage().active, 0)
    assert_equal(controls.usage().active, 0)
    var zero_controls = PreparedMemory(3, 1024)
    var zero_backing = PreparedMemory(0, 8)
    var zero_region = Region[Zero](RegionKey[Zero](), 0, 1024)
    var zero_pool = PreparedTracePool.prepare(
        zero_region^,
        zero_backing,
        zero_controls,
        PreparedTraceCapacity(0, 0, 0),
    )
    var no_pairs = Span[
        mut=False, Tuple[StaticString, StaticString], ImmStaticOrigin
    ]()
    var no_slot = False
    try:
        _ = zero_pool.try_store(Optional[StaticString](None), no_pairs)
    except error:
        no_slot = error.code == MemoryError.NoSlot
    assert_equal(no_slot, True)
    var empty_backing = PreparedMemory(1, 8)
    var empty_region = Region[Empty](RegionKey[Empty](), 1, 1024)
    var empty_pool = PreparedTracePool.prepare(
        empty_region^,
        empty_backing,
        zero_controls,
        PreparedTraceCapacity(1, 0, 0),
    )
    var empty_snapshot = empty_pool.try_store(
        Optional[StaticString](None), no_pairs
    )
    assert_equal(empty_snapshot.count(), 0)
    assert_equal(Bool(empty_snapshot.span()), False)
    print(
        "prepared trace: canonical merge, ordered redaction, sticky refusal and"
        " retained text: PASS"
    )
