"""Authenticated Pickup Counter page view (`GET /{lang}/pickup`) with `authorize_once` + SQL orders & menu."""

from effect import Effect, EffectConstruction
from effect.core.capture import UnsafeAuditedCapture
from asgi import AsgiScope
from effect_sql import SqlError, SqlRowSet
from effect_server_identity import (
    IdentityError,
    PERM_OP_APPLICATION,
    PERM_TARGET_APPLICATION,
    PermissionGrant,
    Uuid16,
    read_scope_identity_grant,
)
from effect_html import frag, thread
from effect_html.asgi import render_html_bytes
from effect_server_web import read_scope_web_nonce
from mer import (
    MerError,
    MerLocalizer,
    MerRequest,
    MerResponse,
    make_translator,
    resolve_url_origin,
    validate_matchdict_locale,
)
from ...budget import CAFE_MAX_REQUEST_BODY_BYTES
from ...database import (
    PickupOrder,
    decode_menu_items,
    decode_pickup_orders,
    list_menu_items,
    list_pickup_orders_for_user,
    on_sql_mem,
)
from ...env import CafeEnv
from ...i18n import CafeI18n
from ...pages import (
    CafeDocHead,
    PICKUP_JS_SRC,
    cafe_document,
    pickup_header,
    pickup_order_form,
    pickup_orders_card,
    standard_group,
)
from ...routes import CafeRouteCfg
from ...schemas import encode_menu_catalog_json, encode_page_bootstrap_json
from ..errors import (
    CafeError,
    mer_http_err,
    on_id_mem,
    on_mer_cafe_mem,
    pickup_authz_err_to_mer,
    sql_err_to_mer,
)
from ..http import run_with_env


struct _PickupReqCap(Movable, UnsafeAuditedCapture):
    var scope_opt: Optional[AsgiScope]
    var canon_lang: StaticString
    var req_origin: String
    var current_path: String

    @staticmethod
    def audit_capture():
        pass

    def __init__(
        out self,
        var scope_opt: Optional[AsgiScope],
        canon_lang: StaticString,
        var req_origin: String,
        var current_path: String,
    ):
        self.scope_opt = scope_opt^
        self.canon_lang = canon_lang
        self.req_origin = req_origin^
        self.current_path = current_path^

    def into_parts(
        deinit self,
    ) -> Tuple[Optional[AsgiScope], StaticString, String, String]:
        return (
            self.scope_opt^,
            self.canon_lang,
            self.req_origin^,
            self.current_path^,
        )


struct PickupUserCap(Movable, UnsafeAuditedCapture):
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


struct _PickupOrdersCap(Movable, UnsafeAuditedCapture):
    var username: String
    var orders: List[PickupOrder]
    var canon_lang: StaticString
    var req_origin: String
    var current_path: String

    @staticmethod
    def audit_capture():
        pass

    def __init__(
        out self,
        var username: String,
        var orders: List[PickupOrder],
        canon_lang: StaticString,
        var req_origin: String,
        var current_path: String,
    ):
        self.username = username^
        self.orders = orders^
        self.canon_lang = canon_lang
        self.req_origin = req_origin^
        self.current_path = current_path^

    def into_parts(
        deinit self,
    ) -> Tuple[String, List[PickupOrder], StaticString, String, String]:
        return (
            self.username^,
            self.orders^,
            self.canon_lang,
            self.req_origin^,
            self.current_path^,
        )


def _render_pickup_page_from_menu(
    var cap: _PickupOrdersCap, var menu_rows: SqlRowSet, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    var username, orders, canon_lang, req_origin, current_path = (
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
        ](mer_http_err(UInt16(500), "pickup_render_failed"), env.memory())
    try:
        var menu_items = decode_menu_items(menu_rows)
        _ = menu_rows^
        var tr = make_translator[CafeI18n, CafeRouteCfg](localizer)
        var lang_out = tr.lang()
        var title = tr.str["pickup_title"]()
        var nonce = read_scope_web_nonce(scope).or_else(String(""))
        var bootstrap_json = encode_page_bootstrap_json(
            env.sql_control_memory(),
            "pickup",
            lang_out,
            username,
            Int64(len(orders)),
        )
        var menu_json = encode_menu_catalog_json(
            env.sql_control_memory(), menu_items, tr.is_lang("fr")
        )
        ref st = env.app_state().stats
        var head = CafeDocHead(
            lang_out^,
            title^,
            nonce^,
            bootstrap_json^,
            PICKUP_JS_SRC,
            menu_json=menu_json^,
            origin=req_origin^,
            current_path=current_path.copy(),
        )
        var page = thread(
            cafe_document(head^),
            standard_group(
                tr,
                current_path,
                "pickup_page",
                st.memory_mb,
                st.metrics_port(),
                main_id="pickup-page",
            ),
            frag[
                pickup_header(tr, username),
                pickup_order_form(tr, "", Span(menu_items)),
                pickup_orders_card(tr, Span(orders)),
            ],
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
        ](mer_http_err(UInt16(500), "pickup_render_failed"), env.memory())


def _after_pickup_orders(
    var cap: PickupUserCap, var rows: SqlRowSet, mut env: CafeEnv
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
    var orders: List[PickupOrder]
    try:
        orders = decode_pickup_orders(rows)
        _ = rows^
    except sql_err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].fail_once[
            on_mer_cafe_mem
        ](MerError[CafeError].domain(CafeError.from_sql(sql_err)), c.memory())
    return (
        list_menu_items(env.sql_client(), sql_c)
        .map_error_with_storage[Int, MerError[CafeError], sql_err_to_mer](c, 0)
        .flat_map_once_with_storage[
            _PickupOrdersCap, MerResponse, _render_pickup_page_from_menu
        ](
            c,
            _PickupOrdersCap(
                username^, orders^, canon_lang, req_origin^, current_path^
            ),
        )
    )


def _pickup_after_authz(
    var cap: PickupUserCap, var perm: PermissionGrant, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    _ = perm^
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
        list_pickup_orders_for_user(env.sql_client(), sql_c, cap.username)
        .map_error_with_storage[Int, MerError[CafeError], sql_err_to_mer](c, 0)
        .flat_map_once_with_storage[
            PickupUserCap, MerResponse, _after_pickup_orders
        ](c, cap^)
    )


def _start_pickup_page(
    var cap: _PickupReqCap, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    var scope_opt, canon_lang, req_origin, current_path = cap^.into_parts()
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    var id_c: EffectConstruction[IdentityError, CafeEnv]
    try:
        c = EffectConstruction[MerError[CafeError], CafeEnv](
            env.memory().try_clone(), on_mer_cafe_mem
        )
        id_c = EffectConstruction[IdentityError, CafeEnv](
            env.memory().try_clone(), on_id_mem
        )
    except err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    guard case .some(scope) = scope_opt else:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].fail_once[
            on_mer_cafe_mem
        ](mer_http_err(UInt16(401), "unauthorized"), c.memory())
    var grant_opt = read_scope_identity_grant(scope)
    if not grant_opt:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].fail_once[
            on_mer_cafe_mem
        ](mer_http_err(UInt16(401), "unauthorized"), c.memory())
    var sg = grant_opt.take()
    var actor = sg.borrow_self_grant(env.identity().raw_handle())
    var authz_eff = env.identity().authorize_once_permission(
        id_c,
        actor,
        String("orders.write"),
        String("orders"),
        PERM_TARGET_APPLICATION,
        Uuid16.nil(),
        PERM_OP_APPLICATION,
    )
    return authz_eff^.map_error_with_storage[
        Int, MerError[CafeError], pickup_authz_err_to_mer
    ](c, 0).flat_map_once_with_storage[
        PickupUserCap, MerResponse, _pickup_after_authz
    ](
        c,
        PickupUserCap(
            sg.username.copy(), canon_lang, req_origin^, current_path^
        ),
    )


def pickup_page_view(
    mut req: MerRequest[CafeEnv],
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    """Bound `@mpkgs/mer` view for `GET /{lang}/pickup`."""
    guard case .some(canon_lang) = validate_matchdict_locale[CafeI18n](
        req
    ) else:
        return req.fail[MerResponse, CafeError](
            mer_http_err(UInt16(404), "not_found")
        )
    var req_root_path = String("")
    if case .some(sc) = req.scope():
        req_root_path = sc.root_path_string()
    var req_origin = resolve_url_origin(req.scheme(), req.host(), req_root_path)
    var current_path = req.path()
    return run_with_env[_PickupReqCap, _start_pickup_page](
        req,
        _PickupReqCap(req.scope(), canon_lang, req_origin^, current_path^),
    )
