"""Pure checked SQL memory demand calculator delegating to untouched `crates/effect_sql`."""

from effect.core.capture import UnsafeAuditedCapture
from .config import SqlCapacities, SqlSegmentBudget
from .errors import SqlError
from .ffi import CSqlCapacities, CSqlDemand, SQL_OK, ffi_sql_query_demand


@fieldwise_init
struct SqlDemand(Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture):
    """Exact minimum physical byte floors across all 7 disjoint SQL partitions.

    Queried directly from untouched `PreparedSqlSessionCapacity::demand()`,
    `PreparedSqlRowLanes::demand()`, `PreparedTursoRowsCapacity::demand()`,
    `PreparedSqlStatementCapacity::demand()`, `PreparedSqlBatchCapacity::demand()`,
    `PreparedSqlRowsCapacity::demand()`, `PreparedCleanupPool`, `PreparedPanicPool`,
    and `plan_layout_in_mojo`.
    """

    var min_total_bytes: Int
    var required_alignment: Int
    var min_meta_bytes: Int
    var min_sessions_bytes: Int
    var min_row_lanes_bytes: Int
    var min_statements_bytes: Int
    var min_batches_bytes: Int
    var min_rows_bytes: Int
    var min_cleanup_bytes: Int

    @staticmethod
    def audit_capture():
        pass

    def validate_budget(self, budget: SqlSegmentBudget) -> Optional[SqlError]:
        if (
            budget.alignment <= 0
            or budget.alignment < self.required_alignment
            or (budget.alignment & (budget.alignment - 1) != 0)
        ):
            return SqlError.config()
        if (
            budget.total_segment_bytes < self.min_total_bytes
            or budget.meta_bytes < self.min_meta_bytes
            or budget.sessions_bytes < self.min_sessions_bytes
            or budget.row_lanes_bytes < self.min_row_lanes_bytes
            or budget.statements_bytes < self.min_statements_bytes
            or budget.batches_bytes < self.min_batches_bytes
            or budget.rows_bytes < self.min_rows_bytes
            or budget.cleanup_bytes < self.min_cleanup_bytes
        ):
            return SqlError.from_status(SqlError.MemoryBudget)
        if budget.sub_partition_sum() > budget.total_segment_bytes:
            return SqlError.from_status(SqlError.MemoryBudget)
        return None


def query_sql_demand(capacities: SqlCapacities) raises SqlError -> SqlDemand:
    """Query exact lower-bound 7-partition SQL byte floors with zero allocations.
    """
    capacities.validate()
    var raw = CSqlDemand.zeroed()
    var status = ffi_sql_query_demand(
        CSqlCapacities.from_config(capacities), raw
    )
    if status != SQL_OK:
        raise SqlError.from_status(status)
    return SqlDemand(
        Int(raw.min_total_bytes),
        Int(raw.required_alignment),
        Int(raw.min_meta_bytes),
        Int(raw.min_sessions_bytes),
        Int(raw.min_row_lanes_bytes),
        Int(raw.min_statements_bytes),
        Int(raw.min_batches_bytes),
        Int(raw.min_rows_bytes),
        Int(raw.min_cleanup_bytes),
    )
