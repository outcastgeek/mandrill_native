"""Compile-time-checked reverse URL generation (`route_path`, `route_url`, `route_path_ffi`,
`current_route_path`, `current_route_url`) for `@mpkgs/mer`.

- Enforces Proofs #10 & #11 at compile time via `assert_valid_route_url` (`comptime assert`
  over `verify_route_url_captures`): unregistered route names, missing required captures, and
  undeclared capture keys fail to compile.
- Delegates live reverse path encoding directly to Phase 0A `AsgiRouteTable.build_path`
  (`crates/effect_server::Route::path`) into consumer-owned `RegionAllocator` memory.
- Provides a 100% RFC 3986-identical pure fallback (`build_route_path_pure`) for zero-socket
  `DummyRequest` unit tests.
"""

from std.collections.string import StringSpan
from effect import HasMemory, RegionAllocation, RegionAllocator
from effect.core.capture import UnsafeAuditedCapture
from asgi import (
    ASGI_ROUTE_SEG_CAPTURE,
    ASGI_ROUTE_SEG_CATCH_ALL,
    ASGI_ROUTE_SEG_DEFAULT_CAPTURE,
    ASGI_ROUTE_SEG_LITERAL,
    ASGI_ROUTE_SEG_OPTIONAL_CAPTURE,
    ASGI_ROUTE_SEG_SEGMENT,
    AsgiError,
    AsgiRouteParam,
    AsgiRouteTable,
    CAsgiParamPair,
    read_scope_route_match,
)
from ..config import (
    EmptyPath,
    MerConfigSpec,
    PathList,
    PushPath,
    verify_route_url_captures,
)
from ..http import MerError, MerRequest
from .route_spec import MerCompiledRoute, validate_capture_value
from .url_dispatch import MerUrlDispatcher


# ---------------------------------------------------------------------------
# 1. Ergonomic Compile-Time Capture Key Lists & Parameter Pair (`MerUrlParam`)
# ---------------------------------------------------------------------------

comptime UrlCaptures0 = EmptyPath
comptime UrlCaptures1[K0: StaticString] = PushPath[EmptyPath, K0]
comptime UrlCaptures2[K0: StaticString, K1: StaticString] = PushPath[
    PushPath[EmptyPath, K0], K1
]
comptime UrlCaptures3[
    K0: StaticString, K1: StaticString, K2: StaticString
] = PushPath[PushPath[PushPath[EmptyPath, K0], K1], K2]
comptime UrlCaptures4[
    K0: StaticString, K1: StaticString, K2: StaticString, K3: StaticString
] = PushPath[PushPath[PushPath[PushPath[EmptyPath, K0], K1], K2], K3]

comptime _HEX_UPPER: StaticString = StaticString("0123456789ABCDEF")


struct MerUrlParam(
    Copyable, Equatable, Movable, UnsafeAuditedCapture, Writable
):
    """Named `(name, value)` capture or query parameter for reverse URL generation.
    """

    var name: String
    var value: String

    @staticmethod
    def audit_capture():
        pass

    def __init__(out self, name: String, value: String):
        self.name = name.copy()
        self.value = value.copy()

    def __init__(out self, *, copy: Self):
        self.name = copy.name.copy()
        self.value = copy.value.copy()

    @staticmethod
    def from_static(name: StaticString, value: StaticString) -> Self:
        return Self(String(name), String(value))

    def to_c_param(ref self) -> CAsgiParamPair:
        """Build a borrowed `CAsgiParamPair` pointing into `self` for `AsgiRouteTable.build_path`.
        """
        return AsgiRouteParam.from_spans(
            self.name.as_bytes(), self.value.as_bytes()
        )

    def __eq__(self, other: Self) -> Bool:
        return self.name == other.name and self.value == other.value

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.name, "=", self.value)

    def write_repr_to(self, mut writer: Some[Writer]):
        writer.write(
            "MerUrlParam(name=", self.name, ", value=", self.value, ")"
        )


# ---------------------------------------------------------------------------
# 2. Compile-Time Reverse URL Invariant Gate (Proofs #10 & #11)
# ---------------------------------------------------------------------------


def assert_valid_route_url[
    Cfg: MerConfigSpec,
    RouteName: StaticString,
    ProvidedCaptures: PathList,
]():
    """Fail compilation if `RouteName` is unregistered, misses a required capture, or passes an unknown key.
    """
    comptime status = verify_route_url_captures[
        Cfg.ActionsType, RouteName, ProvidedCaptures
    ]()
    comptime assert (
        status != 1
    ), "ReverseUrlError: route_url references an unregistered route name"
    comptime assert status != 2, (
        "ReverseUrlError: route_url omits one or more required route capture"
        " parameters"
    )
    comptime assert status != 3, (
        "ReverseUrlError: route_url supplied a capture parameter not declared"
        " by the route"
    )


# ---------------------------------------------------------------------------
# 3. RFC 3986 Percent-Encoding (100% Parity with `crates/effect_server/src/route.rs`)
# ---------------------------------------------------------------------------


def _append_percent_byte(mut out: String, b: UInt8):
    var hex = _HEX_UPPER.as_bytes()
    var hi = Int(b >> UInt8(4))
    var lo = Int(b & UInt8(0x0F))
    out += "%"
    out += StringSpan(unsafe_from_utf8=hex[hi : hi + 1])
    out += StringSpan(unsafe_from_utf8=hex[lo : lo + 1])


def _needs_path_segment_encode(b: UInt8) -> Bool:
    """Exact RFC 3986 `SEGMENT` AsciiSet from `crates/effect_server/src/route.rs`.
    """
    if b < UInt8(0x20) or b >= UInt8(0x7F):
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
    return (
        (b >= UInt8(ord("A")) and b <= UInt8(ord("Z")))
        or (b >= UInt8(ord("a")) and b <= UInt8(ord("z")))
        or (b >= UInt8(ord("0")) and b <= UInt8(ord("9")))
        or b == UInt8(ord("-"))
        or b == UInt8(ord("."))
        or b == UInt8(ord("_"))
        or b == UInt8(ord("~"))
    )


def _is_safe_fragment_byte(b: UInt8) -> Bool:
    return (
        _is_rfc3986_unreserved(b)
        or b == UInt8(ord("!"))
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
        or b == UInt8(ord(":"))
        or b == UInt8(ord("@"))
        or b == UInt8(ord("/"))
        or b == UInt8(ord("?"))
    )


def percent_encode_path_segment(value: String) -> String:
    """RFC 3986 percent-encode one path capture value identically to `effect_server::Route::path`.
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


def percent_encode_catch_all(tail: String) -> String:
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
            var part = String(StringSpan(unsafe_from_utf8=raw[seg_start:i]))
            out += percent_encode_path_segment(part)
            seg_start = i + 1
    return out^


def percent_encode_query_component(value: String) -> String:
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


def percent_encode_fragment(anchor: String) -> String:
    """RFC 3986 percent-encoding for URL fragment identifiers (strips optional leading `#`).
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


def append_query_and_anchor(
    base_path: String, query: List[MerUrlParam], anchor: String
) -> String:
    """Append RFC 3986 percent-encoded `?k=v&...` query parameters and optional `#anchor`.
    """
    var out = base_path.copy()
    var qn = len(query)
    if qn > 0:
        out += "?"
        for i in range(qn):
            if i > 0:
                out += "&"
            out += percent_encode_query_component(query[i].name)
            out += "="
            out += percent_encode_query_component(query[i].value)
    if anchor.byte_length() > 0:
        out += "#"
        out += percent_encode_fragment(anchor)
    return out^


# ---------------------------------------------------------------------------
# 4. Pure Fallback Reverse Path Builder (`build_route_path_pure`)
# ---------------------------------------------------------------------------


def _trim_trailing_slashes(s: String) -> String:
    var raw = s.as_bytes()
    var end = len(raw)
    while end > 0 and raw[end - 1] == UInt8(ord("/")):
        end -= 1
    if end == len(raw):
        return s.copy()
    return String(StringSpan(unsafe_from_utf8=raw[0:end]))


def _trim_leading_slashes(s: String) -> String:
    var raw = s.as_bytes()
    var n = len(raw)
    var start = 0
    while start < n and raw[start] == UInt8(ord("/")):
        start += 1
    if start == 0:
        return s.copy()
    return String(StringSpan(unsafe_from_utf8=raw[start:n]))


def _find_url_param(
    params: List[MerUrlParam], name: String
) -> Optional[String]:
    for i in range(len(params)):
        if params[i].name == name:
            return params[i].value.copy()
    return None


def build_route_path_pure[
    E: Movable & Deinitable = NoneType
](
    route: MerCompiledRoute,
    params: List[MerUrlParam] = List[MerUrlParam](),
    query: List[MerUrlParam] = List[MerUrlParam](),
    anchor: String = String(""),
) raises MerError[E] -> String:
    """Build a reverse URL path purely in Mojo with RFC 3986 encoding and scalar validation.
    """
    if len(route.segments) == 0:
        raise MerError[E].config(String("compiled route has no segments"))

    var out = String("")
    for i in range(len(route.segments)):
        ref seg = route.segments[i]
        if seg.kind == ASGI_ROUTE_SEG_LITERAL:
            out = seg.text.copy()
        elif seg.kind == ASGI_ROUTE_SEG_SEGMENT:
            out = (
                _trim_trailing_slashes(out)
                + String("/")
                + _trim_leading_slashes(seg.text)
            )
        elif seg.kind == ASGI_ROUTE_SEG_CAPTURE:
            var found = _find_url_param(params, seg.text)
            guard case .some(var val) = found^ else:
                raise MerError[E].config(
                    String("missing required route capture parameter: ")
                    + seg.text
                )
            if not validate_capture_value(seg, val):
                raise MerError[E].config(
                    String("route capture value failed codec validation: ")
                    + seg.text
                )
            out = (
                _trim_trailing_slashes(out)
                + String("/")
                + percent_encode_path_segment(val)
            )
        elif seg.kind == ASGI_ROUTE_SEG_OPTIONAL_CAPTURE:
            var found = _find_url_param(params, seg.text)
            if case .some(var val) = found^:
                if not validate_capture_value(seg, val):
                    raise MerError[E].config(
                        String(
                            "optional route capture value failed codec"
                            " validation: "
                        )
                        + seg.text
                    )
                out = (
                    _trim_trailing_slashes(out)
                    + String("/")
                    + percent_encode_path_segment(val)
                )
        elif seg.kind == ASGI_ROUTE_SEG_DEFAULT_CAPTURE:
            var found = _find_url_param(params, seg.text)
            var val = seg.default_val.copy()
            if case .some(var supplied) = found^:
                val = supplied^
            if not validate_capture_value(seg, val):
                raise MerError[E].config(
                    String(
                        "default route capture value failed codec validation: "
                    )
                    + seg.text
                )
            out = (
                _trim_trailing_slashes(out)
                + String("/")
                + percent_encode_path_segment(val)
            )
        elif seg.kind == ASGI_ROUTE_SEG_CATCH_ALL:
            var found = _find_url_param(params, seg.text)
            guard case .some(var tail) = found^ else:
                raise MerError[E].config(
                    String("missing required catch-all route parameter: ")
                    + seg.text
                )
            out = (
                _trim_trailing_slashes(out)
                + String("/")
                + percent_encode_catch_all(tail)
            )
        else:
            raise MerError[E].config(String("unknown route segment kind"))

    return append_query_and_anchor(out, query, anchor)


# ---------------------------------------------------------------------------
# 5. Phase 0A FFI Reverse Path Generation (`route_path_ffi`)
# ---------------------------------------------------------------------------


def route_path_ffi[
    Cfg: MerConfigSpec,
    RouteName: StaticString,
    ProvidedCaptures: PathList,
](
    table: AsgiRouteTable,
    route_id: UInt32,
    params: Span[CAsgiParamPair, _],
    alloc: RegionAllocator,
) raises AsgiError -> RegionAllocation:
    """Compile-time-checked reverse path via Phase 0A `AsgiRouteTable.build_path` (`Route::path`).
    """
    assert_valid_route_url[Cfg, RouteName, ProvidedCaptures]()
    return table.build_path(route_id, params, alloc)


def route_path_ffi[
    Cfg: MerConfigSpec,
    RouteName: StaticString,
    ProvidedCaptures: PathList,
](
    table: AsgiRouteTable,
    route_id: UInt32,
    params: List[CAsgiParamPair],
    alloc: RegionAllocator,
) raises AsgiError -> RegionAllocation:
    """List-of-`CAsgiParamPair` overload of compile-time-checked `route_path_ffi`.
    """
    assert_valid_route_url[Cfg, RouteName, ProvidedCaptures]()
    return table.build_path(route_id, Span(params), alloc)


def route_path_ffi[
    Cfg: MerConfigSpec,
    RouteName: StaticString,
    ProvidedCaptures: PathList,
](
    table: AsgiRouteTable,
    route_id: UInt32,
    params: List[MerUrlParam],
    alloc: RegionAllocator,
) raises AsgiError -> RegionAllocation:
    """`List[MerUrlParam]` overload of compile-time-checked `route_path_ffi`."""
    assert_valid_route_url[Cfg, RouteName, ProvidedCaptures]()
    var c_params = List[CAsgiParamPair](capacity=len(params))
    for i in range(len(params)):
        c_params.append(params[i].to_c_param())
    var out = table.build_path(route_id, Span(c_params), alloc)
    _ = c_params^
    return out^


# ---------------------------------------------------------------------------
# 6. High-Level `route_path`, `route_url`, `current_route_path`, `current_route_url`
# ---------------------------------------------------------------------------


def application_url[R: HasMemory & Deinitable](req: MerRequest[R]) -> String:
    """Return `scheme://host[root_path]` (normalized without trailing slash) for `req`.
    """
    var scheme = req.scheme()
    var host = req.host()
    var base = scheme + String("://") + host
    if case .some(sc) = req.scope():
        var rp = sc.root_path_string()
        if rp.byte_length() > 0:
            var trimmed = _trim_trailing_slashes(rp)
            if trimmed.byte_length() > 0:
                if trimmed.as_bytes()[0] != UInt8(ord("/")):
                    base += "/"
                base += trimmed
    return base^


def _build_path_for_route_preferring_table[
    E: Movable & Deinitable
](
    dispatcher: MerUrlDispatcher,
    route: MerCompiledRoute,
    params: List[MerUrlParam],
    query: List[MerUrlParam],
    anchor: String,
    alloc: RegionAllocator,
) raises MerError[E] -> String:
    """Use mounted Phase 0A `AsgiRouteTable.build_path` into `alloc` when available; else pure fallback.
    """
    if dispatcher.has_asgi_table() and route.route_id >= 0:
        var c_params = List[CAsgiParamPair](capacity=len(params))
        for i in range(len(params)):
            c_params.append(params[i].to_c_param())
        var built_opt: Optional[RegionAllocation]
        try:
            built_opt = dispatcher.build_path_via_table(
                UInt32(route.route_id), Span(c_params), alloc
            )
        except asgi_err:
            _ = c_params^
            raise MerError[E].from_asgi(asgi_err)
        _ = c_params^
        if case .some(ref path_alloc) = built_opt:
            var base_path = String("") if len(path_alloc) == 0 else String(
                StringSpan(unsafe_from_utf8=path_alloc.as_span())
            )
            return append_query_and_anchor(base_path, query, anchor)
    return build_route_path_pure[E](route, params, query, anchor)


def route_path[
    Cfg: MerConfigSpec,
    RouteName: StaticString,
    ProvidedCaptures: PathList = EmptyPath,
    E: Movable & Deinitable = NoneType,
](
    dispatcher: MerUrlDispatcher,
    params: List[MerUrlParam] = List[MerUrlParam](),
    query: List[MerUrlParam] = List[MerUrlParam](),
    anchor: String = String(""),
) raises MerError[E] -> String:
    """Compile-time-checked reverse URL path generation against `dispatcher`."""
    assert_valid_route_url[Cfg, RouteName, ProvidedCaptures]()
    var route_opt = dispatcher.route_by_name_static(RouteName)
    guard case .some(var route) = route_opt^ else:
        raise MerError[E].not_found(
            String("route not found in dispatcher: ") + String(RouteName)
        )
    return build_route_path_pure[E](route, params, query, anchor)


def route_url[
    Cfg: MerConfigSpec,
    RouteName: StaticString,
    ProvidedCaptures: PathList,
    R: HasMemory & Deinitable,
    E: Movable & Deinitable = NoneType,
](
    req: MerRequest[R],
    dispatcher: MerUrlDispatcher,
    params: List[MerUrlParam] = List[MerUrlParam](),
    query: List[MerUrlParam] = List[MerUrlParam](),
    anchor: String = String(""),
) raises MerError[E] -> String:
    """Compile-time-checked absolute reverse URL generation (`scheme://host/path?query#anchor`).
    """
    assert_valid_route_url[Cfg, RouteName, ProvidedCaptures]()
    var route_opt = dispatcher.route_by_name_static(RouteName)
    guard case .some(var route) = route_opt^ else:
        raise MerError[E].not_found(
            String("route not found in dispatcher: ") + String(RouteName)
        )
    var path = _build_path_for_route_preferring_table[E](
        dispatcher, route, params, query, anchor, req.payload_allocator()
    )
    return application_url(req) + path


def _resolve_current_route[
    R: HasMemory & Deinitable, E: Movable & Deinitable
](req: MerRequest[R], dispatcher: MerUrlDispatcher) raises MerError[
    E
] -> MerCompiledRoute:
    var rname = req.matched_route_name()
    if rname.byte_length() > 0:
        var by_name = dispatcher.route_by_name(rname)
        if case .some(var route) = by_name^:
            return route^
    if case .some(rid) = req.matched_route_id():
        var by_id = dispatcher.route_by_id(Int(rid))
        if case .some(var route) = by_id^:
            return route^
    raise MerError[E].not_found(
        String("current request has no matched route in dispatcher")
    )


def _upsert_url_param(
    mut merged: List[MerUrlParam], name: String, value: String
):
    for j in range(len(merged)):
        if merged[j].name == name:
            merged[j].value = value.copy()
            return
    merged.append(MerUrlParam(name, value))


def _merge_current_matchdict[
    R: HasMemory & Deinitable
](req: MerRequest[R], overrides: List[MerUrlParam]) -> List[MerUrlParam]:
    var merged = List[MerUrlParam](
        capacity=len(req._matchdict) + len(overrides)
    )
    if req.is_live():
        if case .some(sc) = req.scope():
            if case .some(rm) = read_scope_route_match(sc):
                for i in range(rm.capture_count):
                    if case .some(cap_view) = rm.capture_at(i):
                        _upsert_url_param(
                            merged,
                            cap_view.name_string(),
                            cap_view.value_string(),
                        )
    for i in range(len(req._matchdict)):
        ref entry = req._matchdict[i]
        _upsert_url_param(merged, entry.key, entry.value)
    for i in range(len(overrides)):
        ref ov = overrides[i]
        _upsert_url_param(merged, ov.name, ov.value)
    return merged^


def current_route_path[
    R: HasMemory & Deinitable, E: Movable & Deinitable = NoneType
](
    req: MerRequest[R],
    dispatcher: MerUrlDispatcher,
    overrides: List[MerUrlParam] = List[MerUrlParam](),
    query: List[MerUrlParam] = List[MerUrlParam](),
    anchor: String = String(""),
) raises MerError[E] -> String:
    """Generate a reverse path for `req`'s matched route, merging `req` matchdict with `overrides`.
    """
    var route = _resolve_current_route[R, E](req, dispatcher)
    var merged = _merge_current_matchdict(req, overrides)
    return _build_path_for_route_preferring_table[E](
        dispatcher, route, merged, query, anchor, req.payload_allocator()
    )


def current_route_url[
    R: HasMemory & Deinitable, E: Movable & Deinitable = NoneType
](
    req: MerRequest[R],
    dispatcher: MerUrlDispatcher,
    overrides: List[MerUrlParam] = List[MerUrlParam](),
    query: List[MerUrlParam] = List[MerUrlParam](),
    anchor: String = String(""),
) raises MerError[E] -> String:
    """Generate an absolute reverse URL for `req`'s matched route with optional capture overrides.
    """
    var path = current_route_path[R, E](
        req, dispatcher, overrides, query, anchor
    )
    return application_url(req) + path
