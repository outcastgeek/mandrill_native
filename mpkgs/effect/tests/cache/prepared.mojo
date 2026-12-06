"""Cache index ordering and independent prepared role inventories."""
from effect.cache.index import (
    CacheList,
    CacheIndex,
    PreparedCacheIndex,
    retain_selected,
    settlement_discard_position,
)
from effect.cache.entry import IndexEntry
from effect.cache.prepared_outcome import (
    PreparedOutcomeCapacity,
    PreparedOutcomePool,
    OutcomeStorage,
)
from effect.cache.shared import SharedValue
from effect.cache.notification import CacheNotification
from effect.cache.prepared import (
    PreparedCacheCapacity,
    PreparedCacheStorage,
    CacheLoaderDemand,
)
from effect.cache.policy import CacheCapacity
from effect.cache.observation import clone_observed, CacheCleanup
from effect.core.outcome import (
    Outcome,
    FailureReason,
    Finalization,
    PrimaryOutcome,
    CleanupFailure,
    CleanupRecord,
    ReadyCleanup,
    Defect,
    LibraryDefect,
    Refusal,
    ProviderFailure,
)
from effect.core.cleanup import _overflow
from effect.memory.storage import (
    PreparedMemory,
    MemoryPlan,
    MemoryError,
    PoolLease,
)
from effect.memory.layout import MemoryLayout
from effect.memory.cleanup import (
    PreparedCleanupReservation,
    PreparedCleanupPool,
    PreparedCleanupConfig,
)
from effect.runtime.wake import _RunWake
from std.testing import assert_equal, assert_true


def no_slot[
    T: Movable & Deinitable, F: def() raises MemoryError -> T
](factory: F) raises:
    var refused = False
    try:
        _ = factory()
    except error:
        refused = error.code == MemoryError.NoSlot
    assert_true(refused)


def number(value: Int) -> Int:
    return value


def shared_number(value: SharedValue[Int]) -> Int:
    return value.with_value(number)


def shared_report(
    var outcome: Outcome[SharedValue[Int], FailureReason[SharedValue[Int]]]
) raises -> Finalization[SharedValue[Int]]:
    try:
        _ = outcome^.take()
    except reason:
        try:
            _ = reason^.into_primary()
        except details:
            return details^
    raise Error("expected compound shared outcome")


def compound(memory: PreparedMemory) raises MemoryError -> FailureReason[Int]:
    var report = Finalization(
        PrimaryOutcome[Int].failed(13),
        ReadyCleanup(
            memory.reserve[CleanupRecord[Int]](),
            CleanupFailure[Int].failure(17),
        ),
    )
    report.append_cleanup(
        ReadyCleanup(
            memory.reserve[CleanupRecord[Int]](),
            CleanupFailure[Int].failure(19),
        )
    )
    report.append_cleanup(
        ReadyCleanup(
            memory.reserve[CleanupRecord[Int]](),
            CleanupFailure[Int].failure(23),
        )
    )
    return FailureReason[Int].finalization_failed(report^)


def ordinary_outcomes() raises:
    var source_memory = PreparedMemory(3, 512)
    var memory = PreparedMemory(16, 1024)
    var ordinary = OutcomeStorage[Int, Int].reserve_ordinary(memory)
    # The existing compound result takes precedence over a late TTL defect.
    var result = ordinary^.publish(
        Outcome[Int, FailureReason[Int]].failure(compound(source_memory)),
        Defect.library(LibraryDefect.MissingInterpreterOutcome),
    )
    var details = shared_report(result^)
    assert_equal(details.cleanups.count(), 3)
    for expected in [17, 19, 23]:
        var value = details.cleanups.pop()
        assert_equal(
            value.value().visit(
                shared_number,
                lambda (value: Defect) -> Int: -1,
                lambda () -> Int: -2,
                lambda (value: Refusal) -> Int: -3,
                lambda (value: ProviderFailure) -> Int: -4,
            ),
            expected,
        )
    _ = details^
    assert_equal(source_memory.usage().active, 0)
    assert_equal(memory.usage().active, 0)
    ordinary = OutcomeStorage[Int, Int].reserve_ordinary(memory)
    var late = ordinary^.publish(
        Outcome[Int, FailureReason[Int]].success(37),
        Defect.library(LibraryDefect.MissingInterpreterOutcome),
    )
    details = shared_report(late^)
    assert_equal(details.cleanups.count(), 1)
    _ = details^
    assert_equal(memory.usage().active, 0)
    var frames = PreparedMemory(16, 1024)
    var regional = OutcomeStorage[Int, Int].reserve_regional(
        frames, None, memory
    )
    result = regional^.publish(
        Outcome[Int, FailureReason[Int]].failure(compound(source_memory))
    )
    details = shared_report(result^)
    assert_equal(details.cleanups.count(), 3)
    _ = details^
    assert_equal(frames.usage().active, 0)
    assert_equal(memory.usage().active, 0)


def prepared_outcomes() raises:
    var plan = MemoryPlan(1024 * 1024)
    var limits = PreparedOutcomeCapacity(2, 2, 2, 2, 0)
    var before = plan.assigned()
    var pool = PreparedOutcomePool[Int, Int].prepare(plan, limits)
    assert_equal(
        plan.assigned() - before,
        PreparedOutcomePool[Int, Int].storage_bytes(limits),
    )
    var held = pool.reserve()
    var refused = False
    try:
        _ = pool.reserve()
    except error:
        refused = error.code == MemoryError.NoSlot
    assert_true(refused)
    assert_equal(pool.values._memory.usage().active, 1)
    assert_equal(pool.cleanup.pool.usage().active, 1)
    assert_equal(pool.error_rows.usage().active, 1)
    var published = held^.publish(Outcome[Int, FailureReason[Int]].success(37))
    var escaped: Optional[SharedValue[Int]] = None
    try:
        escaped = published^.take()
    except reason:
        pass
    assert_true(Bool(escaped))
    var alias = escaped.value().try_clone()
    _ = escaped^
    assert_equal(pool.values._memory.usage().active, 1)
    assert_equal(alias.with_value(number), 37)
    _ = alias^
    assert_equal(pool.values._memory.usage().active, 0)
    assert_equal(pool.errors._memory.usage().active, 0)
    assert_equal(pool.cleanup.pool.usage().active, 0)
    var source_memory = PreparedMemory(3, 512)
    var report = Finalization(
        PrimaryOutcome[Int].failed(13),
        ReadyCleanup(
            source_memory.reserve[CleanupRecord[Int]](),
            CleanupFailure[Int].failure(17),
        ),
    )
    report.append_cleanup(
        ReadyCleanup(
            source_memory.reserve[CleanupRecord[Int]](),
            CleanupFailure[Int].failure(19),
        )
    )
    report.append_cleanup(
        ReadyCleanup(
            source_memory.reserve[CleanupRecord[Int]](),
            CleanupFailure[Int].failure(23),
        )
    )
    var admission = pool.reserve()
    var failed = admission^.publish(
        Outcome[Int, FailureReason[Int]].failure(
            FailureReason[Int].finalization_failed(report^)
        )
    )
    var details: Optional[Finalization[SharedValue[Int]]] = None
    try:
        _ = failed^.take()
    except reason:
        try:
            _ = reason^.into_primary()
        except finalized:
            details = finalized^
    assert_true(Bool(details))
    assert_equal(source_memory.usage().active, 0)
    assert_equal(pool.errors._memory.usage().active, 2)
    assert_equal(
        details.value().primary.visit(
            lambda () -> Int: 0,
            shared_number,
            lambda (value: Defect) -> Int: -1,
            lambda () -> Int: -2,
            lambda (value: Refusal) -> Int: -3,
            lambda (value: ProviderFailure) -> Int: -4,
        ),
        13,
    )
    assert_equal(details.value().cleanups.count(), 2)
    var first = details.value().cleanups.pop()
    assert_equal(
        first.value().visit(
            shared_number,
            lambda (value: Defect) -> Int: -1,
            lambda () -> Int: -2,
            lambda (value: Refusal) -> Int: -3,
            lambda (value: ProviderFailure) -> Int: -4,
        ),
        17,
    )
    var summary = details.value().cleanups.pop()
    var overflow = summary.value().visit(
        lambda (value: SharedValue[Int]) -> Optional[LibraryDefect]: None,
        _overflow,
        lambda () -> Optional[LibraryDefect]: None,
        lambda (value: Refusal) -> Optional[LibraryDefect]: None,
        lambda (value: ProviderFailure) -> Optional[LibraryDefect]: None,
    )
    assert_equal(overflow.value().omitted, UInt(2))
    _ = first^
    _ = details^
    assert_equal(pool.errors._memory.usage().active, 0)
    assert_equal(pool.cleanup.pool.usage().active, 0)


def cache_storage() raises:
    var capacity = PreparedCacheCapacity(
        CacheCapacity.bounded(1), 1, 1, 1, 1, 1, 1, 2, 2, 2, 1, 0
    )
    var layout = MemoryLayout.of[Int]()
    var demand = CacheLoaderDemand(layout, 1)
    var amount = PreparedCacheStorage[Int, Int, Int, Int, Int].storage_bytes(
        capacity, demand
    )
    var plan = MemoryPlan(PreparedMemory.storage_bytes(0, 0) + 2 * amount)
    var before = plan.assigned()
    var storage = PreparedCacheStorage[Int, Int, Int, Int, Int].prepare(
        plan, capacity, demand
    )
    assert_equal(plan.assigned() - before, amount)
    var cloned_storage = storage.try_clone()
    var other = PreparedCacheStorage[Int, Int, Int, Int, Int].prepare(
        plan, capacity, demand
    )
    var key = storage.payloads.publish_key(storage.payloads.reserve_key(), 7)
    var alias = key.try_clone()
    assert_true(storage.payloads.owns_key(key))
    assert_true(cloned_storage.payloads.owns_key(key))
    assert_true(not other.payloads.owns_key(key))
    var refused = False
    try:
        _ = cloned_storage.payloads.reserve_key()
    except error:
        refused = error.code == MemoryError.NoSlot
    assert_true(refused)
    var maintenance = storage.payloads.reserve_maintenance_key()
    var maintenance_key = storage.payloads.publish_key(maintenance^, 11)
    assert_equal(maintenance_key.value(), 11)
    _ = key^
    assert_equal(alias.value(), 7)
    _ = alias^
    var reused = storage.payloads.publish_key(
        storage.payloads.reserve_key(), 13
    )
    assert_equal(reused.value(), 13)
    var entry = IndexEntry[Int].publish(storage.payloads.reserve_entry(), 17)
    assert_equal(entry.value(), 17)
    var first = storage.payloads.reserve_retirement()
    var shutdown = storage.payloads.reserve_retirement()
    refused = False
    try:
        _ = storage.payloads.reserve_retirement()
    except error:
        refused = error.code == MemoryError.NoSlot
    assert_true(refused)
    _ = first^
    _ = shutdown^
    _ = reused^
    _ = maintenance_key^
    _ = entry^


def notifications() raises:
    var memory = PreparedMemory(16, 2048)
    var event = CacheNotification.prepare(memory, 2)
    var retained = event.try_clone()
    var first = event.subscribe()
    var second = event.subscribe()
    no_slot(lambda () raises MemoryError -> type_of(first): event.subscribe())
    var wake1 = _RunWake.prepare(memory)
    var wake2 = _RunWake.prepare(memory)
    var epoch1 = first.reset()
    var epoch2 = second.reset()
    assert_true(not first.arm(wake1, epoch1))
    assert_true(not second.arm(wake2, epoch2))
    event.notify_all()
    assert_true(wake1._take_ready())
    assert_true(wake2._take_ready())
    event.notify_all()
    assert_true(not wake1._take_ready())
    var since = first.reset()
    event.notify_all()
    assert_true(first.arm(wake1, since))
    assert_true(wake1._take_ready())
    var current = second.reset()
    assert_true(not second.arm(wake2, current))
    second.detach()
    event.notify_all()
    assert_true(not wake2._take_ready())
    _ = second^
    var reused = retained.subscribe()
    var fresh = reused.reset()
    assert_true(not reused.arm(wake2, fresh))
    retained.notify_all()
    assert_true(wake2._take_ready())
    reused.detach()


def ordinary_notifications() raises:
    var memory = PreparedMemory(8, 2048)
    var wakes = PreparedMemory(1, 1024)
    var event = CacheNotification.ordinary(memory)
    var first = event.subscribe()
    var second = event.subscribe()
    assert_equal(memory.usage().active, 3)
    var wake = _RunWake.prepare(wakes)
    var epoch = first.reset()
    assert_true(not first.arm(wake, epoch))
    event.notify_all()
    assert_true(wake._take_ready())
    second.detach()
    _ = first^
    assert_equal(memory.usage().active, 2)
    var reused = event.subscribe()
    assert_equal(memory.usage().active, 3)
    reused.detach()
    second.detach()
    _ = second^
    _ = reused^
    _ = event^
    assert_equal(memory.usage().active, 0)


def observation_refusal_retry() raises:
    var controls = PreparedMemory(16, 2048)
    var values = PreparedMemory(8, 1024)
    var diagnostics = PreparedMemory(3, 1024)
    var limited = PreparedMemory(1, 1024, owner_limit=3)
    var plan = MemoryPlan(131072)
    var pool = PreparedCleanupPool[SharedValue[Int]].prepare(plan, 1, 0)
    var config = PreparedCleanupConfig.new(
        pool.try_clone(), PreparedMemory(1, 64)
    )
    var cleanup = Optional(config.reserve_failures(controls))
    var report = Finalization(
        PrimaryOutcome[SharedValue[Int]].failed(
            SharedValue[Int].prepare(values, 13)
        ),
        ReadyCleanup(
            diagnostics.reserve[CleanupRecord[SharedValue[Int]]](),
            CleanupFailure[SharedValue[Int]].failure(
                SharedValue[Int].prepare(values, 17)
            ),
        ),
    )
    report.append_cleanup(
        ReadyCleanup(
            diagnostics.reserve[CleanupRecord[SharedValue[Int]]](),
            CleanupFailure[SharedValue[Int]].failure(
                SharedValue[Int].prepare(values, 19)
            ),
        )
    )
    report.append_cleanup(
        ReadyCleanup(
            diagnostics.reserve[CleanupRecord[SharedValue[Int]]](),
            CleanupFailure[SharedValue[Int]].failure(
                SharedValue[Int].prepare(limited, 23)
            ),
        )
    )
    var source = Outcome[
        SharedValue[Int], FailureReason[SharedValue[Int]]
    ].failure(FailureReason[SharedValue[Int]].finalization_failed(report^))
    var pressure = limited.try_clone()
    var before = controls.usage().attempts
    var refused = False
    try:
        _ = clone_observed(source, True, cleanup, controls)
    except error:
        refused = error.code == MemoryError.OwnerLimit
    assert_true(refused)
    assert_true(Bool(cleanup))
    assert_equal(pool.usage().active, 1)
    assert_equal(controls.usage().attempts, before)
    _ = pressure^
    var observed = clone_observed(source, True, cleanup, controls)
    assert_true(not cleanup)
    var details = shared_report(observed^)
    assert_equal(
        details.primary.visit(
            lambda () -> Int: 0,
            lambda (value: SharedValue[Int]) -> Int: 0,
            lambda (value: Defect) -> Int: 0,
            lambda () -> Int: 1,
            lambda (value: Refusal) -> Int: 0,
            lambda (value: ProviderFailure) -> Int: 0,
        ),
        1,
    )
    assert_equal(details.cleanups.count(), 2)
    _ = details^
    assert_equal(pool.usage().active, 0)
    assert_equal(diagnostics.usage().active, 3)
    _ = source^
    assert_equal(values.usage().active, 0)
    assert_equal(limited.usage().active, 0)


def observation_existing_tail() raises:
    var controls = PreparedMemory(16, 2048)
    var values = PreparedMemory(8, 1024)
    var diagnostics = PreparedMemory(3, 1024)
    var plan = MemoryPlan(131072)
    var pool = PreparedCleanupPool[SharedValue[Int]].prepare(plan, 1, 2)
    var config = PreparedCleanupConfig.new(
        pool.try_clone(), PreparedMemory(1, 64)
    )
    var cleanup = Optional(
        CacheCleanup[Int].prepared(config.reserve_failures(controls), controls)
    )
    cleanup.value().push(
        CleanupFailure[SharedValue[Int]].failure(
            SharedValue[Int].prepare(values, 99)
        )
    )
    var report = Finalization(
        PrimaryOutcome[SharedValue[Int]].failed(
            SharedValue[Int].prepare(values, 13)
        ),
        ReadyCleanup(
            diagnostics.reserve[CleanupRecord[SharedValue[Int]]](),
            CleanupFailure[SharedValue[Int]].failure(
                SharedValue[Int].prepare(values, 17)
            ),
        ),
    )
    report.append_cleanup(
        ReadyCleanup(
            diagnostics.reserve[CleanupRecord[SharedValue[Int]]](),
            CleanupFailure[SharedValue[Int]].failure(
                SharedValue[Int].prepare(values, 19)
            ),
        )
    )
    report.append_cleanup(
        ReadyCleanup(
            diagnostics.reserve[CleanupRecord[SharedValue[Int]]](),
            CleanupFailure[SharedValue[Int]].failure(
                SharedValue[Int].prepare(values, 23)
            ),
        )
    )
    var source = Outcome[
        SharedValue[Int], FailureReason[SharedValue[Int]]
    ].failure(FailureReason[SharedValue[Int]].finalization_failed(report^))
    var observed = clone_observed(source, True, cleanup, controls)
    assert_true(not cleanup)
    var details = shared_report(observed^)
    assert_equal(details.cleanups.count(), 4)
    for expected in [17, 99, 19]:
        var failure = details.cleanups.pop()
        assert_equal(
            failure.value().visit(
                shared_number,
                lambda (value: Defect) -> Int: -1,
                lambda () -> Int: -2,
                lambda (value: Refusal) -> Int: -3,
                lambda (value: ProviderFailure) -> Int: -4,
            ),
            expected,
        )
    var summary = details.cleanups.pop()
    var overflow = summary.value().visit(
        lambda (value: SharedValue[Int]) -> Optional[LibraryDefect]: None,
        _overflow,
        lambda () -> Optional[LibraryDefect]: None,
        lambda (value: Refusal) -> Optional[LibraryDefect]: None,
        lambda (value: ProviderFailure) -> Optional[LibraryDefect]: None,
    )
    assert_equal(overflow.value().omitted, UInt(1))
    _ = details^
    assert_equal(pool.usage().active, 0)
    _ = source^
    assert_equal(values.usage().active, 0)


def observation_nonempty_refusal(suffix: Bool, first: Bool) raises:
    var controls = PreparedMemory(16, 2048)
    var values = PreparedMemory(8, 1024)
    var diagnostics = PreparedMemory(3, 1024)
    var limited = PreparedMemory(1, 1024, owner_limit=3)
    var plan = MemoryPlan(131072)
    var pool = PreparedCleanupPool[SharedValue[Int]].prepare(plan, 1, 2)
    var config = PreparedCleanupConfig.new(
        pool.try_clone(), PreparedMemory(1, 64)
    )
    var cleanup = Optional(
        CacheCleanup[Int].prepared(config.reserve_failures(controls), controls)
    )
    cleanup.value().push(
        CleanupFailure[SharedValue[Int]].failure(
            SharedValue[Int].prepare(values, 99)
        )
    )
    var admitted = cleanup.value()._admitted.value().address()
    var primary = SharedValue[Int].prepare(
        limited if not suffix and not first else values, 13
    )
    var head = SharedValue[Int].prepare(limited if first else values, 17)
    var report = Finalization(
        PrimaryOutcome[SharedValue[Int]].failed(primary^),
        ReadyCleanup(
            diagnostics.reserve[CleanupRecord[SharedValue[Int]]](),
            CleanupFailure[SharedValue[Int]].failure(head^),
        ),
    )
    report.append_cleanup(
        ReadyCleanup(
            diagnostics.reserve[CleanupRecord[SharedValue[Int]]](),
            CleanupFailure[SharedValue[Int]].failure(
                SharedValue[Int].prepare(values, 19)
            ),
        )
    )
    if suffix:
        report.append_cleanup(
            ReadyCleanup(
                diagnostics.reserve[CleanupRecord[SharedValue[Int]]](),
                CleanupFailure[SharedValue[Int]].failure(
                    SharedValue[Int].prepare(limited, 23)
                ),
            )
        )
    var source = Outcome[
        SharedValue[Int], FailureReason[SharedValue[Int]]
    ].failure(FailureReason[SharedValue[Int]].finalization_failed(report^))
    var pressure = limited.try_clone()
    var attempts = controls.usage().attempts
    var refused = False
    try:
        _ = clone_observed(source, False, cleanup, controls)
    except error:
        refused = error.code == MemoryError.OwnerLimit
    assert_true(refused)
    assert_true(Bool(cleanup))
    assert_equal(len(cleanup.value()), 0 if suffix else 1)
    assert_equal(cleanup.value()._admitted.value().address(), admitted)
    assert_equal(pool.usage().active, 1)
    assert_equal(controls.usage().attempts, attempts)
    _ = pressure^
    var observed = clone_observed(source, False, cleanup, controls)
    assert_true(not cleanup)
    var details = shared_report(observed^)
    assert_equal(details.cleanups.count(), 3)
    for index in range(3):
        var number = 17
        if index == 1:
            number = 19 if suffix else 99
        elif index == 2:
            number = 23 if suffix else 19
        var failure = details.cleanups.pop()
        assert_equal(
            failure.value().visit(
                shared_number,
                lambda (value: Defect) -> Int: -1,
                lambda () -> Int: -2,
                lambda (value: Refusal) -> Int: -3,
                lambda (value: ProviderFailure) -> Int: -4,
            ),
            number,
        )
    _ = details^
    assert_equal(pool.usage().active, 0)
    _ = source^
    assert_equal(values.usage().active, 0)
    assert_equal(limited.usage().active, 0)


def index_ordering() raises:
    var memory = PreparedMemory(16, 1024)
    var oldest = IndexEntry[Int].publish(memory.reserve[Int](), 1)
    var pending = IndexEntry[Int].publish(memory.reserve[Int](), 0)
    var newest = IndexEntry[Int].publish(memory.reserve[Int](), 2)
    var rows = CacheIndex[Int](memory)
    rows.append(oldest.try_clone())
    rows.append(pending.try_clone())
    rows.append(newest.try_clone())

    def completed(value: Int) -> Bool:
        return value != 0

    assert_equal(
        settlement_discard_position(rows, newest, 2, False, completed).or_else(
            -1
        ),
        -1,
    )
    assert_equal(
        settlement_discard_position(rows, newest, 1, False, completed).or_else(
            -1
        ),
        0,
    )
    rows.touch(0)
    assert_equal(rows.get(2).value(), 1)
    assert_equal(
        settlement_discard_position(rows, newest, 1, False, completed).or_else(
            -1
        ),
        1,
    )
    rows.append(pending.try_clone())
    retain_selected(rows, lambda (entry: IndexEntry[Int]) -> Bool: True)
    assert_equal(len(rows), 3)
    assert_equal(rows.get(0).value(), 0)
    assert_equal(rows.get(1).value(), 2)
    assert_equal(rows.get(2).value(), 1)
    rows.clear()
    _ = rows^
    _ = oldest^
    _ = pending^
    _ = newest^
    assert_equal(memory.usage().active, 0)
    var key_memory = PreparedMemory(1, 128)
    var first = IndexEntry[Int].publish(key_memory.reserve[Int](), 7)
    var weak = first.downgrade()
    assert_true(weak.matches_entry(first))
    _ = first^
    var next = IndexEntry[Int].publish(key_memory.reserve[Int](), 11)
    assert_true(not weak.matches_entry(next))
    assert_true(not weak.upgrade())


def prepared_indexes() raises:
    var amount = PreparedCacheIndex[Int, Int].storage_bytes(2, 1, 1, 1, 1)
    var plan = MemoryPlan(PreparedMemory.storage_bytes(0, 0) + amount)
    var before = plan.assigned()
    var pool = PreparedCacheIndex[Int, Int].prepare(plan, 2, 1, 1, 1, 1)
    assert_equal(plan.assigned() - before, amount)
    var first = pool.reserve()
    var snapshot = pool.reserve()
    no_slot(lambda () raises MemoryError -> CacheIndex[Int]: pool.reserve())
    var memory = PreparedMemory(1, 128)
    first.append(IndexEntry[Int].publish(memory.reserve[Int](), 17))
    _ = first^
    var empty = pool.reserve()
    assert_equal(len(empty), 0)
    assert_equal(memory.usage().active, 0)
    var active = pool.reserve_active()
    var maintenance = pool.reserve_maintenance()
    var shutdown = pool.reserve_shutdown()
    no_slot(
        lambda () raises MemoryError -> CacheIndex[Int]: pool.reserve_active()
    )
    no_slot(
        lambda () raises MemoryError -> CacheIndex[
            Int
        ]: pool.reserve_maintenance()
    )
    no_slot(
        lambda () raises MemoryError -> CacheIndex[Int]: pool.reserve_shutdown()
    )
    var diagnostic = pool.reserve_diagnostic()
    var observer = pool.reserve_observer()
    no_slot(
        lambda () raises MemoryError -> PoolLease[
            NoneType
        ]: pool.reserve_diagnostic()
    )
    no_slot(
        lambda () raises MemoryError -> PoolLease[
            NoneType
        ]: pool.reserve_observer()
    )
    var records = pool.reserve_diagnostics()
    var other_records = pool.reserve_diagnostics()
    no_slot(
        lambda () raises MemoryError -> CacheList[
            Int
        ]: pool.reserve_diagnostics()
    )
    _ = snapshot^
    _ = empty^
    _ = active^
    _ = maintenance^
    _ = shutdown^
    _ = diagnostic^
    _ = observer^
    _ = records^
    _ = other_records^
    assert_equal(pool.slots.usage().active, 0)
    assert_equal(pool.active.usage().active, 0)
    assert_equal(pool.maintenance.usage().active, 0)
    assert_equal(pool.shutdown.usage().active, 0)
    assert_equal(pool.diagnostics.usage().active, 0)


def main() raises:
    index_ordering()
    prepared_indexes()
    prepared_outcomes()
    ordinary_outcomes()
    cache_storage()
    notifications()
    ordinary_notifications()
    observation_refusal_retry()
    observation_existing_tail()
    observation_nonempty_refusal(True, False)
    observation_nonempty_refusal(False, False)
    observation_nonempty_refusal(False, True)
    print("Cache prepared index roles, outcome custody and notifications: PASS")
