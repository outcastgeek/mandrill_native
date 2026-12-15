//! Eleven canonical platform capabilities; optional services retain source nil semantics.
use super::{
    DefinitionServiceSet, FormService, RenderingService, ResourceRegistry, RouteService,
    ValidationService,
};
use crate::{authoring, commands, dashboards, media, queries, seo, validation};
use std::sync::Arc;
/// Application-supplied routes, authoring and media remain their canonical owner types.
/// Distinct authoring/provider and route-start errors are retained without flattening exits.
pub struct Dependencies<
    E: Send + 'static,
    A: Send + 'static,
    T: Send + 'static,
    X: Send + 'static,
    R: Send + Sync + 'static,
> {
    /// Optional route registration and startup capability.
    pub routes: Option<RouteService<E, X, R>>,
    /// Optional resource definition registry.
    pub resources: Option<ResourceRegistry>,
    /// Optional list/detail query admission service.
    pub queries: Option<queries::QueryService>,
    /// Optional action-validation service.
    pub validation: Option<ValidationService<E, R>>,
    /// Optional form page construction service.
    pub forms: Option<FormService<E, R>>,
    /// Optional full list/detail/dashboard rendering service.
    pub rendering: Option<RenderingService<E>>,
    /// Optional consumer-bound resource command execution service.
    pub commands: Option<commands::CommandService<E, R>>,
    /// Optional resource dashboard construction service.
    pub dashboards: Option<dashboards::DashboardService<E>>,
    /// Optional SEO and sitemap construction service.
    pub seo: Option<seo::Service<E>>,
    /// Optional authoring service preserving distinct authoring and provider failures.
    pub authoring: Option<Arc<dyn authoring::AuthoringService<A, T, R>>>,
    /// Optional consumer media asset service and binder capability.
    pub media_assets: Option<Arc<dyn media::runtime::MediaAssetService<E, R> + Send + Sync>>,
}
impl<
    E: Send + 'static,
    A: Send + 'static,
    T: Send + 'static,
    X: Send + 'static,
    R: Send + Sync + 'static,
> Default for Dependencies<E, A, T, X, R>
{
    /// Leave all eleven optional platform capabilities unselected.
    fn default() -> Self {
        Self {
            routes: None,
            resources: None,
            queries: None,
            validation: None,
            forms: None,
            rendering: None,
            commands: None,
            dashboards: None,
            seo: None,
            authoring: None,
            media_assets: None,
        }
    }
}
impl<
    E: Send + 'static,
    A: Send + 'static,
    T: Send + 'static,
    X: Send + 'static,
    R: Send + Sync + 'static,
> Clone for Dependencies<E, A, T, X, R>
{
    /// Clone selected service and callback handles while preserving absent capabilities.
    fn clone(&self) -> Self {
        Self {
            routes: self.routes.clone(),
            resources: self.resources.clone(),
            queries: self.queries.clone(),
            validation: self.validation.clone(),
            forms: self.forms.clone(),
            rendering: self.rendering.clone(),
            commands: self.commands.clone(),
            dashboards: self.dashboards.clone(),
            seo: self.seo.clone(),
            authoring: self.authoring.clone(),
            media_assets: self.media_assets.clone(),
        }
    }
}
/// Retained set of optional canonical CMS service capabilities exposed through borrowing accessors.
pub struct Platform<
    E: Send + 'static,
    A: Send + 'static,
    T: Send + 'static,
    X: Send + 'static,
    R: Send + Sync + 'static,
> {
    /// Selected service handles retained by the platform.
    dependencies: Dependencies<E, A, T, X, R>,
}
impl<
    E: Send + 'static,
    A: Send + 'static,
    T: Send + 'static,
    X: Send + 'static,
    R: Send + Sync + 'static,
> Clone for Platform<E, A, T, X, R>
{
    /// Clone selected service and callback handles while preserving absent capabilities.
    fn clone(&self) -> Self {
        Self {
            dependencies: self.dependencies.clone(),
        }
    }
}
#[must_use]
/// Retain the supplied service selections without constructing missing capabilities.
pub const fn compose_platform<
    E: Send + 'static,
    A: Send + 'static,
    T: Send + 'static,
    X: Send + 'static,
    R: Send + Sync + 'static,
>(
    dependencies: Dependencies<E, A, T, X, R>,
) -> Platform<E, A, T, X, R> {
    Platform { dependencies }
}
impl<
    E: Send + 'static,
    A: Send + 'static,
    T: Send + 'static,
    X: Send + 'static,
    R: Send + Sync + 'static,
> Platform<E, A, T, X, R>
{
    #[must_use]
    /// Borrow the selected route capability, or report its absence.
    pub const fn routes(&self) -> Option<&RouteService<E, X, R>> {
        self.dependencies.routes.as_ref()
    }
    #[must_use]
    /// Borrow the selected resource registry, or report its absence.
    pub fn resources(&self) -> Option<&ResourceRegistry> {
        self.dependencies.resources.as_ref()
    }
    #[must_use]
    /// Borrow the selected query admission service, or report its absence.
    pub const fn queries(&self) -> Option<&queries::QueryService> {
        self.dependencies.queries.as_ref()
    }
    #[must_use]
    /// Borrow the selected action-validation service, or report its absence.
    pub const fn validation(&self) -> Option<&ValidationService<E, R>> {
        self.dependencies.validation.as_ref()
    }
    #[must_use]
    /// Borrow the selected form page service, or report its absence.
    pub const fn forms(&self) -> Option<&FormService<E, R>> {
        self.dependencies.forms.as_ref()
    }
    #[must_use]
    /// Borrow the selected full page rendering service, or report its absence.
    pub const fn rendering(&self) -> Option<&RenderingService<E>> {
        self.dependencies.rendering.as_ref()
    }
    #[must_use]
    /// Borrow the selected resource command service, or report its absence.
    pub const fn commands(&self) -> Option<&commands::CommandService<E, R>> {
        self.dependencies.commands.as_ref()
    }
    #[must_use]
    /// Borrow the selected dashboard service, or report its absence.
    pub const fn dashboards(&self) -> Option<&dashboards::DashboardService<E>> {
        self.dependencies.dashboards.as_ref()
    }
    #[must_use]
    /// Borrow the selected SEO service, or report its absence.
    pub const fn seo(&self) -> Option<&seo::Service<E>> {
        self.dependencies.seo.as_ref()
    }
    #[must_use]
    /// Borrow the selected authoring capability with its distinct provider error family.
    pub fn authoring(&self) -> Option<&Arc<dyn authoring::AuthoringService<A, T, R>>> {
        self.dependencies.authoring.as_ref()
    }
    #[must_use]
    /// Borrow the selected consumer media asset service, or report its absence.
    pub fn media_assets(
        &self,
    ) -> Option<&Arc<dyn media::runtime::MediaAssetService<E, R> + Send + Sync>> {
        self.dependencies.media_assets.as_ref()
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> DefinitionServiceSet<E, R> {
    /// Like the source service set, this supplies eight definition services and the two
    /// explicit external services. `media_assets` remains available for caller assignment.
    #[must_use]
    pub fn dependencies<A: Send + 'static, T: Send + 'static, X: Send + 'static>(
        &self,
        routes: Option<RouteService<E, X, R>>,
        authoring: Option<Arc<dyn authoring::AuthoringService<A, T, R>>>,
    ) -> Dependencies<E, A, T, X, R> {
        Dependencies {
            routes,
            resources: Some(self.resources.clone()),
            queries: Some(self.queries.clone()),
            validation: Some(self.validation.clone()),
            forms: Some(self.forms.clone()),
            rendering: Some(self.rendering.clone()),
            commands: Some(self.commands.clone()),
            dashboards: Some(self.dashboards.clone()),
            seo: Some(self.seo.clone()),
            authoring,
            media_assets: None,
        }
    }
}
/// Adapt the existing media service to both canonical binder traits. These bind into
/// the very same live maps consumed by validation and commands; no execution is copied.
pub struct MediaAssetServiceBinder<E: Send + 'static, R: Send + Sync + 'static> {
    /// Canonical media service whose binder implementations are delegated directly.
    service: Arc<dyn media::runtime::MediaAssetService<E, R> + Send + Sync>,
}
impl<E: Send + 'static, R: Send + Sync + 'static> MediaAssetServiceBinder<E, R> {
    #[must_use]
    /// Retain the media service for delegation into validation and command binding maps.
    pub fn new(service: Arc<dyn media::runtime::MediaAssetService<E, R> + Send + Sync>) -> Self {
        Self { service }
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> commands::ResourceCommandBinder<E, R>
    for MediaAssetServiceBinder<E, R>
{
    /// Delegate command registration into the caller's live binding map.
    fn bind_resource_commands(&self, bindings: &commands::ResourceCommandBindings<E, R>) {
        self.service.bind_resource_commands(bindings);
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> validation::Binder<commands::CommandInput, E, R>
    for MediaAssetServiceBinder<E, R>
{
    /// Delegate validation registration into the caller's binding map.
    fn bind_resource_validation(
        &self,
        bindings: &mut validation::Bindings<commands::CommandInput, E, R>,
    ) {
        self.service.bind_resource_validation(bindings);
    }
}
