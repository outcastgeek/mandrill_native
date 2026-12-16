"""Root locale redirect (`GET`/`HEAD /`) and landing page view (`GET`/`HEAD /{lang}`)."""

from std.collections.string import StringSpan
from effect import Effect, EffectConstruction
from effect.core.capture import UnsafeAuditedCapture
from effect_sql import SqlError, SqlRowSet
from effect_server_identity import read_scope_identity_grant
from effect_html import thread
from effect_html.asgi import render_html_bytes
from effect_server_web import read_scope_web_nonce
from mer import (
    HttpError,
    MerError,
    MerLocalizer,
    MerRequest,
    MerResponse,
    make_localizer_from_matchdict,
    make_translator,
    validate_matchdict_locale,
)
from ...budget import CAFE_MAX_REQUEST_BODY_BYTES
from ...database import MenuItem, decode_menu_items, list_menu_items, on_sql_mem
from ...env import CafeEnv
from ...i18n import CafeI18n
from ...pages import (
    CafeDocHead,
    HOME_JS_SRC,
    HomePageView,
    cafe_document,
    storefront_group,
)
from ...routes import CafeRouteCfg
from ...schemas import encode_menu_catalog_json, encode_page_bootstrap_json
from ..errors import CafeError, mer_http_err, on_mer_cafe_mem, sql_err_to_mer
from ..http import run_with_env
from .cache_loaders import (
    load_orders_summary_effect,
    load_roast_batch_effect,
    request_origin,
)


@fieldwise_init
struct _RootRedirectCap(Movable, UnsafeAuditedCapture):
    var locale_name: String
    var cookie_hdr: String
    var accept_lang: String

    @staticmethod
    def audit_capture():
        pass

    def into_parts(deinit self) -> Tuple[String, String, String]:
        return (self.locale_name^, self.cookie_hdr^, self.accept_lang^)


def _run_root_redirect(
    var cap: _RootRedirectCap, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    var locale_name, cookie_hdr, accept_lang = cap^.into_parts()
    var req_view: MerRequest[CafeEnv]
    try:
        if case .some(conn) = env.asgi_connection():
            req_view = MerRequest[CafeEnv].from_asgi(
                conn.scope(),
                conn,
                env.memory(),
                env.asgi_payload_allocator(),
            )
            if locale_name.byte_length() > 0:
                req_view.locale_name = locale_name^
        else:
            req_view = MerRequest[CafeEnv].dummy(
                String("GET"),
                String("/"),
                env.memory(),
                env.asgi_payload_allocator(),
            )
            if locale_name.byte_length() > 0:
                req_view.locale_name = locale_name^
            if cookie_hdr.byte_length() > 0:
                req_view.set_dummy_header(String("cookie"), cookie_hdr)
            if accept_lang.byte_length() > 0:
                req_view.set_dummy_header(
                    String("accept-language"), accept_lang
                )
    except mem_err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            mem_err^, on_mer_cafe_mem
        )
    var loc = make_localizer_from_matchdict(
        req_view, env.catalog(), StaticString("en-US")
    )
    var tr = make_translator[CafeI18n, CafeRouteCfg](loc)
    var target = tr.path["home"]()
    _ = tr
    _ = loc^
    _ = req_view^
    var resp = MerResponse.redirect(target, status_code=UInt16(302)).with_vary(
        String("Accept-Language")
    )
    return Effect[MerResponse, MerError[CafeError], CafeEnv].succeed_once[
        on_mer_cafe_mem
    ](resp^, env.memory())


def root_locale_redirect_view(
    mut req: MerRequest[CafeEnv],
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    """Bound `@mpkgs/mer` view for `GET /` and `HEAD /` redirecting to `/{negotiated_lang}`.
    """
    var locale_name = req.locale_name.copy()
    var cookie_hdr = req.header("cookie").or_else(String(""))
    var accept_lang = req.header("accept-language").or_else(String(""))
    return run_with_env[_RootRedirectCap, _run_root_redirect](
        req, _RootRedirectCap(locale_name^, cookie_hdr^, accept_lang^)
    )


@fieldwise_init
struct _HomeReqCap(Movable, UnsafeAuditedCapture):
    var lang: StaticString
    var origin: String
    var current_path: String

    @staticmethod
    def audit_capture():
        pass

    def into_parts(deinit self) -> Tuple[StaticString, String, String]:
        return (self.lang, self.origin^, self.current_path^)


@fieldwise_init
struct _HomeItemsCap(Movable, UnsafeAuditedCapture):
    var items: List[MenuItem]
    var lang: StaticString
    var origin: String
    var current_path: String

    @staticmethod
    def audit_capture():
        pass

    def into_parts(
        deinit self,
    ) -> Tuple[List[MenuItem], StaticString, String, String]:
        return (self.items^, self.lang, self.origin^, self.current_path^)


@fieldwise_init
struct _HomeCacheCap(Movable, UnsafeAuditedCapture):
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


def _render_home_with_caches(
    var cap: _HomeCacheCap, var orders_summary: String, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    var items, roast_batch, req_lang, req_origin, req_path = cap^.into_parts()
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
        ](mer_http_err(UInt16(500), "home_render_failed"), env.memory())
    try:
        var tr = make_translator[CafeI18n, CafeRouteCfg](loc)
        var lang_out = tr.lang()
        var is_fr_sql = tr.is_lang("fr")
        var title = tr.str["home_title"]()
        var nonce = read_scope_web_nonce(scope).or_else(String(""))
        var signed_in_user = String("")
        if case .some(sg) = read_scope_identity_grant(scope):
            if sg.authenticated:
                signed_in_user = sg.username.copy()
        var bootstrap_json = encode_page_bootstrap_json(
            env.sql_control_memory(),
            "home",
            lang_out,
            signed_in_user,
            Int64(len(items)),
        )
        var menu_json = encode_menu_catalog_json(
            env.sql_control_memory(), items, is_fr_sql
        )
        ref st = env.app_state().stats
        var snap = st.snapshot()
        var head = CafeDocHead(
            lang_out.copy(),
            title^,
            nonce^,
            bootstrap_json^,
            HOME_JS_SRC,
            menu_json=menu_json^,
            origin=req_origin^,
            current_path=req_path.copy(),
        )
        var page = thread(
            cafe_document(head^),
            storefront_group(
                tr,
                StringSpan(req_path),
                "home",
                st.memory_mb,
                snap.metrics_port,
                main_id="cafe-home",
            ),
            HomePageView(
                tr,
                items^,
                roast_batch^,
                orders_summary^,
                st.memory_mb,
                snap.requests_served,
                snap.menu_cache_hits,
                snap.pickup_orders_collected,
                snap.ws_messages_handled,
            ),
        )
        var max_bytes = (
            env.svc().max_render_bytes if env.svc().max_render_bytes
            > 0 else CAFE_MAX_REQUEST_BODY_BYTES
        )
        var html_bytes = render_html_bytes(
            page, env.asgi_payload_allocator(), max_bytes
        )
        var resp = tr.apply_headers(
            MerResponse.html(html_bytes^).with_cache_control(String("no-store"))
        )
        return Effect[MerResponse, MerError[CafeError], CafeEnv].succeed_once[
            on_mer_cafe_mem
        ](resp^, env.memory())
    except:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].fail_once[
            on_mer_cafe_mem
        ](mer_http_err(UInt16(500), "home_render_failed"), env.memory())


def _after_home_roast(
    var cap: _HomeItemsCap, var roast_batch: String, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    var items, req_lang, req_origin, req_path = cap^.into_parts()
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    try:
        c = EffectConstruction[MerError[CafeError], CafeEnv](
            env.memory().try_clone(), on_mer_cafe_mem
        )
    except err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    return load_orders_summary_effect(c, env).flat_map_once_with_storage[
        _HomeCacheCap, MerResponse, _render_home_with_caches
    ](c, _HomeCacheCap(items^, roast_batch^, req_lang, req_origin^, req_path^))


def _after_home_rows(
    var cap: _HomeReqCap, var rows: SqlRowSet, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    var req_lang, req_origin, req_path = cap^.into_parts()
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    try:
        c = EffectConstruction[MerError[CafeError], CafeEnv](
            env.memory().try_clone(), on_mer_cafe_mem
        )
    except err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    var items: List[MenuItem]
    try:
        items = decode_menu_items(rows)
        _ = rows^
    except sql_err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].fail_once[
            on_mer_cafe_mem
        ](MerError[CafeError].domain(CafeError.from_sql(sql_err)), c.memory())
    return load_roast_batch_effect(c, env).flat_map_once_with_storage[
        _HomeItemsCap, MerResponse, _after_home_roast
    ](c, _HomeItemsCap(items^, req_lang, req_origin^, req_path^))


def _start_home(
    var cap: _HomeReqCap, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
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
        _ = cap^
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    return (
        list_menu_items(env.sql_client(), sql_c)
        .map_error_with_storage[Int, MerError[CafeError], sql_err_to_mer](c, 0)
        .flat_map_once_with_storage[_HomeReqCap, MerResponse, _after_home_rows](
            c, cap^
        )
    )


def home_view(
    mut req: MerRequest[CafeEnv],
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    """Bound `@mpkgs/mer` view for `GET /{lang}` and `HEAD /{lang}`."""
    var lang_opt = validate_matchdict_locale[CafeI18n](req)
    guard case .some(canonical_lang) = lang_opt else:
        return req.http_error[MerResponse, CafeError](
            HttpError.not_found(String("Unsupported locale"))
        )
    var req_origin = request_origin(req)
    var current_path = req.path()
    return run_with_env[_HomeReqCap, _start_home](
        req, _HomeReqCap(canonical_lang, req_origin^, current_path^)
    )
