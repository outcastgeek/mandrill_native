"""Session sign-out view (`POST /identity/logout`) delegating cleanly to Pyramid `forget`."""

from effect import Effect, EffectConstruction
from mer import (
    MerAuthHeaders,
    MerError,
    MerResponse,
    env_effect_construction,
    env_fail,
    env_succeed,
    forget,
    render_writable_json,
)
from ...env import CafeEnv
from ...schemas import CAFE_JSON_MAX_BYTES, LogoutResponse
from ..errors import CafeError, mer_http_err, on_mer_cafe_mem
from ..security import CafeSecurityCfg


def _after_logout_forget(
    var cap: Int, var hdrs: MerAuthHeaders, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    _ = cap
    try:
        var resp = render_writable_json[LogoutResponse, CafeError](
            LogoutResponse(True),
            env.sql_control_memory(),
            env.asgi_payload_allocator(),
            CAFE_JSON_MAX_BYTES,
            status_code=UInt16(200),
        ).with_cache_control(String("no-store"))
        return env_succeed[MerResponse, CafeError, CafeEnv](
            env, hdrs.apply_to(resp^)
        )
    except mer_err:
        return env_fail[MerResponse, CafeError, CafeEnv](env, mer_err^)


def logout_view(
    mut env: CafeEnv,
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    """Bound `@mpkgs/mer` env-first view for `POST /identity/logout` via Pyramid `forget`."""
    if not env.mer_request().is_authenticated():
        return env_fail[MerResponse, CafeError, CafeEnv](
            env, mer_http_err(UInt16(401), "unauthorized")
        )
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    try:
        c = env_effect_construction[CafeError, CafeEnv](env)
    except err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    return forget[CafeSecurityCfg, CafeError, CafeEnv](
        env
    ).flat_map_once_with_storage[Int, MerResponse, _after_logout_forget](c, 0)
