"""Concurrent out-of-order Declarative Shadow DOM slot chunk `HtmlNode`s for `GET /{lang}/pickup/stream`."""

from effect_html import (
    HtmlNode,
    HtmlSink,
    HtmlWriter,
    div,
    either,
    for_each,
    h2,
    li,
    p,
    section,
    strong,
    ul,
    when,
)
from mer import arg_int
from ...database import MenuItem, PickupOrder
from ...i18n import CafeTranslator
from ..theme import ui_badge
from .orders_list import pickup_order_row


@fieldwise_init
struct CafeStreamOrdersSlotNode[tr_o: ImmOrigin](HtmlNode):
    """Slotted `<section slot="active-orders" id="pickup-stream-orders">` chunk.
    """

    var tr: CafeTranslator[Self.tr_o]
    var orders: List[PickupOrder]

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        section(id="pickup-stream-orders", cls="card", slot="active-orders")[
            div(cls="section-head")[
                h2[self.tr.t["stream_orders_heading"]()],
                ui_badge(self.tr.t["stream_orders_badge"](), "badge badge-ok"),
            ],
            when(len(self.orders) == 0)[
                p(cls="muted empty")[self.tr.t["pickup_empty"]()],
            ].or_else(
                ul(id="stream-orders-list", cls="order-list")[
                    for_each(
                        self.orders,
                        lambda (mut w: HtmlWriter, ord: PickupOrder) {
                            imm self
                        }: w
                        << pickup_order_row(
                            self.tr, ord, "order-card stream-order-row", False
                        ),
                    ),
                ]
            ),
        ].emit_node(sink)


@fieldwise_init
struct CafeStreamSpecialsSlotNode[tr_o: ImmOrigin](HtmlNode):
    """Slotted `<section slot="menu-specials" id="pickup-stream-specials">` chunk.
    """

    var tr: CafeTranslator[Self.tr_o]
    var items: List[MenuItem]

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        var use_fr = self.tr.is_lang("fr")
        section(id="pickup-stream-specials", cls="card", slot="menu-specials")[
            div(cls="section-head")[
                h2[self.tr.t["stream_specials_heading"]()],
                ui_badge(
                    self.tr.t["stream_specials_badge"](), "badge badge-ok"
                ),
            ],
            ul(cls="order-list")[
                for_each(
                    self.items,
                    lambda (mut w: HtmlWriter, item: MenuItem) {use_fr}: w
                    << li(cls="order-row")[
                        strong[either(use_fr, item.name_fr, item.name_en)],
                        ui_badge(item.formatted_price(), "price-pill"),
                    ],
                ),
            ],
        ].emit_node(sink)


@fieldwise_init
struct CafeStreamBaristaSlotNode[tr_o: ImmOrigin](HtmlNode):
    """Slotted `<section slot="barista-queue" id="pickup-stream-barista">` chunk.
    """

    var tr: CafeTranslator[Self.tr_o]
    var open_count: Int64

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        var est_min = self.open_count * Int64(2) + Int64(2)
        section(id="pickup-stream-barista", cls="card", slot="barista-queue")[
            div(cls="section-head")[
                h2[self.tr.t["stream_barista_heading"]()],
                ui_badge(self.tr.t["stream_barista_badge"](), "badge badge-ok"),
            ],
            div(cls="stat-value")[self.open_count],
            p(cls="muted mb-0")[
                self.tr.plural["stream_barista_one", "stream_barista_other"](
                    Int(self.open_count), arg_int["wait_min"](Int(est_min))
                ),
            ],
        ].emit_node(sink)


@fieldwise_init
struct CafeStreamSlotFallbackNode[tr_o: ImmOrigin](HtmlNode):
    """Slotted fallback chunk emitted when a concurrent boundary fails or times out.
    """

    var tr: CafeTranslator[Self.tr_o]
    var slot_name: String
    var message: String

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        section(cls="card", slot=self.slot_name)[
            ui_badge(self.tr.t["stream_fallback_badge"](), "badge badge-warn"),
            p(cls="muted mb-0")[self.message],
        ].emit_node(sink)
