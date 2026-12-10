# Verification, Conformance & Benchmarking Guide

`mpkgs/asgi` is verified across five complementary layers — every layer is exposed through one-command Pixi tasks in [pixi.toml](../pixi.toml).

## Verification Layers

| Layer | Pixi Task(s) | What It Proves |
|---|---|---|
| **1. Mojo Compile & Negative Fixtures** | `pixi run check-sources`, `pixi run check-examples`, `pixi run check-negative` | All positive tests & modular `examples/gateway/` compile cleanly in `Debug` and `ReleaseFast`; all 12 compile-fail negative fixtures under [tests/unit/negative/](../tests/unit/negative/) fail with exit code `1`. |
| **2. Rust Lint & Core Bridge Suite** | `pixi run test-rust-clippy`, `pixi run test-rust-core` | 0 clippy warnings across both `mpkgs/asgi/rust` and `mpkgs/asgi/rust_program_allocator`; verified demand/budget enforcement, zero-copy `MojoBytesOwner`, disjoint partition reclamation, `effect_tokio` sleep/blocking/outer runner, and live TCP streaming/WS/Lifespan ([asgi_core_tests.rs](../rust/tests/asgi_core_tests.rs)). |
| **3. Rust ASGI 3.0 Wire Conformance** | `pixi run test-rust-conformance` | Exercises normative HTTP 2.4, WebSocket 2.4, and Lifespan 2.0 clauses over real workspace-cached protocol clients ([asgi_conformance_tests.rs](../rust/tests/asgi_conformance_tests.rs)): `hyper` HTTP/1.1 (`HEAD`, `204`/`205`/`304`, arbitrary `PROPFIND`, trailers, illegal C-ABI state transitions), `h2` HTTP/2 (4-stream multiplexing, H2 trailers, mid-stream `RST_STREAM` -> `vtable.cancel`), `tokio-tungstenite` WS (subprotocols, extra accept headers, multi-byte UTF-8 text, binary, UTF-8 close reason, `403` deny), `tokio::io::duplex` (1-byte fragmentation + half-close) + `tower::ServiceExt::oneshot` (`WsUpgradeLayer`), and Lifespan `startup.failed` + unsupported fallback. |
| **4. Compiled Mojo Runtime Suites** | `pixi run test-mojo` (`test-memory-isolation`, `test-policy-exits`, `test-with-host`, `test-conformance`) | End-to-end compiled Mojo 1.3 + Rust binaries proving disjoint segment isolation, `AsgiPolicy` expected-error/defect/refusal handling, `AsgiServer.with_host` streaming/drain, and full ASGI 3.0 Mojo conformance (UTF-8 paths/WS text/close reasons, all `AsgiScope` fields, 20-header `HeaderBuf[32]`, exact 1-FFI `fast_sync` hit counts, 0 leaked slots). |
| **5. Black-Box Python Protocol Suite** | `pixi run test-validation`, `pixi run test-validation-release` | Runs [test_asgi_server.py](../tests/validation/test_asgi_server.py) against BOTH `gateway-debug` and `gateway-release` over real loopback TCP: HTTP/1.1 keep-alive/pipelining/fragmentation, 256 KB binary chunked echo + trailers, `/owned`, `/cpu`, `/sleep`, `/ext`, `/error` (`422`), `/defect` (`500`), malformed/slow-reader/disconnect handling, HTTP/2 `h2c` multiplexing, WS duplex + `403` deny, `/memory` telemetry, and `SIGTERM` 0-leak `SHUTDOWN_OK`. |
| **6. Native C-ABI Static & Shared Packaging** | `pixi run check-native` | Builds portable `dist/mojo/asgi.mojoc`, static & shared libraries, `libasgi_server.a`, optional `libasgi_rust_program_allocator.a`, and runs both static and shared C-ABI consumer link checks through root [build.zig](../../../build.zig). |

Run the entire suite in one command from `mpkgs/asgi/`:

```bash
pixi run test
```

## Benchmarking & Automated Report Generation

The workspace-native Release Rust load generator ([rust/examples/asgi_bench.rs](../rust/examples/asgi_bench.rs)) uses only workspace-cached crates (`tokio`, `hyper`, `hyper-util`, `tokio-tungstenite`) and drives 7 workloads across HTTP/1.1 Keep-Alive, HTTP/2 `h2c`, and WebSocket duplex echo, spawning an isolated fresh `gateway` per workload and asserting 0-leak `SIGTERM` teardown after every workload.

```bash
# Benchmark Debug or ReleaseFast individually
pixi run bench-debug
pixi run bench-release

# Run side-by-side Debug vs ReleaseFast (concurrency 8 + uncontended concurrency 1)
# and regenerate docs/benchmarks/README.md automatically
pixi run bench-report

# Optional: install oha locally into gitignored mpkgs/asgi/.tools/oha for external CLI cross-checks
pixi run install-oha
```

Latest generated benchmark results live in [docs/benchmarks/README.md](benchmarks/README.md).

## Role & Limits of Formal Verification (`Verus`)

`verus-lang/verus` is a static SMT (Z3) verifier for a subset of Rust — not an FFI execution or wire-protocol harness. Across `extern "C"`, Verus treats compiled Mojo callbacks (`AsgiAppVTable`) as unverified axioms (`#[verifier::external_body]`), and it does not verify async `tokio`/`hyper`/`axum`/`effect_server` runtimes. Consequently, `mpkgs/asgi` proves end-to-end FFI and wire compliance via the live `hyper`/`h2`/`tokio-tungstenite`/`tokio::io::duplex` wire conformance suites, Mojo compile-fail negative tests, and strict zero-leak segment accounting, while keeping pure Rust state-machine/budget math cleanly separated should optional static Verus proofs ever be desired in the future.
