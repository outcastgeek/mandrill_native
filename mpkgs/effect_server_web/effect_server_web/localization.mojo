"""100% pure-Mojo BCP 47 localization, cycle-free `CultureSet`, hot-reloadable `CatalogRuntime`,
`PinnedCatalog`, and RFC 9110 `Accept-Language` negotiation (0 FFI hops).

Mirrors `crates/effect_server_web/src/localization/`:
- `StaticCultureId[Tag]` (`comptime assert` validating RFC 5646 / BCP 47 syntax!)
- `CultureId`: validated runtime BCP 47 culture tag normalized to lowercase
- `CultureSet`: explicit parent fallback DAG detecting and rejecting cycles
- `CatalogLimits`, `MessageContract`, `Template`: bounded contract-checked templates
- `CatalogRuntime`: hot-reloadable immutable catalog generations (failed reload preserves last good generation)
- `PinnedCatalog`: pins one immutable generation + culture, formats contract messages, emits `Content-Language` & `Vary: Accept-Language`
- `LocalePreferences`: `Accept-Language` quality-factor (`q=`) negotiator
"""

from std.collections.string import StringSpan
from effect import (
    Effect,
    EffectConstruction,
    HasMemory,
    HasSynchronizedRef,
    MemoryError,
    Outcome,
    PreparedMemory,
    RunContext,
    SharedSlot,
    SynchronizedRef,
    SynchronizedRefAcquire,
    SynchronizedRefError,
    SynchronizedRefMemory,
    SynchronizedRefWrite,
    SynchronizedSnapshot,
    modify_synchronized_ref,
)
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from ._http_util import ascii_lower_byte, ascii_lower_eq_spans, ascii_lower_utf8
from .errors import WebError


# ---------------------------------------------------------------------------
# 1. RFC 5646 / BCP 47 Language Tag Validator (Comptime + Runtime)
# ---------------------------------------------------------------------------


def _is_alpha(c: UInt8) -> Bool:
    return (c >= UInt8(65) and c <= UInt8(90)) or (
        c >= UInt8(97) and c <= UInt8(122)
    )


def _is_digit(c: UInt8) -> Bool:
    return c >= UInt8(48) and c <= UInt8(57)


def _is_alnum(c: UInt8) -> Bool:
    return _is_alpha(c) or _is_digit(c)


def _to_lower_byte(c: UInt8) -> UInt8:
    return ascii_lower_byte(c)


def _subtag_all_alpha(b: Span[UInt8, _], s: Int, e: Int) -> Bool:
    for i in range(s, e):
        if not _is_alpha(b[i]):
            return False
    return True


def _subtag_all_digit(b: Span[UInt8, _], s: Int, e: Int) -> Bool:
    for i in range(s, e):
        if not _is_digit(b[i]):
            return False
    return True


def _subtag_all_alnum(b: Span[UInt8, _], s: Int, e: Int) -> Bool:
    for i in range(s, e):
        if not _is_alnum(b[i]):
            return False
    return True


def _subtags_eq_ci(
    b: Span[UInt8, _], s1: Int, e1: Int, s2: Int, e2: Int
) -> Bool:
    if (e1 - s1) != (e2 - s2):
        return False
    for i in range(e1 - s1):
        if _to_lower_byte(b[s1 + i]) != _to_lower_byte(b[s2 + i]):
            return False
    return True


def _next_subtag(b: Span[UInt8, _], pos: Int) -> Tuple[Int, Int, Int]:
    var n = len(b)
    var e = pos
    while e < n and b[e] != UInt8(ord("-")):
        e += 1
    var nxt = e + 1 if e < n else e
    return (pos, e, nxt)


def is_valid_bcp47_bytes(b: Span[UInt8, _]) -> Bool:
    """Validate RFC 5646 / BCP 47 language tag syntax (pure, zero heap allocation, comptime + runtime).
    """
    var n = len(b)
    if n == 0:
        return False
    # Reject leading or trailing hyphen immediately.
    if b[0] == UInt8(ord("-")) or b[n - 1] == UInt8(ord("-")):
        return False
    # Validate ASCII alnum-hyphen syntax, reject "--", and enforce 1..=8 byte subtag length.
    var scan = 0
    var subtag_count = 0
    while scan < n:
        var s = scan
        while scan < n and b[scan] != UInt8(ord("-")):
            if not _is_alnum(b[scan]):
                return False
            scan += 1
        var e = scan
        if e == s or (e - s) > 8:
            return False
        subtag_count += 1
        if scan < n and b[scan] == UInt8(ord("-")):
            scan += 1
    if subtag_count == 0:
        return False

    var s0, e0, pos = _next_subtag(b, 0)
    var len0 = e0 - s0

    # Private-use tag: `x-...`
    if len0 == 1 and _to_lower_byte(b[s0]) == UInt8(ord("x")):
        if pos >= n:
            return False
        while pos < n:
            var ps, pe, pnxt = _next_subtag(b, pos)
            var l = pe - ps
            if l < 1 or l > 8 or not _subtag_all_alnum(b, ps, pe):
                return False
            pos = pnxt
        return True

    # Irregular grandfathered `i-...`
    if len0 == 1 and _to_lower_byte(b[s0]) == UInt8(ord("i")):
        if pos >= n:
            return False
        var s1, e1, nxt1 = _next_subtag(b, pos)
        return nxt1 >= n and _subtag_all_alpha(b, s1, e1)

    # Primary language subtag: 2..=8 ASCII alphabetic
    if len0 < 2 or len0 > 8 or not _subtag_all_alpha(b, s0, e0):
        return False

    # Optional up to 3 extlang subtags (3 ASCII alpha each) when primary language len <= 3
    if len0 <= 3:
        var ext_count = 0
        while pos < n and ext_count < 3:
            var es, ee, enxt = _next_subtag(b, pos)
            if (ee - es) == 3 and _subtag_all_alpha(b, es, ee):
                pos = enxt
                ext_count += 1
            else:
                break

    # Optional script subtag (4 ASCII alpha)
    if pos < n:
        var ss, se, snxt = _next_subtag(b, pos)
        if (se - ss) == 4 and _subtag_all_alpha(b, ss, se):
            pos = snxt

    # Optional region subtag (2 ASCII alpha OR 3 ASCII digits)
    if pos < n:
        var rs, re, rnxt = _next_subtag(b, pos)
        var rl = re - rs
        if (rl == 2 and _subtag_all_alpha(b, rs, re)) or (
            rl == 3 and _subtag_all_digit(b, rs, re)
        ):
            pos = rnxt

    # Optional variants (5..=8 alnum OR digit + 3 alnum), forbidding duplicates
    var var_start_pos = pos
    while pos < n:
        var vs, ve, vnxt = _next_subtag(b, pos)
        var vl = ve - vs
        var is_var = (
            (vl >= 5 and vl <= 8) or (vl == 4 and _is_digit(b[vs]))
        ) and _subtag_all_alnum(b, vs, ve)
        if not is_var:
            break
        var prev_pos = var_start_pos
        while prev_pos < pos:
            var ps, pe, pnxt = _next_subtag(b, prev_pos)
            if _subtags_eq_ci(b, ps, pe, vs, ve):
                return False
            prev_pos = pnxt
        pos = vnxt

    # Optional extensions and trailing private-use `x-...` (36 ASCII alnum singletons fit in UInt64 bitmask)
    var seen_singletons = UInt64(0)
    while pos < n:
        var xs, xe, xnxt = _next_subtag(b, pos)
        if (xe - xs) != 1 or not _is_alnum(b[xs]):
            return False
        var singleton = _to_lower_byte(b[xs])
        pos = xnxt
        if singleton == UInt8(ord("x")):
            if pos >= n:
                return False
            while pos < n:
                var ps, pe, pnxt = _next_subtag(b, pos)
                var pl = pe - ps
                if pl < 1 or pl > 8 or not _subtag_all_alnum(b, ps, pe):
                    return False
                pos = pnxt
            return True
        var bit_idx: UInt64
        if _is_digit(singleton):
            bit_idx = UInt64(singleton - UInt8(48))
        else:
            bit_idx = UInt64(10) + UInt64(singleton - UInt8(97))
        var bit = UInt64(1) << bit_idx
        if (seen_singletons & bit) != UInt64(0):
            return False
        seen_singletons |= bit
        var ext_subtags = 0
        while pos < n:
            var es, ee, enxt = _next_subtag(b, pos)
            var el = ee - es
            if el < 2 or el > 8 or not _subtag_all_alnum(b, es, ee):
                break
            pos = enxt
            ext_subtags += 1
        if ext_subtags == 0:
            return False

    return True


def is_valid_bcp47_tag(tag: StaticString) -> Bool:
    """Compile-time callable RFC 5646 / BCP 47 language tag validator."""
    return is_valid_bcp47_bytes(tag.as_bytes())


struct StaticCultureId[Tag: StaticString](
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Compile-time validated BCP 47 culture tag (`comptime assert` rejects malformed tags).
    """

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        comptime assert is_valid_bcp47_tag(
            Self.Tag
        ), "Invalid RFC 5646 / BCP 47 culture tag"

    @staticmethod
    def tag() -> StaticString:
        return Self.Tag

    def to_culture_id(self) raises WebError -> CultureId:
        return CultureId.parse(StringSpan(Self.Tag))


def _normalize_lower(s: StringSpan) -> String:
    return ascii_lower_utf8(s)


struct CultureId(Copyable, Equatable, Movable, UnsafeAuditedCapture, Writable):
    """Validated lowercase BCP 47 culture identity."""

    var value: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var normalized: String):
        self.value = normalized^

    def __init__(out self, *, copy: Self):
        self.value = copy.value.copy()

    @staticmethod
    def parse(tag: StringSpan) raises WebError -> Self:
        if not is_valid_bcp47_bytes(tag.as_bytes()):
            raise WebError.localization(
                String("invalid RFC 5646 / BCP 47 culture tag")
            )
        return Self(_normalize_lower(tag))

    def as_str(self) -> String:
        return self.value.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.value == other.value

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.value)

    def write_repr_to(self, mut writer: Some[Writer]):
        writer.write("CultureId(", self.value, ")")


# ---------------------------------------------------------------------------
# 2. Cycle-Free Fallback DAG `CultureSet`
# ---------------------------------------------------------------------------


struct CultureParentEdge(Copyable, Movable, UnsafeAuditedCapture):
    var child: CultureId
    var parent: CultureId

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var child: CultureId, var parent: CultureId):
        self.child = child^
        self.parent = parent^

    def __init__(out self, *, copy: Self):
        self.child = copy.child.copy()
        self.parent = copy.parent.copy()


struct _CultureChainEntry(Copyable, Movable):
    var culture: CultureId
    var precedence: List[CultureId]

    def __init__(
        out self, var culture: CultureId, var precedence: List[CultureId]
    ):
        self.culture = culture^
        self.precedence = precedence^

    def __init__(out self, *, copy: Self):
        self.culture = copy.culture.copy()
        self.precedence = copy.precedence.copy()


struct CultureSet(Copyable, Movable, UnsafeAuditedCapture):
    """Supported cultures and explicit cycle-free parent fallback DAG."""

    var _entries: List[_CultureChainEntry]
    var _fallback: CultureId

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var supported: List[CultureId],
        var parents: List[CultureParentEdge],
        var fallback: CultureId,
    ) raises WebError:
        if len(supported) == 0:
            raise WebError.localization(
                String("CultureSet requires at least one supported culture")
            )
        # Reject duplicates in supported
        for i in range(len(supported)):
            for j in range(i + 1, len(supported)):
                if supported[i] == supported[j]:
                    raise WebError.localization(
                        String("duplicate culture in CultureSet")
                    )
        # Verify fallback is in supported
        var has_fallback = False
        for i in range(len(supported)):
            if supported[i] == fallback:
                has_fallback = True
                break
        if not has_fallback:
            raise WebError.localization(
                String("CultureSet fallback must be in supported cultures")
            )
        # Validate parent edges: both endpoints supported, no duplicate child
        for i in range(len(parents)):
            var c_ok = False
            var p_ok = False
            for k in range(len(supported)):
                if supported[k] == parents[i].child:
                    c_ok = True
                if supported[k] == parents[i].parent:
                    p_ok = True
            if not c_ok or not p_ok:
                raise WebError.localization(
                    String(
                        "CultureSet parent edge references unsupported culture"
                    )
                )
            for j in range(i + 1, len(parents)):
                if parents[i].child == parents[j].child:
                    raise WebError.localization(
                        String(
                            "CultureSet forbids multiple parents for one"
                            " culture"
                        )
                    )

        # Build and cycle-check fallback chain for every supported culture
        var entries = List[_CultureChainEntry](capacity=len(supported))
        for i in range(len(supported)):
            var chain = List[CultureId]()
            chain.append(supported[i].copy())
            var current = supported[i].copy()
            while True:
                var found_parent = -1
                for e_idx in range(len(parents)):
                    if parents[e_idx].child == current:
                        found_parent = e_idx
                        break
                if found_parent < 0:
                    break
                var next_c = parents[found_parent].parent.copy()
                # Cycle detection: if `next_c` already appears in `chain` -> reject!
                for c_idx in range(len(chain)):
                    if chain[c_idx] == next_c:
                        raise WebError.localization(
                            String("CultureSet parent cycle detected")
                        )
                chain.append(next_c.copy())
                current = next_c^
            var chain_has_fb = False
            for c_idx in range(len(chain)):
                if chain[c_idx] == fallback:
                    chain_has_fb = True
                    break
            if not chain_has_fb:
                chain.append(fallback.copy())
            entries.append(_CultureChainEntry(supported[i].copy(), chain^))

        self._entries = entries^
        self._fallback = fallback^

    def __init__(out self, *, copy: Self):
        self._entries = copy._entries.copy()
        self._fallback = copy._fallback.copy()

    def _find_entry_index(self, culture: CultureId) -> Int:
        for i in range(len(self._entries)):
            if self._entries[i].culture == culture:
                return i
        return -1

    def contains(self, culture: CultureId) -> Bool:
        return self._find_entry_index(culture) >= 0

    def contains_tag_ci(self, tag: StringSpan) -> Bool:
        """Return True when `tag` matches a supported BCP 47 culture tag (ASCII case-insensitive, zero allocations).
        """
        var raw = tag.as_bytes()
        if not is_valid_bcp47_bytes(raw):
            return False
        for i in range(len(self._entries)):
            if ascii_lower_eq_spans(
                self._entries[i].culture.value.as_bytes(), raw
            ):
                return True
        return False

    def canonical_tag(self, tag: StringSpan) -> Optional[String]:
        """Return the registered canonical `CultureId` string for `tag` (ASCII case-insensitive), or `None` if unsupported.
        """
        var raw = tag.as_bytes()
        if not is_valid_bcp47_bytes(raw):
            return None
        for i in range(len(self._entries)):
            if ascii_lower_eq_spans(
                self._entries[i].culture.value.as_bytes(), raw
            ):
                return self._entries[i].culture.as_str()
        return None

    def fallback(self) -> CultureId:
        return self._fallback.copy()

    def supported_count(self) -> Int:
        return len(self._entries)

    def supported_at(self, idx: Int) -> CultureId:
        return self._entries[idx].culture.copy()

    def precedence(self, culture: CultureId) raises WebError -> List[CultureId]:
        for i in range(len(self._entries)):
            if self._entries[i].culture == culture:
                return self._entries[i].precedence.copy()
        raise WebError.localization(String("unsupported culture"))


# ---------------------------------------------------------------------------
# 3. `CatalogLimits`, `MessageContract`, `Template`, `CatalogRuntime`, `PinnedCatalog`
# ---------------------------------------------------------------------------


@fieldwise_init
struct CatalogLimits(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Explicit bounded catalog limits (zero hidden defaults)."""

    var max_keys: Int
    var max_template_bytes: Int
    var max_rendered_bytes: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @staticmethod
    def create(
        max_keys: Int, max_template_bytes: Int, max_rendered_bytes: Int
    ) raises WebError -> Self:
        if max_keys <= 0 or max_template_bytes <= 0 or max_rendered_bytes <= 0:
            raise WebError.localization(
                String(
                    "CatalogLimits requires positive max_keys,"
                    " max_template_bytes, and max_rendered_bytes"
                )
            )
        return Self(max_keys, max_template_bytes, max_rendered_bytes)


struct MessageContract(Copyable, Movable, UnsafeAuditedCapture):
    """Declares a message key and its exact allowed placeholder argument names.
    """

    var key: String
    var argument_names: List[String]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var key: String,
        var argument_names: List[String] = List[String](),
    ) raises WebError:
        if len(key.as_bytes()) == 0:
            raise WebError.localization(
                String("MessageContract key must be non-empty")
            )
        self.key = key^
        self.argument_names = argument_names^

    def __init__(out self, *, copy: Self):
        self.key = copy.key.copy()
        self.argument_names = copy.argument_names.copy()

    def allows_argument(self, name: StringSpan) -> Bool:
        for i in range(len(self.argument_names)):
            if self.argument_names[i] == name:
                return True
        return False


struct TemplateArg(Copyable, Movable, UnsafeAuditedCapture):
    var name: String
    var value: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var name: String, var value: String):
        self.name = name^
        self.value = value^

    def __init__(out self, *, copy: Self):
        self.name = copy.name.copy()
        self.value = copy.value.copy()


struct CountingWriter[W: Writer, o: MutOrigin](Movable, Writer):
    """Zero-allocation `Writer` wrapper counting UTF-8 bytes forwarded to `W`.
    """

    var _inner: Pointer[Self.W, Self.o]
    var bytes_written: Int

    def __init__(out self, inner: Pointer[Self.W, Self.o]):
        self._inner = inner
        self.bytes_written = 0

    def write_string(mut self, text: StringSpan):
        self.bytes_written += len(text.as_bytes())
        self._inner[].write_string(text)


trait TemplateArgLookup:
    """Zero-allocation placeholder argument resolver streaming values directly into a `Writer`.
    """

    def write_arg[W: Writer](self, name: StringSpan, mut out: W) -> Bool:
        ...


struct _ListArgLookup[o: ImmOrigin](TemplateArgLookup):
    var _args: Pointer[List[TemplateArg], Self.o]

    def __init__(out self, args: Pointer[List[TemplateArg], Self.o]):
        self._args = args

    def write_arg[W: Writer](self, name: StringSpan, mut out: W) -> Bool:
        ref args = self._args[]
        for a_idx in range(len(args)):
            if args[a_idx].name == name:
                out.write_string(StringSpan(args[a_idx].value))
                return True
        return False


struct Template(Copyable, Movable, UnsafeAuditedCapture):
    """Validated `{arg}` message template checked against `MessageContract` & `CatalogLimits`.
    """

    var raw: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, var raw: String):
        self.raw = raw^

    def __init__(out self, *, copy: Self):
        self.raw = copy.raw.copy()

    @staticmethod
    def parse(
        var text: String, contract: MessageContract, limits: CatalogLimits
    ) raises WebError -> Self:
        var b = text.as_bytes()
        var n = len(b)
        if n > limits.max_template_bytes:
            raise WebError.localization(
                String("template exceeds CatalogLimits.max_template_bytes")
            )
        var i = 0
        while i < n:
            var c = b[i]
            if c == UInt8(ord("{")):
                if i + 1 < n and b[i + 1] == UInt8(ord("{")):
                    i += 2
                    continue
                var start = i + 1
                var end = start
                while end < n and b[end] != UInt8(ord("}")):
                    if b[end] == UInt8(ord("{")):
                        raise WebError.localization(
                            String("nested '{' inside template placeholder")
                        )
                    end += 1
                if end >= n or end == start:
                    raise WebError.localization(
                        String("unclosed or empty template placeholder")
                    )
                var ph_span = Span[UInt8, _](
                    unsafe_ptr=b.unsafe_ptr().unsafe_offset(start),
                    length=end - start,
                )
                var ph_name = StringSpan(unsafe_from_utf8=ph_span)
                if not contract.allows_argument(ph_name):
                    raise WebError.localization(
                        String("template placeholder violates MessageContract")
                    )
                i = end + 1
            elif c == UInt8(ord("}")):
                if i + 1 < n and b[i + 1] == UInt8(ord("}")):
                    i += 2
                    continue
                raise WebError.localization(
                    String("unmatched '}' in message template")
                )
            else:
                i += 1
        return Self(text^)

    def render_static_into[
        W: Writer
    ](self, max_rendered_bytes: Int, mut out: W) raises WebError:
        """Stream a zero-argument template directly into `out` with zero heap allocations.

        Pre-validates syntax and byte limits so failures raise without emitting partial output.
        """
        if max_rendered_bytes < 0:
            raise WebError.response_limit(max_rendered_bytes, 0)
        var b = self.raw.as_bytes()
        var n = len(b)
        var total_bytes = 0
        var i = 0
        while i < n:
            var c = b[i]
            if c == UInt8(ord("{")):
                if i + 1 < n and b[i + 1] == UInt8(ord("{")):
                    if 1 > max_rendered_bytes - total_bytes:
                        raise WebError.response_limit(
                            max_rendered_bytes, total_bytes + 1
                        )
                    total_bytes += 1
                    i += 2
                else:
                    raise WebError.localization(
                        String("missing required template argument")
                    )
            elif c == UInt8(ord("}")):
                if i + 1 < n and b[i + 1] == UInt8(ord("}")):
                    if 1 > max_rendered_bytes - total_bytes:
                        raise WebError.response_limit(
                            max_rendered_bytes, total_bytes + 1
                        )
                    total_bytes += 1
                    i += 2
                else:
                    raise WebError.localization(
                        String("unmatched '}' during template render")
                    )
            else:
                var run_start = i
                while (
                    i < n
                    and b[i] != UInt8(ord("{"))
                    and b[i] != UInt8(ord("}"))
                ):
                    i += 1
                var chunk_len = i - run_start
                if chunk_len > max_rendered_bytes - total_bytes:
                    raise WebError.response_limit(
                        max_rendered_bytes, total_bytes + chunk_len
                    )
                total_bytes += chunk_len

        i = 0
        while i < n:
            var c = b[i]
            if c == UInt8(ord("{")):
                out.write_string(StringSpan("{"))
                i += 2
            elif c == UInt8(ord("}")):
                out.write_string(StringSpan("}"))
                i += 2
            else:
                var run_start = i
                while (
                    i < n
                    and b[i] != UInt8(ord("{"))
                    and b[i] != UInt8(ord("}"))
                ):
                    i += 1
                out.write_string(StringSpan(unsafe_from_utf8=b[run_start:i]))

    def render_into_lookup[
        W: Writer, L: TemplateArgLookup
    ](self, lookup: L, max_rendered_bytes: Int, mut out: W) raises WebError:
        """Stream a parameterized template directly into `out` via `TemplateArgLookup` and `CountingWriter`.
        """
        if max_rendered_bytes < 0:
            raise WebError.response_limit(max_rendered_bytes, 0)
        var cw = CountingWriter(Pointer(to=out))
        var b = self.raw.as_bytes()
        var n = len(b)
        var i = 0
        while i < n:
            var c = b[i]
            if c == UInt8(ord("{")):
                if i + 1 < n and b[i + 1] == UInt8(ord("{")):
                    if 1 > max_rendered_bytes - cw.bytes_written:
                        raise WebError.response_limit(
                            max_rendered_bytes, cw.bytes_written + 1
                        )
                    cw.write_string(StringSpan("{"))
                    i += 2
                else:
                    var start = i + 1
                    var end = start
                    while end < n and b[end] != UInt8(ord("}")):
                        if b[end] == UInt8(ord("{")):
                            raise WebError.localization(
                                String("nested '{' inside template placeholder")
                            )
                        end += 1
                    if end >= n or end == start:
                        raise WebError.localization(
                            String("unclosed or empty template placeholder")
                        )
                    var ph_name = StringSpan(unsafe_from_utf8=b[start:end])
                    if not lookup.write_arg(ph_name, cw):
                        raise WebError.localization(
                            String("missing required template argument")
                        )
                    if cw.bytes_written > max_rendered_bytes:
                        raise WebError.response_limit(
                            max_rendered_bytes, cw.bytes_written
                        )
                    i = end + 1
            elif c == UInt8(ord("}")):
                if i + 1 < n and b[i + 1] == UInt8(ord("}")):
                    if 1 > max_rendered_bytes - cw.bytes_written:
                        raise WebError.response_limit(
                            max_rendered_bytes, cw.bytes_written + 1
                        )
                    cw.write_string(StringSpan("}"))
                    i += 2
                else:
                    raise WebError.localization(
                        String("unmatched '}' during template render")
                    )
            else:
                var run_start = i
                while (
                    i < n
                    and b[i] != UInt8(ord("{"))
                    and b[i] != UInt8(ord("}"))
                ):
                    i += 1
                var chunk_len = i - run_start
                if chunk_len > max_rendered_bytes - cw.bytes_written:
                    raise WebError.response_limit(
                        max_rendered_bytes, cw.bytes_written + chunk_len
                    )
                cw.write_string(StringSpan(unsafe_from_utf8=b[run_start:i]))

    def render_into[
        W: Writer
    ](
        self, args: List[TemplateArg], max_rendered_bytes: Int, mut out: W
    ) raises WebError:
        """Stream a parameterized template directly into `out` via `CountingWriter`.
        """
        var lookup = _ListArgLookup(Pointer(to=args))
        self.render_into_lookup(lookup, max_rendered_bytes, out)

    def render_static(self, max_rendered_bytes: Int) raises WebError -> String:
        """Render a zero-argument template without allocating a `List[TemplateArg]`.
        """
        var out = String(capacity_bytes=len(self.raw.as_bytes()))
        self.render_static_into(max_rendered_bytes, out)
        return out^

    def render(
        self, args: List[TemplateArg], max_rendered_bytes: Int
    ) raises WebError -> String:
        var out = String(capacity_bytes=len(self.raw.as_bytes()))
        self.render_into(args, max_rendered_bytes, out)
        return out^


struct CatalogEntry(Copyable, Movable, UnsafeAuditedCapture):
    var culture: CultureId
    var key: String
    var template: Template

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var culture: CultureId,
        var key: String,
        var template: Template,
    ):
        self.culture = culture^
        self.key = key^
        self.template = template^

    def __init__(out self, *, copy: Self):
        self.culture = copy.culture.copy()
        self.key = copy.key.copy()
        self.template = copy.template.copy()


struct CatalogGeneration(Copyable, Movable, UnsafeAuditedCapture):
    """Immutable validated catalog generation snapshot."""

    var generation: UInt64
    var cultures: CultureSet
    var limits: CatalogLimits
    var entries: List[CatalogEntry]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        generation: UInt64,
        var cultures: CultureSet,
        limits: CatalogLimits,
        var entries: List[CatalogEntry],
    ):
        self.generation = generation
        self.cultures = cultures^
        self.limits = limits
        self.entries = entries^

    def __init__(out self, *, copy: Self):
        self.generation = copy.generation
        self.cultures = copy.cultures.copy()
        self.limits = copy.limits
        self.entries = copy.entries.copy()

    def lookup_entry_index(
        self, culture: CultureId, key: StringSpan
    ) raises WebError -> Int:
        """Return the matching entry index for `(culture, key)` along the fallback chain without allocating.
        """
        var c_entry = self.cultures._find_entry_index(culture)
        if c_entry < 0:
            raise WebError.localization(String("unsupported culture"))
        ref chain = self.cultures._entries[c_entry].precedence
        for c_idx in range(len(chain)):
            for e_idx in range(len(self.entries)):
                if (
                    self.entries[e_idx].culture == chain[c_idx]
                    and self.entries[e_idx].key == key
                ):
                    return e_idx
        return -1

    def lookup_template(
        self, culture: CultureId, key: StringSpan
    ) raises WebError -> Optional[Template]:
        var e_idx = self.lookup_entry_index(culture, key)
        if e_idx < 0:
            return None
        return self.entries[e_idx].template.copy()


struct _CatalogMetadata(Movable, UnsafeAuditedCapture):
    var cultures: CultureSet
    var limits: CatalogLimits
    var contracts: List[MessageContract]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var cultures: CultureSet,
        limits: CatalogLimits,
        var contracts: List[MessageContract],
    ):
        self.cultures = cultures^
        self.limits = limits
        self.contracts = contracts^


struct RawCatalogMessage(Copyable, Movable, UnsafeAuditedCapture):
    var culture: CultureId
    var key: String
    var text: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self, var culture: CultureId, var key: String, var text: String
    ):
        self.culture = culture^
        self.key = key^
        self.text = text^

    def __init__(out self, *, copy: Self):
        self.culture = copy.culture.copy()
        self.key = copy.key.copy()
        self.text = copy.text.copy()


def _validate_generation(
    generation: UInt64,
    cultures: CultureSet,
    limits: CatalogLimits,
    contracts: List[MessageContract],
    raw_messages: List[RawCatalogMessage],
) raises WebError -> CatalogGeneration:
    if (
        limits.max_keys <= 0
        or limits.max_template_bytes <= 0
        or limits.max_rendered_bytes <= 0
    ):
        raise WebError.localization(
            String(
                "CatalogLimits requires positive max_keys, max_template_bytes,"
                " and max_rendered_bytes"
            )
        )
    if len(raw_messages) > limits.max_keys:
        raise WebError.localization(
            String("catalog message count exceeds CatalogLimits.max_keys")
        )
    var validated = List[CatalogEntry](capacity=len(raw_messages))
    for i in range(len(raw_messages)):
        if not cultures.contains(raw_messages[i].culture):
            raise WebError.localization(
                String("catalog message references unsupported culture")
            )
        var contract_idx = -1
        for c_idx in range(len(contracts)):
            if contracts[c_idx].key == raw_messages[i].key:
                contract_idx = c_idx
                break
        if contract_idx < 0:
            raise WebError.localization(
                String("catalog message key has no declared MessageContract")
            )
        for prev in range(len(validated)):
            if (
                validated[prev].culture == raw_messages[i].culture
                and validated[prev].key == raw_messages[i].key
            ):
                raise WebError.localization(
                    String("duplicate (culture, key) in catalog generation")
                )
        var tmpl = Template.parse(
            raw_messages[i].text.copy(), contracts[contract_idx], limits
        )
        validated.append(
            CatalogEntry(
                raw_messages[i].culture.copy(),
                raw_messages[i].key.copy(),
                tmpl^,
            )
        )
    return CatalogGeneration(generation, cultures.copy(), limits, validated^)


def _read_catalog_generation(gen: CatalogGeneration) -> UInt64:
    return gen.generation


def _on_catalog_mem(err: MemoryError) -> WebError:
    return WebError.memory(err)


def _on_catalog_sync_err(err: SynchronizedRefError) -> WebError:
    if case .some(mem_err) = err.memory:
        return WebError.memory(mem_err)
    return WebError.localization(
        String("catalog reload synchronized reference failed")
    )


struct _CatalogReloadEnv(HasSynchronizedRef, UnsafeAuditedCapture):
    comptime Value = CatalogGeneration

    var _memory: PreparedMemory
    var _current: SynchronizedRef[CatalogGeneration]
    var _meta: SharedSlot[_CatalogMetadata]
    var _raw_messages: List[RawCatalogMessage]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[PreparedMemory]()
        require_owned_capture[SynchronizedRef[CatalogGeneration]]()
        require_owned_capture[SharedSlot[_CatalogMetadata]]()

    def __init__(
        out self,
        var memory: PreparedMemory,
        var current: SynchronizedRef[CatalogGeneration],
        var meta: SharedSlot[_CatalogMetadata],
        var raw_messages: List[RawCatalogMessage],
    ):
        self._memory = memory^
        self._current = current^
        self._meta = meta^
        self._raw_messages = raw_messages^

    def memory(ref self) -> ref[self] PreparedMemory:
        return self._memory

    def synchronized_ref(
        ref self,
    ) -> ref[self] SynchronizedRef[CatalogGeneration]:
        return self._current


struct _CatalogReloadCap(Movable, UnsafeAuditedCapture):
    var current: SynchronizedRef[CatalogGeneration]
    var meta: SharedSlot[_CatalogMetadata]
    var raw_messages: List[RawCatalogMessage]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[SynchronizedRef[CatalogGeneration]]()
        require_owned_capture[SharedSlot[_CatalogMetadata]]()

    def __init__(
        out self,
        var current: SynchronizedRef[CatalogGeneration],
        var meta: SharedSlot[_CatalogMetadata],
        var raw_messages: List[RawCatalogMessage],
    ):
        self.current = current^
        self.meta = meta^
        self.raw_messages = raw_messages^


def _project_catalog_reload_env[
    R: HasMemory & Deinitable
](cap: _CatalogReloadCap, outer: R) raises MemoryError -> _CatalogReloadEnv:
    return _CatalogReloadEnv(
        outer.memory().try_clone(),
        cap.current.try_clone(),
        cap.meta.try_clone(),
        cap.raw_messages.copy(),
    )


def _reload_catalog_update(
    var prev_snap: SynchronizedSnapshot[CatalogGeneration],
    mut env: _CatalogReloadEnv,
) -> Effect[Tuple[UInt64, CatalogGeneration], WebError, _CatalogReloadEnv]:
    var mem: PreparedMemory
    try:
        mem = env.memory().try_clone()
    except mem_err:
        return Effect[
            Tuple[UInt64, CatalogGeneration], WebError, _CatalogReloadEnv
        ].refused(mem_err^, _on_catalog_mem)
    var next_gen = prev_snap.with_now(_read_catalog_generation) + UInt64(1)
    _ = prev_snap^
    try:
        ref meta = env._meta.value()
        var built = _validate_generation(
            next_gen,
            meta.cultures,
            meta.limits,
            meta.contracts,
            env._raw_messages,
        )
        return Effect[
            Tuple[UInt64, CatalogGeneration], WebError, _CatalogReloadEnv
        ].succeed_once[_on_catalog_mem]((next_gen, built^), mem)
    except web_err:
        return Effect[
            Tuple[UInt64, CatalogGeneration], WebError, _CatalogReloadEnv
        ].fail_once[_on_catalog_mem](web_err^, mem)


struct PinnedCatalog(Movable, UnsafeAuditedCapture):
    """Request-pinned immutable catalog generation (`effect.SynchronizedSnapshot`, O(1) zero-copy).
    """

    var _snapshot: SynchronizedSnapshot[CatalogGeneration]
    var culture: CultureId

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[SynchronizedSnapshot[CatalogGeneration]]()

    def __init__(
        out self,
        var snapshot: SynchronizedSnapshot[CatalogGeneration],
        var culture: CultureId,
    ):
        self._snapshot = snapshot^
        self.culture = culture^

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._snapshot.try_clone(), self.culture.copy())

    def generation_id(self) -> UInt64:
        return self._snapshot.with_now(_read_catalog_generation)

    def culture_tag(self) -> String:
        return self.culture.as_str()

    def content_language_header(self) -> String:
        """Exact `Content-Language` response header value for the pinned culture.
        """
        return self.culture.as_str()

    @staticmethod
    def vary_header() -> StaticString:
        """Standardized `Vary` response header for language-negotiated responses.
        """
        return "Accept-Language"

    def format_static_into[
        W: Writer
    ](self, key: StringSpan, mut out: W) raises WebError:
        """Stream a zero-argument localized message directly into `out` without copying `Template` or allocating.
        """
        var out_ptr = Pointer(to=out)

        def inspect(
            gen: CatalogGeneration,
        ) {self, key, out_ptr} -> Outcome[NoneType, WebError]:
            try:
                var e_idx = gen.lookup_entry_index(self.culture, key)
                if e_idx < 0:
                    return Outcome[NoneType, WebError].failure(
                        WebError.localization(
                            String("missing localized message key")
                        )
                    )
                gen.entries[e_idx].template.render_static_into(
                    gen.limits.max_rendered_bytes, out_ptr[]
                )
                return Outcome[NoneType, WebError].success(None)
            except web_err:
                return Outcome[NoneType, WebError].failure(web_err^)

        var outcome = self._snapshot.with_now(inspect)
        _ = outcome^.take()

    def format_into_lookup[
        W: Writer, L: TemplateArgLookup
    ](self, key: StringSpan, lookup: L, mut out: W) raises WebError:
        """Stream a parameterized localized message directly into `out` via `TemplateArgLookup` without copying `Template`.
        """
        var out_ptr = Pointer(to=out)
        var lookup_ptr = Pointer(to=lookup)

        def inspect(
            gen: CatalogGeneration,
        ) {self, key, lookup_ptr, out_ptr} -> Outcome[NoneType, WebError]:
            try:
                var e_idx = gen.lookup_entry_index(self.culture, key)
                if e_idx < 0:
                    return Outcome[NoneType, WebError].failure(
                        WebError.localization(
                            String("missing localized message key")
                        )
                    )
                gen.entries[e_idx].template.render_into_lookup(
                    lookup_ptr[], gen.limits.max_rendered_bytes, out_ptr[]
                )
                return Outcome[NoneType, WebError].success(None)
            except web_err:
                return Outcome[NoneType, WebError].failure(web_err^)

        var outcome = self._snapshot.with_now(inspect)
        _ = outcome^.take()

    def format_into[
        W: Writer
    ](
        self,
        key: StringSpan,
        args: List[TemplateArg],
        mut out: W,
    ) raises WebError:
        """Stream a parameterized localized message directly into `out` without copying `Template`.
        """
        var lookup = _ListArgLookup(Pointer(to=args))
        self.format_into_lookup(key, lookup, out)

    def format_static(self, key: StringSpan) raises WebError -> String:
        """Format a zero-argument localized message without allocating `List[TemplateArg]`.
        """

        def inspect(
            gen: CatalogGeneration,
        ) {self, key} -> Outcome[String, WebError]:
            try:
                var e_idx = gen.lookup_entry_index(self.culture, key)
                if e_idx < 0:
                    return Outcome[String, WebError].failure(
                        WebError.localization(
                            String("missing localized message key")
                        )
                    )
                return Outcome[String, WebError].success(
                    gen.entries[e_idx].template.render_static(
                        gen.limits.max_rendered_bytes
                    )
                )
            except web_err:
                return Outcome[String, WebError].failure(web_err^)

        var outcome = self._snapshot.with_now(inspect)
        return outcome^.take()

    def format(
        self,
        key: StringSpan,
        args: List[TemplateArg] = List[TemplateArg](),
    ) raises WebError -> String:
        var args_ptr = Pointer(to=args)

        def inspect(
            gen: CatalogGeneration,
        ) {self, key, args_ptr} -> Outcome[String, WebError]:
            try:
                var e_idx = gen.lookup_entry_index(self.culture, key)
                if e_idx < 0:
                    return Outcome[String, WebError].failure(
                        WebError.localization(
                            String("missing localized message key")
                        )
                    )
                return Outcome[String, WebError].success(
                    gen.entries[e_idx].template.render(
                        args_ptr[], gen.limits.max_rendered_bytes
                    )
                )
            except web_err:
                return Outcome[String, WebError].failure(web_err^)

        var outcome = self._snapshot.with_now(inspect)
        return outcome^.take()


struct CatalogRuntime(Movable, UnsafeAuditedCapture):
    """Hot-reloadable catalog backed by `effect.SynchronizedRef[CatalogGeneration]`.

    Per-request `pin()`/`pin_from_accept_language()` acquires a zero-copy refcounted
    `SynchronizedSnapshot` (no catalog copying); `reload()` and `reload_effect()` execute
    FIFO-serialized validation + atomic generation swap (preserving the previous generation on failure).
    """

    var _current: SynchronizedRef[CatalogGeneration]
    var _meta: SharedSlot[_CatalogMetadata]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[SynchronizedRef[CatalogGeneration]]()
        require_owned_capture[SharedSlot[_CatalogMetadata]]()

    def __init__(
        out self,
        var current: SynchronizedRef[CatalogGeneration],
        var meta: SharedSlot[_CatalogMetadata],
    ):
        self._current = current^
        self._meta = meta^

    @staticmethod
    def create(
        control_memory: PreparedMemory,
        var cultures: CultureSet,
        limits: CatalogLimits,
        var contracts: List[MessageContract],
        raw_messages: List[RawCatalogMessage],
        retained_versions: Int,
        reload_waiters: Int,
    ) raises WebError -> Self:
        if retained_versions < 2 or reload_waiters <= 0:
            raise WebError.configuration(
                String(
                    "CatalogRuntime requires retained_versions >= 2 and"
                    " reload_waiters > 0"
                )
            )
        var initial = _validate_generation(
            UInt64(1), cultures, limits, contracts, raw_messages
        )
        var sync_mem: SynchronizedRefMemory[CatalogGeneration]
        try:
            sync_mem = SynchronizedRefMemory[CatalogGeneration].prepare(
                control_memory, 1, retained_versions, reload_waiters
            )
        except sync_err:
            if case .some(mem_err) = sync_err.memory:
                raise WebError.memory(mem_err)
            raise WebError.localization(
                String("failed to prepare SynchronizedRef for CatalogRuntime")
            )
        var prepared = SynchronizedRef[CatalogGeneration].prepare(
            sync_mem, initial^
        )
        var ref_owner: SynchronizedRef[CatalogGeneration]
        try:
            ref_owner = prepared^.take()
        except refusal:
            if case .some(mem_err) = refusal.reason.memory:
                raise WebError.memory(mem_err)
            raise WebError.localization(
                String(
                    "failed to initialize SynchronizedRef for CatalogRuntime"
                )
            )
        try:
            var meta_slot = (
                control_memory.reserve[_CatalogMetadata]()
                .initialize(_CatalogMetadata(cultures^, limits, contracts^))
                .share()
            )
            return Self(ref_owner^, meta_slot^)
        except mem_err:
            raise WebError.memory(mem_err)

    def try_clone(self) raises MemoryError -> Self:
        return Self(self._current.try_clone(), self._meta.try_clone())

    def current_generation(self) raises WebError -> UInt64:
        try:
            var snap = self._current.read_now()
            return snap.with_now(_read_catalog_generation)
        except mem_err:
            raise WebError.memory(mem_err)

    def reload_effect[
        R: HasMemory & Deinitable
    ](
        self,
        construction: EffectConstruction[WebError, R],
        var raw_messages: List[RawCatalogMessage],
    ) raises WebError -> Effect[UInt64, WebError, R]:
        """Effectful FIFO-serialized catalog hot-reload backed by `effect.concurrent.modify_synchronized_ref`.

        Validation failure, interruption, or memory refusal preserves the installed generation.
        """
        try:
            var mem = construction.memory().try_clone()
            var inner = modify_synchronized_ref[
                _CatalogReloadEnv,
                UInt64,
                WebError,
                _reload_catalog_update,
                _on_catalog_sync_err,
                _on_catalog_mem,
            ](mem)
            return inner^.provide_some_with_storage[
                _CatalogReloadCap, R, _project_catalog_reload_env[R]
            ](
                construction,
                _CatalogReloadCap(
                    self._current.try_clone(),
                    self._meta.try_clone(),
                    raw_messages^,
                ),
            )
        except mem_err:
            raise WebError.memory(mem_err)

    def reload(
        self, raw_messages: List[RawCatalogMessage]
    ) raises WebError -> UInt64:
        """FIFO-serialized validated generation swap via `SynchronizedRef.begin_write`.

        Any validation failure aborts the write permit and preserves the previous generation.
        """
        var acq: SynchronizedRefAcquire[CatalogGeneration]
        try:
            acq = self._current.begin_write()
        except sync_err:
            if case .some(mem_err) = sync_err.memory:
                raise WebError.memory(mem_err)
            raise WebError.localization(
                String("catalog reload failed to acquire write slot")
            )
        var ctx = RunContext()
        var ready = acq.poll(ctx)
        if not ready:
            raise WebError.localization(
                String("catalog reload already in progress")
            )
        var write_guard: SynchronizedRefWrite[CatalogGeneration]
        try:
            write_guard = ready.take().take()
        except sync_err:
            if case .some(mem_err) = sync_err.memory:
                raise WebError.memory(mem_err)
            raise WebError.localization(
                String("catalog reload write acquisition failed")
            )
        var prev_snap: SynchronizedSnapshot[CatalogGeneration]
        try:
            prev_snap = write_guard.snapshot()
        except mem_err:
            try:
                write_guard^.abort()
            except abort_err:
                _ = abort_err^
            raise WebError.memory(mem_err)
        var next_gen = prev_snap.with_now(_read_catalog_generation) + UInt64(1)
        var built: CatalogGeneration
        try:
            ref meta = self._meta.value()
            built = _validate_generation(
                next_gen,
                meta.cultures,
                meta.limits,
                meta.contracts,
                raw_messages,
            )
        except web_err:
            try:
                write_guard^.abort()
            except abort_err:
                _ = abort_err^
            raise web_err^
        var retired: SynchronizedSnapshot[CatalogGeneration]
        try:
            retired = write_guard.commit(built^)
        except sync_err:
            try:
                write_guard^.abort()
            except abort_err:
                _ = abort_err^
            if case .some(mem_err) = sync_err.memory:
                raise WebError.memory(mem_err)
            raise WebError.localization(
                String("catalog reload failed while committing generation")
            )
        try:
            write_guard^.release()
        except rel_err:
            _ = retired^
            if case .some(mem_err) = rel_err.memory:
                raise WebError.memory(mem_err)
            raise WebError.localization(
                String("catalog reload failed to release write permit")
            )
        _ = retired^
        return next_gen

    def contains_culture_tag(self, tag: StringSpan) -> Bool:
        """Return True when `tag` matches a supported BCP 47 culture tag in this catalog (ASCII case-insensitive).
        """
        return self._meta.value().cultures.contains_tag_ci(tag)

    def canonical_culture_tag(self, tag: StringSpan) -> Optional[String]:
        """Return the registered canonical `CultureId` string for `tag` in this catalog, or `None` if unsupported.
        """
        return self._meta.value().cultures.canonical_tag(tag)

    def pin(self, culture: CultureId) raises WebError -> PinnedCatalog:
        if not self._meta.value().cultures.contains(culture):
            raise WebError.localization(
                String("cannot pin unsupported culture")
            )
        try:
            var snap = self._current.read_now()
            return PinnedCatalog(snap^, culture.copy())
        except mem_err:
            raise WebError.memory(mem_err)

    def pin_from_accept_language(
        self, accept_language: StringSpan
    ) raises WebError -> PinnedCatalog:
        var selected = LocalePreferences.negotiate(
            accept_language, self._meta.value().cultures
        )
        try:
            var snap = self._current.read_now()
            return PinnedCatalog(snap^, selected^)
        except mem_err:
            raise WebError.memory(mem_err)


# ---------------------------------------------------------------------------
# 4. RFC 9110 `Accept-Language` Quality-Factor Negotiator (`LocalePreferences`)
# ---------------------------------------------------------------------------


def _parse_q_millis(val: StringSpan) -> Int:
    """Parse `q=0.85` into `[0..1000]` milli-units; returns -1 on malformed q-value.
    """
    var b = val.as_bytes()
    var n = len(b)
    if n == 0:
        return -1
    var s = 0
    var e = n
    while s < e and (b[s] == UInt8(32) or b[s] == UInt8(9)):
        s += 1
    while e > s and (b[e - 1] == UInt8(32) or b[e - 1] == UInt8(9)):
        e -= 1
    var l = e - s
    if l == 0:
        return -1
    if b[s] == UInt8(ord("1")):
        if l == 1:
            return 1000
        if b[s + 1] != UInt8(ord(".")):
            return -1
        for i in range(s + 2, e):
            if b[i] != UInt8(ord("0")):
                return -1
        return 1000
    if b[s] == UInt8(ord("0")):
        if l == 1:
            return 0
        if b[s + 1] != UInt8(ord(".")):
            return -1
        var frac = 0
        var mult = 100
        var digits = 0
        for i in range(s + 2, e):
            if not _is_digit(b[i]) or digits >= 3:
                return -1
            frac += Int(b[i] - UInt8(48)) * mult
            mult = mult // 10
            digits += 1
        return frac
    return -1


enum LocaleFallbackMode(
    Equatable,
    TrivialRegisterPassable,
    UnsafeAuditedCapture,
    Writable,
):
    """Typed Mojo 1.3 fallback policy for RFC 9110 `Accept-Language` negotiation."""

    case exact_only
    case primary_language_prefix
    case default_fallback

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def to_wire(self) -> UInt8:
        match self:
            case .exact_only:
                return UInt8(0)
            case .primary_language_prefix:
                return UInt8(1)
            case .default_fallback:
                return UInt8(2)

    @staticmethod
    def from_wire(code: UInt8) -> Optional[Self]:
        match code:
            case 0:
                return Self.exact_only
            case 1:
                return Self.primary_language_prefix
            case 2:
                return Self.default_fallback
            case _:
                return None

    def __eq__(self, other: Self) -> Bool:
        return self.to_wire() == other.to_wire()

    def write_to(self, mut writer: Some[Writer]):
        match self:
            case .exact_only:
                writer.write("LocaleFallbackMode.exact_only")
            case .primary_language_prefix:
                writer.write("LocaleFallbackMode.primary_language_prefix")
            case .default_fallback:
                writer.write("LocaleFallbackMode.default_fallback")


struct LocalePreferences(Copyable, ImplicitlyCopyable, Movable):
    """RFC 9110 `Accept-Language` quality-factor negotiator against a validated `CultureSet`.
    """

    @staticmethod
    def negotiate_with_mode(
        accept_language: StringSpan,
        cultures: CultureSet,
        mode: LocaleFallbackMode,
    ) -> Optional[CultureId]:
        """Negotiate the highest quality-factor supported culture under `mode`."""
        var allow_prefix = False
        var allow_default = False
        match mode:
            case .exact_only:
                pass
            case .primary_language_prefix:
                allow_prefix = True
            case .default_fallback:
                allow_prefix = True
                allow_default = True

        var b = accept_language.as_bytes()
        var n = len(b)
        if n == 0:
            if allow_default:
                return cultures.fallback()
            return None

        var best_q = 0
        var best_culture: Optional[CultureId] = None
        var found_any = False

        var pos = 0
        while pos < n:
            var item_start = pos
            while pos < n and b[pos] != UInt8(ord(",")):
                pos += 1
            var item_end = pos
            if pos < n and b[pos] == UInt8(ord(",")):
                pos += 1

            # Split `tag;q=...`
            var semi = item_start
            while semi < item_end and b[semi] != UInt8(ord(";")):
                semi += 1

            var tag_s = item_start
            var tag_e = semi
            while tag_s < tag_e and (
                b[tag_s] == UInt8(32) or b[tag_s] == UInt8(9)
            ):
                tag_s += 1
            while tag_e > tag_s and (
                b[tag_e - 1] == UInt8(32) or b[tag_e - 1] == UInt8(9)
            ):
                tag_e -= 1
            if tag_e <= tag_s:
                continue

            var q_millis = 1000
            if semi < item_end:
                var ps = semi + 1
                while ps < item_end and (
                    b[ps] == UInt8(32) or b[ps] == UInt8(9)
                ):
                    ps += 1
                if (
                    ps + 2 <= item_end
                    and _to_lower_byte(b[ps]) == UInt8(ord("q"))
                    and b[ps + 1] == UInt8(ord("="))
                ):
                    var q_sp = Span[UInt8, _](
                        unsafe_ptr=b.unsafe_ptr().unsafe_offset(ps + 2),
                        length=item_end - (ps + 2),
                    )
                    q_millis = _parse_q_millis(
                        StringSpan(unsafe_from_utf8=q_sp)
                    )
                    if q_millis <= 0:
                        continue

            var tag_sp = Span[UInt8, _](
                unsafe_ptr=b.unsafe_ptr().unsafe_offset(tag_s),
                length=tag_e - tag_s,
            )
            var raw_tag = _normalize_lower(StringSpan(unsafe_from_utf8=tag_sp))
            if raw_tag == "*":
                if allow_default and not found_any and q_millis > best_q:
                    best_q = q_millis
                    best_culture = cultures.fallback()
                    found_any = True
                continue

            # 1. Exact match in CultureSet
            var matched_opt: Optional[CultureId] = None
            for i in range(cultures.supported_count()):
                var candidate = cultures.supported_at(i)
                if candidate.value == raw_tag:
                    matched_opt = candidate^
                    break

            # 2. Primary-language prefix fallback (e.g. `fr-CA` -> `fr`)
            if allow_prefix and not matched_opt:
                var tb = raw_tag.as_bytes()
                var dash = -1
                for k in range(len(tb)):
                    if tb[k] == UInt8(ord("-")):
                        dash = k
                        break
                if dash > 0:
                    var pref_sp = Span[UInt8, _](
                        unsafe_ptr=tb.unsafe_ptr(), length=dash
                    )
                    var pref = String(StringSpan(unsafe_from_utf8=pref_sp))
                    for i in range(cultures.supported_count()):
                        var candidate = cultures.supported_at(i)
                        if candidate.value == pref:
                            matched_opt = candidate^
                            break

            if case .some(var matched) = matched_opt^:
                if q_millis > best_q:
                    best_q = q_millis
                    best_culture = matched^
                    found_any = True

        if case .some(var picked) = best_culture^:
            return picked^
        if allow_default:
            return cultures.fallback()
        return None

    @staticmethod
    def negotiate(
        accept_language: StringSpan, cultures: CultureSet
    ) -> CultureId:
        """Select the highest quality-factor supported culture (exact match -> prefix match -> fallback).
        """
        guard case .some(var picked) = Self.negotiate_with_mode(
            accept_language, cultures, LocaleFallbackMode.default_fallback
        ) else:
            return cultures.fallback()
        return picked^
