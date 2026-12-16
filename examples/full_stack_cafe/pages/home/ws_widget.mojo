"""Interactive WebSocket order console `HtmlNode` using `@ui-sdk/web` controls."""

from effect_html import HtmlNode, HtmlSink, div, h2, p, pre, section
from mer import arg
from ...i18n import CafeTranslator
from ...routes import CAFE_ROUTES
from ..theme import UiButton, UiTextInputField, ui_badge

comptime _WS_ORDERS_PATH = CAFE_ROUTES.path["ws_orders"]()


@fieldwise_init
struct HomeWsConsoleNode[tr_o: ImmOrigin](HtmlNode):
    """Composable interactive RFC 6455 WebSocket order ping card."""

    var tr: CafeTranslator[Self.tr_o]

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        section(cls="card")[
            div(cls="section-head")[
                div[
                    h2[
                        self.tr.t["home_ws_heading"](
                            arg["path"](_WS_ORDERS_PATH)
                        )
                    ],
                    p(cls="muted")[self.tr.t["home_ws_desc"]()],
                ],
                ui_badge(self.tr.t["status_idle"](), id="ws-status"),
            ],
            div(cls="ws-controls")[
                UiTextInputField(
                    self.tr.t["home_ws_input_label"](),
                    "ws-msg",
                    input_id="ws-msg-input",
                    field_cls="ws-field",
                    value="ping-order-42",
                ),
                UiButton(
                    self.tr.t["home_ws_send_btn"](),
                    id="ws-send",
                    variant="solid",
                ),
                UiButton(
                    self.tr.t["home_ws_reconnect_btn"](), id="ws-reconnect"
                ),
            ],
            pre(id="ws-log", cls="console-box")[self.tr.t["home_ws_waiting"]()],
        ].emit_node(sink)
