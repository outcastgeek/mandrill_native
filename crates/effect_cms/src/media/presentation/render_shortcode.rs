//! Shortcode insertion toolbar, searchable modal, signal state, and editor actions
//! rendered with `effect_html` and unstyled `@ui-sdk/web` components.

use super::actions::{MediaJsText, SCROLL_LOCK_ACTION, mount_clear_script};
use super::render::{MediaRenderContext, first, get_form, hidden, text};
use super::{
    MediaInsertToolbarButtonProps, MediaLibraryCardProps, MediaLibraryPaginationProps,
    ShortcodeToolsProps, media_attachment_preview_url, media_dismiss_action, media_library_card,
    media_picker_sort_value, open_media_fragment_action,
};
use crate::attachments::MediaAttachmentFormItem;
use effect_html::ui_sdk::{
    UiButton, UiCheckboxField, UiField, UiInput, UiInputClear, UiInputGroup, UiSelect,
    UiSelectItem, UiSeparator, UiToolbar,
};
use effect_html::{SharedHtml, html};

/// Maximum leading bytes of an asset identifier displayed in shortcode card metadata.
const SHORTCODE_ASSET_ID_PREVIEW_BYTES: usize = 12;

#[must_use]
/// Render the localized image-insertion toolbar button with its owner-form fragment action.
pub fn media_insert_toolbar_button(
    c: MediaRenderContext<'_>,
    p: &MediaInsertToolbarButtonProps,
) -> SharedHtml {
    let label = if p.label.trim().is_empty() {
        c.t("media.shortcode.insert_button")
    } else {
        p.label.trim().to_owned()
    };
    let click_action = open_media_fragment_action(p.open_url.trim(), p.owner_form_id.trim());
    SharedHtml::from_node(html! {
        UiButton
            button-type="button"
            data-cms-part="media-insert-button"
            data-variant="outline"
            data-on:click=(click_action)
        {
            (label)
        }
    })
}

/// Source helper composed with the existing localized-tab URL producer.
#[must_use]
pub fn media_localized_insert_helper(
    c: MediaRenderContext<'_>,
    props: Option<&crate::forms::LocalizedMediaToolsProps>,
    tab: &crate::forms::LocalizedTab,
    field_label: &str,
) -> SharedHtml {
    let Some(p) = props else {
        return SharedHtml::empty();
    };
    let heading = c.t("media.shortcode.insert_heading");
    let help_text = p.help_text.trim().to_owned();
    let button = media_insert_toolbar_button(
        c,
        &MediaInsertToolbarButtonProps {
            root_id: text(&p.root_id),
            open_url: crate::forms::localized_media_open_url(p, tab, field_label),
            owner_form_id: text(&p.owner_form_id),
            attachment_id: text(&p.attachment_id),
            editor_field_key: p.field_key.clone(),
            editor_field_id: tab.field_id.clone(),
            editor_label: field_label.into(),
            label: p.label.clone(),
        },
    );
    SharedHtml::from_node(html! {
        section
            class="localized-helper-panel localized-helper-panel--insert"
            data-cms-part="localized-media-helper"
        {
            div class="localized-helper-row" data-cms-part="localized-media-helper-row" {
                div class="localized-helper-copy" data-cms-part="localized-media-helper-copy" {
                    p class="localized-helper-title" data-cms-part="localized-media-helper-title" {
                        span { (heading) }
                    }
                    @if !help_text.is_empty() {
                        p class="localized-helper-help" data-cms-part="localized-media-helper-help" {
                            (help_text)
                        }
                    }
                }
                div class="localized-helper-actions" data-cms-part="localized-media-helper-actions" {
                    (button)
                }
            }
        }
    })
}

/// Borrowed root identity displayed with the canonical library-form suffix.
pub struct ShortcodeFormId<'a>(&'a str);
impl std::fmt::Display for ShortcodeFormId<'_> {
    fn fmt(&self, output: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(output, "{}-library-form", self.0)
    }
}

struct ShortcodeFilterAction<'a>(&'a dyn std::fmt::Display);
impl std::fmt::Display for ShortcodeFilterAction<'_> {
    fn fmt(&self, output: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            output,
            "const form = document.getElementById('{}'); if (form instanceof HTMLFormElement) {{ form.requestSubmit(); }}",
            super::actions::JsSingleQuoted(self.0)
        )
    }
}

/// Render searchable shortcode media selection, shortcode options, preview, and copy/insert actions.
///
/// # Errors
/// Returns [`crate::media::MediaError::Overflow`] if `p.items.len()` exceeds `i64::MAX`,
/// or propagates any pagination rendering error.
pub fn media_shortcode_modal(
    c: MediaRenderContext<'_>,
    p: &ShortcodeToolsProps,
) -> Result<SharedHtml, crate::media::MediaError> {
    let form_id = shortcode_filter_form_id(p);
    let form_id_str = form_id.to_string();
    let pagination_markup = shortcode_modal_pagination(c, p, &form_id)?;
    let dismiss = media_dismiss_action("shortcodeModalOpen", &p.root_id);
    let on_open_change = format!("if (evt.detail && evt.detail.value === false) {{ {dismiss} }}");
    let signals = shortcode_signals(p).to_string();
    let dialog_id = p.dialog_id.clone();
    let title_id = format!("{}-title", p.dialog_id);
    let desc_id = format!("{}-description", p.dialog_id);
    let header = shortcode_modal_header(c, &title_id, &desc_id, &dismiss);
    let active_editor_description = c.t("media.shortcode.active_editor_description");
    let target_label = p.target_label.clone();
    let filter_form = shortcode_modal_filter_form(c, p, &form_id, &form_id_str);
    let list_pane = shortcode_modal_list(c, p, pagination_markup);
    let sidebar = shortcode_modal_sidebar(c, p);
    let footer = shortcode_modal_footer(c, p, &dismiss);

    Ok(SharedHtml::from_node(html! {
        ui-dialog
            id=(dialog_id)
            default-open
            class="media-ui-overlay"
            aria-labelledby=(title_id)
            aria-describedby=(desc_id)
            data-cms-part="media-shortcode-dialog"
            data-signals=(signals)
            data-on:load=(SCROLL_LOCK_ACTION)
            data-on:openchange=(on_open_change)
        {
            ui-dialog-backdrop data-on:click=(dismiss) {}
            ui-dialog-content class="media-ui-shortcode-dialog" data-cms-part="media-shortcode-content" {
                (header)
                UiSeparator;
                div data-cms-part="media-shortcode-context" {
                    span data-cms-part="media-shortcode-context-label" {
                        (active_editor_description)
                    }
                    span data-cms-part="media-shortcode-target-badge" data-variant="outline" {
                        (target_label)
                    }
                }
                UiSeparator;
                (filter_form)
                UiSeparator;
                div class="media-ui-shortcode-workspace" data-cms-part="media-shortcode-workspace" {
                    (list_pane)
                    (sidebar)
                }
                UiSeparator;
                (footer)
            }
        }
    }))
}

fn shortcode_modal_pagination(
    c: MediaRenderContext<'_>,
    p: &ShortcodeToolsProps,
    form_id: &ShortcodeFormId<'_>,
) -> Result<Option<SharedHtml>, crate::media::MediaError> {
    if p.items.is_empty() {
        return Ok(None);
    }
    let item_count = i64::try_from(p.items.len())
        .map_err(|_| crate::media::MediaError::Overflow("shortcode item count"))?;
    let markup = super::render_library::media_library_pagination_with_form(
        c,
        &MediaLibraryPaginationProps {
            page: p.page,
            page_size: p.page_size,
            total: p.total,
            pages: p.pages,
            item_count,
            previous_label: c.t("common.pagination.previous"),
            next_label: c.t("common.pagination.next"),
            class: "media-ui-shortcode-pagination".into(),
            ..Default::default()
        },
        form_id,
        false,
    )?;
    Ok(Some(markup))
}

fn shortcode_modal_header(
    c: MediaRenderContext<'_>,
    title_id: &str,
    desc_id: &str,
    dismiss: &str,
) -> SharedHtml {
    let title_id = title_id.to_owned();
    let desc_id = desc_id.to_owned();
    let dismiss = dismiss.to_owned();
    let modal_title = c.t("media.shortcode.modal_title");
    let modal_description = c.t("media.shortcode.modal_description");
    let close_label = c.t("component.dialog.close_aria_label");
    SharedHtml::from_node(html! {
        header data-cms-part="media-shortcode-header" {
            div data-cms-part="media-shortcode-heading" {
                ui-dialog-title id=(title_id) { (modal_title) }
                ui-dialog-description id=(desc_id) { (modal_description) }
            }
            ui-dialog-close {
                button
                    type="button"
                    aria-label=(close_label)
                    data-cms-part="media-dialog-close"
                    data-on:click=(dismiss)
                {}
            }
        }
    })
}

fn shortcode_modal_filter_form(
    c: MediaRenderContext<'_>,
    p: &ShortcodeToolsProps,
    form_id: &ShortcodeFormId<'_>,
    form_id_str: &str,
) -> SharedHtml {
    let filter_action = ShortcodeFilterAction(form_id).to_string();
    let filter_hidden = shortcode_library_hidden_fields(p);
    let filter_page = hidden("page", "1");
    let filter_row = shortcode_modal_filter_row(c, p, &filter_action);
    let filter_toolbar_label = c.t("media.filter.all");
    let kind_pills: Vec<SharedHtml> = ["", "image", "video", "document"]
        .into_iter()
        .map(|kind| shortcode_kind_pill(c, p, kind))
        .collect();
    get_form(
        p.library_url.trim(),
        "media-shortcode-filter-form",
        form_id_str,
        SharedHtml::from_node(html! {
            (filter_hidden)
            (filter_page)
            div data-cms-part="media-shortcode-filters" {
                (filter_row)
                UiToolbar
                    label=(filter_toolbar_label.as_str())
                    data-cms-part="media-shortcode-kind-pills"
                {
                    @for pill in &kind_pills {
                        (pill)
                    }
                }
            }
        }),
    )
}

fn shortcode_modal_filter_row(
    c: MediaRenderContext<'_>,
    p: &ShortcodeToolsProps,
    filter_action: &str,
) -> SharedHtml {
    let search_val = p.search.clone();
    let search_placeholder = c.t("media.picker.search_placeholder");
    let clear_label = c.t("common.clear");
    let sort_label = c.t("media.picker.sort_label");
    let sort_val = media_picker_sort_value(&p.sort);
    let sort_options: Vec<(&'static str, String)> = [
        ("newest", "media.picker.sort_newest"),
        ("oldest", "media.picker.sort_oldest"),
        ("alpha", "media.picker.sort_alpha"),
    ]
    .into_iter()
    .map(|(v, k)| (v, c.t(k)))
    .collect();
    let filter_action = filter_action.to_owned();
    SharedHtml::from_node(html! {
        div data-cms-part="media-shortcode-filter-row" {
            UiField
                name="search"
                label=(search_placeholder.as_str())
                data-cms-part="media-shortcode-search-field"
            {
                UiInputGroup data-cms-part="media-search-group" {
                    UiInput
                        input-type="search"
                        name="search"
                        value=(search_val.as_str())
                        placeholder=(search_placeholder.as_str())
                        aria-label=(search_placeholder.as_str())
                        data-on:input__debounce.250ms=(filter_action);
                    UiInputClear label=(clear_label.as_str());
                }
            }
            UiField
                name="sort"
                label=(sort_label.as_str())
                data-cms-part="media-shortcode-sort-field"
            {
                UiSelect
                    name="sort"
                    default-value=(sort_val.as_str())
                    label=(sort_label.as_str())
                    data-on:change=(filter_action)
                    data-on:valuechange=(filter_action)
                {
                    @for (opt_val, opt_label) in &sort_options {
                        UiSelectItem value=(*opt_val) { (opt_label) }
                    }
                }
            }
        }
    })
}

fn shortcode_modal_list(
    c: MediaRenderContext<'_>,
    p: &ShortcodeToolsProps,
    pagination_markup: Option<SharedHtml>,
) -> SharedHtml {
    let item_buttons: Vec<SharedHtml> = p
        .items
        .iter()
        .map(|item| media_shortcode_attachment_button(c, item))
        .collect();
    let empty_title = c.t("media.shortcode.empty_title");
    let empty_description = c.t("media.shortcode.empty_description");
    let empty_hint = c.t("media.shortcode.empty_hint");
    SharedHtml::from_node(html! {
        div class="media-ui-shortcode-list" data-cms-part="media-shortcode-list" {
            @if item_buttons.is_empty() {
                section data-cms-part="media-empty-state" {
                    h3 data-cms-part="media-empty-title" { (empty_title) }
                    p data-cms-part="media-empty-description" { (empty_description) }
                    p data-cms-part="media-empty-hint" { (empty_hint) }
                }
            } @else {
                div
                    class="media-ui-picker-grid media-ui-shortcode-grid"
                    data-cms-part="media-shortcode-grid"
                {
                    @for item_btn in &item_buttons {
                        (item_btn)
                    }
                }
                @if let Some(pagination) = &pagination_markup {
                    (pagination)
                }
            }
        }
    })
}

fn shortcode_modal_sidebar(c: MediaRenderContext<'_>, p: &ShortcodeToolsProps) -> SharedHtml {
    let generated_title = c.t("media.shortcode.generated_title");
    let generated_placeholder = c.t("media.shortcode.generated_placeholder");
    let options_grid = shortcode_modal_options_grid(c, p);
    let caption_id = format!("{}-shortcode-caption", p.root_id);
    let caption_label = c.t("media.shortcode.field_caption");
    let link_id = format!("{}-shortcode-link", p.root_id);
    let link_label = c.t("media.shortcode.field_link");
    let class_id = format!("{}-shortcode-class", p.root_id);
    let class_label = c.t("media.shortcode.field_class");
    let class_placeholder = c.t("media.shortcode.field_class_placeholder");
    let footer_note = c.t("media.shortcode.footer_note");
    SharedHtml::from_node(html! {
        aside
            class="media-ui-shortcode-sidebar"
            data-cms-part="media-shortcode-sidebar"
            data-show="$shortcodeAssetID !== ''"
        {
            section data-cms-part="media-shortcode-preview-section" {
                p data-cms-part="media-shortcode-preview-heading" {
                    (generated_title)
                }
                code
                    class="media-ui-shortcode-preview"
                    data-cms-part="media-shortcode-preview"
                    data-shortcode-preview="true"
                    data-text=(SHORTCODE_PREVIEW_EXPR)
                    data-attr:data-shortcode-value=(SHORTCODE_PREVIEW_EXPR)
                {
                    (generated_placeholder)
                }
            }
            (options_grid)
            div data-cms-part="media-shortcode-toggles" {
                UiCheckboxField
                    name="shortcode_caption"
                    label=(caption_label.as_str())
                    id=(caption_id.as_str())
                    data-bind="shortcodeCaption"
                    data-on:checkedchange="$shortcodeCaption = Boolean(evt.detail?.value)";
                UiCheckboxField
                    name="shortcode_link"
                    label=(link_label.as_str())
                    id=(link_id.as_str())
                    data-bind="shortcodeLink"
                    data-on:checkedchange="$shortcodeLink = Boolean(evt.detail?.value)"
                    data-attr:disabled="$shortcodeAssetKind !== 'image' ? 'true' : null";
            }
            UiField
                name="shortcode_class"
                label=(class_label.as_str())
                data-cms-part="media-shortcode-field"
            {
                UiInput
                    input-type="text"
                    id=(class_id.as_str())
                    name="shortcode_class"
                    placeholder=(class_placeholder.as_str())
                    data-bind="shortcodeClass";
            }
            p data-cms-part="media-shortcode-footer-note" { (footer_note) }
        }
    })
}

fn shortcode_modal_options_grid(c: MediaRenderContext<'_>, p: &ShortcodeToolsProps) -> SharedHtml {
    let size_id = format!("{}-shortcode-size", p.root_id);
    let size_label = c.t("media.shortcode.field_size");
    let size_options: Vec<(&'static str, String)> = ["full", "large", "medium", "thumbnail"]
        .into_iter()
        .map(|v| (v, c.t(&format!("media.shortcode.option_size_{v}"))))
        .collect();
    let align_id = format!("{}-shortcode-align", p.root_id);
    let align_label = c.t("media.shortcode.field_alignment");
    let align_options: Vec<(&'static str, String)> = ["none", "left", "right", "center"]
        .into_iter()
        .map(|v| (v, c.t(&format!("media.shortcode.option_align_{v}"))))
        .collect();
    SharedHtml::from_node(html! {
        div data-cms-part="media-shortcode-options-grid" {
            UiField
                name="shortcode_size"
                label=(size_label.as_str())
                data-cms-part="media-shortcode-field"
            {
                UiSelect
                    id=(size_id.as_str())
                    name="shortcode_size"
                    default-value="full"
                    label=(size_label.as_str())
                    data-bind="shortcodeSize"
                    data-on:valuechange="$shortcodeSize = evt.detail?.value ?? 'full'"
                {
                    @for (val, label) in &size_options {
                        UiSelectItem value=(*val) { (label) }
                    }
                }
            }
            UiField
                name="shortcode_align"
                label=(align_label.as_str())
                data-cms-part="media-shortcode-field"
            {
                UiSelect
                    id=(align_id.as_str())
                    name="shortcode_align"
                    default-value="none"
                    label=(align_label.as_str())
                    data-bind="shortcodeAlign"
                    data-on:valuechange="$shortcodeAlign = evt.detail?.value ?? 'none'"
                {
                    @for (val, label) in &align_options {
                        UiSelectItem value=(*val) { (label) }
                    }
                }
            }
        }
    })
}

fn shortcode_modal_footer(
    c: MediaRenderContext<'_>,
    p: &ShortcodeToolsProps,
    dismiss: &str,
) -> SharedHtml {
    let dismiss = dismiss.to_owned();
    let cancel_label = c.t("common.cancel");
    let actions_label = c.t("media.shortcode.modal_title");
    let copy_button = media_shortcode_action_button(c, &p.root_id, None);
    let insert_button = media_shortcode_action_button(c, &p.root_id, Some(&p.target_field_id));
    SharedHtml::from_node(html! {
        footer class="media-ui-shortcode-actions" data-cms-part="media-shortcode-actions" {
            UiToolbar
                label=(actions_label.as_str())
                data-cms-part="media-shortcode-action-bar"
            {
                ui-dialog-close {
                    button
                        type="button"
                        data-cms-part="media-button"
                        data-variant="ghost"
                        data-on:click=(dismiss)
                    {
                        (cancel_label)
                    }
                }
                (copy_button)
                (insert_button)
            }
        }
    })
}

fn media_shortcode_attachment_button(
    c: MediaRenderContext<'_>,
    i: &MediaAttachmentFormItem,
) -> SharedHtml {
    let id = text(&i.asset_id);
    let title = text(&i.title);
    let alt = text(&i.alt);
    let alt_override = text(&i.alt_override);
    let trimmed = crate::validation::trim_unicode_whitespace(i.asset_id.as_bytes());
    let prefix = trimmed
        .split_at_checked(SHORTCODE_ASSET_ID_PREVIEW_BYTES)
        .map_or(trimmed, |(prefix, _)| prefix);
    let short = crate::byte_text::encoding_text(prefix);
    let meta = [i.status.trim(), short.trim()]
        .into_iter()
        .filter(|v| !v.is_empty())
        .collect::<Vec<_>>()
        .join(" • ");
    let click_action = format!(
        "$shortcodeAssetID = '{}'; $shortcodeAssetKind = '{}'",
        MediaJsText(&id),
        MediaJsText(i.kind.trim())
    );
    let selected_expr = format!(
        "$shortcodeAssetID === '{}' ? 'true' : 'false'",
        MediaJsText(&id)
    );
    let card = media_library_card(
        c,
        &MediaLibraryCardProps {
            title: first(&[&title, &id]).into(),
            meta,
            preview_url: media_attachment_preview_url(i),
            alt: first(&[&alt_override, &alt, &title]).into(),
            kind: i.kind.clone(),
            ..Default::default()
        },
    );
    SharedHtml::from_node(html! {
        UiButton
            button-type="button"
            class="media-ui-picker-card"
            data-cms-part="media-shortcode-card"
            data-on:click=(click_action)
            data-attr:data-media-selected=(selected_expr)
        {
            (card)
        }
    })
}

fn shortcode_library_hidden_fields(p: &ShortcodeToolsProps) -> SharedHtml {
    let fields: Vec<SharedHtml> = [
        ("root_id", p.root_id.trim()),
        ("dialog_id", p.dialog_id.trim()),
        ("scope", p.scope.trim()),
        ("owner_form_id", p.owner_form_id.trim()),
        ("field_id", p.target_field_id.trim()),
        ("field_label", p.target_label.trim()),
    ]
    .into_iter()
    .map(|(k, v)| hidden(k, v))
    .collect();
    SharedHtml::from_node(html! {
        @for field in &fields {
            (field)
        }
    })
}

fn shortcode_kind_pill(c: MediaRenderContext<'_>, p: &ShortcodeToolsProps, kind: &str) -> SharedHtml {
    let active = p.kind.trim().eq_ignore_ascii_case(kind.trim());
    let label = if kind.is_empty() {
        c.t("media.filter.all")
    } else {
        c.t(&format!("media.kind.{kind}"))
    };
    let form_id = shortcode_filter_form_id(p).to_string();
    let kind_val = kind.trim().to_owned();
    let variant = if active { "primary" } else { "outline" };
    let state = if active { "active" } else { "idle" };
    let pressed = if active { "true" } else { "false" };
    SharedHtml::from_node(html! {
        UiButton
            button-type="submit"
            form=(form_id.as_str())
            name="kind"
            value=(kind_val.as_str())
            data-cms-part="media-filter-pill"
            data-variant=(variant)
            data-state=(state)
            aria-pressed=(pressed)
        {
            (label)
        }
    })
}

#[must_use]
/// Serialize the shortcode modal's initial client signal state.
pub fn media_shortcode_signals(p: &ShortcodeToolsProps) -> String {
    shortcode_signals(p).to_string()
}

fn shortcode_signals(p: &ShortcodeToolsProps) -> impl std::fmt::Display + '_ {
    std::fmt::from_fn(move |output| {
        let (asset, kind) = p
            .items
            .first()
            .map_or_default(|item| (item.asset_id.as_bytes(), item.kind.trim()));
        let asset = crate::validation::trim_unicode_whitespace(asset);
        let asset = std::fmt::from_fn(|output| {
            crate::byte_text::visit_encoding(asset, |text| write!(output, "{}", MediaJsText(text)))
        });
        write!(
            output,
            "{{ shortcodeModalOpen: true, shortcodeAssetID: '{asset}', shortcodeAssetKind: '{}', shortcodeSize: 'full', shortcodeAlign: 'none', shortcodeCaption: false, shortcodeLink: false, shortcodeClass: '' }}",
            MediaJsText(kind)
        )
    })
}

#[must_use]
/// Borrow the root identity as the canonical shortcode library form identifier.
pub fn shortcode_filter_form_id(p: &ShortcodeToolsProps) -> ShortcodeFormId<'_> {
    let root = p.root_id.trim();
    ShortcodeFormId(if root.is_empty() {
        "media-shortcode-root"
    } else {
        root
    })
}

const SHORTCODE_PREVIEW_EXPR: &str = r#"'[media id="' + ($shortcodeAssetID || 'asset-id') + '" size="' + ($shortcodeSize || 'full') + '" align="' + ($shortcodeAlign || 'none') + '"' + ($shortcodeCaption ? ' caption="true"' : '') + (($shortcodeLink && $shortcodeAssetKind === 'image') ? ' link="file"' : '') + (($shortcodeClass || '').trim() ? ' class="' + $shortcodeClass.trim() + '"' : '') + ']'"#;

#[must_use]
/// Return the JavaScript expression constructing the current media shortcode preview.
pub fn shortcode_preview_expr() -> String {
    SHORTCODE_PREVIEW_EXPR.to_owned()
}

#[must_use]
/// Build a copy action targeting this modal's shortcode preview.
pub fn shortcode_copy_action(root_id: &str) -> String {
    shortcode_action(root_id, None).to_string()
}

#[must_use]
/// Build an insertion action targeting the selected editor field and this modal root.
pub fn shortcode_insert_action(root_id: &str, target_field_id: &str) -> String {
    shortcode_action(root_id, Some(target_field_id)).to_string()
}

fn shortcode_action<'a>(root_id: &'a str, target: Option<&'a str>) -> impl std::fmt::Display + 'a {
    std::fmt::from_fn(move |output| {
        let root = MediaJsText(root_id.trim());
        match target {
            None => write!(
                output,
                r#"const root = document.getElementById('{root}'); const preview = root?.querySelector('[data-shortcode-preview="true"]'); const shortcode = String(preview?.dataset.shortcodeValue || preview?.textContent || '').trim(); if (shortcode !== '' && !shortcode.includes('id="asset-id"')) {{ navigator.clipboard.writeText(shortcode).catch((error) => console.error('shortcode copy failed', error)); }}"#
            ),
            Some(target) => write!(
                output,
                r#"const root = document.getElementById('{}'); const preview = root?.querySelector('[data-shortcode-preview="true"]'); const shortcode = String(preview?.dataset.shortcodeValue || preview?.textContent || '').trim(); const field = document.getElementById('{}'); if ((field instanceof HTMLTextAreaElement || field instanceof HTMLInputElement) && shortcode !== '' && !shortcode.includes('id="asset-id"')) {{ const insert = new CustomEvent('content-editor-insert', {{cancelable: true, detail: {{text: shortcode}}}}); if (field.dispatchEvent(insert)) {{ const start = typeof field.selectionStart === 'number' ? field.selectionStart : field.value.length; const end = typeof field.selectionEnd === 'number' ? field.selectionEnd : start; field.setRangeText(shortcode, start, end, 'end'); field.dispatchEvent(new Event('input', {{ bubbles: true }})); }} $shortcodeModalOpen = false; {}; requestAnimationFrame(() => requestAnimationFrame(() => {{ if (!document.querySelector('.media-ui-overlay')) {{ const editor = field.nextElementSibling?.querySelector('.cm-content'); (editor instanceof HTMLElement ? editor : field).focus(); }} }})); }}"#,
                root,
                MediaJsText(target.trim()),
                mount_clear_script(root_id)
            ),
        }
    })
}

/// Shortcode copy/insert action button backed by `@ui-sdk/web` `<ui-button>`.
fn media_shortcode_action_button(
    c: MediaRenderContext<'_>,
    root_id: &str,
    target: Option<&str>,
) -> SharedHtml {
    let insert = target.is_some();
    let variant = if insert { "primary" } else { "outline" };
    let action = shortcode_action(root_id, target).to_string();
    let root_id = root_id.to_owned();
    let target_owned = target.map(str::to_owned);
    let label = c.t(if insert {
        "media.shortcode.insert_attachment_button"
    } else {
        "media.shortcode.copy_button"
    });
    SharedHtml::from_node(html! {
        @let copy_attr = (!insert).then_some("true");
        @let insert_attr = insert.then_some("true");
        @let target_attr = target_owned.as_deref();
        UiButton
            button-type="button"
            data-cms-part="media-button"
            data-variant=(variant)
            data-shortcode-copy-button=[copy_attr]
            data-shortcode-insert-button=[insert_attr]
            data-shortcode-root-id=(root_id)
            data-shortcode-target-id=[target_attr]
            data-attr:disabled="$shortcodeAssetID === '' ? 'true' : null"
            data-on:click=(action)
        {
            (label)
        }
    })
}
