//! Canonical resource list, detail, nested item, action, and pagination components.

use super::{
    render_contracts::{
        ACTION_VARIANT_DESTRUCTIVE, ACTION_VARIANT_GHOST, ACTION_VARIANT_OUTLINE,
        ACTION_VARIANT_PRIMARY, ResourcePageShellOptions, ResourceRenderContext,
        ResourceSectionContainerID,
    },
    render_helpers::{
        non_empty, resource_delete_button_attrs, resource_field_display_value, resource_first_href,
        resource_list_has_items, resource_list_section_layout, resource_nested_item_depth_state,
        text, with_shared,
    },
};
use crate::{
    definitions::ResourceKind,
    rendering::{
        ListPageLinkVM, ListPaginationVM, RESOURCE_ITEM_ACTION_KIND_DELETE, ResourceDetailPageVM,
        ResourceDetailSectionVM, ResourceFilterOptionVM, ResourceListItemVM, ResourceListPageVM,
        ResourceListSectionVM, ResourceMetaVM, resource_has_detail_content,
    },
};
use effect_html::ui_sdk::{
    UiAlertDialog, UiButton, UiInput, UiInputClear, UiInputGroup, UiLinkButton, UiPagination,
    UiSeparator, UiToolbar,
};
use effect_html::{SharedHtml, html};

/// Prepared payload for rendering a CSRF-protected delete action with optional confirmation dialog.
pub(super) struct DeleteActionSpec {
    /// POST target URL for the delete mutation.
    pub action: String,
    /// Visible trigger/button label.
    pub label: String,
    /// Accessible action label differentiating row items.
    pub aria_label: String,
    /// Optional confirmation prompt; nonblank enables `<ui-alert-dialog>` with `data-agent-confirm`.
    pub confirm_message: String,
    /// Label for the dialog confirmation button.
    pub confirm_label: String,
    /// Label for the dialog cancel button.
    pub cancel_label: String,
    /// Request CSRF token value.
    pub csrf_token: String,
    /// Request CSRF hidden field name.
    pub csrf_field_name: String,
}

/// Render a CSRF-protected delete form using `<ui-alert-dialog>` when confirmation is declared,
/// or `<ui-button type="submit">` otherwise.
pub(super) fn render_delete_action_form(spec: DeleteActionSpec) -> SharedHtml {
    let has_csrf = !spec.csrf_field_name.trim().is_empty();
    let confirm_prompt = non_empty(&spec.confirm_message).map(str::to_owned);
    SharedHtml::from_node(html! {
        form method="POST" action=(spec.action) data-cms-part="delete-form" {
            @if has_csrf {
                input type="hidden" name=(spec.csrf_field_name) value=(spec.csrf_token);
            }
            @if let Some(prompt) = &confirm_prompt {
                UiAlertDialog
                    trigger-label=(spec.label.as_str())
                    trigger-aria-label=(spec.aria_label.as_str())
                    title=(spec.aria_label.as_str())
                    description=(prompt.as_str())
                    confirm-label=(spec.confirm_label.as_str())
                    confirm-prompt=(prompt.as_str())
                    cancel-label=(spec.cancel_label.as_str())
                    confirm-button-type="submit"
                    aria-label=(spec.aria_label.as_str())
                    data-cms-part="delete-confirm-dialog"
                    data-variant=(ACTION_VARIANT_DESTRUCTIVE);
            } @else {
                UiButton
                    button-type="submit"
                    aria-label=(spec.aria_label.as_str())
                    data-cms-part="delete-action"
                    data-variant=(ACTION_VARIANT_DESTRUCTIVE)
                {
                    (spec.label)
                }
            }
        }
    })
}

#[must_use]
/// Render the list toolbar, followed by its empty state or populated sections and pagination.
pub fn resource_list_page_body(
    c: ResourceRenderContext<'_>,
    p: &ResourceListPageVM,
    o: &ResourcePageShellOptions<'_>,
) -> SharedHtml {
    let toolbar = resource_list_toolbar(c, p);
    if !resource_list_has_items(p) {
        let empty = resource_list_empty_state(c);
        return SharedHtml::from_node(html! {
            (toolbar)
            (empty)
        });
    }
    let sections: Vec<SharedHtml> = p
        .sections
        .iter()
        .filter(|s| !s.items.is_empty())
        .map(|s| {
            resource_list_section_view(
                c,
                &p.kind,
                s,
                o.section_container_id.as_ref(),
                &o.csrf_token,
                &o.csrf_field_name,
            )
        })
        .collect();
    let pagination = resource_pagination(c, &p.pagination);
    SharedHtml::from_node(html! {
        (toolbar)
        @for (index, section) in sections.iter().enumerate() {
            @if index > 0 {
                UiSeparator orientation="horizontal" data-cms-part="section-divider";
            }
            (section)
        }
        (pagination)
    })
}

#[must_use]
/// Render a GET search form and selected filter links when the list declares either control.
pub fn resource_list_toolbar(c: ResourceRenderContext<'_>, p: &ResourceListPageVM) -> SharedHtml {
    let has_action = !p.toolbar.action.trim().is_empty();
    let has_options = !p.filter_state.options.is_empty();
    if !has_action && !has_options {
        return SharedHtml::empty();
    }
    let search_label = c.t("common.search");
    let filter_label = c.t("common.filter");
    let clear_label = c.t("common.clear");
    let shortcut_label = c.t("common.search_shortcut");
    let action = p.toolbar.action.clone();
    let search_key = p.toolbar.search_key.as_str().to_owned();
    let search_value = text(&p.toolbar.search_value);
    let options: Vec<ResourceFilterOptionVM> = p.filter_state.options.clone();
    SharedHtml::from_node(html! {
        UiToolbar label=(filter_label.as_str()) data-cms-part="list-toolbar" {
            @if has_action {
                form
                    method="GET"
                    action=(action)
                    role="search"
                    aria-label=(search_label)
                    data-cms-part="list-search-form"
                {
                    UiInputGroup data-cms-part="search-input-group" {
                        UiInput
                            input-type="search"
                            id="contentmgmt-search"
                            name=(search_key.as_str())
                            value=(search_value.as_str())
                            placeholder=(search_label.as_str())
                            aria-label=(search_label.as_str())
                            data-cms-part="search-input"
                            data-shortcut=(shortcut_label.as_str());
                        UiInputClear label=(clear_label.as_str());
                    }
                    UiButton
                        button-type="submit"
                        data-cms-part="search-submit"
                        data-variant=(ACTION_VARIANT_OUTLINE)
                    {
                        (filter_label)
                    }
                }
            }
            @if has_action && has_options {
                UiSeparator orientation="vertical" data-cms-part="toolbar-divider";
            }
            @if has_options {
                ui-toolbar-group
                    role="group"
                    aria-label=(filter_label)
                    data-cms-part="filter-group"
                {
                    @for option in &options {
                        UiLinkButton
                            href=(option.href.as_str())
                            data-cms-part="filter-chip"
                            data-variant=(if option.active { ACTION_VARIANT_PRIMARY } else { ACTION_VARIANT_OUTLINE })
                            data-state=(if option.active { "active" } else { "inactive" })
                            aria-current=[option.active.then_some("true")]
                        {
                            (option.label)
                        }
                    }
                }
            }
        }
    })
}

#[must_use]
/// Render the canonical localized empty-list heading and description.
pub fn resource_list_empty_state(c: ResourceRenderContext<'_>) -> SharedHtml {
    let title = c.t("common.empty_title");
    let description = c.t("common.empty_description");
    SharedHtml::from_node(html! {
        section data-cms-part="empty-state" data-empty="true" {
            h2 data-cms-part="empty-state-title" { (title) }
            @if !description.trim().is_empty() {
                p data-cms-part="empty-state-description" { (description) }
            }
        }
    })
}

#[must_use]
/// Render a localized back link only for a nonblank destination.
pub fn resource_back_button(c: ResourceRenderContext<'_>, href: &str) -> SharedHtml {
    let Some(target) = non_empty(href) else {
        return SharedHtml::empty();
    };
    let target = target.to_owned();
    let label = c.t("common.back");
    SharedHtml::from_node(html! {
        UiLinkButton
            href=(target.as_str())
            data-cms-part="back-link"
            data-variant=(ACTION_VARIANT_GHOST)
        {
            (label)
        }
    })
}

#[must_use]
/// Render permitted edit navigation and CSRF-protected delete submission for a detail page.
pub fn resource_detail_actions(
    c: ResourceRenderContext<'_>,
    p: &ResourceDetailPageVM,
    token: &str,
    field: &str,
) -> SharedHtml {
    if !p.can_edit {
        return SharedHtml::empty();
    }
    let edit_href = non_empty(&p.edit_href).map(str::to_owned);
    let delete_action = non_empty(&p.delete_action).map(str::to_owned);
    if edit_href.is_none() && delete_action.is_none() {
        return SharedHtml::empty();
    }
    let toolbar_label = c.t("common.actions");
    let edit_label = c.t("common.edit");
    let delete_form = delete_action.map(|action| {
        let delete_label = c.t("common.delete");
        render_delete_action_form(DeleteActionSpec {
            action,
            aria_label: delete_label.clone(),
            label: delete_label,
            confirm_message: p.delete_confirm.clone(),
            confirm_label: c.t("common.confirm"),
            cancel_label: c.t("common.cancel"),
            csrf_token: token.to_owned(),
            csrf_field_name: field.to_owned(),
        })
    });
    SharedHtml::from_node(html! {
        UiToolbar label=(toolbar_label.as_str()) data-cms-part="detail-actions" {
            @if let Some(href) = &edit_href {
                UiLinkButton
                    href=(href.as_str())
                    data-cms-part="edit-action"
                    data-variant=(ACTION_VARIANT_OUTLINE)
                {
                    (edit_label)
                }
            }
            @if let Some(form) = &delete_form {
                (form)
            }
        }
    })
}

#[must_use]
/// Render a titled collection of item cards with an optional resolved section element ID.
pub fn resource_list_section_view(
    c: ResourceRenderContext<'_>,
    kind: &ResourceKind,
    s: &ResourceListSectionVM,
    container: Option<&ResourceSectionContainerID>,
    token: &str,
    field: &str,
) -> SharedHtml {
    let id = container
        .map(|f| f(kind, &s.key))
        .filter(|value| !value.trim().is_empty());
    let key = s.key.as_str().to_owned();
    let title = s.title.clone();
    let description = s.description.clone();
    let layout = resource_list_section_layout(&s.key);
    let cards: Vec<SharedHtml> = s
        .items
        .iter()
        .map(|item| resource_list_item_card_with_actions(c, item, token, field))
        .collect();
    SharedHtml::from_node(html! {
        section data-cms-part="list-section" data-section=(key) {
            @if !title.trim().is_empty() {
                header data-cms-part="section-header" {
                    h2 data-cms-part="section-title" { (title) }
                    @if !description.trim().is_empty() {
                        p data-cms-part="section-description" { (description) }
                    }
                }
            }
            div data-cms-part="list-items" data-layout=(layout) id=[id] {
                @for card in &cards {
                    (card)
                }
            }
        }
    })
}

#[must_use]
/// Render an item card using empty CSRF field values for its optional actions.
pub fn resource_list_item_card(c: ResourceRenderContext<'_>, i: &ResourceListItemVM) -> SharedHtml {
    resource_list_item_card_with_actions(c, i, "", "")
}

/// Build CSRF-aware delete forms and link buttons for one resource list item.
fn build_list_item_actions(
    c: ResourceRenderContext<'_>,
    i: &ResourceListItemVM,
    title: &str,
    token: &str,
    field: &str,
) -> Vec<SharedHtml> {
    with_shared(i.actions.as_ref(), |actions| {
        actions
            .iter()
            .filter(|a| !a.href.trim().is_empty() && !a.label.trim().is_empty())
            .map(|a| {
                if a.kind.as_str() == RESOURCE_ITEM_ACTION_KIND_DELETE {
                    let action_token = if a.csrf_token.trim().is_empty() {
                        token
                    } else {
                        a.csrf_token.as_str()
                    };
                    render_delete_action_form(DeleteActionSpec {
                        action: a.href.clone(),
                        label: a.label.clone(),
                        aria_label: resource_action_label(&a.label, title),
                        confirm_message: a.confirm_message.clone(),
                        confirm_label: c.t("common.confirm"),
                        cancel_label: c.t("common.cancel"),
                        csrf_token: action_token.to_owned(),
                        csrf_field_name: field.to_owned(),
                    })
                } else {
                    let action_href = a.href.clone();
                    let action_label = a.label.clone();
                    let aria_label = resource_action_label(&a.label, title);
                    SharedHtml::from_node(html! {
                        UiLinkButton
                            href=(action_href.as_str())
                            aria-label=(aria_label.as_str())
                            data-cms-part="item-action"
                            data-variant=(ACTION_VARIANT_GHOST)
                        {
                            (action_label)
                        }
                    })
                }
            })
            .collect()
    })
}

#[must_use]
/// Render item image, title, status, summary, metadata, and CSRF-aware row actions.
pub fn resource_list_item_card_with_actions(
    c: ResourceRenderContext<'_>,
    i: &ResourceListItemVM,
    token: &str,
    field: &str,
) -> SharedHtml {
    let key = non_empty(&i.key).map(str::to_owned);
    let href = resource_first_href(i);
    let title = text(&i.title);
    let summary = text(&i.summary);
    let image = text(&i.image_url);
    let status = i.status.clone();
    let meta: Vec<ResourceMetaVM> = with_shared(i.meta.as_ref(), <[ResourceMetaVM]>::to_vec);
    let primary_action = if !i.action_href.trim().is_empty() && !i.action_label.trim().is_empty() {
        Some((i.action_href.clone(), i.action_label.clone()))
    } else {
        None
    };
    let row_actions = build_list_item_actions(c, i, &title, token, field);
    SharedHtml::from_node(html! {
        article data-cms-part="list-item" data-item-key=[key] {
            @if !image.trim().is_empty() {
                figure data-cms-part="list-item-media" {
                    img src=(image) alt=(title);
                }
            }
            div data-cms-part="list-item-body" {
                header data-cms-part="list-item-header" {
                    h3 data-cms-part="list-item-title" {
                        @if !href.is_empty() {
                            a href=(href) { (title) }
                        } @else {
                            (title)
                        }
                    }
                    @if !status.trim().is_empty() {
                        span data-cms-part="badge" data-variant=(ACTION_VARIANT_OUTLINE) {
                            (status)
                        }
                    }
                }
                @if !summary.trim().is_empty() {
                    p data-cms-part="list-item-summary" { (summary) }
                }
                @if !meta.is_empty() {
                    dl data-cms-part="list-item-meta" {
                        @for m in &meta {
                            div data-cms-part="meta-row" {
                                dt data-cms-part="meta-label" { (m.label) }
                                dd data-cms-part="meta-value" {
                                    @if let Some(component) = &m.component {
                                        (component)
                                    } @else if !m.href.trim().is_empty() {
                                        a href=(m.href) { (m.value) }
                                    } @else {
                                        (m.value)
                                    }
                                }
                            }
                        }
                    }
                }
                @if let Some((action_href, action_label)) = &primary_action {
                    div data-cms-part="list-item-primary-action" {
                        UiLinkButton
                            href=(action_href.as_str())
                            data-cms-part="item-primary-action"
                            data-variant=(ACTION_VARIANT_GHOST)
                        {
                            (action_label)
                        }
                    }
                }
                @if !row_actions.is_empty() {
                    div data-cms-part="list-item-actions" {
                        @for action in &row_actions {
                            (action)
                        }
                    }
                }
            }
        }
    })
}

#[must_use]
/// Render detail sections that contain fields, body content, or nested items.
pub fn resource_detail_page_body(
    c: ResourceRenderContext<'_>,
    p: &ResourceDetailPageVM,
) -> SharedHtml {
    let sections: Vec<SharedHtml> = p
        .sections
        .iter()
        .filter(|s| resource_has_detail_content(s))
        .map(|s| resource_detail_section_view(c, s))
        .collect();
    SharedHtml::from_node(html! {
        @for (index, section) in sections.iter().enumerate() {
            @if index > 0 {
                UiSeparator orientation="horizontal" data-cms-part="section-divider";
            }
            (section)
        }
    })
}

#[must_use]
/// Render fields, an explicitly trusted HTML or plain-text body, and nested item content.
pub fn resource_detail_section_view(
    c: ResourceRenderContext<'_>,
    s: &ResourceDetailSectionVM,
) -> SharedHtml {
    let key = s.key.as_str().to_owned();
    let title = s.title.clone();
    let description = s.description.clone();
    let fields: Vec<(String, String)> = s
        .fields
        .iter()
        .map(|f| (f.label.clone(), resource_field_display_value(f)))
        .collect();
    let html_body = (s.body_is_html && !s.body.trim().is_empty())
        .then(|| SharedHtml::from_trusted_owned(s.body.clone()));
    let text_body = (!s.body_is_html && !s.body.trim().is_empty()).then(|| s.body.clone());
    let items: Vec<SharedHtml> = s
        .items
        .iter()
        .map(|item| resource_nested_item(c, item, 0))
        .collect();
    SharedHtml::from_node(html! {
        section data-cms-part="detail-section" data-section=(key) {
            @if !title.trim().is_empty() {
                header data-cms-part="section-header" {
                    h2 data-cms-part="section-title" { (title) }
                    @if !description.trim().is_empty() {
                        p data-cms-part="section-description" { (description) }
                    }
                }
            }
            @if !fields.is_empty() {
                dl data-cms-part="detail-fields" {
                    @for (label, value) in &fields {
                        div data-cms-part="detail-field" {
                            dt data-cms-part="field-label" { (label) }
                            dd data-cms-part="field-value" { (value) }
                        }
                    }
                }
            }
            @if let Some(trusted) = &html_body {
                div data-cms-part="detail-body" data-format="html" { (trusted) }
            } @else if let Some(plain) = &text_body {
                div data-cms-part="detail-body" data-format="text" { (plain) }
            }
            @if !items.is_empty() {
                div data-cms-part="detail-items" {
                    @for item in &items {
                        (item)
                    }
                }
            }
        }
    })
}

#[must_use]
/// Render a resource item and descendants with semantic nesting depth state.
pub fn resource_nested_item(
    _c: ResourceRenderContext<'_>,
    i: &ResourceListItemVM,
    depth: i64,
) -> SharedHtml {
    render_nested_item(i, depth)
}

/// Recursively render item titles, metadata, summaries, actions, and nested child lists.
fn render_nested_item(i: &ResourceListItemVM, depth: i64) -> SharedHtml {
    let state = resource_nested_item_depth_state(depth);
    let title = text(&i.title);
    let summary = text(&i.summary);
    let meta: Vec<ResourceMetaVM> = with_shared(i.meta.as_ref(), <[ResourceMetaVM]>::to_vec);
    let action = if !i.action_href.trim().is_empty() && !i.action_label.trim().is_empty() {
        Some((i.action_href.clone(), i.action_label.clone()))
    } else {
        None
    };
    let next_depth = depth.saturating_add(1);
    let children: Vec<SharedHtml> = with_shared(i.children.as_ref(), |items| {
        items
            .iter()
            .map(|child| render_nested_item(child, next_depth))
            .collect()
    });
    SharedHtml::from_node(html! {
        article data-cms-part="nested-item" data-depth=(depth) data-state=(state) {
            div data-cms-part="nested-item-card" {
                header data-cms-part="nested-item-header" {
                    div data-cms-part="nested-item-heading" {
                        p data-cms-part="nested-item-title" { (title) }
                        @if !meta.is_empty() {
                            ul data-cms-part="nested-item-meta" {
                                @for m in &meta {
                                    li data-cms-part="meta-item" {
                                        @if let Some(component) = &m.component {
                                            (component)
                                        } @else {
                                            (m.value)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    @if let Some((action_href, action_label)) = &action {
                        UiLinkButton
                            href=(action_href.as_str())
                            data-cms-part="nested-item-action"
                            data-variant=(ACTION_VARIANT_GHOST)
                        {
                            (action_label)
                        }
                    }
                }
                @if !summary.trim().is_empty() {
                    p data-cms-part="nested-item-summary" { (summary) }
                }
            }
            @if !children.is_empty() {
                div data-cms-part="nested-item-children" {
                    @for child in &children {
                        (child)
                    }
                }
            }
        }
    })
}

#[must_use]
/// Render available previous, numbered, and next links inside `<ui-pagination>` when multiple pages exist.
pub fn resource_pagination(c: ResourceRenderContext<'_>, p: &ListPaginationVM) -> SharedHtml {
    if p.total_pages <= 1 {
        return SharedHtml::empty();
    }
    let pagination_label = c.t("common.pagination.label");
    let prev_label = c.t("common.pagination.previous");
    let next_label = c.t("common.pagination.next");
    let total_pages = p.total_pages;
    let current_page = p.page;
    let prev_href = (p.has_prev && !p.prev_href.trim().is_empty()).then(|| p.prev_href.clone());
    let next_href = (p.has_next && !p.next_href.trim().is_empty()).then(|| p.next_href.clone());
    let links: Vec<ListPageLinkVM> = with_shared(p.links.as_ref(), <[ListPageLinkVM]>::to_vec);
    SharedHtml::from_node(html! {
        UiPagination
            label=(pagination_label.as_str())
            count=(total_pages)
            page=(current_page)
            data-cms-part="pagination"
            data-smooth-preserve-scroll="true"
        {
            @if let Some(href) = &prev_href {
                ui-pagination-item {
                    ui-pagination-previous {
                        a href=(href) { (prev_label) }
                    }
                }
            }
            @for link in &links {
                ui-pagination-item {
                    ui-pagination-link
                        page=(link.page)
                        data-state=(if link.current { "current" } else { "idle" })
                    {
                        @if link.current {
                            a href=(link.href) aria-current="page" { @display(link.page) }
                        } @else {
                            a href=(link.href) { @display(link.page) }
                        }
                    }
                }
            }
            @if let Some(href) = &next_href {
                ui-pagination-item {
                    ui-pagination-next {
                        a href=(href) { (next_label) }
                    }
                }
            }
        }
    })
}

#[must_use]
/// Append a nonblank row title to the action label for accessible differentiation.
pub fn resource_action_label(label: &str, title: &str) -> String {
    if title.trim().is_empty() {
        label.into()
    } else {
        format!("{label}: {title}")
    }
}

#[must_use]
/// Combine optional delete confirmation with an action label including the row title.
pub fn resource_delete_action_attributes(
    confirm: &str,
    label: &str,
    title: &str,
) -> std::collections::BTreeMap<String, String> {
    let mut attrs = resource_delete_button_attrs(confirm);
    attrs.insert("aria-label".into(), resource_action_label(label, title));
    attrs
}
