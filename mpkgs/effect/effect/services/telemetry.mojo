"""Typed telemetry records and environment-selected instrumentation services."""
from ..runtime.trace import (
    Annotations,
    SharedAnnotations,
    SpanId,
    TraceContext,
    TraceSnapshot,
)
from ..core.capture import require_owned_capture
from ..core.defect import Defect, LibraryDefect
from ..memory.layout import MemoryLayout
from ..memory.storage import PreparedMemory, SharedSlot, MemoryError
from ..encoding.bytes import SharedPreparedBytes
from ..encoding.text import RegionalText
from ..time.schedule import Duration
from .diagnostics import Diagnostics, DiagnosticCapacity, DiagnosticOverflow
from .prepared_diagnostics import PreparedDiagnostics
from .prepared_trace import (
    PreparedTracePool,
    PreparedTraceContext,
    PreparedTraceAnnotations,
    PreparedTraceCapacity,
)


struct TelemetryText(Movable):
    """Dynamic text snapshots R bytes; prepared and static text retain their backing.
    """

    var _ordinary: Optional[RegionalText]
    var _prepared: Optional[SharedPreparedBytes]
    var _static: StaticString

    def __init__(out self, text: StaticString):
        self._ordinary = None
        self._prepared = None
        self._static = text

    def __init__(
        out self, var text: String, controls: PreparedMemory
    ) raises MemoryError:
        self._ordinary = RegionalText.from_text(StringSpan(text), controls)
        self._prepared = None
        self._static = ""

    def __init__(out self, var text: SharedPreparedBytes) raises MemoryError:
        try:
            _ = StringSpan(from_utf8=text.as_span())
        except:
            raise MemoryError(MemoryError.InvalidLayout)
        self._ordinary = None
        self._prepared = text^
        self._static = ""

    def try_clone(self) raises MemoryError -> Self:
        var result = Self(self._static)
        if self._ordinary:
            result._ordinary = self._ordinary.value().try_clone()
        if self._prepared:
            result._prepared = self._prepared.value().try_clone()
        return result^

    def as_str(self) -> StringSpan[origin_of(self)]:
        if self._ordinary:
            var bytes = self._ordinary.value().as_span()
            return StringSpan(
                unsafe_from_utf8=Span(
                    unsafe_ptr=Pointer[UInt8, origin_of(self)](
                        unsafe_from_address=Int(bytes.unsafe_ptr())
                    ),
                    length=len(bytes),
                )
            )
        if self._prepared:
            var bytes = self._prepared.value().as_span()
            return StringSpan(
                unsafe_from_utf8=Span(
                    unsafe_ptr=Pointer[UInt8, origin_of(self)](
                        unsafe_from_address=Int(bytes.unsafe_ptr())
                    ),
                    length=len(bytes),
                )
            )
        var bytes = self._static.as_bytes()
        return StringSpan(
            unsafe_from_utf8=Span(
                unsafe_ptr=Pointer[UInt8, origin_of(self)](
                    unsafe_from_address=Int(bytes.unsafe_ptr())
                ),
                length=len(bytes),
            )
        )


@fieldwise_init
struct LogLevel(Comparable, Equatable, ImplicitlyCopyable, Writable):
    var code: Int
    comptime debug = Self(0)
    comptime info = Self(1)
    comptime warn = Self(2)
    comptime error = Self(3)

    def __eq__(self, other: Self) -> Bool:
        return self.code == other.code

    def __lt__(self, other: Self) -> Bool:
        return self.code < other.code

    def write_to(self, mut writer: Some[Writer]):
        if self == .debug:
            writer.write("Debug")
        elif self == .info:
            writer.write("Info")
        elif self == .warn:
            writer.write("Warn")
        else:
            writer.write("Error")


@fieldwise_init
struct LogEvent(Movable):
    var level: LogLevel
    var message: TelemetryText
    var context: TraceContext


@fieldwise_init
struct PreparedLogEvent[message_origin: ImmOrigin, context_origin: ImmOrigin](
    ImplicitlyCopyable
):
    var level: LogLevel
    var message: StringSpan[Self.message_origin]
    var _context: Pointer[PreparedTraceContext, Self.context_origin]

    def context(self) -> ref[Self.context_origin] PreparedTraceContext:
        return self._context[]


@fieldwise_init
struct SpanOutcome(Equatable, ImplicitlyCopyable, Writable):
    var code: Int
    comptime succeeded = Self(0)
    comptime failed = Self(1)
    comptime defected = Self(2)
    comptime interrupted = Self(3)
    comptime abandoned = Self(4)

    def __eq__(self, other: Self) -> Bool:
        return self.code == other.code

    def write_to(self, mut writer: Some[Writer]):
        if self == .succeeded:
            writer.write("Succeeded")
        elif self == .failed:
            writer.write("Failed")
        elif self == .defected:
            writer.write("Defected")
        elif self == .interrupted:
            writer.write("Interrupted")
        else:
            writer.write("Abandoned")


@fieldwise_init
struct SpanStart(Movable):
    var name: TelemetryText
    var parent: Optional[SpanId]
    var annotations: SharedAnnotations
    var time: Duration

    def into_parts(
        deinit self,
    ) -> Tuple[TelemetryText, Optional[SpanId], SharedAnnotations, Duration]:
        return (self.name^, self.parent^, self.annotations^, self.time)


@fieldwise_init
struct PreparedSpanStart[name_origin: ImmOrigin, context_origin: ImmOrigin](
    ImplicitlyCopyable
):
    var name: StringSpan[Self.name_origin]
    var _context: Pointer[PreparedTraceContext, Self.context_origin]
    var time: Duration

    def context(self) -> ref[Self.context_origin] PreparedTraceContext:
        return self._context[]

    def parent(self) -> Optional[StringSpan[Self.context_origin]]:
        return self._context[].span()


@fieldwise_init
struct SpanFinish(Movable):
    var id: SpanId
    var outcome: SpanOutcome
    var cleanup_failed: Bool
    var time: Duration


trait Logging(Deinitable, Movable):
    """Owning backend. Borrowed prepared events remain origin-polymorphic."""

    comptime prepared: Bool

    def redact(self, source: SharedAnnotations) raises Defect -> Annotations:
        raise Defect.library(LibraryDefect.OrdinaryLoggingRoleUnavailable)

    def write(self, event: LogEvent) raises Defect:
        raise Defect.library(LibraryDefect.OrdinaryLoggingRoleUnavailable)

    def redact_prepared(
        self, source: PreparedTraceContext, mut output: PreparedTraceAnnotations
    ) raises Defect:
        raise Defect.library(LibraryDefect.PreparedLoggingRoleUnavailable)

    def write_prepared[
        message_origin: ImmOrigin, context_origin: ImmOrigin
    ](
        self, event: PreparedLogEvent[message_origin, context_origin]
    ) raises Defect:
        raise Defect.library(LibraryDefect.PreparedLoggingRoleUnavailable)


trait LoggerService(Deinitable, Movable):
    def emit(self, var event: LogEvent):
        ...

    def enabled(self, level: LogLevel) -> Bool:
        ...


struct Logger[B: Logging](LoggerService):
    """Shared typed backend; callback storage and annotation owners use selected R controls.
    """

    var _minimum: LogLevel
    var _backend: SharedSlot[Self.B]
    var _diagnostics: Diagnostics
    var _prepared_diagnostics: Optional[PreparedDiagnostics]
    var _pool: Optional[PreparedTracePool]
    var _annotations: PreparedMemory

    def __init__(
        out self,
        minimum: LogLevel,
        var diagnostics: Diagnostics,
        var backend: Self.B,
        controls: PreparedMemory,
        var pool: Optional[PreparedTracePool] = None,
    ) raises MemoryError:
        require_owned_capture[Self.B]()
        comptime if Self.B.prepared:
            if not pool:
                raise MemoryError(MemoryError.InvalidLayout)
        self._minimum = minimum
        self._annotations = controls.try_clone()
        self._backend = controls.reserve[Self.B]().initialize(backend^).share()
        self._diagnostics = diagnostics^
        self._prepared_diagnostics = None
        self._pool = pool^

    @staticmethod
    def new(
        minimum: LogLevel,
        var diagnostics: Diagnostics,
        var backend: Self.B,
        controls: PreparedMemory,
    ) raises MemoryError -> Self:
        return Self(minimum, diagnostics^, backend^, controls)

    @staticmethod
    def new_with_storage(
        controls: PreparedMemory,
        minimum: LogLevel,
        var diagnostics: Diagnostics,
        var backend: Self.B,
    ) raises MemoryError -> Self:
        return Self(minimum, diagnostics^, backend^, controls)

    @staticmethod
    def new_prepared(
        controls: PreparedMemory,
        minimum: LogLevel,
        var diagnostics: Diagnostics,
        var pool: PreparedTracePool,
        var backend: Self.B,
    ) raises MemoryError -> Self:
        comptime assert (
            Self.B.prepared
        ), "new_prepared requires a prepared logging backend"
        return Self(minimum, diagnostics^, backend^, controls, pool^)

    @staticmethod
    def prepared_layout() -> MemoryLayout:
        return MemoryLayout.of[Self.B]()

    def try_clone(self) raises MemoryError -> Self:
        var pool: Optional[PreparedTracePool] = None
        if self._pool:
            pool = self._pool.value().try_clone()
        var prepared: Optional[PreparedDiagnostics] = None
        if self._prepared_diagnostics:
            prepared = self._prepared_diagnostics.value().try_clone()
        return Self(
            unsafe_backend=self._backend.try_clone(),
            minimum=self._minimum,
            diagnostics=self._diagnostics.try_clone(),
            prepared=prepared^,
            pool=pool^,
            annotations=self._annotations.try_clone(),
        )

    def __init__(
        out self,
        *,
        var unsafe_backend: SharedSlot[Self.B],
        minimum: LogLevel,
        var diagnostics: Diagnostics,
        var prepared: Optional[PreparedDiagnostics],
        var pool: Optional[PreparedTracePool],
        var annotations: PreparedMemory,
    ):
        self._backend = unsafe_backend^
        self._minimum = minimum
        self._diagnostics = diagnostics^
        self._prepared_diagnostics = prepared^
        self._pool = pool^
        self._annotations = annotations^

    def enabled(self, level: LogLevel) -> Bool:
        return level >= self._minimum

    def diagnostics(ref self) -> ref[self] Diagnostics:
        return self._diagnostics

    def prepared_diagnostics(
        ref self,
    ) -> ref[self] Optional[PreparedDiagnostics]:
        return self._prepared_diagnostics

    def with_prepared_diagnostics(
        deinit self, var diagnostics: PreparedDiagnostics
    ) -> Self:
        self._prepared_diagnostics = diagnostics^
        return self^

    def _record(self, var defect: Defect):
        if self._prepared_diagnostics:
            try:
                _ = self._prepared_diagnostics.value().record_defect(defect)
            except:
                pass
        else:
            self._diagnostics.record(defect^)

    def emit_prepared[
        pair_origin: ImmOrigin
    ](
        self,
        level: LogLevel,
        message: StringSpan,
        inherited: TraceContext,
        annotations: Span[
            mut=False,
            Tuple[StringSpan[pair_origin], StringSpan[pair_origin]],
            _,
        ],
    ) raises MemoryError:
        comptime if not Self.B.prepared:
            raise MemoryError(MemoryError.UnsupportedRunContract)
        else:
            if not self.enabled(level):
                return
            var input = self._pool.value().try_store_with_context(
                inherited, annotations
            )
            # Both output admissions precede the callback. Its own Defect stays
            # separate from sticky capacity failure, which prevents publication.
            var output = self._pool.value()._begin(input.span())
            var failure: Optional[Defect] = None
            try:
                self._backend.value().redact_prepared(input, output)
            except error:
                failure = error^
            _ = self._backend
            var context = output^._finish()
            if failure:
                self._record(failure.take())
                return
            var event = PreparedLogEvent(level, message, Pointer(to=context))
            try:
                self._backend.value().write_prepared(event)
            except error:
                self._record(error^)
            _ = self._backend

    def emit(self, var event: LogEvent):
        if not self.enabled(event.level):
            return
        comptime if Self.B.prepared:
            var empty = Span[
                mut=False, Tuple[StaticString, StaticString], ImmStaticOrigin
            ]()
            try:
                self.emit_prepared(
                    event.level, event.message.as_str(), event.context, empty
                )
            except error:
                self._record(Defect.library(.ProviderCapacityFull))
        else:
            try:
                # Reserve before redaction: refusal must skip instrumentation.
                var reservation = self._annotations.reserve[Annotations]()
                var redacted: Optional[Annotations] = None
                var failure: Optional[Defect] = None
                try:
                    redacted = self._backend.value().redact(
                        event.context.annotations
                    )
                except error:
                    failure = error^
                _ = self._backend
                if failure:
                    self._record(failure.take())
                    return
                var annotations = redacted.take()
                event.context.annotations = (
                    SharedAnnotations.from_prepared_owner(
                        reservation^.initialize(annotations^).share(),
                        self._annotations,
                    )
                )
                try:
                    self._backend.value().write(event)
                except error:
                    self._record(error^)
                _ = self._backend
            except error:
                self._record(Defect.library(.ProviderCapacityFull))


trait HasLogger(Movable):
    comptime LoggerType: LoggerService

    def logger(ref self) -> ref[self] Self.LoggerType:
        ...


trait Tracing(Deinitable, Movable):
    comptime redacts: Bool
    comptime prepared: Bool

    def redact(self, source: SharedAnnotations) raises Defect -> Annotations:
        raise Defect.library(LibraryDefect.TracingRedactorUnavailable)

    def redact_prepared(
        self, source: PreparedTraceContext, mut output: PreparedTraceAnnotations
    ) raises Defect:
        raise Defect.library(LibraryDefect.TracingRedactorUnavailable)

    def start(self, event: SpanStart) raises Defect -> Optional[SpanId]:
        raise Defect.library(LibraryDefect.TracingRedactorUnavailable)

    def start_prepared[
        name_origin: ImmOrigin, context_origin: ImmOrigin
    ](
        self, event: PreparedSpanStart[name_origin, context_origin]
    ) raises Defect -> Optional[SpanId]:
        raise Defect.library(LibraryDefect.TracingRedactorUnavailable)

    def finish(self, event: SpanFinish) raises Defect:
        ...


trait TracerService(Deinitable, Movable):
    def try_clone(self) raises MemoryError -> Self:
        ...

    def begin(self, var event: SpanStart) -> Optional[SpanId]:
        ...

    def end(self, event: SpanFinish):
        ...

    def record(self, var defect: Defect):
        ...


struct Tracer[B: Tracing](TracerService):
    var _backend: SharedSlot[Self.B]
    var _annotations: PreparedMemory
    var _diagnostics: Diagnostics
    var _prepared_diagnostics: Optional[PreparedDiagnostics]
    var _pool: Optional[PreparedTracePool]

    def __init__(
        out self,
        var diagnostics: Diagnostics,
        var backend: Self.B,
        controls: PreparedMemory,
        var pool: Optional[PreparedTracePool] = None,
    ) raises MemoryError:
        require_owned_capture[Self.B]()
        comptime if Self.B.prepared:
            if not pool:
                raise MemoryError(MemoryError.InvalidLayout)
        self._backend = controls.reserve[Self.B]().initialize(backend^).share()
        self._annotations = controls.try_clone()
        self._diagnostics = diagnostics^
        self._prepared_diagnostics = None
        self._pool = pool^

    def __init__(
        out self,
        *,
        var unsafe_backend: SharedSlot[Self.B],
        var annotations: PreparedMemory,
        var diagnostics: Diagnostics,
        var prepared: Optional[PreparedDiagnostics],
        var pool: Optional[PreparedTracePool],
    ):
        self._backend = unsafe_backend^
        self._annotations = annotations^
        self._diagnostics = diagnostics^
        self._prepared_diagnostics = prepared^
        self._pool = pool^

    @staticmethod
    def new(
        var diagnostics: Diagnostics,
        var backend: Self.B,
        controls: PreparedMemory,
    ) raises MemoryError -> Self:
        return Self(diagnostics^, backend^, controls)

    @staticmethod
    def new_with_storage(
        controls: PreparedMemory,
        var diagnostics: Diagnostics,
        var backend: Self.B,
    ) raises MemoryError -> Self:
        return Self(diagnostics^, backend^, controls)

    @staticmethod
    def new_prepared(
        controls: PreparedMemory,
        var diagnostics: Diagnostics,
        var pool: PreparedTracePool,
        var backend: Self.B,
    ) raises MemoryError -> Self:
        comptime assert (
            Self.B.prepared
        ), "new_prepared requires a prepared tracing backend"
        return Self(diagnostics^, backend^, controls, pool^)

    @staticmethod
    def prepared_layout() -> MemoryLayout:
        return MemoryLayout.of[Self.B]()

    @staticmethod
    def new_with_start(
        var diagnostics: Diagnostics,
        var backend: Self.B,
        controls: PreparedMemory,
    ) raises MemoryError -> Self:
        comptime assert (
            not Self.B.redacts
        ), "new_with_start delegates redaction to start"
        return Self(diagnostics^, backend^, controls)

    @staticmethod
    def new_with_start_with_storage(
        controls: PreparedMemory,
        var diagnostics: Diagnostics,
        var backend: Self.B,
    ) raises MemoryError -> Self:
        return Self.new_with_start(diagnostics^, backend^, controls)

    def try_clone(self) raises MemoryError -> Self:
        var pool: Optional[PreparedTracePool] = None
        if self._pool:
            pool = self._pool.value().try_clone()
        var prepared: Optional[PreparedDiagnostics] = None
        if self._prepared_diagnostics:
            prepared = self._prepared_diagnostics.value().try_clone()
        return Self(
            unsafe_backend=self._backend.try_clone(),
            annotations=self._annotations.try_clone(),
            diagnostics=self._diagnostics.try_clone(),
            prepared=prepared^,
            pool=pool^,
        )

    def diagnostics(ref self) -> ref[self] Diagnostics:
        return self._diagnostics

    def prepared_diagnostics(
        ref self,
    ) -> ref[self] Optional[PreparedDiagnostics]:
        return self._prepared_diagnostics

    def with_prepared_diagnostics(
        deinit self, var diagnostics: PreparedDiagnostics
    ) -> Self:
        self._prepared_diagnostics = diagnostics^
        return self^

    def record(self, var defect: Defect):
        if self._prepared_diagnostics:
            try:
                _ = self._prepared_diagnostics.value().record_defect(defect)
            except:
                pass
        else:
            self._diagnostics.record(defect^)

    def begin_prepared[
        pair_origin: ImmOrigin
    ](
        self,
        name: StringSpan,
        inherited: TraceContext,
        annotations: Span[
            mut=False,
            Tuple[StringSpan[pair_origin], StringSpan[pair_origin]],
            _,
        ],
        time: Duration,
    ) raises MemoryError -> Optional[SpanId]:
        comptime if not Self.B.prepared:
            raise MemoryError(MemoryError.UnsupportedRunContract)
        else:
            var input = self._pool.value().try_store_with_context(
                inherited, annotations
            )
            var id: Optional[SpanId] = None
            comptime if Self.B.redacts:
                var output = self._pool.value()._begin(input.span())
                var failure: Optional[Defect] = None
                try:
                    self._backend.value().redact_prepared(input, output)
                except error:
                    failure = error^
                _ = self._backend
                var context = output^._finish()
                if failure:
                    self.record(failure.take())
                    return None
                var event = PreparedSpanStart(name, Pointer(to=context), time)
                try:
                    id = self._backend.value().start_prepared(event)
                except error:
                    self.record(error^)
                _ = self._backend
                return id^
            else:
                var event = PreparedSpanStart(name, Pointer(to=input), time)
                try:
                    id = self._backend.value().start_prepared(event)
                except error:
                    self.record(error^)
                _ = self._backend
                return id^

    def begin(self, var event: SpanStart) -> Optional[SpanId]:
        comptime if Self.B.prepared:
            var empty = Span[
                mut=False, Tuple[StaticString, StaticString], ImmStaticOrigin
            ]()
            var name, parent, annotations, time = event^.into_parts()
            var inherited = TraceContext(annotations^, parent^)
            try:
                return self.begin_prepared(
                    name.as_str(),
                    inherited,
                    empty,
                    time,
                )
            except:
                self.record(Defect.library(.ProviderCapacityFull))
                return None
        else:
            comptime if Self.B.redacts:
                try:
                    var reservation = self._annotations.reserve[Annotations]()
                    var redacted: Optional[Annotations] = None
                    var failure: Optional[Defect] = None
                    try:
                        redacted = self._backend.value().redact(
                            event.annotations
                        )
                    except error:
                        failure = error^
                    _ = self._backend
                    if failure:
                        self.record(failure.take())
                        return None
                    var annotations = redacted.take()
                    event.annotations = SharedAnnotations.from_prepared_owner(
                        reservation^.initialize(annotations^).share(),
                        self._annotations,
                    )
                except error:
                    self.record(Defect.library(.ProviderCapacityFull))
                    return None
            var id: Optional[SpanId] = None
            try:
                id = self._backend.value().start(event)
            except error:
                self.record(error^)
            _ = self._backend
            return id^

    def end(self, event: SpanFinish):
        try:
            self._backend.value().finish(event)
        except error:
            self.record(error^)
        _ = self._backend


trait HasTracer(Movable):
    comptime TracerType: TracerService

    def tracer(ref self) -> ref[self] Self.TracerType:
        ...
