"""Opt-in `mer.includes.output_cache` module over `mpkgs/effect_server_web.OutputCache`.

Provides:
- `mer_output_cache()` / `MerOutputCacheInclude`: compile-time `MerConfig` include enabling
  `MER_EXT_OUTPUT_CACHE` (unlocking `MerCacheSeg` and `OutputCache` in `MerEnv`).
- `prepare_mer_output_cache`, `prepare_mer_output_cache_static`, and
  `lookup_mer_output_cache_fast_sync` delegating 100% to `effect_server_web.OutputCache`
  (zero hidden capacities, zero spinlocks, zero credential caching).
"""

from effect import PreparedMemory, RegionAllocator
from asgi import ASGI_PROTOCOL_HTTP1_AND_HTTP2, AsgiScope, CAsgiQuickReply
from effect_server_web import (
    FiniteOutputPolicy,
    OutputCache,
    OutputPartition,
    StaticFiniteOutputPolicy,
    WebError,
)
from ..config import ActionEmpty, MER_EXT_OUTPUT_CACHE
from ..configurator import Configurator


# ---------------------------------------------------------------------------
# 1. Compile-Time `Configurator` Include
# ---------------------------------------------------------------------------

comptime MerOutputCacheInclude = Configurator[ActionEmpty, MER_EXT_OUTPUT_CACHE]


def mer_output_cache() -> MerOutputCacheInclude:
    """Return the opt-in `Configurator` include enabling `MER_EXT_OUTPUT_CACHE`."""
    return MerOutputCacheInclude()


# ---------------------------------------------------------------------------
# 2. Runtime Prepare & Tier-1 FastSync Lookup Helpers
# ---------------------------------------------------------------------------


def prepare_mer_output_cache(
    control_mem: PreparedMemory,
    cache_alloc: RegionAllocator,
    var policy: FiniteOutputPolicy,
    retained_versions: Int,
    write_waiters: Int,
) raises WebError -> OutputCache:
    """Prepare a pure-Mojo regional `OutputCache` strictly inside `control_mem` & `cache_alloc`.
    """
    return OutputCache.create(
        control_mem,
        cache_alloc,
        policy^,
        retained_versions,
        write_waiters,
    )


def prepare_mer_output_cache_static[
    MaxEntryBytes: Int, MaxEntries: Int, TtlSeconds: Int
](
    control_mem: PreparedMemory,
    cache_alloc: RegionAllocator,
    static_policy: StaticFiniteOutputPolicy[
        MaxEntryBytes, MaxEntries, TtlSeconds
    ],
    var name: String,
    max_key_bytes: Int,
    retained_versions: Int,
    write_waiters: Int,
    var vary_headers: List[String] = List[String](),
    vary_query: Bool = False,
) raises WebError -> OutputCache:
    """Prepare a regional `OutputCache` from a compile-time checked `StaticFiniteOutputPolicy`.
    """
    var policy = FiniteOutputPolicy.from_static(
        static_policy,
        name^,
        max_key_bytes,
        vary_headers^,
        vary_query=vary_query,
    )
    return OutputCache.create(
        control_mem,
        cache_alloc,
        policy^,
        retained_versions,
        write_waiters,
    )


def lookup_mer_output_cache_fast_sync[
    content_type: StaticString = "text/html; charset=utf-8",
    protocols: UInt8 = ASGI_PROTOCOL_HTTP1_AND_HTTP2,
](
    cache: OutputCache,
    scope: AsgiScope,
    mut reply: CAsgiQuickReply,
    partition: OutputPartition,
    payload_alloc: RegionAllocator,
    gate_allowed: Bool,
    authenticated: Bool,
    now_ms: Int64,
) raises WebError -> Optional[Int32]:
    """Tier-1 zero-spinlock `fast_sync` output-cache lookup delegating to `OutputCache.lookup_fast_sync`.
    """
    return cache.lookup_fast_sync[content_type, protocols](
        scope,
        reply,
        partition,
        payload_alloc,
        gate_allowed,
        authenticated,
        now_ms,
    )
