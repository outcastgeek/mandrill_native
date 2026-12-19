//! `effect_html` + `@ui-sdk/web` components for hero, embedded, video, and carousel content media.

use super::render::{MediaRenderContext, first, non_empty};
use super::{
    ContentMediaDetailSectionProps, ContentVideoDetailSectionProps, EmbeddedMediaProps,
    HeroMediaProps, MediaSlideDeckProps, MediaSlideItem, MediaSlideSectionProps, VideoPlayerProps,
    media_preview_frame, media_type_badge, provider_chip,
};
use effect_html::ui_sdk::{UiCarousel, UiCarouselItem, UiLinkButton};
use effect_html::{SharedHtml, html};

#[must_use]
/// Render the video-player custom element only for a nonblank URL.
pub fn video_player_block(p: &VideoPlayerProps) -> SharedHtml {
    let url = p.url.trim();
    if url.is_empty() {
        return SharedHtml::empty();
    }
    let url = url.to_owned();
    let title = p.title.clone();
    let provider = p.provider.clone();
    let thumbnail = p.thumbnail.clone();
    let description = p.description.clone();
    let extra_class = p.class.trim().to_owned();
    SharedHtml::from_node(html! {
        @let class_opt = non_empty(&extra_class);
        section data-cms-part="media-video-player" class=[class_opt] {
            video-player
                url=(url)
                title=(title)
                provider=(provider)
                thumbnail=(thumbnail)
                description=(description)
            {}
        }
    })
}

#[must_use]
/// Load the supplied media player client asset as a JavaScript module.
pub fn media_player_client_script(asset_url: &str) -> SharedHtml {
    let asset_url = asset_url.trim();
    if asset_url.is_empty() {
        return SharedHtml::empty();
    }
    let asset_url = asset_url.to_owned();
    SharedHtml::from_node(html! {
        script type="module" src=(asset_url);
    })
}

#[must_use]
/// Render the optional prepared video player when present.
pub fn content_video_detail_section(p: &ContentVideoDetailSectionProps) -> SharedHtml {
    p.video
        .as_ref()
        .map_or_else(SharedHtml::empty, video_player_block)
}

#[must_use]
/// Render the optional hero followed by the prepared media slide section.
pub fn content_media_detail_section(
    c: MediaRenderContext<'_>,
    p: &ContentMediaDetailSectionProps,
) -> SharedHtml {
    let hero = p.hero.as_ref().map(hero_media_block);
    let slides = media_slide_section(
        c,
        &MediaSlideSectionProps {
            title: p.slide_title.clone(),
            eyebrow: p.slide_eyebrow.clone(),
            subtitle: p.slide_subtitle.clone(),
            state_var: p.slide_state_var.clone(),
            items: p.slides.clone(),
        },
    );
    SharedHtml::from_node(html! {
        @if let Some(hero_node) = &hero {
            (hero_node)
        }
        (slides)
    })
}

#[must_use]
/// Render image or video hero media, omitting unsupported kinds.
pub fn hero_media_block(p: &HeroMediaProps) -> SharedHtml {
    match p.kind.trim().to_ascii_lowercase().as_str() {
        "video" => video_player_block(&VideoPlayerProps {
            url: p.url.clone(),
            title: p.title.clone(),
            provider: p.provider.clone(),
            thumbnail: p.thumbnail.clone(),
            description: p.description.clone(),
            ..Default::default()
        }),
        "image" => {
            let url = p.url.trim();
            if url.is_empty() {
                return SharedHtml::empty();
            }
            let url = url.to_owned();
            let alt = first(&[&p.alt, &p.title]).to_owned();
            SharedHtml::from_node(html! {
                figure data-cms-part="media-figure" data-variant="hero" data-media-kind="image" {
                    img src=(url) alt=(alt) loading="eager" data-cms-part="media-hero-image";
                }
            })
        }
        _ => SharedHtml::empty(),
    }
}

#[must_use]
/// Render image or video embedded media with optional caption, omitting unsupported kinds.
pub fn embedded_media_block(p: &EmbeddedMediaProps) -> SharedHtml {
    match p.kind.trim().to_ascii_lowercase().as_str() {
        "video" => {
            let player = video_player_block(&VideoPlayerProps {
                url: p.url.clone(),
                title: p.title.clone(),
                provider: p.provider.clone(),
                thumbnail: p.thumbnail.clone(),
                description: p.description.clone(),
                ..Default::default()
            });
            let caption = p.caption.trim().to_owned();
            SharedHtml::from_node(html! {
                figure data-cms-part="media-figure" data-media-kind="video" {
                    (player)
                    @if !caption.is_empty() {
                        figcaption data-cms-part="media-caption" { (caption) }
                    }
                }
            })
        }
        "image" => {
            let url = p.url.trim().to_owned();
            let alt = first(&[&p.alt, &p.title]).to_owned();
            let caption = p.caption.trim().to_owned();
            SharedHtml::from_node(html! {
                figure data-cms-part="media-figure" data-media-kind="image" {
                    img src=(url) alt=(alt) loading="lazy" data-cms-part="media-image";
                    @if !caption.is_empty() {
                        figcaption data-cms-part="media-caption" { (caption) }
                    }
                }
            })
        }
        _ => SharedHtml::empty(),
    }
}

#[must_use]
/// Render one item as a semantic card or multiple items through `@ui-sdk/web` `<ui-carousel>`.
pub fn media_slide_deck(c: MediaRenderContext<'_>, p: &MediaSlideDeckProps) -> SharedHtml {
    if p.items.is_empty() {
        return SharedHtml::empty();
    }
    if let [item] = p.items.as_slice() {
        return media_single_item_card(c, item);
    }
    let state = first(&[&p.state_var, "mediaSlide"]).to_owned();
    let carousel_label = translated_or(c, "media.slides.carousel_label", "Media slides");
    let prev_label = translated_or(c, "common.pagination.previous", "Previous slide");
    let next_label = translated_or(c, "common.pagination.next", "Next slide");
    let slides: Vec<SharedHtml> = p
        .items
        .iter()
        .map(|item| media_slide_panel(c, item))
        .collect();
    SharedHtml::from_node(html! {
        UiCarousel
            label=(carousel_label.as_str())
            prev-label=(prev_label.as_str())
            next-label=(next_label.as_str())
            data-cms-part="media-slide-deck"
            data-slide-state=(state)
        {
            @for slide in &slides {
                UiCarouselItem data-cms-part="media-slide-item" {
                    (slide)
                }
            }
        }
    })
}

#[must_use]
/// Render slide headings and the deck only when at least one slide exists.
pub fn media_slide_section(c: MediaRenderContext<'_>, p: &MediaSlideSectionProps) -> SharedHtml {
    if p.items.is_empty() {
        return SharedHtml::empty();
    }
    let title = p.title.trim().to_owned();
    let eyebrow = p.eyebrow.trim().to_owned();
    let subtitle = p.subtitle.trim().to_owned();
    let deck = media_slide_deck(
        c,
        &MediaSlideDeckProps {
            state_var: p.state_var.clone(),
            items: p.items.clone(),
        },
    );
    SharedHtml::from_node(html! {
        section data-cms-part="media-slide-section" {
            header data-cms-part="media-slide-section-header" {
                h2 data-cms-part="section-heading" { (title) }
                @if !eyebrow.is_empty() {
                    span data-cms-part="section-eyebrow" { (eyebrow) }
                }
            }
            @if !subtitle.is_empty() {
                p data-cms-part="section-subtitle" { (subtitle) }
            }
            (deck)
        }
    })
}

fn translated_or(c: MediaRenderContext<'_>, key: &str, fallback: &str) -> String {
    let resolved = c.t(key);
    if resolved == key || resolved.trim().is_empty() {
        fallback.to_owned()
    } else {
        resolved
    }
}

/// Require video kind and a nonblank playable URL.
fn uses_video(p: &MediaSlideItem) -> bool {
    p.kind.trim().eq_ignore_ascii_case("video") && !p.url.trim().is_empty()
}

/// Render playable video, trusted prepared HTML, or a preview frame with an optional source link.
fn primary(c: MediaRenderContext<'_>, p: &MediaSlideItem) -> SharedHtml {
    if uses_video(p) {
        let player = video_player_block(&VideoPlayerProps {
            url: p.url.clone(),
            title: first(&[&p.title, &p.id, &p.url]).into(),
            provider: p.provider.clone(),
            thumbnail: p.thumbnail.clone(),
            ..Default::default()
        });
        return SharedHtml::from_node(html! {
            div data-cms-part="media-slide-video" {
                (player)
            }
        });
    }
    if !p.rendered_html.trim().is_empty() {
        let trusted = SharedHtml::from_trusted_owned(p.rendered_html.clone());
        return SharedHtml::from_node(html! {
            div data-cms-part="media-slide-prose" {
                (trusted)
            }
        });
    }
    let preview = if p.kind.trim().eq_ignore_ascii_case("document") {
        p.thumbnail.trim()
    } else {
        first(&[&p.thumbnail, &p.url])
    };
    let frame = media_preview_frame(
        c.request,
        c.translate,
        preview,
        first(&[&p.alt, &p.title]),
        &p.kind,
        "",
        &c.t("media.preview.alt_fallback"),
    );
    let url = p.url.trim().to_owned();
    let aria_label = first(&[&p.alt, &p.title, &p.id, &p.url]).to_owned();
    SharedHtml::from_node(html! {
        @if !url.is_empty() {
            a
                href=(url)
                target="_blank"
                rel="noopener noreferrer"
                aria-label=(aria_label)
                data-cms-part="media-slide-link"
            {
                (frame)
            }
        } @else {
            (frame)
        }
    })
}

/// Render media/provider badges, descriptive text, and an optional source action.
fn details(c: MediaRenderContext<'_>, p: &MediaSlideItem, variant: &'static str) -> SharedHtml {
    let label = translated_or(c, "media.open", "Open media");
    let type_badge = media_type_badge(c.request, c.translate, &p.kind, "");
    let chip = provider_chip(&p.provider, "");
    let heading = first(&[&p.title, &p.id, &p.url]).to_owned();
    let description = p.description.trim().to_owned();
    let url = p.url.trim().to_owned();
    SharedHtml::from_node(html! {
        div data-cms-part="media-slide-details" {
            div data-cms-part="media-slide-badges" {
                (type_badge)
                (chip)
            }
            div data-cms-part="media-slide-copy" {
                h3 data-cms-part="media-slide-title" { (heading) }
                @if !description.is_empty() {
                    p data-cms-part="media-slide-description" { (description) }
                }
            }
            @if !url.is_empty() {
                UiLinkButton
                    href=(url.as_str())
                    target="_blank"
                    rel="noopener noreferrer"
                    data-cms-part="media-open-link"
                    data-variant=(variant)
                {
                    (label)
                }
            }
        }
    })
}

/// Compose responsive slide media and detail areas, using a stacked video layout.
fn media_slide_panel(c: MediaRenderContext<'_>, p: &MediaSlideItem) -> SharedHtml {
    let is_video = uses_video(p);
    let media = primary(c, p);
    let info = details(c, p, if is_video { "primary" } else { "outline" });
    let layout = if is_video { "video" } else { "split" };
    SharedHtml::from_node(html! {
        article data-cms-part="media-slide-panel" data-layout=(layout) {
            div data-cms-part="media-slide-media" { (media) }
            (info)
        }
    })
}

/// Compose a single media preview/player and its descriptive actions in a semantic figure card.
fn media_single_item_card(c: MediaRenderContext<'_>, p: &MediaSlideItem) -> SharedHtml {
    let media = primary(c, p);
    let info = details(c, p, "primary");
    SharedHtml::from_node(html! {
        figure data-cms-part="media-figure" data-variant="card" {
            div data-cms-part="media-card-media" { (media) }
            figcaption data-cms-part="media-card-caption" { (info) }
        }
    })
}
