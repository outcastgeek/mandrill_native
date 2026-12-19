//! Source media flow factories, sharing consumer capabilities and request-local policy.
use super::{
    Arc, ByteFormData, InputBytes, MediaAssetCreator, MediaAttachmentFormItem,
    MediaAttachmentInputsLoader, MediaAttachmentItemsPreviewer, MediaAttachmentManagerBuilder,
    MediaAttachmentManagerProps, MediaAttachmentManagerRenderer,
    MediaAttachmentMutationFlowOptions, MediaAttachmentRoleOptions, MediaCreateRenderer,
    MediaDefaultRoleResolver, MediaFlowIO, MediaFlowPatchWriter, MediaInlineCreateFlowOptions,
    MediaInlineCreateRender, MediaInlinePreviewFlowOptions, MediaInputParser, MediaInputValidator,
    MediaPickerAttachFlowOptions, MediaPickerPageBuilder, MediaPickerPageRenderer,
    MediaPickerSearchFlowOptions, MediaPreviewRenderer, MediaShortcodeItemsLoader,
    MediaShortcodeModalFlowOptions, MediaShortcodeModalRenderer, MediaSurfaceRequest,
    MediaSurfaceResolver, MountsResolver, Reply, Request, RoleNormalizer, effect_sync,
    resolve_media_flow_surface,
};
use crate::media::runtime::{MediaRequestAssetURLResolver, MediaRequestURLResolver};

/// Shared consumer capabilities and request resolvers from which individual media flows are assembled.
pub struct MediaFlowFactory<I, E: Send + 'static, R: Send + Sync + 'static> {
    /// Shared decoded-form, parsing-policy, and reply-publication dependencies.
    pub io: MediaFlowIO<E, R>,
    /// Default library item count used as the shortcode pagination fallback.
    pub library_page_size: i64,
    /// Configured picker item count per page.
    pub picker_page_size: i64,
    /// Configured shortcode modal item count per page.
    pub shortcode_page_size: i64,
    /// Fallback target for native single-fragment patches.
    pub default_fragment_root_id: String,
    /// Configured fallback picker fragment identity.
    pub default_picker_root_id: String,
    /// Fallback inline creation drawer root identity.
    pub default_create_root_id: String,
    /// Fallback shortcode modal root identity.
    pub default_shortcode_root_id: String,
    /// Surface selector supplied to canonical attachment manager construction.
    pub inline_surface: String,
    /// Optional request resolver for the media creation destination.
    pub media_new_url: Option<MediaRequestURLResolver>,
    /// Optional request resolver for the media picker destination.
    pub picker_url: Option<MediaRequestURLResolver>,
    /// Optional request resolver for attachment mutation submission.
    pub attachment_mutation_url: Option<MediaRequestURLResolver>,
    /// Optional request resolver for library navigation.
    pub library_url: Option<MediaRequestURLResolver>,
    /// Optional request resolver for inline creation submission.
    pub inline_create_url: Option<MediaRequestURLResolver>,
    /// Optional request resolver for inline preview submission.
    pub inline_preview_url: Option<MediaRequestURLResolver>,
    /// Optional request resolver for shortcode tooling navigation.
    pub shortcode_url: Option<MediaRequestURLResolver>,
    /// Optional request resolver for the inline form CSRF token.
    pub csrf_token: Option<MediaRequestURLResolver>,
    /// Optional request resolver for the CSRF hidden-field name.
    pub csrf_field_name: Option<MediaRequestURLResolver>,
    /// Optional request-aware resolver for raw asset URL bytes.
    pub resolve_url: Option<MediaRequestAssetURLResolver>,
    /// Optional request resolver for invalid-request feedback.
    pub bad_request_message: Option<MediaRequestURLResolver>,
    /// Optional request resolver for internal flow failure feedback.
    pub internal_error_message: Option<MediaRequestURLResolver>,
    /// Optional request resolver for missing-item feedback.
    pub not_found_message: Option<MediaRequestURLResolver>,
    /// Optional request-aware translation lookup for canonical presenters.
    pub translate: Option<crate::localization::TranslateKeyFunc<Request>>,
    /// Optional resolver identifying the targeted media surface.
    pub surface: Option<MediaSurfaceResolver>,
    /// Optional resolver selecting the role for new attachments.
    pub default_role: Option<MediaDefaultRoleResolver>,
    /// Optional consumer attachment-role normalizer.
    pub normalize_role: Option<RoleNormalizer>,
    /// Hero/gallery semantics used by attachment input transformations.
    pub role_options: MediaAttachmentRoleOptions,
    /// Optional effectful picker page projection builder.
    pub build_picker_page: Option<MediaPickerPageBuilder<E, R>>,
    /// Optional `effect_html` renderer for picker page projections.
    pub render_picker: Option<MediaPickerPageRenderer>,
    /// Optional effectful loader of the surface's current attachments.
    pub current_inputs: Option<MediaAttachmentInputsLoader<E, R>>,
    /// Optional effectful conversion of attachment inputs into preview items.
    pub preview_items: Option<MediaAttachmentItemsPreviewer<E, R>>,
    /// Optional attachment-manager prop builder.
    pub build_manager: Option<MediaAttachmentManagerBuilder>,
    /// Optional attachment-manager renderer overriding the canonical request-bound renderer.
    pub render_manager: Option<MediaAttachmentManagerRenderer>,
    /// Optional shortcode page item and count loader.
    pub load_shortcode_items: Option<MediaShortcodeItemsLoader<E, R>>,
    /// Optional calculation of total pages from count and page size.
    pub total_pages: Option<Arc<dyn Fn(i64, i64) -> i64 + Send + Sync>>,
    /// Optional shortcode modal renderer overriding the canonical request-bound renderer.
    pub render_modal: Option<MediaShortcodeModalRenderer>,
    /// Optional resolver of media mounts for a surface scope.
    pub mounts_for_scope: Option<MountsResolver>,
    /// Optional consumer input parser over decoded form values.
    pub parse_input: Option<MediaInputParser<I>>,
    /// Optional consumer input validator producing display feedback.
    pub validate_input: Option<MediaInputValidator<I>>,
    /// Optional effectful consumer asset creator yielding its identity.
    pub create_asset: Option<MediaAssetCreator<I, E, R>>,
    /// Optional inline creation renderer.
    pub render_create: Option<MediaCreateRenderer<I>>,
    /// Optional inline preview renderer.
    pub render_preview: Option<MediaPreviewRenderer<I>>,
}
impl<I, E: Send + 'static, R: Send + Sync + 'static> Clone for MediaFlowFactory<I, E, R> {
    /// Clone shareable callback/form handles and owned factory configuration.
    fn clone(&self) -> Self {
        Self {
            io: self.io.clone(),
            library_page_size: self.library_page_size,
            picker_page_size: self.picker_page_size,
            shortcode_page_size: self.shortcode_page_size,
            default_fragment_root_id: self.default_fragment_root_id.clone(),
            default_picker_root_id: self.default_picker_root_id.clone(),
            default_create_root_id: self.default_create_root_id.clone(),
            default_shortcode_root_id: self.default_shortcode_root_id.clone(),
            inline_surface: self.inline_surface.clone(),
            media_new_url: self.media_new_url.clone(),
            picker_url: self.picker_url.clone(),
            attachment_mutation_url: self.attachment_mutation_url.clone(),
            library_url: self.library_url.clone(),
            inline_create_url: self.inline_create_url.clone(),
            inline_preview_url: self.inline_preview_url.clone(),
            shortcode_url: self.shortcode_url.clone(),
            csrf_token: self.csrf_token.clone(),
            csrf_field_name: self.csrf_field_name.clone(),
            resolve_url: self.resolve_url.clone(),
            bad_request_message: self.bad_request_message.clone(),
            internal_error_message: self.internal_error_message.clone(),
            not_found_message: self.not_found_message.clone(),
            translate: self.translate.clone(),
            surface: self.surface.clone(),
            default_role: self.default_role.clone(),
            normalize_role: self.normalize_role.clone(),
            role_options: self.role_options.clone(),
            build_picker_page: self.build_picker_page.clone(),
            render_picker: self.render_picker.clone(),
            current_inputs: self.current_inputs.clone(),
            preview_items: self.preview_items.clone(),
            build_manager: self.build_manager.clone(),
            render_manager: self.render_manager.clone(),
            load_shortcode_items: self.load_shortcode_items.clone(),
            total_pages: self.total_pages.clone(),
            render_modal: self.render_modal.clone(),
            mounts_for_scope: self.mounts_for_scope.clone(),
            parse_input: self.parse_input.clone(),
            validate_input: self.validate_input.clone(),
            create_asset: self.create_asset.clone(),
            render_create: self.render_create.clone(),
            render_preview: self.render_preview.clone(),
        }
    }
}

#[must_use]
/// Capture one trimmed static string in a request-independent resolver.
pub fn static_media_request_value(value: &str) -> MediaRequestURLResolver {
    let value = value.trim().to_owned();
    Arc::new(move |_| value.clone())
}
#[must_use]
/// Resolve a trimmed translation key for each request, retaining the key when no translator exists.
pub fn translated_media_message(
    key: &str,
    translate: Option<crate::localization::TranslateKeyFunc<Request>>,
) -> MediaRequestURLResolver {
    let key = key.trim().to_owned();
    Arc::new(move |request| {
        translate
            .as_ref()
            .map_or_else(|| key.clone(), |translate| translate(request, &key))
    })
}
/// Resolve and trim a request-dependent string, returning empty text when absent.
fn media_flow_message(request: &Request, resolve: Option<&MediaRequestURLResolver>) -> String {
    resolve.map_or_default(|resolve| resolve(request).trim().to_owned())
}

impl<I: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> MediaFlowFactory<I, E, R> {
    #[must_use]
    /// Build the native single-fragment reply writer with this factory's fallback root.
    pub fn patch_writer(&self) -> MediaFlowPatchWriter<E, R> {
        let root = self.default_fragment_root_id.clone();
        Arc::new(move |_request, id, mode, component| {
            let root = root.clone();
            effect_sync! { body: move || crate::media::surface::write_media_patch(id.as_bytes(),&mode,component.clone(),&root) }
        })
    }
    #[must_use]
    /// Bind request-resolved failure and redirect messages into picker search options.
    pub fn picker_search(&self, request: &Request) -> MediaPickerSearchFlowOptions<E, R> {
        MediaPickerSearchFlowOptions {
            io: self.io.clone(),
            page_size: self.picker_page_size,
            redirect_path: media_flow_message(request, self.library_url.as_ref()),
            bad_request_message: media_flow_message(request, self.bad_request_message.as_ref()),
            internal_error_message: media_flow_message(
                request,
                self.internal_error_message.as_ref(),
            ),
            build_page: self.build_picker_page.clone(),
            render_picker: self.render_picker.clone(),
        }
    }
    /// # Errors
    /// Returns a memory error if retaining the request for the default manager renderer fails. A supplied renderer is reused.
    pub fn picker_attach(
        &self,
        request: &Request,
    ) -> Result<MediaPickerAttachFlowOptions<E, R>, effect::memory::MemoryError> {
        let render_manager = self.manager_renderer(request)?;
        Ok(MediaPickerAttachFlowOptions {
            io: self.io.clone(),
            page_size: self.picker_page_size,
            bad_request_message: media_flow_message(request, self.bad_request_message.as_ref()),
            internal_error_message: media_flow_message(
                request,
                self.internal_error_message.as_ref(),
            ),
            no_selection_message: self.translate.as_ref().map_or_else(
                || "media.picker.attach_existing_hint".into(),
                |translate| translate(request, "media.picker.attach_existing_hint"),
            ),
            surface: self.surface.clone(),
            default_role: self.default_role.clone(),
            normalize_role: self.normalize_role.clone(),
            role_options: self.role_options.clone(),
            current_inputs: self.current_inputs.clone(),
            preview_items: self.preview_items.clone(),
            build_manager: self.build_manager.clone(),
            render_manager: Some(render_manager),
            build_page: self.build_picker_page.clone(),
            render_picker: self.render_picker.clone(),
        })
    }
    /// # Errors
    /// Returns a memory error if retaining the request for the default manager renderer fails. A supplied renderer is reused.
    pub fn attachment_mutation(
        &self,
        request: &Request,
    ) -> Result<MediaAttachmentMutationFlowOptions<E, R>, effect::memory::MemoryError> {
        let render_manager = self.manager_renderer(request)?;
        Ok(MediaAttachmentMutationFlowOptions {
            io: self.io.clone(),
            bad_request_message: media_flow_message(request, self.bad_request_message.as_ref()),
            internal_error_message: media_flow_message(
                request,
                self.internal_error_message.as_ref(),
            ),
            surface: self.surface.clone(),
            normalize_role: self.normalize_role.clone(),
            role_options: self.role_options.clone(),
            current_inputs: self.current_inputs.clone(),
            preview_items: self.preview_items.clone(),
            build_manager: self.build_manager.clone(),
            render_manager: Some(render_manager),
        })
    }
    /// # Errors
    /// Returns a memory error if retaining the request for the default modal renderer fails. A supplied renderer is reused.
    pub fn shortcode_modal(
        &self,
        request: &Request,
    ) -> Result<MediaShortcodeModalFlowOptions<E, R>, effect::memory::MemoryError> {
        let render_modal = self.modal_renderer(request)?;
        Ok(MediaShortcodeModalFlowOptions {
            io: self.io.clone(),
            page_size: self.shortcode_page_size,
            default_page_size: self.library_page_size,
            default_root_id: self.default_shortcode_root_id.clone(),
            redirect_path: media_flow_message(request, self.library_url.as_ref()),
            library_url: media_flow_message(request, self.shortcode_url.as_ref()),
            bad_request_message: media_flow_message(request, self.bad_request_message.as_ref()),
            internal_error_message: media_flow_message(
                request,
                self.internal_error_message.as_ref(),
            ),
            surface: self.surface.clone(),
            mounts_for_scope: self.mounts_for_scope.clone(),
            load_items: self.load_shortcode_items.clone(),
            total_pages: self.total_pages.clone(),
            render_modal: Some(render_modal),
        })
    }
    /// # Errors
    /// Returns a memory error if retaining the request for the default manager renderer fails. A supplied renderer is reused.
    pub fn inline_create(
        &self,
        request: &Request,
    ) -> Result<MediaInlineCreateFlowOptions<I, E, R>, effect::memory::MemoryError> {
        let render_manager = self.manager_renderer(request)?;
        Ok(MediaInlineCreateFlowOptions {
            io: self.io.clone(),
            bad_request_message: media_flow_message(request, self.bad_request_message.as_ref()),
            internal_error_message: media_flow_message(
                request,
                self.internal_error_message.as_ref(),
            ),
            surface: self.surface.clone(),
            default_role: self.default_role.clone(),
            normalize_role: self.normalize_role.clone(),
            role_options: self.role_options.clone(),
            parse_input: self.parse_input.clone(),
            validate_input: self.validate_input.clone(),
            create_asset: self.create_asset.clone(),
            render_create: self.render_create.clone(),
            current_inputs: self.current_inputs.clone(),
            preview_items: self.preview_items.clone(),
            build_manager: self.build_manager.clone(),
            render_manager: Some(render_manager),
        })
    }
    #[must_use]
    /// Bind parsing and preview rendering into request-local preview options.
    pub fn inline_preview(&self, request: &Request) -> MediaInlinePreviewFlowOptions<I, E, R> {
        MediaInlinePreviewFlowOptions {
            io: self.io.clone(),
            bad_request_message: media_flow_message(request, self.bad_request_message.as_ref()),
            internal_error_message: String::new(),
            parse_input: self.parse_input.clone(),
            render_preview: self.render_preview.clone(),
        }
    }
}
impl<I: Send + 'static, E: Send + 'static, R: Send + Sync + 'static> MediaFlowFactory<I, E, R> {
    /// Reuse a supplied renderer or retain the request for the canonical attachment manager.
    fn manager_renderer(
        &self,
        request: &Request,
    ) -> Result<MediaAttachmentManagerRenderer, effect::memory::MemoryError> {
        if let Some(render) = self.render_manager.as_ref() {
            return Ok(Arc::clone(render));
        }
        let request = request.try_clone()?;
        let translate = self.translate.clone();
        Ok(Arc::new(move |props| {
            crate::media::presentation::media_attachment_manager(
                crate::media::presentation::MediaRenderContext {
                    request: Some(&request),
                    translate: translate.as_ref(),
                    translate_args: None,
                },
                &props,
            )
        }))
    }
    /// Reuse a supplied renderer or retain the request for the canonical shortcode modal.
    fn modal_renderer(
        &self,
        request: &Request,
    ) -> Result<MediaShortcodeModalRenderer, effect::memory::MemoryError> {
        if let Some(render) = self.render_modal.as_ref() {
            return Ok(Arc::clone(render));
        }
        let request = request.try_clone()?;
        let translate = self.translate.clone();
        Ok(Arc::new(move |props| {
            crate::media::presentation::media_shortcode_modal(
                crate::media::presentation::MediaRenderContext {
                    request: Some(&request),
                    translate: translate.as_ref(),
                    translate_args: None,
                },
                &props,
            )
        }))
    }
}
/// The concrete asset-form specialization of the generic media factory.
pub struct MediaAssetFlowFactory<E: Send + 'static, R: Send + Sync + 'static> {
    /// Generic factory specialized with the canonical media asset form input.
    pub base: MediaFlowFactory<crate::media::assets::MediaAssetFormInput, E, R>,
}
impl<E: Send + 'static, R: Send + Sync + 'static> Clone for MediaAssetFlowFactory<E, R> {
    /// Clone shareable callback/form handles and owned factory configuration.
    fn clone(&self) -> Self {
        Self {
            base: self.base.clone(),
        }
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> MediaAssetFlowFactory<E, R> {
    /// # Errors
    /// Returns a memory error if retaining the request for the default manager renderer fails. A supplied renderer is reused.
    pub fn inline_create(
        &self,
        request: &Request,
    ) -> Result<
        MediaInlineCreateFlowOptions<crate::media::assets::MediaAssetFormInput, E, R>,
        effect::memory::MemoryError,
    > {
        let mut base = self.base.clone();
        let factory = self.clone();
        base.parse_input = Some(Arc::new(|_request, form| {
            crate::media::assets::media_asset_form_input_from_form(Some(form))
        }));
        base.render_create = Some(Arc::new(move |request, form, input, message, items| {
            factory.render_inline_create(request, form, input, message, items)
        }));
        base.inline_create(request)
    }
    #[must_use]
    /// Bind parsing and preview rendering into request-local preview options.
    pub fn inline_preview(
        &self,
        request: &Request,
    ) -> MediaInlinePreviewFlowOptions<crate::media::assets::MediaAssetFormInput, E, R> {
        let mut base = self.base.clone();
        let factory = self.clone();
        base.parse_input = Some(Arc::new(|_request, form| {
            crate::media::assets::media_asset_form_input_from_form(Some(form))
        }));
        base.render_preview = Some(Arc::new(move |request, form, input| {
            factory.render_inline_preview(request, form, &input)
        }));
        base.inline_preview(request)
    }
    #[must_use]
    /// Build canonical manager props using the resolved surface, mounts, URLs, and supplied attachment previews.
    pub fn build_attachment_manager(
        &self,
        request: &Request,
        form: &ByteFormData,
        surface: impl std::borrow::Borrow<MediaSurfaceRequest>,
        items: Vec<MediaAttachmentFormItem>,
    ) -> Option<MediaAttachmentManagerProps> {
        let surface: &MediaSurfaceRequest = std::borrow::Borrow::borrow(&surface);
        Some(
            crate::media::surface::build_media_attachment_manager_from_request(
                request,
                Some(form),
                &surface.scope,
                &surface.owner_content_id,
                items,
                &crate::media::surface::MediaAttachmentManagerOptions {
                    mounts_for_scope: self.base.mounts_for_scope.as_ref(),
                    picker_base_path: &media_flow_message(request, self.base.picker_url.as_ref()),
                    create_base_path: &media_flow_message(
                        request,
                        self.base.media_new_url.as_ref(),
                    ),
                    mutation_url: &media_flow_message(
                        request,
                        self.base.attachment_mutation_url.as_ref(),
                    ),
                    inline_surface: &self.base.inline_surface,
                },
            ),
        )
    }
    /// Resolve asset URLs through the request callback, or trim raw bytes when no resolver exists.
    fn asset_resolver<'a>(&'a self, request: &'a Request) -> impl Fn(&[u8]) -> InputBytes + 'a {
        move |raw| {
            self.base.resolve_url.as_ref().map_or_else(
                || InputBytes::from(raw).trim(),
                |resolve| resolve(request, raw).trim(),
            )
        }
    }
    /// Build and render the canonical inline drawer with surface roles, attachment previews, and request URLs.
    fn render_inline_create(
        &self,
        request: &Request,
        form: &ByteFormData,
        input: crate::media::assets::MediaAssetFormInput,
        message: String,
        items: Vec<MediaAttachmentFormItem>,
    ) -> MediaInlineCreateRender {
        let surface = resolve_media_flow_surface(request, form, self.base.surface.as_ref());
        let default = self
            .base
            .default_role
            .as_ref()
            .map_or_default(|resolve| resolve(request, &surface));
        let resolver = self.asset_resolver(request);
        let props = crate::media::presentation::build_media_inline_create_props_borrowed(
            &crate::media::presentation::MediaInlineCreatePropsOptions {
                request: None,
                form: None,
                input,
                surface,
                error_msg: message,
                attachments: items,
                default_root_id: self.base.default_create_root_id.clone(),
                default_role: crate::byte_text::encoding_text(default.as_bytes()),
                action_url: media_flow_message(request, self.base.inline_create_url.as_ref()),
                preview_url: media_flow_message(request, self.base.inline_preview_url.as_ref()),
                csrf_token: media_flow_message(request, self.base.csrf_token.as_ref()),
                csrf_field_name: media_flow_message(request, self.base.csrf_field_name.as_ref()),
                resolve_url: None,
            },
            Some(request),
            Some(form),
            Some(&resolver),
        );
        MediaInlineCreateRender {
            root_id: props.root_id.clone().into(),
            component: crate::media::presentation::media_inline_create_drawer(
                crate::media::presentation::MediaRenderContext {
                    request: Some(request),
                    translate: self.base.translate.as_ref(),
                    translate_args: None,
                },
                &props,
            ),
        }
    }
    /// Build and render the canonical inline preview with the request's asset URL resolver.
    fn render_inline_preview(
        &self,
        request: &Request,
        form: &ByteFormData,
        input: &crate::media::assets::MediaAssetFormInput,
    ) -> MediaInlineCreateRender {
        let resolver = self.asset_resolver(request);
        let props = crate::media::presentation::build_media_inline_create_preview_props_borrowed(
            Some(request),
            Some(form),
            input,
            "",
            Some(&resolver),
        );
        MediaInlineCreateRender {
            root_id: props.root_id.clone().into(),
            component: crate::media::presentation::media_inline_create_preview(
                crate::media::presentation::MediaRenderContext {
                    request: Some(request),
                    translate: self.base.translate.as_ref(),
                    translate_args: None,
                },
                &props,
            ),
        }
    }
}
/// Native multi-patch writer; delivery errors remain with the reply transport.
#[must_use]
pub fn write_media_datastar_patches<E: Send + 'static, R: Send + Sync + 'static>(
    patches: &[crate::media::surface::MediaPatch],
) -> Reply<E, R> {
    crate::media::surface::write_media_patches(patches)
}
