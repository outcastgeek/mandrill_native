"""Checked lower-bound demand calculator delegating directly to `crates/effect_tracing`."""

from effect import CACHE_LINE_ALIGNMENT
from effect.core.capture import UnsafeAuditedCapture
from .config import TracingCapacity, TracingSegmentBudget
from .errors import TracingError
from .ffi import (
    CTracingCapacity,
    CTracingDemand,
    TRACING_OK,
    assert_tracing_c_abi_layouts,
    ffi_tracing_query_demand,
)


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
struct TracingDemand(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """Exact minimum physical byte floors for `Region[TracingSeg]` and its partitions.
    """

    var min_total_bytes: Int
    var required_alignment: Int
    var min_spans_bytes: Int
    var min_controls_bytes: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def validate_budget(
        self, budget: TracingSegmentBudget
    ) -> Optional[TracingError]:
        """Validate a consumer-assigned `TracingSegmentBudget` against this floor.
        """
        if (
            budget.alignment <= 0
            or budget.alignment < self.required_alignment
            or (budget.alignment & (budget.alignment - 1)) != 0
        ):
            return TracingError.invalid()
        if (
            budget.total_segment_bytes < self.min_total_bytes
            or budget.spans_bytes < self.min_spans_bytes
            or budget.controls_bytes < self.min_controls_bytes
        ):
            return TracingError.from_status(TracingError.MemoryBudget)
        if budget.sub_partition_sum() > budget.total_segment_bytes:
            return TracingError.from_status(TracingError.MemoryBudget)
        return None

    def to_budget_for_segment(
        self,
        total_segment_bytes: Int,
        alignment: Int = CACHE_LINE_ALIGNMENT,
    ) raises TracingError -> TracingSegmentBudget:
        """Build a checked `TracingSegmentBudget` for a consumer-chosen segment size.

        Strictly validates `alignment` (power of two `>= required_alignment`) and
        `total_segment_bytes >= min_total_bytes` without silent clamps, preserves exact
        `MemoryPlan` root control + alignment overhead (`min_total_bytes - active_min_sum`),
        and distributes usable surplus proportionally across active sub-partitions aligned
        down to `alignment`.
        """
        if (
            alignment <= 0
            or (alignment & (alignment - 1)) != 0
            or self.required_alignment <= 0
            or alignment < self.required_alignment
            or self.min_total_bytes < 0
            or self.min_spans_bytes < 0
            or self.min_controls_bytes < 0
        ):
            raise TracingError.invalid()
        if total_segment_bytes < self.min_total_bytes:
            raise TracingError.from_status(TracingError.MemoryBudget)
        var surplus = total_segment_bytes - self.min_total_bytes
        var active_min_sum_128 = Int128(self.min_spans_bytes) + Int128(
            self.min_controls_bytes
        )
        if active_min_sum_128 > Int128(self.min_total_bytes):
            raise TracingError.from_status(TracingError.MemoryBudget)
        var active_min_sum = Int(active_min_sum_128)
        var extra_spans = _proportional_aligned_extra(
            surplus, self.min_spans_bytes, active_min_sum, alignment
        )
        var extra_controls = _proportional_aligned_extra(
            surplus, self.min_controls_bytes, active_min_sum, alignment
        )
        var used_extra = extra_spans + extra_controls
        if used_extra > surplus:
            raise TracingError.from_status(TracingError.MemoryBudget)
        var budget = TracingSegmentBudget(
            total_segment_bytes,
            alignment,
            self.min_spans_bytes + extra_spans,
            self.min_controls_bytes + extra_controls,
        )
        if budget.sub_partition_sum() > total_segment_bytes:
            raise TracingError.from_status(TracingError.MemoryBudget)
        if case .some(err) = self.validate_budget(budget):
            raise err
        return budget

    def __eq__(self, other: Self) -> Bool:
        return (
            self.min_total_bytes == other.min_total_bytes
            and self.required_alignment == other.required_alignment
            and self.min_spans_bytes == other.min_spans_bytes
            and self.min_controls_bytes == other.min_controls_bytes
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "TracingDemand(min_total=",
            self.min_total_bytes,
            ", align=",
            self.required_alignment,
            ", min_spans=",
            self.min_spans_bytes,
            ", min_controls=",
            self.min_controls_bytes,
            ")",
        )


def query_tracing_demand(
    capacity: TracingCapacity,
) raises TracingError -> TracingDemand:
    """Query exact lower-bound memory floors from untouched `crates/effect_tracing`.
    """
    assert_tracing_c_abi_layouts()
    capacity.validate()
    var raw = CTracingDemand.zeroed()
    var status = ffi_tracing_query_demand(
        CTracingCapacity.from_config(capacity), raw
    )
    if status != TRACING_OK:
        raise TracingError.from_status(status)
    return TracingDemand(
        Int(raw.min_total_bytes),
        Int(raw.required_alignment),
        Int(raw.min_spans_bytes),
        Int(raw.min_controls_bytes),
    )
