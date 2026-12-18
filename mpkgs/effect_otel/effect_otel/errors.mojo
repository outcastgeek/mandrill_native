"""Typed error domain for `mpkgs/effect_otel`, preserving exact C-ABI, SDK, metric, and memory facts."""

from effect import Defect, LibraryDefect, MemoryError, Refusal
from effect.core.capture import UnsafeAuditedCapture


enum OtelErrorKind(
    Equatable,
    TrivialRegisterPassable,
    UnsafeAuditedCapture,
    Writable,
):
    """Typed Mojo 1.3 error category for `mpkgs/effect_otel`."""

    case invalid
    case memory_no_slot
    case memory_too_large
    case memory_budget
    case memory_closed
    case memory_busy
    case config
    case provider_closed
    case no_active_span
    case parent
    case invalid_metric_def
    case conflicting_metric_def
    case metric_capacity
    case metric_wrong_kind
    case metric_precision_loss
    case export_config_batch
    case export_config_metrics
    case lifecycle_acquire
    case lifecycle_close
    case lifecycle_observe
    case shutdown_refusal
    case buffer_too_small
    case defect

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def to_status(self) -> Int32:
        """Map to the authoritative C-ABI status code in `effect_otel_bridge::abi`."""
        match self:
            case .invalid:
                return OtelError.Invalid
            case .memory_no_slot:
                return OtelError.MemoryNoSlot
            case .memory_too_large:
                return OtelError.MemoryTooLarge
            case .memory_budget:
                return OtelError.MemoryBudget
            case .memory_closed:
                return OtelError.MemoryClosed
            case .memory_busy:
                return OtelError.MemoryBusy
            case .config:
                return OtelError.Config
            case .provider_closed:
                return OtelError.ProviderClosed
            case .no_active_span:
                return OtelError.NoActiveSpan
            case .parent:
                return OtelError.Parent
            case .invalid_metric_def:
                return OtelError.InvalidMetricDef
            case .conflicting_metric_def:
                return OtelError.ConflictingMetricDef
            case .metric_capacity:
                return OtelError.MetricCapacity
            case .metric_wrong_kind:
                return OtelError.MetricWrongKind
            case .metric_precision_loss:
                return OtelError.MetricPrecisionLoss
            case .export_config_batch:
                return OtelError.ExportConfigBatch
            case .export_config_metrics:
                return OtelError.ExportConfigMetrics
            case .lifecycle_acquire:
                return OtelError.LifecycleAcquire
            case .lifecycle_close:
                return OtelError.LifecycleClose
            case .lifecycle_observe:
                return OtelError.LifecycleObserve
            case .shutdown_refusal:
                return OtelError.ShutdownRefusal
            case .buffer_too_small:
                return OtelError.BufferTooSmall
            case .defect:
                return OtelError.DefectCode

    @staticmethod
    def from_status(status: Int32) -> Self:
        """Decode a C-ABI status code into `OtelErrorKind`."""
        match status:
            case OtelError.Invalid:
                return .invalid
            case OtelError.MemoryNoSlot:
                return .memory_no_slot
            case OtelError.MemoryTooLarge:
                return .memory_too_large
            case OtelError.MemoryBudget:
                return .memory_budget
            case OtelError.MemoryClosed:
                return .memory_closed
            case OtelError.MemoryBusy:
                return .memory_busy
            case OtelError.Config:
                return .config
            case OtelError.ProviderClosed:
                return .provider_closed
            case OtelError.NoActiveSpan:
                return .no_active_span
            case OtelError.Parent:
                return .parent
            case OtelError.InvalidMetricDef:
                return .invalid_metric_def
            case OtelError.ConflictingMetricDef:
                return .conflicting_metric_def
            case OtelError.MetricCapacity:
                return .metric_capacity
            case OtelError.MetricWrongKind:
                return .metric_wrong_kind
            case OtelError.MetricPrecisionLoss:
                return .metric_precision_loss
            case OtelError.ExportConfigBatch:
                return .export_config_batch
            case OtelError.ExportConfigMetrics:
                return .export_config_metrics
            case OtelError.LifecycleAcquire:
                return .lifecycle_acquire
            case OtelError.LifecycleClose:
                return .lifecycle_close
            case OtelError.LifecycleObserve:
                return .lifecycle_observe
            case OtelError.ShutdownRefusal:
                return .shutdown_refusal
            case OtelError.BufferTooSmall:
                return .buffer_too_small
            case _:
                return .defect

    def is_memory(self) -> Bool:
        match self:
            case .memory_no_slot | .memory_too_large | .memory_budget:
                return True
            case .memory_closed | .memory_busy:
                return True
            case .invalid | .config | .provider_closed | .no_active_span | .parent:
                return False
            case .invalid_metric_def | .conflicting_metric_def | .metric_capacity:
                return False
            case .metric_wrong_kind | .metric_precision_loss:
                return False
            case .export_config_batch | .export_config_metrics:
                return False
            case .lifecycle_acquire | .lifecycle_close | .lifecycle_observe:
                return False
            case .shutdown_refusal | .buffer_too_small | .defect:
                return False

    def is_metric_error(self) -> Bool:
        match self:
            case .invalid_metric_def | .conflicting_metric_def | .metric_capacity:
                return True
            case .metric_wrong_kind | .metric_precision_loss:
                return True
            case .invalid | .memory_no_slot | .memory_too_large | .memory_budget:
                return False
            case .memory_closed | .memory_busy | .config | .provider_closed:
                return False
            case .no_active_span | .parent | .export_config_batch:
                return False
            case .export_config_metrics | .lifecycle_acquire | .lifecycle_close:
                return False
            case .lifecycle_observe | .shutdown_refusal | .buffer_too_small | .defect:
                return False

    def __eq__(self, other: Self) -> Bool:
        return self.to_status() == other.to_status()

    def write_to(self, mut writer: Some[Writer]):
        match self:
            case .invalid:
                writer.write("OtelErrorKind.invalid")
            case .memory_no_slot:
                writer.write("OtelErrorKind.memory_no_slot")
            case .memory_too_large:
                writer.write("OtelErrorKind.memory_too_large")
            case .memory_budget:
                writer.write("OtelErrorKind.memory_budget")
            case .memory_closed:
                writer.write("OtelErrorKind.memory_closed")
            case .memory_busy:
                writer.write("OtelErrorKind.memory_busy")
            case .config:
                writer.write("OtelErrorKind.config")
            case .provider_closed:
                writer.write("OtelErrorKind.provider_closed")
            case .no_active_span:
                writer.write("OtelErrorKind.no_active_span")
            case .parent:
                writer.write("OtelErrorKind.parent")
            case .invalid_metric_def:
                writer.write("OtelErrorKind.invalid_metric_def")
            case .conflicting_metric_def:
                writer.write("OtelErrorKind.conflicting_metric_def")
            case .metric_capacity:
                writer.write("OtelErrorKind.metric_capacity")
            case .metric_wrong_kind:
                writer.write("OtelErrorKind.metric_wrong_kind")
            case .metric_precision_loss:
                writer.write("OtelErrorKind.metric_precision_loss")
            case .export_config_batch:
                writer.write("OtelErrorKind.export_config_batch")
            case .export_config_metrics:
                writer.write("OtelErrorKind.export_config_metrics")
            case .lifecycle_acquire:
                writer.write("OtelErrorKind.lifecycle_acquire")
            case .lifecycle_close:
                writer.write("OtelErrorKind.lifecycle_close")
            case .lifecycle_observe:
                writer.write("OtelErrorKind.lifecycle_observe")
            case .shutdown_refusal:
                writer.write("OtelErrorKind.shutdown_refusal")
            case .buffer_too_small:
                writer.write("OtelErrorKind.buffer_too_small")
            case .defect:
                writer.write("OtelErrorKind.defect")


@fieldwise_init
struct OtelError(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """Typed OpenTelemetry bridge, configuration, metric, lifecycle, or bounded-memory error.
    """

    # Core BridgeStatus codes (0..=14)
    comptime Invalid = Int32(2)
    comptime MemoryNoSlot = Int32(3)
    comptime MemoryTooLarge = Int32(4)
    comptime MemoryBudget = Int32(5)
    comptime MemoryClosed = Int32(6)
    comptime MemoryBusy = Int32(7)
    comptime DefectCode = Int32(12)
    comptime Config = Int32(13)

    # OpenTelemetry-specific status codes (100..=114)
    comptime ProviderClosed = Int32(100)
    comptime NoActiveSpan = Int32(101)
    comptime Parent = Int32(102)
    comptime InvalidMetricDef = Int32(103)
    comptime ConflictingMetricDef = Int32(104)
    comptime MetricCapacity = Int32(105)
    comptime MetricWrongKind = Int32(106)
    comptime MetricPrecisionLoss = Int32(107)
    comptime ExportConfigBatch = Int32(108)
    comptime ExportConfigMetrics = Int32(109)
    comptime LifecycleAcquire = Int32(110)
    comptime LifecycleClose = Int32(111)
    comptime LifecycleObserve = Int32(112)
    comptime ShutdownRefusal = Int32(113)
    comptime BufferTooSmall = Int32(114)

    # OpenTelemetry defect codes (5501..=5504)
    comptime DefectInvalid = 5501
    comptime DefectConfig = 5502
    comptime DefectNoActiveSpan = 5503
    comptime DefectNativeBridge = 5504

    var code: Int32
    var memory_code: Int
    var requested: Int
    var available: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def from_status(status: Int32) -> Self:
        return Self(status, 0, 0, 0)

    @staticmethod
    def from_kind(kind: OtelErrorKind) -> Self:
        return Self(kind.to_status(), 0, 0, 0)

    def kind(self) -> OtelErrorKind:
        return OtelErrorKind.from_status(self.code)

    @staticmethod
    def from_memory(error: MemoryError) -> Self:
        var status = Self.MemoryBudget
        if (
            error.code == MemoryError.NoSlot
            or error.code == MemoryError.CapacityExceeded
        ):
            status = Self.MemoryNoSlot
        elif (
            error.code == MemoryError.ValueTooLarge
            or error.code == MemoryError.ArithmeticOverflow
        ):
            status = Self.MemoryTooLarge
        elif (
            error.code == MemoryError.Closed
            or error.code == MemoryError.Sealed
            or error.code == MemoryError.NotSealed
            or error.code == MemoryError.PreparedOnly
            or error.code == MemoryError.OwnerLimit
        ):
            status = Self.MemoryClosed
        elif error.code == MemoryError.Busy:
            status = Self.MemoryBusy
        elif error.code == MemoryError.InvalidLayout:
            status = Self.Invalid
        return Self(status, error.code, error.requested, error.available)

    @staticmethod
    def from_refusal(refusal: Refusal) -> Self:
        return Self.from_memory(refusal.memory_error())

    @staticmethod
    def invalid() -> Self:
        return Self(Self.Invalid, 0, 0, 0)

    @staticmethod
    def config() -> Self:
        return Self(Self.Config, 0, 0, 0)

    @staticmethod
    def provider_closed() -> Self:
        return Self(Self.ProviderClosed, 0, 0, 0)

    @staticmethod
    def no_active_span() -> Self:
        return Self(Self.NoActiveSpan, 0, 0, 0)

    @staticmethod
    def defect() -> Self:
        return Self(Self.DefectCode, 0, 0, 0)

    def is_memory(self) -> Bool:
        return self.kind().is_memory()

    def is_provider_closed(self) -> Bool:
        return self.kind() == OtelErrorKind.provider_closed

    def is_metric_error(self) -> Bool:
        return self.kind().is_metric_error()

    def to_defect(self) -> Defect:
        match self.kind():
            case .memory_no_slot | .memory_too_large | .memory_budget:
                return Defect.library(LibraryDefect.ProviderCapacityFull)
            case .memory_closed | .memory_busy | .metric_capacity:
                return Defect.library(LibraryDefect.ProviderCapacityFull)
            case .provider_closed:
                return Defect.library(LibraryDefect.ProviderClosed)
            case .invalid:
                return Defect(
                    Self.DefectInvalid, "effect_otel invalid argument or UTF-8"
                )
            case .config:
                return Defect(
                    Self.DefectConfig, "effect_otel invalid configuration"
                )
            case .no_active_span:
                return Defect(
                    Self.DefectNoActiveSpan, "effect_otel no active span"
                )
            case .parent | .invalid_metric_def | .conflicting_metric_def:
                return Defect(
                    Self.DefectNativeBridge, "effect_otel native bridge defect"
                )
            case .metric_wrong_kind | .metric_precision_loss:
                return Defect(
                    Self.DefectNativeBridge, "effect_otel native bridge defect"
                )
            case .export_config_batch | .export_config_metrics:
                return Defect(
                    Self.DefectNativeBridge, "effect_otel native bridge defect"
                )
            case .lifecycle_acquire | .lifecycle_close | .lifecycle_observe:
                return Defect(
                    Self.DefectNativeBridge, "effect_otel native bridge defect"
                )
            case .shutdown_refusal | .buffer_too_small | .defect:
                return Defect(
                    Self.DefectNativeBridge, "effect_otel native bridge defect"
                )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.code == other.code
            and self.memory_code == other.memory_code
            and self.requested == other.requested
            and self.available == other.available
        )

    def write_to(self, mut writer: Some[Writer]):
        match self.kind():
            case .invalid:
                writer.write("OtelError.Invalid")
            case .memory_no_slot:
                writer.write("OtelError.MemoryNoSlot")
            case .memory_too_large:
                writer.write("OtelError.MemoryTooLarge")
            case .memory_budget:
                writer.write("OtelError.MemoryBudget")
            case .memory_closed:
                writer.write("OtelError.MemoryClosed")
            case .memory_busy:
                writer.write("OtelError.MemoryBusy")
            case .config:
                writer.write("OtelError.Config")
            case .provider_closed:
                writer.write("OtelError.ProviderClosed")
            case .no_active_span:
                writer.write("OtelError.NoActiveSpan")
            case .parent:
                writer.write("OtelError.Parent")
            case .invalid_metric_def:
                writer.write("OtelError.InvalidMetricDef")
            case .conflicting_metric_def:
                writer.write("OtelError.ConflictingMetricDef")
            case .metric_capacity:
                writer.write("OtelError.MetricCapacity")
            case .metric_wrong_kind:
                writer.write("OtelError.MetricWrongKind")
            case .metric_precision_loss:
                writer.write("OtelError.MetricPrecisionLoss")
            case .export_config_batch:
                writer.write("OtelError.ExportConfigBatch")
            case .export_config_metrics:
                writer.write("OtelError.ExportConfigMetrics")
            case .lifecycle_acquire:
                writer.write("OtelError.LifecycleAcquire")
            case .lifecycle_close:
                writer.write("OtelError.LifecycleClose")
            case .lifecycle_observe:
                writer.write("OtelError.LifecycleObserve")
            case .shutdown_refusal:
                writer.write("OtelError.ShutdownRefusal")
            case .buffer_too_small:
                writer.write("OtelError.BufferTooSmall")
            case .defect:
                writer.write("OtelError.Defect")
