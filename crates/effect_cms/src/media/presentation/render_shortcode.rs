//! Shortcode insertion toolbar, searchable modal, signal state, and editor actions.

use super::actions::{MediaJsText, SCROLL_LOCK_ACTION, mount_clear_script};
use super::render::{
    MediaRenderContext, attrs, first, get_form_with_id, hidden, media_button,
    media_button_with_attributes, text,
};
use super::{
    MediaInsertToolbarButtonProps, MediaLibraryCardProps, MediaLibraryPaginationProps,
    ShortcodeToolsProps, media_attachment_preview_url, media_dismiss_action, media_library_card,
    media_mount_clear_action, media_picker_sort_value, open_media_fragment_action,
};
use crate::attachments::MediaAttachmentFormItem;
use maud::{Markup, html};
use web_components::components::shared;
use web_components::components::unstyled::{badge, card};
use web_components::components::unstyled::{checkbox, dialog, icons, input, select};

#[must_use]
/// Render the localized image-insertion toolbar button with its owner-form fragment action.
pub fn media_insert_toolbar_button(
    c: MediaRenderContext<'_>,
    p: &MediaInsertToolbarButtonProps,
) -> Markup {
    media_button(
        html! {(icons::Image(&icons::IconProps{class:"w-3 h-3".into(),..Default::default()}))(if p.label.trim().is_empty(){c.t("media.shortcode.insert_button")}else{p.label.trim().to_owned()})},
        "button",
        shared::VARIANT_OUTLINE,
        "gap-2 border-border bg-background text-foreground hover:border-primary/35 hover:bg-primary/5 hover:text-primary",
        attrs(&[(
            "data-on:click",
            &open_media_fragment_action(p.open_url.trim(), p.owner_form_id.trim()),
        )]),
        false,
    )
}
/// Source helper composed with the existing localized-tab URL producer.
#[must_use]
pub fn media_localized_insert_helper(
    c: MediaRenderContext<'_>,
    props: Option<&crate::forms::LocalizedMediaToolsProps>,
    tab: &crate::forms::LocalizedTab,
    field_label: &str,
) -> Markup {
    html! {@if let Some(p)=props {div class="localized-helper-panel localized-helper-panel--insert" {div class="localized-helper-row" {
        div class="localized-helper-copy" {p class="localized-helper-title" {(icons::Image(&icons::IconProps{class:"w-4 h-4".into(),..Default::default()}))span {(c.t("media.shortcode.insert_heading"))}}@if !p.help_text.trim().is_empty(){p class="localized-helper-help" {(&p.help_text)}}}
        div class="localized-helper-actions" {(media_insert_toolbar_button(c,&MediaInsertToolbarButtonProps {root_id:text(&p.root_id),open_url:crate::forms::localized_media_open_url(p,tab,field_label),owner_form_id:text(&p.owner_form_id),attachment_id:text(&p.attachment_id),editor_field_key:p.field_key.clone(),editor_field_id:tab.field_id.clone(),editor_label:field_label.into(),label:p.label.clone()}))}
    }}}}
}
/// Borrowed root identity displayed with the canonical library-form suffix.
pub struct ShortcodeFormId<'a>(&'a str);
impl std::fmt::Display for ShortcodeFormId<'_> {
    fn fmt(&self, output: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(output, "{}-library-form", self.0)
    }
}
impl maud::Render for ShortcodeFormId<'_> {
    fn render_to(&self, output: &mut String) {
        maud::Render::render_to(&format_args!("{self}"), output);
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
) -> Result<Markup, crate::media::MediaError> {
    let form_id = shortcode_filter_form_id(p);
    let pagination_markup = if p.items.is_empty() {
        None
    } else {
        let item_count = i64::try_from(p.items.len())
            .map_err(|_| crate::media::MediaError::Overflow("shortcode item count"))?;
        Some(super::render_library::media_library_pagination_with_form(
            c,
            &MediaLibraryPaginationProps {
                page: p.page,
                page_size: p.page_size,
                total: p.total,
                pages: p.pages,
                item_count,
                previous_label: c.t("common.pagination.previous"),
                next_label: c.t("common.pagination.next"),
                class: "media-ui-shortcode-pagination mt-4 border-t border-border pt-4".into(),
                ..Default::default()
            },
            &form_id,
            false,
        )?)
    };
    let filter_action = maud::display(ShortcodeFilterAction(&form_id));
    let dismiss = media_dismiss_action("shortcodeModalOpen", &p.root_id);
    let content = html! {
        div class="flex items-start gap-3 border-b border-border px-4 py-4" {
            span class="mt-0.5 flex h-8 w-8 shrink-0 items-center justify-center rounded-md bg-primary/10 text-primary" {(icons::CodeBrackets(&icons::IconProps{class:"w-[15px] h-[15px]".into(),..Default::default()}))}
            div class="min-w-0 flex-1 space-y-1" {
                (dialog::DialogTitleWithId(&dialog::DialogTitleProps{level:"h2".into(),class:"text-lg font-semibold tracking-[-0.02em] text-foreground".into(),..Default::default()},Some(format_args!("{}-title",p.dialog_id)),html!{(c.t("media.shortcode.modal_title"))}))
                (dialog::DialogDescriptionWithId(&dialog::DialogDescriptionProps{class:"text-sm text-muted-foreground".into(),..Default::default()},Some(format_args!("{}-description",p.dialog_id)),html!{(c.t("media.shortcode.modal_description"))}))
            }
            (dialog::DialogClose(&dialog::DialogCloseProps{dialog_id:p.dialog_id.clone(),signal:"shortcodeModalOpen".into(),after_close_action:media_mount_clear_action(&p.root_id),show_icon:true,attributes:attrs(&[("style","position:static")]),class:"rounded-full border border-border text-muted-foreground hover:bg-muted hover:text-foreground".into(),..Default::default()},Markup::default()))
        }
        div class="border-b border-border bg-muted/10 px-4 py-3" {div class="flex flex-wrap items-center gap-2 text-xs text-muted-foreground" {
            span {(c.t("media.shortcode.active_editor_description"))}
            (badge::Badge(&badge::BadgeProps{variant:shared::VARIANT_OUTLINE,size:shared::SIZE_SM,pill:true,class:"border-border bg-background text-foreground".into(),..Default::default()},html!{(&p.target_label)}))
        }}
        (get_form_with_id(p.library_url.trim(),"border-b border-border px-4 py-4",&form_id,html!{
            (shortcode_library_hidden_fields(p))(hidden("page","1"))
            div class="space-y-3" {div class="grid gap-3 sm:grid-cols-[minmax(0,1fr)_12rem]" {
                (input::InputWithAttribute(&input::InputProps{input_type:input::INPUT_TYPE_SEARCH,name:"search".into(),value:p.search.clone(),placeholder:c.t("media.picker.search_placeholder"),size:shared::SIZE_MD,full_width:true,class:"h-10 rounded-md px-4 text-sm".into(),attributes:attrs(&[("aria-label",&c.t("media.picker.search_placeholder"))]),..Default::default()},"data-on:input__debounce.250ms",&filter_action))
                (select::SelectWithAttribute(&select::SelectProps{name:"sort".into(),value:media_picker_sort_value(&p.sort),size:shared::SIZE_MD,class:"h-10 rounded-md".into(),options:[("newest","media.picker.sort_newest"),("oldest","media.picker.sort_oldest"),("alpha","media.picker.sort_alpha")].into_iter().map(|(v,k)|select::SelectOption::new(c.t(k),v)).collect(),attributes:attrs(&[("aria-label",&c.t("media.picker.sort_label"))]),..Default::default()},"data-on:change",&filter_action))
            } div class="flex flex-wrap items-center gap-2" {@for kind in ["","image","video","document"] {(shortcode_kind_pill(c,p,kind))}}}
        }))
        div class="media-ui-shortcode-workspace flex flex-col gap-4 sm:grid sm:grid-cols-[minmax(0,1fr)_21rem] sm:gap-0" {
            div class="media-ui-shortcode-list px-4 py-4 sm:border-r sm:border-border sm:px-5" {
                @if p.items.is_empty(){(card::Card(&card::CardProps{class:"rounded-[0.9rem] border border-dashed border-border bg-muted/10 shadow-none".into(),..Default::default()},card::CardContent(&card::CardContentProps{class:"space-y-3 px-4 py-6 text-center".into(),..Default::default()},html!{p class="text-base font-semibold text-foreground" {(c.t("media.shortcode.empty_title"))}p class="text-sm leading-6 text-muted-foreground" {(c.t("media.shortcode.empty_description"))}p class="text-xs leading-5 text-muted-foreground" {(c.t("media.shortcode.empty_hint"))}})))}
                @else {div class="media-ui-picker-grid media-ui-shortcode-grid" {@for item in &p.items {(media_shortcode_attachment_button(c,item))}}
                    @if let Some(pagination) = pagination_markup {(pagination)}
                }
            }
            div class="media-ui-shortcode-sidebar border-t border-border bg-muted/10 px-4 py-4 sm:border-l sm:border-t-0 sm:border-border sm:px-5" data-show="$shortcodeAssetID !== ''" style="display:none" {
                div class="space-y-3" {
                    div class="space-y-2" {p class="text-[11px] font-semibold uppercase tracking-[0.16em] text-muted-foreground" {(c.t("media.shortcode.generated_title"))}
                        code class="media-ui-shortcode-preview block rounded-md border border-border bg-background px-3 py-2.5 font-mono text-[11px] leading-5 text-foreground" data-shortcode-preview="true" data-text=(SHORTCODE_PREVIEW_EXPR) data-attr:data-shortcode-value=(SHORTCODE_PREVIEW_EXPR) {(c.t("media.shortcode.generated_placeholder"))}
                    }
                    div class="grid gap-2 sm:grid-cols-2 md:grid-cols-2" {
                        (select::SelectWithLabel(&select::SelectProps{id:format!("{}-shortcode-size",p.root_id),name:"shortcode_size".into(),value:"full".into(),size:shared::SIZE_MD,options:["full","large","medium","thumbnail"].into_iter().map(|v|select::SelectOption::new(c.t(&format!("media.shortcode.option_size_{v}")),v)).collect(),class:"bg-background".into(),attributes:attrs(&[("data-bind","shortcodeSize")]),..Default::default()},c.t("media.shortcode.field_size"),""))
                        (select::SelectWithLabel(&select::SelectProps{id:format!("{}-shortcode-align",p.root_id),name:"shortcode_align".into(),value:"none".into(),size:shared::SIZE_MD,options:["none","left","right","center"].into_iter().map(|v|select::SelectOption::new(c.t(&format!("media.shortcode.option_align_{v}")),v)).collect(),class:"bg-background".into(),attributes:attrs(&[("data-bind","shortcodeAlign")]),..Default::default()},c.t("media.shortcode.field_alignment"),""))
                    }
                    div class="grid gap-2 sm:grid-cols-2 md:grid-cols-2" {
                        label class="flex items-center gap-3 rounded-md border border-border bg-background px-3 py-2.5" {
                            (checkbox::Checkbox(&checkbox::CheckboxProps{id:format!("{}-shortcode-caption",p.root_id),name:"shortcode_caption".into(),size:shared::SIZE_SM,class:"rounded border-border".into(),attributes:attrs(&[("data-bind","shortcodeCaption")]),..Default::default()}))
                            span class="text-sm font-medium text-foreground" {(c.t("media.shortcode.field_caption"))}
                        }
                        label class="flex items-center gap-3 rounded-md border border-border bg-background px-3 py-2.5" {
                            (checkbox::Checkbox(&checkbox::CheckboxProps{id:format!("{}-shortcode-link",p.root_id),name:"shortcode_link".into(),size:shared::SIZE_SM,class:"rounded border-border".into(),attributes:attrs(&[("data-bind","shortcodeLink"),("data-attr:disabled","$shortcodeAssetKind !== 'image' ? 'true' : null")]),..Default::default()}))
                            span class="text-sm font-medium text-foreground" {(c.t("media.shortcode.field_link"))}
                        }
                    }
                    (input::InputWithLabel(&input::InputProps{input_type:input::INPUT_TYPE_TEXT,id:format!("{}-shortcode-class",p.root_id),name:"shortcode_class".into(),placeholder:c.t("media.shortcode.field_class_placeholder"),size:shared::SIZE_MD,full_width:true,class:"bg-background font-mono text-sm".into(),attributes:attrs(&[("data-bind","shortcodeClass")]),..Default::default()},c.t("media.shortcode.field_class"),""))
                    p class="text-[11px] leading-5 text-muted-foreground" {(c.t("media.shortcode.footer_note"))}
                }
            }
        }
        div class="media-ui-shortcode-actions flex items-center justify-end gap-2 border-t border-border bg-card px-4 py-4" {div class="flex items-center gap-2" {
            (media_button(html!{(c.t("common.cancel"))},"button",shared::VARIANT_GHOST,"text-muted-foreground hover:bg-muted hover:text-foreground",attrs(&[("data-on:click",&dismiss)]),false))
            (media_shortcode_action_button(c, &p.root_id, None))
            (media_shortcode_action_button(c, &p.root_id, Some(&p.target_field_id)))
        }}
    };
    Ok(
        html! {div data-signals=(maud::display(shortcode_signals(p))) data-on:load=(SCROLL_LOCK_ACTION) {
            (dialog::DialogWithAccessibility(&dialog::DialogProps{id:p.dialog_id.clone(),open:true,signal:"shortcodeModalOpen".into(),class:"media-ui-overlay z-[1000001]".into(),role:"dialog".into(),..Default::default()},Some(format_args!("{}-title",p.dialog_id)),Some(format_args!("{}-description",p.dialog_id)),html!{
                (dialog::DialogOverlay(&dialog::DialogOverlayProps{dialog_id:p.dialog_id.clone(),class:"z-[1000002] bg-background/70 backdrop-blur-sm".into(),attributes:attrs(&[("style","z-index:1000002;"),("data-on:click",&dismiss)])}))
                (dialog::DialogContent(&dialog::DialogContentProps{dialog_id:p.dialog_id.clone(),size:shared::SIZE_LG,disable_full_width:true,class:"media-ui-shortcode-dialog z-[1000003] overflow-hidden rounded-[0.95rem] border border-border bg-card p-0 shadow-xl".into(),attributes:attrs(&[("style","z-index:1000003;")]),..Default::default()},content))
            }))
        }},
    )
}
fn media_shortcode_attachment_button(
    c: MediaRenderContext<'_>,
    i: &MediaAttachmentFormItem,
) -> Markup {
    let id = text(&i.asset_id);
    let title = text(&i.title);
    let alt = text(&i.alt);
    let alt_override = text(&i.alt_override);
    let trimmed = crate::validation::trim_unicode_whitespace(i.asset_id.as_bytes());
    let prefix = trimmed
        .split_at_checked(12)
        .map_or(trimmed, |(prefix, _)| prefix);
    let short = crate::byte_text::encoding_text(prefix);
    let meta = [i.status.trim(), short.trim()]
        .into_iter()
        .filter(|v| !v.is_empty())
        .collect::<Vec<_>>()
        .join(" • ");
    html! {button type="button" class="media-ui-picker-card group flex h-full flex-col overflow-hidden rounded-[0.4rem] border bg-card text-left transition focus-within:ring-2 focus-within:ring-primary/20 hover:border-primary/35 hover:bg-primary/5" data-on:click=(maud::display(format_args!("$shortcodeAssetID = '{}'; $shortcodeAssetKind = '{}'",MediaJsText(&id),MediaJsText(i.kind.trim())))) data-attr:data-media-selected=(maud::display(format_args!("$shortcodeAssetID === '{}' ? 'true' : 'false'",MediaJsText(&id)))) {
        (media_library_card(c,&MediaLibraryCardProps{title:first(&[&title,&id]).into(),meta,preview_url:media_attachment_preview_url(i),alt:first(&[&alt_override,&alt,&title]).into(),kind:i.kind.clone(),..Default::default()}))
    }}
}
fn shortcode_library_hidden_fields(p: &ShortcodeToolsProps) -> Markup {
    html! {@for (k,v) in [("root_id",&p.root_id),("dialog_id",&p.dialog_id),("scope",&p.scope),("owner_form_id",&p.owner_form_id),("field_id",&p.target_field_id),("field_label",&p.target_label)] {(hidden(k,v.trim()))}}
}
fn shortcode_kind_pill(c: MediaRenderContext<'_>, p: &ShortcodeToolsProps, kind: &str) -> Markup {
    let active = p.kind.trim().eq_ignore_ascii_case(kind.trim());
    let class = if active {
        "border-primary bg-primary text-primary-foreground hover:border-primary hover:bg-primary hover:text-primary-foreground"
    } else {
        "border-border bg-background text-foreground hover:border-primary/35 hover:bg-primary/5 hover:text-primary"
    };
    let label = if kind.is_empty() {
        c.t("media.filter.all")
    } else {
        c.t(&format!("media.kind.{kind}"))
    };
    media_button_with_attributes(
        html! {(label)},
        "submit",
        shared::VARIANT_OUTLINE,
        class,
        &[
            ("form", &shortcode_filter_form_id(p)),
            ("name", &"kind"),
            ("value", &kind.trim()),
        ],
        false,
    )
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

/// Shortcode-specific hooks stay with the shortcode workspace rather than generic controls.
fn media_shortcode_action_button(
    c: MediaRenderContext<'_>,
    root_id: &str,
    target: Option<&str>,
) -> Markup {
    let insert = target.is_some();
    let props = web_components::components::unstyled::button::ButtonProps {
        variant: if insert { shared::VARIANT_PRIMARY } else { shared::VARIANT_OUTLINE },
        size: shared::SIZE_SM,
        class: if insert { "shadow-none" } else { "border-border bg-background text-foreground hover:border-primary/35 hover:bg-primary/5 hover:text-primary" }.into(),
        ..Default::default()
    };
    let action = maud::display(shortcode_action(root_id, target));
    html! { button type="button" class=(props.build_classes())
        data-shortcode-copy-button=[(!insert).then_some("true")]
        data-shortcode-insert-button=[insert.then_some("true")]
        data-shortcode-root-id=(root_id) data-shortcode-target-id=[target]
        data-attr:disabled="$shortcodeAssetID === '' ? 'true' : null" data-on:click=(action) {
        (c.t(if insert { "media.shortcode.insert_attachment_button" } else { "media.shortcode.copy_button" }))
    } }
}
