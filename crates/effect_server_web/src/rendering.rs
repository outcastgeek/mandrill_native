//! Application-owned finite HTML rendering and regional `effect_html` integration.
//!
//! Web supplies ownership/security boundaries, not labels or a dashboard product.
//! Untrusted text uses the selected renderer's escaping operations. Typed `effect_html::HtmlNode`
//! trees render directly into preadmitted regional buffers via [`PreparedHtmlWriter::render_node`]
//! and [`prepared_html_node`], while native trusted markup crosses an explicit finite Server
//! `HtmlContent` boundary.

use crate::effect_map;
use effect::Effect;
use effect::memory::{Buffer, BufferLease, BufferView, MemoryError};
use effect_server::native::http::HeaderValue;
use effect_server::reply;
use effect_server::{HtmlContent, Reply, Request, ServerError};
use std::fmt;
use std::sync::Arc;

/// Selected finite HTML renderer; model values move once within request execution.
#[must_use]
pub struct Renderer<A, E: Send + 'static, R: Send + Sync + 'static> {
    /// Caller-owned lazy callback and selected error/environment relationship.
    render: Arc<dyn Fn(A) -> Effect<HtmlContent, E, R> + Send + Sync>,
}
impl<A, E: Send + 'static, R: Send + Sync + 'static> Clone for Renderer<A, E, R> {
    /// Share only immutable renderer configuration, without requiring A Clone.
    fn clone(&self) -> Self {
        Self {
            render: self.render.clone(),
        }
    }
}
impl<A: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> Renderer<A, E, R> {
    /// Select a finite renderer without invoking it or acquiring a native runtime.
    pub fn new(render: impl Fn(A) -> Effect<HtmlContent, E, R> + Send + Sync + 'static) -> Self {
        Self {
            render: Arc::new(render),
        }
    }
    /// Move one execution-owned model into the selected renderer, retaining typed failures.
    pub fn html(&self, model: A) -> Effect<HtmlContent, E, R> {
        (self.render)(model)
    }
    /// Compose the existing lazy native reply boundary; no body collection occurs.
    pub fn reply(&self, model: A) -> Reply<E, R> {
        reply! {
            render(effect_map! {
                program: self.html(model),
                map: |html| reply! { html(html) },
            }),
        }
    }
}

/// A fixed HTML destination reserved for the selected request.
pub struct PreparedHtmlWriter<'a> {
    /// Admitted byte destination receiving escaped text and explicit trusted markup.
    output: &'a mut Buffer<'static>,
    /// First sticky output or formatting failure restored to the Server error channel.
    failure: Option<WriteFailure>,
}

#[derive(Clone, Copy)]
/// First sticky failure from bounded HTML output or typed text formatting.
enum WriteFailure {
    Memory(MemoryError),
    Format,
}
impl WriteFailure {
    /// Restore the original memory refusal or the fixed HTML formatting category.
    fn into_error(self) -> ServerError {
        match self {
            Self::Memory(error) => ServerError::Memory(error),
            Self::Format => ServerError::Invalid("HTML text formatting".into()),
        }
    }
}

impl PreparedHtmlWriter<'_> {
    /// Format a typed message in its pinned language and escape it directly into the admitted HTML.
    ///
    /// # Errors
    /// Returns catalogue or argument-formatting failure, HTML formatting refusal, or prepared output-buffer exhaustion. Failed output is rolled back.
    pub fn write_message<C, M>(
        &mut self,
        catalog: &crate::localization::PinnedCatalog<C>,
        message: &crate::localization::BoundMessage<M>,
    ) -> Result<(), crate::localization::LocalizationError>
    where
        C: Send + Sync + 'static,
        M: crate::localization::MessageContract<Catalogue = C>,
    {
        use crate::localization::LocalizationError;
        let start = self.output.len();
        let mut writer = std::mem::DropGuard::new(self, |writer| writer.output.truncate(start));
        catalog.write_text(message, |text| {
            writer.write_text(text).map_err(|_| match writer.failure {
                Some(WriteFailure::Memory(memory)) => LocalizationError::Memory(memory),
                Some(WriteFailure::Format) | None => {
                    LocalizationError::Definition("HTML message formatting".into())
                }
            })
        })?;
        let _ = std::mem::DropGuard::dismiss(writer);
        Ok(())
    }

    /// Write escaped HTML text with the same five escapes as `HtmlContent::text`.
    ///
    /// # Errors
    /// Returns the first recorded formatting or prepared output-buffer refusal.
    pub fn write_text(&mut self, text: &str) -> Result<(), ServerError> {
        if let Some(failure) = self.failure {
            return Err(failure.into_error());
        }
        let bytes = text.as_bytes();
        let Some(first) = bytes
            .iter()
            .position(|&byte| matches!(byte, b'&' | b'<' | b'>' | b'"' | b'\''))
        else {
            return self.write_bytes(bytes);
        };
        if let Some(prefix) = bytes.get(..first)
            && !prefix.is_empty()
        {
            self.write_bytes(prefix)?;
        }
        let mut start = first;
        if let Some(tail) = bytes.get(first..) {
            for (offset, &byte) in tail.iter().enumerate() {
                let escaped: &[u8] = match byte {
                    b'&' => b"&amp;",
                    b'<' => b"&lt;",
                    b'>' => b"&gt;",
                    b'"' => b"&quot;",
                    b'\'' => b"&#39;",
                    _ => continue,
                };
                let index = first + offset;
                if let Some(chunk) = bytes.get(start..index)
                    && !chunk.is_empty()
                {
                    self.write_bytes(chunk)?;
                }
                self.write_bytes(escaped)?;
                start = index + 1;
            }
        }
        if let Some(suffix) = bytes.get(start..)
            && !suffix.is_empty()
        {
            self.write_bytes(suffix)?;
        }
        Ok(())
    }

    /// Append raw UTF-8 bytes directly to the admitted buffer, recording any memory refusal.
    fn write_bytes(&mut self, bytes: &[u8]) -> Result<(), ServerError> {
        self.output.extend_from_slice(bytes).map_err(|error| {
            self.failure = Some(WriteFailure::Memory(error));
            ServerError::Memory(error)
        })
    }

    /// Format escaped text without an intermediate String.
    ///
    /// # Errors
    /// Returns the first recorded failure, a formatter error, or prepared output-buffer exhaustion.
    pub fn write_text_fmt(&mut self, args: fmt::Arguments<'_>) -> Result<(), ServerError> {
        if let Some(failure) = self.failure {
            return Err(failure.into_error());
        }
        if fmt::write(&mut EscapedFormat(self), args).is_err() {
            return Err(self
                .failure
                .get_or_insert(WriteFailure::Format)
                .into_error());
        }
        Ok(())
    }

    /// Write explicit trusted markup without re-escaping it.
    ///
    /// # Errors
    /// Returns the first recorded failure or prepared output-buffer exhaustion.
    pub fn write_trusted(&mut self, markup: &str) -> Result<(), ServerError> {
        if let Some(failure) = self.failure {
            return Err(failure.into_error());
        }
        self.write_bytes(markup.as_bytes())
    }

    /// Render directly into the underlying preadmitted regional output buffer with atomic rollback on error.
    ///
    /// # Errors
    /// Returns any prior recorded write failure or the callback's error after truncating partial bytes.
    pub fn write_into_output_buffer<E>(
        &mut self,
        render: impl FnOnce(&mut Buffer<'static>) -> Result<(), E>,
        on_prior_failure: impl FnOnce(ServerError) -> E,
    ) -> Result<(), E> {
        if let Some(failure) = self.failure {
            return Err(on_prior_failure(failure.into_error()));
        }
        let start = self.output.len();
        let mut guard = std::mem::DropGuard::new(&mut *self.output, |buf| buf.truncate(start));
        render(&mut guard)?;
        let _ = std::mem::DropGuard::dismiss(guard);
        Ok(())
    }

    /// Render any typed `effect_html::HtmlNode` directly into this writer's preadmitted
    /// regional output buffer with zero intermediate allocation and atomic rollback on error.
    ///
    /// # Errors
    /// Returns [`effect_html::HtmlError`] on HTML security or budget refusal, or maps any
    /// prior write failure on this writer into [`effect_html::HtmlError::Memory`] or
    /// [`effect_html::HtmlError::Format`].
    pub fn render_node<N: effect_html::HtmlNode>(
        &mut self,
        node: &N,
    ) -> Result<(), effect_html::HtmlError> {
        crate::html::write_into_prepared_writer(self, node)
    }
}

/// Formatting adapter routing every text fragment through HTML escaping.
struct EscapedFormat<'writer, 'output>(&'writer mut PreparedHtmlWriter<'output>);
impl fmt::Write for EscapedFormat<'_, '_> {
    /// Escape a formatter-provided text fragment directly into the admitted HTML buffer.
    fn write_str(&mut self, text: &str) -> fmt::Result {
        self.0.write_text(text).map_err(|_| fmt::Error)
    }
}

/// Render into the selected request's preadmitted output buffer and transfer it to HTTP.
/// The finite reply witness retains the same backing when selected for caching.
///
/// # Errors
/// Returns request output-buffer selection failure through `on_error`, or the renderer's error.
pub fn prepared_html<A, E: Send + 'static, R: Send + Sync + 'static>(
    request: &Request,
    model: A,
    render: impl FnOnce(A, &mut PreparedHtmlWriter<'_>) -> Result<(), E>,
    on_error: impl Fn(ServerError) -> E,
) -> Result<Reply<E, R>, E> {
    let output = request.take_prepared_output_buffer().map_err(&on_error)?;
    prepared_html_into(output, model, render, on_error)
}

/// Clear an already selected output lease, render into it and transfer its filled buffer to HTTP.
///
/// # Errors
/// Returns the renderer's error or output-transfer failure through `on_error`.
pub fn prepared_html_into<A, E: Send + 'static, R: Send + Sync + 'static>(
    mut output: BufferLease<'static>,
    model: A,
    render: impl FnOnce(A, &mut PreparedHtmlWriter<'_>) -> Result<(), E>,
    on_error: impl Fn(ServerError) -> E,
) -> Result<Reply<E, R>, E> {
    output.clear();
    let mut writer = PreparedHtmlWriter {
        output: &mut output,
        failure: None,
    };
    render(model, &mut writer)?;
    if let Some(failure) = writer.failure {
        return Err(on_error(failure.into_error()));
    }
    let view = BufferView::new(output.share());
    Ok(reply! { lease(view, HeaderValue::from_static("text/html; charset=utf-8")); })
}

/// Build a typed `effect_html::HtmlNode` from `model`, render it directly into `request`'s
/// preadmitted regional output buffer, and transfer it zero-copy to HTTP.
///
/// # Errors
/// Returns request output-buffer selection failure through `on_server`, model construction
/// failure from `render`, or HTML security/budget refusal through `on_html`.
pub fn prepared_html_node<A, N, E, R>(
    request: &Request,
    model: A,
    render: impl FnOnce(A) -> Result<N, E>,
    on_html: impl Fn(effect_html::HtmlError) -> E,
    on_server: impl Fn(ServerError) -> E,
) -> Result<Reply<E, R>, E>
where
    N: effect_html::HtmlNode,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    let output = request.take_prepared_output_buffer().map_err(&on_server)?;
    prepared_html_into(
        output,
        model,
        |model, writer| {
            let node = render(model)?;
            writer.render_node(&node).map_err(on_html)
        },
        on_server,
    )
}
