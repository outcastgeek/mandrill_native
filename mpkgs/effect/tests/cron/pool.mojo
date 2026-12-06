"""Prepared Cron pages reuse payload storage and retain checked-out results."""
from effect.time.cron import (
    Cron,
    CalendarTimeError,
    CalendarZone,
    CivilDateTime,
    LocalResolution,
    CalendarTransitionPolicy,
    CronSearchBudget,
    CronEvalErrorKind,
    PreparedOccurrencePool,
    occurrences_between_prepared,
    due_prepared,
    MissedOccurrencePolicy,
    RuntimeMissedPolicy,
)
from effect.time import UtcMillis
from effect.memory import (
    PreparedMemory,
    Region,
    RegionKey,
    MemoryError,
    SharedSlot,
)
from std.atomic import Atomic
from std.testing import assert_equal, assert_true


struct Pages:
    pass


@fieldwise_init
struct Zone(CalendarZone):
    comptime Error = CalendarTimeError
    var calls: SharedSlot[Atomic[Int64]]

    def resolve(
        self, local: CivilDateTime
    ) raises CalendarTimeError -> LocalResolution:
        _ = self.calls._unsafe_mut_pointer()[].fetch_add(Int64(1))
        _ = self.calls
        return LocalResolution.unique(
            UtcMillis(Int64(local.epoch_seconds() * 1000))
        )


def main() raises:
    var payload = PreparedMemory(2, 4096)
    var controls = Region[Pages](RegionKey[Pages](), 2, 128)
    var pool = PreparedOccurrencePool.prepare(controls^, payload, 2)
    var counter = PreparedMemory(1, 64)
    var calls = (
        counter.reserve[Atomic[Int64]]().initialize(Atomic[Int64](0)).share()
    )
    var zone = Zone(calls.try_clone())
    var cron = Cron.parse("0 * * * *")
    var budget = CronSearchBudget(4, 100)
    var prepared = payload.usage().attempts
    var first = occurrences_between_prepared(
        cron,
        UtcMillis(0),
        UtcMillis(7200000),
        zone,
        CalendarTransitionPolicy(),
        budget,
        pool,
    )
    assert_equal(len(first), 2)
    assert_equal(first.at(0).instant.value(), 3600000)
    var latest = due_prepared[MissedOccurrencePolicy.Latest](
        cron,
        UtcMillis(0),
        UtcMillis(7200000),
        zone,
        CalendarTransitionPolicy(),
        budget,
        pool,
    )
    assert_equal(len(latest), 1)
    assert_equal(latest.at(0).instant.value(), 7200000)
    assert_equal(payload.usage().attempts, prepared)
    var before = calls.value().load()
    var failed = False
    try:
        _ = occurrences_between_prepared(
            cron,
            UtcMillis(0),
            UtcMillis(7200000),
            zone,
            CalendarTransitionPolicy(),
            budget,
            pool,
        )
    except error:
        failed = error.kind == CronEvalErrorKind.Memory
        assert_equal(error.memory_error.value().code, MemoryError.NoSlot)
    assert_true(failed)
    assert_equal(calls.value().load(), before)
    _ = latest^
    failed = False
    try:
        _ = due_prepared[MissedOccurrencePolicy.Latest](
            cron,
            UtcMillis(0),
            UtcMillis(10800000),
            zone,
            CalendarTransitionPolicy(),
            budget,
            pool,
        )
    except error:
        failed = error.kind == CronEvalErrorKind.Memory
    assert_true(failed)
    var reused = due_prepared(
        cron,
        UtcMillis(0),
        UtcMillis(3600000),
        zone,
        CalendarTransitionPolicy(),
        RuntimeMissedPolicy(MissedOccurrencePolicy.All),
        budget,
        pool,
    )
    assert_equal(len(reused), 1)
    assert_equal(reused.at(0).instant.value(), 3600000)
    assert_equal(payload.usage().attempts, prepared)
    pool.close()
    assert_equal(first.at(1).instant.value(), 7200000)
    assert_equal(reused.at(0).instant.value(), 3600000)
    _ = first^
    _ = reused^
    assert_equal(payload.usage().active, 0)
