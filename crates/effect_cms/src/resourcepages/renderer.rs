//! Concrete page publication over canonical page values and optional consumer shells.
use effect_server::Request;
use maud::Markup;
use std::{collections::BTreeMap, sync::Arc};

/// Resolve the CSRF token from the request used to render a form.
type ResourceCSRFTokenResolver = Arc<dyn Fn(&Request) -> String + Send + Sync>;
/// Translate a key with ordered string substitutions.
type ResourceTranslationArgs = Arc<dyn Fn(&str, &[String]) -> String + Send + Sync>;
use super::{
    ResourceBreadcrumbRenderer, ResourceFormActionsRenderer, ResourceFormAttributesBuilder,
    ResourceFormRenderOptions, ResourceMediaRootsRenderer, ResourcePageShellOptions,
    ResourceRenderContext, ResourceSectionContainerID, ResourceTextRenderer,
    management_form_submit_actions, resource_dashboard_page_content, resource_detail_page_content,
    resource_field_name, resource_form_localized_tabs, resource_form_page_content,
    resource_list_page_content, resource_page_title,
};
use crate::{
    dashboards::ResourceDashboardPageVM,
    definitions::{ResourceKind, ResourceSectionKey},
    forms::{
        ResourceFieldVM, ResourceFormPageVM, localized_authoring_form_attributes_for_widgets,
        localized_form_error_alert, localized_live_submit_alerts, localized_tabs,
    },
    localization::TranslateKeyFunc,
    rendering::{ResourceDetailPageVM, ResourceListPageVM, SEOView},
};

#[derive(Clone, Default)]
/// Request, title, and SEO metadata supplied to an optional page layout.
pub struct ResourcePageLayoutProps<'a> {
    /// Request made available to the layout, when rendering has one.
    pub request: Option<&'a Request>,
    /// Resolved page title presented to the layout.
    pub title: String,
    /// SEO projection supplied by the page being rendered.
    pub seo: SEOView,
}
/// Optionally wrap rendered page content; returning `None` retains the original body.
pub type ResourcePageLayoutRenderer =
    Arc<dyn Fn(&ResourcePageLayoutProps, Markup) -> Option<Markup> + Send + Sync>;
/// Consumer component alias for the optional page-layout callback.
pub type ResourcePageLayoutComponent = ResourcePageLayoutRenderer;
/// Override a typed page using its request context and shell options, or decline with `None`.
pub type ResourcePageOverride<P> = Arc<
    dyn for<'a> Fn(ResourceRenderContext<'a>, &P, &ResourcePageShellOptions) -> Option<Markup>
        + Send
        + Sync,
>;
#[derive(Clone, Default)]
/// Consumer overrides and shared shell dependencies used for all resource page kinds.
pub struct ResourcePageRendererOptions {
    /// Optional request-bound token resolver for form shells.
    pub csrf_token: Option<ResourceCSRFTokenResolver>,
    /// Name of the form field carrying the CSRF token.
    pub csrf_field_name: String,
    /// Optional form-page override; declining selects canonical rendering.
    pub form_page: Option<ResourcePageOverride<ResourceFormPageVM>>,
    /// Optional list-page override; declining selects canonical rendering.
    pub list_page: Option<ResourcePageOverride<ResourceListPageVM>>,
    /// Optional detail-page override; declining selects canonical rendering.
    pub detail_page: Option<ResourcePageOverride<ResourceDetailPageVM>>,
    /// Optional dashboard-page override; declining selects canonical rendering.
    pub dashboard_page: Option<ResourcePageOverride<ResourceDashboardPageVM>>,
    /// Optional breadcrumb renderer forwarded to page shells.
    pub breadcrumb: Option<ResourceBreadcrumbRenderer>,
    /// Optional status renderer; absence uses the localized canonical alert.
    pub status_alert: Option<ResourceTextRenderer<'static>>,
    /// Optional live-submit renderer; absence uses canonical localized alerts.
    pub live_submit_alerts: Option<ResourceTextRenderer<'static>>,
    /// Optional submit-action renderer; absence uses management form actions.
    pub form_submit_actions: Option<ResourceFormActionsRenderer>,
    /// Optional media-root renderer; absence uses canonical media modal roots.
    pub media_modal_roots: Option<ResourceMediaRootsRenderer>,
    /// Optional form attribute builder; absence selects localized-authoring attributes.
    pub form_attributes: Option<ResourceFormAttributesBuilder>,
    /// Field and widget rendering callbacks, supplemented with canonical localized tabs and attachment management.
    pub form_render_options: ResourceFormRenderOptions<'static>,
    /// Optional resolver for section container element IDs.
    pub section_container_id: Option<ResourceSectionContainerID>,
    /// Optional outer layout applied to canonical page content.
    pub layout: Option<ResourcePageLayoutRenderer>,
    /// Optional request-aware translation lookup.
    pub translate_key: Option<TranslateKeyFunc<Request>>,
    /// Optional translation lookup with string arguments.
    pub translate_args: Option<ResourceTranslationArgs>,
}
#[derive(Clone)]
/// Configured publisher applying page overrides before the canonical page renderers.
pub struct ResourcePageRenderer {
    /// Retained consumer overrides, shell callbacks, and translation hooks.
    options: ResourcePageRendererOptions,
}
#[derive(Debug)]
/// Typed failure preventing a resource page from producing its required form markup.
pub enum ResourceRenderError {
    /// The named field has no prepared editor component.
    MissingTypedEditor(
        /// Field name whose typed editor could not be found.
        String,
    ),
    /// The named textarea or collection field has non-positive `rows` and no configured default.
    MissingTextareaRows(
        /// Field name requiring an explicit positive textarea row count.
        String,
    ),
}
impl std::fmt::Display for ResourceRenderError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::MissingTypedEditor(name) => {
                write!(f, "field {name}: typed editor component is required")
            }
            Self::MissingTextareaRows(name) => {
                write!(f, "field {name}: explicit textarea row count is required")
            }
        }
    }
}
impl std::error::Error for ResourceRenderError {}
/// Extract the prepared editor markup required for a typed-value form field.
///
/// # Errors
/// Returns `MissingTypedEditor` with the field name when no prepared editor is supplied.
pub fn prepared_field_editor(field: &ResourceFieldVM) -> Result<Markup, ResourceRenderError> {
    field
        .prepared_editor
        .clone()
        .ok_or_else(|| ResourceRenderError::MissingTypedEditor(resource_field_name(field)))
}
impl ResourcePageRenderer {
    #[must_use]
    /// Retain the supplied rendering dependencies without rendering a page.
    pub const fn new(options: ResourcePageRendererOptions) -> Self {
        Self { options }
    }
    /// Borrow the request and configured translation callbacks into a rendering context.
    fn context<'a>(&'a self, request: &'a Request) -> ResourceRenderContext<'a> {
        ResourceRenderContext {
            request: Some(request),
            translate: self.options.translate_key.as_ref(),
            translate_args: self.options.translate_args.as_deref(),
        }
    }
    #[must_use]
    /// Build request-bound shell options, supplying canonical alerts, actions, media roots, and form attributes when absent.
    pub fn shell_options<'a>(&self, request: &'a Request) -> ResourcePageShellOptions<'a> {
        let o = &self.options;
        let req = request;
        let key = o.translate_key.clone();
        let status: Option<ResourceTextRenderer<'a>> = o.status_alert.clone();
        let status = status.or_else(|| {
            Some(Arc::new(move |message: &str| {
                localized_form_error_alert(req, key.as_ref(), message)
            }) as ResourceTextRenderer)
        });
        let req = request;
        let key = o.translate_key.clone();
        let live: Option<ResourceTextRenderer<'a>> = o.live_submit_alerts.clone();
        let live = live.or_else(|| {
            Some(
                Arc::new(move |class: &str| localized_live_submit_alerts(req, key.as_ref(), class))
                    as ResourceTextRenderer,
            )
        });
        ResourcePageShellOptions {
            inline_media_actions: false,
            csrf_token: o.csrf_token.as_ref().map_or_default(|f| f(request)),
            csrf_field_name: o.csrf_field_name.clone(),
            breadcrumb: o.breadcrumb.clone(),
            status_alert: status,
            live_submit_alerts: live,
            form_submit_actions: o
                .form_submit_actions
                .clone()
                .or_else(|| Some(Arc::new(management_form_submit_actions))),
            media_modal_roots: o
                .media_modal_roots
                .clone()
                .or_else(|| Some(Arc::new(crate::media::presentation::media_modal_roots))),
            form_attributes: o
                .form_attributes
                .clone()
                .or_else(|| Some(Arc::new(default_resource_form_page_attributes))),
            form_render_options: default_form_render_options(
                request,
                o.translate_key.clone(),
                o.form_render_options.clone(),
            ),
            section_container_id: o.section_container_id.clone(),
        }
    }
    /// Render the form override when accepted, otherwise render canonical form content through the configured layout.
    ///
    /// # Errors
    /// Returns [`ResourceRenderError`] when default form rendering requires an unavailable editor or textarea row count.
    pub fn form_page(
        &self,
        request: &Request,
        page: &ResourceFormPageVM,
    ) -> Result<Markup, ResourceRenderError> {
        let options = self.shell_options(request);
        let c = self.context(request);
        if let Some(render) = &self.options.form_page
            && let Some(component) = render(c, page, &options)
        {
            return Ok(component);
        }
        managed_resource_form_page(c, page, &options, self.options.layout.as_ref())
    }
    #[must_use]
    /// Render the list override when accepted, otherwise render canonical list content through the configured layout.
    pub fn list_page(&self, request: &Request, page: &ResourceListPageVM) -> Markup {
        let o = self.shell_options(request);
        let c = self.context(request);
        if let Some(render) = &self.options.list_page
            && let Some(component) = render(c, page, &o)
        {
            return component;
        }
        managed_resource_list_page(c, page, &o, self.options.layout.as_ref())
    }
    #[must_use]
    /// Render the detail override when accepted, otherwise render canonical detail content through the configured layout.
    pub fn detail_page(&self, request: &Request, page: &ResourceDetailPageVM) -> Markup {
        let o = self.shell_options(request);
        let c = self.context(request);
        if let Some(render) = &self.options.detail_page
            && let Some(component) = render(c, page, &o)
        {
            return component;
        }
        managed_resource_detail_page(c, page, &o, self.options.layout.as_ref())
    }
    #[must_use]
    /// Render the dashboard override when accepted, otherwise render canonical dashboard content through the configured layout.
    pub fn dashboard_page(&self, request: &Request, page: &ResourceDashboardPageVM) -> Markup {
        let o = self.shell_options(request);
        let c = self.context(request);
        if let Some(render) = &self.options.dashboard_page
            && let Some(component) = render(c, page, &o)
        {
            return component;
        }
        managed_resource_dashboard_page(c, page, &o, self.options.layout.as_ref())
    }
}
/// Fill absent localized-tab and attachment-manager callbacks with request-bound canonical renderers.
fn default_form_render_options<'a>(
    request: &'a Request,
    key: Option<TranslateKeyFunc<Request>>,
    mut options: ResourceFormRenderOptions<'a>,
) -> ResourceFormRenderOptions<'a> {
    if options.localized_tabs.is_none() {
        let req = request;
        let key = key.clone();
        options.localized_tabs = Some(Arc::new(move |props| {
            localized_tabs(req, key.as_ref(), props)
        }));
    }
    if options.media_attachment_manager.is_none() {
        let req = request;
        options.media_attachment_manager = Some(Arc::new(move |props| {
            crate::media::presentation::media_attachment_manager(
                ResourceRenderContext {
                    request: Some(req),
                    translate: key.as_ref(),
                    translate_args: None,
                },
                props,
            )
        }));
    }
    options
}
#[must_use]
/// Build the trimmed form ID and localized-authoring attributes for the page widgets.
pub fn default_resource_form_page_attributes(
    page: &ResourceFormPageVM,
) -> BTreeMap<String, String> {
    let mut attrs = BTreeMap::new();
    if !page.form_id.trim().is_empty() {
        attrs.insert(
            "id".into(),
            crate::byte_text::encoding_text(page.form_id.trim().as_bytes()),
        );
    }
    localized_authoring_form_attributes_for_widgets(&resource_form_localized_tabs(page), attrs)
}
/// Container IDs indexed first by resource kind and then by section key.
pub type ResourceSectionContainerIDMap =
    BTreeMap<ResourceKind, BTreeMap<ResourceSectionKey, String>>;
#[must_use]
/// Resolve a trimmed configured section ID, returning empty text when either lookup is absent.
pub fn new_resource_section_container_id_resolver(
    mapping: ResourceSectionContainerIDMap,
) -> ResourceSectionContainerID {
    Arc::new(move |kind, key| {
        mapping
            .get(kind)
            .and_then(|sections| sections.get(key))
            .map_or_default(|s| s.trim().to_owned())
    })
}
#[must_use]
/// Adapt an optional layout component into a callback that always returns markup, retaining the body when declined.
pub fn new_resource_page_layout_renderer(
    render: Option<ResourcePageLayoutComponent>,
) -> ResourcePageLayoutRenderer {
    Arc::new(move |props, body| {
        let wrapped = render.as_ref().and_then(|r| r(props, body.clone()));
        Some(wrapped.unwrap_or(body))
    })
}
/// Apply an optional layout, retaining the original body when the layout declines.
fn layout(
    props: &ResourcePageLayoutProps,
    body: Markup,
    render: Option<&ResourcePageLayoutRenderer>,
) -> Markup {
    let wrapped = render.and_then(|r| r(props, body.clone()));
    wrapped.unwrap_or(body)
}
/// Render canonical form content and apply a layout with the breadcrumb-derived title.
///
/// # Errors
/// Returns [`ResourceRenderError`] from the managed form page content.
pub fn managed_resource_form_page(
    c: ResourceRenderContext<'_>,
    p: &ResourceFormPageVM,
    o: &ResourcePageShellOptions,
    l: Option<&ResourcePageLayoutRenderer>,
) -> Result<Markup, ResourceRenderError> {
    Ok(layout(
        &ResourcePageLayoutProps {
            request: c.request,
            title: resource_page_title(&p.title, &p.breadcrumb),
            seo: SEOView::none(),
        },
        resource_form_page_content(c, p, o)?,
        l,
    ))
}
#[must_use]
/// Render canonical list content and apply a layout with the page SEO and breadcrumb-derived title.
pub fn managed_resource_list_page(
    c: ResourceRenderContext<'_>,
    p: &ResourceListPageVM,
    o: &ResourcePageShellOptions,
    l: Option<&ResourcePageLayoutRenderer>,
) -> Markup {
    layout(
        &ResourcePageLayoutProps {
            request: c.request,
            title: resource_page_title(&p.title, &p.breadcrumb),
            seo: p.seo_view.clone(),
        },
        resource_list_page_content(c, p, o),
        l,
    )
}
#[must_use]
/// Render canonical detail content and apply a layout with the page SEO and breadcrumb-derived title.
pub fn managed_resource_detail_page(
    c: ResourceRenderContext<'_>,
    p: &ResourceDetailPageVM,
    o: &ResourcePageShellOptions,
    l: Option<&ResourcePageLayoutRenderer>,
) -> Markup {
    layout(
        &ResourcePageLayoutProps {
            request: c.request,
            title: resource_page_title(&p.title, &p.breadcrumb),
            seo: p.seo_view.clone(),
        },
        resource_detail_page_content(c, p, o),
        l,
    )
}
#[must_use]
/// Render canonical dashboard content and apply a layout with its title and an empty SEO view.
pub fn managed_resource_dashboard_page(
    c: ResourceRenderContext<'_>,
    p: &ResourceDashboardPageVM,
    o: &ResourcePageShellOptions,
    l: Option<&ResourcePageLayoutRenderer>,
) -> Markup {
    layout(
        &ResourcePageLayoutProps {
            request: c.request,
            title: resource_page_title(&p.title, &p.breadcrumb),
            seo: SEOView::none(),
        },
        resource_dashboard_page_content(c, p, o),
        l,
    )
}

impl ResourcePageRenderer {
    /// Publish a form lazily, retaining missing-editor failures in the caller's error family.
    pub fn form_reply<E: Send + 'static, R: Send + Sync + 'static>(
        &self,
        request: &Request,
        page: ResourceFormPageVM,
        on_error: impl Fn(ResourceRenderError) -> E + Send + Sync + 'static,
    ) -> effect::Effect<effect_server::Reply<E, R>, E, R> {
        let renderer = self.clone();
        let request = match request.try_clone() {
            Ok(request) => request,
            Err(error) => return effect::effect_die! { defect: effect::Defect::from(error), },
        };
        effect::effect_try_sync! {body:move ||renderer.form_page(&request,&page).map(resource_html_reply),on_error:on_error}
    }
    /// Create a lazy HTML reply from list rendering; request-clone failure becomes an effect defect.
    pub fn list_reply<E: Send + 'static, R: Send + Sync + 'static>(
        &self,
        request: &Request,
        page: ResourceListPageVM,
    ) -> effect::Effect<effect_server::Reply<E, R>, E, R> {
        let renderer = self.clone();
        let request = match request.try_clone() {
            Ok(request) => request,
            Err(error) => return effect::effect_die! { defect: effect::Defect::from(error), },
        };
        effect::effect_sync! {body:move ||resource_html_reply(renderer.list_page(&request,&page))}
    }
    /// Create a lazy HTML reply from detail rendering; request-clone failure becomes an effect defect.
    pub fn detail_reply<E: Send + 'static, R: Send + Sync + 'static>(
        &self,
        request: &Request,
        page: ResourceDetailPageVM,
    ) -> effect::Effect<effect_server::Reply<E, R>, E, R> {
        let renderer = self.clone();
        let request = match request.try_clone() {
            Ok(request) => request,
            Err(error) => return effect::effect_die! { defect: effect::Defect::from(error), },
        };
        effect::effect_sync! {body:move ||resource_html_reply(renderer.detail_page(&request,&page))}
    }
    /// Create a lazy HTML reply from dashboard rendering; request-clone failure becomes an effect defect.
    pub fn dashboard_reply<E: Send + 'static, R: Send + Sync + 'static>(
        &self,
        request: &Request,
        page: ResourceDashboardPageVM,
    ) -> effect::Effect<effect_server::Reply<E, R>, E, R> {
        let renderer = self.clone();
        let request = match request.try_clone() {
            Ok(request) => request,
            Err(error) => return effect::effect_die! { defect: effect::Defect::from(error), },
        };
        effect::effect_sync! {body:move ||resource_html_reply(renderer.dashboard_page(&request,&page))}
    }
}
/// Publish Maud output as trusted HTML in the native reply representation.
fn resource_html_reply<E: Send + 'static, R: Send + Sync + 'static>(
    markup: Markup,
) -> effect_server::Reply<E, R> {
    effect_server::reply! {html(effect_server::HtmlContent::trusted(markup.into_string()));}
}

#[must_use]
/// Construct the configured resource publisher without performing rendering.
pub const fn new_resource_page_renderer(
    options: ResourcePageRendererOptions,
) -> ResourcePageRenderer {
    ResourcePageRenderer::new(options)
}
