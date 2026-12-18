//! Optional `crates/effect_server_web` integration (`feature = "web"`).
//!
//! - Direct `Request` extension helpers (`response_nonce`, `pinned_catalog`) for apps running on
//!   `effect_server_web::web!` (`security!`, `localization!`).
//! - Validated [`effect_server_web::csp::ResponseNonce`] binding onto [`HtmlBuilder`].
//! - Transactional escaped localization rendering via [`effect_server_web::localization::PinnedCatalog`]
//!   and [`effect_server_web::localization::BoundMessage`] using `effect_drop_guard!`.
//! - Direct zero-copy interop with [`effect_server_web::rendering::PreparedHtmlWriter`].

use crate::builder::{CapSet, HTML_CAP_NONCE, HtmlBuilder, ValidCapSet};
use crate::elements::HtmlNode;
use crate::error::HtmlError;
use crate::sink::HtmlSink;
use effect::{Effect, effect, effect_drop_guard, effect_from_option, service};
use effect_server::{HasRequest, ServerError};
use effect_server_web::WebError;
use effect_server_web::csp::ResponseNonce;
use effect_server_web::localization::{
    BoundMessage, LocalizationError, MessageContract, PinnedCatalog,
};
use effect_server_web::rendering::PreparedHtmlWriter;

/// Pull the validated per-response CSP [`ResponseNonce`] inserted into `Request` extensions by
/// `effect_server_web::web!` (`security!`).
pub fn response_nonce<E, R>() -> Effect<ResponseNonce, E, R>
where
    E: From<WebError> + Send + 'static,
    R: HasRequest + Send + Sync + 'static,
{
    response_nonce_with_error(E::from)
}

/// Pull the validated per-response CSP [`ResponseNonce`] with an explicit error mapper.
pub fn response_nonce_with_error<E, R, F>(on_error: F) -> Effect<ResponseNonce, E, R>
where
    E: Send + 'static,
    R: HasRequest + Send + Sync + 'static,
    F: Fn(WebError) -> E + Send + Sync + 'static,
{
    let on_error = std::sync::Arc::new(on_error);
    effect! {
        let on_error = on_error.clone();
        let found = service! {
            env: |env: &R| env.request().with_extensions(|ext| ext.get::<ResponseNonce>().cloned()),
        }?;
        effect_from_option! {
            once;
            value: found,
            missing: move || on_error(WebError::Metadata("response nonce".into())),
        }?
    }
}

/// Pull the request-pinned [`PinnedCatalog<C>`] inserted into `Request` extensions by
/// `effect_server_web::web!` (`localization!`).
pub fn pinned_catalog<C, E, R>() -> Effect<PinnedCatalog<C>, E, R>
where
    C: Send + Sync + 'static,
    E: From<WebError> + Send + 'static,
    R: HasRequest + Send + Sync + 'static,
{
    pinned_catalog_with_error(E::from)
}

/// Pull the request-pinned [`PinnedCatalog<C>`] with an explicit error mapper.
pub fn pinned_catalog_with_error<C, E, R, F>(on_error: F) -> Effect<PinnedCatalog<C>, E, R>
where
    C: Send + Sync + 'static,
    E: Send + 'static,
    R: HasRequest + Send + Sync + 'static,
    F: Fn(WebError) -> E + Send + Sync + 'static,
{
    let on_error = std::sync::Arc::new(on_error);
    effect! {
        let on_error = on_error.clone();
        let found = service! {
            env: |env: &R| env.request().with_extensions(|ext| ext.get::<PinnedCatalog<C>>().cloned()),
        }?;
        effect_from_option! {
            once;
            value: found,
            missing: move || on_error(WebError::Metadata("pinned localization catalog".into())),
        }?
    }
}

/// Render any `effect_html` [`HtmlNode`] directly into `effect_server_web::rendering::PreparedHtmlWriter`'s
/// preadmitted regional output buffer with zero intermediate allocation and atomic rollback on error.
///
/// # Errors
/// Returns [`HtmlError`] on HTML security/budget refusal or wraps any prior `PreparedHtmlWriter`
/// error as [`HtmlError::Memory`] / [`HtmlError::Format`].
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

impl<'a> HtmlBuilder<'a, HTML_CAP_NONCE> {
    /// Construct a nonce-capable [`HtmlBuilder`] bound directly to a validated
    /// [`effect_server_web::csp::ResponseNonce`].
    #[must_use]
    #[inline]
    pub fn from_response_nonce(nonce: &'a ResponseNonce) -> Self {
        Self::with_nonce(nonce.as_str())
    }
}

impl<'a, const CAPS: u32> HtmlBuilder<'a, CAPS> {
    /// Construct a multi-capability [`HtmlBuilder`] binding a validated [`ResponseNonce`] directly.
    ///
    /// # Errors
    /// Returns [`HtmlError`] if any required capability bit in `CAPS` lacks its backing value.
    pub fn from_parts_with_response_nonce(
        nonce: &'a ResponseNonce,
        locale: Option<&'a str>,
        csrf_field_name: Option<&'a str>,
        csrf_token: Option<&'a str>,
    ) -> Result<Self, HtmlError>
    where
        CapSet<CAPS>: ValidCapSet,
    {
        Self::from_parts(Some(nonce.as_str()), locale, csrf_field_name, csrf_token)
    }
}

impl HtmlSink<'_> {
    /// Format a typed localized message in its request-pinned culture and escape it directly into
    /// this regional [`HtmlSink`], rolling back atomically via `effect_drop_guard!` on any failure.
    pub fn write_localized_message<C, M>(
        &mut self,
        catalog: &PinnedCatalog<C>,
        message: &BoundMessage<M>,
    ) where
        C: Send + Sync + 'static,
        M: MessageContract<Catalogue = C>,
    {
        if self.has_error() {
            return;
        }
        let checkpoint = self.checkpoint();
        let mut guard = effect_drop_guard! {
            value: self,
            cleanup: |sink: &mut HtmlSink<'_>| sink.rollback(checkpoint),
        };
        let write_result = catalog.write_text(message, |fragment| {
            guard.write_escaped_text(fragment);
            if guard.has_error() {
                Err(LocalizationError::Definition("HTML localized write".into()))
            } else {
                Ok(())
            }
        });
        if write_result.is_ok() {
            let _ = core::mem::DropGuard::dismiss(guard);
        } else {
            let had_sink_error = guard.has_error();
            if !had_sink_error {
                guard.record_error(HtmlError::Localization);
            }
            drop(guard);
        }
    }
}

/// [`HtmlNode`] adapter rendering a typed [`PinnedCatalog`] + [`BoundMessage`] directly through
/// HTML escaping with zero intermediate `String` and atomic rollback on failure.
pub struct LocalizedText<'a, C, M>
where
    C: Send + Sync + 'static,
    M: MessageContract<Catalogue = C>,
{
    catalog: &'a PinnedCatalog<C>,
    message: &'a BoundMessage<M>,
}

impl<'a, C, M> LocalizedText<'a, C, M>
where
    C: Send + Sync + 'static,
    M: MessageContract<Catalogue = C>,
{
    /// Construct a localized escaped text node bound to `catalog` and `message`.
    #[must_use]
    #[inline]
    pub const fn new(catalog: &'a PinnedCatalog<C>, message: &'a BoundMessage<M>) -> Self {
        Self { catalog, message }
    }
}

impl<C, M> HtmlNode for LocalizedText<'_, C, M>
where
    C: Send + Sync + 'static,
    M: MessageContract<Catalogue = C>,
{
    #[inline]
    fn render_into(&self, sink: &mut HtmlSink<'_>) {
        sink.write_localized_message(self.catalog, self.message);
    }
}

/// Render a typed localized [`BoundMessage`] from a request-pinned [`PinnedCatalog`] directly into HTML.
#[must_use]
#[inline]
pub const fn localized_text<'a, C, M>(
    catalog: &'a PinnedCatalog<C>,
    message: &'a BoundMessage<M>,
) -> LocalizedText<'a, C, M>
where
    C: Send + Sync + 'static,
    M: MessageContract<Catalogue = C>,
{
    LocalizedText::new(catalog, message)
}
