//! Native Datastar replies carrying `effect_html` fragments.

use crate::commands::InputBytes;
use crate::rendering::datastar::{component_patch_event, event_reply};
use effect_html::{HtmlError, SharedHtml};
use effect_server::{Reply, Request};
use http::header;

#[derive(Clone)]
/// Rendered fragment paired with a byte-preserving element identity and patch mode.
pub struct MediaPatch {
    /// Element identity targeted by this fragment patch.
    pub root_id: InputBytes,
    /// Datastar patch mode, with blank mode selecting outer replacement.
    pub mode: String,
    /// `effect_html` fragment content serialized into the patch event.
    pub component: SharedHtml,
}

/// Detect a nonempty Datastar request header or an Accept header containing the event-stream media type.
pub fn media_datastar_request(request: &Request) -> bool {
    request
        .headers()
        .get("Datastar-Request")
        .is_some_and(|value| !value.as_bytes().is_empty())
        || request.headers().get(header::ACCEPT).is_some_and(|value| {
            value
                .as_bytes()
                .windows(17)
                .any(|part| part == b"text/event-stream")
        })
}

/// Fallibly publish one fragment event using the trimmed root or supplied fallback identity.
///
/// # Errors
/// Returns [`HtmlError`] if SSE framing or HTML security invariants fail.
pub fn try_write_media_patch<E: Send + 'static, R: Send + Sync + 'static>(
    root_id: impl AsRef<[u8]>,
    mode: &str,
    component: impl std::borrow::Borrow<SharedHtml>,
    default_root_id: &str,
) -> Result<Reply<E, R>, HtmlError> {
    let component: &SharedHtml = std::borrow::Borrow::borrow(&component);
    let root = crate::validation::trim_unicode_whitespace(root_id.as_ref());
    let root = if root.is_empty() {
        default_root_id.trim().as_bytes()
    } else {
        root
    };
    Ok(event_reply(element_event(root, mode, component)?))
}

/// Publish one fragment event using the trimmed root or supplied fallback identity,
/// failing closed to HTTP 500 if HTML/SSE validation rejects the payload.
pub fn write_media_patch<E: Send + 'static, R: Send + Sync + 'static>(
    root_id: impl AsRef<[u8]>,
    mode: &str,
    component: impl std::borrow::Borrow<SharedHtml>,
    default_root_id: &str,
) -> Reply<E, R> {
    try_write_media_patch(root_id, mode, component, default_root_id).unwrap_or_else(|_| {
        crate::html_render::internal_render_error_reply("Media fragment render failed")
    })
}

/// Fallibly publish fragment events in order, skipping patches with blank root identities.
///
/// # Errors
/// Returns [`HtmlError`] if SSE framing or HTML security invariants fail.
pub fn try_write_media_patches<E: Send + 'static, R: Send + Sync + 'static>(
    patches: &[MediaPatch],
) -> Result<Reply<E, R>, HtmlError> {
    let mut events = String::new();
    for patch in patches {
        if !patch.root_id.trim().is_empty() {
            events.push_str(&element_event(
                patch.root_id.trim().as_bytes(),
                patch.mode.trim(),
                &patch.component,
            )?);
        }
    }
    Ok(event_reply(events))
}

#[must_use]
/// Publish fragment events in order, skipping patches with blank root identities,
/// failing closed to HTTP 500 if HTML/SSE validation rejects a payload.
pub fn write_media_patches<E: Send + 'static, R: Send + Sync + 'static>(
    patches: &[MediaPatch],
) -> Reply<E, R> {
    try_write_media_patches(patches).unwrap_or_else(|_| {
        crate::html_render::internal_render_error_reply("Media fragment render failed")
    })
}

/// Build an ID-targeted component patch, defaulting a blank mode to outer replacement.
fn element_event(root: &[u8], mode: &str, component: &SharedHtml) -> Result<String, HtmlError> {
    component_patch_event(
        &format!("#{}", crate::byte_text::encoding_text(root)),
        if mode.trim().is_empty() {
            "outer"
        } else {
            mode
        },
        component,
    )
}
