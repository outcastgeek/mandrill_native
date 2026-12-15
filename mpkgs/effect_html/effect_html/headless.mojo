"""Tier B: Foldkit `packages/ui`-inspired headless attribute-bag primitives.

Demonstrates the zero-allocation, layout-inverted component architecture for future
`mpkgs/web_components`: primitives compute ARIA bindings, semantic roles, keyboard
handlers, and Datastar expressions into spreadable `AttrBag`s, and consumers own
all layout and styling via tuple spreading (with automatic `class`/`style`/`data-on:*` merge).
"""

from std.collections.string import StringSpan
from .attrs import AttrBag
from .elements import HtmlNode


# ---------------------------------------------------------------------------
# 1. Headless Text Field (`headless_text_field` + `to_view`)
# ---------------------------------------------------------------------------

# Exact attribute counts emitted by `headless_text_field`:
# - label: `for` (1)
# - input: `id`, `type`, `name`, `aria-invalid`, `data-invalid`, `aria-describedby`,
#          `data-bind`, `disabled`, `readonly`, `required` (10)
# - description: `id` (1)
comptime HEADLESS_FIELD_LABEL_CAP = 1
comptime HEADLESS_FIELD_INPUT_CAP = 10
comptime HEADLESS_FIELD_DESC_CAP = 1


struct HeadlessFieldAttrs[
    origin: ImmOrigin,
    LabelCap: Int = HEADLESS_FIELD_LABEL_CAP,
    InputCap: Int = HEADLESS_FIELD_INPUT_CAP,
    DescCap: Int = HEADLESS_FIELD_DESC_CAP,
](Copyable, Movable):
    """Computed ARIA + Datastar attribute bags for an accessible text field."""

    var label_attrs: AttrBag[Self.origin, Self.LabelCap]
    var input_attrs: AttrBag[Self.origin, Self.InputCap]
    var description_attrs: AttrBag[Self.origin, Self.DescCap]

    def __init__(
        out self,
        var label_attrs: AttrBag[Self.origin, Self.LabelCap],
        var input_attrs: AttrBag[Self.origin, Self.InputCap],
        var description_attrs: AttrBag[Self.origin, Self.DescCap],
    ):
        comptime assert (
            Self.LabelCap >= HEADLESS_FIELD_LABEL_CAP
        ), "HeadlessFieldAttrs LabelCap must be >= 1"
        comptime assert (
            Self.InputCap >= HEADLESS_FIELD_INPUT_CAP
        ), "HeadlessFieldAttrs InputCap must be >= 10"
        comptime assert (
            Self.DescCap >= HEADLESS_FIELD_DESC_CAP
        ), "HeadlessFieldAttrs DescCap must be >= 1"
        self.label_attrs = label_attrs^
        self.input_attrs = input_attrs^
        self.description_attrs = description_attrs^

    def into_parts(
        deinit self,
    ) -> Tuple[
        AttrBag[Self.origin, Self.LabelCap],
        AttrBag[Self.origin, Self.InputCap],
        AttrBag[Self.origin, Self.DescCap],
    ]:
        """Destructure into `(label_attrs, input_attrs, description_attrs)` with zero copies.
        """
        return (
            self.label_attrs^,
            self.input_attrs^,
            self.description_attrs^,
        )


def _static_as_origin[o: ImmOrigin](s: StaticString) -> StringSpan[o]:
    """Rebind an immutable static literal slice to any narrower immutable origin `o`.
    """
    var raw = s.as_bytes()
    if len(raw) == 0:
        return StringSpan[o]()
    return StringSpan[o](
        unsafe_from_utf8=Span[mut=False, UInt8, o](
            unsafe_ptr=Pointer[UInt8, o](
                unsafe_from_address=Int(raw.unsafe_ptr())
            ),
            length=len(raw),
        )
    )


def headless_text_field[
    o: ImmOrigin,
    LabelCap: Int = HEADLESS_FIELD_LABEL_CAP,
    InputCap: Int = HEADLESS_FIELD_INPUT_CAP,
    DescCap: Int = HEADLESS_FIELD_DESC_CAP,
](
    id: StringSpan[o],
    input_type: StringSpan[o] = _static_as_origin[o]("text"),
    name: StringSpan[o] = StringSpan[o](),
    bind_signal: StringSpan[o] = StringSpan[o](),
    description_id: StringSpan[o] = StringSpan[o](),
    is_invalid: Bool = False,
    is_disabled: Bool = False,
    is_readonly: Bool = False,
    is_required: Bool = False,
) -> HeadlessFieldAttrs[o, LabelCap, InputCap, DescCap]:
    """Compute `id`, `for`, `aria-invalid`, `aria-describedby`, and `data-bind` bags.
    """
    comptime assert (
        LabelCap >= HEADLESS_FIELD_LABEL_CAP
    ), "headless_text_field LabelCap must be >= 1"
    comptime assert (
        InputCap >= HEADLESS_FIELD_INPUT_CAP
    ), "headless_text_field InputCap must be >= 10"
    comptime assert (
        DescCap >= HEADLESS_FIELD_DESC_CAP
    ), "headless_text_field DescCap must be >= 1"

    var label_bag = AttrBag[o, LabelCap]()
    _ = label_bag.push(_static_as_origin[o]("for"), id)

    var input_bag = AttrBag[o, InputCap]()
    _ = input_bag.push(_static_as_origin[o]("id"), id)
    if len(input_type.as_bytes()) > 0:
        _ = input_bag.push(_static_as_origin[o]("type"), input_type)
    if len(name.as_bytes()) > 0:
        _ = input_bag.push(_static_as_origin[o]("name"), name)
    if is_invalid:
        _ = input_bag.push(
            _static_as_origin[o]("aria-invalid"), _static_as_origin[o]("true")
        )
        _ = input_bag.push(
            _static_as_origin[o]("data-invalid"), StringSpan[o]()
        )
    if len(description_id.as_bytes()) > 0:
        _ = input_bag.push(
            _static_as_origin[o]("aria-describedby"), description_id
        )
    if len(bind_signal.as_bytes()) > 0:
        _ = input_bag.push(_static_as_origin[o]("data-bind"), bind_signal)
    if is_disabled:
        _ = input_bag.push_bool(_static_as_origin[o]("disabled"), True)
    if is_readonly:
        _ = input_bag.push_bool(_static_as_origin[o]("readonly"), True)
    if is_required:
        _ = input_bag.push_bool(_static_as_origin[o]("required"), True)

    var desc_bag = AttrBag[o, DescCap]()
    if len(description_id.as_bytes()) > 0:
        _ = desc_bag.push(_static_as_origin[o]("id"), description_id)

    return HeadlessFieldAttrs[o, LabelCap, InputCap, DescCap](
        label_bag^, input_bag^, desc_bag^
    )


def headless_text_field_view[
    o: ImmOrigin,
    Node: HtmlNode,
    to_view: def(var HeadlessFieldAttrs[o]) thin -> Node,
](
    id: StringSpan[o],
    input_type: StringSpan[o] = _static_as_origin[o]("text"),
    name: StringSpan[o] = StringSpan[o](),
    bind_signal: StringSpan[o] = StringSpan[o](),
    description_id: StringSpan[o] = StringSpan[o](),
    is_invalid: Bool = False,
    is_disabled: Bool = False,
    is_readonly: Bool = False,
    is_required: Bool = False,
) -> Node:
    """Foldkit-style `to_view` layout-inverted text field primitive."""
    var attrs = headless_text_field[o](
        id=id,
        input_type=input_type,
        name=name,
        bind_signal=bind_signal,
        description_id=description_id,
        is_invalid=is_invalid,
        is_disabled=is_disabled,
        is_readonly=is_readonly,
        is_required=is_required,
    )
    return to_view(attrs^)


# ---------------------------------------------------------------------------
# 2. Headless Dialog (`headless_dialog` + `to_view`)
# ---------------------------------------------------------------------------

# Exact attribute counts emitted by `headless_dialog`:
# - dialog: `id`, `role`, `aria-modal`, `aria-labelledby`, `aria-describedby`,
#           `data-show`, `data-on:keydown__window` (7)
# - title: `id` (1)
# - description: `id` (1)
# - close button: `type`, `aria-label`, `data-on:click` (3)
comptime HEADLESS_DIALOG_CONTAINER_CAP = 7
comptime HEADLESS_DIALOG_TITLE_CAP = 1
comptime HEADLESS_DIALOG_DESC_CAP = 1
comptime HEADLESS_DIALOG_CLOSE_CAP = 3


struct HeadlessDialogAttrs[
    origin: ImmOrigin,
    DialogCap: Int = HEADLESS_DIALOG_CONTAINER_CAP,
    TitleCap: Int = HEADLESS_DIALOG_TITLE_CAP,
    DescCap: Int = HEADLESS_DIALOG_DESC_CAP,
    CloseCap: Int = HEADLESS_DIALOG_CLOSE_CAP,
](Copyable, Movable):
    """Computed ARIA + Datastar attribute bags for an accessible modal/non-modal dialog.
    """

    var dialog_attrs: AttrBag[Self.origin, Self.DialogCap]
    var title_attrs: AttrBag[Self.origin, Self.TitleCap]
    var description_attrs: AttrBag[Self.origin, Self.DescCap]
    var close_button_attrs: AttrBag[Self.origin, Self.CloseCap]

    def __init__(
        out self,
        var dialog_attrs: AttrBag[Self.origin, Self.DialogCap],
        var title_attrs: AttrBag[Self.origin, Self.TitleCap],
        var description_attrs: AttrBag[Self.origin, Self.DescCap],
        var close_button_attrs: AttrBag[Self.origin, Self.CloseCap],
    ):
        comptime assert (
            Self.DialogCap >= HEADLESS_DIALOG_CONTAINER_CAP
        ), "HeadlessDialogAttrs DialogCap must be >= 7"
        comptime assert (
            Self.TitleCap >= HEADLESS_DIALOG_TITLE_CAP
        ), "HeadlessDialogAttrs TitleCap must be >= 1"
        comptime assert (
            Self.DescCap >= HEADLESS_DIALOG_DESC_CAP
        ), "HeadlessDialogAttrs DescCap must be >= 1"
        comptime assert (
            Self.CloseCap >= HEADLESS_DIALOG_CLOSE_CAP
        ), "HeadlessDialogAttrs CloseCap must be >= 3"
        self.dialog_attrs = dialog_attrs^
        self.title_attrs = title_attrs^
        self.description_attrs = description_attrs^
        self.close_button_attrs = close_button_attrs^

    def into_parts(
        deinit self,
    ) -> Tuple[
        AttrBag[Self.origin, Self.DialogCap],
        AttrBag[Self.origin, Self.TitleCap],
        AttrBag[Self.origin, Self.DescCap],
        AttrBag[Self.origin, Self.CloseCap],
    ]:
        """Destructure into `(dialog_attrs, title_attrs, description_attrs, close_button_attrs)` with zero copies.
        """
        return (
            self.dialog_attrs^,
            self.title_attrs^,
            self.description_attrs^,
            self.close_button_attrs^,
        )


def headless_dialog[
    o: ImmOrigin,
    DialogCap: Int = HEADLESS_DIALOG_CONTAINER_CAP,
    TitleCap: Int = HEADLESS_DIALOG_TITLE_CAP,
    DescCap: Int = HEADLESS_DIALOG_DESC_CAP,
    CloseCap: Int = HEADLESS_DIALOG_CLOSE_CAP,
](
    id: StringSpan[o],
    title_id: StringSpan[o],
    show_expr: StringSpan[o],
    on_escape_expr: StringSpan[o],
    close_label: StringSpan[o],
    close_expr: StringSpan[o] = StringSpan[o](),
    description_id: StringSpan[o] = StringSpan[o](),
    modal: Bool = True,
) -> HeadlessDialogAttrs[o, DialogCap, TitleCap, DescCap, CloseCap]:
    """Compute `role=\"dialog\"`, `aria-modal`, `aria-labelledby`, `data-show`, and `data-on:keydown__window`.
    """
    comptime assert (
        DialogCap >= HEADLESS_DIALOG_CONTAINER_CAP
    ), "headless_dialog DialogCap must be >= 7"
    comptime assert (
        TitleCap >= HEADLESS_DIALOG_TITLE_CAP
    ), "headless_dialog TitleCap must be >= 1"
    comptime assert (
        DescCap >= HEADLESS_DIALOG_DESC_CAP
    ), "headless_dialog DescCap must be >= 1"
    comptime assert (
        CloseCap >= HEADLESS_DIALOG_CLOSE_CAP
    ), "headless_dialog CloseCap must be >= 3"

    var dialog_bag = AttrBag[o, DialogCap]()
    _ = dialog_bag.push(_static_as_origin[o]("id"), id)
    _ = dialog_bag.push(
        _static_as_origin[o]("role"), _static_as_origin[o]("dialog")
    )
    _ = dialog_bag.push(
        _static_as_origin[o]("aria-modal"),
        _static_as_origin[o]("true") if modal else _static_as_origin[o](
            "false"
        ),
    )
    if len(title_id.as_bytes()) > 0:
        _ = dialog_bag.push(_static_as_origin[o]("aria-labelledby"), title_id)
    if len(description_id.as_bytes()) > 0:
        _ = dialog_bag.push(
            _static_as_origin[o]("aria-describedby"), description_id
        )
    if len(show_expr.as_bytes()) > 0:
        _ = dialog_bag.push(_static_as_origin[o]("data-show"), show_expr)
    if len(on_escape_expr.as_bytes()) > 0:
        _ = dialog_bag.push_event(
            _static_as_origin[o]("data-on:keydown__window"), on_escape_expr
        )

    var title_bag = AttrBag[o, TitleCap]()
    if len(title_id.as_bytes()) > 0:
        _ = title_bag.push(_static_as_origin[o]("id"), title_id)

    var desc_bag = AttrBag[o, DescCap]()
    if len(description_id.as_bytes()) > 0:
        _ = desc_bag.push(_static_as_origin[o]("id"), description_id)

    var close_bag = AttrBag[o, CloseCap]()
    _ = close_bag.push(
        _static_as_origin[o]("type"), _static_as_origin[o]("button")
    )
    if len(close_label.as_bytes()) > 0:
        _ = close_bag.push(_static_as_origin[o]("aria-label"), close_label)
    if len(close_expr.as_bytes()) > 0:
        _ = close_bag.push_event(
            _static_as_origin[o]("data-on:click"), close_expr
        )

    return HeadlessDialogAttrs[o, DialogCap, TitleCap, DescCap, CloseCap](
        dialog_bag^, title_bag^, desc_bag^, close_bag^
    )


def headless_dialog_view[
    o: ImmOrigin,
    Node: HtmlNode,
    to_view: def(var HeadlessDialogAttrs[o]) thin -> Node,
](
    id: StringSpan[o],
    title_id: StringSpan[o],
    show_expr: StringSpan[o],
    on_escape_expr: StringSpan[o],
    close_label: StringSpan[o],
    close_expr: StringSpan[o] = StringSpan[o](),
    description_id: StringSpan[o] = StringSpan[o](),
    modal: Bool = True,
) -> Node:
    """Foldkit-style `to_view` layout-inverted dialog primitive."""
    var attrs = headless_dialog[o](
        id=id,
        title_id=title_id,
        show_expr=show_expr,
        on_escape_expr=on_escape_expr,
        close_label=close_label,
        close_expr=close_expr,
        description_id=description_id,
        modal=modal,
    )
    return to_view(attrs^)
