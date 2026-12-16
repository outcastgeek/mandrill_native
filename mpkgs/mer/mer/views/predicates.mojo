"""Pyramid view predicate weight ordering, `ViewPredicate` trait, and built-in view predicates
for `@mpkgs/mer` (`mer.views.predicates`).

Implements Pyramid `2.2.dev0`'s exact bitmask predicate specificity formula
(`pyramid/config/predicates.py` & `pyramid/registry.py`):
- `MAX_PREDICATE_ORDER = 1 << 30` (authoritative power-of-2 bit-width ceiling for 30 predicate slots).
- Each active predicate slot `n` (`0 <= n <= MAX_PREDICATE_BIT`) contributes `1 << (n + 1)` to `score`.
- `order = (MAX_PREDICATE_ORDER - score) // (pred_count + 1)` so views with more specific
  predicates (and higher-weighted predicates) sort strictly FIRST (lower `order`).

Zero hand-rolled RFC 9110 `Accept` / q-value parsing and zero hand-rolled URL-form parsing:
- `AcceptViewPredicate` and `negotiate_request_accept` delegate 100% directly to Phase 0A
  `asgi.negotiation.{MediaOffer, negotiate_accept, negotiate_accept_headers}`.
- `ParamViewPredicate` delegates 100% directly to `MerFormParams.decode_url_encoded` (`asgi.input`).
"""

from std.collections import Array
from std.collections.string import StringSpan
from std.sys import align_of, size_of
from effect import HasMemory, MemoryError, RegionAllocation
from effect.core.capture import UnsafeAuditedCapture
from asgi import (
    AsgiError,
    CAsgiHeaderPair,
    CAsgiMediaOffer,
    CAsgiSlice,
    MediaOffer,
    negotiate_accept,
    negotiate_accept_headers,
)
from effect_server_web import ascii_lower_eq_spans, ascii_lower_utf8
from ..http import MerFormParams, MerRequest
from ..routing import (
    effective_route_method_mask,
    format_allow_header,
    method_to_bit,
)
from ..traversal import inside


# ---------------------------------------------------------------------------
# 1. Authoritative Pyramid Predicate Bit-Positions & Ordering Formula
# ---------------------------------------------------------------------------

# Authoritative Pyramid ceiling from `pyramid/config/predicates.py` (`MAX_ORDER = 1 << 30`)
# and `pyramid/registry.py` (exact 30-bit power-of-2 slot ceiling so 0 predicates yields
# `MAX_PREDICATE_ORDER` and every active bit `b` contributes `1 << (b + 1)` < `MAX_PREDICATE_ORDER`).
comptime MAX_PREDICATE_ORDER: Int = 1 << 30

# Highest valid 0-indexed predicate slot bit so `1 << (bit + 1) == 1 << 29 < MAX_PREDICATE_ORDER`.
comptime MAX_PREDICATE_BIT: Int = 28

comptime PRED_BIT_NONE: Int = -1
comptime PRED_BIT_ROUTE: Int = 0
comptime PRED_BIT_METHOD: Int = 1
comptime PRED_BIT_ACCEPT: Int = 2
comptime PRED_BIT_CONTENT_TYPE: Int = 3
comptime PRED_BIT_HEADER: Int = 4
comptime PRED_BIT_PARAM: Int = 5
comptime PRED_BIT_XHR: Int = 6
comptime PRED_BIT_CONTAINMENT: Int = 7
comptime PRED_BIT_PHYSICAL_PATH: Int = 8
comptime PRED_BIT_CUSTOM_BASE: Int = 9


def predicate_bit_mask(bit: Int) -> UInt32:
    """Return the single-bit mask `1 << bit` for `0 <= bit <= MAX_PREDICATE_BIT`, or `0` otherwise.
    """
    if bit < 0 or bit > MAX_PREDICATE_BIT:
        return UInt32(0)
    return UInt32(1) << UInt32(bit)


def count_predicate_bits(bitmask: UInt32) -> Int:
    """Count the number of active predicate slots set in `bitmask` (`0..=MAX_PREDICATE_BIT`).
    """
    var masked = bitmask & UInt32((1 << (MAX_PREDICATE_BIT + 1)) - 1)
    var count = 0
    while masked != UInt32(0):
        masked = masked & (masked - UInt32(1))
        count += 1
    return count


def compute_predicate_score(bitmask: UInt32) -> Int:
    """Compute Pyramid's bitwise OR predicate weight score (`sum(1 << (b + 1))` for each set bit `b`).

    Mirrors `pyramid/config/predicates.py:169` (`weights.append(1 << n + 1)`), ensuring every
    single-predicate order `(MAX_PREDICATE_ORDER - score) // 2` is strictly distinct (no floor
    division ties between slot 0 and slot 1).
    """
    var valid_mask = bitmask & UInt32((1 << (MAX_PREDICATE_BIT + 1)) - 1)
    return Int(valid_mask) << 1


def compute_predicate_order(score: Int, pred_count: Int) -> Int:
    """Compute Pyramid's exact MultiView sort order `(MAX_PREDICATE_ORDER - score) // (pred_count + 1)`.

    Lower values sort FIRST: more predicates always beat fewer predicates, higher-weighted
    predicates break equal-count ties, and 0 predicates yields `MAX_PREDICATE_ORDER` (last).
    """
    var denom = pred_count + 1
    if denom <= 0:
        return MAX_PREDICATE_ORDER
    return (MAX_PREDICATE_ORDER - score) // denom


def compute_predicate_order_from_mask(bitmask: UInt32) -> Int:
    """Compute Pyramid's MultiView sort order directly from an active predicate bitmask.
    """
    var score = compute_predicate_score(bitmask)
    var pred_count = count_predicate_bits(bitmask)
    return compute_predicate_order(score, pred_count)


# ---------------------------------------------------------------------------
# 2. Internal Byte/Path/Header & Shared RFC 9110 `Accept` Negotiation Helpers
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


def _trim_ascii_ws(raw: Span[mut=False, UInt8, _]) -> Tuple[Int, Int]:
    var start = 0
    var end = len(raw)
    while start < end and (raw[start] == UInt8(32) or raw[start] == UInt8(9)):
        start += 1
    while end > start and (
        raw[end - 1] == UInt8(32) or raw[end - 1] == UInt8(9)
    ):
        end -= 1
    return (start, end)


def _media_essence_bounds(raw: Span[mut=False, UInt8, _]) -> Tuple[Int, Int]:
    var semi = len(raw)
    for i in range(len(raw)):
        if raw[i] == UInt8(ord(";")):
            semi = i
            break
    return _trim_ascii_ws(raw[0:semi])


def _split_nonempty_slash_segments(path: String) -> List[String]:
    var raw = path.as_bytes()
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


def _format_normalized_path(segments: List[String]) -> String:
    var n = len(segments)
    if n == 0:
        return String("/")
    var out = String("")
    for i in range(n):
        out += "/"
        out += segments[i]
    return out^


def _request_header_matches[
    R: HasMemory & Deinitable
](
    req: MerRequest[R],
    name: String,
    expected_value: String,
    check_value: Bool,
) -> Bool:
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


def negotiate_request_accept[
    R: HasMemory & Deinitable
](
    req: MerRequest[R], offers: Span[CAsgiMediaOffer, _]
) raises AsgiError -> Optional[Int]:
    """Run authoritative RFC 9110 `Accept` / `Accept-Language` negotiation over `offers`
    delegating 100% directly to Phase 0A `asgi.negotiation.{negotiate_accept, negotiate_accept_headers}`.

    Stages dummy header pairs strictly inside consumer `req.payload_allocator()` (zero heap
    escapes, zero leaks). Returns `None` when no offer is acceptable (`406 Not Acceptable`).
    """
    if len(offers) == 0:
        raise AsgiError.invalid()

    if case .some(sc) = req.scope():
        return negotiate_accept(sc, offers)

    var matching_count = 0
    for i in range(len(req._dummy_headers)):
        ref h = req._dummy_headers[i]
        if h.name_equals("accept") or h.name_equals("accept-language"):
            matching_count += 1

    if matching_count == 0:
        var empty_hdrs = Array[CAsgiHeaderPair, 1](fill=CAsgiHeaderPair.empty())
        return negotiate_accept_headers(Span(empty_hdrs)[0:0], offers)

    comptime PAIR_SIZE = size_of[CAsgiHeaderPair]()
    comptime PAIR_ALIGN = align_of[CAsgiHeaderPair]()
    if matching_count > Int.max // PAIR_SIZE:
        raise AsgiError.from_memory(MemoryError(MemoryError.ArithmeticOverflow))
    var pairs_alloc: RegionAllocation
    try:
        pairs_alloc = req.payload_allocator().allocate_bytes(
            matching_count * PAIR_SIZE, PAIR_ALIGN
        )
    except mem_err:
        raise AsgiError.from_memory(mem_err)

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
    var selected = negotiate_accept_headers(pairs_span, offers)
    _ = pairs_alloc^
    _ = len(req._dummy_headers)
    return selected


# ---------------------------------------------------------------------------
# 3. `ViewPredicate` Trait
# ---------------------------------------------------------------------------


trait ViewPredicate(Copyable, Movable):
    """Pyramid-style view predicate with deterministic `phash_key` and specificity `weight_bit`.
    """

    def matches[R: HasMemory & Deinitable](self, req: MerRequest[R]) -> Bool:
        ...

    def phash_key(self) -> String:
        ...

    def weight_bit(self) -> Int:
        ...


# ---------------------------------------------------------------------------
# 4. Built-In Pyramid View Predicates
# ---------------------------------------------------------------------------


struct AlwaysTrueViewPredicate(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture, ViewPredicate
):
    """Unconditional identity view predicate (always matches, weight bit `PRED_BIT_NONE`).
    """

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        pass

    def matches[R: HasMemory & Deinitable](self, req: MerRequest[R]) -> Bool:
        return True

    def phash_key(self) -> String:
        return String("always_true")

    def weight_bit(self) -> Int:
        return PRED_BIT_NONE


struct RequestMethodViewPredicate(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture, ViewPredicate
):
    """Matches requests whose HTTP method is allowed by `mask` (with Pyramid `GET` -> `HEAD`).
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

    def matches[R: HasMemory & Deinitable](self, req: MerRequest[R]) -> Bool:
        var req_bit = method_to_bit(req.method())
        if req_bit == UInt32(0):
            return False
        var eff = effective_route_method_mask(
            self.mask
        ) if self.allow_head_for_get else self.mask
        return (eff & req_bit) != UInt32(0)

    def phash_key(self) -> String:
        return String("request_method:") + format_allow_header(self.mask)

    def weight_bit(self) -> Int:
        return PRED_BIT_METHOD


struct AcceptViewPredicate(
    Copyable, Movable, UnsafeAuditedCapture, ViewPredicate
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

    def matches[R: HasMemory & Deinitable](self, req: MerRequest[R]) -> Bool:
        if self.media_type.byte_length() == 0:
            return False
        var offer = MediaOffer.from_spans(
            self.media_type.as_bytes(), self.language.as_bytes()
        )
        var offers = Array[CAsgiMediaOffer, 1](fill=offer)
        var ok: Bool
        try:
            var selected = negotiate_request_accept(req, Span(offers))
            ok = Bool(selected)
        except:
            ok = False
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

    def weight_bit(self) -> Int:
        return PRED_BIT_ACCEPT


struct ContentTypeViewPredicate(
    Copyable, Movable, UnsafeAuditedCapture, ViewPredicate
):
    """Matches `Content-Type` header media-type essence (case-insensitive, stripping parameters
    unless `expected` itself specifies parameters).
    """

    var media_type: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, media_type: String):
        self.media_type = media_type.copy()

    def __init__(out self, *, copy: Self):
        self.media_type = copy.media_type.copy()

    def matches[R: HasMemory & Deinitable](self, req: MerRequest[R]) -> Bool:
        var expected_raw = self.media_type.as_bytes()
        if len(expected_raw) == 0:
            return False
        guard case .some(actual) = req.content_type() else:
            return False
        var actual_raw = actual.as_bytes()

        var expected_has_params = False
        for i in range(len(expected_raw)):
            if expected_raw[i] == UInt8(ord(";")):
                expected_has_params = True
                break

        if expected_has_params:
            var a0, a1 = _trim_ascii_ws(actual_raw)
            var e0, e1 = _trim_ascii_ws(expected_raw)
            return ascii_lower_eq_spans(actual_raw[a0:a1], expected_raw[e0:e1])

        var a0, a1 = _media_essence_bounds(actual_raw)
        var e0, e1 = _trim_ascii_ws(expected_raw)
        return ascii_lower_eq_spans(actual_raw[a0:a1], expected_raw[e0:e1])

    def phash_key(self) -> String:
        return String("content_type:") + ascii_lower_utf8(
            StringSpan(self.media_type)
        )

    def weight_bit(self) -> Int:
        return PRED_BIT_CONTENT_TYPE


struct HeaderViewPredicate(
    Copyable, Movable, UnsafeAuditedCapture, ViewPredicate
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

    def matches[R: HasMemory & Deinitable](self, req: MerRequest[R]) -> Bool:
        return _request_header_matches(
            req,
            self.name,
            self.expected_value,
            self.expected_value.byte_length() > 0,
        )

    def phash_key(self) -> String:
        var lower = ascii_lower_utf8(StringSpan(self.name))
        if self.expected_value.byte_length() > 0:
            return String("header:") + lower + String("=") + self.expected_value
        return String("header:") + lower

    def weight_bit(self) -> Int:
        return PRED_BIT_HEADER


struct ParamViewPredicate(
    Copyable, Movable, UnsafeAuditedCapture, ViewPredicate
):
    """Matches when URL query parameter `key` exists (and equals `expected_value` when non-empty).

    Delegates URL-encoded query decoding directly to `MerFormParams.decode_url_encoded`
    (`asgi.input`) inside consumer `req.payload_allocator()`.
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

    def matches[R: HasMemory & Deinitable](self, req: MerRequest[R]) -> Bool:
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
        if self.expected_value.byte_length() > 0:
            return (
                String("param:") + self.key + String("=") + self.expected_value
            )
        return String("param:") + self.key

    def weight_bit(self) -> Int:
        return PRED_BIT_PARAM


struct XhrViewPredicate(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture, ViewPredicate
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

    def matches[R: HasMemory & Deinitable](self, req: MerRequest[R]) -> Bool:
        var is_xhr = False
        if case .some(val) = req.header("x-requested-with"):
            is_xhr = val == "XMLHttpRequest"
        return is_xhr == self.expected

    def phash_key(self) -> String:
        if self.expected:
            return String("xhr:true")
        return String("xhr:false")

    def weight_bit(self) -> Int:
        return PRED_BIT_XHR


struct ContainmentViewPredicate(
    Copyable, Movable, UnsafeAuditedCapture, ViewPredicate
):
    """Pyramid `containment=` view predicate matching requests traversed under a target ancestor.

    - Constructed from a single ancestor segment (`"admin"`) -> matches iff `"admin"` appears
      anywhere in `req.traversed` lineage.
    - Constructed from an absolute path (`"/orgs/acme"`) or `.from_lineage(segments)` ->
      matches iff `mer.traversal.inside(ancestor_segments, req.traversed)` holds.
    """

    var ancestor_segments: List[String]
    var match_prefix_path: Bool
    var label: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, ancestor: String):
        var raw = ancestor.as_bytes()
        if len(raw) > 0 and raw[0] == UInt8(ord("/")):
            var segs = _split_nonempty_slash_segments(ancestor)
            self.label = _format_normalized_path(segs)
            self.ancestor_segments = segs^
            self.match_prefix_path = True
        else:
            var segs = List[String]()
            if len(raw) > 0:
                segs.append(ancestor.copy())
            self.ancestor_segments = segs^
            self.match_prefix_path = False
            self.label = ancestor.copy()

    def __init__(
        out self,
        var ancestor_segments: List[String],
        match_prefix_path: Bool,
        label: String,
    ):
        self.ancestor_segments = ancestor_segments^
        self.match_prefix_path = match_prefix_path
        self.label = label.copy()

    def __init__(out self, *, copy: Self):
        self.ancestor_segments = copy.ancestor_segments.copy()
        self.match_prefix_path = copy.match_prefix_path
        self.label = copy.label.copy()

    @staticmethod
    def from_lineage(var ancestor_path: List[String]) -> Self:
        var lbl = _format_normalized_path(ancestor_path)
        return Self(ancestor_path^, True, lbl)

    def matches[R: HasMemory & Deinitable](self, req: MerRequest[R]) -> Bool:
        if self.match_prefix_path:
            return inside(self.ancestor_segments, req.traversed)
        if len(self.ancestor_segments) == 0:
            return True
        ref needle = self.ancestor_segments[0]
        for i in range(len(req.traversed)):
            if req.traversed[i] == needle:
                return True
        return False

    def phash_key(self) -> String:
        return String("containment:") + self.label

    def weight_bit(self) -> Int:
        return PRED_BIT_CONTAINMENT


struct PhysicalPathViewPredicate(
    Copyable, Movable, UnsafeAuditedCapture, ViewPredicate
):
    """Pyramid `physical_path=` view predicate matching exact traversed resource path.
    """

    var target_segments: List[String]
    var normalized_path: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, physical_path: String):
        var segs = _split_nonempty_slash_segments(physical_path)
        self.normalized_path = _format_normalized_path(segs)
        self.target_segments = segs^

    def __init__(
        out self, var target_segments: List[String], normalized_path: String
    ):
        self.target_segments = target_segments^
        self.normalized_path = normalized_path.copy()

    def __init__(out self, *, copy: Self):
        self.target_segments = copy.target_segments.copy()
        self.normalized_path = copy.normalized_path.copy()

    @staticmethod
    def from_segments(var segments: List[String]) -> Self:
        var norm = _format_normalized_path(segments)
        return Self(segments^, norm)

    def matches[R: HasMemory & Deinitable](self, req: MerRequest[R]) -> Bool:
        var n = len(self.target_segments)
        if len(req.traversed) != n:
            return False
        for i in range(n):
            if req.traversed[i] != self.target_segments[i]:
                return False
        return True

    def phash_key(self) -> String:
        return String("physical_path:") + self.normalized_path

    def weight_bit(self) -> Int:
        return PRED_BIT_PHYSICAL_PATH


# ---------------------------------------------------------------------------
# 5. Logical View Predicate Combinators (`NotViewPredicate`, `AndViewPredicate`)
# ---------------------------------------------------------------------------


struct NotViewPredicate[P: ViewPredicate & Deinitable](
    Copyable, Movable, ViewPredicate
):
    """Logical negation combinator mirroring Pyramid `pyramid.predicates.Notted` (`not_`).
    """

    var inner: Self.P

    def __init__(out self, var inner: Self.P):
        self.inner = inner^

    def __init__(out self, *, copy: Self):
        self.inner = copy.inner.copy()

    def matches[R: HasMemory & Deinitable](self, req: MerRequest[R]) -> Bool:
        return not self.inner.matches(req)

    def phash_key(self) -> String:
        return String("!") + self.inner.phash_key()

    def weight_bit(self) -> Int:
        return self.inner.weight_bit()


struct AndViewPredicate[
    A: ViewPredicate & Deinitable, B: ViewPredicate & Deinitable
](Copyable, Movable, ViewPredicate):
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

    def matches[R: HasMemory & Deinitable](self, req: MerRequest[R]) -> Bool:
        return self.left.matches(req) and self.right.matches(req)

    def phash_key(self) -> String:
        return (
            String("and(")
            + self.left.phash_key()
            + String(",")
            + self.right.phash_key()
            + String(")")
        )

    def weight_bit(self) -> Int:
        var lb = self.left.weight_bit()
        var rb = self.right.weight_bit()
        return lb if lb >= rb else rb

    def bitmask(self) -> UInt32:
        """Return combined predicate bitmask for both operands."""
        return predicate_bit_mask(self.left.weight_bit()) | predicate_bit_mask(
            self.right.weight_bit()
        )


def not_view_predicate[
    P: ViewPredicate & Deinitable
](var pred: P) -> NotViewPredicate[P]:
    """Construct a negated `NotViewPredicate[P]` (Pyramid `not_(...)` helper).
    """
    return NotViewPredicate[P](pred^)


def and_view_predicate[
    A: ViewPredicate & Deinitable, B: ViewPredicate & Deinitable
](var left: A, var right: B) -> AndViewPredicate[A, B]:
    """Construct a conjunctive `AndViewPredicate[A, B]`."""
    return AndViewPredicate[A, B](left^, right^)
