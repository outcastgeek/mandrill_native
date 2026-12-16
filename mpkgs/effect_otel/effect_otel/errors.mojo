"""Typed error domain for `mpkgs/effect_otel`, preserving exact C-ABI, SDK, metric, and memory facts."""

from effect import Defect, LibraryDefect, MemoryError, Refusal
from effect.core.capture import UnsafeAuditedCapture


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
        return self.code >= Self.MemoryNoSlot and self.code <= Self.MemoryBusy

    def is_provider_closed(self) -> Bool:
        return self.code == Self.ProviderClosed

    def is_metric_error(self) -> Bool:
        return (
            self.code >= Self.InvalidMetricDef
            and self.code <= Self.MetricPrecisionLoss
        )

    def to_defect(self) -> Defect:
        if self.is_memory() or self.code == Self.MetricCapacity:
            return Defect.library(LibraryDefect.ProviderCapacityFull)
        if self.code == Self.ProviderClosed:
            return Defect.library(LibraryDefect.ProviderClosed)
        if self.code == Self.Invalid:
            return Defect(
                Self.DefectInvalid, "effect_otel invalid argument or UTF-8"
            )
        if self.code == Self.Config:
            return Defect(
                Self.DefectConfig, "effect_otel invalid configuration"
            )
        if self.code == Self.NoActiveSpan:
            return Defect(Self.DefectNoActiveSpan, "effect_otel no active span")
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
        if self.code == Self.Invalid:
            writer.write("OtelError.Invalid")
        elif self.code == Self.MemoryNoSlot:
            writer.write("OtelError.MemoryNoSlot")
        elif self.code == Self.MemoryTooLarge:
            writer.write("OtelError.MemoryTooLarge")
        elif self.code == Self.MemoryBudget:
            writer.write("OtelError.MemoryBudget")
        elif self.code == Self.MemoryClosed:
            writer.write("OtelError.MemoryClosed")
        elif self.code == Self.MemoryBusy:
            writer.write("OtelError.MemoryBusy")
        elif self.code == Self.Config:
            writer.write("OtelError.Config")
        elif self.code == Self.ProviderClosed:
            writer.write("OtelError.ProviderClosed")
        elif self.code == Self.NoActiveSpan:
            writer.write("OtelError.NoActiveSpan")
        elif self.code == Self.Parent:
            writer.write("OtelError.Parent")
        elif self.code == Self.InvalidMetricDef:
            writer.write("OtelError.InvalidMetricDef")
        elif self.code == Self.ConflictingMetricDef:
            writer.write("OtelError.ConflictingMetricDef")
        elif self.code == Self.MetricCapacity:
            writer.write("OtelError.MetricCapacity")
        elif self.code == Self.MetricWrongKind:
            writer.write("OtelError.MetricWrongKind")
        elif self.code == Self.MetricPrecisionLoss:
            writer.write("OtelError.MetricPrecisionLoss")
        elif self.code == Self.ExportConfigBatch:
            writer.write("OtelError.ExportConfigBatch")
        elif self.code == Self.ExportConfigMetrics:
            writer.write("OtelError.ExportConfigMetrics")
        elif self.code == Self.LifecycleAcquire:
            writer.write("OtelError.LifecycleAcquire")
        elif self.code == Self.LifecycleClose:
            writer.write("OtelError.LifecycleClose")
        elif self.code == Self.LifecycleObserve:
            writer.write("OtelError.LifecycleObserve")
        elif self.code == Self.ShutdownRefusal:
            writer.write("OtelError.ShutdownRefusal")
        elif self.code == Self.BufferTooSmall:
            writer.write("OtelError.BufferTooSmall")
        else:
            writer.write("OtelError.Defect")
