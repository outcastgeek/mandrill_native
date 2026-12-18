"""Pure-Mojo `effect_html` `AuthPageView` content node for `GET /{lang}/login`."""

from effect_html import (
    HtmlNode,
    HtmlSink,
    aria_w,
    attr,
    frag,
    h1,
    header,
    p,
    section,
)
from ...i18n import CafeTranslator
from ..theme import (
    CAFE_VITE_ASSETS,
    UiTabsTab,
    ui_tabs,
    ui_tabs_list,
    ui_tabs_panel,
)
from .register_card import RegisterCardNode
from .session_banner import auth_session_banner
from .signin_card import SigninCardNode


@inline(.always)
def auth_js_src() -> StaticString:
    """Resolve the hashed Vite auth page script URL zero-copy from `.rodata`."""
    return CAFE_VITE_ASSETS.asset_url["assets/js/auth.js"]()


@fieldwise_init
struct AuthPageView[tr_o: ImmOrigin](HtmlNode):
    """Pure sign-in & registration body for `GET /{lang}/login` (composed with `cafe_document | standard_group`).
    """

    var tr: CafeTranslator[Self.tr_o]
    var signed_in_user: String

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        frag[
            header(cls="hero-compact")[
                h1[self.tr.t["login_heading"]()],
                p(cls="muted")[self.tr.t["auth_hero_desc"]()],
            ],
            auth_session_banner(self.tr, self.signed_in_user),
            section(cls="card")[
                ui_tabs(attr["default-value"]("signin"), id="auth-tabs")[
                    ui_tabs_list(
                        aria_w["label"](self.tr.t["auth_tabs_aria"]())
                    )[
                        UiTabsTab("signin", self.tr.t["nav_login"]()),
                        UiTabsTab("register", self.tr.t["auth_tab_register"]()),
                    ],
                    ui_tabs_panel(value="signin")[SigninCardNode(self.tr)],
                    ui_tabs_panel(value="register")[RegisterCardNode(self.tr)],
                ],
            ],
        ].emit_node(sink)
