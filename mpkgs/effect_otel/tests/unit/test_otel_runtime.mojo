"""Compiled standalone runtime tests for `mpkgs/effect_otel` (zero HTTP/ASGI/Tokio).

Verifies:
1. Compile-time C-ABI layout locks, `StaticOtelCapacity`, `StaticBatchLimits`, `StaticMetricSpec`
2. Exact `query_otel_demand` calculation & undersized `Region[OtelSeg]` refusal without touching sibling segment
3. W3C `traceparent` + `baggage` `extract_w3c` / `inject_w3c` & `OtelContext.with_baggage` / `baggage_get`
4. `Otel` `Effect[A, E, R]` combinators (`envelope`, `span`, `with_baggage`, `current_context`,
   `tag*`, `attribute`, `event*`, `link`, `status`, `log`, `record_metric`, `count`)
5. Genuine `effect.Tracer[OtelTracingAdapter]` + `effect.Logger[OtelLoggingAdapter]` via `effect.with_span` + `effect.log`
6. Genuine `OtelMetricRecorder` conforming to `effect.MetricRecorder` + all 9 `NativeInstrumentKind` variants
   and `LatencyUnit` precision checks
7. `OtelProviders.with_prepared` structured scope & ordered `Logs -> Traces -> Metrics` flush + shutdown
8. `OtelProviders.prepare_export` (`PreparedExport` + `CheckedProcessor` oversized discard + drain)
9. Zero active slots across every consumer segment after teardown!
"""

from std.collections import Array, Dict, List
from std.testing import assert_equal, assert_false, assert_true
from effect import (
    Defect,
    DiagnosticCapacity,
    DiagnosticOverflow,
    Diagnostics,
    Duration,
    Effect,
    EffectConstruction,
    Exit,
    FailurePolicy,
    Finalization,
    GaugeValue,
    HasClock,
    HasLogger,
    HasMemory,
    HasMetricRecorder,
    HasTracer,
    LogLevel,
    Logger,
    MemoryError,
    MemoryPlan,
    MetricDescriptor,
    MetricDomain,
    MetricKind,
    MetricLabels,
    MetricName,
    MetricRecorder,
    MetricSample,
    MetricValue,
    Partition,
    PreparedMemory,
    PreparedTraceCapacity,
    PreparedTracePool,
    ProviderFailure,
    Refusal,
    RegionAllocator,
    RegionKey,
    SharedSlot,
    SpanFinish,
    SpanOutcome,
    TelemetryText,
    TestClock,
    TraceContext,
    Tracer,
    log as effect_log,
    with_span as effect_with_span,
)
from effect.core.capture import UnsafeAuditedCapture
from effect_otel import (
    LATENCY_UNIT_MILLISECONDS,
    LATENCY_UNIT_NANOSECONDS,
    LATENCY_UNIT_NONE,
    NATIVE_COUNTER_F64,
    NATIVE_COUNTER_U64,
    NATIVE_GAUGE_F64,
    NATIVE_GAUGE_I64,
    NATIVE_GAUGE_U64,
    NATIVE_HISTOGRAM_F64,
    NATIVE_HISTOGRAM_U64,
    NATIVE_UP_DOWN_COUNTER_F64,
    NATIVE_UP_DOWN_COUNTER_I64,
    OTEL_LOG_ROUTING_EFFECT_ONLY,
    OTEL_MIN_CONTROL_FRAMES,
    OTEL_PROVIDER_IN_MEMORY,
    OTEL_PROVIDER_PREPARED_EXPORT,
    OTEL_SIGNAL_LOGS,
    OTEL_SIGNAL_METRICS,
    OTEL_SIGNAL_NONE,
    OTEL_SIGNAL_TRACES,
    OTEL_SPAN_CLIENT,
    OTEL_SPAN_LEVEL_ERROR,
    OTEL_SPAN_LEVEL_INFO,
    OTEL_SPAN_LEVEL_TRACE,
    OTEL_SPAN_SERVER,
    OTEL_TEMPORALITY_CUMULATIVE,
    BaggageEntry,
    ComptimeDemand,
    ExportOutcome,
    HasOtel,
    HasOtelMemory,
    HeaderPair,
    MetricDefinitionSpec,
    MetricKind as OtelMetricKind,
    Otel,
    OtelAttribute,
    OtelBackend,
    OtelBatchLimits,
    OtelCapacity,
    OtelContext,
    OtelDemand,
    OtelError,
    OtelErrorKind,
    OtelExportLimits,
    OtelLink,
    OtelLoggingAdapter,
    OtelMetricRecorder,
    OtelProviders,
    OtelSegmentBudget,
    OtelSpanId,
    OtelSpanOptions,
    OtelSpanStatus,
    OtelTracingAdapter,
    PreparedLifecycleReport,
    PreparedOtelTracingAdapter,
    PreparedOwnedProviders,
    StaticBatchLimits,
    StaticMetricSpec,
    StaticOtelCapacity,
    TraceId,
    assert_otel_c_abi_layouts,
    comptime_query_otel_demand,
    extract_w3c,
    inject_w3c,
    query_otel_demand,
)


struct _OtelSeg:
    pass


struct _ControlSeg:
    pass


struct _WorkSeg:
    pass


struct _SiblingSeg:
    pass


struct _TraceSlotsSeg:
    pass


struct _TraceBackingSeg:
    pass


struct _ObservedOtel(Movable, UnsafeAuditedCapture):
    var captured_trace_hex: String
    var captured_baggage: String
    var inner_active_spans: Int

    @staticmethod
    def audit_capture():
        pass

    def __init__(out self):
        self.captured_trace_hex = String("")
        self.captured_baggage = String("")
        self.inner_active_spans = 0


struct _OtelEnv(
    HasClock,
    HasLogger,
    HasMemory,
    HasMetricRecorder,
    HasOtel,
    HasOtelMemory,
    HasTracer,
    UnsafeAuditedCapture,
):
    comptime TracerType = Tracer[OtelTracingAdapter]
    comptime LoggerType = Logger[OtelLoggingAdapter]
    comptime ClockType = TestClock
    comptime Recorder = OtelMetricRecorder

    var work: PreparedMemory
    var controls: PreparedMemory
    var otel_alloc: RegionAllocator
    var otel_backend: OtelBackend
    var tracer_svc: Tracer[OtelTracingAdapter]
    var logger_svc: Logger[OtelLoggingAdapter]
    var recorder_svc: OtelMetricRecorder
    var monotonic: TestClock
    var observed: SharedSlot[_ObservedOtel]

    @staticmethod
    def audit_capture():
        pass

    def __init__(
        out self,
        var work: PreparedMemory,
        var controls: PreparedMemory,
        var otel_alloc: RegionAllocator,
        var otel_backend: OtelBackend,
        var tracer_svc: Tracer[OtelTracingAdapter],
        var logger_svc: Logger[OtelLoggingAdapter],
        var recorder_svc: OtelMetricRecorder,
        var monotonic: TestClock,
        var observed: SharedSlot[_ObservedOtel],
    ):
        self.work = work^
        self.controls = controls^
        self.otel_alloc = otel_alloc^
        self.otel_backend = otel_backend^
        self.tracer_svc = tracer_svc^
        self.logger_svc = logger_svc^
        self.recorder_svc = recorder_svc^
        self.monotonic = monotonic^
        self.observed = observed^

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.work

    def otel_segment_allocator(ref self) -> ref[self] RegionAllocator:
        return self.otel_alloc

    def otel_control_memory(ref self) -> ref[self] PreparedMemory:
        return self.controls

    def otel(ref self) -> ref[self] OtelBackend:
        return self.otel_backend

    def tracer(ref self) -> ref[self] Self.TracerType:
        return self.tracer_svc

    def logger(ref self) -> ref[self] Self.LoggerType:
        return self.logger_svc

    def clock(ref self) -> ref[self] Self.ClockType:
        return self.monotonic

    def metric_recorder(ref self) -> ref[self] Self.Recorder:
        return self.recorder_svc


@fieldwise_init
struct _OtelPolicy(FailurePolicy):
    comptime E = OtelError

    def refusal(self, var reason: Refusal) -> OtelError:
        return OtelError.from_refusal(reason)

    def interruption(self) -> OtelError:
        return OtelError.defect()

    def provider_failure(self, reason: ProviderFailure) -> OtelError:
        return OtelError.defect()

    def defect(self, var reason: Defect) -> OtelError:
        return OtelError.defect()

    def finalization(self, var reason: Finalization[OtelError]) -> OtelError:
        return OtelError.defect()


def _on_mem(err: MemoryError) -> OtelError:
    return OtelError.from_memory(err)


def _test_capacity() -> OtelCapacity:
    var static_cap = StaticOtelCapacity[
        spans=16,
        name_bytes=128,
        annotations=8,
        annotation_bytes=512,
        signal_records=8,
        signal_record_bytes=8192,
        event_name_bytes=128,
        signal_attributes=16,
        signal_links=4,
        metric_descriptors=20,
        metric_series_per_descriptor=8,
        metric_drafts=4,
        metric_labels_per_series=8,
        metric_label_bytes_per_series=512,
        propagation_carriers=4,
        propagation_fields=16,
        propagation_values=32,
        propagation_bytes=2048,
        export_batches=4,
        export_bytes_per_batch=4096,
        controls_frames=32,
        diagnostic_entries=16,
        diagnostic_message_bytes=256,
        diagnostic_snapshots=2,
        lifecycle_additional_observers=2,
        shutdown_workers=1,
        shutdown_panic_bytes=256,
        shutdown_worker_stack_bytes=1024 * 1024,
        parker_slots=4,
        run_frame_size=4096,
        blocking_queue_capacity=4,
        blocking_workers=1,
        context_slots=16,
    ]()
    return static_cap.to_capacity()


def _test_limits(provider_mode: UInt8) -> OtelExportLimits:
    var trace_batch = StaticBatchLimits[32, 8, 4096, 100]().to_limits()
    var log_batch = StaticBatchLimits[32, 8, 2048, 100]().to_limits()
    return OtelExportLimits(
        traces=trace_batch,
        logs=log_batch,
        metric_interval_ms=UInt64(60_000),
        shutdown_budget_ms=UInt64(5_000),
        max_export_timeout_ms=UInt64(5_000),
        native_access=32,
        metric_series_limit=64,
        metrics_per_export=32,
        max_concurrent_exports=1,
        max_events_per_span=UInt32(64),
        max_attributes_per_span=UInt32(64),
        max_links_per_span=UInt32(16),
        max_attributes_per_event=UInt32(32),
        max_attributes_per_link=UInt32(32),
        log_nesting=UInt8(4),
        temporality=OTEL_TEMPORALITY_CUMULATIVE,
        log_routing=OTEL_LOG_ROUTING_EFFECT_ONLY,
        flush_before_shutdown=True,
        provider_mode=provider_mode,
        span_level=OTEL_SPAN_LEVEL_INFO,
    )


def _budget_from_demand(d: OtelDemand) -> OtelSegmentBudget:
    var signals = d.min_signals_bytes + 64 * 1024
    var metrics = d.min_metrics_bytes + 64 * 1024
    var carriers = d.min_carriers_bytes + 32 * 1024
    var export_b = d.min_export_bytes + 32 * 1024
    var lifecycle = d.min_lifecycle_bytes + 128 * 1024
    var shutdown = d.min_shutdown_bytes + 64 * 1024
    var total = (
        signals
        + metrics
        + carriers
        + export_b
        + lifecycle
        + shutdown
        + 128 * 1024
    )
    return OtelSegmentBudget(
        total_segment_bytes=total,
        alignment=max(64, d.required_alignment),
        signals_bytes=signals,
        metrics_bytes=metrics,
        carriers_bytes=carriers,
        export_bytes=export_b,
        lifecycle_bytes=lifecycle,
        shutdown_bytes=shutdown,
    )


def _record_via_generic_trait[
    R: MetricRecorder
](recorder: R, sample: MetricSample) raises R.Error:
    recorder.record(sample)


def _test_config_validation() raises:
    var cap = _test_capacity()
    cap.validate()

    var low_frames = cap
    low_frames.controls_frames = OTEL_MIN_CONTROL_FRAMES - 1
    var rejected_frames = False
    try:
        low_frames.validate()
    except err:
        rejected_frames = err.code == OtelError.Invalid
    assert_true(rejected_frames)

    var zero_ctx = cap
    zero_ctx.context_slots = 0
    var rejected_ctx = False
    try:
        zero_ctx.validate()
    except err:
        rejected_ctx = err.code == OtelError.Invalid
    assert_true(rejected_ctx)

    var zero_snaps = cap
    zero_snaps.diagnostic_snapshots = 0
    var rejected_snaps = False
    try:
        zero_snaps.validate()
    except err:
        rejected_snaps = err.code == OtelError.Invalid
    assert_true(rejected_snaps)

    var limits = _test_limits(OTEL_PROVIDER_IN_MEMORY)
    limits.validate()

    var bad_lvl_zero = limits
    bad_lvl_zero.span_level = UInt8(0)
    var rejected_lvl_zero = False
    try:
        bad_lvl_zero.validate()
    except err:
        rejected_lvl_zero = err.code == OtelError.Config
    assert_true(rejected_lvl_zero)

    var bad_lvl_hi = limits
    bad_lvl_hi.span_level = OTEL_SPAN_LEVEL_ERROR + UInt8(1)
    var rejected_lvl_hi = False
    try:
        bad_lvl_hi.validate()
    except err:
        rejected_lvl_hi = err.code == OtelError.Config
    assert_true(rejected_lvl_hi)

    var bad_timeout = limits
    bad_timeout.max_export_timeout_ms = UInt64(0)
    var rejected_timeout = False
    try:
        bad_timeout.validate()
    except err:
        rejected_timeout = err.code == OtelError.ExportConfigBatch
    assert_true(rejected_timeout)

    var bad_conc = limits
    bad_conc.max_concurrent_exports = 0
    var rejected_conc = False
    try:
        bad_conc.validate()
    except err:
        rejected_conc = err.code == OtelError.ExportConfigBatch
    assert_true(rejected_conc)

    var trace_lvl = limits
    trace_lvl.span_level = OTEL_SPAN_LEVEL_TRACE
    trace_lvl.validate()


def _test_undersized_refusal_and_sibling_isolation() raises:
    var cap = _test_capacity()
    var demand = query_otel_demand(cap)
    assert_true(demand.min_total_bytes > 0)
    assert_true(demand.min_signals_bytes > 0)
    assert_true(demand.min_metrics_bytes > 0)
    assert_true(demand.min_carriers_bytes > 0)
    assert_true(demand.min_export_bytes > 0)
    assert_true(demand.min_lifecycle_bytes > 0)
    assert_true(demand.min_shutdown_bytes > 0)

    var bad_budget = OtelSegmentBudget(
        total_segment_bytes=128,
        alignment=64,
        signals_bytes=16,
        metrics_bytes=16,
        carriers_bytes=16,
        export_bytes=16,
        lifecycle_bytes=16,
        shutdown_bytes=16,
    )
    assert_true(Bool(demand.validate_budget(bad_budget)))

    var align = max(64, demand.required_alignment)
    var plan = MemoryPlan(2 * 1024 * 1024, alignment=align)
    var otel_reg = plan.partition(Partition[_OtelSeg](1, 4096, alignment=align))
    var ctrl_reg = plan.partition(
        Partition[_ControlSeg](64, 1024, alignment=64)
    )
    var sibling_reg = plan.partition(
        Partition[_SiblingSeg](8, 256, alignment=64)
    )
    var sealed = plan^.seal()

    var otel_mem = otel_reg.select(RegionKey[_OtelSeg]()).try_clone()
    var ctrl_mem = ctrl_reg.select(RegionKey[_ControlSeg]()).try_clone()
    var sibling_mem = sibling_reg.select(RegionKey[_SiblingSeg]()).try_clone()

    # Reserve a live object in the sibling segment to prove isolation.
    var sib_lease = sibling_mem.reserve[UInt64]().initialize(UInt64(0xCAFE))
    var otel_alloc = RegionAllocator(otel_mem)

    var refused = False
    try:
        var _bad = OtelProviders.prepare_in_memory(
            otel_alloc,
            ctrl_mem,
            bad_budget,
            cap,
            _test_limits(OTEL_PROVIDER_IN_MEMORY),
            scope_name="refusal.scope",
            service_name="refusal.svc",
        )
        _ = _bad^
    except err:
        refused = err.is_memory() or err.code == OtelError.Config
    assert_true(refused)

    # Sibling segment untouched, OTel & control segments at 0 active slots!
    assert_equal(sib_lease.value(), UInt64(0xCAFE))
    assert_equal(otel_mem.usage().active, 0)
    assert_equal(ctrl_mem.usage().active, 0)
    _ = sib_lease^
    assert_equal(sibling_mem.usage().active, 0)
    _ = sealed^


def _observe_inner(
    cap: Int, var ctx: OtelContext, mut env: _OtelEnv
) -> Effect[Int, OtelError, _OtelEnv]:
    var c: EffectConstruction[OtelError, _OtelEnv]
    try:
        c = EffectConstruction[OtelError, _OtelEnv](
            env.memory().try_clone(), _on_mem
        )
    except err:
        return Effect[Int, OtelError, _OtelEnv].refused(err^, _on_mem)
    try:
        var sc = ctx.inspect()
        var ptr = env.observed._unsafe_mut_pointer()
        ptr[].captured_trace_hex = sc.trace_id.to_hex()
        ptr[].inner_active_spans = env.otel().active_spans()
        var bag = ctx.baggage_get("tenant")
        if bag:
            ptr[].captured_baggage = bag.value()
    except:
        pass
    return Effect[Int, OtelError, _OtelEnv].succeed[_on_mem](42, c.memory())


def _step_tag_and_observe(
    cap: Int, var ignored: NoneType, mut env: _OtelEnv
) -> Effect[Int, OtelError, _OtelEnv]:
    var c: EffectConstruction[OtelError, _OtelEnv]
    try:
        c = EffectConstruction[OtelError, _OtelEnv](
            env.memory().try_clone(), _on_mem
        )
    except err:
        return Effect[Int, OtelError, _OtelEnv].refused(err^, _on_mem)

    var ev_attrs = List[OtelAttribute]()
    ev_attrs.append(OtelAttribute.i64_attr("items", Int64(3)))
    var link_tid = TraceId.zero()
    var link_sid = OtelSpanId.zero()
    try:
        link_tid = TraceId.from_hex("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
        link_sid = OtelSpanId.from_hex("bbbbbbbbbbbbbbbb")
    except:
        pass
    var link_val = OtelLink(link_tid, link_sid, UInt8(1), True)
    var count_labels = List[HeaderPair]()
    count_labels.append(HeaderPair(String("route"), String("checkout")))

    var seq1 = (
        Otel.tag[OtelError, _OtelEnv, _on_mem](
            String("order.id"), String("ord-901"), env.work
        )
        .flat_map_with_storage[Int, NoneType, _then_tag_bool](c, 0)
        .flat_map_with_storage[Int, NoneType, _then_tag_int](c, 0)
        .flat_map_with_storage[Int, NoneType, _then_tag_num](c, 0)
    )
    var with_ev = seq1^.flat_map_with_storage[
        List[OtelAttribute], NoneType, _then_event_with
    ](c, ev_attrs^)
    var with_link = with_ev^.flat_map_with_storage[
        OtelLink, NoneType, _then_link
    ](c, link_val^)
    var with_st = with_link^.flat_map_with_storage[
        Int, NoneType, _then_status_ok
    ](c, 0)
    var with_log = with_st^.flat_map_with_storage[Int, NoneType, _then_log](
        c, 0
    )
    var with_cnt = with_log^.flat_map_with_storage[
        List[HeaderPair], NoneType, _then_count
    ](c, count_labels^)
    var with_cur = with_cnt^.flat_map_with_storage[
        Int, OtelContext, _then_current_ctx
    ](c, 0)
    return with_cur^.flat_map_with_storage[Int, Int, _observe_inner](c, 0)


def _then_tag_bool(
    cap: Int, var ignored: NoneType, mut env: _OtelEnv
) -> Effect[NoneType, OtelError, _OtelEnv]:
    return Otel.tag_bool[OtelError, _OtelEnv, _on_mem](
        String("order.paid"), True, env.work
    )


def _then_tag_int(
    cap: Int, var ignored: NoneType, mut env: _OtelEnv
) -> Effect[NoneType, OtelError, _OtelEnv]:
    return Otel.tag_int[OtelError, _OtelEnv, _on_mem](
        String("order.cents"), Int64(1450), env.work
    )


def _then_tag_num(
    cap: Int, var ignored: NoneType, mut env: _OtelEnv
) -> Effect[NoneType, OtelError, _OtelEnv]:
    return Otel.tag_number[OtelError, _OtelEnv, _on_mem](
        String("order.tax"), Float64(1.15), env.work
    )


def _then_event_with(
    cap: List[OtelAttribute], var ignored: NoneType, mut env: _OtelEnv
) -> Effect[NoneType, OtelError, _OtelEnv]:
    var attrs = List[OtelAttribute]()
    for i in range(len(cap)):
        attrs.append(cap[i].copy())
    return Otel.event_with[OtelError, _OtelEnv, _on_mem](
        String("order.validated"), attrs^, env.work
    )


def _then_link(
    cap: OtelLink, var ignored: NoneType, mut env: _OtelEnv
) -> Effect[NoneType, OtelError, _OtelEnv]:
    return Otel.link[OtelError, _OtelEnv, _on_mem](cap.copy(), env.work)


def _then_status_ok(
    cap: Int, var ignored: NoneType, mut env: _OtelEnv
) -> Effect[NoneType, OtelError, _OtelEnv]:
    return Otel.status[OtelError, _OtelEnv, _on_mem](
        OtelSpanStatus.ok(), env.work
    )


def _then_log(
    cap: Int, var ignored: NoneType, mut env: _OtelEnv
) -> Effect[NoneType, OtelError, _OtelEnv]:
    return Otel.log[OtelError, _OtelEnv, _on_mem](
        LogLevel.info, String("order processed cleanly"), env.work
    )


def _then_count(
    cap: List[HeaderPair], var ignored: NoneType, mut env: _OtelEnv
) -> Effect[NoneType, OtelError, _OtelEnv]:
    var labels = List[HeaderPair]()
    for i in range(len(cap)):
        labels.append(cap[i].copy())
    return Otel.count[OtelError, _OtelEnv, _on_mem](
        "orders.effect_count", UInt64(2), labels^, env.work
    )


def _then_current_ctx(
    cap: Int, var ignored: NoneType, mut env: _OtelEnv
) -> Effect[OtelContext, OtelError, _OtelEnv]:
    return Otel.current_context[OtelError, _OtelEnv, _on_mem](env.work)


def _test_full_in_memory_runtime() raises:
    var cap = _test_capacity()
    var demand = query_otel_demand(cap)
    var budget = _budget_from_demand(demand)

    var seg_cap = budget.total_segment_bytes + 256 * 1024
    var plan = MemoryPlan(
        seg_cap + 16 * 1024 * 1024, alignment=budget.alignment
    )
    var otel_reg = plan.partition(
        Partition[_OtelSeg](1, seg_cap, alignment=budget.alignment)
    )
    var ctrl_reg = plan.partition(
        Partition[_ControlSeg](256, 2048, alignment=64)
    )
    var work_reg = plan.partition(Partition[_WorkSeg](1024, 4096, alignment=64))
    var sealed = plan^.seal()

    var otel_mem = otel_reg.select(RegionKey[_OtelSeg]()).try_clone()
    var ctrl_mem = ctrl_reg.select(RegionKey[_ControlSeg]()).try_clone()
    var work_mem = work_reg.select(RegionKey[_WorkSeg]()).try_clone()

    var otel_alloc = RegionAllocator(otel_mem)
    var providers = OtelProviders.prepare_in_memory(
        otel_alloc,
        ctrl_mem,
        budget,
        cap,
        _test_limits(OTEL_PROVIDER_IN_MEMORY),
        scope_name="mandrill.mojo.otel",
        service_name="mojo-cafe",
    )
    assert_true(providers.is_open())

    # 0. Regional empty context allocation and teardown on providers & backend.
    var empty_p = providers.empty_context()
    assert_false(empty_p.inspect().is_valid)
    _ = empty_p^

    # 1. W3C traceparent + baggage extract -> with_baggage -> inject round-trip.
    var prop = providers.propagation()
    var incoming = List[HeaderPair]()
    incoming.append(
        HeaderPair(
            String("traceparent"),
            String("00-0123456789abcdef0123456789abcdef-1111222233334444-01"),
        )
    )
    incoming.append(HeaderPair(String("baggage"), String("tenant=roastery")))
    var extracted = extract_w3c(prop, incoming)
    var ext_sc = extracted.inspect()
    assert_true(ext_sc.is_valid)
    assert_true(ext_sc.is_sampled())
    assert_equal(ext_sc.trace_id.to_hex(), "0123456789abcdef0123456789abcdef")
    assert_equal(ext_sc.span_id.to_hex(), "1111222233334444")
    var t_bag = extracted.baggage_get("tenant")
    assert_true(Bool(t_bag))
    assert_equal(t_bag.value(), "roastery")

    var enriched = extracted.with_baggage_entry(String("tier"), String("gold"))
    var out_headers = inject_w3c(prop, enriched)
    var saw_tp = False
    var saw_bag = False
    for i in range(len(out_headers)):
        if (
            out_headers[i].name == "traceparent"
            and out_headers[i].value
            == "00-0123456789abcdef0123456789abcdef-1111222233334444-01"
        ):
            saw_tp = True
        if (
            out_headers[i].name == "baggage"
            and "tenant=roastery" in out_headers[i].value
            and "tier=gold" in out_headers[i].value
        ):
            saw_bag = True
    assert_true(saw_tp)
    assert_true(saw_bag)

    # 2. Construct OtelBackend, Tracer[OtelTracingAdapter], Logger[OtelLoggingAdapter], OtelMetricRecorder.
    var backend = OtelBackend.from_providers(providers)
    var empty_b = backend.empty_context()
    assert_false(empty_b.inspect().is_valid)
    _ = empty_b^
    var diag1 = Diagnostics(
        DiagnosticCapacity.bounded(16),
        DiagnosticOverflow.discard_oldest,
        ctrl_mem,
        work_mem,
    )
    var diag2 = Diagnostics(
        DiagnosticCapacity.bounded(16),
        DiagnosticOverflow.discard_oldest,
        ctrl_mem,
        work_mem,
    )
    var tracer = backend.tracer(diag1^, ctrl_mem)
    var logger = backend.logger(LogLevel.debug, diag2^, ctrl_mem)
    var recorder = backend.metric_recorder()

    # 3. Compile-time validated StaticMetricSpec + effect.MetricRecorder conformance + all 9 native kinds.
    var lat_spec = StaticMetricSpec[
        "orders.wait_ms",
        NATIVE_HISTOGRAM_U64,
        "ms",
        LATENCY_UNIT_MILLISECONDS,
    ]()
    recorder.register_static(lat_spec)

    # Record via generic `effect.MetricRecorder` trait!
    var c_labels_dict = Dict[String, String]()
    c_labels_dict[String("shop")] = String("flagship")
    var c_sample = MetricSample(
        MetricDescriptor(
            MetricName(String("orders.placed"), work_mem),
            MetricKind.counter,
            MetricDomain.general,
        ),
        MetricLabels(c_labels_dict^, work_mem),
        MetricValue.counter(UInt64(5)),
    )
    _record_via_generic_trait(recorder, c_sample)

    var g_int_dict = Dict[String, String]()
    var g_int_sample = MetricSample(
        MetricDescriptor(
            MetricName(String("orders.queue_depth"), work_mem),
            MetricKind.gauge,
            MetricDomain.queue,
        ),
        MetricLabels(g_int_dict^, work_mem),
        MetricValue.gauge(GaugeValue.integer_value(Int128(7))),
    )
    _record_via_generic_trait(recorder, g_int_sample)

    var g_flt_dict = Dict[String, String]()
    var g_flt_sample = MetricSample(
        MetricDescriptor(
            MetricName(String("orders.temp_c"), work_mem),
            MetricKind.gauge,
            MetricDomain.general,
        ),
        MetricLabels(g_flt_dict^, work_mem),
        MetricValue.gauge(GaugeValue.floating(Float64(93.5))),
    )
    _record_via_generic_trait(recorder, g_flt_sample)

    # Exact millisecond latency (5_000_000 ns == 5 ms) succeeds; sub-ms (1_500_000 ns) refuses MetricPrecisionLoss!
    var lat_ok_dict = Dict[String, String]()
    var lat_ok = MetricSample(
        MetricDescriptor(
            MetricName(String("orders.wait_ms"), work_mem),
            MetricKind.latency,
            MetricDomain.commit,
        ),
        MetricLabels(lat_ok_dict^, work_mem),
        MetricValue.latency(Duration.from_milliseconds(5)),
    )
    _record_via_generic_trait(recorder, lat_ok)

    var lat_loss_dict = Dict[String, String]()
    var lat_loss = MetricSample(
        MetricDescriptor(
            MetricName(String("orders.wait_ms"), work_mem),
            MetricKind.latency,
            MetricDomain.commit,
        ),
        MetricLabels(lat_loss_dict^, work_mem),
        MetricValue.latency(Duration.from_nanoseconds(1_500_000)),
    )
    var precision_refused = False
    try:
        recorder.record(lat_loss)
    except err:
        precision_refused = err.code == OtelError.MetricPrecisionLoss
    assert_true(precision_refused)

    # Exercise all 9 `NativeInstrumentKind` variants explicitly!
    var n_c_u64 = StaticMetricSpec[
        "native.c_u64", NATIVE_COUNTER_U64
    ]().to_spec()
    var n_c_f64 = StaticMetricSpec[
        "native.c_f64", NATIVE_COUNTER_F64
    ]().to_spec()
    var n_ud_i64 = StaticMetricSpec[
        "native.ud_i64", NATIVE_UP_DOWN_COUNTER_I64
    ]().to_spec()
    var n_ud_f64 = StaticMetricSpec[
        "native.ud_f64", NATIVE_UP_DOWN_COUNTER_F64
    ]().to_spec()
    var n_g_u64 = StaticMetricSpec["native.g_u64", NATIVE_GAUGE_U64]().to_spec()
    var n_g_i64 = StaticMetricSpec["native.g_i64", NATIVE_GAUGE_I64]().to_spec()
    var n_g_f64 = StaticMetricSpec["native.g_f64", NATIVE_GAUGE_F64]().to_spec()
    var n_h_u64 = StaticMetricSpec[
        "native.h_u64", NATIVE_HISTOGRAM_U64, "ns", LATENCY_UNIT_NANOSECONDS
    ]().to_spec()
    var n_h_f64 = StaticMetricSpec[
        "native.h_f64", NATIVE_HISTOGRAM_F64, "s", LATENCY_UNIT_NONE
    ]().to_spec()

    recorder.record_native_u64(n_c_u64, UInt64(3))
    recorder.record_native_f64(n_c_f64, Float64(2.5))
    recorder.record_native_i64(n_ud_i64, Int64(-4))
    recorder.record_native_f64(n_ud_f64, Float64(-1.25))
    recorder.record_native_u64(n_g_u64, UInt64(19))
    recorder.record_native_i64(n_g_i64, Int64(-9))
    recorder.record_native_f64(n_g_f64, Float64(3.14))
    recorder.record_native_u64(n_h_u64, UInt64(500))
    recorder.record_native_f64(n_h_f64, Float64(0.025))

    # 4. Run `Otel.envelope` -> `Otel.span` -> `Otel.tag*/event_with/link/status/log/count/current_context` Effect!
    var observed = (
        work_mem.reserve[_ObservedOtel]().initialize(_ObservedOtel()).share()
    )
    var env = _OtelEnv(
        work_mem.try_clone(),
        ctrl_mem.try_clone(),
        otel_alloc.try_clone(),
        backend.try_clone(),
        tracer^,
        logger^,
        recorder.try_clone(),
        TestClock(),
        observed.try_clone(),
    )

    var c = EffectConstruction[OtelError, _OtelEnv](
        work_mem.try_clone(), _on_mem
    )
    var inner_eff = (
        Effect[NoneType, OtelError, _OtelEnv]
        .succeed[_on_mem](NoneType(), c.memory())
        .flat_map_with_storage[Int, Int, _step_tag_and_observe](c, 0)
    )
    var span_opts = OtelSpanOptions(OTEL_SPAN_SERVER).with_attribute(
        OtelAttribute.string_attr(String("component"), String("orders"))
    )
    var spanned = Otel.span[Int, OtelError, _OtelEnv, _on_mem](
        inner_eff^, String("order.checkout"), span_opts^, work_mem
    )
    var wrapped = Otel.envelope[Int, OtelError, _OtelEnv, _on_mem](
        enriched.clone(), spanned^, work_mem
    )
    var exit = wrapped.run(env, _OtelPolicy())
    _ = wrapped^
    assert_true(exit.is_success())
    assert_equal(exit^.take(), 42)
    assert_equal(
        observed.value().captured_trace_hex,
        "0123456789abcdef0123456789abcdef",
    )
    assert_equal(observed.value().captured_baggage, "roastery")
    assert_equal(observed.value().inner_active_spans, 1)
    assert_equal(providers.active_spans(), 0)

    # 5. Also verify standard `effect.with_span` + `effect.log` work seamlessly via `OtelTracingAdapter`/`OtelLoggingAdapter`!
    var std_log = effect_log[OtelError, _OtelEnv, _on_mem](
        LogLevel.info, TelemetryText("via effect logger"), work_mem
    )
    var std_spanned = effect_with_span[NoneType, OtelError, _OtelEnv, _on_mem](
        std_log^, TelemetryText("effect.standard.span"), work_mem
    )
    var std_exit = std_spanned.run(env, _OtelPolicy())
    _ = std_spanned^
    assert_true(std_exit.is_success())
    _ = std_exit^
    assert_equal(providers.active_spans(), 0)

    # 6. Imperative active span + failure status + explicit flush + close (`Logs -> Traces -> Metrics`).
    var imp = backend.start_span(
        String("db.charge"),
        kind=OTEL_SPAN_CLIENT,
        parent_ctx=extracted.raw_handle(),
    )
    imp.status(OtelSpanStatus.error(String("timeout")))
    imp^.finish(SpanOutcome.failed, False)
    assert_equal(providers.active_spans(), 0)

    providers.flush()
    var report = providers.close(True)
    assert_true(report.is_clean())
    assert_equal(report.outcome(), ExportOutcome.succeeded)
    assert_equal(report.flush_order[0], OTEL_SIGNAL_LOGS)
    assert_equal(report.flush_order[1], OTEL_SIGNAL_TRACES)
    assert_equal(report.flush_order[2], OTEL_SIGNAL_METRICS)
    assert_equal(report.flush_order[3], OTEL_SIGNAL_NONE)
    assert_equal(report.shutdown_order[0], OTEL_SIGNAL_LOGS)
    assert_equal(report.shutdown_order[1], OTEL_SIGNAL_TRACES)
    assert_equal(report.shutdown_order[2], OTEL_SIGNAL_METRICS)
    assert_equal(report.shutdown_order[3], OTEL_SIGNAL_NONE)
    assert_false(providers.is_open())

    var im = providers.in_memory_stats()
    assert_equal(Int(im.finished_spans), 3)
    assert_true(Int(im.span_events_total) >= 1)
    assert_true(Int(im.span_links_total) >= 1)
    assert_true(Int(im.span_attributes_total) >= 4)
    assert_equal(Int(im.ok_spans_total), 1)
    assert_equal(Int(im.error_spans_total), 1)
    assert_equal(Int(im.exported_log_records), 2)
    assert_equal(Int(im.logs_with_trace_id), 2)
    assert_true(Int(im.exported_metric_batches) >= 1)
    assert_true(Int(im.exported_metric_points) >= 10)
    assert_true(im.trace_shutdown_called)
    assert_true(im.metric_shutdown_called)
    assert_true(im.log_shutdown_called)
    assert_true(providers.in_memory_has_span("order.checkout"))
    assert_true(providers.in_memory_has_span("effect.standard.span"))
    assert_true(providers.in_memory_has_metric("orders.wait_ms"))

    var mem_rep = providers.memory_report()
    assert_true(mem_rep.committed_bytes >= demand.min_total_bytes)
    assert_equal(mem_rep.active_spans, 0)

    # Drop every owner and assert 0 active slots in every consumer segment!
    _ = env^
    _ = observed^
    _ = c^
    _ = recorder^
    _ = backend^
    _ = prop^
    _ = enriched^
    _ = extracted^
    _ = providers^
    _ = otel_alloc^
    assert_equal(otel_mem.usage().active, 0)
    assert_equal(ctrl_mem.usage().active, 0)
    assert_equal(work_mem.usage().active, 0)
    _ = sealed^


def _with_prepared_body(providers: PreparedOwnedProviders) raises -> Int:
    var backend = OtelBackend.from_providers(providers)
    var sp1 = backend.start_span(String("ok.export.span"))
    sp1^.finish(SpanOutcome.succeeded, False)

    # Oversized span (> 4096 bytes) discarded by CheckedProcessor!
    var sp2 = backend.start_span(String("oversized.export.span"))
    var big = String("")
    for _ in range(450):
        big += "0123456789"
    sp2.tag(String("payload"), big)
    sp2^.finish(SpanOutcome.succeeded, False)

    var rec = backend.metric_recorder()
    var c_spec = StaticMetricSpec["export.hits", NATIVE_COUNTER_U64]().to_spec()
    rec.record_native_u64(c_spec, UInt64(1))
    return 77


def _test_prepared_export_and_with_prepared_scope() raises:
    var cap = _test_capacity()
    var demand = query_otel_demand(cap)
    var budget = _budget_from_demand(demand)
    var seg_cap = budget.total_segment_bytes + 256 * 1024
    var plan = MemoryPlan(seg_cap + 4 * 1024 * 1024, alignment=budget.alignment)
    var otel_reg = plan.partition(
        Partition[_OtelSeg](1, seg_cap, alignment=budget.alignment)
    )
    var ctrl_reg = plan.partition(
        Partition[_ControlSeg](128, 2048, alignment=64)
    )
    var sealed = plan^.seal()

    var otel_mem = otel_reg.select(RegionKey[_OtelSeg]()).try_clone()
    var ctrl_mem = ctrl_reg.select(RegionKey[_ControlSeg]()).try_clone()
    var otel_alloc = RegionAllocator(otel_mem)

    # 1. Verify `OtelProviders.with_prepared` structured scope runs and closes cleanly.
    var report = PreparedLifecycleReport.zeroed()
    var val = OtelProviders.with_prepared[Int, _with_prepared_body](
        otel_alloc,
        ctrl_mem,
        budget,
        cap,
        _test_limits(OTEL_PROVIDER_PREPARED_EXPORT),
        report,
        scope_name="export.scope",
        service_name="export.svc",
    )
    assert_equal(val, 77)
    assert_true(report.is_clean())
    assert_equal(otel_mem.usage().active, 0)
    assert_equal(ctrl_mem.usage().active, 0)

    # 2. Prepare export directly so we can inspect `OtelExportStats` after close.
    var providers = OtelProviders.prepare_export(
        otel_alloc,
        ctrl_mem,
        budget,
        cap,
        _test_limits(OTEL_PROVIDER_PREPARED_EXPORT),
        scope_name="export.scope2",
        service_name="export.svc2",
    )
    _ = _with_prepared_body(providers)
    var rep2 = providers.close(True)
    assert_true(rep2.is_clean())

    var exp_stats = providers.export_stats()
    assert_true(Int(exp_stats.trace_batches_sent) >= 1)
    assert_true(Int(exp_stats.trace_bytes_sent) > 0)
    assert_true(Int(exp_stats.discarded_trace_records) >= 1)
    assert_true(Int(exp_stats.metric_batches_sent) >= 1)

    _ = providers^
    _ = otel_alloc^
    assert_equal(otel_mem.usage().active, 0)
    assert_equal(ctrl_mem.usage().active, 0)
    _ = sealed^


def _run_prepared_otel_tracer_scope(
    otel_mem: PreparedMemory,
    ctrl_mem: PreparedMemory,
    work_mem: PreparedMemory,
    var pool: PreparedTracePool,
    budget: OtelSegmentBudget,
    cap: OtelCapacity,
) raises:
    var otel_alloc = RegionAllocator(otel_mem)
    var providers = OtelProviders.prepare_in_memory(
        otel_alloc,
        ctrl_mem,
        budget,
        cap,
        _test_limits(OTEL_PROVIDER_IN_MEMORY),
        scope_name="prepared.otel.scope",
        service_name="prepared-otel-svc",
    )
    var backend = OtelBackend.from_providers(providers)
    var diag = Diagnostics(
        DiagnosticCapacity.bounded(8),
        DiagnosticOverflow.discard_oldest,
        ctrl_mem,
        work_mem,
    )
    var prepared_tracer: Tracer[
        PreparedOtelTracingAdapter
    ] = backend.prepared_tracer(diag^, pool^, ctrl_mem)
    var pairs: Array[Tuple[StaticString, StaticString], 1] = [
        Tuple[StaticString, StaticString]("region", "prepared"),
    ]
    var span_id = prepared_tracer.begin_prepared(
        "prepared.otel.span",
        TraceContext(),
        Span(pairs).as_imm(),
        Duration.from_nanoseconds(50),
    )
    assert_true(Bool(span_id))
    assert_equal(providers.active_spans(), 1)
    prepared_tracer.end(
        SpanFinish(
            span_id.take(),
            SpanOutcome.succeeded,
            False,
            Duration.from_nanoseconds(150),
        )
    )
    assert_equal(providers.active_spans(), 0)
    var report = providers.close(True)
    assert_true(report.is_clean())
    assert_equal(report.outcome(), ExportOutcome.succeeded)
    var im = providers.in_memory_stats()
    assert_equal(Int(im.finished_spans), 1)
    assert_true(providers.in_memory_has_span("prepared.otel.span"))


def _test_prepared_tracer_adapter_zero_leak() raises:
    var cap = _test_capacity()
    var demand = query_otel_demand(cap)
    var budget = _budget_from_demand(demand)
    var seg_cap = budget.total_segment_bytes + 256 * 1024
    var plan = MemoryPlan(seg_cap + 8 * 1024 * 1024, alignment=budget.alignment)
    var otel_reg = plan.partition(
        Partition[_OtelSeg](1, seg_cap, alignment=budget.alignment)
    )
    var ctrl_reg = plan.partition(
        Partition[_ControlSeg](128, 4096, alignment=64)
    )
    var work_reg = plan.partition(Partition[_WorkSeg](64, 4096, alignment=64))
    var trace_slots_reg = plan.partition(
        Partition[_TraceSlotsSeg](4, 1024, alignment=64)
    )
    var trace_back_reg = plan.partition(
        Partition[_TraceBackingSeg](4, 256, alignment=64)
    )
    var ctrl_mem = ctrl_reg.select(RegionKey[_ControlSeg]()).try_clone()
    var trace_back_mem = trace_back_reg.select(
        RegionKey[_TraceBackingSeg]()
    ).try_clone()
    var pool = PreparedTracePool.prepare(
        trace_slots_reg^,
        trace_back_mem,
        ctrl_mem,
        PreparedTraceCapacity(4, 4, 248),
    )
    var sealed = plan^.seal()

    var otel_mem = otel_reg.select(RegionKey[_OtelSeg]()).try_clone()
    var work_mem = work_reg.select(RegionKey[_WorkSeg]()).try_clone()

    _run_prepared_otel_tracer_scope(
        otel_mem, ctrl_mem, work_mem, pool^, budget, cap
    )

    assert_equal(otel_mem.usage().active, 0)
    assert_equal(ctrl_mem.usage().active, 0)
    assert_equal(work_mem.usage().active, 0)
    assert_equal(trace_back_mem.usage().active, 0)
    _ = sealed^


def _test_mojo13_enums_and_comptime_demand() raises:
    # ExportOutcome native enum round-trips wire codes cleanly
    assert_true(ExportOutcome.succeeded.is_ok())
    assert_false(ExportOutcome.budget_expired.is_ok())
    guard case .some(decoded_outcome) = ExportOutcome.from_wire(
        ExportOutcome.sdk_error.to_wire()
    ) else:
        raise Error("expected ExportOutcome.sdk_error")
    assert_equal(decoded_outcome, ExportOutcome.sdk_error)
    assert_false(Bool(ExportOutcome.from_wire(UInt8(99))))

    # MetricKind native enum matches rust/src/abi.rs OTEL_INSTRUMENT_* wire layout
    assert_equal(OtelMetricKind.gauge_i64.to_wire(), UInt8(NATIVE_GAUGE_I64))
    assert_equal(OtelMetricKind.gauge_u64.to_wire(), UInt8(NATIVE_GAUGE_U64))
    assert_equal(NATIVE_GAUGE_I64, 4)
    assert_equal(NATIVE_GAUGE_U64, 5)
    assert_true(OtelMetricKind.counter_u64.is_counter())
    assert_true(OtelMetricKind.gauge_f64.is_gauge())
    assert_true(OtelMetricKind.histogram_u64.is_histogram())
    var spec_from_enum = MetricDefinitionSpec.from_kind(
        "http.requests", OtelMetricKind.counter_u64
    )
    guard case .some(spec_kind) = spec_from_enum.metric_kind() else:
        raise Error("expected MetricKind.counter_u64")
    assert_equal(spec_kind, OtelMetricKind.counter_u64)

    # OtelErrorKind native enum round-trips C-ABI status codes
    var closed_err = OtelError.from_kind(OtelErrorKind.provider_closed)
    assert_equal(closed_err.kind(), OtelErrorKind.provider_closed)
    assert_true(closed_err.is_provider_closed())
    assert_true(OtelErrorKind.metric_wrong_kind.is_metric_error())
    assert_true(OtelErrorKind.memory_budget.is_memory())

    # Comptime demand evaluated via `--interpreter-libs` matches runtime `query_otel_demand`
    comptime CT_CAP = OtelCapacity(
        spans=16,
        name_bytes=128,
        annotations=8,
        annotation_bytes=512,
        signal_records=8,
        signal_record_bytes=8192,
        event_name_bytes=128,
        signal_attributes=16,
        signal_links=4,
        metric_descriptors=20,
        metric_series_per_descriptor=8,
        metric_drafts=4,
        metric_labels_per_series=8,
        metric_label_bytes_per_series=512,
        propagation_carriers=4,
        propagation_fields=16,
        propagation_values=32,
        propagation_bytes=2048,
        export_batches=4,
        export_bytes_per_batch=4096,
        controls_frames=32,
        diagnostic_entries=16,
        diagnostic_message_bytes=256,
        diagnostic_snapshots=2,
        lifecycle_additional_observers=2,
        shutdown_workers=1,
        shutdown_panic_bytes=256,
        shutdown_worker_stack_bytes=1024 * 1024,
        parker_slots=4,
        run_frame_size=4096,
        blocking_queue_capacity=4,
        blocking_workers=1,
        context_slots=16,
    )
    comptime CT_DEMAND = comptime_query_otel_demand[CT_CAP]()
    var ct_demand: ComptimeDemand = CT_DEMAND
    var rt_demand = query_otel_demand(CT_CAP)
    assert_equal(ct_demand.min_total_bytes, rt_demand.min_total_bytes)
    assert_equal(ct_demand.required_alignment, rt_demand.required_alignment)
    assert_true(ct_demand.min_total_bytes > 0)
    assert_true(ct_demand.required_alignment > 0)


def main() raises:
    assert_otel_c_abi_layouts()
    _test_config_validation()
    _test_mojo13_enums_and_comptime_demand()
    _test_undersized_refusal_and_sibling_isolation()
    _test_full_in_memory_runtime()
    _test_prepared_export_and_with_prepared_scope()
    _test_prepared_tracer_adapter_zero_leak()
    print("PASS: test_otel_runtime")
