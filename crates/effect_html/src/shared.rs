//! Type-erased, cloneable, zero-intermediate-heap composable HTML node ([`SharedHtml`]).
//!
//! Used where application DTOs, callback hooks, or dynamic collections need an owned,
//! cloneable HTML value (`Option<SharedHtml>`, `Vec<SharedHtml>`, `Arc<[SharedHtml]>`,
//! `Arc<dyn Fn(...) -> SharedHtml + Send + Sync>`) without pre-rendering into a heap
//! `String`. Rendering executes lazily straight into the caller's regional [`HtmlSink`].

use crate::compose::HtmlWriter;
use crate::elements::HtmlNode;
use crate::sink::{HtmlSink, TrustedHtml};
use std::fmt;
use std::sync::Arc;

/// Type-erased, cheaply cloneable, thread-safe HTML node that renders directly into any [`HtmlSink`].
#[derive(Clone, Default)]
pub struct SharedHtml(SharedHtmlInner);

#[derive(Clone, Default)]
enum SharedHtmlInner {
    #[default]
    Empty,
    Trusted(Arc<str>),
    Dynamic(Arc<dyn Fn(&mut HtmlWriter<'_, '_>) + Send + Sync>),
}

impl SharedHtml {
    /// Empty HTML fragment (zero allocations).
    #[must_use]
    #[inline]
    pub const fn empty() -> Self {
        Self(SharedHtmlInner::Empty)
    }

    /// Wrap any `'static + Send + Sync` [`HtmlNode`] as a lazy [`SharedHtml`] without rendering it to a `String`.
    #[must_use]
    pub fn from_node<N>(node: N) -> Self
    where
        N: HtmlNode + Send + Sync + 'static,
    {
        Self(SharedHtmlInner::Dynamic(Arc::new(move |writer| {
            writer.emit(&node);
        })))
    }

    /// Wrap a lazy writer callback as a [`SharedHtml`] node.
    #[must_use]
    pub fn from_fn(render: impl Fn(&mut HtmlWriter<'_, '_>) + Send + Sync + 'static) -> Self {
        Self(SharedHtmlInner::Dynamic(Arc::new(render)))
    }

    /// Wrap pre-validated trusted HTML without re-escaping.
    #[must_use]
    pub fn trusted(html: TrustedHtml<'_>) -> Self {
        if html.as_str().is_empty() {
            Self::empty()
        } else {
            Self(SharedHtmlInner::Trusted(Arc::from(html.as_str())))
        }
    }

    /// Wrap an owned pre-sanitized trusted HTML string (e.g. from `html5ever` sanitization) without re-escaping.
    #[must_use]
    pub fn from_trusted_owned(html: String) -> Self {
        if html.is_empty() {
            Self::empty()
        } else {
            Self(SharedHtmlInner::Trusted(Arc::from(html)))
        }
    }

    /// Return `true` when constructed as [`SharedHtml::empty`] (or from an empty trusted string).
    #[must_use]
    #[inline]
    pub const fn is_empty(&self) -> bool {
        matches!(self.0, SharedHtmlInner::Empty)
    }
}

impl fmt::Debug for SharedHtml {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match &self.0 {
            SharedHtmlInner::Empty => f.write_str("SharedHtml::Empty"),
            SharedHtmlInner::Trusted(raw) => f.debug_tuple("SharedHtml::Trusted").field(raw).finish(),
            SharedHtmlInner::Dynamic(_) => f.write_str("SharedHtml::Dynamic(..)"),
        }
    }
}

impl HtmlNode for SharedHtml {
    #[inline]
    fn render_into(&self, sink: &mut HtmlSink<'_>) {
        match &self.0 {
            SharedHtmlInner::Empty => {}
            SharedHtmlInner::Trusted(raw) => match TrustedHtml::new(raw) {
                Ok(trusted) => sink.write_trusted(trusted),
                Err(error) => sink.record_error(error),
            },
            SharedHtmlInner::Dynamic(render) => {
                let mut writer = HtmlWriter::new(sink);
                render(&mut writer);
            }
        }
    }
}
