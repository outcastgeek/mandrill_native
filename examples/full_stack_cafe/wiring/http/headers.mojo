"""ASGI header forwarding (no fabrication), Content-Type validation, and `SecretBytes` spans."""

from std.collections.string import StringSpan
from asgi import AsgiScope
from effect_server_identity import HttpHeader, SecretBytes
from effect_server_web import (
    ascii_lower_byte,
    ascii_lower_eq,
    read_scope_web_forwarded,
)

comptime BODY_MEDIA_JSON = UInt8(1)
comptime BODY_MEDIA_FORM = UInt8(2)
comptime BODY_MEDIA_UNSUPPORTED = UInt8(3)


def scope_header_or_empty(scope: AsgiScope, name: StaticString) -> String:
    """Read an incoming HTTP header directly via `AsgiScope.find_header`."""
    var hdr_opt = scope.find_header(name)
    if case .some(h) = hdr_opt:
        return h.value_string()
    return String("")


def _span_matches_media_prefix(
    raw: Span[mut=False, UInt8, _], expected: StaticString
) -> Bool:
    var n = len(raw)
    var start = 0
    while start < n and (raw[start] == UInt8(32) or raw[start] == UInt8(9)):
        start += 1
    var end = start
    while end < n and raw[end] != UInt8(59):
        end += 1
    while end > start and (
        raw[end - 1] == UInt8(32) or raw[end - 1] == UInt8(9)
    ):
        end -= 1
    var eb = expected.as_bytes()
    if (end - start) != len(eb):
        return False
    for i in range(len(eb)):
        if ascii_lower_byte(raw[start + i]) != eb[i]:
            return False
    return True


def parse_body_media_type(scope: AsgiScope) -> UInt8:
    """Validate incoming `Content-Type` (`application/json` or `application/x-www-form-urlencoded`).
    """
    var ct_opt = scope.find_header("content-type")
    guard case .some(ct) = ct_opt else:
        return BODY_MEDIA_UNSUPPORTED
    var val = ct.value_bytes()
    if _span_matches_media_prefix(val, "application/json"):
        return BODY_MEDIA_JSON
    if _span_matches_media_prefix(val, "application/x-www-form-urlencoded"):
        return BODY_MEDIA_FORM
    return BODY_MEDIA_UNSUPPORTED


def collect_identity_headers(
    scope: AsgiScope, include_csrf: Bool = False
) -> List[HttpHeader]:
    """Forward ONLY real incoming identity/browser headers untouched (never fabricates `Origin`).
    """
    var out = List[HttpHeader]()
    var n = scope.header_count()
    for i in range(n):
        if case .some(h) = scope.header_at(i):
            var nb = h.name_bytes()
            var is_base = (
                ascii_lower_eq(nb, "cookie")
                or ascii_lower_eq(nb, "origin")
                or ascii_lower_eq(nb, "referer")
                or ascii_lower_eq(nb, "sec-fetch-site")
            )
            var is_csrf = include_csrf and (
                ascii_lower_eq(nb, "x-csrf-token")
                or ascii_lower_eq(nb, "x-identity-csrf")
            )
            if is_base or is_csrf:
                out.append(HttpHeader(h.name_string(), h.value_string()))
    return out^


def client_rate_limit_key(scope: AsgiScope, route_tag: StaticString) -> String:
    """Build a bounded client partition key for `RateLimiter` from validated `ForwardedInfo`.
    """
    var fwd_opt = read_scope_web_forwarded(scope)
    if case .some(fwd) = fwd_opt:
        if fwd.client_ip.byte_length() > 0:
            return String(route_tag) + ":" + fwd.client_ip
    return String(route_tag) + ":local"


def secret_as_span(ref secret: SecretBytes) -> StringSpan[origin_of(secret)]:
    """Borrow a live `SecretBytes` buffer as a `StringSpan` without copying to a heap `String`.
    """
    var n = secret.byte_len()
    var addr = Int(secret.raw_address())
    if n <= 0 or addr == 0:
        return StringSpan[origin_of(secret)](
            unsafe_from_utf8=Span[UInt8, origin_of(secret)](
                unsafe_ptr=Pointer[UInt8, origin_of(secret)](
                    unsafe_from_address=1
                ),
                length=0,
            )
        )
    return StringSpan[origin_of(secret)](
        unsafe_from_utf8=Span[UInt8, origin_of(secret)](
            unsafe_ptr=Pointer[UInt8, origin_of(secret)](
                unsafe_from_address=addr
            ),
            length=n,
        )
    )
