//! Search replacement and ordered pagination patches over the native reply body.
use crate::rendering::{
    PaginationError,
    datastar::{component_patch_event, event_stream_reply, signal_patch_event},
};
use crate::{
    commands::InputBytes,
    definitions::{Registry, ResourceKind},
    routing::RoutePathBuilder,
};
use effect::{JsonWriter, JsonWriterPolicy, SchemaIssue, SchemaIssueKind, memory::MemoryError};
use effect_html::{HtmlError, SharedHtml};
use effect_server::{Reply, Request};
use std::collections::BTreeMap;
use std::fmt;
use std::num::NonZeroUsize;
use std::sync::Arc;

/// Typed failure validating pagination parameters, encoding Datastar SSE HTML, or serializing signal JSON.
#[derive(Debug)]
pub enum SearchSseError {
    /// Pagination inputs were invalid or out of range.
    Pagination(
        /// Underlying pagination validation failure.
        PaginationError,
    ),
    /// Encoding signal JSON through [`JsonWriter`] failed.
    SignalEncoding(
        /// Underlying schema/memory error from JSON serialization.
        SchemaIssue,
    ),
    /// Rendering an `effect_html` component or SSE frame failed.
    Html(
        /// Underlying `effect_html` validation or memory refusal.
        HtmlError,
    ),
}

impl fmt::Display for SearchSseError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Pagination(error) => fmt::Display::fmt(error, formatter),
            Self::SignalEncoding(error) => fmt::Display::fmt(error, formatter),
            Self::Html(error) => fmt::Display::fmt(error, formatter),
        }
    }
}

impl std::error::Error for SearchSseError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Pagination(error) => Some(error),
            Self::SignalEncoding(error) => Some(error),
            Self::Html(error) => Some(error),
        }
    }
}

impl From<PaginationError> for SearchSseError {
    fn from(error: PaginationError) -> Self {
        Self::Pagination(error)
    }
}

impl From<SchemaIssue> for SearchSseError {
    fn from(error: SchemaIssue) -> Self {
        Self::SignalEncoding(error)
    }
}

impl From<HtmlError> for SearchSseError {
    fn from(error: HtmlError) -> Self {
        Self::Html(error)
    }
}
/// Query parameter selecting search replacement behavior.
pub const RESOURCE_SEARCH_PATCH_MODE_QUERY: &str = "patch";
/// Query value requesting replacement rather than appended results.
pub const RESOURCE_SEARCH_PATCH_MODE_REPLACE: &str = "replace";
/// Set or remove replacement mode in a valid URL while retaining its fragment and explicit empty query.
fn patch_url(raw: &str, replace: bool) -> String {
    if !crate::media::assets::media_url_is_valid(raw) {
        return raw.to_owned();
    }
    let Some(encoded) = crate::content::encode_reference_url(raw) else {
        return raw.to_owned();
    };
    let (base, fragment) = encoded
        .split_once('#')
        .map_or((encoded.as_str(), None), |(b, f)| (b, Some(f)));
    let (path, query) = base.split_once('?').unwrap_or((base, ""));
    let mut values: crate::queries::QueryValues =
        effect_server::decode_url_encoded_pairs_partial(query.as_bytes())
            .values
            .into_iter()
            .map(|(k, v)| (k.into(), v.into_iter().map(InputBytes::from).collect()))
            .collect();
    if replace {
        values.insert(
            RESOURCE_SEARCH_PATCH_MODE_QUERY.into(),
            vec![RESOURCE_SEARCH_PATCH_MODE_REPLACE.into()],
        );
    } else {
        values.remove(RESOURCE_SEARCH_PATCH_MODE_QUERY.as_bytes());
    }
    let mut result = crate::queries::append_encoded_query(path, &values);
    if values.is_empty() && base.ends_with('?') {
        result.push('?');
    }
    if let Some(fragment) = fragment {
        result.push('#');
        result.push_str(fragment);
    }
    result
}
#[must_use]
/// Add replacement mode to the search stream URL, preserving invalid URLs verbatim.
pub fn resource_search_sse_url(raw: &str) -> String {
    patch_url(raw, true)
}
#[must_use]
/// Remove replacement mode from the append stream URL, preserving invalid URLs verbatim.
pub fn resource_append_sse_url(raw: &str) -> String {
    patch_url(raw, false)
}
#[must_use]
/// Recognize a trimmed, case-insensitive replacement query value on an optional request.
pub fn is_resource_search_replace_request(request: Option<&Request>) -> bool {
    request.is_some_and(|r| {
        crate::queries::request_query_value(r, RESOURCE_SEARCH_PATCH_MODE_QUERY)
            .trim()
            .as_bytes()
            .eq_ignore_ascii_case(RESOURCE_SEARCH_PATCH_MODE_REPLACE.as_bytes())
    })
}
/// Publish an outer component replacement followed by updated pagination/loading signals.
///
/// # Errors
///
/// Returns [`SearchSseError`] if HTML/SSE rendering or signal JSON encoding fails.
pub fn write_resource_search_replacement<E: Send + 'static, R: Send + Sync + 'static>(
    selector: &str,
    component: SharedHtml,
    url_signal: &str,
    next_url: &str,
    loading_signal: &str,
    has_more_signal: &str,
    has_more: bool,
) -> Result<Reply<E, R>, SearchSseError> {
    write_resource_search_replacement_with_mode(
        selector,
        component,
        &ResourceSearchReplacementSignals {
            url_signal,
            next_url,
            loading_signal,
            has_more_signal,
            has_more,
        },
        "outer",
    )
}
/// Signal names and resulting pagination state for a search replacement.
#[derive(Clone, Copy)]
pub struct ResourceSearchReplacementSignals<'a> {
    /// Signal receiving the next append URL.
    pub url_signal: &'a str,
    /// Next URL, with replacement mode removed before publication.
    pub next_url: &'a str,
    /// Loading signal cleared by the replacement.
    pub loading_signal: &'a str,
    /// Signal receiving the remaining-page flag.
    pub has_more_signal: &'a str,
    /// Whether more pages are available.
    pub has_more: bool,
}
/// Borrowed signal value serialized directly into a JSON object via [`JsonWriter`].
#[derive(Clone, Copy)]
enum ReplacementSignalValue<'a> {
    /// Borrowed string signal value.
    Text(
        /// String payload written with JSON escaping.
        &'a str,
    ),
    /// Boolean signal value.
    Bool(
        /// Boolean payload written as `true` or `false`.
        bool,
    ),
}

/// Compute the exact UTF-8 byte length emitted by [`JsonWriter::string`] for one string.
fn json_quoted_bytes(value: &str) -> Option<usize> {
    let mut bytes = 2_usize;
    for character in value.chars() {
        let encoded = match character {
            '"' | '\\' | '\n' | '\r' | '\t' => 2,
            c if c <= '\u{001f}' => 6,
            c => c.len_utf8(),
        };
        bytes = bytes.checked_add(encoded)?;
    }
    Some(bytes)
}

/// Exact byte length of one JSON boolean token (`true` or `false`).
const fn json_bool_bytes(value: bool) -> usize {
    if value { 4 } else { 5 }
}

/// Encode a flat slice of `(key, value)` signal entries using [`JsonWriter`] with exact capacity.
fn encode_signal_entries(
    entries: &[(&str, ReplacementSignalValue<'_>)],
) -> Result<String, SchemaIssue> {
    let overflow = || SchemaIssue::new(SchemaIssueKind::Memory(MemoryError::ArithmeticOverflow));
    let mut exact = 2_usize;
    for (index, &(key, value)) in entries.iter().enumerate() {
        if index > 0 {
            exact = exact.checked_add(1).ok_or_else(overflow)?;
        }
        let key_bytes = json_quoted_bytes(key).ok_or_else(overflow)?;
        let value_bytes = match value {
            ReplacementSignalValue::Text(text) => json_quoted_bytes(text).ok_or_else(overflow)?,
            ReplacementSignalValue::Bool(flag) => json_bool_bytes(flag),
        };
        exact = exact
            .checked_add(key_bytes)
            .and_then(|n| n.checked_add(1))
            .and_then(|n| n.checked_add(value_bytes))
            .ok_or_else(overflow)?;
    }
    let bytes = NonZeroUsize::new(exact).ok_or_else(overflow)?;
    let depth = NonZeroUsize::MIN.saturating_add(1);
    let mut writer = JsonWriter::new(JsonWriterPolicy { bytes, depth });
    writer.begin_object()?;
    for &(key, value) in entries {
        writer.property(key)?;
        match value {
            ReplacementSignalValue::Text(text) => writer.string(text)?,
            ReplacementSignalValue::Bool(flag) => writer.boolean(flag)?,
        }
    }
    writer.end_object()?;
    let encoded = writer.finish()?;
    String::from_utf8(encoded)
        .map_err(|_| SchemaIssue::new(SchemaIssueKind::Memory(MemoryError::UnsupportedRunContract)))
}

/// Publish the selected component patch mode before JSON-encoded pagination/loading signals.
///
/// # Errors
///
/// Returns [`SearchSseError`] if HTML/SSE rendering or signal JSON encoding fails.
pub fn write_resource_search_replacement_with_mode<E: Send + 'static, R: Send + Sync + 'static>(
    selector: &str,
    component: impl std::borrow::Borrow<SharedHtml>,
    signals: &ResourceSearchReplacementSignals<'_>,
    mode: &str,
) -> Result<Reply<E, R>, SearchSseError> {
    let ResourceSearchReplacementSignals {
        url_signal,
        next_url,
        loading_signal,
        has_more_signal,
        has_more,
    } = *signals;
    let component: &SharedHtml = std::borrow::Borrow::borrow(&component);
    let append_url = resource_append_sse_url(next_url);
    let mut ordered = BTreeMap::new();
    ordered.insert(url_signal, ReplacementSignalValue::Text(&append_url));
    ordered.insert(loading_signal, ReplacementSignalValue::Bool(false));
    ordered.insert(has_more_signal, ReplacementSignalValue::Bool(has_more));
    let entries: Vec<_> = ordered.into_iter().collect();
    let payload = encode_signal_entries(&entries)?;
    Ok(event_stream_reply(vec![
        component_patch_event(selector, mode, component)?,
        signal_patch_event(&payload)?,
    ]))
}

/// Append components in order, then update the next URL or clear the remaining-page flag and loading state.
///
/// # Errors
///
/// Returns [`SearchSseError`] if HTML/SSE rendering or signal JSON encoding fails.
pub fn write_paginated_component_stream<E: Send + 'static, R: Send + Sync + 'static>(
    selector: &str,
    components: &[SharedHtml],
    next_url: &str,
    url_signal: &str,
    loading_signal: &str,
    has_more_signal: &str,
    has_more: bool,
) -> Result<Reply<E, R>, SearchSseError> {
    let mut events = Vec::with_capacity(components.len().saturating_add(1));
    for component in components {
        events.push(component_patch_event(selector, "append", component)?);
    }
    let payload = if has_more {
        encode_signal_entries(&[
            (url_signal, ReplacementSignalValue::Text(next_url)),
            (loading_signal, ReplacementSignalValue::Bool(false)),
        ])?
    } else {
        encode_signal_entries(&[
            (has_more_signal, ReplacementSignalValue::Bool(false)),
            (loading_signal, ReplacementSignalValue::Bool(false)),
        ])?
    };
    events.push(signal_patch_event(&payload)?);
    Ok(event_stream_reply(events))
}
/// Rendered page fragments, route inputs, and client signal names for append-stream publication.
pub struct ResourcePaginatedComponentStreamOptions {
    /// Native request supplying routing and query context for the next page.
    pub request: Request,
    /// Optional registry used to resolve the resource stream route.
    pub resources: Option<Arc<dyn Registry + Send + Sync>>,
    /// Resource classification selecting the stream route.
    pub kind: ResourceKind,
    /// Whether to use management routes for pagination.
    pub manage: bool,
    /// Validated 1-based current page number within `1..=total_pages`.
    pub page: i64,
    /// Positive item count per page.
    pub page_size: i64,
    /// Non-negative total matching row count used for ceiling page calculation.
    pub total: i64,
    /// Component selector targeted by each append patch.
    pub selector: String,
    /// Already constructed `effect_html` components emitted in supplied order.
    pub components: Vec<SharedHtml>,
    /// Client signal receiving the next append URL when more pages remain.
    pub url_signal: String,
    /// Client loading signal cleared after component publication.
    pub loading_signal: String,
    /// Client remaining-page signal cleared when the final page is reached.
    pub has_more_signal: String,
    /// Optional resolver of named resource pagination routes.
    pub route_path: Option<RoutePathBuilder>,
}

/// Compute the next page destination and publish ordered append patches with pagination signals.
///
/// # Errors
///
/// Returns [`SearchSseError::Pagination`] when `page_size <= 0`, `total < 0`, `page` is outside
/// `1..=total_pages`, or page arithmetic overflows, or [`SearchSseError::SignalEncoding`] if
/// encoding signal JSON fails.
pub fn write_resource_paginated_component_stream<E: Send + 'static, R: Send + Sync + 'static>(
    options: impl std::borrow::Borrow<ResourcePaginatedComponentStreamOptions>,
) -> Result<Reply<E, R>, SearchSseError> {
    let options: &ResourcePaginatedComponentStreamOptions = std::borrow::Borrow::borrow(&options);
    let pages = crate::rendering::calc_total_pages(options.total, options.page_size)?;
    if options.page < 1 || options.page > pages {
        return Err(SearchSseError::Pagination(
            PaginationError::PageOutOfRange {
                page: options.page,
                total_pages: pages,
            },
        ));
    }
    let has_more = options.page < pages;
    let next = if has_more {
        let next_page = options
            .page
            .checked_add(1)
            .ok_or(PaginationError::Overflow)?;
        resource_append_sse_url(&crate::routing::build_resource_sse_url_for_kind(
            &options.request,
            options.resources.as_deref(),
            &options.kind,
            options.manage,
            next_page,
            options.route_path.as_ref(),
        ))
    } else {
        String::new()
    };
    write_paginated_component_stream(
        &options.selector,
        &options.components,
        &next,
        &options.url_signal,
        &options.loading_signal,
        &options.has_more_signal,
        has_more,
    )
}

/// Publish a resource list page through the canonical paginated append-stream writer.
///
/// # Errors
///
/// Returns [`SearchSseError`] on invalid pagination inputs or signal JSON encoding failure.
pub fn write_resource_list_component_stream<E: Send + 'static, R: Send + Sync + 'static>(
    options: ResourcePaginatedComponentStreamOptions,
) -> Result<Reply<E, R>, SearchSseError> {
    write_resource_paginated_component_stream(options)
}

/// Stream a bounded sequence of `effect_html` components and signal data through
/// prepared native DATA backing. Each frame retains its lease through delivery.
pub fn prepared_resource_search_stream<E: Send + 'static, R: Send + Sync + 'static>(
    patches: (Arc<str>, Arc<str>, Arc<[SharedHtml]>, Arc<str>),
    frames: Arc<effect::memory::SlotPool<'static, effect::memory::Buffer<'static>>>,
    maximum_components: std::num::NonZeroUsize,
    on_error: impl Fn(effect::memory::MemoryError) -> E + Send + Sync + 'static,
) -> effect::Effect<Reply<E, R>, E, R> {
    crate::rendering::datastar::prepared_event_stream(patches, frames, maximum_components, on_error)
}

/// Render an ordered search event stream using the current prepared CMS environment.
pub fn prepared_cms_search_stream<E, R>(
    patches: (Arc<str>, Arc<str>, Arc<[SharedHtml]>, Arc<str>),
    maximum_components: std::num::NonZeroUsize,
    on_error: impl Fn(effect::memory::MemoryError) -> E + Send + Sync + 'static,
) -> effect::Effect<Reply<E, R>, E, R>
where
    E: Send + 'static,
    R: crate::HasCmsMemory + Send + Sync + 'static,
{
    let on_error = Arc::new(on_error);
    effect::effect! {
        let on_error = on_error.clone();
        let patches = patches.clone();
        let frames = effect::service! { env: |env: &R| env.cms_memory().event_frames().clone(), }?;
        crate::cms! {
            prepared_resource_search_stream;
            patches: patches,
            frames: frames,
            maximum_components: maximum_components,
            on_error: move |error| on_error(error),
        }?
    }
}
