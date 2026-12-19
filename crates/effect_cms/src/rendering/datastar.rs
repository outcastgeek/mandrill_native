//! Shared Datastar framing backed directly by `effect_html::datastar`.
//!
//! All element payloads are [`effect_html::SharedHtml`] nodes rendered directly into
//! regional frame buffers without intermediate `String` allocation on prepared paths.

use effect::memory::{Buffer, BufferLease, BufferView, MemoryError, MetadataLock, SlotPool};
use effect::{Effect, Exit, NativeContext};
use effect_html::datastar::{
    write_patch_elements_into_buffer, write_patch_raw_signals_into_buffer,
};
use effect_html::{HtmlError, SharedHtml};
use effect_server::{BodyWriter, Reply, reply};
use http::{HeaderName, HeaderValue, header};
use std::num::NonZeroUsize;
use std::sync::Arc;

/// Convert empty string slices into `None` so omitted Datastar fields stay omitted.
const fn non_empty(value: &str) -> Option<&str> {
    if value.is_empty() { None } else { Some(value) }
}

/// Writes a Datastar element patch into the supplied regional buffer and publishes its initialized view.
///
/// # Errors
/// Returns a memory error if the event exceeds the lease capacity or fails HTML/SSE validation.
pub fn component_patch_lease(
    mut output: BufferLease<'static>,
    selector: &str,
    mode: &str,
    component: &SharedHtml,
) -> Result<BufferView<'static>, MemoryError> {
    output.clear();
    write_patch_elements_into_buffer(
        &mut output,
        non_empty(selector),
        non_empty(mode),
        Some("ignore"),
        component,
    )
    .map_err(crate::html_render::html_error_to_memory)?;
    Ok(BufferView::new(output.share()))
}

/// Writes a Datastar signal patch into the supplied regional buffer and publishes its initialized view.
///
/// # Errors
/// Returns a memory error if the event exceeds the lease capacity or contains invalid SSE fields.
pub fn signal_patch_lease(
    mut output: BufferLease<'static>,
    signals: &str,
) -> Result<BufferView<'static>, MemoryError> {
    output.clear();
    write_patch_raw_signals_into_buffer(&mut output, signals)
        .map_err(crate::html_render::html_error_to_memory)?;
    Ok(BufferView::new(output.share()))
}

/// Retained element and signal patch payloads paired with their frame buffer pool.
#[derive(Clone)]
struct PreparedPatches {
    /// CSS target selector for element patch events.
    selector: Arc<str>,
    /// Datastar patch mode (`inner`, `append`, etc.).
    mode: Arc<str>,
    /// `effect_html` element payloads emitted before the final signal patch.
    components: Arc<[SharedHtml]>,
    /// Encoded JSON signals emitted as the final SSE event.
    signals: Arc<str>,
    /// Pool of prepared frame buffers used to serialize each SSE event.
    frames: Arc<SlotPool<'static, Buffer<'static>>>,
}

/// Error-mapping callback converting memory refusals into the caller's error type.
type MapCapacity<E> = dyn Fn(MemoryError) -> E + Send + Sync;

/// Write and flush one prepared Datastar event frame into the HTTP response stream.
async fn send_patch<E: Send + 'static, R: Send + Sync + 'static>(
    frame: BufferView<'static>,
    writer: &BodyWriter<E, R>,
    context: &NativeContext,
    environment: Arc<R>,
) -> Exit<(), E> {
    match effect::effect! {
        run_in_context;
        context: context,
        program: effect_server::stream! { write_lease; writer: writer, view: frame, },
        environment: environment.clone(),
    }
    .await
    {
        Exit::Success(()) => {
            effect::effect! {
                run_in_context;
                context: context,
                program: effect_server::stream! { flush; writer: writer, },
                environment: environment,
            }
            .await
        }
        failure @ (Exit::Fail(_)
        | Exit::Die(_)
        | Exit::Interrupted
        | Exit::FinalizationFailed(_)) => failure,
    }
}

/// Stream all prepared component element patches followed by the signal patch.
fn prepared_patch_body<E: Send + 'static, R: Send + Sync + 'static>(
    patches: PreparedPatches,
    first: Arc<MetadataLock<Option<BufferLease<'static>>>>,
    writer: BodyWriter<E, R>,
    errors: Arc<MapCapacity<E>>,
) -> Effect<(), E, R> {
    effect::effect_future! {
        exit_with_context;
        body: move |environment: Arc<R>, context| {
            let patches = patches.clone();
            let first = first.clone();
            let writer = writer.clone();
            let errors = errors.clone();
            async move {
                let mut initial = first.with(Option::take);
                for component in patches.components.iter() {
                    if match context.cancellation() { Ok(token) => token.is_requested(), Err(error) => return Exit::Die(effect::Defect::from(error)) } {
                        return Exit::Interrupted;
                    }
                    let frame = initial.take().map_or_else(|| patches.frames.checkout(), Ok)
                        .and_then(|output| component_patch_lease(output, &patches.selector, &patches.mode, component));
                    let frame = match frame {
                        Ok(frame) => frame,
                        Err(error) => return Exit::Fail(errors(error)),
                    };
                    match send_patch(frame, &writer, &context, environment.clone()).await {
                        Exit::Success(()) => (),
                        failure @ (Exit::Fail(_) | Exit::Die(_) | Exit::Interrupted | Exit::FinalizationFailed(_)) => return failure,
                    }
                }
                if match context.cancellation() { Ok(token) => token.is_requested(), Err(error) => return Exit::Die(effect::Defect::from(error)) } {
                    return Exit::Interrupted;
                }
                match initial.take().map_or_else(|| patches.frames.checkout(), Ok)
                    .and_then(|output| signal_patch_lease(output, &patches.signals))
                {
                    Ok(frame) => send_patch(frame, &writer, &context, environment).await,
                    Err(error) => Exit::Fail(errors(error)),
                }
            }
        },
    }
}

/// Scope one finite sequence of `effect_html` element patches followed by its signal patch.
pub fn prepared_event_stream<E: Send + 'static, R: Send + Sync + 'static>(
    (selector, mode, components, signals): (Arc<str>, Arc<str>, Arc<[SharedHtml]>, Arc<str>),
    frames: Arc<SlotPool<'static, Buffer<'static>>>,
    maximum_components: NonZeroUsize,
    on_error: impl Fn(MemoryError) -> E + Send + Sync + 'static,
) -> Effect<Reply<E, R>, E, R> {
    let count = components.len();
    let patches = PreparedPatches {
        selector,
        mode,
        components,
        signals,
        frames: frames.clone(),
    };
    let errors: Arc<MapCapacity<E>> = Arc::new(on_error);
    let refusal = errors.clone();
    let reserve = effect::effect_try_sync! {
        body {
            if count > maximum_components.get() {
                return Err(MemoryError::CapacityExceeded {
                    resource: 0,
                    requested: count,
                    available: maximum_components.get(),
                    control: false,
                });
            }
            frames.checkout()
        },
        on_error |error| { refusal(error) },
    };
    effect::effect_map! {
        program: reserve,
        map: move |frame| {
            let first = Arc::new(MetadataLock::new(Some(frame)));
            let patches = patches.clone();
            let errors = errors.clone();
            let body = effect_server::stream! {
                body: move |writer| prepared_patch_body(patches.clone(), first.clone(), writer, errors.clone()),
            };
            reply! {
                header(header::CACHE_CONTROL, HeaderValue::from_static("no-cache"));
                header(header::CONNECTION, HeaderValue::from_static("keep-alive"));
                header(HeaderName::from_static("x-accel-buffering"), HeaderValue::from_static("no"));
                sse(body);
            }
        },
    }
}

/// Encodes a Datastar element patch with missing-target handling set to ignore via `effect_html::datastar`.
///
/// # Errors
/// Returns [`HtmlError`] if SSE fields or HTML security invariants fail.
pub fn component_patch_event(
    selector: &str,
    mode: &str,
    component: &SharedHtml,
) -> Result<String, HtmlError> {
    crate::html_render::render_datastar_patch_elements_to_string(
        non_empty(selector),
        non_empty(mode),
        Some("ignore"),
        component,
    )
}

/// Encodes a Datastar signal patch event from the supplied signal JSON text via `effect_html::datastar`.
///
/// # Errors
/// Returns [`HtmlError`] if SSE field invariants fail.
pub fn signal_patch_event(signals: &str) -> Result<String, HtmlError> {
    crate::html_render::render_datastar_patch_signals_to_string(signals)
}

/// Wraps one encoded event in an SSE reply with caching and proxy buffering disabled.
pub fn event_reply<E: Send + 'static, R: Send + Sync + 'static>(event: String) -> Reply<E, R> {
    reply! {header(header::CONTENT_TYPE,HeaderValue::from_static("text/event-stream"));
    header(header::CACHE_CONTROL,HeaderValue::from_static("no-cache"));
    header(header::CONNECTION,HeaderValue::from_static("keep-alive"));
    header(HeaderName::from_static("x-accel-buffering"),HeaderValue::from_static("no"));text(event);}
}

/// Native body ownership preserves event write/flush ordering and terminal failures.
pub fn event_stream_reply<E: Send + 'static, R: Send + Sync + 'static>(
    events: Vec<String>,
) -> Reply<E, R> {
    // The reply consumes its body once, so the producer can own the original frames.
    let pending = MetadataLock::new(events);
    let body = effect_server::stream! { body |writer| {
        let events = pending.with(std::mem::take);
        let writer = writer;
        for event in events {
            if !event.is_empty() {
                effect_server::stream! { write; writer: writer, bytes: event.into(), }?;
                effect_server::stream! { flush; writer: writer, }?;
            }
        }
    }};
    reply! {header(header::CACHE_CONTROL,HeaderValue::from_static("no-cache"));
    header(header::CONNECTION,HeaderValue::from_static("keep-alive"));
    header(HeaderName::from_static("x-accel-buffering"),HeaderValue::from_static("no"));sse(body);}
}
