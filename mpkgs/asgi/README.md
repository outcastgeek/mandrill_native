# `mpkgs/asgi` — Derived Mojo 1.3 Effect ASGI 3.0 Library

A pure-native **ASGI 3.0** (`http` 2.4, `websocket` 2.4, `lifespan` 2.0) library for **Mojo 1.3** built as a derived Effect library on top of `mpkgs/effect` and hosted on the untouched workspace Rust crates (`crates/effect`, `crates/effect_tokio`, `crates/effect_server`, `crates/native_interop`).

Every public operation preserves the universal **`Effect[A, E, R]`** signature, with 100% consumer-owned whole-program memory budgeting via `R`, heavy Mojo 1.3 `comptime` pit-of-success proofs, a 1-FFI synchronous fast path, zero-copy Mojo <-> Rust payloads, and 0%-idle-CPU execution on `effect_tokio`.

## Architecture Overview

```mermaid
flowchart LR
    Consumer["Mojo Consumer Program<br/>(MemoryPlan + Effect[A, E, R])"] --> Server["AsgiServer[E, R]<br/>with_fast_sync / with_host / run"]
    Server -->|1-FFI Fast Path| Fast["AsgiQuickReply + BorrowedScope<br/>(0 spinlocks, 0 bridge allocs)"]
    Server -->|Stack Poll #1 / Async| Bridge["MojoEffectFuture + C-ABI Bridge<br/>(HTTP 2.4 / WS 2.4 / Lifespan 2.0)"]
    Fast --> RustHost["crates/effect_server + effect_tokio<br/>(7 disjoint partitions in consumer Rust segment)"]
    Bridge --> RustHost
```

## Quick Start (Pixi)

All build, test, conformance, packaging, gateway, and benchmark workflows are wrapped in [pixi.toml](pixi.toml). Run commands from `mpkgs/asgi/` (or from the repository root by adding `--manifest-path mpkgs/asgi/pixi.toml`):

```bash
cd mpkgs/asgi

# 1. Run compile-only Mojo checks, all 12 compile-fail negative tests, and Rust clippy
pixi run check

# 2. Run the full verification suite (compile, negative, Rust core & wire conformance, Mojo suites, Python black-box)
pixi run test

# 3. Build & launch the modular 512 MB ReleaseFast gateway on 127.0.0.1:8080
pixi run run-gateway-release

# 4. Run side-by-side Debug vs ReleaseFast benchmarks and regenerate docs/benchmarks/README.md
pixi run bench-report
```

## Documentation

| Guide | Topics Covered |
|---|---|
| [Architecture & Execution Model](docs/architecture.md) | 3-tier request execution (`fast_sync` -> stack-polled `Effect` -> `MojoEffectFuture`), zero-copy `AsgiBytes` ownership, 0%-idle-CPU `run_effect`, `AsgiExtensionHook` seams, and source module map |
| [Memory Budgeting & Segment Isolation](docs/memory-budgeting.md) | Whole-program `MemoryPlan` carving, `MemoryBudgetBlueprint` `comptime` proofs, 7 disjoint Rust sub-partitions, `query_rust_demand`, capability traits in `R`, single-`SharedSlot` pattern, and live 0-leak telemetry |
| [ASGI 3.0 Protocols & Typestates](docs/protocols-and-typestate.md) | Full `AsgiScope` surface (lossless UTF-8, `root_path`, `subprotocols`), linear `deinit self` typestates (`HttpResponseHandle`, `WsSessionHandle`, `LifespanHandle`), `comptime` validators, `AsgiPolicy`, and all 12 compile-fail negative fixtures |
| [1-FFI Fast Path & Modular Gateway](docs/fast-path-and-gateway.md) | `AsgiServer.with_fast_sync[fn]()`, `AsgiQuickReply`, `examples/gateway/` module walkthrough, route matrix, CLI flags, and graceful `SIGTERM` teardown |
| [Verification & Conformance](docs/verification.md) | Rust `hyper`/`h2`/`tokio-tungstenite`/`tokio::io::duplex`/`tower` wire conformance suites, Mojo suites, Python black-box suite, native static/shared C-ABI checks, and `Verus` scope notes |
| [Benchmark Report](docs/benchmarks/README.md) | Auto-generated side-by-side `Debug` vs `ReleaseFast` throughput, µs percentiles (`p50`/`p90`/`p95`/`p99`/`p99.9`), Peak RSS, archive/binary sizes, and 0-leak teardown evidence |

## Minimal Consumer Sketch

```mojo
from asgi import (
    ASGI_PENDING,
    AsgiError,
    AsgiQuickReply,
    AsgiScope,
    AsgiServer,
    CAsgiQuickReply,
    run_effect_exit,
)

def fast_sync(
    scope: AsgiScope,
    services: SharedSlot[GatewayServices],
    mut reply: CAsgiQuickReply,
) -> Int32:
    if scope.path_equals("/health"):
        return AsgiQuickReply.write_static[200, "text/plain"](reply, "ok")
    return ASGI_PENDING  # Falls through to full Effect[NoneType, AsgiError, GatewayEnv]

# Attach comptime-monomorphized fast_sync, root_path, extensions, and run via universal Effect[A, E, R]:
var server = (
    AsgiServer[AsgiError, GatewayEnv]("127.0.0.1:8080", capacities, policy, app^)
    .with_extensions(exts^)
    .with_root_path("/api")
    .with_fast_sync[fast_sync]()
)
var exit = run_effect_exit(server^.run[on_mem](construction), env^)
```

See [examples/gateway/](examples/gateway/) for the complete runnable 512 MB consumer program split across `budget.mojo`, `env.mojo`, `lifespan.mojo`, `policy.mojo`, `routes/` (`table.mojo`, `formatters.mojo`, `fast_sync.mojo`, `handlers.mojo`, `dispatch.mojo`), and `main.mojo`.

## Pixi Task Reference

All tasks live in [pixi.toml](pixi.toml) (pinned to `mojo == 1.3.0.dev2026120405`, `max-core == 26.8.0.dev2026120405`, `zig >= 0.17.1,<0.18`). List all tasks with `pixi task list`.

### Packaging & Native C-ABI Libraries

| Task | Default Args | Description |
|---|---|---|
| `pixi run package-effect` | — | Precompile portable `dist/mojo/effect.mojoc` |
| `pixi run package` | — | Precompile portable `dist/mojo/asgi.mojoc` (depends on `package-effect`) |
| `pixi run build-server-backend` | `native Debug` | Compile Rust `libasgi_server.a` (`target`, `optimize`) |
| `pixi run build-program-allocator` | `native Debug` | Compile optional executable-only Rust `ProgramAllocator` shim (`target`, `optimize`) |
| `pixi run build` | `macos-arm64 Debug` | Build static native ASGI library into `dist/<target>/` |
| `pixi run build-shared` | `macos-arm64 Debug` | Build shared native ASGI library into `dist/<target>/` |
| `pixi run check-native-static` | `macos-arm64 Debug` | Verify static native C-ABI consumer linkage |
| `pixi run check-native-shared` | `macos-arm64 Debug` | Verify shared native C-ABI consumer linkage |
| `pixi run check-native` | — | Build and verify all static/shared native ASGI artifacts and Rust archives |

### Modular Gateway Build & Run

| Task | Default Args | Description |
|---|---|---|
| `pixi run build-gateway` | `Debug` | Build `examples/gateway/` (`Debug` or `ReleaseFast`) |
| `pixi run build-gateway-debug` | — | Build Debug binary (`zig-out/bin/gateway-debug`, `-O0` / Cargo dev) |
| `pixi run build-gateway-release` | — | Build ReleaseFast binary (`zig-out/bin/gateway-release`, `-O3` / Cargo `--release`) |
| `pixi run run-gateway` | `127.0.0.1:8080 2 32 16` | Run Debug gateway (`bind`, `workers`, `max_conns`, `max_reqs`) |
| `pixi run run-gateway-release` | `127.0.0.1:8080 2 32 16` | Run ReleaseFast gateway (`bind`, `workers`, `max_conns`, `max_reqs`) |

### Verification, Unit & Wire Conformance Suites

| Task | Default Args | Description |
|---|---|---|
| `pixi run check-sources` | `Debug` | Compile all positive ASGI Mojo test sources |
| `pixi run check-examples` | `Debug` | Compile all ASGI Mojo examples (including modular `examples/gateway/`) |
| `pixi run check-negative` | — | Verify all 12 compile-fail negative fixtures fail compilation with exit code `1` |
| `pixi run test-rust-clippy` | — | Run strict `cargo clippy --all-targets` across both Rust bridge crates |
| `pixi run check` | — | Aggregate compile-only & lint gate (`check-sources`, `check-examples`, `check-negative`, `test-rust-clippy`) |
| `pixi run build-unit-tests` | `Debug` | Build all Mojo runtime unit/policy/host/conformance binaries |
| `pixi run build-unit-tests-release` | — | Build ReleaseFast Mojo runtime test binaries |
| `pixi run test-memory-isolation` | — | Verify disjoint segment isolation and refusal accounting |
| `pixi run test-policy-exits` | — | Verify `AsgiPolicy` expected error (`422`), defect (`500`), and refusal (`503`) handling |
| `pixi run test-with-host` | — | Verify `AsgiServer.with_host` HTTP/WS streaming and 0-leak drain |
| `pixi run test-conformance` | — | Verify Mojo ASGI 3.0 UTF-8 scope, `HeaderBuf[32]`, WS close reason, and 1-FFI `fast_sync` |
| `pixi run test-mojo` | — | Run all 4 compiled Mojo runtime suites |
| `pixi run test-rust` | — | Run Rust core & wire conformance tests (`dev` profile) |
| `pixi run test-rust-release` | — | Run Rust core & wire conformance tests (`--release` profile) |
| `pixi run test-rust-core` | — | Run `asgi_core_tests` (`--release`) |
| `pixi run test-rust-conformance` | — | Run `asgi_conformance_tests` (`hyper`, `h2`, `tokio-tungstenite`, `duplex`, `tower`) |
| `pixi run test-validation` | — | Run Python black-box protocol suite against `gateway-debug` |
| `pixi run test-validation-release` | — | Run Python black-box protocol suite against `gateway-release` |
| `pixi run test` | — | Full end-to-end verification (`check`, `test-rust-release`, `test-mojo`, `test-validation`, `test-validation-release`) |

### Benchmarks & Automated Report Generation

| Task | Default Args | Description |
|---|---|---|
| `pixi run bench-debug` | `4000 8 500` | Benchmark `gateway-debug` with `asgi_bench` (`reqs`, `concurrency`, `ws_msgs`) |
| `pixi run bench-release` | `4000 8 500` | Benchmark `gateway-release` with `asgi_bench` (`reqs`, `concurrency`, `ws_msgs`) |
| `pixi run bench-report` | `4000 8 500 1000` | Run side-by-side `Debug` vs `ReleaseFast` sweeps (`concurrency` + uncontended `1`) and write [docs/benchmarks/README.md](docs/benchmarks/README.md) |
| `pixi run bench-python` | `8 200` | Run legacy Python concurrency smoke benchmark (`concurrency`, `reqs`) |
| `pixi run install-oha` | — | Optional workspace-local install of `oha` into gitignored `mpkgs/asgi/.tools/oha` |

## Runtime Notes

- **Untouched `crates/*` Backpressure & Prepared Scope Accounting:** The workspace crates `crates/effect` and `crates/effect_server` use non-blocking `try_checkout()` / `try_lock()` admission on prepared pools rather than blocking worker threads. Under simultaneous multi-thread contention, transient `MemoryError::Busy` signals surface as `503 Service Unavailable` (or empty-body `500` during `dispatch_native` child-cancellation/scope checkout) and succeed cleanly on retry without leaking slots. `asgi_bench` isolates each workload in a fresh `gateway` process and verifies `rust_active=0 driver_active=0 payload_active=0 cleanup_active=0` after every workload.
- **Opt-In Diagnostic Logging:** Set `ASGI_LOG_ERRORS=1` to print host-level `last_error` and `RunFramesUsage` diagnostics to `stderr` if a host terminates abnormally.
- **OS Signal Shutdown:** When `AsgiTokioConfig.install_os_signal_cancel` is enabled on Unix, `AsgiRustRuntime::create` resets `SIGINT` and `SIGTERM` to `SIG_DFL` before installing Tokio's signal listeners so pre-existing runtime handlers do not preempt graceful drain + `lifespan.shutdown`.
