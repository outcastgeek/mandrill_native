//! Datastar v1 Server-Sent Events rendered strictly into regional `R` buffers.
//!
//! Designed to run directly inside `effect_server`'s own `reply! { sse(stream! { body |writer| { ... } }) }`
//! and `stream! { source: ..., writer: ... }` — ZERO reinvented SSE macro DSL, ZERO intermediate
//! `String` allocations, and typed `serde::Serialize` signal payloads.

use crate::elements::HtmlNode;
use crate::error::HtmlError;
use crate::runtime::HasHtmlRuntime;
use crate::security::is_valid_sse_single_line;
use crate::sink::{HtmlSink, SsePrefixMode};
use effect::memory::{Buffer, BufferView, Bytes, Memory, RegionId, SlotPool};
use effect::{Effect, Exit, effect, effect_future};
use effect_server::{BodyWriter, stream as server_stream};
use serde::Serialize;
use std::borrow::Cow;
use std::io;
use std::sync::Arc;

/// Typed Datastar v1 DOM patch mode (`data: mode <mode>`).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum DatastarPatchMode {
    /// Morph outer HTML (`outer`, Datastar default).
    #[default]
    Outer,
    /// Morph inner HTML (`inner`).
    Inner,
    /// Replace target element (`replace`).
    Replace,
    /// Prepend inside target element (`prepend`).
    Prepend,
    /// Append inside target element (`append`).
    Append,
    /// Insert before target element (`before`).
    Before,
    /// Insert after target element (`after`).
    After,
    /// Remove target element (`remove`).
    Remove,
}

impl DatastarPatchMode {
    /// Canonical Datastar v1 protocol string.
    #[must_use]
    #[inline]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Outer => "outer",
            Self::Inner => "inner",
            Self::Replace => "replace",
            Self::Prepend => "prepend",
            Self::Append => "append",
            Self::Before => "before",
            Self::After => "after",
            Self::Remove => "remove",
        }
    }

    /// Parse a Datastar v1 patch mode token (`"outer"`, `"inner"`, `"replace"`, `"prepend"`,
    /// `"append"`, `"before"`, `"after"`, `"remove"`).
    #[must_use]
    pub fn parse(raw: &str) -> Option<Self> {
        match raw.trim() {
            "outer" => Some(Self::Outer),
            "inner" => Some(Self::Inner),
            "replace" => Some(Self::Replace),
            "prepend" => Some(Self::Prepend),
            "append" => Some(Self::Append),
            "before" => Some(Self::Before),
            "after" => Some(Self::After),
            "remove" => Some(Self::Remove),
            _ => None,
        }
    }
}

/// Zero-allocation optional SSE field argument accepting `&'static str`, `Option<&'static str>`,
/// `String`, `Option<String>`, or `Cow<'static, str>`.
pub trait SseFieldArg {
    /// Convert into an optional `Cow<'static, str>` (zero allocation for `&'static str` and owned `String`).
    fn into_sse_field(self) -> Option<Cow<'static, str>>;
}

impl SseFieldArg for &'static str {
    #[inline]
    fn into_sse_field(self) -> Option<Cow<'static, str>> {
        Some(Cow::Borrowed(self))
    }
}

impl SseFieldArg for Option<&'static str> {
    #[inline]
    fn into_sse_field(self) -> Option<Cow<'static, str>> {
        self.map(Cow::Borrowed)
    }
}

impl SseFieldArg for String {
    #[inline]
    fn into_sse_field(self) -> Option<Cow<'static, str>> {
        Some(Cow::Owned(self))
    }
}

impl SseFieldArg for Option<String> {
    #[inline]
    fn into_sse_field(self) -> Option<Cow<'static, str>> {
        self.map(Cow::Owned)
    }
}

impl SseFieldArg for Cow<'static, str> {
    #[inline]
    fn into_sse_field(self) -> Option<Cow<'static, str>> {
        Some(self)
    }
}

impl SseFieldArg for Option<Cow<'static, str>> {
    #[inline]
    fn into_sse_field(self) -> Option<Cow<'static, str>> {
        self
    }
}

/// Zero-allocation `std::io::Write` adapter routing `serde_json` bytes directly into an [`HtmlSink`]
/// configured with [`SsePrefixMode::Signals`].
struct SseSignalsJsonWriter<'writer, 'sink> {
    sink: &'writer mut HtmlSink<'sink>,
}

impl io::Write for SseSignalsJsonWriter<'_, '_> {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        if self.sink.has_error() {
            return Err(io::Error::other("sse sink failed"));
        }
        self.sink.write_raw_bytes(buf);
        if self.sink.has_error() {
            Err(io::Error::other("sse sink write failed"))
        } else {
            Ok(buf.len())
        }
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

/// Validate an optional single-line SSE control field (`selector`, `event_id`).
fn validate_opt_sse_line(value: Option<&str>) -> Result<(), HtmlError> {
    if let Some(v) = value
        && !is_valid_sse_single_line(v.as_bytes())
    {
        return Err(HtmlError::InvalidSseField);
    }
    Ok(())
}

/// Emit a complete `datastar-patch-elements` SSE frame directly into `sink`.
pub fn emit_datastar_patch_elements<N: HtmlNode>(
    sink: &mut HtmlSink<'_>,
    selector: Option<&str>,
    mode: DatastarPatchMode,
    use_view_transition: bool,
    event_id: Option<&str>,
    node: &N,
) {
    if validate_opt_sse_line(selector).is_err() || validate_opt_sse_line(event_id).is_err() {
        sink.record_error(HtmlError::InvalidSseField);
        return;
    }
    sink.write_static("event: datastar-patch-elements\n");
    if let Some(id) = event_id {
        sink.write_static("id: ");
        sink.write_raw_bytes(id.as_bytes());
        sink.write_raw_byte(b'\n');
    }
    if let Some(sel) = selector {
        sink.write_static("data: selector ");
        sink.write_raw_bytes(sel.as_bytes());
        sink.write_raw_byte(b'\n');
    }
    if mode != DatastarPatchMode::Outer {
        sink.write_static("data: mode ");
        sink.write_static(mode.as_str());
        sink.write_raw_byte(b'\n');
    }
    if use_view_transition {
        sink.write_static("data: useViewTransition true\n");
    }
    sink.write_static("data: elements ");
    sink.set_sse_prefix_mode(SsePrefixMode::Elements);
    node.render_into(sink);
    sink.set_sse_prefix_mode(SsePrefixMode::None);
    sink.write_static("\n\n");
}

/// Emit a `datastar-patch-elements` SSE frame with an explicit `mode` token and optional
/// `data: ifmissing <policy>` directive directly into `sink`.
pub fn emit_datastar_patch_elements_with_missing<N: HtmlNode>(
    sink: &mut HtmlSink<'_>,
    selector: Option<&str>,
    mode: Option<&str>,
    if_missing: Option<&str>,
    event_id: Option<&str>,
    node: &N,
) {
    if validate_opt_sse_line(selector).is_err()
        || validate_opt_sse_line(mode).is_err()
        || validate_opt_sse_line(if_missing).is_err()
        || validate_opt_sse_line(event_id).is_err()
    {
        sink.record_error(HtmlError::InvalidSseField);
        return;
    }
    sink.write_static("event: datastar-patch-elements\n");
    if let Some(id) = event_id.filter(|v| !v.is_empty()) {
        sink.write_static("id: ");
        sink.write_raw_bytes(id.as_bytes());
        sink.write_raw_byte(b'\n');
    }
    if let Some(sel) = selector.filter(|v| !v.is_empty()) {
        sink.write_static("data: selector ");
        sink.write_raw_bytes(sel.as_bytes());
        sink.write_raw_byte(b'\n');
    }
    if let Some(m) = mode.filter(|v| !v.is_empty()) {
        sink.write_static("data: mode ");
        sink.write_raw_bytes(m.as_bytes());
        sink.write_raw_byte(b'\n');
    }
    let before_elements = sink.checkpoint();
    sink.write_static("data: elements ");
    let after_prefix = sink.checkpoint();
    sink.set_sse_prefix_mode(SsePrefixMode::Elements);
    node.render_into(sink);
    sink.set_sse_prefix_mode(SsePrefixMode::None);
    if sink.checkpoint() == after_prefix {
        sink.rollback(before_elements);
    } else {
        sink.write_raw_byte(b'\n');
    }
    if let Some(policy) = if_missing.filter(|v| !v.is_empty()) {
        sink.write_static("data: ifmissing ");
        sink.write_raw_bytes(policy.as_bytes());
        sink.write_raw_byte(b'\n');
    }
    sink.write_raw_byte(b'\n');
}

/// Emit a `datastar-patch-signals` SSE frame from an already JSON-encoded signals string directly into `sink`.
pub fn emit_datastar_patch_raw_signals(
    sink: &mut HtmlSink<'_>,
    encoded_signals_json: &str,
    only_if_missing: bool,
    event_id: Option<&str>,
) {
    if validate_opt_sse_line(event_id).is_err() {
        sink.record_error(HtmlError::InvalidSseField);
        return;
    }
    sink.write_static("event: datastar-patch-signals\n");
    if let Some(id) = event_id.filter(|v| !v.is_empty()) {
        sink.write_static("id: ");
        sink.write_raw_bytes(id.as_bytes());
        sink.write_raw_byte(b'\n');
    }
    if only_if_missing {
        sink.write_static("data: onlyIfMissing true\n");
    }
    if !encoded_signals_json.is_empty() {
        sink.write_static("data: signals ");
        sink.set_sse_prefix_mode(SsePrefixMode::Signals);
        sink.write_raw_bytes(encoded_signals_json.as_bytes());
        sink.set_sse_prefix_mode(SsePrefixMode::None);
        sink.write_raw_byte(b'\n');
    }
    sink.write_raw_byte(b'\n');
}

/// Write a `datastar-patch-elements` SSE frame directly into a caller-supplied regional [`Buffer`].
///
/// # Errors
/// Returns [`HtmlError`] on invalid SSE fields, HTML security refusal, or regional buffer exhaustion.
pub fn write_patch_elements_into_buffer<N: HtmlNode>(
    buffer: &mut Buffer<'static>,
    selector: Option<&str>,
    mode: Option<&str>,
    if_missing: Option<&str>,
    node: &N,
) -> Result<(), HtmlError> {
    let mut sink = HtmlSink::writing(buffer);
    emit_datastar_patch_elements_with_missing(&mut sink, selector, mode, if_missing, None, node);
    sink.finish().map(|_| ())
}

/// Write a `datastar-patch-signals` SSE frame from pre-encoded signal JSON into a regional [`Buffer`].
///
/// # Errors
/// Returns [`HtmlError`] on regional buffer exhaustion or invalid SSE fields.
pub fn write_patch_raw_signals_into_buffer(
    buffer: &mut Buffer<'static>,
    encoded_signals_json: &str,
) -> Result<(), HtmlError> {
    let mut sink = HtmlSink::writing(buffer);
    emit_datastar_patch_raw_signals(&mut sink, encoded_signals_json, false, None);
    sink.finish().map(|_| ())
}

/// Emit a complete `datastar-patch-signals` SSE frame from any `serde::Serialize` value directly into `sink`.
pub fn emit_datastar_patch_signals<T: Serialize>(
    sink: &mut HtmlSink<'_>,
    signals: &T,
    only_if_missing: bool,
    event_id: Option<&str>,
) {
    if validate_opt_sse_line(event_id).is_err() {
        sink.record_error(HtmlError::InvalidSseField);
        return;
    }
    sink.write_static("event: datastar-patch-signals\n");
    if let Some(id) = event_id {
        sink.write_static("id: ");
        sink.write_raw_bytes(id.as_bytes());
        sink.write_raw_byte(b'\n');
    }
    if only_if_missing {
        sink.write_static("data: onlyIfMissing true\n");
    }
    sink.write_static("data: signals ");
    sink.set_sse_prefix_mode(SsePrefixMode::Signals);
    let mut writer = SseSignalsJsonWriter { sink };
    let res = serde_json::to_writer(&mut writer, signals);
    sink.set_sse_prefix_mode(SsePrefixMode::None);
    if res.is_err() && !sink.has_error() {
        sink.record_error(HtmlError::ScriptJson {
            message: "datastar signal serialization failed",
        });
        return;
    }
    sink.write_static("\n\n");
}

/// Emit a complete `datastar-patch-elements` removal SSE frame (`mode remove` + `selector`) into `sink`.
pub fn emit_datastar_remove_elements(
    sink: &mut HtmlSink<'_>,
    selector: &str,
    event_id: Option<&str>,
) {
    if selector.is_empty()
        || !is_valid_sse_single_line(selector.as_bytes())
        || validate_opt_sse_line(event_id).is_err()
    {
        sink.record_error(HtmlError::InvalidSseField);
        return;
    }
    sink.write_static("event: datastar-patch-elements\n");
    if let Some(id) = event_id {
        sink.write_static("id: ");
        sink.write_raw_bytes(id.as_bytes());
        sink.write_raw_byte(b'\n');
    }
    sink.write_static("data: mode remove\n");
    sink.write_static("data: selector ");
    sink.write_raw_bytes(selector.as_bytes());
    sink.write_static("\n\n");
}

/// Render a `datastar-patch-elements` frame into a pooled regional [`BufferView<'static>`].
///
/// # Errors
/// Returns [`HtmlError`] on invalid SSE fields, HTML security refusal, budget overflow, or pool exhaustion.
pub fn datastar_patch_elements_lease<N: HtmlNode>(
    pool: &SlotPool<'static, Buffer<'static>>,
    selector: Option<&str>,
    mode: DatastarPatchMode,
    use_view_transition: bool,
    event_id: Option<&str>,
    node: &N,
    max_frame_bytes: Bytes,
) -> Result<BufferView<'static>, HtmlError> {
    let mut lease = pool.try_checkout()?;
    lease.clear();
    let mut sink = HtmlSink::writing_capped(&mut lease, max_frame_bytes);
    emit_datastar_patch_elements(&mut sink, selector, mode, use_view_transition, event_id, node);
    sink.finish()?;
    Ok(BufferView::new(lease.share()))
}

/// Options controlling a `datastar-patch-elements` SSE frame.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct DatastarElementsOptions<'a> {
    /// Optional CSS selector targeting the DOM node to patch.
    pub selector: Option<&'a str>,
    /// Datastar patch mode (`Outer` by default).
    pub mode: DatastarPatchMode,
    /// Whether to set `data: useViewTransition true`.
    pub use_view_transition: bool,
    /// Optional single-line SSE `id:` field.
    pub event_id: Option<&'a str>,
}

/// Render a `datastar-patch-elements` frame into an exact-fit regional [`Buffer<'static>`].
///
/// # Errors
/// Returns [`HtmlError`] on invalid SSE fields, security refusal, budget overflow, or memory refusal.
pub fn datastar_patch_elements_buffer<N: HtmlNode>(
    memory: &Memory<'static>,
    region: RegionId,
    options: DatastarElementsOptions<'_>,
    node: &N,
    max_frame_bytes: Bytes,
) -> Result<Buffer<'static>, HtmlError> {
    let mut measure = HtmlSink::measuring(max_frame_bytes);
    emit_datastar_patch_elements(
        &mut measure,
        options.selector,
        options.mode,
        options.use_view_transition,
        options.event_id,
        node,
    );
    let metrics = measure.finish()?;
    let mut buf = memory.buffer(region, metrics.bytes)?;
    let mut sink = HtmlSink::writing_capped(&mut buf, metrics.bytes);
    emit_datastar_patch_elements(
        &mut sink,
        options.selector,
        options.mode,
        options.use_view_transition,
        options.event_id,
        node,
    );
    sink.finish()?;
    Ok(buf)
}

/// Render a `datastar-patch-signals` frame from a typed `Serialize` payload into a pooled [`BufferView<'static>`].
///
/// # Errors
/// Returns [`HtmlError`] on invalid event ID, serialization failure, budget overflow, or pool exhaustion.
pub fn datastar_patch_signals_lease<T: Serialize>(
    pool: &SlotPool<'static, Buffer<'static>>,
    signals: &T,
    only_if_missing: bool,
    event_id: Option<&str>,
    max_frame_bytes: Bytes,
) -> Result<BufferView<'static>, HtmlError> {
    let mut lease = pool.try_checkout()?;
    lease.clear();
    let mut sink = HtmlSink::writing_capped(&mut lease, max_frame_bytes);
    emit_datastar_patch_signals(&mut sink, signals, only_if_missing, event_id);
    sink.finish()?;
    Ok(BufferView::new(lease.share()))
}

/// Render a `datastar-patch-signals` frame into an exact-fit regional [`Buffer<'static>`].
///
/// # Errors
/// Returns [`HtmlError`] on invalid event ID, serialization failure, budget overflow, or memory refusal.
pub fn datastar_patch_signals_buffer<T: Serialize>(
    memory: &Memory<'static>,
    region: RegionId,
    signals: &T,
    only_if_missing: bool,
    event_id: Option<&str>,
    max_frame_bytes: Bytes,
) -> Result<Buffer<'static>, HtmlError> {
    let mut measure = HtmlSink::measuring(max_frame_bytes);
    emit_datastar_patch_signals(&mut measure, signals, only_if_missing, event_id);
    let metrics = measure.finish()?;
    let mut buf = memory.buffer(region, metrics.bytes)?;
    let mut sink = HtmlSink::writing_capped(&mut buf, metrics.bytes);
    emit_datastar_patch_signals(&mut sink, signals, only_if_missing, event_id);
    sink.finish()?;
    Ok(buf)
}

/// Render a Datastar element-removal frame into a pooled [`BufferView<'static>`].
///
/// # Errors
/// Returns [`HtmlError`] on empty/invalid SSE fields, budget overflow, or pool exhaustion.
pub fn datastar_remove_elements_lease(
    pool: &SlotPool<'static, Buffer<'static>>,
    selector: &str,
    event_id: Option<&str>,
    max_frame_bytes: Bytes,
) -> Result<BufferView<'static>, HtmlError> {
    let mut lease = pool.try_checkout()?;
    lease.clear();
    let mut sink = HtmlSink::writing_capped(&mut lease, max_frame_bytes);
    emit_datastar_remove_elements(&mut sink, selector, event_id);
    sink.finish()?;
    Ok(BufferView::new(lease.share()))
}

/// Ergonomic Datastar v1 SSE adapter wrapping `effect_server::BodyWriter` directly inside
/// `reply! { sse(stream! { body |writer| { ... } }) }` and `stream! { source: ..., writer: ... }`.
///
/// Pulls regional chunk buffers and the default `max_sse_frame_bytes` budget directly from
/// `R: HasHtmlRuntime<E>` with zero custom SSE macro DSL or `seq(...)` chains.
pub struct DatastarSse<E: Send + 'static, R: Send + Sync + 'static> {
    writer: BodyWriter<E, R>,
    on_error: Arc<dyn Fn(HtmlError) -> E + Send + Sync>,
    max_frame_bytes: Option<Bytes>,
    use_view_transition: bool,
}

impl<E: Send + 'static, R: Send + Sync + 'static> Clone for DatastarSse<E, R> {
    fn clone(&self) -> Self {
        Self {
            writer: self.writer.clone(),
            on_error: self.on_error.clone(),
            max_frame_bytes: self.max_frame_bytes,
            use_view_transition: self.use_view_transition,
        }
    }
}

impl<E: From<HtmlError> + Send + 'static, R: HasHtmlRuntime<E> + Send + Sync + 'static>
    DatastarSse<E, R>
{
    /// Wrap an `effect_server::BodyWriter` using `E: From<HtmlError>` and `HtmlRuntimeConfig.max_sse_frame_bytes`.
    #[must_use]
    pub fn new(writer: BodyWriter<E, R>) -> Self {
        Self::with_error(writer, E::from)
    }
}

impl<E: Send + 'static, R: HasHtmlRuntime<E> + Send + Sync + 'static> DatastarSse<E, R> {
    /// Wrap an `effect_server::BodyWriter` with an explicit `HtmlError -> E` error mapper.
    #[must_use]
    pub fn with_error(
        writer: BodyWriter<E, R>,
        on_error: impl Fn(HtmlError) -> E + Send + Sync + 'static,
    ) -> Self {
        Self {
            writer,
            on_error: Arc::new(on_error),
            max_frame_bytes: None,
            use_view_transition: false,
        }
    }

    /// Override the per-frame byte cap for frames emitted through this handle (defaults to
    /// `HtmlRuntimeConfig.max_sse_frame_bytes`).
    #[must_use]
    #[inline]
    pub const fn with_max_bytes(mut self, max_frame_bytes: Bytes) -> Self {
        self.max_frame_bytes = Some(max_frame_bytes);
        self
    }

    /// Enable or disable `data: useViewTransition true` on `patch_elements` frames.
    #[must_use]
    #[inline]
    pub const fn with_view_transition(mut self, enabled: bool) -> Self {
        self.use_view_transition = enabled;
        self
    }

    /// Emit and transfer one `datastar-patch-elements` SSE frame zero-copy through `BodyWriter`.
    pub fn patch_elements<N: HtmlNode + Send + Sync + 'static>(
        &self,
        selector: impl SseFieldArg,
        mode: DatastarPatchMode,
        event_id: impl SseFieldArg,
        node: N,
    ) -> Effect<(), E, R> {
        let writer = self.writer.clone();
        let on_error = self.on_error.clone();
        let max_override = self.max_frame_bytes;
        let use_vt = self.use_view_transition;
        let selector = Arc::new(selector.into_sse_field());
        let event_id = Arc::new(event_id.into_sse_field());
        let node = Arc::new(node);
        effect_future! {
            exit_with_context;
            body: move |env: Arc<R>, context| {
                let writer = writer.clone();
                let on_error = on_error.clone();
                let selector = selector.clone();
                let event_id = event_id.clone();
                let node = node.clone();
                async move {
                    let rt = env.html_runtime();
                    let cap = max_override
                        .unwrap_or_else(|| Bytes::new(rt.config().max_sse_frame_bytes.get()));
                    let view = match datastar_patch_elements_lease(
                        rt.chunk_pool(),
                        selector.as_deref(),
                        mode,
                        use_vt,
                        event_id.as_deref(),
                        node.as_ref(),
                        cap,
                    ) {
                        Ok(view) => view,
                        Err(err) => return Exit::Fail(on_error(err)),
                    };
                    effect! {
                        run_in_context;
                        context: context,
                        program: server_stream! { write_lease; writer: &writer, view: view, },
                        environment: env,
                    }
                    .await
                }
            },
        }
    }

    /// Emit and transfer one `datastar-patch-signals` SSE frame from any `serde::Serialize` value.
    pub fn patch_signals<T: Serialize + Send + Sync + 'static>(
        &self,
        signals: T,
        only_if_missing: bool,
        event_id: impl SseFieldArg,
    ) -> Effect<(), E, R> {
        let writer = self.writer.clone();
        let on_error = self.on_error.clone();
        let max_override = self.max_frame_bytes;
        let event_id = Arc::new(event_id.into_sse_field());
        let signals = Arc::new(signals);
        effect_future! {
            exit_with_context;
            body: move |env: Arc<R>, context| {
                let writer = writer.clone();
                let on_error = on_error.clone();
                let event_id = event_id.clone();
                let signals = signals.clone();
                async move {
                    let rt = env.html_runtime();
                    let cap = max_override
                        .unwrap_or_else(|| Bytes::new(rt.config().max_sse_frame_bytes.get()));
                    let view = match datastar_patch_signals_lease(
                        rt.chunk_pool(),
                        signals.as_ref(),
                        only_if_missing,
                        event_id.as_deref(),
                        cap,
                    ) {
                        Ok(view) => view,
                        Err(err) => return Exit::Fail(on_error(err)),
                    };
                    effect! {
                        run_in_context;
                        context: context,
                        program: server_stream! { write_lease; writer: &writer, view: view, },
                        environment: env,
                    }
                    .await
                }
            },
        }
    }

    /// Emit and transfer one Datastar element-removal (`mode remove`) SSE frame.
    pub fn remove_elements(
        &self,
        selector: impl Into<Cow<'static, str>>,
        event_id: impl SseFieldArg,
    ) -> Effect<(), E, R> {
        let writer = self.writer.clone();
        let on_error = self.on_error.clone();
        let max_override = self.max_frame_bytes;
        let selector = Arc::new(selector.into());
        let event_id = Arc::new(event_id.into_sse_field());
        effect_future! {
            exit_with_context;
            body: move |env: Arc<R>, context| {
                let writer = writer.clone();
                let on_error = on_error.clone();
                let selector = selector.clone();
                let event_id = event_id.clone();
                async move {
                    let rt = env.html_runtime();
                    let cap = max_override
                        .unwrap_or_else(|| Bytes::new(rt.config().max_sse_frame_bytes.get()));
                    let view = match datastar_remove_elements_lease(
                        rt.chunk_pool(),
                        selector.as_ref(),
                        event_id.as_deref(),
                        cap,
                    ) {
                        Ok(view) => view,
                        Err(err) => return Exit::Fail(on_error(err)),
                    };
                    effect! {
                        run_in_context;
                        context: context,
                        program: server_stream! { write_lease; writer: &writer, view: view, },
                        environment: env,
                    }
                    .await
                }
            },
        }
    }

    /// Flush the underlying `effect_server::BodyWriter` transport boundary.
    pub fn flush(&self) -> Effect<(), E, R> {
        server_stream! { flush; writer: self.writer.clone(), }
    }
}
