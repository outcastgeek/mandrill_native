"""Tier-1 `fast_sync` dispatcher (1 FFI call, 0 spinlocks) for shallow `/live*` and warm `/{lang}/menu` cache."""

from std.collections.string import StringSpan
from std.collections.string.string_span import get_static_string
from effect import SharedSlot
from asgi import ASGI_PENDING, AsgiScope, CAsgiQuickReply, StaticHeader
from effect_otel import OtelRequestContext
from effect_server_web import OutputPartition
from mer import active_route_full_pattern
from ..env import CafeServices
from ..i18n import CafeI18n
from ..routes import CAFE_ROUTES, CafeRouteCfg
from .errors import clock_ms


def _subst_lang_pattern(pattern: StaticString, loc: StaticString) -> String:
    """Substitute `{lang}` in a route pattern at `comptime` (zero runtime allocations).
    """
    var b = pattern.as_bytes()
    var n = len(b)
    var out = String("")
    var i = 0
    while i < n:
        if (
            i + 6 <= n
            and b[i] == UInt8(ord("{"))
            and b[i + 1] == UInt8(ord("l"))
            and b[i + 2] == UInt8(ord("a"))
            and b[i + 3] == UInt8(ord("n"))
            and b[i + 4] == UInt8(ord("g"))
            and b[i + 5] == UInt8(ord("}"))
        ):
            out += String(loc)
            i += 6
        else:
            out += StringSpan(unsafe_from_utf8=b[i : i + 1])
            i += 1
    return out^


def _static_menu_path_for[Loc: StaticString]() -> StaticString:
    comptime pat = active_route_full_pattern[CafeRouteCfg.ActionsType, "menu"]()
    comptime resolved = _subst_lang_pattern(pat, Loc)
    return get_static_string[resolved]()


def _matches_any_locale_menu_path(scope: AsgiScope) -> Bool:
    """Zero-allocation check matching `/{lang}/menu` for every locale declared in `CAFE_I18N`.
    """
    comptime for i in range(CafeI18n.LOCALE_COUNT):
        comptime loc_tag = CafeI18n.locale_at(i)
        comptime menu_path = _static_menu_path_for[loc_tag]()
        if scope.path_equals(menu_path):
            return True
    return False


def cafe_fast_sync(
    scope: AsgiScope,
    services: SharedSlot[CafeServices],
    mut reply: CAsgiQuickReply,
) -> Int32:
    """Tier-1 synchronous fast path for shallow `/live`/`/livez` AND warm `OutputCache` `/{lang}/menu` hits.

    `/ready`, `/readyz`, `/health`, `/healthz` intentionally return `ASGI_PENDING` so they run
    live non-blocking `sql_readiness_async_effect` probes in Tier-2!
    """
    ref svc = services.value()

    var otel_opt = OtelRequestContext.from_scope(scope)
    if case .some(octx) = otel_opt:
        if octx.is_valid:
            svc.app_state.stats.inc_otel_spans()

    # 1. Shallow liveness probes ONLY (`/live`, `/livez`) stay zero-I/O in Tier-1 fast_sync.
    if scope.path_equals(CAFE_ROUTES.path["live"]()) or scope.path_equals(
        CAFE_ROUTES.path["livez"]()
    ):
        try:
            var op_opt = svc.availability.handle_operational_fast_sync(
                scope,
                reply,
                svc.payload_alloc,
                svc.app_state.maintenance.traffic_ready(),
            )
            if case .some(rc) = op_opt:
                svc.app_state.stats.inc_requests()
                try:
                    svc.prom_host.inc_counter(
                        StringSpan("cafe_http_requests_total"),
                        StringSpan(
                            "Total HTTP requests handled by Full-Stack Cafe"
                        ),
                        UInt64(1),
                    )
                except prom_err:
                    _ = prom_err^
                return rc
        except web_err:
            _ = web_err^
            return ASGI_PENDING

    # 2. Tier-1 wait-free SeqLock `OutputCache` hit on `GET`/`HEAD /{lang}/menu`
    #    (skip when `?` query or `Cookie:` header is present so session/override views resolve live!)
    if (
        (scope.method_equals("GET") or scope.method_equals("HEAD"))
        and _matches_any_locale_menu_path(scope)
        and len(scope.query_bytes()) == 0
        and not scope.find_header("cookie")
    ):
        try:
            var hit_opt = svc.output_cache.lookup_fast_sync(
                scope,
                reply,
                OutputPartition(String("menu")),
                svc.payload_alloc,
                gate_allowed=svc.app_state.maintenance.traffic_ready(),
                authenticated=False,
                now_ms=clock_ms(svc.clk),
            )
            if case .some(rc) = hit_opt:
                # Preserve stored content-type + response headers (vary, content-language) in
                # reply.headers[0..reply.header_count) and append x-cafe-cache: hit cleanly.
                var hc = Int(reply.header_count)
                if hc < 16:
                    reply.headers[hc] = StaticHeader[
                        "x-cafe-cache", "hit"
                    ].to_c_pair()
                    reply.header_count = UInt8(hc + 1)
                svc.app_state.stats.inc_requests()
                svc.app_state.stats.inc_menu_cache_hits()
                try:
                    svc.prom_host.inc_counter(
                        StringSpan("cafe_http_requests_total"),
                        StringSpan(
                            "Total HTTP requests handled by Full-Stack Cafe"
                        ),
                        UInt64(1),
                    )
                    svc.prom_host.inc_counter(
                        StringSpan("cafe_menu_cache_hits_total"),
                        StringSpan(
                            "Tier-1 fast_sync OutputCache hits on /{lang}/menu"
                        ),
                        UInt64(1),
                    )
                except prom_err:
                    _ = prom_err^
                return rc
        except web_err:
            _ = web_err^
            return ASGI_PENDING

    return ASGI_PENDING
