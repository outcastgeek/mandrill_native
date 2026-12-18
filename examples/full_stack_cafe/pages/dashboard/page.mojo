"""Pure-Mojo `effect_html` `DashboardPageView` content node for `GET /{lang}/dashboard`."""

from effect_html import HtmlNode, HtmlSink, aria_w, attr, button, frag
from effect_server_web import AvailabilityReport, DiagnosticsSnapshot
from ...database import PickupOrder
from ...i18n import CafeTranslator
from ..theme import (
    CAFE_VITE_ASSETS,
    ui_tabs,
    ui_tabs_list,
    ui_tabs_panel,
    ui_tabs_tab,
)
from .barista_queue import DashboardBaristaQueueNode
from .consoles import DashboardConsolesNode, DashboardProbesNode
from .header import dashboard_header
from .snapshot import dashboard_snapshot


@inline(.always)
def dashboard_js_src() -> StaticString:
    """Resolve the hashed Vite dashboard script URL zero-copy from `.rodata`."""
    return CAFE_VITE_ASSETS.asset_url["assets/js/dashboard.js"]()


comptime DASHBOARD_TITLE: StaticString = (
    "Mandrill Cafe · Operator Telemetry Dashboard"
)


@fieldwise_init
struct DashboardPageView[tr_o: ImmOrigin](HtmlNode):
    """Pure operator telemetry & barista queue body for `GET /{lang}/dashboard` (composed with `cafe_document | standard_group`).
    """

    var tr: CafeTranslator[Self.tr_o]
    var username: String
    var live_path: String
    var snapshot: DiagnosticsSnapshot
    var availability: AvailabilityReport
    var active_orders: List[PickupOrder]
    var memory_mb: Int
    var metrics_port: Int
    var requests_served: Int64
    var cache_hits: Int64
    var orders_collected: Int64
    var ws_messages: Int64

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        var avail_ptr = Pointer(to=self.availability)
        frag[
            dashboard_header(self.tr, self.username, self.metrics_port),
            ui_tabs(attr["default-value"]("barista"), id="dashboard-tabs")[
                ui_tabs_list(
                    aria_w["label"](self.tr.t["dashboard_tabs_aria"]())
                )[
                    ui_tabs_tab(value="barista")[
                        button(type="button")[
                            self.tr.t["dashboard_tab_barista"]()
                        ],
                    ],
                    ui_tabs_tab(value="runtime")[
                        button(type="button")[
                            self.tr.t["dashboard_tab_runtime"]()
                        ],
                    ],
                    ui_tabs_tab(value="consoles")[
                        button(type="button")[
                            self.tr.t["dashboard_tab_consoles"]()
                        ],
                    ],
                ],
                ui_tabs_panel(value="barista")[
                    DashboardBaristaQueueNode(
                        self.tr, Span(self.active_orders)
                    ),
                ],
                ui_tabs_panel(value="runtime")[
                    dashboard_snapshot(
                        self.tr,
                        self.live_path,
                        self.snapshot,
                        avail_ptr,
                        self.memory_mb,
                        self.requests_served,
                        self.cache_hits,
                        self.orders_collected,
                        self.ws_messages,
                    ),
                    DashboardProbesNode(self.tr, avail_ptr),
                ],
                ui_tabs_panel(value="consoles")[DashboardConsolesNode(self.tr)],
            ],
        ].emit_node(sink)
