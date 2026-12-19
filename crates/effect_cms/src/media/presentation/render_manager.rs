//! Attachment manager sections, modal mounts, metadata rows, and drag actions
//! rendered with `effect_html` and unstyled `@ui-sdk/web` components.

use super::render::{MediaRenderContext, first, hidden, text};
use super::{
    MediaFragmentButtonProps, js_string, media_action_url, media_fragment_button, media_mount_root,
    media_mutation_action, media_mutation_url, media_preview_frame, media_type_badge,
};
use crate::attachments::{
    MediaAttachmentFormItem, MediaAttachmentManagerProps, MediaSurfaceMounts,
    normalize_media_attachment_role,
};
use effect_html::ui_sdk::{
    UiAlertDialog, UiButton, UiField, UiInput, UiSelect, UiSelectItem, UiSeparator, UiToolbar,
};
use effect_html::{SharedHtml, html};

#[must_use]
/// Render the declared picker, creation, and shortcode modal mount roots.
pub fn media_modal_roots(m: &MediaSurfaceMounts) -> SharedHtml {
    let picker = media_mount_root(&text(&m.picker_root_id));
    let create = media_mount_root(&text(&m.create_root_id));
    let shortcode = media_mount_root(&text(&m.shortcode_root_id));
    SharedHtml::from_node(html! {
        (picker)
        (create)
        (shortcode)
    })
}

#[must_use]
/// Render hero and additional attachment sections using the manager's declared surface and mounts.
pub fn media_attachment_manager(
    c: MediaRenderContext<'_>,
    p: &MediaAttachmentManagerProps,
) -> SharedHtml {
    let section_id = text(&p.mounts.section_id);
    let hero = attachment_section(c, p, true);
    let additional = attachment_section(c, p, false);
    SharedHtml::from_node(html! {
        div
            id=(section_id)
            data-cms-part="media-attachment-manager"
            data-signals="{ mediaHeroOpen: false, mediaAdditionalOpen: false, mediaDraggedId: '', mediaDropTargetId: '', mediaDropPlacement: '' }"
        {
            (hero)
            (additional)
        }
    })
}

const fn section_meta(hero: bool) -> (&'static str, &'static str) {
    if hero {
        ("hero", "mediaHeroOpen")
    } else {
        ("additional", "mediaAdditionalOpen")
    }
}

fn attachment_section(
    c: MediaRenderContext<'_>,
    p: &MediaAttachmentManagerProps,
    hero: bool,
) -> SharedHtml {
    let (key, signal) = section_meta(hero);
    let filtered = p
        .attachments
        .iter()
        .filter(|i| (normalize_media_attachment_role(&i.role) == "hero") == hero);
    let items: Vec<_> = if hero {
        filtered.take(1).collect()
    } else {
        filtered.collect()
    };
    let title = c.t(&format!("media.attachments.{key}.title"));
    let openchange_expr = format!("${signal} = Boolean(evt.detail?.value)");
    let trigger = attachment_section_trigger(c, hero, items.len(), &title);
    let rows: Vec<SharedHtml> = items
        .iter()
        .enumerate()
        .map(|(idx, item)| attachment_row(c, p, hero, item, idx))
        .collect();
    let panel = attachment_section_panel(c, p, hero, &title, rows);

    SharedHtml::from_node(html! {
        section
            data-cms-part="media-attachment-section"
            data-section=(key)
        {
            ui-collapsible
                data-cms-part="media-attachment-collapsible"
                data-on:openchange=(openchange_expr)
            {
                (trigger)
                (panel)
            }
        }
    })
}

fn attachment_section_trigger(
    c: MediaRenderContext<'_>,
    hero: bool,
    item_count: usize,
    title: &str,
) -> SharedHtml {
    let (key, signal) = section_meta(hero);
    let is_empty = item_count == 0;
    let title = title.to_owned();
    let subtitle = c.t(&format!("media.attachments.{key}.subtitle"));
    let summary = if is_empty {
        c.t("media.attachments.count_empty")
    } else if hero || item_count == 1 {
        c.t("media.attachments.count_one")
    } else {
        c.t_args("media.attachments.count_many", &[item_count.to_string()])
    };
    let count_tone = if is_empty { "neutral" } else { "accent" };
    let expand_label = c.t("media.attachments.expand_section");
    let collapse_label = c.t("media.attachments.collapse_section");
    let toggle_text_expr = format!(
        "${signal} ? '{}' : '{}'",
        js_string(&collapse_label),
        js_string(&expand_label)
    );
    let state_expr = format!("${signal} ? 'open' : 'closed'");
    let expanded_expr = format!("${signal} ? 'true' : 'false'");
    let body_id = format!("{key}-body");

    SharedHtml::from_node(html! {
        ui-collapsible-trigger {
            button
                type="button"
                class="media-ui-section-trigger"
                data-cms-part="media-section-trigger"
                aria-controls=(body_id)
                aria-expanded="false"
                data-attr:aria-expanded=(expanded_expr)
                data-attr:data-state=(state_expr)
                data-attr:data-expanded=(expanded_expr)
            {
                span data-cms-part="media-section-heading" {
                    span data-cms-part="media-section-title-row" {
                        span data-cms-part="media-section-title" { (title) }
                        span
                            data-cms-part="media-count-badge"
                            data-variant="outline"
                            data-tone=(count_tone)
                        {
                            (summary)
                        }
                    }
                    span data-cms-part="media-section-subtitle" { (subtitle) }
                }
                span
                    data-cms-part="media-section-toggle-label"
                    data-text=(toggle_text_expr)
                {
                    (expand_label)
                }
            }
        }
    })
}

fn attachment_section_panel(
    c: MediaRenderContext<'_>,
    p: &MediaAttachmentManagerProps,
    hero: bool,
    title: &str,
    rows: Vec<SharedHtml>,
) -> SharedHtml {
    let (key, signal) = section_meta(hero);
    let state_expr = format!("${signal} ? 'open' : 'closed'");
    let body_id = format!("{key}-body");
    let title = title.to_owned();
    let empty_title = c.t(&format!("media.attachments.{key}.empty_title"));
    let empty_description = c.t(&format!("media.attachments.{key}.empty_description"));
    let current_label = c.t("media.attachments.hero.current_label");
    let footer_hint = c.t(if hero {
        "media.attachments.hero.replace_hint"
    } else {
        "media.attachments.additional.footer_hint"
    });
    let buttons = section_buttons(c, p, hero, rows.is_empty());

    SharedHtml::from_node(html! {
        ui-collapsible-panel
            id=(body_id)
            hidden
            data-cms-part="media-section-body"
            data-attr:data-state=(state_expr)
        {
            div data-cms-part="media-section-content" {
                @if rows.is_empty() {
                    div class="media-ui-empty-inline" data-cms-part="media-empty-inline" {
                        div data-cms-part="media-empty-copy" {
                            p data-cms-part="media-empty-title" { (empty_title) }
                            p data-cms-part="media-empty-description" { (empty_description) }
                        }
                        UiToolbar
                            label=(title.as_str())
                            data-cms-part="media-section-actions"
                        {
                            (buttons)
                        }
                    }
                } @else {
                    @if hero {
                        div data-cms-part="media-hero-attachment" {
                            p data-cms-part="media-section-eyebrow" { (current_label) }
                            @for row in &rows {
                                (row)
                            }
                        }
                    } @else {
                        div
                            class="media-ui-attachment-list"
                            data-cms-part="media-attachment-list"
                            data-media-attachment-list="true"
                        {
                            @for row in &rows {
                                (row)
                            }
                        }
                    }
                    UiSeparator;
                    div class="media-ui-section-footer" data-cms-part="media-section-footer" {
                        p data-cms-part="media-section-hint" { (footer_hint) }
                        UiToolbar
                            label=(title.as_str())
                            data-cms-part="media-section-actions"
                        {
                            (buttons)
                        }
                    }
                }
            }
        }
    })
}

/// Render role-specific picker and creation actions appropriate to an empty or populated attachment section.
fn section_buttons(
    c: MediaRenderContext<'_>,
    p: &MediaAttachmentManagerProps,
    hero: bool,
    empty: bool,
) -> SharedHtml {
    let role = if hero { "hero" } else { "gallery" };
    let picker = media_action_url(&p.picker_url, role);
    let create = media_action_url(&p.create_url, role);
    let owner = text(&p.mounts.owner_form_id);
    let attach_btn = open_button(
        &c.t(if hero && !empty {
            "media.attachments.change"
        } else {
            "media.attachments.attach_existing"
        }),
        &picker,
        &owner,
        "outline",
    );
    let create_btn = (!hero || empty)
        .then(|| open_button(&c.t("media.attachments.new_media"), &create, &owner, "primary"));
    SharedHtml::from_node(html! {
        (attach_btn)
        @if let Some(btn) = &create_btn {
            (btn)
        }
    })
}

/// Render a compact canonical fragment button with semantic variant metadata.
fn open_button(label: &str, url: &str, owner: &str, variant: &'static str) -> SharedHtml {
    media_fragment_button(&MediaFragmentButtonProps {
        label: label.into(),
        url: url.into(),
        owner_form_id: owner.into(),
        variant: variant.into(),
        size: "sm".into(),
        button_class: String::new(),
        ..Default::default()
    })
}

#[must_use]
/// Prefer thumbnail-only previews for documents and resolved thumbnail/asset URLs for other media.
pub fn media_attachment_preview_url(item: &MediaAttachmentFormItem) -> String {
    let thumb = text(&item.resolved_thumbnail);
    let thumb_url = text(&item.thumbnail_url);
    let resolved = text(&item.resolved_url);
    let url = text(&item.url);
    if item.kind.trim().eq_ignore_ascii_case("document") {
        first(&[&thumb, &thumb_url]).into()
    } else {
        first(&[&thumb, &resolved, &thumb_url, &url]).into()
    }
}

/// Resolve the canonical localized role label, using gallery for other role values.
fn role_label(c: MediaRenderContext<'_>, role: &str) -> String {
    c.t(match role {
        "inline" => "media.role.inline",
        "download" => "media.role.download",
        "hero" => "media.attachments.hero.title",
        _ => "media.role.gallery",
    })
}

/// Build a lowercase ASCII input ID from section, position, asset identity, and metadata suffix.
fn input_id(key: &str, item_id: &str, index: usize, suffix: &str) -> String {
    let value = crate::byte_text::lowercase(
        format!("media-{key}-{index}-{}-{suffix}", item_id.trim()).as_bytes(),
    );
    let mut id = String::new();
    let mut dash = false;
    for ch in value.chars() {
        if ch.is_ascii_alphanumeric() {
            id.push(ch);
            dash = false;
        } else if !dash {
            id.push('-');
            dash = true;
        }
    }
    id.trim_matches('-').into()
}

struct AttachmentRowMeta {
    key: &'static str,
    id: String,
    title: String,
    display: String,
    alt: String,
    alt_override: String,
    role: String,
    panel_id: String,
}

fn attachment_row_meta(
    hero: bool,
    item: &MediaAttachmentFormItem,
    index: usize,
) -> AttachmentRowMeta {
    let key = if hero { "hero" } else { "additional" };
    let id = text(&item.asset_id);
    let title = text(&item.title);
    let display = first(&[&title, &id]).to_owned();
    let alt = text(&item.alt);
    let alt_override = text(&item.alt_override);
    let role: String = if hero {
        "hero".into()
    } else {
        let r = normalize_media_attachment_role(&item.role);
        if r.is_empty() || r == "hero" {
            "gallery".into()
        } else {
            r
        }
    };
    let panel_id = format!("media-{key}-detail-{index}-{}", id.trim());
    AttachmentRowMeta {
        key,
        id,
        title,
        display,
        alt,
        alt_override,
        role,
        panel_id,
    }
}

/// Render attachment preview, role/metadata fields, details collapsible, destructive remove dialog,
/// promote control, and optional drag behavior.
fn attachment_row(
    c: MediaRenderContext<'_>,
    p: &MediaAttachmentManagerProps,
    hero: bool,
    item: &MediaAttachmentFormItem,
    index: usize,
) -> SharedHtml {
    let meta = attachment_row_meta(hero, item, index);
    let draggable = !hero && !meta.id.trim().is_empty();
    let trimmed_id = meta.id.trim().to_owned();
    let escaped = js_string(&trimmed_id);
    let drag_start = draggable.then(|| media_attachment_drag_start_action(&meta.id));
    let drag_over = draggable.then(|| media_attachment_drag_over_action(&meta.id));
    let drag_drop = draggable.then(|| media_attachment_drop_action(&meta.id));
    let aria_grabbed =
        draggable.then(|| format!("$mediaDraggedId === '{escaped}' ? 'true' : 'false'"));
    let dragging_attr =
        draggable.then(|| format!("$mediaDraggedId === '{escaped}' ? 'true' : 'false'"));
    let drop_target =
        draggable.then(|| format!("$mediaDropTargetId === '{escaped}' ? 'true' : 'false'"));
    let drop_placement =
        draggable.then(|| format!("$mediaDropTargetId === '{escaped}' ? $mediaDropPlacement : ''"));
    let id_hidden = hidden("attachment_ids[]", &meta.id);
    let pos_hidden = hidden("attachment_positions[]", &index.to_string());
    let summary = attachment_row_summary(c, p, hero, item, &meta);
    let detail_panel = attachment_row_detail_panel(c, p, hero, item, index, &meta);

    SharedHtml::from_node(html! {
        @let drag_item_attr = draggable.then_some(trimmed_id.as_str());
        @let draggable_attr = draggable.then_some("true");
        @let drag_end_attr = draggable
            .then_some("$mediaDraggedId = ''; $mediaDropTargetId = ''; $mediaDropPlacement = ''");
        div
            class="media-ui-attach-item"
            data-cms-part="attachment-item"
            data-signals="{ detailsOpen: false }"
            data-media-attachment-item=[drag_item_attr]
            draggable=[draggable_attr]
            data-on:dragstart=[drag_start]
            data-on:dragover=[drag_over]
            data-on:drop=[drag_drop]
            data-on:dragend=[drag_end_attr]
            data-attr:aria-grabbed=[aria_grabbed]
            data-attr:data-dragging=[dragging_attr]
            data-attr:data-drop-target=[drop_target]
            data-attr:data-drop-placement=[drop_placement]
        {
            (id_hidden)
            (pos_hidden)
            ui-collapsible
                data-cms-part="attachment-details-collapsible"
                data-on:openchange="$detailsOpen = Boolean(evt.detail?.value)"
            {
                (summary)
                (detail_panel)
            }
        }
    })
}

fn attachment_row_summary(
    c: MediaRenderContext<'_>,
    p: &MediaAttachmentManagerProps,
    hero: bool,
    item: &MediaAttachmentFormItem,
    meta: &AttachmentRowMeta,
) -> SharedHtml {
    let display = meta.display.clone();
    let shortcode = text(&item.shortcode).trim().to_owned();
    let provider = text(&item.provider);
    let supporting = [provider.trim(), item.status.trim(), meta.id.trim()]
        .into_iter()
        .filter(|v| !v.is_empty())
        .collect::<Vec<_>>()
        .join(" • ");
    let drag_hint = c.t("media.attachments.drag_hint");
    let preview = media_preview_frame(
        c.request,
        c.translate,
        &media_attachment_preview_url(item),
        first(&[&meta.alt_override, &meta.alt, &meta.title]),
        &item.kind,
        "",
        &c.t("media.preview.alt_fallback"),
    );
    let kind_badge = media_type_badge(c.request, c.translate, &item.kind, "");
    let show_role_badge = !hero && meta.role != "gallery";
    let role_badge_text = role_label(c, &meta.role);
    let actions = attachment_row_actions(c, p, item, meta);

    SharedHtml::from_node(html! {
        div class="media-ui-attach-row" data-cms-part="attachment-row" {
            @if !hero {
                span
                    class="media-ui-drag-handle"
                    data-cms-part="attachment-drag-handle"
                    aria-hidden="true"
                    title=(drag_hint)
                {}
            }
            div class="media-ui-attach-thumb" data-cms-part="attachment-thumb" {
                (preview)
            }
            div class="media-ui-attach-meta" data-cms-part="attachment-meta" {
                div data-cms-part="attachment-meta-header" {
                    p data-cms-part="attachment-title" { (display) }
                    (kind_badge)
                    @if show_role_badge {
                        span data-cms-part="attachment-role-badge" data-variant="outline" {
                            (role_badge_text)
                        }
                    }
                }
                p data-cms-part="attachment-supporting" { (supporting) }
            }
            @if !hero && !shortcode.is_empty() {
                code data-cms-part="attachment-shortcode" title=(shortcode) {
                    (shortcode)
                }
            }
            (actions)
        }
    })
}

fn attachment_row_actions(
    c: MediaRenderContext<'_>,
    p: &MediaAttachmentManagerProps,
    item: &MediaAttachmentFormItem,
    meta: &AttachmentRowMeta,
) -> SharedHtml {
    let panel_id = meta.panel_id.clone();
    let display = meta.display.clone();
    let edit_details_label = c.t("media.attachments.edit_details");
    let hide_details_label = c.t("media.attachments.hide_details");
    let edit_aria = format!("{edit_details_label}: {display}");
    let detail_action = format!(
        "$detailsOpen ? '{}' : '{}'",
        js_string(&format!("{hide_details_label}: {display}")),
        js_string(&edit_aria)
    );
    let detail_labels = format!(
        "$detailsOpen ? '{}' : '{}'",
        js_string(&hide_details_label),
        js_string(&edit_details_label)
    );
    let owner_form_id = text(&p.mounts.owner_form_id);
    let remove_action =
        media_mutation_action(&media_mutation_url(p, "remove", &item.asset_id), &owner_form_id);
    let remove_label = c.t("media.attachments.remove");
    let remove_title = format!("{remove_label}: {display}");
    let remove_description = {
        let translated = c.t("media.attachments.remove_confirm");
        if translated == "media.attachments.remove_confirm" || translated.trim().is_empty() {
            remove_title.clone()
        } else {
            translated
        }
    };
    let cancel_label = c.t("common.cancel");

    SharedHtml::from_node(html! {
        UiToolbar
            label=(display.as_str())
            data-cms-part="attachment-actions"
        {
            ui-collapsible-trigger {
                button
                    type="button"
                    data-cms-part="attachment-details-toggle"
                    data-variant="ghost"
                    aria-controls=(panel_id)
                    aria-expanded="false"
                    aria-label=(edit_aria)
                    data-attr:aria-expanded="$detailsOpen ? 'true' : 'false'"
                    data-attr:aria-label=(detail_action)
                {
                    span data-text=(detail_labels) { (edit_details_label) }
                }
            }
            UiAlertDialog
                trigger-label=(remove_label.as_str())
                title=(remove_title.as_str())
                description=(remove_description.as_str())
                confirm-label=(remove_label.as_str())
                confirm-prompt=(remove_title.as_str())
                cancel-label=(cancel_label.as_str())
                confirm-button-type="button"
                confirm-on-click=(remove_action.as_str())
                data-cms-part="attachment-remove-dialog"
                data-tone="danger";
        }
    })
}

fn attachment_row_detail_panel(
    c: MediaRenderContext<'_>,
    p: &MediaAttachmentManagerProps,
    hero: bool,
    item: &MediaAttachmentFormItem,
    index: usize,
    meta: &AttachmentRowMeta,
) -> SharedHtml {
    let panel_id = meta.panel_id.clone();
    let title_override_hidden = hidden("attachment_titles[]", text(&item.title_override).trim());
    let caption_id = input_id(meta.key, &meta.id, index, "caption");
    let caption_val = text(&item.caption);
    let caption_label = c.t("media.shortcode.field_caption");
    let alt_id = input_id(meta.key, &meta.id, index, "alt");
    let alt_label = c.t("media.inline_create.alt_label");
    let alt_override = meta.alt_override.clone();
    let role_field = attachment_row_role_field(c, hero, index, meta);
    let owner_form_id = text(&p.mounts.owner_form_id);
    let promote_action =
        media_mutation_action(&media_mutation_url(p, "promote", &item.asset_id), &owner_form_id);
    let make_hero_label = c.t("media.attachments.make_hero");

    SharedHtml::from_node(html! {
        ui-collapsible-panel
            id=(panel_id)
            hidden
            class="media-ui-detail-drawer"
            data-cms-part="attachment-detail-drawer"
            data-attr:data-state="$detailsOpen ? 'open' : 'closed'"
        {
            (title_override_hidden)
            div data-cms-part="attachment-detail-fields" {
                UiField
                    name="attachment_captions[]"
                    label=(caption_label.as_str())
                    data-cms-part="attachment-caption-field"
                {
                    UiInput
                        input-type="text"
                        id=(caption_id.as_str())
                        name="attachment_captions[]"
                        value=(caption_val.as_str());
                }
                UiField
                    name="attachment_alts[]"
                    label=(alt_label.as_str())
                    data-cms-part="attachment-alt-field"
                {
                    UiInput
                        input-type="text"
                        id=(alt_id.as_str())
                        name="attachment_alts[]"
                        value=(alt_override.as_str());
                }
                (role_field)
            }
            @if !hero {
                UiSeparator;
                div data-cms-part="attachment-detail-footer" {
                    UiButton
                        button-type="button"
                        data-cms-part="media-button"
                        data-variant="outline"
                        data-on:click=(promote_action)
                    {
                        (make_hero_label)
                    }
                }
            }
        }
    })
}

fn attachment_row_role_field(
    c: MediaRenderContext<'_>,
    hero: bool,
    index: usize,
    meta: &AttachmentRowMeta,
) -> SharedHtml {
    let role_field_label = c.t("media.fields.role");
    if hero {
        let hero_role_hidden = hidden("attachment_roles[]", &meta.role);
        let role_badge_text = role_label(c, &meta.role);
        return SharedHtml::from_node(html! {
            (hero_role_hidden)
            div data-cms-part="attachment-role-readonly" {
                span data-cms-part="attachment-role-label" { (role_field_label) }
                span data-cms-part="attachment-role-value" { (role_badge_text) }
            }
        });
    }
    let role_id = input_id(meta.key, &meta.id, index, "role");
    let role = meta.role.clone();
    let role_options: Vec<(&'static str, String)> = ["gallery", "inline", "download"]
        .into_iter()
        .map(|v| (v, role_label(c, v)))
        .collect();
    SharedHtml::from_node(html! {
        UiField
            name="attachment_roles[]"
            label=(role_field_label.as_str())
            data-cms-part="attachment-role-field"
        {
            UiSelect
                id=(role_id.as_str())
                name="attachment_roles[]"
                default-value=(role.as_str())
                label=(role_field_label.as_str())
            {
                @for (opt_val, opt_label) in &role_options {
                    UiSelectItem value=(*opt_val) { (opt_label) }
                }
            }
        }
    })
}

#[must_use]
/// Initialize the dragged asset signal and transfer payload, clearing the signal for a blank identity.
pub fn media_attachment_drag_start_action(id: &str) -> String {
    let id = id.trim();
    if id.is_empty() {
        return "$mediaDraggedId = ''".into();
    }
    r"evt.dataTransfer.effectAllowed = 'move'; evt.dataTransfer.setData('text/plain', '%s'); $mediaDraggedId = '%s'".replace("%s", &js_string(id))
}

#[must_use]
/// Track before/after drop placement relative to another row, clearing targets when dragging over itself.
pub fn media_attachment_drag_over_action(id: &str) -> String {
    let id = id.trim();
    if id.is_empty() {
        return "evt.preventDefault(); if (evt.dataTransfer) { evt.dataTransfer.dropEffect = 'move'; }"
            .into();
    }
    r"evt.preventDefault();
if (evt.dataTransfer) { evt.dataTransfer.dropEffect = 'move'; }
if ($mediaDraggedId === '%s') {
  $mediaDropTargetId = '';
  $mediaDropPlacement = '';
  return;
}
const rect = evt.currentTarget.getBoundingClientRect();
$mediaDropTargetId = '%s';
$mediaDropPlacement = evt.clientY > rect.top + (rect.height / 2) ? 'after' : 'before';"
        .replace("%s", &js_string(id))
}

#[must_use]
/// Move the dragged row around the target, renumber repeated position fields, and clear drag signals.
pub fn media_attachment_drop_action(id: &str) -> String {
    let id = id.trim();
    if id.is_empty() {
        return "evt.preventDefault(); $mediaDraggedId = ''".into();
    }
    r#"evt.preventDefault();
const list = evt.currentTarget.closest('[data-media-attachment-list]');
const draggedId = $mediaDraggedId || (evt.dataTransfer ? evt.dataTransfer.getData('text/plain') : '');
const targetId = '%s';
if (!list || !draggedId || draggedId === targetId) { $mediaDraggedId = ''; $mediaDropTargetId = ''; $mediaDropPlacement = ''; return; }
const dragged = list.querySelector('[data-media-attachment-item="' + draggedId + '"]');
const target = list.querySelector('[data-media-attachment-item="' + targetId + '"]');
if (!dragged || !target || dragged === target) { $mediaDraggedId = ''; $mediaDropTargetId = ''; $mediaDropPlacement = ''; return; }
const rect = target.getBoundingClientRect();
const placement = ($mediaDropTargetId === targetId && ($mediaDropPlacement === 'before' || $mediaDropPlacement === 'after'))
  ? $mediaDropPlacement
  : (evt.clientY > rect.top + (rect.height / 2) ? 'after' : 'before');
list.insertBefore(dragged, placement === 'after' ? target.nextElementSibling : target);
Array.from(list.querySelectorAll('[data-media-attachment-item]')).forEach((row, idx) => {
  const input = row.querySelector('input[name="attachment_positions[]"]');
  if (input instanceof HTMLInputElement) {
    input.value = String(idx);
  }
});
$mediaDraggedId = '';
$mediaDropTargetId = '';
$mediaDropPlacement = '';"#
        .replace("%s", &js_string(id))
}
