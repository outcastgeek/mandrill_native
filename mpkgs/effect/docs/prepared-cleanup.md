# Prepared cleanup storage

`PreparedCleanupPool[E]`, `PreparedCleanupConfig[E]`,
`PreparedCleanupReservation[E]`, `PreparedCleanupAccumulator[A, E]`,
`PreparedExitMapper[E]` and `CleanupReturnWaiter[E]` are exported from `effect`
and `effect.memory`.

Prepare a pool with `PreparedCleanupPool[E].prepare(plan, count,
retained_entries)`. `count` limits simultaneously retained cleanup outcomes.
`retained_entries` limits the ordinary failures following the first cleanup
failure. A nonempty report retains the first failure, up to that many following
failures, and one overflow summary. Mojo uses `retained_entries + 2` physical
typed record cells because its first failure also needs a cell; Rust keeps that
first failure inline. `storage_bytes` accounts for the Mojo representation.

Pair the pool with a separate `PreparedMemory` frame region using
`PreparedCleanupConfig.new(pool, frames)`. Each frame must fit
`PreparedCleanupPool[E].frame_layout()`. `PreparedCleanupReservation[E].control_layout(N)`
describes the per-slot control layout; admission uses two control slots.
The outcome and frame quotas are independent. Exhaustion of either refuses
admission with `MemoryError.NoSlot` before associated application work begins.
An unsuccessful admission returns all partial reservations.

`config.reserve_failures(controls)` returns a consuming reservation.
`reservation.append(destination, reason)` flattens a nested finalization in
primary-then-cleanup order before applying the quota. `into_accumulator(primary)`
keeps one quota across repeated `append_reason` and `append_outcome` calls;
`finish()` publishes its outcome. `config.reserve(primary, controls)` combines
these operations and raises `(MemoryError, original_primary)` on admission
failure. Prepared appends use their preheld cells and do not admit additional
records. The ordinary reservation constructor instead takes one caller-provided
`Reservation[CleanupRecord[E]]`; a checked append without sufficient ordinary
custody returns the unchanged reason.

`pool.reserve_accumulator(frames, primary, controls)` is the corresponding
pool-level admission helper. `accumulator.into_parts()` separates the current
outcome from its optional remaining admission state. A report carries that state
with its cleanup custody; a report-free outcome returns it as the spare.
`PreparedCleanupAccumulator[A, E].rejoin(outcome, spare)` resumes the original
quota and overflow count without new admission. An unsupported outcome with no
prepared state is returned unchanged in the typed refusal tuple. Destructively
splitting cleanup custody retires its resumable policy state.
Constructing an accumulator from an existing finalization keeps its previous
suffix alive until the next append or publication flushes it into the new quota.

Overflow summaries preserve an exact omitted count until unsigned addition
overflows, then retain `UInt.max` with `saturated=True`. Existing summaries merge
their counts and saturation flags. Omitted payloads are destroyed after the
retained report and summary are installed. The frame and outcome backing remain
retained until their final report owner is released, including initialized
records detached with `pop_ready()`. `pop()` transfers the failure payload and
retires that record cell.

`PreparedExitMapper[E].admit(config, controls)` reserves one destination before
source work. Its consuming `map(outcome, mapper)` maps expected errors eagerly
in primary, first cleanup, remaining cleanup order, including errors omitted by
the destination quota. Other failure channels retain their identities.
`cleanup_buffers_per_mapping()` returns one. A destination admission failure
runs no mapper; callers retain the original source outcome until admission
succeeds. The Effect error-mapping integration and source-custody refusal are
described in [Expected error mapping](error-mapping.md).
`map_retained(outcome, mapper)` only maps expected payloads selected by the
destination's retained limit. `map_retained(outcome, retained, mapper)` selects
that callback limit explicitly, independently of destination physical capacity.
Primary and first cleanup callbacks run before omitted suffix payloads retire.

Return notifications use explicitly provisioned finite listener banks.
`prepare_with_return_listeners(plan, count, N, listeners)` and
`storage_bytes_with_return_listeners(...)` include the outcome pool's bank.
Install the frame bank with `frames.prepare_return_listeners(bank)` during
startup, before cloning or admitting from that region. `config.subscribe_returns()`
reserves one listener in each actual pool and rolls back if either subscription
fails. The returned waiter retains both pools.

`waiter.try_reserve_pair()` returns two complete cleanup backings as
`Tuple[PreparedMemory, PreparedMemory]`; failure returns every partial pair.
`__await waiter.wait_pair_available(wake)` uses the caller's `_RunWake` to await
two available entries in both pools, holding no cleanup backing while suspended.
Its `Outcome[NoneType, MemoryError]` preserves typed refusal across the native
coroutine boundary. It refuses when either reusable capacity is below two and
propagates closure.
Availability is an observation: callers still handle a later reservation
refusal. Registration epochs prevent a return between observation and waker
installation from being lost. The origin-bound registration guard detaches both
wakers on scope exit. Native tasks follow the existing linear lifecycle and
must be joined.

`PreparedMemory` and `SlotPool` expose `available()` and `reusable_capacity()`.
The first reports free reusable cells and raises `Closed` after closure; the
second includes reusable cells currently checked out. Permanently retiring a
pool value reduces reusable capacity. Return notification occurs after the last
owner returns the actual cell; dropping an alias alone does not notify.

Run `pixi run --manifest-path mpkgs/effect/pixi.toml test-cleanup-prepared` and
`test-memory-return-listeners` for the packaged feature fixtures.
