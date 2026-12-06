# CPU providers and scoped fibers

Use `effect.runtime.max_cpu` for the default CPU provider. It delegates scheduling to
MAX; `effect.runtime.parallel` supplies shared job roles and no foreign calls.

`MAXCPUProvider[width]` consumes an application-selected fixed array of CPU
context handles and admits a shared provider gate from `PreparedMemory`.
Construct each independent lane with the raising
`DeviceContext.CPU(api="cpu")` constructor. Copying an existing context retains
its stream and does not create an independent lane. The upstream convenience
`DeviceContext.cpu()` catches startup failure and aborts.

`HasMAXCPUProvider` requires an associated `cpu_width` and
`cpu_provider(ref self) -> ref[self] MAXCPUProvider[Self.cpu_width]`.
`task_pending_effect` requires `HasMAXTaskProvider` and schedules admitted
`DriverJob` instances. Each job drives a cooperative pending operation and
its observer receives the typed result. The operation and provider use the
same E. `blocking_pending_effect` requires `HasMAXBlockingProvider` and
schedules synchronous jobs. Cancelling a blocking job waits for it to return.
The roles select separate provider handles from R. MAX manages the underlying
native worker pools.

CPU, race, task, and blocking recipes accept `selected_width=PositiveWidth(n)`
to select a runtime lane limit. Omitting it uses the provider's full
compile-time width. Direct starts and Effect recipes share provider validation.
A closed or busy provider, or a width above its capacity, returns a typed
provider failure before reserving batch storage or invoking the job factory.

`parallel_pending_effect` and `race_pending_effect` create cold Effect recipes.
Their job factory returns `Outcome[SlotLease[Array[Job,count]],E]`. A normal
`finish` collector consumes that owning lease plus `ParallelReport`. A separate
required nonraising `cleanup` collector borrows settled jobs mutably on interruption,
provider refusal after admission, driver loss, or normal race completion, and returns `CleanupCustody[E]`
containing actual already-admitted cleanup records. Use the explicit
`empty_cleanup[Job,E,count]` role when a job cannot produce cleanup failures;
it requires no cleanup cells. Normal finish/validation errors are never
relabeled as cleanup errors. The report contains
status, original winner index, accepted lanes and losing failure count.
Business work starts only during interpretation. The factory must reserve all
job context/output needs before returning. Jobs receive exclusive access to
their input-indexed slot and a borrowed `CancellationView`; no result clone or
collection allocation is required by the adapter.

Expected domain E stays in job outputs for collection. MAX operations retain
unclassified `FailureReason[E]` internally and use `Effect.pending_reason`.
Effect recipes can use a move-only failure policy. Worker admission does not
copy it. The enclosing Effect runner classifies the settled outcome.
Only the final run policy classifies provider closure, rejection,
synchronization failure, interruption, defects, and compound finalization.
Direct low-level operation consumers can call `operation.classify(outcome)` at
their chosen boundary. A race selects the first terminal job, including failure, and withholds
its result until accepted losers finish. The collector receives both the
winner's typed value/error in the retained job slots. The cleanup collector
transfers actual loser cleanup records before `finish` consumes the jobs. A
nonempty cleanup report reaches the final policy with the winner as primary;
ordinary loser errors are discarded. The adapter never relabels an ordinary
finish error as cleanup.

`authoring.race` and `race_effects_with_storage` race ordinary Effect recipes in
a supplied shared scope. They retain the first terminal outcome, join both
children, and append the losing cleanup failures. Child admission uses the
caller's selected work frames; physical admission failures use the construction
memory mapper without relabeling domain, provider or interruption failures.
Native Effect children retain owned work/cleanup frames, trace and cancellation
capabilities from preparation through execution. Driver-local wake registration
and borrowed step-frame state stay with their driver. An application region can
have zero slots while same-root work and cleanup regions provide those records.

The provider queries each configured context's parallelism attribute, allows
one caller slot, and checks the actual worker count before its business factory
or MAX enqueue. The worker count is the smaller of the batch size and the
selected width. An empty batch calls the typed collector with zero accepted
workers and uses no provider admission or MAX enqueue. This is not an idle-worker reservation:
separate contexts/providers can share a process pool with unrelated work.
Per-lane atomic claims admit concurrent groups to distinct context lanes.
A single-job fork reserves one lane, so a two-lane provider can hold two forks.
Claims occur before the job factory and remain held through native settlement;
a group releases only its own lanes. Global worker reservation/isolation is not established. Failed capacity queries and aliased
context handles also refuse cold.
`MAXParallelOperation(..., selected_width=PositiveWidth(value))` accepts a
validated positive runtime width within its static context bound.
`PositiveWidth(0)` raises allocation-free `InvalidWidth` retaining the input. An overlapping group is refused before its factory when insufficient lanes remain.

Unmasked batches retain the cancellation channel from the run. On a
wake-enabled run, workers can observe a `RunCancellation` request before the
driver polls again. A batch launched under protection keeps that mask.
A blocking join retries a failed CPU synchronization through the supported
wait path: the pinned backend consumes a pending error before entering await.
It records the synchronization failure while retaining ownership until a
successful stream wait. Permanent upstream failure and noncooperative work
can still prevent settlement; no callback-count timeout frees live ownership.
Pending polls propagate running-context cancellation and return pending while
callbacks or cleanup remain. After callbacks retire, MAX synchronization also
waits for work sharing the selected streams; dedicate those streams when the
caller requires strictly bounded polls. Operation destruction cancels and
settles accepted callbacks before retiring their physical records. The driver
loss-settlement hook first joins callbacks and collects actual typed cleanups,
then returns a compound with driver `Defect(1)` as primary. Graph and owned-run
layers preserve that raw reason until one final policy call. A provider cleanup
cell is reserved before launch for an actual provider failure accompanying
loss. Job factories must admit their own possible cleanup cells before launch.
Driver-loss publication follows pending-payload retirement. Noncooperative
callbacks can hold settlement open.

`fork_scoped` admits a stable one-child operation before enqueue. After the
provider accepts the child, it lends its nonraising body an origin-tied
`MAXScopedFiber`. A refused launch leaves the body cold and returns typed E.
The control supports poll,
join, interruption request, and interrupt-and-join. Returning without joining
requests interruption and joins automatically. The body cannot return the
borrowed control. `DriverJob[Op]` drives an admitted pending operation on a MAX
lane and publishes A/E through its independent `RunObserver`.

`fork_task` schedules a single child using `HasMAXTaskProvider` and `HasMemory`
from R. It admits the scope's child records before calling the job factory and
returns a `ScopedFiber` with the scope's origin. A refused submission returns
its typed reason immediately and releases the attempted admission. An accepted
child stays with the scope until settlement, even if its handle is dropped.
The job's `CancellationView` observes inherited cancellation while the worker
runs. The parent can request cancellation before its next scope or fiber poll.
Forks inside protected work retain their independent cancellation authority.

The observed runtime evidence is **macOS arm64**, Mojo
`1.3.0.dev2026120405 (06742f62)`, and `max-core 26.8.0.dev2026120405`.
Other locked host targets have not been executed by this workstream.

R selects the CPU contexts and backs the provider gate, typed jobs, stable
batch, and provider-loss cleanup record. These records can occupy sibling
regions of the same root allocation. The Effect checks the provider before
calling the job factory and checks the admitted batch and returned job lease
against the current R again before submitting work. A foreign root returns
typed `InvalidLayout` through the failure policy and rolls back admission.
Application job factories also admit any possible cleanup cells. The upstream
runtime can allocate additional storage. At pinned Modular revision
`ef5ce7a4dd1523b7e3beaac244717a7fe64527dd`:

- [Mojo CPU enqueue](https://github.com/modular/modular/blob/ef5ce7a4dd1523b7e3beaac244717a7fe64527dd/max/mojo/max/gpu/host/_legacy/device_context.mojo)
  `_heap_move` uses `OwnedPointer` for a closure copy, and
  `enqueue_cpu_function` creates a native coroutine. Neither receives the
  caller's PreparedMemory. Native await frames are also outside its accounting.
- [CPU stream scheduling](https://github.com/modular/modular/blob/ef5ce7a4dd1523b7e3beaac244717a7fe64527dd/MLRT/lib/Driver/DeviceContext/CPU/CpuDeviceContext.cpp)
  `enqueueWork` allocates an `AsyncValueRef<Chain>` and submits to AsyncRT.
  `synchronize` waits on that runtime's work queue. The context constructor
  reuses a process runtime when one already exists.
- [Worker-pool construction](https://github.com/modular/modular/blob/ef5ce7a4dd1523b7e3beaac244717a7fe64527dd/AsyncRT/lib/Runtime/ThreadPoolWorkQueue.cpp)
  allocates the worker-state array with `M::alignedAlloc` and asserts that it
  succeeded. `WorkQueueThread` owns an `llvm::thread`; upstream selects its
  stack size. The stock runtime controls both allocations. The pinned macOS
  ARM64 executable fixture pre-admits the worker-state array and two guarded
  worker stacks in R. It verifies that workers run on the prepared stacks and
  each reservation returns after its thread joins. [Worker-state and stack reproduction](../../../scratch/plans/mojo-effect-core-2026-12-06/evidence/native-task-allocation/README.md#native-worker-state-allocation)
  The combined executable also routes the initial task block pool and two
  worker rings through the same R. [Startup queue reproduction](../../../scratch/plans/mojo-effect-core-2026-12-06/evidence/native-task-allocation/README.md#startup-task-pool-and-worker-rings)
- [The public Mojo context constructor](https://github.com/modular/modular/blob/ef5ce7a4dd1523b7e3beaac244717a7fe64527dd/max/mojo/max/_driver/max_license/device_context_dispatch/device_context.mojo)
  takes device ID/API, with no host-allocator or stack parameter.
  [C++ CPUDevice](https://github.com/modular/modular/blob/ef5ce7a4dd1523b7e3beaac244717a7fe64527dd/AsyncRT/include/AsyncRT/Runtime/CPUDevice.h)
  accepts an Allocator/WorkQueue and exposes thread-count options, but those
  are not exposed as a Mojo provider constructor option.

Selecting a context through R therefore supplies scheduling authority, not
proof of transitive runtime-byte control. The wrapper classifies errors
reported by supported enqueue/synchronization calls; the source above does
not establish that upstream allocator exhaustion always reaches a recoverable
Error. Whole-program allocation coverage remains open. This observation does
not rule out other upstream integration paths.

An executable with a verified native allocation route can select its region
with `MAXCPUProvider.unsafe_use_native_callback_route`. The provider reserves
closure and coroutine frame leases before the Effect job factory. A verified
submission route can also specify `driver_bytes` and `install_driver` to
reserve the native stream chain from the same region. The installer
takes those leases and the finish callback receives the enqueue result. The
executable must retain pointer provenance until worker frees and handle
rejected or unclaimed allocations according to the linked runtime contract.
An executable that intercepts rejection before Mojo constructs an error
supplies `submission_accepted`. The provider checks that status before
reporting acceptance to the finish callback or counting submitted work.

An isolated macOS arm64 executable exercised the packaged provider at width
one through `parallel_pending_effect`. When one of two slots was occupied,
the Effect returned `NoSlot`, rolled back the other reservation and skipped
the job factory and the installer. After retry, the
submitting thread acquired the two reserved addresses, a different worker
returned both, and the operation delivered `42` with zero active slots.
With the linked macOS arm64 driver hook, the same fixture routes the 56-byte
stream chain created by `libMDriver` at enqueue. The job remains cold if only
the two callback leases fit. On success the chain remains charged after the
result and retires when the producing CPU context is destroyed.
The same linked fixture sets a pending error on the real CPU context and
lets the original MAX enqueue reject the transferred frame. The fixture's
executable hook destroys the unqueued coroutine and returns its closure and
unused stream-chain reservation. The provider reports typed rejection with
zero accepted jobs. The pinned hook carries rejection out of the binding
through a thread-local status instead of allocating a native error string
and formatting a Mojo error. The hook's status applies to that submission
only. Stock MAX supplies no corresponding reclamation evidence. Other
runtime allocation paths and worker stacks remain unqualified.
The linked two-stream case rejects the second enqueue while the first job is
running. The accepted job observes group cancellation and settles before
Effect returns the typed rejection. Each stream releases its own leases
and a successful retry runs both jobs.

Runtime consumers under `tests/parallel` cover bounded independent workers and
ordered outputs (`workers.mojo`), actual Effect polling/cancellation and
low-thread refusal (`max_pending_effect.mojo`), reentrancy/partial admission and
domain errors (`max_contracts.mojo`), failed race winner plus a losing typed
cleanup failure (`race.mojo`), scoped child interruption (`fiber.mojo`), native
await on independently driven work (`async_driver.mojo`), and accepted-owner
loss (`max_owner_loss.mojo`). The stronger `max_loss_cleanup.mojo` drops an
accepted driver while cleanup is held, retains typed cleanup errors 66 and 67
in order with the driver-loss primary, verifies one finalization policy call
and zero early defect classifications, then verifies all records retire.
`max_refusal_cleanup.mojo` distinguishes closed/undersized rejection before
factory entry from a real first callback accepted before second submission
refusal. It admits two release cells per job, never calls the normal business
collector on refusal, and includes only releases that actually ran in cleanup
custody. Cancellation before job entry legitimately produces no cleanup error.

Run owner loss with `-j 4` (two child lanes, one controller and the caller);
the two-lane pending/race/refusal cases use `-j 3`.

```sh
pixi run --manifest-path mpkgs/effect/pixi.toml mojo run -j 3 -I mpkgs/effect mpkgs/effect/tests/parallel/max_pending_effect.mojo
```

The exercised task and blocking recipes select their respective capabilities
from R. A blocking join waits once on the standard Mojo AsyncRT callback
completion chain before calling MAX synchronization once per accepted lane.
The barrier joins each callback's final Effect-data access; synchronization
failure is then a typed outcome or secondary cleanup reason. Transferred
native closure/frame leases remain owned by the allocation route until their
matching native frees. See [MAX callback settlement](max-settlement.md) for
failure ordering, cancellation, destruction and the separate storage lifetimes.
Native asynchronous worker loss remains unverified.
[Pinned MAX stream synchronization](https://github.com/modular/modular/blob/ef5ce7a4dd1523b7e3beaac244717a7fe64527dd/max/mojo/max/_driver/max_license/device_context_dispatch/device_context.mojo#L891)

## Native worker-stack status

The earlier unqualified `experiments/native_stacks.mojo` pthread prototype was
removed to preserve the U11 boundary (stdlib + MAX default; no unqualified
direct `pthread_*` / `getpagesize` FFI inside the Effect repository).

The supported provider modules and `tests/parallel` contain no direct foreign
calls, and no sibling-project runtime shim is used or inspected for this
workstream.

The translated source contracts were inspected at Rust revision
`52fa8be5b85cfe2503bdc3c734b0775d76e68260`, in
`crates/effect/src/parallel.rs`, `tests/parallel.rs`, and `tests/fibers.rs`.

`fork_effect[A, ChildR, Policy, width]` accepts an owned Effect recipe and an
independently owned child environment, the selected provider, scope, and run
context. It returns the existing origin-tied scoped fiber. Its joined value is
the raw `Exit[A,E]`; the worker does not invoke the final policy. Child cursor,
recipe, environment, output, and actual cleanup remain owned through settlement.
The MAX callback launches a retained upstream linear native task and returns;
it does not occupy a lane callback by waiting for every pending child poll. The
child coroutine returns to the upstream queue between pending polls. Join and
scope loss consume its task before retiring the child environment. This task's
frame, error slot, and async chain add upstream allocations beyond the optional
MAX callback closure/frame route; whole-program routing remains separately
accounted. The immediate helper is not yet a cold Effect-valued fork constructor.

`fork_effect_recipe` is the cold, reusable Effect constructor. It captures the
child recipe's retained immutable root and input. Parent R supplies `HasScope`
and `HasMAXTaskProvider`; an explicit `make_child(input, parent)` role constructs
one independently owned child R after scope and worker admission. The role
borrows parent R immutably. Its resulting `OwnedFiber` retains the child's
completion without a parent environment or provider borrow. The packaged
consumer replays the same recipe twice, observes `42` from each child, and
verifies a closed scope refuses the next run before the child factory. Native
readiness and cancellation are still driven through the existing kernel.

`fork_effect_owned[A,E,ChildR,width]` starts an already constructed cold Effect
with an independently owned child R in the supplied scope. It returns an
`OwnedFiber[RawEffectFiberOperation[A,E,ChildR,width],E]`. The raw operation uses
the associated-error-only `ErrorDomain` role; no `FailurePolicy` value or
classification callback is required. The provider is borrowed only while the
existing worker admits and launches the child. Scope completion retains the
raw `Exit` after that borrow ends. This path supports service-owned internal
scopes such as background population without inventing a generic application
error mapper. The immediate lexical and explicit policy overloads remain
available.
