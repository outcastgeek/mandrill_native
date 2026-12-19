use super::*;
use effect::{effect_sync, effect_try_sync};
use effect_cms::{
    attachments::*,
    commands::{CommandInput, SubmitActionVM},
    definitions::*,
    forms::*,
    queries as q,
    validation::ValidationIssueVM,
};
use std::{collections::BTreeMap, sync::PoisonError};
fn render_html(node: &impl effect_html::HtmlNode) -> Result<String, String> {
    effect_cms::render_html_to_string(node).map_err(|error| error.to_string())
}
fn assert_unstyled_markup(html: &str) {
    assert!(!html.contains("class=\""), "unexpected class attr: {html}");
    assert!(!html.contains("style=\""), "unexpected inline style: {html}");
    assert!(
        !html.contains("display:none") && !html.contains("display: none"),
        "unexpected inline display:none: {html}"
    );
    for utility in [
        "rounded-",
        "px-",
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
fn disabled_field_state_preserves_rejected_draft_issues_and_help() -> Result<(), String> {
    let definition = ResourceFormDefinition {
        sections: SharedList::new(vec![ResourceFormSectionDefinition {
            fields: SharedList::new(vec![ResourceFormFieldDefinition {
                name: "reference".into(),
                kind: ResourceFieldKind::new("text"),
                label_key: "Reference".into(),
                help_text_key: "definition.help".into(),
                ..Default::default()
            }]),
            ..Default::default()
        }]),
    };
    for disabled in [false, true] {
        let state = ResourceFormFieldState {
            value: "rejected-key".into(),
            error: true,
            error_message: "Keep rejected selection".into(),
            disabled,
            help_text: if disabled {
                "Available after creating this record."
            } else {
                ""
            }
            .into(),
            ..Default::default()
        };
        let sections = build_resource_form_sections(
            &request("/")?,
            &definition,
            &[("reference".into(), state.clone())].into(),
            None,
        );
        let field = sections
            .first()
            .and_then(|section| section.fields.first())
            .ok_or("missing rendered field")?;
        assert_eq!(field.disabled, disabled);
        assert_eq!(field.value, state.value);
        assert!(field.error);
        assert_eq!(field.error_message, state.error_message);
        assert_eq!(
            field.help_text,
            if disabled {
                state.help_text
            } else {
                "definition.help".into()
            }
        );
    }
    Ok(())
}
#[test]
fn localized_validation_marks_only_target_language_tab() -> Result<(), String> {
    let sections = vec![ResourceFormSectionVM {
        fields: vec![ResourceFieldVM {
            key: ResourceFieldKey::new("description"),
            kind: ResourceFieldKind::new("localized"),
            name: "description".into(),
            localized_tabs: Some(Arc::new(LocalizedTabsProps {
                tabs: vec![
                    LocalizedTab {
                        value: "en".into(),
                        field_key: "description".into(),
                        field_id: "description-en".into(),
                        ..Default::default()
                    },
                    LocalizedTab {
                        value: "pt".into(),
                        field_key: "description".into(),
                        field_id: "description-pt".into(),
                        ..Default::default()
                    },
                ],
                ..Default::default()
            })),
            ..Default::default()
        }],
        ..Default::default()
    }];
    let sections = attach_validation_issues_to_form_sections(
        sections,
        &[ValidationIssueVM {
            path: "description.pt".into(),
            field: "description".into(),
            field_id: "description".into(),
            message: "Portuguese description required".into(),
            ..Default::default()
        }],
    );
    let field = sections
        .first()
        .and_then(|section| section.fields.first())
        .ok_or("missing localized field")?;
    assert!(field.error);
    assert_eq!(field.error_message, "Portuguese description required");
    let tabs = &field
        .localized_tabs
        .as_ref()
        .ok_or("missing localized tabs")?
        .tabs;
    assert!(!tabs.first().ok_or("missing en tab")?.error);
    let pt_tab = tabs.get(1).ok_or("missing pt tab")?;
    assert!(pt_tab.error);
    assert_eq!(pt_tab.errors.len(), 1);
    Ok(())
}
fn authoring(widget: &str) -> Result<Arc<LocalizedTabsAuthoringProps>, String> {
    Ok(Arc::new(new_localized_tabs_authoring_props(
        &request("/")?,
        LocalizedTabsAuthoringOptions {
            scope: "primary".into(),
            widget_key: widget.into(),
            stream_url: "/fr/translate".into(),
            checkbox_name: format!("auto_translate_{widget}"),
            checkbox_checked: true,
            translation_available: true,
            ..Default::default()
        },
    )))
}
fn tabs(widget: &str, field: &str) -> Result<LocalizedTabsProps, String> {
    Ok(LocalizedTabsProps {
        default_value: "en".into(),
        authoring: Some(authoring(widget)?),
        tabs: vec![
            LocalizedTab {
                value: "en".into(),
                field_key: field.into(),
                field_value: "English".into(),
                required: true,
                ..Default::default()
            },
            LocalizedTab {
                value: "fr".into(),
                field_key: field.into(),
                required: true,
                ..Default::default()
            },
        ],
        ..Default::default()
    })
}
#[test]
fn authoring_widgets_merge_scoped_signals_without_submit_capture() -> Result<(), String> {
    let props = vec![
        tabs("primary_summary", "description")?,
        tabs("primary_body", "content")?,
    ];
    let attrs = localized_authoring_form_attributes_for_widgets(
        &props,
        [("id".into(), "content-form".into())].into(),
    );
    assert_eq!(attrs.get("id").map(String::as_str), Some("content-form"));
    for key in [
        "data-localized-authoring",
        "data-on:input__capture",
        "data-on:change__capture",
        "data-submit-blocked-text",
        "data-submit-translating-text",
    ] {
        assert!(attrs.contains_key(key), "{key}");
    }
    assert!(!attrs.contains_key("data-on:submit__capture"));
    let signals = attrs.get("data-signals").ok_or("missing data-signals")?;
    for marker in [
        "locautotranslate_primary_summary",
        "locautotranslate_primary_body",
        "loc_has_en_primary_summary",
        "loc_has_en_primary_body",
        "locActiveTranslationWidget",
    ] {
        assert!(signals.contains(marker), "{marker}");
    }
    let aria_busy = attrs
        .get("data-attr:aria-busy")
        .ok_or("missing data-attr:aria-busy")?;
    assert!(aria_busy.contains("$loctranslating_primary_summary"));
    assert!(aria_busy.contains("$loctranslating_primary_body"));
    Ok(())
}
#[test]
fn localized_submit_guard_and_delayed_translation_retain_client_protocol() -> Result<(), String> {
    let attrs = localized_submit_control_attributes(BTreeMap::new());
    assert!(
        attrs
            .get("data-on:click")
            .is_some_and(|value| value.contains("form.reportValidity"))
    );
    assert!(!attrs.contains_key("data-class:cursor-not-allowed"));
    assert!(
        attrs
            .get("data-attr:data-state")
            .is_some_and(|value| value.contains("$locSubmitBlocked"))
    );
    assert!(
        attrs
            .get("data-attr:disabled")
            .is_some_and(|value| value.contains("$locSubmitBlocked"))
    );
    let html = render_html(&localized_tabs(
        &request("/")?,
        None,
        &tabs("document_summary", "description")?,
    ))?;
    for marker in [
        "data-on:click__delay.1ms=",
        "locActiveTranslationWidget",
        "document_summary",
        "auto_translate_document_summary-en",
        "auto_translate_document_summary-fr",
        "<ui-tabs ",
        "<ui-tabs-list ",
        "<ui-tabs-tab ",
        "<ui-tabs-panel ",
        "<ui-field ",
        "<ui-checkbox ",
        "<ui-button>",
        "keep-mounted",
        "data-cms-part=\"localized-widget\"",
        "data-cms-part=\"localized-tabs\"",
        "data-cms-part=\"localized-tabs-list\"",
        "data-cms-part=\"localized-tab-trigger\"",
        "data-cms-part=\"localized-tab-panel\"",
        "data-cms-part=\"localized-auto-translate-field\"",
        "data-cms-part=\"localized-auto-translate-checkbox\"",
        "data-cms-part=\"localized-translate-action\"",
        "data-cms-part=\"localized-translation-transport\"",
    ] {
        assert!(html.contains(marker), "missing {marker}: {html}");
    }
    assert_unstyled_markup(&html);
    let alerts = render_html(&localized_live_submit_alerts(&request("/")?, None, ""))?;
    for marker in [
        "data-cms-part=\"alert\"",
        "data-localized-submit-blocked-alert=\"true\"",
        "data-localized-submit-error=\"true\"",
        "hidden",
    ] {
        assert!(alerts.contains(marker), "missing {marker}: {alerts}");
    }
    assert_unstyled_markup(&alerts);
    Ok(())
}
#[test]
fn runtime_builds_authoring_and_media_mounts_in_localized_props() -> Result<(), String> {
    let props = new_localized_tabs_props(
        &request("/")?,
        LocalizedTabsPropsOptions {
            runtime: LocalizedTabsRuntime {
                default_value: "pt".into(),
                authoring_stream_url: "/translate".into(),
                media_shortcode_base_url: "/shortcodes".into(),
                ..Default::default()
            },
            authoring: Some(LocalizedTabsAuthoringConfig {
                scope: "primary".into(),
                widget_key: "primary_content".into(),
                checkbox_name: "auto_translate_primary".into(),
                checkbox_checked: true,
                translation_available: true,
                ..Default::default()
            }),
            media_tools: Some(LocalizedTabsMediaToolsConfig {
                field_key: "content".into(),
                manager: Some(Arc::new(MediaAttachmentManagerProps {
                    scope: "primary".into(),
                    mounts: MediaSurfaceMounts {
                        section_id: "attachments".into(),
                        owner_form_id: "content-form".into(),
                        shortcode_root_id: "shortcode-root".into(),
                        shortcode_dialog_id: "shortcode-dialog".into(),
                        ..Default::default()
                    },
                    ..Default::default()
                })),
                ..Default::default()
            }),
            tabs: vec![LocalizedTab {
                value: "pt".into(),
                ..Default::default()
            }],
            ..Default::default()
        },
    )
    .map_err(|error| error.to_string())?;
    assert_eq!(props.default_value, "pt");
    let authoring = props.authoring.as_ref().ok_or("missing authoring props")?;
    assert_eq!(authoring.stream_url, "/translate");
    assert!(authoring.checkbox_checked);
    let tools = props.media_tools.as_ref().ok_or("missing media tools")?;
    assert_eq!(tools.open_url, "/shortcodes");
    assert_eq!(tools.owner_form_id.as_bytes(), b"content-form");
    Ok(())
}
#[test]
fn explicit_submit_action_precedes_status_and_fallback() -> Result<(), String> {
    use effect_cms::resourcepages::requested_content_status;
    use effect_server::ByteFormData;
    for (action, status, fallback, want) in [
        ("save-draft", "published", "published", "draft"),
        ("publish", "draft", "draft", "published"),
        ("", "published", "draft", "published"),
        ("", "unknown", "published", "published"),
        ("", "", "other", "draft"),
    ] {
        let form = ByteFormData {
            values: [
                (b"submit_action".to_vec(), vec![action.as_bytes().to_vec()]),
                (b"status".to_vec(), vec![status.as_bytes().to_vec()]),
            ]
            .into(),
        };
        assert_eq!(
            success(
                requested_content_status::<(), ()>(
                    None,
                    fallback,
                    Some(Arc::new(form)),
                    form_policy()
                ),
                Arc::new(())
            )?,
            want
        );
    }
    Ok(())
}
#[test]
fn publication_actions_suppress_generic_save_and_non_submit_actions() {
    let props = effect_cms::resourcepages::resource_form_action_props(
        &[
            "update",
            "draft",
            "publish",
            "translate",
            "attach",
            "delete",
        ]
        .map(|a| SubmitActionVM {
            action: ResourceAction::new(a),
            label: a.into(),
        }),
    );
    assert_eq!(
        props.iter().map(|a| a.value.as_str()).collect::<Vec<_>>(),
        vec!["save-draft", "publish"]
    );
    assert!(props.iter().all(|a| a.name == "submit_action"));
}
#[test]
fn slug_select_failure_observes_current_invalid_error_and_parent_loader() -> Result<(), String> {
    let invalid = Arc::new(std::sync::Mutex::new("original"));
    let selected = invalid.clone();
    let input = CommandInput {
        detail_query: effect_cms::queries::ResourceDetailQuery {
            slug: " entry ".into(),
            parent: " parent ".into(),
            ..Default::default()
        },
        ..Default::default()
    };
    let req = request("/")?;
    let result = resolve_slug_update_target(
        &req,
        Some(&input),
        Some(&|_, slug| {
            assert_eq!(slug, b"entry");
            Ok(vec![1])
        }),
        Some(&move |_: &[i32]| {
            *selected.lock().unwrap_or_else(PoisonError::into_inner) = "changed";
            None
        }),
        &|| *invalid.lock().unwrap_or_else(PoisonError::into_inner),
    );
    assert_eq!(result, Err("changed"));
    let result = resolve_parent_slug_update_target(
        &req,
        Some(&input),
        Some(&|_, parent, slug| {
            assert_eq!((parent, slug), (b"parent".as_slice(), b"entry".as_slice()));
            Ok::<_, &str>(vec![7])
        }),
        Some(&|rows: &[i32]| rows.first().copied()),
        &|| "invalid",
    );
    assert_eq!(result, Ok((vec![7], 7)));
    Ok(())
}
#[test]
fn draft_render_state_parses_once_then_projects_row_drafts_media_and_extra() -> Result<(), String> {
    let registry = Arc::new(new_definition_registry([ResourceDefinition {
        kind: ResourceKind::new("sample"),
        ..Default::default()
    }]));
    let queries = effect_cms::queries::new_query_service(
        registry,
        effect_cms::queries::Options {
            default_page_size: nz(20),
            max_filter_values: None,
            max_query_segments: None,
            parse_named_page: None,
            request_language: None,
            detail_params: effect_cms::queries::CanonicalRouteParams::default(),
        },
    );
    let calls = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let count = calls.clone();
    let native = http::Request::builder()
        .method("POST")
        .uri("/sample")
        .header("content-type", "application/x-www-form-urlencoded")
        .body(effect_server::native::axum::body::Body::from(
            "title=Draft+title",
        ))
        .map_err(|error| error.to_string())?;
    let cancel = effect::Cancellation::try_new().map_err(|error| error.to_string())?;
    let req =
        effect_server::Request::from_native(native, cancel).map_err(|error| error.to_string())?;
    let policy = form_policy();
    let options = ResourceDraftRenderStateOptions {
        queries,
        kind: ResourceKind::new("sample"),
        is_edit: true,
        fallback: "fallback-row".to_owned(),
        form_policy: effect_cms::validation::ActionFormPolicy {
            urlencoded: policy.urlencoded,
            query_segments: policy.query_segments,
            body_segments: policy.body_segments,
        },
        build: Some(Arc::new(
            move |_, input: &mut CommandInput, fallback: String| {
                count.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                assert_eq!(input.action.as_str(), "update");
                assert_eq!(fallback, "fallback-row");
                input
                    .form_values
                    .get(&effect_cms::commands::InputBytes::from("title"))
                    .cloned()
                    .ok_or_else(|| "missing title".to_owned())
            },
        )),
        row: Some(Arc::new(
            |title: &effect_cms::commands::InputBytes, fallback| {
                format!("{fallback}:{}", String::from_utf8_lossy(title.as_bytes()))
            },
        )),
        drafts: Some(Arc::new(|_| vec!["en".to_owned(), "fr".to_owned()])),
        media: Some(Arc::new(|_| {
            vec![MediaAttachmentFormItem {
                asset_id: "media-1".into(),
                ..Default::default()
            }]
        })),
        extra: Some(Arc::new(|_| "resolved".to_owned())),
        zero_extra: String::new(),
    };
    let program = build_resource_draft_render_state::<_, _, _, _, _, ()>(&req, options, || {
        "invalid".to_owned()
    });
    assert_eq!(calls.load(std::sync::atomic::Ordering::SeqCst), 0);
    let state = success(program, Arc::new(()))?;
    assert_eq!(calls.load(std::sync::atomic::Ordering::SeqCst), 1);
    assert!(state.is_edit);
    assert_eq!(state.row, "fallback-row:Draft title");
    assert_eq!(state.drafts, vec!["en", "fr"]);
    assert_eq!(
        state
            .attachments
            .first()
            .ok_or("missing attachment")?
            .asset_id
            .as_bytes(),
        b"media-1"
    );
    assert_eq!(state.extra, "resolved");
    Ok(())
}
#[test]
fn localized_content_tabs_keep_normalized_names_labels_and_format_helper() -> Result<(), String> {
    let runtime = LocalizedTabsRuntime {
        default_value: "en".into(),
        normalize_language: Some(Arc::new(|lang| {
            lang.split('-').next().unwrap_or_default().to_owned()
        })),
        language_name: Some(Arc::new(|_, lang| {
            if lang == "fr" { "Francais" } else { "English" }.into()
        })),
        ..Default::default()
    };
    let tabs = build_localized_content_tab_set(
        &request("/")?,
        &[effect_cms::localization::LocalizedContentDraft {
            lang: "fr-CA".into(),
            content: "Bonjour".into(),
            content_format: "org".into(),
            required: true,
            ..Default::default()
        }],
        &LocalizedContentTabSetOptions {
            text: LocalizedTextTabSetOptions {
                runtime,
                field_key: "content".into(),
                widget_key: "primary_content".into(),
                rows: 12,
                tab_label: language_name_tab_label(),
                field_label: language_name_tab_label(),
                ..Default::default()
            },
            format_field_key: "content_format".into(),
            format_select: Some(LocalizedFormatSelectConfig {
                label_key: "format.label".into(),
                help_text_key: "format.help".into(),
                options: vec![
                    LocalizedFormatOptionDefinition {
                        value: "markdown".into(),
                        label_key: "format.markdown".into(),
                    },
                    LocalizedFormatOptionDefinition {
                        value: "org".into(),
                        label_key: "format.org".into(),
                    },
                ],
            }),
            ..Default::default()
        },
    );
    assert_eq!(tabs.len(), 1);
    let first = tabs.first().ok_or("missing localized tab")?;
    assert_eq!(first.value, "fr");
    assert_eq!(first.label, "Francais");
    assert_eq!(first.field_id, "content-fr");
    assert_eq!(first.format_value, "org");
    assert!(first.required && first.has_content);
    let panel_html = render_html(first.panel.as_ref().ok_or("missing localized panel")?)?;
    for marker in [
        "<ui-field ",
        "<ui-textarea>",
        "data-cms-part=\"localized-textarea-panel\"",
        "data-cms-part=\"localized-editor-field\"",
        "data-cms-part=\"localized-editor-textarea\"",
        "id=\"content-fr\"",
        "rows=\"12\"",
        "Bonjour",
    ] {
        assert!(panel_html.contains(marker), "missing {marker}: {panel_html}");
    }
    assert_unstyled_markup(&panel_html);
    let format_html = render_html(
        first
            .after_helpers
            .as_ref()
            .ok_or("missing localized format helper")?,
    )?;
    for marker in [
        "<ui-field ",
        "<ui-select ",
        "<ui-select-item ",
        "data-cms-part=\"localized-format-panel\"",
        "data-cms-part=\"localized-format-field\"",
        "data-cms-part=\"localized-format-select\"",
        "default-value=\"org\"",
        "value=\"markdown\"",
        "value=\"org\"",
    ] {
        assert!(
            format_html.contains(marker),
            "missing {marker}: {format_html}"
        );
    }
    assert_unstyled_markup(&format_html);
    Ok(())
}
fn target_relation_lookup()
-> Result<(ResourceRelationDescriptor, q::RelationLookupOutcome<std::fmt::Error>), String> {
    let relation = ResourceRelationDefinition {
        name: "target".into(),
        target: ResourceKind::new("target"),
        cardinality: "many_to_one".into(),
        keys: vec![ResourceRelationKeyDefinition {
            source: ResourceFieldKey::new("target_id"),
            target: ResourceFieldKey::new("id"),
            r#type: "string".into(),
        }],
        operations: vec!["select".into(), "delete_related".into()],
        ..Default::default()
    };
    let descriptor = new_resource_relation_descriptor(ResourceKind::new("source"), relation.clone())
        .map_err(|error| error.to_string())?;
    let key = q::new_relation_string_key(ResourceFieldKey::new("id"), "target-1")
        .map_err(|error| error.to_string())?;
    let selection = q::new_relation_selection(&descriptor, "", vec![key])
        .map_err(|error| error.to_string())?;
    let record = q::new_relation_lookup_record(
        selection.clone(),
        "Primary target".into(),
        "/targets/1".into(),
    )
    .map_err(|error| error.to_string())?;
    let binding = q::new_relation_lookup_binding::<std::fmt::Error, ()>(
        ResourceKind::new("source"),
        "target",
        Arc::new(|_| effect_sync! { body: || () }),
        Arc::new(move |query| {
            let query = query.clone();
            let record = record.clone();
            effect_try_sync! {
                body: move || {
                    q::observe_relation_lookup(
                        &query,
                        vec![record.clone()],
                        vec![record.clone()],
                        vec![],
                        1,
                        query.revision(),
                    )
                    .map_err(|_| std::fmt::Error)
                },
            }
        }),
    )
    .map_err(|error| error.to_string())?;
    let registry: Arc<dyn Registry + Send + Sync> =
        Arc::new(new_definition_registry([ResourceDefinition {
            kind: ResourceKind::new("source"),
            relations: vec![relation],
            ..Default::default()
        }]));
    let service = q::new_relation_lookup_service(
        registry,
        binding,
        q::RelationLookupOptions {
            default_page_size: 10,
            ..Default::default()
        },
    )
    .map_err(|error| error.to_string())?;
    let outcome = success(
        service.lookup(q::RelationLookupInput {
            request: Some(request("/source")?),
            source: ResourceKind::new("source"),
            relation: "target".into(),
            mode: q::RelationLookupMode::new(q::RELATION_LOOKUP_CHOICES),
            selected: vec![selection],
            ..Default::default()
        }),
        Arc::new(()),
    )?
    .ok_or("missing relation lookup outcome")?;
    Ok((descriptor, outcome))
}
fn prepare_target_relation_state() -> Result<RelationFormState, String> {
    let (descriptor, outcome) = target_relation_lookup()?;
    prepare_relation_form(RelationFormInput {
        rejected_selections: Vec::new(),
        encode_selection: None,
        descriptor,
        lookup: Some(outcome),
        id: "target_relation".into(),
        name: "target_id".into(),
        labels: RelationFormLabels {
            label: "Target".into(),
            help: "Choose a target".into(),
            empty: "No targets".into(),
            unavailable: "Unavailable".into(),
            required: "Required".into(),
            choose: "Select target".into(),
            status: "1 available".into(),
            ..Default::default()
        },
        rows: Vec::new(),
        issues: Vec::new(),
        actions: vec![
            RelationFormActionInput {
                operation: "select".into(),
                name: "relation_action".into(),
                value: "select".into(),
                label: "Apply".into(),
            },
            RelationFormActionInput {
                operation: "delete_related".into(),
                name: "relation_action".into(),
                value: "delete".into(),
                label: "Delete target".into(),
            },
        ],
        search_attributes: BTreeMap::new(),
        search_action_attributes: BTreeMap::new(),
        previous_attributes: BTreeMap::new(),
        next_attributes: BTreeMap::new(),
        searchable: false,
        previous_href: String::new(),
        next_href: String::new(),
        previous_label: String::new(),
        next_label: String::new(),
        render_row: None,
    })
    .map_err(|error| error.to_string())
}
#[test]
fn relation_control_renders_ui_sdk_select_and_agent_confirmed_delete_dialog() -> Result<(), String> {
    let state = prepare_target_relation_state()?;
    let html = render_html(&relation_control(&state))?;
    for marker in [
        "<ui-field-set ",
        "<ui-select ",
        "<ui-select-item ",
        "<ui-button>",
        "<ui-alert-dialog ",
        "<ui-alert-dialog-trigger>",
        "<ui-alert-dialog-content hidden>",
        "<ui-alert-dialog-close value=\"confirm\">",
        "data-agent-confirm=\"Delete target — Target\"",
        "data-cms-part=\"relation-fieldset\"",
        "data-cms-part=\"relation-control\"",
        "data-cms-part=\"relation-select\"",
        "data-cms-part=\"relation-operation\"",
        "data-cms-part=\"relation-delete-confirm\"",
        "data-cms-part=\"relation-operation-confirm\"",
    ] {
        assert!(html.contains(marker), "missing {marker}: {html}");
    }
    assert_unstyled_markup(&html);
    Ok(())
}
