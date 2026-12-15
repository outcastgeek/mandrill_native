"""Context isolation and one span settlement through pending cancellation/cleanup."""
from effect import (
    prepared,
    Tracing,
    Tracer,
    SpanStart,
    SpanFinish,
    SpanOutcome,
    TelemetryText,
    Logging,
    Logger,
    HasTracer,
    HasLogger,
    LogEvent,
    annotate,
    trace_context,
    with_span,
    log,
    with_span_with_storage,
    annotate_with_storage,
    Diagnostics,
    DiagnosticCapacity,
    DiagnosticOverflow,
    SharedAnnotations,
    Annotations,
    TraceContext,
    SpanId,
    RunContext,
    PendingOperation,
    Effect,
    HasMemory,
    Exit,
    EffectConstruction,
    Outcome,
    FailureReason,
    Defect,
    Refusal,
    ProviderFailure,
    Finalization,
    FailurePolicy,
    ensuring,
    PreparedMemory,
    MemoryError,
    SharedSlot,
    HasClock,
    TestClock,
    Duration,
)
from effect.core.computation import _GraphState
from std.testing import assert_equal


@fieldwise_init
struct Counts(Movable):
    var starts: Int
    var finishes: Int
    var status: SpanOutcome
    var cleanup_failed: Bool
    var cleanups: Int
    var observed: Int
    var logs: Int


@fieldwise_init
struct Backend(Tracing):
    comptime redacts = False
    comptime prepared = False
    var counts: SharedSlot[Counts]

    def start(self, event: SpanStart) raises Defect -> Optional[SpanId]:
        self.counts._unsafe_mut_pointer()[].starts += 1
        _ = self.counts
        return SpanId.from_u64(7)

    def finish(self, event: SpanFinish) raises Defect:
        var pointer = self.counts._unsafe_mut_pointer()
        pointer[].finishes += 1
        pointer[].status = event.outcome
        pointer[].cleanup_failed = event.cleanup_failed
        _ = self.counts


@fieldwise_init
struct Logs(Logging):
    comptime prepared = False
    var counts: SharedSlot[Counts]

    def redact(self, source: SharedAnnotations) raises Defect -> Annotations:
        return Annotations()

    def write(self, event: LogEvent) raises Defect:
        self.counts._unsafe_mut_pointer()[].logs += 1
        _ = self.counts


@fieldwise_init
struct Env(HasClock, HasLogger, HasMemory, HasTracer):
    comptime TracerType = Tracer[Backend]
    comptime ClockType = TestClock
    comptime LoggerType = Logger[Logs]
    var storage: PreparedMemory
    var spans: Tracer[Backend]
    var secondary: Tracer[Backend]
    var select_secondary: Bool
    var monotonic: TestClock
    var logger_service: Logger[Logs]
    var counts: SharedSlot[Counts]

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.storage

    def tracer(ref self) -> ref[self] Self.TracerType:
        if self.select_secondary:
            return self.secondary
        return self.spans

    def clock(ref self) -> ref[self] Self.ClockType:
        return self.monotonic

    def logger(ref self) -> ref[self] Self.LoggerType:
        return self.logger_service


@fieldwise_init
struct Policy(FailurePolicy):
    comptime E = Int

    def refusal(self, var reason: Refusal) -> Int:
        return -reason.code

    def interruption(self) -> Int:
        return -20

    def provider_failure(self, reason: ProviderFailure) -> Int:
        return -30

    def defect(self, var reason: Defect) -> Int:
        return -40

    def finalization(self, var reason: Finalization[Int]) -> Int:
        return -50


def memory(error: MemoryError) -> Int:
    return -error.code


def inspect(
    capture: NoneType, mut env: Env, mut context: RunContext
) -> Exit[Int, Int]:
    if (
        context.trace.annotations.get("key").value() == "inner"
        and context.trace.span.value().as_str() == "0000000000000007"
    ):
        env.counts._unsafe_mut_pointer()[].observed += 1
    env.select_secondary = True
    return Exit[Int, Int].success(42)


def cleanup(code: Int, mut env: Env) -> Outcome[NoneType, Int]:
    env.counts._unsafe_mut_pointer()[].cleanups += 1
    if code:
        return Outcome[NoneType, Int].failure(code)
    return Outcome[NoneType, Int].success(None)


@fieldwise_init
struct Delayed(PendingOperation):
    comptime A = Int
    comptime E = FailureReason[Int]
    var polls: Int

    def poll(mut self, mut context: RunContext) -> Optional[Exit[Int, Int]]:
        self.polls += 1
        if self.polls == 1:
            return None
        if context.interrupted():
            return Exit[Int, Int].failure(Self.E.interrupted())
        return Exit[Int, Int].success(1)

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect(11, "lost"))


def delayed(capture: NoneType, mut env: Env) -> Delayed:
    return Delayed(0)


def annotations(
    value: StaticString, controls: PreparedMemory
) raises MemoryError -> SharedAnnotations:
    var entries = Annotations()
    entries.values["key"] = String(value)
    return SharedAnnotations(entries^, controls)


def body_failure(capture: NoneType, mut env: Env) -> Outcome[Int, Int]:
    return Outcome[Int, Int].failure(77)


def body_defect(capture: NoneType, mut env: Env) -> Exit[Int, Int]:
    return Exit[Int, Int].failure(
        FailureReason[Int].defected(Defect(101, "body defect"))
    )


def selected_memory(error: MemoryError) -> Int:
    return -9000 - error.code


def log_recipe(
    var message: TelemetryText, mut env: Env
) -> Effect[NoneType, Int, Env]:
    return Effect[NoneType, Int, Env].log[memory](.info, message^, env.memory())


def main() raises:
    var controls = PreparedMemory(40, 4096)
    var ordinary = PreparedMemory(8, 8192)
    var counts = (
        controls.reserve[Counts]()
        .initialize(Counts(0, 0, .succeeded, False, 0, 0, 0))
        .share()
    )
    var diagnostics = Diagnostics(
        .unbounded(), .discard_oldest, controls, ordinary
    )
    var tracer = Tracer.new_with_start(
        diagnostics.try_clone(), Backend(counts.try_clone()), controls
    )
    var logger = Logger(
        .info, diagnostics.try_clone(), Logs(counts.try_clone()), controls
    )
    var secondary_counts = (
        controls.reserve[Counts]()
        .initialize(Counts(0, 0, .succeeded, False, 0, 0, 0))
        .share()
    )
    var secondary = Tracer(
        diagnostics.try_clone(), Backend(secondary_counts.try_clone()), controls
    )
    var env = Env(
        PreparedMemory(80, 16384),
        tracer^,
        secondary^,
        False,
        TestClock(),
        logger^,
        counts.try_clone(),
    )
    var recipes = PreparedMemory(80, 16384)
    var body = Effect[Int, Int, Env].leaf_context[NoneType, inspect, memory](
        None, recipes
    )
    var span = body^.with_span[memory](TelemetryText("named"), recipes)
    var inner = span^.annotate[memory](annotations("inner", controls), recipes)
    var wrapped = inner^.annotate[memory](
        annotations("outer", controls), recipes
    )
    assert_equal(counts.value().starts, 0)
    assert_equal(wrapped.run(env, Policy()).take(), 42)
    assert_equal(counts.value().observed, 1)
    assert_equal(counts.value().finishes, 1)
    assert_equal(secondary_counts.value().finishes, 0)
    env.select_secondary = False
    assert_equal(counts.value().status == SpanOutcome.succeeded, True)
    assert_equal(env.memory().usage().active, 0)
    var inspect_context = Effect[TraceContext, Int, Env].trace_context[memory](
        recipes
    )
    var empty = inspect_context.run(env, Policy()).take()
    assert_equal(empty.annotations.count(), 0)
    assert_equal(Bool(empty.span), False)
    var logging = Effect[NoneType, Int, Env].log[memory](
        .info, TelemetryText("cold"), recipes
    )
    assert_equal(counts.value().logs, 0)
    _ = logging.run(env, Policy()).take()
    assert_equal(counts.value().logs, 1)
    comptime described = prepared[factory=log_recipe]()
    var dsl_log = described.bind_input_once[memory](
        TelemetryText("typed DSL"), recipes
    )
    assert_equal(counts.value().logs, 1)
    _ = dsl_log.run(env, Policy()).take()
    assert_equal(counts.value().logs, 2)
    var pending = Effect[Int, Int, Env].pending_reason[
        NoneType, Delayed, delayed, memory
    ](None, recipes)
    var clean = Effect[NoneType, Int, Env].leaf[Int, cleanup, memory](
        0, recipes
    )
    var protected = ensuring[Int, Int, Env, memory](pending^, clean^, recipes)
    var cancelled = with_span[Int, Int, Env, memory](
        protected^, TelemetryText("cancel"), recipes
    )
    var cursor = _GraphState[Int, Int, Env]()
    var context = RunContext()
    assert_equal(Bool(cursor._unsafe_poll(cancelled, env, context)), False)
    assert_equal(context.trace.annotations.count(), 0)
    assert_equal(Bool(context.trace.span), False)
    context.request_cancel()
    var result = cursor._unsafe_poll(cancelled, env, context)
    for _ in range(4):
        if not result:
            result = cursor._unsafe_poll(cancelled, env, context)
    assert_equal(Bool(result), True)
    assert_equal(counts.value().status == SpanOutcome.interrupted, True)
    assert_equal(counts.value().cleanups, 1)
    assert_equal(counts.value().finishes, 2)
    assert_equal(env.memory().usage().active, 0)
    var failure_body = Effect[Int, Int, Env].leaf[
        NoneType, body_failure, memory
    ](None, recipes)
    var failure_cleanup = Effect[NoneType, Int, Env].leaf[Int, cleanup, memory](
        88, recipes
    )
    var both = ensuring[Int, Int, Env, memory](
        failure_body^, failure_cleanup^, recipes
    )
    var failed_span = with_span[Int, Int, Env, memory](
        both^, TelemetryText("failed"), recipes
    )
    var failed_code = 0
    try:
        _ = failed_span.run(env, Policy()).take()
    except error:
        failed_code = error
    assert_equal(failed_code, -50)
    assert_equal(counts.value().status == SpanOutcome.failed, True)
    assert_equal(counts.value().cleanup_failed, True)
    assert_equal(counts.value().finishes, 3)
    var defect_body = Effect[Int, Int, Env].leaf_reason[
        NoneType, body_defect, memory
    ](None, recipes)
    var defect_span = with_span[Int, Int, Env, memory](
        defect_body^, TelemetryText("defect"), recipes
    )
    var defect_code = 0
    try:
        _ = defect_span.run(env, Policy()).take()
    except error:
        defect_code = error
    assert_equal(defect_code, -40)
    assert_equal(counts.value().status == SpanOutcome.defected, True)
    assert_equal(counts.value().cleanup_failed, False)
    var unfinished = Effect[Int, Int, Env].pending_reason[
        NoneType, Delayed, delayed, memory
    ](None, recipes)
    var on_loss = Effect[NoneType, Int, Env].leaf[Int, cleanup, memory](
        0, recipes
    )
    var guarded = ensuring[Int, Int, Env, memory](
        unfinished^, on_loss^, recipes
    )
    var abandoned = with_span[Int, Int, Env, memory](
        guarded^, TelemetryText("abandoned"), recipes
    )
    var lost = _GraphState[Int, Int, Env]()
    var lost_context = RunContext()
    assert_equal(Bool(lost._unsafe_poll(abandoned, env, lost_context)), False)
    _ = lost._unsafe_settle_driver_loss(abandoned, env, lost_context)
    assert_equal(counts.value().status == SpanOutcome.abandoned, True)
    assert_equal(counts.value().finishes, 5)
    assert_equal(counts.value().cleanups, 3)
    assert_equal(env.memory().usage().active, 0)
    var selected_construction = EffectConstruction[Int, Env].from_pool(
        recipes, selected_memory
    )
    var selected_body = Effect[Int, Int, Env].leaf_context[
        NoneType, inspect, memory
    ](None, recipes)
    var selected_span = selected_body^.with_span_with_storage(
        selected_construction, TelemetryText("selected")
    )
    var selected_annotations = selected_span^.annotate_with_storage(
        selected_construction, annotations("inner", controls)
    )
    assert_equal(selected_annotations.run(env, Policy()).take(), 42)
    var starts_before_refusal = counts.value().starts
    env.select_secondary = False
    env.storage = PreparedMemory(0, 16384)
    var selected_refusal = 0
    try:
        _ = selected_annotations.run(env, Policy()).take()
    except error:
        selected_refusal = error
    assert_equal(selected_refusal, -9000 - MemoryError.NoSlot)
    assert_equal(counts.value().starts, starts_before_refusal)
    print(
        "telemetry effects: cold scoped annotations/span/log, parent"
        " restoration, exact failure/cleanup and abandonment: PASS"
    )
