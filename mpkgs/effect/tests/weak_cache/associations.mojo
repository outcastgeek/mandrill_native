"""Association generation claims and weak publication use real Cache owners."""
from std.testing import assert_equal, assert_true, assert_false
from std.utils.lock import BlockingSpinLock, BlockingScopedLock
from effect.core.computation import Effect
from effect.memory.storage import (
    PreparedMemory,
    MemoryPlan,
    SharedSlot,
    MemoryError,
)
from effect.cache.index import _prepare_rows
from effect.cache.entry import EntryKey
from effect.cache.runtime import Entry
from effect.cache.prepared_outcome import OutcomeStorage
from effect.cache.notification import CacheNotification
from effect.runtime.cancellation import Cancellation
from effect.cache.shared import SharedValue, WeakValue
from effect.cache.weak.values import (
    Key,
    StrongEntry,
    WeakEntry,
    WeakEnvironment,
)
from effect.cache.weak.partition import CachePartition
from effect.cache.weak.associations import (
    Association,
    Associations,
    AssociationClaim,
)

comptime Row = Association[Int, Int, Int]
comptime Table = Associations[Int, Int, Int]
comptime Strong = StrongEntry[Int, Int, Int]


struct Rows:
    pass


def make_entry(
    identity: WeakValue[Int], partition: CachePartition, memory: PreparedMemory
) raises MemoryError -> Strong:
    var key = Key[Int, Int, Int](
        identity.try_clone(),
        partition.try_clone(),
        Effect[Int, Int, WeakEnvironment](),
    )
    var owned_key = EntryKey[Key[Int, Int, Int]].prepare(memory, key^)
    var entry = Entry[Key[Int, Int, Int], Int, Int](
        owned_key^,
        OutcomeStorage[Int, Int].reserve_ordinary(memory),
        CacheNotification.ordinary(memory),
        Cancellation.prepare(memory),
    )
    return Strong.publish(
        memory.reserve[Entry[Key[Int, Int, Int], Int, Int]](), entry^
    )


def generation_claims() raises:
    var memory = PreparedMemory(64, 4096)
    var plan = MemoryPlan(1024 * 1024)
    var pool = _prepare_rows[Row, Rows](plan, 1, 2)
    var table = Table.prepared(pool.try_checkout())
    var identity_owner = SharedValue[Int].prepare(memory, 7)
    var identity = identity_owner.downgrade()
    var partition = CachePartition.default()
    var first = table.select(identity, partition)
    assert_false(first.is_existing())
    var unused, generation = first^.into_parts()
    assert_false(Bool(unused))
    assert_true(Bool(generation))
    var joined = table.select(identity, partition)
    var joined_entry, joined_generation = joined^.into_parts()
    assert_equal(joined_generation, generation)
    assert_equal(len(table.rows), 1)
    assert_equal(table.rows.get(0).pending, UInt(2))
    table.release_claim(generation.value())
    assert_equal(table.rows.get(0).pending, UInt(1))
    table.release_claim(joined_generation.value())
    assert_equal(len(table.rows), 0)
    var next = table.select(identity, partition)
    var next_entry, next_generation = next^.into_parts()
    assert_true(next_generation.value() > generation.value())
    table.release_claim(next_generation.value())
    _ = joined_entry^
    _ = next_entry^


@fieldwise_init
struct ClaimOwner(Movable):
    var gate: BlockingSpinLock
    var entries: Table


def release(
    owner: Pointer[ClaimOwner, MutUnsafeUntrackedOrigin], generation: UInt128
):
    with BlockingScopedLock(owner[].gate):
        owner[].entries.release_claim(generation)


def rollback() raises:
    var memory = PreparedMemory(64, 4096)
    var plan = MemoryPlan(1024 * 1024)
    var pool = _prepare_rows[Row, Rows](plan, 1, 1)
    var owner = (
        memory.reserve[ClaimOwner]()
        .initialize(
            ClaimOwner(BlockingSpinLock(), Table.prepared(pool.try_checkout()))
        )
        .share()
    )
    var identity_owner = SharedValue[Int].prepare(memory, 7)
    var identity = identity_owner.downgrade()
    var partition = CachePartition.default()
    # Admit claim ownership before increasing pending; construction cannot fail
    # after the selected generation becomes the caller's rollback obligation.
    var retained = owner.try_clone()
    var selected = owner._unsafe_mut_pointer()[].entries.select(
        identity, partition
    )
    var entry, generation = selected^.into_parts()
    var claim = AssociationClaim[Int, Int, Int].from_owner[ClaimOwner, release](
        generation, retained^
    )
    assert_equal(owner.value().entries.rows.get(0).pending, UInt(1))
    _ = claim^
    assert_equal(len(owner.value().entries.rows), 0)
    _ = entry^


def publication() raises:
    var memory = PreparedMemory(128, 4096)
    var plan = MemoryPlan(1024 * 1024)
    var pool = _prepare_rows[Row, Rows](plan, 1, 1)
    var table = Table.prepared(pool.try_checkout())
    var identity_owner = SharedValue[Int].prepare(memory, 7)
    var identity = identity_owner.downgrade()
    var partition = CachePartition.default()
    var selected = table.select(identity, partition)
    var unused, generation = selected^.into_parts()
    var original = make_entry(identity, partition, memory)
    var published, previous, unconsumed = table.publish(
        generation, original, original.downgrade()
    )
    assert_true(published)
    assert_false(Bool(previous))
    assert_false(Bool(unconsumed))
    table.release_claim(generation.value())
    var reused = table.select(identity, partition)
    var existing, no_claim = reused^.into_parts()
    assert_true(existing.value().same_entry(original))
    assert_false(Bool(no_claim))
    original.value().invalidate_association()
    var stale = Optional(original.downgrade())
    var replacing = table.select(identity, partition, stale)
    var no_existing, replacement_generation = replacing^.into_parts()
    assert_false(Bool(no_existing))
    assert_equal(replacement_generation, generation)
    var replacement = make_entry(identity, partition, memory)
    var replaced, retired, unused_weak = table.publish(
        replacement_generation, replacement, replacement.downgrade()
    )
    assert_true(replaced)
    assert_true(retired.value().same_entry(original))
    assert_false(Bool(unused_weak))
    table.release_claim(replacement_generation.value())
    # Retired strong entries belong to the caller, never table destruction.
    _ = retired^
    _ = existing^
    _ = original^
    _ = replacement^
    table.prune()
    assert_equal(len(table.rows), 0)
    _ = unused^
    _ = previous^
    _ = unconsumed^
    _ = no_existing^
    _ = unused_weak^


def ordinary_and_partitions() raises:
    var memory = PreparedMemory(128, 4096)
    var table = Table.ordinary(memory)
    var identity_owner = SharedValue[Int].prepare(memory, 7)
    var identity = identity_owner.downgrade()
    var partition = CachePartition.default()
    var named = CachePartition.named("", memory)
    var selected = table.select(identity, partition)
    var unused, no_generation = selected^.into_parts()
    assert_false(Bool(no_generation))
    var entry = make_entry(identity, partition, memory)
    var published, previous, unused_weak = table.publish(
        None, entry, entry.downgrade()
    )
    assert_true(published)
    var different = table.select(identity, named)
    assert_false(different.is_existing())
    var existing = table.select(identity, partition)
    assert_true(existing.is_existing())
    var stale = Optional(entry.downgrade())
    var next = table.select(identity, partition, stale)
    assert_false(next.is_existing())
    assert_equal(len(table.rows), 0)
    _ = unused^
    _ = previous^
    _ = unused_weak^


def main() raises:
    generation_claims()
    rollback()
    publication()
    ordinary_and_partitions()
