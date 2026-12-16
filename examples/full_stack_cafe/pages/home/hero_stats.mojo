"""Hero banner and live memory/request/order/cache stats `HtmlNode`s for `GET /{lang}`."""

from std.collections.string import StringSpan
from effect_html import (
    HtmlNode,
    HtmlSink,
    div,
    frag,
    h1,
    p,
    section,
    span,
)
from ...i18n import CafeTranslator
from ..theme import ui_link, ui_stat


@fieldwise_init
struct HomeHeroNode[tr_o: ImmOrigin, r_origin: ImmOrigin, o_origin: ImmOrigin](
    HtmlNode
):
    var tr: CafeTranslator[Self.tr_o]
    var roast_batch: StringSpan[Self.r_origin]
    var orders_summary: StringSpan[Self.o_origin]

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        var menu_href = self.tr.path["menu"]()
        var login_href = self.tr.path["login_page"]()
        var pickup_href = self.tr.path["pickup_page"]()
        var dashboard_href = self.tr.path["dashboard_page"]()
        section(cls="hero")[
            span(cls="badge badge-hero")[
                self.roast_batch, " · ", self.orders_summary
            ],
            h1[self.tr.t["home_hero_heading"]()],
            p[self.tr.t["home_hero_desc"]()],
            div(cls="actions")[
                ui_link(
                    self.tr.t["home_cta_menu"](),
                    menu_href,
                    variant="solid",
                ),
                ui_link(
                    self.tr.t["home_cta_login"](),
                    login_href,
                    cls="btn-hero-ghost",
                ),
                ui_link(
                    self.tr.t["home_cta_pickup"](),
                    pickup_href,
                    cls="btn-hero-ghost",
                ),
                ui_link(
                    self.tr.t["home_cta_dashboard"](),
                    dashboard_href,
                    cls="btn-hero-ghost",
                ),
            ],
        ].emit_node(sink)


@fieldwise_init
struct HomeStatsNode[tr_o: ImmOrigin](HtmlNode):
    var tr: CafeTranslator[Self.tr_o]
    var memory_mb: Int
    var requests_served: Int64
    var cache_hits: Int64
    var orders_collected: Int64
    var ws_messages: Int64

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        section(cls="grid-4 mb-4")[
            ui_stat(
                self.tr.t["stat_memory_label"](),
                frag[self.memory_mb, " MiB"],
                self.tr.t["stat_memory_sub"](),
            ),
            ui_stat(
                self.tr.t["stat_requests_label"](),
                self.requests_served,
                self.tr.t["stat_requests_sub"](),
            ),
            ui_stat(
                self.tr.t["stat_pickup_label"](),
                self.orders_collected,
                self.tr.t["stat_pickup_sub"](),
            ),
            ui_stat(
                self.tr.t["stat_cache_ws_label"](),
                frag[self.cache_hits, " / ", self.ws_messages],
                self.tr.t["stat_cache_ws_sub"](),
            ),
        ].emit_node(sink)


def home_hero[
    tr_o: ImmOrigin, r_o: ImmOrigin, o_o: ImmOrigin, //
](
    tr: CafeTranslator[tr_o],
    roast_batch: StringSpan[r_o],
    orders_summary: StringSpan[o_o],
) -> HomeHeroNode[tr_o, r_o, o_o]:
    """Origin-inferred factory for `HomeHeroNode`."""
    return HomeHeroNode[tr_o, r_o, o_o](tr, roast_batch, orders_summary)
