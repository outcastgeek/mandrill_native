"""Per-layer `NodeWrapper`/`Wrap` layouts for all Full-Stack Cafe pages.

Each wrapper layer owns only its own cohesive fields and composes cleanly via `|` threading
and `[...]` nesting:
  `cafe_document(head^) | storefront_group(tr, current_path, ...) | HomePageView(...)`
  `cafe_document(head^) | standard_group(tr, current_path, ...) | frag[pickup_header(...), ...]`
  `cafe_document(head^) | stream_group(tr, current_path, ...) | PickupStreamView(...)`
"""

from std.collections.string import StringSpan
from effect.core.capture import UnsafeAuditedCapture
from effect_html import (
    HtmlBuilder,
    HtmlNode,
    HtmlSink,
    NodeWrapper,
    ThreadWrap,
    Wrap,
    body,
    chain,
    div,
    document,
    frag,
    main_el,
    ref_node,
    when_attr,
    wrap,
)
from effect_server_web import WebHtmlContext
from ...i18n import CafeTranslator
from .bag_drawer import CafeOrderOverlaysNode
from .chrome import CafeFooterNode, CafeNavbarNode
from .head import cafe_head


struct CafeDocHead(Copyable, UnsafeAuditedCapture):
    """Document `<html lang>`, `<head>`, SEO links, and `<body data-init>` fields for `CafeDocWrap`.
    """

    var lang: String
    var title: String
    var nonce: String
    var bootstrap_json: String
    var script_src: StaticString
    var menu_json: String
    var body_data_init: String
    var origin: String
    var current_path: String

    @staticmethod
    def audit_capture():
        pass

    def __init__(
        out self,
        var lang: String,
        var title: String,
        var nonce: String,
        var bootstrap_json: String,
        script_src: StaticString,
        var menu_json: String = String(""),
        var body_data_init: String = String(""),
        var origin: String = String(""),
        var current_path: String = String(""),
    ):
        self.lang = lang^
        self.title = title^
        self.nonce = nonce^
        self.bootstrap_json = bootstrap_json^
        self.script_src = script_src
        self.menu_json = menu_json^
        self.body_data_init = body_data_init^
        self.origin = origin^
        self.current_path = current_path^


struct CafeDocWrap(NodeWrapper, UnsafeAuditedCapture):
    """Wrap an inner view in the HTML5 document shell (`document` / `CafeHeadNode` / `body`).
    """

    var head: CafeDocHead

    @staticmethod
    def audit_capture():
        pass

    def __init__(out self, var head: CafeDocHead):
        self.head = head^

    def wrap[
        Inner: HtmlNode, o: MutOrigin
    ](self, inner: Inner, mut sink: HtmlSink[o]):
        var ds = HtmlBuilder.with_datastar()
        var web_ctx = WebHtmlContext(
            self.head.nonce.copy(), self.head.lang.copy()
        )
        var has_ds_init = self.head.body_data_init.byte_length() > 0
        document(lang=self.head.lang)[
            cafe_head(
                web_ctx,
                self.head.title,
                self.head.bootstrap_json,
                self.head.script_src,
                self.head.menu_json,
                self.head.origin,
                self.head.current_path,
            ),
            body(
                when_attr(has_ds_init, ds.data_init(self.head.body_data_init))
            )[ref_node(inner)],
        ].emit_node(sink)


def cafe_document(var head: CafeDocHead) -> Wrap[CafeDocWrap]:
    """Lift `CafeDocWrap` into a composable `Wrap` for the outer HTML5 document shell.
    """
    return wrap(CafeDocWrap(head^))


@fieldwise_init
struct CafeOverlaysWrap[tr_o: ImmOrigin](
    Copyable, ImplicitlyCopyable, NodeWrapper
):
    """Append the Drink Customizer `<ui-dialog>` and Order Bag `<ui-drawer>` overlays.
    """

    var tr: CafeTranslator[Self.tr_o]

    def wrap[
        Inner: HtmlNode, o: MutOrigin
    ](self, inner: Inner, mut sink: HtmlSink[o]):
        frag[ref_node(inner), CafeOrderOverlaysNode(self.tr)].emit_node(sink)


def cafe_overlays[
    tr_o: ImmOrigin, //
](tr: CafeTranslator[tr_o]) -> Wrap[CafeOverlaysWrap[tr_o]]:
    """Append the storefront Drink Customizer dialog and Order Bag drawer."""
    return wrap(CafeOverlaysWrap[tr_o](tr))


@fieldwise_init
struct CafeNavWrap[tr_o: ImmOrigin, p_o: ImmOrigin](
    Copyable, ImplicitlyCopyable, NodeWrapper
):
    """Prepend the shared top navigation bar before the page body container."""

    var tr: CafeTranslator[Self.tr_o]
    var current_path: StringSpan[Self.p_o]
    var active_route: StaticString
    var show_bag: Bool

    def wrap[
        Inner: HtmlNode, o: MutOrigin
    ](self, inner: Inner, mut sink: HtmlSink[o]):
        frag[
            CafeNavbarNode(
                self.tr,
                self.current_path,
                self.active_route,
                self.show_bag,
            ),
            ref_node(inner),
        ].emit_node(sink)


def cafe_navbar[
    tr_o: ImmOrigin, p_o: ImmOrigin, //
](
    tr: CafeTranslator[tr_o],
    current_path: StringSpan[p_o],
    active_route: StaticString,
    show_bag: Bool = False,
) -> Wrap[CafeNavWrap[tr_o, p_o]]:
    """Prepend the shared top navigation bar before the inner page tree."""
    return wrap(
        CafeNavWrap[tr_o, p_o](tr, current_path, active_route, show_bag)
    )


@fieldwise_init
struct CafeMainWrap(NodeWrapper, UnsafeAuditedCapture):
    """Wrap the page body + footer inside `<main id=... class=...>`."""

    var id: StaticString
    var cls: StaticString

    @staticmethod
    def audit_capture():
        pass

    def wrap[
        Inner: HtmlNode, o: MutOrigin
    ](self, inner: Inner, mut sink: HtmlSink[o]):
        main_el(id=self.id, cls=self.cls)[ref_node(inner)].emit_node(sink)


def cafe_main(
    id: StaticString = "",
    cls: StaticString = "cafe-container",
) -> Wrap[CafeMainWrap]:
    """Wrap the inner page tree inside `<main id=... class=...>`."""
    return wrap(CafeMainWrap(id, cls))


@fieldwise_init
struct CafeContainerWrap(NodeWrapper, UnsafeAuditedCapture):
    """Wrap DSD Suspense pages owning their own `<main>` inside `<div class=...>`.
    """

    var cls: StaticString

    @staticmethod
    def audit_capture():
        pass

    def wrap[
        Inner: HtmlNode, o: MutOrigin
    ](self, inner: Inner, mut sink: HtmlSink[o]):
        div(cls=self.cls)[ref_node(inner)].emit_node(sink)


def cafe_container(
    cls: StaticString = "cafe-container",
) -> Wrap[CafeContainerWrap]:
    """Wrap the inner page tree inside `<div class=...>`."""
    return wrap(CafeContainerWrap(cls))


@fieldwise_init
struct CafeFooterWrap[tr_o: ImmOrigin](
    Copyable, ImplicitlyCopyable, NodeWrapper
):
    """Append the shared coffeehouse footer, toast region, and agent confirm dialog.
    """

    var tr: CafeTranslator[Self.tr_o]
    var memory_mb: Int
    var metrics_port: Int

    def wrap[
        Inner: HtmlNode, o: MutOrigin
    ](self, inner: Inner, mut sink: HtmlSink[o]):
        frag[
            ref_node(inner),
            CafeFooterNode(self.tr, self.memory_mb, self.metrics_port),
        ].emit_node(sink)


def cafe_footer[
    tr_o: ImmOrigin, //
](tr: CafeTranslator[tr_o], memory_mb: Int, metrics_port: Int) -> Wrap[
    CafeFooterWrap[tr_o]
]:
    """Append the shared coffeehouse footer, toast region, and agent confirm dialog.
    """
    return wrap(CafeFooterWrap[tr_o](tr, memory_mb, metrics_port))


comptime StandardGroupWrap[tr_o: ImmOrigin, p_o: ImmOrigin] = ThreadWrap[
    CafeNavWrap[tr_o, p_o], CafeMainWrap, CafeFooterWrap[tr_o]
]
comptime StorefrontGroupWrap[tr_o: ImmOrigin, p_o: ImmOrigin] = ThreadWrap[
    CafeOverlaysWrap[tr_o],
    CafeNavWrap[tr_o, p_o],
    CafeMainWrap,
    CafeFooterWrap[tr_o],
]
comptime StreamGroupWrap[tr_o: ImmOrigin, p_o: ImmOrigin] = ThreadWrap[
    CafeNavWrap[tr_o, p_o], CafeContainerWrap, CafeFooterWrap[tr_o]
]


def standard_group[
    tr_o: ImmOrigin, p_o: ImmOrigin, //
](
    tr: CafeTranslator[tr_o],
    current_path: StringSpan[p_o],
    active_route: StaticString,
    memory_mb: Int,
    metrics_port: Int,
    *,
    main_id: StaticString = "",
    main_cls: StaticString = "cafe-container",
    show_bag: Bool = False,
) -> Wrap[StandardGroupWrap[tr_o, p_o]]:
    """Compose `CafeNavWrap -> CafeMainWrap -> CafeFooterWrap` for standard Cafe pages.
    """
    return chain(
        CafeNavWrap[tr_o, p_o](tr, current_path, active_route, show_bag),
        CafeMainWrap(main_id, main_cls),
        CafeFooterWrap[tr_o](tr, memory_mb, metrics_port),
    )


def storefront_group[
    tr_o: ImmOrigin, p_o: ImmOrigin, //
](
    tr: CafeTranslator[tr_o],
    current_path: StringSpan[p_o],
    active_route: StaticString,
    memory_mb: Int,
    metrics_port: Int,
    *,
    main_id: StaticString = "",
    main_cls: StaticString = "cafe-container",
    show_bag: Bool = True,
) -> Wrap[StorefrontGroupWrap[tr_o, p_o]]:
    """Compose `CafeOverlaysWrap -> CafeNavWrap -> CafeMainWrap -> CafeFooterWrap` for `/{lang}` and `/{lang}/menu`.
    """
    return chain(
        CafeOverlaysWrap[tr_o](tr),
        CafeNavWrap[tr_o, p_o](tr, current_path, active_route, show_bag),
        CafeMainWrap(main_id, main_cls),
        CafeFooterWrap[tr_o](tr, memory_mb, metrics_port),
    )


def stream_group[
    tr_o: ImmOrigin, p_o: ImmOrigin, //
](
    tr: CafeTranslator[tr_o],
    current_path: StringSpan[p_o],
    active_route: StaticString,
    memory_mb: Int,
    metrics_port: Int,
    *,
    main_cls: StaticString = "cafe-container",
) -> Wrap[StreamGroupWrap[tr_o, p_o]]:
    """Compose `CafeNavWrap -> CafeContainerWrap -> CafeFooterWrap` for DSD Suspense pages.
    """
    return chain(
        CafeNavWrap[tr_o, p_o](tr, current_path, active_route, False),
        CafeContainerWrap(main_cls),
        CafeFooterWrap[tr_o](tr, memory_mb, metrics_port),
    )
