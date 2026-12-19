//! Typed HTML5 nodes, compile-time void/`<textarea>` safety, Declarative Shadow DOM,
//! single-tree `stream_outlet()`, and zero-allocation streaming `<script type="application/json">`.

use crate::attrs::{AttrPair, HtmlAttr, NoAttrs, emit_attrs};
use crate::error::HtmlError;
use crate::security::{is_raw_text_tag, is_valid_html_tag, is_void_tag};
use crate::sink::{HtmlSink, TrustedHtml};
use serde::Serialize;
use std::fmt;
use std::io;

/// Core trait for zero-allocation HTML nodes emitting directly into an [`HtmlSink`].
pub trait HtmlNode {
    /// Emit this node's HTML directly into `sink`.
    fn render_into(&self, sink: &mut HtmlSink<'_>);
}

/// Container tag that can be opened before its children and closed after them.
///
/// Implemented ONLY for non-void, non-raw-text container elements (never for [`VoidElement`]
/// or [`TextAreaElement`]), guaranteeing balanced open/close tags in both [`crate::compose::HtmlWriter::open`]
/// and [`crate::stream::HtmlProgressiveStream::open_scope`].
pub trait OpenableTag {
    /// Static HTML5 tag name (e.g. `"html"`, `"body"`, `"main"`, `"ul"`).
    fn tag_name(&self) -> &'static str;

    /// Emit the opening tag `<tag attrs...>` directly into `sink`.
    fn write_open_tag(&self, sink: &mut HtmlSink<'_>);

    /// Emit the matching closing tag `</tag>` directly into `sink`.
    fn write_close_tag(&self, sink: &mut HtmlSink<'_>) {
        sink.write_static("</");
        sink.write_static(self.tag_name());
        sink.write_raw_byte(b'>');
    }
}

/// Empty HTML node emitting zero bytes.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct EmptyNode;

impl HtmlNode for EmptyNode {
    #[inline]
    fn render_into(&self, _sink: &mut HtmlSink<'_>) {}
}

/// Construct an [`EmptyNode`].
#[must_use]
#[inline]
pub const fn empty() -> EmptyNode {
    EmptyNode
}

/// Escaped borrowed text node (`& < > " '`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TextNode<'a>(pub &'a str);

impl HtmlNode for TextNode<'_> {
    #[inline]
    fn render_into(&self, sink: &mut HtmlSink<'_>) {
        sink.write_escaped_text(self.0);
    }
}

/// Construct an escaped text node.
#[must_use]
#[inline]
pub const fn text(value: &str) -> TextNode<'_> {
    TextNode(value)
}

/// Escaped `fmt::Display` node formatted directly into [`HtmlSink`] with zero intermediate `String`.
#[derive(Clone, Copy, Debug)]
pub struct DisplayTextNode<D>(pub D);

impl<D: fmt::Display> HtmlNode for DisplayTextNode<D> {
    #[inline]
    fn render_into(&self, sink: &mut HtmlSink<'_>) {
        sink.write_escaped_display(&self.0);
    }
}

/// Construct a zero-allocation `fmt::Display` text node.
#[must_use]
#[inline]
pub const fn display_text<D: fmt::Display>(value: D) -> DisplayTextNode<D> {
    DisplayTextNode(value)
}

/// Pre-attested [`TrustedHtml`] markup node emitted without re-escaping.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TrustedHtmlNode<'a>(pub TrustedHtml<'a>);

impl HtmlNode for TrustedHtmlNode<'_> {
    #[inline]
    fn render_into(&self, sink: &mut HtmlSink<'_>) {
        sink.write_trusted(self.0);
    }
}

/// Construct a [`TrustedHtmlNode`] from explicitly attested [`TrustedHtml`].
#[must_use]
#[inline]
pub const fn trusted_html(markup: TrustedHtml<'_>) -> TrustedHtmlNode<'_> {
    TrustedHtmlNode(markup)
}

/// Checked HTML comment node (`<!-- ... -->`) rejecting comment breakout sequences.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct CommentNode<'a>(pub &'a str);

impl HtmlNode for CommentNode<'_> {
    #[inline]
    fn render_into(&self, sink: &mut HtmlSink<'_>) {
        sink.write_comment_checked(self.0);
    }
}

/// Construct a checked HTML comment node.
#[must_use]
#[inline]
pub const fn comment(body: &str) -> CommentNode<'_> {
    CommentNode(body)
}

/// `<!DOCTYPE html>` document wrapper emitting the HTML5 doctype before `inner`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct DoctypeNode<C>(pub C);

impl<C: HtmlNode> HtmlNode for DoctypeNode<C> {
    #[inline]
    fn render_into(&self, sink: &mut HtmlSink<'_>) {
        sink.write_static("<!DOCTYPE html>");
        self.0.render_into(sink);
    }
}

/// Wrap `root` with `<!DOCTYPE html>`.
#[must_use]
#[inline]
pub const fn doctype<C: HtmlNode>(root: C) -> DoctypeNode<C> {
    DoctypeNode(root)
}

/// Fragment container grouping child nodes without a wrapper tag.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Fragment<C>(pub C);

impl<C: HtmlNode> HtmlNode for Fragment<C> {
    #[inline]
    fn render_into(&self, sink: &mut HtmlSink<'_>) {
        self.0.render_into(sink);
    }
}

/// Group child nodes into a tagless fragment.
#[must_use]
#[inline]
pub const fn frag<C: HtmlNode>(children: C) -> Fragment<C> {
    Fragment(children)
}

/// Standard non-void HTML5 / SVG container element `<tag attrs...>children</tag>`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Element<A, C> {
    tag: &'static str,
    attrs: A,
    children: C,
}

impl Element<NoAttrs, EmptyNode> {
    /// Crate-internal constructor for validated static container tag names.
    #[must_use]
    #[inline]
    pub(crate) const fn new_static(tag: &'static str) -> Self {
        Self {
            tag,
            attrs: NoAttrs,
            children: EmptyNode,
        }
    }
}

impl<A: HtmlAttr, C: HtmlNode> Element<A, C> {
    /// Static HTML5/SVG tag name of this element.
    #[must_use]
    #[inline]
    pub const fn tag(&self) -> &'static str {
        self.tag
    }

    /// Append one attribute or attribute tuple (merging `class`, `style`, and `data-on:*`).
    #[must_use]
    #[inline]
    pub fn attr<B: HtmlAttr>(self, extra: B) -> Element<AttrPair<A, B>, C> {
        Element {
            tag: self.tag,
            attrs: AttrPair(self.attrs, extra),
            children: self.children,
        }
    }

    /// Replace this element's attributes with `attrs`.
    #[must_use]
    #[inline]
    pub fn attrs<B: HtmlAttr>(self, attrs: B) -> Element<B, C> {
        Element {
            tag: self.tag,
            attrs,
            children: self.children,
        }
    }

    /// Append one child node to this element's existing children.
    #[must_use]
    #[inline]
    pub fn child<N: HtmlNode>(self, child: N) -> Element<A, (C, N)> {
        Element {
            tag: self.tag,
            attrs: self.attrs,
            children: (self.children, child),
        }
    }

    /// Append an escaped text slice as a child.
    #[must_use]
    #[inline]
    pub fn text(self, value: &str) -> Element<A, (C, TextNode<'_>)> {
        self.child(TextNode(value))
    }

    /// Replace this element's children with `children`.
    #[must_use]
    #[inline]
    pub fn children<N: HtmlNode>(self, children: N) -> Element<A, N> {
        Element {
            tag: self.tag,
            attrs: self.attrs,
            children,
        }
    }
}

impl<A: HtmlAttr, C: HtmlNode> HtmlNode for Element<A, C> {
    fn render_into(&self, sink: &mut HtmlSink<'_>) {
        sink.write_raw_byte(b'<');
        sink.write_static(self.tag);
        emit_attrs(&self.attrs, sink);
        sink.write_raw_byte(b'>');
        self.children.render_into(sink);
        sink.write_static("</");
        sink.write_static(self.tag);
        sink.write_raw_byte(b'>');
    }
}

impl<A: HtmlAttr> OpenableTag for Element<A, EmptyNode> {
    #[inline]
    fn tag_name(&self) -> &'static str {
        self.tag
    }

    fn write_open_tag(&self, sink: &mut HtmlSink<'_>) {
        sink.write_raw_byte(b'<');
        sink.write_static(self.tag);
        emit_attrs(&self.attrs, sink);
        sink.write_raw_byte(b'>');
    }
}

/// HTML5 void element (`<br>`, `<hr>`, `<img>`, `<input>`, `<link>`, `<meta>`, etc.).
///
/// Intentionally has **no** `.child(...)` or `.children(...)` methods and does **not**
/// implement [`OpenableTag`], making void elements with children a compile-time error.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct VoidElement<A> {
    tag: &'static str,
    attrs: A,
}

impl VoidElement<NoAttrs> {
    /// Crate-internal constructor for validated static void tag names.
    #[must_use]
    #[inline]
    pub(crate) const fn new_static(tag: &'static str) -> Self {
        Self {
            tag,
            attrs: NoAttrs,
        }
    }
}

impl<A: HtmlAttr> VoidElement<A> {
    /// Static HTML5 void tag name.
    #[must_use]
    #[inline]
    pub const fn tag(&self) -> &'static str {
        self.tag
    }

    /// Append one attribute or attribute tuple.
    #[must_use]
    #[inline]
    pub fn attr<B: HtmlAttr>(self, extra: B) -> VoidElement<AttrPair<A, B>> {
        VoidElement {
            tag: self.tag,
            attrs: AttrPair(self.attrs, extra),
        }
    }

    /// Replace this void element's attributes with `attrs`.
    #[must_use]
    #[inline]
    pub fn attrs<B: HtmlAttr>(self, attrs: B) -> VoidElement<B> {
        VoidElement {
            tag: self.tag,
            attrs,
        }
    }
}

impl<A: HtmlAttr> HtmlNode for VoidElement<A> {
    fn render_into(&self, sink: &mut HtmlSink<'_>) {
        sink.write_raw_byte(b'<');
        sink.write_static(self.tag);
        emit_attrs(&self.attrs, sink);
        sink.write_raw_byte(b'>');
    }
}

/// Controlled HTML5 `<textarea>` value (escaped text or `fmt::Display`, never arbitrary child HTML).
pub trait TextAreaValue {
    /// Emit the escaped `<textarea>` text body directly into `sink`.
    fn write_textarea_value(&self, sink: &mut HtmlSink<'_>);
}

impl TextAreaValue for () {
    #[inline]
    fn write_textarea_value(&self, _sink: &mut HtmlSink<'_>) {}
}

impl TextAreaValue for &str {
    #[inline]
    fn write_textarea_value(&self, sink: &mut HtmlSink<'_>) {
        sink.write_escaped_text(self);
    }
}

impl TextAreaValue for String {
    #[inline]
    fn write_textarea_value(&self, sink: &mut HtmlSink<'_>) {
        sink.write_escaped_text(self.as_str());
    }
}

/// `fmt::Display` adapter for controlled `<textarea>` values.
#[derive(Clone, Copy, Debug)]
pub struct DisplayTextAreaValue<D>(pub D);

impl<D: fmt::Display> TextAreaValue for DisplayTextAreaValue<D> {
    #[inline]
    fn write_textarea_value(&self, sink: &mut HtmlSink<'_>) {
        sink.write_escaped_display(&self.0);
    }
}

/// Controlled HTML5 `<textarea>` element accepting ONLY escaped text values (zero child nodes,
/// zero [`TrustedHtml`], compile-time prevention of `</textarea>` injection).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TextAreaElement<A, V> {
    attrs: A,
    value: V,
}

impl TextAreaElement<NoAttrs, ()> {
    /// Construct an empty controlled `<textarea>` element.
    #[must_use]
    #[inline]
    pub const fn new() -> Self {
        Self {
            attrs: NoAttrs,
            value: (),
        }
    }
}

impl Default for TextAreaElement<NoAttrs, ()> {
    fn default() -> Self {
        Self::new()
    }
}

impl<A: HtmlAttr, V: TextAreaValue> TextAreaElement<A, V> {
    /// Append an attribute or attribute tuple to this `<textarea>`.
    #[must_use]
    #[inline]
    pub fn attr<B: HtmlAttr>(self, extra: B) -> TextAreaElement<AttrPair<A, B>, V> {
        TextAreaElement {
            attrs: AttrPair(self.attrs, extra),
            value: self.value,
        }
    }

    /// Replace all attributes on this `<textarea>`.
    #[must_use]
    #[inline]
    pub fn attrs<B: HtmlAttr>(self, attrs: B) -> TextAreaElement<B, V> {
        TextAreaElement {
            attrs,
            value: self.value,
        }
    }

    /// Set the controlled escaped text value of this `<textarea>`.
    #[must_use]
    #[inline]
    pub fn value(self, text: &str) -> TextAreaElement<A, &str> {
        TextAreaElement {
            attrs: self.attrs,
            value: text,
        }
    }

    /// Set a `fmt::Display` controlled escaped text value (zero intermediate `String`).
    #[must_use]
    #[inline]
    pub fn value_display<D: fmt::Display>(
        self,
        value: D,
    ) -> TextAreaElement<A, DisplayTextAreaValue<D>> {
        TextAreaElement {
            attrs: self.attrs,
            value: DisplayTextAreaValue(value),
        }
    }
}

impl<A: HtmlAttr, V: TextAreaValue> HtmlNode for TextAreaElement<A, V> {
    fn render_into(&self, sink: &mut HtmlSink<'_>) {
        sink.write_static("<textarea");
        emit_attrs(&self.attrs, sink);
        sink.write_raw_byte(b'>');
        self.value.write_textarea_value(sink);
        sink.write_static("</textarea>");
    }
}

/// Custom Web Component / dynamically named container element (`<my-widget>...</my-widget>`).
///
/// Validates tag syntax via [`is_valid_html_tag`] and rejects void and raw-text tag names.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct CustomElement<'a, A, C> {
    tag: &'a str,
    attrs: A,
    children: C,
}

impl<'a> CustomElement<'a, NoAttrs, EmptyNode> {
    /// Create a validated custom element (e.g. `"my-card"`).
    #[must_use]
    #[inline]
    pub const fn new(tag: &'a str) -> Self {
        Self {
            tag,
            attrs: NoAttrs,
            children: EmptyNode,
        }
    }
}

impl<'a, A: HtmlAttr, C: HtmlNode> CustomElement<'a, A, C> {
    /// Append an attribute or attribute tuple.
    #[must_use]
    #[inline]
    pub fn attr<B: HtmlAttr>(self, extra: B) -> CustomElement<'a, AttrPair<A, B>, C> {
        CustomElement {
            tag: self.tag,
            attrs: AttrPair(self.attrs, extra),
            children: self.children,
        }
    }

    /// Replace all attributes.
    #[must_use]
    #[inline]
    pub fn attrs<B: HtmlAttr>(self, attrs: B) -> CustomElement<'a, B, C> {
        CustomElement {
            tag: self.tag,
            attrs,
            children: self.children,
        }
    }

    /// Append one child node.
    #[must_use]
    #[inline]
    pub fn child<N: HtmlNode>(self, child: N) -> CustomElement<'a, A, (C, N)> {
        CustomElement {
            tag: self.tag,
            attrs: self.attrs,
            children: (self.children, child),
        }
    }

    /// Replace all children.
    #[must_use]
    #[inline]
    pub fn children<N: HtmlNode>(self, children: N) -> CustomElement<'a, A, N> {
        CustomElement {
            tag: self.tag,
            attrs: self.attrs,
            children,
        }
    }
}

impl<A: HtmlAttr, C: HtmlNode> HtmlNode for CustomElement<'_, A, C> {
    fn render_into(&self, sink: &mut HtmlSink<'_>) {
        if !is_valid_html_tag(self.tag) || is_void_tag(self.tag) || is_raw_text_tag(self.tag) {
            sink.record_error(HtmlError::InvalidTagName);
            return;
        }
        sink.write_raw_byte(b'<');
        sink.write_validated_tag_name(self.tag);
        emit_attrs(&self.attrs, sink);
        sink.write_raw_byte(b'>');
        self.children.render_into(sink);
        sink.write_static("</");
        sink.write_validated_tag_name(self.tag);
        sink.write_raw_byte(b'>');
    }
}

/// Declarative Shadow DOM encapsulation mode (`shadowrootmode="open" | "closed"`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ShadowRootMode {
    /// Open shadow root (`shadowrootmode="open"`).
    Open,
    /// Closed shadow root (`shadowrootmode="closed"`).
    Closed,
}

impl ShadowRootMode {
    /// Wire attribute value for `shadowrootmode`.
    #[must_use]
    #[inline]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Open => "open",
            Self::Closed => "closed",
        }
    }
}

/// HTML5 Declarative Shadow DOM `<template shadowrootmode="...">...</template>` node.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ShadowRootNode<C> {
    mode: ShadowRootMode,
    delegates_focus: bool,
    clonable: bool,
    serializable: bool,
    children: C,
}

impl<C: HtmlNode> ShadowRootNode<C> {
    /// Construct a Declarative Shadow DOM `<template shadowrootmode="...">` node.
    #[must_use]
    #[inline]
    pub const fn new(mode: ShadowRootMode, children: C) -> Self {
        Self {
            mode,
            delegates_focus: false,
            clonable: false,
            serializable: false,
            children,
        }
    }

    /// Enable `shadowrootdelegatesfocus`.
    #[must_use]
    #[inline]
    pub const fn delegates_focus(mut self, enabled: bool) -> Self {
        self.delegates_focus = enabled;
        self
    }

    /// Enable `shadowrootclonable`.
    #[must_use]
    #[inline]
    pub const fn clonable(mut self, enabled: bool) -> Self {
        self.clonable = enabled;
        self
    }

    /// Enable `shadowrootserializable`.
    #[must_use]
    #[inline]
    pub const fn serializable(mut self, enabled: bool) -> Self {
        self.serializable = enabled;
        self
    }
}

impl<C: HtmlNode> HtmlNode for ShadowRootNode<C> {
    fn render_into(&self, sink: &mut HtmlSink<'_>) {
        sink.write_static("<template shadowrootmode=\"");
        sink.write_static(self.mode.as_str());
        sink.write_raw_byte(b'"');
        if self.delegates_focus {
            sink.write_static(" shadowrootdelegatesfocus");
        }
        if self.clonable {
            sink.write_static(" shadowrootclonable");
        }
        if self.serializable {
            sink.write_static(" shadowrootserializable");
        }
        sink.write_raw_byte(b'>');
        self.children.render_into(sink);
        sink.write_static("</template>");
    }
}

/// Marker node defining the exact single split point for balanced single-tree streaming
/// and out-of-order HTML5 DSD Suspense.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct StreamOutletNode;

impl HtmlNode for StreamOutletNode {
    #[inline]
    fn render_into(&self, sink: &mut HtmlSink<'_>) {
        sink.mark_stream_outlet();
    }
}

/// Place the single balanced split outlet inside a single-tree streaming or Suspense document.
#[must_use]
#[inline]
pub const fn stream_outlet() -> StreamOutletNode {
    StreamOutletNode
}

/// Zero-allocation `std::io::Write` adapter streaming `serde_json` bytes directly into
/// [`HtmlSink::write_escaped_script_json_bytes`], safely handling split 3-byte UTF-8 U+2028/U+2029 sequences.
pub struct ScriptJsonWriter<'writer, 'sink> {
    sink: &'writer mut HtmlSink<'sink>,
    pending: [u8; 2],
    pending_len: usize,
}

impl<'writer, 'sink> ScriptJsonWriter<'writer, 'sink> {
    /// Wrap `sink` as a streaming HTML-safe `<script type="application/json">` writer.
    #[must_use]
    pub const fn new(sink: &'writer mut HtmlSink<'sink>) -> Self {
        Self {
            sink,
            pending: [0; 2],
            pending_len: 0,
        }
    }

    /// Flush any trailing buffered lead bytes after JSON serialization completes.
    pub fn finish(&mut self) {
        if self.pending_len > 0 {
            let len = self.pending_len;
            self.pending_len = 0;
            if let Some(bytes) = self.pending.get(..len) {
                self.sink.write_escaped_script_json_bytes(bytes);
            }
        }
    }
}

impl io::Write for ScriptJsonWriter<'_, '_> {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        if self.sink.has_error() {
            return Err(io::Error::other("html sink already failed"));
        }
        if buf.is_empty() {
            return Ok(0);
        }
        let mut slice = buf;
        // Resolve any buffered UTF-8 prefix (`0xE2` or `[0xE2, 0x80]`) split across write calls.
        if self.pending_len > 0 {
            let mut combined = [0u8; 3];
            let mut combined_len = 0usize;
            for b in self.pending.iter().take(self.pending_len) {
                if let Some(slot) = combined.get_mut(combined_len) {
                    *slot = *b;
                    combined_len += 1;
                }
            }
            self.pending_len = 0;
            while combined_len < 3 {
                let Some((&first, rest)) = slice.split_first() else {
                    break;
                };
                if let Some(slot) = combined.get_mut(combined_len) {
                    *slot = first;
                    combined_len += 1;
                }
                slice = rest;
            }
            if combined_len == 3 {
                self.sink.write_escaped_script_json_bytes(&combined);
            } else {
                // Still fewer than 3 bytes total; re-buffer if potential 0xE2/0xE2 0x80 lead.
                let hold = (combined_len == 1 && combined.first() == Some(&0xE2))
                    || (combined_len == 2
                        && combined.first() == Some(&0xE2)
                        && combined.get(1) == Some(&0x80));
                if hold {
                    if let (Some(dst), Some(src)) =
                        (self.pending.get_mut(..combined_len), combined.get(..combined_len))
                    {
                        dst.copy_from_slice(src);
                        self.pending_len = combined_len;
                    }
                } else if let Some(ready) = combined.get(..combined_len) {
                    self.sink.write_escaped_script_json_bytes(ready);
                }
            }
            if self.sink.has_error() {
                return Err(io::Error::other("html sink write failed"));
            }
        }
        // Hold back trailing `0xE2` or `[0xE2, 0x80]` at end of `slice` in case U+2028/U+2029 is split.
        let hold_len = if slice.ends_with(&[0xE2, 0x80]) {
            2
        } else {
            usize::from(slice.ends_with(&[0xE2]))
        };
        let split_at = slice.len().saturating_sub(hold_len);
        if let Some(ready) = slice.get(..split_at)
            && !ready.is_empty()
        {
            self.sink.write_escaped_script_json_bytes(ready);
        }
        if hold_len > 0
            && let (Some(dst), Some(tail)) = (self.pending.get_mut(..hold_len), slice.get(split_at..))
        {
            dst.copy_from_slice(tail);
            self.pending_len = hold_len;
        }
        if self.sink.has_error() {
            Err(io::Error::other("html sink write failed"))
        } else {
            Ok(buf.len())
        }
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

/// Safe streaming `<script type="application/json">` node.
///
/// Serializes any `serde::Serialize` value directly into [`HtmlSink`] with zero intermediate
/// `String` and full `<`, `>`, `&`, `U+2028`, `U+2029` HTML-context escaping.
#[derive(Clone, Copy, Debug)]
pub struct ScriptJsonNode<'a, T> {
    id: Option<&'a str>,
    nonce: Option<&'a str>,
    value: &'a T,
}

impl<'a, T: Serialize> ScriptJsonNode<'a, T> {
    /// Construct a `<script type="application/json">` node with optional `id` and CSP `nonce`.
    #[must_use]
    #[inline]
    pub const fn new(id: Option<&'a str>, nonce: Option<&'a str>, value: &'a T) -> Self {
        Self { id, nonce, value }
    }
}

impl<T: Serialize> HtmlNode for ScriptJsonNode<'_, T> {
    fn render_into(&self, sink: &mut HtmlSink<'_>) {
        sink.write_static("<script type=\"application/json\"");
        if let Some(id) = self.id {
            sink.write_static(" id=\"");
            sink.write_escaped_attr(id);
            sink.write_raw_byte(b'"');
        }
        if let Some(nonce) = self.nonce {
            sink.write_static(" nonce=\"");
            sink.write_escaped_attr(nonce);
            sink.write_raw_byte(b'"');
        }
        sink.write_raw_byte(b'>');
        let mut writer = ScriptJsonWriter::new(sink);
        let res = serde_json::to_writer(&mut writer, self.value);
        writer.finish();
        if res.is_err() && !sink.has_error() {
            sink.record_error(HtmlError::ScriptJson {
                message: "serde_json serialization failed",
            });
            return;
        }
        sink.write_static("</script>");
    }
}

/// Script-safe `<script type="application/ld+json">` node streaming pre-serialized JSON-LD
/// through [`ScriptJsonWriter`] so `<`, `>`, `&`, U+2028, and U+2029 cannot break out of `<script>`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ScriptLdJsonNode<'a> {
    json: &'a str,
}

impl<'a> ScriptLdJsonNode<'a> {
    /// Construct a `<script type="application/ld+json">` node from a pre-serialized JSON-LD string.
    #[must_use]
    #[inline]
    pub const fn new(json: &'a str) -> Self {
        Self { json }
    }
}

impl HtmlNode for ScriptLdJsonNode<'_> {
    fn render_into(&self, sink: &mut HtmlSink<'_>) {
        sink.write_static("<script type=\"application/ld+json\">");
        let mut writer = ScriptJsonWriter::new(sink);
        let res = io::Write::write_all(&mut writer, self.json.as_bytes());
        writer.finish();
        if res.is_err() && !sink.has_error() {
            sink.record_error(HtmlError::ScriptJson {
                message: "json-ld script write failed",
            });
            return;
        }
        sink.write_static("</script>");
    }
}

/// CSP-nonced inline `<script nonce="...">...</script>` checked against `</script` breakout.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct NoncedScriptNode<'a> {
    nonce: &'a str,
    code: &'a str,
    is_module: bool,
}

impl<'a> NoncedScriptNode<'a> {
    /// Construct a CSP-nonced inline `<script>` node.
    #[must_use]
    #[inline]
    pub const fn new(nonce: &'a str, code: &'a str) -> Self {
        Self {
            nonce,
            code,
            is_module: false,
        }
    }

    /// Mark this script as `type="module"`.
    #[must_use]
    #[inline]
    pub const fn module(mut self, enabled: bool) -> Self {
        self.is_module = enabled;
        self
    }
}

impl HtmlNode for NoncedScriptNode<'_> {
    fn render_into(&self, sink: &mut HtmlSink<'_>) {
        sink.write_static("<script");
        if self.is_module {
            sink.write_static(" type=\"module\"");
        }
        sink.write_static(" nonce=\"");
        sink.write_escaped_attr(self.nonce);
        sink.write_static("\">");
        sink.write_raw_text_checked("script", self.code);
        sink.write_static("</script>");
    }
}

/// CSP-nonced external `<script src="..." nonce="..."></script>` with URL sanitization.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct NoncedScriptSrcNode<'a> {
    nonce: &'a str,
    src: &'a str,
    is_module: bool,
    defer: bool,
}

impl<'a> NoncedScriptSrcNode<'a> {
    /// Construct a CSP-nonced external `<script src="...">` node.
    #[must_use]
    #[inline]
    pub const fn new(nonce: &'a str, src: &'a str, is_module: bool, defer: bool) -> Self {
        Self {
            nonce,
            src,
            is_module,
            defer,
        }
    }
}

impl HtmlNode for NoncedScriptSrcNode<'_> {
    fn render_into(&self, sink: &mut HtmlSink<'_>) {
        sink.write_static("<script");
        if self.is_module {
            sink.write_static(" type=\"module\"");
        }
        sink.write_static(" src=\"");
        sink.write_sanitized_url(self.src);
        sink.write_static("\" nonce=\"");
        sink.write_escaped_attr(self.nonce);
        sink.write_raw_byte(b'"');
        if self.defer {
            sink.write_static(" defer");
        }
        sink.write_static("></script>");
    }
}

/// CSP-nonced inline `<style nonce="...">...</style>` checked against `</style` breakout.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct NoncedStyleNode<'a> {
    nonce: &'a str,
    css: &'a str,
}

impl<'a> NoncedStyleNode<'a> {
    /// Construct a CSP-nonced inline `<style>` node.
    #[must_use]
    #[inline]
    pub const fn new(nonce: &'a str, css: &'a str) -> Self {
        Self { nonce, css }
    }
}

impl HtmlNode for NoncedStyleNode<'_> {
    fn render_into(&self, sink: &mut HtmlSink<'_>) {
        sink.write_static("<style nonce=\"");
        sink.write_escaped_attr(self.nonce);
        sink.write_static("\">");
        sink.write_raw_text_checked("style", self.css);
        sink.write_static("</style>");
    }
}

/// `<meta name="csp-nonce" content="...">` node.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct CspNonceMetaNode<'a>(pub &'a str);

impl HtmlNode for CspNonceMetaNode<'_> {
    fn render_into(&self, sink: &mut HtmlSink<'_>) {
        sink.write_static("<meta name=\"csp-nonce\" content=\"");
        sink.write_escaped_attr(self.0);
        sink.write_static("\">");
    }
}

/// `<input type="hidden" name="..." value="...">` CSRF hidden input node.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct CsrfHiddenInputNode<'a> {
    field_name: &'a str,
    token: &'a str,
}

impl<'a> CsrfHiddenInputNode<'a> {
    /// Construct a CSRF hidden input node.
    #[must_use]
    #[inline]
    pub const fn new(field_name: &'a str, token: &'a str) -> Self {
        Self { field_name, token }
    }
}

impl HtmlNode for CsrfHiddenInputNode<'_> {
    fn render_into(&self, sink: &mut HtmlSink<'_>) {
        sink.write_static("<input type=\"hidden\" name=\"");
        sink.write_escaped_attr(self.field_name);
        sink.write_static("\" value=\"");
        sink.write_escaped_attr(self.token);
        sink.write_static("\">");
    }
}

// ---------------------------------------------------------------------------
// Control-flow combinator nodes (zero allocation, repeatable across Measure + Write)
// ---------------------------------------------------------------------------

/// Conditional node rendered only when `cond` is `true`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct WhenNode<N> {
    cond: bool,
    node: N,
}

impl<N: HtmlNode> HtmlNode for WhenNode<N> {
    #[inline]
    fn render_into(&self, sink: &mut HtmlSink<'_>) {
        if self.cond {
            self.node.render_into(sink);
        }
    }
}

/// Render `node` only when `cond` is `true`.
#[must_use]
#[inline]
pub const fn when<N: HtmlNode>(cond: bool, node: N) -> WhenNode<N> {
    WhenNode { cond, node }
}

/// Branching node rendering `when_true` or `when_false` without boxing.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct EitherNode<L, R> {
    cond: bool,
    when_true: L,
    when_false: R,
}

impl<L: HtmlNode, R: HtmlNode> HtmlNode for EitherNode<L, R> {
    #[inline]
    fn render_into(&self, sink: &mut HtmlSink<'_>) {
        if self.cond {
            self.when_true.render_into(sink);
        } else {
            self.when_false.render_into(sink);
        }
    }
}

/// Render `when_true` if `cond`, otherwise `when_false`.
#[must_use]
#[inline]
pub const fn either<L: HtmlNode, R: HtmlNode>(
    cond: bool,
    when_true: L,
    when_false: R,
) -> EitherNode<L, R> {
    EitherNode {
        cond,
        when_true,
        when_false,
    }
}

/// Optional-value rendering node borrowing `Option<T>` cleanly across Measure + Write passes.
#[derive(Clone, Copy, Debug)]
pub struct WhenSomeNode<T, F> {
    value: Option<T>,
    render: F,
}

impl<T, N: HtmlNode, F: Fn(&T) -> N> HtmlNode for WhenSomeNode<T, F> {
    #[inline]
    fn render_into(&self, sink: &mut HtmlSink<'_>) {
        if let Some(ref value) = self.value {
            (self.render)(value).render_into(sink);
        }
    }
}

/// Render `render(&v)` when `value` is `Some(v)`.
#[must_use]
#[inline]
pub const fn when_some<T, N: HtmlNode, F: Fn(&T) -> N>(
    value: Option<T>,
    render: F,
) -> WhenSomeNode<T, F> {
    WhenSomeNode { value, render }
}

/// Repeatable slice iteration node (zero heap allocation, zero cloning across Measure + Write).
#[derive(Clone, Copy, Debug)]
pub struct ForEachSlice<'a, T, F> {
    items: &'a [T],
    render: F,
}

impl<'a, T, N: HtmlNode, F: Fn(&'a T) -> N> HtmlNode for ForEachSlice<'a, T, F> {
    fn render_into(&self, sink: &mut HtmlSink<'_>) {
        for item in self.items {
            if sink.has_error() {
                return;
            }
            (self.render)(item).render_into(sink);
        }
    }
}

/// Render every item in `items` via `render(item)`.
#[must_use]
#[inline]
pub const fn for_each<'a, T, N: HtmlNode, F: Fn(&'a T) -> N>(
    items: &'a [T],
    render: F,
) -> ForEachSlice<'a, T, F> {
    ForEachSlice { items, render }
}

/// Repeatable iterator-factory node (for non-slice sequences across Measure + Write passes).
#[derive(Clone, Copy, Debug)]
pub struct ForEachIter<Make, F> {
    make_iter: Make,
    render: F,
}

impl<Make, Iter, N, F> HtmlNode for ForEachIter<Make, F>
where
    Iter: IntoIterator,
    Make: Fn() -> Iter,
    N: HtmlNode,
    F: Fn(Iter::Item) -> N,
{
    fn render_into(&self, sink: &mut HtmlSink<'_>) {
        for item in (self.make_iter)() {
            if sink.has_error() {
                return;
            }
            (self.render)(item).render_into(sink);
        }
    }
}

/// Render every item produced by `make_iter()` via `render(item)`.
#[must_use]
#[inline]
pub const fn for_each_iter<Make, Iter, N, F>(make_iter: Make, render: F) -> ForEachIter<Make, F>
where
    Iter: IntoIterator,
    Make: Fn() -> Iter,
    N: HtmlNode,
    F: Fn(Iter::Item) -> N,
{
    ForEachIter { make_iter, render }
}

/// Indexed repetition node `0..count`.
#[derive(Clone, Copy, Debug)]
pub struct RepeatNode<F> {
    count: usize,
    render: F,
}

impl<N: HtmlNode, F: Fn(usize) -> N> HtmlNode for RepeatNode<F> {
    fn render_into(&self, sink: &mut HtmlSink<'_>) {
        for idx in 0..self.count {
            if sink.has_error() {
                return;
            }
            (self.render)(idx).render_into(sink);
        }
    }
}

/// Render `count` items indexed `0..count`.
#[must_use]
#[inline]
pub const fn repeat<N: HtmlNode, F: Fn(usize) -> N>(count: usize, render: F) -> RepeatNode<F> {
    RepeatNode { count, render }
}

// ---------------------------------------------------------------------------
// Blanket HtmlNode implementations (zero heap)
// ---------------------------------------------------------------------------

impl HtmlNode for () {
    #[inline]
    fn render_into(&self, _sink: &mut HtmlSink<'_>) {}
}

impl HtmlNode for str {
    #[inline]
    fn render_into(&self, sink: &mut HtmlSink<'_>) {
        sink.write_escaped_text(self);
    }
}

impl HtmlNode for String {
    #[inline]
    fn render_into(&self, sink: &mut HtmlSink<'_>) {
        sink.write_escaped_text(self.as_str());
    }
}

impl HtmlNode for std::borrow::Cow<'_, str> {
    #[inline]
    fn render_into(&self, sink: &mut HtmlSink<'_>) {
        sink.write_escaped_text(self.as_ref());
    }
}

impl HtmlNode for TrustedHtml<'_> {
    #[inline]
    fn render_into(&self, sink: &mut HtmlSink<'_>) {
        sink.write_trusted(*self);
    }
}

/// Childless external `<script ...></script>` element (no inline body permitted at compile time).
///
/// Emits `<script ...></script>` with full URL validation on `src` and attribute escaping;
/// inline JavaScript bodies remain exclusively gated behind [`crate::builder::HtmlBuilder::inline_script`]
/// and [`ScriptJsonNode`].
#[derive(Clone, Copy, Debug)]
pub struct ExternalScriptElement<A> {
    attrs: A,
}

impl ExternalScriptElement<NoAttrs> {
    /// Construct an empty external `<script></script>` element ready for `.attrs(...)`.
    #[must_use]
    #[inline]
    pub const fn new() -> Self {
        Self { attrs: NoAttrs }
    }
}

impl Default for ExternalScriptElement<NoAttrs> {
    #[inline]
    fn default() -> Self {
        Self::new()
    }
}

impl<A: HtmlAttr> ExternalScriptElement<A> {
    /// Append an attribute group onto this external `<script>` element.
    #[must_use]
    #[inline]
    pub fn attrs<B: HtmlAttr>(self, more: B) -> ExternalScriptElement<AttrPair<A, B>> {
        ExternalScriptElement {
            attrs: AttrPair(self.attrs, more),
        }
    }
}

impl<A: HtmlAttr> HtmlNode for ExternalScriptElement<A> {
    fn render_into(&self, sink: &mut HtmlSink<'_>) {
        sink.write_static("<script");
        emit_attrs(&self.attrs, sink);
        sink.write_static("></script>");
    }
}

macro_rules! impl_display_html_nodes {
    ($($ty:ty),* $(,)?) => {
        $(
            impl HtmlNode for $ty {
                #[inline]
                fn render_into(&self, sink: &mut HtmlSink<'_>) {
                    sink.write_escaped_display(self);
                }
            }
        )*
    };
}

impl_display_html_nodes!(bool, char, u8, u16, u32, u64, u128, usize, i8, i16, i32, i64, i128, isize);

impl<N: HtmlNode + ?Sized> HtmlNode for &N {
    #[inline]
    fn render_into(&self, sink: &mut HtmlSink<'_>) {
        (**self).render_into(sink);
    }
}

impl<N: HtmlNode + ?Sized> HtmlNode for std::sync::Arc<N> {
    #[inline]
    fn render_into(&self, sink: &mut HtmlSink<'_>) {
        (**self).render_into(sink);
    }
}

impl<N: HtmlNode + ?Sized> HtmlNode for Box<N> {
    #[inline]
    fn render_into(&self, sink: &mut HtmlSink<'_>) {
        (**self).render_into(sink);
    }
}

impl<N: HtmlNode> HtmlNode for Option<N> {
    #[inline]
    fn render_into(&self, sink: &mut HtmlSink<'_>) {
        if let Some(node) = self {
            node.render_into(sink);
        }
    }
}

/// Generate zero-overhead `HtmlNode` tuple implementations for tuples of arity 1..=12.
macro_rules! impl_html_node_tuples {
    ($($($name:ident : $idx:tt),+);+ $(;)?) => {
        $(
            impl<$($name: HtmlNode),+> HtmlNode for ($($name,)+) {
                #[inline]
                fn render_into(&self, sink: &mut HtmlSink<'_>) {
                    $(self.$idx.render_into(sink);)+
                }
            }
        )+
    };
}

impl_html_node_tuples! {
    N0: 0;
    N0: 0, N1: 1;
    N0: 0, N1: 1, N2: 2;
    N0: 0, N1: 1, N2: 2, N3: 3;
    N0: 0, N1: 1, N2: 2, N3: 3, N4: 4;
    N0: 0, N1: 1, N2: 2, N3: 3, N4: 4, N5: 5;
    N0: 0, N1: 1, N2: 2, N3: 3, N4: 4, N5: 5, N6: 6;
    N0: 0, N1: 1, N2: 2, N3: 3, N4: 4, N5: 5, N6: 6, N7: 7;
    N0: 0, N1: 1, N2: 2, N3: 3, N4: 4, N5: 5, N6: 6, N7: 7, N8: 8;
    N0: 0, N1: 1, N2: 2, N3: 3, N4: 4, N5: 5, N6: 6, N7: 7, N8: 8, N9: 9;
    N0: 0, N1: 1, N2: 2, N3: 3, N4: 4, N5: 5, N6: 6, N7: 7, N8: 8, N9: 9, N10: 10;
    N0: 0, N1: 1, N2: 2, N3: 3, N4: 4, N5: 5, N6: 6, N7: 7, N8: 8, N9: 9, N10: 10, N11: 11;
}
