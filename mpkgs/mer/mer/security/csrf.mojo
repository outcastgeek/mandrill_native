"""Pyramid-compatible CSRF token and HTTPS `Origin`/`Referer` verification for `@mpkgs/mer`
(`mer.security.csrf`).

Implements:
- `DefaultCsrfOptions`: explicit header name, form parameter name, origin-check policy,
  trusted origins, and enforcement toggle (zero hidden bypasses).
- `CsrfCheckOutcome`: truthy/falsy check outcome carrying a structured reason.
- `constant_time_eq` / `constant_time_str_eq`: non-short-circuiting constant-time comparison.
- `verify_csrf_token`: header-first (`opts.header_name`) then form-field (`form_token`)
  constant-time CSRF token validation (never accepts URL query parameters).
- `check_csrf_origin`: strict Pyramid 2.2 HTTPS `Origin` / `Referer` validation rejecting
  insecure downgrades, untrusted `null` origins, malformed URLs, and foreign domains.
- `verify_csrf_or_raise`: enforces origin + token checks and raises `MerError[E].csrf_rejected(...)`.
"""

from std.collections.string import StringSpan
from effect import HasMemory
from effect.core.capture import UnsafeAuditedCapture
from effect_server_web import ascii_lower_eq, ascii_lower_eq_spans
from ..http import MerError, MerRequest
from .policy import _str_list_eq


# Authoritative Pyramid CSRF header & form field identifiers (`pyramid/csrf.py`).
comptime DEFAULT_CSRF_HEADER: StaticString = StaticString("X-CSRF-Token")
comptime DEFAULT_CSRF_PARAM: StaticString = StaticString("csrf_token")


# ---------------------------------------------------------------------------
# 1. Constant-Time Equality Helpers
# ---------------------------------------------------------------------------


def constant_time_eq(a: Span[UInt8, _], b: Span[UInt8, _]) -> Bool:
    """Constant-time byte-slice comparison (never short-circuits on first mismatch).
    """
    var la = len(a)
    var lb = len(b)
    var diff = UInt8(0)
    if la != lb:
        diff = UInt8(1)
    var n = la if la < lb else lb
    for i in range(n):
        diff |= a[i] ^ b[i]
    return diff == UInt8(0)


def constant_time_eq(a: String, b: String) -> Bool:
    """Constant-time UTF-8 string comparison over byte representations."""
    return constant_time_eq(a.as_bytes(), b.as_bytes())


def constant_time_str_eq(a: String, b: String) -> Bool:
    """Explicit named alias for constant-time `String` comparison."""
    return constant_time_eq(a.as_bytes(), b.as_bytes())


# ---------------------------------------------------------------------------
# 2. Configuration & Outcome Types (`DefaultCsrfOptions`, `CsrfCheckOutcome`)
# ---------------------------------------------------------------------------


struct DefaultCsrfOptions(
    Copyable, Equatable, Movable, UnsafeAuditedCapture, Writable
):
    """Explicit CSRF verification options mirroring Pyramid's `set_default_csrf_options`.
    """

    var header_name: String
    var param_name: String
    var check_origin: Bool
    var trusted_origins: List[String]
    var require_csrf: Bool
    var allow_no_origin: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        header_name: String = String(DEFAULT_CSRF_HEADER),
        param_name: String = String(DEFAULT_CSRF_PARAM),
        check_origin: Bool = True,
        var trusted_origins: List[String] = List[String](),
        require_csrf: Bool = True,
        allow_no_origin: Bool = False,
    ):
        self.header_name = header_name.copy()
        self.param_name = param_name.copy()
        self.check_origin = check_origin
        self.trusted_origins = trusted_origins^
        self.require_csrf = require_csrf
        self.allow_no_origin = allow_no_origin

    def __init__(out self, *, copy: Self):
        self.header_name = copy.header_name.copy()
        self.param_name = copy.param_name.copy()
        self.check_origin = copy.check_origin
        self.trusted_origins = copy.trusted_origins.copy()
        self.require_csrf = copy.require_csrf
        self.allow_no_origin = copy.allow_no_origin

    def with_header_name(var self, header_name: String) -> Self:
        self.header_name = header_name.copy()
        return self^

    def with_param_name(var self, param_name: String) -> Self:
        self.param_name = param_name.copy()
        return self^

    def with_check_origin(var self, check_origin: Bool) -> Self:
        self.check_origin = check_origin
        return self^

    def with_require_csrf(var self, require_csrf: Bool) -> Self:
        self.require_csrf = require_csrf
        return self^

    def with_allow_no_origin(var self, allow_no_origin: Bool) -> Self:
        self.allow_no_origin = allow_no_origin
        return self^

    def with_trusted_origin(var self, origin: String) -> Self:
        self.trusted_origins.append(origin.copy())
        return self^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.header_name == other.header_name
            and self.param_name == other.param_name
            and self.check_origin == other.check_origin
            and self.require_csrf == other.require_csrf
            and self.allow_no_origin == other.allow_no_origin
            and _str_list_eq(self.trusted_origins, other.trusted_origins)
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "DefaultCsrfOptions(header=",
            self.header_name,
            ", param=",
            self.param_name,
            ", check_origin=",
            self.check_origin,
            ", require_csrf=",
            self.require_csrf,
            ", trusted_origins=",
            len(self.trusted_origins),
            ")",
        )

    def write_repr_to(self, mut writer: Some[Writer]):
        self.write_to(writer)


struct CsrfCheckOutcome(
    Boolable, Copyable, Equatable, Movable, UnsafeAuditedCapture, Writable
):
    """Typed outcome of CSRF token or origin verification."""

    var ok: Bool
    var reason: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, ok: Bool, reason: String = String("")):
        self.ok = ok
        self.reason = reason.copy()

    def __init__(out self, *, copy: Self):
        self.ok = copy.ok
        self.reason = copy.reason.copy()

    @staticmethod
    def passed(reason: String = String("ok")) -> Self:
        return Self(True, reason)

    @staticmethod
    def failed(reason: String) -> Self:
        return Self(False, reason)

    def __bool__(self) -> Bool:
        return self.ok

    def __eq__(self, other: Self) -> Bool:
        return self.ok == other.ok and self.reason == other.reason

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "CsrfCheckOutcome(ok=", self.ok, ", reason=", self.reason, ")"
        )

    def write_repr_to(self, mut writer: Some[Writer]):
        self.write_to(writer)


# ---------------------------------------------------------------------------
# 3. Internal Request Header & URL Origin Parsing Helpers
# ---------------------------------------------------------------------------


def _request_header_runtime[
    R: HasMemory & Deinitable
](req: MerRequest[R], name: String) -> Optional[String]:
    """Case-insensitive ASCII header lookup for a runtime `String` header name on live or dummy requests.
    """
    if name.byte_length() == 0:
        return None
    var target = name.as_bytes()
    if case .some(sc) = req.scope():
        var count = sc.header_count()
        for i in range(count):
            if case .some(hdr) = sc.header_at(i):
                if ascii_lower_eq_spans(hdr.name_bytes(), target):
                    return hdr.value_string()
        return None

    for i in range(len(req._dummy_headers)):
        if req._dummy_headers[i].name_equals_str(name):
            return req._dummy_headers[i].value.copy()
    return None


def _trim_ascii_ws(raw: Span[mut=False, UInt8, _]) -> Tuple[Int, Int]:
    var s = 0
    var e = len(raw)
    while s < e and (raw[s] == UInt8(32) or raw[s] == UInt8(9)):
        s += 1
    while e > s and (raw[e - 1] == UInt8(32) or raw[e - 1] == UInt8(9)):
        e -= 1
    return (s, e)


def _last_space_token(value: String) -> String:
    """Return the last non-empty space-separated token (matching Pyramid `origin.split(' ')[-1]`).
    """
    var raw = value.as_bytes()
    var s, e = _trim_ascii_ws(raw)
    if s >= e:
        return String("")
    var last_space = -1
    for i in range(s, e):
        if raw[i] == UInt8(32):
            last_space = i
    if last_space >= 0:
        return String(StringSpan(unsafe_from_utf8=raw[last_space + 1 : e]))
    return String(StringSpan(unsafe_from_utf8=raw[s:e]))


def _has_balanced_ipv6_brackets(netloc: Span[mut=False, UInt8, _]) -> Bool:
    var open_count = 0
    var close_count = 0
    for i in range(len(netloc)):
        var b = netloc[i]
        if b == UInt8(ord("[")):
            open_count += 1
            if i != 0 or open_count > 1:
                return False
        elif b == UInt8(ord("]")):
            close_count += 1
            if open_count != 1 or close_count > 1:
                return False
        elif (
            b == UInt8(32) or b == UInt8(9) or b == UInt8(10) or b == UInt8(13)
        ):
            return False
    return open_count == close_count


def _strip_default_port(
    netloc: Span[mut=False, UInt8, _], default_port: StaticString
) -> Tuple[Int, Int]:
    """Strip `:443` or `:80` suffix from a validated `host[:port]` or `[ipv6][:port]` span.
    """
    var n = len(netloc)
    var p = default_port.as_bytes()
    var plen = len(p)
    if n <= plen + 1:
        return (0, n)
    var colon_idx = n - plen - 1
    if netloc[colon_idx] != UInt8(ord(":")):
        return (0, n)
    for i in range(plen):
        if netloc[colon_idx + 1 + i] != p[i]:
            return (0, n)
    # Reject bare IPv6 literal without brackets that happens to end in `:443`.
    var has_other_colon = False
    var has_close_bracket = False
    for i in range(colon_idx):
        if netloc[i] == UInt8(ord(":")):
            has_other_colon = True
        elif netloc[i] == UInt8(ord("]")):
            has_close_bracket = True
    if has_other_colon and not has_close_bracket:
        return (0, n)
    return (0, colon_idx)


def _parse_url_scheme_and_netloc(
    url: String,
) -> Tuple[Bool, String, String]:
    """Parse `scheme://netloc[/...]` into `(valid, scheme, netloc)`."""
    var raw = url.as_bytes()
    var n = len(raw)
    if n < 4:
        return (False, String(""), String(""))
    var sep = -1
    for i in range(n - 2):
        if (
            raw[i] == UInt8(ord(":"))
            and raw[i + 1] == UInt8(ord("/"))
            and raw[i + 2] == UInt8(ord("/"))
        ):
            sep = i
            break
    if sep <= 0:
        return (False, String(""), String(""))
    var netloc_start = sep + 3
    if netloc_start >= n:
        return (False, String(""), String(""))
    var netloc_end = n
    for i in range(netloc_start, n):
        var b = raw[i]
        if b == UInt8(ord("/")) or b == UInt8(ord("?")) or b == UInt8(ord("#")):
            netloc_end = i
            break
    if netloc_end <= netloc_start:
        return (False, String(""), String(""))
    var netloc_span = raw[netloc_start:netloc_end]
    if not _has_balanced_ipv6_brackets(netloc_span):
        return (False, String(""), String(""))
    var scheme_str = String(StringSpan(unsafe_from_utf8=raw[0:sep]))
    var netloc_str = String(StringSpan(unsafe_from_utf8=netloc_span))
    return (True, scheme_str^, netloc_str^)


def _normalize_https_netloc(netloc: String) -> String:
    var raw = netloc.as_bytes()
    var s, e = _strip_default_port(raw, StaticString("443"))
    return String(StringSpan(unsafe_from_utf8=raw[s:e]))


def _is_same_trusted_domain(
    origin_netloc: String, trusted_entry: String
) -> Bool:
    """Match an HTTPS `origin_netloc` against a trusted host or `https://host[:port]` entry.

    Supports Pyramid's `is_same_domain` leading-dot subdomain wildcard (`.example.com`)
    and normalizes default HTTPS port `:443`, while rejecting insecure `http://` entries.
    """
    var raw = trusted_entry.as_bytes()
    var s, e = _trim_ascii_ws(raw)
    if s >= e:
        return False
    var entry = String(StringSpan(unsafe_from_utf8=raw[s:e]))

    var candidate = entry.copy()
    var has_scheme, entry_scheme, entry_netloc = _parse_url_scheme_and_netloc(
        entry
    )
    if has_scheme:
        if not ascii_lower_eq(entry_scheme.as_bytes(), "https"):
            return False
        candidate = entry_netloc^

    var norm_origin = _normalize_https_netloc(origin_netloc)
    var norm_trusted = _normalize_https_netloc(candidate)
    var ob = norm_origin.as_bytes()
    var tb = norm_trusted.as_bytes()
    if len(tb) == 0:
        return False

    if ascii_lower_eq_spans(ob, tb):
        return True

    # Pyramid `is_same_domain`: leading `.example.com` matches `sub.example.com` and `example.com`.
    if tb[0] == UInt8(ord(".")) and len(tb) > 1:
        if ascii_lower_eq_spans(ob, tb[1 : len(tb)]):
            return True
        if len(ob) > len(tb):
            var suffix = ob[len(ob) - len(tb) : len(ob)]
            if ascii_lower_eq_spans(suffix, tb):
                return True

    return False


# ---------------------------------------------------------------------------
# 4. CSRF Origin & Token Verification API
# ---------------------------------------------------------------------------


def check_csrf_origin[
    R: HasMemory & Deinitable
](req: MerRequest[R], opts: DefaultCsrfOptions) -> CsrfCheckOutcome:
    """Verify request `Origin` (falling back to `Referer`) on HTTPS requests per Pyramid 2.2.

    - Passes immediately when `opts.check_origin` is `False` or `req.scheme()` is not `https`.
    - Rejects missing `Origin`/`Referer` unless `opts.allow_no_origin` is `True`.
    - Rejects `Origin: null` unless `"null"` is explicitly listed in `opts.trusted_origins`.
    - Rejects insecure (non-`https`) origins/referrers and untrusted hosts.
    """
    if not opts.check_origin:
        return CsrfCheckOutcome.passed(String("origin check disabled"))

    var scheme = req.scheme()
    if not ascii_lower_eq(scheme.as_bytes(), "https"):
        return CsrfCheckOutcome.passed(
            String("origin check skipped on non-HTTPS scheme")
        )

    var origin_str = String("")
    var origin_is_referrer = False
    var origin_hdr = _request_header_runtime(req, String("origin"))
    if case .some(ref raw_origin) = origin_hdr:
        origin_str = _last_space_token(raw_origin)
    else:
        origin_is_referrer = True
        var ref_hdr = _request_header_runtime(req, String("referer"))
        if case .some(ref raw_ref) = ref_hdr:
            var rb = raw_ref.as_bytes()
            var rs, re = _trim_ascii_ws(rb)
            if rs < re:
                origin_str = String(StringSpan(unsafe_from_utf8=rb[rs:re]))

    if origin_str.byte_length() == 0:
        if opts.allow_no_origin:
            return CsrfCheckOutcome.passed(
                String("missing Origin/Referer allowed by policy")
            )
        return CsrfCheckOutcome.failed(
            String("Origin checking failed - missing Origin or Referer.")
        )

    if not origin_is_referrer and origin_str == String("null"):
        for i in range(len(opts.trusted_origins)):
            if opts.trusted_origins[i] == String("null"):
                return CsrfCheckOutcome.passed(
                    String("Origin: null explicitly trusted")
                )
        return CsrfCheckOutcome.failed(
            String(
                "Origin checking failed - null does not match any trusted"
                " origins."
            )
        )

    var valid_url, origin_scheme, origin_netloc = _parse_url_scheme_and_netloc(
        origin_str
    )
    if not valid_url:
        return CsrfCheckOutcome.failed(
            String("Origin checking failed - ")
            + origin_str
            + String(" is not a valid URL.")
        )

    if not ascii_lower_eq(origin_scheme.as_bytes(), "https"):
        return CsrfCheckOutcome.failed(
            String(
                "Origin checking failed - Origin is insecure while host is"
                " secure."
            )
        )

    var req_host = req.host()
    if req_host.byte_length() > 0 and _is_same_trusted_domain(
        origin_netloc, req_host
    ):
        return CsrfCheckOutcome.passed(String("origin matches request host"))

    for i in range(len(opts.trusted_origins)):
        if _is_same_trusted_domain(origin_netloc, opts.trusted_origins[i]):
            return CsrfCheckOutcome.passed(
                String("origin matches configured trusted_origins")
            )

    return CsrfCheckOutcome.failed(
        String("Origin checking failed - ")
        + origin_str
        + String(" does not match any trusted origins.")
    )


def verify_csrf_token[
    R: HasMemory & Deinitable
](
    req: MerRequest[R],
    expected_token: String,
    opts: DefaultCsrfOptions,
    form_token: Optional[String] = None,
) -> CsrfCheckOutcome:
    """Verify the supplied CSRF token against `expected_token` in constant time.

    Checks `opts.header_name` first (matching Pyramid's header-before-body order), then
    falls back to `form_token` when the header is absent or empty. Never reads URL query
    parameters.
    """
    if not opts.require_csrf:
        return CsrfCheckOutcome.passed(String("CSRF token check disabled"))

    if expected_token.byte_length() == 0:
        return CsrfCheckOutcome.failed(
            String("CSRF verification failed - missing expected token.")
        )

    var supplied = String("")
    if opts.header_name.byte_length() > 0:
        var hdr_opt = _request_header_runtime(req, opts.header_name)
        if case .some(ref hdr_val) = hdr_opt:
            supplied = hdr_val.copy()

    if supplied.byte_length() == 0:
        if case .some(ref fval) = form_token:
            supplied = fval.copy()

    if supplied.byte_length() == 0:
        return CsrfCheckOutcome.failed(
            String("CSRF verification failed - missing supplied token.")
        )

    if not constant_time_eq(expected_token.as_bytes(), supplied.as_bytes()):
        return CsrfCheckOutcome.failed(
            String("CSRF verification failed - invalid CSRF token.")
        )

    return CsrfCheckOutcome.passed(String("CSRF token verified"))


def verify_csrf_or_raise[
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](
    req: MerRequest[R],
    expected_token: String,
    opts: DefaultCsrfOptions,
    form_token: Optional[String] = None,
) raises MerError[E]:
    """Enforce both `check_csrf_origin` and `verify_csrf_token`, raising
    `MerError[E].csrf_rejected(...)` on untrusted origin or token mismatch.
    """
    if opts.check_origin:
        var origin_res = check_csrf_origin(req, opts)
        if not origin_res.ok:
            raise MerError[E].csrf_rejected(origin_res.reason)

    if opts.require_csrf:
        var token_res = verify_csrf_token(req, expected_token, opts, form_token)
        if not token_res.ok:
            raise MerError[E].csrf_rejected(token_res.reason)
