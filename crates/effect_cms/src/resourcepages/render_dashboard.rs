//! Canonical resource dashboard and media workbench Maud components.

use super::{
    render_contracts::{ResourcePageShellOptions, ResourceRenderContext},
    render_helpers::{
        resource_dashboard_action_variant, resource_dashboard_section_has_content,
        resource_delete_button_attrs, resource_first_href, text, with_shared,
    },
    render_list::{resource_action_label, resource_delete_action_attributes, resource_pagination},
};
use crate::{
    dashboards::{
        ContentDashboardPageVM, DASHBOARD_STAT_ICON_CALENDAR, DASHBOARD_STAT_ICON_CHECK,
        DASHBOARD_STAT_ICON_COMMENT, DASHBOARD_STAT_ICON_DRAFT, DASHBOARD_STAT_ICON_MEDIA,
        DASHBOARD_STAT_ICON_SETTINGS, DashboardActionVM, DashboardFilterChipVM,
        DashboardPaginationVM, DashboardRowActionVM, DashboardRowBadgeVM, DashboardRowVM,
        DashboardSearchVM, DashboardStatIcon, DashboardStatVM, ResourceDashboardPageVM,
        ResourceDashboardSectionVM, dashboard_search_aria_label, dashboard_search_enabled,
        dashboard_search_name, dashboard_search_placeholder, dashboard_search_shortcut_label,
    },
    definitions::DASHBOARD_ACTION_LOCATION_HEADER,
    rendering::{
        RESOURCE_ITEM_ACTION_KIND_DELETE, RESOURCE_ITEM_ACTION_KIND_EXTERNAL_LINK,
        ResourceItemActionKind, ResourceListItemVM,
    },
};
use maud::{Markup, html};
use web_components::components::{
    shared,
    unstyled::{badge, button, card, emptystate, form, heading, icons, input, resourceui},
};

#[must_use]
/// Render an enabled dashboard search destination as a labelled GET form with the canonical search input.
pub fn resource_dashboard_search_form(
    c: ResourceRenderContext<'_>,
    search: &DashboardSearchVM,
) -> Markup {
    if !dashboard_search_enabled(search) {
        return Markup::default();
    }
    let search_label = c.t("common.search");
    let aria_label = dashboard_search_aria_label(search, &search_label);
    let placeholder = dashboard_search_placeholder(search, &search_label);
    let shortcut_label = dashboard_search_shortcut_label(search, &c.t("common.search_shortcut"));
    form::Form(
        &form::FormProps {
            method: "GET".into(),
            action: search.action.clone(),
            class: "max-w-xl".into(),
            attributes: [
                ("role".into(), "search".into()),
                ("aria-label".into(), aria_label.clone()),
            ]
            .into(),
            ..Default::default()
        },
        input::CommandSearchInput(&input::CommandSearchInputProps {
            id: search.id.clone(),
            name: dashboard_search_name(search),
            value: text(&search.value),
            placeholder,
            aria_label,
            size: shared::SIZE_MD,
            shortcut_label,
            enable_global_shortcut: true,
            full_width: true,
            ..Default::default()
        }),
    )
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
) -> Result<Markup, crate::media::MediaError> {
    let panel_body = with_shared(
        p.primary_section.rows.as_ref(),
        |rows| -> Result<Markup, crate::media::MediaError> {
            if rows.is_empty() {
                Ok(
                    html! {div class="p-8" {(emptystate::EmptyState(&emptystate::EmptyStateProps{title:p.primary_section.empty_title.clone(),description:p.primary_section.empty_description.clone(),..Default::default()},Markup::default()))}},
                )
            } else {
                let pagination = media_dashboard_pagination(c, &p.primary_section.pagination)?;
                Ok(
                    html! {(resourceui::ResultList(&resourceui::ResultListProps::default(),html!{@for row in rows {(media_dashboard_workbench_row(c,row,token,field))}}))(pagination)},
                )
            }
        },
    )?;
    Ok(html! {div class="space-y-5" {
        (resourceui::Toolbar(&resourceui::ToolbarProps::default(),html!{
            (resourceui::Split(&resourceui::SplitProps::default(),html!{div class="min-w-0 flex-1" {(resource_dashboard_search_form(c,&p.search))}(with_shared(p.stats.as_ref(), |stats| html! {@if !stats.is_empty(){(resourceui::StatGroup(&resourceui::StatGroupProps::default(),html!{@for stat in stats {(media_dashboard_stat_chip(stat))}}))}}))}))
            (with_shared(p.filters.as_ref(), |filters| html! {@if !filters.is_empty(){(resourceui::FilterGroup(&resourceui::FilterGroupProps{aria_label:c.t("common.filter"),class:"mt-4 border-t border-border pt-4".into(),..Default::default()},html!{@for filter in filters {(media_dashboard_filter_chip(filter))}}))}}))
        }))
        (resourceui::Panel(&resourceui::PanelProps{title:p.primary_section.title.clone(),description:media_dashboard_result_description(c,&p.search),no_padding:true,..Default::default()},panel_body))
    }})
}
#[must_use]
/// Render a formatted statistic chip with a recognized optional icon.
pub fn media_dashboard_stat_chip(stat: &DashboardStatVM) -> Markup {
    resourceui::StatChip(&resourceui::StatChipProps {
        label: stat.label.clone(),
        value: stat.value.clone(),
        icon: dashboard_stat_icon_component(&stat.icon),
        ..Default::default()
    })
}
#[must_use]
/// Render a filter chip carrying its count, destination, and selected state.
pub fn media_dashboard_filter_chip(filter: &DashboardFilterChipVM) -> Markup {
    resourceui::FilterChip(&resourceui::FilterChipProps {
        label: filter.label.clone(),
        count: filter.count.clone(),
        href: filter.href.clone(),
        active: filter.active,
        ..Default::default()
    })
}
#[must_use]
/// Render a media result row with preview, badges, and CSRF-aware actions.
pub fn media_dashboard_workbench_row(
    c: ResourceRenderContext<'_>,
    row: &DashboardRowVM,
    token: &str,
    field: &str,
) -> Markup {
    resourceui::ResultRow(&resourceui::ResultRowProps {
        title: row.title.clone(),
        title_href: row.title_href.clone(),
        secondary_text: row.secondary_text.clone(),
        meta_text: row.meta_text.clone(),
        preview: Some(media_dashboard_preview(row)),
        badges: Some(media_dashboard_badges(row)),
        actions: Some(media_dashboard_row_actions(c, row, token, field)),
        ..Default::default()
    })
}
#[must_use]
/// Render the preview URL and alternative text with a kind-derived fallback icon.
pub fn media_dashboard_preview(row: &DashboardRowVM) -> Markup {
    resourceui::PreviewFrame(&resourceui::PreviewFrameProps {
        src: row.preview_url.clone(),
        alt: row.preview_alt.clone(),
        fallback: Some(media_dashboard_preview_icon(&row.preview_kind)),
        ..Default::default()
    })
}
#[must_use]
/// Use the image icon for the trimmed image kind and a file icon for other kinds.
pub fn media_dashboard_preview_icon(kind: &str) -> Markup {
    let props = icons::IconProps {
        size: shared::SIZE_MD,
        ..Default::default()
    };
    if kind.trim() == "image" {
        icons::Image(&props)
    } else {
        icons::FileText(&props)
    }
}
#[must_use]
/// Render a nonblank label as an outlined compact badge.
pub fn media_dashboard_badge(b: &DashboardRowBadgeVM) -> Markup {
    html! {@if !b.label.trim().is_empty(){(badge::Badge(&badge::BadgeProps{variant:shared::VARIANT_OUTLINE,size:shared::SIZE_SM,pill:true,..Default::default()},html!{(&b.label)}))}}
}
#[must_use]
/// Render the row's shared badge collection when it contains entries.
pub fn media_dashboard_badges(row: &DashboardRowVM) -> Markup {
    with_shared(row.badges.as_ref(), |badges| {
        html! {@if !badges.is_empty(){div class="mt-3 flex flex-wrap gap-2" {@for badge in badges {(media_dashboard_badge(badge))}}}}
    })
}
#[must_use]
/// Render row actions with the row title included in accessible action labels.
pub fn media_dashboard_row_actions(
    c: ResourceRenderContext<'_>,
    row: &DashboardRowVM,
    token: &str,
    field: &str,
) -> Markup {
    resourceui::ActionGroup(
        &resourceui::ActionGroupProps::default(),
        with_shared(row.actions.as_ref(), |actions| {
            html! {@for a in actions {(media_dashboard_row_action_with_title(c,a,&row.title,token,field))}}
        }),
    )
}
#[must_use]
/// Render one row action with CSRF-protected delete submission and no title suffix.
pub fn media_dashboard_row_action(
    c: ResourceRenderContext<'_>,
    action: &DashboardRowActionVM,
    token: &str,
    field: &str,
) -> Markup {
    media_dashboard_row_action_with_title(c, action, "", token, field)
}
/// Skip blank actions, render delete as a protected POST, and render other actions as labelled links.
fn media_dashboard_row_action_with_title(
    _c: ResourceRenderContext<'_>,
    a: &DashboardRowActionVM,
    title: &str,
    token: &str,
    field: &str,
) -> Markup {
    if a.href.trim().is_empty() || a.label.trim().is_empty() {
        return Markup::default();
    }
    let icon = media_dashboard_action_icon(&a.kind);
    if a.kind.as_str() == RESOURCE_ITEM_ACTION_KIND_DELETE {
        return form::FormWithCSRF(
            &form::FormProps {
                method: "POST".into(),
                action: a.href.clone(),
                class: "inline".into(),
                ..Default::default()
            },
            token,
            field,
            button::ButtonWithLeadingIcon(
                &button::ButtonProps {
                    button_type: "submit",
                    variant: shared::VARIANT_DESTRUCTIVE,
                    size: shared::SIZE_SM,
                    attributes: resource_delete_action_attributes(
                        &a.confirm_message,
                        &a.label,
                        title,
                    ),
                    ..Default::default()
                },
                icon,
                html! {(&a.label)},
            ),
        );
    }
    let mut attributes = std::collections::BTreeMap::from([(
        "aria-label".into(),
        resource_action_label(&a.label, title),
    )]);
    if a.kind.as_str() == RESOURCE_ITEM_ACTION_KIND_EXTERNAL_LINK {
        attributes.insert("target".into(), "_blank".into());
        attributes.insert("rel".into(), "noreferrer".into());
    }
    button::ButtonWithLeadingIcon(
        &button::ButtonProps {
            as_element: shared::ELEMENT_A,
            href: a.href.clone(),
            variant: shared::VARIANT_OUTLINE,
            size: shared::SIZE_SM,
            attributes,
            ..Default::default()
        },
        icon,
        html! {(&a.label)},
    )
}
#[must_use]
/// Choose trash, external-link, or edit icons according to the action classification.
pub fn media_dashboard_action_icon(kind: &ResourceItemActionKind) -> Markup {
    let p = icons::IconProps {
        size: shared::SIZE_SM,
        ..Default::default()
    };
    match kind.as_str() {
        RESOURCE_ITEM_ACTION_KIND_DELETE => icons::Trash(&p),
        RESOURCE_ITEM_ACTION_KIND_EXTERNAL_LINK => icons::Link2(&p),
        _ => icons::Edit(&p),
    }
}
#[must_use]
/// Resolve canonical statistic icon identifiers, returning no component for unknown identifiers.
pub fn dashboard_stat_icon_component(icon: &DashboardStatIcon) -> Option<Markup> {
    let p = icons::IconProps {
        size: shared::SIZE_SM,
        ..Default::default()
    };
    match icon.0.as_str() {
        DASHBOARD_STAT_ICON_MEDIA => Some(icons::Image(&p)),
        DASHBOARD_STAT_ICON_CHECK => Some(icons::Check(&p)),
        DASHBOARD_STAT_ICON_DRAFT => Some(icons::Edit(&p)),
        DASHBOARD_STAT_ICON_CALENDAR => Some(icons::Calendar(&p)),
        DASHBOARD_STAT_ICON_COMMENT => Some(icons::MessageCircle(&p)),
        DASHBOARD_STAT_ICON_SETTINGS => Some(icons::Settings(&p)),
        _ => None,
    }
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
/// Render previous/next page navigation only when the dashboard has multiple pages.
///
/// # Errors
/// Returns [`crate::media::MediaError`] when computing a page link receives a non-positive or overflowing page number.
pub fn media_dashboard_pagination(
    c: ResourceRenderContext<'_>,
    p: &DashboardPaginationVM,
) -> Result<Markup, crate::media::MediaError> {
    if p.total_pages <= 1 {
        return Ok(Markup::default());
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
    Ok(resourceui::PaginationBar(
        &resourceui::PaginationBarProps {
            aria_label: c.t_args(
                "common.pagination.page_label",
                &[p.current_page.to_string(), p.total_pages.to_string()],
            ),
            ..Default::default()
        },
        html! {
            @if let Some(href) = prev_href {(button::ButtonWithLeadingIcon(&button::ButtonProps{as_element:shared::ELEMENT_A,href,variant:shared::VARIANT_OUTLINE,size:shared::SIZE_SM,..Default::default()},icons::ChevronLeft(&icons::IconProps{size:shared::SIZE_SM,..Default::default()}),html!{(c.t("common.pagination.previous"))}))}
            span class="text-sm text-muted-foreground" {(p.current_page) " / " (p.total_pages)}
            @if let Some(href) = next_href {(button::ButtonWithTrailingIcon(&button::ButtonProps{as_element:shared::ELEMENT_A,href,variant:shared::VARIANT_OUTLINE,size:shared::SIZE_SM,..Default::default()},icons::ChevronRight(&icons::IconProps{size:shared::SIZE_SM,..Default::default()}),html!{(c.t("common.pagination.next"))}))}
        },
    ))
}
#[must_use]
/// Resolve the declared action icon, inferring plus for a blank icon with a new-item destination.
pub fn dashboard_action_icon(action: &DashboardActionVM) -> Markup {
    let mut icon = action.icon.trim();
    if icon.is_empty() && action.href.to_ascii_lowercase().contains("/new") {
        icon = "plus";
    }
    icons::IconFromAlias(
        icon,
        &icons::IconProps {
            size: shared::SIZE_SM,
            ..Default::default()
        },
    )
    .unwrap_or_default()
}
#[must_use]
/// Render nonblank header actions in order with primary, outline, then ghost button variants.
pub fn resource_dashboard_header_actions(actions: &[DashboardActionVM]) -> Markup {
    let filtered: Vec<_> = actions
        .iter()
        .filter(|a| {
            a.location.as_str() == DASHBOARD_ACTION_LOCATION_HEADER
                && !a.label.trim().is_empty()
                && !a.href.trim().is_empty()
        })
        .collect();
    html! {@if !filtered.is_empty(){div class="flex flex-wrap items-center gap-3" {@for (index,a) in filtered.iter().enumerate(){(button::ButtonWithLeadingIcon(&button::ButtonProps{as_element:shared::ELEMENT_A,href:a.href.clone(),variant:resource_dashboard_action_variant(index),size:shared::SIZE_MD,..Default::default()},dashboard_action_icon(a),html!{(&a.label)}))}}}}
}
#[must_use]
/// Render dashboard search and only sections containing metrics, items, or actions.
pub fn resource_dashboard_page_body(
    c: ResourceRenderContext<'_>,
    p: &ResourceDashboardPageVM,
    o: &ResourcePageShellOptions,
) -> Markup {
    html! {(resource_dashboard_search_form(c,&p.search))(with_shared(p.sections.as_ref(), |sections| html! {@for s in sections {@if resource_dashboard_section_has_content(s){(resource_dashboard_section_view(c,s,&o.csrf_token,&o.csrf_field_name))}}}))}
}
#[must_use]
/// Render section headings, metrics, resource rows, actions, and list pagination in one card.
pub fn resource_dashboard_section_view(
    c: ResourceRenderContext<'_>,
    s: &ResourceDashboardSectionVM,
    token: &str,
    field: &str,
) -> Markup {
    card::Card(
        &card::CardProps {
            class: "rounded-xl border border-border shadow-sm".into(),
            ..Default::default()
        },
        card::CardContent(
            &card::CardContentProps {
                class: "space-y-4 p-6".into(),
                ..Default::default()
            },
            html! {
                @if !s.title.trim().is_empty(){div class="space-y-1" {(heading::H2("lg",false,"font-semibold",html!{(&s.title)}))@if !s.description.trim().is_empty(){p class="text-sm text-muted-foreground" {(&s.description)}}}}
                (with_shared(s.metrics.as_ref(), |metrics| html! {@if !metrics.is_empty(){div class="grid gap-4 sm:grid-cols-2 xl:grid-cols-4" {@for m in metrics {div class="rounded-xl border border-border bg-card p-4" {p class="text-sm text-muted-foreground" {(&m.label)}p class="mt-2 text-3xl font-semibold text-foreground" {(&m.value)}@if !m.description.trim().is_empty(){p class="mt-2 text-sm text-muted-foreground" {(&m.description)}}}}}}}))
                (with_shared(s.items.as_ref(), |items| html! {@if !items.is_empty(){div class="space-y-4" {@for i in items {(resource_dashboard_item(c,i,token,field))}}}}))
                (with_shared(s.actions.as_ref(), |actions| html! {@if !actions.is_empty(){div class="flex flex-wrap gap-3" {@for a in actions {(button::Button(&button::ButtonProps{as_element:shared::ELEMENT_A,href:a.href.clone(),variant:shared::VARIANT_OUTLINE,size:shared::SIZE_SM,..Default::default()},html!{(&a.label)}))}}}}))
                (resource_pagination(c,&s.pagination))
            },
        ),
    )
}
#[must_use]
/// Render a linked resource title, metadata, status, and protected delete or navigation actions.
pub fn resource_dashboard_item(
    _c: ResourceRenderContext<'_>,
    i: &ResourceListItemVM,
    token: &str,
    field: &str,
) -> Markup {
    let href = resource_first_href(i);
    let title = text(&i.title);
    html! {div class="rounded-xl border border-border bg-card p-4" {div class="flex flex-wrap items-start justify-between gap-3" {
        div class="min-w-0 space-y-1" {@if !href.is_empty(){a href=(href) class="break-words text-base font-semibold text-foreground [overflow-wrap:anywhere] hover:text-primary" {(title)}}@else{p class="break-words text-base font-semibold text-foreground [overflow-wrap:anywhere]" {(title)}}
            @if !i.summary.trim().is_empty(){p class="break-words text-sm text-muted-foreground [overflow-wrap:anywhere]" {(text(&i.summary))}}
            (with_shared(i.meta.as_ref(), |meta| html! {@if !meta.is_empty(){div class="flex flex-wrap gap-x-3 gap-y-1 text-sm text-muted-foreground" {@for m in meta {div class="break-words [overflow-wrap:anywhere]" {@if let Some(component)=&m.component {(component)}@else{(&m.value)}}}}}}))
        }
        div class="flex flex-wrap items-center gap-2" {@if !i.status.trim().is_empty(){(badge::Badge(&badge::BadgeProps{variant:shared::VARIANT_OUTLINE,size:shared::SIZE_SM,pill:true,..Default::default()},html!{(&i.status)}))}
            (with_shared(i.actions.as_ref(), |actions| html! {@for a in actions {@if a.kind.as_str()==RESOURCE_ITEM_ACTION_KIND_DELETE {(form::FormWithCSRF(&form::FormProps{method:"POST".into(),action:a.href.clone(),class:"inline".into(),..Default::default()},token,field,button::Button(&button::ButtonProps{button_type:"submit",variant:shared::VARIANT_DESTRUCTIVE,size:shared::SIZE_SM,attributes:resource_delete_button_attrs(&a.confirm_message),..Default::default()},html!{(&a.label)})))}@else{(button::Button(&button::ButtonProps{as_element:shared::ELEMENT_A,href:a.href.clone(),variant:shared::VARIANT_GHOST,size:shared::SIZE_SM,..Default::default()},html!{(&a.label)}))}}}))
        }
    }}}
}
