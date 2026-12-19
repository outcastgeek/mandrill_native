//! Dependency-free localization hook for `@localized(catalog, message)` inside `html!`.
//!
//! Higher-level web crates (such as `effect-server-web`) implement [`LocalizedCatalog`] for
//! their request-pinned message catalogs so `effect-html` stays strictly acyclic while
//! preserving zero-allocation, transactionally-rolled-back localized escaping.

use crate::elements::HtmlNode;
use crate::sink::HtmlSink;

/// Request-pinned localization catalog capable of formatting and HTML-escaping `M` directly into [`HtmlSink`].
pub trait LocalizedCatalog<M> {
    /// Format `message` in the catalog's pinned locale and write HTML-escaped bytes into `sink`,
    /// rolling back atomically and recording [`crate::error::HtmlError`] on any failure.
    fn write_localized_escaped(&self, message: &M, sink: &mut HtmlSink<'_>);
}

/// [`HtmlNode`] adapter rendering a localized `message` through `catalog` directly into [`HtmlSink`].
pub struct LocalizedText<'a, C, M> {
    catalog: &'a C,
    message: &'a M,
}

impl<'a, C, M> LocalizedText<'a, C, M> {
    /// Construct a localized escaped text node bound to `catalog` and `message`.
    #[must_use]
    #[inline]
    pub const fn new(catalog: &'a C, message: &'a M) -> Self {
        Self { catalog, message }
    }
}

impl<C, M> HtmlNode for LocalizedText<'_, C, M>
where
    C: LocalizedCatalog<M>,
{
    #[inline]
    fn render_into(&self, sink: &mut HtmlSink<'_>) {
        self.catalog.write_localized_escaped(self.message, sink);
    }
}

/// Render a localized `message` from `catalog` directly into HTML.
#[must_use]
#[inline]
pub const fn localized_text<'a, C, M>(catalog: &'a C, message: &'a M) -> LocalizedText<'a, C, M>
where
    C: LocalizedCatalog<M>,
{
    LocalizedText::new(catalog, message)
}
