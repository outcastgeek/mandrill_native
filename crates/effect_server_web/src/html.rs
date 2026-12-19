//! Bridges [`ResponseNonce`], [`PinnedCatalog`], and [`PreparedHtmlWriter`] onto `effect_html`.
//!
//! Bridges `effect_server_web`'s per-response [`ResponseNonce`], request-pinned
//! [`PinnedCatalog`], and [`PreparedHtmlWriter`] directly onto `effect_html`'s capability-scoped
//! [`HtmlBuilder`], [`LocalizedCatalog`], and regional [`HtmlSink`] with zero intermediate heap
//! allocation and atomic rollback on failure.

use crate::csp::ResponseNonce;
use crate::localization::{BoundMessage, LocalizationError, MessageContract, PinnedCatalog};
use crate::rendering::PreparedHtmlWriter;
use effect::effect_drop_guard;
use effect_html::builder::{HTML_CAP_ALL, HTML_CAP_NONCE, HtmlBuilder};
use effect_html::elements::HtmlNode;
use effect_html::error::HtmlError;
use effect_html::localize::LocalizedCatalog;
use effect_html::sink::HtmlSink;
use effect_server::{Request, ServerError};

/// Extract the validated per-response CSP [`ResponseNonce`] inserted into `request` extensions
/// by [`crate::security::Security`], if present.
///
/// Returns an owned handle (`Arc`-backed or inline 32-byte hex storage) because [`Request`]
/// guards its extension map behind an internal lock.
#[must_use]
pub fn response_nonce(request: &Request) -> Option<ResponseNonce> {
    request.with_extensions(|extensions| extensions.get::<ResponseNonce>().cloned())
}

/// Extract the validated per-response CSP [`ResponseNonce`] from `request` extensions,
/// mapping absence with `missing`.
///
/// # Errors
/// Returns the error produced by `missing` when no [`ResponseNonce`] is attached to `request`.
pub fn response_nonce_with_error<E>(
    request: &Request,
    missing: impl FnOnce() -> E,
) -> Result<ResponseNonce, E> {
    response_nonce(request).ok_or_else(missing)
}

/// Extract the request-pinned [`PinnedCatalog<C>`] inserted into `request` extensions
/// by [`crate::localization::Localization`], if present.
///
/// Returns a shared handle retaining the same immutable catalog generation because [`Request`]
/// guards its extension map behind an internal lock.
#[must_use]
pub fn pinned_catalog<C: Send + Sync + 'static>(request: &Request) -> Option<PinnedCatalog<C>> {
    request.with_extensions(|extensions| extensions.get::<PinnedCatalog<C>>().cloned())
}

/// Extract the request-pinned [`PinnedCatalog<C>`] from `request` extensions,
/// mapping absence with `missing`.
///
/// # Errors
/// Returns the error produced by `missing` when no [`PinnedCatalog<C>`] is attached to `request`.
pub fn pinned_catalog_with_error<C: Send + Sync + 'static, E>(
    request: &Request,
    missing: impl FnOnce() -> E,
) -> Result<PinnedCatalog<C>, E> {
    pinned_catalog(request).ok_or_else(missing)
}

impl<C, M> LocalizedCatalog<BoundMessage<M>> for PinnedCatalog<C>
where
    C: Send + Sync + 'static,
    M: MessageContract<Catalogue = C>,
{
    fn write_localized_escaped(&self, message: &BoundMessage<M>, sink: &mut HtmlSink<'_>) {
        if sink.has_error() {
            return;
        }
        let checkpoint = sink.checkpoint();
        let mut guard = effect_drop_guard! {
            value: sink,
            cleanup: |sink: &mut HtmlSink<'_>| sink.rollback(checkpoint),
        };
        let write_result = self.write_text(message, |fragment| {
            guard.write_escaped_text(fragment);
            if guard.has_error() {
                // Zero-allocation sentinel to halt catalog formatting; `guard` already holds
                // the exact `HtmlError` recorded by `write_escaped_text`.
                Err(LocalizationError::Admission)
            } else {
                Ok(())
            }
        });
        match write_result {
            Ok(()) => {
                let _ = core::mem::DropGuard::dismiss(guard);
            }
            Err(error) => {
                if !guard.has_error() {
                    let html_error = match error {
                        LocalizationError::Memory(memory) => HtmlError::Memory(memory),
                        LocalizationError::Definition(_)
                        | LocalizationError::Limit(_)
                        | LocalizationError::Key(_)
                        | LocalizationError::Resource(_)
                        | LocalizationError::Template(_)
                        | LocalizationError::Missing(_)
                        | LocalizationError::Admission
                        | LocalizationError::Load(_)
                        | LocalizationError::GenerationOverflow => HtmlError::Localization,
                    };
                    guard.record_error(html_error);
                }
                drop(guard);
            }
        }
    }
}

/// Render any `effect_html` [`HtmlNode`] directly into [`PreparedHtmlWriter`]'s preadmitted
/// regional output buffer with zero intermediate allocation and atomic rollback on error.
///
/// # Errors
/// Returns [`HtmlError`] on HTML security/budget refusal, or maps any prior [`PreparedHtmlWriter`]
/// failure into [`HtmlError::Memory`] or [`HtmlError::Format`].
pub fn write_into_prepared_writer<N: HtmlNode>(
    writer: &mut PreparedHtmlWriter<'_>,
    node: &N,
) -> Result<(), HtmlError> {
    writer.write_into_output_buffer(
        |buffer| {
            let mut sink = HtmlSink::writing(buffer);
            node.render_into(&mut sink);
            sink.finish().map(|_| ())
        },
        |server_err| match server_err {
            ServerError::Memory(mem) => HtmlError::Memory(mem),
            ServerError::Missing(_)
            | ServerError::Duplicate(_)
            | ServerError::Invalid(_)
            | ServerError::Limit(_)
            | ServerError::OutputLimit(_)
            | ServerError::BodyClaimed
            | ServerError::FormPolicyConflict
            | ServerError::Disconnected
            | ServerError::Provider(_)
            | ServerError::Transport(_)
            | ServerError::Io(_)
            | ServerError::WebSocketUpgrade(_)
            | ServerError::Multipart(_)
            | ServerError::MultipartRejection(_)
            | ServerError::SharedInput(_)
            | ServerError::Schema(_)
            | ServerError::Configuration(_)
            | ServerError::StaticConfiguration(_) => HtmlError::Format,
        },
    )
}

/// Construct a nonce-capable [`HtmlBuilder`] bound directly to a validated [`ResponseNonce`].
#[must_use]
#[inline]
pub fn builder_from_response_nonce(nonce: &ResponseNonce) -> HtmlBuilder<'_, HTML_CAP_NONCE> {
    HtmlBuilder::with_nonce(nonce.as_str())
}

/// Construct a full-capability [`HtmlBuilder`] (`HTML_CAP_ALL`) binding a validated
/// [`ResponseNonce`], request locale, CSRF form field name, and CSRF token.
#[must_use]
#[inline]
pub fn builder_from_parts_with_response_nonce<'a>(
    nonce: &'a ResponseNonce,
    locale: &'a str,
    csrf_field: &'a str,
    csrf_token: &'a str,
) -> HtmlBuilder<'a, HTML_CAP_ALL> {
    HtmlBuilder::full(nonce.as_str(), locale, csrf_field, csrf_token)
}
