"""Typed `IdentityError` taxonomy mirroring untouched `crates/effect_server_identity::IdentityError`."""

from effect import MemoryError
from effect.core.capture import UnsafeAuditedCapture


struct IdentityError(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """Typed Identity failure preserving exact Rust `IdentityStatus` and HTTP status codes.
    """

    comptime Ok = Int32(0)
    comptime Pending = Int32(1)
    comptime Invalid = Int32(2)
    comptime Configuration = Int32(3)
    comptime AdmissionFull = Int32(4)
    comptime AdmissionClosed = Int32(5)
    comptime MemoryNoSlot = Int32(6)
    comptime MemoryTooLarge = Int32(7)
    comptime MemoryBudget = Int32(8)
    comptime MemoryClosed = Int32(9)
    comptime MemoryBusy = Int32(10)
    comptime MissingCapability = Int32(11)
    comptime MissingPolicy = Int32(12)
    comptime WrongConfiguration = Int32(13)
    comptime Unauthorized = Int32(14)
    comptime StaleGrant = Int32(15)
    comptime NativeRejected = Int32(16)
    comptime StoreFailed = Int32(17)
    comptime SqlFailed = Int32(18)
    comptime PolicyRejected = Int32(19)
    comptime RecordFailed = Int32(20)
    comptime RecordBound = Int32(21)
    comptime RecordConflict = Int32(22)
    comptime InputFailed = Int32(23)
    comptime BearerFailed = Int32(24)
    comptime TicketFailed = Int32(25)
    comptime TokenFailed = Int32(26)
    comptime UnsupportedFeature = Int32(27)
    comptime Cancelled = Int32(28)
    comptime Defect = Int32(29)
    comptime Forbidden = Self.PolicyRejected

    var code: Int32
    var http_status: UInt16

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, code: Int32, http_status: UInt16 = UInt16(500)):
        self.code = code
        self.http_status = http_status

    @staticmethod
    def from_status(status: Int32, http_status: UInt16 = UInt16(0)) -> Self:
        var hs = http_status
        if hs == UInt16(0):
            if (
                status == Self.Unauthorized
                or status == Self.StaleGrant
                or status == Self.BearerFailed
                or status == Self.TicketFailed
                or status == Self.TokenFailed
            ):
                hs = UInt16(401)
            elif (
                status == Self.Forbidden
                or status == Self.PolicyRejected
                or status == Self.WrongConfiguration
            ):
                hs = UInt16(403)
            elif status == Self.RecordConflict:
                hs = UInt16(409)
            elif (
                status == Self.AdmissionFull
                or status == Self.AdmissionClosed
                or status == Self.MemoryBudget
                or status == Self.MemoryNoSlot
            ):
                hs = UInt16(503)
            elif (
                status == Self.MissingCapability
                or status == Self.MissingPolicy
                or status == Self.UnsupportedFeature
            ):
                hs = UInt16(501)
            elif (
                status == Self.Invalid
                or status == Self.Configuration
                or status == Self.InputFailed
            ):
                hs = UInt16(400)
            else:
                hs = UInt16(500)
        return Self(status, hs)

    @staticmethod
    def from_memory(err: MemoryError) -> Self:
        if (
            err.code == MemoryError.NoSlot
            or err.code == MemoryError.CapacityExceeded
        ):
            return Self(Self.MemoryNoSlot, UInt16(503))
        if (
            err.code == MemoryError.ValueTooLarge
            or err.code == MemoryError.ArithmeticOverflow
        ):
            return Self(Self.MemoryTooLarge, UInt16(503))
        if err.code == MemoryError.Closed or err.code == MemoryError.Sealed:
            return Self(Self.MemoryClosed, UInt16(503))
        if err.code == MemoryError.Busy:
            return Self(Self.MemoryBusy, UInt16(503))
        return Self(Self.MemoryBudget, UInt16(503))

    @staticmethod
    def invalid() -> Self:
        return Self(Self.Invalid, UInt16(400))

    @staticmethod
    def configuration() -> Self:
        return Self(Self.Configuration, UInt16(400))

    @staticmethod
    def unauthorized() -> Self:
        return Self(Self.Unauthorized, UInt16(401))

    @staticmethod
    def forbidden() -> Self:
        return Self(Self.Forbidden, UInt16(403))

    @staticmethod
    def stale_grant() -> Self:
        return Self(Self.StaleGrant, UInt16(401))

    @staticmethod
    def admission_full() -> Self:
        return Self(Self.AdmissionFull, UInt16(503))

    def is_memory_error(self) -> Bool:
        return self.code >= Self.MemoryNoSlot and self.code <= Self.MemoryBusy

    def is_unauthorized(self) -> Bool:
        return self.code == Self.Unauthorized or self.code == Self.StaleGrant

    def is_forbidden(self) -> Bool:
        return self.code == Self.Forbidden or self.code == Self.PolicyRejected

    def __eq__(self, other: Self) -> Bool:
        return self.code == other.code

    def __ne__(self, other: Self) -> Bool:
        return self.code != other.code

    def write_to[W: Writer](self, mut writer: W):
        writer.write(
            "IdentityError(code=", self.code, ", http=", self.http_status, ")"
        )
