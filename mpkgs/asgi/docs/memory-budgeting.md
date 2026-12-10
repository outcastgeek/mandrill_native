# Memory Budgeting & Segment Isolation

`mpkgs/asgi` enforces strict **consumer-owned whole-program memory budgeting** through `R` of `Effect[A, E, R]`. Neither the Mojo ASGI library nor the Rust `asgi_server_core` bridge chooses memory sizes or installs a `#[global_allocator]`.

## Core Invariants

1. **One Whole-Program Plan:** The consumer program allocates a single `MemoryPlan` (for example, 512 MB) and carves physically disjoint `Region[Tag]` partitions for every subsystem.
2. **No Cross-Segment Cannibalization:** Exhausting `AsgiPayloadSegment` returns a typed `MemoryError` refusal without touching `RustServerSegment`, `AsgiDriverSegment`, `AsgiCleanupSegment`, or `AppDomainSegment` (verified in [test_memory_isolation.mojo](../tests/unit/test_memory_isolation.mojo)).
3. **Compile-Time Proof (`MemoryBudgetBlueprint`):** Segment sums, alignments, pairwise non-aliasing region tags, 7 Rust sub-partition sums, and `RawEffectOperation` slot-layout fit are proven at compile time before the program compiles.
4. **Exact Runtime Demand Floor (`query_rust_demand`):** Before reserving memory, the consumer queries untouched `crates/effect`, `crates/effect_tokio`, and `crates/effect_server` lower bounds for its exact `AsgiTokioConfig` and `AsgiHostCapacities` and verifies its `AsgiRustSegmentBudget` against that floor.
5. **Zero `#[global_allocator]` in Library Crates:** `mpkgs/asgi/rust` (`asgi_server_core`) never defines a `#[global_allocator]`. Applications that also want stray third-party Rust heap allocations bounded can optionally link the standalone executable-only [rust_program_allocator/](../rust_program_allocator/) shim (built via `pixi run build-program-allocator`).

## Segment Hierarchy (512 MB Gateway Reference)

```mermaid
flowchart TB
    Root["Consumer Whole-Program MemoryPlan (512 MB)"]
    Root --> RustSeg["RustServerSegment (128 MB)<br/>Exported via RegionAllocator C-ABI vtable"]
    Root --> DriverSeg["AsgiDriverSegment (64 MB)<br/>Effect recipes, RunDriver, wakers, host leases"]
    Root --> PayloadSeg["AsgiPayloadSegment (128 MB)<br/>Zero-copy outbound AsgiBytes"]
    Root --> CleanupSeg["AsgiCleanupSegment (32 MB)<br/>Prepared cleanup & finalizers"]
    Root --> ComputeSeg["ComputeSegment (64 MB)<br/>Domain compute / off-loop work"]
    Root --> AppSeg["AppDomainSegment (64 MB)<br/>GatewayServices & GatewayState"]

    RustSeg --> P1["asgi.host.meta (86 MB)<br/>PreparedServer, RunFrames, PreparedScopePool"]
    RustSeg --> P2["asgi.host.tokio (4 MB)<br/>RuntimeOwner::Regional, timers, admissions"]
    RustSeg --> P3["asgi.host.requests (12 MB)<br/>PreparedRequestStorage, ResponseHeaders, Queue"]
    RustSeg --> P4["asgi.host.bodies (12 MB)<br/>Body channels & native byte buffers"]
    RustSeg --> P5["asgi.host.websocket (4 MB)<br/>WS connection buffers & controls"]
    RustSeg --> P6["asgi.bridge (4 MB)<br/>AsgiForeignBytes leases & bridge markers"]
    RustSeg --> P7["asgi.host.process (0 MB optional)<br/>Optional rust_program_allocator partition"]
```

## Compile-Time Proofs with `MemoryBudgetBlueprint`

See [examples/gateway/budget.mojo](../examples/gateway/budget.mojo) for the full consumer pattern:

```mojo
comptime GatewayBlueprint = MemoryBudgetBlueprint[
    512 * MB, 64,
    RustServerSegment,   128 * MB,
    AsgiDriverSegment,    64 * MB,
    AsgiPayloadSegment,  128 * MB,
    AsgiCleanupSegment,   32 * MB,
    ComputeSegment,       64 * MB,
    AppDomainSegment,     64 * MB,
]

# Proven at compile time (compile-fail if violated):
assert_c_abi_layouts()
_ = GatewayBlueprint()
GatewayBlueprint.verify_driver_slot_layout[AsgiError, GatewayEnv, 4096, 64]()
GatewayBlueprint.verify_rust_subpartitions[
    86 * MB, 4 * MB, 12 * MB, 12 * MB, 4 * MB, 4 * MB, 0
]()
```

Compile-fail negative tests prove that over-budget segments ([neg_over_budget_segments.mojo](../tests/unit/negative/neg_over_budget_segments.mojo)) and duplicate/aliased segment tags ([neg_aliased_memory_tags.mojo](../tests/unit/negative/neg_aliased_memory_tags.mojo)) cannot compile.

## Capability Traits in `R`

Consumers compose their own `R` struct implementing the capability traits in [capabilities.mojo](../asgi/capabilities.mojo) and [runtime.mojo](../asgi/runtime.mojo):

| Trait | Required Method(s) | Purpose |
|---|---|---|
| `HasMemory` (`mpkgs/effect`) | `memory()` | Default Effect recipe/frame storage |
| `HasCancellation` (`mpkgs/effect`) | `cancellation()` | Cooperative request/host cancellation |
| `HasTokioRuntime` | `tokio_runtime()` | Consumer-owned `AsgiTokioRuntime` handle |
| `HasAsgiHostMemory` | `asgi_driver_memory()`, `asgi_cleanup_memory()`, `rust_server_allocator()` | Driver, cleanup, and Rust segment authorities |
| `HasAsgiPayloadMemory` | `asgi_payload_allocator()` | Zero-copy outbound `AsgiBytes` allocator |
| `HasAsgiRequest` | `asgi_connection()` | Current HTTP / WS / Lifespan connection handle |
| `HasAsgiRequestBinding` | `comptime SharedServices`, `snapshot_host_services()`, `bind_request(...)` | Single-slot host service snapshotting and per-request `R` binding |

### Single-`SharedSlot` `R` Pattern

To minimize per-request synchronization, store immutable host-wide handles (memory handles, allocators, Tokio runtime, app state) inside ONE `SharedSlot[MyServices]` (`comptime SharedServices = SharedSlot[MyServices]`), as demonstrated in [examples/gateway/env.mojo](../examples/gateway/env.mojo):

- **Tier 1 (`fast_sync`):** Reads `services.value()` directly — **0 spinlock acquisitions**.
- **Tier 2/3 (full `Effect`):** Clones a single `SharedSlot` handle (`1` clone + `1` drop = **2 spinlocks** instead of cloning 7 separate handles).

## Live Per-Segment Telemetry & 0-Leak Verification

Both Mojo and Rust expose live partition accounting:

- **Rust side:** `rt.memory_report()` returns `AsgiRustMemorySnapshot` (`committed_bytes`, `root_control_bytes`, `partition_storage_bytes`, and per-partition `capacity_bytes` / `active_bytes` / `peak_bytes` / `refusals` for all 7 partitions).
- **Mojo side:** Every `PreparedMemory` segment exposes `.usage().active` / `.usage().peak`.
- **Graceful teardown invariant:** After `SIGTERM` -> `host.stop()` -> `host.drained()` -> `lifespan.shutdown` -> `run_effect_exit` returns, every segment reports `active == 0` (`rust_active=0 driver_active=0 payload_active=0 cleanup_active=0`).
