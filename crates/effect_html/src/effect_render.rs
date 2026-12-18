//! `Effect<A, E, R>` regional HTML rendering, exact-fit 2-pass allocation,
//! and pooled zero-copy [`BufferView`] pipelines.
//!
//! Every emitted byte draws exclusively from the consumer's pre-allocated regional memory
//! carried in `R` (`HasHtmlMemory`, `HasHtmlBufferPool`, or `effect::memory::HasMemoryPool`) —
//! zero global-heap `String` or `Vec` allocations and zero silent fallbacks.

use crate::elements::HtmlNode;
use crate::error::HtmlError;
use crate::sink::{HtmlMetrics, HtmlSink, SplitMetrics};
use effect::memory::{Buffer, BufferView, Bytes, HasMemoryPool, Memory, RegionId, SlotPool};
use effect::{
    Effect, effect, effect_from_result, effect_map_error, effect_try_future, memory_lease,
};
use std::sync::Arc;

/// Environment capability providing a consumer's sealed regional [`Memory`] and dedicated HTML [`RegionId`].
pub trait HasHtmlMemory {
    /// Borrow the consumer's pre-allocated regional [`Memory`] carrier.
    fn html_memory(&self) -> &Memory<'static>;

    /// Select the dedicated [`RegionId`] partition budgeted for HTML output buffers.
    fn html_region(&self) -> RegionId;
}

/// Environment capability providing a prepared [`SlotPool`] of fixed-capacity regional HTML [`Buffer`]s.
pub trait HasHtmlBufferPool {
    /// Borrow the prepared `SlotPool` of regional `Buffer<'static>` slots.
    fn html_buffer_pool(&self) -> &SlotPool<'static, Buffer<'static>>;
}

/// Default pool selector tag for environments implementing `effect::memory::HasMemoryPool<HtmlBufferPoolTag>`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct HtmlBufferPoolTag;

/// Balanced exact-fit `(prefix, suffix)` regional buffers produced around one `stream_outlet()`.
pub struct SplitBuffers {
    /// Balanced HTML bytes emitted strictly before `stream_outlet()`.
    pub prefix: Buffer<'static>,
    /// Balanced closing HTML bytes emitted strictly after `stream_outlet()`.
    pub suffix: Buffer<'static>,
}

/// Zero-copy pooled `(prefix, suffix)` [`BufferView`] pair produced around one `stream_outlet()`.
pub struct SplitHtml {
    /// Immutable zero-copy regional view of HTML bytes emitted before `stream_outlet()`.
    pub prefix: BufferView<'static>,
    /// Immutable zero-copy regional view of balanced closing tags emitted after `stream_outlet()`.
    pub suffix: BufferView<'static>,
}

impl SplitHtml {
    /// Fallibly retain another handle to both regional views without copying bytes.
    ///
    /// # Errors
    /// Returns [`effect::memory::MemoryError::OwnerLimit`] if either view's owner limit is reached.
    pub fn try_clone(&self) -> Result<Self, effect::memory::MemoryError> {
        Ok(Self {
            prefix: self.prefix.try_clone()?,
            suffix: self.suffix.try_clone()?,
        })
    }
}

/// Measure exact UTF-8 byte length of `node` while validating all HTML5 security invariants up to `max_bytes`.
///
/// Accepts either an owned `html! { ... }` node or a borrowed `&node`.
///
/// # Errors
/// Returns the first sticky [`HtmlError`] (security violation or [`HtmlError::BudgetExceeded`]).
pub fn measure(node: impl HtmlNode, max_bytes: Bytes) -> Result<HtmlMetrics, HtmlError> {
    measure_html(&node, max_bytes)
}

/// Render `node` directly into a caller-supplied regional [`Buffer`] (capped at `buffer.capacity()`).
///
/// Accepts either an owned `html! { ... }` node or a borrowed `&node`. Clears `buffer` first and
/// rolls back cleanly on error so partial HTML never escapes.
///
/// # Errors
/// Returns the first sticky [`HtmlError`] recorded during emission.
pub fn render_into(
    node: impl HtmlNode,
    buffer: &mut Buffer<'static>,
) -> Result<HtmlMetrics, HtmlError> {
    render_into_buffer(&node, buffer)
}

/// Measure exact UTF-8 byte length of `node` while validating all HTML5 security invariants up to `max_bytes`.
///
/// # Errors
/// Returns the first sticky [`HtmlError`] (security violation or [`HtmlError::BudgetExceeded`]).
pub fn measure_html(node: &impl HtmlNode, max_bytes: Bytes) -> Result<HtmlMetrics, HtmlError> {
    let mut sink = HtmlSink::measuring(max_bytes);
    node.render_into(&mut sink);
    sink.finish()
}

/// Measure exact `(prefix, suffix)` byte lengths around one `stream_outlet()` up to explicit caps.
///
/// # Errors
/// Returns [`HtmlError::StreamOutletCount`] if `outlet_count != 1`, or any security/budget refusal.
pub fn measure_split_html(
    node: &impl HtmlNode,
    max_prefix_bytes: Bytes,
    max_suffix_bytes: Bytes,
) -> Result<SplitMetrics, HtmlError> {
    let mut sink = HtmlSink::measuring_split(max_prefix_bytes, max_suffix_bytes);
    node.render_into(&mut sink);
    sink.finish_split()
}

/// Render `node` directly into a caller-supplied regional [`Buffer`] (capped at `buffer.capacity()`).
///
/// Clears `buffer` first; on error, leaves `buffer` cleared so partial HTML never escapes.
///
/// # Errors
/// Returns the first sticky [`HtmlError`] recorded during emission.
pub fn render_into_buffer(
    node: &impl HtmlNode,
    buffer: &mut Buffer<'static>,
) -> Result<HtmlMetrics, HtmlError> {
    buffer.clear();
    let mut sink = HtmlSink::writing(buffer);
    node.render_into(&mut sink);
    match sink.finish() {
        Ok(metrics) => Ok(metrics),
        Err(err) => {
            buffer.clear();
            Err(err)
        }
    }
}

/// Render `node` directly into `buffer` with an explicit byte cap `max_bytes`.
///
/// # Errors
/// Returns the first sticky [`HtmlError`] recorded during emission (and clears `buffer`).
pub fn render_into_buffer_capped(
    node: &impl HtmlNode,
    buffer: &mut Buffer<'static>,
    max_bytes: Bytes,
) -> Result<HtmlMetrics, HtmlError> {
    buffer.clear();
    let mut sink = HtmlSink::writing_capped(buffer, max_bytes);
    node.render_into(&mut sink);
    match sink.finish() {
        Ok(metrics) => Ok(metrics),
        Err(err) => {
            buffer.clear();
            Err(err)
        }
    }
}

/// Two-pass exact-fit regional render: measures exact bytes under `max_bytes`, allocates ONE
/// exact-fit regional [`Buffer`] from `(memory, region)`, and renders directly into it.
///
/// Accepts either an owned `html! { ... }` node or a borrowed `&node`.
///
/// # Errors
/// Returns any HTML security/budget refusal or `effect::memory::MemoryError` (never falls back to heap).
pub fn render_to_buffer(
    memory: &Memory<'static>,
    region: RegionId,
    node: impl HtmlNode,
    max_bytes: Bytes,
) -> Result<Buffer<'static>, HtmlError> {
    let metrics = measure_html(&node, max_bytes)?;
    let mut buffer = memory.buffer(region, metrics.bytes)?;
    let mut sink = HtmlSink::writing_capped(&mut buffer, metrics.bytes);
    node.render_into(&mut sink);
    sink.finish()?;
    Ok(buffer)
}

/// Two-pass exact-fit balanced split render around a single `stream_outlet()`.
///
/// Validates `outlet_count == 1`, all security invariants, and both caps BEFORE allocating buffers.
///
/// # Errors
/// Returns [`HtmlError::StreamOutletCount`], security/budget refusal, or regional memory refusal.
pub fn render_split_to_buffers(
    memory: &Memory<'static>,
    region: RegionId,
    node: &impl HtmlNode,
    max_prefix_bytes: Bytes,
    max_suffix_bytes: Bytes,
) -> Result<SplitBuffers, HtmlError> {
    let metrics = measure_split_html(node, max_prefix_bytes, max_suffix_bytes)?;
    let mut prefix = memory.buffer(region, metrics.prefix_bytes)?;
    let mut suffix = memory.buffer(region, metrics.suffix_bytes)?;
    let mut sink = HtmlSink::writing_split(
        &mut prefix,
        &mut suffix,
        metrics.prefix_bytes,
        metrics.suffix_bytes,
    );
    node.render_into(&mut sink);
    sink.finish_split()?;
    Ok(SplitBuffers { prefix, suffix })
}

/// One-pass pooled render checking out one regional [`Buffer`] lease from `pool` and returning
/// a zero-copy immutable [`BufferView<'static>`].
///
/// # Errors
/// Returns [`HtmlError::Memory`] if no slot is available, or any security/budget refusal.
pub fn render_into_pooled_lease(
    pool: &SlotPool<'static, Buffer<'static>>,
    node: &impl HtmlNode,
) -> Result<BufferView<'static>, HtmlError> {
    let mut lease = pool.try_checkout()?;
    render_into_buffer(node, &mut lease)?;
    Ok(BufferView::new(lease.share()))
}

/// One-pass pooled split render checking out two regional [`Buffer`] leases from `pool` around
/// one `stream_outlet()` and returning a zero-copy [`SplitHtml`] pair.
///
/// # Errors
/// Returns [`HtmlError::StreamOutletCount`] if `outlet_count != 1`, security/budget refusal,
/// or [`HtmlError::Memory`] if fewer than two pool slots are available.
pub fn render_split_into_pooled_leases(
    pool: &SlotPool<'static, Buffer<'static>>,
    node: &impl HtmlNode,
    max_prefix_bytes: Bytes,
    max_suffix_bytes: Bytes,
) -> Result<SplitHtml, HtmlError> {
    let mut prefix_lease = pool.try_checkout()?;
    let mut suffix_lease = pool.try_checkout()?;
    prefix_lease.clear();
    suffix_lease.clear();
    let mut sink = HtmlSink::writing_split(
        &mut prefix_lease,
        &mut suffix_lease,
        max_prefix_bytes,
        max_suffix_bytes,
    );
    node.render_into(&mut sink);
    sink.finish_split()?;
    Ok(SplitHtml {
        prefix: BufferView::new(prefix_lease.share()),
        suffix: BufferView::new(suffix_lease.share()),
    })
}

/// Lazy `Effect<Buffer<'static>, E, R>` performing 2-pass exact-fit rendering into `R`'s regional [`Memory`].
pub fn render_buffer_effect<N, E, R, F>(
    node: N,
    max_bytes: Bytes,
    on_error: F,
) -> Effect<Buffer<'static>, E, R>
where
    N: HtmlNode + Send + Sync + 'static,
    E: Send + 'static,
    R: HasHtmlMemory + Send + Sync + 'static,
    F: Fn(HtmlError) -> E + Send + Sync + 'static,
{
    effect_try_future! {
        with_env;
        body: move |env: Arc<R>, _cancel| {
            let result = render_to_buffer(env.html_memory(), env.html_region(), &node, max_bytes);
            async move { result }
        },
        on_error: on_error,
    }
}

/// Lazy `Effect<Buffer<'static>, E, R>` building a node from `&R` and performing 2-pass exact-fit rendering.
pub fn render_buffer_with_effect<M, N, E, R, F>(
    make_node: M,
    max_bytes: Bytes,
    on_error: F,
) -> Effect<Buffer<'static>, E, R>
where
    M: Fn(&R) -> N + Send + Sync + 'static,
    N: HtmlNode,
    E: Send + 'static,
    R: HasHtmlMemory + Send + Sync + 'static,
    F: Fn(HtmlError) -> E + Send + Sync + 'static,
{
    effect_try_future! {
        with_env;
        body: move |env: Arc<R>, _cancel| {
            let node = make_node(env.as_ref());
            let result = render_to_buffer(env.html_memory(), env.html_region(), &node, max_bytes);
            async move { result }
        },
        on_error: on_error,
    }
}

/// Lazy `Effect<SplitBuffers, E, R>` performing 2-pass exact-fit balanced split rendering in `R`.
pub fn render_split_buffers_effect<N, E, R, F>(
    node: N,
    max_prefix_bytes: Bytes,
    max_suffix_bytes: Bytes,
    on_error: F,
) -> Effect<SplitBuffers, E, R>
where
    N: HtmlNode + Send + Sync + 'static,
    E: Send + 'static,
    R: HasHtmlMemory + Send + Sync + 'static,
    F: Fn(HtmlError) -> E + Send + Sync + 'static,
{
    effect_try_future! {
        with_env;
        body: move |env: Arc<R>, _cancel| {
            let result = render_split_to_buffers(
                env.html_memory(),
                env.html_region(),
                &node,
                max_prefix_bytes,
                max_suffix_bytes,
            );
            async move { result }
        },
        on_error: on_error,
    }
}

/// Lazy `Effect<BufferView<'static>, E, R>` rendering `node` into a pooled regional buffer from [`HasHtmlBufferPool`].
pub fn render_pooled_lease_effect<N, E, R, F>(
    node: N,
    on_error: F,
) -> Effect<BufferView<'static>, E, R>
where
    N: HtmlNode + Send + Sync + 'static,
    E: Send + 'static,
    R: HasHtmlBufferPool + Send + Sync + 'static,
    F: Fn(HtmlError) -> E + Send + Sync + 'static,
{
    effect_try_future! {
        with_env;
        body: move |env: Arc<R>, _cancel| {
            let result = render_into_pooled_lease(env.html_buffer_pool(), &node);
            async move { result }
        },
        on_error: on_error,
    }
}

/// Lazy `Effect<BufferView<'static>, E, R>` building a node from `&R` and rendering into a pooled regional lease.
pub fn render_pooled_with_effect<M, N, E, R, F>(
    make_node: M,
    on_error: F,
) -> Effect<BufferView<'static>, E, R>
where
    M: Fn(&R) -> N + Send + Sync + 'static,
    N: HtmlNode,
    E: Send + 'static,
    R: HasHtmlBufferPool + Send + Sync + 'static,
    F: Fn(HtmlError) -> E + Send + Sync + 'static,
{
    effect_try_future! {
        with_env;
        body: move |env: Arc<R>, _cancel| {
            let node = make_node(env.as_ref());
            let result = render_into_pooled_lease(env.html_buffer_pool(), &node);
            async move { result }
        },
        on_error: on_error,
    }
}

/// Lazy `Effect<SplitHtml, E, R>` performing single-tree balanced split rendering using two pooled leases.
pub fn render_split_pooled_effect<N, E, R, F>(
    node: N,
    max_prefix_bytes: Bytes,
    max_suffix_bytes: Bytes,
    on_error: F,
) -> Effect<SplitHtml, E, R>
where
    N: HtmlNode + Send + Sync + 'static,
    E: Send + 'static,
    R: HasHtmlBufferPool + Send + Sync + 'static,
    F: Fn(HtmlError) -> E + Send + Sync + 'static,
{
    effect_try_future! {
        with_env;
        body: move |env: Arc<R>, _cancel| {
            let result = render_split_into_pooled_leases(
                env.html_buffer_pool(),
                &node,
                max_prefix_bytes,
                max_suffix_bytes,
            );
            async move { result }
        },
        on_error: on_error,
    }
}

/// Lazy `Effect<BufferView<'static>, E, R>` rendering `node` into a pool selected via `effect::memory::HasMemoryPool<P>`
/// using the workspace [`effect::memory_lease!`] macro directly.
pub fn render_memory_pool_lease_effect<P, N, E, R, F>(
    pool_tag: P,
    node: N,
    on_error: F,
) -> Effect<BufferView<'static>, E, R>
where
    P: Send + Sync + 'static,
    N: HtmlNode + Send + Sync + 'static,
    E: Send + 'static,
    R: HasMemoryPool<P, Value = Buffer<'static>> + Send + Sync + 'static,
    F: Fn(HtmlError) -> E + Send + Sync + 'static,
{
    let checked_out: Effect<effect::memory::BufferLease<'static>, HtmlError, R> = memory_lease! {
        pool: pool_tag,
        on_error: HtmlError::Memory,
    };
    let rendered = effect! {
        bind;
        program: checked_out,
        body: move |mut lease| {
            let result = render_into_buffer(&node, &mut lease)
                .map(|_| BufferView::new(lease.share()));
            effect_from_result! { once; result: result, }
        },
    };
    effect_map_error! {
        program: rendered,
        map: on_error,
    }
}
