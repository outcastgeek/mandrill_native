"""Shared HTTP byte/span helpers: `.rodata` views, ETag matching, UTF-8-safe form/query/cookie parsing.

Consolidates duplicated helpers across `assets.mojo`, `i18n.mojo`, `output_cache.mojo`,
and consumer web apps without `chr()` UTF-8 corruption or ambient allocations.
"""

from std.collections.string import StringSpan
from std.ffi import c_size_t
from effect import MemoryError, PreparedMemory
from effect.encoding.owned import EncodingBytes
from .errors import WebError


def rodata_str_span(
    addr: c_size_t, length: Int
) -> StringSpan[ImmUnsafeUntrackedOrigin]:
    """Construct a safe zero-copy `StringSpan` over compiled `.rodata` UTF-8 bytes.
    """
    if addr == c_size_t(0) or length <= 0:
        var empty_addr = Int(StaticString(" ").as_bytes().unsafe_ptr())
        return StringSpan(
            unsafe_from_utf8=Span[UInt8, ImmUnsafeUntrackedOrigin](
                unsafe_ptr=Pointer[UInt8, ImmUnsafeUntrackedOrigin](
                    unsafe_from_address=empty_addr
                ),
                length=0,
            )
        )
    return StringSpan(
        unsafe_from_utf8=Span[UInt8, ImmUnsafeUntrackedOrigin](
            unsafe_ptr=Pointer[UInt8, ImmUnsafeUntrackedOrigin](
                unsafe_from_address=Int(addr)
            ),
            length=length,
        )
    )


def span_eq_str(a: StringSpan, b: StringSpan) -> Bool:
    return span_eq(a.as_bytes(), b.as_bytes())


def etag_matches_str(inm: StringSpan, etag: StringSpan) -> Bool:
    return etag_matches_if_none_match(inm, etag.as_bytes())


def span_eq(a: Span[mut=False, UInt8, _], b: Span[mut=False, UInt8, _]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def strip_etag_token[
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


def etag_matches_if_none_match(
    header_val: StringSpan, etag_bytes: Span[mut=False, UInt8, _]
) -> Bool:
    """RFC 9110 weak/strong `If-None-Match` comparison (supports comma-separated tags and `*`).
    """
    var target = strip_etag_token(etag_bytes)
    var hb = header_val.as_bytes()
    var n = len(hb)
    var pos = 0
    while pos < n:
        var seg_start = pos
        while pos < n and hb[pos] != UInt8(ord(",")):
            pos += 1
        var tok = strip_etag_token(hb[seg_start:pos])
        if len(tok) == 1 and tok[0] == UInt8(ord("*")):
            return True
        if span_eq(tok, target):
            return True
        if pos < n and hb[pos] == UInt8(ord(",")):
            pos += 1
    return False


def query_param_value(query: StringSpan, key: StaticString) -> String:
    """Extract raw query parameter value for `key` from `a=1&lang=fr-CA&b=2`."""
    var qb = query.as_bytes()
    var kb = key.as_bytes()
    var n = len(qb)
    var m = len(kb)
    var pos = 0
    while pos < n:
        var start = pos
        while pos < n and qb[pos] != UInt8(ord("&")):
            pos += 1
        var eq = -1
        for i in range(start, pos):
            if qb[i] == UInt8(ord("=")):
                eq = i
                break
        if eq >= 0 and (eq - start) == m:
            var matched = True
            for j in range(m):
                if qb[start + j] != kb[j]:
                    matched = False
                    break
            if matched:
                var val = qb[eq + 1 : pos]
                return String(StringSpan(unsafe_from_utf8=val))
        if pos < n and qb[pos] == UInt8(ord("&")):
            pos += 1
    return String("")


def cookie_header_value(
    cookie_header: StringSpan, name: StaticString
) -> String:
    """Extract cookie value for `name` from a `Cookie` request header."""
    var cb = cookie_header.as_bytes()
    var nb = name.as_bytes()
    var n = len(cb)
    var m = len(nb)
    var pos = 0
    while pos < n:
        while pos < n and (
            cb[pos] == UInt8(32) or cb[pos] == UInt8(9) or cb[pos] == UInt8(59)
        ):
            pos += 1
        var start = pos
        while pos < n and cb[pos] != UInt8(59):
            pos += 1
        var end = pos
        while end > start and (
            cb[end - 1] == UInt8(32) or cb[end - 1] == UInt8(9)
        ):
            end -= 1
        var eq = -1
        for i in range(start, end):
            if cb[i] == UInt8(ord("=")):
                eq = i
                break
        if eq >= 0 and (eq - start) == m:
            var matched = True
            for j in range(m):
                if cb[start + j] != nb[j]:
                    matched = False
                    break
            if matched:
                var val = cb[eq + 1 : end]
                return String(StringSpan(unsafe_from_utf8=val))
    return String("")


def extract_cookie_pair(set_cookie_header: StringSpan) -> String:
    """Extract the leading `name=value` pair before the first `;` attribute separator (UTF-8 safe).
    """
    var bytes = set_cookie_header.as_bytes()
    var end = len(bytes)
    for i in range(len(bytes)):
        if bytes[i] == UInt8(59):  # ';'
            end = i
            break
    return String(StringSpan(unsafe_from_utf8=bytes[0:end]))


def _hex_nibble(b: UInt8) -> Int:
    if b >= UInt8(ord("0")) and b <= UInt8(ord("9")):
        return Int(b - UInt8(ord("0")))
    if b >= UInt8(ord("a")) and b <= UInt8(ord("f")):
        return 10 + Int(b - UInt8(ord("a")))
    if b >= UInt8(ord("A")) and b <= UInt8(ord("F")):
        return 10 + Int(b - UInt8(ord("A")))
    return -1


def url_decode_bytes(
    raw: Span[mut=False, UInt8, _], memory: PreparedMemory
) raises MemoryError -> EncodingBytes:
    """Percent-decode `application/x-www-form-urlencoded` raw bytes into regional `EncodingBytes`.

    Preserves multi-byte UTF-8 byte sequences intact (never uses `chr(byte)`).
    """
    var n = len(raw)
    var out = EncodingBytes(memory)
    out.reserve_exact(n)
    var i = 0
    while i < n:
        if raw[i] == UInt8(ord("+")):
            out.append(UInt8(ord(" ")))
            i += 1
        elif raw[i] == UInt8(ord("%")) and i + 2 < n:
            var hi = _hex_nibble(raw[i + 1])
            var lo = _hex_nibble(raw[i + 2])
            if hi >= 0 and lo >= 0:
                out.append(UInt8((hi << 4) | lo))
                i += 3
            else:
                out.append(raw[i])
                i += 1
        else:
            out.append(raw[i])
            i += 1
    return out^


def url_decode_utf8(
    raw: Span[mut=False, UInt8, _], memory: PreparedMemory
) raises WebError -> String:
    """Percent-decode raw bytes via `EncodingBytes` and validate UTF-8 without byte corruption.

    Propagates `MemoryError` as `WebError.memory` and rejects invalid UTF-8 sequences with
    `WebError.metadata` instead of silently returning an empty string.
    """
    var decoded: EncodingBytes
    try:
        decoded = url_decode_bytes(raw, memory)
    except mem_err:
        raise WebError.memory(mem_err)
    var bytes = decoded.as_slice()
    try:
        var valid = StringSpan(from_utf8=bytes)
        return String(valid)
    except utf8_err:
        _ = utf8_err
        raise WebError.metadata(
            String("invalid UTF-8 sequence in percent-decoded value")
        )


def extract_form_field(
    body: StringSpan, key: StaticString, memory: PreparedMemory
) raises WebError -> String:
    """Extract and UTF-8-safely percent-decode a field from `application/x-www-form-urlencoded`.
    """
    var b = body.as_bytes()
    var n = len(b)
    var kb = key.as_bytes()
    var klen = len(kb)
    var pos = 0
    while pos < n:
        var start = pos
        while pos < n and b[pos] != UInt8(ord("&")):
            pos += 1
        var end = pos
        if pos < n and b[pos] == UInt8(ord("&")):
            pos += 1
        var eq = -1
        for i in range(start, end):
            if b[i] == UInt8(ord("=")):
                eq = i
                break
        if eq >= 0 and (eq - start) == klen:
            var ok = True
            for j in range(klen):
                if b[start + j] != kb[j]:
                    ok = False
                    break
            if ok:
                return url_decode_utf8(b[eq + 1 : end], memory)
    return String("")


def ascii_lower_byte(c: UInt8) -> UInt8:
    """Lowercase one ASCII `A..Z` byte; leaves all other bytes (including UTF-8 >= 0x80) untouched.
    """
    if c >= UInt8(65) and c <= UInt8(90):
        return c + UInt8(32)
    return c


def ascii_lower_eq(a: Span[mut=False, UInt8, _], b: StaticString) -> Bool:
    """Case-insensitive ASCII byte comparison against a `StaticString`."""
    return ascii_lower_eq_spans(a, b.as_bytes())


def ascii_lower_eq_spans(
    a: Span[mut=False, UInt8, _], b: Span[mut=False, UInt8, _]
) -> Bool:
    """Case-insensitive ASCII byte comparison between two byte spans."""
    var n = len(b)
    if len(a) != n:
        return False
    for i in range(n):
        if ascii_lower_byte(a[i]) != ascii_lower_byte(b[i]):
            return False
    return True


def ascii_lower_utf8(s: StringSpan) -> String:
    """Lowercase ASCII `A..Z` bytes while splicing non-uppercase UTF-8 spans losslessly.

    Never passes raw UTF-8 bytes >= 0x80 to `chr()`, avoiding UTF-8 corruption.
    """
    var b = s.as_bytes()
    var n = len(b)
    var out = String(capacity_bytes=n)
    var i = 0
    while i < n:
        var run_start = i
        while i < n and not (b[i] >= UInt8(65) and b[i] <= UInt8(90)):
            i += 1
        if i > run_start:
            out += StringSpan(unsafe_from_utf8=b[run_start:i])
        if i < n:
            out += chr(Int(b[i] + UInt8(32)))
            i += 1
    return out^


def ascii_lower_copy(
    s: StringSpan, memory: PreparedMemory
) raises MemoryError -> String:
    """Lowercase ASCII `A..Z` bytes into regional `EncodingBytes`, preserving UTF-8 verbatim.
    """
    var b = s.as_bytes()
    var out = EncodingBytes(memory)
    out.reserve_exact(len(b))
    for i in range(len(b)):
        out.append(ascii_lower_byte(b[i]))
    return String(StringSpan(unsafe_from_utf8=out.as_slice()))
