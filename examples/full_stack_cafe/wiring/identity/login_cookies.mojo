"""Post-password login chain delegating session + antiforgery cookie issuance to Pyramid `remember`."""

from effect import Effect, EffectConstruction
from effect_server_identity import CompletedLogin, LoginResult
from mer import (
    MerAuthHeaders,
    MerError,
    MerResponse,
    env_effect_construction,
    env_fail,
    env_succeed,
    remember,
    render_writable_json,
)
from ...env import CafeEnv
from ...schemas import CAFE_JSON_MAX_BYTES, LoginResponse
from ..errors import CafeError, mer_http_err, on_mer_cafe_mem
from ..security import CafeSecurityCfg


def _login_after_remember(
    var username: String, var hdrs: MerAuthHeaders, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    env.app_state().stats.inc_auth_logins()
    var csrf_tok = hdrs.csrf_token.or_else(String(""))
    try:
        var resp = render_writable_json[LoginResponse, CafeError](
            LoginResponse(True, username^, csrf_tok^),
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


def login_after_password(
    var username: String, var login_res: LoginResult, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    """Consume linear `CompletedLogin` through Pyramid `remember[CafeSecurityCfg, ...]`."""
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    try:
        c = env_effect_construction[CafeError, CafeEnv](env)
    except err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )
    if not login_res.is_completed():
        return env_fail[MerResponse, CafeError, CafeEnv](
            env, mer_http_err(UInt16(401), "invalid_credentials")
        )
    return remember[CafeSecurityCfg, CafeError, CafeEnv, CompletedLogin](
        env, login_res.take_completed()
    ).flat_map_once_with_storage[String, MerResponse, _login_after_remember](
        c, username^
    )
