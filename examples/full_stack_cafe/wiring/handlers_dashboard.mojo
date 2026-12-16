"""Operator-authorized Dashboard HTML view (`GET /{lang}/dashboard`) with live SQL availability & barista queue."""

from effect import Effect, EffectConstruction
from effect.core.capture import UnsafeAuditedCapture
from effect_sql import SqlError, SqlRowSet
from effect_html import thread
from effect_html.asgi import render_html_bytes
from effect_server_web import AvailabilityReport, read_scope_web_nonce
from mer import (
    MerError,
    MerLocalizer,
    MerRequest,
    MerResponse,
    make_translator,
    resolve_url_origin,
    validate_matchdict_locale,
)
from ..budget import CAFE_MAX_REQUEST_BODY_BYTES
from ..database import (
    decode_pickup_orders,
    list_active_orders_for_barista,
    on_sql_mem,
)
from ..env import CafeEnv
from ..i18n import CafeI18n
from ..pages import (
    CafeDocHead,
    DASHBOARD_JS_SRC,
    DashboardPageView,
    cafe_document,
    standard_group,
)
from ..routes import CafeRouteCfg
from ..schemas import encode_page_bootstrap_json
from .dashboard_sse import build_live_sql_avail_effect
from .errors import CafeError, mer_http_err, on_mer_cafe_mem, sql_err_to_mer
from .http import run_with_env


struct _DashUserCap(Movable, UnsafeAuditedCapture):
    var username: String
    var canon_lang: StaticString
    var req_origin: String
    var current_path: String

    @staticmethod
    def audit_capture():
        pass

    def __init__(
        out self,
        var username: String,
        canon_lang: StaticString,
        var req_origin: String,
        var current_path: String,
    ):
        self.username = username^
        self.canon_lang = canon_lang
        self.req_origin = req_origin^
        self.current_path = current_path^

    def into_parts(
        deinit self,
    ) -> Tuple[String, StaticString, String, String]:
        return (
            self.username^,
            self.canon_lang,
            self.req_origin^,
            self.current_path^,
        )


struct _DashAvailCap(Movable, UnsafeAuditedCapture):
    var username: String
    var avail: AvailabilityReport
    var canon_lang: StaticString
    var req_origin: String
    var current_path: String

    @staticmethod
    def audit_capture():
        pass

    def __init__(
        out self,
        var username: String,
        var avail: AvailabilityReport,
        canon_lang: StaticString,
        var req_origin: String,
        var current_path: String,
    ):
        self.username = username^
        self.avail = avail^
        self.canon_lang = canon_lang
        self.req_origin = req_origin^
        self.current_path = current_path^

    def into_parts(
        deinit self,
    ) -> Tuple[String, AvailabilityReport, StaticString, String, String]:
        return (
            self.username^,
            self.avail^,
            self.canon_lang,
            self.req_origin^,
            self.current_path^,
        )


def _render_dashboard_html(
    var cap: _DashAvailCap, var queue_rows: SqlRowSet, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    var username, avail, canon_lang, req_origin, current_path = (
        cap^.into_parts()
    )
    guard case .some(conn) = env.asgi_connection() else:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].succeed_once[
            on_mer_cafe_mem
        ](MerResponse.empty(UInt16(200)), env.memory())
    var scope = conn.scope()
    var localizer: MerLocalizer
    try:
        localizer = MerLocalizer.from_catalog(env.catalog(), String(canon_lang))
    except loc_err:
        _ = loc_err^
        return Effect[MerResponse, MerError[CafeError], CafeEnv].fail_once[
            on_mer_cafe_mem
        ](mer_http_err(UInt16(500), "dashboard_failed"), env.memory())
    try:
        var active_orders = decode_pickup_orders(queue_rows)
        _ = queue_rows^
        var snap = env.sampler().sample_now()
        var tr = make_translator[CafeI18n, CafeRouteCfg](localizer)
        var lang_out = tr.lang()
        var title = tr.str["dashboard_title"]()
        var nonce = read_scope_web_nonce(scope).or_else(String(""))
        var live_path = env.dashboard().policy.live_path.copy()
        var bootstrap_json = encode_page_bootstrap_json(
            env.sql_control_memory(),
            "dashboard",
            lang_out,
            username,
            Int64(len(active_orders)),
        )
        ref st = env.app_state().stats
        var counts = st.snapshot()
        var datastar_init = String("@get('") + live_path + "')"
        var head = CafeDocHead(
            lang_out^,
            title^,
            nonce^,
            bootstrap_json^,
            DASHBOARD_JS_SRC,
            body_data_init=datastar_init^,
            origin=req_origin^,
            current_path=current_path.copy(),
        )
        var page = thread(
            cafe_document(head^),
            standard_group(
                tr,
                current_path,
                "dashboard_page",
                st.memory_mb,
                counts.metrics_port,
                main_id="operator-dashboard",
            ),
            DashboardPageView(
                tr,
                username^,
                live_path^,
                snap,
                avail^,
                active_orders^,
                st.memory_mb,
                counts.metrics_port,
                counts.requests_served,
                counts.menu_cache_hits,
                counts.pickup_orders_collected,
                counts.ws_messages_handled,
            ),
        )
        var max_bytes = (
            env.svc().max_render_bytes if env.svc().max_render_bytes
            > 0 else CAFE_MAX_REQUEST_BODY_BYTES
        )
        var body = render_html_bytes(
            page, env.asgi_payload_allocator(), max_bytes
        )
        var resp = tr.apply_headers(
            MerResponse.html(body^).with_cache_control(
                String("private, no-store")
            )
        )
        return Effect[MerResponse, MerError[CafeError], CafeEnv].succeed_once[
            on_mer_cafe_mem
        ](resp^, env.memory())
    except err:
        _ = err
        return Effect[MerResponse, MerError[CafeError], CafeEnv].fail_once[
            on_mer_cafe_mem
        ](mer_http_err(UInt16(500), "dashboard_failed"), env.memory())


def _after_dash_avail(
    var cap: _DashUserCap, var avail: AvailabilityReport, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    var username, canon_lang, req_origin, current_path = cap^.into_parts()
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    var sql_c: EffectConstruction[SqlError, CafeEnv]
    try:
        c = EffectConstruction[MerError[CafeError], CafeEnv](
            env.memory().try_clone(), on_mer_cafe_mem
        )
        sql_c = EffectConstruction[SqlError, CafeEnv](
            env.memory().try_clone(), on_sql_mem
        )
    except err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    return (
        list_active_orders_for_barista(env.sql_client(), sql_c)
        .map_error_with_storage[Int, MerError[CafeError], sql_err_to_mer](c, 0)
        .flat_map_once_with_storage[
            _DashAvailCap, MerResponse, _render_dashboard_html
        ](
            c,
            _DashAvailCap(
                username^, avail^, canon_lang, req_origin^, current_path^
            ),
        )
    )


def _start_dashboard_page(
    var cap: _DashUserCap, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    try:
        c = EffectConstruction[MerError[CafeError], CafeEnv](
            env.memory().try_clone(), on_mer_cafe_mem
        )
    except err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    return build_live_sql_avail_effect(c, env).flat_map_once_with_storage[
        _DashUserCap, MerResponse, _after_dash_avail
    ](c, cap^)


def dashboard_page_view(
    mut req: MerRequest[CafeEnv],
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    """Bound `@mpkgs/mer` view for `GET /{lang}/dashboard`."""
    guard case .some(canon_lang) = validate_matchdict_locale[CafeI18n](
        req
    ) else:
        return req.fail[MerResponse, CafeError](
            mer_http_err(UInt16(404), "not_found")
        )
    var grant_opt = req.identity_grant()
    if not grant_opt:
        return req.fail[MerResponse, CafeError](
            mer_http_err(UInt16(401), "unauthorized")
        )
    var sg = grant_opt.take()
    var is_op = sg.authenticated and (
        sg.has_role("operator") or sg.has_role("OPERATOR")
    )
    if not is_op:
        return req.fail[MerResponse, CafeError](
            mer_http_err(UInt16(403), "operator_required")
        )
    var req_root_path = String("")
    if case .some(sc) = req.scope():
        req_root_path = sc.root_path_string()
    var req_origin = resolve_url_origin(req.scheme(), req.host(), req_root_path)
    var current_path = req.path()
    return run_with_env[_DashUserCap, _start_dashboard_page](
        req,
        _DashUserCap(
            sg.username.copy(), canon_lang, req_origin^, current_path^
        ),
    )
