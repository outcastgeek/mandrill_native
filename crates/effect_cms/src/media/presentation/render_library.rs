use super::render::{MediaRenderContext, first, media_button_with_attributes};
use super::{
    MediaLibraryCardProps, MediaLibraryPaginationProps, media_preview_frame, media_type_badge,
};
use maud::{Markup, html};
use web_components::components::shared;
use web_components::components::unstyled::icons;

#[must_use]
/// Renders a library asset's preview, kind badge, selection marker and metadata.
pub fn media_library_card(c: MediaRenderContext<'_>, p: &MediaLibraryCardProps) -> Markup {
    let badge = match p.kind.trim().to_ascii_lowercase().as_str() {
        "video" => "bg-info-muted text-info-foreground border-info/30",
        "document" => "bg-warning-muted text-warning-foreground border-warning/30",
        _ => "bg-success-muted text-success-foreground border-success/30",
    };
    html! {div class="relative aspect-[4/3] overflow-hidden bg-muted pointer-events-none" {
        (media_preview_frame(c.request,c.translate,p.preview_url.trim(),p.alt.trim(),p.kind.trim(),"h-full w-full rounded-none border-0 object-cover",&c.t("media.preview.alt_fallback")))
        div class="absolute right-2 top-2" {(media_type_badge(c.request,c.translate,p.kind.trim(),badge))}
        div class="media-ui-picker-selected absolute left-2 top-2 flex h-[1.15rem] w-[1.15rem] items-center justify-center rounded-full border-2 border-card bg-primary text-primary-foreground shadow-sm" {(icons::Check(&icons::IconProps {class:"w-2 h-2".into(),..Default::default()}))}
    } div class="min-w-0 flex-1 space-y-1 px-2.5 py-2 pointer-events-none" {p class="truncate text-[0.72rem] font-medium leading-[1.05rem] text-foreground" {(p.title.trim())} p class="truncate text-[0.64rem] text-muted-foreground" {(p.meta.trim())}}}
}
/// Renders page controls and result counts for a media library form.
///
/// # Errors
/// Returns [`crate::media::MediaError`] if pagination bounds (`page`, `pages`, `page_size`, `total`,
/// or `item_count`) violate positivity/non-negativity invariants.
pub fn media_library_pagination(
    c: MediaRenderContext<'_>,
    p: &MediaLibraryPaginationProps,
) -> Result<Markup, crate::media::MediaError> {
    media_library_pagination_with_form(c, p, &p.form_id.trim(), p.form_id.trim().is_empty())
}
pub(super) fn media_library_pagination_with_form(
    c: MediaRenderContext<'_>,
    p: &MediaLibraryPaginationProps,
    form_id: &dyn std::fmt::Display,
    empty: bool,
) -> Result<Markup, crate::media::MediaError> {
    if p.total < 0 {
        return Err(crate::media::MediaError::InvalidPagination(
            "total count cannot be negative",
        ));
    }
    if p.total == 0 {
        return Ok(Markup::default());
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
    Ok(
        html! {div class=(first(&[&p.class,"flex flex-wrap items-center justify-between gap-4"])) {
            div class="space-y-0.5" {
                p class="text-sm text-muted-foreground" {(c.t_args("common.pagination.showing_range",&[start.to_string(),end.to_string(),p.total.to_string()]))}
                p class="text-xs text-muted-foreground" {(c.t_args("common.pagination.page_label",&[p.page.to_string(),p.pages.to_string()]))}
            }
            div class="flex flex-wrap items-center gap-2" {
                (nav(p,form_id,empty,prev_page,true,p.previous_label.trim(),p.page<=1))
                @for page in low..=high {(page_button(p,form_id,empty,page,&page,false,page==p.page))}
                (nav(p,form_id,empty,next_page,false,p.next_label.trim(),p.page>=p.pages))
            }
        }},
    )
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
fn pagination_button(
    p: &MediaLibraryPaginationProps,
    action: PaginationAction<'_>,
    current: bool,
    disabled: bool,
    label: Markup,
    class: &str,
    aria_label: Option<&str>,
) -> Markup {
    let form = maud::display(action.form_id);
    let page_value = action.page;
    let action = maud::display(action);
    let name = "page";
    let enabled = !(disabled || current || page_value < 1 || page_value > p.pages);
    let values: [(&str, &dyn maud::Render); 4] = [
        ("form", &form),
        ("name", &name),
        ("value", &page_value),
        ("data-on:click", &action),
    ];
    // One borrowed iterator cannot outlive this render; no form/action value is copied.
    if let Some(aria) = aria_label {
        let label_values: [(&str, &dyn maud::Render); 1] = [("aria-label", &aria)];
        let all: [(&str, &dyn maud::Render); 5] = [
            ("form", &form),
            ("name", &name),
            ("value", &page_value),
            ("data-on:click", &action),
            ("aria-label", &aria),
        ];
        media_button_with_attributes(
            label,
            "submit",
            shared::VARIANT_OUTLINE,
            class,
            if enabled { &all } else { &label_values },
            disabled,
        )
    } else {
        media_button_with_attributes(
            label,
            "submit",
            shared::VARIANT_OUTLINE,
            class,
            if enabled { &values } else { &[] },
            disabled,
        )
    }
}
fn page_button(
    p: &MediaLibraryPaginationProps,
    form_id: &dyn std::fmt::Display,
    empty: bool,
    page: i64,
    label: &dyn std::fmt::Display,
    disabled: bool,
    current: bool,
) -> Markup {
    let class = if current {
        "border-primary bg-primary text-primary-foreground disabled:opacity-100"
    } else {
        "border-border bg-background text-muted-foreground hover:border-primary/35 hover:bg-primary/5 hover:text-primary disabled:cursor-not-allowed disabled:border-border disabled:bg-muted/40 disabled:text-muted-foreground"
    };
    pagination_button(
        p,
        PaginationAction {
            form_id,
            page,
            empty,
        },
        current,
        disabled,
        html! {(maud::display(label))},
        class,
        None,
    )
}
fn nav(
    p: &MediaLibraryPaginationProps,
    form_id: &dyn std::fmt::Display,
    empty: bool,
    page: i64,
    previous: bool,
    label: &str,
    disabled: bool,
) -> Markup {
    let icon = icons::IconProps {
        class: "w-[14px] h-[14px]".into(),
        ..Default::default()
    };
    pagination_button(
        p,
        PaginationAction {
            form_id,
            page,
            empty,
        },
        false,
        disabled,
        html! {@if previous {(icons::ChevronLeft(&icon))} @else {(icons::ChevronRight(&icon))} span class="sr-only" {(label)}},
        "h-8 w-8 rounded-md border-border bg-background p-0 text-muted-foreground hover:border-primary/35 hover:bg-primary/5 hover:text-primary disabled:cursor-not-allowed disabled:border-border disabled:bg-muted/40 disabled:text-muted-foreground",
        Some(label),
    )
}
