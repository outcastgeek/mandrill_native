"""Compiled Mojo 1.3 runtime, pure-Mojo Effect, shared SqlKernel, live ASGI + Prometheus wire test suite for `mpkgs/effect_server_web`.

Verifies end-to-end (under BOTH Debug `-O0` and ReleaseFast `-O3`):
  1. C-ABI layout locks (`assert_web_c_abi_layouts`) and all `Static*` comptime policy structs.
  2. `query_web_demand`, undersized `WebSegmentBudget` refusal isolation (`0` leaked bytes, sibling untouched),
     and 2-partition `WebRuntimeHandle` telemetry (`web.host_ext`, `web.prometheus_out`).
  3. Pure-Mojo admission over `Effect[A, E, R]` (0 FFI hops): `Maintenance` (`Open`/`ReadOnly`/`Draining` +
     `RetryAfter`), linear `SessionAdmission`/`SessionPermit`, `RateLimiter`/`enforce_rate` with `Clock`.
  4. Pure-Mojo regional caching (0 FFI hops): `ReadThrough`, `DependentReadThrough` fenced active invalidation,
     and `OutputCache` security invariants (gate evaluated on every access including hits, `GET`/`HEAD` only,
     refuses `Authorization`/`Cookie`/`authenticated`, refuses `Set-Cookie`/`Cache-Control: no-store|private`/
     `Vary: *`, length-delimited key smuggling resistance, wait-free SeqLock Tier-1 `fast_sync` hits!).
  5. Pure-Mojo `Availability`: all 6 canonical paths (`/health`, `/healthz`, `/ready`, `/readyz`, `/live`,
     `/livez`), per-probe & overall deadline timeouts, safe redacted JSON, `200` vs `503`.
  6. Pure-Mojo `Localization`: BCP-47 `CultureId`, cycle-free `CultureSet` cycle rejection, hot-reloadable
     `CatalogRuntime` preserving previous generation on failed reload, `PinnedCatalog` `Content-Language` +
     `Vary: Accept-Language`, and `Accept-Language` quality-factor negotiation (`LocalePreferences`).
  7. Hybrid `Diagnostics`: lock-free `OperationTracker`, `RuntimeSampler`, POSIX `process_diagnostics()`
     (`getrusage` non-zero PID & RSS).
  8. Shared `SqlClient` / `SqlKernel` readiness probe (`sql_readiness_probe` & `sql_kernel_readiness_probe`).
  9. Live `AsgiServer.with_host` full-stack wire test + isolated loopback `PrometheusHost` `/metrics` scrape:
     - `WebAsgiHook` Tower layers (`CompressionLayer` zstd magic header `0x28 0xB5 0x2F 0xFD`, `CorsLayer`,
       `BodyLimit` 413), pre-routing `TrustedForwarding` (`EXT_WEB_FORWARDED`) & per-request `ResponseNonce`
       (`EXT_WEB_NONCE`), universal `after_response` (repeated custom headers, `BrowserDefaults`, per-request
       CSP nonce matching rendered HTML `<script nonce="...">` on BOTH Tier-1 `fast_sync` and Tier-2 async,
       and HTTPS-only `HstsPolicy` present ONLY with trusted `X-Forwarded-Proto: https`).
     - `effect_html`-powered localized rendering & operator-authorized `ProtectedDashboard` (HTML + Datastar
       SSE `datastar-patch-elements` & `datastar-patch-signals`!).
     - Isolated loopback Prometheus `/metrics` scrape verifying counter, gauge, and histogram samples.
     - Clean teardown asserting `0` active bytes leaked across EVERY Mojo region!
"""

from std.atomic import Atomic
from std.collections import Array
from std.collections.string import StringSpan
from std.ffi import c_int, c_size_t, external_call
from std.math import align_up
from std.sys.info import CompilationTarget
from std.testing import assert_equal, assert_false, assert_true
from effect import (
    CACHE_LINE_ALIGNMENT,
    Clock,
    Duration,
    Effect,
    EffectConstruction,
    HasCancellation,
    HasClock,
    HasMemory,
    MemoryError,
    MemoryPlan,
    MonotonicClock,
    Partition,
    PreparedMemory,
    RegionAllocator,
    RegionKey,
    RunCancellation,
    SharedSlot,
)
from effect.core.capture import UnsafeAuditedCapture
from effect.encoding.owned import EncodingBytes
from asgi import (
    ASGI_PENDING,
    ASGI_PROTOCOL_HTTP1,
    AsgiBytes,
    AsgiConnection,
    AsgiError,
    AsgiExtensions,
    AsgiHost,
    AsgiHostCapacities,
    AsgiPolicy,
    AsgiRustSegmentBudget,
    AsgiScope,
    AsgiServer,
    AsgiTokioConfig,
    AsgiTokioRuntime,
    CAsgiQuickReply,
    HasAsgiHostMemory,
    HasAsgiPayloadMemory,
    HasAsgiRequest,
    HasAsgiRequestBinding,
    HasTokioRuntime,
    HeaderBuf,
    HostPolicy,
    HttpPhase,
    HttpResponseHandle,
    RouteEntry,
    StaticRouteTable,
    asgi_send_http_complete,
    asgi_tokio_blocking,
    query_rust_demand,
    run_effect_exit,
)
from effect_sql import (
    SharedTokioRuntime,
    SqlCapacities,
    SqlClient,
    SqlConnectOptions,
    SqlSegmentBudget,
    query_sql_demand,
)
from effect_html import HtmlError
from effect_server_web import (
    ADMISSION_MUTATION,
    ADMISSION_OPERATIONAL,
    ADMISSION_READ,
    AvailabilityReport,
    COMPRESS_GZIP,
    COMPRESS_ZSTD,
    CSP_DIR_DEFAULT_SRC,
    CSP_DIR_SCRIPT_SRC,
    CSP_SRC_NONCE,
    CSP_SRC_NONE,
    CSP_SRC_SELF,
    CatalogLimits,
    CatalogRuntime,
    ComptimeDemand,
    CountingWriter,
    CspDirectiveKind,
    CultureId,
    CultureParentEdge,
    CultureSet,
    DashboardPolicy,
    DependentReadThrough,
    EmbeddedViteAssets,
    FiniteOutputPolicy,
    I18nJsonPolicy,
    I18nCatalog,
    I18nSchema,
    static_locale_bundle,
    LiveProbe,
    LocaleFallbackMode,
    LocalePreferences,
    MAINT_DRAINING,
    MAINT_OPEN,
    MAINT_READ_ONLY,
    Maintenance,
    MaintenanceRejection,
    MessageContract,
    OperationTracker,
    OutputCache,
    OutputHeader,
    OutputPartition,
    PROBE_ROLE_HEALTH,
    PROBE_ROLE_LIVENESS,
    PROBE_ROLE_READINESS,
    PreparedAvailability,
    ProbeDeadlines,
    PrometheusHost,
    PrometheusHostConfig,
    ProtectedDashboard,
    RateLimitDecision,
    RateLimiter,
    RawCatalogMessage,
    ReadThrough,
    ResolvedLocale,
    Retain,
    RetryAfter,
    RuntimeSampler,
    SIGNAL_AVAILABLE,
    SIGNAL_TIMED_OUT,
    SIGNAL_UNAVAILABLE,
    SessionAdmission,
    StaticAssetView,
    StaticCorsPolicy,
    StaticCsp,
    StaticCspDirective,
    StaticCultureId,
    StaticFiniteOutputPolicy,
    StaticHstsPolicy,
    StaticMethodOverride,
    Template,
    TemplateArg,
    TemplateArgLookup,
    ViteAssetPolicy,
    WEB_ERR_CONFIGURATION,
    WEB_ERR_DEFECT,
    WEB_ERR_LOCALIZATION,
    WEB_ERR_MEMORY,
    WEB_ERR_METADATA,
    WEB_ERR_REJECTED,
    WEB_ERR_RESPONSE_LIMIT,
    WEB_HEX_NONCE_BYTES,
    WebAsgiHook,
    WebAuthAdmissionConfig,
    WebCapacities,
    WebCspSourceConfig,
    WebError,
    WebErrorKind,
    WebHtmlContext,
    WebRuntimeHandle,
    WebSecurityConfig,
    WebSegmentBudget,
    ascii_lower_utf8,
    assert_web_c_abi_layouts,
    comptime_query_web_demand,
    encode_output_cache_key,
    encode_output_cache_stable_key,
    enforce_rate,
    install_web_hook,
    install_web_hook_with_runtime,
    is_request_cache_eligible,
    is_response_cacheable,
    maintenance_admit_effect,
    maintenance_set_effect,
    map_html_error,
    match_operational_path,
    process_diagnostics,
    query_csp_header_bytes,
    query_web_demand,
    read_scope_web_forwarded,
    read_scope_web_nonce,
    read_through_effect,
    read_through_load_effect,
    render_availability_json,
    render_localized_nonced_document,
    render_localized_nonced_quick_document,
    sql_kernel_readiness_probe,
    sql_readiness_async_effect,
    sql_readiness_probe,
    stream_dashboard_live_sse,
    stream_dashboard_telemetry_sse,
    url_decode_utf8,
    validate_csp_response_header_sizing,
)


# ---------------------------------------------------------------------------
# Disjoint Regional Segment Markers
# ---------------------------------------------------------------------------


struct _AsgiRustSeg:
    pass


struct _AsgiDriverSeg:
    pass


struct _AsgiPayloadSeg:
    pass


struct _AsgiCleanupSeg:
    pass


struct _SqlSeg:
    pass


struct _WebSeg:
    pass


struct _CacheSeg:
    pass


struct _ControlSeg:
    pass


struct _SiblingSeg:
    pass


struct _TestOrderArgLookup[o: ImmOrigin](TemplateArgLookup):
    """Zero-allocation stack `TemplateArgLookup` formatting both `StringSpan` and `Int`.
    """

    var customer: StringSpan[Self.o]
    var count: Int

    def __init__(out self, customer: StringSpan[Self.o], count: Int):
        self.customer = customer
        self.count = count

    def write_arg[W: Writer](self, name: StringSpan, mut out: W) -> Bool:
        if name == "name":
            out.write_string(self.customer)
            return True
        if name == "count":
            out.write(self.count)
            return True
        return False


struct _TestI18nSchema(I18nSchema):
    comptime LOCALE_COUNT: Int = 2

    @staticmethod
    def has_key(key: StaticString) -> Bool:
        return key == "welcome" or key == "order_summary" or key == "banner"

    @staticmethod
    def arg_count(key: StaticString) -> Int:
        if key == "welcome":
            return 1
        if key == "order_summary":
            return 2
        return 0

    @staticmethod
    def has_arg(key: StaticString, arg: StaticString) -> Bool:
        if key == "welcome":
            return arg == "name"
        if key == "order_summary":
            return arg == "name" or arg == "count"
        return False

    @staticmethod
    def locale_at(index: Int) -> StaticString:
        if index == 0:
            return "en-us"
        return "fr-ca"


# ---------------------------------------------------------------------------
# Pure-Mojo Effect Environment (`HasMemory` + `HasClock`)
# ---------------------------------------------------------------------------


struct _PureWebEnv(HasClock, HasMemory, HasTokioRuntime, UnsafeAuditedCapture):
    comptime ClockType = MonotonicClock

    var mem: PreparedMemory
    var rt: AsgiTokioRuntime
    var clk: MonotonicClock

    @staticmethod
    def audit_capture():
        pass

    def __init__(out self, var mem: PreparedMemory, var rt: AsgiTokioRuntime):
        self.mem = mem^
        self.rt = rt^
        self.clk = MonotonicClock()

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.mem

    def tokio_runtime(ref self) -> ref[self] AsgiTokioRuntime:
        return self.rt

    def clock(ref self) -> ref[self] MonotonicClock:
        return self.clk


def _on_web_mem(err: MemoryError) -> WebError:
    return WebError.memory(err)


def _on_maint_reject(rej: MaintenanceRejection) -> WebError:
    _ = rej
    return WebError.rejected(String("maintenance rejected"))


def _on_rate_denied(dec: RateLimitDecision) -> WebError:
    _ = dec
    return WebError.rejected(String("rate limited"))


def _id_web_error(var err: WebError) -> WebError:
    return err^


def _load_menu_item(key: StringSpan) raises WebError -> String:
    return String("loaded:") + String(key)


def _load_async_item(
    key: StringSpan,
    c: EffectConstruction[WebError, _PureWebEnv],
    mut env: _PureWebEnv,
) -> Effect[String, WebError, _PureWebEnv]:
    _ = env
    var val = String("async:") + String(key)
    var mem: PreparedMemory
    try:
        mem = c.memory().try_clone()
    except err:
        return Effect[String, WebError, _PureWebEnv].construction_refused(
            c, err^
        )
    return Effect[String, WebError, _PureWebEnv].succeed_once[_on_web_mem](
        val^, mem
    )


def _load_async_should_not_run(
    key: StringSpan,
    c: EffectConstruction[WebError, _PureWebEnv],
    mut env: _PureWebEnv,
) -> Effect[String, WebError, _PureWebEnv]:
    _ = key
    _ = env
    var mem: PreparedMemory
    try:
        mem = c.memory().try_clone()
    except err:
        return Effect[String, WebError, _PureWebEnv].construction_refused(
            c, err^
        )
    return Effect[String, WebError, _PureWebEnv].succeed_once[_on_web_mem](
        String("should-not-run"), mem
    )


# ---------------------------------------------------------------------------
# Live ASGI Host Environment & Handlers
# ---------------------------------------------------------------------------


struct _LiveStats(Movable, UnsafeAuditedCapture):
    var fast_cache_hits: Atomic[Int64]
    var fast_health_hits: Atomic[Int64]
    var fast_quick_page_hits: Atomic[Int64]
    var forwarded_https_seen: Atomic[Int64]
    var prom_port: UInt16

    @staticmethod
    def audit_capture():
        pass

    def __init__(out self, prom_port: UInt16):
        self.fast_cache_hits = Atomic[Int64](0)
        self.fast_health_hits = Atomic[Int64](0)
        self.fast_quick_page_hits = Atomic[Int64](0)
        self.forwarded_https_seen = Atomic[Int64](0)
        self.prom_port = prom_port


struct _WebHostServices(Movable, UnsafeAuditedCapture):
    var driver_mem: PreparedMemory
    var cleanup_mem: PreparedMemory
    var rust_alloc: RegionAllocator
    var payload_alloc: RegionAllocator
    var rt: AsgiTokioRuntime
    var availability: PreparedAvailability
    var output_cache: OutputCache
    var catalog: CatalogRuntime
    var dashboard: ProtectedDashboard
    var sampler: RuntimeSampler
    var stats: SharedSlot[_LiveStats]

    @staticmethod
    def audit_capture():
        pass

    def __init__(
        out self,
        var driver_mem: PreparedMemory,
        var cleanup_mem: PreparedMemory,
        var rust_alloc: RegionAllocator,
        var payload_alloc: RegionAllocator,
        var rt: AsgiTokioRuntime,
        var availability: PreparedAvailability,
        var output_cache: OutputCache,
        var catalog: CatalogRuntime,
        var dashboard: ProtectedDashboard,
        var sampler: RuntimeSampler,
        var stats: SharedSlot[_LiveStats],
    ):
        self.driver_mem = driver_mem^
        self.cleanup_mem = cleanup_mem^
        self.rust_alloc = rust_alloc^
        self.payload_alloc = payload_alloc^
        self.rt = rt^
        self.availability = availability^
        self.output_cache = output_cache^
        self.catalog = catalog^
        self.dashboard = dashboard^
        self.sampler = sampler^
        self.stats = stats^


struct _WebHostEnv(
    HasAsgiHostMemory,
    HasAsgiPayloadMemory,
    HasAsgiRequest,
    HasAsgiRequestBinding,
    HasCancellation,
    HasTokioRuntime,
    UnsafeAuditedCapture,
):
    comptime SharedServices = _WebHostServices

    var services: _WebHostServices
    var cancel: RunCancellation
    var conn: Optional[AsgiConnection]

    @staticmethod
    def audit_capture():
        pass

    def __init__(
        out self,
        var services: _WebHostServices,
        var cancel: RunCancellation,
        conn: Optional[AsgiConnection],
    ):
        self.services = services^
        self.cancel = cancel^
        self.conn = conn

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.services.driver_mem

    def asgi_driver_memory(ref self) -> ref[self] PreparedMemory:
        return self.services.driver_mem

    def asgi_cleanup_memory(ref self) -> ref[self] PreparedMemory:
        return self.services.cleanup_mem

    def rust_server_allocator(ref self) -> ref[self] RegionAllocator:
        return self.services.rust_alloc

    def asgi_payload_allocator(ref self) -> ref[self] RegionAllocator:
        return self.services.payload_alloc

    def tokio_runtime(ref self) -> ref[self] AsgiTokioRuntime:
        return self.services.rt

    def cancellation(ref self) -> ref[self] RunCancellation:
        return self.cancel

    def asgi_connection(self) -> Optional[AsgiConnection]:
        return self.conn

    def snapshot_host_services(self) raises MemoryError -> _WebHostServices:
        return _WebHostServices(
            self.services.driver_mem.try_clone(),
            self.services.cleanup_mem.try_clone(),
            self.services.rust_alloc.try_clone(),
            self.services.payload_alloc.try_clone(),
            self.services.rt.try_clone(),
            self.services.availability.copy(),
            self.services.output_cache.try_clone(),
            self.services.catalog.try_clone(),
            self.services.dashboard.try_clone(),
            self.services.sampler.try_clone(),
            self.services.stats.try_clone(),
        )

    @staticmethod
    def bind_request(
        services: _WebHostServices,
        var connection: AsgiConnection,
        var cancel: RunCancellation,
    ) raises MemoryError -> Self:
        return Self(
            _WebHostServices(
                services.driver_mem.try_clone(),
                services.cleanup_mem.try_clone(),
                services.rust_alloc.try_clone(),
                services.payload_alloc.try_clone(),
                services.rt.try_clone(),
                services.availability.copy(),
                services.output_cache.try_clone(),
                services.catalog.try_clone(),
                services.dashboard.try_clone(),
                services.sampler.try_clone(),
                services.stats.try_clone(),
            ),
            cancel^,
            connection,
        )


def _on_asgi_mem(err: MemoryError) -> AsgiError:
    return AsgiError.from_memory(err)


def _id_asgi_err(err: AsgiError) -> AsgiError:
    return err


def _noop_unit(cap: Int) -> NoneType:
    return None


def _on_asgi_err(
    var err: AsgiError, c: EffectConstruction[AsgiError, _WebHostEnv]
) -> Effect[NoneType, AsgiError, _WebHostEnv]:
    return Effect[NoneType, AsgiError, _WebHostEnv].sync_with_storage[
        Int, _noop_unit
    ](c, 0)


def _drop_http_done(
    cap: Int, var done: HttpResponseHandle[HttpPhase.complete, False, True]
) -> NoneType:
    return None


def _find_header_value(scope: AsgiScope, name: StaticString) -> String:
    var n = scope.header_count()
    for i in range(n):
        var h_opt = scope.header_at(i)
        if case .some(h) = h_opt:
            if h.name_equals(name):
                return h.value_string()
    return String("")


def _fast_sync_web(
    scope: AsgiScope,
    services: _WebHostServices,
    mut reply: CAsgiQuickReply,
) -> Int32:
    """Tier-1 `fast_sync` handling all 6 operational paths, OutputCache SeqLock hits, and quick HTML.
    """
    ref svc = services

    # 1. All 6 canonical operational availability paths (`/health`, `/healthz`, `/ready`, `/readyz`, `/live`, `/livez`)
    try:
        var op_opt = svc.availability.handle_operational_fast_sync(
            scope, reply, svc.payload_alloc, True
        )
        if case .some(rc) = op_opt:
            _ = svc.stats._unsafe_mut_pointer()[].fast_health_hits.fetch_add(1)
            return rc
    except:
        return ASGI_PENDING

    # 2. Tier-1 OutputCache hit (`/cached` and `/cached-custom` with non-200 status + custom headers)
    if scope.path_equals("/cached") or scope.path_equals("/cached-custom"):
        try:
            var hit_opt = svc.output_cache.lookup_fast_sync(
                scope,
                reply,
                OutputPartition(String("public")),
                svc.payload_alloc,
                gate_allowed=True,
                authenticated=False,
                now_ms=Int64(1000),
            )
            if case .some(rc) = hit_opt:
                _ = svc.stats._unsafe_mut_pointer()[].fast_cache_hits.fetch_add(
                    1
                )
                return rc
        except:
            return ASGI_PENDING
        return ASGI_PENDING

    # 3. Tier-1 nonced + localized HTML5 page via `effect_html` on `/quick-page`
    if scope.path_equals("/quick-page") and scope.method_equals("GET"):
        var ctx = WebHtmlContext.from_scope(scope, StringSpan("fr-ca"))
        try:
            var rc = render_localized_nonced_quick_document(
                reply,
                ctx,
                StringSpan("Quick Page"),
                StringSpan("Bonjour Rapide"),
                StringSpan("Tier-1 quick HTML with CSP nonce."),
                StringSpan("window.__quick = 1;"),
                svc.payload_alloc,
                4096,
            )
            _ = svc.stats._unsafe_mut_pointer()[].fast_quick_page_hits.fetch_add(
                1
            )
            return rc
        except:
            return ASGI_PENDING

    return ASGI_PENDING


comptime _WEB_ROUTES: Array[RouteEntry, 7] = [
    RouteEntry("GET", "/cached", 1),
    RouteEntry("GET", "/page", 2),
    RouteEntry("GET", "/dashboard", 3),
    RouteEntry("GET", "/dashboard/live", 4),
    RouteEntry("GET", "/compress", 5),
    RouteEntry("POST", "/upload", 6),
    RouteEntry("GET", "/dashboard/live-watch", 7),
]


def _web_app_dispatch(
    cap: Int, var ignored: NoneType, mut env: _WebHostEnv
) -> Effect[NoneType, AsgiError, _WebHostEnv]:
    var c: EffectConstruction[AsgiError, _WebHostEnv]
    try:
        c = EffectConstruction[AsgiError, _WebHostEnv](
            env.memory().try_clone(), _on_asgi_mem
        )
    except err:
        return Effect[NoneType, AsgiError, _WebHostEnv].refused(
            err^, _on_asgi_mem
        )
    guard case .some(conn) = env.asgi_connection() else:
        return Effect[NoneType, AsgiError, _WebHostEnv].succeed[_on_asgi_mem](
            NoneType(), c.memory()
        )
    var scope = conn.scope()
    var route_id = StaticRouteTable[7, _WEB_ROUTES].dispatch(scope)

    # Route 1: `/cached` fallback (when request bypassed cache due to Authorization/Cookie!)
    if route_id == 1:
        return (
            HttpResponseHandle.begin(conn)
            .complete_static[200, "text/plain", AsgiError, _WebHostEnv](
                c, _id_asgi_err, "uncached-dynamic-fallback"
            )
            .map_with_storage[Int, NoneType, _drop_http_done](c, 0)
        )

    # Route 2: `/page` -> EXT_WEB_FORWARDED + EXT_WEB_NONCE + Accept-Language + effect_html
    if route_id == 2:
        var fwd_opt = read_scope_web_forwarded(scope)
        if case .some(fwd) = fwd_opt:
            if fwd.is_https:
                _ = env.services.stats._unsafe_mut_pointer()[].forwarded_https_seen.fetch_add(
                    1
                )
        var accept_lang = _find_header_value(scope, "accept-language")
        try:
            var pinned = env.services.catalog.pin_from_accept_language(
                StringSpan(accept_lang)
            )
            var args = List[TemplateArg]()
            args.append(TemplateArg(String("name"), String("Mojo")))
            var heading = pinned.format(StringSpan("welcome"), args)
            var ctx = WebHtmlContext.from_scope_and_catalog(scope, pinned)
            var body = render_localized_nonced_document(
                ctx,
                StringSpan("Cafe Web"),
                StringSpan(heading),
                StringSpan("Rendered via effect_html with per-request nonce."),
                StringSpan("window.__pageBoot = true;"),
                env.asgi_payload_allocator(),
                8192,
            )
            var cl = pinned.content_language_header()
            var hdrs = HeaderBuf[4]()
            _ = hdrs.push_static["content-type", "text/html; charset=utf-8"]()
            if cl == "fr-ca":
                _ = hdrs.push_static["content-language", "fr-ca"]()
            else:
                _ = hdrs.push_static["content-language", "en-us"]()
            _ = hdrs.push_static["vary", "Accept-Language"]()
            return asgi_send_http_complete[AsgiError, _WebHostEnv, 4](
                c, _id_asgi_err, UInt16(200), hdrs, body^
            )
        except:
            return (
                HttpResponseHandle.begin(conn)
                .complete_static[500, "text/plain", AsgiError, _WebHostEnv](
                    c, _id_asgi_err, "render-error"
                )
                .map_with_storage[Int, NoneType, _drop_http_done](c, 0)
            )

    # Route 3: `/dashboard` -> operator-authorized HTML dashboard via `effect_html`
    if route_id == 3:
        var op_hdr = _find_header_value(scope, "x-operator")
        var authorized = op_hdr == "ok"
        if not authorized:
            return (
                HttpResponseHandle.begin(conn)
                .complete_static[403, "text/plain", AsgiError, _WebHostEnv](
                    c, _id_asgi_err, "forbidden"
                )
                .map_with_storage[Int, NoneType, _drop_http_done](c, 0)
            )
        try:
            var snap = env.services.sampler.sample_now()
            var avail = env.services.availability.evaluate(
                PROBE_ROLE_READINESS, True
            )
            var ctx = WebHtmlContext.from_scope(scope, StringSpan("en-us"))
            var body = env.services.dashboard.render_page_bytes(
                True,
                ctx,
                StringSpan("Operator Telemetry"),
                snap,
                avail,
                env.asgi_payload_allocator(),
            )
            var hdrs = HeaderBuf[2]()
            _ = hdrs.push_static["content-type", "text/html; charset=utf-8"]()
            return asgi_send_http_complete[AsgiError, _WebHostEnv, 2](
                c, _id_asgi_err, UInt16(200), hdrs, body^
            )
        except:
            return (
                HttpResponseHandle.begin(conn)
                .complete_static[500, "text/plain", AsgiError, _WebHostEnv](
                    c, _id_asgi_err, "dashboard-error"
                )
                .map_with_storage[Int, NoneType, _drop_http_done](c, 0)
            )

    # Route 4: `/dashboard/live` -> operator-authorized Datastar SSE live telemetry stream!
    if route_id == 4:
        var op_hdr = _find_header_value(scope, "x-operator")
        if op_hdr != "ok":
            return (
                HttpResponseHandle.begin(conn)
                .complete_static[403, "text/plain", AsgiError, _WebHostEnv](
                    c, _id_asgi_err, "forbidden"
                )
                .map_with_storage[Int, NoneType, _drop_http_done](c, 0)
            )
        try:
            var snap = env.services.sampler.sample_now()
            var avail = env.services.availability.evaluate(
                PROBE_ROLE_READINESS, True
            )
            var handle = HttpResponseHandle.begin(conn)
            return stream_dashboard_telemetry_sse[
                AsgiError, _WebHostEnv, _id_asgi_err, _on_asgi_mem
            ](
                env.services.dashboard,
                True,
                handle^,
                c,
                snap,
                avail,
                env.asgi_payload_allocator(),
                StringSpan("42"),
            ).map_with_storage[
                Int, NoneType, _drop_http_done
            ](
                c, 0
            )
        except:
            return (
                HttpResponseHandle.begin(conn)
                .complete_static[500, "text/plain", AsgiError, _WebHostEnv](
                    c, _id_asgi_err, "sse-error"
                )
                .map_with_storage[Int, NoneType, _drop_http_done](c, 0)
            )

    # Route 5: `/compress` -> repetitive 2KB payload verifying native Tower zstd compression!
    if route_id == 5:
        var text = String(capacity_bytes=2048)
        for _ in range(64):
            text += "mandrill-web-zstd-compression-ok-"
        var raw = text.as_bytes()
        try:
            var alloc = env.asgi_payload_allocator().allocate_bytes(len(raw), 1)
            var dst = alloc.mutable_span()
            for i in range(len(raw)):
                dst[i] = raw[i]
            var body = AsgiBytes.from_allocation(
                env.asgi_payload_allocator(), alloc^
            )
            var hdrs = HeaderBuf[2]()
            _ = hdrs.push_static["content-type", "text/plain; charset=utf-8"]()
            return asgi_send_http_complete[AsgiError, _WebHostEnv, 2](
                c, _id_asgi_err, UInt16(200), hdrs, body^
            )
        except:
            return (
                HttpResponseHandle.begin(conn)
                .complete_static[500, "text/plain", AsgiError, _WebHostEnv](
                    c, _id_asgi_err, "compress-alloc-error"
                )
                .map_with_storage[Int, NoneType, _drop_http_done](c, 0)
            )

    # Route 6: `/upload` -> small body passes; >64 bytes rejected with 413 by Rust BodyLimit!
    if route_id == 6:
        return (
            HttpResponseHandle.begin(conn)
            .complete_static[200, "text/plain", AsgiError, _WebHostEnv](
                c, _id_asgi_err, "upload-ok"
            )
            .map_with_storage[Int, NoneType, _drop_http_done](c, 0)
        )

    # Route 7: `/dashboard/live-watch` -> continuous WatchReceiver-subscribed Datastar SSE (max_events=2)
    if route_id == 7:
        var op_hdr = _find_header_value(scope, "x-operator")
        if op_hdr != "ok":
            return (
                HttpResponseHandle.begin(conn)
                .complete_static[403, "text/plain", AsgiError, _WebHostEnv](
                    c, _id_asgi_err, "forbidden"
                )
                .map_with_storage[Int, NoneType, _drop_http_done](c, 0)
            )
        try:
            var avail = env.services.availability.evaluate(
                PROBE_ROLE_READINESS, True
            )
            var handle = HttpResponseHandle.begin(conn)
            return stream_dashboard_live_sse[
                AsgiError, _WebHostEnv, _id_asgi_err, _on_asgi_mem
            ](
                env.services.dashboard,
                True,
                env.services.sampler,
                avail,
                handle^,
                c,
                max_events=2,
                event_prefix=StringSpan("live"),
            ).map_with_storage[
                Int, NoneType, _drop_http_done
            ](
                c, 0
            )
        except:
            return (
                HttpResponseHandle.begin(conn)
                .complete_static[500, "text/plain", AsgiError, _WebHostEnv](
                    c, _id_asgi_err, "live-sse-error"
                )
                .map_with_storage[Int, NoneType, _drop_http_done](c, 0)
            )

    return (
        HttpResponseHandle.begin(conn)
        .complete_static[404, "text/plain", AsgiError, _WebHostEnv](
            c, _id_asgi_err, "not-found"
        )
        .map_with_storage[Int, NoneType, _drop_http_done](c, 0)
    )


# ---------------------------------------------------------------------------
# POSIX Loopback HTTP/1.1 Wire Client Helpers
# ---------------------------------------------------------------------------


def _raw_http_exchange_bytes(port: UInt16, raw_req: String) -> List[UInt8]:
    var out = List[UInt8]()
    var fd = external_call["socket", c_int](c_int(2), c_int(1), c_int(0))
    if fd < 0:
        return out^
    var sa = Array[UInt8, 16](fill=UInt8(0))
    comptime if CompilationTarget.is_macos():
        sa[0] = UInt8(16)
        sa[1] = UInt8(2)
    else:
        sa[0] = UInt8(2)
        sa[1] = UInt8(0)
    sa[2] = UInt8((Int(port) >> 8) & 0xFF)
    sa[3] = UInt8(Int(port) & 0xFF)
    sa[4] = UInt8(127)
    sa[5] = UInt8(0)
    sa[6] = UInt8(0)
    sa[7] = UInt8(1)
    if external_call["connect", c_int](fd, Pointer(to=sa[0]), c_int(16)) != 0:
        _ = external_call["close", c_int](fd)
        return out^
    var req_bytes = raw_req.as_bytes()
    _ = external_call["send", c_size_t](
        fd, req_bytes.unsafe_ptr(), c_size_t(len(req_bytes)), c_int(0)
    )
    var buf = Array[UInt8, 2048](fill=UInt8(0))
    while True:
        var n = external_call["recv", Int](
            fd, Pointer(to=buf[0]), c_size_t(2048), c_int(0)
        )
        if n <= 0:
            break
        for i in range(n):
            out.append(buf[i])
    _ = external_call["close", c_int](fd)
    return out^


def _raw_http_exchange(port: UInt16, raw_req: String) -> String:
    var raw = _raw_http_exchange_bytes(port, raw_req)
    var out = String(capacity_bytes=len(raw))
    for i in range(len(raw)):
        out += chr(Int(raw[i]))
    return out^


def _extract_csp_nonce(resp: String) -> String:
    """Extract hex nonce from `'nonce-<hex>'` inside response headers."""
    var b = resp.as_bytes()
    var n = len(b)
    var needle = String("'nonce-")
    var nb = needle.as_bytes()
    var m = len(nb)
    for i in range(n - m):
        var match_ok = True
        for j in range(m):
            if b[i + j] != nb[j]:
                match_ok = False
                break
        if match_ok:
            var start = i + m
            var end = start
            while end < n and b[end] != UInt8(ord("'")):
                end += 1
            var out = String(capacity_bytes=end - start)
            for k in range(start, end):
                out += chr(Int(b[k]))
            return out^
    return String("")


def _find_header_body_split(raw: List[UInt8]) -> Int:
    """Return byte index immediately after `\r\n\r\n`, or -1 if not found."""
    var n = len(raw)
    if n < 4:
        return -1
    for i in range(n - 3):
        if (
            raw[i] == UInt8(13)
            and raw[i + 1] == UInt8(10)
            and raw[i + 2] == UInt8(13)
            and raw[i + 3] == UInt8(10)
        ):
            return i + 4
    return -1


def _bytes_prefix_ascii(raw: List[UInt8], limit: Int) -> String:
    var end = limit if limit < len(raw) else len(raw)
    var out = String(capacity_bytes=end)
    for i in range(end):
        out += chr(Int(raw[i]))
    return out^


struct _LiveWebProbe(Movable, UnsafeAuditedCapture):
    var web_port: UInt16
    var prom_port: UInt16
    var sampler: RuntimeSampler

    @staticmethod
    def audit_capture():
        pass

    def __init__(
        out self,
        web_port: UInt16,
        prom_port: UInt16,
        var sampler: RuntimeSampler,
    ):
        self.web_port = web_port
        self.prom_port = prom_port
        self.sampler = sampler^


def _raw_http_sse_two_events(
    port: UInt16, raw_req: String, sampler: RuntimeSampler
) -> String:
    """Open SSE connection, wait for initial snapshot frame, trigger `sampler.sample_now()`, then read until EOF.
    """
    var fd = external_call["socket", c_int](c_int(2), c_int(1), c_int(0))
    if fd < 0:
        return String("")
    var sa = Array[UInt8, 16](fill=UInt8(0))
    comptime if CompilationTarget.is_macos():
        sa[0] = UInt8(16)
        sa[1] = UInt8(2)
    else:
        sa[0] = UInt8(2)
        sa[1] = UInt8(0)
    sa[2] = UInt8((Int(port) >> 8) & 0xFF)
    sa[3] = UInt8(Int(port) & 0xFF)
    sa[4] = UInt8(127)
    sa[5] = UInt8(0)
    sa[6] = UInt8(0)
    sa[7] = UInt8(1)
    if external_call["connect", c_int](fd, Pointer(to=sa[0]), c_int(16)) != 0:
        _ = external_call["close", c_int](fd)
        return String("")
    var req_bytes = raw_req.as_bytes()
    _ = external_call["send", c_size_t](
        fd, req_bytes.unsafe_ptr(), c_size_t(len(req_bytes)), c_int(0)
    )
    var out = String()
    var triggered = False
    var buf = Array[UInt8, 2048](fill=UInt8(0))
    while True:
        var n = external_call["recv", Int](
            fd, Pointer(to=buf[0]), c_size_t(2048), c_int(0)
        )
        if n <= 0:
            break
        for i in range(n):
            out += chr(Int(buf[i]))
        if not triggered and "event: datastar-patch-signals" in out:
            triggered = True
            try:
                _ = sampler.sample_now()
            except err:
                _ = err^
    _ = external_call["close", c_int](fd)
    return out^


def _live_web_client_job(ctx: c_size_t) abi(.c) -> Int32:
    var p = Pointer[_LiveWebProbe, ImmUnsafeUntrackedOrigin](
        unsafe_from_address=Int(ctx)
    )
    var web_port = p[].web_port
    var prom_port = p[].prom_port

    # 1. All 6 canonical availability endpoints (`/health`, `/healthz`, `/ready`, `/readyz`, `/live`, `/livez`)
    var op_paths = List[String]()
    op_paths.append(String("/health"))
    op_paths.append(String("/healthz"))
    op_paths.append(String("/ready"))
    op_paths.append(String("/readyz"))
    op_paths.append(String("/live"))
    op_paths.append(String("/livez"))
    for i in range(len(op_paths)):
        var r = _raw_http_exchange(
            web_port,
            "GET "
            + op_paths[i]
            + " HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
        )
        if (
            "200 OK" not in r
            or '"status":"ok"' not in r
            or "x-content-type-options: nosniff" not in r
        ):
            return Int32(10 + i)

    # 2. Tier-1 OutputCache hit (`/cached` unauthenticated) vs bypass (`Authorization`)
    var r_hit = _raw_http_exchange(
        web_port,
        "GET /cached HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
    )
    if (
        "200 OK" not in r_hit
        or "cached-public-html" not in r_hit
        or "x-frame-options: DENY" not in r_hit
    ):
        return Int32(20)
    var r_auth_bypass = _raw_http_exchange(
        web_port,
        (
            "GET /cached HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer"
            " tok\r\nConnection: close\r\n\r\n"
        ),
    )
    if (
        "200 OK" not in r_auth_bypass
        or "uncached-dynamic-fallback" not in r_auth_bypass
    ):
        return Int32(21)

    # 2b. Tier-1 OutputCache hit on `/cached-custom` MUST preserve actual status (203), content_type, & stored headers!
    var r_custom = _raw_http_exchange(
        web_port,
        (
            "GET /cached-custom HTTP/1.1\r\nHost: localhost\r\nConnection:"
            " close\r\n\r\n"
        ),
    )
    if (
        "203" not in r_custom
        or "content-type: application/json; charset=utf-8" not in r_custom
        or "vary: Accept-Language" not in r_custom
        or "x-cache-tag: menu-v7" not in r_custom
        or '{"item":"cortado"}' not in r_custom
    ):
        return Int32(22)

    # 3. Tier-1 `/quick-page` -> CSP nonce in header matches `<script nonce="...">` in body
    var r_q = _raw_http_exchange(
        web_port,
        (
            "GET /quick-page HTTP/1.1\r\nHost: localhost\r\nConnection:"
            " close\r\n\r\n"
        ),
    )
    var q_nonce = _extract_csp_nonce(r_q)
    if (
        "200 OK" not in r_q
        or len(q_nonce.as_bytes()) < 16
        or ('nonce="' + q_nonce + '"') not in r_q
        or 'lang="fr-ca"' not in r_q
        or "Bonjour Rapide" not in r_q
    ):
        return Int32(30)

    # 4. Tier-2 `/page` over plain HTTP (NO HSTS) vs trusted `X-Forwarded-Proto: https` (WITH HSTS)
    var r_http = _raw_http_exchange(
        web_port,
        (
            "GET /page HTTP/1.1\r\nHost: localhost\r\nAccept-Language: fr-CA,"
            " en;q=0.5\r\nConnection: close\r\n\r\n"
        ),
    )
    var n1 = _extract_csp_nonce(r_http)
    if (
        "200 OK" not in r_http
        or "strict-transport-security:" in r_http
        or len(n1.as_bytes()) < 16
        or ('nonce="' + n1 + '"') not in r_http
        or "Bonjour Mojo!" not in r_http
        or "content-language: fr-ca" not in r_http
        or "x-web-tag: alpha" not in r_http
        or "x-web-tag: beta" not in r_http
    ):
        return Int32(40)

    var r_https = _raw_http_exchange(
        web_port,
        (
            "GET /page HTTP/1.1\r\nHost: localhost\r\nX-Forwarded-Proto:"
            " https\r\nX-Forwarded-For: 203.0.113.10\r\nAccept-Language:"
            " en-US\r\nConnection: close\r\n\r\n"
        ),
    )
    var n2 = _extract_csp_nonce(r_https)
    if (
        "200 OK" not in r_https
        or "strict-transport-security: max-age=31536000; includeSubDomains; preload"
        not in r_https
        or len(n2.as_bytes()) < 16
        or n2 == n1
        or ('nonce="' + n2 + '"') not in r_https
        or "Hello Mojo!" not in r_https
    ):
        return Int32(41)

    # 5. CORS preflight OPTIONS `/page`
    var r_cors = _raw_http_exchange(
        web_port,
        (
            "OPTIONS /page HTTP/1.1\r\nHost: localhost\r\nOrigin:"
            " https://app.example\r\nAccess-Control-Request-Method:"
            " GET\r\nConnection: close\r\n\r\n"
        ),
    )
    if (
        "access-control-allow-origin: https://app.example" not in r_cors
        or "access-control-allow-credentials: true" not in r_cors
    ):
        return Int32(50)

    # 6. Native zstd compression on `/compress` -> `content-encoding: zstd` + Zstd magic bytes `0x28 0xB5 0x2F 0xFD`!
    var r_zstd_raw = _raw_http_exchange_bytes(
        web_port,
        (
            "GET /compress HTTP/1.1\r\nHost: localhost\r\nAccept-Encoding:"
            " zstd\r\nConnection: close\r\n\r\n"
        ),
    )
    var split = _find_header_body_split(r_zstd_raw)
    if split < 0:
        return Int32(60)
    var hdr_str = _bytes_prefix_ascii(r_zstd_raw, split)
    if "200 OK" not in hdr_str or "content-encoding: zstd" not in hdr_str:
        return Int32(61)
    # Locate Zstd magic frame header (0x28 0xB5 0x2F 0xFD) in response body (handles chunked or identity framing)
    var found_zstd_magic = False
    for i in range(split, len(r_zstd_raw) - 3):
        if (
            r_zstd_raw[i] == UInt8(0x28)
            and r_zstd_raw[i + 1] == UInt8(0xB5)
            and r_zstd_raw[i + 2] == UInt8(0x2F)
            and r_zstd_raw[i + 3] == UInt8(0xFD)
        ):
            found_zstd_magic = True
            break
    if not found_zstd_magic:
        return Int32(62)

    # 7. BodyLimit 413 rejection on oversized POST `/upload`
    var big_body = String(capacity_bytes=128)
    for _ in range(128):
        big_body += "A"
    var r_413 = _raw_http_exchange(
        web_port,
        "POST /upload HTTP/1.1\r\nHost: localhost\r\nContent-Length:"
        " 128\r\nConnection: close\r\n\r\n"
        + big_body,
    )
    if "413" not in r_413:
        return Int32(70)

    # 8. ProtectedDashboard HTML page (403 unauthorized -> 200 authorized with Datastar init)
    var r_d403 = _raw_http_exchange(
        web_port,
        (
            "GET /dashboard HTTP/1.1\r\nHost: localhost\r\nConnection:"
            " close\r\n\r\n"
        ),
    )
    if "403" not in r_d403:
        return Int32(80)
    var r_d200 = _raw_http_exchange(
        web_port,
        (
            "GET /dashboard HTTP/1.1\r\nHost: localhost\r\nX-Operator:"
            " ok\r\nConnection: close\r\n\r\n"
        ),
    )
    if (
        "200 OK" not in r_d200
        or 'id="runtime-snapshot"' not in r_d200
        or "data-init=" not in r_d200
        or "Operator Telemetry" not in r_d200
    ):
        return Int32(81)

    # 9. ProtectedDashboard Datastar SSE stream (`/dashboard/live`)
    var r_sse = _raw_http_exchange(
        web_port,
        (
            "GET /dashboard/live HTTP/1.1\r\nHost: localhost\r\nX-Operator:"
            " ok\r\nConnection: close\r\n\r\n"
        ),
    )
    if (
        "200 OK" not in r_sse
        or "content-type: text/event-stream" not in r_sse
        or "event: datastar-patch-elements" not in r_sse
        or "data: selector #runtime-snapshot" not in r_sse
        or "event: datastar-patch-signals" not in r_sse
    ):
        return Int32(90)

    # 9b. Live continuous WatchReceiver Datastar SSE (`/dashboard/live-watch`, max_events=2)
    var before_ver: UInt64
    try:
        before_ver = p[].sampler.latest().version
    except err:
        _ = err^
        return Int32(91)
    var r_live_sse = _raw_http_sse_two_events(
        web_port,
        (
            "GET /dashboard/live-watch HTTP/1.1\r\nHost:"
            " localhost\r\nX-Operator: ok\r\nConnection: close\r\n\r\n"
        ),
        p[].sampler,
    )
    var first_id = String("id: live-") + String(before_ver)
    var second_id = String("id: live-") + String(before_ver + UInt64(1))
    if (
        "200 OK" not in r_live_sse
        or "content-type: text/event-stream" not in r_live_sse
        or first_id not in r_live_sse
        or second_id not in r_live_sse
        or "event: datastar-patch-elements" not in r_live_sse
        or "event: datastar-patch-signals" not in r_live_sse
    ):
        return Int32(92)

    # 10. Isolated loopback Prometheus `/metrics` scrape!
    var r_prom = _raw_http_exchange(
        prom_port,
        "GET /metrics HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n",
    )
    if (
        "200 OK" not in r_prom
        or "web_requests_total 7" not in r_prom
        or "web_active_sessions 3" not in r_prom
        or "web_latency_seconds_count 1" not in r_prom
    ):
        return Int32(100)

    return Int32(0)


def _release_web_probe_slot(
    cap: SharedSlot[_LiveWebProbe], var code: Int32, mut env: _WebHostEnv
) -> Effect[Int32, AsgiError, _WebHostEnv]:
    var c: EffectConstruction[AsgiError, _WebHostEnv]
    try:
        c = EffectConstruction[AsgiError, _WebHostEnv](
            env.memory().try_clone(), _on_asgi_mem
        )
    except err:
        return Effect[Int32, AsgiError, _WebHostEnv].refused(err^, _on_asgi_mem)
    return Effect[Int32, AsgiError, _WebHostEnv].succeed[_on_asgi_mem](
        code, c.memory()
    )


def _use_live_web_host_inner(
    cap: UInt16, var ignored: NoneType, mut env: _WebHostEnv
) -> Effect[Int32, AsgiError, _WebHostEnv]:
    var c: EffectConstruction[AsgiError, _WebHostEnv]
    try:
        c = EffectConstruction[AsgiError, _WebHostEnv](
            env.memory().try_clone(), _on_asgi_mem
        )
    except err:
        return Effect[Int32, AsgiError, _WebHostEnv].refused(err^, _on_asgi_mem)
    try:
        var prom_port = env.services.stats.value().prom_port
        var payload_slot = (
            env.memory()
            .reserve[_LiveWebProbe]()
            .initialize(
                _LiveWebProbe(cap, prom_port, env.services.sampler.try_clone())
            )
            .share()
        )
        var raw_ctx = c_size_t(Int(payload_slot._unsafe_mut_pointer()))
        return asgi_tokio_blocking[AsgiError, _WebHostEnv](
            c, _id_asgi_err, raw_ctx, _live_web_client_job
        ).flat_map_with_storage[
            SharedSlot[_LiveWebProbe], Int32, _release_web_probe_slot
        ](
            c, payload_slot^
        )
    except err:
        return Effect[Int32, AsgiError, _WebHostEnv].refused(err^, _on_asgi_mem)


def _use_live_web_host(
    host: AsgiHost,
    c: EffectConstruction[AsgiError, _WebHostEnv],
) -> Effect[Int32, AsgiError, _WebHostEnv]:
    var mem: PreparedMemory
    try:
        mem = c.memory().try_clone()
    except err:
        return Effect[Int32, AsgiError, _WebHostEnv].refused(err^, _on_asgi_mem)
    return (
        Effect[NoneType, AsgiError, _WebHostEnv]
        .succeed[_on_asgi_mem](NoneType(), mem)
        .flat_map_with_storage[UInt16, Int32, _use_live_web_host_inner](
            c, host.port()
        )
    )


# ---------------------------------------------------------------------------
# Main Test Entrypoint
# ---------------------------------------------------------------------------


def main() raises:
    # -----------------------------------------------------------------------
    # 1. C-ABI Layout Locks & All Compile-Time Policy Proofs
    # -----------------------------------------------------------------------
    assert_web_c_abi_layouts()
    var hsts_pol = StaticHstsPolicy[31536000, True, True]()
    var cors_pol = StaticCorsPolicy[False, True, 600]()
    _ = StaticCorsPolicy[True, False, 0]()
    _ = StaticCspDirective["default-src", "'self'"]()
    _ = StaticCspDirective["object-src", "'none'"]()
    _ = StaticCsp[
        DefaultSrc="'self'",
        ScriptSrc="'self'",
        StyleSrc="'self'",
        ObjectSrc="'none'",
        FrameAncestors="'none'",
    ]()
    _ = StaticMethodOverride["X-HTTP-Method-Override"]()
    _ = StaticCultureId["en-US"]()
    _ = StaticCultureId["fr-CA"]()
    _ = StaticCultureId["zh-Hant-HK"]()
    var out_pol_static = StaticFiniteOutputPolicy[4096, 16, 60]()
    assert_equal(hsts_pol.max_age_seconds(), UInt64(31536000))
    assert_equal(cors_pol.max_age_seconds(), UInt64(600))
    assert_equal(
        StaticMethodOverride["X-HTTP-Method-Override"].header_name(),
        StaticString("X-HTTP-Method-Override"),
    )
    assert_equal(StaticCultureId["en-US"].tag(), StaticString("en-US"))
    assert_equal(StaticCultureId["fr-CA"].tag(), StaticString("fr-CA"))
    var explicit_vite = ViteAssetPolicy(
        url_prefix="/assets/",
        logical_cache_control="public, max-age=300",
        immutable_cache_control="public, max-age=31536000, immutable",
    )
    assert_equal(explicit_vite.url_prefix, StaticString("/assets/"))

    # Pure-Mojo `comptime` EmbeddedViteAssets (ZERO Zig codegen, ZERO C shims)
    comptime TestViteAssets = EmbeddedViteAssets["tests/fixtures/vite_static"]
    TestViteAssets.verify_assets_comptime()
    assert_equal(TestViteAssets.asset_count(), 5)
    assert_equal(
        TestViteAssets.asset_url["assets/app.css"](),
        StaticString("/static/css/app.1a2b3c4d.css"),
    )
    assert_equal(
        TestViteAssets.asset_url["assets/app.js"](),
        StaticString("/static/js/app.9f8e7d6c.js"),
    )
    assert_equal(
        TestViteAssets.asset_url["app.css"](),
        StaticString("/static/css/app.1a2b3c4d.css"),
    )
    assert_equal(
        EmbeddedViteAssets[
            "tests/fixtures/vite_static", "/assets"
        ].asset_url["assets/app.css"](),
        StaticString("/assets/css/app.1a2b3c4d.css"),
    )
    guard case .some(css_prefixed) = TestViteAssets.lookup(
        StringSpan("/static/css/app.1a2b3c4d.css")
    ) else:
        raise Error("expected prefixed Vite CSS asset hit")
    var css_view: StaticAssetView = css_prefixed
    assert_true(css_view.is_immutable)
    assert_equal(
        css_view.content_type, StaticString("text/css; charset=utf-8")
    )
    assert_equal(
        String(StringSpan(unsafe_from_utf8=css_view.bytes)),
        String("body{margin:0}\n"),
    )
    assert_equal(len(css_view.etag.as_bytes()), 18)
    assert_equal(len(css_view.as_static_asgi_bytes()), 15)
    guard case .some(css_rel) = TestViteAssets.lookup(
        StringSpan("css/app.1a2b3c4d.css")
    ) else:
        raise Error("expected relative Vite CSS asset hit")
    assert_true(css_rel.is_immutable)
    assert_equal(css_rel.etag, css_prefixed.etag)
    guard case .some(css_alias) = TestViteAssets.lookup(
        StringSpan("/static/assets/app.css")
    ) else:
        raise Error("expected logical manifest alias asset hit")
    assert_false(css_alias.is_immutable)
    assert_equal(css_alias.etag, css_prefixed.etag)
    guard case .some(robots_view) = TestViteAssets.lookup(
        StringSpan("/static/robots.txt")
    ) else:
        raise Error("expected unhashed robots.txt asset hit")
    assert_false(robots_view.is_immutable)
    assert_equal(
        robots_view.content_type, StaticString("text/plain; charset=utf-8")
    )
    assert_false(
        Bool(TestViteAssets.lookup(StringSpan("/static/../manifest.json")))
    )
    assert_false(Bool(TestViteAssets.lookup(StringSpan("/static/manifest.json"))))
    assert_false(Bool(TestViteAssets.lookup(StringSpan("/static/missing.css"))))

    # Native Mojo 1.3 enums: WebErrorKind, CspDirectiveKind, LocaleFallbackMode
    var web_cfg_err = WebError.from_kind(
        WebErrorKind.configuration, String("enum check")
    )
    assert_equal(web_cfg_err.error_kind(), WebErrorKind.configuration)
    assert_equal(web_cfg_err.kind, WEB_ERR_CONFIGURATION)
    guard case .some(csp_dir) = CspDirectiveKind.from_wire(
        CSP_DIR_SCRIPT_SRC
    ) else:
        raise Error("expected CspDirectiveKind.script_src")
    assert_equal(csp_dir, CspDirectiveKind.script_src)
    assert_equal(csp_dir.directive_name(), StaticString("script-src"))
    guard case .some(csp_by_name) = CspDirectiveKind.from_name("object-src") else:
        raise Error("expected CspDirectiveKind.object_src")
    assert_equal(csp_by_name, CspDirectiveKind.object_src)
    guard case .some(fb_mode) = LocaleFallbackMode.from_wire(
        LocaleFallbackMode.primary_language_prefix.to_wire()
    ) else:
        raise Error("expected LocaleFallbackMode.primary_language_prefix")
    assert_equal(fb_mode, LocaleFallbackMode.primary_language_prefix)
    var explicit_i18n = I18nJsonPolicy(
        url_prefix="/i18n/",
        cache_control="public, max-age=300",
    )
    assert_equal(explicit_i18n.url_prefix, StaticString("/i18n/"))
    var explicit_html_ctx = WebHtmlContext(
        String("nonce123"), String("en-us"), String("csrf-tok")
    )
    var csrf_builder = explicit_html_ctx.builder_all_caps("_csrf")
    assert_equal(csrf_builder._csrf_field_name, StaticString("_csrf"))

    # -----------------------------------------------------------------------
    # 2. Demand Sizing & Whole-Program Disjoint MemoryPlan
    # -----------------------------------------------------------------------
    var base_web_cap = WebCapacities(
        method_override_form_bytes=UInt32(4096),
        method_override_form_fields=UInt32(16),
        prometheus_max_scrapes=UInt32(4),
        prometheus_output_bytes=UInt32(65536),
        prometheus_collector_capacity=UInt32(16),
        prometheus_metric_name_bytes=UInt32(128),
        prometheus_body_frames=UInt32(4),
        prometheus_body_chunk_bytes=UInt32(4096),
        prometheus_host_drain_timeout_ms=UInt32(2000),
        prometheus_panic_message_bytes=UInt32(256),
        max_csp_header_bytes=UInt32(2048),
        max_concurrent_requests=UInt32(32),
        diagnostics_concurrency=UInt32(2),
        sql_probe_concurrency=UInt32(2),
        prometheus_enabled=True,
    )
    var base_web_demand = query_web_demand(base_web_cap)
    comptime CT_WEB_CAP = WebCapacities(
        method_override_form_bytes=UInt32(4096),
        method_override_form_fields=UInt32(16),
        prometheus_max_scrapes=UInt32(4),
        prometheus_output_bytes=UInt32(65536),
        prometheus_collector_capacity=UInt32(16),
        prometheus_metric_name_bytes=UInt32(128),
        prometheus_body_frames=UInt32(4),
        prometheus_body_chunk_bytes=UInt32(4096),
        prometheus_host_drain_timeout_ms=UInt32(2000),
        prometheus_panic_message_bytes=UInt32(256),
        max_csp_header_bytes=UInt32(2048),
        max_concurrent_requests=UInt32(32),
        diagnostics_concurrency=UInt32(2),
        sql_probe_concurrency=UInt32(2),
        prometheus_enabled=True,
    )
    comptime CT_WEB_DEMAND = comptime_query_web_demand[CT_WEB_CAP]()
    var ct_web_demand: ComptimeDemand = CT_WEB_DEMAND
    assert_equal(
        ct_web_demand.min_total_bytes, base_web_demand.min_total_segment_bytes
    )
    assert_equal(
        ct_web_demand.required_alignment, base_web_demand.required_alignment
    )
    assert_true(base_web_demand.min_total_segment_bytes > 0)
    assert_true(base_web_demand.hook_startup_recipe_frames > 0)
    assert_true(base_web_demand.hook_per_request_recipe_frames > 0)
    assert_true(base_web_demand.hook_recipe_frame_bytes > 0)
    assert_true(base_web_demand.hook_recipe_frame_align >= 8)
    assert_true(base_web_demand.hook_work_frame_bytes > 0)
    assert_true(base_web_demand.hook_work_frame_align >= 8)
    assert_true(base_web_demand.method_override_form_bytes > 0)
    assert_equal(base_web_demand.csp_response_header_bytes, 2048)
    assert_true(base_web_demand.csp_response_header_pool_bytes > 32 * 2048)
    assert_equal(base_web_demand.auth_admission_bytes, 0)

    # Zero silent clamps: invalid `auth_max_in_flight == 0 && auth_queue_limit > 0` rejected!
    var bad_auth_cap = base_web_cap.with_auth_admission(UInt32(0), UInt32(2))
    var rejected_bad_auth = False
    try:
        _ = query_web_demand(bad_auth_cap)
    except err:
        rejected_bad_auth = True
        _ = err^
    assert_true(rejected_bad_auth)

    # Enabling security-stage admission increases `auth_admission_bytes` and `min_host_ext_bytes`.
    var web_cap = base_web_cap.with_auth_admission(UInt32(8), UInt32(4))
    var web_demand = query_web_demand(web_cap)
    assert_true(web_demand.min_total_segment_bytes > 0)
    assert_true(
        web_demand.required_alignment >= 8
        and (
            web_demand.required_alignment & (web_demand.required_alignment - 1)
        )
        == 0
    )
    assert_true(
        web_demand.min_host_ext_bytes > base_web_demand.min_host_ext_bytes
    )
    assert_true(web_demand.min_prometheus_out_bytes > 0)
    assert_true(web_demand.auth_admission_bytes > 0)
    assert_equal(
        web_demand.hook_startup_recipe_frames,
        base_web_demand.hook_startup_recipe_frames,
    )
    assert_equal(
        web_demand.hook_per_request_recipe_frames,
        base_web_demand.hook_per_request_recipe_frames,
    )

    var asgi_tokio_cfg = AsgiTokioConfig(
        worker_threads=UInt32(2),
        max_blocking_threads=UInt32(4),
        task_admission_limit=UInt32(32),
        blocking_admission_limit=UInt32(4),
        prepared_timers=UInt32(32),
        install_os_signal_cancel=False,
        diag_entries=UInt32(16),
        diag_messages=UInt32(16),
        diag_bytes_per_message=UInt32(128),
        diag_snapshots=UInt32(2),
    )
    var asgi_cap = AsgiHostCapacities(
        max_connections=UInt32(16),
        max_concurrent_requests=UInt32(16),
        max_queued_requests=UInt32(16),
        queue_wait_ms=UInt32(1000),
        body_frames_per_request=UInt32(4),
        max_body_chunk_bytes=UInt32(8192),
        native_byte_buffers=UInt32(8),
        native_bytes_per_buffer=UInt32(4096),
        max_response_header_fields=UInt32(32),
        max_response_header_bytes=UInt32(8192),
        max_ws_connections=UInt32(0),
        ws_max_message_bytes=UInt32(0),
        ws_read_buffer_bytes=UInt32(0),
        ws_write_buffer_bytes=UInt32(0),
        ws_max_write_buffer_bytes=UInt32(0),
        ws_max_frame_bytes=UInt32(0),
        max_scope_extensions=UInt32(8),
        drain_timeout_ms=UInt32(2000),
        http1_header_timeout_ms=UInt32(5000),
        idle_timeout_ms=UInt32(10000),
        protocols=ASGI_PROTOCOL_HTTP1,
        enable_websockets=False,
        enable_lifespan=False,
    )
    var asgi_floor = query_rust_demand(asgi_tokio_cfg, asgi_cap)
    var asgi_align = max(CACHE_LINE_ALIGNMENT, asgi_floor.required_alignment)
    var asgi_host_meta = asgi_floor.min_host_meta_bytes + 256 * 1024
    var asgi_tokio_b = asgi_floor.min_tokio_bytes + 128 * 1024
    var asgi_reqs_b = asgi_floor.min_requests_bytes + 128 * 1024
    var asgi_bodies_b = (
        asgi_floor.min_bodies_bytes
        + web_demand.csp_response_header_pool_bytes
        + 128 * 1024
    )
    var asgi_ws_b = asgi_floor.min_websocket_bytes
    var asgi_bridge_b = asgi_floor.min_bridge_bytes + 64 * 1024
    var asgi_rust_total = (
        asgi_host_meta
        + asgi_tokio_b
        + asgi_reqs_b
        + asgi_bodies_b
        + asgi_ws_b
        + asgi_bridge_b
        + 512 * 1024
    )
    var asgi_budget = AsgiRustSegmentBudget(
        total_segment_bytes=asgi_rust_total,
        alignment=asgi_align,
        host_meta_bytes=asgi_host_meta,
        tokio_bytes=asgi_tokio_b,
        requests_bytes=asgi_reqs_b,
        bodies_bytes=asgi_bodies_b,
        websocket_bytes=asgi_ws_b,
        bridge_bytes=asgi_bridge_b,
        optional_process_bytes=0,
    )

    var sql_cap = SqlCapacities(
        max_connections=UInt32(2),
        sessions=UInt32(2),
        frames_per_session=UInt32(4),
        row_lanes=UInt32(2),
        rows_per_lane=UInt32(8),
        max_columns_per_row=UInt32(8),
        bytes_per_row=UInt32(1024),
        column_name_bytes=UInt32(64),
        column_type_bytes=UInt32(32),
        prepared_statements=UInt32(4),
        statement_sql_bytes=UInt32(1024),
        statement_bindings=UInt32(8),
        statement_binding_bytes=UInt32(512),
        prepared_batches=UInt32(2),
        statements_per_batch=UInt32(4),
        result_outputs=UInt32(2),
        rows_per_output=UInt32(16),
        cleanup_buffers=UInt32(8),
        cleanup_retained_entries=UInt32(8),
        panic_slots=UInt32(8),
        panic_bytes_per_message=UInt32(256),
        recipe_frames=UInt32(16),
    )
    var sql_demand = query_sql_demand(sql_cap)
    var sql_align = max(CACHE_LINE_ALIGNMENT, sql_demand.required_alignment)
    var sql_total_bytes = sql_demand.min_total_bytes + 1024 * 1024

    var web_align = max(CACHE_LINE_ALIGNMENT, web_demand.required_alignment)
    var web_seg_bytes = web_demand.min_total_segment_bytes

    var asgi_rust_cap = asgi_rust_total + 512 * 1024
    var sql_seg_cap = sql_total_bytes + 256 * 1024
    var web_seg_cap = web_seg_bytes

    var p_asgi_rust = Partition[_AsgiRustSeg](
        1, asgi_rust_cap, alignment=asgi_align
    )
    var p_asgi_driver = Partition[_AsgiDriverSeg](
        1024, 4096, alignment=CACHE_LINE_ALIGNMENT
    )
    var p_asgi_payload = Partition[_AsgiPayloadSeg](
        128, 8192, alignment=CACHE_LINE_ALIGNMENT
    )
    var p_asgi_cleanup = Partition[_AsgiCleanupSeg](
        128, 4096, alignment=CACHE_LINE_ALIGNMENT
    )
    var p_sql = Partition[_SqlSeg](2, sql_seg_cap, alignment=sql_align)
    var p_web = Partition[_WebSeg](1, web_seg_cap, alignment=web_align)
    var p_cache = Partition[_CacheSeg](64, 4096, alignment=CACHE_LINE_ALIGNMENT)
    var p_control = Partition[_ControlSeg](
        1024, 4096, alignment=CACHE_LINE_ALIGNMENT
    )
    var p_sibling = Partition[_SiblingSeg](
        8, 4096, alignment=CACHE_LINE_ALIGNMENT
    )

    var plan_align = max(asgi_align, max(sql_align, web_align))
    var total_plan_bytes = PreparedMemory.storage_bytes(0, 0, plan_align)
    total_plan_bytes = (
        align_up(total_plan_bytes, p_asgi_rust.alignment)
        + p_asgi_rust.storage_bytes()
    )
    total_plan_bytes = (
        align_up(total_plan_bytes, p_asgi_driver.alignment)
        + p_asgi_driver.storage_bytes()
    )
    total_plan_bytes = (
        align_up(total_plan_bytes, p_asgi_payload.alignment)
        + p_asgi_payload.storage_bytes()
    )
    total_plan_bytes = (
        align_up(total_plan_bytes, p_asgi_cleanup.alignment)
        + p_asgi_cleanup.storage_bytes()
    )
    total_plan_bytes = (
        align_up(total_plan_bytes, p_sql.alignment) + p_sql.storage_bytes()
    )
    total_plan_bytes = (
        align_up(total_plan_bytes, p_web.alignment) + p_web.storage_bytes()
    )
    total_plan_bytes = (
        align_up(total_plan_bytes, p_cache.alignment) + p_cache.storage_bytes()
    )
    total_plan_bytes = (
        align_up(total_plan_bytes, p_control.alignment)
        + p_control.storage_bytes()
    )
    total_plan_bytes = (
        align_up(total_plan_bytes, p_sibling.alignment)
        + p_sibling.storage_bytes()
    )

    var plan = MemoryPlan(total_plan_bytes, alignment=plan_align)
    var asgi_rust_reg = plan.partition(p_asgi_rust)
    var asgi_driver_reg = plan.partition(p_asgi_driver)
    var asgi_payload_reg = plan.partition(p_asgi_payload)
    var asgi_cleanup_reg = plan.partition(p_asgi_cleanup)
    var sql_reg = plan.partition(p_sql)
    var web_reg = plan.partition(p_web)
    var cache_reg = plan.partition(p_cache)
    var control_reg = plan.partition(p_control)
    var sibling_reg = plan.partition(p_sibling)
    var sealed = plan^.seal()
    _ = sealed

    var asgi_rust_mem = asgi_rust_reg.select(
        RegionKey[_AsgiRustSeg]()
    ).try_clone()
    var asgi_driver_mem = asgi_driver_reg.select(
        RegionKey[_AsgiDriverSeg]()
    ).try_clone()
    var asgi_payload_mem = asgi_payload_reg.select(
        RegionKey[_AsgiPayloadSeg]()
    ).try_clone()
    var asgi_cleanup_mem = asgi_cleanup_reg.select(
        RegionKey[_AsgiCleanupSeg]()
    ).try_clone()
    var sql_mem = sql_reg.select(RegionKey[_SqlSeg]()).try_clone()
    var web_mem = web_reg.select(RegionKey[_WebSeg]()).try_clone()
    var cache_mem = cache_reg.select(RegionKey[_CacheSeg]()).try_clone()
    var control_mem = control_reg.select(RegionKey[_ControlSeg]()).try_clone()
    var sibling_mem = sibling_reg.select(RegionKey[_SiblingSeg]()).try_clone()

    var asgi_rust_alloc = RegionAllocator(asgi_rust_mem)
    var asgi_payload_alloc = RegionAllocator(asgi_payload_mem)
    var sql_alloc = RegionAllocator(sql_mem)
    var web_alloc = RegionAllocator(web_mem)
    var cache_alloc = RegionAllocator(cache_mem)
    var sibling_alloc = RegionAllocator(sibling_mem)

    # Touch sibling region to verify refusal isolation never affects siblings
    var sibling_probe = sibling_alloc.allocate_bytes(128, 8)
    assert_true(sibling_mem.usage().active_payload >= 128)

    # Undersized WebSegmentBudget MUST be rejected cleanly with 0 leaked bytes in WebSeg!
    var bad_budget = WebSegmentBudget(
        total_segment_bytes=web_demand.min_total_segment_bytes - 1,
        alignment=web_demand.required_alignment,
        host_ext_bytes=web_demand.min_host_ext_bytes,
        prometheus_out_bytes=web_demand.min_prometheus_out_bytes,
    )
    var refused_undersized = False
    try:
        var _bad = WebRuntimeHandle.create(
            web_alloc, control_mem, web_cap, bad_budget
        )
        _ = _bad^
    except err:
        _ = err^
        refused_undersized = True
    assert_true(refused_undersized)
    assert_equal(web_mem.usage().active_payload, 0)
    assert_true(sibling_mem.usage().active_payload >= 128)

    # Create valid WebRuntimeHandle in consumer's dedicated Region[WebSegment] at EXACT demand floor!
    var web_budget = WebSegmentBudget(
        total_segment_bytes=web_demand.min_total_segment_bytes,
        alignment=web_demand.required_alignment,
        host_ext_bytes=web_demand.min_host_ext_bytes,
        prometheus_out_bytes=web_demand.min_prometheus_out_bytes,
    )
    var web_rt = WebRuntimeHandle.create(
        web_alloc, control_mem, web_cap, web_budget
    )
    var wrep = web_rt.memory_report()
    assert_true(wrep.committed_bytes > 0)
    assert_true(wrep.host_ext.capacity_bytes >= web_demand.min_host_ext_bytes)
    assert_true(
        wrep.prometheus_out.capacity_bytes
        >= web_demand.min_prometheus_out_bytes
    )

    # Create shared Tokio runtime up front (reused across pure-Mojo Effect, SQL, ASGI, and Prometheus!)
    var asgi_rt = AsgiTokioRuntime.prepare(
        asgi_rust_alloc, asgi_driver_mem, asgi_budget, asgi_tokio_cfg
    )
    var shared_tokio = SharedTokioRuntime.from_owned_raw(
        asgi_rt.shared_tokio_handle(), control_mem
    )

    # -----------------------------------------------------------------------
    # 3. Pure-Mojo Admission (`Maintenance`, `SessionAdmission`, `enforce_rate`)
    # -----------------------------------------------------------------------
    var retry30 = RetryAfter.from_seconds(UInt64(30))
    var maint = Maintenance.create(control_mem, MAINT_OPEN, retry30)
    assert_true(maint.traffic_ready())
    assert_false(Bool(maint.decision(ADMISSION_MUTATION)))

    # Switch to ReadOnly via lazy Effect
    var pure_c = EffectConstruction[WebError, _PureWebEnv](
        control_mem.try_clone(), _on_web_mem
    )
    var set_ro_eff = maintenance_set_effect[_PureWebEnv](
        pure_c, maint, MAINT_READ_ONLY
    )
    var set_ro_exit = run_effect_exit(
        set_ro_eff^,
        _PureWebEnv(control_mem.try_clone(), asgi_rt.try_clone()),
    )
    assert_true(set_ro_exit.is_success())
    assert_equal(maint.mode(), MAINT_READ_ONLY)
    assert_false(Bool(maint.decision(ADMISSION_READ)))
    assert_false(Bool(maint.decision(ADMISSION_OPERATIONAL)))
    guard case .some(mut_rej_val) = maint.decision(ADMISSION_MUTATION) else:
        raise Error("expected mutation rejection in MAINT_READ_ONLY")
    assert_true(mut_rej_val.is_write_hold())
    assert_equal(mut_rej_val.retry_after.seconds, retry30.seconds)

    # Verify maintenance_admit_effect rejects mutation in ReadOnly
    var inner_mut = Effect[Int, WebError, _PureWebEnv].succeed[_on_web_mem](
        77, pure_c.memory()
    )
    var gated_mut = maintenance_admit_effect[
        Int, WebError, _PureWebEnv, _on_maint_reject, _on_web_mem
    ](pure_c, maint, ADMISSION_MUTATION, inner_mut^)
    var gated_exit = run_effect_exit(
        gated_mut^,
        _PureWebEnv(control_mem.try_clone(), asgi_rt.try_clone()),
    )
    assert_false(gated_exit.is_success())

    # Draining rejects reads & mutations, marks traffic_ready == False, allows operational
    maint.set_mode(MAINT_DRAINING)
    assert_false(maint.traffic_ready())
    assert_true(Bool(maint.decision(ADMISSION_READ)))
    assert_false(Bool(maint.decision(ADMISSION_OPERATIONAL)))
    maint.set_mode(MAINT_OPEN)

    # SessionAdmission bounded permits
    var sess = SessionAdmission.create(control_mem, 2, 4)
    var p1 = sess.try_acquire()
    var p2 = sess.try_acquire()
    assert_equal(sess.active(), 2)
    var full_rejected = False
    try:
        var _p3 = sess.try_acquire()
        _ = _p3^
    except err:
        _ = err^
        full_rejected = True
    assert_true(full_rejected)
    p1^.release()
    assert_equal(sess.active(), 1)
    var p3 = sess.try_acquire()
    assert_equal(sess.active(), 2)
    sess.close()
    assert_true(sess.is_closed())
    p2^.release()
    p3^.release()
    assert_equal(sess.active(), 0)

    # RateLimiter & enforce_rate over Effect + Clock
    var rl = RateLimiter.create(
        control_mem, 8, 2, Int64(1000), StringSpan("test-rate")
    )
    var d1 = rl.acquire(StringSpan("ip:1"), Int64(100), 1)
    var d2 = rl.acquire(StringSpan("ip:1"), Int64(200), 1)
    var d3 = rl.acquire(StringSpan("ip:1"), Int64(300), 1)
    assert_true(d1.allowed)
    assert_true(d2.allowed)
    assert_false(d3.allowed)
    assert_true(d3.retry_after_ms > 0)
    var d4 = rl.acquire(StringSpan("ip:1"), Int64(1200), 1)
    assert_true(d4.allowed)

    var rl_eff_ok = enforce_rate[
        Int,
        WebError,
        _PureWebEnv,
        _on_rate_denied,
        _id_web_error,
        _on_web_mem,
    ](
        pure_c,
        rl,
        String("eff-key"),
        1,
        Effect[Int, WebError, _PureWebEnv].succeed[_on_web_mem](
            99, pure_c.memory()
        ),
    )
    var rl_exit = run_effect_exit(
        rl_eff_ok^,
        _PureWebEnv(control_mem.try_clone(), asgi_rt.try_clone()),
    )
    assert_true(rl_exit.is_success())

    # RateLimiter MUST propagate MemoryRateLimitError (CapacityExceeded & ClockRegression), never swallow!
    var rl_tight = RateLimiter.create(
        control_mem, 1, 5, Int64(1000), StringSpan("test-tight")
    )
    assert_true(
        rl_tight.acquire(StringSpan("bucket:a"), Int64(1500), 1).allowed
    )
    var cap_err_raised = False
    try:
        _ = rl_tight.acquire(StringSpan("bucket:b"), Int64(1500), 1)
    except err:
        assert_equal(err.kind, WEB_ERR_REJECTED)
        cap_err_raised = True
    assert_true(cap_err_raised)
    var clk_reg_raised = False
    try:
        _ = rl_tight.acquire(StringSpan("bucket:a"), Int64(400), 1)
    except err:
        assert_equal(err.kind, WEB_ERR_CONFIGURATION)
        clk_reg_raised = True
    assert_true(clk_reg_raised)
    _ = rl_tight^

    # -----------------------------------------------------------------------
    # 4. Pure-Mojo Regional Caching (`ReadThrough`, `DependentReadThrough`, `OutputCache`)
    # -----------------------------------------------------------------------
    var rt_cache = ReadThrough.create(
        control_mem, cache_alloc, Retain.bounded(8, Int64(5000)), 4096, 64, 2
    )
    var rt_eff1 = read_through_effect[_PureWebEnv, _load_menu_item](
        pure_c, rt_cache, String("latte")
    )
    var rt_exit1 = run_effect_exit(
        rt_eff1^,
        _PureWebEnv(control_mem.try_clone(), asgi_rt.try_clone()),
    )
    assert_true(rt_exit1.is_success())
    assert_equal(rt_cache.misses(), UInt64(1))
    var rt_eff2 = read_through_effect[_PureWebEnv, _load_menu_item](
        pure_c, rt_cache, String("latte")
    )
    var rt_exit2 = run_effect_exit(
        rt_eff2^,
        _PureWebEnv(control_mem.try_clone(), asgi_rt.try_clone()),
    )
    assert_true(rt_exit2.is_success())
    assert_equal(rt_cache.hits(), UInt64(1))

    # Retain.coalescing() + async read_through_load_effect (retains 0 settled entries!)
    var coal_cache = ReadThrough.create(
        control_mem, cache_alloc, Retain.coalescing(), 4096, 64, 2
    )
    var coal_eff = read_through_load_effect[_PureWebEnv, _load_async_item](
        pure_c, coal_cache, String("espresso")
    )
    var coal_exit = run_effect_exit(
        coal_eff^,
        _PureWebEnv(control_mem.try_clone(), asgi_rt.try_clone()),
    )
    assert_true(coal_exit.is_success())
    var coal_val: String
    try:
        coal_val = coal_exit^.take()
    except reason:
        _ = reason^
        raise Error("expected coalescing load success")
    assert_equal(coal_val, String("async:espresso"))
    assert_equal(coal_cache.entry_count(), 0)
    assert_equal(coal_cache.misses(), UInt64(1))
    _ = coal_cache^

    # Bounded async read_through_load_effect populates cache and hits on second call + clear()
    var bnd_eff1 = read_through_load_effect[_PureWebEnv, _load_async_item](
        pure_c, rt_cache, String("mocha")
    )
    var bnd_exit1 = run_effect_exit(
        bnd_eff1^,
        _PureWebEnv(control_mem.try_clone(), asgi_rt.try_clone()),
    )
    assert_true(bnd_exit1.is_success())
    var bnd_eff2 = read_through_load_effect[
        _PureWebEnv, _load_async_should_not_run
    ](pure_c, rt_cache, String("mocha"))
    var bnd_exit2 = run_effect_exit(
        bnd_eff2^,
        _PureWebEnv(control_mem.try_clone(), asgi_rt.try_clone()),
    )
    assert_true(bnd_exit2.is_success())
    var bnd_val: String
    try:
        bnd_val = bnd_exit2^.take()
    except reason:
        _ = reason^
        raise Error("expected bounded async cache hit")
    assert_equal(bnd_val, String("async:mocha"))
    rt_cache.clear()
    assert_equal(rt_cache.entry_count(), 0)

    # DependentReadThrough active fenced invalidation
    var dep_cache = DependentReadThrough.create(
        control_mem,
        cache_alloc,
        Retain.bounded(8, Int64(5000)),
        4096,
        4,
        64,
        2,
    )
    var ep0 = dep_cache.current_epoch()
    var deps1 = List[String]()
    deps1.append(String("dep:menu"))
    deps1.append(String("dep:orders:empty"))
    assert_true(
        dep_cache.put_with_dependencies(
            StringSpan("menu:v1"),
            StringSpan("espresso"),
            deps1^,
            Int64(100),
            ep0,
        )
    )
    assert_equal(dep_cache.entry_count(), 1)
    var removed = dep_cache.invalidate_dependency(StringSpan("dep:menu"))
    assert_equal(removed, 1)
    assert_equal(dep_cache.entry_count(), 0)
    # Stale concurrent load with older epoch ep0 MUST NOT be retained!
    var stale_deps = List[String]()
    stale_deps.append(String("dep:menu"))
    assert_false(
        dep_cache.put_with_dependencies(
            StringSpan("menu:v1"),
            StringSpan("stale-espresso"),
            stale_deps^,
            Int64(150),
            ep0,
        )
    )
    assert_equal(dep_cache.entry_count(), 0)
    var rev_before_clear = dep_cache.current_revision()
    dep_cache.clear()
    assert_false(dep_cache.current_revision().matches(rev_before_clear))
    assert_true(dep_cache.current_revision().version > rev_before_clear.version)

    # OutputCache security invariants
    var out_pol = FiniteOutputPolicy.from_static(
        out_pol_static, String("public-pages"), 512
    )
    var out_cache = OutputCache.create(
        control_mem, cache_alloc, out_pol.copy(), 8, 4
    )

    # Canonical effect.data.primary_key.StableKey collision resistance
    var sk1 = encode_output_cache_stable_key(
        out_pol,
        OutputPartition(String("ab")),
        StringSpan("/c"),
        None,
        List[OutputHeader](),
        control_mem,
    )
    var sk2 = encode_output_cache_stable_key(
        out_pol,
        OutputPartition(String("a")),
        StringSpan("b/c"),
        None,
        List[OutputHeader](),
        control_mem,
    )
    assert_true(sk1 != sk2)
    _ = sk1^
    _ = sk2^

    # Length-delimited key collision resistance
    var k1 = encode_output_cache_key(
        out_pol,
        OutputPartition(String("ab")),
        StringSpan("/c"),
        None,
        List[OutputHeader](),
    )
    var k2 = encode_output_cache_key(
        out_pol,
        OutputPartition(String("a")),
        StringSpan("b/c"),
        None,
        List[OutputHeader](),
    )
    assert_true(k1 != k2)

    # Rejects Authorization, Cookie, authenticated=True, and POST
    var auth_hdrs = List[OutputHeader]()
    auth_hdrs.append(OutputHeader(String("Authorization"), String("Bearer x")))
    assert_false(is_request_cache_eligible(StringSpan("GET"), auth_hdrs, False))
    var cookie_hdrs = List[OutputHeader]()
    cookie_hdrs.append(OutputHeader(String("Cookie"), String("sid=1")))
    assert_false(
        is_request_cache_eligible(StringSpan("GET"), cookie_hdrs, False)
    )
    assert_false(
        is_request_cache_eligible(
            StringSpan("POST"), List[OutputHeader](), False
        )
    )
    assert_false(
        is_request_cache_eligible(StringSpan("GET"), List[OutputHeader](), True)
    )

    # Rejects Set-Cookie, Cache-Control: no-store / private, Vary: *
    var sc_hdrs = List[OutputHeader]()
    sc_hdrs.append(OutputHeader(String("Set-Cookie"), String("a=1")))
    assert_false(is_response_cacheable(200, sc_hdrs))
    var ns_hdrs = List[OutputHeader]()
    ns_hdrs.append(
        OutputHeader(String("Cache-Control"), String("public, no-store"))
    )
    assert_false(is_response_cacheable(200, ns_hdrs))
    var pv_hdrs = List[OutputHeader]()
    pv_hdrs.append(OutputHeader(String("Cache-Control"), String("private")))
    assert_false(is_response_cacheable(200, pv_hdrs))
    var vary_star = List[OutputHeader]()
    vary_star.append(OutputHeader(String("Vary"), String("*")))
    assert_false(is_response_cacheable(200, vary_star))

    # Store valid public entry on `/cached` (will also be served via Tier-1 fast_sync!)
    var pub_body = String("<html><body>cached-public-html</body></html>")
    assert_true(
        out_cache.store(
            gate_allowed=True,
            method=StringSpan("GET"),
            request_headers=List[OutputHeader](),
            authenticated=False,
            partition=OutputPartition(String("public")),
            path=StringSpan("/cached"),
            query=None,
            status=200,
            content_type=StringSpan("text/html; charset=utf-8"),
            response_headers=List[OutputHeader](),
            body=pub_body.as_bytes(),
            now_ms=Int64(100),
        )
    )
    # Store non-200 cacheable entry (203 + custom JSON content-type + response headers) for Tier-1 fast_sync!
    var custom_hdrs = List[OutputHeader]()
    custom_hdrs.append(OutputHeader(String("Vary"), String("Accept-Language")))
    custom_hdrs.append(OutputHeader(String("X-Cache-Tag"), String("menu-v7")))
    var custom_body = String('{"item":"cortado"}')
    assert_true(
        out_cache.store(
            gate_allowed=True,
            method=StringSpan("GET"),
            request_headers=List[OutputHeader](),
            authenticated=False,
            partition=OutputPartition(String("public")),
            path=StringSpan("/cached-custom"),
            query=None,
            status=203,
            content_type=StringSpan("application/json; charset=utf-8"),
            response_headers=custom_hdrs,
            body=custom_body.as_bytes(),
            now_ms=Int64(100),
        )
    )
    assert_equal(out_cache.entry_count(), 2)
    # Gate evaluated on EVERY access including hits!
    var gate_denied = False
    try:
        var _h = out_cache.lookup(
            gate_allowed=False,
            method=StringSpan("GET"),
            request_headers=List[OutputHeader](),
            authenticated=False,
            partition=OutputPartition(String("public")),
            path=StringSpan("/cached"),
            query=None,
            payload_allocator=asgi_payload_alloc,
            now_ms=Int64(200),
        )
        _ = _h^
    except err:
        _ = err^
        gate_denied = True
    assert_true(gate_denied)

    # Authenticated request MUST NOT receive cached entry!
    var auth_miss = out_cache.lookup(
        gate_allowed=True,
        method=StringSpan("GET"),
        request_headers=auth_hdrs,
        authenticated=False,
        partition=OutputPartition(String("public")),
        path=StringSpan("/cached"),
        query=None,
        payload_allocator=asgi_payload_alloc,
        now_ms=Int64(200),
    )
    assert_false(Bool(auth_miss))

    # -----------------------------------------------------------------------
    # 5. Pure-Mojo Availability (All 6 Paths + Deadlines + Redacted JSON)
    # -----------------------------------------------------------------------
    guard case .some(op_health) = match_operational_path(StringSpan("/health")) else:
        raise Error("expected /health operational path")
    assert_equal(op_health, PROBE_ROLE_HEALTH)
    guard case .some(op_healthz) = match_operational_path(StringSpan("/healthz")) else:
        raise Error("expected /healthz operational path")
    assert_equal(op_healthz, PROBE_ROLE_HEALTH)
    guard case .some(op_ready) = match_operational_path(StringSpan("/ready")) else:
        raise Error("expected /ready operational path")
    assert_equal(op_ready, PROBE_ROLE_READINESS)
    guard case .some(op_readyz) = match_operational_path(StringSpan("/readyz")) else:
        raise Error("expected /readyz operational path")
    assert_equal(op_readyz, PROBE_ROLE_READINESS)
    guard case .some(op_live) = match_operational_path(StringSpan("/live")) else:
        raise Error("expected /live operational path")
    assert_equal(op_live, PROBE_ROLE_LIVENESS)
    guard case .some(op_livez) = match_operational_path(StringSpan("/livez")) else:
        raise Error("expected /livez operational path")
    assert_equal(op_livez, PROBE_ROLE_LIVENESS)
    assert_false(Bool(match_operational_path(StringSpan("/unknown"))))

    var avail = PreparedAvailability(
        String("cafe-web"), ProbeDeadlines.create(50, 100), 4096
    )
    avail.register_probe(String("db"), PROBE_ROLE_READINESS, True, True, 10)
    avail.register_probe(String("proc"), PROBE_ROLE_LIVENESS, True, True, 5)
    var rep_ok = avail.evaluate(PROBE_ROLE_READINESS, True)
    assert_equal(rep_ok.http_status(), 200)
    assert_true(rep_ok.accepting_traffic)
    var rep_json = render_availability_json(
        rep_ok, 4096, asgi_payload_alloc.memory()
    )
    assert_true('"service":"cafe-web"' in rep_json)
    assert_true('"status":"ok"' in rep_json)

    # Timeout probe classification preserves earlier completed probe
    var avail_to = avail.copy()
    avail_to.register_probe(
        String("slow-dep"), PROBE_ROLE_READINESS, True, True, 80
    )
    var rep_to = avail_to.evaluate(PROBE_ROLE_READINESS, True)
    assert_equal(rep_to.http_status(), 503)
    assert_equal(rep_to.signals[0].state, SIGNAL_AVAILABLE)
    assert_equal(rep_to.signals[1].state, SIGNAL_TIMED_OUT)

    # Draining maintenance turns readiness to 503
    maint.set_mode(MAINT_DRAINING)
    assert_equal(
        avail.evaluate_with_maintenance(
            PROBE_ROLE_READINESS, maint
        ).http_status(),
        503,
    )
    maint.set_mode(MAINT_OPEN)

    # -----------------------------------------------------------------------
    # 6. Pure-Mojo Localization (BCP-47, Cycle-Free DAG, Hot-Reload, Accept-Language)
    # -----------------------------------------------------------------------
    var id_en = CultureId.parse(StringSpan("en-US"))
    var id_fr = CultureId.parse(StringSpan("fr"))
    var id_fr_ca = CultureId.parse(StringSpan("fr-CA"))
    assert_equal(id_en.as_str(), String("en-us"))

    var bad_tag_rejected = False
    try:
        _ = CultureId.parse(StringSpan("en--US"))
    except err:
        assert_equal(err.kind, WEB_ERR_LOCALIZATION)
        bad_tag_rejected = True
    assert_true(bad_tag_rejected)

    # Reject fallback cycle (`fr -> fr-ca -> fr`)!
    var cyc_supp = List[CultureId]()
    cyc_supp.append(id_fr.copy())
    cyc_supp.append(id_fr_ca.copy())
    var cyc_edges = List[CultureParentEdge]()
    cyc_edges.append(CultureParentEdge(id_fr.copy(), id_fr_ca.copy()))
    cyc_edges.append(CultureParentEdge(id_fr_ca.copy(), id_fr.copy()))
    var cycle_rejected = False
    try:
        _ = CultureSet(cyc_supp^, cyc_edges^, id_fr.copy())
    except err:
        assert_equal(err.kind, WEB_ERR_LOCALIZATION)
        cycle_rejected = True
    assert_true(cycle_rejected)

    # Valid DAG: fr-ca -> fr -> en-us
    var supp = List[CultureId]()
    supp.append(id_en.copy())
    supp.append(id_fr.copy())
    supp.append(id_fr_ca.copy())
    var edges = List[CultureParentEdge]()
    edges.append(CultureParentEdge(id_fr_ca.copy(), id_fr.copy()))
    edges.append(CultureParentEdge(id_fr.copy(), id_en.copy()))
    var cset = CultureSet(supp^, edges^, id_en.copy())

    var neg_pick = LocalePreferences.negotiate(
        StringSpan("de;q=0.5, fr-CA;q=0.9, en-US;q=0.8"), cset
    )
    assert_equal(neg_pick, id_fr_ca)
    assert_false(
        Bool(
            LocalePreferences.negotiate_with_mode(
                StringSpan("fr-BE"), cset, LocaleFallbackMode.exact_only
            )
        )
    )
    guard case .some(prefix_pick) = LocalePreferences.negotiate_with_mode(
        StringSpan("fr-BE"), cset, LocaleFallbackMode.primary_language_prefix
    ) else:
        raise Error("expected primary_language_prefix match for fr-BE")
    assert_equal(prefix_pick, id_fr)
    assert_false(
        Bool(
            LocalePreferences.negotiate_with_mode(
                StringSpan("ja-JP"),
                cset,
                LocaleFallbackMode.primary_language_prefix,
            )
        )
    )

    # CultureSet case-insensitive validation and canonicalization
    assert_true(cset.contains_tag_ci(StringSpan("FR-ca")))
    assert_true(cset.contains_tag_ci(StringSpan("en-US")))
    assert_false(cset.contains_tag_ci(StringSpan("de-DE")))
    assert_false(cset.contains_tag_ci(StringSpan("en--US")))
    assert_false(cset.contains_tag_ci(StringSpan("")))
    var cset_canon_fr = cset.canonical_tag(StringSpan("FR-ca"))
    assert_true(Bool(cset_canon_fr))
    assert_equal(cset_canon_fr.take(), String("fr-ca"))
    assert_false(Bool(cset.canonical_tag(StringSpan("es-MX"))))

    var limits = CatalogLimits.create(16, 256, 512)
    var contracts = List[MessageContract]()
    var welcome_args = List[String]()
    welcome_args.append(String("name"))
    contracts.append(MessageContract(String("welcome"), welcome_args^))

    var msgs_v1 = List[RawCatalogMessage]()
    msgs_v1.append(
        RawCatalogMessage(id_en.copy(), String("welcome"), String("Hi {name}!"))
    )
    msgs_v1.append(
        RawCatalogMessage(
            id_fr.copy(), String("welcome"), String("Salut {name}!")
        )
    )
    var catalog = CatalogRuntime.create(
        control_mem, cset.copy(), limits, contracts^, msgs_v1, 4, 4
    )
    assert_equal(catalog.current_generation(), UInt64(1))

    # CatalogRuntime case-insensitive culture validation & canonicalization
    assert_true(catalog.contains_culture_tag(StringSpan("EN-us")))
    assert_true(catalog.contains_culture_tag(StringSpan("Fr-Ca")))
    assert_false(catalog.contains_culture_tag(StringSpan("ja-JP")))
    assert_false(catalog.contains_culture_tag(StringSpan("bad--tag")))
    var rt_canon_en = catalog.canonical_culture_tag(StringSpan("EN-US"))
    assert_true(Bool(rt_canon_en))
    assert_equal(rt_canon_en.take(), String("en-us"))
    var rt_canon_fr = catalog.canonical_culture_tag(StringSpan("fr-CA"))
    assert_true(Bool(rt_canon_fr))
    assert_equal(rt_canon_fr.take(), String("fr-ca"))
    assert_false(Bool(catalog.canonical_culture_tag(StringSpan("de"))))

    # Phase H1-B: compile-time `I18nSchema`, pure-Mojo `I18nCatalog` + `StaticLocaleBundle`, `CountingWriter`, zero-alloc streaming
    comptime PURE_CAT = (
        I18nCatalog()
        .locale["en-US"]()
        .locale["fr", parent="en-US"]()
        .locale["fr-CA", parent="fr"]()
        .msg["banner"]()
        .msg["welcome", "name"]()
        .include(I18nCatalog().msg["order_summary", "name", "count"]())
    )
    comptime PureCatType = type_of(PURE_CAT)
    comptime assert PureCatType.LOCALE_COUNT == 3
    comptime assert PureCatType.has_key("banner")
    comptime assert PureCatType.has_key("order_summary")
    comptime assert not PureCatType.has_key("unknown")
    comptime assert PureCatType.arg_count("banner") == 0
    comptime assert PureCatType.arg_count("welcome") == 1
    comptime assert PureCatType.arg_count("order_summary") == 2
    comptime assert PureCatType.has_arg("order_summary", "name")
    comptime assert PureCatType.has_arg("order_summary", "count")
    comptime assert not PureCatType.has_arg("welcome", "count")
    comptime assert PureCatType.locale_at(0) == StaticString("en-US")
    comptime assert PureCatType.locale_at(1) == StaticString("fr")
    comptime assert PureCatType.locale_at(2) == StaticString("fr-CA")
    comptime assert PureCatType.key["banner"]() == StaticString("banner")
    comptime PURE_BUNDLE = (
        static_locale_bundle(PURE_CAT)
        .add["en-US", "banner", "Cafe {{Open}}"]()
        .add["en-US", "welcome", "Hello {name}"]()
        .include(
            static_locale_bundle(PURE_CAT)
            .add["fr", "banner", "Cafe Ouvert"]()
            .add["fr-CA", "welcome", "Allo {name}"]()
        )
    )
    comptime assert PURE_BUNDLE.ENTRY_COUNT == 4
    var pure_cs = PURE_CAT.culture_set()
    var pure_contracts = PURE_CAT.contracts()
    var pure_raw = PURE_BUNDLE.to_raw_messages()
    assert_equal(len(pure_contracts), 3)
    assert_equal(len(pure_raw), 4)
    assert_true(pure_cs.contains_tag_ci(StringSpan("fr-ca")))
    assert_true(PURE_BUNDLE.has_locale_entries(StringSpan("fr-ca")))
    assert_false(PURE_BUNDLE.has_locale_entries(StringSpan("de")))
    var pure_cat_eff = PURE_BUNDLE.load_catalog_effect[
        WebError, _PureWebEnv, _id_web_error
    ](pure_c, CatalogLimits.create(16, 256, 256), 2, 2)
    var pure_cat_exit = run_effect_exit(
        pure_cat_eff^,
        _PureWebEnv(control_mem.try_clone(), asgi_rt.try_clone()),
    )
    assert_true(pure_cat_exit.is_success())
    var loaded_cat: CatalogRuntime
    try:
        loaded_cat = pure_cat_exit^.take()
    except reason:
        _ = reason^
        raise Error("expected load_catalog_effect to succeed")
    var loaded_pin = loaded_cat.pin_from_accept_language(StringSpan("fr-CA"))
    assert_equal(
        loaded_pin.format_static(StringSpan("banner")), String("Cafe Ouvert")
    )
    _ = loaded_pin^
    _ = loaded_cat^
    var encoded_fr_eff = PURE_BUNDLE.encode_locale_json_effect[
        WebError, _PureWebEnv, _id_web_error
    ](pure_c, StringSpan("fr"), 1024)
    var encoded_fr_exit = run_effect_exit(
        encoded_fr_eff^,
        _PureWebEnv(control_mem.try_clone(), asgi_rt.try_clone()),
    )
    assert_true(encoded_fr_exit.is_success())
    var encoded_fr: EncodingBytes
    try:
        encoded_fr = encoded_fr_exit^.take()
    except reason:
        _ = reason^
        raise Error("expected encode_locale_json_effect to succeed")
    assert_equal(
        String(StringSpan(unsafe_from_utf8=encoded_fr.as_slice())),
        String('{"banner":"Cafe Ouvert"}'),
    )
    _ = encoded_fr^
    _ = pure_raw^
    _ = pure_contracts^
    _ = pure_cs^

    comptime assert _TestI18nSchema.LOCALE_COUNT == 2
    comptime assert _TestI18nSchema.has_key("welcome")
    comptime assert _TestI18nSchema.has_key("order_summary")
    comptime assert not _TestI18nSchema.has_key("unknown")
    comptime assert _TestI18nSchema.arg_count("banner") == 0
    comptime assert _TestI18nSchema.arg_count("welcome") == 1
    comptime assert _TestI18nSchema.arg_count("order_summary") == 2
    comptime assert _TestI18nSchema.has_arg("order_summary", "name")
    comptime assert _TestI18nSchema.has_arg("order_summary", "count")
    comptime assert not _TestI18nSchema.has_arg("welcome", "count")
    comptime assert _TestI18nSchema.locale_at(0) == StaticString("en-us")
    comptime assert _TestI18nSchema.locale_at(1) == StaticString("fr-ca")

    var cw_buf = String()
    var cw = CountingWriter(Pointer(to=cw_buf))
    cw.write_string(StringSpan("order #"))
    cw.write(42)
    assert_equal(cw_buf, String("order #42"))
    assert_equal(cw.bytes_written, 9)

    var stream_limits = CatalogLimits.create(16, 256, 24)
    var stream_contracts = List[MessageContract]()
    stream_contracts.append(MessageContract(String("banner")))
    var order_args = List[String]()
    order_args.append(String("name"))
    order_args.append(String("count"))
    stream_contracts.append(
        MessageContract(String("order_summary"), order_args^)
    )

    var stream_msgs = List[RawCatalogMessage]()
    stream_msgs.append(
        RawCatalogMessage(
            id_en.copy(), String("banner"), String("Cafe {{Open}}")
        )
    )
    stream_msgs.append(
        RawCatalogMessage(
            id_fr.copy(), String("banner"), String("Cafe {{Ouvert}}")
        )
    )
    stream_msgs.append(
        RawCatalogMessage(
            id_en.copy(),
            String("order_summary"),
            String("{name}: {count} items"),
        )
    )
    stream_msgs.append(
        RawCatalogMessage(
            id_fr.copy(),
            String("order_summary"),
            String("{name}: {count} cafes"),
        )
    )
    var stream_catalog = CatalogRuntime.create(
        control_mem, cset^, stream_limits, stream_contracts^, stream_msgs, 2, 2
    )
    var pinned_stream = stream_catalog.pin(id_fr_ca)

    # PinnedCatalog.format_static_into (handles {{ / }} escapes without copying Template)
    var static_out = String()
    pinned_stream.format_static_into(StringSpan("banner"), static_out)
    assert_equal(static_out, String("Cafe {Ouvert}"))

    # PinnedCatalog.format_into with List[TemplateArg]
    var list_out = String()
    var list_args = List[TemplateArg]()
    list_args.append(TemplateArg(String("name"), String("Ada")))
    list_args.append(TemplateArg(String("count"), String("3")))
    pinned_stream.format_into(StringSpan("order_summary"), list_args, list_out)
    assert_equal(list_out, String("Ada: 3 cafes"))

    # PinnedCatalog.format_into_lookup with zero-alloc custom TemplateArgLookup (StringSpan + Int)
    var lookup_out = String()
    var order_lookup = _TestOrderArgLookup(StringSpan("Linus"), 12)
    pinned_stream.format_into_lookup(
        StringSpan("order_summary"), order_lookup, lookup_out
    )
    assert_equal(lookup_out, String("Linus: 12 cafes"))

    # max_rendered_bytes enforcement (24-byte limit exceeded by argument expansion -> WEB_ERR_RESPONSE_LIMIT)
    var overflow_out = String()
    var overflow_lookup = _TestOrderArgLookup(
        StringSpan("Alexandria-Long-Name"), 9999
    )
    var hit_limit_err = False
    try:
        pinned_stream.format_into_lookup(
            StringSpan("order_summary"), overflow_lookup, overflow_out
        )
    except err:
        assert_equal(err.kind, WEB_ERR_RESPONSE_LIMIT)
        assert_equal(err.maximum_bytes, 24)
        assert_true(err.observed_bytes > 24)
        hit_limit_err = True
    assert_true(hit_limit_err)

    # Template.render_static_into pre-validates limit and syntax without emitting partial output
    var direct_tmpl = Template(String("Hello {{world}}"))
    var direct_out = String()
    var static_limit_err = False
    try:
        direct_tmpl.render_static_into(5, direct_out)
    except err:
        assert_equal(err.kind, WEB_ERR_RESPONSE_LIMIT)
        assert_equal(err.maximum_bytes, 5)
        static_limit_err = True
    assert_true(static_limit_err)
    assert_equal(direct_out, String(""))

    var stray_tmpl = Template(String("Bad } brace"))
    var stray_out = String()
    var stray_err = False
    try:
        stray_tmpl.render_static_into(64, stray_out)
    except err:
        assert_equal(err.kind, WEB_ERR_LOCALIZATION)
        stray_err = True
    assert_true(stray_err)
    assert_equal(stray_out, String(""))

    # ResolvedLocale streaming: success, missing-key fallback, and WEB_ERR_RESPONSE_LIMIT propagation
    var resolved_stream = ResolvedLocale(
        pinned_stream.try_clone(), String("fr-ca"), False
    )
    var res_static = String()
    resolved_stream.format_static_into(StringSpan("banner"), res_static)
    assert_equal(res_static, String("Cafe {Ouvert}"))
    var res_miss = String()
    resolved_stream.format_static_into(StringSpan("missing.key"), res_miss)
    assert_equal(res_miss, String("missing.key"))
    var res_list = String()
    resolved_stream.format_into(
        StringSpan("order_summary"), list_args, res_list
    )
    assert_equal(res_list, String("Ada: 3 cafes"))
    var res_lookup = String()
    resolved_stream.format_into_lookup(
        StringSpan("order_summary"), order_lookup, res_lookup
    )
    assert_equal(res_lookup, String("Linus: 12 cafes"))
    var res_lookup_miss = String()
    resolved_stream.format_into_lookup(
        StringSpan("missing.order"), order_lookup, res_lookup_miss
    )
    assert_equal(res_lookup_miss, String("missing.order"))
    var res_limit_propagated = False
    var res_overflow = String()
    try:
        resolved_stream.format_into_lookup(
            StringSpan("order_summary"), overflow_lookup, res_overflow
        )
    except err:
        assert_equal(err.kind, WEB_ERR_RESPONSE_LIMIT)
        res_limit_propagated = True
    assert_true(res_limit_propagated)

    _ = resolved_stream^
    _ = pinned_stream^
    _ = stream_catalog^

    # Failed hot-reload with unknown placeholder preserves gen 1!
    var bad_reload_msgs = List[RawCatalogMessage]()
    bad_reload_msgs.append(
        RawCatalogMessage(
            id_en.copy(), String("welcome"), String("Bad {unknown_arg}!")
        )
    )
    var reload_failed = False
    try:
        _ = catalog.reload(bad_reload_msgs)
    except err:
        _ = err^
        reload_failed = True
    assert_true(reload_failed)
    assert_equal(catalog.current_generation(), UInt64(1))

    # Valid hot-reload promotes to gen 2!
    var msgs_v2 = List[RawCatalogMessage]()
    msgs_v2.append(
        RawCatalogMessage(
            id_en.copy(), String("welcome"), String("Hello {name}!")
        )
    )
    msgs_v2.append(
        RawCatalogMessage(
            id_fr.copy(), String("welcome"), String("Bonjour {name}!")
        )
    )
    assert_equal(catalog.reload(msgs_v2), UInt64(2))
    var pinned_fr = catalog.pin(id_fr_ca)
    assert_equal(pinned_fr.content_language_header(), String("fr-ca"))
    assert_equal(pinned_fr.vary_header(), StaticString("Accept-Language"))
    var fmt_args = List[TemplateArg]()
    fmt_args.append(TemplateArg(String("name"), String("World")))
    assert_equal(
        pinned_fr.format(StringSpan("welcome"), fmt_args),
        String("Bonjour World!"),
    )

    # UTF-8-safe ASCII lowercase (never corrupts non-ASCII bytes >= 0x80!) & strict url_decode_utf8
    assert_equal(
        ascii_lower_utf8(StringSpan("CAFÉ-Été-A_Z")),
        String("cafÉ-Été-a_z"),
    )
    assert_equal(
        url_decode_utf8(
            StringSpan("caf%C3%A9+au+lait").as_bytes(), control_mem
        ),
        String("café au lait"),
    )
    var bad_utf8_kind = 0
    var bad_utf8_rejected = False
    try:
        _ = url_decode_utf8(StringSpan("%FF%FE").as_bytes(), control_mem)
    except err:
        bad_utf8_kind = err.kind
        bad_utf8_rejected = True
    assert_true(bad_utf8_rejected)
    assert_equal(bad_utf8_kind, WEB_ERR_METADATA)

    # CatalogRuntime.reload_effect backed by effect.concurrent.modify_synchronized_ref
    var bad_eff_msgs = List[RawCatalogMessage]()
    bad_eff_msgs.append(
        RawCatalogMessage(
            id_en.copy(), String("welcome"), String("Broken {nope}!")
        )
    )
    var bad_reload_eff = catalog.reload_effect[_PureWebEnv](
        pure_c, bad_eff_msgs^
    )
    var bad_reload_exit = run_effect_exit(
        bad_reload_eff^,
        _PureWebEnv(control_mem.try_clone(), asgi_rt.try_clone()),
    )
    assert_false(bad_reload_exit.is_success())
    assert_equal(catalog.current_generation(), UInt64(2))

    var msgs_v3 = List[RawCatalogMessage]()
    msgs_v3.append(
        RawCatalogMessage(
            id_en.copy(), String("welcome"), String("Hello {name}!")
        )
    )
    msgs_v3.append(
        RawCatalogMessage(
            id_fr.copy(), String("welcome"), String("Bonjour {name}!")
        )
    )
    var ok_reload_eff = catalog.reload_effect[_PureWebEnv](pure_c, msgs_v3^)
    var ok_reload_exit = run_effect_exit(
        ok_reload_eff^,
        _PureWebEnv(control_mem.try_clone(), asgi_rt.try_clone()),
    )
    assert_true(ok_reload_exit.is_success())
    var gen_after_eff: UInt64
    try:
        gen_after_eff = ok_reload_exit^.take()
    except reason:
        _ = reason^
        raise Error("expected reload_effect generation 3")
    assert_equal(gen_after_eff, UInt64(3))
    assert_equal(catalog.current_generation(), UInt64(3))

    # rendering.map_html_error preserves exact HtmlError kinds and messages
    var nul_err = map_html_error(HtmlError.null_byte())
    assert_equal(nul_err.kind, WEB_ERR_METADATA)
    assert_true("NUL byte" in nul_err.message)
    var url_err = map_html_error(HtmlError.unsafe_url())
    assert_equal(url_err.kind, WEB_ERR_REJECTED)
    assert_true("unsafe URL" in url_err.message)
    var raw_err = map_html_error(HtmlError.raw_text_breakout())
    assert_equal(raw_err.kind, WEB_ERR_REJECTED)
    assert_true("raw text element breakout" in raw_err.message)
    assert_equal(
        map_html_error(
            HtmlError.memory(MemoryError(MemoryError.BudgetExceeded))
        ).kind,
        WEB_ERR_MEMORY,
    )

    # -----------------------------------------------------------------------
    # 7. Hybrid Diagnostics (`OperationTracker`, `RuntimeSampler`, POSIX `getrusage`)
    # -----------------------------------------------------------------------
    var proc = process_diagnostics(web_rt)
    assert_true(proc.process_id > UInt32(0))
    assert_true(proc.peak_resident_bytes > UInt64(0))
    assert_true(proc.unix_timestamp_ms > UInt64(0))

    var tracker = OperationTracker.create(control_mem)
    var g1 = tracker.begin()
    assert_equal(tracker.current_active(), 1)
    g1^.complete(UInt64(250), True)
    assert_equal(tracker.current_active(), 0)
    var op_stats = tracker.stats()
    assert_equal(op_stats.total_completed, UInt64(1))
    assert_equal(op_stats.max_latency_micros, UInt64(250))

    # OperationGuard.finish() + drop MUST NOT double-finish!
    var g2 = tracker.begin()
    assert_equal(tracker.current_active(), 1)
    g2.finish(UInt64(120), True)
    _ = g2^
    assert_equal(tracker.current_active(), 0)
    var op_stats2 = tracker.stats()
    assert_equal(op_stats2.total_completed, UInt64(2))
    assert_equal(op_stats2.total_failed, UInt64(0))

    var sampler = RuntimeSampler.create(web_rt, control_mem, tracker, 1000)
    var snap1 = sampler.sample_now()
    assert_true(snap1.version >= UInt64(1))
    assert_false(snap1.degraded)
    # RuntimeSampler.latest() borrows in place without cloning WatchReceiver listener slots
    for _ in range(20):
        var latest_snap = sampler.latest()
        assert_equal(latest_snap.version, snap1.version)

    # -----------------------------------------------------------------------
    # 8. Shared `AsgiTokioRuntime` -> `SharedTokioRuntime` -> `SqlClient` Readiness Probe
    # -----------------------------------------------------------------------
    var sql_budget = SqlSegmentBudget(
        total_segment_bytes=sql_total_bytes,
        alignment=sql_align,
        meta_bytes=sql_demand.min_meta_bytes + 128 * 1024,
        sessions_bytes=sql_demand.min_sessions_bytes + 64 * 1024,
        row_lanes_bytes=sql_demand.min_row_lanes_bytes + 64 * 1024,
        statements_bytes=sql_demand.min_statements_bytes + 64 * 1024,
        batches_bytes=sql_demand.min_batches_bytes + 64 * 1024,
        rows_bytes=sql_demand.min_rows_bytes + 64 * 1024,
        cleanup_bytes=sql_demand.min_cleanup_bytes + 64 * 1024,
    )
    var sql_client = SqlClient.open(
        sql_alloc,
        control_mem,
        shared_tokio,
        sql_cap,
        sql_budget,
        SqlConnectOptions(
            url_or_path=String(":memory:"),
            statement_cache_capacity=UInt32(16),
            busy_timeout_ms=UInt32(5000),
            foreign_keys=True,
            create_if_missing=True,
            read_only=False,
            experimental_fts=False,
            acknowledge_native_turso_memory=True,
            in_memory=True,
            sync_remote_url=String(""),
            sync_auth_token=String(""),
        ),
    )
    assert_true(sql_readiness_probe(web_rt, shared_tokio, sql_client))
    assert_true(sql_kernel_readiness_probe(web_rt, shared_tokio, sql_client))

    # Non-blocking Effect-based SQL readiness (`sql_readiness_async_effect`) + live availability probes!
    var async_sql_eff = sql_readiness_async_effect[_PureWebEnv](
        pure_c, sql_client
    )
    var async_sql_exit = run_effect_exit(
        async_sql_eff^,
        _PureWebEnv(control_mem.try_clone(), asgi_rt.try_clone()),
    )
    assert_true(async_sql_exit.is_success())
    var async_sql_ok: Bool
    try:
        async_sql_ok = async_sql_exit^.take()
    except reason:
        _ = reason^
        raise Error("expected sql_readiness_async_effect == True")
    assert_true(async_sql_ok)

    var live_db_probe = LiveProbe[WebError, _PureWebEnv](
        String("db"),
        PROBE_ROLE_READINESS,
        True,
        sql_readiness_async_effect[_PureWebEnv](pure_c, sql_client),
    )
    var live_ready_eff = avail.evaluate_with_live_probe_effect[
        WebError, WebError, _PureWebEnv, _on_web_mem
    ](pure_c, PROBE_ROLE_READINESS, live_db_probe^, True)
    var live_ready_exit = run_effect_exit(
        live_ready_eff^,
        _PureWebEnv(control_mem.try_clone(), asgi_rt.try_clone()),
    )
    assert_true(live_ready_exit.is_success())
    var live_rep_status: Int
    var live_rep_accepting: Bool
    var live_rep_sig0: UInt8
    try:
        var live_rep = live_ready_exit^.take()
        live_rep_status = live_rep.http_status()
        live_rep_accepting = live_rep.accepting_traffic
        live_rep_sig0 = live_rep.signals[0].state
    except reason:
        _ = reason^
        raise Error("expected live readiness probe report success")
    assert_equal(live_rep_status, 200)
    assert_true(live_rep_accepting)
    assert_equal(live_rep_sig0, SIGNAL_AVAILABLE)

    # Failing live readiness probe redacts error cleanly into 503 (`SIGNAL_UNAVAILABLE`),
    # while `/live` skips readiness live probes and remains 200 OK!
    var fail_probe_eff = Effect[Bool, WebError, _PureWebEnv].fail_once[
        _on_web_mem
    ](WebError.sql_failed(String("SECRET_DB_PASSWORD_LEAK")), pure_c.memory())
    var failing_db_probe = LiveProbe[WebError, _PureWebEnv](
        String("db"), PROBE_ROLE_READINESS, True, fail_probe_eff^
    )
    var fail_ready_eff = avail.evaluate_with_live_probe_effect[
        WebError, WebError, _PureWebEnv, _on_web_mem
    ](pure_c, PROBE_ROLE_READINESS, failing_db_probe^, True)
    var fail_ready_exit = run_effect_exit(
        fail_ready_eff^,
        _PureWebEnv(control_mem.try_clone(), asgi_rt.try_clone()),
    )
    assert_true(fail_ready_exit.is_success())
    var fail_rep_opt: Optional[AvailabilityReport]
    try:
        fail_rep_opt = Optional(fail_ready_exit^.take())
    except reason:
        _ = reason^
        raise Error("expected redacted failure readiness report")
    var fail_rep = fail_rep_opt.take()
    assert_equal(fail_rep.http_status(), 503)
    assert_false(fail_rep.accepting_traffic)
    assert_equal(fail_rep.signals[0].state, SIGNAL_UNAVAILABLE)
    var fail_json = render_availability_json(
        fail_rep, 4096, asgi_payload_alloc.memory()
    )
    assert_false("SECRET_DB_PASSWORD_LEAK" in fail_json)

    var skip_fail_eff = Effect[Bool, WebError, _PureWebEnv].fail_once[
        _on_web_mem
    ](WebError.sql_failed(String("should-not-run-on-live")), pure_c.memory())
    var liveness_skip_probe = LiveProbe[WebError, _PureWebEnv](
        String("db"), PROBE_ROLE_READINESS, True, skip_fail_eff^
    )
    var live_shallow_eff = avail.evaluate_with_live_probe_effect[
        WebError, WebError, _PureWebEnv, _on_web_mem
    ](pure_c, PROBE_ROLE_LIVENESS, liveness_skip_probe^, True)
    var live_shallow_exit = run_effect_exit(
        live_shallow_eff^,
        _PureWebEnv(control_mem.try_clone(), asgi_rt.try_clone()),
    )
    assert_true(live_shallow_exit.is_success())
    var live_shallow_status: Int
    try:
        live_shallow_status = live_shallow_exit^.take().http_status()
    except reason:
        _ = reason^
        raise Error("expected shallow liveness report")
    assert_equal(live_shallow_status, 200)

    # -----------------------------------------------------------------------
    # 9. Live `AsgiServer.with_host` Full-Stack Wire Test + Loopback Prometheus Host
    # -----------------------------------------------------------------------
    var prom_host = PrometheusHost.start(
        web_rt,
        shared_tokio,
        control_mem,
        PrometheusHostConfig.from_capacities(
            String("127.0.0.1:0"), String("/metrics"), web_cap
        ),
    )
    assert_true(prom_host.port() > 0)
    prom_host.inc_counter(
        StringSpan("web_requests_total"),
        StringSpan("Total requests"),
        UInt64(7),
    )
    prom_host.set_gauge(
        StringSpan("web_active_sessions"), StringSpan("Active sessions"), 3.0
    )
    prom_host.observe_histogram(
        StringSpan("web_latency_seconds"), StringSpan("Request latency"), 0.042
    )

    var sec_cfg = WebSecurityConfig()
    sec_cfg.with_compression(COMPRESS_ZSTD | COMPRESS_GZIP)
    var cors_origins = List[String]()
    cors_origins.append(String("https://app.example"))
    var cors_methods = List[String]()
    cors_methods.append(String("GET"))
    cors_methods.append(String("POST"))
    var cors_hdrs = List[String]()
    cors_hdrs.append(String("Content-Type"))
    sec_cfg.with_cors(cors_pol, cors_origins^, cors_methods^, cors_hdrs^)
    sec_cfg.with_body_limit(64)
    var peers = List[String]()
    peers.append(String("127.0.0.1"))
    sec_cfg.with_trusted_forwarding(peers^, 2, False)
    sec_cfg.with_nonce(True)
    sec_cfg.with_browser_defaults(
        String("strict-origin-when-cross-origin"), String("DENY")
    )
    var default_srcs = List[WebCspSourceConfig]()
    default_srcs.append(WebCspSourceConfig(CSP_SRC_SELF))
    sec_cfg.add_csp_directive(CSP_DIR_DEFAULT_SRC, default_srcs^)
    var script_srcs = List[WebCspSourceConfig]()
    script_srcs.append(WebCspSourceConfig(CSP_SRC_SELF))
    script_srcs.append(WebCspSourceConfig(CSP_SRC_NONCE))
    sec_cfg.add_csp_directive(CSP_DIR_SCRIPT_SRC, script_srcs^)
    var obj_srcs = List[WebCspSourceConfig]()
    obj_srcs.append(WebCspSourceConfig(CSP_SRC_NONE))
    sec_cfg.add_csp_directive_kind(CspDirectiveKind.object_src, obj_srcs^)
    sec_cfg.with_hsts(hsts_pol)
    sec_cfg.add_custom_header(String("X-Web-Tag"), String("alpha"))
    sec_cfg.add_custom_header(String("X-Web-Tag"), String("beta"))

    # Phase 0C: exact `Csp::prepared_header_bytes` query & sizing validation (zero silent clamps)
    var exact_csp_bytes = query_csp_header_bytes(
        sec_cfg.csp_directives, WEB_HEX_NONCE_BYTES
    )
    assert_equal(exact_csp_bytes, sec_cfg.prepared_csp_header_bytes())
    comptime _EXPECTED_CSP_STATIC_BYTES = len(
        StaticString(
            "default-src 'self'; script-src 'self' 'nonce-'; object-src 'none'"
        ).as_bytes()
    )
    assert_equal(
        exact_csp_bytes, _EXPECTED_CSP_STATIC_BYTES + WEB_HEX_NONCE_BYTES
    )
    var rejected_zero_nonce = False
    try:
        _ = query_csp_header_bytes(sec_cfg.csp_directives, 0)
    except err:
        assert_equal(err.kind, WEB_ERR_CONFIGURATION)
        rejected_zero_nonce = True
    assert_true(rejected_zero_nonce)

    assert_equal(
        validate_csp_response_header_sizing(sec_cfg, 16, exact_csp_bytes),
        exact_csp_bytes,
    )
    var rejected_small_csp_buf = False
    try:
        _ = validate_csp_response_header_sizing(
            sec_cfg, 16, exact_csp_bytes - 1
        )
    except err:
        assert_equal(err.kind, WEB_ERR_MEMORY)
        rejected_small_csp_buf = True
    assert_true(rejected_small_csp_buf)

    # Phase 0C: admission-bounded security configuration (`PreparedProviderAdmission` + bounded queue)
    var auth_adm = WebAuthAdmissionConfig(UInt32(8), UInt32(4))
    assert_true(auth_adm.is_enabled())
    sec_cfg.with_auth_admission_config(auth_adm)

    var exts = AsgiExtensions.create(asgi_driver_mem)
    # Without `WebRuntimeHandle`, installing admission-bounded security refuses cleanly.
    var rejected_no_rt = False
    try:
        install_web_hook(exts, sec_cfg)
    except err:
        assert_equal(err.kind, WEB_ERR_CONFIGURATION)
        rejected_no_rt = True
    assert_true(rejected_no_rt)

    # Provision exact `Csp::prepared_header_bytes` response-header buffers inside `REGION_BODIES`.
    exts.enable_endpoint_byte_pools(0, 0, 0, 0, 0, 0, 16, exact_csp_bytes)
    var web_hook = WebAsgiHook(sec_cfg^)
    web_hook.install_with_runtime(web_rt, exts)

    var dash_pol = DashboardPolicy(
        String("/dashboard"), String("/dashboard/live"), 16384, 8192, 4, 4
    )
    var dashboard = ProtectedDashboard.create(control_mem, dash_pol^)
    var live_stats = (
        asgi_driver_mem.reserve[_LiveStats]()
        .initialize(_LiveStats(UInt16(prom_host.port())))
        .share()
    )

    var cancel = RunCancellation.prepare(asgi_driver_mem)
    var asgi_c = EffectConstruction[AsgiError, _WebHostEnv](
        asgi_driver_mem.try_clone(), _on_asgi_mem
    )
    var app = (
        Effect[NoneType, AsgiError, _WebHostEnv]
        .succeed[_on_asgi_mem](NoneType(), asgi_c.memory())
        .flat_map_with_storage[Int, NoneType, _web_app_dispatch](asgi_c, 0)
    )
    var policy = AsgiPolicy[AsgiError, _WebHostEnv](
        HostPolicy(UInt32(2000), False, False),
        _id_asgi_err,
        _on_asgi_err,
        None,
    )
    var server = (
        AsgiServer[AsgiError, _WebHostEnv](
            "127.0.0.1:0", asgi_cap, policy, app^
        )
        .with_extensions(exts^)
        .with_fast_sync[_fast_sync_web]()
    )
    var host_prog = server^.with_host[Int32, _use_live_web_host, _on_asgi_mem](
        asgi_c
    )
    var host_services = _WebHostServices(
        asgi_driver_mem.try_clone(),
        asgi_cleanup_mem.try_clone(),
        asgi_rust_alloc.try_clone(),
        asgi_payload_alloc.try_clone(),
        asgi_rt.try_clone(),
        avail.copy(),
        out_cache.try_clone(),
        catalog.try_clone(),
        dashboard.try_clone(),
        sampler.try_clone(),
        live_stats.try_clone(),
    )
    var host_exit = run_effect_exit(
        host_prog^, _WebHostEnv(host_services^, cancel^, None)
    )
    assert_true(host_exit.is_success())
    var probe_rc: Int32
    try:
        probe_rc = host_exit^.take()
    except reason:
        _ = reason^
        raise Error("expected success exit in live ASGI effect_server_web test")
    assert_equal(probe_rc, Int32(0))
    assert_equal(Int(live_stats.value().fast_health_hits.load()), 6)
    assert_equal(Int(live_stats.value().fast_cache_hits.load()), 2)
    assert_equal(Int(live_stats.value().fast_quick_page_hits.load()), 1)
    assert_equal(Int(live_stats.value().forwarded_https_seen.load()), 1)
    assert_equal(dashboard.sessions.active(), 0)
    out_cache.clear()
    assert_equal(out_cache.entry_count(), 0)

    # -----------------------------------------------------------------------
    # 10. Clean Teardown & Strict Zero-Leak Assertion Across EVERY Region
    # -----------------------------------------------------------------------
    prom_host.stop()
    _ = prom_host^
    assert_equal(
        web_rt.memory_report().total_active_bytes(),
        wrep.total_active_bytes(),
    )

    sql_client.close()
    _ = sql_client^
    _ = shared_tokio^
    _ = sampler^
    _ = web_rt^
    _ = asgi_c^
    _ = live_stats^
    _ = asgi_rt^
    _ = dashboard^
    _ = tracker^
    _ = catalog^
    _ = out_cache^
    _ = dep_cache^
    _ = rt_cache^
    _ = rl^
    _ = sess^
    _ = maint^
    _ = pure_c^
    _ = sibling_probe^

    assert_equal(web_mem.usage().active_payload, 0)
    assert_equal(cache_mem.usage().active_payload, 0)
    assert_equal(sql_mem.usage().active_payload, 0)
    assert_equal(asgi_rust_mem.usage().active_payload, 0)
    assert_equal(asgi_payload_mem.usage().active_payload, 0)
    assert_equal(asgi_cleanup_mem.usage().active_payload, 0)
    assert_equal(asgi_driver_mem.usage().active_payload, 0)
    assert_equal(control_mem.usage().active_payload, 0)
    assert_equal(sibling_mem.usage().active_payload, 0)
    assert_equal(web_mem.usage().active, 0)
    assert_equal(cache_mem.usage().active, 0)
    assert_equal(sql_mem.usage().active, 0)
    assert_equal(asgi_rust_mem.usage().active, 0)
    assert_equal(asgi_payload_mem.usage().active, 0)
    assert_equal(asgi_cleanup_mem.usage().active, 0)
    assert_equal(asgi_driver_mem.usage().active, 0)
    assert_equal(control_mem.usage().active, 0)
    assert_equal(sibling_mem.usage().active, 0)
    print("test_web_runtime: ALL PASSED (0 active bytes leaked)")
