//! Shared markup, configuration, and rendering helpers.

use crate::components::FileSource;
use std::collections::BTreeMap;

/// Token selecting size xs (`xs`).
pub const SIZE_XS: &str = "xs";
/// Token selecting size sm (`sm`).
pub const SIZE_SM: &str = "sm";
/// Token selecting size md (`md`).
pub const SIZE_MD: &str = "md";
/// Token selecting size lg (`lg`).
pub const SIZE_LG: &str = "lg";
/// Token selecting size xl (`xl`).
pub const SIZE_XL: &str = "xl";

/// Token selecting variant default (`default`).
pub const VARIANT_DEFAULT: &str = "default";
/// Token selecting variant primary (`primary`).
pub const VARIANT_PRIMARY: &str = "primary";
/// Token selecting variant secondary (`secondary`).
pub const VARIANT_SECONDARY: &str = "secondary";
/// Token selecting variant destructive (`destructive`).
pub const VARIANT_DESTRUCTIVE: &str = "destructive";
/// Token selecting variant success (`success`).
pub const VARIANT_SUCCESS: &str = "success";
/// Token selecting variant warning (`warning`).
pub const VARIANT_WARNING: &str = "warning";
/// Token selecting variant info (`info`).
pub const VARIANT_INFO: &str = "info";
/// Token selecting variant ghost (`ghost`).
pub const VARIANT_GHOST: &str = "ghost";
/// Token selecting variant outline (`outline`).
pub const VARIANT_OUTLINE: &str = "outline";
/// Token selecting variant link (`link`).
pub const VARIANT_LINK: &str = "link";

/// Token selecting avatar shape circle (`circle`).
pub const AVATAR_SHAPE_CIRCLE: &str = "circle";
/// Token selecting avatar shape square (`square`).
pub const AVATAR_SHAPE_SQUARE: &str = "square";
/// Token selecting avatar shape rounded (`rounded`).
pub const AVATAR_SHAPE_ROUNDED: &str = "rounded";

/// Token selecting avatar status none (`none`).
pub const AVATAR_STATUS_NONE: &str = "none";
/// Token selecting avatar status online (`online`).
pub const AVATAR_STATUS_ONLINE: &str = "online";
/// Token selecting avatar status offline (`offline`).
pub const AVATAR_STATUS_OFFLINE: &str = "offline";
/// Token selecting avatar status away (`away`).
pub const AVATAR_STATUS_AWAY: &str = "away";
/// Token selecting avatar status busy (`busy`).
pub const AVATAR_STATUS_BUSY: &str = "busy";

/// Token selecting badge style solid (`solid`).
pub const BADGE_STYLE_SOLID: &str = "solid";
/// Token selecting badge style outline (`outline`).
pub const BADGE_STYLE_OUTLINE: &str = "outline";
/// Token selecting badge style soft (`soft`).
pub const BADGE_STYLE_SOFT: &str = "soft";

/// Token selecting chat role user (`user`).
pub const CHAT_ROLE_USER: &str = "user";
/// Token selecting chat role assistant (`assistant`).
pub const CHAT_ROLE_ASSISTANT: &str = "assistant";
/// Token selecting chat role system (`system`).
pub const CHAT_ROLE_SYSTEM: &str = "system";

/// Token selecting status badge active (`active`).
pub const STATUS_BADGE_ACTIVE: &str = "active";
/// Token selecting status badge inactive (`inactive`).
pub const STATUS_BADGE_INACTIVE: &str = "inactive";
/// Token selecting status badge pending (`pending`).
pub const STATUS_BADGE_PENDING: &str = "pending";
/// Token selecting status badge error (`error`).
pub const STATUS_BADGE_ERROR: &str = "error";
/// Token selecting status badge success (`success`).
pub const STATUS_BADGE_SUCCESS: &str = "success";
/// Token selecting status badge warning (`warning`).
pub const STATUS_BADGE_WARNING: &str = "warning";

/// Token selecting neomorph flat (`flat`).
pub const NEOMORPH_FLAT: &str = "flat";
/// Token selecting neomorph flat sm (`flat-sm`).
pub const NEOMORPH_FLAT_SM: &str = "flat-sm";
/// Token selecting neomorph flat lg (`flat-lg`).
pub const NEOMORPH_FLAT_LG: &str = "flat-lg";
/// Token selecting neomorph concave (`concave`).
pub const NEOMORPH_CONCAVE: &str = "concave";
/// Token selecting neomorph concave sm (`concave-sm`).
pub const NEOMORPH_CONCAVE_SM: &str = "concave-sm";
/// Token selecting neomorph convex (`convex`).
pub const NEOMORPH_CONVEX: &str = "convex";
/// Token selecting neomorph glass (`glass`).
pub const NEOMORPH_GLASS: &str = "glass";

/// Token selecting position top (`top`).
pub const POSITION_TOP: &str = "top";
/// Token selecting position bottom (`bottom`).
pub const POSITION_BOTTOM: &str = "bottom";
/// Token selecting position left (`left`).
pub const POSITION_LEFT: &str = "left";
/// Token selecting position right (`right`).
pub const POSITION_RIGHT: &str = "right";
/// Token selecting position top left (`top-left`).
pub const POSITION_TOP_LEFT: &str = "top-left";
/// Token selecting position top right (`top-right`).
pub const POSITION_TOP_RIGHT: &str = "top-right";
/// Token selecting position bottom left (`bottom-left`).
pub const POSITION_BOTTOM_LEFT: &str = "bottom-left";
/// Token selecting position bottom right (`bottom-right`).
pub const POSITION_BOTTOM_RIGHT: &str = "bottom-right";
/// Token selecting position top center (`top-center`).
pub const POSITION_TOP_CENTER: &str = "top-center";
/// Token selecting position bottom center (`bottom-center`).
pub const POSITION_BOTTOM_CENTER: &str = "bottom-center";

/// Token selecting orientation horizontal (`horizontal`).
pub const ORIENTATION_HORIZONTAL: &str = "horizontal";
/// Token selecting orientation vertical (`vertical`).
pub const ORIENTATION_VERTICAL: &str = "vertical";

/// Token selecting align start (`start`).
pub const ALIGN_START: &str = "start";
/// Token selecting align center (`center`).
pub const ALIGN_CENTER: &str = "center";
/// Token selecting align end (`end`).
pub const ALIGN_END: &str = "end";

/// Token selecting loading state idle (`idle`).
pub const LOADING_STATE_IDLE: &str = "idle";
/// Token selecting loading state loading (`loading`).
pub const LOADING_STATE_LOADING: &str = "loading";
/// Token selecting loading state success (`success`).
pub const LOADING_STATE_SUCCESS: &str = "success";
/// Token selecting loading state error (`error`).
pub const LOADING_STATE_ERROR: &str = "error";

/// Token selecting input type text (`text`).
pub const INPUT_TYPE_TEXT: &str = "text";
/// Token selecting input type email (`email`).
pub const INPUT_TYPE_EMAIL: &str = "email";
/// Token selecting input type password (`password`).
pub const INPUT_TYPE_PASSWORD: &str = "password";
/// Token selecting input type number (`number`).
pub const INPUT_TYPE_NUMBER: &str = "number";
/// Token selecting input type tel (`tel`).
pub const INPUT_TYPE_TEL: &str = "tel";
/// Token selecting input type url (`url`).
pub const INPUT_TYPE_URL: &str = "url";
/// Token selecting input type search (`search`).
pub const INPUT_TYPE_SEARCH: &str = "search";
/// Token selecting input type date (`date`).
pub const INPUT_TYPE_DATE: &str = "date";
/// Token selecting input type time (`time`).
pub const INPUT_TYPE_TIME: &str = "time";
/// Token selecting input type date time local (`datetime-local`).
pub const INPUT_TYPE_DATE_TIME_LOCAL: &str = "datetime-local";
/// Token selecting input type hidden (`hidden`).
pub const INPUT_TYPE_HIDDEN: &str = "hidden";

/// Token selecting skeleton basic (`basic`).
pub const SKELETON_BASIC: &str = "basic";
/// Token selecting skeleton card (`card`).
pub const SKELETON_CARD: &str = "card";
/// Token selecting skeleton list (`list`).
pub const SKELETON_LIST: &str = "list";
/// Token selecting skeleton table (`table`).
pub const SKELETON_TABLE: &str = "table";
/// Token selecting skeleton avatar (`avatar`).
pub const SKELETON_AVATAR: &str = "avatar";
/// Token selecting skeleton text (`text`).
pub const SKELETON_TEXT: &str = "text";

/// Token selecting heading h1 (`h1`).
pub const HEADING_H1: &str = "h1";
/// Token selecting heading h2 (`h2`).
pub const HEADING_H2: &str = "h2";
/// Token selecting heading h3 (`h3`).
pub const HEADING_H3: &str = "h3";
/// Token selecting heading h4 (`h4`).
pub const HEADING_H4: &str = "h4";
/// Token selecting heading h5 (`h5`).
pub const HEADING_H5: &str = "h5";
/// Token selecting heading h6 (`h6`).
pub const HEADING_H6: &str = "h6";

/// Token selecting container sm (`sm`).
pub const CONTAINER_SM: &str = "sm";
/// Token selecting container md (`md`).
pub const CONTAINER_MD: &str = "md";
/// Token selecting container lg (`lg`).
pub const CONTAINER_LG: &str = "lg";
/// Token selecting container xl (`xl`).
pub const CONTAINER_XL: &str = "xl";
/// Token selecting container full (`full`).
pub const CONTAINER_FULL: &str = "full";

/// Token selecting text weight normal (`normal`).
pub const TEXT_WEIGHT_NORMAL: &str = "normal";
/// Token selecting text weight medium (`medium`).
pub const TEXT_WEIGHT_MEDIUM: &str = "medium";
/// Token selecting text weight semibold (`semibold`).
pub const TEXT_WEIGHT_SEMIBOLD: &str = "semibold";
/// Token selecting text weight bold (`bold`).
pub const TEXT_WEIGHT_BOLD: &str = "bold";

/// Token selecting text color default (`default`).
pub const TEXT_COLOR_DEFAULT: &str = "default";
/// Token selecting text color muted (`muted`).
pub const TEXT_COLOR_MUTED: &str = "muted";
/// Token selecting text color primary (`primary`).
pub const TEXT_COLOR_PRIMARY: &str = "primary";
/// Token selecting text color secondary (`secondary`).
pub const TEXT_COLOR_SECONDARY: &str = "secondary";
/// Token selecting text color success (`success`).
pub const TEXT_COLOR_SUCCESS: &str = "success";
/// Token selecting text color warning (`warning`).
pub const TEXT_COLOR_WARNING: &str = "warning";
/// Token selecting text color error (`error`).
pub const TEXT_COLOR_ERROR: &str = "error";

/// Token selecting divider solid (`solid`).
pub const DIVIDER_SOLID: &str = "solid";
/// Token selecting divider dashed (`dashed`).
pub const DIVIDER_DASHED: &str = "dashed";
/// Token selecting divider dotted (`dotted`).
pub const DIVIDER_DOTTED: &str = "dotted";

/// Token selecting carousel prev (`prev`).
pub const CAROUSEL_PREV: &str = "prev";
/// Token selecting carousel next (`next`).
pub const CAROUSEL_NEXT: &str = "next";

/// Token selecting aspect ratio 16 x9 (`16/9`).
pub const ASPECT_RATIO_16X9: &str = "16/9";
/// Token selecting aspect ratio 4 x3 (`4/3`).
pub const ASPECT_RATIO_4X3: &str = "4/3";
/// Token selecting aspect ratio 1 x1 (`1/1`).
pub const ASPECT_RATIO_1X1: &str = "1/1";
/// Token selecting aspect ratio 9 x16 (`9/16`).
pub const ASPECT_RATIO_9X16: &str = "9/16";

/// Token selecting menu align start (`start`).
pub const MENU_ALIGN_START: &str = "start";
/// Token selecting menu align center (`center`).
pub const MENU_ALIGN_CENTER: &str = "center";
/// Token selecting menu align end (`end`).
pub const MENU_ALIGN_END: &str = "end";

/// Token selecting menu side top (`top`).
pub const MENU_SIDE_TOP: &str = "top";
/// Token selecting menu side right (`right`).
pub const MENU_SIDE_RIGHT: &str = "right";
/// Token selecting menu side bottom (`bottom`).
pub const MENU_SIDE_BOTTOM: &str = "bottom";
/// Token selecting menu side left (`left`).
pub const MENU_SIDE_LEFT: &str = "left";

/// Token selecting card footer start (`start`).
pub const CARD_FOOTER_START: &str = "start";
/// Token selecting card footer center (`center`).
pub const CARD_FOOTER_CENTER: &str = "center";
/// Token selecting card footer end (`end`).
pub const CARD_FOOTER_END: &str = "end";
/// Token selecting card footer between (`between`).
pub const CARD_FOOTER_BETWEEN: &str = "between";

/// Token selecting stack horizontal (`horizontal`).
pub const STACK_HORIZONTAL: &str = "horizontal";
/// Token selecting stack vertical (`vertical`).
pub const STACK_VERTICAL: &str = "vertical";

/// Token selecting stack align start (`start`).
pub const STACK_ALIGN_START: &str = "start";
/// Token selecting stack align center (`center`).
pub const STACK_ALIGN_CENTER: &str = "center";
/// Token selecting stack align end (`end`).
pub const STACK_ALIGN_END: &str = "end";
/// Token selecting stack align stretch (`stretch`).
pub const STACK_ALIGN_STRETCH: &str = "stretch";

/// Token selecting stack justify start (`start`).
pub const STACK_JUSTIFY_START: &str = "start";
/// Token selecting stack justify center (`center`).
pub const STACK_JUSTIFY_CENTER: &str = "center";
/// Token selecting stack justify end (`end`).
pub const STACK_JUSTIFY_END: &str = "end";
/// Token selecting stack justify between (`between`).
pub const STACK_JUSTIFY_BETWEEN: &str = "between";
/// Token selecting stack justify around (`around`).
pub const STACK_JUSTIFY_AROUND: &str = "around";

/// Token selecting element div (`div`).
pub const ELEMENT_DIV: &str = "div";
/// Token selecting element span (`span`).
pub const ELEMENT_SPAN: &str = "span";
/// Token selecting element a (`a`).
pub const ELEMENT_A: &str = "a";
/// Token selecting element button (`button`).
pub const ELEMENT_BUTTON: &str = "button";
/// Token selecting element article (`article`).
pub const ELEMENT_ARTICLE: &str = "article";
/// Token selecting element section (`section`).
pub const ELEMENT_SECTION: &str = "section";
/// Token selecting element aside (`aside`).
pub const ELEMENT_ASIDE: &str = "aside";

/// Types source shared by component renderers.
pub const TYPES_SOURCE: &str = r"type Size string";
/// Variants source shared by component renderers.
pub const VARIANTS_SOURCE: &str = r"VariantPrimary";
/// Strings source shared by component renderers.
pub const STRINGS_SOURCE: &str = r"DefaultStrings";

#[must_use]
/// Returns the bundled Rust sources and paths used to inspect component implementations.
pub fn source_files() -> Vec<FileSource> {
    vec![
        FileSource {
            family: "shared",
            module: "shared",
            path: "library/components/shared/types.go",
            source: TYPES_SOURCE,
        },
        FileSource {
            family: "shared",
            module: "shared",
            path: "library/components/shared/variants.go",
            source: VARIANTS_SOURCE,
        },
        FileSource {
            family: "shared",
            module: "shared",
            path: "library/components/shared/strings.go",
            source: STRINGS_SOURCE,
        },
    ]
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
/// Value describing component strings in component rendering.
pub struct ComponentStrings {
    /// Accessible name for the pagination control.
    pub pagination_aria_label: &'static str,
    /// Pagination previous used when rendering this component.
    pub pagination_previous: &'static str,
    /// Pagination next used when rendering this component.
    pub pagination_next: &'static str,
    /// Pagination first used when rendering this component.
    pub pagination_first: &'static str,
    /// Pagination last used when rendering this component.
    pub pagination_last: &'static str,
    /// Pagination previous page used when rendering this component.
    pub pagination_previous_page: &'static str,
    /// Pagination next page used when rendering this component.
    pub pagination_next_page: &'static str,
    /// Pagination page of total used when rendering this component.
    pub pagination_page_of_total: &'static str,
    /// Pagination go to slide used when rendering this component.
    pub pagination_go_to_slide: &'static str,
    /// Accessible name for the loading control.
    pub loading_aria_label: &'static str,
    /// Displayed loading text.
    pub loading_text: &'static str,
    /// Empty state no data used when rendering this component.
    pub empty_state_no_data: &'static str,
    /// Empty state no results used when rendering this component.
    pub empty_state_no_results: &'static str,
    /// Empty state no results query used when rendering this component.
    pub empty_state_no_results_query: &'static str,
    /// Accessible name for the dialog close control.
    pub dialog_close_aria_label: &'static str,
    /// Accessible name for the badge remove control.
    pub badge_remove_aria_label: &'static str,
    /// Accessible name for the input required control.
    pub input_required_aria_label: &'static str,
    /// Input required symbol used when rendering this component.
    pub input_required_symbol: &'static str,
    /// Displayed input optional text.
    pub input_optional_text: &'static str,
    /// Displayed input email label.
    pub input_email_label: &'static str,
    /// Displayed input password label.
    pub input_password_label: &'static str,
    /// Input url prefix used when rendering this component.
    pub input_url_prefix: &'static str,
    /// Skeleton loading card used when rendering this component.
    pub skeleton_loading_card: &'static str,
    /// Skeleton loading table used when rendering this component.
    pub skeleton_loading_table: &'static str,
    /// Skeleton loading list used when rendering this component.
    pub skeleton_loading_list: &'static str,
    /// Skeleton loading stats used when rendering this component.
    pub skeleton_loading_stats: &'static str,
    /// Skeleton loading used when rendering this component.
    pub skeleton_loading: &'static str,
    /// Accessible name for the code copy control.
    pub code_copy_aria_label: &'static str,
    /// Displayed code copy text.
    pub code_copy_text: &'static str,
    /// Accessible name for the chat typing control.
    pub chat_typing_aria_label: &'static str,
    /// Chat user avatar used when rendering this component.
    pub chat_user_avatar: &'static str,
    /// Chat ai avatar used when rendering this component.
    pub chat_ai_avatar: &'static str,
    /// Image view full size used when rendering this component.
    pub image_view_full_size: &'static str,
    /// Accessible name for the play video control.
    pub play_video_aria_label: &'static str,
    /// Accessible name for the bottom nav control.
    pub bottom_nav_aria_label: &'static str,
    /// Accessible name for the progress loading control.
    pub progress_loading_aria_label: &'static str,
    /// Carousel prev slide used when rendering this component.
    pub carousel_prev_slide: &'static str,
    /// Carousel next slide used when rendering this component.
    pub carousel_next_slide: &'static str,
    /// Nav arrow previous used when rendering this component.
    pub nav_arrow_previous: &'static str,
    /// Nav arrow next used when rendering this component.
    pub nav_arrow_next: &'static str,
    /// Nav arrow up used when rendering this component.
    pub nav_arrow_up: &'static str,
    /// Nav arrow down used when rendering this component.
    pub nav_arrow_down: &'static str,
    /// Accessible name for the ai icon control.
    pub ai_icon_aria_label: &'static str,
}

#[must_use]
/// Computes default strings for the component's markup or client-side bindings.
pub const fn default_strings() -> ComponentStrings {
    ComponentStrings {
        pagination_aria_label: "Pagination",
        pagination_previous: "Previous",
        pagination_next: "Next",
        pagination_first: "First",
        pagination_last: "Last",
        pagination_previous_page: "Previous page",
        pagination_next_page: "Next page",
        pagination_page_of_total: "Page %d of %d",
        pagination_go_to_slide: "Go to slide %d",
        loading_aria_label: "Loading",
        loading_text: "Loading...",
        empty_state_no_data: "No Data",
        empty_state_no_results: "No Results Found",
        empty_state_no_results_query: "No results found for \"%s\". Try adjusting your search.",
        dialog_close_aria_label: "Close dialog",
        badge_remove_aria_label: "Remove",
        input_required_aria_label: "required",
        input_required_symbol: "*",
        input_optional_text: "(optional)",
        input_email_label: "Email",
        input_password_label: "Password",
        input_url_prefix: "https://",
        skeleton_loading_card: "Loading card",
        skeleton_loading_table: "Loading table",
        skeleton_loading_list: "Loading list",
        skeleton_loading_stats: "Loading statistics",
        skeleton_loading: "Loading",
        code_copy_aria_label: "Copy code",
        code_copy_text: "Copy",
        chat_typing_aria_label: "Typing...",
        chat_user_avatar: "User avatar",
        chat_ai_avatar: "AI avatar",
        image_view_full_size: "View full size",
        play_video_aria_label: "Play video",
        bottom_nav_aria_label: "Bottom navigation",
        progress_loading_aria_label: "Loading",
        carousel_prev_slide: "Previous slide",
        carousel_next_slide: "Next slide",
        nav_arrow_previous: "Previous",
        nav_arrow_next: "Next",
        nav_arrow_up: "Up",
        nav_arrow_down: "Down",
        ai_icon_aria_label: "AI",
    }
}

#[must_use]
/// Computes classes for the selected configuration.
pub fn build_classes(parts: &[&str]) -> String {
    let mut capacity = 0_usize;
    let mut count = 0_usize;
    for part in parts {
        let trimmed = part.trim();
        if !trimmed.is_empty() {
            capacity += trimmed.len();
            count += 1;
        }
    }
    if count == 0 {
        return String::new();
    }
    let mut output = String::with_capacity(capacity + count - 1);
    let mut first = true;
    for part in parts {
        let trimmed = part.trim();
        if !trimmed.is_empty() {
            if !first {
                output.push(' ');
            }
            output.push_str(trimmed);
            first = false;
        }
    }
    output
}

#[derive(Clone, Copy)]
/// Renders trimmed, non-empty class fragments space-separated directly into Maud's buffer.
pub(crate) struct RenderClasses<'a>(&'a [&'a str]);

impl maud::Render for RenderClasses<'_> {
    fn render_to(&self, output: &mut String) {
        let mut first = true;
        for part in self.0 {
            let trimmed = part.trim();
            if !trimmed.is_empty() {
                if !first {
                    output.push(' ');
                }
                trimmed.render_to(output);
                first = false;
            }
        }
    }
}

#[must_use]
/// Wraps class fragments for zero-allocation Maud rendering without intermediate `String`s.
pub(crate) const fn render_classes<'a>(parts: &'a [&'a str]) -> RenderClasses<'a> {
    RenderClasses(parts)
}

/// Renders a static prefix followed by a borrowed value directly into Maud's buffer.
#[derive(Clone, Copy)]
pub(crate) struct Prefixed<'a>(&'static str, &'a str);

impl maud::Render for Prefixed<'_> {
    /// Writes the prefix and escaped value directly into `output` without intermediate allocation.
    fn render_to(&self, output: &mut String) {
        self.0.render_to(output);
        self.1.render_to(output);
    }
}

#[must_use]
/// Wraps a static prefix and borrowed slice for zero-allocation Maud attribute rendering.
pub(crate) const fn prefixed<'a>(prefix: &'static str, value: &'a str) -> Prefixed<'a> {
    Prefixed(prefix, value)
}

/// Renders `${signal} = !${signal}` directly into Maud's buffer without allocation.
#[derive(Clone, Copy)]
pub(crate) struct ToggleSignal<'a>(&'a str);

impl maud::Render for ToggleSignal<'_> {
    /// Writes the toggle expression directly into `output` without intermediate allocation.
    fn render_to(&self, output: &mut String) {
        "$".render_to(output);
        self.0.render_to(output);
        " = !$".render_to(output);
        self.0.render_to(output);
    }
}

#[must_use]
/// Wraps a Datastar signal name for zero-allocation toggle expression rendering.
pub(crate) const fn toggle_signal(signal: &str) -> ToggleSignal<'_> {
    ToggleSignal(signal)
}

/// Computes class list for the component's markup or client-side bindings.
pub(crate) fn class_list<'a>(parts: &'a [&'a str]) -> impl std::fmt::Display + 'a {
    std::fmt::from_fn(move |output| {
        let mut classes = parts
            .iter()
            .map(|part| part.trim())
            .filter(|part| !part.is_empty());
        if let Some(first) = classes.next() {
            output.write_str(first)?;
            for class in classes {
                output.write_str(" ")?;
                output.write_str(class)?;
            }
        }
        Ok(())
    })
}

#[must_use]
/// Computes attr value for the component's markup or client-side bindings.
pub fn attr_value<'a>(attrs: &'a BTreeMap<String, String>, name: &str) -> Option<&'a str> {
    attrs
        .get(name)
        .map(String::as_str)
        .filter(|value| !value.is_empty())
}

#[must_use]
/// Returns `explicit` when non-empty, otherwise falls back to a non-empty entry in `attrs`.
pub(crate) fn attr_or<'a>(
    attrs: &'a BTreeMap<String, String>,
    name: &str,
    explicit: &'a str,
) -> Option<&'a str> {
    if explicit.is_empty() {
        attr_value(attrs, name)
    } else {
        Some(explicit)
    }
}

#[must_use]
/// Returns the non-empty entry in `attrs` for `name`, preserving explicit empty entries and otherwise using `fallback`.
pub(crate) fn attr_or_default<'a>(
    attrs: &'a BTreeMap<String, String>,
    name: &str,
    fallback: Option<&'a str>,
) -> Option<&'a str> {
    match attrs.get(name) {
        Some(value) if !value.is_empty() => Some(value.as_str()),
        Some(_) => None,
        None => fallback,
    }
}

#[must_use]
/// Computes optional attr for the component's markup or client-side bindings.
pub const fn optional_attr(value: &str) -> Option<&str> {
    if value.is_empty() { None } else { Some(value) }
}

#[must_use]
/// Computes neomorph variants for the component's markup or client-side bindings.
pub const fn neomorph_variants() -> &'static [(&'static str, &'static str)] {
    &[
        ("flat", "neomorph-flat"),
        ("flat-sm", "neomorph-flat-sm"),
        ("flat-lg", "neomorph-flat-lg"),
        ("concave", "neomorph-concave"),
        ("concave-sm", "neomorph-concave-sm"),
        ("convex", "neomorph-convex"),
        ("glass", "neomorph-glass"),
    ]
}

#[must_use]
/// Computes button variant classes for the selected configuration.
pub fn button_variant_classes(variant: &str) -> &'static str {
    match variant {
        VARIANT_SECONDARY => {
            "bg-secondary text-secondary-foreground hover:bg-secondary/80 hover:-translate-y-px active:translate-y-0 active:scale-[0.98]"
        }
        VARIANT_DESTRUCTIVE => {
            "interactive-btn interactive-btn-destructive bg-destructive text-destructive-foreground"
        }
        VARIANT_SUCCESS => {
            "interactive-btn interactive-btn-success bg-success text-success-foreground"
        }
        VARIANT_WARNING => {
            "interactive-btn interactive-btn-warning bg-warning text-warning-foreground"
        }
        VARIANT_INFO => "interactive-btn interactive-btn-info bg-info text-info-foreground",
        VARIANT_GHOST => "text-foreground hover:bg-muted hover:text-foreground active:scale-[0.98]",
        VARIANT_OUTLINE => {
            "border border-border text-foreground bg-transparent hover:bg-muted hover:border-primary hover:text-primary hover:-translate-y-px active:translate-y-0 active:scale-[0.98]"
        }
        VARIANT_LINK => "text-primary btn-link-underline",
        _ => "interactive-btn btn-primary-gradient text-primary-foreground",
    }
}

#[must_use]
/// Computes button size classes for the selected configuration.
pub fn button_size_classes(size: &str) -> &'static str {
    match size {
        SIZE_XS => "h-8 px-2 text-xs rounded-md",
        SIZE_SM => "h-9 px-3 text-sm rounded-md",
        SIZE_LG => "h-12 px-6 text-lg rounded-lg",
        SIZE_XL => "h-14 px-8 text-xl rounded-xl",
        _ => "h-10 px-4 text-base rounded-lg",
    }
}

#[must_use]
/// Computes input size classes for the selected configuration.
pub fn input_size_classes(size: &str) -> &'static str {
    match size {
        SIZE_SM => "h-8 px-3 py-1 text-xs rounded-md",
        SIZE_LG => "h-12 px-4 py-3 text-base rounded-lg",
        _ => "h-10 px-3 py-2 text-sm rounded-md",
    }
}

#[must_use]
/// Computes textarea size classes for the selected configuration.
pub fn textarea_size_classes(size: &str) -> &'static str {
    match size {
        SIZE_SM => "h-auto px-3 py-2 text-sm rounded-md",
        SIZE_LG => "h-auto px-4 py-3 text-base rounded-lg",
        _ => "h-auto px-3 py-3 text-base rounded-md",
    }
}

#[must_use]
/// Computes badge size classes for the selected configuration.
pub fn badge_size_classes(size: &str) -> &'static str {
    match size {
        SIZE_SM => "px-2 py-0.5 text-xs",
        SIZE_LG => "px-4 py-1.5 text-base",
        _ => "px-3 py-1 text-sm",
    }
}

#[must_use]
/// Computes badge variant classes for the selected configuration.
pub fn badge_variant_classes(variant: &str) -> &'static str {
    match variant {
        VARIANT_PRIMARY => "bg-primary text-primary-foreground",
        VARIANT_SECONDARY => "bg-secondary text-secondary-foreground",
        VARIANT_DESTRUCTIVE => "bg-destructive text-destructive-foreground",
        VARIANT_SUCCESS => "bg-success text-success-foreground",
        VARIANT_WARNING => "bg-warning text-warning-foreground",
        VARIANT_INFO => "bg-info text-info-foreground",
        VARIANT_OUTLINE => "border-2 border-border bg-transparent text-foreground",
        _ => "bg-muted text-muted-foreground",
    }
}

#[must_use]
/// Computes avatar size classes for the selected configuration.
pub fn avatar_size_classes(size: &str) -> &'static str {
    match size {
        SIZE_XS => "h-6 w-6 text-xs",
        SIZE_SM => "h-8 w-8 text-sm",
        SIZE_LG => "h-12 w-12 text-lg",
        SIZE_XL => "h-16 w-16 text-xl",
        _ => "h-10 w-10 text-base",
    }
}

#[must_use]
/// Computes progress size classes for the selected configuration.
pub fn progress_size_classes(size: &str) -> &'static str {
    match size {
        SIZE_SM => "h-1",
        SIZE_LG => "h-4",
        _ => "h-2",
    }
}

#[must_use]
/// Computes progress variant classes for the selected configuration.
pub fn progress_variant_classes(variant: &str) -> &'static str {
    match variant {
        VARIANT_SECONDARY => "bg-secondary",
        VARIANT_DESTRUCTIVE => "bg-destructive",
        VARIANT_SUCCESS => "bg-success",
        VARIANT_WARNING => "bg-warning",
        VARIANT_INFO => "bg-info",
        _ => "bg-primary",
    }
}

#[must_use]
/// Computes alert variant classes for the selected configuration.
pub fn alert_variant_classes(variant: &str) -> &'static str {
    match variant {
        VARIANT_INFO => "border border-info bg-info-muted text-info-foreground shadow-sm",
        VARIANT_SUCCESS => {
            "border border-success bg-success-muted text-success-foreground shadow-sm"
        }
        VARIANT_WARNING => {
            "border border-warning bg-warning-muted text-warning-foreground shadow-sm"
        }
        VARIANT_DESTRUCTIVE => {
            "border border-destructive bg-destructive-muted text-destructive-foreground shadow-sm"
        }
        _ => "border border-border border-l-4 border-l-border bg-card text-foreground",
    }
}

#[must_use]
/// Computes alert icon color class for the selected configuration.
pub fn alert_icon_color_class(variant: &str) -> &'static str {
    match variant {
        VARIANT_INFO => "text-info",
        VARIANT_SUCCESS => "text-success",
        VARIANT_WARNING => "text-warning",
        VARIANT_DESTRUCTIVE => "text-destructive",
        _ => "text-muted-foreground",
    }
}

#[must_use]
/// Computes toast position classes for the selected configuration.
pub fn toast_position_classes(position: &str) -> &'static str {
    match position {
        POSITION_TOP_LEFT => "top-4 left-4",
        POSITION_BOTTOM_LEFT => "bottom-4 left-4",
        POSITION_BOTTOM_RIGHT => "bottom-4 right-4",
        POSITION_TOP_CENTER => "top-4 left-1/2 -translate-x-1/2",
        POSITION_BOTTOM_CENTER => "bottom-4 left-1/2 -translate-x-1/2",
        _ => "top-4 right-4",
    }
}

#[must_use]
/// Computes tooltip position classes for the selected configuration.
pub fn tooltip_position_classes(position: &str) -> &'static str {
    match position {
        POSITION_RIGHT => "left-full top-1/2 -translate-y-1/2 ml-2",
        POSITION_BOTTOM => "top-full left-1/2 -translate-x-1/2 mt-2",
        POSITION_LEFT => "right-full top-1/2 -translate-y-1/2 mr-2",
        _ => "bottom-full left-1/2 -translate-x-1/2 mb-2",
    }
}

#[must_use]
/// Computes int to grid string for the component's markup or client-side bindings.
pub const fn int_to_grid_string(value: i32) -> &'static str {
    match value {
        1 => "1",
        2 => "2",
        4 => "4",
        5 => "5",
        6 => "6",
        _ => "3",
    }
}

#[must_use]
/// Computes avatar shape classes for the selected configuration.
pub fn avatar_shape_classes(shape: &str) -> &'static str {
    match shape {
        AVATAR_SHAPE_SQUARE => "rounded-none",
        AVATAR_SHAPE_ROUNDED => "rounded-lg",
        _ => "rounded-full",
    }
}

#[must_use]
/// Computes avatar status classes for the selected configuration.
pub fn avatar_status_classes(status: &str) -> &'static str {
    match status {
        AVATAR_STATUS_ONLINE => "bg-success",
        AVATAR_STATUS_OFFLINE => "bg-muted-foreground",
        AVATAR_STATUS_AWAY => "bg-warning",
        AVATAR_STATUS_BUSY => "bg-destructive",
        _ => "",
    }
}

#[must_use]
/// Computes badge style classes for the selected configuration.
pub fn badge_style_classes(style: &str, variant: &str) -> &'static str {
    match style {
        BADGE_STYLE_OUTLINE => badge_outline_variant_classes(variant),
        BADGE_STYLE_SOFT => badge_soft_variant_classes(variant),
        _ => badge_variant_classes(variant),
    }
}

#[must_use]
/// Computes badge outline variant classes for the selected configuration.
pub fn badge_outline_variant_classes(variant: &str) -> &'static str {
    match variant {
        VARIANT_PRIMARY => "border-2 border-primary text-primary bg-transparent",
        VARIANT_SECONDARY => "border-2 border-secondary text-secondary bg-transparent",
        VARIANT_DESTRUCTIVE => "border-2 border-destructive text-destructive bg-transparent",
        VARIANT_SUCCESS => "border-2 border-success text-success bg-transparent",
        VARIANT_WARNING => "border-2 border-warning text-warning bg-transparent",
        VARIANT_INFO => "border-2 border-info text-info bg-transparent",
        _ => "border-2 border-border text-foreground bg-transparent",
    }
}

#[must_use]
/// Computes badge soft variant classes for the selected configuration.
pub fn badge_soft_variant_classes(variant: &str) -> &'static str {
    match variant {
        VARIANT_PRIMARY => "bg-primary/15 text-primary",
        VARIANT_SECONDARY => "bg-secondary text-secondary-foreground",
        VARIANT_DESTRUCTIVE => "bg-destructive-muted text-destructive",
        VARIANT_SUCCESS => "bg-success-muted text-success",
        VARIANT_WARNING => "bg-warning-muted text-warning",
        VARIANT_INFO => "bg-info-muted text-info",
        _ => "bg-muted text-muted-foreground",
    }
}

#[must_use]
/// Computes chat role classes for the selected configuration.
pub fn chat_role_classes(role: &str) -> &'static str {
    match role {
        CHAT_ROLE_USER => "bg-primary text-primary-foreground ml-auto",
        CHAT_ROLE_ASSISTANT => "bg-muted text-muted-foreground mr-auto",
        CHAT_ROLE_SYSTEM => "bg-secondary/50 text-secondary-foreground mx-auto text-center italic",
        _ => "bg-muted text-muted-foreground",
    }
}

#[must_use]
/// Computes status badge classes for the selected configuration.
pub fn status_badge_classes(status: &str) -> &'static str {
    match status {
        STATUS_BADGE_ACTIVE | STATUS_BADGE_SUCCESS => "bg-success-muted text-success",
        STATUS_BADGE_PENDING | STATUS_BADGE_WARNING => "bg-warning-muted text-warning",
        STATUS_BADGE_ERROR => "bg-destructive-muted text-destructive",
        _ => "bg-muted text-muted-foreground",
    }
}

#[must_use]
/// Computes container size classes for the selected configuration.
pub fn container_size_classes(size: &str) -> &'static str {
    match size {
        CONTAINER_SM => "max-w-sm",
        CONTAINER_LG => "max-w-4xl",
        CONTAINER_XL => "max-w-6xl",
        CONTAINER_FULL => "max-w-full",
        _ => "max-w-2xl",
    }
}

#[must_use]
/// Computes text weight classes for the selected configuration.
pub fn text_weight_classes(weight: &str) -> &'static str {
    match weight {
        TEXT_WEIGHT_MEDIUM => "font-medium",
        TEXT_WEIGHT_SEMIBOLD => "font-semibold",
        TEXT_WEIGHT_BOLD => "font-bold",
        _ => "font-normal",
    }
}

#[must_use]
/// Computes text color classes for the selected configuration.
pub fn text_color_classes(color: &str) -> &'static str {
    match color {
        TEXT_COLOR_MUTED => "text-muted-foreground",
        TEXT_COLOR_PRIMARY => "text-primary",
        TEXT_COLOR_SECONDARY => "text-secondary",
        TEXT_COLOR_SUCCESS => "text-success",
        TEXT_COLOR_WARNING => "text-warning",
        TEXT_COLOR_ERROR => "text-destructive",
        _ => "text-foreground",
    }
}

#[must_use]
/// Computes text size classes for the selected configuration.
pub fn text_size_classes(size: &str) -> &'static str {
    match size {
        SIZE_XS => "text-xs",
        SIZE_SM => "text-sm",
        SIZE_LG => "text-lg",
        SIZE_XL => "text-xl",
        _ => "text-base",
    }
}

#[must_use]
/// Computes divider variant classes for the selected configuration.
pub fn divider_variant_classes(variant: &str) -> &'static str {
    match variant {
        DIVIDER_DASHED => "border-dashed",
        DIVIDER_DOTTED => "border-dotted",
        _ => "border-solid",
    }
}

#[must_use]
/// Computes aspect ratio classes for the selected configuration.
pub fn aspect_ratio_classes(ratio: &str) -> &'static str {
    match ratio {
        ASPECT_RATIO_4X3 => "aspect-[4/3]",
        ASPECT_RATIO_1X1 => "aspect-square",
        ASPECT_RATIO_9X16 => "aspect-[9/16]",
        _ => "aspect-video",
    }
}

#[must_use]
/// Computes stack direction classes for the selected configuration.
pub fn stack_direction_classes(direction: &str) -> &'static str {
    match direction {
        STACK_HORIZONTAL => "flex-row",
        _ => "flex-col",
    }
}

#[must_use]
/// Computes stack align classes for the selected configuration.
pub fn stack_align_classes(align: &str) -> &'static str {
    match align {
        STACK_ALIGN_START => "items-start",
        STACK_ALIGN_END => "items-end",
        STACK_ALIGN_STRETCH => "items-stretch",
        _ => "items-center",
    }
}

#[must_use]
/// Computes stack justify classes for the selected configuration.
pub fn stack_justify_classes(justify: &str) -> &'static str {
    match justify {
        STACK_JUSTIFY_START => "justify-start",
        STACK_JUSTIFY_END => "justify-end",
        STACK_JUSTIFY_BETWEEN => "justify-between",
        STACK_JUSTIFY_AROUND => "justify-around",
        _ => "justify-center",
    }
}

#[must_use]
/// Computes gap classes for the selected configuration.
pub const fn gap_classes(gap: i32) -> &'static str {
    match gap {
        0 => "gap-0",
        1 => "gap-1",
        2 => "gap-2",
        3 => "gap-3",
        5 => "gap-5",
        6 => "gap-6",
        8 => "gap-8",
        10 => "gap-10",
        12 => "gap-12",
        _ => "gap-4",
    }
}

#[must_use]
/// Computes heading level classes for the selected configuration.
pub fn heading_level_classes(level: &str) -> &'static str {
    match level {
        HEADING_H1 => "text-4xl font-bold tracking-tight",
        HEADING_H2 => "text-3xl font-semibold tracking-tight",
        HEADING_H4 => "text-xl font-semibold",
        HEADING_H5 => "text-lg font-medium",
        HEADING_H6 => "text-base font-medium",
        _ => "text-2xl font-semibold",
    }
}

#[must_use]
/// Computes skeleton variant classes for the selected configuration.
pub fn skeleton_variant_classes(variant: &str) -> &'static str {
    match variant {
        SKELETON_CARD => "rounded-lg",
        SKELETON_TABLE => "rounded-sm",
        SKELETON_AVATAR => "rounded-full",
        SKELETON_TEXT => "rounded-sm h-4",
        _ => "rounded-md",
    }
}

#[must_use]
/// Computes card footer align classes for the selected configuration.
pub fn card_footer_align_classes(align: &str) -> &'static str {
    match align {
        CARD_FOOTER_START => "justify-start",
        CARD_FOOTER_END => "justify-end",
        CARD_FOOTER_BETWEEN => "justify-between",
        _ => "justify-center",
    }
}

#[must_use]
/// Computes switch size classes for the selected configuration.
pub fn switch_size_classes(size: &str) -> &'static str {
    match size {
        SIZE_XS => "h-4 w-7",
        SIZE_SM => "h-5 w-9",
        SIZE_LG => "h-7 w-[52px]",
        SIZE_XL => "h-8 w-[60px]",
        _ => "h-6 w-11",
    }
}

#[must_use]
/// Computes switch thumb size classes for the selected configuration.
pub fn switch_thumb_size_classes(size: &str) -> &'static str {
    match size {
        SIZE_XS => "h-3 w-3 data-[state=checked]:translate-x-3",
        SIZE_SM => "h-4 w-4 data-[state=checked]:translate-x-4",
        SIZE_LG => "h-6 w-6 data-[state=checked]:translate-x-[25px]",
        SIZE_XL => "h-7 w-7 data-[state=checked]:translate-x-[29px]",
        _ => "h-5 w-5 data-[state=checked]:translate-x-5",
    }
}

#[must_use]
/// Computes tooltip animation classes for the selected configuration.
pub fn tooltip_animation_classes(position: &str) -> &'static str {
    match position {
        POSITION_BOTTOM => "animate-tooltip-in-bottom",
        POSITION_LEFT => "animate-tooltip-in-left",
        POSITION_RIGHT => "animate-tooltip-in-right",
        _ => "animate-tooltip-in-top",
    }
}

#[must_use]
/// Computes toast slide in classes for the selected configuration.
pub fn toast_slide_in_classes(position: &str) -> &'static str {
    match position {
        POSITION_TOP_LEFT | POSITION_BOTTOM_LEFT => "animate-toast-in-left",
        POSITION_TOP_CENTER => "animate-toast-in-top",
        POSITION_BOTTOM_CENTER => "animate-toast-in-bottom",
        _ => "animate-toast-in-right",
    }
}

#[must_use]
/// Computes toast accent classes for the selected configuration.
pub fn toast_accent_classes(variant: &str) -> &'static str {
    match variant {
        VARIANT_INFO => "toast-accent-info",
        VARIANT_SUCCESS => "toast-accent-success",
        VARIANT_WARNING => "toast-accent-warning",
        VARIANT_DESTRUCTIVE => "toast-accent-destructive",
        _ => "toast-accent-default",
    }
}

#[must_use]
/// Computes toast progress classes for the selected configuration.
pub fn toast_progress_classes(variant: &str) -> &'static str {
    match variant {
        VARIANT_INFO => "toast-progress-bar toast-progress-info",
        VARIANT_SUCCESS => "toast-progress-bar toast-progress-success",
        VARIANT_WARNING => "toast-progress-bar toast-progress-warning",
        VARIANT_DESTRUCTIVE => "toast-progress-bar toast-progress-destructive",
        _ => "toast-progress-bar toast-progress-default",
    }
}

#[must_use]
/// Computes menu side classes for the selected configuration.
pub fn menu_side_classes(side: &str) -> &'static str {
    match side {
        MENU_SIDE_TOP => "bottom-full mb-2",
        MENU_SIDE_RIGHT => "left-full ml-2",
        MENU_SIDE_LEFT => "right-full mr-2",
        _ => "top-full mt-2",
    }
}

#[must_use]
/// Computes menu align classes for the selected configuration.
pub fn menu_align_classes(align: &str) -> &'static str {
    match align {
        MENU_ALIGN_END => "right-0",
        MENU_ALIGN_CENTER => "left-1/2 -translate-x-1/2",
        _ => "left-0",
    }
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;

    #[test]
    /// Verifies shared helpers match go defaults.
    fn shared_helpers_match_go_defaults() {
        assert_eq!(
            button_variant_classes(VARIANT_PRIMARY),
            "interactive-btn btn-primary-gradient text-primary-foreground"
        );
        assert_eq!(
            button_size_classes(SIZE_MD),
            "h-10 px-4 text-base rounded-lg"
        );
        assert_eq!(
            badge_style_classes(BADGE_STYLE_SOFT, VARIANT_SUCCESS),
            "bg-success-muted text-success"
        );
        assert_eq!(
            toast_position_classes(POSITION_BOTTOM_CENTER),
            "bottom-4 left-1/2 -translate-x-1/2"
        );
        assert_eq!(optional_attr(""), None);
        assert_eq!(optional_attr("value"), Some("value"));
    }

    #[test]
    /// Verifies default component strings match go source.
    fn default_component_strings_match_go_source() {
        let strings = default_strings();

        assert_eq!(strings.pagination_aria_label, "Pagination");
        assert_eq!(strings.loading_text, "Loading...");
        assert_eq!(strings.input_url_prefix, "https://");
        assert_eq!(strings.ai_icon_aria_label, "AI");
    }

    #[test]
    /// Verifies source files and shared class helpers cover every branch.
    fn source_files_and_shared_class_helpers_cover_every_branch() {
        let sources = source_files();
        assert_eq!(sources.len(), 3);
        assert_eq!(sources[0].path, "library/components/shared/types.go");
        assert!(sources[0].source.contains("type Size string"));
        assert!(sources[1].source.contains("VariantPrimary"));
        assert!(sources[2].source.contains("DefaultStrings"));

        assert_eq!(
            neomorph_variants(),
            &[
                ("flat", "neomorph-flat"),
                ("flat-sm", "neomorph-flat-sm"),
                ("flat-lg", "neomorph-flat-lg"),
                ("concave", "neomorph-concave"),
                ("concave-sm", "neomorph-concave-sm"),
                ("convex", "neomorph-convex"),
                ("glass", "neomorph-glass"),
            ]
        );

        for (variant, expected) in [
            (
                VARIANT_PRIMARY,
                "interactive-btn btn-primary-gradient text-primary-foreground",
            ),
            (
                VARIANT_SECONDARY,
                "bg-secondary text-secondary-foreground hover:bg-secondary/80 hover:-translate-y-px active:translate-y-0 active:scale-[0.98]",
            ),
            (
                VARIANT_DESTRUCTIVE,
                "interactive-btn interactive-btn-destructive bg-destructive text-destructive-foreground",
            ),
            (
                VARIANT_SUCCESS,
                "interactive-btn interactive-btn-success bg-success text-success-foreground",
            ),
            (
                VARIANT_WARNING,
                "interactive-btn interactive-btn-warning bg-warning text-warning-foreground",
            ),
            (
                VARIANT_INFO,
                "interactive-btn interactive-btn-info bg-info text-info-foreground",
            ),
            (
                VARIANT_GHOST,
                "text-foreground hover:bg-muted hover:text-foreground active:scale-[0.98]",
            ),
            (
                VARIANT_OUTLINE,
                "border border-border text-foreground bg-transparent hover:bg-muted hover:border-primary hover:text-primary hover:-translate-y-px active:translate-y-0 active:scale-[0.98]",
            ),
            (VARIANT_LINK, "text-primary btn-link-underline"),
            (
                "other",
                "interactive-btn btn-primary-gradient text-primary-foreground",
            ),
        ] {
            assert_eq!(button_variant_classes(variant), expected);
        }

        for (size, expected) in [
            (SIZE_XS, "h-8 px-2 text-xs rounded-md"),
            (SIZE_SM, "h-9 px-3 text-sm rounded-md"),
            (SIZE_LG, "h-12 px-6 text-lg rounded-lg"),
            (SIZE_XL, "h-14 px-8 text-xl rounded-xl"),
            ("other", "h-10 px-4 text-base rounded-lg"),
        ] {
            assert_eq!(button_size_classes(size), expected);
        }

        for (size, expected) in [
            (SIZE_SM, "h-8 px-3 py-1 text-xs rounded-md"),
            (SIZE_LG, "h-12 px-4 py-3 text-base rounded-lg"),
            ("other", "h-10 px-3 py-2 text-sm rounded-md"),
        ] {
            assert_eq!(input_size_classes(size), expected);
        }

        for (size, expected) in [
            (SIZE_SM, "h-auto px-3 py-2 text-sm rounded-md"),
            (SIZE_LG, "h-auto px-4 py-3 text-base rounded-lg"),
            ("other", "h-auto px-3 py-3 text-base rounded-md"),
        ] {
            assert_eq!(textarea_size_classes(size), expected);
        }

        for (size, expected) in [
            (SIZE_SM, "px-2 py-0.5 text-xs"),
            (SIZE_LG, "px-4 py-1.5 text-base"),
            ("other", "px-3 py-1 text-sm"),
        ] {
            assert_eq!(badge_size_classes(size), expected);
        }

        for (variant, expected) in [
            (VARIANT_PRIMARY, "bg-primary text-primary-foreground"),
            (VARIANT_SECONDARY, "bg-secondary text-secondary-foreground"),
            (
                VARIANT_DESTRUCTIVE,
                "bg-destructive text-destructive-foreground",
            ),
            (VARIANT_SUCCESS, "bg-success text-success-foreground"),
            (VARIANT_WARNING, "bg-warning text-warning-foreground"),
            (VARIANT_INFO, "bg-info text-info-foreground"),
            (
                VARIANT_OUTLINE,
                "border-2 border-border bg-transparent text-foreground",
            ),
            ("other", "bg-muted text-muted-foreground"),
        ] {
            assert_eq!(badge_variant_classes(variant), expected);
        }

        for (size, expected) in [
            (SIZE_XS, "h-6 w-6 text-xs"),
            (SIZE_SM, "h-8 w-8 text-sm"),
            (SIZE_LG, "h-12 w-12 text-lg"),
            (SIZE_XL, "h-16 w-16 text-xl"),
            ("other", "h-10 w-10 text-base"),
        ] {
            assert_eq!(avatar_size_classes(size), expected);
        }

        for (size, expected) in [(SIZE_SM, "h-1"), (SIZE_LG, "h-4"), ("other", "h-2")] {
            assert_eq!(progress_size_classes(size), expected);
        }

        for (variant, expected) in [
            (VARIANT_PRIMARY, "bg-primary"),
            (VARIANT_SECONDARY, "bg-secondary"),
            (VARIANT_DESTRUCTIVE, "bg-destructive"),
            (VARIANT_SUCCESS, "bg-success"),
            (VARIANT_WARNING, "bg-warning"),
            (VARIANT_INFO, "bg-info"),
            ("other", "bg-primary"),
        ] {
            assert_eq!(progress_variant_classes(variant), expected);
        }

        for (variant, expected) in [
            (
                VARIANT_INFO,
                "border border-info bg-info-muted text-info-foreground shadow-sm",
            ),
            (
                VARIANT_SUCCESS,
                "border border-success bg-success-muted text-success-foreground shadow-sm",
            ),
            (
                VARIANT_WARNING,
                "border border-warning bg-warning-muted text-warning-foreground shadow-sm",
            ),
            (
                VARIANT_DESTRUCTIVE,
                "border border-destructive bg-destructive-muted text-destructive-foreground shadow-sm",
            ),
            (
                "other",
                "border border-border border-l-4 border-l-border bg-card text-foreground",
            ),
        ] {
            assert_eq!(alert_variant_classes(variant), expected);
        }

        for (variant, expected) in [
            (VARIANT_INFO, "text-info"),
            (VARIANT_SUCCESS, "text-success"),
            (VARIANT_WARNING, "text-warning"),
            (VARIANT_DESTRUCTIVE, "text-destructive"),
            ("other", "text-muted-foreground"),
        ] {
            assert_eq!(alert_icon_color_class(variant), expected);
        }

        for (position, expected) in [
            (POSITION_TOP_LEFT, "top-4 left-4"),
            (POSITION_TOP_RIGHT, "top-4 right-4"),
            (POSITION_BOTTOM_LEFT, "bottom-4 left-4"),
            (POSITION_BOTTOM_RIGHT, "bottom-4 right-4"),
            (POSITION_TOP_CENTER, "top-4 left-1/2 -translate-x-1/2"),
            (POSITION_BOTTOM_CENTER, "bottom-4 left-1/2 -translate-x-1/2"),
            ("other", "top-4 right-4"),
        ] {
            assert_eq!(toast_position_classes(position), expected);
        }

        for (position, expected) in [
            (POSITION_TOP, "bottom-full left-1/2 -translate-x-1/2 mb-2"),
            (POSITION_RIGHT, "left-full top-1/2 -translate-y-1/2 ml-2"),
            (POSITION_BOTTOM, "top-full left-1/2 -translate-x-1/2 mt-2"),
            (POSITION_LEFT, "right-full top-1/2 -translate-y-1/2 mr-2"),
            ("other", "bottom-full left-1/2 -translate-x-1/2 mb-2"),
        ] {
            assert_eq!(tooltip_position_classes(position), expected);
        }

        for (value, expected) in [
            (1, "1"),
            (2, "2"),
            (3, "3"),
            (4, "4"),
            (5, "5"),
            (6, "6"),
            (9, "3"),
        ] {
            assert_eq!(int_to_grid_string(value), expected);
        }

        for (shape, expected) in [
            (AVATAR_SHAPE_SQUARE, "rounded-none"),
            (AVATAR_SHAPE_ROUNDED, "rounded-lg"),
            ("other", "rounded-full"),
        ] {
            assert_eq!(avatar_shape_classes(shape), expected);
        }

        for (status, expected) in [
            (AVATAR_STATUS_ONLINE, "bg-success"),
            (AVATAR_STATUS_OFFLINE, "bg-muted-foreground"),
            (AVATAR_STATUS_AWAY, "bg-warning"),
            (AVATAR_STATUS_BUSY, "bg-destructive"),
            ("other", ""),
        ] {
            assert_eq!(avatar_status_classes(status), expected);
        }

        assert_eq!(
            badge_style_classes(BADGE_STYLE_OUTLINE, VARIANT_INFO),
            "border-2 border-info text-info bg-transparent"
        );
        assert_eq!(
            badge_style_classes(BADGE_STYLE_SOFT, VARIANT_INFO),
            "bg-info-muted text-info"
        );
        assert_eq!(
            badge_style_classes("solid", VARIANT_INFO),
            "bg-info text-info-foreground"
        );

        for (variant, expected) in [
            (
                VARIANT_PRIMARY,
                "border-2 border-primary text-primary bg-transparent",
            ),
            (
                VARIANT_SECONDARY,
                "border-2 border-secondary text-secondary bg-transparent",
            ),
            (
                VARIANT_DESTRUCTIVE,
                "border-2 border-destructive text-destructive bg-transparent",
            ),
            (
                VARIANT_SUCCESS,
                "border-2 border-success text-success bg-transparent",
            ),
            (
                VARIANT_WARNING,
                "border-2 border-warning text-warning bg-transparent",
            ),
            (
                VARIANT_INFO,
                "border-2 border-info text-info bg-transparent",
            ),
            (
                "other",
                "border-2 border-border text-foreground bg-transparent",
            ),
        ] {
            assert_eq!(badge_outline_variant_classes(variant), expected);
        }

        for (variant, expected) in [
            (VARIANT_PRIMARY, "bg-primary/15 text-primary"),
            (VARIANT_SECONDARY, "bg-secondary text-secondary-foreground"),
            (VARIANT_DESTRUCTIVE, "bg-destructive-muted text-destructive"),
            (VARIANT_SUCCESS, "bg-success-muted text-success"),
            (VARIANT_WARNING, "bg-warning-muted text-warning"),
            (VARIANT_INFO, "bg-info-muted text-info"),
            ("other", "bg-muted text-muted-foreground"),
        ] {
            assert_eq!(badge_soft_variant_classes(variant), expected);
        }

        for (role, expected) in [
            (CHAT_ROLE_USER, "bg-primary text-primary-foreground ml-auto"),
            (
                CHAT_ROLE_ASSISTANT,
                "bg-muted text-muted-foreground mr-auto",
            ),
            (
                CHAT_ROLE_SYSTEM,
                "bg-secondary/50 text-secondary-foreground mx-auto text-center italic",
            ),
            ("other", "bg-muted text-muted-foreground"),
        ] {
            assert_eq!(chat_role_classes(role), expected);
        }

        for (status, expected) in [
            (STATUS_BADGE_ACTIVE, "bg-success-muted text-success"),
            (STATUS_BADGE_SUCCESS, "bg-success-muted text-success"),
            (STATUS_BADGE_INACTIVE, "bg-muted text-muted-foreground"),
            (STATUS_BADGE_PENDING, "bg-warning-muted text-warning"),
            (STATUS_BADGE_WARNING, "bg-warning-muted text-warning"),
            (STATUS_BADGE_ERROR, "bg-destructive-muted text-destructive"),
            ("other", "bg-muted text-muted-foreground"),
        ] {
            assert_eq!(status_badge_classes(status), expected);
        }

        for (size, expected) in [
            (CONTAINER_SM, "max-w-sm"),
            (CONTAINER_LG, "max-w-4xl"),
            (CONTAINER_XL, "max-w-6xl"),
            (CONTAINER_FULL, "max-w-full"),
            ("other", "max-w-2xl"),
        ] {
            assert_eq!(container_size_classes(size), expected);
        }

        for (weight, expected) in [
            (TEXT_WEIGHT_MEDIUM, "font-medium"),
            (TEXT_WEIGHT_SEMIBOLD, "font-semibold"),
            (TEXT_WEIGHT_BOLD, "font-bold"),
            ("other", "font-normal"),
        ] {
            assert_eq!(text_weight_classes(weight), expected);
        }

        for (color, expected) in [
            (TEXT_COLOR_MUTED, "text-muted-foreground"),
            (TEXT_COLOR_PRIMARY, "text-primary"),
            (TEXT_COLOR_SECONDARY, "text-secondary"),
            (TEXT_COLOR_SUCCESS, "text-success"),
            (TEXT_COLOR_WARNING, "text-warning"),
            (TEXT_COLOR_ERROR, "text-destructive"),
            ("other", "text-foreground"),
        ] {
            assert_eq!(text_color_classes(color), expected);
        }

        for (size, expected) in [
            (SIZE_XS, "text-xs"),
            (SIZE_SM, "text-sm"),
            (SIZE_LG, "text-lg"),
            (SIZE_XL, "text-xl"),
            ("other", "text-base"),
        ] {
            assert_eq!(text_size_classes(size), expected);
        }

        for (variant, expected) in [
            (DIVIDER_DASHED, "border-dashed"),
            (DIVIDER_DOTTED, "border-dotted"),
            ("other", "border-solid"),
        ] {
            assert_eq!(divider_variant_classes(variant), expected);
        }

        for (ratio, expected) in [
            (ASPECT_RATIO_4X3, "aspect-[4/3]"),
            (ASPECT_RATIO_1X1, "aspect-square"),
            (ASPECT_RATIO_9X16, "aspect-[9/16]"),
            ("other", "aspect-video"),
        ] {
            assert_eq!(aspect_ratio_classes(ratio), expected);
        }

        assert_eq!(stack_direction_classes(STACK_HORIZONTAL), "flex-row");
        assert_eq!(stack_direction_classes("other"), "flex-col");

        for (align, expected) in [
            (STACK_ALIGN_START, "items-start"),
            (STACK_ALIGN_END, "items-end"),
            (STACK_ALIGN_STRETCH, "items-stretch"),
            ("other", "items-center"),
        ] {
            assert_eq!(stack_align_classes(align), expected);
        }

        for (justify, expected) in [
            (STACK_JUSTIFY_START, "justify-start"),
            (STACK_JUSTIFY_END, "justify-end"),
            (STACK_JUSTIFY_BETWEEN, "justify-between"),
            (STACK_JUSTIFY_AROUND, "justify-around"),
            ("other", "justify-center"),
        ] {
            assert_eq!(stack_justify_classes(justify), expected);
        }

        for (gap, expected) in [
            (0, "gap-0"),
            (1, "gap-1"),
            (2, "gap-2"),
            (3, "gap-3"),
            (4, "gap-4"),
            (5, "gap-5"),
            (6, "gap-6"),
            (8, "gap-8"),
            (10, "gap-10"),
            (12, "gap-12"),
            (7, "gap-4"),
        ] {
            assert_eq!(gap_classes(gap), expected);
        }

        for (level, expected) in [
            (HEADING_H1, "text-4xl font-bold tracking-tight"),
            (HEADING_H2, "text-3xl font-semibold tracking-tight"),
            (HEADING_H3, "text-2xl font-semibold"),
            (HEADING_H4, "text-xl font-semibold"),
            (HEADING_H5, "text-lg font-medium"),
            (HEADING_H6, "text-base font-medium"),
            ("other", "text-2xl font-semibold"),
        ] {
            assert_eq!(heading_level_classes(level), expected);
        }

        for (variant, expected) in [
            (SKELETON_CARD, "rounded-lg"),
            (SKELETON_LIST, "rounded-md"),
            (SKELETON_TABLE, "rounded-sm"),
            (SKELETON_AVATAR, "rounded-full"),
            (SKELETON_TEXT, "rounded-sm h-4"),
            ("other", "rounded-md"),
        ] {
            assert_eq!(skeleton_variant_classes(variant), expected);
        }

        for (align, expected) in [
            (CARD_FOOTER_START, "justify-start"),
            (CARD_FOOTER_END, "justify-end"),
            (CARD_FOOTER_BETWEEN, "justify-between"),
            ("other", "justify-center"),
        ] {
            assert_eq!(card_footer_align_classes(align), expected);
        }

        for (size, expected) in [
            (SIZE_XS, "h-4 w-7"),
            (SIZE_SM, "h-5 w-9"),
            (SIZE_LG, "h-7 w-[52px]"),
            (SIZE_XL, "h-8 w-[60px]"),
            ("other", "h-6 w-11"),
        ] {
            assert_eq!(switch_size_classes(size), expected);
        }

        for (size, expected) in [
            (SIZE_XS, "h-3 w-3 data-[state=checked]:translate-x-3"),
            (SIZE_SM, "h-4 w-4 data-[state=checked]:translate-x-4"),
            (SIZE_LG, "h-6 w-6 data-[state=checked]:translate-x-[25px]"),
            (SIZE_XL, "h-7 w-7 data-[state=checked]:translate-x-[29px]"),
            ("other", "h-5 w-5 data-[state=checked]:translate-x-5"),
        ] {
            assert_eq!(switch_thumb_size_classes(size), expected);
        }

        for (position, expected) in [
            (POSITION_TOP, "animate-tooltip-in-top"),
            (POSITION_BOTTOM, "animate-tooltip-in-bottom"),
            (POSITION_LEFT, "animate-tooltip-in-left"),
            (POSITION_RIGHT, "animate-tooltip-in-right"),
            ("other", "animate-tooltip-in-top"),
        ] {
            assert_eq!(tooltip_animation_classes(position), expected);
        }

        for (position, expected) in [
            (POSITION_TOP_LEFT, "animate-toast-in-left"),
            (POSITION_BOTTOM_LEFT, "animate-toast-in-left"),
            (POSITION_TOP_RIGHT, "animate-toast-in-right"),
            (POSITION_BOTTOM_RIGHT, "animate-toast-in-right"),
            (POSITION_TOP_CENTER, "animate-toast-in-top"),
            (POSITION_BOTTOM_CENTER, "animate-toast-in-bottom"),
            ("other", "animate-toast-in-right"),
        ] {
            assert_eq!(toast_slide_in_classes(position), expected);
        }

        for (variant, expected) in [
            (VARIANT_INFO, "toast-accent-info"),
            (VARIANT_SUCCESS, "toast-accent-success"),
            (VARIANT_WARNING, "toast-accent-warning"),
            (VARIANT_DESTRUCTIVE, "toast-accent-destructive"),
            ("other", "toast-accent-default"),
        ] {
            assert_eq!(toast_accent_classes(variant), expected);
        }

        for (variant, expected) in [
            (VARIANT_INFO, "toast-progress-bar toast-progress-info"),
            (VARIANT_SUCCESS, "toast-progress-bar toast-progress-success"),
            (VARIANT_WARNING, "toast-progress-bar toast-progress-warning"),
            (
                VARIANT_DESTRUCTIVE,
                "toast-progress-bar toast-progress-destructive",
            ),
            ("other", "toast-progress-bar toast-progress-default"),
        ] {
            assert_eq!(toast_progress_classes(variant), expected);
        }

        for (side, expected) in [
            (MENU_SIDE_TOP, "bottom-full mb-2"),
            (MENU_SIDE_RIGHT, "left-full ml-2"),
            (MENU_SIDE_LEFT, "right-full mr-2"),
            ("other", "top-full mt-2"),
        ] {
            assert_eq!(menu_side_classes(side), expected);
        }

        for (align, expected) in [
            (MENU_ALIGN_END, "right-0"),
            (MENU_ALIGN_CENTER, "left-1/2 -translate-x-1/2"),
            ("other", "left-0"),
        ] {
            assert_eq!(menu_align_classes(align), expected);
        }
    }
}
