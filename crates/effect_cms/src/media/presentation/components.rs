//! Small media HTML primitives authored with `effect_html`.
//!
//! These preserve the source element identities, semantic `data-cms-part` hooks, and hidden
//! payload field names for the mount root, attachment payload inputs, preview frame, type badge
//! and provider chip without any hardcoded utility classes or inline styles.

use super::render::non_empty;
use super::view_text;

use effect_html::{SharedHtml, html};
use effect_server::Request;

use crate::attachments::{MediaAttachmentFormItem, normalize_media_attachment_role};
use crate::localization::TranslateKeyFunc;
use crate::media::assets::{MEDIA_KIND_DOCUMENT, MEDIA_KIND_IMAGE, MEDIA_KIND_VIDEO};
use crate::media::presentation::labels::media_kind_label;

/// Render one empty mount root.
#[must_use]
pub fn media_mount_root(id: &str) -> SharedHtml {
    let id = id.trim();
    if id.is_empty() {
        return SharedHtml::empty();
    }
    let id = id.to_owned();
    SharedHtml::from_node(html! { div id=(id) data-cms-part="media-mount-root" {} })
}

/// Render the hidden attachment payload fields.
#[must_use]
pub fn media_attachment_payload_inputs(items: &[MediaAttachmentFormItem]) -> SharedHtml {
    if items.is_empty() {
        return SharedHtml::empty();
    }
    let rows: Vec<(String, usize, String, String, String, String)> = items
        .iter()
        .enumerate()
        .map(|(index, item)| {
            (
                view_text(item.asset_id.trim()),
                index,
                media_payload_role(&item.role),
                view_text(item.title_override.trim()),
                view_text(item.caption.trim()),
                view_text(item.alt_override.trim()),
            )
        })
        .collect();
    SharedHtml::from_node(html! {
        @for (asset_id, index, role, title, caption, alt) in &rows {
            input type="hidden" name="attachment_ids[]" value=(asset_id);
            input type="hidden" name="attachment_positions[]" value=(*index);
            input type="hidden" name="attachment_roles[]" value=(role);
            input type="hidden" name="attachment_titles[]" value=(title);
            input type="hidden" name="attachment_captions[]" value=(caption);
            input type="hidden" name="attachment_alts[]" value=(alt);
        }
    })
}

/// Render the media preview frame or its kind fallback.
#[must_use]
pub fn media_preview_frame(
    request: Option<&Request>,
    translate: Option<&TranslateKeyFunc<Request>>,
    preview_url: &str,
    alt: &str,
    kind: &str,
    class: &str,
    alt_fallback: &str,
) -> SharedHtml {
    let preview_url = preview_url.trim().to_owned();
    let extra_class = class.trim().to_owned();
    let kind_norm = match kind.trim().to_ascii_lowercase().as_str() {
        MEDIA_KIND_VIDEO => MEDIA_KIND_VIDEO,
        MEDIA_KIND_DOCUMENT => MEDIA_KIND_DOCUMENT,
        _ => MEDIA_KIND_IMAGE,
    };
    if !preview_url.is_empty() {
        let alt = if alt.trim().is_empty() {
            alt_fallback.trim().to_owned()
        } else {
            alt.trim().to_owned()
        };
        return SharedHtml::from_node(html! {
            @let class_opt = non_empty(&extra_class);
            img
                src=(preview_url)
                alt=(alt)
                data-cms-part="media-preview-image"
                data-media-kind=(kind_norm)
                class=[class_opt];
        });
    }
    let label = request.map_or_else(
        || normalized_kind_label(translate, kind),
        |request| media_kind_label(translate, request, kind),
    );
    SharedHtml::from_node(html! {
        @let class_opt = non_empty(&extra_class);
        div
            data-cms-part="media-preview-fallback"
            data-media-kind=(kind_norm)
            class=[class_opt]
        {
            (label)
        }
    })
}

/// Render the media kind badge.
#[must_use]
pub fn media_type_badge(
    request: Option<&Request>,
    translate: Option<&TranslateKeyFunc<Request>>,
    kind: &str,
    class: &str,
) -> SharedHtml {
    let label = request.map_or_else(
        || normalized_kind_label(translate, kind),
        |request| media_kind_label(translate, request, kind),
    );
    let (kind_norm, tone) = match kind.trim().to_ascii_lowercase().as_str() {
        MEDIA_KIND_VIDEO => (MEDIA_KIND_VIDEO, "info"),
        MEDIA_KIND_DOCUMENT => (MEDIA_KIND_DOCUMENT, "warning"),
        _ => (MEDIA_KIND_IMAGE, "success"),
    };
    let extra_class = class.trim().to_owned();
    SharedHtml::from_node(html! {
        @let class_opt = non_empty(&extra_class);
        span
            data-cms-part="media-type-badge"
            data-variant="outline"
            data-tone=(tone)
            data-media-kind=(kind_norm)
            class=[class_opt]
        {
            (label)
        }
    })
}

/// Render one provider chip.
#[must_use]
pub fn provider_chip(provider: &str, class: &str) -> SharedHtml {
    let provider = provider.trim();
    if provider.is_empty() {
        return SharedHtml::empty();
    }
    let provider = provider.to_owned();
    let extra_class = class.trim().to_owned();
    SharedHtml::from_node(html! {
        @let class_opt = non_empty(&extra_class);
        span
            data-cms-part="media-provider-chip"
            data-variant="outline"
            data-tone="primary"
            class=[class_opt]
        {
            (provider)
        }
    })
}

/// Render the kind label through the source key.
#[must_use]
pub fn normalized_kind_label(translate: Option<&TranslateKeyFunc<Request>>, kind: &str) -> String {
    let key = match kind.trim().to_ascii_lowercase().as_str() {
        MEDIA_KIND_VIDEO => "media.kind.video",
        MEDIA_KIND_DOCUMENT => "media.kind.document",
        _ => "media.kind.image",
    };
    translate.map_or_else(
        || key.to_owned(),
        |translate| translate_without_request(translate, key),
    )
}

fn translate_without_request(translate: &TranslateKeyFunc<Request>, key: &str) -> String {
    // Translation requires the request-scoped port; callers that need localization
    // pass the request-aware functions above. This fallback keeps the key stable.
    let _ = translate;
    key.to_owned()
}

fn media_payload_role(role: impl AsRef<[u8]>) -> String {
    let role = normalize_media_attachment_role(role);
    if role.is_empty() {
        "gallery".to_owned()
    } else {
        role
    }
}
