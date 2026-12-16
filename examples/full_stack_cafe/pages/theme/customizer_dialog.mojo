"""Reusable `@ui-sdk/web` Drink Customizer `<ui-dialog>` `HtmlNode` for `/{lang}` and `/{lang}/menu`."""

from effect_html import HtmlNode, HtmlSink, aria_w, button, div, strong
from ...i18n import CafeTranslator
from .tags import (
    ui_dialog,
    ui_dialog_backdrop,
    ui_dialog_close,
    ui_dialog_content,
    ui_dialog_description,
    ui_dialog_title,
)
from .ui import (
    StatusBanner,
    UiButton,
    UiField,
    UiNumberInputField,
    UiRadioGroup,
    UiSegmented,
    UiSelect,
    UiSwitch,
    UiTextareaField,
    drink_milk_options,
    drink_size_options,
    drink_temp_options,
)


@fieldwise_init
struct DrinkCustomizerDialogNode[tr_o: ImmOrigin](HtmlNode):
    """Modal `<ui-dialog id="drink-customizer-dialog">` driven by `client/assets/js/order_bag.js`.
    """

    var tr: CafeTranslator[Self.tr_o]

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        ui_dialog(
            aria_w["label"](self.tr.t["customizer_aria"]()),
            id="drink-customizer-dialog",
        )[
            ui_dialog_backdrop(hidden=True),
            ui_dialog_content(hidden=True)[
                ui_dialog_title(id="customizer-title")[
                    self.tr.t["customizer_title"]()
                ],
                ui_dialog_description(id="customizer-desc")[
                    self.tr.t["customizer_desc"]()
                ],
                div(cls="customizer-fields")[
                    UiField(
                        self.tr.t["field_size"](),
                        UiSegmented(
                            "customizer-size",
                            "medium",
                            drink_size_options(self.tr),
                        ),
                    ),
                    UiField(
                        self.tr.t["field_temperature"](),
                        UiRadioGroup(
                            "customizer-temp",
                            "hot",
                            drink_temp_options(self.tr),
                        ),
                    ),
                    UiField(
                        self.tr.t["field_milk"](),
                        UiSelect(
                            "customizer-milk",
                            "whole",
                            drink_milk_options(self.tr),
                        ),
                    ),
                    UiField(
                        self.tr.t["field_extra_shot"](),
                        UiSwitch("customizer-extra-shot"),
                        cls="switch-field",
                    ),
                    UiNumberInputField(
                        "customizer-qty",
                        self.tr.t["field_quantity"](),
                        self.tr.t["aria_dec_qty"](),
                        self.tr.t["aria_inc_qty"](),
                    ),
                    UiTextareaField(
                        "customizer-note",
                        self.tr.t["field_barista_note"](),
                        self.tr.t["placeholder_barista_note"](),
                    ),
                ],
                div(cls="price-preview-bar")[
                    strong(id="customizer-price-preview")[
                        self.tr.t["price_preview_default"](),
                    ],
                ],
                StatusBanner("customizer-status"),
                div(cls="actions mt-2")[
                    ui_dialog_close[
                        button(type="button")[self.tr.t["btn_cancel"]()]
                    ],
                    UiButton(
                        self.tr.t["customizer_add_btn"](),
                        id="customizer-add-btn",
                    ),
                    UiButton(
                        self.tr.t["customizer_order_now_btn"](),
                        id="customizer-order-now-btn",
                        variant="solid",
                        confirm=self.tr.t["customizer_order_now_confirm"](),
                    ),
                ],
            ],
        ].emit_node(
            sink
        )
