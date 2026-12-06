"""Runtime-bounded ordinary projections grow R rows and restore sorted snapshots."""
from std.testing import assert_true, assert_equal
from effect.eventlog.projection_store import (
    MemoryProjectionStore,
    ProjectionKey,
    ProjectionVersion,
    ProjectionSnapshot,
    ProjectionWrite,
    ProjectionStoreError,
)
from effect.eventlog.types import (
    ProjectionId,
    EventJournalId,
    AggregateId,
    JournalStream,
    JournalCursor,
)
from effect.data.primary_key import KeyDomain, KeyNamespace, StableKey
from effect.memory.storage import PreparedMemory


struct Domain(KeyDomain):
    comptime TAG = "runtime-projection"


@fieldwise_init
struct State(Movable):
    var number: Int


def key(
    namespace: KeyNamespace[Domain], number: UInt64, memory: PreparedMemory
) raises -> ProjectionKey:
    try:
        var journal = EventJournalId.from_stable(
            StableKey[Domain].new(namespace, UInt64(1), memory)
        )
        var aggregate = AggregateId.from_stable(
            StableKey[Domain].new(namespace, UInt64(2), memory)
        )
        var id = ProjectionId.from_stable(
            StableKey[Domain].new(namespace, number, memory)
        )
        return ProjectionKey(id^, JournalStream(journal^, aggregate^))
    except:
        raise Error("key")


def put(
    store: MemoryProjectionStore[State],
    key: ProjectionKey,
    version: ProjectionVersion,
    number: Int,
    memory: PreparedMemory,
) raises:
    var state = memory.reserve[State]().initialize(State(number)).share()
    var snapshot = ProjectionSnapshot[State](
        key.try_clone(), version, JournalCursor(UInt64(number)), state^
    )
    var decision: ProjectionWrite[State]
    try:
        decision = store.compare_exchange(key, None, snapshot^)
    except:
        raise Error("publish")
    assert_equal(decision.kind(), ProjectionWrite[State].Committed)


def main() raises:
    var memory = PreparedMemory(128, 8192)
    var bound = 2
    var store = MemoryProjectionStore[State].new(bound, memory)
    var namespace = KeyNamespace[Domain]("runtime", memory)
    var first = key(namespace, 3, memory)
    var second = key(namespace, 4, memory)
    var third = key(namespace, 5, memory)
    var version: ProjectionVersion
    try:
        version = ProjectionVersion(1)
    except:
        raise Error("version")
    var output = PreparedMemory(4, 8192)
    var empty = store.snapshots(output)
    assert_equal(len(empty), 0)
    put(store, second, version, 20, memory)
    put(store, first, version, 10, memory)
    var snapshots = store.snapshots(output)
    assert_equal(len(snapshots), 2)
    assert_true(snapshots._unsafe_at(0).key.equals(first))
    assert_true(snapshots._unsafe_at(1).key.equals(second))
    var restored: MemoryProjectionStore[State]
    try:
        restored = MemoryProjectionStore[State].restore(
            bound, memory, snapshots.as_span()
        )
    except:
        raise Error("restore")
    var loaded = restored.load(second)
    assert_equal(loaded.value().state.value().number, 20)
    var state = memory.reserve[State]().initialize(State(30)).share()
    var proposed = ProjectionSnapshot[State](
        third.try_clone(), version, JournalCursor(30), state^
    )
    var full = False
    try:
        _ = store.compare_exchange(third, None, proposed^)
    except error:
        full = error.code() == ProjectionStoreError.Capacity
    assert_true(full)
