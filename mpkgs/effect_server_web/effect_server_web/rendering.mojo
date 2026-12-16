"""Localized, CSP-nonced HTML rendering built directly on `mpkgs/effect_html`.

Threads the request's cryptographic `EXT_WEB_NONCE` (`ResponseNonce`) and `PinnedCatalog`
locale automatically into `effect_html.HtmlBuilder[HTML_CAP_NONCE | HTML_CAP_LOCALE | HTML_CAP_DATASTAR]`
and emits zero-copy `AsgiBytes` / Tier-1 `AsgiQuickReply` straight into the consumer's `RegionAllocator`.
"""

from std.collections.string import StringSpan
from effect import Effect, EffectConstruction, RegionAllocator
from effect.core.capture import UnsafeAuditedCapture
from asgi import (
    ASGI_PROTOCOL_HTTP1_AND_HTTP2,
    AsgiBytes,
    AsgiScope,
    CAsgiQuickReply,
    HasAsgiPayloadMemory,
)
from effect_html import (
    HTML_CAP_ALL,
    HTML_CAP_DATASTAR,
    HTML_CAP_LOCALE,
    HTML_CAP_NONCE,
    HtmlBuilder,
    HtmlError,
    HtmlNode,
)
from effect_html.asgi import (
    render_html_bytes,
    render_html_effect,
    render_quick_html,
)
from .errors import WebError
from .localization import PinnedCatalog
from .security import read_scope_web_nonce

comptime WEB_HTML_CAPS: UInt32 = (
    HTML_CAP_NONCE | HTML_CAP_LOCALE | HTML_CAP_DATASTAR
)


def map_html_error(var err: HtmlError) -> WebError:
    if err.is_memory():
        if case .some(mem_err) = err.memory_error():
            return WebError.memory(mem_err)
        return WebError.memory_code_error(
            0, String("effect_html memory allocation refused")
        )
    if err.is_null_byte():
        return WebError.metadata(
            String("effect_html: NUL byte rejected in HTML output")
        )
    if err.is_raw_text_breakout():
        return WebError.rejected(
            String("effect_html: raw text element breakout rejected")
        )
    if err.is_comment_breakout():
        return WebError.rejected(
            String("effect_html: HTML comment breakout rejected")
        )
    if err.is_invalid_attribute_name():
        return WebError.configuration(
            String("effect_html: invalid HTML attribute name")
        )
    if err.is_invalid_tag_name():
        return WebError.configuration(
            String("effect_html: invalid HTML tag name")
        )
    if err.is_unsafe_url():
        return WebError.rejected(
            String("effect_html: unsafe URL scheme rejected")
        )
    return WebError.configuration(String("effect_html: ") + String(err))


struct WebHtmlContext(Copyable, Movable, UnsafeAuditedCapture):
    """Request-scoped HTML rendering context hydrated from `EXT_WEB_NONCE` and `PinnedCatalog`.
    """

    var nonce: String
    var locale: String
    var csrf_token: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var nonce: String,
        var locale: String,
        var csrf_token: String = String(""),
    ):
        self.nonce = nonce^
        self.locale = locale^
        self.csrf_token = csrf_token^

    def __init__(out self, *, copy: Self):
        self.nonce = copy.nonce.copy()
        self.locale = copy.locale.copy()
        self.csrf_token = copy.csrf_token.copy()

    @staticmethod
    def from_scope(
        scope: AsgiScope,
        locale: StringSpan,
        csrf_token: StringSpan = StringSpan(""),
    ) -> Self:
        var nonce_opt = read_scope_web_nonce(scope)
        var nonce = String("")
        if nonce_opt:
            nonce = nonce_opt.take()
        return Self(nonce^, String(locale), String(csrf_token))

    @staticmethod
    def from_scope_and_catalog(
        scope: AsgiScope,
        catalog: PinnedCatalog,
        csrf_token: StringSpan = StringSpan(""),
    ) -> Self:
        var tag = catalog.culture_tag()
        return Self.from_scope(scope, StringSpan(tag), csrf_token)

    @staticmethod
    def _rebind_span[o: ImmOrigin](text: String) -> StringSpan[o]:
        var b = text.as_bytes()
        var n = len(b)
        var addr = Int(b.unsafe_ptr()) if n > 0 else Int(
            StaticString(" ").as_bytes().unsafe_ptr()
        )
        return StringSpan[o](
            unsafe_from_utf8=Span[UInt8, o](
                unsafe_ptr=Pointer[UInt8, o](unsafe_from_address=addr),
                length=n,
            )
        )

    def builder(
        ref self,
    ) -> HtmlBuilder[WEB_HTML_CAPS, origin_of(self)]:
        """Borrow a capability-scoped `HtmlBuilder[NONCE | LOCALE | DATASTAR]` tied to `self`.
        """
        return HtmlBuilder[WEB_HTML_CAPS, origin_of(self)](
            Self._rebind_span[origin_of(self)](self.nonce),
            Self._rebind_span[origin_of(self)](self.csrf_token),
            Self._rebind_span[origin_of(self)](self.locale),
            StaticString(""),
        )

    def builder_all_caps(
        ref self, csrf_field_name: StaticString
    ) -> HtmlBuilder[HTML_CAP_ALL, origin_of(self)]:
        """Borrow a capability-scoped `HtmlBuilder[NONCE | LOCALE | CSRF | DATASTAR]` tied to `self` with an explicit CSRF form field name.
        """
        return HtmlBuilder[HTML_CAP_ALL, origin_of(self)](
            Self._rebind_span[origin_of(self)](self.nonce),
            Self._rebind_span[origin_of(self)](self.csrf_token),
            Self._rebind_span[origin_of(self)](self.locale),
            csrf_field_name,
        )


def web_html_builder[
    o: ImmOrigin
](nonce: StringSpan[o], locale: StringSpan[o]) -> HtmlBuilder[WEB_HTML_CAPS, o]:
    """Construct `HtmlBuilder[HTML_CAP_NONCE | HTML_CAP_LOCALE | HTML_CAP_DATASTAR]` directly from borrowed spans.
    """
    return HtmlBuilder[WEB_HTML_CAPS, o](
        nonce, StringSpan[o](), locale, StaticString("")
    )


def render_web_page_bytes[
    Node: HtmlNode
](
    node: Node, payload_allocator: RegionAllocator, max_bytes: Int
) raises WebError -> AsgiBytes:
    """Render an `effect_html` node zero-copy into consumer's `RegionAllocator` -> `AsgiBytes`.
    """
    try:
        return render_html_bytes(node, payload_allocator, max_bytes)
    except html_err:
        raise map_html_error(html_err^)


def render_web_page_effect[
    Node: HtmlNode & UnsafeAuditedCapture,
    R: HasAsgiPayloadMemory & Deinitable,
](
    construction: EffectConstruction[WebError, R],
    var node: Node,
    max_bytes: Int,
) -> Effect[AsgiBytes, WebError, R]:
    """Lazy `Effect[AsgiBytes, WebError, R]` rendering an `effect_html` node into `HasAsgiPayloadMemory`.
    """
    return render_html_effect[Node, WebError, R, map_html_error](
        construction, node^, max_bytes
    )


def render_web_quick_page[
    status: Int,
    Node: HtmlNode,
    content_type: StaticString = "text/html; charset=utf-8",
    protocols: UInt8 = ASGI_PROTOCOL_HTTP1_AND_HTTP2,
](
    mut reply: CAsgiQuickReply,
    node: Node,
    payload_allocator: RegionAllocator,
    max_bytes: Int,
) raises WebError -> Int32:
    """Tier-1 `fast_sync` 1-FFI HTML reply built directly on `effect_html.asgi.render_quick_html`.
    """
    try:
        return render_quick_html[status, Node, content_type, protocols](
            reply, node, payload_allocator, max_bytes
        )
    except html_err:
        raise map_html_error(html_err^)


def render_localized_nonced_document(
    ctx: WebHtmlContext,
    title_text: StringSpan,
    heading_text: StringSpan,
    body_text: StringSpan,
    inline_script: StringSpan,
    payload_allocator: RegionAllocator,
    max_bytes: Int,
) raises WebError -> AsgiBytes:
    """Render a localized, CSP-nonced HTML5 document directly via `effect_html.HtmlBuilder`.
    """
    var h = ctx.builder()
    var doc = h.document(
        (h.locale_attr(),),
        (
            h.head(
                (),
                (
                    h.meta((h.attr["charset"]("utf-8"),)),
                    h.title((), (h.text(title_text),)),
                    h.script_inline((), inline_script),
                ),
            ),
            h.body(
                (),
                (
                    h.main_el(
                        (h.id("app"),),
                        (
                            h.h1((), (h.text(heading_text),)),
                            h.p((), (h.text(body_text),)),
                        ),
                    ),
                ),
            ),
        ),
    )
    return render_web_page_bytes(doc, payload_allocator, max_bytes)


def render_localized_nonced_quick_document[
    status: Int = 200,
    protocols: UInt8 = ASGI_PROTOCOL_HTTP1_AND_HTTP2,
](
    mut reply: CAsgiQuickReply,
    ctx: WebHtmlContext,
    title_text: StringSpan,
    heading_text: StringSpan,
    body_text: StringSpan,
    inline_script: StringSpan,
    payload_allocator: RegionAllocator,
    max_bytes: Int,
) raises WebError -> Int32:
    """Tier-1 `fast_sync` localized, CSP-nonced HTML5 document via `effect_html.HtmlBuilder`.
    """
    var h = ctx.builder()
    var doc = h.document(
        (h.locale_attr(),),
        (
            h.head(
                (),
                (
                    h.meta((h.attr["charset"]("utf-8"),)),
                    h.title((), (h.text(title_text),)),
                    h.script_inline((), inline_script),
                ),
            ),
            h.body(
                (),
                (
                    h.main_el(
                        (h.id("app"),),
                        (
                            h.h1((), (h.text(heading_text),)),
                            h.p((), (h.text(body_text),)),
                        ),
                    ),
                ),
            ),
        ),
    )
    return render_web_quick_page[
        status, _, "text/html; charset=utf-8", protocols
    ](reply, doc, payload_allocator, max_bytes)
