# `mpkgs/asgi` — Derived Mojo 1.3 Effect ASGI 3.0 Library

A pure-native **ASGI 3.0** (`http`, `websocket`, `lifespan`) library for **Mojo 1.3** built as a derived Effect library on top of `mpkgs/effect` and hosted on the untouched Rust workspace crates (`crates/effect`, `crates/effect_tokio`, `crates/effect_server`, `crates/native_interop`).

## Architecture Highlights

- **Universal `Effect[A, E, R]` Signature:** Every ASGI server lifecycle (`AsgiServer[E, R].with_host`, `AsgiServer[E, R].run`), receive/send operation, streaming loop (`effect.core.iteration.iterate`), Tokio timer (`asgi_tokio_sleep`), and blocking pool call (`asgi_tokio_blocking`) preserves `Effect[A, E, R]`. `R` is a composable bag of requirements (`HasMemory`, `HasCancellation`, `HasTokioRuntime`, `HasAsgiHostMemory`, `HasAsgiPayloadMemory`, `HasAsgiRequest`, `HasAsgiRequestBinding`, plus consumer services).
- **100% Consumer-Owned Dedicated Memory Segments:** The consumer program creates ONE whole-program `MemoryPlan` (e.g., 512 MB) and carves physically disjoint `Region[Tag]` segments (e.g., 128 MB exclusively for Rust + Tokio + Effect server, internally split into 7 physically disjoint partitions: `asgi.host.meta`, `asgi.host.tokio`, `asgi.host.requests`, `asgi.host.bodies`, `asgi.host.websocket`, `asgi.bridge`, and optional `asgi.host.process`; remaining 384 MB across `AsgiDriverSegment`, `AsgiPayloadSegment`, `AsgiCleanupSegment`, `ComputeSegment`, and `AppDomainSegment`). Zero library defaults, zero cross-segment cannibalization, and zero `#[global_allocator]` in `mpkgs/asgi/rust`.
- **Heavy Mojo 1.3 `comptime` Pit-of-Success Guarantees:**
  - `MemoryBudgetBlueprint`: compile-time proof of segment sums, alignments, pairwise non-aliasing tags, Rust sub-partition bounds, and `RawEffectOperation` slot-layout sufficiency.
  - Linear/affine `deinit self` typestate (`HttpResponseHandle[phase, has_trailers, body_allowed]`, `WsSessionHandle[phase]`, `LifespanHandle[phase]`) making double-start, body-after-finish, body-on-204/304, undeclared trailers, and WS-before-accept impossible to compile.
  - `StaticHeader`, `HttpStatus`, `BodyStatus`, `StaticMethod`, `ProtocolSpec`, `StaticRouteTable`, and paired Rust/Mojo C-ABI `size_of`/`align_of` locks.
- **Zero-Copy Across Mojo <-> Rust:**
  - Outbound `StaticString` -> `Bytes::from_static` (0 copies).
  - Outbound Mojo `RegionAllocation` (`AsgiPayloadSegment`) -> `MojoBytesOwner` (`Bytes::from_owner`) -> reclaimed automatically when Hyper drops the socket buffer (0 copies).
  - Inbound HTTP/WebSocket frames -> `AsgiForeignBytes` leased from `asgi.bridge` -> zero-copy inspect or passthrough, reclaimed on `AsgiBytes.__deinit__` (0 copies).
- **0% Idle CPU Execution:** `asgi.run_effect` / `asgi.run_effect_exit` drive outer `Effect[A, E, R]` programs directly on `effect_tokio::RuntimeOwner::block_on` via `ReturnWaker` <-> `WakeBridge` with zero spin loops and zero Mojo coroutine frames.
- **Clean Extension Seams:** `asgi_server_core` (`rlib`) exposes `AsgiExtensionHook` and Mojo exposes `AsgiExtensions` + `AsgiScope.find_extension` so sibling derived packages (`mpkgs/effect_server_web`, `mpkgs/effect_server_identity`, `mpkgs/effect_otel`, `mpkgs/effect_sql`) compose cleanly without modifying `mpkgs/asgi` or `crates/*`.

## Building & Testing (Zig + Cargo + Mojo 1.3)

All build steps run through Zig (`>= 0.17.1`) and the pinned Mojo 1.3 toolchain (`mojo == 1.3.0.dev2026120405`, `max-core == 26.8.0.dev2026120405`):

```bash
# Precompile portable Mojo packages (effect.mojoc + asgi.mojoc)
zig build -p dist packages -Dlibrary=effect
zig build -p dist packages -Dlibrary=asgi

# Build native static & shared libraries + Rust archives + C-ABI consumer checks
zig build -p dist libraries shared-libraries asgi-server-backend asgi-program-allocator \
  check-libraries-static check-libraries-shared -Dlibrary=asgi -Dtarget-name=macos-arm64

# Run Rust server core clippy & tests
cargo clippy --offline --manifest-path mpkgs/asgi/rust/Cargo.toml --all-targets
cargo test --offline --manifest-path mpkgs/asgi/rust/Cargo.toml

# Run compile-fail negative tests, unit tests, and gateway example (from mpkgs/asgi)
zig build check-sources check-examples check-negative build-unit-tests build-gateway
./zig-out/bin/test_memory_isolation
./zig-out/bin/test_policy_exits
./zig-out/bin/test_with_host

# Run Python black-box protocol validation & benchmark against the 512 MB gateway
python3 tests/validation/test_asgi_server.py zig-out/bin/gateway
python3 tests/validation/benchmark.py zig-out/bin/gateway 8 200
```

## Runtime Notes

- **Untouched `crates/*` Backpressure Semantics:** The workspace crates `crates/effect` and `crates/effect_server` perform non-blocking `try_checkout()` / `try_lock()` admission on prepared request/scope pools rather than spin-waiting on worker threads. Under simultaneous multi-thread burst contention, transient `MemoryError::Busy` signals surface as `503 Service Unavailable` (or empty-body `500` when `PreparedScopePool::checkout` contends during `dispatch_native`) and succeed cleanly on retry without leaking slots or blocking worker threads.
- **OS Signal Shutdown:** When `AsgiTokioConfig.install_os_signal_cancel` is enabled on Unix, `AsgiRustRuntime::create` resets `SIGINT` and `SIGTERM` to `SIG_DFL` before installing Tokio's signal listeners so pre-existing runtime handlers do not preempt graceful drain + `lifespan.shutdown`.

See [examples/gateway.mojo](examples/gateway.mojo) for a complete 512 MB consumer program and [tests/validation/test_asgi_server.py](tests/validation/test_asgi_server.py) for the end-to-end black-box validation suite.
