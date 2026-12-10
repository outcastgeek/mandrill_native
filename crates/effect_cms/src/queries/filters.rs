//! Filter chips and toggle URLs.
//!
//! The filter owner owns the data a filter chip carries and the URL that toggles one
//! filter value; the consuming presentation owner renders it. No HTML is authored
//! here.
//!
//! The toggle URL is built from the request's own query when the caller supplies no
//! base path, toggles a single-value parameter between absent/present,
//! and toggles a multi-value parameter by normalizing the repeated values, removing
//! or appending the toggled value and normalizing again. `ResetPage` drops the page
//! parameter in both modes. Those branches and their order are preserved.

use crate::commands::InputBytes;
use std::sync::Arc;

use crate::definitions::{
    RESOURCE_FILTER_MODE_MULTI_ALL, ResourceFilterDefinition, ResourceFilterKey,
};
use effect_server::Request;

use super::list_query::{
    DEFAULT_MAX_FILTER_VALUES, FilterValueOptions, PAGE_QUERY_PARAM, QueryValues,
    append_encoded_query, filter_query_param, normalize_filter_values, parse_request_query,
    resource_filter_mode,
};

/// One rendered filter chip.
#[derive(Clone, Debug, Default, Eq, PartialEq)]
pub struct ResourceFilterChipVM {
    /// Filter key the chip belongs to.
    pub key: ResourceFilterKey,
    /// Filter value the chip carries.
    pub value: InputBytes,
    /// Chip label.
    pub label: String,
    /// Chip aria label.
    pub aria_label: String,
    /// Toggle URL.
    pub href: String,
    /// Whether the chip's value is currently selected.
    pub active: bool,
    /// Remove URL; empty unless the chip is active.
    pub remove_href: String,
}

/// Configures a filter toggle URL.
#[derive(Clone, Default)]
pub struct FilterToggleURLOptions<'a> {
    /// Request whose query is the toggle base.
    pub request: Option<&'a Request>,
    /// Base path; empty means the request path.
    pub base_path: String,
    /// Filter declaration.
    pub definition: ResourceFilterDefinition,
    /// Value to toggle.
    pub value: InputBytes,
    /// Whether to drop the page parameter.
    pub reset_page: bool,
    /// Whether to sort the normalized values.
    pub sort_values: bool,
}

/// Resolves a chip label and aria label from its value and active state.
pub type ResourceFilterChipLabelFunc = Arc<dyn Fn(&[u8], bool) -> (String, String) + Send + Sync>;

/// Configures tag chip rendering.
#[derive(Clone, Default)]
pub struct ResourceTagChipsOptions<'a> {
    /// Request whose query is the toggle base.
    pub request: Option<&'a Request>,
    /// Base path; empty means the request path.
    pub base_path: String,
    /// Known tags.
    pub tags: Vec<InputBytes>,
    /// Selected tags.
    pub selected_tags: Vec<InputBytes>,
    /// Tag filter declaration.
    pub filter: ResourceFilterDefinition,
    /// Optional chip label resolver.
    pub label: Option<ResourceFilterChipLabelFunc>,
}

/// The first value stored for a query parameter.
fn query_first<'a>(query: &'a QueryValues, key: &str) -> &'a [u8] {
    query
        .get(key.as_bytes())
        .and_then(|values| values.first())
        .map_or(&[], InputBytes::as_bytes)
}

/// Boolean policy flags for toggling one filter value.
#[derive(Clone, Copy)]
struct ToggleFlags {
    multi_all: bool,
    reset_page: bool,
    sort_values: bool,
}

/// Toggle one filter value against an already-parsed base path and query map.
fn toggle_filter_url_with_query(
    base: &str,
    mut query: QueryValues,
    param: &str,
    value: &[u8],
    flags: ToggleFlags,
) -> String {
    let trimmed = crate::validation::trim_unicode_whitespace(value);
    if trimmed.is_empty() {
        return append_encoded_query(base, &query);
    }
    if flags.multi_all {
        let normalize_options = FilterValueOptions {
            sort: flags.sort_values,
            lowercase: false,
            max_values: DEFAULT_MAX_FILTER_VALUES,
        };
        let existing = query.get(param.as_bytes()).map_or(&[][..], Vec::as_slice);
        let values = normalize_filter_values(existing, &normalize_options);
        let mut next_values: Vec<InputBytes> = Vec::with_capacity(values.len() + 1);
        let mut removed = false;
        for entry in values {
            if entry.as_bytes() == trimmed {
                removed = true;
                continue;
            }
            next_values.push(entry);
        }
        if !removed {
            next_values.push(InputBytes::from(trimmed));
            if flags.sort_values {
                next_values.sort();
            }
            if let Ok(cap) = usize::try_from(DEFAULT_MAX_FILTER_VALUES) {
                next_values.truncate(cap);
            }
        }
        if next_values.is_empty() {
            query.remove(param.as_bytes());
        } else {
            query.insert(param.into(), next_values);
        }
    } else if query_first(&query, param) == trimmed {
        query.remove(param.as_bytes());
    } else {
        query.insert(param.into(), vec![InputBytes::from(trimmed)]);
    }
    if flags.reset_page {
        query.remove(PAGE_QUERY_PARAM.as_bytes());
    }
    append_encoded_query(base, &query)
}

/// Resolve the base path and parsed query map shared by filter toggle URLs.
fn resolve_toggle_base(base_path: &str, request: Option<&Request>) -> (String, QueryValues) {
    let mut base = base_path.trim().to_owned();
    if base.is_empty()
        && let Some(request) = request
    {
        request.uri().path().clone_into(&mut base);
    }
    let query: QueryValues = request.map_or_else(QueryValues::new, |request| {
        request
            .uri()
            .query()
            .map_or_else(QueryValues::new, parse_request_query)
    });
    (base, query)
}

/// Build the URL that toggles one filter value.
#[must_use]
pub fn resource_filter_toggle_url(options: &FilterToggleURLOptions) -> String {
    let (base, query) = resolve_toggle_base(&options.base_path, options.request);
    let param = filter_query_param(&options.definition);
    let flags = ToggleFlags {
        multi_all: resource_filter_mode(&options.definition).as_str()
            == RESOURCE_FILTER_MODE_MULTI_ALL,
        reset_page: options.reset_page,
        sort_values: options.sort_values,
    };
    toggle_filter_url_with_query(&base, query, &param, options.value.as_bytes(), flags)
}

/// Build tag filter chips.
#[must_use]
pub fn build_resource_tag_chips(options: &ResourceTagChipsOptions) -> Vec<ResourceFilterChipVM> {
    let tags = normalize_filter_values(
        &options.tags,
        &FilterValueOptions {
            sort: true,
            lowercase: false,
            max_values: 0,
        },
    );
    if tags.is_empty() {
        return Vec::new();
    }
    let selected = normalize_filter_values(
        &options.selected_tags,
        &FilterValueOptions {
            sort: true,
            lowercase: false,
            max_values: DEFAULT_MAX_FILTER_VALUES,
        },
    );
    let (base, base_query) = resolve_toggle_base(&options.base_path, options.request);
    let param = filter_query_param(&options.filter);
    let flags = ToggleFlags {
        multi_all: resource_filter_mode(&options.filter).as_str() == RESOURCE_FILTER_MODE_MULTI_ALL,
        reset_page: true,
        sort_values: true,
    };
    let mut chips: Vec<ResourceFilterChipVM> = Vec::with_capacity(tags.len());
    for tag in tags {
        let active = selected.binary_search(&tag).is_ok();
        let (label, aria_label) = options.label.as_ref().map_or_else(
            || {
                (
                    format!("#{}", crate::byte_text::encoding_text(tag.as_bytes())),
                    String::new(),
                )
            },
            |resolve| resolve(tag.as_bytes(), active),
        );
        let href =
            toggle_filter_url_with_query(&base, base_query.clone(), &param, tag.as_bytes(), flags);
        let remove_href = if active { href.clone() } else { String::new() };
        chips.push(ResourceFilterChipVM {
            key: options.filter.key.clone(),
            value: tag,
            label,
            aria_label,
            href,
            active,
            remove_href,
        });
    }
    chips
}
