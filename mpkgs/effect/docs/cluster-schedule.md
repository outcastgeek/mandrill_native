# Logical Cluster schedules

`ClusterSchedule` plans recurring entity work through the existing `Cron` engine. The caller supplies the zone, search budget, cursor, current UTC instant, active-work flag, and `PreparedMemory`. Planning starts no timer and submits no message.

Construct `ClusterScheduleId.from_stable(key)` from an application-owned typed stable key. Each `PlannedOccurrence` contains an occurrence identity `(schedule, instant)`, its `CalendarOccurrence`, checked absolute deadline, and `ScheduleDisposition`. Replanning the same occurrence preserves its identity; the absolute instant distinguishes both sides of a daylight-saving overlap.

`ClusterSchedule.new(id, cron, transitions, catch_up, concurrent, deadline_after)` retains the supplied policies. `catch_up` is the canonical `RuntimeMissedPolicy`; `concurrent` is a closed `ConcurrentOccurrencePolicy` constructed with `.allow()`, `.skip()`, or `.defer()`.

`plan_due(after, now, zone, budget, active, memory)` returns a caller-memory-backed `CacheList[PlannedOccurrence]`. It delegates complete bounded-window enumeration and catch-up selection to `Cron.due_runtime` before calculating deadlines. Budget failures propagate rather than silently discarding firings.

| Condition, in order | Disposition |
| --- | --- |
| `now` is later than the checked deadline | `.missed_deadline()` |
| Work is active and concurrent policy is Skip | `.skipped_while_active()` |
| Work is active and concurrent policy is Defer | `.deferred_while_active()` |
| Otherwise | `.dispatch()` |

An occurrence exactly at its deadline remains eligible. `ClusterScheduleError[Zone.Error]` retains either the canonical Cron/calendar failure or the checked `TimeError` from deadline addition. Selected-memory refusal while retaining result rows or identities uses Cron's existing physical-memory error arm; the underlying `MemoryError` is preserved.

The caller persists its cursor and occurrence ledger atomically with submission under its chosen store contract. This planner performs neither operation.

[Standalone source example](../examples/cluster_schedule.mojo) uses a fixed-offset zone, explicit wall-clock readings and a Defer policy. [The consumer source](../tests/cluster/schedule.mojo) covers deadline precedence, Skip/Dispatch decisions and repeated occurrence identity. Both compile/link at `-O1`; neither has been executed. Whole-goal test and example execution remains deferred.
