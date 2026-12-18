"""Consumer-owned `Region[WebSegment]` demand queries, regional allocator bridge, and 2-partition telemetry.

Zero library-chosen default memory budgets: callers compute checked lower bounds via
`query_web_demand(...)` and supply every byte via `WebSegmentBudget` + their own
`RegionAllocator` carved from the whole-program `MemoryPlan`.
"""

from std.collections import Array
from std.collections.string import StringSpan
from std.ffi import c_size_t, external_call
from std.sys import size_of
from effect import (
    CACHE_LINE_ALIGNMENT,
    MemoryError,
    PreparedMemory,
    RegionAllocator,
)
from effect.core.capture import UnsafeAuditedCapture
from effect.memory.ffi_bridge import export_ffi_region_allocator
from .errors import WebError
from .ffi import (
    BRIDGE_ID_WEB,
    CWebAllocatorVTable,
    CWebAuthAdmissionConfig,
    CWebCapacities,
    CWebDemand,
    CWebMemoryReport,
    CWebRegionUsage,
    CWebSegmentBudget,
    WEB_ERR_STATUS_MEMORY_BUDGET,
    WEB_ERR_STATUS_MEMORY_CLOSED,
    WEB_ERR_STATUS_MEMORY_NO_SLOT,
    WEB_ERR_STATUS_MEMORY_TOO_LARGE,
    WEB_OK,
    assert_web_c_abi_layouts,
    ffi_web_query_demand,
)

# Compiler-plugin diagnostic text scratch buffer (compile-time only, zero runtime footprint).
comptime _COMPTIME_DIAGNOSTIC_BYTES = 512
# Exact `CWebCapacities` C-ABI byte size (`72` bytes, align `4`).
comptime _CWEB_CAPACITIES_ABI_BYTES = 72


@fieldwise_init
struct WebAuthAdmissionConfig(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Consumer-configured admission bounds for `WebAsgiHook` security stages
    (`authentication`, `authorization`, `antiforgery`).

    - `auth_max_in_flight == 0`: admission bounding disabled (requires `auth_queue_limit == 0`).
    - `auth_max_in_flight > 0`: provisions regional `PreparedProviderAdmission` (plus optional
      bounded `PreparedSemaphore` waiter queue when `auth_queue_limit > 0`) inside
      `Region[WebSegment]` (`web.host_ext`), returning `503 Service Unavailable` cleanly on
      admission exhaustion without unbounded queue growth.
    """

    var auth_max_in_flight: UInt32
    var auth_queue_limit: UInt32

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def disabled() -> Self:
        return Self(UInt32(0), UInt32(0))

    def is_enabled(self) -> Bool:
        return self.auth_max_in_flight > UInt32(0)

    def to_c(self) -> CWebAuthAdmissionConfig:
        return CWebAuthAdmissionConfig(
            self.auth_max_in_flight, self.auth_queue_limit
        )

    @staticmethod
    def from_c(raw: CWebAuthAdmissionConfig) -> Self:
        return Self(raw.auth_max_in_flight, raw.auth_queue_limit)


struct WebCapacities(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Caller-supplied sizing inputs for `query_web_demand` (zero hidden defaults).
    """

    var method_override_form_bytes: UInt32
    var method_override_form_fields: UInt32
    var prometheus_max_scrapes: UInt32
    var prometheus_output_bytes: UInt32
    var prometheus_collector_capacity: UInt32
    var prometheus_metric_name_bytes: UInt32
    var prometheus_body_frames: UInt32
    var prometheus_body_chunk_bytes: UInt32
    var prometheus_host_drain_timeout_ms: UInt32
    var prometheus_panic_message_bytes: UInt32
    var max_csp_header_bytes: UInt32
    var max_concurrent_requests: UInt32
    var diagnostics_concurrency: UInt32
    var sql_probe_concurrency: UInt32
    var prometheus_enabled: Bool
    var auth_max_in_flight: UInt32
    var auth_queue_limit: UInt32

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        method_override_form_bytes: UInt32,
        method_override_form_fields: UInt32,
        prometheus_max_scrapes: UInt32,
        prometheus_output_bytes: UInt32,
        prometheus_collector_capacity: UInt32,
        prometheus_metric_name_bytes: UInt32,
        prometheus_body_frames: UInt32,
        prometheus_body_chunk_bytes: UInt32,
        prometheus_host_drain_timeout_ms: UInt32,
        prometheus_panic_message_bytes: UInt32,
        max_csp_header_bytes: UInt32,
        max_concurrent_requests: UInt32,
        diagnostics_concurrency: UInt32,
        sql_probe_concurrency: UInt32,
        prometheus_enabled: Bool,
        auth_max_in_flight: UInt32 = UInt32(0),
        auth_queue_limit: UInt32 = UInt32(0),
    ):
        self.method_override_form_bytes = method_override_form_bytes
        self.method_override_form_fields = method_override_form_fields
        self.prometheus_max_scrapes = prometheus_max_scrapes
        self.prometheus_output_bytes = prometheus_output_bytes
        self.prometheus_collector_capacity = prometheus_collector_capacity
        self.prometheus_metric_name_bytes = prometheus_metric_name_bytes
        self.prometheus_body_frames = prometheus_body_frames
        self.prometheus_body_chunk_bytes = prometheus_body_chunk_bytes
        self.prometheus_host_drain_timeout_ms = prometheus_host_drain_timeout_ms
        self.prometheus_panic_message_bytes = prometheus_panic_message_bytes
        self.max_csp_header_bytes = max_csp_header_bytes
        self.max_concurrent_requests = max_concurrent_requests
        self.diagnostics_concurrency = diagnostics_concurrency
        self.sql_probe_concurrency = sql_probe_concurrency
        self.prometheus_enabled = prometheus_enabled
        self.auth_max_in_flight = auth_max_in_flight
        self.auth_queue_limit = auth_queue_limit

    def with_auth_admission(
        self, auth_max_in_flight: UInt32, auth_queue_limit: UInt32 = UInt32(0)
    ) -> Self:
        var next = self
        next.auth_max_in_flight = auth_max_in_flight
        next.auth_queue_limit = auth_queue_limit
        return next

    def to_c(self) -> CWebCapacities:
        return CWebCapacities(
            self.method_override_form_bytes,
            self.method_override_form_fields,
            self.prometheus_max_scrapes,
            self.prometheus_output_bytes,
            self.prometheus_collector_capacity,
            self.prometheus_metric_name_bytes,
            self.prometheus_body_frames,
            self.prometheus_body_chunk_bytes,
            self.prometheus_host_drain_timeout_ms,
            self.prometheus_panic_message_bytes,
            self.max_csp_header_bytes,
            self.max_concurrent_requests,
            self.diagnostics_concurrency,
            self.sql_probe_concurrency,
            UInt8(1) if self.prometheus_enabled else UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt32(0),
            self.auth_max_in_flight,
            self.auth_queue_limit,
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
struct WebDemand(Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture):
    """Exact minimum physical byte floors and `Web::prepared_hook_demand()` metadata
    reported by Rust `effect_web_query_demand`.
    """

    var min_total_segment_bytes: Int
    var required_alignment: Int
    var min_host_ext_bytes: Int
    var min_prometheus_out_bytes: Int
    var method_override_form_bytes: Int
    var prometheus_metrics_bytes: Int
    var hook_startup_recipe_frames: Int
    var hook_per_request_recipe_frames: Int
    var hook_recipe_frame_bytes: Int
    var hook_recipe_frame_align: Int
    var hook_work_frame_bytes: Int
    var hook_work_frame_align: Int
    var csp_response_header_bytes: Int
    var csp_response_header_pool_bytes: Int
    var auth_admission_bytes: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def to_budget_for_segment(
        self,
        total_segment_bytes: Int,
        alignment: Int = CACHE_LINE_ALIGNMENT,
    ) raises WebError -> WebSegmentBudget:
        """Build a checked `WebSegmentBudget` for a consumer-chosen segment size.

        Strictly validates `alignment` (power of two `>= required_alignment`) and
        `total_segment_bytes >= min_total_segment_bytes` without silent clamps, keeps
        `prometheus_out_bytes == 0` strictly when `min_prometheus_out_bytes == 0`, preserves
        exact `MemoryPlan` root control + alignment overhead
        (`min_total_segment_bytes - active_min_sum`), and distributes usable surplus
        proportionally across active sub-partitions aligned down to `alignment`.
        """
        if (
            alignment <= 0
            or (alignment & (alignment - 1)) != 0
            or self.required_alignment <= 0
            or alignment < self.required_alignment
        ):
            raise WebError.configuration(
                String(
                    "web segment alignment must be a power of two >="
                    " required_alignment"
                )
            )
        if (
            self.min_total_segment_bytes < 0
            or self.min_host_ext_bytes < 0
            or self.min_prometheus_out_bytes < 0
        ):
            raise WebError.configuration(
                String("web demand floors must be non-negative")
            )
        if total_segment_bytes < self.min_total_segment_bytes:
            raise WebError.from_status(WEB_ERR_STATUS_MEMORY_BUDGET)
        var surplus = total_segment_bytes - self.min_total_segment_bytes
        var active_min_sum_128 = Int128(self.min_host_ext_bytes) + Int128(
            self.min_prometheus_out_bytes
        )
        if active_min_sum_128 > Int128(self.min_total_segment_bytes):
            raise WebError.from_status(WEB_ERR_STATUS_MEMORY_BUDGET)
        var active_min_sum = Int(active_min_sum_128)
        var extra_host_ext = _proportional_aligned_extra(
            surplus, self.min_host_ext_bytes, active_min_sum, alignment
        )
        var extra_prometheus_out = _proportional_aligned_extra(
            surplus, self.min_prometheus_out_bytes, active_min_sum, alignment
        )
        var used_extra = extra_host_ext + extra_prometheus_out
        if used_extra > surplus:
            raise WebError.from_status(WEB_ERR_STATUS_MEMORY_BUDGET)
        var host_ext_bytes = self.min_host_ext_bytes + extra_host_ext
        var prometheus_out_bytes = (
            self.min_prometheus_out_bytes + extra_prometheus_out
        )
        if host_ext_bytes + prometheus_out_bytes > total_segment_bytes:
            raise WebError.from_status(WEB_ERR_STATUS_MEMORY_BUDGET)
        return WebSegmentBudget(
            total_segment_bytes,
            alignment,
            host_ext_bytes,
            prometheus_out_bytes,
        )


@fieldwise_init
struct WebSegmentBudget(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Consumer-supplied physical byte budget for the 2 disjoint Rust partitions in `Region[WebSegment]`.
    """

    var total_segment_bytes: Int
    var alignment: Int
    var host_ext_bytes: Int
    var prometheus_out_bytes: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def to_c(self) -> CWebSegmentBudget:
        return CWebSegmentBudget(
            c_size_t(self.total_segment_bytes),
            c_size_t(self.alignment),
            c_size_t(self.host_ext_bytes),
            c_size_t(self.prometheus_out_bytes),
        )


@fieldwise_init
struct WebRegionUsage(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    var capacity_bytes: Int
    var active_bytes: Int
    var peak_bytes: Int
    var refusals: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def from_c(raw: CWebRegionUsage) -> Self:
        return Self(
            Int(raw.capacity_bytes),
            Int(raw.active_bytes),
            Int(raw.peak_bytes),
            Int(raw.refusals),
        )


@fieldwise_init
struct WebMemoryReport(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    var committed_bytes: Int
    var root_control_bytes: Int
    var partition_storage_bytes: Int
    var host_ext: WebRegionUsage
    var prometheus_out: WebRegionUsage

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def from_c(raw: CWebMemoryReport) -> Self:
        return Self(
            Int(raw.committed_bytes),
            Int(raw.root_control_bytes),
            Int(raw.partition_storage_bytes),
            WebRegionUsage.from_c(raw.host_ext),
            WebRegionUsage.from_c(raw.prometheus_out),
        )

    def total_active_bytes(self) -> Int:
        return self.host_ext.active_bytes + self.prometheus_out.active_bytes


def query_web_demand(capacities: WebCapacities) raises WebError -> WebDemand:
    """Query exact checked minimum physical byte floors for `Region[WebSegment]`.
    """
    assert_web_c_abi_layouts()
    var out = CWebDemand.zeroed()
    var st = ffi_web_query_demand(capacities.to_c(), out)
    if st != WEB_OK:
        raise WebError.from_status(st)
    return WebDemand(
        Int(out.min_total_segment_bytes),
        Int(out.required_alignment),
        Int(out.min_host_ext_bytes),
        Int(out.min_prometheus_out_bytes),
        Int(out.method_override_form_bytes),
        Int(out.prometheus_metrics_bytes),
        Int(out.hook_startup_recipe_frames),
        Int(out.hook_per_request_recipe_frames),
        Int(out.hook_recipe_frame_bytes),
        Int(out.hook_recipe_frame_align),
        Int(out.hook_work_frame_bytes),
        Int(out.hook_work_frame_align),
        Int(out.csp_response_header_bytes),
        Int(out.csp_response_header_pool_bytes),
        Int(out.auth_admission_bytes),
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
        return String("mandrill_comptime_query_demand_v1 rejected WebCapacities")
    var bounded = (
        err_len if err_len <= _COMPTIME_DIAGNOSTIC_BYTES else _COMPTIME_DIAGNOSTIC_BYTES
    )
    var span = Span[mut=False, UInt8, origin_of(err_buf)](
        unsafe_ptr=err_buf.unsafe_ptr(), length=bounded
    )
    return String(StringSpan(unsafe_from_utf8=span))


def _eval_comptime_web_demand[cap: WebCapacities]() -> _ComptimeDemandEval:
    assert_web_c_abi_layouts()
    comptime assert (
        size_of[CWebCapacities]() == _CWEB_CAPACITIES_ABI_BYTES
    ), "CWebCapacities must be exactly 72 bytes for mandrill_comptime_query_demand_v1"
    var raw_cap = cap.to_c()
    var out_pair = Array[UInt64, 2](fill=UInt64(0))
    var err_buf = Array[UInt8, _COMPTIME_DIAGNOSTIC_BYTES](fill=UInt8(0))
    var rc = external_call["mandrill_comptime_query_demand_v1", Int64](
        BRIDGE_ID_WEB,
        Pointer(to=raw_cap).unsafe_bitcast[UInt8](),
        UInt64(size_of[CWebCapacities]()),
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


def comptime_query_web_demand[cap: WebCapacities]() -> ComptimeDemand:
    """Evaluate exact `crates/effect_server_web` memory demand at `mojo build` `comptime`.

    Invokes `mandrill_comptime_query_demand_v1` (`bridge_id = 6`) via `--interpreter-libs`
    with the exact 72-byte `CWebCapacities` layout and fails `mojo build` via
    `comptime assert` if `cap` is invalid. Emits zero runtime plugin calls.
    """
    comptime RESULT = _eval_comptime_web_demand[cap]()
    comptime if not RESULT.ok:
        comptime ERR_MSG = _format_comptime_demand_error(
            RESULT.err_buf, RESULT.err_len
        )
        comptime assert False, t"{ERR_MSG}"
    return ComptimeDemand(RESULT.min_total_bytes, RESULT.required_alignment)


# ---------------------------------------------------------------------------
# Regional Allocator Export (`Mojo Region[WebSegment] -> Rust MojoRegionAllocator`)
# ---------------------------------------------------------------------------

# `PreparedMemory::prepare_in(MojoRegionAllocator)` reserves exactly 1 contiguous backing slab.
comptime _WEB_SEGMENT_SLABS = 1


def export_web_region_allocator(
    segment_allocator: RegionAllocator,
    control_memory: PreparedMemory,
) raises WebError -> CWebAllocatorVTable:
    """Export consumer's dedicated `Region[WebSegment]` allocator via `effect.memory.ffi_bridge`.
    """
    try:
        var vt = export_ffi_region_allocator[
            _WEB_SEGMENT_SLABS,
            WEB_OK,
            WEB_ERR_STATUS_MEMORY_BUDGET,
            WEB_ERR_STATUS_MEMORY_NO_SLOT,
            WEB_ERR_STATUS_MEMORY_TOO_LARGE,
            WEB_ERR_STATUS_MEMORY_CLOSED,
        ](segment_allocator, control_memory)
        return CWebAllocatorVTable(
            vt.ctx,
            vt.allocate,
            vt.deallocate,
            vt.drop_ctx,
        )
    except mem_err:
        raise WebError.memory(mem_err)
