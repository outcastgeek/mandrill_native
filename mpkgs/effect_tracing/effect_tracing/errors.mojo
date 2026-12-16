"""Typed error domain for `mpkgs/effect_tracing`, preserving C-ABI status and MemoryError facts."""

from effect import Defect, LibraryDefect, MemoryError, Refusal
from effect.core.capture import UnsafeAuditedCapture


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
        return self.code >= Self.MemoryNoSlot and self.code <= Self.MemoryBusy

    def is_invalid(self) -> Bool:
        return self.code == Self.Invalid

    def is_config(self) -> Bool:
        return self.code == Self.Config

    def to_defect(self) -> Defect:
        if self.is_memory():
            return Defect.library(LibraryDefect.ProviderCapacityFull)
        if self.code == Self.Invalid:
            return Defect(
                Self._DEFECT_INVALID, "effect_tracing invalid argument or UTF-8"
            )
        if self.code == Self.Config:
            return Defect(
                Self._DEFECT_CONFIG, "effect_tracing invalid configuration"
            )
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
        if self.code == Self.Invalid:
            writer.write("TracingError.Invalid")
        elif self.code == Self.MemoryNoSlot:
            writer.write("TracingError.MemoryNoSlot")
        elif self.code == Self.MemoryTooLarge:
            writer.write("TracingError.MemoryTooLarge")
        elif self.code == Self.MemoryBudget:
            writer.write("TracingError.MemoryBudget")
        elif self.code == Self.MemoryClosed:
            writer.write("TracingError.MemoryClosed")
        elif self.code == Self.MemoryBusy:
            writer.write("TracingError.MemoryBusy")
        elif self.code == Self.Config:
            writer.write("TracingError.Config")
        else:
            writer.write("TracingError.Defect")
