//! Resource-specific renderer callbacks; all page and field DTOs remain canonical.

use crate::{
    attachments::{MediaAttachmentManagerProps, MediaSurfaceMounts},
    definitions::{ResourceKind, ResourceSectionKey},
    forms::{LocalizedTabsProps, ResourceFormPageVM},
};
use effect_html::SharedHtml;
use effect_server::Request;
use std::{collections::BTreeMap, num::NonZeroU32, sync::Arc};

/// Default semantic action variant emitted on `data-variant`.
pub const ACTION_VARIANT_DEFAULT: &str = "default";
/// Primary semantic action variant emitted on `data-variant`.
pub const ACTION_VARIANT_PRIMARY: &str = "primary";
/// Outline semantic action variant emitted on `data-variant`.
pub const ACTION_VARIANT_OUTLINE: &str = "outline";
/// Ghost semantic action variant emitted on `data-variant`.
pub const ACTION_VARIANT_GHOST: &str = "ghost";
/// Destructive semantic action variant emitted on `data-variant`.
pub const ACTION_VARIANT_DESTRUCTIVE: &str = "destructive";

/// Request and translation context shared with canonical media presenters.
pub type ResourceRenderContext<'a> = crate::media::presentation::MediaRenderContext<'a>;
/// Render localized form tabs within the callback lifetime.
pub type LocalizedTabsRenderer<'a> =
    Arc<dyn Fn(&LocalizedTabsProps) -> SharedHtml + Send + Sync + 'a>;
/// Render attachment-manager props within the callback lifetime.
pub type MediaAttachmentManagerRenderer<'a> =
    Arc<dyn Fn(&MediaAttachmentManagerProps) -> SharedHtml + Send + Sync + 'a>;

#[derive(Clone, Default)]
/// Optional specialized widget renderers and explicit form defaults used while composing resource fields.
pub struct ResourceFormRenderOptions<'a> {
    /// Optional renderer for localized tab widget props.
    pub localized_tabs: Option<LocalizedTabsRenderer<'a>>,
    /// Optional renderer for attachment manager props.
    pub media_attachment_manager: Option<MediaAttachmentManagerRenderer<'a>>,
    /// Explicit fallback row count for textarea/collection fields when `field.rows <= 0`.
    pub default_textarea_rows: Option<NonZeroU32>,
}

#[derive(Clone, Default)]
/// Request context and labels supplied to a resource breadcrumb component.
pub struct ResourcePageBreadcrumbProps<'a> {
    /// Optional native request supplied to the breadcrumb renderer.
    pub request: Option<&'a Request>,
    /// Dashboard destination used by breadcrumb navigation.
    pub dashboard_route: String,
    /// Display label for the dashboard breadcrumb.
    pub dashboard_label: String,
    /// Current-page breadcrumb label.
    pub current: String,
    /// Optional consumer class string supplied to breadcrumb rendering.
    pub class: String,
}

/// Render the resource breadcrumb from its prepared navigation props.
pub type ResourceBreadcrumbRenderer =
    Arc<dyn Fn(&ResourcePageBreadcrumbProps) -> SharedHtml + Send + Sync>;
/// Render a supplied message or class string into `effect_html` [`SharedHtml`].
pub type ResourceTextRenderer<'a> = Arc<dyn Fn(&str) -> SharedHtml + Send + Sync + 'a>;
/// Render submit actions with the supplied optional consumer class string.
pub type ResourceFormActionsRenderer =
    Arc<dyn Fn(&[ManagementFormActionProps], &str) -> SharedHtml + Send + Sync>;
/// Render the modal roots declared by the media mounts.
pub type ResourceMediaRootsRenderer = Arc<dyn Fn(&MediaSurfaceMounts) -> SharedHtml + Send + Sync>;
/// Build form attributes from the complete resource form page projection.
pub type ResourceFormAttributesBuilder =
    Arc<dyn Fn(&ResourceFormPageVM) -> BTreeMap<String, String> + Send + Sync>;
/// Resolve a section element ID from resource kind and section key.
pub type ResourceSectionContainerID =
    Arc<dyn Fn(&ResourceKind, &ResourceSectionKey) -> String + Send + Sync>;

#[derive(Clone, Default)]
/// Request-bound form security values and optional shell rendering hooks.
pub struct ResourcePageShellOptions<'a> {
    /// Whether page composition includes inline media actions.
    pub inline_media_actions: bool,
    /// Request-specific CSRF token placed in the form.
    pub csrf_token: String,
    /// Name of the hidden field carrying the CSRF token.
    pub csrf_field_name: String,
    /// Optional breadcrumb component renderer.
    pub breadcrumb: Option<ResourceBreadcrumbRenderer>,
    /// Optional status-message renderer.
    pub status_alert: Option<ResourceTextRenderer<'a>>,
    /// Optional live-submit alert renderer.
    pub live_submit_alerts: Option<ResourceTextRenderer<'a>>,
    /// Optional renderer for the form submit-action controls.
    pub form_submit_actions: Option<ResourceFormActionsRenderer>,
    /// Optional renderer for media modal root components.
    pub media_modal_roots: Option<ResourceMediaRootsRenderer>,
    /// Optional page-derived form attribute builder.
    pub form_attributes: Option<ResourceFormAttributesBuilder>,
    /// Specialized field widget renderers forwarded to form composition.
    pub form_render_options: ResourceFormRenderOptions<'a>,
    /// Optional resolver for section element IDs.
    pub section_container_id: Option<ResourceSectionContainerID>,
}

#[derive(Clone, Debug)]
/// Submit-button name, value, label, icon, and semantic variant.
pub struct ManagementFormActionProps {
    /// Submitted field name identifying the selected action.
    pub name: String,
    /// Submitted action value or option value.
    pub value: String,
    /// Display label for the control or option.
    pub label: String,
    /// Icon selector for the submit control.
    pub icon: String,
    /// Semantic action variant emitted on `data-variant`.
    pub variant: &'static str,
}

impl Default for ManagementFormActionProps {
    /// Create blank submit-button values with [`ACTION_VARIANT_DEFAULT`].
    fn default() -> Self {
        Self {
            name: String::new(),
            value: String::new(),
            label: String::new(),
            icon: String::new(),
            variant: ACTION_VARIANT_DEFAULT,
        }
    }
}

#[derive(Clone, Debug, Default)]
/// Target input synchronized from a select value or selected option data attribute.
pub struct SelectOptionDataSyncField {
    /// ID of the input synchronized when the select loads or changes.
    pub field_id: String,
    /// Selected option dataset key used unless the selected value is requested.
    pub data_key: String,
    /// Use the select value directly instead of a selected option data attribute.
    pub use_selected_value: bool,
}

#[derive(Clone, Debug, Default)]
/// Consumer option value, label, and attributes before field-option projection.
pub struct ResourceFieldOptionRecord {
    /// Submitted action value or option value.
    pub value: String,
    /// Display label for the control or option.
    pub label: String,
    /// Additional attributes preserved on the option projection.
    pub attrs: BTreeMap<String, String>,
}
