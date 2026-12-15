//! List, detail and dashboard capabilities retained through full composition.
use super::{
    DefinitionResourcePageBuilderOptions, DetailPageOptions, DetailPageValidator, DetailService,
    FrameBuilderOptions, HreflangPathResolver, HreflangsForPathResolver, ListPageOptions,
    ListPageValidator, ListService, PageBuilderOptions, PageVM, RenderingCallbacks, RenderingError,
    RenderingService, ResourceListPageVM, ResourceRouteSetResolver, ResourceSEOPropsResolver,
    Service,
};
use crate::dashboards::{
    DashboardPageValidator, DashboardService, DashboardServiceOptions, ResourceDashboardPageVM,
};
use crate::definitions::{Registry, ResourceKind};
use crate::localization::TranslateKeyFunc;
use crate::queries::{ResourceDetailQuery, ResourceListQuery};
use crate::routing::{
    ManagementBreadcrumbBuilder, RoutePathBuilder, RouteSetForModeResolver,
    RouteSetForRequestResolver,
};
use crate::seo::Service as SEOService;
use effect::Effect;
use effect_server::Request;
use std::num::NonZeroUsize;
use std::sync::Arc;

/// Rendering capability requiring list, detail, and dashboard page construction.
pub trait FullRenderingService<E: Send + 'static>: RenderingService<E> {
    /// Build a resource dashboard page for the supplied request, kind, and admitted list query.
    fn dashboard_page<R: Send + Sync + 'static>(
        &self,
        request: &Request,
        kind: &ResourceKind,
        query: ResourceListQuery,
    ) -> Effect<ResourceDashboardPageVM, RenderingError<E>, R>;
}
/// All three capabilities are required; none is synthesized from an empty page.
pub struct FullService<E: Send + 'static> {
    /// Retained list/detail service or optional complete rendering callbacks.
    pub rendering: Service<E>,
    /// Required dashboard construction service.
    pub dashboard: DashboardService<E>,
}
impl<E: Send + 'static> Clone for FullService<E> {
    /// Clone the retained service or callback handles and owned builder configuration.
    fn clone(&self) -> Self {
        Self {
            rendering: self.rendering.clone(),
            dashboard: self.dashboard.clone(),
        }
    }
}
impl<E: Send + 'static> FullService<E> {
    #[must_use]
    /// Compose existing list/detail rendering with a required dashboard service.
    pub const fn new(rendering: Service<E>, dashboard: DashboardService<E>) -> Self {
        Self {
            rendering,
            dashboard,
        }
    }
    /// Delegate list construction to the retained rendering service.
    pub fn list_page<R: Send + Sync + 'static>(
        &self,
        request: &Request,
        kind: &ResourceKind,
        query: ResourceListQuery,
    ) -> Effect<ResourceListPageVM, RenderingError<E>, R> {
        self.rendering.list_page(request, kind, query)
    }
    /// Delegate detail construction to the retained rendering service.
    pub fn detail_page<R: Send + Sync + 'static>(
        &self,
        request: &Request,
        kind: &ResourceKind,
        query: ResourceDetailQuery,
    ) -> Effect<PageVM, RenderingError<E>, R> {
        self.rendering.detail_page(request, kind, query)
    }
    /// Delegate dashboard construction to the retained dashboard service.
    pub fn dashboard_page<R: Send + Sync + 'static>(
        &self,
        request: &Request,
        kind: &ResourceKind,
        query: ResourceListQuery,
    ) -> Effect<ResourceDashboardPageVM, RenderingError<E>, R> {
        self.dashboard.dashboard_page(request, kind, query)
    }
    #[must_use]
    /// Capture clones of all three services as shareable page-construction callbacks.
    pub fn callbacks<R: Send + Sync + 'static>(
        &self,
    ) -> FullRenderingCallbacks<RenderingError<E>, R> {
        let list = self.clone();
        let detail = self.clone();
        let dashboard = self.clone();
        FullRenderingCallbacks {
            list_detail: RenderingCallbacks {
                list_page: Some(Arc::new(move |r, k, q| list.list_page(r, k, q))),
                detail_page: Some(Arc::new(move |r, k, q| detail.detail_page(r, k, q))),
            },
            dashboard_page: Arc::new(move |r, k, q| dashboard.dashboard_page(r, k, q)),
        }
    }
}
impl<E: Send + 'static> RenderingService<E> for FullService<E> {
    /// Forward list construction through the composed service.
    fn list_page<R: Send + Sync + 'static>(
        &self,
        r: &Request,
        k: &ResourceKind,
        q: ResourceListQuery,
    ) -> Effect<ResourceListPageVM, RenderingError<E>, R> {
        self.list_page(r, k, q)
    }
    /// Forward detail construction through the composed service.
    fn detail_page<R: Send + Sync + 'static>(
        &self,
        r: &Request,
        k: &ResourceKind,
        q: ResourceDetailQuery,
    ) -> Effect<PageVM, RenderingError<E>, R> {
        self.detail_page(r, k, q)
    }
}
impl<E: Send + 'static> FullRenderingService<E> for FullService<E> {
    /// Build a resource dashboard page for the supplied request, kind, and admitted list query.
    fn dashboard_page<R: Send + Sync + 'static>(
        &self,
        r: &Request,
        k: &ResourceKind,
        q: ResourceListQuery,
    ) -> Effect<ResourceDashboardPageVM, RenderingError<E>, R> {
        self.dashboard_page(r, k, q)
    }
}
/// Shareable dashboard builder accepting the request, resource kind, and list query.
pub type RenderingDashboardPageSource<E, R> = Arc<
    dyn Fn(&Request, &ResourceKind, ResourceListQuery) -> Effect<ResourceDashboardPageVM, E, R>
        + Send
        + Sync
        + 'static,
>;
/// List/detail callbacks together with a required dashboard builder.
pub struct FullRenderingCallbacks<E: Send + 'static, R: Send + Sync + 'static> {
    /// Callbacks used by core list and detail page builders.
    pub list_detail: RenderingCallbacks<E, R>,
    /// Required dashboard builder accepting an admitted list query.
    pub dashboard_page: RenderingDashboardPageSource<E, R>,
}
impl<E: Send + 'static, R: Send + Sync + 'static> Clone for FullRenderingCallbacks<E, R> {
    /// Clone the retained service or callback handles and owned builder configuration.
    fn clone(&self) -> Self {
        Self {
            list_detail: self.list_detail.clone(),
            dashboard_page: self.dashboard_page.clone(),
        }
    }
}
/// Query, route, and complete rendering dependencies for frame construction.
pub struct FullFrameBuilderOptions<E: Send + 'static, R: Send + Sync + 'static> {
    /// Optional query service used during frame assembly.
    pub queries: Option<crate::queries::QueryService>,
    /// Retained list/detail service or optional complete rendering callbacks.
    pub rendering: Option<FullRenderingCallbacks<E, R>>,
    /// Optional default page size passed to frame construction.
    pub default_page_size: Option<NonZeroUsize>,
    /// Optional resolver for resource route paths.
    pub route_path: Option<RoutePathBuilder>,
}
impl<E: Send + 'static, R: Send + Sync + 'static> FullFrameBuilderOptions<E, R> {
    #[must_use]
    /// Project the list/detail builder dependencies into the corresponding core options.
    pub fn core(&self) -> FrameBuilderOptions<E, R> {
        FrameBuilderOptions {
            queries: self.queries.clone(),
            rendering: self.rendering.as_ref().map(|r| r.list_detail.clone()),
            default_page_size: self.default_page_size,
            route_path: self.route_path.clone(),
        }
    }
}
/// Frame construction options with optional dashboard navigation callbacks.
pub struct FullPageBuilderOptions<E: Send + 'static, R: Send + Sync + 'static> {
    /// Frame-construction dependencies shared with core page assembly.
    pub frames: FullFrameBuilderOptions<E, R>,
    /// Optional sources for dashboard cards and pages.
    pub dashboards: Option<FullDashboardCallbacks<E, R>>,
}
/// Effectful source of dashboard navigation cards for a request.
pub type DashboardCardsSource<E, R> = Arc<
    dyn Fn(&Request) -> Effect<Vec<crate::dashboards::DashboardCardVM>, E, R>
        + Send
        + Sync
        + 'static,
>;
/// Effectful source of a dashboard page for a request and resource kind.
pub type DashboardPageSource<E, R> = Arc<
    dyn Fn(&Request, &ResourceKind) -> Effect<ResourceDashboardPageVM, E, R>
        + Send
        + Sync
        + 'static,
>;
/// Required sources for dashboard navigation cards and resource dashboard pages.
pub struct FullDashboardCallbacks<E: Send + 'static, R: Send + Sync + 'static> {
    /// Effectful dashboard card source.
    pub cards: DashboardCardsSource<E, R>,
    /// Effectful resource dashboard page source.
    pub page: DashboardPageSource<E, R>,
}
impl<E: Send + 'static, R: Send + Sync + 'static> FullPageBuilderOptions<E, R> {
    #[must_use]
    /// Project the list/detail builder dependencies into the corresponding core options.
    pub fn core(&self) -> PageBuilderOptions<E, R> {
        PageBuilderOptions {
            frames: self.frames.core(),
        }
    }
}
/// Full page composition options with definition-backed routing and SEO resolution.
pub struct FullDefinitionResourcePageBuilderOptions<E: Send + 'static, R: Send + Sync + 'static> {
    /// Page-building dependencies, including full dashboard composition.
    pub pages: FullPageBuilderOptions<E, R>,
    /// Optional SEO properties resolver for list pages.
    pub list_seo: Option<ResourceSEOPropsResolver<E, R>>,
    /// Optional SEO properties resolver for detail pages.
    pub detail_seo: Option<ResourceSEOPropsResolver<E, R>>,
    /// Optional resolver supplying the resource route set.
    pub route_set: Option<ResourceRouteSetResolver>,
    /// Optional resolver for a localized alternate path.
    pub hreflang_path: Option<HreflangPathResolver>,
    /// Optional resolver collecting language alternatives for a path.
    pub hreflangs_for_path: Option<HreflangsForPathResolver>,
}
impl<E: Send + 'static, R: Send + Sync + 'static> FullDefinitionResourcePageBuilderOptions<E, R> {
    #[must_use]
    /// Project the list/detail builder dependencies into the corresponding core options.
    pub fn core(&self) -> DefinitionResourcePageBuilderOptions<E, R> {
        DefinitionResourcePageBuilderOptions {
            pages: self.pages.core(),
            list_seo: self.list_seo.clone(),
            detail_seo: self.detail_seo.clone(),
            route_set: self.route_set.clone(),
            hreflang_path: self.hreflang_path.clone(),
            hreflangs_for_path: self.hreflangs_for_path.clone(),
        }
    }
}
/// Shared route, translation, breadcrumb, and page-validation hooks for definition rendering.
pub struct RenderingServiceOptions<E: Send + 'static> {
    /// Optional classifier selecting management request behavior.
    pub is_management_request: Option<crate::routing::ManagementRequestDetector>,
    /// Optional request-dependent route-set resolver.
    pub route_set_for_request: Option<RouteSetForRequestResolver>,
    /// Optional view-mode-dependent route-set resolver.
    pub route_set_for_mode: Option<RouteSetForModeResolver>,
    /// Optional resolver for resource route paths.
    pub route_path: Option<RoutePathBuilder>,
    /// Optional builder for management breadcrumb trails.
    pub breadcrumb: Option<ManagementBreadcrumbBuilder>,
    /// Optional request-aware translation lookup.
    pub translate_key: Option<TranslateKeyFunc<Request>>,
    /// Optional validation hook applied to assembled list pages.
    pub validate_list_page: Option<ListPageValidator<E>>,
    /// Optional validation hook applied to assembled detail pages.
    pub validate_detail_page: Option<DetailPageValidator<E>>,
    /// Optional validation hook applied to assembled dashboard pages.
    pub validate_dashboard_page: Option<DashboardPageValidator<E>>,
    /// Optional explicit upper bound on multi-value filter items; `None` imposes no artificial cap.
    pub max_filter_values: Option<NonZeroUsize>,
}
/// Compose list, detail, and dashboard services over the same resource registry and supplied hooks.
#[must_use]
pub fn new_definition_rendering_service<E: Send + 'static>(
    resources: Arc<dyn Registry + Send + Sync>,
    seo: SEOService<E>,
    options: RenderingServiceOptions<E>,
) -> FullService<E> {
    let list = ListPageOptions {
        is_management_request: options.is_management_request.clone(),
        route_set_for_request: options.route_set_for_request,
        route_set_for_mode: options.route_set_for_mode.clone(),
        route_path: options.route_path.clone(),
        breadcrumb: options.breadcrumb.clone(),
        translate_key: options.translate_key.clone(),
        validate_page: options.validate_list_page,
        max_filter_values: options.max_filter_values,
    };
    let detail = DetailPageOptions {
        is_management_request: options.is_management_request,
        route_set_for_mode: options.route_set_for_mode.clone(),
        breadcrumb: options.breadcrumb.clone(),
        translate_key: options.translate_key.clone(),
        validate_page: options.validate_detail_page,
    };
    let dashboard = DashboardService::new(
        resources.clone(),
        DashboardServiceOptions {
            route_path: options.route_path,
            route_set_for_mode: options.route_set_for_mode,
            translate_key: options.translate_key,
            breadcrumb: options.breadcrumb,
            validate_page: options.validate_dashboard_page,
        },
    );
    FullService::new(
        Service::new(
            ListService::new(resources.clone(), seo.clone(), list),
            DetailService::new(resources, seo, detail),
        ),
        dashboard,
    )
}

impl<E: Send + 'static, R: Send + Sync + 'static> Clone for FullFrameBuilderOptions<E, R> {
    /// Clone the retained service or callback handles and owned builder configuration.
    fn clone(&self) -> Self {
        Self {
            queries: self.queries.clone(),
            rendering: self.rendering.clone(),
            default_page_size: self.default_page_size,
            route_path: self.route_path.clone(),
        }
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> Default for FullFrameBuilderOptions<E, R> {
    /// Start with absent optional capabilities and no default page-size override.
    fn default() -> Self {
        Self {
            queries: None,
            rendering: None,
            default_page_size: None,
            route_path: None,
        }
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> Clone for FullDashboardCallbacks<E, R> {
    /// Clone the retained service or callback handles and owned builder configuration.
    fn clone(&self) -> Self {
        Self {
            cards: self.cards.clone(),
            page: self.page.clone(),
        }
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> Clone for FullPageBuilderOptions<E, R> {
    /// Clone the retained service or callback handles and owned builder configuration.
    fn clone(&self) -> Self {
        Self {
            frames: self.frames.clone(),
            dashboards: self.dashboards.clone(),
        }
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> Default for FullPageBuilderOptions<E, R> {
    /// Start with absent optional capabilities and zero-valued page-size configuration where applicable.
    fn default() -> Self {
        Self {
            frames: FullFrameBuilderOptions::default(),
            dashboards: None,
        }
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> Clone
    for FullDefinitionResourcePageBuilderOptions<E, R>
{
    /// Clone the retained service or callback handles and owned builder configuration.
    fn clone(&self) -> Self {
        Self {
            pages: self.pages.clone(),
            list_seo: self.list_seo.clone(),
            detail_seo: self.detail_seo.clone(),
            route_set: self.route_set.clone(),
            hreflang_path: self.hreflang_path.clone(),
            hreflangs_for_path: self.hreflangs_for_path.clone(),
        }
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> Default
    for FullDefinitionResourcePageBuilderOptions<E, R>
{
    /// Start with absent optional capabilities and zero-valued page-size configuration where applicable.
    fn default() -> Self {
        Self {
            pages: FullPageBuilderOptions::default(),
            list_seo: None,
            detail_seo: None,
            route_set: None,
            hreflang_path: None,
            hreflangs_for_path: None,
        }
    }
}
impl<E: Send + 'static> Default for RenderingServiceOptions<E> {
    /// Start with absent optional capabilities and zero-valued page-size configuration where applicable.
    fn default() -> Self {
        Self {
            is_management_request: None,
            route_set_for_request: None,
            route_set_for_mode: None,
            route_path: None,
            breadcrumb: None,
            translate_key: None,
            validate_list_page: None,
            validate_detail_page: None,
            validate_dashboard_page: None,
            max_filter_values: None,
        }
    }
}
impl<E: Send + 'static> Clone for RenderingServiceOptions<E> {
    /// Clone the retained service or callback handles and owned builder configuration.
    fn clone(&self) -> Self {
        Self {
            is_management_request: self.is_management_request.clone(),
            route_set_for_request: self.route_set_for_request.clone(),
            route_set_for_mode: self.route_set_for_mode.clone(),
            route_path: self.route_path.clone(),
            breadcrumb: self.breadcrumb.clone(),
            translate_key: self.translate_key.clone(),
            validate_list_page: self.validate_list_page.clone(),
            validate_detail_page: self.validate_detail_page.clone(),
            validate_dashboard_page: self.validate_dashboard_page.clone(),
            max_filter_values: self.max_filter_values,
        }
    }
}
