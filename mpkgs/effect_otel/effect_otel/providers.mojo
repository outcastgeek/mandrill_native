"""Prepared OpenTelemetry providers, lifecycle drain/flush/shutdown, propagation, and memory reports.

Consumer owns ONE root `MemoryPlan`, carves a dedicated `Region[OtelSeg]`, and prepares
`PreparedOwnedProviders` strictly inside that segment. `with_prepared` enforces structured
lifetimes so all spans and sibling hosts finish BEFORE `close()` runs ordered
`Logs -> Traces -> Metrics` teardown on dedicated `PreparedShutdownWorkers`.
"""

from std.collections import Array, List
from std.collections.string import StringSpan
from std.ffi import c_size_t
from std.sys import size_of
from effect import (
    BufferLease,
    MemoryError,
    PreparedMemory,
    RegionAllocator,
    SharedSlot,
)
from effect.core.capture import UnsafeAuditedCapture
from effect.memory.ffi_bridge import export_ffi_region_allocator
from .config import (
    ExportOutcome,
    OTEL_CAUSE_BUDGET_EXPIRED,
    OTEL_CAUSE_NATIVE,
    OTEL_CAUSE_REFUSAL,
    OTEL_CAUSE_SDK,
    OTEL_ORDER_SLOTS,
    OTEL_PROVIDER_IN_MEMORY,
    OTEL_PROVIDER_NOOP,
    OTEL_PROVIDER_PREPARED_EXPORT,
    OTEL_PROVIDER_PREPARED_EXPORT_CONSOLE,
    OtelCapacity,
    OtelExportLimits,
    OtelSegmentBudget,
)
from .context import (
    HeaderPair,
    OtelContext,
    _OtelBridgeOwner,
    _encoded_header_pairs_bytes,
    _pack_header_pairs_into,
    _unpack_header_pairs,
)
from .demand import OtelDemand, query_otel_demand
from .errors import OtelError
from .ffi import (
    COtelAllocatorVTable,
    COtelCapacity,
    COtelExportLimits,
    COtelExportStats,
    COtelInMemoryStats,
    COtelLifecycleReport,
    COtelMemoryReport,
    COtelRegionUsage,
    COtelSegmentBudget,
    COtelSlice,
    OTEL_ERR_MEMORY_BUDGET,
    OTEL_ERR_MEMORY_CLOSED,
    OTEL_ERR_MEMORY_NO_SLOT,
    OTEL_ERR_MEMORY_TOO_LARGE,
    OTEL_OK,
    assert_otel_c_abi_layouts,
    ffi_otel_active_spans,
    ffi_otel_create,
    ffi_otel_destroy,
    ffi_otel_export_stats,
    ffi_otel_in_memory_has_metric,
    ffi_otel_in_memory_has_span,
    ffi_otel_in_memory_stats,
    ffi_otel_memory_usage,
    ffi_otel_propagation_extract,
    ffi_otel_propagation_inject,
    ffi_otel_providers_close,
    ffi_otel_providers_ensure_open,
    ffi_otel_providers_flush,
)

# ---------------------------------------------------------------------------
# 1. Zero-heap R-backed FFI allocator export for consumer's `Region[OtelSeg]`
# ---------------------------------------------------------------------------


# Exact slab count requested by `prepare_partitioned_segment` from `MojoRegionAllocator` (1 contiguous slab).
comptime _OTEL_SEGMENT_SLABS = 1


def _export_otel_allocator(
    otel_segment_allocator: RegionAllocator,
    control_memory: PreparedMemory,
) raises MemoryError -> COtelAllocatorVTable:
    var vt = export_ffi_region_allocator[
        _OTEL_SEGMENT_SLABS,
        OTEL_OK,
        OTEL_ERR_MEMORY_BUDGET,
        OTEL_ERR_MEMORY_NO_SLOT,
        OTEL_ERR_MEMORY_TOO_LARGE,
        OTEL_ERR_MEMORY_CLOSED,
    ](otel_segment_allocator, control_memory)
    return COtelAllocatorVTable(vt.ctx, vt.allocate, vt.deallocate, vt.drop_ctx)


# ---------------------------------------------------------------------------
# 2. Reports & Stats Snapshots
# ---------------------------------------------------------------------------


@fieldwise_init
struct OtelPartitionUsage(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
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
    def from_c(raw: COtelRegionUsage) -> Self:
        return Self(
            Int(raw.capacity_bytes),
            Int(raw.active_bytes),
            Int(raw.peak_bytes),
            Int(raw.refusals),
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.capacity_bytes == other.capacity_bytes
            and self.active_bytes == other.active_bytes
            and self.peak_bytes == other.peak_bytes
            and self.refusals == other.refusals
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "OtelPartitionUsage(cap=",
            self.capacity_bytes,
            ", active=",
            self.active_bytes,
            ", peak=",
            self.peak_bytes,
            ", refusals=",
            self.refusals,
            ")",
        )


@fieldwise_init
struct OtelMemoryReport(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """Per-partition memory usage across all 6 `Region[OtelSeg]` sub-partitions.
    """

    var committed_bytes: Int
    var root_control_bytes: Int
    var partition_storage_bytes: Int
    var signals: OtelPartitionUsage
    var metrics: OtelPartitionUsage
    var carriers: OtelPartitionUsage
    var export_part: OtelPartitionUsage
    var lifecycle: OtelPartitionUsage
    var shutdown: OtelPartitionUsage
    var active_spans: Int
    var active_control_frames: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def from_c(raw: COtelMemoryReport) -> Self:
        return Self(
            Int(raw.committed_bytes),
            Int(raw.root_control_bytes),
            Int(raw.partition_storage_bytes),
            OtelPartitionUsage.from_c(raw.signals),
            OtelPartitionUsage.from_c(raw.metrics),
            OtelPartitionUsage.from_c(raw.carriers),
            OtelPartitionUsage.from_c(raw.export_part),
            OtelPartitionUsage.from_c(raw.lifecycle),
            OtelPartitionUsage.from_c(raw.shutdown),
            Int(raw.active_spans),
            Int(raw.active_control_frames),
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.committed_bytes == other.committed_bytes
            and self.root_control_bytes == other.root_control_bytes
            and self.partition_storage_bytes == other.partition_storage_bytes
            and self.signals == other.signals
            and self.metrics == other.metrics
            and self.carriers == other.carriers
            and self.export_part == other.export_part
            and self.lifecycle == other.lifecycle
            and self.shutdown == other.shutdown
            and self.active_spans == other.active_spans
            and self.active_control_frames == other.active_control_frames
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "OtelMemoryReport(committed=",
            self.committed_bytes,
            ", active_spans=",
            self.active_spans,
            ", active_frames=",
            self.active_control_frames,
            ")",
        )


@fieldwise_init
struct PreparedLifecycleReport(
    Copyable,
    Equatable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """Structured report from `PreparedOwnedProviders.close()` (`Logs -> Traces -> Metrics`).
    """

    var outcome_code: Int32
    var failure_count: Int
    var discarded_failures: Int
    var worker_panics: Int
    var diagnostic_deliveries: Int
    var closed: Bool
    var first_signal: UInt8
    var first_phase: UInt8
    var first_cause: UInt8
    var flush_order: Array[UInt8, OTEL_ORDER_SLOTS]
    var shutdown_order: Array[UInt8, OTEL_ORDER_SLOTS]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def zeroed() -> Self:
        return Self.from_c(COtelLifecycleReport.zeroed())

    @staticmethod
    def from_c(raw: COtelLifecycleReport) -> Self:
        return Self(
            raw.outcome_code,
            Int(raw.failure_count),
            Int(raw.discarded_failures),
            Int(raw.worker_panics),
            Int(raw.diagnostic_deliveries),
            raw.closed != UInt8(0),
            raw.first_signal,
            raw.first_phase,
            raw.first_cause,
            raw.flush_order.copy(),
            raw.shutdown_order.copy(),
        )

    def is_clean(self) -> Bool:
        return (
            self.closed
            and self.outcome_code == OTEL_OK
            and self.failure_count == 0
            and self.worker_panics == 0
        )

    def outcome(self) -> ExportOutcome:
        """Classify this lifecycle teardown report into a typed `ExportOutcome`."""
        if self.is_clean():
            return .succeeded
        if self.outcome_code == OtelError.ProviderClosed:
            return .provider_closed
        if self.first_cause == OTEL_CAUSE_SDK:
            return .sdk_error
        if self.first_cause == OTEL_CAUSE_NATIVE or self.worker_panics > 0:
            return .native_defect
        if self.first_cause == OTEL_CAUSE_BUDGET_EXPIRED:
            return .budget_expired
        if (
            self.first_cause == OTEL_CAUSE_REFUSAL
            or self.outcome_code == OtelError.ShutdownRefusal
        ):
            return .refused
        return .failed

    def __eq__(self, other: Self) -> Bool:
        for i in range(OTEL_ORDER_SLOTS):
            if self.flush_order[i] != other.flush_order[i]:
                return False
            if self.shutdown_order[i] != other.shutdown_order[i]:
                return False
        return (
            self.outcome_code == other.outcome_code
            and self.failure_count == other.failure_count
            and self.discarded_failures == other.discarded_failures
            and self.worker_panics == other.worker_panics
            and self.diagnostic_deliveries == other.diagnostic_deliveries
            and self.closed == other.closed
            and self.first_signal == other.first_signal
            and self.first_phase == other.first_phase
            and self.first_cause == other.first_cause
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "PreparedLifecycleReport(closed=",
            self.closed,
            ", outcome=",
            Int(self.outcome_code),
            ", failures=",
            self.failure_count,
            ", panics=",
            self.worker_panics,
            ")",
        )


@fieldwise_init
struct OtelInMemoryStats(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """Snapshot of captured spans, metrics, logs, and exporter shutdown flags in in-memory mode.
    """

    var finished_spans: UInt64
    var exported_log_records: UInt64
    var exported_metric_batches: UInt64
    var exported_metric_points: UInt64
    var span_events_total: UInt64
    var span_links_total: UInt64
    var span_attributes_total: UInt64
    var error_spans_total: UInt64
    var ok_spans_total: UInt64
    var logs_with_trace_id: UInt64
    var trace_shutdown_called: Bool
    var metric_shutdown_called: Bool
    var log_shutdown_called: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def from_c(raw: COtelInMemoryStats) -> Self:
        return Self(
            raw.finished_spans,
            raw.exported_log_records,
            raw.exported_metric_batches,
            raw.exported_metric_points,
            raw.span_events_total,
            raw.span_links_total,
            raw.span_attributes_total,
            raw.error_spans_total,
            raw.ok_spans_total,
            raw.logs_with_trace_id,
            raw.trace_shutdown_called != UInt8(0),
            raw.metric_shutdown_called != UInt8(0),
            raw.log_shutdown_called != UInt8(0),
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.finished_spans == other.finished_spans
            and self.exported_log_records == other.exported_log_records
            and self.exported_metric_batches == other.exported_metric_batches
            and self.exported_metric_points == other.exported_metric_points
            and self.span_events_total == other.span_events_total
            and self.span_links_total == other.span_links_total
            and self.span_attributes_total == other.span_attributes_total
            and self.error_spans_total == other.error_spans_total
            and self.ok_spans_total == other.ok_spans_total
            and self.logs_with_trace_id == other.logs_with_trace_id
            and self.trace_shutdown_called == other.trace_shutdown_called
            and self.metric_shutdown_called == other.metric_shutdown_called
            and self.log_shutdown_called == other.log_shutdown_called
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "OtelInMemoryStats(spans=",
            self.finished_spans,
            ", logs=",
            self.exported_log_records,
            ", metric_pts=",
            self.exported_metric_points,
            ")",
        )


@fieldwise_init
struct OtelExportStats(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """Snapshot of bounded `PreparedExport` batches and `CheckedProcessor` discards.
    """

    var trace_batches_sent: UInt64
    var log_batches_sent: UInt64
    var metric_batches_sent: UInt64
    var trace_bytes_sent: UInt64
    var log_bytes_sent: UInt64
    var metric_bytes_sent: UInt64
    var discarded_trace_records: UInt64
    var discarded_trace_batches: UInt64
    var discarded_log_records: UInt64
    var discarded_log_batches: UInt64
    var discarded_metric_records: UInt64
    var discarded_metric_batches: UInt64

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def from_c(raw: COtelExportStats) -> Self:
        return Self(
            raw.trace_batches_sent,
            raw.log_batches_sent,
            raw.metric_batches_sent,
            raw.trace_bytes_sent,
            raw.log_bytes_sent,
            raw.metric_bytes_sent,
            raw.discarded_trace_records,
            raw.discarded_trace_batches,
            raw.discarded_log_records,
            raw.discarded_log_batches,
            raw.discarded_metric_records,
            raw.discarded_metric_batches,
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.trace_batches_sent == other.trace_batches_sent
            and self.log_batches_sent == other.log_batches_sent
            and self.metric_batches_sent == other.metric_batches_sent
            and self.trace_bytes_sent == other.trace_bytes_sent
            and self.log_bytes_sent == other.log_bytes_sent
            and self.metric_bytes_sent == other.metric_bytes_sent
            and self.discarded_trace_records == other.discarded_trace_records
            and self.discarded_trace_batches == other.discarded_trace_batches
            and self.discarded_log_records == other.discarded_log_records
            and self.discarded_log_batches == other.discarded_log_batches
            and self.discarded_metric_records == other.discarded_metric_records
            and self.discarded_metric_batches == other.discarded_metric_batches
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "OtelExportStats(trace_batches=",
            self.trace_batches_sent,
            ", metric_batches=",
            self.metric_batches_sent,
            ", discarded_traces=",
            self.discarded_trace_records,
            ")",
        )


# ---------------------------------------------------------------------------
# 3. W3C Propagation (`PreparedPropagationCarriers` + regional `OtelContextPool`)
# ---------------------------------------------------------------------------


struct Propagation(Movable, UnsafeAuditedCapture):
    """W3C `TraceContextPropagator` + `BaggagePropagator` backed by `PreparedPropagationCarriers`.

    Every `extract_w3c` / `inject_w3c` leases a regional carrier whose drop calls `clear_zeroed()`.
    """

    var _owner: SharedSlot[_OtelBridgeOwner]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var owner: SharedSlot[_OtelBridgeOwner]):
        self._owner = owner^

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._owner.try_clone())

    def _extract_with_slice[
        slice_mut: Bool, //, slice_origin: Origin[mut=slice_mut]
    ](
        self, base_ctx: c_size_t, slice: COtelSlice[slice_origin]
    ) raises OtelError -> OtelContext:
        var cloned_owner: SharedSlot[_OtelBridgeOwner]
        try:
            cloned_owner = self._owner.try_clone()
        except err:
            raise OtelError.from_memory(err)
        var status = Int32(0)
        var ctx_ptr = ffi_otel_propagation_extract(
            self._owner.value().ptr, base_ctx, slice, status
        )
        _ = self._owner
        if status != OTEL_OK or ctx_ptr == c_size_t(0):
            raise OtelError.from_status(
                status if status != OTEL_OK else OtelError.DefectCode
            )
        return OtelContext(owner=cloned_owner^, raw_owned=ctx_ptr)

    def _extract_w3c_inner(
        self, base_ctx: c_size_t, headers: List[HeaderPair]
    ) raises OtelError -> OtelContext:
        var needed = _encoded_header_pairs_bytes(headers)
        if needed == 0:
            return self._extract_with_slice(base_ctx, COtelSlice.empty())
        var scratch: BufferLease
        try:
            scratch = self._owner.value().control_memory.allocate_bytes(needed)
        except err:
            raise OtelError.from_memory(err)
        var scratch_span = Span(
            unsafe_ptr=Pointer[UInt8, origin_of(scratch)](
                unsafe_from_address=scratch.address()
            ),
            length=len(scratch),
        )
        var packed_len = _pack_header_pairs_into(headers, scratch_span)
        var packed_span = scratch_span[0:packed_len]
        var result = self._extract_with_slice(
            base_ctx, COtelSlice.from_span(packed_span)
        )
        _ = scratch^
        return result^

    def extract_w3c(
        self, headers: List[HeaderPair]
    ) raises OtelError -> OtelContext:
        """Extract W3C `traceparent`/`tracestate`/`baggage` headers into a detached `OtelContext`.
        """
        return self._extract_w3c_inner(c_size_t(0), headers)

    def extract_w3c_onto(
        self, base: OtelContext, headers: List[HeaderPair]
    ) raises OtelError -> OtelContext:
        """Extract W3C headers layered over `base`."""
        return self._extract_w3c_inner(base.raw_handle(), headers)

    def inject_w3c(
        self, context: OtelContext
    ) raises OtelError -> List[HeaderPair]:
        """Inject W3C `traceparent`/`tracestate`/`baggage` from `context` into header pairs.

        Leases a temporary regional `BufferLease` sized strictly from consumer's
        `propagation_values` / `propagation_bytes` wire bound inside `control_memory`.
        """
        var wire_cap = self._owner.value().max_propagation_wire_bytes
        if wire_cap <= 0:
            _ = self._owner
            raise OtelError.from_status(OtelError.BufferTooSmall)
        var scratch: BufferLease
        try:
            scratch = self._owner.value().control_memory.allocate_bytes(
                wire_cap
            )
        except err:
            _ = self._owner
            raise OtelError.from_memory(err)
        var scratch_ptr = Pointer[UInt8, origin_of(scratch)](
            unsafe_from_address=scratch.address()
        )
        var out_len = c_size_t(0)
        var status = ffi_otel_propagation_inject(
            self._owner.value().ptr,
            context.raw_handle(),
            scratch_ptr,
            c_size_t(len(scratch)),
            out_len,
        )
        if status != OTEL_OK:
            _ = scratch^
            _ = self._owner
            raise OtelError.from_status(status)
        var scratch_span = Span(unsafe_ptr=scratch_ptr, length=Int(out_len))
        var result = _unpack_header_pairs(scratch_span)
        _ = scratch^
        _ = self._owner
        return result^


def extract_w3c(
    propagation: Propagation, headers: List[HeaderPair]
) raises OtelError -> OtelContext:
    """Extract W3C `traceparent`/`tracestate`/`baggage` via `PreparedPropagationCarriers`.
    """
    return propagation.extract_w3c(headers)


def inject_w3c(
    propagation: Propagation, context: OtelContext
) raises OtelError -> List[HeaderPair]:
    """Inject W3C `traceparent`/`tracestate`/`baggage` via `PreparedPropagationCarriers`.
    """
    return propagation.inject_w3c(context)


# ---------------------------------------------------------------------------
# 4. PreparedOwnedProviders & OtelProviders lifecycle entry point
# ---------------------------------------------------------------------------


struct PreparedOwnedProviders(Movable, UnsafeAuditedCapture):
    """Owns the prepared `OtelBridgeHandle` lifecycle hosted strictly inside `Region[OtelSeg]`.

    Must outlive every live span and any installed `AsgiServer` host. Call `close()` after
    draining application work to execute ordered `Logs -> Traces -> Metrics` flush + shutdown
    on dedicated `PreparedShutdownWorkers`.
    """

    var _owner: SharedSlot[_OtelBridgeOwner]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var owner: SharedSlot[_OtelBridgeOwner]):
        self._owner = owner^

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._owner.try_clone())

    def _share_owner(self) raises MemoryError -> SharedSlot[_OtelBridgeOwner]:
        return self._owner.try_clone()

    def raw_handle(self) -> c_size_t:
        """Expose raw `*mut OtelBridgeHandle` for sibling Rust/Mojo bridges (`asgi`, etc.).
        """
        return self._owner.value().ptr

    def ensure_open(self) raises OtelError:
        var status = ffi_otel_providers_ensure_open(self._owner.value().ptr)
        if status != OTEL_OK:
            raise OtelError.from_status(status)

    def is_open(self) -> Bool:
        return (
            ffi_otel_providers_ensure_open(self._owner.value().ptr) == OTEL_OK
        )

    def flush(self) raises OtelError:
        """Force-flush `Logs -> Traces -> Metrics` while keeping providers open.
        """
        var status = ffi_otel_providers_flush(self._owner.value().ptr)
        if status != OTEL_OK:
            raise OtelError.from_status(status)

    def close(
        self, fail_if_active_spans: Bool = True
    ) raises OtelError -> PreparedLifecycleReport:
        """Drain active permits and execute ordered `Logs -> Traces -> Metrics` teardown.
        """
        var raw = COtelLifecycleReport.zeroed()
        var status = ffi_otel_providers_close(
            self._owner.value().ptr, fail_if_active_spans, raw
        )
        if status != OTEL_OK:
            raise OtelError.from_status(status)
        return PreparedLifecycleReport.from_c(raw)

    def active_spans(self) -> Int:
        return ffi_otel_active_spans(self._owner.value().ptr)

    def propagation(self) raises MemoryError -> Propagation:
        return Propagation(self._owner.try_clone())

    def empty_context(self) raises OtelError -> OtelContext:
        """Allocate an empty regional `OtelContext` inside `otel.carriers`."""
        return OtelContext._empty_with_owner(self._owner)

    def clone_borrowed_context(
        self, raw_borrowed: c_size_t
    ) raises OtelError -> OtelContext:
        """Clone a borrowed native `OtelContext` pointer into this bridge's `otel.carriers` pool.
        """
        return OtelContext._from_borrowed_with_owner(self._owner, raw_borrowed)

    def memory_report(self) raises OtelError -> OtelMemoryReport:
        var raw = COtelMemoryReport.zeroed()
        var status = ffi_otel_memory_usage(self._owner.value().ptr, raw)
        if status != OTEL_OK:
            raise OtelError.from_status(status)
        return OtelMemoryReport.from_c(raw)

    def in_memory_stats(self) raises OtelError -> OtelInMemoryStats:
        var raw = COtelInMemoryStats.zeroed()
        var status = ffi_otel_in_memory_stats(self._owner.value().ptr, raw)
        if status != OTEL_OK:
            raise OtelError.from_status(status)
        return OtelInMemoryStats.from_c(raw)

    def in_memory_has_span(self, name: StaticString) -> Bool:
        var slice = COtelSlice.from_static(name)
        return ffi_otel_in_memory_has_span(self._owner.value().ptr, slice)

    def in_memory_has_metric(self, name: StaticString) -> Bool:
        var slice = COtelSlice.from_static(name)
        return ffi_otel_in_memory_has_metric(self._owner.value().ptr, slice)

    def export_stats(self) raises OtelError -> OtelExportStats:
        var raw = COtelExportStats.zeroed()
        var status = ffi_otel_export_stats(self._owner.value().ptr, raw)
        if status != OTEL_OK:
            raise OtelError.from_status(status)
        return OtelExportStats.from_c(raw)


struct OtelProviders:
    """Factory & structured lifetime scoping for prepared OpenTelemetry providers.
    """

    @staticmethod
    def demand(capacity: OtelCapacity) raises OtelError -> OtelDemand:
        return query_otel_demand(capacity)

    @staticmethod
    def prepare(
        otel_segment_allocator: RegionAllocator,
        control_memory: PreparedMemory,
        budget: OtelSegmentBudget,
        capacity: OtelCapacity,
        limits: OtelExportLimits,
        scope_name: StaticString,
        service_name: StaticString,
    ) raises OtelError -> PreparedOwnedProviders:
        """Prepare owned OpenTelemetry providers strictly inside consumer's `Region[OtelSeg]`.
        """
        assert_otel_c_abi_layouts()
        capacity.validate()
        limits.validate()
        var vtable: COtelAllocatorVTable
        try:
            vtable = _export_otel_allocator(
                otel_segment_allocator, control_memory
            )
        except err:
            raise OtelError.from_memory(err)
        var status = Int32(0)
        var raw = ffi_otel_create(
            vtable,
            COtelSegmentBudget.from_config(budget),
            COtelCapacity.from_config(capacity),
            COtelExportLimits.from_config(limits),
            COtelSlice.from_static(scope_name),
            COtelSlice.from_static(service_name),
            status,
        )
        if raw == c_size_t(0) or status != OTEL_OK:
            raise OtelError.from_status(
                status if status != OTEL_OK else OtelError.DefectCode
            )
        var ctrl_clone: PreparedMemory
        try:
            ctrl_clone = control_memory.try_clone()
        except err:
            ffi_otel_destroy(raw)
            raise OtelError.from_memory(err)
        var max_prop_wire = (
            2 * size_of[c_size_t]() * capacity.propagation_values
            + capacity.propagation_bytes
        )
        var owner_slot: SharedSlot[_OtelBridgeOwner]
        try:
            owner_slot = (
                control_memory.reserve[_OtelBridgeOwner]()
                .initialize(
                    _OtelBridgeOwner(
                        raw,
                        capacity.annotation_bytes,
                        max_prop_wire,
                        ctrl_clone^,
                    )
                )
                .share()
            )
        except err:
            ffi_otel_destroy(raw)
            raise OtelError.from_memory(err)
        return PreparedOwnedProviders(owner_slot^)

    @staticmethod
    def prepare_with_spans(
        otel_segment_allocator: RegionAllocator,
        control_memory: PreparedMemory,
        budget: OtelSegmentBudget,
        capacity: OtelCapacity,
        limits: OtelExportLimits,
        scope_name: StringSpan,
        service_name: StringSpan,
    ) raises OtelError -> PreparedOwnedProviders:
        """Prepare owned OpenTelemetry providers with runtime `StringSpan` scope/service names.
        """
        assert_otel_c_abi_layouts()
        capacity.validate()
        limits.validate()
        var vtable: COtelAllocatorVTable
        try:
            vtable = _export_otel_allocator(
                otel_segment_allocator, control_memory
            )
        except err:
            raise OtelError.from_memory(err)
        var status = Int32(0)
        var raw = ffi_otel_create(
            vtable,
            COtelSegmentBudget.from_config(budget),
            COtelCapacity.from_config(capacity),
            COtelExportLimits.from_config(limits),
            COtelSlice.from_span(scope_name.as_bytes()),
            COtelSlice.from_span(service_name.as_bytes()),
            status,
        )
        if raw == c_size_t(0) or status != OTEL_OK:
            raise OtelError.from_status(
                status if status != OTEL_OK else OtelError.DefectCode
            )
        var ctrl_clone: PreparedMemory
        try:
            ctrl_clone = control_memory.try_clone()
        except err:
            ffi_otel_destroy(raw)
            raise OtelError.from_memory(err)
        var max_prop_wire = (
            2 * size_of[c_size_t]() * capacity.propagation_values
            + capacity.propagation_bytes
        )
        var owner_slot: SharedSlot[_OtelBridgeOwner]
        try:
            owner_slot = (
                control_memory.reserve[_OtelBridgeOwner]()
                .initialize(
                    _OtelBridgeOwner(
                        raw,
                        capacity.annotation_bytes,
                        max_prop_wire,
                        ctrl_clone^,
                    )
                )
                .share()
            )
        except err:
            ffi_otel_destroy(raw)
            raise OtelError.from_memory(err)
        return PreparedOwnedProviders(owner_slot^)

    @staticmethod
    def prepare_in_memory(
        otel_segment_allocator: RegionAllocator,
        control_memory: PreparedMemory,
        budget: OtelSegmentBudget,
        capacity: OtelCapacity,
        limits: OtelExportLimits,
        scope_name: StaticString,
        service_name: StaticString,
    ) raises OtelError -> PreparedOwnedProviders:
        """Prepare in-memory OpenTelemetry providers for standalone telemetry inspection.
        """
        var adj = limits
        adj.provider_mode = OTEL_PROVIDER_IN_MEMORY
        return Self.prepare(
            otel_segment_allocator,
            control_memory,
            budget,
            capacity,
            adj,
            scope_name,
            service_name,
        )

    @staticmethod
    def prepare_noop(
        otel_segment_allocator: RegionAllocator,
        control_memory: PreparedMemory,
        budget: OtelSegmentBudget,
        capacity: OtelCapacity,
        limits: OtelExportLimits,
        scope_name: StaticString,
        service_name: StaticString,
    ) raises OtelError -> PreparedOwnedProviders:
        """Prepare noop OpenTelemetry providers strictly inside `Region[OtelSeg]`.
        """
        var adj = limits
        adj.provider_mode = OTEL_PROVIDER_NOOP
        return Self.prepare(
            otel_segment_allocator,
            control_memory,
            budget,
            capacity,
            adj,
            scope_name,
            service_name,
        )

    @staticmethod
    def prepare_export(
        otel_segment_allocator: RegionAllocator,
        control_memory: PreparedMemory,
        budget: OtelSegmentBudget,
        capacity: OtelCapacity,
        limits: OtelExportLimits,
        scope_name: StaticString,
        service_name: StaticString,
    ) raises OtelError -> PreparedOwnedProviders:
        """Prepare bounded `PreparedExport` + `CheckedProcessor` providers inside `Region[OtelSeg]`.
        """
        var adj = limits
        adj.provider_mode = OTEL_PROVIDER_PREPARED_EXPORT
        return Self.prepare(
            otel_segment_allocator,
            control_memory,
            budget,
            capacity,
            adj,
            scope_name,
            service_name,
        )

    @staticmethod
    def prepare_export_console(
        otel_segment_allocator: RegionAllocator,
        control_memory: PreparedMemory,
        budget: OtelSegmentBudget,
        capacity: OtelCapacity,
        limits: OtelExportLimits,
        scope_name: StaticString,
        service_name: StaticString,
    ) raises OtelError -> PreparedOwnedProviders:
        """Prepare bounded `PreparedExport` + `CheckedProcessor` providers streaming formatted batches from `REGION_EXPORT` to stderr.
        """
        var adj = limits
        adj.provider_mode = OTEL_PROVIDER_PREPARED_EXPORT_CONSOLE
        return Self.prepare(
            otel_segment_allocator,
            control_memory,
            budget,
            capacity,
            adj,
            scope_name,
            service_name,
        )

    @staticmethod
    def with_prepared[
        T: Movable & Deinitable,
        body: def(PreparedOwnedProviders) raises thin -> T,
    ](
        otel_segment_allocator: RegionAllocator,
        control_memory: PreparedMemory,
        budget: OtelSegmentBudget,
        capacity: OtelCapacity,
        limits: OtelExportLimits,
        mut out_report: PreparedLifecycleReport,
        scope_name: StaticString,
        service_name: StaticString,
    ) raises -> T:
        """Structured provider scope: executes `body` and ALWAYS closes providers afterward.

        Guarantees all spans/work inside `body` settle BEFORE ordered `Logs -> Traces -> Metrics`
        teardown runs on `PreparedShutdownWorkers`.
        """
        var providers = Self.prepare(
            otel_segment_allocator,
            control_memory,
            budget,
            capacity,
            limits,
            scope_name,
            service_name,
        )
        var result: Optional[T]
        try:
            result = body(providers)
        except err:
            try:
                out_report = providers.close(False)
            except:
                pass
            raise err^
        out_report = providers.close(True)
        return result.take()
