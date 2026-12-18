"""Compile-time action descriptors, `PathList` (includepath & route_prefix), and `ActionList` algebra.

Uses Mojo 1.3 `_MLIR.KGENParamListType[MerActionSpec]` + `TypeList._concat` so every
`MerConfig` carries an exact, arbitrary-length, zero-heap, zero-magic-cap compile-time
sequence of typed configuration actions across arbitrary `include()` nesting depths.
"""

from std.builtin.variadics import _MLIR
from std.collections import Array
from asgi import ASGI_METHOD_ALL_STANDARD_MASK

# ---------------------------------------------------------------------------
# Pyramid 4-phase commit ordering (`PHASE0_CONFIG .. PHASE3_CONFIG`)
# ---------------------------------------------------------------------------

comptime PHASE0_CONFIG: Int = -30
comptime PHASE1_CONFIG: Int = -20
comptime PHASE2_CONFIG: Int = -10
comptime PHASE3_CONFIG: Int = 0

# ---------------------------------------------------------------------------
# Action kinds & discriminator families
# ---------------------------------------------------------------------------

comptime ACTION_ROUTE: Int = 1
comptime ACTION_VIEW: Int = 2
comptime ACTION_RENDERER: Int = 3
comptime ACTION_OVERRIDE_RENDERER: Int = 4
comptime ACTION_PREDICATE: Int = 5
comptime ACTION_TWEEN: Int = 6
comptime ACTION_DERIVER: Int = 7
comptime ACTION_SECURITY_POLICY: Int = 8
comptime ACTION_ROOT_FACTORY: Int = 9
comptime ACTION_STATIC_VIEW: Int = 10
comptime ACTION_EXCEPTION_VIEW: Int = 11
comptime ACTION_WEBSOCKET_VIEW: Int = 12
comptime ACTION_SUBSCRIBER: Int = 13
comptime ACTION_LOCALE_NEGOTIATOR: Int = 14
comptime ACTION_SESSION_FACTORY: Int = 15
comptime ACTION_DEFAULT_CSRF: Int = 16
comptime ACTION_LOCALES: Int = 17
comptime ACTION_NOTFOUND_VIEW: Int = 18
comptime ACTION_FORBIDDEN_VIEW: Int = 19
comptime ACTION_PERMISSION: Int = 20
comptime ACTION_DEFAULT_PERMISSION: Int = 21
comptime ACTION_EXPLICIT_TWEENS: Int = 22
comptime ACTION_REQUEST_METHOD: Int = 23

comptime DISC_NONE: Int = 0
comptime DISC_ROUTE: Int = 1
comptime DISC_VIEW: Int = 2
comptime DISC_RENDERER: Int = 3
comptime DISC_PREDICATE: Int = 4
comptime DISC_TWEEN: Int = 5
comptime DISC_DERIVER: Int = 6
comptime DISC_SECURITY_POLICY: Int = 7
comptime DISC_ROOT_FACTORY: Int = 8
comptime DISC_STATIC_VIEW: Int = 9
comptime DISC_EXCEPTION_VIEW: Int = 10
comptime DISC_WEBSOCKET_VIEW: Int = 11
comptime DISC_OVERRIDE_RENDERER: Int = 12
comptime DISC_LOCALE_NEGOTIATOR: Int = 13
comptime DISC_SESSION_FACTORY: Int = 14
comptime DISC_DEFAULT_CSRF: Int = 15
comptime DISC_LOCALES: Int = 16
comptime DISC_NOTFOUND_VIEW: Int = 17
comptime DISC_FORBIDDEN_VIEW: Int = 18
comptime DISC_PERMISSION: Int = 19
comptime DISC_DEFAULT_PERMISSION: Int = 20
comptime DISC_EXPLICIT_TWEENS: Int = 21
comptime DISC_REQUEST_METHOD: Int = 22

# Predicate category flags (disambiguates route/view/subscriber predicate namespaces)
comptime PRED_KIND_ROUTE: Int = 1
comptime PRED_KIND_VIEW: Int = 2
comptime PRED_KIND_SUBSCRIBER: Int = 3

# Action option bitflags
comptime ACT_FLAG_NONE: UInt32 = 0
comptime ACT_FLAG_FAST_SYNC: UInt32 = 1 << 0
comptime ACT_FLAG_REQUIRE_CSRF: UInt32 = 1 << 1
comptime ACT_FLAG_EXEMPT_CSRF: UInt32 = 1 << 2
comptime ACT_FLAG_CONTAINMENT: UInt32 = 1 << 3
comptime ACT_FLAG_APPEND_SLASH: UInt32 = 1 << 4
comptime ACT_FLAG_STATIC_VITE: UInt32 = 1 << 5
comptime ACT_FLAG_REIFY: UInt32 = 1 << 6

# Pyramid sentinel names
comptime TWEEN_INGRESS: StaticString = StaticString("INGRESS")
comptime TWEEN_EXCVIEW: StaticString = StaticString("EXCVIEW")
comptime TWEEN_MAIN: StaticString = StaticString("MAIN")

comptime DERIVER_INGRESS: StaticString = StaticString("INGRESS")
comptime DERIVER_PREDICATED: StaticString = StaticString("PREDICATED")
comptime DERIVER_SECURED: StaticString = StaticString("SECURED")
comptime DERIVER_CSRF: StaticString = StaticString("CSRF")
comptime DERIVER_OWRAPPED: StaticString = StaticString("OWRAPPED")
comptime DERIVER_HTTP_CACHED: StaticString = StaticString("HTTP_CACHED")
comptime DERIVER_DECORATED: StaticString = StaticString("DECORATED")
comptime DERIVER_RENDERED: StaticString = StaticString("RENDERED")
comptime DERIVER_MAPPED: StaticString = StaticString("MAPPED")
comptime DERIVER_VIEW: StaticString = StaticString("VIEW")

comptime NO_PERMISSION_REQUIRED: StaticString = StaticString(
    "__no_permission_required__"
)

# ---------------------------------------------------------------------------
# Pure comptime marker types
# ---------------------------------------------------------------------------


struct AnyContext(Copyable, ImplicitlyCopyable, Movable):
    """Sentinel context type for views matching any traversal or root context.
    """

    pass


struct NoTarget(Copyable, ImplicitlyCopyable, Movable):
    """Sentinel placeholder when an action carries no auxiliary type parameter.
    """

    pass


# ---------------------------------------------------------------------------
# Pure comptime string helpers (zero heap allocation)
# ---------------------------------------------------------------------------


def static_str_eq(a: StaticString, b: StaticString) -> Bool:
    """Exact byte-for-byte equality on two `StaticString` values (comptime-safe).
    """
    var ab = a.as_bytes()
    var bb = b.as_bytes()
    if len(ab) != len(bb):
        return False
    for i in range(len(ab)):
        if ab[i] != bb[i]:
            return False
    return True


def is_builtin_renderer(name: StaticString) -> Bool:
    """Return True for built-in `@mpkgs/mer` renderer names (and empty/direct response).
    """
    if len(name.as_bytes()) == 0:
        return True
    if static_str_eq(name, StaticString("string")):
        return True
    if static_str_eq(name, StaticString("json")):
        return True
    if static_str_eq(name, StaticString("problem_json")):
        return True
    if static_str_eq(name, StaticString("html")):
        return True
    if static_str_eq(name, StaticString("html_stream")):
        return True
    if static_str_eq(name, StaticString("suspense")):
        return True
    if static_str_eq(name, StaticString("datastar_sse")):
        return True
    return False


# ---------------------------------------------------------------------------
# Compile-time PathList (models Pyramid's `includepath` and `route_prefix` tuples)
# ---------------------------------------------------------------------------


trait PathSegmentSpec:
    comptime SegmentValue: StaticString


struct PathSegment[Value: StaticString](
    Copyable, ImplicitlyCopyable, Movable, PathSegmentSpec
):
    comptime SegmentValue: StaticString = Self.Value


trait PathList:
    comptime Depth: Int

    @staticmethod
    def segment_types() -> _MLIR.KGENParamListType[PathSegmentSpec]:
        ...


struct EmptyPath(Copyable, ImplicitlyCopyable, Movable, PathList):
    comptime Depth: Int = 0

    @staticmethod
    def segment_types() -> _MLIR.KGENParamListType[PathSegmentSpec]:
        return TypeList.Of[Trait=PathSegmentSpec]().values


comptime _ConcatPathSegMapper[
    A: _MLIR.KGENParamListType[PathSegmentSpec],
    B: _MLIR.KGENParamListType[PathSegmentSpec],
    idx: Int,
] = (
    TypeList[A]()[idx]
    if idx < TypeList[A]().length
    else TypeList[B]()[idx - TypeList[A]().length]
)


def concat_path_segments[
    A: _MLIR.KGENParamListType[PathSegmentSpec],
    B: _MLIR.KGENParamListType[PathSegmentSpec],
]() -> _MLIR.KGENParamListType[PathSegmentSpec]:
    return TypeList.Tabulate[
        Trait=PathSegmentSpec,
        TypeList[A]().length + TypeList[B]().length,
        _ConcatPathSegMapper[A, B, _],
    ]().values


struct PushPath[Base: PathList, Segment: StaticString](
    Copyable, ImplicitlyCopyable, Movable, PathList
):
    comptime Depth: Int = Self.Base.Depth + 1
    comptime _Head = TypeList.Of[
        Trait=PathSegmentSpec, PathSegment[Self.Segment]
    ]().values
    comptime SegTypes = TypeList.Tabulate[
        Trait=PathSegmentSpec,
        TypeList[Self.Base.segment_types()]().length + 1,
        _ConcatPathSegMapper[Self.Base.segment_types(), Self._Head, _],
    ]()

    @staticmethod
    def segment_types() -> _MLIR.KGENParamListType[PathSegmentSpec]:
        return Self.SegTypes.values


struct OptionalPushPath[Base: PathList, Segment: StaticString](
    Copyable, ImplicitlyCopyable, Movable, PathList
):
    comptime Depth: Int = (
        Self.Base.Depth if len(Self.Segment.as_bytes())
        == 0 else Self.Base.Depth + 1
    )

    @staticmethod
    def segment_types() -> _MLIR.KGENParamListType[PathSegmentSpec]:
        comptime if len(Self.Segment.as_bytes()) == 0:
            return Self.Base.segment_types()
        else:
            return concat_path_segments[
                Self.Base.segment_types(),
                TypeList.Of[
                    Trait=PathSegmentSpec, PathSegment[Self.Segment]
                ]().values,
            ]()


struct ConcatPath[Outer: PathList, Inner: PathList](
    Copyable, ImplicitlyCopyable, Movable, PathList
):
    comptime Depth: Int = Self.Outer.Depth + Self.Inner.Depth
    comptime SegTypes = TypeList.Tabulate[
        Trait=PathSegmentSpec,
        TypeList[Self.Outer.segment_types()]().length
        + TypeList[Self.Inner.segment_types()]().length,
        _ConcatPathSegMapper[
            Self.Outer.segment_types(), Self.Inner.segment_types(), _
        ],
    ]()

    @staticmethod
    def segment_types() -> _MLIR.KGENParamListType[PathSegmentSpec]:
        return Self.SegTypes.values


def is_strict_include_prefix[Base: PathList, Other: PathList]() -> Bool:
    """Return True iff `Base` is a strict prefix of `Other` (exact Pyramid conflict rule).
    """
    comptime base_segs = TypeList[Trait=PathSegmentSpec, Base.segment_types()]()
    comptime other_segs = TypeList[
        Trait=PathSegmentSpec, Other.segment_types()
    ]()
    comptime bn = len(base_segs)
    comptime on = len(other_segs)
    comptime if bn >= on:
        return False
    comptime for i in range(bn):
        comptime if not static_str_eq(
            base_segs[i].SegmentValue, other_segs[i].SegmentValue
        ):
            return False
    return True


def include_paths_equal[A: PathList, B: PathList]() -> Bool:
    """Return True iff two `PathList`s have identical segments."""
    comptime a_segs = TypeList[Trait=PathSegmentSpec, A.segment_types()]()
    comptime b_segs = TypeList[Trait=PathSegmentSpec, B.segment_types()]()
    comptime if len(a_segs) != len(b_segs):
        return False
    comptime for i in range(len(a_segs)):
        comptime if not static_str_eq(
            a_segs[i].SegmentValue, b_segs[i].SegmentValue
        ):
            return False
    return True


@inline(.always)
def _path_list_table[P: PathList]() -> Array[StaticString, P.Depth]:
    comptime segs = TypeList[Trait=PathSegmentSpec, P.segment_types()]()
    var out = Array[StaticString, P.Depth](fill=StaticString(""))
    comptime for i in range(len(segs)):
        out[i] = segs[i].SegmentValue
    return out^


def _format_include_path_raw(
    segs: Span[mut=False, StaticString, _],
) -> String:
    var out = String("")
    for i in range(len(segs)):
        out += "/"
        out += String(segs[i])
    if out.byte_length() == 0:
        return String("/")
    return out^


@inline(.always)
def format_include_path[P: PathList]() -> String:
    """Format a `PathList` as a human-readable slash-separated path for introspection.
    """
    comptime if P.Depth == 0:
        return String("/")
    var arr = _path_list_table[P]()
    return _format_include_path_raw(Span(arr))


def _join_route_prefix_pattern_raw(
    segs: Span[mut=False, StaticString, _],
    pattern: StaticString,
) -> String:
    var out = String("")
    for i in range(len(segs)):
        var seg = String(segs[i])
        if seg.byte_length() > 0:
            if out.byte_length() > 0 and out.as_bytes()[
                out.byte_length() - 1
            ] == UInt8(ord("/")):
                if seg.as_bytes()[0] == UInt8(ord("/")):
                    out += seg[byte=1:]
                else:
                    out += seg
            else:
                if seg.as_bytes()[0] != UInt8(ord("/")):
                    out += "/"
                out += seg
    var pat = String(pattern)
    if out.byte_length() == 0:
        return pat^
    if pat.byte_length() == 0 or pat == "/":
        return out^
    if out.as_bytes()[out.byte_length() - 1] == UInt8(ord("/")):
        if pat.as_bytes()[0] == UInt8(ord("/")):
            out += pat[byte=1:]
        else:
            out += pat
    else:
        if pat.as_bytes()[0] == UInt8(ord("/")):
            out += pat
        else:
            out += "/"
            out += pat
    return out^


@inline(.always)
def join_route_prefix_pattern[
    Prefix: PathList, Pattern: StaticString
]() -> String:
    """Join `route_prefix` segments with a route `Pattern` using normalized `/` boundaries.
    """
    comptime if Prefix.Depth == 0:
        return String(Pattern)
    var arr = _path_list_table[Prefix]()
    return _join_route_prefix_pattern_raw(Span(arr), Pattern)


# ---------------------------------------------------------------------------
# Pure comptime route pattern parser & capture verifier (zero fixed caps)
# ---------------------------------------------------------------------------


def _is_ident_start(b: UInt8) -> Bool:
    return (
        (b >= UInt8(ord("a")) and b <= UInt8(ord("z")))
        or (b >= UInt8(ord("A")) and b <= UInt8(ord("Z")))
        or b == UInt8(ord("_"))
    )


def _is_ident_cont(b: UInt8) -> Bool:
    return _is_ident_start(b) or (b >= UInt8(ord("0")) and b <= UInt8(ord("9")))


def _is_forbidden_route_byte(b: UInt8) -> Bool:
    return (
        b == UInt8(0)
        or b == UInt8(ord(" "))
        or b == UInt8(ord("\t"))
        or b == UInt8(ord("\r"))
        or b == UInt8(ord("\n"))
    )


def _validate_piece_syntax(
    piece: StaticString, allow_star: Bool, require_leading_slash: Bool
) -> Bool:
    """Validate syntax of one route pattern piece (`{name}`, `{name:regex}`, optional terminal `*rest`).
    """
    var raw = piece.as_bytes()
    var n = len(raw)
    if n == 0:
        return not require_leading_slash
    if require_leading_slash and raw[0] != UInt8(ord("/")):
        return False

    var i = 0
    while i < n:
        var b = raw[i]
        if _is_forbidden_route_byte(b):
            return False
        if b == UInt8(ord("}")):
            return False
        if b == UInt8(ord("*")):
            if not allow_star:
                return False
            # Wildcard `*name` must immediately follow `/` (or index 0 when joined to prefix).
            if i > 0 and raw[i - 1] != UInt8(ord("/")):
                return False
            if i + 1 >= n or not _is_ident_start(raw[i + 1]):
                return False
            var j = i + 2
            while j < n:
                if not _is_ident_cont(raw[j]):
                    # Non-terminal `*rest/...` or invalid identifier character!
                    return False
                j += 1
            return True
        if b == UInt8(ord("{")):
            var name_start = i + 1
            if name_start >= n or not _is_ident_start(raw[name_start]):
                return False
            var j = name_start + 1
            while j < n and _is_ident_cont(raw[j]):
                j += 1
            if j >= n:
                return False
            if raw[j] == UInt8(ord("}")):
                i = j + 1
                continue
            if raw[j] == UInt8(ord(":")):
                # Regex body with balanced nested `{m,n}` braces until outer `}`.
                var depth = 1
                var k = j + 1
                if k >= n or raw[k] == UInt8(ord("}")):
                    return False
                while k < n and depth > 0:
                    var cb = raw[k]
                    if _is_forbidden_route_byte(cb):
                        return False
                    if cb == UInt8(ord("\\")) and k + 1 < n:
                        k += 2
                        continue
                    if cb == UInt8(ord("{")):
                        depth += 1
                    elif cb == UInt8(ord("}")):
                        depth -= 1
                    k += 1
                if depth != 0:
                    return False
                i = k
                continue
            return False
        i += 1
    return True


def _count_captures_in_piece(piece: StaticString) -> Int:
    var raw = piece.as_bytes()
    var n = len(raw)
    var count = 0
    var i = 0
    while i < n:
        var b = raw[i]
        if b == UInt8(ord("*")):
            count += 1
            return count
        if b == UInt8(ord("{")):
            count += 1
            var depth = 1
            i += 1
            while i < n and depth > 0:
                if raw[i] == UInt8(ord("\\")) and i + 1 < n:
                    i += 2
                    continue
                if raw[i] == UInt8(ord("{")):
                    depth += 1
                elif raw[i] == UInt8(ord("}")):
                    depth -= 1
                i += 1
            continue
        i += 1
    return count


def _nth_capture_bounds(
    piece: StaticString, target_idx: Int
) -> Tuple[Int, Int]:
    """Return `(start, end)` byte offsets of the `target_idx`-th capture name in `piece`.
    """
    var raw = piece.as_bytes()
    var n = len(raw)
    var seen = 0
    var i = 0
    while i < n:
        var b = raw[i]
        if b == UInt8(ord("*")):
            if seen == target_idx:
                return (i + 1, n)
            return (0, 0)
        if b == UInt8(ord("{")):
            var name_start = i + 1
            var j = name_start
            while j < n and _is_ident_cont(raw[j]):
                j += 1
            if seen == target_idx:
                return (name_start, j)
            seen += 1
            var depth = 1
            i += 1
            while i < n and depth > 0:
                if raw[i] == UInt8(ord("\\")) and i + 1 < n:
                    i += 2
                    continue
                if raw[i] == UInt8(ord("{")):
                    depth += 1
                elif raw[i] == UInt8(ord("}")):
                    depth -= 1
                i += 1
            continue
        i += 1
    return (0, 0)


def _capture_slices_equal(
    a: StaticString, a0: Int, a1: Int, b: StaticString, b0: Int, b1: Int
) -> Bool:
    if (a1 - a0) != (b1 - b0):
        return False
    var ab = a.as_bytes()
    var bb = b.as_bytes()
    for k in range(a1 - a0):
        if ab[a0 + k] != bb[b0 + k]:
            return False
    return True


def _piece_has_duplicate_captures(piece: StaticString) -> Bool:
    var c = _count_captures_in_piece(piece)
    for i in range(c):
        var a0, a1 = _nth_capture_bounds(piece, i)
        for j in range(i + 1, c):
            var b0, b1 = _nth_capture_bounds(piece, j)
            if _capture_slices_equal(piece, a0, a1, piece, b0, b1):
                return True
    return False


def _pieces_share_capture(p1: StaticString, p2: StaticString) -> Bool:
    var c1 = _count_captures_in_piece(p1)
    var c2 = _count_captures_in_piece(p2)
    for i in range(c1):
        var a0, a1 = _nth_capture_bounds(p1, i)
        for j in range(c2):
            var b0, b1 = _nth_capture_bounds(p2, j)
            if _capture_slices_equal(p1, a0, a1, p2, b0, b1):
                return True
    return False


def _piece_has_capture_named(piece: StaticString, name: StaticString) -> Bool:
    var c = _count_captures_in_piece(piece)
    var nb = name.as_bytes()
    for i in range(c):
        var a0, a1 = _nth_capture_bounds(piece, i)
        if _capture_slices_equal(piece, a0, a1, name, 0, len(nb)):
            return True
    return False


def validate_route_pattern_with_prefix[
    Prefix: PathList, Pattern: StaticString
]() -> Bool:
    """Validate full `(Prefix + Pattern)` syntax and capture uniqueness at compile time.
    """
    comptime segs = TypeList[Trait=PathSegmentSpec, Prefix.segment_types()]()
    comptime pn = len(segs)

    # Validate each prefix segment (cannot have `*` wildcard inside prefix).
    comptime for i in range(pn):
        comptime seg = segs[i].SegmentValue
        if not _validate_piece_syntax(seg, False, i == 0):
            return False
        if _piece_has_duplicate_captures(seg):
            return False
        comptime for j in range(i + 1, pn):
            if _pieces_share_capture(seg, segs[j].SegmentValue):
                return False

    # Validate leaf pattern (leading `/` required iff no prefix segments).
    if not _validate_piece_syntax(Pattern, True, pn == 0):
        return False
    if _piece_has_duplicate_captures(Pattern):
        return False
    comptime for i in range(pn):
        if _pieces_share_capture(segs[i].SegmentValue, Pattern):
            return False
    return True


def route_has_capture[
    Prefix: PathList, Pattern: StaticString, CaptureName: StaticString
]() -> Bool:
    """Return True if `(Prefix + Pattern)` defines capture parameter `CaptureName`.
    """
    comptime segs = TypeList[Trait=PathSegmentSpec, Prefix.segment_types()]()
    comptime for i in range(len(segs)):
        if _piece_has_capture_named(segs[i].SegmentValue, CaptureName):
            return True
    return _piece_has_capture_named(Pattern, CaptureName)


def route_capture_count[Prefix: PathList, Pattern: StaticString]() -> Int:
    """Return exact count of capture parameters across `(Prefix + Pattern)`."""
    comptime segs = TypeList[Trait=PathSegmentSpec, Prefix.segment_types()]()
    var total = _count_captures_in_piece(Pattern)
    comptime for i in range(len(segs)):
        total += _count_captures_in_piece(segs[i].SegmentValue)
    return total


def route_all_captures_provided[
    Prefix: PathList, Pattern: StaticString, Provided: PathList
]() -> Bool:
    """Return True iff every capture in `(Prefix + Pattern)` appears in `Provided`.
    """
    comptime p_segs = TypeList[Trait=PathSegmentSpec, Prefix.segment_types()]()
    comptime prov = TypeList[Trait=PathSegmentSpec, Provided.segment_types()]()

    # Check every capture inside prefix segments.
    comptime for i in range(len(p_segs)):
        comptime seg = p_segs[i].SegmentValue
        var c = _count_captures_in_piece(seg)
        for k in range(c):
            var a0, a1 = _nth_capture_bounds(seg, k)
            var found = False
            comptime for p in range(len(prov)):
                comptime pname = prov[p].SegmentValue
                if _capture_slices_equal(
                    seg, a0, a1, pname, 0, len(pname.as_bytes())
                ):
                    found = True
            if not found:
                return False

    # Check every capture inside leaf Pattern.
    var pc = _count_captures_in_piece(Pattern)
    for k in range(pc):
        var a0, a1 = _nth_capture_bounds(Pattern, k)
        var found = False
        comptime for p in range(len(prov)):
            comptime pname = prov[p].SegmentValue
            if _capture_slices_equal(
                Pattern, a0, a1, pname, 0, len(pname.as_bytes())
            ):
                found = True
        if not found:
            return False
    return True


def route_has_unknown_provided_capture[
    Prefix: PathList, Pattern: StaticString, Provided: PathList
]() -> Bool:
    """Return True if `Provided` supplies a key that does not exist in `(Prefix + Pattern)`.
    """
    comptime prov = TypeList[Trait=PathSegmentSpec, Provided.segment_types()]()
    comptime for p in range(len(prov)):
        if not route_has_capture[Prefix, Pattern, prov[p].SegmentValue]():
            return True
    return False


# ---------------------------------------------------------------------------
# Uniform compile-time action descriptor trait (`MerActionSpec`)
# ---------------------------------------------------------------------------


trait MerActionSpec:
    comptime Kind: Int
    comptime PhaseOrder: Int
    comptime DiscriminatorKind: Int
    comptime Name: StaticString
    comptime RouteName: StaticString
    comptime Pattern: StaticString
    comptime ViewName: StaticString
    comptime RendererName: StaticString
    comptime Permission: StaticString
    comptime WrapperName: StaticString
    comptime OverAnchor: StaticString
    comptime UnderAnchor: StaticString
    comptime Phash: StaticString
    comptime Accept: StaticString
    comptime TraverseTemplate: StaticString
    comptime MethodMask: UInt32
    comptime PredicateWeight: Int
    comptime HttpCacheSeconds: Int
    comptime Flags: UInt32
    comptime TargetType: AnyType
    comptime ContextType: AnyType
    comptime AuxType: AnyType
    comptime DecoratorType: AnyType
    comptime IncludePathType: PathList
    comptime RoutePrefixType: PathList


# ---------------------------------------------------------------------------
# Concrete comptime action descriptor structs
# ---------------------------------------------------------------------------


struct RouteAction[
    RouteNameParam: StaticString,
    PatternParam: StaticString,
    MethodMaskParam: UInt32 = ASGI_METHOD_ALL_STANDARD_MASK,
    FactoryType: AnyType = NoTarget,
    TraverseParam: StaticString = StaticString(""),
    FlagsParam: UInt32 = ACT_FLAG_NONE,
    PredType: AnyType = NoTarget,
](Copyable, ImplicitlyCopyable, MerActionSpec, Movable):
    comptime Kind: Int = ACTION_ROUTE
    comptime PhaseOrder: Int = PHASE2_CONFIG
    comptime DiscriminatorKind: Int = DISC_ROUTE
    comptime Name: StaticString = Self.RouteNameParam
    comptime RouteName: StaticString = Self.RouteNameParam
    comptime Pattern: StaticString = Self.PatternParam
    comptime ViewName: StaticString = StaticString("")
    comptime RendererName: StaticString = StaticString("")
    comptime Permission: StaticString = StaticString("")
    comptime WrapperName: StaticString = StaticString("")
    comptime OverAnchor: StaticString = StaticString("")
    comptime UnderAnchor: StaticString = StaticString("")
    comptime Phash: StaticString = StaticString("")
    comptime Accept: StaticString = StaticString("")
    comptime TraverseTemplate: StaticString = Self.TraverseParam
    comptime MethodMask: UInt32 = Self.MethodMaskParam
    comptime PredicateWeight: Int = 0
    comptime HttpCacheSeconds: Int = -1
    comptime Flags: UInt32 = Self.FlagsParam
    comptime TargetType = Self.FactoryType
    comptime ContextType = AnyContext
    comptime AuxType = Self.PredType
    comptime DecoratorType = NoTarget
    comptime IncludePathType = EmptyPath
    comptime RoutePrefixType = EmptyPath


struct ViewAction[
    HandlerType: AnyType,
    RouteNameParam: StaticString = StaticString(""),
    ContextParam: AnyType = AnyContext,
    ViewNameParam: StaticString = StaticString(""),
    RendererParam: StaticString = StaticString(""),
    PermissionParam: StaticString = StaticString(""),
    WrapperParam: StaticString = StaticString(""),
    MethodMaskParam: UInt32 = ASGI_METHOD_ALL_STANDARD_MASK,
    AcceptParam: StaticString = StaticString(""),
    PhashParam: StaticString = StaticString(""),
    PredicateWeightParam: Int = 0,
    FlagsParam: UInt32 = ACT_FLAG_NONE,
    PredType: AnyType = NoTarget,
    HttpCacheParam: Int = -1,
    DecoratorParam: AnyType = NoTarget,
](Copyable, ImplicitlyCopyable, MerActionSpec, Movable):
    comptime Kind: Int = ACTION_VIEW
    comptime PhaseOrder: Int = PHASE3_CONFIG
    comptime DiscriminatorKind: Int = DISC_VIEW
    comptime Name: StaticString = Self.ViewNameParam
    comptime RouteName: StaticString = Self.RouteNameParam
    comptime Pattern: StaticString = StaticString("")
    comptime ViewName: StaticString = Self.ViewNameParam
    comptime RendererName: StaticString = Self.RendererParam
    comptime Permission: StaticString = Self.PermissionParam
    comptime WrapperName: StaticString = Self.WrapperParam
    comptime OverAnchor: StaticString = StaticString("")
    comptime UnderAnchor: StaticString = StaticString("")
    comptime Phash: StaticString = Self.PhashParam
    comptime Accept: StaticString = Self.AcceptParam
    comptime TraverseTemplate: StaticString = StaticString("")
    comptime MethodMask: UInt32 = Self.MethodMaskParam
    comptime PredicateWeight: Int = Self.PredicateWeightParam
    comptime HttpCacheSeconds: Int = Self.HttpCacheParam
    comptime Flags: UInt32 = Self.FlagsParam
    comptime TargetType = Self.HandlerType
    comptime ContextType = Self.ContextParam
    comptime AuxType = Self.PredType
    comptime DecoratorType = Self.DecoratorParam
    comptime IncludePathType = EmptyPath
    comptime RoutePrefixType = EmptyPath


struct ExceptionViewAction[
    HandlerType: AnyType,
    ExcType: AnyType,
    KindParam: Int = ACTION_EXCEPTION_VIEW,
    DiscParam: Int = DISC_EXCEPTION_VIEW,
    RouteNameParam: StaticString = StaticString(""),
    RendererParam: StaticString = StaticString(""),
    MethodMaskParam: UInt32 = ASGI_METHOD_ALL_STANDARD_MASK,
    AcceptParam: StaticString = StaticString(""),
    PhashParam: StaticString = StaticString(""),
    FlagsParam: UInt32 = ACT_FLAG_NONE,
](Copyable, ImplicitlyCopyable, MerActionSpec, Movable):
    comptime Kind: Int = Self.KindParam
    comptime PhaseOrder: Int = PHASE3_CONFIG
    comptime DiscriminatorKind: Int = Self.DiscParam
    comptime Name: StaticString = StaticString("")
    comptime RouteName: StaticString = Self.RouteNameParam
    comptime Pattern: StaticString = StaticString("")
    comptime ViewName: StaticString = StaticString("")
    comptime RendererName: StaticString = Self.RendererParam
    comptime Permission: StaticString = NO_PERMISSION_REQUIRED
    comptime WrapperName: StaticString = StaticString("")
    comptime OverAnchor: StaticString = StaticString("")
    comptime UnderAnchor: StaticString = StaticString("")
    comptime Phash: StaticString = Self.PhashParam
    comptime Accept: StaticString = Self.AcceptParam
    comptime TraverseTemplate: StaticString = StaticString("")
    comptime MethodMask: UInt32 = Self.MethodMaskParam
    comptime PredicateWeight: Int = 0
    comptime HttpCacheSeconds: Int = -1
    comptime Flags: UInt32 = Self.FlagsParam
    comptime TargetType = Self.HandlerType
    comptime ContextType = Self.ExcType
    comptime AuxType = NoTarget
    comptime DecoratorType = NoTarget
    comptime IncludePathType = EmptyPath
    comptime RoutePrefixType = EmptyPath


struct WebSocketViewAction[
    HandlerType: AnyType,
    RouteNameParam: StaticString,
    PermissionParam: StaticString = StaticString(""),
    PhashParam: StaticString = StaticString(""),
](Copyable, ImplicitlyCopyable, MerActionSpec, Movable):
    comptime Kind: Int = ACTION_WEBSOCKET_VIEW
    comptime PhaseOrder: Int = PHASE3_CONFIG
    comptime DiscriminatorKind: Int = DISC_WEBSOCKET_VIEW
    comptime Name: StaticString = Self.RouteNameParam
    comptime RouteName: StaticString = Self.RouteNameParam
    comptime Pattern: StaticString = StaticString("")
    comptime ViewName: StaticString = StaticString("")
    comptime RendererName: StaticString = StaticString("")
    comptime Permission: StaticString = Self.PermissionParam
    comptime WrapperName: StaticString = StaticString("")
    comptime OverAnchor: StaticString = StaticString("")
    comptime UnderAnchor: StaticString = StaticString("")
    comptime Phash: StaticString = Self.PhashParam
    comptime Accept: StaticString = StaticString("")
    comptime TraverseTemplate: StaticString = StaticString("")
    comptime MethodMask: UInt32 = ASGI_METHOD_ALL_STANDARD_MASK
    comptime PredicateWeight: Int = 0
    comptime HttpCacheSeconds: Int = -1
    comptime Flags: UInt32 = ACT_FLAG_NONE
    comptime TargetType = Self.HandlerType
    comptime ContextType = AnyContext
    comptime AuxType = NoTarget
    comptime DecoratorType = NoTarget
    comptime IncludePathType = EmptyPath
    comptime RoutePrefixType = EmptyPath


struct RendererAction[
    NameParam: StaticString,
    RendererType: AnyType = NoTarget,
](Copyable, ImplicitlyCopyable, MerActionSpec, Movable):
    comptime Kind: Int = ACTION_RENDERER
    comptime PhaseOrder: Int = PHASE1_CONFIG
    comptime DiscriminatorKind: Int = DISC_RENDERER
    comptime Name: StaticString = Self.NameParam
    comptime RouteName: StaticString = StaticString("")
    comptime Pattern: StaticString = StaticString("")
    comptime ViewName: StaticString = StaticString("")
    comptime RendererName: StaticString = Self.NameParam
    comptime Permission: StaticString = StaticString("")
    comptime WrapperName: StaticString = StaticString("")
    comptime OverAnchor: StaticString = StaticString("")
    comptime UnderAnchor: StaticString = StaticString("")
    comptime Phash: StaticString = StaticString("")
    comptime Accept: StaticString = StaticString("")
    comptime TraverseTemplate: StaticString = StaticString("")
    comptime MethodMask: UInt32 = 0
    comptime PredicateWeight: Int = 0
    comptime HttpCacheSeconds: Int = -1
    comptime Flags: UInt32 = ACT_FLAG_NONE
    comptime TargetType = Self.RendererType
    comptime ContextType = AnyContext
    comptime AuxType = NoTarget
    comptime DecoratorType = NoTarget
    comptime IncludePathType = EmptyPath
    comptime RoutePrefixType = EmptyPath


struct OverrideRendererAction[
    TargetNameParam: StaticString,
    ReplacementNameParam: StaticString,
](Copyable, ImplicitlyCopyable, MerActionSpec, Movable):
    comptime Kind: Int = ACTION_OVERRIDE_RENDERER
    comptime PhaseOrder: Int = PHASE1_CONFIG
    comptime DiscriminatorKind: Int = DISC_OVERRIDE_RENDERER
    comptime Name: StaticString = Self.TargetNameParam
    comptime RouteName: StaticString = StaticString("")
    comptime Pattern: StaticString = StaticString("")
    comptime ViewName: StaticString = StaticString("")
    comptime RendererName: StaticString = Self.ReplacementNameParam
    comptime Permission: StaticString = StaticString("")
    comptime WrapperName: StaticString = StaticString("")
    comptime OverAnchor: StaticString = StaticString("")
    comptime UnderAnchor: StaticString = StaticString("")
    comptime Phash: StaticString = StaticString("")
    comptime Accept: StaticString = StaticString("")
    comptime TraverseTemplate: StaticString = StaticString("")
    comptime MethodMask: UInt32 = 0
    comptime PredicateWeight: Int = 0
    comptime HttpCacheSeconds: Int = -1
    comptime Flags: UInt32 = ACT_FLAG_NONE
    comptime TargetType = NoTarget
    comptime ContextType = AnyContext
    comptime AuxType = NoTarget
    comptime DecoratorType = NoTarget
    comptime IncludePathType = EmptyPath
    comptime RoutePrefixType = EmptyPath


struct PredicateAction[
    NameParam: StaticString,
    PredKindParam: Int = PRED_KIND_VIEW,
    PredType: AnyType = NoTarget,
](Copyable, ImplicitlyCopyable, MerActionSpec, Movable):
    comptime Kind: Int = ACTION_PREDICATE
    comptime PhaseOrder: Int = PHASE1_CONFIG
    comptime DiscriminatorKind: Int = DISC_PREDICATE
    comptime Name: StaticString = Self.NameParam
    comptime RouteName: StaticString = StaticString("")
    comptime Pattern: StaticString = StaticString("")
    comptime ViewName: StaticString = StaticString("")
    comptime RendererName: StaticString = StaticString("")
    comptime Permission: StaticString = StaticString("")
    comptime WrapperName: StaticString = StaticString("")
    comptime OverAnchor: StaticString = StaticString("")
    comptime UnderAnchor: StaticString = StaticString("")
    comptime Phash: StaticString = StaticString("")
    comptime Accept: StaticString = StaticString("")
    comptime TraverseTemplate: StaticString = StaticString("")
    comptime MethodMask: UInt32 = 0
    comptime PredicateWeight: Int = 0
    comptime HttpCacheSeconds: Int = -1
    comptime Flags: UInt32 = UInt32(Self.PredKindParam)
    comptime TargetType = Self.PredType
    comptime ContextType = AnyContext
    comptime AuxType = NoTarget
    comptime DecoratorType = NoTarget
    comptime IncludePathType = EmptyPath
    comptime RoutePrefixType = EmptyPath


struct TweenAction[
    NameParam: StaticString,
    TweenType: AnyType = NoTarget,
    OverParam: StaticString = StaticString(""),
    UnderParam: StaticString = StaticString(""),
](Copyable, ImplicitlyCopyable, MerActionSpec, Movable):
    comptime Kind: Int = ACTION_TWEEN
    comptime PhaseOrder: Int = PHASE1_CONFIG
    comptime DiscriminatorKind: Int = DISC_TWEEN
    comptime Name: StaticString = Self.NameParam
    comptime RouteName: StaticString = StaticString("")
    comptime Pattern: StaticString = StaticString("")
    comptime ViewName: StaticString = StaticString("")
    comptime RendererName: StaticString = StaticString("")
    comptime Permission: StaticString = StaticString("")
    comptime WrapperName: StaticString = StaticString("")
    comptime OverAnchor: StaticString = Self.OverParam
    comptime UnderAnchor: StaticString = Self.UnderParam
    comptime Phash: StaticString = StaticString("")
    comptime Accept: StaticString = StaticString("")
    comptime TraverseTemplate: StaticString = StaticString("")
    comptime MethodMask: UInt32 = 0
    comptime PredicateWeight: Int = 0
    comptime HttpCacheSeconds: Int = -1
    comptime Flags: UInt32 = ACT_FLAG_NONE
    comptime TargetType = Self.TweenType
    comptime ContextType = AnyContext
    comptime AuxType = NoTarget
    comptime DecoratorType = NoTarget
    comptime IncludePathType = EmptyPath
    comptime RoutePrefixType = EmptyPath


struct DeriverAction[
    NameParam: StaticString,
    DeriverType: AnyType = NoTarget,
    OverParam: StaticString = StaticString(""),
    UnderParam: StaticString = StaticString(""),
](Copyable, ImplicitlyCopyable, MerActionSpec, Movable):
    comptime Kind: Int = ACTION_DERIVER
    comptime PhaseOrder: Int = PHASE1_CONFIG
    comptime DiscriminatorKind: Int = DISC_DERIVER
    comptime Name: StaticString = Self.NameParam
    comptime RouteName: StaticString = StaticString("")
    comptime Pattern: StaticString = StaticString("")
    comptime ViewName: StaticString = StaticString("")
    comptime RendererName: StaticString = StaticString("")
    comptime Permission: StaticString = StaticString("")
    comptime WrapperName: StaticString = StaticString("")
    comptime OverAnchor: StaticString = Self.OverParam
    comptime UnderAnchor: StaticString = Self.UnderParam
    comptime Phash: StaticString = StaticString("")
    comptime Accept: StaticString = StaticString("")
    comptime TraverseTemplate: StaticString = StaticString("")
    comptime MethodMask: UInt32 = 0
    comptime PredicateWeight: Int = 0
    comptime HttpCacheSeconds: Int = -1
    comptime Flags: UInt32 = ACT_FLAG_NONE
    comptime TargetType = Self.DeriverType
    comptime ContextType = AnyContext
    comptime AuxType = NoTarget
    comptime DecoratorType = NoTarget
    comptime IncludePathType = EmptyPath
    comptime RoutePrefixType = EmptyPath


struct SingletonAction[
    KindParam: Int,
    DiscParam: Int,
    TargetParam: AnyType = NoTarget,
    NameParam: StaticString = StaticString(""),
    FlagsParam: UInt32 = ACT_FLAG_NONE,
    PhaseParam: Int = PHASE0_CONFIG,
](Copyable, ImplicitlyCopyable, MerActionSpec, Movable):
    comptime Kind: Int = Self.KindParam
    comptime PhaseOrder: Int = Self.PhaseParam
    comptime DiscriminatorKind: Int = Self.DiscParam
    comptime Name: StaticString = Self.NameParam
    comptime RouteName: StaticString = StaticString("")
    comptime Pattern: StaticString = StaticString("")
    comptime ViewName: StaticString = StaticString("")
    comptime RendererName: StaticString = StaticString("")
    comptime Permission: StaticString = Self.NameParam
    comptime WrapperName: StaticString = StaticString("")
    comptime OverAnchor: StaticString = StaticString("")
    comptime UnderAnchor: StaticString = StaticString("")
    comptime Phash: StaticString = StaticString("")
    comptime Accept: StaticString = StaticString("")
    comptime TraverseTemplate: StaticString = StaticString("")
    comptime MethodMask: UInt32 = 0
    comptime PredicateWeight: Int = 0
    comptime HttpCacheSeconds: Int = -1
    comptime Flags: UInt32 = Self.FlagsParam
    comptime TargetType = Self.TargetParam
    comptime ContextType = AnyContext
    comptime AuxType = NoTarget
    comptime DecoratorType = NoTarget
    comptime IncludePathType = EmptyPath
    comptime RoutePrefixType = EmptyPath


struct PermissionAction[
    NameParam: StaticString,
](Copyable, ImplicitlyCopyable, MerActionSpec, Movable):
    comptime Kind: Int = ACTION_PERMISSION
    comptime PhaseOrder: Int = PHASE0_CONFIG
    comptime DiscriminatorKind: Int = DISC_PERMISSION
    comptime Name: StaticString = Self.NameParam
    comptime RouteName: StaticString = StaticString("")
    comptime Pattern: StaticString = StaticString("")
    comptime ViewName: StaticString = StaticString("")
    comptime RendererName: StaticString = StaticString("")
    comptime Permission: StaticString = Self.NameParam
    comptime WrapperName: StaticString = StaticString("")
    comptime OverAnchor: StaticString = StaticString("")
    comptime UnderAnchor: StaticString = StaticString("")
    comptime Phash: StaticString = StaticString("")
    comptime Accept: StaticString = StaticString("")
    comptime TraverseTemplate: StaticString = StaticString("")
    comptime MethodMask: UInt32 = 0
    comptime PredicateWeight: Int = 0
    comptime HttpCacheSeconds: Int = -1
    comptime Flags: UInt32 = ACT_FLAG_NONE
    comptime TargetType = NoTarget
    comptime ContextType = AnyContext
    comptime AuxType = NoTarget
    comptime DecoratorType = NoTarget
    comptime IncludePathType = EmptyPath
    comptime RoutePrefixType = EmptyPath


struct RequestMethodAction[
    NameParam: StaticString,
    ProviderType: AnyType = NoTarget,
    ReifyParam: Bool = True,
](Copyable, ImplicitlyCopyable, MerActionSpec, Movable):
    comptime Kind: Int = ACTION_REQUEST_METHOD
    comptime PhaseOrder: Int = PHASE1_CONFIG
    comptime DiscriminatorKind: Int = DISC_REQUEST_METHOD
    comptime Name: StaticString = Self.NameParam
    comptime RouteName: StaticString = StaticString("")
    comptime Pattern: StaticString = StaticString("")
    comptime ViewName: StaticString = StaticString("")
    comptime RendererName: StaticString = StaticString("")
    comptime Permission: StaticString = StaticString("")
    comptime WrapperName: StaticString = StaticString("")
    comptime OverAnchor: StaticString = StaticString("")
    comptime UnderAnchor: StaticString = StaticString("")
    comptime Phash: StaticString = StaticString("")
    comptime Accept: StaticString = StaticString("")
    comptime TraverseTemplate: StaticString = StaticString("")
    comptime MethodMask: UInt32 = 0
    comptime PredicateWeight: Int = 0
    comptime HttpCacheSeconds: Int = -1
    comptime Flags: UInt32 = (
        ACT_FLAG_REIFY if Self.ReifyParam else ACT_FLAG_NONE
    )
    comptime TargetType = Self.ProviderType
    comptime ContextType = AnyContext
    comptime AuxType = NoTarget
    comptime DecoratorType = NoTarget
    comptime IncludePathType = EmptyPath
    comptime RoutePrefixType = EmptyPath


struct StaticViewAction[
    NameParam: StaticString,
    PrefixParam: StaticString,
    AssetsType: AnyType = NoTarget,
    FlagsParam: UInt32 = ACT_FLAG_NONE,
](Copyable, ImplicitlyCopyable, MerActionSpec, Movable):
    comptime Kind: Int = ACTION_STATIC_VIEW
    comptime PhaseOrder: Int = PHASE2_CONFIG
    comptime DiscriminatorKind: Int = DISC_STATIC_VIEW
    comptime Name: StaticString = Self.NameParam
    comptime RouteName: StaticString = Self.NameParam
    comptime Pattern: StaticString = Self.PrefixParam
    comptime ViewName: StaticString = StaticString("")
    comptime RendererName: StaticString = StaticString("")
    comptime Permission: StaticString = StaticString("")
    comptime WrapperName: StaticString = StaticString("")
    comptime OverAnchor: StaticString = StaticString("")
    comptime UnderAnchor: StaticString = StaticString("")
    comptime Phash: StaticString = StaticString("")
    comptime Accept: StaticString = StaticString("")
    comptime TraverseTemplate: StaticString = StaticString("")
    comptime MethodMask: UInt32 = ASGI_METHOD_ALL_STANDARD_MASK
    comptime PredicateWeight: Int = 0
    comptime HttpCacheSeconds: Int = -1
    comptime Flags: UInt32 = Self.FlagsParam
    comptime TargetType = Self.AssetsType
    comptime ContextType = AnyContext
    comptime AuxType = NoTarget
    comptime DecoratorType = NoTarget
    comptime IncludePathType = EmptyPath
    comptime RoutePrefixType = EmptyPath


struct SubscriberAction[
    EventKindParam: Int,
    SubscriberType: AnyType = NoTarget,
    PredType: AnyType = NoTarget,
](Copyable, ImplicitlyCopyable, MerActionSpec, Movable):
    comptime Kind: Int = ACTION_SUBSCRIBER
    comptime PhaseOrder: Int = PHASE3_CONFIG
    comptime DiscriminatorKind: Int = DISC_NONE
    comptime Name: StaticString = StaticString("")
    comptime RouteName: StaticString = StaticString("")
    comptime Pattern: StaticString = StaticString("")
    comptime ViewName: StaticString = StaticString("")
    comptime RendererName: StaticString = StaticString("")
    comptime Permission: StaticString = StaticString("")
    comptime WrapperName: StaticString = StaticString("")
    comptime OverAnchor: StaticString = StaticString("")
    comptime UnderAnchor: StaticString = StaticString("")
    comptime Phash: StaticString = StaticString("")
    comptime Accept: StaticString = StaticString("")
    comptime TraverseTemplate: StaticString = StaticString("")
    comptime MethodMask: UInt32 = 0
    comptime PredicateWeight: Int = 0
    comptime HttpCacheSeconds: Int = -1
    comptime Flags: UInt32 = UInt32(Self.EventKindParam)
    comptime TargetType = Self.SubscriberType
    comptime ContextType = AnyContext
    comptime AuxType = Self.PredType
    comptime DecoratorType = NoTarget
    comptime IncludePathType = EmptyPath
    comptime RoutePrefixType = EmptyPath


struct ScopedMerAction[
    Inner: MerActionSpec,
    OuterInc: PathList,
    OuterPrefix: PathList,
](Copyable, ImplicitlyCopyable, MerActionSpec, Movable):
    """Wraps an action with its cumulative `includepath` and `route_prefix` tuples.
    """

    comptime Kind: Int = Self.Inner.Kind
    comptime PhaseOrder: Int = Self.Inner.PhaseOrder
    comptime DiscriminatorKind: Int = Self.Inner.DiscriminatorKind
    comptime Name: StaticString = Self.Inner.Name
    comptime RouteName: StaticString = Self.Inner.RouteName
    comptime Pattern: StaticString = Self.Inner.Pattern
    comptime ViewName: StaticString = Self.Inner.ViewName
    comptime RendererName: StaticString = Self.Inner.RendererName
    comptime Permission: StaticString = Self.Inner.Permission
    comptime WrapperName: StaticString = Self.Inner.WrapperName
    comptime OverAnchor: StaticString = Self.Inner.OverAnchor
    comptime UnderAnchor: StaticString = Self.Inner.UnderAnchor
    comptime Phash: StaticString = Self.Inner.Phash
    comptime Accept: StaticString = Self.Inner.Accept
    comptime TraverseTemplate: StaticString = Self.Inner.TraverseTemplate
    comptime MethodMask: UInt32 = Self.Inner.MethodMask
    comptime PredicateWeight: Int = Self.Inner.PredicateWeight
    comptime HttpCacheSeconds: Int = Self.Inner.HttpCacheSeconds
    comptime Flags: UInt32 = Self.Inner.Flags
    comptime TargetType = Self.Inner.TargetType
    comptime ContextType = Self.Inner.ContextType
    comptime AuxType = Self.Inner.AuxType
    comptime DecoratorType = Self.Inner.DecoratorType
    comptime IncludePathType = ConcatPath[
        Self.OuterInc, Self.Inner.IncludePathType
    ]
    comptime RoutePrefixType = ConcatPath[
        Self.OuterPrefix, Self.Inner.RoutePrefixType
    ]


# ---------------------------------------------------------------------------
# Arbitrary-depth, zero-magic-cap `ActionList` algebra
# ---------------------------------------------------------------------------


trait ActionList:
    comptime Count: Int

    @staticmethod
    def flat_types[
        OuterInc: PathList = EmptyPath,
        OuterPrefix: PathList = EmptyPath,
    ]() -> _MLIR.KGENParamListType[MerActionSpec]:
        ...


struct ActionEmpty(ActionList, Copyable, ImplicitlyCopyable, Movable):
    comptime Count: Int = 0

    @staticmethod
    def flat_types[
        OuterInc: PathList = EmptyPath,
        OuterPrefix: PathList = EmptyPath,
    ]() -> _MLIR.KGENParamListType[MerActionSpec]:
        return TypeList.Of[Trait=MerActionSpec]().values


comptime _ScopedActionAt[
    Values: _MLIR.KGENParamListType[MerActionSpec],
    OuterInc: PathList,
    OuterPrefix: PathList,
    idx: Int,
] = ScopedMerAction[TypeList[Values]()[idx], OuterInc, OuterPrefix]


struct ActionFlat[Values: _MLIR.KGENParamListType[MerActionSpec]](
    ActionList, Copyable, ImplicitlyCopyable, Movable
):
    """Pre-flattened `ActionList` produced once by `Configurator.commit()` for O(1) `flat_types()`."""

    comptime Count: Int = TypeList[Self.Values]().length

    @staticmethod
    def flat_types[
        OuterInc: PathList = EmptyPath,
        OuterPrefix: PathList = EmptyPath,
    ]() -> _MLIR.KGENParamListType[MerActionSpec]:
        comptime if OuterInc.Depth == 0 and OuterPrefix.Depth == 0:
            return Self.Values
        return TypeList.Tabulate[
            Trait=MerActionSpec,
            Self.Count,
            _ScopedActionAt[Self.Values, OuterInc, OuterPrefix, _],
        ]().values


comptime _ConcatActionMapper[
    A: _MLIR.KGENParamListType[MerActionSpec],
    B: _MLIR.KGENParamListType[MerActionSpec],
    idx: Int,
] = (
    TypeList[A]()[idx]
    if idx < TypeList[A]().length
    else TypeList[B]()[idx - TypeList[A]().length]
)


def _concat_actions[
    A: _MLIR.KGENParamListType[MerActionSpec],
    B: _MLIR.KGENParamListType[MerActionSpec],
]() -> _MLIR.KGENParamListType[MerActionSpec]:
    return TypeList.Tabulate[
        Trait=MerActionSpec,
        TypeList[A]().length + TypeList[B]().length,
        _ConcatActionMapper[A, B, _],
    ]().values


struct ActionAppend[Prev: ActionList, Act: MerActionSpec](
    ActionList, Copyable, ImplicitlyCopyable, Movable
):
    comptime Count: Int = Self.Prev.Count + 1

    @staticmethod
    def flat_types[
        OuterInc: PathList = EmptyPath,
        OuterPrefix: PathList = EmptyPath,
    ]() -> _MLIR.KGENParamListType[MerActionSpec]:
        comptime if OuterInc.Depth == 0 and OuterPrefix.Depth == 0:
            return _concat_actions[
                Self.Prev.flat_types[OuterInc, OuterPrefix](),
                TypeList.Of[Trait=MerActionSpec, Self.Act]().values,
            ]()
        return _concat_actions[
            Self.Prev.flat_types[OuterInc, OuterPrefix](),
            TypeList.Of[
                Trait=MerActionSpec,
                ScopedMerAction[Self.Act, OuterInc, OuterPrefix],
            ]().values,
        ]()


struct ActionInclude[
    Prev: ActionList,
    Included: ActionList,
    IncName: StaticString,
    Prefix: StaticString = StaticString(""),
](ActionList, Copyable, ImplicitlyCopyable, Movable):
    """Compose an included module's `ActionList` under `(includepath + IncName, route_prefix + Prefix)`.
    """

    comptime Count: Int = Self.Prev.Count + Self.Included.Count

    @staticmethod
    def flat_types[
        OuterInc: PathList = EmptyPath,
        OuterPrefix: PathList = EmptyPath,
    ]() -> _MLIR.KGENParamListType[MerActionSpec]:
        comptime NextInc = PushPath[OuterInc, Self.IncName]
        comptime NextPrefix = OptionalPushPath[OuterPrefix, Self.Prefix]
        return _concat_actions[
            Self.Prev.flat_types[OuterInc, OuterPrefix](),
            Self.Included.flat_types[NextInc, NextPrefix](),
        ]()


struct ActionPrefixScope[
    Prev: ActionList,
    Inner: ActionList,
    Prefix: StaticString,
](ActionList, Copyable, ImplicitlyCopyable, Movable):
    """Pyramid `route_prefix_context`: pushes `route_prefix` without changing `includepath`.
    """

    comptime Count: Int = Self.Prev.Count + Self.Inner.Count

    @staticmethod
    def flat_types[
        OuterInc: PathList = EmptyPath,
        OuterPrefix: PathList = EmptyPath,
    ]() -> _MLIR.KGENParamListType[MerActionSpec]:
        comptime NextPrefix = OptionalPushPath[OuterPrefix, Self.Prefix]
        return _concat_actions[
            Self.Prev.flat_types[OuterInc, OuterPrefix](),
            Self.Inner.flat_types[OuterInc, NextPrefix](),
        ]()
