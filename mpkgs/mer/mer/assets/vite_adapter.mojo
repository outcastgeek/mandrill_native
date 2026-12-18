"""Compile-time Vite manifest verification (Proof #18) and Tier-1 / Tier-2 serving
bridges over `effect_server_web.EmbeddedViteAssets` for `@mpkgs/mer`.

- `ViteManifestEntry` & `ViteAssetManifest[N, entries]` enforce compile-time asset
  existence (`has_asset`, `url_for`, `static_url`) via `comptime assert` so references to
  missing Vite manifest paths fail compilation immediately.
- `serve_vite_fast_sync` delegates directly to `mer.routing.try_fast_sync_vite_asset`
  for 1-FFI, zero-spinlock, zero-copy `.rodata` Tier-1 responses (`CAsgiQuickReply`).
- `serve_vite_response` serves `EmbeddedViteAssets` into `MerResponse` (zero-copy
  `ASGI_BYTES_STATIC`, `GET`/`HEAD`, RFC 9110 `If-None-Match` -> `304`, `Cache-Control`,
  `ETag`, `Content-Type`, and `405 Method Not Allowed` with `Allow: GET, HEAD`).
"""

from std.collections import Array
from std.collections.string import StringSpan
from effect import Effect, EffectConstruction
from effect.core.capture import UnsafeAuditedCapture
from asgi import (
    ASGI_DONE_QUICK_REPLY,
    ASGI_PROTOCOL_HTTP1_AND_HTTP2,
    AsgiBytes,
    AsgiError,
    AsgiScope,
    CAsgiQuickReply,
    HasAsgiRequest,
)
from effect_server_web import (
    EmbeddedViteAssets,
    StaticAssetView,
    ViteAssetPolicy,
)
from ..config import static_str_eq
from ..http import MER_CT_TEXT_PLAIN, MerError, MerRequest, MerResponse
from ..routing import application_url, try_fast_sync_vite_asset
from .cache_buster import ManifestCacheBuster


# ---------------------------------------------------------------------------
# Internal Compile-Time Manifest & RFC 9110 ETag Helpers
# ---------------------------------------------------------------------------


def _is_safe_manifest_static_path(path: StaticString) -> Bool:
    """Validate a compile-time Vite manifest path: non-empty, no NUL/CR/LF/`\\`, no `..` segment.
    """
    var raw = path.as_bytes()
    var n = len(raw)
    if n == 0:
        return False
    var seg_start = 0
    for i in range(n + 1):
        if i == n or raw[i] == UInt8(ord("/")):
            var seg_len = i - seg_start
            if (
                seg_len == 2
                and raw[seg_start] == UInt8(ord("."))
                and raw[seg_start + 1] == UInt8(ord("."))
            ):
                return False
            seg_start = i + 1
        else:
            var b = raw[i]
            if (
                b == UInt8(0)
                or b == UInt8(10)
                or b == UInt8(13)
                or b == UInt8(ord("\\"))
            ):
                return False
    return True


def _manifest_entries_valid[
    N: Int
](entries: Array[ViteManifestEntry, N]) -> Bool:
    for i in range(N):
        if not _is_safe_manifest_static_path(entries[i].logical_path):
            return False
        if not _is_safe_manifest_static_path(entries[i].url_path):
            return False
    return True


def _manifest_has_no_duplicates[
    N: Int
](entries: Array[ViteManifestEntry, N]) -> Bool:
    for i in range(N):
        for j in range(i + 1, N):
            if static_str_eq(entries[i].logical_path, entries[j].logical_path):
                return False
    return True


def _manifest_has_asset[
    N: Int
](entries: Array[ViteManifestEntry, N], logical_path: StaticString) -> Bool:
    for i in range(N):
        if static_str_eq(entries[i].logical_path, logical_path):
            return True
    return False


def _manifest_url_for[
    N: Int
](
    entries: Array[ViteManifestEntry, N], logical_path: StaticString
) -> StaticString:
    for i in range(N):
        if static_str_eq(entries[i].logical_path, logical_path):
            return entries[i].url_path
    return StaticString("")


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


def _bytes_eq_static(
    raw: Span[mut=False, UInt8, _], expected: StaticString
) -> Bool:
    var eb = expected.as_bytes()
    var en = len(eb)
    if len(raw) != en:
        return False
    for i in range(en):
        if raw[i] != eb[i]:
            return False
    return True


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


def _etag_matches_if_none_match(
    inm_bytes: Span[mut=False, UInt8, _], etag_bytes: Span[mut=False, UInt8, _]
) -> Bool:
    """RFC 9110 weak/strong `If-None-Match` list comparison (supports comma lists and `*`).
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
# 1. Compile-Time Verified Vite Asset Manifest (Proof #18)
# ---------------------------------------------------------------------------


@fieldwise_init
struct ViteManifestEntry(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """Compile-time `(logical_path -> hashed url_path)` entry in a Vite asset manifest.
    """

    var logical_path: StaticString
    var url_path: StaticString

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __eq__(self, other: Self) -> Bool:
        return static_str_eq(
            self.logical_path, other.logical_path
        ) and static_str_eq(self.url_path, other.url_path)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.logical_path, " -> ", self.url_path)

    def write_repr_to(self, mut writer: Some[Writer]):
        writer.write(
            "ViteManifestEntry(logical_path=",
            self.logical_path,
            ", url_path=",
            self.url_path,
            ")",
        )


struct ViteAssetManifest[N: Int, entries: Array[ViteManifestEntry, N]](
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Compile-time verified Vite asset manifest enforcing Proof #18 (`comptime assert`).

    Any call to `url_for[LogicalPath]()`, `static_path[LogicalPath]()`, or
    `static_url[LogicalPath](req)` for an asset absent from `entries` fails compilation.
    """

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        comptime assert _manifest_entries_valid[Self.N](Self.entries), (
            "StaticAssetError: Vite manifest contains an empty or unsafe asset"
            " entry"
        )
        comptime assert _manifest_has_no_duplicates[Self.N](Self.entries), (
            "StaticAssetError: Vite manifest contains duplicate logical asset"
            " paths"
        )

    @staticmethod
    def entry_count() -> Int:
        _ = Self()
        return Self.N

    @staticmethod
    def has_asset[LogicalPath: StaticString]() -> Bool:
        """Pure `comptime` membership query for `LogicalPath` in this Vite manifest.
        """
        return comptime (_manifest_has_asset[Self.N](Self.entries, LogicalPath))

    @staticmethod
    def url_for[LogicalPath: StaticString]() -> StaticString:
        """Resolve `LogicalPath` to its hashed Vite URL path at compile time (fails compilation if absent).
        """
        _ = Self()
        comptime assert Self.has_asset[LogicalPath](), (
            "StaticAssetError: asset path is absent from compile-time Vite"
            " manifest"
        )
        comptime resolved = _manifest_url_for[Self.N](Self.entries, LogicalPath)
        return resolved

    @staticmethod
    def static_path[LogicalPath: StaticString]() -> String:
        """Return the compile-time verified hashed Vite asset URL path as an owned `String`.
        """
        return String(Self.url_for[LogicalPath]())

    @staticmethod
    def static_url[LogicalPath: StaticString](req: MerRequest) -> String:
        """Generate an absolute URL for compile-time verified `LogicalPath` (fails compilation if absent).
        """
        var resolved_path = Self.url_for[LogicalPath]()
        var pb = resolved_path.as_bytes()
        if (
            _bytes_starts_with_static(pb, StaticString("https://"))
            or _bytes_starts_with_static(pb, StaticString("http://"))
            or _bytes_starts_with_static(pb, StaticString("//"))
        ):
            return String(resolved_path)
        var base = application_url(req)
        if len(pb) > 0 and pb[0] != UInt8(ord("/")):
            return base + String("/") + String(resolved_path)
        return base + String(resolved_path)

    @staticmethod
    def lookup_runtime(logical_path: String) -> Optional[StaticString]:
        """Zero-allocation runtime lookup over the compile-time manifest entries.
        """
        _ = Self()
        var target = logical_path.as_bytes()
        comptime for i in range(Self.N):
            comptime entry = Self.entries[i]
            if _bytes_eq_static(target, entry.logical_path):
                return entry.url_path
        return None

    @staticmethod
    def to_manifest_cache_buster(
        url_prefix: String = String(""),
    ) -> ManifestCacheBuster:
        """Materialize this compile-time manifest into a runtime `ManifestCacheBuster`.
        """
        _ = Self()
        var pairs = List[Tuple[String, String]](capacity=Self.N)
        comptime for i in range(Self.N):
            comptime entry = Self.entries[i]
            pairs.append((String(entry.logical_path), String(entry.url_path)))
        return ManifestCacheBuster(pairs^, url_prefix=url_prefix)


# ---------------------------------------------------------------------------
# 2. Tier-1 Zero-Spinlock `.rodata` Serving Bridge (`serve_vite_fast_sync`)
# ---------------------------------------------------------------------------


def serve_vite_fast_sync[
    STATIC_DIR: StaticString,
    URL_PREFIX: StaticString = "/static/",
    protocols: UInt8 = ASGI_PROTOCOL_HTTP1_AND_HTTP2,
](
    scope: AsgiScope,
    assets: EmbeddedViteAssets[STATIC_DIR, URL_PREFIX],
    policy: ViteAssetPolicy,
    *,
    serve_404_on_miss: Bool = False,
) -> Optional[CAsgiQuickReply]:
    """Attempt Tier-1 zero-spinlock `.rodata` Vite serving, returning `CAsgiQuickReply` on hit
    (200/304/405, or 404 when `serve_404_on_miss=True`) or `None` to fall through to Tier-2.
    """
    _ = assets
    var effective = EmbeddedViteAssets[STATIC_DIR, URL_PREFIX](policy)
    var reply = CAsgiQuickReply.empty()
    var status = try_fast_sync_vite_asset[STATIC_DIR, URL_PREFIX, protocols](
        effective, scope, reply, serve_404_on_miss=serve_404_on_miss
    )
    if status == ASGI_DONE_QUICK_REPLY:
        return reply^
    return None


def serve_vite_fast_sync[
    STATIC_DIR: StaticString,
    URL_PREFIX: StaticString = "/static/",
    protocols: UInt8 = ASGI_PROTOCOL_HTTP1_AND_HTTP2,
](
    scope: AsgiScope,
    assets: EmbeddedViteAssets[STATIC_DIR, URL_PREFIX],
    *,
    serve_404_on_miss: Bool = False,
) -> Optional[CAsgiQuickReply]:
    """Overload of `serve_vite_fast_sync` reusing `assets.policy` directly."""
    return serve_vite_fast_sync[STATIC_DIR, URL_PREFIX, protocols](
        scope, assets, assets.policy, serve_404_on_miss=serve_404_on_miss
    )


def serve_vite_fast_sync_into[
    STATIC_DIR: StaticString,
    URL_PREFIX: StaticString = "/static/",
    protocols: UInt8 = ASGI_PROTOCOL_HTTP1_AND_HTTP2,
](
    scope: AsgiScope,
    assets: EmbeddedViteAssets[STATIC_DIR, URL_PREFIX],
    policy: ViteAssetPolicy,
    mut out: CAsgiQuickReply,
    *,
    serve_404_on_miss: Bool = False,
) -> Int32:
    """In-place Tier-1 zero-spinlock `.rodata` Vite serving directly into caller's `CAsgiQuickReply`.
    """
    _ = assets
    var effective = EmbeddedViteAssets[STATIC_DIR, URL_PREFIX](policy)
    return try_fast_sync_vite_asset[STATIC_DIR, URL_PREFIX, protocols](
        effective, scope, out, serve_404_on_miss=serve_404_on_miss
    )


# ---------------------------------------------------------------------------
# 3. Tier-2 `MerResponse` & `Effect` Vite Serving Bridges
# ---------------------------------------------------------------------------


def serve_vite_response[
    STATIC_DIR: StaticString,
    URL_PREFIX: StaticString = "/static/",
](
    req: MerRequest,
    assets: EmbeddedViteAssets[STATIC_DIR, URL_PREFIX],
    policy: ViteAssetPolicy,
    *,
    serve_404_on_miss: Bool = False,
) raises MerError[NoneType] -> Optional[MerResponse]:
    """Serve an embedded `.rodata` Vite asset into a zero-copy `MerResponse`.

    Handles:
    - Prefix matching against `policy.url_prefix` (returns `None` when outside prefix)
    - Method enforcement (`GET`/`HEAD` only -> `405 Method Not Allowed` with `Allow: GET, HEAD`)
    - Conditional `If-None-Match` -> `304 Not Modified` with exact `ETag` & `Cache-Control`
    - `200 OK` with zero-copy `ASGI_BYTES_STATIC` body (`GET`) or empty body (`HEAD`),
      `Content-Type`, `ETag`, and immutable/logical `Cache-Control` from `policy`.
    """
    if len(policy.url_prefix.as_bytes()) == 0:
        raise MerError[NoneType].config(
            String("ViteAssetPolicy.url_prefix must be non-empty")
        )
    if case .some(sc) = req.scope():
        if not sc.is_http():
            return None

    var req_path = req.path()
    if not _bytes_starts_with_static(req_path.as_bytes(), policy.url_prefix):
        return None

    var method = req.method()
    var is_get = _bytes_eq_static(method.as_bytes(), StaticString("GET"))
    var is_head = _bytes_eq_static(method.as_bytes(), StaticString("HEAD"))
    if not (is_get or is_head):
        return MerResponse.text(
            String("method not allowed"),
            status_code=UInt16(405),
            content_type=String(MER_CT_TEXT_PLAIN),
        ).set_header(String("allow"), String("GET, HEAD"))

    var found_opt: Optional[StaticAssetView]
    if case .some(sc) = req.scope():
        found_opt = assets.lookup_slice(sc.header_view().path)
    else:
        found_opt = assets.lookup(StringSpan(req_path))

    guard case .some(asset) = found_opt else:
        if serve_404_on_miss:
            return MerResponse.text(
                String("asset not found"),
                status_code=UInt16(404),
                content_type=String(MER_CT_TEXT_PLAIN),
            ).with_cache_control(String("no-store"))
        return None

    var cc = (
        policy.immutable_cache_control if asset.is_immutable else policy.logical_cache_control
    )
    var etag_span = asset.etag
    var etag_str = String(etag_span)
    var cc_str = String(cc)

    var inm_opt = req.if_none_match()
    if case .some(ref inm_val) = inm_opt:
        var inm_bytes = inm_val.as_bytes()
        if len(inm_bytes) > 0 and _etag_matches_if_none_match(
            inm_bytes, etag_span.as_bytes()
        ):
            return (
                MerResponse.empty(UInt16(304))
                .with_etag(etag_str)
                .with_cache_control(cc_str)
            )

    var ct_str = String(asset.content_type)
    var body = AsgiBytes.empty() if is_head else asset.as_static_asgi_bytes()
    return (
        MerResponse.bytes(body^, content_type=ct_str, status_code=UInt16(200))
        .with_etag(etag_str)
        .with_cache_control(cc_str)
    )


def serve_vite_response[
    STATIC_DIR: StaticString,
    URL_PREFIX: StaticString = "/static/",
](
    req: MerRequest,
    assets: EmbeddedViteAssets[STATIC_DIR, URL_PREFIX],
    *,
    serve_404_on_miss: Bool = False,
) raises MerError[NoneType] -> Optional[MerResponse]:
    """Overload of `serve_vite_response` reusing `assets.policy` directly."""
    return serve_vite_response[STATIC_DIR, URL_PREFIX](
        req, assets, assets.policy, serve_404_on_miss=serve_404_on_miss
    )


def serve_vite_effect[
    STATIC_DIR: StaticString,
    URL_PREFIX: StaticString,
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
    map_err: def(AsgiError) thin -> E,
](
    c: EffectConstruction[E, R],
    scope: AsgiScope,
    assets: EmbeddedViteAssets[STATIC_DIR, URL_PREFIX],
) -> Effect[NoneType, E, R]:
    """Delegate zero-copy `.rodata` Vite serving directly to `EmbeddedViteAssets.serve_effect`.
    """
    return assets.serve_effect[E, R, map_err](c, scope)
