# Prepared scoped resource pools

`effect.pool.Pool[T,E]` owns reusable prepared values in an existing
`SlotPool[T]`. Its public `Effect` adapters acquire a scoped invalidatable lease,
release it, and shut the pool down. They obtain controls from R and introduce no
second allocator or executor. FIFO waiter and idle links live in already charged controls.

`Pool.prepare` initializes values eagerly with a factory raising `MemoryError`
and uses T's nonraising destructor. The `make` adapter instead owns a lifecycle
environment and reusable create/validate/dispose Effects. It installs pool
shutdown in a scope supporting suspending releases before publishing the pool.
Creation begins at acquisition; idle reuse runs validation, and invalid values
are disposed before replacement. Arbitrary factory and payload
pointee allocations are not bounded by the size of their handles.

```mojo
var resources = plan.partition(Partition[Resources](4, slot_bytes=128))
var pool = Pool[Connection, AppError].prepare(resources^, controls, initialize)
var recipe = effect.pool.acquire[Connection, App, memory_error](pool, recipes)
```

R implements `HasPoolScope`, combining the existing memory and scope service
roles. Its associated `E` is the exact domain error of both `Pool[T,R.E]` and
`Effect[PoolLease[T,R.E],R.E,R]`. `memory()` selects execution/control storage;
`scope()` selects the unique `ScopeOwner[R.E]` owning the acquired claim.
Preparing and constructing a recipe do not acquire a runtime lease.

# Physical admission and scoped ownership

Pool preparation admits its shared pool-control record before calling the value
factory. The typed resource region is then consumed into the existing prepared
slot inventory. A refused control reservation invokes no factory. Every owned
control and resource cell retains its original root allocation.

At execution, scope admission reserves a release record, registration record,
cleanup-failure record and resource-view cell. Only then does the pool admit its
lease-control cell, retain the pool owner, and retain both the scoped and
published lease aliases. The resource checkout happens after those steps. Every
partial refusal returns its reservations and owners before delivery.

A successful checkout leaves five persistent execution records: four scope
records and one lease-control record. Aliases retain that lease-control record;
they do not allocate more records. The graph also temporarily admits its own
output and execution controls. Sharing can refuse even while cells remain free,
because actual owner counts have a separate checked limit.

`PoolLease.try_clone()` retains the same claim. `with_value(inspect)` borrows its
T with a counted read pin and returns `None` after the claim begins ending.
The callback runs outside the metadata lock, can inspect the same lease again,
and cannot borrow its argument into its result. Reentrant release invalidates
all aliases immediately and returns `PoolEndStatus.Pending`; the last read pin
owns the deferred physical return. No public mutable T reference is published.

Explicit release, normal scope close and scope abandonment invalidate every
alias before returning the physical cell. The scoped owner wrapper also ends
the claim during abandonment, so an external alias cannot keep an abandoned
scope's resource checked out. Remaining aliases stay valid as ended views.
A returned resource is reusable until the pool closes. The lazy pool retains
its physical entry owner while idle. Closing the underlying plan therefore
cannot destroy an idle T behind the facade; configured disposal owns its later
retirement. `Pool.active()` counts live checkouts, while memory usage also
counts retained idle entry storage.

# Release and shutdown settlement

The free `release[T,E,R,on_memory]` function returns a protected lazy Effect.
Its `ReleaseOperation` observes the canonical return. If another driver is
already disposing that value, polling stays pending until destruction and the
physical return finish. Direct synchronous release returns an explicit Pending
status while a callback or another return owns settlement; it never reports
Clean before the physical return. Synchronous scope cleanup reports a defect
if settlement is still pending, while the retained read pin continues to own
the deferred return. Destructors and inspection callbacks run outside metadata
gates.

`shutdown[T,E,R,on_memory]` returns a protected pending Effect. First execution
closes physical admission and destroys idle prepared values outside the slot
gate. Existing leases retain their live values. Their final return destroys T
rather than making it reusable. Shutdown settles after idle destruction and all
active physical checkouts finish. Multiple observers share that canonical
lifecycle; polling an observer never invents another queue or resource owner.

The recipes use the graph's `uninterruptible` role. An ordinary run cancelled
before starting stays cold. Cancellation after shutdown starts is published to
the parent only after required settlement, with the caller's ambient mask depth
restored between polls. An abandoned shutdown observer leaves admission closed;
existing resource and scoped claim owners continue to own their return.

`pool.begin_shutdown`, `lease.release`, `shutdown_operation` and
`release_operation` expose the corresponding direct ownership operations.
Direct operations do not themselves classify a `FailureReason` into E.
The checked adapters advertise zero cleanup-reason demand using
`BoundedFailureReason[E,0]`: their own source callbacks can only refuse physical
admission or report runtime interruption/defect. This does not erase failures
from subsequent user operations or the scope's eventual finalization report.

`Pool.prepare` is an owned preparation operation whose caller selects shutdown
ownership explicitly. `make` registers owning shutdown in the selected R scope.
Both paths register resource claims in that scope before publication; lazy
claims register a pending finalizer before invoking lifecycle callbacks.

# Current Rust contract map

Reference revision: `52fa8be5b85cfe2503bdc3c734b0775d76e68260`.
The following is implementation evidence and remaining work, not a change to the
user's requirements.

| Rust source | Contract | Mojo evidence and current limit |
| --- | --- | --- |
| `crates/effect/src/pool.rs:1739` `Pool.make` | Lazy create/validate/dispose, owning scope, clock and task capabilities | `make` retains owned lifecycle R, create/validate/dispose recipes, pending typed cursors and owning-scope shutdown. `managed.make` additionally retains clock/task services and admits independent lifecycle environments. TTL eviction is covered; actual Pool background population orchestration remains pending. `Pool.prepare` is the eager path. |
| `pool.rs:1775`, `pool.rs:1988` prepared demand/construction | Independently funded resources, waiters, lease controls, population and cleanup storage | MemoryPlan resource/control regions and R-selected scope/lease controls implemented; FIFO waiter links and diagnostic/recovery custody are admitted in existing lease controls; native population inventories remain pending integration. |
| `pool.rs:2957` `Pool.acquire` | Admit cleanup and lease ownership before transfer; register scoped release | Prepared physical transfer, rollback, refusal, scope invalidation and abandonment covered. Lazy creation/validation and complete validation-plus-disposal errors are covered by `lifecycle.mojo`; FIFO queued acquisition, queued cancellation and abandoned accepted creation/disposal recovery are covered; native population remains pending integration. |
| `pool.rs:1451`, `pool.rs:1475` lease clone/borrow | Checked shared claim; ended views cannot access T | `try_clone` and `with_value` covered, including owner exhaustion before publication. User callback panic-to-defect conversion is not supplied by this prepared slice. |
| `pool.rs:1619` lease release | Protected canonical return and observer settlement | Protected release Effect, invalidation before disposal, pending observer and exact-once physical return covered. Disposal Effects and retained expected/cleanup failures are covered by the lazy path; scope loss during pending disposal retains the cursor, value and eventual expected failure for canonical shutdown recovery. |
| `pool.rs:1632` lease discard | Remove resource from reuse and dispose it | Protected discard invalidates aliases and disposes a lazy resource before replacement. Eager discard permanently removes that prepared value because no create recipe is retained. |
| `pool.rs:3624`, `pool.rs:3751` shutdown | Close admission; dispose idle; wait for resources/population and preserve outcome | Prepared idle disposal, active lease lifetime, canonical settlement and protection covered. Pending disposal and disposal-failure reports are covered. Accepted cooperative creation/disposal recovery is covered. Native population settlement remains pending integration. |
| `pool.rs:3061`, `pool.rs:3102`, `pool.rs:3476` | Resize, idle inspection and population target | Positive capacity changes within the prepared ceiling and R-backed idle snapshots are covered. Native population target remains pending integration. |
| `crates/effect/tests/protection.rs:101` | A pre-cancelled run cannot start protected work | Pre-cancelled shutdown stays open; accepted shutdown settles before interruption is delivered. |

Physical checkout reuses `SlotPool`; lazy idle and waiter selection follow
intrusive FIFO links in the existing charged records. Idle TTL is implemented by the managed lifecycle. Actual Pool native
population orchestration remains outstanding separately from the ownership lifecycle.

# Compiled consumer checks

Build the Effect package with the package-scoped pinned compiler, then run each
consumer against `dist/mojo`, adding `mpkgs/effect/tests/pool` only for shared test
definitions. For example:

```sh
pixi run --manifest-path mpkgs/effect/pixi.toml package
pixi run --manifest-path mpkgs/effect/pixi.toml mojo run -I dist/mojo -I mpkgs/effect/tests/pool mpkgs/effect/tests/pool/prepared.mojo
```

The other consumer files are `preflight.mojo`, `shutdown.mojo`,
`concurrent_return.mojo`, `masking.mojo` and `lifecycle.mojo`. They cover occupied-cell refusal and
retry, scope cleanup admission, real owner-limit refusal, cancellation and
abandonment, live values during shutdown, and delayed parent interruption.
The concurrent-return case blocks a real T destructor on an actual Mojo AsyncRT
worker, observes release/shutdown pending, then joins all linear upstream tasks
before checking zero active storage and exactly one destructor.

`fail/error_mismatch.mojo` must fail compilation at its marked acquire call.
Whole-program allocation interception and runtime stacks/bookkeeping remain
separate open qualification work; these fixtures do not claim that coverage.


# Owned lazy lifecycle

`effect.pool.resource.make` takes a preparing resource region, control storage,
an owned lifecycle environment, a reusable create Effect, and owned validation
and disposal recipe factories. The lifecycle environment supplies its own R
memory; it is retained in a checked shared slot. Pool operations borrow the
caller's ordinary scope/memory environment. The pool serializes lifecycle recipe
polls without holding its metadata lock across user callbacks. Each pending
cursor retains its recipe and the same owned environment between polls.

The resource region must fit the private optional-value/cleanup entry, rather
than only T. Control admission includes the owned environment, recipe owner,
lifecycle cursor, pool record, a fixed R-backed idle-owner table, an independent
native-finish diagnostic, and two disposal/recovery-diagnostic reservations per
resource. Scope registration and lease-control admission precede all business
creation or validation. The owning scope must use
`ScopeOwner[E](suspending_releases=True)` and be driven with `poll_close` when
cleanup suspends.

A newly created value is published directly; an existing idle value is
validated before publication. False validation disposes it and creates a
replacement. Validation failure disposes the rejected value and preserves any
disposal failure as a cleanup alongside the original failure. Disposal is masked
while accepted cleanup settles. Closing the owning scope drains idle disposal
and waits for active claims to return.

`set_capacity` changes a positive resource bound up to the prepared ceiling.
It changes neither the slab nor existing live values; excess returned resources
are disposed instead of being reused. A refused change preserves the prior
bound. `Pool.capacity()` observes the configured bound and `Pool.size()` counts
populated resources, including values whose disposal is pending.

`tests/pool/lifecycle.mojo` is included in the existing grouped pool runner. It
checks cold creation, real pending create/dispose polls, validation/replacement,
primary17 with cleanup19, scope-owned shutdown, and capacity refusal rollback.
It also checks FIFO acquisition and idle return ordering, queued cancellation,
cancellable creation with raw terminal-value custody, discard/recreation, abandoned accepted create
and disposal recovery, and preserved expected disposal errors after scope loss.
Background population orchestration and complete prepared companion sizing
remain open; this checkpoint does not claim full Rust Pool parity.

`effect.pool.inspection.PreparedPoolSnapshot[T,E]` admits an R-backed buffer of
physical idle-entry owners. `exists_idle_prepared` creates a reusable inspection
Effect. Snapshot capacity is checked before invoking any predicate; partial
owner-refusal rollback and final snapshot clearing run outside metadata gates.
Predicates inspect the retained original values outside those gates. Concurrent
use of the same snapshot returns Busy; independent snapshots have independent
storage. Inspection owners temporarily exclude resource checkout and make
shutdown wait for their return. The lifecycle fixture proves undersized
snapshot refusal with zero predicate calls, successful reuse and no active
physical owners afterward.

`pool/native.mojo` supplies the existing MAX owned-fiber launch adapter with an
owned internal scope and independently owned ChildR. Its focused launcher
fixture passes, but this is not yet integrated population/TTL parity evidence
for `Pool.make`.


`with_checked_value` is the typed-defect counterpart of `with_value`: ended
leases raise the library's `PoolLeaseEnded` defect, and a raising inspection
callback releases its read pin before forwarding its original Defect. The
existing optional inspection remains available. Closed-pool Effect operations
use the `PoolClosed` library defect; direct physical operations retain their
typed `MemoryError.Closed` refusal. Prepared capacity changes report
`MemoryError.CapacityExceeded` and leave the prior bound unchanged.

`PoolCapacity.bounded` validates a positive logical limit; `unbounded` represents
an ordinary logical policy. Prepared pools reject unbounded changes and changes
above their actual physical ceiling. Ordinary managed pools support bounded and unbounded logical capacity policies.
They obtain actual entries from the selected R resource arena; physical exhaustion
still refuses, and closing one pool does not close an arena shared by other pools.


# Managed lifecycle and disposal admission

`effect.pool.managed.make` retains the selected clock/task services and an
explicit factory for independently owned business environments. Its ordinary
overload is reusable: each execution installs a fresh pool in the selected
scope. The selected resource and service regions must share the application's
physical allocation. `tests/pool/managed.mojo` covers repeated construction,
independent pools sharing a resource arena, zero-TTL eviction and shrink/reselect.

Normal creation, validation and disposal execute inline through their typed
Effect cursors. They do not submit native tasks. Creation remains cancellable;
a producer's actual terminal T is retained for configured disposal when
publication loses to cancellation or shutdown. Disposal alone uses a separate
protected cleanup context. Before creation begins, the entry admits its opaque
disposal frame, independently owned business environment, terminal carrier and
evaluator storage. Pending disposal retains that frame and T until settlement.

The native population helper has separate focused evidence in
`tests/pool/native_population.mojo`: whole-prefix admission and refund before
any factory, queued execution through fewer native lanes than jobs, and worker
publication/disposition before native completion. This helper evidence does not
yet establish the missing public `Pool.ensure_size` integration or complete
`PreparedPoolStorage` budgets.
