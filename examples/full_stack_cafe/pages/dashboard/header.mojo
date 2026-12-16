"""Pure-Mojo `effect_html` operator dashboard header banner `HtmlNode` for `GET /{lang}/dashboard`."""

from std.collections.string import StringSpan
from effect_html import (
    HtmlNode,
    HtmlSink,
    button,
    data,
    data_w,
    div,
    h1,
    header,
    p,
    span,
)
from mer import arg
from ...i18n import CafeTranslator
from ..theme import ui_button, ui_link


struct DashboardHeaderNode[tr_o: ImmOrigin, origin: ImmOrigin](HtmlNode):
    var tr: CafeTranslator[Self.tr_o]
    var username: StringSpan[Self.origin]
    var metrics_port: Int

    def __init__(
        out self,
        tr: CafeTranslator[Self.tr_o],
        username: StringSpan[Self.origin],
        metrics_port: Int,
    ):
        self.tr = tr
        self.username = username
        self.metrics_port = metrics_port

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        var metrics_url = (
            String("http://127.0.0.1:") + String(self.metrics_port) + "/metrics"
        )
        header(cls="hero-compact")[
            div(cls="section-head mb-0")[
                div[
                    span(cls="badge badge-ok")[
                        self.tr.t["dashboard_operator_badge"](
                            arg["user"](self.username)
                        ),
                    ],
                    h1[self.tr.t["dashboard_heading"]()],
                    p(cls="muted mb-0")[self.tr.t["dashboard_desc"]()],
                ],
                div(cls="actions")[
                    ui_link(
                        self.tr.t["dashboard_prometheus_btn"](),
                        metrics_url,
                        variant="solid",
                        target="_blank",
                        rel="noopener",
                    ),
                    ui_button(
                        data_w["agent-confirm"](
                            self.tr.t["dashboard_sign_out_confirm"]()
                        ),
                        id="dash-logout-btn",
                    )[
                        button(data["variant"]("destructive"), type="button")[
                            self.tr.t["btn_sign_out"]()
                        ],
                    ],
                ],
            ],
        ].emit_node(sink)


def dashboard_header[
    tr_o: ImmOrigin, o: ImmOrigin, //
](
    tr: CafeTranslator[tr_o], username: StringSpan[o], metrics_port: Int
) -> DashboardHeaderNode[tr_o, o]:
    """Origin-inferred factory for `DashboardHeaderNode`."""
    return DashboardHeaderNode[tr_o, o](tr, username, metrics_port)
