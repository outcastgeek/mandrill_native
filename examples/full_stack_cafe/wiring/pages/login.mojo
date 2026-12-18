"""Sign-In & Account Registration page view (`GET /{lang}/login`)."""

from std.collections.string import StringSpan
from effect import Effect
from effect.core.capture import UnsafeAuditedCapture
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
    make_translator,
    validate_matchdict_locale,
)
from ...budget import CAFE_MAX_REQUEST_BODY_BYTES
from ...env import CafeEnv
from ...i18n import CafeI18n
from ...pages import (
    AuthPageView,
    CafeDocHead,
    auth_js_src,
    cafe_document,
    standard_group,
)
from ...routes import CafeRouteCfg
from ...schemas import encode_page_bootstrap_json
from ..errors import CafeError, mer_http_err, on_mer_cafe_mem
from ..http import run_with_env
from .cache_loaders import request_origin


@fieldwise_init
struct _LoginReqCap(Movable, UnsafeAuditedCapture):
    var lang: StaticString
    var origin: String
    var current_path: String

    @staticmethod
    def audit_capture():
        pass

    def into_parts(deinit self) -> Tuple[StaticString, String, String]:
        return (self.lang, self.origin^, self.current_path^)


def _render_login_page(
    var cap: _LoginReqCap, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    var req_lang, req_origin, req_path = cap^.into_parts()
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
        ](mer_http_err(UInt16(500), "login_page_render_failed"), env.memory())
    try:
        var tr = make_translator[CafeI18n, CafeRouteCfg](loc)
        var lang_out = tr.lang()
        var title = tr.str["login_title"]()
        var nonce = read_scope_web_nonce(scope).or_else(String(""))

        var signed_in_user = String("")
        if case .some(sg) = read_scope_identity_grant(scope):
            if sg.authenticated:
                signed_in_user = sg.username.copy()
        var bootstrap_json = encode_page_bootstrap_json(
            env.sql_control_memory(), "auth", lang_out, signed_in_user
        )
        ref st = env.app_state().stats
        var head = CafeDocHead(
            lang_out.copy(),
            title^,
            nonce^,
            bootstrap_json^,
            auth_js_src(),
            origin=req_origin^,
            current_path=req_path.copy(),
        )
        var page = thread(
            cafe_document(head^),
            standard_group(
                tr,
                StringSpan(req_path),
                "login_page",
                st.memory_mb,
                st.metrics_port(),
                main_id="cafe-auth",
            ),
            AuthPageView(tr, signed_in_user^),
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
        return Effect[MerResponse, MerError[CafeError], CafeEnv].succeed_once[
            on_mer_cafe_mem
        ](resp^, env.memory())
    except:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].fail_once[
            on_mer_cafe_mem
        ](mer_http_err(UInt16(500), "login_page_render_failed"), env.memory())


def login_page_view(
    mut req: MerRequest,
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    """Bound `@mpkgs/mer` view for `GET /{lang}/login`."""
    var lang_opt = validate_matchdict_locale[CafeI18n](req)
    guard case .some(canonical_lang) = lang_opt else:
        return req.http_error[MerResponse, CafeError, CafeEnv](
            HttpError.not_found(String("Unsupported locale"))
        )
    var req_origin = request_origin(req)
    var current_path = req.path()
    return run_with_env[_LoginReqCap, _render_login_page](
        req, _LoginReqCap(canonical_lang, req_origin^, current_path^)
    )
