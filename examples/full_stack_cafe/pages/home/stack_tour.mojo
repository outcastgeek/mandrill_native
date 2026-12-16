"""8-package Mojo Effect architecture tour `<ui-accordion>` `HtmlNode` for `GET /{lang}`."""

from effect_html import (
    HtmlNode,
    HtmlSink,
    aria_w,
    attr,
    button,
    h2,
    h3,
    p,
    ref_node,
    section,
)
from ...i18n import CafeTranslator
from ..theme import (
    ui_accordion,
    ui_accordion_header,
    ui_accordion_item,
    ui_accordion_panel,
    ui_accordion_trigger,
)


struct _TourItemNode[Body: HtmlNode](HtmlNode):
    var val: StaticString
    var title: StaticString
    var body: Self.Body
    var expanded: Bool

    def __init__(
        out self,
        val: StaticString,
        title: StaticString,
        var body: Self.Body,
        expanded: Bool = False,
    ):
        self.val = val
        self.title = title
        self.body = body^
        self.expanded = expanded

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        var expanded_str: StaticString = "true" if self.expanded else "false"
        ui_accordion_item(value=self.val)[
            ui_accordion_header[
                h3[
                    ui_accordion_trigger[
                        button(type="button", aria_expanded=expanded_str)[
                            self.title
                        ],
                    ],
                ],
            ],
            ui_accordion_panel(hidden=not self.expanded)[
                p(cls="muted mb-0")[ref_node(self.body)],
            ],
        ].emit_node(sink)


@fieldwise_init
struct HomeStackTourNode[tr_o: ImmOrigin](HtmlNode):
    var tr: CafeTranslator[Self.tr_o]

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        section(cls="card")[
            h2[self.tr.t["home_tour_heading"]()],
            p(cls="muted")[self.tr.t["home_tour_desc"]()],
            ui_accordion(
                attr["default-value"]("effect-asgi"),
                aria_w["label"](self.tr.t["home_tour_aria"]()),
            )[
                _TourItemNode(
                    "effect-asgi",
                    "effect + asgi",
                    self.tr.t["home_tour_effect_asgi_body"](),
                    True,
                ),
                _TourItemNode(
                    "effect-sql",
                    "effect_sql",
                    self.tr.t["home_tour_effect_sql_body"](),
                ),
                _TourItemNode(
                    "effect-identity",
                    "effect_server_identity",
                    self.tr.t["home_tour_effect_identity_body"](),
                ),
                _TourItemNode(
                    "effect-html-web",
                    "effect_html + effect_server_web",
                    self.tr.t["home_tour_effect_html_web_body"](),
                ),
            ],
        ].emit_node(sink)
