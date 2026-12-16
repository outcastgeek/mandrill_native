"""Pure checked SQL memory demand calculator delegating to untouched `crates/effect_sql`."""

from effect import CACHE_LINE_ALIGNMENT
from effect.core.capture import UnsafeAuditedCapture
from .config import SqlCapacities, SqlSegmentBudget
from .errors import SqlError
from .ffi import CSqlCapacities, CSqlDemand, SQL_OK, ffi_sql_query_demand


def _proportional_aligned_extra(
    surplus: Int,
    min_sub_bytes: Int,
    active_min_sum: Int,
    alignment: Int,
) -> Int:
    """Compute overflow-safe proportional surplus share aligned down to `alignment`.
    """
    if min_sub_bytes <= 0 or active_min_sum <= 0 or surplus <= 0:
        return 0
    var share = Int(
        (Int128(surplus) * Int128(min_sub_bytes)) // Int128(active_min_sum)
    )
    return (share // alignment) * alignment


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
    @inline(.always)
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

    def to_budget_for_segment(
        self,
        total_segment_bytes: Int,
        alignment: Int = CACHE_LINE_ALIGNMENT,
    ) raises SqlError -> SqlSegmentBudget:
        """Build a checked `SqlSegmentBudget` for a consumer-chosen segment size.

        Strictly validates `alignment` (power of two `>= required_alignment`) and
        `total_segment_bytes >= min_total_bytes` without silent clamps, preserves exact
        `MemoryPlan` root control + alignment overhead (`min_total_bytes - active_min_sum`),
        and distributes usable surplus proportionally across all 7 active sub-partitions
        aligned down to `alignment`.
        """
        if (
            alignment <= 0
            or (alignment & (alignment - 1)) != 0
            or self.required_alignment <= 0
            or alignment < self.required_alignment
            or self.min_total_bytes < 0
            or self.min_meta_bytes < 0
            or self.min_sessions_bytes < 0
            or self.min_row_lanes_bytes < 0
            or self.min_statements_bytes < 0
            or self.min_batches_bytes < 0
            or self.min_rows_bytes < 0
            or self.min_cleanup_bytes < 0
        ):
            raise SqlError.config()
        if total_segment_bytes < self.min_total_bytes:
            raise SqlError.from_status(SqlError.MemoryBudget)
        var surplus = total_segment_bytes - self.min_total_bytes
        var active_min_sum_128 = (
            Int128(self.min_meta_bytes)
            + Int128(self.min_sessions_bytes)
            + Int128(self.min_row_lanes_bytes)
            + Int128(self.min_statements_bytes)
            + Int128(self.min_batches_bytes)
            + Int128(self.min_rows_bytes)
            + Int128(self.min_cleanup_bytes)
        )
        if active_min_sum_128 > Int128(self.min_total_bytes):
            raise SqlError.from_status(SqlError.MemoryBudget)
        var active_min_sum = Int(active_min_sum_128)
        var extra_meta = _proportional_aligned_extra(
            surplus, self.min_meta_bytes, active_min_sum, alignment
        )
        var extra_sessions = _proportional_aligned_extra(
            surplus, self.min_sessions_bytes, active_min_sum, alignment
        )
        var extra_row_lanes = _proportional_aligned_extra(
            surplus, self.min_row_lanes_bytes, active_min_sum, alignment
        )
        var extra_statements = _proportional_aligned_extra(
            surplus, self.min_statements_bytes, active_min_sum, alignment
        )
        var extra_batches = _proportional_aligned_extra(
            surplus, self.min_batches_bytes, active_min_sum, alignment
        )
        var extra_rows = _proportional_aligned_extra(
            surplus, self.min_rows_bytes, active_min_sum, alignment
        )
        var extra_cleanup = _proportional_aligned_extra(
            surplus, self.min_cleanup_bytes, active_min_sum, alignment
        )
        var used_extra = (
            extra_meta
            + extra_sessions
            + extra_row_lanes
            + extra_statements
            + extra_batches
            + extra_rows
            + extra_cleanup
        )
        if used_extra > surplus:
            raise SqlError.from_status(SqlError.MemoryBudget)
        var budget = SqlSegmentBudget(
            total_segment_bytes,
            alignment,
            self.min_meta_bytes + extra_meta,
            self.min_sessions_bytes + extra_sessions,
            self.min_row_lanes_bytes + extra_row_lanes,
            self.min_statements_bytes + extra_statements,
            self.min_batches_bytes + extra_batches,
            self.min_rows_bytes + extra_rows,
            self.min_cleanup_bytes + extra_cleanup,
        )
        if budget.sub_partition_sum() > total_segment_bytes:
            raise SqlError.from_status(SqlError.MemoryBudget)
        if case .some(err) = self.validate_budget(budget):
            raise err
        return budget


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
