"""Antiforgery CSRF issuance view (`GET /identity/csrf`) forwarding real incoming headers."""

from effect import Effect, EffectConstruction, RegionAllocator
from asgi import AsgiScope
from effect_server_identity import AntiforgeryBundle, IdentityError
from mer import MerError, MerRequest, MerResponse
from ...env import CafeEnv
from ...schemas import encode_csrf_response_bytes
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
    secret_as_span,
    send_json_bytes_with_set_cookies,
)


def _after_csrf_only(
    var cap: Int, var csrf: AntiforgeryBundle, mut env: CafeEnv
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
        var sc = csrf.set_cookie_header.try_clone_in_region(ctrl_alloc)
        var body = encode_csrf_response_bytes(
            env.sql_control_memory(),
            env.asgi_payload_allocator(),
            secret_as_span(csrf.token),
        )
        _ = csrf^
        return send_json_bytes_with_set_cookies(c, env, UInt16(200), body^, sc^)
    except err:
        _ = err
        return Effect[MerResponse, MerError[CafeError], CafeEnv].fail_once[
            on_mer_cafe_mem
        ](mer_http_err(UInt16(500), "csrf_encode_failed"), c.memory())


def _start_csrf(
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
        ](mer_http_err(UInt16(400), "invalid_request"), c.memory())
    var hdrs = collect_identity_headers(scope, include_csrf=False)
    return (
        env.identity()
        .issue_antiforgery(id_c, hdrs^)
        .map_error_with_storage[Int, MerError[CafeError], id_err_to_mer](c, 0)
        .flat_map_once_with_storage[Int, MerResponse, _after_csrf_only](c, 0)
    )


def csrf_view(
    mut req: MerRequest[CafeEnv],
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    """Bound `@mpkgs/mer` view for `GET /identity/csrf`."""
    return run_with_env[Optional[AsgiScope], _start_csrf](req, req.scope())
