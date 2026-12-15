"""Consumer-owned `Region[WebSegment]` demand queries, regional allocator bridge, and 2-partition telemetry.

Zero library-chosen default memory budgets: callers compute checked lower bounds via
`query_web_demand(...)` and supply every byte via `WebSegmentBudget` + their own
`RegionAllocator` carved from the whole-program `MemoryPlan`.
"""

from std.ffi import c_size_t
from effect import (
    MemoryError,
    PreparedMemory,
    RegionAllocator,
)
from effect.core.capture import UnsafeAuditedCapture
from effect.memory.ffi_bridge import export_ffi_region_allocator
from .errors import WebError
from .ffi import (
    CWebAllocatorVTable,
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


@fieldwise_init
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

    @staticmethod
    def audit_capture():
        pass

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
        )


@fieldwise_init
struct WebDemand(Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture):
    """Exact minimum physical byte floors reported by Rust `effect_web_query_demand`.
    """

    var min_total_segment_bytes: Int
    var required_alignment: Int
    var min_host_ext_bytes: Int
    var min_prometheus_out_bytes: Int
    var method_override_form_bytes: Int
    var prometheus_metrics_bytes: Int

    @staticmethod
    def audit_capture():
        pass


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
    )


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
