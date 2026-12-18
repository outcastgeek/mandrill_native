"""Checked lower-bound demand calculator delegating directly to untouched `crates/effect_otel`."""

from std.collections import Array
from std.collections.string import StringSpan
from std.ffi import external_call
from std.sys import size_of
from effect import CACHE_LINE_ALIGNMENT
from effect.core.capture import UnsafeAuditedCapture
from .config import OtelCapacity, OtelSegmentBudget
from .errors import OtelError
from .ffi import (
    BRIDGE_ID_OTEL,
    COtelCapacity,
    COtelDemand,
    OTEL_OK,
    assert_otel_c_abi_layouts,
    ffi_otel_query_demand,
)

# Compiler-plugin diagnostic text scratch buffer (compile-time only, zero runtime footprint).
comptime _COMPTIME_DIAGNOSTIC_BYTES = 512
# Exact 64-bit host `COtelCapacity` ABI size (`33 * sizeof(usize) = 264` bytes).
comptime _COTEL_CAPACITY_ABI_BYTES = 264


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
    @inline(.always)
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

    def to_budget_for_segment(
        self,
        total_segment_bytes: Int,
        alignment: Int = CACHE_LINE_ALIGNMENT,
    ) raises OtelError -> OtelSegmentBudget:
        """Build a checked `OtelSegmentBudget` for a consumer-chosen segment size.

        Strictly validates `alignment` (power of two `>= required_alignment`) and
        `total_segment_bytes >= min_total_bytes` without silent clamps, preserves exact
        `MemoryPlan` root control + alignment overhead (`min_total_bytes - active_min_sum`),
        and distributes usable surplus proportionally across all 6 active sub-partitions
        aligned down to `alignment`.
        """
        if (
            alignment <= 0
            or (alignment & (alignment - 1)) != 0
            or self.required_alignment <= 0
            or alignment < self.required_alignment
            or self.min_total_bytes < 0
            or self.min_signals_bytes < 0
            or self.min_metrics_bytes < 0
            or self.min_carriers_bytes < 0
            or self.min_export_bytes < 0
            or self.min_lifecycle_bytes < 0
            or self.min_shutdown_bytes < 0
        ):
            raise OtelError.invalid()
        if total_segment_bytes < self.min_total_bytes:
            raise OtelError.from_status(OtelError.MemoryBudget)
        var surplus = total_segment_bytes - self.min_total_bytes
        var active_min_sum_128 = (
            Int128(self.min_signals_bytes)
            + Int128(self.min_metrics_bytes)
            + Int128(self.min_carriers_bytes)
            + Int128(self.min_export_bytes)
            + Int128(self.min_lifecycle_bytes)
            + Int128(self.min_shutdown_bytes)
        )
        if active_min_sum_128 > Int128(self.min_total_bytes):
            raise OtelError.from_status(OtelError.MemoryBudget)
        var active_min_sum = Int(active_min_sum_128)
        var extra_signals = _proportional_aligned_extra(
            surplus, self.min_signals_bytes, active_min_sum, alignment
        )
        var extra_metrics = _proportional_aligned_extra(
            surplus, self.min_metrics_bytes, active_min_sum, alignment
        )
        var extra_carriers = _proportional_aligned_extra(
            surplus, self.min_carriers_bytes, active_min_sum, alignment
        )
        var extra_export = _proportional_aligned_extra(
            surplus, self.min_export_bytes, active_min_sum, alignment
        )
        var extra_lifecycle = _proportional_aligned_extra(
            surplus, self.min_lifecycle_bytes, active_min_sum, alignment
        )
        var extra_shutdown = _proportional_aligned_extra(
            surplus, self.min_shutdown_bytes, active_min_sum, alignment
        )
        var used_extra = (
            extra_signals
            + extra_metrics
            + extra_carriers
            + extra_export
            + extra_lifecycle
            + extra_shutdown
        )
        if used_extra > surplus:
            raise OtelError.from_status(OtelError.MemoryBudget)
        var budget = OtelSegmentBudget(
            total_segment_bytes,
            alignment,
            self.min_signals_bytes + extra_signals,
            self.min_metrics_bytes + extra_metrics,
            self.min_carriers_bytes + extra_carriers,
            self.min_export_bytes + extra_export,
            self.min_lifecycle_bytes + extra_lifecycle,
            self.min_shutdown_bytes + extra_shutdown,
        )
        if budget.sub_partition_sum() > total_segment_bytes:
            raise OtelError.from_status(OtelError.MemoryBudget)
        if case .some(err) = self.validate_budget(budget):
            raise err
        return budget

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


@fieldwise_init
struct ComptimeDemand(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """Exact minimum segment byte floor and required alignment evaluated at `mojo build` `comptime`."""

    var min_total_bytes: Int
    var required_alignment: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __eq__(self, other: Self) -> Bool:
        return (
            self.min_total_bytes == other.min_total_bytes
            and self.required_alignment == other.required_alignment
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "ComptimeDemand(min_total_bytes=",
            self.min_total_bytes,
            ", required_alignment=",
            self.required_alignment,
            ")",
        )


@fieldwise_init
struct _ComptimeDemandEval(Copyable, Movable):
    var ok: Bool
    var min_total_bytes: Int
    var required_alignment: Int
    var err_len: Int
    var err_buf: Array[UInt8, _COMPTIME_DIAGNOSTIC_BYTES]


def _format_comptime_demand_error(
    err_buf: Array[UInt8, _COMPTIME_DIAGNOSTIC_BYTES], err_len: Int
) -> String:
    if err_len <= 0:
        return String("mandrill_comptime_query_demand_v1 rejected OtelCapacity")
    var bounded = (
        err_len if err_len <= _COMPTIME_DIAGNOSTIC_BYTES else _COMPTIME_DIAGNOSTIC_BYTES
    )
    var span = Span[mut=False, UInt8, origin_of(err_buf)](
        unsafe_ptr=err_buf.unsafe_ptr(), length=bounded
    )
    return String(StringSpan(unsafe_from_utf8=span))


def _eval_comptime_otel_demand[cap: OtelCapacity]() -> _ComptimeDemandEval:
    assert_otel_c_abi_layouts()
    comptime assert (
        size_of[COtelCapacity]() == _COTEL_CAPACITY_ABI_BYTES
    ), "COtelCapacity must be exactly 264 bytes for mandrill_comptime_query_demand_v1"
    var raw_cap = COtelCapacity.from_config(cap)
    var out_pair = Array[UInt64, 2](fill=UInt64(0))
    var err_buf = Array[UInt8, _COMPTIME_DIAGNOSTIC_BYTES](fill=UInt8(0))
    var rc = external_call["mandrill_comptime_query_demand_v1", Int64](
        BRIDGE_ID_OTEL,
        Pointer(to=raw_cap).unsafe_bitcast[UInt8](),
        UInt64(size_of[COtelCapacity]()),
        out_pair.unsafe_ptr(),
        err_buf.unsafe_ptr(),
        UInt64(_COMPTIME_DIAGNOSTIC_BYTES),
    )
    if rc == Int64(0):
        return _ComptimeDemandEval(
            True, Int(out_pair[0]), Int(out_pair[1]), 0, err_buf^
        )
    var err_len = Int(rc) if rc > Int64(0) else 0
    return _ComptimeDemandEval(False, 0, 0, err_len, err_buf^)


def comptime_query_otel_demand[cap: OtelCapacity]() -> ComptimeDemand:
    """Evaluate exact `crates/effect_otel` memory demand at `mojo build` `comptime`.

    Invokes `mandrill_comptime_query_demand_v1` (`bridge_id = 3`) via `--interpreter-libs`
    with the exact 264-byte `COtelCapacity` layout and fails `mojo build` via
    `comptime assert` if `cap` is invalid. Emits zero runtime plugin calls.
    """
    comptime RESULT = _eval_comptime_otel_demand[cap]()
    comptime if not RESULT.ok:
        comptime ERR_MSG = _format_comptime_demand_error(
            RESULT.err_buf, RESULT.err_len
        )
        comptime assert False, t"{ERR_MSG}"
    return ComptimeDemand(RESULT.min_total_bytes, RESULT.required_alignment)
