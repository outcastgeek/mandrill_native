"""Concrete C-ABI export verifying Effect-based Mojo `effect_sql` + Rust bridge linkage."""

from effect import CACHE_LINE_ALIGNMENT
from effect_sql import (
    SqlCapacities,
    assert_sql_c_abi_layouts,
    query_sql_demand,
)


@export("effect_sql_native_demand_smoke")
def native_sql_demand_smoke(max_connections: UInt32) abi("C") -> Int32:
    """Return 1 when C-ABI layout locks and Rust SQL demand query succeed, 0 on error.
    """
    assert_sql_c_abi_layouts()
    if max_connections == UInt32(0):
        return Int32(0)
    var cap = SqlCapacities(
        max_connections=max_connections,
        sessions=UInt32(4),
        frames_per_session=UInt32(4),
        row_lanes=UInt32(4),
        rows_per_lane=UInt32(16),
        max_columns_per_row=UInt32(8),
        bytes_per_row=UInt32(512),
        column_name_bytes=UInt32(64),
        column_type_bytes=UInt32(32),
        prepared_statements=UInt32(8),
        statement_sql_bytes=UInt32(1024),
        statement_bindings=UInt32(8),
        statement_binding_bytes=UInt32(256),
        prepared_batches=UInt32(4),
        statements_per_batch=UInt32(4),
        result_outputs=UInt32(4),
        rows_per_output=UInt32(16),
        cleanup_buffers=UInt32(4),
        cleanup_retained_entries=UInt32(4),
        panic_slots=UInt32(4),
        panic_bytes_per_message=UInt32(256),
        recipe_frames=UInt32(16),
    )
    try:
        var demand = query_sql_demand(cap)
        if (
            demand.min_total_bytes > 0
            and demand.required_alignment >= CACHE_LINE_ALIGNMENT
            and demand.min_meta_bytes > 0
            and demand.min_sessions_bytes > 0
            and demand.min_row_lanes_bytes > 0
            and demand.min_statements_bytes > 0
            and demand.min_batches_bytes > 0
            and demand.min_rows_bytes > 0
            and demand.min_cleanup_bytes > 0
        ):
            return Int32(1)
        return Int32(0)
    except:
        return Int32(0)
