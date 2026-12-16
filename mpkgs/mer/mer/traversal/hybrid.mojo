"""Pyramid Hybrid URL Dispatch + Resource-Tree Traversal helpers for `@mpkgs/mer`
(`mer.traversal.hybrid`).

Supports both Pyramid hybrid dispatch modes:
1. Explicit `traverse="/{org}/{repo}"` route templates expanding `{key}` (and optional
   terminal `*remainder`) from route matchdict entries (failing loudly with
   `MerError.traversal_failed()` if any required key is missing — zero silent fallback).
2. Wildcard `*traverse` route patterns (e.g. `"/wiki/*traverse"`), reading `"traverse"` from
   `matchdict` or `wildcard_subpath` and normalizing with a leading `"/"`.
3. Pure URL dispatch routes (no `traverse` template and no `"traverse"` wildcard) returning `None`.
"""

from std.collections.string import StringSpan
from effect import HasMemory
from ..http import MerError, MerRequest
from .traverser import TraversalResult


# ---------------------------------------------------------------------------
# Internal Template Expansion & Normalization Helpers
# ---------------------------------------------------------------------------


def _find_matchdict_value(
    keys: List[String], vals: List[String], target: String
) -> Optional[String]:
    for i in range(len(keys)):
        if keys[i] == target:
            return vals[i].copy()
    return None


def _normalize_leading_slash(path: String) -> String:
    var b = path.as_bytes()
    if len(b) == 0:
        return String("/")
    if b[0] == UInt8(ord("/")):
        return path.copy()
    var out = String(capacity_bytes=len(b) + 1)
    out += "/"
    out += path
    return out^


def _expand_traverse_template[
    E: Movable & Deinitable
](
    traverse_template: StaticString,
    matchdict_keys: List[String],
    matchdict_vals: List[String],
    wildcard_subpath: Optional[String],
) raises MerError[E] -> String:
    """Expand every `{key}` / `{key:regex}` placeholder (and optional terminal `*name`)
    in `traverse_template` using `(matchdict_keys, matchdict_vals)` / `wildcard_subpath`.
    """
    var raw = traverse_template.as_bytes()
    var n = len(raw)
    var out = String(capacity_bytes=n)
    var i = 0
    while i < n:
        var c = raw[i]
        if c == UInt8(ord("}")):
            raise MerError[E].traversal_failed(
                String("unexpected '}' in traverse template")
            )
        if c == UInt8(ord("{")):
            var start = i + 1
            var depth = 1
            var j = start
            var colon_idx = -1
            while j < n and depth > 0:
                var cb = raw[j]
                if cb == UInt8(ord("\\")) and j + 1 < n:
                    j += 2
                    continue
                if cb == UInt8(ord("{")):
                    depth += 1
                elif cb == UInt8(ord("}")):
                    depth -= 1
                    if depth == 0:
                        break
                elif cb == UInt8(ord(":")) and depth == 1 and colon_idx < 0:
                    colon_idx = j
                j += 1
            if depth != 0:
                raise MerError[E].traversal_failed(
                    String("unclosed '{' in traverse template")
                )
            var key_end = colon_idx if colon_idx >= 0 else j
            if key_end <= start:
                raise MerError[E].traversal_failed(
                    String("empty placeholder '{}' in traverse template")
                )
            var key = String(StringSpan(unsafe_from_utf8=raw[start:key_end]))
            var maybe_val = _find_matchdict_value(
                matchdict_keys, matchdict_vals, key
            )
            if case .some(ref val) = maybe_val:
                out += val
            else:
                raise MerError[E].traversal_failed(
                    String("missing matchdict key for traverse template: ")
                    + key
                )
            i = j + 1
            continue

        if c == UInt8(ord("*")):
            var name_start = i + 1
            if name_start >= n:
                raise MerError[E].traversal_failed(
                    String("empty wildcard '*' in traverse template")
                )
            var key = String(StringSpan(unsafe_from_utf8=raw[name_start:n]))
            var maybe_val = _find_matchdict_value(
                matchdict_keys, matchdict_vals, key
            )
            if case .some(ref val) = maybe_val:
                var vb = val.as_bytes()
                if (
                    out.byte_length() > 0
                    and out.as_bytes()[out.byte_length() - 1] == UInt8(ord("/"))
                    and len(vb) > 0
                    and vb[0] == UInt8(ord("/"))
                ):
                    out += StringSpan(unsafe_from_utf8=vb[1 : len(vb)])
                else:
                    out += val
            elif case .some(ref ws) = wildcard_subpath:
                var wb = ws.as_bytes()
                if (
                    out.byte_length() > 0
                    and out.as_bytes()[out.byte_length() - 1] == UInt8(ord("/"))
                    and len(wb) > 0
                    and wb[0] == UInt8(ord("/"))
                ):
                    out += StringSpan(unsafe_from_utf8=wb[1 : len(wb)])
                else:
                    out += ws
            else:
                raise MerError[E].traversal_failed(
                    String("missing wildcard matchdict key for traverse: ")
                    + key
                )
            break

        var lit_start = i
        while (
            i < n
            and raw[i] != UInt8(ord("{"))
            and raw[i] != UInt8(ord("}"))
            and raw[i] != UInt8(ord("*"))
        ):
            i += 1
        out += StringSpan(unsafe_from_utf8=raw[lit_start:i])

    return _normalize_leading_slash(out)


# ---------------------------------------------------------------------------
# 1. Hybrid Route -> Traversal Path Extraction
# ---------------------------------------------------------------------------


def extract_hybrid_traverse_path[
    E: Movable & Deinitable = NoneType
](
    traverse_template: StaticString,
    matchdict_keys: List[String],
    matchdict_vals: List[String],
    wildcard_subpath: Optional[String],
) raises MerError[E] -> Optional[String]:
    """Compute the traversal path for a matched route under Pyramid hybrid dispatch rules.

    1. If `traverse_template` is non-empty (e.g. `traverse="/{org}/{repo}"`), expands every
       `{key}` from `(matchdict_keys, matchdict_vals)` and raises `MerError.traversal_failed()`
       if any key is missing (zero silent fallback).
    2. Else if `matchdict` contains `"traverse"` (from a `*traverse` route pattern like
       `"/wiki/*traverse"`), returns `"/" + value` (preserving a single leading `/`).
    3. Else if `wildcard_subpath` is present, returns `"/" + wildcard_subpath`.
    4. Else returns `None` (pure URL dispatch route without traversal).
    """
    if len(matchdict_keys) != len(matchdict_vals):
        raise MerError[E].traversal_failed(
            String("matchdict keys and values length mismatch")
        )

    if len(traverse_template.as_bytes()) > 0:
        return Optional[String](
            _expand_traverse_template[E](
                traverse_template,
                matchdict_keys,
                matchdict_vals,
                wildcard_subpath,
            )
        )

    var maybe_traverse = _find_matchdict_value(
        matchdict_keys, matchdict_vals, String("traverse")
    )
    if case .some(ref tval) = maybe_traverse:
        return Optional[String](_normalize_leading_slash(tval))

    if case .some(ref ws) = wildcard_subpath:
        return Optional[String](_normalize_leading_slash(ws))

    return None


def extract_hybrid_traverse_path_from_request[
    R: HasMemory & Deinitable,
    E: Movable & Deinitable = NoneType,
](
    traverse_template: StaticString,
    req: MerRequest[R],
    wildcard_subpath: Optional[String] = None,
) raises MerError[E] -> Optional[String]:
    """Extract the hybrid traversal path directly from `req`'s matchdict and optional wildcard.
    """
    var keys = List[String]()
    var vals = List[String]()
    var has_traverse_key = False
    for i in range(len(req._matchdict)):
        ref entry = req._matchdict[i]
        if entry.key == "traverse":
            has_traverse_key = True
        keys.append(entry.key.copy())
        vals.append(entry.value.copy())

    if not has_traverse_key:
        var live_traverse = req.matchdict("traverse")
        if case .some(ref tv) = live_traverse:
            keys.append(String("traverse"))
            vals.append(tv.copy())

    return extract_hybrid_traverse_path[E](
        traverse_template, keys, vals, wildcard_subpath
    )


# ---------------------------------------------------------------------------
# 2. Apply `TraversalResult` Onto `MerRequest`
# ---------------------------------------------------------------------------


def apply_traversal_to_request[
    Res: Movable & Deinitable,
    R: HasMemory & Deinitable,
](result: TraversalResult[Res], mut req: MerRequest[R]):
    """Copy Pyramid traversal outputs (`view_name`, `subpath`, `traversed`, `virtual_root_path`)
    from `result` onto `req`.
    """
    req.view_name = result.view_name.copy()
    req.subpath = result.subpath.copy()
    req.traversed = result.traversed.copy()
    req.virtual_root_path = result.virtual_root_path_string()
    req.set_context_acl_lineage(result.acl_lineage_child_to_root())
