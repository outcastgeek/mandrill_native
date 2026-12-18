"""Opt-in `mer.includes.rate_limit` module over `mpkgs/effect_server_web.RateLimiter`.

Provides:
- `mer_rate_limit()` / `MerRateLimitInclude`: compile-time `MerConfig` include enabling
  `MER_EXT_RATE_LIMIT` (unlocking `MerCacheSeg` and `RateLimiter` in `MerEnv`).
- `prepare_mer_rate_limiter`, `prepare_mer_token_bucket_rate_limiter`,
  `prepare_mer_rate_limiter_with_policy`, `enforce_mer_rate_limit`, and
  `mer_rate_limit_denied_error` delegating 100% to `effect_server_web.RateLimiter`
  backed by `effect.persistence.MemoryRateLimitStore`.
"""

from std.collections.string import StringSpan
from effect import (
    Effect,
    EffectConstruction,
    HasClock,
    HasMemory,
    MemoryError,
    PreparedMemory,
)
from effect.persistence import RateLimitPolicy
from effect_server_web import (
    RateLimitDecision,
    RateLimiter,
    WebError,
    enforce_rate,
)
from ..config import ActionEmpty, MER_EXT_RATE_LIMIT
from ..configurator import Configurator
from ..http import HttpError

# Authoritative SI unit conversion: 1000 milliseconds per second.
comptime _MS_PER_SECOND: Int = 1000


# ---------------------------------------------------------------------------
# 1. Compile-Time `Configurator` Include
# ---------------------------------------------------------------------------

comptime MerRateLimitInclude = Configurator[ActionEmpty, MER_EXT_RATE_LIMIT]


def mer_rate_limit() -> MerRateLimitInclude:
    """Return the opt-in `Configurator` include enabling `MER_EXT_RATE_LIMIT`."""
    return MerRateLimitInclude()


# ---------------------------------------------------------------------------
# 2. Runtime Prepare, Effect Enforcement & HTTP 429 Mapping Helpers
# ---------------------------------------------------------------------------


def prepare_mer_rate_limiter(
    memory: PreparedMemory,
    max_buckets: Int,
    capacity: Int,
    window_ms: Int64,
    namespace: StringSpan,
) raises WebError -> RateLimiter:
    """Prepare a bounded fixed-window `RateLimiter` inside consumer `memory` (zero defaults).
    """
    return RateLimiter.create(
        memory, max_buckets, capacity, window_ms, namespace
    )


def prepare_mer_token_bucket_rate_limiter(
    memory: PreparedMemory,
    max_buckets: Int,
    capacity: Int,
    refill_tokens: Int,
    period_ms: Int64,
    namespace: StringSpan,
) raises WebError -> RateLimiter:
    """Prepare a bounded token-bucket `RateLimiter` inside consumer `memory` (zero defaults).
    """
    return RateLimiter.create_token_bucket(
        memory, max_buckets, capacity, refill_tokens, period_ms, namespace
    )


def prepare_mer_rate_limiter_with_policy(
    memory: PreparedMemory,
    max_buckets: Int,
    policy: RateLimitPolicy,
    namespace: StringSpan,
) raises WebError -> RateLimiter:
    """Prepare a `RateLimiter` with any explicit `effect.persistence.RateLimitPolicy`.
    """
    return RateLimiter.create_with_policy(
        memory, max_buckets, policy, namespace
    )


def enforce_mer_rate_limit[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasClock & HasMemory & Deinitable,
    on_denied: def(RateLimitDecision) thin -> E,
    on_web_error: def(var WebError) thin -> E,
    on_memory: def(MemoryError) thin -> E,
](
    construction: EffectConstruction[E, R],
    limiter: RateLimiter,
    var partition_key: String,
    cost: Int,
    var allowed: Effect[A, E, R],
) raises MemoryError -> Effect[A, E, R]:
    """Gate `allowed` through `limiter` using `env.clock()` from `R` via `effect_server_web.enforce_rate`.
    """
    return enforce_rate[A, E, R, on_denied, on_web_error, on_memory](
        construction, limiter, partition_key^, cost, allowed^
    )


def mer_rate_limit_denied_error(decision: RateLimitDecision) -> HttpError:
    """Convert a denied `RateLimitDecision` into an HTTP 429 `HttpError` with `Retry-After`.
    """
    var retry_secs: Optional[Int] = None
    if decision.retry_after_ms > 0:
        retry_secs = (
            decision.retry_after_ms + (_MS_PER_SECOND - 1)
        ) // _MS_PER_SECOND
    return HttpError.too_many_requests(
        detail=String("Rate limit exceeded"),
        retry_after_secs=retry_secs,
    )
