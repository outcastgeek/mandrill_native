//! Zero-heap, non-generic layout composition (`HtmlRef`, `NodeWrapper`, `HtmlWrapper`,
//! `HtmlPipe`, Clojure-style threading) and RAII `HtmlWriter::open` backed by `effect_drop_guard!`.
//!
//! Layouts accept `HtmlRef<'_>` (a 2-word stack-erased reference, zero heap allocation)
//! so every layout compiles **once** rather than re-monomorphizing per page type.

use crate::elements::{EmptyNode, HtmlNode, OpenableTag};
use crate::sink::{HtmlSink, TrustedHtml};
use effect::effect_drop_guard;
use std::fmt;
use std::marker::PhantomData;

/// Object-safe internal bridge allowing any [`HtmlNode`] to coerce to a 2-word [`HtmlRef`].
#[doc(hidden)]
pub trait DynHtmlNode {
    /// Render this concrete node into `sink` through a single vtable call.
    fn render_dyn(&self, sink: &mut HtmlSink<'_>);
}

impl<N: HtmlNode> DynHtmlNode for N {
    #[inline]
    fn render_dyn(&self, sink: &mut HtmlSink<'_>) {
        self.render_into(sink);
    }
}

const EMPTY_HTML_NODE: &dyn DynHtmlNode = &EmptyNode;

/// Zero-heap, borrow-checked, type-erased HTML node reference (2 machine words on stack).
///
/// Passing `HtmlRef<'_>` into components and layouts guarantees that every component compiles once
/// regardless of how many distinct child trees render inside it.
#[derive(Clone, Copy)]
pub struct HtmlRef<'a> {
    node: &'a dyn DynHtmlNode,
}

impl<'a> HtmlRef<'a> {
    /// Empty node reference backed by a zero-sized static unit.
    #[must_use]
    #[inline]
    pub const fn empty() -> Self {
        Self {
            node: EMPTY_HTML_NODE,
        }
    }

    /// Erase any borrowed [`HtmlNode`] into a 2-word stack reference with zero allocation.
    #[must_use]
    #[inline]
    pub fn from_node<N: HtmlNode>(node: &'a N) -> Self {
        Self { node }
    }

    /// Alias for [`Self::from_node`].
    #[must_use]
    #[inline]
    pub fn of<N: HtmlNode>(node: &'a N) -> Self {
        Self::from_node(node)
    }
}

impl Default for HtmlRef<'_> {
    #[inline]
    fn default() -> Self {
        Self::empty()
    }
}

impl HtmlNode for HtmlRef<'_> {
    #[inline]
    fn render_into(&self, sink: &mut HtmlSink<'_>) {
        self.node.render_dyn(sink);
    }
}

/// Non-generic stateful layout wrapper — compiled ONCE regardless of how many pages use it.
pub trait NodeWrapper {
    /// Wrap `inner` inside this layout directly into `sink`.
    fn wrap(&self, inner: HtmlRef<'_>, sink: &mut HtmlSink<'_>);
}

impl<W: NodeWrapper + ?Sized> NodeWrapper for &W {
    #[inline]
    fn wrap(&self, inner: HtmlRef<'_>, sink: &mut HtmlSink<'_>) {
        (**self).wrap(inner, sink);
    }
}

/// Non-generic stateless/context-passing layout wrapper compatible with [`HtmlPipe`] and `html_thread!`.
pub trait HtmlWrapper {
    /// Immutable context borrowed while wrapping `inner`.
    type Ctx;

    /// Wrap `inner` using `ctx` directly into `sink`.
    fn wrap(inner: HtmlRef<'_>, ctx: &Self::Ctx, sink: &mut HtmlSink<'_>);
}

/// Adapter turning a stateless [`HtmlWrapper`] + borrowed context into a [`NodeWrapper`].
#[derive(Clone, Copy, Debug)]
pub struct CtxWrapper<'a, W: HtmlWrapper> {
    ctx: &'a W::Ctx,
    _marker: PhantomData<fn() -> W>,
}

impl<'a, W: HtmlWrapper> CtxWrapper<'a, W> {
    /// Bind a stateless [`HtmlWrapper`] to its borrowed context.
    #[must_use]
    #[inline]
    pub const fn new(ctx: &'a W::Ctx) -> Self {
        Self {
            ctx,
            _marker: PhantomData,
        }
    }
}

impl<W: HtmlWrapper> NodeWrapper for CtxWrapper<'_, W> {
    #[inline]
    fn wrap(&self, inner: HtmlRef<'_>, sink: &mut HtmlSink<'_>) {
        W::wrap(inner, self.ctx, sink);
    }
}

/// Wrap `inner` inside a [`NodeWrapper`] without heap allocation or layout re-monomorphization.
#[derive(Clone, Copy, Debug)]
pub struct WrappedNode<W, N> {
    wrapper: W,
    inner: N,
}

impl<W: NodeWrapper, N: HtmlNode> HtmlNode for WrappedNode<W, N> {
    #[inline]
    fn render_into(&self, sink: &mut HtmlSink<'_>) {
        self.wrapper.wrap(HtmlRef::from_node(&self.inner), sink);
    }
}

/// Wrap `inner` inside `wrapper` (zero heap, non-generic layout call).
#[must_use]
#[inline]
pub const fn wrap<W: NodeWrapper, N: HtmlNode>(wrapper: W, inner: N) -> WrappedNode<W, N> {
    WrappedNode { wrapper, inner }
}

/// Wrap `inner` inside a stateless [`HtmlWrapper`] with context `ctx`.
#[must_use]
#[inline]
pub const fn wrap_ctx<W: HtmlWrapper, N: HtmlNode>(
    ctx: &W::Ctx,
    inner: N,
) -> WrappedNode<CtxWrapper<'_, W>, N> {
    WrappedNode {
        wrapper: CtxWrapper::new(ctx),
        inner,
    }
}

/// Composed wrapper applying `outer` around `inner` (outermost first, matching Clojure `->`).
#[derive(Clone, Copy, Debug)]
pub struct ChainedWrapper<Outer, Inner> {
    outer: Outer,
    inner: Inner,
}

impl<Outer: NodeWrapper, Inner: NodeWrapper> NodeWrapper for ChainedWrapper<Outer, Inner> {
    #[inline]
    fn wrap(&self, content: HtmlRef<'_>, sink: &mut HtmlSink<'_>) {
        let mid = WrappedNode {
            wrapper: &self.inner,
            inner: content,
        };
        self.outer.wrap(HtmlRef::from_node(&mid), sink);
    }
}

/// Chain two wrappers so `outer` wraps `inner` (`outer(inner(page))`).
#[must_use]
#[inline]
pub const fn chain<Outer: NodeWrapper, Inner: NodeWrapper>(
    outer: Outer,
    inner: Inner,
) -> ChainedWrapper<Outer, Inner> {
    ChainedWrapper { outer, inner }
}

/// Reusable layout pipeline composing wrappers in outer-to-inner order (Clojure `->` style).
#[derive(Clone, Copy, Debug)]
pub struct HtmlPipe<W> {
    wrapper: W,
}

impl<W: NodeWrapper> HtmlPipe<W> {
    /// Start a layout pipeline with an outermost wrapper.
    #[must_use]
    #[inline]
    pub const fn new(wrapper: W) -> Self {
        Self { wrapper }
    }

    /// Nest an inner wrapper inside the current pipeline (`self(next(page))`).
    #[must_use]
    #[inline]
    pub fn then<Next: NodeWrapper>(self, next: Next) -> HtmlPipe<ChainedWrapper<W, Next>> {
        HtmlPipe {
            wrapper: ChainedWrapper {
                outer: self.wrapper,
                inner: next,
            },
        }
    }

    /// Apply this entire layout pipeline around `page`.
    #[must_use]
    #[inline]
    pub fn apply<N: HtmlNode>(self, page: N) -> WrappedNode<W, N> {
        WrappedNode {
            wrapper: self.wrapper,
            inner: page,
        }
    }
}

impl<W: NodeWrapper> NodeWrapper for HtmlPipe<W> {
    #[inline]
    fn wrap(&self, inner: HtmlRef<'_>, sink: &mut HtmlSink<'_>) {
        self.wrapper.wrap(inner, sink);
    }
}

/// Start an [`HtmlPipe`] with outermost wrapper `outer`.
#[must_use]
#[inline]
pub const fn pipe<W: NodeWrapper>(outer: W) -> HtmlPipe<W> {
    HtmlPipe::new(outer)
}

/// Closure-backed [`NodeWrapper`] for lightweight inline layouts.
#[derive(Clone, Copy, Debug)]
pub struct FnWrapper<F>(pub F);

impl<F: Fn(HtmlRef<'_>, &mut HtmlSink<'_>)> NodeWrapper for FnWrapper<F> {
    #[inline]
    fn wrap(&self, inner: HtmlRef<'_>, sink: &mut HtmlSink<'_>) {
        (self.0)(inner, sink);
    }
}

/// Construct a closure-backed [`NodeWrapper`].
#[must_use]
#[inline]
pub const fn fn_wrapper<F: Fn(HtmlRef<'_>, &mut HtmlSink<'_>)>(f: F) -> FnWrapper<F> {
    FnWrapper(f)
}

/// RAII imperative HTML writer for loops, streaming chunks, and deeply nested structures
/// with compiler-enforced balanced open/close tags via `effect_drop_guard!`.
pub struct HtmlWriter<'a, 'b> {
    sink: &'a mut HtmlSink<'b>,
}

impl<'a, 'b> HtmlWriter<'a, 'b> {
    /// Wrap an [`HtmlSink`] in an RAII [`HtmlWriter`].
    #[must_use]
    #[inline]
    pub const fn new(sink: &'a mut HtmlSink<'b>) -> Self {
        Self { sink }
    }

    /// Open `tag` (`<tag attrs...>`), execute `body`, and guarantee emission of `</tag>` via `effect_drop_guard!`.
    ///
    /// Accepts ONLY [`OpenableTag`] containers (never void elements or `<textarea>`).
    pub fn open<T: OpenableTag>(&mut self, tag: T, body: impl FnOnce(&mut HtmlWriter<'_, 'b>)) {
        tag.write_open_tag(self.sink);
        let mut guard = effect_drop_guard! {
            value: (&mut *self.sink, tag),
            cleanup: |(sink, tag): (&mut HtmlSink<'b>, T)| {
                tag.write_close_tag(sink);
            },
        };
        {
            let mut inner = HtmlWriter { sink: guard.0 };
            body(&mut inner);
        }
        drop(guard);
    }

    /// Emit any [`HtmlNode`] directly into the underlying sink.
    #[inline]
    pub fn emit(&mut self, node: &impl HtmlNode) {
        node.render_into(self.sink);
    }

    /// Emit escaped text directly into the underlying sink.
    #[inline]
    pub fn text(&mut self, value: &str) {
        self.sink.write_escaped_text(value);
    }

    /// Emit a `fmt::Display` value directly through HTML escaping (zero intermediate `String`).
    #[inline]
    pub fn display(&mut self, value: &impl fmt::Display) {
        self.sink.write_escaped_display(value);
    }

    /// Emit pre-attested [`TrustedHtml`] markup directly into the underlying sink.
    #[inline]
    pub fn trusted(&mut self, markup: TrustedHtml<'_>) {
        self.sink.write_trusted(markup);
    }

    /// Emit a checked HTML comment directly into the underlying sink.
    #[inline]
    pub fn comment(&mut self, body: &str) {
        self.sink.write_comment_checked(body);
    }

    /// Mark the single balanced `stream_outlet()` point at the current cursor position.
    #[inline]
    pub const fn stream_outlet(&mut self) {
        self.sink.mark_stream_outlet();
    }

    /// Inspect whether a sticky error has already occurred on the underlying sink.
    #[must_use]
    #[inline]
    pub const fn has_error(&self) -> bool {
        self.sink.has_error()
    }

    /// Borrow the underlying [`HtmlSink`] directly for macro-lowered inline component rendering.
    #[doc(hidden)]
    #[inline]
    pub const fn sink_mut(&mut self) -> &mut HtmlSink<'b> {
        self.sink
    }

    /// Emit ONLY an opening tag (`<tag attrs...>`) for balanced compile-time streaming splits in `html!`.
    #[doc(hidden)]
    #[inline]
    pub fn write_open_tag_only<T: OpenableTag>(&mut self, tag: &T) {
        tag.write_open_tag(self.sink);
    }

    /// Emit ONLY a custom-element opening tag (`<my-tag attrs...>`) for balanced compile-time streaming splits.
    #[doc(hidden)]
    #[inline]
    pub fn write_custom_open_tag_only<A: crate::attrs::HtmlAttr>(&mut self, tag: &str, attrs: &A) {
        if !crate::security::is_valid_html_tag(tag)
            || crate::security::is_void_tag(tag)
            || crate::security::is_raw_text_tag(tag)
        {
            self.sink.record_error(crate::error::HtmlError::InvalidTagName);
            return;
        }
        self.sink.write_raw_byte(b'<');
        self.sink.write_validated_tag_name(tag);
        crate::attrs::emit_attrs(attrs, self.sink);
        self.sink.write_raw_byte(b'>');
    }

    /// Emit ONLY a static closing tag (`</tag>`) paired with [`Self::write_open_tag_only`] by `html!`.
    #[doc(hidden)]
    #[inline]
    pub fn write_close_tag_only(&mut self, tag: &'static str) {
        self.sink.write_static("</");
        self.sink.write_static(tag);
        self.sink.write_raw_byte(b'>');
    }

    /// Emit ONLY a validated custom-element closing tag (`</my-tag>`) paired with [`Self::write_custom_open_tag_only`].
    #[doc(hidden)]
    #[inline]
    pub fn write_custom_close_tag_only(&mut self, tag: &str) {
        if !crate::security::is_valid_html_tag(tag)
            || crate::security::is_void_tag(tag)
            || crate::security::is_raw_text_tag(tag)
        {
            self.sink.record_error(crate::error::HtmlError::InvalidTagName);
            return;
        }
        self.sink.write_static("</");
        self.sink.write_validated_tag_name(tag);
        self.sink.write_raw_byte(b'>');
    }
}

/// Imperative [`HtmlWriter`] closure lifted into a composable [`HtmlNode`].
#[derive(Clone, Copy, Debug)]
pub struct BlockNode<F>(pub F);

impl<F: Fn(&mut HtmlWriter<'_, '_>)> HtmlNode for BlockNode<F> {
    #[inline]
    fn render_into(&self, sink: &mut HtmlSink<'_>) {
        let mut writer = HtmlWriter::new(sink);
        (self.0)(&mut writer);
    }
}

/// Lift an imperative [`HtmlWriter`] block into a composable [`HtmlNode`].
#[must_use]
#[inline]
pub const fn block<F: Fn(&mut HtmlWriter<'_, '_>)>(f: F) -> BlockNode<F> {
    BlockNode(f)
}

/// Zero-sized typestate marker indicating a required `#[html_component]` prop has not yet been set.
#[doc(hidden)]
#[derive(Clone, Copy, Debug)]
pub struct PropMissing;

/// Zero-sized typestate marker indicating a required `#[html_component]` prop has been provided.
#[doc(hidden)]
#[derive(Clone, Copy, Debug)]
pub struct PropSet;

/// Ergonomic conversion powering `#[prop(optional)] field: Option<&'a str>` on `#[html_component]`.
#[doc(hidden)]
pub trait IntoOptStr<'a> {
    /// Convert a string slice, string ref, or borrowed/owned `Option` into `Option<&'a str>`.
    fn into_opt_str(self) -> Option<&'a str>;
}

impl<'a> IntoOptStr<'a> for &'a str {
    #[inline]
    fn into_opt_str(self) -> Option<&'a str> {
        Some(self)
    }
}

impl<'a> IntoOptStr<'a> for &'a String {
    #[inline]
    fn into_opt_str(self) -> Option<&'a str> {
        Some(self.as_str())
    }
}

impl<'a> IntoOptStr<'a> for Option<&'a str> {
    #[inline]
    fn into_opt_str(self) -> Self {
        self
    }
}

impl<'a, S: AsRef<str>> IntoOptStr<'a> for &'a Option<S> {
    #[inline]
    fn into_opt_str(self) -> Option<&'a str> {
        self.as_ref().map(AsRef::as_ref)
    }
}

impl<'a, S: AsRef<str>> IntoOptStr<'a> for &&'a Option<S> {
    #[inline]
    fn into_opt_str(self) -> Option<&'a str> {
        self.as_ref().map(AsRef::as_ref)
    }
}
