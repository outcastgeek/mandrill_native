"""Pure-Mojo `effect_html` operator Barista Queue `HtmlNode` for `GET /{lang}/dashboard`."""

from effect_html import (
    HtmlNode,
    HtmlSink,
    HtmlWriter,
    article,
    attr,
    button,
    data,
    data_w,
    div,
    either,
    for_each,
    h2,
    p,
    section,
    span,
    strong,
    when,
)
from mer import arg
from ...database import PickupOrder
from ...i18n import CafeTranslator
from ..theme import StatusBanner, ui_badge, ui_button, ui_progress


@fieldwise_init
struct _BaristaOrderCardNode[tr_o: ImmOrigin, ord_o: ImmOrigin](HtmlNode):
    """Single operator barista queue `<article class="order-card">` card."""

    var tr: CafeTranslator[Self.tr_o]
    var order: Pointer[PickupOrder, Self.ord_o]

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        ref ord = self.order[]
        var id_str = String(ord.id)
        var status_cls = String("status-pill status-") + ord.status
        var specs = ord.summary_specs()
        var total = ord.formatted_total_price()
        var prog_val = String(ord.progress_percent())
        var next_status = ord.next_barista_status()
        var has_next = next_status.byte_length() > 0
        var is_preparing = next_status == "preparing"
        article(cls="order-card")[
            div(cls="order-head")[
                strong[
                    "#",
                    ord.id,
                    " · ",
                    ord.item_slug,
                    " x",
                    ord.quantity,
                ],
                ui_badge(ord.status.copy(), status_cls),
            ],
            p(cls="muted")[
                ord.username,
                " · ",
                specs,
                " · ",
                total,
                when(ord.note.byte_length() > 0)[" · ", ord.note],
            ],
            ui_progress(
                self.tr.t["barista_order_progress"](arg["id"](id_str)),
                prog_val,
            ),
            when(has_next)[
                div(cls="actions mt-2")[
                    either(
                        is_preparing,
                        ui_button(
                            attr["data-advance-order-id"](id_str),
                            data_w["agent-confirm"](
                                self.tr.t["barista_start_preparing_confirm"](
                                    arg["id"](id_str)
                                )
                            ),
                        )[
                            button(data["variant"]("solid"), type="button")[
                                self.tr.t["barista_start_preparing"](
                                    arg["id"](id_str)
                                ),
                            ],
                        ],
                        ui_button(
                            attr["data-advance-order-id"](id_str),
                            data_w["agent-confirm"](
                                self.tr.t["barista_mark_ready_confirm"](
                                    arg["id"](id_str)
                                )
                            ),
                        )[
                            button(data["variant"]("solid"), type="button")[
                                self.tr.t["barista_mark_ready"](
                                    arg["id"](id_str)
                                ),
                            ],
                        ],
                    ),
                ],
            ],
        ].emit_node(sink)


def _barista_order_card[
    tr_o: ImmOrigin, ord_o: ImmOrigin, //
](
    tr: CafeTranslator[tr_o], ref[ord_o] ord: PickupOrder
) -> _BaristaOrderCardNode[tr_o, ord_o]:
    return _BaristaOrderCardNode[tr_o, ord_o](tr, Pointer(to=ord))


struct DashboardBaristaQueueNode[tr_o: ImmOrigin, origin: ImmOrigin](HtmlNode):
    """Operator Barista Queue panel with live status advancement (`POST /dashboard/orders/advance`).
    """

    var tr: CafeTranslator[Self.tr_o]
    var orders: Span[mut=False, PickupOrder, Self.origin]

    def __init__(
        out self,
        tr: CafeTranslator[Self.tr_o],
        orders: Span[mut=False, PickupOrder, Self.origin],
    ):
        self.tr = tr
        self.orders = orders

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        section(id="barista-queue", cls="card")[
            div(cls="section-head")[
                div[
                    h2[
                        self.tr.t["barista_queue_title_prefix"](),
                        " (",
                        span(id="barista-open-count")[len(self.orders)],
                        self.tr.t["barista_queue_active_suffix"](),
                        ")",
                    ],
                    p(cls="muted mb-0")[self.tr.t["barista_queue_desc"]()],
                ],
                ui_button(id="barista-refresh-btn")[
                    button(type="button")[self.tr.t["barista_refresh_btn"]()],
                ],
            ],
            StatusBanner("barista-queue-status"),
            div(id="barista-queue-list", cls="order-list")[
                when(len(self.orders) == 0)[
                    p(cls="muted")[self.tr.t["barista_queue_empty"]()],
                ].or_else(
                    for_each(
                        self.orders,
                        lambda (mut w: HtmlWriter, ord: PickupOrder) {
                            imm self
                        }: w
                        << _barista_order_card(self.tr, ord),
                    )
                ),
            ],
        ].emit_node(sink)
