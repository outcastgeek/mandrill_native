"""`MerRequest[CafeEnv]` environment-bridge (`run_with_env`), bounded body reader, and rate limiter."""

from effect import Effect, EffectConstruction
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from effect.encoding.owned import EncodingBytes
from effect_server_web import enforce_rate
from mer import MerError, MerRequest, MerResponse
from ...budget import CAFE_MAX_REQUEST_BODY_BYTES
from ...env import CafeEnv
from ..errors import (
    CafeError,
    on_mer_cafe_mem,
    on_mer_rate_denied,
    web_err_to_mer,
)


def _invoke_with_env[
    Cap: Movable & Deinitable,
    F: def(var Cap, mut CafeEnv) thin -> Effect[
        MerResponse, MerError[CafeError], CafeEnv
    ],
](var cap: Cap, var ignored: NoneType, mut env: CafeEnv) -> Effect[
    MerResponse, MerError[CafeError], CafeEnv
]:
    _ = ignored
    return F(cap^, env)


def run_with_env[
    Cap: Movable & Deinitable,
    F: def(var Cap, mut CafeEnv) thin -> Effect[
        MerResponse, MerError[CafeError], CafeEnv
    ],
](req: MerRequest[CafeEnv], var cap: Cap) -> Effect[
    MerResponse, MerError[CafeError], CafeEnv
]:
    """Lift a `MerRequest[CafeEnv]` into an effectful step receiving `(cap^, mut env)`.
    """
    require_owned_capture[Cap]()
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    try:
        c = req.effect_construction[CafeError]()
    except mem_err:
        _ = cap^
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            mem_err^, on_mer_cafe_mem
        )
    return req.succeed[NoneType, CafeError](
        NoneType()
    ).flat_map_once_with_storage[Cap, MerResponse, _invoke_with_env[Cap, F]](
        c, cap^
    )


def read_cafe_body(
    req: MerRequest[CafeEnv],
    max_bytes: Int = CAFE_MAX_REQUEST_BODY_BYTES,
) -> Effect[EncodingBytes, MerError[CafeError], CafeEnv]:
    """Read HTTP request body bytes bounded by `max_bytes` via `MerRequest.read_body_bounded`.
    """
    return req.read_body_bounded[CafeError](max_bytes)


struct _RateLimitCap(Movable, UnsafeAuditedCapture):
    var key: String
    var inner: Effect[MerResponse, MerError[CafeError], CafeEnv]

    @staticmethod
    def audit_capture():
        pass

    def __init__(
        out self,
        var key: String,
        var inner: Effect[MerResponse, MerError[CafeError], CafeEnv],
    ):
        self.key = key^
        self.inner = inner^

    def into_parts(
        deinit self,
    ) -> Tuple[String, Effect[MerResponse, MerError[CafeError], CafeEnv]]:
        return (self.key^, self.inner^)


def _apply_rate_limit(
    var cap: _RateLimitCap, mut env: CafeEnv
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    var key, inner = cap^.into_parts()
    var c: EffectConstruction[MerError[CafeError], CafeEnv]
    try:
        c = EffectConstruction[MerError[CafeError], CafeEnv](
            env.memory().try_clone(), on_mer_cafe_mem
        )
    except mem_err:
        _ = inner^
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            mem_err^, on_mer_cafe_mem
        )
    try:
        return enforce_rate[
            MerResponse,
            MerError[CafeError],
            CafeEnv,
            on_mer_rate_denied,
            web_err_to_mer,
            on_mer_cafe_mem,
        ](c, env.rate_limiter(), key^, 1, inner^)
    except mem_err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            mem_err^, on_mer_cafe_mem
        )


def enforce_cafe_rate_limit(
    req: MerRequest[CafeEnv],
    var key: String,
    var inner: Effect[MerResponse, MerError[CafeError], CafeEnv],
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    """Gate `inner` through `env.rate_limiter()` for `key` (cost 1)."""
    return run_with_env[_RateLimitCap, _apply_rate_limit](
        req, _RateLimitCap(key^, inner^)
    )
