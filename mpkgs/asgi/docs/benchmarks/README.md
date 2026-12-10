# `mpkgs/asgi` Benchmark Report

> Generated automatically by `mpkgs/asgi/rust/examples/asgi_bench.rs` via `pixi run bench-report`.

## Run Environment & Configuration

| Parameter | Value |
|---|---|
| Timestamp | `2026-12-10 07:51:01 UTC` |
| Platform / CPUs | `macos-aarch64` (10 logical CPUs) |
| Gateway flags | `--workers 2 --max-conns 32 --max-reqs 16` |
| Primary binary | `zig-out/bin/gateway-debug` (95.4 MB) |
| Comparison binary | `zig-out/bin/gateway-release` (74.7 MB) |
| Static archive `libasgi_server.a` | Debug `457.2 MB` -> ReleaseFast `86.4 MB` (5.29x smaller) |
| Isolation & Teardown | Fresh `gateway` instance per workload; 100-req warmup; `SIGTERM` 0-leak `SHUTDOWN_OK` verified after every workload |

## Benchmark Results

### Side-by-Side Concurrent Throughput (`--concurrency 8`, `--reqs 4000`, `--ws-msgs 500`)

| Workload | Debug (`-O0` / `dev`) RPS | ReleaseFast (`-O3` / `--release`) RPS | Speedup | Debug (`-O0` / `dev`) p50 (µs) | ReleaseFast (`-O3` / `--release`) p50 (µs) | Debug (`-O0` / `dev`) p99 (µs) | ReleaseFast (`-O3` / `--release`) p99 (µs) | 200 / 503 / 500 (opt) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `HTTP/1.1 KA /health` | 896.5 | **3160.6** | **3.53x** | 8801.0 | **2298.0** | 16532.0 | 6093.0 | 3961 / 26 / 13 |
| `HTTP/1.1 KA /owned` | 814.4 | **3236.5** | **3.97x** | 9637.0 | **2266.0** | 18268.0 | 5665.0 | 3954 / 37 / 9 |
| `HTTP/1.1 KA /ext` | 815.4 | **3290.8** | **4.04x** | 9636.0 | **2212.0** | 18590.0 | 5441.0 | 3965 / 22 / 13 |
| `HTTP/1.1 KA /echo 1KB` | 828.2 | **3212.8** | **3.88x** | 9649.0 | **2269.0** | 17400.0 | 5398.0 | 994 / 3 / 3 |
| `HTTP/1.1 KA /cpu` | 793.6 | **2484.2** | **3.13x** | 9942.0 | **2941.0** | 15503.0 | 6004.0 | 247 / 2 / 1 |
| `HTTP/2 h2c /health` | 850.2 | **3009.6** | **3.54x** | 9265.0 | **2430.0** | 17072.0 | 6107.0 | 3963 / 28 / 9 |
| `WS duplex /ws` | 11282.0 | **14686.1** | **1.30x** | 85.0 | **70.0** | 158.0 | 163.0 | 500 / 0 / 0 |
| **Suite Total / Peak RSS** | `20.55s` / `161.9 MB` | **`5.49s` / `151.1 MB`** | **3.74x** | — | — | — | — | 7/7 0-leak `SIGTERM` |

### Side-by-Side Uncontended Latency (`--concurrency 1`, `--reqs 1000`, `--ws-msgs 500`)

| Workload | Debug (`-O0` / `dev`) RPS | ReleaseFast (`-O3` / `--release`) RPS | Speedup | Debug (`-O0` / `dev`) p50 (µs) | ReleaseFast (`-O3` / `--release`) p50 (µs) | Debug (`-O0` / `dev`) p99 (µs) | ReleaseFast (`-O3` / `--release`) p99 (µs) | 200 / 503 / 500 (opt) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `HTTP/1.1 KA /health` | 857.4 | **3484.7** | **4.06x** | 1097.0 | **217.0** | 1703.0 | 769.0 | 988 / 5 / 7 |
| `HTTP/1.1 KA /owned` | 769.0 | **3415.5** | **4.44x** | 1248.0 | **230.0** | 1827.0 | 757.0 | 983 / 10 / 7 |
| `HTTP/1.1 KA /ext` | 775.8 | **3291.8** | **4.24x** | 1232.0 | **237.0** | 1853.0 | 777.0 | 991 / 7 / 2 |
| `HTTP/1.1 KA /echo 1KB` | 761.7 | **3782.3** | **4.97x** | 1265.0 | **218.0** | 1872.0 | 752.0 | 248 / 2 / 0 |
| `HTTP/1.1 KA /cpu` | 372.8 | **1531.8** | **4.11x** | 2665.0 | **610.0** | 3149.0 | 944.0 | 64 / 0 / 0 |
| `HTTP/2 h2c /health` | 855.6 | **2515.2** | **2.94x** | 4722.0 | **1531.0** | 7605.0 | 3344.0 | 979 / 12 / 9 |
| `WS duplex /ws` | 10801.0 | **16156.4** | **1.50x** | 95.0 | **60.0** | 159.0 | 125.0 | 500 / 0 / 0 |
| **Suite Total / Peak RSS** | `5.47s` / `161.2 MB` | **`1.42s` / `150.1 MB`** | **3.85x** | — | — | — | — | 7/7 0-leak `SIGTERM` |

## Detailed Percentile Breakdowns

### Debug (`-O0` / `dev`) — Concurrency `8`, `4000` reqs/HTTP workload, `500` WS frames

| Workload | Reqs | RPS | p50 (µs) | p90 (µs) | p95 (µs) | p99 (µs) | p99.9 (µs) | 200 | 503 | 500 | Other |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `HTTP/1.1 KA /health` | 4000 | 896.5 | 8801.0 | 13061.0 | 14307.0 | 16532.0 | 17894.0 | 3921 | 50 | 29 | 0 |
| `HTTP/1.1 KA /owned` | 4000 | 814.4 | 9637.0 | 14495.0 | 15711.0 | 18268.0 | 20800.0 | 3938 | 44 | 18 | 0 |
| `HTTP/1.1 KA /ext` | 4000 | 815.4 | 9636.0 | 14278.0 | 15657.0 | 18590.0 | 42109.0 | 3941 | 47 | 12 | 0 |
| `HTTP/1.1 KA /echo 1KB` | 1000 | 828.2 | 9649.0 | 14205.0 | 15153.0 | 17400.0 | 19794.0 | 984 | 13 | 3 | 0 |
| `HTTP/1.1 KA /cpu` | 250 | 793.6 | 9942.0 | 13053.0 | 13703.0 | 15503.0 | 16716.0 | 248 | 2 | 0 | 0 |
| `HTTP/2 h2c /health` | 4000 | 850.2 | 9265.0 | 13727.0 | 15013.0 | 17072.0 | 21651.0 | 3940 | 44 | 16 | 0 |
| `WS duplex /ws` | 500 | 11282.0 | 85.0 | 111.0 | 121.0 | 158.0 | 399.0 | 500 | 0 | 0 | 0 |

- **Peak RSS:** `161.9 MB` | **Total elapsed:** `20.55s` | **Binary size:** `95.4 MB`
- **Teardown verification:** All 7 isolated workloads exited cleanly with `0` active slots across every segment (last: `SHUTDOWN_OK started=1 stopped=1 served=94 rust_active=0 driver_active=0 payload_active=0 cleanup_active=0`).

### ReleaseFast (`-O3` / `--release`) — Concurrency `8`, `4000` reqs/HTTP workload, `500` WS frames

| Workload | Reqs | RPS | p50 (µs) | p90 (µs) | p95 (µs) | p99 (µs) | p99.9 (µs) | 200 | 503 | 500 | Other |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `HTTP/1.1 KA /health` | 4000 | 3160.6 | 2298.0 | 4158.0 | 4830.0 | 6093.0 | 7541.0 | 3961 | 26 | 13 | 0 |
| `HTTP/1.1 KA /owned` | 4000 | 3236.5 | 2266.0 | 4117.0 | 4649.0 | 5665.0 | 6885.0 | 3954 | 37 | 9 | 0 |
| `HTTP/1.1 KA /ext` | 4000 | 3290.8 | 2212.0 | 4049.0 | 4546.0 | 5441.0 | 6872.0 | 3965 | 22 | 13 | 0 |
| `HTTP/1.1 KA /echo 1KB` | 1000 | 3212.8 | 2269.0 | 4025.0 | 4437.0 | 5398.0 | 7230.0 | 994 | 3 | 3 | 0 |
| `HTTP/1.1 KA /cpu` | 250 | 2484.2 | 2941.0 | 5051.0 | 5453.0 | 6004.0 | 6108.0 | 247 | 2 | 1 | 0 |
| `HTTP/2 h2c /health` | 4000 | 3009.6 | 2430.0 | 4276.0 | 4931.0 | 6107.0 | 7953.0 | 3963 | 28 | 9 | 0 |
| `WS duplex /ws` | 500 | 14686.1 | 70.0 | 100.0 | 119.0 | 163.0 | 196.0 | 500 | 0 | 0 | 0 |

- **Peak RSS:** `151.1 MB` | **Total elapsed:** `5.49s` | **Binary size:** `74.7 MB`
- **Teardown verification:** All 7 isolated workloads exited cleanly with `0` active slots across every segment (last: `SHUTDOWN_OK started=1 stopped=1 served=96 rust_active=0 driver_active=0 payload_active=0 cleanup_active=0`).

### ReleaseFast (`-O3` / `--release`) — Concurrency `1`, `1000` reqs/HTTP workload, `500` WS frames

| Workload | Reqs | RPS | p50 (µs) | p90 (µs) | p95 (µs) | p99 (µs) | p99.9 (µs) | 200 | 503 | 500 | Other |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `HTTP/1.1 KA /health` | 1000 | 3484.7 | 217.0 | 563.0 | 675.0 | 769.0 | 966.0 | 988 | 5 | 7 | 0 |
| `HTTP/1.1 KA /owned` | 1000 | 3415.5 | 230.0 | 554.0 | 655.0 | 757.0 | 834.0 | 983 | 10 | 7 | 0 |
| `HTTP/1.1 KA /ext` | 1000 | 3291.8 | 237.0 | 580.0 | 672.0 | 777.0 | 857.0 | 991 | 7 | 2 | 0 |
| `HTTP/1.1 KA /echo 1KB` | 250 | 3782.3 | 218.0 | 420.0 | 559.0 | 752.0 | 936.0 | 248 | 2 | 0 | 0 |
| `HTTP/1.1 KA /cpu` | 64 | 1531.8 | 610.0 | 810.0 | 890.0 | 944.0 | 1008.0 | 64 | 0 | 0 | 0 |
| `HTTP/2 h2c /health` | 1000 | 2515.2 | 1531.0 | 2461.0 | 2805.0 | 3344.0 | 3826.0 | 979 | 12 | 9 | 0 |
| `WS duplex /ws` | 500 | 16156.4 | 60.0 | 82.0 | 94.0 | 125.0 | 250.0 | 500 | 0 | 0 | 0 |

- **Peak RSS:** `150.1 MB` | **Total elapsed:** `1.42s` | **Binary size:** `74.7 MB`
- **Teardown verification:** All 7 isolated workloads exited cleanly with `0` active slots across every segment (last: `SHUTDOWN_OK started=1 stopped=1 served=98 rust_active=0 driver_active=0 payload_active=0 cleanup_active=0`).

## Methodology & Architecture Notes

- **Workloads:** `/health` (1-FFI `fast_sync` static reply), `/owned` (1-FFI `fast_sync` zero-copy Mojo `AsgiPayloadSegment` -> `Bytes::from_owner`), `/ext` (1-FFI `fast_sync` reading Rust `AsgiExtensionHook` scope projection), `/echo` (async full-duplex streaming 1 KB POST via `Effect` + `AsgiForeignBytes`), `/cpu` (off-loop `asgi_tokio_blocking` 250k-iteration FNV-1a workload), `HTTP/2 h2c /health` (4 multiplexed HTTP/2 connections), and `WS duplex /ws` (RFC 6455 alternating UTF-8 text & binary echo).
- **CPU Attribution:** macOS `sample` profiling of `gateway-release` confirms our Mojo + Rust ASGI bridge (`fast_sync`, `BorrowedScope`, `AsgiQuickReply`) consumes `< 2%` of active server CPU. The remaining HTTP per-request floor (~225 µs p50 at concurrency 1) and transient `503`/`500` bursts under multi-worker contention occur inside the untouched workspace crate `crates/effect_server::PreparedServer` (`try_lock()` admission and host-scope cleanup accounting), whereas upgraded WebSocket sessions (running directly across `WsInvocation` <-> Mojo `Effect`) sustain >13,000–14,000 msg/s at ~71 µs p50 with `0` errors.
- **Regenerating this report:** Run `pixi run bench-report` from `mpkgs/asgi/` (or `pixi run --manifest-path mpkgs/asgi/pixi.toml bench-report` from the repository root).

