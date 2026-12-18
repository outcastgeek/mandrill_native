"""`MerResponse` JSON error/DTO builders and volatile-zeroed `SecretBytes` `Set-Cookie` sender."""

from std.collections.string import StringSpan
from std.ffi import c_size_t
from effect import (
    Effect,
    EffectConstruction,
    PreparedMemory,
    RegionAllocator,
    SharedSlot,
)
from effect.core.capture import UnsafeAuditedCapture
from effect.schema.issue import SchemaIssue
from effect.schema.owned_writer import JsonWriter
from asgi import AsgiBytes, CAsgiSlice, HeaderBuf, asgi_send_http_complete
from effect_server_identity import SecretBytes
from mer.http import (
    MerError,
    MerJsonWritable,
    MerResponse,
    render_writable_json,
)
from ...env import CafeEnv
from ...schemas import CAFE_JSON_MAX_BYTES
from ..errors import CafeError, on_mer_asgi_err, on_mer_cafe_mem


@fieldwise_init
struct CafeApiError(MerJsonWritable, Movable):
    """Redacted `{"error": "<code>"}` JSON payload written through `JsonWriter`.
    """

    var code: String

    def write_json(self, mut w: JsonWriter) raises SchemaIssue:
        w.begin_object()
        w.property(StringSpan("error"))
        w.string(StringSpan(self.code))
        w.end_object()


def build_cafe_api_error_response(
    status: UInt16,
    code: StaticString,
    ctrl: PreparedMemory,
    pay: RegionAllocator,
    max_bytes: Int = CAFE_JSON_MAX_BYTES,
    retry_after_secs: UInt64 = UInt64(0),
) -> MerResponse:
    """Render `{"error": code}` as a `MerResponse` with `Cache-Control: no-store` and optional `Retry-After`.
    """
    var limit = max_bytes if max_bytes > 0 else CAFE_JSON_MAX_BYTES
    var resp: MerResponse
    try:
        resp = render_writable_json[CafeApiError, CafeError](
            CafeApiError(String(code)), ctrl, pay, limit, status_code=status
        )
    except err:
        _ = err^
        resp = MerResponse.text(
            String("internal_error"),
            status_code=status,
        )
    resp = resp^.with_cache_control(String("no-store"))
    if retry_after_secs > UInt64(0):
        resp = resp^.set_header(String("retry-after"), String(retry_after_secs))
    return resp^


def build_cafe_error_response(
    var err: MerError[CafeError],
    ctrl: PreparedMemory,
    pay: RegionAllocator,
    max_bytes: Int = CAFE_JSON_MAX_BYTES,
) -> MerResponse:
    """Map any `MerError[CafeError]` into a redacted Cafe JSON `MerResponse` preserving RFC 9110 headers.
    """
    if err.is_domain():
        if case .some(ce) = err^.take_domain():
            if ce.is_disconnected:
                return MerResponse.empty(UInt16(499))
            return build_cafe_api_error_response(
                ce.http_status,
                ce.code,
                ctrl,
                pay,
                max_bytes,
                ce.retry_after_secs,
            )
        return build_cafe_api_error_response(
            UInt16(500), "internal_error", ctrl, pay, max_bytes
        )
    if err.is_http():
        if case .some(ref he) = err.http_error():
            var code: StaticString = "http_error"
            if he.status_code == UInt16(404):
                code = "not_found"
            elif he.status_code == UInt16(405):
                code = "method_not_allowed"
            elif he.status_code == UInt16(403):
                code = "forbidden"
            elif he.status_code == UInt16(401):
                code = "unauthorized"
            elif he.status_code == UInt16(400):
                code = "bad_request"
            elif he.status_code == UInt16(415):
                code = "unsupported_media_type"
            var retry_secs = UInt64(0)
            if case .some(s) = he.retry_after_secs:
                if s > 0:
                    retry_secs = UInt64(s)
            var resp = build_cafe_api_error_response(
                he.status_code, code, ctrl, pay, max_bytes, retry_secs
            )
            if he.allow_header.byte_length() > 0:
                resp = resp^.set_header(String("allow"), he.allow_header.copy())
            if he.location.byte_length() > 0:
                resp = resp^.with_location(he.location.copy())
            if he.www_authenticate.byte_length() > 0:
                resp = resp^.set_header(
                    String("www-authenticate"), he.www_authenticate.copy()
                )
            return resp^
    if err.is_csrf():
        return build_cafe_api_error_response(
            UInt16(403), "csrf_required", ctrl, pay, max_bytes
        )
    if err.is_forbidden():
        return build_cafe_api_error_response(
            UInt16(403), "forbidden", ctrl, pay, max_bytes
        )
    if err.is_not_found():
        return build_cafe_api_error_response(
            UInt16(404), "not_found", ctrl, pay, max_bytes
        )
    if err.is_sql():
        if case .some(ref se) = err.sql_error():
            var ce = CafeError.from_sql(se)
            return build_cafe_api_error_response(
                ce.http_status,
                ce.code,
                ctrl,
                pay,
                max_bytes,
                ce.retry_after_secs,
            )
    if err.is_identity():
        if case .some(ref ie) = err.identity_error():
            var ce = CafeError.from_identity(ie)
            return build_cafe_api_error_response(
                ce.http_status,
                ce.code,
                ctrl,
                pay,
                max_bytes,
                ce.retry_after_secs,
            )
    if err.is_web():
        if case .some(ref we) = err.web_error():
            var ce = CafeError.from_web(we)
            return build_cafe_api_error_response(
                ce.http_status,
                ce.code,
                ctrl,
                pay,
                max_bytes,
                ce.retry_after_secs,
            )
    if err.is_asgi():
        if case .some(ae) = err.asgi_error():
            var ce = CafeError.from_asgi(ae)
            if ce.is_disconnected:
                return MerResponse.empty(UInt16(499))
            return build_cafe_api_error_response(
                ce.http_status,
                ce.code,
                ctrl,
                pay,
                max_bytes,
                ce.retry_after_secs,
            )
    if err.is_memory():
        if case .some(ref me) = err.memory_error():
            var ce = CafeError.from_memory(me)
            return build_cafe_api_error_response(
                ce.http_status,
                ce.code,
                ctrl,
                pay,
                max_bytes,
                ce.retry_after_secs,
            )
    return build_cafe_api_error_response(
        UInt16(500), "internal_error", ctrl, pay, max_bytes
    )


struct _PinnedHeaderSecrets(Movable, UnsafeAuditedCapture):
    var s1: SecretBytes
    var s2: SecretBytes

    @staticmethod
    def audit_capture():
        pass

    def __init__(
        out self, var s1: SecretBytes, var s2: SecretBytes = SecretBytes()
    ):
        self.s1 = s1^
        self.s2 = s2^


def _release_pinned_headers(
    var cap: SharedSlot[_PinnedHeaderSecrets],
    var ignored: NoneType,
    mut env: CafeEnv,
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    _ = cap^
    _ = ignored
    return Effect[MerResponse, MerError[CafeError], CafeEnv].succeed_once[
        on_mer_cafe_mem
    ](MerResponse.already_committed(), env.memory())


def send_json_bytes_with_set_cookies(
    c: EffectConstruction[MerError[CafeError], CafeEnv],
    mut env: CafeEnv,
    status: UInt16,
    var body: AsgiBytes,
    var cookie1: SecretBytes,
    var cookie2: SecretBytes = SecretBytes(),
) -> Effect[MerResponse, MerError[CafeError], CafeEnv]:
    """Commit pre-encoded JSON `AsgiBytes` with 1 or 2 volatile-zeroed `SecretBytes` `Set-Cookie` headers.
    """
    try:
        var pinned = (
            env.memory()
            .reserve[_PinnedHeaderSecrets]()
            .initialize(_PinnedHeaderSecrets(cookie1^, cookie2^))
            .share()
        )
        var hdrs = HeaderBuf[6]()
        _ = hdrs.push_static[
            "content-type", "application/json; charset=utf-8"
        ]()
        _ = hdrs.push_static["cache-control", "no-store"]()
        if pinned.value().s1.byte_len() > 0:
            _ = hdrs.push_raw(
                CAsgiSlice.from_static("set-cookie"),
                CAsgiSlice(
                    pinned.value().s1.raw_address(),
                    c_size_t(pinned.value().s1.byte_len()),
                ),
            )
        if pinned.value().s2.byte_len() > 0:
            _ = hdrs.push_raw(
                CAsgiSlice.from_static("set-cookie"),
                CAsgiSlice(
                    pinned.value().s2.raw_address(),
                    c_size_t(pinned.value().s2.byte_len()),
                ),
            )
        return asgi_send_http_complete[MerError[CafeError], CafeEnv, 6](
            c, on_mer_asgi_err, status, hdrs, body^
        ).flat_map_once_with_storage[
            SharedSlot[_PinnedHeaderSecrets],
            MerResponse,
            _release_pinned_headers,
        ](
            c, pinned^
        )
    except err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].refused(
            err^, on_mer_cafe_mem
        )


def render_json_dto_response[
    T: MerJsonWritable
](
    value: T,
    mut env: CafeEnv,
    status: UInt16 = UInt16(200),
) -> Effect[
    MerResponse, MerError[CafeError], CafeEnv
]:
    """Encode any `MerJsonWritable` DTO into a `no-store` `MerResponse` inside consumer `R` budgets.
    """
    try:
        var resp = render_writable_json[T, CafeError](
            value,
            env.sql_control_memory(),
            env.asgi_payload_allocator(),
            CAFE_JSON_MAX_BYTES,
            status_code=status,
        ).with_cache_control(String("no-store"))
        return Effect[MerResponse, MerError[CafeError], CafeEnv].succeed_once[
            on_mer_cafe_mem
        ](resp^, env.memory())
    except mer_err:
        return Effect[MerResponse, MerError[CafeError], CafeEnv].fail_once[
            on_mer_cafe_mem
        ](mer_err^, env.memory())
