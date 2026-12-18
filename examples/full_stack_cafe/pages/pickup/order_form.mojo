"""Interactive CSRF-protected `@ui-sdk/web` coffee ordering & counter pickup forms for `/{lang}/pickup`."""

from std.collections.string import StringSpan
from effect_html import (
    HtmlBuilder,
    HtmlNode,
    HtmlSink,
    HtmlWriter,
    aria_w,
    attr,
    attr_w,
    bool_attr,
    button,
    data,
    data_w,
    div,
    either,
    for_each,
    form,
    h2,
    input,
    label,
    p,
    section,
    strong,
    textarea,
    when,
)
from mer import arg
from ...database import MenuItem
from ...i18n import CafeTranslator
from ...routes import CAFE_ROUTES
from ..theme import (
    StatusBanner,
    UiSelectCustom,
    UiSwitch,
    ui_button,
    ui_field,
    ui_field_label,
    ui_input,
    ui_number_input,
    ui_number_input_control,
    ui_number_input_decrement,
    ui_number_input_group,
    ui_number_input_increment,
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
    ui_tabs,
    ui_tabs_list,
    ui_tabs_panel,
    ui_tabs_tab,
    ui_textarea,
)


@fieldwise_init
struct _MenuSelectOptions[tr_o: ImmOrigin, items_o: ImmOrigin](HtmlNode):
    """Localized `<ui-select-item>` option list for coffee order & counter pickup dropdowns.
    """

    var tr: CafeTranslator[Self.tr_o]
    var items: Span[mut=False, MenuItem, Self.items_o]

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        var use_fr = self.tr.is_lang("fr")
        for_each(
            self.items,
            lambda [bo: MutOrigin, so: MutOrigin](mut w, item) {use_fr}: w
            << ui_select_item(value=item.slug)[
                either(use_fr, item.name_fr, item.name_en),
                " (",
                item.formatted_price(),
                ")",
            ],
        ).emit_node(sink)


struct PickupOrderFormNode[
    tr_o: ImmOrigin, c_origin: ImmOrigin, origin: ImmOrigin
](HtmlNode):
    """Tabbed coffee order & direct bar pickup form card."""

    var tr: CafeTranslator[Self.tr_o]
    var csrf_token: StringSpan[Self.c_origin]
    var items: Span[mut=False, MenuItem, Self.origin]

    def __init__(
        out self,
        tr: CafeTranslator[Self.tr_o],
        csrf_token: StringSpan[Self.c_origin],
        items: Span[mut=False, MenuItem, Self.origin],
    ):
        self.tr = tr
        self.csrf_token = csrf_token
        self.items = items

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        var csrf = HtmlBuilder.with_csrf(self.csrf_token, "_csrf")
        var has_csrf = len(self.csrf_token.as_bytes()) > 0
        var default_slug = self.items[0].slug.copy() if len(
            self.items
        ) > 0 else String("espresso")

        section(cls="card")[
            h2[self.tr.t["pickup_form_heading"]()],
            p(cls="muted")[
                self.tr.t["pickup_form_desc"](
                    arg["orders_path"](CAFE_ROUTES.path["orders"]()),
                    arg["collect_path"](CAFE_ROUTES.path["pickup_collect"]()),
                ),
            ],
            ui_tabs(attr["default-value"]("order"), id="pickup-form-tabs")[
                ui_tabs_list(aria_w["label"](self.tr.t["pickup_modes_aria"]()))[
                    ui_tabs_tab(value="order")[
                        button(type="button")[self.tr.t["pickup_tab_order"]()],
                    ],
                    ui_tabs_tab(value="collect")[
                        button(type="button")[
                            self.tr.t["pickup_tab_collect"]()
                        ],
                    ],
                ],
                ui_tabs_panel(value="order")[
                    form(id="place-order-form", cls="form-stack")[
                        div(cls="grid-2")[
                            ui_field[
                                ui_field_label[
                                    self.tr.t["pickup_field_drink"]()
                                ],
                                UiSelectCustom(
                                    "pickup-order-item",
                                    default_slug,
                                    _MenuSelectOptions(self.tr, self.items),
                                ),
                            ],
                            ui_field[
                                ui_field_label[
                                    self.tr.t["pickup_field_cup_size"]()
                                ],
                                ui_segmented_control(
                                    attr["default-value"]("medium"),
                                    id="pickup-order-size",
                                )[
                                    ui_segmented_control_indicator(),
                                    ui_segmented_control_item(value="small")[
                                        self.tr.t["size_small"]()
                                    ],
                                    ui_segmented_control_item(value="medium")[
                                        self.tr.t["size_medium"]()
                                    ],
                                    ui_segmented_control_item(value="large")[
                                        self.tr.t["size_large"]()
                                    ],
                                ],
                            ],
                        ],
                        div(cls="grid-2")[
                            ui_field[
                                ui_field_label[
                                    self.tr.t["field_temperature"]()
                                ],
                                ui_radio_group(
                                    attr["default-value"]("hot"),
                                    id="pickup-order-temp",
                                    cls="radio-row",
                                )[
                                    label(cls="radio-label")[
                                        ui_radio(value="hot")[
                                            ui_radio_indicator()
                                        ],
                                        self.tr.t["temp_hot"](),
                                    ],
                                    label(cls="radio-label")[
                                        ui_radio(value="iced")[
                                            ui_radio_indicator()
                                        ],
                                        self.tr.t["temp_iced"](),
                                    ],
                                ],
                            ],
                            ui_field[
                                ui_field_label[
                                    self.tr.t["pickup_field_milk"]()
                                ],
                                ui_select(
                                    attr["default-value"]("whole"),
                                    id="pickup-order-milk",
                                )[
                                    ui_select_trigger[
                                        button(type="button")[ui_select_value()]
                                    ],
                                    ui_select_content(hidden=True)[
                                        ui_select_item(value="whole")[
                                            self.tr.t["milk_whole"]()
                                        ],
                                        ui_select_item(value="oat")[
                                            self.tr.t["milk_oat"]()
                                        ],
                                        ui_select_item(value="almond")[
                                            self.tr.t["milk_almond"]()
                                        ],
                                        ui_select_item(value="none")[
                                            self.tr.t["milk_none"]()
                                        ],
                                    ],
                                ],
                            ],
                        ],
                        div(cls="grid-2")[
                            ui_field(cls="switch-field")[
                                ui_field_label[self.tr.t["field_extra_shot"]()],
                                UiSwitch("pickup-order-extra-shot"),
                            ],
                            ui_field[
                                ui_number_input(
                                    attr["default-value"]("1"),
                                    attr["min"]("1"),
                                    attr["max"]("10"),
                                    id="pickup-order-qty",
                                )[
                                    ui_field_label[
                                        self.tr.t["pickup_field_qty"]()
                                    ],
                                    ui_number_input_group[
                                        ui_number_input_decrement[
                                            button(
                                                aria_w["label"](
                                                    self.tr.t[
                                                        "pickup_aria_dec_qty"
                                                    ]()
                                                ),
                                                type="button",
                                            )["-"],
                                        ],
                                        ui_number_input_control[
                                            input(
                                                aria_w["label"](
                                                    self.tr.t[
                                                        "pickup_field_qty"
                                                    ]()
                                                ),
                                            ),
                                        ],
                                        ui_number_input_increment[
                                            button(
                                                aria_w["label"](
                                                    self.tr.t[
                                                        "pickup_aria_inc_qty"
                                                    ]()
                                                ),
                                                type="button",
                                            )["+"],
                                        ],
                                    ],
                                ],
                            ],
                        ],
                        ui_field[
                            ui_field_label[self.tr.t["field_barista_note"]()],
                            ui_textarea(id="pickup-order-note")[
                                textarea(
                                    StaticString(""),
                                    attr["maxlength"]("200"),
                                    attr_w["placeholder"](
                                        self.tr.t["pickup_placeholder_note"]()
                                    ),
                                    rows="2",
                                ),
                            ],
                        ],
                        div(cls="section-head mb-0")[
                            strong(id="pickup-price-preview")[
                                self.tr.t["price_preview_default"](),
                            ],
                            ui_button(
                                bool_attr["focusable-when-disabled"](True),
                                data_w["agent-confirm"](
                                    self.tr.t["pickup_submit_order_confirm"]()
                                ),
                                id="place-order-submit-btn",
                            )[
                                button(data["variant"]("solid"), type="submit")[
                                    self.tr.t["pickup_submit_order_btn"]()
                                ],
                            ],
                        ],
                        StatusBanner("place-order-status"),
                    ],
                ],
                ui_tabs_panel(value="collect")[
                    form(id="collect-form", cls="form-stack")[
                        when(has_csrf)[csrf.csrf_hidden_input()],
                        div(cls="grid-2")[
                            ui_field[
                                ui_field_label[
                                    self.tr.t["pickup_field_counter_drink"]()
                                ],
                                UiSelectCustom(
                                    "collect-item",
                                    default_slug,
                                    _MenuSelectOptions(self.tr, self.items),
                                ),
                            ],
                            ui_field[
                                ui_field_label[
                                    self.tr.t["pickup_field_counter_note"]()
                                ],
                                ui_input(id="collect-note")[
                                    input(
                                        attr_w["placeholder"](
                                            self.tr.t[
                                                "pickup_placeholder_counter_note"
                                            ]()
                                        ),
                                        type="text",
                                        name="note",
                                    ),
                                ],
                            ],
                        ],
                        div(cls="actions")[
                            ui_button(
                                bool_attr["focusable-when-disabled"](True),
                                data_w["agent-confirm"](
                                    self.tr.t["pickup_submit_collect_confirm"]()
                                ),
                                id="collect-submit-btn",
                            )[
                                button(data["variant"]("solid"), type="submit")[
                                    self.tr.t["pickup_submit_collect_btn"]()
                                ],
                            ],
                        ],
                        StatusBanner("collect-status"),
                    ],
                ],
            ],
        ].emit_node(sink)


def pickup_order_form[
    tr_o: ImmOrigin, c_o: ImmOrigin, items_o: ImmOrigin, //
](
    tr: CafeTranslator[tr_o],
    csrf_token: StringSpan[c_o],
    items: Span[mut=False, MenuItem, items_o],
) -> PickupOrderFormNode[tr_o, c_o, items_o]:
    """Origin-inferred factory for `PickupOrderFormNode`."""
    return PickupOrderFormNode[tr_o, c_o, items_o](tr, csrf_token, items)
