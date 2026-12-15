"""Pyramid `resource_path` & `resource_url` URL generation with Virtual Host Monster (VHM)
prefix stripping and RFC 3986 percent-encoding for `@mpkgs/mer` (`mer.traversal.resource_url`).

Matches Pyramid `2.2.dev0` `pyramid.traversal.ResourceURL` and `pyramid.url.URLMethodsMixin`:
- Strips `virtual_root_path` when `traversed` begins with `virtual_root_path`.
- Emits trailing `/` for root and resource containers when no `elements` are appended, and
  omits the trailing `/` when `elements` are appended.
- Preserves RFC 3986 `pchar` bytes (including `@@` view selectors) in path segments while
  percent-encoding all unsafe and multi-byte UTF-8 octets in uppercase `%XX`.
- Percent-encodes query parameter keys/values per RFC 3986 and fragments per RFC 3986 §3.5.
"""

from std.collections.string import StringSpan
from effect import HasMemory
from ..http import MerRequest
from .lineage import inside


# ---------------------------------------------------------------------------
# 1. RFC 3986 Percent-Encoding Helpers
# ---------------------------------------------------------------------------


comptime _HEX_DECIMAL_DIGITS: Int = 10
comptime _HEX_NIBBLE_BITS: UInt8 = 4
comptime _HEX_LOW_NIBBLE_MASK: UInt8 = 0x0F
comptime _SCHEME_DELIM: StaticString = StaticString("://")


def _hex_upper(nibble: Int) -> UInt8:
    if nibble < _HEX_DECIMAL_DIGITS:
        return UInt8(ord("0") + nibble)
    return UInt8(ord("A") + (nibble - _HEX_DECIMAL_DIGITS))


def _is_rfc3986_unreserved(c: UInt8) -> Bool:
    """RFC 3986 §2.3: ALPHA / DIGIT / "-" / "." / "_" / "~"."""
    return (
        (c >= UInt8(ord("A")) and c <= UInt8(ord("Z")))
        or (c >= UInt8(ord("a")) and c <= UInt8(ord("z")))
        or (c >= UInt8(ord("0")) and c <= UInt8(ord("9")))
        or c == UInt8(ord("-"))
        or c == UInt8(ord("."))
        or c == UInt8(ord("_"))
        or c == UInt8(ord("~"))
    )


def _is_rfc3986_sub_delim(c: UInt8) -> Bool:
    """RFC 3986 §2.2 sub-delims: "!" / "$" / "&" / "'" / "(" / ")" / "*" / "+" / "," / ";" / "=".
    """
    return (
        c == UInt8(ord("!"))
        or c == UInt8(ord("$"))
        or c == UInt8(ord("&"))
        or c == UInt8(ord("'"))
        or c == UInt8(ord("("))
        or c == UInt8(ord(")"))
        or c == UInt8(ord("*"))
        or c == UInt8(ord("+"))
        or c == UInt8(ord(","))
        or c == UInt8(ord(";"))
        or c == UInt8(ord("="))
    )


def _is_path_segment_safe(c: UInt8) -> Bool:
    """RFC 3986 §3.3 `pchar` matching Pyramid `PATH_SEGMENT_SAFE = \"~!$&'()*+,;=:@\"`.
    """
    return (
        _is_rfc3986_unreserved(c)
        or _is_rfc3986_sub_delim(c)
        or c == UInt8(ord(":"))
        or c == UInt8(ord("@"))
    )


def _is_anchor_safe(c: UInt8) -> Bool:
    """RFC 3986 §3.5 fragment safe set matching Pyramid `ANCHOR_SAFE = \"/?:@!$&'()*+,;=\"`.
    """
    return (
        _is_path_segment_safe(c) or c == UInt8(ord("/")) or c == UInt8(ord("?"))
    )


def _percent_encode[is_safe: def(UInt8) thin -> Bool](text: String) -> String:
    var raw = text.as_bytes()
    var n = len(raw)
    if n == 0:
        return String("")
    var out = String(capacity_bytes=n)
    var i = 0
    while i < n:
        var run_start = i
        while i < n and is_safe(raw[i]):
            i += 1
        if i > run_start:
            out += StringSpan(unsafe_from_utf8=raw[run_start:i])
        if i < n:
            var b = raw[i]
            out += "%"
            out += chr(Int(_hex_upper(Int(b >> _HEX_NIBBLE_BITS))))
            out += chr(Int(_hex_upper(Int(b & _HEX_LOW_NIBBLE_MASK))))
            i += 1
    return out^


def quote_path_segment(segment: String) -> String:
    """RFC 3986 percent-encode one URL path segment (preserving `@@` view selectors).
    """
    return _percent_encode[_is_path_segment_safe](segment)


def quote_query_component(value: String) -> String:
    """RFC 3986 percent-encode one query key or value component (`unreserved` left bare).
    """
    return _percent_encode[_is_rfc3986_unreserved](value)


def quote_anchor(anchor: String) -> String:
    """RFC 3986 §3.5 percent-encode a URL fragment/anchor."""
    return _percent_encode[_is_anchor_safe](anchor)


def _split_simple_path(raw_path: String) -> List[String]:
    """Split an already-normalized path string (e.g. `req.virtual_root_path`) on `/`.
    """
    var raw = raw_path.as_bytes()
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


def _normalize_route_prefix(route_prefix: String) -> String:
    """Normalize `route_prefix` to `""` or `"/seg1/seg2"` (no trailing slash).
    """
    var raw = route_prefix.as_bytes()
    var n = len(raw)
    var start = 0
    var end = n
    while start < end and raw[start] == UInt8(ord("/")):
        start += 1
    while end > start and raw[end - 1] == UInt8(ord("/")):
        end -= 1
    if start >= end:
        return String("")
    var out = String(capacity_bytes=(end - start) + 1)
    out += "/"
    out += StringSpan(unsafe_from_utf8=raw[start:end])
    return out^


# ---------------------------------------------------------------------------
# 2. Pyramid `resource_path` & `resource_url`
# ---------------------------------------------------------------------------


def resource_path(
    traversed: List[String],
    virtual_root_path: List[String],
    elements: List[String] = List[String](),
    query: List[Tuple[String, String]] = List[Tuple[String, String]](),
    anchor: String = String(""),
    route_prefix: String = String(""),
) -> String:
    """Generate a relative resource path with exact Pyramid VHM stripping, RFC 3986
    percent-encoding, trailing `/` for root/containers, and `@@` view element preservation.

    Examples:
    - `traversed=[]`, `virtual_root_path=[]` -> `"/"`
    - `traversed=["docs", "intro"]`, `virtual_root_path=[]` -> `"/docs/intro/"`
    - `traversed=["cms", "docs"]`, `virtual_root_path=["cms"]` -> `"/docs/"`
    - `traversed=["cms"]`, `virtual_root_path=["cms"]` -> `"/"`
    - `traversed=["docs"]`, `elements=["@@edit"]` -> `"/docs/@@edit"`
    """
    var start_idx = 0
    if len(virtual_root_path) > 0 and inside(virtual_root_path, traversed):
        start_idx = len(virtual_root_path)

    var out = _normalize_route_prefix(route_prefix)
    out += "/"
    var total_traversed = len(traversed)
    for i in range(start_idx, total_traversed):
        out += quote_path_segment(traversed[i])
        out += "/"

    var elem_count = len(elements)
    for i in range(elem_count):
        if i > 0:
            out += "/"
        out += quote_path_segment(elements[i])

    var q_count = len(query)
    if q_count > 0:
        out += "?"
        for i in range(q_count):
            if i > 0:
                out += "&"
            ref pair = query[i]
            out += quote_query_component(pair[0])
            out += "="
            out += quote_query_component(pair[1])

    if anchor.byte_length() > 0:
        out += "#"
        out += quote_anchor(anchor)

    return out^


def resource_url_with_vroot[
    R: HasMemory & Deinitable
](
    req: MerRequest[R],
    traversed: List[String],
    virtual_root_path: List[String],
    elements: List[String] = List[String](),
    query: List[Tuple[String, String]] = List[Tuple[String, String]](),
    anchor: String = String(""),
    route_prefix: String = String(""),
) -> String:
    """Generate a fully qualified `scheme://host` resource URL using an explicit `virtual_root_path`.
    """
    var rel_path = resource_path(
        traversed,
        virtual_root_path,
        elements=elements,
        query=query,
        anchor=anchor,
        route_prefix=route_prefix,
    )
    var scheme = req.scheme()
    var host = req.host()
    var out = String(
        capacity_bytes=scheme.byte_length()
        + len(_SCHEME_DELIM.as_bytes())
        + host.byte_length()
        + rel_path.byte_length()
    )
    out += scheme
    out += _SCHEME_DELIM
    out += host
    out += rel_path
    return out^


def resource_url[
    R: HasMemory & Deinitable
](
    req: MerRequest[R],
    traversed: List[String],
    elements: List[String] = List[String](),
    query: List[Tuple[String, String]] = List[Tuple[String, String]](),
    anchor: String = String(""),
    route_prefix: String = String(""),
) -> String:
    """Generate a fully qualified `scheme://host` resource URL from `req`, automatically
    applying `req.virtual_root_path` for Pyramid VHM prefix stripping.
    """
    var vroot_segments = _split_simple_path(req.virtual_root_path)
    return resource_url_with_vroot(
        req,
        traversed,
        vroot_segments,
        elements=elements,
        query=query,
        anchor=anchor,
        route_prefix=route_prefix,
    )
