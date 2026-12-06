# Program allocation authority

`ProgramAllocator` provides bounded raw allocation for executable-owned allocator callbacks. It retains the same selected memory authority used to construct application `R`. Importing Effect, constructing this adapter, or obtaining an active region does not automatically intercept the runtime's default allocator.

## Process first

`ProgramAllocator.with_process_root(total_bytes, slot_bytes=256, alignment=4096)` eagerly prepares a bounded root at the executable boundary, before application services are built. This is the Mojo construction route; Rust's static `with_process_root` instead activates its root on the first global allocation. Mojo does not claim that lazy global hook.

The helper selects the largest cell count whose `PreparedMemory.storage_bytes(count, slot_bytes, alignment)` plus `sizeof(ProgramAllocator)` fits `total_bytes`. The root's header, records, alignment and cell payload space are included. The adapter object's size is charged separately within that total; the constructor does not pin the object inside the root or install callbacks. The requested slot width is unchanged. Unused budget is not converted into an unbounded fallback. As with existing `PreparedMemory.usage().committed`, the root count describes exact requested backing bytes; private native-allocator overhead is outside that measure.

Call `active_region()` to retain that process authority (`active_alignment()` reports the selected execution alignment), then construct application storage with `MemoryPlan(application_bytes, backing=process)`. A nested plan claims a real contiguous lease from the process region and partitions those same bytes for `R`. It creates no second native backing allocation. The process region accounts for the lease once; the nested plan reports its subdivision. Retained partitions and outputs keep the lease alive until their final owner retires.

## R first

The existing `with_bootstrap(bootstrap, control)` route retains bounded bootstrap storage and a caller-funded atomic publication control. Build the execution region through the application's selected memory plan, then `activate(execution)` once. Both regions must be sealed, bounded, open and have disjoint payload ranges. Invalid activation leaves bootstrap selection unchanged. A repeated successful activation is refused rather than replacing an owner with live pointers.

After activation, new raw allocations use the execution region exclusively. Bootstrap addresses still free through their original owner, and resize can move an old bootstrap allocation into execution storage. Exhausted execution storage does not fall back to bootstrap or a system allocator. Closing a region still permits matching late frees.

## Executable callback custody

`unsafe_allocate`, `unsafe_deallocate` and `unsafe_resize` operate on raw pointers with explicit ownership obligations. Free requires the exact start of a live matching allocation; `owns_address` is only a physical-range dispatch check. A refused resize preserves the old allocation; successful resize transfers it and preserves the stronger requested alignment. Callers stop payload access during resize and stop all use before free.

An executable that installs callbacks keeps the adapter at a stable address until every matching late free finishes. The optional `unsafe_install_process(control, install)` route pins it in a control cell sharing the same allocation root and deliberately retains that cell until process exit after successful installation. The executable supplies the actual supported installer; this method selects no hook itself. Failed installation must leave no published callback or allocation referring to the rolled-back owner.

Use stdlib and MAX allocation facilities first. Direct selected-R allocation remains available without callback installation. The executable callback route is optional; this guide does not invent hooks for private third-party allocation paths or make those paths an additional completion requirement.

## Pinned allocator-selection boundary

The package remains on Mojo `1.3.0.dev2026120405` and MAX `26.8.0.dev2026120405`. The public stdlib `alloc(Layout)` interface has no application allocator argument. Its implementation calls `_malloc` and aborts when that returns null; `_malloc` itself exposes nullable failure and lowers CPU requests to `pop.aligned_alloc`, with `_free` providing the matching release. Effect already uses that pinned internal pair for initial backing allocation and translates null to `MemoryError.BackingAllocationFailed`; subsequent prepared reservations use the admitted backing. This is explicit region allocation, not process-wide allocator selection. [Pinned stdlib allocation](https://github.com/modular/modular/blob/ef5ce7a4dd1523b7e3beaac244717a7fe64527dd/Mojo/stdlib/std/memory/alloc.mojo#L746) · [Pinned allocation lowering](https://github.com/modular/modular/blob/ef5ce7a4dd1523b7e3beaac244717a7fe64527dd/Mojo/stdlib/std/memory/memory.mojo#L459).

The examined compiler runtime has a fixed TCMalloc allocation/free pair. `KGEN_CompilerRT_SetAsanAllocators` selects another fixed pair for sanitizer use; it does not accept application callbacks or an R region. These symbols establish the compiler boundary, not a supported arbitrary allocator-selection API. The package therefore does not connect `unsafe_install_process` to this switch or silently install executable-local allocation symbols. [Pinned compiler runtime](https://github.com/modular/modular/blob/ef5ce7a4dd1523b7e3beaac244717a7fe64527dd/Mojo/lib/CompilerRT/Memory.cpp#L19).

Native coroutine construction emits an aligned allocation and initializes its continuation. Stdlib raising tasks additionally allocate result/error storage, and the native worker queue allocates its own worker array. Those examined entry points do not accept Effect's selected allocator. The existing optional native-observation and MAX callback adapters require an executable-supplied installer and known layout custody; they do not turn private runtime allocations into a supported global route. [Coroutine construction](https://github.com/modular/modular/blob/ef5ce7a4dd1523b7e3beaac244717a7fe64527dd/Mojo/lib/Transforms/LowerAsyncFunctions.cpp#L1023) · [Task storage](https://github.com/modular/modular/blob/ef5ce7a4dd1523b7e3beaac244717a7fe64527dd/Mojo/stdlib/std/runtime/_asyncrt.mojo#L316) · [Native worker storage](https://github.com/modular/modular/blob/ef5ce7a4dd1523b7e3beaac244717a7fe64527dd/AsyncRT/lib/Runtime/ThreadPoolWorkQueue.cpp#L953).

The [historical native-task allocation experiments](../../../scratch/plans/mojo-effect-core-2026-12-06/evidence/native-task-allocation/README.md) recorded executable-local compiler symbols, loader interposition and a TCMalloc extension on one pinned macOS build. They are evidence of those private executable boundaries, not an installed package route or SDK qualification. No such probe or installer is used by the current consumer below. Dependency-private paths without supported routing remain outside the allocation-routing requirement under [plan item 3](../../../scratch/plans/mojo-effect-core-2026-12-06/plan.md#r-backed-global-allocation-when-a-call-cannot-accept-r); they are not additional completion gates.

The Rust reference's `#[global_allocator]` selects `ProgramAllocator` at the final executable, and its `GlobalAlloc` implementation receives otherwise-default allocations. Mojo's authority implements allocation/provenance semantics without claiming that Rust selection mechanism. [Rust executable selection contract](../../../crates/effect/src/memory/program.rs#L105) · [Rust global allocation implementation](../../../crates/effect/src/memory/program.rs#L343).

[The Effect composition consumer](../tests/memory/process_routing_contract.mojo) prepares a process root, creates a nested application plan from `active_region()`, and runs a real `Effect` using its recipe/work partitions. It checks typed finite-capacity refusal before the callback, an owning output surviving local R/plan handles, and physical release after the output retires. Its explicit region traffic leaves raw-hook counters unchanged. This source does not install a global hook, exercise upstream exhaustion, or establish routing of default stdlib/MAX allocations. Compilation and runtime execution are separate evidence.

## Usage snapshots

`usage()` returns `ProgramAllocatorUsage` without allocating counter storage. The adapter embeds its counters. Fields use Mojo `Int` counts/byte units:

| Field | Meaning |
| --- | --- |
| `allocation_calls` | Raw allocation attempts, including valid resize replacement attempts. |
| `refused_calls` | Attempts refused by their selected backing owner. |
| `deallocation_calls` | Successful raw retirements, including the old allocation after successful resize. |
| `live_payload` | Requested payload bytes still owned through this interface. |
| `high_water_payload` | Largest observed total of live requested payload bytes; resize's temporary old/new overlap is real live ownership. |
| `bootstrap_reserved`, `process_reserved` | Committed bytes of the selected bootstrap/process regions, respectively; an absent region reports zero. |
| `bootstrap`, `process` | `ProgramAllocatorTraffic` for permanent provenance, each with `allocation_calls`, `refused_calls`, and `live_payload`. |

Allocator-interface traffic is distinct from region usage. Counters are sampled separately, so concurrent callers can advance them during a snapshot. Explicit `active_region()` clients and nested plans are accounted for by region usage rather than being mislabeled as calls through the raw allocator interface. Closing a region or activating execution storage does not relabel live bootstrap pointers. A refused resize retains the old payload and its provenance.

Source and compile evidence are recorded separately from behavior. Runtime test, example, harness and binary execution remains deferred under the whole-goal gate.
