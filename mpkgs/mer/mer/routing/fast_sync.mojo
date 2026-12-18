"""Tier-1 zero-spinlock `MerFastSyncRouter` bridging `mer` `fast_sync=True` routes,
`asgi.StaticRouteTable`, `asgi.AsgiQuickReply`, `effect_server_web.OutputCache`, and
`effect_server_web.EmbeddedViteAssets`.

Every hit settles in 1 FFI crossing (`ASGI_DONE_QUICK_REPLY`) with zero `RunDriver`,
zero `BlockingSpinLock`, and zero heap allocation; misses return `ASGI_PENDING` to fall
through seamlessly into the full Tier-2 `Effect[NoneType, MerError[E], R]` pipeline.
"""

from std.collections import Array
from std.ffi import c_size_t
from effect import RegionAllocator
from effect.core.capture import UnsafeAuditedCapture
from asgi import (
    ASGI_DONE_QUICK_REPLY,
    ASGI_METHOD_CONNECT,
    ASGI_METHOD_DELETE,
    ASGI_METHOD_GET,
    ASGI_METHOD_HEAD,
    ASGI_METHOD_OPTIONS,
    ASGI_METHOD_PATCH,
    ASGI_METHOD_POST,
    ASGI_METHOD_PUT,
    ASGI_METHOD_TRACE,
    ASGI_PENDING,
    ASGI_PROTOCOL_HTTP1_AND_HTTP2,
    AsgiBytes,
    AsgiQuickReply,
    AsgiScope,
    CAsgiHeaderPair,
    CAsgiQuickReply,
    CAsgiSlice,
    RouteEntry,
    StaticRouteTable,
)
from asgi.ffi import ASGI_QUICK_BODY_NONE, ASGI_QUICK_BODY_STATIC
from effect_server_web import (
    EmbeddedViteAssets,
    OutputCache,
    OutputPartition,
)
from ..config import (
    ACTION_ROUTE,
    ACT_FLAG_FAST_SYNC,
    ActionList,
    MerActionSpec,
    MerConfigSpec,
    PathList,
    PathSegmentSpec,
    resolve_conflicts,
    route_capture_count,
    validate_committed_config,
)
from .route_spec import effective_route_method_mask


# ---------------------------------------------------------------------------
# 1. Zero-Allocation Compile-Time Path & Method Match Helpers
# ---------------------------------------------------------------------------


@inline(.always)
def _slice_equals_bytes(
    ptr: Pointer[UInt8, ImmUnsafeUntrackedOrigin],
    offset: Int,
    expected: Span[mut=False, UInt8, _],
    exp_start: Int,
    exp_len: Int,
) -> Bool:
    for k in range(exp_len):
        if ptr[unsafe_offset=offset + k] != expected[exp_start + k]:
            return False
    return True


@inline(.always)
def _slice_equals_static[expected: StaticString](slice: CAsgiSlice) -> Bool:
    comptime expected_len = len(expected.as_bytes())
    if Int(slice.len) != expected_len:
        return False
    comptime if expected_len == 0:
        return True
    else:
        if slice.data == c_size_t(0):
            return False
        var ptr = Pointer[UInt8, ImmUnsafeUntrackedOrigin](
            unsafe_from_address=Int(slice.data)
        )
        var raw = expected.as_bytes()
        return _slice_equals_bytes(ptr, 0, raw, 0, expected_len)


@inline(.always)
def _slice_method_bit(method: CAsgiSlice) -> UInt32:
    """Zero-allocation `CAsgiSlice` HTTP method lookup returning `ASGI_METHOD_*` bit.
    """
    var n = Int(method.len)
    if n == 3:
        if _slice_equals_static["GET"](method):
            return ASGI_METHOD_GET
        if _slice_equals_static["PUT"](method):
            return ASGI_METHOD_PUT
    elif n == 4:
        if _slice_equals_static["POST"](method):
            return ASGI_METHOD_POST
        if _slice_equals_static["HEAD"](method):
            return ASGI_METHOD_HEAD
    elif n == 5:
        if _slice_equals_static["PATCH"](method):
            return ASGI_METHOD_PATCH
        if _slice_equals_static["TRACE"](method):
            return ASGI_METHOD_TRACE
    elif n == 6:
        if _slice_equals_static["DELETE"](method):
            return ASGI_METHOD_DELETE
    elif n == 7:
        if _slice_equals_static["OPTIONS"](method):
            return ASGI_METHOD_OPTIONS
        if _slice_equals_static["CONNECT"](method):
            return ASGI_METHOD_CONNECT
    return UInt32(0)


def _strip_leading_slash_start(s: StaticString) -> Int:
    var raw = s.as_bytes()
    var n = len(raw)
    var start = 0
    while start < n and raw[start] == UInt8(ord("/")):
        start += 1
    return start


def _strip_trailing_slash_end(s: StaticString, start: Int) -> Int:
    var raw = s.as_bytes()
    var end = len(raw)
    while end > start and raw[end - 1] == UInt8(ord("/")):
        end -= 1
    return end


def _is_empty_or_root_slash(s: StaticString) -> Bool:
    var raw = s.as_bytes()
    var n = len(raw)
    return n == 0 or (n == 1 and raw[0] == UInt8(ord("/")))


def _prefixed_pattern_total_len[
    Prefix: PathList, Pattern: StaticString
]() -> Int:
    """Compute exact normalized byte length of `(Prefix + Pattern)` at compile time.
    """
    comptime segs = TypeList[Trait=PathSegmentSpec, Prefix.segment_types()]()
    comptime if len(segs) == 0:
        return len(Pattern.as_bytes())
    var total = 0
    comptime for i in range(len(segs)):
        comptime s0 = _strip_leading_slash_start(segs[i].SegmentValue)
        comptime s1 = _strip_trailing_slash_end(segs[i].SegmentValue, s0)
        comptime seg_len = s1 - s0
        comptime if seg_len > 0:
            total += 1 + seg_len
    comptime pat_n = len(Pattern.as_bytes())
    comptime if _is_empty_or_root_slash(Pattern):
        if total == 0:
            return 1
        return total
    comptime pat_start = _strip_leading_slash_start(Pattern)
    return total + 1 + (pat_n - pat_start)


@inline(.always)
def _slice_matches_prefixed_pattern[
    Prefix: PathList, Pattern: StaticString
](slice: CAsgiSlice) -> Bool:
    """Zero-allocation compile-time specialized byte matcher for `(Prefix + Pattern)`.
    """
    comptime segs = TypeList[Trait=PathSegmentSpec, Prefix.segment_types()]()
    comptime if len(segs) == 0:
        return _slice_equals_static[Pattern](slice)

    comptime expected_len = _prefixed_pattern_total_len[Prefix, Pattern]()
    if Int(slice.len) != expected_len:
        return False
    if slice.data == c_size_t(0):
        return False
    var ptr = Pointer[UInt8, ImmUnsafeUntrackedOrigin](
        unsafe_from_address=Int(slice.data)
    )
    var pos = 0
    comptime for i in range(len(segs)):
        comptime sv = segs[i].SegmentValue
        comptime s0 = _strip_leading_slash_start(sv)
        comptime s1 = _strip_trailing_slash_end(sv, s0)
        comptime seg_len = s1 - s0
        comptime if seg_len > 0:
            if ptr[unsafe_offset=pos] != UInt8(ord("/")):
                return False
            pos += 1
            var seg_raw = sv.as_bytes()
            if not _slice_equals_bytes(ptr, pos, seg_raw, s0, seg_len):
                return False
            pos += seg_len

    comptime if _is_empty_or_root_slash(Pattern):
        if pos == 0:
            return ptr[unsafe_offset=0] == UInt8(ord("/"))
        return pos == expected_len
    comptime pat_n = len(Pattern.as_bytes())
    comptime pat_start = _strip_leading_slash_start(Pattern)
    comptime pat_rem = pat_n - pat_start
    if ptr[unsafe_offset=pos] != UInt8(ord("/")):
        return False
    pos += 1
    var pat_raw = Pattern.as_bytes()
    if not _slice_equals_bytes(ptr, pos, pat_raw, pat_start, pat_rem):
        return False
    return pos + pat_rem == expected_len


def _active_route_id_at[Actions: ActionList, TargetIdx: Int]() -> Int:
    """Return the exact 0-based active route index matching `MerUrlDispatcher.from_config`.
    """
    comptime flat = TypeList[Trait=MerActionSpec, Actions.flat_types()]()
    comptime resolved = resolve_conflicts[Actions]()
    var count = 0
    comptime for i in range(TargetIdx):
        comptime if flat[i].Kind == ACTION_ROUTE:
            comptime if resolved.is_active(i):
                count += 1
    return count


def count_fast_sync_routes[Cfg: MerConfigSpec]() -> Int:
    """Count active static routes in `Cfg` marked `fast_sync=True` at compile time.
    """
    comptime flat = TypeList[
        Trait=MerActionSpec, Cfg.ActionsType.flat_types()
    ]()
    comptime resolved = resolve_conflicts[Cfg.ActionsType]()
    var count = 0
    comptime for i in range(len(flat)):
        comptime if (
            flat[i].Kind == ACTION_ROUTE
            and (flat[i].Flags & ACT_FLAG_FAST_SYNC) != UInt32(0)
            and route_capture_count[flat[i].RoutePrefixType, flat[i].Pattern]()
            == 0
        ):
            comptime if resolved.is_active(i):
                count += 1
    return count


# ---------------------------------------------------------------------------
# 2. Zero-Allocation RFC 9110 `If-None-Match` ETag Matcher for Tier-1 Assets
# ---------------------------------------------------------------------------


def _strip_etag_span[
    o: ImmOrigin
](raw: Span[mut=False, UInt8, o]) -> Span[mut=False, UInt8, o]:
    var start = 0
    var end = len(raw)
    while start < end and (raw[start] == UInt8(32) or raw[start] == UInt8(9)):
        start += 1
    while end > start and (
        raw[end - 1] == UInt8(32) or raw[end - 1] == UInt8(9)
    ):
        end -= 1
    if (
        end - start >= 2
        and raw[start] == UInt8(ord("W"))
        and raw[start + 1] == UInt8(ord("/"))
    ):
        start += 2
    if (
        end - start >= 2
        and raw[start] == UInt8(ord('"'))
        and raw[end - 1] == UInt8(ord('"'))
    ):
        start += 1
        end -= 1
    return raw[start:end]


def _etag_spans_equal(
    a: Span[mut=False, UInt8, _], b: Span[mut=False, UInt8, _]
) -> Bool:
    var n = len(b)
    if len(a) != n:
        return False
    for i in range(n):
        if a[i] != b[i]:
            return False
    return True


def _etag_matches_if_none_match_bytes(
    inm_bytes: Span[mut=False, UInt8, _],
    etag_bytes: Span[mut=False, UInt8, _],
) -> Bool:
    """Zero-allocation RFC 9110 weak/strong `If-None-Match` comparison (supports lists & `*`).
    """
    var target = _strip_etag_span(etag_bytes)
    var n = len(inm_bytes)
    var pos = 0
    while pos < n:
        var seg_start = pos
        while pos < n and inm_bytes[pos] != UInt8(ord(",")):
            pos += 1
        var tok = _strip_etag_span(inm_bytes[seg_start:pos])
        if len(tok) == 1 and tok[0] == UInt8(ord("*")):
            return True
        if _etag_spans_equal(tok, target):
            return True
        if pos < n and inm_bytes[pos] == UInt8(ord(",")):
            pos += 1
    return False


# ---------------------------------------------------------------------------
# 3. Standalone Tier-1 Vite `.rodata` & `OutputCache` Helpers (0 Spinlocks)
# ---------------------------------------------------------------------------


def try_fast_sync_vite_asset[
    STATIC_DIR: StaticString,
    URL_PREFIX: StaticString = "/static/",
    protocols: UInt8 = ASGI_PROTOCOL_HTTP1_AND_HTTP2,
](
    assets: EmbeddedViteAssets[STATIC_DIR, URL_PREFIX],
    scope: AsgiScope,
    mut out: CAsgiQuickReply,
    serve_404_on_miss: Bool = False,
) -> Int32:
    """Serve compile-time `.rodata` `EmbeddedViteAssets` directly in Tier-1 (0 allocs, 0 copies).

    Returns `ASGI_DONE_QUICK_REPLY` on hit (200/304/405, or 404 when `serve_404_on_miss=True`),
    or `ASGI_PENDING` to fall through to Tier-2.
    """
    if not assets.matches_scope(scope):
        return ASGI_PENDING

    var is_get = scope.method_equals("GET")
    var is_head = scope.method_equals("HEAD")
    if not (is_get or is_head):
        return AsgiQuickReply.write_static_with_header[
            405,
            "text/plain; charset=utf-8",
            "allow",
            "GET, HEAD",
            protocols,
        ](out, "method not allowed")

    var found_opt = assets.lookup_slice(scope.header_view().path)
    guard case .some(asset) = found_opt else:
        if serve_404_on_miss:
            return AsgiQuickReply.write_static_with_header[
                404,
                "text/plain; charset=utf-8",
                "cache-control",
                "no-store",
                protocols,
            ](out, "asset not found")
        return ASGI_PENDING

    var cc = (
        assets.policy.immutable_cache_control if asset.is_immutable else assets.policy.logical_cache_control
    )
    var etag_bytes = asset.etag.as_bytes()
    var etag_slice = CAsgiSlice(
        c_size_t(Int(etag_bytes.unsafe_ptr())), c_size_t(len(etag_bytes))
    )
    var cc_slice = CAsgiSlice.from_static(cc)

    if case .some(inm_hdr) = scope.find_header("if-none-match"):
        var inm_bytes = inm_hdr.value_bytes()
        if len(inm_bytes) > 0 and _etag_matches_if_none_match_bytes(
            inm_bytes, etag_bytes
        ):
            out.status = UInt16(304)
            out.body_kind = ASGI_QUICK_BODY_NONE
            out.header_count = UInt8(2)
            out.headers[0] = CAsgiHeaderPair(
                CAsgiSlice.from_static("etag"), etag_slice
            )
            out.headers[1] = CAsgiHeaderPair(
                CAsgiSlice.from_static("cache-control"), cc_slice
            )
            return ASGI_DONE_QUICK_REPLY

    var ct_bytes = asset.content_type.as_bytes()
    out.status = UInt16(200)
    out.header_count = UInt8(3)
    out.headers[0] = CAsgiHeaderPair(
        CAsgiSlice.from_static("content-type"),
        CAsgiSlice(
            c_size_t(Int(ct_bytes.unsafe_ptr())), c_size_t(len(ct_bytes))
        ),
    )
    out.headers[1] = CAsgiHeaderPair(CAsgiSlice.from_static("etag"), etag_slice)
    out.headers[2] = CAsgiHeaderPair(
        CAsgiSlice.from_static("cache-control"), cc_slice
    )
    if is_head or len(asset.bytes) == 0:
        out.body_kind = ASGI_QUICK_BODY_NONE
    else:
        out.body_kind = ASGI_QUICK_BODY_STATIC
        out.static_body = CAsgiSlice(
            c_size_t(Int(asset.bytes.unsafe_ptr())), c_size_t(len(asset.bytes))
        )
    return ASGI_DONE_QUICK_REPLY


def try_fast_sync_output_cache[
    content_type: StaticString = "text/html; charset=utf-8",
    protocols: UInt8 = ASGI_PROTOCOL_HTTP1_AND_HTTP2,
](
    cache: OutputCache,
    scope: AsgiScope,
    mut out: CAsgiQuickReply,
    partition: OutputPartition,
    payload_allocator: RegionAllocator,
    gate_allowed: Bool,
    authenticated: Bool,
    now_ms: Int64,
) -> Int32:
    """Attempt a Tier-1 immutable-snapshot `OutputCache` hit into `out` (`ASGI_PENDING` on miss).
    """
    if not scope.is_http():
        return ASGI_PENDING
    try:
        var maybe_done = cache.lookup_fast_sync[content_type, protocols](
            scope,
            out,
            partition,
            payload_allocator,
            gate_allowed,
            authenticated,
            now_ms,
        )
        if case .some(status) = maybe_done:
            return status
    except:
        return ASGI_PENDING
    return ASGI_PENDING


# ---------------------------------------------------------------------------
# 4. Tier-1 Zero-Spinlock `MerFastSyncRouter`
# ---------------------------------------------------------------------------


struct MerFastSyncRouter[
    Cfg: MerConfigSpec,
    protocols: UInt8 = ASGI_PROTOCOL_HTTP1_AND_HTTP2,
](Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture):
    """Compile-time specialized Tier-1 `fast_sync` router for `@mpkgs/mer`.

    Unrolls active static `fast_sync=True` routes from `Cfg` into zero-allocation byte
    comparisons and bridges `StaticRouteTable`, `AsgiQuickReply`, `OutputCache`, and
    `EmbeddedViteAssets` with zero FFI spinlocks and zero heap allocations on hit.
    """

    comptime FastSyncRouteCount: Int = count_fast_sync_routes[Self.Cfg]()

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        validate_committed_config[
            Self.Cfg.ActionsType, Self.Cfg.ExtensionsMask
        ]()

    @staticmethod
    def fast_sync_route_count() -> Int:
        return Self.FastSyncRouteCount

    @staticmethod
    def has_fast_sync_routes() -> Bool:
        return Self.FastSyncRouteCount > 0

    @staticmethod
    def dispatch_route(scope: AsgiScope) -> Int:
        """Unrolled zero-allocation matcher over active static `fast_sync=True` routes in `Cfg`.

        Returns the 0-based `route_id` matching `MerUrlDispatcher.from_config[Cfg]()` on hit,
        or `-1` to fall through to Tier-2.
        """
        _ = Self()
        if not scope.is_http():
            return -1
        comptime if Self.FastSyncRouteCount == 0:
            return -1
        else:
            var view = scope.header_view()
            var req_method_bit = _slice_method_bit(view.method)
            if req_method_bit == UInt32(0):
                return -1
            var path_slice = view.path
            comptime flat = TypeList[
                Trait=MerActionSpec, Self.Cfg.ActionsType.flat_types()
            ]()
            comptime resolved = resolve_conflicts[Self.Cfg.ActionsType]()
            comptime for i in range(len(flat)):
                comptime if (
                    flat[i].Kind == ACTION_ROUTE
                    and (flat[i].Flags & ACT_FLAG_FAST_SYNC) != UInt32(0)
                    and route_capture_count[
                        flat[i].RoutePrefixType, flat[i].Pattern
                    ]()
                    == 0
                ):
                    comptime if resolved.is_active(i):
                        comptime eff_mask = effective_route_method_mask(
                            flat[i].MethodMask
                        )
                        comptime rid = _active_route_id_at[
                            Self.Cfg.ActionsType, i
                        ]()
                        if (req_method_bit & eff_mask) != UInt32(0):
                            if _slice_matches_prefixed_pattern[
                                flat[i].RoutePrefixType, flat[i].Pattern
                            ](path_slice):
                                return rid
            return -1

    @staticmethod
    def dispatch_static_table[
        N: Int, routes: Array[RouteEntry, N]
    ](scope: AsgiScope) -> Int:
        """Delegate zero-allocation exact matching to `asgi.StaticRouteTable[N, routes]`.
        """
        return StaticRouteTable[N, routes].dispatch(scope)

    @staticmethod
    def reply_static[
        status: Int,
        content_type: StaticString,
    ](mut out: CAsgiQuickReply, body: StaticString) -> Int32:
        """Write a compile-time-validated static body reply (`ASGI_DONE_QUICK_REPLY`).
        """
        return AsgiQuickReply.write_static[
            status, content_type, Self.protocols
        ](out, body)

    @staticmethod
    def reply_static_with_header[
        status: Int,
        content_type: StaticString,
        extra_name: StaticString,
        extra_value: StaticString,
    ](mut out: CAsgiQuickReply, body: StaticString) -> Int32:
        """Write a compile-time-validated static body reply with one extra header.
        """
        return AsgiQuickReply.write_static_with_header[
            status, content_type, extra_name, extra_value, Self.protocols
        ](out, body)

    @staticmethod
    def reply_bytes[
        status: Int,
        content_type: StaticString,
    ](mut out: CAsgiQuickReply, var body: AsgiBytes) -> Int32:
        """Transfer zero-copy `AsgiBytes` directly into `CAsgiQuickReply`."""
        return AsgiQuickReply.write_bytes[status, content_type, Self.protocols](
            out, body^
        )

    @staticmethod
    def reply_empty[status: Int](mut out: CAsgiQuickReply) -> Int32:
        """Write a compile-time-validated empty HTTP reply (e.g. `204`, `304`).
        """
        return AsgiQuickReply.write_empty[status](out)

    @staticmethod
    def try_serve_vite_asset[
        STATIC_DIR: StaticString,
        URL_PREFIX: StaticString = "/static/",
    ](
        assets: EmbeddedViteAssets[STATIC_DIR, URL_PREFIX],
        scope: AsgiScope,
        mut out: CAsgiQuickReply,
        serve_404_on_miss: Bool = False,
    ) -> Int32:
        """Serve a matched compile-time `.rodata` Vite asset in 1 FFI crossing (0 allocs).
        """
        return try_fast_sync_vite_asset[STATIC_DIR, URL_PREFIX, Self.protocols](
            assets, scope, out, serve_404_on_miss=serve_404_on_miss
        )

    @staticmethod
    def try_serve_output_cache[
        content_type: StaticString = "text/html; charset=utf-8"
    ](
        cache: OutputCache,
        scope: AsgiScope,
        mut out: CAsgiQuickReply,
        partition: OutputPartition,
        payload_allocator: RegionAllocator,
        gate_allowed: Bool,
        authenticated: Bool,
        now_ms: Int64,
    ) -> Int32:
        """Serve a Tier-1 `OutputCache` snapshot hit into `out` (`ASGI_PENDING` on miss).
        """
        return try_fast_sync_output_cache[content_type, Self.protocols](
            cache,
            scope,
            out,
            partition,
            payload_allocator,
            gate_allowed,
            authenticated,
            now_ms,
        )

    @staticmethod
    def fallthrough() -> Int32:
        """Explicitly defer this request to the Tier-2 `Effect` application."""
        return ASGI_PENDING
