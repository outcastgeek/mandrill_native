# `mpkgs/asgi` Benchmark Report

> Generated automatically by `mpkgs/asgi/rust/examples/asgi_bench.rs` via `pixi run bench-report`.

## Run Environment & Configuration

| Parameter | Value |
|---|---|
| Timestamp | `2026-12-10 20:00:37 UTC` |
| Platform / CPUs | `macos-aarch64` (10 logical CPUs) |
| Gateway flags | `--workers 2 --max-conns 32 --max-reqs 16` |
| Primary binary | `zig-out/bin/gateway-debug` (96.3 MB) |
| Comparison binary | `zig-out/bin/gateway-release` (75.9 MB) |
| Isolation & Teardown | Fresh `gateway` instance per workload; 100-req warmup; `SIGTERM` 0-leak `SHUTDOWN_OK` verified after every workload |

## Benchmark Results

### Side-by-Side Concurrent Throughput (`--concurrency 8`, `--reqs 10000`, `--ws-msgs 1000`)

| Workload | Debug (`-O0` / `dev`) RPS | ReleaseFast (`-O3` / `--release`) RPS | Speedup | Debug (`-O0` / `dev`) p50 (µs) | ReleaseFast (`-O3` / `--release`) p50 (µs) | Debug (`-O0` / `dev`) p99 (µs) | ReleaseFast (`-O3` / `--release`) p99 (µs) | 200 / 503 / 500 (opt) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `HTTP/1.1 KA /health` | 12250.9 | **44323.2** | **3.62x** | 625.0 | **178.0** | 1153.0 | 333.0 | 10000 / 0 / 0 |
| `HTTP/1.1 KA /owned` | 12129.4 | **43603.9** | **3.59x** | 630.0 | **183.0** | 1172.0 | 329.0 | 10000 / 0 / 0 |
| `HTTP/1.1 KA /ext` | 12041.1 | **43134.0** | **3.58x** | 638.0 | **184.0** | 1184.0 | 336.0 | 10000 / 0 / 0 |
| `HTTP/1.1 KA /echo 1KB` | 9646.5 | **36152.2** | **3.75x** | 787.0 | **219.0** | 1494.0 | 395.0 | 2500 / 0 / 0 |
| `HTTP/1.1 KA /cpu` | 3371.9 | **11505.2** | **3.41x** | 2312.0 | **674.0** | 2980.0 | 1039.0 | 625 / 0 / 0 |
| `HTTP/2 h2c /health` | 11088.1 | **41620.4** | **3.75x** | 701.0 | **185.0** | 1314.0 | 384.0 | 10000 / 0 / 0 |
| `WS duplex /ws` | 19236.8 | **27556.3** | **1.43x** | 49.0 | **32.0** | 108.0 | 88.0 | 1000 / 0 / 0 |
| **Suite Total / Peak RSS** | `3.87s` / `160.8 MB` | **`1.09s` / `149.1 MB`** | **3.56x** | — | — | — | — | 7/7 0-leak `SIGTERM` |

### Side-by-Side Uncontended Latency (`--concurrency 1`, `--reqs 2000`, `--ws-msgs 1000`)

| Workload | Debug (`-O0` / `dev`) RPS | ReleaseFast (`-O3` / `--release`) RPS | Speedup | Debug (`-O0` / `dev`) p50 (µs) | ReleaseFast (`-O3` / `--release`) p50 (µs) | Debug (`-O0` / `dev`) p99 (µs) | ReleaseFast (`-O3` / `--release`) p99 (µs) | 200 / 503 / 500 (opt) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `HTTP/1.1 KA /health` | 4321.0 | **16305.7** | **3.77x** | 205.0 | **53.0** | 516.0 | 134.0 | 2000 / 0 / 0 |
| `HTTP/1.1 KA /owned` | 4564.6 | **16943.0** | **3.71x** | 206.0 | **52.0** | 409.0 | 123.0 | 2000 / 0 / 0 |
| `HTTP/1.1 KA /ext` | 4826.8 | **12445.4** | **2.58x** | 197.0 | **53.0** | 336.0 | 280.0 | 2000 / 0 / 0 |
| `HTTP/1.1 KA /echo 1KB` | 3602.7 | **14015.1** | **3.89x** | 262.0 | **64.0** | 463.0 | 143.0 | 500 / 0 / 0 |
| `HTTP/1.1 KA /cpu` | 628.3 | **2352.1** | **3.74x** | 1546.0 | **417.0** | 2056.0 | 519.0 | 125 / 0 / 0 |
| `HTTP/2 h2c /health` | 10651.2 | **31810.8** | **2.99x** | 362.0 | **121.0** | 663.0 | 225.0 | 2000 / 0 / 0 |
| `WS duplex /ws` | 17557.2 | **28213.7** | **1.61x** | 52.0 | **30.0** | 109.0 | 108.0 | 1000 / 0 / 0 |
| **Suite Total / Peak RSS** | `1.90s` / `160.2 MB` | **`0.59s` / `148.5 MB`** | **3.22x** | — | — | — | — | 7/7 0-leak `SIGTERM` |

## Detailed Percentile Breakdowns

### Debug (`-O0` / `dev`) — Concurrency `8`, `10000` reqs/HTTP workload, `1000` WS frames

| Workload | Reqs | RPS | p50 (µs) | p90 (µs) | p95 (µs) | p99 (µs) | p99.9 (µs) | 200 | 503 | 500 | Other |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `HTTP/1.1 KA /health` | 10000 | 12250.9 | 625.0 | 907.0 | 1003.0 | 1153.0 | 1776.0 | 10000 | 0 | 0 | 0 |
| `HTTP/1.1 KA /owned` | 10000 | 12129.4 | 630.0 | 919.0 | 1015.0 | 1172.0 | 1543.0 | 10000 | 0 | 0 | 0 |
| `HTTP/1.1 KA /ext` | 10000 | 12041.1 | 638.0 | 933.0 | 1015.0 | 1184.0 | 1384.0 | 10000 | 0 | 0 | 0 |
| `HTTP/1.1 KA /echo 1KB` | 2500 | 9646.5 | 787.0 | 1147.0 | 1297.0 | 1494.0 | 3253.0 | 2500 | 0 | 0 | 0 |
| `HTTP/1.1 KA /cpu` | 625 | 3371.9 | 2312.0 | 2537.0 | 2634.0 | 2980.0 | 3464.0 | 625 | 0 | 0 | 0 |
| `HTTP/2 h2c /health` | 10000 | 11088.1 | 701.0 | 1040.0 | 1139.0 | 1314.0 | 1616.0 | 10000 | 0 | 0 | 0 |
| `WS duplex /ws` | 1000 | 19236.8 | 49.0 | 70.0 | 82.0 | 108.0 | 166.0 | 1000 | 0 | 0 | 0 |

- **Peak RSS:** `160.8 MB` | **Total elapsed:** `3.87s` | **Binary size:** `96.3 MB`
- **Teardown verification:** All 7 isolated workloads exited cleanly with `0` active slots across every segment (last: `SHUTDOWN_OK started=1 stopped=1 served=100 rust_active=0 driver_active=0 payload_active=0 cleanup_active=0`).

### ReleaseFast (`-O3` / `--release`) — Concurrency `8`, `10000` reqs/HTTP workload, `1000` WS frames

| Workload | Reqs | RPS | p50 (µs) | p90 (µs) | p95 (µs) | p99 (µs) | p99.9 (µs) | 200 | 503 | 500 | Other |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `HTTP/1.1 KA /health` | 10000 | 44323.2 | 178.0 | 258.0 | 281.0 | 333.0 | 400.0 | 10000 | 0 | 0 | 0 |
| `HTTP/1.1 KA /owned` | 10000 | 43603.9 | 183.0 | 258.0 | 281.0 | 329.0 | 401.0 | 10000 | 0 | 0 | 0 |
| `HTTP/1.1 KA /ext` | 10000 | 43134.0 | 184.0 | 263.0 | 285.0 | 336.0 | 396.0 | 10000 | 0 | 0 | 0 |
| `HTTP/1.1 KA /echo 1KB` | 2500 | 36152.2 | 219.0 | 310.0 | 341.0 | 395.0 | 459.0 | 2500 | 0 | 0 | 0 |
| `HTTP/1.1 KA /cpu` | 625 | 11505.2 | 674.0 | 764.0 | 812.0 | 1039.0 | 1139.0 | 625 | 0 | 0 | 0 |
| `HTTP/2 h2c /health` | 10000 | 41620.4 | 185.0 | 281.0 | 310.0 | 384.0 | 931.0 | 10000 | 0 | 0 | 0 |
| `WS duplex /ws` | 1000 | 27556.3 | 32.0 | 50.0 | 60.0 | 88.0 | 117.0 | 1000 | 0 | 0 | 0 |

- **Peak RSS:** `149.1 MB` | **Total elapsed:** `1.09s` | **Binary size:** `75.9 MB`
- **Teardown verification:** All 7 isolated workloads exited cleanly with `0` active slots across every segment (last: `SHUTDOWN_OK started=1 stopped=1 served=100 rust_active=0 driver_active=0 payload_active=0 cleanup_active=0`).

### ReleaseFast (`-O3` / `--release`) — Concurrency `1`, `2000` reqs/HTTP workload, `1000` WS frames

| Workload | Reqs | RPS | p50 (µs) | p90 (µs) | p95 (µs) | p99 (µs) | p99.9 (µs) | 200 | 503 | 500 | Other |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `HTTP/1.1 KA /health` | 2000 | 16305.7 | 53.0 | 86.0 | 100.0 | 134.0 | 181.0 | 2000 | 0 | 0 | 0 |
| `HTTP/1.1 KA /owned` | 2000 | 16943.0 | 52.0 | 81.0 | 93.0 | 123.0 | 164.0 | 2000 | 0 | 0 | 0 |
| `HTTP/1.1 KA /ext` | 2000 | 12445.4 | 53.0 | 87.0 | 101.0 | 280.0 | 4177.0 | 2000 | 0 | 0 | 0 |
| `HTTP/1.1 KA /echo 1KB` | 500 | 14015.1 | 64.0 | 94.0 | 106.0 | 143.0 | 183.0 | 500 | 0 | 0 | 0 |
| `HTTP/1.1 KA /cpu` | 125 | 2352.1 | 417.0 | 466.0 | 500.0 | 519.0 | 593.0 | 125 | 0 | 0 | 0 |
| `HTTP/2 h2c /health` | 2000 | 31810.8 | 121.0 | 170.0 | 185.0 | 225.0 | 270.0 | 2000 | 0 | 0 | 0 |
| `WS duplex /ws` | 1000 | 28213.7 | 30.0 | 54.0 | 64.0 | 108.0 | 391.0 | 1000 | 0 | 0 | 0 |

- **Peak RSS:** `148.5 MB` | **Total elapsed:** `0.59s` | **Binary size:** `75.9 MB`
- **Teardown verification:** All 7 isolated workloads exited cleanly with `0` active slots across every segment (last: `SHUTDOWN_OK started=1 stopped=1 served=100 rust_active=0 driver_active=0 payload_active=0 cleanup_active=0`).

## Methodology & Architecture Notes

- **Workloads:** `/health` (1-FFI `fast_sync` static reply), `/owned` (1-FFI `fast_sync` zero-copy Mojo `AsgiPayloadSegment` -> `Bytes::from_owner`), `/ext` (1-FFI `fast_sync` reading Rust `AsgiExtensionHook` scope projection), `/echo` (async full-duplex streaming 1 KB POST via `Effect` + `AsgiForeignBytes`), `/cpu` (off-loop `asgi_tokio_blocking` 250k-iteration FNV-1a workload), `HTTP/2 h2c /health` (4 multiplexed HTTP/2 connections), and `WS duplex /ws` (RFC 6455 alternating UTF-8 text & binary echo).
- **Architecture Notes:** HTTP workloads execute through `crates/effect_server::PreparedServer`'s hookless direct fast-dispatch path (zero per-request bridge fibers/watch channels), O(1) rotating-cursor per-slot nonblocking prepared registries (zero global registry locks), and `crates/effect`'s O(1) ping-pong scope drain and thread-local destruction queues, bridged into Mojo via 1-FFI `fast_sync` (`BorrowedScope` + `AsgiQuickReply`) for synchronous routes and full `Effect[A, E, R]` streaming/off-loop primitives for `/echo`, `/cpu`, and WebSocket `/ws`.
- **Regenerating this report:** Run `pixi run bench-report` from `mpkgs/asgi/` (or `pixi run --manifest-path mpkgs/asgi/pixi.toml bench-report` from the repository root).

