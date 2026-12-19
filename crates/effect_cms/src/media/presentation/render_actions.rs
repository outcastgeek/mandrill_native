//! Source media fragment actions; strings here are JavaScript, never HTML.
use super::render::non_empty;
use super::{MediaFragmentButtonProps, media_mount_clear_only_action, media_scroll_lock_action};
use crate::attachments::MediaAttachmentManagerProps;
use effect_html::ui_sdk::UiButton;
use effect_html::{SharedHtml, html};

#[must_use]
/// Build a GET or POST action, temporarily bypassing validation when submitting a selected owner form.
pub fn media_form_request_action(method: &str, url: &str, form_id: &str) -> String {
    let url = url.trim();
    let form_id = form_id.trim();
    if url.is_empty() {
        return String::new();
    }
    let action = if method == "post" { "@post" } else { "@get" };
    if form_id.is_empty() {
        return format!("{action}('{url}')");
    }
    format!(
        "const form = document.querySelector('#{form_id}'); if (form) {{ const previousNoValidate = form.noValidate; form.noValidate = true; {action}('{url}', {{contentType: 'form', selector: '#{form_id}'}}); form.noValidate = previousNoValidate; }} else {{ {action}('{url}'); }}"
    )
}
#[must_use]
/// Build a GET action optionally carrying the selected form values.
pub fn media_form_get_action(url: &str, form_id: &str) -> String {
    media_form_request_action("get", url, form_id)
}
#[must_use]
/// Build a POST action optionally carrying owner form values.
pub fn media_mutation_action(url: &str, owner_form_id: &str) -> String {
    media_form_request_action("post", url, owner_form_id)
}
#[must_use]
/// Lock scrolling, clear the target mount, and fetch the fragment with a temporary attachment-state form when available.
pub fn open_media_fragment_action(url: &str, owner_form_id: &str) -> String {
    let url = url.trim();
    let id = owner_form_id.trim();
    if url.is_empty() {
        return String::new();
    }
    let root = crate::media::assets::media_action_url_root_id(url);
    let clear = media_mount_clear_only_action(&root);
    let request = if id.is_empty() {
        format!("@get('{url}')")
    } else {
        format!(
            "const form = document.querySelector('#{id}'); if (form) {{ const mediaStateForm = document.createElement('form'); const mediaStateFormId = 'media-state-' + Math.random().toString(36).slice(2); mediaStateForm.id = mediaStateFormId; mediaStateForm.noValidate = true; mediaStateForm.style.display = 'none'; const mediaStateNames = new Set(['attachment_ids[]', 'attachment_positions[]', 'attachment_roles[]', 'attachment_titles[]', 'attachment_captions[]', 'attachment_alts[]']); form.querySelectorAll('input, select, textarea').forEach((field) => {{ const name = field.getAttribute('name') || ''; if (!mediaStateNames.has(name)) return; const clone = document.createElement('input'); clone.type = 'hidden'; clone.name = name; clone.value = field.value; mediaStateForm.appendChild(clone); }}); document.body.appendChild(mediaStateForm); try {{ @get('{url}', {{contentType: 'form', selector: '#' + mediaStateFormId}}); }} finally {{ mediaStateForm.remove(); }} }} else {{ @get('{url}'); }}"
        )
    };
    let prefix = if clear.is_empty() {
        String::new()
    } else {
        format!("{clear}; ")
    };
    format!("{}; {prefix}{request}", media_scroll_lock_action())
}
#[must_use]
/// Append a nonblank trimmed role to a nonblank base URL, otherwise retain the trimmed base.
pub fn media_action_url(base: &str, role: &str) -> String {
    let base = base.trim();
    let role = role.trim();
    if base.is_empty() || role.is_empty() {
        base.into()
    } else {
        format!(
            "{base}{}role={role}",
            if base.contains('?') { "&" } else { "?" }
        )
    }
}
/// Build an encoded mutation query carrying the action, asset identity, and nonblank owner/surface targets.
pub fn media_mutation_url(
    p: &MediaAttachmentManagerProps,
    action: &str,
    asset_id: impl AsRef<[u8]>,
) -> String {
    let trim = crate::validation::trim_unicode_whitespace;
    let mut parts = vec![
        format!("mutation={}", media_query_escape(trim(action.as_bytes()))),
        format!("asset_id={}", media_query_escape(trim(asset_id.as_ref()))),
    ];
    for (key, value) in [
        ("scope", p.scope.as_bytes()),
        ("target", p.mounts.section_id.as_bytes()),
        ("owner_form_id", p.mounts.owner_form_id.as_bytes()),
        ("owner_content_id", p.owner_content_id.as_bytes()),
    ] {
        let value = trim(value);
        if !value.is_empty() {
            parts.push(format!("{key}={}", media_query_escape(value)));
        }
    }
    format!(
        "{}{}{}",
        p.mutation_url.trim(),
        if p.mutation_url.trim().contains('?') {
            "&"
        } else {
            "?"
        },
        parts.join("&")
    )
}
/// Encode byte-preserving query input using unreserved ASCII, plus for spaces, and uppercase percent escapes.
fn media_query_escape(value: &[u8]) -> String {
    let mut encoded = String::new();
    for &byte in value {
        match byte {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => {
                encoded.push(char::from(byte));
            }
            b' ' => encoded.push('+'),
            other => {
                encoded.push('%');
                for digit in [other >> 4, other & 0x0f] {
                    encoded.push(char::from(if digit < 10 {
                        b'0' + digit
                    } else {
                        b'A' + (digit - 10)
                    }));
                }
            }
        }
    }
    encoded
}

#[must_use]
/// Render a fragment-opening button, preserving a supplied click action before the canonical open action.
pub fn media_fragment_button(p: &MediaFragmentButtonProps) -> SharedHtml {
    let mut attributes: std::collections::BTreeMap<String, String> =
        p.button_attributes.iter().cloned().collect();
    let action = open_media_fragment_action(p.url.trim(), p.owner_form_id.trim());
    let extra = attributes.get("data-on:click").map_or("", |v| v.trim());
    let action = if extra.is_empty() {
        action
    } else {
        format!("{extra}; {action}")
    };
    attributes.insert("data-on:click".into(), action);
    let form = attributes.remove("form");
    let name = attributes.remove("name");
    let value = attributes.remove("value");
    let variant = match p.variant.trim() {
        "primary" => "primary",
        "outline" => "outline",
        "ghost" => "ghost",
        "destructive" => "destructive",
        "secondary" => "secondary",
        "success" => "success",
        "warning" => "warning",
        "info" => "info",
        "link" => "link",
        _ => "default",
    };
    let size = match p.size.trim() {
        "xs" => "xs",
        "md" => "md",
        "lg" => "lg",
        "xl" => "xl",
        _ => "sm",
    };
    let button_class = p.button_class.trim().to_owned();
    let label = p.label.trim().to_owned();
    SharedHtml::from_node(html! {
        @let class_opt = non_empty(&button_class);
        UiButton
            button-type="button"
            name=[name]
            value=[value]
            form=[form]
            data-cms-part="media-fragment-button"
            data-variant=(variant)
            data-size=(size)
            class=[class_opt]
            ..attributes
        {
            (label)
        }
    })
}
