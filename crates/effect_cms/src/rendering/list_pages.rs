//! List page state, frame resolution, page assembly and pagination.
//!
//! The frame resolves the caller's options in the source order: effective page size,
//! the admitted query, the rendering callback, the frame flags and finally
//! pagination. An expected rendering failure or an absent page keeps the empty page,
//! as the source does, while query admission stays lazy. Definition list assembly
//! resolves the list render props and alternate-language links before delegating to
//! the page builder; the items variant builds the supplied items/sections first.

use std::num::NonZeroUsize;
use std::sync::Arc;

use effect::{Effect, effect, effect_map_error, effect_ref, effect_sync, effect_try_sync};
use effect_server::Request;

use crate::definitions::{Registry, ResourceKind, ResourceRouteSet};
use crate::localization::TranslateKeyFunc;
use crate::queries::{
    PAGE_QUERY_PARAM, QueryError, ResourceListQuery, append_encoded_query, first_non_blank,
    request_query_map,
};
use crate::routing::{RoutePathBuilder, optional_route_path};

use super::contracts::{
    DefinitionResourcePageBuilderOptions, FrameBuilderOptions, PageBuilderOptions, SEOView,
};
use super::error::PaginationError;
use super::list_items::{
    FeaturedSectionSplit, ResourceListItemState, ResourceListState,
    build_resource_list_items_for_kind, build_resource_list_sections_for_kind,
};
use super::list_vms::{
    ListFiltersVM, ListPageLinkVM, ListPaginationVM, ResourceListPageVM, ResourceListSectionVM,
};

/// Request, resource and pagination inputs shared by list page builders.
#[derive(Clone, Copy)]
pub struct ResourceListPageContext<'a> {
    /// Request used to resolve the list page.
    pub request: &'a Request,
    /// Resource kind being listed.
    pub kind: &'a ResourceKind,
    /// Whether management filters are available.
    pub manage: bool,
    /// Requested page.
    pub page: i64,
    /// Requested page size, or zero to select the configured default page size.
    pub page_size: i64,
    /// Total item count.
    pub total: i64,
}

/// One supplied list page state.
#[derive(Clone, Debug, Default)]
pub struct ResourceListPageState {
    /// Subtitle override.
    pub subtitle: String,
    /// Optional render props.
    pub seo_view: SEOView,
    /// Whether the caller is logged in.
    pub is_logged_in: bool,
    /// Whether the caller may create.
    pub can_create: bool,
    /// New-resource target.
    pub new_href: String,
    /// Section overrides.
    pub sections: Vec<ResourceListSectionVM>,
}

/// The resolved list frame.
#[derive(Clone, Debug, Default)]
pub struct ResourceListFrame {
    /// The page value.
    pub page_vm: ResourceListPageVM,
    /// Requested page.
    pub page: i64,
    /// Total page count.
    pub total_pages: i64,
    /// Total item count.
    pub total: i64,
    /// Whether the caller is logged in.
    pub is_logged_in: bool,
    /// Whether the caller may create.
    pub can_create: bool,
}

/// Build a list frame.
///
/// The effective page size, query admission, rendering callback, management filter
/// removal and pagination run in that order when the returned effect runs. An
/// expected rendering failure or absent page yields the empty page value.
pub fn build_resource_list_frame<E, R>(
    context: &ResourceListPageContext<'_>,
    is_logged_in: bool,
    can_create: bool,
    options: FrameBuilderOptions<E, R>,
) -> Effect<ResourceListFrame, E, R>
where
    E: From<PaginationError> + From<QueryError> + Send + 'static,
    R: Send + Sync + 'static,
{
    let ResourceListPageContext {
        request,
        kind,
        manage,
        page,
        page_size,
        total,
    } = *context;
    let default_page_size = options.default_page_size;
    let queries = options.queries;
    let rendering = options
        .rendering
        .as_ref()
        .and_then(|callbacks| callbacks.list_page.clone());
    let route_path = options.route_path;
    let request = match request.try_clone() {
        Ok(request) => request,
        Err(error) => return effect::effect_die! { defect: effect::Defect::from(error), },
    };
    let kind = kind.clone();
    effect! {
        let kind = kind.clone();
        let queries = queries.clone();
        let rendering = rendering.clone();
        let route_path = route_path.clone();
        let request = match request.try_clone() { Ok(request) => request, Err(error) => effect::effect_die! { defect: effect::Defect::from(error), }? };
        let query_program = queries.as_ref().map_or_else(|| effect_sync! {
            body { ResourceListQuery::default() }
        }, |source| effect_map_error! {
            program: source.list_query::<R>(&request, &kind),
            map: E::from,
        });
        let query = query_program?;
        let render_program = rendering.as_ref().map(|source| source(&request, &kind, query));
        let mut page_vm = match render_program {
            Some(program) => {
                let selected = effect! { either; program: program, }?;
                match selected {
                    Ok(rendered) => {
                        page_with_management_filters(rendered, manage)
                    }
                    Err(_expected) => ResourceListPageVM::default(),
                }
            }
            None => ResourceListPageVM::default(),
        };
        let pagination_request = match request.try_clone() { Ok(request) => request, Err(error) => effect::effect_die! { defect: effect::Defect::from(error), }? };
        let pagination_routes = page_vm.routes.clone();
        let pagination_route_path = route_path.clone();
        let pagination = effect_try_sync! {
            once;
            body: move || {
                let effective_page_size = resolve_effective_page_size(page_size, default_page_size)?;
                build_resource_list_pagination(
                    &pagination_request,
                    &pagination_routes,
                    page,
                    effective_page_size,
                    total,
                    pagination_route_path.as_ref(),
                )
            },
            on_error: E::from,
        }?;
        let total_pages = pagination.total_pages;
        page_vm.pagination = pagination;
        ResourceListFrame {
            page_vm,
            page,
            total_pages,
            total,
            is_logged_in,
            can_create,
        }
    }
}

/// Build a list page from supplied state.
pub fn build_resource_list_page<E, R>(
    context: &ResourceListPageContext<'_>,
    state: ResourceListPageState,
    options: PageBuilderOptions<E, R>,
) -> Effect<ResourceListPageVM, E, R>
where
    E: From<PaginationError> + From<QueryError> + Send + 'static,
    R: Send + Sync + 'static,
{
    let ResourceListPageContext {
        request,
        kind,
        manage,
        page,
        page_size,
        total,
    } = *context;
    let frames = options.frames;
    let request = match request.try_clone() {
        Ok(request) => request,
        Err(error) => return effect::effect_die! { defect: effect::Defect::from(error), },
    };
    let kind = kind.clone();
    effect! {
        let kind = kind.clone();
        let frames = frames.clone();
        let state = state.clone();
        let route_path = frames.route_path.clone();
        let request = match request.try_clone() { Ok(request) => request, Err(error) => effect::effect_die! { defect: effect::Defect::from(error), }? };
        let frame = build_resource_list_frame(
            &ResourceListPageContext {
                request: &request,
                kind: &kind,
                manage,
                page,
                page_size,
                total,
            },
            state.is_logged_in,
            state.can_create,
            frames,
        )?;
        let mut page_vm = frame.page_vm;
        page_vm.manage_view = manage;
        page_vm.is_logged_in = frame.is_logged_in;
        page_vm.can_create = frame.can_create;
        page_vm.new_href = first_non_blank(&[
            state.new_href,
            optional_route_path(&request, &page_vm.routes.new, route_path.as_ref(), &[]),
        ]);
        page_vm.seo_view = state.seo_view;
        page_vm.subtitle = first_non_blank(&[state.subtitle, page_vm.subtitle]);
        page_vm.sections = state.sections;
        page_vm
    }
}

/// Build a definition-aware list page.
pub fn build_definition_list_page<E, R>(
    context: &ResourceListPageContext<'_>,
    state: ResourceListPageState,
    options: DefinitionResourcePageBuilderOptions<E, R>,
) -> Effect<ResourceListPageVM, E, R>
where
    E: From<PaginationError> + From<QueryError> + Send + 'static,
    R: Send + Sync + 'static,
{
    let ResourceListPageContext {
        request,
        kind,
        manage,
        page,
        page_size,
        total,
    } = *context;
    let request = match request.try_clone() {
        Ok(request) => request,
        Err(error) => return effect::effect_die! { defect: effect::Defect::from(error), },
    };
    let kind = kind.clone();
    effect! {
        let kind = kind.clone();
        let options = options.clone();
        let mut state = state.clone();
        let request = match request.try_clone() { Ok(request) => request, Err(error) => effect::effect_die! { defect: effect::Defect::from(error), }? };
        let pending_seo = match (state.seo_view.is_none(), options.list_seo.as_ref()) {
            (true, Some(resolve)) => Some(resolve(&request, &kind)),
            _ => None,
        };
        let current_seo = state.seo_view.clone();
        let seo_view = match pending_seo {
            Some(resolve) => resolve?,
            None => current_seo,
        };
        state.seo_view = seo_view;
        apply_list_hreflangs(&state.seo_view, &request, &kind, manage, &options)?;
        build_resource_list_page(
            &ResourceListPageContext {
                request: &request,
                kind: &kind,
                manage,
                page,
                page_size,
                total,
            },
            state,
            options.pages,
        )?
    }
}

/// Apply the alternate-language fallback to the shared render props.
///
/// The fallback resolver runs only when the shared props exist, their hreflang list
/// is empty and the route/hreflang/routing callbacks are all supplied, matching the
/// source callback order. The write mutates the shared value in place, so a caller
/// retaining the handle observes the alternates.
fn apply_list_hreflangs<E, R>(
    seo_view: &SEOView,
    request: &Request,
    kind: &ResourceKind,
    manage: bool,
    options: &DefinitionResourcePageBuilderOptions<E, R>,
) -> Effect<(), E, R>
where
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    let Some(view) = seo_view.shared_handle() else {
        return effect_sync! { body { () } };
    };
    let request = match request.try_clone() {
        Ok(request) => request,
        Err(error) => return effect::effect_die! { defect: effect::Defect::from(error), },
    };
    let kind = kind.clone();
    let route_set = options.route_set.clone();
    let hreflang_path = options.hreflang_path.clone();
    let hreflangs_for_path = options.hreflangs_for_path.clone();
    effect! {
        let view = view.clone();
        let kind = kind.clone();
        let route_set = route_set.clone();
        let hreflang_path = hreflang_path.clone();
        let hreflangs_for_path = hreflangs_for_path.clone();
        let request = match request.try_clone() { Ok(request) => request, Err(error) => effect::effect_die! { defect: effect::Defect::from(error), }? };
        let empty = effect! {
            either;
            program: effect_ref! {
                inspect;
                reference: view,
                inspect: |props| props.hreflangs.is_empty(),
            },
        }?;
        if matches!(empty, Ok(true))
            && let (Some(route_set), Some(hreflang_path), Some(hreflangs_for_path)) = (
                route_set.as_ref(),
                hreflang_path.as_ref(),
                hreflangs_for_path.as_ref(),
            )
        {
            let route = route_set(&kind, manage).list;
            if !route.trim().is_empty() {
                let hreflangs = hreflangs_for_path(&request, &hreflang_path(&route));
                let () = effect_ref! {
                    in_place;
                    reference: view.clone(),
                    modify: move |props| {
                        if props.hreflangs.is_empty() {
                            props.hreflangs.clone_from(&hreflangs);
                        }
                    },
                }?;
            }
        }
    }
}

/// Build a definition-aware list page from supplied items.
pub fn build_definition_list_page_with_items<E, R>(
    context: &ResourceListPageContext<'_>,
    resources: Arc<dyn Registry + Send + Sync>,
    items: Vec<ResourceListItemState>,
    featured_split: Option<FeaturedSectionSplit>,
    state: ResourceListPageState,
    translate_key: Option<TranslateKeyFunc<Request>>,
    options: DefinitionResourcePageBuilderOptions<E, R>,
) -> Effect<ResourceListPageVM, E, R>
where
    E: From<PaginationError> + From<QueryError> + Send + 'static,
    R: Send + Sync + 'static,
{
    let ResourceListPageContext {
        request,
        kind,
        manage,
        page,
        page_size,
        total,
    } = *context;
    let request = match request.try_clone() {
        Ok(request) => request,
        Err(error) => return effect::effect_die! { defect: effect::Defect::from(error), },
    };
    let kind = kind.clone();
    effect! {
        let kind = kind.clone();
        let resources = Arc::clone(&resources);
        let items = items.clone();
        let translate_key = translate_key.clone();
        let options = options.clone();
        let kind_for_sections = kind.clone();
        let resources_for_sections = Arc::clone(&resources);
        let items_for_sections = items;
        let translate_for_sections = translate_key.clone();
        let state = state.clone();
        let request = match request.try_clone() { Ok(request) => request, Err(error) => effect::effect_die! { defect: effect::Defect::from(error), }? };
        let request_for_sections = match request.try_clone() { Ok(request) => request, Err(error) => effect::effect_die! { defect: effect::Defect::from(error), }? };
        let sections = effect_sync! {
            body {
                let list_state = ResourceListState {
                    items: build_resource_list_items_for_kind(
                        &*resources_for_sections,
                        &kind_for_sections,
                        &items_for_sections,
                        &request_for_sections,
                        translate_for_sections.as_ref(),
                    ),
                    featured_split,
                    sections: std::collections::BTreeMap::new(),
                };
                build_resource_list_sections_for_kind(
                    &*resources_for_sections,
                    &kind_for_sections,
                    &list_state,
                    &request_for_sections,
                    translate_for_sections.as_ref(),
                )
            }
        }?;
        let mut state = state;
        state.sections = sections;
        build_definition_list_page(
            &ResourceListPageContext {
                request: &request,
                kind: &kind,
                manage,
                page,
                page_size,
                total,
            },
            state,
            options,
        )?
    }
}

/// Resolve the 1-based requested page from a non-negative offset and positive page size.
///
/// # Errors
///
/// Returns [`PaginationError::NonPositivePageSize`] when `page_size <= 0`,
/// [`PaginationError::NegativeOffset`] when `offset < 0`, or
/// [`PaginationError::Overflow`] if adding one overflows `i64`.
pub const fn resource_list_current_page(
    offset: i64,
    page_size: i64,
) -> Result<i64, PaginationError> {
    if page_size <= 0 {
        return Err(PaginationError::NonPositivePageSize { page_size });
    }
    if offset < 0 {
        return Err(PaginationError::NegativeOffset { offset });
    }
    match (offset / page_size).checked_add(1) {
        Some(page) => Ok(page),
        None => Err(PaginationError::Overflow),
    }
}

/// Build the pagination value with validated page bounds and query-preserving links.
///
/// # Errors
///
/// Returns [`PaginationError`] when `page_size <= 0`, `total < 0`, `page` is outside
/// `1..=total_pages`, or page-count arithmetic overflows `i64`.
pub fn build_resource_list_pagination(
    request: &Request,
    routes: &ResourceRouteSet,
    page: i64,
    page_size: i64,
    total: i64,
    route_path: Option<&RoutePathBuilder>,
) -> Result<ListPaginationVM, PaginationError> {
    let pages = calc_total_pages(total, page_size)?;
    if page < 1 || page > pages {
        return Err(PaginationError::PageOutOfRange {
            page,
            total_pages: pages,
        });
    }
    let mut links = Vec::new();
    for current in 1..=pages {
        links.push(ListPageLinkVM {
            page: current,
            href: resource_list_page_href(request, routes, current, route_path),
            current: current == page,
        });
    }
    let previous = if page > 1 {
        resource_list_page_href(request, routes, page - 1, route_path)
    } else {
        String::new()
    };
    let next = if page < pages {
        resource_list_page_href(request, routes, page + 1, route_path)
    } else {
        String::new()
    };
    Ok(ListPaginationVM {
        page,
        page_size,
        total_items: total,
        total_pages: pages,
        has_prev: page > 1,
        has_next: page < pages,
        prev_href: previous,
        next_href: next,
        links: Some(crate::definitions::SharedList::new(links)),
    })
}

/// Build one list page target.
#[must_use]
pub fn resource_list_page_href(
    request: &Request,
    routes: &ResourceRouteSet,
    page: i64,
    route_path: Option<&RoutePathBuilder>,
) -> String {
    let base = optional_route_path(request, &routes.list, route_path, &[]);
    if base.is_empty() {
        return base;
    }
    let mut query = request_query_map(request);
    query.insert(PAGE_QUERY_PARAM.into(), vec![page.to_string().into()]);
    append_encoded_query(&base, &query)
}

/// Compute exact page count for non-negative `total` and positive `page_size`.
pub const fn calc_total_pages(total: i64, page_size: i64) -> Result<i64, PaginationError> {
    if page_size <= 0 {
        return Err(PaginationError::NonPositivePageSize { page_size });
    }
    if total < 0 {
        return Err(PaginationError::NegativeTotal { total });
    }
    if total == 0 {
        return Ok(1);
    }
    let quotient = total / page_size;
    if total % page_size != 0 {
        match quotient.checked_add(1) {
            Some(pages) => Ok(pages),
            None => Err(PaginationError::Overflow),
        }
    } else {
        Ok(quotient)
    }
}

/// Resolve the effective page size from a context value and optional fallback default.
fn resolve_effective_page_size(
    page_size: i64,
    default_page_size: Option<NonZeroUsize>,
) -> Result<i64, PaginationError> {
    if page_size != 0 {
        return Ok(page_size);
    }
    let configured =
        default_page_size.ok_or(PaginationError::NonPositivePageSize { page_size: 0 })?;
    i64::try_from(configured.get()).map_err(|_| PaginationError::Overflow)
}

/// Strip management filter state from a rendered list page when not in management view.
fn page_with_management_filters(rendered: ResourceListPageVM, manage: bool) -> ResourceListPageVM {
    let mut rendered = rendered;
    if !manage {
        rendered.filters = Vec::new();
        rendered.filter_state = ListFiltersVM::default();
    }
    rendered
}
