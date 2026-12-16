"""Post-password login chain issuing dual volatile-zeroed session & antiforgery `Set-Cookie` headers."""

from effect import Effect, EffectConstruction, RegionAllocator
from effect.core.capture import UnsafeAuditedCapture
from effect_server_identity import (
    AntiforgeryBundle,
    CookieSignInResult,
    HttpHeader,
    IdentityError,
    LoginResult,
    SecretBytes,
)
from effect_server_web import extract_cookie_pair
from mer import MerError, MerResponse
from ...env import CafeEnv
from ...schemas import encode_login_response_bytes
from ..errors import (
    CafeError,
    id_err_to_mer,
    mer_http_err,
    on_id_mem,
    on_mer_cafe_mem,
)
from ..http import secret_as_span, send_json_bytes_with_set_cookies


struct LoginCap(Movable, UnsafeAuditedCapture):
    var username: String
    var origin: String
    var sec_fetch_site: String
    var session_set_cookie: SecretBytes

    @staticmethod
    def audit_capture():
        pass

    def __init__(
        out self,
        var username: String,
        var origin: String,
        var sec_fetch_site: String,
        var session_set_cookie: SecretBytes = SecretBytes(),
    ):
        self.username = username^
        self.origin = origin^
        self.sec_fetch_site = sec_fetch_site^
        self.session_set_cookie = session_set_cookie^

    def into_parts(
        deinit self,
    ) -> Tuple[String, String, String, SecretBytes]:
        return (
            self.username^,
            self.origin^,
            self.sec_fetch_site^,
            self.session_set_cookie^,
        )


def _login_after_csrf(
    var cap: LoginCap, var csrf: AntiforgeryBundle, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    var username, _origin, _sfs, session_set_cookie = cap^.into_parts()
    _ = _origin^
    _ = _sfs^
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    try:
        c = EffectConstruction[MerError[CafeError], CafeEnv](
            env.memory().try_clone(), on_mer_cafe_mem
        )
    except err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    env.app_state().stats.inc_auth_logins()
    try:
        var ctrl_alloc = RegionAllocator(env.control_memory())
        var csrf_cookie = csrf.set_cookie_header.try_clone_in_region(ctrl_alloc)
        var body = encode_login_response_bytes(
            env.sql_control_memory(),
            env.asgi_payload_allocator(),
            username,
            secret_as_span(csrf.token),
        )
        _ = csrf^
        return send_json_bytes_with_set_cookies(
            c, env, UInt16(200), body^, session_set_cookie^, csrf_cookie^
        )
    except err:
        _ = err
        return Effect[MerResponse, MerError[CafeError], CafeEnv].fail_once[
            on_mer_cafe_mem
        ](mer_http_err(UInt16(500), "login_encode_failed"), env.memory())


def _login_after_sign_in_cookie(
    var cap: LoginCap, var sign_in: CookieSignInResult, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    var username, origin, sec_fetch_site, _old_ck = cap^.into_parts()
    _ = _old_ck^
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    var id_c: EffectConstruction[IdentityError, CafeEnv]
    var session_cookie: SecretBytes
    try:
        c = EffectConstruction[MerError[CafeError], CafeEnv](
            env.memory().try_clone(), on_mer_cafe_mem
        )
        id_c = EffectConstruction[IdentityError, CafeEnv](
            env.memory().try_clone(), on_id_mem
        )
        var ctrl_alloc = RegionAllocator(env.control_memory())
        session_cookie = sign_in.set_cookie_header.try_clone_in_region(
            ctrl_alloc
        )
    except err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    var session_pair = extract_cookie_pair(
        secret_as_span(sign_in.set_cookie_header)
    )
    _ = sign_in^
    var hdrs = List[HttpHeader]()
    hdrs.append(HttpHeader(String("cookie"), session_pair^))
    if origin.byte_length() > 0:
        hdrs.append(HttpHeader(String("origin"), origin.copy()))
    if sec_fetch_site.byte_length() > 0:
        hdrs.append(HttpHeader(String("sec-fetch-site"), sec_fetch_site.copy()))
    return (
        env.identity()
        .issue_antiforgery(id_c, hdrs^)
        .map_error_with_storage[Int, MerError[CafeError], id_err_to_mer](c, 0)
        .flat_map_once_with_storage[LoginCap, MerResponse, _login_after_csrf](
            c,
            LoginCap(username^, origin^, sec_fetch_site^, session_cookie^),
        )
    )


def login_after_password(
    var cap: LoginCap, var login_res: LoginResult, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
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
    if not login_res.is_completed():
        return Effect[MerResponse, MerError[CafeError], CafeEnv].fail_once[
            on_mer_cafe_mem
        ](mer_http_err(UInt16(401), "invalid_credentials"), c.memory())
    var cookie_eff = env.identity().sign_in_cookie(
        id_c, login_res.take_completed()
    )
    return cookie_eff^.map_error_with_storage[
        Int, MerError[CafeError], id_err_to_mer
    ](c, 0).flat_map_once_with_storage[
        LoginCap, MerResponse, _login_after_sign_in_cookie
    ](
        c, cap^
    )
