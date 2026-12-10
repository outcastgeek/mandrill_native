# `mpkgs/asgi` Benchmark Report

> Generated automatically by `mpkgs/asgi/rust/examples/asgi_bench.rs` via `pixi run bench-report`.

## Run Environment & Configuration

| Parameter | Value |
|---|---|
| Timestamp | `2026-12-10 11:38:23 UTC` |
| Platform / CPUs | `macos-aarch64` (10 logical CPUs) |
| Gateway flags | `--workers 2 --max-conns 32 --max-reqs 16` |
| Primary binary | `mpkgs/asgi/zig-out/bin/gateway-debug` (97.4 MB) |
| Comparison binary | `mpkgs/asgi/zig-out/bin/gateway-release` (76.5 MB) |
| Static archive `libasgi_server.a` | Debug `470.2 MB` -> ReleaseFast `88.3 MB` (5.32x smaller) |
| Isolation & Teardown | Fresh `gateway` instance per workload; 100-req warmup; `SIGTERM` 0-leak `SHUTDOWN_OK` verified after every workload |

## Benchmark Results

### Side-by-Side Concurrent Throughput (`--concurrency 8`, `--reqs 10000`, `--ws-msgs 1000`)

| Workload | Debug (`-O0` / `dev`) RPS | ReleaseFast (`-O3` / `--release`) RPS | Speedup | Debug (`-O0` / `dev`) p50 (µs) | ReleaseFast (`-O3` / `--release`) p50 (µs) | Debug (`-O0` / `dev`) p99 (µs) | ReleaseFast (`-O3` / `--release`) p99 (µs) | 200 / 503 / 500 (opt) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `HTTP/1.1 KA /health` | 11346.3 | **36925.0** | **3.25x** | 684.0 | **200.0** | 1221.0 | 656.0 | 10000 / 0 / 0 |
| `HTTP/1.1 KA /owned` | 5428.2 | **26543.9** | **4.89x** | 1466.0 | **297.0** | 2432.0 | 512.0 | 10000 / 0 / 0 |
| `HTTP/1.1 KA /ext` | 5523.7 | **26035.6** | **4.71x** | 1444.0 | **300.0** | 2285.0 | 532.0 | 10000 / 0 / 0 |
| `HTTP/1.1 KA /echo 1KB` | 7988.6 | **25971.9** | **3.25x** | 984.0 | **299.0** | 1627.0 | 574.0 | 2500 / 0 / 0 |
| `HTTP/1.1 KA /cpu` | 3442.0 | **11691.1** | **3.40x** | 2294.0 | **674.0** | 2760.0 | 825.0 | 625 / 0 / 0 |
| `HTTP/2 h2c /health` | 10601.3 | **42157.2** | **3.98x** | 734.0 | **184.0** | 1377.0 | 356.0 | 10000 / 0 / 0 |
| `WS duplex /ws` | 13580.5 | **22885.5** | **1.69x** | 72.0 | **41.0** | 126.0 | 90.0 | 1000 / 0 / 0 |
| **Suite Total / Peak RSS** | `6.05s` / `160.3 MB` | **`1.46s` / `149.0 MB`** | **4.13x** | — | — | — | — | 7/7 0-leak `SIGTERM` |

### Side-by-Side Uncontended Latency (`--concurrency 1`, `--reqs 2000`, `--ws-msgs 1000`)

| Workload | Debug (`-O0` / `dev`) RPS | ReleaseFast (`-O3` / `--release`) RPS | Speedup | Debug (`-O0` / `dev`) p50 (µs) | ReleaseFast (`-O3` / `--release`) p50 (µs) | Debug (`-O0` / `dev`) p99 (µs) | ReleaseFast (`-O3` / `--release`) p99 (µs) | 200 / 503 / 500 (opt) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `HTTP/1.1 KA /health` | 4527.2 | **16823.3** | **3.72x** | 213.0 | **52.0** | 332.0 | 116.0 | 2000 / 0 / 0 |
| `HTTP/1.1 KA /owned` | 2889.8 | **13008.8** | **4.50x** | 336.0 | **71.0** | 491.0 | 132.0 | 2000 / 0 / 0 |
| `HTTP/1.1 KA /ext` | 2702.8 | **12941.7** | **4.79x** | 355.0 | **71.0** | 520.0 | 143.0 | 2000 / 0 / 0 |
| `HTTP/1.1 KA /echo 1KB` | 2852.8 | **13070.4** | **4.58x** | 332.0 | **70.0** | 553.0 | 145.0 | 500 / 0 / 0 |
| `HTTP/1.1 KA /cpu` | 589.6 | **2231.6** | **3.78x** | 1675.0 | **438.0** | 2012.0 | 544.0 | 125 / 0 / 0 |
| `HTTP/2 h2c /health` | 10199.7 | **32322.0** | **3.17x** | 381.0 | **120.0** | 609.0 | 218.0 | 2000 / 0 / 0 |
| `WS duplex /ws` | 13242.6 | **22662.6** | **1.71x** | 73.0 | **42.0** | 129.0 | 87.0 | 1000 / 0 / 0 |
| **Suite Total / Peak RSS** | `2.53s` / `160.0 MB` | **`0.63s` / `148.5 MB`** | **4.04x** | — | — | — | — | 7/7 0-leak `SIGTERM` |

## Detailed Percentile Breakdowns

### Debug (`-O0` / `dev`) — Concurrency `8`, `10000` reqs/HTTP workload, `1000` WS frames

| Workload | Reqs | RPS | p50 (µs) | p90 (µs) | p95 (µs) | p99 (µs) | p99.9 (µs) | 200 | 503 | 500 | Other |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `HTTP/1.1 KA /health` | 10000 | 11346.3 | 684.0 | 956.0 | 1057.0 | 1221.0 | 1350.0 | 10000 | 0 | 0 | 0 |
| `HTTP/1.1 KA /owned` | 10000 | 5428.2 | 1466.0 | 1915.0 | 2052.0 | 2432.0 | 2718.0 | 10000 | 0 | 0 | 0 |
| `HTTP/1.1 KA /ext` | 10000 | 5523.7 | 1444.0 | 1883.0 | 2005.0 | 2285.0 | 2576.0 | 10000 | 0 | 0 | 0 |
| `HTTP/1.1 KA /echo 1KB` | 2500 | 7988.6 | 984.0 | 1327.0 | 1427.0 | 1627.0 | 1865.0 | 2500 | 0 | 0 | 0 |
| `HTTP/1.1 KA /cpu` | 625 | 3442.0 | 2294.0 | 2438.0 | 2504.0 | 2760.0 | 3550.0 | 625 | 0 | 0 | 0 |
| `HTTP/2 h2c /health` | 10000 | 10601.3 | 734.0 | 1081.0 | 1194.0 | 1377.0 | 1557.0 | 10000 | 0 | 0 | 0 |
| `WS duplex /ws` | 1000 | 13580.5 | 72.0 | 93.0 | 100.0 | 126.0 | 144.0 | 1000 | 0 | 0 | 0 |

- **Peak RSS:** `160.3 MB` | **Total elapsed:** `6.05s` | **Binary size:** `97.4 MB`
- **Teardown verification:** All 7 isolated workloads exited cleanly with `0` active slots across every segment (last: `SHUTDOWN_OK started=1 stopped=1 served=100 rust_active=0 driver_active=0 payload_active=0 cleanup_active=0`).

### ReleaseFast (`-O3` / `--release`) — Concurrency `8`, `10000` reqs/HTTP workload, `1000` WS frames

| Workload | Reqs | RPS | p50 (µs) | p90 (µs) | p95 (µs) | p99 (µs) | p99.9 (µs) | 200 | 503 | 500 | Other |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `HTTP/1.1 KA /health` | 10000 | 36925.0 | 200.0 | 299.0 | 368.0 | 656.0 | 1450.0 | 10000 | 0 | 0 | 0 |
| `HTTP/1.1 KA /owned` | 10000 | 26543.9 | 297.0 | 406.0 | 443.0 | 512.0 | 614.0 | 10000 | 0 | 0 | 0 |
| `HTTP/1.1 KA /ext` | 10000 | 26035.6 | 300.0 | 409.0 | 447.0 | 532.0 | 2366.0 | 10000 | 0 | 0 | 0 |
| `HTTP/1.1 KA /echo 1KB` | 2500 | 25971.9 | 299.0 | 459.0 | 504.0 | 574.0 | 667.0 | 2500 | 0 | 0 | 0 |
| `HTTP/1.1 KA /cpu` | 625 | 11691.1 | 674.0 | 726.0 | 750.0 | 825.0 | 985.0 | 625 | 0 | 0 | 0 |
| `HTTP/2 h2c /health` | 10000 | 42157.2 | 184.0 | 278.0 | 305.0 | 356.0 | 422.0 | 10000 | 0 | 0 | 0 |
| `WS duplex /ws` | 1000 | 22885.5 | 41.0 | 57.0 | 67.0 | 90.0 | 107.0 | 1000 | 0 | 0 | 0 |

- **Peak RSS:** `149.0 MB` | **Total elapsed:** `1.46s` | **Binary size:** `76.5 MB`
- **Teardown verification:** All 7 isolated workloads exited cleanly with `0` active slots across every segment (last: `SHUTDOWN_OK started=1 stopped=1 served=100 rust_active=0 driver_active=0 payload_active=0 cleanup_active=0`).

### ReleaseFast (`-O3` / `--release`) — Concurrency `1`, `2000` reqs/HTTP workload, `1000` WS frames

| Workload | Reqs | RPS | p50 (µs) | p90 (µs) | p95 (µs) | p99 (µs) | p99.9 (µs) | 200 | 503 | 500 | Other |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `HTTP/1.1 KA /health` | 2000 | 16823.3 | 52.0 | 81.0 | 94.0 | 116.0 | 141.0 | 2000 | 0 | 0 | 0 |
| `HTTP/1.1 KA /owned` | 2000 | 13008.8 | 71.0 | 99.0 | 111.0 | 132.0 | 165.0 | 2000 | 0 | 0 | 0 |
| `HTTP/1.1 KA /ext` | 2000 | 12941.7 | 71.0 | 102.0 | 115.0 | 143.0 | 175.0 | 2000 | 0 | 0 | 0 |
| `HTTP/1.1 KA /echo 1KB` | 500 | 13070.4 | 70.0 | 98.0 | 115.0 | 145.0 | 235.0 | 500 | 0 | 0 | 0 |
| `HTTP/1.1 KA /cpu` | 125 | 2231.6 | 438.0 | 493.0 | 514.0 | 544.0 | 807.0 | 125 | 0 | 0 | 0 |
| `HTTP/2 h2c /health` | 2000 | 32322.0 | 120.0 | 167.0 | 184.0 | 218.0 | 252.0 | 2000 | 0 | 0 | 0 |
| `WS duplex /ws` | 1000 | 22662.6 | 42.0 | 57.0 | 66.0 | 87.0 | 102.0 | 1000 | 0 | 0 | 0 |

- **Peak RSS:** `148.5 MB` | **Total elapsed:** `0.63s` | **Binary size:** `76.5 MB`
- **Teardown verification:** All 7 isolated workloads exited cleanly with `0` active slots across every segment (last: `SHUTDOWN_OK started=1 stopped=1 served=100 rust_active=0 driver_active=0 payload_active=0 cleanup_active=0`).

## Methodology & Architecture Notes

- **Workloads:** `/health` (1-FFI `fast_sync` static reply), `/owned` (1-FFI `fast_sync` zero-copy Mojo `AsgiPayloadSegment` -> `Bytes::from_owner`), `/ext` (1-FFI `fast_sync` reading Rust `AsgiExtensionHook` scope projection), `/echo` (async full-duplex streaming 1 KB POST via `Effect` + `AsgiForeignBytes`), `/cpu` (off-loop `asgi_tokio_blocking` 250k-iteration FNV-1a workload), `HTTP/2 h2c /health` (4 multiplexed HTTP/2 connections), and `WS duplex /ws` (RFC 6455 alternating UTF-8 text & binary echo).
- **Architecture Notes:** HTTP workloads execute through `crates/effect_server::PreparedServer`'s hookless direct fast-dispatch path (zero per-request bridge fibers/watch channels), O(1) rotating-cursor per-slot nonblocking prepared registries (zero global registry locks), and `crates/effect`'s O(1) ping-pong scope drain and thread-local destruction queues, bridged into Mojo via 1-FFI `fast_sync` (`BorrowedScope` + `AsgiQuickReply`) for synchronous routes and full `Effect[A, E, R]` streaming/off-loop primitives for `/echo`, `/cpu`, and WebSocket `/ws`.
- **Regenerating this report:** Run `pixi run bench-report` from `mpkgs/asgi/` (or `pixi run --manifest-path mpkgs/asgi/pixi.toml bench-report` from the repository root).

