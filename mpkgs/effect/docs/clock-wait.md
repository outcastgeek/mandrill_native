# Admitted prepared clock waits

`PreparedClock` is an owning deterministic clock selected by R. Its clock state,
timer records and advancement records occupy actual `PreparedMemory` slots.
`HasPreparedClock.wait_clock()` chooses it; `sleep_tick[R,E,on_memory]` builds a
cold `Effect[ClockTick,E,R]` using the same R-selected invocation memory.
`ClockSleep[E].prepare(clock,memory,duration)` supplies the corresponding
unclassified `PendingOperation` for schedules and other internal compositions.

A nonzero wait admits its physical timer and retained clock owner before linking
the timer. Refusal leaves `pending()` unchanged. Zero duration needs no timer
slot. Deadline arithmetic is checked, and overflow preserves the old time and
registration list. Timer records are sorted by deadline; equal deadlines retain
registration order. Cancellation or wait destruction unlinks the timer before
returning or retiring storage. Cancellation after a timer fires also acknowledges
its issued tick.

`advance(memory,duration)` admits an advancement before queueing it. Its cutoff
is relative to the time when that advancement first owns the queue and polls.
Each poll issues the earliest due timer and remains pending until the returned
move-only `ClockTick` retires. The tick owns its advancement acknowledgement and
can outlive the wait's timer slot. Dropping a wait before taking a fired tick
acknowledges it. A later queued advancement starts relative to the preceding
advancement's final time.

The consumer must retain a tick through its continuation until the next native
wait or outcome. For example, a retry must register its next wait before dropping
the previous tick; otherwise a clock advancement could pass the next deadline
before that timer exists. This explicit custody is the current API. A general
unit-returning sleep still needs interpreter clock-progress acknowledgement
integration; the tick API does not silently claim that behavior.

An admitted `ClockWait` also supports native `__await`. The selected advance
publishes the elapsed timer and resumes its waiter outside the clock lock.
The returned tick still holds advancement at that deadline until the
consumer releases it. An enclosing `sleep_tick` Effect can also wake its
driver when the driver has enabled and awaits readiness. Without that
option, the caller polls the driver directly.

## Upstream runtime qualification

The selected Mojo nightly's `std.time.sleep(Float64)` blocks the executing
thread and has no cancellation or R-funded timer registration interface.
The pinned private AsyncRT `_async_wait_timeout` also blocks. Its actual upstream
implementation uses a static TimerHeap, two allocated AsyncValue chains and a
shared atomic owner; it has no fallible R-selected registration/retirement hook.
It is not used as an admitted Effect timer.

This implementation uses upstream `BlockingSpinLock` and `BlockingScopedLock`
for its prepared clock data, and the package's physical reservations for timer
ownership. It introduces no thread, allocator, native scheduler or direct FFI.
It currently advances virtual time through explicit prepared polls. A native
real-time cancellable timer provider is still unqualified. Native observer
integration uses the already qualified linear upstream RaisingTask path; its
compiler/result/error/runtime allocations remain outside R as documented in
[async-run.md](async-run.md).

## Verification

`tests/clock_wait/runtime.mojo` checks held-tick settlement, physical refusal
before registration, zero-duration completion, cancellation before and after
firing, stable equal-deadline order, queued relative advancement, overflow
rollback, and dropped-registration reuse. `tests/clock_wait/consumer.mojo`
checks R-selected `sleep_tick` through a packaged Effect and linear native await,
including cancellation of an elapsed timer and final physical record retirement.

```sh
pixi run --manifest-path mpkgs/effect/pixi.toml package
pixi run --manifest-path mpkgs/effect/pixi.toml mojo run -I dist/mojo mpkgs/effect/tests/clock_wait/runtime.mojo
pixi run --manifest-path mpkgs/effect/pixi.toml mojo run -I dist/mojo mpkgs/effect/tests/clock_wait/consumer.mojo
```

The runtime contract was traced through current Rust
`crates/effect/src/clock.rs` and `crates/effect/src/clock/prepared.rs` at revision
`52fa8be5b85cfe2503bdc3c734b0775d76e68260`.
