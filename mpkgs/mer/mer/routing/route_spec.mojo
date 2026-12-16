"""Pyramid route pattern parser, C-ABI `AsgiRouteTable` segment compiler, and pure-Mojo matcher.

Parses compile-time-validated Pyramid URL dispatch patterns (`{name}`, `{name:regex}` with
scalar codec inference for `\\d+`, `-?\\d+`, `[a-zA-Z0-9]+`, UUID, `.+`/`[^/]+`, and terminal
`*remainder` catch-alls) into `MerRouteSegment` lists convertible directly to Phase 0A
`CAsgiRouteSegment` descriptors for `asgi.AsgiRouteTable`, and mirrors Axum /
`effect_server::Route` matching semantics (`405 Method Not Allowed` + `Allow` + `HEAD`->`GET`
fallback + strict UTF-8 percent-decoding) for zero-socket `DummyRequest` execution.
"""

from std.collections.string import StringSpan
from std.ffi import c_size_t
from effect.core.capture import UnsafeAuditedCapture
from asgi import (
    ASGI_METHOD_ALL_STANDARD_MASK,
    ASGI_METHOD_CONNECT,
    ASGI_METHOD_DELETE,
    ASGI_METHOD_GET,
    ASGI_METHOD_HEAD,
    ASGI_METHOD_OPTIONS,
    ASGI_METHOD_PATCH,
    ASGI_METHOD_POST,
    ASGI_METHOD_PUT,
    ASGI_METHOD_TRACE,
    ASGI_ROUTE_SCALAR_ASCII_ALNUM,
    ASGI_ROUTE_SCALAR_I64,
    ASGI_ROUTE_SCALAR_NON_EMPTY,
    ASGI_ROUTE_SCALAR_STRING,
    ASGI_ROUTE_SCALAR_U64,
    ASGI_ROUTE_SCALAR_UUID,
    ASGI_ROUTE_SEG_CAPTURE,
    ASGI_ROUTE_SEG_CATCH_ALL,
    ASGI_ROUTE_SEG_DEFAULT_CAPTURE,
    ASGI_ROUTE_SEG_LITERAL,
    ASGI_ROUTE_SEG_OPTIONAL_CAPTURE,
    ASGI_ROUTE_SEG_SEGMENT,
    AsgiError,
    AsgiRouteTable,
    CAsgiRouteSegment,
    CAsgiRouteSpec,
    CAsgiSlice,
)
from ..http import MerError, MerMatchEntry


# Exact two's-complement / unsigned 64-bit numeric bounds (zero magic literals).
comptime _U64_MAX: UInt64 = ~UInt64(0)
comptime _I64_MAX_MAG: UInt64 = (UInt64(1) << UInt64(63)) - UInt64(1)
comptime _I64_MIN_MAG: UInt64 = UInt64(1) << UInt64(63)


# ---------------------------------------------------------------------------
# 1. HTTP Method Bitmask & RFC 9110 `Allow` Header Helpers
# ---------------------------------------------------------------------------


def _span_eq_static(
    raw: Span[mut=False, UInt8, _], expected: StaticString
) -> Bool:
    var exp = expected.as_bytes()
    var n = len(exp)
    if len(raw) != n:
        return False
    for i in range(n):
        if raw[i] != exp[i]:
            return False
    return True


def _span_eq(
    a: Span[mut=False, UInt8, _], b: Span[mut=False, UInt8, _]
) -> Bool:
    var n = len(b)
    if len(a) != n:
        return False
    for i in range(n):
        if a[i] != b[i]:
            return False
    return True


def method_to_bit_static(method: StaticString) -> UInt32:
    """Map an uppercase standard HTTP method token to its `ASGI_METHOD_*` bit (0 if unknown).
    """
    var raw = method.as_bytes()
    if _span_eq_static(raw, "GET"):
        return ASGI_METHOD_GET
    if _span_eq_static(raw, "HEAD"):
        return ASGI_METHOD_HEAD
    if _span_eq_static(raw, "POST"):
        return ASGI_METHOD_POST
    if _span_eq_static(raw, "PUT"):
        return ASGI_METHOD_PUT
    if _span_eq_static(raw, "DELETE"):
        return ASGI_METHOD_DELETE
    if _span_eq_static(raw, "PATCH"):
        return ASGI_METHOD_PATCH
    if _span_eq_static(raw, "OPTIONS"):
        return ASGI_METHOD_OPTIONS
    if _span_eq_static(raw, "TRACE"):
        return ASGI_METHOD_TRACE
    if _span_eq_static(raw, "CONNECT"):
        return ASGI_METHOD_CONNECT
    return UInt32(0)


def method_to_bit(method: String) -> UInt32:
    """Map an uppercase standard HTTP method string to its `ASGI_METHOD_*` bit (0 if unknown).
    """
    var raw = method.as_bytes()
    if _span_eq_static(raw, "GET"):
        return ASGI_METHOD_GET
    if _span_eq_static(raw, "HEAD"):
        return ASGI_METHOD_HEAD
    if _span_eq_static(raw, "POST"):
        return ASGI_METHOD_POST
    if _span_eq_static(raw, "PUT"):
        return ASGI_METHOD_PUT
    if _span_eq_static(raw, "DELETE"):
        return ASGI_METHOD_DELETE
    if _span_eq_static(raw, "PATCH"):
        return ASGI_METHOD_PATCH
    if _span_eq_static(raw, "OPTIONS"):
        return ASGI_METHOD_OPTIONS
    if _span_eq_static(raw, "TRACE"):
        return ASGI_METHOD_TRACE
    if _span_eq_static(raw, "CONNECT"):
        return ASGI_METHOD_CONNECT
    return UInt32(0)


def effective_route_method_mask(method_mask: UInt32) -> UInt32:
    """Return the effective HTTP method mask applying RFC 9110 / Axum `HEAD`-to-`GET` fallback.
    """
    if (method_mask & ASGI_METHOD_GET) != UInt32(0):
        return method_mask | ASGI_METHOD_HEAD
    return method_mask


def format_allow_header(method_mask: UInt32) -> String:
    """Format an `ASGI_METHOD_*` bitmask as a canonical RFC 9110 `Allow` header value.
    """
    var out = String("")
    if (method_mask & ASGI_METHOD_GET) != UInt32(0):
        out += "GET"
    if (method_mask & ASGI_METHOD_HEAD) != UInt32(0):
        if out.byte_length() > 0:
            out += ", "
        out += "HEAD"
    if (method_mask & ASGI_METHOD_POST) != UInt32(0):
        if out.byte_length() > 0:
            out += ", "
        out += "POST"
    if (method_mask & ASGI_METHOD_PUT) != UInt32(0):
        if out.byte_length() > 0:
            out += ", "
        out += "PUT"
    if (method_mask & ASGI_METHOD_DELETE) != UInt32(0):
        if out.byte_length() > 0:
            out += ", "
        out += "DELETE"
    if (method_mask & ASGI_METHOD_PATCH) != UInt32(0):
        if out.byte_length() > 0:
            out += ", "
        out += "PATCH"
    if (method_mask & ASGI_METHOD_OPTIONS) != UInt32(0):
        if out.byte_length() > 0:
            out += ", "
        out += "OPTIONS"
    if (method_mask & ASGI_METHOD_TRACE) != UInt32(0):
        if out.byte_length() > 0:
            out += ", "
        out += "TRACE"
    if (method_mask & ASGI_METHOD_CONNECT) != UInt32(0):
        if out.byte_length() > 0:
            out += ", "
        out += "CONNECT"
    return out^


# ---------------------------------------------------------------------------
# 2. Scalar Codec Classification & Pure-Mojo Validation (Axum Parity)
# ---------------------------------------------------------------------------


def _is_ident_start(b: UInt8) -> Bool:
    return (
        (b >= UInt8(ord("a")) and b <= UInt8(ord("z")))
        or (b >= UInt8(ord("A")) and b <= UInt8(ord("Z")))
        or b == UInt8(ord("_"))
    )


def _is_ident_cont(b: UInt8) -> Bool:
    return _is_ident_start(b) or (b >= UInt8(ord("0")) and b <= UInt8(ord("9")))


def _is_ascii_digit(b: UInt8) -> Bool:
    return b >= UInt8(ord("0")) and b <= UInt8(ord("9"))


def _is_ascii_hex(b: UInt8) -> Bool:
    return (
        _is_ascii_digit(b)
        or (b >= UInt8(ord("a")) and b <= UInt8(ord("f")))
        or (b >= UInt8(ord("A")) and b <= UInt8(ord("F")))
    )


def _is_ascii_lower_hex(b: UInt8) -> Bool:
    return _is_ascii_digit(b) or (b >= UInt8(ord("a")) and b <= UInt8(ord("f")))


def _is_ascii_alnum(b: UInt8) -> Bool:
    return (
        _is_ascii_digit(b)
        or (b >= UInt8(ord("a")) and b <= UInt8(ord("z")))
        or (b >= UInt8(ord("A")) and b <= UInt8(ord("Z")))
    )


def _is_forbidden_route_byte(b: UInt8) -> Bool:
    return (
        b == UInt8(0)
        or b == UInt8(ord(" "))
        or b == UInt8(ord("\t"))
        or b == UInt8(ord("\r"))
        or b == UInt8(ord("\n"))
        or b == UInt8(ord("?"))
        or b == UInt8(ord("#"))
    )


def _is_valid_u64_bytes(raw: Span[mut=False, UInt8, _]) -> Bool:
    var n = len(raw)
    if n == 0:
        return False
    var acc = UInt64(0)
    for i in range(n):
        var b = raw[i]
        if not _is_ascii_digit(b):
            return False
        var d = UInt64(b - UInt8(ord("0")))
        if acc > (_U64_MAX - d) // UInt64(10):
            return False
        acc = acc * UInt64(10) + d
    return True


def _is_valid_i64_bytes(raw: Span[mut=False, UInt8, _]) -> Bool:
    var n = len(raw)
    if n == 0:
        return False
    var neg = False
    var start = 0
    if raw[0] == UInt8(ord("-")):
        neg = True
        start = 1
    if start >= n:
        return False
    var limit = _I64_MIN_MAG if neg else _I64_MAX_MAG
    var acc = UInt64(0)
    for i in range(start, n):
        var b = raw[i]
        if not _is_ascii_digit(b):
            return False
        var d = UInt64(b - UInt8(ord("0")))
        if acc > (limit - d) // UInt64(10):
            return False
        acc = acc * UInt64(10) + d
    return True


def _is_valid_uuid_bytes(
    raw: Span[mut=False, UInt8, _], lowercase_only: Bool = False
) -> Bool:
    """Validate canonical 36-byte RFC 4122 UUID text (`8-4-4-4-12` ASCII hex digits).
    """
    if len(raw) != 36:
        return False
    for i in range(36):
        var b = raw[i]
        if i == 8 or i == 13 or i == 18 or i == 23:
            if b != UInt8(ord("-")):
                return False
        elif lowercase_only:
            if not _is_ascii_lower_hex(b):
                return False
        else:
            if not _is_ascii_hex(b):
                return False
    return True


def _is_valid_ascii_alnum_slug_bytes(raw: Span[mut=False, UInt8, _]) -> Bool:
    """Match `ASGI_ROUTE_SCALAR_ASCII_ALNUM` (`[a-zA-Z0-9_-]+`) from `asgi/rust/src/routing.rs`.
    """
    var n = len(raw)
    if n == 0:
        return False
    for i in range(n):
        var b = raw[i]
        if not (
            _is_ascii_alnum(b) or b == UInt8(ord("_")) or b == UInt8(ord("-"))
        ):
            return False
    return True


def _is_uuid_regex(raw: Span[mut=False, UInt8, _]) -> Bool:
    return (
        _span_eq_static(
            raw,
            "[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}",
        )
        or _span_eq_static(
            raw,
            "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}",
        )
        or _span_eq_static(
            raw,
            "[a-fA-F0-9]{8}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{12}",
        )
        or _span_eq_static(
            raw,
            "[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}",
        )
        or _span_eq_static(raw, "uuid")
    )


def classify_capture_regex(regex: String) -> UInt8:
    """Infer the authoritative Phase 0A `ASGI_ROUTE_SCALAR_*` codec from a Pyramid `{name:regex}`.
    """
    var raw = regex.as_bytes()
    if len(raw) == 0:
        return ASGI_ROUTE_SCALAR_STRING
    if _span_eq_static(raw, "\\d+") or _span_eq_static(raw, "[0-9]+"):
        return ASGI_ROUTE_SCALAR_U64
    if _span_eq_static(raw, "-?\\d+") or _span_eq_static(raw, "-?[0-9]+"):
        return ASGI_ROUTE_SCALAR_I64
    if (
        _span_eq_static(raw, "[a-zA-Z0-9]+")
        or _span_eq_static(raw, "[A-Za-z0-9]+")
        or _span_eq_static(raw, "[a-zA-Z0-9_-]+")
        or _span_eq_static(raw, "[A-Za-z0-9_-]+")
        or _span_eq_static(raw, "[a-zA-Z0-9-_]+")
        or _span_eq_static(raw, "[A-Za-z0-9-_]+")
        or _span_eq_static(raw, "\\w+")
    ):
        return ASGI_ROUTE_SCALAR_ASCII_ALNUM
    if _is_uuid_regex(raw):
        return ASGI_ROUTE_SCALAR_UUID
    if _span_eq_static(raw, ".+") or _span_eq_static(raw, "[^/]+"):
        return ASGI_ROUTE_SCALAR_NON_EMPTY
    return ASGI_ROUTE_SCALAR_NON_EMPTY


def _c_pattern_for_regex(regex: String, scalar_kind: UInt8) -> String:
    """Return the regex pattern to pass to Rust `CAsgiRouteSegment.pattern` (empty when redundant).
    """
    var raw = regex.as_bytes()
    if len(raw) == 0:
        return String("")
    # Shorthand `uuid` and canonical mixed-case UUID are enforced directly by `ASGI_ROUTE_SCALAR_UUID`.
    if scalar_kind == ASGI_ROUTE_SCALAR_UUID and (
        _span_eq_static(raw, "uuid")
        or _span_eq_static(
            raw,
            "[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}",
        )
        or _span_eq_static(
            raw,
            "[a-fA-F0-9]{8}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{12}",
        )
    ):
        return String("")
    # `.+` and `[^/]+` are already enforced by `ASGI_ROUTE_SCALAR_NON_EMPTY`.
    if scalar_kind == ASGI_ROUTE_SCALAR_NON_EMPTY and (
        _span_eq_static(raw, ".+") or _span_eq_static(raw, "[^/]+")
    ):
        return String("")
    return regex.copy()


def _parse_positive_int(raw: Span[mut=False, UInt8, _]) -> Int:
    if len(raw) == 0:
        return -1
    var acc = 0
    for i in range(len(raw)):
        var b = raw[i]
        if not _is_ascii_digit(b):
            return -1
        var d = Int(b - UInt8(ord("0")))
        if acc > (Int.max - d) // 10:
            return -1
        acc = acc * 10 + d
    return acc


def _match_pattern_pure(
    pattern: Span[mut=False, UInt8, _], value: Span[mut=False, UInt8, _]
) -> Bool:
    """Pure-Mojo matcher for common Pyramid `{name:regex}` capture constraints.
    """
    var plen = len(pattern)
    var vlen = len(value)
    if plen == 0:
        return True
    if _span_eq_static(pattern, ".+") or _span_eq_static(pattern, "[^/]+"):
        return vlen > 0
    if _span_eq_static(pattern, "\\d+") or _span_eq_static(pattern, "[0-9]+"):
        return _is_valid_u64_bytes(value)
    if _span_eq_static(pattern, "-?\\d+") or _span_eq_static(
        pattern, "-?[0-9]+"
    ):
        return _is_valid_i64_bytes(value)
    if _span_eq_static(pattern, "[a-zA-Z0-9]+") or _span_eq_static(
        pattern, "[A-Za-z0-9]+"
    ):
        if vlen == 0:
            return False
        for i in range(vlen):
            if not _is_ascii_alnum(value[i]):
                return False
        return True
    if (
        _span_eq_static(pattern, "[a-zA-Z0-9_-]+")
        or _span_eq_static(pattern, "[A-Za-z0-9_-]+")
        or _span_eq_static(pattern, "[a-zA-Z0-9-_]+")
        or _span_eq_static(pattern, "[A-Za-z0-9-_]+")
    ):
        return _is_valid_ascii_alnum_slug_bytes(value)
    if _span_eq_static(pattern, "\\w+"):
        if vlen == 0:
            return False
        for i in range(vlen):
            if not (_is_ascii_alnum(value[i]) or value[i] == UInt8(ord("_"))):
                return False
        return True
    if _span_eq_static(pattern, "[a-z]+"):
        if vlen == 0:
            return False
        for i in range(vlen):
            if not (
                value[i] >= UInt8(ord("a")) and value[i] <= UInt8(ord("z"))
            ):
                return False
        return True
    if _span_eq_static(pattern, "[A-Z]+"):
        if vlen == 0:
            return False
        for i in range(vlen):
            if not (
                value[i] >= UInt8(ord("A")) and value[i] <= UInt8(ord("Z"))
            ):
                return False
        return True
    if _span_eq_static(pattern, "[a-z0-9]+"):
        if vlen == 0:
            return False
        for i in range(vlen):
            var b = value[i]
            if not (
                _is_ascii_digit(b)
                or (b >= UInt8(ord("a")) and b <= UInt8(ord("z")))
            ):
                return False
        return True
    if _span_eq_static(pattern, "[a-z0-9-]+") or _span_eq_static(
        pattern, "[a-z0-9_-]+"
    ):
        if vlen == 0:
            return False
        var allow_underscore = _span_eq_static(pattern, "[a-z0-9_-]+")
        for i in range(vlen):
            var b = value[i]
            if not (
                _is_ascii_digit(b)
                or (b >= UInt8(ord("a")) and b <= UInt8(ord("z")))
                or b == UInt8(ord("-"))
                or (allow_underscore and b == UInt8(ord("_")))
            ):
                return False
        return True
    if _span_eq_static(pattern, "[0-9a-f]+"):
        if vlen == 0:
            return False
        for i in range(vlen):
            if not _is_ascii_lower_hex(value[i]):
                return False
        return True
    if _span_eq_static(pattern, "[0-9a-fA-F]+"):
        if vlen == 0:
            return False
        for i in range(vlen):
            if not _is_ascii_hex(value[i]):
                return False
        return True
    if _span_eq_static(
        pattern,
        "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}",
    ) or _span_eq_static(
        pattern,
        "[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}",
    ):
        return _is_valid_uuid_bytes(value, lowercase_only=True)
    if _is_uuid_regex(pattern):
        return _is_valid_uuid_bytes(value, lowercase_only=False)

    # Fixed-width `\d{N}` / `[0-9]{N}` (e.g. `/archive/{year:\d{4}}/{month:\d{2}}`).
    if (
        plen >= 5
        and pattern[0] == UInt8(ord("\\"))
        and pattern[1] == UInt8(ord("d"))
        and pattern[2] == UInt8(ord("{"))
        and pattern[plen - 1] == UInt8(ord("}"))
    ):
        var count = _parse_positive_int(pattern[3 : plen - 1])
        if count > 0:
            if vlen != count:
                return False
            for i in range(vlen):
                if not _is_ascii_digit(value[i]):
                    return False
            return True

    if (
        plen >= 8
        and _span_eq_static(pattern[0:6], "[0-9]{")
        and pattern[plen - 1] == UInt8(ord("}"))
    ):
        var count = _parse_positive_int(pattern[6 : plen - 1])
        if count > 0:
            if vlen != count:
                return False
            for i in range(vlen):
                if not _is_ascii_digit(value[i]):
                    return False
            return True

    # Fixed-width `[a-z]{N}` (e.g. `/{lang:[a-z]{2}}`).
    if (
        plen >= 8
        and _span_eq_static(pattern[0:6], "[a-z]{")
        and pattern[plen - 1] == UInt8(ord("}"))
    ):
        var count = _parse_positive_int(pattern[6 : plen - 1])
        if count > 0:
            if vlen != count:
                return False
            for i in range(vlen):
                if not (
                    value[i] >= UInt8(ord("a")) and value[i] <= UInt8(ord("z"))
                ):
                    return False
            return True

    # Simple top-level literal alternation `foo|bar|baz` (no metacharacters other than `|`).
    var has_pipe = False
    var has_meta = False
    for i in range(plen):
        var c = pattern[i]
        if c == UInt8(ord("|")):
            has_pipe = True
        elif (
            c == UInt8(ord("["))
            or c == UInt8(ord("]"))
            or c == UInt8(ord("("))
            or c == UInt8(ord(")"))
            or c == UInt8(ord("{"))
            or c == UInt8(ord("}"))
            or c == UInt8(ord("*"))
            or c == UInt8(ord("+"))
            or c == UInt8(ord("?"))
            or c == UInt8(ord("\\"))
            or c == UInt8(ord("^"))
            or c == UInt8(ord("$"))
            or c == UInt8(ord("."))
        ):
            has_meta = True
            break
    if not has_meta:
        if not has_pipe:
            return _span_eq(pattern, value)
        var start = 0
        for i in range(plen + 1):
            if i == plen or pattern[i] == UInt8(ord("|")):
                if _span_eq(pattern[start:i], value):
                    return True
                start = i + 1
        return False

    # Fallback for unsupported general PCRE syntax in zero-socket pure mode: require non-empty.
    return vlen > 0


def validate_capture_value(seg: MerRouteSegment, value: String) -> Bool:
    """Validate a decoded capture value against `seg.scalar_kind` and `seg.pattern`.
    """
    var raw = value.as_bytes()
    if seg.scalar_kind == ASGI_ROUTE_SCALAR_U64:
        if not _is_valid_u64_bytes(raw):
            return False
    elif seg.scalar_kind == ASGI_ROUTE_SCALAR_I64:
        if not _is_valid_i64_bytes(raw):
            return False
    elif seg.scalar_kind == ASGI_ROUTE_SCALAR_UUID:
        if not _is_valid_uuid_bytes(raw, lowercase_only=False):
            return False
    elif seg.scalar_kind == ASGI_ROUTE_SCALAR_NON_EMPTY:
        if len(raw) == 0:
            return False
    elif seg.scalar_kind == ASGI_ROUTE_SCALAR_ASCII_ALNUM:
        if not _is_valid_ascii_alnum_slug_bytes(raw):
            return False
    elif seg.scalar_kind != ASGI_ROUTE_SCALAR_STRING:
        return False

    if seg.pattern.byte_length() > 0:
        return _match_pattern_pure(seg.pattern.as_bytes(), raw)
    return True


# ---------------------------------------------------------------------------
# 3. Strict UTF-8 Percent-Decoding (Matches `effect_server::Route`)
# ---------------------------------------------------------------------------


def _hex_nibble(b: UInt8) -> Int:
    if b >= UInt8(ord("0")) and b <= UInt8(ord("9")):
        return Int(b - UInt8(ord("0")))
    if b >= UInt8(ord("a")) and b <= UInt8(ord("f")):
        return 10 + Int(b - UInt8(ord("a")))
    if b >= UInt8(ord("A")) and b <= UInt8(ord("F")):
        return 10 + Int(b - UInt8(ord("A")))
    return -1


def _list_bytes_to_utf8_string(raw: List[UInt8]) -> Optional[String]:
    try:
        var valid = StringSpan(from_utf8=Span(raw))
        return String(valid)
    except:
        return None


def _percent_decode_path_segment(
    raw: Span[mut=False, UInt8, _]
) -> Optional[String]:
    """Percent-decode one path segment once with strict UTF-8 validation."""
    var n = len(raw)
    var has_pct = False
    for i in range(n):
        if raw[i] == UInt8(ord("%")):
            has_pct = True
            break
    if not has_pct:
        try:
            var valid = StringSpan(from_utf8=raw)
            return String(valid)
        except:
            return None

    var decoded = List[UInt8](capacity=n)
    var i = 0
    while i < n:
        if raw[i] == UInt8(ord("%")):
            if i + 2 >= n:
                return None
            var hi = _hex_nibble(raw[i + 1])
            var lo = _hex_nibble(raw[i + 2])
            if hi < 0 or lo < 0:
                return None
            decoded.append(UInt8((hi << 4) | lo))
            i += 3
        else:
            decoded.append(raw[i])
            i += 1
    return _list_bytes_to_utf8_string(decoded)


# ---------------------------------------------------------------------------
# 4. Route Segment, Match Result & Compiled Route Data Structures
# ---------------------------------------------------------------------------


struct MerRouteSegment(
    Copyable, Equatable, Movable, UnsafeAuditedCapture, Writable
):
    """One compiled URL route segment mappable 1-for-1 to `CAsgiRouteSegment`.
    """

    var kind: UInt8
    var scalar_kind: UInt8
    var text: String
    var pattern: String
    var c_pattern: String
    var default_val: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        kind: UInt8,
        scalar_kind: UInt8,
        text: String,
        pattern: String = String(""),
        c_pattern: String = String(""),
        default_val: String = String(""),
    ):
        self.kind = kind
        self.scalar_kind = scalar_kind
        self.text = text.copy()
        self.pattern = pattern.copy()
        self.c_pattern = c_pattern.copy()
        self.default_val = default_val.copy()

    def __init__(out self, *, copy: Self):
        self.kind = copy.kind
        self.scalar_kind = copy.scalar_kind
        self.text = copy.text.copy()
        self.pattern = copy.pattern.copy()
        self.c_pattern = copy.c_pattern.copy()
        self.default_val = copy.default_val.copy()

    @staticmethod
    def literal(path: String) -> Self:
        return Self(ASGI_ROUTE_SEG_LITERAL, ASGI_ROUTE_SCALAR_STRING, path)

    @staticmethod
    def segment(path: String) -> Self:
        return Self(ASGI_ROUTE_SEG_SEGMENT, ASGI_ROUTE_SCALAR_STRING, path)

    @staticmethod
    def capture(
        name: String,
        scalar_kind: UInt8 = ASGI_ROUTE_SCALAR_STRING,
        pattern: String = String(""),
    ) -> Self:
        var c_pat = _c_pattern_for_regex(pattern, scalar_kind)
        return Self(ASGI_ROUTE_SEG_CAPTURE, scalar_kind, name, pattern, c_pat)

    @staticmethod
    def optional_capture(
        name: String,
        scalar_kind: UInt8 = ASGI_ROUTE_SCALAR_STRING,
        pattern: String = String(""),
    ) -> Self:
        var c_pat = _c_pattern_for_regex(pattern, scalar_kind)
        return Self(
            ASGI_ROUTE_SEG_OPTIONAL_CAPTURE, scalar_kind, name, pattern, c_pat
        )

    @staticmethod
    def default_capture(
        name: String,
        default_val: String,
        scalar_kind: UInt8 = ASGI_ROUTE_SCALAR_STRING,
        pattern: String = String(""),
    ) -> Self:
        var c_pat = _c_pattern_for_regex(pattern, scalar_kind)
        return Self(
            ASGI_ROUTE_SEG_DEFAULT_CAPTURE,
            scalar_kind,
            name,
            pattern,
            c_pat,
            default_val,
        )

    @staticmethod
    def catch_all(name: String) -> Self:
        return Self(ASGI_ROUTE_SEG_CATCH_ALL, ASGI_ROUTE_SCALAR_STRING, name)

    def is_capture(self) -> Bool:
        return (
            self.kind == ASGI_ROUTE_SEG_CAPTURE
            or self.kind == ASGI_ROUTE_SEG_OPTIONAL_CAPTURE
            or self.kind == ASGI_ROUTE_SEG_DEFAULT_CAPTURE
            or self.kind == ASGI_ROUTE_SEG_CATCH_ALL
        )

    def is_static(self) -> Bool:
        return (
            self.kind == ASGI_ROUTE_SEG_LITERAL
            or self.kind == ASGI_ROUTE_SEG_SEGMENT
        )

    def to_c_segment(ref self) -> CAsgiRouteSegment:
        """Build a borrowed C-ABI `CAsgiRouteSegment` pointing into `self`'s owned strings.

        Caller MUST keep `self` alive and unmoved across the synchronous FFI call.
        """
        return CAsgiRouteSegment(
            self.kind,
            self.scalar_kind,
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            CAsgiSlice.from_span(self.text.as_bytes()),
            CAsgiSlice.from_span(self.c_pattern.as_bytes()),
            CAsgiSlice.from_span(self.default_val.as_bytes()),
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.scalar_kind == other.scalar_kind
            and self.text == other.text
            and self.pattern == other.pattern
            and self.c_pattern == other.c_pattern
            and self.default_val == other.default_val
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "MerRouteSegment(kind=", Int(self.kind), ", text=", self.text
        )
        if self.pattern.byte_length() > 0:
            writer.write(", pattern=", self.pattern)
        writer.write(")")

    def write_repr_to(self, mut writer: Some[Writer]):
        self.write_to(writer)


struct MerRouteMatchResult(Copyable, Movable, UnsafeAuditedCapture):
    """Outcome of matching an HTTP request against one or more compiled routes.
    """

    var matched: Bool
    var route_id: Int
    var route_name: String
    var method_not_allowed: Bool
    var allow_mask: UInt32
    var captures: List[MerMatchEntry]
    var traverse_template: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        MerMatchEntry.audit_capture()

    def __init__(
        out self,
        matched: Bool,
        route_id: Int,
        route_name: String,
        method_not_allowed: Bool,
        allow_mask: UInt32,
        var captures: List[MerMatchEntry],
        traverse_template: String = String(""),
    ):
        self.matched = matched
        self.route_id = route_id
        self.route_name = route_name.copy()
        self.method_not_allowed = method_not_allowed
        self.allow_mask = allow_mask
        self.captures = captures^
        self.traverse_template = traverse_template.copy()

    def __init__(out self, *, copy: Self):
        self.matched = copy.matched
        self.route_id = copy.route_id
        self.route_name = copy.route_name.copy()
        self.method_not_allowed = copy.method_not_allowed
        self.allow_mask = copy.allow_mask
        self.captures = copy.captures.copy()
        self.traverse_template = copy.traverse_template.copy()

    @staticmethod
    def no_match() -> Self:
        return Self(
            matched=False,
            route_id=-1,
            route_name=String(""),
            method_not_allowed=False,
            allow_mask=UInt32(0),
            captures=List[MerMatchEntry](),
            traverse_template=String(""),
        )

    @staticmethod
    def method_denied(allow_mask: UInt32) -> Self:
        return Self(
            matched=False,
            route_id=-1,
            route_name=String(""),
            method_not_allowed=True,
            allow_mask=allow_mask,
            captures=List[MerMatchEntry](),
            traverse_template=String(""),
        )

    @staticmethod
    def hit(
        route_id: Int,
        route_name: String,
        var captures: List[MerMatchEntry],
        traverse_template: String = String(""),
    ) -> Self:
        return Self(
            matched=True,
            route_id=route_id,
            route_name=route_name,
            method_not_allowed=False,
            allow_mask=UInt32(0),
            captures=captures^,
            traverse_template=traverse_template,
        )

    def allow_header(self) -> String:
        """Format the RFC 9110 `Allow` header value for a 405 Method Not Allowed match.
        """
        return format_allow_header(self.allow_mask)

    def capture(self, key: StaticString) -> Optional[String]:
        for i in range(len(self.captures)):
            if self.captures[i].key_equals(key):
                return self.captures[i].value.copy()
        return None

    def capture_str(self, key: String) -> Optional[String]:
        for i in range(len(self.captures)):
            if self.captures[i].key == key:
                return self.captures[i].value.copy()
        return None


struct MerCompiledRoute(Copyable, Movable, UnsafeAuditedCapture):
    """Compiled reversible Pyramid route ready for both `AsgiRouteTable` and pure-Mojo matching.
    """

    var route_id: Int
    var name: String
    var pattern: String
    var method_mask: UInt32
    var segments: List[MerRouteSegment]
    var traverse_template: String
    var fast_sync: Bool
    var trailing_slash: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        MerRouteSegment.audit_capture()

    def __init__(
        out self,
        route_id: Int,
        name: String,
        pattern: String,
        method_mask: UInt32,
        var segments: List[MerRouteSegment],
        traverse_template: String = String(""),
        fast_sync: Bool = False,
        trailing_slash: Bool = False,
    ):
        self.route_id = route_id
        self.name = name.copy()
        self.pattern = pattern.copy()
        self.method_mask = method_mask
        self.segments = segments^
        self.traverse_template = traverse_template.copy()
        self.fast_sync = fast_sync
        self.trailing_slash = trailing_slash

    def __init__(out self, *, copy: Self):
        self.route_id = copy.route_id
        self.name = copy.name.copy()
        self.pattern = copy.pattern.copy()
        self.method_mask = copy.method_mask
        self.segments = copy.segments.copy()
        self.traverse_template = copy.traverse_template.copy()
        self.fast_sync = copy.fast_sync
        self.trailing_slash = copy.trailing_slash

    @staticmethod
    def parse[
        E: Movable & Deinitable = NoneType
    ](
        route_id: Int,
        name: String,
        pattern: String,
        method_mask: UInt32 = ASGI_METHOD_ALL_STANDARD_MASK,
        traverse_template: String = String(""),
        fast_sync: Bool = False,
    ) raises MerError[E] -> Self:
        """Parse and validate a Pyramid route pattern into a `MerCompiledRoute`.
        """
        return parse_route_pattern[E](
            route_id,
            name,
            pattern,
            method_mask,
            traverse_template,
            fast_sync,
        )

    def capture_count(self) -> Int:
        var count = 0
        for i in range(len(self.segments)):
            if self.segments[i].is_capture():
                count += 1
        return count

    def capture_names(self) -> List[String]:
        var names = List[String]()
        for i in range(len(self.segments)):
            if self.segments[i].is_capture():
                names.append(self.segments[i].text.copy())
        return names^

    def has_catch_all(self) -> Bool:
        var n = len(self.segments)
        if n == 0:
            return False
        return self.segments[n - 1].kind == ASGI_ROUTE_SEG_CATCH_ALL

    def is_static_only(self) -> Bool:
        for i in range(len(self.segments)):
            if not self.segments[i].is_static():
                return False
        return True

    def to_c_segments(ref self) -> List[CAsgiRouteSegment]:
        """Convert all compiled segments to C-ABI `CAsgiRouteSegment` descriptors borrowing `self`.

        Caller MUST keep `self` alive and unmoved across `AsgiRouteTable.add_route` / `add_spec`.
        """
        var out = List[CAsgiRouteSegment](capacity=len(self.segments))
        for i in range(len(self.segments)):
            out.append(self.segments[i].to_c_segment())
        return out^

    def register_in_table(
        self,
        table: AsgiRouteTable,
        authorization: StaticString = "",
        allow_anonymous: Bool = False,
    ) raises AsgiError:
        """Register this compiled route synchronously on `table` while keeping all slices pinned.
        """
        if self.route_id < 0:
            raise AsgiError.config()
        var c_segs = self.to_c_segments()
        var seg_span = Span(c_segs)
        var seg_ptr = c_size_t(0)
        if len(seg_span) > 0:
            seg_ptr = c_size_t(Int(seg_span.unsafe_ptr()))
        var spec = CAsgiRouteSpec(
            UInt32(self.route_id),
            self.method_mask,
            seg_ptr,
            c_size_t(len(seg_span)),
            c_size_t(0),
            c_size_t(0),
            CAsgiSlice.from_span(self.name.as_bytes()),
            CAsgiSlice.from_static(authorization),
            UInt8(1) if allow_anonymous else UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
            UInt8(0),
        )
        table.add_spec(spec)
        _ = c_segs^


# ---------------------------------------------------------------------------
# 5. Pattern Parser & Pure-Mojo Matcher (Axum / `effect_server::Route` Parity)
# ---------------------------------------------------------------------------


def _split_pattern_pieces[
    E: Movable & Deinitable
](pattern: String) raises MerError[E] -> List[String]:
    """Split a leading-`/` Pyramid pattern into `/`-delimited pieces ignoring `/` inside `{...}`.
    """
    var raw = pattern.as_bytes()
    var n = len(raw)
    if n == 0 or raw[0] != UInt8(ord("/")):
        raise MerError[E].config(
            String("route pattern must begin with leading '/'")
        )
    for i in range(n):
        if _is_forbidden_route_byte(raw[i]):
            raise MerError[E].config(
                String(
                    "route pattern contains forbidden"
                    " whitespace/control/query/fragment byte"
                )
            )
    var pieces = List[String]()
    if n == 1:
        return pieces^

    var start = 1
    var depth = 0
    var i = 1
    while i < n:
        var b = raw[i]
        if b == UInt8(ord("\\")) and depth > 0 and i + 1 < n:
            i += 2
            continue
        if b == UInt8(ord("{")):
            depth += 1
        elif b == UInt8(ord("}")):
            if depth == 0:
                raise MerError[E].config(
                    String("unmatched '}' in route pattern")
                )
            depth -= 1
        elif b == UInt8(ord("/")) and depth == 0:
            pieces.append(String(StringSpan(unsafe_from_utf8=raw[start:i])))
            start = i + 1
        i += 1

    if depth != 0:
        raise MerError[E].config(String("unclosed '{' in route pattern"))

    pieces.append(String(StringSpan(unsafe_from_utf8=raw[start:n])))
    return pieces^


def _parse_capture_piece[
    E: Movable & Deinitable
](piece: String) raises MerError[E] -> MerRouteSegment:
    """Parse one `{name}` or `{name:regex}` capture segment."""
    var raw = piece.as_bytes()
    var n = len(raw)
    if n < 3 or raw[0] != UInt8(ord("{")) or raw[n - 1] != UInt8(ord("}")):
        raise MerError[E].config(String("malformed capture segment"))
    if not _is_ident_start(raw[1]):
        raise MerError[E].config(
            String("capture name must start with ASCII letter or '_'")
        )
    var j = 2
    while j < n - 1 and _is_ident_cont(raw[j]):
        j += 1
    var name = String(StringSpan(unsafe_from_utf8=raw[1:j]))
    if j == n - 1:
        return MerRouteSegment.capture(name, ASGI_ROUTE_SCALAR_STRING)
    if raw[j] != UInt8(ord(":")):
        raise MerError[E].config(
            String("invalid character inside capture specification")
        )
    var regex_start = j + 1
    var regex_end = n - 1
    if regex_start >= regex_end:
        raise MerError[E].config(
            String("empty regex constraint after ':' in capture segment")
        )
    var regex = String(StringSpan(unsafe_from_utf8=raw[regex_start:regex_end]))
    var scalar_kind = classify_capture_regex(regex)
    return MerRouteSegment.capture(name, scalar_kind, regex)


def _has_name(names: List[String], candidate: String) -> Bool:
    for i in range(len(names)):
        if names[i] == candidate:
            return True
    return False


def parse_route_pattern[
    E: Movable & Deinitable = NoneType
](
    route_id: Int,
    name: String,
    pattern: String,
    method_mask: UInt32 = ASGI_METHOD_ALL_STANDARD_MASK,
    traverse_template: String = String(""),
    fast_sync: Bool = False,
) raises MerError[E] -> MerCompiledRoute:
    """Parse a validated Pyramid route pattern into a `MerCompiledRoute`.

    Guarantees `segments[0].kind == ASGI_ROUTE_SEG_LITERAL` (leading `/`), satisfying
    `effect_server::Route::literal` / `AsgiRouteTable::add_spec` invariants on every route.
    """
    if route_id < 0:
        raise MerError[E].config(String("route_id must be non-negative"))
    if method_mask == UInt32(0) or (
        method_mask & ~ASGI_METHOD_ALL_STANDARD_MASK
    ) != UInt32(0):
        raise MerError[E].config(
            String(
                "route method_mask must be a non-empty subset of standard HTTP"
                " methods"
            )
        )

    var pieces = _split_pattern_pieces[E](pattern)
    var segments = List[MerRouteSegment]()
    var seen_captures = List[String]()
    var trailing_slash = False

    if len(pieces) == 0:
        # Root route `"/"`.
        segments.append(MerRouteSegment.literal(String("/")))
        return MerCompiledRoute(
            route_id,
            name,
            pattern,
            method_mask,
            segments^,
            traverse_template,
            fast_sync,
            False,
        )

    var piece_count = len(pieces)
    if pieces[piece_count - 1].byte_length() == 0:
        trailing_slash = True

    for idx in range(piece_count):
        ref piece = pieces[idx]
        var pb = piece.as_bytes()
        var pn = len(pb)

        if pn == 0:
            if idx != piece_count - 1:
                raise MerError[E].config(
                    String(
                        "empty interior path segment '//' is forbidden in route"
                        " pattern"
                    )
                )
            if len(segments) == 0:
                segments.append(MerRouteSegment.literal(String("/")))
            else:
                segments.append(MerRouteSegment.segment(String("/")))
            continue

        if pb[0] == UInt8(ord("*")):
            if idx != piece_count - 1:
                raise MerError[E].config(
                    String(
                        "wildcard '*remainder' must be the terminal route"
                        " segment"
                    )
                )
            if pn < 2 or not _is_ident_start(pb[1]):
                raise MerError[E].config(
                    String(
                        "wildcard capture name must start with ASCII letter"
                        " or '_'"
                    )
                )
            for k in range(2, pn):
                if not _is_ident_cont(pb[k]):
                    raise MerError[E].config(
                        String(
                            "invalid identifier character in '*remainder'"
                            " capture"
                        )
                    )
            var cap_name = String(StringSpan(unsafe_from_utf8=pb[1:pn]))
            if _has_name(seen_captures, cap_name):
                raise MerError[E].config(
                    String("duplicate capture parameter name in route pattern")
                )
            seen_captures.append(cap_name.copy())
            if len(segments) == 0:
                segments.append(MerRouteSegment.literal(String("/")))
            segments.append(MerRouteSegment.catch_all(cap_name))
            continue

        if pb[0] == UInt8(ord("{")):
            var seg = _parse_capture_piece[E](piece)
            if _has_name(seen_captures, seg.text):
                raise MerError[E].config(
                    String("duplicate capture parameter name in route pattern")
                )
            seen_captures.append(seg.text.copy())
            if len(segments) == 0:
                segments.append(MerRouteSegment.literal(String("/")))
            segments.append(seg^)
            continue

        # Literal segment must not contain stray `{`, `}`, or `*`.
        for k in range(pn):
            if (
                pb[k] == UInt8(ord("{"))
                or pb[k] == UInt8(ord("}"))
                or pb[k] == UInt8(ord("*"))
            ):
                raise MerError[E].config(
                    String(
                        "partial-segment capture/wildcard syntax is"
                        " unsupported; use whole-segment '{name}' or"
                        " '*remainder'"
                    )
                )
        var lit_with_slash = String("/") + piece
        if len(segments) == 0:
            segments.append(MerRouteSegment.literal(lit_with_slash))
        else:
            segments.append(MerRouteSegment.segment(lit_with_slash))

    return MerCompiledRoute(
        route_id,
        name,
        pattern,
        method_mask,
        segments^,
        traverse_template,
        fast_sync,
        trailing_slash,
    )


def _split_runtime_path(path: String) -> Optional[List[String]]:
    """Split an incoming request path starting with `/` into raw segment pieces.
    """
    var raw = path.as_bytes()
    var n = len(raw)
    if n == 0 or raw[0] != UInt8(ord("/")):
        return None
    var pieces = List[String]()
    if n == 1:
        return pieces^
    var start = 1
    for i in range(1, n):
        if raw[i] == UInt8(ord("/")):
            pieces.append(String(StringSpan(unsafe_from_utf8=raw[start:i])))
            start = i + 1
    pieces.append(String(StringSpan(unsafe_from_utf8=raw[start:n])))
    return pieces^


def match_route_pattern(
    route: MerCompiledRoute, method: String, path: String
) -> MerRouteMatchResult:
    """Match `(method, path)` against `route` with Axum / `effect_server::Route` semantics.

    Supports literal segments, `{name}`, scalar/regex-checked `{name:regex}`, optional and
    default captures, terminal `*remainder` catch-alls, strict UTF-8 percent-decoding of
    captures, `HEAD`->`GET` fallback, and `405 Method Not Allowed` with exact `allow_mask`.
    """
    var pieces_opt = _split_runtime_path(path)
    guard case .some(var path_pieces) = pieces_opt^ else:
        return MerRouteMatchResult.no_match()

    var seg_count = len(route.segments)
    var piece_count = len(path_pieces)
    if seg_count == 0:
        return MerRouteMatchResult.no_match()

    var captures = List[MerMatchEntry]()
    var p_idx = 0

    for s_idx in range(seg_count):
        ref seg = route.segments[s_idx]
        if seg.kind == ASGI_ROUTE_SEG_LITERAL:
            # Root literal `"/"` anchors the path without consuming a piece.
            if seg.text == "/":
                continue
            var expected_raw = seg.text.as_bytes()
            var expected = expected_raw[1 : len(expected_raw)]
            if p_idx >= piece_count:
                return MerRouteMatchResult.no_match()
            if not _span_eq(path_pieces[p_idx].as_bytes(), expected):
                return MerRouteMatchResult.no_match()
            p_idx += 1
        elif seg.kind == ASGI_ROUTE_SEG_SEGMENT:
            if seg.text == "/":
                # Explicit trailing slash segment consumes final empty piece `""`.
                if p_idx >= piece_count:
                    return MerRouteMatchResult.no_match()
                if path_pieces[p_idx].byte_length() != 0:
                    return MerRouteMatchResult.no_match()
                p_idx += 1
                continue
            var expected_raw = seg.text.as_bytes()
            var expected = expected_raw[1 : len(expected_raw)]
            if p_idx >= piece_count:
                return MerRouteMatchResult.no_match()
            if not _span_eq(path_pieces[p_idx].as_bytes(), expected):
                return MerRouteMatchResult.no_match()
            p_idx += 1
        elif seg.kind == ASGI_ROUTE_SEG_CAPTURE:
            if p_idx >= piece_count:
                return MerRouteMatchResult.no_match()
            var raw_piece = path_pieces[p_idx].as_bytes()
            if len(raw_piece) == 0:
                return MerRouteMatchResult.no_match()
            var dec_opt = _percent_decode_path_segment(raw_piece)
            guard case .some(var decoded) = dec_opt^ else:
                return MerRouteMatchResult.no_match()
            if not validate_capture_value(seg, decoded):
                return MerRouteMatchResult.no_match()
            captures.append(MerMatchEntry(seg.text, decoded))
            p_idx += 1
        elif seg.kind == ASGI_ROUTE_SEG_OPTIONAL_CAPTURE:
            if p_idx < piece_count and path_pieces[p_idx].byte_length() > 0:
                var dec_opt = _percent_decode_path_segment(
                    path_pieces[p_idx].as_bytes()
                )
                guard case .some(var decoded) = dec_opt^ else:
                    return MerRouteMatchResult.no_match()
                if not validate_capture_value(seg, decoded):
                    return MerRouteMatchResult.no_match()
                captures.append(MerMatchEntry(seg.text, decoded))
                p_idx += 1
        elif seg.kind == ASGI_ROUTE_SEG_DEFAULT_CAPTURE:
            if p_idx < piece_count and path_pieces[p_idx].byte_length() > 0:
                var dec_opt = _percent_decode_path_segment(
                    path_pieces[p_idx].as_bytes()
                )
                guard case .some(var decoded) = dec_opt^ else:
                    return MerRouteMatchResult.no_match()
                if not validate_capture_value(seg, decoded):
                    return MerRouteMatchResult.no_match()
                captures.append(MerMatchEntry(seg.text, decoded))
                p_idx += 1
            else:
                captures.append(MerMatchEntry(seg.text, seg.default_val))
        elif seg.kind == ASGI_ROUTE_SEG_CATCH_ALL:
            if p_idx >= piece_count:
                return MerRouteMatchResult.no_match()
            var remainder = String("")
            for k in range(p_idx, piece_count):
                if k > p_idx:
                    remainder += "/"
                var dec_opt = _percent_decode_path_segment(
                    path_pieces[k].as_bytes()
                )
                guard case .some(var dec_part) = dec_opt^ else:
                    return MerRouteMatchResult.no_match()
                remainder += dec_part
            captures.append(MerMatchEntry(seg.text, remainder))
            p_idx = piece_count
        else:
            return MerRouteMatchResult.no_match()

    if p_idx != piece_count:
        return MerRouteMatchResult.no_match()

    var eff_mask = effective_route_method_mask(route.method_mask)
    var req_bit = method_to_bit(method)
    if req_bit == UInt32(0) or (eff_mask & req_bit) == UInt32(0):
        return MerRouteMatchResult.method_denied(eff_mask)

    return MerRouteMatchResult.hit(
        route.route_id, route.name, captures^, route.traverse_template
    )
