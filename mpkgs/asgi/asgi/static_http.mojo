"""Compile-time validated HTTP headers, status codes, methods, and protocol specs.

Invalid ASGI header names (uppercase, empty, invalid RFC 9110 tokens), CRLF/NUL
header values, HTTP/2 forbidden hop-by-hop headers, invalid status codes, bodies
attached to 1xx/204/205/304, and invalid protocol/timeout combinations fail at
compile time with zero runtime overhead.
"""

from std.collections import Array
from effect.core.capture import UnsafeAuditedCapture
from .bytes import (
    ASGI_BYTES_MOJO_OWNED,
    ASGI_BYTES_STATIC,
    AsgiBytes,
)
from .config import (
    ASGI_PROTOCOL_HTTP1,
    ASGI_PROTOCOL_HTTP1_AND_HTTP2,
    ASGI_PROTOCOL_HTTP2,
)
from .ffi import (
    ASGI_DONE_QUICK_REPLY,
    ASGI_ERR_INVALID,
    ASGI_QUICK_BODY_MOJO_OWNED,
    ASGI_QUICK_BODY_NONE,
    ASGI_QUICK_BODY_STATIC,
    CAsgiHeaderPair,
    CAsgiQuickReply,
    CAsgiSlice,
)


def _is_valid_asgi_header_name(name: StaticString) -> Bool:
    """ASGI 3.0 requires non-empty lowercase RFC 9110 tchar tokens."""
    var raw = name.as_bytes()
    if len(raw) == 0:
        return False
    for i in range(len(raw)):
        var b = raw[i]
        var is_lower = b >= UInt8(ord("a")) and b <= UInt8(ord("z"))
        var is_digit = b >= UInt8(ord("0")) and b <= UInt8(ord("9"))
        var is_sym = (
            b == UInt8(ord("-"))
            or b == UInt8(ord("_"))
            or b == UInt8(ord("."))
            or b == UInt8(ord("!"))
            or b == UInt8(ord("#"))
            or b == UInt8(ord("$"))
            or b == UInt8(ord("%"))
            or b == UInt8(ord("&"))
            or b == UInt8(ord("'"))
            or b == UInt8(ord("*"))
            or b == UInt8(ord("+"))
            or b == UInt8(ord("^"))
            or b == UInt8(ord("`"))
            or b == UInt8(ord("|"))
            or b == UInt8(ord("~"))
        )
        if not (is_lower or is_digit or is_sym):
            return False
    return True


def _is_valid_header_value(value: StaticString) -> Bool:
    """Reject NUL, LF, and CR (prevents header splitting / CRLF injection)."""
    var raw = value.as_bytes()
    for i in range(len(raw)):
        var b = raw[i]
        if b == UInt8(0) or b == UInt8(10) or b == UInt8(13):
            return False
    return True


def _is_h2_forbidden_header(name: StaticString) -> Bool:
    """RFC 9113 forbids connection-specific hop-by-hop response headers on HTTP/2.
    """
    return (
        name == "connection"
        or name == "transfer-encoding"
        or name == "keep-alive"
        or name == "upgrade"
        or name == "proxy-connection"
    )


def _is_bodyless_status(code: Int) -> Bool:
    return (
        (code >= 100 and code < 200)
        or code == 204
        or code == 205
        or code == 304
    )


def _is_valid_method(method: StaticString) -> Bool:
    var raw = method.as_bytes()
    if len(raw) == 0:
        return False
    for i in range(len(raw)):
        var b = raw[i]
        var is_upper = b >= UInt8(ord("A")) and b <= UInt8(ord("Z"))
        var is_dash = b == UInt8(ord("-"))
        if not (is_upper or is_dash):
            return False
    return True


struct StaticHeader[
    name: StaticString,
    value: StaticString,
    protocols: UInt8 = ASGI_PROTOCOL_HTTP1_AND_HTTP2,
](Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture):
    """Compile-time validated ASGI header pair; invalid names/values fail to compile.
    """

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        comptime assert _is_valid_asgi_header_name(
            Self.name
        ), "ASGI header names must be non-empty lowercase RFC 9110 tokens"
        comptime assert _is_valid_header_value(
            Self.value
        ), "HTTP header values must not contain NUL, CR, or LF"
        comptime if (Self.protocols & ASGI_PROTOCOL_HTTP2) != 0:
            comptime assert not _is_h2_forbidden_header(
                Self.name
            ), "Hop-by-hop header is forbidden when HTTP/2 is enabled"

    @staticmethod
    def to_c_pair() -> CAsgiHeaderPair:
        _ = Self()
        return CAsgiHeaderPair(
            CAsgiSlice.from_static(Self.name),
            CAsgiSlice.from_static(Self.value),
        )


struct HttpStatus[code: Int](
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Compile-time validated HTTP status code (100..=599)."""

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        comptime assert (
            Self.code >= 100 and Self.code <= 599
        ), "HTTP status code must be in 100..=599"

    @staticmethod
    def raw() -> UInt16:
        _ = Self()
        return UInt16(Self.code)


struct BodyStatus[code: Int](
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Compile-time validated HTTP status permitted to carry a response body."""

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        comptime assert (
            Self.code >= 100 and Self.code <= 599
        ), "HTTP status code must be in 100..=599"
        comptime assert not _is_bodyless_status(
            Self.code
        ), "Status 1xx, 204, 205, and 304 must not carry a response body"

    @staticmethod
    def raw() -> UInt16:
        _ = Self()
        return UInt16(Self.code)


struct StaticMethod[method: StaticString](
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Compile-time validated uppercase HTTP method token."""

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        comptime assert _is_valid_method(
            Self.method
        ), "HTTP method must be a non-empty uppercase ASCII token"


struct ProtocolSpec[
    protocols: UInt8,
    http1_header_timeout_ms: UInt32,
    enable_websockets: Bool,
    enable_lifespan: Bool,
](Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture):
    """Compile-time validated server protocol & timeout combination."""

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        comptime assert (
            Self.protocols == ASGI_PROTOCOL_HTTP1
            or Self.protocols == ASGI_PROTOCOL_HTTP2
            or Self.protocols == ASGI_PROTOCOL_HTTP1_AND_HTTP2
        ), "protocols must be HTTP1 (1), HTTP2 (2), or HTTP1+HTTP2 (3)"
        comptime if Self.protocols == ASGI_PROTOCOL_HTTP2:
            comptime assert Self.http1_header_timeout_ms == UInt32(
                0
            ), "http1_header_timeout_ms must be 0 when HTTP/1 is disabled"
            comptime assert (
                not Self.enable_websockets
            ), "RFC 6455 HTTP/1.1 WebSocket upgrade requires HTTP/1 enabled"


def static_headers_1[
    n0: StaticString,
    v0: StaticString,
    protocols: UInt8 = ASGI_PROTOCOL_HTTP1_AND_HTTP2,
]() -> Array[CAsgiHeaderPair, 1]:
    """Compile-time validated 1-element static header array (zero runtime validation).
    """
    return Array[CAsgiHeaderPair, 1](
        fill=StaticHeader[n0, v0, protocols].to_c_pair()
    )


def static_headers_2[
    n0: StaticString,
    v0: StaticString,
    n1: StaticString,
    v1: StaticString,
    protocols: UInt8 = ASGI_PROTOCOL_HTTP1_AND_HTTP2,
]() -> Array[CAsgiHeaderPair, 2]:
    """Compile-time validated 2-element static header array (zero runtime validation).
    """
    var arr = Array[CAsgiHeaderPair, 2](
        fill=StaticHeader[n0, v0, protocols].to_c_pair()
    )
    arr[1] = StaticHeader[n1, v1, protocols].to_c_pair()
    return arr^


struct AsgiQuickReply:
    """Zero-allocation, comptime-validated single-shot HTTP response writer for the 1-FFI fast path.

    Every helper checks `BodyStatus[status]` / `HttpStatus[status]` and `StaticHeader` at compile time
    and writes directly into Rust's stack-allocated `CAsgiQuickReply` without touching `RunDriver` or
    taking any `BlockingSpinLock`.
    """

    @staticmethod
    def write_static[
        status: Int,
        content_type: StaticString,
        protocols: UInt8 = ASGI_PROTOCOL_HTTP1_AND_HTTP2,
    ](mut out: CAsgiQuickReply, body: StaticString) -> Int32:
        out.status = BodyStatus[status].raw()
        out.body_kind = ASGI_QUICK_BODY_STATIC
        out.header_count = UInt8(1)
        out.headers[0] = StaticHeader[
            "content-type", content_type, protocols
        ].to_c_pair()
        out.static_body = CAsgiSlice.from_static(body)
        return ASGI_DONE_QUICK_REPLY

    @staticmethod
    def write_static_with_header[
        status: Int,
        content_type: StaticString,
        extra_name: StaticString,
        extra_value: StaticString,
        protocols: UInt8 = ASGI_PROTOCOL_HTTP1_AND_HTTP2,
    ](mut out: CAsgiQuickReply, body: StaticString) -> Int32:
        out.status = BodyStatus[status].raw()
        out.body_kind = ASGI_QUICK_BODY_STATIC
        out.header_count = UInt8(2)
        out.headers[0] = StaticHeader[
            "content-type", content_type, protocols
        ].to_c_pair()
        out.headers[1] = StaticHeader[
            extra_name, extra_value, protocols
        ].to_c_pair()
        out.static_body = CAsgiSlice.from_static(body)
        return ASGI_DONE_QUICK_REPLY

    @staticmethod
    def write_bytes[
        status: Int,
        content_type: StaticString,
        protocols: UInt8 = ASGI_PROTOCOL_HTTP1_AND_HTTP2,
    ](mut out: CAsgiQuickReply, var body: AsgiBytes) -> Int32:
        """Transfer zero-copy `StaticString` or `AsgiPayloadSegment` `AsgiBytes` into `CAsgiQuickReply`.
        """
        out.status = BodyStatus[status].raw()
        out.header_count = UInt8(1)
        out.headers[0] = StaticHeader[
            "content-type", content_type, protocols
        ].to_c_pair()
        if body.kind() == ASGI_BYTES_STATIC:
            out.body_kind = ASGI_QUICK_BODY_STATIC
            out.static_body = body._as_static_slice()
            body._commit_transferred()
            return ASGI_DONE_QUICK_REPLY
        if body.kind() == ASGI_BYTES_MOJO_OWNED:
            out.body_kind = ASGI_QUICK_BODY_MOJO_OWNED
            out.owned_body = body._peek_mojo_owned()
            body._commit_transferred()
            return ASGI_DONE_QUICK_REPLY
        return ASGI_ERR_INVALID

    @staticmethod
    def write_empty[
        status: Int,
    ](mut out: CAsgiQuickReply) -> Int32:
        out.status = HttpStatus[status].raw()
        out.body_kind = ASGI_QUICK_BODY_NONE
        out.header_count = UInt8(0)
        return ASGI_DONE_QUICK_REPLY
