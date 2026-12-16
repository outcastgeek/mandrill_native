"""Pure-Mojo `effect_html` availability probe signals and live SSE/WS console `HtmlNode`s."""

from effect_html import (
    HtmlNode,
    HtmlSink,
    HtmlWriter,
    a,
    button,
    data,
    div,
    for_each,
    h2,
    li,
    p,
    pre,
    section,
    strong,
    ul,
)
from effect_server_web import (
    AvailabilityReport,
    ProbeResult,
    SIGNAL_AVAILABLE,
    signal_state_name,
)
from mer import arg
from ...i18n import CafeTranslator
from ...routes import CAFE_ROUTES
from ..theme import ui_badge, ui_button

comptime _HEALTH_PATH: StaticString = CAFE_ROUTES.path["health"]()
comptime _READY_PATH: StaticString = CAFE_ROUTES.path["ready"]()
comptime _LIVE_PATH: StaticString = CAFE_ROUTES.path["live"]()
comptime _DASHBOARD_STREAM_PATH: StaticString = CAFE_ROUTES.path[
    "dashboard_stream"
]()
comptime _WS_ORDERS_PATH: StaticString = CAFE_ROUTES.path["ws_orders"]()


struct DashboardProbesNode[tr_o: ImmOrigin, origin: ImmOrigin](HtmlNode):
    var tr: CafeTranslator[Self.tr_o]
    var availability: Pointer[AvailabilityReport, Self.origin]

    def __init__(
        out self,
        tr: CafeTranslator[Self.tr_o],
        availability: Pointer[AvailabilityReport, Self.origin],
    ):
        self.tr = tr
        self.availability = availability

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        section(cls="card")[
            div(cls="section-head")[
                h2[self.tr.t["probes_heading"]()],
                div(cls="actions")[
                    ui_button[
                        a(href=_HEALTH_PATH)[
                            self.tr.t["probes_json_link"](
                                arg["path"](_HEALTH_PATH)
                            ),
                        ],
                    ],
                    ui_button[
                        a(href=_READY_PATH)[
                            self.tr.t["probes_json_link"](
                                arg["path"](_READY_PATH)
                            ),
                        ],
                    ],
                    ui_button[
                        a(href=_LIVE_PATH)[
                            self.tr.t["probes_json_link"](
                                arg["path"](_LIVE_PATH)
                            ),
                        ],
                    ],
                ],
            ],
            ul(cls="order-list")[
                for_each(
                    self.availability[].signals,
                    lambda (mut w: HtmlWriter, sig: ProbeResult): w
                    << li(cls="order-row")[
                        strong[sig.name],
                        ui_badge(
                            signal_state_name(sig.state),
                            StaticString("badge badge-ok") if sig.state
                            == SIGNAL_AVAILABLE else StaticString(
                                "badge badge-warn"
                            ),
                        ),
                    ],
                ),
            ],
        ].emit_node(sink)


struct DashboardConsolesNode[tr_o: ImmOrigin](HtmlNode):
    var tr: CafeTranslator[Self.tr_o]

    def __init__(out self, tr: CafeTranslator[Self.tr_o]):
        self.tr = tr

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        section(cls="grid-2")[
            div(cls="card")[
                div(cls="section-head")[
                    h2[self.tr.t["console_sse_heading"]()],
                    ui_badge(self.tr.t["status_idle"](), id="sse-status"),
                ],
                ui_button(id="sse-refresh-btn")[
                    button(data["variant"]("solid"), type="button")[
                        self.tr.t["console_sse_refresh_btn"](
                            arg["path"](_DASHBOARD_STREAM_PATH)
                        ),
                    ],
                ],
                pre(id="sse-log", cls="console-box")[
                    self.tr.t["console_sse_connecting"](
                        arg["path"](_DASHBOARD_STREAM_PATH)
                    ),
                ],
            ],
            div(cls="card")[
                h2[
                    self.tr.t["console_ws_heading"](
                        arg["path"](_WS_ORDERS_PATH)
                    ),
                ],
                p(cls="muted")[self.tr.t["console_ws_desc"]()],
                ui_button(id="dash-ws-send")[
                    button(type="button")[self.tr.t["console_ws_send_btn"]()],
                ],
                pre(id="dash-ws-log", cls="console-box")[
                    self.tr.t["console_ws_click_prompt"](
                        arg["path"](_WS_ORDERS_PATH)
                    ),
                ],
            ],
        ].emit_node(sink)
