"""Reusable Pickup Counter header and persisted SQL orders list `HtmlNode`s with `@ui-sdk/web`."""

from std.collections.string import StringSpan
from effect_html import (
    HtmlNode,
    HtmlSink,
    HtmlWriter,
    a,
    aria_w,
    button,
    data,
    data_w,
    div,
    for_each,
    h1,
    h2,
    header,
    li,
    p,
    section,
    span,
    strong,
    ul,
    when,
)
from mer import arg
from ...database import PickupOrder
from ...i18n import CafeTranslator
from ..theme import (
    ui_alert_dialog,
    ui_alert_dialog_backdrop,
    ui_alert_dialog_close,
    ui_alert_dialog_content,
    ui_alert_dialog_description,
    ui_alert_dialog_title,
    ui_badge,
    ui_button,
    ui_data_btn,
    ui_progress,
)


@fieldwise_init
struct PickupOrderRowNode[tr_o: ImmOrigin, ord_o: ImmOrigin](HtmlNode):
    """Single persisted SQL pickup order `<li>` row with `@ui-sdk/web` progress & actions.
    """

    var tr: CafeTranslator[Self.tr_o]
    var order: Pointer[PickupOrder, Self.ord_o]
    var row_cls: StaticString
    var show_actions: Bool

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        ref ord = self.order[]
        var id_str = String(ord.id)
        var id_tag = String("#") + id_str
        var status_cls = String("status-pill status-") + ord.status
        var specs = ord.summary_specs()
        var total = ord.formatted_total_price()
        var prog_val = String(ord.progress_percent())
        var can_collect = self.show_actions and ord.can_collect()
        var can_cancel = self.show_actions and ord.can_cancel()
        var cancel_label = String("#") + id_str + " (" + ord.item_slug + ")"
        li(cls=self.row_cls)[
            div(cls="order-head")[
                div(cls="actions")[
                    ui_badge(id_tag^),
                    strong[ord.item_slug, " x", ord.quantity],
                    ui_badge(total^, "price-pill"),
                ],
                ui_badge(ord.status.copy(), status_cls),
            ],
            p(cls="muted")[
                specs,
                when(ord.note.byte_length() > 0)[" · ", ord.note],
            ],
            ui_progress(
                self.tr.t["pickup_order_status_label"](arg["id"](id_str)),
                prog_val,
            ),
            when(can_collect or can_cancel)[
                div(cls="actions mt-2")[
                    when(can_collect)[
                        ui_data_btn["data-collect-order-id"](
                            self.tr.t["pickup_mark_collected_btn"](
                                arg["id"](id_str)
                            ),
                            id_str,
                            variant="solid",
                        ),
                    ],
                    when(can_cancel)[
                        ui_button(
                            data["cancel-order-id"](id_str),
                            data["cancel-order-label"](cancel_label),
                            data_w["agent-confirm"](
                                self.tr.t["pickup_cancel_order_confirm"](
                                    arg["id"](id_str)
                                )
                            ),
                        )[
                            button(
                                data["variant"]("destructive"),
                                type="button",
                            )[
                                self.tr.t["pickup_cancel_order_btn"](
                                    arg["id"](id_str)
                                )
                            ],
                        ],
                    ],
                ],
            ],
        ].emit_node(sink)


def pickup_order_row[
    tr_o: ImmOrigin, ord_o: ImmOrigin, //
](
    tr: CafeTranslator[tr_o],
    ref[ord_o] ord: PickupOrder,
    row_cls: StaticString = "order-card",
    show_actions: Bool = True,
) -> PickupOrderRowNode[tr_o, ord_o]:
    """Origin-inferred factory for one `PickupOrderRowNode`."""
    return PickupOrderRowNode[tr_o, ord_o](
        tr, Pointer(to=ord), row_cls, show_actions
    )


struct PickupHeaderNode[tr_o: ImmOrigin, u_origin: ImmOrigin](HtmlNode):
    var tr: CafeTranslator[Self.tr_o]
    var username: StringSpan[Self.u_origin]

    def __init__(
        out self,
        tr: CafeTranslator[Self.tr_o],
        username: StringSpan[Self.u_origin],
    ):
        self.tr = tr
        self.username = username

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        var stream_path = self.tr.path["pickup_stream"]()
        header(cls="hero-compact")[
            div(cls="section-head mb-0")[
                div[
                    span(cls="badge badge-ok")[
                        self.tr.t["pickup_signed_in_badge"](
                            arg["user"](self.username)
                        ),
                    ],
                    h1[self.tr.t["pickup_heading"](arg["user"](self.username))],
                    p(cls="muted mb-0")[self.tr.t["pickup_header_desc"]()],
                ],
                div(cls="actions")[
                    ui_button[
                        a(href=stream_path)[
                            self.tr.t["pickup_stream_link"](
                                arg["path"](stream_path)
                            ),
                        ],
                    ],
                    ui_button(
                        data_w["agent-confirm"](
                            self.tr.t["confirm_sign_out"]()
                        ),
                        id="pickup-logout-btn",
                    )[
                        button(data["variant"]("destructive"), type="button")[
                            self.tr.t["btn_sign_out"]()
                        ],
                    ],
                ],
            ],
        ].emit_node(sink)


struct PickupOrdersCardNode[tr_o: ImmOrigin, items_origin: ImmOrigin](HtmlNode):
    var tr: CafeTranslator[Self.tr_o]
    var orders: Span[mut=False, PickupOrder, Self.items_origin]

    def __init__(
        out self,
        tr: CafeTranslator[Self.tr_o],
        orders: Span[mut=False, PickupOrder, Self.items_origin],
    ):
        self.tr = tr
        self.orders = orders

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        section(id="pickup-orders", cls="card")[
            div(cls="section-head")[
                h2[self.tr.t["pickup_orders_heading"]()],
                span(cls="badge")[
                    self.tr.plural["pickup_rows_one", "pickup_rows_other"](
                        len(self.orders)
                    ),
                ],
            ],
            when(len(self.orders) == 0)[
                p(cls="muted empty")[self.tr.t["pickup_empty"]()],
            ].or_else(
                ul(id="orders-list", cls="order-list")[
                    for_each(
                        self.orders,
                        lambda (mut w: HtmlWriter, ord: PickupOrder) {
                            imm self
                        }: w
                        << pickup_order_row(self.tr, ord),
                    ),
                ]
            ),
            ui_alert_dialog(
                aria_w["label"](self.tr.t["pickup_cancel_dialog_aria"]()),
                id="cancel-order-dialog",
            )[
                ui_alert_dialog_backdrop(hidden=True),
                ui_alert_dialog_content(hidden=True)[
                    ui_alert_dialog_title[
                        self.tr.t["pickup_cancel_dialog_title"]()
                    ],
                    ui_alert_dialog_description(id="cancel-order-description")[
                        self.tr.t["pickup_cancel_dialog_desc"]()
                    ],
                    div(cls="actions mt-2")[
                        ui_alert_dialog_close[
                            button(type="button")[
                                self.tr.t["pickup_keep_order_btn"]()
                            ],
                        ],
                        ui_alert_dialog_close(value="confirm")[
                            button(
                                data["variant"]("destructive"), type="button"
                            )[self.tr.t["pickup_cancel_confirm_btn"]()],
                        ],
                    ],
                ],
            ],
        ].emit_node(sink)


def pickup_header[
    tr_o: ImmOrigin, u_o: ImmOrigin, //
](tr: CafeTranslator[tr_o], username: StringSpan[u_o]) -> PickupHeaderNode[
    tr_o, u_o
]:
    """Origin-inferred factory for `PickupHeaderNode`."""
    return PickupHeaderNode[tr_o, u_o](tr, username)


def pickup_orders_card[
    tr_o: ImmOrigin, items_o: ImmOrigin, //
](
    tr: CafeTranslator[tr_o],
    orders: Span[mut=False, PickupOrder, items_o],
) -> PickupOrdersCardNode[tr_o, items_o]:
    """Origin-inferred factory for `PickupOrdersCardNode`."""
    return PickupOrdersCardNode[tr_o, items_o](tr, orders)
