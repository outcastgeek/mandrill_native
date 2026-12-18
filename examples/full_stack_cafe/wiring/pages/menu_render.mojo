"""Menu HTML rendering, non-poisoned `OutputCache` storage, and OTel log/metric emission."""

from std.collections.string import StringSpan
from effect import (
    Effect,
    EffectConstruction,
    LogLevel,
    MetricDescriptor,
    MetricDomain,
    MetricKind,
    MetricLabels,
    MetricName,
    MetricSample,
    MetricValue,
)
from effect.core.capture import UnsafeAuditedCapture
from effect_otel import Otel
from effect_server_identity import read_scope_identity_grant
from effect_html import thread
from effect_html.asgi import render_html_bytes
from effect_server_web import (
    is_scope_cache_eligible,
    read_scope_web_nonce,
)
from mer import MerError, MerLocalizer, MerResponse, make_translator
from ...budget import CAFE_MAX_REQUEST_BODY_BYTES
from ...database import MenuItem
from ...env import CafeEnv
from ...i18n import CafeI18n
from ...pages import (
    CafeDocHead,
    MenuPageView,
    cafe_document,
    menu_js_src,
    storefront_group,
)
from ...routes import CafeRouteCfg
from ...schemas import encode_menu_catalog_json, encode_page_bootstrap_json
from ..errors import CafeError, mer_http_err, on_mer_cafe_mem
from .cache_loaders import store_menu_in_output_cache


@fieldwise_init
struct MenuCacheCap(Movable, UnsafeAuditedCapture):
    var items: List[MenuItem]
    var roast_batch: String
    var lang: StaticString
    var origin: String
    var current_path: String

    @staticmethod
    def audit_capture():
        pass

    def into_parts(
        deinit self,
    ) -> Tuple[List[MenuItem], String, StaticString, String, String]:
        return (
            self.items^,
            self.roast_batch^,
            self.lang,
            self.origin^,
            self.current_path^,
        )


@fieldwise_init
struct _MenuSendCap(Movable, UnsafeAuditedCapture):
    var lang_out: String
    var resp: MerResponse

    @staticmethod
    def audit_capture():
        MerResponse.audit_capture()

    def into_parts(deinit self) -> Tuple[String, MerResponse]:
        return (self.lang_out^, self.resp^)


def _build_menu_response(
    var cap: _MenuSendCap, var ignored: NoneType, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    _ = ignored
    var lang_out, resp = cap^.into_parts()
    _ = lang_out
    return Effect[MerResponse, MerError[CafeError], CafeEnv].succeed_once[
        on_mer_cafe_mem
    ](resp^, env.memory())


def _after_menu_metric(
    var cap: _MenuSendCap, var ignored: NoneType, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    _ = ignored
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    try:
        c = EffectConstruction[MerError[CafeError], CafeEnv](
            env.memory().try_clone(), on_mer_cafe_mem
        )
    except err:
        _ = cap^
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    var msg = String("cafe.menu.rendered locale=") + cap.lang_out
    return Otel.log[MerError[CafeError], CafeEnv, on_mer_cafe_mem](
        LogLevel.info, msg, env.memory()
    ).flat_map_once_with_storage[
        _MenuSendCap, MerResponse, _build_menu_response
    ](
        c, cap^
    )


def render_menu_with_caches(
    var cap: MenuCacheCap, var orders_summary: String, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    var items, roast_batch, req_lang, req_origin, req_path = cap^.into_parts()
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    try:
        c = EffectConstruction[MerError[CafeError], CafeEnv](
            env.memory().try_clone(), on_mer_cafe_mem
        )
    except err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    guard case .some(conn) = env.asgi_connection() else:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].succeed_once[
            on_mer_cafe_mem
        ](MerResponse.empty(UInt16(200)), env.memory())
    var scope = conn.scope()
    var loc: MerLocalizer
    try:
        loc = MerLocalizer.from_catalog(env.catalog(), String(req_lang))
    except:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].fail_once[
            on_mer_cafe_mem
        ](mer_http_err(UInt16(500), "menu_render_failed"), env.memory())
    try:
        var tr = make_translator[CafeI18n, CafeRouteCfg](loc)
        var lang_out = tr.lang()
        var is_fr_sql = tr.is_lang("fr")
        var cache_eligible = (
            not scope.find_header("cookie")
            and len(scope.query_bytes()) == 0
            and is_scope_cache_eligible(scope, authenticated=False)
        )
        # Never bake a per-request CSP nonce or user session into cached `/{lang}/menu` HTML!
        var nonce = String("") if cache_eligible else read_scope_web_nonce(
            scope
        ).or_else(String(""))
        var signed_in_user = String("")
        if not cache_eligible:
            if case .some(sg) = read_scope_identity_grant(scope):
                if sg.authenticated:
                    signed_in_user = sg.username.copy()
        var bootstrap_json = encode_page_bootstrap_json(
            env.sql_control_memory(),
            "menu",
            lang_out,
            signed_in_user,
            Int64(len(items)),
        )
        var menu_json = encode_menu_catalog_json(
            env.sql_control_memory(), items, is_fr_sql
        )
        var mem_mb = env.app_state().stats.memory_mb
        var m_port = env.app_state().stats.metrics_port()
        var head = CafeDocHead(
            lang_out.copy(),
            tr.str["menu_title"](),
            nonce^,
            bootstrap_json^,
            menu_js_src(),
            menu_json=menu_json^,
            origin=req_origin^,
            current_path=req_path.copy(),
        )
        var page = thread(
            cafe_document(head^),
            storefront_group(
                tr,
                StringSpan(req_path),
                "menu",
                mem_mb,
                m_port,
                main_id="cafe-menu",
                main_cls="cafe-container cafe-shell",
            ),
            MenuPageView(
                tr,
                items^,
                roast_batch^,
                orders_summary^,
            ),
        )
        var max_bytes = (
            env.svc().max_render_bytes if env.svc().max_render_bytes
            > 0 else CAFE_MAX_REQUEST_BODY_BYTES
        )
        var html_bytes = render_html_bytes(
            page, env.asgi_payload_allocator(), max_bytes
        )
        if cache_eligible:
            store_menu_in_output_cache(env, scope, lang_out, html_bytes)
        env.app_state().stats.inc_menu_renders()
        env.prom_host().inc_counter(
            "cafe_menu_renders_total",
            "Tier-2 localized effect_html renders on /{lang}/menu",
            UInt64(1),
        )
        ref ctrl = env.sql_control_memory()
        var labels = Dict[String, String]()
        labels[String("locale")] = lang_out.copy()
        var sample = MetricSample(
            MetricDescriptor(
                MetricName(String("cafe.menu.renders"), ctrl),
                MetricKind.counter,
                MetricDomain.general,
            ),
            MetricLabels(labels^, ctrl),
            MetricValue.counter(UInt64(1)),
        )
        var resp = tr.apply_headers(
            MerResponse.html(html_bytes^).set_header(
                String("x-cafe-cache"), String("miss")
            )
        )
        return Otel.record_metric[
            MerError[CafeError], CafeEnv, on_mer_cafe_mem
        ](sample^, env.memory()).flat_map_once_with_storage[
            _MenuSendCap, MerResponse, _after_menu_metric
        ](
            c, _MenuSendCap(lang_out^, resp^)
        )
    except:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].fail_once[
            on_mer_cafe_mem
        ](mer_http_err(UInt16(500), "menu_render_failed"), env.memory())
