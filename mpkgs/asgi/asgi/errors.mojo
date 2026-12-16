"""Typed ASGI 3.0 error domain preserving C-ABI status and MemoryError facts."""

from effect import MemoryError, Refusal
from effect.core.capture import UnsafeAuditedCapture


@fieldwise_init
struct AsgiError(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """Typed ASGI transport, protocol, configuration, or bounded-memory failure.
    """

    comptime Invalid = Int32(2)
    comptime MemoryNoSlot = Int32(3)
    comptime MemoryTooLarge = Int32(4)
    comptime MemoryBudget = Int32(5)
    comptime MemoryClosed = Int32(6)
    comptime MemoryBusy = Int32(7)
    comptime Disconnected = Int32(8)
    comptime Protocol = Int32(9)
    comptime OutputLimit = Int32(10)
    comptime Cancelled = Int32(11)
    comptime Defect = Int32(12)
    comptime Config = Int32(13)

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
    def disconnected() -> Self:
        return Self(Self.Disconnected, 0, 0, 0)

    @staticmethod
    def protocol() -> Self:
        return Self(Self.Protocol, 0, 0, 0)

    @staticmethod
    def output_limit() -> Self:
        return Self(Self.OutputLimit, 0, 0, 0)

    @staticmethod
    def cancelled() -> Self:
        return Self(Self.Cancelled, 0, 0, 0)

    @staticmethod
    def config() -> Self:
        return Self(Self.Config, 0, 0, 0)

    @staticmethod
    def defect() -> Self:
        return Self(Self.Defect, 0, 0, 0)

    def is_memory(self) -> Bool:
        return self.code >= Self.MemoryNoSlot and self.code <= Self.MemoryBusy

    def is_disconnected(self) -> Bool:
        return self.code == Self.Disconnected

    def is_protocol(self) -> Bool:
        return self.code == Self.Protocol

    def is_output_limit(self) -> Bool:
        return self.code == Self.OutputLimit

    def is_cancelled(self) -> Bool:
        return self.code == Self.Cancelled

    def is_config(self) -> Bool:
        return self.code == Self.Config

    def is_defect(self) -> Bool:
        return self.code == Self.Defect

    def __eq__(self, other: Self) -> Bool:
        return (
            self.code == other.code
            and self.memory_code == other.memory_code
            and self.requested == other.requested
            and self.available == other.available
        )

    def write_to(self, mut writer: Some[Writer]):
        if self.code == Self.Invalid:
            writer.write("AsgiError.Invalid")
        elif self.code == Self.MemoryNoSlot:
            writer.write("AsgiError.MemoryNoSlot")
        elif self.code == Self.MemoryTooLarge:
            writer.write("AsgiError.MemoryTooLarge")
        elif self.code == Self.MemoryBudget:
            writer.write("AsgiError.MemoryBudget")
        elif self.code == Self.MemoryClosed:
            writer.write("AsgiError.MemoryClosed")
        elif self.code == Self.MemoryBusy:
            writer.write("AsgiError.MemoryBusy")
        elif self.code == Self.Disconnected:
            writer.write("AsgiError.Disconnected")
        elif self.code == Self.Protocol:
            writer.write("AsgiError.Protocol")
        elif self.code == Self.OutputLimit:
            writer.write("AsgiError.OutputLimit")
        elif self.code == Self.Cancelled:
            writer.write("AsgiError.Cancelled")
        elif self.code == Self.Config:
            writer.write("AsgiError.Config")
        else:
            writer.write("AsgiError.Defect")
