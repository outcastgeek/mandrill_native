# Latch

`Latch` is a persistent one-way signal. `Latch.new(memory)` admits its flag
from explicit application memory. `try_clone()` retains the same signal.
`Latch.make[E,R,on_memory](construction)` describes creating a fresh signal
from the running R on every execution. Its `open[E,R,on_memory](construction)`
and `await_open[E,R,on_memory](construction)` methods build reusable cold
Effects capturing that signal. The ordinary wait admits its listener from the
executing R's memory. It has no separate fixed listener-count policy, and
physical refusal remains typed. Opening returns `True` once, broadcasts to
current waiters, and remains visible to future waits. Cancellation or dropping
a waiter leaves the signal unchanged. Ordinary `Latch` has no reset method.

```mojo
# Environment supplies HasMemory; on_memory maps construction refusal into E.
var created = Latch.make[E, Environment, on_memory](recipes)
var signal = Latch.new(environment.memory())
var opening = signal.open[E, Environment, on_memory](recipes)
var waiting = signal.await_open[E, Environment, on_memory](recipes)
```

The complete ordinary consumer, including its environment and exhaustive
failure policy, is in [effect_wait.mojo](../tests/latch/effect_wait.mojo).

## Prepared admission

`PreparedLatch.prepare(memory, capacity)` allocates all flag and listener
storage before waiting. It reuses `MemoryPlan` to partition one actual R-funded
byte allocation, with no additional native backing allocation. Capacity may
be zero. `storage_bytes(capacity, alignment)` checks the complete nested-plan
layout, including root, region metadata and padding. It reports the requested
backing size; the supplying region's physical cell geometry determines the
actual charge reported by that region.

`wait()` reserves a listener from this inventory and returns
`PreparedLatchWait`. The wait's `poll()` observes readiness without an Effect
cancellation context. `with_context[E]()` transfers the same registration into
a typed context-aware wait; `poll(context)` and native `__await` reuse the
existing Deferred notification path. There is no second registration or
executor. Listener exhaustion refuses before exposing a wait. `open_now()`
returns whether this was the first opening.

The existing `PreparedLatch(memory)` constructor remains the lower-level
state-only form, with explicit listener memory passed to
`wait[Failure,on_cancel,on_driver_loss](listeners)`. Its `open()` spelling
continues to perform the same immediate operation as `open_now()`.

`PreparedLatch` owns one admitted state cell. `try_clone` retains that cell with a checked owner count. `open` publishes readiness and returns `True` only for the first opener in the current cycle. `reset` requires exclusive ownership and returns `MemoryError.Busy` while any cloned handle or waiter retains the state. A refused reset preserves the opened flag, and a successful reset reuses the same state cell. [Rust prepared latch](../../../crates/effect/src/latch.rs#L108)

Each wait reserves a listener slot before registration. Cancelling a wait releases its listener slot. A retained wait continues to own the flag until the wait itself retires. Opening stays observable for every admitted listener and for a later listener in the same cycle.

A prepared listener can suspend with `__await`. Opening resumes all registered
listeners through the shared Deferred notification path. A listener's
`cancellation()` handle wakes only that listener with its typed cancellation
outcome. The native coroutine uses the runtime's usual frame ownership.

`LatchWait` and `PreparedLatchWait` retain the flag after settlement until the
wait object retires, so reset cannot invalidate an escaped observer.

`open_latch` and `await_latch` select the latch through `HasLatch` on R.
Physical output admission precedes opening. Listener exhaustion and
interruption pass through the interpreter's typed failure channels before the
application policy converts them into E. Opening also wakes a parked
`await_latch` driver when the run has enabled readiness notifications.

```sh
pixi run --manifest-path mpkgs/effect/pixi.toml test-latch
pixi run --manifest-path mpkgs/effect/pixi.toml test-latch-effect
```
