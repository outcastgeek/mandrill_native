"""Compiled runtime tests for `mpkgs/effect_tracing`.

Verifies:
1. Compile-time C-ABI layout locks & `StaticTracingCapacity` proofs
2. Exact `query_tracing_demand` calculation & `Region[TracingSeg]` isolation / budget refusal
3. Genuine `effect.Tracer[RustTracingAdapter]` & `effect.Logger[RustLoggingAdapter]` lifecycle:
   nested spans, annotations, structured logs attached to active spans, failure outcome settlement,
   `active_spans() == 0` retirement, and `0` active slots across every segment on teardown!
"""

from std.collections import Array
from std.testing import assert_equal, assert_false, assert_true
from effect import (
    Annotations,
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
    HasClock,
    HasLogger,
    HasMemory,
    HasTracer,
    LogEvent,
    LogLevel,
    Logger,
    Logging,
    MemoryError,
    MemoryPlan,
    Outcome,
    Partition,
    PreparedMemory,
    PreparedTraceCapacity,
    PreparedTracePool,
    ProviderFailure,
    Refusal,
    RegionAllocator,
    RegionKey,
    RunContext,
    SharedAnnotations,
    SharedSlot,
    SpanFinish,
    SpanId,
    SpanOutcome,
    SpanStart,
    TelemetryText,
    TestClock,
    TraceContext,
    Tracer,
    Tracing,
)
from effect.core.capture import UnsafeAuditedCapture
from effect_tracing import (
    ComptimeDemand,
    HasTracingMemory,
    LogSeverity,
    PreparedRustTracingAdapter,
    RustLoggingAdapter,
    RustTracingAdapter,
    RustTracingBackend,
    SpanStatus,
    StaticTracingCapacity,
    TRACING_MAX_ANNOTATION_PAIRS,
    TRACING_SPAN_LEVEL_DEBUG,
    TRACING_SPAN_LEVEL_ERROR,
    TRACING_SPAN_LEVEL_INFO,
    TRACING_SPAN_LEVEL_TRACE,
    TracingCapacity,
    TracingError,
    TracingErrorKind,
    TracingSegmentBudget,
    assert_tracing_c_abi_layouts,
    comptime_query_tracing_demand,
    pack_shared_annotations,
    query_tracing_demand,
    with_tracing_span,
)


struct _TracingSeg:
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


struct _ObservedState(Movable, UnsafeAuditedCapture):
    var inner_active_spans: Int
    var inner_has_span: Bool
    var inner_service_matched: Bool

    @staticmethod
    def audit_capture():
        pass

    def __init__(out self):
        self.inner_active_spans = 0
        self.inner_has_span = False
        self.inner_service_matched = False


struct _TracingEnv(
    HasClock,
    HasLogger,
    HasMemory,
    HasTracer,
    HasTracingMemory,
    UnsafeAuditedCapture,
):
    comptime TracerType = Tracer[RustTracingAdapter]
    comptime LoggerType = Logger[RustLoggingAdapter]
    comptime ClockType = TestClock

    var work: PreparedMemory
    var controls: PreparedMemory
    var tracing_alloc: RegionAllocator
    var backend: RustTracingBackend
    var tracer_svc: Tracer[RustTracingAdapter]
    var logger_svc: Logger[RustLoggingAdapter]
    var monotonic: TestClock
    var observed: SharedSlot[_ObservedState]

    @staticmethod
    def audit_capture():
        pass

    def __init__(
        out self,
        var work: PreparedMemory,
        var controls: PreparedMemory,
        var tracing_alloc: RegionAllocator,
        var backend: RustTracingBackend,
        var tracer_svc: Tracer[RustTracingAdapter],
        var logger_svc: Logger[RustLoggingAdapter],
        var monotonic: TestClock,
        var observed: SharedSlot[_ObservedState],
    ):
        self.work = work^
        self.controls = controls^
        self.tracing_alloc = tracing_alloc^
        self.backend = backend^
        self.tracer_svc = tracer_svc^
        self.logger_svc = logger_svc^
        self.monotonic = monotonic^
        self.observed = observed^

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.work

    def tracing_segment_allocator(ref self) -> ref[self] RegionAllocator:
        return self.tracing_alloc

    def tracing_control_memory(ref self) -> ref[self] PreparedMemory:
        return self.controls

    def tracer(ref self) -> ref[self] Self.TracerType:
        return self.tracer_svc

    def logger(ref self) -> ref[self] Self.LoggerType:
        return self.logger_svc

    def clock(ref self) -> ref[self] Self.ClockType:
        return self.monotonic


@fieldwise_init
struct _TestPolicy(FailurePolicy):
    comptime E = Int

    def refusal(self, var reason: Refusal) -> Int:
        return -100 - reason.code

    def interruption(self) -> Int:
        return -200

    def provider_failure(self, reason: ProviderFailure) -> Int:
        return -300

    def defect(self, var reason: Defect) -> Int:
        return -400

    def finalization(self, var reason: Finalization[Int]) -> Int:
        return -500


def _on_mem(error: MemoryError) -> Int:
    return -error.code


def _inspect_inner(
    capture: NoneType, mut env: _TracingEnv, mut context: RunContext
) -> Exit[Int, Int]:
    var ptr = env.observed._unsafe_mut_pointer()
    ptr[].inner_active_spans = env.backend.active_spans()
    ptr[].inner_has_span = Bool(context.trace.span)
    if case .some(svc_val) = context.trace.annotations.get("service"):
        if svc_val == "orders":
            ptr[].inner_service_matched = True
    _ = env.observed
    return Exit[Int, Int].success(42)


def _fail_body(capture: NoneType, mut env: _TracingEnv) -> Outcome[Int, Int]:
    return Outcome[Int, Int].failure(77)


def _emit_second_log(
    ret_val: Int, var ignored: NoneType, mut env: _TracingEnv
) -> Effect[Int, Int, _TracingEnv]:
    var log2 = Effect[NoneType, Int, _TracingEnv].log[_on_mem](
        LogLevel.warn, TelemetryText("slow row"), env.memory()
    )
    try:
        var c = EffectConstruction[Int, _TracingEnv](
            env.memory().try_clone(), _on_mem
        )
        return log2^.flat_map_with_storage[Int, Int, _finish_with_value](
            c, ret_val
        )
    except err:
        return Effect[Int, Int, _TracingEnv].refused(err^, _on_mem)


def _finish_with_value(
    ret_val: Int, var ignored: NoneType, mut env: _TracingEnv
) -> Effect[Int, Int, _TracingEnv]:
    return Effect[Int, Int, _TracingEnv].succeed[_on_mem](ret_val, env.memory())


def _after_inner_inspect(
    cap: Int, var value: Int, mut env: _TracingEnv
) -> Effect[Int, Int, _TracingEnv]:
    var log1 = Effect[NoneType, Int, _TracingEnv].log[_on_mem](
        LogLevel.info, TelemetryText("query complete"), env.memory()
    )
    try:
        var c = EffectConstruction[Int, _TracingEnv](
            env.memory().try_clone(), _on_mem
        )
        return log1^.flat_map_with_storage[Int, Int, _emit_second_log](c, value)
    except err:
        return Effect[Int, Int, _TracingEnv].refused(err^, _on_mem)


def _run_recording_lifecycle_scope(
    tracing_mem: PreparedMemory,
    ctrl_mem: PreparedMemory,
    work_mem: PreparedMemory,
    budget: TracingSegmentBudget,
    cap: TracingCapacity,
) raises:
    var tracing_alloc = RegionAllocator(tracing_mem)
    var backend = RustTracingBackend.prepare_recording(
        tracing_alloc, ctrl_mem, budget, cap
    )
    # Rust tracing slab is physically charged inside consumer's TracingSeg!
    assert_equal(tracing_mem.usage().active, 1)
    assert_equal(backend.active_spans(), 0)

    var mem_report = backend.memory_report()
    assert_equal(mem_report.committed_bytes, budget.total_segment_bytes)
    assert_true(mem_report.spans.active_bytes > 0)
    assert_true(mem_report.controls.active_bytes > 0)
    assert_equal(mem_report.active_spans, 0)

    var diagnostics = Diagnostics(
        DiagnosticCapacity.unbounded(),
        DiagnosticOverflow.discard_oldest,
        ctrl_mem,
        work_mem,
    )
    var tracer = backend.tracer(diagnostics.try_clone(), ctrl_mem)
    var logger = backend.logger(
        LogLevel.debug, diagnostics.try_clone(), ctrl_mem
    )
    var observed = (
        ctrl_mem.reserve[_ObservedState]().initialize(_ObservedState()).share()
    )
    var env = _TracingEnv(
        work_mem.try_clone(),
        ctrl_mem.try_clone(),
        tracing_alloc.try_clone(),
        backend.try_clone(),
        tracer^,
        logger^,
        TestClock(),
        observed.try_clone(),
    )

    # Build annotations in consumer's control storage.
    var ann = Annotations()
    ann.values["service"] = String("orders")
    ann.values["tier"] = String("gold")
    var shared_ann = SharedAnnotations(ann^, ctrl_mem)

    # Build nested span + log Effect[Int, Int, _TracingEnv] program:
    # outer span "http.request" -> annotations -> inner span "db.query" -> inspect + 2 logs
    var recipes = work_mem.try_clone()
    var c = EffectConstruction[Int, _TracingEnv](recipes.try_clone(), _on_mem)
    var inspect_leaf = Effect[Int, Int, _TracingEnv].leaf_context[
        NoneType, _inspect_inner, _on_mem
    ](None, recipes)
    var inner_body = inspect_leaf^.flat_map_with_storage[
        Int, Int, _after_inner_inspect
    ](c, 0)
    var inner_span = with_tracing_span[Int, Int, _TracingEnv, _on_mem](
        inner_body^, "db.query", recipes
    )
    var annotated = inner_span^.annotate[_on_mem](shared_ann^, recipes)
    var outer_span = with_tracing_span[Int, Int, _TracingEnv, _on_mem](
        annotated^, "http.request", recipes
    )

    var result = outer_span.run(env, _TestPolicy()).take()
    assert_equal(result, 42)
    assert_equal(observed.value().inner_active_spans, 2)
    assert_true(observed.value().inner_has_span)
    assert_true(observed.value().inner_service_matched)
    assert_equal(backend.active_spans(), 0)

    # Verify expected failure inside a span still retires cleanly to 0 active spans.
    var failing_leaf = Effect[Int, Int, _TracingEnv].leaf[
        NoneType, _fail_body, _on_mem
    ](None, recipes)
    var failing_span = with_tracing_span[Int, Int, _TracingEnv, _on_mem](
        failing_leaf^, "failing.op", recipes
    )
    var fail_outcome = failing_span.run(env, _TestPolicy())
    assert_true(fail_outcome.is_failure())
    var failed_code = 0
    try:
        _ = fail_outcome^.take()
    except err:
        failed_code = err
    assert_equal(failed_code, 77)
    assert_equal(backend.active_spans(), 0)

    # Verify recording subscriber observed all 3 spans, 3 closes, 2 logs, and 3 parent links.
    var stats = backend.recording_stats()
    assert_equal(stats.spans_created, UInt64(3))
    assert_equal(stats.spans_closed, UInt64(3))
    assert_equal(stats.span_records, UInt64(9))
    assert_equal(stats.events_emitted, UInt64(2))
    assert_equal(stats.events_info, UInt64(1))
    assert_equal(stats.events_warn, UInt64(1))
    assert_equal(stats.parent_links_observed, UInt64(3))


def _run_noop_dispatch_scope(
    tracing_mem: PreparedMemory,
    ctrl_mem: PreparedMemory,
    budget: TracingSegmentBudget,
    cap: TracingCapacity,
) raises:
    var alloc2 = RegionAllocator(tracing_mem)
    var noop_backend = RustTracingBackend.prepare(alloc2, ctrl_mem, budget, cap)
    assert_equal(tracing_mem.usage().active, 1)
    assert_equal(noop_backend.active_spans(), 0)


def test_comptime_validators_and_abi_locks() raises:
    assert_tracing_c_abi_layouts()
    var static_cap = StaticTracingCapacity[
        16, 64, 4, 256, 4, 16, 256, 1, TRACING_SPAN_LEVEL_INFO
    ]()
    var cap = static_cap.to_capacity()
    assert_equal(cap.spans, 16)
    assert_equal(cap.name_bytes, 64)
    assert_equal(cap.annotations, 4)
    assert_equal(cap.annotation_bytes, 256)
    assert_equal(cap.controls_frames, 4)
    assert_equal(cap.diagnostic_entries, 16)
    assert_equal(cap.diagnostic_message_bytes, 256)
    assert_equal(cap.diagnostic_snapshots, 1)
    assert_equal(cap.span_level, TRACING_SPAN_LEVEL_INFO)
    cap.validate()

    # Zero annotations + zero annotation bytes is explicitly valid.
    var no_ann_cap = StaticTracingCapacity[
        8, 32, 0, 0, 2, 8, 128, 1, TRACING_SPAN_LEVEL_DEBUG
    ]().to_capacity()
    no_ann_cap.validate()

    # Annotations above TRACING_MAX_ANNOTATION_PAIRS (64) must be rejected explicitly.
    var over_ann_cap = TracingCapacity(
        spans=4,
        name_bytes=32,
        annotations=TRACING_MAX_ANNOTATION_PAIRS + 1,
        annotation_bytes=4096,
        controls_frames=2,
        diagnostic_entries=8,
        diagnostic_message_bytes=128,
        diagnostic_snapshots=1,
        span_level=TRACING_SPAN_LEVEL_INFO,
    )
    var rejected_over = False
    try:
        over_ann_cap.validate()
    except err:
        assert_equal(err.code, TracingError.Invalid)
        rejected_over = True
    assert_true(rejected_over)

    # Zero or out-of-range span_level must be rejected explicitly with TracingError.Config (ZERO default level).
    var bad_level_zero = TracingCapacity(
        spans=4,
        name_bytes=32,
        annotations=2,
        annotation_bytes=64,
        controls_frames=2,
        diagnostic_entries=8,
        diagnostic_message_bytes=128,
        diagnostic_snapshots=1,
        span_level=UInt8(0),
    )
    var rejected_zero_lvl = False
    try:
        bad_level_zero.validate()
    except err:
        assert_equal(err.code, TracingError.Config)
        rejected_zero_lvl = True
    assert_true(rejected_zero_lvl)

    var bad_level_hi = bad_level_zero
    bad_level_hi.span_level = TRACING_SPAN_LEVEL_ERROR + UInt8(1)
    var rejected_hi_lvl = False
    try:
        bad_level_hi.validate()
    except err:
        assert_equal(err.code, TracingError.Config)
        rejected_hi_lvl = True
    assert_true(rejected_hi_lvl)

    # Zero diagnostic_snapshots must be rejected explicitly with TracingError.Invalid.
    var zero_diag_snaps = TracingCapacity(
        spans=4,
        name_bytes=32,
        annotations=2,
        annotation_bytes=64,
        controls_frames=2,
        diagnostic_entries=8,
        diagnostic_message_bytes=128,
        diagnostic_snapshots=0,
        span_level=TRACING_SPAN_LEVEL_TRACE,
    )
    var rejected_snaps = False
    try:
        zero_diag_snaps.validate()
    except err:
        assert_equal(err.code, TracingError.Invalid)
        rejected_snaps = True
    assert_true(rejected_snaps)


def test_demand_and_region_isolation_refusal() raises:
    var cap = StaticTracingCapacity[
        16, 64, 4, 256, 4, 16, 256, 1, TRACING_SPAN_LEVEL_INFO
    ]().to_capacity()
    var demand = query_tracing_demand(cap)
    assert_true(demand.min_total_bytes > 0)
    assert_true(demand.min_spans_bytes > 0)
    assert_true(demand.min_controls_bytes > 0)
    assert_true(demand.required_alignment >= 64)

    # Validate budget catches undersized total before allocation.
    var too_small = TracingSegmentBudget(
        total_segment_bytes=demand.min_total_bytes - 64,
        alignment=demand.required_alignment,
        spans_bytes=demand.min_spans_bytes,
        controls_bytes=demand.min_controls_bytes,
    )
    guard case .some(check_err) = demand.validate_budget(too_small) else:
        raise Error("expected undersized budget validation error")
    assert_equal(check_err.code, TracingError.MemoryBudget)

    # Disjoint segments under ONE root MemoryPlan: undersized TracingSeg must refuse cleanly
    # without touching SiblingSeg and leaving 0 active slots in both TracingSeg and ControlSeg.
    var align = max(64, demand.required_alignment)
    var plan = MemoryPlan(2 * 1024 * 1024, alignment=align)
    var tiny_tracing_reg = plan.partition(
        Partition[_TracingSeg](1, 4096, alignment=align)
    )
    var ctrl_reg = plan.partition(
        Partition[_ControlSeg](32, 4096, alignment=64)
    )
    var sibling_reg = plan.partition(
        Partition[_SiblingSeg](8, 4096, alignment=64)
    )
    var sealed = plan^.seal()

    var tracing_mem = tiny_tracing_reg.select(
        RegionKey[_TracingSeg]()
    ).try_clone()
    var ctrl_mem = ctrl_reg.select(RegionKey[_ControlSeg]()).try_clone()
    var sibling_mem = sibling_reg.select(RegionKey[_SiblingSeg]()).try_clone()
    var tracing_alloc = RegionAllocator(tracing_mem)

    var valid_budget = TracingSegmentBudget(
        total_segment_bytes=demand.min_total_bytes,
        alignment=align,
        spans_bytes=demand.min_spans_bytes,
        controls_bytes=demand.min_controls_bytes,
    )
    var refused = False
    try:
        var _unused = RustTracingBackend.prepare_recording(
            tracing_alloc, ctrl_mem, valid_budget, cap
        )
        _ = _unused^
    except err:
        assert_equal(err.code, TracingError.MemoryBudget)
        refused = True
    assert_true(refused)

    # Refusal reclaimed pinned bridge context and left sibling segment completely unaffected!
    assert_equal(tracing_mem.usage().active, 0)
    assert_equal(ctrl_mem.usage().active, 0)
    assert_equal(sibling_mem.usage().refusals, 0)
    var sib_slot = sibling_mem.reserve[Int]().initialize(999)
    assert_equal(sib_slot.value(), 999)
    _ = sib_slot^
    assert_equal(sibling_mem.usage().active, 0)
    _ = sealed^


def test_effect_tracer_logger_nested_spans_and_zero_leak_teardown() raises:
    var cap = StaticTracingCapacity[
        16, 64, 4, 256, 4, 16, 256, 1, TRACING_SPAN_LEVEL_INFO
    ]().to_capacity()
    var demand = query_tracing_demand(cap)
    var align = max(64, demand.required_alignment)
    var seg_total = demand.min_total_bytes + 65536
    var budget = TracingSegmentBudget(
        total_segment_bytes=seg_total,
        alignment=align,
        spans_bytes=demand.min_spans_bytes + 32768,
        controls_bytes=demand.min_controls_bytes + 32768,
    )
    assert_false(Bool(demand.validate_budget(budget)))

    var root_bytes = seg_total + 4 * 1024 * 1024
    var plan = MemoryPlan(root_bytes, alignment=align)
    var tracing_reg = plan.partition(
        Partition[_TracingSeg](1, seg_total, alignment=align)
    )
    var ctrl_reg = plan.partition(
        Partition[_ControlSeg](64, 4096, alignment=64)
    )
    var work_reg = plan.partition(Partition[_WorkSeg](128, 16384, alignment=64))
    var sealed = plan^.seal()

    var tracing_mem = tracing_reg.select(RegionKey[_TracingSeg]()).try_clone()
    var ctrl_mem = ctrl_reg.select(RegionKey[_ControlSeg]()).try_clone()
    var work_mem = work_reg.select(RegionKey[_WorkSeg]()).try_clone()

    assert_equal(tracing_mem.usage().active, 0)
    assert_equal(ctrl_mem.usage().active, 0)

    _run_recording_lifecycle_scope(tracing_mem, ctrl_mem, work_mem, budget, cap)

    # Every single slot in TracingSeg, ControlSeg, and WorkSeg MUST return to 0!
    assert_equal(tracing_mem.usage().active, 0)
    assert_equal(ctrl_mem.usage().active, 0)
    assert_equal(work_mem.usage().active, 0)

    # Also verify default `Dispatch::none()` backend preparation & 0-leak teardown.
    _run_noop_dispatch_scope(tracing_mem, ctrl_mem, budget, cap)

    assert_equal(tracing_mem.usage().active, 0)
    assert_equal(ctrl_mem.usage().active, 0)
    assert_equal(work_mem.usage().active, 0)
    _ = sealed^


def _run_large_annotation_scope(
    tracing_mem: PreparedMemory,
    ctrl_mem: PreparedMemory,
    budget: TracingSegmentBudget,
    cap: TracingCapacity,
) raises:
    var tracing_alloc = RegionAllocator(tracing_mem)
    var backend = RustTracingBackend.prepare_recording(
        tracing_alloc, ctrl_mem, budget, cap
    )
    assert_equal(tracing_mem.usage().active, 1)

    # 1. Direct pack_shared_annotations rejects max_bytes > Cap (never silently clamps).
    var small_ann = Annotations()
    small_ann.values["k"] = String("v")
    var shared_small = SharedAnnotations(small_ann^, ctrl_mem)
    var tiny_buf = Array[UInt8, 16](fill=UInt8(0))
    var refused_clamp = False
    try:
        _ = pack_shared_annotations[16](shared_small, tiny_buf, 32)
    except defect:
        assert_equal(defect.code, MemoryError.ValueTooLarge)
        refused_clamp = True
    assert_true(refused_clamp)

    # 2. Backend with annotation_bytes = 10240 packs 9000-byte payload
    #    strictly via regional control_memory scratch without clamping and reclaims 100% on teardown.
    var big_val = String()
    for _ in range(9000):
        big_val += "a"
    var big_ann = Annotations()
    big_ann.values["payload"] = big_val^
    var shared_big = SharedAnnotations(big_ann^, ctrl_mem)

    var tracing_adapter = backend.tracing_adapter()
    guard case .some(var started_span) = tracing_adapter.start(
        SpanStart(
            TelemetryText("large.span"),
            None,
            shared_big.try_clone(),
            Duration.from_nanoseconds(100),
        )
    ) else:
        raise Error("expected started span id")

    var logging_adapter = backend.logging_adapter()
    var log_span: Optional[SpanId] = started_span.try_clone()
    logging_adapter.write(
        LogEvent(
            LogLevel.info,
            TelemetryText("large.log"),
            TraceContext(shared_big.try_clone(), log_span^),
        )
    )

    tracing_adapter.finish(
        SpanFinish(
            started_span^,
            SpanOutcome.succeeded,
            False,
            Duration.from_nanoseconds(200),
        )
    )

    var stats = backend.recording_stats()
    assert_equal(stats.spans_created, UInt64(1))
    assert_equal(stats.spans_closed, UInt64(1))
    assert_equal(stats.events_emitted, UInt64(1))
    assert_equal(backend.active_spans(), 0)


def test_annotation_packing_no_silent_clamp_and_large_budget() raises:
    var cap = StaticTracingCapacity[
        4, 64, 4, 10240, 2, 8, 128, 1, TRACING_SPAN_LEVEL_INFO
    ]().to_capacity()
    var demand = query_tracing_demand(cap)
    var align = max(64, demand.required_alignment)
    var budget = TracingSegmentBudget(
        total_segment_bytes=demand.min_total_bytes,
        alignment=align,
        spans_bytes=demand.min_spans_bytes,
        controls_bytes=demand.min_controls_bytes,
    )
    assert_false(Bool(demand.validate_budget(budget)))

    var root_bytes = demand.min_total_bytes + 4 * 1024 * 1024
    var plan = MemoryPlan(root_bytes, alignment=align)
    var tracing_reg = plan.partition(
        Partition[_TracingSeg](1, demand.min_total_bytes, alignment=align)
    )
    var ctrl_reg = plan.partition(
        Partition[_ControlSeg](64, 16384, alignment=64)
    )
    var sealed = plan^.seal()

    var tracing_mem = tracing_reg.select(RegionKey[_TracingSeg]()).try_clone()
    var ctrl_mem = ctrl_reg.select(RegionKey[_ControlSeg]()).try_clone()

    _run_large_annotation_scope(tracing_mem, ctrl_mem, budget, cap)

    assert_equal(tracing_mem.usage().active, 0)
    assert_equal(ctrl_mem.usage().active, 0)
    _ = sealed^


def _run_prepared_tracer_scope(
    tracing_mem: PreparedMemory,
    ctrl_mem: PreparedMemory,
    work_mem: PreparedMemory,
    var pool: PreparedTracePool,
    budget: TracingSegmentBudget,
    cap: TracingCapacity,
) raises:
    var tracing_alloc = RegionAllocator(tracing_mem)
    var backend = RustTracingBackend.prepare_recording(
        tracing_alloc, ctrl_mem, budget, cap
    )
    var diag = Diagnostics(
        DiagnosticCapacity.bounded(8),
        DiagnosticOverflow.discard_oldest,
        ctrl_mem,
        work_mem,
    )
    var prepared_tracer: Tracer[
        PreparedRustTracingAdapter
    ] = backend.prepared_tracer(diag^, pool^, ctrl_mem)
    var pairs: Array[Tuple[StaticString, StaticString], 1] = [
        Tuple[StaticString, StaticString]("region", "prepared"),
    ]
    var span_id = prepared_tracer.begin_prepared(
        "prepared.span",
        TraceContext(),
        Span(pairs).as_imm(),
        Duration.from_nanoseconds(50),
    )
    assert_true(Bool(span_id))
    assert_equal(backend.active_spans(), 1)
    prepared_tracer.end(
        SpanFinish(
            span_id.take(),
            SpanOutcome.succeeded,
            False,
            Duration.from_nanoseconds(150),
        )
    )
    assert_equal(backend.active_spans(), 0)
    var stats = backend.recording_stats()
    assert_equal(stats.spans_created, UInt64(1))
    assert_equal(stats.spans_closed, UInt64(1))


def test_prepared_tracer_adapter_zero_leak() raises:
    var cap = StaticTracingCapacity[
        8, 64, 4, 256, 2, 8, 128, 1, TRACING_SPAN_LEVEL_INFO
    ]().to_capacity()
    var demand = query_tracing_demand(cap)
    var align = max(64, demand.required_alignment)
    var budget = TracingSegmentBudget(
        total_segment_bytes=demand.min_total_bytes,
        alignment=align,
        spans_bytes=demand.min_spans_bytes,
        controls_bytes=demand.min_controls_bytes,
    )
    var plan = MemoryPlan(
        demand.min_total_bytes + 4 * 1024 * 1024, alignment=align
    )
    var tracing_reg = plan.partition(
        Partition[_TracingSeg](1, demand.min_total_bytes, alignment=align)
    )
    var ctrl_reg = plan.partition(
        Partition[_ControlSeg](64, 4096, alignment=64)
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

    var tracing_mem = tracing_reg.select(RegionKey[_TracingSeg]()).try_clone()
    var work_mem = work_reg.select(RegionKey[_WorkSeg]()).try_clone()

    _run_prepared_tracer_scope(
        tracing_mem, ctrl_mem, work_mem, pool^, budget, cap
    )

    assert_equal(tracing_mem.usage().active, 0)
    assert_equal(ctrl_mem.usage().active, 0)
    assert_equal(work_mem.usage().active, 0)
    assert_equal(trace_back_mem.usage().active, 0)
    _ = sealed^


def test_mojo13_enums_and_comptime_demand() raises:
    # SpanStatus native enum round-trips cleanly with wire bytes and SpanOutcome
    assert_equal(SpanStatus.succeeded.to_wire(), UInt8(0))
    assert_equal(SpanStatus.failed.to_wire(), UInt8(1))
    assert_equal(SpanStatus.defected.to_wire(), UInt8(2))
    assert_equal(SpanStatus.interrupted.to_wire(), UInt8(3))
    assert_equal(SpanStatus.abandoned.to_wire(), UInt8(4))
    guard case .some(decoded_status) = SpanStatus.from_wire(UInt8(2)) else:
        raise Error("expected SpanStatus.defected")
    assert_equal(decoded_status, SpanStatus.defected)
    assert_false(Bool(SpanStatus.from_wire(UInt8(99))))
    assert_equal(
        SpanStatus.from_span_outcome(SpanOutcome.interrupted),
        SpanStatus.interrupted,
    )
    assert_equal(SpanStatus.failed.to_span_outcome(), SpanOutcome.failed)

    # LogSeverity native enum round-trips span levels (1..=5) and log levels (0..=3)
    assert_equal(LogSeverity.trace.to_span_level_wire(), TRACING_SPAN_LEVEL_TRACE)
    assert_equal(LogSeverity.info.to_span_level_wire(), TRACING_SPAN_LEVEL_INFO)
    guard case .some(decoded_sev) = LogSeverity.from_span_level_wire(
        TRACING_SPAN_LEVEL_ERROR
    ) else:
        raise Error("expected LogSeverity.error")
    assert_equal(decoded_sev, LogSeverity.error)
    assert_false(Bool(LogSeverity.from_span_level_wire(UInt8(0))))
    assert_equal(LogSeverity.warn.to_effect_log_level(), LogLevel.warn)
    assert_equal(
        LogSeverity.from_effect_log_level(LogLevel.debug), LogSeverity.debug
    )

    # TracingErrorKind native enum round-trips C-ABI status codes
    var cfg_err = TracingError.from_kind(TracingErrorKind.config)
    assert_equal(cfg_err.kind(), TracingErrorKind.config)
    assert_true(cfg_err.is_config())
    assert_true(TracingErrorKind.memory_budget.is_memory())
    assert_false(TracingErrorKind.invalid.is_memory())

    # Comptime demand evaluated via `--interpreter-libs` matches runtime `query_tracing_demand`
    comptime CT_CAP = TracingCapacity(
        16, 64, 4, 256, 4, 16, 256, 1, TRACING_SPAN_LEVEL_INFO
    )
    comptime CT_DEMAND = comptime_query_tracing_demand[CT_CAP]()
    var ct_demand: ComptimeDemand = CT_DEMAND
    var rt_demand = query_tracing_demand(CT_CAP)
    assert_equal(ct_demand.min_total_bytes, rt_demand.min_total_bytes)
    assert_equal(ct_demand.required_alignment, rt_demand.required_alignment)
    assert_true(ct_demand.min_total_bytes > 0)
    assert_true(ct_demand.required_alignment > 0)


def main() raises:
    test_comptime_validators_and_abi_locks()
    test_mojo13_enums_and_comptime_demand()
    test_demand_and_region_isolation_refusal()
    test_effect_tracer_logger_nested_spans_and_zero_leak_teardown()
    test_annotation_packing_no_silent_clamp_and_large_budget()
    test_prepared_tracer_adapter_zero_leak()
    print("PASS: test_tracing_runtime")
