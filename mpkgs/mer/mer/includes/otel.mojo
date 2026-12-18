"""Opt-in `mer.includes.otel` module over `mpkgs/effect_otel`.

Provides:
- `mer_otel()` / `MerOtelInclude`: compile-time `MerConfig` include enabling `MER_EXT_OTEL`
  (unlocking `HasOtel`, `HasOtelMemory`, `HasTracer`, `HasLogger`, `HasMetricRecorder`, `MerOtelSeg`).
- `validate_mer_otel_budget`, `prepare_mer_otel_providers`, `prepare_mer_otel`,
  `install_mer_otel_hook`, `install_mer_otel_hook_from_backend`, `verify_mer_otel_drain_order`,
  `drain_mer_otel_providers` (explicit `force_flush` + ordered `Logs -> Traces -> Metrics` close),
  and `shutdown_mer_otel`.
"""

from std.collections import Array
from std.collections.string import StringSpan
from effect import (
    DiagnosticCapacity,
    DiagnosticOverflow,
    Diagnostics,
    LogLevel,
    Logger,
    PreparedMemory,
    RegionAllocator,
    Tracer,
)
from effect.core.capture import UnsafeAuditedCapture
from asgi import AsgiExtensions
from effect_otel import (
    OTEL_ORDER_SLOTS,
    OTEL_SIGNAL_LOGS,
    OTEL_SIGNAL_METRICS,
    OTEL_SIGNAL_NONE,
    OTEL_SIGNAL_TRACES,
    OtelAsgiHook,
    OtelBackend,
    OtelCapacity,
    OtelDemand,
    OtelError,
    OtelExportLimits,
    OtelExportStats,
    OtelLoggingAdapter,
    OtelMetricRecorder,
    OtelProviders,
    OtelSegmentBudget,
    OtelTracingAdapter,
    PreparedLifecycleReport,
    PreparedOwnedProviders,
    install_otel_hook,
    install_otel_hook_backend,
    install_otel_hook_with_span,
)
from ..config import (
    ActionEmpty,
    MER_EXT_OTEL,
    MerBudgetError,
    MerSegmentPlan,
    validate_otel_demand,
)
from ..configurator import Configurator


# ---------------------------------------------------------------------------
# 1. Compile-Time `Configurator` Include
# ---------------------------------------------------------------------------

comptime MerOtelInclude = Configurator[ActionEmpty, MER_EXT_OTEL]


def mer_otel() -> MerOtelInclude:
    """Return the opt-in `Configurator` include enabling `MER_EXT_OTEL`."""
    return MerOtelInclude()


# ---------------------------------------------------------------------------
# 2. Runtime Bundle & Drain Report Structs
# ---------------------------------------------------------------------------


struct MerOtelRuntime(Movable, UnsafeAuditedCapture):
    """Prepared OpenTelemetry providers, backend, metric recorder, and unified `Tracer`/`Logger`.
    """

    var providers: PreparedOwnedProviders
    var backend: OtelBackend
    var recorder: OtelMetricRecorder
    var tracer: Tracer[OtelTracingAdapter]
    var logger: Logger[OtelLoggingAdapter]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var providers: PreparedOwnedProviders,
        var backend: OtelBackend,
        var recorder: OtelMetricRecorder,
        var tracer: Tracer[OtelTracingAdapter],
        var logger: Logger[OtelLoggingAdapter],
    ):
        self.providers = providers^
        self.backend = backend^
        self.recorder = recorder^
        self.tracer = tracer^
        self.logger = logger^

    def into_parts(
        deinit self,
    ) -> Tuple[
        PreparedOwnedProviders,
        OtelBackend,
        OtelMetricRecorder,
        Tracer[OtelTracingAdapter],
        Logger[OtelLoggingAdapter],
    ]:
        return (
            self.providers^,
            self.backend^,
            self.recorder^,
            self.tracer^,
            self.logger^,
        )


struct MerOtelDrainReport(Copyable, Movable, UnsafeAuditedCapture):
    """Structured outcome of `drain_mer_otel_providers` (`force_flush` + `Logs -> Traces -> Metrics`).
    """

    var lifecycle: PreparedLifecycleReport
    var export_stats: OtelExportStats
    var order_valid: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var lifecycle: PreparedLifecycleReport,
        export_stats: OtelExportStats,
        order_valid: Bool,
    ):
        self.lifecycle = lifecycle^
        self.export_stats = export_stats
        self.order_valid = order_valid

    def __init__(out self, *, copy: Self):
        self.lifecycle = copy.lifecycle.copy()
        self.export_stats = copy.export_stats
        self.order_valid = copy.order_valid

    def is_clean(self) -> Bool:
        return self.lifecycle.is_clean() and self.order_valid


# ---------------------------------------------------------------------------
# 3. Internal Canonical `Logs -> Traces -> Metrics` Order Verification
# ---------------------------------------------------------------------------


def _otel_signal_rank(sig: UInt8) -> Int:
    if sig == OTEL_SIGNAL_LOGS:
        return 1
    if sig == OTEL_SIGNAL_TRACES:
        return 2
    if sig == OTEL_SIGNAL_METRICS:
        return 3
    return 0


def _is_monotonic_ltm_subsequence(
    order: Array[UInt8, OTEL_ORDER_SLOTS]
) -> Bool:
    var last_rank = 0
    var saw_none = False
    for i in range(OTEL_ORDER_SLOTS):
        var sig = order[i]
        if sig == OTEL_SIGNAL_NONE:
            saw_none = True
            continue
        if saw_none:
            return False
        var rank = _otel_signal_rank(sig)
        if rank <= last_rank:
            return False
        last_rank = rank
    return True


def verify_mer_otel_drain_order(report: PreparedLifecycleReport) -> Bool:
    """Verify canonical `Logs -> Traces -> Metrics` teardown ordering on `PreparedLifecycleReport`.
    """
    if report.shutdown_order[0] != OTEL_SIGNAL_NONE:
        return (
            report.shutdown_order[0] == OTEL_SIGNAL_LOGS
            and report.shutdown_order[1] == OTEL_SIGNAL_TRACES
            and report.shutdown_order[2] == OTEL_SIGNAL_METRICS
            and report.shutdown_order[3] == OTEL_SIGNAL_NONE
        )
    return _is_monotonic_ltm_subsequence(report.flush_order)


# ---------------------------------------------------------------------------
# 4. Runtime Budget Validation, Prepare, Hook & Ordered Drain Helpers
# ---------------------------------------------------------------------------


def validate_mer_otel_budget(
    plan: MerSegmentPlan,
    capacity: OtelCapacity,
) raises MerBudgetError -> OtelDemand:
    """Validate `plan`'s `MerOtelSeg` bytes & alignment against exact `query_otel_demand`.
    """
    return validate_otel_demand(plan, capacity)


def prepare_mer_otel_providers(
    otel_alloc: RegionAllocator,
    control_mem: PreparedMemory,
    budget: OtelSegmentBudget,
    capacity: OtelCapacity,
    limits: OtelExportLimits,
    scope_name: StaticString,
    service_name: StaticString,
) raises OtelError -> PreparedOwnedProviders:
    """Prepare `PreparedOwnedProviders` strictly inside `otel_alloc` honoring `limits.provider_mode`.
    """
    return OtelProviders.prepare(
        otel_alloc,
        control_mem,
        budget,
        capacity,
        limits,
        scope_name,
        service_name,
    )


def prepare_mer_otel_providers_str(
    otel_alloc: RegionAllocator,
    control_mem: PreparedMemory,
    budget: OtelSegmentBudget,
    capacity: OtelCapacity,
    limits: OtelExportLimits,
    scope_name: StringSpan,
    service_name: StringSpan,
) raises OtelError -> PreparedOwnedProviders:
    """Prepare `PreparedOwnedProviders` with runtime `StringSpan` scope and service names.
    """
    return OtelProviders.prepare_with_spans(
        otel_alloc,
        control_mem,
        budget,
        capacity,
        limits,
        scope_name,
        service_name,
    )


def prepare_mer_otel(
    otel_alloc: RegionAllocator,
    control_mem: PreparedMemory,
    diagnostics_storage: PreparedMemory,
    budget: OtelSegmentBudget,
    capacity: OtelCapacity,
    limits: OtelExportLimits,
    scope_name: StaticString,
    service_name: StaticString,
    diag_capacity: DiagnosticCapacity,
    diag_overflow: DiagnosticOverflow,
    min_log_level: LogLevel,
) raises OtelError -> MerOtelRuntime:
    """Prepare full OpenTelemetry providers, backend, metric recorder, `Tracer`, and `Logger`.
    """
    var providers = prepare_mer_otel_providers(
        otel_alloc,
        control_mem,
        budget,
        capacity,
        limits,
        scope_name,
        service_name,
    )
    try:
        var backend = OtelBackend.from_providers(providers)
        var recorder = backend.metric_recorder()
        var diag = Diagnostics(
            diag_capacity, diag_overflow, control_mem, diagnostics_storage
        )
        var tracer = backend.tracer(diag.try_clone(), control_mem)
        var logger = backend.logger(min_log_level, diag^, control_mem)
        return MerOtelRuntime(providers^, backend^, recorder^, tracer^, logger^)
    except mem_err:
        _ = providers^
        raise OtelError.from_memory(mem_err)


def install_mer_otel_hook(
    extensions: AsgiExtensions,
    providers: PreparedOwnedProviders,
    span_prefix: StaticString,
    emit_completion_logs: Bool,
) raises OtelError -> OtelAsgiHook:
    """Install Layer-1 `effect_otel::server::RequestHooks` onto `AsgiExtensions`.
    """
    return install_otel_hook(
        extensions, providers, span_prefix, emit_completion_logs
    )


def install_mer_otel_hook_str(
    extensions: AsgiExtensions,
    providers: PreparedOwnedProviders,
    span_prefix: StringSpan,
    emit_completion_logs: Bool,
) raises OtelError -> OtelAsgiHook:
    """Install Layer-1 `effect_otel::server::RequestHooks` onto `AsgiExtensions` with runtime `StringSpan`.
    """
    return install_otel_hook_with_span(
        extensions, providers, span_prefix, emit_completion_logs
    )


def install_mer_otel_hook_from_backend(
    extensions: AsgiExtensions,
    backend: OtelBackend,
    span_prefix: StaticString,
    emit_completion_logs: Bool,
) raises OtelError -> OtelAsgiHook:
    """Install Layer-1 `effect_otel::server::RequestHooks` onto `AsgiExtensions` from `OtelBackend`.
    """
    return install_otel_hook_backend(
        extensions, backend, span_prefix, emit_completion_logs
    )


def drain_mer_otel_providers(
    providers: PreparedOwnedProviders,
    flush_before_close: Bool = True,
    fail_if_active_spans: Bool = True,
) raises OtelError -> MerOtelDrainReport:
    """Execute explicit `force_flush` + ordered `Logs -> Traces -> Metrics` provider shutdown.

    Raises `OtelError.from_status(OtelError.LifecycleClose)` if shutdown is unclean or
    violates canonical `Logs -> Traces -> Metrics` ordering.
    """
    if flush_before_close:
        providers.flush()
    var lifecycle = providers.close(fail_if_active_spans)
    var exp_stats = providers.export_stats()
    var order_valid = verify_mer_otel_drain_order(lifecycle)
    if not lifecycle.is_clean() or not order_valid:
        raise OtelError.from_status(OtelError.LifecycleClose)
    return MerOtelDrainReport(lifecycle^, exp_stats, order_valid)


def shutdown_mer_otel(
    var runtime: MerOtelRuntime,
    flush_before_close: Bool = True,
    fail_if_active_spans: Bool = True,
) raises OtelError -> MerOtelDrainReport:
    """Drain `MerOtelRuntime` (`force_flush` + `Logs -> Traces -> Metrics`) and drop handles in order.
    """
    var providers, backend, recorder, tracer, logger = runtime^.into_parts()
    _ = logger^
    _ = tracer^
    _ = recorder^
    _ = backend^
    var report = drain_mer_otel_providers(
        providers,
        flush_before_close=flush_before_close,
        fail_if_active_spans=fail_if_active_spans,
    )
    _ = providers^
    return report^
