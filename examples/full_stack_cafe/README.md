# Full-Stack Cafe Reference Application (`examples/full_stack_cafe/`)

A real, interactive coffeehouse web application powered by **`@mpkgs/mer`** composing **all 9 active Mojo Effect packages** in **ONE executable binary** linked against **ONE deduplicated Rust staticlib** (`rust.addBundle`) and **compile-time embedded Vite static assets** under **ONE consumer-owned 512 MiB** (configurable `--memory-mb`) root `MemoryPlan` carved into **11 physically disjoint `Region[Tag]` segments**:

1. `effect`
2. `asgi`
3. `effect_tracing`
4. `effect_otel`
5. `effect_sql`
6. `effect_server_identity`
7. `effect_html`
8. `effect_server_web`
9. `mer` (`@mpkgs/mer` compile-time Pyramid `Configurator`, unified feature-gated `CAFE_MER_CFG.limits[...]`, `carve_mer_segments`, `MerUrlDispatcher`, `MerRequest`/`MerResponse`, and `mer.includes.*`)

## Quick Start (One-Line Pixi Commands)

All tasks run on the unified workspace root Pixi environment (Mojo 1.3 + Zig 0.17 + Bun/Vite) and automatically precompile all 9 `dist/mojo/*.mojoc` packages AND build the Vite frontend assets:

```bash
# From repository root:
pixi run cafe-run        # Build Vite assets + ReleaseFast (-O3) binary and launch on http://127.0.0.1:8080/
pixi run cafe-build      # Build Vite assets + ReleaseFast (-O3) binary only
pixi run cafe-test       # Build and run the full live black-box wire test suite
pixi run cafe-check      # Build Vite assets + fast Mojo compile-check without linking
pixi run cafe-assets     # Run Vite production build only (client/ -> public/static/)

# Or directly inside examples/full_stack_cafe/ (delegates to root Pixi env):
cd examples/full_stack_cafe
pixi run run             # Launch on http://127.0.0.1:8080/
pixi run build           # Build ReleaseFast binary
pixi run test            # Run live black-box wire test suite
pixi run check           # Fast compile-check
pixi run assets          # Run Vite frontend build only
pixi run fmt             # Format all Mojo sources in examples/full_stack_cafe/
```

Custom runtime options can be passed directly to the task or compiled binary:

```bash
pixi run cafe-run 8080 9091 512 127.0.0.1 :memory:
```

## Vite Assets & Embedded JSON i18n Pipelines

CSS and client-side JavaScript live cleanly outside `.mojo` source files and are embedded verbatim into binary `.rodata` at compile time, while all i18n schemas and translations live in pure Mojo `comptime` `.rodata`:

1. **Vite Production Build (`pixi run cafe-assets`)**: `client/vite.config.ts` bundles, minifies, and content-hashes `assets/styles/cafe.css` and `assets/js/{home,auth,pickup,dashboard}.js` into `public/static/` alongside `public/static/manifest.json`.
2. **Compile-Time Vite Asset Embed (`native_build/vite_assets.zig` + `effect_server_web.EmbeddedViteAssets`)**: `build.zig` reads Vite's `manifest.json`, embeds all built assets into `.rodata`, generates compile-time typo-checked `vite_manifest.asset_url["assets/..."]()`, and serves `/static/*` zero-copy with `ETag`, `If-None-Match` -> `304`, immutable hashed caching + logical manifest URLs, `zstd`/`gzip`, and `404`/`405` hardening.
3. **Pure-Mojo Comptime i18n & Pyramid SEO `/{lang}/...` Routing (`effect_server_web.I18nCatalog` + `StaticLocaleBundle` + `mer.i18n.MerTranslator`)**: `i18n/` declares the 3-level BCP-47 DAG (`fr-CA -> fr -> en-US`), 219 message keys, and 466 native Mojo `.rodata` translations validated at Mojo `comptime` (zero Zig codegen, zero C shims). User-facing pages mount once under `.route_prefix_context["/{lang}"]` with `.set_locale_negotiator[MatchdictLocaleNegotiator]()`, emitting `<link rel="canonical">` + `hreflang` links via `SeoLocaleLinksNode`, streaming translations zero-copy into `HtmlSink.escaped_writer()`, and serving `GET`/`HEAD /i18n/<lang>.json` via `effect.schema.JsonWriter` strictly inside `R`'s regional budget.

## Browser Walkthrough

After launching with `pixi run cafe-run`, open **`http://127.0.0.1:8080/`**:

1. **Root Locale Redirect (`/` -> `302 /{lang}`) & Landing Tour (`/{lang}`)** — `/` negotiates `Cookie`/`Accept-Language` (with `Vary: Accept-Language`) and redirects to `/en-US`, `/fr`, or `/fr-CA`. Inspect live drinks queried from SQL, view configured memory budget and live request/order counters, and send real RFC 6455 frames through the interactive **WebSocket `/ws/orders` Console**.
2. **Localized Coffeehouse Menu (`/{lang}/menu`)** — Switch seamlessly between English (`/en-US/menu`), French (`/fr/menu`), and Canadian French (`/fr-CA/menu`) via SEO-friendly path URLs with `<link rel="canonical">` and `hreflang` alternates (served from the Tier-1 immutable refcounted `OutputCache` when warm, compressed with `zstd`/`gzip`).
3. **Sign In & Account Registration (`/{lang}/login`)** — Click **"Fill Demo Operator"** (`cafe_operator` / `CafeOperator-2026!`) or register a fresh `customer`, `barista`, or `operator` account. Login stores both Session and Antiforgery cookies plus a CSRF token.
4. **Customer Pickup Counter (`/{lang}/pickup`)** — Place and collect CSRF-protected drink orders committed atomically inside a linear `SqlTransaction` (`BEGIN IMMEDIATE` -> `commit()`), and inspect persisted SQL rows.
5. **Progressive Streaming SSR (`/{lang}/pickup/stream`)** — Streams the styled shell and navigation immediately before awaiting the async SQL query slot via `effect_html` Declarative Shadow DOM Suspense (`Content-Language` + `Vary: Accept-Language`).
6. **Operator Telemetry Dashboard (`/{lang}/dashboard`)** — Operator-only live dashboard with POSIX `getrusage` metrics, availability probe states, live Datastar SSE (`/dashboard/stream`), WebSocket ping console, and link to loopback Prometheus (`http://127.0.0.1:9091/metrics`).

## Modular Folder Layout

Every `.mojo` source file is semantically scoped and kept strictly under 200 lines:

```text
examples/full_stack_cafe/
├── main.mojo                         # Thin 12-line entrypoint delegating into app/
├── client/                           # Real Vite frontend project (Bun + Vite 6)
│   ├── package.json
│   ├── vite.config.ts                # Emits hashed CSS/JS + manifest.json -> ../public/static
│   └── assets/
│       ├── styles/cafe.css           # Artisanal coffeehouse stylesheet
│       └── js/{home,auth,pickup,dashboard}.js
├── public/                           # Vite build output (static/ gitignored, embedded into .rodata)
├── i18n/                             # Pure-Mojo comptime I18nCatalog & StaticLocaleBundle (en-US, fr, fr-CA)
│   ├── catalog.mojo                  # BCP-47 DAG (fr-CA -> fr -> en-US), 219 typed message keys, CafeTranslator
│   ├── messages_en_us.mojo           # Default English `.rodata` translations (219 keys)
│   ├── messages_fr.mojo              # Shared French `.rodata` translations (209 keys)
│   └── messages_fr_ca.mojo           # Quebec French regional overrides (38 keys, fr-CA -> fr -> en-US)
├── app/
│   ├── cli.mojo                      # CLI argument parsing (--host, --port, --metrics-port, --memory-mb, --db-path)
│   ├── runtime_state.mojo            # Owned CafeRuntime handle container
│   ├── services_init.mojo            # Pure-Mojo web services + CafeServices SharedSlot packing
│   ├── startup.mojo                  # 9-package subsystem initialization via mer.includes.*
│   ├── serve.mojo                    # AsgiServer.with_host launch, readiness banner, SIGTERM drain
│   ├── teardown.mojo                 # Ordered OTel Logs->Traces->Metrics + 0-grant teardown via mer.includes.*
│   └── runner.mojo                   # Concise startup -> serve -> teardown -> 0-leak orchestrator
├── budget/
│   ├── segments.mojo                 # 11+2 segment tags, 11+1 percentage split (sum=100), and workload limits
│   ├── policies.mojo                 # Compile-time CORS, HSTS, OutputCache, OTel policies, and C-ABI checks
│   ├── capacities.mojo               # Explicit bridge capacities + compact WsLimits/CacheLimits
│   ├── carve.mojo                    # Delegates all 11+2 partitions directly to mer.carve_mer_segments
│   ├── leaks.mojo                    # 11-segment zero-leak shutdown assertion + mer.check_mer_zero_leaks
│   └── demand/{types,services}.mojo  # CafeBudgets wrapper + Suspense/ASGI/CafeServices structural checks
├── database/
│   ├── models.mojo                   # MenuItem & PickupOrder models
│   ├── schema.mojo                   # Unified _sqlx_migrations DDL + menu seed SQL
│   ├── bootstrap.mojo                # Shared SqlClient startup, migration, and idempotent seeding
│   ├── queries.mojo                  # Parameterized SQL queries, decoders, sql_readiness_probe
│   └── {tx_steps,tx_api}.mojo        # Linear SqlTransaction order creation & collection effects
├── env/
│   ├── services.mojo                 # CafeStats & CafeServices in ONE SharedSlot
│   ├── context.mojo                  # Universal CafeEnv implementing all 16 Has* capability traits
│   ├── localization.mojo             # Pure-Mojo BCP-47 CatalogRuntime (fr-CA -> fr -> en-US)
│   ├── telemetry.mojo                # OTel metrics, PreparedAvailability, OutputCache, tracing adapters
│   └── identity/{config,bootstrap,seed}.mojo
├── schemas/                          # Typed effect.schema EffectJsonSchema records & JSON codecs
│   ├── identity_auth.mojo            # LoginRequest, LoginResponse, RegisterResponse
│   ├── identity_session.mojo         # CsrfResponse, LogoutResponse
│   ├── orders.mojo                   # CollectOrderResponse, WsOrderStatusMessage
│   ├── pages.mojo                    # PageBootstrap (<script type="application/json" nonce>)
│   └── json_fields.mojo              # Single-pass JsonParser + effect_server_web.extract_form_field fallback
├── pages/
│   ├── theme/{head,chrome}.mojo      # Pure effect_html HtmlNode <head>, Vite asset_url links, navbar & footer
│   ├── home/{page,hero_stats,drinks,stack_tour,ws_widget}.mojo
│   ├── menu/{page,header,cards}.mojo
│   ├── auth/{page,session_banner,signin_card,register_card}.mojo
│   ├── pickup/{page,order_form,orders_list,stream,stream_chunks}.mojo
│   └── dashboard/{page,header,snapshot,consoles}.mojo
├── wiring/
│   ├── mer_config.mojo               # Modular @mpkgs/mer CAFE_MER_CFG (12 opt-in includes + 6 feature modules)
│   ├── mer_limits.mojo               # Unified CAFE_MER_CFG.limits[...] compile-time proof & runtime plan resolution
│   ├── policy.mojo                   # ASGI policy, error mappers, handle droppers, MonotonicClock helper
│   ├── hooks.mojo                    # mer.includes.{otel,web_security,identity} hook composition + CSP sizing check
│   ├── fast_sync.mojo                # Tier-1 fast_sync probes & immutable snapshot OutputCache hits
│   ├── lifespan.mojo                 # ASGI Lifespan delegating to asgi.asgi_run_lifespan
│   ├── op_timer.mojo                 # Live OperationTracker + MonotonicClock microsecond timing
│   ├── websocket.mojo                # Full-duplex RFC 6455 WebSocket /ws/orders handler
│   ├── handlers_dashboard.mojo       # /dashboard & /dashboard/stream Datastar SSE handlers
│   ├── router.mojo                   # EmbeddedViteAssets (/static/*), EmbeddedLocaleBundle (/i18n/*), MerUrlDispatcher + MerRequest[CafeEnv]
│   ├── http/{headers,responses,body}.mojo
│   ├── pages/{home,menu,login}.mojo
│   ├── identity/{origin,register,register_roles,login,csrf,logout}.mojo
│   └── pickup/{page,collect,stream}.mojo
├── build.zig                         # Unified Zig build (6-crate Rust bundle + Vite .rodata embed + Mojo)
├── build.zig.zon
├── pixi.toml                         # Thin delegating manifest to workspace root Pixi env
└── tests/
    └── verify_full_stack_cafe.py
```

## 11-Segment + Executable-Root Memory Map (Default 512 MiB Root `MemoryPlan`)

Validated at compile time via `@mpkgs/mer`'s unified feature-gated `CAFE_MER_CFG.limits[...]` (automatically enforcing `sum(pcts) == 100`, 1:1 extension/WS feature gating, and all segment layout and floor invariants inside `mer.mojoc`) and at startup via `limits.resolve_plan()` across all active bridges (with automatic proportional sub-partition distribution and zero manual splits):

| # | Segment Tag | Split % (512 MiB) | Purpose |
| --- | --- | --- | --- |
| 1 | `AsgiRustSeg` | 22% (~112 MiB) | ASGI Rust host + Tokio + requests/bodies/WS/bridge |
| 2 | `AsgiDriverSeg` | 2% (~10 MiB) | Mojo ASGI effect driver frames (`4096 B` slots) |
| 3 | `AsgiPayloadSeg` | 4% (~20 MiB) | Zero-copy `AsgiBytes` + `effect_html` pages + SSE frames (analytical cell stride) |
| 4 | `AsgiCleanupSeg` | 1% (~5 MiB) | Mojo cancellation & teardown frames (`4096 B` slots) |
| 5 | `TracingSeg` | 4% (~20 MiB) | `mpkgs/effect_tracing` spans/logs/controls |
| 6 | `OtelSeg` | 9% (~46 MiB) | `mpkgs/effect_otel` signals/metrics/carriers/export/lifecycle/shutdown |
| 7 | `SqlSeg` | 13% (~66 MiB) | `mpkgs/effect_sql` 7-partition SQL/Turso memory |
| 8 | `IdentitySeg` | 13% (~66 MiB) | `mpkgs/effect_server_identity` 6-partition auth/crypto/zeroed records |
| 9 | `WebSeg` | 5% (~25 MiB) | `mpkgs/effect_server_web` `web.host_ext` + `web.prometheus_out` |
| 10 | `CacheSeg` | 2% (~10 MiB) | Pure-Mojo `OutputCache`, `ReadThrough`, `DependentReadThrough` (analytical cell stride) |
| 11 | `ControlSeg` | 2% (~10 MiB) | Mojo `PreparedMemory` control frames, `CafeServices`, `CatalogRuntime`, `SecretBytes` |
| + | `ProcessAllocSeg` | 23% (~117 MiB) | Executable-root `ProgramAllocator` + AWS-LC native allocator (`4096 B` aligned) |

## Endpoints

- `GET /` — Locale negotiator redirect (`302` + `Vary: Accept-Language`) to `/{lang}` (`/en-US`, `/fr`, or `/fr-CA`)
- `GET /{lang}` — Styled localized landing & full-stack tour page with `<link rel="canonical">` + `hreflang` alternates, live SQL drinks preview, and WebSocket console
- `GET /static/*` (`GET`, `HEAD`) — Zero-copy `.rodata` embedded Vite CSS/JS assets (`ETag`, `If-None-Match` -> `304`, immutable hashed caching + logical manifest translation, `zstd`/`gzip`)
- `GET /i18n/<lang>.json` (`GET`, `HEAD`) — Pure-Mojo `StaticLocaleBundle.serve_json_effect` JSON i18n bundles (`en-US`, `fr`, `fr-CA`) serialized via `effect.schema.JsonWriter` inside `R`'s regional budget (`ETag`, `If-None-Match` -> `304`, `Cache-Control: public, max-age=3600`)
- `GET /{lang}/menu` — Tier-1 `fast_sync` `OutputCache` hit when warm + Tier-2 localized `effect_html` CSP-nonced menu board with `Content-Language`, `Vary: Accept-Language`, `zstd`, CORS, and HTTPS-only HSTS
- `GET /{lang}/login` — Interactive browser Sign-In & Account Registration page (with 1-click Demo Operator helper)
- `POST /identity/register` — Registers user (`SecretBytes` zeroed on drop), grants `customer` (+ optional `operator`/`barista`) roles
- `POST /identity/login` — Password login returning **both** session + antiforgery `Set-Cookie` headers + CSRF token JSON
- `GET /identity/csrf` — Issues fresh antiforgery cookie + token
- `POST /identity/logout` — Revokes cookie session and emits cleared `Set-Cookie`
- `GET /{lang}/pickup` — Authenticated + `authorize_once`, localized CSP-nonced `effect_html` pickup counter with order form and persisted SQL rows
- `POST /pickup/collect` — Authenticated + CSRF-protected (`403` without `X-CSRF-Token`), commits order in linear `SqlTransaction`
- `GET /{lang}/pickup/stream` — Authenticated progressive streaming SSR (`effect_html` DSD Suspense) over async SQL with `Content-Language` + `Vary: Accept-Language`
- `GET /{lang}/dashboard` — Operator-authorized styled telemetry dashboard with CSP nonce, Datastar init, and live SSE/WS panels
- `GET /dashboard/stream` — Operator-authorized Datastar SSE (`datastar-patch-elements` + `datastar-patch-signals`) live `getrusage` telemetry
- `WS /ws/orders` — Full-duplex RFC 6455 WebSocket order status endpoint
- `GET /health`, `/healthz`, `/ready`, `/readyz`, `/live`, `/livez` — Tier-1 `PreparedAvailability` redacted JSON (`200` / `503`)
- `GET http://127.0.0.1:<metrics-port>/metrics` — Loopback Prometheus metrics scrape
