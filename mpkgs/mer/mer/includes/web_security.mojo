"""Opt-in `mer.includes.web_security` module over `mpkgs/effect_server_web`.

Provides:
- `mer_web_security()` / `MerWebSecurityInclude`: compile-time `MerConfig` include enabling
  `MER_EXT_WEB_SECURITY` (unlocking `MerWebSeg` and `WebRuntimeHandle` in `MerEnv`).
- `validate_mer_web_budget`: validates `MerSegmentPlan` against exact `query_web_demand`.
- `prepare_mer_web_runtime`: prepares regional `WebRuntimeHandle` inside `Region[MerWebSeg]`.
- `validate_mer_csp_response_header_sizing`: validates endpoint byte pool sizing against exact
  `Csp::prepared_header_bytes` (zero silent clamps).
- `install_mer_web_security_hook`: validates CSP header sizing, ensures OTel fallback when enabled,
  and installs Phase 0C `install_web_hook_with_runtime` (Tower `ServeDir`/`Compression`/`CORS`/
  `BodyLimit`, `TrustedForwarding`, `ResponseNonce`, `MethodOverride`, `CSP`, `HSTS`, and regional
  `PreparedProviderAdmission`).
"""

from effect import PreparedMemory, RegionAllocator
from asgi import AsgiExtensions
from effect_server_web import (
    WEB_HEX_NONCE_BYTES,
    WebCapacities,
    WebDemand,
    WebError,
    WebRuntimeHandle,
    WebSecurityConfig,
    WebSegmentBudget,
    ensure_web_otel_backend,
    install_web_hook_with_runtime,
    validate_csp_response_header_sizing,
)
from ..config import (
    ActionEmpty,
    MER_EXT_WEB_SECURITY,
    MerBudgetError,
    MerSegmentPlan,
    validate_web_demand,
)
from ..configurator import Configurator


# ---------------------------------------------------------------------------
# 1. Compile-Time `Configurator` Include
# ---------------------------------------------------------------------------

comptime MerWebSecurityInclude = Configurator[ActionEmpty, MER_EXT_WEB_SECURITY]


def mer_web_security() -> MerWebSecurityInclude:
    """Return the opt-in `Configurator` include enabling `MER_EXT_WEB_SECURITY`."""
    return MerWebSecurityInclude()


# ---------------------------------------------------------------------------
# 2. Runtime Budget Validation, Prepare & Phase 0C Hook Installation Helpers
# ---------------------------------------------------------------------------


def validate_mer_web_budget(
    plan: MerSegmentPlan,
    capacities: WebCapacities,
) raises MerBudgetError -> WebDemand:
    """Validate `plan`'s `MerWebSeg` bytes & alignment against exact `query_web_demand`.
    """
    return validate_web_demand(plan, capacities)


def prepare_mer_web_runtime(
    web_alloc: RegionAllocator,
    control_mem: PreparedMemory,
    capacities: WebCapacities,
    budget: WebSegmentBudget,
) raises WebError -> WebRuntimeHandle:
    """Prepare consumer's 2-partition `WebRuntimeHandle` strictly inside `Region[MerWebSeg]`.
    """
    return WebRuntimeHandle.create(web_alloc, control_mem, capacities, budget)


def validate_mer_csp_response_header_sizing(
    config: WebSecurityConfig,
    response_header_buffers: Int,
    response_header_bytes: Int,
    nonce_bytes: Int = WEB_HEX_NONCE_BYTES,
) raises WebError -> Int:
    """Validate endpoint response-header byte pool sizing against exact `Csp::prepared_header_bytes`.
    """
    return validate_csp_response_header_sizing(
        config, response_header_buffers, response_header_bytes, nonce_bytes
    )


def install_mer_web_security_hook(
    runtime: WebRuntimeHandle,
    extensions: AsgiExtensions,
    config: WebSecurityConfig,
    response_header_buffers: Int = 0,
    response_header_bytes: Int = 0,
    nonce_bytes: Int = WEB_HEX_NONCE_BYTES,
    ensure_otel_fallback: Bool = True,
) raises WebError -> Int:
    """Validate CSP sizing and install Phase 0C `install_web_hook_with_runtime` onto `AsgiExtensions`.

    Returns exact required CSP response header bytes (or `0` when CSP is disabled).
    """
    var required_csp_bytes = validate_csp_response_header_sizing(
        config,
        response_header_buffers,
        response_header_bytes,
        nonce_bytes,
    )
    if ensure_otel_fallback:
        ensure_web_otel_backend(runtime, extensions)
    install_web_hook_with_runtime(runtime, extensions, config)
    return required_csp_bytes
