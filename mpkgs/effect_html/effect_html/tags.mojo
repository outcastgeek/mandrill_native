"""Pure-Mojo typed HTML5 / SVG / Web Component DSL (`Tag`, `VoidTag`, specialized tags).

Zero hardcoded HTML strings, zero tuples at call sites, zero global-heap allocations:
- Every string keyword attribute borrows as zero-copy `StringSpan[o]` (accepting `String`,
  `StaticString`, and `StringSpan` implicitly), unified into a single borrow-checked `ImmOrigin`
  union (`Array[StringSpan[o], N]`) per attribute struct to prevent nested MLIR type bloat.
- Variadic `*extra` `HtmlAttr` arguments merge `class`, `style`, and Datastar `data-on:*`
  automatically with keyword `cls=` / `style=` via `emit_html_attr` / `AttrMerge`.
- Bracket children `[...]` use zero-Tuple fixed-arity `_Children1`..`_Children12` containers
  (plus variadic `*Cs` fallback for 13+ children), auto-escaping `Writable` values directly
  into `HtmlSink` with zero intermediate `String` allocation.
- Void tags (`input`, `meta`, `link`, `img`, `br`, `hr`) omit `__getitem__` so children
  on void elements are a hard compile error.
- `textarea` requires a single controlled `StringSpan` value and forbids children/`TrustedHtml`.
"""

from std.collections import Array
from std.collections.string import StringSpan
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from .attrs import (
    AttrMerge,
    HtmlAttr,
    OptionalAttr,
    _EventNameSet,
    _NoAttrs,
    _emit_class_fragment,
    _emit_style_fragment,
    _tuple_max_event_slots,
    emit_html_attr,
    validate_attr_tuple,
)
from .children import (
    _Children1,
    _Children2,
    _Children3,
    _Children4,
    _Children5,
    _Children6,
    _Children7,
    _Children8,
    _Children9,
    _Children10,
    _Children11,
    _Children12,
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


def _emit_nonempty_attr[
    Name: StaticString, o: MutOrigin
](val: StringSpan, mut sink: HtmlSink[o]):
    if len(val.as_bytes()) > 0:
        sink.write_byte(UInt8(0x20))
        sink.write_static[Name]()
        sink.write_static['="']()
        sink.write_escaped_attr(val)
        sink.write_byte(UInt8(ord('"')))


def _emit_nonempty_url[
    Name: StaticString, o: MutOrigin
](val: StringSpan, mut sink: HtmlSink[o]):
    if len(val.as_bytes()) > 0:
        sink.write_byte(UInt8(0x20))
        sink.write_static[Name]()
        sink.write_static['="']()
        sink.write_sanitized_url(val)
        sink.write_byte(UInt8(ord('"')))


def _emit_bool_flag[
    Name: StaticString, o: MutOrigin
](enabled: Bool, mut sink: HtmlSink[o]):
    if enabled:
        sink.write_byte(UInt8(0x20))
        sink.write_static[Name]()


struct _AttrPack[*As: AnyType](HtmlAttr, UnsafeAuditedCapture) where (
    As.all_conforms_to[Movable]() and As.all_conforms_to[Deinitable]()
):
    """Monomorphic adapter letting 3+ variadic `*extra: *As` participate cleanly in `emit_html_attr`.
    """

    comptime MAX_EVENT_SLOTS = _tuple_max_event_slots[Tuple[*Self.As]]()

    var attrs: Tuple[*Self.As]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Tuple[*Self.As]]()

    @inline(.always)
    def __init__(out self, var attrs: Tuple[*Self.As]):
        validate_attr_tuple[Tuple[*Self.As]]()
        self.attrs = attrs^

    @inline(.always)
    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        comptime n = len(Self.As)
        comptime if n == 0:
            return
        comptime for i in range(n):
            comptime if conforms_to(Self.As[i], HtmlAttr):
                self.attrs[i].emit_direct(sink)
                if sink.has_error():
                    return

    @inline(.always)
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

    @inline(.always)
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

    @inline(.always)
    def collect_event_suffixes[
        MaxEvents: Int
    ](self, mut names: _EventNameSet[MaxEvents]):
        comptime n = len(Self.As)
        comptime if n == 0:
            return
        comptime for i in range(n):
            comptime if conforms_to(Self.As[i], HtmlAttr):
                self.attrs[i].collect_event_suffixes(names)

    @inline(.always)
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
# 2. Compact single-origin Array-backed global and tag-specific HtmlAttr structs
# ---------------------------------------------------------------------------

comptime _GA_ID = 0
comptime _GA_CLS = 1
comptime _GA_STYLE = 2
comptime _GA_ROLE = 3
comptime _GA_TITLE = 4
comptime _GA_SLOT = 5
comptime _GA_TABINDEX = 6
comptime _GA_LANG = 7
comptime _GA_DIR = 8
comptime _GA_NAME = 9
comptime _GA_VALUE = 10
comptime _GA_ARIA_LABEL = 11
comptime _GA_ARIA_HIDDEN = 12
comptime _GA_ARIA_CURRENT = 13
comptime _GA_ARIA_CONTROLS = 14
comptime _GA_ARIA_EXPANDED = 15
comptime _GA_ARIA_DESCRIBEDBY = 16
comptime _GA_ARIA_LABELLEDBY = 17
comptime _GA_ARIA_LIVE = 18
comptime _GA_FIELD_COUNT = 19


struct _GlobalAttrs[attr_o: ImmOrigin](
    Copyable, HtmlAttr, Movable, UnsafeAuditedCapture
):
    comptime MAX_EVENT_SLOTS = 0

    var fields: Array[StringSpan[Self.attr_o], _GA_FIELD_COUNT]
    var hidden: Bool
    var open_: Bool

    @inline(.always)
    def __init__(
        out self,
        var fields: Array[StringSpan[Self.attr_o], _GA_FIELD_COUNT],
        hidden: Bool,
        open_: Bool,
    ):
        self.fields = fields^
        self.hidden = hidden
        self.open_ = open_

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert Self == _GlobalAttrs[ImmStaticOrigin], (
            "Tag attributes stored in an Effect capture must have"
            " ImmStaticOrigin"
        )

    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        _emit_nonempty_attr["id"](self.fields[_GA_ID], sink)
        _emit_nonempty_attr["role"](self.fields[_GA_ROLE], sink)
        _emit_nonempty_attr["title"](self.fields[_GA_TITLE], sink)
        _emit_nonempty_attr["slot"](self.fields[_GA_SLOT], sink)
        _emit_nonempty_attr["tabindex"](self.fields[_GA_TABINDEX], sink)
        _emit_nonempty_attr["lang"](self.fields[_GA_LANG], sink)
        _emit_nonempty_attr["dir"](self.fields[_GA_DIR], sink)
        _emit_nonempty_attr["name"](self.fields[_GA_NAME], sink)
        _emit_nonempty_attr["value"](self.fields[_GA_VALUE], sink)
        _emit_nonempty_attr["aria-label"](self.fields[_GA_ARIA_LABEL], sink)
        _emit_nonempty_attr["aria-hidden"](self.fields[_GA_ARIA_HIDDEN], sink)
        _emit_nonempty_attr["aria-current"](self.fields[_GA_ARIA_CURRENT], sink)
        _emit_nonempty_attr["aria-controls"](
            self.fields[_GA_ARIA_CONTROLS], sink
        )
        _emit_nonempty_attr["aria-expanded"](
            self.fields[_GA_ARIA_EXPANDED], sink
        )
        _emit_nonempty_attr["aria-describedby"](
            self.fields[_GA_ARIA_DESCRIBEDBY], sink
        )
        _emit_nonempty_attr["aria-labelledby"](
            self.fields[_GA_ARIA_LABELLEDBY], sink
        )
        _emit_nonempty_attr["aria-live"](self.fields[_GA_ARIA_LIVE], sink)
        _emit_bool_flag["hidden"](self.hidden, sink)
        _emit_bool_flag["open"](self.open_, sink)

    @inline(.always)
    def emit_class_parts[
        o: MutOrigin
    ](self, mut sink: HtmlSink[o], mut has_any: Bool):
        if len(self.fields[_GA_CLS].as_bytes()) > 0:
            _emit_class_fragment(self.fields[_GA_CLS].as_bytes(), sink, has_any)

    @inline(.always)
    def emit_style_parts[
        o: MutOrigin
    ](
        self,
        mut sink: HtmlSink[o],
        mut has_any: Bool,
        mut last_semicolon: Bool,
    ):
        if len(self.fields[_GA_STYLE].as_bytes()) > 0:
            _emit_style_fragment(
                self.fields[_GA_STYLE].as_bytes(), sink, has_any, last_semicolon
            )

    @inline(.always)
    def collect_event_suffixes[
        MaxEvents: Int
    ](self, mut names: _EventNameSet[MaxEvents]):
        pass

    @inline(.always)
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


def _make_global_attrs[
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
](
    *,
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
) -> _GlobalAttrs[
    origin_of(
        id_o._mlir_origin,
        cls_o._mlir_origin,
        style_o._mlir_origin,
        role_o._mlir_origin,
        title_o._mlir_origin,
        slot_o._mlir_origin,
        tabindex_o._mlir_origin,
        lang_o._mlir_origin,
        dir_o._mlir_origin,
        name_o._mlir_origin,
        value_o._mlir_origin,
        aria_label_o._mlir_origin,
        aria_hidden_o._mlir_origin,
        aria_current_o._mlir_origin,
        aria_controls_o._mlir_origin,
        aria_expanded_o._mlir_origin,
        aria_describedby_o._mlir_origin,
        aria_labelledby_o._mlir_origin,
        aria_live_o._mlir_origin,
    )
]:
    comptime U = origin_of(
        id_o._mlir_origin,
        cls_o._mlir_origin,
        style_o._mlir_origin,
        role_o._mlir_origin,
        title_o._mlir_origin,
        slot_o._mlir_origin,
        tabindex_o._mlir_origin,
        lang_o._mlir_origin,
        dir_o._mlir_origin,
        name_o._mlir_origin,
        value_o._mlir_origin,
        aria_label_o._mlir_origin,
        aria_hidden_o._mlir_origin,
        aria_current_o._mlir_origin,
        aria_controls_o._mlir_origin,
        aria_expanded_o._mlir_origin,
        aria_describedby_o._mlir_origin,
        aria_labelledby_o._mlir_origin,
        aria_live_o._mlir_origin,
    )
    var arr = Array[StringSpan[U], _GA_FIELD_COUNT](fill=id)
    arr[_GA_CLS] = cls
    arr[_GA_STYLE] = style
    arr[_GA_ROLE] = role
    arr[_GA_TITLE] = title
    arr[_GA_SLOT] = slot
    arr[_GA_TABINDEX] = tabindex
    arr[_GA_LANG] = lang
    arr[_GA_DIR] = dir
    arr[_GA_NAME] = name
    arr[_GA_VALUE] = value
    arr[_GA_ARIA_LABEL] = aria_label
    arr[_GA_ARIA_HIDDEN] = aria_hidden
    arr[_GA_ARIA_CURRENT] = aria_current
    arr[_GA_ARIA_CONTROLS] = aria_controls
    arr[_GA_ARIA_EXPANDED] = aria_expanded
    arr[_GA_ARIA_DESCRIBEDBY] = aria_describedby
    arr[_GA_ARIA_LABELLEDBY] = aria_labelledby
    arr[_GA_ARIA_LIVE] = aria_live
    return _GlobalAttrs[U](arr^, hidden, open_)


struct _AnchorAttrs[attr_o: ImmOrigin](
    Copyable, HtmlAttr, Movable, UnsafeAuditedCapture
):
    comptime MAX_EVENT_SLOTS = 0

    var fields: Array[StringSpan[Self.attr_o], 4]

    @inline(.always)
    def __init__(out self, var fields: Array[StringSpan[Self.attr_o], 4]):
        self.fields = fields^

    @staticmethod
    @inline(.always)
    def make[
        href_o: ImmOrigin,
        target_o: ImmOrigin,
        rel_o: ImmOrigin,
        download_o: ImmOrigin,
        //,
    ](
        href: StringSpan[href_o],
        target: StringSpan[target_o],
        rel: StringSpan[rel_o],
        download: StringSpan[download_o],
    ) -> _AnchorAttrs[
        origin_of(
            href_o._mlir_origin,
            target_o._mlir_origin,
            rel_o._mlir_origin,
            download_o._mlir_origin,
        )
    ]:
        comptime U = origin_of(
            href_o._mlir_origin,
            target_o._mlir_origin,
            rel_o._mlir_origin,
            download_o._mlir_origin,
        )
        var arr = Array[StringSpan[U], 4](fill=href)
        arr[1] = target
        arr[2] = rel
        arr[3] = download
        return _AnchorAttrs[U](arr^)

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self == _AnchorAttrs[ImmStaticOrigin]
        ), "AnchorTag attributes in Effect capture must have ImmStaticOrigin"

    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        _emit_nonempty_url["href"](self.fields[0], sink)
        _emit_nonempty_attr["target"](self.fields[1], sink)
        _emit_nonempty_attr["rel"](self.fields[2], sink)
        _emit_nonempty_attr["download"](self.fields[3], sink)

    @inline(.always)
    def emit_class_parts[
        o: MutOrigin
    ](self, mut sink: HtmlSink[o], mut has_any: Bool):
        pass

    @inline(.always)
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

    @inline(.always)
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


struct _FormAttrs[attr_o: ImmOrigin](
    Copyable, HtmlAttr, Movable, UnsafeAuditedCapture
):
    comptime MAX_EVENT_SLOTS = 0

    var fields: Array[StringSpan[Self.attr_o], 3]
    var novalidate: Bool

    @inline(.always)
    def __init__(
        out self,
        var fields: Array[StringSpan[Self.attr_o], 3],
        novalidate: Bool,
    ):
        self.fields = fields^
        self.novalidate = novalidate

    @staticmethod
    @inline(.always)
    def make[
        action_o: ImmOrigin, method_o: ImmOrigin, enctype_o: ImmOrigin, //
    ](
        action: StringSpan[action_o],
        method: StringSpan[method_o],
        enctype: StringSpan[enctype_o],
        novalidate: Bool,
    ) -> _FormAttrs[
        origin_of(
            action_o._mlir_origin, method_o._mlir_origin, enctype_o._mlir_origin
        )
    ]:
        comptime U = origin_of(
            action_o._mlir_origin, method_o._mlir_origin, enctype_o._mlir_origin
        )
        var arr = Array[StringSpan[U], 3](fill=action)
        arr[1] = method
        arr[2] = enctype
        return _FormAttrs[U](arr^, novalidate)

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self == _FormAttrs[ImmStaticOrigin]
        ), "FormTag attributes in Effect capture must have ImmStaticOrigin"

    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        _emit_nonempty_url["action"](self.fields[0], sink)
        _emit_nonempty_attr["method"](self.fields[1], sink)
        _emit_nonempty_attr["enctype"](self.fields[2], sink)
        _emit_bool_flag["novalidate"](self.novalidate, sink)

    @inline(.always)
    def emit_class_parts[
        o: MutOrigin
    ](self, mut sink: HtmlSink[o], mut has_any: Bool):
        pass

    @inline(.always)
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

    @inline(.always)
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


struct _ButtonAttrs[attr_o: ImmOrigin](
    Copyable, HtmlAttr, Movable, UnsafeAuditedCapture
):
    comptime MAX_EVENT_SLOTS = 0

    var fields: Array[StringSpan[Self.attr_o], 2]
    var disabled: Bool

    @inline(.always)
    def __init__(
        out self, var fields: Array[StringSpan[Self.attr_o], 2], disabled: Bool
    ):
        self.fields = fields^
        self.disabled = disabled

    @staticmethod
    @inline(.always)
    def make[
        type_o: ImmOrigin, formaction_o: ImmOrigin, //
    ](
        type: StringSpan[type_o],
        formaction: StringSpan[formaction_o],
        disabled: Bool,
    ) -> _ButtonAttrs[
        origin_of(type_o._mlir_origin, formaction_o._mlir_origin)
    ]:
        comptime U = origin_of(type_o._mlir_origin, formaction_o._mlir_origin)
        var arr = Array[StringSpan[U], 2](fill=type)
        arr[1] = formaction
        return _ButtonAttrs[U](arr^, disabled)

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self == _ButtonAttrs[ImmStaticOrigin]
        ), "ButtonTag attributes in Effect capture must have ImmStaticOrigin"

    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        _emit_nonempty_attr["type"](self.fields[0], sink)
        _emit_nonempty_url["formaction"](self.fields[1], sink)
        _emit_bool_flag["disabled"](self.disabled, sink)

    @inline(.always)
    def emit_class_parts[
        o: MutOrigin
    ](self, mut sink: HtmlSink[o], mut has_any: Bool):
        pass

    @inline(.always)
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

    @inline(.always)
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


struct _InputAttrs[attr_o: ImmOrigin](
    Copyable, HtmlAttr, Movable, UnsafeAuditedCapture
):
    comptime MAX_EVENT_SLOTS = 0

    var fields: Array[StringSpan[Self.attr_o], 6]
    var required: Bool
    var disabled: Bool
    var checked: Bool
    var readonly: Bool

    @inline(.always)
    def __init__(
        out self,
        var fields: Array[StringSpan[Self.attr_o], 6],
        required: Bool,
        disabled: Bool,
        checked: Bool,
        readonly: Bool,
    ):
        self.fields = fields^
        self.required = required
        self.disabled = disabled
        self.checked = checked
        self.readonly = readonly

    @staticmethod
    @inline(.always)
    def make[
        type_o: ImmOrigin,
        placeholder_o: ImmOrigin,
        autocomplete_o: ImmOrigin,
        min_o: ImmOrigin,
        max_o: ImmOrigin,
        step_o: ImmOrigin,
        //,
    ](
        type: StringSpan[type_o],
        placeholder: StringSpan[placeholder_o],
        autocomplete: StringSpan[autocomplete_o],
        min: StringSpan[min_o],
        max: StringSpan[max_o],
        step: StringSpan[step_o],
        required: Bool,
        disabled: Bool,
        checked: Bool,
        readonly: Bool,
    ) -> _InputAttrs[
        origin_of(
            type_o._mlir_origin,
            placeholder_o._mlir_origin,
            autocomplete_o._mlir_origin,
            min_o._mlir_origin,
            max_o._mlir_origin,
            step_o._mlir_origin,
        )
    ]:
        comptime U = origin_of(
            type_o._mlir_origin,
            placeholder_o._mlir_origin,
            autocomplete_o._mlir_origin,
            min_o._mlir_origin,
            max_o._mlir_origin,
            step_o._mlir_origin,
        )
        var arr = Array[StringSpan[U], 6](fill=type)
        arr[1] = placeholder
        arr[2] = autocomplete
        arr[3] = min
        arr[4] = max
        arr[5] = step
        return _InputAttrs[U](arr^, required, disabled, checked, readonly)

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self == _InputAttrs[ImmStaticOrigin]
        ), "InputTag attributes in Effect capture must have ImmStaticOrigin"

    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        _emit_nonempty_attr["type"](self.fields[0], sink)
        _emit_nonempty_attr["placeholder"](self.fields[1], sink)
        _emit_nonempty_attr["autocomplete"](self.fields[2], sink)
        _emit_nonempty_attr["min"](self.fields[3], sink)
        _emit_nonempty_attr["max"](self.fields[4], sink)
        _emit_nonempty_attr["step"](self.fields[5], sink)
        _emit_bool_flag["required"](self.required, sink)
        _emit_bool_flag["disabled"](self.disabled, sink)
        _emit_bool_flag["checked"](self.checked, sink)
        _emit_bool_flag["readonly"](self.readonly, sink)

    @inline(.always)
    def emit_class_parts[
        o: MutOrigin
    ](self, mut sink: HtmlSink[o], mut has_any: Bool):
        pass

    @inline(.always)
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

    @inline(.always)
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


struct _TextAreaAttrs[attr_o: ImmOrigin](
    Copyable, HtmlAttr, Movable, UnsafeAuditedCapture
):
    comptime MAX_EVENT_SLOTS = 0

    var fields: Array[StringSpan[Self.attr_o], 3]
    var required: Bool
    var disabled: Bool
    var readonly: Bool

    @inline(.always)
    def __init__(
        out self,
        var fields: Array[StringSpan[Self.attr_o], 3],
        required: Bool,
        disabled: Bool,
        readonly: Bool,
    ):
        self.fields = fields^
        self.required = required
        self.disabled = disabled
        self.readonly = readonly

    @staticmethod
    @inline(.always)
    def make[
        rows_o: ImmOrigin, cols_o: ImmOrigin, placeholder_o: ImmOrigin, //
    ](
        rows: StringSpan[rows_o],
        cols: StringSpan[cols_o],
        placeholder: StringSpan[placeholder_o],
        required: Bool,
        disabled: Bool,
        readonly: Bool,
    ) -> _TextAreaAttrs[
        origin_of(
            rows_o._mlir_origin, cols_o._mlir_origin, placeholder_o._mlir_origin
        )
    ]:
        comptime U = origin_of(
            rows_o._mlir_origin, cols_o._mlir_origin, placeholder_o._mlir_origin
        )
        var arr = Array[StringSpan[U], 3](fill=rows)
        arr[1] = cols
        arr[2] = placeholder
        return _TextAreaAttrs[U](arr^, required, disabled, readonly)

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self == _TextAreaAttrs[ImmStaticOrigin]
        ), "TextAreaTag attributes in Effect capture must have ImmStaticOrigin"

    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        _emit_nonempty_attr["rows"](self.fields[0], sink)
        _emit_nonempty_attr["cols"](self.fields[1], sink)
        _emit_nonempty_attr["placeholder"](self.fields[2], sink)
        _emit_bool_flag["required"](self.required, sink)
        _emit_bool_flag["disabled"](self.disabled, sink)
        _emit_bool_flag["readonly"](self.readonly, sink)

    @inline(.always)
    def emit_class_parts[
        o: MutOrigin
    ](self, mut sink: HtmlSink[o], mut has_any: Bool):
        pass

    @inline(.always)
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

    @inline(.always)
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
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self == _LabelAttrs[ImmStaticOrigin]
        ), "LabelTag attributes in Effect capture must have ImmStaticOrigin"

    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        _emit_nonempty_attr["for"](self.for_, sink)

    @inline(.always)
    def emit_class_parts[
        o: MutOrigin
    ](self, mut sink: HtmlSink[o], mut has_any: Bool):
        pass

    @inline(.always)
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

    @inline(.always)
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
    @inline(.always)
    def audit_capture():
        pass

    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        _emit_bool_flag["disabled"](self.disabled, sink)
        _emit_bool_flag["required"](self.required, sink)
        _emit_bool_flag["multiple"](self.multiple, sink)

    @inline(.always)
    def emit_class_parts[
        o: MutOrigin
    ](self, mut sink: HtmlSink[o], mut has_any: Bool):
        pass

    @inline(.always)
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

    @inline(.always)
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
    @inline(.always)
    def audit_capture():
        pass

    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        _emit_bool_flag["selected"](self.selected, sink)
        _emit_bool_flag["disabled"](self.disabled, sink)

    @inline(.always)
    def emit_class_parts[
        o: MutOrigin
    ](self, mut sink: HtmlSink[o], mut has_any: Bool):
        pass

    @inline(.always)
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

    @inline(.always)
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


struct _LinkAttrs[attr_o: ImmOrigin](
    Copyable, HtmlAttr, Movable, UnsafeAuditedCapture
):
    comptime MAX_EVENT_SLOTS = 0

    var fields: Array[StringSpan[Self.attr_o], 5]

    @inline(.always)
    def __init__(out self, var fields: Array[StringSpan[Self.attr_o], 5]):
        self.fields = fields^

    @staticmethod
    @inline(.always)
    def make[
        rel_o: ImmOrigin,
        href_o: ImmOrigin,
        as__o: ImmOrigin,
        type_o: ImmOrigin,
        crossorigin_o: ImmOrigin,
        //,
    ](
        rel: StringSpan[rel_o],
        href: StringSpan[href_o],
        as_: StringSpan[as__o],
        type: StringSpan[type_o],
        crossorigin: StringSpan[crossorigin_o],
    ) -> _LinkAttrs[
        origin_of(
            rel_o._mlir_origin,
            href_o._mlir_origin,
            as__o._mlir_origin,
            type_o._mlir_origin,
            crossorigin_o._mlir_origin,
        )
    ]:
        comptime U = origin_of(
            rel_o._mlir_origin,
            href_o._mlir_origin,
            as__o._mlir_origin,
            type_o._mlir_origin,
            crossorigin_o._mlir_origin,
        )
        var arr = Array[StringSpan[U], 5](fill=rel)
        arr[1] = href
        arr[2] = as_
        arr[3] = type
        arr[4] = crossorigin
        return _LinkAttrs[U](arr^)

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self == _LinkAttrs[ImmStaticOrigin]
        ), "LinkTag attributes in Effect capture must have ImmStaticOrigin"

    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        _emit_nonempty_attr["rel"](self.fields[0], sink)
        _emit_nonempty_url["href"](self.fields[1], sink)
        _emit_nonempty_attr["as"](self.fields[2], sink)
        _emit_nonempty_attr["type"](self.fields[3], sink)
        _emit_nonempty_attr["crossorigin"](self.fields[4], sink)

    @inline(.always)
    def emit_class_parts[
        o: MutOrigin
    ](self, mut sink: HtmlSink[o], mut has_any: Bool):
        pass

    @inline(.always)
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

    @inline(.always)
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


struct _MetaAttrs[attr_o: ImmOrigin](
    Copyable, HtmlAttr, Movable, UnsafeAuditedCapture
):
    comptime MAX_EVENT_SLOTS = 0

    var fields: Array[StringSpan[Self.attr_o], 3]

    @inline(.always)
    def __init__(out self, var fields: Array[StringSpan[Self.attr_o], 3]):
        self.fields = fields^

    @staticmethod
    @inline(.always)
    def make[
        charset_o: ImmOrigin, content_o: ImmOrigin, property_o: ImmOrigin, //
    ](
        charset: StringSpan[charset_o],
        content: StringSpan[content_o],
        property: StringSpan[property_o],
    ) -> _MetaAttrs[
        origin_of(
            charset_o._mlir_origin,
            content_o._mlir_origin,
            property_o._mlir_origin,
        )
    ]:
        comptime U = origin_of(
            charset_o._mlir_origin,
            content_o._mlir_origin,
            property_o._mlir_origin,
        )
        var arr = Array[StringSpan[U], 3](fill=charset)
        arr[1] = content
        arr[2] = property
        return _MetaAttrs[U](arr^)

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self == _MetaAttrs[ImmStaticOrigin]
        ), "MetaTag attributes in Effect capture must have ImmStaticOrigin"

    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        _emit_nonempty_attr["charset"](self.fields[0], sink)
        _emit_nonempty_attr["content"](self.fields[1], sink)
        _emit_nonempty_attr["property"](self.fields[2], sink)

    @inline(.always)
    def emit_class_parts[
        o: MutOrigin
    ](self, mut sink: HtmlSink[o], mut has_any: Bool):
        pass

    @inline(.always)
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

    @inline(.always)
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


struct _ImgAttrs[attr_o: ImmOrigin](
    Copyable, HtmlAttr, Movable, UnsafeAuditedCapture
):
    comptime MAX_EVENT_SLOTS = 0

    var fields: Array[StringSpan[Self.attr_o], 5]

    @inline(.always)
    def __init__(out self, var fields: Array[StringSpan[Self.attr_o], 5]):
        self.fields = fields^

    @staticmethod
    @inline(.always)
    def make[
        src_o: ImmOrigin,
        alt_o: ImmOrigin,
        width_o: ImmOrigin,
        height_o: ImmOrigin,
        loading_o: ImmOrigin,
        //,
    ](
        src: StringSpan[src_o],
        alt: StringSpan[alt_o],
        width: StringSpan[width_o],
        height: StringSpan[height_o],
        loading: StringSpan[loading_o],
    ) -> _ImgAttrs[
        origin_of(
            src_o._mlir_origin,
            alt_o._mlir_origin,
            width_o._mlir_origin,
            height_o._mlir_origin,
            loading_o._mlir_origin,
        )
    ]:
        comptime U = origin_of(
            src_o._mlir_origin,
            alt_o._mlir_origin,
            width_o._mlir_origin,
            height_o._mlir_origin,
            loading_o._mlir_origin,
        )
        var arr = Array[StringSpan[U], 5](fill=src)
        arr[1] = alt
        arr[2] = width
        arr[3] = height
        arr[4] = loading
        return _ImgAttrs[U](arr^)

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self == _ImgAttrs[ImmStaticOrigin]
        ), "ImgTag attributes in Effect capture must have ImmStaticOrigin"

    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        _emit_nonempty_url["src"](self.fields[0], sink)
        _emit_nonempty_attr["alt"](self.fields[1], sink)
        _emit_nonempty_attr["width"](self.fields[2], sink)
        _emit_nonempty_attr["height"](self.fields[3], sink)
        _emit_nonempty_attr["loading"](self.fields[4], sink)

    @inline(.always)
    def emit_class_parts[
        o: MutOrigin
    ](self, mut sink: HtmlSink[o], mut has_any: Bool):
        pass

    @inline(.always)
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

    @inline(.always)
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
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self == _TimeAttrs[ImmStaticOrigin]
        ), "TimeTag attributes in Effect capture must have ImmStaticOrigin"

    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        _emit_nonempty_attr["datetime"](self.datetime, sink)

    @inline(.always)
    def emit_class_parts[
        o: MutOrigin
    ](self, mut sink: HtmlSink[o], mut has_any: Bool):
        pass

    @inline(.always)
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

    @inline(.always)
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
    @inline(.always)
    def audit_capture():
        pass

    def emit_direct[o: MutOrigin](self, mut sink: HtmlSink[o]):
        _emit_bool_flag["shadowrootdelegatesfocus"](self.delegates_focus, sink)
        _emit_bool_flag["shadowrootclonable"](self.clonable, sink)
        _emit_bool_flag["shadowrootserializable"](self.serializable, sink)

    @inline(.always)
    def emit_class_parts[
        o: MutOrigin
    ](self, mut sink: HtmlSink[o], mut has_any: Bool):
        pass

    @inline(.always)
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

    @inline(.always)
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
# 3. Core BoundElemNode, BoundElem, BoundVoidElem, BoundTextArea, OpenTag, Tag, VoidTag
# ---------------------------------------------------------------------------


struct BoundElemNode[
    TagName: StaticString,
    Attrs: HtmlAttr,
    Children: HtmlNode,
](HtmlNode, UnsafeAuditedCapture):
    """Zero-Tuple monomorphic HTML/SVG/Web-Component element with `HtmlAttr` and `HtmlNode` children.
    """

    var attrs: Self.Attrs
    var children: Self.Children

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Attrs]()
        require_owned_capture[Self.Children]()

    @inline(.always)
    def __init__(out self, var attrs: Self.Attrs, var children: Self.Children):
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
        self.attrs = attrs^
        self.children = children^

    @inline(.always)
    def emit_node[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_byte(UInt8(ord("<")))
        sink.write_static[Self.TagName]()
        emit_html_attr(self.attrs, sink)
        if sink.has_error():
            return
        sink.write_byte(UInt8(ord(">")))
        self.children.emit_node(sink)
        if sink.has_error():
            return
        sink.write_static["</"]()
        sink.write_static[Self.TagName]()
        sink.write_byte(UInt8(ord(">")))


struct BoundElem[
    TagName: StaticString,
    Attrs: HtmlAttr,
    *Cs: AnyType,
](HtmlNode, UnsafeAuditedCapture) where (
    Cs.all_conforms_to[Movable]() and Cs.all_conforms_to[Deinitable]()
):
    """Variadic-child fallback HTML/SVG/Web-Component element for 13+ children.
    """

    var attrs: Self.Attrs
    var children: Tuple[*Self.Cs]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Attrs]()
        audit_child_tuple[Tuple[*Self.Cs]]()

    @inline(.always)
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
        validate_child_pack[*Self.Cs]()
        self.attrs = attrs^
        self.children = children^

    @inline(.always)
    def emit_node[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_byte(UInt8(ord("<")))
        sink.write_static[Self.TagName]()
        emit_html_attr(self.attrs, sink)
        if sink.has_error():
            return
        sink.write_byte(UInt8(ord(">")))
        emit_child_tuple(self.children, sink)
        if sink.has_error():
            return
        sink.write_static["</"]()
        sink.write_static[Self.TagName]()
        sink.write_byte(UInt8(ord(">")))


struct BoundVoidElem[
    TagName: StaticString,
    Attrs: HtmlAttr,
](HtmlNode, UnsafeAuditedCapture):
    """Zero-Tuple HTML5 void element (`input`, `img`, `br`, `hr`, `meta`, `link`); children unrepresentable.
    """

    var attrs: Self.Attrs

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Attrs]()

    @inline(.always)
    def __init__(out self, var attrs: Self.Attrs):
        comptime assert is_valid_html_tag(
            Self.TagName
        ), "Invalid HTML void tag name"
        comptime assert is_void_tag(
            Self.TagName
        ), "BoundVoidElem requires an HTML5 void tag"
        self.attrs = attrs^

    @inline(.always)
    def emit_node[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_byte(UInt8(ord("<")))
        sink.write_static[Self.TagName]()
        emit_html_attr(self.attrs, sink)
        if sink.has_error():
            return
        sink.write_byte(UInt8(ord(">")))


struct BoundTextArea[
    Attrs: HtmlAttr,
    value_origin: ImmOrigin = ImmStaticOrigin,
](HtmlNode, UnsafeAuditedCapture):
    """Zero-Tuple controlled `<textarea>` element: forbids child elements and `TrustedHtml`.
    """

    var attrs: Self.Attrs
    var value: StringSpan[Self.value_origin]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Attrs]()
        comptime assert (
            Self == BoundTextArea[Self.Attrs, ImmStaticOrigin]
        ), "BoundTextArea stored in an Effect capture must have ImmStaticOrigin"

    @inline(.always)
    def __init__(
        out self,
        var attrs: Self.Attrs,
        value: StringSpan[Self.value_origin],
    ):
        self.attrs = attrs^
        self.value = value

    @inline(.always)
    def emit_node[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["<textarea"]()
        emit_html_attr(self.attrs, sink)
        if sink.has_error():
            return
        sink.write_byte(UInt8(ord(">")))
        sink.write_escaped_text(self.value)
        if sink.has_error():
            return
        sink.write_static["</textarea>"]()


struct OpenTag[
    TagName: StaticString,
    Attrs: HtmlAttr,
](HtmlNode, OpenableTag, UnsafeAuditedCapture):
    """Attributed opening tag that acts as a childless `HtmlNode`, `OpenableTag`, or `[...]` builder.
    """

    var attrs: Self.Attrs

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Attrs]()

    @inline(.always)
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
        self.attrs = attrs^

    @inline(.always)
    def emit_open[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_byte(UInt8(ord("<")))
        sink.write_static[Self.TagName]()
        emit_html_attr(self.attrs, sink)
        if sink.has_error():
            return
        sink.write_byte(UInt8(ord(">")))

    @inline(.always)
    def emit_close[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["</"]()
        sink.write_static[Self.TagName]()
        sink.write_byte(UInt8(ord(">")))

    @inline(.always)
    def emit_node[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        self.emit_open(sink)
        if sink.has_error():
            return
        self.emit_close(sink)

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable
    ](deinit self, var c0: C0) -> BoundElemNode[
        Self.TagName, Self.Attrs, _Children1[C0]
    ]:
        return BoundElemNode[Self.TagName, Self.Attrs, _Children1[C0]](
            self.attrs^, _Children1[C0](c0^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable, C1: Movable & Deinitable
    ](deinit self, var c0: C0, var c1: C1) -> BoundElemNode[
        Self.TagName, Self.Attrs, _Children2[C0, C1]
    ]:
        return BoundElemNode[Self.TagName, Self.Attrs, _Children2[C0, C1]](
            self.attrs^, _Children2[C0, C1](c0^, c1^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
    ](deinit self, var c0: C0, var c1: C1, var c2: C2) -> BoundElemNode[
        Self.TagName, Self.Attrs, _Children3[C0, C1, C2]
    ]:
        return BoundElemNode[Self.TagName, Self.Attrs, _Children3[C0, C1, C2]](
            self.attrs^, _Children3[C0, C1, C2](c0^, c1^, c2^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
    ](
        deinit self, var c0: C0, var c1: C1, var c2: C2, var c3: C3
    ) -> BoundElemNode[Self.TagName, Self.Attrs, _Children4[C0, C1, C2, C3]]:
        return BoundElemNode[
            Self.TagName, Self.Attrs, _Children4[C0, C1, C2, C3]
        ](self.attrs^, _Children4[C0, C1, C2, C3](c0^, c1^, c2^, c3^))

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
    ](
        deinit self, var c0: C0, var c1: C1, var c2: C2, var c3: C3, var c4: C4
    ) -> BoundElemNode[
        Self.TagName, Self.Attrs, _Children5[C0, C1, C2, C3, C4]
    ]:
        return BoundElemNode[
            Self.TagName, Self.Attrs, _Children5[C0, C1, C2, C3, C4]
        ](self.attrs^, _Children5[C0, C1, C2, C3, C4](c0^, c1^, c2^, c3^, c4^))

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
    ](
        deinit self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
    ) -> BoundElemNode[
        Self.TagName, Self.Attrs, _Children6[C0, C1, C2, C3, C4, C5]
    ]:
        return BoundElemNode[
            Self.TagName, Self.Attrs, _Children6[C0, C1, C2, C3, C4, C5]
        ](
            self.attrs^,
            _Children6[C0, C1, C2, C3, C4, C5](c0^, c1^, c2^, c3^, c4^, c5^),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
    ](
        deinit self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
    ) -> BoundElemNode[
        Self.TagName, Self.Attrs, _Children7[C0, C1, C2, C3, C4, C5, C6]
    ]:
        return BoundElemNode[
            Self.TagName, Self.Attrs, _Children7[C0, C1, C2, C3, C4, C5, C6]
        ](
            self.attrs^,
            _Children7[C0, C1, C2, C3, C4, C5, C6](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
    ](
        deinit self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
    ) -> BoundElemNode[
        Self.TagName, Self.Attrs, _Children8[C0, C1, C2, C3, C4, C5, C6, C7]
    ]:
        return BoundElemNode[
            Self.TagName, Self.Attrs, _Children8[C0, C1, C2, C3, C4, C5, C6, C7]
        ](
            self.attrs^,
            _Children8[C0, C1, C2, C3, C4, C5, C6, C7](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
    ](
        deinit self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
    ) -> BoundElemNode[
        Self.TagName, Self.Attrs, _Children9[C0, C1, C2, C3, C4, C5, C6, C7, C8]
    ]:
        return BoundElemNode[
            Self.TagName,
            Self.Attrs,
            _Children9[C0, C1, C2, C3, C4, C5, C6, C7, C8],
        ](
            self.attrs^,
            _Children9[C0, C1, C2, C3, C4, C5, C6, C7, C8](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
        C9: Movable & Deinitable,
    ](
        deinit self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
        var c9: C9,
    ) -> BoundElemNode[
        Self.TagName,
        Self.Attrs,
        _Children10[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9],
    ]:
        return BoundElemNode[
            Self.TagName,
            Self.Attrs,
            _Children10[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9],
        ](
            self.attrs^,
            _Children10[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^, c9^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
        C9: Movable & Deinitable,
        C10: Movable & Deinitable,
    ](
        deinit self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
        var c9: C9,
        var c10: C10,
    ) -> BoundElemNode[
        Self.TagName,
        Self.Attrs,
        _Children11[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10],
    ]:
        return BoundElemNode[
            Self.TagName,
            Self.Attrs,
            _Children11[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10],
        ](
            self.attrs^,
            _Children11[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^, c9^, c10^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
        C9: Movable & Deinitable,
        C10: Movable & Deinitable,
        C11: Movable & Deinitable,
    ](
        deinit self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
        var c9: C9,
        var c10: C10,
        var c11: C11,
    ) -> BoundElemNode[
        Self.TagName,
        Self.Attrs,
        _Children12[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10, C11],
    ]:
        return BoundElemNode[
            Self.TagName,
            Self.Attrs,
            _Children12[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10, C11],
        ](
            self.attrs^,
            _Children12[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10, C11](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^, c9^, c10^, c11^
            ),
        )

    @inline(.always)
    def __getitem__[
        *Cs: AnyType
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

    @inline(.always)
    def emit_open[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_byte(UInt8(ord("<")))
        sink.write_static[Self.TagName]()
        sink.write_byte(UInt8(ord(">")))

    @inline(.always)
    def emit_close[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["</"]()
        sink.write_static[Self.TagName]()
        sink.write_byte(UInt8(ord(">")))

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable
    ](self, var c0: C0) -> BoundElemNode[
        Self.TagName, _NoAttrs, _Children1[C0]
    ]:
        return BoundElemNode[Self.TagName, _NoAttrs, _Children1[C0]](
            _NoAttrs(), _Children1[C0](c0^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable, C1: Movable & Deinitable
    ](self, var c0: C0, var c1: C1) -> BoundElemNode[
        Self.TagName, _NoAttrs, _Children2[C0, C1]
    ]:
        return BoundElemNode[Self.TagName, _NoAttrs, _Children2[C0, C1]](
            _NoAttrs(), _Children2[C0, C1](c0^, c1^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
    ](self, var c0: C0, var c1: C1, var c2: C2) -> BoundElemNode[
        Self.TagName, _NoAttrs, _Children3[C0, C1, C2]
    ]:
        return BoundElemNode[Self.TagName, _NoAttrs, _Children3[C0, C1, C2]](
            _NoAttrs(), _Children3[C0, C1, C2](c0^, c1^, c2^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
    ](self, var c0: C0, var c1: C1, var c2: C2, var c3: C3) -> BoundElemNode[
        Self.TagName, _NoAttrs, _Children4[C0, C1, C2, C3]
    ]:
        return BoundElemNode[
            Self.TagName, _NoAttrs, _Children4[C0, C1, C2, C3]
        ](_NoAttrs(), _Children4[C0, C1, C2, C3](c0^, c1^, c2^, c3^))

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
    ](
        self, var c0: C0, var c1: C1, var c2: C2, var c3: C3, var c4: C4
    ) -> BoundElemNode[Self.TagName, _NoAttrs, _Children5[C0, C1, C2, C3, C4]]:
        return BoundElemNode[
            Self.TagName, _NoAttrs, _Children5[C0, C1, C2, C3, C4]
        ](_NoAttrs(), _Children5[C0, C1, C2, C3, C4](c0^, c1^, c2^, c3^, c4^))

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
    ) -> BoundElemNode[
        Self.TagName, _NoAttrs, _Children6[C0, C1, C2, C3, C4, C5]
    ]:
        return BoundElemNode[
            Self.TagName, _NoAttrs, _Children6[C0, C1, C2, C3, C4, C5]
        ](
            _NoAttrs(),
            _Children6[C0, C1, C2, C3, C4, C5](c0^, c1^, c2^, c3^, c4^, c5^),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
    ) -> BoundElemNode[
        Self.TagName, _NoAttrs, _Children7[C0, C1, C2, C3, C4, C5, C6]
    ]:
        return BoundElemNode[
            Self.TagName, _NoAttrs, _Children7[C0, C1, C2, C3, C4, C5, C6]
        ](
            _NoAttrs(),
            _Children7[C0, C1, C2, C3, C4, C5, C6](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
    ) -> BoundElemNode[
        Self.TagName, _NoAttrs, _Children8[C0, C1, C2, C3, C4, C5, C6, C7]
    ]:
        return BoundElemNode[
            Self.TagName, _NoAttrs, _Children8[C0, C1, C2, C3, C4, C5, C6, C7]
        ](
            _NoAttrs(),
            _Children8[C0, C1, C2, C3, C4, C5, C6, C7](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
    ) -> BoundElemNode[
        Self.TagName, _NoAttrs, _Children9[C0, C1, C2, C3, C4, C5, C6, C7, C8]
    ]:
        return BoundElemNode[
            Self.TagName,
            _NoAttrs,
            _Children9[C0, C1, C2, C3, C4, C5, C6, C7, C8],
        ](
            _NoAttrs(),
            _Children9[C0, C1, C2, C3, C4, C5, C6, C7, C8](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
        C9: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
        var c9: C9,
    ) -> BoundElemNode[
        Self.TagName,
        _NoAttrs,
        _Children10[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9],
    ]:
        return BoundElemNode[
            Self.TagName,
            _NoAttrs,
            _Children10[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9],
        ](
            _NoAttrs(),
            _Children10[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^, c9^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
        C9: Movable & Deinitable,
        C10: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
        var c9: C9,
        var c10: C10,
    ) -> BoundElemNode[
        Self.TagName,
        _NoAttrs,
        _Children11[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10],
    ]:
        return BoundElemNode[
            Self.TagName,
            _NoAttrs,
            _Children11[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10],
        ](
            _NoAttrs(),
            _Children11[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^, c9^, c10^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
        C9: Movable & Deinitable,
        C10: Movable & Deinitable,
        C11: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
        var c9: C9,
        var c10: C10,
        var c11: C11,
    ) -> BoundElemNode[
        Self.TagName,
        _NoAttrs,
        _Children12[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10, C11],
    ]:
        return BoundElemNode[
            Self.TagName,
            _NoAttrs,
            _Children12[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10, C11],
        ](
            _NoAttrs(),
            _Children12[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10, C11](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^, c9^, c10^, c11^
            ),
        )

    @inline(.always)
    def __getitem__[
        *Cs: AnyType
    ](self, var *children: *Cs) -> BoundElem[
        Self.TagName, _NoAttrs, *Cs
    ] where (
        Cs.all_conforms_to[Movable]() and Cs.all_conforms_to[Deinitable]()
    ):
        return BoundElem[Self.TagName, _NoAttrs, *Cs](
            _NoAttrs(), Tuple[*Cs](*children^)
        )

    @inline(.always)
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
    ](
        self,
        *,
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
        _GlobalAttrs[
            origin_of(
                id_o._mlir_origin,
                cls_o._mlir_origin,
                style_o._mlir_origin,
                role_o._mlir_origin,
                title_o._mlir_origin,
                slot_o._mlir_origin,
                tabindex_o._mlir_origin,
                lang_o._mlir_origin,
                dir_o._mlir_origin,
                name_o._mlir_origin,
                value_o._mlir_origin,
                aria_label_o._mlir_origin,
                aria_hidden_o._mlir_origin,
                aria_current_o._mlir_origin,
                aria_controls_o._mlir_origin,
                aria_expanded_o._mlir_origin,
                aria_describedby_o._mlir_origin,
                aria_labelledby_o._mlir_origin,
                aria_live_o._mlir_origin,
            )
        ],
    ]:
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
            open_=open_,
        )
        return OpenTag[Self.TagName, _GlobalAttrs[UG]](g^)

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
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
    ](
        self,
        var a0: A0,
        *,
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
        AttrMerge[
            _GlobalAttrs[
                origin_of(
                    id_o._mlir_origin,
                    cls_o._mlir_origin,
                    style_o._mlir_origin,
                    role_o._mlir_origin,
                    title_o._mlir_origin,
                    slot_o._mlir_origin,
                    tabindex_o._mlir_origin,
                    lang_o._mlir_origin,
                    dir_o._mlir_origin,
                    name_o._mlir_origin,
                    value_o._mlir_origin,
                    aria_label_o._mlir_origin,
                    aria_hidden_o._mlir_origin,
                    aria_current_o._mlir_origin,
                    aria_controls_o._mlir_origin,
                    aria_expanded_o._mlir_origin,
                    aria_describedby_o._mlir_origin,
                    aria_labelledby_o._mlir_origin,
                    aria_live_o._mlir_origin,
                )
            ],
            A0,
        ],
    ]:
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
            open_=open_,
        )
        return OpenTag[Self.TagName, AttrMerge[_GlobalAttrs[UG], A0]](
            AttrMerge[_GlobalAttrs[UG], A0](g^, a0^)
        )

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
        A1: HtmlAttr,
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
    ](
        self,
        var a0: A0,
        var a1: A1,
        *,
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
        AttrMerge[
            _GlobalAttrs[
                origin_of(
                    id_o._mlir_origin,
                    cls_o._mlir_origin,
                    style_o._mlir_origin,
                    role_o._mlir_origin,
                    title_o._mlir_origin,
                    slot_o._mlir_origin,
                    tabindex_o._mlir_origin,
                    lang_o._mlir_origin,
                    dir_o._mlir_origin,
                    name_o._mlir_origin,
                    value_o._mlir_origin,
                    aria_label_o._mlir_origin,
                    aria_hidden_o._mlir_origin,
                    aria_current_o._mlir_origin,
                    aria_controls_o._mlir_origin,
                    aria_expanded_o._mlir_origin,
                    aria_describedby_o._mlir_origin,
                    aria_labelledby_o._mlir_origin,
                    aria_live_o._mlir_origin,
                )
            ],
            AttrMerge[A0, A1],
        ],
    ]:
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
            open_=open_,
        )
        return OpenTag[
            Self.TagName, AttrMerge[_GlobalAttrs[UG], AttrMerge[A0, A1]]
        ](
            AttrMerge[_GlobalAttrs[UG], AttrMerge[A0, A1]](
                g^, AttrMerge[A0, A1](a0^, a1^)
            )
        )

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
        A1: HtmlAttr,
        A2: HtmlAttr,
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
        var a0: A0,
        var a1: A1,
        var a2: A2,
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
        AttrMerge[
            AttrMerge[
                _GlobalAttrs[
                    origin_of(
                        id_o._mlir_origin,
                        cls_o._mlir_origin,
                        style_o._mlir_origin,
                        role_o._mlir_origin,
                        title_o._mlir_origin,
                        slot_o._mlir_origin,
                        tabindex_o._mlir_origin,
                        lang_o._mlir_origin,
                        dir_o._mlir_origin,
                        name_o._mlir_origin,
                        value_o._mlir_origin,
                        aria_label_o._mlir_origin,
                        aria_hidden_o._mlir_origin,
                        aria_current_o._mlir_origin,
                        aria_controls_o._mlir_origin,
                        aria_expanded_o._mlir_origin,
                        aria_describedby_o._mlir_origin,
                        aria_labelledby_o._mlir_origin,
                        aria_live_o._mlir_origin,
                    )
                ],
                AttrMerge[A0, A1],
            ],
            AttrMerge[A2, _AttrPack[*As]],
        ],
    ] where (
        As.all_conforms_to[Movable]() and As.all_conforms_to[Deinitable]()
    ):
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
            open_=open_,
        )
        return OpenTag[
            Self.TagName,
            AttrMerge[
                AttrMerge[_GlobalAttrs[UG], AttrMerge[A0, A1]],
                AttrMerge[A2, _AttrPack[*As]],
            ],
        ](
            AttrMerge[
                AttrMerge[_GlobalAttrs[UG], AttrMerge[A0, A1]],
                AttrMerge[A2, _AttrPack[*As]],
            ](
                AttrMerge[_GlobalAttrs[UG], AttrMerge[A0, A1]](
                    g^, AttrMerge[A0, A1](a0^, a1^)
                ),
                AttrMerge[A2, _AttrPack[*As]](
                    a2^, _AttrPack[*As](Tuple[*As](*extra^))
                ),
            )
        )


struct VoidTag[TagName: StaticString](
    Copyable, HtmlNode, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Zero-size HTML5 void tag (`br`, `hr`, ...); intentionally omits `__getitem__`.
    """

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        comptime assert is_valid_html_tag(
            Self.TagName
        ), "Invalid HTML void tag name"
        comptime assert is_void_tag(
            Self.TagName
        ), "VoidTag requires an HTML5 void tag"

    @inline(.always)
    def emit_node[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_byte(UInt8(ord("<")))
        sink.write_static[Self.TagName]()
        sink.write_byte(UInt8(ord(">")))

    @inline(.always)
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
    ](
        self,
        *,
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
    ) -> BoundVoidElem[
        Self.TagName,
        _GlobalAttrs[
            origin_of(
                id_o._mlir_origin,
                cls_o._mlir_origin,
                style_o._mlir_origin,
                role_o._mlir_origin,
                title_o._mlir_origin,
                slot_o._mlir_origin,
                tabindex_o._mlir_origin,
                lang_o._mlir_origin,
                dir_o._mlir_origin,
                name_o._mlir_origin,
                value_o._mlir_origin,
                aria_label_o._mlir_origin,
                aria_hidden_o._mlir_origin,
                aria_current_o._mlir_origin,
                aria_controls_o._mlir_origin,
                aria_expanded_o._mlir_origin,
                aria_describedby_o._mlir_origin,
                aria_labelledby_o._mlir_origin,
                aria_live_o._mlir_origin,
            )
        ],
    ]:
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
            open_=open_,
        )
        return BoundVoidElem[Self.TagName, _GlobalAttrs[UG]](g^)

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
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
    ](
        self,
        var a0: A0,
        *,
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
    ) -> BoundVoidElem[
        Self.TagName,
        AttrMerge[
            _GlobalAttrs[
                origin_of(
                    id_o._mlir_origin,
                    cls_o._mlir_origin,
                    style_o._mlir_origin,
                    role_o._mlir_origin,
                    title_o._mlir_origin,
                    slot_o._mlir_origin,
                    tabindex_o._mlir_origin,
                    lang_o._mlir_origin,
                    dir_o._mlir_origin,
                    name_o._mlir_origin,
                    value_o._mlir_origin,
                    aria_label_o._mlir_origin,
                    aria_hidden_o._mlir_origin,
                    aria_current_o._mlir_origin,
                    aria_controls_o._mlir_origin,
                    aria_expanded_o._mlir_origin,
                    aria_describedby_o._mlir_origin,
                    aria_labelledby_o._mlir_origin,
                    aria_live_o._mlir_origin,
                )
            ],
            A0,
        ],
    ]:
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
            open_=open_,
        )
        return BoundVoidElem[Self.TagName, AttrMerge[_GlobalAttrs[UG], A0]](
            AttrMerge[_GlobalAttrs[UG], A0](g^, a0^)
        )

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
        A1: HtmlAttr,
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
    ](
        self,
        var a0: A0,
        var a1: A1,
        *,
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
    ) -> BoundVoidElem[
        Self.TagName,
        AttrMerge[
            _GlobalAttrs[
                origin_of(
                    id_o._mlir_origin,
                    cls_o._mlir_origin,
                    style_o._mlir_origin,
                    role_o._mlir_origin,
                    title_o._mlir_origin,
                    slot_o._mlir_origin,
                    tabindex_o._mlir_origin,
                    lang_o._mlir_origin,
                    dir_o._mlir_origin,
                    name_o._mlir_origin,
                    value_o._mlir_origin,
                    aria_label_o._mlir_origin,
                    aria_hidden_o._mlir_origin,
                    aria_current_o._mlir_origin,
                    aria_controls_o._mlir_origin,
                    aria_expanded_o._mlir_origin,
                    aria_describedby_o._mlir_origin,
                    aria_labelledby_o._mlir_origin,
                    aria_live_o._mlir_origin,
                )
            ],
            AttrMerge[A0, A1],
        ],
    ]:
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
            open_=open_,
        )
        return BoundVoidElem[
            Self.TagName, AttrMerge[_GlobalAttrs[UG], AttrMerge[A0, A1]]
        ](
            AttrMerge[_GlobalAttrs[UG], AttrMerge[A0, A1]](
                g^, AttrMerge[A0, A1](a0^, a1^)
            )
        )

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
        A1: HtmlAttr,
        A2: HtmlAttr,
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
        var a0: A0,
        var a1: A1,
        var a2: A2,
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
    ) -> BoundVoidElem[
        Self.TagName,
        AttrMerge[
            AttrMerge[
                _GlobalAttrs[
                    origin_of(
                        id_o._mlir_origin,
                        cls_o._mlir_origin,
                        style_o._mlir_origin,
                        role_o._mlir_origin,
                        title_o._mlir_origin,
                        slot_o._mlir_origin,
                        tabindex_o._mlir_origin,
                        lang_o._mlir_origin,
                        dir_o._mlir_origin,
                        name_o._mlir_origin,
                        value_o._mlir_origin,
                        aria_label_o._mlir_origin,
                        aria_hidden_o._mlir_origin,
                        aria_current_o._mlir_origin,
                        aria_controls_o._mlir_origin,
                        aria_expanded_o._mlir_origin,
                        aria_describedby_o._mlir_origin,
                        aria_labelledby_o._mlir_origin,
                        aria_live_o._mlir_origin,
                    )
                ],
                AttrMerge[A0, A1],
            ],
            AttrMerge[A2, _AttrPack[*As]],
        ],
    ] where (
        As.all_conforms_to[Movable]() and As.all_conforms_to[Deinitable]()
    ):
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
            open_=open_,
        )
        return BoundVoidElem[
            Self.TagName,
            AttrMerge[
                AttrMerge[_GlobalAttrs[UG], AttrMerge[A0, A1]],
                AttrMerge[A2, _AttrPack[*As]],
            ],
        ](
            AttrMerge[
                AttrMerge[_GlobalAttrs[UG], AttrMerge[A0, A1]],
                AttrMerge[A2, _AttrPack[*As]],
            ](
                AttrMerge[_GlobalAttrs[UG], AttrMerge[A0, A1]](
                    g^, AttrMerge[A0, A1](a0^, a1^)
                ),
                AttrMerge[A2, _AttrPack[*As]](
                    a2^, _AttrPack[*As](Tuple[*As](*extra^))
                ),
            )
        )


# ---------------------------------------------------------------------------
# 4. Specialized Typed HTML5 Tags (URL sanitization, void safety, controlled textarea)
# ---------------------------------------------------------------------------


struct AnchorTag(Copyable, ImplicitlyCopyable, Movable, OpenableTag):
    """Typed `<a>` tag with URL-sanitized `href=` plus `target=`, `rel=`, `download=`.
    """

    def __init__(out self):
        pass

    @inline(.always)
    def emit_open[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["<a>"]()

    @inline(.always)
    def emit_close[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["</a>"]()

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable
    ](self, var c0: C0) -> BoundElemNode["a", _NoAttrs, _Children1[C0]]:
        return BoundElemNode["a", _NoAttrs, _Children1[C0]](
            _NoAttrs(), _Children1[C0](c0^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable, C1: Movable & Deinitable
    ](self, var c0: C0, var c1: C1) -> BoundElemNode[
        "a", _NoAttrs, _Children2[C0, C1]
    ]:
        return BoundElemNode["a", _NoAttrs, _Children2[C0, C1]](
            _NoAttrs(), _Children2[C0, C1](c0^, c1^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
    ](self, var c0: C0, var c1: C1, var c2: C2) -> BoundElemNode[
        "a", _NoAttrs, _Children3[C0, C1, C2]
    ]:
        return BoundElemNode["a", _NoAttrs, _Children3[C0, C1, C2]](
            _NoAttrs(), _Children3[C0, C1, C2](c0^, c1^, c2^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
    ](self, var c0: C0, var c1: C1, var c2: C2, var c3: C3) -> BoundElemNode[
        "a", _NoAttrs, _Children4[C0, C1, C2, C3]
    ]:
        return BoundElemNode["a", _NoAttrs, _Children4[C0, C1, C2, C3]](
            _NoAttrs(), _Children4[C0, C1, C2, C3](c0^, c1^, c2^, c3^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
    ](
        self, var c0: C0, var c1: C1, var c2: C2, var c3: C3, var c4: C4
    ) -> BoundElemNode["a", _NoAttrs, _Children5[C0, C1, C2, C3, C4]]:
        return BoundElemNode["a", _NoAttrs, _Children5[C0, C1, C2, C3, C4]](
            _NoAttrs(), _Children5[C0, C1, C2, C3, C4](c0^, c1^, c2^, c3^, c4^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
    ) -> BoundElemNode["a", _NoAttrs, _Children6[C0, C1, C2, C3, C4, C5]]:
        return BoundElemNode["a", _NoAttrs, _Children6[C0, C1, C2, C3, C4, C5]](
            _NoAttrs(),
            _Children6[C0, C1, C2, C3, C4, C5](c0^, c1^, c2^, c3^, c4^, c5^),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
    ) -> BoundElemNode["a", _NoAttrs, _Children7[C0, C1, C2, C3, C4, C5, C6]]:
        return BoundElemNode[
            "a", _NoAttrs, _Children7[C0, C1, C2, C3, C4, C5, C6]
        ](
            _NoAttrs(),
            _Children7[C0, C1, C2, C3, C4, C5, C6](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
    ) -> BoundElemNode[
        "a", _NoAttrs, _Children8[C0, C1, C2, C3, C4, C5, C6, C7]
    ]:
        return BoundElemNode[
            "a", _NoAttrs, _Children8[C0, C1, C2, C3, C4, C5, C6, C7]
        ](
            _NoAttrs(),
            _Children8[C0, C1, C2, C3, C4, C5, C6, C7](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
    ) -> BoundElemNode[
        "a", _NoAttrs, _Children9[C0, C1, C2, C3, C4, C5, C6, C7, C8]
    ]:
        return BoundElemNode[
            "a", _NoAttrs, _Children9[C0, C1, C2, C3, C4, C5, C6, C7, C8]
        ](
            _NoAttrs(),
            _Children9[C0, C1, C2, C3, C4, C5, C6, C7, C8](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
        C9: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
        var c9: C9,
    ) -> BoundElemNode[
        "a", _NoAttrs, _Children10[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9]
    ]:
        return BoundElemNode[
            "a", _NoAttrs, _Children10[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9]
        ](
            _NoAttrs(),
            _Children10[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^, c9^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
        C9: Movable & Deinitable,
        C10: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
        var c9: C9,
        var c10: C10,
    ) -> BoundElemNode[
        "a", _NoAttrs, _Children11[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10]
    ]:
        return BoundElemNode[
            "a",
            _NoAttrs,
            _Children11[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10],
        ](
            _NoAttrs(),
            _Children11[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^, c9^, c10^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
        C9: Movable & Deinitable,
        C10: Movable & Deinitable,
        C11: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
        var c9: C9,
        var c10: C10,
        var c11: C11,
    ) -> BoundElemNode[
        "a",
        _NoAttrs,
        _Children12[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10, C11],
    ]:
        return BoundElemNode[
            "a",
            _NoAttrs,
            _Children12[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10, C11],
        ](
            _NoAttrs(),
            _Children12[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10, C11](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^, c9^, c10^, c11^
            ),
        )

    @inline(.always)
    def __getitem__[
        *Cs: AnyType
    ](self, var *children: *Cs) -> BoundElem["a", _NoAttrs, *Cs] where (
        Cs.all_conforms_to[Movable]() and Cs.all_conforms_to[Deinitable]()
    ):
        return BoundElem["a", _NoAttrs, *Cs](_NoAttrs(), Tuple[*Cs](*children^))

    @inline(.always)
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
    ](
        self,
        *,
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
        AttrMerge[
            _GlobalAttrs[
                origin_of(
                    id_o._mlir_origin,
                    cls_o._mlir_origin,
                    style_o._mlir_origin,
                    role_o._mlir_origin,
                    title_o._mlir_origin,
                    slot_o._mlir_origin,
                    tabindex_o._mlir_origin,
                    lang_o._mlir_origin,
                    dir_o._mlir_origin,
                    name_o._mlir_origin,
                    value_o._mlir_origin,
                    aria_label_o._mlir_origin,
                    aria_hidden_o._mlir_origin,
                    aria_current_o._mlir_origin,
                    aria_controls_o._mlir_origin,
                    aria_expanded_o._mlir_origin,
                    aria_describedby_o._mlir_origin,
                    aria_labelledby_o._mlir_origin,
                    aria_live_o._mlir_origin,
                )
            ],
            _AnchorAttrs[
                origin_of(
                    href_o._mlir_origin,
                    target_o._mlir_origin,
                    rel_o._mlir_origin,
                    download_o._mlir_origin,
                )
            ],
        ],
    ]:
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        comptime US = origin_of(
            href_o._mlir_origin,
            target_o._mlir_origin,
            rel_o._mlir_origin,
            download_o._mlir_origin,
        )
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        var sp = _AnchorAttrs[US].make(href, target, rel, download)
        return OpenTag["a", AttrMerge[_GlobalAttrs[UG], _AnchorAttrs[US]]](
            AttrMerge[_GlobalAttrs[UG], _AnchorAttrs[US]](g^, sp^)
        )

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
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
    ](
        self,
        var a0: A0,
        *,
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
        AttrMerge[
            AttrMerge[
                _GlobalAttrs[
                    origin_of(
                        id_o._mlir_origin,
                        cls_o._mlir_origin,
                        style_o._mlir_origin,
                        role_o._mlir_origin,
                        title_o._mlir_origin,
                        slot_o._mlir_origin,
                        tabindex_o._mlir_origin,
                        lang_o._mlir_origin,
                        dir_o._mlir_origin,
                        name_o._mlir_origin,
                        value_o._mlir_origin,
                        aria_label_o._mlir_origin,
                        aria_hidden_o._mlir_origin,
                        aria_current_o._mlir_origin,
                        aria_controls_o._mlir_origin,
                        aria_expanded_o._mlir_origin,
                        aria_describedby_o._mlir_origin,
                        aria_labelledby_o._mlir_origin,
                        aria_live_o._mlir_origin,
                    )
                ],
                _AnchorAttrs[
                    origin_of(
                        href_o._mlir_origin,
                        target_o._mlir_origin,
                        rel_o._mlir_origin,
                        download_o._mlir_origin,
                    )
                ],
            ],
            A0,
        ],
    ]:
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        comptime US = origin_of(
            href_o._mlir_origin,
            target_o._mlir_origin,
            rel_o._mlir_origin,
            download_o._mlir_origin,
        )
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        var sp = _AnchorAttrs[US].make(href, target, rel, download)
        return OpenTag[
            "a", AttrMerge[AttrMerge[_GlobalAttrs[UG], _AnchorAttrs[US]], A0]
        ](
            AttrMerge[AttrMerge[_GlobalAttrs[UG], _AnchorAttrs[US]], A0](
                AttrMerge[_GlobalAttrs[UG], _AnchorAttrs[US]](g^, sp^), a0^
            )
        )

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
        A1: HtmlAttr,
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
    ](
        self,
        var a0: A0,
        var a1: A1,
        *,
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
        AttrMerge[
            AttrMerge[
                _GlobalAttrs[
                    origin_of(
                        id_o._mlir_origin,
                        cls_o._mlir_origin,
                        style_o._mlir_origin,
                        role_o._mlir_origin,
                        title_o._mlir_origin,
                        slot_o._mlir_origin,
                        tabindex_o._mlir_origin,
                        lang_o._mlir_origin,
                        dir_o._mlir_origin,
                        name_o._mlir_origin,
                        value_o._mlir_origin,
                        aria_label_o._mlir_origin,
                        aria_hidden_o._mlir_origin,
                        aria_current_o._mlir_origin,
                        aria_controls_o._mlir_origin,
                        aria_expanded_o._mlir_origin,
                        aria_describedby_o._mlir_origin,
                        aria_labelledby_o._mlir_origin,
                        aria_live_o._mlir_origin,
                    )
                ],
                _AnchorAttrs[
                    origin_of(
                        href_o._mlir_origin,
                        target_o._mlir_origin,
                        rel_o._mlir_origin,
                        download_o._mlir_origin,
                    )
                ],
            ],
            AttrMerge[A0, A1],
        ],
    ]:
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        comptime US = origin_of(
            href_o._mlir_origin,
            target_o._mlir_origin,
            rel_o._mlir_origin,
            download_o._mlir_origin,
        )
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        var sp = _AnchorAttrs[US].make(href, target, rel, download)
        return OpenTag[
            "a",
            AttrMerge[
                AttrMerge[_GlobalAttrs[UG], _AnchorAttrs[US]], AttrMerge[A0, A1]
            ],
        ](
            AttrMerge[
                AttrMerge[_GlobalAttrs[UG], _AnchorAttrs[US]], AttrMerge[A0, A1]
            ](
                AttrMerge[_GlobalAttrs[UG], _AnchorAttrs[US]](g^, sp^),
                AttrMerge[A0, A1](a0^, a1^),
            )
        )

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
        A1: HtmlAttr,
        A2: HtmlAttr,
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
        var a0: A0,
        var a1: A1,
        var a2: A2,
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
        AttrMerge[
            AttrMerge[
                AttrMerge[
                    _GlobalAttrs[
                        origin_of(
                            id_o._mlir_origin,
                            cls_o._mlir_origin,
                            style_o._mlir_origin,
                            role_o._mlir_origin,
                            title_o._mlir_origin,
                            slot_o._mlir_origin,
                            tabindex_o._mlir_origin,
                            lang_o._mlir_origin,
                            dir_o._mlir_origin,
                            name_o._mlir_origin,
                            value_o._mlir_origin,
                            aria_label_o._mlir_origin,
                            aria_hidden_o._mlir_origin,
                            aria_current_o._mlir_origin,
                            aria_controls_o._mlir_origin,
                            aria_expanded_o._mlir_origin,
                            aria_describedby_o._mlir_origin,
                            aria_labelledby_o._mlir_origin,
                            aria_live_o._mlir_origin,
                        )
                    ],
                    _AnchorAttrs[
                        origin_of(
                            href_o._mlir_origin,
                            target_o._mlir_origin,
                            rel_o._mlir_origin,
                            download_o._mlir_origin,
                        )
                    ],
                ],
                AttrMerge[A0, A1],
            ],
            AttrMerge[A2, _AttrPack[*As]],
        ],
    ] where (
        As.all_conforms_to[Movable]() and As.all_conforms_to[Deinitable]()
    ):
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        comptime US = origin_of(
            href_o._mlir_origin,
            target_o._mlir_origin,
            rel_o._mlir_origin,
            download_o._mlir_origin,
        )
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        var sp = _AnchorAttrs[US].make(href, target, rel, download)
        return OpenTag[
            "a",
            AttrMerge[
                AttrMerge[
                    AttrMerge[_GlobalAttrs[UG], _AnchorAttrs[US]],
                    AttrMerge[A0, A1],
                ],
                AttrMerge[A2, _AttrPack[*As]],
            ],
        ](
            AttrMerge[
                AttrMerge[
                    AttrMerge[_GlobalAttrs[UG], _AnchorAttrs[US]],
                    AttrMerge[A0, A1],
                ],
                AttrMerge[A2, _AttrPack[*As]],
            ](
                AttrMerge[
                    AttrMerge[_GlobalAttrs[UG], _AnchorAttrs[US]],
                    AttrMerge[A0, A1],
                ](
                    AttrMerge[_GlobalAttrs[UG], _AnchorAttrs[US]](g^, sp^),
                    AttrMerge[A0, A1](a0^, a1^),
                ),
                AttrMerge[A2, _AttrPack[*As]](
                    a2^, _AttrPack[*As](Tuple[*As](*extra^))
                ),
            )
        )


struct FormTag(Copyable, ImplicitlyCopyable, Movable, OpenableTag):
    """Typed `<form>` tag with URL-sanitized `action=`, `method=`, `enctype=`, `novalidate=`.
    """

    def __init__(out self):
        pass

    @inline(.always)
    def emit_open[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["<form>"]()

    @inline(.always)
    def emit_close[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["</form>"]()

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable
    ](self, var c0: C0) -> BoundElemNode["form", _NoAttrs, _Children1[C0]]:
        return BoundElemNode["form", _NoAttrs, _Children1[C0]](
            _NoAttrs(), _Children1[C0](c0^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable, C1: Movable & Deinitable
    ](self, var c0: C0, var c1: C1) -> BoundElemNode[
        "form", _NoAttrs, _Children2[C0, C1]
    ]:
        return BoundElemNode["form", _NoAttrs, _Children2[C0, C1]](
            _NoAttrs(), _Children2[C0, C1](c0^, c1^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
    ](self, var c0: C0, var c1: C1, var c2: C2) -> BoundElemNode[
        "form", _NoAttrs, _Children3[C0, C1, C2]
    ]:
        return BoundElemNode["form", _NoAttrs, _Children3[C0, C1, C2]](
            _NoAttrs(), _Children3[C0, C1, C2](c0^, c1^, c2^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
    ](self, var c0: C0, var c1: C1, var c2: C2, var c3: C3) -> BoundElemNode[
        "form", _NoAttrs, _Children4[C0, C1, C2, C3]
    ]:
        return BoundElemNode["form", _NoAttrs, _Children4[C0, C1, C2, C3]](
            _NoAttrs(), _Children4[C0, C1, C2, C3](c0^, c1^, c2^, c3^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
    ](
        self, var c0: C0, var c1: C1, var c2: C2, var c3: C3, var c4: C4
    ) -> BoundElemNode["form", _NoAttrs, _Children5[C0, C1, C2, C3, C4]]:
        return BoundElemNode["form", _NoAttrs, _Children5[C0, C1, C2, C3, C4]](
            _NoAttrs(), _Children5[C0, C1, C2, C3, C4](c0^, c1^, c2^, c3^, c4^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
    ) -> BoundElemNode["form", _NoAttrs, _Children6[C0, C1, C2, C3, C4, C5]]:
        return BoundElemNode[
            "form", _NoAttrs, _Children6[C0, C1, C2, C3, C4, C5]
        ](
            _NoAttrs(),
            _Children6[C0, C1, C2, C3, C4, C5](c0^, c1^, c2^, c3^, c4^, c5^),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
    ) -> BoundElemNode[
        "form", _NoAttrs, _Children7[C0, C1, C2, C3, C4, C5, C6]
    ]:
        return BoundElemNode[
            "form", _NoAttrs, _Children7[C0, C1, C2, C3, C4, C5, C6]
        ](
            _NoAttrs(),
            _Children7[C0, C1, C2, C3, C4, C5, C6](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
    ) -> BoundElemNode[
        "form", _NoAttrs, _Children8[C0, C1, C2, C3, C4, C5, C6, C7]
    ]:
        return BoundElemNode[
            "form", _NoAttrs, _Children8[C0, C1, C2, C3, C4, C5, C6, C7]
        ](
            _NoAttrs(),
            _Children8[C0, C1, C2, C3, C4, C5, C6, C7](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
    ) -> BoundElemNode[
        "form", _NoAttrs, _Children9[C0, C1, C2, C3, C4, C5, C6, C7, C8]
    ]:
        return BoundElemNode[
            "form", _NoAttrs, _Children9[C0, C1, C2, C3, C4, C5, C6, C7, C8]
        ](
            _NoAttrs(),
            _Children9[C0, C1, C2, C3, C4, C5, C6, C7, C8](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
        C9: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
        var c9: C9,
    ) -> BoundElemNode[
        "form", _NoAttrs, _Children10[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9]
    ]:
        return BoundElemNode[
            "form",
            _NoAttrs,
            _Children10[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9],
        ](
            _NoAttrs(),
            _Children10[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^, c9^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
        C9: Movable & Deinitable,
        C10: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
        var c9: C9,
        var c10: C10,
    ) -> BoundElemNode[
        "form",
        _NoAttrs,
        _Children11[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10],
    ]:
        return BoundElemNode[
            "form",
            _NoAttrs,
            _Children11[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10],
        ](
            _NoAttrs(),
            _Children11[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^, c9^, c10^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
        C9: Movable & Deinitable,
        C10: Movable & Deinitable,
        C11: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
        var c9: C9,
        var c10: C10,
        var c11: C11,
    ) -> BoundElemNode[
        "form",
        _NoAttrs,
        _Children12[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10, C11],
    ]:
        return BoundElemNode[
            "form",
            _NoAttrs,
            _Children12[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10, C11],
        ](
            _NoAttrs(),
            _Children12[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10, C11](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^, c9^, c10^, c11^
            ),
        )

    @inline(.always)
    def __getitem__[
        *Cs: AnyType
    ](self, var *children: *Cs) -> BoundElem["form", _NoAttrs, *Cs] where (
        Cs.all_conforms_to[Movable]() and Cs.all_conforms_to[Deinitable]()
    ):
        return BoundElem["form", _NoAttrs, *Cs](
            _NoAttrs(), Tuple[*Cs](*children^)
        )

    @inline(.always)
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
    ](
        self,
        *,
        action: StringSpan[action_o] = StaticString(""),
        method: StringSpan[method_o] = StaticString(""),
        enctype: StringSpan[enctype_o] = StaticString(""),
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
        novalidate: Bool = False,
        hidden: Bool = False,
    ) -> OpenTag[
        "form",
        AttrMerge[
            _GlobalAttrs[
                origin_of(
                    id_o._mlir_origin,
                    cls_o._mlir_origin,
                    style_o._mlir_origin,
                    role_o._mlir_origin,
                    title_o._mlir_origin,
                    slot_o._mlir_origin,
                    tabindex_o._mlir_origin,
                    lang_o._mlir_origin,
                    dir_o._mlir_origin,
                    name_o._mlir_origin,
                    value_o._mlir_origin,
                    aria_label_o._mlir_origin,
                    aria_hidden_o._mlir_origin,
                    aria_current_o._mlir_origin,
                    aria_controls_o._mlir_origin,
                    aria_expanded_o._mlir_origin,
                    aria_describedby_o._mlir_origin,
                    aria_labelledby_o._mlir_origin,
                    aria_live_o._mlir_origin,
                )
            ],
            _FormAttrs[
                origin_of(
                    action_o._mlir_origin,
                    method_o._mlir_origin,
                    enctype_o._mlir_origin,
                )
            ],
        ],
    ]:
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        comptime US = origin_of(
            action_o._mlir_origin, method_o._mlir_origin, enctype_o._mlir_origin
        )
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        var sp = _FormAttrs[US].make(action, method, enctype, novalidate)
        return OpenTag["form", AttrMerge[_GlobalAttrs[UG], _FormAttrs[US]]](
            AttrMerge[_GlobalAttrs[UG], _FormAttrs[US]](g^, sp^)
        )

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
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
    ](
        self,
        var a0: A0,
        *,
        action: StringSpan[action_o] = StaticString(""),
        method: StringSpan[method_o] = StaticString(""),
        enctype: StringSpan[enctype_o] = StaticString(""),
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
        novalidate: Bool = False,
        hidden: Bool = False,
    ) -> OpenTag[
        "form",
        AttrMerge[
            AttrMerge[
                _GlobalAttrs[
                    origin_of(
                        id_o._mlir_origin,
                        cls_o._mlir_origin,
                        style_o._mlir_origin,
                        role_o._mlir_origin,
                        title_o._mlir_origin,
                        slot_o._mlir_origin,
                        tabindex_o._mlir_origin,
                        lang_o._mlir_origin,
                        dir_o._mlir_origin,
                        name_o._mlir_origin,
                        value_o._mlir_origin,
                        aria_label_o._mlir_origin,
                        aria_hidden_o._mlir_origin,
                        aria_current_o._mlir_origin,
                        aria_controls_o._mlir_origin,
                        aria_expanded_o._mlir_origin,
                        aria_describedby_o._mlir_origin,
                        aria_labelledby_o._mlir_origin,
                        aria_live_o._mlir_origin,
                    )
                ],
                _FormAttrs[
                    origin_of(
                        action_o._mlir_origin,
                        method_o._mlir_origin,
                        enctype_o._mlir_origin,
                    )
                ],
            ],
            A0,
        ],
    ]:
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        comptime US = origin_of(
            action_o._mlir_origin, method_o._mlir_origin, enctype_o._mlir_origin
        )
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        var sp = _FormAttrs[US].make(action, method, enctype, novalidate)
        return OpenTag[
            "form", AttrMerge[AttrMerge[_GlobalAttrs[UG], _FormAttrs[US]], A0]
        ](
            AttrMerge[AttrMerge[_GlobalAttrs[UG], _FormAttrs[US]], A0](
                AttrMerge[_GlobalAttrs[UG], _FormAttrs[US]](g^, sp^), a0^
            )
        )

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
        A1: HtmlAttr,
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
    ](
        self,
        var a0: A0,
        var a1: A1,
        *,
        action: StringSpan[action_o] = StaticString(""),
        method: StringSpan[method_o] = StaticString(""),
        enctype: StringSpan[enctype_o] = StaticString(""),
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
        novalidate: Bool = False,
        hidden: Bool = False,
    ) -> OpenTag[
        "form",
        AttrMerge[
            AttrMerge[
                _GlobalAttrs[
                    origin_of(
                        id_o._mlir_origin,
                        cls_o._mlir_origin,
                        style_o._mlir_origin,
                        role_o._mlir_origin,
                        title_o._mlir_origin,
                        slot_o._mlir_origin,
                        tabindex_o._mlir_origin,
                        lang_o._mlir_origin,
                        dir_o._mlir_origin,
                        name_o._mlir_origin,
                        value_o._mlir_origin,
                        aria_label_o._mlir_origin,
                        aria_hidden_o._mlir_origin,
                        aria_current_o._mlir_origin,
                        aria_controls_o._mlir_origin,
                        aria_expanded_o._mlir_origin,
                        aria_describedby_o._mlir_origin,
                        aria_labelledby_o._mlir_origin,
                        aria_live_o._mlir_origin,
                    )
                ],
                _FormAttrs[
                    origin_of(
                        action_o._mlir_origin,
                        method_o._mlir_origin,
                        enctype_o._mlir_origin,
                    )
                ],
            ],
            AttrMerge[A0, A1],
        ],
    ]:
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        comptime US = origin_of(
            action_o._mlir_origin, method_o._mlir_origin, enctype_o._mlir_origin
        )
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        var sp = _FormAttrs[US].make(action, method, enctype, novalidate)
        return OpenTag[
            "form",
            AttrMerge[
                AttrMerge[_GlobalAttrs[UG], _FormAttrs[US]], AttrMerge[A0, A1]
            ],
        ](
            AttrMerge[
                AttrMerge[_GlobalAttrs[UG], _FormAttrs[US]], AttrMerge[A0, A1]
            ](
                AttrMerge[_GlobalAttrs[UG], _FormAttrs[US]](g^, sp^),
                AttrMerge[A0, A1](a0^, a1^),
            )
        )

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
        A1: HtmlAttr,
        A2: HtmlAttr,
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
        var a0: A0,
        var a1: A1,
        var a2: A2,
        var *extra: *As,
        action: StringSpan[action_o] = StaticString(""),
        method: StringSpan[method_o] = StaticString(""),
        enctype: StringSpan[enctype_o] = StaticString(""),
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
        novalidate: Bool = False,
        hidden: Bool = False,
    ) -> OpenTag[
        "form",
        AttrMerge[
            AttrMerge[
                AttrMerge[
                    _GlobalAttrs[
                        origin_of(
                            id_o._mlir_origin,
                            cls_o._mlir_origin,
                            style_o._mlir_origin,
                            role_o._mlir_origin,
                            title_o._mlir_origin,
                            slot_o._mlir_origin,
                            tabindex_o._mlir_origin,
                            lang_o._mlir_origin,
                            dir_o._mlir_origin,
                            name_o._mlir_origin,
                            value_o._mlir_origin,
                            aria_label_o._mlir_origin,
                            aria_hidden_o._mlir_origin,
                            aria_current_o._mlir_origin,
                            aria_controls_o._mlir_origin,
                            aria_expanded_o._mlir_origin,
                            aria_describedby_o._mlir_origin,
                            aria_labelledby_o._mlir_origin,
                            aria_live_o._mlir_origin,
                        )
                    ],
                    _FormAttrs[
                        origin_of(
                            action_o._mlir_origin,
                            method_o._mlir_origin,
                            enctype_o._mlir_origin,
                        )
                    ],
                ],
                AttrMerge[A0, A1],
            ],
            AttrMerge[A2, _AttrPack[*As]],
        ],
    ] where (
        As.all_conforms_to[Movable]() and As.all_conforms_to[Deinitable]()
    ):
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        comptime US = origin_of(
            action_o._mlir_origin, method_o._mlir_origin, enctype_o._mlir_origin
        )
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        var sp = _FormAttrs[US].make(action, method, enctype, novalidate)
        return OpenTag[
            "form",
            AttrMerge[
                AttrMerge[
                    AttrMerge[_GlobalAttrs[UG], _FormAttrs[US]],
                    AttrMerge[A0, A1],
                ],
                AttrMerge[A2, _AttrPack[*As]],
            ],
        ](
            AttrMerge[
                AttrMerge[
                    AttrMerge[_GlobalAttrs[UG], _FormAttrs[US]],
                    AttrMerge[A0, A1],
                ],
                AttrMerge[A2, _AttrPack[*As]],
            ](
                AttrMerge[
                    AttrMerge[_GlobalAttrs[UG], _FormAttrs[US]],
                    AttrMerge[A0, A1],
                ](
                    AttrMerge[_GlobalAttrs[UG], _FormAttrs[US]](g^, sp^),
                    AttrMerge[A0, A1](a0^, a1^),
                ),
                AttrMerge[A2, _AttrPack[*As]](
                    a2^, _AttrPack[*As](Tuple[*As](*extra^))
                ),
            )
        )


struct ButtonTag(Copyable, ImplicitlyCopyable, Movable, OpenableTag):
    """Typed `<button>` tag with `type=`, `disabled=`, URL-sanitized `formaction=`.
    """

    def __init__(out self):
        pass

    @inline(.always)
    def emit_open[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["<button>"]()

    @inline(.always)
    def emit_close[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["</button>"]()

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable
    ](self, var c0: C0) -> BoundElemNode["button", _NoAttrs, _Children1[C0]]:
        return BoundElemNode["button", _NoAttrs, _Children1[C0]](
            _NoAttrs(), _Children1[C0](c0^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable, C1: Movable & Deinitable
    ](self, var c0: C0, var c1: C1) -> BoundElemNode[
        "button", _NoAttrs, _Children2[C0, C1]
    ]:
        return BoundElemNode["button", _NoAttrs, _Children2[C0, C1]](
            _NoAttrs(), _Children2[C0, C1](c0^, c1^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
    ](self, var c0: C0, var c1: C1, var c2: C2) -> BoundElemNode[
        "button", _NoAttrs, _Children3[C0, C1, C2]
    ]:
        return BoundElemNode["button", _NoAttrs, _Children3[C0, C1, C2]](
            _NoAttrs(), _Children3[C0, C1, C2](c0^, c1^, c2^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
    ](self, var c0: C0, var c1: C1, var c2: C2, var c3: C3) -> BoundElemNode[
        "button", _NoAttrs, _Children4[C0, C1, C2, C3]
    ]:
        return BoundElemNode["button", _NoAttrs, _Children4[C0, C1, C2, C3]](
            _NoAttrs(), _Children4[C0, C1, C2, C3](c0^, c1^, c2^, c3^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
    ](
        self, var c0: C0, var c1: C1, var c2: C2, var c3: C3, var c4: C4
    ) -> BoundElemNode["button", _NoAttrs, _Children5[C0, C1, C2, C3, C4]]:
        return BoundElemNode[
            "button", _NoAttrs, _Children5[C0, C1, C2, C3, C4]
        ](_NoAttrs(), _Children5[C0, C1, C2, C3, C4](c0^, c1^, c2^, c3^, c4^))

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
    ) -> BoundElemNode["button", _NoAttrs, _Children6[C0, C1, C2, C3, C4, C5]]:
        return BoundElemNode[
            "button", _NoAttrs, _Children6[C0, C1, C2, C3, C4, C5]
        ](
            _NoAttrs(),
            _Children6[C0, C1, C2, C3, C4, C5](c0^, c1^, c2^, c3^, c4^, c5^),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
    ) -> BoundElemNode[
        "button", _NoAttrs, _Children7[C0, C1, C2, C3, C4, C5, C6]
    ]:
        return BoundElemNode[
            "button", _NoAttrs, _Children7[C0, C1, C2, C3, C4, C5, C6]
        ](
            _NoAttrs(),
            _Children7[C0, C1, C2, C3, C4, C5, C6](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
    ) -> BoundElemNode[
        "button", _NoAttrs, _Children8[C0, C1, C2, C3, C4, C5, C6, C7]
    ]:
        return BoundElemNode[
            "button", _NoAttrs, _Children8[C0, C1, C2, C3, C4, C5, C6, C7]
        ](
            _NoAttrs(),
            _Children8[C0, C1, C2, C3, C4, C5, C6, C7](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
    ) -> BoundElemNode[
        "button", _NoAttrs, _Children9[C0, C1, C2, C3, C4, C5, C6, C7, C8]
    ]:
        return BoundElemNode[
            "button", _NoAttrs, _Children9[C0, C1, C2, C3, C4, C5, C6, C7, C8]
        ](
            _NoAttrs(),
            _Children9[C0, C1, C2, C3, C4, C5, C6, C7, C8](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
        C9: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
        var c9: C9,
    ) -> BoundElemNode[
        "button", _NoAttrs, _Children10[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9]
    ]:
        return BoundElemNode[
            "button",
            _NoAttrs,
            _Children10[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9],
        ](
            _NoAttrs(),
            _Children10[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^, c9^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
        C9: Movable & Deinitable,
        C10: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
        var c9: C9,
        var c10: C10,
    ) -> BoundElemNode[
        "button",
        _NoAttrs,
        _Children11[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10],
    ]:
        return BoundElemNode[
            "button",
            _NoAttrs,
            _Children11[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10],
        ](
            _NoAttrs(),
            _Children11[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^, c9^, c10^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
        C9: Movable & Deinitable,
        C10: Movable & Deinitable,
        C11: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
        var c9: C9,
        var c10: C10,
        var c11: C11,
    ) -> BoundElemNode[
        "button",
        _NoAttrs,
        _Children12[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10, C11],
    ]:
        return BoundElemNode[
            "button",
            _NoAttrs,
            _Children12[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10, C11],
        ](
            _NoAttrs(),
            _Children12[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10, C11](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^, c9^, c10^, c11^
            ),
        )

    @inline(.always)
    def __getitem__[
        *Cs: AnyType
    ](self, var *children: *Cs) -> BoundElem["button", _NoAttrs, *Cs] where (
        Cs.all_conforms_to[Movable]() and Cs.all_conforms_to[Deinitable]()
    ):
        return BoundElem["button", _NoAttrs, *Cs](
            _NoAttrs(), Tuple[*Cs](*children^)
        )

    @inline(.always)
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
    ](
        self,
        *,
        type: StringSpan[type_o] = StaticString(""),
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
        disabled: Bool = False,
        hidden: Bool = False,
    ) -> OpenTag[
        "button",
        AttrMerge[
            _GlobalAttrs[
                origin_of(
                    id_o._mlir_origin,
                    cls_o._mlir_origin,
                    style_o._mlir_origin,
                    role_o._mlir_origin,
                    title_o._mlir_origin,
                    slot_o._mlir_origin,
                    tabindex_o._mlir_origin,
                    lang_o._mlir_origin,
                    dir_o._mlir_origin,
                    name_o._mlir_origin,
                    value_o._mlir_origin,
                    aria_label_o._mlir_origin,
                    aria_hidden_o._mlir_origin,
                    aria_current_o._mlir_origin,
                    aria_controls_o._mlir_origin,
                    aria_expanded_o._mlir_origin,
                    aria_describedby_o._mlir_origin,
                    aria_labelledby_o._mlir_origin,
                    aria_live_o._mlir_origin,
                )
            ],
            _ButtonAttrs[
                origin_of(type_o._mlir_origin, formaction_o._mlir_origin)
            ],
        ],
    ]:
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        comptime US = origin_of(type_o._mlir_origin, formaction_o._mlir_origin)
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        var sp = _ButtonAttrs[US].make(type, formaction, disabled)
        return OpenTag["button", AttrMerge[_GlobalAttrs[UG], _ButtonAttrs[US]]](
            AttrMerge[_GlobalAttrs[UG], _ButtonAttrs[US]](g^, sp^)
        )

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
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
    ](
        self,
        var a0: A0,
        *,
        type: StringSpan[type_o] = StaticString(""),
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
        disabled: Bool = False,
        hidden: Bool = False,
    ) -> OpenTag[
        "button",
        AttrMerge[
            AttrMerge[
                _GlobalAttrs[
                    origin_of(
                        id_o._mlir_origin,
                        cls_o._mlir_origin,
                        style_o._mlir_origin,
                        role_o._mlir_origin,
                        title_o._mlir_origin,
                        slot_o._mlir_origin,
                        tabindex_o._mlir_origin,
                        lang_o._mlir_origin,
                        dir_o._mlir_origin,
                        name_o._mlir_origin,
                        value_o._mlir_origin,
                        aria_label_o._mlir_origin,
                        aria_hidden_o._mlir_origin,
                        aria_current_o._mlir_origin,
                        aria_controls_o._mlir_origin,
                        aria_expanded_o._mlir_origin,
                        aria_describedby_o._mlir_origin,
                        aria_labelledby_o._mlir_origin,
                        aria_live_o._mlir_origin,
                    )
                ],
                _ButtonAttrs[
                    origin_of(type_o._mlir_origin, formaction_o._mlir_origin)
                ],
            ],
            A0,
        ],
    ]:
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        comptime US = origin_of(type_o._mlir_origin, formaction_o._mlir_origin)
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        var sp = _ButtonAttrs[US].make(type, formaction, disabled)
        return OpenTag[
            "button",
            AttrMerge[AttrMerge[_GlobalAttrs[UG], _ButtonAttrs[US]], A0],
        ](
            AttrMerge[AttrMerge[_GlobalAttrs[UG], _ButtonAttrs[US]], A0](
                AttrMerge[_GlobalAttrs[UG], _ButtonAttrs[US]](g^, sp^), a0^
            )
        )

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
        A1: HtmlAttr,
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
    ](
        self,
        var a0: A0,
        var a1: A1,
        *,
        type: StringSpan[type_o] = StaticString(""),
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
        disabled: Bool = False,
        hidden: Bool = False,
    ) -> OpenTag[
        "button",
        AttrMerge[
            AttrMerge[
                _GlobalAttrs[
                    origin_of(
                        id_o._mlir_origin,
                        cls_o._mlir_origin,
                        style_o._mlir_origin,
                        role_o._mlir_origin,
                        title_o._mlir_origin,
                        slot_o._mlir_origin,
                        tabindex_o._mlir_origin,
                        lang_o._mlir_origin,
                        dir_o._mlir_origin,
                        name_o._mlir_origin,
                        value_o._mlir_origin,
                        aria_label_o._mlir_origin,
                        aria_hidden_o._mlir_origin,
                        aria_current_o._mlir_origin,
                        aria_controls_o._mlir_origin,
                        aria_expanded_o._mlir_origin,
                        aria_describedby_o._mlir_origin,
                        aria_labelledby_o._mlir_origin,
                        aria_live_o._mlir_origin,
                    )
                ],
                _ButtonAttrs[
                    origin_of(type_o._mlir_origin, formaction_o._mlir_origin)
                ],
            ],
            AttrMerge[A0, A1],
        ],
    ]:
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        comptime US = origin_of(type_o._mlir_origin, formaction_o._mlir_origin)
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        var sp = _ButtonAttrs[US].make(type, formaction, disabled)
        return OpenTag[
            "button",
            AttrMerge[
                AttrMerge[_GlobalAttrs[UG], _ButtonAttrs[US]], AttrMerge[A0, A1]
            ],
        ](
            AttrMerge[
                AttrMerge[_GlobalAttrs[UG], _ButtonAttrs[US]], AttrMerge[A0, A1]
            ](
                AttrMerge[_GlobalAttrs[UG], _ButtonAttrs[US]](g^, sp^),
                AttrMerge[A0, A1](a0^, a1^),
            )
        )

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
        A1: HtmlAttr,
        A2: HtmlAttr,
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
        var a0: A0,
        var a1: A1,
        var a2: A2,
        var *extra: *As,
        type: StringSpan[type_o] = StaticString(""),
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
        disabled: Bool = False,
        hidden: Bool = False,
    ) -> OpenTag[
        "button",
        AttrMerge[
            AttrMerge[
                AttrMerge[
                    _GlobalAttrs[
                        origin_of(
                            id_o._mlir_origin,
                            cls_o._mlir_origin,
                            style_o._mlir_origin,
                            role_o._mlir_origin,
                            title_o._mlir_origin,
                            slot_o._mlir_origin,
                            tabindex_o._mlir_origin,
                            lang_o._mlir_origin,
                            dir_o._mlir_origin,
                            name_o._mlir_origin,
                            value_o._mlir_origin,
                            aria_label_o._mlir_origin,
                            aria_hidden_o._mlir_origin,
                            aria_current_o._mlir_origin,
                            aria_controls_o._mlir_origin,
                            aria_expanded_o._mlir_origin,
                            aria_describedby_o._mlir_origin,
                            aria_labelledby_o._mlir_origin,
                            aria_live_o._mlir_origin,
                        )
                    ],
                    _ButtonAttrs[
                        origin_of(
                            type_o._mlir_origin, formaction_o._mlir_origin
                        )
                    ],
                ],
                AttrMerge[A0, A1],
            ],
            AttrMerge[A2, _AttrPack[*As]],
        ],
    ] where (
        As.all_conforms_to[Movable]() and As.all_conforms_to[Deinitable]()
    ):
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        comptime US = origin_of(type_o._mlir_origin, formaction_o._mlir_origin)
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        var sp = _ButtonAttrs[US].make(type, formaction, disabled)
        return OpenTag[
            "button",
            AttrMerge[
                AttrMerge[
                    AttrMerge[_GlobalAttrs[UG], _ButtonAttrs[US]],
                    AttrMerge[A0, A1],
                ],
                AttrMerge[A2, _AttrPack[*As]],
            ],
        ](
            AttrMerge[
                AttrMerge[
                    AttrMerge[_GlobalAttrs[UG], _ButtonAttrs[US]],
                    AttrMerge[A0, A1],
                ],
                AttrMerge[A2, _AttrPack[*As]],
            ](
                AttrMerge[
                    AttrMerge[_GlobalAttrs[UG], _ButtonAttrs[US]],
                    AttrMerge[A0, A1],
                ](
                    AttrMerge[_GlobalAttrs[UG], _ButtonAttrs[US]](g^, sp^),
                    AttrMerge[A0, A1](a0^, a1^),
                ),
                AttrMerge[A2, _AttrPack[*As]](
                    a2^, _AttrPack[*As](Tuple[*As](*extra^))
                ),
            )
        )


struct InputTag(Copyable, ImplicitlyCopyable, Movable):
    """Typed HTML5 void `<input>` tag; children are unrepresentable at compile time.
    """

    def __init__(out self):
        pass

    @inline(.always)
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
    ](
        self,
        *,
        type: StringSpan[type_o] = StaticString(""),
        placeholder: StringSpan[placeholder_o] = StaticString(""),
        autocomplete: StringSpan[autocomplete_o] = StaticString(""),
        min: StringSpan[min_o] = StaticString(""),
        max: StringSpan[max_o] = StaticString(""),
        step: StringSpan[step_o] = StaticString(""),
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
        required: Bool = False,
        disabled: Bool = False,
        checked: Bool = False,
        readonly: Bool = False,
        hidden: Bool = False,
    ) -> BoundVoidElem[
        "input",
        AttrMerge[
            _GlobalAttrs[
                origin_of(
                    id_o._mlir_origin,
                    cls_o._mlir_origin,
                    style_o._mlir_origin,
                    role_o._mlir_origin,
                    title_o._mlir_origin,
                    slot_o._mlir_origin,
                    tabindex_o._mlir_origin,
                    lang_o._mlir_origin,
                    dir_o._mlir_origin,
                    name_o._mlir_origin,
                    value_o._mlir_origin,
                    aria_label_o._mlir_origin,
                    aria_hidden_o._mlir_origin,
                    aria_current_o._mlir_origin,
                    aria_controls_o._mlir_origin,
                    aria_expanded_o._mlir_origin,
                    aria_describedby_o._mlir_origin,
                    aria_labelledby_o._mlir_origin,
                    aria_live_o._mlir_origin,
                )
            ],
            _InputAttrs[
                origin_of(
                    type_o._mlir_origin,
                    placeholder_o._mlir_origin,
                    autocomplete_o._mlir_origin,
                    min_o._mlir_origin,
                    max_o._mlir_origin,
                    step_o._mlir_origin,
                )
            ],
        ],
    ]:
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        comptime US = origin_of(
            type_o._mlir_origin,
            placeholder_o._mlir_origin,
            autocomplete_o._mlir_origin,
            min_o._mlir_origin,
            max_o._mlir_origin,
            step_o._mlir_origin,
        )
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        var sp = _InputAttrs[US].make(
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
        return BoundVoidElem[
            "input", AttrMerge[_GlobalAttrs[UG], _InputAttrs[US]]
        ](AttrMerge[_GlobalAttrs[UG], _InputAttrs[US]](g^, sp^))

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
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
    ](
        self,
        var a0: A0,
        *,
        type: StringSpan[type_o] = StaticString(""),
        placeholder: StringSpan[placeholder_o] = StaticString(""),
        autocomplete: StringSpan[autocomplete_o] = StaticString(""),
        min: StringSpan[min_o] = StaticString(""),
        max: StringSpan[max_o] = StaticString(""),
        step: StringSpan[step_o] = StaticString(""),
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
        required: Bool = False,
        disabled: Bool = False,
        checked: Bool = False,
        readonly: Bool = False,
        hidden: Bool = False,
    ) -> BoundVoidElem[
        "input",
        AttrMerge[
            AttrMerge[
                _GlobalAttrs[
                    origin_of(
                        id_o._mlir_origin,
                        cls_o._mlir_origin,
                        style_o._mlir_origin,
                        role_o._mlir_origin,
                        title_o._mlir_origin,
                        slot_o._mlir_origin,
                        tabindex_o._mlir_origin,
                        lang_o._mlir_origin,
                        dir_o._mlir_origin,
                        name_o._mlir_origin,
                        value_o._mlir_origin,
                        aria_label_o._mlir_origin,
                        aria_hidden_o._mlir_origin,
                        aria_current_o._mlir_origin,
                        aria_controls_o._mlir_origin,
                        aria_expanded_o._mlir_origin,
                        aria_describedby_o._mlir_origin,
                        aria_labelledby_o._mlir_origin,
                        aria_live_o._mlir_origin,
                    )
                ],
                _InputAttrs[
                    origin_of(
                        type_o._mlir_origin,
                        placeholder_o._mlir_origin,
                        autocomplete_o._mlir_origin,
                        min_o._mlir_origin,
                        max_o._mlir_origin,
                        step_o._mlir_origin,
                    )
                ],
            ],
            A0,
        ],
    ]:
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        comptime US = origin_of(
            type_o._mlir_origin,
            placeholder_o._mlir_origin,
            autocomplete_o._mlir_origin,
            min_o._mlir_origin,
            max_o._mlir_origin,
            step_o._mlir_origin,
        )
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        var sp = _InputAttrs[US].make(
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
        return BoundVoidElem[
            "input", AttrMerge[AttrMerge[_GlobalAttrs[UG], _InputAttrs[US]], A0]
        ](
            AttrMerge[AttrMerge[_GlobalAttrs[UG], _InputAttrs[US]], A0](
                AttrMerge[_GlobalAttrs[UG], _InputAttrs[US]](g^, sp^), a0^
            )
        )

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
        A1: HtmlAttr,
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
    ](
        self,
        var a0: A0,
        var a1: A1,
        *,
        type: StringSpan[type_o] = StaticString(""),
        placeholder: StringSpan[placeholder_o] = StaticString(""),
        autocomplete: StringSpan[autocomplete_o] = StaticString(""),
        min: StringSpan[min_o] = StaticString(""),
        max: StringSpan[max_o] = StaticString(""),
        step: StringSpan[step_o] = StaticString(""),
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
        required: Bool = False,
        disabled: Bool = False,
        checked: Bool = False,
        readonly: Bool = False,
        hidden: Bool = False,
    ) -> BoundVoidElem[
        "input",
        AttrMerge[
            AttrMerge[
                _GlobalAttrs[
                    origin_of(
                        id_o._mlir_origin,
                        cls_o._mlir_origin,
                        style_o._mlir_origin,
                        role_o._mlir_origin,
                        title_o._mlir_origin,
                        slot_o._mlir_origin,
                        tabindex_o._mlir_origin,
                        lang_o._mlir_origin,
                        dir_o._mlir_origin,
                        name_o._mlir_origin,
                        value_o._mlir_origin,
                        aria_label_o._mlir_origin,
                        aria_hidden_o._mlir_origin,
                        aria_current_o._mlir_origin,
                        aria_controls_o._mlir_origin,
                        aria_expanded_o._mlir_origin,
                        aria_describedby_o._mlir_origin,
                        aria_labelledby_o._mlir_origin,
                        aria_live_o._mlir_origin,
                    )
                ],
                _InputAttrs[
                    origin_of(
                        type_o._mlir_origin,
                        placeholder_o._mlir_origin,
                        autocomplete_o._mlir_origin,
                        min_o._mlir_origin,
                        max_o._mlir_origin,
                        step_o._mlir_origin,
                    )
                ],
            ],
            AttrMerge[A0, A1],
        ],
    ]:
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        comptime US = origin_of(
            type_o._mlir_origin,
            placeholder_o._mlir_origin,
            autocomplete_o._mlir_origin,
            min_o._mlir_origin,
            max_o._mlir_origin,
            step_o._mlir_origin,
        )
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        var sp = _InputAttrs[US].make(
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
        return BoundVoidElem[
            "input",
            AttrMerge[
                AttrMerge[_GlobalAttrs[UG], _InputAttrs[US]], AttrMerge[A0, A1]
            ],
        ](
            AttrMerge[
                AttrMerge[_GlobalAttrs[UG], _InputAttrs[US]], AttrMerge[A0, A1]
            ](
                AttrMerge[_GlobalAttrs[UG], _InputAttrs[US]](g^, sp^),
                AttrMerge[A0, A1](a0^, a1^),
            )
        )

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
        A1: HtmlAttr,
        A2: HtmlAttr,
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
        var a0: A0,
        var a1: A1,
        var a2: A2,
        var *extra: *As,
        type: StringSpan[type_o] = StaticString(""),
        placeholder: StringSpan[placeholder_o] = StaticString(""),
        autocomplete: StringSpan[autocomplete_o] = StaticString(""),
        min: StringSpan[min_o] = StaticString(""),
        max: StringSpan[max_o] = StaticString(""),
        step: StringSpan[step_o] = StaticString(""),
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
        required: Bool = False,
        disabled: Bool = False,
        checked: Bool = False,
        readonly: Bool = False,
        hidden: Bool = False,
    ) -> BoundVoidElem[
        "input",
        AttrMerge[
            AttrMerge[
                AttrMerge[
                    _GlobalAttrs[
                        origin_of(
                            id_o._mlir_origin,
                            cls_o._mlir_origin,
                            style_o._mlir_origin,
                            role_o._mlir_origin,
                            title_o._mlir_origin,
                            slot_o._mlir_origin,
                            tabindex_o._mlir_origin,
                            lang_o._mlir_origin,
                            dir_o._mlir_origin,
                            name_o._mlir_origin,
                            value_o._mlir_origin,
                            aria_label_o._mlir_origin,
                            aria_hidden_o._mlir_origin,
                            aria_current_o._mlir_origin,
                            aria_controls_o._mlir_origin,
                            aria_expanded_o._mlir_origin,
                            aria_describedby_o._mlir_origin,
                            aria_labelledby_o._mlir_origin,
                            aria_live_o._mlir_origin,
                        )
                    ],
                    _InputAttrs[
                        origin_of(
                            type_o._mlir_origin,
                            placeholder_o._mlir_origin,
                            autocomplete_o._mlir_origin,
                            min_o._mlir_origin,
                            max_o._mlir_origin,
                            step_o._mlir_origin,
                        )
                    ],
                ],
                AttrMerge[A0, A1],
            ],
            AttrMerge[A2, _AttrPack[*As]],
        ],
    ] where (
        As.all_conforms_to[Movable]() and As.all_conforms_to[Deinitable]()
    ):
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        comptime US = origin_of(
            type_o._mlir_origin,
            placeholder_o._mlir_origin,
            autocomplete_o._mlir_origin,
            min_o._mlir_origin,
            max_o._mlir_origin,
            step_o._mlir_origin,
        )
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        var sp = _InputAttrs[US].make(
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
        return BoundVoidElem[
            "input",
            AttrMerge[
                AttrMerge[
                    AttrMerge[_GlobalAttrs[UG], _InputAttrs[US]],
                    AttrMerge[A0, A1],
                ],
                AttrMerge[A2, _AttrPack[*As]],
            ],
        ](
            AttrMerge[
                AttrMerge[
                    AttrMerge[_GlobalAttrs[UG], _InputAttrs[US]],
                    AttrMerge[A0, A1],
                ],
                AttrMerge[A2, _AttrPack[*As]],
            ](
                AttrMerge[
                    AttrMerge[_GlobalAttrs[UG], _InputAttrs[US]],
                    AttrMerge[A0, A1],
                ](
                    AttrMerge[_GlobalAttrs[UG], _InputAttrs[US]](g^, sp^),
                    AttrMerge[A0, A1](a0^, a1^),
                ),
                AttrMerge[A2, _AttrPack[*As]](
                    a2^, _AttrPack[*As](Tuple[*As](*extra^))
                ),
            )
        )


struct TextAreaTag(Copyable, ImplicitlyCopyable, Movable):
    """Controlled `<textarea>` tag: requires a single `StringSpan` value and forbids children/`TrustedHtml`.
    """

    def __init__(out self):
        pass

    @inline(.always)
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
    ](
        self,
        value: StringSpan[val_o],
        *,
        rows: StringSpan[rows_o] = StaticString(""),
        cols: StringSpan[cols_o] = StaticString(""),
        placeholder: StringSpan[placeholder_o] = StaticString(""),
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
        required: Bool = False,
        disabled: Bool = False,
        readonly: Bool = False,
        hidden: Bool = False,
    ) -> BoundTextArea[
        AttrMerge[
            _GlobalAttrs[
                origin_of(
                    id_o._mlir_origin,
                    cls_o._mlir_origin,
                    style_o._mlir_origin,
                    role_o._mlir_origin,
                    title_o._mlir_origin,
                    slot_o._mlir_origin,
                    tabindex_o._mlir_origin,
                    lang_o._mlir_origin,
                    dir_o._mlir_origin,
                    name_o._mlir_origin,
                    aria_label_o._mlir_origin,
                    aria_hidden_o._mlir_origin,
                    aria_current_o._mlir_origin,
                    aria_controls_o._mlir_origin,
                    aria_expanded_o._mlir_origin,
                    aria_describedby_o._mlir_origin,
                    aria_labelledby_o._mlir_origin,
                    aria_live_o._mlir_origin,
                    ImmStaticOrigin._mlir_origin,
                )
            ],
            _TextAreaAttrs[
                origin_of(
                    rows_o._mlir_origin,
                    cols_o._mlir_origin,
                    placeholder_o._mlir_origin,
                )
            ],
        ],
        val_o,
    ]:
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
            ImmStaticOrigin._mlir_origin,
        )
        comptime US = origin_of(
            rows_o._mlir_origin, cols_o._mlir_origin, placeholder_o._mlir_origin
        )
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        var sp = _TextAreaAttrs[US].make(
            rows, cols, placeholder, required, disabled, readonly
        )
        return BoundTextArea[
            AttrMerge[_GlobalAttrs[UG], _TextAreaAttrs[US]], val_o
        ](AttrMerge[_GlobalAttrs[UG], _TextAreaAttrs[US]](g^, sp^), value)

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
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
    ](
        self,
        value: StringSpan[val_o],
        var a0: A0,
        *,
        rows: StringSpan[rows_o] = StaticString(""),
        cols: StringSpan[cols_o] = StaticString(""),
        placeholder: StringSpan[placeholder_o] = StaticString(""),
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
        required: Bool = False,
        disabled: Bool = False,
        readonly: Bool = False,
        hidden: Bool = False,
    ) -> BoundTextArea[
        AttrMerge[
            AttrMerge[
                _GlobalAttrs[
                    origin_of(
                        id_o._mlir_origin,
                        cls_o._mlir_origin,
                        style_o._mlir_origin,
                        role_o._mlir_origin,
                        title_o._mlir_origin,
                        slot_o._mlir_origin,
                        tabindex_o._mlir_origin,
                        lang_o._mlir_origin,
                        dir_o._mlir_origin,
                        name_o._mlir_origin,
                        aria_label_o._mlir_origin,
                        aria_hidden_o._mlir_origin,
                        aria_current_o._mlir_origin,
                        aria_controls_o._mlir_origin,
                        aria_expanded_o._mlir_origin,
                        aria_describedby_o._mlir_origin,
                        aria_labelledby_o._mlir_origin,
                        aria_live_o._mlir_origin,
                        ImmStaticOrigin._mlir_origin,
                    )
                ],
                _TextAreaAttrs[
                    origin_of(
                        rows_o._mlir_origin,
                        cols_o._mlir_origin,
                        placeholder_o._mlir_origin,
                    )
                ],
            ],
            A0,
        ],
        val_o,
    ]:
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
            ImmStaticOrigin._mlir_origin,
        )
        comptime US = origin_of(
            rows_o._mlir_origin, cols_o._mlir_origin, placeholder_o._mlir_origin
        )
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        var sp = _TextAreaAttrs[US].make(
            rows, cols, placeholder, required, disabled, readonly
        )
        return BoundTextArea[
            AttrMerge[AttrMerge[_GlobalAttrs[UG], _TextAreaAttrs[US]], A0],
            val_o,
        ](
            AttrMerge[AttrMerge[_GlobalAttrs[UG], _TextAreaAttrs[US]], A0](
                AttrMerge[_GlobalAttrs[UG], _TextAreaAttrs[US]](g^, sp^), a0^
            ),
            value,
        )

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
        A1: HtmlAttr,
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
    ](
        self,
        value: StringSpan[val_o],
        var a0: A0,
        var a1: A1,
        *,
        rows: StringSpan[rows_o] = StaticString(""),
        cols: StringSpan[cols_o] = StaticString(""),
        placeholder: StringSpan[placeholder_o] = StaticString(""),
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
        required: Bool = False,
        disabled: Bool = False,
        readonly: Bool = False,
        hidden: Bool = False,
    ) -> BoundTextArea[
        AttrMerge[
            AttrMerge[
                _GlobalAttrs[
                    origin_of(
                        id_o._mlir_origin,
                        cls_o._mlir_origin,
                        style_o._mlir_origin,
                        role_o._mlir_origin,
                        title_o._mlir_origin,
                        slot_o._mlir_origin,
                        tabindex_o._mlir_origin,
                        lang_o._mlir_origin,
                        dir_o._mlir_origin,
                        name_o._mlir_origin,
                        aria_label_o._mlir_origin,
                        aria_hidden_o._mlir_origin,
                        aria_current_o._mlir_origin,
                        aria_controls_o._mlir_origin,
                        aria_expanded_o._mlir_origin,
                        aria_describedby_o._mlir_origin,
                        aria_labelledby_o._mlir_origin,
                        aria_live_o._mlir_origin,
                        ImmStaticOrigin._mlir_origin,
                    )
                ],
                _TextAreaAttrs[
                    origin_of(
                        rows_o._mlir_origin,
                        cols_o._mlir_origin,
                        placeholder_o._mlir_origin,
                    )
                ],
            ],
            AttrMerge[A0, A1],
        ],
        val_o,
    ]:
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
            ImmStaticOrigin._mlir_origin,
        )
        comptime US = origin_of(
            rows_o._mlir_origin, cols_o._mlir_origin, placeholder_o._mlir_origin
        )
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        var sp = _TextAreaAttrs[US].make(
            rows, cols, placeholder, required, disabled, readonly
        )
        return BoundTextArea[
            AttrMerge[
                AttrMerge[_GlobalAttrs[UG], _TextAreaAttrs[US]],
                AttrMerge[A0, A1],
            ],
            val_o,
        ](
            AttrMerge[
                AttrMerge[_GlobalAttrs[UG], _TextAreaAttrs[US]],
                AttrMerge[A0, A1],
            ](
                AttrMerge[_GlobalAttrs[UG], _TextAreaAttrs[US]](g^, sp^),
                AttrMerge[A0, A1](a0^, a1^),
            ),
            value,
        )

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
        A1: HtmlAttr,
        A2: HtmlAttr,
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
        var a0: A0,
        var a1: A1,
        var a2: A2,
        var *extra: *As,
        rows: StringSpan[rows_o] = StaticString(""),
        cols: StringSpan[cols_o] = StaticString(""),
        placeholder: StringSpan[placeholder_o] = StaticString(""),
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
        required: Bool = False,
        disabled: Bool = False,
        readonly: Bool = False,
        hidden: Bool = False,
    ) -> BoundTextArea[
        AttrMerge[
            AttrMerge[
                AttrMerge[
                    _GlobalAttrs[
                        origin_of(
                            id_o._mlir_origin,
                            cls_o._mlir_origin,
                            style_o._mlir_origin,
                            role_o._mlir_origin,
                            title_o._mlir_origin,
                            slot_o._mlir_origin,
                            tabindex_o._mlir_origin,
                            lang_o._mlir_origin,
                            dir_o._mlir_origin,
                            name_o._mlir_origin,
                            aria_label_o._mlir_origin,
                            aria_hidden_o._mlir_origin,
                            aria_current_o._mlir_origin,
                            aria_controls_o._mlir_origin,
                            aria_expanded_o._mlir_origin,
                            aria_describedby_o._mlir_origin,
                            aria_labelledby_o._mlir_origin,
                            aria_live_o._mlir_origin,
                            ImmStaticOrigin._mlir_origin,
                        )
                    ],
                    _TextAreaAttrs[
                        origin_of(
                            rows_o._mlir_origin,
                            cols_o._mlir_origin,
                            placeholder_o._mlir_origin,
                        )
                    ],
                ],
                AttrMerge[A0, A1],
            ],
            AttrMerge[A2, _AttrPack[*As]],
        ],
        val_o,
    ] where (
        As.all_conforms_to[Movable]() and As.all_conforms_to[Deinitable]()
    ):
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
            ImmStaticOrigin._mlir_origin,
        )
        comptime US = origin_of(
            rows_o._mlir_origin, cols_o._mlir_origin, placeholder_o._mlir_origin
        )
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        var sp = _TextAreaAttrs[US].make(
            rows, cols, placeholder, required, disabled, readonly
        )
        return BoundTextArea[
            AttrMerge[
                AttrMerge[
                    AttrMerge[_GlobalAttrs[UG], _TextAreaAttrs[US]],
                    AttrMerge[A0, A1],
                ],
                AttrMerge[A2, _AttrPack[*As]],
            ],
            val_o,
        ](
            AttrMerge[
                AttrMerge[
                    AttrMerge[_GlobalAttrs[UG], _TextAreaAttrs[US]],
                    AttrMerge[A0, A1],
                ],
                AttrMerge[A2, _AttrPack[*As]],
            ](
                AttrMerge[
                    AttrMerge[_GlobalAttrs[UG], _TextAreaAttrs[US]],
                    AttrMerge[A0, A1],
                ](
                    AttrMerge[_GlobalAttrs[UG], _TextAreaAttrs[US]](g^, sp^),
                    AttrMerge[A0, A1](a0^, a1^),
                ),
                AttrMerge[A2, _AttrPack[*As]](
                    a2^, _AttrPack[*As](Tuple[*As](*extra^))
                ),
            ),
            value,
        )


struct LabelTag(Copyable, ImplicitlyCopyable, Movable, OpenableTag):
    """Typed `<label>` tag with `for_=`."""

    def __init__(out self):
        pass

    @inline(.always)
    def emit_open[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["<label>"]()

    @inline(.always)
    def emit_close[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["</label>"]()

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable
    ](self, var c0: C0) -> BoundElemNode["label", _NoAttrs, _Children1[C0]]:
        return BoundElemNode["label", _NoAttrs, _Children1[C0]](
            _NoAttrs(), _Children1[C0](c0^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable, C1: Movable & Deinitable
    ](self, var c0: C0, var c1: C1) -> BoundElemNode[
        "label", _NoAttrs, _Children2[C0, C1]
    ]:
        return BoundElemNode["label", _NoAttrs, _Children2[C0, C1]](
            _NoAttrs(), _Children2[C0, C1](c0^, c1^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
    ](self, var c0: C0, var c1: C1, var c2: C2) -> BoundElemNode[
        "label", _NoAttrs, _Children3[C0, C1, C2]
    ]:
        return BoundElemNode["label", _NoAttrs, _Children3[C0, C1, C2]](
            _NoAttrs(), _Children3[C0, C1, C2](c0^, c1^, c2^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
    ](self, var c0: C0, var c1: C1, var c2: C2, var c3: C3) -> BoundElemNode[
        "label", _NoAttrs, _Children4[C0, C1, C2, C3]
    ]:
        return BoundElemNode["label", _NoAttrs, _Children4[C0, C1, C2, C3]](
            _NoAttrs(), _Children4[C0, C1, C2, C3](c0^, c1^, c2^, c3^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
    ](
        self, var c0: C0, var c1: C1, var c2: C2, var c3: C3, var c4: C4
    ) -> BoundElemNode["label", _NoAttrs, _Children5[C0, C1, C2, C3, C4]]:
        return BoundElemNode["label", _NoAttrs, _Children5[C0, C1, C2, C3, C4]](
            _NoAttrs(), _Children5[C0, C1, C2, C3, C4](c0^, c1^, c2^, c3^, c4^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
    ) -> BoundElemNode["label", _NoAttrs, _Children6[C0, C1, C2, C3, C4, C5]]:
        return BoundElemNode[
            "label", _NoAttrs, _Children6[C0, C1, C2, C3, C4, C5]
        ](
            _NoAttrs(),
            _Children6[C0, C1, C2, C3, C4, C5](c0^, c1^, c2^, c3^, c4^, c5^),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
    ) -> BoundElemNode[
        "label", _NoAttrs, _Children7[C0, C1, C2, C3, C4, C5, C6]
    ]:
        return BoundElemNode[
            "label", _NoAttrs, _Children7[C0, C1, C2, C3, C4, C5, C6]
        ](
            _NoAttrs(),
            _Children7[C0, C1, C2, C3, C4, C5, C6](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
    ) -> BoundElemNode[
        "label", _NoAttrs, _Children8[C0, C1, C2, C3, C4, C5, C6, C7]
    ]:
        return BoundElemNode[
            "label", _NoAttrs, _Children8[C0, C1, C2, C3, C4, C5, C6, C7]
        ](
            _NoAttrs(),
            _Children8[C0, C1, C2, C3, C4, C5, C6, C7](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
    ) -> BoundElemNode[
        "label", _NoAttrs, _Children9[C0, C1, C2, C3, C4, C5, C6, C7, C8]
    ]:
        return BoundElemNode[
            "label", _NoAttrs, _Children9[C0, C1, C2, C3, C4, C5, C6, C7, C8]
        ](
            _NoAttrs(),
            _Children9[C0, C1, C2, C3, C4, C5, C6, C7, C8](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
        C9: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
        var c9: C9,
    ) -> BoundElemNode[
        "label", _NoAttrs, _Children10[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9]
    ]:
        return BoundElemNode[
            "label",
            _NoAttrs,
            _Children10[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9],
        ](
            _NoAttrs(),
            _Children10[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^, c9^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
        C9: Movable & Deinitable,
        C10: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
        var c9: C9,
        var c10: C10,
    ) -> BoundElemNode[
        "label",
        _NoAttrs,
        _Children11[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10],
    ]:
        return BoundElemNode[
            "label",
            _NoAttrs,
            _Children11[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10],
        ](
            _NoAttrs(),
            _Children11[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^, c9^, c10^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
        C9: Movable & Deinitable,
        C10: Movable & Deinitable,
        C11: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
        var c9: C9,
        var c10: C10,
        var c11: C11,
    ) -> BoundElemNode[
        "label",
        _NoAttrs,
        _Children12[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10, C11],
    ]:
        return BoundElemNode[
            "label",
            _NoAttrs,
            _Children12[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10, C11],
        ](
            _NoAttrs(),
            _Children12[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10, C11](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^, c9^, c10^, c11^
            ),
        )

    @inline(.always)
    def __getitem__[
        *Cs: AnyType
    ](self, var *children: *Cs) -> BoundElem["label", _NoAttrs, *Cs] where (
        Cs.all_conforms_to[Movable]() and Cs.all_conforms_to[Deinitable]()
    ):
        return BoundElem["label", _NoAttrs, *Cs](
            _NoAttrs(), Tuple[*Cs](*children^)
        )

    @inline(.always)
    def __call__[
        for__o: ImmOrigin = ImmStaticOrigin,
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
    ](
        self,
        *,
        for_: StringSpan[for__o] = StaticString(""),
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
        AttrMerge[
            _GlobalAttrs[
                origin_of(
                    id_o._mlir_origin,
                    cls_o._mlir_origin,
                    style_o._mlir_origin,
                    role_o._mlir_origin,
                    title_o._mlir_origin,
                    slot_o._mlir_origin,
                    tabindex_o._mlir_origin,
                    lang_o._mlir_origin,
                    dir_o._mlir_origin,
                    name_o._mlir_origin,
                    value_o._mlir_origin,
                    aria_label_o._mlir_origin,
                    aria_hidden_o._mlir_origin,
                    aria_current_o._mlir_origin,
                    aria_controls_o._mlir_origin,
                    aria_expanded_o._mlir_origin,
                    aria_describedby_o._mlir_origin,
                    aria_labelledby_o._mlir_origin,
                    aria_live_o._mlir_origin,
                )
            ],
            _LabelAttrs[for__o],
        ],
    ]:
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        comptime US = for__o
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        var sp = _LabelAttrs[US](for_)
        return OpenTag["label", AttrMerge[_GlobalAttrs[UG], _LabelAttrs[US]]](
            AttrMerge[_GlobalAttrs[UG], _LabelAttrs[US]](g^, sp^)
        )

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
        for__o: ImmOrigin = ImmStaticOrigin,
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
    ](
        self,
        var a0: A0,
        *,
        for_: StringSpan[for__o] = StaticString(""),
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
        AttrMerge[
            AttrMerge[
                _GlobalAttrs[
                    origin_of(
                        id_o._mlir_origin,
                        cls_o._mlir_origin,
                        style_o._mlir_origin,
                        role_o._mlir_origin,
                        title_o._mlir_origin,
                        slot_o._mlir_origin,
                        tabindex_o._mlir_origin,
                        lang_o._mlir_origin,
                        dir_o._mlir_origin,
                        name_o._mlir_origin,
                        value_o._mlir_origin,
                        aria_label_o._mlir_origin,
                        aria_hidden_o._mlir_origin,
                        aria_current_o._mlir_origin,
                        aria_controls_o._mlir_origin,
                        aria_expanded_o._mlir_origin,
                        aria_describedby_o._mlir_origin,
                        aria_labelledby_o._mlir_origin,
                        aria_live_o._mlir_origin,
                    )
                ],
                _LabelAttrs[for__o],
            ],
            A0,
        ],
    ]:
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        comptime US = for__o
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        var sp = _LabelAttrs[US](for_)
        return OpenTag[
            "label", AttrMerge[AttrMerge[_GlobalAttrs[UG], _LabelAttrs[US]], A0]
        ](
            AttrMerge[AttrMerge[_GlobalAttrs[UG], _LabelAttrs[US]], A0](
                AttrMerge[_GlobalAttrs[UG], _LabelAttrs[US]](g^, sp^), a0^
            )
        )

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
        A1: HtmlAttr,
        for__o: ImmOrigin = ImmStaticOrigin,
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
    ](
        self,
        var a0: A0,
        var a1: A1,
        *,
        for_: StringSpan[for__o] = StaticString(""),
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
        AttrMerge[
            AttrMerge[
                _GlobalAttrs[
                    origin_of(
                        id_o._mlir_origin,
                        cls_o._mlir_origin,
                        style_o._mlir_origin,
                        role_o._mlir_origin,
                        title_o._mlir_origin,
                        slot_o._mlir_origin,
                        tabindex_o._mlir_origin,
                        lang_o._mlir_origin,
                        dir_o._mlir_origin,
                        name_o._mlir_origin,
                        value_o._mlir_origin,
                        aria_label_o._mlir_origin,
                        aria_hidden_o._mlir_origin,
                        aria_current_o._mlir_origin,
                        aria_controls_o._mlir_origin,
                        aria_expanded_o._mlir_origin,
                        aria_describedby_o._mlir_origin,
                        aria_labelledby_o._mlir_origin,
                        aria_live_o._mlir_origin,
                    )
                ],
                _LabelAttrs[for__o],
            ],
            AttrMerge[A0, A1],
        ],
    ]:
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        comptime US = for__o
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        var sp = _LabelAttrs[US](for_)
        return OpenTag[
            "label",
            AttrMerge[
                AttrMerge[_GlobalAttrs[UG], _LabelAttrs[US]], AttrMerge[A0, A1]
            ],
        ](
            AttrMerge[
                AttrMerge[_GlobalAttrs[UG], _LabelAttrs[US]], AttrMerge[A0, A1]
            ](
                AttrMerge[_GlobalAttrs[UG], _LabelAttrs[US]](g^, sp^),
                AttrMerge[A0, A1](a0^, a1^),
            )
        )

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
        A1: HtmlAttr,
        A2: HtmlAttr,
        for__o: ImmOrigin = ImmStaticOrigin,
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
        var a0: A0,
        var a1: A1,
        var a2: A2,
        var *extra: *As,
        for_: StringSpan[for__o] = StaticString(""),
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
        AttrMerge[
            AttrMerge[
                AttrMerge[
                    _GlobalAttrs[
                        origin_of(
                            id_o._mlir_origin,
                            cls_o._mlir_origin,
                            style_o._mlir_origin,
                            role_o._mlir_origin,
                            title_o._mlir_origin,
                            slot_o._mlir_origin,
                            tabindex_o._mlir_origin,
                            lang_o._mlir_origin,
                            dir_o._mlir_origin,
                            name_o._mlir_origin,
                            value_o._mlir_origin,
                            aria_label_o._mlir_origin,
                            aria_hidden_o._mlir_origin,
                            aria_current_o._mlir_origin,
                            aria_controls_o._mlir_origin,
                            aria_expanded_o._mlir_origin,
                            aria_describedby_o._mlir_origin,
                            aria_labelledby_o._mlir_origin,
                            aria_live_o._mlir_origin,
                        )
                    ],
                    _LabelAttrs[for__o],
                ],
                AttrMerge[A0, A1],
            ],
            AttrMerge[A2, _AttrPack[*As]],
        ],
    ] where (
        As.all_conforms_to[Movable]() and As.all_conforms_to[Deinitable]()
    ):
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        comptime US = for__o
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        var sp = _LabelAttrs[US](for_)
        return OpenTag[
            "label",
            AttrMerge[
                AttrMerge[
                    AttrMerge[_GlobalAttrs[UG], _LabelAttrs[US]],
                    AttrMerge[A0, A1],
                ],
                AttrMerge[A2, _AttrPack[*As]],
            ],
        ](
            AttrMerge[
                AttrMerge[
                    AttrMerge[_GlobalAttrs[UG], _LabelAttrs[US]],
                    AttrMerge[A0, A1],
                ],
                AttrMerge[A2, _AttrPack[*As]],
            ](
                AttrMerge[
                    AttrMerge[_GlobalAttrs[UG], _LabelAttrs[US]],
                    AttrMerge[A0, A1],
                ](
                    AttrMerge[_GlobalAttrs[UG], _LabelAttrs[US]](g^, sp^),
                    AttrMerge[A0, A1](a0^, a1^),
                ),
                AttrMerge[A2, _AttrPack[*As]](
                    a2^, _AttrPack[*As](Tuple[*As](*extra^))
                ),
            )
        )


struct SelectTag(Copyable, ImplicitlyCopyable, Movable, OpenableTag):
    """Typed `<select>` tag with `disabled=`, `required=`, `multiple=`."""

    def __init__(out self):
        pass

    @inline(.always)
    def emit_open[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["<select>"]()

    @inline(.always)
    def emit_close[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["</select>"]()

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable
    ](self, var c0: C0) -> BoundElemNode["select", _NoAttrs, _Children1[C0]]:
        return BoundElemNode["select", _NoAttrs, _Children1[C0]](
            _NoAttrs(), _Children1[C0](c0^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable, C1: Movable & Deinitable
    ](self, var c0: C0, var c1: C1) -> BoundElemNode[
        "select", _NoAttrs, _Children2[C0, C1]
    ]:
        return BoundElemNode["select", _NoAttrs, _Children2[C0, C1]](
            _NoAttrs(), _Children2[C0, C1](c0^, c1^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
    ](self, var c0: C0, var c1: C1, var c2: C2) -> BoundElemNode[
        "select", _NoAttrs, _Children3[C0, C1, C2]
    ]:
        return BoundElemNode["select", _NoAttrs, _Children3[C0, C1, C2]](
            _NoAttrs(), _Children3[C0, C1, C2](c0^, c1^, c2^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
    ](self, var c0: C0, var c1: C1, var c2: C2, var c3: C3) -> BoundElemNode[
        "select", _NoAttrs, _Children4[C0, C1, C2, C3]
    ]:
        return BoundElemNode["select", _NoAttrs, _Children4[C0, C1, C2, C3]](
            _NoAttrs(), _Children4[C0, C1, C2, C3](c0^, c1^, c2^, c3^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
    ](
        self, var c0: C0, var c1: C1, var c2: C2, var c3: C3, var c4: C4
    ) -> BoundElemNode["select", _NoAttrs, _Children5[C0, C1, C2, C3, C4]]:
        return BoundElemNode[
            "select", _NoAttrs, _Children5[C0, C1, C2, C3, C4]
        ](_NoAttrs(), _Children5[C0, C1, C2, C3, C4](c0^, c1^, c2^, c3^, c4^))

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
    ) -> BoundElemNode["select", _NoAttrs, _Children6[C0, C1, C2, C3, C4, C5]]:
        return BoundElemNode[
            "select", _NoAttrs, _Children6[C0, C1, C2, C3, C4, C5]
        ](
            _NoAttrs(),
            _Children6[C0, C1, C2, C3, C4, C5](c0^, c1^, c2^, c3^, c4^, c5^),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
    ) -> BoundElemNode[
        "select", _NoAttrs, _Children7[C0, C1, C2, C3, C4, C5, C6]
    ]:
        return BoundElemNode[
            "select", _NoAttrs, _Children7[C0, C1, C2, C3, C4, C5, C6]
        ](
            _NoAttrs(),
            _Children7[C0, C1, C2, C3, C4, C5, C6](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
    ) -> BoundElemNode[
        "select", _NoAttrs, _Children8[C0, C1, C2, C3, C4, C5, C6, C7]
    ]:
        return BoundElemNode[
            "select", _NoAttrs, _Children8[C0, C1, C2, C3, C4, C5, C6, C7]
        ](
            _NoAttrs(),
            _Children8[C0, C1, C2, C3, C4, C5, C6, C7](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
    ) -> BoundElemNode[
        "select", _NoAttrs, _Children9[C0, C1, C2, C3, C4, C5, C6, C7, C8]
    ]:
        return BoundElemNode[
            "select", _NoAttrs, _Children9[C0, C1, C2, C3, C4, C5, C6, C7, C8]
        ](
            _NoAttrs(),
            _Children9[C0, C1, C2, C3, C4, C5, C6, C7, C8](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
        C9: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
        var c9: C9,
    ) -> BoundElemNode[
        "select", _NoAttrs, _Children10[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9]
    ]:
        return BoundElemNode[
            "select",
            _NoAttrs,
            _Children10[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9],
        ](
            _NoAttrs(),
            _Children10[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^, c9^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
        C9: Movable & Deinitable,
        C10: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
        var c9: C9,
        var c10: C10,
    ) -> BoundElemNode[
        "select",
        _NoAttrs,
        _Children11[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10],
    ]:
        return BoundElemNode[
            "select",
            _NoAttrs,
            _Children11[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10],
        ](
            _NoAttrs(),
            _Children11[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^, c9^, c10^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
        C9: Movable & Deinitable,
        C10: Movable & Deinitable,
        C11: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
        var c9: C9,
        var c10: C10,
        var c11: C11,
    ) -> BoundElemNode[
        "select",
        _NoAttrs,
        _Children12[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10, C11],
    ]:
        return BoundElemNode[
            "select",
            _NoAttrs,
            _Children12[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10, C11],
        ](
            _NoAttrs(),
            _Children12[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10, C11](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^, c9^, c10^, c11^
            ),
        )

    @inline(.always)
    def __getitem__[
        *Cs: AnyType
    ](self, var *children: *Cs) -> BoundElem["select", _NoAttrs, *Cs] where (
        Cs.all_conforms_to[Movable]() and Cs.all_conforms_to[Deinitable]()
    ):
        return BoundElem["select", _NoAttrs, *Cs](
            _NoAttrs(), Tuple[*Cs](*children^)
        )

    @inline(.always)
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
    ](
        self,
        *,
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
        disabled: Bool = False,
        required: Bool = False,
        multiple: Bool = False,
        hidden: Bool = False,
    ) -> OpenTag[
        "select",
        AttrMerge[
            _GlobalAttrs[
                origin_of(
                    id_o._mlir_origin,
                    cls_o._mlir_origin,
                    style_o._mlir_origin,
                    role_o._mlir_origin,
                    title_o._mlir_origin,
                    slot_o._mlir_origin,
                    tabindex_o._mlir_origin,
                    lang_o._mlir_origin,
                    dir_o._mlir_origin,
                    name_o._mlir_origin,
                    value_o._mlir_origin,
                    aria_label_o._mlir_origin,
                    aria_hidden_o._mlir_origin,
                    aria_current_o._mlir_origin,
                    aria_controls_o._mlir_origin,
                    aria_expanded_o._mlir_origin,
                    aria_describedby_o._mlir_origin,
                    aria_labelledby_o._mlir_origin,
                    aria_live_o._mlir_origin,
                )
            ],
            _SelectAttrs,
        ],
    ]:
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        var sp = _SelectAttrs(disabled, required, multiple)
        return OpenTag["select", AttrMerge[_GlobalAttrs[UG], _SelectAttrs]](
            AttrMerge[_GlobalAttrs[UG], _SelectAttrs](g^, sp^)
        )

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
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
    ](
        self,
        var a0: A0,
        *,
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
        disabled: Bool = False,
        required: Bool = False,
        multiple: Bool = False,
        hidden: Bool = False,
    ) -> OpenTag[
        "select",
        AttrMerge[
            AttrMerge[
                _GlobalAttrs[
                    origin_of(
                        id_o._mlir_origin,
                        cls_o._mlir_origin,
                        style_o._mlir_origin,
                        role_o._mlir_origin,
                        title_o._mlir_origin,
                        slot_o._mlir_origin,
                        tabindex_o._mlir_origin,
                        lang_o._mlir_origin,
                        dir_o._mlir_origin,
                        name_o._mlir_origin,
                        value_o._mlir_origin,
                        aria_label_o._mlir_origin,
                        aria_hidden_o._mlir_origin,
                        aria_current_o._mlir_origin,
                        aria_controls_o._mlir_origin,
                        aria_expanded_o._mlir_origin,
                        aria_describedby_o._mlir_origin,
                        aria_labelledby_o._mlir_origin,
                        aria_live_o._mlir_origin,
                    )
                ],
                _SelectAttrs,
            ],
            A0,
        ],
    ]:
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        var sp = _SelectAttrs(disabled, required, multiple)
        return OpenTag[
            "select", AttrMerge[AttrMerge[_GlobalAttrs[UG], _SelectAttrs], A0]
        ](
            AttrMerge[AttrMerge[_GlobalAttrs[UG], _SelectAttrs], A0](
                AttrMerge[_GlobalAttrs[UG], _SelectAttrs](g^, sp^), a0^
            )
        )

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
        A1: HtmlAttr,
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
    ](
        self,
        var a0: A0,
        var a1: A1,
        *,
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
        disabled: Bool = False,
        required: Bool = False,
        multiple: Bool = False,
        hidden: Bool = False,
    ) -> OpenTag[
        "select",
        AttrMerge[
            AttrMerge[
                _GlobalAttrs[
                    origin_of(
                        id_o._mlir_origin,
                        cls_o._mlir_origin,
                        style_o._mlir_origin,
                        role_o._mlir_origin,
                        title_o._mlir_origin,
                        slot_o._mlir_origin,
                        tabindex_o._mlir_origin,
                        lang_o._mlir_origin,
                        dir_o._mlir_origin,
                        name_o._mlir_origin,
                        value_o._mlir_origin,
                        aria_label_o._mlir_origin,
                        aria_hidden_o._mlir_origin,
                        aria_current_o._mlir_origin,
                        aria_controls_o._mlir_origin,
                        aria_expanded_o._mlir_origin,
                        aria_describedby_o._mlir_origin,
                        aria_labelledby_o._mlir_origin,
                        aria_live_o._mlir_origin,
                    )
                ],
                _SelectAttrs,
            ],
            AttrMerge[A0, A1],
        ],
    ]:
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        var sp = _SelectAttrs(disabled, required, multiple)
        return OpenTag[
            "select",
            AttrMerge[
                AttrMerge[_GlobalAttrs[UG], _SelectAttrs], AttrMerge[A0, A1]
            ],
        ](
            AttrMerge[
                AttrMerge[_GlobalAttrs[UG], _SelectAttrs], AttrMerge[A0, A1]
            ](
                AttrMerge[_GlobalAttrs[UG], _SelectAttrs](g^, sp^),
                AttrMerge[A0, A1](a0^, a1^),
            )
        )

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
        A1: HtmlAttr,
        A2: HtmlAttr,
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
        var a0: A0,
        var a1: A1,
        var a2: A2,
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
        disabled: Bool = False,
        required: Bool = False,
        multiple: Bool = False,
        hidden: Bool = False,
    ) -> OpenTag[
        "select",
        AttrMerge[
            AttrMerge[
                AttrMerge[
                    _GlobalAttrs[
                        origin_of(
                            id_o._mlir_origin,
                            cls_o._mlir_origin,
                            style_o._mlir_origin,
                            role_o._mlir_origin,
                            title_o._mlir_origin,
                            slot_o._mlir_origin,
                            tabindex_o._mlir_origin,
                            lang_o._mlir_origin,
                            dir_o._mlir_origin,
                            name_o._mlir_origin,
                            value_o._mlir_origin,
                            aria_label_o._mlir_origin,
                            aria_hidden_o._mlir_origin,
                            aria_current_o._mlir_origin,
                            aria_controls_o._mlir_origin,
                            aria_expanded_o._mlir_origin,
                            aria_describedby_o._mlir_origin,
                            aria_labelledby_o._mlir_origin,
                            aria_live_o._mlir_origin,
                        )
                    ],
                    _SelectAttrs,
                ],
                AttrMerge[A0, A1],
            ],
            AttrMerge[A2, _AttrPack[*As]],
        ],
    ] where (
        As.all_conforms_to[Movable]() and As.all_conforms_to[Deinitable]()
    ):
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        var sp = _SelectAttrs(disabled, required, multiple)
        return OpenTag[
            "select",
            AttrMerge[
                AttrMerge[
                    AttrMerge[_GlobalAttrs[UG], _SelectAttrs], AttrMerge[A0, A1]
                ],
                AttrMerge[A2, _AttrPack[*As]],
            ],
        ](
            AttrMerge[
                AttrMerge[
                    AttrMerge[_GlobalAttrs[UG], _SelectAttrs], AttrMerge[A0, A1]
                ],
                AttrMerge[A2, _AttrPack[*As]],
            ](
                AttrMerge[
                    AttrMerge[_GlobalAttrs[UG], _SelectAttrs], AttrMerge[A0, A1]
                ](
                    AttrMerge[_GlobalAttrs[UG], _SelectAttrs](g^, sp^),
                    AttrMerge[A0, A1](a0^, a1^),
                ),
                AttrMerge[A2, _AttrPack[*As]](
                    a2^, _AttrPack[*As](Tuple[*As](*extra^))
                ),
            )
        )


struct OptionTag(Copyable, ImplicitlyCopyable, Movable, OpenableTag):
    """Typed `<option>` tag with `selected=`, `disabled=`."""

    def __init__(out self):
        pass

    @inline(.always)
    def emit_open[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["<option>"]()

    @inline(.always)
    def emit_close[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["</option>"]()

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable
    ](self, var c0: C0) -> BoundElemNode["option", _NoAttrs, _Children1[C0]]:
        return BoundElemNode["option", _NoAttrs, _Children1[C0]](
            _NoAttrs(), _Children1[C0](c0^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable, C1: Movable & Deinitable
    ](self, var c0: C0, var c1: C1) -> BoundElemNode[
        "option", _NoAttrs, _Children2[C0, C1]
    ]:
        return BoundElemNode["option", _NoAttrs, _Children2[C0, C1]](
            _NoAttrs(), _Children2[C0, C1](c0^, c1^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
    ](self, var c0: C0, var c1: C1, var c2: C2) -> BoundElemNode[
        "option", _NoAttrs, _Children3[C0, C1, C2]
    ]:
        return BoundElemNode["option", _NoAttrs, _Children3[C0, C1, C2]](
            _NoAttrs(), _Children3[C0, C1, C2](c0^, c1^, c2^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
    ](self, var c0: C0, var c1: C1, var c2: C2, var c3: C3) -> BoundElemNode[
        "option", _NoAttrs, _Children4[C0, C1, C2, C3]
    ]:
        return BoundElemNode["option", _NoAttrs, _Children4[C0, C1, C2, C3]](
            _NoAttrs(), _Children4[C0, C1, C2, C3](c0^, c1^, c2^, c3^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
    ](
        self, var c0: C0, var c1: C1, var c2: C2, var c3: C3, var c4: C4
    ) -> BoundElemNode["option", _NoAttrs, _Children5[C0, C1, C2, C3, C4]]:
        return BoundElemNode[
            "option", _NoAttrs, _Children5[C0, C1, C2, C3, C4]
        ](_NoAttrs(), _Children5[C0, C1, C2, C3, C4](c0^, c1^, c2^, c3^, c4^))

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
    ) -> BoundElemNode["option", _NoAttrs, _Children6[C0, C1, C2, C3, C4, C5]]:
        return BoundElemNode[
            "option", _NoAttrs, _Children6[C0, C1, C2, C3, C4, C5]
        ](
            _NoAttrs(),
            _Children6[C0, C1, C2, C3, C4, C5](c0^, c1^, c2^, c3^, c4^, c5^),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
    ) -> BoundElemNode[
        "option", _NoAttrs, _Children7[C0, C1, C2, C3, C4, C5, C6]
    ]:
        return BoundElemNode[
            "option", _NoAttrs, _Children7[C0, C1, C2, C3, C4, C5, C6]
        ](
            _NoAttrs(),
            _Children7[C0, C1, C2, C3, C4, C5, C6](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
    ) -> BoundElemNode[
        "option", _NoAttrs, _Children8[C0, C1, C2, C3, C4, C5, C6, C7]
    ]:
        return BoundElemNode[
            "option", _NoAttrs, _Children8[C0, C1, C2, C3, C4, C5, C6, C7]
        ](
            _NoAttrs(),
            _Children8[C0, C1, C2, C3, C4, C5, C6, C7](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
    ) -> BoundElemNode[
        "option", _NoAttrs, _Children9[C0, C1, C2, C3, C4, C5, C6, C7, C8]
    ]:
        return BoundElemNode[
            "option", _NoAttrs, _Children9[C0, C1, C2, C3, C4, C5, C6, C7, C8]
        ](
            _NoAttrs(),
            _Children9[C0, C1, C2, C3, C4, C5, C6, C7, C8](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
        C9: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
        var c9: C9,
    ) -> BoundElemNode[
        "option", _NoAttrs, _Children10[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9]
    ]:
        return BoundElemNode[
            "option",
            _NoAttrs,
            _Children10[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9],
        ](
            _NoAttrs(),
            _Children10[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^, c9^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
        C9: Movable & Deinitable,
        C10: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
        var c9: C9,
        var c10: C10,
    ) -> BoundElemNode[
        "option",
        _NoAttrs,
        _Children11[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10],
    ]:
        return BoundElemNode[
            "option",
            _NoAttrs,
            _Children11[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10],
        ](
            _NoAttrs(),
            _Children11[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^, c9^, c10^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
        C9: Movable & Deinitable,
        C10: Movable & Deinitable,
        C11: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
        var c9: C9,
        var c10: C10,
        var c11: C11,
    ) -> BoundElemNode[
        "option",
        _NoAttrs,
        _Children12[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10, C11],
    ]:
        return BoundElemNode[
            "option",
            _NoAttrs,
            _Children12[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10, C11],
        ](
            _NoAttrs(),
            _Children12[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10, C11](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^, c9^, c10^, c11^
            ),
        )

    @inline(.always)
    def __getitem__[
        *Cs: AnyType
    ](self, var *children: *Cs) -> BoundElem["option", _NoAttrs, *Cs] where (
        Cs.all_conforms_to[Movable]() and Cs.all_conforms_to[Deinitable]()
    ):
        return BoundElem["option", _NoAttrs, *Cs](
            _NoAttrs(), Tuple[*Cs](*children^)
        )

    @inline(.always)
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
    ](
        self,
        *,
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
        selected: Bool = False,
        disabled: Bool = False,
        hidden: Bool = False,
    ) -> OpenTag[
        "option",
        AttrMerge[
            _GlobalAttrs[
                origin_of(
                    id_o._mlir_origin,
                    cls_o._mlir_origin,
                    style_o._mlir_origin,
                    role_o._mlir_origin,
                    title_o._mlir_origin,
                    slot_o._mlir_origin,
                    tabindex_o._mlir_origin,
                    lang_o._mlir_origin,
                    dir_o._mlir_origin,
                    name_o._mlir_origin,
                    value_o._mlir_origin,
                    aria_label_o._mlir_origin,
                    aria_hidden_o._mlir_origin,
                    aria_current_o._mlir_origin,
                    aria_controls_o._mlir_origin,
                    aria_expanded_o._mlir_origin,
                    aria_describedby_o._mlir_origin,
                    aria_labelledby_o._mlir_origin,
                    aria_live_o._mlir_origin,
                )
            ],
            _OptionAttrs,
        ],
    ]:
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        var sp = _OptionAttrs(selected, disabled)
        return OpenTag["option", AttrMerge[_GlobalAttrs[UG], _OptionAttrs]](
            AttrMerge[_GlobalAttrs[UG], _OptionAttrs](g^, sp^)
        )

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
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
    ](
        self,
        var a0: A0,
        *,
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
        selected: Bool = False,
        disabled: Bool = False,
        hidden: Bool = False,
    ) -> OpenTag[
        "option",
        AttrMerge[
            AttrMerge[
                _GlobalAttrs[
                    origin_of(
                        id_o._mlir_origin,
                        cls_o._mlir_origin,
                        style_o._mlir_origin,
                        role_o._mlir_origin,
                        title_o._mlir_origin,
                        slot_o._mlir_origin,
                        tabindex_o._mlir_origin,
                        lang_o._mlir_origin,
                        dir_o._mlir_origin,
                        name_o._mlir_origin,
                        value_o._mlir_origin,
                        aria_label_o._mlir_origin,
                        aria_hidden_o._mlir_origin,
                        aria_current_o._mlir_origin,
                        aria_controls_o._mlir_origin,
                        aria_expanded_o._mlir_origin,
                        aria_describedby_o._mlir_origin,
                        aria_labelledby_o._mlir_origin,
                        aria_live_o._mlir_origin,
                    )
                ],
                _OptionAttrs,
            ],
            A0,
        ],
    ]:
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        var sp = _OptionAttrs(selected, disabled)
        return OpenTag[
            "option", AttrMerge[AttrMerge[_GlobalAttrs[UG], _OptionAttrs], A0]
        ](
            AttrMerge[AttrMerge[_GlobalAttrs[UG], _OptionAttrs], A0](
                AttrMerge[_GlobalAttrs[UG], _OptionAttrs](g^, sp^), a0^
            )
        )

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
        A1: HtmlAttr,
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
    ](
        self,
        var a0: A0,
        var a1: A1,
        *,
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
        selected: Bool = False,
        disabled: Bool = False,
        hidden: Bool = False,
    ) -> OpenTag[
        "option",
        AttrMerge[
            AttrMerge[
                _GlobalAttrs[
                    origin_of(
                        id_o._mlir_origin,
                        cls_o._mlir_origin,
                        style_o._mlir_origin,
                        role_o._mlir_origin,
                        title_o._mlir_origin,
                        slot_o._mlir_origin,
                        tabindex_o._mlir_origin,
                        lang_o._mlir_origin,
                        dir_o._mlir_origin,
                        name_o._mlir_origin,
                        value_o._mlir_origin,
                        aria_label_o._mlir_origin,
                        aria_hidden_o._mlir_origin,
                        aria_current_o._mlir_origin,
                        aria_controls_o._mlir_origin,
                        aria_expanded_o._mlir_origin,
                        aria_describedby_o._mlir_origin,
                        aria_labelledby_o._mlir_origin,
                        aria_live_o._mlir_origin,
                    )
                ],
                _OptionAttrs,
            ],
            AttrMerge[A0, A1],
        ],
    ]:
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        var sp = _OptionAttrs(selected, disabled)
        return OpenTag[
            "option",
            AttrMerge[
                AttrMerge[_GlobalAttrs[UG], _OptionAttrs], AttrMerge[A0, A1]
            ],
        ](
            AttrMerge[
                AttrMerge[_GlobalAttrs[UG], _OptionAttrs], AttrMerge[A0, A1]
            ](
                AttrMerge[_GlobalAttrs[UG], _OptionAttrs](g^, sp^),
                AttrMerge[A0, A1](a0^, a1^),
            )
        )

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
        A1: HtmlAttr,
        A2: HtmlAttr,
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
        var a0: A0,
        var a1: A1,
        var a2: A2,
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
        selected: Bool = False,
        disabled: Bool = False,
        hidden: Bool = False,
    ) -> OpenTag[
        "option",
        AttrMerge[
            AttrMerge[
                AttrMerge[
                    _GlobalAttrs[
                        origin_of(
                            id_o._mlir_origin,
                            cls_o._mlir_origin,
                            style_o._mlir_origin,
                            role_o._mlir_origin,
                            title_o._mlir_origin,
                            slot_o._mlir_origin,
                            tabindex_o._mlir_origin,
                            lang_o._mlir_origin,
                            dir_o._mlir_origin,
                            name_o._mlir_origin,
                            value_o._mlir_origin,
                            aria_label_o._mlir_origin,
                            aria_hidden_o._mlir_origin,
                            aria_current_o._mlir_origin,
                            aria_controls_o._mlir_origin,
                            aria_expanded_o._mlir_origin,
                            aria_describedby_o._mlir_origin,
                            aria_labelledby_o._mlir_origin,
                            aria_live_o._mlir_origin,
                        )
                    ],
                    _OptionAttrs,
                ],
                AttrMerge[A0, A1],
            ],
            AttrMerge[A2, _AttrPack[*As]],
        ],
    ] where (
        As.all_conforms_to[Movable]() and As.all_conforms_to[Deinitable]()
    ):
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        var sp = _OptionAttrs(selected, disabled)
        return OpenTag[
            "option",
            AttrMerge[
                AttrMerge[
                    AttrMerge[_GlobalAttrs[UG], _OptionAttrs], AttrMerge[A0, A1]
                ],
                AttrMerge[A2, _AttrPack[*As]],
            ],
        ](
            AttrMerge[
                AttrMerge[
                    AttrMerge[_GlobalAttrs[UG], _OptionAttrs], AttrMerge[A0, A1]
                ],
                AttrMerge[A2, _AttrPack[*As]],
            ](
                AttrMerge[
                    AttrMerge[_GlobalAttrs[UG], _OptionAttrs], AttrMerge[A0, A1]
                ](
                    AttrMerge[_GlobalAttrs[UG], _OptionAttrs](g^, sp^),
                    AttrMerge[A0, A1](a0^, a1^),
                ),
                AttrMerge[A2, _AttrPack[*As]](
                    a2^, _AttrPack[*As](Tuple[*As](*extra^))
                ),
            )
        )


struct LinkTag(Copyable, ImplicitlyCopyable, Movable):
    """Typed HTML5 void `<link>` tag with URL-sanitized `href=`."""

    def __init__(out self):
        pass

    @inline(.always)
    def __call__[
        rel_o: ImmOrigin = ImmStaticOrigin,
        href_o: ImmOrigin = ImmStaticOrigin,
        as__o: ImmOrigin = ImmStaticOrigin,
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
    ](
        self,
        *,
        rel: StringSpan[rel_o] = StaticString(""),
        href: StringSpan[href_o] = StaticString(""),
        as_: StringSpan[as__o] = StaticString(""),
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
    ) -> BoundVoidElem[
        "link",
        AttrMerge[
            _GlobalAttrs[
                origin_of(
                    id_o._mlir_origin,
                    cls_o._mlir_origin,
                    style_o._mlir_origin,
                    role_o._mlir_origin,
                    title_o._mlir_origin,
                    slot_o._mlir_origin,
                    tabindex_o._mlir_origin,
                    lang_o._mlir_origin,
                    dir_o._mlir_origin,
                    name_o._mlir_origin,
                    value_o._mlir_origin,
                    aria_label_o._mlir_origin,
                    aria_hidden_o._mlir_origin,
                    aria_current_o._mlir_origin,
                    aria_controls_o._mlir_origin,
                    aria_expanded_o._mlir_origin,
                    aria_describedby_o._mlir_origin,
                    aria_labelledby_o._mlir_origin,
                    aria_live_o._mlir_origin,
                )
            ],
            _LinkAttrs[
                origin_of(
                    rel_o._mlir_origin,
                    href_o._mlir_origin,
                    as__o._mlir_origin,
                    type_o._mlir_origin,
                    crossorigin_o._mlir_origin,
                )
            ],
        ],
    ]:
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        comptime US = origin_of(
            rel_o._mlir_origin,
            href_o._mlir_origin,
            as__o._mlir_origin,
            type_o._mlir_origin,
            crossorigin_o._mlir_origin,
        )
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        var sp = _LinkAttrs[US].make(rel, href, as_, type, crossorigin)
        return BoundVoidElem[
            "link", AttrMerge[_GlobalAttrs[UG], _LinkAttrs[US]]
        ](AttrMerge[_GlobalAttrs[UG], _LinkAttrs[US]](g^, sp^))

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
        rel_o: ImmOrigin = ImmStaticOrigin,
        href_o: ImmOrigin = ImmStaticOrigin,
        as__o: ImmOrigin = ImmStaticOrigin,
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
    ](
        self,
        var a0: A0,
        *,
        rel: StringSpan[rel_o] = StaticString(""),
        href: StringSpan[href_o] = StaticString(""),
        as_: StringSpan[as__o] = StaticString(""),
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
    ) -> BoundVoidElem[
        "link",
        AttrMerge[
            AttrMerge[
                _GlobalAttrs[
                    origin_of(
                        id_o._mlir_origin,
                        cls_o._mlir_origin,
                        style_o._mlir_origin,
                        role_o._mlir_origin,
                        title_o._mlir_origin,
                        slot_o._mlir_origin,
                        tabindex_o._mlir_origin,
                        lang_o._mlir_origin,
                        dir_o._mlir_origin,
                        name_o._mlir_origin,
                        value_o._mlir_origin,
                        aria_label_o._mlir_origin,
                        aria_hidden_o._mlir_origin,
                        aria_current_o._mlir_origin,
                        aria_controls_o._mlir_origin,
                        aria_expanded_o._mlir_origin,
                        aria_describedby_o._mlir_origin,
                        aria_labelledby_o._mlir_origin,
                        aria_live_o._mlir_origin,
                    )
                ],
                _LinkAttrs[
                    origin_of(
                        rel_o._mlir_origin,
                        href_o._mlir_origin,
                        as__o._mlir_origin,
                        type_o._mlir_origin,
                        crossorigin_o._mlir_origin,
                    )
                ],
            ],
            A0,
        ],
    ]:
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        comptime US = origin_of(
            rel_o._mlir_origin,
            href_o._mlir_origin,
            as__o._mlir_origin,
            type_o._mlir_origin,
            crossorigin_o._mlir_origin,
        )
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        var sp = _LinkAttrs[US].make(rel, href, as_, type, crossorigin)
        return BoundVoidElem[
            "link", AttrMerge[AttrMerge[_GlobalAttrs[UG], _LinkAttrs[US]], A0]
        ](
            AttrMerge[AttrMerge[_GlobalAttrs[UG], _LinkAttrs[US]], A0](
                AttrMerge[_GlobalAttrs[UG], _LinkAttrs[US]](g^, sp^), a0^
            )
        )

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
        A1: HtmlAttr,
        rel_o: ImmOrigin = ImmStaticOrigin,
        href_o: ImmOrigin = ImmStaticOrigin,
        as__o: ImmOrigin = ImmStaticOrigin,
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
    ](
        self,
        var a0: A0,
        var a1: A1,
        *,
        rel: StringSpan[rel_o] = StaticString(""),
        href: StringSpan[href_o] = StaticString(""),
        as_: StringSpan[as__o] = StaticString(""),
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
    ) -> BoundVoidElem[
        "link",
        AttrMerge[
            AttrMerge[
                _GlobalAttrs[
                    origin_of(
                        id_o._mlir_origin,
                        cls_o._mlir_origin,
                        style_o._mlir_origin,
                        role_o._mlir_origin,
                        title_o._mlir_origin,
                        slot_o._mlir_origin,
                        tabindex_o._mlir_origin,
                        lang_o._mlir_origin,
                        dir_o._mlir_origin,
                        name_o._mlir_origin,
                        value_o._mlir_origin,
                        aria_label_o._mlir_origin,
                        aria_hidden_o._mlir_origin,
                        aria_current_o._mlir_origin,
                        aria_controls_o._mlir_origin,
                        aria_expanded_o._mlir_origin,
                        aria_describedby_o._mlir_origin,
                        aria_labelledby_o._mlir_origin,
                        aria_live_o._mlir_origin,
                    )
                ],
                _LinkAttrs[
                    origin_of(
                        rel_o._mlir_origin,
                        href_o._mlir_origin,
                        as__o._mlir_origin,
                        type_o._mlir_origin,
                        crossorigin_o._mlir_origin,
                    )
                ],
            ],
            AttrMerge[A0, A1],
        ],
    ]:
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        comptime US = origin_of(
            rel_o._mlir_origin,
            href_o._mlir_origin,
            as__o._mlir_origin,
            type_o._mlir_origin,
            crossorigin_o._mlir_origin,
        )
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        var sp = _LinkAttrs[US].make(rel, href, as_, type, crossorigin)
        return BoundVoidElem[
            "link",
            AttrMerge[
                AttrMerge[_GlobalAttrs[UG], _LinkAttrs[US]], AttrMerge[A0, A1]
            ],
        ](
            AttrMerge[
                AttrMerge[_GlobalAttrs[UG], _LinkAttrs[US]], AttrMerge[A0, A1]
            ](
                AttrMerge[_GlobalAttrs[UG], _LinkAttrs[US]](g^, sp^),
                AttrMerge[A0, A1](a0^, a1^),
            )
        )

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
        A1: HtmlAttr,
        A2: HtmlAttr,
        rel_o: ImmOrigin = ImmStaticOrigin,
        href_o: ImmOrigin = ImmStaticOrigin,
        as__o: ImmOrigin = ImmStaticOrigin,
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
        var a0: A0,
        var a1: A1,
        var a2: A2,
        var *extra: *As,
        rel: StringSpan[rel_o] = StaticString(""),
        href: StringSpan[href_o] = StaticString(""),
        as_: StringSpan[as__o] = StaticString(""),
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
    ) -> BoundVoidElem[
        "link",
        AttrMerge[
            AttrMerge[
                AttrMerge[
                    _GlobalAttrs[
                        origin_of(
                            id_o._mlir_origin,
                            cls_o._mlir_origin,
                            style_o._mlir_origin,
                            role_o._mlir_origin,
                            title_o._mlir_origin,
                            slot_o._mlir_origin,
                            tabindex_o._mlir_origin,
                            lang_o._mlir_origin,
                            dir_o._mlir_origin,
                            name_o._mlir_origin,
                            value_o._mlir_origin,
                            aria_label_o._mlir_origin,
                            aria_hidden_o._mlir_origin,
                            aria_current_o._mlir_origin,
                            aria_controls_o._mlir_origin,
                            aria_expanded_o._mlir_origin,
                            aria_describedby_o._mlir_origin,
                            aria_labelledby_o._mlir_origin,
                            aria_live_o._mlir_origin,
                        )
                    ],
                    _LinkAttrs[
                        origin_of(
                            rel_o._mlir_origin,
                            href_o._mlir_origin,
                            as__o._mlir_origin,
                            type_o._mlir_origin,
                            crossorigin_o._mlir_origin,
                        )
                    ],
                ],
                AttrMerge[A0, A1],
            ],
            AttrMerge[A2, _AttrPack[*As]],
        ],
    ] where (
        As.all_conforms_to[Movable]() and As.all_conforms_to[Deinitable]()
    ):
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        comptime US = origin_of(
            rel_o._mlir_origin,
            href_o._mlir_origin,
            as__o._mlir_origin,
            type_o._mlir_origin,
            crossorigin_o._mlir_origin,
        )
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        var sp = _LinkAttrs[US].make(rel, href, as_, type, crossorigin)
        return BoundVoidElem[
            "link",
            AttrMerge[
                AttrMerge[
                    AttrMerge[_GlobalAttrs[UG], _LinkAttrs[US]],
                    AttrMerge[A0, A1],
                ],
                AttrMerge[A2, _AttrPack[*As]],
            ],
        ](
            AttrMerge[
                AttrMerge[
                    AttrMerge[_GlobalAttrs[UG], _LinkAttrs[US]],
                    AttrMerge[A0, A1],
                ],
                AttrMerge[A2, _AttrPack[*As]],
            ](
                AttrMerge[
                    AttrMerge[_GlobalAttrs[UG], _LinkAttrs[US]],
                    AttrMerge[A0, A1],
                ](
                    AttrMerge[_GlobalAttrs[UG], _LinkAttrs[US]](g^, sp^),
                    AttrMerge[A0, A1](a0^, a1^),
                ),
                AttrMerge[A2, _AttrPack[*As]](
                    a2^, _AttrPack[*As](Tuple[*As](*extra^))
                ),
            )
        )


struct MetaTag(Copyable, ImplicitlyCopyable, Movable):
    """Typed HTML5 void `<meta>` tag with `charset=`, `content=`, `property=`.
    """

    def __init__(out self):
        pass

    @inline(.always)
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
    ](
        self,
        *,
        charset: StringSpan[charset_o] = StaticString(""),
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
    ) -> BoundVoidElem[
        "meta",
        AttrMerge[
            _GlobalAttrs[
                origin_of(
                    id_o._mlir_origin,
                    cls_o._mlir_origin,
                    style_o._mlir_origin,
                    role_o._mlir_origin,
                    title_o._mlir_origin,
                    slot_o._mlir_origin,
                    tabindex_o._mlir_origin,
                    lang_o._mlir_origin,
                    dir_o._mlir_origin,
                    name_o._mlir_origin,
                    value_o._mlir_origin,
                    aria_label_o._mlir_origin,
                    aria_hidden_o._mlir_origin,
                    aria_current_o._mlir_origin,
                    aria_controls_o._mlir_origin,
                    aria_expanded_o._mlir_origin,
                    aria_describedby_o._mlir_origin,
                    aria_labelledby_o._mlir_origin,
                    aria_live_o._mlir_origin,
                )
            ],
            _MetaAttrs[
                origin_of(
                    charset_o._mlir_origin,
                    content_o._mlir_origin,
                    property_o._mlir_origin,
                )
            ],
        ],
    ]:
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        comptime US = origin_of(
            charset_o._mlir_origin,
            content_o._mlir_origin,
            property_o._mlir_origin,
        )
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        var sp = _MetaAttrs[US].make(charset, content, property)
        return BoundVoidElem[
            "meta", AttrMerge[_GlobalAttrs[UG], _MetaAttrs[US]]
        ](AttrMerge[_GlobalAttrs[UG], _MetaAttrs[US]](g^, sp^))

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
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
    ](
        self,
        var a0: A0,
        *,
        charset: StringSpan[charset_o] = StaticString(""),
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
    ) -> BoundVoidElem[
        "meta",
        AttrMerge[
            AttrMerge[
                _GlobalAttrs[
                    origin_of(
                        id_o._mlir_origin,
                        cls_o._mlir_origin,
                        style_o._mlir_origin,
                        role_o._mlir_origin,
                        title_o._mlir_origin,
                        slot_o._mlir_origin,
                        tabindex_o._mlir_origin,
                        lang_o._mlir_origin,
                        dir_o._mlir_origin,
                        name_o._mlir_origin,
                        value_o._mlir_origin,
                        aria_label_o._mlir_origin,
                        aria_hidden_o._mlir_origin,
                        aria_current_o._mlir_origin,
                        aria_controls_o._mlir_origin,
                        aria_expanded_o._mlir_origin,
                        aria_describedby_o._mlir_origin,
                        aria_labelledby_o._mlir_origin,
                        aria_live_o._mlir_origin,
                    )
                ],
                _MetaAttrs[
                    origin_of(
                        charset_o._mlir_origin,
                        content_o._mlir_origin,
                        property_o._mlir_origin,
                    )
                ],
            ],
            A0,
        ],
    ]:
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        comptime US = origin_of(
            charset_o._mlir_origin,
            content_o._mlir_origin,
            property_o._mlir_origin,
        )
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        var sp = _MetaAttrs[US].make(charset, content, property)
        return BoundVoidElem[
            "meta", AttrMerge[AttrMerge[_GlobalAttrs[UG], _MetaAttrs[US]], A0]
        ](
            AttrMerge[AttrMerge[_GlobalAttrs[UG], _MetaAttrs[US]], A0](
                AttrMerge[_GlobalAttrs[UG], _MetaAttrs[US]](g^, sp^), a0^
            )
        )

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
        A1: HtmlAttr,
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
    ](
        self,
        var a0: A0,
        var a1: A1,
        *,
        charset: StringSpan[charset_o] = StaticString(""),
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
    ) -> BoundVoidElem[
        "meta",
        AttrMerge[
            AttrMerge[
                _GlobalAttrs[
                    origin_of(
                        id_o._mlir_origin,
                        cls_o._mlir_origin,
                        style_o._mlir_origin,
                        role_o._mlir_origin,
                        title_o._mlir_origin,
                        slot_o._mlir_origin,
                        tabindex_o._mlir_origin,
                        lang_o._mlir_origin,
                        dir_o._mlir_origin,
                        name_o._mlir_origin,
                        value_o._mlir_origin,
                        aria_label_o._mlir_origin,
                        aria_hidden_o._mlir_origin,
                        aria_current_o._mlir_origin,
                        aria_controls_o._mlir_origin,
                        aria_expanded_o._mlir_origin,
                        aria_describedby_o._mlir_origin,
                        aria_labelledby_o._mlir_origin,
                        aria_live_o._mlir_origin,
                    )
                ],
                _MetaAttrs[
                    origin_of(
                        charset_o._mlir_origin,
                        content_o._mlir_origin,
                        property_o._mlir_origin,
                    )
                ],
            ],
            AttrMerge[A0, A1],
        ],
    ]:
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        comptime US = origin_of(
            charset_o._mlir_origin,
            content_o._mlir_origin,
            property_o._mlir_origin,
        )
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        var sp = _MetaAttrs[US].make(charset, content, property)
        return BoundVoidElem[
            "meta",
            AttrMerge[
                AttrMerge[_GlobalAttrs[UG], _MetaAttrs[US]], AttrMerge[A0, A1]
            ],
        ](
            AttrMerge[
                AttrMerge[_GlobalAttrs[UG], _MetaAttrs[US]], AttrMerge[A0, A1]
            ](
                AttrMerge[_GlobalAttrs[UG], _MetaAttrs[US]](g^, sp^),
                AttrMerge[A0, A1](a0^, a1^),
            )
        )

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
        A1: HtmlAttr,
        A2: HtmlAttr,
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
        var a0: A0,
        var a1: A1,
        var a2: A2,
        var *extra: *As,
        charset: StringSpan[charset_o] = StaticString(""),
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
    ) -> BoundVoidElem[
        "meta",
        AttrMerge[
            AttrMerge[
                AttrMerge[
                    _GlobalAttrs[
                        origin_of(
                            id_o._mlir_origin,
                            cls_o._mlir_origin,
                            style_o._mlir_origin,
                            role_o._mlir_origin,
                            title_o._mlir_origin,
                            slot_o._mlir_origin,
                            tabindex_o._mlir_origin,
                            lang_o._mlir_origin,
                            dir_o._mlir_origin,
                            name_o._mlir_origin,
                            value_o._mlir_origin,
                            aria_label_o._mlir_origin,
                            aria_hidden_o._mlir_origin,
                            aria_current_o._mlir_origin,
                            aria_controls_o._mlir_origin,
                            aria_expanded_o._mlir_origin,
                            aria_describedby_o._mlir_origin,
                            aria_labelledby_o._mlir_origin,
                            aria_live_o._mlir_origin,
                        )
                    ],
                    _MetaAttrs[
                        origin_of(
                            charset_o._mlir_origin,
                            content_o._mlir_origin,
                            property_o._mlir_origin,
                        )
                    ],
                ],
                AttrMerge[A0, A1],
            ],
            AttrMerge[A2, _AttrPack[*As]],
        ],
    ] where (
        As.all_conforms_to[Movable]() and As.all_conforms_to[Deinitable]()
    ):
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        comptime US = origin_of(
            charset_o._mlir_origin,
            content_o._mlir_origin,
            property_o._mlir_origin,
        )
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        var sp = _MetaAttrs[US].make(charset, content, property)
        return BoundVoidElem[
            "meta",
            AttrMerge[
                AttrMerge[
                    AttrMerge[_GlobalAttrs[UG], _MetaAttrs[US]],
                    AttrMerge[A0, A1],
                ],
                AttrMerge[A2, _AttrPack[*As]],
            ],
        ](
            AttrMerge[
                AttrMerge[
                    AttrMerge[_GlobalAttrs[UG], _MetaAttrs[US]],
                    AttrMerge[A0, A1],
                ],
                AttrMerge[A2, _AttrPack[*As]],
            ](
                AttrMerge[
                    AttrMerge[_GlobalAttrs[UG], _MetaAttrs[US]],
                    AttrMerge[A0, A1],
                ](
                    AttrMerge[_GlobalAttrs[UG], _MetaAttrs[US]](g^, sp^),
                    AttrMerge[A0, A1](a0^, a1^),
                ),
                AttrMerge[A2, _AttrPack[*As]](
                    a2^, _AttrPack[*As](Tuple[*As](*extra^))
                ),
            )
        )


struct ImgTag(Copyable, ImplicitlyCopyable, Movable):
    """Typed HTML5 void `<img>` tag with URL-sanitized `src=`."""

    def __init__(out self):
        pass

    @inline(.always)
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
    ](
        self,
        *,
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
    ) -> BoundVoidElem[
        "img",
        AttrMerge[
            _GlobalAttrs[
                origin_of(
                    id_o._mlir_origin,
                    cls_o._mlir_origin,
                    style_o._mlir_origin,
                    role_o._mlir_origin,
                    title_o._mlir_origin,
                    slot_o._mlir_origin,
                    tabindex_o._mlir_origin,
                    lang_o._mlir_origin,
                    dir_o._mlir_origin,
                    name_o._mlir_origin,
                    value_o._mlir_origin,
                    aria_label_o._mlir_origin,
                    aria_hidden_o._mlir_origin,
                    aria_current_o._mlir_origin,
                    aria_controls_o._mlir_origin,
                    aria_expanded_o._mlir_origin,
                    aria_describedby_o._mlir_origin,
                    aria_labelledby_o._mlir_origin,
                    aria_live_o._mlir_origin,
                )
            ],
            _ImgAttrs[
                origin_of(
                    src_o._mlir_origin,
                    alt_o._mlir_origin,
                    width_o._mlir_origin,
                    height_o._mlir_origin,
                    loading_o._mlir_origin,
                )
            ],
        ],
    ]:
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        comptime US = origin_of(
            src_o._mlir_origin,
            alt_o._mlir_origin,
            width_o._mlir_origin,
            height_o._mlir_origin,
            loading_o._mlir_origin,
        )
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        var sp = _ImgAttrs[US].make(src, alt, width, height, loading)
        return BoundVoidElem["img", AttrMerge[_GlobalAttrs[UG], _ImgAttrs[US]]](
            AttrMerge[_GlobalAttrs[UG], _ImgAttrs[US]](g^, sp^)
        )

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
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
    ](
        self,
        var a0: A0,
        *,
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
    ) -> BoundVoidElem[
        "img",
        AttrMerge[
            AttrMerge[
                _GlobalAttrs[
                    origin_of(
                        id_o._mlir_origin,
                        cls_o._mlir_origin,
                        style_o._mlir_origin,
                        role_o._mlir_origin,
                        title_o._mlir_origin,
                        slot_o._mlir_origin,
                        tabindex_o._mlir_origin,
                        lang_o._mlir_origin,
                        dir_o._mlir_origin,
                        name_o._mlir_origin,
                        value_o._mlir_origin,
                        aria_label_o._mlir_origin,
                        aria_hidden_o._mlir_origin,
                        aria_current_o._mlir_origin,
                        aria_controls_o._mlir_origin,
                        aria_expanded_o._mlir_origin,
                        aria_describedby_o._mlir_origin,
                        aria_labelledby_o._mlir_origin,
                        aria_live_o._mlir_origin,
                    )
                ],
                _ImgAttrs[
                    origin_of(
                        src_o._mlir_origin,
                        alt_o._mlir_origin,
                        width_o._mlir_origin,
                        height_o._mlir_origin,
                        loading_o._mlir_origin,
                    )
                ],
            ],
            A0,
        ],
    ]:
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        comptime US = origin_of(
            src_o._mlir_origin,
            alt_o._mlir_origin,
            width_o._mlir_origin,
            height_o._mlir_origin,
            loading_o._mlir_origin,
        )
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        var sp = _ImgAttrs[US].make(src, alt, width, height, loading)
        return BoundVoidElem[
            "img", AttrMerge[AttrMerge[_GlobalAttrs[UG], _ImgAttrs[US]], A0]
        ](
            AttrMerge[AttrMerge[_GlobalAttrs[UG], _ImgAttrs[US]], A0](
                AttrMerge[_GlobalAttrs[UG], _ImgAttrs[US]](g^, sp^), a0^
            )
        )

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
        A1: HtmlAttr,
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
    ](
        self,
        var a0: A0,
        var a1: A1,
        *,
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
    ) -> BoundVoidElem[
        "img",
        AttrMerge[
            AttrMerge[
                _GlobalAttrs[
                    origin_of(
                        id_o._mlir_origin,
                        cls_o._mlir_origin,
                        style_o._mlir_origin,
                        role_o._mlir_origin,
                        title_o._mlir_origin,
                        slot_o._mlir_origin,
                        tabindex_o._mlir_origin,
                        lang_o._mlir_origin,
                        dir_o._mlir_origin,
                        name_o._mlir_origin,
                        value_o._mlir_origin,
                        aria_label_o._mlir_origin,
                        aria_hidden_o._mlir_origin,
                        aria_current_o._mlir_origin,
                        aria_controls_o._mlir_origin,
                        aria_expanded_o._mlir_origin,
                        aria_describedby_o._mlir_origin,
                        aria_labelledby_o._mlir_origin,
                        aria_live_o._mlir_origin,
                    )
                ],
                _ImgAttrs[
                    origin_of(
                        src_o._mlir_origin,
                        alt_o._mlir_origin,
                        width_o._mlir_origin,
                        height_o._mlir_origin,
                        loading_o._mlir_origin,
                    )
                ],
            ],
            AttrMerge[A0, A1],
        ],
    ]:
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        comptime US = origin_of(
            src_o._mlir_origin,
            alt_o._mlir_origin,
            width_o._mlir_origin,
            height_o._mlir_origin,
            loading_o._mlir_origin,
        )
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        var sp = _ImgAttrs[US].make(src, alt, width, height, loading)
        return BoundVoidElem[
            "img",
            AttrMerge[
                AttrMerge[_GlobalAttrs[UG], _ImgAttrs[US]], AttrMerge[A0, A1]
            ],
        ](
            AttrMerge[
                AttrMerge[_GlobalAttrs[UG], _ImgAttrs[US]], AttrMerge[A0, A1]
            ](
                AttrMerge[_GlobalAttrs[UG], _ImgAttrs[US]](g^, sp^),
                AttrMerge[A0, A1](a0^, a1^),
            )
        )

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
        A1: HtmlAttr,
        A2: HtmlAttr,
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
        var a0: A0,
        var a1: A1,
        var a2: A2,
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
    ) -> BoundVoidElem[
        "img",
        AttrMerge[
            AttrMerge[
                AttrMerge[
                    _GlobalAttrs[
                        origin_of(
                            id_o._mlir_origin,
                            cls_o._mlir_origin,
                            style_o._mlir_origin,
                            role_o._mlir_origin,
                            title_o._mlir_origin,
                            slot_o._mlir_origin,
                            tabindex_o._mlir_origin,
                            lang_o._mlir_origin,
                            dir_o._mlir_origin,
                            name_o._mlir_origin,
                            value_o._mlir_origin,
                            aria_label_o._mlir_origin,
                            aria_hidden_o._mlir_origin,
                            aria_current_o._mlir_origin,
                            aria_controls_o._mlir_origin,
                            aria_expanded_o._mlir_origin,
                            aria_describedby_o._mlir_origin,
                            aria_labelledby_o._mlir_origin,
                            aria_live_o._mlir_origin,
                        )
                    ],
                    _ImgAttrs[
                        origin_of(
                            src_o._mlir_origin,
                            alt_o._mlir_origin,
                            width_o._mlir_origin,
                            height_o._mlir_origin,
                            loading_o._mlir_origin,
                        )
                    ],
                ],
                AttrMerge[A0, A1],
            ],
            AttrMerge[A2, _AttrPack[*As]],
        ],
    ] where (
        As.all_conforms_to[Movable]() and As.all_conforms_to[Deinitable]()
    ):
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        comptime US = origin_of(
            src_o._mlir_origin,
            alt_o._mlir_origin,
            width_o._mlir_origin,
            height_o._mlir_origin,
            loading_o._mlir_origin,
        )
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        var sp = _ImgAttrs[US].make(src, alt, width, height, loading)
        return BoundVoidElem[
            "img",
            AttrMerge[
                AttrMerge[
                    AttrMerge[_GlobalAttrs[UG], _ImgAttrs[US]],
                    AttrMerge[A0, A1],
                ],
                AttrMerge[A2, _AttrPack[*As]],
            ],
        ](
            AttrMerge[
                AttrMerge[
                    AttrMerge[_GlobalAttrs[UG], _ImgAttrs[US]],
                    AttrMerge[A0, A1],
                ],
                AttrMerge[A2, _AttrPack[*As]],
            ](
                AttrMerge[
                    AttrMerge[_GlobalAttrs[UG], _ImgAttrs[US]],
                    AttrMerge[A0, A1],
                ](
                    AttrMerge[_GlobalAttrs[UG], _ImgAttrs[US]](g^, sp^),
                    AttrMerge[A0, A1](a0^, a1^),
                ),
                AttrMerge[A2, _AttrPack[*As]](
                    a2^, _AttrPack[*As](Tuple[*As](*extra^))
                ),
            )
        )


struct TimeTag(Copyable, ImplicitlyCopyable, Movable, OpenableTag):
    """Typed `<time>` tag with `datetime=`."""

    def __init__(out self):
        pass

    @inline(.always)
    def emit_open[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["<time>"]()

    @inline(.always)
    def emit_close[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["</time>"]()

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable
    ](self, var c0: C0) -> BoundElemNode["time", _NoAttrs, _Children1[C0]]:
        return BoundElemNode["time", _NoAttrs, _Children1[C0]](
            _NoAttrs(), _Children1[C0](c0^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable, C1: Movable & Deinitable
    ](self, var c0: C0, var c1: C1) -> BoundElemNode[
        "time", _NoAttrs, _Children2[C0, C1]
    ]:
        return BoundElemNode["time", _NoAttrs, _Children2[C0, C1]](
            _NoAttrs(), _Children2[C0, C1](c0^, c1^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
    ](self, var c0: C0, var c1: C1, var c2: C2) -> BoundElemNode[
        "time", _NoAttrs, _Children3[C0, C1, C2]
    ]:
        return BoundElemNode["time", _NoAttrs, _Children3[C0, C1, C2]](
            _NoAttrs(), _Children3[C0, C1, C2](c0^, c1^, c2^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
    ](self, var c0: C0, var c1: C1, var c2: C2, var c3: C3) -> BoundElemNode[
        "time", _NoAttrs, _Children4[C0, C1, C2, C3]
    ]:
        return BoundElemNode["time", _NoAttrs, _Children4[C0, C1, C2, C3]](
            _NoAttrs(), _Children4[C0, C1, C2, C3](c0^, c1^, c2^, c3^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
    ](
        self, var c0: C0, var c1: C1, var c2: C2, var c3: C3, var c4: C4
    ) -> BoundElemNode["time", _NoAttrs, _Children5[C0, C1, C2, C3, C4]]:
        return BoundElemNode["time", _NoAttrs, _Children5[C0, C1, C2, C3, C4]](
            _NoAttrs(), _Children5[C0, C1, C2, C3, C4](c0^, c1^, c2^, c3^, c4^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
    ) -> BoundElemNode["time", _NoAttrs, _Children6[C0, C1, C2, C3, C4, C5]]:
        return BoundElemNode[
            "time", _NoAttrs, _Children6[C0, C1, C2, C3, C4, C5]
        ](
            _NoAttrs(),
            _Children6[C0, C1, C2, C3, C4, C5](c0^, c1^, c2^, c3^, c4^, c5^),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
    ) -> BoundElemNode[
        "time", _NoAttrs, _Children7[C0, C1, C2, C3, C4, C5, C6]
    ]:
        return BoundElemNode[
            "time", _NoAttrs, _Children7[C0, C1, C2, C3, C4, C5, C6]
        ](
            _NoAttrs(),
            _Children7[C0, C1, C2, C3, C4, C5, C6](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
    ) -> BoundElemNode[
        "time", _NoAttrs, _Children8[C0, C1, C2, C3, C4, C5, C6, C7]
    ]:
        return BoundElemNode[
            "time", _NoAttrs, _Children8[C0, C1, C2, C3, C4, C5, C6, C7]
        ](
            _NoAttrs(),
            _Children8[C0, C1, C2, C3, C4, C5, C6, C7](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
    ) -> BoundElemNode[
        "time", _NoAttrs, _Children9[C0, C1, C2, C3, C4, C5, C6, C7, C8]
    ]:
        return BoundElemNode[
            "time", _NoAttrs, _Children9[C0, C1, C2, C3, C4, C5, C6, C7, C8]
        ](
            _NoAttrs(),
            _Children9[C0, C1, C2, C3, C4, C5, C6, C7, C8](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
        C9: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
        var c9: C9,
    ) -> BoundElemNode[
        "time", _NoAttrs, _Children10[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9]
    ]:
        return BoundElemNode[
            "time",
            _NoAttrs,
            _Children10[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9],
        ](
            _NoAttrs(),
            _Children10[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^, c9^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
        C9: Movable & Deinitable,
        C10: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
        var c9: C9,
        var c10: C10,
    ) -> BoundElemNode[
        "time",
        _NoAttrs,
        _Children11[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10],
    ]:
        return BoundElemNode[
            "time",
            _NoAttrs,
            _Children11[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10],
        ](
            _NoAttrs(),
            _Children11[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^, c9^, c10^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
        C9: Movable & Deinitable,
        C10: Movable & Deinitable,
        C11: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
        var c9: C9,
        var c10: C10,
        var c11: C11,
    ) -> BoundElemNode[
        "time",
        _NoAttrs,
        _Children12[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10, C11],
    ]:
        return BoundElemNode[
            "time",
            _NoAttrs,
            _Children12[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10, C11],
        ](
            _NoAttrs(),
            _Children12[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10, C11](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^, c9^, c10^, c11^
            ),
        )

    @inline(.always)
    def __getitem__[
        *Cs: AnyType
    ](self, var *children: *Cs) -> BoundElem["time", _NoAttrs, *Cs] where (
        Cs.all_conforms_to[Movable]() and Cs.all_conforms_to[Deinitable]()
    ):
        return BoundElem["time", _NoAttrs, *Cs](
            _NoAttrs(), Tuple[*Cs](*children^)
        )

    @inline(.always)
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
    ](
        self,
        *,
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
        AttrMerge[
            _GlobalAttrs[
                origin_of(
                    id_o._mlir_origin,
                    cls_o._mlir_origin,
                    style_o._mlir_origin,
                    role_o._mlir_origin,
                    title_o._mlir_origin,
                    slot_o._mlir_origin,
                    tabindex_o._mlir_origin,
                    lang_o._mlir_origin,
                    dir_o._mlir_origin,
                    name_o._mlir_origin,
                    value_o._mlir_origin,
                    aria_label_o._mlir_origin,
                    aria_hidden_o._mlir_origin,
                    aria_current_o._mlir_origin,
                    aria_controls_o._mlir_origin,
                    aria_expanded_o._mlir_origin,
                    aria_describedby_o._mlir_origin,
                    aria_labelledby_o._mlir_origin,
                    aria_live_o._mlir_origin,
                )
            ],
            _TimeAttrs[datetime_o],
        ],
    ]:
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        comptime US = datetime_o
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        var sp = _TimeAttrs[US](datetime)
        return OpenTag["time", AttrMerge[_GlobalAttrs[UG], _TimeAttrs[US]]](
            AttrMerge[_GlobalAttrs[UG], _TimeAttrs[US]](g^, sp^)
        )

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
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
    ](
        self,
        var a0: A0,
        *,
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
        AttrMerge[
            AttrMerge[
                _GlobalAttrs[
                    origin_of(
                        id_o._mlir_origin,
                        cls_o._mlir_origin,
                        style_o._mlir_origin,
                        role_o._mlir_origin,
                        title_o._mlir_origin,
                        slot_o._mlir_origin,
                        tabindex_o._mlir_origin,
                        lang_o._mlir_origin,
                        dir_o._mlir_origin,
                        name_o._mlir_origin,
                        value_o._mlir_origin,
                        aria_label_o._mlir_origin,
                        aria_hidden_o._mlir_origin,
                        aria_current_o._mlir_origin,
                        aria_controls_o._mlir_origin,
                        aria_expanded_o._mlir_origin,
                        aria_describedby_o._mlir_origin,
                        aria_labelledby_o._mlir_origin,
                        aria_live_o._mlir_origin,
                    )
                ],
                _TimeAttrs[datetime_o],
            ],
            A0,
        ],
    ]:
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        comptime US = datetime_o
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        var sp = _TimeAttrs[US](datetime)
        return OpenTag[
            "time", AttrMerge[AttrMerge[_GlobalAttrs[UG], _TimeAttrs[US]], A0]
        ](
            AttrMerge[AttrMerge[_GlobalAttrs[UG], _TimeAttrs[US]], A0](
                AttrMerge[_GlobalAttrs[UG], _TimeAttrs[US]](g^, sp^), a0^
            )
        )

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
        A1: HtmlAttr,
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
    ](
        self,
        var a0: A0,
        var a1: A1,
        *,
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
        AttrMerge[
            AttrMerge[
                _GlobalAttrs[
                    origin_of(
                        id_o._mlir_origin,
                        cls_o._mlir_origin,
                        style_o._mlir_origin,
                        role_o._mlir_origin,
                        title_o._mlir_origin,
                        slot_o._mlir_origin,
                        tabindex_o._mlir_origin,
                        lang_o._mlir_origin,
                        dir_o._mlir_origin,
                        name_o._mlir_origin,
                        value_o._mlir_origin,
                        aria_label_o._mlir_origin,
                        aria_hidden_o._mlir_origin,
                        aria_current_o._mlir_origin,
                        aria_controls_o._mlir_origin,
                        aria_expanded_o._mlir_origin,
                        aria_describedby_o._mlir_origin,
                        aria_labelledby_o._mlir_origin,
                        aria_live_o._mlir_origin,
                    )
                ],
                _TimeAttrs[datetime_o],
            ],
            AttrMerge[A0, A1],
        ],
    ]:
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        comptime US = datetime_o
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        var sp = _TimeAttrs[US](datetime)
        return OpenTag[
            "time",
            AttrMerge[
                AttrMerge[_GlobalAttrs[UG], _TimeAttrs[US]], AttrMerge[A0, A1]
            ],
        ](
            AttrMerge[
                AttrMerge[_GlobalAttrs[UG], _TimeAttrs[US]], AttrMerge[A0, A1]
            ](
                AttrMerge[_GlobalAttrs[UG], _TimeAttrs[US]](g^, sp^),
                AttrMerge[A0, A1](a0^, a1^),
            )
        )

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
        A1: HtmlAttr,
        A2: HtmlAttr,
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
        var a0: A0,
        var a1: A1,
        var a2: A2,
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
        AttrMerge[
            AttrMerge[
                AttrMerge[
                    _GlobalAttrs[
                        origin_of(
                            id_o._mlir_origin,
                            cls_o._mlir_origin,
                            style_o._mlir_origin,
                            role_o._mlir_origin,
                            title_o._mlir_origin,
                            slot_o._mlir_origin,
                            tabindex_o._mlir_origin,
                            lang_o._mlir_origin,
                            dir_o._mlir_origin,
                            name_o._mlir_origin,
                            value_o._mlir_origin,
                            aria_label_o._mlir_origin,
                            aria_hidden_o._mlir_origin,
                            aria_current_o._mlir_origin,
                            aria_controls_o._mlir_origin,
                            aria_expanded_o._mlir_origin,
                            aria_describedby_o._mlir_origin,
                            aria_labelledby_o._mlir_origin,
                            aria_live_o._mlir_origin,
                        )
                    ],
                    _TimeAttrs[datetime_o],
                ],
                AttrMerge[A0, A1],
            ],
            AttrMerge[A2, _AttrPack[*As]],
        ],
    ] where (
        As.all_conforms_to[Movable]() and As.all_conforms_to[Deinitable]()
    ):
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            name_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        comptime US = datetime_o
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        var sp = _TimeAttrs[US](datetime)
        return OpenTag[
            "time",
            AttrMerge[
                AttrMerge[
                    AttrMerge[_GlobalAttrs[UG], _TimeAttrs[US]],
                    AttrMerge[A0, A1],
                ],
                AttrMerge[A2, _AttrPack[*As]],
            ],
        ](
            AttrMerge[
                AttrMerge[
                    AttrMerge[_GlobalAttrs[UG], _TimeAttrs[US]],
                    AttrMerge[A0, A1],
                ],
                AttrMerge[A2, _AttrPack[*As]],
            ](
                AttrMerge[
                    AttrMerge[_GlobalAttrs[UG], _TimeAttrs[US]],
                    AttrMerge[A0, A1],
                ](
                    AttrMerge[_GlobalAttrs[UG], _TimeAttrs[US]](g^, sp^),
                    AttrMerge[A0, A1](a0^, a1^),
                ),
                AttrMerge[A2, _AttrPack[*As]](
                    a2^, _AttrPack[*As](Tuple[*As](*extra^))
                ),
            )
        )


struct SlotTag(Copyable, ImplicitlyCopyable, Movable, OpenableTag):
    """Typed HTML5 Shadow DOM `<slot>` tag with `name=`."""

    def __init__(out self):
        pass

    @inline(.always)
    def emit_open[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["<slot>"]()

    @inline(.always)
    def emit_close[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["</slot>"]()

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable
    ](self, var c0: C0) -> BoundElemNode["slot", _NoAttrs, _Children1[C0]]:
        return BoundElemNode["slot", _NoAttrs, _Children1[C0]](
            _NoAttrs(), _Children1[C0](c0^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable, C1: Movable & Deinitable
    ](self, var c0: C0, var c1: C1) -> BoundElemNode[
        "slot", _NoAttrs, _Children2[C0, C1]
    ]:
        return BoundElemNode["slot", _NoAttrs, _Children2[C0, C1]](
            _NoAttrs(), _Children2[C0, C1](c0^, c1^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
    ](self, var c0: C0, var c1: C1, var c2: C2) -> BoundElemNode[
        "slot", _NoAttrs, _Children3[C0, C1, C2]
    ]:
        return BoundElemNode["slot", _NoAttrs, _Children3[C0, C1, C2]](
            _NoAttrs(), _Children3[C0, C1, C2](c0^, c1^, c2^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
    ](self, var c0: C0, var c1: C1, var c2: C2, var c3: C3) -> BoundElemNode[
        "slot", _NoAttrs, _Children4[C0, C1, C2, C3]
    ]:
        return BoundElemNode["slot", _NoAttrs, _Children4[C0, C1, C2, C3]](
            _NoAttrs(), _Children4[C0, C1, C2, C3](c0^, c1^, c2^, c3^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
    ](
        self, var c0: C0, var c1: C1, var c2: C2, var c3: C3, var c4: C4
    ) -> BoundElemNode["slot", _NoAttrs, _Children5[C0, C1, C2, C3, C4]]:
        return BoundElemNode["slot", _NoAttrs, _Children5[C0, C1, C2, C3, C4]](
            _NoAttrs(), _Children5[C0, C1, C2, C3, C4](c0^, c1^, c2^, c3^, c4^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
    ) -> BoundElemNode["slot", _NoAttrs, _Children6[C0, C1, C2, C3, C4, C5]]:
        return BoundElemNode[
            "slot", _NoAttrs, _Children6[C0, C1, C2, C3, C4, C5]
        ](
            _NoAttrs(),
            _Children6[C0, C1, C2, C3, C4, C5](c0^, c1^, c2^, c3^, c4^, c5^),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
    ) -> BoundElemNode[
        "slot", _NoAttrs, _Children7[C0, C1, C2, C3, C4, C5, C6]
    ]:
        return BoundElemNode[
            "slot", _NoAttrs, _Children7[C0, C1, C2, C3, C4, C5, C6]
        ](
            _NoAttrs(),
            _Children7[C0, C1, C2, C3, C4, C5, C6](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
    ) -> BoundElemNode[
        "slot", _NoAttrs, _Children8[C0, C1, C2, C3, C4, C5, C6, C7]
    ]:
        return BoundElemNode[
            "slot", _NoAttrs, _Children8[C0, C1, C2, C3, C4, C5, C6, C7]
        ](
            _NoAttrs(),
            _Children8[C0, C1, C2, C3, C4, C5, C6, C7](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
    ) -> BoundElemNode[
        "slot", _NoAttrs, _Children9[C0, C1, C2, C3, C4, C5, C6, C7, C8]
    ]:
        return BoundElemNode[
            "slot", _NoAttrs, _Children9[C0, C1, C2, C3, C4, C5, C6, C7, C8]
        ](
            _NoAttrs(),
            _Children9[C0, C1, C2, C3, C4, C5, C6, C7, C8](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
        C9: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
        var c9: C9,
    ) -> BoundElemNode[
        "slot", _NoAttrs, _Children10[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9]
    ]:
        return BoundElemNode[
            "slot",
            _NoAttrs,
            _Children10[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9],
        ](
            _NoAttrs(),
            _Children10[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^, c9^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
        C9: Movable & Deinitable,
        C10: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
        var c9: C9,
        var c10: C10,
    ) -> BoundElemNode[
        "slot",
        _NoAttrs,
        _Children11[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10],
    ]:
        return BoundElemNode[
            "slot",
            _NoAttrs,
            _Children11[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10],
        ](
            _NoAttrs(),
            _Children11[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^, c9^, c10^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
        C9: Movable & Deinitable,
        C10: Movable & Deinitable,
        C11: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
        var c9: C9,
        var c10: C10,
        var c11: C11,
    ) -> BoundElemNode[
        "slot",
        _NoAttrs,
        _Children12[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10, C11],
    ]:
        return BoundElemNode[
            "slot",
            _NoAttrs,
            _Children12[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10, C11],
        ](
            _NoAttrs(),
            _Children12[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10, C11](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^, c9^, c10^, c11^
            ),
        )

    @inline(.always)
    def __getitem__[
        *Cs: AnyType
    ](self, var *children: *Cs) -> BoundElem["slot", _NoAttrs, *Cs] where (
        Cs.all_conforms_to[Movable]() and Cs.all_conforms_to[Deinitable]()
    ):
        return BoundElem["slot", _NoAttrs, *Cs](
            _NoAttrs(), Tuple[*Cs](*children^)
        )

    @inline(.always)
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
    ](
        self,
        *,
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
        _GlobalAttrs[
            origin_of(
                name_o._mlir_origin,
                id_o._mlir_origin,
                cls_o._mlir_origin,
                style_o._mlir_origin,
                role_o._mlir_origin,
                title_o._mlir_origin,
                slot_o._mlir_origin,
                tabindex_o._mlir_origin,
                lang_o._mlir_origin,
                dir_o._mlir_origin,
                value_o._mlir_origin,
                aria_label_o._mlir_origin,
                aria_hidden_o._mlir_origin,
                aria_current_o._mlir_origin,
                aria_controls_o._mlir_origin,
                aria_expanded_o._mlir_origin,
                aria_describedby_o._mlir_origin,
                aria_labelledby_o._mlir_origin,
                aria_live_o._mlir_origin,
            )
        ],
    ]:
        comptime UG = origin_of(
            name_o._mlir_origin,
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        return OpenTag["slot", _GlobalAttrs[UG]](g^)

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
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
    ](
        self,
        var a0: A0,
        *,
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
        AttrMerge[
            _GlobalAttrs[
                origin_of(
                    name_o._mlir_origin,
                    id_o._mlir_origin,
                    cls_o._mlir_origin,
                    style_o._mlir_origin,
                    role_o._mlir_origin,
                    title_o._mlir_origin,
                    slot_o._mlir_origin,
                    tabindex_o._mlir_origin,
                    lang_o._mlir_origin,
                    dir_o._mlir_origin,
                    value_o._mlir_origin,
                    aria_label_o._mlir_origin,
                    aria_hidden_o._mlir_origin,
                    aria_current_o._mlir_origin,
                    aria_controls_o._mlir_origin,
                    aria_expanded_o._mlir_origin,
                    aria_describedby_o._mlir_origin,
                    aria_labelledby_o._mlir_origin,
                    aria_live_o._mlir_origin,
                )
            ],
            A0,
        ],
    ]:
        comptime UG = origin_of(
            name_o._mlir_origin,
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        return OpenTag["slot", AttrMerge[_GlobalAttrs[UG], A0]](
            AttrMerge[_GlobalAttrs[UG], A0](g^, a0^)
        )

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
        A1: HtmlAttr,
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
    ](
        self,
        var a0: A0,
        var a1: A1,
        *,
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
        AttrMerge[
            _GlobalAttrs[
                origin_of(
                    name_o._mlir_origin,
                    id_o._mlir_origin,
                    cls_o._mlir_origin,
                    style_o._mlir_origin,
                    role_o._mlir_origin,
                    title_o._mlir_origin,
                    slot_o._mlir_origin,
                    tabindex_o._mlir_origin,
                    lang_o._mlir_origin,
                    dir_o._mlir_origin,
                    value_o._mlir_origin,
                    aria_label_o._mlir_origin,
                    aria_hidden_o._mlir_origin,
                    aria_current_o._mlir_origin,
                    aria_controls_o._mlir_origin,
                    aria_expanded_o._mlir_origin,
                    aria_describedby_o._mlir_origin,
                    aria_labelledby_o._mlir_origin,
                    aria_live_o._mlir_origin,
                )
            ],
            AttrMerge[A0, A1],
        ],
    ]:
        comptime UG = origin_of(
            name_o._mlir_origin,
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        return OpenTag["slot", AttrMerge[_GlobalAttrs[UG], AttrMerge[A0, A1]]](
            AttrMerge[_GlobalAttrs[UG], AttrMerge[A0, A1]](
                g^, AttrMerge[A0, A1](a0^, a1^)
            )
        )

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
        A1: HtmlAttr,
        A2: HtmlAttr,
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
        var a0: A0,
        var a1: A1,
        var a2: A2,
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
        AttrMerge[
            AttrMerge[
                _GlobalAttrs[
                    origin_of(
                        name_o._mlir_origin,
                        id_o._mlir_origin,
                        cls_o._mlir_origin,
                        style_o._mlir_origin,
                        role_o._mlir_origin,
                        title_o._mlir_origin,
                        slot_o._mlir_origin,
                        tabindex_o._mlir_origin,
                        lang_o._mlir_origin,
                        dir_o._mlir_origin,
                        value_o._mlir_origin,
                        aria_label_o._mlir_origin,
                        aria_hidden_o._mlir_origin,
                        aria_current_o._mlir_origin,
                        aria_controls_o._mlir_origin,
                        aria_expanded_o._mlir_origin,
                        aria_describedby_o._mlir_origin,
                        aria_labelledby_o._mlir_origin,
                        aria_live_o._mlir_origin,
                    )
                ],
                AttrMerge[A0, A1],
            ],
            AttrMerge[A2, _AttrPack[*As]],
        ],
    ] where (
        As.all_conforms_to[Movable]() and As.all_conforms_to[Deinitable]()
    ):
        comptime UG = origin_of(
            name_o._mlir_origin,
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            role_o._mlir_origin,
            title_o._mlir_origin,
            slot_o._mlir_origin,
            tabindex_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            value_o._mlir_origin,
            aria_label_o._mlir_origin,
            aria_hidden_o._mlir_origin,
            aria_current_o._mlir_origin,
            aria_controls_o._mlir_origin,
            aria_expanded_o._mlir_origin,
            aria_describedby_o._mlir_origin,
            aria_labelledby_o._mlir_origin,
            aria_live_o._mlir_origin,
        )
        var g = _make_global_attrs(
            id=id,
            cls=cls,
            style=style,
            role=role,
            title=title,
            slot=slot,
            tabindex=tabindex,
            lang=lang,
            dir=dir,
            name=name,
            value=value,
            aria_label=aria_label,
            aria_hidden=aria_hidden,
            aria_current=aria_current,
            aria_controls=aria_controls,
            aria_expanded=aria_expanded,
            aria_describedby=aria_describedby,
            aria_labelledby=aria_labelledby,
            aria_live=aria_live,
            hidden=hidden,
        )
        return OpenTag[
            "slot",
            AttrMerge[
                AttrMerge[_GlobalAttrs[UG], AttrMerge[A0, A1]],
                AttrMerge[A2, _AttrPack[*As]],
            ],
        ](
            AttrMerge[
                AttrMerge[_GlobalAttrs[UG], AttrMerge[A0, A1]],
                AttrMerge[A2, _AttrPack[*As]],
            ](
                AttrMerge[_GlobalAttrs[UG], AttrMerge[A0, A1]](
                    g^, AttrMerge[A0, A1](a0^, a1^)
                ),
                AttrMerge[A2, _AttrPack[*As]](
                    a2^, _AttrPack[*As](Tuple[*As](*extra^))
                ),
            )
        )


# ---------------------------------------------------------------------------
# 5. Declarative Shadow DOM (`ShadowRootTag`) & Document (`DocumentTag`)
# ---------------------------------------------------------------------------


struct BoundShadowRootNode[
    mode_o: ImmOrigin,
    Attrs: HtmlAttr,
    Children: HtmlNode,
](HtmlNode, UnsafeAuditedCapture):
    """Zero-Tuple WHATWG Declarative Shadow DOM `<template shadowrootmode="open|closed">...</template>`.
    """

    var mode: StringSpan[Self.mode_o]
    var attrs: Self.Attrs
    var children: Self.Children

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self
            == BoundShadowRootNode[ImmStaticOrigin, Self.Attrs, Self.Children]
        ), (
            "BoundShadowRootNode mode in Effect capture must have"
            " ImmStaticOrigin"
        )
        require_owned_capture[Self.Attrs]()
        require_owned_capture[Self.Children]()

    @inline(.always)
    def __init__(
        out self,
        mode: StringSpan[Self.mode_o],
        var attrs: Self.Attrs,
        var children: Self.Children,
    ):
        self.mode = mode
        self.attrs = attrs^
        self.children = children^

    @inline(.always)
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
        emit_html_attr(self.attrs, sink)
        if sink.has_error():
            return
        sink.write_byte(UInt8(ord(">")))
        self.children.emit_node(sink)
        if sink.has_error():
            return
        sink.write_static["</template>"]()


struct BoundShadowRoot[
    mode_o: ImmOrigin,
    Attrs: HtmlAttr,
    *Cs: AnyType,
](HtmlNode, UnsafeAuditedCapture) where (
    Cs.all_conforms_to[Movable]() and Cs.all_conforms_to[Deinitable]()
):
    """Variadic-child fallback Declarative Shadow DOM `<template shadowrootmode="open|closed">...</template>`.
    """

    var mode: StringSpan[Self.mode_o]
    var attrs: Self.Attrs
    var children: Tuple[*Self.Cs]

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self == BoundShadowRoot[ImmStaticOrigin, Self.Attrs, *Self.Cs]
        ), "BoundShadowRoot mode in Effect capture must have ImmStaticOrigin"
        require_owned_capture[Self.Attrs]()
        audit_child_tuple[Tuple[*Self.Cs]]()

    @inline(.always)
    def __init__(
        out self,
        mode: StringSpan[Self.mode_o],
        var attrs: Self.Attrs,
        var children: Tuple[*Self.Cs],
    ):
        validate_child_pack[*Self.Cs]()
        self.mode = mode
        self.attrs = attrs^
        self.children = children^

    @inline(.always)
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
        emit_html_attr(self.attrs, sink)
        if sink.has_error():
            return
        sink.write_byte(UInt8(ord(">")))
        emit_child_tuple(self.children, sink)
        if sink.has_error():
            return
        sink.write_static["</template>"]()


struct OpenShadowRoot[
    mode_o: ImmOrigin,
    Attrs: HtmlAttr,
](HtmlNode, OpenableTag, UnsafeAuditedCapture):
    """Attributed Declarative Shadow DOM `<template shadowrootmode="...">` builder.
    """

    var mode: StringSpan[Self.mode_o]
    var attrs: Self.Attrs

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self == OpenShadowRoot[ImmStaticOrigin, Self.Attrs]
        ), "OpenShadowRoot mode in Effect capture must have ImmStaticOrigin"
        require_owned_capture[Self.Attrs]()

    @inline(.always)
    def __init__(
        out self, mode: StringSpan[Self.mode_o], var attrs: Self.Attrs
    ):
        self.mode = mode
        self.attrs = attrs^

    @inline(.always)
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
        emit_html_attr(self.attrs, sink)
        if sink.has_error():
            return
        sink.write_byte(UInt8(ord(">")))

    @inline(.always)
    def emit_close[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["</template>"]()

    @inline(.always)
    def emit_node[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        self.emit_open(sink)
        if sink.has_error():
            return
        self.emit_close(sink)

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable
    ](deinit self, var c0: C0) -> BoundShadowRootNode[
        Self.mode_o, Self.Attrs, _Children1[C0]
    ]:
        return BoundShadowRootNode[Self.mode_o, Self.Attrs, _Children1[C0]](
            self.mode, self.attrs^, _Children1[C0](c0^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable, C1: Movable & Deinitable
    ](deinit self, var c0: C0, var c1: C1) -> BoundShadowRootNode[
        Self.mode_o, Self.Attrs, _Children2[C0, C1]
    ]:
        return BoundShadowRootNode[Self.mode_o, Self.Attrs, _Children2[C0, C1]](
            self.mode, self.attrs^, _Children2[C0, C1](c0^, c1^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
    ](deinit self, var c0: C0, var c1: C1, var c2: C2) -> BoundShadowRootNode[
        Self.mode_o, Self.Attrs, _Children3[C0, C1, C2]
    ]:
        return BoundShadowRootNode[
            Self.mode_o, Self.Attrs, _Children3[C0, C1, C2]
        ](self.mode, self.attrs^, _Children3[C0, C1, C2](c0^, c1^, c2^))

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
    ](
        deinit self, var c0: C0, var c1: C1, var c2: C2, var c3: C3
    ) -> BoundShadowRootNode[
        Self.mode_o, Self.Attrs, _Children4[C0, C1, C2, C3]
    ]:
        return BoundShadowRootNode[
            Self.mode_o, Self.Attrs, _Children4[C0, C1, C2, C3]
        ](
            self.mode,
            self.attrs^,
            _Children4[C0, C1, C2, C3](c0^, c1^, c2^, c3^),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
    ](
        deinit self, var c0: C0, var c1: C1, var c2: C2, var c3: C3, var c4: C4
    ) -> BoundShadowRootNode[
        Self.mode_o, Self.Attrs, _Children5[C0, C1, C2, C3, C4]
    ]:
        return BoundShadowRootNode[
            Self.mode_o, Self.Attrs, _Children5[C0, C1, C2, C3, C4]
        ](
            self.mode,
            self.attrs^,
            _Children5[C0, C1, C2, C3, C4](c0^, c1^, c2^, c3^, c4^),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
    ](
        deinit self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
    ) -> BoundShadowRootNode[
        Self.mode_o, Self.Attrs, _Children6[C0, C1, C2, C3, C4, C5]
    ]:
        return BoundShadowRootNode[
            Self.mode_o, Self.Attrs, _Children6[C0, C1, C2, C3, C4, C5]
        ](
            self.mode,
            self.attrs^,
            _Children6[C0, C1, C2, C3, C4, C5](c0^, c1^, c2^, c3^, c4^, c5^),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
    ](
        deinit self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
    ) -> BoundShadowRootNode[
        Self.mode_o, Self.Attrs, _Children7[C0, C1, C2, C3, C4, C5, C6]
    ]:
        return BoundShadowRootNode[
            Self.mode_o, Self.Attrs, _Children7[C0, C1, C2, C3, C4, C5, C6]
        ](
            self.mode,
            self.attrs^,
            _Children7[C0, C1, C2, C3, C4, C5, C6](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
    ](
        deinit self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
    ) -> BoundShadowRootNode[
        Self.mode_o, Self.Attrs, _Children8[C0, C1, C2, C3, C4, C5, C6, C7]
    ]:
        return BoundShadowRootNode[
            Self.mode_o, Self.Attrs, _Children8[C0, C1, C2, C3, C4, C5, C6, C7]
        ](
            self.mode,
            self.attrs^,
            _Children8[C0, C1, C2, C3, C4, C5, C6, C7](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
    ](
        deinit self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
    ) -> BoundShadowRootNode[
        Self.mode_o, Self.Attrs, _Children9[C0, C1, C2, C3, C4, C5, C6, C7, C8]
    ]:
        return BoundShadowRootNode[
            Self.mode_o,
            Self.Attrs,
            _Children9[C0, C1, C2, C3, C4, C5, C6, C7, C8],
        ](
            self.mode,
            self.attrs^,
            _Children9[C0, C1, C2, C3, C4, C5, C6, C7, C8](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
        C9: Movable & Deinitable,
    ](
        deinit self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
        var c9: C9,
    ) -> BoundShadowRootNode[
        Self.mode_o,
        Self.Attrs,
        _Children10[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9],
    ]:
        return BoundShadowRootNode[
            Self.mode_o,
            Self.Attrs,
            _Children10[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9],
        ](
            self.mode,
            self.attrs^,
            _Children10[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^, c9^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
        C9: Movable & Deinitable,
        C10: Movable & Deinitable,
    ](
        deinit self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
        var c9: C9,
        var c10: C10,
    ) -> BoundShadowRootNode[
        Self.mode_o,
        Self.Attrs,
        _Children11[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10],
    ]:
        return BoundShadowRootNode[
            Self.mode_o,
            Self.Attrs,
            _Children11[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10],
        ](
            self.mode,
            self.attrs^,
            _Children11[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^, c9^, c10^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
        C9: Movable & Deinitable,
        C10: Movable & Deinitable,
        C11: Movable & Deinitable,
    ](
        deinit self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
        var c9: C9,
        var c10: C10,
        var c11: C11,
    ) -> BoundShadowRootNode[
        Self.mode_o,
        Self.Attrs,
        _Children12[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10, C11],
    ]:
        return BoundShadowRootNode[
            Self.mode_o,
            Self.Attrs,
            _Children12[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10, C11],
        ](
            self.mode,
            self.attrs^,
            _Children12[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10, C11](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^, c9^, c10^, c11^
            ),
        )

    @inline(.always)
    def __getitem__[
        *Cs: AnyType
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

    @inline(.always)
    def emit_open[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static['<template shadowrootmode="open">']()

    @inline(.always)
    def emit_close[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["</template>"]()

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable
    ](self, var c0: C0) -> BoundShadowRootNode[
        ImmStaticOrigin, _NoAttrs, _Children1[C0]
    ]:
        return BoundShadowRootNode[ImmStaticOrigin, _NoAttrs, _Children1[C0]](
            SHADOW_ROOT_OPEN, _NoAttrs(), _Children1[C0](c0^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable, C1: Movable & Deinitable
    ](self, var c0: C0, var c1: C1) -> BoundShadowRootNode[
        ImmStaticOrigin, _NoAttrs, _Children2[C0, C1]
    ]:
        return BoundShadowRootNode[
            ImmStaticOrigin, _NoAttrs, _Children2[C0, C1]
        ](SHADOW_ROOT_OPEN, _NoAttrs(), _Children2[C0, C1](c0^, c1^))

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
    ](self, var c0: C0, var c1: C1, var c2: C2) -> BoundShadowRootNode[
        ImmStaticOrigin, _NoAttrs, _Children3[C0, C1, C2]
    ]:
        return BoundShadowRootNode[
            ImmStaticOrigin, _NoAttrs, _Children3[C0, C1, C2]
        ](SHADOW_ROOT_OPEN, _NoAttrs(), _Children3[C0, C1, C2](c0^, c1^, c2^))

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
    ](
        self, var c0: C0, var c1: C1, var c2: C2, var c3: C3
    ) -> BoundShadowRootNode[
        ImmStaticOrigin, _NoAttrs, _Children4[C0, C1, C2, C3]
    ]:
        return BoundShadowRootNode[
            ImmStaticOrigin, _NoAttrs, _Children4[C0, C1, C2, C3]
        ](
            SHADOW_ROOT_OPEN,
            _NoAttrs(),
            _Children4[C0, C1, C2, C3](c0^, c1^, c2^, c3^),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
    ](
        self, var c0: C0, var c1: C1, var c2: C2, var c3: C3, var c4: C4
    ) -> BoundShadowRootNode[
        ImmStaticOrigin, _NoAttrs, _Children5[C0, C1, C2, C3, C4]
    ]:
        return BoundShadowRootNode[
            ImmStaticOrigin, _NoAttrs, _Children5[C0, C1, C2, C3, C4]
        ](
            SHADOW_ROOT_OPEN,
            _NoAttrs(),
            _Children5[C0, C1, C2, C3, C4](c0^, c1^, c2^, c3^, c4^),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
    ) -> BoundShadowRootNode[
        ImmStaticOrigin, _NoAttrs, _Children6[C0, C1, C2, C3, C4, C5]
    ]:
        return BoundShadowRootNode[
            ImmStaticOrigin, _NoAttrs, _Children6[C0, C1, C2, C3, C4, C5]
        ](
            SHADOW_ROOT_OPEN,
            _NoAttrs(),
            _Children6[C0, C1, C2, C3, C4, C5](c0^, c1^, c2^, c3^, c4^, c5^),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
    ) -> BoundShadowRootNode[
        ImmStaticOrigin, _NoAttrs, _Children7[C0, C1, C2, C3, C4, C5, C6]
    ]:
        return BoundShadowRootNode[
            ImmStaticOrigin, _NoAttrs, _Children7[C0, C1, C2, C3, C4, C5, C6]
        ](
            SHADOW_ROOT_OPEN,
            _NoAttrs(),
            _Children7[C0, C1, C2, C3, C4, C5, C6](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
    ) -> BoundShadowRootNode[
        ImmStaticOrigin, _NoAttrs, _Children8[C0, C1, C2, C3, C4, C5, C6, C7]
    ]:
        return BoundShadowRootNode[
            ImmStaticOrigin,
            _NoAttrs,
            _Children8[C0, C1, C2, C3, C4, C5, C6, C7],
        ](
            SHADOW_ROOT_OPEN,
            _NoAttrs(),
            _Children8[C0, C1, C2, C3, C4, C5, C6, C7](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
    ) -> BoundShadowRootNode[
        ImmStaticOrigin,
        _NoAttrs,
        _Children9[C0, C1, C2, C3, C4, C5, C6, C7, C8],
    ]:
        return BoundShadowRootNode[
            ImmStaticOrigin,
            _NoAttrs,
            _Children9[C0, C1, C2, C3, C4, C5, C6, C7, C8],
        ](
            SHADOW_ROOT_OPEN,
            _NoAttrs(),
            _Children9[C0, C1, C2, C3, C4, C5, C6, C7, C8](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
        C9: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
        var c9: C9,
    ) -> BoundShadowRootNode[
        ImmStaticOrigin,
        _NoAttrs,
        _Children10[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9],
    ]:
        return BoundShadowRootNode[
            ImmStaticOrigin,
            _NoAttrs,
            _Children10[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9],
        ](
            SHADOW_ROOT_OPEN,
            _NoAttrs(),
            _Children10[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^, c9^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
        C9: Movable & Deinitable,
        C10: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
        var c9: C9,
        var c10: C10,
    ) -> BoundShadowRootNode[
        ImmStaticOrigin,
        _NoAttrs,
        _Children11[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10],
    ]:
        return BoundShadowRootNode[
            ImmStaticOrigin,
            _NoAttrs,
            _Children11[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10],
        ](
            SHADOW_ROOT_OPEN,
            _NoAttrs(),
            _Children11[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^, c9^, c10^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
        C9: Movable & Deinitable,
        C10: Movable & Deinitable,
        C11: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
        var c9: C9,
        var c10: C10,
        var c11: C11,
    ) -> BoundShadowRootNode[
        ImmStaticOrigin,
        _NoAttrs,
        _Children12[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10, C11],
    ]:
        return BoundShadowRootNode[
            ImmStaticOrigin,
            _NoAttrs,
            _Children12[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10, C11],
        ](
            SHADOW_ROOT_OPEN,
            _NoAttrs(),
            _Children12[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10, C11](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^, c9^, c10^, c11^
            ),
        )

    @inline(.always)
    def __getitem__[
        *Cs: AnyType
    ](self, var *children: *Cs) -> BoundShadowRoot[
        ImmStaticOrigin, _NoAttrs, *Cs
    ] where (
        Cs.all_conforms_to[Movable]() and Cs.all_conforms_to[Deinitable]()
    ):
        return BoundShadowRoot[ImmStaticOrigin, _NoAttrs, *Cs](
            SHADOW_ROOT_OPEN, _NoAttrs(), Tuple[*Cs](*children^)
        )

    @inline(.always)
    def __getitem__[
        mode_o: ImmOrigin,
        //,
    ](self, *, mode: StringSpan[mode_o]) -> OpenShadowRoot[mode_o, _NoAttrs]:
        return OpenShadowRoot[mode_o, _NoAttrs](mode, _NoAttrs())

    @inline(.always)
    def __call__[
        mode_o: ImmOrigin = ImmStaticOrigin,
        //,
    ](
        self,
        *,
        mode: StringSpan[mode_o] = SHADOW_ROOT_OPEN,
        delegates_focus: Bool = False,
        clonable: Bool = False,
        serializable: Bool = False,
    ) -> OpenShadowRoot[mode_o, _ShadowRootFlags]:
        return OpenShadowRoot[mode_o, _ShadowRootFlags](
            mode, _ShadowRootFlags(delegates_focus, clonable, serializable)
        )

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
        mode_o: ImmOrigin = ImmStaticOrigin,
        //,
    ](
        self,
        var a0: A0,
        *,
        mode: StringSpan[mode_o] = SHADOW_ROOT_OPEN,
        delegates_focus: Bool = False,
        clonable: Bool = False,
        serializable: Bool = False,
    ) -> OpenShadowRoot[mode_o, AttrMerge[_ShadowRootFlags, A0]]:
        var flags = _ShadowRootFlags(delegates_focus, clonable, serializable)
        return OpenShadowRoot[mode_o, AttrMerge[_ShadowRootFlags, A0]](
            mode, AttrMerge[_ShadowRootFlags, A0](flags, a0^)
        )

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
        A1: HtmlAttr,
        mode_o: ImmOrigin = ImmStaticOrigin,
        //,
        *As: AnyType,
    ](
        self,
        var a0: A0,
        var a1: A1,
        var *extra: *As,
        mode: StringSpan[mode_o] = SHADOW_ROOT_OPEN,
        delegates_focus: Bool = False,
        clonable: Bool = False,
        serializable: Bool = False,
    ) -> OpenShadowRoot[
        mode_o,
        AttrMerge[
            AttrMerge[_ShadowRootFlags, A0], AttrMerge[A1, _AttrPack[*As]]
        ],
    ] where (
        As.all_conforms_to[Movable]() and As.all_conforms_to[Deinitable]()
    ):
        var flags = _ShadowRootFlags(delegates_focus, clonable, serializable)
        return OpenShadowRoot[
            mode_o,
            AttrMerge[
                AttrMerge[_ShadowRootFlags, A0], AttrMerge[A1, _AttrPack[*As]]
            ],
        ](
            mode,
            AttrMerge[
                AttrMerge[_ShadowRootFlags, A0], AttrMerge[A1, _AttrPack[*As]]
            ](
                AttrMerge[_ShadowRootFlags, A0](flags, a0^),
                AttrMerge[A1, _AttrPack[*As]](
                    a1^, _AttrPack[*As](Tuple[*As](*extra^))
                ),
            ),
        )


struct BoundDocumentNode[
    Attrs: HtmlAttr,
    Children: HtmlNode,
](HtmlNode, UnsafeAuditedCapture):
    """Zero-Tuple complete HTML5 document emitting `<!DOCTYPE html><html ...>...</html>`.
    """

    var attrs: Self.Attrs
    var children: Self.Children

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Attrs]()
        require_owned_capture[Self.Children]()

    @inline(.always)
    def __init__(out self, var attrs: Self.Attrs, var children: Self.Children):
        self.attrs = attrs^
        self.children = children^

    @inline(.always)
    def emit_node[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["<!DOCTYPE html><html"]()
        emit_html_attr(self.attrs, sink)
        if sink.has_error():
            return
        sink.write_byte(UInt8(ord(">")))
        self.children.emit_node(sink)
        if sink.has_error():
            return
        sink.write_static["</html>"]()


struct BoundDocument[
    Attrs: HtmlAttr,
    *Cs: AnyType,
](HtmlNode, UnsafeAuditedCapture) where (
    Cs.all_conforms_to[Movable]() and Cs.all_conforms_to[Deinitable]()
):
    """Variadic-child fallback HTML5 document emitting `<!DOCTYPE html><html ...>...</html>`.
    """

    var attrs: Self.Attrs
    var children: Tuple[*Self.Cs]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Attrs]()
        audit_child_tuple[Tuple[*Self.Cs]]()

    @inline(.always)
    def __init__(
        out self,
        var attrs: Self.Attrs,
        var children: Tuple[*Self.Cs],
    ):
        validate_child_pack[*Self.Cs]()
        self.attrs = attrs^
        self.children = children^

    @inline(.always)
    def emit_node[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["<!DOCTYPE html><html"]()
        emit_html_attr(self.attrs, sink)
        if sink.has_error():
            return
        sink.write_byte(UInt8(ord(">")))
        emit_child_tuple(self.children, sink)
        if sink.has_error():
            return
        sink.write_static["</html>"]()


struct OpenDocument[
    Attrs: HtmlAttr,
](HtmlNode, OpenableTag, UnsafeAuditedCapture):
    """Attributed HTML5 document builder returned by `document(...)`."""

    var attrs: Self.Attrs

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Attrs]()

    @inline(.always)
    def __init__(out self, var attrs: Self.Attrs):
        self.attrs = attrs^

    @inline(.always)
    def emit_open[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["<!DOCTYPE html><html"]()
        emit_html_attr(self.attrs, sink)
        if sink.has_error():
            return
        sink.write_byte(UInt8(ord(">")))

    @inline(.always)
    def emit_close[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["</html>"]()

    @inline(.always)
    def emit_node[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        self.emit_open(sink)
        if sink.has_error():
            return
        self.emit_close(sink)

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable
    ](deinit self, var c0: C0) -> BoundDocumentNode[Self.Attrs, _Children1[C0]]:
        return BoundDocumentNode[Self.Attrs, _Children1[C0]](
            self.attrs^, _Children1[C0](c0^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable, C1: Movable & Deinitable
    ](deinit self, var c0: C0, var c1: C1) -> BoundDocumentNode[
        Self.Attrs, _Children2[C0, C1]
    ]:
        return BoundDocumentNode[Self.Attrs, _Children2[C0, C1]](
            self.attrs^, _Children2[C0, C1](c0^, c1^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
    ](deinit self, var c0: C0, var c1: C1, var c2: C2) -> BoundDocumentNode[
        Self.Attrs, _Children3[C0, C1, C2]
    ]:
        return BoundDocumentNode[Self.Attrs, _Children3[C0, C1, C2]](
            self.attrs^, _Children3[C0, C1, C2](c0^, c1^, c2^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
    ](
        deinit self, var c0: C0, var c1: C1, var c2: C2, var c3: C3
    ) -> BoundDocumentNode[Self.Attrs, _Children4[C0, C1, C2, C3]]:
        return BoundDocumentNode[Self.Attrs, _Children4[C0, C1, C2, C3]](
            self.attrs^, _Children4[C0, C1, C2, C3](c0^, c1^, c2^, c3^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
    ](
        deinit self, var c0: C0, var c1: C1, var c2: C2, var c3: C3, var c4: C4
    ) -> BoundDocumentNode[Self.Attrs, _Children5[C0, C1, C2, C3, C4]]:
        return BoundDocumentNode[Self.Attrs, _Children5[C0, C1, C2, C3, C4]](
            self.attrs^, _Children5[C0, C1, C2, C3, C4](c0^, c1^, c2^, c3^, c4^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
    ](
        deinit self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
    ) -> BoundDocumentNode[Self.Attrs, _Children6[C0, C1, C2, C3, C4, C5]]:
        return BoundDocumentNode[
            Self.Attrs, _Children6[C0, C1, C2, C3, C4, C5]
        ](
            self.attrs^,
            _Children6[C0, C1, C2, C3, C4, C5](c0^, c1^, c2^, c3^, c4^, c5^),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
    ](
        deinit self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
    ) -> BoundDocumentNode[Self.Attrs, _Children7[C0, C1, C2, C3, C4, C5, C6]]:
        return BoundDocumentNode[
            Self.Attrs, _Children7[C0, C1, C2, C3, C4, C5, C6]
        ](
            self.attrs^,
            _Children7[C0, C1, C2, C3, C4, C5, C6](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
    ](
        deinit self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
    ) -> BoundDocumentNode[
        Self.Attrs, _Children8[C0, C1, C2, C3, C4, C5, C6, C7]
    ]:
        return BoundDocumentNode[
            Self.Attrs, _Children8[C0, C1, C2, C3, C4, C5, C6, C7]
        ](
            self.attrs^,
            _Children8[C0, C1, C2, C3, C4, C5, C6, C7](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
    ](
        deinit self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
    ) -> BoundDocumentNode[
        Self.Attrs, _Children9[C0, C1, C2, C3, C4, C5, C6, C7, C8]
    ]:
        return BoundDocumentNode[
            Self.Attrs, _Children9[C0, C1, C2, C3, C4, C5, C6, C7, C8]
        ](
            self.attrs^,
            _Children9[C0, C1, C2, C3, C4, C5, C6, C7, C8](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
        C9: Movable & Deinitable,
    ](
        deinit self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
        var c9: C9,
    ) -> BoundDocumentNode[
        Self.Attrs, _Children10[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9]
    ]:
        return BoundDocumentNode[
            Self.Attrs, _Children10[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9]
        ](
            self.attrs^,
            _Children10[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^, c9^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
        C9: Movable & Deinitable,
        C10: Movable & Deinitable,
    ](
        deinit self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
        var c9: C9,
        var c10: C10,
    ) -> BoundDocumentNode[
        Self.Attrs, _Children11[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10]
    ]:
        return BoundDocumentNode[
            Self.Attrs, _Children11[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10]
        ](
            self.attrs^,
            _Children11[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^, c9^, c10^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
        C9: Movable & Deinitable,
        C10: Movable & Deinitable,
        C11: Movable & Deinitable,
    ](
        deinit self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
        var c9: C9,
        var c10: C10,
        var c11: C11,
    ) -> BoundDocumentNode[
        Self.Attrs,
        _Children12[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10, C11],
    ]:
        return BoundDocumentNode[
            Self.Attrs,
            _Children12[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10, C11],
        ](
            self.attrs^,
            _Children12[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10, C11](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^, c9^, c10^, c11^
            ),
        )

    @inline(.always)
    def __getitem__[
        *Cs: AnyType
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

    @inline(.always)
    def emit_open[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["<!DOCTYPE html><html>"]()

    @inline(.always)
    def emit_close[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["</html>"]()

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable
    ](self, var c0: C0) -> BoundDocumentNode[_NoAttrs, _Children1[C0]]:
        return BoundDocumentNode[_NoAttrs, _Children1[C0]](
            _NoAttrs(), _Children1[C0](c0^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable, C1: Movable & Deinitable
    ](self, var c0: C0, var c1: C1) -> BoundDocumentNode[
        _NoAttrs, _Children2[C0, C1]
    ]:
        return BoundDocumentNode[_NoAttrs, _Children2[C0, C1]](
            _NoAttrs(), _Children2[C0, C1](c0^, c1^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
    ](self, var c0: C0, var c1: C1, var c2: C2) -> BoundDocumentNode[
        _NoAttrs, _Children3[C0, C1, C2]
    ]:
        return BoundDocumentNode[_NoAttrs, _Children3[C0, C1, C2]](
            _NoAttrs(), _Children3[C0, C1, C2](c0^, c1^, c2^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
    ](
        self, var c0: C0, var c1: C1, var c2: C2, var c3: C3
    ) -> BoundDocumentNode[_NoAttrs, _Children4[C0, C1, C2, C3]]:
        return BoundDocumentNode[_NoAttrs, _Children4[C0, C1, C2, C3]](
            _NoAttrs(), _Children4[C0, C1, C2, C3](c0^, c1^, c2^, c3^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
    ](
        self, var c0: C0, var c1: C1, var c2: C2, var c3: C3, var c4: C4
    ) -> BoundDocumentNode[_NoAttrs, _Children5[C0, C1, C2, C3, C4]]:
        return BoundDocumentNode[_NoAttrs, _Children5[C0, C1, C2, C3, C4]](
            _NoAttrs(), _Children5[C0, C1, C2, C3, C4](c0^, c1^, c2^, c3^, c4^)
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
    ) -> BoundDocumentNode[_NoAttrs, _Children6[C0, C1, C2, C3, C4, C5]]:
        return BoundDocumentNode[_NoAttrs, _Children6[C0, C1, C2, C3, C4, C5]](
            _NoAttrs(),
            _Children6[C0, C1, C2, C3, C4, C5](c0^, c1^, c2^, c3^, c4^, c5^),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
    ) -> BoundDocumentNode[_NoAttrs, _Children7[C0, C1, C2, C3, C4, C5, C6]]:
        return BoundDocumentNode[
            _NoAttrs, _Children7[C0, C1, C2, C3, C4, C5, C6]
        ](
            _NoAttrs(),
            _Children7[C0, C1, C2, C3, C4, C5, C6](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
    ) -> BoundDocumentNode[
        _NoAttrs, _Children8[C0, C1, C2, C3, C4, C5, C6, C7]
    ]:
        return BoundDocumentNode[
            _NoAttrs, _Children8[C0, C1, C2, C3, C4, C5, C6, C7]
        ](
            _NoAttrs(),
            _Children8[C0, C1, C2, C3, C4, C5, C6, C7](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
    ) -> BoundDocumentNode[
        _NoAttrs, _Children9[C0, C1, C2, C3, C4, C5, C6, C7, C8]
    ]:
        return BoundDocumentNode[
            _NoAttrs, _Children9[C0, C1, C2, C3, C4, C5, C6, C7, C8]
        ](
            _NoAttrs(),
            _Children9[C0, C1, C2, C3, C4, C5, C6, C7, C8](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
        C9: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
        var c9: C9,
    ) -> BoundDocumentNode[
        _NoAttrs, _Children10[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9]
    ]:
        return BoundDocumentNode[
            _NoAttrs, _Children10[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9]
        ](
            _NoAttrs(),
            _Children10[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^, c9^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
        C9: Movable & Deinitable,
        C10: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
        var c9: C9,
        var c10: C10,
    ) -> BoundDocumentNode[
        _NoAttrs, _Children11[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10]
    ]:
        return BoundDocumentNode[
            _NoAttrs, _Children11[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10]
        ](
            _NoAttrs(),
            _Children11[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^, c9^, c10^
            ),
        )

    @inline(.always)
    def __getitem__[
        C0: Movable & Deinitable,
        C1: Movable & Deinitable,
        C2: Movable & Deinitable,
        C3: Movable & Deinitable,
        C4: Movable & Deinitable,
        C5: Movable & Deinitable,
        C6: Movable & Deinitable,
        C7: Movable & Deinitable,
        C8: Movable & Deinitable,
        C9: Movable & Deinitable,
        C10: Movable & Deinitable,
        C11: Movable & Deinitable,
    ](
        self,
        var c0: C0,
        var c1: C1,
        var c2: C2,
        var c3: C3,
        var c4: C4,
        var c5: C5,
        var c6: C6,
        var c7: C7,
        var c8: C8,
        var c9: C9,
        var c10: C10,
        var c11: C11,
    ) -> BoundDocumentNode[
        _NoAttrs, _Children12[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10, C11]
    ]:
        return BoundDocumentNode[
            _NoAttrs,
            _Children12[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10, C11],
        ](
            _NoAttrs(),
            _Children12[C0, C1, C2, C3, C4, C5, C6, C7, C8, C9, C10, C11](
                c0^, c1^, c2^, c3^, c4^, c5^, c6^, c7^, c8^, c9^, c10^, c11^
            ),
        )

    @inline(.always)
    def __getitem__[
        *Cs: AnyType
    ](self, var *children: *Cs) -> BoundDocument[_NoAttrs, *Cs] where (
        Cs.all_conforms_to[Movable]() and Cs.all_conforms_to[Deinitable]()
    ):
        return BoundDocument[_NoAttrs, *Cs](_NoAttrs(), Tuple[*Cs](*children^))

    @inline(.always)
    def __call__[
        id_o: ImmOrigin = ImmStaticOrigin,
        cls_o: ImmOrigin = ImmStaticOrigin,
        style_o: ImmOrigin = ImmStaticOrigin,
        lang_o: ImmOrigin = ImmStaticOrigin,
        dir_o: ImmOrigin = ImmStaticOrigin,
        //,
    ](
        self,
        *,
        id: StringSpan[id_o] = StaticString(""),
        cls: StringSpan[cls_o] = StaticString(""),
        style: StringSpan[style_o] = StaticString(""),
        lang: StringSpan[lang_o] = StaticString(""),
        dir: StringSpan[dir_o] = StaticString(""),
    ) -> OpenDocument[
        _GlobalAttrs[
            origin_of(
                id_o._mlir_origin,
                cls_o._mlir_origin,
                style_o._mlir_origin,
                lang_o._mlir_origin,
                dir_o._mlir_origin,
                ImmStaticOrigin._mlir_origin,
            )
        ]
    ]:
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            ImmStaticOrigin._mlir_origin,
        )
        var g = _make_global_attrs(
            id=id, cls=cls, style=style, lang=lang, dir=dir
        )
        return OpenDocument[_GlobalAttrs[UG]](g^)

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
        id_o: ImmOrigin = ImmStaticOrigin,
        cls_o: ImmOrigin = ImmStaticOrigin,
        style_o: ImmOrigin = ImmStaticOrigin,
        lang_o: ImmOrigin = ImmStaticOrigin,
        dir_o: ImmOrigin = ImmStaticOrigin,
        //,
    ](
        self,
        var a0: A0,
        *,
        id: StringSpan[id_o] = StaticString(""),
        cls: StringSpan[cls_o] = StaticString(""),
        style: StringSpan[style_o] = StaticString(""),
        lang: StringSpan[lang_o] = StaticString(""),
        dir: StringSpan[dir_o] = StaticString(""),
    ) -> OpenDocument[
        AttrMerge[
            _GlobalAttrs[
                origin_of(
                    id_o._mlir_origin,
                    cls_o._mlir_origin,
                    style_o._mlir_origin,
                    lang_o._mlir_origin,
                    dir_o._mlir_origin,
                    ImmStaticOrigin._mlir_origin,
                )
            ],
            A0,
        ]
    ]:
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            ImmStaticOrigin._mlir_origin,
        )
        var g = _make_global_attrs(
            id=id, cls=cls, style=style, lang=lang, dir=dir
        )
        return OpenDocument[AttrMerge[_GlobalAttrs[UG], A0]](
            AttrMerge[_GlobalAttrs[UG], A0](g^, a0^)
        )

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
        A1: HtmlAttr,
        id_o: ImmOrigin = ImmStaticOrigin,
        cls_o: ImmOrigin = ImmStaticOrigin,
        style_o: ImmOrigin = ImmStaticOrigin,
        lang_o: ImmOrigin = ImmStaticOrigin,
        dir_o: ImmOrigin = ImmStaticOrigin,
        //,
    ](
        self,
        var a0: A0,
        var a1: A1,
        *,
        id: StringSpan[id_o] = StaticString(""),
        cls: StringSpan[cls_o] = StaticString(""),
        style: StringSpan[style_o] = StaticString(""),
        lang: StringSpan[lang_o] = StaticString(""),
        dir: StringSpan[dir_o] = StaticString(""),
    ) -> OpenDocument[
        AttrMerge[
            _GlobalAttrs[
                origin_of(
                    id_o._mlir_origin,
                    cls_o._mlir_origin,
                    style_o._mlir_origin,
                    lang_o._mlir_origin,
                    dir_o._mlir_origin,
                    ImmStaticOrigin._mlir_origin,
                )
            ],
            AttrMerge[A0, A1],
        ]
    ]:
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            ImmStaticOrigin._mlir_origin,
        )
        var g = _make_global_attrs(
            id=id, cls=cls, style=style, lang=lang, dir=dir
        )
        return OpenDocument[AttrMerge[_GlobalAttrs[UG], AttrMerge[A0, A1]]](
            AttrMerge[_GlobalAttrs[UG], AttrMerge[A0, A1]](
                g^, AttrMerge[A0, A1](a0^, a1^)
            )
        )

    @inline(.always)
    def __call__[
        A0: HtmlAttr,
        A1: HtmlAttr,
        A2: HtmlAttr,
        id_o: ImmOrigin = ImmStaticOrigin,
        cls_o: ImmOrigin = ImmStaticOrigin,
        style_o: ImmOrigin = ImmStaticOrigin,
        lang_o: ImmOrigin = ImmStaticOrigin,
        dir_o: ImmOrigin = ImmStaticOrigin,
        //,
        *As: AnyType,
    ](
        self,
        var a0: A0,
        var a1: A1,
        var a2: A2,
        var *extra: *As,
        id: StringSpan[id_o] = StaticString(""),
        cls: StringSpan[cls_o] = StaticString(""),
        style: StringSpan[style_o] = StaticString(""),
        lang: StringSpan[lang_o] = StaticString(""),
        dir: StringSpan[dir_o] = StaticString(""),
    ) -> OpenDocument[
        AttrMerge[
            AttrMerge[
                _GlobalAttrs[
                    origin_of(
                        id_o._mlir_origin,
                        cls_o._mlir_origin,
                        style_o._mlir_origin,
                        lang_o._mlir_origin,
                        dir_o._mlir_origin,
                        ImmStaticOrigin._mlir_origin,
                    )
                ],
                AttrMerge[A0, A1],
            ],
            AttrMerge[A2, _AttrPack[*As]],
        ]
    ] where (
        As.all_conforms_to[Movable]() and As.all_conforms_to[Deinitable]()
    ):
        comptime UG = origin_of(
            id_o._mlir_origin,
            cls_o._mlir_origin,
            style_o._mlir_origin,
            lang_o._mlir_origin,
            dir_o._mlir_origin,
            ImmStaticOrigin._mlir_origin,
        )
        var g = _make_global_attrs(
            id=id, cls=cls, style=style, lang=lang, dir=dir
        )
        return OpenDocument[
            AttrMerge[
                AttrMerge[_GlobalAttrs[UG], AttrMerge[A0, A1]],
                AttrMerge[A2, _AttrPack[*As]],
            ]
        ](
            AttrMerge[
                AttrMerge[_GlobalAttrs[UG], AttrMerge[A0, A1]],
                AttrMerge[A2, _AttrPack[*As]],
            ](
                AttrMerge[_GlobalAttrs[UG], AttrMerge[A0, A1]](
                    g^, AttrMerge[A0, A1](a0^, a1^)
                ),
                AttrMerge[A2, _AttrPack[*As]](
                    a2^, _AttrPack[*As](Tuple[*As](*extra^))
                ),
            )
        )


@inline(.always)
def stream_outlet() -> StreamOutletNode:
    """Zero-size streaming split marker inside ONE complete HTML document or element tree.
    """
    return StreamOutletNode()


@inline(.always)
def script_json[
    json_o: ImmOrigin,
    id_o: ImmOrigin = ImmStaticOrigin,
    nonce_o: ImmOrigin = ImmStaticOrigin,
    //,
](
    payload_json: StringSpan[json_o],
    *,
    id: StringSpan[id_o] = StaticString(""),
    nonce: StringSpan[nonce_o] = StaticString(""),
) -> ScriptJsonNode[
    Tuple[OptionalAttr["id", id_o]],
    nonce_o,
    json_o,
]:
    """Typed `<script type="application/json" [id="..."] [nonce="..."]>...</script>` data block.

    Always escapes `<`, `>`, and `&` (`\u003c`, `\u003e`, `\u0026`) via `write_script_json_escaped`.
    Omits `nonce` cleanly when empty (non-executable JSON data blocks on cached pages).
    """
    var opt_id: Optional[StringSpan[id_o]] = (
        Optional(id) if len(id.as_bytes()) > 0 else None
    )
    return ScriptJsonNode[
        Tuple[OptionalAttr["id", id_o]],
        nonce_o,
        json_o,
    ](
        nonce,
        (OptionalAttr["id", id_o](opt_id),),
        payload_json,
    )


@inline(.always)
def script_json[
    A0: HtmlAttr,
    json_o: ImmOrigin,
    id_o: ImmOrigin = ImmStaticOrigin,
    nonce_o: ImmOrigin = ImmStaticOrigin,
    //,
](
    payload_json: StringSpan[json_o],
    var a0: A0,
    *,
    id: StringSpan[id_o] = StaticString(""),
    nonce: StringSpan[nonce_o] = StaticString(""),
) -> ScriptJsonNode[
    Tuple[OptionalAttr["id", id_o], A0],
    nonce_o,
    json_o,
]:
    var opt_id: Optional[StringSpan[id_o]] = (
        Optional(id) if len(id.as_bytes()) > 0 else None
    )
    return ScriptJsonNode[
        Tuple[OptionalAttr["id", id_o], A0],
        nonce_o,
        json_o,
    ](
        nonce,
        (OptionalAttr["id", id_o](opt_id), a0^),
        payload_json,
    )


@inline(.always)
def script_json[
    A0: HtmlAttr,
    A1: HtmlAttr,
    json_o: ImmOrigin,
    id_o: ImmOrigin = ImmStaticOrigin,
    nonce_o: ImmOrigin = ImmStaticOrigin,
    //,
    *As: AnyType,
](
    payload_json: StringSpan[json_o],
    var a0: A0,
    var a1: A1,
    var *extra: *As,
    id: StringSpan[id_o] = StaticString(""),
    nonce: StringSpan[nonce_o] = StaticString(""),
) -> ScriptJsonNode[
    Tuple[OptionalAttr["id", id_o], A0, A1, _AttrPack[*As]],
    nonce_o,
    json_o,
] where (
    As.all_conforms_to[Movable]() and As.all_conforms_to[Deinitable]()
):
    var opt_id: Optional[StringSpan[id_o]] = (
        Optional(id) if len(id.as_bytes()) > 0 else None
    )
    return ScriptJsonNode[
        Tuple[OptionalAttr["id", id_o], A0, A1, _AttrPack[*As]],
        nonce_o,
        json_o,
    ](
        nonce,
        (
            OptionalAttr["id", id_o](opt_id),
            a0^,
            a1^,
            _AttrPack[*As](Tuple[*As](*extra^)),
        ),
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
