//! Videoplayer markup, configuration, and rendering helpers.

#![allow(non_snake_case)]

use crate::components::unstyled::playbutton::{PlayButton, PlayButtonProps};
use crate::components::unstyled::videocontainer::{VideoContainer, VideoContainerProps};
use crate::components::{ComponentInfo, shared};
use maud::{Markup, html};
use std::collections::BTreeMap;

/// Registry entries identifying the renderers exported by this module.
pub const COMPONENTS: &[ComponentInfo] = &[
    ComponentInfo {
        family: "unstyled",
        module: "videoplayer",
        name: "VideoPlayer",
    },
    ComponentInfo {
        family: "unstyled",
        module: "videoplayer",
        name: "SimpleVideoPlayer",
    },
];

#[derive(Clone, Debug, Eq, PartialEq)]
/// Configuration for rendering video player markup.
pub struct VideoPlayerProps {
    /// Source URL used to load the video.
    pub video_url: String,
    /// Video type used when rendering this component.
    pub video_type: String,
    /// Source URL used to load the thumbnail.
    pub thumbnail_url: String,
    /// Aspect ratio used when rendering this component.
    pub aspect_ratio: String,
    /// Whether to display play button.
    pub show_play_button: bool,
    /// Play button size used when rendering this component.
    pub play_button_size: &'static str,
    /// Play button color used when rendering this component.
    pub play_button_color: String,
    /// Client-side state-variable name used by generated interaction expressions.
    pub state_var: String,
    /// Container style used when rendering this component.
    pub container_style: String,
    /// Additional CSS classes merged into the rendered element's class list.
    pub class: String,
    /// Additional CSS classes for the container element.
    pub container_class: String,
    /// Additional named HTML attributes available to the renderer.
    pub attributes: BTreeMap<String, String>,
}

impl Default for VideoPlayerProps {
    /// Creates the initial property values with `show_play_button = true`, `play_button_size = shared::SIZE_LG`.
    fn default() -> Self {
        Self {
            video_url: String::new(),
            video_type: "youtube".to_string(),
            thumbnail_url: String::new(),
            aspect_ratio: "16/9".to_string(),
            show_play_button: true,
            play_button_size: shared::SIZE_LG,
            play_button_color: "blue-600".to_string(),
            state_var: "videoState".to_string(),
            container_style: "rounded".to_string(),
            class: String::new(),
            container_class: String::new(),
            attributes: BTreeMap::new(),
        }
    }
}

impl VideoPlayerProps {
    #[must_use]
    /// Sets `video_type`, `video_url` and returns the updated properties.
    pub fn with_youtube(mut self, video_id: impl Into<String>) -> Self {
        self.video_type = "youtube".to_string();
        self.video_url = format!("https://www.youtube.com/embed/{}", video_id.into());
        self
    }
    #[must_use]
    /// Sets `video_type`, `video_url` and returns the updated properties.
    pub fn with_vimeo(mut self, video_id: impl Into<String>) -> Self {
        self.video_type = "vimeo".to_string();
        self.video_url = format!("https://player.vimeo.com/video/{}", video_id.into());
        self
    }
    #[must_use]
    /// Sets `video_type`, `video_url` and returns the updated properties.
    pub fn with_direct(mut self, url: impl Into<String>) -> Self {
        self.video_type = "direct".to_string();
        self.video_url = url.into();
        self
    }
    #[must_use]
    /// Sets `video_url` and returns the updated properties.
    pub fn with_video_url(mut self, value: impl Into<String>) -> Self {
        self.video_url = value.into();
        self
    }
    #[must_use]
    /// Sets `thumbnail_url` and returns the updated properties.
    pub fn with_thumbnail(mut self, value: impl Into<String>) -> Self {
        self.thumbnail_url = value.into();
        self
    }
    #[must_use]
    /// Sets `aspect_ratio` and returns the updated properties.
    pub fn with_aspect_ratio(mut self, value: impl Into<String>) -> Self {
        self.aspect_ratio = value.into();
        self
    }
    #[must_use]
    /// Sets `container_style` and returns the updated properties.
    pub fn with_container_style(mut self, value: impl Into<String>) -> Self {
        self.container_style = value.into();
        self
    }
    #[must_use]
    /// Sets `state_var` and returns the updated properties. Client-side state-variable name used by generated interaction expressions.
    pub fn with_state_var(mut self, value: impl Into<String>) -> Self {
        self.state_var = value.into();
        self
    }
    #[must_use]
    /// Sets `show_play_button` and returns the updated properties.
    pub const fn with_show_play_button(mut self, value: bool) -> Self {
        self.show_play_button = value;
        self
    }
    #[must_use]
    /// Sets `play_button_size` and returns the updated properties.
    pub const fn with_play_button_size(mut self, value: &'static str) -> Self {
        self.play_button_size = value;
        self
    }
    #[must_use]
    /// Sets `play_button_color` and returns the updated properties.
    pub fn with_play_button_color(mut self, value: impl Into<String>) -> Self {
        self.play_button_color = value.into();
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

#[must_use]
/// Computes build datastar signals for the component's markup or client-side bindings.
pub fn buildDatastarSignals(props: &VideoPlayerProps) -> String {
    format!("{{{}Playing: false}}", props.state_var)
}
#[must_use]
/// Computes build playing expr for the component's markup or client-side bindings.
pub fn buildPlayingExpr(props: &VideoPlayerProps) -> String {
    format!("${}Playing", props.state_var)
}
#[must_use]
/// Computes build not playing expr for the component's markup or client-side bindings.
pub fn buildNotPlayingExpr(props: &VideoPlayerProps) -> String {
    format!("!${}Playing", props.state_var)
}
#[must_use]
/// Computes build play expr for the component's markup or client-side bindings.
pub fn buildPlayExpr(props: &VideoPlayerProps) -> String {
    format!("${}Playing = true", props.state_var)
}
#[must_use]
/// Computes build iframe src expr for the component's markup or client-side bindings.
pub fn buildIframeSrcExpr(props: &VideoPlayerProps) -> String {
    format!(
        "${}Playing ? '{}?autoplay=1' : ''",
        props.state_var, props.video_url
    )
}

#[must_use]
/// Renders video player markup. Initializes the client-side signals used by its bindings. Emits client-side event bindings for its controls.
pub fn VideoPlayer(props: &VideoPlayerProps) -> Markup {
    let attrs = &props.attributes;
    html! {
        div
            data-signals=(maud::display(format_args!("{{{}Playing: false}}", props.state_var)))
            class=(&props.class)
            id=[shared::attr_value(attrs, "id")]
            data-testid=[shared::attr_value(attrs, "data-testid")]
        {
            (VideoContainer(&VideoContainerProps::default()
                .with_aspect_ratio(&props.aspect_ratio)
                .with_container_style(&props.container_style)
                .with_container_class(&props.container_class),
                html! {
                    @if props.show_play_button {
                        div
                            class="absolute inset-0 flex items-center justify-center cursor-pointer z-10"
                            data-show=(maud::display(format_args!("!${}Playing", props.state_var)))
                            data-on:click=(maud::display(format_args!("${}Playing = true", props.state_var)))
                        {
                            (PlayButton(&PlayButtonProps::default()
                                .with_size(props.play_button_size)
                                .with_color(&props.play_button_color)
                                .with_on_click(buildPlayExpr(props))))
                        }
                    }
                    div
                        class="absolute inset-0 transition-opacity duration-300"
                        data-show=(maud::display(format_args!("${}Playing", props.state_var)))
                        style="display: none"
                    {
                        iframe
                            class="w-full h-full rounded-xl"
                            frameborder="0"
                            allow="accelerometer; autoplay; clipboard-write; encrypted-media; gyroscope; picture-in-picture"
                            allowfullscreen
                            data-attr:src=(maud::display(format_args!(
                                "${}Playing ? '{}?autoplay=1' : ''",
                                props.state_var, props.video_url
                            )))
                        {}
                    }
                }))
        }
    }
}

#[must_use]
/// Renders simple video player markup.
pub fn SimpleVideoPlayer(youtube_id: &str) -> Markup {
    VideoPlayer(&VideoPlayerProps::default().with_youtube(youtube_id))
}

#[cfg(test)]
/// Rendering and property contract checks for this module.
mod tests {
    use super::*;

    #[test]
    /// Verifies helpers cover defaults builders and expressions.
    fn helpers_cover_defaults_builders_and_expressions() {
        let props = VideoPlayerProps::default();
        assert_eq!(props.video_type, "youtube");
        assert_eq!(props.aspect_ratio, "16/9");
        assert!(props.show_play_button);
        assert_eq!(props.play_button_size, shared::SIZE_LG);
        assert_eq!(props.play_button_color, "blue-600");
        assert_eq!(props.state_var, "videoState");
        assert_eq!(props.container_style, "rounded");
        assert_eq!(buildDatastarSignals(&props), "{videoStatePlaying: false}");
        assert_eq!(buildPlayingExpr(&props), "$videoStatePlaying");
        assert_eq!(buildNotPlayingExpr(&props), "!$videoStatePlaying");
        assert_eq!(buildPlayExpr(&props), "$videoStatePlaying = true");
        assert_eq!(
            buildIframeSrcExpr(&props),
            "$videoStatePlaying ? '?autoplay=1' : ''"
        );

        let built = VideoPlayerProps::default()
            .with_youtube("abc")
            .with_vimeo("vimeo")
            .with_direct("/video.mp4")
            .with_video_url("/custom")
            .with_thumbnail("/thumb.jpg")
            .with_aspect_ratio("1/1")
            .with_container_style("elevated")
            .with_state_var("player")
            .with_show_play_button(false)
            .with_play_button_size(shared::SIZE_SM)
            .with_play_button_color("primary")
            .with_class("outer")
            .with_container_class("inner")
            .with_attribute("data-testid", "player");
        assert_eq!(built.video_type, "direct");
        assert_eq!(built.video_url, "/custom");
        assert_eq!(built.thumbnail_url, "/thumb.jpg");
        assert_eq!(built.aspect_ratio, "1/1");
        assert_eq!(built.container_style, "elevated");
        assert_eq!(built.state_var, "player");
        assert!(!built.show_play_button);
        assert_eq!(built.play_button_size, shared::SIZE_SM);
        assert_eq!(built.play_button_color, "primary");
        assert_eq!(built.class, "outer");
        assert_eq!(built.container_class, "inner");
        assert_eq!(
            built
                .build_attributes()
                .get("data-testid")
                .map(String::as_str),
            Some("player")
        );
        assert_eq!(
            buildIframeSrcExpr(&built),
            "$playerPlaying ? '/custom?autoplay=1' : ''"
        );
        assert_eq!(
            VideoPlayerProps::default().with_youtube("yt").video_url,
            "https://www.youtube.com/embed/yt"
        );
        assert_eq!(
            VideoPlayerProps::default().with_vimeo("42").video_url,
            "https://player.vimeo.com/video/42"
        );
    }

    #[test]
    /// Verifies video player renders overlay iframe container and datastar.
    fn video_player_renders_overlay_iframe_container_and_datastar() {
        let rendered = VideoPlayer(
            &VideoPlayerProps::default()
                .with_youtube("abc")
                .with_state_var("player")
                .with_class("wrap")
                .with_container_class("inner")
                .with_attribute("data-testid", "video"),
        )
        .into_string();
        assert!(rendered.starts_with(
            "<div data-signals=\"{playerPlaying: false}\" class=\"wrap\" data-testid=\"video\">"
        ));
        assert!(
            rendered.contains(
                "video-container relative overflow-hidden rounded-2xl aspect-video inner"
            )
        );
        assert!(rendered.contains("class=\"absolute inset-0 flex items-center justify-center cursor-pointer z-10\" data-show=\"!$playerPlaying\" data-on:click=\"$playerPlaying = true\""));
        assert!(rendered.contains("aria-label=\"Play video\""));
        assert!(rendered.contains("data-on:click=\"$playerPlaying = true\""));
        assert!(rendered.contains("class=\"absolute inset-0 transition-opacity duration-300\" data-show=\"$playerPlaying\" style=\"display: none\""));
        assert!(rendered.contains("allowfullscreen data-attr:src=\"$playerPlaying ? 'https://www.youtube.com/embed/abc?autoplay=1' : ''\""));
    }

    #[test]
    /// Verifies video player can hide play button and simple player uses youtube.
    fn video_player_can_hide_play_button_and_simple_player_uses_youtube() {
        let no_overlay = VideoPlayer(
            &VideoPlayerProps::default()
                .with_direct("/movie.mp4")
                .with_show_play_button(false),
        )
        .into_string();
        assert!(!no_overlay.contains("cursor-pointer z-10"));
        assert!(
            no_overlay
                .contains("data-attr:src=\"$videoStatePlaying ? '/movie.mp4?autoplay=1' : ''\"")
        );

        let simple = SimpleVideoPlayer("xyz").into_string();
        assert!(simple.contains("https://www.youtube.com/embed/xyz?autoplay=1"));
        assert!(simple.contains("data-signals=\"{videoStatePlaying: false}\""));
    }
}
