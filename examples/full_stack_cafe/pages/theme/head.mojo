"""Pure-Mojo `effect_html` `<head>` `HtmlNode` linking Vite CSS/JS, SEO hreflang links, CSP nonce meta, and JSON payloads."""

from std.collections.string import StringSpan
from effect_html import (
    HtmlBuilder,
    HtmlNode,
    HtmlSink,
    either,
    head,
    link,
    meta,
    title,
    when,
)
from effect_server_web import EmbeddedViteAssets, WebHtmlContext
from mer import seo_locale_links
from ...i18n import CafeI18n
from ...routes import CAFE_STATIC_PREFIX

comptime CAFE_VITE_ASSETS = EmbeddedViteAssets[
    "public/static", CAFE_STATIC_PREFIX
]


@inline(.always)
def cafe_css_href() -> StaticString:
    """Resolve the hashed Vite CSS stylesheet URL zero-copy from `.rodata`."""
    return CAFE_VITE_ASSETS.asset_url["assets/styles/cafe.css"]()


struct CafeHeadNode[
    t_origin: ImmOrigin,
    b_origin: ImmOrigin,
    m_origin: ImmOrigin = ImmStaticOrigin,
    orig_origin: ImmOrigin = ImmStaticOrigin,
    path_origin: ImmOrigin = ImmStaticOrigin,
](HtmlNode):
    """Composable `<head>` node with Vite CSS/ESM JS, SEO canonical/hreflang links, ui-sdk CSP nonce meta, and JSON data.
    """

    var ctx: WebHtmlContext
    var title: StringSpan[Self.t_origin]
    var bootstrap_json: StringSpan[Self.b_origin]
    var script_src: StaticString
    var menu_json: StringSpan[Self.m_origin]
    var origin: StringSpan[Self.orig_origin]
    var current_path: StringSpan[Self.path_origin]

    def __init__(
        out self,
        ctx: WebHtmlContext,
        title: StringSpan[Self.t_origin],
        bootstrap_json: StringSpan[Self.b_origin],
        script_src: StaticString = "",
        menu_json: StringSpan[Self.m_origin] = StaticString(""),
        origin: StringSpan[Self.orig_origin] = StaticString(""),
        current_path: StringSpan[Self.path_origin] = StaticString(""),
    ):
        self.ctx = ctx.copy()
        self.title = title
        self.bootstrap_json = bootstrap_json
        self.script_src = script_src
        self.menu_json = menu_json
        self.origin = origin
        self.current_path = current_path

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        var sec = HtmlBuilder.with_nonce(self.ctx.nonce)
        var has_nonce = self.ctx.nonce.byte_length() > 0
        var has_bootstrap = len(self.bootstrap_json.as_bytes()) > 0
        var has_menu = len(self.menu_json.as_bytes()) > 0
        var has_script = len(self.script_src.as_bytes()) > 0
        var has_seo = len(self.current_path.as_bytes()) > 0

        head[
            meta(charset="utf-8"),
            meta(
                name="viewport", content="width=device-width, initial-scale=1"
            ),
            either(has_nonce, sec.csp_nonce_meta(), meta(property="csp-nonce")),
            title[self.title],
            when(has_seo)[
                seo_locale_links[CafeI18n](
                    self.origin,
                    self.current_path,
                    self.ctx.locale.copy(),
                    StaticString("en-US"),
                ),
            ],
            link(rel="icon", href="data:,"),
            link(rel="stylesheet", href=cafe_css_href()),
            when(has_bootstrap)[
                sec.script_json_data(self.bootstrap_json, id="cafe-page-data"),
            ],
            when(has_menu)[
                sec.script_json_data(self.menu_json, id="cafe-menu-data"),
            ],
            when(has_script)[sec.script_src(self.script_src, module=True),],
        ].emit_node(sink)


def cafe_head[
    t_o: ImmOrigin,
    b_o: ImmOrigin,
    m_o: ImmOrigin = ImmStaticOrigin,
    orig_o: ImmOrigin = ImmStaticOrigin,
    path_o: ImmOrigin = ImmStaticOrigin,
    //,
](
    ctx: WebHtmlContext,
    title: StringSpan[t_o],
    bootstrap_json: StringSpan[b_o],
    script_src: StaticString = "",
    menu_json: StringSpan[m_o] = StaticString(""),
    origin: StringSpan[orig_o] = StaticString(""),
    current_path: StringSpan[path_o] = StaticString(""),
) -> CafeHeadNode[t_o, b_o, m_o, orig_o, path_o]:
    """Origin-inferred factory for `CafeHeadNode`."""
    return CafeHeadNode[t_o, b_o, m_o, orig_o, path_o](
        ctx, title, bootstrap_json, script_src, menu_json, origin, current_path
    )
