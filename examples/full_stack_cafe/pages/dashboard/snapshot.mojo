"""Pure-Mojo `effect_html` runtime telemetry snapshot `HtmlNode` (`#runtime-snapshot`) with `<ui-meter>`."""

from std.collections.string import StringSpan
from effect_html import (
    HtmlBuilder,
    HtmlNode,
    HtmlSink,
    attr,
    data,
    div,
    h2,
    p,
    section,
)
from effect_server_web import (
    AvailabilityReport,
    DiagnosticsSnapshot,
    probe_role_name,
)
from mer import arg
from ...budget import CAFE_MAX_CONNECTIONS, MB
from ...i18n import CafeTranslator
from ..theme import (
    ui_badge,
    ui_meter_el,
    ui_meter_indicator,
    ui_meter_label,
    ui_meter_track,
    ui_meter_value,
)


struct DashboardSnapshotNode[
    tr_o: ImmOrigin, lp_origin: ImmOrigin, av_origin: ImmOrigin
](HtmlNode):
    """Composable `#runtime-snapshot` card using Datastar (`HTML_CAP_DATASTAR`) and `<ui-meter>`.
    """

    var tr: CafeTranslator[Self.tr_o]
    var live_path: StringSpan[Self.lp_origin]
    var snapshot: DiagnosticsSnapshot
    var availability: Pointer[AvailabilityReport, Self.av_origin]
    var memory_mb: Int
    var requests_served: Int64
    var cache_hits: Int64
    var orders_collected: Int64
    var ws_messages: Int64

    def __init__(
        out self,
        tr: CafeTranslator[Self.tr_o],
        live_path: StringSpan[Self.lp_origin],
        snapshot: DiagnosticsSnapshot,
        availability: Pointer[AvailabilityReport, Self.av_origin],
        memory_mb: Int,
        requests_served: Int64,
        cache_hits: Int64,
        orders_collected: Int64,
        ws_messages: Int64,
    ):
        self.tr = tr
        self.live_path = live_path
        self.snapshot = snapshot
        self.availability = availability
        self.memory_mb = memory_mb
        self.requests_served = requests_served
        self.cache_hits = cache_hits
        self.orders_collected = orders_collected
        self.ws_messages = ws_messages

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        var ds = HtmlBuilder.with_datastar()
        ref avail = self.availability[]
        var datastar_init = String("@get('") + String(self.live_path) + "')"
        var ver_str = String(self.snapshot.version)
        var status_str: StaticString = "ok"
        if not avail.accepting_traffic:
            status_str = "unavailable"
        elif avail.degraded or self.snapshot.degraded:
            status_str = "degraded"
        var badge_cls: StaticString = (
            "badge badge-ok" if status_str == "ok" else "badge badge-warn"
        )
        var rss_mb = String(
            self.snapshot.process.peak_resident_bytes // UInt64(MB)
        )
        var max_mb = String(self.memory_mb)
        var active_ops_str = String(self.snapshot.operations.active_operations)
        var max_ops_str = String(CAFE_MAX_CONNECTIONS)
        section(
            ds.data_init(datastar_init),
            data["version"](ver_str),
            id="runtime-snapshot",
            cls="card",
        )[
            div(cls="section-head")[
                div[
                    h2[
                        self.tr.t["snapshot_heading"](
                            arg["service"](avail.service)
                        ),
                    ],
                    p(cls="muted mb-0")[
                        self.tr.t["snapshot_meta"](
                            arg["role"](probe_role_name(avail.role)),
                            arg["endpoint"](self.live_path),
                        ),
                    ],
                ],
                ui_badge(status_str, badge_cls),
            ],
            div(cls="grid-2 mb-4")[
                ui_meter_el(
                    attr["min"]("0"),
                    attr["max"](max_mb),
                    id="meter-rss",
                    value=rss_mb,
                )[
                    ui_meter_label[self.tr.t["snapshot_meter_rss"]()],
                    ui_meter_value(),
                    ui_meter_track[ui_meter_indicator()],
                ],
                ui_meter_el(
                    attr["min"]("0"),
                    attr["max"](max_ops_str),
                    id="meter-active-ops",
                    value=active_ops_str,
                )[
                    ui_meter_label[self.tr.t["snapshot_meter_ops"]()],
                    ui_meter_value(),
                    ui_meter_track[ui_meter_indicator()],
                ],
            ],
            div(cls="grid-4")[
                div(cls="stat-card")[
                    div(cls="stat-label")[self.tr.t["snapshot_stat_pid"]()],
                    div(id="metric-pid", cls="stat-value")[
                        self.snapshot.process.process_id
                    ],
                ],
                div(cls="stat-card")[
                    div(cls="stat-label")[self.tr.t["snapshot_stat_rss"]()],
                    div(id="metric-rss", cls="stat-value")[
                        self.snapshot.process.peak_resident_bytes
                    ],
                ],
                div(cls="stat-card")[
                    div(cls="stat-label")[self.tr.t["snapshot_stat_cpu"]()],
                    div(cls="stat-value")[
                        self.snapshot.process.total_cpu_micros()
                    ],
                ],
                div(cls="stat-card")[
                    div(cls="stat-label")[self.tr.t["snapshot_stat_ops"]()],
                    div(id="metric-active-ops", cls="stat-value")[
                        self.snapshot.operations.active_operations,
                        " / ",
                        self.snapshot.operations.total_completed,
                    ],
                ],
                div(cls="stat-card")[
                    div(cls="stat-label")[self.tr.t["stat_requests_label"]()],
                    div(cls="stat-value")[self.requests_served],
                ],
                div(cls="stat-card")[
                    div(cls="stat-label")[
                        self.tr.t["snapshot_stat_cache_hits"]()
                    ],
                    div(cls="stat-value")[self.cache_hits],
                ],
                div(cls="stat-card")[
                    div(cls="stat-label")[
                        self.tr.t["snapshot_stat_collected"]()
                    ],
                    div(cls="stat-value")[self.orders_collected],
                ],
                div(cls="stat-card")[
                    div(cls="stat-label")[self.tr.t["snapshot_stat_ws"]()],
                    div(cls="stat-value")[self.ws_messages],
                ],
            ],
        ].emit_node(
            sink
        )


def dashboard_snapshot[
    tr_o: ImmOrigin, lp_o: ImmOrigin, av_o: ImmOrigin, //
](
    tr: CafeTranslator[tr_o],
    live_path: StringSpan[lp_o],
    snapshot: DiagnosticsSnapshot,
    availability: Pointer[AvailabilityReport, av_o],
    memory_mb: Int,
    requests_served: Int64,
    cache_hits: Int64,
    orders_collected: Int64,
    ws_messages: Int64,
) -> DashboardSnapshotNode[tr_o, lp_o, av_o]:
    """Origin-inferred factory for `DashboardSnapshotNode`."""
    return DashboardSnapshotNode[tr_o, lp_o, av_o](
        tr,
        live_path,
        snapshot,
        availability,
        memory_mb,
        requests_served,
        cache_hits,
        orders_collected,
        ws_messages,
    )
