"""Retained telemetry copies actual UTF-8 payloads into the selected region."""
from std.sys import size_of
from std.testing import assert_equal, assert_true, assert_false
from effect import (
    Effect,
    HasMemory,
    Outcome,
    FailurePolicy,
    Refusal,
    ProviderFailure,
    Defect,
    Finalization,
)
from effect import (
    MemoryPlan,
    Partition,
    RegionKey,
    PreparedMemory,
    MemoryError,
    SharedSlot,
)
from effect.runtime.trace import (
    Annotations,
    SharedAnnotations,
    SpanId,
    TraceContext,
)
from effect.encoding.owned import EncodingBytes
from effect.services.telemetry import (
    TelemetryText,
    Logging,
    Logger,
    HasLogger,
    LogEvent,
    Tracing,
    Tracer,
    SpanStart,
    SpanFinish,
)
from effect.services.diagnostics import Diagnostics
from effect.time.schedule import Duration


struct Work:
    pass


struct AnnotationBytes:
    pass


struct MessageBytes:
    pass


struct SpanBytes:
    pass


struct MergeBytes:
    pass


def caller_annotations(
    memory: PreparedMemory,
) raises MemoryError -> SharedAnnotations:
    var value = String("Québec")
    for _ in range(40):
        value += " region"
    var input = Annotations()
    input.values[String("key")] = value^
    return SharedAnnotations(input^, memory)


def inherited(
    memory: PreparedMemory, key: StaticString, value: StaticString
) raises MemoryError -> SharedAnnotations:
    var input = Annotations()
    input.values[String(key)] = String(value)
    return SharedAnnotations(input^, memory)


@fieldwise_init
struct Counts(Movable):
    var redactions: Int
    var writes: Int
    var starts: Int
    var message_ok: Bool
    var annotations_ok: Bool


@fieldwise_init
struct Backend(Logging):
    comptime prepared = False
    var counts: SharedSlot[Counts]

    def redact(self, source: SharedAnnotations) raises Defect -> Annotations:
        self.counts._unsafe_mut_pointer()[].redactions += 1
        var output = Annotations()
        output.values[String("safe")] = String("redacted")
        _ = self.counts
        return output^

    def write(self, event: LogEvent) raises Defect:
        var pointer = self.counts._unsafe_mut_pointer()
        pointer[].writes += 1
        pointer[].message_ok = event.message.as_str() == "dynamic message"
        if case .some(value) = event.context.annotations.get("safe"):
            pointer[].annotations_ok = (
                value == "redacted" and event.context.annotations.count() == 1
            )
        _ = self.counts


@fieldwise_init
struct SpanBackend(Tracing):
    comptime redacts = True
    comptime prepared = False
    var counts: SharedSlot[Counts]

    def redact(self, source: SharedAnnotations) raises Defect -> Annotations:
        self.counts._unsafe_mut_pointer()[].redactions += 1
        var output = Annotations()
        output.values[String("safe")] = String("span")
        _ = self.counts
        return output^

    def start(self, event: SpanStart) raises Defect -> Optional[SpanId]:
        var pointer = self.counts._unsafe_mut_pointer()
        pointer[].starts += 1
        if case .some(value) = event.annotations.get("safe"):
            pointer[].annotations_ok = (
                value == "span" and event.annotations.count() == 1
            )
        _ = self.counts
        return SpanId.from_u64(1)

    def finish(self, event: SpanFinish) raises Defect:
        pass


@fieldwise_init
struct Environment(HasLogger, HasMemory):
    comptime LoggerType = Logger[Backend]
    var storage: PreparedMemory
    var logging: Logger[Backend]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage

    def logger(ref self) -> ref[self] Logger[Backend]:
        return self.logging


def capacity(error: MemoryError) -> Int:
    return -error.code


struct Errors(FailurePolicy):
    comptime E = Int

    def __init__(out self):
        pass

    def refusal(self, var reason: Refusal) -> Int:
        return -reason.code

    def interruption(self) -> Int:
        return -1

    def provider_failure(self, reason: ProviderFailure) -> Int:
        return -2

    def defect(self, var reason: Defect) -> Int:
        return -3

    def finalization(self, var reason: Finalization[Int]) -> Int:
        return -4


def program(
    mut work: PreparedMemory,
    annotations: PreparedMemory,
    messages: PreparedMemory,
) raises MemoryError -> Effect[NoneType, Int, Environment]:
    var description = Annotations()
    description.values[String("token")] = String("caller secret")
    var shared = SharedAnnotations(description^, annotations)
    var text = TelemetryText(String("dynamic message"), messages)
    var logging = Effect[NoneType, Int, Environment].log[capacity](
        .info, text^, work
    )
    return logging^.annotate[capacity](shared^, work)


def main() raises:
    var plan = MemoryPlan(4 * 1024 * 1024)
    var work_region = plan.partition(Partition[Work](64, 8192))
    var annotation_region = plan.partition(Partition[AnnotationBytes](2, 1024))
    var message_region = plan.partition(Partition[MessageBytes](2, 1024))
    var span_region = plan.partition(Partition[SpanBytes](2, 1024))
    var merge_region = plan.partition(Partition[MergeBytes](8, 1024))
    var work = work_region.select(RegionKey[Work]()).try_clone()
    var annotations = annotation_region.select(
        RegionKey[AnnotationBytes]()
    ).try_clone()
    var messages = message_region.select(RegionKey[MessageBytes]()).try_clone()
    var spans = span_region.select(RegionKey[SpanBytes]()).try_clone()
    var merges = merge_region.select(RegionKey[MergeBytes]()).try_clone()
    var backing = plan^.seal()
    var snapshot = caller_annotations(annotations)
    assert_equal(snapshot.count(), 1)
    guard case .some(value) = snapshot.get("key") else:
        raise Error("missing snapshotted annotation")
    assert_equal(
        value.byte_length(), StringSpan("Québec").byte_length() + 40 * 7
    )
    assert_equal(annotations.usage().active, 2)
    assert_equal(
        annotations.usage().active_payload,
        size_of[EncodingBytes]() + 16 + 3 + value.byte_length(),
    )
    assert_equal(String(snapshot), String("SharedAnnotations(entries=1)"))
    var alias = snapshot.try_clone()
    _ = snapshot^
    var refused = False
    try:
        _ = caller_annotations(annotations)
    except error:
        refused = error.code == MemoryError.NoSlot
    assert_true(refused)
    assert_equal(merges.usage().active, 0)
    _ = alias^
    assert_equal(annotations.usage().active, 0)
    var retried = caller_annotations(annotations)
    _ = retried^
    var left = inherited(merges, "z", "last")
    var a = inherited(merges, "a", "first")
    var overlay = inherited(merges, "a", "replacement")
    var base = left.merge(a, merges)
    var merged = base.merge(overlay, merges)
    assert_equal(merged.count(), 2)
    assert_equal(merged.entry(0).value()[0], "a")
    assert_equal(merged.get("a").value(), "replacement")
    _ = merged^
    _ = base^
    _ = overlay^
    _ = a^
    _ = left^
    assert_equal(merges.usage().active, 0)
    var text = TelemetryText(String("message — UTF-8"), messages)
    var text_alias = text.try_clone()
    _ = text^
    assert_equal(text_alias.as_str(), "message — UTF-8")
    assert_equal(messages.usage().active, 2)
    _ = text_alias^
    assert_equal(messages.usage().active, 0)
    var span = SpanId(String("span — UTF-8"), spans)
    var span_alias = span.try_clone()
    _ = span^
    assert_equal(span_alias.as_str(), "span — UTF-8")
    assert_equal(spans.usage().active, 2)
    _ = span_alias^
    assert_equal(spans.usage().active, 0)
    var counts = (
        work.reserve[Counts]().initialize(Counts(0, 0, 0, False, False)).share()
    )
    var diagnostics = Diagnostics(.unbounded(), .discard_oldest, work, work)
    var logger = Logger.new_with_storage(
        work, .info, diagnostics.try_clone(), Backend(counts.try_clone())
    )
    var environment = Environment(work.try_clone(), logger^)
    var logging = program(work, annotations, messages)
    var logged = logging.run(environment, Errors())
    try:
        _ = logged^.take()
    except error:
        raise Error("regional logging effect failed")
    assert_equal(counts.value().redactions, 1)
    assert_equal(counts.value().writes, 1)
    assert_true(counts.value().message_ok)
    assert_true(counts.value().annotations_ok)
    _ = logging^
    assert_equal(annotations.usage().active, 0)
    assert_equal(messages.usage().active, 0)
    var tracer = Tracer.new_with_storage(
        work, diagnostics.try_clone(), SpanBackend(counts.try_clone())
    )
    var started = tracer.begin(
        SpanStart(TelemetryText("span"), None, SharedAnnotations(), Duration())
    )
    assert_true(Bool(started))
    assert_equal(counts.value().starts, 1)
    assert_true(counts.value().annotations_ok)
    _ = started^
    _ = tracer^
    _ = environment^
    _ = diagnostics^
    _ = counts^
    assert_equal(work.usage().active, 0)
    _ = backing^
