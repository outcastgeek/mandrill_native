"""Pure-Mojo `comptime` embedded Vite static assets backed by `--interpreter-libs` + `global_constant()`.

ZERO Zig production codegen, ZERO C `.rodata` symbol shims, ZERO runtime heap allocations:
- `EmbeddedViteAssets[STATIC_DIR, URL_PREFIX = "/static/"]` queries Vite's `manifest.json`
  and static asset directory strictly at `mojo build` `comptime` via
  `mandrill_comptime_vite_resolve_url_v1` and `mandrill_comptime_vite_read_asset_v1`.
- `asset_url[logical_key]()` resolves hashed URLs at compile time and fails `mojo build`
  immediately via `comptime assert` on missing/corrupt manifests or unknown logical keys.
- All physical static files (excluding `manifest.json`) and logical manifest aliases are
  packed into flat `.rodata` arrays materialized via `std.builtin.globals.global_constant`
  and served zero-copy via `StaticAssetView` (`ImmStaticOrigin` spans) and `ASGI_BYTES_STATIC`.
"""

from std.builtin.globals import global_constant
from std.collections import Array
from std.collections.string import StringSpan
from std.ffi import c_size_t, external_call
from effect import Effect, EffectConstruction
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
from ._http_util import etag_matches_str

# Error codes matching `crates/mandrill_comptime/src/vite.rs`.
comptime _VITE_ERR_MISSING_FILE = Int64(-1)
comptime _VITE_ERR_BAD_JSON = Int64(-2)
comptime _VITE_ERR_MISSING_KEY = Int64(-3)
comptime _VITE_ERR_BUFFER_TOO_SMALL = Int64(-4)
comptime _VITE_ERR_INVALID_ARGS = Int64(-5)

# Query `kind` selectors matching `crates/mandrill_comptime/src/vite.rs`.
comptime _VITE_KIND_COUNT = UInt64(0)
comptime _VITE_KIND_URL_PATH = UInt64(1)
comptime _VITE_KIND_CONTENT_TYPE = UInt64(2)
comptime _VITE_KIND_RAW_BYTES = UInt64(3)
comptime _VITE_KIND_IS_IMMUTABLE = UInt64(4)
comptime _VITE_KIND_TOTAL_RAW_BYTES = UInt64(5)
comptime _VITE_KIND_TOTAL_URL_BYTES = UInt64(6)
comptime _VITE_KIND_TOTAL_MIME_BYTES = UInt64(7)
comptime _VITE_KIND_ETAG = UInt64(8)

# Deterministic strong quoted 64-bit FNV-1a ETag: `"` + 16 lowercase hex digits + `"` = 18 bytes.
comptime _VITE_ETAG_BYTES = 18
# 256-byte SIMD vector chunk width for dense `.rodata` asset embedding via `global_constant()`.
# Avoids O(N) scalar MLIR attribute materialization on multi-hundred-KB static bundles (~200x faster).
comptime _VITE_BLOB_CHUNK_BYTES = 256


def _vite_error_reason(rc: Int64) -> StaticString:
    match rc:
        case == _VITE_ERR_MISSING_FILE:
            return "static directory, manifest.json, or referenced asset file not found"
        case == _VITE_ERR_BAD_JSON:
            return "malformed manifest.json, unsafe path, or symlink violation"
        case == _VITE_ERR_MISSING_KEY:
            return "logical asset key or entry index not found in manifest.json"
        case == _VITE_ERR_BUFFER_TOO_SMALL:
            return "comptime output buffer too small"
        case == _VITE_ERR_INVALID_ARGS:
            return "invalid comptime Vite arguments"
        case _:
            return "unknown comptime Vite asset error"


def _joined_url_len(prefix: StaticString, rel_len: Int) -> Int:
    var pb = prefix.as_bytes()
    var p_len = len(pb)
    if p_len == 0:
        return rel_len
    if pb[p_len - 1] == UInt8(ord("/")):
        return p_len + rel_len
    return p_len + 1 + rel_len


def _is_safe_asset_rel_path(raw: Span[mut=False, UInt8, _]) -> Bool:
    """Reject empty, leading/trailing `/`, `..`, `.` segment, `\\`, and NUL bytes."""
    var n = len(raw)
    if n == 0 or raw[0] == UInt8(ord("/")) or raw[n - 1] == UInt8(ord("/")):
        return False
    var seg_start = 0
    for i in range(n + 1):
        if i == n or raw[i] == UInt8(ord("/")):
            var seg_len = i - seg_start
            if seg_len == 0:
                return False
            if seg_len == 1 and raw[seg_start] == UInt8(ord(".")):
                return False
            if (
                seg_len == 2
                and raw[seg_start] == UInt8(ord("."))
                and raw[seg_start + 1] == UInt8(ord("."))
            ):
                return False
            seg_start = i + 1
        else:
            var b = raw[i]
            if b == UInt8(0) or b == UInt8(ord("\\")):
                return False
            if i > 0 and b == UInt8(ord(".")) and raw[i - 1] == UInt8(ord(".")):
                return False
    return True


def _strip_url_prefix[
    o: ImmOrigin
](raw: Span[mut=False, UInt8, o], prefix: StaticString) -> Span[
    mut=False, UInt8, o
]:
    """Strip `prefix` when present (handling both `/static/` and `/static` without double slashes)."""
    var pb = prefix.as_bytes()
    var p_len = len(pb)
    var r_len = len(raw)
    if p_len == 0:
        return raw
    if pb[p_len - 1] == UInt8(ord("/")):
        if r_len < p_len:
            return raw
        for i in range(p_len):
            if raw[i] != pb[i]:
                return raw
        return raw[p_len:]
    if r_len <= p_len or raw[p_len] != UInt8(ord("/")):
        return raw
    for i in range(p_len):
        if raw[i] != pb[i]:
            return raw
    return raw[p_len + 1 :]


def _require_and_strip_url_prefix[
    o: ImmOrigin
](raw: Span[mut=False, UInt8, o], prefix: StaticString) -> Optional[
    Span[mut=False, UInt8, o]
]:
    """Require `raw` to sit under `prefix` and return the stripped relative byte span."""
    var pb = prefix.as_bytes()
    var p_len = len(pb)
    var r_len = len(raw)
    if p_len == 0:
        return raw
    if pb[p_len - 1] == UInt8(ord("/")):
        if r_len < p_len:
            return None
        for i in range(p_len):
            if raw[i] != pb[i]:
                return None
        return raw[p_len:]
    if r_len <= p_len or raw[p_len] != UInt8(ord("/")):
        return None
    for i in range(p_len):
        if raw[i] != pb[i]:
            return None
    return raw[p_len + 1 :]


def _compare_byte_spans(
    a: Span[mut=False, UInt8, _], b: Span[mut=False, UInt8, _]
) -> Int:
    """Lexicographical unsigned byte comparison matching Rust `BTreeMap<String, _>` ordering."""
    var la = len(a)
    var lb = len(b)
    var common = la if la < lb else lb
    for i in range(common):
        if a[i] < b[i]:
            return -1
        if a[i] > b[i]:
            return 1
    if la < lb:
        return -1
    if la > lb:
        return 1
    return 0


def _comptime_vite_resolve_url_len[
    static_dir: StaticString, logical_key: StaticString
]() -> Int64:
    var dir_bytes = static_dir.as_bytes()
    var key_bytes = logical_key.as_bytes()
    if len(dir_bytes) == 0 or len(key_bytes) == 0:
        return _VITE_ERR_INVALID_ARGS
    var dummy = UInt8(0)
    return external_call["mandrill_comptime_vite_resolve_url_v1", Int64](
        dir_bytes.unsafe_ptr(),
        UInt64(len(dir_bytes)),
        key_bytes.unsafe_ptr(),
        UInt64(len(key_bytes)),
        Pointer(to=dummy),
        UInt64(0),
    )


def _comptime_vite_resolve_url_bytes[
    static_dir: StaticString,
    url_prefix: StaticString,
    logical_key: StaticString,
    rel_len: Int,
    total_len: Int,
]() -> Array[UInt8, total_len]:
    var out = Array[UInt8, total_len](fill=UInt8(0))
    var prefix_bytes = url_prefix.as_bytes()
    var pos = 0
    for i in range(len(prefix_bytes)):
        out[pos] = prefix_bytes[i]
        pos += 1
    if (
        len(prefix_bytes) > 0
        and prefix_bytes[len(prefix_bytes) - 1] != UInt8(ord("/"))
    ):
        out[pos] = UInt8(ord("/"))
        pos += 1
    if rel_len > 0:
        var dir_bytes = static_dir.as_bytes()
        var key_bytes = logical_key.as_bytes()
        var rc = external_call["mandrill_comptime_vite_resolve_url_v1", Int64](
            dir_bytes.unsafe_ptr(),
            UInt64(len(dir_bytes)),
            key_bytes.unsafe_ptr(),
            UInt64(len(key_bytes)),
            out.unsafe_ptr().unsafe_offset(pos),
            UInt64(rel_len),
        )
        _ = rc
    return out^


def _comptime_vite_stat[static_dir: StaticString, kind: UInt64]() -> Int64:
    var dir_bytes = static_dir.as_bytes()
    if len(dir_bytes) == 0:
        return _VITE_ERR_INVALID_ARGS
    var dummy = UInt8(0)
    return external_call["mandrill_comptime_vite_read_asset_v1", Int64](
        dir_bytes.unsafe_ptr(),
        UInt64(len(dir_bytes)),
        UInt64(0),
        kind,
        Pointer(to=dummy),
        UInt64(0),
    )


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
struct ViteAssetMeta(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """Flat `.rodata` table entry indexing one comptime-embedded static asset or manifest alias."""

    var path_offset: Int
    var path_len: Int
    var mime_offset: Int
    var mime_len: Int
    var data_offset: Int
    var data_len: Int
    var etag_offset: Int
    var etag_len: Int
    var is_immutable: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def empty() -> Self:
        return Self(0, 0, 0, 0, 0, 0, 0, 0, False)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.path_offset == other.path_offset
            and self.path_len == other.path_len
            and self.mime_offset == other.mime_offset
            and self.mime_len == other.mime_len
            and self.data_offset == other.data_offset
            and self.data_len == other.data_len
            and self.etag_offset == other.etag_offset
            and self.etag_len == other.etag_len
            and self.is_immutable == other.is_immutable
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "ViteAssetMeta(data_len=",
            self.data_len,
            ", immutable=",
            self.is_immutable,
            ")",
        )


@fieldwise_init
struct StaticAssetView(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Zero-copy `ImmStaticOrigin` view into a comptime-embedded Vite asset stored in `.rodata`."""

    var bytes: Span[mut=False, UInt8, ImmStaticOrigin]
    var content_type: StringSpan[ImmStaticOrigin]
    var etag: StringSpan[ImmStaticOrigin]
    var is_immutable: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def as_static_asgi_bytes(self) -> AsgiBytes:
        """Wrap `.rodata` bytes zero-copy (`ASGI_BYTES_STATIC`, 0 copies, 0 heap allocs)."""
        if len(self.bytes) == 0:
            return AsgiBytes.empty()
        return AsgiBytes(
            kind=ASGI_BYTES_STATIC,
            data=c_size_t(Int(self.bytes.unsafe_ptr())),
            length=len(self.bytes),
            handle=c_size_t(0),
        )


def _comptime_load_vite_meta[
    static_dir: StaticString, asset_count: Int
]() -> Array[ViteAssetMeta, asset_count]:
    var out = Array[ViteAssetMeta, asset_count](fill=ViteAssetMeta.empty())
    var dir_bytes = static_dir.as_bytes()
    var dir_ptr = dir_bytes.unsafe_ptr()
    var dir_len = UInt64(len(dir_bytes))
    var dummy = UInt8(0)
    var path_off = 0
    var mime_off = 0
    var data_off = 0
    for i in range(asset_count):
        var idx = UInt64(i)
        var p_len = Int(
            external_call["mandrill_comptime_vite_read_asset_v1", Int64](
                dir_ptr, dir_len, idx, _VITE_KIND_URL_PATH, Pointer(to=dummy), UInt64(0)
            )
        )
        var m_len = Int(
            external_call["mandrill_comptime_vite_read_asset_v1", Int64](
                dir_ptr,
                dir_len,
                idx,
                _VITE_KIND_CONTENT_TYPE,
                Pointer(to=dummy),
                UInt64(0),
            )
        )
        var d_len = Int(
            external_call["mandrill_comptime_vite_read_asset_v1", Int64](
                dir_ptr, dir_len, idx, _VITE_KIND_RAW_BYTES, Pointer(to=dummy), UInt64(0)
            )
        )
        var imm_flag = external_call[
            "mandrill_comptime_vite_read_asset_v1", Int64
        ](
            dir_ptr,
            dir_len,
            idx,
            _VITE_KIND_IS_IMMUTABLE,
            Pointer(to=dummy),
            UInt64(0),
        )
        out[i] = ViteAssetMeta(
            path_offset=path_off,
            path_len=p_len,
            mime_offset=mime_off,
            mime_len=m_len,
            data_offset=data_off,
            data_len=d_len,
            etag_offset=i * _VITE_ETAG_BYTES,
            etag_len=_VITE_ETAG_BYTES,
            is_immutable=imm_flag != Int64(0),
        )
        path_off += p_len
        mime_off += m_len
        data_off += d_len
    return out^


def _comptime_load_vite_blob[
    static_dir: StaticString, asset_count: Int, kind: UInt64, total_cap: Int
]() -> Array[UInt8, total_cap]:
    var out = Array[UInt8, total_cap](uninitialized=True)
    var out_ptr = out.unsafe_ptr()
    var dir_bytes = static_dir.as_bytes()
    var dir_ptr = dir_bytes.unsafe_ptr()
    var dir_len = UInt64(len(dir_bytes))
    var dummy = UInt8(0)
    var off = 0
    for i in range(asset_count):
        var idx = UInt64(i)
        var n_rc = external_call["mandrill_comptime_vite_read_asset_v1", Int64](
            dir_ptr, dir_len, idx, kind, Pointer(to=dummy), UInt64(0)
        )
        if n_rc > Int64(0):
            var n = Int(n_rc)
            var wrote = external_call[
                "mandrill_comptime_vite_read_asset_v1", Int64
            ](
                dir_ptr,
                dir_len,
                idx,
                kind,
                out_ptr.unsafe_offset(off),
                UInt64(n),
            )
            _ = wrote
            off += n
    while off < total_cap:
        out_ptr.unsafe_offset(off)[] = UInt8(0)
        off += 1
    return out^


def _comptime_load_vite_packed_data[
    static_dir: StaticString, asset_count: Int, chunk_count: Int
]() -> Array[SIMD[DType.uint8, _VITE_BLOB_CHUNK_BYTES], chunk_count]:
    """Pack all raw asset bytes into 256-byte SIMD chunks for fast `.rodata` emission."""
    var out = Array[SIMD[DType.uint8, _VITE_BLOB_CHUNK_BYTES], chunk_count](
        uninitialized=True
    )
    var raw_ptr = out.unsafe_ptr().unsafe_bitcast[UInt8]()
    var dir_bytes = static_dir.as_bytes()
    var dir_ptr = dir_bytes.unsafe_ptr()
    var dir_len = UInt64(len(dir_bytes))
    var dummy = UInt8(0)
    var off = 0
    for i in range(asset_count):
        var idx = UInt64(i)
        var n_rc = external_call["mandrill_comptime_vite_read_asset_v1", Int64](
            dir_ptr,
            dir_len,
            idx,
            _VITE_KIND_RAW_BYTES,
            Pointer(to=dummy),
            UInt64(0),
        )
        if n_rc > Int64(0):
            var n = Int(n_rc)
            var wrote = external_call[
                "mandrill_comptime_vite_read_asset_v1", Int64
            ](
                dir_ptr,
                dir_len,
                idx,
                _VITE_KIND_RAW_BYTES,
                raw_ptr.unsafe_offset(off),
                UInt64(n),
            )
            _ = wrote
            off += n
    var total_padded = chunk_count * _VITE_BLOB_CHUNK_BYTES
    while off < total_padded:
        raw_ptr.unsafe_offset(off)[] = UInt8(0)
        off += 1
    return out^


struct EmbeddedViteAssets[
    STATIC_DIR: StaticString,
    URL_PREFIX: StaticString = "/static/",
](Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture):
    """Pure-Mojo `comptime` Vite asset bundle materialized directly into `.rodata` via `global_constant()`.

    Replaces all Zig `.mojo`/`.c` codegen and C lookup shims:
    - `asset_url[logical_key]()` resolves Vite `manifest.json` at compile time (`comptime assert` on miss).
    - `lookup(path)` / `serve_effect(...)` serve zero-copy `ImmStaticOrigin` `.rodata` views in O(log N).
    """

    var policy: ViteAssetPolicy

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, policy: ViteAssetPolicy):
        Self.verify_assets_comptime()
        self.policy = policy

    @staticmethod
    def verify_assets_comptime():
        """Validate `<STATIC_DIR>` and `manifest.json` (if present) at `mojo build` `comptime`."""
        comptime COUNT_RC = _comptime_vite_stat[
            Self.STATIC_DIR, _VITE_KIND_COUNT
        ]()
        comptime RAW_RC = _comptime_vite_stat[
            Self.STATIC_DIR, _VITE_KIND_TOTAL_RAW_BYTES
        ]()
        comptime PATH_RC = _comptime_vite_stat[
            Self.STATIC_DIR, _VITE_KIND_TOTAL_URL_BYTES
        ]()
        comptime MIME_RC = _comptime_vite_stat[
            Self.STATIC_DIR, _VITE_KIND_TOTAL_MIME_BYTES
        ]()
        comptime FIRST_ERR = (
            COUNT_RC if COUNT_RC < Int64(0) else (
                RAW_RC if RAW_RC < Int64(0) else (
                    PATH_RC if PATH_RC < Int64(0) else MIME_RC
                )
            )
        )
        comptime if FIRST_ERR < Int64(0):
            comptime REASON = _vite_error_reason(FIRST_ERR)
            comptime assert (
                False
            ), t"EmbeddedViteAssets[{Self.STATIC_DIR}] failed to load static assets: {REASON}"

    @staticmethod
    def asset_count() -> Int:
        """Return total number of comptime-embedded static files and logical manifest aliases."""
        Self.verify_assets_comptime()
        comptime COUNT = Int(
            _comptime_vite_stat[Self.STATIC_DIR, _VITE_KIND_COUNT]()
        )
        return COUNT

    @staticmethod
    def asset_url[logical_key: StaticString]() -> StaticString:
        """Resolve `logical_key` against `<STATIC_DIR>/manifest.json` at `mojo build` `comptime`.

        Fails `mojo build` immediately via `comptime assert` naming `STATIC_DIR` and `logical_key`
        when the manifest is missing, malformed, or lacks `logical_key`. Returns a zero-copy
        `.rodata` `StaticString` prefixed with `URL_PREFIX`.
        """
        comptime REL_RC = _comptime_vite_resolve_url_len[
            Self.STATIC_DIR, logical_key
        ]()
        comptime if REL_RC < Int64(0):
            comptime REASON = _vite_error_reason(REL_RC)
            comptime assert (
                False
            ), t"EmbeddedViteAssets[{Self.STATIC_DIR}].asset_url[{logical_key}] failed: {REASON}"
        else:
            comptime REL_LEN = Int(REL_RC)
            comptime TOTAL_LEN = _joined_url_len(Self.URL_PREFIX, REL_LEN)
            comptime if TOTAL_LEN == 0:
                return StaticString("")
            else:
                comptime URL_BYTES = _comptime_vite_resolve_url_bytes[
                    Self.STATIC_DIR,
                    Self.URL_PREFIX,
                    logical_key,
                    REL_LEN,
                    TOTAL_LEN,
                ]()
                ref buf = global_constant[URL_BYTES]()
                return StringSpan[ImmStaticOrigin](
                    unsafe_from_utf8=Span[mut=False, UInt8, ImmStaticOrigin](
                        unsafe_ptr=buf.unsafe_ptr(), length=TOTAL_LEN
                    )
                )

    @staticmethod
    def _lookup_rel_bytes(
        rel_bytes: Span[mut=False, UInt8, _]
    ) -> Optional[StaticAssetView]:
        Self.verify_assets_comptime()
        if not _is_safe_asset_rel_path(rel_bytes):
            return None
        comptime COUNT_RC = _comptime_vite_stat[
            Self.STATIC_DIR, _VITE_KIND_COUNT
        ]()
        comptime if COUNT_RC <= Int64(0):
            return None
        else:
            comptime ASSET_COUNT = Int(COUNT_RC)
            comptime TOTAL_DATA = Int(
                _comptime_vite_stat[
                    Self.STATIC_DIR, _VITE_KIND_TOTAL_RAW_BYTES
                ]()
            )
            comptime TOTAL_PATH = Int(
                _comptime_vite_stat[
                    Self.STATIC_DIR, _VITE_KIND_TOTAL_URL_BYTES
                ]()
            )
            comptime TOTAL_MIME = Int(
                _comptime_vite_stat[
                    Self.STATIC_DIR, _VITE_KIND_TOTAL_MIME_BYTES
                ]()
            )
            comptime DATA_CAP = TOTAL_DATA if TOTAL_DATA > 0 else 1
            comptime DATA_CHUNKS = (
                DATA_CAP + _VITE_BLOB_CHUNK_BYTES - 1
            ) // _VITE_BLOB_CHUNK_BYTES
            comptime PATH_CAP = TOTAL_PATH if TOTAL_PATH > 0 else 1
            comptime MIME_CAP = TOTAL_MIME if TOTAL_MIME > 0 else 1
            comptime ETAG_CAP = ASSET_COUNT * _VITE_ETAG_BYTES

            comptime META_ARR = _comptime_load_vite_meta[
                Self.STATIC_DIR, ASSET_COUNT
            ]()
            comptime DATA_BLOB = _comptime_load_vite_packed_data[
                Self.STATIC_DIR, ASSET_COUNT, DATA_CHUNKS
            ]()
            comptime PATH_BLOB = _comptime_load_vite_blob[
                Self.STATIC_DIR, ASSET_COUNT, _VITE_KIND_URL_PATH, PATH_CAP
            ]()
            comptime MIME_BLOB = _comptime_load_vite_blob[
                Self.STATIC_DIR, ASSET_COUNT, _VITE_KIND_CONTENT_TYPE, MIME_CAP
            ]()
            comptime ETAG_BLOB = _comptime_load_vite_blob[
                Self.STATIC_DIR, ASSET_COUNT, _VITE_KIND_ETAG, ETAG_CAP
            ]()

            ref metas = global_constant[META_ARR]()
            ref data_blob = global_constant[DATA_BLOB]()
            ref path_blob = global_constant[PATH_BLOB]()
            ref mime_blob = global_constant[MIME_BLOB]()
            ref etag_blob = global_constant[ETAG_BLOB]()

            var lo = 0
            var hi = ASSET_COUNT
            while lo < hi:
                var mid = lo + (hi - lo) // 2
                var m = metas[mid]
                var cand = Span[mut=False, UInt8, ImmStaticOrigin](
                    unsafe_ptr=path_blob.unsafe_ptr().unsafe_offset(
                        m.path_offset
                    ),
                    length=m.path_len,
                )
                var cmp = _compare_byte_spans(rel_bytes, cand)
                if cmp == 0:
                    var bytes_span = (
                        Span[mut=False, UInt8, ImmStaticOrigin](
                            unsafe_ptr=data_blob.unsafe_ptr()
                            .unsafe_bitcast[UInt8]()
                            .unsafe_offset(m.data_offset),
                            length=m.data_len,
                        )
                        if m.data_len > 0
                        else Span[mut=False, UInt8, ImmStaticOrigin]()
                    )
                    var ct_span = StringSpan[ImmStaticOrigin](
                        unsafe_from_utf8=Span[
                            mut=False, UInt8, ImmStaticOrigin
                        ](
                            unsafe_ptr=mime_blob.unsafe_ptr().unsafe_offset(
                                m.mime_offset
                            ),
                            length=m.mime_len,
                        )
                    )
                    var etag_span = StringSpan[ImmStaticOrigin](
                        unsafe_from_utf8=Span[
                            mut=False, UInt8, ImmStaticOrigin
                        ](
                            unsafe_ptr=etag_blob.unsafe_ptr().unsafe_offset(
                                m.etag_offset
                            ),
                            length=m.etag_len,
                        )
                    )
                    return StaticAssetView(
                        bytes=bytes_span,
                        content_type=ct_span,
                        etag=etag_span,
                        is_immutable=m.is_immutable,
                    )
                if cmp < 0:
                    hi = mid
                else:
                    lo = mid + 1
            return None

    @staticmethod
    def lookup(path: StringSpan) -> Optional[StaticAssetView]:
        """Look up an embedded Vite asset by full prefixed path (`/static/...`) or relative path.

        Rejects path traversal (`..`), backslashes, NUL bytes, and `manifest.json` cleanly with `None`.
        """
        var raw = path.as_bytes()
        if len(raw) == 0:
            return None
        var rel = _strip_url_prefix(raw, Self.URL_PREFIX)
        return Self._lookup_rel_bytes(rel)

    @staticmethod
    def lookup_slice(path: CAsgiSlice) -> Optional[StaticAssetView]:
        """Look up an embedded Vite asset directly from a borrowed `CAsgiSlice` (0 copies)."""
        if path.data == c_size_t(0) or path.len == c_size_t(0):
            return None
        var sp = Span[mut=False, UInt8, ImmUnsafeUntrackedOrigin](
            unsafe_ptr=Pointer[UInt8, ImmUnsafeUntrackedOrigin](
                unsafe_from_address=Int(path.data)
            ),
            length=Int(path.len),
        )
        return Self.lookup(StringSpan(unsafe_from_utf8=sp))

    def matches_scope(self, scope: AsgiScope) -> Bool:
        """Return True when the incoming HTTP request targets this asset prefix."""
        if not scope.is_http():
            return False
        return scope.path_starts_with(self.policy.url_prefix)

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
        """Serve a matched `/static/*` request zero-copy from `.rodata` as `Effect[NoneType, E, R]`."""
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

        guard case .some(rel_bytes) = _require_and_strip_url_prefix(
            scope.path_bytes(), self.policy.url_prefix
        ) else:
            return Self._not_found[E, R, map_err](c)
        guard case .some(asset) = Self._lookup_rel_bytes(rel_bytes) else:
            return Self._not_found[E, R, map_err](c)

        var cc = (
            self.policy.immutable_cache_control if asset.is_immutable else self.policy.logical_cache_control
        )
        var etag_bytes = asset.etag.as_bytes()
        var etag_slice = CAsgiSlice(
            c_size_t(Int(etag_bytes.unsafe_ptr())), c_size_t(len(etag_bytes))
        )
        var cc_slice = CAsgiSlice.from_static(cc)
        if case .some(inm_hdr) = scope.find_header("if-none-match"):
            var inm_bytes = inm_hdr.value_bytes()
            if len(inm_bytes) > 0 and etag_matches_str(
                StringSpan(unsafe_from_utf8=inm_bytes), asset.etag
            ):
                var not_mod_hdrs = HeaderBuf[2]()
                _ = not_mod_hdrs.push_raw(
                    CAsgiSlice.from_static("etag"), etag_slice
                )
                _ = not_mod_hdrs.push_raw(
                    CAsgiSlice.from_static("cache-control"), cc_slice
                )
                return asgi_send_http_complete[E, R, 2](
                    c, map_err, UInt16(304), not_mod_hdrs, AsgiBytes.empty()
                )

        var ct_bytes = asset.content_type.as_bytes()
        var ok_hdrs = HeaderBuf[3]()
        _ = ok_hdrs.push_raw(
            CAsgiSlice.from_static("content-type"),
            CAsgiSlice(
                c_size_t(Int(ct_bytes.unsafe_ptr())), c_size_t(len(ct_bytes))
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

    @staticmethod
    def _not_found[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        map_err: def(AsgiError) thin -> E,
    ](c: EffectConstruction[E, R]) -> Effect[NoneType, E, R]:
        var miss_hdrs = HeaderBuf[2]()
        _ = miss_hdrs.push_static["content-type", "text/plain; charset=utf-8"]()
        _ = miss_hdrs.push_static["cache-control", "no-store"]()
        return asgi_send_http_complete[E, R, 2](
            c,
            map_err,
            UInt16(404),
            miss_hdrs,
            AsgiBytes.from_static("asset not found"),
        )
