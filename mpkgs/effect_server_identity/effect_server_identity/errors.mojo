"""Typed `IdentityError` taxonomy mirroring untouched `crates/effect_server_identity::IdentityError`."""

from effect import MemoryError
from effect.core.capture import UnsafeAuditedCapture


enum IdentityErrorKind(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """Native Mojo 1.3.0 enum of all 30 Rust `IdentityStatus` variants."""

    case ok
    case pending
    case invalid
    case configuration
    case admission_full
    case admission_closed
    case memory_no_slot
    case memory_too_large
    case memory_budget
    case memory_closed
    case memory_busy
    case missing_capability
    case missing_policy
    case wrong_configuration
    case unauthorized
    case stale_grant
    case native_rejected
    case store_failed
    case sql_failed
    case policy_rejected
    case record_failed
    case record_bound
    case record_conflict
    case input_failed
    case bearer_failed
    case ticket_failed
    case token_failed
    case unsupported_feature
    case cancelled
    case defect

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def to_status_code(self) -> Int32:
        match self:
            case .ok:
                return Int32(0)
            case .pending:
                return Int32(1)
            case .invalid:
                return Int32(2)
            case .configuration:
                return Int32(3)
            case .admission_full:
                return Int32(4)
            case .admission_closed:
                return Int32(5)
            case .memory_no_slot:
                return Int32(6)
            case .memory_too_large:
                return Int32(7)
            case .memory_budget:
                return Int32(8)
            case .memory_closed:
                return Int32(9)
            case .memory_busy:
                return Int32(10)
            case .missing_capability:
                return Int32(11)
            case .missing_policy:
                return Int32(12)
            case .wrong_configuration:
                return Int32(13)
            case .unauthorized:
                return Int32(14)
            case .stale_grant:
                return Int32(15)
            case .native_rejected:
                return Int32(16)
            case .store_failed:
                return Int32(17)
            case .sql_failed:
                return Int32(18)
            case .policy_rejected:
                return Int32(19)
            case .record_failed:
                return Int32(20)
            case .record_bound:
                return Int32(21)
            case .record_conflict:
                return Int32(22)
            case .input_failed:
                return Int32(23)
            case .bearer_failed:
                return Int32(24)
            case .ticket_failed:
                return Int32(25)
            case .token_failed:
                return Int32(26)
            case .unsupported_feature:
                return Int32(27)
            case .cancelled:
                return Int32(28)
            case .defect:
                return Int32(29)

    @staticmethod
    def from_status_code(code: Int32) -> Self:
        if code == Int32(0):
            return Self.ok
        if code == Int32(1):
            return Self.pending
        if code == Int32(2):
            return Self.invalid
        if code == Int32(3):
            return Self.configuration
        if code == Int32(4):
            return Self.admission_full
        if code == Int32(5):
            return Self.admission_closed
        if code == Int32(6):
            return Self.memory_no_slot
        if code == Int32(7):
            return Self.memory_too_large
        if code == Int32(8):
            return Self.memory_budget
        if code == Int32(9):
            return Self.memory_closed
        if code == Int32(10):
            return Self.memory_busy
        if code == Int32(11):
            return Self.missing_capability
        if code == Int32(12):
            return Self.missing_policy
        if code == Int32(13):
            return Self.wrong_configuration
        if code == Int32(14):
            return Self.unauthorized
        if code == Int32(15):
            return Self.stale_grant
        if code == Int32(16):
            return Self.native_rejected
        if code == Int32(17):
            return Self.store_failed
        if code == Int32(18):
            return Self.sql_failed
        if code == Int32(19):
            return Self.policy_rejected
        if code == Int32(20):
            return Self.record_failed
        if code == Int32(21):
            return Self.record_bound
        if code == Int32(22):
            return Self.record_conflict
        if code == Int32(23):
            return Self.input_failed
        if code == Int32(24):
            return Self.bearer_failed
        if code == Int32(25):
            return Self.ticket_failed
        if code == Int32(26):
            return Self.token_failed
        if code == Int32(27):
            return Self.unsupported_feature
        if code == Int32(28):
            return Self.cancelled
        return Self.defect

    @inline(.always)
    def __eq__(self, other: Self) -> Bool:
        return self.to_status_code() == other.to_status_code()

    def write_to(self, mut writer: Some[Writer]):
        writer.write("IdentityErrorKind(", self.to_status_code(), ")")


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

    @inline(.always)
    def kind(self) -> IdentityErrorKind:
        """Return the typed Mojo 1.3.0 `IdentityErrorKind` enum variant."""
        return IdentityErrorKind.from_status_code(self.code)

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
