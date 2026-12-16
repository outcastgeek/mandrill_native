"""Tier B: Foldkit-inspired capability-scoped `HtmlBuilder[Caps]` & `inert_html`.

Re-entrant and zero-global (no ambient JS-style frame stack): capabilities are
tracked at compile time in the `Caps` bitmask so static/reusable views using
`inert_html()` flow covariantly anywhere while inline `<script>`/`<style>`,
CSRF tokens, locale hooks, and Datastar attributes require explicit capabilities.
"""

from std.builtin.tuple import __TupleLike
from std.collections.string import StringSpan
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from .attrs import (
    ClassAttr,
    DatastarEventAttr,
    DatastarPrefixedAttr,
    DynamicAttr,
    HtmlAttr,
    IntAttr,
    OptionalAttr,
    StaticAttr,
    StaticBoolAttr,
    StyleAttr,
    UrlAttr,
    emit_attrs_tuple,
    validate_attr_tuple,
)
from .elements import (
    CommentNode,
    CsrfHiddenInputNode,
    DoctypeNode,
    EachNode,
    EachRangeNode,
    EachWithCtxNode,
    Element,
    EmptyNode,
    Fragment,
    HtmlNode,
    IntTextNode,
    NoncedScriptNode,
    NoncedStyleNode,
    OptionalNode,
    SHADOW_ROOT_CLOSED,
    SHADOW_ROOT_OPEN,
    ScriptJsonNode,
    ShadowRootNode,
    StaticTextNode,
    StreamOutletNode,
    TextAreaElement,
    TextNode,
    TrustedHtmlNode,
    VoidElement,
    WhenNode,
)
from .sink import HtmlSink, TrustedHtml

# Capability bitflags
comptime HTML_CAP_NONE: UInt32 = UInt32(0)
comptime HTML_CAP_NONCE: UInt32 = UInt32(1) << 0
comptime HTML_CAP_LOCALE: UInt32 = UInt32(1) << 1
comptime HTML_CAP_CSRF: UInt32 = UInt32(1) << 2
comptime HTML_CAP_DATASTAR: UInt32 = UInt32(1) << 3
comptime HTML_CAP_ALL: UInt32 = (
    HTML_CAP_NONCE | HTML_CAP_LOCALE | HTML_CAP_CSRF | HTML_CAP_DATASTAR
)


struct NoncedScriptSrcNode[
    Attrs: __TupleLike & Movable & Deinitable,
    nonce_origin: ImmOrigin,
    src_origin: ImmOrigin,
](HtmlNode, UnsafeAuditedCapture):
    """External `<script src=\"...\">` automatically injecting CSP nonce and sanitizing `src` via `UrlAttr`.
    """

    var nonce: StringSpan[Self.nonce_origin]
    var src: StringSpan[Self.src_origin]
    var attrs: Self.Attrs
    var module: Bool
    var defer: Bool
    var async_: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Attrs]()
        comptime assert (
            Self
            == NoncedScriptSrcNode[Self.Attrs, ImmStaticOrigin, ImmStaticOrigin]
        ), "NoncedScriptSrcNode in Effect capture must have ImmStaticOrigin"

    def __init__(
        out self,
        nonce: StringSpan[Self.nonce_origin],
        src: StringSpan[Self.src_origin],
        var attrs: Self.Attrs,
        module: Bool = True,
        defer: Bool = False,
        async_: Bool = False,
    ):
        validate_attr_tuple[Self.Attrs]()
        self.nonce = nonce
        self.src = src
        self.attrs = attrs^
        self.module = module
        self.defer = defer
        self.async_ = async_

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        if not sink.is_emitting():
            return
        var mark = sink.checkpoint()
        sink.write_static["<script"]()
        if self.module:
            sink.write_static[' type="module"']()
        if len(self.nonce.as_bytes()) > 0:
            sink.write_static[' nonce="']()
            sink.write_escaped_attr(self.nonce)
            sink.write_byte(UInt8(ord('"')))
        UrlAttr["src", Self.src_origin](self.src).emit_direct(sink)
        if self.defer:
            sink.write_static[" defer"]()
        if self.async_:
            sink.write_static[" async"]()
        emit_attrs_tuple(self.attrs, sink)
        sink.write_static["></script>"]()
        if sink.has_error():
            sink.rollback(mark)


struct ScriptJsonDataNode[
    Attrs: __TupleLike & Movable & Deinitable,
    nonce_origin: ImmOrigin,
    id_origin: ImmOrigin,
    json_origin: ImmOrigin,
](HtmlNode, UnsafeAuditedCapture):
    """Typed `<script type=\"application/json\" [id=\"...\"] [nonce=\"...\"]>` with script-safe JSON escaping.
    """

    var nonce: StringSpan[Self.nonce_origin]
    var id: StringSpan[Self.id_origin]
    var attrs: Self.Attrs
    var json: StringSpan[Self.json_origin]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Attrs]()
        comptime assert (
            Self
            == ScriptJsonDataNode[
                Self.Attrs, ImmStaticOrigin, ImmStaticOrigin, ImmStaticOrigin
            ]
        ), "ScriptJsonDataNode in Effect capture must have ImmStaticOrigin"

    def __init__(
        out self,
        nonce: StringSpan[Self.nonce_origin],
        id: StringSpan[Self.id_origin],
        var attrs: Self.Attrs,
        json: StringSpan[Self.json_origin],
    ):
        validate_attr_tuple[Self.Attrs]()
        self.nonce = nonce
        self.id = id
        self.attrs = attrs^
        self.json = json

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        if not sink.is_emitting():
            return
        var mark = sink.checkpoint()
        sink.write_static['<script type="application/json"']()
        if len(self.id.as_bytes()) > 0:
            sink.write_static[' id="']()
            sink.write_escaped_attr(self.id)
            sink.write_byte(UInt8(ord('"')))
        emit_attrs_tuple(self.attrs, sink)
        if len(self.nonce.as_bytes()) > 0:
            sink.write_static[' nonce="']()
            sink.write_escaped_attr(self.nonce)
            sink.write_byte(UInt8(ord('"')))
        sink.write_byte(UInt8(ord(">")))
        sink.write_script_json_escaped(self.json)
        sink.write_static["</script>"]()
        if sink.has_error():
            sink.rollback(mark)


struct CspNonceMetaNode[nonce_origin: ImmOrigin](
    Copyable, HtmlNode, ImplicitlyCopyable, UnsafeAuditedCapture
):
    """`<meta property=\"csp-nonce\" nonce=\"...\">` emitted when request CSP nonce is non-empty.
    """

    var nonce: StringSpan[Self.nonce_origin]

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self == CspNonceMetaNode[ImmStaticOrigin]
        ), "CspNonceMetaNode in Effect capture must have ImmStaticOrigin"

    def __init__(out self, nonce: StringSpan[Self.nonce_origin]):
        self.nonce = nonce

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        if not sink.is_emitting():
            return
        if len(self.nonce.as_bytes()) == 0:
            return
        var mark = sink.checkpoint()
        sink.write_static['<meta property="csp-nonce" nonce="']()
        sink.write_escaped_attr(self.nonce)
        sink.write_static['">']()
        if sink.has_error():
            sink.rollback(mark)


struct HtmlBuilder[
    Caps: UInt32 = HTML_CAP_NONE,
    ctx_origin: ImmOrigin = ImmStaticOrigin,
    csrf_origin: ImmOrigin = ctx_origin,
    locale_origin: ImmOrigin = ctx_origin,
](Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture):
    """Unforgeable capability-scoped HTML5/SVG/Datastar builder (re-entrant, zero globals).
    """

    var _nonce: StringSpan[Self.ctx_origin]
    var _csrf_token: StringSpan[Self.csrf_origin]
    var _locale: StringSpan[Self.locale_origin]
    var _csrf_field_name: StaticString

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self
            == HtmlBuilder[
                Self.Caps, ImmStaticOrigin, ImmStaticOrigin, ImmStaticOrigin
            ]
        ), "HtmlBuilder stored in an Effect capture must have ImmStaticOrigin"

    def __init__(
        out self,
        nonce: StringSpan[Self.ctx_origin],
        csrf_token: StringSpan[Self.csrf_origin],
        locale: StringSpan[Self.locale_origin],
        csrf_field_name: StaticString,
    ):
        self._nonce = nonce
        self._csrf_token = csrf_token
        self._locale = locale
        self._csrf_field_name = csrf_field_name

    @staticmethod
    def inert() -> HtmlBuilder[HTML_CAP_NONE, ImmStaticOrigin]:
        """Module-scope static builder; flows anywhere, forbids nonce/locale/CSRF/Datastar.
        """
        return HtmlBuilder[HTML_CAP_NONE, ImmStaticOrigin](
            StringSpan(""),
            StringSpan(""),
            StringSpan(""),
            "",
        )

    @staticmethod
    def with_datastar() -> HtmlBuilder[HTML_CAP_DATASTAR, ImmStaticOrigin]:
        """Static builder with Datastar hypermedia attributes enabled."""
        return HtmlBuilder[HTML_CAP_DATASTAR, ImmStaticOrigin](
            StringSpan(""),
            StringSpan(""),
            StringSpan(""),
            "",
        )

    @staticmethod
    def with_nonce[
        o: ImmOrigin, //
    ](nonce: StringSpan[o]) -> HtmlBuilder[HTML_CAP_NONCE, o]:
        return HtmlBuilder[HTML_CAP_NONCE, o](
            nonce,
            StringSpan[o](),
            StringSpan[o](),
            "",
        )

    @staticmethod
    def with_csrf[
        o: ImmOrigin, //
    ](token: StringSpan[o], csrf_field_name: StaticString) -> HtmlBuilder[
        HTML_CAP_CSRF, o
    ]:
        return HtmlBuilder[HTML_CAP_CSRF, o](
            StringSpan[o](),
            token,
            StringSpan[o](),
            csrf_field_name,
        )

    @staticmethod
    def with_locale[
        o: ImmOrigin, //
    ](locale: StringSpan[o]) -> HtmlBuilder[HTML_CAP_LOCALE, o]:
        return HtmlBuilder[HTML_CAP_LOCALE, o](
            StringSpan[o](),
            StringSpan[o](),
            locale,
            "",
        )

    @staticmethod
    def with_request_context[
        TargetCaps: UInt32,
        nonce_o: ImmOrigin = ImmStaticOrigin,
        csrf_o: ImmOrigin = ImmStaticOrigin,
        locale_o: ImmOrigin = ImmStaticOrigin,
    ](
        *,
        csrf_field_name: StaticString,
        nonce: StringSpan[nonce_o] = StaticString(""),
        csrf_token: StringSpan[csrf_o] = StaticString(""),
        locale: StringSpan[locale_o] = StaticString(""),
    ) -> HtmlBuilder[TargetCaps, nonce_o, csrf_o, locale_o]:
        return HtmlBuilder[TargetCaps, nonce_o, csrf_o, locale_o](
            nonce, csrf_token, locale, csrf_field_name
        )

    def narrow[
        TargetCaps: UInt32
    ](self) -> HtmlBuilder[
        TargetCaps, Self.ctx_origin, Self.csrf_origin, Self.locale_origin
    ]:
        """Covariantly narrow capabilities (dropping bits is allowed; escalation fails to compile).
        """
        comptime assert (
            TargetCaps & Self.Caps
        ) == TargetCaps, (
            "HtmlBuilder.narrow cannot escalate capabilities beyond Self.Caps"
        )
        return HtmlBuilder[
            TargetCaps, Self.ctx_origin, Self.csrf_origin, Self.locale_origin
        ](
            self._nonce,
            self._csrf_token,
            self._locale,
            self._csrf_field_name,
        )

    # -----------------------------------------------------------------------
    # Document & Content Nodes
    # -----------------------------------------------------------------------

    def doctype(self) -> DoctypeNode:
        return DoctypeNode()

    def document[
        A: __TupleLike & Movable & Deinitable,
        C: __TupleLike & Movable & Deinitable,
    ](self, var attrs: A, var children: C) -> Fragment[
        Tuple[DoctypeNode, Element["html", A, C]]
    ]:
        """Emit `<!DOCTYPE html><html ...>...</html>`."""
        return Fragment[Tuple[DoctypeNode, Element["html", A, C]]](
            (DoctypeNode(), Element["html", A, C](attrs^, children^))
        )

    def text[o: ImmOrigin](self, content: StringSpan[o]) -> TextNode[o]:
        return TextNode[o](content)

    def static_text[Text: StaticString](self) -> StaticTextNode[Text]:
        return StaticTextNode[Text]()

    def int_text(self, value: Int) -> IntTextNode:
        return IntTextNode(value)

    def raw[o: ImmOrigin](self, trusted: TrustedHtml[o]) -> TrustedHtmlNode[o]:
        """Emit pre-trusted/sanitized HTML; requires explicit `TrustedHtml` provenance.
        """
        return TrustedHtmlNode[o](trusted)

    def comment[o: ImmOrigin](self, text: StringSpan[o]) -> CommentNode[o]:
        return CommentNode[o](text)

    def empty(self) -> EmptyNode:
        return EmptyNode()

    def when[
        Inner: HtmlNode
    ](self, condition: Bool, var inner: Inner) -> WhenNode[Inner]:
        return WhenNode[Inner](condition, inner^)

    def optional[
        Inner: HtmlNode
    ](self, var inner: Optional[Inner]) -> OptionalNode[Inner]:
        return OptionalNode[Inner](inner^)

    def frag[
        C: __TupleLike & Movable & Deinitable
    ](self, var children: C) -> Fragment[C]:
        return Fragment[C](children^)

    def each[
        T: Copyable & Deinitable,
        items_origin: ImmOrigin,
        Node: HtmlNode,
        render: def(T, Int) thin -> Node,
    ](self, items: Span[mut=False, T, items_origin]) -> EachNode[
        T, items_origin, Node, render
    ]:
        return EachNode[T, items_origin, Node, render](items)

    def each_with_ctx[
        T: Copyable & Deinitable,
        items_origin: ImmOrigin,
        Ctx: Copyable & Deinitable,
        Node: HtmlNode,
        render: def(Ctx, T, Int) thin -> Node,
    ](
        self, items: Span[mut=False, T, items_origin], var ctx: Ctx
    ) -> EachWithCtxNode[T, items_origin, Ctx, Node, render]:
        return EachWithCtxNode[T, items_origin, Ctx, Node, render](items, ctx^)

    def each_range[
        Ctx: Copyable & Deinitable,
        Node: HtmlNode,
        render: def(Ctx, Int) thin -> Node,
    ](self, count: Int, var ctx: Ctx) -> EachRangeNode[Ctx, Node, render]:
        return EachRangeNode[Ctx, Node, render](count, ctx^)

    # -----------------------------------------------------------------------
    # HTML5 Structural, Text, Table, Form & SVG Elements
    # -----------------------------------------------------------------------

    def element[
        Tag: StaticString,
        A: __TupleLike & Movable & Deinitable,
        C: __TupleLike & Movable & Deinitable,
    ](self, var attrs: A, var children: C) -> Element[Tag, A, C]:
        return Element[Tag, A, C](attrs^, children^)

    def void_element[
        Tag: StaticString,
        A: __TupleLike & Movable & Deinitable,
    ](self, var attrs: A) -> VoidElement[Tag, A]:
        return VoidElement[Tag, A](attrs^)

    def html[
        A: __TupleLike & Movable & Deinitable,
        C: __TupleLike & Movable & Deinitable,
    ](self, var attrs: A, var children: C) -> Element["html", A, C]:
        return Element["html", A, C](attrs^, children^)

    def head[
        A: __TupleLike & Movable & Deinitable,
        C: __TupleLike & Movable & Deinitable,
    ](self, var attrs: A, var children: C) -> Element["head", A, C]:
        return Element["head", A, C](attrs^, children^)

    def title[
        A: __TupleLike & Movable & Deinitable,
        C: __TupleLike & Movable & Deinitable,
    ](self, var attrs: A, var children: C) -> Element["title", A, C]:
        return Element["title", A, C](attrs^, children^)

    def meta[
        A: __TupleLike & Movable & Deinitable
    ](self, var attrs: A) -> VoidElement["meta", A]:
        return VoidElement["meta", A](attrs^)

    def link[
        A: __TupleLike & Movable & Deinitable
    ](self, var attrs: A) -> VoidElement["link", A]:
        return VoidElement["link", A](attrs^)

    def body[
        A: __TupleLike & Movable & Deinitable,
        C: __TupleLike & Movable & Deinitable,
    ](self, var attrs: A, var children: C) -> Element["body", A, C]:
        return Element["body", A, C](attrs^, children^)

    def header[
        A: __TupleLike & Movable & Deinitable,
        C: __TupleLike & Movable & Deinitable,
    ](self, var attrs: A, var children: C) -> Element["header", A, C]:
        return Element["header", A, C](attrs^, children^)

    def nav[
        A: __TupleLike & Movable & Deinitable,
        C: __TupleLike & Movable & Deinitable,
    ](self, var attrs: A, var children: C) -> Element["nav", A, C]:
        return Element["nav", A, C](attrs^, children^)

    def main_el[
        A: __TupleLike & Movable & Deinitable,
        C: __TupleLike & Movable & Deinitable,
    ](self, var attrs: A, var children: C) -> Element["main", A, C]:
        return Element["main", A, C](attrs^, children^)

    def section[
        A: __TupleLike & Movable & Deinitable,
        C: __TupleLike & Movable & Deinitable,
    ](self, var attrs: A, var children: C) -> Element["section", A, C]:
        return Element["section", A, C](attrs^, children^)

    def article[
        A: __TupleLike & Movable & Deinitable,
        C: __TupleLike & Movable & Deinitable,
    ](self, var attrs: A, var children: C) -> Element["article", A, C]:
        return Element["article", A, C](attrs^, children^)

    def aside[
        A: __TupleLike & Movable & Deinitable,
        C: __TupleLike & Movable & Deinitable,
    ](self, var attrs: A, var children: C) -> Element["aside", A, C]:
        return Element["aside", A, C](attrs^, children^)

    def footer[
        A: __TupleLike & Movable & Deinitable,
        C: __TupleLike & Movable & Deinitable,
    ](self, var attrs: A, var children: C) -> Element["footer", A, C]:
        return Element["footer", A, C](attrs^, children^)

    def div[
        A: __TupleLike & Movable & Deinitable,
        C: __TupleLike & Movable & Deinitable,
    ](self, var attrs: A, var children: C) -> Element["div", A, C]:
        return Element["div", A, C](attrs^, children^)

    def span[
        A: __TupleLike & Movable & Deinitable,
        C: __TupleLike & Movable & Deinitable,
    ](self, var attrs: A, var children: C) -> Element["span", A, C]:
        return Element["span", A, C](attrs^, children^)

    def p[
        A: __TupleLike & Movable & Deinitable,
        C: __TupleLike & Movable & Deinitable,
    ](self, var attrs: A, var children: C) -> Element["p", A, C]:
        return Element["p", A, C](attrs^, children^)

    def h1[
        A: __TupleLike & Movable & Deinitable,
        C: __TupleLike & Movable & Deinitable,
    ](self, var attrs: A, var children: C) -> Element["h1", A, C]:
        return Element["h1", A, C](attrs^, children^)

    def h2[
        A: __TupleLike & Movable & Deinitable,
        C: __TupleLike & Movable & Deinitable,
    ](self, var attrs: A, var children: C) -> Element["h2", A, C]:
        return Element["h2", A, C](attrs^, children^)

    def h3[
        A: __TupleLike & Movable & Deinitable,
        C: __TupleLike & Movable & Deinitable,
    ](self, var attrs: A, var children: C) -> Element["h3", A, C]:
        return Element["h3", A, C](attrs^, children^)

    def h4[
        A: __TupleLike & Movable & Deinitable,
        C: __TupleLike & Movable & Deinitable,
    ](self, var attrs: A, var children: C) -> Element["h4", A, C]:
        return Element["h4", A, C](attrs^, children^)

    def h5[
        A: __TupleLike & Movable & Deinitable,
        C: __TupleLike & Movable & Deinitable,
    ](self, var attrs: A, var children: C) -> Element["h5", A, C]:
        return Element["h5", A, C](attrs^, children^)

    def h6[
        A: __TupleLike & Movable & Deinitable,
        C: __TupleLike & Movable & Deinitable,
    ](self, var attrs: A, var children: C) -> Element["h6", A, C]:
        return Element["h6", A, C](attrs^, children^)

    def a[
        A: __TupleLike & Movable & Deinitable,
        C: __TupleLike & Movable & Deinitable,
    ](self, var attrs: A, var children: C) -> Element["a", A, C]:
        return Element["a", A, C](attrs^, children^)

    def ul[
        A: __TupleLike & Movable & Deinitable,
        C: __TupleLike & Movable & Deinitable,
    ](self, var attrs: A, var children: C) -> Element["ul", A, C]:
        return Element["ul", A, C](attrs^, children^)

    def ol[
        A: __TupleLike & Movable & Deinitable,
        C: __TupleLike & Movable & Deinitable,
    ](self, var attrs: A, var children: C) -> Element["ol", A, C]:
        return Element["ol", A, C](attrs^, children^)

    def li[
        A: __TupleLike & Movable & Deinitable,
        C: __TupleLike & Movable & Deinitable,
    ](self, var attrs: A, var children: C) -> Element["li", A, C]:
        return Element["li", A, C](attrs^, children^)

    def table[
        A: __TupleLike & Movable & Deinitable,
        C: __TupleLike & Movable & Deinitable,
    ](self, var attrs: A, var children: C) -> Element["table", A, C]:
        return Element["table", A, C](attrs^, children^)

    def thead[
        A: __TupleLike & Movable & Deinitable,
        C: __TupleLike & Movable & Deinitable,
    ](self, var attrs: A, var children: C) -> Element["thead", A, C]:
        return Element["thead", A, C](attrs^, children^)

    def tbody[
        A: __TupleLike & Movable & Deinitable,
        C: __TupleLike & Movable & Deinitable,
    ](self, var attrs: A, var children: C) -> Element["tbody", A, C]:
        return Element["tbody", A, C](attrs^, children^)

    def tr[
        A: __TupleLike & Movable & Deinitable,
        C: __TupleLike & Movable & Deinitable,
    ](self, var attrs: A, var children: C) -> Element["tr", A, C]:
        return Element["tr", A, C](attrs^, children^)

    def th[
        A: __TupleLike & Movable & Deinitable,
        C: __TupleLike & Movable & Deinitable,
    ](self, var attrs: A, var children: C) -> Element["th", A, C]:
        return Element["th", A, C](attrs^, children^)

    def td[
        A: __TupleLike & Movable & Deinitable,
        C: __TupleLike & Movable & Deinitable,
    ](self, var attrs: A, var children: C) -> Element["td", A, C]:
        return Element["td", A, C](attrs^, children^)

    def form[
        A: __TupleLike & Movable & Deinitable,
        C: __TupleLike & Movable & Deinitable,
    ](self, var attrs: A, var children: C) -> Element["form", A, C]:
        return Element["form", A, C](attrs^, children^)

    def label[
        A: __TupleLike & Movable & Deinitable,
        C: __TupleLike & Movable & Deinitable,
    ](self, var attrs: A, var children: C) -> Element["label", A, C]:
        return Element["label", A, C](attrs^, children^)

    def input[
        A: __TupleLike & Movable & Deinitable
    ](self, var attrs: A) -> VoidElement["input", A]:
        return VoidElement["input", A](attrs^)

    def button[
        A: __TupleLike & Movable & Deinitable,
        C: __TupleLike & Movable & Deinitable,
    ](self, var attrs: A, var children: C) -> Element["button", A, C]:
        return Element["button", A, C](attrs^, children^)

    def select[
        A: __TupleLike & Movable & Deinitable,
        C: __TupleLike & Movable & Deinitable,
    ](self, var attrs: A, var children: C) -> Element["select", A, C]:
        return Element["select", A, C](attrs^, children^)

    def option[
        A: __TupleLike & Movable & Deinitable,
        C: __TupleLike & Movable & Deinitable,
    ](self, var attrs: A, var children: C) -> Element["option", A, C]:
        return Element["option", A, C](attrs^, children^)

    def textarea[
        A: __TupleLike & Movable & Deinitable,
        vo: ImmOrigin,
    ](self, var attrs: A, value: StringSpan[vo]) -> TextAreaElement[A, vo]:
        """Controlled `<textarea>` forbidding children and `TrustedHtml` at compile time.
        """
        return TextAreaElement[A, vo](attrs^, value)

    def img[
        A: __TupleLike & Movable & Deinitable
    ](self, var attrs: A) -> VoidElement["img", A]:
        return VoidElement["img", A](attrs^)

    def br(self) -> VoidElement["br", Tuple[]]:
        return VoidElement["br", Tuple[]](())

    def br[
        A: __TupleLike & Movable & Deinitable
    ](self, var attrs: A) -> VoidElement["br", A]:
        return VoidElement["br", A](attrs^)

    def hr(self) -> VoidElement["hr", Tuple[]]:
        return VoidElement["hr", Tuple[]](())

    def hr[
        A: __TupleLike & Movable & Deinitable
    ](self, var attrs: A) -> VoidElement["hr", A]:
        return VoidElement["hr", A](attrs^)

    def svg[
        A: __TupleLike & Movable & Deinitable,
        C: __TupleLike & Movable & Deinitable,
    ](self, var attrs: A, var children: C) -> Element["svg", A, C]:
        return Element["svg", A, C](attrs^, children^)

    def path[
        A: __TupleLike & Movable & Deinitable,
        C: __TupleLike & Movable & Deinitable,
    ](self, var attrs: A, var children: C) -> Element["path", A, C]:
        return Element["path", A, C](attrs^, children^)

    def circle[
        A: __TupleLike & Movable & Deinitable,
        C: __TupleLike & Movable & Deinitable,
    ](self, var attrs: A, var children: C) -> Element["circle", A, C]:
        return Element["circle", A, C](attrs^, children^)

    def rect[
        A: __TupleLike & Movable & Deinitable,
        C: __TupleLike & Movable & Deinitable,
    ](self, var attrs: A, var children: C) -> Element["rect", A, C]:
        return Element["rect", A, C](attrs^, children^)

    def dialog[
        A: __TupleLike & Movable & Deinitable,
        C: __TupleLike & Movable & Deinitable,
    ](self, var attrs: A, var children: C) -> Element["dialog", A, C]:
        return Element["dialog", A, C](attrs^, children^)

    def template[
        A: __TupleLike & Movable & Deinitable,
        C: __TupleLike & Movable & Deinitable,
    ](self, var attrs: A, var children: C) -> Element["template", A, C]:
        return Element["template", A, C](attrs^, children^)

    def shadow_root[
        mode: StaticString = SHADOW_ROOT_OPEN,
        A: __TupleLike & Movable & Deinitable = Tuple[],
        C: __TupleLike & Movable & Deinitable = Tuple[],
    ](self, var attrs: A, var children: C) -> ShadowRootNode[mode, A, C]:
        """Emit standard WHATWG Declarative Shadow DOM `<template shadowrootmode="open|closed">`.
        """
        return ShadowRootNode[mode, A, C](attrs^, children^)

    def slot[
        A: __TupleLike & Movable & Deinitable,
        C: __TupleLike & Movable & Deinitable,
    ](self, var attrs: A, var children: C) -> Element["slot", A, C]:
        """Emit standard HTML5 `<slot ...>fallback</slot>` element."""
        return Element["slot", A, C](attrs^, children^)

    def stream_outlet(self) -> StreamOutletNode:
        """Zero-size streaming split marker inside ONE complete HTML document or element tree.
        """
        return StreamOutletNode()

    # -----------------------------------------------------------------------
    # Capability-Gated Security & Hypermedia Builders (`comptime assert`)
    # -----------------------------------------------------------------------

    def script_inline[
        A: __TupleLike & Movable & Deinitable,
        code_origin: ImmOrigin,
    ](self, var attrs: A, code: StringSpan[code_origin]) -> NoncedScriptNode[
        A, Self.ctx_origin, code_origin
    ]:
        """Emit inline `<script nonce=\"...\">` (requires `HTML_CAP_NONCE`, checks raw-text breakout).
        """
        comptime assert (Self.Caps & HTML_CAP_NONCE) != UInt32(
            0
        ), "script_inline requires HTML_CAP_NONCE capability on HtmlBuilder"
        return NoncedScriptNode[A, Self.ctx_origin, code_origin](
            self._nonce, attrs^, code
        )

    def script_json[
        A: __TupleLike & Movable & Deinitable,
        json_origin: ImmOrigin,
    ](self, var attrs: A, json: StringSpan[json_origin]) -> ScriptJsonNode[
        A, Self.ctx_origin, json_origin
    ]:
        """Emit `<script type=\"application/json\" [nonce=\"...\"]>` with script-safe JSON escaping.
        """
        comptime assert (Self.Caps & HTML_CAP_NONCE) != UInt32(
            0
        ), "script_json requires HTML_CAP_NONCE capability on HtmlBuilder"
        return ScriptJsonNode[A, Self.ctx_origin, json_origin](
            self._nonce, attrs^, json
        )

    def script_json_data[
        json_origin: ImmOrigin,
        id_origin: ImmOrigin = ImmStaticOrigin,
        //,
        *As: AnyType,
    ](
        self,
        json: StringSpan[json_origin],
        var *extra: *As,
        id: StringSpan[id_origin] = StaticString(""),
    ) -> ScriptJsonDataNode[
        Tuple[*As],
        Self.ctx_origin,
        id_origin,
        json_origin,
    ] where (
        As.all_conforms_to[Movable]() and As.all_conforms_to[Deinitable]()
    ):
        """Emit `<script type=\"application/json\" [id=\"...\"] [nonce=\"...\"]>` with script-safe JSON escaping.
        """
        comptime assert (Self.Caps & HTML_CAP_NONCE) != UInt32(
            0
        ), "script_json_data requires HTML_CAP_NONCE capability on HtmlBuilder"
        return ScriptJsonDataNode[
            Tuple[*As],
            Self.ctx_origin,
            id_origin,
            json_origin,
        ](
            self._nonce,
            id,
            Tuple[*As](*extra^),
            json,
        )

    def script_src[
        src_o: ImmOrigin,
        //,
        *As: AnyType,
    ](
        self,
        src_url: StringSpan[src_o],
        var *extra: *As,
        module: Bool = True,
        defer: Bool = False,
        async_: Bool = False,
    ) -> NoncedScriptSrcNode[Tuple[*As], Self.ctx_origin, src_o] where (
        As.all_conforms_to[Movable]() and As.all_conforms_to[Deinitable]()
    ):
        """Emit `<script type=\"module\" nonce=\"...\" src=\"...\">` (requires `HTML_CAP_NONCE`, sanitizes `src`).
        """
        comptime assert (Self.Caps & HTML_CAP_NONCE) != UInt32(
            0
        ), "script_src requires HTML_CAP_NONCE capability on HtmlBuilder"
        return NoncedScriptSrcNode[Tuple[*As], Self.ctx_origin, src_o](
            self._nonce,
            src_url,
            Tuple[*As](*extra^),
            module=module,
            defer=defer,
            async_=async_,
        )

    def csp_nonce_meta(self) -> CspNonceMetaNode[Self.ctx_origin]:
        """Emit `<meta property=\"csp-nonce\" nonce=\"...\">` when nonce is non-empty (requires `HTML_CAP_NONCE`).
        """
        comptime assert (Self.Caps & HTML_CAP_NONCE) != UInt32(
            0
        ), "csp_nonce_meta requires HTML_CAP_NONCE capability on HtmlBuilder"
        return CspNonceMetaNode[Self.ctx_origin](self._nonce)

    def style_inline[
        A: __TupleLike & Movable & Deinitable,
        css_origin: ImmOrigin,
    ](self, var attrs: A, css: StringSpan[css_origin]) -> NoncedStyleNode[
        A, Self.ctx_origin, css_origin
    ]:
        """Emit inline `<style nonce=\"...\">` (requires `HTML_CAP_NONCE`, checks raw-text breakout).
        """
        comptime assert (Self.Caps & HTML_CAP_NONCE) != UInt32(
            0
        ), "style_inline requires HTML_CAP_NONCE capability on HtmlBuilder"
        return NoncedStyleNode[A, Self.ctx_origin, css_origin](
            self._nonce, attrs^, css
        )

    def csrf_hidden_input(
        self,
    ) -> CsrfHiddenInputNode[ImmStaticOrigin, Self.csrf_origin]:
        """Emit hidden CSRF `<input>` using request token (requires `HTML_CAP_CSRF`).
        """
        comptime assert (Self.Caps & HTML_CAP_CSRF) != UInt32(
            0
        ), "csrf_hidden_input requires HTML_CAP_CSRF capability on HtmlBuilder"
        return CsrfHiddenInputNode[ImmStaticOrigin, Self.csrf_origin](
            self._csrf_token, StringSpan(self._csrf_field_name)
        )

    def locale(self) -> StringSpan[Self.locale_origin]:
        """Read request locale tag (requires `HTML_CAP_LOCALE`)."""
        comptime assert (Self.Caps & HTML_CAP_LOCALE) != UInt32(
            0
        ), "locale requires HTML_CAP_LOCALE capability on HtmlBuilder"
        return self._locale

    def locale_attr(self) -> StaticAttr["lang", Self.locale_origin]:
        """Emit `lang=\"<locale>\"` from request context (requires `HTML_CAP_LOCALE`).
        """
        comptime assert (Self.Caps & HTML_CAP_LOCALE) != UInt32(
            0
        ), "locale_attr requires HTML_CAP_LOCALE capability on HtmlBuilder"
        return StaticAttr["lang", Self.locale_origin](self._locale)

    def on_click[
        o: ImmOrigin, //
    ](self, expr: StringSpan[o]) -> DatastarEventAttr["click", o]:
        """Datastar `data-on:click` handler (requires `HTML_CAP_DATASTAR`; chains with `; `).
        """
        comptime assert (Self.Caps & HTML_CAP_DATASTAR) != UInt32(
            0
        ), "on_click requires HTML_CAP_DATASTAR capability on HtmlBuilder"
        return DatastarEventAttr["click", o](expr)

    def on_event[
        o: ImmOrigin, //, Event: StaticString
    ](self, expr: StringSpan[o]) -> DatastarEventAttr[Event, o]:
        """Datastar `data-on:<Event>` handler (supports modifiers like `keydown__window`).
        """
        comptime assert (Self.Caps & HTML_CAP_DATASTAR) != UInt32(
            0
        ), "on_event requires HTML_CAP_DATASTAR capability on HtmlBuilder"
        return DatastarEventAttr[Event, o](expr)

    def signals[
        o: ImmOrigin, //
    ](self, json: StringSpan[o]) -> StaticAttr["data-signals", o]:
        """Datastar `data-signals` declaration (requires `HTML_CAP_DATASTAR`).
        """
        comptime assert (Self.Caps & HTML_CAP_DATASTAR) != UInt32(
            0
        ), "signals requires HTML_CAP_DATASTAR capability on HtmlBuilder"
        return StaticAttr["data-signals", o](json)

    def bind[
        o: ImmOrigin, //
    ](self, signal: StringSpan[o]) -> StaticAttr["data-bind", o]:
        """Datastar `data-bind` two-way binding (requires `HTML_CAP_DATASTAR`).
        """
        comptime assert (Self.Caps & HTML_CAP_DATASTAR) != UInt32(
            0
        ), "bind requires HTML_CAP_DATASTAR capability on HtmlBuilder"
        return StaticAttr["data-bind", o](signal)

    def show[
        o: ImmOrigin, //
    ](self, expr: StringSpan[o]) -> StaticAttr["data-show", o]:
        """Datastar `data-show` visibility expression (requires `HTML_CAP_DATASTAR`).
        """
        comptime assert (Self.Caps & HTML_CAP_DATASTAR) != UInt32(
            0
        ), "show requires HTML_CAP_DATASTAR capability on HtmlBuilder"
        return StaticAttr["data-show", o](expr)

    def data_text[
        o: ImmOrigin, //
    ](self, expr: StringSpan[o]) -> StaticAttr["data-text", o]:
        """Datastar `data-text` reactive text expression (requires `HTML_CAP_DATASTAR`).
        """
        comptime assert (Self.Caps & HTML_CAP_DATASTAR) != UInt32(
            0
        ), "data_text requires HTML_CAP_DATASTAR capability on HtmlBuilder"
        return StaticAttr["data-text", o](expr)

    def data_class[
        o: ImmOrigin, //, Cls: StaticString
    ](self, expr: StringSpan[o]) -> DatastarPrefixedAttr["data-class:", Cls, o]:
        """Datastar `data-class:<Cls>` reactive class binding (requires `HTML_CAP_DATASTAR`).
        """
        comptime assert (Self.Caps & HTML_CAP_DATASTAR) != UInt32(
            0
        ), "data_class requires HTML_CAP_DATASTAR capability on HtmlBuilder"
        return DatastarPrefixedAttr["data-class:", Cls, o](expr)

    def data_attr[
        o: ImmOrigin, //, Attr: StaticString
    ](self, expr: StringSpan[o]) -> DatastarPrefixedAttr["data-attr:", Attr, o]:
        """Datastar `data-attr:<Attr>` reactive attribute binding (requires `HTML_CAP_DATASTAR`).
        """
        comptime assert (Self.Caps & HTML_CAP_DATASTAR) != UInt32(
            0
        ), "data_attr requires HTML_CAP_DATASTAR capability on HtmlBuilder"
        return DatastarPrefixedAttr["data-attr:", Attr, o](expr)

    def data_effect[
        o: ImmOrigin, //
    ](self, expr: StringSpan[o]) -> StaticAttr["data-effect", o]:
        """Datastar `data-effect` side-effect expression (requires `HTML_CAP_DATASTAR`).
        """
        comptime assert (Self.Caps & HTML_CAP_DATASTAR) != UInt32(
            0
        ), "data_effect requires HTML_CAP_DATASTAR capability on HtmlBuilder"
        return StaticAttr["data-effect", o](expr)

    def data_init[
        o: ImmOrigin, //
    ](self, expr: StringSpan[o]) -> StaticAttr["data-init", o]:
        """Datastar `data-init` initialization expression (requires `HTML_CAP_DATASTAR`).
        """
        comptime assert (Self.Caps & HTML_CAP_DATASTAR) != UInt32(
            0
        ), "data_init requires HTML_CAP_DATASTAR capability on HtmlBuilder"
        return StaticAttr["data-init", o](expr)

    # -----------------------------------------------------------------------
    # Ergonomic Attribute Helpers on HtmlBuilder
    # -----------------------------------------------------------------------

    def attr[
        o: ImmOrigin, //, Name: StaticString
    ](self, value: StringSpan[o]) -> StaticAttr[Name, o]:
        return StaticAttr[Name, o](value)

    def bool_attr[
        Name: StaticString
    ](self, enabled: Bool = True) -> StaticBoolAttr[Name]:
        return StaticBoolAttr[Name](enabled)

    def opt_attr[
        o: ImmOrigin, //, Name: StaticString
    ](self, value: Optional[StringSpan[o]]) -> OptionalAttr[Name, o]:
        return OptionalAttr[Name, o](value)

    def dyn_attr[
        o: ImmOrigin
    ](self, name: StringSpan[o], value: StringSpan[o]) -> DynamicAttr[o]:
        return DynamicAttr[o](name, value)

    def cls[o: ImmOrigin](self, classes: StringSpan[o]) -> ClassAttr[o]:
        return ClassAttr[o](classes)

    def style[o: ImmOrigin](self, css: StringSpan[o]) -> StyleAttr[o]:
        return StyleAttr[o](css)

    def id[o: ImmOrigin](self, value: StringSpan[o]) -> StaticAttr["id", o]:
        return StaticAttr["id", o](value)

    def href[o: ImmOrigin](self, url: StringSpan[o]) -> UrlAttr["href", o]:
        return UrlAttr["href", o](url)

    def src[o: ImmOrigin](self, url: StringSpan[o]) -> UrlAttr["src", o]:
        return UrlAttr["src", o](url)

    def action[o: ImmOrigin](self, url: StringSpan[o]) -> UrlAttr["action", o]:
        return UrlAttr["action", o](url)

    def formaction[
        o: ImmOrigin
    ](self, url: StringSpan[o]) -> UrlAttr["formaction", o]:
        return UrlAttr["formaction", o](url)

    def type_[
        o: ImmOrigin
    ](self, value: StringSpan[o]) -> StaticAttr["type", o]:
        return StaticAttr["type", o](value)

    def name[o: ImmOrigin](self, value: StringSpan[o]) -> StaticAttr["name", o]:
        return StaticAttr["name", o](value)

    def value[o: ImmOrigin](self, val: StringSpan[o]) -> StaticAttr["value", o]:
        return StaticAttr["value", o](val)

    def placeholder[
        o: ImmOrigin
    ](self, val: StringSpan[o]) -> StaticAttr["placeholder", o]:
        return StaticAttr["placeholder", o](val)

    def for_[o: ImmOrigin](self, val: StringSpan[o]) -> StaticAttr["for", o]:
        return StaticAttr["for", o](val)

    def method[
        o: ImmOrigin
    ](self, val: StringSpan[o]) -> StaticAttr["method", o]:
        return StaticAttr["method", o](val)

    def rel[o: ImmOrigin](self, val: StringSpan[o]) -> StaticAttr["rel", o]:
        return StaticAttr["rel", o](val)

    def alt[o: ImmOrigin](self, val: StringSpan[o]) -> StaticAttr["alt", o]:
        return StaticAttr["alt", o](val)

    def charset[
        o: ImmOrigin
    ](self, val: StringSpan[o]) -> StaticAttr["charset", o]:
        return StaticAttr["charset", o](val)

    def content[
        o: ImmOrigin
    ](self, val: StringSpan[o]) -> StaticAttr["content", o]:
        return StaticAttr["content", o](val)

    def lang[o: ImmOrigin](self, val: StringSpan[o]) -> StaticAttr["lang", o]:
        return StaticAttr["lang", o](val)

    def disabled(self, enabled: Bool = True) -> StaticBoolAttr["disabled"]:
        return StaticBoolAttr["disabled"](enabled)

    def readonly(self, enabled: Bool = True) -> StaticBoolAttr["readonly"]:
        return StaticBoolAttr["readonly"](enabled)

    def checked(self, enabled: Bool = True) -> StaticBoolAttr["checked"]:
        return StaticBoolAttr["checked"](enabled)

    def required(self, enabled: Bool = True) -> StaticBoolAttr["required"]:
        return StaticBoolAttr["required"](enabled)

    def selected(self, enabled: Bool = True) -> StaticBoolAttr["selected"]:
        return StaticBoolAttr["selected"](enabled)

    def open_(self, enabled: Bool = True) -> StaticBoolAttr["open"]:
        return StaticBoolAttr["open"](enabled)

    def slot_attr[
        o: ImmOrigin
    ](self, val: StringSpan[o]) -> StaticAttr["slot", o]:
        """Emit standard global `slot="..."` attribute for Shadow DOM projection.
        """
        return StaticAttr["slot", o](val)

    def shadowrootdelegatesfocus(
        self, enabled: Bool = True
    ) -> StaticBoolAttr["shadowrootdelegatesfocus"]:
        return StaticBoolAttr["shadowrootdelegatesfocus"](enabled)

    def shadowrootclonable(
        self, enabled: Bool = True
    ) -> StaticBoolAttr["shadowrootclonable"]:
        return StaticBoolAttr["shadowrootclonable"](enabled)

    def shadowrootserializable(
        self, enabled: Bool = True
    ) -> StaticBoolAttr["shadowrootserializable"]:
        return StaticBoolAttr["shadowrootserializable"](enabled)

    # ARIA convenience methods
    def role[o: ImmOrigin](self, val: StringSpan[o]) -> StaticAttr["role", o]:
        return StaticAttr["role", o](val)

    def aria_label[
        o: ImmOrigin
    ](self, val: StringSpan[o]) -> StaticAttr["aria-label", o]:
        return StaticAttr["aria-label", o](val)

    def aria_expanded(
        self, expanded: Bool
    ) -> StaticAttr["aria-expanded", ImmStaticOrigin]:
        return StaticAttr["aria-expanded", ImmStaticOrigin](
            StringSpan("true") if expanded else StringSpan("false")
        )

    def aria_describedby[
        o: ImmOrigin
    ](self, val: StringSpan[o]) -> StaticAttr["aria-describedby", o]:
        return StaticAttr["aria-describedby", o](val)

    def aria_invalid(
        self, invalid: Bool
    ) -> StaticAttr["aria-invalid", ImmStaticOrigin]:
        return StaticAttr["aria-invalid", ImmStaticOrigin](
            StringSpan("true") if invalid else StringSpan("false")
        )

    def aria_hidden(
        self, hidden: Bool
    ) -> StaticAttr["aria-hidden", ImmStaticOrigin]:
        return StaticAttr["aria-hidden", ImmStaticOrigin](
            StringSpan("true") if hidden else StringSpan("false")
        )

    def aria_live[
        o: ImmOrigin
    ](self, val: StringSpan[o]) -> StaticAttr["aria-live", o]:
        return StaticAttr["aria-live", o](val)

    def aria_controls[
        o: ImmOrigin
    ](self, val: StringSpan[o]) -> StaticAttr["aria-controls", o]:
        return StaticAttr["aria-controls", o](val)

    def aria_current[
        o: ImmOrigin
    ](self, val: StringSpan[o]) -> StaticAttr["aria-current", o]:
        return StaticAttr["aria-current", o](val)

    def aria_checked[
        o: ImmOrigin
    ](self, val: StringSpan[o]) -> StaticAttr["aria-checked", o]:
        return StaticAttr["aria-checked", o](val)

    def aria_modal(
        self, modal: Bool
    ) -> StaticAttr["aria-modal", ImmStaticOrigin]:
        return StaticAttr["aria-modal", ImmStaticOrigin](
            StringSpan("true") if modal else StringSpan("false")
        )

    def aria_labelledby[
        o: ImmOrigin
    ](self, val: StringSpan[o]) -> StaticAttr["aria-labelledby", o]:
        return StaticAttr["aria-labelledby", o](val)

    def tabindex(self, index: Int) -> IntAttr["tabindex"]:
        return IntAttr["tabindex"](index)

    # SVG convenience methods
    def view_box[
        o: ImmOrigin
    ](self, val: StringSpan[o]) -> StaticAttr["viewBox", o]:
        return StaticAttr["viewBox", o](val)

    def fill[o: ImmOrigin](self, val: StringSpan[o]) -> StaticAttr["fill", o]:
        return StaticAttr["fill", o](val)

    def stroke[
        o: ImmOrigin
    ](self, val: StringSpan[o]) -> StaticAttr["stroke", o]:
        return StaticAttr["stroke", o](val)

    def stroke_width[
        o: ImmOrigin
    ](self, val: StringSpan[o]) -> StaticAttr["stroke-width", o]:
        return StaticAttr["stroke-width", o](val)

    def stroke_linecap[
        o: ImmOrigin
    ](self, val: StringSpan[o]) -> StaticAttr["stroke-linecap", o]:
        return StaticAttr["stroke-linecap", o](val)

    def stroke_linejoin[
        o: ImmOrigin
    ](self, val: StringSpan[o]) -> StaticAttr["stroke-linejoin", o]:
        return StaticAttr["stroke-linejoin", o](val)

    def d[o: ImmOrigin](self, val: StringSpan[o]) -> StaticAttr["d", o]:
        return StaticAttr["d", o](val)

    def xmlns[o: ImmOrigin](self, val: StringSpan[o]) -> StaticAttr["xmlns", o]:
        return StaticAttr["xmlns", o](val)


def inert_html() -> HtmlBuilder[HTML_CAP_NONE, ImmStaticOrigin]:
    """Return a zero-capability static `HtmlBuilder` that flows covariantly anywhere.
    """
    return HtmlBuilder[HTML_CAP_NONE, ImmStaticOrigin].inert()
