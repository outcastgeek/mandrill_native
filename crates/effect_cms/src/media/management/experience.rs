//! Concrete media management composition over native forms, rendering and stores.
use std::sync::Arc;

/// Request-aware translation lookup with ordered string substitutions.
type MediaRequestTranslateArgs = Arc<dyn Fn(&Request, &str, &[String]) -> String + Send + Sync>;

use super::{
    MediaAccessGuard, MediaAssetCommandBindingOptions, MediaAssetDetailHref,
    MediaAssetFormPageBuilderOptions, MediaAssetListPageBuilder, MediaAssetListPageBuilderOptions,
    MediaAssetListRenderPage, MediaAssetValidationBindingOptions, MediaFormPageBuilder,
    MediaFormRenderPage, MediaHTMLWriter, MediaInvalidRequest, MediaManagementController,
    MediaManagementControllerOptions, MediaManagementRouteNames, MediaManagementRoutePermissions,
    bind_media_asset_resource_commands, bind_media_asset_resource_validation,
    media_management_route_names_from_registry, media_management_route_service,
    new_media_asset_form_page_builder, new_media_asset_list_page_builder,
    new_media_management_controller,
};
use crate::media::{
    assets::{MediaAssetFormInput, MediaAssetURLResolver},
    flows::{
        MediaAssetCreator, MediaAssetFlowFactory, MediaAttachmentInputsLoader,
        MediaAttachmentItemsPreviewer, MediaDefaultRoleResolver, MediaFlowFactory,
        MediaFlowHTMLWriter, MediaFlowIO, MediaInputValidator, MediaPickerPageBuilder,
        MediaPickerPageRenderer, MediaShortcodeItemsLoader, MediaSurfaceResolver,
        translated_media_message,
    },
    presentation::{
        MediaPickerPageStateOptions, MediaPickerPageVM, MediaPickerRenderOptions,
        MediaRenderContext, default_media_picker, media_attachment_payload_inputs,
        media_picker_items_from_result, media_translate,
    },
    runtime::{MediaAssetStoreRuntime, MediaRequestURLResolver},
};
use crate::{
    definitions::{Registry, ResourceKind, find_resource_definition},
    localization::TranslateKeyFunc,
    routing::{MutationResultRoutePathBuilder, RoutePathBuilder},
};
use effect::Effect;
use effect_server::Request;

/// Errors produced while assembling the media management service and routes.
#[derive(Debug)]
pub enum MediaServiceError {
    /// Media configuration, pagination, identity, or clock validation failed.
    Media(
        /// The underlying media validation failure.
        crate::media::MediaError,
    ),
    /// Managed route assembly failed.
    Route(
        /// The underlying managed-route failure.
        crate::routing::ManagedRouteError,
    ),
}

impl std::fmt::Display for MediaServiceError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Media(error) => std::fmt::Display::fmt(error, formatter),
            Self::Route(error) => std::fmt::Display::fmt(error, formatter),
        }
    }
}

impl std::error::Error for MediaServiceError {}

impl From<crate::media::MediaError> for MediaServiceError {
    fn from(error: crate::media::MediaError) -> Self {
        Self::Media(error)
    }
}

impl From<crate::routing::ManagedRouteError> for MediaServiceError {
    fn from(error: crate::routing::ManagedRouteError) -> Self {
        Self::Route(error)
    }
}

/// Consumer runtime, endpoint capabilities, translation hooks, and policy for complete media management.
pub struct MediaAssetManagementOptions<E: Send + 'static, R: Send + Sync + 'static> {
    /// Canonical consumer asset/attachment runtime used across media flows.
    pub runtime: MediaAssetStoreRuntime<E, R>,
    /// Resource classification used for definition lookup and mutations.
    pub resource_kind: ResourceKind,
    /// Configured library list page size (must be strictly positive).
    pub library_page_size: i64,
    /// Configured picker page size (must be strictly positive).
    pub picker_page_size: i64,
    /// Configured shortcode page size (must be strictly positive).
    pub shortcode_page_size: i64,
    /// Shared decoded-form policy and native reply publication capabilities.
    pub io: MediaFlowIO<E, R>,
    /// Optional guard for protected media endpoints.
    pub require_access: Option<MediaAccessGuard<E, R>>,
    /// Optional request language resolver for mutation redirects.
    pub request_language: Option<MediaRequestURLResolver>,
    /// Optional destination builder for successful mutation redirects.
    pub mutation_route_path: Option<MutationResultRoutePathBuilder>,
    /// Optional request-specific CSRF token resolver.
    pub csrf_token: Option<MediaRequestURLResolver>,
    /// Optional resolver for the CSRF hidden-field name.
    pub csrf_field_name: Option<MediaRequestURLResolver>,
    /// Optional publisher for full library/form markup.
    pub render_html: Option<MediaHTMLWriter<E, R>>,
    /// Optional override for picker page rendering.
    pub render_picker: Option<MediaPickerPageRenderer>,
    /// Optional library page builder selected by the management controller.
    pub list_page: Option<MediaAssetListPageBuilder<E, R>>,
    /// Optional asset form builder selected by the management controller.
    pub form_page: Option<MediaFormPageBuilder<E, R>>,
    /// Validation service resolver or validation binding configuration at this composition boundary.
    pub validation: Option<
        super::controller::MediaServiceResolver<crate::validation::ActionValidationService<E, R>>,
    >,
    /// Command service resolver or command binding configuration at this composition boundary.
    pub commands:
        Option<super::controller::MediaServiceResolver<crate::commands::CommandService<E, R>>>,
    /// Convert classified mutation failures to the consumer error family.
    pub on_mutation_error: Arc<dyn Fn(crate::mutations::MutationFailure<E>) -> E + Send + Sync>,
    /// Optional consumer validator for parsed inline media input.
    pub validate_input: Option<MediaInputValidator<MediaAssetFormInput>>,
    /// Optional request-aware translation lookup.
    pub translate_key: Option<TranslateKeyFunc<Request>>,
    /// Optional request-aware translation lookup with string arguments.
    pub translate_args: Option<MediaRequestTranslateArgs>,
    /// Translation key for required asset URL validation feedback.
    pub url_required_key: String,
    /// Translation key for invalid media request feedback.
    pub bad_request_key: String,
    /// Translation key for internal media workflow failures.
    pub internal_error_key: String,
    /// Translation key for missing media feedback.
    pub not_found_key: String,
}
impl<E: Send + 'static, R: Send + Sync + 'static> Clone for MediaAssetManagementOptions<E, R> {
    /// Clone retained runtime and callback handles together with owned management configuration.
    fn clone(&self) -> Self {
        Self {
            runtime: self.runtime.clone(),
            resource_kind: self.resource_kind.clone(),
            library_page_size: self.library_page_size,
            picker_page_size: self.picker_page_size,
            shortcode_page_size: self.shortcode_page_size,
            io: self.io.clone(),
            require_access: self.require_access.clone(),
            request_language: self.request_language.clone(),
            mutation_route_path: self.mutation_route_path.clone(),
            csrf_token: self.csrf_token.clone(),
            csrf_field_name: self.csrf_field_name.clone(),
            render_html: self.render_html.clone(),
            render_picker: self.render_picker.clone(),
            list_page: self.list_page.clone(),
            form_page: self.form_page.clone(),
            validation: self.validation.clone(),
            commands: self.commands.clone(),
            on_mutation_error: self.on_mutation_error.clone(),
            validate_input: self.validate_input.clone(),
            translate_key: self.translate_key.clone(),
            translate_args: self.translate_args.clone(),
            url_required_key: self.url_required_key.clone(),
            bad_request_key: self.bad_request_key.clone(),
            internal_error_key: self.internal_error_key.clone(),
            not_found_key: self.not_found_key.clone(),
        }
    }
}
/// Validate that all configured management page sizes are strictly positive.
const fn validate_management_page_sizes<E: Send + 'static, R: Send + Sync + 'static>(
    options: &MediaAssetManagementOptions<E, R>,
) -> Result<(i64, i64, i64), crate::media::MediaError> {
    if options.library_page_size <= 0 {
        return Err(crate::media::MediaError::InvalidPageSize(
            options.library_page_size,
        ));
    }
    if options.picker_page_size <= 0 {
        return Err(crate::media::MediaError::InvalidPageSize(
            options.picker_page_size,
        ));
    }
    if options.shortcode_page_size <= 0 {
        return Err(crate::media::MediaError::InvalidPageSize(
            options.shortcode_page_size,
        ));
    }
    Ok((
        options.library_page_size,
        options.picker_page_size,
        options.shortcode_page_size,
    ))
}
/// Build a request-aware translated message resolver using the configured key or fallback key.
fn message<E: Send + 'static, R: Send + Sync + 'static>(
    options: &MediaAssetManagementOptions<E, R>,
    key: &str,
    fallback: &str,
) -> MediaRequestURLResolver {
    translated_media_message(
        if key.is_empty() { fallback } else { key },
        options.translate_key.clone(),
    )
}
/// Adapt the asset runtime into shared media flow capabilities and canonical request-bound presenters.
///
/// # Errors
/// Returns [`crate::media::MediaError::InvalidPageSize`] if any configured library, picker, or
/// shortcode page size is non-positive.
pub fn new_media_asset_flow_factory<E: Send + 'static, R: Send + Sync + 'static>(
    options: &MediaAssetManagementOptions<E, R>,
) -> Result<MediaAssetFlowFactory<E, R>, crate::media::MediaError> {
    let (library_page_size, picker_page_size, shortcode_page_size) =
        validate_management_page_sizes(options)?;
    let runtime = options.runtime.clone();
    let surface = asset_surface_resolver(&runtime);
    let default_role = asset_default_role_resolver(&runtime);
    let current = asset_current_inputs_loader(&runtime);
    let preview = asset_preview_items_loader(&runtime);
    let shortcodes = asset_shortcode_items_loader(&runtime);
    let create = form_asset_creator(&runtime);
    let build_picker = picker_page_builder(&runtime, options);
    let render_picker = options
        .render_picker
        .clone()
        .unwrap_or_else(|| picker_page_renderer(options));
    let validate = options
        .validate_input
        .clone()
        .unwrap_or_else(|| asset_input_validator(options));
    let io = asset_flow_io(options);
    let base = MediaFlowFactory {
        io,
        library_page_size,
        picker_page_size,
        shortcode_page_size,
        default_fragment_root_id: crate::media::surface::DEFAULT_MEDIA_FRAGMENT_ROOT_ID.into(),
        default_picker_root_id: crate::media::surface::DEFAULT_MEDIA_PICKER_ROOT_ID.into(),
        default_create_root_id: crate::media::surface::DEFAULT_MEDIA_CREATE_ROOT_ID.into(),
        default_shortcode_root_id: crate::media::surface::DEFAULT_MEDIA_SHORTCODE_ROOT_ID.into(),
        inline_surface: runtime.resolved_inline_surface(),
        media_new_url: runtime.media_new_url.clone(),
        picker_url: runtime.picker_url.clone(),
        attachment_mutation_url: runtime.attachment_mutation_url.clone(),
        library_url: runtime.library_url.clone(),
        inline_create_url: runtime.inline_create_url.clone(),
        inline_preview_url: runtime.inline_preview_url.clone(),
        shortcode_url: runtime.shortcode_url.clone(),
        csrf_token: options.csrf_token.clone(),
        csrf_field_name: options.csrf_field_name.clone(),
        resolve_url: runtime.resolve_url.clone(),
        bad_request_message: Some(message(
            options,
            &options.bad_request_key,
            "error.bad_request_message",
        )),
        internal_error_message: Some(message(
            options,
            &options.internal_error_key,
            "error.internal_message",
        )),
        not_found_message: Some(message(
            options,
            &options.not_found_key,
            "error.not_found_message",
        )),
        translate: options.translate_key.clone(),
        surface: Some(surface),
        default_role: Some(default_role),
        normalize_role: Some(Arc::new(|role| {
            crate::attachments::normalize_media_attachment_role(role).into()
        })),
        role_options: runtime.role_options(),
        build_picker_page: Some(build_picker),
        render_picker: Some(render_picker),
        current_inputs: Some(current),
        preview_items: Some(preview),
        build_manager: None,
        render_manager: None,
        load_shortcode_items: Some(shortcodes),
        total_pages: runtime.total_pages.clone(),
        render_modal: None,
        mounts_for_scope: runtime.mounts_for_scope.clone(),
        parse_input: None,
        validate_input: Some(validate),
        create_asset: Some(create),
        render_create: None,
        render_preview: None,
    };
    let mut factory = MediaAssetFlowFactory { base };
    let builder = factory.clone();
    factory.base.build_manager = Some(Arc::new(move |request, form, surface, items| {
        builder.build_attachment_manager(request, form, surface, items)
    }));
    factory.base.io.write_patch = Some(factory.base.patch_writer());
    Ok(factory)
}

/// Resolve the default attachment role for a media surface through the runtime.
fn asset_default_role_resolver<E: Send + 'static, R: Send + Sync + 'static>(
    runtime: &MediaAssetStoreRuntime<E, R>,
) -> MediaDefaultRoleResolver {
    let rt = runtime.clone();
    Arc::new(
        move |_request: &Request, surface: &crate::media::surface::MediaSurfaceRequest| {
            rt.default_role(surface).into()
        },
    )
}

/// Load current attachment inputs for a surface through the runtime.
fn asset_current_inputs_loader<E: Send + 'static, R: Send + Sync + 'static>(
    runtime: &MediaAssetStoreRuntime<E, R>,
) -> MediaAttachmentInputsLoader<E, R> {
    let rt = runtime.clone();
    Arc::new(
        move |request: &Request,
              surface: crate::media::surface::MediaSurfaceRequest,
              form: Arc<effect_server::ByteFormData>| {
            rt.current_attachment_inputs(request, &surface, Some(form))
        },
    )
}

/// Preview attachment items from collected inputs through the runtime.
fn asset_preview_items_loader<E: Send + 'static, R: Send + Sync + 'static>(
    runtime: &MediaAssetStoreRuntime<E, R>,
) -> MediaAttachmentItemsPreviewer<E, R> {
    let rt = runtime.clone();
    Arc::new(move |request: &Request, inputs| {
        rt.preview_attachment_items_from_inputs(request, inputs)
    })
}

/// Load shortcode items for a media query through the runtime.
fn asset_shortcode_items_loader<E: Send + 'static, R: Send + Sync + 'static>(
    runtime: &MediaAssetStoreRuntime<E, R>,
) -> MediaShortcodeItemsLoader<E, R> {
    let rt = runtime.clone();
    Arc::new(move |request: &Request, query| rt.load_shortcode_items(request, query))
}

fn asset_surface_resolver<E: Send + 'static, R: Send + Sync + 'static>(
    runtime: &MediaAssetStoreRuntime<E, R>,
) -> MediaSurfaceResolver {
    let rt = runtime.clone();
    Arc::new(
        move |request: &Request, form: &effect_server::ByteFormData| {
            rt.surface_request(request, Some(form))
        },
    ) as MediaSurfaceResolver
}

fn form_asset_creator<E: Send + 'static, R: Send + Sync + 'static>(
    runtime: &MediaAssetStoreRuntime<E, R>,
) -> MediaAssetCreator<MediaAssetFormInput, E, R> {
    let rt = runtime.clone();
    Arc::new(move |request: &Request, input| {
        let created = rt.create_asset_from_form(request, input);
        effect::effect_map! {program:created,map: crate::commands::InputBytes::from,}
    }) as MediaAssetCreator<MediaAssetFormInput, E, R>
}

fn picker_page_builder<E: Send + 'static, R: Send + Sync + 'static>(
    runtime: &MediaAssetStoreRuntime<E, R>,
    options: &MediaAssetManagementOptions<E, R>,
) -> MediaPickerPageBuilder<E, R> {
    let rt = runtime.clone();
    let io = options.io.clone();
    let translate = options.translate_key.clone();
    Arc::new(move |request: &Request, query, error, form| {
        let translate = translate.clone();
        let on_error = io.on_form_error.clone();
        rt.build_picker_page(
            request,
            crate::media::runtime::PickerPageInput {
                query,
                error_msg: error,
            },
            Some(form),
            io.form_policy,
            on_error,
            Arc::new(move |state| {
                let items = media_picker_items_from_result(
                    translate.as_ref(),
                    &state.request,
                    state.result.as_ref(),
                    &crate::media::presentation::MediaPickerItemOptions {
                        current_attachments: &state.current_attachments,
                        role: &crate::byte_text::encoding_text(state.surface.role.as_bytes()),
                        image_kind: &state.image_kind,
                        resolve: Some(&state.resolve_url),
                        hero_role: &state.hero_role,
                    },
                );
                crate::media::presentation::build_media_picker_page_from_owned_state(
                    MediaPickerPageStateOptions {
                        request: Some(state.request),
                        surface: state.surface,
                        query: state.query,
                        error_msg: state.error_msg,
                        total: state.total,
                        default_root_id: state.default_picker_root_id,
                        default_create_root_id: state.default_create_root_id,
                        default_role: state.default_role,
                        default_page_size: state.default_page_size,
                        attach_url: state.attach_url,
                        create_base_path: state.create_base_path,
                        inline_surface: state.inline_surface,
                        context_label: state.context_label,
                        filter_action: state.filter_action,
                        items,
                        current_attachments: state.current_attachments,
                        total_pages: state.total_pages,
                        translate_key: translate.clone(),
                    },
                )
            }),
        )
    }) as MediaPickerPageBuilder<E, R>
}

fn picker_page_renderer<E: Send + 'static, R: Send + Sync + 'static>(
    options: &MediaAssetManagementOptions<E, R>,
) -> MediaPickerPageRenderer {
    let translate = options.translate_key.clone();
    let args = options.translate_args.clone();
    let token = options.csrf_token.clone();
    let field = options.csrf_field_name.clone();
    Arc::new(move |page: MediaPickerPageVM| {
        let request = page.request.as_ref();
        let args = |key: &str, values: &[String]| {
            request
                .and_then(|request| args.as_ref().map(|args| args(request, key, values)))
                .unwrap_or_else(|| {
                    request.map_or_else(
                        || key.into(),
                        |request| media_translate(translate.as_ref(), request, key),
                    )
                })
        };
        let render = MediaPickerRenderOptions {
            csrf_token: request
                .and_then(|request| token.as_ref().map(|resolve| resolve(request)))
                .unwrap_or_default(),
            csrf_field_name: request
                .and_then(|request| field.as_ref().map(|resolve| resolve(request)))
                .unwrap_or_default(),
            attachment_payload_inputs: Some(Arc::new(media_attachment_payload_inputs)),
            item_card: None,
            pagination: None,
        };
        default_media_picker(
            MediaRenderContext {
                request,
                translate: translate.as_ref(),
                translate_args: Some(&args),
            },
            &page,
            &render.csrf_token,
            &render.csrf_field_name,
        )
    })
}

fn asset_input_validator<E: Send + 'static, R: Send + Sync + 'static>(
    options: &MediaAssetManagementOptions<E, R>,
) -> MediaInputValidator<MediaAssetFormInput> {
    let translate = options.translate_key.clone();
    let key = if options.url_required_key.is_empty() {
        "media.form.validation.url_required".into()
    } else {
        options.url_required_key.clone()
    };
    Arc::new(move |request: &Request, input: &MediaAssetFormInput| {
        crate::media::assets::validate_media_asset_url(
            input,
            &media_translate(translate.as_ref(), request, &key),
        )
    })
}

fn asset_flow_io<E: Send + 'static, R: Send + Sync + 'static>(
    options: &MediaAssetManagementOptions<E, R>,
) -> MediaFlowIO<E, R> {
    let mut io = options.io.clone();
    io.write_html = options.render_html.clone().map(|render| {
        Arc::new(move |request: &Request, markup| render(request, Some(markup)))
            as MediaFlowHTMLWriter<E, R>
    });
    io.write_patches = Some(Arc::new(
        |_request, patches| effect::effect_sync! {body:move||crate::media::surface::write_media_patches(&patches)},
    ));
    io
}

/// Compose asset flow factories with page, access, and mutation dependencies into a controller.
///
/// # Errors
/// Returns [`crate::media::MediaError::InvalidPageSize`] if any configured management page size is non-positive.
pub fn new_media_asset_management_controller<
    E: std::error::Error + Send + 'static,
    R: Send + Sync + 'static,
>(
    options: MediaAssetManagementOptions<E, R>,
) -> Result<MediaManagementController<MediaAssetFormInput, E, R>, crate::media::MediaError> {
    let factory = new_media_asset_flow_factory(&options)?;
    let rt = options.runtime.clone();
    let picker = factory.clone();
    let attach = factory.clone();
    let mutate = factory.clone();
    let shortcode = factory.clone();
    let create = factory.clone();
    let preview = factory;
    new_media_management_controller(MediaManagementControllerOptions {
        resource_kind: options.resource_kind.clone(),
        inline_surface: rt.resolved_inline_surface(),
        list_page_size: options.library_page_size,
        io: options.io.clone(),
        require_access: options.require_access.clone(),
        library_path: rt.library_url.clone(),
        request_language: options.request_language.clone(),
        mutation_route_path: options.mutation_route_path.clone(),
        bad_request_message: Some(message(
            &options,
            &options.bad_request_key,
            "error.bad_request_message",
        )),
        internal_error_message: Some(message(
            &options,
            &options.internal_error_key,
            "error.internal_message",
        )),
        not_found_message: Some(message(
            &options,
            &options.not_found_key,
            "error.not_found_message",
        )),
        render_html: options.render_html,
        list_page: options.list_page,
        form_page: options.form_page,
        item_exists: Some(Arc::new(move |id| rt.asset_exists(id))),
        validation: options.validation,
        commands: options.commands,
        on_mutation_error: options.on_mutation_error,
        picker_search: Some(Arc::new(move |request| picker.base.picker_search(request))),
        picker_attach: Some(Arc::new(move |request| attach.base.picker_attach(request))),
        attachment_mutation: Some(Arc::new(move |request| {
            mutate.base.attachment_mutation(request)
        })),
        shortcode_modal: Some(Arc::new(move |request| {
            shortcode.base.shortcode_modal(request)
        })),
        inline_create: Some(Arc::new(move |request| create.inline_create(request))),
        inline_preview: Some(Arc::new(move |request| preview.inline_preview(request))),
    })
}

/// Native form/rendering bindings for constructing the complete management controller.
pub struct MediaAssetManagementControllerBindingOptions<
    C,
    E: Send + 'static,
    R: Send + Sync + 'static,
> {
    /// Shared management options supplemented with concrete page bindings.
    pub management: MediaAssetManagementOptions<E, R>,
    /// Resource definition registry used for route and page lookup.
    pub resources: Arc<dyn Registry + Send + Sync>,
    /// Optional builder translating declared route names into request URLs.
    pub route_path: Option<RoutePathBuilder>,
    /// Consumer effectful source of canonical form pages.
    pub forms: crate::forms::FormPageSource<C, E, R>,
    /// Shared context passed to the form page source.
    pub context: Arc<C>,
    /// Optional library page renderer.
    pub render_page: Option<MediaAssetListRenderPage>,
    /// Optional asset form page renderer.
    pub render_form_page: Option<MediaFormRenderPage>,
    /// Optional raw asset URL resolver used by page presenters.
    pub resolve_url: Option<MediaAssetURLResolver>,
    /// Optional library page state resolver.
    pub state: Option<super::list_page::MediaAssetListStateResolver>,
    /// Definition-backed resource page builder dependencies.
    pub page_options: crate::rendering::DefinitionResourcePageBuilderOptions<E, R>,
    /// Map invalid form requests into the consumer error family.
    pub invalid_request_error: MediaInvalidRequest<E>,
}

/// Construct definition-backed library/form builders, then compose the management controller.
///
/// # Errors
/// Returns [`crate::media::MediaError::InvalidPageSize`] if any configured management page size is non-positive.
pub fn new_media_asset_management_controller_from_bindings<
    C: Send + Sync + 'static,
    E: std::error::Error
        + From<crate::rendering::PaginationError>
        + From<crate::queries::QueryError>
        + Send
        + 'static,
    R: Send + Sync + 'static,
>(
    mut options: MediaAssetManagementControllerBindingOptions<C, E, R>,
) -> Result<MediaManagementController<MediaAssetFormInput, E, R>, crate::media::MediaError> {
    let _ = validate_management_page_sizes(&options.management)?;
    let definition = find_resource_definition(
        Some(options.resources.as_ref()),
        &options.management.resource_kind,
    );
    let target = |delete: bool| -> Option<MediaAssetDetailHref> {
        let path = options.route_path.clone()?;
        let definition = definition.as_ref()?;
        let route = if delete {
            definition.management_routes.delete.clone()
        } else if !definition.management_routes.edit.is_empty() {
            definition.management_routes.edit.clone()
        } else {
            definition.management_routes.list.clone()
        };
        let route = route.trim().to_owned();
        if route.is_empty() {
            return None;
        }
        Some(Arc::new(move |request, asset| {
            let id = asset.id.trim();
            if id.is_empty() {
                String::new()
            } else {
                path(request, &route, &[("id".into(), id.into())])
            }
        }))
    };
    options.management.list_page = Some(new_media_asset_list_page_builder(
        MediaAssetListPageBuilderOptions {
            store: options.management.runtime.assets.clone(),
            resources: options.resources.clone(),
            kind: options.management.resource_kind.clone(),
            manage: true,
            default_page_size: options.management.library_page_size,
            detail_href: target(false),
            delete_href: target(true),
            image_kind: "image".into(),
            resolve_url: options.resolve_url,
            state: options.state,
            translate_key: options.management.translate_key.clone(),
            page_options: options.page_options,
            render_page: options.render_page,
        },
    )?);
    options.management.form_page = Some(new_media_asset_form_page_builder(
        MediaAssetFormPageBuilderOptions {
            forms: options.forms,
            context: options.context,
            resources: options.resources,
            kind: options.management.resource_kind.clone(),
            runtime: options.management.runtime.clone(),
            route_path: options.route_path,
            translate_key: options.management.translate_key.clone(),
            render_page: options.render_form_page,
            invalid_request_error: options.invalid_request_error,
            form_policy: options.management.io.form_policy,
        },
    ));
    new_media_asset_management_controller(options.management)
}

/// The complete media service's caller-supplied capabilities and native adapters.
pub struct MediaAssetServiceOptions<C, E: Send + 'static, R: Send + Sync + 'static> {
    /// Concrete page and controller bindings for the service.
    pub bindings: MediaAssetManagementControllerBindingOptions<C, E, R>,
    /// Runtime binding overrides applied before service construction.
    pub runtime_bindings: crate::media::runtime::MediaAssetStoreRuntimeBindingOptions<E, R>,
    /// Declared media endpoint route names; defaults are resolved through the registry.
    pub route_names: MediaManagementRouteNames,
    /// Permission metadata applied to the declared media endpoints.
    pub route_permissions: MediaManagementRoutePermissions,
    /// Access-control capabilities applied by managed route composition.
    pub access: crate::routing::AccessControl<E, R>,
    /// Command service resolver or command binding configuration at this composition boundary.
    pub commands: MediaAssetCommandBindingOptions<E, R>,
    /// Validation service resolver or validation binding configuration at this composition boundary.
    pub validation: MediaAssetValidationBindingOptions<E>,
}
/// Required native owners retained by the service after composition.
pub struct MediaAssetServiceBindings<E: Send + 'static, R: Send + Sync + 'static> {
    /// Retained canonical media asset runtime.
    runtime: MediaAssetStoreRuntime<E, R>,
    /// Retained media management controller.
    controller: MediaManagementController<MediaAssetFormInput, E, R>,
    /// Retained managed media route service.
    routes: crate::routing::Service<E, R>,
    /// Retained resource command binding configuration.
    commands: MediaAssetCommandBindingOptions<E, R>,
    /// Retained resource validation binding configuration.
    validation: MediaAssetValidationBindingOptions<E>,
}
impl<E: std::error::Error + Send + 'static, R: Send + Sync + 'static>
    MediaAssetServiceBindings<E, R>
{
    #[must_use]
    /// Clone the retained canonical media asset runtime.
    pub fn runtime(&self) -> MediaAssetStoreRuntime<E, R> {
        self.runtime.clone()
    }
    #[must_use]
    /// Clone the retained management controller sharing its endpoint configuration.
    pub fn controller(&self) -> MediaManagementController<MediaAssetFormInput, E, R> {
        self.controller.clone()
    }
    #[must_use]
    /// Borrow the retained managed media route service.
    pub const fn route_service(&self) -> &crate::routing::Service<E, R> {
        &self.routes
    }
    /// Register retained media routes within the supplied execution and owner scope.
    pub fn register_routes<X>(
        &self,
        execution: &crate::routing::RouteExecution<R, X>,
        owner: &effect::Scope<X>,
        router: Option<effect_server::Router<E, R>>,
        mounter: Option<&crate::routing::ManagedRouteMounter<E, R>>,
    ) -> Effect<super::routes::RegisteredMediaRoutes<E, R, X>, X, R>
    where
        X: From<crate::routing::ManagedStartError<E>> + Send + Sync + 'static,
        R: effect::HasClock + effect::HasConsole + effect::HasTaskSpawner,
    {
        crate::cms! { register_routes; service: self.routes, execution: execution, scope: owner, router: router, mounter: mounter, }
    }
    /// Install configured asset command executors into the caller's binding map.
    pub fn bind_resource_commands(
        &self,
        bindings: &crate::commands::ResourceCommandBindings<E, R>,
    ) {
        bind_media_asset_resource_commands(bindings, self.commands.clone());
    }
    /// Install configured asset validators into the caller's binding map.
    pub fn bind_resource_validation(
        &self,
        bindings: &crate::validation::Bindings<crate::commands::CommandInput, E, R>,
    ) {
        bind_media_asset_resource_validation(bindings, self.validation.clone());
    }
}
impl<E: std::error::Error + Send + 'static, R: Send + Sync + 'static>
    crate::media::runtime::MediaAssetRuntimeProvider<E, R> for MediaAssetServiceBindings<E, R>
{
    /// Clone the retained canonical media asset runtime for the provider contract.
    fn runtime(&self) -> MediaAssetStoreRuntime<E, R> {
        self.runtime.clone()
    }
}
impl<E: std::error::Error + Send + 'static, R: Send + Sync + 'static>
    crate::media::runtime::MediaAssetControllerProvider<
        MediaManagementController<MediaAssetFormInput, E, R>,
    > for MediaAssetServiceBindings<E, R>
{
    /// Clone the retained controller for the provider contract.
    fn controller(&self) -> MediaManagementController<MediaAssetFormInput, E, R> {
        self.controller.clone()
    }
}
impl<E: std::error::Error + Send + 'static, R: Send + Sync + 'static>
    crate::media::runtime::MediaAssetService<E, R> for MediaAssetServiceBindings<E, R>
{
    /// Delegate resource command registration to the retained media binding configuration.
    fn bind_resource_commands(&self, bindings: &crate::commands::ResourceCommandBindings<E, R>) {
        self.bind_resource_commands(bindings);
    }
    /// Delegate resource validation registration to the retained media binding configuration.
    fn bind_resource_validation(
        &self,
        bindings: &crate::validation::Bindings<crate::commands::CommandInput, E, R>,
    ) {
        self.bind_resource_validation(bindings);
    }
}
/// Construct the retained media service bindings from caller options.
///
/// # Errors
/// Returns [`MediaServiceError::Media`] when runtime or management page-size validation fails,
/// or [`MediaServiceError::Route`] when managed route assembly fails.
pub fn new_media_asset_service_bindings<
    C: Send + Sync + 'static,
    E: std::error::Error
        + From<crate::rendering::PaginationError>
        + From<crate::queries::QueryError>
        + Send
        + 'static,
    R: Send + Sync + 'static,
>(
    mut options: MediaAssetServiceOptions<C, E, R>,
) -> Result<MediaAssetServiceBindings<E, R>, MediaServiceError> {
    let runtime = crate::media::runtime::resolve_media_asset_service_runtime(
        options.bindings.management.runtime.clone(),
        options.runtime_bindings,
    )?;
    let kind = crate::media::runtime::resolve_media_asset_service_kind(
        &options.bindings.management.resource_kind,
    );
    let names = if options.route_names == MediaManagementRouteNames::default() {
        media_management_route_names_from_registry(Some(options.bindings.resources.as_ref()), &kind)
    } else {
        options.route_names
    };
    options.bindings.management.runtime = runtime.clone();
    options.bindings.management.resource_kind = kind.clone();
    options.commands.runtime = runtime.clone();
    options.commands.kind = kind.clone();
    options.validation.kind = kind;
    let controller = new_media_asset_management_controller_from_bindings(options.bindings)?;
    let routes = media_management_route_service(
        &names,
        &controller.handlers(),
        &options.access,
        &options.route_permissions,
    )?;
    Ok(MediaAssetServiceBindings {
        runtime,
        controller,
        routes,
        commands: options.commands,
        validation: options.validation,
    })
}
/// Construct the complete media experience without owning its application host.
///
/// # Errors
/// Returns [`MediaServiceError`] when runtime, page-size, or managed-route validation fails.
pub fn new_media_asset_service<
    C: Send + Sync + 'static,
    E: std::error::Error
        + From<crate::rendering::PaginationError>
        + From<crate::queries::QueryError>
        + Send
        + 'static,
    R: Send + Sync + 'static,
>(
    options: MediaAssetServiceOptions<C, E, R>,
) -> Result<MediaAssetServiceBindings<E, R>, MediaServiceError> {
    new_media_asset_service_bindings(options)
}
