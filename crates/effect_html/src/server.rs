//! Zero-copy `effect_server::Reply<E, R>` integration built directly on
//! `effect_server::Request::take_prepared_output_buffer()` & `PreparedEndpointBytePools`.
//!
//! Finite HTML replies require ZERO custom HTML buffer pools or manual `request_binding` cloning:
//! [`reply`] renders directly into the request's preadmitted output lease and transfers it zero-copy
//! via `effect_server::reply! { lease(...) }`.

use crate::effect_render::render_into_buffer;
use crate::elements::HtmlNode;
use crate::error::HtmlError;
use bytes::Bytes as WireBytes;
use effect::memory::{Buffer, BufferView};
use effect::{Effect, effect, effect_from_result, effect_try_sync};
use effect_server::{HasRequest, Reply, Request, ServerError, reply as server_reply, server};
use http::HeaderValue;

/// Canonical HTML5 response media type (`text/html; charset=utf-8`).
#[must_use]
#[inline]
pub const fn html_content_type() -> HeaderValue {
    HeaderValue::from_static("text/html; charset=utf-8")
}

/// Zero-copy owner adapter allowing an exact-fit regional [`Buffer<'static>`] to transfer
/// directly into `bytes::Bytes::from_owner` and return its exact regional charge on drop.
pub(crate) struct RegionalBufferOwner(pub(crate) Buffer<'static>);

impl AsRef<[u8]> for RegionalBufferOwner {
    #[inline]
    fn as_ref(&self) -> &[u8] {
        self.0.as_slice()
    }
}

/// Construct a zero-copy finite HTML reply from an already rendered regional [`BufferView<'static>`].
#[must_use]
pub fn html_lease_reply<E: Send + 'static, R: Send + Sync + 'static>(
    view: BufferView<'static>,
) -> Reply<E, R> {
    server_reply! {
        lease(view, html_content_type()),
    }
}

/// Construct a zero-copy finite HTML reply from an exact-fit regional [`Buffer<'static>`].
#[must_use]
pub fn html_buffer_reply<E: Send + 'static, R: Send + Sync + 'static>(
    buffer: Buffer<'static>,
) -> Reply<E, R> {
    server_reply! {
        bytes(WireBytes::from_owner(RegionalBufferOwner(buffer)), html_content_type()),
    }
}

/// Synchronously render `node` directly into `request.take_prepared_output_buffer()` and wrap the
/// resulting regional [`BufferView<'static>`] into a zero-copy `text/html; charset=utf-8` [`Reply`].
///
/// # Errors
/// Returns [`HtmlError`] on HTML security/budget refusal or [`ServerError`] wrapped via `on_server`
/// when no prepared output buffer is configured on `request`.
pub fn reply_from_request<N, E, R>(
    request: &Request,
    node: &N,
    on_html: impl FnOnce(HtmlError) -> E,
    on_server: impl FnOnce(ServerError) -> E,
) -> Result<Reply<E, R>, E>
where
    N: HtmlNode,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    let mut lease = request.take_prepared_output_buffer().map_err(on_server)?;
    render_into_buffer(node, &mut lease).map_err(on_html)?;
    Ok(html_lease_reply(BufferView::new(lease.share())))
}

/// Render `node` zero-copy into the active `Request`'s preadmitted regional output buffer
/// (`effect_server::PreparedEndpointBytePools`) and return a `text/html; charset=utf-8` [`Reply`].
///
/// Uses `From<HtmlError>` and `From<ServerError>` on `E` so route handlers stay completely concise
/// inside `effect_server::endpoint!`.
pub fn reply<N, E, R>(node: N) -> Effect<Reply<E, R>, E, R>
where
    N: HtmlNode + Send + Sync + 'static,
    E: From<HtmlError> + From<ServerError> + Send + 'static,
    R: HasRequest + Send + Sync + 'static,
{
    reply_with_error(node, E::from, E::from)
}

/// Render `node` zero-copy into the active `Request`'s preadmitted regional output buffer with
/// explicit `HtmlError` and `ServerError` error mappers.
pub fn reply_with_error<N, E, R, FHtml, FServer>(
    node: N,
    on_html: FHtml,
    on_server: FServer,
) -> Effect<Reply<E, R>, E, R>
where
    N: HtmlNode + Send + Sync + 'static,
    E: Send + 'static,
    R: HasRequest + Send + Sync + 'static,
    FHtml: Fn(HtmlError) -> E + Send + Sync + 'static,
    FServer: Fn(ServerError) -> E + Send + Sync + 'static,
{
    let node = std::sync::Arc::new(node);
    let on_html = std::sync::Arc::new(on_html);
    let on_server = std::sync::Arc::new(on_server);
    effect! {
        let node = node.clone();
        let on_html = on_html.clone();
        let on_server = on_server.clone();
        let request = server! { request; }?;
        let built = effect_try_sync! {
            once;
            body: move || reply_from_request(&request, node.as_ref(), on_html.as_ref(), on_server.as_ref()),
        }?;
        effect_from_result! { once; result: Ok(built), }?
    }
}
