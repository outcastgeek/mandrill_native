//! Activityfeed markup, configuration, and rendering helpers.

#![allow(non_snake_case)]

use crate::components::{ComponentInfo, shared};
use maud::{Markup, html};
use std::collections::BTreeMap;

/// Token selecting connected (`connected`).
pub const CONNECTED: &str = "connected";
/// Token selecting connecting (`connecting`).
pub const CONNECTING: &str = "connecting";
/// Token selecting disconnected (`disconnected`).
pub const DISCONNECTED: &str = "disconnected";

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "unstyled",
        module: "activityfeed",
        name: "ActivityItem",
    },
    ComponentInfo {
        family: "unstyled",
        module: "activityfeed",
        name: "activityItemContent",
    },
    ComponentInfo {
        family: "unstyled",
        module: "activityfeed",
        name: "ActivityFeed",
    },
    ComponentInfo {
        family: "unstyled",
        module: "activityfeed",
        name: "SimpleActivityFeed",
    },
];

#[derive(Clone, Debug, Default, Eq, PartialEq)]
/// Configuration for rendering activity item markup.
pub struct ActivityItemProps {
    /// DOM identifier used to associate this element with labels and controls.
    pub id: String,
    /// Username used when rendering this component.
    pub username: String,
    /// Avatar initial used when rendering this component.
    pub avatar_initial: String,
    /// Source URL used to load the avatar.
    pub avatar_src: String,
    /// Action associated with the component or form submission.
    pub action: String,
    /// Browsing context in which a link destination opens.
    pub target: String,
    /// Timestamp used when rendering this component.
    pub timestamp: String,
    /// Navigation destination emitted on the rendered link.
    pub href: String,
    /// Icon used when rendering this component.
    pub icon: String,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
}

impl ActivityItemProps {
    #[must_use]
    /// Sets `id` and returns the updated properties. DOM identifier used to associate this element with labels and controls.
    pub fn with_id(mut self, value: impl Into<String>) -> Self {
        self.id = value.into();
        self
    }
    #[must_use]
    /// Sets `username` and returns the updated properties.
    pub fn with_username(mut self, value: impl Into<String>) -> Self {
        self.username = value.into();
        self
    }
    #[must_use]
    /// Sets `avatar_initial` and returns the updated properties.
    pub fn with_avatar_initial(mut self, value: impl Into<String>) -> Self {
        self.avatar_initial = value.into();
        self
    }
    #[must_use]
    /// Sets `avatar_src` and returns the updated properties.
    pub fn with_avatar_src(mut self, value: impl Into<String>) -> Self {
        self.avatar_src = value.into();
        self
    }
    #[must_use]
    /// Sets `action` and returns the updated properties. Action associated with the component or form submission.
    pub fn with_action(mut self, value: impl Into<String>) -> Self {
        self.action = value.into();
        self
    }
    #[must_use]
    /// Sets `target` and returns the updated properties. Browsing context in which a link destination opens.
    pub fn with_target(mut self, value: impl Into<String>) -> Self {
        self.target = value.into();
        self
    }
    #[must_use]
    /// Sets `timestamp` and returns the updated properties.
    pub fn with_timestamp(mut self, value: impl Into<String>) -> Self {
        self.timestamp = value.into();
        self
    }
    #[must_use]
    /// Sets `href` and returns the updated properties. Navigation destination emitted on the rendered link.
    pub fn with_href(mut self, value: impl Into<String>) -> Self {
        self.href = value.into();
        self
    }
    #[must_use]
    /// Sets `icon` and returns the updated properties.
    pub fn with_icon(mut self, value: impl Into<String>) -> Self {
        self.icon = value.into();
        self
    }
    #[must_use]
    /// Sets `class` and returns the updated properties. Additional CSS classes merged into the rendered element's class list.
    pub fn with_class(mut self, value: impl Into<String>) -> Self {
        self.class = value.into();
        self
    }
    #[must_use]
    /// Adds or replaces one named attribute and returns the updated properties.
    pub fn with_attribute(mut self, name: impl Into<String>, value: impl Into<String>) -> Self {
        self.attributes.insert(name.into(), value.into());
        self
    }

    #[must_use]
    /// Computes classes from `class`.
    pub fn build_classes(&self) -> String {
        shared::build_classes(&[
            "flex items-center gap-3 p-3 rounded-lg hover:bg-muted transition-colors duration-150",
            self.class.as_str(),
        ])
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        self.attributes.clone()
    }

    #[must_use]
    /// Returns avatar initial for the current component configuration.
    pub fn get_avatar_initial(&self) -> String {
        if !self.avatar_initial.is_empty() {
            self.avatar_initial.clone()
        } else if let Some(ch) = self.username.chars().next() {
            ch.to_string()
        } else {
            "?".to_string()
        }
    }
}

#[derive(Clone, Debug, Eq, PartialEq)]
/// Configuration for rendering activity feed markup.
pub struct ActivityFeedProps {
    /// Title used when rendering this component.
    pub title: String,
    /// Ordered items rendered by this component.
    pub items: Vec<ActivityItemProps>,
    /// Online count used when rendering this component.
    pub online_count: i32,
    /// Connection status used when rendering this component.
    pub connection_status: &'static str,
    /// Whether to display typing indicator.
    pub show_typing_indicator: bool,
    /// Empty message used when rendering this component.
    pub empty_message: String,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
}

impl Default for ActivityFeedProps {
    /// Creates the initial property values with `online_count = 0`, `show_typing_indicator = false`.
    fn default() -> Self {
        Self {
            title: String::new(),
            items: Vec::new(),
            online_count: 0,
            connection_status: CONNECTED,
            show_typing_indicator: false,
            empty_message: String::new(),
            class: String::new(),
            attributes: BTreeMap::new(),
        }
    }
}

impl ActivityFeedProps {
    #[must_use]
    /// Sets `title` and returns the updated properties.
    pub fn with_title(mut self, value: impl Into<String>) -> Self {
        self.title = value.into();
        self
    }
    #[must_use]
    /// Sets `items` and returns the updated properties.
    pub fn with_items(mut self, value: Vec<ActivityItemProps>) -> Self {
        self.items = value;
        self
    }
    #[must_use]
    /// Sets `online_count` and returns the updated properties.
    pub const fn with_online_count(mut self, value: i32) -> Self {
        self.online_count = value;
        self
    }
    #[must_use]
    /// Sets `connection_status` and returns the updated properties.
    pub const fn with_connection_status(mut self, value: &'static str) -> Self {
        self.connection_status = value;
        self
    }
    #[must_use]
    /// Sets `show_typing_indicator` and returns the updated properties.
    pub const fn with_show_typing_indicator(mut self, value: bool) -> Self {
        self.show_typing_indicator = value;
        self
    }
    #[must_use]
    /// Sets `empty_message` and returns the updated properties.
    pub fn with_empty_message(mut self, value: impl Into<String>) -> Self {
        self.empty_message = value.into();
        self
    }
    #[must_use]
    /// Sets `class` and returns the updated properties. Additional CSS classes merged into the rendered element's class list.
    pub fn with_class(mut self, value: impl Into<String>) -> Self {
        self.class = value.into();
        self
    }
    #[must_use]
    /// Adds or replaces one named attribute and returns the updated properties.
    pub fn with_attribute(mut self, name: impl Into<String>, value: impl Into<String>) -> Self {
        self.attributes.insert(name.into(), value.into());
        self
    }

    #[must_use]
    /// Computes classes from `class`.
    pub fn build_classes(&self) -> String {
        shared::build_classes(&[
            "flex flex-col rounded-xl border border-border",
            self.class.as_str(),
        ])
    }

    #[must_use]
    /// Builds attributes from component configuration and supplied attribute values.
    pub fn build_attributes(&self) -> BTreeMap<String, String> {
        self.attributes.clone()
    }

    #[must_use]
    /// Returns connection status text for the current component configuration.
    pub fn get_connection_status_text(&self) -> &'static str {
        match self.connection_status {
            CONNECTED => "Connected",
            CONNECTING => "Connecting...",
            DISCONNECTED => "Disconnected",
            _ => "Unknown status",
        }
    }
}

#[must_use]
/// Format online count for the component's rendered output.
pub fn formatOnlineCount(count: i32) -> String {
    if count == 1 {
        "1 online".to_string()
    } else {
        format!("{count} online")
    }
}

#[must_use]
/// Computes feed title for the component's markup or client-side bindings.
pub fn feedTitle(props: &ActivityFeedProps) -> String {
    if props.title.is_empty() {
        "Activity".to_string()
    } else {
        props.title.clone()
    }
}

#[must_use]
/// Computes feed empty message for the component's markup or client-side bindings.
pub fn feedEmptyMessage(props: &ActivityFeedProps) -> String {
    if props.empty_message.is_empty() {
        "Waiting for activity".to_string()
    } else {
        props.empty_message.clone()
    }
}

/// Computes attr for the component's markup or client-side bindings.
fn attr<'a>(attrs: &'a BTreeMap<String, String>, name: &str) -> Option<&'a str> {
    shared::attr_value(attrs, name)
}

/// Renders activity item markup with an extra trailing class appended without cloning `props`.
pub(crate) fn render_activity_item_with_extra_class(
    props: &ActivityItemProps,
    extra_class: &str,
) -> Markup {
    let class_parts = [
        "flex items-center gap-3 p-3 rounded-lg hover:bg-muted transition-colors duration-150",
        props.class.as_str(),
        extra_class,
    ];
    if props.href.is_empty() {
        html! {
            div
                id=[shared::optional_attr(&props.id)]
                class=(shared::render_classes(&class_parts))
                data-testid=[attr(&props.attributes, "data-testid")]
                data-on:click=[attr(&props.attributes, "data-on:click")]
            {
                (activityItemContent(props))
            }
        }
    } else {
        html! {
            a
                href=(&props.href)
                id=[shared::optional_attr(&props.id)]
                class=(shared::render_classes(&class_parts))
                data-testid=[attr(&props.attributes, "data-testid")]
                data-on:click=[attr(&props.attributes, "data-on:click")]
            {
                (activityItemContent(props))
            }
        }
    }
}

#[must_use]
/// Renders activity item markup. Emits client-side event bindings for its controls.
pub fn ActivityItem(props: &ActivityItemProps) -> Markup {
    render_activity_item_with_extra_class(props, "")
}

#[must_use]
/// Computes activity item content for the component's markup or client-side bindings.
pub fn activityItemContent(props: &ActivityItemProps) -> Markup {
    html! {
        @if !props.icon.is_empty() {
            span class="text-lg flex-shrink-0" { (&props.icon) }
        }
        @if !props.avatar_src.is_empty() {
            img src=(&props.avatar_src) alt=(&props.username) class="w-8 h-8 rounded-full object-cover flex-shrink-0";
        } @else {
            div class="w-8 h-8 rounded-full bg-accent flex items-center justify-center text-accent-foreground text-xs font-medium flex-shrink-0" {
                @if !props.avatar_initial.is_empty() {
                    (&props.avatar_initial)
                } @else if let Some(ch) = props.username.chars().next() {
                    (maud::display(ch))
                } @else {
                    "?"
                }
            }
        }
        div class="flex-1 min-w-0" {
            p class="text-sm" {
                span class="font-medium" { (&props.username) }
                span class="text-muted-foreground" { " " (&props.action) }
                @if !props.target.is_empty() {
                    span class="font-medium" { " " (&props.target) }
                }
            }
        }
        span class="text-xs text-muted-foreground flex-shrink-0" { (&props.timestamp) }
        @if !props.href.is_empty() {
            svg xmlns="http://www.w3.org/2000/svg" width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" class="text-muted-foreground flex-shrink-0" {
                path d="m9 18 6-6-6-6" {}
            }
        }
    }
}

/// Renders activity feed markup with an extra trailing class appended without cloning `props`.
pub(crate) fn render_activity_feed_with_extra_class(
    props: &ActivityFeedProps,
    extra_class: &str,
    children: impl std::borrow::Borrow<Markup>,
) -> Markup {
    let children = children.borrow();
    let class_parts = [
        "flex flex-col rounded-xl border border-border",
        props.class.as_str(),
        extra_class,
    ];
    let title = if props.title.is_empty() {
        "Activity"
    } else {
        props.title.as_str()
    };
    let empty_message = if props.empty_message.is_empty() {
        "Waiting for activity"
    } else {
        props.empty_message.as_str()
    };
    html! {
        div
            class=(shared::render_classes(&class_parts))
            data-testid=[attr(&props.attributes, "data-testid")]
            data-on:click=[attr(&props.attributes, "data-on:click")]
        {
            div class="flex items-center justify-between p-4 border-b border-border" {
                h3 class="font-semibold" { (title) }
                @if props.online_count > 0 {
                    div class="flex items-center gap-2 text-sm text-muted-foreground" {
                        span class="relative flex h-2 w-2" {
                            span class="animate-ping absolute inline-flex h-full w-full rounded-full bg-success opacity-75" {}
                            span class="relative inline-flex rounded-full h-2 w-2 bg-success" {}
                        }
                        span { (props.online_count) " online" }
                    }
                }
            }
            div class="px-4 py-2 text-sm text-muted-foreground border-b border-border" {
                (props.get_connection_status_text())
            }
            div class="flex-1 overflow-y-auto p-2 space-y-1 min-h-[200px]" {
                @if props.items.is_empty() {
                    div class="flex flex-col items-center justify-center h-full text-muted-foreground py-8" {
                        p class="text-sm" { (empty_message) }
                    }
                } @else {
                    @for item in &props.items {
                        (ActivityItem(item))
                    }
                }
            }
            @if props.show_typing_indicator {
                div class="px-4 py-3 border-t border-border" {
                    div class="flex items-center gap-2 text-sm text-muted-foreground" {
                        div class="flex gap-1" {
                            span class="w-2 h-2 bg-muted-foreground rounded-full animate-bounce" style="animation-delay: 0ms" {}
                            span class="w-2 h-2 bg-muted-foreground rounded-full animate-bounce" style="animation-delay: 150ms" {}
                            span class="w-2 h-2 bg-muted-foreground rounded-full animate-bounce" style="animation-delay: 300ms" {}
                        }
                        span { "Someone is typing..." }
                    }
                }
            }
            (children)
        }
    }
}

#[must_use]
/// Renders activity feed markup. Emits client-side event bindings for its controls.
pub fn ActivityFeed(
    props: &ActivityFeedProps,
    children: impl std::borrow::Borrow<Markup>,
) -> Markup {
    render_activity_feed_with_extra_class(props, "", children)
}

#[must_use]
/// Renders simple activity feed markup.
pub fn SimpleActivityFeed(title: &str, items: Vec<ActivityItemProps>, class: &str) -> Markup {
    ActivityFeed(
        &ActivityFeedProps::default()
            .with_title(title)
            .with_items(items)
            .with_class(class),
        html! {},
    )
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;

    #[test]
    /// Verifies item helpers cover defaults classes attrs and avatar initials.
    fn item_helpers_cover_defaults_classes_attrs_and_avatar_initials() {
        let props = ActivityItemProps::default();
        assert_eq!(props.get_avatar_initial(), "?");
        assert_eq!(
            props.build_classes(),
            "flex items-center gap-3 p-3 rounded-lg hover:bg-muted transition-colors duration-150"
        );

        let props = ActivityItemProps::default()
            .with_id("a1")
            .with_username("Élodie")
            .with_avatar_initial("E")
            .with_avatar_src("/avatar.png")
            .with_action("created")
            .with_target("a note")
            .with_timestamp("1m")
            .with_href("/activity/1")
            .with_icon("✓")
            .with_class("extra")
            .with_attribute("data-testid", "activity");
        assert_eq!(props.get_avatar_initial(), "E");
        assert!(props.build_classes().ends_with("extra"));
        assert_eq!(
            props
                .build_attributes()
                .get("data-testid")
                .map(String::as_str),
            Some("activity")
        );

        let fallback = ActivityItemProps::default().with_username("Alice");
        assert_eq!(fallback.get_avatar_initial(), "A");
    }

    #[test]
    /// Verifies feed helpers cover status counts titles and attrs.
    fn feed_helpers_cover_status_counts_titles_and_attrs() {
        assert_eq!(formatOnlineCount(1), "1 online");
        assert_eq!(formatOnlineCount(3), "3 online");
        let default_props = ActivityFeedProps::default();
        assert_eq!(default_props.connection_status, CONNECTED);
        assert_eq!(default_props.get_connection_status_text(), "Connected");
        assert_eq!(feedTitle(&default_props), "Activity");
        assert_eq!(feedEmptyMessage(&default_props), "Waiting for activity");
        assert_eq!(
            ActivityFeedProps::default()
                .with_connection_status(CONNECTING)
                .get_connection_status_text(),
            "Connecting..."
        );
        assert_eq!(
            ActivityFeedProps::default()
                .with_connection_status(DISCONNECTED)
                .get_connection_status_text(),
            "Disconnected"
        );
        assert_eq!(
            ActivityFeedProps::default()
                .with_connection_status("weird")
                .get_connection_status_text(),
            "Unknown status"
        );

        let props = ActivityFeedProps::default()
            .with_title("Recent")
            .with_empty_message("Nothing")
            .with_online_count(4)
            .with_show_typing_indicator(true)
            .with_class("panel")
            .with_attribute("data-testid", "feed");
        assert!(props.build_classes().contains("panel"));
        assert_eq!(feedTitle(&props), "Recent");
        assert_eq!(feedEmptyMessage(&props), "Nothing");
        assert_eq!(
            props
                .build_attributes()
                .get("data-testid")
                .map(String::as_str),
            Some("feed")
        );
    }

    #[test]
    /// Verifies activity items render link plain avatar icon target and escape content.
    fn activity_items_render_link_plain_avatar_icon_target_and_escape_content() {
        let linked = ActivityItemProps::default()
            .with_id("a1")
            .with_username("<Alice>")
            .with_avatar_src("/avatar.png")
            .with_action("opened")
            .with_target("<Doc>")
            .with_timestamp("now")
            .with_href("/a")
            .with_icon("★")
            .with_attribute("data-testid", "activity");
        let html = ActivityItem(&linked).into_string();
        assert!(html.starts_with("<a href=\"/a\" id=\"a1\" class=\"flex items-center"));
        assert!(html.contains("data-testid=\"activity\""));
        assert!(html.contains("<span class=\"text-lg flex-shrink-0\">★</span>"));
        assert!(html.contains("<img src=\"/avatar.png\" alt=\"&lt;Alice&gt;\""));
        assert!(html.contains("<span class=\"font-medium\">&lt;Alice&gt;</span>"));
        assert!(html.contains("<span class=\"font-medium\"> &lt;Doc&gt;</span>"));
        assert!(
            html.contains("<span class=\"text-xs text-muted-foreground flex-shrink-0\">now</span>")
        );
        assert!(html.contains("<path d=\"m9 18 6-6-6-6\"></path>"));

        let plain = ActivityItem(
            &ActivityItemProps::default()
                .with_username("Bob")
                .with_action("joined"),
        )
        .into_string();
        assert!(plain.starts_with("<div class=\"flex items-center"));
        assert!(plain.contains(">B</div>"));
        assert!(!plain.contains("<a href="));
    }

    #[test]
    /// Verifies activity feed renders items empty state typing status and children.
    fn activity_feed_renders_items_empty_state_typing_status_and_children() {
        let item = ActivityItemProps::default()
            .with_username("Alice")
            .with_action("joined");
        let props = ActivityFeedProps::default()
            .with_title("Recent")
            .with_items(vec![item])
            .with_online_count(2)
            .with_connection_status(CONNECTING)
            .with_show_typing_indicator(true)
            .with_class("extra")
            .with_attribute("data-testid", "feed");
        let html = ActivityFeed(&props, html! { footer { "Child" } }).into_string();
        assert!(
            html.starts_with("<div class=\"flex flex-col rounded-xl border border-border extra\"")
        );
        assert!(html.contains("data-testid=\"feed\""));
        assert!(html.contains("<h3 class=\"font-semibold\">Recent</h3>"));
        assert!(html.contains("<span>2 online</span>"));
        assert!(html.contains("Connecting..."));
        assert!(html.contains("Someone is typing..."));
        assert!(html.contains("<footer>Child</footer>"));

        let empty = ActivityFeed(
            &ActivityFeedProps::default().with_empty_message("No activity"),
            html! {},
        )
        .into_string();
        assert!(empty.contains("<p class=\"text-sm\">No activity</p>"));

        let simple = SimpleActivityFeed("Simple", Vec::new(), "simple-class").into_string();
        assert!(simple.contains("Simple"));
        assert!(simple.contains("simple-class"));
    }
}
