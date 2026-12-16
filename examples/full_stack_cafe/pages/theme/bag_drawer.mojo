"""Reusable `@ui-sdk/web` persistent Order Bag `<ui-drawer>` `HtmlNode` for `/{lang}` and `/{lang}/menu`."""

from effect_html import (
    HtmlNode,
    HtmlSink,
    aria_w,
    button,
    div,
    frag,
    p,
    span,
    strong,
    ul,
)
from ...i18n import CafeTranslator
from .customizer_dialog import DrinkCustomizerDialogNode
from .tags import (
    ui_drawer,
    ui_drawer_backdrop,
    ui_drawer_close,
    ui_drawer_content,
    ui_drawer_description,
    ui_drawer_title,
)
from .ui import StatusBanner, UiButton


@fieldwise_init
struct OrderBagDrawerNode[tr_o: ImmOrigin](HtmlNode):
    """Persistent Order Bag `<ui-drawer id="order-bag-drawer">` linked from the navbar trigger.
    """

    var tr: CafeTranslator[Self.tr_o]

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        ui_drawer(
            aria_w["label"](self.tr.t["bag_title"]()), id="order-bag-drawer"
        )[
            ui_drawer_backdrop(hidden=True),
            ui_drawer_content(hidden=True)[
                ui_drawer_title[self.tr.t["bag_title"]()],
                ui_drawer_description[self.tr.t["bag_desc"]()],
                p(id="bag-empty-msg", cls="muted")[self.tr.t["bag_empty"]()],
                ul(id="bag-items-list", cls="bag-list"),
                div(cls="bag-summary")[
                    span[self.tr.t["bag_estimated_total"]()],
                    strong(id="bag-total-value")["$0.00"],
                ],
                StatusBanner("bag-status"),
                div(cls="actions mt-2")[
                    ui_drawer_close[
                        button(type="button")[self.tr.t["btn_close"]()]
                    ],
                    UiButton(self.tr.t["bag_clear_btn"](), id="bag-clear-btn"),
                    UiButton(
                        self.tr.t["bag_checkout_btn"](),
                        id="bag-checkout-btn",
                        variant="solid",
                        confirm=self.tr.t["bag_checkout_confirm"](),
                        disabled=True,
                    ),
                ],
            ],
        ].emit_node(
            sink
        )


@fieldwise_init
struct CafeOrderOverlaysNode[tr_o: ImmOrigin](HtmlNode):
    """Combined Drink Customizer `<ui-dialog>` + Order Bag `<ui-drawer>` overlays.
    """

    var tr: CafeTranslator[Self.tr_o]

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        frag[
            DrinkCustomizerDialogNode(self.tr),
            OrderBagDrawerNode(self.tr),
        ].emit_node(sink)
