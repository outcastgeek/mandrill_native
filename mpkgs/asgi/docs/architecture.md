# Architecture & Execution Model

`mpkgs/asgi` is a derived **Mojo 1.3** Effect library implementing **ASGI 3.0** (`http` 2.4, `websocket` 2.4, `lifespan` 2.0) on top of `mpkgs/effect` and hosted on the untouched workspace Rust crates (`crates/effect`, `crates/effect_tokio`, `crates/effect_server`, `crates/native_interop`).

Every public operation preserves the universal **`Effect[A, E, R]`** signature. `R` is a composable bag of requirements (memory segments, cancellation, Tokio runtime, ASGI request binding, and application services) — never a hidden global runtime or hardcoded allocator.

## System Topology

```mermaid
flowchart TB
    subgraph Consumer["Consumer Mojo Program (e.g. examples/gateway/)"]
        Plan["ONE Whole-Program MemoryPlan (e.g. 512 MB)"]
        App["Effect[NoneType, E, R] + Optional fast_sync[fn]"]
        Env["Composable R (Single SharedSlot[Services] + Cancel + Connection)"]
    end

    subgraph MojoAsgi["mpkgs/asgi/asgi/ (Mojo 1.3)"]
        Server["AsgiServer[E, R] (with_root_path / with_extensions / with_fast_sync / with_host / run)"]
        Typestate["comptime Pit-of-Success: MemoryBudgetBlueprint, Linear Typestates, StaticRouteTable, StaticHeader"]
        Driver["Monomorphized C-ABI VTable (fast_sync / start+stack-poll / poll / cancel / destroy)"]
        Ops["Effect Operations: asgi_receive, asgi_send_*, asgi_echo_*, asgi_tokio_sleep, asgi_tokio_blocking"]
    end

    subgraph RustBridge["mpkgs/asgi/rust/ (asgi-server-core, zero #[global_allocator])"]
        ABI["C-ABI Bridge (include/asgi_bridge.h <-> src/abi.rs)"]
        Fast["1-FFI Fast Path: BorrowedScope + SyncFastInvocation + AsgiQuickReply"]
        Async["Async Bridge: ScopeMetadata + HttpInvocation + WsInvocation + LifespanInvocation + MojoEffectFuture"]
        Ext["AsgiExtensionHook Seam (before_routing / after_response / scope projection)"]
        Mem["7 Disjoint Partitions in Consumer's Rust Segment"]
    end

    subgraph WorkspaceCrates["Untouched Workspace Rust Crates (crates/*)"]
        EffectServer["crates/effect_server (PreparedServer, Hyper HTTP/1.1 + HTTP/2, Axum WS)"]
        EffectTokio["crates/effect_tokio (RuntimeOwner::Regional, TokioProviders)"]
        EffectCore["crates/effect (PreparedMemory, PreparedScopePool, Cancellation, RunFrames)"]
    end

    Plan -->|RegionAllocator vtable| Mem
    Plan -->|Mojo Regions| Env
    App --> Server
    Env --> Server
    Typestate --> Server
    Server --> Driver
    Ops --> ABI
    Driver <-->|C-ABI| ABI
    ABI --> Fast
    ABI --> Async
    Fast --> EffectServer
    Async --> EffectServer
    Ext --> EffectServer
    EffectServer --> EffectTokio
    EffectTokio --> EffectCore
    Mem --> EffectCore
```

## Request Execution Tiers

`mpkgs/asgi` provides three progressively richer execution tiers so simple single-shot responses pay minimal overhead while streaming, WebSocket, and async Effect routes retain full composability:

```mermaid
flowchart LR
    Req["Incoming HTTP/WS Request"] --> IsWS{"WebSocket Upgrade?"}
    IsWS -->|Yes| AsyncPath["Tier 3: Full Async Driver (WsInvocation + MojoEffectFuture)"]
    IsWS -->|No| HasFast{"fast_sync registered?"}
    HasFast -->|Yes| FastCall["Tier 1: 1-FFI fast_sync(scope_view, services, &mut AsgiQuickReply)"]
    FastCall -->|ASGI_DONE_QUICK_REPLY| NativeReply["Reply::native(resp) (0 HttpInvocation, 0 WakeBridge, 0 spinlocks)"]
    FastCall -->|ASGI_PENDING| StartCall["Tier 2: vtable.start + Stack Poll #1"]
    HasFast -->|No| StartCall
    StartCall -->|Settled synchronously| DoneStack["0 driver pins, 0 wakers, 0 poll/destroy FFI calls"]
    StartCall -->|Suspended| AsyncPath
```

1. **Tier 1 — 1-FFI Synchronous Fast Path (`AsgiServer.with_fast_sync[fn]()`):**
   - Rust constructs stack-local `BorrowedScope` (zero `Vec` allocations; borrows path/method/query directly from `Request`, formats IPs into 48-byte `StackIpBuf`, and only percent-decodes when `%` is present) and `SyncFastInvocation`.
   - Calls `vtable.fast_sync` once; Mojo writes directly into Rust's stack `AsgiQuickReply` (static `.rodata` bytes or zero-copy `AsgiBytes` from `AsgiPayloadSegment`) and returns `ASGI_DONE_QUICK_REPLY`.
   - Rust builds the `http::Response` and returns `Reply::native(resp)` directly without allocating `HttpInvocation`, `WakeBridge`, `oneshot`, `MojoEffectFuture`, or `Request::try_clone()`.
   - Returning `ASGI_PENDING` falls through cleanly to Tier 2.

2. **Tier 2 — Stack-Polled Synchronous `Effect` (`_trampoline_start`):**
   - Starts the consumer's `Effect[NoneType, E, R]` directly on the stack using `start_effect_raw` and polls up to 128 immediate transitions (including `AsgiPolicy.on_error` recovery if an expected error occurs before head commitment).
   - If the `Effect` settles synchronously, returns `ASGI_OK` with `out_driver = 0` (zero driver pin allocations, zero waker boxes, zero subsequent `poll`/`destroy` FFI calls).

3. **Tier 3 — Full Asynchronous / Streaming / WebSocket `MojoEffectFuture`:**
   - Only when an `Effect` suspends (waiting for inbound HTTP chunks, Tokio sleep, blocking CPU pool, outbound backpressure, or WebSocket frames) does Mojo pin `_MojoInvocationDriver[E, R]` in `AsgiDriverSegment` and bridge `ReturnWaker` <-> `WakeBridge`.
   - Rust allocates `cancel_wait` lazily only after suspension and drives transport progress + Mojo polling cooperatively inside Tokio.
   - `Reply::native_owned` is used solely when a streaming HTTP body or WebSocket session must stay owned by the request scope after head commitment.

## Zero-Copy Data Plane Across Mojo <-> Rust

All payload movement across the FFI boundary avoids extra heap copies:

| Direction | Representation (`AsgiBytes`) | Rust Transfer | Reclamation |
|---|---|---|---|
| Mojo `StaticString` -> Wire | `ASGI_BYTES_STATIC` | `Bytes::from_static` | None (`.rodata` static lifetime) |
| Mojo `AsgiPayloadSegment` -> Wire | `ASGI_BYTES_MOJO_OWNED` | `MojoBytesOwner` via `Bytes::from_owner` | Hyper drops `Bytes` -> calls C-ABI `release_fn` -> returns slot to Mojo `AsgiPayloadSegment` |
| Wire -> Mojo inspect / echo | `ASGI_BYTES_FOREIGN` | `AsgiForeignBytes` leased from `asgi.bridge` | `AsgiBytes.__deinit__` or zero-copy passthrough back to Rust (`asgi_bridge_send_*_foreign`) releases lease |

## 0% Idle CPU Outer Execution

`asgi.run_effect` and `asgi.run_effect_exit` ([runtime.mojo](../asgi/runtime.mojo)) drive outer Mojo `Effect[A, E, R]` programs (such as `AsgiServer.run` or `AsgiServer.with_host`) directly on `effect_tokio::RuntimeOwner::block_on` via `ReturnWaker` <-> `WakeBridge` (`asgi_run_mojo_effect_blocking`). While parked waiting on TCP accept, timers, or `SIGINT`/`SIGTERM`, the process consumes 0% CPU with no busy loops and no Mojo coroutine frame allocations.

## Extension Seams for Sibling Derived Packages

`mpkgs/asgi` keeps HTTP/WS/Lifespan core focused while exposing clean extension seams for sibling derived packages (`mpkgs/effect_server_web`, `mpkgs/effect_server_identity`, `mpkgs/effect_otel`, `mpkgs/effect_sql`):

- **Rust (`asgi_server_core` `rlib`):** Implement `AsgiExtensionHook` ([extension_hooks.rs](../rust/src/extension_hooks.rs)) to wrap `effect_server::Server` (`before_routing`, `after_response`, `around_request`, `configure_app`) and project typed entries into `AsgiScope.extensions`.
- **Mojo (`AsgiExtensions`):** Attach hooks before serving with `AsgiServer.with_extensions(exts^)` and inspect projected entries in handlers via `scope.find_extension(extension_id)` (zero copies).

## Source Module Map

| Layer | Files |
|---|---|
| **Mojo public API (`mpkgs/asgi/asgi/`)** | `__init__.mojo`, `server.mojo`, `host_ops.mojo`, `driver.mojo`, `operations.mojo`, `typestate.mojo`, `stream.mojo`, `static_http.mojo`, `routes.mojo`, `types.mojo`, `bytes.mojo`, `blueprint.mojo`, `demand.mojo`, `capabilities.mojo`, `memory.mojo`, `runtime.mojo`, `policy.mojo`, `config.mojo`, `errors.mojo`, `ffi.mojo` |
| **Rust bridge (`mpkgs/asgi/rust/src/`)** | `lib.rs`, `abi.rs`, `server.rs`, `host_runner.rs`, `tokio_runtime.rs`, `memory_bridge.rs`, `demand.rs`, `http_bridge.rs`, `ws_bridge.rs`, `lifespan_bridge.rs`, `driver_future.rs`, `bytes_bridge.rs`, `wake_bridge.rs`, `extension_hooks.rs` |
| **C-ABI Header** | [include/asgi_bridge.h](../include/asgi_bridge.h) (paired layout-locked with `abi.rs` and `ffi.mojo`) |
| **Optional Process Allocator** | [rust_program_allocator/](../rust_program_allocator/) (executable-only `#[global_allocator]` shim; never linked into `libasgi_server.a`) |
