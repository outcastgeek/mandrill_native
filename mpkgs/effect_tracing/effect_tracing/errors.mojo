"""Typed error domain for `mpkgs/effect_tracing`, preserving C-ABI status and MemoryError facts."""

from effect import Defect, LibraryDefect, MemoryError, Refusal
from effect.core.capture import UnsafeAuditedCapture


enum TracingErrorKind(
    Equatable,
    TrivialRegisterPassable,
    UnsafeAuditedCapture,
    Writable,
):
    """Typed Mojo 1.3 error category for `mpkgs/effect_tracing`."""

    case invalid
    case memory_no_slot
    case memory_too_large
    case memory_budget
    case memory_closed
    case memory_busy
    case config
    case defect

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def to_status(self) -> Int32:
        """Map to the authoritative C-ABI `EffectTracingStatus` / `BridgeStatus` wire code."""
        match self:
            case .invalid:
                return TracingError.Invalid
            case .memory_no_slot:
                return TracingError.MemoryNoSlot
            case .memory_too_large:
                return TracingError.MemoryTooLarge
            case .memory_budget:
                return TracingError.MemoryBudget
            case .memory_closed:
                return TracingError.MemoryClosed
            case .memory_busy:
                return TracingError.MemoryBusy
            case .config:
                return TracingError.Config
            case .defect:
                return TracingError.DefectCode

    @staticmethod
    def from_status(status: Int32) -> Self:
        """Decode a C-ABI `EffectTracingStatus` wire code into `TracingErrorKind`."""
        match status:
            case TracingError.Invalid:
                return .invalid
            case TracingError.MemoryNoSlot:
                return .memory_no_slot
            case TracingError.MemoryTooLarge:
                return .memory_too_large
            case TracingError.MemoryBudget:
                return .memory_budget
            case TracingError.MemoryClosed:
                return .memory_closed
            case TracingError.MemoryBusy:
                return .memory_busy
            case TracingError.Config:
                return .config
            case _:
                return .defect

    def is_memory(self) -> Bool:
        match self:
            case .memory_no_slot | .memory_too_large | .memory_budget | .memory_closed | .memory_busy:
                return True
            case .invalid | .config | .defect:
                return False

    def __eq__(self, other: Self) -> Bool:
        return self.to_status() == other.to_status()

    def write_to(self, mut writer: Some[Writer]):
        match self:
            case .invalid:
                writer.write("TracingErrorKind.invalid")
            case .memory_no_slot:
                writer.write("TracingErrorKind.memory_no_slot")
            case .memory_too_large:
                writer.write("TracingErrorKind.memory_too_large")
            case .memory_budget:
                writer.write("TracingErrorKind.memory_budget")
            case .memory_closed:
                writer.write("TracingErrorKind.memory_closed")
            case .memory_busy:
                writer.write("TracingErrorKind.memory_busy")
            case .config:
                writer.write("TracingErrorKind.config")
            case .defect:
                writer.write("TracingErrorKind.defect")


@fieldwise_init
struct TracingError(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """Typed tracing bridge, configuration, or bounded-memory refusal error."""

    comptime Invalid = Int32(2)
    comptime MemoryNoSlot = Int32(3)
    comptime MemoryTooLarge = Int32(4)
    comptime MemoryBudget = Int32(5)
    comptime MemoryClosed = Int32(6)
    comptime MemoryBusy = Int32(7)
    comptime DefectCode = Int32(12)
    comptime Config = Int32(13)

    comptime _DEFECT_INVALID = 5401
    comptime _DEFECT_CONFIG = 5402
    comptime _DEFECT_NATIVE = 5403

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
    def from_kind(kind: TracingErrorKind) -> Self:
        return Self(kind.to_status(), 0, 0, 0)

    def kind(self) -> TracingErrorKind:
        return TracingErrorKind.from_status(self.code)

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
    def defect() -> Self:
        return Self(Self.DefectCode, 0, 0, 0)

    def is_memory(self) -> Bool:
        return self.kind().is_memory()

    def is_invalid(self) -> Bool:
        return self.kind() == TracingErrorKind.invalid

    def is_config(self) -> Bool:
        return self.kind() == TracingErrorKind.config

    def to_defect(self) -> Defect:
        match self.kind():
            case .memory_no_slot | .memory_too_large | .memory_budget | .memory_closed | .memory_busy:
                return Defect.library(LibraryDefect.ProviderCapacityFull)
            case .invalid:
                return Defect(
                    Self._DEFECT_INVALID, "effect_tracing invalid argument or UTF-8"
                )
            case .config:
                return Defect(
                    Self._DEFECT_CONFIG, "effect_tracing invalid configuration"
                )
            case .defect:
                return Defect(
                    Self._DEFECT_NATIVE, "effect_tracing native bridge defect"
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
                writer.write("TracingError.Invalid")
            case .memory_no_slot:
                writer.write("TracingError.MemoryNoSlot")
            case .memory_too_large:
                writer.write("TracingError.MemoryTooLarge")
            case .memory_budget:
                writer.write("TracingError.MemoryBudget")
            case .memory_closed:
                writer.write("TracingError.MemoryClosed")
            case .memory_busy:
                writer.write("TracingError.MemoryBusy")
            case .config:
                writer.write("TracingError.Config")
            case .defect:
                writer.write("TracingError.Defect")
