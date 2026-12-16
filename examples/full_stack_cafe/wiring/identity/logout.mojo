"""Session sign-out view (`POST /identity/logout`) forwarding real incoming headers untouched."""

from effect import Effect, EffectConstruction, RegionAllocator
from asgi import AsgiScope
from effect_server_identity import (
    IdentityError,
    SecretBytes,
    read_scope_identity_grant,
)
from mer import MerError, MerRequest, MerResponse
from ...env import CafeEnv
from ...schemas import encode_logout_response_bytes
from ..errors import (
    CafeError,
    id_err_to_mer,
    mer_http_err,
    on_id_mem,
    on_mer_cafe_mem,
)
from ..http import (
    collect_identity_headers,
    run_with_env,
    send_json_bytes_with_set_cookies,
)


def _after_logout_cookie(
    var cap: Int, var cleared_cookie: String, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    _ = cap
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    try:
        c = EffectConstruction[MerError[CafeError], CafeEnv](
            env.memory().try_clone(), on_mer_cafe_mem
        )
    except err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    try:
        var ctrl_alloc = RegionAllocator(env.control_memory())
        var sc = SecretBytes.from_region(ctrl_alloc, cleared_cookie.as_bytes())
        var body = encode_logout_response_bytes(
            env.sql_control_memory(), env.asgi_payload_allocator()
        )
        return send_json_bytes_with_set_cookies(c, env, UInt16(200), body^, sc^)
    except err:
        _ = err
        return Effect[MerResponse, MerError[CafeError], CafeEnv].fail_once[
            on_mer_cafe_mem
        ](mer_http_err(UInt16(500), "logout_encode_failed"), c.memory())


def _start_logout(
    var scope_opt: Optional[AsgiScope], mut env: CafeEnv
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
    var hdrs = collect_identity_headers(scope, include_csrf=True)
    var actor = sg.borrow_self_grant(env.identity().raw_handle())
    return (
        env.identity()
        .logout_cookie(id_c, actor, hdrs^)
        .map_error_with_storage[Int, MerError[CafeError], id_err_to_mer](c, 0)
        .flat_map_once_with_storage[Int, MerResponse, _after_logout_cookie](
            c, 0
        )
    )


def logout_view(
    mut req: MerRequest[CafeEnv],
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    """Bound `@mpkgs/mer` view for `POST /identity/logout`."""
    return run_with_env[Optional[AsgiScope], _start_logout](req, req.scope())
