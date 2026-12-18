"""Opt-in `mer.includes.identity` module over `mpkgs/effect_server_identity`.

Provides:
- `mer_identity[Caps, Policies]()` (`MER_EXT_IDENTITY`)
- `mer_identity_sql[Caps, Policies]()` (`MER_EXT_IDENTITY | MER_EXT_IDENTITY_SQL`, requiring `mer_sql`)
- `mer_identity_endpoints[Caps, Policies]()` (`MER_EXT_IDENTITY | MER_EXT_IDENTITY_ENDPOINTS`)
- `validate_mer_identity_budget`, `prepare_mer_identity`, `prepare_mer_identity_sql`,
  `mer_identity_migration_step`, `install_mer_identity_hook`, `query_mer_identity_endpoint_demand`,
  `install_mer_identity_endpoints` (delegating to Phase 0B `install_identity_endpoints`),
  `verify_mer_identity_zero_active_grants`, and `shutdown_mer_identity`.
"""

from effect import PreparedMemory, RegionAllocator
from asgi import AsgiExtensions
from effect_sql import MigrationStep, SharedTokioRuntime, SqlClient
from effect_server_identity import (
    CAP_ALL,
    IdentityAsgiHook,
    IdentityCapacity,
    IdentityDemand,
    IdentityEndpointBudget,
    IdentityEndpointConfig,
    IdentityEndpointDemand,
    IdentityEndpointsMount,
    IdentityError,
    IdentityHandle,
    IdentitySegmentBudget,
    IdentityServiceConfig,
    POL_ALL,
    identity_migration_step,
    install_identity_endpoints,
    install_identity_hook,
    open_sqlx_identity_from_client,
    query_identity_endpoint_demand,
)
from ..config import (
    ActionEmpty,
    MER_EXT_IDENTITY,
    MER_EXT_IDENTITY_ENDPOINTS,
    MER_EXT_IDENTITY_SQL,
    MerBudgetError,
    MerSegmentPlan,
    validate_identity_demand,
)
from ..configurator import Configurator


# ---------------------------------------------------------------------------
# 1. Compile-Time `Configurator` Includes
# ---------------------------------------------------------------------------

comptime MerIdentityInclude[
    Caps: UInt32 = CAP_ALL, Policies: UInt32 = POL_ALL
] = Configurator[ActionEmpty, MER_EXT_IDENTITY, Caps, Policies]

comptime MerIdentitySqlInclude[
    Caps: UInt32 = CAP_ALL, Policies: UInt32 = POL_ALL
] = Configurator[
    ActionEmpty, MER_EXT_IDENTITY | MER_EXT_IDENTITY_SQL, Caps, Policies
]

comptime MerIdentityEndpointsInclude[
    Caps: UInt32 = CAP_ALL, Policies: UInt32 = POL_ALL
] = Configurator[
    ActionEmpty, MER_EXT_IDENTITY | MER_EXT_IDENTITY_ENDPOINTS, Caps, Policies
]


def mer_identity[
    Caps: UInt32 = CAP_ALL, Policies: UInt32 = POL_ALL
]() -> MerIdentityInclude[Caps, Policies]:
    """Return the opt-in `Configurator` include enabling `MER_EXT_IDENTITY`."""
    return MerIdentityInclude[Caps, Policies]()


def mer_identity_sql[
    Caps: UInt32 = CAP_ALL, Policies: UInt32 = POL_ALL
]() -> MerIdentitySqlInclude[Caps, Policies]:
    """Return the opt-in `Configurator` include enabling `MER_EXT_IDENTITY | MER_EXT_IDENTITY_SQL`.

    Requires `mer_sql()` to also be included; otherwise `.commit()` fails at compile time.
    """
    return MerIdentitySqlInclude[Caps, Policies]()


def mer_identity_endpoints[
    Caps: UInt32 = CAP_ALL, Policies: UInt32 = POL_ALL
]() -> MerIdentityEndpointsInclude[Caps, Policies]:
    """Return the opt-in `Configurator` include enabling `MER_EXT_IDENTITY | MER_EXT_IDENTITY_ENDPOINTS`.
    """
    return MerIdentityEndpointsInclude[Caps, Policies]()


# ---------------------------------------------------------------------------
# 2. Runtime Budget Validation, Prepare, Hook & D19 Endpoint Mounting Helpers
# ---------------------------------------------------------------------------


def validate_mer_identity_budget(
    plan: MerSegmentPlan,
    capacities: IdentityCapacity,
) raises MerBudgetError -> IdentityDemand:
    """Validate `plan`'s `MerIdentitySeg` bytes & alignment against `query_identity_demand`.
    """
    return validate_identity_demand(plan, capacities)


def prepare_mer_identity[
    Caps: UInt32 = CAP_ALL, Policies: UInt32 = POL_ALL
](
    identity_alloc: RegionAllocator,
    control_mem: PreparedMemory,
    shared_tokio: SharedTokioRuntime,
    capacities: IdentityCapacity,
    budget: IdentitySegmentBudget,
    config: IdentityServiceConfig,
) raises IdentityError -> IdentityHandle[Caps, Policies]:
    """Open an in-memory `IdentityHandle[Caps, Policies]` strictly inside `identity_alloc`.
    """
    return IdentityHandle[Caps, Policies].open_memory(
        identity_alloc,
        control_mem,
        shared_tokio,
        capacities,
        budget,
        config,
    )


def prepare_mer_identity_sql[
    Caps: UInt32 = CAP_ALL, Policies: UInt32 = POL_ALL
](
    sql_client: SqlClient,
    identity_alloc: RegionAllocator,
    control_mem: PreparedMemory,
    shared_tokio: SharedTokioRuntime,
    capacities: IdentityCapacity,
    budget: IdentitySegmentBudget,
    config: IdentityServiceConfig,
) raises IdentityError -> IdentityHandle[Caps, Policies]:
    """Open `IdentityHandle[Caps, Policies]` sharing `sql_client`'s `SqlKernel` (0 duplicate pools).
    """
    return open_sqlx_identity_from_client[Caps, Policies](
        sql_client,
        identity_alloc,
        control_mem,
        shared_tokio,
        capacities,
        budget,
        config,
    )


def mer_identity_migration_step() raises IdentityError -> MigrationStep:
    """Return untouched `SqlxIdentityStore::migration_step()` for unified `SqlMigrator` catalogs.
    """
    return identity_migration_step()


def install_mer_identity_hook[
    Caps: UInt32, Policies: UInt32
](
    identity: IdentityHandle[Caps, Policies],
    extensions: AsgiExtensions,
    hook: IdentityAsgiHook,
) raises IdentityError:
    """Install Layer-1 `IdentityAsgiHook` (`RoleClaimAuthorizationPolicy` + `EXT_IDENTITY_GRANT`).
    """
    install_identity_hook(identity, extensions, hook)


def query_mer_identity_endpoint_demand(
    config: IdentityEndpointConfig,
) raises IdentityError -> IdentityEndpointDemand:
    """Query exact Phase 0B D19 `IdentityEndpoints` regional memory & frame demand.
    """
    return query_identity_endpoint_demand(config)


def install_mer_identity_endpoints[
    Caps: UInt32, Policies: UInt32
](
    identity: IdentityHandle[Caps, Policies],
    segment_allocator: RegionAllocator,
    control_memory: PreparedMemory,
    extensions: AsgiExtensions,
    config: IdentityEndpointConfig,
    budget: IdentityEndpointBudget,
) raises IdentityError -> IdentityEndpointsMount:
    """Mount Phase 0B D19 `IdentityEndpoints` groups onto `AsgiExtensions`, returning RAII mount.
    """
    return install_identity_endpoints(
        identity,
        segment_allocator,
        control_memory,
        extensions,
        config,
        budget,
    )


def verify_mer_identity_zero_active_grants[
    Caps: UInt32, Policies: UInt32
](identity: IdentityHandle[Caps, Policies]) raises IdentityError:
    """Verify zero leaked active grants before dropping `IdentityHandle` during shutdown.
    """
    if identity.active_grant_count() != 0:
        raise IdentityError.from_status(IdentityError.MemoryBusy)


def shutdown_mer_identity[
    Caps: UInt32, Policies: UInt32
](var identity: IdentityHandle[Caps, Policies]) raises IdentityError:
    """Assert 0 leaked active grants and deterministically drop `IdentityHandle`.
    """
    verify_mer_identity_zero_active_grants(identity)
    _ = identity^
