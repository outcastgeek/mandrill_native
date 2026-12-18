"""Opt-in `mer.includes.prometheus` module over `mpkgs/effect_server_web.PrometheusHost`.

Provides:
- `mer_prometheus()` / `MerPrometheusInclude`: compile-time `MerConfig` include enabling
  `MER_EXT_PROMETHEUS` (unlocking `MerWebSeg` and `PrometheusHost` in `MerEnv`).
- `prepare_mer_prometheus`, `prepare_mer_prometheus_from_capacities`,
  `prepare_mer_prometheus_with_asgi_runtime` (zero duplicate Tokio thread pools),
  and `shutdown_mer_prometheus` for isolated loopback `/metrics` hosting.
"""

from effect import MemoryError, PreparedMemory
from asgi import AsgiTokioRuntime
from effect_sql import SharedTokioRuntime
from effect_server_web import (
    PrometheusHost,
    PrometheusHostConfig,
    WebCapacities,
    WebError,
    WebRuntimeHandle,
)
from ..config import ActionEmpty, MER_EXT_PROMETHEUS
from ..configurator import Configurator


# ---------------------------------------------------------------------------
# 1. Compile-Time `Configurator` Include
# ---------------------------------------------------------------------------

comptime MerPrometheusInclude = Configurator[ActionEmpty, MER_EXT_PROMETHEUS]


def mer_prometheus() -> MerPrometheusInclude:
    """Return the opt-in `Configurator` include enabling `MER_EXT_PROMETHEUS`."""
    return MerPrometheusInclude()


# ---------------------------------------------------------------------------
# 2. Runtime Prepare & Shutdown Helpers (Isolated Loopback `/metrics` Host)
# ---------------------------------------------------------------------------


def prepare_mer_prometheus(
    web_rt: WebRuntimeHandle,
    shared_tokio: SharedTokioRuntime,
    control_mem: PreparedMemory,
    config: PrometheusHostConfig,
) raises WebError -> PrometheusHost:
    """Start an isolated loopback `PrometheusHost` inside `web_rt`'s `Region[MerWebSeg]`.
    """
    return PrometheusHost.start(web_rt, shared_tokio, control_mem, config)


def prepare_mer_prometheus_from_capacities(
    web_rt: WebRuntimeHandle,
    shared_tokio: SharedTokioRuntime,
    control_mem: PreparedMemory,
    var bind_addr: String,
    var scrape_path: String,
    capacities: WebCapacities,
) raises WebError -> PrometheusHost:
    """Start an isolated loopback `PrometheusHost` projecting consumer `WebCapacities` directly.
    """
    var cfg = PrometheusHostConfig.from_capacities(
        bind_addr^, scrape_path^, capacities
    )
    return PrometheusHost.start(web_rt, shared_tokio, control_mem, cfg)


def prepare_mer_prometheus_with_asgi_runtime(
    web_rt: WebRuntimeHandle,
    asgi_rt: AsgiTokioRuntime,
    control_mem: PreparedMemory,
    config: PrometheusHostConfig,
) raises WebError -> Tuple[SharedTokioRuntime, PrometheusHost]:
    """Start `PrometheusHost` sharing `asgi_rt`'s Tokio pool (zero duplicate Tokio thread pools).
    """
    var shared_tokio: SharedTokioRuntime
    try:
        shared_tokio = SharedTokioRuntime.from_owned_raw(
            asgi_rt.shared_tokio_handle(), control_mem
        )
    except sql_err:
        if sql_err.is_memory():
            var mcode = (
                sql_err.memory_code if sql_err.memory_code
                != 0 else MemoryError.BudgetExceeded
            )
            raise WebError.memory_code_error(
                mcode,
                String("failed to attach shared Tokio runtime for Prometheus"),
            )
        raise WebError.prometheus_failed(
            String("failed to attach shared Tokio runtime for Prometheus")
        )
    var host = PrometheusHost.start(web_rt, shared_tokio, control_mem, config)
    return (shared_tokio^, host^)


def shutdown_mer_prometheus(var host: PrometheusHost):
    """Gracefully drain, stop, and release the isolated loopback `PrometheusHost`.
    """
    host.stop()
    _ = host^
