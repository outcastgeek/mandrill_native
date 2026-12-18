"""Reusable pure-Mojo `effect_html` + `@ui-sdk/web` component nodes and factories for Full-Stack Cafe."""

from std.collections import Array
from std.collections.string import StringSpan
from effect_html import (
    HtmlNode,
    HtmlSink,
    HtmlWriter,
    TextNode,
    a,
    aria_w,
    attr,
    attr_w,
    bool_attr,
    button,
    cls,
    data,
    data_nonempty,
    div,
    emit_child_item,
    for_each,
    input,
    label,
    ref_node,
    span,
    textarea,
    when,
    when_attr,
)
from ...i18n import CafeTranslator
from .tags import (
    ui_alert_dialog,
    ui_alert_dialog_backdrop,
    ui_alert_dialog_close,
    ui_alert_dialog_content,
    ui_alert_dialog_description,
    ui_alert_dialog_title,
    ui_button,
    ui_field,
    ui_field_label,
    ui_input,
    ui_meter_el,
    ui_meter_indicator,
    ui_meter_label,
    ui_meter_track,
    ui_meter_value,
    ui_number_input,
    ui_number_input_control,
    ui_number_input_decrement,
    ui_number_input_group,
    ui_number_input_increment,
    ui_password_input,
    ui_password_input_toggle,
    ui_progress_el,
    ui_progress_indicator,
    ui_progress_label,
    ui_progress_track,
    ui_progress_value,
    ui_radio,
    ui_radio_group,
    ui_radio_indicator,
    ui_segmented_control,
    ui_segmented_control_indicator,
    ui_segmented_control_item,
    ui_select,
    ui_select_content,
    ui_select_item,
    ui_select_trigger,
    ui_select_value,
    ui_switch,
    ui_switch_thumb,
    ui_tabs_tab,
    ui_textarea,
)


# ---------------------------------------------------------------------------
# 1. Zero-Copy Child / Writable Ref Bridges & Localized Option Pairs
# ---------------------------------------------------------------------------


struct _RefChild[T: AnyType, origin: ImmOrigin](
    Copyable, HtmlNode, ImplicitlyCopyable
):
    """Zero-copy origin-tracked borrow of any `HtmlNode` or `Writable` child."""

    var _ptr: Pointer[Self.T, Self.origin]

    def __init__(out self, ptr: Pointer[Self.T, Self.origin]):
        self._ptr = ptr

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        emit_child_item(self._ptr[], sink)


def _ref_child[T: AnyType, o: ImmOrigin](ref[o] val: T) -> _RefChild[T, o]:
    return _RefChild[T, o](Pointer(to=val))


struct _RefWritable[T: Writable, origin: ImmOrigin](
    Copyable, ImplicitlyCopyable, Movable, Writable
):
    """Zero-copy origin-tracked `Writable` borrow for `attr_w` / `aria_w` / `data_w`.
    """

    var _ptr: Pointer[Self.T, Self.origin]

    def __init__(out self, ptr: Pointer[Self.T, Self.origin]):
        self._ptr = ptr

    def write_to(self, mut writer: Some[Writer]):
        self._ptr[].write_to(writer)

    def write_repr_to(self, mut writer: Some[Writer]):
        self._ptr[].write_to(writer)


def _ref_writable[
    T: Writable, o: ImmOrigin
](ref[o] val: T) -> _RefWritable[T, o]:
    return _RefWritable[T, o](Pointer(to=val))


def _writable_to_string[T: Writable](val: T) -> String:
    var out = String()
    val.write_to(out)
    return out^


@fieldwise_init
struct UiOption(Copyable, Movable):
    """Owned `(value, label)` pair for `<ui-select>`, `<ui-segmented-control>`, and `<ui-radio-group>`.
    """

    var value: StaticString
    var label: String


def drink_size_options[
    tr_o: ImmOrigin, //
](tr: CafeTranslator[tr_o]) -> Array[UiOption, 3]:
    var opts: Array[UiOption, 3] = [
        UiOption("small", tr.str["size_small"]()),
        UiOption("medium", tr.str["size_medium"]()),
        UiOption("large", tr.str["size_large"]()),
    ]
    return opts^


def drink_temp_options[
    tr_o: ImmOrigin, //
](tr: CafeTranslator[tr_o]) -> Array[UiOption, 2]:
    var opts: Array[UiOption, 2] = [
        UiOption("hot", tr.str["temp_hot"]()),
        UiOption("iced", tr.str["temp_iced"]()),
    ]
    return opts^


def drink_milk_options[
    tr_o: ImmOrigin, //
](tr: CafeTranslator[tr_o]) -> Array[UiOption, 4]:
    var opts: Array[UiOption, 4] = [
        UiOption("whole", tr.str["milk_whole"]()),
        UiOption("oat", tr.str["milk_oat"]()),
        UiOption("almond", tr.str["milk_almond"]()),
        UiOption("none", tr.str["milk_none"]()),
    ]
    return opts^


# ---------------------------------------------------------------------------
# 2. Buttons, Links, Tabs, Badges, Stat Cards & Status Banners
# ---------------------------------------------------------------------------


struct UiButton[L: AnyType](HtmlNode) where conforms_to(
    L, Movable
) and conforms_to(L, Deinitable):
    """Balanced `<ui-button><button ...>...</button></ui-button>` node."""

    var label: Self.L
    var id: StaticString
    var btn_type: StaticString
    var variant: StaticString
    var confirm: String
    var disabled: Bool
    var focusable_when_disabled: Bool

    def __init__(
        out self,
        var label: Self.L,
        id: StaticString = "",
        btn_type: StaticString = "button",
        variant: StaticString = "",
        disabled: Bool = False,
        focusable_when_disabled: Bool = False,
    ):
        comptime assert conforms_to(Self.L, HtmlNode) or conforms_to(
            Self.L, Writable
        ), "UiButton label must conform to HtmlNode or Writable"
        self.label = label^
        self.id = id
        self.btn_type = btn_type
        self.variant = variant
        self.confirm = String("")
        self.disabled = disabled
        self.focusable_when_disabled = focusable_when_disabled

    def __init__[
        C: Writable
    ](
        out self,
        var label: Self.L,
        id: StaticString = "",
        btn_type: StaticString = "button",
        variant: StaticString = "",
        *,
        confirm: C,
        disabled: Bool = False,
        focusable_when_disabled: Bool = False,
    ):
        comptime assert conforms_to(Self.L, HtmlNode) or conforms_to(
            Self.L, Writable
        ), "UiButton label must conform to HtmlNode or Writable"
        self.label = label^
        self.id = id
        self.btn_type = btn_type
        self.variant = variant
        self.confirm = _writable_to_string(confirm)
        self.disabled = disabled
        self.focusable_when_disabled = focusable_when_disabled

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        ui_button(
            bool_attr["disabled"](self.disabled),
            bool_attr["focusable-when-disabled"](self.focusable_when_disabled),
            data_nonempty["agent-confirm"](self.confirm),
            id=self.id,
        )[
            button(data_nonempty["variant"](self.variant), type=self.btn_type)[
                _ref_child(self.label)
            ],
        ].emit_node(
            sink
        )


struct UiLinkButton[L: AnyType](HtmlNode) where conforms_to(
    L, Movable
) and conforms_to(L, Deinitable):
    """Balanced `<ui-button><a href="..." ...>...</a></ui-button>` node."""

    var label: Self.L
    var href: String
    var variant: StaticString
    var cls: StaticString
    var target: StaticString
    var rel: StaticString

    def __init__(
        out self,
        var label: Self.L,
        href: StringSpan,
        variant: StaticString = "",
        cls: StaticString = "",
        target: StaticString = "",
        rel: StaticString = "",
    ):
        comptime assert conforms_to(Self.L, HtmlNode) or conforms_to(
            Self.L, Writable
        ), "UiLinkButton label must conform to HtmlNode or Writable"
        self.label = label^
        self.href = String(href)
        self.variant = variant
        self.cls = cls
        self.target = target
        self.rel = rel

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        ui_button[
            a(
                data_nonempty["variant"](self.variant),
                href=self.href,
                target=self.target,
                rel=self.rel,
                cls=self.cls,
            )[_ref_child(self.label)],
        ].emit_node(sink)


struct UiDataButton[
    DataAttr: StaticString,
    L: AnyType,
](
    HtmlNode
) where conforms_to(L, Movable) and conforms_to(L, Deinitable):
    """Balanced `<ui-button data-*="..." [data-agent-confirm="..."]><button ...>` node.
    """

    var label: Self.L
    var data_val: String
    var variant: StaticString
    var confirm: String

    def __init__(
        out self,
        var label: Self.L,
        data_val: StringSpan,
        variant: StaticString = "",
    ):
        comptime assert conforms_to(Self.L, HtmlNode) or conforms_to(
            Self.L, Writable
        ), "UiDataButton label must conform to HtmlNode or Writable"
        self.label = label^
        self.data_val = String(data_val)
        self.variant = variant
        self.confirm = String("")

    def __init__[
        C: Writable
    ](
        out self,
        var label: Self.L,
        data_val: StringSpan,
        variant: StaticString = "",
        *,
        confirm: C,
    ):
        comptime assert conforms_to(Self.L, HtmlNode) or conforms_to(
            Self.L, Writable
        ), "UiDataButton label must conform to HtmlNode or Writable"
        self.label = label^
        self.data_val = String(data_val)
        self.variant = variant
        self.confirm = _writable_to_string(confirm)

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        ui_button(
            attr[Self.DataAttr](self.data_val),
            data_nonempty["agent-confirm"](self.confirm),
        )[
            button(data_nonempty["variant"](self.variant), type="button")[
                _ref_child(self.label)
            ],
        ].emit_node(
            sink
        )


struct UiTabsTab[L: AnyType](HtmlNode) where conforms_to(
    L, Movable
) and conforms_to(L, Deinitable):
    """Balanced `<ui-tabs-tab value="..."><button type="button">...</button></ui-tabs-tab>` node.
    """

    var val: StaticString
    var label: Self.L

    def __init__(out self, val: StaticString, var label: Self.L):
        comptime assert conforms_to(Self.L, HtmlNode) or conforms_to(
            Self.L, Writable
        ), "UiTabsTab label must conform to HtmlNode or Writable"
        self.val = val
        self.label = label^

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        ui_tabs_tab(value=self.val)[
            button(type="button")[_ref_child(self.label)]
        ].emit_node(sink)


struct Badge[T: AnyType](HtmlNode) where conforms_to(
    T, Movable
) and conforms_to(T, Deinitable):
    """Balanced `<span [id="..."] class="...">...</span>` badge/pill node."""

    var text: Self.T
    var cls: String
    var id: StaticString

    def __init__(
        out self,
        var text: Self.T,
        cls: StringSpan = StaticString(""),
        id: StaticString = "",
    ):
        comptime assert conforms_to(Self.T, HtmlNode) or conforms_to(
            Self.T, Writable
        ), "Badge content must conform to HtmlNode or Writable"
        self.text = text^
        self.cls = String(cls)
        self.id = id

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        var has_cls = self.cls.byte_length() > 0
        span(
            when_attr(has_cls, cls(self.cls)),
            when_attr(not has_cls, cls("badge")),
            id=self.id,
        )[_ref_child(self.text)].emit_node(sink)


@fieldwise_init
struct StatusBanner(Copyable, HtmlNode, ImplicitlyCopyable):
    """Balanced `<div id="..." class="status-msg"></div>` live status banner."""

    var id: StaticString

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        div(id=self.id, cls="status-msg").emit_node(sink)


struct StatCard[L: AnyType, V: AnyType](HtmlNode) where (
    conforms_to(L, Movable)
    and conforms_to(L, Deinitable)
    and conforms_to(V, Movable)
    and conforms_to(V, Deinitable)
):
    """Balanced metric `.stat-card` tile accepting any `HtmlNode` or `Writable` label & value.
    """

    var label: Self.L
    var val: Self.V
    var sub: String
    var val_id: StaticString

    def __init__(
        out self,
        var label: Self.L,
        var val: Self.V,
        *,
        val_id: StaticString = "",
    ):
        comptime assert conforms_to(Self.L, HtmlNode) or conforms_to(
            Self.L, Writable
        ), "StatCard label must conform to HtmlNode or Writable"
        comptime assert conforms_to(Self.V, HtmlNode) or conforms_to(
            Self.V, Writable
        ), "StatCard value must conform to HtmlNode or Writable"
        self.label = label^
        self.val = val^
        self.sub = String("")
        self.val_id = val_id

    def __init__[
        S: Writable
    ](
        out self,
        var label: Self.L,
        var val: Self.V,
        sub: S,
        val_id: StaticString = "",
    ):
        comptime assert conforms_to(Self.L, HtmlNode) or conforms_to(
            Self.L, Writable
        ), "StatCard label must conform to HtmlNode or Writable"
        comptime assert conforms_to(Self.V, HtmlNode) or conforms_to(
            Self.V, Writable
        ), "StatCard value must conform to HtmlNode or Writable"
        self.label = label^
        self.val = val^
        self.sub = _writable_to_string(sub)
        self.val_id = val_id

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        div(cls="stat-card")[
            div(cls="stat-label")[_ref_child(self.label)],
            div(id=self.val_id, cls="stat-value")[_ref_child(self.val)],
            when(self.sub.byte_length() > 0)[div(cls="muted")[self.sub]],
        ].emit_node(sink)


# ---------------------------------------------------------------------------
# 3. Form Controls: Field, Select, Segmented, Radio, Switch, Number, Inputs
# ---------------------------------------------------------------------------


struct UiField[L: AnyType, Body: HtmlNode](HtmlNode) where conforms_to(
    L, Movable
) and conforms_to(L, Deinitable):
    """Balanced `<ui-field><ui-field-label>...</ui-field-label>...</ui-field>` wrapper.
    """

    var label: Self.L
    var body: Self.Body
    var cls: StaticString
    var name: StaticString

    def __init__(
        out self,
        var label: Self.L,
        var body: Self.Body,
        cls: StaticString = "",
        name: StaticString = "",
    ):
        comptime assert conforms_to(Self.L, HtmlNode) or conforms_to(
            Self.L, Writable
        ), "UiField label must conform to HtmlNode or Writable"
        self.label = label^
        self.body = body^
        self.cls = cls
        self.name = name

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        ui_field(cls=self.cls, name=self.name)[
            ui_field_label[_ref_child(self.label)],
            ref_node(self.body),
        ].emit_node(sink)


struct UiSelectCustom[Items: HtmlNode](HtmlNode):
    """Balanced `<ui-select>` hosting any `Items` option-list node."""

    var id: StaticString
    var default_val: String
    var items: Self.Items

    def __init__(
        out self,
        id: StaticString,
        default_val: StringSpan,
        var items: Self.Items,
    ):
        self.id = id
        self.default_val = String(default_val)
        self.items = items^

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        ui_select(attr["default-value"](self.default_val), id=self.id)[
            ui_select_trigger[button(type="button")[ui_select_value()]],
            ui_select_content(hidden=True)[ref_node(self.items)],
        ].emit_node(sink)


@fieldwise_init
struct UiSelect[N: Int](Copyable, HtmlNode):
    """Balanced `<ui-select>` with trigger, value slot, and localized option array.
    """

    var id: StaticString
    var default_val: StaticString
    var options: Array[UiOption, Self.N]

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        ui_select(attr["default-value"](self.default_val), id=self.id)[
            ui_select_trigger[button(type="button")[ui_select_value()]],
            ui_select_content(hidden=True)[
                for_each(
                    self.options,
                    lambda [bo: MutOrigin, so: MutOrigin](mut w, opt): w
                    << ui_select_item(value=opt.value)[opt.label],
                ),
            ],
        ].emit_node(sink)


@fieldwise_init
struct UiSegmented[N: Int](Copyable, HtmlNode):
    """Balanced `<ui-segmented-control>` with indicator and localized option items.
    """

    var id: StaticString
    var default_val: StaticString
    var options: Array[UiOption, Self.N]

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        ui_segmented_control(
            attr["default-value"](self.default_val), id=self.id
        )[
            ui_segmented_control_indicator(),
            for_each(
                self.options,
                lambda [bo: MutOrigin, so: MutOrigin](mut w, opt): w
                << ui_segmented_control_item(value=opt.value)[opt.label],
            ),
        ].emit_node(
            sink
        )


struct UiRadioGroup[N: Int](Copyable, HtmlNode):
    """Balanced `<ui-radio-group>` with labeled `<ui-radio>` options."""

    var id: StaticString
    var default_val: StaticString
    var options: Array[UiOption, Self.N]
    var cls: StaticString

    def __init__(
        out self,
        id: StaticString,
        default_val: StaticString,
        var options: Array[UiOption, Self.N],
        cls: StaticString = "radio-row",
    ):
        self.id = id
        self.default_val = default_val
        self.options = options^
        self.cls = cls

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        ui_radio_group(
            attr["default-value"](self.default_val),
            id=self.id,
            cls=self.cls,
        )[
            for_each(
                self.options,
                lambda [bo: MutOrigin, so: MutOrigin](mut w, opt): w
                << label(cls="radio-label")[
                    ui_radio(value=opt.value)[ui_radio_indicator()],
                    opt.label,
                ],
            ),
        ].emit_node(
            sink
        )


@fieldwise_init
struct UiSwitch(Copyable, HtmlNode, ImplicitlyCopyable):
    """Balanced `<ui-switch id="..."><ui-switch-thumb></ui-switch-thumb></ui-switch>` node.
    """

    var id: StaticString

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        ui_switch(id=self.id)[ui_switch_thumb()].emit_node(sink)


struct UiNumberInputField[
    L: Writable & Movable & Deinitable,
    D: Writable & Movable & Deinitable,
    I: Writable & Movable & Deinitable,
](HtmlNode):
    """Balanced `<ui-field><ui-number-input ...>...</ui-number-input></ui-field>` control.
    """

    var id: StaticString
    var label: Self.L
    var dec_aria: Self.D
    var inc_aria: Self.I
    var default_val: StaticString
    var min_val: StaticString
    var max_val: StaticString

    def __init__(
        out self,
        id: StaticString,
        var label: Self.L,
        var dec_aria: Self.D,
        var inc_aria: Self.I,
        default_val: StaticString = "1",
        min_val: StaticString = "1",
        max_val: StaticString = "10",
    ):
        self.id = id
        self.label = label^
        self.dec_aria = dec_aria^
        self.inc_aria = inc_aria^
        self.default_val = default_val
        self.min_val = min_val
        self.max_val = max_val

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        ui_field[
            ui_number_input(
                attr["default-value"](self.default_val),
                attr["min"](self.min_val),
                attr["max"](self.max_val),
                id=self.id,
            )[
                ui_field_label[_ref_writable(self.label)],
                ui_number_input_group[
                    ui_number_input_decrement[
                        button(
                            aria_w["label"](_ref_writable(self.dec_aria)),
                            type="button",
                        )["-"],
                    ],
                    ui_number_input_control[
                        input(aria_w["label"](_ref_writable(self.label)))
                    ],
                    ui_number_input_increment[
                        button(
                            aria_w["label"](_ref_writable(self.inc_aria)),
                            type="button",
                        )["+"],
                    ],
                ],
            ],
        ].emit_node(sink)


struct UiTextareaField[
    L: AnyType,
    P: Writable & Movable & Deinitable,
](
    HtmlNode
) where conforms_to(L, Movable) and conforms_to(L, Deinitable):
    """Balanced `<ui-field>` wrapping `<ui-textarea><textarea ...></textarea></ui-textarea>`.
    """

    var id: StaticString
    var label: Self.L
    var placeholder: Self.P
    var maxlength: StaticString
    var rows: StaticString

    def __init__(
        out self,
        id: StaticString,
        var label: Self.L,
        var placeholder: Self.P,
        maxlength: StaticString = "200",
        rows: StaticString = "2",
    ):
        comptime assert conforms_to(Self.L, HtmlNode) or conforms_to(
            Self.L, Writable
        ), "UiTextareaField label must conform to HtmlNode or Writable"
        self.id = id
        self.label = label^
        self.placeholder = placeholder^
        self.maxlength = maxlength
        self.rows = rows

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        ui_field[
            ui_field_label[_ref_child(self.label)],
            ui_textarea(id=self.id)[
                textarea(
                    StaticString(""),
                    attr["maxlength"](self.maxlength),
                    attr_w["placeholder"](_ref_writable(self.placeholder)),
                    rows=self.rows,
                ),
            ],
        ].emit_node(sink)


struct UiTextInputField[L: AnyType](HtmlNode) where conforms_to(
    L, Movable
) and conforms_to(L, Deinitable):
    """Balanced `<ui-field>` wrapping `<ui-input><input ...></ui-input>`."""

    var label: Self.L
    var wrap_id: StaticString
    var input_id: StaticString
    var field_name: StaticString
    var input_name: StaticString
    var field_cls: StaticString
    var input_type: StaticString
    var autocomplete: StaticString
    var placeholder: String
    var value: StaticString
    var required: Bool

    def __init__(
        out self,
        var label: Self.L,
        wrap_id: StaticString,
        input_id: StaticString = "",
        field_name: StaticString = "",
        input_name: StaticString = "",
        field_cls: StaticString = "",
        input_type: StaticString = "text",
        autocomplete: StaticString = "",
        value: StaticString = "",
        required: Bool = False,
    ):
        comptime assert conforms_to(Self.L, HtmlNode) or conforms_to(
            Self.L, Writable
        ), "UiTextInputField label must conform to HtmlNode or Writable"
        self.label = label^
        self.wrap_id = wrap_id
        self.input_id = input_id
        self.field_name = field_name
        self.input_name = input_name
        self.field_cls = field_cls
        self.input_type = input_type
        self.autocomplete = autocomplete
        self.placeholder = String("")
        self.value = value
        self.required = required

    def __init__[
        P: Writable
    ](
        out self,
        var label: Self.L,
        wrap_id: StaticString,
        *,
        placeholder: P,
        input_id: StaticString = "",
        field_name: StaticString = "",
        input_name: StaticString = "",
        field_cls: StaticString = "",
        input_type: StaticString = "text",
        autocomplete: StaticString = "",
        value: StaticString = "",
        required: Bool = False,
    ):
        comptime assert conforms_to(Self.L, HtmlNode) or conforms_to(
            Self.L, Writable
        ), "UiTextInputField label must conform to HtmlNode or Writable"
        self.label = label^
        self.wrap_id = wrap_id
        self.input_id = input_id
        self.field_name = field_name
        self.input_name = input_name
        self.field_cls = field_cls
        self.input_type = input_type
        self.autocomplete = autocomplete
        self.placeholder = _writable_to_string(placeholder)
        self.value = value
        self.required = required

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        ui_field(cls=self.field_cls, name=self.field_name)[
            ui_field_label[_ref_child(self.label)],
            ui_input(id=self.wrap_id)[
                input(
                    type=self.input_type,
                    name=self.input_name,
                    value=self.value,
                    placeholder=self.placeholder,
                    autocomplete=self.autocomplete,
                    required=self.required,
                    id=self.input_id,
                ),
            ],
        ].emit_node(sink)


struct UiPasswordField[
    L: AnyType,
    P: Writable & Movable & Deinitable,
    T: Writable & Movable & Deinitable,
](HtmlNode) where conforms_to(L, Movable) and conforms_to(L, Deinitable):
    """Balanced `<ui-field name="password">` wrapping `<ui-password-input>` + visibility toggle.
    """

    var label: Self.L
    var wrap_id: StaticString
    var input_id: StaticString
    var autocomplete: StaticString
    var placeholder: Self.P
    var toggle_aria: Self.T

    def __init__(
        out self,
        var label: Self.L,
        wrap_id: StaticString,
        input_id: StaticString,
        autocomplete: StaticString,
        var placeholder: Self.P,
        var toggle_aria: Self.T,
    ):
        comptime assert conforms_to(Self.L, HtmlNode) or conforms_to(
            Self.L, Writable
        ), "UiPasswordField label must conform to HtmlNode or Writable"
        self.label = label^
        self.wrap_id = wrap_id
        self.input_id = input_id
        self.autocomplete = autocomplete
        self.placeholder = placeholder^
        self.toggle_aria = toggle_aria^

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        ui_field(name="password")[
            ui_field_label[_ref_child(self.label)],
            ui_password_input(
                bool_attr["required"](), id=self.wrap_id, name="password"
            )[
                input(
                    attr_w["placeholder"](_ref_writable(self.placeholder)),
                    type="password",
                    autocomplete=self.autocomplete,
                    id=self.input_id,
                ),
                ui_password_input_toggle[
                    button(
                        aria_w["label"](_ref_writable(self.toggle_aria)),
                        type="button",
                    ),
                ],
            ],
        ].emit_node(sink)


# ---------------------------------------------------------------------------
# 4. Progress, Meter & Alert Dialog
# ---------------------------------------------------------------------------


struct UiProgress[L: AnyType](HtmlNode) where conforms_to(
    L, Movable
) and conforms_to(L, Deinitable):
    """Balanced `<ui-progress>` with label, optional value readout, and track/indicator.
    """

    var label: Self.L
    var val: String
    var show_value: Bool

    def __init__(
        out self,
        var label: Self.L,
        val: StringSpan = StaticString(""),
        show_value: Bool = True,
    ):
        comptime assert conforms_to(Self.L, HtmlNode) or conforms_to(
            Self.L, Writable
        ), "UiProgress label must conform to HtmlNode or Writable"
        self.label = label^
        self.val = String(val)
        self.show_value = show_value

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        ui_progress_el(value=self.val)[
            ui_progress_label[_ref_child(self.label)],
            when(self.show_value)[ui_progress_value()],
            ui_progress_track[ui_progress_indicator()],
        ].emit_node(sink)


struct UiMeter[L: AnyType](HtmlNode) where conforms_to(
    L, Movable
) and conforms_to(L, Deinitable):
    """Balanced `<ui-meter>` with label, value readout, and track/indicator."""

    var id: StaticString
    var label: Self.L
    var val: String
    var max_val: String

    def __init__(
        out self,
        id: StaticString,
        var label: Self.L,
        val: StringSpan,
        max_val: StringSpan,
    ):
        comptime assert conforms_to(Self.L, HtmlNode) or conforms_to(
            Self.L, Writable
        ), "UiMeter label must conform to HtmlNode or Writable"
        self.id = id
        self.label = label^
        self.val = String(val)
        self.max_val = String(max_val)

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        ui_meter_el(
            attr["min"]("0"),
            attr["max"](self.max_val),
            id=self.id,
            value=self.val,
        )[
            ui_meter_label[_ref_child(self.label)],
            ui_meter_value(),
            ui_meter_track[ui_meter_indicator()],
        ].emit_node(
            sink
        )


struct UiAlertDialog[
    A: Writable & Movable & Deinitable,
    T: AnyType,
    D: AnyType,
    C: AnyType,
    K: AnyType,
](HtmlNode) where (
    conforms_to(T, Movable)
    and conforms_to(T, Deinitable)
    and conforms_to(D, Movable)
    and conforms_to(D, Deinitable)
    and conforms_to(C, Movable)
    and conforms_to(C, Deinitable)
    and conforms_to(K, Movable)
    and conforms_to(K, Deinitable)
):
    """Balanced `<ui-alert-dialog>` shared by Cancel Order and Agent Confirmation dialogs.
    """

    var id: StaticString
    var aria_label: Self.A
    var title: Self.T
    var desc_id: StaticString
    var desc_text: Self.D
    var cancel_label: Self.C
    var confirm_label: Self.K
    var confirm_variant: StaticString

    def __init__(
        out self,
        id: StaticString,
        var aria_label: Self.A,
        var title: Self.T,
        desc_id: StaticString,
        var desc_text: Self.D,
        var cancel_label: Self.C,
        var confirm_label: Self.K,
        confirm_variant: StaticString,
    ):
        comptime assert conforms_to(Self.T, HtmlNode) or conforms_to(
            Self.T, Writable
        ), "UiAlertDialog title must conform to HtmlNode or Writable"
        comptime assert conforms_to(Self.D, HtmlNode) or conforms_to(
            Self.D, Writable
        ), "UiAlertDialog desc_text must conform to HtmlNode or Writable"
        comptime assert conforms_to(Self.C, HtmlNode) or conforms_to(
            Self.C, Writable
        ), "UiAlertDialog cancel_label must conform to HtmlNode or Writable"
        comptime assert conforms_to(Self.K, HtmlNode) or conforms_to(
            Self.K, Writable
        ), "UiAlertDialog confirm_label must conform to HtmlNode or Writable"
        self.id = id
        self.aria_label = aria_label^
        self.title = title^
        self.desc_id = desc_id
        self.desc_text = desc_text^
        self.cancel_label = cancel_label^
        self.confirm_label = confirm_label^
        self.confirm_variant = confirm_variant

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        ui_alert_dialog(
            aria_w["label"](_ref_writable(self.aria_label)), id=self.id
        )[
            ui_alert_dialog_backdrop(hidden=True),
            ui_alert_dialog_content(hidden=True)[
                ui_alert_dialog_title[_ref_child(self.title)],
                ui_alert_dialog_description(id=self.desc_id)[
                    _ref_child(self.desc_text)
                ],
                div(cls="actions mt-2")[
                    ui_alert_dialog_close[
                        button(type="button")[_ref_child(self.cancel_label)]
                    ],
                    ui_alert_dialog_close(value="confirm")[
                        button(
                            data["variant"](self.confirm_variant),
                            type="button",
                        )[_ref_child(self.confirm_label)],
                    ],
                ],
            ],
        ].emit_node(
            sink
        )


# ---------------------------------------------------------------------------
# 5. Origin-Inferring Factory Helpers
# ---------------------------------------------------------------------------


def ui_btn[
    L: AnyType, //
](
    var label: L,
    id: StaticString = "",
    btn_type: StaticString = "button",
    variant: StaticString = "",
    disabled: Bool = False,
    focusable_when_disabled: Bool = False,
) -> UiButton[L] where conforms_to(L, Movable) and conforms_to(L, Deinitable):
    return UiButton[L](
        label^,
        id,
        btn_type,
        variant,
        disabled,
        focusable_when_disabled,
    )


def ui_btn[
    L: AnyType, C: Writable, //
](
    var label: L,
    id: StaticString = "",
    btn_type: StaticString = "button",
    variant: StaticString = "",
    *,
    confirm: C,
    disabled: Bool = False,
    focusable_when_disabled: Bool = False,
) -> UiButton[L] where conforms_to(L, Movable) and conforms_to(L, Deinitable):
    return UiButton[L](
        label^,
        id,
        btn_type,
        variant,
        confirm=confirm,
        disabled=disabled,
        focusable_when_disabled=focusable_when_disabled,
    )


def ui_link[
    L: AnyType, h_o: ImmOrigin, //
](
    var label: L,
    href: StringSpan[h_o],
    variant: StaticString = "",
    cls: StaticString = "",
    target: StaticString = "",
    rel: StaticString = "",
) -> UiLinkButton[L] where conforms_to(L, Movable) and conforms_to(
    L, Deinitable
):
    return UiLinkButton[L](label^, href, variant, cls, target, rel)


def ui_data_btn[
    L: AnyType,
    d_o: ImmOrigin,
    //,
    DataAttr: StaticString,
](
    var label: L,
    data_val: StringSpan[d_o],
    variant: StaticString = "",
) -> UiDataButton[DataAttr, L] where conforms_to(L, Movable) and conforms_to(
    L, Deinitable
):
    return UiDataButton[DataAttr, L](label^, data_val, variant)


def ui_data_btn[
    L: AnyType,
    C: Writable,
    d_o: ImmOrigin,
    //,
    DataAttr: StaticString,
](
    var label: L,
    data_val: StringSpan[d_o],
    variant: StaticString = "",
    *,
    confirm: C,
) -> UiDataButton[DataAttr, L] where conforms_to(L, Movable) and conforms_to(
    L, Deinitable
):
    return UiDataButton[DataAttr, L](label^, data_val, variant, confirm=confirm)


def ui_badge[
    T: AnyType, c_o: ImmOrigin = ImmStaticOrigin, //
](
    var text: T,
    cls: StringSpan[c_o] = StaticString(""),
    id: StaticString = "",
) -> Badge[T] where conforms_to(T, Movable) and conforms_to(T, Deinitable):
    return Badge[T](text^, cls, id)


def ui_stat[
    L: AnyType, V: AnyType, //
](
    var label: L,
    var val: V,
    *,
    val_id: StaticString = "",
) -> StatCard[L, V] where (
    conforms_to(L, Movable)
    and conforms_to(L, Deinitable)
    and conforms_to(V, Movable)
    and conforms_to(V, Deinitable)
):
    return StatCard[L, V](label^, val^, val_id=val_id)


def ui_stat[
    L: AnyType, V: AnyType, S: Writable, //
](
    var label: L,
    var val: V,
    sub: S,
    val_id: StaticString = "",
) -> StatCard[L, V] where (
    conforms_to(L, Movable)
    and conforms_to(L, Deinitable)
    and conforms_to(V, Movable)
    and conforms_to(V, Deinitable)
):
    return StatCard[L, V](label^, val^, sub, val_id)


def ui_banner(id: StaticString) -> StatusBanner:
    return StatusBanner(id)


def ui_progress[
    L: AnyType, v_o: ImmOrigin = ImmStaticOrigin, //
](
    var label: L,
    val: StringSpan[v_o] = StaticString(""),
    show_value: Bool = True,
) -> UiProgress[L] where conforms_to(L, Movable) and conforms_to(L, Deinitable):
    return UiProgress[L](label^, val, show_value)


def ui_meter[
    L: AnyType, v_o: ImmOrigin, m_o: ImmOrigin, //
](
    id: StaticString,
    var label: L,
    val: StringSpan[v_o],
    max_val: StringSpan[m_o],
) -> UiMeter[L] where conforms_to(L, Movable) and conforms_to(L, Deinitable):
    return UiMeter[L](id, label^, val, max_val)


def ui_select_custom[
    Items: HtmlNode, d_o: ImmOrigin, //
](
    id: StaticString,
    default_val: StringSpan[d_o],
    var items: Items,
) -> UiSelectCustom[Items]:
    return UiSelectCustom[Items](id, default_val, items^)


def ui_text[o: ImmOrigin, //](content: StringSpan[o]) -> TextNode[o]:
    """Zero-copy origin-inferred `TextNode` helper accepting `String`, `StaticString`, or `StringSpan`.
    """
    return TextNode[o](content)
