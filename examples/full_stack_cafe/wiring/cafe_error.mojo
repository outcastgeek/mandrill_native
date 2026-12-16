"""Typed `CafeError` preserving exact HTTP statuses, redacted error codes, and `Retry-After`."""

from effect import MemoryError
from effect.core.capture import UnsafeAuditedCapture
from asgi import AsgiError
from effect_sql import SqlError
from effect_server_identity import IdentityError
from effect_html import HtmlError
from effect_server_web import (
    MaintenanceRejection,
    RateLimitDecision,
    WEB_ERR_AVAILABILITY,
    WEB_ERR_MEMORY,
    WEB_ERR_METADATA,
    WEB_ERR_REJECTED,
    WEB_ERR_RESPONSE_LIMIT,
    WEB_ERR_SQL_FAILED,
    WebError,
)


@fieldwise_init
struct CafeError(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """Typed application error mapped once by `AsgiPolicy.on_error` into redacted JSON.
    """

    var http_status: UInt16
    var code: StaticString
    var retry_after_secs: UInt64
    var is_disconnected: Bool

    @staticmethod
    def audit_capture():
        pass

    @staticmethod
    def http(
        status: UInt16,
        code: StaticString,
        retry_after_secs: UInt64 = UInt64(0),
    ) -> Self:
        return Self(status, code, retry_after_secs, False)

    @staticmethod
    def from_memory(err: MemoryError) -> Self:
        _ = err
        return Self(UInt16(503), "service_unavailable", UInt64(5), False)

    @staticmethod
    def from_asgi(err: AsgiError) -> Self:
        if err.is_disconnected() or err.is_cancelled():
            return Self(UInt16(499), "client_disconnected", UInt64(0), True)
        if err.is_memory():
            return Self(UInt16(503), "service_unavailable", UInt64(5), False)
        if err.is_output_limit():
            return Self(UInt16(413), "payload_too_large", UInt64(0), False)
        if err.code == AsgiError.Invalid:
            return Self(UInt16(400), "invalid_request", UInt64(0), False)
        return Self(UInt16(500), "transport_error", UInt64(0), False)

    @staticmethod
    def from_sql(err: SqlError) -> Self:
        if err.is_memory():
            return Self(UInt16(503), "service_unavailable", UInt64(5), False)
        if err.is_constraint():
            return Self(UInt16(409), "database_conflict", UInt64(0), False)
        if err.is_row_absent():
            return Self(UInt16(404), "not_found", UInt64(0), False)
        if err.is_commit_outcome_unknown():
            return Self(
                UInt16(503), "database_commit_uncertain", UInt64(2), False
            )
        return Self(UInt16(500), "database_error", UInt64(0), False)

    @staticmethod
    def from_identity(err: IdentityError) -> Self:
        if (
            err.is_memory_error()
            or err.code == IdentityError.AdmissionFull
            or err.code == IdentityError.AdmissionClosed
        ):
            return Self(UInt16(503), "service_unavailable", UInt64(5), False)
        if err.is_unauthorized() or err.http_status == UInt16(401):
            return Self(UInt16(401), "unauthorized", UInt64(0), False)
        if err.is_forbidden() or err.http_status == UInt16(403):
            return Self(UInt16(403), "forbidden", UInt64(0), False)
        if (
            err.code == IdentityError.RecordConflict
            or err.http_status == UInt16(409)
        ):
            return Self(UInt16(409), "account_conflict", UInt64(0), False)
        if err.code == IdentityError.RecordBound:
            return Self(UInt16(413), "record_too_large", UInt64(0), False)
        if (
            err.code == IdentityError.NativeRejected
            or err.code == IdentityError.Invalid
            or err.code == IdentityError.InputFailed
            or err.code == IdentityError.Configuration
        ):
            return Self(UInt16(400), "invalid_request", UInt64(0), False)
        if (
            err.code == IdentityError.SqlFailed
            or err.code == IdentityError.StoreFailed
        ):
            return Self(UInt16(500), "identity_store_error", UInt64(0), False)
        var status = err.http_status if err.http_status >= UInt16(
            400
        ) else UInt16(500)
        return Self(status, "identity_error", UInt64(0), False)

    @staticmethod
    def from_web(err: WebError) -> Self:
        if err.kind == WEB_ERR_MEMORY:
            return Self(UInt16(503), "service_unavailable", UInt64(5), False)
        if err.kind == WEB_ERR_METADATA:
            return Self(UInt16(400), "invalid_request", UInt64(0), False)
        if err.kind == WEB_ERR_REJECTED:
            return Self(UInt16(403), "request_rejected", UInt64(0), False)
        if err.kind == WEB_ERR_RESPONSE_LIMIT:
            return Self(UInt16(500), "response_too_large", UInt64(0), False)
        if err.kind == WEB_ERR_AVAILABILITY or err.kind == WEB_ERR_SQL_FAILED:
            return Self(UInt16(503), "service_unavailable", UInt64(2), False)
        return Self(UInt16(500), "web_error", UInt64(0), False)

    @staticmethod
    def from_html(err: HtmlError) -> Self:
        if err.is_memory():
            return Self(UInt16(503), "service_unavailable", UInt64(5), False)
        return Self(UInt16(500), "render_failed", UInt64(0), False)

    @staticmethod
    def from_maintenance(rej: MaintenanceRejection) -> Self:
        var secs = rej.retry_after.seconds if rej.retry_after.seconds > UInt64(
            0
        ) else UInt64(30)
        return Self(UInt16(503), "maintenance_mode", secs, False)

    @staticmethod
    def from_rate_limit(dec: RateLimitDecision) -> Self:
        var secs = UInt64(
            (dec.retry_after_ms + 999) // 1000
        ) if dec.retry_after_ms > 0 else UInt64(1)
        return Self(UInt16(429), "rate_limited", secs, False)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.http_status == other.http_status
            and self.code == other.code
            and self.retry_after_secs == other.retry_after_secs
            and self.is_disconnected == other.is_disconnected
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write("CafeError(", self.http_status, ", ", self.code, ")")
