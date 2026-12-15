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
use std::num::NonZeroUsize;
use std::sync::Arc;

use crate::definitions::{
    RESOURCE_FILTER_MODE_MULTI_ALL, ResourceFilterDefinition, ResourceFilterKey,
};
use effect_server::Request;

use super::list_query::{
    FilterValueOptions, PAGE_QUERY_PARAM, QueryError, QueryValues, append_encoded_query,
    filter_query_param, normalize_filter_values, parse_query_bounded, resource_filter_mode,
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
    /// Optional maximum number of distinct values for multi-value filters.
    pub max_filter_values: Option<NonZeroUsize>,
    /// Optional maximum number of encoded query segments examined on the request.
    pub max_query_segments: Option<NonZeroUsize>,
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
    /// Optional maximum number of distinct values for multi-value filters.
    pub max_filter_values: Option<NonZeroUsize>,
    /// Optional maximum number of encoded query segments examined on the request.
    pub max_query_segments: Option<NonZeroUsize>,
}

/// The first value stored for a query parameter.
fn query_first<'a>(query: &'a QueryValues, key: &str) -> &'a [u8] {
    query
        .get(key.as_bytes())
        .and_then(|values| values.first())
        .map_or(&[], InputBytes::as_bytes)
}

/// Boolean policy flags and limits for toggling one filter value.
#[derive(Clone, Copy)]
struct TogglePolicy {
    /// Whether the filter uses repeated multi-value semantics (`multi_all`).
    multi_all: bool,
    /// Whether toggling drops the `page` query parameter.
    reset_page: bool,
    /// Whether multi-value entries are kept in sorted order.
    sort_values: bool,
    /// Optional caller-configured limit on distinct values for multi-value filters.
    max_filter_values: Option<NonZeroUsize>,
}

/// Toggle one filter value against an already-parsed base path and query map.
fn toggle_filter_url_with_query(
    base: &str,
    mut query: QueryValues,
    param: &str,
    value: &[u8],
    policy: TogglePolicy,
) -> Result<String, QueryError> {
    let trimmed = crate::validation::trim_unicode_whitespace(value);
    if trimmed.is_empty() {
        return Ok(append_encoded_query(base, &query));
    }
    if policy.multi_all {
        let normalize_options = FilterValueOptions {
            sort: policy.sort_values,
            lowercase: false,
            max_values: policy.max_filter_values,
        };
        let existing = query.get(param.as_bytes()).map_or(&[][..], Vec::as_slice);
        let values = normalize_filter_values(existing, &normalize_options)?;
        let already_present = values.iter().any(|entry| entry.as_bytes() == trimmed);
        let target_len = if already_present {
            values.len().saturating_sub(1)
        } else {
            let next_len = values.len().saturating_add(1);
            if let Some(limit) = policy.max_filter_values
                && next_len > limit.get()
            {
                return Err(QueryError::FilterValueLimitExceeded {
                    observed: next_len,
                    limit,
                });
            }
            next_len
        };
        let mut next_values: Vec<InputBytes> = Vec::with_capacity(target_len);
        for entry in values {
            if entry.as_bytes() != trimmed {
                next_values.push(entry);
            }
        }
        if !already_present {
            next_values.push(InputBytes::from(trimmed));
            if policy.sort_values {
                next_values.sort();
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
    if policy.reset_page {
        query.remove(PAGE_QUERY_PARAM.as_bytes());
    }
    Ok(append_encoded_query(base, &query))
}

/// Resolve the base path and parsed query map shared by filter toggle URLs.
fn resolve_toggle_base(
    base_path: &str,
    request: Option<&Request>,
    max_query_segments: Option<NonZeroUsize>,
) -> Result<(String, QueryValues), QueryError> {
    let mut base = base_path.trim().to_owned();
    if base.is_empty()
        && let Some(request) = request
    {
        request.uri().path().clone_into(&mut base);
    }
    let query = match request {
        Some(request) => parse_query_bounded(request.uri().query(), max_query_segments)?,
        None => QueryValues::new(),
    };
    Ok((base, query))
}

/// Build the URL that toggles one filter value.
///
/// # Errors
/// Returns [`QueryError`] if the request query exceeds `options.max_query_segments` or
/// toggling exceeds `options.max_filter_values`.
pub fn resource_filter_toggle_url(options: &FilterToggleURLOptions) -> Result<String, QueryError> {
    let (base, query) = resolve_toggle_base(
        &options.base_path,
        options.request,
        options.max_query_segments,
    )?;
    let param = filter_query_param(&options.definition);
    let policy = TogglePolicy {
        multi_all: resource_filter_mode(&options.definition).as_str()
            == RESOURCE_FILTER_MODE_MULTI_ALL,
        reset_page: options.reset_page,
        sort_values: options.sort_values,
        max_filter_values: options.max_filter_values,
    };
    toggle_filter_url_with_query(&base, query, &param, options.value.as_bytes(), policy)
}

/// Build tag filter chips.
///
/// # Errors
/// Returns [`QueryError`] if the request query exceeds `options.max_query_segments` or
/// selected filter values exceed `options.max_filter_values`.
pub fn build_resource_tag_chips(
    options: &ResourceTagChipsOptions,
) -> Result<Vec<ResourceFilterChipVM>, QueryError> {
    let tags = normalize_filter_values(
        &options.tags,
        &FilterValueOptions {
            sort: true,
            lowercase: false,
            max_values: None,
        },
    )?;
    if tags.is_empty() {
        return Ok(Vec::new());
    }
    let selected = normalize_filter_values(
        &options.selected_tags,
        &FilterValueOptions {
            sort: true,
            lowercase: false,
            max_values: options.max_filter_values,
        },
    )?;
    let (base, base_query) = resolve_toggle_base(
        &options.base_path,
        options.request,
        options.max_query_segments,
    )?;
    let param = filter_query_param(&options.filter);
    let policy = TogglePolicy {
        multi_all: resource_filter_mode(&options.filter).as_str() == RESOURCE_FILTER_MODE_MULTI_ALL,
        reset_page: true,
        sort_values: true,
        max_filter_values: options.max_filter_values,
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
        let href = toggle_filter_url_with_query(
            &base,
            base_query.clone(),
            &param,
            tag.as_bytes(),
            policy,
        )?;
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
    Ok(chips)
}
