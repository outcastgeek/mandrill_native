"""Tier B: Comptime monomorphic HTML nodes with void, `<textarea>`, and provenance enforcement.

Uses Mojo 1.3 `Tuple` + `TypeList` + `comptime for` so element trees lower directly to
linear byte writes into `HtmlSink` with zero intermediate VDOM nodes and zero heap Strings.
"""

from std.builtin.tuple import __TupleLike
from std.collections.string import StringSpan
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from .attrs import HtmlAttr, emit_attrs_tuple, validate_attr_tuple
from .sink import (
    HtmlError,
    HtmlSink,
    TrustedHtml,
    _eq_ascii_ci,
    is_valid_html_tag,
    is_void_tag,
)


# ---------------------------------------------------------------------------
# 1. Core HtmlNode trait & tuple validation helper
# ---------------------------------------------------------------------------


trait HtmlNode(Movable & Deinitable):
    """Renderable HTML node emitting directly into a consumer-owned `HtmlSink`.
    """

    def emit_node[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        ...


def validate_node_tuple[Children: __TupleLike & Movable & Deinitable]():
    """Compile-time proof that every element of `Children` conforms to `HtmlNode`.
    """
    comptime child_types = TypeList[Trait=AnyType, Children.__element_types]()
    comptime assert (
        Children == Tuple[*child_types]
    ), "Element children must be a Tuple of HtmlNode values"
    comptime for i in range(len(child_types)):
        comptime assert conforms_to(
            child_types[i], HtmlNode
        ), "Every child tuple element must conform to HtmlNode"


def _emit_node_item[
    T: AnyType, origin: MutOrigin
](item: T, mut sink: HtmlSink[origin]):
    comptime if conforms_to(T, HtmlNode):
        item.emit_node(sink)


trait _EmitNodeTuple:
    def _emit_node_tuple_impl[
        origin: MutOrigin
    ](self, mut sink: HtmlSink[origin]):
        ...


__extension Tuple(_EmitNodeTuple):
    def _emit_node_tuple_impl[
        origin: MutOrigin
    ](self, mut sink: HtmlSink[origin]):
        comptime n = len(Self.Ts)
        comptime if n == 0:
            return
        comptime for i in range(n):
            _emit_node_item(self[i], sink)
            if sink.has_error():
                return


def emit_node_tuple[
    Children: __TupleLike & Movable & Deinitable, origin: MutOrigin
](children: Children, mut sink: HtmlSink[origin]):
    comptime child_types = TypeList[Trait=AnyType, Children.__element_types]()
    comptime assert Children == Tuple[*child_types]
    comptime if conforms_to(Children, _EmitNodeTuple):
        children._emit_node_tuple_impl(sink)
    else:
        comptime assert (
            False
        ), "Element children must be a Tuple of HtmlNode values"


# ---------------------------------------------------------------------------
# 2. Monomorphic Element, VoidElement, and TextAreaElement
# ---------------------------------------------------------------------------


struct Element[
    Tag: StaticString,
    Attrs: __TupleLike & Movable & Deinitable,
    Children: __TupleLike & Movable & Deinitable,
](HtmlNode, UnsafeAuditedCapture):
    """Zero-allocation HTML/SVG element compiled directly into linear `HtmlSink` writes.

    Rejects invalid tag names, HTML5 void tags (use `VoidElement`), and `<textarea>`
    (use `TextAreaElement`) at compile time.
    """

    var attrs: Self.Attrs
    var children: Self.Children

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Attrs]()
        require_owned_capture[Self.Children]()

    def __init__(out self, var attrs: Self.Attrs, var children: Self.Children):
        comptime assert is_valid_html_tag(
            Self.Tag
        ), "Invalid HTML element tag name"
        comptime assert not is_void_tag(Self.Tag), (
            "Void elements cannot have children; use VoidElement / h.input /"
            " h.img"
        )
        comptime assert not _eq_ascii_ci(Self.Tag, "textarea"), (
            "Use TextAreaElement / h.textarea() which enforces a single"
            " controlled value and forbids children/TrustedHtml"
        )
        validate_attr_tuple[Self.Attrs]()
        validate_node_tuple[Self.Children]()
        self.attrs = attrs^
        self.children = children^

    def emit_node[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_byte(UInt8(ord("<")))
        sink.write_static[Self.Tag]()
        emit_attrs_tuple(self.attrs, sink)
        if sink.has_error():
            return
        sink.write_byte(UInt8(ord(">")))
        emit_node_tuple(self.children, sink)
        if sink.has_error():
            return
        sink.write_static["</"]()
        sink.write_static[Self.Tag]()
        sink.write_byte(UInt8(ord(">")))


struct VoidElement[
    Tag: StaticString,
    Attrs: __TupleLike & Movable & Deinitable,
](HtmlNode, UnsafeAuditedCapture):
    """HTML5 void element (`input`, `img`, `br`, `hr`, `meta`, `link`, ...); children are unrepresentable.
    """

    var attrs: Self.Attrs

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Attrs]()

    def __init__(out self, var attrs: Self.Attrs):
        comptime assert is_valid_html_tag(
            Self.Tag
        ), "Invalid HTML void tag name"
        comptime assert is_void_tag(
            Self.Tag
        ), "VoidElement requires an HTML5 void tag"
        validate_attr_tuple[Self.Attrs]()
        self.attrs = attrs^

    def emit_node[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_byte(UInt8(ord("<")))
        sink.write_static[Self.Tag]()
        emit_attrs_tuple(self.attrs, sink)
        if sink.has_error():
            return
        sink.write_byte(UInt8(ord(">")))


struct TextAreaElement[
    Attrs: __TupleLike & Movable & Deinitable,
    value_origin: ImmOrigin = ImmStaticOrigin,
](HtmlNode, UnsafeAuditedCapture):
    """Controlled `<textarea>` element: forbids child elements and `TrustedHtml` at compile time.
    """

    var attrs: Self.Attrs
    var value: StringSpan[Self.value_origin]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Attrs]()
        comptime assert Self == TextAreaElement[Self.Attrs, ImmStaticOrigin], (
            "TextAreaElement stored in an Effect capture must have"
            " ImmStaticOrigin"
        )

    def __init__(
        out self,
        var attrs: Self.Attrs,
        value: StringSpan[Self.value_origin],
    ):
        validate_attr_tuple[Self.Attrs]()
        self.attrs = attrs^
        self.value = value

    def emit_node[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static["<textarea"]()
        emit_attrs_tuple(self.attrs, sink)
        if sink.has_error():
            return
        sink.write_byte(UInt8(ord(">")))
        sink.write_escaped_text(self.value)
        if sink.has_error():
            return
        sink.write_static["</textarea>"]()


# ---------------------------------------------------------------------------
# 3. Text, TrustedHtml, Control-Flow, Iteration, Comment & Document Nodes
# ---------------------------------------------------------------------------


struct TextNode[origin: ImmOrigin](
    Copyable, HtmlNode, ImplicitlyCopyable, UnsafeAuditedCapture
):
    """Auto-escaped HTML text node (`& < > \" '`, `\\r` -> `&#13;`, rejects `\\0`).
    """

    var text: StringSpan[Self.origin]

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self == TextNode[ImmStaticOrigin]
        ), "TextNode stored in an Effect capture must have ImmStaticOrigin"

    def __init__(out self, text: StringSpan[Self.origin]):
        self.text = text

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        sink.write_escaped_text(self.text)


struct StaticTextNode[Text: StaticString](
    Copyable, HtmlNode, ImplicitlyCopyable, UnsafeAuditedCapture
):
    """Compile-time static text node (still HTML-escaped into `HtmlSink`)."""

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        pass

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        sink.write_escaped_bytes(Self.Text.as_bytes())


struct IntTextNode(
    Copyable, HtmlNode, ImplicitlyCopyable, UnsafeAuditedCapture
):
    """Zero-allocation integer text node."""

    var value: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, value: Int):
        self.value = value

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        sink.write_int(self.value)


struct TrustedHtmlNode[origin: ImmOrigin](
    Copyable, HtmlNode, ImplicitlyCopyable, UnsafeAuditedCapture
):
    """Raw HTML node requiring explicit `TrustedHtml[origin]` provenance."""

    var html: TrustedHtml[Self.origin]

    @staticmethod
    @inline(.always)
    def audit_capture():
        TrustedHtml[Self.origin].audit_capture()

    def __init__(out self, html: TrustedHtml[Self.origin]):
        self.html = html

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        sink.write_bytes(self.html.bytes)


struct EmptyNode(Copyable, HtmlNode, ImplicitlyCopyable, UnsafeAuditedCapture):
    """Zero-byte empty HTML node."""

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        pass

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        pass


struct WhenNode[Inner: HtmlNode](HtmlNode, UnsafeAuditedCapture):
    """Conditional node: emits `inner` only when `condition == True`."""

    var condition: Bool
    var inner: Self.Inner

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Inner]()

    def __init__(out self, condition: Bool, var inner: Self.Inner):
        self.condition = condition
        self.inner = inner^

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        if self.condition:
            self.inner.emit_node(sink)


struct OptionalNode[Inner: HtmlNode](HtmlNode, UnsafeAuditedCapture):
    """Optional node: emits inner value only when present."""

    var inner: Optional[Self.Inner]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Inner]()

    def __init__(out self, var inner: Optional[Self.Inner]):
        self.inner = inner^

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        if case .some(ref node) = self.inner:
            node.emit_node(sink)


struct Fragment[Children: __TupleLike & Movable & Deinitable](
    HtmlNode, UnsafeAuditedCapture
):
    """Wrapper-less sequence of heterogeneous `HtmlNode` children."""

    var children: Self.Children

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Children]()

    def __init__(out self, var children: Self.Children):
        validate_node_tuple[Self.Children]()
        self.children = children^

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        emit_node_tuple(self.children, sink)


struct EachNode[
    T: Copyable & Deinitable,
    items_origin: ImmOrigin,
    Node: HtmlNode,
    render: def(T, Int) thin -> Node,
](HtmlNode):
    """Dynamic iteration over a borrowed `Span[T]` using a zero-overhead caller renderer.
    """

    var items: Span[mut=False, Self.T, Self.items_origin]

    def __init__(out self, items: Span[mut=False, Self.T, Self.items_origin]):
        self.items = items

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        for i in range(len(self.items)):
            var node = Self.render(self.items[i].copy(), i)
            node.emit_node(sink)
            if sink.has_error():
                return


struct EachWithCtxNode[
    T: Copyable & Deinitable,
    items_origin: ImmOrigin,
    Ctx: Copyable & Deinitable,
    Node: HtmlNode,
    render: def(Ctx, T, Int) thin -> Node,
](HtmlNode):
    """Dynamic iteration over a borrowed `Span[T]` forwarding caller context (e.g. `HtmlBuilder`).
    """

    var items: Span[mut=False, Self.T, Self.items_origin]
    var ctx: Self.Ctx

    def __init__(
        out self,
        items: Span[mut=False, Self.T, Self.items_origin],
        var ctx: Self.Ctx,
    ):
        self.items = items
        self.ctx = ctx^

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        for i in range(len(self.items)):
            var node = Self.render(self.ctx.copy(), self.items[i].copy(), i)
            node.emit_node(sink)
            if sink.has_error():
                return


struct EachRangeNode[
    Ctx: Copyable & Deinitable,
    Node: HtmlNode,
    render: def(Ctx, Int) thin -> Node,
](HtmlNode, UnsafeAuditedCapture):
    """Dynamic range iteration (`0..count`) forwarding caller context."""

    var count: Int
    var ctx: Self.Ctx

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Ctx]()

    def __init__(out self, count: Int, var ctx: Self.Ctx):
        self.count = count
        self.ctx = ctx^

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        for i in range(self.count):
            var node = Self.render(self.ctx.copy(), i)
            node.emit_node(sink)
            if sink.has_error():
                return


struct CommentNode[origin: ImmOrigin](
    Copyable, HtmlNode, ImplicitlyCopyable, UnsafeAuditedCapture
):
    """HTML comment node guarded against `-->`, `--!>`, leading `>`/`->`, trailing `<!-`, and `\\0`.
    """

    var text: StringSpan[Self.origin]

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self == CommentNode[ImmStaticOrigin]
        ), "CommentNode stored in an Effect capture must have ImmStaticOrigin"

    def __init__(out self, text: StringSpan[Self.origin]):
        self.text = text

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        if not sink.is_emitting():
            return
        var mark = sink.checkpoint()
        sink.write_static["<!--"]()
        sink.write_comment_checked(self.text)
        sink.write_static["-->"]()
        if sink.has_error():
            sink.rollback(mark)


struct DoctypeNode(
    Copyable, HtmlNode, ImplicitlyCopyable, UnsafeAuditedCapture
):
    """HTML5 `<!DOCTYPE html>` declaration."""

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        pass

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        sink.write_static["<!DOCTYPE html>"]()


# ---------------------------------------------------------------------------
# 4. Security-Gated Nodes (CSP Nonce Script/Style/JSON + CSRF Hidden Input)
# ---------------------------------------------------------------------------


struct NoncedScriptNode[
    Attrs: __TupleLike & Movable & Deinitable,
    nonce_origin: ImmOrigin,
    code_origin: ImmOrigin,
](HtmlNode, UnsafeAuditedCapture):
    """Inline `<script nonce=\"...\">` automatically injecting CSP nonce and checking raw-text breakouts.
    """

    var nonce: StringSpan[Self.nonce_origin]
    var attrs: Self.Attrs
    var code: StringSpan[Self.code_origin]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Attrs]()
        comptime assert (
            Self
            == NoncedScriptNode[Self.Attrs, ImmStaticOrigin, ImmStaticOrigin]
        ), "NoncedScriptNode in Effect capture must have ImmStaticOrigin"

    def __init__(
        out self,
        nonce: StringSpan[Self.nonce_origin],
        var attrs: Self.Attrs,
        code: StringSpan[Self.code_origin],
    ):
        validate_attr_tuple[Self.Attrs]()
        self.nonce = nonce
        self.attrs = attrs^
        self.code = code

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        if not sink.is_emitting():
            return
        var mark = sink.checkpoint()
        sink.write_static["<script"]()
        emit_attrs_tuple(self.attrs, sink)
        sink.write_static[' nonce="']()
        sink.write_escaped_attr(self.nonce)
        sink.write_static['">']()
        sink.write_raw_text_checked(self.code)
        sink.write_static["</script>"]()
        if sink.has_error():
            sink.rollback(mark)


struct ScriptJsonNode[
    Attrs: __TupleLike & Movable & Deinitable,
    nonce_origin: ImmOrigin,
    json_origin: ImmOrigin,
](HtmlNode, UnsafeAuditedCapture):
    """Inline `<script type=\"application/json\" nonce=\"...\">` with script-safe JSON escaping.
    """

    var nonce: StringSpan[Self.nonce_origin]
    var attrs: Self.Attrs
    var json: StringSpan[Self.json_origin]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Attrs]()
        comptime assert (
            Self == ScriptJsonNode[Self.Attrs, ImmStaticOrigin, ImmStaticOrigin]
        ), "ScriptJsonNode in Effect capture must have ImmStaticOrigin"

    def __init__(
        out self,
        nonce: StringSpan[Self.nonce_origin],
        var attrs: Self.Attrs,
        json: StringSpan[Self.json_origin],
    ):
        validate_attr_tuple[Self.Attrs]()
        self.nonce = nonce
        self.attrs = attrs^
        self.json = json

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        if not sink.is_emitting():
            return
        var mark = sink.checkpoint()
        sink.write_static['<script type="application/json"']()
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


struct NoncedStyleNode[
    Attrs: __TupleLike & Movable & Deinitable,
    nonce_origin: ImmOrigin,
    css_origin: ImmOrigin,
](HtmlNode, UnsafeAuditedCapture):
    """Inline `<style nonce=\"...\">` automatically injecting CSP nonce and checking raw-text breakouts.
    """

    var nonce: StringSpan[Self.nonce_origin]
    var attrs: Self.Attrs
    var css: StringSpan[Self.css_origin]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Attrs]()
        comptime assert (
            Self
            == NoncedStyleNode[Self.Attrs, ImmStaticOrigin, ImmStaticOrigin]
        ), "NoncedStyleNode in Effect capture must have ImmStaticOrigin"

    def __init__(
        out self,
        nonce: StringSpan[Self.nonce_origin],
        var attrs: Self.Attrs,
        css: StringSpan[Self.css_origin],
    ):
        validate_attr_tuple[Self.Attrs]()
        self.nonce = nonce
        self.attrs = attrs^
        self.css = css

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        if not sink.is_emitting():
            return
        var mark = sink.checkpoint()
        sink.write_static["<style"]()
        emit_attrs_tuple(self.attrs, sink)
        sink.write_static[' nonce="']()
        sink.write_escaped_attr(self.nonce)
        sink.write_static['">']()
        sink.write_raw_text_checked(self.css)
        sink.write_static["</style>"]()
        if sink.has_error():
            sink.rollback(mark)


struct CsrfHiddenInputNode[
    name_origin: ImmOrigin,
    token_origin: ImmOrigin,
](Copyable, HtmlNode, ImplicitlyCopyable, UnsafeAuditedCapture):
    """Hidden `<input type=\"hidden\" name=\"...\" value=\"...\">` CSRF token field.
    """

    var field_name: StringSpan[Self.name_origin]
    var token: StringSpan[Self.token_origin]

    @staticmethod
    @inline(.always)
    def audit_capture():
        comptime assert (
            Self == CsrfHiddenInputNode[ImmStaticOrigin, ImmStaticOrigin]
        ), "CsrfHiddenInputNode in Effect capture must have ImmStaticOrigin"

    def __init__(
        out self,
        token: StringSpan[Self.token_origin],
        field_name: StringSpan[Self.name_origin],
    ):
        self.field_name = field_name
        self.token = token

    def emit_node[o: MutOrigin](self, mut sink: HtmlSink[o]):
        if not sink.is_emitting():
            return
        var mark = sink.checkpoint()
        if len(self.field_name.as_bytes()) == 0:
            sink.set_error(HtmlError.invalid_attribute_name())
            return
        sink.write_static['<input type="hidden" name="']()
        sink.write_escaped_attr(self.field_name)
        sink.write_static['" value="']()
        sink.write_escaped_attr(self.token)
        sink.write_static['">']()
        if sink.has_error():
            sink.rollback(mark)


# ---------------------------------------------------------------------------
# 5. Standard WHATWG Declarative Shadow DOM & Single-Tree Stream Outlet
# ---------------------------------------------------------------------------

comptime SHADOW_ROOT_OPEN: StaticString = "open"
comptime SHADOW_ROOT_CLOSED: StaticString = "closed"


struct ShadowRootNode[
    Mode: StaticString,
    Attrs: __TupleLike & Movable & Deinitable,
    Children: __TupleLike & Movable & Deinitable,
](HtmlNode, UnsafeAuditedCapture):
    """Standard WHATWG Declarative Shadow DOM `<template shadowrootmode="open|closed">`.
    """

    var attrs: Self.Attrs
    var children: Self.Children

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.Attrs]()
        require_owned_capture[Self.Children]()

    def __init__(out self, var attrs: Self.Attrs, var children: Self.Children):
        comptime assert (
            Self.Mode == SHADOW_ROOT_OPEN or Self.Mode == SHADOW_ROOT_CLOSED
        ), "ShadowRootNode mode must be 'open' or 'closed'"
        validate_attr_tuple[Self.Attrs]()
        validate_node_tuple[Self.Children]()
        self.attrs = attrs^
        self.children = children^

    def emit_node[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.write_static['<template shadowrootmode="']()
        sink.write_static[Self.Mode]()
        sink.write_byte(UInt8(ord('"')))
        emit_attrs_tuple(self.attrs, sink)
        if sink.has_error():
            return
        sink.write_byte(UInt8(ord(">")))
        emit_node_tuple(self.children, sink)
        if sink.has_error():
            return
        sink.write_static["</template>"]()


struct StreamOutletNode(
    Copyable, HtmlNode, ImplicitlyCopyable, UnsafeAuditedCapture
):
    """Zero-size streaming split marker inside ONE complete, statically balanced `HtmlNode` tree.

    Eliminates manual partial-HTML fragments (`"</body></html>"`): `render_split_allocations`
    and `stream_html_suspense` emit everything before this marker immediately as Chunk 1
    and emit every auto-balanced closing tag and trailing sibling after this marker as the
    final chunk once all streamed chunks settle.
    """

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        pass

    def emit_node[origin: MutOrigin](self, mut sink: HtmlSink[origin]):
        sink.mark_stream_outlet()
