"""Pyramid `location.py` + `traversal.py` lineage, path splitting, and tree-lookup helpers
for `@mpkgs/mer` (`mer.traversal.lineage`).

Operates on owned root-to-context lineage stacks (`List[Res]`) and `MerResourceRecord` without
cyclic pointers, reusing `effect_server_web.url_decode_utf8` for UTF-8 percent-decoding when
consumer `PreparedMemory` is supplied and explicitly rejecting `..` root-escape attempts with
HTTP `400 Bad Request` (zero silent clamps).
"""

from std.collections.string import StringSpan
from effect import PreparedMemory
from effect_server_web import WEB_ERR_MEMORY, url_decode_utf8
from ..http import HttpError, MerError
from .resource import Locatable, MerResourceRecord, SyncTraversable


# ---------------------------------------------------------------------------
# 1. Internal UTF-8 Path Segment Decoding Helpers
# ---------------------------------------------------------------------------


def _hex_nibble(b: UInt8) -> Int:
    if b >= UInt8(ord("0")) and b <= UInt8(ord("9")):
        return Int(b - UInt8(ord("0")))
    if b >= UInt8(ord("a")) and b <= UInt8(ord("f")):
        return 10 + Int(b - UInt8(ord("a")))
    if b >= UInt8(ord("A")) and b <= UInt8(ord("F")):
        return 10 + Int(b - UInt8(ord("A")))
    return -1


def _contains_nul(s: String) -> Bool:
    var b = s.as_bytes()
    for i in range(len(b)):
        if b[i] == UInt8(0):
            return True
    return False


def _decode_segment_with_memory[
    E: Movable & Deinitable
](raw: Span[mut=False, UInt8, _], memory: PreparedMemory) raises MerError[
    E
] -> String:
    """Percent-decode one RFC 3986 path segment via `effect_server_web.url_decode_utf8`.

    Splits around literal `+` bytes before calling `url_decode_utf8` so literal `+` in URL
    paths stays `+` (RFC 3986 path semantics) while `%XX` sequences decode as validated UTF-8
    inside consumer `memory`. Rejects invalid UTF-8 and NUL bytes with HTTP 400.
    """
    var n = len(raw)
    if n == 0:
        return String("")

    var has_plus = False
    for i in range(n):
        if raw[i] == UInt8(ord("+")):
            has_plus = True
            break

    var decoded: String
    if not has_plus:
        try:
            decoded = url_decode_utf8(raw, memory)
        except werr:
            if werr.kind == WEB_ERR_MEMORY:
                raise MerError[E].from_web(werr)
            raise MerError[E].http(
                HttpError.bad_request(
                    String("invalid UTF-8 percent-encoding in traversal path")
                )
            )
    else:
        decoded = String(capacity_bytes=n)
        var pos = 0
        while pos <= n:
            var plus_idx = pos
            while plus_idx < n and raw[plus_idx] != UInt8(ord("+")):
                plus_idx += 1
            if plus_idx > pos:
                try:
                    decoded += url_decode_utf8(raw[pos:plus_idx], memory)
                except werr:
                    if werr.kind == WEB_ERR_MEMORY:
                        raise MerError[E].from_web(werr)
                    raise MerError[E].http(
                        HttpError.bad_request(
                            String(
                                "invalid UTF-8 percent-encoding in traversal"
                                " path"
                            )
                        )
                    )
            if plus_idx < n:
                decoded += "+"
                pos = plus_idx + 1
            else:
                break

    if _contains_nul(decoded):
        raise MerError[E].http(
            HttpError.bad_request(
                String("NUL byte forbidden in traversal path")
            )
        )
    return decoded^


def _bytes_list_to_utf8[
    E: Movable & Deinitable
](buf: List[UInt8]) raises MerError[E] -> String:
    try:
        var valid = StringSpan(from_utf8=Span(buf))
        return String(valid)
    except err:
        _ = err
        raise MerError[E].http(
            HttpError.bad_request(
                String("invalid UTF-8 percent-encoding in traversal path")
            )
        )


def _decode_segment_pure[
    E: Movable & Deinitable
](raw: Span[mut=False, UInt8, _]) raises MerError[E] -> String:
    """Percent-decode one RFC 3986 path segment when no `PreparedMemory` handle is passed.

    Preserves literal `+`, decodes valid `%XX` byte escapes, validates strict UTF-8, and
    rejects invalid UTF-8 or NUL bytes with HTTP `400 Bad Request`.
    """
    var n = len(raw)
    if n == 0:
        return String("")

    var has_percent = False
    for i in range(n):
        if raw[i] == UInt8(0):
            raise MerError[E].http(
                HttpError.bad_request(
                    String("NUL byte forbidden in traversal path")
                )
            )
        if raw[i] == UInt8(ord("%")):
            has_percent = True

    if not has_percent:
        try:
            var valid = StringSpan(from_utf8=raw)
            return String(valid)
        except err:
            _ = err
            raise MerError[E].http(
                HttpError.bad_request(
                    String("invalid UTF-8 sequence in traversal path")
                )
            )

    var buf = List[UInt8]()
    var i = 0
    while i < n:
        if raw[i] == UInt8(ord("%")) and i + 2 < n:
            var hi = _hex_nibble(raw[i + 1])
            var lo = _hex_nibble(raw[i + 2])
            if hi >= 0 and lo >= 0:
                var byte_val = UInt8((hi << 4) | lo)
                if byte_val == UInt8(0):
                    raise MerError[E].http(
                        HttpError.bad_request(
                            String("NUL byte forbidden in traversal path")
                        )
                    )
                buf.append(byte_val)
                i += 3
                continue
        buf.append(raw[i])
        i += 1

    return _bytes_list_to_utf8[E](buf)


def _apply_decoded_segment[
    E: Movable & Deinitable
](mut clean: List[String], var segment: String) raises MerError[E]:
    """Normalize one decoded traversal segment (skip empty/`.`, pop on `..`, reject root escape).
    """
    var sb = segment.as_bytes()
    var slen = len(sb)
    if slen == 0:
        return
    if slen == 1 and sb[0] == UInt8(ord(".")):
        return
    if slen == 2 and sb[0] == UInt8(ord(".")) and sb[1] == UInt8(ord(".")):
        var n = len(clean)
        if n == 0:
            raise MerError[E].http(
                HttpError.bad_request(
                    String("traversal path escapes root via '..'")
                )
            )
        var kept = List[String]()
        for j in range(n - 1):
            kept.append(clean[j].copy())
        clean = kept^
        return
    clean.append(segment^)


# ---------------------------------------------------------------------------
# 2. Traversal Path Splitting & Normalization (`split_traversal_path`)
# ---------------------------------------------------------------------------


def split_traversal_path[
    E: Movable & Deinitable = NoneType
](path: String, memory: PreparedMemory) raises MerError[E] -> List[String]:
    """Split `path` on `/`, URL-decode each segment as UTF-8 via `effect_server_web.url_decode_utf8`
    in consumer `memory`, strip empty/`.` segments, resolve `..`, and reject `..` escaping above
    root with `HttpError.bad_request()`.
    """
    var raw = path.as_bytes()
    var n = len(raw)
    var clean = List[String]()
    var pos = 0
    while pos < n:
        while pos < n and raw[pos] == UInt8(ord("/")):
            pos += 1
        if pos >= n:
            break
        var start = pos
        while pos < n and raw[pos] != UInt8(ord("/")):
            pos += 1
        var decoded = _decode_segment_with_memory[E](raw[start:pos], memory)
        _apply_decoded_segment[E](clean, decoded^)
    return clean^


def split_traversal_path[
    E: Movable & Deinitable = NoneType
](path: String) raises MerError[E] -> List[String]:
    """Split `path` on `/`, URL-decode each segment as strict UTF-8, strip empty/`.` segments,
    resolve `..`, and reject `..` escaping above root with `HttpError.bad_request()`.
    """
    var raw = path.as_bytes()
    var n = len(raw)
    var clean = List[String]()
    var pos = 0
    while pos < n:
        while pos < n and raw[pos] == UInt8(ord("/")):
            pos += 1
        if pos >= n:
            break
        var start = pos
        while pos < n and raw[pos] != UInt8(ord("/")):
            pos += 1
        var decoded = _decode_segment_pure[E](raw[start:pos])
        _apply_decoded_segment[E](clean, decoded^)
    return clean^


# ---------------------------------------------------------------------------
# 3. Pyramid `location.py` & `traversal.py` Lineage Helpers
# ---------------------------------------------------------------------------


def lineage[Res: Copyable](chain_root_to_ctx: List[Res]) -> List[Res]:
    """Return resources in exact Pyramid child-to-root order (`[context, parent, ..., root]`).
    """
    var n = len(chain_root_to_ctx)
    var out = List[Res]()
    for i in range(n):
        var idx = n - 1 - i
        out.append(chain_root_to_ctx[idx].copy())
    return out^


def inside(ancestor_path: List[String], candidate_path: List[String]) -> Bool:
    """Return True iff `ancestor_path` is a prefix of or equal to `candidate_path`.
    """
    var an = len(ancestor_path)
    var cn = len(candidate_path)
    if an > cn:
        return False
    for i in range(an):
        if ancestor_path[i] != candidate_path[i]:
            return False
    return True


def inside_records(
    ancestor: MerResourceRecord, candidate: MerResourceRecord
) -> Bool:
    """Return True iff `candidate` is located at or beneath `ancestor` in the resource tree.
    """
    return inside(ancestor.lineage_names, candidate.lineage_names)


def find_root[
    Res: Copyable,
    E: Movable & Deinitable = NoneType,
](chain_root_to_ctx: List[Res]) raises MerError[E] -> Res:
    """Return the root resource from a root-to-context lineage chain; raises on empty lineage.
    """
    if len(chain_root_to_ctx) == 0:
        raise MerError[E].traversal_failed(
            String("cannot find root of empty resource lineage")
        )
    return chain_root_to_ctx[0].copy()


def resource_path_tuple[
    Res: Locatable & Copyable
](chain_root_to_ctx: List[Res]) -> List[String]:
    """Return canonical path segments from root to context (`[]` for root; `["a", "b"]` for `/a/b`).
    """
    var n = len(chain_root_to_ctx)
    if n <= 1:
        return List[String]()
    var out = List[String]()
    for i in range(1, n):
        out.append(chain_root_to_ctx[i].resource_name())
    return out^


def resource_path_tuple_with_elements[
    Res: Locatable & Copyable
](chain_root_to_ctx: List[Res], elements: List[String]) -> List[String]:
    """Return canonical path segments from root to context with additional `elements` appended.
    """
    var out = resource_path_tuple(chain_root_to_ctx)
    for i in range(len(elements)):
        out.append(elements[i].copy())
    return out^


def _walk_sync_segments[
    Res: SyncTraversable & Copyable,
    E: Movable & Deinitable,
](root: Res, segments: List[String]) raises MerError[E] -> Tuple[
    Res, List[Res]
]:
    var chain = List[Res]()
    chain.append(root.copy())
    var current = root.copy()
    for i in range(len(segments)):
        ref seg = segments[i]
        var maybe_child = current.lookup_child(seg)
        if maybe_child:
            var child = maybe_child.take()
            chain.append(child.copy())
            current = child^
        else:
            raise MerError[E].not_found(
                String("resource not found at segment: ") + seg
            )
    return (current^, chain^)


def find_resource[
    Res: SyncTraversable & Copyable,
    E: Movable & Deinitable = NoneType,
](root: Res, path: String) raises MerError[E] -> Tuple[Res, List[Res]]:
    """Resolve `path` (absolute `/` or relative, handling `.` and `..`) from `root`.

    Returns `(context, chain_root_to_ctx)`. Raises `MerError.not_found()` if any segment
    is missing, or `HttpError.bad_request()` if `..` escapes above `root` or UTF-8 is invalid.
    """
    var segments = split_traversal_path[E](path)
    return _walk_sync_segments[Res, E](root, segments)


def find_resource[
    Res: SyncTraversable & Copyable,
    E: Movable & Deinitable = NoneType,
](root: Res, path: String, memory: PreparedMemory) raises MerError[E] -> Tuple[
    Res, List[Res]
]:
    """Resolve `path` from `root` decoding segments through `effect_server_web.url_decode_utf8`
    inside consumer `memory`.
    """
    var segments = split_traversal_path[E](path, memory)
    return _walk_sync_segments[Res, E](root, segments)
