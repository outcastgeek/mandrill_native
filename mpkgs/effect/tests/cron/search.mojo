from effect.time.cron import (
    Cron,
    CalendarZone,
    CivilDateTime,
    LocalResolution,
    CalendarTimeError,
    CalendarTransitionPolicy,
    CronSearchBudget,
    CronEvalErrorKind,
    FixedOffsetZone,
    occurrences_between,
    due,
    MissedOccurrencePolicy,
    OverlapPolicy,
    RuntimeTransitionPolicy,
    RuntimeMissedPolicy,
    due_dynamic,
    occurrences_between_runtime,
)
from effect.time import UtcMillis
from effect.memory import PreparedMemory, SharedSlot, MemoryError
from std.atomic import Atomic
from std.testing import assert_equal, assert_true


@fieldwise_init
struct Zone(CalendarZone):
    comptime Error = CalendarTimeError
    var calls: SharedSlot[Atomic[Int64]]

    def resolve(
        self, local: CivilDateTime
    ) raises CalendarTimeError -> LocalResolution:
        _ = self.calls._unsafe_mut_pointer()[].fetch_add(Int64(1))
        _ = self.calls
        var seconds = local.epoch_seconds()
        if seconds == 3600:
            return LocalResolution.overlap(UtcMillis(0), UtcMillis(3600000))
        return LocalResolution.unique(UtcMillis(Int64(seconds * 1000)))


def main() raises:
    var cron = Cron.parse("0 * * * *")
    var memory = PreparedMemory(2, 8192)
    var zone = FixedOffsetZone(0)
    var budget = CronSearchBudget(4, 100)
    var values = occurrences_between[4](
        cron,
        UtcMillis(0),
        UtcMillis(7200000),
        zone,
        CalendarTransitionPolicy(),
        budget,
        memory,
    )
    assert_equal(len(values), 2)
    assert_equal(values.at(0).instant.value(), 3600000)
    assert_equal(values.at(1).instant.value(), 7200000)
    _ = values^
    var latest = due[4, MissedOccurrencePolicy.Latest](
        cron,
        UtcMillis(0),
        UtcMillis(7200000),
        zone,
        CalendarTransitionPolicy(),
        budget,
        memory,
    )
    assert_equal(len(latest), 1)
    assert_equal(latest.at(0).instant.value(), 7200000)
    _ = latest^
    var controls = PreparedMemory(2, 64)
    var calls = (
        controls.reserve[Atomic[Int64]]().initialize(Atomic(Int64(0))).share()
    )
    var counted = Zone(calls.try_clone())
    var overlap = occurrences_between[4](
        Cron.parse("0 1 * * *"),
        UtcMillis(-1),
        UtcMillis(3600000),
        counted,
        CalendarTransitionPolicy[False, OverlapPolicy.Both](),
        budget,
        memory,
    )
    assert_equal(len(overlap), 2)
    assert_equal(overlap.at(0).instant.value(), 0)
    assert_equal(overlap.at(1).instant.value(), 3600000)
    _ = overlap^
    var empty = PreparedMemory(0, 8192)
    var before = calls.value().load()
    var failed = False
    try:
        _ = occurrences_between[4](
            cron,
            UtcMillis(0),
            UtcMillis(7200000),
            counted,
            CalendarTransitionPolicy(),
            budget,
            empty,
        )
    except error:
        failed = error.kind == CronEvalErrorKind.Memory
        assert_equal(error.memory_error.value().code, MemoryError.NoSlot)
    assert_true(failed)
    assert_equal(calls.value().load(), before)
    assert_equal(memory.usage().active, 0)
    var dynamic = due_dynamic[4](
        Cron.parse_dynamic("0 * * * *", True),
        UtcMillis(0),
        UtcMillis(7200000),
        zone,
        RuntimeTransitionPolicy(False, OverlapPolicy.Earlier),
        RuntimeMissedPolicy(MissedOccurrencePolicy.Latest),
        budget,
        memory,
    )
    assert_equal(len(dynamic), 1)
    assert_equal(dynamic.at(0).instant.value(), 7200000)
    _ = dynamic^
    var capacity = 3
    var runtime = occurrences_between_runtime(
        cron,
        UtcMillis(0),
        UtcMillis(7200000),
        zone,
        CalendarTransitionPolicy(),
        budget,
        capacity,
        memory,
    )
    assert_equal(runtime.capacity(), capacity)
    assert_equal(len(runtime), 2)
    _ = runtime^
    failed = False
    try:
        _ = occurrences_between_runtime(
            cron,
            UtcMillis(0),
            UtcMillis(7200000),
            zone,
            CalendarTransitionPolicy(),
            budget,
            1,
            memory,
        )
    except error:
        failed = error.kind == CronEvalErrorKind.Memory
    assert_true(failed)
    assert_equal(memory.usage().active, 0)
    var growing = occurrences_between(
        cron,
        UtcMillis(0),
        UtcMillis(10800000),
        zone,
        CalendarTransitionPolicy(),
        budget,
        memory,
    )
    assert_equal(len(growing), 3)
    assert_equal(growing.at(2).instant.value(), 10800000)
    _ = growing^
    var single = PreparedMemory(1, 8192)
    failed = False
    try:
        _ = occurrences_between(
            cron,
            UtcMillis(0),
            UtcMillis(7200000),
            zone,
            CalendarTransitionPolicy(),
            budget,
            single,
        )
    except error:
        failed = error.kind == CronEvalErrorKind.Memory
        assert_equal(error.memory_error.value().code, MemoryError.NoSlot)
    assert_true(failed)
    assert_equal(single.usage().active, 0)
    var none_due = occurrences_between(
        cron,
        UtcMillis(0),
        UtcMillis(0),
        zone,
        CalendarTransitionPolicy(),
        budget,
        empty,
    )
    assert_equal(len(none_due), 0)
    _ = none_due^
    assert_equal(memory.usage().active, 0)
