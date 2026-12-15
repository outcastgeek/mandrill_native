"""Checked lower-bound demand calculator delegating directly to untouched `crates/effect_otel`."""

from effect.core.capture import UnsafeAuditedCapture
from .config import OtelCapacity, OtelSegmentBudget
from .errors import OtelError
from .ffi import (
    COtelCapacity,
    COtelDemand,
    OTEL_OK,
    assert_otel_c_abi_layouts,
    ffi_otel_query_demand,
)


@fieldwise_init
struct OtelDemand(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """Exact minimum physical byte floors for `Region[OtelSeg]` and its 6 disjoint partitions.
    """

    var min_total_bytes: Int
    var required_alignment: Int
    var min_signals_bytes: Int
    var min_metrics_bytes: Int
    var min_carriers_bytes: Int
    var min_export_bytes: Int
    var min_lifecycle_bytes: Int
    var min_shutdown_bytes: Int

    @staticmethod
    def audit_capture():
        pass

    def validate_budget(self, budget: OtelSegmentBudget) -> Optional[OtelError]:
        """Validate a consumer-assigned `OtelSegmentBudget` against all 6 physical floors.
        """
        if (
            budget.alignment <= 0
            or budget.alignment < self.required_alignment
            or (budget.alignment & (budget.alignment - 1)) != 0
        ):
            return OtelError.invalid()
        if (
            budget.total_segment_bytes < self.min_total_bytes
            or budget.signals_bytes < self.min_signals_bytes
            or budget.metrics_bytes < self.min_metrics_bytes
            or budget.carriers_bytes < self.min_carriers_bytes
            or budget.export_bytes < self.min_export_bytes
            or budget.lifecycle_bytes < self.min_lifecycle_bytes
            or budget.shutdown_bytes < self.min_shutdown_bytes
        ):
            return OtelError.from_status(OtelError.MemoryBudget)
        if budget.sub_partition_sum() > budget.total_segment_bytes:
            return OtelError.from_status(OtelError.MemoryBudget)
        return None

    def __eq__(self, other: Self) -> Bool:
        return (
            self.min_total_bytes == other.min_total_bytes
            and self.required_alignment == other.required_alignment
            and self.min_signals_bytes == other.min_signals_bytes
            and self.min_metrics_bytes == other.min_metrics_bytes
            and self.min_carriers_bytes == other.min_carriers_bytes
            and self.min_export_bytes == other.min_export_bytes
            and self.min_lifecycle_bytes == other.min_lifecycle_bytes
            and self.min_shutdown_bytes == other.min_shutdown_bytes
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "OtelDemand(min_total=",
            self.min_total_bytes,
            ", align=",
            self.required_alignment,
            ", signals=",
            self.min_signals_bytes,
            ", metrics=",
            self.min_metrics_bytes,
            ", carriers=",
            self.min_carriers_bytes,
            ", export=",
            self.min_export_bytes,
            ", lifecycle=",
            self.min_lifecycle_bytes,
            ", shutdown=",
            self.min_shutdown_bytes,
            ")",
        )


def query_otel_demand(capacity: OtelCapacity) raises OtelError -> OtelDemand:
    """Query exact lower-bound memory floors from untouched `crates/effect_otel`.
    """
    assert_otel_c_abi_layouts()
    capacity.validate()
    var raw = COtelDemand.zeroed()
    var status = ffi_otel_query_demand(COtelCapacity.from_config(capacity), raw)
    if status != OTEL_OK:
        raise OtelError.from_status(status)
    return OtelDemand(
        Int(raw.min_total_bytes),
        Int(raw.required_alignment),
        Int(raw.min_signals_bytes),
        Int(raw.min_metrics_bytes),
        Int(raw.min_carriers_bytes),
        Int(raw.min_export_bytes),
        Int(raw.min_lifecycle_bytes),
        Int(raw.min_shutdown_bytes),
    )
