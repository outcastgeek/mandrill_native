"""Opt-in "pay only for what you use" `mer.includes.*` capability add-ons.

Every module exposes:
1. A compile-time `Configurator` include factory usable directly with `Configurator().include["..."](...)`
   (enabling exact `MER_EXT_*` bits and conditional `MerEnv` traits while keeping disabled segments
   at 0 bytes).
2. Typed runtime budget-validation, preparation, hook-installation, Pyramid tween (`mer_retry`,
   `mer_tm`), CLI, and zero-leak shutdown helpers delegating 100% to the existing workspace
   Mojo Effect packages (`effect_sql`, `effect_server_identity`, `effect_otel`, `effect_tracing`,
   `effect_server_web`).
"""

from effect_server_identity import CAP_ALL, POL_ALL
from ..config import (
    ActionEmpty,
    MER_EXT_CACHE,
    MER_EXT_LOCALE,
    MER_EXT_MAX_TASKS,
)
from ..configurator import Configurator

from .availability import (
    MER_AVAILABILITY_METHOD_MASK,
    MerAvailabilityInclude,
    MerAvailabilityRoutesActions,
    MerAvailabilityRoutesInclude,
    handle_mer_availability_fast_sync,
    handle_mer_availability_live_probe_effect,
    handle_mer_availability_request,
    handle_mer_availability_with_maintenance,
    mer_availability,
    mer_availability_routes,
    mer_sql_readiness_live_probe,
    prepare_mer_availability,
    prepare_mer_availability_with_probes,
)
from .dashboard import (
    MER_DASHBOARD_PAGE_METHOD_MASK,
    MerDashboardInclude,
    MerDashboardRoutesActions,
    MerDashboardRoutesInclude,
    MerDashboardRuntime,
    mer_dashboard,
    mer_dashboard_routes,
    prepare_mer_dashboard,
    stream_mer_dashboard_live_sse,
    stream_mer_dashboard_telemetry_sse,
)
from .identity import (
    MerIdentityEndpointsInclude,
    MerIdentityInclude,
    MerIdentitySqlInclude,
    install_mer_identity_endpoints,
    install_mer_identity_hook,
    mer_identity,
    mer_identity_endpoints,
    mer_identity_migration_step,
    mer_identity_sql,
    prepare_mer_identity,
    prepare_mer_identity_sql,
    query_mer_identity_endpoint_demand,
    shutdown_mer_identity,
    validate_mer_identity_budget,
    verify_mer_identity_zero_active_grants,
)
from .otel import (
    MerOtelDrainReport,
    MerOtelInclude,
    MerOtelRuntime,
    drain_mer_otel_providers,
    install_mer_otel_hook,
    install_mer_otel_hook_from_backend,
    install_mer_otel_hook_str,
    mer_otel,
    prepare_mer_otel,
    prepare_mer_otel_providers,
    prepare_mer_otel_providers_str,
    shutdown_mer_otel,
    validate_mer_otel_budget,
    verify_mer_otel_drain_order,
)
from .output_cache import (
    MerOutputCacheInclude,
    lookup_mer_output_cache_fast_sync,
    mer_output_cache,
    prepare_mer_output_cache,
    prepare_mer_output_cache_static,
)
from .prometheus import (
    MerPrometheusInclude,
    mer_prometheus,
    prepare_mer_prometheus,
    prepare_mer_prometheus_from_capacities,
    prepare_mer_prometheus_with_asgi_runtime,
    shutdown_mer_prometheus,
)
from .rate_limit import (
    MerRateLimitInclude,
    enforce_mer_rate_limit,
    mer_rate_limit,
    mer_rate_limit_denied_error,
    prepare_mer_rate_limiter,
    prepare_mer_rate_limiter_with_policy,
    prepare_mer_token_bucket_rate_limiter,
)
from .sql import (
    MER_RETRY_TWEEN_NAME,
    MER_TM_TWEEN_NAME,
    MerCliArgs,
    MerCliCommand,
    MerRetryInclude,
    MerRetryPolicy,
    MerRetryTween,
    MerSqlInclude,
    MerSqlMigrationStatus,
    MerSqlRuntime,
    MerTmInclude,
    MerTmPolicy,
    MerTmTween,
    inspect_mer_sql_dirty_migration,
    mer_ensure_migrated_for_serve,
    mer_retry,
    mer_sql,
    mer_tm,
    parse_mer_cli_args,
    prepare_mer_sql,
    prepare_mer_sql_with_shared_tokio,
    run_mer_sql_migrate_down,
    run_mer_sql_migrate_recover,
    run_mer_sql_migrate_recover_decision,
    run_mer_sql_migrate_status,
    run_mer_sql_migrate_verify,
    run_mer_sql_migrations,
    shutdown_mer_sql,
    validate_mer_sql_budget,
)
from .tracing import (
    MerTracingInclude,
    mer_tracing,
    prepare_mer_tracing,
    prepare_mer_tracing_adapters,
    prepare_mer_tracing_with_dispatch,
    validate_mer_tracing_budget,
)
from .web_security import (
    MerWebSecurityInclude,
    install_mer_web_security_hook,
    mer_web_security,
    prepare_mer_web_runtime,
    validate_mer_csp_response_header_sizing,
    validate_mer_web_budget,
)


# ---------------------------------------------------------------------------
# Lightweight Core Extension Includes (`mer_max_tasks`, `mer_locale`, `mer_cache`)
# ---------------------------------------------------------------------------

comptime MerMaxTasksInclude[Width: Int = 4] = Configurator[
    ActionEmpty, MER_EXT_MAX_TASKS, CAP_ALL, POL_ALL, Width
]
comptime MerLocaleInclude = Configurator[ActionEmpty, MER_EXT_LOCALE]
comptime MerCacheInclude = Configurator[ActionEmpty, MER_EXT_CACHE]


def mer_max_tasks[Width: Int = 4]() -> MerMaxTasksInclude[Width]:
    """Return the opt-in `Configurator` include enabling `MER_EXT_MAX_TASKS` (`HasMAXTaskProvider`).
    """
    comptime assert Width > 0, "mer_max_tasks Width must be strictly positive"
    return MerMaxTasksInclude[Width]()


def mer_locale() -> MerLocaleInclude:
    """Return the opt-in `Configurator` include enabling `MER_EXT_LOCALE` (`CatalogRuntime`).
    """
    return MerLocaleInclude()


def mer_cache() -> MerCacheInclude:
    """Return the opt-in `Configurator` include enabling `MER_EXT_CACHE` (`MerCacheSeg`).
    """
    return MerCacheInclude()
