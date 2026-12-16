"""Typed HTML5 renderer (`HtmlRenderer[Node]`, renderer name `"html"`) and request-scoped
`effect_server_web.WebHtmlContext` / `HtmlBuilder` integration for `@mpkgs/mer`.

Delegates **100% directly** to `effect_html` (`render_to_allocation`, `HtmlNode`, `HtmlBuilder`)
and `effect_server_web.rendering` (`WebHtmlContext`, `WEB_HTML_CAPS`, `web_html_builder`,
`render_localized_nonced_document`). Zero reinvented template engines, zero raw HTML string
concatenation, zero magic byte limits, and zero out-of-`R` allocations.
"""

from std.collections.string import StringSpan
from effect import HasMemory, RegionAllocation, RegionAllocator
from effect.core.capture import UnsafeAuditedCapture
from asgi import AsgiBytes
from effect_html import (
    HTML_CAP_ALL,
    HtmlBuilder,
    HtmlNode,
    render_to_allocation,
)
from effect_server_web import (
    WEB_HTML_CAPS,
    WebHtmlContext,
    render_localized_nonced_document,
    web_html_builder,
)
from ..events import MerRenderGlobals
from ..http import MER_CT_TEXT_HTML, MerError, MerRequest, MerResponse
from .registry import MerRenderer, map_html_error_to_mer


comptime RENDERER_NAME_HTML: StaticString = StaticString("html")


def render_html_response[
    Node: HtmlNode
](
    node: Node,
    alloc: RegionAllocator,
    max_bytes: Int,
    status_code: UInt16 = UInt16(200),
) raises MerError[NoneType] -> MerResponse:
    """Render any `effect_html.HtmlNode` into ONE exact-fit regional `RegionAllocation` ->
    zero-copy `AsgiBytes` -> `MerResponse.html(...)`.
    """
    if max_bytes <= 0:
        raise MerError[NoneType].config(
            String("HtmlRenderer max_bytes must be strictly positive")
        )
    var region_alloc: RegionAllocation
    try:
        region_alloc = render_to_allocation(node, alloc, max_bytes)
    except html_err:
        raise map_html_error_to_mer[NoneType](html_err^)

    if len(region_alloc) == 0:
        _ = region_alloc^
        return MerResponse.html(AsgiBytes.empty(), status_code=status_code)

    var body: AsgiBytes
    try:
        body = AsgiBytes.from_allocation(alloc, region_alloc^)
    except mem_err:
        raise MerError[NoneType].from_memory(mem_err)
    return MerResponse.html(body^, status_code=status_code)


struct HtmlRenderer[Node: HtmlNode](
    Copyable, ImplicitlyCopyable, MerRenderer, Movable, UnsafeAuditedCapture
):
    """Built-in Pyramid `"html"` renderer (`text/html; charset=utf-8`) over `effect_html.HtmlNode`.
    """

    comptime RendererName: StaticString = RENDERER_NAME_HTML
    comptime Value = Self.Node

    var status_code: UInt16

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, status_code: UInt16 = UInt16(200)):
        self.status_code = status_code

    def default_content_type(self) -> StaticString:
        return MER_CT_TEXT_HTML

    def render(
        self,
        value: Self.Value,
        globals: MerRenderGlobals,
        alloc: RegionAllocator,
        max_bytes: Int,
    ) raises MerError[NoneType] -> MerResponse:
        _ = globals
        return render_html_response[Self.Node](
            value, alloc, max_bytes, status_code=self.status_code
        )


# ---------------------------------------------------------------------------
# Request-Scoped `WebHtmlContext` & Capability-Gated `HtmlBuilder` Wiring
# ---------------------------------------------------------------------------


def build_web_html_context[
    R: HasMemory & Deinitable
](
    req: MerRequest[R],
    globals: MerRenderGlobals = MerRenderGlobals(),
    csrf_token: String = String(""),
) -> WebHtmlContext:
    """Build an `effect_server_web.WebHtmlContext` automatically wiring CSP `nonce` from
    `req.nonce()`, `locale` from `req.locale_name`, and optional `csrf_token` (with
    fallback lookup in `BeforeRender` `globals` keys `"csp_nonce"`, `"locale"`, `"csrf_token"`).
    """
    var nonce = String("")
    var maybe_req_nonce = req.nonce()
    if case .some(ref n) = maybe_req_nonce:
        nonce = n.copy()
    if nonce.byte_length() == 0:
        var maybe_g_nonce = globals.get(String("csp_nonce"))
        if case .some(ref gn) = maybe_g_nonce:
            nonce = gn.copy()

    var locale = req.locale_name.copy()
    if locale.byte_length() == 0:
        var maybe_g_locale = globals.get(String("locale"))
        if case .some(ref gl) = maybe_g_locale:
            locale = gl.copy()

    var token = csrf_token.copy()
    if token.byte_length() == 0:
        var maybe_g_csrf = globals.get(String("csrf_token"))
        if case .some(ref gt) = maybe_g_csrf:
            token = gt.copy()

    return WebHtmlContext(nonce^, locale^, token^)


def html_builder_for_request(
    ref ctx: WebHtmlContext,
) -> HtmlBuilder[WEB_HTML_CAPS, origin_of(ctx)]:
    """Borrow an `HtmlBuilder[WEB_HTML_CAPS]` (`NONCE | LOCALE | DATASTAR`) tied to `ctx`.
    """
    return ctx.builder()


def html_builder_for_request(
    ref ctx: WebHtmlContext, csrf_field_name: StaticString
) -> HtmlBuilder[HTML_CAP_ALL, origin_of(ctx)]:
    """Borrow an `HtmlBuilder[HTML_CAP_ALL]` (`NONCE | LOCALE | CSRF | DATASTAR`) tied to `ctx`.
    """
    return ctx.builder_all_caps(csrf_field_name)


def html_builder_from_spans[
    o: ImmOrigin
](nonce: StringSpan[o], locale: StringSpan[o]) -> HtmlBuilder[WEB_HTML_CAPS, o]:
    """Construct `HtmlBuilder[WEB_HTML_CAPS]` directly from borrowed spans via `effect_server_web`.
    """
    return web_html_builder(nonce, locale)


def render_localized_nonced_response[
    R: HasMemory & Deinitable
](
    req: MerRequest[R],
    title_text: StringSpan,
    heading_text: StringSpan,
    body_text: StringSpan,
    inline_script: StringSpan,
    max_bytes: Int,
    globals: MerRenderGlobals = MerRenderGlobals(),
    csrf_token: String = String(""),
    status_code: UInt16 = UInt16(200),
) raises MerError[NoneType] -> MerResponse:
    """Render a localized, CSP-nonced HTML5 document directly via `effect_server_web.render_localized_nonced_document`.
    """
    if max_bytes <= 0:
        raise MerError[NoneType].config(
            String(
                "render_localized_nonced_response max_bytes must be strictly"
                " positive"
            )
        )
    var ctx = build_web_html_context(req, globals, csrf_token)
    var body: AsgiBytes
    try:
        body = render_localized_nonced_document(
            ctx,
            title_text,
            heading_text,
            body_text,
            inline_script,
            req.payload_allocator(),
            max_bytes,
        )
    except web_err:
        raise MerError[NoneType].from_web(web_err)
    return MerResponse.html(body^, status_code=status_code)
