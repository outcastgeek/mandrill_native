//! Shared Datastar framing; all element payloads are serialized Maud components.
use effect::memory::{Buffer, BufferLease, BufferView, MemoryError, MetadataLock, SlotPool};
use effect::{Effect, Exit, NativeContext};
use effect_server::{BodyWriter, Reply, reply};
use http::{HeaderName, HeaderValue, header};
use maud::Markup;
use std::num::NonZeroUsize;
use std::sync::Arc;
/// Stream one Datastar SSE `data: <name> <line>\n` field line by line into `append`.
fn visit_field<E>(
    name: &str,
    mut remaining: &str,
    mut append: impl FnMut(&str) -> Result<(), E>,
) -> Result<(), E> {
    loop {
        let (line, separator) = remaining
            .find(['\r', '\n'])
            .map_or((remaining, ""), |end| remaining.split_at(end));
        for part in ["data: ", name, " ", line, "\n"] {
            append(part)?;
        }
        if separator.is_empty() {
            return Ok(());
        }
        let Some(rest) = separator
            .strip_prefix("\r\n")
            .or_else(|| separator.strip_prefix(['\r', '\n']))
        else {
            return Ok(());
        };
        remaining = rest;
    }
}

/// Compute the exact encoded byte length of one Datastar SSE field.
fn field_len(name: &str, value: &str) -> usize {
    let mut len = 0_usize;
    let Ok(()) = visit_field(name, value, |part| {
        len = len.saturating_add(part.len());
        Ok::<_, std::convert::Infallible>(())
    });
    len
}

/// Append one Datastar SSE field directly into an event string.
fn field(event: &mut String, name: &str, value: &str) {
    let Ok(()) = visit_field(name, value, |part| {
        event.push_str(part);
        Ok::<_, std::convert::Infallible>(())
    });
}

/// Writes a Datastar element patch into the supplied buffer and publishes its initialized view.
///
/// # Errors
/// Returns a memory error if the event exceeds the lease capacity.
pub fn component_patch_lease(
    mut output: BufferLease<'static>,
    selector: &str,
    mode: &str,
    markup: &Markup,
) -> Result<BufferView<'static>, MemoryError> {
    output.clear();
    output.extend_from_slice(b"event: datastar-patch-elements\n")?;
    {
        let mut append = |value: &str| output.extend_from_slice(value.as_bytes());
        for (name, value) in [
            ("selector", selector),
            ("mode", mode),
            ("elements", markup.0.as_str()),
        ] {
            if !value.is_empty() {
                visit_field(name, value, &mut append)?;
            }
        }
        visit_field("ifmissing", "ignore", append)?;
    }
    output.extend_from_slice(b"\n")?;
    Ok(BufferView::new(output.share()))
}

/// Writes a Datastar signal patch into the supplied buffer and publishes its initialized view.
///
/// # Errors
/// Returns a memory error if the event exceeds the lease capacity.
pub fn signal_patch_lease(
    mut output: BufferLease<'static>,
    signals: &str,
) -> Result<BufferView<'static>, MemoryError> {
    output.clear();
    output.extend_from_slice(b"event: datastar-patch-signals\n")?;
    if !signals.is_empty() {
        visit_field("signals", signals, |value| {
            output.extend_from_slice(value.as_bytes())
        })?;
    }
    output.extend_from_slice(b"\n")?;
    Ok(BufferView::new(output.share()))
}

/// Retained element and signal patch payloads paired with their frame buffer pool.
#[derive(Clone)]
struct PreparedPatches {
    /// CSS target selector for element patch events.
    selector: Arc<str>,
    /// Datastar patch mode (`inner`, `append`, etc.).
    mode: Arc<str>,
    /// Maud-rendered element payloads emitted before the final signal patch.
    components: Arc<[Markup]>,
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

/// Scope one finite sequence of Maud element patches followed by its signal patch.
pub fn prepared_event_stream<E: Send + 'static, R: Send + Sync + 'static>(
    (selector, mode, components, signals): (Arc<str>, Arc<str>, Arc<[Markup]>, Arc<str>),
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
/// Encodes a Datastar element patch with missing-target handling set to ignore.
pub fn component_patch_event(selector: &str, mode: &str, component: &Markup) -> String {
    const HEADER: &str = "event: datastar-patch-elements\n";
    let mut capacity = HEADER.len().saturating_add(1);
    if !selector.is_empty() {
        capacity = capacity.saturating_add(field_len("selector", selector));
    }
    if !mode.is_empty() {
        capacity = capacity.saturating_add(field_len("mode", mode));
    }
    if !component.0.is_empty() {
        capacity = capacity.saturating_add(field_len("elements", component.0.as_str()));
    }
    capacity = capacity.saturating_add(field_len("ifmissing", "ignore"));
    let mut event = String::with_capacity(capacity);
    event.push_str(HEADER);
    if !selector.is_empty() {
        field(&mut event, "selector", selector);
    }
    if !mode.is_empty() {
        field(&mut event, "mode", mode);
    }
    if !component.0.is_empty() {
        field(&mut event, "elements", component.0.as_str());
    }
    field(&mut event, "ifmissing", "ignore");
    event.push('\n');
    event
}
/// Encodes a Datastar signal patch event from the supplied signal text.
pub fn signal_patch_event(signals: &str) -> String {
    const HEADER: &str = "event: datastar-patch-signals\n";
    let mut capacity = HEADER.len().saturating_add(1);
    if !signals.is_empty() {
        capacity = capacity.saturating_add(field_len("signals", signals));
    }
    let mut event = String::with_capacity(capacity);
    event.push_str(HEADER);
    if !signals.is_empty() {
        field(&mut event, "signals", signals);
    }
    event.push('\n');
    event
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
