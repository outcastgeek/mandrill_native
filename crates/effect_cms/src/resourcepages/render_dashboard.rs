//! Canonical resource dashboard and media workbench `effect_html` components.

use super::{
    render_contracts::{
        ACTION_VARIANT_GHOST, ACTION_VARIANT_OUTLINE, ACTION_VARIANT_PRIMARY,
        ResourcePageShellOptions, ResourceRenderContext,
    },
    render_helpers::{
        non_empty, resource_dashboard_action_variant, resource_dashboard_section_has_content,
        resource_first_href, text, with_shared,
    },
    render_list::{
        DeleteActionSpec, render_delete_action_form, resource_action_label, resource_pagination,
    },
};
use crate::{
    dashboards::{
        ContentDashboardPageVM, DASHBOARD_STAT_ICON_CALENDAR, DASHBOARD_STAT_ICON_CHECK,
        DASHBOARD_STAT_ICON_COMMENT, DASHBOARD_STAT_ICON_DRAFT, DASHBOARD_STAT_ICON_MEDIA,
        DASHBOARD_STAT_ICON_SETTINGS, DashboardActionVM, DashboardFilterChipVM,
        DashboardPaginationVM, DashboardRowActionVM, DashboardRowBadgeVM, DashboardRowVM,
        DashboardSearchVM, DashboardStatIcon, DashboardStatVM, ResourceDashboardMetricVM,
        ResourceDashboardPageVM, ResourceDashboardSectionVM, dashboard_search_aria_label,
        dashboard_search_enabled, dashboard_search_name, dashboard_search_placeholder,
        dashboard_search_shortcut_label,
    },
    definitions::DASHBOARD_ACTION_LOCATION_HEADER,
    rendering::{
        RESOURCE_ITEM_ACTION_KIND_DELETE, RESOURCE_ITEM_ACTION_KIND_EXTERNAL_LINK,
        ResourceItemActionKind, ResourceListItemVM, ResourceMetaVM,
    },
};
use effect_html::ui_sdk::{
    UiInput, UiInputClear, UiInputGroup, UiLinkButton, UiPagination, UiSeparator, UiToolbar,
};
use effect_html::{SharedHtml, html};

#[must_use]
/// Render an enabled dashboard search destination as a labelled GET form with `<ui-input-group>`.
pub fn resource_dashboard_search_form(
    c: ResourceRenderContext<'_>,
    search: &DashboardSearchVM,
) -> SharedHtml {
    if !dashboard_search_enabled(search) {
        return SharedHtml::empty();
    }
    let search_label = c.t("common.search");
    let clear_label = c.t("common.clear");
    let aria_label = dashboard_search_aria_label(search, &search_label);
    let placeholder = dashboard_search_placeholder(search, &search_label);
    let shortcut_label = dashboard_search_shortcut_label(search, &c.t("common.search_shortcut"));
    let action = search.action.clone();
    let id = non_empty(&search.id).map(str::to_owned);
    let name = dashboard_search_name(search);
    let value = text(&search.value);
    SharedHtml::from_node(html! {
        form
            method="GET"
            action=(action)
            role="search"
            aria-label=(aria_label)
            data-cms-part="dashboard-search-form"
        {
            UiInputGroup data-cms-part="search-input-group" {
                UiInput
                    input-type="search"
                    id=[id]
                    name=(name.as_str())
                    value=(value.as_str())
                    placeholder=(placeholder.as_str())
                    aria-label=(aria_label.as_str())
                    data-cms-part="search-input"
                    data-shortcut=(shortcut_label.as_str());
                UiInputClear label=(clear_label.as_str());
            }
        }
    })
}

/// Render the media workbench primary panel body (empty state or rows with pagination).
fn media_dashboard_workbench_body(
    c: ResourceRenderContext<'_>,
    p: &ContentDashboardPageVM,
    token: &str,
    field: &str,
) -> Result<SharedHtml, crate::media::MediaError> {
    with_shared(p.primary_section.rows.as_ref(), |rows| {
        if rows.is_empty() {
            let empty_title = p.primary_section.empty_title.clone();
            let empty_description = p.primary_section.empty_description.clone();
            Ok(SharedHtml::from_node(html! {
                section data-cms-part="empty-state" data-empty="true" {
                    h2 data-cms-part="empty-state-title" { (empty_title) }
                    @if !empty_description.trim().is_empty() {
                        p data-cms-part="empty-state-description" { (empty_description) }
                    }
                }
            }))
        } else {
            let rendered_rows: Vec<SharedHtml> = rows
                .iter()
                .map(|row| media_dashboard_workbench_row(c, row, token, field))
                .collect();
            let pagination = media_dashboard_pagination(c, &p.primary_section.pagination)?;
            Ok(SharedHtml::from_node(html! {
                div data-cms-part="result-list" {
                    @for row in &rendered_rows {
                        (row)
                    }
                }
                (pagination)
            }))
        }
    })
}

/// Render media search, count/filter chips, and recent rows with pagination or the configured empty state.
///
/// # Errors
/// Returns [`crate::media::MediaError`] when pagination targets contain an invalid or overflowing page number.
pub fn media_dashboard_workbench(
    c: ResourceRenderContext<'_>,
    p: &ContentDashboardPageVM,
    token: &str,
    field: &str,
) -> Result<SharedHtml, crate::media::MediaError> {
    let panel_body = media_dashboard_workbench_body(c, p, token, field)?;
    let search_form = resource_dashboard_search_form(c, &p.search);
    let stats: Vec<SharedHtml> = with_shared(p.stats.as_ref(), |items| {
        items.iter().map(media_dashboard_stat_chip).collect()
    });
    let filters: Vec<SharedHtml> = with_shared(p.filters.as_ref(), |items| {
        items.iter().map(media_dashboard_filter_chip).collect()
    });
    let toolbar_label = c.t("common.filter");
    let panel_title = p.primary_section.title.clone();
    let panel_description = media_dashboard_result_description(c, &p.search);
    Ok(SharedHtml::from_node(html! {
        div data-cms-part="media-dashboard-workbench" {
            UiToolbar label=(toolbar_label.as_str()) data-cms-part="dashboard-toolbar" {
                div data-cms-part="toolbar-primary" {
                    (search_form)
                    @if !stats.is_empty() {
                        div data-cms-part="stat-group" {
                            @for stat in &stats {
                                (stat)
                            }
                        }
                    }
                }
                @if !filters.is_empty() {
                    UiSeparator orientation="horizontal" data-cms-part="toolbar-divider";
                    ui-toolbar-group
                        role="group"
                        aria-label=(toolbar_label)
                        data-cms-part="filter-group"
                    {
                        @for filter in &filters {
                            (filter)
                        }
                    }
                }
            }
            section data-cms-part="dashboard-panel" {
                @if !panel_title.trim().is_empty() || !panel_description.trim().is_empty() {
                    header data-cms-part="panel-header" {
                        @if !panel_title.trim().is_empty() {
                            h2 data-cms-part="panel-title" { (panel_title) }
                        }
                        @if !panel_description.trim().is_empty() {
                            p data-cms-part="panel-description" { (panel_description) }
                        }
                    }
                }
                (panel_body)
            }
        }
    }))
}

#[must_use]
/// Render a formatted statistic chip with a recognized optional icon.
pub fn media_dashboard_stat_chip(stat: &DashboardStatVM) -> SharedHtml {
    let key = non_empty(&stat.key).map(str::to_owned);
    let label = stat.label.clone();
    let value = stat.value.clone();
    let icon = dashboard_stat_icon_component(&stat.icon);
    SharedHtml::from_node(html! {
        article data-cms-part="stat-chip" data-stat-key=[key] {
            @if let Some(icon_node) = &icon {
                (icon_node)
            }
            dl data-cms-part="stat-details" {
                dt data-cms-part="stat-label" { (label) }
                dd data-cms-part="stat-value" { (value) }
            }
        }
    })
}

#[must_use]
/// Render a filter chip carrying its count, destination, and selected state.
pub fn media_dashboard_filter_chip(filter: &DashboardFilterChipVM) -> SharedHtml {
    let href = filter.href.clone();
    let label = filter.label.clone();
    let count = filter.count.clone();
    let active = filter.active;
    let variant = if active {
        ACTION_VARIANT_PRIMARY
    } else {
        ACTION_VARIANT_OUTLINE
    };
    let state = if active { "active" } else { "inactive" };
    SharedHtml::from_node(html! {
        UiLinkButton
            href=(href.as_str())
            data-cms-part="filter-chip"
            data-variant=(variant)
            data-state=(state)
            aria-current=[active.then_some("true")]
        {
            span data-cms-part="filter-chip-label" { (label) }
            @if !count.trim().is_empty() {
                span data-cms-part="filter-chip-count" { (count) }
            }
        }
    })
}

#[must_use]
/// Render a media result row with preview, badges, and CSRF-aware actions.
pub fn media_dashboard_workbench_row(
    c: ResourceRenderContext<'_>,
    row: &DashboardRowVM,
    token: &str,
    field: &str,
) -> SharedHtml {
    let title = row.title.clone();
    let title_href = row.title_href.clone();
    let secondary_text = row.secondary_text.clone();
    let meta_text = row.meta_text.clone();
    let preview = media_dashboard_preview(row);
    let badges = media_dashboard_badges(row);
    let actions = media_dashboard_row_actions(c, row, token, field);
    SharedHtml::from_node(html! {
        article data-cms-part="result-row" {
            (preview)
            div data-cms-part="result-row-body" {
                h3 data-cms-part="result-row-title" {
                    @if !title_href.trim().is_empty() {
                        a href=(title_href) { (title) }
                    } @else {
                        (title)
                    }
                }
                @if !secondary_text.trim().is_empty() {
                    p data-cms-part="result-row-secondary" { (secondary_text) }
                }
                @if !meta_text.trim().is_empty() {
                    p data-cms-part="result-row-meta" { (meta_text) }
                }
                (badges)
            }
            (actions)
        }
    })
}

#[must_use]
/// Render the preview URL and alternative text with a kind-derived fallback icon.
pub fn media_dashboard_preview(row: &DashboardRowVM) -> SharedHtml {
    let src = row.preview_url.clone();
    let alt = row.preview_alt.clone();
    let fallback = media_dashboard_preview_icon(&row.preview_kind);
    SharedHtml::from_node(html! {
        figure data-cms-part="preview-frame" {
            @if !src.trim().is_empty() {
                img src=(src) alt=(alt);
            } @else {
                (fallback)
            }
        }
    })
}

#[must_use]
/// Emit a semantic preview icon hook for image or document kinds.
pub fn media_dashboard_preview_icon(kind: &str) -> SharedHtml {
    let icon_name = if kind.trim() == "image" {
        "image"
    } else {
        "file-text"
    };
    SharedHtml::from_node(html! {
        span data-cms-part="preview-icon" data-icon=(icon_name) aria-hidden="true" {}
    })
}

#[must_use]
/// Render a nonblank label as a semantic badge preserving its variant.
pub fn media_dashboard_badge(b: &DashboardRowBadgeVM) -> SharedHtml {
    if b.label.trim().is_empty() {
        return SharedHtml::empty();
    }
    let label = b.label.clone();
    let variant = non_empty(&b.variant.0).unwrap_or(ACTION_VARIANT_OUTLINE).to_owned();
    SharedHtml::from_node(html! {
        span data-cms-part="badge" data-variant=(variant) { (label) }
    })
}

#[must_use]
/// Render the row's shared badge collection when it contains entries.
pub fn media_dashboard_badges(row: &DashboardRowVM) -> SharedHtml {
    let badges: Vec<SharedHtml> = with_shared(row.badges.as_ref(), |items| {
        items
            .iter()
            .filter(|b| !b.label.trim().is_empty())
            .map(media_dashboard_badge)
            .collect()
    });
    if badges.is_empty() {
        return SharedHtml::empty();
    }
    SharedHtml::from_node(html! {
        div data-cms-part="row-badges" {
            @for badge in &badges {
                (badge)
            }
        }
    })
}

#[must_use]
/// Render row actions with the row title included in accessible action labels.
pub fn media_dashboard_row_actions(
    c: ResourceRenderContext<'_>,
    row: &DashboardRowVM,
    token: &str,
    field: &str,
) -> SharedHtml {
    let actions: Vec<SharedHtml> = with_shared(row.actions.as_ref(), |items| {
        items
            .iter()
            .filter(|a| !a.href.trim().is_empty() && !a.label.trim().is_empty())
            .map(|a| media_dashboard_row_action_with_title(c, a, &row.title, token, field))
            .collect()
    });
    if actions.is_empty() {
        return SharedHtml::empty();
    }
    SharedHtml::from_node(html! {
        div data-cms-part="row-actions" {
            @for action in &actions {
                (action)
            }
        }
    })
}

#[must_use]
/// Render one row action with CSRF-protected delete submission and no title suffix.
pub fn media_dashboard_row_action(
    c: ResourceRenderContext<'_>,
    action: &DashboardRowActionVM,
    token: &str,
    field: &str,
) -> SharedHtml {
    media_dashboard_row_action_with_title(c, action, "", token, field)
}

/// Skip blank actions, render delete as a protected POST, and render other actions as labelled links.
fn media_dashboard_row_action_with_title(
    c: ResourceRenderContext<'_>,
    a: &DashboardRowActionVM,
    title: &str,
    token: &str,
    field: &str,
) -> SharedHtml {
    if a.href.trim().is_empty() || a.label.trim().is_empty() {
        return SharedHtml::empty();
    }
    if a.kind.as_str() == RESOURCE_ITEM_ACTION_KIND_DELETE {
        return render_delete_action_form(DeleteActionSpec {
            action: a.href.clone(),
            label: a.label.clone(),
            aria_label: resource_action_label(&a.label, title),
            confirm_message: a.confirm_message.clone(),
            confirm_label: c.t("common.confirm"),
            cancel_label: c.t("common.cancel"),
            csrf_token: token.to_owned(),
            csrf_field_name: field.to_owned(),
        });
    }
    let icon = media_dashboard_action_icon(&a.kind);
    let href = a.href.clone();
    let label = a.label.clone();
    let aria_label = resource_action_label(&a.label, title);
    let is_external = a.kind.as_str() == RESOURCE_ITEM_ACTION_KIND_EXTERNAL_LINK;
    SharedHtml::from_node(html! {
        UiLinkButton
            href=(href.as_str())
            target=[is_external.then_some("_blank")]
            rel=[is_external.then_some("noreferrer")]
            aria-label=(aria_label.as_str())
            data-cms-part="row-action"
            data-variant=(ACTION_VARIANT_OUTLINE)
        {
            (icon)
            span data-cms-part="action-label" { (label) }
        }
    })
}

#[must_use]
/// Emit a semantic icon hook for trash, external-link, or edit actions.
pub fn media_dashboard_action_icon(kind: &ResourceItemActionKind) -> SharedHtml {
    let icon_name = match kind.as_str() {
        RESOURCE_ITEM_ACTION_KIND_DELETE => "trash",
        RESOURCE_ITEM_ACTION_KIND_EXTERNAL_LINK => "external-link",
        _ => "edit",
    };
    SharedHtml::from_node(html! {
        span data-cms-part="action-icon" data-icon=(icon_name) aria-hidden="true" {}
    })
}

#[must_use]
/// Resolve canonical statistic icon identifiers, returning `None` for unknown identifiers.
pub fn dashboard_stat_icon_component(icon: &DashboardStatIcon) -> Option<SharedHtml> {
    let icon_name = match icon.0.as_str() {
        DASHBOARD_STAT_ICON_MEDIA => "image",
        DASHBOARD_STAT_ICON_CHECK => "check",
        DASHBOARD_STAT_ICON_DRAFT => "edit",
        DASHBOARD_STAT_ICON_CALENDAR => "calendar",
        DASHBOARD_STAT_ICON_COMMENT => "message-circle",
        DASHBOARD_STAT_ICON_SETTINGS => "settings",
        _ => return None,
    };
    Some(SharedHtml::from_node(html! {
        span data-cms-part="stat-icon" data-icon=(icon_name) aria-hidden="true" {}
    }))
}

#[must_use]
/// Format nonblank trimmed search text with the localized search label.
pub fn media_dashboard_result_description(
    c: ResourceRenderContext<'_>,
    search: &DashboardSearchVM,
) -> String {
    let value = text(search.value.trim());
    if value.is_empty() {
        String::new()
    } else {
        format!("{}: {value}", c.t("common.search"))
    }
}

/// Render previous/next page navigation inside `<ui-pagination>` only when multiple pages exist.
///
/// # Errors
/// Returns [`crate::media::MediaError`] when computing a page link receives a non-positive or overflowing page number.
pub fn media_dashboard_pagination(
    c: ResourceRenderContext<'_>,
    p: &DashboardPaginationVM,
) -> Result<SharedHtml, crate::media::MediaError> {
    if p.total_pages <= 1 {
        return Ok(SharedHtml::empty());
    }
    let prev_href = if p.current_page > 1 {
        Some(crate::media::presentation::media_dashboard_page_href(
            c.request,
            &p.base_href,
            &p.page_param,
            p.current_page - 1,
        )?)
    } else {
        None
    };
    let next_href = if p.current_page < p.total_pages {
        let next_page = p
            .current_page
            .checked_add(1)
            .ok_or(crate::media::MediaError::Overflow("dashboard next page"))?;
        Some(crate::media::presentation::media_dashboard_page_href(
            c.request,
            &p.base_href,
            &p.page_param,
            next_page,
        )?)
    } else {
        None
    };
    let aria_label = c.t_args(
        "common.pagination.page_label",
        &[p.current_page.to_string(), p.total_pages.to_string()],
    );
    let prev_label = c.t("common.pagination.previous");
    let next_label = c.t("common.pagination.next");
    let current_page = p.current_page;
    let total_pages = p.total_pages;
    Ok(SharedHtml::from_node(html! {
        UiPagination
            label=(aria_label.as_str())
            count=(total_pages)
            page=(current_page)
            data-cms-part="dashboard-pagination"
        {
            @if let Some(href) = &prev_href {
                ui-pagination-item {
                    ui-pagination-previous {
                        a href=(href) { (prev_label) }
                    }
                }
            }
            ui-pagination-item {
                span data-cms-part="pagination-status" aria-current="page" {
                    @display(current_page) " / " @display(total_pages)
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
    }))
}

#[must_use]
/// Resolve the declared action icon, inferring `"plus"` for a blank icon with a new-item destination.
pub fn dashboard_action_icon(action: &DashboardActionVM) -> SharedHtml {
    let mut icon = action.icon.trim();
    if icon.is_empty() && action.href.to_ascii_lowercase().contains("/new") {
        icon = "plus";
    }
    if icon.is_empty() {
        return SharedHtml::empty();
    }
    let icon_name = icon.to_owned();
    SharedHtml::from_node(html! {
        span data-cms-part="action-icon" data-icon=(icon_name) aria-hidden="true" {}
    })
}

#[must_use]
/// Render nonblank header actions inside `<ui-toolbar>` with primary, outline, then ghost variants.
pub fn resource_dashboard_header_actions(actions: &[DashboardActionVM]) -> SharedHtml {
    let rendered: Vec<(String, String, &'static str, SharedHtml)> = actions
        .iter()
        .filter(|a| {
            a.location.as_str() == DASHBOARD_ACTION_LOCATION_HEADER
                && !a.label.trim().is_empty()
                && !a.href.trim().is_empty()
        })
        .enumerate()
        .map(|(index, a)| {
            (
                a.href.clone(),
                a.label.clone(),
                resource_dashboard_action_variant(index),
                dashboard_action_icon(a),
            )
        })
        .collect();
    if rendered.is_empty() {
        return SharedHtml::empty();
    }
    SharedHtml::from_node(html! {
        UiToolbar label="Dashboard actions" data-cms-part="dashboard-header-actions" {
            @for (href, label, variant, icon) in &rendered {
                UiLinkButton
                    href=(href.as_str())
                    data-cms-part="dashboard-header-action"
                    data-variant=(*variant)
                {
                    (icon)
                    span data-cms-part="action-label" { (label) }
                }
            }
        }
    })
}

#[must_use]
/// Render dashboard search and only sections containing metrics, items, or actions.
pub fn resource_dashboard_page_body(
    c: ResourceRenderContext<'_>,
    p: &ResourceDashboardPageVM,
    o: &ResourcePageShellOptions<'_>,
) -> SharedHtml {
    let search = resource_dashboard_search_form(c, &p.search);
    let sections: Vec<SharedHtml> = with_shared(p.sections.as_ref(), |items| {
        items
            .iter()
            .filter(|s| resource_dashboard_section_has_content(s))
            .map(|s| {
                resource_dashboard_section_view(c, s, &o.csrf_token, &o.csrf_field_name)
            })
            .collect()
    });
    SharedHtml::from_node(html! {
        (search)
        @for (index, section) in sections.iter().enumerate() {
            @if index > 0 {
                UiSeparator orientation="horizontal" data-cms-part="section-divider";
            }
            (section)
        }
    })
}

#[must_use]
/// Render section headings, metric cards, resource rows, actions, and list pagination.
pub fn resource_dashboard_section_view(
    c: ResourceRenderContext<'_>,
    s: &ResourceDashboardSectionVM,
    token: &str,
    field: &str,
) -> SharedHtml {
    let key = s.key.as_str().to_owned();
    let title = s.title.clone();
    let description = s.description.clone();
    let metrics: Vec<ResourceDashboardMetricVM> =
        with_shared(s.metrics.as_ref(), <[ResourceDashboardMetricVM]>::to_vec);
    let items: Vec<SharedHtml> = with_shared(s.items.as_ref(), |rows| {
        rows.iter()
            .map(|item| resource_dashboard_item(c, item, token, field))
            .collect()
    });
    let actions: Vec<DashboardActionVM> =
        with_shared(s.actions.as_ref(), <[DashboardActionVM]>::to_vec);
    let pagination = resource_pagination(c, &s.pagination);
    SharedHtml::from_node(html! {
        section data-cms-part="dashboard-section" data-section=(key) {
            @if !title.trim().is_empty() {
                header data-cms-part="section-header" {
                    h2 data-cms-part="section-title" { (title) }
                    @if !description.trim().is_empty() {
                        p data-cms-part="section-description" { (description) }
                    }
                }
            }
            @if !metrics.is_empty() {
                div data-cms-part="metric-grid" {
                    @for metric in &metrics {
                        article data-cms-part="metric-card" data-metric-key=[non_empty(&metric.key)] {
                            dl data-cms-part="metric-details" {
                                dt data-cms-part="metric-label" { (metric.label) }
                                dd data-cms-part="metric-value" { (metric.value) }
                                @if !metric.description.trim().is_empty() {
                                    dd data-cms-part="metric-description" { (metric.description) }
                                }
                            }
                        }
                    }
                }
            }
            @if !items.is_empty() {
                div data-cms-part="dashboard-items" {
                    @for item in &items {
                        (item)
                    }
                }
            }
            @if !actions.is_empty() {
                div data-cms-part="section-actions" {
                    @for action in &actions {
                        UiLinkButton
                            href=(action.href.as_str())
                            data-cms-part="section-action"
                            data-variant=(ACTION_VARIANT_OUTLINE)
                        {
                            (action.label)
                        }
                    }
                }
            }
            (pagination)
        }
    })
}

#[must_use]
/// Render a linked resource title, metadata, status, and protected delete or navigation actions.
pub fn resource_dashboard_item(
    c: ResourceRenderContext<'_>,
    i: &ResourceListItemVM,
    token: &str,
    field: &str,
) -> SharedHtml {
    let key = non_empty(&i.key).map(str::to_owned);
    let href = resource_first_href(i);
    let title = text(&i.title);
    let summary = text(&i.summary);
    let status = i.status.clone();
    let meta: Vec<ResourceMetaVM> = with_shared(i.meta.as_ref(), <[ResourceMetaVM]>::to_vec);
    let actions: Vec<SharedHtml> = with_shared(i.actions.as_ref(), |items| {
        items
            .iter()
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
                        aria_label: resource_action_label(&a.label, &title),
                        confirm_message: a.confirm_message.clone(),
                        confirm_label: c.t("common.confirm"),
                        cancel_label: c.t("common.cancel"),
                        csrf_token: action_token.to_owned(),
                        csrf_field_name: field.to_owned(),
                    })
                } else {
                    let action_href = a.href.clone();
                    let action_label = a.label.clone();
                    SharedHtml::from_node(html! {
                        UiLinkButton
                            href=(action_href.as_str())
                            data-cms-part="dashboard-item-action"
                            data-variant=(ACTION_VARIANT_GHOST)
                        {
                            (action_label)
                        }
                    })
                }
            })
            .collect()
    });
    SharedHtml::from_node(html! {
        article data-cms-part="dashboard-item" data-item-key=[key] {
            div data-cms-part="dashboard-item-main" {
                h3 data-cms-part="dashboard-item-title" {
                    @if !href.is_empty() {
                        a href=(href) { (title) }
                    } @else {
                        (title)
                    }
                }
                @if !summary.trim().is_empty() {
                    p data-cms-part="dashboard-item-summary" { (summary) }
                }
                @if !meta.is_empty() {
                    ul data-cms-part="dashboard-item-meta" {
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
            div data-cms-part="dashboard-item-aside" {
                @if !status.trim().is_empty() {
                    span data-cms-part="badge" data-variant=(ACTION_VARIANT_OUTLINE) {
                        (status)
                    }
                }
                @for action in &actions {
                    (action)
                }
            }
        }
    })
}
