"""Independent prepared pools retain real key/value/batch owners across writes."""
from std.testing import assert_true, assert_equal
from effect.persistence.prepared_store import (
    PreparedMemoryKeyValueStore,
    PreparedStoreCapacity,
    PreparedStoreError,
    PreparedStoreRead,
    PreparedStoreEntry,
    PreparedStoreBatch,
)
from effect.persistence.types import StoreRevision
from effect.memory.storage import MemoryPlan, MemoryError
from effect.time.duration import UtcMillis


def owned(var read: PreparedStoreRead) raises -> PreparedStoreEntry:
    try:
        return read^.take_entry()
    except:
        raise Error("read entry")


def revision(entry: PreparedStoreEntry) -> UInt64:
    return entry.revision.value()


def byte(entry: PreparedStoreEntry) -> UInt8:
    return entry.value.bytes()[0]


def main() raises:
    var capacity = PreparedStoreCapacity(2, 5, 8, 3, 8, 1, 3)
    var plan = MemoryPlan(capacity.storage_bytes())
    var store = PreparedMemoryKeyValueStore.prepare(plan, capacity)
    var alias = store.try_clone()
    _ = plan^
    var first: StoreRevision
    try:
        first = store.put("a".as_bytes(), "one".as_bytes(), UtcMillis(10))
    except:
        raise Error("put")
    assert_equal(first.value(), UInt64(1))
    var expired = store.get("a".as_bytes(), UtcMillis(10))
    assert_true(expired.is_expired())
    var retained = owned(expired^)
    assert_equal(retained.value.bytes()[0], UInt8(111))
    var visible = store.get("a".as_bytes(), UtcMillis(9))
    assert_true(visible.is_found())
    assert_equal(visible.with_entry[UInt64](revision).value(), UInt64(1))
    var second: StoreRevision
    try:
        second = store.put("a".as_bytes(), "two".as_bytes())
    except:
        raise Error("replace")
    assert_equal(second.value(), UInt64(2))
    var third: StoreRevision
    try:
        third = store.put("b".as_bytes(), "other".as_bytes(), UtcMillis(20))
    except:
        raise Error("second row")
    assert_equal(third.value(), UInt64(3))
    var replacement = Optional[
        Tuple[Span[mut=False, UInt8, ImmStaticOrigin], Optional[UtcMillis]]
    ](value=("new".as_bytes(), Optional[UtcMillis]()))
    var conflict: type_of(
        store.compare_exchange("a".as_bytes(), first, replacement)
    )
    try:
        conflict = store.compare_exchange("a".as_bytes(), first, replacement)
    except:
        raise Error("conflict before replacement admission")
    assert_true(not conflict.written)
    assert_equal(conflict.revision.value().value(), UInt64(2))
    var refused = False
    try:
        _ = store.put("a".as_bytes(), "new".as_bytes())
    except error:
        refused = error.is_memory()
    assert_true(refused)
    var unchanged = alias.get("a".as_bytes(), UtcMillis(0))
    assert_equal(unchanged.with_entry[UInt64](revision).value(), UInt64(2))
    var keys: Array[Span[mut=False, UInt8, ImmStaticOrigin], 3] = [
        "a".as_bytes(),
        "a".as_bytes(),
        "missing".as_bytes(),
    ]
    var batch = store.get_many(Span(keys).as_imm(), UtcMillis(0))
    assert_equal(len(batch), 3)
    assert_equal(batch.items()[0].key()[0], UInt8(97))
    assert_equal(batch.items()[1].key()[0], UInt8(97))
    assert_true(batch.items()[0].result.is_found())
    assert_true(batch.items()[1].result.is_found())
    assert_true(batch.items()[2].result.is_missing())
    refused = False
    try:
        _ = store.get_many(Span(keys).as_imm(), UtcMillis(0))
    except error:
        refused = error.code == MemoryError.NoSlot
    assert_true(refused)
    var removed = store.remove("a".as_bytes())
    assert_true(removed.__bool__())
    assert_equal(removed.value().revision.value(), UInt64(2))
    assert_equal(removed.value().value.bytes()[0], UInt8(116))
    assert_true(store.get("a".as_bytes(), UtcMillis(0)).is_missing())
    assert_equal(
        batch.items()[0].result.with_entry[UInt8](byte).value(), UInt8(116)
    )
    assert_equal(store.cleanup_expired(UtcMillis(20)), 1)
    assert_true(store.get("b".as_bytes(), UtcMillis(20)).is_missing())
    assert_equal(retained.value.bytes()[0], UInt8(111))
    _ = retained^
    _ = visible^
    _ = unchanged^
    _ = removed^
    _ = batch^
    # Returned batch rows contain no residual key/value owners on reuse.
    var reused = store.get_many(Span(keys).as_imm(), UtcMillis(20))
    assert_true(reused.items()[0].result.is_missing())
    _ = reused^
    var fourth: StoreRevision
    try:
        fourth = store.put("c".as_bytes(), "last".as_bytes())
    except:
        raise Error("physical owners returned")
    assert_equal(fourth.value(), UInt64(4))
    var no_replacement: Optional[
        Tuple[Span[mut=False, UInt8, ImmStaticOrigin], Optional[UtcMillis]]
    ] = None
    var deleted: type_of(
        store.compare_exchange("c".as_bytes(), fourth, no_replacement)
    )
    try:
        deleted = store.compare_exchange("c".as_bytes(), fourth, no_replacement)
    except:
        raise Error("conditional removal")
    assert_true(deleted.written)
    assert_equal(deleted.revision.value().value(), UInt64(5))
    try:
        deleted = store.compare_exchange("c".as_bytes(), None, no_replacement)
    except:
        raise Error("matching missing conditional removal")
    assert_equal(deleted.revision.value().value(), UInt64(6))
    try:
        _ = store.put("c".as_bytes(), "kept".as_bytes())
    except:
        raise Error("retained final value")
    var final = owned(store.get("c".as_bytes(), UtcMillis(0)))
    _ = store^
    _ = alias^
    assert_equal(final.value.bytes()[0], UInt8(107))
