"""Caller-explicit tracing capacity and dedicated segment budget configurations.

ZERO default capacities or hidden budgets exist in this module: every bound is
explicitly chosen by the consumer executable and verified at compile time via
`StaticTracingCapacity` or at runtime via `validate()`.
"""

from std.ffi import c_size_t
from std.sys import size_of
from effect import LogLevel, SpanOutcome
from effect.core.capture import UnsafeAuditedCapture
from .errors import TracingError

# Maximum annotation pairs per span/log matching `effect_tracing_bridge::spans::MAX_ANNOTATION_PAIRS`.
comptime TRACING_MAX_ANNOTATION_PAIRS = 64
# Minimum control frames required by `TracingBridgeHandle` (1 `TracingStorage` + 1 prepared `Logger`).
comptime TRACING_MIN_CONTROL_FRAMES = 2
# Minimum packed bytes per annotation pair (`[key_len: usize][val_len: usize]`).
comptime TRACING_MIN_ANNOTATION_PAIR_BYTES = 2 * size_of[c_size_t]()

# Native span severity wire codes matching `effect_tracing_bridge::abi::TRACING_SPAN_LEVEL_*`
# (`0` is rejected — ZERO hidden default span level).
comptime TRACING_SPAN_LEVEL_TRACE = UInt8(1)
comptime TRACING_SPAN_LEVEL_DEBUG = UInt8(2)
comptime TRACING_SPAN_LEVEL_INFO = UInt8(3)
comptime TRACING_SPAN_LEVEL_WARN = UInt8(4)
comptime TRACING_SPAN_LEVEL_ERROR = UInt8(5)


enum SpanStatus(
    Equatable,
    TrivialRegisterPassable,
    UnsafeAuditedCapture,
    Writable,
):
    """Typed Mojo 1.3 span settlement status matching `effect.SpanOutcome` and C-ABI wire codes."""

    case succeeded
    case failed
    case defected
    case interrupted
    case abandoned

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def to_wire(self) -> UInt8:
        """Encode to the C-ABI `TRACING_OUTCOME_*` wire byte."""
        match self:
            case .succeeded:
                return UInt8(0)
            case .failed:
                return UInt8(1)
            case .defected:
                return UInt8(2)
            case .interrupted:
                return UInt8(3)
            case .abandoned:
                return UInt8(4)

    @staticmethod
    def from_wire(code: UInt8) -> Optional[Self]:
        """Decode a C-ABI `TRACING_OUTCOME_*` wire byte."""
        match code:
            case 0:
                return Self.succeeded
            case 1:
                return Self.failed
            case 2:
                return Self.defected
            case 3:
                return Self.interrupted
            case 4:
                return Self.abandoned
            case _:
                return None

    def to_span_outcome(self) -> SpanOutcome:
        match self:
            case .succeeded:
                return SpanOutcome.succeeded
            case .failed:
                return SpanOutcome.failed
            case .defected:
                return SpanOutcome.defected
            case .interrupted:
                return SpanOutcome.interrupted
            case .abandoned:
                return SpanOutcome.abandoned

    @staticmethod
    def from_span_outcome(outcome: SpanOutcome) -> Self:
        if outcome == SpanOutcome.succeeded:
            return .succeeded
        if outcome == SpanOutcome.failed:
            return .failed
        if outcome == SpanOutcome.defected:
            return .defected
        if outcome == SpanOutcome.interrupted:
            return .interrupted
        return .abandoned

    def __eq__(self, other: Self) -> Bool:
        return self.to_wire() == other.to_wire()

    def write_to(self, mut writer: Some[Writer]):
        match self:
            case .succeeded:
                writer.write("SpanStatus.succeeded")
            case .failed:
                writer.write("SpanStatus.failed")
            case .defected:
                writer.write("SpanStatus.defected")
            case .interrupted:
                writer.write("SpanStatus.interrupted")
            case .abandoned:
                writer.write("SpanStatus.abandoned")


enum LogSeverity(
    Equatable,
    TrivialRegisterPassable,
    UnsafeAuditedCapture,
    Writable,
):
    """Typed Mojo 1.3 span and log severity level for `mpkgs/effect_tracing`."""

    case trace
    case debug
    case info
    case warn
    case error

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def to_span_level_wire(self) -> UInt8:
        """Encode to the C-ABI `TRACING_SPAN_LEVEL_*` wire byte (`1..=5`)."""
        match self:
            case .trace:
                return TRACING_SPAN_LEVEL_TRACE
            case .debug:
                return TRACING_SPAN_LEVEL_DEBUG
            case .info:
                return TRACING_SPAN_LEVEL_INFO
            case .warn:
                return TRACING_SPAN_LEVEL_WARN
            case .error:
                return TRACING_SPAN_LEVEL_ERROR

    @staticmethod
    def from_span_level_wire(code: UInt8) -> Optional[Self]:
        """Decode a C-ABI `TRACING_SPAN_LEVEL_*` wire byte (`1..=5`)."""
        match code:
            case == TRACING_SPAN_LEVEL_TRACE:
                return Self.trace
            case == TRACING_SPAN_LEVEL_DEBUG:
                return Self.debug
            case == TRACING_SPAN_LEVEL_INFO:
                return Self.info
            case == TRACING_SPAN_LEVEL_WARN:
                return Self.warn
            case == TRACING_SPAN_LEVEL_ERROR:
                return Self.error
            case _:
                return None

    def to_log_level_wire(self) -> UInt8:
        """Encode to the C-ABI `TRACING_LEVEL_*` wire byte (`0..=3`)."""
        match self:
            case .trace | .debug:
                return UInt8(0)
            case .info:
                return UInt8(1)
            case .warn:
                return UInt8(2)
            case .error:
                return UInt8(3)

    @staticmethod
    def from_log_level_wire(code: UInt8) -> Optional[Self]:
        """Decode a C-ABI `TRACING_LEVEL_*` wire byte (`0..=3`)."""
        match code:
            case 0:
                return Self.debug
            case 1:
                return Self.info
            case 2:
                return Self.warn
            case 3:
                return Self.error
            case _:
                return None

    def to_effect_log_level(self) -> LogLevel:
        match self:
            case .trace | .debug:
                return LogLevel.debug
            case .info:
                return LogLevel.info
            case .warn:
                return LogLevel.warn
            case .error:
                return LogLevel.error

    @staticmethod
    def from_effect_log_level(level: LogLevel) -> Self:
        if level == LogLevel.debug:
            return .debug
        if level == LogLevel.info:
            return .info
        if level == LogLevel.warn:
            return .warn
        return .error

    def __eq__(self, other: Self) -> Bool:
        return self.to_span_level_wire() == other.to_span_level_wire()

    def write_to(self, mut writer: Some[Writer]):
        match self:
            case .trace:
                writer.write("LogSeverity.trace")
            case .debug:
                writer.write("LogSeverity.debug")
            case .info:
                writer.write("LogSeverity.info")
            case .warn:
                writer.write("LogSeverity.warn")
            case .error:
                writer.write("LogSeverity.error")


@fieldwise_init
struct TracingCapacity(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """Caller-explicit live span, diagnostic, metadata, and control frame capacities.
    """

    var spans: Int
    var name_bytes: Int
    var annotations: Int
    var annotation_bytes: Int
    var controls_frames: Int
    var diagnostic_entries: Int
    var diagnostic_message_bytes: Int
    var diagnostic_snapshots: Int
    var span_level: UInt8

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def severity(self) -> Optional[LogSeverity]:
        """Return the typed `LogSeverity` for `span_level`, or `None` if out of range."""
        return LogSeverity.from_span_level_wire(self.span_level)

    def with_severity(self, level: LogSeverity) -> Self:
        """Return a copy of this capacity with `span_level` set from `LogSeverity`."""
        var next = self
        next.span_level = level.to_span_level_wire()
        return next

    def validate(self) raises TracingError:
        """Verify invariants matching `crates/effect_tracing` and `effect_tracing_bridge`.
        """
        if (
            self.span_level < TRACING_SPAN_LEVEL_TRACE
            or self.span_level > TRACING_SPAN_LEVEL_ERROR
        ):
            raise TracingError.config()
        if (
            self.spans <= 0
            or self.name_bytes <= 0
            or self.controls_frames < TRACING_MIN_CONTROL_FRAMES
            or self.diagnostic_entries <= 0
            or self.diagnostic_message_bytes <= 0
            or self.diagnostic_snapshots <= 0
        ):
            raise TracingError.invalid()
        if (
            self.annotations < 0
            or self.annotations > TRACING_MAX_ANNOTATION_PAIRS
            or self.annotation_bytes < 0
        ):
            raise TracingError.invalid()
        if (
            self.annotations > 0
            and self.annotation_bytes < TRACING_MIN_ANNOTATION_PAIR_BYTES
        ):
            raise TracingError.invalid()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.spans == other.spans
            and self.name_bytes == other.name_bytes
            and self.annotations == other.annotations
            and self.annotation_bytes == other.annotation_bytes
            and self.controls_frames == other.controls_frames
            and self.diagnostic_entries == other.diagnostic_entries
            and self.diagnostic_message_bytes == other.diagnostic_message_bytes
            and self.diagnostic_snapshots == other.diagnostic_snapshots
            and self.span_level == other.span_level
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "TracingCapacity(spans=",
            self.spans,
            ", name_bytes=",
            self.name_bytes,
            ", annotations=",
            self.annotations,
            ", annotation_bytes=",
            self.annotation_bytes,
            ", controls_frames=",
            self.controls_frames,
            ", diagnostic_entries=",
            self.diagnostic_entries,
            ", diagnostic_message_bytes=",
            self.diagnostic_message_bytes,
            ", diagnostic_snapshots=",
            self.diagnostic_snapshots,
            ", span_level=",
            Int(self.span_level),
            ")",
        )


struct StaticTracingCapacity[
    spans: Int,
    name_bytes: Int,
    annotations: Int,
    annotation_bytes: Int,
    controls_frames: Int,
    diagnostic_entries: Int,
    diagnostic_message_bytes: Int,
    diagnostic_snapshots: Int,
    span_level: UInt8,
](Copyable, ImplicitlyCopyable, Movable):
    """Compile-time validated tracing capacity specification (Pit of Success).
    """

    comptime Spans = Self.spans
    comptime NameBytes = Self.name_bytes
    comptime Annotations = Self.annotations
    comptime AnnotationBytes = Self.annotation_bytes
    comptime ControlsFrames = Self.controls_frames
    comptime DiagnosticEntries = Self.diagnostic_entries
    comptime DiagnosticMessageBytes = Self.diagnostic_message_bytes
    comptime DiagnosticSnapshots = Self.diagnostic_snapshots
    comptime SpanLevel = Self.span_level

    def __init__(out self):
        comptime assert (
            Self.spans > 0
        ), "StaticTracingCapacity requires spans > 0"
        comptime assert (
            Self.name_bytes > 0
        ), "StaticTracingCapacity requires name_bytes > 0"
        comptime assert (
            Self.annotations >= 0
        ), "StaticTracingCapacity requires annotations >= 0"
        comptime assert (
            Self.annotations <= TRACING_MAX_ANNOTATION_PAIRS
        ), "StaticTracingCapacity requires annotations <= 64"
        comptime assert (
            Self.annotation_bytes >= 0
        ), "StaticTracingCapacity requires annotation_bytes >= 0"
        comptime assert (
            Self.annotations == 0
            or Self.annotation_bytes >= TRACING_MIN_ANNOTATION_PAIR_BYTES
        ), (
            "StaticTracingCapacity with annotations > 0 requires"
            " annotation_bytes >= 2 * sizeof(usize)"
        )
        comptime assert (
            Self.controls_frames >= TRACING_MIN_CONTROL_FRAMES
        ), "StaticTracingCapacity requires controls_frames >= 2"
        comptime assert (
            Self.diagnostic_entries > 0
            and Self.diagnostic_message_bytes > 0
            and Self.diagnostic_snapshots > 0
        ), "StaticTracingCapacity requires positive diagnostic bounds"
        comptime assert (
            Self.span_level >= TRACING_SPAN_LEVEL_TRACE
            and Self.span_level <= TRACING_SPAN_LEVEL_ERROR
        ), "StaticTracingCapacity requires span_level in 1..=5"

    def to_capacity(self) -> TracingCapacity:
        return TracingCapacity(
            Self.spans,
            Self.name_bytes,
            Self.annotations,
            Self.annotation_bytes,
            Self.controls_frames,
            Self.diagnostic_entries,
            Self.diagnostic_message_bytes,
            Self.diagnostic_snapshots,
            Self.span_level,
        )


@fieldwise_init
struct TracingSegmentBudget(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """Consumer-assigned dedicated `Region[TracingSeg]` budget split into disjoint partitions.
    """

    var total_segment_bytes: Int
    var alignment: Int
    var spans_bytes: Int
    var controls_bytes: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def sub_partition_sum(self) -> Int:
        return self.spans_bytes + self.controls_bytes

    def __eq__(self, other: Self) -> Bool:
        return (
            self.total_segment_bytes == other.total_segment_bytes
            and self.alignment == other.alignment
            and self.spans_bytes == other.spans_bytes
            and self.controls_bytes == other.controls_bytes
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "TracingSegmentBudget(total=",
            self.total_segment_bytes,
            ", align=",
            self.alignment,
            ", spans=",
            self.spans_bytes,
            ", controls=",
            self.controls_bytes,
            ")",
        )
