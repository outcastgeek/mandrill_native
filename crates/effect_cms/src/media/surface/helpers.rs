//! Media surface query and state values shared by media workflows.
//!
//! These are plain caller-supplied values. They carry no store, request adapter or
//! HTML. Media picker/panel rendering and request parsing belong to later media
//! owners and use these values without redefining them.

use std::fmt::Write as _;

use crate::commands::InputBytes;
use crate::validation::trim_unicode_whitespace;
use std::sync::Arc;

use effect_server::{ByteFormData, Request};

use crate::attachments::{
    MediaAttachmentFormItem, MediaAttachmentManagerProps, MediaSurfaceMounts,
};
use crate::queries::request_query_value;

/// Normalize byte-preserving surface scope or role values.
type SurfaceNormalizer = Arc<dyn Fn(&[u8]) -> InputBytes + Send + Sync>;

use super::{MediaQuery, MediaSurfaceOptions, MediaSurfaceRequest, MountsResolver};

/// Parse a media surface request from merged form values and the query.
///
/// The decoded form value wins when it is non-blank; otherwise the request query is
/// read. Scope and role pass through their optional normalizers.
#[must_use]
pub fn parse_media_surface_request(
    request: &Request,
    form: Option<&ByteFormData>,
    options: &MediaSurfaceOptions,
) -> MediaSurfaceRequest {
    let value = |key: &str| -> InputBytes {
        if let Some(form) = form
            && let Some(values) = form.values.get(key.as_bytes())
            && let Some(value) = values.first()
            && !trim_unicode_whitespace(value).is_empty()
        {
            return InputBytes::from(trim_unicode_whitespace(value));
        }
        query_bytes(request, key)
    };
    let normalize = |raw: InputBytes, normalizer: Option<&SurfaceNormalizer>| {
        normalizer
            .map_or_else(
                || raw.trim(),
                |normalizer| normalizer(raw.trim().as_bytes()),
            )
            .trim()
    };
    MediaSurfaceRequest {
        scope: normalize(value("scope"), options.normalize_scope.as_ref()),
        target_id: value("target"),
        owner_form_id: value("owner_form_id"),
        owner_content_id: value("owner_content_id"),
        role: normalize(value("role"), options.normalize_role.as_ref()),
        root_id: value("root_id"),
        create_root_id: value("create_root_id"),
        picker_root_id: value("picker_root_id"),
    }
}

/// Whether the request selects the inline surface.
#[must_use]
pub fn media_surface_is_inline(request: &Request, inline_surface: &str) -> bool {
    request_query_value(request, "surface")
        .as_bytes()
        .eq_ignore_ascii_case(inline_surface.trim().as_bytes())
}

/// Parse and validate a media query from the request and an optional merged form.
///
/// # Errors
/// Returns [`crate::media::MediaError::InvalidPageSize`] when `limit <= 0`,
/// [`crate::media::MediaError::InvalidPage`] when the supplied `page` parameter is unparseable or `<= 0`, or
/// [`crate::media::MediaError::Overflow`] when `(page - 1) * limit` overflows `i64`.
pub fn media_query_from_request(
    request: &Request,
    form: Option<&ByteFormData>,
    limit: i64,
) -> Result<MediaQuery, crate::media::MediaError> {
    if limit <= 0 {
        return Err(crate::media::MediaError::InvalidPageSize(limit));
    }
    let value = |key: &str| -> InputBytes {
        if let Some(form) = form
            && let Some(values) = form.values.get(key.as_bytes())
            && let Some(value) = values.first()
            && !trim_unicode_whitespace(value).is_empty()
        {
            return InputBytes::from(trim_unicode_whitespace(value));
        }
        query_bytes(request, key)
    };
    let raw_page = value("page");
    let page = if raw_page.is_empty() {
        1_i64
    } else {
        let text = raw_page.to_str().map_err(|_| {
            crate::media::MediaError::InvalidPage(crate::byte_text::encoding_text(
                raw_page.as_bytes(),
            ))
        })?;
        let parsed = text
            .parse::<i64>()
            .map_err(|_| crate::media::MediaError::InvalidPage(text.to_owned()))?;
        if parsed <= 0 {
            return Err(crate::media::MediaError::InvalidPage(text.to_owned()));
        }
        parsed
    };
    let offset = (page - 1)
        .checked_mul(limit)
        .ok_or(crate::media::MediaError::Overflow("media query offset"))?;
    Ok(MediaQuery {
        search: value("search"),
        kind: value("kind"),
        status: value("status"),
        sort: value("sort"),
        limit,
        offset,
    })
}

/// Resolve the surface mounts, applying request overrides in source order.
#[must_use]
pub fn resolve_media_surface_mounts(
    request: Option<&Request>,
    form: Option<&ByteFormData>,
    defaults: MediaSurfaceMounts,
) -> MediaSurfaceMounts {
    let Some(request) = request else {
        return defaults;
    };
    let value = |key: &str| -> InputBytes {
        if let Some(form) = form
            && let Some(values) = form.values.get(key.as_bytes())
            && let Some(value) = values.first()
            && !trim_unicode_whitespace(value).is_empty()
        {
            return InputBytes::from(trim_unicode_whitespace(value));
        }
        query_bytes(request, key)
    };
    let mut mounts = defaults;
    let mut root_id = value("root_id");
    let mut create_root_id = value("create_root_id");
    let picker_root_id = value("picker_root_id");
    if !picker_root_id.is_empty() {
        create_root_id = first_non_blank(&[create_root_id, root_id.clone()]);
        root_id = picker_root_id.clone();
    }
    let mut shortcode_root_id = value("shortcode_root_id");
    if shortcode_root_id.is_empty() && picker_root_id.is_empty() && create_root_id.is_empty() {
        shortcode_root_id = query_bytes(request, "root_id");
    }
    let shortcode_dialog_id = value("dialog_id");
    let owner_form_id = value("owner_form_id");
    let section_id = first_non_blank(&[value("target"), value("section_id")]);
    if !owner_form_id.is_empty() {
        mounts.owner_form_id = owner_form_id;
    }
    if !section_id.is_empty() {
        mounts.section_id = section_id;
    }
    if !root_id.is_empty() {
        mounts.picker_root_id = root_id;
    }
    if !create_root_id.is_empty() {
        mounts.create_root_id = create_root_id;
    }
    if !shortcode_root_id.is_empty() {
        mounts.shortcode_root_id = shortcode_root_id;
    }
    if !shortcode_dialog_id.is_empty() {
        mounts.shortcode_dialog_id = shortcode_dialog_id;
    }
    mounts
}

/// Build one media fragment path with the declared query parameters.
#[must_use]
pub fn media_fragment_path(base_path: &str, params: &[(String, InputBytes)]) -> String {
    let base_path = base_path.trim();
    let mut params = params.iter().collect::<Vec<_>>();
    params.sort_by(|left, right| left.0.cmp(&right.0));
    let query = params
        .into_iter()
        .map(|(key, value)| {
            format!(
                "{}={}",
                encode(key.as_bytes()),
                encode(value.trim().as_bytes())
            )
        })
        .collect::<Vec<_>>()
        .join("&");
    if base_path.is_empty() {
        return format!("?{query}");
    }
    let separator = if base_path.contains('?') { '&' } else { '?' };
    format!("{base_path}{separator}{query}")
}

/// The attachment destination shared by media create and picker links.
#[derive(Clone, Copy)]
pub struct MediaFragmentTarget<'a> {
    /// Media attachment scope carried to fragment destinations.
    pub scope: &'a [u8],
    /// Target section element identity carried to fragment destinations.
    pub section_id: &'a [u8],
    /// Owning form element identity carried to fragment destinations.
    pub owner_form_id: &'a [u8],
    /// Owning content identity carried to fragment destinations.
    pub owner_content_id: &'a [u8],
    /// Optional attachment role included only when nonblank.
    pub role: &'a [u8],
}

/// Resolved routes and mounts for an attachment manager.
pub struct MediaAttachmentManagerOptions<'a> {
    /// Optional resolver of default media mounts for a scope.
    pub mounts_for_scope: Option<&'a MountsResolver>,
    /// Base path used to build the manager's picker destination.
    pub picker_base_path: &'a str,
    /// Base path used to build the manager's inline creation destination.
    pub create_base_path: &'a str,
    /// Attachment mutation submission destination, trimmed when projected.
    pub mutation_url: &'a str,
    /// Surface selector included in the manager's creation destination.
    pub inline_surface: &'a str,
}

/// Build the picker fragment target for a surface.
#[must_use]
pub fn media_create_fragment_path(
    base_path: &str,
    surface: impl AsRef<[u8]>,
    root_id: impl AsRef<[u8]>,
    picker_root_id: impl AsRef<[u8]>,
    target: MediaFragmentTarget<'_>,
) -> String {
    let mut params = vec![
        ("surface".to_owned(), InputBytes::from(surface.as_ref())),
        ("root_id".to_owned(), InputBytes::from(root_id.as_ref())),
        (
            "picker_root_id".to_owned(),
            InputBytes::from(picker_root_id.as_ref()),
        ),
        ("scope".to_owned(), InputBytes::from(target.scope)),
        ("target".to_owned(), InputBytes::from(target.section_id)),
        (
            "owner_form_id".to_owned(),
            InputBytes::from(target.owner_form_id),
        ),
        (
            "owner_content_id".to_owned(),
            InputBytes::from(target.owner_content_id),
        ),
    ];
    if !trim_unicode_whitespace(target.role).is_empty() {
        params.push(("role".to_owned(), InputBytes::from(target.role)));
    }
    media_fragment_path(base_path, &params)
}

/// Build the picker fragment target for a surface.
#[must_use]
pub fn media_picker_fragment_path(
    base_path: &str,
    root_id: impl AsRef<[u8]>,
    create_root_id: impl AsRef<[u8]>,
    target: MediaFragmentTarget<'_>,
) -> String {
    let mut params = vec![
        ("root_id".to_owned(), InputBytes::from(root_id.as_ref())),
        (
            "create_root_id".to_owned(),
            InputBytes::from(create_root_id.as_ref()),
        ),
        ("scope".to_owned(), InputBytes::from(target.scope)),
        ("target".to_owned(), InputBytes::from(target.section_id)),
        (
            "owner_form_id".to_owned(),
            InputBytes::from(target.owner_form_id),
        ),
        (
            "owner_content_id".to_owned(),
            InputBytes::from(target.owner_content_id),
        ),
    ];
    if !trim_unicode_whitespace(target.role).is_empty() {
        params.push(("role".to_owned(), InputBytes::from(target.role)));
    }
    media_fragment_path(base_path, &params)
}

/// Build the attachment manager props from the request and resolved mounts.
#[must_use]
pub fn build_media_attachment_manager_from_request(
    request: &Request,
    form: Option<&effect_server::ByteFormData>,
    scope: &InputBytes,
    owner_content_id: &InputBytes,
    attachments: Vec<MediaAttachmentFormItem>,
    options: &MediaAttachmentManagerOptions<'_>,
) -> MediaAttachmentManagerProps {
    let &MediaAttachmentManagerOptions {
        mounts_for_scope,
        picker_base_path,
        create_base_path,
        mutation_url,
        inline_surface,
    } = options;
    let defaults = mounts_for_scope.map_or_default(|resolve| resolve(scope.as_bytes()));
    let mounts = resolve_media_surface_mounts(Some(request), form, defaults);
    let target = MediaFragmentTarget {
        scope: scope.as_bytes(),
        section_id: mounts.section_id.as_bytes(),
        owner_form_id: mounts.owner_form_id.as_bytes(),
        owner_content_id: owner_content_id.as_bytes(),
        role: b"",
    };
    MediaAttachmentManagerProps {
        scope: scope.trim(),
        owner_content_id: owner_content_id.trim(),
        picker_url: media_picker_fragment_path(
            picker_base_path,
            &mounts.picker_root_id,
            &mounts.create_root_id,
            target,
        ),
        create_url: media_create_fragment_path(
            create_base_path,
            inline_surface,
            &mounts.create_root_id,
            &mounts.picker_root_id,
            target,
        ),
        mounts,
        mutation_url: mutation_url.trim().to_owned(),
        attachments,
    }
}

/// Encode form query bytes using unreserved ASCII, plus for spaces, and uppercase percent escapes.
fn encode(value: &[u8]) -> String {
    let mut encoded = String::new();
    for &byte in value {
        match byte {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => {
                encoded.push(char::from(byte));
            }
            b' ' => encoded.push('+'),
            other => {
                // Formatting a built-in integer into String cannot return fmt::Error.
                let _ = write!(encoded, "%{other:02X}");
            }
        }
    }
    encoded
}

/// Choose the first nonempty Unicode-trimmed byte value.
fn first_non_blank(values: &[InputBytes]) -> InputBytes {
    values
        .iter()
        .map(InputBytes::trim)
        .find(|v| !v.is_empty())
        .unwrap_or_else(InputBytes::default)
}
/// Read the canonical byte-preserving request query value for the selected key.
fn query_bytes(request: &Request, key: &str) -> InputBytes {
    request_query_value(request, key)
}
