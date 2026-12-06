# Synchronized references

The storage API is in
[synchronized_ref.mojo](../effect/concurrent/synchronized_ref.mojo); cold Effect
adapters are in
[synchronized_effect.mojo](../effect/concurrent/synchronized_effect.mojo).
Public imports are available from `effect` and `effect.concurrent`, including
`SynchronizedRef`, `PreparedSynchronizedRef`, `SynchronizedRefMemory`, the
capability traits and builders. Those facades export the snapshot type as
`SynchronizedSnapshot`; the defining module retains its `Snapshot` name.
The behavior reference is the current Rust
[synchronized_ref.rs](../../../crates/effect/src/synchronized_ref.rs) and
[prepared_synchronized_ref.rs](../../../crates/effect/src/prepared_synchronized_ref.rs).
This guide describes the Mojo source contract; it does not establish runtime
qualification or completion of the package requirements.

`SynchronizedRef[T]` stores an immutable current version and serializes writers
with an admitted semaphore permit. `read_now()` briefly locks publication
metadata and returns a checked `Snapshot[T]`; it does not wait for an effectful
writer to finish. A snapshot retains its actual version cell. Replacement does
not change an escaped snapshot, and its storage cannot be reused until its last
owner retires. `try_clone()` on a reference or snapshot can refuse checked
ownership retention. Neither operation copies T.

`Snapshot.with_now(inspect)` borrows T for an inspection returning owning B.
It does not expose mutable T or permit a result borrowing that callback input.
T can be move-only; storage owned by T, such as a `SlotLease`, remains part of
that version's ownership. Capture-bearing Effect operations additionally require
owned-capture evidence for their retained types.

## Callback lock contracts

[`AtomicRef`](../effect/concurrent/reference.mojo) borrows the installed value
under its value gate for `with_now`, `modify_now`, `try_modify_now` and
`modify_in_place_now`. Callbacks are synchronous and must not reenter that same
reference. No payload copy is required. Replacement destruction occurs after
releasing the gate. This follows the current Rust
[AtomicRef contract](../../../crates/effect/src/reference.rs); substituting a
copied snapshot would change its atomic operation and ownership contract.

A `SynchronizedRef` snapshot is a different operation. Its retained immutable
version permits `Snapshot.with_now` to invoke the callback after publication
metadata has been unlocked. That callback can read another snapshot from the
same reference without copying T.

[`SharedExit.visit`](../effect/concurrent/deferred.mojo) borrows the original
canonical outcome, including move-only A and E. Its inspection gate serializes
payload access independently of Deferred publication/observer metadata. Within
inspection, metadata operations such as `try_share`, `SharedExit.try_clone`,
and an owned-take attempt are supported; owned take refuses with
`DeferredError.Shared` while an observer exists. Recursive inspection of that
same payload must not be attempted. The current Rust
[SharedExit.with](../../../crates/effect/src/fiber.rs) likewise borrows the
original exit under an outcome gate, without requiring Clone or Sync.

The source consumer
[lock_contract.mojo](../tests/concurrent/lock_contract.mojo) covers owned
AtomicRef values, both shared outcome arms, supported metadata reentry and the
snapshot alternative. It contains no deliberate same-value recursive lock
attempt. These are source contracts and compile consumers, not runtime
qualification results.

## Memory and admission

Prepare `SynchronizedRefMemory[T].prepare(memory, instances, versions, waiters)`
from the application's selected `PreparedMemory`. It creates physically backed
instance/version partitions and semaphore controls from that authority.
`storage_bytes(instances, versions, waiters, alignment=64)` reports the
preparation layout request; the supplying memory's cell geometry determines its
occupied charge.
[`synchronized_ref_demand[T](versions, waiters, alignment=64)`](../effect/concurrent/synchronized_ref_contract.mojo)
returns `PreparedSynchronizedRefDemand` for one instance: `region_bytes`,
`diagnostics_per_update = 2`, and `cleanup_buffers_per_update = 1`. The latter
counts describe the native update contract; they do not create diagnostic pools
or include their E-dependent byte demand. Payload pointees and application callback allocations require
their own backing. No allocator or executor is selected by this API.

`instances` bounds live reference states. `versions` is a shared pool across
those instances: budget for installed values, distinct retained old versions,
and each admitted replacement candidate, including queued writers. Cloning an
existing snapshot retains its version rather than allocating another version
cell. `waiters` selects each instance's bounded semaphore waiter storage.
Holding snapshots or queued candidates can therefore make a later write refuse
before its callback.

`memory.reserve()` admits an instance, initial version and writer gate before
`reservation.initialize(initial)` consumes and publishes T. The cold
`make_synchronized_ref` adapter performs that reservation before calling its
initializer through R. A failing initializer releases the uninitialized
reservation and preserves its expected E. `SynchronizedRef[T].prepare(storage,
initial)` is the direct owned-input convenience: failure returns a
`SynchronizedRefRefusal[T]` containing `reason` and the original `initial`.

`reference.begin_write()` retains the reference, reserves a replacement version,
and admits the semaphore acquisition before returning a pending
`SynchronizedRefAcquire[T]`. Polling that operation yields a
`SynchronizedRefWrite[T]` only after acquiring the writer permit. Its `snapshot()`
then observes the current value under that permit. A refusal skips user update
work and releases partial admission.

## Effectful writes and cancellation

Implement `HasSynchronizedRef` on R with associated `Value` and
`synchronized_ref()`; implement `HasSynchronizedRefMemory` for factory operations
with `synchronized_ref_memory()`. Both inherit `HasMemory`, whose `memory()`
supplies normal invocation storage. Construction storage is supplied separately
to each builder.

The builders are:

- `make_synchronized_ref[R, E, initial, on_error, on_memory](construction)`;
  `initial(mut R)` returns `Outcome[R.Value, E]`.
- `read_synchronized_ref[R, E, on_memory](construction)` returns an
  `Effect[Snapshot[R.Value], E, R]`.
- `modify_synchronized_ref[R, B, E, update, on_error, on_memory](construction)`
  returns `Effect[B, E, R]`. Its callback consumes a `Snapshot[R.Value]`, receives
  `mut R`, and returns `Effect[Tuple[B, R.Value], E, R]`.

These are cold descriptions. The writer callback runs after replacement,
permit, current-snapshot and an R-backed `CleanupRecord[E]` admission. The
returned child runs through the canonical graph cursor in the same R; its suspension does not hold the brief
publication lock. The writer permit stays held while the child is pending,
including its cleanup and accepted-worker settlement. Readers continue to
retain the installed version during that interval.

Only successful child settlement followed by the interruption check commits
its replacement. Expected E, interruption, or driver loss before commit leaves
the installed version unchanged. Cancellation requests child interruption and
continues child settlement before releasing the transaction. Driver loss uses
the child cursor's settlement path before retiring it. These guarantees depend
on the child operation honoring the existing pending-operation settlement
contract; this wrapper does not independently stop provider work.

At the storage level, `write.commit(replacement)` consumes its one candidate,
swaps the current version and returns the previous snapshot while retaining the
writer permit. A second commit refuses with `ConstructionUnbound`. Consume
`write.release()` or `write.abort()` to check permit release. Dropping an
uncommitted transaction releases its candidate and permit without publication.
The Effect adapter checks release after child settlement and aggregates a
release failure as finalization failure. Publication precedes that release, so
a release failure can accompany an installed replacement. Rollback applies
before publication.

`on_error` maps `SynchronizedRefError` into the application's E;
`on_memory` maps `MemoryError`. Child expected E is preserved. Interruption and
driver loss travel through the normal structured failure reason and exhaustive
run policy. Error types need not be copyable.

## Using the API

For direct prepared storage, reserve before constructing an expensive initial
value:

```mojo
from effect import SynchronizedRefMemory

# authority is application-selected PreparedMemory with suitable geometry.
var storage = SynchronizedRefMemory[Int].prepare(authority, 1, 3, 2)
var admitted = storage.reserve()
var reference = admitted^.initialize(10)
var snapshot = reference.read_now()
var same_version = snapshot.try_clone()
```

Within an application defining the R capabilities and the callback signatures
above, ordinary composition and execution with prepared `RunFrames` use the
same cold Effect value:

```mojo
from effect import modify_synchronized_ref

var increment = modify_synchronized_ref[
    Env, Int, Int, update, on_reference, on_memory
](construction)
# update(snapshot, env) returns Effect[Tuple[Int, Int], Int, Env].
# For synchronous observation, choose one:
# var result = increment.run(env, Errors())
# var result = increment.run_with_frames(env, frames, Errors())
```

The complete application example
[synchronized_inventory.mojo](../examples/synchronized_inventory.mojo) constructs
R-backed storage, retains an old inventory snapshot, and composes a pending
approval into a typed inventory write. Its expected out-of-stock error leaves
the installed inventory intact.

The source consumer [synchronized_updates.mojo](../tests/reference/synchronized_updates.mojo)
defines these callbacks and R, and spells out a pending writer, concurrent
reader, queued writer, expected failure and interruption settlement.
[synchronized_storage.mojo](../tests/reference/synchronized_storage.mojo)
contains the move-only storage and capacity scenarios. These links describe
consumer code; no execution result is asserted here.

Mojo currently names both storage forms `SynchronizedRef[T]`:
`PreparedSynchronizedRef[T]` is an alias. Rust exposes separate ordinary and
prepared types, snapshot types and preparation entry points. The Mojo adapters
use named builders and the canonical Effect driver; names and representation
alone do not establish behavioral equivalence. The existing synchronous
[`AtomicRef`](../effect/concurrent/reference.mojo) callbacks execute under their
value lock and are a separate API from these awaited serialized writes.


## Native async updates and package tasks

[`modify_synchronized_ref_native`](../effect/concurrent/synchronized_native.mojo)
uses the same transaction around a native `FutureFactory`. Its parameter list
is `[R, B, E, C, factory, on_error, on_memory]`, with `C.Environment == R` and
`C.Value == Outcome[Tuple[B, R.Value], E]`. The callback
`factory(var snapshot: Snapshot[R.Value], mut environment: R) -> C` receives the
admitted snapshot and returns the retained factory; the canonical `try_future`
adapter subsequently admits native controls before invoking `C.make`. The
writer stays held until native join/settlement, and expected E is preserved.

[The native source consumer](../tests/reference/synchronized_native.mojo) defines
a snapshot-owning factory whose coroutine suspends and checks its cancellation
capability. It constructs the recipe; it does not execute it. The wrapper
inherits the native coroutine and runtime allocation boundary documented in
[async-run.md](async-run.md).

From the repository root, the targeted build task is:

```sh
pixi run --manifest-path mpkgs/effect/pixi.toml build-synchronized-reference
```

It builds the packaged storage fixture, pending-update fixture and inventory
example. Individual task names are `build-synchronized-storage`,
`build-synchronized-updates` and `build-example-synchronized-inventory`.
`test-synchronized-reference` runs the storage and pending-update fixtures when
execution is requested. Task definitions are in [pixi.toml](../pixi.toml).
These commands are usage instructions, not reported runtime results.
