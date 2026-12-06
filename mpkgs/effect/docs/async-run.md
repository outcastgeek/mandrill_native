# Admitted async runs

`start_effect(policy, recipe^, environment^)` infers the recipe's A/E/R and
returns a typed `Outcome` containing a driver and one observer. The policy
implements `FailurePolicy`, with associated E and nonraising `refusal`,
`interruption`, `provider_failure`, `defect`, and `finalization` methods.
It transfers into the stable operation so its instance state remains available
for cancellation and driver-loss classification. Before a driver exists,
`start_effect` uses the recipe's `on_memory` mapper for both a retained
construction refusal and a physical startup refusal. Both reach the same E
used by synchronous evaluation, before the recipe's factory runs.
An async caller returns this E from its own `Outcome` when admission fails.
After successful admission it can put `drive_run` in a native task and await
the observer. The packaged admission case checks the same E from synchronous
execution and from a native task whose Effect startup is refused.

The environment selects storage through `HasMemory.memory`. Admission reserves
three physical records before business work: operation plus owned environment, policy
and graph cursor, completion, and stable run context. The run retains the
allocation root selected at admission. If R selects a different backing
allocation before the first poll, the graph publishes typed `InvalidLayout`
before entering business work. A pending graph leaf also
reserves its concrete operation and terminal output before invoking its factory.
The graph retains these records across pending polls. Slot size must accommodate
the concrete types, including their owned environment; insufficient capacity or
layout is a typed refusal.

The host owns `RunDriver` and must poll it through settlement. A poll returning
false means accepted work or cleanup remains pending; true means one terminal
outcome was published. Repeated settled polls do not republish. A pre-existing
cancellation request skips the factory. After an unmasked operation starts,
`request_cancel` forwards to its `request_interrupt` hook before the next
driver poll. A request received while masked stays pending; the first
unmasked driver poll forwards the hook once. MAX uses that hook to signal running workers. Protected graph
regions defer interruption until the mask exits. The driver still polls
through cleanup before publishing an outcome. Synchronous callbacks cannot
be preempted during a poll.

`RunDriver` retains the pending frame throughout a wake or cancellation.
External cancellation handles and readiness sources share the notification
record. They can request cancellation or wake the driver, while the driver
alone polls and retires the operation before publishing completion.

`RunObserver.poll` transfers an optional terminal outcome exactly once.
`__await observer` suspends a native Mojo coroutine and transfers the same
optional outcome when the driver publishes. Publication and waiter registration
share the upstream `BlockingSpinLock`, and resumption happens outside that lock. Publication
before registration resumes the registering coroutine immediately. An already
consumed observation returns no outcome. The driver returns its operation
and context records before publishing. It relinquishes its completion-cell
owner after publication, so a settled driver handle can stay live while
the observer takes the result and returns the cell.

`start_effect(policy, recipe^, environment^, wake=True)` admits one readiness
record from R with the other startup records. An admission failure reaches
the recipe's typed E before any business work starts. Low-level drivers can
still use `enable_wakes(memory)` with a region from the same plan.
After a pending poll, `__await driver` suspends
when the active operation registered a notification. Already-ready notifications
are consumed before suspension; a notification racing with registration queues
the native continuation through upstream AsyncRT rather than resuming recursively.
A delivered notification is consumed under the notification lock, so a later
notification remains ready for the next wait. Closing the channel also wakes its
registered waiter. It returns true once
the driver can poll again, or false when the operation uses cooperative
polling. `sleep_tick`, `await_latch`, Deferred observation, and a oneshot
`receive_operation()` register this notification when enabled. A oneshot sender
wakes the driver on delivery or closure. The observer continues to deliver the
terminal A or E.

`drive_run(driver)` supplies the poll loop for an already admitted driver.
Start it with `create_raising_task(drive_run(driver))` and consume that task
with `wait` or native await. The coroutine mutably borrows the driver until
settlement. The separately owned observer can await the typed result while
the driver runs. When an operation supplies no readiness notification,
`drive_run` suspends and returns its continuation to the upstream AsyncRT
execution queue between polls, allowing another task on the same worker to
produce progress. This cooperative fallback still polls and is not a timer or
a readiness registration. The coroutine
and task are subject to the same native allocation boundary as `observe_run`.
[Pinned Mojo AsyncRT source](https://raw.githubusercontent.com/modular/modular/ef5ce7a4dd1523b7e3beaac244717a7fe64527dd/Mojo/stdlib/std/runtime/_asyncrt.mojo)

After enabling wakes, take a `driver.cancellation_handle()` before moving
the driver into a task. Calling `request()` on that handle wakes a parked
driver so its next poll can observe interruption and settle. Repeated requests
and requests after settlement return false. Enabling wakes after a direct
driver cancellation carries that request into the new readiness record.

Dropping the observer releases only its observation. The driver continues to own
accepted work. Dropping an unsettled driver invokes `settle_driver_loss` on the retained
operation before retiring its pending payload and publishing the terminal loss.
The default invokes `driver_lost`; an operation owning accepted workers can
synchronously cancel/join and preserve typed cleanup custody first. The graph
forwards structured pending reports to one final boundary classification. This follows Rust `owned_run`: driver destruction
cannot promise asynchronous cleanup. Keep the driver alive and request
cancellation to settle pending releases. Output leases retain their physical
backing after the driver and observer retire.

The low-level `owned_run` constructor checks the operation and both outcome
types for owned data before admitting a frame. For a borrowed operation, use
`with_scoped_run(memory, operation^)` with a thin consumer. Its `ScopedRun`
lets the consumer poll, request cancellation and take the typed outcome
within the call. The consumer's result must pass the owned-data check.
Returning with work pending settles the driver before the borrow ends.
Direct callers of `unsafe_owned_run` must preserve the origin through
settlement and result use.

## Native coroutine limitation

The bridge uses the selected nightly's private
`std.builtin._coroutine._suspend_async` hook. Mojo's native coroutine type is not
`Deinitable`: ordinary abandonment fails compilation, and moving its captured
observer before destroying the coroutine fails at the coroutine's subsequent
use. A native coroutine must remain alive until it completes. The standard
library's `_unsafe_force_deinit` is only used by the fixtures after completion;
calling it while suspended violates that unsafe operation's contract and can
leave a stale waiter.

The admitted poll adapter performs no native coroutine allocation. Native
`__async` lowering still allocates a separate compiler frame outside R. On
`mojo 1.3.0.dev2026120405 (06742f62)`, the real suspension probe's LLVM IR calls
`KGEN_CompilerRT_AlignedAlloc(8, 88)`, then accesses that frame without a null
branch. The managed AsyncRT path uses the upstream linear owner:

```mojo
from std.runtime._asyncrt import create_raising_task
from effect.runtime.async_run import observe_run

var task = create_raising_task(observe_run(observer))
# The responsible host/provider continues driving accepted work to settlement.
var terminal = task^.wait()
```

`observe_run` declares `raises` to select upstream `RaisingTask`; its library
outcomes still carry A/E and its body never raises an Error. [`RaisingTask`](https://github.com/modular/modular/blob/ef5ce7a4dd1523b7e3beaac244717a7fe64527dd/Mojo/stdlib/std/runtime/_asyncrt.mojo) is
non-Deinitable, so abandonment fails compilation. Its consuming `wait` or await
waits for completion before destroying its native frame and chain and moving
the result. The fixture exercises actual suspension, gate-held cancellation,
settlement, and record retirement. It uses `std.time.sleep` for test readiness
polling and no custom FFI or scheduler.

The current linear consumer's actual LLVM ramp allocates 80 bytes at alignment 8 with
no null branch before frame access. Upstream `RaisingTask` additionally allocates
result and Error slots, and AsyncRT owns runtime bookkeeping outside R.
The pinned runtime exposes no public frame-placement or fallible
coroutine-construction API. Effect's typed admission and retirement guarantees
cover the storage it owns and the allocations routed through R. Native frame
creation on the default path is upstream behavior.

The pinned `create_raising_task` receives a coroutine handle after the compiler
has created the frame. Choosing storage at that call is too late to admit the
frame through R. The compiler runtime uses a fixed TCMalloc allocator and
exposes a fixed sanitizer override. The separate `Task` type stores its result
inline and still receives an already-created coroutine frame.
[Pinned task implementations](https://github.com/modular/modular/blob/ef5ce7a4dd1523b7e3beaac244717a7fe64527dd/Mojo/stdlib/std/runtime/_asyncrt.mojo#L197) ·
[Pinned compiler allocator](https://github.com/modular/modular/blob/ef5ce7a4dd1523b7e3beaac244717a7fe64527dd/Mojo/lib/CompilerRT/Memory.cpp#L19)

The separate negative runtime probe
`tests/async_run/native_asyncrt_task_loss_probe.mojo` also establishes an upstream
loss failure: destroying `create_task` after its observer waiter registers,
before completion, aborts with exit 134 and
`LLVM ERROR: destroying a non-available AsyncValue isn't implemented`. The
managed fixture uses non-Deinitable `RaisingTask` instead, whose abandonment is
rejected at compilation. The raw droppable Task is retained only as external
verifier evidence; it is not the managed adapter or part of the default runtime
suite. Do not run this negative probe as a successful-runtime test.

## Pinned allocation boundary evidence

Checked with `mojo 1.3.0.dev2026120405 (06742f62)`. The binary's emitted IR is
the primary evidence; the separately pinned public source snapshot is
`ef5ce7a4dd1523b7e3beaac244717a7fe64527dd`.

| Allocation | Actual path checked | Relation to R |
| --- | --- | --- |
| Native `observe_run` coroutine frame | Current packaged consumer IR calls `KGEN_CompilerRT_AlignedAlloc(8,80)`, then stores frame state without a null/error branch. | No R parameter or E failure result enters this ramp. |
| RaisingTask result and Error slots | Upstream constructor uses `alloc(Layout[T].single())` and `alloc(Layout[Error].single())`, then sets coroutine result pointers. | Constructor exposes no supplied-storage parameter. |
| Native allocator dispatch | `KGEN_CompilerRT_AlignedAlloc` invokes its static allocator, initially `AsyncRT::TCMallocGlobals::tc_new`. Its internal ASan selector substitutes the sanitizer allocator. | This is not an R-scoped allocator selection API. |
| AsyncRT chain/control | Actual IR calls upstream InitializeChain, Execute, Wait, Complete and DestroyChain. | Its internal bookkeeping is outside the admitted completion/context records. |

These are static traces plus actual successful execution, **not** measured
whole-process allocation counts. The 80-byte frame belongs to this concrete
consumer; it is not a general reservation size. `Coroutine` stores a handle,
while the compiler derives the separate frame from its saved live state, so
measuring the handle does not establish transitive frame demand. No native
allocation-failure experiment has established delivery of E from the compiler
frame ramp.

The reviewed upstream
[lowering](https://github.com/modular/modular/blob/ef5ce7a4dd1523b7e3beaac244717a7fe64527dd/Mojo/lib/Transforms/LowerAsyncFunctions.cpp#L1090)
creates an `AlignedAllocOp` before initializing continuation fields.
The reviewed
[allocator dispatch](https://github.com/modular/modular/blob/ef5ce7a4dd1523b7e3beaac244717a7fe64527dd/Mojo/lib/CompilerRT/Memory.cpp#L21)
provides no R argument. The pinned
[Apple dispatch](https://github.com/modular/modular/blob/ef5ce7a4dd1523b7e3beaac244717a7fe64527dd/AsyncRT/lib/Runtime/Globals/Globals.cpp#L54)
returns `tc_memalign`'s result directly; the frame ramp has no E-aware check
between allocation and its first store. The reviewed target-plugin trait has a
`stack_allocation_fn` hook; no coroutine-frame placement hook was found there.
Coroutine `_set_result_slot` can set result/error pointers, but it does not
place the compiler frame, and the upstream RaisingTask constructor supplies
its own allocated slots. The upstream async design proposal discusses
allocator-free async as a design objective, not a currently established
fallible frame-placement API.

The library's admitted poll adapter retains its records through settlement.
That evidence does not close the separate whole-program memory-authority or
native allocation-failure guarantee. No allocator interposer, substitute
runtime, or readiness-only API has been introduced to conceal this boundary.

An isolated Darwin arm64 executable demonstrated a narrow link-time route.
The pinned compiler's generated coroutine ramp called an executable-local
`KGEN_CompilerRT_AlignedAlloc` definition, and frame retirement called the
matching executable-local `KGEN_CompilerRT_AlignedFree`. In a second probe,
the executable supplied a physically reserved `BufferLease` from a sealed
application `MemoryPlan`. The coroutine suspended and resumed using that
address, the free returned control to the lease owner, and the partition
returned to zero active cells. Occupying the only available cell caused
typed `MemoryError.NoSlot` before the coroutine was created, even with an
empty sibling partition.

The same probe also ran packaged `observe_run` with the Effect driver and
observer in a sibling partition. Its result was `42` after a genuine
suspension. The application supplied the result slot before resuming the
frame. The independently allocated upstream `RaisingTask` slots and AsyncRT
chain were outside that particular probe. A follow-up used the standard
`create_raising_task` and `wait` and routed three executable-visible
allocations through dedicated leases: the frame, result slot and error slot.
Both `-O0` and `-O3` passed. In the low-capacity case, partial lease admission
rolled back and returned `NoSlot` before task creation. The route for
AsyncRT's internal chain requires a separate allocation boundary. A live
trace stopped inside `KGEN_CompilerRT_AsyncRT_InitializeChain` at an
`M::alignedAlloc(8, 56)` call bound to the runtime library. That call reached
libc `malloc` and bypassed the executable's compiler-runtime override.
[Reproduction](../../../scratch/plans/mojo-effect-core-2026-12-06/evidence/native-task-allocation/README.md)

A separate exploratory Darwin trace routed that exact chain call through a
fourth pre-admitted lease. Both success and cancellation consumed the native
task, freed all four original addresses, and returned all cells. The probe
required loader interposition and a pinned instruction offset to identify the
call inside the stripped runtime. Upstream's chain initializer accepts neither
an allocator nor caller-supplied storage, and immediately constructs the chain
at the allocated address. The probe therefore exercised typed refusal by
reserving all four leases before creating the task. The current reproduction
wraps the exported chain initializer and routes allocations only within that
thread's initializer call. It uses the original runtime initializer and
returns the exact admitted pointer through `ProgramAllocator` at free.
Portable integration and layout evidence remain open.
[Symbol-scoped chain reproduction](../../../scratch/plans/mojo-effect-core-2026-12-06/evidence/native-task-allocation/README.md)

With ordinary linkage on the same host, a calibrated TCMalloc observer
recorded three allocations of 80, 24 and 40 bytes for one suspended task, and
three matching frees. Those sizes agree with the emitted frame allocation
and the result and error layouts. The observer covered task creation,
registration, publication and wait. Its visibility is limited to allocations
reported by that TCMalloc implementation. Runtime startup before registration
and calls through other allocators can require separate measurement.

The linked fixture now calls `unsafe_start_native_observation` from
`effect.runtime.async_run`. This opt-in entry point obtains frame, result
and error leases from the supplied region, then optionally obtains a chain
lease from the selected chain region. The executable supplies the verified
frame and chain layouts and a route that consumes the leases and owns their
eventual free. Refusal of any reservation releases the preceding leases and
returns `MemoryError` before the installer or compiler ramp runs.

`unsafe_start_native_drive` extends the same admission to a `drive_run` task.
It reserves frame and error storage and an optional chain lease from the
driver's allocation root before calling the executable installer. This route
requires a linked unit task whose runtime omits a result allocation. The
package fixture verifies that refusal leaves the driver available for retry.
The linked Darwin arm64 fixture verifies successful execution and reclamation
using a 344-byte frame at `-O0`. The frame bound is specific to that consumer.
[Linked fixture](../../../scratch/plans/mojo-effect-core-2026-12-06/evidence/native-task-allocation/README.md)

Ordinary observation still uses the upstream runtime allocator. The linked
route uses a private compiler ABI with a measured frame bound for one
observer. Arbitrary frame layouts and allocations inside the runtime still
need qualification.


## Reproduction

From the repository root:

```sh
pixi run --manifest-path mpkgs/effect/pixi.toml package
pixi run --manifest-path mpkgs/effect/pixi.toml test-async
pixi run --manifest-path mpkgs/effect/pixi.toml test-pending-effect
pixi run --manifest-path mpkgs/effect/pixi.toml test-native-asyncrt

effect_evidence_dir=$(mktemp -d "${TMPDIR:-/tmp}/effect-native-XXXXXX")
pixi run --manifest-path mpkgs/effect/pixi.toml mojo build --emit llvm -I dist/mojo mpkgs/effect/tests/async_run/native_asyncrt.mojo -o "$effect_evidence_dir/native-asyncrt.ll"
pixi run --manifest-path mpkgs/effect/pixi.toml mojo build --emit llvm mpkgs/effect/tests/async_run/probe_suspend.mojo -o "$effect_evidence_dir/suspend-probe.ll"
```

The runtime fixture checks pending and once publication, cancellation before
start and during pending cleanup, separate observer/driver loss, move-only
receipt delivery, physical admission refusal and rollback, stable pending
address after moving the driver, native await before and after completion, and
publication forced between suspend entry and waiter registration. The bridge
fixture checks typed refusal and a real `Effect.pending` leaf through the graph
cursor and native await. All fixtures are native Mojo consumers of the packaged
library; no Python async runtime participates.

The existing `test-scoped-timer-workers` integration holds a completed receipt
in its observer while another run exhausts the shared delivery region. The
second run returns typed `NoSlot` after both scoped releases. The first receipt
remains readable, and returning its lease allows the same recipe to succeed
again. Two MAX jobs reach the barrier before either can finish. The second
finishes first and the receipt still reflects input order. Cancellation is
checked while both jobs and their scope are live.

The focused runtime regression is:

```sh
pixi run --manifest-path mpkgs/effect/pixi.toml mojo run -j 1 -I dist/mojo mpkgs/effect/tests/async_run/wake_regressions.mojo
```

It checks 100,000 already-ready waits, 100,000 forced ready/registration races, closing
a parked waiter, deferred interruption delivered once after unmasking, and a
cooperative driver whose producer needs the same single AsyncRT worker.
The [external cancellation adapter](cancellation.md) lazily selects the source
from R while retaining the driver's existing readiness and host cancellation
handle. Use `start_effect_cancellable` for that owned-run path.
