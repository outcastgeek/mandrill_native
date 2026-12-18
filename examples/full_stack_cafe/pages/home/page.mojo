"""Pure-Mojo `effect_html` `HomePageView` content node for `GET /{lang}`."""

from effect_html import HtmlNode, HtmlSink, frag
from ...database import MenuItem
from ...i18n import CafeTranslator
from ..theme import CAFE_VITE_ASSETS
from .drinks import HomeDrinksNode
from .hero_stats import HomeStatsNode, home_hero
from .stack_tour import HomeStackTourNode
from .ws_widget import HomeWsConsoleNode


@inline(.always)
def home_js_src() -> StaticString:
    """Resolve the hashed Vite home page script URL zero-copy from `.rodata`."""
    return CAFE_VITE_ASSETS.asset_url["assets/js/home.js"]()


@fieldwise_init
struct HomePageView[tr_o: ImmOrigin](HtmlNode):
    """Pure landing & storefront body for `GET /{lang}` (composed with `cafe_document | storefront_group`).
    """

    var tr: CafeTranslator[Self.tr_o]
    var items: List[MenuItem]
    var roast_batch: String
    var orders_summary: String
    var memory_mb: Int
    var requests_served: Int64
    var cache_hits: Int64
    var orders_collected: Int64
    var ws_messages: Int64

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        frag[
            home_hero(self.tr, self.roast_batch, self.orders_summary),
            HomeStatsNode(
                self.tr,
                self.memory_mb,
                self.requests_served,
                self.cache_hits,
                self.orders_collected,
                self.ws_messages,
            ),
            HomeDrinksNode(self.tr, Span(self.items)),
            HomeWsConsoleNode(self.tr),
            HomeStackTourNode(self.tr),
        ].emit_node(sink)
