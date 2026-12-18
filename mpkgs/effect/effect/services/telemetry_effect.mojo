"""Cold context-scoped telemetry over the existing Effect pending cursor."""
from .telemetry import (
    TelemetryText,
    LogLevel,
    LogEvent,
    SpanOutcome,
    SpanStart,
    SpanFinish,
    HasLogger,
    HasTracer,
)
from ..runtime.trace import TraceContext, SharedAnnotations, SpanId
from ..runtime.poll import ComposedOperation, RunContext
from ..core.capture import UnsafeAuditedCapture, require_owned_capture
from ..core.computation import (
    Effect,
    Exit,
    HasMemory,
    _GraphState,
    EffectConstruction,
)
from ..core.outcome import (
    LibraryDefect,
    FailureReason,
    Refusal,
    Defect,
    ProviderFailure,
    Finalization,
    PrimaryOutcome,
)
from ..memory.storage import PreparedMemory, MemoryError
from ..time.schedule import HasClock, Duration


def _trace[
    E: Movable & Deinitable, R: HasMemory
](capture: NoneType, mut environment: R, mut context: RunContext) -> Exit[
    TraceContext, E
]:
    try:
        return Exit[TraceContext, E].success(context.trace.try_clone())
    except error:
        return Exit[TraceContext, E].failure(
            FailureReason[E].defected(Defect.from_memory(error))
        )


def trace_context[
    E: Movable & Deinitable, R: HasMemory, on_memory: def(MemoryError) thin -> E
](mut storage: PreparedMemory) -> Effect[TraceContext, E, R]:
    return Effect[TraceContext, E, R].leaf_context[
        NoneType, _trace[E, R], on_memory
    ](None, storage)


@fieldwise_init
struct _Log(Movable):
    var level: LogLevel
    var message: TelemetryText


def _log[
    E: Movable & Deinitable, R: HasMemory & HasLogger
](capture: _Log, mut environment: R, mut context: RunContext) -> Exit[
    NoneType, E
]:
    try:
        var trace = context.trace.try_clone()
        var message = capture.message.try_clone()
        environment.logger().emit(LogEvent(capture.level, message^, trace^))
        return Exit[NoneType, E].success(None)
    except error:
        return Exit[NoneType, E].failure(
            FailureReason[E].defected(Defect.from_memory(error))
        )


def log[
    E: Movable & Deinitable,
    R: HasMemory & HasLogger,
    on_memory: def(MemoryError) thin -> E,
](
    level: LogLevel, var message: TelemetryText, mut storage: PreparedMemory
) -> Effect[NoneType, E, R]:
    return Effect[NoneType, E, R].leaf_context[_Log, _log[E, R], on_memory](
        _Log(level, message^), storage
    )


@fieldwise_init
struct _Annotated[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](Movable):
    var body: Effect[Self.A, Self.E, Self.R]
    var annotations: SharedAnnotations
    var construction: Optional[EffectConstruction[Self.E, Self.R]]


struct _ContextBody[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](Movable, UnsafeAuditedCapture):
    var body: Optional[Effect[Self.A, Self.E, Self.R]]
    var cursor: Optional[_GraphState[Self.A, Self.E, Self.R]]
    var trace: Optional[TraceContext]
    var loss_context: Optional[RunContext]
    var failure: Optional[FailureReason[Self.E]]
    var environment: Pointer[Self.R, MutUnsafeUntrackedOrigin]
    var root: Int
    var done: Bool
    var construction: Optional[EffectConstruction[Self.E, Self.R]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        # The sole erased borrow points to the same parent R retained by the
        # admitted pending frame. The child cursor retires before its recipe.
        # loss_context is constructed only by RunContext._cleanup_context:
        # owned readiness/bank/memory handles, no borrowed step-frame pointer.
        # Its trace is cleared; this frame's owned child trace is installed at loss.
        require_owned_capture[Effect[Self.A, Self.E, Self.R]]()
        require_owned_capture[TraceContext]()
        require_owned_capture[EffectConstruction[Self.E, Self.R]]()

    def __init__(
        out self, *, unsafe_environment: Pointer[Self.R, MutUnsafeUntrackedOrigin]
    ):
        self.body = None
        self.cursor = None
        self.trace = None
        self.loss_context = None
        self.failure = None
        self.environment = unsafe_environment
        self.root = unsafe_environment[].memory()._allocation_identity()
        self.done = False
        self.construction = None

    def __deinit__(deinit self):
        _ = self.cursor^
        _ = self.body^

    def retain_loss_context(mut self, context: RunContext) raises MemoryError:
        var saved = context._cleanup_context()
        saved.trace = TraceContext()
        saved.mask_depth = 0
        saved._work_frames = context.work_memory(self.environment[].memory())
        self.loss_context = saved^

    def capacity(self, error: MemoryError) -> FailureReason[Self.E]:
        if self.construction:
            return FailureReason[Self.E].expected(
                self.construction.value().capacity_error(error)
            )
        return FailureReason[Self.E].defected(Defect.from_memory(error))

    def interrupted(mut self):
        if self.cursor:
            self.cursor.value()._request_interrupt()

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.A, Self.E]]:
        if self.done:
            return None
        if self.failure:
            self.done = True
            return Exit[Self.A, Self.E].failure(self.failure.take())
        if (
            not self.body
            or not self.trace
            or self.root != self.environment[].memory()._allocation_identity()
        ):
            self.done = True
            return Exit[Self.A, Self.E].failure(
                FailureReason[Self.E].defected(
                    Defect.library(LibraryDefect.TelemetryContextOwnerLost)
                )
            )
        var parent = context.trace^
        context.trace = self.trace.take()
        var result = self.cursor.value()._unsafe_poll(
            self.body.value(), self.environment[], context
        )
        self.trace = context.trace^
        context.trace = parent^
        if result:
            self.done = True
            self.cursor = None
            self.body = None
        return result^

    def loss(mut self) -> FailureReason[Self.E]:
        self.done = True
        var result: Optional[FailureReason[Self.E]] = None
        if self.cursor and self.body:
            var context = RunContext()
            if self.loss_context:
                context = self.loss_context.take()
            context.request_cancel()
            if self.trace:
                context.trace = self.trace.take()
            result = self.cursor.value()._unsafe_settle_driver_loss(
                self.body.value(), self.environment[], context
            )
        self.cursor = None
        self.body = None
        if result:
            return result.take()
        return FailureReason[Self.E].defected(
            Defect.library(LibraryDefect.RunDriverDropped)
        )


@fieldwise_init
struct _AnnotationOperation[
    Value: Movable & Deinitable, ErrorType: Movable & Deinitable, R: HasMemory
](ComposedOperation):
    comptime A = Self.Value
    comptime E = FailureReason[Self.ErrorType]
    var state: _ContextBody[Self.A, Self.ErrorType, Self.R]

    @staticmethod
    def create(
        capture: _Annotated[Self.A, Self.ErrorType, Self.R],
        mut environment: Self.R,
        context: RunContext,
    ) -> Self:
        var operation = Self(
            _ContextBody[Self.A, Self.ErrorType, Self.R](
                unsafe_environment=Pointer[Self.R, MutUnsafeUntrackedOrigin](
                    unsafe_from_address=Int(Pointer(to=environment))
                )
            )
        )
        try:
            if capture.construction:
                operation.state.construction = (
                    capture.construction.value().try_clone()
                )
            operation.state.body = capture.body.try_clone_shared()
            operation.state.cursor = _GraphState[
                Self.A, Self.ErrorType, Self.R
            ]()
            operation.state.retain_loss_context(context)
            var trace = context.trace.try_clone()
            var memory = context.work_memory(environment.memory())
            trace.annotations = trace.annotations.merge(
                capture.annotations, memory
            )
            operation.state.trace = trace^
        except error:
            if capture.construction:
                operation.state.failure = Self.E.expected(
                    capture.construction.value().capacity_error(error)
                )
            else:
                operation.state.failure = Self.E.defected(
                    Defect.from_memory(error)
                )
        return operation^

    @staticmethod
    def create_prepared(
        capture: _Annotated[Self.A, Self.ErrorType, Self.R],
        mut environment: Self.R,
        context: RunContext,
    ) raises MemoryError -> Self:
        return Self.create(capture, environment, context)

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.A, Self.ErrorType]]:
        return self.state.poll(context)

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        self.state.interrupted()

    def settle_driver_loss(mut self) -> Self.E:
        return self.state.loss()


def annotate[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    on_memory: def(MemoryError) thin -> E,
](
    var body: Effect[A, E, R],
    var annotations: SharedAnnotations,
    mut storage: PreparedMemory,
) -> Effect[A, E, R]:
    if annotations.count() == 0:
        return body^
    var bound = body._unsafe_cleanup_bound
    try:
        var retained = body._try_clone_preserving_refusal(storage)
        comptime Op = _AnnotationOperation[A, E, R]
        var result = Effect[A, E, R].pending_reason[
            _Annotated[A, E, R], Op, Op.create, on_memory
        ](_Annotated(retained^, annotations^, None), storage)
        result._unsafe_cleanup_bound = bound
        return result^
    except error:
        return Effect[A, E, R].refused(error^, on_memory)


def annotate_with_storage[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory,
    on_memory: def(MemoryError) thin -> E,
](
    var body: Effect[A, E, R],
    var annotations: SharedAnnotations,
    mut storage: PreparedMemory,
) -> Effect[A, E, R]:
    return annotate[A, E, R, on_memory](body^, annotations^, storage)


@fieldwise_init
struct _Named[A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory](
    Movable
):
    var body: Effect[Self.A, Self.E, Self.R]
    var name: TelemetryText
    var construction: Optional[EffectConstruction[Self.E, Self.R]]


struct _SpanOperation[
    Value: Movable & Deinitable,
    ErrorType: Movable & Deinitable,
    R: HasMemory & HasTracer & HasClock,
](ComposedOperation, UnsafeAuditedCapture):
    comptime A = Self.Value
    comptime E = FailureReason[Self.ErrorType]
    var state: _ContextBody[Self.A, Self.ErrorType, Self.R]
    var tracer: Optional[Self.R.TracerType]
    var id: Optional[SpanId]
    var name: Optional[TelemetryText]
    var started: Duration
    var began: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[_ContextBody[Self.A, Self.ErrorType, Self.R]]()
        require_owned_capture[Self.R.TracerType]()
        require_owned_capture[SpanId]()
        require_owned_capture[TelemetryText]()

    def __init__(
        out self, var state: _ContextBody[Self.A, Self.ErrorType, Self.R]
    ):
        self.state = state^
        self.tracer = None
        self.id = None
        self.name = None
        self.started = Duration()
        self.began = False

    def __deinit__(deinit self):
        # Kernel settlement normally consumes id. This is the source guard's
        # final abandonment path; parent R still outlives its pending frame.
        self.finish(.abandoned, False)

    @staticmethod
    def create(
        capture: _Named[Self.A, Self.ErrorType, Self.R],
        mut environment: Self.R,
        context: RunContext,
    ) -> Self:
        var operation = Self(
            _ContextBody[Self.A, Self.ErrorType, Self.R](
                unsafe_environment=Pointer[Self.R, MutUnsafeUntrackedOrigin](
                    unsafe_from_address=Int(Pointer(to=environment))
                )
            )
        )
        try:
            if capture.construction:
                operation.state.construction = (
                    capture.construction.value().try_clone()
                )
            operation.state.body = capture.body.try_clone_shared()
            operation.state.cursor = _GraphState[
                Self.A, Self.ErrorType, Self.R
            ]()
            operation.state.retain_loss_context(context)
            operation.state.trace = context.trace.try_clone()
            operation.name = capture.name.try_clone()
        except error:
            if capture.construction:
                operation.state.failure = Self.E.expected(
                    capture.construction.value().capacity_error(error)
                )
            else:
                operation.state.failure = Self.E.defected(
                    Defect.from_memory(error)
                )
        return operation^

    def begin(mut self, context: RunContext):
        self.began = True
        if not self.state.trace or self.state.failure or context.interrupted():
            return
        try:
            self.tracer = self.state.environment[].tracer().try_clone()
        except error:
            self.state.environment[].tracer().record(Defect.from_memory(error))
            return
        # Retention failures here affect the application just as trace_context;
        # backend callbacks themselves are isolated by the selected tracer.
        try:
            var parent: Optional[SpanId] = None
            if self.state.trace.value().span:
                parent = self.state.trace.value().span.value().try_clone()
            var annotations = self.state.trace.value().annotations.try_clone()
            self.started = self.state.environment[].clock().now()
            self.id = self.tracer.value().begin(
                SpanStart(self.name.take(), parent^, annotations^, self.started)
            )
            if self.id:
                self.state.trace.value().span = self.id.value().try_clone()
        except error:
            self.state.failure = self.state.capacity(error)

    def finish(mut self, outcome: SpanOutcome, cleanup_failed: Bool):
        if self.id and self.tracer:
            var time = self.state.environment[].clock().now()
            self.tracer.value().end(
                SpanFinish(self.id.take(), outcome, cleanup_failed, time)
            )

    @staticmethod
    def create_prepared(
        capture: _Named[Self.A, Self.ErrorType, Self.R],
        mut environment: Self.R,
        context: RunContext,
    ) raises MemoryError -> Self:
        return Self.create(capture, environment, context)

    def poll(
        mut self, mut context: RunContext
    ) -> Optional[Exit[Self.A, Self.ErrorType]]:
        if not self.began:
            self.begin(context)
        var result = self.state.poll(context)
        if result:

            def success(value: Self.A) -> Tuple[SpanOutcome, Bool]:
                return (.succeeded, False)

            def failed(reason: Self.E) -> Tuple[SpanOutcome, Bool]:
                return _span_reason(reason)

            var status = result.value().visit(success, failed)
            self.finish(status[0], status[1])
        return result^

    def cancelled(self) -> Self.E:
        return Self.E.interrupted()

    def driver_lost(self) -> Self.E:
        return Self.E.defected(Defect.library(LibraryDefect.RunDriverDropped))

    def request_interrupt(mut self):
        self.state.interrupted()

    def settle_driver_loss(mut self) -> Self.E:
        var reason = self.state.loss()
        self.finish(.abandoned, False)
        return reason^


def _span_reason[
    E: Movable & Deinitable
](reason: FailureReason[E]) -> Tuple[SpanOutcome, Bool]:
    def expected(error: E) -> Tuple[SpanOutcome, Bool]:
        return (.failed, False)

    def refused(error: Refusal) -> Tuple[SpanOutcome, Bool]:
        return (.defected, False)

    def interrupted() -> Tuple[SpanOutcome, Bool]:
        return (.interrupted, False)

    def provider(error: ProviderFailure) -> Tuple[SpanOutcome, Bool]:
        return (.defected, False)

    def defect(error: Defect) -> Tuple[SpanOutcome, Bool]:
        return (.defected, False)

    def finalized(error: Finalization[E]) -> Tuple[SpanOutcome, Bool]:
        var outcome = SpanOutcome.succeeded
        if error.primary.is_failure():
            outcome = .failed
        elif error.primary.is_interrupted():
            outcome = .interrupted
        elif not error.primary.is_success():
            outcome = .defected
        return (outcome, True)

    return reason.visit(
        expected, refused, interrupted, provider, defect, finalized
    )


def with_span[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasTracer & HasClock,
    on_memory: def(MemoryError) thin -> E,
](
    var body: Effect[A, E, R],
    var name: TelemetryText,
    mut storage: PreparedMemory,
) -> Effect[A, E, R]:
    var bound = body._unsafe_cleanup_bound
    try:
        var retained = body._try_clone_preserving_refusal(storage)
        comptime Op = _SpanOperation[A, E, R]
        var result = Effect[A, E, R].pending_reason[
            _Named[A, E, R], Op, Op.create, on_memory
        ](_Named(retained^, name^, None), storage)
        result._unsafe_cleanup_bound = bound
        return result^
    except error:
        return Effect[A, E, R].refused(error^, on_memory)


def with_span_with_storage[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasTracer & HasClock,
    on_memory: def(MemoryError) thin -> E,
](
    var body: Effect[A, E, R],
    var name: TelemetryText,
    mut storage: PreparedMemory,
) -> Effect[A, E, R]:
    return with_span[A, E, R, on_memory](body^, name^, storage)


def annotate_with_storage[
    A: Movable & Deinitable, E: Movable & Deinitable, R: HasMemory
](
    var body: Effect[A, E, R],
    construction: EffectConstruction[E, R],
    var annotations: SharedAnnotations,
) -> Effect[A, E, R]:
    """Select construction capacity policy independently of the body recipe."""
    if annotations.count() == 0:
        return body^
    var bound = body._unsafe_cleanup_bound
    try:
        var storage = construction.memory().try_clone()
        var retained = body._try_clone_preserving_refusal(storage)
        comptime Op = _AnnotationOperation[A, E, R]
        var result = Effect[A, E, R].pending_reason_with_storage[
            _Annotated[A, E, R], Op, Op.create_prepared
        ](
            construction,
            _Annotated(retained^, annotations^, construction.try_clone()),
        )
        result._unsafe_cleanup_bound = bound
        return result^
    except error:
        return Effect[A, E, R].construction_refused(construction, error^)


def with_span_with_storage[
    A: Movable & Deinitable,
    E: Movable & Deinitable,
    R: HasMemory & HasTracer & HasClock,
](
    var body: Effect[A, E, R],
    construction: EffectConstruction[E, R],
    var name: TelemetryText,
) -> Effect[A, E, R]:
    """Admit the pending terminal frame before any instrumentation callback."""
    var bound = body._unsafe_cleanup_bound
    try:
        var storage = construction.memory().try_clone()
        var retained = body._try_clone_preserving_refusal(storage)
        comptime Op = _SpanOperation[A, E, R]
        var result = Effect[A, E, R].pending_reason_with_storage[
            _Named[A, E, R], Op, Op.create_prepared
        ](construction, _Named(retained^, name^, construction.try_clone()))
        result._unsafe_cleanup_bound = bound
        return result^
    except error:
        return Effect[A, E, R].construction_refused(construction, error^)
