//! `effect_html` + `@ui-sdk/web` library item cards and pagination controls.

use super::render::{MediaRenderContext, non_empty};
use super::{
    MediaLibraryCardProps, MediaLibraryPaginationProps, media_preview_frame, media_type_badge,
};
use effect_html::ui_sdk::UiPagination;
use effect_html::{SharedHtml, html};

#[must_use]
/// Renders a library asset's preview, kind badge, selection marker and metadata.
pub fn media_library_card(c: MediaRenderContext<'_>, p: &MediaLibraryCardProps) -> SharedHtml {
    let preview = media_preview_frame(
        c.request,
        c.translate,
        p.preview_url.trim(),
        p.alt.trim(),
        p.kind.trim(),
        "",
        &c.t("media.preview.alt_fallback"),
    );
    let badge = media_type_badge(c.request, c.translate, p.kind.trim(), "");
    let title = p.title.trim().to_owned();
    let meta = p.meta.trim().to_owned();
    let state = if p.selected { "selected" } else { "idle" };
    SharedHtml::from_node(html! {
        div data-cms-part="media-library-item" data-state=(state) {
            div data-cms-part="media-library-preview" {
                (preview)
                div data-cms-part="media-library-badge" { (badge) }
                span data-cms-part="media-library-selected-indicator" aria-hidden="true" {}
            }
            div data-cms-part="media-library-meta" {
                p data-cms-part="media-library-title" { (title) }
                p data-cms-part="media-library-subtitle" { (meta) }
            }
        }
    })
}

/// Renders page controls and result counts for a media library form.
///
/// # Errors
/// Returns [`crate::media::MediaError`] if pagination bounds (`page`, `pages`, `page_size`, `total`,
/// or `item_count`) violate positivity/non-negativity invariants.
pub fn media_library_pagination(
    c: MediaRenderContext<'_>,
    p: &MediaLibraryPaginationProps,
) -> Result<SharedHtml, crate::media::MediaError> {
    media_library_pagination_with_form(c, p, &p.form_id.trim(), p.form_id.trim().is_empty())
}

struct PaginationBounds {
    start: i128,
    end: i128,
    low: i64,
    high: i64,
    prev_page: i64,
    next_page: i64,
}

struct PaginationFormTarget<'a> {
    form_id: &'a dyn std::fmt::Display,
    form_id_str: &'a str,
    empty: bool,
}

struct PaginationEdge<'a> {
    custom_label: &'a str,
    fallback_key: &'static str,
    part: &'static str,
    target_page: i64,
    total_pages: i64,
    disabled: bool,
}

pub(super) fn media_library_pagination_with_form(
    c: MediaRenderContext<'_>,
    p: &MediaLibraryPaginationProps,
    form_id: &dyn std::fmt::Display,
    empty: bool,
) -> Result<SharedHtml, crate::media::MediaError> {
    let Some(bounds) = compute_pagination_bounds(p)? else {
        return Ok(SharedHtml::empty());
    };
    let showing_range = c.t_args(
        "common.pagination.showing_range",
        &[
            bounds.start.to_string(),
            bounds.end.to_string(),
            p.total.to_string(),
        ],
    );
    let page_label = c.t_args(
        "common.pagination.page_label",
        &[p.page.to_string(), p.pages.to_string()],
    );
    let form_id_str = form_id.to_string();
    let target = PaginationFormTarget {
        form_id,
        form_id_str: &form_id_str,
        empty,
    };
    let nav = pagination_nav(c, p, &bounds, &target);
    let extra_class = p.class.trim().to_owned();
    Ok(SharedHtml::from_node(html! {
        @let class_opt = non_empty(&extra_class);
        div data-cms-part="media-pagination" class=[class_opt] {
            div data-cms-part="media-pagination-summary" {
                p data-cms-part="media-pagination-range" { (showing_range) }
                p data-cms-part="media-pagination-page" { (page_label) }
            }
            (nav)
        }
    }))
}

fn compute_pagination_bounds(
    p: &MediaLibraryPaginationProps,
) -> Result<Option<PaginationBounds>, crate::media::MediaError> {
    if p.total < 0 {
        return Err(crate::media::MediaError::InvalidPagination(
            "total count cannot be negative",
        ));
    }
    if p.total == 0 {
        return Ok(None);
    }
    if p.page < 1 {
        return Err(crate::media::MediaError::InvalidPagination(
            "page must be positive",
        ));
    }
    if p.pages < 1 {
        return Err(crate::media::MediaError::InvalidPagination(
            "total pages must be positive",
        ));
    }
    if p.item_count < 0 {
        return Err(crate::media::MediaError::InvalidPagination(
            "item count cannot be negative",
        ));
    }
    let size = if p.page_size != 0 {
        p.page_size
    } else {
        p.item_count
    };
    if size <= 0 {
        return Err(crate::media::MediaError::InvalidPageSize(size));
    }
    let start = (i128::from(p.page) - 1) * i128::from(size) + 1;
    let raw_end = start + i128::from(p.item_count) - 1;
    let total_i128 = i128::from(p.total);
    let end = if raw_end > total_i128 {
        total_i128
    } else {
        raw_end
    };
    let mut low = if p.page > 1 { p.page - 1 } else { 1 };
    let high = if let Some(candidate) = low.checked_add(2)
        && candidate <= p.pages
    {
        candidate
    } else {
        p.pages
    };
    let shifted_low = if high > 2 { high - 2 } else { 1 };
    if shifted_low < low {
        low = shifted_low;
    }
    let prev_page = if p.page > 1 { p.page - 1 } else { 1 };
    let next_page = if let Some(next) = p.page.checked_add(1)
        && next <= p.pages
    {
        next
    } else {
        p.pages
    };
    Ok(Some(PaginationBounds {
        start,
        end,
        low,
        high,
        prev_page,
        next_page,
    }))
}

fn pagination_nav(
    c: MediaRenderContext<'_>,
    p: &MediaLibraryPaginationProps,
    bounds: &PaginationBounds,
    target: &PaginationFormTarget<'_>,
) -> SharedHtml {
    let pagination_aria = {
        let resolved = c.t("common.pagination.label");
        if resolved == "common.pagination.label" || resolved.trim().is_empty() {
            "Pagination".to_owned()
        } else {
            resolved
        }
    };
    let prev_button = pagination_edge_button(
        c,
        target,
        &PaginationEdge {
            custom_label: &p.previous_label,
            fallback_key: "common.pagination.previous",
            part: "media-pagination-prev",
            target_page: bounds.prev_page,
            total_pages: p.pages,
            disabled: p.page <= 1,
        },
    );
    let page_items = pagination_page_items(bounds, p.page, p.pages, target);
    let next_button = pagination_edge_button(
        c,
        target,
        &PaginationEdge {
            custom_label: &p.next_label,
            fallback_key: "common.pagination.next",
            part: "media-pagination-next",
            target_page: bounds.next_page,
            total_pages: p.pages,
            disabled: p.page >= p.pages,
        },
    );
    let total_pages = p.pages;
    let current_page = p.page;
    SharedHtml::from_node(html! {
        UiPagination
            label=(pagination_aria.as_str())
            count=(total_pages)
            page=(current_page)
            data-cms-part="media-pagination-nav"
        {
            ui-pagination-item {
                ui-pagination-previous { (prev_button) }
            }
            (page_items)
            ui-pagination-item {
                ui-pagination-next { (next_button) }
            }
        }
    })
}

fn pagination_edge_button(
    c: MediaRenderContext<'_>,
    target: &PaginationFormTarget<'_>,
    edge: &PaginationEdge<'_>,
) -> SharedHtml {
    let label = if edge.custom_label.trim().is_empty() {
        c.t(edge.fallback_key)
    } else {
        edge.custom_label.trim().to_owned()
    };
    let disabled = edge.disabled;
    let enabled = !disabled && edge.target_page >= 1 && edge.target_page <= edge.total_pages;
    let page = edge.target_page;
    let part = edge.part;
    let empty = target.empty;
    let form_id_str = target.form_id_str.to_owned();
    let action = PaginationAction {
        form_id: target.form_id,
        page,
        empty,
    }
    .to_string();
    SharedHtml::from_node(html! {
        @let form_attr = (enabled && !empty).then_some(form_id_str.as_str());
        @let name_attr = enabled.then_some("page");
        @let val_attr = enabled.then_some(page);
        @let click_attr = (enabled && !action.is_empty()).then_some(action.as_str());
        button
            type="submit"
            disabled[disabled]
            aria-label=(label)
            form=[form_attr]
            name=[name_attr]
            value=[val_attr]
            data-on:click=[click_attr]
            data-cms-part=(part)
            data-variant="outline"
        {
            (label)
        }
    })
}

fn pagination_page_items(
    bounds: &PaginationBounds,
    current_page: i64,
    total_pages: i64,
    target: &PaginationFormTarget<'_>,
) -> SharedHtml {
    let empty = target.empty;
    let form_id_str = target.form_id_str.to_owned();
    let pages_range: Vec<(i64, bool, bool, String)> = (bounds.low..=bounds.high)
        .map(|page_num| {
            let is_current = page_num == current_page;
            let enabled = !is_current && page_num >= 1 && page_num <= total_pages;
            let action = PaginationAction {
                form_id: target.form_id,
                page: page_num,
                empty,
            }
            .to_string();
            (page_num, is_current, enabled, action)
        })
        .collect();
    SharedHtml::from_node(html! {
        @for (page_num, is_current, enabled, action) in &pages_range {
            @let btn_form = (*enabled && !empty).then_some(form_id_str.as_str());
            @let btn_name = (*enabled).then_some("page");
            @let btn_val = (*enabled).then_some(*page_num);
            @let btn_click = (*enabled && !action.is_empty()).then_some(action.as_str());
            @let aria_cur = (*is_current).then_some("page");
            ui-pagination-item {
                ui-pagination-link page=(*page_num) {
                    button
                        type="submit"
                        aria-current=[aria_cur]
                        data-current[*is_current]
                        data-state=(if *is_current { "active" } else { "idle" })
                        data-variant=(if *is_current { "primary" } else { "outline" })
                        form=[btn_form]
                        name=[btn_name]
                        value=[btn_val]
                        data-on:click=[btn_click]
                        data-cms-part="media-pagination-page-button"
                    {
                        @display(*page_num)
                    }
                }
            }
        }
    })
}

struct PaginationAction<'a> {
    form_id: &'a dyn std::fmt::Display,
    page: i64,
    empty: bool,
}

impl std::fmt::Display for PaginationAction<'_> {
    fn fmt(&self, output: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        if self.empty {
            return Ok(());
        }
        write!(
            output,
            "evt.preventDefault(); const form = document.getElementById('{}'); if (form instanceof HTMLFormElement) {{ const pageInput = form.querySelector('input[name=\"page\"]'); if (pageInput instanceof HTMLInputElement) {{ pageInput.value = '{}'; }} form.requestSubmit(); }}",
            super::actions::JsSingleQuoted(self.form_id),
            self.page
        )
    }
}

struct TrimmedPaginationAction<'a> {
    form_id: &'a str,
    page: i64,
}

impl std::fmt::Display for TrimmedPaginationAction<'_> {
    fn fmt(&self, output: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        std::fmt::Display::fmt(
            &PaginationAction {
                form_id: &self.form_id,
                page: self.page,
                empty: self.form_id.is_empty(),
            },
            output,
        )
    }
}

#[must_use]
/// Formats the action that submits the library filter form for the requested page.
pub fn media_library_pagination_action(
    p: &MediaLibraryPaginationProps,
    page: i64,
) -> impl std::fmt::Display + '_ {
    TrimmedPaginationAction {
        form_id: p.form_id.trim(),
        page,
    }
}
