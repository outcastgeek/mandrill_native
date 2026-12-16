"""Password login view (`POST /identity/login`) with `RateLimiter` and regional `SecretBytes` decoding."""

from effect import Effect, EffectConstruction, RegionAllocator
from effect.encoding.owned import EncodingBytes
from effect_server_identity import IdentityError, SecretBytes
from mer import MerError, MerRequest, MerResponse
from ...env import CafeEnv
from ...schemas import extract_credentials_body
from ..errors import (
    CafeError,
    login_id_err_to_mer,
    mer_http_err,
    on_id_mem,
    on_mer_cafe_mem,
)
from ..http import (
    BODY_MEDIA_JSON,
    BODY_MEDIA_UNSUPPORTED,
    client_rate_limit_key,
    enforce_cafe_rate_limit,
    parse_body_media_type,
    read_cafe_body,
    scope_header_or_empty,
)
from .login_cookies import LoginCap, login_after_password


def _handle_login_body(
    var media: UInt8, var body: EncodingBytes, mut env: CafeEnv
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
    guard case .some(conn) = env.asgi_connection() else:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].succeed_once[
            on_mer_cafe_mem
        ](MerResponse.empty(UInt16(200)), c.memory())
    var ctrl_alloc: RegionAllocator
    try:
        ctrl_alloc = RegionAllocator(env.control_memory())
    except mem_err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            mem_err^, on_mer_cafe_mem
        )
    var username: String
    var pw_sec: SecretBytes
    try:
        username, pw_sec = extract_credentials_body(
            body.as_slice(),
            media == BODY_MEDIA_JSON,
            env.sql_control_memory(),
            env.asgi_payload_allocator(),
            ctrl_alloc,
        )
    except werr:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].fail_once[
            on_mer_cafe_mem
        ](MerError[CafeError].domain(CafeError.from_web(werr)), env.memory())
    if username.byte_length() == 0 or pw_sec.byte_len() == 0:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].fail_once[
            on_mer_cafe_mem
        ](
            mer_http_err(UInt16(400), "username_and_password_required"),
            c.memory(),
        )
    var scope = conn.scope()
    var origin = scope_header_or_empty(scope, "origin")
    var sfs = scope_header_or_empty(scope, "sec-fetch-site")
    var login_eff = env.identity().login(
        id_c,
        username.copy(),
        pw_sec^,
        persistent=True,
        lockout_on_failure=True,
    )
    return login_eff^.map_error_with_storage[
        Int, MerError[CafeError], login_id_err_to_mer
    ](c, 0).flat_map_once_with_storage[
        LoginCap, MerResponse, login_after_password
    ](
        c, LoginCap(username^, origin^, sfs^)
    )


def login_view(
    mut req: MerRequest[CafeEnv],
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    """Bound `@mpkgs/mer` view for `POST /identity/login`."""
    guard case .some(scope) = req.scope() else:
        return req.fail[MerResponse, CafeError](
            mer_http_err(UInt16(400), "invalid_request")
        )
    var media = parse_body_media_type(scope)
    if media == BODY_MEDIA_UNSUPPORTED:
        return req.fail[MerResponse, CafeError](
            mer_http_err(UInt16(415), "unsupported_media_type")
        )
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    try:
        c = req.effect_construction[CafeError]()
    except mem_err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            mem_err^, on_mer_cafe_mem
        )
    var body_eff = read_cafe_body(req).flat_map_once_with_storage[
        UInt8, MerResponse, _handle_login_body
    ](c, media)
    return enforce_cafe_rate_limit(
        req, client_rate_limit_key(scope, "login"), body_eff^
    )
