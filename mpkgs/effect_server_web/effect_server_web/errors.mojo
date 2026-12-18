"""Typed Web errors mirroring `crates/effect_server_web::WebError`."""

from effect import MemoryError
from effect.core.capture import UnsafeAuditedCapture
from .ffi import (
    WEB_ERR_STATUS_AVAILABILITY,
    WEB_ERR_STATUS_CONFIGURATION,
    WEB_ERR_STATUS_INVALID,
    WEB_ERR_STATUS_LOCALIZATION,
    WEB_ERR_STATUS_MEMORY_BUDGET,
    WEB_ERR_STATUS_MEMORY_BUSY,
    WEB_ERR_STATUS_MEMORY_CLOSED,
    WEB_ERR_STATUS_MEMORY_NO_SLOT,
    WEB_ERR_STATUS_MEMORY_TOO_LARGE,
    WEB_ERR_STATUS_METADATA,
    WEB_ERR_STATUS_NATIVE_IO,
    WEB_ERR_STATUS_PROMETHEUS_FAILED,
    WEB_ERR_STATUS_REJECTED,
    WEB_ERR_STATUS_RESPONSE_LIMIT,
    WEB_ERR_STATUS_SQL_FAILED,
    WEB_ERR_STATUS_UNSUPPORTED_FEATURE,
)

# Discriminants mirroring `crates/effect_server_web::WebError` + native bridge categories
comptime WEB_ERR_CONFIGURATION: Int = 1
comptime WEB_ERR_MEMORY: Int = 2
comptime WEB_ERR_METADATA: Int = 3
comptime WEB_ERR_LOCALIZATION: Int = 4
comptime WEB_ERR_REJECTED: Int = 5
comptime WEB_ERR_AVAILABILITY: Int = 6
comptime WEB_ERR_RESPONSE_LIMIT: Int = 7
comptime WEB_ERR_NATIVE_IO: Int = 8
comptime WEB_ERR_SQL_FAILED: Int = 9
comptime WEB_ERR_PROMETHEUS_FAILED: Int = 10
comptime WEB_ERR_UNSUPPORTED_FEATURE: Int = 11
comptime WEB_ERR_DEFECT: Int = 12


enum WebErrorKind(
    Equatable,
    TrivialRegisterPassable,
    UnsafeAuditedCapture,
    Writable,
):
    """Typed Mojo 1.3 error category for `mpkgs/effect_server_web`."""

    case configuration
    case memory
    case metadata
    case localization
    case rejected
    case availability
    case response_limit
    case native_io
    case sql_failed
    case prometheus_failed
    case unsupported_feature
    case defect

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def to_code(self) -> Int:
        match self:
            case .configuration:
                return WEB_ERR_CONFIGURATION
            case .memory:
                return WEB_ERR_MEMORY
            case .metadata:
                return WEB_ERR_METADATA
            case .localization:
                return WEB_ERR_LOCALIZATION
            case .rejected:
                return WEB_ERR_REJECTED
            case .availability:
                return WEB_ERR_AVAILABILITY
            case .response_limit:
                return WEB_ERR_RESPONSE_LIMIT
            case .native_io:
                return WEB_ERR_NATIVE_IO
            case .sql_failed:
                return WEB_ERR_SQL_FAILED
            case .prometheus_failed:
                return WEB_ERR_PROMETHEUS_FAILED
            case .unsupported_feature:
                return WEB_ERR_UNSUPPORTED_FEATURE
            case .defect:
                return WEB_ERR_DEFECT

    @staticmethod
    def from_code(code: Int) -> Self:
        match code:
            case == WEB_ERR_CONFIGURATION:
                return .configuration
            case == WEB_ERR_MEMORY:
                return .memory
            case == WEB_ERR_METADATA:
                return .metadata
            case == WEB_ERR_LOCALIZATION:
                return .localization
            case == WEB_ERR_REJECTED:
                return .rejected
            case == WEB_ERR_AVAILABILITY:
                return .availability
            case == WEB_ERR_RESPONSE_LIMIT:
                return .response_limit
            case == WEB_ERR_NATIVE_IO:
                return .native_io
            case == WEB_ERR_SQL_FAILED:
                return .sql_failed
            case == WEB_ERR_PROMETHEUS_FAILED:
                return .prometheus_failed
            case == WEB_ERR_UNSUPPORTED_FEATURE:
                return .unsupported_feature
            case _:
                return .defect

    @staticmethod
    def from_status(status: Int32) -> Self:
        match status:
            case == WEB_ERR_STATUS_INVALID | == WEB_ERR_STATUS_CONFIGURATION:
                return .configuration
            case == WEB_ERR_STATUS_METADATA:
                return .metadata
            case == WEB_ERR_STATUS_REJECTED:
                return .rejected
            case == WEB_ERR_STATUS_MEMORY_NO_SLOT | == WEB_ERR_STATUS_MEMORY_TOO_LARGE | == WEB_ERR_STATUS_MEMORY_BUDGET:
                return .memory
            case == WEB_ERR_STATUS_MEMORY_CLOSED | == WEB_ERR_STATUS_MEMORY_BUSY:
                return .memory
            case == WEB_ERR_STATUS_LOCALIZATION:
                return .localization
            case == WEB_ERR_STATUS_AVAILABILITY:
                return .availability
            case == WEB_ERR_STATUS_RESPONSE_LIMIT:
                return .response_limit
            case == WEB_ERR_STATUS_NATIVE_IO:
                return .native_io
            case == WEB_ERR_STATUS_SQL_FAILED:
                return .sql_failed
            case == WEB_ERR_STATUS_PROMETHEUS_FAILED:
                return .prometheus_failed
            case == WEB_ERR_STATUS_UNSUPPORTED_FEATURE:
                return .unsupported_feature
            case _:
                return .defect

    def __eq__(self, other: Self) -> Bool:
        return self.to_code() == other.to_code()

    def write_to(self, mut writer: Some[Writer]):
        match self:
            case .configuration:
                writer.write("WebErrorKind.configuration")
            case .memory:
                writer.write("WebErrorKind.memory")
            case .metadata:
                writer.write("WebErrorKind.metadata")
            case .localization:
                writer.write("WebErrorKind.localization")
            case .rejected:
                writer.write("WebErrorKind.rejected")
            case .availability:
                writer.write("WebErrorKind.availability")
            case .response_limit:
                writer.write("WebErrorKind.response_limit")
            case .native_io:
                writer.write("WebErrorKind.native_io")
            case .sql_failed:
                writer.write("WebErrorKind.sql_failed")
            case .prometheus_failed:
                writer.write("WebErrorKind.prometheus_failed")
            case .unsupported_feature:
                writer.write("WebErrorKind.unsupported_feature")
            case .defect:
                writer.write("WebErrorKind.defect")


struct WebError(Copyable, Equatable, Movable, UnsafeAuditedCapture, Writable):
    """Safe typed Web policy, memory, metadata, localization, availability, or limit error.

    Never embeds request secrets, credentials, or raw request bodies.
    """

    var kind: Int
    var message: String
    var observed_bytes: Int
    var maximum_bytes: Int
    var memory_code: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        kind: Int,
        var message: String = String(""),
        observed_bytes: Int = 0,
        maximum_bytes: Int = 0,
        memory_code: Int = 0,
    ):
        self.kind = kind
        self.message = message^
        self.observed_bytes = observed_bytes
        self.maximum_bytes = maximum_bytes
        self.memory_code = memory_code

    def __init__(out self, *, copy: Self):
        self.kind = copy.kind
        self.message = copy.message.copy()
        self.observed_bytes = copy.observed_bytes
        self.maximum_bytes = copy.maximum_bytes
        self.memory_code = copy.memory_code

    @staticmethod
    def from_kind(
        kind: WebErrorKind, var message: String = String("")
    ) -> Self:
        return Self(kind.to_code(), message^)

    def error_kind(self) -> WebErrorKind:
        return WebErrorKind.from_code(self.kind)

    @staticmethod
    def configuration(var msg: String) -> Self:
        return Self(WEB_ERR_CONFIGURATION, msg^)

    @staticmethod
    def memory(err: MemoryError) -> Self:
        return Self(
            WEB_ERR_MEMORY,
            String("web regional memory error"),
            0,
            0,
            err.code,
        )

    @staticmethod
    def memory_code_error(code: Int, var msg: String) -> Self:
        return Self(WEB_ERR_MEMORY, msg^, 0, 0, code)

    @staticmethod
    def metadata(var msg: String) -> Self:
        return Self(WEB_ERR_METADATA, msg^)

    @staticmethod
    def localization(var msg: String) -> Self:
        return Self(WEB_ERR_LOCALIZATION, msg^)

    @staticmethod
    def rejected(var stage: String) -> Self:
        return Self(WEB_ERR_REJECTED, stage^)

    @staticmethod
    def availability(var msg: String) -> Self:
        return Self(WEB_ERR_AVAILABILITY, msg^)

    @staticmethod
    def response_limit(maximum: Int, observed: Int) -> Self:
        return Self(
            WEB_ERR_RESPONSE_LIMIT,
            String("finite response exceeds configured byte limit"),
            observed,
            maximum,
            0,
        )

    @staticmethod
    def native_io(var msg: String) -> Self:
        return Self(WEB_ERR_NATIVE_IO, msg^)

    @staticmethod
    def sql_failed(var msg: String) -> Self:
        return Self(WEB_ERR_SQL_FAILED, msg^)

    @staticmethod
    def prometheus_failed(var msg: String) -> Self:
        return Self(WEB_ERR_PROMETHEUS_FAILED, msg^)

    @staticmethod
    def unsupported_feature(var msg: String) -> Self:
        return Self(WEB_ERR_UNSUPPORTED_FEATURE, msg^)

    @staticmethod
    def defect(var msg: String) -> Self:
        return Self(WEB_ERR_DEFECT, msg^)

    @staticmethod
    def from_status(status: Int32) -> Self:
        match status:
            case == WEB_ERR_STATUS_INVALID:
                return Self.configuration(String("invalid argument"))
            case == WEB_ERR_STATUS_CONFIGURATION:
                return Self.configuration(
                    String("invalid web policy configuration")
                )
            case == WEB_ERR_STATUS_METADATA:
                return Self.metadata(String("invalid web metadata"))
            case == WEB_ERR_STATUS_REJECTED:
                return Self.rejected(String("web policy rejected"))
            case == WEB_ERR_STATUS_MEMORY_NO_SLOT:
                return Self.memory_code_error(
                    MemoryError.NoSlot, String("web memory no slot")
                )
            case == WEB_ERR_STATUS_MEMORY_TOO_LARGE:
                return Self.memory_code_error(
                    MemoryError.ValueTooLarge,
                    String("web memory value too large"),
                )
            case == WEB_ERR_STATUS_MEMORY_BUDGET:
                return Self.memory_code_error(
                    MemoryError.BudgetExceeded,
                    String("web segment budget exceeded"),
                )
            case == WEB_ERR_STATUS_MEMORY_CLOSED:
                return Self.memory_code_error(
                    MemoryError.Closed, String("web memory closed")
                )
            case == WEB_ERR_STATUS_MEMORY_BUSY:
                return Self.memory_code_error(
                    MemoryError.Busy, String("web memory busy")
                )
            case == WEB_ERR_STATUS_LOCALIZATION:
                return Self.localization(String("localization failure"))
            case == WEB_ERR_STATUS_AVAILABILITY:
                return Self.availability(String("availability probe failure"))
            case == WEB_ERR_STATUS_RESPONSE_LIMIT:
                return Self.response_limit(0, 0)
            case == WEB_ERR_STATUS_NATIVE_IO:
                return Self.native_io(
                    String("native POSIX diagnostics failure")
                )
            case == WEB_ERR_STATUS_SQL_FAILED:
                return Self.sql_failed(
                    String("SQL readiness or sync probe failed")
                )
            case == WEB_ERR_STATUS_PROMETHEUS_FAILED:
                return Self.prometheus_failed(
                    String(
                        "Prometheus management host or metric registration"
                        " failed"
                    )
                )
            case == WEB_ERR_STATUS_UNSUPPORTED_FEATURE:
                return Self.unsupported_feature(
                    String(
                        "optional Rust bridge feature not enabled in bundle"
                    )
                )
            case _:
                return Self.defect(
                    String("unexpected native web bridge defect")
                )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.message == other.message
            and self.observed_bytes == other.observed_bytes
            and self.maximum_bytes == other.maximum_bytes
            and self.memory_code == other.memory_code
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write("WebError(kind=", self.kind, ", msg=", self.message, ")")

    def write_repr_to(self, mut writer: Some[Writer]):
        self.write_to(writer)
