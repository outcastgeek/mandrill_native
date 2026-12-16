"""Pure-Mojo `effect_html` `MenuPageView` content node for `GET /{lang}/menu`."""

from effect_html import HtmlNode, HtmlSink, frag
from vite_manifest import asset_url
from ...database import MenuItem
from ...i18n import CafeTranslator
from ...routes import CAFE_ROUTES
from .cards import MenuCtaNode, MenuDrinkBoardNode
from .header import menu_header

comptime MENU_JS_SRC: StaticString = CAFE_ROUTES.static_path_const[
    "static", asset_url["assets/js/menu.js"]()
]()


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
            MenuDrinkBoardNode(self.tr, self.items),
            MenuCtaNode(self.tr),
        ].emit_node(sink)
