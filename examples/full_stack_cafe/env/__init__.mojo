"""Full-Stack Cafe `MerEnv[..., AppState=CafeState]` environment, telemetry, localization, and identity helpers."""

from .identity import (
    CAFE_KEYRING_XML,
    CAFE_SEED_OPERATOR_PASS,
    CAFE_SEED_OPERATOR_USER,
    CAFE_TRUSTED_ORIGIN,
    build_cafe_admin_policies,
    build_cafe_bootstrap_plan,
    build_cafe_identity_config,
    build_cafe_trusted_origins,
    seed_cafe_identity_effect,
    seed_cafe_identity_in_env,
)
from .localization import build_cafe_locale_catalog_inputs
from .state import CafeEnv, CafeServices, CafeState, init_cafe_state
from .stats import CafeStats, CafeStatsSnapshot
from .telemetry import (
    build_cafe_availability,
    build_cafe_dashboard_policy,
    build_cafe_output_cache_policy,
    build_cafe_rate_limit_policy,
    register_cafe_otel_metrics_on_env,
)
