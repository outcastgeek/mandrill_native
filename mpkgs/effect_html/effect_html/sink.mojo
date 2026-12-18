"""Tier A: Zero-copy regional HTML byte sink, comptime validators, and single-pass security guards.

Every byte is written directly into a consumer-supplied `Span[mut=True, UInt8, origin]`
(backed by a `RegionAllocation` or stack `Array[UInt8, N]`) with sticky `HtmlError` refusal
and atomic `checkpoint`/`rollback`. Zero hidden heap allocations, zero default budgets.
"""

from std.collections import Array
from std.collections.string import StringSpan
from std.memory import unsafe_memcpy
from effect import MemoryError
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture


# ---------------------------------------------------------------------------
# 1. Comptime-evaluable HTML5 / SVG / Datastar tag & attribute validators
# ---------------------------------------------------------------------------


@inline(.always)
def _to_ascii_lower(c: UInt8) -> UInt8:
    if c >= UInt8(65) and c <= UInt8(90):
        return c + UInt8(32)
    return c


def _eq_ascii_ci(a: StaticString, b: StaticString) -> Bool:
    var ab = a.as_bytes()
    var bb = b.as_bytes()
    guard len(ab) == len(bb) else:
        return False
    for i in range(len(ab)):
        guard _to_ascii_lower(ab[i]) == _to_ascii_lower(bb[i]) else:
            return False
    return True


def _eq_ascii_ci_bytes(a: Span[mut=False, UInt8, _], b: StaticString) -> Bool:
    var bb = b.as_bytes()
    guard len(a) == len(bb) else:
        return False
    for i in range(len(a)):
        guard _to_ascii_lower(a[i]) == _to_ascii_lower(bb[i]) else:
            return False
    return True


def is_valid_html_tag_bytes(b: Span[mut=False, UInt8, _]) -> Bool:
    """Validate an HTML5 / SVG / Custom-Element tag name (`^[A-Za-z][A-Za-z0-9-]*$`).
    """
    var n = len(b)
    guard n > 0 else:
        return False
    var c0 = b[0]
    var first_is_alpha = (
        (c0 >= UInt8(97) and c0 <= UInt8(122))
        or (c0 >= UInt8(65) and c0 <= UInt8(90))
    )
    guard first_is_alpha else:
        return False
    for i in range(1, n):
        var c = b[i]
        var ok = (
            (c >= UInt8(97) and c <= UInt8(122))
            or (c >= UInt8(65) and c <= UInt8(90))
            or (c >= UInt8(48) and c <= UInt8(57))
            or c == UInt8(ord("-"))
        )
        guard ok else:
            return False
    return True


def is_valid_html_tag(name: StaticString) -> Bool:
    """Comptime-evaluable HTML/SVG tag name validator."""
    return is_valid_html_tag_bytes(name.as_bytes())


def is_valid_html_attr_bytes(b: Span[mut=False, UInt8, _]) -> Bool:
    """Validate an HTML/SVG/Datastar attribute name.

    Explicitly permits Datastar colons (`:`) and double-underscore modifiers (`__`)
    such as `data-on:keydown__window`, `data-class:active`, `data-attr:aria-expanded`,
    while rejecting empty names, ASCII control/space (`<= 0x20`, `0x7F`), and HTML
    attribute/tag delimiters (`'`, `"`, `<`, `>`, `/`, `=`).
    """
    var n = len(b)
    guard n > 0 else:
        return False
    for i in range(n):
        var c = b[i]
        var valid_byte = (
            c > UInt8(0x20)
            and c != UInt8(0x7F)
            and c != UInt8(ord("'"))
            and c != UInt8(ord('"'))
            and c != UInt8(ord("<"))
            and c != UInt8(ord(">"))
            and c != UInt8(ord("/"))
            and c != UInt8(ord("="))
        )
        guard valid_byte else:
            return False
    return True


def is_valid_html_attr(name: StaticString) -> Bool:
    """Comptime-evaluable HTML/SVG/Datastar attribute name validator."""
    return is_valid_html_attr_bytes(name.as_bytes())


def is_void_tag(name: StaticString) -> Bool:
    """Comptime-evaluable HTML5 void element predicate (case-insensitive)."""
    return (
        _eq_ascii_ci(name, "area")
        or _eq_ascii_ci(name, "base")
        or _eq_ascii_ci(name, "br")
        or _eq_ascii_ci(name, "col")
        or _eq_ascii_ci(name, "embed")
        or _eq_ascii_ci(name, "hr")
        or _eq_ascii_ci(name, "img")
        or _eq_ascii_ci(name, "input")
        or _eq_ascii_ci(name, "link")
        or _eq_ascii_ci(name, "meta")
        or _eq_ascii_ci(name, "source")
        or _eq_ascii_ci(name, "track")
        or _eq_ascii_ci(name, "wbr")
    )


def is_raw_text_tag(name: StaticString) -> Bool:
    """Comptime-evaluable HTML5 raw-text element predicate (`script`, `style`).
    """
    return _eq_ascii_ci(name, "script") or _eq_ascii_ci(name, "style")


# Exact length of the longest blocked URL scheme ("javascript" = 10, "vbscript" = 8).
comptime _MAX_BLOCKED_SCHEME_LEN = 10
# Exact maximum decimal character width of a signed 64-bit integer ("-9223372036854775808").
comptime _MAX_INT64_DECIMAL_BYTES = 20


def is_safe_url_bytes(raw: Span[mut=False, UInt8, _]) -> Bool:
    """Return False if URL carries a `javascript:` or `vbscript:` scheme.

    Strips ASCII control characters (`0x00..=0x1F`, `0x7F`) and ignores leading /
    pre-colon ASCII spaces (`0x20`) before inspecting the scheme case-insensitively,
    closing browser control-character obfuscation attacks (`java\\tscript:`).
    """
    var scheme = Array[UInt8, _MAX_BLOCKED_SCHEME_LEN](fill=UInt8(0))
    var slen = 0
    var started = False
    var found_colon = False
    var saw_space_after_scheme = False
    for i in range(len(raw)):
        var c = raw[i]
        # Strip ASCII control characters (0x00..=0x1F, 0x7F)
        if c <= UInt8(0x1F) or c == UInt8(0x7F):
            continue
        if not started:
            if c == UInt8(0x20):
                continue
            started = True
        if c == UInt8(ord(":")):
            found_colon = True
            break
        if c == UInt8(0x20):
            saw_space_after_scheme = True
            continue
        guard not saw_space_after_scheme else:
            # Non-space character after space before ':' means not a valid scheme prefix.
            return True
        var lower = _to_ascii_lower(c)
        var is_alpha = lower >= UInt8(97) and lower <= UInt8(122)
        var is_scheme_char = (
            is_alpha
            or (c >= UInt8(48) and c <= UInt8(57))
            or c == UInt8(ord("+"))
            or c == UInt8(ord("-"))
            or c == UInt8(ord("."))
        )
        var valid_start = slen > 0 or is_alpha
        guard valid_start else:
            return True
        guard is_scheme_char else:
            return True
        guard slen < _MAX_BLOCKED_SCHEME_LEN else:
            return True
        scheme[slen] = lower
        slen += 1
    guard found_colon else:
        return True
    var scheme_span = Span(scheme)[0:slen]
    var is_blocked = _eq_ascii_ci_bytes(
        scheme_span, "javascript"
    ) or _eq_ascii_ci_bytes(scheme_span, "vbscript")
    guard not is_blocked else:
        return False
    return True


def is_safe_url(url: StringSpan) -> Bool:
    """Check whether a URL string is free of `javascript:` and `vbscript:` schemes.
    """
    return is_safe_url_bytes(url.as_bytes())


# ---------------------------------------------------------------------------
# 2. Typed HtmlErrorKind enum & HtmlError (allocation-free security & memory variants)
# ---------------------------------------------------------------------------


enum HtmlErrorKind(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """Classified HTML rendering, structural, security, or regional-memory error kind.
    """

    case memory
    case null_byte
    case raw_text_breakout
    case comment_breakout
    case invalid_attribute_name
    case invalid_tag_name
    case unsafe_url
    case invalid_stream_outlet

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @inline(.always)
    def _discriminant(self) -> UInt8:
        match self:
            case .memory:
                return UInt8(0)
            case .null_byte:
                return UInt8(1)
            case .raw_text_breakout:
                return UInt8(2)
            case .comment_breakout:
                return UInt8(3)
            case .invalid_attribute_name:
                return UInt8(4)
            case .invalid_tag_name:
                return UInt8(5)
            case .unsafe_url:
                return UInt8(6)
            case .invalid_stream_outlet:
                return UInt8(7)

    @inline(.always)
    def __eq__(self, other: Self) -> Bool:
        return self._discriminant() == other._discriminant()

    def write_to(self, mut writer: Some[Writer]):
        match self:
            case .memory:
                writer.write("HtmlErrorKind.memory")
            case .null_byte:
                writer.write("HtmlErrorKind.null_byte")
            case .raw_text_breakout:
                writer.write("HtmlErrorKind.raw_text_breakout")
            case .comment_breakout:
                writer.write("HtmlErrorKind.comment_breakout")
            case .invalid_attribute_name:
                writer.write("HtmlErrorKind.invalid_attribute_name")
            case .invalid_tag_name:
                writer.write("HtmlErrorKind.invalid_tag_name")
            case .unsafe_url:
                writer.write("HtmlErrorKind.unsafe_url")
            case .invalid_stream_outlet:
                writer.write("HtmlErrorKind.invalid_stream_outlet")


struct HtmlError(Copyable, Equatable, Movable, UnsafeAuditedCapture, Writable):
    """Distinct typed HTML rendering and security refusal error."""

    var _kind: HtmlErrorKind
    var _memory: Optional[MemoryError]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[HtmlErrorKind]()
        require_owned_capture[MemoryError]()

    def __init__(
        out self,
        kind: HtmlErrorKind,
        var memory: Optional[MemoryError] = None,
    ):
        self._kind = kind
        self._memory = memory^

    @staticmethod
    def memory(err: MemoryError) -> Self:
        return Self(.memory, Optional(err.copy()))

    @staticmethod
    def null_byte() -> Self:
        return Self(.null_byte)

    @staticmethod
    def raw_text_breakout() -> Self:
        return Self(.raw_text_breakout)

    @staticmethod
    def comment_breakout() -> Self:
        return Self(.comment_breakout)

    @staticmethod
    def invalid_attribute_name() -> Self:
        return Self(.invalid_attribute_name)

    @staticmethod
    def invalid_tag_name() -> Self:
        return Self(.invalid_tag_name)

    @staticmethod
    def unsafe_url() -> Self:
        return Self(.unsafe_url)

    @staticmethod
    def invalid_stream_outlet() -> Self:
        return Self(.invalid_stream_outlet)

    def kind(self) -> HtmlErrorKind:
        return self._kind

    def is_memory(self) -> Bool:
        return self._kind == .memory

    def is_null_byte(self) -> Bool:
        return self._kind == .null_byte

    def is_raw_text_breakout(self) -> Bool:
        return self._kind == .raw_text_breakout

    def is_comment_breakout(self) -> Bool:
        return self._kind == .comment_breakout

    def is_invalid_attribute_name(self) -> Bool:
        return self._kind == .invalid_attribute_name

    def is_invalid_tag_name(self) -> Bool:
        return self._kind == .invalid_tag_name

    def is_unsafe_url(self) -> Bool:
        return self._kind == .unsafe_url

    def is_invalid_stream_outlet(self) -> Bool:
        return self._kind == .invalid_stream_outlet

    def memory_error(self) -> Optional[MemoryError]:
        return self._memory.copy()

    def __eq__(self, other: Self) -> Bool:
        guard self._kind == other._kind else:
            return False
        if self._kind == .memory:
            if case .some(a) = self._memory:
                if case .some(b) = other._memory:
                    return a.code == b.code
            return Bool(self._memory) == Bool(other._memory)
        return True

    def write_to(self, mut writer: Some[Writer]):
        match self._kind:
            case .memory:
                writer.write("HtmlError.Memory")
                if case .some(mem) = self._memory:
                    writer.write("(", mem, ")")
            case .null_byte:
                writer.write("HtmlError.NullByte")
            case .raw_text_breakout:
                writer.write("HtmlError.RawTextBreakout")
            case .comment_breakout:
                writer.write("HtmlError.CommentBreakout")
            case .invalid_attribute_name:
                writer.write("HtmlError.InvalidAttributeName")
            case .invalid_tag_name:
                writer.write("HtmlError.InvalidTagName")
            case .unsafe_url:
                writer.write("HtmlError.UnsafeUrl")
            case .invalid_stream_outlet:
                writer.write("HtmlError.InvalidStreamOutlet")


# ---------------------------------------------------------------------------
# 3. TrustedHtml: Explicit unforgeable provenance wrapper (never implicit)
# ---------------------------------------------------------------------------


struct TrustedHtml[origin: ImmOrigin = ImmStaticOrigin](
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Explicit unforgeable provenance wrapper for trusted or pre-sanitized HTML.

    Deliberately has NO `@implicit` constructor so raw `StringSpan` values can never
    bypass escaping by accident.
    """

    var bytes: Span[mut=False, UInt8, Self.origin]

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self == TrustedHtml[ImmStaticOrigin]
        ), "TrustedHtml stored in an Effect capture must have ImmStaticOrigin"

    def __init__(out self, bytes: Span[mut=False, UInt8, Self.origin]):
        self.bytes = bytes

    @staticmethod
    def from_static(text: StaticString) -> TrustedHtml[ImmStaticOrigin]:
        return TrustedHtml[ImmStaticOrigin](text.as_bytes())

    @staticmethod
    def unsafe_trusted(raw: Span[mut=False, UInt8, Self.origin]) -> Self:
        return Self(raw)

    @staticmethod
    def unsafe_trusted_str(raw: StringSpan[Self.origin]) -> Self:
        return Self(raw.as_bytes())


# ---------------------------------------------------------------------------
# 4. Internal pattern scanners for raw-text and comment breakouts
# ---------------------------------------------------------------------------


def _match_ci_at(
    bytes: Span[mut=False, UInt8, _], pos: Int, pattern: StaticString
) -> Bool:
    var pb = pattern.as_bytes()
    var plen = len(pb)
    guard pos + plen <= len(bytes) else:
        return False
    for j in range(plen):
        guard _to_ascii_lower(bytes[pos + j]) == pb[j] else:
            return False
    return True


def _contains_raw_text_breakout(bytes: Span[mut=False, UInt8, _]) -> Bool:
    """Detect `</script`, `</style`, or `<!--` case-insensitively in one pass.
    """
    var n = len(bytes)
    for i in range(n):
        if bytes[i] == UInt8(ord("<")):
            if _match_ci_at(bytes, i, "</script"):
                return True
            if _match_ci_at(bytes, i, "</style"):
                return True
            if _match_ci_at(bytes, i, "<!--"):
                return True
    return False


def _contains_comment_breakout(bytes: Span[mut=False, UInt8, _]) -> Bool:
    """Detect HTML5 comment breakout sequences: `-->`, `--!>`, leading `>`/`->`, trailing `<!-`.
    """
    var n = len(bytes)
    guard n > 0 else:
        return False
    if bytes[0] == UInt8(ord(">")):
        return True
    if n >= 2 and bytes[0] == UInt8(ord("-")) and bytes[1] == UInt8(ord(">")):
        return True
    if (
        n >= 3
        and bytes[n - 3] == UInt8(ord("<"))
        and bytes[n - 2] == UInt8(ord("!"))
        and bytes[n - 1] == UInt8(ord("-"))
    ):
        return True
    for i in range(n):
        if bytes[i] == UInt8(ord("-")) and i + 2 < n:
            if bytes[i + 1] == UInt8(ord("-")):
                if bytes[i + 2] == UInt8(ord(">")):
                    return True
                if (
                    i + 3 < n
                    and bytes[i + 2] == UInt8(ord("!"))
                    and bytes[i + 3] == UInt8(ord(">"))
                ):
                    return True
    return False


# ---------------------------------------------------------------------------
# 5. HtmlSink: Zero-copy regional byte sink with sticky errors & atomic rollback
# ---------------------------------------------------------------------------


enum _SsePrefixMode(Copyable, Equatable, ImplicitlyCopyable, Movable):
    case none
    case elements
    case signals

    @inline(.always)
    def _discriminant(self) -> UInt8:
        match self:
            case .none:
                return UInt8(0)
            case .elements:
                return UInt8(1)
            case .signals:
                return UInt8(2)

    @inline(.always)
    def __eq__(self, other: Self) -> Bool:
        return self._discriminant() == other._discriminant()


enum _StreamPhase(Copyable, Equatable, ImplicitlyCopyable, Movable):
    case all
    case prefix
    case suffix

    @inline(.always)
    def _discriminant(self) -> UInt8:
        match self:
            case .all:
                return UInt8(0)
            case .prefix:
                return UInt8(1)
            case .suffix:
                return UInt8(2)

    @inline(.always)
    def __eq__(self, other: Self) -> Bool:
        return self._discriminant() == other._discriminant()


struct HtmlSink[origin: MutOrigin = MutUnsafeUntrackedOrigin](Movable, Writer):
    """Zero-allocation, sticky-failure UTF-8 HTML sink over a consumer-owned byte span.

    Supports direct writing into a `RegionAllocation` / stack `Array`, zero-write
    counting (`HtmlSink.measuring(max_bytes)`), and single-tree prefix/suffix split
    modes (`prefix`/`suffix`/`measuring_prefix`/`measuring_suffix`) for streaming SSR
    around a single `StreamOutletNode` with zero partial HTML string fragments.
    """

    var _buf: Span[mut=True, UInt8, Self.origin]
    var _cap: Int
    var _len: Int
    var _counting: Bool
    var _sse_prefix_mode: _SsePrefixMode
    var _stream_phase: _StreamPhase
    var _emitting: Bool
    var _outlet_count: Int
    var _error: Optional[HtmlError]

    def __init__(
        out self,
        buf: Span[mut=True, UInt8, Self.origin],
        stream_phase: _StreamPhase = .all,
    ):
        self._buf = buf
        self._cap = len(buf)
        self._len = 0
        self._counting = False
        self._sse_prefix_mode = .none
        self._stream_phase = stream_phase
        self._emitting = stream_phase != .suffix
        self._outlet_count = 0
        self._error = None

    def __init__(
        out self,
        *,
        _counting_buf: Span[mut=True, UInt8, Self.origin],
        max_bytes: Int,
        stream_phase: _StreamPhase = .all,
    ):
        self._buf = _counting_buf
        self._cap = max_bytes
        self._len = 0
        self._counting = True
        self._sse_prefix_mode = .none
        self._stream_phase = stream_phase
        self._emitting = stream_phase != .suffix
        self._outlet_count = 0
        self._error = None

    @staticmethod
    def measuring(max_bytes: Int) -> HtmlSink[MutUnsafeUntrackedOrigin]:
        """Construct a zero-write measurement sink enforcing `max_bytes` and all security checks.
        """
        var empty = Span[mut=True, UInt8, MutUnsafeUntrackedOrigin]()
        var sink = HtmlSink[MutUnsafeUntrackedOrigin](
            _counting_buf=empty, max_bytes=max_bytes
        )
        if max_bytes < 0:
            sink._error = HtmlError.memory(
                MemoryError(MemoryError.InvalidLayout, max_bytes, 0)
            )
        return sink^

    @staticmethod
    def measuring_prefix(max_bytes: Int) -> HtmlSink[MutUnsafeUntrackedOrigin]:
        """Measure bytes emitted strictly before the single `StreamOutletNode`.
        """
        var empty = Span[mut=True, UInt8, MutUnsafeUntrackedOrigin]()
        var sink = HtmlSink[MutUnsafeUntrackedOrigin](
            _counting_buf=empty,
            max_bytes=max_bytes,
            stream_phase=.prefix,
        )
        if max_bytes < 0:
            sink._error = HtmlError.memory(
                MemoryError(MemoryError.InvalidLayout, max_bytes, 0)
            )
        return sink^

    @staticmethod
    def measuring_suffix(max_bytes: Int) -> HtmlSink[MutUnsafeUntrackedOrigin]:
        """Measure bytes emitted strictly after the single `StreamOutletNode`.
        """
        var empty = Span[mut=True, UInt8, MutUnsafeUntrackedOrigin]()
        var sink = HtmlSink[MutUnsafeUntrackedOrigin](
            _counting_buf=empty,
            max_bytes=max_bytes,
            stream_phase=.suffix,
        )
        if max_bytes < 0:
            sink._error = HtmlError.memory(
                MemoryError(MemoryError.InvalidLayout, max_bytes, 0)
            )
        return sink^

    @staticmethod
    def prefix[o: MutOrigin](buf: Span[mut=True, UInt8, o]) -> HtmlSink[o]:
        """Construct a sink emitting only the prefix before `StreamOutletNode`.
        """
        return HtmlSink[o](buf, .prefix)

    @staticmethod
    def suffix[o: MutOrigin](buf: Span[mut=True, UInt8, o]) -> HtmlSink[o]:
        """Construct a sink emitting only the balanced suffix after `StreamOutletNode`.
        """
        return HtmlSink[o](buf, .suffix)

    @inline(.always)
    def is_emitting(self) -> Bool:
        return self._emitting and not self._error

    @inline(.always)
    def outlet_count(self) -> Int:
        return self._outlet_count

    def mark_stream_outlet(mut self):
        """Record a `StreamOutletNode` boundary and flip emission for prefix/suffix splits.
        """
        guard not self._error else:
            return
        self._outlet_count += 1
        match self._stream_phase:
            case .prefix:
                if self._outlet_count == 1:
                    self._emitting = False
                else:
                    self._error = HtmlError.invalid_stream_outlet()
            case .suffix:
                if self._outlet_count == 1:
                    self._emitting = True
                else:
                    self._error = HtmlError.invalid_stream_outlet()
            case .all:
                pass

    @inline(.always)
    def checkpoint(self) -> Int:
        """Capture the current written byte offset for atomic rollback."""
        return self._len

    @inline(.always)
    def rollback(mut self, mark: Int):
        """Atomically rewind written bytes to `mark` (preserving sticky error state).
        """
        if mark >= 0 and mark <= self._len:
            self._len = mark

    @inline(.always)
    def rollback_and_clear(mut self, mark: Int):
        """Atomically rewind written bytes to `mark` and clear error state for fallback rendering.
        """
        if mark >= 0 and mark <= self._len:
            self._len = mark
        self._error = None

    @inline(.always)
    def clear_error(mut self):
        self._error = None

    @inline(.always)
    def set_error(mut self, var err: HtmlError):
        if not self._error:
            self._error = err^

    @inline(.always)
    def has_error(self) -> Bool:
        return Bool(self._error)

    @inline(.always)
    def error(self) -> Optional[HtmlError]:
        return self._error.copy()

    @inline(.always)
    def take_error(mut self) -> Optional[HtmlError]:
        var err = self._error^
        self._error = None
        return err^

    @inline(.always)
    def written_len(self) -> Int:
        return self._len

    @inline(.always)
    def capacity(self) -> Int:
        return self._cap

    @inline(.always)
    def remaining(self) -> Int:
        return self._cap - self._len

    def written_bytes(self) -> Span[mut=False, UInt8, origin_of(self)]:
        """Return an immutable view of the exact written UTF-8 prefix."""
        if self._counting or self._len == 0:
            return Span[mut=False, UInt8, origin_of(self)]()
        return Span[mut=False, UInt8, origin_of(self)](
            unsafe_ptr=Pointer[UInt8, origin_of(self)](
                unsafe_from_address=Int(self._buf.unsafe_ptr())
            ),
            length=self._len,
        )

    def written_str(self) -> StringSpan[origin_of(self)]:
        """Return an immutable UTF-8 `StringSpan` view of the written HTML prefix.
        """
        return StringSpan(unsafe_from_utf8=self.written_bytes())

    def finish(self) raises HtmlError -> Int:
        """Return written byte count or raise the sticky `HtmlError`."""
        if case .some(err) = self._error:
            raise err.copy()
        return self._len

    def finish_split(self) raises HtmlError -> Int:
        """Finish a prefix/suffix split pass, verifying exactly one `StreamOutletNode` was seen.
        """
        if case .some(err) = self._error:
            raise err.copy()
        guard self._outlet_count == 1 else:
            raise HtmlError.invalid_stream_outlet()
        return self._len

    @inline(.always)
    def _set_sse_prefix_mode(mut self, mode: _SsePrefixMode):
        self._sse_prefix_mode = mode

    def _write_raw_unchecked(mut self, bytes: Span[mut=False, UInt8, _]):
        guard self.is_emitting() else:
            return
        var n = len(bytes)
        guard n > 0 else:
            return
        if n > self._cap - self._len:
            self._error = HtmlError.memory(
                MemoryError(
                    MemoryError.BudgetExceeded, self._len + n, self._cap
                )
            )
            return
        if not self._counting:
            unsafe_memcpy(
                dest=self._buf.unsafe_ptr().unsafe_offset(self._len),
                src=bytes.unsafe_ptr(),
                count=n,
            )
        self._len += n

    def write_bytes(mut self, bytes: Span[mut=False, UInt8, _]):
        """Write raw bytes into the sink (with bulk memcpy fast path)."""
        guard self.is_emitting() else:
            return
        var n = len(bytes)
        guard n > 0 else:
            return
        if self._sse_prefix_mode == .none:
            self._write_raw_unchecked(bytes)
            return
        # SSE multi-line mode: expand `\n` into `\ndata: elements ` or `\ndata: signals `
        var run_start = 0
        for i in range(n):
            if bytes[i] == UInt8(0x0A):
                if i > run_start:
                    self._write_raw_unchecked(bytes[run_start:i])
                match self._sse_prefix_mode:
                    case .elements:
                        self._write_raw_unchecked(
                            StaticString("\ndata: elements ").as_bytes()
                        )
                    case .signals:
                        self._write_raw_unchecked(
                            StaticString("\ndata: signals ").as_bytes()
                        )
                    case .none:
                        pass
                if self._error:
                    return
                run_start = i + 1
        if run_start < n:
            self._write_raw_unchecked(bytes[run_start:n])

    def write_byte(mut self, b: UInt8):
        guard self.is_emitting() else:
            return
        if b == UInt8(0x0A):
            match self._sse_prefix_mode:
                case .elements:
                    self._write_raw_unchecked(
                        StaticString("\ndata: elements ").as_bytes()
                    )
                    return
                case .signals:
                    self._write_raw_unchecked(
                        StaticString("\ndata: signals ").as_bytes()
                    )
                    return
                case .none:
                    pass
        if self._len >= self._cap:
            self._error = HtmlError.memory(
                MemoryError(
                    MemoryError.BudgetExceeded, self._len + 1, self._cap
                )
            )
            return
        if not self._counting:
            self._buf[self._len] = b
        self._len += 1

    def write_string(mut self, text: StringSpan):
        """`Writer` protocol requirement."""
        self.write_bytes(text.as_bytes())

    @inline(.always)
    def write_static[chunk: StaticString](mut self):
        """Write a compile-time static string chunk via bulk copy."""
        self.write_bytes(chunk.as_bytes())

    def write_int(mut self, value: Int):
        """Format a signed integer directly into the sink with zero heap allocations.
        """
        if self._error or not self._emitting:
            return
        var buf = Array[UInt8, _MAX_INT64_DECIMAL_BYTES](fill=UInt8(0))
        var pos = _MAX_INT64_DECIMAL_BYTES
        var v = value
        if v == 0:
            self.write_byte(UInt8(ord("0")))
            return
        var negative = v < 0
        # Handle negative numbers via negative digit accumulation so Int.MIN never overflows.
        if not negative:
            v = -v
        while v != 0:
            var q = v // 10
            var r = v - q * 10
            if r > 0:
                q += 1
                r -= 10
            pos -= 1
            buf[pos] = UInt8(ord("0") - r)
            v = q
        if negative:
            pos -= 1
            buf[pos] = UInt8(ord("-"))
        var span = Span(buf)[pos:_MAX_INT64_DECIMAL_BYTES]
        self.write_bytes(span)

    def write_escaped_bytes(mut self, bytes: Span[mut=False, UInt8, _]):
        """Fast-path bulk-copy HTML escaping: escapes `& < > \" '`, `\\r` -> `&#13;`, rejects `\\0`.
        """
        if self._error or not self._emitting:
            return
        var mark = self._len
        var n = len(bytes)
        var run_start = 0
        for i in range(n):
            var c = bytes[i]
            if c == UInt8(0):
                self._len = mark
                self._error = HtmlError.null_byte()
                return
            var ent_len = 0
            if c == UInt8(ord("&")):
                if i > run_start:
                    self.write_bytes(bytes[run_start:i])
                self.write_static["&amp;"]()
                ent_len = 1
            elif c == UInt8(ord("<")):
                if i > run_start:
                    self.write_bytes(bytes[run_start:i])
                self.write_static["&lt;"]()
                ent_len = 1
            elif c == UInt8(ord(">")):
                if i > run_start:
                    self.write_bytes(bytes[run_start:i])
                self.write_static["&gt;"]()
                ent_len = 1
            elif c == UInt8(ord('"')):
                if i > run_start:
                    self.write_bytes(bytes[run_start:i])
                self.write_static["&quot;"]()
                ent_len = 1
            elif c == UInt8(ord("'")):
                if i > run_start:
                    self.write_bytes(bytes[run_start:i])
                self.write_static["&#x27;"]()
                ent_len = 1
            elif c == UInt8(0x0D):
                if i > run_start:
                    self.write_bytes(bytes[run_start:i])
                self.write_static["&#13;"]()
                ent_len = 1
            if ent_len != 0:
                if self._error:
                    self._len = mark
                    return
                run_start = i + 1
        if run_start < n:
            self.write_bytes(bytes[run_start:n])
            if self._error:
                self._len = mark

    @inline(.always)
    def write_escaped_text(mut self, text: StringSpan):
        """Escape HTML text content (`& < > \" '`, `\\r` -> `&#13;`, rejects `\\0`).
        """
        self.write_escaped_bytes(text.as_bytes())

    @inline(.always)
    def write_escaped_attr(mut self, value: StringSpan):
        """Escape HTML attribute value (`& < > \" '`, `\\r` -> `&#13;`, rejects `\\0`).
        """
        self.write_escaped_bytes(value.as_bytes())

    @inline(.always)
    def escaped_writer(
        mut self,
    ) -> HtmlEscapedWriter[origin_of(self), Self.origin]:
        """Borrow this sink as a zero-allocation `Writer` escaping HTML text."""
        return HtmlEscapedWriter[origin_of(self), Self.origin](Pointer(to=self))

    @inline(.always)
    def attr_escaped_writer(
        mut self,
    ) -> HtmlAttrEscapedWriter[origin_of(self), Self.origin]:
        """Borrow this sink as a zero-allocation `Writer` escaping HTML attribute values.
        """
        return HtmlAttrEscapedWriter[origin_of(self), Self.origin](
            Pointer(to=self)
        )

    def write_sanitized_url(mut self, url: StringSpan):
        """Sanitize navigation/resource URL values in a single pass.

        Strips ASCII controls (`0x00..=0x1F`, `0x7F`) when inspecting the scheme and
        neutralizes `javascript:` / `vbscript:` schemes (case-insensitively) to empty
        output. Safe URLs are emitted with full attribute escaping (and NUL rejection).
        """
        guard self.is_emitting() else:
            return
        var raw = url.as_bytes()
        guard is_safe_url_bytes(raw) else:
            # Neutralize dangerous scheme to empty string (matches Foldkit semantics).
            return
        self.write_escaped_bytes(raw)

    def write_strict_url(mut self, url: StringSpan):
        """Strict URL check: sets sticky `HtmlError.UnsafeUrl` on `javascript:`/`vbscript:`.
        """
        guard self.is_emitting() else:
            return
        var raw = url.as_bytes()
        guard is_safe_url_bytes(raw) else:
            self._error = HtmlError.unsafe_url()
            return
        self.write_escaped_bytes(raw)

    def write_raw_text_checked(mut self, content: StringSpan):
        """Emit raw-text `<script>`/`<style>` content, refusing `\\0`, `</script`, `</style`, `<!--`.
        """
        guard self.is_emitting() else:
            return
        var mark = self._len
        var raw = content.as_bytes()
        for i in range(len(raw)):
            if raw[i] == UInt8(0):
                self._len = mark
                self._error = HtmlError.null_byte()
                return
        if _contains_raw_text_breakout(raw):
            self._len = mark
            self._error = HtmlError.raw_text_breakout()
            return
        self.write_bytes(raw)
        if self._error:
            self._len = mark

    def write_comment_checked(mut self, comment: StringSpan):
        """Emit HTML comment body, refusing `\\0`, `-->`, `--!>`, leading `>`/`->`, trailing `<!-`.
        """
        guard self.is_emitting() else:
            return
        var mark = self._len
        var raw = comment.as_bytes()
        for i in range(len(raw)):
            if raw[i] == UInt8(0):
                self._len = mark
                self._error = HtmlError.null_byte()
                return
        if _contains_comment_breakout(raw):
            self._len = mark
            self._error = HtmlError.comment_breakout()
            return
        self.write_bytes(raw)
        if self._error:
            self._len = mark

    def write_script_json_escaped(mut self, json: StringSpan):
        """Emit JSON safely inside `<script>` by escaping `<` -> `\\u003c`, `>` -> `\\u003e`, `&` -> `\\u0026`.
        """
        guard self.is_emitting() else:
            return
        var mark = self._len
        var raw = json.as_bytes()
        var n = len(raw)
        var run_start = 0
        for i in range(n):
            var c = raw[i]
            if c == UInt8(0):
                self._len = mark
                self._error = HtmlError.null_byte()
                return
            var matched = False
            if c == UInt8(ord("<")):
                if i > run_start:
                    self.write_bytes(raw[run_start:i])
                self.write_static["\\u003c"]()
                matched = True
            elif c == UInt8(ord(">")):
                if i > run_start:
                    self.write_bytes(raw[run_start:i])
                self.write_static["\\u003e"]()
                matched = True
            elif c == UInt8(ord("&")):
                if i > run_start:
                    self.write_bytes(raw[run_start:i])
                self.write_static["\\u0026"]()
                matched = True
            if matched:
                if self._error:
                    self._len = mark
                    return
                run_start = i + 1
        if run_start < n:
            self.write_bytes(raw[run_start:n])
            if self._error:
                self._len = mark


# ---------------------------------------------------------------------------
# 6. Zero-allocation HTML-escaping `Writer` adapters over `HtmlSink`
# ---------------------------------------------------------------------------


struct HtmlEscapedWriter[
    sink_origin: MutOrigin,
    buf_origin: MutOrigin,
](Movable, Writer):
    """Zero-allocation `Writer` delegating directly to `HtmlSink.write_escaped_text`.
    """

    var _sink: Pointer[HtmlSink[Self.buf_origin], Self.sink_origin]

    def __init__(
        out self,
        sink: Pointer[HtmlSink[Self.buf_origin], Self.sink_origin],
    ):
        self._sink = sink

    @inline(.always)
    def write_bytes(mut self, bytes: Span[mut=False, UInt8, _]):
        self._sink[].write_escaped_bytes(bytes)

    @inline(.always)
    def write_string(mut self, text: StringSpan):
        self._sink[].write_escaped_text(text)


struct HtmlAttrEscapedWriter[
    sink_origin: MutOrigin,
    buf_origin: MutOrigin,
](Movable, Writer):
    """Zero-allocation `Writer` delegating directly to `HtmlSink.write_escaped_attr`.
    """

    var _sink: Pointer[HtmlSink[Self.buf_origin], Self.sink_origin]

    def __init__(
        out self,
        sink: Pointer[HtmlSink[Self.buf_origin], Self.sink_origin],
    ):
        self._sink = sink

    @inline(.always)
    def write_bytes(mut self, bytes: Span[mut=False, UInt8, _]):
        self._sink[].write_escaped_bytes(bytes)

    @inline(.always)
    def write_string(mut self, text: StringSpan):
        self._sink[].write_escaped_attr(text)
