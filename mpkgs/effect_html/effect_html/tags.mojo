"""Pure-Mojo typed HTML5 / SVG / Web Component DSL (`Tag`, `VoidTag`, specialized tags).

Zero hardcoded HTML strings, zero tuples at call sites, zero global-heap allocations:
- Every string keyword attribute borrows as zero-copy `StringSpan[o]` (accepting `String`,
  `StaticString`, and `StringSpan` implicitly).
- Variadic `*extra` `HtmlAttr` arguments merge `class`, `style`, and Datastar `data-on:*`
  automatically with keyword `cls=` / `style=` via `emit_attrs_tuple`.
- Bracket children `[...]` accept any mix of `HtmlNode` and `Writable` (auto-escaped
  directly into `HtmlSink` with zero intermediate `String` allocation).
- Void tags (`input`, `meta`, `link`, `img`, `br`, `hr`) omit `__getitem__` so children
  on void elements are a hard compile error.
- `textarea` requires a single controlled `StringSpan` value and forbids children/`TrustedHtml`.
"""

from std.builtin.tuple import __TupleLike
from std.collections.string import StringSpan
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from .attrs import (
    HtmlAttr,
    OptionalAttr,
    _EventNameSet,
    _emit_class_fragment,
    _emit_style_fragment,
    _tuple_max_event_slots,
    emit_attrs_tuple,
    validate_attr_tuple,
)
from .compose import (
    OpenableTag,
    audit_child_tuple,
    emit_child_tuple,
    validate_child_pack,
)
from .elements import (
    HtmlNode,
    SHADOW_ROOT_CLOSED,
    SHADOW_ROOT_OPEN,
    ScriptJsonNode,
    StreamOutletNode,
    TextAreaElement,
    VoidElement,
)
from .sink import (
    HtmlError,
    HtmlSink,
    _eq_ascii_ci,
    _eq_ascii_ci_bytes,
    is_valid_html_tag,
    is_void_tag,
)


# ---------------------------------------------------------------------------
# 1. Internal zero-copy attribute emission & variadic `*extra` pack adapter
# ---------------------------------------------------------------------------


@inline(.always)
def _emit_nonempty_attr[
    Name: StaticString, o: MutOrigin
](val: StringSpan, mut sink: HtmlSink[o]):
    if len(val.as_bytes()) > 0:
        sink.write_byte(UInt8(0x20))
        sink.write_static[Name]()
        sink.write_static['="']()
        sink.write_escaped_attr(val)
        sink.write_byte(UInt8(ord('"')))


@inline(.always)
def _emit_nonempty_url[
    Name: StaticString, o: MutOrigin
](val: StringSpan, mut sink: HtmlSink[o]):
    if len(val.as_bytes()) > 0:
        sink.write_byte(UInt8(0x20))
        sink.write_static[Name]()
        sink.write_static['="']()
        sink.write_sanitized_url(val)
        sink.write_byte(UInt8(ord('"')))


@inline(.always)
def _emit_bool_flag[
    Name: StaticString, o: MutOrigin
](enabled: Bool, mut sink: HtmlSink[o]):
    if enabled:
        sink.write_byte(UInt8(0x20))
        sink.write_static[Name]()


struct _AttrPack[*As: AnyType](HtmlAttr, UnsafeAuditedCapture) where (
    As.all_conforms_to[Movable]() and As.all_conforms_to[Deinitable]()
):
    """Monomorphic adapter letting variadic `*extra: *As` participate cleanly in `emit_attrs_tuple`.
    """

    comptime MAX_EVENT_SLOTS = _tuple_max_event_slots[Tuple[*Self.As]]()

    var attrs: Tuple[*Self.As]

    @staticmethod
    def audit_capture():
        require_owned_capture[Tuple[*Self.As]]()

    def __init__(out self, var attrs: Tuple[*Self.As]):
        validate_attr_tuple[Tuple[*Self.As]]()
        self.attrs = attrs^

    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        comptime n = len(Self.As)
        comptime if n == 0:
            return
        comptime for i in range(n):
            comptime if conforms_to(Self.As[i], HtmlAttr):
                self.attrs[i].emit_direct(sink)
                if sink.has_error():
                    return

    def emit_class_parts[
        o: MutOrigin
    ](self, mut sink: HtmlSink[o], mut has_any: Bool):
        comptime n = len(Self.As)
        comptime if n == 0:
            return
        comptime for i in range(n):
            comptime if conforms_to(Self.As[i], HtmlAttr):
                self.attrs[i].emit_class_parts(sink, has_any)
                if sink.has_error():
                    return

    def emit_style_parts[
        o: MutOrigin
    ](
        self,
        mut sink: HtmlSink[o],
        mut has_any: Bool,
        mut last_semicolon: Bool,
    ):
        comptime n = len(Self.As)
        comptime if n == 0:
            return
        comptime for i in range(n):
            comptime if conforms_to(Self.As[i], HtmlAttr):
                self.attrs[i].emit_style_parts(sink, has_any, last_semicolon)
                if sink.has_error():
                    return

    def collect_event_suffixes[
        MaxEvents: Int
    ](self, mut names: _EventNameSet[MaxEvents]):
        comptime n = len(Self.As)
        comptime if n == 0:
            return
        comptime for i in range(n):
            comptime if conforms_to(Self.As[i], HtmlAttr):
                self.attrs[i].collect_event_suffixes(names)

    def emit_event_parts[
        o: MutOrigin
    ](
        self,
        event_suffix: Span[mut=False, UInt8, _],
        mut sink: HtmlSink[o],
        mut has_any: Bool,
        mut last_semicolon: Bool,
    ):
        comptime n = len(Self.As)
        comptime if n == 0:
            return
        comptime for i in range(n):
            comptime if conforms_to(Self.As[i], HtmlAttr):
                self.attrs[i].emit_event_parts(
                    event_suffix, sink, has_any, last_semicolon
                )
                if sink.has_error():
                    return


# ---------------------------------------------------------------------------
# 2. Compact zero-copy global and tag-specific HtmlAttr structs
# ---------------------------------------------------------------------------


@fieldwise_init
struct _GlobalAttrs[
    id_o: ImmOrigin,
    cls_o: ImmOrigin,
    style_o: ImmOrigin,
    role_o: ImmOrigin,
    title_o: ImmOrigin,
    slot_o: ImmOrigin,
    tabindex_o: ImmOrigin,
    lang_o: ImmOrigin,
    dir_o: ImmOrigin,
    name_o: ImmOrigin,
    value_o: ImmOrigin,
    aria_label_o: ImmOrigin,
    aria_hidden_o: ImmOrigin,
    aria_current_o: ImmOrigin,
    aria_controls_o: ImmOrigin,
    aria_expanded_o: ImmOrigin,
    aria_describedby_o: ImmOrigin,
    aria_labelledby_o: ImmOrigin,
    aria_live_o: ImmOrigin,
](Copyable, HtmlAttr, ImplicitlyCopyable, UnsafeAuditedCapture):
    comptime MAX_EVENT_SLOTS = 0

    var id: StringSpan[Self.id_o]
    var cls: StringSpan[Self.cls_o]
    var style: StringSpan[Self.style_o]
    var role: StringSpan[Self.role_o]
    var title: StringSpan[Self.title_o]
    var slot: StringSpan[Self.slot_o]
    var tabindex: StringSpan[Self.tabindex_o]
    var lang: StringSpan[Self.lang_o]
    var dir: StringSpan[Self.dir_o]
    var name: StringSpan[Self.name_o]
    var value: StringSpan[Self.value_o]
    var aria_label: StringSpan[Self.aria_label_o]
    var aria_hidden: StringSpan[Self.aria_hidden_o]
    var aria_current: StringSpan[Self.aria_current_o]
    var aria_controls: StringSpan[Self.aria_controls_o]
    var aria_expanded: StringSpan[Self.aria_expanded_o]
    var aria_describedby: StringSpan[Self.aria_describedby_o]
    var aria_labelledby: StringSpan[Self.aria_labelledby_o]
    var aria_live: StringSpan[Self.aria_live_o]
    var hidden: Bool
    var open_: Bool

    @staticmethod
    def audit_capture():
        comptime assert (
            Self
            == _GlobalAttrs[
                ImmStaticOrigin,
                ImmStaticOrigin,
                ImmStaticOrigin,
                ImmStaticOrigin,
                ImmStaticOrigin,
                ImmStaticOrigin,
                ImmStaticOrigin,
                ImmStaticOrigin,
                ImmStaticOrigin,
                ImmStaticOrigin,
                ImmStaticOrigin,
                ImmStaticOrigin,
                ImmStaticOrigin,
                ImmStaticOrigin,
                ImmStaticOrigin,
                ImmStaticOrigin,
                ImmStaticOrigin,
                ImmStaticOrigin,
                ImmStaticOrigin,
            ]
        ), (
            "Tag attributes stored in an Effect capture must have"
            " ImmStaticOrigin"
        )

    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        _emit_nonempty_attr["id"](self.id, sink)
        _emit_nonempty_attr["role"](self.role, sink)
        _emit_nonempty_attr["title"](self.title, sink)
        _emit_nonempty_attr["slot"](self.slot, sink)
        _emit_nonempty_attr["tabindex"](self.tabindex, sink)
        _emit_nonempty_attr["lang"](self.lang, sink)
        _emit_nonempty_attr["dir"](self.dir, sink)
        _emit_nonempty_attr["name"](self.name, sink)
        _emit_nonempty_attr["value"](self.value, sink)
        _emit_nonempty_attr["aria-label"](self.aria_label, sink)
        _emit_nonempty_attr["aria-hidden"](self.aria_hidden, sink)
        _emit_nonempty_attr["aria-current"](self.aria_current, sink)
        _emit_nonempty_attr["aria-controls"](self.aria_controls, sink)
        _emit_nonempty_attr["aria-expanded"](self.aria_expanded, sink)
        _emit_nonempty_attr["aria-describedby"](self.aria_describedby, sink)
        _emit_nonempty_attr["aria-labelledby"](self.aria_labelledby, sink)
        _emit_nonempty_attr["aria-live"](self.aria_live, sink)
        _emit_bool_flag["hidden"](self.hidden, sink)
        _emit_bool_flag["open"](self.open_, sink)

    def emit_class_parts[
        o: MutOrigin
    ](self, mut sink: HtmlSink[o], mut has_any: Bool):
        if len(self.cls.as_bytes()) > 0:
            _emit_class_fragment(self.cls.as_bytes(), sink, has_any)

    def emit_style_parts[
        o: MutOrigin
    ](
        self,
        mut sink: HtmlSink[o],
        mut has_any: Bool,
        mut last_semicolon: Bool,
    ):
        if len(self.style.as_bytes()) > 0:
            _emit_style_fragment(
                self.style.as_bytes(), sink, has_any, last_semicolon
            )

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


@fieldwise_init
struct _AnchorAttrs[
    href_o: ImmOrigin,
    target_o: ImmOrigin,
    rel_o: ImmOrigin,
    download_o: ImmOrigin,
](Copyable, HtmlAttr, ImplicitlyCopyable, UnsafeAuditedCapture):
    comptime MAX_EVENT_SLOTS = 0

    var href: StringSpan[Self.href_o]
    var target: StringSpan[Self.target_o]
    var rel: StringSpan[Self.rel_o]
    var download: StringSpan[Self.download_o]

    @staticmethod
    def audit_capture():
        comptime assert (
            Self
            == _AnchorAttrs[
                ImmStaticOrigin,
                ImmStaticOrigin,
                ImmStaticOrigin,
                ImmStaticOrigin,
            ]
        ), "AnchorTag attributes in Effect capture must have ImmStaticOrigin"

    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        _emit_nonempty_url["href"](self.href, sink)
        _emit_nonempty_attr["target"](self.target, sink)
        _emit_nonempty_attr["rel"](self.rel, sink)
        _emit_nonempty_attr["download"](self.download, sink)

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


@fieldwise_init
struct _FormAttrs[
    action_o: ImmOrigin,
    method_o: ImmOrigin,
    enctype_o: ImmOrigin,
](Copyable, HtmlAttr, ImplicitlyCopyable, UnsafeAuditedCapture):
    comptime MAX_EVENT_SLOTS = 0

    var action: StringSpan[Self.action_o]
    var method: StringSpan[Self.method_o]
    var enctype: StringSpan[Self.enctype_o]
    var novalidate: Bool

    @staticmethod
    def audit_capture():
        comptime assert (
            Self
            == _FormAttrs[ImmStaticOrigin, ImmStaticOrigin, ImmStaticOrigin]
        ), "FormTag attributes in Effect capture must have ImmStaticOrigin"

    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        _emit_nonempty_url["action"](self.action, sink)
        _emit_nonempty_attr["method"](self.method, sink)
        _emit_nonempty_attr["enctype"](self.enctype, sink)
        _emit_bool_flag["novalidate"](self.novalidate, sink)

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


@fieldwise_init
struct _ButtonAttrs[
    type_o: ImmOrigin,
    formaction_o: ImmOrigin,
](Copyable, HtmlAttr, ImplicitlyCopyable, UnsafeAuditedCapture):
    comptime MAX_EVENT_SLOTS = 0

    var type: StringSpan[Self.type_o]
    var formaction: StringSpan[Self.formaction_o]
    var disabled: Bool

    @staticmethod
    def audit_capture():
        comptime assert (
            Self == _ButtonAttrs[ImmStaticOrigin, ImmStaticOrigin]
        ), "ButtonTag attributes in Effect capture must have ImmStaticOrigin"

    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        _emit_nonempty_attr["type"](self.type, sink)
        _emit_nonempty_url["formaction"](self.formaction, sink)
        _emit_bool_flag["disabled"](self.disabled, sink)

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


@fieldwise_init
struct _InputAttrs[
    type_o: ImmOrigin,
    placeholder_o: ImmOrigin,
    autocomplete_o: ImmOrigin,
    min_o: ImmOrigin,
    max_o: ImmOrigin,
    step_o: ImmOrigin,
](Copyable, HtmlAttr, ImplicitlyCopyable, UnsafeAuditedCapture):
    comptime MAX_EVENT_SLOTS = 0

    var type: StringSpan[Self.type_o]
    var placeholder: StringSpan[Self.placeholder_o]
    var autocomplete: StringSpan[Self.autocomplete_o]
    var min: StringSpan[Self.min_o]
    var max: StringSpan[Self.max_o]
    var step: StringSpan[Self.step_o]
    var required: Bool
    var disabled: Bool
    var checked: Bool
    var readonly: Bool

    @staticmethod
    def audit_capture():
        comptime assert (
            Self
            == _InputAttrs[
                ImmStaticOrigin,
                ImmStaticOrigin,
                ImmStaticOrigin,
                ImmStaticOrigin,
                ImmStaticOrigin,
                ImmStaticOrigin,
            ]
        ), "InputTag attributes in Effect capture must have ImmStaticOrigin"

    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        _emit_nonempty_attr["type"](self.type, sink)
        _emit_nonempty_attr["placeholder"](self.placeholder, sink)
        _emit_nonempty_attr["autocomplete"](self.autocomplete, sink)
        _emit_nonempty_attr["min"](self.min, sink)
        _emit_nonempty_attr["max"](self.max, sink)
        _emit_nonempty_attr["step"](self.step, sink)
        _emit_bool_flag["required"](self.required, sink)
        _emit_bool_flag["disabled"](self.disabled, sink)
        _emit_bool_flag["checked"](self.checked, sink)
        _emit_bool_flag["readonly"](self.readonly, sink)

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


@fieldwise_init
struct _TextAreaAttrs[
    rows_o: ImmOrigin,
    cols_o: ImmOrigin,
    placeholder_o: ImmOrigin,
](Copyable, HtmlAttr, ImplicitlyCopyable, UnsafeAuditedCapture):
    comptime MAX_EVENT_SLOTS = 0

    var rows: StringSpan[Self.rows_o]
    var cols: StringSpan[Self.cols_o]
    var placeholder: StringSpan[Self.placeholder_o]
    var required: Bool
    var disabled: Bool
    var readonly: Bool

    @staticmethod
    def audit_capture():
        comptime assert (
            Self
            == _TextAreaAttrs[ImmStaticOrigin, ImmStaticOrigin, ImmStaticOrigin]
        ), "TextAreaTag attributes in Effect capture must have ImmStaticOrigin"

    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        _emit_nonempty_attr["rows"](self.rows, sink)
        _emit_nonempty_attr["cols"](self.cols, sink)
        _emit_nonempty_attr["placeholder"](self.placeholder, sink)
        _emit_bool_flag["required"](self.required, sink)
        _emit_bool_flag["disabled"](self.disabled, sink)
        _emit_bool_flag["readonly"](self.readonly, sink)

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


@fieldwise_init
struct _LabelAttrs[for_o: ImmOrigin](
    Copyable, HtmlAttr, ImplicitlyCopyable, UnsafeAuditedCapture
):
    comptime MAX_EVENT_SLOTS = 0

    var for_: StringSpan[Self.for_o]

    @staticmethod
    def audit_capture():
        comptime assert (
            Self == _LabelAttrs[ImmStaticOrigin]
        ), "LabelTag attributes in Effect capture must have ImmStaticOrigin"

    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        _emit_nonempty_attr["for"](self.for_, sink)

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


@fieldwise_init
struct _SelectAttrs(
    Copyable, HtmlAttr, ImplicitlyCopyable, UnsafeAuditedCapture
):
    comptime MAX_EVENT_SLOTS = 0

    var disabled: Bool
    var required: Bool
    var multiple: Bool

    @staticmethod
    def audit_capture():
        pass

    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        _emit_bool_flag["disabled"](self.disabled, sink)
        _emit_bool_flag["required"](self.required, sink)
        _emit_bool_flag["multiple"](self.multiple, sink)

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


@fieldwise_init
struct _OptionAttrs(
    Copyable, HtmlAttr, ImplicitlyCopyable, UnsafeAuditedCapture
):
    comptime MAX_EVENT_SLOTS = 0

    var selected: Bool
    var disabled: Bool

    @staticmethod
    def audit_capture():
        pass

    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        _emit_bool_flag["selected"](self.selected, sink)
        _emit_bool_flag["disabled"](self.disabled, sink)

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


@fieldwise_init
struct _LinkAttrs[
    rel_o: ImmOrigin,
    href_o: ImmOrigin,
    as_o: ImmOrigin,
    type_o: ImmOrigin,
    crossorigin_o: ImmOrigin,
](Copyable, HtmlAttr, ImplicitlyCopyable, UnsafeAuditedCapture):
    comptime MAX_EVENT_SLOTS = 0

    var rel: StringSpan[Self.rel_o]
    var href: StringSpan[Self.href_o]
    var as_: StringSpan[Self.as_o]
    var type: StringSpan[Self.type_o]
    var crossorigin: StringSpan[Self.crossorigin_o]

    @staticmethod
    def audit_capture():
        comptime assert (
            Self
            == _LinkAttrs[
                ImmStaticOrigin,
                ImmStaticOrigin,
                ImmStaticOrigin,
                ImmStaticOrigin,
                ImmStaticOrigin,
            ]
        ), "LinkTag attributes in Effect capture must have ImmStaticOrigin"

    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        _emit_nonempty_attr["rel"](self.rel, sink)
        _emit_nonempty_url["href"](self.href, sink)
        _emit_nonempty_attr["as"](self.as_, sink)
        _emit_nonempty_attr["type"](self.type, sink)
        _emit_nonempty_attr["crossorigin"](self.crossorigin, sink)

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


@fieldwise_init
struct _MetaAttrs[
    charset_o: ImmOrigin,
    content_o: ImmOrigin,
    property_o: ImmOrigin,
](Copyable, HtmlAttr, ImplicitlyCopyable, UnsafeAuditedCapture):
    comptime MAX_EVENT_SLOTS = 0

    var charset: StringSpan[Self.charset_o]
    var content: StringSpan[Self.content_o]
    var property: StringSpan[Self.property_o]

    @staticmethod
    def audit_capture():
        comptime assert (
            Self
            == _MetaAttrs[ImmStaticOrigin, ImmStaticOrigin, ImmStaticOrigin]
        ), "MetaTag attributes in Effect capture must have ImmStaticOrigin"

    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        _emit_nonempty_attr["charset"](self.charset, sink)
        _emit_nonempty_attr["content"](self.content, sink)
        _emit_nonempty_attr["property"](self.property, sink)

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


@fieldwise_init
struct _ImgAttrs[
    src_o: ImmOrigin,
    alt_o: ImmOrigin,
    width_o: ImmOrigin,
    height_o: ImmOrigin,
    loading_o: ImmOrigin,
](Copyable, HtmlAttr, ImplicitlyCopyable, UnsafeAuditedCapture):
    comptime MAX_EVENT_SLOTS = 0

    var src: StringSpan[Self.src_o]
    var alt: StringSpan[Self.alt_o]
    var width: StringSpan[Self.width_o]
    var height: StringSpan[Self.height_o]
    var loading: StringSpan[Self.loading_o]

    @staticmethod
    def audit_capture():
        comptime assert (
            Self
            == _ImgAttrs[
                ImmStaticOrigin,
                ImmStaticOrigin,
                ImmStaticOrigin,
                ImmStaticOrigin,
                ImmStaticOrigin,
            ]
        ), "ImgTag attributes in Effect capture must have ImmStaticOrigin"

    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        _emit_nonempty_url["src"](self.src, sink)
        _emit_nonempty_attr["alt"](self.alt, sink)
        _emit_nonempty_attr["width"](self.width, sink)
        _emit_nonempty_attr["height"](self.height, sink)
        _emit_nonempty_attr["loading"](self.loading, sink)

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


@fieldwise_init
struct _TimeAttrs[datetime_o: ImmOrigin](
    Copyable, HtmlAttr, ImplicitlyCopyable, UnsafeAuditedCapture
):
    comptime MAX_EVENT_SLOTS = 0

    var datetime: StringSpan[Self.datetime_o]

    @staticmethod
    def audit_capture():
        comptime assert (
            Self == _TimeAttrs[ImmStaticOrigin]
        ), "TimeTag attributes in Effect capture must have ImmStaticOrigin"

    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        _emit_nonempty_attr["datetime"](self.datetime, sink)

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


@fieldwise_init
struct _ShadowRootFlags(
    Copyable, HtmlAttr, ImplicitlyCopyable, UnsafeAuditedCapture
):
    comptime MAX_EVENT_SLOTS = 0

    var delegates_focus: Bool
    var clonable: Bool
    var serializable: Bool

    @staticmethod
    def audit_capture():
        pass

    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        _emit_bool_flag["shadowrootdelegatesfocus"](self.delegates_focus, sink)
        _emit_bool_flag["shadowrootclonable"](self.clonable, sink)
        _emit_bool_flag["shadowrootserializable"](self.serializable, sink)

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


# ---------------------------------------------------------------------------
# 3. Core BoundElem, OpenTag, Tag, VoidTag
# ---------------------------------------------------------------------------


struct BoundElem[
    TagName: StaticString,
    Attrs: __TupleLike & Movable & Deinitable,
    *Cs: AnyType,
](HtmlNode, UnsafeAuditedCapture) where (
    Cs.all_conforms_to[Movable]() and Cs.all_conforms_to[Deinitable]()
):
    """Pure-Mojo monomorphic HTML/SVG/Web-Component element with `HtmlNode | Writable` children.
    """

    var attrs: Self.Attrs
    var children: Tuple[*Self.Cs]

    @staticmethod
    def audit_capture():
        require_owned_capture[Self.Attrs]()
        audit_child_tuple[Tuple[*Self.Cs]]()

    def __init__(
        out self,
        var attrs: Self.Attrs,
        var children: Tuple[*Self.Cs],
    ):
        comptime assert is_valid_html_tag(
            Self.TagName
        ), "Invalid HTML element tag name"
        comptime assert not is_void_tag(Self.TagName), (
            "Void elements cannot have children; use VoidTag / input / img /"
            " meta / link / br / hr"
        )
        comptime assert not _eq_ascii_ci(Self.TagName, "textarea"), (
            "Use textarea(value, ...) which enforces a single controlled value"
            " and forbids children/TrustedHtml"
        )
        validate_attr_tuple[Self.Attrs]()
        validate_child_pack[*Self.Cs]()
        self.attrs = attrs^
        self.children = children^

    def emit_node[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_byte(UInt8(ord("<")))
        sink.write_static[Self.TagName]()
        emit_attrs_tuple(self.attrs, sink)
        if sink.has_error():
            return
        sink.write_byte(UInt8(ord(">")))
        emit_child_tuple(self.children, sink)
        if sink.has_error():
            return
        sink.write_static["</"]()
        sink.write_static[Self.TagName]()
        sink.write_byte(UInt8(ord(">")))


struct OpenTag[
    TagName: StaticString,
    Attrs: __TupleLike & Movable & Deinitable,
](HtmlNode, OpenableTag, UnsafeAuditedCapture):
    """Attributed opening tag that acts as a childless `HtmlNode`, `OpenableTag`, or `[...]` builder.
    """

    var attrs: Self.Attrs

    @staticmethod
    def audit_capture():
        require_owned_capture[Self.Attrs]()

    def __init__(out self, var attrs: Self.Attrs):
        comptime assert is_valid_html_tag(
            Self.TagName
        ), "Invalid HTML element tag name"
        comptime assert not is_void_tag(Self.TagName), (
            "Void elements cannot use OpenTag; use VoidTag / input / img /"
            " meta / link / br / hr"
        )
        comptime assert not _eq_ascii_ci(Self.TagName, "textarea"), (
            "Use textarea(value, ...) which enforces a single controlled value"
            " and forbids children/TrustedHtml"
        )
        validate_attr_tuple[Self.Attrs]()
        self.attrs = attrs^

    def emit_open[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_byte(UInt8(ord("<")))
        sink.write_static[Self.TagName]()
        emit_attrs_tuple(self.attrs, sink)
        if sink.has_error():
            return
        sink.write_byte(UInt8(ord(">")))

    def emit_close[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["</"]()
        sink.write_static[Self.TagName]()
        sink.write_byte(UInt8(ord(">")))

    def emit_node[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        self.emit_open(sink)
        if sink.has_error():
            return
        self.emit_close(sink)

    def __getitem__[
        *Cs: AnyType,
    ](deinit self, var *children: *Cs) -> BoundElem[
        Self.TagName, Self.Attrs, *Cs
    ] where (
        Cs.all_conforms_to[Movable]() and Cs.all_conforms_to[Deinitable]()
    ):
        return BoundElem[Self.TagName, Self.Attrs, *Cs](
            self.attrs^, Tuple[*Cs](*children^)
        )


struct Tag[TagName: StaticString](
    Copyable, ImplicitlyCopyable, Movable, OpenableTag
):
    """Zero-size comptime tag builder for any non-void HTML5, SVG, or custom element (`ui-dialog`).
    """

    def __init__(out self):
        comptime assert is_valid_html_tag(
            Self.TagName
        ), "Invalid HTML element tag name"
        comptime assert not is_void_tag(Self.TagName), (
            "Void elements cannot use Tag; use VoidTag / input / img / meta /"
            " link / br / hr"
        )
        comptime assert not _eq_ascii_ci(
            Self.TagName, "textarea"
        ), "Use TextAreaTag / textarea(value, ...) instead of Tag['textarea']"

    def emit_open[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_byte(UInt8(ord("<")))
        sink.write_static[Self.TagName]()
        sink.write_byte(UInt8(ord(">")))

    def emit_close[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["</"]()
        sink.write_static[Self.TagName]()
        sink.write_byte(UInt8(ord(">")))

    def __getitem__[
        *Cs: AnyType,
    ](self, var *children: *Cs) -> BoundElem[Self.TagName, Tuple[], *Cs] where (
        Cs.all_conforms_to[Movable]() and Cs.all_conforms_to[Deinitable]()
    ):
        return BoundElem[Self.TagName, Tuple[], *Cs](
            Tuple[](), Tuple[*Cs](*children^)
        )

    def __call__[
        id_o: ImmOrigin = ImmStaticOrigin,
        cls_o: ImmOrigin = ImmStaticOrigin,
        style_o: ImmOrigin = ImmStaticOrigin,
        role_o: ImmOrigin = ImmStaticOrigin,
        title_o: ImmOrigin = ImmStaticOrigin,
        slot_o: ImmOrigin = ImmStaticOrigin,
        tabindex_o: ImmOrigin = ImmStaticOrigin,
        lang_o: ImmOrigin = ImmStaticOrigin,
        dir_o: ImmOrigin = ImmStaticOrigin,
        name_o: ImmOrigin = ImmStaticOrigin,
        value_o: ImmOrigin = ImmStaticOrigin,
        aria_label_o: ImmOrigin = ImmStaticOrigin,
        aria_hidden_o: ImmOrigin = ImmStaticOrigin,
        aria_current_o: ImmOrigin = ImmStaticOrigin,
        aria_controls_o: ImmOrigin = ImmStaticOrigin,
        aria_expanded_o: ImmOrigin = ImmStaticOrigin,
        aria_describedby_o: ImmOrigin = ImmStaticOrigin,
        aria_labelledby_o: ImmOrigin = ImmStaticOrigin,
        aria_live_o: ImmOrigin = ImmStaticOrigin,
        //,
        *As: AnyType,
    ](
        self,
        var *extra: *As,
        id: StringSpan[id_o] = StaticString(""),
        cls: StringSpan[cls_o] = StaticString(""),
        style: StringSpan[style_o] = StaticString(""),
        role: StringSpan[role_o] = StaticString(""),
        title: StringSpan[title_o] = StaticString(""),
        slot: StringSpan[slot_o] = StaticString(""),
        tabindex: StringSpan[tabindex_o] = StaticString(""),
        lang: StringSpan[lang_o] = StaticString(""),
        dir: StringSpan[dir_o] = StaticString(""),
        name: StringSpan[name_o] = StaticString(""),
        value: StringSpan[value_o] = StaticString(""),
        aria_label: StringSpan[aria_label_o] = StaticString(""),
        aria_hidden: StringSpan[aria_hidden_o] = StaticString(""),
        aria_current: StringSpan[aria_current_o] = StaticString(""),
        aria_controls: StringSpan[aria_controls_o] = StaticString(""),
        aria_expanded: StringSpan[aria_expanded_o] = StaticString(""),
        aria_describedby: StringSpan[aria_describedby_o] = StaticString(""),
        aria_labelledby: StringSpan[aria_labelledby_o] = StaticString(""),
        aria_live: StringSpan[aria_live_o] = StaticString(""),
        hidden: Bool = False,
        open_: Bool = False,
    ) -> OpenTag[
        Self.TagName,
        Tuple[
            _GlobalAttrs[
                id_o,
                cls_o,
                style_o,
                role_o,
                title_o,
                slot_o,
                tabindex_o,
                lang_o,
                dir_o,
                name_o,
                value_o,
                aria_label_o,
                aria_hidden_o,
                aria_current_o,
                aria_controls_o,
                aria_expanded_o,
                aria_describedby_o,
                aria_labelledby_o,
                aria_live_o,
            ],
            _AttrPack[*As],
        ],
    ] where (
        As.all_conforms_to[Movable]() and As.all_conforms_to[Deinitable]()
    ):
        comptime G = _GlobalAttrs[
            id_o,
            cls_o,
            style_o,
            role_o,
            title_o,
            slot_o,
            tabindex_o,
            lang_o,
            dir_o,
            name_o,
            value_o,
            aria_label_o,
            aria_hidden_o,
            aria_current_o,
            aria_controls_o,
            aria_expanded_o,
            aria_describedby_o,
            aria_labelledby_o,
            aria_live_o,
        ]
        var g = G(
            id,
            cls,
            style,
            role,
            title,
            slot,
            tabindex,
            lang,
            dir,
            name,
            value,
            aria_label,
            aria_hidden,
            aria_current,
            aria_controls,
            aria_expanded,
            aria_describedby,
            aria_labelledby,
            aria_live,
            hidden,
            open_,
        )
        return OpenTag[Self.TagName, Tuple[G, _AttrPack[*As]]](
            (g, _AttrPack[*As](Tuple[*As](*extra^)))
        )


struct VoidTag[TagName: StaticString](
    Copyable, HtmlNode, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Zero-size HTML5 void tag (`br`, `hr`, ...); intentionally omits `__getitem__`.
    """

    @staticmethod
    def audit_capture():
        pass

    def __init__(out self):
        comptime assert is_valid_html_tag(
            Self.TagName
        ), "Invalid HTML void tag name"
        comptime assert is_void_tag(
            Self.TagName
        ), "VoidTag requires an HTML5 void tag"

    def emit_node[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_byte(UInt8(ord("<")))
        sink.write_static[Self.TagName]()
        sink.write_byte(UInt8(ord(">")))

    def __call__[
        id_o: ImmOrigin = ImmStaticOrigin,
        cls_o: ImmOrigin = ImmStaticOrigin,
        style_o: ImmOrigin = ImmStaticOrigin,
        role_o: ImmOrigin = ImmStaticOrigin,
        title_o: ImmOrigin = ImmStaticOrigin,
        slot_o: ImmOrigin = ImmStaticOrigin,
        tabindex_o: ImmOrigin = ImmStaticOrigin,
        lang_o: ImmOrigin = ImmStaticOrigin,
        dir_o: ImmOrigin = ImmStaticOrigin,
        name_o: ImmOrigin = ImmStaticOrigin,
        value_o: ImmOrigin = ImmStaticOrigin,
        aria_label_o: ImmOrigin = ImmStaticOrigin,
        aria_hidden_o: ImmOrigin = ImmStaticOrigin,
        aria_current_o: ImmOrigin = ImmStaticOrigin,
        aria_controls_o: ImmOrigin = ImmStaticOrigin,
        aria_expanded_o: ImmOrigin = ImmStaticOrigin,
        aria_describedby_o: ImmOrigin = ImmStaticOrigin,
        aria_labelledby_o: ImmOrigin = ImmStaticOrigin,
        aria_live_o: ImmOrigin = ImmStaticOrigin,
        //,
        *As: AnyType,
    ](
        self,
        var *extra: *As,
        id: StringSpan[id_o] = StaticString(""),
        cls: StringSpan[cls_o] = StaticString(""),
        style: StringSpan[style_o] = StaticString(""),
        role: StringSpan[role_o] = StaticString(""),
        title: StringSpan[title_o] = StaticString(""),
        slot: StringSpan[slot_o] = StaticString(""),
        tabindex: StringSpan[tabindex_o] = StaticString(""),
        lang: StringSpan[lang_o] = StaticString(""),
        dir: StringSpan[dir_o] = StaticString(""),
        name: StringSpan[name_o] = StaticString(""),
        value: StringSpan[value_o] = StaticString(""),
        aria_label: StringSpan[aria_label_o] = StaticString(""),
        aria_hidden: StringSpan[aria_hidden_o] = StaticString(""),
        aria_current: StringSpan[aria_current_o] = StaticString(""),
        aria_controls: StringSpan[aria_controls_o] = StaticString(""),
        aria_expanded: StringSpan[aria_expanded_o] = StaticString(""),
        aria_describedby: StringSpan[aria_describedby_o] = StaticString(""),
        aria_labelledby: StringSpan[aria_labelledby_o] = StaticString(""),
        aria_live: StringSpan[aria_live_o] = StaticString(""),
        hidden: Bool = False,
        open_: Bool = False,
    ) -> VoidElement[
        Self.TagName,
        Tuple[
            _GlobalAttrs[
                id_o,
                cls_o,
                style_o,
                role_o,
                title_o,
                slot_o,
                tabindex_o,
                lang_o,
                dir_o,
                name_o,
                value_o,
                aria_label_o,
                aria_hidden_o,
                aria_current_o,
                aria_controls_o,
                aria_expanded_o,
                aria_describedby_o,
                aria_labelledby_o,
                aria_live_o,
            ],
            _AttrPack[*As],
        ],
    ] where (
        As.all_conforms_to[Movable]() and As.all_conforms_to[Deinitable]()
    ):
        comptime G = _GlobalAttrs[
            id_o,
            cls_o,
            style_o,
            role_o,
            title_o,
            slot_o,
            tabindex_o,
            lang_o,
            dir_o,
            name_o,
            value_o,
            aria_label_o,
            aria_hidden_o,
            aria_current_o,
            aria_controls_o,
            aria_expanded_o,
            aria_describedby_o,
            aria_labelledby_o,
            aria_live_o,
        ]
        var g = G(
            id,
            cls,
            style,
            role,
            title,
            slot,
            tabindex,
            lang,
            dir,
            name,
            value,
            aria_label,
            aria_hidden,
            aria_current,
            aria_controls,
            aria_expanded,
            aria_describedby,
            aria_labelledby,
            aria_live,
            hidden,
            open_,
        )
        return VoidElement[Self.TagName, Tuple[G, _AttrPack[*As]]](
            (g, _AttrPack[*As](Tuple[*As](*extra^)))
        )


# ---------------------------------------------------------------------------
# 4. Specialized Typed HTML5 Tags (URL sanitization, void safety, controlled textarea)
# ---------------------------------------------------------------------------


struct AnchorTag(Copyable, ImplicitlyCopyable, Movable, OpenableTag):
    """Typed `<a>` tag with URL-sanitized `href=` plus `target=`, `rel=`, `download=`.
    """

    def __init__(out self):
        pass

    def emit_open[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["<a>"]()

    def emit_close[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["</a>"]()

    def __getitem__[
        *Cs: AnyType,
    ](self, var *children: *Cs) -> BoundElem["a", Tuple[], *Cs] where (
        Cs.all_conforms_to[Movable]() and Cs.all_conforms_to[Deinitable]()
    ):
        return BoundElem["a", Tuple[], *Cs](Tuple[](), Tuple[*Cs](*children^))

    def __call__[
        href_o: ImmOrigin = ImmStaticOrigin,
        target_o: ImmOrigin = ImmStaticOrigin,
        rel_o: ImmOrigin = ImmStaticOrigin,
        download_o: ImmOrigin = ImmStaticOrigin,
        id_o: ImmOrigin = ImmStaticOrigin,
        cls_o: ImmOrigin = ImmStaticOrigin,
        style_o: ImmOrigin = ImmStaticOrigin,
        role_o: ImmOrigin = ImmStaticOrigin,
        title_o: ImmOrigin = ImmStaticOrigin,
        slot_o: ImmOrigin = ImmStaticOrigin,
        tabindex_o: ImmOrigin = ImmStaticOrigin,
        lang_o: ImmOrigin = ImmStaticOrigin,
        dir_o: ImmOrigin = ImmStaticOrigin,
        name_o: ImmOrigin = ImmStaticOrigin,
        value_o: ImmOrigin = ImmStaticOrigin,
        aria_label_o: ImmOrigin = ImmStaticOrigin,
        aria_hidden_o: ImmOrigin = ImmStaticOrigin,
        aria_current_o: ImmOrigin = ImmStaticOrigin,
        aria_controls_o: ImmOrigin = ImmStaticOrigin,
        aria_expanded_o: ImmOrigin = ImmStaticOrigin,
        aria_describedby_o: ImmOrigin = ImmStaticOrigin,
        aria_labelledby_o: ImmOrigin = ImmStaticOrigin,
        aria_live_o: ImmOrigin = ImmStaticOrigin,
        //,
        *As: AnyType,
    ](
        self,
        var *extra: *As,
        href: StringSpan[href_o] = StaticString(""),
        target: StringSpan[target_o] = StaticString(""),
        rel: StringSpan[rel_o] = StaticString(""),
        download: StringSpan[download_o] = StaticString(""),
        id: StringSpan[id_o] = StaticString(""),
        cls: StringSpan[cls_o] = StaticString(""),
        style: StringSpan[style_o] = StaticString(""),
        role: StringSpan[role_o] = StaticString(""),
        title: StringSpan[title_o] = StaticString(""),
        slot: StringSpan[slot_o] = StaticString(""),
        tabindex: StringSpan[tabindex_o] = StaticString(""),
        lang: StringSpan[lang_o] = StaticString(""),
        dir: StringSpan[dir_o] = StaticString(""),
        name: StringSpan[name_o] = StaticString(""),
        value: StringSpan[value_o] = StaticString(""),
        aria_label: StringSpan[aria_label_o] = StaticString(""),
        aria_hidden: StringSpan[aria_hidden_o] = StaticString(""),
        aria_current: StringSpan[aria_current_o] = StaticString(""),
        aria_controls: StringSpan[aria_controls_o] = StaticString(""),
        aria_expanded: StringSpan[aria_expanded_o] = StaticString(""),
        aria_describedby: StringSpan[aria_describedby_o] = StaticString(""),
        aria_labelledby: StringSpan[aria_labelledby_o] = StaticString(""),
        aria_live: StringSpan[aria_live_o] = StaticString(""),
        hidden: Bool = False,
    ) -> OpenTag[
        "a",
        Tuple[
            _GlobalAttrs[
                id_o,
                cls_o,
                style_o,
                role_o,
                title_o,
                slot_o,
                tabindex_o,
                lang_o,
                dir_o,
                name_o,
                value_o,
                aria_label_o,
                aria_hidden_o,
                aria_current_o,
                aria_controls_o,
                aria_expanded_o,
                aria_describedby_o,
                aria_labelledby_o,
                aria_live_o,
            ],
            _AnchorAttrs[href_o, target_o, rel_o, download_o],
            _AttrPack[*As],
        ],
    ] where (
        As.all_conforms_to[Movable]() and As.all_conforms_to[Deinitable]()
    ):
        comptime G = _GlobalAttrs[
            id_o,
            cls_o,
            style_o,
            role_o,
            title_o,
            slot_o,
            tabindex_o,
            lang_o,
            dir_o,
            name_o,
            value_o,
            aria_label_o,
            aria_hidden_o,
            aria_current_o,
            aria_controls_o,
            aria_expanded_o,
            aria_describedby_o,
            aria_labelledby_o,
            aria_live_o,
        ]
        comptime S = _AnchorAttrs[href_o, target_o, rel_o, download_o]
        var g = G(
            id,
            cls,
            style,
            role,
            title,
            slot,
            tabindex,
            lang,
            dir,
            name,
            value,
            aria_label,
            aria_hidden,
            aria_current,
            aria_controls,
            aria_expanded,
            aria_describedby,
            aria_labelledby,
            aria_live,
            hidden,
            False,
        )
        var sp = S(href, target, rel, download)
        return OpenTag["a", Tuple[G, S, _AttrPack[*As]]](
            (g, sp, _AttrPack[*As](Tuple[*As](*extra^)))
        )


struct FormTag(Copyable, ImplicitlyCopyable, Movable, OpenableTag):
    """Typed `<form>` tag with URL-sanitized `action=`, `method=`, `enctype=`, `novalidate=`.
    """

    def __init__(out self):
        pass

    def emit_open[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["<form>"]()

    def emit_close[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["</form>"]()

    def __getitem__[
        *Cs: AnyType,
    ](self, var *children: *Cs) -> BoundElem["form", Tuple[], *Cs] where (
        Cs.all_conforms_to[Movable]() and Cs.all_conforms_to[Deinitable]()
    ):
        return BoundElem["form", Tuple[], *Cs](
            Tuple[](), Tuple[*Cs](*children^)
        )

    def __call__[
        action_o: ImmOrigin = ImmStaticOrigin,
        method_o: ImmOrigin = ImmStaticOrigin,
        enctype_o: ImmOrigin = ImmStaticOrigin,
        id_o: ImmOrigin = ImmStaticOrigin,
        cls_o: ImmOrigin = ImmStaticOrigin,
        style_o: ImmOrigin = ImmStaticOrigin,
        role_o: ImmOrigin = ImmStaticOrigin,
        title_o: ImmOrigin = ImmStaticOrigin,
        slot_o: ImmOrigin = ImmStaticOrigin,
        tabindex_o: ImmOrigin = ImmStaticOrigin,
        lang_o: ImmOrigin = ImmStaticOrigin,
        dir_o: ImmOrigin = ImmStaticOrigin,
        name_o: ImmOrigin = ImmStaticOrigin,
        value_o: ImmOrigin = ImmStaticOrigin,
        aria_label_o: ImmOrigin = ImmStaticOrigin,
        aria_hidden_o: ImmOrigin = ImmStaticOrigin,
        aria_current_o: ImmOrigin = ImmStaticOrigin,
        aria_controls_o: ImmOrigin = ImmStaticOrigin,
        aria_expanded_o: ImmOrigin = ImmStaticOrigin,
        aria_describedby_o: ImmOrigin = ImmStaticOrigin,
        aria_labelledby_o: ImmOrigin = ImmStaticOrigin,
        aria_live_o: ImmOrigin = ImmStaticOrigin,
        //,
        *As: AnyType,
    ](
        self,
        var *extra: *As,
        action: StringSpan[action_o] = StaticString(""),
        method: StringSpan[method_o] = StaticString(""),
        enctype: StringSpan[enctype_o] = StaticString(""),
        novalidate: Bool = False,
        id: StringSpan[id_o] = StaticString(""),
        cls: StringSpan[cls_o] = StaticString(""),
        style: StringSpan[style_o] = StaticString(""),
        role: StringSpan[role_o] = StaticString(""),
        title: StringSpan[title_o] = StaticString(""),
        slot: StringSpan[slot_o] = StaticString(""),
        tabindex: StringSpan[tabindex_o] = StaticString(""),
        lang: StringSpan[lang_o] = StaticString(""),
        dir: StringSpan[dir_o] = StaticString(""),
        name: StringSpan[name_o] = StaticString(""),
        value: StringSpan[value_o] = StaticString(""),
        aria_label: StringSpan[aria_label_o] = StaticString(""),
        aria_hidden: StringSpan[aria_hidden_o] = StaticString(""),
        aria_current: StringSpan[aria_current_o] = StaticString(""),
        aria_controls: StringSpan[aria_controls_o] = StaticString(""),
        aria_expanded: StringSpan[aria_expanded_o] = StaticString(""),
        aria_describedby: StringSpan[aria_describedby_o] = StaticString(""),
        aria_labelledby: StringSpan[aria_labelledby_o] = StaticString(""),
        aria_live: StringSpan[aria_live_o] = StaticString(""),
        hidden: Bool = False,
    ) -> OpenTag[
        "form",
        Tuple[
            _GlobalAttrs[
                id_o,
                cls_o,
                style_o,
                role_o,
                title_o,
                slot_o,
                tabindex_o,
                lang_o,
                dir_o,
                name_o,
                value_o,
                aria_label_o,
                aria_hidden_o,
                aria_current_o,
                aria_controls_o,
                aria_expanded_o,
                aria_describedby_o,
                aria_labelledby_o,
                aria_live_o,
            ],
            _FormAttrs[action_o, method_o, enctype_o],
            _AttrPack[*As],
        ],
    ] where (
        As.all_conforms_to[Movable]() and As.all_conforms_to[Deinitable]()
    ):
        comptime G = _GlobalAttrs[
            id_o,
            cls_o,
            style_o,
            role_o,
            title_o,
            slot_o,
            tabindex_o,
            lang_o,
            dir_o,
            name_o,
            value_o,
            aria_label_o,
            aria_hidden_o,
            aria_current_o,
            aria_controls_o,
            aria_expanded_o,
            aria_describedby_o,
            aria_labelledby_o,
            aria_live_o,
        ]
        comptime S = _FormAttrs[action_o, method_o, enctype_o]
        var g = G(
            id,
            cls,
            style,
            role,
            title,
            slot,
            tabindex,
            lang,
            dir,
            name,
            value,
            aria_label,
            aria_hidden,
            aria_current,
            aria_controls,
            aria_expanded,
            aria_describedby,
            aria_labelledby,
            aria_live,
            hidden,
            False,
        )
        var sp = S(action, method, enctype, novalidate)
        return OpenTag["form", Tuple[G, S, _AttrPack[*As]]](
            (g, sp, _AttrPack[*As](Tuple[*As](*extra^)))
        )


struct ButtonTag(Copyable, ImplicitlyCopyable, Movable, OpenableTag):
    """Typed `<button>` tag with `type=`, `name=`, `value=`, `disabled=`, URL-sanitized `formaction=`.
    """

    def __init__(out self):
        pass

    def emit_open[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["<button>"]()

    def emit_close[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["</button>"]()

    def __getitem__[
        *Cs: AnyType,
    ](self, var *children: *Cs) -> BoundElem["button", Tuple[], *Cs] where (
        Cs.all_conforms_to[Movable]() and Cs.all_conforms_to[Deinitable]()
    ):
        return BoundElem["button", Tuple[], *Cs](
            Tuple[](), Tuple[*Cs](*children^)
        )

    def __call__[
        type_o: ImmOrigin = ImmStaticOrigin,
        formaction_o: ImmOrigin = ImmStaticOrigin,
        id_o: ImmOrigin = ImmStaticOrigin,
        cls_o: ImmOrigin = ImmStaticOrigin,
        style_o: ImmOrigin = ImmStaticOrigin,
        role_o: ImmOrigin = ImmStaticOrigin,
        title_o: ImmOrigin = ImmStaticOrigin,
        slot_o: ImmOrigin = ImmStaticOrigin,
        tabindex_o: ImmOrigin = ImmStaticOrigin,
        lang_o: ImmOrigin = ImmStaticOrigin,
        dir_o: ImmOrigin = ImmStaticOrigin,
        name_o: ImmOrigin = ImmStaticOrigin,
        value_o: ImmOrigin = ImmStaticOrigin,
        aria_label_o: ImmOrigin = ImmStaticOrigin,
        aria_hidden_o: ImmOrigin = ImmStaticOrigin,
        aria_current_o: ImmOrigin = ImmStaticOrigin,
        aria_controls_o: ImmOrigin = ImmStaticOrigin,
        aria_expanded_o: ImmOrigin = ImmStaticOrigin,
        aria_describedby_o: ImmOrigin = ImmStaticOrigin,
        aria_labelledby_o: ImmOrigin = ImmStaticOrigin,
        aria_live_o: ImmOrigin = ImmStaticOrigin,
        //,
        *As: AnyType,
    ](
        self,
        var *extra: *As,
        type: StringSpan[type_o] = StaticString(""),
        name: StringSpan[name_o] = StaticString(""),
        value: StringSpan[value_o] = StaticString(""),
        disabled: Bool = False,
        formaction: StringSpan[formaction_o] = StaticString(""),
        id: StringSpan[id_o] = StaticString(""),
        cls: StringSpan[cls_o] = StaticString(""),
        style: StringSpan[style_o] = StaticString(""),
        role: StringSpan[role_o] = StaticString(""),
        title: StringSpan[title_o] = StaticString(""),
        slot: StringSpan[slot_o] = StaticString(""),
        tabindex: StringSpan[tabindex_o] = StaticString(""),
        lang: StringSpan[lang_o] = StaticString(""),
        dir: StringSpan[dir_o] = StaticString(""),
        aria_label: StringSpan[aria_label_o] = StaticString(""),
        aria_hidden: StringSpan[aria_hidden_o] = StaticString(""),
        aria_current: StringSpan[aria_current_o] = StaticString(""),
        aria_controls: StringSpan[aria_controls_o] = StaticString(""),
        aria_expanded: StringSpan[aria_expanded_o] = StaticString(""),
        aria_describedby: StringSpan[aria_describedby_o] = StaticString(""),
        aria_labelledby: StringSpan[aria_labelledby_o] = StaticString(""),
        aria_live: StringSpan[aria_live_o] = StaticString(""),
        hidden: Bool = False,
    ) -> OpenTag[
        "button",
        Tuple[
            _GlobalAttrs[
                id_o,
                cls_o,
                style_o,
                role_o,
                title_o,
                slot_o,
                tabindex_o,
                lang_o,
                dir_o,
                name_o,
                value_o,
                aria_label_o,
                aria_hidden_o,
                aria_current_o,
                aria_controls_o,
                aria_expanded_o,
                aria_describedby_o,
                aria_labelledby_o,
                aria_live_o,
            ],
            _ButtonAttrs[type_o, formaction_o],
            _AttrPack[*As],
        ],
    ] where (
        As.all_conforms_to[Movable]() and As.all_conforms_to[Deinitable]()
    ):
        comptime G = _GlobalAttrs[
            id_o,
            cls_o,
            style_o,
            role_o,
            title_o,
            slot_o,
            tabindex_o,
            lang_o,
            dir_o,
            name_o,
            value_o,
            aria_label_o,
            aria_hidden_o,
            aria_current_o,
            aria_controls_o,
            aria_expanded_o,
            aria_describedby_o,
            aria_labelledby_o,
            aria_live_o,
        ]
        comptime S = _ButtonAttrs[type_o, formaction_o]
        var g = G(
            id,
            cls,
            style,
            role,
            title,
            slot,
            tabindex,
            lang,
            dir,
            name,
            value,
            aria_label,
            aria_hidden,
            aria_current,
            aria_controls,
            aria_expanded,
            aria_describedby,
            aria_labelledby,
            aria_live,
            hidden,
            False,
        )
        var sp = S(type, formaction, disabled)
        return OpenTag["button", Tuple[G, S, _AttrPack[*As]]](
            (g, sp, _AttrPack[*As](Tuple[*As](*extra^)))
        )


struct InputTag(Copyable, ImplicitlyCopyable, Movable):
    """Typed void `<input>` tag; intentionally omits `__getitem__` (children are a compile error).
    """

    def __init__(out self):
        pass

    def __call__[
        type_o: ImmOrigin = ImmStaticOrigin,
        placeholder_o: ImmOrigin = ImmStaticOrigin,
        autocomplete_o: ImmOrigin = ImmStaticOrigin,
        min_o: ImmOrigin = ImmStaticOrigin,
        max_o: ImmOrigin = ImmStaticOrigin,
        step_o: ImmOrigin = ImmStaticOrigin,
        id_o: ImmOrigin = ImmStaticOrigin,
        cls_o: ImmOrigin = ImmStaticOrigin,
        style_o: ImmOrigin = ImmStaticOrigin,
        role_o: ImmOrigin = ImmStaticOrigin,
        title_o: ImmOrigin = ImmStaticOrigin,
        slot_o: ImmOrigin = ImmStaticOrigin,
        tabindex_o: ImmOrigin = ImmStaticOrigin,
        lang_o: ImmOrigin = ImmStaticOrigin,
        dir_o: ImmOrigin = ImmStaticOrigin,
        name_o: ImmOrigin = ImmStaticOrigin,
        value_o: ImmOrigin = ImmStaticOrigin,
        aria_label_o: ImmOrigin = ImmStaticOrigin,
        aria_hidden_o: ImmOrigin = ImmStaticOrigin,
        aria_current_o: ImmOrigin = ImmStaticOrigin,
        aria_controls_o: ImmOrigin = ImmStaticOrigin,
        aria_expanded_o: ImmOrigin = ImmStaticOrigin,
        aria_describedby_o: ImmOrigin = ImmStaticOrigin,
        aria_labelledby_o: ImmOrigin = ImmStaticOrigin,
        aria_live_o: ImmOrigin = ImmStaticOrigin,
        //,
        *As: AnyType,
    ](
        self,
        var *extra: *As,
        type: StringSpan[type_o] = StaticString(""),
        name: StringSpan[name_o] = StaticString(""),
        value: StringSpan[value_o] = StaticString(""),
        placeholder: StringSpan[placeholder_o] = StaticString(""),
        autocomplete: StringSpan[autocomplete_o] = StaticString(""),
        min: StringSpan[min_o] = StaticString(""),
        max: StringSpan[max_o] = StaticString(""),
        step: StringSpan[step_o] = StaticString(""),
        required: Bool = False,
        disabled: Bool = False,
        checked: Bool = False,
        readonly: Bool = False,
        id: StringSpan[id_o] = StaticString(""),
        cls: StringSpan[cls_o] = StaticString(""),
        style: StringSpan[style_o] = StaticString(""),
        role: StringSpan[role_o] = StaticString(""),
        title: StringSpan[title_o] = StaticString(""),
        slot: StringSpan[slot_o] = StaticString(""),
        tabindex: StringSpan[tabindex_o] = StaticString(""),
        lang: StringSpan[lang_o] = StaticString(""),
        dir: StringSpan[dir_o] = StaticString(""),
        aria_label: StringSpan[aria_label_o] = StaticString(""),
        aria_hidden: StringSpan[aria_hidden_o] = StaticString(""),
        aria_current: StringSpan[aria_current_o] = StaticString(""),
        aria_controls: StringSpan[aria_controls_o] = StaticString(""),
        aria_expanded: StringSpan[aria_expanded_o] = StaticString(""),
        aria_describedby: StringSpan[aria_describedby_o] = StaticString(""),
        aria_labelledby: StringSpan[aria_labelledby_o] = StaticString(""),
        aria_live: StringSpan[aria_live_o] = StaticString(""),
        hidden: Bool = False,
    ) -> VoidElement[
        "input",
        Tuple[
            _GlobalAttrs[
                id_o,
                cls_o,
                style_o,
                role_o,
                title_o,
                slot_o,
                tabindex_o,
                lang_o,
                dir_o,
                name_o,
                value_o,
                aria_label_o,
                aria_hidden_o,
                aria_current_o,
                aria_controls_o,
                aria_expanded_o,
                aria_describedby_o,
                aria_labelledby_o,
                aria_live_o,
            ],
            _InputAttrs[
                type_o,
                placeholder_o,
                autocomplete_o,
                min_o,
                max_o,
                step_o,
            ],
            _AttrPack[*As],
        ],
    ] where (
        As.all_conforms_to[Movable]() and As.all_conforms_to[Deinitable]()
    ):
        comptime G = _GlobalAttrs[
            id_o,
            cls_o,
            style_o,
            role_o,
            title_o,
            slot_o,
            tabindex_o,
            lang_o,
            dir_o,
            name_o,
            value_o,
            aria_label_o,
            aria_hidden_o,
            aria_current_o,
            aria_controls_o,
            aria_expanded_o,
            aria_describedby_o,
            aria_labelledby_o,
            aria_live_o,
        ]
        comptime S = _InputAttrs[
            type_o,
            placeholder_o,
            autocomplete_o,
            min_o,
            max_o,
            step_o,
        ]
        var g = G(
            id,
            cls,
            style,
            role,
            title,
            slot,
            tabindex,
            lang,
            dir,
            name,
            value,
            aria_label,
            aria_hidden,
            aria_current,
            aria_controls,
            aria_expanded,
            aria_describedby,
            aria_labelledby,
            aria_live,
            hidden,
            False,
        )
        var sp = S(
            type,
            placeholder,
            autocomplete,
            min,
            max,
            step,
            required,
            disabled,
            checked,
            readonly,
        )
        return VoidElement["input", Tuple[G, S, _AttrPack[*As]]](
            (g, sp, _AttrPack[*As](Tuple[*As](*extra^)))
        )


struct TextAreaTag(Copyable, ImplicitlyCopyable, Movable):
    """Controlled `<textarea>` tag: requires a single `StringSpan` value and forbids children/`TrustedHtml`.
    """

    def __init__(out self):
        pass

    def __call__[
        val_o: ImmOrigin = ImmStaticOrigin,
        rows_o: ImmOrigin = ImmStaticOrigin,
        cols_o: ImmOrigin = ImmStaticOrigin,
        placeholder_o: ImmOrigin = ImmStaticOrigin,
        id_o: ImmOrigin = ImmStaticOrigin,
        cls_o: ImmOrigin = ImmStaticOrigin,
        style_o: ImmOrigin = ImmStaticOrigin,
        role_o: ImmOrigin = ImmStaticOrigin,
        title_o: ImmOrigin = ImmStaticOrigin,
        slot_o: ImmOrigin = ImmStaticOrigin,
        tabindex_o: ImmOrigin = ImmStaticOrigin,
        lang_o: ImmOrigin = ImmStaticOrigin,
        dir_o: ImmOrigin = ImmStaticOrigin,
        name_o: ImmOrigin = ImmStaticOrigin,
        aria_label_o: ImmOrigin = ImmStaticOrigin,
        aria_hidden_o: ImmOrigin = ImmStaticOrigin,
        aria_current_o: ImmOrigin = ImmStaticOrigin,
        aria_controls_o: ImmOrigin = ImmStaticOrigin,
        aria_expanded_o: ImmOrigin = ImmStaticOrigin,
        aria_describedby_o: ImmOrigin = ImmStaticOrigin,
        aria_labelledby_o: ImmOrigin = ImmStaticOrigin,
        aria_live_o: ImmOrigin = ImmStaticOrigin,
        //,
        *As: AnyType,
    ](
        self,
        value: StringSpan[val_o],
        var *extra: *As,
        id: StringSpan[id_o] = StaticString(""),
        cls: StringSpan[cls_o] = StaticString(""),
        style: StringSpan[style_o] = StaticString(""),
        role: StringSpan[role_o] = StaticString(""),
        title: StringSpan[title_o] = StaticString(""),
        slot: StringSpan[slot_o] = StaticString(""),
        tabindex: StringSpan[tabindex_o] = StaticString(""),
        lang: StringSpan[lang_o] = StaticString(""),
        dir: StringSpan[dir_o] = StaticString(""),
        name: StringSpan[name_o] = StaticString(""),
        rows: StringSpan[rows_o] = StaticString(""),
        cols: StringSpan[cols_o] = StaticString(""),
        placeholder: StringSpan[placeholder_o] = StaticString(""),
        aria_label: StringSpan[aria_label_o] = StaticString(""),
        aria_hidden: StringSpan[aria_hidden_o] = StaticString(""),
        aria_current: StringSpan[aria_current_o] = StaticString(""),
        aria_controls: StringSpan[aria_controls_o] = StaticString(""),
        aria_expanded: StringSpan[aria_expanded_o] = StaticString(""),
        aria_describedby: StringSpan[aria_describedby_o] = StaticString(""),
        aria_labelledby: StringSpan[aria_labelledby_o] = StaticString(""),
        aria_live: StringSpan[aria_live_o] = StaticString(""),
        required: Bool = False,
        disabled: Bool = False,
        readonly: Bool = False,
        hidden: Bool = False,
    ) -> TextAreaElement[
        Tuple[
            _GlobalAttrs[
                id_o,
                cls_o,
                style_o,
                role_o,
                title_o,
                slot_o,
                tabindex_o,
                lang_o,
                dir_o,
                name_o,
                ImmStaticOrigin,
                aria_label_o,
                aria_hidden_o,
                aria_current_o,
                aria_controls_o,
                aria_expanded_o,
                aria_describedby_o,
                aria_labelledby_o,
                aria_live_o,
            ],
            _TextAreaAttrs[rows_o, cols_o, placeholder_o],
            _AttrPack[*As],
        ],
        val_o,
    ] where (
        As.all_conforms_to[Movable]() and As.all_conforms_to[Deinitable]()
    ):
        comptime G = _GlobalAttrs[
            id_o,
            cls_o,
            style_o,
            role_o,
            title_o,
            slot_o,
            tabindex_o,
            lang_o,
            dir_o,
            name_o,
            ImmStaticOrigin,
            aria_label_o,
            aria_hidden_o,
            aria_current_o,
            aria_controls_o,
            aria_expanded_o,
            aria_describedby_o,
            aria_labelledby_o,
            aria_live_o,
        ]
        comptime S = _TextAreaAttrs[rows_o, cols_o, placeholder_o]
        var g = G(
            id,
            cls,
            style,
            role,
            title,
            slot,
            tabindex,
            lang,
            dir,
            name,
            StaticString(""),
            aria_label,
            aria_hidden,
            aria_current,
            aria_controls,
            aria_expanded,
            aria_describedby,
            aria_labelledby,
            aria_live,
            hidden,
            False,
        )
        var sp = S(rows, cols, placeholder, required, disabled, readonly)
        return TextAreaElement[Tuple[G, S, _AttrPack[*As]], val_o](
            (g, sp, _AttrPack[*As](Tuple[*As](*extra^))), value
        )


struct LabelTag(Copyable, ImplicitlyCopyable, Movable, OpenableTag):
    """Typed `<label>` tag with `for_=`."""

    def __init__(out self):
        pass

    def emit_open[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["<label>"]()

    def emit_close[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["</label>"]()

    def __getitem__[
        *Cs: AnyType,
    ](self, var *children: *Cs) -> BoundElem["label", Tuple[], *Cs] where (
        Cs.all_conforms_to[Movable]() and Cs.all_conforms_to[Deinitable]()
    ):
        return BoundElem["label", Tuple[], *Cs](
            Tuple[](), Tuple[*Cs](*children^)
        )

    def __call__[
        for_o: ImmOrigin = ImmStaticOrigin,
        id_o: ImmOrigin = ImmStaticOrigin,
        cls_o: ImmOrigin = ImmStaticOrigin,
        style_o: ImmOrigin = ImmStaticOrigin,
        role_o: ImmOrigin = ImmStaticOrigin,
        title_o: ImmOrigin = ImmStaticOrigin,
        slot_o: ImmOrigin = ImmStaticOrigin,
        tabindex_o: ImmOrigin = ImmStaticOrigin,
        lang_o: ImmOrigin = ImmStaticOrigin,
        dir_o: ImmOrigin = ImmStaticOrigin,
        name_o: ImmOrigin = ImmStaticOrigin,
        value_o: ImmOrigin = ImmStaticOrigin,
        aria_label_o: ImmOrigin = ImmStaticOrigin,
        aria_hidden_o: ImmOrigin = ImmStaticOrigin,
        aria_current_o: ImmOrigin = ImmStaticOrigin,
        aria_controls_o: ImmOrigin = ImmStaticOrigin,
        aria_expanded_o: ImmOrigin = ImmStaticOrigin,
        aria_describedby_o: ImmOrigin = ImmStaticOrigin,
        aria_labelledby_o: ImmOrigin = ImmStaticOrigin,
        aria_live_o: ImmOrigin = ImmStaticOrigin,
        //,
        *As: AnyType,
    ](
        self,
        var *extra: *As,
        for_: StringSpan[for_o] = StaticString(""),
        id: StringSpan[id_o] = StaticString(""),
        cls: StringSpan[cls_o] = StaticString(""),
        style: StringSpan[style_o] = StaticString(""),
        role: StringSpan[role_o] = StaticString(""),
        title: StringSpan[title_o] = StaticString(""),
        slot: StringSpan[slot_o] = StaticString(""),
        tabindex: StringSpan[tabindex_o] = StaticString(""),
        lang: StringSpan[lang_o] = StaticString(""),
        dir: StringSpan[dir_o] = StaticString(""),
        name: StringSpan[name_o] = StaticString(""),
        value: StringSpan[value_o] = StaticString(""),
        aria_label: StringSpan[aria_label_o] = StaticString(""),
        aria_hidden: StringSpan[aria_hidden_o] = StaticString(""),
        aria_current: StringSpan[aria_current_o] = StaticString(""),
        aria_controls: StringSpan[aria_controls_o] = StaticString(""),
        aria_expanded: StringSpan[aria_expanded_o] = StaticString(""),
        aria_describedby: StringSpan[aria_describedby_o] = StaticString(""),
        aria_labelledby: StringSpan[aria_labelledby_o] = StaticString(""),
        aria_live: StringSpan[aria_live_o] = StaticString(""),
        hidden: Bool = False,
    ) -> OpenTag[
        "label",
        Tuple[
            _GlobalAttrs[
                id_o,
                cls_o,
                style_o,
                role_o,
                title_o,
                slot_o,
                tabindex_o,
                lang_o,
                dir_o,
                name_o,
                value_o,
                aria_label_o,
                aria_hidden_o,
                aria_current_o,
                aria_controls_o,
                aria_expanded_o,
                aria_describedby_o,
                aria_labelledby_o,
                aria_live_o,
            ],
            _LabelAttrs[for_o],
            _AttrPack[*As],
        ],
    ] where (
        As.all_conforms_to[Movable]() and As.all_conforms_to[Deinitable]()
    ):
        comptime G = _GlobalAttrs[
            id_o,
            cls_o,
            style_o,
            role_o,
            title_o,
            slot_o,
            tabindex_o,
            lang_o,
            dir_o,
            name_o,
            value_o,
            aria_label_o,
            aria_hidden_o,
            aria_current_o,
            aria_controls_o,
            aria_expanded_o,
            aria_describedby_o,
            aria_labelledby_o,
            aria_live_o,
        ]
        comptime S = _LabelAttrs[for_o]
        var g = G(
            id,
            cls,
            style,
            role,
            title,
            slot,
            tabindex,
            lang,
            dir,
            name,
            value,
            aria_label,
            aria_hidden,
            aria_current,
            aria_controls,
            aria_expanded,
            aria_describedby,
            aria_labelledby,
            aria_live,
            hidden,
            False,
        )
        var sp = S(for_)
        return OpenTag["label", Tuple[G, S, _AttrPack[*As]]](
            (g, sp, _AttrPack[*As](Tuple[*As](*extra^)))
        )


struct SelectTag(Copyable, ImplicitlyCopyable, Movable, OpenableTag):
    """Typed `<select>` tag with `name=`, `disabled=`, `required=`, `multiple=`.
    """

    def __init__(out self):
        pass

    def emit_open[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["<select>"]()

    def emit_close[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["</select>"]()

    def __getitem__[
        *Cs: AnyType,
    ](self, var *children: *Cs) -> BoundElem["select", Tuple[], *Cs] where (
        Cs.all_conforms_to[Movable]() and Cs.all_conforms_to[Deinitable]()
    ):
        return BoundElem["select", Tuple[], *Cs](
            Tuple[](), Tuple[*Cs](*children^)
        )

    def __call__[
        id_o: ImmOrigin = ImmStaticOrigin,
        cls_o: ImmOrigin = ImmStaticOrigin,
        style_o: ImmOrigin = ImmStaticOrigin,
        role_o: ImmOrigin = ImmStaticOrigin,
        title_o: ImmOrigin = ImmStaticOrigin,
        slot_o: ImmOrigin = ImmStaticOrigin,
        tabindex_o: ImmOrigin = ImmStaticOrigin,
        lang_o: ImmOrigin = ImmStaticOrigin,
        dir_o: ImmOrigin = ImmStaticOrigin,
        name_o: ImmOrigin = ImmStaticOrigin,
        value_o: ImmOrigin = ImmStaticOrigin,
        aria_label_o: ImmOrigin = ImmStaticOrigin,
        aria_hidden_o: ImmOrigin = ImmStaticOrigin,
        aria_current_o: ImmOrigin = ImmStaticOrigin,
        aria_controls_o: ImmOrigin = ImmStaticOrigin,
        aria_expanded_o: ImmOrigin = ImmStaticOrigin,
        aria_describedby_o: ImmOrigin = ImmStaticOrigin,
        aria_labelledby_o: ImmOrigin = ImmStaticOrigin,
        aria_live_o: ImmOrigin = ImmStaticOrigin,
        //,
        *As: AnyType,
    ](
        self,
        var *extra: *As,
        name: StringSpan[name_o] = StaticString(""),
        disabled: Bool = False,
        required: Bool = False,
        multiple: Bool = False,
        id: StringSpan[id_o] = StaticString(""),
        cls: StringSpan[cls_o] = StaticString(""),
        style: StringSpan[style_o] = StaticString(""),
        role: StringSpan[role_o] = StaticString(""),
        title: StringSpan[title_o] = StaticString(""),
        slot: StringSpan[slot_o] = StaticString(""),
        tabindex: StringSpan[tabindex_o] = StaticString(""),
        lang: StringSpan[lang_o] = StaticString(""),
        dir: StringSpan[dir_o] = StaticString(""),
        value: StringSpan[value_o] = StaticString(""),
        aria_label: StringSpan[aria_label_o] = StaticString(""),
        aria_hidden: StringSpan[aria_hidden_o] = StaticString(""),
        aria_current: StringSpan[aria_current_o] = StaticString(""),
        aria_controls: StringSpan[aria_controls_o] = StaticString(""),
        aria_expanded: StringSpan[aria_expanded_o] = StaticString(""),
        aria_describedby: StringSpan[aria_describedby_o] = StaticString(""),
        aria_labelledby: StringSpan[aria_labelledby_o] = StaticString(""),
        aria_live: StringSpan[aria_live_o] = StaticString(""),
        hidden: Bool = False,
    ) -> OpenTag[
        "select",
        Tuple[
            _GlobalAttrs[
                id_o,
                cls_o,
                style_o,
                role_o,
                title_o,
                slot_o,
                tabindex_o,
                lang_o,
                dir_o,
                name_o,
                value_o,
                aria_label_o,
                aria_hidden_o,
                aria_current_o,
                aria_controls_o,
                aria_expanded_o,
                aria_describedby_o,
                aria_labelledby_o,
                aria_live_o,
            ],
            _SelectAttrs,
            _AttrPack[*As],
        ],
    ] where (
        As.all_conforms_to[Movable]() and As.all_conforms_to[Deinitable]()
    ):
        comptime G = _GlobalAttrs[
            id_o,
            cls_o,
            style_o,
            role_o,
            title_o,
            slot_o,
            tabindex_o,
            lang_o,
            dir_o,
            name_o,
            value_o,
            aria_label_o,
            aria_hidden_o,
            aria_current_o,
            aria_controls_o,
            aria_expanded_o,
            aria_describedby_o,
            aria_labelledby_o,
            aria_live_o,
        ]
        var g = G(
            id,
            cls,
            style,
            role,
            title,
            slot,
            tabindex,
            lang,
            dir,
            name,
            value,
            aria_label,
            aria_hidden,
            aria_current,
            aria_controls,
            aria_expanded,
            aria_describedby,
            aria_labelledby,
            aria_live,
            hidden,
            False,
        )
        var sp = _SelectAttrs(disabled, required, multiple)
        return OpenTag["select", Tuple[G, _SelectAttrs, _AttrPack[*As]]](
            (g, sp, _AttrPack[*As](Tuple[*As](*extra^)))
        )


struct OptionTag(Copyable, ImplicitlyCopyable, Movable, OpenableTag):
    """Typed `<option>` tag with `value=`, `selected=`, `disabled=`."""

    def __init__(out self):
        pass

    def emit_open[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["<option>"]()

    def emit_close[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["</option>"]()

    def __getitem__[
        *Cs: AnyType,
    ](self, var *children: *Cs) -> BoundElem["option", Tuple[], *Cs] where (
        Cs.all_conforms_to[Movable]() and Cs.all_conforms_to[Deinitable]()
    ):
        return BoundElem["option", Tuple[], *Cs](
            Tuple[](), Tuple[*Cs](*children^)
        )

    def __call__[
        id_o: ImmOrigin = ImmStaticOrigin,
        cls_o: ImmOrigin = ImmStaticOrigin,
        style_o: ImmOrigin = ImmStaticOrigin,
        role_o: ImmOrigin = ImmStaticOrigin,
        title_o: ImmOrigin = ImmStaticOrigin,
        slot_o: ImmOrigin = ImmStaticOrigin,
        tabindex_o: ImmOrigin = ImmStaticOrigin,
        lang_o: ImmOrigin = ImmStaticOrigin,
        dir_o: ImmOrigin = ImmStaticOrigin,
        name_o: ImmOrigin = ImmStaticOrigin,
        value_o: ImmOrigin = ImmStaticOrigin,
        aria_label_o: ImmOrigin = ImmStaticOrigin,
        aria_hidden_o: ImmOrigin = ImmStaticOrigin,
        aria_current_o: ImmOrigin = ImmStaticOrigin,
        aria_controls_o: ImmOrigin = ImmStaticOrigin,
        aria_expanded_o: ImmOrigin = ImmStaticOrigin,
        aria_describedby_o: ImmOrigin = ImmStaticOrigin,
        aria_labelledby_o: ImmOrigin = ImmStaticOrigin,
        aria_live_o: ImmOrigin = ImmStaticOrigin,
        //,
        *As: AnyType,
    ](
        self,
        var *extra: *As,
        value: StringSpan[value_o] = StaticString(""),
        selected: Bool = False,
        disabled: Bool = False,
        id: StringSpan[id_o] = StaticString(""),
        cls: StringSpan[cls_o] = StaticString(""),
        style: StringSpan[style_o] = StaticString(""),
        role: StringSpan[role_o] = StaticString(""),
        title: StringSpan[title_o] = StaticString(""),
        slot: StringSpan[slot_o] = StaticString(""),
        tabindex: StringSpan[tabindex_o] = StaticString(""),
        lang: StringSpan[lang_o] = StaticString(""),
        dir: StringSpan[dir_o] = StaticString(""),
        name: StringSpan[name_o] = StaticString(""),
        aria_label: StringSpan[aria_label_o] = StaticString(""),
        aria_hidden: StringSpan[aria_hidden_o] = StaticString(""),
        aria_current: StringSpan[aria_current_o] = StaticString(""),
        aria_controls: StringSpan[aria_controls_o] = StaticString(""),
        aria_expanded: StringSpan[aria_expanded_o] = StaticString(""),
        aria_describedby: StringSpan[aria_describedby_o] = StaticString(""),
        aria_labelledby: StringSpan[aria_labelledby_o] = StaticString(""),
        aria_live: StringSpan[aria_live_o] = StaticString(""),
        hidden: Bool = False,
    ) -> OpenTag[
        "option",
        Tuple[
            _GlobalAttrs[
                id_o,
                cls_o,
                style_o,
                role_o,
                title_o,
                slot_o,
                tabindex_o,
                lang_o,
                dir_o,
                name_o,
                value_o,
                aria_label_o,
                aria_hidden_o,
                aria_current_o,
                aria_controls_o,
                aria_expanded_o,
                aria_describedby_o,
                aria_labelledby_o,
                aria_live_o,
            ],
            _OptionAttrs,
            _AttrPack[*As],
        ],
    ] where (
        As.all_conforms_to[Movable]() and As.all_conforms_to[Deinitable]()
    ):
        comptime G = _GlobalAttrs[
            id_o,
            cls_o,
            style_o,
            role_o,
            title_o,
            slot_o,
            tabindex_o,
            lang_o,
            dir_o,
            name_o,
            value_o,
            aria_label_o,
            aria_hidden_o,
            aria_current_o,
            aria_controls_o,
            aria_expanded_o,
            aria_describedby_o,
            aria_labelledby_o,
            aria_live_o,
        ]
        var g = G(
            id,
            cls,
            style,
            role,
            title,
            slot,
            tabindex,
            lang,
            dir,
            name,
            value,
            aria_label,
            aria_hidden,
            aria_current,
            aria_controls,
            aria_expanded,
            aria_describedby,
            aria_labelledby,
            aria_live,
            hidden,
            False,
        )
        var sp = _OptionAttrs(selected, disabled)
        return OpenTag["option", Tuple[G, _OptionAttrs, _AttrPack[*As]]](
            (g, sp, _AttrPack[*As](Tuple[*As](*extra^)))
        )


struct LinkTag(Copyable, ImplicitlyCopyable, Movable):
    """Typed void `<link>` tag with URL-sanitized `href=`; omits `__getitem__`.
    """

    def __init__(out self):
        pass

    def __call__[
        rel_o: ImmOrigin = ImmStaticOrigin,
        href_o: ImmOrigin = ImmStaticOrigin,
        as_o: ImmOrigin = ImmStaticOrigin,
        type_o: ImmOrigin = ImmStaticOrigin,
        crossorigin_o: ImmOrigin = ImmStaticOrigin,
        id_o: ImmOrigin = ImmStaticOrigin,
        cls_o: ImmOrigin = ImmStaticOrigin,
        style_o: ImmOrigin = ImmStaticOrigin,
        role_o: ImmOrigin = ImmStaticOrigin,
        title_o: ImmOrigin = ImmStaticOrigin,
        slot_o: ImmOrigin = ImmStaticOrigin,
        tabindex_o: ImmOrigin = ImmStaticOrigin,
        lang_o: ImmOrigin = ImmStaticOrigin,
        dir_o: ImmOrigin = ImmStaticOrigin,
        name_o: ImmOrigin = ImmStaticOrigin,
        value_o: ImmOrigin = ImmStaticOrigin,
        aria_label_o: ImmOrigin = ImmStaticOrigin,
        aria_hidden_o: ImmOrigin = ImmStaticOrigin,
        aria_current_o: ImmOrigin = ImmStaticOrigin,
        aria_controls_o: ImmOrigin = ImmStaticOrigin,
        aria_expanded_o: ImmOrigin = ImmStaticOrigin,
        aria_describedby_o: ImmOrigin = ImmStaticOrigin,
        aria_labelledby_o: ImmOrigin = ImmStaticOrigin,
        aria_live_o: ImmOrigin = ImmStaticOrigin,
        //,
        *As: AnyType,
    ](
        self,
        var *extra: *As,
        rel: StringSpan[rel_o] = StaticString(""),
        href: StringSpan[href_o] = StaticString(""),
        as_: StringSpan[as_o] = StaticString(""),
        type: StringSpan[type_o] = StaticString(""),
        crossorigin: StringSpan[crossorigin_o] = StaticString(""),
        id: StringSpan[id_o] = StaticString(""),
        cls: StringSpan[cls_o] = StaticString(""),
        style: StringSpan[style_o] = StaticString(""),
        role: StringSpan[role_o] = StaticString(""),
        title: StringSpan[title_o] = StaticString(""),
        slot: StringSpan[slot_o] = StaticString(""),
        tabindex: StringSpan[tabindex_o] = StaticString(""),
        lang: StringSpan[lang_o] = StaticString(""),
        dir: StringSpan[dir_o] = StaticString(""),
        name: StringSpan[name_o] = StaticString(""),
        value: StringSpan[value_o] = StaticString(""),
        aria_label: StringSpan[aria_label_o] = StaticString(""),
        aria_hidden: StringSpan[aria_hidden_o] = StaticString(""),
        aria_current: StringSpan[aria_current_o] = StaticString(""),
        aria_controls: StringSpan[aria_controls_o] = StaticString(""),
        aria_expanded: StringSpan[aria_expanded_o] = StaticString(""),
        aria_describedby: StringSpan[aria_describedby_o] = StaticString(""),
        aria_labelledby: StringSpan[aria_labelledby_o] = StaticString(""),
        aria_live: StringSpan[aria_live_o] = StaticString(""),
        hidden: Bool = False,
    ) -> VoidElement[
        "link",
        Tuple[
            _GlobalAttrs[
                id_o,
                cls_o,
                style_o,
                role_o,
                title_o,
                slot_o,
                tabindex_o,
                lang_o,
                dir_o,
                name_o,
                value_o,
                aria_label_o,
                aria_hidden_o,
                aria_current_o,
                aria_controls_o,
                aria_expanded_o,
                aria_describedby_o,
                aria_labelledby_o,
                aria_live_o,
            ],
            _LinkAttrs[rel_o, href_o, as_o, type_o, crossorigin_o],
            _AttrPack[*As],
        ],
    ] where (
        As.all_conforms_to[Movable]() and As.all_conforms_to[Deinitable]()
    ):
        comptime G = _GlobalAttrs[
            id_o,
            cls_o,
            style_o,
            role_o,
            title_o,
            slot_o,
            tabindex_o,
            lang_o,
            dir_o,
            name_o,
            value_o,
            aria_label_o,
            aria_hidden_o,
            aria_current_o,
            aria_controls_o,
            aria_expanded_o,
            aria_describedby_o,
            aria_labelledby_o,
            aria_live_o,
        ]
        comptime S = _LinkAttrs[rel_o, href_o, as_o, type_o, crossorigin_o]
        var g = G(
            id,
            cls,
            style,
            role,
            title,
            slot,
            tabindex,
            lang,
            dir,
            name,
            value,
            aria_label,
            aria_hidden,
            aria_current,
            aria_controls,
            aria_expanded,
            aria_describedby,
            aria_labelledby,
            aria_live,
            hidden,
            False,
        )
        var sp = S(rel, href, as_, type, crossorigin)
        return VoidElement["link", Tuple[G, S, _AttrPack[*As]]](
            (g, sp, _AttrPack[*As](Tuple[*As](*extra^)))
        )


struct MetaTag(Copyable, ImplicitlyCopyable, Movable):
    """Typed void `<meta>` tag (`charset=`, `name=`, `content=`, `property=`); omits `__getitem__`.
    """

    def __init__(out self):
        pass

    def __call__[
        charset_o: ImmOrigin = ImmStaticOrigin,
        content_o: ImmOrigin = ImmStaticOrigin,
        property_o: ImmOrigin = ImmStaticOrigin,
        id_o: ImmOrigin = ImmStaticOrigin,
        cls_o: ImmOrigin = ImmStaticOrigin,
        style_o: ImmOrigin = ImmStaticOrigin,
        role_o: ImmOrigin = ImmStaticOrigin,
        title_o: ImmOrigin = ImmStaticOrigin,
        slot_o: ImmOrigin = ImmStaticOrigin,
        tabindex_o: ImmOrigin = ImmStaticOrigin,
        lang_o: ImmOrigin = ImmStaticOrigin,
        dir_o: ImmOrigin = ImmStaticOrigin,
        name_o: ImmOrigin = ImmStaticOrigin,
        value_o: ImmOrigin = ImmStaticOrigin,
        aria_label_o: ImmOrigin = ImmStaticOrigin,
        aria_hidden_o: ImmOrigin = ImmStaticOrigin,
        aria_current_o: ImmOrigin = ImmStaticOrigin,
        aria_controls_o: ImmOrigin = ImmStaticOrigin,
        aria_expanded_o: ImmOrigin = ImmStaticOrigin,
        aria_describedby_o: ImmOrigin = ImmStaticOrigin,
        aria_labelledby_o: ImmOrigin = ImmStaticOrigin,
        aria_live_o: ImmOrigin = ImmStaticOrigin,
        //,
        *As: AnyType,
    ](
        self,
        var *extra: *As,
        charset: StringSpan[charset_o] = StaticString(""),
        name: StringSpan[name_o] = StaticString(""),
        content: StringSpan[content_o] = StaticString(""),
        property: StringSpan[property_o] = StaticString(""),
        id: StringSpan[id_o] = StaticString(""),
        cls: StringSpan[cls_o] = StaticString(""),
        style: StringSpan[style_o] = StaticString(""),
        role: StringSpan[role_o] = StaticString(""),
        title: StringSpan[title_o] = StaticString(""),
        slot: StringSpan[slot_o] = StaticString(""),
        tabindex: StringSpan[tabindex_o] = StaticString(""),
        lang: StringSpan[lang_o] = StaticString(""),
        dir: StringSpan[dir_o] = StaticString(""),
        value: StringSpan[value_o] = StaticString(""),
        aria_label: StringSpan[aria_label_o] = StaticString(""),
        aria_hidden: StringSpan[aria_hidden_o] = StaticString(""),
        aria_current: StringSpan[aria_current_o] = StaticString(""),
        aria_controls: StringSpan[aria_controls_o] = StaticString(""),
        aria_expanded: StringSpan[aria_expanded_o] = StaticString(""),
        aria_describedby: StringSpan[aria_describedby_o] = StaticString(""),
        aria_labelledby: StringSpan[aria_labelledby_o] = StaticString(""),
        aria_live: StringSpan[aria_live_o] = StaticString(""),
        hidden: Bool = False,
    ) -> VoidElement[
        "meta",
        Tuple[
            _GlobalAttrs[
                id_o,
                cls_o,
                style_o,
                role_o,
                title_o,
                slot_o,
                tabindex_o,
                lang_o,
                dir_o,
                name_o,
                value_o,
                aria_label_o,
                aria_hidden_o,
                aria_current_o,
                aria_controls_o,
                aria_expanded_o,
                aria_describedby_o,
                aria_labelledby_o,
                aria_live_o,
            ],
            _MetaAttrs[charset_o, content_o, property_o],
            _AttrPack[*As],
        ],
    ] where (
        As.all_conforms_to[Movable]() and As.all_conforms_to[Deinitable]()
    ):
        comptime G = _GlobalAttrs[
            id_o,
            cls_o,
            style_o,
            role_o,
            title_o,
            slot_o,
            tabindex_o,
            lang_o,
            dir_o,
            name_o,
            value_o,
            aria_label_o,
            aria_hidden_o,
            aria_current_o,
            aria_controls_o,
            aria_expanded_o,
            aria_describedby_o,
            aria_labelledby_o,
            aria_live_o,
        ]
        comptime S = _MetaAttrs[charset_o, content_o, property_o]
        var g = G(
            id,
            cls,
            style,
            role,
            title,
            slot,
            tabindex,
            lang,
            dir,
            name,
            value,
            aria_label,
            aria_hidden,
            aria_current,
            aria_controls,
            aria_expanded,
            aria_describedby,
            aria_labelledby,
            aria_live,
            hidden,
            False,
        )
        var sp = S(charset, content, property)
        return VoidElement["meta", Tuple[G, S, _AttrPack[*As]]](
            (g, sp, _AttrPack[*As](Tuple[*As](*extra^)))
        )


struct ImgTag(Copyable, ImplicitlyCopyable, Movable):
    """Typed void `<img>` tag with URL-sanitized `src=`, `alt=`, `width=`, `height=`, `loading=`; omits `__getitem__`.
    """

    def __init__(out self):
        pass

    def __call__[
        src_o: ImmOrigin = ImmStaticOrigin,
        alt_o: ImmOrigin = ImmStaticOrigin,
        width_o: ImmOrigin = ImmStaticOrigin,
        height_o: ImmOrigin = ImmStaticOrigin,
        loading_o: ImmOrigin = ImmStaticOrigin,
        id_o: ImmOrigin = ImmStaticOrigin,
        cls_o: ImmOrigin = ImmStaticOrigin,
        style_o: ImmOrigin = ImmStaticOrigin,
        role_o: ImmOrigin = ImmStaticOrigin,
        title_o: ImmOrigin = ImmStaticOrigin,
        slot_o: ImmOrigin = ImmStaticOrigin,
        tabindex_o: ImmOrigin = ImmStaticOrigin,
        lang_o: ImmOrigin = ImmStaticOrigin,
        dir_o: ImmOrigin = ImmStaticOrigin,
        name_o: ImmOrigin = ImmStaticOrigin,
        value_o: ImmOrigin = ImmStaticOrigin,
        aria_label_o: ImmOrigin = ImmStaticOrigin,
        aria_hidden_o: ImmOrigin = ImmStaticOrigin,
        aria_current_o: ImmOrigin = ImmStaticOrigin,
        aria_controls_o: ImmOrigin = ImmStaticOrigin,
        aria_expanded_o: ImmOrigin = ImmStaticOrigin,
        aria_describedby_o: ImmOrigin = ImmStaticOrigin,
        aria_labelledby_o: ImmOrigin = ImmStaticOrigin,
        aria_live_o: ImmOrigin = ImmStaticOrigin,
        //,
        *As: AnyType,
    ](
        self,
        var *extra: *As,
        src: StringSpan[src_o] = StaticString(""),
        alt: StringSpan[alt_o] = StaticString(""),
        width: StringSpan[width_o] = StaticString(""),
        height: StringSpan[height_o] = StaticString(""),
        loading: StringSpan[loading_o] = StaticString(""),
        id: StringSpan[id_o] = StaticString(""),
        cls: StringSpan[cls_o] = StaticString(""),
        style: StringSpan[style_o] = StaticString(""),
        role: StringSpan[role_o] = StaticString(""),
        title: StringSpan[title_o] = StaticString(""),
        slot: StringSpan[slot_o] = StaticString(""),
        tabindex: StringSpan[tabindex_o] = StaticString(""),
        lang: StringSpan[lang_o] = StaticString(""),
        dir: StringSpan[dir_o] = StaticString(""),
        name: StringSpan[name_o] = StaticString(""),
        value: StringSpan[value_o] = StaticString(""),
        aria_label: StringSpan[aria_label_o] = StaticString(""),
        aria_hidden: StringSpan[aria_hidden_o] = StaticString(""),
        aria_current: StringSpan[aria_current_o] = StaticString(""),
        aria_controls: StringSpan[aria_controls_o] = StaticString(""),
        aria_expanded: StringSpan[aria_expanded_o] = StaticString(""),
        aria_describedby: StringSpan[aria_describedby_o] = StaticString(""),
        aria_labelledby: StringSpan[aria_labelledby_o] = StaticString(""),
        aria_live: StringSpan[aria_live_o] = StaticString(""),
        hidden: Bool = False,
    ) -> VoidElement[
        "img",
        Tuple[
            _GlobalAttrs[
                id_o,
                cls_o,
                style_o,
                role_o,
                title_o,
                slot_o,
                tabindex_o,
                lang_o,
                dir_o,
                name_o,
                value_o,
                aria_label_o,
                aria_hidden_o,
                aria_current_o,
                aria_controls_o,
                aria_expanded_o,
                aria_describedby_o,
                aria_labelledby_o,
                aria_live_o,
            ],
            _ImgAttrs[src_o, alt_o, width_o, height_o, loading_o],
            _AttrPack[*As],
        ],
    ] where (
        As.all_conforms_to[Movable]() and As.all_conforms_to[Deinitable]()
    ):
        comptime G = _GlobalAttrs[
            id_o,
            cls_o,
            style_o,
            role_o,
            title_o,
            slot_o,
            tabindex_o,
            lang_o,
            dir_o,
            name_o,
            value_o,
            aria_label_o,
            aria_hidden_o,
            aria_current_o,
            aria_controls_o,
            aria_expanded_o,
            aria_describedby_o,
            aria_labelledby_o,
            aria_live_o,
        ]
        comptime S = _ImgAttrs[src_o, alt_o, width_o, height_o, loading_o]
        var g = G(
            id,
            cls,
            style,
            role,
            title,
            slot,
            tabindex,
            lang,
            dir,
            name,
            value,
            aria_label,
            aria_hidden,
            aria_current,
            aria_controls,
            aria_expanded,
            aria_describedby,
            aria_labelledby,
            aria_live,
            hidden,
            False,
        )
        var sp = S(src, alt, width, height, loading)
        return VoidElement["img", Tuple[G, S, _AttrPack[*As]]](
            (g, sp, _AttrPack[*As](Tuple[*As](*extra^)))
        )


struct TimeTag(Copyable, ImplicitlyCopyable, Movable, OpenableTag):
    """Typed `<time>` tag with `datetime=`."""

    def __init__(out self):
        pass

    def emit_open[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["<time>"]()

    def emit_close[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["</time>"]()

    def __getitem__[
        *Cs: AnyType,
    ](self, var *children: *Cs) -> BoundElem["time", Tuple[], *Cs] where (
        Cs.all_conforms_to[Movable]() and Cs.all_conforms_to[Deinitable]()
    ):
        return BoundElem["time", Tuple[], *Cs](
            Tuple[](), Tuple[*Cs](*children^)
        )

    def __call__[
        datetime_o: ImmOrigin = ImmStaticOrigin,
        id_o: ImmOrigin = ImmStaticOrigin,
        cls_o: ImmOrigin = ImmStaticOrigin,
        style_o: ImmOrigin = ImmStaticOrigin,
        role_o: ImmOrigin = ImmStaticOrigin,
        title_o: ImmOrigin = ImmStaticOrigin,
        slot_o: ImmOrigin = ImmStaticOrigin,
        tabindex_o: ImmOrigin = ImmStaticOrigin,
        lang_o: ImmOrigin = ImmStaticOrigin,
        dir_o: ImmOrigin = ImmStaticOrigin,
        name_o: ImmOrigin = ImmStaticOrigin,
        value_o: ImmOrigin = ImmStaticOrigin,
        aria_label_o: ImmOrigin = ImmStaticOrigin,
        aria_hidden_o: ImmOrigin = ImmStaticOrigin,
        aria_current_o: ImmOrigin = ImmStaticOrigin,
        aria_controls_o: ImmOrigin = ImmStaticOrigin,
        aria_expanded_o: ImmOrigin = ImmStaticOrigin,
        aria_describedby_o: ImmOrigin = ImmStaticOrigin,
        aria_labelledby_o: ImmOrigin = ImmStaticOrigin,
        aria_live_o: ImmOrigin = ImmStaticOrigin,
        //,
        *As: AnyType,
    ](
        self,
        var *extra: *As,
        datetime: StringSpan[datetime_o] = StaticString(""),
        id: StringSpan[id_o] = StaticString(""),
        cls: StringSpan[cls_o] = StaticString(""),
        style: StringSpan[style_o] = StaticString(""),
        role: StringSpan[role_o] = StaticString(""),
        title: StringSpan[title_o] = StaticString(""),
        slot: StringSpan[slot_o] = StaticString(""),
        tabindex: StringSpan[tabindex_o] = StaticString(""),
        lang: StringSpan[lang_o] = StaticString(""),
        dir: StringSpan[dir_o] = StaticString(""),
        name: StringSpan[name_o] = StaticString(""),
        value: StringSpan[value_o] = StaticString(""),
        aria_label: StringSpan[aria_label_o] = StaticString(""),
        aria_hidden: StringSpan[aria_hidden_o] = StaticString(""),
        aria_current: StringSpan[aria_current_o] = StaticString(""),
        aria_controls: StringSpan[aria_controls_o] = StaticString(""),
        aria_expanded: StringSpan[aria_expanded_o] = StaticString(""),
        aria_describedby: StringSpan[aria_describedby_o] = StaticString(""),
        aria_labelledby: StringSpan[aria_labelledby_o] = StaticString(""),
        aria_live: StringSpan[aria_live_o] = StaticString(""),
        hidden: Bool = False,
    ) -> OpenTag[
        "time",
        Tuple[
            _GlobalAttrs[
                id_o,
                cls_o,
                style_o,
                role_o,
                title_o,
                slot_o,
                tabindex_o,
                lang_o,
                dir_o,
                name_o,
                value_o,
                aria_label_o,
                aria_hidden_o,
                aria_current_o,
                aria_controls_o,
                aria_expanded_o,
                aria_describedby_o,
                aria_labelledby_o,
                aria_live_o,
            ],
            _TimeAttrs[datetime_o],
            _AttrPack[*As],
        ],
    ] where (
        As.all_conforms_to[Movable]() and As.all_conforms_to[Deinitable]()
    ):
        comptime G = _GlobalAttrs[
            id_o,
            cls_o,
            style_o,
            role_o,
            title_o,
            slot_o,
            tabindex_o,
            lang_o,
            dir_o,
            name_o,
            value_o,
            aria_label_o,
            aria_hidden_o,
            aria_current_o,
            aria_controls_o,
            aria_expanded_o,
            aria_describedby_o,
            aria_labelledby_o,
            aria_live_o,
        ]
        comptime S = _TimeAttrs[datetime_o]
        var g = G(
            id,
            cls,
            style,
            role,
            title,
            slot,
            tabindex,
            lang,
            dir,
            name,
            value,
            aria_label,
            aria_hidden,
            aria_current,
            aria_controls,
            aria_expanded,
            aria_describedby,
            aria_labelledby,
            aria_live,
            hidden,
            False,
        )
        var sp = S(datetime)
        return OpenTag["time", Tuple[G, S, _AttrPack[*As]]](
            (g, sp, _AttrPack[*As](Tuple[*As](*extra^)))
        )


struct SlotTag(Copyable, ImplicitlyCopyable, Movable, OpenableTag):
    """Typed HTML5 Shadow DOM `<slot>` tag with `name=`."""

    def __init__(out self):
        pass

    def emit_open[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["<slot>"]()

    def emit_close[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["</slot>"]()

    def __getitem__[
        *Cs: AnyType,
    ](self, var *children: *Cs) -> BoundElem["slot", Tuple[], *Cs] where (
        Cs.all_conforms_to[Movable]() and Cs.all_conforms_to[Deinitable]()
    ):
        return BoundElem["slot", Tuple[], *Cs](
            Tuple[](), Tuple[*Cs](*children^)
        )

    def __call__[
        name_o: ImmOrigin = ImmStaticOrigin,
        id_o: ImmOrigin = ImmStaticOrigin,
        cls_o: ImmOrigin = ImmStaticOrigin,
        style_o: ImmOrigin = ImmStaticOrigin,
        role_o: ImmOrigin = ImmStaticOrigin,
        title_o: ImmOrigin = ImmStaticOrigin,
        slot_o: ImmOrigin = ImmStaticOrigin,
        tabindex_o: ImmOrigin = ImmStaticOrigin,
        lang_o: ImmOrigin = ImmStaticOrigin,
        dir_o: ImmOrigin = ImmStaticOrigin,
        value_o: ImmOrigin = ImmStaticOrigin,
        aria_label_o: ImmOrigin = ImmStaticOrigin,
        aria_hidden_o: ImmOrigin = ImmStaticOrigin,
        aria_current_o: ImmOrigin = ImmStaticOrigin,
        aria_controls_o: ImmOrigin = ImmStaticOrigin,
        aria_expanded_o: ImmOrigin = ImmStaticOrigin,
        aria_describedby_o: ImmOrigin = ImmStaticOrigin,
        aria_labelledby_o: ImmOrigin = ImmStaticOrigin,
        aria_live_o: ImmOrigin = ImmStaticOrigin,
        //,
        *As: AnyType,
    ](
        self,
        var *extra: *As,
        name: StringSpan[name_o] = StaticString(""),
        id: StringSpan[id_o] = StaticString(""),
        cls: StringSpan[cls_o] = StaticString(""),
        style: StringSpan[style_o] = StaticString(""),
        role: StringSpan[role_o] = StaticString(""),
        title: StringSpan[title_o] = StaticString(""),
        slot: StringSpan[slot_o] = StaticString(""),
        tabindex: StringSpan[tabindex_o] = StaticString(""),
        lang: StringSpan[lang_o] = StaticString(""),
        dir: StringSpan[dir_o] = StaticString(""),
        value: StringSpan[value_o] = StaticString(""),
        aria_label: StringSpan[aria_label_o] = StaticString(""),
        aria_hidden: StringSpan[aria_hidden_o] = StaticString(""),
        aria_current: StringSpan[aria_current_o] = StaticString(""),
        aria_controls: StringSpan[aria_controls_o] = StaticString(""),
        aria_expanded: StringSpan[aria_expanded_o] = StaticString(""),
        aria_describedby: StringSpan[aria_describedby_o] = StaticString(""),
        aria_labelledby: StringSpan[aria_labelledby_o] = StaticString(""),
        aria_live: StringSpan[aria_live_o] = StaticString(""),
        hidden: Bool = False,
    ) -> OpenTag[
        "slot",
        Tuple[
            _GlobalAttrs[
                id_o,
                cls_o,
                style_o,
                role_o,
                title_o,
                slot_o,
                tabindex_o,
                lang_o,
                dir_o,
                name_o,
                value_o,
                aria_label_o,
                aria_hidden_o,
                aria_current_o,
                aria_controls_o,
                aria_expanded_o,
                aria_describedby_o,
                aria_labelledby_o,
                aria_live_o,
            ],
            _AttrPack[*As],
        ],
    ] where (
        As.all_conforms_to[Movable]() and As.all_conforms_to[Deinitable]()
    ):
        comptime G = _GlobalAttrs[
            id_o,
            cls_o,
            style_o,
            role_o,
            title_o,
            slot_o,
            tabindex_o,
            lang_o,
            dir_o,
            name_o,
            value_o,
            aria_label_o,
            aria_hidden_o,
            aria_current_o,
            aria_controls_o,
            aria_expanded_o,
            aria_describedby_o,
            aria_labelledby_o,
            aria_live_o,
        ]
        var g = G(
            id,
            cls,
            style,
            role,
            title,
            slot,
            tabindex,
            lang,
            dir,
            name,
            value,
            aria_label,
            aria_hidden,
            aria_current,
            aria_controls,
            aria_expanded,
            aria_describedby,
            aria_labelledby,
            aria_live,
            hidden,
            False,
        )
        return OpenTag["slot", Tuple[G, _AttrPack[*As]]](
            (g, _AttrPack[*As](Tuple[*As](*extra^)))
        )


# ---------------------------------------------------------------------------
# 5. Declarative Shadow DOM (`ShadowRootTag`) & Document (`DocumentTag`)
# ---------------------------------------------------------------------------


struct BoundShadowRoot[
    mode_o: ImmOrigin,
    Attrs: __TupleLike & Movable & Deinitable,
    *Cs: AnyType,
](HtmlNode, UnsafeAuditedCapture) where (
    Cs.all_conforms_to[Movable]() and Cs.all_conforms_to[Deinitable]()
):
    """WHATWG Declarative Shadow DOM `<template shadowrootmode="open|closed">...</template>`.
    """

    var mode: StringSpan[Self.mode_o]
    var attrs: Self.Attrs
    var children: Tuple[*Self.Cs]

    @staticmethod
    def audit_capture():
        comptime assert (
            Self == BoundShadowRoot[ImmStaticOrigin, Self.Attrs, *Self.Cs]
        ), "BoundShadowRoot mode in Effect capture must have ImmStaticOrigin"
        require_owned_capture[Self.Attrs]()
        audit_child_tuple[Tuple[*Self.Cs]]()

    def __init__(
        out self,
        mode: StringSpan[Self.mode_o],
        var attrs: Self.Attrs,
        var children: Tuple[*Self.Cs],
    ):
        validate_attr_tuple[Self.Attrs]()
        validate_child_pack[*Self.Cs]()
        self.mode = mode
        self.attrs = attrs^
        self.children = children^

    def emit_node[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        var mb = self.mode.as_bytes()
        if not (
            _eq_ascii_ci_bytes(mb, SHADOW_ROOT_OPEN)
            or _eq_ascii_ci_bytes(mb, SHADOW_ROOT_CLOSED)
        ):
            sink.set_error(HtmlError.invalid_attribute_name())
            return
        sink.write_static['<template shadowrootmode="']()
        sink.write_bytes(mb)
        sink.write_byte(UInt8(ord('"')))
        emit_attrs_tuple(self.attrs, sink)
        if sink.has_error():
            return
        sink.write_byte(UInt8(ord(">")))
        emit_child_tuple(self.children, sink)
        if sink.has_error():
            return
        sink.write_static["</template>"]()


struct OpenShadowRoot[
    mode_o: ImmOrigin,
    Attrs: __TupleLike & Movable & Deinitable,
](HtmlNode, OpenableTag, UnsafeAuditedCapture):
    """Attributed Declarative Shadow DOM `<template shadowrootmode="...">` builder.
    """

    var mode: StringSpan[Self.mode_o]
    var attrs: Self.Attrs

    @staticmethod
    def audit_capture():
        comptime assert (
            Self == OpenShadowRoot[ImmStaticOrigin, Self.Attrs]
        ), "OpenShadowRoot mode in Effect capture must have ImmStaticOrigin"
        require_owned_capture[Self.Attrs]()

    def __init__(
        out self, mode: StringSpan[Self.mode_o], var attrs: Self.Attrs
    ):
        validate_attr_tuple[Self.Attrs]()
        self.mode = mode
        self.attrs = attrs^

    def emit_open[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        var mb = self.mode.as_bytes()
        if not (
            _eq_ascii_ci_bytes(mb, SHADOW_ROOT_OPEN)
            or _eq_ascii_ci_bytes(mb, SHADOW_ROOT_CLOSED)
        ):
            sink.set_error(HtmlError.invalid_attribute_name())
            return
        sink.write_static['<template shadowrootmode="']()
        sink.write_bytes(mb)
        sink.write_byte(UInt8(ord('"')))
        emit_attrs_tuple(self.attrs, sink)
        if sink.has_error():
            return
        sink.write_byte(UInt8(ord(">")))

    def emit_close[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["</template>"]()

    def emit_node[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        self.emit_open(sink)
        if sink.has_error():
            return
        self.emit_close(sink)

    def __getitem__[
        *Cs: AnyType,
    ](deinit self, var *children: *Cs) -> BoundShadowRoot[
        Self.mode_o, Self.Attrs, *Cs
    ] where (
        Cs.all_conforms_to[Movable]() and Cs.all_conforms_to[Deinitable]()
    ):
        return BoundShadowRoot[Self.mode_o, Self.Attrs, *Cs](
            self.mode, self.attrs^, Tuple[*Cs](*children^)
        )


struct ShadowRootTag(Copyable, ImplicitlyCopyable, Movable, OpenableTag):
    """WHATWG Declarative Shadow DOM builder (`shadow_root[...]`, `shadow_root(mode=...)[...]`, `shadow_root[mode="closed"][...]`).
    """

    def __init__(out self):
        pass

    def emit_open[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static['<template shadowrootmode="open">']()

    def emit_close[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["</template>"]()

    def __getitem__[
        *Cs: AnyType,
    ](self, var *children: *Cs) -> BoundShadowRoot[
        ImmStaticOrigin, Tuple[], *Cs
    ] where (
        Cs.all_conforms_to[Movable]() and Cs.all_conforms_to[Deinitable]()
    ):
        return BoundShadowRoot[ImmStaticOrigin, Tuple[], *Cs](
            SHADOW_ROOT_OPEN, Tuple[](), Tuple[*Cs](*children^)
        )

    def __getitem__[
        mode_o: ImmOrigin,
        //,
    ](self, *, mode: StringSpan[mode_o]) -> OpenShadowRoot[mode_o, Tuple[]]:
        return OpenShadowRoot[mode_o, Tuple[]](mode, Tuple[]())

    def __call__[
        mode_o: ImmOrigin = ImmStaticOrigin,
        //,
        *As: AnyType,
    ](
        self,
        var *extra: *As,
        mode: StringSpan[mode_o] = SHADOW_ROOT_OPEN,
        delegates_focus: Bool = False,
        clonable: Bool = False,
        serializable: Bool = False,
    ) -> OpenShadowRoot[mode_o, Tuple[_ShadowRootFlags, _AttrPack[*As]]] where (
        As.all_conforms_to[Movable]() and As.all_conforms_to[Deinitable]()
    ):
        var flags = _ShadowRootFlags(delegates_focus, clonable, serializable)
        return OpenShadowRoot[mode_o, Tuple[_ShadowRootFlags, _AttrPack[*As]]](
            mode, (flags, _AttrPack[*As](Tuple[*As](*extra^)))
        )


struct BoundDocument[
    Attrs: __TupleLike & Movable & Deinitable,
    *Cs: AnyType,
](HtmlNode, UnsafeAuditedCapture) where (
    Cs.all_conforms_to[Movable]() and Cs.all_conforms_to[Deinitable]()
):
    """Complete HTML5 document emitting `<!DOCTYPE html><html ...>...</html>`.
    """

    var attrs: Self.Attrs
    var children: Tuple[*Self.Cs]

    @staticmethod
    def audit_capture():
        require_owned_capture[Self.Attrs]()
        audit_child_tuple[Tuple[*Self.Cs]]()

    def __init__(
        out self,
        var attrs: Self.Attrs,
        var children: Tuple[*Self.Cs],
    ):
        validate_attr_tuple[Self.Attrs]()
        validate_child_pack[*Self.Cs]()
        self.attrs = attrs^
        self.children = children^

    def emit_node[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["<!DOCTYPE html><html"]()
        emit_attrs_tuple(self.attrs, sink)
        if sink.has_error():
            return
        sink.write_byte(UInt8(ord(">")))
        emit_child_tuple(self.children, sink)
        if sink.has_error():
            return
        sink.write_static["</html>"]()


struct OpenDocument[
    Attrs: __TupleLike & Movable & Deinitable,
](HtmlNode, OpenableTag, UnsafeAuditedCapture):
    """Attributed HTML5 document builder returned by `document(...)`."""

    var attrs: Self.Attrs

    @staticmethod
    def audit_capture():
        require_owned_capture[Self.Attrs]()

    def __init__(out self, var attrs: Self.Attrs):
        validate_attr_tuple[Self.Attrs]()
        self.attrs = attrs^

    def emit_open[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["<!DOCTYPE html><html"]()
        emit_attrs_tuple(self.attrs, sink)
        if sink.has_error():
            return
        sink.write_byte(UInt8(ord(">")))

    def emit_close[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["</html>"]()

    def emit_node[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        self.emit_open(sink)
        if sink.has_error():
            return
        self.emit_close(sink)

    def __getitem__[
        *Cs: AnyType,
    ](deinit self, var *children: *Cs) -> BoundDocument[Self.Attrs, *Cs] where (
        Cs.all_conforms_to[Movable]() and Cs.all_conforms_to[Deinitable]()
    ):
        return BoundDocument[Self.Attrs, *Cs](
            self.attrs^, Tuple[*Cs](*children^)
        )


struct DocumentTag(Copyable, ImplicitlyCopyable, Movable, OpenableTag):
    """HTML5 document builder (`document[head[...], body[...]]` or `document(lang="en")[...]`).
    """

    def __init__(out self):
        pass

    def emit_open[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["<!DOCTYPE html><html>"]()

    def emit_close[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["</html>"]()

    def __getitem__[
        *Cs: AnyType,
    ](self, var *children: *Cs) -> BoundDocument[Tuple[], *Cs] where (
        Cs.all_conforms_to[Movable]() and Cs.all_conforms_to[Deinitable]()
    ):
        return BoundDocument[Tuple[], *Cs](Tuple[](), Tuple[*Cs](*children^))

    def __call__[
        lang_o: ImmOrigin = ImmStaticOrigin,
        dir_o: ImmOrigin = ImmStaticOrigin,
        id_o: ImmOrigin = ImmStaticOrigin,
        cls_o: ImmOrigin = ImmStaticOrigin,
        style_o: ImmOrigin = ImmStaticOrigin,
        //,
        *As: AnyType,
    ](
        self,
        var *extra: *As,
        lang: StringSpan[lang_o] = StaticString(""),
        dir: StringSpan[dir_o] = StaticString(""),
        id: StringSpan[id_o] = StaticString(""),
        cls: StringSpan[cls_o] = StaticString(""),
        style: StringSpan[style_o] = StaticString(""),
    ) -> OpenDocument[
        Tuple[
            _GlobalAttrs[
                id_o,
                cls_o,
                style_o,
                ImmStaticOrigin,
                ImmStaticOrigin,
                ImmStaticOrigin,
                ImmStaticOrigin,
                lang_o,
                dir_o,
                ImmStaticOrigin,
                ImmStaticOrigin,
                ImmStaticOrigin,
                ImmStaticOrigin,
                ImmStaticOrigin,
                ImmStaticOrigin,
                ImmStaticOrigin,
                ImmStaticOrigin,
                ImmStaticOrigin,
                ImmStaticOrigin,
            ],
            _AttrPack[*As],
        ]
    ] where (
        As.all_conforms_to[Movable]() and As.all_conforms_to[Deinitable]()
    ):
        comptime G = _GlobalAttrs[
            id_o,
            cls_o,
            style_o,
            ImmStaticOrigin,
            ImmStaticOrigin,
            ImmStaticOrigin,
            ImmStaticOrigin,
            lang_o,
            dir_o,
            ImmStaticOrigin,
            ImmStaticOrigin,
            ImmStaticOrigin,
            ImmStaticOrigin,
            ImmStaticOrigin,
            ImmStaticOrigin,
            ImmStaticOrigin,
            ImmStaticOrigin,
            ImmStaticOrigin,
            ImmStaticOrigin,
        ]
        var g = G(
            id,
            cls,
            style,
            StaticString(""),
            StaticString(""),
            StaticString(""),
            StaticString(""),
            lang,
            dir,
            StaticString(""),
            StaticString(""),
            StaticString(""),
            StaticString(""),
            StaticString(""),
            StaticString(""),
            StaticString(""),
            StaticString(""),
            StaticString(""),
            StaticString(""),
            False,
            False,
        )
        return OpenDocument[Tuple[G, _AttrPack[*As]]](
            (g, _AttrPack[*As](Tuple[*As](*extra^)))
        )


def stream_outlet() -> StreamOutletNode:
    """Zero-size streaming split marker inside ONE complete HTML document or element tree.
    """
    return StreamOutletNode()


def script_json[
    json_o: ImmOrigin,
    id_o: ImmOrigin = ImmStaticOrigin,
    nonce_o: ImmOrigin = ImmStaticOrigin,
    //,
    *As: AnyType,
](
    payload_json: StringSpan[json_o],
    var *extra: *As,
    id: StringSpan[id_o] = StaticString(""),
    nonce: StringSpan[nonce_o] = StaticString(""),
) -> ScriptJsonNode[
    Tuple[OptionalAttr["id", id_o], _AttrPack[*As]],
    nonce_o,
    json_o,
] where (
    As.all_conforms_to[Movable]() and As.all_conforms_to[Deinitable]()
):
    """Typed `<script type=\"application/json\" [id=\"...\"] [nonce=\"...\"]>...</script>` data block.

    Always escapes `<`, `>`, and `&` (`\\u003c`, `\\u003e`, `\\u0026`) via `write_script_json_escaped`.
    Omits `nonce` cleanly when empty (non-executable JSON data blocks on cached pages).
    """
    var opt_id: Optional[StringSpan[id_o]] = (
        Optional(id) if len(id.as_bytes()) > 0 else None
    )
    return ScriptJsonNode[
        Tuple[OptionalAttr["id", id_o], _AttrPack[*As]],
        nonce_o,
        json_o,
    ](
        nonce,
        (OptionalAttr["id", id_o](opt_id), _AttrPack[*As](Tuple[*As](*extra^))),
        payload_json,
    )


# ---------------------------------------------------------------------------
# 6. Top-level Comptime HTML5, SVG & Shadow DOM Tag Constants
# ---------------------------------------------------------------------------

comptime document = DocumentTag()
comptime html_el = Tag["html"]()
comptime head = Tag["head"]()
comptime title = Tag["title"]()
comptime meta = MetaTag()
comptime link = LinkTag()
comptime body = Tag["body"]()
comptime header = Tag["header"]()
comptime nav = Tag["nav"]()
comptime main_el = Tag["main"]()
comptime section = Tag["section"]()
comptime article = Tag["article"]()
comptime aside = Tag["aside"]()
comptime footer = Tag["footer"]()
comptime div = Tag["div"]()
comptime span = Tag["span"]()
comptime p = Tag["p"]()
comptime h1 = Tag["h1"]()
comptime h2 = Tag["h2"]()
comptime h3 = Tag["h3"]()
comptime h4 = Tag["h4"]()
comptime h5 = Tag["h5"]()
comptime h6 = Tag["h6"]()
comptime a = AnchorTag()
comptime ul = Tag["ul"]()
comptime ol = Tag["ol"]()
comptime li = Tag["li"]()
comptime dl = Tag["dl"]()
comptime dt = Tag["dt"]()
comptime dd = Tag["dd"]()
comptime table = Tag["table"]()
comptime thead = Tag["thead"]()
comptime tbody = Tag["tbody"]()
comptime tfoot = Tag["tfoot"]()
comptime tr = Tag["tr"]()
comptime th = Tag["th"]()
comptime td = Tag["td"]()
comptime form = FormTag()
comptime fieldset = Tag["fieldset"]()
comptime legend = Tag["legend"]()
comptime label = LabelTag()
comptime input = InputTag()
comptime button = ButtonTag()
comptime select = SelectTag()
comptime option = OptionTag()
comptime textarea = TextAreaTag()
comptime img = ImgTag()
comptime br = VoidTag["br"]()
comptime hr = VoidTag["hr"]()
comptime strong = Tag["strong"]()
comptime em = Tag["em"]()
comptime small = Tag["small"]()
comptime code = Tag["code"]()
comptime pre = Tag["pre"]()
comptime blockquote = Tag["blockquote"]()
comptime time_el = TimeTag()
comptime figure = Tag["figure"]()
comptime figcaption = Tag["figcaption"]()
comptime details = Tag["details"]()
comptime summary = Tag["summary"]()
comptime dialog = Tag["dialog"]()
comptime template = Tag["template"]()
comptime shadow_root = ShadowRootTag()
comptime slot = SlotTag()
comptime svg = Tag["svg"]()
comptime path = Tag["path"]()
comptime circle = Tag["circle"]()
comptime rect = Tag["rect"]()
