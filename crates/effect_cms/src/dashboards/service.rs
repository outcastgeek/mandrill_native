//! Registered dashboard cards and pages, built lazily over consumer callbacks.
use super::{
    DashboardCardVM, DashboardRoutePath, ResourceDashboardPageVM, dashboard_search_query_value,
    helpers::{build_dashboard_actions_sync, resource_dashboard_search_vm_sync},
};
use crate::definitions::{
    RESOURCE_VIEW_MODE_DASHBOARD, Registry, ResourceKind, ResourceViewMode, SharedList,
    UnknownResourceKind,
};
use crate::localization::TranslateKeyFunc;
use crate::queries::ResourceListQuery;
use crate::rendering::RenderingError;
use crate::routing::{ManagementBreadcrumbBuilder, RoutePathBuilder, RouteSetForModeResolver};
use effect::{Effect, effect_sync, effect_try_sync};
use effect_server::Request;
use std::ops::ControlFlow;
use std::sync::Arc;

/// Validate or amend the assembled dashboard page before returning it.
pub type DashboardPageValidator<E> =
    Arc<dyn Fn(&mut ResourceDashboardPageVM) -> Result<(), E> + Send + Sync + 'static>;
/// Optional routing, translation, breadcrumb, and validation hooks for registered dashboards.
pub struct DashboardServiceOptions<E> {
    /// Optional request-aware builder of named route destinations.
    pub route_path: Option<RoutePathBuilder>,
    /// Optional resolver of resource routes for dashboard mode.
    pub route_set_for_mode: Option<RouteSetForModeResolver>,
    /// Optional request-aware lookup for dashboard display keys.
    pub translate_key: Option<TranslateKeyFunc<Request>>,
    /// Optional management breadcrumb builder for dashboard pages.
    pub breadcrumb: Option<ManagementBreadcrumbBuilder>,
    /// Optional validator applied after the dashboard page is assembled.
    pub validate_page: Option<DashboardPageValidator<E>>,
}
impl<E> Clone for DashboardServiceOptions<E> {
    /// Clone shared registry and callback handles.
    fn clone(&self) -> Self {
        Self {
            route_path: self.route_path.clone(),
            route_set_for_mode: self.route_set_for_mode.clone(),
            translate_key: self.translate_key.clone(),
            breadcrumb: self.breadcrumb.clone(),
            validate_page: self.validate_page.clone(),
        }
    }
}
impl<E> Default for DashboardServiceOptions<E> {
    /// Leave optional dashboard route, translation, breadcrumb, and validation hooks absent.
    fn default() -> Self {
        Self {
            route_path: None,
            route_set_for_mode: None,
            translate_key: None,
            breadcrumb: None,
            validate_page: None,
        }
    }
}
/// Registry-backed producer of resource dashboard cards and pages.
pub struct DashboardService<E> {
    /// Shared definition registry supplying dashboard declarations.
    resources: Arc<dyn Registry + Send + Sync>,
    /// Retained route, translation, breadcrumb, and validation callbacks.
    options: DashboardServiceOptions<E>,
}
impl<E> Clone for DashboardService<E> {
    /// Clone shared registry and callback handles.
    fn clone(&self) -> Self {
        Self {
            resources: self.resources.clone(),
            options: self.options.clone(),
        }
    }
}
impl<E: Send + 'static> DashboardService<E> {
    /// Retain the definition registry and dashboard construction hooks.
    #[must_use]
    pub fn new(
        resources: Arc<dyn Registry + Send + Sync>,
        options: DashboardServiceOptions<E>,
    ) -> Self {
        Self { resources, options }
    }
    /// Build navigation cards for definitions with a usable dashboard or fallback list route.
    pub fn cards<R: Send + Sync + 'static>(
        &self,
        request: &Request,
    ) -> Effect<Vec<DashboardCardVM>, RenderingError<E>, R> {
        let service = self.clone();
        let request = match request.try_clone() {
            Ok(request) => request,
            Err(error) => return effect::effect_die! { defect: effect::Defect::from(error), },
        };
        effect_sync! {body:move || {
            let mut cards = Vec::new();
            let _ = service.resources.visit_definitions(&mut |definition| {
                let route = [
                    definition.management_routes.dashboard.as_str(),
                    definition.management_routes.list.as_str(),
                    definition.public_routes.list.as_str(),
                ]
                .into_iter()
                .map(str::trim)
                .find(|value| !value.is_empty())
                .map_or("", |value| value);
                if route.is_empty() {
                    return ControlFlow::Continue(());
                }
                let title = service.first_translated(
                    &request,
                    &definition.display.dashboard_title_key,
                    &definition.display.list_title_key,
                );
                let description = service.first_translated(
                    &request,
                    &definition.display.dashboard_subtitle_key,
                    &definition.display.list_subtitle_key,
                );
                let href = service
                    .options
                    .route_path
                    .as_ref()
                    .map_or_else(|| route.to_owned(), |p| p(&request, route, &[]));
                cards.push(DashboardCardVM {
                    kind: definition.kind.clone(),
                    title,
                    description,
                    href,
                });
                ControlFlow::Continue(())
            });
            cards
        }}
    }
    /// Build a resource dashboard from request search state and declared dashboard actions.
    pub fn page<R: Send + Sync + 'static>(
        &self,
        request: &Request,
        kind: &ResourceKind,
    ) -> Effect<ResourceDashboardPageVM, RenderingError<E>, R> {
        self.build_page(request, kind, None)
    }
    /// Build a resource dashboard with the supplied admitted list query.
    pub fn dashboard_page<R: Send + Sync + 'static>(
        &self,
        request: &Request,
        kind: &ResourceKind,
        query: ResourceListQuery,
    ) -> Effect<ResourceDashboardPageVM, RenderingError<E>, R> {
        self.build_page(request, kind, Some(query))
    }
    /// Look up the definition, project title/routes/search/actions, and run the optional page validator.
    fn build_page<R: Send + Sync + 'static>(
        &self,
        request: &Request,
        kind: &ResourceKind,
        query: Option<ResourceListQuery>,
    ) -> Effect<ResourceDashboardPageVM, RenderingError<E>, R> {
        let service = self.clone();
        let request = match request.try_clone() {
            Ok(request) => request,
            Err(error) => return effect::effect_die! { defect: effect::Defect::from(error), },
        };
        let kind = kind.clone();
        effect_try_sync! {
            body: move || service.build_page_sync(&request, &kind, query.as_ref()),
        }
    }

    /// Translate `primary`, falling back to `secondary` when `primary` trims to empty.
    fn first_translated(&self, request: &Request, primary: &str, secondary: &str) -> String {
        let translate = |key: &str| {
            self.options
                .translate_key
                .as_ref()
                .map_or_else(|| key.trim().to_owned(), |t| t(request, key))
        };
        let first = translate(primary);
        let trimmed = first.trim();
        if !trimmed.is_empty() {
            return trimmed.to_owned();
        }
        translate(secondary).trim().to_owned()
    }

    /// Adapt the configured request-bound route path builder into an optional-request dashboard path builder.
    fn dashboard_route_path(&self) -> Option<DashboardRoutePath> {
        self.options.route_path.clone().map(|p| {
            Arc::new(
                move |request: Option<&Request>, name: &str, params: &[(String, String)]| {
                    request.map_or_else(|| name.trim().to_owned(), |r| p(r, name, params))
                },
            ) as DashboardRoutePath
        })
    }

    /// Synchronously look up the definition, assemble the dashboard page, and run the optional validator.
    fn build_page_sync(
        &self,
        request: &Request,
        kind: &ResourceKind,
        query: Option<&ResourceListQuery>,
    ) -> Result<ResourceDashboardPageVM, RenderingError<E>> {
        let mut built = None;
        self.resources
            .visit_definition(kind, &mut |definition| {
                let mode = ResourceViewMode::new(RESOURCE_VIEW_MODE_DASHBOARD);
                let title = self.first_translated(
                    request,
                    &definition.display.dashboard_title_key,
                    &definition.display.list_title_key,
                );
                let subtitle = self.first_translated(
                    request,
                    &definition.display.dashboard_subtitle_key,
                    &definition.display.list_subtitle_key,
                );
                let breadcrumb = self
                    .options
                    .breadcrumb
                    .as_ref()
                    .map_or_default(|b| b(request, definition, &mode));
                let routes = self
                    .options
                    .route_set_for_mode
                    .as_ref()
                    .map_or_default(|r| r(definition, &mode));
                let path = self.dashboard_route_path();
                let action_items = if query.is_none() {
                    build_dashboard_actions_sync(
                        request,
                        Some(request),
                        definition,
                        path.as_ref(),
                        self.options.translate_key.as_ref(),
                    )
                } else {
                    Vec::new()
                };
                let fallback_query;
                #[allow(clippy::option_if_let_else)]
                let effective_query = if let Some(query) = query {
                    query
                } else {
                    fallback_query = ResourceListQuery {
                        search: dashboard_search_query_value(Some(request)),
                        ..Default::default()
                    };
                    &fallback_query
                };
                let search = resource_dashboard_search_vm_sync(
                    request,
                    Some(request),
                    definition,
                    effective_query,
                    path.as_ref(),
                    self.options.translate_key.as_ref(),
                );
                built = Some(ResourceDashboardPageVM {
                    kind: kind.clone(),
                    mode,
                    title,
                    subtitle,
                    breadcrumb,
                    routes,
                    actions: Some(SharedList::new(action_items)),
                    search,
                    sections: Some(SharedList::new(Vec::new())),
                });
            })
            .map_err(RenderingError::Definition)?;
        let mut page = built
            .ok_or_else(|| RenderingError::Definition(UnknownResourceKind::new(kind.clone())))?;
        if let Some(validate) = self.options.validate_page.as_ref() {
            validate(&mut page).map_err(RenderingError::Consumer)?;
        }
        Ok(page)
    }
}

/// Effectful producer of dashboard navigation cards and per-resource dashboard pages.
pub trait DashboardCapability<E: Send + 'static> {
    /// Build registered dashboard navigation cards for the native request.
    fn cards<R: Send + Sync + 'static>(
        &self,
        request: &Request,
    ) -> Effect<Vec<DashboardCardVM>, RenderingError<E>, R>;
    /// Build the resource dashboard page for the native request and kind.
    fn page<R: Send + Sync + 'static>(
        &self,
        request: &Request,
        kind: &ResourceKind,
    ) -> Effect<ResourceDashboardPageVM, RenderingError<E>, R>;
}
impl<E: Send + 'static> DashboardCapability<E> for DashboardService<E> {
    /// Build registered dashboard navigation cards for the native request.
    fn cards<R: Send + Sync + 'static>(
        &self,
        r: &Request,
    ) -> Effect<Vec<DashboardCardVM>, RenderingError<E>, R> {
        self.cards(r)
    }
    /// Build the resource dashboard page for the native request and kind.
    fn page<R: Send + Sync + 'static>(
        &self,
        r: &Request,
        k: &ResourceKind,
    ) -> Effect<ResourceDashboardPageVM, RenderingError<E>, R> {
        self.page(r, k)
    }
}
impl<E: Send + 'static> DashboardService<E> {
    #[must_use]
    /// Capture shared service clones in the full page builder's dashboard callbacks.
    pub fn callbacks<R: Send + Sync + 'static>(
        &self,
    ) -> crate::rendering::FullDashboardCallbacks<RenderingError<E>, R> {
        let cards = self.clone();
        let page = self.clone();
        crate::rendering::FullDashboardCallbacks {
            cards: Arc::new(move |r| cards.cards(r)),
            page: Arc::new(move |r, k| page.page(r, k)),
        }
    }
}
/// Short alias for the registry-backed dashboard service.
pub type Service<E> = DashboardService<E>;
/// Short alias for dashboard service configuration.
pub type Options<E> = DashboardServiceOptions<E>;

/// Construct a registry-backed dashboard service with the supplied hooks.
#[must_use]
pub fn new_service<E: Send + 'static>(
    resources: Arc<dyn Registry + Send + Sync>,
    options: DashboardServiceOptions<E>,
) -> DashboardService<E> {
    DashboardService::new(resources, options)
}
/// Construct the dashboard capability consumed by complete rendering composition.
#[must_use]
pub fn new_rendering_dashboard<E: Send + 'static>(
    resources: Arc<dyn Registry + Send + Sync>,
    options: DashboardServiceOptions<E>,
) -> DashboardService<E> {
    DashboardService::new(resources, options)
}
