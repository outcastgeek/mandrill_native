"""Reusable, effectful compile-time embedded Vite static asset serving (`Effect[NoneType, E, R]`).

Inspired by `ServeEmbeddedViteContent` + `ManifestFS` + `NoDirFS` + `CacheMiddleware`:
- Vite owns bundling, minification, content hashing, and `manifest.json`.
- `native_build/vite_assets.zig` embeds Vite's built `public/static/` bytes verbatim into `.rodata`
  and emits a compile-time `asset_url["..."]()` resolver from Vite's `manifest.json`.
- `EmbeddedViteAssets[LookupSymbol]` serves `GET` / `HEAD` requests directly from `.rodata`
  as a zero-copy, zero-allocation `Effect[NoneType, E, R]` (`ASGI_BYTES_STATIC`), supporting:
  - Both Vite-hashed output URLs (`Cache-Control: public, max-age=31536000, immutable`) and
    logical manifest source URLs (`Cache-Control: public, max-age=3600`)
  - Directory traversal (`..`, `\\`, NUL) and directory listing rejection (`404 Not Found`)
  - Conditional `If-None-Match` -> `304 Not Modified` (empty body, exact `ETag` + `Cache-Control`)
  - Method enforcement (`GET`/`HEAD` only -> `405 Method Not Allowed` with `Allow: GET, HEAD`)
"""

from std.collections.string import StringSpan
from std.ffi import c_size_t, external_call
from effect import Effect, EffectConstruction, MemoryError
from effect.core.capture import UnsafeAuditedCapture
from asgi import (
    ASGI_BYTES_STATIC,
    AsgiBytes,
    AsgiError,
    AsgiScope,
    CAsgiSlice,
    HasAsgiRequest,
    HeaderBuf,
    asgi_send_http_complete,
)
from ._http_util import etag_matches_str, rodata_str_span


@fieldwise_init
struct ViteAssetPolicy(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Caller-explicit HTTP prefix and caching policy for embedded Vite assets (zero library defaults).
    """

    var url_prefix: StaticString
    var logical_cache_control: StaticString
    var immutable_cache_control: StaticString

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


@fieldwise_init
struct EmbeddedViteAsset(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Zero-copy `.rodata` descriptor for one embedded Vite-built static file.
    """

    var data_addr: c_size_t
    var data_len: Int
    var content_type_addr: c_size_t
    var content_type_len: Int
    var etag_addr: c_size_t
    var etag_len: Int
    var is_immutable: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def content_type(self) -> StringSpan[ImmUntrackedOrigin]:
        return rodata_str_span(self.content_type_addr, self.content_type_len)

    def etag(self) -> StringSpan[ImmUntrackedOrigin]:
        return rodata_str_span(self.etag_addr, self.etag_len)

    def as_static_asgi_bytes(self) -> AsgiBytes:
        """Wrap `.rodata` bytes zero-copy (`ASGI_BYTES_STATIC`, 0 copies, 0 heap allocs).
        """
        if self.data_len <= 0 or self.data_addr == c_size_t(0):
            return AsgiBytes.empty()
        return AsgiBytes(
            kind=ASGI_BYTES_STATIC,
            data=self.data_addr,
            length=self.data_len,
            handle=c_size_t(0),
        )


struct EmbeddedViteAssets[
    LookupSymbol: StaticString = "effect_web_vite_asset_lookup"
](Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture):
    """Effectful compile-time embedded Vite static asset server bound to `LookupSymbol`.
    """

    var policy: ViteAssetPolicy

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, policy: ViteAssetPolicy):
        self.policy = policy

    def matches_scope(self, scope: AsgiScope) -> Bool:
        """Return True when the incoming HTTP request targets this asset prefix.
        """
        if not scope.is_http():
            return False
        return scope.path_starts_with(self.policy.url_prefix)

    def lookup_slice(self, path: CAsgiSlice) -> Optional[EmbeddedViteAsset]:
        """Look up an embedded Vite asset directly from a borrowed `CAsgiSlice` (0 copies).
        """
        if path.data == c_size_t(0) or path.len == c_size_t(0):
            return None
        var data_addr = c_size_t(0)
        var data_len = c_size_t(0)
        var ct_addr = c_size_t(0)
        var ct_len = c_size_t(0)
        var etag_addr = c_size_t(0)
        var etag_len = c_size_t(0)
        var immutable = Int32(0)
        var found = external_call[Self.LookupSymbol, Int32](
            path.data,
            path.len,
            Pointer(to=data_addr),
            Pointer(to=data_len),
            Pointer(to=ct_addr),
            Pointer(to=ct_len),
            Pointer(to=etag_addr),
            Pointer(to=etag_len),
            Pointer(to=immutable),
        )
        if found == Int32(0):
            return None
        return EmbeddedViteAsset(
            data_addr=data_addr,
            data_len=Int(data_len),
            content_type_addr=ct_addr,
            content_type_len=Int(ct_len),
            etag_addr=etag_addr,
            etag_len=Int(etag_len),
            is_immutable=immutable != Int32(0),
        )

    def lookup(self, path: StringSpan) -> Optional[EmbeddedViteAsset]:
        """Look up an embedded Vite asset by hashed URL or logical manifest source URL.
        """
        var raw = path.as_bytes()
        if len(raw) == 0:
            return None
        return self.lookup_slice(
            CAsgiSlice(c_size_t(Int(raw.unsafe_ptr())), c_size_t(len(raw)))
        )

    def serve_effect[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        map_err: def(AsgiError) thin -> E,
    ](
        self,
        c: EffectConstruction[E, R],
        scope: AsgiScope,
    ) -> Effect[
        NoneType, E, R
    ]:
        """Serve a matched `/static/*` request as a zero-copy `Effect[NoneType, E, R]`.
        """
        var is_get = scope.method_equals("GET")
        var is_head = scope.method_equals("HEAD")
        if not (is_get or is_head):
            var allow_hdrs = HeaderBuf[2]()
            _ = allow_hdrs.push_static["allow", "GET, HEAD"]()
            _ = allow_hdrs.push_static[
                "content-type", "text/plain; charset=utf-8"
            ]()
            return asgi_send_http_complete[E, R, 2](
                c,
                map_err,
                UInt16(405),
                allow_hdrs,
                AsgiBytes.from_static("method not allowed"),
            )

        var found_opt = self.lookup_slice(scope.header_view().path)
        guard case .some(asset) = found_opt else:
            var miss_hdrs = HeaderBuf[2]()
            _ = miss_hdrs.push_static[
                "content-type", "text/plain; charset=utf-8"
            ]()
            _ = miss_hdrs.push_static["cache-control", "no-store"]()
            return asgi_send_http_complete[E, R, 2](
                c,
                map_err,
                UInt16(404),
                miss_hdrs,
                AsgiBytes.from_static("asset not found"),
            )
        var cc = (
            self.policy.immutable_cache_control if asset.is_immutable else self.policy.logical_cache_control
        )
        var etag_span = asset.etag()
        var etag_slice = CAsgiSlice(asset.etag_addr, c_size_t(asset.etag_len))
        var cc_slice = CAsgiSlice.from_static(cc)
        var inm_opt = scope.find_header("if-none-match")
        if case .some(inm_hdr) = inm_opt:
            var inm_bytes = inm_hdr.value_bytes()
            if len(inm_bytes) > 0 and etag_matches_str(
                StringSpan(unsafe_from_utf8=inm_bytes), etag_span
            ):
                var not_mod_hdrs = HeaderBuf[2]()
                _ = not_mod_hdrs.push_raw(
                    CAsgiSlice.from_static("etag"), etag_slice
                )
                _ = not_mod_hdrs.push_raw(
                    CAsgiSlice.from_static("cache-control"), cc_slice
                )
                return asgi_send_http_complete[E, R, 2](
                    c,
                    map_err,
                    UInt16(304),
                    not_mod_hdrs,
                    AsgiBytes.empty(),
                )

        var ok_hdrs = HeaderBuf[3]()
        _ = ok_hdrs.push_raw(
            CAsgiSlice.from_static("content-type"),
            CAsgiSlice(
                asset.content_type_addr, c_size_t(asset.content_type_len)
            ),
        )
        _ = ok_hdrs.push_raw(CAsgiSlice.from_static("etag"), etag_slice)
        _ = ok_hdrs.push_raw(CAsgiSlice.from_static("cache-control"), cc_slice)
        var body = (
            AsgiBytes.empty() if is_head else asset.as_static_asgi_bytes()
        )
        return asgi_send_http_complete[E, R, 3](
            c,
            map_err,
            UInt16(200),
            ok_hdrs,
            body^,
        )
