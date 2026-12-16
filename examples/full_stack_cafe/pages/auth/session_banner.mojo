"""Signed-in active session banner `HtmlNode` for `GET /{lang}/login`."""

from std.collections.string import StringSpan
from effect_html import HtmlNode, HtmlSink, div, h2, section, when
from mer import arg
from ...i18n import CafeTranslator
from ..theme import UiButton, ui_badge, ui_link


@fieldwise_init
struct AuthSessionBannerNode[tr_o: ImmOrigin, origin: ImmOrigin](HtmlNode):
    var tr: CafeTranslator[Self.tr_o]
    var signed_in_user: StringSpan[Self.origin]

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        var pickup_href = self.tr.path["pickup_page"]()
        var dashboard_href = self.tr.path["dashboard_page"]()
        when(len(self.signed_in_user.as_bytes()) > 0)[
            section(cls="card")[
                div(cls="section-head mb-0")[
                    div[
                        ui_badge(
                            self.tr.t["auth_active_session_badge"](),
                            "badge badge-ok",
                        ),
                        h2[
                            self.tr.t["auth_signed_in_as"](
                                arg["user"](self.signed_in_user)
                            )
                        ],
                    ],
                    div(cls="actions")[
                        ui_link(
                            self.tr.t["nav_pickup"](),
                            pickup_href,
                            variant="solid",
                        ),
                        ui_link(
                            self.tr.t["home_cta_dashboard"](),
                            dashboard_href,
                        ),
                        UiButton(
                            self.tr.t["btn_sign_out"](),
                            id="auth-logout-btn",
                            variant="destructive",
                            confirm=self.tr.t["confirm_sign_out"](),
                        ),
                    ],
                ],
            ],
        ].emit_node(sink)


def auth_session_banner[
    tr_o: ImmOrigin, o: ImmOrigin, //
](
    tr: CafeTranslator[tr_o], signed_in_user: StringSpan[o]
) -> AuthSessionBannerNode[tr_o, o]:
    """Origin-inferred factory for `AuthSessionBannerNode`."""
    return AuthSessionBannerNode[tr_o, o](tr, signed_in_user)
