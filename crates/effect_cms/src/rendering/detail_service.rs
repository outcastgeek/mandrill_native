//! The W4 detail page service and its prepared stages.
//!
//! One page call resolves the registered definition, decides the detail or
//! management-edit surface, resolves the SEO value through the SEO owner and
//! assembles the page before offering the exact value to the consumer's validator.
//! The stages are private prepared values consumed by the next stage, so the SEO
//! callback runs at most once per page call and no caller can forge or substitute a
//! stage. The detail query is part of the service contract and is not read, as in the
//! source workflow. Every step stays lazy inside the returned [`Effect`].

use std::sync::Arc;

use effect::{Effect, effect_try_sync};
use effect_server::Request;

use crate::definitions::{
    RESOURCE_VIEW_MODE_DETAIL, RESOURCE_VIEW_MODE_EDIT, Registry, ResourceDefinition, ResourceKind,
    ResourceRouteSet, ResourceViewMode, SharedMap, UnknownResourceKind,
};
use crate::queries::ResourceDetailQuery;
use crate::routing::has_route_set;
use crate::seo::Service as SEOService;

use super::contracts::{DetailPageOptions, SEOView, resolve_breadcrumb};
use super::detail_vms::{ExtrasVM, PageVM};
use super::error::RenderingError;

/// Produces detail page view models.
pub struct DetailService<E>
where
    E: Send + 'static,
{
    /// Definition registry used to look up detail resource schemas.
    resources: Arc<dyn Registry + Send + Sync>,
    /// SEO service computing page metadata for detail surfaces.
    seo: SEOService<E>,
    /// Consumer callbacks and page validator for detail pages.
    options: DetailPageOptions<E>,
}

impl<E> Clone for DetailService<E>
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

impl<E> DetailService<E>
where
    E: Send + 'static,
{
    /// Construct the detail page service from the required registry and SEO capability.
    #[must_use]
    pub fn new(
        resources: Arc<dyn Registry + Send + Sync>,
        seo: SEOService<E>,
        options: DetailPageOptions<E>,
    ) -> Self {
        Self {
            resources,
            seo,
            options,
        }
    }

    /// Produce the detail page for a kind and admitted query.
    ///
    /// The query is part of the source service contract and is not read by this
    /// workflow. The returned effect is lazy and reusable.
    pub fn detail_page<R>(
        &self,
        request: &Request,
        kind: &ResourceKind,
        _query: ResourceDetailQuery,
    ) -> Effect<PageVM, RenderingError<E>, R>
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
                        outcome = Some(build_detail_page_sync(
                            &request, &kind, definition, &seo, &options,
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

/// Decide the detail surface.
fn decide_detail_mode(definition: &ResourceDefinition, management: bool) -> ResourceViewMode {
    if management && has_route_set(&definition.management_routes) {
        ResourceViewMode::new(RESOURCE_VIEW_MODE_EDIT)
    } else {
        ResourceViewMode::new(RESOURCE_VIEW_MODE_DETAIL)
    }
}

/// Assemble and validate the detail page synchronously from one borrowed definition.
fn build_detail_page_sync<E: Send + 'static>(
    request: &Request,
    kind: &ResourceKind,
    definition: &ResourceDefinition,
    seo: &SEOService<E>,
    options: &DetailPageOptions<E>,
) -> Result<PageVM, RenderingError<E>> {
    let management = options
        .is_management_request
        .as_ref()
        .is_some_and(|detect| detect(request));
    let mode = decide_detail_mode(definition, management);
    let seo_vm = seo
        .compute_page(request, kind, &mode)
        .map_err(RenderingError::Seo)?;
    let routes = options
        .route_set_for_mode
        .as_ref()
        .map_or_else(ResourceRouteSet::default, |resolve| {
            resolve(definition, &mode)
        });
    let title = options.translate_key.as_ref().map_or_else(
        || definition.display.detail_title_key.trim().to_owned(),
        |translate| translate(request, &definition.display.detail_title_key),
    );
    let mut page = PageVM {
        kind: kind.clone(),
        mode: mode.clone(),
        title,
        breadcrumb: resolve_breadcrumb(options.breadcrumb.as_ref(), request, definition, &mode),
        routes,
        sections: Vec::new(),
        extras: ExtrasVM {
            links: Some(SharedMap::default()),
        },
        seo: seo_vm,
        seo_view: SEOView::none(),
        ..PageVM::default()
    };
    if let Some(validate) = options.validate_page.as_ref() {
        validate(&mut page).map_err(RenderingError::Consumer)?;
    }
    Ok(page)
}

/// Construct the detail page service.
#[must_use]
pub fn new_detail_service<E>(
    resources: Arc<dyn Registry + Send + Sync>,
    seo: SEOService<E>,
    options: DetailPageOptions<E>,
) -> DetailService<E>
where
    E: Send + 'static,
{
    DetailService::new(resources, seo, options)
}
