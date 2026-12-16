"""Featured SQL drinks preview grid `HtmlNode` for `GET /{lang}` with Drink Customizer triggers."""

from effect_html import (
    HtmlNode,
    HtmlSink,
    HtmlWriter,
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
from mer import arg
from ...database import MenuItem
from ...i18n import CafeTranslator
from ..theme import ui_badge, ui_data_btn, ui_link


struct HomeDrinksNode[tr_o: ImmOrigin, origin: ImmOrigin](HtmlNode):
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
        var menu_href = self.tr.path["menu"]()
        section(cls="card")[
            div(cls="section-head")[
                div[
                    h2[self.tr.t["home_drinks_heading"]()],
                    p(cls="muted")[self.tr.t["home_drinks_desc"]()],
                ],
                ui_link(self.tr.t["home_drinks_full_menu_btn"](), menu_href),
            ],
            ul(cls="drink-grid")[
                for_each(
                    self.items,
                    lambda (mut w: HtmlWriter, item: MenuItem) {
                        imm self, is_fr_sql
                    }: w
                    << li(cls="drink-card")[
                        div(cls="drink-top")[
                            h3[either(is_fr_sql, item.name_fr, item.name_en)],
                            ui_badge(item.formatted_price(), "price-pill"),
                        ],
                        p(cls="muted")[
                            either(
                                is_fr_sql,
                                item.description_fr,
                                item.description_en,
                            )
                        ],
                        div(cls="actions")[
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
