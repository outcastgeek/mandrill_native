# `mpkgs/effect_tracing` — Derived Mojo 1.3 Effect Tracing Library

A derived **Mojo 1.3** telemetry package wrapping the untouched workspace crate [`crates/effect_tracing`](../../crates/effect_tracing) through a zero-HTTP Rust FFI bridge (`effect-tracing-mojo-bridge`, `rlib` + `staticlib`).

`mpkgs/effect_tracing` imports **`effect` only** (zero HTTP/ASGI dependencies) and implements `mpkgs/effect`'s existing `Tracing` and `Logging` traits so consumers construct genuine `effect.Tracer[RustTracingAdapter]` and `effect.Logger[RustLoggingAdapter]` services inside a consumer-owned `Region[TracingSeg]` memory segment.

## Key Invariants

- **Whole-Program Consumer-Owned Memory (`Region[TracingSeg]`):** Zero hidden root `MemoryPlan`, zero hardcoded default capacities, and zero `#[global_allocator]` in the library crate. `query_tracing_demand()` delegates directly to untouched `PreparedTracingCapacity::storage_bytes()`, `FramePool::storage_bytes()`, and `plan_layout_in_mojo()`.
- **Zero Global Heap Allocations on the Hot Path:** `effect_tracing_span_start`, `effect_tracing_span_finish`, and `effect_tracing_log_emit` cross the C-ABI in a single call with packed `[key_len: usize][key][val_len: usize][val]` annotations and execute with `0` global heap allocations under a non-allocating subscriber.
- **No Global Subscriber Installation:** `tracing::dispatcher::with_default` is scoped strictly per synchronous FFI call; preserves `LiveSpan` drop order (`native: tracing::Span` drops before `_retirement`).
- **Composable with `mpkgs/effect_otel`:** Rust consumers access `TracingBridgeHandle::backend(&self) -> &TracingBackend` and `TracingBridgeHandle::from_dispatch(...)`, and Mojo consumers pass a custom `*const tracing::Dispatch` via `RustTracingBackend.prepare_with_dispatch(...)`.

## Package Layout

| Path | Responsibility |
|---|---|
| `effect_tracing/errors.mojo` | `TracingError` mapping C-ABI status and `MemoryError` facts into `Defect` |
| `effect_tracing/config.mojo` | `TracingCapacity`, `TracingSegmentBudget`, compile-time `StaticTracingCapacity[...]` |
| `effect_tracing/ffi.mojo` | C-ABI structs, `comptime assert` layout locks, thin `external_call` bindings |
| `effect_tracing/demand.mojo` | `TracingDemand` and `query_tracing_demand()` |
| `effect_tracing/capabilities.mojo` | `HasTracingMemory(HasMemory)` capability trait for universal `Effect[A, E, R]` |
| `effect_tracing/backend.mojo` | `RustTracingBackend`, `RustTracingAdapter` (`Tracing`), `RustLoggingAdapter` (`Logging`), `with_tracing_span` |
| `include/effect_tracing_bridge.h` | C-ABI header matching `rust/src/abi.rs` and `effect_tracing/ffi.mojo` |
| `rust/` | Standalone Cargo crate `effect-tracing-mojo-bridge` (`rlib` + `staticlib`, zero HTTP deps) |
| `tests/unit/` | Compiled Mojo runtime suite + Mojo 1.3 compile-fail negative fixtures |

## Quick Start

```bash
cd mpkgs/effect_tracing

# Compile checks, compile-fail negative fixtures, and strict Rust clippy
pixi run check

# Complete verification (Rust release tests incl. 0-alloc hot-path proof + compiled Mojo runtime tests)
pixi run test
```
