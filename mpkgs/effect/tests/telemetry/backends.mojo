from effect.services.telemetry import (
    Logger,
    Logging,
    LogLevel,
    LogEvent,
    PreparedLogEvent,
    Tracer,
    Tracing,
    TelemetryText,
    SpanStart,
    PreparedSpanStart,
    SpanFinish,
    SpanOutcome,
)
from effect.services.diagnostics import (
    Diagnostics,
    DiagnosticCapacity,
    DiagnosticOverflow,
)
from effect.services.prepared_diagnostics import (
    PreparedDiagnostics,
    PreparedDiagnosticCapacity,
)
from effect.services.prepared_trace import (
    PreparedTracePool,
    PreparedTraceCapacity,
    PreparedTraceContext,
    PreparedTraceAnnotations,
)
from effect.runtime.trace import (
    Annotations,
    TraceContext,
    SharedAnnotations,
    SpanId,
)
from effect.memory.storage import (
    PreparedMemory,
    SharedSlot,
    MemoryError,
    Region,
    RegionKey,
)
from effect.core.defect import Defect, DefectKind, LibraryDefect
from effect.time.schedule import Duration
from std.testing import assert_equal


@fieldwise_init
struct Counts(Movable):
    var redactions: Int
    var writes: Int
    var starts: Int
    var finishes: Int
    var fail: Bool


@fieldwise_init
struct Ordinary(Logging):
    comptime prepared = False
    var counts: SharedSlot[Counts]

    def redact(self, source: SharedAnnotations) raises Defect -> Annotations:
        self.counts._unsafe_mut_pointer()[].redactions += 1
        var annotations = Annotations()
        annotations.values["safe"] = "redacted"
        _ = self.counts
        return annotations^

    def write(self, event: LogEvent) raises Defect:
        var pointer = self.counts._unsafe_mut_pointer()
        pointer[].writes += 1
        var fail = pointer[].fail
        _ = self.counts
        if fail:
            raise Defect(91, "ordinary backend")
        if event.context.annotations.get("safe").value() != "redacted":
            raise Defect(92, "redaction missing")


@fieldwise_init
struct Prepared(Logging):
    comptime prepared = True
    var counts: SharedSlot[Counts]

    def redact_prepared(
        self, source: PreparedTraceContext, mut output: PreparedTraceAnnotations
    ) raises Defect:
        var pointer = self.counts._unsafe_mut_pointer()
        pointer[].redactions += 1
        var fail = pointer[].fail
        _ = self.counts
        try:
            output.push("safe", "redacted")
            if fail:
                # A redactor that ignores capacity refusal cannot publish.
                for _ in range(8):
                    try:
                        output.push("ignored", "overflow")
                    except:
                        pass
        except error:
            raise Defect.from_memory(error)

    def write_prepared[
        message_origin: ImmOrigin, context_origin: ImmOrigin
    ](
        self, event: PreparedLogEvent[message_origin, context_origin]
    ) raises Defect:
        self.counts._unsafe_mut_pointer()[].writes += 1
        _ = self.counts
        if event.context().get("safe").value() != "redacted":
            raise Defect(93, "prepared redaction missing")


@fieldwise_init
struct Spans(Tracing):
    comptime redacts = True
    comptime prepared = False
    var counts: SharedSlot[Counts]

    def redact(self, source: SharedAnnotations) raises Defect -> Annotations:
        self.counts._unsafe_mut_pointer()[].redactions += 1
        var annotations = Annotations()
        annotations.values["safe"] = "span"
        _ = self.counts
        return annotations^

    def start(self, event: SpanStart) raises Defect -> Optional[SpanId]:
        self.counts._unsafe_mut_pointer()[].starts += 1
        var fail = self.counts.value().fail
        _ = self.counts
        if fail:
            raise Defect(94, "start failed")
        return SpanId.from_u64(1)

    def finish(self, event: SpanFinish) raises Defect:
        self.counts._unsafe_mut_pointer()[].finishes += 1
        var fail = self.counts.value().fail
        _ = self.counts
        if fail:
            raise Defect(95, "finish failed")


@fieldwise_init
struct PreparedSpans(Tracing):
    comptime redacts = True
    comptime prepared = True
    var counts: SharedSlot[Counts]

    def redact_prepared(
        self,
        source: PreparedTraceContext,
        mut output: PreparedTraceAnnotations,
    ) raises Defect:
        self.counts._unsafe_mut_pointer()[].redactions += 1
        _ = self.counts
        try:
            output.push("safe", "prepared-span")
        except error:
            raise Defect.from_memory(error)

    def start_prepared[
        name_origin: ImmOrigin, context_origin: ImmOrigin
    ](
        self, event: PreparedSpanStart[name_origin, context_origin]
    ) raises Defect -> Optional[SpanId]:
        self.counts._unsafe_mut_pointer()[].starts += 1
        _ = self.counts
        if event.context().get("safe").value() != "prepared-span":
            raise Defect(96, "prepared span redaction missing")
        return SpanId.from_u64(2)

    def finish(self, event: SpanFinish) raises Defect:
        self.counts._unsafe_mut_pointer()[].finishes += 1
        _ = self.counts


struct TraceSlots:
    pass


struct DiagnosticMessages:
    pass


struct DiagnosticPages:
    pass


def main() raises:
    var controls = PreparedMemory(20, 2048)
    var values = PreparedMemory(4, 8192)
    var counts = (
        controls.reserve[Counts]().initialize(Counts(0, 0, 0, 0, False)).share()
    )
    var diagnostics = Diagnostics(
        .unbounded(), .discard_oldest, controls, values
    )
    var logger = Logger.new_with_storage(
        controls, .info, diagnostics.try_clone(), Ordinary(counts.try_clone())
    )
    var logger_alias = logger.try_clone()
    assert_equal(logger_alias.enabled(.warn), True)
    _ = logger_alias^
    logger.emit(LogEvent(.debug, TelemetryText("filtered"), TraceContext()))
    assert_equal(counts.value().redactions, 0)
    logger.emit(LogEvent(.info, TelemetryText("accepted"), TraceContext()))
    assert_equal(counts.value().writes, 1)
    counts._unsafe_mut_pointer()[].fail = True
    logger.emit(LogEvent(.error, TelemetryText("isolated"), TraceContext()))
    var errors = diagnostics.drain()
    assert_equal(len(errors), 1)
    assert_equal(errors.get(0).code, 91)
    _ = errors^
    var empty = Span[
        mut=False, Tuple[StaticString, StaticString], ImmStaticOrigin
    ]()
    var unsupported = False
    try:
        logger.emit_prepared(
            .debug, "even filtered ordinary", TraceContext(), empty
        )
    except error:
        unsupported = error.code == MemoryError.UnsupportedRunContract
    assert_equal(unsupported, True)
    counts._unsafe_mut_pointer()[].fail = False
    var backing = PreparedMemory(2, 256)
    var slots = Region[TraceSlots](RegionKey[TraceSlots](), 2, 1024)
    var pool = PreparedTracePool.prepare(
        slots^, backing, controls, PreparedTraceCapacity(2, 2, 248)
    )
    var pool_alias = pool.try_clone()
    var prepared = Logger.new_prepared(
        controls,
        .info,
        diagnostics.try_clone(),
        pool^,
        Prepared(counts.try_clone()),
    )
    var prepared_alias = prepared.try_clone()
    assert_equal(prepared_alias.enabled(.info), True)
    _ = prepared_alias^
    var held_a = pool_alias.try_store(Optional[StaticString](None), empty)
    var held_b = pool_alias.try_store(Optional[StaticString](None), empty)
    prepared.emit_prepared(
        .debug, "filtered with no free snapshots", TraceContext(), empty
    )
    var before_refused = counts.value().redactions
    var exhausted = False
    try:
        prepared.emit_prepared(.info, "physical refusal", TraceContext(), empty)
    except error:
        exhausted = error.code == MemoryError.NoSlot
    assert_equal(exhausted, True)
    assert_equal(counts.value().redactions, before_refused)
    _ = held_a^
    _ = held_b^
    prepared.emit_prepared(.debug, "filtered", TraceContext(), empty)
    assert_equal(backing.usage().active, 2)
    prepared.emit_prepared(.info, "prepared", TraceContext(), empty)
    assert_equal(counts.value().writes, 3)
    counts._unsafe_mut_pointer()[].fail = True
    var overflow = False
    try:
        prepared.emit_prepared(.info, "sticky", TraceContext(), empty)
    except error:
        overflow = error.code == MemoryError.CapacityExceeded
    assert_equal(overflow, True)
    assert_equal(counts.value().writes, 3)
    counts._unsafe_mut_pointer()[].fail = False
    var tracer = Tracer.new_with_storage(
        controls, diagnostics.try_clone(), Spans(counts.try_clone())
    )
    var id = tracer.begin(
        SpanStart(TelemetryText("span"), None, SharedAnnotations(), Duration())
    )
    assert_equal(Bool(id), True)
    tracer.end(SpanFinish(id.take(), .succeeded, False, Duration()))
    assert_equal(counts.value().starts, 1)
    assert_equal(counts.value().finishes, 1)
    var prepared_tracer = Tracer.new_prepared(
        controls,
        diagnostics.try_clone(),
        pool_alias.try_clone(),
        PreparedSpans(counts.try_clone()),
    )
    var prepared_id = prepared_tracer.begin_prepared(
        "prepared-span", TraceContext(), empty, Duration()
    )
    assert_equal(Bool(prepared_id), True)
    prepared_tracer.end(
        SpanFinish(prepared_id.take(), .succeeded, False, Duration())
    )
    assert_equal(counts.value().starts, 2)
    assert_equal(counts.value().finishes, 2)
    counts._unsafe_mut_pointer()[].fail = True
    var failed = tracer.begin(
        SpanStart(TelemetryText("fail"), None, SharedAnnotations(), Duration())
    )
    assert_equal(Bool(failed), False)
    var failed_diagnostics = diagnostics.drain()
    assert_equal(failed_diagnostics.get(0).code, 94)
    _ = failed_diagnostics^
    tracer.end(SpanFinish(SpanId.from_u64(9), .defected, True, Duration()))
    var finish_diagnostics = diagnostics.drain()
    assert_equal(finish_diagnostics.get(0).code, 95)
    _ = finish_diagnostics^
    var redactions = counts.value().redactions
    var small = PreparedMemory(1, 2048)
    var refused_logger = Logger(
        .info, diagnostics.try_clone(), Ordinary(counts.try_clone()), small
    )
    refused_logger.emit(
        LogEvent(.info, TelemetryText("no redactor frame"), TraceContext())
    )
    assert_equal(counts.value().redactions, redactions)
    var refusal = diagnostics.drain()
    assert_equal(
        refusal.get(0).kind() == Defect.library(.ProviderCapacityFull).kind(),
        True,
    )
    _ = refusal^
    var sink_controls = PreparedMemory(4, 2048)
    var sink_states = PreparedMemory(1, 2048)
    var sink_text = PreparedMemory(1, 128)
    var sink_tables = PreparedMemory(2, 2048)
    var messages = Region[DiagnosticMessages](
        RegionKey[DiagnosticMessages](), 1, 1024
    )
    var pages = Region[DiagnosticPages](RegionKey[DiagnosticPages](), 1, 1024)
    var sink = PreparedDiagnostics.prepare(
        sink_states,
        messages^,
        sink_text,
        pages^,
        sink_tables,
        sink_controls,
        PreparedDiagnosticCapacity(1, 1, 64, 1),
        .discard_newest,
    )
    var selected = Logger(
        .info, diagnostics.try_clone(), Ordinary(counts.try_clone()), controls
    ).with_prepared_diagnostics(sink.try_clone())
    selected.emit(LogEvent(.error, TelemetryText("first"), TraceContext()))
    selected.emit(
        LogEvent(
            .error, TelemetryText("overflow selected sink"), TraceContext()
        )
    )
    var ordinary_empty = diagnostics.drain()
    assert_equal(len(ordinary_empty), 0)
    var prepared_error = sink.try_drain()
    assert_equal(len(prepared_error), 1)
    assert_equal(prepared_error.get(0).message(), "ordinary backend")
    assert_equal(prepared_error.discarded(), UInt(1))
    print(
        "telemetry services: filtering, prepared redaction, sticky refusal and"
        " isolated start/write/finish: PASS"
    )
