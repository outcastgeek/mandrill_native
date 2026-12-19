//! Exact-sized regional HTML and Datastar rendering helpers for `effect_cms`.
//!
//! Prepared request/pool paths render directly into caller-owned `BufferLease<'static>`
//! backing via `effect_html::render_into` and `effect_html::datastar::write_patch_*` with
//! zero intermediate `String` allocation. Non-prepared convenience APIs that return owned
//! `String` or `HtmlContent` use these two-pass exact-fit regional helpers sized strictly
//! via [`effect_html::demand::HtmlRenderDemand::exact_fit`] and
//! [`effect::memory::MemoryPlan::control_layout_in`] (zero magic capacities).

use effect::memory::{Bytes, Memory, MemoryError, MemoryPlan, MemoryPolicy, Partition, RegionId};
use effect_html::datastar::{
    emit_datastar_patch_elements_with_missing, emit_datastar_patch_raw_signals,
    write_patch_elements_into_buffer, write_patch_raw_signals_into_buffer,
};
use effect_html::demand::HtmlRenderDemand;
use effect_html::sink::HtmlSink;
use effect_html::{HtmlError, HtmlNode};

/// Map an [`HtmlError`] into [`MemoryError`] for prepared regional storage boundaries.
#[must_use]
pub const fn html_error_to_memory(error: HtmlError) -> MemoryError {
    match error {
        HtmlError::Memory(memory) => memory,
        HtmlError::BudgetExceeded { requested, limit } => MemoryError::ValueTooLarge {
            requested,
            capacity: limit,
        },
        HtmlError::NullByte
        | HtmlError::InvalidTagName
        | HtmlError::InvalidAttributeName
        | HtmlError::UnsafeUrl
        | HtmlError::RawTextBreakout
        | HtmlError::ScriptJson { .. }
        | HtmlError::CommentBreakout
        | HtmlError::StreamOutletCount { .. }
        | HtmlError::InvalidSseField
        | HtmlError::Format
        | HtmlError::Localization
        | HtmlError::BoundaryFinalizationFailed => MemoryError::UnsupportedRunContract,
    }
}

/// Prepare an exact-fit sealed regional [`Memory`] for one HTML/Datastar buffer of `payload_bytes`.
fn exact_render_memory(region: RegionId, payload_bytes: Bytes) -> Result<Memory<'static>, HtmlError> {
    let demand = HtmlRenderDemand::exact_fit(payload_bytes)?;
    let probe_partitions = [Partition {
        id: region,
        capacity: demand.partition_bytes,
    }];
    let probe = MemoryPlan::new(demand.partition_bytes, &probe_partitions)?;
    let control = probe.control_layout_in::<std::alloc::System>()?;
    let align = demand
        .required_alignment
        .max(control.align())
        .max(std::mem::size_of::<usize>().saturating_mul(2));
    let aligned_start = crate::memory::align_up(control.size(), align)?;
    let lead_pad = aligned_start
        .checked_sub(control.size())
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let partition_capacity = Bytes::new(
        demand
            .partition_bytes
            .get()
            .checked_add(lead_pad)
            .ok_or(MemoryError::ArithmeticOverflow)?,
    );
    let total = Bytes::new(
        control
            .size()
            .checked_add(partition_capacity.get())
            .ok_or(MemoryError::ArithmeticOverflow)?,
    );
    let partitions = [Partition {
        id: region,
        capacity: partition_capacity,
    }];
    Ok(MemoryPlan::new(total, &partitions)?
        .alignment(align)?
        .policy(MemoryPolicy::BoundedAllocation)
        .prepare()?
        .seal())
}

/// Measure `node` and render it into an exact-fit regional buffer, returning UTF-8 HTML.
///
/// # Errors
/// Returns [`HtmlError`] if HTML validation, URL sanitization, JSON serialization, or
/// exact-fit regional allocation fails.
pub fn render_html_to_string(node: &impl HtmlNode) -> Result<String, HtmlError> {
    let metrics = effect_html::effect_render::measure_html(node, Bytes::new(usize::MAX))?;
    if metrics.bytes.get() == 0 {
        return Ok(String::new());
    }
    let region = RegionId(1);
    let memory = exact_render_memory(region, metrics.bytes)?;
    let buffer = effect_html::render_to_buffer(&memory, region, node, metrics.bytes)?;
    std::str::from_utf8(buffer.as_slice())
        .map(ToOwned::to_owned)
        .map_err(|_| HtmlError::NullByte)
}

/// Render a Datastar `datastar-patch-elements` SSE event into an exact-fit regional buffer.
///
/// # Errors
/// Returns [`HtmlError`] if SSE fields, HTML security checks, or exact-fit allocation fail.
pub fn render_datastar_patch_elements_to_string(
    selector: Option<&str>,
    mode: Option<&str>,
    if_missing: Option<&str>,
    node: &impl HtmlNode,
) -> Result<String, HtmlError> {
    let mut measure_sink = HtmlSink::measuring(Bytes::new(usize::MAX));
    emit_datastar_patch_elements_with_missing(
        &mut measure_sink,
        selector,
        mode,
        if_missing,
        None,
        node,
    );
    let metrics = measure_sink.finish()?;
    if metrics.bytes.get() == 0 {
        return Ok(String::new());
    }
    let region = RegionId(1);
    let memory = exact_render_memory(region, metrics.bytes)?;
    let mut buffer = memory.buffer(region, metrics.bytes)?;
    write_patch_elements_into_buffer(&mut buffer, selector, mode, if_missing, node)?;
    std::str::from_utf8(buffer.as_slice())
        .map(ToOwned::to_owned)
        .map_err(|_| HtmlError::NullByte)
}

/// Render a Datastar `datastar-patch-signals` SSE event into an exact-fit regional buffer.
///
/// # Errors
/// Returns [`HtmlError`] if SSE fields or exact-fit allocation fail.
pub fn render_datastar_patch_signals_to_string(
    encoded_signals_json: &str,
) -> Result<String, HtmlError> {
    let mut measure_sink = HtmlSink::measuring(Bytes::new(usize::MAX));
    emit_datastar_patch_raw_signals(&mut measure_sink, encoded_signals_json, false, None);
    let metrics = measure_sink.finish()?;
    if metrics.bytes.get() == 0 {
        return Ok(String::new());
    }
    let region = RegionId(1);
    let memory = exact_render_memory(region, metrics.bytes)?;
    let mut buffer = memory.buffer(region, metrics.bytes)?;
    write_patch_raw_signals_into_buffer(&mut buffer, encoded_signals_json)?;
    std::str::from_utf8(buffer.as_slice())
        .map(ToOwned::to_owned)
        .map_err(|_| HtmlError::NullByte)
}

/// Fail-closed HTTP 500 text reply used by infallible convenience reply wrappers when
/// `effect_html` rejects untrusted HTML or SSE input.
#[must_use]
pub fn internal_render_error_reply<E: Send + 'static, R: Send + Sync + 'static>(
    message: &'static str,
) -> effect_server::Reply<E, R> {
    effect_server::BodyStatus::new(http::StatusCode::INTERNAL_SERVER_ERROR).map_or_else(
        |_| effect_server::reply! { empty(); },
        |status| {
            effect_server::reply! {
                status(status);
                text(message.to_owned());
            }
        },
    )
}
