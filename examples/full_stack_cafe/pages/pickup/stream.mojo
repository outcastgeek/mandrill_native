"""Pure-Mojo DSD Suspense `PickupStreamView` content node for `GET /{lang}/pickup/stream`."""

from effect_html import (
    HtmlNode,
    HtmlSink,
    div,
    footer,
    frag,
    h1,
    h2,
    header,
    link,
    main_el,
    p,
    section,
    shadow_root,
    slot,
    span,
    stream_outlet,
)
from mer import arg
from ...i18n import CafeTranslator
from ..theme import CAFE_VITE_ASSETS, cafe_css_href, ui_link, ui_progress


@inline(.always)
def pickup_stream_js_src() -> StaticString:
    """Resolve the hashed Vite pickup stream script URL zero-copy from `.rodata`.
    """
    return CAFE_VITE_ASSETS.asset_url["assets/js/pickup_stream.js"]()


@fieldwise_init
struct PickupStreamView[tr_o: ImmOrigin](HtmlNode):
    """Pure DSD Suspense `<slot>` + `stream_outlet()` view (composed with `cafe_document | stream_group`).
    """

    var tr: CafeTranslator[Self.tr_o]
    var username: String

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        var pickup_path = self.tr.path["pickup_page"]()
        var menu_path = self.tr.path["menu"]()
        var dashboard_path = self.tr.path["dashboard_page"]()
        frag[
            header(id="pickup-stream-shell", cls="hero-compact")[
                div(cls="section-head mb-0")[
                    div[
                        span(cls="badge badge-ok")[
                            self.tr.t["stream_badge"](
                                arg["user"](self.username)
                            ),
                        ],
                        h1[
                            self.tr.t["pickup_heading"](
                                arg["user"](self.username)
                            ),
                        ],
                        p(cls="muted mb-0")[self.tr.t["stream_header_desc"]()],
                    ],
                    ui_link(self.tr.t["stream_back_btn"](), pickup_path),
                ],
            ],
            main_el(id="pickup-suspense-host", cls="suspense-host")[
                shadow_root[
                    link(rel="stylesheet", href=cafe_css_href()),
                    div(cls="suspense-grid")[
                        slot(name="active-orders")[
                            section(cls="card skeleton-card")[
                                h2[self.tr.t["stream_skel_orders_heading"]()],
                                p(cls="muted")[
                                    self.tr.t["stream_skel_orders_desc"]()
                                ],
                                ui_progress(
                                    self.tr.t["stream_skel_orders_heading"](),
                                    show_value=False,
                                ),
                            ],
                        ],
                        slot(name="menu-specials")[
                            section(cls="card skeleton-card")[
                                h2[self.tr.t["stream_skel_specials_heading"]()],
                                p(cls="muted")[
                                    self.tr.t["stream_skel_specials_desc"]()
                                ],
                                ui_progress(
                                    self.tr.t["stream_skel_specials_heading"](),
                                    show_value=False,
                                ),
                            ],
                        ],
                        slot(name="barista-queue")[
                            section(cls="card skeleton-card")[
                                h2[self.tr.t["stream_skel_barista_heading"]()],
                                p(cls="muted")[
                                    self.tr.t["stream_skel_barista_desc"]()
                                ],
                                ui_progress(
                                    self.tr.t["stream_skel_barista_heading"](),
                                    show_value=False,
                                ),
                            ],
                        ],
                    ],
                ],
                stream_outlet(),
            ],
            footer(id="pickup-stream-tail", cls="card mt-4")[
                div(cls="section-head mb-0")[
                    span[self.tr.t["stream_tail_complete"]()],
                    div(cls="actions")[
                        ui_link(self.tr.t["nav_pickup"](), pickup_path),
                        ui_link(self.tr.t["nav_menu"](), menu_path),
                        ui_link(self.tr.t["nav_dashboard"](), dashboard_path),
                    ],
                ],
            ],
        ].emit_node(sink)
