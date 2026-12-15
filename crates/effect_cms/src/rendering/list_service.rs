//! The W3 list page service and its prepared stages.
//!
//! One page call resolves the registered definition, decides the list or management
//! surface, resolves the SEO value through the SEO owner, applies the filtered-list
//! indexability rule, projects the filter options/toolbar/pagination skeleton and
//! finally offers the exact page value to the consumer's validator. The stages are
//! private prepared values consumed by the next stage, so the SEO callback runs at
//! most once per page call and no caller can forge or substitute a stage. The
//! definition lookup, SEO effect and validator all stay lazy inside the returned
//! [`Effect`]; defects, interruption and cleanup failures retain their own channels.

use std::num::NonZeroUsize;
use std::sync::Arc;

use effect::{Effect, effect_try_sync};
use effect_server::Request;

use crate::definitions::{
    RESOURCE_FIELD_KEY_SEARCH, RESOURCE_FIELD_KEY_SORT, RESOURCE_FILTER_MODE_MULTI_ALL,
    RESOURCE_FILTER_SEARCH, RESOURCE_FILTER_SORT, RESOURCE_VIEW_MODE_LIST,
    RESOURCE_VIEW_MODE_MANAGE, Registry, ResourceDefinition, ResourceFieldKey,
    ResourceFilterDefinition, ResourceKind, ResourceRouteSet, ResourceViewMode,
    UnknownResourceKind,
};
use crate::queries::{
    FilterValueOptions, QueryError, QueryValues, ResourceListQuery, append_encoded_query,
    filter_query_param, first_non_blank, normalize_filter_values, request_query_map,
    resource_filter_mode,
};
use crate::routing::has_route_set;
use crate::seo::Service as SEOService;

use super::contracts::{ListPageOptions, SEOView, resolve_breadcrumb};
use super::error::RenderingError;
use super::list_vms::{
    ListFiltersVM, ListPaginationVM, ListToolbarVM, ResourceFilterOptionVM, ResourceListPageVM,
};

/// Produces list page view models.
pub struct ListService<E>
where
    E: Send + 'static,
{
    /// Definition registry used to look up list resource schemas.
    resources: Arc<dyn Registry + Send + Sync>,
    /// SEO service computing page metadata for list surfaces.
    seo: SEOService<E>,
    /// Consumer callbacks, filter bounds, and page validator for list pages.
    options: ListPageOptions<E>,
}

impl<E> Clone for ListService<E>
where
    E: Send + 'static,
{
    fn clone(&self) -> Self {
        Self {
            resources: Arc::clone(&self.resources),
            seo: self.seo.clone(),
            options: self.options.clone(),
        }
    }
}

impl<E> ListService<E>
where
    E: Send + 'static,
{
    /// Construct the list page service from the required registry and SEO capability.
    #[must_use]
    pub fn new(
        resources: Arc<dyn Registry + Send + Sync>,
        seo: SEOService<E>,
        options: ListPageOptions<E>,
    ) -> Self {
        Self {
            resources,
            seo,
            options,
        }
    }

    /// Produce the list page for a kind and admitted query.
    ///
    /// The returned effect is lazy and reusable. It resolves the definition, decides
    /// the surface, resolves SEO, assembles the page and invokes the validator in
    /// that order when it runs.
    pub fn list_page<R>(
        &self,
        request: &Request,
        kind: &ResourceKind,
        query: ResourceListQuery,
    ) -> Effect<ResourceListPageVM, RenderingError<E>, R>
    where
        R: Send + Sync + 'static,
    {
        let resources = Arc::clone(&self.resources);
        let seo = self.seo.clone();
        let options = self.options.clone();
        let request = match request.try_clone() {
            Ok(request) => request,
            Err(error) => return effect::effect_die! { defect: effect::Defect::from(error), },
        };
        let kind = kind.clone();
        effect_try_sync! {
            body {
                let mut outcome = None;
                resources
                    .visit_definition(&kind, &mut |definition| {
                        outcome = Some(build_list_page_sync(
                            &request,
                            &kind,
                            definition,
                            query.clone(),
                            &seo,
                            &options,
                        ));
                    })
                    .map_err(RenderingError::Definition)?;
                outcome.unwrap_or_else(|| {
                    Err(RenderingError::Definition(UnknownResourceKind::new(
                        kind.clone(),
                    )))
                })
            },
        }
    }
}

/// Decide the list surface.
fn decide_list_mode(definition: &ResourceDefinition, management: bool) -> ResourceViewMode {
    if management && has_route_set(&definition.management_routes) {
        ResourceViewMode::new(RESOURCE_VIEW_MODE_MANAGE)
    } else {
        ResourceViewMode::new(RESOURCE_VIEW_MODE_LIST)
    }
}

/// Assemble and validate the list page synchronously from one borrowed definition.
fn build_list_page_sync<E: Send + 'static>(
    request: &Request,
    kind: &ResourceKind,
    definition: &ResourceDefinition,
    query: ResourceListQuery,
    seo_service: &SEOService<E>,
    options: &ListPageOptions<E>,
) -> Result<ResourceListPageVM, RenderingError<E>> {
    let management = options
        .is_management_request
        .as_ref()
        .is_some_and(|detect| detect(request));
    let mode = decide_list_mode(definition, management);
    let mut seo = seo_service
        .compute_page(request, kind, &mode)
        .map_err(RenderingError::Seo)?;
    if query.filtered() && !definition.seo.indexable_filtered_list {
        seo.indexable = false;
        seo.included_in_sitemap = false;
    }
    let base_list_path = stage_list_path(request, definition, options);
    let filter_options =
        build_filter_options(request, definition, &query, &base_list_path, options)
            .map_err(RenderingError::Query)?;
    let mut page = ResourceListPageVM {
        kind: kind.clone(),
        mode: mode.clone(),
        title: translate_key(
            request,
            options.translate_key.as_ref(),
            &definition.display.list_title_key,
        ),
        subtitle: translate_key(
            request,
            options.translate_key.as_ref(),
            &definition.display.list_subtitle_key,
        ),
        breadcrumb: resolve_breadcrumb(options.breadcrumb.as_ref(), request, definition, &mode),
        routes: route_set_for_mode(options.route_set_for_mode.as_ref(), definition, &mode),
        query,
        filters: filter_options.clone(),
        toolbar: ListToolbarVM {
            action: base_list_path,
            search_key: ResourceFieldKey::new(RESOURCE_FIELD_KEY_SEARCH),
            search_value: crate::commands::InputBytes::default(),
            sort_key: ResourceFieldKey::new(RESOURCE_FIELD_KEY_SORT),
            sort_value: crate::commands::InputBytes::default(),
        },
        filter_state: ListFiltersVM {
            options: filter_options,
        },
        pagination: ListPaginationVM {
            page: 0,
            page_size: 0,
            total_items: 0,
            total_pages: 1,
            has_prev: false,
            has_next: false,
            prev_href: String::new(),
            next_href: String::new(),
            links: Some(crate::definitions::SharedList::new(Vec::new())),
        },
        sections: Vec::new(),
        seo,
        seo_view: SEOView::none(),
        ..ResourceListPageVM::default()
    };
    page.toolbar.search_value = page.query.search.clone();
    page.toolbar.sort_value = page.query.sort.clone();
    page.pagination.page = page.query.page;
    page.pagination.page_size = page.query.page_size;
    page.pagination.has_prev = page.query.page > 1;
    if let Some(validate) = options.validate_page.as_ref() {
        validate(&mut page).map_err(RenderingError::Consumer)?;
    }
    Ok(page)
}

/// Resolve the base list target.
fn stage_list_path<E: Send + 'static>(
    request: &Request,
    definition: &ResourceDefinition,
    options: &ListPageOptions<E>,
) -> String {
    let routes = options
        .route_set_for_request
        .as_ref()
        .map_or_else(ResourceRouteSet::default, |resolve| {
            resolve(request, definition)
        });
    let route = first_non_blank(&[routes.list, definition.public_routes.list.clone()]);
    options.route_path.as_ref().map_or_else(
        || route.trim().to_owned(),
        |build| build(request, &route, &[]),
    )
}

/// Resolve the routes for the selected surface.
fn route_set_for_mode(
    resolve: Option<&crate::routing::RouteSetForModeResolver>,
    definition: &ResourceDefinition,
    mode: &ResourceViewMode,
) -> ResourceRouteSet {
    resolve.map_or_else(ResourceRouteSet::default, |resolve| {
        resolve(definition, mode)
    })
}

/// Build the declared filter options in declaration/option order.
fn build_filter_options<E: Send + 'static>(
    request: &Request,
    definition: &ResourceDefinition,
    query: &ResourceListQuery,
    base_list_path: &str,
    options: &ListPageOptions<E>,
) -> Result<Vec<ResourceFilterOptionVM>, QueryError> {
    if definition.filters.is_empty() {
        return Ok(Vec::new());
    }
    let mut values = Vec::new();
    let mut parsed_query: Option<QueryValues> = None;
    definition
        .filters
        .with(|filters| -> Result<(), QueryError> {
            for filter in filters {
                if filter.options.is_empty() {
                    continue;
                }
                let active_value = filter_active_value(filter, query);
                let param = filter_query_param(filter);
                let multi_all =
                    resource_filter_mode(filter).as_str() == RESOURCE_FILTER_MODE_MULTI_ALL;
                let base_query = parsed_query.get_or_insert_with(|| request_query_map(request));
                filter
                    .options
                    .with(|declared_options| -> Result<(), QueryError> {
                        for option in declared_options {
                            let option_value = option.value.as_str().to_owned();
                            let href = filter_option_href(
                                base_query,
                                &param,
                                multi_all,
                                &option_value,
                                base_list_path,
                                options.max_filter_values,
                            )?;
                            values.push(ResourceFilterOptionVM {
                                key: filter.key.clone(),
                                active: filter_option_active(
                                    query,
                                    filter,
                                    multi_all,
                                    &option_value,
                                    &active_value,
                                ),
                                value: option_value,
                                href,
                                label: translate_key(
                                    request,
                                    options.translate_key.as_ref(),
                                    &option.label_key,
                                ),
                            });
                        }
                        Ok(())
                    })?;
            }
            Ok(())
        })?;
    Ok(values)
}

/// Resolve the active filter value used by single-value options.
fn filter_active_value(
    filter: &ResourceFilterDefinition,
    query: &ResourceListQuery,
) -> crate::commands::InputBytes {
    let active = query
        .filters
        .get(&filter.key)
        .map_or_default(crate::commands::InputBytes::trim);
    match filter.key.as_str() {
        RESOURCE_FILTER_SEARCH => query.search.clone(),
        RESOURCE_FILTER_SORT => query.sort.clone(),
        _ => {
            if active.is_empty() {
                filter.default_value.as_str().into()
            } else {
                active
            }
        }
    }
}

/// Build one option target, preserving the caller's query.
fn filter_option_href(
    base_query: &QueryValues,
    param: &str,
    multi_all: bool,
    option_value: &str,
    base_list_path: &str,
    max_filter_values: Option<NonZeroUsize>,
) -> Result<String, QueryError> {
    let mut query = base_query.clone();
    if multi_all {
        if option_value.is_empty() {
            query.remove(param.as_bytes());
        } else {
            let mut current = query.get(param.as_bytes()).cloned().unwrap_or_default();
            current.push(option_value.into());
            let normalized = normalize_filter_values(
                &current,
                &FilterValueOptions {
                    sort: true,
                    lowercase: false,
                    max_values: max_filter_values,
                },
            )?;
            query.insert(param.into(), normalized);
        }
    } else if option_value.is_empty() {
        query.remove(param.as_bytes());
    } else {
        query.insert(param.into(), vec![option_value.into()]);
    }
    query.insert(crate::queries::PAGE_QUERY_PARAM.into(), vec!["1".into()]);
    if query.is_empty() {
        Ok(base_list_path.to_owned())
    } else {
        Ok(append_encoded_query(base_list_path, &query))
    }
}

/// Whether one option is active.
fn filter_option_active(
    query: &ResourceListQuery,
    filter: &ResourceFilterDefinition,
    multi_all: bool,
    option_value: &str,
    active_value: &crate::commands::InputBytes,
) -> bool {
    if multi_all {
        if let Some(values) = query.filter_values.get(&filter.key)
            && !values.is_empty()
        {
            return values.iter().any(|value| value == option_value);
        }
        return query.filters.get(&filter.key).is_some_and(|value| {
            let trimmed = crate::validation::trim_unicode_whitespace(value.as_bytes());
            !trimmed.is_empty() && trimmed == option_value.as_bytes()
        });
    }
    !active_value.is_empty() && active_value == option_value
}

/// Resolve one translated key.
fn translate_key(
    request: &Request,
    translate: Option<&crate::localization::TranslateKeyFunc<Request>>,
    key: &str,
) -> String {
    translate.map_or_else(
        || key.trim().to_owned(),
        |translate| translate(request, key),
    )
}

/// Construct the list page service.
#[must_use]
pub fn new_list_service<E>(
    resources: Arc<dyn Registry + Send + Sync>,
    seo: SEOService<E>,
    options: ListPageOptions<E>,
) -> ListService<E>
where
    E: Send + 'static,
{
    ListService::new(resources, seo, options)
}
