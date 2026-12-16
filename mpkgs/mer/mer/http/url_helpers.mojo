"""Leaf compile-time-verified reverse URL & RFC 3986 helpers for `@mpkgs/mer`
(`mer.http.url_helpers`).

Intentionally a leaf module importing ONLY `std.*`, `effect`, `asgi`, `..config.*`, and
`.errors` (ZERO imports from `routing`, `traversal`, `assets`, or `configurator`) so
`MerRequest`, `MerRoutes`, `MerBoundUrls`, and `HtmlNode` views share one canonical
implementation with zero circular imports.
"""

from std.builtin.variadics import _MLIR
from std.collections.string import StringSpan
from std.collections.string.string_span import get_static_string
from effect.core.capture import UnsafeAuditedCapture
from ..config.actions import (
    PathList,
    PathSegment,
    PathSegmentSpec,
    PushPath,
    static_str_eq,
)
from ..config.configurator import MerConfigSpec
from ..config.introspector import (
    active_route_full_pattern,
    has_active_static_view,
    verify_route_url_captures,
)
from .errors import HttpError, MerError


# ---------------------------------------------------------------------------
# Authoritative Protocol & Encoding Constants (RFC 3986 / RFC 9110)
# ---------------------------------------------------------------------------

comptime _HEX_UPPER: StaticString = StaticString("0123456789ABCDEF")
comptime _HEX_NIBBLE_SHIFT: UInt8 = 4
comptime _HEX_LOW_NIBBLE_MASK: UInt8 = 0x0F
comptime _ASCII_CTRL_LIMIT: UInt8 = 0x20
comptime _ASCII_DEL: UInt8 = 0x7F
comptime _SCHEME_HTTP: StaticString = StaticString("http")
comptime _SCHEME_HTTPS: StaticString = StaticString("https")
comptime _HTTP_DEFAULT_PORT: StaticString = StaticString("80")
comptime _HTTPS_DEFAULT_PORT: StaticString = StaticString("443")
comptime _SCHEME_DELIM: StaticString = StaticString("://")


# ---------------------------------------------------------------------------
# 1. Comptime-Keyed Route Parameters (`RouteParamSpec`, `RouteParam`, `OwnedRouteParam`)
# ---------------------------------------------------------------------------


trait RouteParamSpec:
    """Comptime-keyed route capture parameter carrying its capture name as `Key`.
    """

    comptime Key: StaticString

    def param_value_string(self) -> String:
        ...


struct RouteParam[KeyParam: StaticString, o: ImmOrigin](
    Copyable, ImplicitlyCopyable, Movable, RouteParamSpec
):
    """Zero-copy borrowed route capture parameter created via `param["key"](val)`.
    """

    comptime Key: StaticString = Self.KeyParam
    var value: StringSpan[Self.o]

    def __init__(out self, value: StringSpan[Self.o]):
        self.value = value

    def param_value_string(self) -> String:
        return String(self.value)


struct OwnedRouteParam[KeyParam: StaticString](
    Copyable, Movable, RouteParamSpec
):
    """Owned route capture parameter for integer or materialized string values.
    """

    comptime Key: StaticString = Self.KeyParam
    var value: String

    def __init__(out self, var value: String):
        self.value = value^

    def __init__(out self, *, copy: Self):
        self.value = copy.value.copy()

    def param_value_string(self) -> String:
        return self.value.copy()


def param[
    o: ImmOrigin, //, Key: StaticString
](value: StringSpan[o]) -> RouteParam[Key, o]:
    """Bind a zero-copy `String`, `StaticString`, `StringLiteral`, or `StringSpan` to capture `Key`.
    """
    return RouteParam[Key, o](value)


def param[Key: StaticString](value: Int) -> OwnedRouteParam[Key]:
    """Format an `Int` capture value bound to comptime capture `Key`."""
    return OwnedRouteParam[Key](String(value))


def param[Key: StaticString](value: Int64) -> OwnedRouteParam[Key]:
    """Format an `Int64` capture value bound to comptime capture `Key`."""
    return OwnedRouteParam[Key](String(value))


def param[Key: StaticString](value: UInt64) -> OwnedRouteParam[Key]:
    """Format a `UInt64` capture value bound to comptime capture `Key`."""
    return OwnedRouteParam[Key](String(value))


# ---------------------------------------------------------------------------
# 2. Query Parameters (`QueryParam`, `qparam`)
# ---------------------------------------------------------------------------


struct QueryParam(Copyable, Equatable, Movable, UnsafeAuditedCapture, Writable):
    """Owned `(key, value)` URL query parameter pair for reverse URL generation.
    """

    var key: String
    var value: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var key: String, var value: String):
        self.key = key^
        self.value = value^

    def __init__(out self, *, copy: Self):
        self.key = copy.key.copy()
        self.value = copy.value.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.key == other.key and self.value == other.value

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.key, "=", self.value)

    def write_repr_to(self, mut writer: Some[Writer]):
        writer.write("QueryParam(key=", self.key, ", value=", self.value, ")")


def qparam(key: StringSpan, value: StringSpan) -> QueryParam:
    """Construct a `QueryParam` from any `String`, `StaticString`, or `StringSpan` pair.
    """
    return QueryParam(String(key), String(value))


def qparam(key: StringSpan, value: Int) -> QueryParam:
    """Construct a `QueryParam` formatting an `Int` value."""
    return QueryParam(String(key), String(value))


def qparam(key: StringSpan, value: Int64) -> QueryParam:
    """Construct a `QueryParam` formatting an `Int64` value."""
    return QueryParam(String(key), String(value))


def qparam(key: StringSpan, value: UInt64) -> QueryParam:
    """Construct a `QueryParam` formatting a `UInt64` value."""
    return QueryParam(String(key), String(value))


# ---------------------------------------------------------------------------
# 3. Comptime `ParamKeyList[*Ps]` & Compile-Time Verification Gates
# ---------------------------------------------------------------------------


def _param_keys_from_pack[
    idx: Int, *Ps: RouteParamSpec
]() -> _MLIR.KGENParamListType[PathSegmentSpec]:
    comptime if idx >= len(Ps):
        return TypeList.of[Trait=PathSegmentSpec]().values
    else:
        return TypeList._concat[
            TypeList.of[
                Trait=PathSegmentSpec, PathSegment[Ps[idx].Key]
            ]().values,
            _param_keys_from_pack[idx + 1, *Ps](),
        ]().values


struct ParamKeyList[*Ps: RouteParamSpec](
    Copyable, ImplicitlyCopyable, Movable, PathList
):
    """Compile-time `PathList` projecting `Ps[i].Key` directly from a variadic `*Ps: RouteParamSpec` pack.
    """

    comptime Depth: Int = len(Self.Ps)

    @staticmethod
    def segment_types() -> _MLIR.KGENParamListType[PathSegmentSpec]:
        return _param_keys_from_pack[0, *Self.Ps]()


def pattern_has_capture[
    Pattern: StaticString, CaptureKey: StaticString
]() -> Bool:
    """Return True at compile time iff `Pattern` declares `{CaptureKey}` or `{CaptureKey:...}` (exact segment match).
    """
    var raw = Pattern.as_bytes()
    var target = CaptureKey.as_bytes()
    var n = len(raw)
    var tn = len(target)
    if tn == 0:
        return False
    var i = 0
    while i < n:
        var b = raw[i]
        if b == UInt8(ord("{")):
            var name_start = i + 1
            var j = name_start
            var depth = 1
            var colon_idx = -1
            while j < n and depth > 0:
                var cb = raw[j]
                if cb == UInt8(ord("\\")) and j + 1 < n:
                    j += 2
                    continue
                if cb == UInt8(ord("{")):
                    depth += 1
                elif cb == UInt8(ord("}")):
                    depth -= 1
                    if depth == 0:
                        break
                elif cb == UInt8(ord(":")) and depth == 1 and colon_idx < 0:
                    colon_idx = j
                j += 1
            if depth == 0:
                var name_end = colon_idx if colon_idx >= 0 else j
                if (name_end - name_start) == tn:
                    var same = True
                    for k in range(tn):
                        if raw[name_start + k] != target[k]:
                            same = False
                            break
                    if same:
                        return True
            i = j + 1 if j < n else n
            continue
        if b == UInt8(ord("*")):
            break
        i += 1
    return False


def route_has_capture[
    Cfg: MerConfigSpec,
    RouteName: StaticString,
    CaptureKey: StaticString,
]() -> Bool:
    """Return True at compile time iff active route `RouteName` declares `{CaptureKey}` or `{CaptureKey:...}`.
    """
    comptime pat = active_route_full_pattern[Cfg.ActionsType, RouteName]()
    return pattern_has_capture[pat, CaptureKey]()


def param_pack_has_key[Key: StaticString, *Ps: RouteParamSpec]() -> Bool:
    """Return True at compile time iff any parameter in `*Ps` carries `Key`."""
    comptime for i in range(len(Ps)):
        comptime if static_str_eq(Ps[i].Key, Key):
            return True
    return False


def _assert_valid_route_path_list[
    Cfg: MerConfigSpec,
    RouteName: StaticString,
    Provided: PathList,
]():
    comptime status = verify_route_url_captures[
        Cfg.ActionsType, RouteName, Provided
    ]()
    comptime assert (
        status != 1
    ), "ReverseUrlError: route references an unregistered route name"
    comptime assert status != 2, (
        "ReverseUrlError: route omits one or more required route capture"
        " parameters"
    )
    comptime assert status != 3, (
        "ReverseUrlError: route supplied a capture parameter not declared by"
        " the route"
    )


def assert_valid_route_params[
    Cfg: MerConfigSpec,
    RouteName: StaticString,
    *Ps: RouteParamSpec,
]():
    """Fail compilation if `RouteName` is unregistered, misses a required capture, or supplies an undeclared key.
    """
    _assert_valid_route_path_list[Cfg, RouteName, ParamKeyList[*Ps]]()


def assert_valid_route_params_with_pregenerated[
    Cfg: MerConfigSpec,
    RouteName: StaticString,
    PregenKey: StaticString,
    *Ps: RouteParamSpec,
]():
    """Validate route parameters allowing Pyramid `IRoutePregenerator` auto-fill of `PregenKey`.

    If active route `RouteName` declares `{PregenKey}` and `*Ps` does not supply `PregenKey`,
    validates with `PregenKey` injected; otherwise validates `*Ps` verbatim.
    """
    comptime if route_has_capture[
        Cfg, RouteName, PregenKey
    ]() and not param_pack_has_key[PregenKey, *Ps]():
        _assert_valid_route_path_list[
            Cfg, RouteName, PushPath[ParamKeyList[*Ps], PregenKey]
        ]()
    else:
        _assert_valid_route_path_list[Cfg, RouteName, ParamKeyList[*Ps]]()


def assert_valid_static_view[
    Cfg: MerConfigSpec,
    Name: StaticString,
]():
    """Fail compilation if `Name` is not registered as an active `ACTION_STATIC_VIEW`.
    """
    comptime assert has_active_static_view[Cfg.ActionsType, Name](), (
        "ReverseUrlError: static_path / static_url references an unregistered"
        " static view name"
    )


# ---------------------------------------------------------------------------
# 4. Pyramid `parse_url_overrides` Origin Resolver (RFC 9110 Default Port Stripping)
# ---------------------------------------------------------------------------


def _bytes_eq_static(
    raw: Span[mut=False, UInt8, _], expected: StaticString
) -> Bool:
    var exp = expected.as_bytes()
    if len(raw) != len(exp):
        return False
    for i in range(len(exp)):
        if raw[i] != exp[i]:
            return False
    return True


def _bytes_starts_with_static(
    raw: Span[mut=False, UInt8, _], prefix: StaticString
) -> Bool:
    var pb = prefix.as_bytes()
    var pn = len(pb)
    if len(raw) < pn:
        return False
    for i in range(pn):
        if raw[i] != pb[i]:
            return False
    return True


def _trim_trailing_slashes_span(raw: Span[mut=False, UInt8, _]) -> String:
    var end = len(raw)
    while end > 0 and raw[end - 1] == UInt8(ord("/")):
        end -= 1
    if end == 0:
        return String("")
    return String(StringSpan(unsafe_from_utf8=raw[0:end]))


def _trim_leading_slashes_span(raw: Span[mut=False, UInt8, _]) -> String:
    var n = len(raw)
    var start = 0
    while start < n and raw[start] == UInt8(ord("/")):
        start += 1
    if start >= n:
        return String("")
    return String(StringSpan(unsafe_from_utf8=raw[start:n]))


def _split_host_and_port(raw_host: String) -> Tuple[String, String]:
    """Split a host[:port] header/authority value while preserving IPv6 `[::1]:8080` brackets.
    """
    var b = raw_host.as_bytes()
    var n = len(b)
    if n == 0:
        return (String(""), String(""))

    if b[0] == UInt8(ord("[")):
        var close_idx = -1
        for i in range(1, n):
            if b[i] == UInt8(ord("]")):
                close_idx = i
                break
        if close_idx > 0:
            var host_part = String(
                StringSpan(unsafe_from_utf8=b[0 : close_idx + 1])
            )
            if close_idx + 1 < n and b[close_idx + 1] == UInt8(ord(":")):
                var port_part = String(
                    StringSpan(unsafe_from_utf8=b[close_idx + 2 : n])
                )
                return (host_part^, port_part^)
            return (host_part^, String(""))
        return (raw_host.copy(), String(""))

    var colon_count = 0
    var colon_idx = -1
    for i in range(n):
        if b[i] == UInt8(ord(":")):
            colon_count += 1
            colon_idx = i
    if colon_count == 1:
        var host_part = String(StringSpan(unsafe_from_utf8=b[0:colon_idx]))
        var port_part = String(
            StringSpan(unsafe_from_utf8=b[colon_idx + 1 : n])
        )
        return (host_part^, port_part^)
    return (raw_host.copy(), String(""))


def resolve_url_origin(
    req_scheme: String,
    req_host: String,
    req_root_path: String,
    scheme: StringSpan = StaticString(""),
    host: StringSpan = StaticString(""),
    port: Int = 0,
    app_url: StringSpan = StaticString(""),
) -> String:
    """Resolve `scheme://host[:port][root_path]` with exact Pyramid `parse_url_overrides` semantics.

    - If `app_url` is non-empty, strips trailing `/` and returns it directly (taking precedence
      over `scheme`, `host`, `port`, and `req_root_path`).
    - Otherwise resolves effective `scheme`, `host`, and `port`, preserving IPv6 `[::1]` brackets
      and stripping default ports (`:80` for `http`, `:443` for `https`), then appends normalized
      `req_root_path` without a trailing slash.
    """
    var app_bytes = app_url.as_bytes()
    if len(app_bytes) > 0:
        return _trim_trailing_slashes_span(app_bytes)

    var scheme_overridden = len(scheme.as_bytes()) > 0
    var eff_scheme = String(scheme) if scheme_overridden else req_scheme.copy()
    var raw_host = String(host) if len(host.as_bytes()) > 0 else req_host.copy()
    var host_part, host_port = _split_host_and_port(raw_host)

    var eff_port: String
    if port > 0:
        eff_port = String(port)
    elif scheme_overridden and _bytes_eq_static(
        eff_scheme.as_bytes(), _SCHEME_HTTPS
    ):
        eff_port = String(_HTTPS_DEFAULT_PORT)
    elif scheme_overridden and _bytes_eq_static(
        eff_scheme.as_bytes(), _SCHEME_HTTP
    ):
        eff_port = String(_HTTP_DEFAULT_PORT)
    else:
        eff_port = host_port^

    if _bytes_eq_static(
        eff_scheme.as_bytes(), _SCHEME_HTTPS
    ) and _bytes_eq_static(eff_port.as_bytes(), _HTTPS_DEFAULT_PORT):
        eff_port = String("")
    elif _bytes_eq_static(
        eff_scheme.as_bytes(), _SCHEME_HTTP
    ) and _bytes_eq_static(eff_port.as_bytes(), _HTTP_DEFAULT_PORT):
        eff_port = String("")

    var out = eff_scheme + String(_SCHEME_DELIM) + host_part
    if eff_port.byte_length() > 0:
        out += ":"
        out += eff_port

    var trimmed_root = _trim_trailing_slashes_span(req_root_path.as_bytes())
    if trimmed_root.byte_length() > 0:
        if trimmed_root.as_bytes()[0] != UInt8(ord("/")):
            out += "/"
        out += trimmed_root
    return out^


# ---------------------------------------------------------------------------
# 5. RFC 3986 Percent-Encoding Helpers
# ---------------------------------------------------------------------------


def _append_percent_byte(mut out: String, b: UInt8):
    var hex = _HEX_UPPER.as_bytes()
    var hi = Int(b >> _HEX_NIBBLE_SHIFT)
    var lo = Int(b & _HEX_LOW_NIBBLE_MASK)
    out += "%"
    out += StringSpan(unsafe_from_utf8=hex[hi : hi + 1])
    out += StringSpan(unsafe_from_utf8=hex[lo : lo + 1])


def _needs_path_segment_encode(b: UInt8) -> Bool:
    """Exact RFC 3986 `SEGMENT` AsciiSet from `crates/effect_server/src/route.rs`.
    """
    if b < _ASCII_CTRL_LIMIT or b >= _ASCII_DEL:
        return True
    return (
        b == UInt8(ord(" "))
        or b == UInt8(ord('"'))
        or b == UInt8(ord("#"))
        or b == UInt8(ord("%"))
        or b == UInt8(ord("/"))
        or b == UInt8(ord(":"))
        or b == UInt8(ord(";"))
        or b == UInt8(ord("<"))
        or b == UInt8(ord("="))
        or b == UInt8(ord(">"))
        or b == UInt8(ord("?"))
        or b == UInt8(ord("["))
        or b == UInt8(ord("\\"))
        or b == UInt8(ord("]"))
        or b == UInt8(ord("^"))
        or b == UInt8(ord("`"))
        or b == UInt8(ord("{"))
        or b == UInt8(ord("|"))
        or b == UInt8(ord("}"))
    )


def _is_rfc3986_unreserved(b: UInt8) -> Bool:
    """RFC 3986 section 2.3: ALPHA / DIGIT / '-' / '.' / '_' / '~'."""
    return (
        (b >= UInt8(ord("A")) and b <= UInt8(ord("Z")))
        or (b >= UInt8(ord("a")) and b <= UInt8(ord("z")))
        or (b >= UInt8(ord("0")) and b <= UInt8(ord("9")))
        or b == UInt8(ord("-"))
        or b == UInt8(ord("."))
        or b == UInt8(ord("_"))
        or b == UInt8(ord("~"))
    )


def _is_rfc3986_sub_delim(b: UInt8) -> Bool:
    """RFC 3986 section 2.2 sub-delims."""
    return (
        b == UInt8(ord("!"))
        or b == UInt8(ord("$"))
        or b == UInt8(ord("&"))
        or b == UInt8(ord("'"))
        or b == UInt8(ord("("))
        or b == UInt8(ord(")"))
        or b == UInt8(ord("*"))
        or b == UInt8(ord("+"))
        or b == UInt8(ord(","))
        or b == UInt8(ord(";"))
        or b == UInt8(ord("="))
    )


def _is_resource_pchar(b: UInt8) -> Bool:
    """RFC 3986 section 3.3 `pchar` matching Pyramid `PATH_SEGMENT_SAFE` (preserves `@@`).
    """
    return (
        _is_rfc3986_unreserved(b)
        or _is_rfc3986_sub_delim(b)
        or b == UInt8(ord(":"))
        or b == UInt8(ord("@"))
    )


def _is_safe_fragment_byte(b: UInt8) -> Bool:
    """RFC 3986 section 3.5 fragment safe bytes matching Pyramid `ANCHOR_SAFE`.
    """
    return _is_resource_pchar(b) or b == UInt8(ord("/")) or b == UInt8(ord("?"))


def url_percent_encode_path_segment(value: StringSpan) -> String:
    """RFC 3986 percent-encode one route path segment identically to `effect_server::Route::path`.
    """
    var raw = value.as_bytes()
    var n = len(raw)
    var out = String(capacity_bytes=n)
    var i = 0
    while i < n:
        var run_start = i
        while i < n and not _needs_path_segment_encode(raw[i]):
            i += 1
        if i > run_start:
            out += StringSpan(unsafe_from_utf8=raw[run_start:i])
        if i < n:
            _append_percent_byte(out, raw[i])
            i += 1
    return out^


def url_percent_encode_catch_all(tail: StringSpan) -> String:
    """Encode a `*remainder` catch-all value preserving `/` boundaries (`effect_server::join_rest`).
    """
    var raw = tail.as_bytes()
    var n = len(raw)
    var start = 0
    while start < n and raw[start] == UInt8(ord("/")):
        start += 1
    var out = String(capacity_bytes=n - start)
    var seg_start = start
    var first = True
    for i in range(start, n + 1):
        if i == n or raw[i] == UInt8(ord("/")):
            if not first:
                out += "/"
            first = False
            out += url_percent_encode_path_segment(
                StringSpan(unsafe_from_utf8=raw[seg_start:i])
            )
            seg_start = i + 1
    return out^


def url_percent_encode_query_component(value: StringSpan) -> String:
    """Strict RFC 3986 percent-encoding for URL query parameter keys and values.
    """
    var raw = value.as_bytes()
    var n = len(raw)
    var out = String(capacity_bytes=n)
    var i = 0
    while i < n:
        var run_start = i
        while i < n and _is_rfc3986_unreserved(raw[i]):
            i += 1
        if i > run_start:
            out += StringSpan(unsafe_from_utf8=raw[run_start:i])
        if i < n:
            _append_percent_byte(out, raw[i])
            i += 1
    return out^


def url_percent_encode_fragment(anchor: StringSpan) -> String:
    """RFC 3986 section 3.5 percent-encoding for URL fragments (strips optional leading `#`).
    """
    var raw = anchor.as_bytes()
    var n = len(raw)
    var start = 0
    if n > 0 and raw[0] == UInt8(ord("#")):
        start = 1
    var out = String(capacity_bytes=n - start)
    var i = start
    while i < n:
        var run_start = i
        while i < n and _is_safe_fragment_byte(raw[i]):
            i += 1
        if i > run_start:
            out += StringSpan(unsafe_from_utf8=raw[run_start:i])
        if i < n:
            _append_percent_byte(out, raw[i])
            i += 1
    return out^


def _url_quote_resource_segment(segment: StringSpan) -> String:
    """RFC 3986 `pchar` segment encoding matching Pyramid `quote_path_segment` (preserves `@@`).
    """
    var raw = segment.as_bytes()
    var n = len(raw)
    var out = String(capacity_bytes=n)
    var i = 0
    while i < n:
        var run_start = i
        while i < n and _is_resource_pchar(raw[i]):
            i += 1
        if i > run_start:
            out += StringSpan(unsafe_from_utf8=raw[run_start:i])
        if i < n:
            _append_percent_byte(out, raw[i])
            i += 1
    return out^


# ---------------------------------------------------------------------------
# 6. Pure Route, Resource, and Static Path Builders
# ---------------------------------------------------------------------------


def _string_contains_byte(s: String, target: UInt8) -> Bool:
    var b = s.as_bytes()
    for i in range(len(b)):
        if b[i] == target:
            return True
    return False


def _append_query_and_anchor_to(
    mut out: String, query: List[QueryParam], anchor: StringSpan
):
    var qn = len(query)
    if qn > 0:
        if _string_contains_byte(out, UInt8(ord("?"))):
            out += "&"
        else:
            out += "?"
        for i in range(qn):
            if i > 0:
                out += "&"
            out += url_percent_encode_query_component(StringSpan(query[i].key))
            out += "="
            out += url_percent_encode_query_component(
                StringSpan(query[i].value)
            )
    if len(anchor.as_bytes()) > 0:
        out += "#"
        out += url_percent_encode_fragment(anchor)


def url_append_elements_query_anchor(
    base_path: String,
    elements: List[String],
    query: List[QueryParam],
    anchor: StringSpan,
) -> String:
    """Append Pyramid `*elements` path segments, RFC 3986 `?k=v&...` query pairs, and `#anchor`.
    """
    var out = base_path.copy()
    var elem_count = len(elements)
    if elem_count > 0:
        for i in range(elem_count):
            if i == 0:
                if out.byte_length() == 0 or out.as_bytes()[
                    out.byte_length() - 1
                ] != UInt8(ord("/")):
                    out += "/"
            else:
                out += "/"
            out += url_percent_encode_path_segment(StringSpan(elements[i]))
    _append_query_and_anchor_to(out, query, anchor)
    return out^


def _find_key_value(
    keys: List[String],
    values: List[String],
    target: Span[mut=False, UInt8, _],
) -> Optional[String]:
    var tn = len(target)
    var n = len(keys)
    var vn = len(values)
    var count = n if n < vn else vn
    for i in range(count):
        var kb = keys[i].as_bytes()
        if len(kb) == tn:
            var same = True
            for j in range(tn):
                if kb[j] != target[j]:
                    same = False
                    break
            if same:
                return values[i].copy()
    return None


def url_build_pattern_path_infallible(
    pattern: StaticString,
    keys: List[String],
    values: List[String],
    elements: List[String],
    query: List[QueryParam],
    anchor: StringSpan,
) -> String:
    """Substitute `{name}`, `{name:regex}`, and `*rest` in a comptime-verified route `pattern`
    with RFC 3986 percent-encoding, followed by optional `elements`, `query`, and `anchor`.
    """
    var raw = pattern.as_bytes()
    var n = len(raw)
    var out = String(capacity_bytes=n)
    var i = 0
    while i < n:
        var b = raw[i]
        if b == UInt8(ord("{")):
            var name_start = i + 1
            var j = name_start
            var depth = 1
            var colon_idx = -1
            while j < n and depth > 0:
                var cb = raw[j]
                if cb == UInt8(ord("\\")) and j + 1 < n:
                    j += 2
                    continue
                if cb == UInt8(ord("{")):
                    depth += 1
                elif cb == UInt8(ord("}")):
                    depth -= 1
                    if depth == 0:
                        break
                elif cb == UInt8(ord(":")) and depth == 1 and colon_idx < 0:
                    colon_idx = j
                j += 1
            var name_end = colon_idx if colon_idx >= 0 else j
            var maybe_val = _find_key_value(
                keys, values, raw[name_start:name_end]
            )
            if case .some(ref val) = maybe_val:
                out += url_percent_encode_path_segment(StringSpan(val))
            i = j + 1 if j < n else n
            continue

        if b == UInt8(ord("*")):
            var name_start = i + 1
            var maybe_val = _find_key_value(keys, values, raw[name_start:n])
            if case .some(ref tail) = maybe_val:
                out += url_percent_encode_catch_all(StringSpan(tail))
            break

        var lit_start = i
        while i < n and raw[i] != UInt8(ord("{")) and raw[i] != UInt8(ord("*")):
            i += 1
        out += StringSpan(unsafe_from_utf8=raw[lit_start:i])

    return url_append_elements_query_anchor(out, elements, query, anchor)


def replace_leading_locale_segment(
    path: StringSpan, new_locale: StringSpan
) -> String:
    """Replace the leading path segment in `path` with `new_locale`, preserving `/rest...`, `?query`, and `#fragment`.

    Examples:
    - `replace_leading_locale_segment("/fr-CA/menu", "en-US")` -> `"/en-US/menu"`
    - `replace_leading_locale_segment("/fr-CA", "en-US")` -> `"/en-US"`
    - `replace_leading_locale_segment("/", "en-US")` -> `"/en-US"`
    - `replace_leading_locale_segment("/fr-CA/pickup?tab=1", "en-US")` -> `"/en-US/pickup?tab=1"`
    """
    var raw = path.as_bytes()
    var n = len(raw)
    var start = 0
    while start < n and raw[start] == UInt8(ord("/")):
        start += 1
    var seg_end = start
    while (
        seg_end < n
        and raw[seg_end] != UInt8(ord("/"))
        and raw[seg_end] != UInt8(ord("?"))
        and raw[seg_end] != UInt8(ord("#"))
    ):
        seg_end += 1
    var loc_bytes = new_locale.as_bytes()
    var rest_len = n - seg_end
    var out = String(capacity_bytes=1 + len(loc_bytes) + rest_len)
    out += "/"
    if len(loc_bytes) > 0:
        out += new_locale
    if rest_len > 0:
        out += StringSpan(unsafe_from_utf8=raw[seg_end:n])
    return out^


def _split_vroot_path_str(raw_path: String) -> List[String]:
    var raw = raw_path.as_bytes()
    var n = len(raw)
    var out = List[String]()
    var pos = 0
    while pos < n:
        while pos < n and raw[pos] == UInt8(ord("/")):
            pos += 1
        if pos >= n:
            break
        var start = pos
        while pos < n and raw[pos] != UInt8(ord("/")):
            pos += 1
        out.append(String(StringSpan(unsafe_from_utf8=raw[start:pos])))
    return out^


def _is_segment_prefix(prefix: List[String], full: List[String]) -> Bool:
    var pn = len(prefix)
    if pn > len(full):
        return False
    for i in range(pn):
        if prefix[i] != full[i]:
            return False
    return True


def _normalize_resource_route_prefix(route_prefix: StringSpan) -> String:
    var raw = route_prefix.as_bytes()
    var n = len(raw)
    var start = 0
    var end = n
    while start < end and raw[start] == UInt8(ord("/")):
        start += 1
    while end > start and raw[end - 1] == UInt8(ord("/")):
        end -= 1
    if start >= end:
        return String("")
    var out = String(capacity_bytes=(end - start) + 1)
    out += "/"
    out += StringSpan(unsafe_from_utf8=raw[start:end])
    return out^


def url_build_resource_path(
    traversed: List[String],
    virtual_root_path_str: String,
    elements: List[String],
    query: List[QueryParam],
    anchor: StringSpan,
    route_prefix: StringSpan,
) -> String:
    """Build a Pyramid resource path with exact VHM prefix stripping, trailing `/` for containers,
    `@@` view element preservation, query parameters, and anchor.
    """
    var vroot_segs = _split_vroot_path_str(virtual_root_path_str)
    var start_idx = 0
    if len(vroot_segs) > 0 and _is_segment_prefix(vroot_segs, traversed):
        start_idx = len(vroot_segs)

    var out = _normalize_resource_route_prefix(route_prefix)
    out += "/"
    var total = len(traversed)
    for i in range(start_idx, total):
        out += _url_quote_resource_segment(StringSpan(traversed[i]))
        out += "/"

    var elem_count = len(elements)
    for i in range(elem_count):
        if i > 0:
            out += "/"
        out += _url_quote_resource_segment(StringSpan(elements[i]))

    _append_query_and_anchor_to(out, query, anchor)
    return out^


# ---------------------------------------------------------------------------
# 7. Traversal-Safe Static Asset Path Helpers (Runtime & Comptime)
# ---------------------------------------------------------------------------


def url_is_external(text: StringSpan) -> Bool:
    """Return True if `text` begins with `https://`, `http://`, or protocol-relative `//`.
    """
    var raw = text.as_bytes()
    return (
        _bytes_starts_with_static(raw, StaticString("https://"))
        or _bytes_starts_with_static(raw, StaticString("http://"))
        or _bytes_starts_with_static(raw, StaticString("//"))
    )


def _is_encoded_dot(raw: Span[mut=False, UInt8, _], pos: Int) -> Bool:
    if pos + 2 >= len(raw):
        return False
    return (
        raw[pos] == UInt8(ord("%"))
        and raw[pos + 1] == UInt8(ord("2"))
        and (raw[pos + 2] == UInt8(ord("e")) or raw[pos + 2] == UInt8(ord("E")))
    )


def _is_traversal_segment(
    raw: Span[mut=False, UInt8, _], start: Int, end: Int
) -> Bool:
    var seg_len = end - start
    if seg_len == 2:
        return raw[start] == UInt8(ord(".")) and raw[start + 1] == UInt8(
            ord(".")
        )
    if seg_len == 4:
        return (
            raw[start] == UInt8(ord(".")) and _is_encoded_dot(raw, start + 1)
        ) or (_is_encoded_dot(raw, start) and raw[start + 3] == UInt8(ord(".")))
    if seg_len == 6:
        return _is_encoded_dot(raw, start) and _is_encoded_dot(raw, start + 3)
    return False


def _has_forbidden_static_bytes(
    raw: Span[mut=False, UInt8, _], end: Int
) -> Bool:
    for i in range(end):
        var b = raw[i]
        if (
            b == UInt8(0)
            or b == UInt8(10)
            or b == UInt8(13)
            or b == UInt8(ord("\\"))
        ):
            return True
        if b == UInt8(ord("%")) and i + 2 < end:
            var h1 = raw[i + 1]
            var h2 = raw[i + 2]
            if h1 == UInt8(ord("0")) and h2 == UInt8(ord("0")):
                return True
            if h1 == UInt8(ord("5")) and (
                h2 == UInt8(ord("c")) or h2 == UInt8(ord("C"))
            ):
                return True
    return False


def url_is_safe_static_subpath(subpath: StringSpan) -> Bool:
    """Return True iff `subpath` rejects `..` (`%2e%2e`, `.%2e`, `%2e.`), `\\` (`%5c`), NUL (`%00`), CR, and LF.
    """
    var raw = subpath.as_bytes()
    var n = len(raw)
    var path_end = n
    for i in range(n):
        var b = raw[i]
        if b == UInt8(0) or b == UInt8(10) or b == UInt8(13):
            return False
        if path_end == n and (b == UInt8(ord("?")) or b == UInt8(ord("#"))):
            path_end = i
    if _has_forbidden_static_bytes(raw, path_end):
        return False
    var seg_start = 0
    for i in range(path_end + 1):
        if i == path_end or raw[i] == UInt8(ord("/")):
            if _is_traversal_segment(raw, seg_start, i):
                return False
            seg_start = i + 1
    return True


def _normalize_static_prefix_pure(prefix: StringSpan) -> String:
    var raw = prefix.as_bytes()
    if url_is_external(prefix):
        return _trim_trailing_slashes_span(raw)
    var trimmed = _trim_trailing_slashes_span(raw)
    if trimmed.byte_length() == 0:
        return String("/")
    if trimmed.as_bytes()[0] == UInt8(ord("/")):
        return trimmed^
    return String("/") + trimmed


def _subpath_already_has_prefix(
    subpath: StringSpan, norm_prefix: String
) -> Bool:
    """Return True if `subpath` already begins with `norm_prefix + '/'` (or equals `norm_prefix`).
    """
    var sb = subpath.as_bytes()
    var pb = norm_prefix.as_bytes()
    var sn = len(sb)
    var pn = len(pb)
    if pn == 0:
        return False
    if pn == 1 and pb[0] == UInt8(ord("/")):
        return sn > 0 and sb[0] == UInt8(ord("/"))
    if sn < pn:
        return False
    for i in range(pn):
        if sb[i] != pb[i]:
            return False
    return sn == pn or sb[pn] == UInt8(ord("/"))


def _join_static_base_pure(prefix: StaticString, subpath: StringSpan) -> String:
    if url_is_external(subpath):
        return String(subpath)
    var norm_prefix = _normalize_static_prefix_pure(prefix)
    if _subpath_already_has_prefix(subpath, norm_prefix):
        return String(subpath)
    var clean_sub = _trim_leading_slashes_span(subpath.as_bytes())
    if clean_sub.byte_length() == 0:
        return norm_prefix^
    if norm_prefix == "/":
        return String("/") + clean_sub
    return norm_prefix + String("/") + clean_sub


def url_join_static_path[
    E: Movable & Deinitable = NoneType
](
    prefix: StaticString,
    subpath: StringSpan,
    query: List[QueryParam] = List[QueryParam](),
    anchor: StringSpan = StaticString(""),
) raises MerError[E] -> String:
    """Validate `subpath` against traversal/forbidden bytes, deduplicate Vite-prefixed URLs,
    join with normalized `prefix`, and append optional `query` and `anchor`.
    """
    if len(prefix.as_bytes()) == 0 or not url_is_safe_static_subpath(prefix):
        raise MerError[E].config(
            String("static view prefix must be non-empty and traversal-safe")
        )
    if not url_is_safe_static_subpath(subpath):
        raise MerError[E].http(
            HttpError.bad_request(
                String(
                    "static asset path traversal or forbidden character"
                    " rejected"
                )
            )
        )
    var out = _join_static_base_pure(prefix, subpath)
    _append_query_and_anchor_to(out, query, anchor)
    return out^


def url_join_static_path_comptime[
    Prefix: StaticString,
    Subpath: StaticString,
]() -> StaticString:
    """Compile-time-validated static path join returning a zero-allocation `StaticString`.

    Deduplicates Vite manifest URLs already starting with `Prefix + '/'` and rejects path
    traversal or forbidden control/backslash bytes at compile time.
    """
    comptime assert len(Prefix.as_bytes()) > 0 and url_is_safe_static_subpath(
        Prefix
    ), (
        "StaticViewError: static view prefix must be non-empty and"
        " traversal-safe"
    )
    comptime assert url_is_safe_static_subpath(Subpath), (
        "StaticViewError: static asset subpath contains path traversal or"
        " forbidden bytes"
    )
    comptime joined = _join_static_base_pure(Prefix, Subpath)
    comptime if joined.byte_length() == 0:
        return StaticString("")
    return get_static_string[joined]()
