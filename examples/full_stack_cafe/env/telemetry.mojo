"""OTel metric registration and explicit runtime policies for `MerServer.with_*` builders."""

from effect import LogLevel
from effect.persistence import PositiveRate, RateLimitPeriod, RateLimitPolicy
from effect_otel import OtelError
from effect_server_web import (
    DashboardPolicy,
    FiniteOutputPolicy,
    PROBE_ROLE_LIVENESS,
    PreparedAvailability,
    ProbeDeadlines,
)
from ..budget import (
    CAFE_OUTPUT_CACHE_POLICY,
    METRIC_MENU_RENDERS,
    METRIC_ORDER_TRANSITIONS,
    METRIC_PICKUP_COLLECTED,
    METRIC_REQUEST_LATENCY,
)
from .state import CafeEnv


def register_cafe_otel_metrics_on_env(ref env: CafeEnv) raises OtelError:
    """Register compile-time validated Cafe OTel metrics on `env` and emit the startup OTel log.
    """
    ref recorder = env.metric_recorder()
    recorder.register_static(METRIC_MENU_RENDERS())
    recorder.register_static(METRIC_PICKUP_COLLECTED())
    recorder.register_static(METRIC_ORDER_TRANSITIONS())
    recorder.register_static(METRIC_REQUEST_LATENCY())
    var mode_label = String(
        "console"
    ) if env.app_state().stats.otel_console else String("export")
    env.otel().emit_log(
        LogLevel.info,
        String("cafe.otel.enabled mode=")
        + mode_label
        + " service=full-stack-cafe",
    )


def build_cafe_availability() raises -> PreparedAvailability:
    """Create `PreparedAvailability` with shallow process liveness (`request-loop`).

    Readiness (`orders-database`) is executed LIVE per request via non-blocking
    `sql_readiness_async_effect` + `LiveProbe` on `/ready`, `/readyz`, `/health`, `/healthz`,
    never frozen as a startup boolean.
    """
    var avail = PreparedAvailability(
        String("full-stack-cafe"), ProbeDeadlines.create(100, 250), 4096
    )
    avail.register_probe(
        String("request-loop"), PROBE_ROLE_LIVENESS, True, True, 2
    )
    return avail^


def build_cafe_output_cache_policy() raises -> FiniteOutputPolicy:
    """Build `FiniteOutputPolicy` varying by `accept-language` for `MerServer.with_output_cache(...)`.
    """
    var vary = List[String]()
    vary.append(String("accept-language"))
    return FiniteOutputPolicy.from_static(
        CAFE_OUTPUT_CACHE_POLICY(),
        String("cafe-menu-pages"),
        512,
        vary^,
        vary_query=False,
    )


def build_cafe_rate_limit_policy() raises -> RateLimitPolicy:
    """Build bounded fixed-window `RateLimitPolicy` (60 requests / 60s) for `MerServer.with_rate_limit(...)`.
    """
    return RateLimitPolicy.fixed_window(
        PositiveRate(UInt64(60)),
        RateLimitPeriod.from_millis(PositiveRate(UInt64(60_000))),
    )


def build_cafe_dashboard_policy() raises -> DashboardPolicy:
    """Build explicit `DashboardPolicy` for `MerServer.with_dashboard_policy(...)`.
    """
    return DashboardPolicy(
        String("/dashboard"),
        String("/dashboard/stream"),
        65536,
        8192,
        16,
        4,
    )
