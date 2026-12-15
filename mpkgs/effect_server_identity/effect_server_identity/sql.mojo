"""Shared `SqlKernel` integration with `mpkgs/effect_sql` (`SqlxIdentityStore::from_kernel`).

Allows consumer programs to:
1. Compose untouched `SqlxIdentityStore::migration_step()` with their own business tables in
   ONE `_sqlx_migrations` `SqlMigrator` (`identity_migration_step()`).
2. Construct `IdentityHandle[Caps, Policies]` directly from `effect_sql.SqlClient.kernel_raw_handle()`
   with zero duplicate SQL pools and zero FFI round-trips (`open_sqlx_identity_from_client(...)`).
"""

from effect import PreparedMemory, RegionAllocator
from effect_sql import MigrationStep, SharedTokioRuntime, SqlClient
from .config import (
    IdentityCapacity,
    IdentitySegmentBudget,
    IdentityServiceConfig,
)
from .errors import IdentityError
from .ffi import (
    CIdentitySlice,
    IDENTITY_OK,
    ffi_identity_sqlx_migration_info,
)
from .handle import IdentityHandle


def identity_migration_step() raises IdentityError -> MigrationStep:
    """Return untouched `SqlxIdentityStore::migration_step()` as an `effect_sql.MigrationStep`.
    """
    var version = Int64(0)
    var name_sl = CIdentitySlice.empty()
    var sql_sl = CIdentitySlice.empty()
    var st = ffi_identity_sqlx_migration_info(version, name_sl, sql_sl)
    if st != IDENTITY_OK:
        raise IdentityError.from_status(st)
    return MigrationStep(version, name_sl.to_string(), sql_sl.to_string())


def open_sqlx_identity_from_client[
    Caps: UInt32, Policies: UInt32
](
    sql_client: SqlClient,
    identity_segment_allocator: RegionAllocator,
    control_memory: PreparedMemory,
    tokio_runtime: SharedTokioRuntime,
    capacities: IdentityCapacity,
    budget: IdentitySegmentBudget,
    config: IdentityServiceConfig,
) raises IdentityError -> IdentityHandle[Caps, Policies]:
    """Open `IdentityHandle[Caps, Policies]` over `SqlxIdentityStore::from_kernel` sharing `sql_client`'s `SqlKernel`.
    """
    return IdentityHandle[Caps, Policies].open_from_sql_kernel_ptr(
        identity_segment_allocator,
        control_memory,
        tokio_runtime,
        sql_client.kernel_raw_handle(),
        capacities,
        budget,
        config,
    )
