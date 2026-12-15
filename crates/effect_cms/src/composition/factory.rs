//! Source definition-runtime defaults over the canonical owner constructors.
use super::{
    DefinitionRegistryStorage, DefinitionResourcePageOptions, DefinitionServiceRuntime,
    DefinitionServiceRuntimeOptions, DefinitionServiceSet, DefinitionServiceSetOptions,
    PreparedDefinitionServices, ResourceRegistry, ValidationService, build_definition_service_set,
    new_definition_service_runtime,
};
use crate::{
    access, commands, definitions, localization::TranslateKeyFunc, queries, rendering,
    resourcepages, routing, seo, validation,
};
use effect_server::{Request, ServerError};
use std::{
    error::Error,
    num::NonZeroUsize,
    ops::{Deref, DerefMut},
    sync::Arc,
};
/// Shared service fields live once in `services`; dereferencing exposes those fields.
/// `principal_resolver` is the existing native identity port, not a CMS identity store.
pub struct DefinitionRuntimeFactoryOptions<E: Send + 'static, R: Send + Sync + 'static> {
    /// Service graph configuration retained once and exposed through dereferencing.
    pub services: DefinitionServiceSetOptions<E, R>,
    /// Optional variadic translator adapted when no request translator is explicitly supplied.
    pub translate: Option<routing::VariadicTranslateKeyFunc>,
    /// Optional route-name resolver used by the default localized route builder.
    pub route_to_path: Option<routing::RouteToPathFunc>,
    /// Optional language path prefixer used by default route building.
    pub prefix_path: Option<routing::LanguagePathPrefixer>,
    /// Optional language-prefix stripper used by default management detection.
    pub strip_language_prefix: Option<routing::LanguagePathStripper>,
    /// Path prefix identifying management requests under the default detector.
    pub management_prefix: String,
    /// Resource-page-specific overrides captured for constructed runtimes.
    pub resource_page: DefinitionResourcePageOptions<rendering::RenderingError<E>, R>,
    /// Optional shell/component overrides for resource page publication.
    pub resource_page_renderer: resourcepages::ResourcePageRendererOptions,
    /// Management access policy configuration or its resolved retained policy owner.
    pub access_policy: access::ManagementAccessPolicyOptions<E, R>,
    /// Consumer principal capability used by management authorization.
    pub principal_resolver: access::PrincipalResolver<E, R>,
    /// SEO projection settings retained by constructed runtimes.
    pub seo_props: seo::SEOPropsOptions,
}
impl<E: Send + 'static, R: Send + Sync + 'static> Deref for DefinitionRuntimeFactoryOptions<E, R> {
    /// Underlying service-set options exposed through factory option dereferencing.
    type Target = DefinitionServiceSetOptions<E, R>;
    /// Borrow the single service configuration retained by these factory options.
    fn deref(&self) -> &Self::Target {
        &self.services
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> DerefMut
    for DefinitionRuntimeFactoryOptions<E, R>
{
    /// Mutably borrow the single service configuration retained by these factory options.
    fn deref_mut(&mut self) -> &mut Self::Target {
        &mut self.services
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> DefinitionRuntimeFactoryOptions<E, R> {
    /// Start factory options with explicit form bounds, default page size, and principal resolution, leaving optional adapters unselected.
    #[must_use]
    pub fn new(
        form_policy: validation::ActionFormPolicy,
        default_page_size: NonZeroUsize,
        principal_resolver: access::PrincipalResolver<E, R>,
    ) -> Self {
        Self {
            services: DefinitionServiceSetOptions::new(form_policy, default_page_size),
            translate: None,
            route_to_path: None,
            prefix_path: None,
            strip_language_prefix: None,
            management_prefix: String::new(),
            resource_page: DefinitionResourcePageOptions::default(),
            resource_page_renderer: resourcepages::ResourcePageRendererOptions::default(),
            access_policy: access::ManagementAccessPolicyOptions::default(),
            principal_resolver,
            seo_props: seo::SEOPropsOptions::default(),
        }
    }
}
/// Resolved registry, routing, rendering, and access defaults for constructing consistent definition runtimes.
pub struct DefinitionRuntimeFactory<E: Send + 'static, R: Send + Sync + 'static> {
    /// Shared resolved resource registry used by factory-created service sets.
    pub resources: ResourceRegistry,
    /// Resolved request-aware translation callback.
    pub translate_key: TranslateKeyFunc<Request>,
    /// Resolved user-facing resource action label callback.
    pub action_label: commands::ActionLabelResolver,
    /// Resolved request-aware localized route path builder.
    pub route_path: routing::RoutePathBuilder,
    /// Resolved request classifier for management behavior.
    pub is_management: routing::ManagementRequestDetector,
    /// Configured canonical resource page publisher.
    pub page_renderer: resourcepages::ResourcePageRenderer,
    /// Management access policy configuration or its resolved retained policy owner.
    pub access_policy: Arc<access::ManagementAccessPolicy<E, R>>,
    /// Resolved service configuration cloned when building new service sets.
    options: DefinitionServiceSetOptions<E, R>,
    /// Resource page overrides captured for new runtimes.
    resource_page: DefinitionResourcePageOptions<rendering::RenderingError<E>, R>,
    /// SEO projection settings captured for new runtimes.
    seo_props: seo::SEOPropsOptions,
    /// Optional shared prepared service workspaces selected at factory construction.
    prepared: Option<Arc<PreparedDefinitionServices<E>>>,
}
/// Resolve supplied callbacks and canonical defaults into a reusable definition runtime factory.
///
/// # Errors
/// Returns a [`ServerError`] if constructing the management access policy fails.
pub fn new_definition_runtime_factory<E: Error + Send + 'static, R: Send + Sync + 'static>(
    options: DefinitionRuntimeFactoryOptions<E, R>,
) -> Result<DefinitionRuntimeFactory<E, R>, ServerError> {
    build_definition_runtime_factory(options, None, None)
}

/// Prepare the definition graph and select the access, query, form and command
/// workspaces used by the existing factory and its resolver methods.
///
/// # Errors
/// Returns a [`ServerError`] if the supplied definitions cannot be prepared in the selected
/// registry storage or if constructing the management access policy fails.
pub fn new_prepared_definition_runtime_factory<
    E: Error + Send + 'static,
    R: Send + Sync + 'static,
>(
    mut options: DefinitionRuntimeFactoryOptions<E, R>,
    registry: DefinitionRegistryStorage<'_>,
    services: Arc<PreparedDefinitionServices<E>>,
    access: Arc<access::PreparedAccessWork<E>>,
) -> Result<DefinitionRuntimeFactory<E, R>, ServerError> {
    options.services = options
        .services
        .prepare_definitions(registry.memory, registry.region, registry.capacity)
        .map_err(ServerError::Memory)?;
    build_definition_runtime_factory(options, Some(services), Some(access))
}

/// Resolve registry, translation, routes, management detection, and access policy with optional prepared owners.
/// A supplied `prepared` owner provides the workspaces used by the composed services.
fn build_definition_runtime_factory<E: Error + Send + 'static, R: Send + Sync + 'static>(
    mut options: DefinitionRuntimeFactoryOptions<E, R>,
    prepared: Option<Arc<PreparedDefinitionServices<E>>>,
    access: Option<Arc<access::PreparedAccessWork<E>>>,
) -> Result<DefinitionRuntimeFactory<E, R>, ServerError> {
    let resources: ResourceRegistry = options.services.resources.clone().unwrap_or_else(|| {
        Arc::new(definitions::new_definition_registry(std::mem::take(
            &mut options.services.definitions,
        )))
    });
    let translate_key = options.services.translate_key.clone().map_or_else(
        || routing::new_variadic_translate_key_resolver(options.translate),
        |translator| translator,
    );
    let action_label = options.services.action_label.clone().map_or_else(
        || {
            routing::new_default_action_label_resolver(
                Some(translate_key.clone()),
                crate::media::presentation::MEDIA_PICKER_ATTACH_SELECTED_LABEL_KEY,
            )
        },
        |resolver| resolver,
    );
    let language = options.services.request_language.clone().map(|language| {
        Arc::new(move |request: &Request| {
            crate::byte_text::encoding_text(language(request).as_bytes())
        }) as routing::PathLanguageFunc
    });
    let route_path = options.services.route_path.clone().map_or_else(
        || {
            routing::new_localized_route_path_builder(
                options.route_to_path,
                language,
                options.prefix_path,
            )
        },
        |builder| builder,
    );
    let is_management = options.services.is_management.clone().map_or_else(
        || {
            routing::new_path_prefix_management_request_detector(
                options.strip_language_prefix,
                &options.management_prefix,
            )
        },
        |detector| detector,
    );
    options.services.resources = Some(resources.clone());
    options.services.translate_key = Some(translate_key.clone());
    options.services.action_label = Some(action_label.clone());
    options.services.route_path = Some(route_path.clone());
    options.services.is_management = Some(is_management.clone());
    if options.access_policy.translate_key.is_none() {
        options.access_policy.translate_key = Some(translate_key.clone());
    }
    let page_renderer = resourcepages::new_resource_page_renderer(options.resource_page_renderer);
    let mut access_policy =
        access::new_management_access_policy(options.access_policy, options.principal_resolver)?;
    if let Some(access) = access {
        access_policy = access_policy.with_prepared_work(access);
    }
    Ok(DefinitionRuntimeFactory {
        resources,
        translate_key,
        action_label,
        route_path,
        is_management,
        page_renderer,
        access_policy: Arc::new(access_policy),
        options: options.services,
        resource_page: options.resource_page,
        seo_props: options.seo_props,
        prepared,
    })
}
#[must_use]
/// Fill only empty canonical parameter names from the routing defaults.
pub fn defaulted_canonical_route_params(
    mut params: queries::CanonicalRouteParams,
) -> queries::CanonicalRouteParams {
    let defaults = routing::default_canonical_route_params();
    if params.id_param.is_empty() {
        params.id_param = defaults.id_param;
    }
    if params.slug_param.is_empty() {
        params.slug_param = defaults.slug_param;
    }
    if params.parent_param.is_empty() {
        params.parent_param = defaults.parent_param;
    }
    if params.parent_name_param.is_empty() {
        params.parent_name_param = defaults.parent_name_param;
    }
    params
}
impl<E: Error + Send + 'static, R: Send + Sync + 'static> DefinitionRuntimeFactory<E, R> {
    /// The selected CMS workspaces for this factory's service graph.
    #[must_use]
    pub fn prepared_services(&self) -> Option<&PreparedDefinitionServices<E>> {
        self.prepared.as_deref()
    }

    /// Clone factory settings with the selected registry, empty binder maps, and defaulted route/canonical hooks.
    #[must_use]
    pub fn service_set_options(
        &self,
        resources: Option<ResourceRegistry>,
    ) -> DefinitionServiceSetOptions<E, R> {
        let mut options = self.options.clone();
        options.resources =
            Some(resources.map_or_else(|| self.resources.clone(), |registry| registry));
        options.definitions.clear();
        // Source service-set options start with empty binder maps; callers supply their maps.
        options.validation_bindings = validation::Bindings::default();
        options.command_bindings = commands::ResourceCommandBindings::default();
        if options.route_set_for_request.is_none() {
            let management = self.is_management.clone();
            options.route_set_for_request = Some(Arc::new(move |request, definition| {
                routing::route_set_for_request(request, definition, Some(&management))
            }));
        }
        if options.route_set_for_mode.is_none() {
            options.route_set_for_mode = Some(Arc::new(routing::route_set_for_mode));
        }
        options.canonical_params = defaulted_canonical_route_params(options.canonical_params);
        options
    }
    #[must_use]
    /// Build the service graph using the supplied binding maps and factory-selected prepared owners.
    pub fn new_service_set(
        &self,
        resources: Option<ResourceRegistry>,
        validation: validation::Bindings<commands::CommandInput, E, R>,
        commands: commands::ResourceCommandBindings<E, R>,
    ) -> DefinitionServiceSet<E, R> {
        let mut options = self.service_set_options(resources);
        options.validation_bindings = validation;
        options.command_bindings = commands;
        build_definition_service_set(options, self.prepared.as_deref())
    }
    #[must_use]
    /// Retain a constructed service set with this factory's page, route, and SEO defaults.
    pub fn new_runtime(
        &self,
        services: DefinitionServiceSet<E, R>,
    ) -> DefinitionServiceRuntime<E, R> {
        new_definition_service_runtime(DefinitionServiceRuntimeOptions {
            services,
            default_page_size: self.options.default_page_size,
            route_path: Some(self.route_path.clone()),
            resource_page: self.resource_page.clone(),
            seo_props: self.seo_props.clone(),
        })
    }
    /// Reuse a supplied validation service, otherwise construct one with the supplied binders and factory defaults.
    #[must_use]
    pub fn resolve_validation_service(
        &self,
        current: Option<ValidationService<E, R>>,
        resources: Option<ResourceRegistry>,
        binders: &[&dyn validation::Binder<commands::CommandInput, E, R>],
    ) -> ValidationService<E, R> {
        if let Some(current) = current {
            return current;
        }
        let mut options = self.service_set_options(resources);
        options.validation_bindings = validation::new_bindings(binders);
        build_definition_service_set(options, self.prepared.as_deref()).validation
    }
    /// Reuse a supplied command service, otherwise construct one with the supplied binders and factory defaults.
    #[must_use]
    pub fn resolve_command_service(
        &self,
        current: Option<commands::CommandService<E, R>>,
        resources: Option<ResourceRegistry>,
        binders: &[&dyn commands::ResourceCommandBinder<E, R>],
    ) -> commands::CommandService<E, R> {
        if let Some(current) = current {
            return current;
        }
        let mut options = self.service_set_options(resources);
        options.command_bindings = commands::new_resource_command_bindings(binders);
        build_definition_service_set(options, self.prepared.as_deref()).commands
    }
}
