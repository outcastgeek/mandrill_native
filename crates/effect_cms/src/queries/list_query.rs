//! List-query admission, request-value reading and filter application.
//!
//! List admission owns the admitted [`ResourceListQuery`], the named-page/language
//! callback types, the pagination and filter defaults, the request query/path
//! readers, filter value normalization and the URL helpers.
//!
//! # Branches preserved
//!
//! - An unknown kind returns the default page (`1`), the configured
//!   page size and empty filter maps.
//! - The configured page size is a strictly positive [`NonZeroUsize`] (never silently
//!   clamped); the page itself is whatever the caller's named-page parser returns and
//!   is not clamped.
//! - Search and sort are read once from the request query parameters named by the
//!   constants; each declared filter then assigns its own value,
//!   defaulting to the declared default when the request carries none.
//! - A multi-value filter normalizes (trim, dedupe, sort, validating against the
//!   caller's explicit `max_filter_values` limit rather than silently truncating) and
//!   falls back to the declared default only when the normalized request values are
//!   empty; a single-value filter keeps the value untrimmed beyond the request
//!   reader's trim.
//! - Every definition lookup is observed at call time through the shared
//!   collections of the definition model, so an in-place mutation the caller makes
//!   through the registry is what this admission reads. The filter declarations
//!   are borrowed and the request query is decoded once.
//!
//! # Request-query reader
//!
//! The request query reader applies these observable rules locally: an empty segment
//! is skipped; a segment containing `;` is skipped; the key and value split at the
//! first `=`; `+` decodes to a space and `%XX` sequences decode as bytes; a
//! malformed escape skips that segment while decoded non-UTF-8 bytes remain intact.
//! The native partial byte decoder supplies this shared rule; callers that require a
//! segment limit configure `max_query_segments` (or use [`try_request_query_map`]) and
//! receive [`QueryError::QuerySegmentLimitExceeded`] instead of silently dropping data.
//! Keys and admitted search, sort and filter values use `InputBytes`, including URL
//! re-encoding and callback paths.
//!
//! # Effects
//!
//! The operations are pure request reads over caller-supplied
//! definitions, so the admitted value is computed by a pure function and lifted at
//! the owner boundary by [`ListService::list_query`]. No capability, store, backend
//! or database is held here.

use std::collections::{BTreeMap, BTreeSet};
use std::fmt;
use std::num::NonZeroUsize;
use std::sync::Arc;

use crate::commands::InputBytes;
use effect::memory::{Bytes, MemoryError};
use effect::{Effect, effect_from_result, effect_try_sync};
use effect_server::{Request, ServerError};

use crate::forms::{PreparedMergedForm, PreparedMergedForms};

use crate::definitions::{
    RESOURCE_FILTER_MODE_MULTI_ALL, RESOURCE_FILTER_MODE_SINGLE, RESOURCE_FILTER_SEARCH,
    RESOURCE_FILTER_SORT, Registry, ResourceFilterDefinition, ResourceFilterKey,
    ResourceFilterMode, ResourceFilterValue, ResourceKind,
};

/// The page query parameter name.
pub const PAGE_QUERY_PARAM: &str = "page";

/// The search query parameter name.
pub const SEARCH_QUERY_PARAM: &str = "search";

/// The sort query parameter name.
pub const SORT_QUERY_PARAM: &str = "sort";

/// Typed refusal returned when query configuration or admission violates an explicit bound.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum QueryError {
    /// A configured page size could not be represented as a signed `i64`.
    PageSizeOverflow,
    /// Normalized multi-value filter count exceeded the caller-configured limit.
    FilterValueLimitExceeded {
        /// Observed distinct filter value count.
        observed: usize,
        /// Caller-configured maximum value count.
        limit: NonZeroUsize,
    },
    /// Encoded query segment count exceeded the caller-configured limit.
    QuerySegmentLimitExceeded {
        /// Observed encoded query segment count.
        observed: usize,
        /// Caller-configured maximum segment count.
        limit: NonZeroUsize,
    },
    /// Prepared memory or request ownership admission failed.
    Memory(
        /// Underlying prepared memory error.
        MemoryError,
    ),
}

impl fmt::Display for QueryError {
    /// Render a concise diagnostic describing the query refusal.
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::PageSizeOverflow => {
                formatter.write_str("query: configured page size exceeds i64 representation")
            }
            Self::FilterValueLimitExceeded { observed, limit } => write!(
                formatter,
                "query: filter value count {observed} exceeds configured limit {limit}"
            ),
            Self::QuerySegmentLimitExceeded { observed, limit } => write!(
                formatter,
                "query: segment count {observed} exceeds configured limit {limit}"
            ),
            Self::Memory(error) => write!(formatter, "query memory admission failed: {error}"),
        }
    }
}

impl std::error::Error for QueryError {}

/// Repeated query values keyed by parameter name.
pub type QueryValues = BTreeMap<InputBytes, Vec<InputBytes>>;

/// One admitted list query.
#[derive(Clone, Debug, Default, Eq, PartialEq)]
pub struct ResourceListQuery {
    /// Admitted page number.
    pub page: i64,
    /// Effective page size.
    pub page_size: i64,
    /// Admitted search value.
    pub search: InputBytes,
    /// Admitted sort value.
    pub sort: InputBytes,
    /// First filter value per filter key.
    pub filters: BTreeMap<ResourceFilterKey, InputBytes>,
    /// Every filter value per filter key.
    pub filter_values: BTreeMap<ResourceFilterKey, Vec<InputBytes>>,
}

impl ResourceListQuery {
    /// The first value for a filter key.
    ///
    /// A trimmed single value wins; otherwise the first of the filter's values is
    /// returned, and an absent key yields the empty string.
    #[must_use]
    pub fn filter_value(&self, key: &ResourceFilterKey) -> InputBytes {
        if let Some(value) = self.filters.get(key) {
            let trimmed = crate::validation::trim_unicode_whitespace(value.as_bytes());
            if !trimmed.is_empty() {
                return InputBytes::from(trimmed);
            }
        }
        self.filter_values
            .get(key)
            .and_then(|values| values.first())
            .map_or_else(InputBytes::default, Clone::clone)
    }

    /// A detached copy of the filter values for a key.
    ///
    /// When no values are stored, a trimmed single value is returned as one value;
    /// otherwise the result is empty.
    #[must_use]
    pub fn values_for_filter(&self, key: &ResourceFilterKey) -> Vec<InputBytes> {
        match self.filter_values.get(key) {
            Some(values) if !values.is_empty() => values.clone(),
            Some(_) | None => self.filters.get(key).map_or_else(Vec::new, |value| {
                let trimmed = crate::validation::trim_unicode_whitespace(value.as_bytes());
                if trimmed.is_empty() {
                    Vec::new()
                } else {
                    vec![InputBytes::from(trimmed)]
                }
            }),
        }
    }

    /// Whether the query carries a value for the key.
    #[must_use]
    pub fn has_filter(&self, key: &ResourceFilterKey) -> bool {
        self.filter_values
            .get(key)
            .is_some_and(|values| !values.is_empty())
            || self.filters.get(key).is_some_and(|value| !value.is_blank())
    }

    /// Whether the query deviates from the unfiltered first page.
    #[must_use]
    pub fn filtered(&self) -> bool {
        if self.page > 1 || !self.search.is_blank() || !self.sort.is_blank() {
            return true;
        }
        for value in self.filters.values() {
            if !value.is_blank() {
                return true;
            }
        }
        for values in self.filter_values.values() {
            for value in values {
                if !value.is_blank() {
                    return true;
                }
            }
        }
        false
    }
}

/// Configures filter value normalization.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub struct FilterValueOptions {
    /// Sort the normalized values.
    pub sort: bool,
    /// Lowercase each value before deduplicating.
    pub lowercase: bool,
    /// Optional caller-configured maximum number of unique normalized values; `None` imposes no cap.
    pub max_values: Option<NonZeroUsize>,
}

/// Parses a named page parameter for one request.
pub type ParseNamedPageFunc = Arc<dyn Fn(&Request, &str) -> i64 + Send + Sync + 'static>;

/// Resolves the request language.
pub type RequestLanguageFunc = Arc<dyn Fn(&Request) -> InputBytes + Send + Sync + 'static>;

/// Names the canonical detail route parameters.
#[derive(Clone, Debug, Default, Eq, PartialEq)]
pub struct CanonicalRouteParams {
    /// Identifier path parameter name.
    pub id_param: String,
    /// Slug path parameter name.
    pub slug_param: String,
    /// Parent identifier path parameter name.
    pub parent_param: String,
    /// Parent name path parameter name.
    pub parent_name_param: String,
}

/// Configures list-query admission.
#[derive(Clone)]
pub struct ListOptions {
    /// Configured default page size (strictly positive; never silently clamped).
    pub default_page_size: NonZeroUsize,
    /// Optional maximum number of distinct values admitted per multi-value filter.
    pub max_filter_values: Option<NonZeroUsize>,
    /// Optional maximum number of encoded query segments examined per request.
    pub max_query_segments: Option<NonZeroUsize>,
    /// Optional named-page parser.
    pub parse_named_page: Option<ParseNamedPageFunc>,
    /// Optional request-language resolver.
    ///
    /// The resolver is declared in this option set but the list
    /// admission does not read it; the field is preserved so the option contract
    /// stays complete.
    pub request_language: Option<RequestLanguageFunc>,
}

/// Selected limits for projected list-query data.
#[derive(Clone, Copy)]
pub struct PreparedListLimits {
    /// Largest configured page size admitted to a consumer.
    pub page_size: NonZeroUsize,
    /// Maximum declared filters examined per list request.
    pub filters: NonZeroUsize,
    /// Maximum distinct values admitted per multi-value filter.
    pub max_filter_values: NonZeroUsize,
    /// Maximum bytes in the request path and encoded query.
    pub request: Bytes,
    /// Maximum bytes of filter key and default metadata examined per request.
    pub filter_metadata: Bytes,
}

/// Admits list queries against the registered definitions.
#[derive(Clone)]
pub struct ListService {
    /// Registered resource definitions queried at admission time.
    resources: Arc<dyn Registry + Send + Sync>,
    /// Pagination, segment, filter, and language options for admission.
    options: ListOptions,
}

impl ListService {
    /// Construct the list-query admission service.
    ///
    /// The definition registry is a required capability: there is no `Option`, no
    /// late setter and no runtime lookup for it.
    #[must_use]
    pub fn new(resources: Arc<dyn Registry + Send + Sync>, options: ListOptions) -> Self {
        Self { resources, options }
    }

    /// Admit the list query for a request and kind.
    ///
    /// The operation is lifted as a lazy effect under the caller's environment and
    /// surfaces explicit limit or memory refusals via [`QueryError`].
    pub fn list_query<R>(
        &self,
        request: &Request,
        kind: &ResourceKind,
    ) -> Effect<ResourceListQuery, QueryError, R>
    where
        R: Send + Sync + 'static,
    {
        let resources = Arc::clone(&self.resources);
        let options = self.options.clone();
        let request = match request.try_clone() {
            Ok(request) => request,
            Err(error) => {
                return effect_from_result! { once; result: Err(QueryError::Memory(error)), };
            }
        };
        let kind = kind.clone();
        effect_try_sync! {
            body: move || admit_list_query(resources.as_ref(), &options, &request, &kind),
        }
    }

    /// Decode and admit the query using an existing prepared form workspace.
    /// Limits are checked before named-page parsing. The returned list data is
    /// owned by the caller and bounded by the query and filter capacities.
    pub fn list_query_prepared<R: Send + Sync + 'static>(
        &self,
        request: &Request,
        kind: &ResourceKind,
        storage: Arc<PreparedMergedForms>,
        limits: PreparedListLimits,
    ) -> Effect<ResourceListQuery, ServerError, R> {
        let service = self.clone();
        let request = match request.try_clone() {
            Ok(request) => request,
            Err(error) => {
                return effect_from_result! { once; result: Err(ServerError::Memory(error)), };
            }
        };
        let kind = kind.clone();
        effect_try_sync! {
            body: move || {
                check_request_bytes(&request, limits.request)?;
                let fields = storage.read_query(&request)?;
                service.admit_prepared(&request, &kind, &fields, limits)
            },
        }
    }

    /// Admit a list query directly from already prepared merged form fields.
    pub(super) fn admit_prepared(
        &self,
        request: &Request,
        kind: &ResourceKind,
        fields: &PreparedMergedForm,
        limits: PreparedListLimits,
    ) -> Result<ResourceListQuery, ServerError> {
        check_request_bytes(request, limits.request)?;
        check_count(self.options.default_page_size.get(), limits.page_size.get())?;
        let mut query = empty_query(&self.options)
            .map_err(|_| ServerError::Memory(MemoryError::ArithmeticOverflow))?;
        let mut result = Ok(());
        let _ = self.resources.visit_definition(kind, &mut |definition| {
            result = (|| {
                if let Some(parse) = &self.options.parse_named_page {
                    definition
                        .filters
                        .try_with(|filters| check_filters(filters, limits))
                        .map_err(ServerError::Memory)??;
                    query.page = parse(request, PAGE_QUERY_PARAM);
                }
                definition
                    .filters
                    .try_with(|filters| {
                        check_filters(filters, limits)?;
                        apply_list_values_prepared(
                            &mut query,
                            fields,
                            filters,
                            limits.max_filter_values,
                        )
                    })
                    .map_err(ServerError::Memory)?
            })();
        });
        result.map(|()| query)
    }
}

/// Checks the combined request path and query against the selected byte budget.
///
/// # Errors
/// Returns a memory error when the path and query exceed the budget.
pub fn check_request_bytes(request: &Request, maximum: Bytes) -> Result<(), ServerError> {
    check_capacity(
        request
            .uri()
            .path_and_query()
            .map_or(0, |value| value.as_str().len()),
        maximum.get(),
    )
}

/// Check that a byte demand fits within an explicit byte capacity.
pub(super) const fn check_capacity(requested: usize, capacity: usize) -> Result<(), ServerError> {
    if requested > capacity {
        return Err(ServerError::Memory(MemoryError::ValueTooLarge {
            requested: Bytes::new(requested),
            capacity: Bytes::new(capacity),
        }));
    }
    Ok(())
}

/// Check that a slot or item count fits within an explicit capacity bound.
const fn check_count(requested: usize, capacity: usize) -> Result<(), ServerError> {
    if requested > capacity {
        return Err(ServerError::Memory(MemoryError::NoSlot));
    }
    Ok(())
}

/// Verify filter declaration count and combined metadata bytes against prepared limits.
fn check_filters(
    filters: &[ResourceFilterDefinition],
    limits: PreparedListLimits,
) -> Result<(), ServerError> {
    check_count(filters.len(), limits.filters.get())?;
    let mut metadata = Bytes::new(0);
    for filter in filters {
        for value in [
            filter.key.as_str(),
            filter.param.as_str(),
            filter.default_value.as_str(),
        ] {
            metadata = metadata
                .checked_add(Bytes::new(value.len()))
                .map_err(ServerError::Memory)?;
        }
    }
    check_capacity(metadata.get(), limits.filter_metadata.get())
}

/// Construct the list-query admission service.
#[must_use]
pub fn new_list_service(
    resources: Arc<dyn Registry + Send + Sync>,
    options: ListOptions,
) -> ListService {
    ListService::new(resources, options)
}

/// List admission over one request.
fn admit_list_query(
    resources: &(dyn Registry + Send + Sync),
    options: &ListOptions,
    request: &Request,
    kind: &ResourceKind,
) -> Result<ResourceListQuery, QueryError> {
    let mut query = empty_query(options)?;
    let mut result = Ok(());
    let _ = resources.visit_definition(kind, &mut |definition| {
        result = (|| {
            if let Some(parse) = &options.parse_named_page {
                query.page = parse(request, PAGE_QUERY_PARAM);
            }
            let values = parse_query_bounded(request.uri().query(), options.max_query_segments)?;
            definition.filters.with(|filters| {
                apply_list_values(&mut query, &values, filters, options.max_filter_values)
            })
        })();
    });
    result.map(|()| query)
}

/// Build an unfiltered first-page list query from the configured page size.
fn empty_query(options: &ListOptions) -> Result<ResourceListQuery, QueryError> {
    let page_size =
        i64::try_from(options.default_page_size.get()).map_err(|_| QueryError::PageSizeOverflow)?;
    Ok(ResourceListQuery {
        page: 1,
        page_size,
        search: InputBytes::default(),
        sort: InputBytes::default(),
        filters: BTreeMap::new(),
        filter_values: BTreeMap::new(),
    })
}

/// Borrowed view over either ordinary decoded query values or a prepared merged form.
#[derive(Clone, Copy)]
pub(super) enum QueryValuesRef<'a> {
    /// Decoded query parameter map on the ordinary admission path.
    Ordinary(
        /// Borrowed query map keyed by decoded parameter bytes.
        &'a QueryValues,
    ),
    /// Region-backed merged form snapshot on the prepared admission path.
    Prepared(
        /// Borrowed prepared form snapshot.
        &'a PreparedMergedForm,
    ),
}

impl QueryValuesRef<'_> {
    /// Read the first trimmed value for a query parameter key.
    pub(super) fn trimmed(self, key: &str) -> InputBytes {
        let value = match self {
            Self::Ordinary(values) => values
                .get(key.as_bytes())
                .and_then(|values| values.first())
                .map(InputBytes::as_bytes),
            Self::Prepared(values) => values.query_values(key.as_bytes()).next(),
        };
        value
            .map(crate::validation::trim_unicode_whitespace)
            .map_or_default(InputBytes::from)
    }
}

/// Apply search, sort, and declared filter definitions from ordinary decoded query values.
fn apply_list_values(
    query: &mut ResourceListQuery,
    values: &QueryValues,
    filters: &[ResourceFilterDefinition],
    max_filter_values: Option<NonZeroUsize>,
) -> Result<(), QueryError> {
    let request = QueryValuesRef::Ordinary(values);
    query.search = request.trimmed(SEARCH_QUERY_PARAM);
    query.sort = request.trimmed(SORT_QUERY_PARAM);
    for filter in filters {
        let param = borrowed_filter_query_param(filter);
        if filter.key.as_str() == RESOURCE_FILTER_SEARCH {
            query.search = query_value_or_default(request, param, &filter.default_value);
        } else if filter.key.as_str() == RESOURCE_FILTER_SORT {
            query.sort = query_value_or_default(request, param, &filter.default_value);
        } else if filter.mode.as_str() == RESOURCE_FILTER_MODE_MULTI_ALL {
            let options = FilterValueOptions {
                sort: true,
                lowercase: false,
                max_values: max_filter_values,
            };
            let requested = values.get(param.as_bytes()).map_or(&[][..], Vec::as_slice);
            let mut normalized = normalize_filter_values(requested, &options)?;
            if normalized.is_empty() && !filter.default_value.as_str().trim().is_empty() {
                normalized = normalize_filter_values(&[filter.default_value.as_str()], &options)?;
            }
            if let Some(first) = normalized.first() {
                query.filters.insert(filter.key.clone(), first.clone());
                query.filter_values.insert(filter.key.clone(), normalized);
            }
        } else {
            let value = query_value_or_default(request, param, &filter.default_value);
            if !value.is_empty() {
                query.filters.insert(filter.key.clone(), value.clone());
                query.filter_values.insert(filter.key.clone(), vec![value]);
            }
        }
    }
    Ok(())
}

/// Apply search, sort, and declared filter definitions from prepared form fields.
fn apply_list_values_prepared(
    query: &mut ResourceListQuery,
    fields: &PreparedMergedForm,
    filters: &[ResourceFilterDefinition],
    max_filter_values: NonZeroUsize,
) -> Result<(), ServerError> {
    let request = QueryValuesRef::Prepared(fields);
    query.search = request.trimmed(SEARCH_QUERY_PARAM);
    query.sort = request.trimmed(SORT_QUERY_PARAM);
    for filter in filters {
        let param = borrowed_filter_query_param(filter);
        if filter.key.as_str() == RESOURCE_FILTER_SEARCH {
            query.search = query_value_or_default(request, param, &filter.default_value);
        } else if filter.key.as_str() == RESOURCE_FILTER_SORT {
            query.sort = query_value_or_default(request, param, &filter.default_value);
        } else if filter.mode.as_str() == RESOURCE_FILTER_MODE_MULTI_ALL {
            let mut values = prepared_filter_values(fields, param, max_filter_values)?;
            if values.is_empty() && !filter.default_value.as_str().trim().is_empty() {
                let options = FilterValueOptions {
                    sort: true,
                    lowercase: false,
                    max_values: Some(max_filter_values),
                };
                values = normalize_filter_values(&[filter.default_value.as_str()], &options)
                    .map_err(|error| ServerError::Limit(error.to_string()))?;
            }
            if let Some(first) = values.first() {
                query.filters.insert(filter.key.clone(), first.clone());
                query.filter_values.insert(filter.key.clone(), values);
            }
        } else {
            let value = query_value_or_default(request, param, &filter.default_value);
            if !value.is_empty() {
                query.filters.insert(filter.key.clone(), value.clone());
                query.filter_values.insert(filter.key.clone(), vec![value]);
            }
        }
    }
    Ok(())
}

/// Collect sorted, deduplicated multi-value filter entries from prepared form fields.
fn prepared_filter_values(
    request: &PreparedMergedForm,
    param: &str,
    max_values: NonZeroUsize,
) -> Result<Vec<InputBytes>, ServerError> {
    let mut unique: Vec<&[u8]> = Vec::new();
    for value in request
        .query_values(param.as_bytes())
        .map(crate::validation::trim_unicode_whitespace)
    {
        if value.is_empty() {
            continue;
        }
        if let Err(index) = unique.binary_search(&value) {
            if unique.len() >= max_values.get() {
                return Err(ServerError::Limit("filter values".into()));
            }
            unique.insert(index, value);
        }
    }
    Ok(unique.into_iter().map(InputBytes::from).collect())
}

/// A trimmed request query value, or the declared default when the request has none.
fn query_value_or_default(
    request: QueryValuesRef<'_>,
    param: &str,
    default: &ResourceFilterValue,
) -> InputBytes {
    let value = request.trimmed(param);
    if value.is_empty() {
        default.as_str().into()
    } else {
        value
    }
}

/// Resolve the query parameter for a filter definition.
#[must_use]
pub fn filter_query_param(definition: &ResourceFilterDefinition) -> String {
    borrowed_filter_query_param(definition).to_owned()
}

/// Borrow the configured query parameter name for a filter, falling back to its key.
fn borrowed_filter_query_param(definition: &ResourceFilterDefinition) -> &str {
    let param = definition.param.trim();
    if param.is_empty() {
        definition.key.as_str()
    } else {
        param
    }
}

/// Resolve the filter mode, defaulting to single.
#[must_use]
pub fn resource_filter_mode(definition: &ResourceFilterDefinition) -> ResourceFilterMode {
    if definition.mode.as_str().is_empty() {
        ResourceFilterMode::new(RESOURCE_FILTER_MODE_SINGLE)
    } else {
        definition.mode.clone()
    }
}

/// Read one trimmed query value.
#[must_use]
pub fn request_query_value(request: &Request, key: &str) -> InputBytes {
    QueryValuesRef::Ordinary(&request_query_map(request)).trimmed(key)
}

/// Read the first untrimmed query value, or the empty string.
///
/// Read the first request query value for a key, which the relation
/// admission uses before parsing a page number.
pub(super) fn request_query_value_untrimmed(
    request: &Request,
    key: &str,
    max_segments: Option<NonZeroUsize>,
) -> Result<InputBytes, QueryError> {
    Ok(parse_query_bounded(request.uri().query(), max_segments)?
        .get(key.as_bytes())
        .and_then(|values| values.first())
        .map_or_else(InputBytes::default, Clone::clone))
}

/// Read all query values for a key.
#[must_use]
pub fn request_query_values(request: &Request, key: &str) -> Vec<InputBytes> {
    let mut query = request_query_map(request);
    let Some(values) = query.remove(key.as_bytes()) else {
        return Vec::new();
    };
    values
}

/// Read the request's complete query map, preserving repeated values.
#[must_use]
pub fn request_query_map(request: &Request) -> QueryValues {
    request
        .uri()
        .query()
        .map_or_else(QueryValues::new, parse_query_unbounded)
}

/// Read the request's query map under an explicit encoded-segment limit.
///
/// # Errors
/// Returns [`QueryError::QuerySegmentLimitExceeded`] if the query exceeds `max_segments`.
pub fn try_request_query_map(
    request: &Request,
    max_segments: NonZeroUsize,
) -> Result<QueryValues, QueryError> {
    parse_query_bounded(request.uri().query(), Some(max_segments))
}

/// Read one trimmed path value.
///
/// The request's captured path value; an absent capture reads as the empty string.
#[must_use]
pub fn path_value(request: &Request, key: &str) -> String {
    effect_server::path_capture(request, key)
        .map_or_else(|_| String::new(), |value| value.trim().to_owned())
}

/// The first trimmed non-empty value.
#[must_use]
pub fn first_non_blank(values: &[String]) -> String {
    for value in values {
        let trimmed = value.trim();
        if !trimmed.is_empty() {
            return trimmed.to_owned();
        }
    }
    String::new()
}

/// Normalize filter values: trim, optionally lowercase, deduplicate, optionally
/// sort, and validate against `options.max_values` without silent truncation.
///
/// # Errors
/// Returns [`QueryError::FilterValueLimitExceeded`] when `options.max_values` is set and
/// more unique values are present than allowed.
pub fn normalize_filter_values<T: AsRef<[u8]>>(
    values: &[T],
    options: &FilterValueOptions,
) -> Result<Vec<InputBytes>, QueryError> {
    if values.is_empty() {
        return Ok(Vec::new());
    }
    let mut normalized: Vec<InputBytes> = Vec::with_capacity(values.len());
    if options.sort {
        for value in values {
            let trimmed = crate::validation::trim_unicode_whitespace(value.as_ref());
            if trimmed.is_empty() {
                continue;
            }
            let normalized_value = if options.lowercase {
                crate::byte_text::lowercase(trimmed).into()
            } else {
                InputBytes::from(trimmed)
            };
            normalized.push(normalized_value);
        }
        normalized.sort();
        normalized.dedup();
    } else if options.lowercase {
        let mut seen: BTreeSet<InputBytes> = BTreeSet::new();
        for value in values {
            let trimmed = crate::validation::trim_unicode_whitespace(value.as_ref());
            if trimmed.is_empty() {
                continue;
            }
            let normalized_value: InputBytes = crate::byte_text::lowercase(trimmed).into();
            if seen.insert(normalized_value.clone()) {
                normalized.push(normalized_value);
            }
        }
    } else {
        let mut seen: BTreeSet<&[u8]> = BTreeSet::new();
        for value in values {
            let trimmed = crate::validation::trim_unicode_whitespace(value.as_ref());
            if trimmed.is_empty() || !seen.insert(trimmed) {
                continue;
            }
            normalized.push(InputBytes::from(trimmed));
        }
    }
    if let Some(limit) = options.max_values
        && normalized.len() > limit.get()
    {
        return Err(QueryError::FilterValueLimitExceeded {
            observed: normalized.len(),
            limit,
        });
    }
    Ok(normalized)
}

/// Append encoded query values to a base URL.
#[must_use]
pub fn resource_url_with_query(base: &str, query: &QueryValues) -> String {
    append_encoded_query(base, query)
}

/// Append encoded query values to a base URL.
#[must_use]
pub fn append_encoded_query(base: &str, query: &QueryValues) -> String {
    let mut url = base.to_owned();
    let mut separator = if base.contains('?') { '&' } else { '?' };
    for (key, entries) in query {
        for value in entries {
            url.push(separator);
            append_component(key.as_bytes(), &mut url);
            url.push('=');
            append_component(value.as_bytes(), &mut url);
            separator = '&';
        }
    }
    url
}

/// Copy a query value map.
#[must_use]
pub fn clone_query(source: &QueryValues) -> QueryValues {
    source.clone()
}

/// Build a URL that carries one filter value.
#[must_use]
pub fn resource_filter_url(base_url: &str, key: &str, value: impl AsRef<[u8]>) -> String {
    let base_url = base_url.trim();
    let key = key.trim();
    let value = crate::validation::trim_unicode_whitespace(value.as_ref());
    if base_url.is_empty() || key.is_empty() || value.is_empty() {
        return base_url.to_owned();
    }
    let separator = if base_url.contains('?') { '&' } else { '?' };
    let mut encoded = String::with_capacity(base_url.len() + 2 + key.len() + value.len());
    encoded.push_str(base_url);
    encoded.push(separator);
    append_component(key.as_bytes(), &mut encoded);
    encoded.push('=');
    append_component(value, &mut encoded);
    encoded
}

/// Parse a URL query under an optional caller-configured encoded-segment limit.
pub(super) fn parse_query_bounded(
    query: Option<&str>,
    max_segments: Option<NonZeroUsize>,
) -> Result<QueryValues, QueryError> {
    let Some(query) = query.filter(|query| !query.is_empty()) else {
        return Ok(QueryValues::new());
    };
    if let Some(limit) = max_segments {
        let observed = query.as_bytes().split(|byte| *byte == b'&').count();
        if observed > limit.get() {
            return Err(QueryError::QuerySegmentLimitExceeded { observed, limit });
        }
    }
    Ok(parse_query_unbounded(query))
}

/// Parse a URL query with the owner's observable query rules and no synthetic segment cap.
fn parse_query_unbounded(query: &str) -> QueryValues {
    effect_server::decode_url_encoded_pairs_partial(query.as_bytes())
        .values
        .into_iter()
        .map(|(key, values)| {
            (
                key.into(),
                values.into_iter().map(InputBytes::from).collect(),
            )
        })
        .collect()
}

/// Encode one query component.
fn append_component(value: &[u8], encoded: &mut String) {
    for byte in value.iter().copied() {
        let (bytes, length) = encode_byte(byte);
        let (bytes, _) = bytes.split_at(length);
        encoded.extend(bytes.iter().copied().map(char::from));
    }
}

/// Appends the form URL encoding of a byte slice to a bounded buffer.
///
/// # Errors
/// Returns a memory error when an encoded chunk cannot fit. Any prefix written before the failure remains in the buffer.
pub fn append_url_component_into(
    value: &[u8],
    encoded: &mut effect::memory::Buffer<'_>,
) -> Result<(), MemoryError> {
    for byte in value.iter().copied() {
        let (bytes, length) = encode_byte(byte);
        let (bytes, _) = bytes.split_at(length);
        encoded.extend_from_slice(bytes)?;
    }
    Ok(())
}

/// Encode one byte according to `application/x-www-form-urlencoded` rules.
const fn encode_byte(byte: u8) -> ([u8; 3], usize) {
    match byte {
        b' ' => ([b'+', 0, 0], 1),
        b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => ([byte, 0, 0], 1),
        other => ([b'%', hex_digit(other / 16), hex_digit(other % 16)], 3),
    }
}

/// The uppercase hexadecimal digit for a nibble.
const fn hex_digit(nibble: u8) -> u8 {
    match nibble {
        0..=9 => b'0' + nibble,
        _ => b'A' + nibble - 10,
    }
}
