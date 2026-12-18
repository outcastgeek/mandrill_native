"""Typed ASGI 3.0 error domain preserving C-ABI status and MemoryError facts."""

from effect import MemoryError, Refusal
from effect.core.capture import UnsafeAuditedCapture
from .ffi import (
    ASGI_ERR_CANCELLED,
    ASGI_ERR_CONFIG,
    ASGI_ERR_DEFECT,
    ASGI_ERR_DISCONNECTED,
    ASGI_ERR_INVALID,
    ASGI_ERR_MEMORY_BUDGET,
    ASGI_ERR_MEMORY_BUSY,
    ASGI_ERR_MEMORY_CLOSED,
    ASGI_ERR_MEMORY_NO_SLOT,
    ASGI_ERR_MEMORY_TOO_LARGE,
    ASGI_ERR_OUTPUT_LIMIT,
    ASGI_ERR_PROTOCOL,
)


enum AsgiErrorKind(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """Classified ASGI transport, protocol, configuration, or bounded-memory failure kind.
    """

    case invalid
    case memory_no_slot
    case memory_too_large
    case memory_budget
    case memory_closed
    case memory_busy
    case disconnected
    case protocol
    case output_limit
    case cancelled
    case defect
    case config

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def from_status(status: Int32) -> Self:
        match status:
            case == ASGI_ERR_INVALID:
                return Self.invalid
            case == ASGI_ERR_MEMORY_NO_SLOT:
                return Self.memory_no_slot
            case == ASGI_ERR_MEMORY_TOO_LARGE:
                return Self.memory_too_large
            case == ASGI_ERR_MEMORY_BUDGET:
                return Self.memory_budget
            case == ASGI_ERR_MEMORY_CLOSED:
                return Self.memory_closed
            case == ASGI_ERR_MEMORY_BUSY:
                return Self.memory_busy
            case == ASGI_ERR_DISCONNECTED:
                return Self.disconnected
            case == ASGI_ERR_PROTOCOL:
                return Self.protocol
            case == ASGI_ERR_OUTPUT_LIMIT:
                return Self.output_limit
            case == ASGI_ERR_CANCELLED:
                return Self.cancelled
            case == ASGI_ERR_CONFIG:
                return Self.config
            case == ASGI_ERR_DEFECT:
                return Self.defect
            case _:
                return Self.defect

    def status_code(self) -> Int32:
        match self:
            case .invalid:
                return ASGI_ERR_INVALID
            case .memory_no_slot:
                return ASGI_ERR_MEMORY_NO_SLOT
            case .memory_too_large:
                return ASGI_ERR_MEMORY_TOO_LARGE
            case .memory_budget:
                return ASGI_ERR_MEMORY_BUDGET
            case .memory_closed:
                return ASGI_ERR_MEMORY_CLOSED
            case .memory_busy:
                return ASGI_ERR_MEMORY_BUSY
            case .disconnected:
                return ASGI_ERR_DISCONNECTED
            case .protocol:
                return ASGI_ERR_PROTOCOL
            case .output_limit:
                return ASGI_ERR_OUTPUT_LIMIT
            case .cancelled:
                return ASGI_ERR_CANCELLED
            case .defect:
                return ASGI_ERR_DEFECT
            case .config:
                return ASGI_ERR_CONFIG

    def is_memory(self) -> Bool:
        match self:
            case .memory_no_slot | .memory_too_large | .memory_budget | .memory_closed | .memory_busy:
                return True
            case .invalid | .disconnected | .protocol | .output_limit | .cancelled | .defect | .config:
                return False

    @inline(.always)
    def __eq__(self, other: Self) -> Bool:
        return self.status_code() == other.status_code()

    def write_to(self, mut writer: Some[Writer]):
        match self:
            case .invalid:
                writer.write("AsgiErrorKind.invalid")
            case .memory_no_slot:
                writer.write("AsgiErrorKind.memory_no_slot")
            case .memory_too_large:
                writer.write("AsgiErrorKind.memory_too_large")
            case .memory_budget:
                writer.write("AsgiErrorKind.memory_budget")
            case .memory_closed:
                writer.write("AsgiErrorKind.memory_closed")
            case .memory_busy:
                writer.write("AsgiErrorKind.memory_busy")
            case .disconnected:
                writer.write("AsgiErrorKind.disconnected")
            case .protocol:
                writer.write("AsgiErrorKind.protocol")
            case .output_limit:
                writer.write("AsgiErrorKind.output_limit")
            case .cancelled:
                writer.write("AsgiErrorKind.cancelled")
            case .defect:
                writer.write("AsgiErrorKind.defect")
            case .config:
                writer.write("AsgiErrorKind.config")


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

    var kind: AsgiErrorKind
    var memory_code: Int
    var requested: Int
    var available: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def from_status(status: Int32) -> Self:
        return Self(AsgiErrorKind.from_status(status), 0, 0, 0)

    @staticmethod
    def from_memory(error: MemoryError) -> Self:
        var kind = AsgiErrorKind.memory_budget
        if (
            error.code == MemoryError.NoSlot
            or error.code == MemoryError.CapacityExceeded
        ):
            kind = AsgiErrorKind.memory_no_slot
        elif (
            error.code == MemoryError.ValueTooLarge
            or error.code == MemoryError.ArithmeticOverflow
        ):
            kind = AsgiErrorKind.memory_too_large
        elif (
            error.code == MemoryError.Closed
            or error.code == MemoryError.Sealed
            or error.code == MemoryError.NotSealed
            or error.code == MemoryError.PreparedOnly
            or error.code == MemoryError.OwnerLimit
        ):
            kind = AsgiErrorKind.memory_closed
        elif error.code == MemoryError.Busy:
            kind = AsgiErrorKind.memory_busy
        elif error.code == MemoryError.InvalidLayout:
            kind = AsgiErrorKind.invalid
        return Self(kind, error.code, error.requested, error.available)

    @staticmethod
    def from_refusal(refusal: Refusal) -> Self:
        return Self.from_memory(refusal.memory_error())

    @staticmethod
    def invalid() -> Self:
        return Self(AsgiErrorKind.invalid, 0, 0, 0)

    @staticmethod
    def memory_budget() -> Self:
        return Self(AsgiErrorKind.memory_budget, 0, 0, 0)

    @staticmethod
    def disconnected() -> Self:
        return Self(AsgiErrorKind.disconnected, 0, 0, 0)

    @staticmethod
    def protocol() -> Self:
        return Self(AsgiErrorKind.protocol, 0, 0, 0)

    @staticmethod
    def output_limit() -> Self:
        return Self(AsgiErrorKind.output_limit, 0, 0, 0)

    @staticmethod
    def cancelled() -> Self:
        return Self(AsgiErrorKind.cancelled, 0, 0, 0)

    @staticmethod
    def config() -> Self:
        return Self(AsgiErrorKind.config, 0, 0, 0)

    @staticmethod
    def defect() -> Self:
        return Self(AsgiErrorKind.defect, 0, 0, 0)

    def status_code(self) -> Int32:
        return self.kind.status_code()

    def is_invalid(self) -> Bool:
        return self.kind == .invalid

    def is_memory(self) -> Bool:
        return self.kind.is_memory()

    def is_disconnected(self) -> Bool:
        return self.kind == .disconnected

    def is_protocol(self) -> Bool:
        return self.kind == .protocol

    def is_output_limit(self) -> Bool:
        return self.kind == .output_limit

    def is_cancelled(self) -> Bool:
        return self.kind == .cancelled

    def is_config(self) -> Bool:
        return self.kind == .config

    def is_defect(self) -> Bool:
        return self.kind == .defect

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.memory_code == other.memory_code
            and self.requested == other.requested
            and self.available == other.available
        )

    def write_to(self, mut writer: Some[Writer]):
        match self.kind:
            case .invalid:
                writer.write("AsgiError.invalid")
            case .memory_no_slot:
                writer.write("AsgiError.memory_no_slot")
            case .memory_too_large:
                writer.write("AsgiError.memory_too_large")
            case .memory_budget:
                writer.write("AsgiError.memory_budget")
            case .memory_closed:
                writer.write("AsgiError.memory_closed")
            case .memory_busy:
                writer.write("AsgiError.memory_busy")
            case .disconnected:
                writer.write("AsgiError.disconnected")
            case .protocol:
                writer.write("AsgiError.protocol")
            case .output_limit:
                writer.write("AsgiError.output_limit")
            case .cancelled:
                writer.write("AsgiError.cancelled")
            case .config:
                writer.write("AsgiError.config")
            case .defect:
                writer.write("AsgiError.defect")
