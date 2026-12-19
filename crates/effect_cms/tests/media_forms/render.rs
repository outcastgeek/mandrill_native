use effect_cms::{
    attachments::*,
    media::{assets::*, presentation::*},
};
use effect_html::{HtmlNode, SharedHtml, html};
fn context() -> MediaRenderContext<'static> {
    MediaRenderContext::default()
}
fn render(node: &impl HtmlNode) -> Result<String, String> {
    effect_cms::render_html_to_string(node).map_err(|error| error.to_string())
}
fn contains(html: &str, markers: &[&str]) {
    for marker in markers {
        assert!(html.contains(marker), "missing {marker:?}: {html}");
    }
}
fn assert_no_tailwind_or_inline_styles(html: &str) {
    assert!(!html.contains("style=\""), "unexpected inline style: {html}");
    assert!(!html.contains("z-index:"), "unexpected z-index: {html}");
    for utility in [
        "rounded-",
        "px-",
        " py-",
        "class=\"py-",
        "bg-",
        "text-sm",
        "space-y-",
        "cursor-not-allowed",
    ] {
        assert!(
            !html.contains(utility),
            "unexpected Tailwind utility {utility:?}: {html}"
        );
    }
}
#[test]
fn single_video_uses_player_before_prepared_shortcode_and_multiple_items_use_pager()
-> Result<(), String> {
    let item = MediaSlideItem {
        id: "recording-1".into(),
        kind: "video".into(),
        url: "https://youtu.be/id".into(),
        provider: "youtube".into(),
        title: "Recording".into(),
        rendered_html: "<figure>wrong fallback</figure>".into(),
        ..Default::default()
    };
    let one = render(&media_slide_deck(
        context(),
        &MediaSlideDeckProps {
            state_var: "recordingSlide".into(),
            items: vec![item.clone()],
        },
    ))?;
    contains(
        &one,
        &[
            "<video-player",
            "provider=\"youtube\"",
            "Recording",
            "data-cms-part=\"media-figure\"",
            "data-cms-part=\"media-video-player\"",
        ],
    );
    assert!(!one.contains("wrong fallback"));
    assert!(!one.contains("<ui-carousel"));
    assert_no_tailwind_or_inline_styles(&one);
    let two = render(&media_slide_deck(
        context(),
        &MediaSlideDeckProps {
            state_var: "recordingSlide".into(),
            items: vec![
                item.clone(),
                MediaSlideItem {
                    id: "second".into(),
                    ..item
                },
            ],
        },
    ))?;
    assert_eq!(two.matches("<video-player").count(), 2);
    assert_eq!(two.matches("<ui-carousel-item").count(), 2);
    contains(
        &two,
        &[
            "<ui-carousel ",
            "data-cms-part=\"media-slide-deck\"",
            "data-slide-state=\"recordingSlide\"",
            "<ui-carousel-item ",
            "data-cms-part=\"media-slide-item\"",
            "<ui-carousel-previous>",
            "<ui-carousel-next>",
        ],
    );
    assert_no_tailwind_or_inline_styles(&two);
    let prepared_markup = "<figure data-trusted=\"1\">Prepared</figure>";
    assert_eq!(
        render(&SharedHtml::from_trusted_owned(prepared_markup.to_owned()))?,
        prepared_markup
    );
    let prepared = render(&media_slide_deck(
        context(),
        &MediaSlideDeckProps {
            items: vec![MediaSlideItem {
                id: "prepared-1".into(),
                kind: "image".into(),
                rendered_html: prepared_markup.into(),
                ..Default::default()
            }],
            ..Default::default()
        },
    ))?;
    contains(
        &prepared,
        &["data-cms-part=\"media-slide-prose\"", prepared_markup],
    );
    assert_no_tailwind_or_inline_styles(&prepared);
    Ok(())
}
fn strip_attr<'a>(rendered: &'a str, prefix: &str, suffix: &str) -> Result<&'a str, String> {
    rendered
        .strip_prefix(prefix)
        .and_then(|value| value.strip_suffix(suffix))
        .ok_or_else(|| format!("unexpected fixture wrapper: {rendered}"))
}
#[test]
fn document_slide_and_shortcode_picker_never_use_document_as_image() -> Result<(), String> {
    let deck = render(&media_slide_deck(
        context(),
        &MediaSlideDeckProps {
            items: vec![MediaSlideItem {
                id: "doc".into(),
                kind: "document".into(),
                url: "/manual.pdf".into(),
                title: "Manual".into(),
                ..Default::default()
            }],
            ..Default::default()
        },
    ))?;
    contains(&deck, &["href=\"/manual.pdf\"", "Manual"]);
    assert!(!deck.contains("src=\"/manual.pdf\""));
    assert_no_tailwind_or_inline_styles(&deck);
    let modal_node = media_shortcode_modal(
        context(),
        &ShortcodeToolsProps {
            root_id: "root".into(),
            dialog_id: "dialog".into(),
            items: vec![MediaAttachmentFormItem {
                asset_id: "doc".into(),
                kind: "document".into(),
                url: "/manual.pdf".into(),
                resolved_url: "/cdn/manual.pdf".into(),
                ..Default::default()
            }],
            ..Default::default()
        },
    )
    .map_err(|error| error.to_string())?;
    let modal = render(&modal_node)?;
    assert!(!modal.contains("src=\"/cdn/manual.pdf\""));
    contains(
        &modal,
        &[
            "data-shortcode-preview",
            "data-shortcode-insert-button",
            "data-on:click=",
        ],
    );
    assert_no_tailwind_or_inline_styles(&modal);
    // The borrowed action follows the former JS escaping, then the same HTML escaping.
    let props = ShortcodeToolsProps {
        root_id: "r\\'\n<&\"\rroot".into(),
        dialog_id: "d<&\"'".into(),
        page: 2,
        pages: 3,
        total: 3,
        page_size: 1,
        items: vec![MediaAttachmentFormItem {
            asset_id: "doc".into(),
            kind: "document".into(),
            ..Default::default()
        }],
        ..Default::default()
    };
    let rendered = render(&media_shortcode_modal(context(), &props).map_err(|e| e.to_string())?)?;
    assert_no_tailwind_or_inline_styles(&rendered);
    let form_id_value = shortcode_filter_form_id(&props).to_string();
    let action = format!(
        "const form = document.getElementById('{}'); if (form instanceof HTMLFormElement) {{ form.requestSubmit(); }}",
        js_string(&form_id_value)
    );
    let escaped_raw = render(&html! {span data-action=(action){}})?;
    let escaped = strip_attr(&escaped_raw, "<span data-action=\"", "\"></span>")?;
    assert!(rendered.contains(&format!("data-on:input__debounce.250ms=\"{escaped}\"")));
    assert!(rendered.contains(&format!("data-on:change=\"{escaped}\"")));
    let page_action = format!(
        "evt.preventDefault(); const form = document.getElementById('{}'); if (form instanceof HTMLFormElement) {{ const pageInput = form.querySelector('input[name=\"page\"]'); if (pageInput instanceof HTMLInputElement) {{ pageInput.value = '1'; }} form.requestSubmit(); }}",
        js_string(&form_id_value)
    );
    let page_action_raw = render(&html! {span data-action=(page_action){}})?;
    let page_action = strip_attr(&page_action_raw, "<span data-action=\"", "\"></span>")?;
    assert!(rendered.contains(&format!("data-on:click=\"{page_action}\"")));
    let form_id_raw = render(&html! {span id=(form_id_value){}})?;
    let form_id = strip_attr(&form_id_raw, "<span id=\"", "\"></span>")?;
    assert!(rendered.contains(&format!("form=\"{form_id}\"")));
    assert!(rendered.contains(&format!("id=\"{form_id}\"")));
    for suffix in ["title", "description"] {
        let dialog_attr_id = format!("{}-{suffix}", props.dialog_id);
        let expected_raw = render(&html! {span id=(dialog_attr_id){}})?;
        let expected = strip_attr(&expected_raw, "<span id=\"", "\"></span>")?;
        assert!(rendered.contains(&format!("id=\"{expected}\"")));
        let attr = if suffix == "title" {
            "aria-labelledby"
        } else {
            "aria-describedby"
        };
        assert!(rendered.contains(&format!("{attr}=\"{expected}\"")));
    }
    Ok(())
}
#[test]
fn attachment_manager_preserves_drag_mutation_and_owner_form_protocol() -> Result<(), String> {
    let html = render(&media_attachment_manager(
        context(),
        &MediaAttachmentManagerProps {
            scope: "primary".into(),
            mounts: MediaSurfaceMounts {
                section_id: "attachments".into(),
                owner_form_id: "content-form".into(),
                ..Default::default()
            },
            mutation_url: "/mutate".into(),
            attachments: vec![
                MediaAttachmentFormItem {
                    asset_id: "hero".into(),
                    role: "hero".into(),
                    ..Default::default()
                },
                MediaAttachmentFormItem {
                    asset_id: "gallery".into(),
                    role: "gallery".into(),
                    title: "Gallery".into(),
                    ..Default::default()
                },
            ],
            ..Default::default()
        },
    ))?;
    contains(
        &html,
        &[
            "data-media-attachment-list=\"true\"",
            "data-media-attachment-item=\"gallery\"",
            "draggable=\"true\"",
            "data-on:dragstart=",
            "data-on:dragover=",
            "data-on:drop=",
            "data-attr:data-drop-placement=",
            "attachment_captions[]",
            "mutation=remove",
            "content-form",
            "aria-controls=\"additional-body\"",
            "<ui-collapsible ",
            "<ui-collapsible-trigger>",
            "<ui-collapsible-panel ",
            "<ui-alert-dialog ",
            "data-agent-confirm=",
            "<ui-toolbar ",
            "<ui-field ",
            "<ui-input>",
            "<ui-select ",
            "<ui-button>",
            "data-cms-part=\"media-attachment-manager\"",
            "data-cms-part=\"attachment-remove-dialog\"",
        ],
    );
    assert!(!html.contains("data-media-attachment-item=\"hero\""));
    assert_no_tailwind_or_inline_styles(&html);
    Ok(())
}
#[test]
fn inline_drawer_paths_use_server_preview_and_stable_form_target() -> Result<(), String> {
    let html = render(&media_inline_create_drawer(
        context(),
        &MediaInlineCreateProps {
            dialog_id: "media-create".into(),
            root_id: "create-root".into(),
            picker_root_id: "picker-root".into(),
            action_url: "/create".into(),
            preview_url: "/preview".into(),
            preview_root_id: "create-root-preview".into(),
            kind: "image".into(),
            source_kind: "remote".into(),
            url: "/uploads/image.jpg".into(),
            preview: MediaInlineCreatePreviewProps {
                root_id: "create-root-preview".into(),
                show_remote_image: true,
                resolved_image_url: "/cdn/image.jpg".into(),
                ..Default::default()
            },
            ..Default::default()
        },
    ))?;
    contains(
        &html,
        &[
            "type=\"text\"",
            "data-on:input__debounce.250ms",
            "data-on:load=",
            "mediaScrollLock",
            "media-ui-inline-create-panel",
            "data-drawer-close=\"true\"",
            "data-attr:aria-pressed=",
            "form=\"media-create-form\"",
            "create-root-preview",
            "src=\"/cdn/image.jpg\"",
            "name=\"picker_root_id\" value=\"picker-root\"",
            "<ui-drawer ",
            "<ui-drawer-backdrop",
            "<ui-drawer-content",
            "<ui-stepper ",
            "<ui-stepper-list>",
            "<ui-stepper-item ",
            "<ui-field ",
            "<ui-input>",
            "<ui-number-input ",
            "<ui-textarea>",
            "<ui-button>",
            "data-cms-part=\"media-inline-create-drawer\"",
            "data-cms-part=\"media-inline-create-stepper\"",
        ],
    );
    assert!(!html.contains("type=\"url\""));
    assert!(!html.contains("@get(&#39;/cdn/image.jpg"));
    assert_no_tailwind_or_inline_styles(&html);
    Ok(())
}
#[test]
fn picker_and_shortcode_content_layer_overlays_and_preserve_selection_forms() -> Result<(), String>
{
    let picker = render(
        &media_picker(
            context(),
            &MediaPickerPageVM {
                root_id: "picker".into(),
                attach_form_id: "picker-attach".into(),
                filter_form_id: "picker-filter".into(),
                items: vec![MediaPickerItemVM {
                    id: "asset".into(),
                    selection_type: "checkbox".into(),
                    selection_name: "asset_ids[]".into(),
                    checked: true,
                    ..Default::default()
                }],
                ..Default::default()
            },
            &MediaPickerRenderOptions::default(),
        )
        .map_err(|error| error.to_string())?,
    )?;
    contains(
        &picker,
        &[
            "<ui-dialog ",
            "<ui-dialog-backdrop",
            "<ui-dialog-content",
            "class=\"media-ui-overlay media-ui-picker-dialog\"",
            "data-cms-part=\"media-picker-dialog\"",
            "data-cms-part=\"media-picker-choice-input\"",
            "form=\"picker-attach\"",
            "name=\"asset_ids[]\"",
            "checked",
            "data-media-picker-create=\"true\"",
        ],
    );
    assert!(!picker.contains("style=\"z-index:"));
    assert_no_tailwind_or_inline_styles(&picker);
    let modal = render(
        &media_shortcode_modal(
            context(),
            &ShortcodeToolsProps {
                root_id: "shortcode".into(),
                dialog_id: "shortcode-dialog".into(),
                ..Default::default()
            },
        )
        .map_err(|error| error.to_string())?,
    )?;
    contains(
        &modal,
        &[
            "<ui-dialog ",
            "<ui-dialog-backdrop",
            "<ui-dialog-content",
            "class=\"media-ui-overlay\"",
            "data-cms-part=\"media-shortcode-dialog\"",
            "data-cms-part=\"media-shortcode-content\"",
            "data-signals=",
        ],
    );
    assert!(!modal.contains("style=\"z-index:"));
    assert_no_tailwind_or_inline_styles(&modal);
    Ok(())
}
#[test]
fn library_pagination_submits_explicit_filter_form_without_javascript_defaults()
-> Result<(), String> {
    let html = render(
        &media_library_pagination(
            context(),
            &MediaLibraryPaginationProps {
                form_id: "library-filter".into(),
                page: 2,
                page_size: 24,
                total: 70,
                pages: 3,
                item_count: 24,
                ..Default::default()
            },
        )
        .map_err(|error| error.to_string())?,
    )?;
    contains(
        &html,
        &[
            "form=\"library-filter\"",
            "name=\"page\"",
            "value=\"1\"",
            "value=\"3\"",
            "evt.preventDefault()",
            "form.requestSubmit()",
            "<ui-pagination ",
            "<ui-pagination-list>",
            "<ui-pagination-item>",
            "<ui-pagination-previous>",
            "<ui-pagination-link ",
            "<ui-pagination-next>",
            "data-cms-part=\"media-pagination\"",
            "data-cms-part=\"media-pagination-nav\"",
        ],
    );
    assert_no_tailwind_or_inline_styles(&html);
    assert_eq!(
        render(
            &media_library_pagination(context(), &MediaLibraryPaginationProps::default())
                .map_err(|error| error.to_string())?,
        )?,
        ""
    );
    let card = render(&media_library_card(
        context(),
        &MediaLibraryCardProps {
            title: "Cover".into(),
            meta: "cdn".into(),
            preview_url: "/cdn/cover.jpg".into(),
            alt: "Cover".into(),
            kind: "image".into(),
            selected: true,
            ..Default::default()
        },
    ))?;
    contains(
        &card,
        &[
            "data-cms-part=\"media-library-item\"",
            "data-state=\"selected\"",
            "data-cms-part=\"media-type-badge\"",
            "Cover",
        ],
    );
    assert_no_tailwind_or_inline_styles(&card);
    Ok(())
}
#[test]
fn return_focus_and_scroll_unlock_wait_until_overlay_removal() -> Result<(), String> {
    let hero = render(&media_picker_return_focus("section", "hero"))?;
    let additional = render(&media_picker_return_focus("section", "gallery"))?;
    contains(
        &hero,
        &[
            "hero-body",
            "queueMicrotask",
            "el.remove()",
            "media-ui-overlay",
        ],
    );
    contains(&additional, &["additional-body"]);
    let lock = media_scroll_lock_action();
    let unlock = media_scroll_unlock_when_idle_action();
    contains(
        &lock,
        &[
            "document.documentElement",
            "body.style.overflow = 'hidden'",
            "mediaScrollLockPreviousOverflow",
        ],
    );
    contains(
        &unlock,
        &[
            "document.querySelector('.media-ui-overlay')",
            "mediaScrollLockPreviousOverflow",
            "delete html.dataset.mediaScrollLock",
        ],
    );
    Ok(())
}
#[test]
fn media_picker_sort_options_expose_canonical_values_and_normalize_input() -> Result<(), String> {
    let req = super::request("/")?;
    assert_eq!(
        media_picker_sort_options(None, &req),
        vec![
            MediaPickerSortOption {
                value: MEDIA_PICKER_SORT_NEWEST.into(),
                label: "media.picker.sort_newest".into(),
                disabled: false,
            },
            MediaPickerSortOption {
                value: MEDIA_PICKER_SORT_OLDEST.into(),
                label: "media.picker.sort_oldest".into(),
                disabled: false,
            },
            MediaPickerSortOption {
                value: MEDIA_PICKER_SORT_ALPHA.into(),
                label: "media.picker.sort_alpha".into(),
                disabled: false,
            },
        ]
    );
    assert_eq!(media_picker_sort_value("ALPHA"), MEDIA_PICKER_SORT_ALPHA);
    assert_eq!(
        media_picker_sort_value(" oldest "),
        MEDIA_PICKER_SORT_OLDEST
    );
    assert_eq!(
        media_picker_sort_value("unknown"),
        MEDIA_PICKER_SORT_NEWEST
    );
    Ok(())
}
#[test]
fn inline_preview_helper_keeps_stored_path_and_server_resolves_preview() {
    let resolver: MediaAssetURLResolver =
        std::sync::Arc::new(|raw| [b"https://cdn.example".as_slice(), raw].concat().into());
    let props = build_media_inline_create_props(&MediaInlineCreatePropsOptions {
        input: MediaAssetFormInput {
            kind: "image".into(),
            source_kind: "remote".into(),
            url: "/stored.jpg".into(),
            ..Default::default()
        },
        default_root_id: "root".into(),
        resolve_url: Some(resolver),
        ..Default::default()
    });
    assert_eq!(props.url, "/stored.jpg");
    assert_eq!(
        props.preview.resolved_image_url,
        "https://cdn.example/stored.jpg"
    );
    assert_eq!(props.preview_root_id, props.preview.root_id);
    assert_ne!(props.preview_root_id, "");
}
