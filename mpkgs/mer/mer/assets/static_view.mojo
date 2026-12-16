"""Static asset view specification (`MerStaticViewSpec`), traversal-safe `static_path` /
`static_url` builders with pluggable `CacheBuster` support, and RFC 9110 `FileRangeRequest`
static file response helpers delegating to Phase 0A `Reply::file_path` for `@mpkgs/mer`.
"""

from std.collections.string import StringSpan
from effect import HasMemory
from effect.core.capture import UnsafeAuditedCapture
from asgi import FileRangeRequest, ResourceValidators
from ..http import HttpError, MerError, MerRequest, MerResponse
from ..routing import application_url
from .cache_buster import CacheBuster


# ---------------------------------------------------------------------------
# Internal Path Traversal & URL Normalization Helpers
# ---------------------------------------------------------------------------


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


def _is_external_url(text: String) -> Bool:
    var raw = text.as_bytes()
    return (
        _bytes_starts_with_static(raw, StaticString("https://"))
        or _bytes_starts_with_static(raw, StaticString("http://"))
        or _bytes_starts_with_static(raw, StaticString("//"))
    )


def _is_encoded_dot(raw: Span[mut=False, UInt8, _], pos: Int) -> Bool:
    """Return True when `raw[pos:pos+3]` is `%2e` or `%2E`."""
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
    """Detect literal or percent-encoded `..` path traversal segments (`..`, `%2e%2e`, `.%2e`, `%2e.`).
    """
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


def _has_forbidden_control_or_backslash(
    raw: Span[mut=False, UInt8, _], end: Int
) -> Bool:
    """Reject NUL, CR, LF, `\\`, `%00`, and `%5c`/`%5C` inside static paths."""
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


def is_safe_static_subpath(subpath: String) -> Bool:
    """Return `True` when `subpath` has no `..` traversal segments, backslashes, or NUL/CR/LF bytes.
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
    if _has_forbidden_control_or_backslash(raw, path_end):
        return False
    var seg_start = 0
    for i in range(path_end + 1):
        if i == path_end or raw[i] == UInt8(ord("/")):
            if _is_traversal_segment(raw, seg_start, i):
                return False
            seg_start = i + 1
    return True


def _validate_static_subpath(subpath: String) raises MerError[NoneType]:
    if not is_safe_static_subpath(subpath):
        raise MerError[NoneType].http(
            HttpError.bad_request(
                String(
                    "static asset path traversal or forbidden character"
                    " rejected"
                )
            )
        )


def _is_valid_header_value(raw: Span[mut=False, UInt8, _]) -> Bool:
    for i in range(len(raw)):
        var c = raw[i]
        if c == UInt8(9):
            continue
        if c < UInt8(32) or c == UInt8(127):
            return False
    return True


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


def normalize_static_prefix(
    url_prefix: String,
) raises MerError[NoneType] -> String:
    """Validate and normalize a static URL prefix (relative `"/static"` or external origin URL).
    """
    if url_prefix.byte_length() == 0:
        raise MerError[NoneType].config(
            String("static view url_prefix must be non-empty")
        )
    var raw = url_prefix.as_bytes()
    if _has_forbidden_control_or_backslash(raw, len(raw)):
        raise MerError[NoneType].config(
            String(
                "static view url_prefix contains forbidden control or backslash"
                " bytes"
            )
        )
    if _is_external_url(url_prefix):
        # Validate path segments after the scheme/authority.
        var scheme_end: Int
        if _bytes_starts_with_static(raw, StaticString("https://")):
            scheme_end = 8
        elif _bytes_starts_with_static(raw, StaticString("http://")):
            scheme_end = 7
        else:
            scheme_end = 2
        var path_start = len(raw)
        for i in range(scheme_end, len(raw)):
            if raw[i] == UInt8(ord("/")):
                path_start = i
                break
        if path_start < len(raw):
            var tail = String(
                StringSpan(unsafe_from_utf8=raw[path_start : len(raw)])
            )
            if not is_safe_static_subpath(tail):
                raise MerError[NoneType].config(
                    String(
                        "static view external url_prefix contains path"
                        " traversal"
                    )
                )
        return _strip_trailing_slashes(url_prefix)

    if not is_safe_static_subpath(url_prefix):
        raise MerError[NoneType].config(
            String("static view url_prefix contains path traversal")
        )
    var trimmed = _strip_trailing_slashes(url_prefix)
    if trimmed.byte_length() == 0:
        return String("/")
    if trimmed.as_bytes()[0] == UInt8(ord("/")):
        return trimmed^
    return String("/") + trimmed


def _join_normalized_prefix_and_subpath(
    norm_prefix: String, subpath: String
) -> String:
    var clean_sub = _strip_leading_slashes(subpath)
    if clean_sub.byte_length() == 0:
        return norm_prefix.copy()
    if norm_prefix == "/":
        return String("/") + clean_sub
    return norm_prefix + String("/") + clean_sub


# ---------------------------------------------------------------------------
# 1. `MerStaticViewSpec`
# ---------------------------------------------------------------------------


struct MerStaticViewSpec(
    Copyable, Equatable, Movable, UnsafeAuditedCapture, Writable
):
    """Runtime descriptor for a registered Pyramid-style static asset view."""

    var name: String
    var url_prefix: String
    var cache_max_age_secs: Int
    var use_vite_rodata: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        name: String,
        url_prefix: String,
        cache_max_age_secs: Int,
        use_vite_rodata: Bool = False,
    ):
        self.name = name.copy()
        self.url_prefix = url_prefix.copy()
        self.cache_max_age_secs = cache_max_age_secs
        self.use_vite_rodata = use_vite_rodata

    def __init__(out self, *, copy: Self):
        self.name = copy.name.copy()
        self.url_prefix = copy.url_prefix.copy()
        self.cache_max_age_secs = copy.cache_max_age_secs
        self.use_vite_rodata = copy.use_vite_rodata

    @staticmethod
    def create(
        name: String,
        url_prefix: String,
        cache_max_age_secs: Int,
        use_vite_rodata: Bool = False,
    ) raises MerError[NoneType] -> Self:
        """Construct a validated `MerStaticViewSpec`, rejecting invalid names, prefixes, or negative max-age.
        """
        if name.byte_length() == 0:
            raise MerError[NoneType].config(
                String("MerStaticViewSpec name must be non-empty")
            )
        if cache_max_age_secs < 0:
            raise MerError[NoneType].config(
                String("MerStaticViewSpec cache_max_age_secs must be >= 0")
            )
        var norm_prefix = normalize_static_prefix(url_prefix)
        return Self(name, norm_prefix, cache_max_age_secs, use_vite_rodata)

    def cache_control_header(self) -> String:
        """Render the RFC 9111 `Cache-Control` value derived directly from `cache_max_age_secs`.
        """
        if self.cache_max_age_secs <= 0:
            return String("no-cache")
        return String("public, max-age=") + String(self.cache_max_age_secs)

    def matches_path(self, request_path: String) -> Bool:
        """Return `True` when `request_path` targets this static view's `url_prefix`.
        """
        return Bool(self.extract_subpath(request_path))

    def extract_subpath(self, request_path: String) -> Optional[String]:
        """Extract the traversal-validated relative subpath under `self.url_prefix`, or `None`.
        """
        var norm_prefix: String
        try:
            norm_prefix = normalize_static_prefix(self.url_prefix)
        except:
            return None
        if _is_external_url(norm_prefix):
            return None
        var req_bytes = request_path.as_bytes()
        var req_len = len(req_bytes)
        if norm_prefix == "/":
            if req_len == 0 or req_bytes[0] != UInt8(ord("/")):
                return None
            var sub = String(StringSpan(unsafe_from_utf8=req_bytes[1:req_len]))
            if sub.byte_length() == 0 or not is_safe_static_subpath(sub):
                return None
            return sub^

        var pref_bytes = norm_prefix.as_bytes()
        var pref_len = len(pref_bytes)
        if req_len <= pref_len:
            return None
        for i in range(pref_len):
            if req_bytes[i] != pref_bytes[i]:
                return None
        if req_bytes[pref_len] != UInt8(ord("/")):
            return None
        var sub = String(
            StringSpan(unsafe_from_utf8=req_bytes[pref_len + 1 : req_len])
        )
        if sub.byte_length() == 0 or not is_safe_static_subpath(sub):
            return None
        return sub^

    def path(self, subpath: String) raises MerError[NoneType] -> String:
        return static_path(self.url_prefix, subpath)

    def path_busted[
        B: CacheBuster
    ](self, subpath: String, buster: B) raises MerError[NoneType] -> String:
        return static_path_busted(self.url_prefix, subpath, buster)

    def url[
        R: HasMemory & Deinitable
    ](self, req: MerRequest[R], subpath: String) raises MerError[
        NoneType
    ] -> String:
        return static_url(req, self.url_prefix, subpath)

    def url_busted[
        B: CacheBuster, R: HasMemory & Deinitable
    ](self, req: MerRequest[R], subpath: String, buster: B) raises MerError[
        NoneType
    ] -> String:
        return static_url_busted(req, self.url_prefix, subpath, buster)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.name == other.name
            and self.url_prefix == other.url_prefix
            and self.cache_max_age_secs == other.cache_max_age_secs
            and self.use_vite_rodata == other.use_vite_rodata
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "MerStaticViewSpec(name=",
            self.name,
            ", url_prefix=",
            self.url_prefix,
            ", cache_max_age_secs=",
            self.cache_max_age_secs,
            ", use_vite_rodata=",
            self.use_vite_rodata,
            ")",
        )

    def write_repr_to(self, mut writer: Some[Writer]):
        self.write_to(writer)


# ---------------------------------------------------------------------------
# 2. `static_path`, `static_path_busted`, `static_url`, `static_url_busted`
# ---------------------------------------------------------------------------


def static_path(
    url_prefix: String, subpath: String
) raises MerError[NoneType] -> String:
    """Build a normalized static asset path under `url_prefix`, rejecting `..` path traversal.
    """
    var norm_prefix = normalize_static_prefix(url_prefix)
    _validate_static_subpath(subpath)
    return _join_normalized_prefix_and_subpath(norm_prefix, subpath)


def static_path_busted[
    B: CacheBuster
](url_prefix: String, subpath: String, buster: B) raises MerError[
    NoneType
] -> String:
    """Build a cache-busted static asset path under `url_prefix`, rejecting `..` path traversal
    both before and after `buster.bust(subpath)`.
    """
    var norm_prefix = normalize_static_prefix(url_prefix)
    _validate_static_subpath(subpath)
    var clean_sub = _strip_leading_slashes(subpath)
    var busted = buster.bust(clean_sub)
    if _is_external_url(busted):
        # Validate no control/backslash bytes and no traversal in external CDN URL path.
        var raw = busted.as_bytes()
        if _has_forbidden_control_or_backslash(raw, len(raw)):
            raise MerError[NoneType].http(
                HttpError.bad_request(
                    String("cache buster produced unsafe static URL")
                )
            )
        var scheme_end = 2
        if _bytes_starts_with_static(raw, StaticString("https://")):
            scheme_end = 8
        elif _bytes_starts_with_static(raw, StaticString("http://")):
            scheme_end = 7
        var path_start = len(raw)
        for i in range(scheme_end, len(raw)):
            if raw[i] == UInt8(ord("/")):
                path_start = i
                break
        if path_start < len(raw):
            var tail = String(
                StringSpan(unsafe_from_utf8=raw[path_start : len(raw)])
            )
            _validate_static_subpath(tail)
        return busted^
    _validate_static_subpath(busted)
    # If a manifest buster already returned a root-relative hashed URL (e.g. `/static/js/home.<hash>.js`),
    # return it directly instead of double-prefixing.
    if busted.byte_length() > 0 and busted.as_bytes()[0] == UInt8(ord("/")):
        return busted^
    return _join_normalized_prefix_and_subpath(norm_prefix, busted)


def static_url[
    R: HasMemory & Deinitable
](req: MerRequest[R], url_prefix: String, subpath: String) raises MerError[
    NoneType
] -> String:
    """Build a fully qualified `scheme://host` static asset URL, rejecting `..` path traversal.
    """
    var rel_or_ext = static_path(url_prefix, subpath)
    if _is_external_url(rel_or_ext):
        return rel_or_ext^
    return application_url(req) + rel_or_ext


def static_url_busted[
    B: CacheBuster, R: HasMemory & Deinitable
](
    req: MerRequest[R], url_prefix: String, subpath: String, buster: B
) raises MerError[NoneType] -> String:
    """Build a fully qualified cache-busted static asset URL, rejecting `..` path traversal.
    """
    var rel_or_ext = static_path_busted(url_prefix, subpath, buster)
    if _is_external_url(rel_or_ext):
        return rel_or_ext^
    return application_url(req) + rel_or_ext


# ---------------------------------------------------------------------------
# 3. Phase 0A RFC 9110 `Reply::file_path` Static File Range Responses
# ---------------------------------------------------------------------------


def file_range_static_response(
    file_path: String,
    content_type: String,
    max_bytes: Int,
    cache_max_age_secs: Optional[Int] = None,
    validators: Optional[ResourceValidators] = None,
) raises MerError[NoneType] -> MerResponse:
    """Build a `MerResponse.file_range(FileRangeRequest(...))` delegating RFC 9110 `Range`,
    `If-Range`, `206`, `416`, `304`/`412`, and `HEAD` handling to Phase 0A `Reply::file_path`.
    """
    if max_bytes <= 0:
        raise MerError[NoneType].config(
            String(
                "file_range_static_response max_bytes must be strictly positive"
            )
        )
    if file_path.byte_length() == 0:
        raise MerError[NoneType].config(
            String("file_range_static_response file_path must be non-empty")
        )
    _validate_static_subpath(file_path)
    if content_type.byte_length() == 0 or not _is_valid_header_value(
        content_type.as_bytes()
    ):
        raise MerError[NoneType].config(
            String(
                "file_range_static_response content_type must be a valid"
                " non-empty media type"
            )
        )
    var fr = FileRangeRequest[8].from_strings(file_path, content_type)
    if case .some(ref val) = validators:
        fr = fr.with_validators(val)
    var resp = MerResponse.file_range(fr)
    if case .some(max_age) = cache_max_age_secs:
        if max_age < 0:
            raise MerError[NoneType].config(
                String(
                    "file_range_static_response cache_max_age_secs must be >= 0"
                )
            )
        var cc = String("no-cache") if max_age == 0 else String(
            "public, max-age="
        ) + String(max_age)
        resp = resp^.with_cache_control(cc)
    return resp^


def static_view_file_response(
    spec: MerStaticViewSpec,
    root_dir: String,
    subpath: String,
    content_type: String,
    max_bytes: Int,
    validators: Optional[ResourceValidators] = None,
) raises MerError[NoneType] -> MerResponse:
    """Resolve `subpath` safely under `root_dir` and return a `FileRangeRequest` `MerResponse`
    carrying `spec.cache_max_age_secs` caching metadata.
    """
    if root_dir.byte_length() == 0:
        raise MerError[NoneType].config(
            String("static_view_file_response root_dir must be non-empty")
        )
    if spec.cache_max_age_secs < 0:
        raise MerError[NoneType].config(
            String("MerStaticViewSpec cache_max_age_secs must be >= 0")
        )
    _validate_static_subpath(root_dir)
    _validate_static_subpath(subpath)
    var clean_sub = _strip_leading_slashes(subpath)
    if clean_sub.byte_length() == 0:
        raise MerError[NoneType].http(
            HttpError.bad_request(
                String("static asset subpath must be non-empty")
            )
        )
    var clean_root = _strip_trailing_slashes(root_dir)
    var full_path = (
        String("/") + clean_sub if clean_root.byte_length()
        == 0 else clean_root + String("/") + clean_sub
    )
    return file_range_static_response(
        full_path,
        content_type,
        max_bytes,
        cache_max_age_secs=spec.cache_max_age_secs,
        validators=validators,
    )
