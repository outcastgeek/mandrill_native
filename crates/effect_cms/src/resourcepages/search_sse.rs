//! Search replacement and ordered pagination patches over the native reply body.
use crate::rendering::datastar::{component_patch_event, event_stream_reply, signal_patch_event};
use crate::{
    commands::InputBytes,
    definitions::{Registry, ResourceKind},
    routing::RoutePathBuilder,
};
use effect_server::{Reply, Request};
use maud::Markup;
use std::sync::Arc;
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
#[must_use]
/// Publish an outer component replacement followed by updated pagination/loading signals.
pub fn write_resource_search_replacement<E: Send + 'static, R: Send + Sync + 'static>(
    selector: &str,
    component: Markup,
    url_signal: &str,
    next_url: &str,
    loading_signal: &str,
    has_more_signal: &str,
    has_more: bool,
) -> Reply<E, R> {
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
/// Borrowed signal value serialized directly into a JSON object without DOM allocation.
#[derive(Clone, Copy)]
enum ReplacementSignalValue<'a> {
    Text(&'a str),
    Bool(bool),
}

impl serde::Serialize for ReplacementSignalValue<'_> {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        match self {
            Self::Text(value) => serializer.serialize_str(value),
            Self::Bool(value) => serializer.serialize_bool(*value),
        }
    }
}

/// Direct sorted-key JSON serializer matching `BTreeMap` overwrite semantics for 3 replacement signals.
struct ReplacementSignalsJson<'a> {
    entries: [(&'a str, ReplacementSignalValue<'a>); 3],
}

impl serde::Serialize for ReplacementSignalsJson<'_> {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        use serde::ser::SerializeMap;
        // Preserve `BTreeMap::insert` last-write-wins order before sorting keys.
        let mut ordered: [Option<(&str, ReplacementSignalValue<'_>)>; 3] = [None, None, None];
        let mut count = 0usize;
        for &(key, value) in &self.entries {
            if let Some(existing) = ordered
                .iter_mut()
                .take(count)
                .flatten()
                .find(|(existing_key, _)| *existing_key == key)
            {
                existing.1 = value;
            } else if let Some(slot) = ordered.get_mut(count) {
                *slot = Some((key, value));
                count += 1;
            }
        }
        let active = ordered.get_mut(..count).unwrap_or_default();
        active.sort_unstable_by(|left, right| {
            let left_key = left.map_or("", |(key, _)| key);
            let right_key = right.map_or("", |(key, _)| key);
            left_key.cmp(right_key)
        });
        let mut map = serializer.serialize_map(Some(count))?;
        for (key, value) in active.iter().flatten() {
            map.serialize_entry(key, value)?;
        }
        map.end()
    }
}

#[must_use]
/// Publish the selected component patch mode before JSON-encoded pagination/loading signals.
pub fn write_resource_search_replacement_with_mode<E: Send + 'static, R: Send + Sync + 'static>(
    selector: &str,
    component: impl std::borrow::Borrow<Markup>,
    signals: &ResourceSearchReplacementSignals<'_>,
    mode: &str,
) -> Reply<E, R> {
    let ResourceSearchReplacementSignals {
        url_signal,
        next_url,
        loading_signal,
        has_more_signal,
        has_more,
    } = *signals;
    let component: &Markup = std::borrow::Borrow::borrow(&component);
    let append_url = resource_append_sse_url(next_url);
    let signals_json = ReplacementSignalsJson {
        entries: [
            (url_signal, ReplacementSignalValue::Text(&append_url)),
            (loading_signal, ReplacementSignalValue::Bool(false)),
            (has_more_signal, ReplacementSignalValue::Bool(has_more)),
        ],
    };
    let payload = serde_json::to_string(&signals_json).unwrap_or_default();
    event_stream_reply(vec![
        component_patch_event(selector, mode, component),
        signal_patch_event(&payload),
    ])
}
#[must_use]
/// Append components in order, then update the next URL or clear the remaining-page flag and loading state.
pub fn write_paginated_component_stream<E: Send + 'static, R: Send + Sync + 'static>(
    selector: &str,
    components: &[Markup],
    next_url: &str,
    url_signal: &str,
    loading_signal: &str,
    has_more_signal: &str,
    has_more: bool,
) -> Reply<E, R> {
    let mut events = Vec::with_capacity(components.len() + 1);
    for component in components {
        events.push(component_patch_event(selector, "append", component));
    }
    let payload = if has_more {
        format!("{{\"{url_signal}\":\"{next_url}\",\"{loading_signal}\":false}}")
    } else {
        format!("{{\"{has_more_signal}\":false,\"{loading_signal}\":false}}")
    };
    events.push(signal_patch_event(&payload));
    event_stream_reply(events)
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
    /// Current page number, clamped to at least one for next-page calculation.
    pub page: i64,
    /// Item count per page; a nonpositive size yields one total page.
    pub page_size: i64,
    /// Total matching row count used for ceiling page calculation.
    pub total: i64,
    /// Component selector targeted by each append patch.
    pub selector: String,
    /// Already rendered Maud components emitted in supplied order.
    pub components: Vec<Markup>,
    /// Client signal receiving the next append URL when more pages remain.
    pub url_signal: String,
    /// Client loading signal cleared after component publication.
    pub loading_signal: String,
    /// Client remaining-page signal cleared when the final page is reached.
    pub has_more_signal: String,
    /// Optional resolver of named resource pagination routes.
    pub route_path: Option<RoutePathBuilder>,
}
#[must_use]
/// Compute the next page destination and publish ordered append patches with pagination signals.
pub fn write_resource_paginated_component_stream<E: Send + 'static, R: Send + Sync + 'static>(
    options: impl std::borrow::Borrow<ResourcePaginatedComponentStreamOptions>,
) -> Reply<E, R> {
    let options: &ResourcePaginatedComponentStreamOptions = std::borrow::Borrow::borrow(&options);
    let page = options.page.max(1);
    let pages = if options.total <= 0 || options.page_size <= 0 {
        1
    } else {
        options.total / options.page_size + i64::from(options.total % options.page_size != 0)
    };
    let has_more = page < pages;
    let next = if has_more {
        resource_append_sse_url(&crate::routing::build_resource_sse_url_for_kind(
            &options.request,
            options.resources.as_deref(),
            &options.kind,
            options.manage,
            page.wrapping_add(1),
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
#[must_use]
/// Publish a resource list page through the canonical paginated append-stream writer.
pub fn write_resource_list_component_stream<E: Send + 'static, R: Send + Sync + 'static>(
    options: ResourcePaginatedComponentStreamOptions,
) -> Reply<E, R> {
    write_resource_paginated_component_stream(options)
}

/// Stream a bounded sequence of existing Maud components and signal data through
/// prepared native DATA backing. Each frame retains its lease through delivery.
pub fn prepared_resource_search_stream<E: Send + 'static, R: Send + Sync + 'static>(
    patches: (Arc<str>, Arc<str>, Arc<[Markup]>, Arc<str>),
    frames: Arc<effect::memory::SlotPool<'static, effect::memory::Buffer<'static>>>,
    maximum_components: std::num::NonZeroUsize,
    on_error: impl Fn(effect::memory::MemoryError) -> E + Send + Sync + 'static,
) -> effect::Effect<Reply<E, R>, E, R> {
    crate::rendering::datastar::prepared_event_stream(patches, frames, maximum_components, on_error)
}

/// Render an ordered search event stream using the current prepared CMS environment.
pub fn prepared_cms_search_stream<E, R>(
    patches: (Arc<str>, Arc<str>, Arc<[Markup]>, Arc<str>),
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
