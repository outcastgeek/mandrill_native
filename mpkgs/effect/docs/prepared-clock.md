# Prepared virtual clock

`effect.time.prepared_clock.PreparedTestClock` retains its timer and advancement
regions at startup. Construct a positive `PreparedClockCapacity(timers,
advances)` and call `PreparedTestClock.prepare(plan, initial, capacity)` with the
application's `MemoryPlan`. Preparation partitions the existing plan; it never
allocates another backing block. Seal the plan after preparing the application's
other regions.

`capacity.storage_bytes()` derives the three physical partition charges: one
shared clock-state record, timer records and advancement records. The enclosing
plan supplies its root metadata and any initial alignment padding. Mojo uses
intrusive ordered queues in those records, so no separate deadline/advancement
index allocation is needed. Invalid capacities and arithmetic/layout overflow
fail before partitioning begins. A later preparation failure follows the
existing `MemoryPlan` partition semantics: already carved partition charges are
not rolled back into the plan's unassigned bytes.

`clock.sleep(duration)` and `clock.advance(duration)` always use the retained
regions. They accept no replacement memory. Exhausting a timer or advancement
region returns `ClockWaitError.Memory`, even if another region has free space.
Clones retain those same regions and clock state.

A nonzero sleep registers immediately. Equal deadlines fire in registration
order. Dropping or cancelling a wait unlinks its registration. Zero-duration
waits register nothing and need no timer slot. An elapsed wait retains its timer
slot until the waiter consumes or drops it.

Advance operations queue in admission order. Each computes its cutoff relative
to virtual time when it becomes active and is first polled. `advance.poll()`
returns false until its issued tick is acknowledged; `__await advance` drives
that same state machine cooperatively using the existing upstream execution
queue. This await path uses scheduled polling rather than a new advancement
waker or scheduler.

The successful wait returns a move-only `ClockTick`. Retain it through the
clock-driven continuation's next suspension or terminal outcome, then drop it.
Dropping the advancement withdraws it from the queue, but a held tick still owns
its physical advancement slot. That slot becomes reusable only after the tick
is dropped. Dropping an elapsed unconsumed wait acknowledges its tick too.

To compose a cold wait through Effect, implement `HasPreparedTestClock` on R:
`prepared_clock(ref self) -> ref[self] PreparedTestClock`. Call
`prepared_sleep_tick[R,E,on_memory](duration, construction)`. Recipe construction
does not register a timer. Execution obtains the prepared clock from the actual
R, admits its timer in that clock's retained region, and returns an owning tick.
R's ordinary `memory()` continues to supply graph/run records; unused run storage
cannot satisfy prepared timer overflow.

The lower-level `PreparedClock` API remains available for callers selecting
per-operation storage explicitly. The retained prepared facade corresponds to
Rust's `PreparedClockCapacity` / `PreparedTestClock` roles. Raw fields and the
constructor's `unsafe_*` arguments carry the existing explicit unsafe custody
obligations; they do not validate arbitrary fabricated owner/clock pairings.

Source fixtures are `tests/clock_wait/prepared_capacity.mojo`,
`tests/clock_wait/runtime.mojo` and `tests/clock_wait/consumer.mojo`. The new
fixture has not been compiled or executed in this workstream. Runtime progress,
cross-thread wake races and whole-program allocation routing remain separate
qualification work; upstream coroutine frame/queue allocations retain their
documented runtime boundary.
