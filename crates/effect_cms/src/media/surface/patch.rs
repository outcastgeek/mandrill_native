//! Native Datastar replies carrying Maud-authored fragments.
use crate::commands::InputBytes;
use crate::rendering::datastar::{component_patch_event, event_reply};
use effect_server::{Reply, Request};
use http::header;
use maud::Markup;

#[derive(Clone)]
/// Rendered fragment paired with a byte-preserving element identity and patch mode.
pub struct MediaPatch {
    /// Element identity targeted by this fragment patch.
    pub root_id: InputBytes,
    /// Datastar patch mode, with blank mode selecting outer replacement.
    pub mode: String,
    /// Maud-authored fragment content serialized into the patch event.
    pub component: Markup,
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

/// Publish one fragment event using the trimmed root or supplied fallback identity.
pub fn write_media_patch<E: Send + 'static, R: Send + Sync + 'static>(
    root_id: impl AsRef<[u8]>,
    mode: &str,
    component: impl std::borrow::Borrow<Markup>,
    default_root_id: &str,
) -> Reply<E, R> {
    let component: &Markup = std::borrow::Borrow::borrow(&component);
    let root = crate::validation::trim_unicode_whitespace(root_id.as_ref());
    let root = if root.is_empty() {
        default_root_id.trim().as_bytes()
    } else {
        root
    };
    event_reply(element_event(root, mode, component))
}
#[must_use]
/// Publish fragment events in order, skipping patches with blank root identities.
pub fn write_media_patches<E: Send + 'static, R: Send + Sync + 'static>(
    patches: &[MediaPatch],
) -> Reply<E, R> {
    let mut events = String::new();
    for patch in patches {
        if !patch.root_id.trim().is_empty() {
            events.push_str(&element_event(
                patch.root_id.trim().as_bytes(),
                patch.mode.trim(),
                &patch.component,
            ));
        }
    }
    event_reply(events)
}
/// Build an ID-targeted component patch, defaulting a blank mode to outer replacement.
fn element_event(root: &[u8], mode: &str, component: &Markup) -> String {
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
