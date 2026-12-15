# `mpkgs/effect_server_web`

Production web application security, caching, availability, localization, diagnostics, `effect_html`-powered rendering & Datastar SSE dashboard, SQL readiness, and isolated loopback Prometheus hosting for Mojo 1.3 (`effect_server_web.mojoc`), backed by a hybrid Rust + pure-Mojo architecture wrapping untouched `crates/effect_server_web`.

## Hybrid Architecture

1. **Native Rust Bridge (`rust/`, `effect_server_web_bridge`, zero `#[global_allocator]`):**
   - `WebAsgiHook` (`AsgiExtensionHook`) preserving the exact middleware stage order of `crates/effect_server_web/src/application.rs`:
     - `configure_builder`: `StaticAssets::ServeDir` -> `CompressionLayer` (gzip/br/deflate/zstd routed through pinned `zstd = "=0.14.3"` with `with-rust-allocator`) -> `CorsLayer` -> `RequestBodyLimitLayer` (`413 Payload Too Large`).
     - `before_routing_checked`: `TrustedForwarding` (`EXT_WEB_FORWARDED`) -> per-request 128-bit cryptographic `ResponseNonce` (`EXT_WEB_NONCE`) -> `MethodOverride` (`POST` -> `PUT`/`PATCH`/`DELETE`).
     - `after_response`: applies universally to every response (Tier-1 `fast_sync`, Tier-2/3 `Effect`, static files, CORS preflights, 404/413/503) — repeated custom headers, `BrowserDefaults`, per-request CSP nonce header (`Content-Security-Policy` / `Content-Security-Policy-Report-Only`), and HTTPS-only `HstsPolicy`.
   - POSIX `getrusage(RUSAGE_SELF)` process diagnostics (`effect_web_diagnostics_process`).
   - Optional `prometheus` feature: isolated loopback `/metrics` host (`with_prepared_prometheus_host`) using a private registry strictly inside consumer's `Region[WebSegment]`.
   - Optional `sqlx-turso` feature: SQL readiness (`effect_server_web::database::readiness` / `SELECT 1` on shared `SqlKernel`) and sync telemetry (`effect_server_web::database::sync`) sharing `effect_sql.SqlClient`.

2. **Pure Mojo 1.3 Layer (`effect_server_web/`, 0 FFI hops on request hot paths):**
   - **Compile-time policy proofs**: `StaticHstsPolicy`, `StaticCorsPolicy`, `StaticCspDirective`, `StaticCsp`, `StaticMethodOverride`, `StaticCultureId`, `StaticFiniteOutputPolicy`.
   - **Admission (`admission.mojo`)**: lock-free atomic `Maintenance` (`Open` / `ReadOnly` / `Draining` + `RetryAfter`), linear `SessionAdmission` / `SessionPermit` backed by `effect.ProviderAdmission`, `finite` timeout wrapper, and `RateLimiter` / `enforce_rate` backed by `effect.persistence.MemoryRateLimitStore` + `RateLimitPolicy` (`fixed_window`, `token_bucket`, `adaptive_window`) + `StableKey` + `UtcMillis` over `Effect[A, E, R]` + `Clock`.
   - **Regional Caching (`cache.mojo`, `output_cache.mojo`)**: `ReadThrough` & `DependentReadThrough` over regional `PreparedValues`, `RegionalText`, and `ProviderAdmission` with fenced active dependency invalidation; `OutputCache` strictly enforcing gate-on-every-access, `GET`/`HEAD` only, refusal of `Authorization`/`Cookie`/`Set-Cookie`/`Cache-Control: no-store|private|no-cache`/`Vary: *`, canonical binary length-prefixed `EncodingBytes` keys, and wait-free Tier-1 `fast_sync` hits over immutable refcounted `SharedSlot` snapshots (`lookup_fast_sync`).
   - **Availability (`availability.mojo`)**: `PROBE_ROLE_READINESS` / `HEALTH` / `LIVENESS`, positive `ProbeDeadlines`, safe redacted `effect.schema` JSON, and all 6 canonical operational paths (`/health`, `/healthz`, `/ready`, `/readyz`, `/live`, `/livez`).
   - **Localization (`localization.mojo`)**: RFC 5646 / BCP 47 `CultureId`, cycle-free fallback DAG `CultureSet`, hot-reloadable `CatalogRuntime` backed by `effect.SynchronizedRef[CatalogGeneration]`, zero-copy `PinnedCatalog` (`SynchronizedSnapshot`, `Content-Language` + `Vary: Accept-Language`), UTF-8-safe `Template.render`, and `Accept-Language` `q=` negotiator (`LocalePreferences`).
   - **Diagnostics (`diagnostics.mojo`)**: `OperationTracker` backed by `effect.ProviderAdmission`, `RuntimeSampler` backed by `effect.concurrent.watch.prepared_watch`, and native `process_diagnostics()`.
   - **HTTP Parsing Utilities (`_http_util.mojo`)**: UTF-8-safe regional `EncodingBytes`-backed `extract_form_field`, `extract_cookie_pair`, and `url_decode_utf8`.
   - **Rendering & Operator Dashboard (`rendering.mojo`, `dashboard.mojo`)**: built directly on `mpkgs/effect_html` (`HtmlBuilder`, zero-copy `AsgiBytes`, Tier-1 `AsgiQuickReply`, and linear `HttpResponseHandle` Datastar SSE `datastar-patch-elements` / `datastar-patch-signals` live telemetry streams).
   - **Embedded Vite Static Assets (`assets.mojo` + `native_build/vite_assets.zig`)**: effectful `EmbeddedViteAssets[LookupSymbol].serve_effect(...)` (`Effect[NoneType, E, R]`) serving Vite-built `public/static/` files zero-copy from binary `.rodata` (`ASGI_BYTES_STATIC`), supporting content-hashed immutable URLs (`max-age=31536000, immutable`), Vite `manifest.json` logical source path translation (`max-age=3600`), `If-None-Match` -> `304 Not Modified`, `HEAD`, `405`, and directory/traversal rejection (`404`).
   - **Embedded JSON i18n Bundles (`i18n.mojo` + `native_build/i18n_locales.zig`)**: compile-time validated `locales/*.json` embedded into `.rodata` + compile-time checked `i18n_keys.mojo`; `EmbeddedLocaleBundle` loads directly into BCP-47 `CatalogRuntime` (`load_into_catalog`), resolves request locales (`resolve_request_locale`: `?lang=` -> `lang` cookie -> `Accept-Language` -> default), and optionally serves `GET`/`HEAD /i18n/<lang>.json` zero-copy with `ETag` & `304 Not Modified` (`serve_json_effect`).
   - **Effectful Schema JSON (`json_schema.mojo`)**: RFC 8259 request parsing (`parse_json_document`, `parse_json_with_schema`) and response encoding (`encode_json_with_schema_output`, `encode_json_with_schema_bytes`, `encode_json_with_schema_string`, `send_schema_json_effect`, `send_api_error_effect`) built directly on `mpkgs/effect`'s `effect.schema` (`JsonParser`, `JsonWriter`, `RecordSchemaBuilder`, `EffectJsonSchema`) inside consumer-owned `PreparedMemory`.

## Consumer-Owned Memory Budgeting (Zero Defaults)

Callers query checked minimum physical byte floors via `query_web_demand(WebCapacities(...))`, carve a dedicated `Region[WebSegment]` (`web.host_ext` + `web.prometheus_out`) from their whole-program `MemoryPlan`, and pass `WebSegmentBudget` to `WebRuntimeHandle.create(...)`. Pure-Mojo subsystems accept explicit caller-supplied `PreparedMemory` and `RegionAllocator` handles and leave `0` active bytes on teardown.

## Commands (Streamlined Pixi)

```bash
# Run everything (precompile deps, clippy, negative tests, Rust core & full tests, Mojo runtime test)
pixi run --manifest-path mpkgs/effect_server_web/pixi.toml test

# Or run individual tasks
pixi run --manifest-path mpkgs/effect_server_web/pixi.toml check
pixi run --manifest-path mpkgs/effect_server_web/pixi.toml test-web-runtime
pixi run --manifest-path mpkgs/effect_server_web/pixi.toml test-rust-full
```
