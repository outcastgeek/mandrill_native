//! Inline media asset creation drawer authored with `effect_html` and `@ui-sdk/web`.

use super::render::{MediaRenderContext, attrs, hidden, media_button, non_empty, post_form};
use super::{
    MediaInlineCreatePreviewProps, MediaInlineCreateProps, js_string,
    media_attachment_payload_inputs, media_dismiss_action, media_form_get_action, media_js_string,
    media_scroll_lock_action, media_type_badge,
};
use effect_html::ui_sdk::{
    UiButton, UiDrawer, UiField, UiInput, UiNumberInput, UiSeparator, UiStepper, UiTextarea,
    UiToolbar,
};
use effect_html::{SharedHtml, html};

const STEP_FOCUS_EFFECT: &str = r#"const step = $mediaCreateStep; if (el.dataset.mediaStep && el.dataset.mediaStep !== String(step)) { queueMicrotask(() => el.querySelector('[data-media-step-heading="' + step + '"]')?.focus()) } el.dataset.mediaStep = String(step)"#;

#[must_use]
/// Renders the inline asset editor inside `@ui-sdk/web` `<ui-drawer>` + `<ui-stepper>`.
pub fn media_inline_create_drawer(
    c: MediaRenderContext<'_>,
    p: &MediaInlineCreateProps,
) -> SharedHtml {
    let dialog_id = p.dialog_id.trim().to_owned();
    let form_id = format!("{dialog_id}-form");
    let dismiss = media_dismiss_action("mediaCreateOpen", &p.root_id);
    let on_open_change = format!("if (evt.detail && evt.detail.value === false) {{ {dismiss} }}");
    let signals = media_inline_signals(p);
    let scroll_lock = media_scroll_lock_action();
    let initial_step = initial_inline_step(p);
    let drawer_title = c.t("media.inline_create.title");
    let close_label = c.t("component.dialog.close_aria_label");
    let stepper_header = inline_create_stepper_header(c, initial_step, &drawer_title);
    let form_node = inline_create_form(c, p, &dialog_id, &form_id);
    let footer = inline_create_footer(c, &form_id, &dismiss);

    SharedHtml::from_node(html! {
        UiDrawer
            id=(dialog_id.as_str())
            title=(drawer_title.as_str())
            side="end"
            open[true]
            close-label=(close_label.as_str())
            class="media-ui-overlay"
            data-cms-part="media-inline-create-drawer"
            data-signals=(signals)
            data-on:load=(scroll_lock)
            data-on:openchange=(on_open_change)
        {
            div class="media-ui-inline-create-panel" data-cms-part="media-inline-create-panel" {
                (stepper_header)
                UiSeparator;
                div data-cms-part="drawer-body" {
                    (form_node)
                }
                UiSeparator;
                (footer)
            }
        }
    })
}

fn inline_create_form(
    c: MediaRenderContext<'_>,
    p: &MediaInlineCreateProps,
    dialog_id: &str,
    form_id: &str,
) -> SharedHtml {
    let refresh = media_form_get_action(p.preview_url.trim(), form_id);
    let hidden_fields: Vec<SharedHtml> = [
        ("surface", "inline"),
        ("root_id", p.root_id.trim()),
        ("picker_root_id", p.picker_root_id.trim()),
        ("scope", p.scope.trim()),
        ("role", p.role_default.trim()),
        ("owner_form_id", p.owner_form_id.trim()),
        ("owner_content_id", p.owner_content_id.trim()),
        ("target", p.attachment_id.trim()),
        ("preview_root_id", p.preview_root_id.trim()),
    ]
    .into_iter()
    .map(|(k, v)| hidden(k, v))
    .collect();
    let payload_inputs = media_attachment_payload_inputs(&p.attachments);
    let error_msg = p.error_msg.trim().to_owned();
    let type_step = inline_create_type_step(c, p, &refresh);
    let mode_step = inline_create_mode_step(c, p, &refresh);
    let source_step = inline_create_source_step(c, p, dialog_id, &refresh);
    let review_step = inline_create_review_step(c, p, dialog_id);
    let form_children = SharedHtml::from_node(html! {
        @for field in &hidden_fields {
            (field)
        }
        input type="hidden" name="kind" data-bind="mediaCreateType";
        input type="hidden" name="source_kind" data-bind="mediaCreateMode";
        (payload_inputs)
        @if !error_msg.is_empty() {
            div role="alert" data-cms-part="media-alert" data-tone="danger" { (error_msg) }
        }
        (type_step)
        (mode_step)
        (source_step)
        (review_step)
    });
    post_form(
        &p.action_url,
        "media-inline-create-form",
        form_id,
        &p.csrf_token,
        &p.csrf_field_name,
        attrs(&[("data-effect", STEP_FOCUS_EFFECT)]),
        form_children,
    )
}

fn inline_create_type_step(
    c: MediaRenderContext<'_>,
    p: &MediaInlineCreateProps,
    refresh: &str,
) -> SharedHtml {
    let step1_title = c.t("media.inline_create.step1_title");
    let step1_desc = c.t("media.inline_create.step1_description");
    let reusable_note = c.t("media.inline_create.reusable_note");
    let type_cards: Vec<SharedHtml> = ["image", "video", "document"]
        .into_iter()
        .map(|kind| {
            media_type_option_card(
                c,
                kind,
                &c.t(&format!("media.inline_create.type_{kind}_title")),
                &c.t(&format!("media.inline_create.type_{kind}_body")),
                &p.kind,
                refresh,
            )
        })
        .collect();
    SharedHtml::from_node(html! {
        section data-cms-part="inline-create-step" data-step="1" data-show="$mediaCreateStep === 1" {
            header data-cms-part="inline-create-step-header" {
                h3 tabindex="-1" data-media-step-heading="1" { (step1_title) }
                p data-cms-part="inline-create-step-description" { (step1_desc) }
            }
            div data-cms-part="inline-create-type-grid" {
                @for card in &type_cards {
                    (card)
                }
            }
            aside data-cms-part="media-info-note" {
                p { (reusable_note) }
            }
        }
    })
}

fn inline_create_mode_step(
    c: MediaRenderContext<'_>,
    p: &MediaInlineCreateProps,
    refresh: &str,
) -> SharedHtml {
    let back1 = inline_back(c, 1);
    let kind_expr = kind_text(c);
    let step2_title = c.t("media.inline_create.step2_title");
    let step2_desc = c.t("media.inline_create.step2_description");
    let mode_remote = media_mode_button(c, "remote", &p.source_kind, refresh);
    let mode_embed = media_mode_button(c, "embed", &p.source_kind, refresh);
    SharedHtml::from_node(html! {
        section data-cms-part="inline-create-step" data-step="2" data-show="$mediaCreateStep === 2" {
            div data-cms-part="inline-create-step-crumb" {
                (back1)
                span data-cms-part="media-step-badge" data-text=(kind_expr) {}
            }
            header data-cms-part="inline-create-step-header" {
                h3 tabindex="-1" data-media-step-heading="2" { (step2_title) }
                p data-cms-part="inline-create-step-description" { (step2_desc) }
            }
            UiToolbar label=(step2_title.as_str()) data-cms-part="inline-create-mode-group" {
                (mode_remote)
                (mode_embed)
            }
        }
    })
}

fn inline_create_source_step(
    c: MediaRenderContext<'_>,
    p: &MediaInlineCreateProps,
    dialog_id: &str,
    refresh: &str,
) -> SharedHtml {
    let back2 = inline_back(c, 2);
    let kind_mode_expr = kind_mode_text(c);
    let step3_title_expr = mode_text(c, "step3_title");
    let step3_desc_expr = mode_text(c, "step3_description");
    let url_id = format!("{dialog_id}-url");
    let url_val = p.url.trim().to_owned();
    let url_label = c.t("media.inline_create.url_label");
    let url_placeholder = c.t("media.inline_create.url_placeholder");
    let refresh = refresh.to_owned();
    let preview_node = media_inline_create_preview(c, &p.preview);
    SharedHtml::from_node(html! {
        section data-cms-part="inline-create-step" data-step="3" data-show="$mediaCreateStep === 3" {
            div data-cms-part="inline-create-step-crumb" {
                (back2)
                span data-cms-part="media-step-badge" data-text=(kind_mode_expr) {}
            }
            header data-cms-part="inline-create-step-header" {
                h3 tabindex="-1" data-media-step-heading="3" data-text=(step3_title_expr) {}
                p data-cms-part="inline-create-step-description" data-text=(step3_desc_expr) {}
            }
            UiField name="url" label=(url_label.as_str()) required[true] data-cms-part="inline-create-field" {
                UiInput
                    input-type="text"
                    id=(url_id.as_str())
                    name="url"
                    value=(url_val.as_str())
                    placeholder=(url_placeholder.as_str())
                    required[true]
                    data-bind="mediaCreateURL"
                    data-on:input__debounce.250ms=(refresh)
                    data-on:change=(refresh);
            }
            (preview_node)
        }
    })
}

fn inline_create_review_step(
    c: MediaRenderContext<'_>,
    p: &MediaInlineCreateProps,
    dialog_id: &str,
) -> SharedHtml {
    let back3 = inline_back(c, 3);
    let review_badge = c.t("media.inline_create.review_badge");
    let review_title = c.t("media.inline_create.review_title");
    let review_desc = c.t("media.inline_create.review_description");
    let text_fields: Vec<(String, String, String, String, String)> = [
        ("title", "title", "title", p.title.trim()),
        ("thumbnail_url", "thumbnail", "thumbnail", p.thumbnail_url.trim()),
        ("alt", "alt", "alt", p.alt.trim()),
    ]
    .into_iter()
    .map(|(name, suffix, key, value)| {
        (
            name.to_owned(),
            format!("{dialog_id}-{suffix}"),
            c.t(&format!("media.inline_create.{key}_label")),
            c.t(&format!("media.inline_create.{key}_placeholder")),
            value.to_owned(),
        )
    })
    .collect();
    let duration_id = format!("{dialog_id}-duration");
    let duration_label = c.t("media.inline_create.duration_label");
    let duration_placeholder = c.t("media.inline_create.duration_placeholder");
    let duration_val = p.duration.trim().to_owned();
    let desc_id = format!("{dialog_id}-description-field");
    let desc_label = c.t("media.inline_create.description_label");
    let desc_placeholder = c.t("media.inline_create.description_placeholder");
    let desc_val = p.description.trim().to_owned();
    SharedHtml::from_node(html! {
        @let duration_opt = non_empty(&duration_val);
        section data-cms-part="inline-create-step" data-step="4" data-show="$mediaCreateStep === 4" {
            div data-cms-part="inline-create-step-crumb" {
                (back3)
                span data-cms-part="media-step-badge" { (review_badge) }
            }
            header data-cms-part="inline-create-step-header" {
                h3 tabindex="-1" data-media-step-heading="4" { (review_title) }
                p data-cms-part="inline-create-step-description" { (review_desc) }
            }
            div data-cms-part="inline-create-meta-fields" {
                @for (name, field_id, label, placeholder, value) in &text_fields {
                    UiField name=(name.as_str()) label=(label.as_str()) data-cms-part="inline-create-field" {
                        UiInput
                            input-type="text"
                            id=(field_id.as_str())
                            name=(name.as_str())
                            value=(value.as_str())
                            placeholder=(placeholder.as_str());
                    }
                }
                UiField name="duration" label=(duration_label.as_str()) data-cms-part="inline-create-field" {
                    UiNumberInput
                        id=(duration_id.as_str())
                        name="duration"
                        default-value=[duration_opt]
                        min="0"
                        placeholder=(duration_placeholder.as_str());
                }
            }
            UiField name="description" label=(desc_label.as_str()) data-cms-part="inline-create-field" {
                UiTextarea
                    id=(desc_id.as_str())
                    name="description"
                    value=(desc_val.as_str())
                    placeholder=(desc_placeholder.as_str())
                    rows=(4_u32);
            }
        }
    })
}

fn inline_create_stepper_header(
    c: MediaRenderContext<'_>,
    initial_step: usize,
    drawer_title: &str,
) -> SharedHtml {
    let initial_step = initial_step.to_string();
    let drawer_title = drawer_title.to_owned();
    let step_labels = [
        c.t("media.inline_create.step_choose_type"),
        c.t("media.inline_create.step_choose_mode"),
        c.t("media.inline_create.step_paste_source"),
        c.t("media.inline_create.step_review_save"),
    ];
    SharedHtml::from_node(html! {
        header data-cms-part="drawer-header" {
            UiStepper
                default-value=(initial_step.as_str())
                aria-label=(drawer_title.as_str())
                data-cms-part="media-inline-create-stepper"
            {
                ui-stepper-list {
                    @for (index, step_label) in step_labels.iter().enumerate() {
                        @let step_num = index + 1;
                        @let complete_expr = format!("$mediaCreateStep > {step_num} ? 'true' : null");
                        @let current_expr = format!("$mediaCreateStep === {step_num} ? 'true' : null");
                        @let click_expr = format!("if ({step_num} <= $mediaCreateStep) {{ $mediaCreateStep = {step_num} }}");
                        ui-stepper-item
                            value=(step_num)
                            data-attr:data-complete=(complete_expr)
                            data-attr:data-current=(current_expr)
                        {
                            ui-stepper-trigger {
                                button type="button" data-on:click=(click_expr) {
                                    ui-stepper-indicator { @display(step_num) }
                                }
                            }
                            ui-stepper-title { (step_label) }
                            @if step_num < step_labels.len() {
                                ui-stepper-separator {}
                            }
                        }
                    }
                }
            }
        }
    })
}

fn inline_create_footer(
    c: MediaRenderContext<'_>,
    form_id: &str,
    dismiss: &str,
) -> SharedHtml {
    let form_id = form_id.to_owned();
    let dismiss = dismiss.to_owned();
    let cancel_label = c.t("common.cancel");
    let continue_label = c.t("media.inline_create.continue_button");
    let review_label = c.t("media.inline_create.review_button");
    let create_attach_label = c.t("media.inline_create.create_attach_button");
    SharedHtml::from_node(html! {
        footer data-cms-part="drawer-footer" {
            ui-drawer-close {
                button
                    type="button"
                    data-cms-part="media-button"
                    data-variant="ghost"
                    data-drawer-close="true"
                    data-on:click=(dismiss)
                {
                    (cancel_label)
                }
            }
            div data-cms-part="drawer-primary-actions" {
                UiButton
                    button-type="button"
                    data-cms-part="media-button"
                    data-variant="primary"
                    data-show="$mediaCreateStep === 1 || $mediaCreateStep === 2"
                    data-on:click="if ($mediaCreateStep === 1 && $mediaCreateType !== '') { $mediaCreateStep = 2 } else if ($mediaCreateStep === 2 && $mediaCreateMode !== '') { $mediaCreateStep = 3 }"
                    data-attr:disabled="($mediaCreateStep === 1 && $mediaCreateType === '') || ($mediaCreateStep === 2 && $mediaCreateMode === '')"
                {
                    (continue_label)
                }
                UiButton
                    button-type="button"
                    data-cms-part="media-button"
                    data-variant="primary"
                    data-show="$mediaCreateStep === 3"
                    data-on:click="if ($mediaCreateURL !== '') { $mediaCreateStep = 4 }"
                    data-attr:disabled="$mediaCreateURL === ''"
                {
                    (review_label)
                }
                UiButton
                    button-type="submit"
                    form=(form_id.as_str())
                    data-cms-part="media-button"
                    data-variant="primary"
                    data-show="$mediaCreateStep === 4"
                {
                    (create_attach_label)
                }
            }
        }
    })
}

fn initial_inline_step(p: &MediaInlineCreateProps) -> usize {
    if p.kind.trim().is_empty() {
        1
    } else if p.source_kind.trim().is_empty() {
        2
    } else if p.url.trim().is_empty() {
        3
    } else {
        4
    }
}

fn inline_back(c: MediaRenderContext<'_>, step: usize) -> SharedHtml {
    let label = c.t("common.back");
    media_button(
        SharedHtml::from_node(html! { (label) }),
        "button",
        "ghost",
        "",
        attrs(&[(
            "data-on:click",
            &format!("if ($mediaCreateStep > 1) {{ $mediaCreateStep = {step} }}"),
        )]),
        false,
    )
}

fn kind_text(c: MediaRenderContext<'_>) -> String {
    format!(
        "$mediaCreateType === 'video' ? '{}' : ($mediaCreateType === 'document' ? '{}' : '{}')",
        js_string(&c.t("media.kind.video")),
        js_string(&c.t("media.kind.document")),
        js_string(&c.t("media.kind.image"))
    )
}

fn kind_mode_text(c: MediaRenderContext<'_>) -> String {
    let mode = format!(
        "($mediaCreateMode === 'embed' ? '{}' : '{}')",
        js_string(&c.t("media.source.embed")),
        js_string(&c.t("media.source.remote"))
    );
    format!(
        "$mediaCreateType === 'video' ? '{} · ' + {mode} : ($mediaCreateType === 'document' ? '{} · ' + {mode} : '{} · ' + {mode})",
        js_string(&c.t("media.kind.video")),
        js_string(&c.t("media.kind.document")),
        js_string(&c.t("media.kind.image"))
    )
}

fn mode_text(c: MediaRenderContext<'_>, key: &str) -> String {
    format!(
        "$mediaCreateMode === 'embed' ? '{}' : '{}'",
        js_string(&c.t(&format!("media.inline_create.{key}_embed"))),
        js_string(&c.t(&format!("media.inline_create.{key}_remote")))
    )
}

#[must_use]
/// Serializes the initial client signals for the inline media editor.
pub fn media_inline_signals(p: &MediaInlineCreateProps) -> String {
    let kind = p.kind.trim();
    let mode = p.source_kind.trim();
    let url = p.url.trim();
    let step = initial_inline_step(p);
    format!(
        "{{ mediaCreateOpen: true, mediaCreateStep: {step}, mediaCreateType: '{}', mediaCreateMode: '{}', mediaCreateURL: '{}' }}",
        media_js_string(kind),
        media_js_string(mode),
        media_js_string(url)
    )
}

fn option_action(signal: &str, value: &str, step: usize, preview: &str) -> String {
    let action = format!(
        "${} = '{}'; if ($mediaCreateStep < {step}) {{ $mediaCreateStep = {step} }}",
        signal.trim(),
        media_js_string(value)
    );
    if preview.trim().is_empty() {
        action
    } else {
        format!("{action}; {}", preview.trim())
    }
}

fn media_type_option_card(
    c: MediaRenderContext<'_>,
    value: &str,
    title: &str,
    body: &str,
    fallback: &str,
    preview: &str,
) -> SharedHtml {
    let pressed = fallback.trim().eq_ignore_ascii_case(value.trim());
    let pressed_expr = format!("String($mediaCreateType === '{value}')");
    let selected_expr = format!("$mediaCreateType === '{value}' ? 'selected' : 'idle'");
    let click = option_action("mediaCreateType", value, 2, preview);
    let badge = media_type_badge(c.request, c.translate, value, "");
    let title = title.to_owned();
    let body = body.to_owned();
    SharedHtml::from_node(html! {
        UiButton
            button-type="button"
            data-cms-part="media-type-card"
            aria-pressed=(if pressed { "true" } else { "false" })
            data-attr:aria-pressed=(pressed_expr)
            data-attr:data-state=(selected_expr)
            data-on:click=(click)
        {
            span aria-hidden="true" { (badge) }
            div data-cms-part="media-type-card-copy" {
                p data-cms-part="media-type-card-title" { (title) }
                p data-cms-part="media-type-card-body" { (body) }
            }
        }
    })
}

/// Media authoring mode selection backed by `@ui-sdk/web` `<ui-button>`.
fn media_mode_button(
    c: MediaRenderContext<'_>,
    value: &str,
    fallback: &str,
    preview: &str,
) -> SharedHtml {
    let pressed = fallback.trim().eq_ignore_ascii_case(value);
    let pressed_expr = format!("String($mediaCreateMode === '{value}')");
    let state_expr = format!("$mediaCreateMode === '{value}' ? 'selected' : 'idle'");
    let click = option_action("mediaCreateMode", value, 3, preview);
    let label = c.t(&format!("media.source.{value}"));
    SharedHtml::from_node(html! {
        UiButton
            button-type="button"
            data-cms-part="media-mode-option"
            data-variant="ghost"
            aria-pressed=(if pressed { "true" } else { "false" })
            data-attr:aria-pressed=(pressed_expr)
            data-attr:data-state=(state_expr)
            data-on:click=(click)
        {
            (label)
        }
    })
}

#[must_use]
/// Renders the preview for the selected media kind and entered source.
pub fn media_inline_create_preview(
    c: MediaRenderContext<'_>,
    p: &MediaInlineCreatePreviewProps,
) -> SharedHtml {
    let root_id = p.root_id.trim().to_owned();
    let provider = p.provider.trim().to_owned();
    let detected_label = c.t("media.inline_create.detected_provider");
    let live_preview_label = c.t("media.inline_create.live_preview");
    let show_remote = p.show_remote_image && !p.resolved_image_url.trim().is_empty();
    let resolved_image_url = p.resolved_image_url.trim().to_owned();
    let alt_fallback = c.t("media.preview.alt_fallback");
    let hint = c.t(if p.show_video_hint {
        "media.inline_create.preview_video_hint"
    } else if p.show_document_hint {
        "media.inline_create.preview_document_hint"
    } else {
        "media.inline_create.preview_image_hint"
    });
    let meta_hint = c.t("media.inline_create.preview_meta_hint");
    SharedHtml::from_node(html! {
        div id=(root_id) data-cms-part="media-inline-preview" data-show="$mediaCreateURL !== ''" {
            @if !provider.is_empty() {
                div data-cms-part="media-detected-provider" {
                    span data-cms-part="media-detected-provider-label" { (detected_label) }
                    span data-cms-part="media-provider-badge" data-tone="success" { (provider) }
                }
            }
            section data-cms-part="media-preview-card" {
                p data-cms-part="media-preview-heading" { (live_preview_label) }
                @if show_remote {
                    img alt=(alt_fallback) src=(resolved_image_url) data-cms-part="media-preview-image";
                } @else {
                    div data-cms-part="media-preview-placeholder" {
                        p data-cms-part="media-preview-hint" { (hint) }
                        p data-cms-part="media-preview-meta-hint" { (meta_hint) }
                    }
                }
            }
        }
    })
}
