# `mpkgs/effect_otel`

OpenTelemetry 0.32 traces, metrics, logs, W3C propagation, ordered provider lifecycle, and optional ASGI `RequestHooks` integration for `mpkgs/effect` in Mojo 1.3.

Wraps untouched `crates/effect_otel` (`opentelemetry 0.32.0`, `opentelemetry_sdk 0.32.1`, `tracing-opentelemetry 0.33.0`, `opentelemetry-appender-tracing 0.32.0`) through a standalone Rust bridge (`mpkgs/effect_otel/rust`, `crate-type = ["rlib", "staticlib"]`, zero `#[global_allocator]`).

## Memory Ownership & Demand Breakdown

`mpkgs/effect_otel` contains **zero library-chosen default memory budgets**. Every consumer:

1. Declares its explicit `OtelCapacity` (or compile-time checked `StaticOtelCapacity[...]`) and `OtelExportLimits` (or `StaticBatchLimits[...]`).
2. Queries exact physical lower-bound floors via `query_otel_demand(capacity)`, which delegates to untouched `crates/effect_otel` demand calculators across 6 disjoint sub-partitions inside the consumer's dedicated `Region[OtelSeg]`:

| Sub-partition | Untouched `crates/effect_otel` / `effect` Demand Source |
| :--- | :--- |
| `otel.signals` | `PreparedOtelSignalCapacity::storage_bytes()` + regional `OtelSpanTable` |
| `otel.metrics` | `PreparedOtelMetricCapacity::storage_bytes(descriptors, series_per_descriptor)` |
| `otel.carriers` | `PreparedPropagationCapacity::storage_bytes()` + 4 carrier control frames |
| `otel.export` | `PreparedExportCapacity::storage_bytes_with_callbacks::<Encode, Send>()` |
| `otel.lifecycle` | `PreparedProviderLifecycle::storage_bytes(observers)` + controls `FramePool` + `PreparedDiagnostics` + bootstrap `TracingStorage` |
| `otel.shutdown` | `PreparedShutdownWorkers::storage_bytes(1, workers)` + `PreparedPanicPool(7)` (`PARKED_SHUTDOWN_PANICS`) + `ShutdownDiagnostics` |

3. Carves `Region[OtelSeg]` inside its single root `MemoryPlan` and passes its `RegionAllocator` + `control_memory` to `OtelProviders.prepare(...)` or `OtelProviders.with_prepared(...)`.

### Honest Residual Native Heap Boundary

All Effect-controlled state (span table, redaction buffers, metric registry/drafts, W3C propagation carriers with `clear_zeroed()` on drop, `PreparedExport` buffers, lifecycle controls, diagnostics, panic pool, and shutdown worker handoff state) is funded inside `Region[OtelSeg]`. Native OpenTelemetry SDK internals (`opentelemetry_sdk` exporter queues, batch worker threads, and `tracing_subscriber` span maps) remain on the process allocator, bounded by `OtelExportLimits` (`PreparedProviderLimits` / `CheckedProcessor` / `BatchSpanProcessor` / `BatchLogProcessor` / `PeriodicReader` / `Stream` cardinality).

## Standalone Mode vs. ASGI Mode

- **Standalone (`default` Rust features — zero HTTP/ASGI/Tokio):**
  - Links only `libeffect_otel_bridge.a`.
  - Provides `OtelProviders`, `PreparedOwnedProviders`, `OtelBackend`, `OtelTracingAdapter(Tracing)`, `OtelLoggingAdapter(Logging)`, `OtelMetricRecorder(MetricRecorder)` (all 9 `NativeInstrumentKind` variants + `StaticMetricSpec` OTel 0.32 compile-time validator), `Propagation` (`extract_w3c` / `inject_w3c`), and `Otel` `Effect` combinators (`span`, `current_context`, `envelope`, `with_baggage`, `tag*`, `attribute`, `event*`, `status`, `link`, `record_metric`, `count`, `log`).
  - Provider shutdown runs on dedicated `PreparedShutdownWorkers` (independent of any Tokio pool) in strict `Logs -> Traces -> Metrics` flush and shutdown order.

- **ASGI Integration (`--features server` bundled via `rust.addBundle`):**
  - Bundles `asgi-server-core` (`features = ["otel"]`), `effect-otel-mojo-bridge` (`features = ["server"]`), and `effect-tracing-mojo-bridge` into **one** deduplicated staticlib (zero duplicate Rust `std` symbols, shared `TypeId` across `AsgiBridgeEnv` and `OtelBackend`).
  - `install_otel_hook(extensions, providers)` installs untouched `effect_otel::server::RequestHooks<AsgiBridgeError, AsgiBridgeEnv>::install` and `AsgiExtensionList::set_otel_backend(...)`, projecting W3C `trace_id`, `span_id`, `parent_span_id`, `trace_flags`, and a borrowed `OtelContext` handle into `AsgiScope.find_extension(EXT_OTEL_CONTEXT)` across all 3 dispatch tiers (`fast_sync`, sync `Effect`, streaming/WS).
  - Always drain and destroy `AsgiServer` **before** calling `providers.close()`.

## Verification Commands

```bash
# Rust formatting, clippy, and unit/ASGI tests (from repo root)
cargo fmt --manifest-path mpkgs/effect_otel/rust/Cargo.toml --check
cargo clippy --offline --manifest-path mpkgs/effect_otel/rust/Cargo.toml --all-targets -- -D warnings
cargo clippy --offline --manifest-path mpkgs/effect_otel/rust/Cargo.toml --features server --all-targets -- -D warnings
cargo test --offline --manifest-path mpkgs/effect_otel/rust/Cargo.toml
cargo test --offline --manifest-path mpkgs/effect_otel/rust/Cargo.toml --features server

# Mojo package, compile checks, compile-fail negative tests, and runnable test binaries (inside mpkgs/effect_otel)
pixi run --manifest-path ../effect/pixi.toml zig build -j1 package check-sources check-negative build-unit-tests
pixi run --manifest-path ../effect/pixi.toml zig build -j1 -Doptimize=ReleaseFast package check-sources check-negative build-unit-tests
./zig-out/bin/test_otel_runtime
./zig-out/bin/test_otel_asgi
```
