"""Shared Mandrill Cafe navigation bar, footer, toast region, and agent confirmation dialog."""

from std.collections.string import StringSpan
from effect_html import (
    HtmlNode,
    HtmlSink,
    a,
    aria_w,
    attr,
    bool_attr,
    button,
    cls,
    div,
    footer,
    frag,
    nav,
    span,
    template,
    when,
    when_attr,
)
from mer import arg_int
from ...i18n import CafeTranslator
from ...routes import CAFE_ROUTES
from .tags import (
    ui_drawer_trigger,
    ui_separator,
    ui_toast,
    ui_toast_description,
    ui_toast_region,
    ui_toast_title,
)
from .ui import UiAlertDialog

comptime _HEALTH_PATH = CAFE_ROUTES.path["health"]()
comptime _READY_PATH = CAFE_ROUTES.path["ready"]()
comptime _LIVE_PATH = CAFE_ROUTES.path["live"]()


struct CafeNavbarNode[tr_o: ImmOrigin, p_o: ImmOrigin](HtmlNode):
    """Composable top navigation bar with locale-prefixed links, SEO `/{lang}` switcher, and optional Order Bag trigger.
    """

    var tr: CafeTranslator[Self.tr_o]
    var current_path: StringSpan[Self.p_o]
    var active_route: StaticString
    var show_bag_trigger: Bool

    def __init__(
        out self,
        tr: CafeTranslator[Self.tr_o],
        current_path: StringSpan[Self.p_o],
        active_route: StaticString,
        show_bag_trigger: Bool = False,
    ):
        self.tr = tr
        self.current_path = current_path
        self.active_route = active_route
        self.show_bag_trigger = show_bag_trigger

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        var cur_lang = self.tr.lang()
        var home_href = self.tr.path["home"]()
        var menu_href = self.tr.path["menu"]()
        var login_href = self.tr.path["login_page"]()
        var pickup_href = self.tr.path["pickup_page"]()
        var stream_href = self.tr.path["pickup_stream"]()
        var dashboard_href = self.tr.path["dashboard_page"]()
        var admin_roles_href = self.tr.path["admin_roles_page"]()
        var admin_accounts_href = self.tr.path["admin_accounts_page"]()
        var health_href = self.tr.path["health"]()
        var en_href = self.tr.switch_locale(self.current_path, "en-US")
        var fr_href = self.tr.switch_locale(self.current_path, "fr")
        var fr_ca_href = self.tr.switch_locale(self.current_path, "fr-CA")

        nav(aria_w["label"](self.tr.t["nav_primary_aria"]()), cls="cafe-nav")[
            div(cls="cafe-nav-inner")[
                a(cls="cafe-brand", href=home_href)[self.tr.t["brand_name"]()],
                div(cls="nav-links")[
                    a(
                        when_attr(self.active_route == "home", cls("active")),
                        href=home_href,
                        cls="nav-link",
                    )[self.tr.t["nav_home"]()],
                    a(
                        when_attr(self.active_route == "menu", cls("active")),
                        href=menu_href,
                        cls="nav-link",
                    )[self.tr.t["nav_menu"]()],
                    a(
                        when_attr(
                            self.active_route == "login_page", cls("active")
                        ),
                        href=login_href,
                        cls="nav-link",
                    )[self.tr.t["nav_login"]()],
                    a(
                        when_attr(
                            self.active_route == "pickup_page", cls("active")
                        ),
                        href=pickup_href,
                        cls="nav-link",
                    )[self.tr.t["nav_pickup"]()],
                    a(
                        when_attr(
                            self.active_route == "pickup_stream", cls("active")
                        ),
                        href=stream_href,
                        cls="nav-link",
                    )[self.tr.t["nav_stream"]()],
                    a(
                        when_attr(
                            self.active_route == "dashboard_page", cls("active")
                        ),
                        href=dashboard_href,
                        cls="nav-link",
                    )[self.tr.t["nav_dashboard"]()],
                    a(
                        when_attr(
                            self.active_route == "admin_roles_page",
                            cls("active"),
                        ),
                        href=admin_roles_href,
                        cls="nav-link",
                    )[self.tr.t["nav_admin_roles"]()],
                    a(
                        when_attr(
                            self.active_route == "admin_accounts_page",
                            cls("active"),
                        ),
                        href=admin_accounts_href,
                        cls="nav-link",
                    )[self.tr.t["nav_admin_accounts"]()],
                ],
                div(cls="nav-tools")[
                    when(self.show_bag_trigger)[
                        ui_drawer_trigger(attr["for"]("order-bag-drawer"))[
                            button(type="button", cls="nav-bag-btn")[
                                self.tr.t["bag_title"](),
                                " (",
                                span(id="nav-bag-count")["0"],
                                ")",
                            ],
                        ],
                    ],
                    a(
                        when_attr(cur_lang == "en-US", cls("active")),
                        href=en_href,
                        cls="nav-pill",
                    )[self.tr.t["lang_en_short"]()],
                    a(
                        when_attr(cur_lang == "fr", cls("active")),
                        href=fr_href,
                        cls="nav-pill",
                    )[self.tr.t["lang_fr_short"]()],
                    a(
                        when_attr(cur_lang == "fr-CA", cls("active")),
                        href=fr_ca_href,
                        cls="nav-pill",
                    )[self.tr.t["lang_fr_ca_short"]()],
                    a(href=health_href, cls="nav-pill")[
                        self.tr.t["nav_health"]()
                    ],
                ],
            ],
        ].emit_node(sink)


@fieldwise_init
struct CafeFooterNode[tr_o: ImmOrigin](HtmlNode):
    """Page footer with `<ui-separator>`, probe links, `<ui-toast-region>`, and agent confirmation.
    """

    var tr: CafeTranslator[Self.tr_o]
    var memory_mb: Int
    var metrics_port: Int

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        var metrics_url = (
            String("http://127.0.0.1:") + String(self.metrics_port) + "/metrics"
        )
        frag[
            ui_separator(),
            footer(cls="cafe-footer")[
                span[
                    self.tr.t["footer_meta"](
                        arg_int["mb"](self.memory_mb),
                        arg_int["port"](self.metrics_port),
                    ),
                ],
                div(cls="actions")[
                    a(href=_HEALTH_PATH)[_HEALTH_PATH],
                    a(href=_READY_PATH)[_READY_PATH],
                    a(href=_LIVE_PATH)[_LIVE_PATH],
                    a(href=metrics_url, target="_blank", rel="noopener")[
                        self.tr.t["footer_prometheus_link"](),
                    ],
                ],
            ],
            ui_toast_region(bool_attr["data-agent-hidden"]())[
                template[ui_toast[ui_toast_title(), ui_toast_description()],],
            ],
            UiAlertDialog(
                "agent-confirm-dialog",
                self.tr.t["confirm_action_title"](),
                self.tr.t["confirm_action_title"](),
                "agent-confirm-description",
                self.tr.t["confirm_action_desc"](),
                self.tr.t["btn_cancel"](),
                self.tr.t["btn_confirm"](),
                "solid",
            ),
        ].emit_node(sink)
