"""Checked lower-bound demand calculator delegating directly to `crates/effect_tracing`."""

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
