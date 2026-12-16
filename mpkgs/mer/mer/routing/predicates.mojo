"""Built-in and composable Pyramid route predicates for `@mpkgs/mer`.

Provides the `RoutePredicate` trait plus standard Pyramid route predicates:
- `AlwaysTrueRoutePredicate`
- `RequestMethodRoutePredicate`
- `HeaderRoutePredicate`
- `AcceptRoutePredicate` (delegating 100% of RFC 9110 negotiation to `asgi.negotiation`)
- `PathInfoPrefixPredicate`
- `QueryParamRoutePredicate` (delegating 100% of query decoding to `MerFormParams` / `asgi.input`)
- `XhrRoutePredicate`
- `CustomHeaderExistsPredicate`
- `NotRoutePredicate[P]` & `AndRoutePredicate[A, B]` combinators
"""

from std.collections import Array
from std.collections.string import StringSpan
from std.sys import align_of, size_of
from effect import HasMemory, RegionAllocation
from effect.core.capture import UnsafeAuditedCapture
from asgi import (
    CAsgiHeaderPair,
    CAsgiMediaOffer,
    CAsgiSlice,
    negotiate_accept,
    negotiate_accept_headers,
)
from effect_server_web import ascii_lower_eq_spans, ascii_lower_utf8
from ..http import MerFormParams, MerRequest
from .route_spec import (
    MerRouteMatchResult,
    effective_route_method_mask,
    format_allow_header,
    method_to_bit,
)


# ---------------------------------------------------------------------------
# Internal Span & Request-Header Inspection Helpers
# ---------------------------------------------------------------------------


def _bytes_eq(
    a: Span[mut=False, UInt8, _], b: Span[mut=False, UInt8, _]
) -> Bool:
    var n = len(b)
    if len(a) != n:
        return False
    for i in range(n):
        if a[i] != b[i]:
            return False
    return True


def _bytes_starts_with(
    text: Span[mut=False, UInt8, _], prefix: Span[mut=False, UInt8, _]
) -> Bool:
    var pn = len(prefix)
    if len(text) < pn:
        return False
    for i in range(pn):
        if text[i] != prefix[i]:
            return False
    return True


def _request_header_matches[
    R: HasMemory & Deinitable
](
    req: MerRequest[R],
    name: String,
    expected_value: String,
    check_value: Bool,
) -> Bool:
    """Case-insensitive ASCII header lookup across all occurrences on live or dummy requests.
    """
    var target_name = name.as_bytes()
    var target_val = expected_value.as_bytes()
    if case .some(sc) = req.scope():
        var count = sc.header_count()
        for i in range(count):
            if case .some(hdr) = sc.header_at(i):
                if ascii_lower_eq_spans(hdr.name_bytes(), target_name):
                    if not check_value:
                        return True
                    if _bytes_eq(hdr.value_bytes(), target_val):
                        return True
        return False

    var dummy_count = len(req._dummy_headers)
    for i in range(dummy_count):
        ref h = req._dummy_headers[i]
        if h.name_equals_str(name):
            if not check_value:
                return True
            if _bytes_eq(h.value.as_bytes(), target_val):
                return True
    return False


# ---------------------------------------------------------------------------
# 1. RoutePredicate Trait
# ---------------------------------------------------------------------------


trait RoutePredicate(Copyable, Movable):
    """Pyramid-style route predicate evaluated against `(req, info)` with deterministic `phash_key`.
    """

    def matches[
        R: HasMemory & Deinitable
    ](self, req: MerRequest[R], info: MerRouteMatchResult) -> Bool:
        ...

    def phash_key(self) -> String:
        ...


# ---------------------------------------------------------------------------
# 2. Built-in Pyramid Route Predicates
# ---------------------------------------------------------------------------


struct AlwaysTrueRoutePredicate(
    Copyable, ImplicitlyCopyable, Movable, RoutePredicate, UnsafeAuditedCapture
):
    """Unconditional identity predicate (always matches)."""

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        pass

    def matches[
        R: HasMemory & Deinitable
    ](self, req: MerRequest[R], info: MerRouteMatchResult) -> Bool:
        return True

    def phash_key(self) -> String:
        return String("always_true")


struct RequestMethodRoutePredicate(
    Copyable, ImplicitlyCopyable, Movable, RoutePredicate, UnsafeAuditedCapture
):
    """Matches requests whose HTTP method bit is enabled in `mask` (with optional `HEAD`->`GET`).
    """

    var mask: UInt32
    var allow_head_for_get: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, mask: UInt32, allow_head_for_get: Bool = True):
        self.mask = mask
        self.allow_head_for_get = allow_head_for_get

    def matches[
        R: HasMemory & Deinitable
    ](self, req: MerRequest[R], info: MerRouteMatchResult) -> Bool:
        var req_bit = method_to_bit(req.method())
        if req_bit == UInt32(0):
            return False
        var eff = effective_route_method_mask(
            self.mask
        ) if self.allow_head_for_get else self.mask
        return (eff & req_bit) != UInt32(0)

    def phash_key(self) -> String:
        return String("request_method:") + format_allow_header(self.mask)


struct HeaderRoutePredicate(
    Copyable, Movable, RoutePredicate, UnsafeAuditedCapture
):
    """Matches when request header `name` exists (and equals `expected_value` when non-empty).
    """

    var name: String
    var expected_value: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, name: String, expected_value: String = String("")):
        self.name = name.copy()
        self.expected_value = expected_value.copy()

    def __init__(out self, *, copy: Self):
        self.name = copy.name.copy()
        self.expected_value = copy.expected_value.copy()

    def matches[
        R: HasMemory & Deinitable
    ](self, req: MerRequest[R], info: MerRouteMatchResult) -> Bool:
        return _request_header_matches(
            req,
            self.name,
            self.expected_value,
            self.expected_value.byte_length() > 0,
        )

    def phash_key(self) -> String:
        return (
            String("header:")
            + ascii_lower_utf8(StringSpan(self.name))
            + String("=")
            + self.expected_value
        )


struct AcceptRoutePredicate(
    Copyable, Movable, RoutePredicate, UnsafeAuditedCapture
):
    """Matches RFC 9110 `Accept` (and optional `Accept-Language`) via `asgi.negotiation`.
    """

    var media_type: String
    var language: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, media_type: String, language: String = String("")):
        self.media_type = media_type.copy()
        self.language = language.copy()

    def __init__(out self, *, copy: Self):
        self.media_type = copy.media_type.copy()
        self.language = copy.language.copy()

    def matches[
        R: HasMemory & Deinitable
    ](self, req: MerRequest[R], info: MerRouteMatchResult) -> Bool:
        if self.media_type.byte_length() == 0:
            return False
        var offer = CAsgiMediaOffer(
            CAsgiSlice.from_span(self.media_type.as_bytes()),
            CAsgiSlice.from_span(self.language.as_bytes()),
        )
        var offers = Array[CAsgiMediaOffer, 1](fill=offer)

        if case .some(sc) = req.scope():
            try:
                var selected = negotiate_accept(sc, Span(offers))
                _ = self.media_type.byte_length()
                _ = self.language.byte_length()
                return Bool(selected)
            except:
                return False

        # Dummy-request path: collect all `accept` / `accept-language` headers inside consumer `R` memory.
        var matching_count = 0
        for i in range(len(req._dummy_headers)):
            ref h = req._dummy_headers[i]
            if h.name_equals("accept") or h.name_equals("accept-language"):
                matching_count += 1

        if matching_count == 0:
            var empty_hdrs = Array[CAsgiHeaderPair, 1](
                fill=CAsgiHeaderPair.empty()
            )
            try:
                var selected = negotiate_accept_headers(
                    Span(empty_hdrs)[0:0], Span(offers)
                )
                _ = self.media_type.byte_length()
                _ = self.language.byte_length()
                return Bool(selected)
            except:
                return False

        comptime PAIR_SIZE = size_of[CAsgiHeaderPair]()
        comptime PAIR_ALIGN = align_of[CAsgiHeaderPair]()
        if matching_count > Int.max // PAIR_SIZE:
            return False
        var pairs_alloc: RegionAllocation
        try:
            pairs_alloc = req.payload_allocator().allocate_bytes(
                matching_count * PAIR_SIZE, PAIR_ALIGN
            )
        except:
            return False

        var mut_ptr = (
            pairs_alloc.mutable_span()
            .unsafe_ptr()
            .unsafe_bitcast[CAsgiHeaderPair]()
        )
        var idx = 0
        for i in range(len(req._dummy_headers)):
            ref h = req._dummy_headers[i]
            if h.name_equals("accept") or h.name_equals("accept-language"):
                mut_ptr.unsafe_offset(idx).unsafe_write(
                    CAsgiHeaderPair(
                        CAsgiSlice.from_span(h.name.as_bytes()),
                        CAsgiSlice.from_span(h.value.as_bytes()),
                    )
                )
                idx += 1

        var ro_ptr = (
            pairs_alloc.as_span().unsafe_ptr().unsafe_bitcast[CAsgiHeaderPair]()
        )
        var pairs_span = Span(unsafe_ptr=ro_ptr, length=matching_count)
        var ok: Bool
        try:
            var selected = negotiate_accept_headers(pairs_span, Span(offers))
            ok = Bool(selected)
        except:
            ok = False
        _ = pairs_alloc^
        _ = self.media_type.byte_length()
        _ = self.language.byte_length()
        return ok

    def phash_key(self) -> String:
        if self.language.byte_length() > 0:
            return (
                String("accept:")
                + self.media_type
                + String(";lang=")
                + self.language
            )
        return String("accept:") + self.media_type


struct PathInfoPrefixPredicate(
    Copyable, Movable, RoutePredicate, UnsafeAuditedCapture
):
    """Matches requests whose decoded path begins with `prefix`."""

    var prefix: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, prefix: String):
        self.prefix = prefix.copy()

    def __init__(out self, *, copy: Self):
        self.prefix = copy.prefix.copy()

    def matches[
        R: HasMemory & Deinitable
    ](self, req: MerRequest[R], info: MerRouteMatchResult) -> Bool:
        var path = req.path()
        return _bytes_starts_with(path.as_bytes(), self.prefix.as_bytes())

    def phash_key(self) -> String:
        return String("path_info_prefix:") + self.prefix


struct QueryParamRoutePredicate(
    Copyable, Movable, RoutePredicate, UnsafeAuditedCapture
):
    """Matches when URL query parameter `key` exists (and equals `expected_value` when non-empty).

    Delegates URL-encoded query decoding directly to `MerFormParams` (`asgi.input`) inside
    consumer-owned `R` memory (`req.payload_allocator()`).
    """

    var key: String
    var expected_value: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, key: String, expected_value: String = String("")):
        self.key = key.copy()
        self.expected_value = expected_value.copy()

    def __init__(out self, *, copy: Self):
        self.key = copy.key.copy()
        self.expected_value = copy.expected_value.copy()

    def matches[
        R: HasMemory & Deinitable
    ](self, req: MerRequest[R], info: MerRouteMatchResult) -> Bool:
        var qs = req.query_string()
        if qs.byte_length() == 0:
            return False
        var params: MerFormParams
        try:
            params = MerFormParams.decode_url_encoded(
                qs.as_bytes(), req.payload_allocator()
            )
        except:
            return False
        var key_bytes = self.key.as_bytes()
        var val_bytes = self.expected_value.as_bytes()
        var check_val = len(val_bytes) > 0
        for i in range(params.pair_count()):
            if case .some(pair) = params.pair_at(i):
                if _bytes_eq(pair.key_bytes(), key_bytes):
                    if not check_val:
                        return True
                    if _bytes_eq(pair.value_bytes(), val_bytes):
                        return True
        return False

    def phash_key(self) -> String:
        return (
            String("query_param:")
            + self.key
            + String("=")
            + self.expected_value
        )


struct XhrRoutePredicate(
    Copyable, ImplicitlyCopyable, Movable, RoutePredicate, UnsafeAuditedCapture
):
    """Matches XMLHttpRequest (`X-Requested-With: XMLHttpRequest`) when `expected=True`.
    """

    var expected: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, expected: Bool = True):
        self.expected = expected

    def matches[
        R: HasMemory & Deinitable
    ](self, req: MerRequest[R], info: MerRouteMatchResult) -> Bool:
        var is_xhr = False
        if case .some(val) = req.header("x-requested-with"):
            is_xhr = val == "XMLHttpRequest"
        return is_xhr == self.expected

    def phash_key(self) -> String:
        if self.expected:
            return String("xhr:true")
        return String("xhr:false")


struct CustomHeaderExistsPredicate(
    Copyable, Movable, RoutePredicate, UnsafeAuditedCapture
):
    """Matches when the named custom request header exists regardless of value.
    """

    var name: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, name: String):
        self.name = name.copy()

    def __init__(out self, *, copy: Self):
        self.name = copy.name.copy()

    def matches[
        R: HasMemory & Deinitable
    ](self, req: MerRequest[R], info: MerRouteMatchResult) -> Bool:
        return _request_header_matches(req, self.name, String(""), False)

    def phash_key(self) -> String:
        return String("header_exists:") + ascii_lower_utf8(
            StringSpan(self.name)
        )


# ---------------------------------------------------------------------------
# 3. Logical Predicate Combinators (`NotRoutePredicate`, `AndRoutePredicate`)
# ---------------------------------------------------------------------------


struct NotRoutePredicate[P: RoutePredicate & Deinitable](
    Copyable, Movable, RoutePredicate
):
    """Logical negation combinator (mirrors Pyramid `pyramid.predicates.not_`).
    """

    var inner: Self.P

    def __init__(out self, var inner: Self.P):
        self.inner = inner^

    def __init__(out self, *, copy: Self):
        self.inner = copy.inner.copy()

    def matches[
        R: HasMemory & Deinitable
    ](self, req: MerRequest[R], info: MerRouteMatchResult) -> Bool:
        return not self.inner.matches(req, info)

    def phash_key(self) -> String:
        return String("not(") + self.inner.phash_key() + String(")")


struct AndRoutePredicate[
    A: RoutePredicate & Deinitable, B: RoutePredicate & Deinitable
](Copyable, Movable, RoutePredicate):
    """Logical conjunction combinator requiring both `left` and `right` to match.
    """

    var left: Self.A
    var right: Self.B

    def __init__(out self, var left: Self.A, var right: Self.B):
        self.left = left^
        self.right = right^

    def __init__(out self, *, copy: Self):
        self.left = copy.left.copy()
        self.right = copy.right.copy()

    def matches[
        R: HasMemory & Deinitable
    ](self, req: MerRequest[R], info: MerRouteMatchResult) -> Bool:
        return self.left.matches(req, info) and self.right.matches(req, info)

    def phash_key(self) -> String:
        return (
            String("and(")
            + self.left.phash_key()
            + String(",")
            + self.right.phash_key()
            + String(")")
        )


def not_route_predicate[
    P: RoutePredicate & Deinitable
](var pred: P) -> NotRoutePredicate[P]:
    """Construct a negated `NotRoutePredicate[P]` (Pyramid `not_(...)` helper).
    """
    return NotRoutePredicate[P](pred^)


def and_route_predicate[
    A: RoutePredicate & Deinitable, B: RoutePredicate & Deinitable
](var left: A, var right: B) -> AndRoutePredicate[A, B]:
    """Construct a conjunctive `AndRoutePredicate[A, B]`."""
    return AndRoutePredicate[A, B](left^, right^)
