# 1-FFI Fast Path & Modular 512 MB Gateway

This guide explains how to combine the 1-FFI synchronous fast path (`AsgiServer.with_fast_sync[fn]()`) with the full universal `Effect[NoneType, E, R]` engine, using the modular 512 MB reference gateway under [examples/gateway/](../examples/gateway/).

## Modular Gateway Layout

```text
mpkgs/asgi/examples/gateway/
├── __init__.mojo     # Package marker
├── budget.mojo       # 6 disjoint segment tags, 512 MB MemoryBudgetBlueprint, 7 Rust sub-partition caps
├── env.mojo          # GatewayState, GatewayServices, and single-SharedSlot GatewayEnv (R)
├── lifespan.mojo     # Linear LifespanHandle startup -> park -> shutdown handler
├── policy.mojo       # AsgiPolicy expected-error (422) & defect handling
├── routes.mojo       # StaticRouteTable, 1-FFI gateway_fast_sync, and full Effect HTTP/WS handlers
└── main.mojo         # Thin entry point: CLI flags, MemoryPlan carving, server.with_host, 0-leak teardown
```

## How `AsgiServer.with_fast_sync[fn]()` Works

When an HTTP request arrives (and is not a WebSocket upgrade), Rust checks `vtable.fast_sync` **before** creating `HttpInvocation`, `WakeBridge`, `oneshot`, `ScopeMetadata` arenas, or `MojoEffectFuture`:

1. Rust projects `BorrowedScope` (stack-allocated, zero `Vec` allocations) and `SyncFastInvocation` (tagged `InvocationTag::SyncFast`).
2. Rust calls the `comptime`-monomorphized Mojo trampoline `_trampoline_fast_sync[E, R, fast_sync_fn]` once, passing:
   - `scope: AsgiScope` (wrapping the stack `CAsgiScopeHeaderView` — 0 FFI calls for path/method/scheme/query/root_path)
   - `services: R.SharedServices` (e.g., `SharedSlot[GatewayServices]` — 0 spinlock acquisitions)
   - `mut reply: CAsgiQuickReply` (stack-allocated reply struct owned by Rust)
3. The handler either:
   - Writes a `comptime`-validated reply via `AsgiQuickReply.write_static`, `write_static_with_header`, `write_bytes` (zero-copy `AsgiPayloadSegment` -> `Bytes::from_owner`), or `write_empty`, and returns **`ASGI_DONE_QUICK_REPLY`** (settled in **1 FFI call** via `Reply::native(resp)`), **or**
   - Returns **`ASGI_PENDING`** to fall through seamlessly into the full `Effect[NoneType, E, R]` application (streaming HTTP, trailers, timers, blocking CPU jobs, expected error policy, WebSocket, Lifespan).

```mojo
def gateway_fast_sync(
    scope: AsgiScope,
    services: SharedSlot[GatewayServices],
    mut reply: CAsgiQuickReply,
) -> Int32:
    var route_id = StaticRouteTable[11, GATEWAY_ROUTES].dispatch(scope)
    ref svc = services.value()

    if route_id == 1:  # GET/HEAD /health
        _ = svc.state._unsafe_mut_pointer()[].requests_served.fetch_add(1)
        return AsgiQuickReply.write_static[200, "text/plain"](reply, "ok")

    if route_id == 4:  # GET /owned (zero-copy Mojo AsgiPayloadSegment -> Hyper)
        _ = svc.state._unsafe_mut_pointer()[].requests_served.fetch_add(1)
        try:
            var msg = String("owned-from-AsgiPayloadSegment")
            var owned = AsgiBytes.copy_from_bytes(svc.payload_alloc, msg.as_bytes())
            return AsgiQuickReply.write_bytes[200, "text/plain"](reply, owned^)
        except:
            return ASGI_PENDING

    return ASGI_PENDING
```

Attach it to `AsgiServer` at compile time:

```mojo
var server = (
    AsgiServer[AsgiError, GatewayEnv](
        bind_addr, cap, build_gateway_policy(), app^
    )
    .with_extensions(exts^)
    .with_root_path(root_path)
    .with_fast_sync[gateway_fast_sync]()
)
```

## Gateway Routes & Execution Tiers

| Route | Method | Tier | Demonstrates |
|---|---|---|---|
| `/health` | `GET`, `HEAD` | Tier 1 (`fast_sync`) | 1-FFI static `.rodata` reply + RFC 9110 `HEAD` body suppression |
| `/owned` | `GET` | Tier 1 (`fast_sync`) | Zero-copy Mojo `AsgiPayloadSegment` -> `MojoBytesOwner` (`Bytes::from_owner`) |
| `/ext` | `GET` | Tier 1 (`fast_sync`) | Reading Rust `AsgiExtensionHook` projected scope entry (`id=777`) |
| `/memory` | `GET` | Tier 1 (`fast_sync`) | Live JSON telemetry across Rust & Mojo memory segments |
| `/echo` | `POST` | Tier 3 (Async `Effect`) | Full-duplex chunked streaming echo via `effect.core.iteration.iterate` + `AsgiForeignBytes` |
| `/trailers` | `POST` | Tier 3 (Async `Effect`) | Streaming echo + HTTP/1.1 & HTTP/2 response trailers (`x-asgi-trailer: verified`) |
| `/cpu` | `GET` | Tier 3 (Async `Effect`) | Off-loop CPU computation via `asgi_tokio_blocking` |
| `/sleep` | `GET` | Tier 3 (Async `Effect`) | Non-blocking timer via `asgi_tokio_sleep` |
| `/error` | `GET` | Tier 2 (Stack `Effect`) | `AsgiPolicy.on_error` mapping expected `AsgiError` -> HTTP `422` |
| `/defect` | `GET` | Tier 2 (Stack `Effect`) | Uncaught `Defect` bypassing `on_error` -> default HTTP `500` |
| `/ws` | `WS` | Tier 3 (Async `Effect`) | RFC 6455 accept (`chat.v1` + `x-ws-mode: echo`) + full-duplex text/binary echo |
| `/ws-deny` | `WS` | Tier 3 (Async `Effect`) | Pre-accept WebSocket denial -> HTTP `403 Forbidden` |
| `/*` | Any | Tier 1 (`fast_sync`) | Static `404 Not Found` |

## Running the Gateway with Pixi

Run from `mpkgs/asgi/` (or add `--manifest-path mpkgs/asgi/pixi.toml` from the repo root):

```bash
# Build & run Debug gateway on 127.0.0.1:8080
pixi run run-gateway

# Build & run ReleaseFast (-O3 + Cargo --release) gateway on a custom port/worker count
pixi run run-gateway-release 127.0.0.1:9000 4 32 16
```

### Supported CLI Flags

- `--bind <host:port>` (default `127.0.0.1:8080`; pass `127.0.0.1:0` for an OS-assigned ephemeral port)
- `--root-path <prefix>` (default `""`; projected into `scope["root_path"]`)
- `--workers <n>` (default `2`; must be `>= 2` for `effect_tokio`'s multi-thread runtime)
- `--max-conns <n>` (default `32`; bounded by the 128 MB Rust segment budget)
- `--max-reqs <n>` (default `16`; bounded by the 128 MB Rust segment budget)

On startup, the gateway prints `READY <addr>` after Lifespan startup completes and the TCP listener binds. On `SIGINT` or `SIGTERM`, it drains active connections, runs `lifespan.shutdown`, reclaims every segment, and prints:

```text
SHUTDOWN_OK started=1 stopped=1 served=<n> rust_active=0 driver_active=0 payload_active=0 cleanup_active=0
```
