//! Carousel markup, configuration, and rendering helpers.

#![allow(non_snake_case)]

use crate::components::unstyled::navigationarrow::{NavigationArrowProps, navigation_arrow};
use crate::components::unstyled::paginationdots::{pagination_dots, signal_prefix};
use crate::components::{ComponentInfo, shared};
use maud::{Markup, html};
use std::collections::BTreeMap;

/// Fallback signal prefix shared by carousel controls and indicators.
const DEFAULT_STATE_VAR: &str = "carouselState";

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "unstyled",
        module: "carousel",
        name: "Carousel",
    },
    ComponentInfo {
        family: "unstyled",
        module: "carousel",
        name: "SimpleCarousel",
    },
    ComponentInfo {
        family: "unstyled",
        module: "carousel",
        name: "CarouselItem",
    },
    ComponentInfo {
        family: "unstyled",
        module: "carousel",
        name: "CarouselContent",
    },
    ComponentInfo {
        family: "unstyled",
        module: "carousel",
        name: "CarouselControl",
    },
    ComponentInfo {
        family: "unstyled",
        module: "carousel",
        name: "CarouselIndicators",
    },
];

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
/// Value describing carousel playback in component rendering.
pub struct CarouselPlayback {
    /// Whether carousel slides advance automatically.
    pub auto_play: bool,
    /// Whether automatic carousel advancement pauses while hovered.
    pub pause_on_hover: bool,
}

impl Default for CarouselPlayback {
    /// Creates the initial property values with `auto_play = false`, `pause_on_hover = true`.
    fn default() -> Self {
        Self {
            auto_play: false,
            pause_on_hover: true,
        }
    }
}

#[derive(Clone, Debug, Eq, PartialEq)]
/// Configuration for rendering carousel markup.
pub struct CarouselProps {
    /// Playback used when rendering this component.
    pub playback: CarouselPlayback,
    /// Number of carousel items visible at the default viewport width.
    pub items_per_view: i32,
    /// Number of carousel items visible at the medium viewport breakpoint.
    pub items_per_view_md: i32,
    /// Number of carousel items visible at the small viewport breakpoint.
    pub items_per_view_sm: i32,
    /// Spacing token between adjacent children.
    pub gap: String,
    /// Whether to display arrows.
    pub show_arrows: bool,
    /// Whether to display pagination.
    pub show_pagination: bool,
    /// Arrow position used when rendering this component.
    pub arrow_position: String,
    /// Delay between automatic carousel advances, in milliseconds.
    pub auto_play_delay: i32,
    /// Client-side state-variable name used by generated interaction expressions.
    pub state_var: String,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional CSS classes for the container element.
    pub container_class: String,
    /// Additional CSS classes for each rendered item.
    pub item_class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
}

impl Default for CarouselProps {
    /// Creates the initial property values with `items_per_view_sm = 1`, `show_arrows = true`, `show_pagination = true`.
    fn default() -> Self {
        Self {
            playback: CarouselPlayback::default(),
            items_per_view: 3,
            items_per_view_md: 2,
            items_per_view_sm: 1,
            gap: "8".to_string(),
            show_arrows: true,
            show_pagination: true,
            arrow_position: "outside".to_string(),
            auto_play_delay: 5000,
            state_var: DEFAULT_STATE_VAR.to_owned(),
            class: String::new(),
            container_class: String::new(),
            item_class: String::new(),
            attributes: BTreeMap::new(),
        }
    }
}

impl CarouselProps {
    #[must_use]
    /// Sets `auto_play_delay` and returns the updated properties. Delay between automatic carousel advances, in milliseconds.
    pub const fn with_auto_play(mut self, delay: i32) -> Self {
        self.playback.auto_play = true;
        self.auto_play_delay = delay;
        self
    }
    #[must_use]
    /// Computes without auto play for the component's markup or client-side bindings.
    pub const fn without_auto_play(mut self) -> Self {
        self.playback.auto_play = false;
        self
    }
    #[must_use]
    /// Sets `items_per_view_sm`, `items_per_view_md`, `items_per_view` and returns the updated properties.
    pub const fn with_items_per_view(mut self, sm: i32, md: i32, lg: i32) -> Self {
        self.items_per_view_sm = sm;
        self.items_per_view_md = md;
        self.items_per_view = lg;
        self
    }
    #[must_use]
    /// Sets `show_arrows`, `show_pagination` and returns the updated properties.
    pub const fn with_navigation(mut self, arrows: bool, pagination: bool) -> Self {
        self.show_arrows = arrows;
        self.show_pagination = pagination;
        self
    }
    #[must_use]
    /// Sets `state_var` and returns the updated properties. Client-side state-variable name used by generated interaction expressions.
    pub fn with_state_var(mut self, value: impl Into<String>) -> Self {
        self.state_var = value.into();
        self
    }
    #[must_use]
    /// Sets `gap` and returns the updated properties. Spacing token between adjacent children.
    pub fn with_gap(mut self, value: impl Into<String>) -> Self {
        self.gap = value.into();
        self
    }
    #[must_use]
    /// Sets `class` and returns the updated properties. Additional CSS classes merged into the rendered element's class list.
    pub fn with_class(mut self, value: impl Into<String>) -> Self {
        self.class = value.into();
        self
    }
    #[must_use]
    /// Sets `container_class` and returns the updated properties.
    pub fn with_container_class(mut self, value: impl Into<String>) -> Self {
        self.container_class = value.into();
        self
    }
    #[must_use]
    /// Sets `item_class` and returns the updated properties. Additional CSS classes for each rendered item.
    pub fn with_item_class(mut self, value: impl Into<String>) -> Self {
        self.item_class = value.into();
        self
    }
    #[must_use]
    /// Adds or replaces one named attribute and returns the updated properties.
    pub fn with_attribute(mut self, name: impl Into<String>, value: impl Into<String>) -> Self {
        self.attributes.insert(name.into(), value.into());
        self
    }
    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        self.attributes.clone()
    }
}

/// Borrowed script fragments; formatting writes directly into the selected output.
#[derive(Clone, Copy, Debug)]
pub struct CarouselScript<'a> {
    /// Signal-name prefix shared by this carousel instance.
    state_var: &'a str,
    /// Script operation selected when formatting this fragment.
    operation: CarouselOperation,
}
#[derive(Clone, Copy, Debug)]
/// Lazy script operations used to initialize, navigate, and select carousel slides.
enum CarouselOperation {
    /// Initializes the current-slide index and total slide count.
    Signals(/** Total slides for initialization, or zero-based slide index for selection. */ i32),
    /// Moves to the previous slide, wrapping before the first slide.
    Previous,
    /// Moves to the next slide, wrapping after the last slide.
    Next,
    /// Tests whether the given slide is the current slide.
    Visibility(
        /** Total slides for initialization, or zero-based slide index for selection. */ i32,
    ),
    /// Chooses the active or inactive indicator classes for a slide.
    IndicatorClass(
        /** Total slides for initialization, or zero-based slide index for selection. */ i32,
    ),
    /// Sets the current slide to the given index.
    IndicatorClick(
        /** Total slides for initialization, or zero-based slide index for selection. */ i32,
    ),
}
impl std::fmt::Display for CarouselScript<'_> {
    /// Writes the selected carousel operation directly into the supplied formatter.
    fn fmt(&self, output: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let state_var = self.state_var;
        match self.operation {
            CarouselOperation::Signals(total) => write!(
                output,
                "{{{state_var}Current: 0, {state_var}Total: {total}}}"
            ),
            CarouselOperation::Previous => write!(
                output,
                "${state_var}Current = (${state_var}Current - 1 + ${state_var}Total) % ${state_var}Total"
            ),
            CarouselOperation::Next => write!(
                output,
                "${state_var}Current = (${state_var}Current + 1) % ${state_var}Total"
            ),
            CarouselOperation::Visibility(index) => {
                write!(output, "${state_var}Current === {index}")
            }
            CarouselOperation::IndicatorClass(index) => write!(
                output,
                "${state_var}Current === {index} ? 'bg-primary' : 'bg-muted-foreground/30 hover:bg-muted-foreground/50'"
            ),
            CarouselOperation::IndicatorClick(index) => {
                write!(output, "${state_var}Current = {index}")
            }
        }
    }
}
impl From<CarouselScript<'_>> for String {
    /// Materializes the lazily formatted carousel script as an owned string.
    fn from(script: CarouselScript<'_>) -> Self {
        script.to_string()
    }
}

#[must_use]
/// Creates a borrowed initializer for the zero-based current-slide index and total slide count.
pub const fn buildDatastarSignals(state_var: &str, total: i32) -> CarouselScript<'_> {
    CarouselScript {
        state_var,
        operation: CarouselOperation::Signals(total),
    }
}

#[must_use]
/// Creates a borrowed action that decrements the current slide and wraps at the first slide.
pub const fn buildPrevClick(state_var: &str) -> CarouselScript<'_> {
    CarouselScript {
        state_var,
        operation: CarouselOperation::Previous,
    }
}

#[must_use]
/// Creates a borrowed action that increments the current slide and wraps at the last slide.
pub const fn buildNextClick(state_var: &str) -> CarouselScript<'_> {
    CarouselScript {
        state_var,
        operation: CarouselOperation::Next,
    }
}

#[must_use]
/// Computes build item visibility for the component's markup or client-side bindings.
pub const fn buildItemVisibility(state_var: &str, index: i32) -> CarouselScript<'_> {
    CarouselScript {
        state_var,
        operation: CarouselOperation::Visibility(index),
    }
}

#[must_use]
/// Computes indicator class expression for the component's markup or client-side bindings.
pub const fn indicatorClassExpression(state_var: &str, index: i32) -> CarouselScript<'_> {
    CarouselScript {
        state_var,
        operation: CarouselOperation::IndicatorClass(index),
    }
}

#[must_use]
/// Computes indicator click expression for the component's markup or client-side bindings.
pub const fn indicatorClickExpression(state_var: &str, index: i32) -> CarouselScript<'_> {
    CarouselScript {
        state_var,
        operation: CarouselOperation::IndicatorClick(index),
    }
}

#[must_use]
/// Renders carousel markup.
pub fn Carousel(props: &CarouselProps, total_items: i32, children: Markup) -> Markup {
    render_carousel(
        &CarouselView {
            state_var: &props.state_var,
            class: &props.class,
            container_class: &props.container_class,
            show_arrows: props.show_arrows,
            show_pagination: props.show_pagination,
            id: shared::attr_value(&props.attributes, "id"),
            test_id: shared::attr_value(&props.attributes, "data-testid"),
        },
        total_items,
        children,
    )
}

/// Borrowed root styling and control-visibility options shared by carousel rendering paths.
struct CarouselView<'a> {
    /// Signal-name prefix shared by this carousel instance.
    state_var: &'a str,
    /// CSS classes applied to the carousel root.
    class: &'a str,
    /// CSS classes applied to the visible slide container.
    container_class: &'a str,
    /// Whether previous and next controls are rendered.
    show_arrows: bool,
    /// Whether slide indicators are rendered.
    show_pagination: bool,
    /// Optional DOM identifier forwarded to the carousel root.
    id: Option<&'a str>,
    /// Optional test identifier forwarded to the carousel root.
    test_id: Option<&'a str>,
}

/// Render carousel for the component's rendered output.
fn render_carousel(
    props: &CarouselView<'_>,
    total_items: i32,
    children: impl std::borrow::Borrow<Markup>,
) -> Markup {
    let children = children.borrow();
    html! {
        div
            class=(maud::display(format_args!("carousel-wrapper {}", props.class)))
            data-signals=(buildDatastarSignals(props.state_var, total_items))
            id=[props.id]
            data-testid=[props.test_id]
        {
            div class=(maud::display(format_args!("relative overflow-hidden {}", props.container_class))) {
                div class="carousel-items" {
                    (children)
                }
            }
            @if props.show_arrows {
                div class="flex justify-center gap-4 mt-6" {
                    (navigation_arrow(&NavigationArrowProps::default().with_direction(shared::POSITION_LEFT), Some(buildPrevClick(props.state_var))))
                    (navigation_arrow(&NavigationArrowProps::default().with_direction(shared::POSITION_RIGHT), Some(buildNextClick(props.state_var))))
                }
            }
            @if props.show_pagination {
                (pagination_dots(total_items, "", None, None,
                    format_args!("{}{}Current", signal_prefix(props.state_var), props.state_var)))
            }
        }
    }
}

#[must_use]
/// Renders simple carousel markup.
pub fn SimpleCarousel(total_items: i32, children: Markup) -> Markup {
    render_carousel(
        &CarouselView {
            state_var: DEFAULT_STATE_VAR,
            class: "",
            container_class: "",
            show_arrows: true,
            show_pagination: true,
            id: None,
            test_id: None,
        },
        total_items,
        children,
    )
}

#[must_use]
/// Renders carousel item markup.
pub fn CarouselItem(
    index: i32,
    state_var: &str,
    class: &str,
    children: impl std::borrow::Borrow<Markup>,
) -> Markup {
    let children = children.borrow();
    html! {
        div
            class=(maud::display(shared::class_list(&["carousel-item", class])))
            data-show=(buildItemVisibility(state_var, index))
            style="display: none"
        {
            (children)
        }
    }
}

#[must_use]
/// Renders carousel content markup.
pub fn CarouselContent(class: &str, children: impl std::borrow::Borrow<Markup>) -> Markup {
    let children = children.borrow();
    html! {
        div class=(shared::build_classes(&["relative overflow-hidden", class])) {
            (children)
        }
    }
}

#[must_use]
/// Renders carousel control markup. Emits client-side event bindings for its controls.
pub fn CarouselControl(direction: &str, state_var: &str, class: &str) -> Markup {
    let is_prev = direction == shared::CAROUSEL_PREV;
    html! {
        button
            type="button"
            class=(maud::display(shared::class_list(&[
                "inline-flex items-center justify-center h-10 w-10 rounded-full bg-background/80 backdrop-blur hover:bg-background transition-colors duration-150",
                class,
            ])))
            data-on:click=(if is_prev { buildPrevClick(state_var) } else { buildNextClick(state_var) })
            aria-label=(if is_prev { shared::default_strings().carousel_prev_slide } else { shared::default_strings().carousel_next_slide })
        {
            svg xmlns="http://www.w3.org/2000/svg" width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" {
                @if is_prev {
                    path d="m15 18-6-6 6-6" {}
                } @else {
                    path d="m9 18 6-6-6-6" {}
                }
            }
        }
    }
}

#[must_use]
/// Renders carousel indicators markup. Emits client-side event bindings for its controls.
pub fn CarouselIndicators(total: i32, state_var: &str, class: &str) -> Markup {
    html! {
        div class=(maud::display(shared::class_list(&["flex items-center justify-center gap-2 mt-4", class]))) {
            @for index in 0..total {
                button
                    type="button"
                    class="w-2.5 h-2.5 rounded-full transition-colors duration-150"
                    data-class=(indicatorClassExpression(state_var, index))
                    data-on:click=(indicatorClickExpression(state_var, index))
                    aria-label=(maud::display(format_args!("Go to slide {}", index + 1)))
                {}
            }
        }
    }
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;

    #[test]
    /// Verifies helpers cover defaults builders and datastar expressions.
    fn helpers_cover_defaults_builders_and_datastar_expressions() {
        let props = CarouselProps::default();
        assert_eq!(props.items_per_view, 3);
        assert_eq!(props.items_per_view_md, 2);
        assert_eq!(props.items_per_view_sm, 1);
        assert_eq!(props.gap, "8");
        assert!(props.show_arrows);
        assert!(props.show_pagination);
        assert_eq!(props.arrow_position, "outside");
        assert!(!props.playback.auto_play);
        assert_eq!(props.auto_play_delay, 5000);
        assert!(props.playback.pause_on_hover);
        assert_eq!(props.state_var, "carouselState");
        assert_eq!(
            buildDatastarSignals("carouselState", 4).to_string(),
            "{carouselStateCurrent: 0, carouselStateTotal: 4}"
        );
        assert_eq!(
            buildPrevClick("carouselState").to_string(),
            "$carouselStateCurrent = ($carouselStateCurrent - 1 + $carouselStateTotal) % $carouselStateTotal"
        );
        assert_eq!(
            buildNextClick("carouselState").to_string(),
            "$carouselStateCurrent = ($carouselStateCurrent + 1) % $carouselStateTotal"
        );
        // Borrowed values format into caller storage and Maud's final output.
        /// Fixed-capacity formatter used to prove carousel scripts write into caller-provided storage.
        struct Sink {
            /// Fixed storage used to verify formatting without a growable string.
            bytes: [u8; 256],
            /// Number of initialized bytes currently written into the storage.
            len: usize,
        }
        impl std::fmt::Write for Sink {
            /// Copies formatted bytes into the remaining fixed buffer, returning an error on overflow.
            fn write_str(&mut self, value: &str) -> std::fmt::Result {
                let end = self.len.checked_add(value.len()).ok_or(std::fmt::Error)?;
                let destination = self.bytes.get_mut(self.len..end).ok_or(std::fmt::Error)?;
                destination.copy_from_slice(value.as_bytes());
                self.len = end;
                Ok(())
            }
        }
        let mut sink = Sink {
            bytes: [0; 256],
            len: 0,
        };
        assert!(std::fmt::write(&mut sink, format_args!("{}", buildPrevClick("slides"))).is_ok());
        let expected = b"$slidesCurrent = ($slidesCurrent - 1 + $slidesTotal) % $slidesTotal";
        assert_eq!(sink.bytes.get(..sink.len), Some(expected.as_slice()));
        let state = "s<&\"'";
        let borrowed = html! {div data-signals=(buildDatastarSignals(state, 3)) data-on:click=(buildNextClick(state)) {}};
        let owned = html! {div data-signals=(format!("{{{state}Current: 0, {state}Total: 3}}")) data-on:click=(format!("${state}Current = (${state}Current + 1) % ${state}Total")) {}};
        assert_eq!(borrowed.into_string(), owned.into_string());
        assert_eq!(
            buildItemVisibility("carouselState", 2).to_string(),
            "$carouselStateCurrent === 2"
        );
        assert_eq!(
            indicatorClickExpression("carouselState", 3).to_string(),
            "$carouselStateCurrent = 3"
        );
        assert_eq!(
            indicatorClassExpression("carouselState", 1).to_string(),
            "$carouselStateCurrent === 1 ? 'bg-primary' : 'bg-muted-foreground/30 hover:bg-muted-foreground/50'"
        );

        let built = CarouselProps::default()
            .with_auto_play(3000)
            .without_auto_play()
            .with_items_per_view(1, 3, 5)
            .with_navigation(false, true)
            .with_state_var("slides")
            .with_gap("4")
            .with_class("outer")
            .with_container_class("clip")
            .with_item_class("item")
            .with_attribute("data-testid", "carousel");
        assert!(!built.playback.auto_play);
        assert_eq!(built.auto_play_delay, 3000);
        assert_eq!(built.items_per_view_sm, 1);
        assert_eq!(built.items_per_view_md, 3);
        assert_eq!(built.items_per_view, 5);
        assert!(!built.show_arrows);
        assert!(built.show_pagination);
        assert_eq!(built.state_var, "slides");
        assert_eq!(built.gap, "4");
        assert_eq!(built.class, "outer");
        assert_eq!(built.container_class, "clip");
        assert_eq!(built.item_class, "item");
        assert_eq!(
            built
                .build_attributes()
                .get("data-testid")
                .map(String::as_str),
            Some("carousel")
        );
    }

    #[test]
    /// Verifies carousel renders children navigation pagination and attributes.
    fn carousel_renders_children_navigation_pagination_and_attributes() {
        let rendered = Carousel(
            &CarouselProps::default()
                .with_state_var("slides")
                .with_class("featured")
                .with_container_class("rounded")
                .with_attribute("id", "carousel")
                .with_attribute("data-testid", "carousel"),
            3,
            html! {
                (CarouselItem(0, "slides", "first", html! { "One" }))
                (CarouselItem(1, "slides", "", html! { "Two" }))
            },
        )
        .into_string();
        assert!(rendered.starts_with("<div class=\"carousel-wrapper featured\" data-signals=\"{slidesCurrent: 0, slidesTotal: 3}\" id=\"carousel\" data-testid=\"carousel\">"));
        assert!(rendered.contains(
            "<div class=\"relative overflow-hidden rounded\"><div class=\"carousel-items\">"
        ));
        assert!(rendered.contains("class=\"carousel-item first\" data-show=\"$slidesCurrent === 0\" style=\"display: none\">One</div>"));
        assert!(rendered.contains("class=\"carousel-item\" data-show=\"$slidesCurrent === 1\" style=\"display: none\">Two</div>"));
        assert!(rendered.contains("aria-label=\"Previous\""));
        assert!(rendered.contains(
            "data-on:click=\"$slidesCurrent = ($slidesCurrent - 1 + $slidesTotal) % $slidesTotal\""
        ));
        assert!(rendered.contains("aria-label=\"Next\""));
        assert!(
            rendered
                .contains("data-on:click=\"$slidesCurrent = ($slidesCurrent + 1) % $slidesTotal\"")
        );
        assert!(rendered.contains("role=\"tablist\" aria-label=\"Pagination\""));
        assert!(rendered.contains("data-on:click=\"$slidesCurrent = 2\""));
    }

    #[test]
    /// Verifies carousel supports hidden navigation and simple wrapper.
    fn carousel_supports_hidden_navigation_and_simple_wrapper() {
        let rendered = Carousel(
            &CarouselProps::default().with_navigation(false, false),
            1,
            html! { "Only" },
        )
        .into_string();
        assert!(
            rendered.contains("data-signals=\"{carouselStateCurrent: 0, carouselStateTotal: 1}\"")
        );
        assert!(!rendered.contains("aria-label=\"Previous\""));
        assert!(!rendered.contains("role=\"tablist\""));
        assert!(rendered.contains("<div class=\"carousel-items\">Only</div>"));

        let simple = SimpleCarousel(2, html! { "Slides" }).into_string();
        assert!(simple.contains("class=\"carousel-wrapper \""));
        assert!(
            simple.contains("data-signals=\"{carouselStateCurrent: 0, carouselStateTotal: 2}\"")
        );
        assert!(simple.contains("Slides"));
    }

    #[test]
    /// Verifies helper components render exact controls content and indicators.
    fn helper_components_render_exact_controls_content_and_indicators() {
        assert_eq!(
            CarouselContent("clip", html! { "Body" }).into_string(),
            "<div class=\"relative overflow-hidden clip\">Body</div>",
        );
        let prev = CarouselControl(shared::CAROUSEL_PREV, "slides", "edge").into_string();
        assert!(prev.starts_with("<button type=\"button\" class=\"inline-flex items-center justify-center h-10 w-10 rounded-full"));
        assert!(prev.contains("edge\" data-on:click=\"$slidesCurrent = ($slidesCurrent - 1 + $slidesTotal) % $slidesTotal\" aria-label=\"Previous slide\""));
        assert!(prev.contains("<path d=\"m15 18-6-6 6-6\"></path>"));

        let next = CarouselControl(shared::CAROUSEL_NEXT, "slides", "").into_string();
        assert!(next.contains("data-on:click=\"$slidesCurrent = ($slidesCurrent + 1) % $slidesTotal\" aria-label=\"Next slide\""));
        assert!(next.contains("<path d=\"m9 18 6-6-6-6\"></path>"));

        let indicators = CarouselIndicators(2, "slides", "dots").into_string();
        assert!(
            indicators
                .starts_with("<div class=\"flex items-center justify-center gap-2 mt-4 dots\">")
        );
        assert_eq!(indicators.matches("<button ").count(), 2);
        assert!(indicators.contains("data-class=\"$slidesCurrent === 0 ? 'bg-primary' : 'bg-muted-foreground/30 hover:bg-muted-foreground/50'\""));
        assert!(indicators.contains("data-on:click=\"$slidesCurrent = 1\""));
        assert!(indicators.contains("aria-label=\"Go to slide 2\""));
    }
}
