"""Pure `effect_html` localized Menu header `HtmlNode` for `GET /{lang}/menu`."""

from std.collections.string import StringSpan
from effect_html import HtmlNode, HtmlSink, div, h1, header, p
from ...i18n import CafeTranslator
from ..theme import ui_badge, ui_link


@fieldwise_init
struct MenuHeaderNode[
    tr_o: ImmOrigin,
    r_origin: ImmOrigin,
    o_origin: ImmOrigin,
](HtmlNode):
    var tr: CafeTranslator[Self.tr_o]
    var roast_batch: StringSpan[Self.r_origin]
    var orders_summary: StringSpan[Self.o_origin]

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        var cur_lang = self.tr.lang()
        var en_var: StaticString = "solid" if cur_lang == "en-US" else ""
        var fr_var: StaticString = "solid" if cur_lang == "fr" else ""
        var fr_ca_var: StaticString = "solid" if cur_lang == "fr-CA" else ""
        var en_href = self.tr.path_for["menu"]("en-US")
        var fr_href = self.tr.path_for["menu"]("fr")
        var fr_ca_href = self.tr.path_for["menu"]("fr-CA")
        header(cls="hero-compact cafe-header")[
            div(cls="section-head")[
                div[
                    h1[self.tr.t["menu_heading"]()],
                    p(cls="muted tagline")[self.tr.t["menu_tagline"]()],
                ],
                div(cls="actions")[
                    ui_link(
                        self.tr.t["lang_en_label"](), en_href, variant=en_var
                    ),
                    ui_link(
                        self.tr.t["lang_fr_label"](), fr_href, variant=fr_var
                    ),
                    ui_link(
                        self.tr.t["lang_fr_ca_label"](),
                        fr_ca_href,
                        variant=fr_ca_var,
                    ),
                ],
            ],
            div(cls="actions")[
                ui_badge(self.roast_batch, "badge badge-ok"),
                ui_badge(self.orders_summary),
                ui_badge(self.tr.t["menu_badge_cache"]()),
                ui_badge(self.tr.t["menu_badge_compression"]()),
            ],
        ].emit_node(sink)


def menu_header[
    tr_o: ImmOrigin, r_o: ImmOrigin, o_o: ImmOrigin, //
](
    tr: CafeTranslator[tr_o],
    roast_batch: StringSpan[r_o],
    orders_summary: StringSpan[o_o],
) -> MenuHeaderNode[tr_o, r_o, o_o]:
    """Origin-inferred factory for `MenuHeaderNode`."""
    return MenuHeaderNode[tr_o, r_o, o_o](tr, roast_batch, orders_summary)
