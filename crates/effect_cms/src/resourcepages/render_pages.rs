//! Complete resource page shells composed from canonical values and optional shell callbacks.

use super::{
    render_contracts::{
        ACTION_VARIANT_GHOST, ACTION_VARIANT_OUTLINE, ACTION_VARIANT_PRIMARY,
        ResourceBreadcrumbRenderer, ResourcePageBreadcrumbProps, ResourcePageShellOptions,
        ResourceRenderContext,
    },
    render_dashboard::{resource_dashboard_header_actions, resource_dashboard_page_body},
    render_form::{
        media_resource_form_sections, media_resource_preview_panel, resource_form_sections,
        resource_validation_summary,
    },
    render_helpers::{
        resource_form_action_props, resource_form_page_attributes, resource_page_title, with_shared,
    },
    render_list::{
        resource_back_button, resource_detail_actions, resource_detail_page_body,
        resource_list_page_body,
    },
};
use crate::{
    dashboards::ResourceDashboardPageVM,
    forms::ResourceFormPageVM,
    rendering::{ResourceDetailPageVM, ResourceListPageVM},
    routing::ManagementBreadcrumbVM,
};
use effect_html::ui_sdk::{UiLinkButton, UiSeparator};
use effect_html::{SharedHtml, html};

/// Render either the validation issue summary or the optional status alert.
fn render_form_status(
    c: ResourceRenderContext<'_>,
    p: &ResourceFormPageVM,
    o: &ResourcePageShellOptions<'_>,
) -> SharedHtml {
    if !p.status.issues.is_empty() {
        return resource_validation_summary(c, &p.status);
    }
    if !p.status.message.trim().is_empty()
        && let Some(alert) = &o.status_alert
    {
        return alert(&p.status.message);
    }
    SharedHtml::empty()
}

/// Collect media modal root fragments for all fields declaring an attachment manager.
fn render_media_modal_roots(
    p: &ResourceFormPageVM,
    o: &ResourcePageShellOptions<'_>,
) -> Vec<SharedHtml> {
    let Some(roots) = &o.media_modal_roots else {
        return Vec::new();
    };
    p.sections
        .iter()
        .flat_map(|section| &section.fields)
        .filter_map(|field| field.media_manager.as_ref())
        .map(|manager| roots(&manager.mounts))
        .collect()
}

#[must_use]
/// Invoke the optional breadcrumb component only when enabled and a dashboard route exists.
pub fn resource_page_breadcrumb(
    c: ResourceRenderContext<'_>,
    title: &str,
    breadcrumb: &ManagementBreadcrumbVM,
    enabled: bool,
    render: Option<&ResourceBreadcrumbRenderer>,
) -> SharedHtml {
    if !enabled || breadcrumb.dashboard_route.is_empty() {
        return SharedHtml::empty();
    }
    let Some(render) = render else {
        return SharedHtml::empty();
    };
    render(&ResourcePageBreadcrumbProps {
        request: c.request,
        dashboard_route: breadcrumb.dashboard_route.clone(),
        dashboard_label: breadcrumb.dashboard_label.clone(),
        current: resource_page_title(title, breadcrumb),
        ..Default::default()
    })
}

/// Compose a resource form page container with breadcrumbs, header, cancel link, and form body.
///
/// # Errors
/// Returns [`super::ResourceRenderError`] from any rendered form section.
pub fn resource_form_page_content(
    c: ResourceRenderContext<'_>,
    p: &ResourceFormPageVM,
    o: &ResourcePageShellOptions<'_>,
) -> Result<SharedHtml, super::ResourceRenderError> {
    let breadcrumb = resource_page_breadcrumb(c, &p.title, &p.breadcrumb, true, o.breadcrumb.as_ref());
    let title = resource_page_title(&p.title, &p.breadcrumb);
    let subtitle = p.breadcrumb.current_subtitle.clone();
    let cancel_href = (!p.cancel_href.trim().is_empty()).then(|| p.cancel_href.clone());
    let cancel_label = c.t("common.cancel");
    let body = resource_form_page_body(c, p, o)?;
    Ok(SharedHtml::from_node(html! {
        section data-cms-part="page-container" data-page="form" {
            (breadcrumb)
            header data-cms-part="page-header" {
                div data-cms-part="page-heading" {
                    h1 data-cms-part="page-title" { (title) }
                    @if !subtitle.trim().is_empty() {
                        p data-cms-part="page-subtitle" { (subtitle) }
                    }
                }
                @if let Some(href) = &cancel_href {
                    UiLinkButton
                        href=(href.as_str())
                        data-cms-part="cancel-link"
                        data-variant=(ACTION_VARIANT_GHOST)
                    {
                        (cancel_label)
                    }
                }
            }
            (body)
        }
    }))
}

/// Render validation alerts, CSRF-protected form sections, submit actions, and media modal roots.
///
/// # Errors
/// Returns [`super::ResourceRenderError`] from any rendered form section.
pub fn resource_form_page_body(
    c: ResourceRenderContext<'_>,
    p: &ResourceFormPageVM,
    o: &ResourcePageShellOptions<'_>,
) -> Result<SharedHtml, super::ResourceRenderError> {
    if p.kind.as_str() == "media" {
        return media_resource_form_workbench(c, p, o);
    }
    let sections = resource_form_sections(c, &p.sections, &o.form_render_options)?;
    let status = render_form_status(c, p, o);
    let action_href = p.action_href.clone();
    let form_attrs = resource_form_page_attributes(p, o.form_attributes.as_ref());
    let has_csrf = !o.csrf_field_name.trim().is_empty();
    let csrf_field_name = o.csrf_field_name.clone();
    let csrf_token = o.csrf_token.clone();
    let live_alerts = o
        .live_submit_alerts
        .as_ref()
        .map_or_else(SharedHtml::empty, |alerts| alerts(""));
    let submit_actions = o
        .form_submit_actions
        .as_ref()
        .map_or_else(SharedHtml::empty, |actions| {
            actions(&resource_form_action_props(&p.actions), "")
        });
    let modal_roots = render_media_modal_roots(p, o);
    Ok(SharedHtml::from_node(html! {
        (status)
        div data-cms-part="form-card" {
            form
                method="POST"
                action=(action_href)
                data-cms-part="resource-form"
                ..form_attrs
            {
                @if has_csrf {
                    input type="hidden" name=(csrf_field_name) value=(csrf_token);
                }
                (sections)
                (live_alerts)
                (submit_actions)
            }
        }
        @for root in &modal_roots {
            (root)
        }
    }))
}

/// Render the media workbench preview and optional sidebar cancel panel.
fn media_workbench_sidebar(
    c: ResourceRenderContext<'_>,
    p: &ResourceFormPageVM,
    o: &ResourcePageShellOptions<'_>,
    cancel_href: Option<String>,
) -> SharedHtml {
    let preview_panel = media_resource_preview_panel(c, p);
    let sidebar_cancel = if o.inline_media_actions {
        None
    } else {
        cancel_href
    };
    let actions_title = c.t("common.actions");
    let cancel_label = c.t("common.cancel");
    SharedHtml::from_node(html! {
        aside data-cms-part="media-workbench-sidebar" {
            (preview_panel)
            @if let Some(href) = &sidebar_cancel {
                section data-cms-part="sidebar-actions-panel" {
                    header data-cms-part="panel-header" {
                        h2 data-cms-part="panel-title" { (actions_title) }
                    }
                    div data-cms-part="sidebar-actions-body" {
                        UiLinkButton
                            href=(href.as_str())
                            data-cms-part="cancel-link"
                            data-variant=(ACTION_VARIANT_OUTLINE)
                        {
                            (cancel_label)
                        }
                    }
                }
            }
        }
    })
}

/// Render the two-column media workbench form together with its live preview sidebar.
///
/// # Errors
/// Returns [`super::ResourceRenderError`] from any rendered media form section.
pub fn media_resource_form_workbench(
    c: ResourceRenderContext<'_>,
    p: &ResourceFormPageVM,
    o: &ResourcePageShellOptions<'_>,
) -> Result<SharedHtml, super::ResourceRenderError> {
    let sections = media_resource_form_sections(c, &p.sections, &o.form_render_options)?;
    let status = render_form_status(c, p, o);
    let workbench_title = media_workbench_title(p, o);
    let action_href = p.action_href.clone();
    let form_attrs = resource_form_page_attributes(p, o.form_attributes.as_ref());
    let has_csrf = !o.csrf_field_name.trim().is_empty();
    let csrf_field_name = o.csrf_field_name.clone();
    let csrf_token = o.csrf_token.clone();
    let live_alerts = o
        .live_submit_alerts
        .as_ref()
        .map_or_else(SharedHtml::empty, |alerts| alerts(""));
    let submit_actions = o
        .form_submit_actions
        .as_ref()
        .map(|actions| actions(&resource_form_action_props(&p.actions), ""));
    let cancel_href = (!p.cancel_href.trim().is_empty()).then(|| p.cancel_href.clone());
    let inline_cancel = if o.inline_media_actions {
        cancel_href.clone()
    } else {
        None
    };
    let show_actions_footer = submit_actions.is_some() || inline_cancel.is_some();
    let cancel_label = c.t("common.cancel");
    let sidebar = media_workbench_sidebar(c, p, o, cancel_href);
    let modal_roots = render_media_modal_roots(p, o);
    Ok(SharedHtml::from_node(html! {
        div data-cms-part="media-workbench" {
            section data-cms-part="media-workbench-main" {
                (status)
                div data-cms-part="media-workbench-form-panel" {
                    @if !workbench_title.trim().is_empty() {
                        header data-cms-part="panel-header" {
                            h2 data-cms-part="panel-title" { (workbench_title) }
                        }
                    }
                    form
                        method="POST"
                        action=(action_href)
                        data-cms-part="media-resource-form"
                        ..form_attrs
                    {
                        @if has_csrf {
                            input type="hidden" name=(csrf_field_name) value=(csrf_token);
                        }
                        (sections)
                        (live_alerts)
                        @if show_actions_footer {
                            UiSeparator orientation="horizontal" data-cms-part="form-actions-divider";
                            div data-cms-part="media-resource-actions" {
                                @if let Some(href) = &inline_cancel {
                                    UiLinkButton
                                        href=(href.as_str())
                                        data-cms-part="cancel-link"
                                        data-variant=(ACTION_VARIANT_OUTLINE)
                                    {
                                        (cancel_label)
                                    }
                                }
                                @if let Some(actions) = &submit_actions {
                                    (actions)
                                }
                            }
                        }
                    }
                }
                @for root in &modal_roots {
                    (root)
                }
            }
            (sidebar)
        }
    }))
}

#[must_use]
/// Omit the panel title for inline media actions, otherwise use the page/breadcrumb title.
pub fn media_workbench_title(p: &ResourceFormPageVM, o: &ResourcePageShellOptions<'_>) -> String {
    if o.inline_media_actions {
        String::new()
    } else {
        resource_page_title(&p.title, &p.breadcrumb)
    }
}

#[must_use]
/// Compose a list page container with management breadcrumbs, title, optional creation link, and list body.
pub fn resource_list_page_content(
    c: ResourceRenderContext<'_>,
    p: &ResourceListPageVM,
    o: &ResourcePageShellOptions<'_>,
) -> SharedHtml {
    let breadcrumb =
        resource_page_breadcrumb(c, &p.title, &p.breadcrumb, p.manage_view, o.breadcrumb.as_ref());
    let title = resource_page_title(&p.title, &p.breadcrumb);
    let subtitle = p.subtitle.clone();
    let new_href = (p.can_create && !p.new_href.trim().is_empty()).then(|| p.new_href.clone());
    let new_label = c.t("common.new");
    let body = resource_list_page_body(c, p, o);
    SharedHtml::from_node(html! {
        section data-cms-part="page-container" data-page="list" {
            (breadcrumb)
            header data-cms-part="page-header" {
                div data-cms-part="page-heading" {
                    h1 data-cms-part="page-title" { (title) }
                    @if !subtitle.trim().is_empty() {
                        p data-cms-part="page-subtitle" { (subtitle) }
                    }
                }
                @if let Some(href) = &new_href {
                    UiLinkButton
                        href=(href.as_str())
                        data-cms-part="new-action"
                        data-variant=(ACTION_VARIANT_PRIMARY)
                    {
                        (new_label)
                    }
                }
            }
            (body)
        }
    })
}

#[must_use]
/// Compose detail breadcrumbs, back navigation, title, protected actions, and content sections.
pub fn resource_detail_page_content(
    c: ResourceRenderContext<'_>,
    p: &ResourceDetailPageVM,
    o: &ResourcePageShellOptions<'_>,
) -> SharedHtml {
    let breadcrumb =
        resource_page_breadcrumb(c, &p.title, &p.breadcrumb, p.manage_view, o.breadcrumb.as_ref());
    let back_button = resource_back_button(c, &p.back_href);
    let title = resource_page_title(&p.title, &p.breadcrumb);
    let actions = resource_detail_actions(c, p, &o.csrf_token, &o.csrf_field_name);
    let body = resource_detail_page_body(c, p);
    SharedHtml::from_node(html! {
        section data-cms-part="page-container" data-page="detail" {
            (breadcrumb)
            header data-cms-part="page-header" {
                div data-cms-part="page-heading" {
                    (back_button)
                    h1 data-cms-part="page-title" { (title) }
                }
                (actions)
            }
            (body)
        }
    })
}

#[must_use]
/// Compose dashboard breadcrumbs, title, header actions, search, and populated sections.
pub fn resource_dashboard_page_content(
    c: ResourceRenderContext<'_>,
    p: &ResourceDashboardPageVM,
    o: &ResourcePageShellOptions<'_>,
) -> SharedHtml {
    let breadcrumb = resource_page_breadcrumb(c, &p.title, &p.breadcrumb, true, o.breadcrumb.as_ref());
    let title = resource_page_title(&p.title, &p.breadcrumb);
    let subtitle = p.subtitle.clone();
    let header_actions = with_shared(p.actions.as_ref(), resource_dashboard_header_actions);
    let body = resource_dashboard_page_body(c, p, o);
    SharedHtml::from_node(html! {
        section data-cms-part="page-container" data-page="dashboard" {
            (breadcrumb)
            header data-cms-part="page-header" {
                div data-cms-part="page-heading" {
                    h1 data-cms-part="page-title" { (title) }
                    @if !subtitle.trim().is_empty() {
                        p data-cms-part="page-subtitle" { (subtitle) }
                    }
                }
                (header_actions)
            }
            (body)
        }
    })
}
