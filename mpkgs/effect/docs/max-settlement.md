# MAX CPU callback settlement

`MAXParallelOperation` retains its jobs and batch until every accepted callback
has completed its final access to Effect-owned state. It waits once on a native
Mojo AsyncRT completion chain, then calls MAX `synchronize()` once for each
accepted lane. A synchronization error becomes a typed reason after callback
settlement; Effect does not retry it. See the
[operation and settlement methods](../effect/runtime/max_cpu.mojo),
[completion owner](../effect/runtime/max_settlement.mojo) and
[pending-operation contract](../effect/runtime/poll.mojo).

The number of Effect settlement steps is bounded by accepted lanes. The native
wait still waits for callback completion: this is not a deadline or a guarantee
that uncooperative application work or a failed third-party scheduler returns.

## Pending error versus a completed join

In the pinned CPU implementation, context `synchronize()` first checks for a
pending error, then snapshots and awaits the stream chain, polls pending events,
and checks for an error again. The first check can consume and return an error
before entering the wait. The last check can return an error after the wait.
The raised Mojo error does not distinguish these points. Catching an error
therefore proves neither that the chain joined nor that a later call must
succeed. The separate callback barrier supplies the Effect-data settlement
boundary before this fallible synchronization call.
See pinned [`CpuDeviceContext::synchronize`](https://github.com/modular/modular/blob/ef5ce7a4dd1523b7e3beaac244717a7fe64527dd/MLRT/lib/Driver/DeviceContext/CPU/CpuDeviceContext.cpp#L473)
and [`DeviceContext::checkPendingError`](https://github.com/modular/modular/blob/ef5ce7a4dd1523b7e3beaac244717a7fe64527dd/MLRT/lib/Driver/DeviceContext/DeviceContext.cpp#L1622).

`CPUCallbackCompletion` initializes the standard runtime chain before the job
factory. Its atomic count starts with one submission sentinel. Submission adds
one count before each enqueue, refunds a definitively rejected enqueue, and
releases the sentinel after all decisions, including early closed/rejected
paths. Each accepted callback releases one count as its final Effect-data
access. The last release copies the chain locally before native publication;
it performs no later access to the batch or completion owner. The sentinel
prevents a fast callback from publishing completion while submission still
uses the batch. See [admission and submission](../effect/runtime/max_cpu.mojo),
[callback exit](../effect/runtime/parallel.mojo) and
[completion publication](../effect/runtime/max_settlement.mojo).

This reuses pinned stdlib `_init_asyncrt_chain`, `_async_wait`,
`_async_complete` and `_del_asyncrt_chain`. Its local-chain publication matches
[`_AsyncContext.complete`](https://github.com/modular/modular/blob/ef5ce7a4dd1523b7e3beaac244717a7fe64527dd/Mojo/stdlib/std/runtime/_asyncrt.mojo#L69),
and its wait uses the existing [native AsyncRT wait wrapper](https://github.com/modular/modular/blob/ef5ce7a4dd1523b7e3beaac244717a7fe64527dd/Mojo/stdlib/std/runtime/_asyncrt.mojo#L97).
The standard runtime supplies waiting-thread worker donation.

The application callback barrier is distinct from native frame reclamation.
`_run_job_batch` publishes completion before the enclosing native host callback
returns. Native
`enqueueHostFunction` resumes the coroutine and then destroys it; `enqueueWork`
marks its chain ready after that work returns. A finished counter alone cannot
authorize destruction of native frames. Transferred native-storage leases
remain owned by their runtime allocation route until the matching frees;
Effect may publish its outcome after callback-data settlement without requiring
third-party frame destruction first. See the
[callback counter](../effect/runtime/parallel.mojo) and
[settlement helper](../effect/runtime/max_cpu.mojo), alongside native
[`enqueueHostFunction`](https://github.com/modular/modular/blob/ef5ce7a4dd1523b7e3beaac244717a7fe64527dd/MLRT/lib/Driver/DeviceContext/CPU/CpuDeviceContext.cpp#L400)
and [`enqueueWork`](https://github.com/modular/modular/blob/ef5ce7a4dd1523b7e3beaac244717a7fe64527dd/MLRT/lib/Driver/DeviceContext/CPU/CpuDeviceContext.cpp#L261).

## Admission and storage authority

The provider's control cell, jobs, batch and two provider-failure cleanup
reservations use `PreparedMemory`. Start checks the jobs' allocation root and
the provider control's allocation root against the selected execution memory.
The optional executable-installed native callback route checks the same root
and reserves every prospective closure/frame lease before the first installer
or enqueue call. An optional driver lease follows the same route. These are
actual leases, retained by their storage owners, rather than size counters.
See [`_prepare_start`, `_start_queued_admitted` and the callback route](../effect/runtime/max_cpu.mojo).

The route's unsafe installer contract remains explicit: the executable verifies
the linked allocation layouts and synchronous allocation sequence, accepts the
leases before enqueue, settles rejected or unclaimed leases in `finish_install`,
and preserves provenance until matching native frees. A route that reports
native rejection without raising supplies `submission_accepted`; only accepted
callbacks increase the operation's accepted count. Destruction of optional
unsubmitted storage returns its leases through their ordinary owners.
If the installer retains raw allocator addresses, its caller must keep that
allocator/backing authority alive until all native frees, for example through
process lifetime or a successful provider-native synchronization boundary.
The callback barrier does not shorten that separate native-storage lifetime.

## Terminal outcomes

The operation keeps submission/worker status separately from synchronization
failure. Primary selection preserves driver loss first, then an existing
provider status, then interruption. A synchronization failure is primary when
none of those applies. When it accompanies another primary, a pre-admitted
cleanup record retains it as a secondary provider failure. Driver loss can
therefore retain both the earlier provider status and synchronization failure
without replacing its defect. Job cleanup custody precedes these appended
provider records. See [`_primary`, `_base_reason` and `_terminal`](../effect/runtime/max_cpu.mojo).

`FailureReason` keeps those reasons unclassified until the caller's failure
policy maps them to application `E`. `Finalization` owns the primary and the
ordered admitted cleanup records; collecting them requires no new allocation.
See [outcomes and cleanup custody](../effect/core/outcome.mojo).

Cancellation signals the batch and retains accepted work. Driver loss signals
the same flag, settles callbacks and builds the typed terminal reason before
publication. Direct operation destruction also signals cancellation and settles
accepted callbacks before releasing its lane gate and admitted fields. A
destructor has no observer to receive a typed result. See
[`request_interrupt`, `settle_driver_loss` and `__deinit__`](../effect/runtime/max_cpu.mojo).

## Rust reference and evidence boundary

The current Rust reference inspected for this change is revision
`41818eeb0383b601f06a63f1ebec79febf1f88c9`.
[`PreparedProvider::join`](../../../crates/effect/src/prepared_provider.rs#L738)
waits for accepted execution while retained output leases can outlive shutdown.
[`CleanupWait`](../../../crates/effect/src/internal/runtime/prepared/graph/fork.rs#L485)
retains its receipt when a close driver is dropped and waits for `poll_final`
before handing off the output. Traversal reserves
[protected joins](../../../crates/effect/src/internal/runtime/prepared/graph/fork/traverse.rs#L620)
that parent interruption does not withdraw. These are ownership and settlement
references, not a requirement to reproduce Rust's provider runtime in Mojo.

This guide records source behavior. It does not claim runtime execution or
cross-platform results. MAX owns its scheduler, native worker stacks and any
private runtime allocations, including the standard completion chain's native
allocation, that the selected executable cannot route through
R. Those are dependency limits. They do not transfer Effect's admission,
failure classification, cancellation or cleanup obligations to the dependency,
and do not add third-party runtime internals to Effect's acceptance scope.
