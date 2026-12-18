"""Checked lower-bound demand calculator delegating directly to `crates/effect_tracing`."""

from std.collections import Array
from std.collections.string import StringSpan
from std.ffi import external_call
from std.sys import size_of
from effect import CACHE_LINE_ALIGNMENT
from effect.core.capture import UnsafeAuditedCapture
from .config import TracingCapacity, TracingSegmentBudget
from .errors import TracingError
from .ffi import (
    BRIDGE_ID_TRACING,
    CTracingCapacity,
    CTracingDemand,
    TRACING_OK,
    assert_tracing_c_abi_layouts,
    ffi_tracing_query_demand,
)

# Compiler-plugin diagnostic text scratch buffer (compile-time only, zero runtime footprint).
comptime _COMPTIME_DIAGNOSTIC_BYTES = 512
# Exact 64-bit host `CTracingCapacity` ABI size (`8 * sizeof(usize) + 8 = 72` bytes).
comptime _CTRACING_CAPACITY_ABI_BYTES = 72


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
        return String("mandrill_comptime_query_demand_v1 rejected TracingCapacity")
    var bounded = (
        err_len if err_len <= _COMPTIME_DIAGNOSTIC_BYTES else _COMPTIME_DIAGNOSTIC_BYTES
    )
    var span = Span[mut=False, UInt8, origin_of(err_buf)](
        unsafe_ptr=err_buf.unsafe_ptr(), length=bounded
    )
    return String(StringSpan(unsafe_from_utf8=span))


def _eval_comptime_tracing_demand[cap: TracingCapacity]() -> _ComptimeDemandEval:
    assert_tracing_c_abi_layouts()
    comptime assert (
        size_of[CTracingCapacity]() == _CTRACING_CAPACITY_ABI_BYTES
    ), "CTracingCapacity must be exactly 72 bytes for mandrill_comptime_query_demand_v1"
    var raw_cap = CTracingCapacity.from_config(cap)
    var out_pair = Array[UInt64, 2](fill=UInt64(0))
    var err_buf = Array[UInt8, _COMPTIME_DIAGNOSTIC_BYTES](fill=UInt8(0))
    var rc = external_call["mandrill_comptime_query_demand_v1", Int64](
        BRIDGE_ID_TRACING,
        Pointer(to=raw_cap).unsafe_bitcast[UInt8](),
        UInt64(size_of[CTracingCapacity]()),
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


def comptime_query_tracing_demand[cap: TracingCapacity]() -> ComptimeDemand:
    """Evaluate exact `crates/effect_tracing` memory demand at `mojo build` `comptime`.

    Invokes `mandrill_comptime_query_demand_v1` (`bridge_id = 2`) via `--interpreter-libs`
    with the exact 72-byte `CTracingCapacity` layout and fails `mojo build` via
    `comptime assert` if `cap` is invalid. Emits zero runtime plugin calls.
    """
    comptime RESULT = _eval_comptime_tracing_demand[cap]()
    comptime if not RESULT.ok:
        comptime ERR_MSG = _format_comptime_demand_error(
            RESULT.err_buf, RESULT.err_len
        )
        comptime assert False, t"{ERR_MSG}"
    return ComptimeDemand(RESULT.min_total_bytes, RESULT.required_alignment)
