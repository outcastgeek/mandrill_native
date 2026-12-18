"""Tier B: Comptime-validated HTML attributes, ARIA, SVG, Datastar, and Foldkit-style `AttrBag` + `AttrMerge`.

All static attribute keys are validated at compile time (`comptime assert is_valid_html_attr`),
allowing Datastar colons (`:`) and double-underscore modifiers (`__`) while forbidding HTML
delimiters and control characters. Repeated `class`, `style`, and Datastar `data-on:*`
attributes merge/chain automatically with zero heap allocations.
"""

from std.builtin.tuple import __TupleLike
from std.collections import Array
from std.collections.string import StringSpan
from std.ffi import c_size_t
from effect import MemoryError
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from .sink import (
    HtmlError,
    HtmlSink,
    _eq_ascii_ci,
    is_valid_html_attr,
    is_valid_html_attr_bytes,
)


# ---------------------------------------------------------------------------
# 1. Internal merge helpers (zero-allocation stack event-name set)
# ---------------------------------------------------------------------------

comptime _DATA_ON_PREFIX_LEN = 8  # len("data-on:")


def _starts_with_data_on_bytes(b: Span[mut=False, UInt8, _]) -> Bool:
    if len(b) <= _DATA_ON_PREFIX_LEN:
        return False
    var prefix = StaticString("data-on:").as_bytes()
    for i in range(_DATA_ON_PREFIX_LEN):
        if b[i] != prefix[i]:
            return False
    return True


def _starts_with_data_on(name: StaticString) -> Bool:
    return _starts_with_data_on_bytes(name.as_bytes())


def _bytes_eq(
    a: Span[mut=False, UInt8, _], b: Span[mut=False, UInt8, _]
) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def _bytes_eq_static(a: Span[mut=False, UInt8, _], b: StaticString) -> Bool:
    return _bytes_eq(a, b.as_bytes())


def _trim_ascii_spaces_bounds(b: Span[mut=False, UInt8, _]) -> Tuple[Int, Int]:
    var start = 0
    var end = len(b)
    while start < end and b[start] == UInt8(0x20):
        start += 1
    while end > start and b[end - 1] == UInt8(0x20):
        end -= 1
    return (start, end)


def _emit_class_fragment[
    origin: MutOrigin
](
    raw: Span[mut=False, UInt8, _],
    mut sink: HtmlSink[origin],
    mut has_any: Bool,
):
    var start, end = _trim_ascii_spaces_bounds(raw)
    if start >= end:
        return
    if not has_any:
        sink.write_static[' class="']()
        has_any = True
    else:
        sink.write_byte(UInt8(0x20))
    sink.write_escaped_bytes(raw[start:end])


def _emit_style_fragment[
    origin: MutOrigin
](
    raw: Span[mut=False, UInt8, _],
    mut sink: HtmlSink[origin],
    mut has_any: Bool,
    mut last_semicolon: Bool,
):
    var start, end = _trim_ascii_spaces_bounds(raw)
    if start >= end:
        return
    if not has_any:
        sink.write_static[' style="']()
        has_any = True
    elif last_semicolon:
        sink.write_byte(UInt8(0x20))
    else:
        sink.write_static["; "]()
    sink.write_escaped_bytes(raw[start:end])
    last_semicolon = raw[end - 1] == UInt8(ord(";"))


def _emit_event_fragment[
    origin: MutOrigin
](
    event_suffix: Span[mut=False, UInt8, _],
    raw: Span[mut=False, UInt8, _],
    mut sink: HtmlSink[origin],
    mut has_any: Bool,
    mut last_semicolon: Bool,
):
    var start, end = _trim_ascii_spaces_bounds(raw)
    if start >= end:
        return
    if not has_any:
        sink.write_static[" data-on:"]()
        sink.write_bytes(event_suffix)
        sink.write_static['="']()
        has_any = True
    elif last_semicolon:
        sink.write_byte(UInt8(0x20))
    else:
        sink.write_static["; "]()
    sink.write_escaped_bytes(raw[start:end])
    last_semicolon = raw[end - 1] == UInt8(ord(";"))


struct _EventNameSet[MaxEvents: Int](Movable):
    """Stack-scoped deduplicated list of `data-on:*` event suffixes during one element emit.

    Sized at compile time to the exact maximum number of event slots producible by
    the element's attribute tuple (`HtmlAttr.MAX_EVENT_SLOTS`), eliminating any
    arbitrary fixed event cap. Pointers borrow attribute name bytes strictly for
    the lexical duration of `emit_attrs_tuple`; nothing escapes the call frame.
    """

    var ptrs: Array[c_size_t, Self.MaxEvents]
    var lens: Array[Int, Self.MaxEvents]
    var count: Int
    var overflowed: Bool
    var invalid_name: Bool

    def __init__(out self):
        comptime assert (
            Self.MaxEvents >= 1
        ), "_EventNameSet requires MaxEvents >= 1"
        self.ptrs = Array[c_size_t, Self.MaxEvents](fill=c_size_t(0))
        self.lens = Array[Int, Self.MaxEvents](fill=0)
        self.count = 0
        self.overflowed = False
        self.invalid_name = False

    def span_at(self, index: Int) -> Span[mut=False, UInt8, ImmUnsafeUntrackedOrigin]:
        var n = self.lens[index]
        if n <= 0 or self.ptrs[index] == c_size_t(0):
            return Span[mut=False, UInt8, ImmUnsafeUntrackedOrigin]()
        return Span[mut=False, UInt8, ImmUnsafeUntrackedOrigin](
            unsafe_ptr=Pointer[UInt8, ImmUnsafeUntrackedOrigin](
                unsafe_from_address=Int(self.ptrs[index])
            ),
            length=n,
        )

    def add_suffix(mut self, suffix: Span[mut=False, UInt8, _]):
        var n = len(suffix)
        if n == 0 or not is_valid_html_attr_bytes(suffix):
            self.invalid_name = True
            return
        for i in range(self.count):
            if _bytes_eq(self.span_at(i), suffix):
                return
        if self.count >= Self.MaxEvents:
            self.overflowed = True
            return
        self.ptrs[self.count] = c_size_t(Int(suffix.unsafe_ptr()))
        self.lens[self.count] = n
        self.count += 1


# ---------------------------------------------------------------------------
# 2. Core HtmlAttr trait & concrete attribute types
# ---------------------------------------------------------------------------


trait HtmlAttr(Movable & Deinitable):
    """Attribute contributor supporting direct emission plus class/style/Datastar merging.
    """

    comptime MAX_EVENT_SLOTS: Int

    def emit_direct[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        ...

    def emit_class_parts[
        origin: MutOrigin
    ](self, mut sink: HtmlSink[origin], mut has_any: Bool):
        ...

    def emit_style_parts[
        origin: MutOrigin
    ](
        self,
        mut sink: HtmlSink[origin],
        mut has_any: Bool,
        mut last_semicolon: Bool,
    ):
        ...

    def collect_event_suffixes[
        MaxEvents: Int
    ](self, mut names: _EventNameSet[MaxEvents]):
        ...

    def emit_event_parts[
        origin: MutOrigin
    ](
        self,
        event_suffix: Span[mut=False, UInt8, _],
        mut sink: HtmlSink[origin],
        mut has_any: Bool,
        mut last_semicolon: Bool,
    ):
        ...


struct StaticAttr[Name: StaticString, origin: ImmOrigin](
    Copyable, HtmlAttr, ImplicitlyCopyable, UnsafeAuditedCapture
):
    """Compile-time validated attribute key (`class`, `style`, and `data-on:*` auto-merge).
    """

    comptime MAX_EVENT_SLOTS = 1 if _starts_with_data_on(Self.Name) else 0

    var value: StringSpan[Self.origin]

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self == StaticAttr[Self.Name, ImmStaticOrigin]
        ), "StaticAttr stored in an Effect capture must have ImmStaticOrigin"

    def __init__(out self, value: StringSpan[Self.origin]):
        comptime assert is_valid_html_attr(Self.Name), (
            "Invalid HTML attribute name (empty, control/space, or HTML"
            " delimiter)"
        )
        self.value = value

    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        comptime if (
            Self.Name != "class"
            and Self.Name != "style"
            and not _starts_with_data_on(Self.Name)
        ):
            sink.write_byte(UInt8(0x20))
            sink.write_static[Self.Name]()
            sink.write_static['="']()
            sink.write_escaped_attr(self.value)
            sink.write_byte(UInt8(ord('"')))

    def emit_class_parts[
        o: MutOrigin
    ](self, mut sink: HtmlSink[o], mut has_any: Bool):
        comptime if Self.Name == "class":
            _emit_class_fragment(self.value.as_bytes(), sink, has_any)

    def emit_style_parts[
        o: MutOrigin
    ](
        self,
        mut sink: HtmlSink[o],
        mut has_any: Bool,
        mut last_semicolon: Bool,
    ):
        comptime if Self.Name == "style":
            _emit_style_fragment(
                self.value.as_bytes(), sink, has_any, last_semicolon
            )

    def collect_event_suffixes[
        MaxEvents: Int
    ](self, mut names: _EventNameSet[MaxEvents]):
        comptime if _starts_with_data_on(Self.Name):
            var raw = Self.Name.as_bytes()
            names.add_suffix(raw[_DATA_ON_PREFIX_LEN : len(raw)])

    def emit_event_parts[
        o: MutOrigin
    ](
        self,
        event_suffix: Span[mut=False, UInt8, _],
        mut sink: HtmlSink[o],
        mut has_any: Bool,
        mut last_semicolon: Bool,
    ):
        comptime if _starts_with_data_on(Self.Name):
            var raw = Self.Name.as_bytes()
            var my_suffix = raw[_DATA_ON_PREFIX_LEN : len(raw)]
            if _bytes_eq(event_suffix, my_suffix):
                _emit_event_fragment(
                    event_suffix,
                    self.value.as_bytes(),
                    sink,
                    has_any,
                    last_semicolon,
                )


struct DatastarPrefixedAttr[
    Prefix: StaticString, Suffix: StaticString, origin: ImmOrigin
](Copyable, HtmlAttr, ImplicitlyCopyable, UnsafeAuditedCapture):
    """Compile-time validated prefixed Datastar attribute (e.g. `data-class:<name>`, `data-attr:<name>`).
    """

    comptime MAX_EVENT_SLOTS = 0

    var value: StringSpan[Self.origin]

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self
            == DatastarPrefixedAttr[Self.Prefix, Self.Suffix, ImmStaticOrigin]
        ), "DatastarPrefixedAttr in Effect capture must have ImmStaticOrigin"

    def __init__(out self, value: StringSpan[Self.origin]):
        comptime assert is_valid_html_attr(
            Self.Prefix
        ), "Invalid Datastar attribute prefix"
        comptime assert is_valid_html_attr(
            Self.Suffix
        ), "Invalid Datastar attribute suffix"
        self.value = value

    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        sink.write_byte(UInt8(0x20))
        sink.write_static[Self.Prefix]()
        sink.write_static[Self.Suffix]()
        sink.write_static['="']()
        sink.write_escaped_attr(self.value)
        sink.write_byte(UInt8(ord('"')))

    def emit_class_parts[
        o: MutOrigin
    ](self, mut sink: HtmlSink[o], mut has_any: Bool):
        pass

    def emit_style_parts[
        o: MutOrigin
    ](
        self,
        mut sink: HtmlSink[o],
        mut has_any: Bool,
        mut last_semicolon: Bool,
    ):
        pass

    def collect_event_suffixes[
        MaxEvents: Int
    ](self, mut names: _EventNameSet[MaxEvents]):
        pass

    def emit_event_parts[
        o: MutOrigin
    ](
        self,
        event_suffix: Span[mut=False, UInt8, _],
        mut sink: HtmlSink[o],
        mut has_any: Bool,
        mut last_semicolon: Bool,
    ):
        pass


struct StaticBoolAttr[Name: StaticString](
    Copyable, HtmlAttr, ImplicitlyCopyable, UnsafeAuditedCapture
):
    """Compile-time validated boolean HTML attribute (emits ` <Name>` when `enabled=True`).
    """

    comptime MAX_EVENT_SLOTS = 0

    var enabled: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, enabled: Bool = True):
        comptime assert is_valid_html_attr(
            Self.Name
        ), "Invalid boolean HTML attribute name"
        self.enabled = enabled

    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        if self.enabled:
            sink.write_byte(UInt8(0x20))
            sink.write_static[Self.Name]()

    def emit_class_parts[
        o: MutOrigin
    ](self, mut sink: HtmlSink[o], mut has_any: Bool):
        pass

    def emit_style_parts[
        o: MutOrigin
    ](
        self,
        mut sink: HtmlSink[o],
        mut has_any: Bool,
        mut last_semicolon: Bool,
    ):
        pass

    def collect_event_suffixes[
        MaxEvents: Int
    ](self, mut names: _EventNameSet[MaxEvents]):
        pass

    def emit_event_parts[
        o: MutOrigin
    ](
        self,
        event_suffix: Span[mut=False, UInt8, _],
        mut sink: HtmlSink[o],
        mut has_any: Bool,
        mut last_semicolon: Bool,
    ):
        pass


struct OptionalAttr[Name: StaticString, origin: ImmOrigin](
    Copyable, HtmlAttr, Movable, UnsafeAuditedCapture
):
    """Compile-time validated attribute emitted only when value is `.some(...)`.
    """

    comptime MAX_EVENT_SLOTS = 1 if _starts_with_data_on(Self.Name) else 0

    var value: Optional[StringSpan[Self.origin]]

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self == OptionalAttr[Self.Name, ImmStaticOrigin]
        ), "OptionalAttr stored in an Effect capture must have ImmStaticOrigin"

    def __init__(out self, value: Optional[StringSpan[Self.origin]]):
        comptime assert is_valid_html_attr(
            Self.Name
        ), "Invalid optional HTML attribute name"
        self.value = value

    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        comptime if (
            Self.Name != "class"
            and Self.Name != "style"
            and not _starts_with_data_on(Self.Name)
        ):
            if case .some(val) = self.value:
                sink.write_byte(UInt8(0x20))
                sink.write_static[Self.Name]()
                sink.write_static['="']()
                sink.write_escaped_attr(val)
                sink.write_byte(UInt8(ord('"')))

    def emit_class_parts[
        o: MutOrigin
    ](self, mut sink: HtmlSink[o], mut has_any: Bool):
        comptime if Self.Name == "class":
            if case .some(val) = self.value:
                _emit_class_fragment(val.as_bytes(), sink, has_any)

    def emit_style_parts[
        o: MutOrigin
    ](
        self,
        mut sink: HtmlSink[o],
        mut has_any: Bool,
        mut last_semicolon: Bool,
    ):
        comptime if Self.Name == "style":
            if case .some(val) = self.value:
                _emit_style_fragment(
                    val.as_bytes(), sink, has_any, last_semicolon
                )

    def collect_event_suffixes[
        MaxEvents: Int
    ](self, mut names: _EventNameSet[MaxEvents]):
        comptime if _starts_with_data_on(Self.Name):
            if self.value:
                var raw = Self.Name.as_bytes()
                names.add_suffix(raw[_DATA_ON_PREFIX_LEN : len(raw)])

    def emit_event_parts[
        o: MutOrigin
    ](
        self,
        event_suffix: Span[mut=False, UInt8, _],
        mut sink: HtmlSink[o],
        mut has_any: Bool,
        mut last_semicolon: Bool,
    ):
        comptime if _starts_with_data_on(Self.Name):
            if case .some(val) = self.value:
                var raw = Self.Name.as_bytes()
                if _bytes_eq(event_suffix, raw[_DATA_ON_PREFIX_LEN : len(raw)]):
                    _emit_event_fragment(
                        event_suffix,
                        val.as_bytes(),
                        sink,
                        has_any,
                        last_semicolon,
                    )


struct IntAttr[Name: StaticString](
    Copyable, HtmlAttr, ImplicitlyCopyable, UnsafeAuditedCapture
):
    """Zero-allocation integer attribute (e.g. `tabindex`, `width`, `height`, `colspan`).
    """

    comptime MAX_EVENT_SLOTS = 0

    var value: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, value: Int):
        comptime assert is_valid_html_attr(
            Self.Name
        ), "Invalid integer HTML attribute name"
        self.value = value

    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        sink.write_byte(UInt8(0x20))
        sink.write_static[Self.Name]()
        sink.write_static['="']()
        sink.write_int(self.value)
        sink.write_byte(UInt8(ord('"')))

    def emit_class_parts[
        o: MutOrigin
    ](self, mut sink: HtmlSink[o], mut has_any: Bool):
        pass

    def emit_style_parts[
        o: MutOrigin
    ](
        self,
        mut sink: HtmlSink[o],
        mut has_any: Bool,
        mut last_semicolon: Bool,
    ):
        pass

    def collect_event_suffixes[
        MaxEvents: Int
    ](self, mut names: _EventNameSet[MaxEvents]):
        pass

    def emit_event_parts[
        o: MutOrigin
    ](
        self,
        event_suffix: Span[mut=False, UInt8, _],
        mut sink: HtmlSink[o],
        mut has_any: Bool,
        mut last_semicolon: Bool,
    ):
        pass


struct WritableAttr[Name: StaticString, V: Writable & Movable & Deinitable](
    HtmlAttr, UnsafeAuditedCapture
):
    """Compile-time validated attribute streaming any `Writable` value directly into `HtmlSink`.

    Escapes attribute values (`& < > \" '`, `\\r` -> `&#13;`, rejects `\\0`) with
    atomic checkpoint/rollback on sticky `HtmlError` and zero intermediate `String`
    allocations. Rejects mergeable `class`, `style`, and `data-on:*` at compile time.
    """

    comptime MAX_EVENT_SLOTS = 0

    var value: Self.V

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.V]()

    def __init__(out self, var value: Self.V):
        comptime assert is_valid_html_attr(Self.Name), (
            "Invalid HTML attribute name (empty, control/space, or HTML"
            " delimiter)"
        )
        comptime assert not _eq_ascii_ci(
            Self.Name, "class"
        ), "WritableAttr does not support mergeable 'class'; use cls(...)"
        comptime assert not _eq_ascii_ci(
            Self.Name, "style"
        ), "WritableAttr does not support mergeable 'style'; use style(...)"
        comptime assert not _starts_with_data_on(Self.Name), (
            "WritableAttr does not support mergeable 'data-on:*'; use"
            " datastar_event(...)"
        )
        self.value = value^

    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        if not sink.is_emitting():
            return
        var mark = sink.checkpoint()
        sink.write_byte(UInt8(0x20))
        sink.write_static[Self.Name]()
        sink.write_static['="']()
        if sink.has_error():
            sink.rollback(mark)
            return
        var w = sink.attr_escaped_writer()
        self.value.write_to(w)
        if sink.has_error():
            sink.rollback(mark)
            return
        sink.write_byte(UInt8(ord('"')))
        if sink.has_error():
            sink.rollback(mark)

    def emit_class_parts[
        o: MutOrigin
    ](self, mut sink: HtmlSink[o], mut has_any: Bool):
        pass

    def emit_style_parts[
        o: MutOrigin
    ](
        self,
        mut sink: HtmlSink[o],
        mut has_any: Bool,
        mut last_semicolon: Bool,
    ):
        pass

    def collect_event_suffixes[
        MaxEvents: Int
    ](self, mut names: _EventNameSet[MaxEvents]):
        pass

    def emit_event_parts[
        o: MutOrigin
    ](
        self,
        event_suffix: Span[mut=False, UInt8, _],
        mut sink: HtmlSink[o],
        mut has_any: Bool,
        mut last_semicolon: Bool,
    ):
        pass


struct UrlAttr[Name: StaticString, origin: ImmOrigin](
    Copyable, HtmlAttr, ImplicitlyCopyable, UnsafeAuditedCapture
):
    """Auto-sanitized URL attribute (`href`, `src`, `action`, `formaction`).

    Neutralizes `javascript:` / `vbscript:` schemes (even when obfuscated with ASCII
    control characters) in a single pass.
    """

    comptime MAX_EVENT_SLOTS = 0

    var url: StringSpan[Self.origin]

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self == UrlAttr[Self.Name, ImmStaticOrigin]
        ), "UrlAttr stored in an Effect capture must have ImmStaticOrigin"

    def __init__(out self, url: StringSpan[Self.origin]):
        comptime assert is_valid_html_attr(
            Self.Name
        ), "Invalid URL HTML attribute name"
        self.url = url

    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        sink.write_byte(UInt8(0x20))
        sink.write_static[Self.Name]()
        sink.write_static['="']()
        sink.write_sanitized_url(self.url)
        sink.write_byte(UInt8(ord('"')))

    def emit_class_parts[
        o: MutOrigin
    ](self, mut sink: HtmlSink[o], mut has_any: Bool):
        pass

    def emit_style_parts[
        o: MutOrigin
    ](
        self,
        mut sink: HtmlSink[o],
        mut has_any: Bool,
        mut last_semicolon: Bool,
    ):
        pass

    def collect_event_suffixes[
        MaxEvents: Int
    ](self, mut names: _EventNameSet[MaxEvents]):
        pass

    def emit_event_parts[
        o: MutOrigin
    ](
        self,
        event_suffix: Span[mut=False, UInt8, _],
        mut sink: HtmlSink[o],
        mut has_any: Bool,
        mut last_semicolon: Bool,
    ):
        pass


struct ClassAttr[origin: ImmOrigin](
    Copyable, HtmlAttr, ImplicitlyCopyable, UnsafeAuditedCapture
):
    """Space-merged CSS `class` attribute fragment."""

    comptime MAX_EVENT_SLOTS = 0

    var classes: StringSpan[Self.origin]

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self == ClassAttr[ImmStaticOrigin]
        ), "ClassAttr stored in an Effect capture must have ImmStaticOrigin"

    def __init__(out self, classes: StringSpan[Self.origin]):
        self.classes = classes

    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        pass

    def emit_class_parts[
        o: MutOrigin
    ](self, mut sink: HtmlSink[o], mut has_any: Bool):
        _emit_class_fragment(self.classes.as_bytes(), sink, has_any)

    def emit_style_parts[
        o: MutOrigin
    ](
        self,
        mut sink: HtmlSink[o],
        mut has_any: Bool,
        mut last_semicolon: Bool,
    ):
        pass

    def collect_event_suffixes[
        MaxEvents: Int
    ](self, mut names: _EventNameSet[MaxEvents]):
        pass

    def emit_event_parts[
        o: MutOrigin
    ](
        self,
        event_suffix: Span[mut=False, UInt8, _],
        mut sink: HtmlSink[o],
        mut has_any: Bool,
        mut last_semicolon: Bool,
    ):
        pass


struct StyleAttr[origin: ImmOrigin](
    Copyable, HtmlAttr, ImplicitlyCopyable, UnsafeAuditedCapture
):
    """Semicolon-merged inline `style` attribute fragment."""

    comptime MAX_EVENT_SLOTS = 0

    var css: StringSpan[Self.origin]

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self == StyleAttr[ImmStaticOrigin]
        ), "StyleAttr stored in an Effect capture must have ImmStaticOrigin"

    def __init__(out self, css: StringSpan[Self.origin]):
        self.css = css

    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        pass

    def emit_class_parts[
        o: MutOrigin
    ](self, mut sink: HtmlSink[o], mut has_any: Bool):
        pass

    def emit_style_parts[
        o: MutOrigin
    ](
        self,
        mut sink: HtmlSink[o],
        mut has_any: Bool,
        mut last_semicolon: Bool,
    ):
        _emit_style_fragment(self.css.as_bytes(), sink, has_any, last_semicolon)

    def collect_event_suffixes[
        MaxEvents: Int
    ](self, mut names: _EventNameSet[MaxEvents]):
        pass

    def emit_event_parts[
        o: MutOrigin
    ](
        self,
        event_suffix: Span[mut=False, UInt8, _],
        mut sink: HtmlSink[o],
        mut has_any: Bool,
        mut last_semicolon: Bool,
    ):
        pass


struct DatastarEventAttr[Event: StaticString, origin: ImmOrigin](
    Copyable, HtmlAttr, ImplicitlyCopyable, UnsafeAuditedCapture
):
    """Compile-time validated Datastar event attribute (`data-on:<Event>`) with `; ` chaining.

    Supports modifiers such as `click`, `keydown__window`, `input__debounce.250ms`, `submit__prevent`.
    """

    comptime MAX_EVENT_SLOTS = 1

    var expr: StringSpan[Self.origin]

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self == DatastarEventAttr[Self.Event, ImmStaticOrigin]
        ), "DatastarEventAttr in Effect capture must have ImmStaticOrigin"

    def __init__(out self, expr: StringSpan[Self.origin]):
        comptime assert is_valid_html_attr(
            Self.Event
        ), "Invalid Datastar event name in data-on:<Event>"
        self.expr = expr

    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        pass

    def emit_class_parts[
        o: MutOrigin
    ](self, mut sink: HtmlSink[o], mut has_any: Bool):
        pass

    def emit_style_parts[
        o: MutOrigin
    ](
        self,
        mut sink: HtmlSink[o],
        mut has_any: Bool,
        mut last_semicolon: Bool,
    ):
        pass

    def collect_event_suffixes[
        MaxEvents: Int
    ](self, mut names: _EventNameSet[MaxEvents]):
        names.add_suffix(Self.Event.as_bytes())

    def emit_event_parts[
        o: MutOrigin
    ](
        self,
        event_suffix: Span[mut=False, UInt8, _],
        mut sink: HtmlSink[o],
        mut has_any: Bool,
        mut last_semicolon: Bool,
    ):
        if _bytes_eq_static(event_suffix, Self.Event):
            _emit_event_fragment(
                event_suffix,
                self.expr.as_bytes(),
                sink,
                has_any,
                last_semicolon,
            )


struct DynamicAttr[origin: ImmOrigin](
    Copyable, HtmlAttr, ImplicitlyCopyable, UnsafeAuditedCapture
):
    """Runtime-validated attribute key/value pair (participates in class/style/data-on:* merging).
    """

    comptime MAX_EVENT_SLOTS = 1

    var name: StringSpan[Self.origin]
    var value: StringSpan[Self.origin]

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self == DynamicAttr[ImmStaticOrigin]
        ), "DynamicAttr stored in an Effect capture must have ImmStaticOrigin"

    def __init__(
        out self,
        name: StringSpan[Self.origin],
        value: StringSpan[Self.origin],
    ):
        self.name = name
        self.value = value

    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        var nb = self.name.as_bytes()
        if not is_valid_html_attr_bytes(nb):
            sink.set_error(HtmlError.invalid_attribute_name())
            return
        if (
            _bytes_eq_static(nb, "class")
            or _bytes_eq_static(nb, "style")
            or _starts_with_data_on_bytes(nb)
        ):
            return
        sink.write_byte(UInt8(0x20))
        sink.write_bytes(nb)
        sink.write_static['="']()
        sink.write_escaped_attr(self.value)
        sink.write_byte(UInt8(ord('"')))

    def emit_class_parts[
        o: MutOrigin
    ](self, mut sink: HtmlSink[o], mut has_any: Bool):
        var nb = self.name.as_bytes()
        if _bytes_eq_static(nb, "class"):
            _emit_class_fragment(self.value.as_bytes(), sink, has_any)

    def emit_style_parts[
        o: MutOrigin
    ](
        self,
        mut sink: HtmlSink[o],
        mut has_any: Bool,
        mut last_semicolon: Bool,
    ):
        var nb = self.name.as_bytes()
        if _bytes_eq_static(nb, "style"):
            _emit_style_fragment(
                self.value.as_bytes(), sink, has_any, last_semicolon
            )

    def collect_event_suffixes[
        MaxEvents: Int
    ](self, mut names: _EventNameSet[MaxEvents]):
        var nb = self.name.as_bytes()
        if _starts_with_data_on_bytes(nb):
            names.add_suffix(nb[_DATA_ON_PREFIX_LEN : len(nb)])

    def emit_event_parts[
        o: MutOrigin
    ](
        self,
        event_suffix: Span[mut=False, UInt8, _],
        mut sink: HtmlSink[o],
        mut has_any: Bool,
        mut last_semicolon: Bool,
    ):
        var nb = self.name.as_bytes()
        if _starts_with_data_on_bytes(nb):
            if _bytes_eq(event_suffix, nb[_DATA_ON_PREFIX_LEN : len(nb)]):
                _emit_event_fragment(
                    event_suffix,
                    self.value.as_bytes(),
                    sink,
                    has_any,
                    last_semicolon,
                )


# ---------------------------------------------------------------------------
# 3. Foldkit-style consumer-bounded AttrBag & AttrMerge
# ---------------------------------------------------------------------------


enum AttrEntryKind(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """Typed Mojo 1.3 attribute entry category stored inside `AttrBag`."""

    case normal
    case bool_
    case url
    case cls
    case style
    case event

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def _discriminant(self) -> UInt8:
        match self:
            case .normal:
                return UInt8(0)
            case .bool_:
                return UInt8(1)
            case .url:
                return UInt8(2)
            case .cls:
                return UInt8(3)
            case .style:
                return UInt8(4)
            case .event:
                return UInt8(5)

    @inline(.always)
    def __eq__(self, other: Self) -> Bool:
        return self._discriminant() == other._discriminant()

    def write_to(self, mut writer: Some[Writer]):
        match self:
            case .normal:
                writer.write("AttrEntryKind.normal")
            case .bool_:
                writer.write("AttrEntryKind.bool_")
            case .url:
                writer.write("AttrEntryKind.url")
            case .cls:
                writer.write("AttrEntryKind.cls")
            case .style:
                writer.write("AttrEntryKind.style")
            case .event:
                writer.write("AttrEntryKind.event")


@fieldwise_init
struct AttrEntry[origin: ImmOrigin](
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Single bounded entry stored inside `AttrBag`."""

    var kind: AttrEntryKind
    var name: StringSpan[Self.origin]
    var value: StringSpan[Self.origin]
    var enabled: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self == AttrEntry[ImmStaticOrigin]
        ), "AttrEntry stored in an Effect capture must have ImmStaticOrigin"

    @staticmethod
    def empty() -> Self:
        return Self(
            .normal,
            StringSpan[Self.origin](),
            StringSpan[Self.origin](),
            False,
        )


struct AttrBag[origin: ImmOrigin, Cap: Int](
    Copyable, HtmlAttr, Movable, Sized, UnsafeAuditedCapture
):
    """Foldkit-inspired composable attribute bag with explicit consumer-bounded capacity.

    Zero hidden heap allocations, zero ambient globals, zero hidden default capacity.
    Spreading an `AttrBag` into an element's attribute tuple merges `class` (space-joined),
    `style` (semicolon-joined), and Datastar `data-on:*` handlers (`;` chained) with any
    sibling attributes instead of overwriting them.
    """

    comptime MAX_EVENT_SLOTS = Self.Cap

    var _entries: Array[AttrEntry[Self.origin], Self.Cap]
    var _count: Int
    var _overflowed: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self == AttrBag[ImmStaticOrigin, Self.Cap]
        ), "AttrBag stored in an Effect capture must have ImmStaticOrigin"

    def __init__(out self):
        comptime assert Self.Cap >= 1, "AttrBag capacity must be >= 1"
        self._entries = Array[AttrEntry[Self.origin], Self.Cap](
            fill=AttrEntry[Self.origin].empty()
        )
        self._count = 0
        self._overflowed = False

    def __len__(self) -> Int:
        return self._count

    def capacity(self) -> Int:
        return Self.Cap

    def is_full(self) -> Bool:
        return self._count >= Self.Cap

    def overflowed(self) -> Bool:
        return self._overflowed

    def _push_entry(mut self, entry: AttrEntry[Self.origin]) -> Bool:
        if self._count >= Self.Cap:
            self._overflowed = True
            return False
        self._entries[self._count] = entry
        self._count += 1
        return True

    def push(
        mut self,
        name: StringSpan[Self.origin],
        value: StringSpan[Self.origin],
    ) -> Bool:
        """Append an attribute; classifies `class`, `style`, and `data-on:*` for merging.
        """
        var nb = name.as_bytes()
        if _bytes_eq_static(nb, "class"):
            return self.push_class(value)
        if _bytes_eq_static(nb, "style"):
            return self.push_style(value)
        if _starts_with_data_on_bytes(nb):
            return self._push_entry(
                AttrEntry[Self.origin](.event, name, value, True)
            )
        return self._push_entry(
            AttrEntry[Self.origin](.normal, name, value, True)
        )

    def push_bool(
        mut self, name: StringSpan[Self.origin], enabled: Bool = True
    ) -> Bool:
        if not enabled:
            return True
        return self._push_entry(
            AttrEntry[Self.origin](
                .bool_, name, StringSpan[Self.origin](), True
            )
        )

    def push_url(
        mut self,
        name: StringSpan[Self.origin],
        url: StringSpan[Self.origin],
    ) -> Bool:
        return self._push_entry(
            AttrEntry[Self.origin](.url, name, url, True)
        )

    def push_class(mut self, cls_str: StringSpan[Self.origin]) -> Bool:
        return self._push_entry(
            AttrEntry[Self.origin](
                .cls, StringSpan[Self.origin](), cls_str, True
            )
        )

    def push_style(mut self, style_str: StringSpan[Self.origin]) -> Bool:
        return self._push_entry(
            AttrEntry[Self.origin](
                .style, StringSpan[Self.origin](), style_str, True
            )
        )

    def push_event(
        mut self,
        event_attr_name: StringSpan[Self.origin],
        expr: StringSpan[Self.origin],
    ) -> Bool:
        """Append a Datastar `data-on:*` handler (e.g. `data-on:click`, `data-on:keydown__window`).
        """
        return self._push_entry(
            AttrEntry[Self.origin](.event, event_attr_name, expr, True)
        )

    def extend_from[
        OtherCap: Int
    ](mut self, other: AttrBag[Self.origin, OtherCap]) -> Bool:
        """Merge all entries from `other` into `self` without overwriting classes/styles/events.
        """
        if other._overflowed:
            self._overflowed = True
        var ok = True
        for i in range(other._count):
            if not self._push_entry(other._entries[i]):
                ok = False
        return ok

    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        if self._overflowed:
            sink.set_error(
                HtmlError.memory(
                    MemoryError(
                        MemoryError.CapacityExceeded, self._count + 1, Self.Cap
                    )
                )
            )
            return
        for i in range(self._count):
            var e = self._entries[i]
            guard e.enabled else:
                continue
            match e.kind:
                case .cls | .style | .event:
                    continue
                case .bool_:
                    var nb = e.name.as_bytes()
                    guard is_valid_html_attr_bytes(nb) else:
                        sink.set_error(HtmlError.invalid_attribute_name())
                        return
                    sink.write_byte(UInt8(0x20))
                    sink.write_bytes(nb)
                case .url:
                    var nb = e.name.as_bytes()
                    guard is_valid_html_attr_bytes(nb) else:
                        sink.set_error(HtmlError.invalid_attribute_name())
                        return
                    sink.write_byte(UInt8(0x20))
                    sink.write_bytes(nb)
                    sink.write_static['="']()
                    sink.write_sanitized_url(e.value)
                    sink.write_byte(UInt8(ord('"')))
                case .normal:
                    var nb = e.name.as_bytes()
                    guard is_valid_html_attr_bytes(nb) else:
                        sink.set_error(HtmlError.invalid_attribute_name())
                        return
                    sink.write_byte(UInt8(0x20))
                    sink.write_bytes(nb)
                    sink.write_static['="']()
                    sink.write_escaped_attr(e.value)
                    sink.write_byte(UInt8(ord('"')))

    def emit_class_parts[
        o: MutOrigin
    ](self, mut sink: HtmlSink[o], mut has_any: Bool):
        for i in range(self._count):
            var e = self._entries[i]
            if e.enabled and e.kind == .cls:
                _emit_class_fragment(e.value.as_bytes(), sink, has_any)

    def emit_style_parts[
        o: MutOrigin
    ](
        self,
        mut sink: HtmlSink[o],
        mut has_any: Bool,
        mut last_semicolon: Bool,
    ):
        for i in range(self._count):
            var e = self._entries[i]
            if e.enabled and e.kind == .style:
                _emit_style_fragment(
                    e.value.as_bytes(), sink, has_any, last_semicolon
                )

    def collect_event_suffixes[
        MaxEvents: Int
    ](self, mut names: _EventNameSet[MaxEvents]):
        for i in range(self._count):
            var e = self._entries[i]
            if e.enabled and e.kind == .event:
                var nb = e.name.as_bytes()
                if _starts_with_data_on_bytes(nb):
                    names.add_suffix(nb[_DATA_ON_PREFIX_LEN : len(nb)])
                else:
                    names.add_suffix(nb)

    def emit_event_parts[
        o: MutOrigin
    ](
        self,
        event_suffix: Span[mut=False, UInt8, _],
        mut sink: HtmlSink[o],
        mut has_any: Bool,
        mut last_semicolon: Bool,
    ):
        for i in range(self._count):
            var e = self._entries[i]
            if e.enabled and e.kind == .event:
                var nb = e.name.as_bytes()
                var matched: Bool
                if _starts_with_data_on_bytes(nb):
                    matched = _bytes_eq(
                        event_suffix, nb[_DATA_ON_PREFIX_LEN : len(nb)]
                    )
                else:
                    matched = _bytes_eq(event_suffix, nb)
                if matched:
                    _emit_event_fragment(
                        event_suffix,
                        e.value.as_bytes(),
                        sink,
                        has_any,
                        last_semicolon,
                    )


struct _NoAttrs(Copyable, HtmlAttr, ImplicitlyCopyable, UnsafeAuditedCapture):
    """Zero-byte empty `HtmlAttr` avoiding `Tuple[]` overhead on attribute-less elements.
    """

    comptime MAX_EVENT_SLOTS = 0

    @inline(.always)
    def __init__(out self):
        pass

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    @inline(.always)
    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        pass

    @inline(.always)
    def emit_class_parts[
        o: MutOrigin
    ](self, mut sink: HtmlSink[o], mut has_any: Bool):
        pass

    def emit_style_parts[
        o: MutOrigin
    ](
        self,
        mut sink: HtmlSink[o],
        mut has_any: Bool,
        mut last_semicolon: Bool,
    ):
        pass

    @inline(.always)
    def collect_event_suffixes[
        MaxEvents: Int
    ](self, mut names: _EventNameSet[MaxEvents]):
        pass

    def emit_event_parts[
        o: MutOrigin
    ](
        self,
        event_suffix: Span[mut=False, UInt8, _],
        mut sink: HtmlSink[o],
        mut has_any: Bool,
        mut last_semicolon: Bool,
    ):
        pass


struct AttrMerge[First: HtmlAttr, Second: HtmlAttr](
    HtmlAttr, UnsafeAuditedCapture
):
    """Zero-allocation combinator merging two `HtmlAttr`s across arbitrary origins.
    """

    comptime MAX_EVENT_SLOTS = (
        Self.First.MAX_EVENT_SLOTS + Self.Second.MAX_EVENT_SLOTS
    )

    var first: Self.First
    var second: Self.Second

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.First]()
        require_owned_capture[Self.Second]()

    @inline(.always)
    def __init__(out self, var first: Self.First, var second: Self.Second):
        self.first = first^
        self.second = second^

    @inline(.always)
    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        self.first.emit_direct(sink)
        self.second.emit_direct(sink)

    @inline(.always)
    def emit_class_parts[
        o: MutOrigin
    ](self, mut sink: HtmlSink[o], mut has_any: Bool):
        self.first.emit_class_parts(sink, has_any)
        self.second.emit_class_parts(sink, has_any)

    def emit_style_parts[
        o: MutOrigin
    ](
        self,
        mut sink: HtmlSink[o],
        mut has_any: Bool,
        mut last_semicolon: Bool,
    ):
        self.first.emit_style_parts(sink, has_any, last_semicolon)
        self.second.emit_style_parts(sink, has_any, last_semicolon)

    @inline(.always)
    def collect_event_suffixes[
        MaxEvents: Int
    ](self, mut names: _EventNameSet[MaxEvents]):
        self.first.collect_event_suffixes(names)
        self.second.collect_event_suffixes(names)

    def emit_event_parts[
        o: MutOrigin
    ](
        self,
        event_suffix: Span[mut=False, UInt8, _],
        mut sink: HtmlSink[o],
        mut has_any: Bool,
        mut last_semicolon: Bool,
    ):
        self.first.emit_event_parts(event_suffix, sink, has_any, last_semicolon)
        self.second.emit_event_parts(
            event_suffix, sink, has_any, last_semicolon
        )


def merge_attrs[
    First: HtmlAttr, Second: HtmlAttr
](var first: First, var second: Second) -> AttrMerge[First, Second]:
    """Compose two `HtmlAttr` values with full class/style/Datastar event merging.
    """
    return AttrMerge[First, Second](first^, second^)


def _emit_html_attr_body[
    A: HtmlAttr, origin: MutOrigin
](attrs: A, mut sink: HtmlSink[origin]):
    if not sink.is_emitting():
        return

    attrs.emit_direct(sink)
    if sink.has_error():
        return

    var has_class = False
    attrs.emit_class_parts(sink, has_class)
    if sink.has_error():
        return
    if has_class:
        sink.write_byte(UInt8(ord('"')))

    var has_style = False
    var style_semi = False
    attrs.emit_style_parts(sink, has_style, style_semi)
    if sink.has_error():
        return
    if has_style:
        sink.write_byte(UInt8(ord('"')))

    comptime max_events = A.MAX_EVENT_SLOTS
    comptime if max_events > 0:
        var event_names = _EventNameSet[max_events]()
        attrs.collect_event_suffixes(event_names)
        if event_names.invalid_name:
            sink.set_error(HtmlError.invalid_attribute_name())
            return
        if event_names.overflowed:
            sink.set_error(
                HtmlError.memory(
                    MemoryError(
                        MemoryError.CapacityExceeded,
                        max_events + 1,
                        max_events,
                    )
                )
            )
            return
        for e_idx in range(event_names.count):
            var suffix = event_names.span_at(e_idx)
            var has_ev = False
            var ev_semi = False
            attrs.emit_event_parts(suffix, sink, has_ev, ev_semi)
            if sink.has_error():
                return
            if has_ev:
                sink.write_byte(UInt8(ord('"')))


def emit_html_attr[
    A: HtmlAttr, origin: MutOrigin
](attrs: A, mut sink: HtmlSink[origin]):
    """Emit a single `HtmlAttr` (including `AttrMerge` trees) with full class/style/event merging.
    """
    comptime if A == _NoAttrs:
        return
    _emit_html_attr_body(attrs, sink)


# ---------------------------------------------------------------------------
# 4. Monomorphic tuple attribute emitter (class + style + data-on:* merge)
# ---------------------------------------------------------------------------


def validate_attr_tuple[Attrs: __TupleLike & Movable & Deinitable]():
    """Compile-time proof that every element of `Attrs` conforms to `HtmlAttr`.
    """
    comptime attr_types = TypeList[Trait=AnyType, Attrs.__element_types]()
    comptime assert (
        Attrs == Tuple[*attr_types]
    ), "Element attributes must be a Tuple of HtmlAttr values"
    comptime for i in range(len(attr_types)):
        comptime assert conforms_to(
            attr_types[i], HtmlAttr
        ), "Every attribute tuple element must conform to HtmlAttr"


def _tuple_max_event_slots[Attrs: __TupleLike]() -> Int:
    """Compute exact compile-time upper bound of distinct `data-on:*` event slots in `Attrs`.
    """
    comptime attr_types = TypeList[Trait=AnyType, Attrs.__element_types]()
    var total = 0
    comptime for i in range(len(attr_types)):
        comptime if conforms_to(attr_types[i], HtmlAttr):
            total += attr_types[i].MAX_EVENT_SLOTS
    return total


def _emit_attr_direct_item[
    T: AnyType, origin: MutOrigin
](item: T, mut sink: HtmlSink[origin]):
    comptime if conforms_to(T, HtmlAttr):
        item.emit_direct(sink)


def _emit_attr_class_item[
    T: AnyType, origin: MutOrigin
](item: T, mut sink: HtmlSink[origin], mut has_any: Bool):
    comptime if conforms_to(T, HtmlAttr):
        item.emit_class_parts(sink, has_any)


def _emit_attr_style_item[
    T: AnyType, origin: MutOrigin
](
    item: T,
    mut sink: HtmlSink[origin],
    mut has_any: Bool,
    mut last_semicolon: Bool,
):
    comptime if conforms_to(T, HtmlAttr):
        item.emit_style_parts(sink, has_any, last_semicolon)


def _collect_attr_events_item[
    T: AnyType, MaxEvents: Int
](item: T, mut names: _EventNameSet[MaxEvents]):
    comptime if conforms_to(T, HtmlAttr):
        item.collect_event_suffixes(names)


def _emit_attr_event_item[
    T: AnyType, origin: MutOrigin
](
    item: T,
    event_suffix: Span[mut=False, UInt8, _],
    mut sink: HtmlSink[origin],
    mut has_any: Bool,
    mut last_semicolon: Bool,
):
    comptime if conforms_to(T, HtmlAttr):
        item.emit_event_parts(event_suffix, sink, has_any, last_semicolon)


trait _EmitAttrsTuple:
    def _emit_attrs_tuple_impl[
        origin: MutOrigin
    ](self, mut sink: HtmlSink[origin]):
        ...


__extension Tuple(_EmitAttrsTuple):
    def _emit_attrs_tuple_impl[
        origin: MutOrigin
    ](self, mut sink: HtmlSink[origin]):
        comptime n = len(Self.Ts)
        comptime if n == 0:
            return
        guard sink.is_emitting() else:
            return

        # 1. Direct non-mergeable attributes
        comptime for i in range(n):
            _emit_attr_direct_item(self[i], sink)
            if sink.has_error():
                return

        # 2. Merged `class="..."`
        var has_class = False
        comptime for i in range(n):
            _emit_attr_class_item(self[i], sink, has_class)
            if sink.has_error():
                return
        if has_class:
            sink.write_byte(UInt8(ord('"')))

        # 3. Merged `style="..."`
        var has_style = False
        var style_semi = False
        comptime for i in range(n):
            _emit_attr_style_item(self[i], sink, has_style, style_semi)
            if sink.has_error():
                return
        if has_style:
            sink.write_byte(UInt8(ord('"')))

        # 4. Merged Datastar `data-on:*="..."` handlers (exact comptime upper bound; skipped when 0)
        comptime max_events = _tuple_max_event_slots[Self]()
        comptime if max_events > 0:
            var event_names = _EventNameSet[max_events]()
            comptime for i in range(n):
                _collect_attr_events_item(self[i], event_names)
            if event_names.invalid_name:
                sink.set_error(HtmlError.invalid_attribute_name())
                return
            if event_names.overflowed:
                sink.set_error(
                    HtmlError.memory(
                        MemoryError(
                            MemoryError.CapacityExceeded,
                            max_events + 1,
                            max_events,
                        )
                    )
                )
                return
            for e_idx in range(event_names.count):
                var suffix = event_names.span_at(e_idx)
                var has_ev = False
                var ev_semi = False
                comptime for i in range(n):
                    _emit_attr_event_item(
                        self[i], suffix, sink, has_ev, ev_semi
                    )
                    if sink.has_error():
                        return
                if has_ev:
                    sink.write_byte(UInt8(ord('"')))


def emit_attrs_tuple[
    Attrs: __TupleLike & Movable & Deinitable, origin: MutOrigin
](attrs: Attrs, mut sink: HtmlSink[origin]):
    """Emit all attributes in `attrs`, merging `class`, `style`, and Datastar `data-on:*`.
    """
    comptime attr_types = TypeList[Trait=AnyType, Attrs.__element_types]()
    comptime assert Attrs == Tuple[*attr_types]
    comptime if conforms_to(Attrs, _EmitAttrsTuple):
        attrs._emit_attrs_tuple_impl(sink)
    else:
        comptime assert (
            False
        ), "Element attributes must be a Tuple of HtmlAttr values"


# ---------------------------------------------------------------------------
# 5. Ergonomic Standard, ARIA, and SVG Attribute Constructors
# ---------------------------------------------------------------------------


def attr[
    o: ImmOrigin, //, Name: StaticString
](value: StringSpan[o]) -> StaticAttr[Name, o]:
    return StaticAttr[Name, o](value)


def attr_w[
    Name: StaticString, V: Writable & Movable & Deinitable
](var val: V) -> WritableAttr[Name, V]:
    """Emit `<Name>="..."` by streaming any `Writable` directly into `HtmlSink` (zero heap allocation).
    """
    return WritableAttr[Name, V](val^)


def bool_attr[Name: StaticString](enabled: Bool = True) -> StaticBoolAttr[Name]:
    return StaticBoolAttr[Name](enabled)


def opt_attr[
    Name: StaticString, o: ImmOrigin
](value: Optional[StringSpan[o]]) -> OptionalAttr[Name, o]:
    return OptionalAttr[Name, o](value)


def url_attr[
    Name: StaticString, o: ImmOrigin
](url: StringSpan[o]) -> UrlAttr[Name, o]:
    return UrlAttr[Name, o](url)


def cls[o: ImmOrigin](classes: StringSpan[o]) -> ClassAttr[o]:
    return ClassAttr[o](classes)


def style[o: ImmOrigin](css: StringSpan[o]) -> StyleAttr[o]:
    return StyleAttr[o](css)


def dyn_attr[
    o: ImmOrigin
](name: StringSpan[o], value: StringSpan[o]) -> DynamicAttr[o]:
    return DynamicAttr[o](name, value)


def datastar_event[
    Event: StaticString, o: ImmOrigin
](expr: StringSpan[o]) -> DatastarEventAttr[Event, o]:
    return DatastarEventAttr[Event, o](expr)


# Common HTML5 attributes
def id_attr[o: ImmOrigin](value: StringSpan[o]) -> StaticAttr["id", o]:
    return StaticAttr["id", o](value)


def href[o: ImmOrigin](url: StringSpan[o]) -> UrlAttr["href", o]:
    return UrlAttr["href", o](url)


def src[o: ImmOrigin](url: StringSpan[o]) -> UrlAttr["src", o]:
    return UrlAttr["src", o](url)


def action[o: ImmOrigin](url: StringSpan[o]) -> UrlAttr["action", o]:
    return UrlAttr["action", o](url)


def formaction[o: ImmOrigin](url: StringSpan[o]) -> UrlAttr["formaction", o]:
    return UrlAttr["formaction", o](url)


# Explicit ARIA attribute helpers
def role[o: ImmOrigin](value: StringSpan[o]) -> StaticAttr["role", o]:
    return StaticAttr["role", o](value)


def aria_label[
    o: ImmOrigin
](value: StringSpan[o]) -> StaticAttr["aria-label", o]:
    return StaticAttr["aria-label", o](value)


def aria_expanded(
    expanded: Bool,
) -> StaticAttr["aria-expanded", ImmStaticOrigin]:
    return StaticAttr["aria-expanded", ImmStaticOrigin](
        StringSpan("true") if expanded else StringSpan("false")
    )


def aria_describedby[
    o: ImmOrigin
](value: StringSpan[o]) -> StaticAttr["aria-describedby", o]:
    return StaticAttr["aria-describedby", o](value)


def aria_invalid(invalid: Bool) -> StaticAttr["aria-invalid", ImmStaticOrigin]:
    return StaticAttr["aria-invalid", ImmStaticOrigin](
        StringSpan("true") if invalid else StringSpan("false")
    )


def aria_hidden(hidden: Bool) -> StaticAttr["aria-hidden", ImmStaticOrigin]:
    return StaticAttr["aria-hidden", ImmStaticOrigin](
        StringSpan("true") if hidden else StringSpan("false")
    )


def aria_live[o: ImmOrigin](value: StringSpan[o]) -> StaticAttr["aria-live", o]:
    return StaticAttr["aria-live", o](value)


def aria_controls[
    o: ImmOrigin
](value: StringSpan[o]) -> StaticAttr["aria-controls", o]:
    return StaticAttr["aria-controls", o](value)


def aria_current[
    o: ImmOrigin
](value: StringSpan[o]) -> StaticAttr["aria-current", o]:
    return StaticAttr["aria-current", o](value)


def aria_checked[
    o: ImmOrigin
](value: StringSpan[o]) -> StaticAttr["aria-checked", o]:
    return StaticAttr["aria-checked", o](value)


def aria_checked_bool(
    checked: Bool,
) -> StaticAttr["aria-checked", ImmStaticOrigin]:
    return StaticAttr["aria-checked", ImmStaticOrigin](
        StringSpan("true") if checked else StringSpan("false")
    )


def aria_modal(modal: Bool) -> StaticAttr["aria-modal", ImmStaticOrigin]:
    return StaticAttr["aria-modal", ImmStaticOrigin](
        StringSpan("true") if modal else StringSpan("false")
    )


def aria_labelledby[
    o: ImmOrigin
](value: StringSpan[o]) -> StaticAttr["aria-labelledby", o]:
    return StaticAttr["aria-labelledby", o](value)


def tabindex(index: Int) -> IntAttr["tabindex"]:
    return IntAttr["tabindex"](index)


# Explicit SVG attribute helpers
def view_box[o: ImmOrigin](value: StringSpan[o]) -> StaticAttr["viewBox", o]:
    return StaticAttr["viewBox", o](value)


def fill[o: ImmOrigin](value: StringSpan[o]) -> StaticAttr["fill", o]:
    return StaticAttr["fill", o](value)


def stroke[o: ImmOrigin](value: StringSpan[o]) -> StaticAttr["stroke", o]:
    return StaticAttr["stroke", o](value)


def stroke_width[
    o: ImmOrigin
](value: StringSpan[o]) -> StaticAttr["stroke-width", o]:
    return StaticAttr["stroke-width", o](value)


def stroke_linecap[
    o: ImmOrigin
](value: StringSpan[o]) -> StaticAttr["stroke-linecap", o]:
    return StaticAttr["stroke-linecap", o](value)


def stroke_linejoin[
    o: ImmOrigin
](value: StringSpan[o]) -> StaticAttr["stroke-linejoin", o]:
    return StaticAttr["stroke-linejoin", o](value)


def d[o: ImmOrigin](value: StringSpan[o]) -> StaticAttr["d", o]:
    return StaticAttr["d", o](value)


def xmlns[o: ImmOrigin](value: StringSpan[o]) -> StaticAttr["xmlns", o]:
    return StaticAttr["xmlns", o](value)


def svg_width[o: ImmOrigin](value: StringSpan[o]) -> StaticAttr["width", o]:
    return StaticAttr["width", o](value)


def svg_height[o: ImmOrigin](value: StringSpan[o]) -> StaticAttr["height", o]:
    return StaticAttr["height", o](value)


def cx[o: ImmOrigin](value: StringSpan[o]) -> StaticAttr["cx", o]:
    return StaticAttr["cx", o](value)


def cy[o: ImmOrigin](value: StringSpan[o]) -> StaticAttr["cy", o]:
    return StaticAttr["cy", o](value)


def r[o: ImmOrigin](value: StringSpan[o]) -> StaticAttr["r", o]:
    return StaticAttr["r", o](value)


def svg_x[o: ImmOrigin](value: StringSpan[o]) -> StaticAttr["x", o]:
    return StaticAttr["x", o](value)


def svg_y[o: ImmOrigin](value: StringSpan[o]) -> StaticAttr["y", o]:
    return StaticAttr["y", o](value)


def rx[o: ImmOrigin](value: StringSpan[o]) -> StaticAttr["rx", o]:
    return StaticAttr["rx", o](value)


def ry[o: ImmOrigin](value: StringSpan[o]) -> StaticAttr["ry", o]:
    return StaticAttr["ry", o](value)


# Standard WHATWG HTML5 Slot & Declarative Shadow DOM attributes
def slot_attr[o: ImmOrigin](name: StringSpan[o]) -> StaticAttr["slot", o]:
    """Standard HTML global `slot="..."` attribute for Shadow DOM slot projection.
    """
    return StaticAttr["slot", o](name)


def shadowrootdelegatesfocus(
    enabled: Bool = True,
) -> StaticBoolAttr["shadowrootdelegatesfocus"]:
    """Standard WHATWG Declarative Shadow DOM `shadowrootdelegatesfocus` attribute.
    """
    return StaticBoolAttr["shadowrootdelegatesfocus"](enabled)


def shadowrootclonable(
    enabled: Bool = True,
) -> StaticBoolAttr["shadowrootclonable"]:
    """Standard WHATWG Declarative Shadow DOM `shadowrootclonable` attribute."""
    return StaticBoolAttr["shadowrootclonable"](enabled)


def shadowrootserializable(
    enabled: Bool = True,
) -> StaticBoolAttr["shadowrootserializable"]:
    """Standard WHATWG Declarative Shadow DOM `shadowrootserializable` attribute.
    """
    return StaticBoolAttr["shadowrootserializable"](enabled)
