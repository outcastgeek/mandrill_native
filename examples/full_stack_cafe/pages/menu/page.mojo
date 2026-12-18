"""Pure-Mojo `effect_html` `MenuPageView` content node for `GET /{lang}/menu`."""

from effect_html import HtmlNode, HtmlSink, frag
from ...database import MenuItem
from ...i18n import CafeTranslator
from ..theme import CAFE_VITE_ASSETS
from .cards import MenuCtaNode, MenuDrinkBoardNode
from .header import menu_header


@inline(.always)
def menu_js_src() -> StaticString:
    """Resolve the hashed Vite menu page script URL zero-copy from `.rodata`."""
    return CAFE_VITE_ASSETS.asset_url["assets/js/menu.js"]()


@fieldwise_init
struct MenuPageView[tr_o: ImmOrigin](HtmlNode):
    """Pure localized menu body for `GET /{lang}/menu` (composed with `cafe_document | storefront_group`).
    """

    var tr: CafeTranslator[Self.tr_o]
    var items: List[MenuItem]
    var roast_batch: String
    var orders_summary: String

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        frag[
            menu_header(self.tr, self.roast_batch, self.orders_summary),
            MenuDrinkBoardNode(self.tr, Span(self.items)),
            MenuCtaNode(self.tr),
        ].emit_node(sink)
