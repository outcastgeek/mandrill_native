//! Media fragment flows over supplied consumer capabilities and native replies.

use crate::media::{
    presentation::{MediaPickerPageVM, ShortcodeToolsProps},
    surface::{MediaQuery, MediaSurfaceRequest, MountsResolver},
};
use crate::{
    attachments::{
        MediaAttachmentFormItem, MediaAttachmentInput, MediaAttachmentManagerProps,
        MediaAttachmentRoleOptions, MediaFormPolicy, RoleNormalizer,
    },
    commands::InputBytes,
};
use effect::{Effect, effect, effect_sync};
use effect_server::{ByteFormData, Reply, Request, ServerError};
use effect_html::SharedHtml;
use std::sync::Arc;

/// Source media flow factories, sharing consumer capabilities and request-local policy.
mod factory;
/// Ordered picker, attachment, inline-creation and shortcode request flows.
mod handlers;
pub use factory::*;
pub use handlers::*;

/// Publish an error message with an explicit HTTP status for the request.
pub type MediaFlowErrorRenderer<E, R> =
    Arc<dyn Fn(&Request, u16, &str) -> Effect<Reply<E, R>, E, R> + Send + Sync>;
/// Publish one rendered fragment with its byte-preserving root identity and patch mode.
pub type MediaFlowPatchWriter<E, R> =
    Arc<dyn Fn(&Request, InputBytes, String, SharedHtml) -> Effect<Reply<E, R>, E, R> + Send + Sync>;
/// Publish an ordered collection of media fragment patches.
pub type MediaFlowPatchesWriter<E, R> = Arc<
    dyn Fn(&Request, Vec<crate::media::surface::MediaPatch>) -> Effect<Reply<E, R>, E, R>
        + Send
        + Sync,
>;
/// Publish rendered media markup as a native HTML reply.
pub type MediaFlowHTMLWriter<E, R> =
    Arc<dyn Fn(&Request, SharedHtml) -> Effect<Reply<E, R>, E, R> + Send + Sync>;
/// Publish rendered media markup with an explicit HTTP status.
pub type MediaFlowHTMLStatusWriter<E, R> =
    Arc<dyn Fn(&Request, u16, SharedHtml) -> Effect<Reply<E, R>, E, R> + Send + Sync>;
/// Resolve the target media surface from the request and decoded form.
pub type MediaSurfaceResolver =
    Arc<dyn Fn(&Request, &ByteFormData) -> MediaSurfaceRequest + Send + Sync>;
/// Choose a default attachment role for a resolved media surface.
pub type MediaDefaultRoleResolver =
    Arc<dyn Fn(&Request, &MediaSurfaceRequest) -> InputBytes + Send + Sync>;
/// Build picker page values from an admitted media query, message, and retained decoded form.
pub type MediaPickerPageBuilder<E, R> = Arc<
    dyn Fn(&Request, MediaQuery, String, Arc<ByteFormData>) -> Effect<MediaPickerPageVM, E, R>
        + Send
        + Sync,
>;
/// Render a complete picker page projection into `effect_html` markup.
pub type MediaPickerPageRenderer =
    Arc<dyn Fn(MediaPickerPageVM) -> Result<SharedHtml, crate::media::MediaError> + Send + Sync>;
/// Load current attachment inputs for the resolved surface and decoded form.
pub type MediaAttachmentInputsLoader<E, R> = Arc<
    dyn Fn(
            &Request,
            MediaSurfaceRequest,
            Arc<ByteFormData>,
        ) -> Effect<Vec<MediaAttachmentInput>, E, R>
        + Send
        + Sync,
>;
/// Project attachment inputs into displayable form items through an effectful consumer capability.
pub type MediaAttachmentItemsPreviewer<E, R> = Arc<
    dyn Fn(&Request, Vec<MediaAttachmentInput>) -> Effect<Vec<MediaAttachmentFormItem>, E, R>
        + Send
        + Sync,
>;
/// Build attachment manager props for the surface, or decline with `None`.
pub type MediaAttachmentManagerBuilder = Arc<
    dyn Fn(
            &Request,
            &ByteFormData,
            MediaSurfaceRequest,
            Vec<MediaAttachmentFormItem>,
        ) -> Option<MediaAttachmentManagerProps>
        + Send
        + Sync,
>;
/// Render attachment manager props into `effect_html` markup.
pub type MediaAttachmentManagerRenderer =
    Arc<dyn Fn(MediaAttachmentManagerProps) -> SharedHtml + Send + Sync>;
/// Load a shortcode-picker page of attachment items together with its total count.
pub type MediaShortcodeItemsLoader<E, R> = Arc<
    dyn Fn(&Request, MediaQuery) -> Effect<(Vec<MediaAttachmentFormItem>, i64), E, R> + Send + Sync,
>;
/// Render the shortcode tools modal from its presentation props.
pub type MediaShortcodeModalRenderer =
    Arc<dyn Fn(ShortcodeToolsProps) -> Result<SharedHtml, crate::media::MediaError> + Send + Sync>;
/// Decode consumer input from an already parsed request form.
pub type MediaInputParser<I> = Arc<dyn Fn(&Request, &ByteFormData) -> I + Send + Sync>;
/// Return the consumer validation message for parsed input.
pub type MediaInputValidator<I> = Arc<dyn Fn(&Request, &I) -> String + Send + Sync>;
/// Persist consumer input and yield the created asset identity.
pub type MediaAssetCreator<I, E, R> =
    Arc<dyn Fn(&Request, I) -> Effect<InputBytes, E, R> + Send + Sync>;
/// Render inline creation state from decoded values, parsed input, message, and attachment previews.
pub type MediaCreateRenderer<I> = Arc<
    dyn Fn(
            &Request,
            &ByteFormData,
            I,
            String,
            Vec<MediaAttachmentFormItem>,
        ) -> MediaInlineCreateRender
        + Send
        + Sync,
>;
/// Render inline preview state from decoded values and parsed input.
pub type MediaPreviewRenderer<I> =
    Arc<dyn Fn(&Request, &ByteFormData, I) -> MediaInlineCreateRender + Send + Sync>;

#[derive(Clone)]
/// Rendered inline creation or preview fragment paired with its replacement root.
pub struct MediaInlineCreateRender {
    /// Byte-preserving identity of the fragment root to replace.
    pub root_id: InputBytes,
    /// `effect_html` component returned by the inline renderer.
    pub component: SharedHtml,
}
/// Shared transport capabilities; parsing retains the caller's explicit native bounds.
pub struct MediaFlowIO<E: Send + 'static, R: Send + Sync + 'static> {
    /// Optional previously decoded form retained across flow steps.
    pub form: Option<Arc<ByteFormData>>,
    /// Consumer-supplied native form parsing bounds.
    pub form_policy: MediaFormPolicy,
    /// Map native form-reading failures into the consumer error family.
    pub on_form_error: Arc<dyn Fn(ServerError) -> E + Send + Sync>,
    /// Optional error publisher receiving status and message.
    pub write_error: Option<MediaFlowErrorRenderer<E, R>>,
    /// Optional publisher for a single root-targeted fragment.
    pub write_patch: Option<MediaFlowPatchWriter<E, R>>,
    /// Optional publisher for ordered fragment patches.
    pub write_patches: Option<MediaFlowPatchesWriter<E, R>>,
    /// Optional HTML publisher accepting an explicit status.
    pub write_html_status: Option<MediaFlowHTMLStatusWriter<E, R>>,
    /// Optional native HTML reply publisher.
    pub write_html: Option<MediaFlowHTMLWriter<E, R>>,
}
impl<E: Send + 'static, R: Send + Sync + 'static> Clone for MediaFlowIO<E, R> {
    /// Clone callback and form handles while preserving owned flow configuration.
    fn clone(&self) -> Self {
        Self {
            form: self.form.clone(),
            form_policy: self.form_policy,
            on_form_error: self.on_form_error.clone(),
            write_error: self.write_error.clone(),
            write_patch: self.write_patch.clone(),
            write_patches: self.write_patches.clone(),
            write_html_status: self.write_html_status.clone(),
            write_html: self.write_html.clone(),
        }
    }
}

/// Picker search dependencies, pagination settings, and failure messages.
pub struct MediaPickerSearchFlowOptions<E: Send + 'static, R: Send + Sync + 'static> {
    /// Shared request form and reply publication capabilities.
    pub io: MediaFlowIO<E, R>,
    /// Message used for invalid media flow requests.
    pub bad_request_message: String,
    /// Message used when a required operation cannot complete.
    pub internal_error_message: String,
    /// Configured item count per picker or shortcode page.
    pub page_size: i64,
    /// Fallback navigation path used by the flow.
    pub redirect_path: String,
    /// Optional effectful picker-page builder.
    pub build_page: Option<MediaPickerPageBuilder<E, R>>,
    /// Optional picker-page `effect_html` renderer.
    pub render_picker: Option<MediaPickerPageRenderer>,
}
impl<E: Send + 'static, R: Send + Sync + 'static> Clone for MediaPickerSearchFlowOptions<E, R> {
    /// Clone callback and form handles while preserving owned flow configuration.
    fn clone(&self) -> Self {
        Self {
            io: self.io.clone(),
            bad_request_message: self.bad_request_message.clone(),
            internal_error_message: self.internal_error_message.clone(),
            page_size: self.page_size,
            redirect_path: self.redirect_path.clone(),
            build_page: self.build_page.clone(),
            render_picker: self.render_picker.clone(),
        }
    }
}

/// Attachment selection dependencies for updating the manager and picker fragments.
pub struct MediaPickerAttachFlowOptions<E: Send + 'static, R: Send + Sync + 'static> {
    /// Shared request form and reply publication capabilities.
    pub io: MediaFlowIO<E, R>,
    /// Message used for invalid media flow requests.
    pub bad_request_message: String,
    /// Message used when a required operation cannot complete.
    pub internal_error_message: String,
    /// Optional resolver for the form-targeted media surface.
    pub surface: Option<MediaSurfaceResolver>,
    /// Optional consumer attachment-role normalization callback.
    pub normalize_role: Option<RoleNormalizer>,
    /// Hero/gallery role configuration used by attachment mutations.
    pub role_options: MediaAttachmentRoleOptions,
    /// Optional effectful loader for current attachment inputs.
    pub current_inputs: Option<MediaAttachmentInputsLoader<E, R>>,
    /// Optional effectful projector from inputs to presented attachment items.
    pub preview_items: Option<MediaAttachmentItemsPreviewer<E, R>>,
    /// Optional builder for the replacement attachment-manager props.
    pub build_manager: Option<MediaAttachmentManagerBuilder>,
    /// Optional renderer for the replacement attachment-manager component.
    pub render_manager: Option<MediaAttachmentManagerRenderer>,
    /// Configured item count per picker or shortcode page.
    pub page_size: i64,
    /// Feedback shown when no asset identity was selected.
    pub no_selection_message: String,
    /// Optional resolver for newly attached asset roles.
    pub default_role: Option<MediaDefaultRoleResolver>,
    /// Optional effectful picker-page builder.
    pub build_page: Option<MediaPickerPageBuilder<E, R>>,
    /// Optional picker-page `effect_html` renderer.
    pub render_picker: Option<MediaPickerPageRenderer>,
}
impl<E: Send + 'static, R: Send + Sync + 'static> Clone for MediaPickerAttachFlowOptions<E, R> {
    /// Clone callback and form handles while preserving owned flow configuration.
    fn clone(&self) -> Self {
        Self {
            io: self.io.clone(),
            bad_request_message: self.bad_request_message.clone(),
            internal_error_message: self.internal_error_message.clone(),
            surface: self.surface.clone(),
            normalize_role: self.normalize_role.clone(),
            role_options: self.role_options.clone(),
            current_inputs: self.current_inputs.clone(),
            preview_items: self.preview_items.clone(),
            build_manager: self.build_manager.clone(),
            render_manager: self.render_manager.clone(),
            page_size: self.page_size,
            no_selection_message: self.no_selection_message.clone(),
            default_role: self.default_role.clone(),
            build_page: self.build_page.clone(),
            render_picker: self.render_picker.clone(),
        }
    }
}

/// Current attachment loading, role normalization, and manager rendering for mutations.
pub struct MediaAttachmentMutationFlowOptions<E: Send + 'static, R: Send + Sync + 'static> {
    /// Shared request form and reply publication capabilities.
    pub io: MediaFlowIO<E, R>,
    /// Message used for invalid media flow requests.
    pub bad_request_message: String,
    /// Message used when a required operation cannot complete.
    pub internal_error_message: String,
    /// Optional resolver for the form-targeted media surface.
    pub surface: Option<MediaSurfaceResolver>,
    /// Optional consumer attachment-role normalization callback.
    pub normalize_role: Option<RoleNormalizer>,
    /// Hero/gallery role configuration used by attachment mutations.
    pub role_options: MediaAttachmentRoleOptions,
    /// Optional effectful loader for current attachment inputs.
    pub current_inputs: Option<MediaAttachmentInputsLoader<E, R>>,
    /// Optional effectful projector from inputs to presented attachment items.
    pub preview_items: Option<MediaAttachmentItemsPreviewer<E, R>>,
    /// Optional builder for the replacement attachment-manager props.
    pub build_manager: Option<MediaAttachmentManagerBuilder>,
    /// Optional renderer for the replacement attachment-manager component.
    pub render_manager: Option<MediaAttachmentManagerRenderer>,
}
impl<E: Send + 'static, R: Send + Sync + 'static> Clone
    for MediaAttachmentMutationFlowOptions<E, R>
{
    /// Clone callback and form handles while preserving owned flow configuration.
    fn clone(&self) -> Self {
        Self {
            io: self.io.clone(),
            bad_request_message: self.bad_request_message.clone(),
            internal_error_message: self.internal_error_message.clone(),
            surface: self.surface.clone(),
            normalize_role: self.normalize_role.clone(),
            role_options: self.role_options.clone(),
            current_inputs: self.current_inputs.clone(),
            preview_items: self.preview_items.clone(),
            build_manager: self.build_manager.clone(),
            render_manager: self.render_manager.clone(),
        }
    }
}

/// Consumer parsing, validation, creation, and rendering dependencies for inline media creation.
pub struct MediaInlineCreateFlowOptions<I, E: Send + 'static, R: Send + Sync + 'static> {
    /// Shared request form and reply publication capabilities.
    pub io: MediaFlowIO<E, R>,
    /// Message used for invalid media flow requests.
    pub bad_request_message: String,
    /// Message used when a required operation cannot complete.
    pub internal_error_message: String,
    /// Optional resolver for the form-targeted media surface.
    pub surface: Option<MediaSurfaceResolver>,
    /// Optional consumer attachment-role normalization callback.
    pub normalize_role: Option<RoleNormalizer>,
    /// Hero/gallery role configuration used by attachment mutations.
    pub role_options: MediaAttachmentRoleOptions,
    /// Optional effectful loader for current attachment inputs.
    pub current_inputs: Option<MediaAttachmentInputsLoader<E, R>>,
    /// Optional effectful projector from inputs to presented attachment items.
    pub preview_items: Option<MediaAttachmentItemsPreviewer<E, R>>,
    /// Optional builder for the replacement attachment-manager props.
    pub build_manager: Option<MediaAttachmentManagerBuilder>,
    /// Optional renderer for the replacement attachment-manager component.
    pub render_manager: Option<MediaAttachmentManagerRenderer>,
    /// Optional resolver for newly attached asset roles.
    pub default_role: Option<MediaDefaultRoleResolver>,
    /// Optional parser producing consumer input from decoded form values.
    pub parse_input: Option<MediaInputParser<I>>,
    /// Optional validation callback producing a message for parsed input.
    pub validate_input: Option<MediaInputValidator<I>>,
    /// Optional effectful consumer asset persistence callback.
    pub create_asset: Option<MediaAssetCreator<I, E, R>>,
    /// Optional renderer for the inline creation state.
    pub render_create: Option<MediaCreateRenderer<I>>,
}
impl<I, E: Send + 'static, R: Send + Sync + 'static> Clone
    for MediaInlineCreateFlowOptions<I, E, R>
{
    /// Clone callback and form handles while preserving owned flow configuration.
    fn clone(&self) -> Self {
        Self {
            io: self.io.clone(),
            bad_request_message: self.bad_request_message.clone(),
            internal_error_message: self.internal_error_message.clone(),
            surface: self.surface.clone(),
            normalize_role: self.normalize_role.clone(),
            role_options: self.role_options.clone(),
            current_inputs: self.current_inputs.clone(),
            preview_items: self.preview_items.clone(),
            build_manager: self.build_manager.clone(),
            render_manager: self.render_manager.clone(),
            default_role: self.default_role.clone(),
            parse_input: self.parse_input.clone(),
            validate_input: self.validate_input.clone(),
            create_asset: self.create_asset.clone(),
            render_create: self.render_create.clone(),
        }
    }
}

/// Consumer parsing and rendering dependencies for inline media previews.
pub struct MediaInlinePreviewFlowOptions<I, E: Send + 'static, R: Send + Sync + 'static> {
    /// Shared request form and reply publication capabilities.
    pub io: MediaFlowIO<E, R>,
    /// Message used for invalid media flow requests.
    pub bad_request_message: String,
    /// Message used when a required operation cannot complete.
    pub internal_error_message: String,
    /// Optional parser producing consumer input from decoded form values.
    pub parse_input: Option<MediaInputParser<I>>,
    /// Optional renderer for the inline preview state.
    pub render_preview: Option<MediaPreviewRenderer<I>>,
}
impl<I, E: Send + 'static, R: Send + Sync + 'static> Clone
    for MediaInlinePreviewFlowOptions<I, E, R>
{
    /// Clone callback and form handles while preserving owned flow configuration.
    fn clone(&self) -> Self {
        Self {
            io: self.io.clone(),
            bad_request_message: self.bad_request_message.clone(),
            internal_error_message: self.internal_error_message.clone(),
            parse_input: self.parse_input.clone(),
            render_preview: self.render_preview.clone(),
        }
    }
}

/// Shortcode modal query, mounting, item loading, pagination, and rendering dependencies.
pub struct MediaShortcodeModalFlowOptions<E: Send + 'static, R: Send + Sync + 'static> {
    /// Shared request form and reply publication capabilities.
    pub io: MediaFlowIO<E, R>,
    /// Message used for invalid media flow requests.
    pub bad_request_message: String,
    /// Message used when a required operation cannot complete.
    pub internal_error_message: String,
    /// Configured item count per picker or shortcode page.
    pub page_size: i64,
    /// Fallback page size when the configured page size is nonpositive.
    pub default_page_size: i64,
    /// Fallback modal root identity when the request supplies none.
    pub default_root_id: String,
    /// Fallback navigation path used by the flow.
    pub redirect_path: String,
    /// Library destination made available to shortcode tooling.
    pub library_url: String,
    /// Optional resolver for the form-targeted media surface.
    pub surface: Option<MediaSurfaceResolver>,
    /// Optional resolver of media mounts for the surface scope.
    pub mounts_for_scope: Option<MountsResolver>,
    /// Optional shortcode item loader returning rows and total count.
    pub load_items: Option<MediaShortcodeItemsLoader<E, R>>,
    /// Optional page-count calculation from total rows and page size.
    pub total_pages: Option<Arc<dyn Fn(i64, i64) -> i64 + Send + Sync>>,
    /// Optional shortcode tools modal renderer.
    pub render_modal: Option<MediaShortcodeModalRenderer>,
}
impl<E: Send + 'static, R: Send + Sync + 'static> Clone for MediaShortcodeModalFlowOptions<E, R> {
    /// Clone callback and form handles while preserving owned flow configuration.
    fn clone(&self) -> Self {
        Self {
            io: self.io.clone(),
            bad_request_message: self.bad_request_message.clone(),
            internal_error_message: self.internal_error_message.clone(),
            page_size: self.page_size,
            default_page_size: self.default_page_size,
            default_root_id: self.default_root_id.clone(),
            redirect_path: self.redirect_path.clone(),
            library_url: self.library_url.clone(),
            surface: self.surface.clone(),
            mounts_for_scope: self.mounts_for_scope.clone(),
            load_items: self.load_items.clone(),
            total_pages: self.total_pages.clone(),
            render_modal: self.render_modal.clone(),
        }
    }
}
