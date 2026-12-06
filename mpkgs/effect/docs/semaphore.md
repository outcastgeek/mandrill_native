# Weighted semaphores

The ordinary and prepared APIs share one weighted FIFO engine. The references
are current [semaphore.rs](../../../crates/effect/src/semaphore.rs), its
[regional facade](../../../crates/effect/src/semaphore/regional.rs), and
[prepared_semaphore.rs](../../../crates/effect/src/prepared_semaphore.rs).

`Semaphore.new(memory, capacity, initially_available)` and `full(memory, capacity)`
retain the caller's allocation authority for state and ordinary per-request
waiter admission. `make[R](capacity, initially_available, construction)` is a cold
reusable Effect: every run constructs an independent semaphore using R. The
`available`, `add_permits`, `try_acquire`, `acquire` and `close` methods construct
Effects using the supplied construction storage. Clones share the same permits.
`capacity`, `available_now`, `try_acquire_now` and `close_now` support direct use.

`acquire_scoped` delegates acquisition and release to the existing shared Scope
resource API. It returns an invalidatable `ResourceValue[SemaphorePermit]`.
Scope closure returns permits even while an observer retains the resource view.
The scope and executing environment must share the selected allocation root,
as for other scoped resources.

`PreparedSemaphore` admits one shared state cell in the application's region.
`PositiveWeight` checks that the requested weight is positive. The semaphore also
checks that the weight fits its capacity. `try_clone` retains the existing state
with a fallible owner increment. The low-level constructor selects state memory;
`acquire(count, waiters)` selects waiter memory explicitly. Alternatively,
`prepare(memory, capacity, initially_available, waiters)` provisions both regions
in one nested plan funded by memory; `acquire(count)` uses that inventory.
`storage_bytes` reports payload demand, while `preparation_bytes` includes the
complete nested-plan metadata and padding.

An immediate grant needs no waiter slot. Otherwise acquisition admits a waiter record before inserting it into the FIFO. The head must fit before a later request can proceed. Interruption or abandonment removes the queued record without consuming permits. Closing rejects pending and new acquisitions. Existing permits remain valid and refund their weight once on release or destruction.

`acquire_permit` selects the semaphore and its waiter region through
`HasSemaphore` on R. Physical refusal and interruption carry their runtime
reasons until the caller's failure policy classifies them. Domain errors such
as a closed semaphore remain `SemaphoreError` values. `PreparedSemaphoreError`
uses the same representation, distinguishing physical refusal by its retained
`MemoryError`. `SemaphorePermit` and `PreparedSemaphorePermit` share the same
move-only implementation.

The semaphore uses `std.utils.lock.BlockingSpinLock`; guards retain the actual
cell owner through unlock. Each waiter stores its existing driver readiness or
native coroutine registration. Grant eligibility, permit return, cancellation
and closure wake queued waiters through stock AsyncRT without selecting an
executor or polling interval. `__await acquisition` waits for a raw permit or
closed error. Consuming `acquisition.with_context()` adapts that same admitted
waiter to the Effect driver's interruption/refusal channels.

FIFO positions are the owned stable waiter records themselves. They require no
monotonically increasing integer waiter IDs, so ID exhaustion cannot occur.

`SemaphoreMemory.prepare(instances, backing, capacity, waiters, recipes)`
provisions a typed instance region and independent waiter inventory per instance.
`new_with_memory(initially_available, inventory)` checks out a fresh instance.
Every acquisition and permit retains that actual instance lease, preventing
reuse until all its work retires. A new checkout resets initial permits and
closure state. The planner reports the instance region and per-instance nested
queue backing; the containing application plan is separate. Partial preparation
and refused instance checkout reclaim accepted owners normally.

```sh
pixi run --manifest-path mpkgs/effect/pixi.toml test-semaphore
pixi run --manifest-path mpkgs/effect/pixi.toml test-semaphore-worker
pixi run --manifest-path mpkgs/effect/pixi.toml test-semaphore-effect
pixi run --manifest-path mpkgs/effect/pixi.toml test-semaphore-native
pixi run --manifest-path mpkgs/effect/pixi.toml test-semaphore-ordinary
```

## Exclusive gate

`PreparedGate` uses the same semaphore with a single permit. Supply the gate state region and its waiter region during preparation. `enter` returns an admitted pending operation, and its successful permit ends exclusive ownership on release or destruction. Clones share the gate and the selected waiter region. `storage_bytes` checks payload size arithmetic before preparation. [Rust prepared gate](../../../crates/effect/src/prepared_gate.rs)

`PreparedGate.prepare(memory, waiters)` provisions the complete inventory from R;
`preparation_bytes` reports that physical layout. Its admitted entry supports the
same native await and Effect adapters as the semaphore.

```sh
pixi run --manifest-path mpkgs/effect/pixi.toml test-gate
```
