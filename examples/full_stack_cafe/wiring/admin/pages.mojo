"""Typed `effect_html` RBAC Admin HTML page views (`GET /{lang}/admin/roles` and `GET /{lang}/admin/accounts`)."""

from std.collections.string import StringSpan
from effect import Effect, EffectConstruction
from effect.core.capture import UnsafeAuditedCapture
from effect_html import thread
from effect_html.asgi import render_html_bytes
from effect_server_web import read_scope_web_nonce
from mer import (
    MerError,
    MerLocalizer,
    MerResponse,
    env_effect_construction,
    env_fail,
    env_succeed,
    make_translator,
    resolve_url_origin,
    validate_matchdict_locale,
)
from ...budget import CAFE_MAX_REQUEST_BODY_BYTES
from ...env import CafeEnv
from ...i18n import CafeI18n
from ...pages import (
    AdminAccountsPageView,
    AdminRolesPageView,
    CafeDocHead,
    cafe_document,
    standard_group,
)
from ...routes import CafeRouteCfg
from ...schemas import (
    AdminAccountItem,
    AdminRoleItem,
    encode_page_bootstrap_json,
)
from ..errors import CafeError, mer_http_err, on_mer_cafe_mem
from .helpers import (
    load_authorized_accounts_effect,
    load_authorized_roles_effect,
)


@fieldwise_init
struct _AdminPageCap(Movable, UnsafeAuditedCapture):
    var username: String
    var canon_lang: StaticString
    var req_origin: String
    var current_path: String

    @staticmethod
    def audit_capture():
        pass

    def into_parts(deinit self) -> Tuple[String, StaticString, String, String]:
        return (
            self.username^,
            self.canon_lang,
            self.req_origin^,
            self.current_path^,
        )


def _render_admin_roles_html(
    var cap: _AdminPageCap, var roles: List[AdminRoleItem], mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    var username, canon_lang, req_origin, current_path = cap^.into_parts()
    var nonce = String("")
    if case .some(conn) = env.asgi_connection():
        nonce = read_scope_web_nonce(conn.scope()).or_else(String(""))
    var localizer: MerLocalizer
    try:
        localizer = MerLocalizer.from_catalog(env.catalog(), String(canon_lang))
    except loc_err:
        _ = loc_err^
        return env_fail[MerResponse, CafeError, CafeEnv](
            env, mer_http_err(UInt16(500), "admin_roles_render_failed")
        )
    try:
        var tr = make_translator[CafeI18n, CafeRouteCfg](localizer)
        var lang_out = tr.lang()
        var title = tr.str["admin_roles_title"]()
        var bootstrap_json = encode_page_bootstrap_json(
            env.sql_control_memory(),
            "admin_roles",
            lang_out,
            username,
            Int64(len(roles)),
        )
        ref st = env.app_state().stats
        var head = CafeDocHead(
            lang_out^,
            title^,
            nonce^,
            bootstrap_json^,
            StaticString(""),
            origin=req_origin^,
            current_path=current_path.copy(),
        )
        var page = thread(
            cafe_document(head^),
            standard_group(
                tr,
                StringSpan(current_path),
                "admin_roles_page",
                st.memory_mb,
                st.metrics_port(),
                main_id="admin-roles-page",
            ),
            AdminRolesPageView(tr, username^, String(""), roles^),
        )
        var max_bytes = (
            env.svc().max_render_bytes if env.svc().max_render_bytes
            > 0 else CAFE_MAX_REQUEST_BODY_BYTES
        )
        var html_bytes = render_html_bytes(
            page, env.asgi_payload_allocator(), max_bytes
        )
        var resp = tr.apply_headers(
            MerResponse.html(html_bytes^).with_cache_control(
                String("private, no-store")
            )
        )
        return env_succeed[MerResponse, CafeError, CafeEnv](env, resp^)
    except err:
        _ = err
        return env_fail[MerResponse, CafeError, CafeEnv](
            env, mer_http_err(UInt16(500), "admin_roles_render_failed")
        )


def _render_admin_accounts_html(
    var cap: _AdminPageCap,
    var accounts: List[AdminAccountItem],
    mut env: CafeEnv,
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    var username, canon_lang, req_origin, current_path = cap^.into_parts()
    var nonce = String("")
    if case .some(conn) = env.asgi_connection():
        nonce = read_scope_web_nonce(conn.scope()).or_else(String(""))
    var localizer: MerLocalizer
    try:
        localizer = MerLocalizer.from_catalog(env.catalog(), String(canon_lang))
    except loc_err:
        _ = loc_err^
        return env_fail[MerResponse, CafeError, CafeEnv](
            env, mer_http_err(UInt16(500), "admin_accounts_render_failed")
        )
    try:
        var tr = make_translator[CafeI18n, CafeRouteCfg](localizer)
        var lang_out = tr.lang()
        var title = tr.str["admin_accounts_title"]()
        var bootstrap_json = encode_page_bootstrap_json(
            env.sql_control_memory(),
            "admin_accounts",
            lang_out,
            username,
            Int64(len(accounts)),
        )
        ref st = env.app_state().stats
        var head = CafeDocHead(
            lang_out^,
            title^,
            nonce^,
            bootstrap_json^,
            StaticString(""),
            origin=req_origin^,
            current_path=current_path.copy(),
        )
        var page = thread(
            cafe_document(head^),
            standard_group(
                tr,
                StringSpan(current_path),
                "admin_accounts_page",
                st.memory_mb,
                st.metrics_port(),
                main_id="admin-accounts-page",
            ),
            AdminAccountsPageView(tr, username^, String(""), accounts^),
        )
        var max_bytes = (
            env.svc().max_render_bytes if env.svc().max_render_bytes
            > 0 else CAFE_MAX_REQUEST_BODY_BYTES
        )
        var html_bytes = render_html_bytes(
            page, env.asgi_payload_allocator(), max_bytes
        )
        var resp = tr.apply_headers(
            MerResponse.html(html_bytes^).with_cache_control(
                String("private, no-store")
            )
        )
        return env_succeed[MerResponse, CafeError, CafeEnv](env, resp^)
    except err:
        _ = err
        return env_fail[MerResponse, CafeError, CafeEnv](
            env, mer_http_err(UInt16(500), "admin_accounts_render_failed")
        )


def admin_roles_page_view(
    mut env: CafeEnv,
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    """Bound env-first view for `GET /{lang}/admin/roles` (`permission="admin.roles.manage"`)."""
    guard case .some(canon_lang) = validate_matchdict_locale[CafeI18n](
        env.mer_request()
    ) else:
        return env_fail[MerResponse, CafeError, CafeEnv](
            env, mer_http_err(UInt16(404), "not_found")
        )
    var grant_opt = env.mer_request().identity_grant()
    if not grant_opt:
        return env_fail[MerResponse, CafeError, CafeEnv](
            env, mer_http_err(UInt16(401), "unauthorized")
        )
    var sg = grant_opt.take()
    var req_root_path = String("")
    if case .some(sc) = env.mer_request().scope():
        req_root_path = sc.root_path_string()
    var req_origin = resolve_url_origin(
        env.mer_request().scheme(), env.mer_request().host(), req_root_path
    )
    var current_path = env.mer_request().path()
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    try:
        c = env_effect_construction[CafeError, CafeEnv](env)
    except err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    var actor = sg.borrow_self_grant(env.identity().raw_handle())
    return load_authorized_roles_effect(env, actor).flat_map_once_with_storage[
        _AdminPageCap, MerResponse, _render_admin_roles_html
    ](
        c,
        _AdminPageCap(
            sg.username.copy(), canon_lang, req_origin^, current_path^
        ),
    )


def admin_accounts_page_view(
    mut env: CafeEnv,
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    """Bound env-first view for `GET /{lang}/admin/accounts` (`permission="admin.accounts.manage"`)."""
    guard case .some(canon_lang) = validate_matchdict_locale[CafeI18n](
        env.mer_request()
    ) else:
        return env_fail[MerResponse, CafeError, CafeEnv](
            env, mer_http_err(UInt16(404), "not_found")
        )
    var grant_opt = env.mer_request().identity_grant()
    if not grant_opt:
        return env_fail[MerResponse, CafeError, CafeEnv](
            env, mer_http_err(UInt16(401), "unauthorized")
        )
    var sg = grant_opt.take()
    var req_root_path = String("")
    if case .some(sc) = env.mer_request().scope():
        req_root_path = sc.root_path_string()
    var req_origin = resolve_url_origin(
        env.mer_request().scheme(), env.mer_request().host(), req_root_path
    )
    var current_path = env.mer_request().path()
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    try:
        c = env_effect_construction[CafeError, CafeEnv](env)
    except err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    var actor = sg.borrow_self_grant(env.identity().raw_handle())
    return load_authorized_accounts_effect(
        env, actor
    ).flat_map_once_with_storage[
        _AdminPageCap, MerResponse, _render_admin_accounts_html
    ](
        c,
        _AdminPageCap(
            sg.username.copy(), canon_lang, req_origin^, current_path^
        ),
    )
