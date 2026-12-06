//! Registered dashboard cards and pages, built lazily over consumer callbacks.
use super::{
    DashboardCardVM, DashboardRoutePath, ResourceDashboardPageVM, build_dashboard_actions,
    dashboard_search_query_value, resource_dashboard_search_vm,
};
use crate::definitions::{
    RESOURCE_VIEW_MODE_DASHBOARD, Registry, ResourceKind, ResourceViewMode, SharedList,
};
use crate::localization::TranslateKeyFunc;
use crate::queries::{ResourceListQuery, first_non_blank};
use crate::rendering::RenderingError;
use crate::routing::{ManagementBreadcrumbBuilder, RoutePathBuilder, RouteSetForModeResolver};
use effect::{Effect, effect, effect_sync, effect_try_sync};
use effect_server::Request;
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
            let text=|key:&str|service.options.translate_key.as_ref().map_or_else(||key.trim().to_owned(), |t|t(&request,key));
            let mut cards=Vec::new();
            for definition in service.resources.definitions(){
                let route=first_non_blank(&[definition.management_routes.dashboard.clone(),definition.management_routes.list.clone(),definition.public_routes.list.clone()]);
                if route.is_empty(){continue;}
                let title=first_non_blank(&[text(&definition.display.dashboard_title_key),text(&definition.display.list_title_key)]);
                let description=first_non_blank(&[text(&definition.display.dashboard_subtitle_key),text(&definition.display.list_subtitle_key)]);
                let href=service.options.route_path.as_ref().map_or_else(||route.trim().to_owned(), |p|p(&request,&route,&[]));
                cards.push(DashboardCardVM{kind:definition.kind,title,description,href});
            }cards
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
        effect! {
            let service=service.clone();let kind=kind.clone();let query=query.clone();
            let registry=service.resources.clone();let lookup=kind.clone();let request=match request.try_clone() { Ok(request) => request, Err(error) => effect::effect_die! { defect: effect::Defect::from(error), }? };
            let action_requests = if query.is_none() { request.try_clone().and_then(|context| request.try_clone().map(|request| Some((context, request)))) } else { Ok(None) };
            let search_requests = request.try_clone().and_then(|context| request.try_clone().map(|request| (context, request)));
            let action_requests = match action_requests { Ok(requests) => requests, Err(error) => effect::effect_die! { defect: effect::Defect::from(error), }? };
            let (search_context, search_request) = match search_requests { Ok(requests) => requests, Err(error) => effect::effect_die! { defect: effect::Defect::from(error), }? };
            let definition=effect_try_sync! {once;body:move ||registry.definition(&lookup),on_error:RenderingError::Definition} ?;
            let text=|key:&str|service.options.translate_key.as_ref().map_or_else(||key.trim().to_owned(), |t|t(&request,key));
            let mode=ResourceViewMode::new(RESOURCE_VIEW_MODE_DASHBOARD);
            let title=first_non_blank(&[text(&definition.display.dashboard_title_key),text(&definition.display.list_title_key)]);
            let subtitle=first_non_blank(&[text(&definition.display.dashboard_subtitle_key),text(&definition.display.list_subtitle_key)]);
            let breadcrumb=service.options.breadcrumb.as_ref().map_or_default(|b|b(&request,&definition,&mode));
            let routes=service.options.route_set_for_mode.as_ref().map_or_default(|r|r(&definition,&mode));
            let path=service.options.route_path.clone();
            let path:Option<DashboardRoutePath>=path.map(|p|Arc::new(move |request:Option<&Request>,name:&str,params:&[(String,String)]| request.map_or_else(||name.trim().to_owned(), |r|p(r,name,params))) as DashboardRoutePath);
            let action_items = match action_requests {
                Some((context, request)) => build_dashboard_actions(Arc::new(context), Some(request), definition.clone(), path.clone(), service.options.translate_key.clone())?,
                None => Vec::new(),
            };
            let actions = Some(SharedList::new(action_items));
            let query=query.unwrap_or_else(||ResourceListQuery{search:dashboard_search_query_value(Some(&request)),..Default::default()});
            let search=resource_dashboard_search_vm(Arc::new(search_context),Some(search_request),definition,query,path,service.options.translate_key.clone())?;
            let mut page=ResourceDashboardPageVM{kind,mode,title,subtitle,breadcrumb,routes,actions,search,sections:Some(SharedList::new(Vec::new()))};
            let validate=service.options.validate_page.clone();
            effect_try_sync! {once;body:move ||{if let Some(validate)=validate{validate(&mut page).map_err(RenderingError::Consumer)?;}Ok::<_,RenderingError<E>>(page)}} ?
        }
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
pub fn new_service<E: Send + 'static>(
    resources: Arc<dyn Registry + Send + Sync>,
    options: DashboardServiceOptions<E>,
) -> DashboardService<E> {
    DashboardService::new(resources, options)
}
/// Construct the dashboard capability consumed by complete rendering composition.
pub fn new_rendering_dashboard<E: Send + 'static>(
    resources: Arc<dyn Registry + Send + Sync>,
    options: DashboardServiceOptions<E>,
) -> DashboardService<E> {
    DashboardService::new(resources, options)
}
