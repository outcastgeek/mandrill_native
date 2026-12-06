"""Typed invalidation callbacks retain move-only captures and transient values."""
from std.atomic import Atomic
from std.testing import assert_equal, assert_true
from effect.core.outcome import Outcome, FailureReason
from effect.memory.storage import PreparedMemory, SharedSlot
from effect.cache.lifecycle import InvalidationCallbacks
from effect.cache.runtime import Entry, EntryState
from effect.cache.entry import EntryKey, IndexEntry
from effect.cache.shared import SharedValue
from effect.cache.prepared_outcome import OutcomeStorage
from effect.cache.notification import CacheNotification
from effect.runtime.cancellation import Cancellation


@fieldwise_init
struct Counts(Movable):
    var capture_drops: Atomic[Int64]
    var value_drops: Atomic[Int64]
    var selected: Atomic[Int64]
    var committed: Atomic[Int64]
    var invalid: Atomic[Int64]


@fieldwise_init
struct DomainKey(Movable):
    var code: Int


@fieldwise_init
struct DomainError(Movable):
    var code: Int


@fieldwise_init
struct Value(Movable):
    var code: Int
    var counts: SharedSlot[Counts]

    def __deinit__(deinit self):
        _ = self.counts._unsafe_mut_pointer()[].value_drops.fetch_add(1)


@fieldwise_init
struct Capture(Movable):
    var counts: SharedSlot[Counts]

    def __deinit__(deinit self):
        _ = self.counts._unsafe_mut_pointer()[].capture_drops.fetch_add(1)


def number(value: Value) -> Int:
    return value.code


def choose(
    capture: Capture,
    key: DomainKey,
    var value: Optional[SharedValue[Value]],
    pending: Bool,
) -> Bool:
    var valid = key.code == 7 and not pending
    if case .some(ref held) = value:
        valid = valid and held.with_value(number) == 42
    else:
        valid = False
    if not valid:
        capture.counts._unsafe_mut_pointer()[].invalid.store(1)
    _ = capture.counts._unsafe_mut_pointer()[].selected.fetch_add(1)
    return valid


def committed(capture: Capture):
    _ = capture.counts._unsafe_mut_pointer()[].committed.fetch_add(1)


def main() raises:
    var memory = PreparedMemory(32, 4096)
    var counts = (
        memory.reserve[Counts]()
        .initialize(
            Counts(
                Atomic(Int64(0)),
                Atomic(Int64(0)),
                Atomic(Int64(0)),
                Atomic(Int64(0)),
                Atomic(Int64(0)),
            )
        )
        .share()
    )
    var owner = (
        memory.reserve[Capture]()
        .initialize(Capture(counts.try_clone()))
        .share()
    )
    var callbacks = InvalidationCallbacks[
        DomainKey, Value, DomainError
    ].from_shared[Capture, choose, committed](owner.try_clone())
    var clone = callbacks.try_clone()
    _ = owner^
    assert_equal(counts.value().capture_drops.load(), 0)
    _ = callbacks^
    assert_equal(counts.value().capture_drops.load(), 0)

    var value = SharedValue[Value].prepare(
        memory, Value(42, counts.try_clone())
    )
    var record = Entry[DomainKey, Value, DomainError](
        EntryKey[DomainKey].prepare(memory, DomainKey(7)),
        OutcomeStorage[Value, DomainError].reserve_ordinary(memory),
        CacheNotification.ordinary(memory),
        Cancellation.prepare(memory),
    )
    record.state = EntryState[Value, DomainError](
        Outcome[
            SharedValue[Value], FailureReason[SharedValue[DomainError]]
        ].success(value^),
        None,
        False,
        False,
        False,
        None,
    )
    var entry = IndexEntry[Entry[DomainKey, Value, DomainError]].publish(
        memory.reserve[Entry[DomainKey, Value, DomainError]](), record^
    )
    assert_true(clone.choose(entry))
    clone.on_commit()
    assert_equal(counts.value().selected.load(), 1)
    assert_equal(counts.value().committed.load(), 1)
    assert_equal(counts.value().invalid.load(), 0)
    assert_equal(counts.value().value_drops.load(), 0)
    _ = entry^
    assert_equal(counts.value().value_drops.load(), 1)
    assert_equal(counts.value().capture_drops.load(), 0)
    _ = clone^
    assert_equal(counts.value().capture_drops.load(), 1)
    _ = counts^
    assert_equal(memory.usage().active, 0)
