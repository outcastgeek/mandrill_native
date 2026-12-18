"""Pyramid-style static asset cache busters (`CacheBuster`, `NoopCacheBuster`,
`QueryStringCacheBuster`, `ManifestCacheBuster`, and `EmbeddedViteCacheBuster`) for `@mpkgs/mer`.

Reuses `mer.routing.percent_encode_query_component` for RFC 3986 query encoding and
integrates directly with `effect_server_web.EmbeddedViteAssets` `.rodata` descriptors
without introducing eager link dependencies on generated Vite C symbols.
"""

from std.collections.string import StringSpan
from effect.core.capture import UnsafeAuditedCapture
from effect_server_web import EmbeddedViteAssets
from ..routing import percent_encode_query_component


# ---------------------------------------------------------------------------
# Internal URL / Path Normalization & ETag Helpers
# ---------------------------------------------------------------------------


def _find_byte(raw: Span[mut=False, UInt8, _], target: UInt8) -> Int:
    for i in range(len(raw)):
        if raw[i] == target:
            return i
    return -1


def _split_fragment(subpath: String) -> Tuple[String, String]:
    """Split `subpath` at the first `#` into `(before_fragment, fragment_with_hash)`.
    """
    var raw = subpath.as_bytes()
    var n = len(raw)
    var hash_idx = _find_byte(raw, UInt8(ord("#")))
    if hash_idx < 0:
        return (subpath.copy(), String(""))
    return (
        String(StringSpan(unsafe_from_utf8=raw[0:hash_idx])),
        String(StringSpan(unsafe_from_utf8=raw[hash_idx:n])),
    )


def _split_query_or_fragment(subpath: String) -> Tuple[String, String]:
    """Split `subpath` at the earliest `?` or `#` into `(path_part, query_or_fragment_tail)`.
    """
    var raw = subpath.as_bytes()
    var n = len(raw)
    var split_idx = n
    for i in range(n):
        var b = raw[i]
        if b == UInt8(ord("?")) or b == UInt8(ord("#")):
            split_idx = i
            break
    if split_idx == n:
        return (subpath.copy(), String(""))
    return (
        String(StringSpan(unsafe_from_utf8=raw[0:split_idx])),
        String(StringSpan(unsafe_from_utf8=raw[split_idx:n])),
    )


def _append_url_tail(base: String, tail: String) -> String:
    """Append a `?query` / `#fragment` tail onto `base`, joining queries with `&` when needed.
    """
    if tail.byte_length() == 0:
        return base.copy()
    var tail_bytes = tail.as_bytes()
    if tail_bytes[0] == UInt8(ord("?")):
        var base_before_frag, base_frag = _split_fragment(base)
        var sep = String("&") if _find_byte(
            base_before_frag.as_bytes(), UInt8(ord("?"))
        ) >= 0 else String("?")
        var rest = String(
            StringSpan(unsafe_from_utf8=tail_bytes[1 : len(tail_bytes)])
        )
        if base_frag.byte_length() > 0:
            var rest_before_frag, rest_frag = _split_fragment(rest)
            if rest_frag.byte_length() > 0:
                return base_before_frag + sep + rest_before_frag + rest_frag
            return base_before_frag + sep + rest_before_frag + base_frag
        return base_before_frag + sep + rest
    return base + tail


def _strip_leading_slashes(text: String) -> String:
    var raw = text.as_bytes()
    var n = len(raw)
    var start = 0
    while start < n and raw[start] == UInt8(ord("/")):
        start += 1
    if start == 0:
        return text.copy()
    return String(StringSpan(unsafe_from_utf8=raw[start:n]))


def _strip_trailing_slashes(text: String) -> String:
    var raw = text.as_bytes()
    var end = len(raw)
    while end > 0 and raw[end - 1] == UInt8(ord("/")):
        end -= 1
    if end == len(raw):
        return text.copy()
    return String(StringSpan(unsafe_from_utf8=raw[0:end]))


def _normalize_prefix_for_lookup(prefix: String) -> String:
    var stripped = _strip_trailing_slashes(prefix)
    if stripped.byte_length() == 0:
        return String("")
    if stripped.as_bytes()[0] == UInt8(ord("/")):
        return stripped^
    return String("/") + stripped


def _join_prefix_and_path(prefix: String, path_part: String) -> String:
    var clean_prefix = _normalize_prefix_for_lookup(prefix)
    var clean_sub = _strip_leading_slashes(path_part)
    if clean_prefix.byte_length() == 0:
        if clean_sub.byte_length() == 0:
            return String("/")
        return String("/") + clean_sub
    if clean_sub.byte_length() == 0:
        return clean_prefix^
    return clean_prefix + String("/") + clean_sub


def _strip_etag_quotes(etag: StringSpan) -> String:
    """Strip surrounding RFC 9110 whitespace, `W/` prefix, and double quotes from an ETag.
    """
    var raw = etag.as_bytes()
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
    if start >= end:
        return String("")
    return String(StringSpan(unsafe_from_utf8=raw[start:end]))


# ---------------------------------------------------------------------------
# 1. Pyramid `CacheBuster` Trait
# ---------------------------------------------------------------------------


trait CacheBuster:
    """Pyramid-style cache buster transforming a logical static subpath into a cache-busted path/URL.
    """

    def bust(self, subpath: String) -> String:
        ...


# ---------------------------------------------------------------------------
# 2. `NoopCacheBuster`
# ---------------------------------------------------------------------------


struct NoopCacheBuster(
    CacheBuster, Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Identity cache buster returning `subpath` unchanged."""

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        pass

    def bust(self, subpath: String) -> String:
        return subpath.copy()


# ---------------------------------------------------------------------------
# 3. `QueryStringCacheBuster`
# ---------------------------------------------------------------------------


struct QueryStringCacheBuster(
    CacheBuster, Copyable, Equatable, Movable, UnsafeAuditedCapture, Writable
):
    """Appends RFC 3986 percent-encoded `?param=token` (or `&param=token` if query present),
    preserving any `#fragment` suffix cleanly.
    """

    var param: String
    var token: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, param: String, token: String):
        self.param = param.copy()
        self.token = token.copy()

    def __init__(out self, *, copy: Self):
        self.param = copy.param.copy()
        self.token = copy.token.copy()

    @staticmethod
    def from_static(param: StaticString, token: StaticString) -> Self:
        return Self(String(param), String(token))

    def bust(self, subpath: String) -> String:
        """Append `?param=token` or `&param=token` before any `#fragment`."""
        if self.param.byte_length() == 0 or self.token.byte_length() == 0:
            return subpath.copy()
        var before_frag, frag = _split_fragment(subpath)
        var sep = String("&") if _find_byte(
            before_frag.as_bytes(), UInt8(ord("?"))
        ) >= 0 else String("?")
        var enc_param = percent_encode_query_component(self.param)
        var enc_token = percent_encode_query_component(self.token)
        var out = String(
            capacity_bytes=before_frag.byte_length()
            + 1
            + enc_param.byte_length()
            + 1
            + enc_token.byte_length()
            + frag.byte_length()
        )
        out += before_frag
        out += sep
        out += enc_param
        out += "="
        out += enc_token
        out += frag
        return out^

    def __eq__(self, other: Self) -> Bool:
        return self.param == other.param and self.token == other.token

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "QueryStringCacheBuster(param=",
            self.param,
            ", token=",
            self.token,
            ")",
        )

    def write_repr_to(self, mut writer: Some[Writer]):
        self.write_to(writer)


# ---------------------------------------------------------------------------
# 4. `ManifestCacheBuster` & `EmbeddedViteCacheBuster`
# ---------------------------------------------------------------------------


struct ManifestCacheBuster(
    CacheBuster, Copyable, Movable, UnsafeAuditedCapture
):
    """Manifest-driven cache buster mapping logical asset paths (e.g. `"js/home.js"`,
    `"css/styles.css"`) to content-hashed URLs (e.g. `"/static/js/home.K7zSkPUU.js"`).

    Backed by `List[Tuple[String, String]]` with zero eager C-symbol linkage; callers with
    compile-time `.rodata` Vite bundles may additionally invoke `bust_with_vite(...)` or use
    `EmbeddedViteCacheBuster[LookupSymbol]` for automatic `.rodata` ETag fallback busting.
    """

    var _entries: List[Tuple[String, String]]
    var _url_prefix: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        self._entries = List[Tuple[String, String]]()
        self._url_prefix = String("")

    def __init__(
        out self,
        var entries: List[Tuple[String, String]],
        url_prefix: String = String(""),
    ):
        self._entries = entries^
        self._url_prefix = url_prefix.copy()

    def __init__(out self, *, copy: Self):
        var copied = List[Tuple[String, String]](capacity=len(copy._entries))
        for i in range(len(copy._entries)):
            ref pair = copy._entries[i]
            copied.append((pair[0].copy(), pair[1].copy()))
        self._entries = copied^
        self._url_prefix = copy._url_prefix.copy()

    @staticmethod
    def from_entries(
        entries: List[Tuple[String, String]],
        url_prefix: String = String(""),
    ) -> Self:
        var copied = List[Tuple[String, String]](capacity=len(entries))
        for i in range(len(entries)):
            ref pair = entries[i]
            copied.append((pair[0].copy(), pair[1].copy()))
        return Self(copied^, url_prefix=url_prefix)

    def entry_count(self) -> Int:
        return len(self._entries)

    def url_prefix(self) -> String:
        return self._url_prefix.copy()

    def add(mut self, logical_path: String, hashed_url: String):
        """Insert or replace the hashed manifest URL for `logical_path`."""
        var existing_idx = -1
        for i in range(len(self._entries)):
            ref pair = self._entries[i]
            if pair[0] == logical_path:
                existing_idx = i
                break
        if existing_idx >= 0:
            self._entries[existing_idx] = (
                logical_path.copy(),
                hashed_url.copy(),
            )
            return
        self._entries.append((logical_path.copy(), hashed_url.copy()))

    def with_entry(var self, logical_path: String, hashed_url: String) -> Self:
        """Fluent builder adding or replacing one `(logical_path, hashed_url)` mapping.
        """
        self.add(logical_path, hashed_url)
        return self^

    def lookup(self, logical_path: String) -> Optional[String]:
        """Resolve `logical_path` against manifest entries (exact, leading-slash-normalized,
        and optional `url_prefix`-stripped forms).
        """
        for i in range(len(self._entries)):
            ref pair = self._entries[i]
            if pair[0] == logical_path:
                return pair[1].copy()

        var norm_target = _strip_leading_slashes(logical_path)
        for i in range(len(self._entries)):
            ref pair = self._entries[i]
            if _strip_leading_slashes(pair[0]) == norm_target:
                return pair[1].copy()

        if self._url_prefix.byte_length() > 0:
            var prefixed = _join_prefix_and_path(self._url_prefix, norm_target)
            for i in range(len(self._entries)):
                ref pair = self._entries[i]
                if pair[0] == prefixed:
                    return pair[1].copy()
            var norm_pref = _normalize_prefix_for_lookup(self._url_prefix)
            var pref_with_slash = norm_pref + String("/")
            var target_bytes = logical_path.as_bytes()
            var pws_bytes = pref_with_slash.as_bytes()
            if len(target_bytes) > len(pws_bytes):
                var starts = True
                for k in range(len(pws_bytes)):
                    if target_bytes[k] != pws_bytes[k]:
                        starts = False
                        break
                if starts:
                    var stripped = String(
                        StringSpan(
                            unsafe_from_utf8=target_bytes[
                                len(pws_bytes) : len(target_bytes)
                            ]
                        )
                    )
                    for i in range(len(self._entries)):
                        ref pair = self._entries[i]
                        if _strip_leading_slashes(pair[0]) == stripped:
                            return pair[1].copy()

        return None

    def contains(self, logical_path: String) -> Bool:
        return Bool(self.lookup(logical_path))

    def bust(self, subpath: String) -> String:
        """Resolve `subpath` to its hashed manifest URL, preserving any `?query` or `#fragment`.
        """
        var path_part, tail = _split_query_or_fragment(subpath)
        var mapped = self.lookup(path_part)
        if case .some(var target) = mapped^:
            return _append_url_tail(target, tail)
        return subpath.copy()

    def bust_with_vite[
        STATIC_DIR: StaticString,
        URL_PREFIX: StaticString = "/static/",
    ](
        self,
        subpath: String,
        assets: EmbeddedViteAssets[STATIC_DIR, URL_PREFIX],
        etag_param: String = String(""),
    ) -> String:
        """Resolve `subpath` via manifest mappings first, then fall back to `.rodata`
        `EmbeddedViteAssets[STATIC_DIR, URL_PREFIX]` lookup (optionally appending `?etag_param=<etag>`
        for non-immutable logical assets).
        """
        var path_part, tail = _split_query_or_fragment(subpath)
        var mapped = self.lookup(path_part)
        if case .some(var target) = mapped^:
            return _append_url_tail(target, tail)

        var candidate = _join_prefix_and_path(
            String(assets.policy.url_prefix), path_part
        )
        var found = assets.lookup(StringSpan(candidate))
        if case .some(asset) = found:
            var with_tail = _append_url_tail(candidate, tail)
            if asset.is_immutable or etag_param.byte_length() == 0:
                return with_tail^
            var etag_tok = _strip_etag_quotes(asset.etag)
            if etag_tok.byte_length() > 0:
                return QueryStringCacheBuster(etag_param, etag_tok).bust(
                    with_tail
                )
            return with_tail^
        return subpath.copy()


struct EmbeddedViteCacheBuster[
    STATIC_DIR: StaticString,
    URL_PREFIX: StaticString = "/static/",
](CacheBuster, Copyable, Movable, UnsafeAuditedCapture):
    """`CacheBuster` backed directly by compile-time `.rodata` `EmbeddedViteAssets[STATIC_DIR, URL_PREFIX]`
    and an optional `ManifestCacheBuster` table.
    """

    var assets: EmbeddedViteAssets[Self.STATIC_DIR, Self.URL_PREFIX]
    var manifest: ManifestCacheBuster
    var etag_param: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        EmbeddedViteAssets[Self.STATIC_DIR, Self.URL_PREFIX].audit_capture()
        ManifestCacheBuster.audit_capture()

    def __init__(
        out self,
        assets: EmbeddedViteAssets[Self.STATIC_DIR, Self.URL_PREFIX],
        var manifest: ManifestCacheBuster = ManifestCacheBuster(),
        etag_param: String = String(""),
    ):
        self.assets = assets
        self.manifest = manifest^
        self.etag_param = etag_param.copy()

    def __init__(out self, *, copy: Self):
        self.assets = copy.assets
        self.manifest = copy.manifest.copy()
        self.etag_param = copy.etag_param.copy()

    def bust(self, subpath: String) -> String:
        return self.manifest.bust_with_vite[Self.STATIC_DIR, Self.URL_PREFIX](
            subpath, self.assets, self.etag_param
        )
