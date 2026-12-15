//! Full page and SEO adapter wiring over the completed definition services.
use super::{DefinitionServiceSet, ResourceRegistry};
use crate::{definitions, rendering, routing, seo};
use effect::Effect;
use effect_server::Request;
use std::{error::Error, num::NonZeroUsize, sync::Arc};
/// Rendering failure family retained by composed resource page and SEO adapters.
type PageError<E> = rendering::RenderingError<E>;
/// Page size, routing, alternate-language, and SEO overrides for definition-backed pages.
pub struct DefinitionResourcePageOptions<E: Send + 'static, R: Send + Sync + 'static> {
    /// Optional default item count override used when assembling page frames.
    pub default_page_size: Option<NonZeroUsize>,
    /// Optional route-path resolver used by frame and resource-page assembly.
    pub route_path: Option<routing::RoutePathBuilder>,
    /// Optional override of list SEO property resolution.
    pub list_seo: Option<rendering::ResourceSEOPropsResolver<E, R>>,
    /// Optional override of detail SEO property resolution.
    pub detail_seo: Option<rendering::ResourceSEOPropsResolver<E, R>>,
    /// Optional override of resource-kind route lookup.
    pub route_set: Option<rendering::ResourceRouteSetResolver>,
    /// Optional resolver for one localized alternate path.
    pub hreflang_path: Option<rendering::HreflangPathResolver>,
    /// Optional resolver collecting localized alternatives for a path.
    pub hreflangs_for_path: Option<rendering::HreflangsForPathResolver>,
}
impl<E: Send + 'static, R: Send + Sync + 'static> Clone for DefinitionResourcePageOptions<E, R> {
    /// Clone service and callback handles together with owned adapter configuration.
    fn clone(&self) -> Self {
        Self {
            default_page_size: self.default_page_size,
            route_path: self.route_path.clone(),
            list_seo: self.list_seo.clone(),
            detail_seo: self.detail_seo.clone(),
            route_set: self.route_set.clone(),
            hreflang_path: self.hreflang_path.clone(),
            hreflangs_for_path: self.hreflangs_for_path.clone(),
        }
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> Default for DefinitionResourcePageOptions<E, R> {
    /// Leave optional page resolvers and the default page-size override absent.
    fn default() -> Self {
        Self {
            default_page_size: None,
            route_path: None,
            list_seo: None,
            detail_seo: None,
            route_set: None,
            hreflang_path: None,
            hreflangs_for_path: None,
        }
    }
}
impl<E: Error + Send + 'static, R: Send + Sync + 'static> DefinitionServiceSet<E, R> {
    #[must_use]
    /// Bind the service set's query and complete rendering callbacks into frame options.
    pub fn frame_builder_options(
        &self,
        default_page_size: Option<NonZeroUsize>,
        route_path: Option<routing::RoutePathBuilder>,
    ) -> rendering::FullFrameBuilderOptions<PageError<E>, R> {
        rendering::FullFrameBuilderOptions {
            queries: Some(self.queries.clone()),
            rendering: Some(self.rendering.callbacks()),
            default_page_size,
            route_path,
        }
    }
    #[must_use]
    /// Bind frame construction and dashboard callbacks into full page options.
    pub fn page_builder_options(
        &self,
        default_page_size: Option<NonZeroUsize>,
        route_path: Option<routing::RoutePathBuilder>,
    ) -> rendering::FullPageBuilderOptions<PageError<E>, R> {
        rendering::FullPageBuilderOptions {
            frames: self.frame_builder_options(default_page_size, route_path),
            dashboards: Some(self.dashboards.callbacks()),
        }
    }
    #[must_use]
    /// Assemble definition page builders with supplied overrides and composed route/SEO defaults.
    pub fn resource_page_builder_options(
        &self,
        options: DefinitionResourcePageOptions<PageError<E>, R>,
    ) -> rendering::FullDefinitionResourcePageBuilderOptions<PageError<E>, R> {
        let resources = self.resources.clone();
        rendering::FullDefinitionResourcePageBuilderOptions {
            pages: self.page_builder_options(options.default_page_size, options.route_path),
            list_seo: options.list_seo,
            detail_seo: options.detail_seo,
            route_set: options.route_set.or_else(|| {
                Some(Arc::new(move |kind, manage| {
                    routing::resource_route_set_for_kind(Some(resources.as_ref()), kind, manage)
                }))
            }),
            hreflang_path: options.hreflang_path,
            hreflangs_for_path: options.hreflangs_for_path,
        }
    }
    #[must_use]
    /// Bind query and list/detail rendering callbacks into the supplied SEO projection options.
    pub fn resource_seo_props_options(
        &self,
        props: seo::SEOPropsOptions,
    ) -> seo::ResourceRenderingSEOPropsOptions<PageError<E>, R> {
        seo::ResourceSEOPropsOptions {
            queries: Some(self.queries.clone()),
            rendering: Some(self.rendering.callbacks().list_detail),
            props,
        }
    }
    /// Build list SEO properties through the composed query/rendering graph.
    pub fn resource_list_seo_props(
        &self,
        request: &Request,
        kind: &definitions::ResourceKind,
        props: seo::SEOPropsOptions,
    ) -> Effect<seo::SEOProps, PageError<E>, R> {
        seo::resource_list_seo_props(request, kind, &self.resource_seo_props_options(props))
    }
    /// Build detail SEO properties through the composed query/rendering graph.
    pub fn resource_detail_seo_props(
        &self,
        request: &Request,
        kind: &definitions::ResourceKind,
        props: seo::SEOPropsOptions,
    ) -> Effect<seo::SEOProps, PageError<E>, R> {
        seo::resource_detail_seo_props(request, kind, &self.resource_seo_props_options(props))
    }
}
/// Retained definition service graph and defaults for request-time page and SEO adapters.
pub struct DefinitionServiceRuntimeOptions<E: Send + 'static, R: Send + Sync + 'static> {
    /// Constructed definition service graph retained by the runtime.
    pub services: DefinitionServiceSet<E, R>,
    /// Strictly positive default item count used when assembling page frames.
    pub default_page_size: NonZeroUsize,
    /// Optional route-path resolver used by frame and resource-page assembly.
    pub route_path: Option<routing::RoutePathBuilder>,
    /// Resource-page-specific overrides supplemented by runtime defaults.
    pub resource_page: DefinitionResourcePageOptions<PageError<E>, R>,
    /// SEO projection configuration used by runtime-generated SEO resolvers.
    pub seo_props: seo::SEOPropsOptions,
}
/// Runtime alias retaining the complete configured service graph and adapter defaults.
pub type DefinitionServiceRuntime<E, R> = DefinitionServiceRuntimeOptions<E, R>;
impl<E: Send + 'static, R: Send + Sync + 'static> Clone for DefinitionServiceRuntimeOptions<E, R> {
    /// Clone service and callback handles together with owned adapter configuration.
    fn clone(&self) -> Self {
        Self {
            services: self.services.clone(),
            default_page_size: self.default_page_size,
            route_path: self.route_path.clone(),
            resource_page: self.resource_page.clone(),
            seo_props: self.seo_props.clone(),
        }
    }
}
#[must_use]
/// Retain the configured runtime options unchanged.
pub const fn new_definition_service_runtime<E: Send + 'static, R: Send + Sync + 'static>(
    options: DefinitionServiceRuntimeOptions<E, R>,
) -> DefinitionServiceRuntime<E, R> {
    options
}
impl<E: Error + Send + 'static, R: Send + Sync + 'static> DefinitionServiceRuntimeOptions<E, R> {
    #[must_use]
    /// Bind the service set's query and complete rendering callbacks into frame options.
    pub fn frame_builder_options(&self) -> rendering::FullFrameBuilderOptions<PageError<E>, R> {
        self.services
            .frame_builder_options(Some(self.default_page_size), self.route_path.clone())
    }
    #[must_use]
    /// Bind frame construction and dashboard callbacks into full page options.
    pub fn page_builder_options(&self) -> rendering::FullPageBuilderOptions<PageError<E>, R> {
        self.services
            .page_builder_options(Some(self.default_page_size), self.route_path.clone())
    }
    #[must_use]
    /// Assemble definition page builders with supplied overrides and composed route/SEO defaults.
    pub fn resource_page_builder_options(
        &self,
    ) -> rendering::FullDefinitionResourcePageBuilderOptions<PageError<E>, R> {
        let mut options = self.resource_page.clone();
        if options.default_page_size.is_none() {
            options.default_page_size = Some(self.default_page_size);
        }
        if options.route_path.is_none() {
            options.route_path.clone_from(&self.route_path);
        }
        let resolvers = seo::new_resource_seo_props_resolvers(
            self.services
                .resource_seo_props_options(self.seo_props.clone()),
        );
        if options.list_seo.is_none() {
            options.list_seo = Some(resolvers.list);
        }
        if options.detail_seo.is_none() {
            options.detail_seo = Some(resolvers.detail);
        }
        self.services.resource_page_builder_options(options)
    }
    /// Build list SEO properties through the composed query/rendering graph.
    pub fn resource_list_seo_props(
        &self,
        request: &Request,
        kind: &definitions::ResourceKind,
    ) -> Effect<seo::SEOProps, PageError<E>, R> {
        self.services
            .resource_list_seo_props(request, kind, self.seo_props.clone())
    }
    /// Build detail SEO properties through the composed query/rendering graph.
    pub fn resource_detail_seo_props(
        &self,
        request: &Request,
        kind: &definitions::ResourceKind,
    ) -> Effect<seo::SEOProps, PageError<E>, R> {
        self.services
            .resource_detail_seo_props(request, kind, self.seo_props.clone())
    }
    #[must_use]
    /// Clone the runtime's shared resource registry handle.
    pub fn resources(&self) -> ResourceRegistry {
        self.services.resources.clone()
    }
}
