//! Required definition services built in source dependency order.
use super::{CMSRequestContext, ValidationMessageTranslator};
use crate::PreparedCmsMemory;
use crate::{
    commands, dashboards, definitions, forms, localization::TranslateKeyFunc, queries, rendering,
    routing, seo, validation,
};
use effect::memory::{MemoryError, PreparedMemory, RegionId};
use effect::{Effect, effect_map_error};
use effect_server::{Request, ServerError};
use std::{error::Error, num::NonZeroUsize, sync::Arc};
/// Shared consumer-facing resource definition registry used throughout the service graph.
pub type ResourceRegistry = Arc<dyn definitions::Registry + Send + Sync>;
/// Form service specialized with the CMS request and validation-translation context.
pub type FormService<E, R> = forms::Service<CMSRequestContext, E, R>;
/// Action validation service used by composed CMS mutation workflows.
pub type ValidationService<E, R> = validation::ActionValidationService<E, R>;
/// Composed list, detail, and dashboard rendering service.
pub type RenderingService<E> = rendering::FullService<E>;

/// Storage for moving configured definitions into the startup registry.
#[derive(Clone, Copy)]
pub struct DefinitionRegistryStorage<'a> {
    /// The application's prepared memory.
    pub memory: &'a PreparedMemory<'static>,
    /// The region for resource and registration-order records.
    pub region: RegionId,
    /// Registration and cumulative declaration metadata bounds.
    pub capacity: definitions::PreparedDefinitionCapacity,
}

/// Bounds for projecting list and detail data from the prepared form workspace.
#[derive(Clone, Copy)]
pub struct PreparedDefinitionInputLimits {
    /// Selected list page and projection limits.
    pub list: queries::PreparedListLimits,
    /// Selected detail query metadata limits.
    pub detail: queries::PreparedDetailLimits,
}

/// Prepared owners applied before constructing the definition service graph.
pub struct PreparedDefinitionServices<E> {
    /// Prepared CMS workspaces shared by validation, query admission, and result publication.
    memory: Arc<PreparedCmsMemory>,
    /// Prepared query limits, form storage, and typed capacity mapper.
    input: Arc<validation::PreparedValidationInput<E>>,
    /// Prepared command working storage installed in the composed command service.
    command: Arc<commands::PreparedCommandWork>,
}

impl<E: Send + 'static> PreparedDefinitionServices<E> {
    /// Bind the shared CMS storage and the consumer's typed capacity mapper.
    /// `memory` supplies validation, query, and publication workspaces. `command` supplies command working storage.
    #[must_use]
    pub fn new(
        memory: Arc<PreparedCmsMemory>,
        input: PreparedDefinitionInputLimits,
        command: Arc<commands::PreparedCommandWork>,
        on_capacity: impl Fn(ServerError) -> E + Send + Sync + 'static,
    ) -> Self {
        let input = Arc::new(validation::PreparedValidationInput {
            storage: memory.forms().clone(),
            list: input.list,
            detail: input.detail,
            on_capacity: Arc::new(on_capacity),
        });
        Self {
            memory,
            input,
            command,
        }
    }

    /// The shared memory capability used by this graph.
    #[must_use]
    pub const fn memory(&self) -> &Arc<PreparedCmsMemory> {
        &self.memory
    }

    /// Admit a list query with prepared byte decoding and typed refusal.
    pub fn list_query<R: Send + Sync + 'static>(
        &self,
        service: &queries::QueryService,
        request: &Request,
        kind: &definitions::ResourceKind,
    ) -> Effect<queries::ResourceListQuery, E, R> {
        let on_capacity = self.input.on_capacity.clone();
        effect_map_error! {
            program: service.list_query_prepared(request, kind, self.memory.forms().clone(), self.input.list),
            map: move |error| on_capacity(error),
        }
    }

    /// Admit a detail query with prepared byte decoding and typed refusal.
    pub fn detail_query<R: Send + Sync + 'static>(
        &self,
        service: &queries::QueryService,
        request: &Request,
    ) -> Effect<queries::ResourceDetailQuery, E, R> {
        let on_capacity = self.input.on_capacity.clone();
        effect_map_error! {
            program: service.detail_query_prepared(request, self.memory.forms().clone(), self.input.detail),
            map: move |error| on_capacity(error),
        }
    }

    /// Validate an action with admitted input and retained validation output.
    pub fn validate_action<R: Send + Sync + 'static>(
        &self,
        service: &ValidationService<E, R>,
        request: Option<&Request>,
        kind: &definitions::ResourceKind,
        action: &definitions::ResourceAction,
    ) -> Effect<
        validation::PreparedActionValidationOutcome<E>,
        validation::PreparedActionValidationError<E>,
        R,
    >
    where
        E: Error,
    {
        service
            .clone()
            .with_prepared_input(self.input.clone())
            .validate_action_input_prepared(
                request,
                kind,
                action,
                self.memory.validation_results().clone(),
            )
    }
}
/// Optional consumer validators for command, page, SEO, and sitemap boundary values.
pub struct DefinitionServiceValidators<E> {
    /// Optional validator for decoded command input.
    pub command_input: Option<commands::CommandInputValidator<E>>,
    /// Action-validation capability, or its optional result validator during configuration.
    pub validation: Option<validation::ValidationResultValidator<E>>,
    /// Optional validator for command mutation results.
    pub mutation: Option<commands::MutationResultValidator<E>>,
    /// Optional validator for constructed form pages.
    pub form_page: Option<forms::FormPageValidator<E>>,
    /// Optional validator for constructed list pages.
    pub list_page: Option<rendering::ListPageValidator<E>>,
    /// Optional validator for constructed detail pages.
    pub detail_page: Option<rendering::DetailPageValidator<E>>,
    /// Optional validator for constructed resource dashboard pages.
    pub dashboard_page: Option<dashboards::DashboardPageValidator<E>>,
    /// SEO capability, or its optional boundary validator during configuration.
    pub seo: Option<seo::SEOValidator<E>>,
    /// Optional validator for sitemap document values.
    pub sitemap_document: Option<seo::SitemapDocumentValidator<E>>,
    /// Optional validator for sitemap index values.
    pub sitemap_index: Option<seo::SitemapIndexValidator<E>>,
}
impl<E> Clone for DefinitionServiceValidators<E> {
    /// Clone shareable service, registry, and callback handles together with owned configuration.
    fn clone(&self) -> Self {
        Self {
            command_input: self.command_input.clone(),
            validation: self.validation.clone(),
            mutation: self.mutation.clone(),
            form_page: self.form_page.clone(),
            list_page: self.list_page.clone(),
            detail_page: self.detail_page.clone(),
            dashboard_page: self.dashboard_page.clone(),
            seo: self.seo.clone(),
            sitemap_document: self.sitemap_document.clone(),
            sitemap_index: self.sitemap_index.clone(),
        }
    }
}
impl<E> Default for DefinitionServiceValidators<E> {
    /// Start with every optional boundary validator absent.
    fn default() -> Self {
        Self {
            command_input: None,
            validation: None,
            mutation: None,
            form_page: None,
            list_page: None,
            detail_page: None,
            dashboard_page: None,
            seo: None,
            sitemap_document: None,
            sitemap_index: None,
        }
    }
}
/// Resource definitions, consumer bindings, route hooks, and parsing policy for service graph construction.
pub struct DefinitionServiceSetOptions<E: Send + 'static, R: Send + Sync + 'static> {
    /// Shared resource registry selected for service construction.
    pub resources: Option<ResourceRegistry>,
    /// Resource declarations used when no explicit registry is selected.
    pub definitions: Vec<definitions::ResourceDefinition>,
    /// Strictly positive default page size supplied to query admission.
    pub default_page_size: NonZeroUsize,
    /// Optional explicit upper bound on multi-value filter items; `None` imposes no artificial cap.
    pub max_filter_values: Option<NonZeroUsize>,
    /// Optional explicit upper bound on encoded query segments examined per request.
    pub max_query_segments: Option<NonZeroUsize>,
    /// Optional parser for named page query parameters.
    pub parse_named_page: Option<queries::ParseNamedPageFunc>,
    /// Optional resolver for the request language.
    pub request_language: Option<queries::RequestLanguageFunc>,
    /// Consumer validation callbacks bound by resource and action.
    pub validation_bindings: validation::Bindings<commands::CommandInput, E, R>,
    /// Consumer command executors bound by resource and action.
    pub command_bindings: commands::ResourceCommandBindings<E, R>,
    /// Optional resolver of user-facing action labels.
    pub action_label: Option<commands::ActionLabelResolver>,
    /// Optional request-aware translation callback shared by presenters.
    pub translate_key: Option<TranslateKeyFunc<Request>>,
    /// Optional classifier for management request behavior.
    pub is_management: Option<routing::ManagementRequestDetector>,
    /// Optional resolver for resource route paths.
    pub route_path: Option<routing::RoutePathBuilder>,
    /// Optional resolver for request-specific resource routes.
    pub route_set_for_request: Option<routing::RouteSetForRequestResolver>,
    /// Optional resolver for view-mode-specific resource routes.
    pub route_set_for_mode: Option<routing::RouteSetForModeResolver>,
    /// Optional canonical path builder; composition supplies one when absent.
    pub canonical_route_path: Option<routing::CanonicalRoutePathBuilder>,
    /// Parameter names used by canonical route and detail query resolution.
    pub canonical_params: queries::CanonicalRouteParams,
    /// Validation path catalog supplied to form page construction.
    pub validation_paths: validation::Catalog,
    /// Consumer boundary validators installed on the corresponding services.
    pub validators: DefinitionServiceValidators<E>,
    /// Consumer-supplied URL-encoded form and segment bounds for action validation.
    pub form_policy: validation::ActionFormPolicy,
    /// Optional validation message translator captured by CMS request contexts.
    pub validation_translate: Option<ValidationMessageTranslator>,
}
impl<E: Send + 'static, R: Send + Sync + 'static> DefinitionServiceSetOptions<E, R> {
    #[must_use]
    /// Create unbound service options retaining the consumer's required form policy and default page size.
    pub fn new(form_policy: validation::ActionFormPolicy, default_page_size: NonZeroUsize) -> Self {
        Self {
            resources: None,
            definitions: Vec::new(),
            default_page_size,
            max_filter_values: None,
            max_query_segments: None,
            parse_named_page: None,
            request_language: None,
            validation_bindings: validation::Bindings::default(),
            command_bindings: commands::ResourceCommandBindings::default(),
            action_label: None,
            translate_key: None,
            is_management: None,
            route_path: None,
            route_set_for_request: None,
            route_set_for_mode: None,
            canonical_route_path: None,
            canonical_params: queries::CanonicalRouteParams::default(),
            validation_paths: validation::Catalog::default(),
            validators: DefinitionServiceValidators::default(),
            form_policy,
            validation_translate: None,
        }
    }

    /// Prepare the supplied resource declarations before composing the services.
    /// An explicitly selected consumer registry remains authoritative.
    /// # Errors
    /// Returns a memory error if preparing an unprovided registry exceeds region, owner or definition capacity. An existing selected registry is reused.
    pub fn prepare_definitions(
        mut self,
        memory: &effect::memory::PreparedMemory<'static>,
        region: effect::memory::RegionId,
        capacity: definitions::PreparedDefinitionCapacity,
    ) -> Result<Self, effect::memory::MemoryError> {
        if self.resources.is_none() {
            let definitions = std::mem::take(&mut self.definitions);
            self.resources = Some(Arc::new(definitions::DefinitionRegistry::prepare(
                memory,
                region,
                capacity,
                definitions,
            )?));
        }
        Ok(self)
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> Clone for DefinitionServiceSetOptions<E, R> {
    /// Clone shareable service, registry, and callback handles together with owned configuration.
    fn clone(&self) -> Self {
        Self {
            resources: self.resources.clone(),
            definitions: self.definitions.clone(),
            default_page_size: self.default_page_size,
            max_filter_values: self.max_filter_values,
            max_query_segments: self.max_query_segments,
            parse_named_page: self.parse_named_page.clone(),
            request_language: self.request_language.clone(),
            validation_bindings: self.validation_bindings.clone(),
            command_bindings: self.command_bindings.clone(),
            action_label: self.action_label.clone(),
            translate_key: self.translate_key.clone(),
            is_management: self.is_management.clone(),
            route_path: self.route_path.clone(),
            route_set_for_request: self.route_set_for_request.clone(),
            route_set_for_mode: self.route_set_for_mode.clone(),
            canonical_route_path: self.canonical_route_path.clone(),
            canonical_params: self.canonical_params.clone(),
            validation_paths: self.validation_paths.clone(),
            validators: self.validators.clone(),
            form_policy: self.form_policy,
            validation_translate: self.validation_translate.clone(),
        }
    }
}
/// Every field is an actual constructed owner capability, including dashboard rendering.
pub struct DefinitionServiceSet<E: Send + 'static, R: Send + Sync + 'static> {
    /// Shared resource registry selected for service construction.
    pub resources: ResourceRegistry,
    /// Constructed query admission service sharing the selected registry.
    pub queries: queries::QueryService,
    /// Action-validation capability, or its optional result validator during configuration.
    pub validation: ValidationService<E, R>,
    /// Constructed consumer-bound resource command service.
    pub commands: commands::CommandService<E, R>,
    /// SEO capability, or its optional boundary validator during configuration.
    pub seo: seo::Service<E>,
    /// Constructed form page service using the CMS request context.
    pub forms: FormService<E, R>,
    /// Constructed list, detail, and dashboard rendering capability.
    pub rendering: RenderingService<E>,
    /// Constructed dashboard service sharing the selected registry.
    pub dashboards: dashboards::DashboardService<E>,
    /// Optional validation message translator captured by CMS request contexts.
    pub validation_translate: Option<ValidationMessageTranslator>,
}
impl<E: Send + 'static, R: Send + Sync + 'static> Clone for DefinitionServiceSet<E, R> {
    /// Clone shareable service, registry, and callback handles together with owned configuration.
    fn clone(&self) -> Self {
        Self {
            resources: self.resources.clone(),
            queries: self.queries.clone(),
            validation: self.validation.clone(),
            commands: self.commands.clone(),
            seo: self.seo.clone(),
            forms: self.forms.clone(),
            rendering: self.rendering.clone(),
            dashboards: self.dashboards.clone(),
            validation_translate: self.validation_translate.clone(),
        }
    }
}
#[must_use]
/// Construct the complete definition service graph from registry, bindings, and optional hooks.
pub fn new_definition_service_set<E: Error + Send + 'static, R: Send + Sync + 'static>(
    options: DefinitionServiceSetOptions<E, R>,
) -> DefinitionServiceSet<E, R> {
    build_definition_service_set(options, None)
}

/// Build the ordinary service shapes with selected prepared validation input and
/// command working lifetimes. Existing consumer capabilities stay in their ports.
/// # Errors
/// Returns a memory error if the supplied definitions cannot be prepared in the selected registry storage.
pub fn new_prepared_definition_service_set<E: Error + Send + 'static, R: Send + Sync + 'static>(
    options: DefinitionServiceSetOptions<E, R>,
    registry: DefinitionRegistryStorage<'_>,
    prepared: &PreparedDefinitionServices<E>,
) -> Result<DefinitionServiceSet<E, R>, MemoryError> {
    let options =
        options.prepare_definitions(registry.memory, registry.region, registry.capacity)?;
    Ok(build_definition_service_set(options, Some(prepared)))
}

/// Build services in dependency order and optionally install prepared input and command storage.
pub(super) fn build_definition_service_set<E: Error + Send + 'static, R: Send + Sync + 'static>(
    options: DefinitionServiceSetOptions<E, R>,
    prepared: Option<&PreparedDefinitionServices<E>>,
) -> DefinitionServiceSet<E, R> {
    let resources = definition_service_resources(options.resources, options.definitions);
    let queries = queries::new_query_service(
        resources.clone(),
        queries::Options {
            default_page_size: options.default_page_size,
            max_filter_values: options.max_filter_values,
            max_query_segments: options.max_query_segments,
            parse_named_page: options.parse_named_page,
            request_language: options.request_language,
            detail_params: options.canonical_params.clone(),
        },
    );
    let (validation, commands) = build_validation_and_commands(
        resources.clone(),
        queries.clone(),
        options.form_policy,
        options.validation_bindings,
        options.command_bindings,
        options.action_label,
        &options.validators,
        prepared,
    );
    let canonical = options.canonical_route_path.or_else(|| {
        Some(default_canonical_route_path(
            options.route_path.as_ref(),
            &options.canonical_params,
        ))
    });
    let seo = seo::Service::new(
        resources.clone(),
        seo::Options {
            translate_key: options.translate_key.clone(),
            canonical_route_path: canonical,
            validate_seo: options.validators.seo,
            validate_sitemap_document: options.validators.sitemap_document,
            validate_sitemap_index: options.validators.sitemap_index,
        },
    );
    let [title_key, breadcrumb_key, field_key] = translation_keys(options.translate_key.as_ref());
    let breadcrumb = management_breadcrumb_builder(breadcrumb_key);
    let forms = definition_forms_service(
        resources.clone(),
        commands.clone(),
        title_key,
        breadcrumb.clone(),
        options.route_set_for_request.clone(),
        field_key,
        options.validation_paths,
        options.validators.form_page,
    );
    let rendering = rendering::new_definition_rendering_service(
        resources.clone(),
        seo.clone(),
        rendering::RenderingServiceOptions {
            is_management_request: options.is_management,
            route_set_for_request: options.route_set_for_request,
            route_set_for_mode: options.route_set_for_mode.clone(),
            route_path: options.route_path.clone(),
            breadcrumb: Some(breadcrumb.clone()),
            translate_key: options.translate_key.clone(),
            validate_list_page: options.validators.list_page,
            validate_detail_page: options.validators.detail_page,
            validate_dashboard_page: options.validators.dashboard_page.clone(),
            max_filter_values: options.max_filter_values,
        },
    );
    let dashboards = dashboards::DashboardService::new(
        resources.clone(),
        dashboards::DashboardServiceOptions {
            route_path: options.route_path,
            route_set_for_mode: options.route_set_for_mode,
            translate_key: options.translate_key,
            breadcrumb: Some(breadcrumb),
            validate_page: options.validators.dashboard_page,
        },
    );
    DefinitionServiceSet {
        resources,
        queries,
        validation,
        commands,
        seo,
        forms,
        rendering,
        dashboards,
        validation_translate: options.validation_translate,
    }
}

/// Build the validation and command services and install prepared work owners when present.
#[allow(clippy::too_many_arguments)]
fn build_validation_and_commands<E: Error + Send + 'static, R: Send + Sync + 'static>(
    resources: ResourceRegistry,
    queries: queries::QueryService,
    form_policy: validation::ActionFormPolicy,
    validation_bindings: validation::Bindings<commands::CommandInput, E, R>,
    command_bindings: commands::ResourceCommandBindings<E, R>,
    action_label: Option<commands::ActionLabelResolver>,
    validators: &DefinitionServiceValidators<E>,
    prepared: Option<&PreparedDefinitionServices<E>>,
) -> (ValidationService<E, R>, commands::CommandService<E, R>) {
    let validation = ValidationService::new(
        resources.clone(),
        Some(queries),
        form_policy,
        validation::Options {
            bindings: validation_bindings,
            validators: validation::Validators {
                command_input: validators.command_input.clone(),
                validation_result: validators.validation.clone(),
            },
            path_catalog: validation::Catalog::default(),
        },
    );
    let commands = commands::CommandService::new(
        resources,
        commands::Options {
            resolve_action_label: action_label,
            validate_command_input: validators.command_input.clone(),
            validate_mutation_result: validators.mutation.clone(),
            executors: command_bindings,
        },
    );
    apply_prepared_definition_work(validation, commands, prepared)
}

/// Compose the form service over shared registry, commands, and translation hooks.
#[allow(clippy::too_many_arguments)]
fn definition_forms_service<E: Send + 'static, R: Send + Sync + 'static>(
    resources: ResourceRegistry,
    commands: commands::CommandService<E, R>,
    title_key: Option<TranslateKeyFunc<Request>>,
    breadcrumb: routing::ManagementBreadcrumbBuilder,
    route_set_for_request: Option<routing::RouteSetForRequestResolver>,
    field_key: Option<TranslateKeyFunc<Request>>,
    validation_path_catalog: validation::Catalog,
    validate_page: Option<forms::FormPageValidator<E>>,
) -> FormService<E, R> {
    forms::Service::new(
        resources,
        commands,
        forms::Options {
            resource_mode_title: Some(Arc::new(move |request, definition, mode| {
                routing::resource_mode_title(request, definition, mode, title_key.as_ref())
            })),
            breadcrumb: Some(breadcrumb),
            route_set_for_request,
            translate_key: field_key.map(form_label_translator),
            validation_path_catalog,
            validate_page,
        },
    )
}

/// Reuse an explicit registry, otherwise build the registry from supplied declarations.
fn definition_service_resources(
    resources: Option<ResourceRegistry>,
    definitions: Vec<definitions::ResourceDefinition>,
) -> ResourceRegistry {
    resources.unwrap_or_else(|| {
        Arc::new(definitions::new_definition_registry(definitions)) as ResourceRegistry
    })
}

/// Install prepared validation input and command work when supplied, mapping memory refusal through the consumer callback.
fn apply_prepared_definition_work<E: Error + Send + 'static, R: Send + Sync + 'static>(
    mut validation: ValidationService<E, R>,
    mut commands: commands::CommandService<E, R>,
    prepared: Option<&PreparedDefinitionServices<E>>,
) -> (ValidationService<E, R>, commands::CommandService<E, R>) {
    if let Some(prepared) = prepared {
        validation = validation.with_prepared_input(prepared.input.clone());
        let on_capacity = prepared.input.on_capacity.clone();
        commands = commands.with_prepared_work(prepared.command.clone(), move |error| {
            on_capacity(ServerError::Memory(error))
        });
    }
    (validation, commands)
}

/// Capture route and parameter hooks in the canonical path builder with query and captured-path lookups.
fn default_canonical_route_path(
    route_path: Option<&routing::RoutePathBuilder>,
    canonical_params: &queries::CanonicalRouteParams,
) -> routing::CanonicalRoutePathBuilder {
    let path = route_path.cloned();
    let params = canonical_params.clone();
    let query: routing::RequestValueFunc = Arc::new(|request, key| {
        crate::byte_text::encoding_text(queries::request_query_value(request, key).as_bytes())
    });
    let captured: routing::RequestValueFunc = Arc::new(queries::path_value);
    Arc::new(
        move |request: &Request,
              definition: &definitions::ResourceDefinition,
              mode: &definitions::ResourceViewMode| {
            routing::canonical_route_path(
                request,
                definition,
                mode,
                path.as_ref(),
                Some(&query),
                Some(&captured),
                &params,
            )
        },
    ) as routing::CanonicalRoutePathBuilder
}

/// Clone the optional translator for independent title, breadcrumb, and field-label wiring.
fn translation_keys(
    key: Option<&TranslateKeyFunc<Request>>,
) -> [Option<TranslateKeyFunc<Request>>; 3] {
    [key.cloned(), key.cloned(), key.cloned()]
}

/// Capture the translation hook in canonical management breadcrumb construction.
fn management_breadcrumb_builder(
    key: Option<TranslateKeyFunc<Request>>,
) -> routing::ManagementBreadcrumbBuilder {
    Arc::new(move |request, definition, mode| {
        routing::management_breadcrumb(request, definition, mode, key.as_ref())
    })
}

/// Adapt request-based translation to the CMS form context by borrowing its native request.
fn form_label_translator(key: TranslateKeyFunc<Request>) -> TranslateKeyFunc<CMSRequestContext> {
    Arc::new(move |context: &CMSRequestContext, label: &str| key(&context.request, label))
}

impl<E: Error + Send + 'static, R: Send + Sync + 'static> DefinitionServiceSet<E, R> {
    /// Capture a request and this service set's validation translator into a CMS form context.
    ///
    /// # Errors
    /// Returns a memory error if retaining the request fails.
    pub fn context(
        &self,
        request: &Request,
    ) -> Result<CMSRequestContext, effect::memory::MemoryError> {
        Ok(CMSRequestContext::new(
            request.try_clone()?,
            self.validation_translate.clone(),
        ))
    }
}
/// Reuse a selected validation service, otherwise bind the supplied validators and compose one.
#[must_use]
pub fn resolve_definition_validation_service<
    E: Error + Send + 'static,
    R: Send + Sync + 'static,
>(
    current: Option<ValidationService<E, R>>,
    mut options: DefinitionServiceSetOptions<E, R>,
    binders: &[&dyn validation::Binder<commands::CommandInput, E, R>],
) -> ValidationService<E, R> {
    if let Some(current) = current {
        return current;
    }
    options.validation_bindings = validation::new_bindings(binders);
    (crate::cms! { definition_services; options: options, }).validation
}
/// Reuse a selected command service, otherwise bind the supplied command executors and compose one.
#[must_use]
pub fn resolve_definition_command_service<E: Error + Send + 'static, R: Send + Sync + 'static>(
    current: Option<commands::CommandService<E, R>>,
    mut options: DefinitionServiceSetOptions<E, R>,
    binders: &[&dyn commands::ResourceCommandBinder<E, R>],
) -> commands::CommandService<E, R> {
    if let Some(current) = current {
        return current;
    }
    options.command_bindings = commands::new_resource_command_bindings(binders);
    (crate::cms! { definition_services; options: options, }).commands
}
