"""Pure `effect_html` localized drink cards board and CTA `HtmlNode`s for `GET /{lang}/menu`."""

from effect_html import (
    HtmlNode,
    HtmlSink,
    HtmlWriter,
    data,
    div,
    either,
    for_each,
    h2,
    h3,
    li,
    p,
    section,
    ul,
)
from mer import QueryParam, arg, qparam
from ...database import MenuItem
from ...i18n import CafeTranslator
from ..theme import ui_badge, ui_data_btn, ui_link


struct MenuDrinkBoardNode[tr_o: ImmOrigin, origin: ImmOrigin](HtmlNode):
    var tr: CafeTranslator[Self.tr_o]
    var items: Span[mut=False, MenuItem, Self.origin]

    def __init__(
        out self,
        tr: CafeTranslator[Self.tr_o],
        items: Span[mut=False, MenuItem, Self.origin],
    ):
        self.tr = tr
        self.items = items

    def __init__(
        out self,
        tr: CafeTranslator[Self.tr_o],
        ref[Self.origin] items: List[MenuItem],
    ):
        self.tr = tr
        self.items = Span(items)

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        var is_fr_sql = self.tr.is_lang("fr")
        section(id="menu-board")[
            ul(id="menu-items", cls="drink-grid")[
                for_each(
                    self.items,
                    lambda (mut w: HtmlWriter, item: MenuItem) {
                        imm self, is_fr_sql
                    }: w
                    << li(data["slug"](item.slug), cls="drink-card menu-item")[
                        div[
                            div(cls="drink-top")[
                                h2[
                                    either(
                                        is_fr_sql, item.name_fr, item.name_en
                                    )
                                ],
                                ui_badge(
                                    item.formatted_price(), "price-pill price"
                                ),
                            ],
                            p(cls="muted desc")[
                                either(
                                    is_fr_sql,
                                    item.description_fr,
                                    item.description_en,
                                )
                            ],
                        ],
                        div(cls="section-head mb-0 mt-2")[
                            ui_badge(item.slug),
                            ui_data_btn["data-customize-slug"](
                                either(
                                    is_fr_sql,
                                    self.tr.t["btn_order_drink"](
                                        arg["drink"](item.name_fr)
                                    ),
                                    self.tr.t["btn_order_drink"](
                                        arg["drink"](item.name_en)
                                    ),
                                ),
                                item.slug,
                                variant="solid",
                            ),
                        ],
                    ],
                ),
            ],
        ].emit_node(sink)


@fieldwise_init
struct MenuCtaNode[tr_o: ImmOrigin](HtmlNode):
    var tr: CafeTranslator[Self.tr_o]

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        var menu_path = self.tr.path["menu"]()
        var next_q: List[QueryParam] = [qparam("next", menu_path)]
        var login_next_href = self.tr.path["login_page"](query=next_q)
        var pickup_href = self.tr.path["pickup_page"]()
        section(cls="card mt-4")[
            div(cls="section-head mb-0")[
                div[
                    h3[self.tr.t["menu_cta_heading"]()],
                    p(cls="muted")[self.tr.t["menu_cta_desc"]()],
                ],
                div(cls="actions")[
                    ui_link(
                        self.tr.t["menu_cta_signin_btn"](),
                        login_next_href,
                        variant="solid",
                    ),
                    ui_link(
                        self.tr.t["menu_cta_pickup_btn"](),
                        pickup_href,
                    ),
                ],
            ],
        ].emit_node(sink)
