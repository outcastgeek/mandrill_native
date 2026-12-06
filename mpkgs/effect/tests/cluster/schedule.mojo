"""Caller-clock logical scheduling through the canonical Cron engine."""
from std.testing import assert_true, assert_equal
from effect.cluster.schedule import (
    ClusterSchedule,
    ClusterScheduleId,
    ConcurrentOccurrencePolicy,
    ScheduleDisposition,
)
from effect.data.primary_key import KeyDomain, KeyNamespace, StableKey
from effect.time.cron import (
    Cron,
    CalendarTransitionPolicy,
    RuntimeMissedPolicy,
    MissedOccurrencePolicy,
    FixedOffsetZone,
    CronSearchBudget,
)
from effect.time.duration import UtcMillis, Duration
from effect.memory.storage import PreparedMemory


struct Jobs(KeyDomain):
    comptime TAG = "cluster-jobs"


def main() raises:
    var memory = PreparedMemory(256, 32768)
    var namespace: type_of(KeyNamespace[Jobs]("jobs", memory))
    try:
        namespace = KeyNamespace[Jobs]("jobs", memory)
    except:
        raise Error("namespace")
    var key: type_of(StableKey[Jobs].new(namespace, "hourly", memory))
    try:
        key = StableKey[Jobs].new(namespace, "hourly", memory)
    except:
        raise Error("schedule key")
    var cron: type_of(Cron.parse("0 * * * *"))
    try:
        cron = Cron.parse("0 * * * *")
    except:
        raise Error("cron")
    var missed: RuntimeMissedPolicy
    var zone: FixedOffsetZone
    var budget: CronSearchBudget
    try:
        missed = RuntimeMissedPolicy(MissedOccurrencePolicy.All)
        zone = FixedOffsetZone(0)
        budget = CronSearchBudget(4, 100)
    except:
        raise Error("calendar policy")
    var schedule = ClusterSchedule.new(
        ClusterScheduleId.from_stable(key^),
        cron,
        CalendarTransitionPolicy(),
        missed,
        ConcurrentOccurrencePolicy.skip(),
        Duration.from_milliseconds(1800000),
    )
    var planned: type_of(
        schedule.plan_due(
            UtcMillis(0), UtcMillis(7200000), zone, budget, True, memory
        )
    )
    try:
        planned = schedule.plan_due(
            UtcMillis(0), UtcMillis(7200000), zone, budget, True, memory
        )
    except:
        raise Error("plan")
    assert_equal(len(planned), 2)
    assert_equal(planned.get(0).id.instant.value(), Int64(3600000))
    assert_equal(planned.get(0).deadline.value(), Int64(5400000))
    assert_true(
        planned.get(0).disposition == ScheduleDisposition.missed_deadline()
    )
    assert_true(
        planned.get(1).disposition == ScheduleDisposition.skipped_while_active()
    )
    var replay: type_of(
        schedule.plan_due(
            UtcMillis(0), UtcMillis(7200000), zone, budget, False, memory
        )
    )
    try:
        replay = schedule.plan_due(
            UtcMillis(0), UtcMillis(7200000), zone, budget, False, memory
        )
    except:
        raise Error("repeat plan")
    assert_true(planned.get(1).id == replay.get(1).id)
    assert_true(replay.get(1).disposition == ScheduleDisposition.dispatch())
