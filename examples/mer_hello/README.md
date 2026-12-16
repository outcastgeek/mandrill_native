# `mer_hello` — Minimal Single-File `@mpkgs/mer` Application

Demonstrates Pyramid scaling **down** cleanly to a single-file Mojo application with **zero optional extensions** (`MER_EXT_NONE`):

- **5 core segments only** (`MerAsgiRustSeg`, `MerAsgiDriverSeg`, `MerAsgiPayloadSeg`, `MerAsgiCleanupSeg`, `MerControlSeg`) carved from ONE consumer-owned `MemoryPlan`.
- **Zero SQL / OTel / Tracing / Identity / Web Security / Cache / MAX Task overhead** (`ext_active_segment_count(MER_EXT_NONE) == 5`).
- **Compile-time & runtime budget verification** via `MerBudgetProof`, `AsgiMojoDemand.for_app`, `validate_asgi_rust_demand`, and `required_root_bytes` with zero magic clamps.
- **Authoritative Axum `AsgiRouteTable`**, built-in `excview_tween`, `StringRenderer`, ASGI Lifespan startup/shutdown, and strict `check_mer_zero_leaks == 0` teardown on `SIGINT`/`SIGTERM`.

## Routes

| Method & Path | Status | Content-Type | Response |
|---|---|---|---|
| `GET /` | `200 OK` | `text/plain; charset=utf-8` | `Hello from @mpkgs/mer!` |
| `GET /hello/{name}` | `200 OK` | `text/plain; charset=utf-8` | `Hello, <name>!` (percent-decoded) |
| `POST /` | `405 Method Not Allowed` | — | Native Axum `405` with `Allow: GET, HEAD` |
| `GET /missing` | `404 Not Found` | `text/plain; charset=utf-8` | Handled by built-in `excview_tween` |

## Build, Run & Verify

Ensure workspace `.mojoc` packages (including `dist/mojo/mer.mojoc`) are precompiled first, then from `examples/mer_hello/`:

```bash
pixi run build
pixi run run
pixi run test
```

Or run the compiled binary directly:

```bash
./zig-out/bin/mer_hello --host 127.0.0.1 --port 8080
```
