//! Typed HTML5, SVG, void, controlled-`<textarea>`, and Declarative Shadow DOM tag builders.
//!
//! - Container tags return [`Element<NoAttrs, EmptyNode>`] (also implementing [`crate::elements::OpenableTag`]).
//! - Void tags return [`VoidElement<NoAttrs>`] (no `.child`/`.children` methods — compile-time rejection).
//! - [`textarea`] returns [`TextAreaElement<NoAttrs, ()>`] (only escaped text values — compile-time rejection of children).

use crate::attrs::NoAttrs;
use crate::elements::{
    CustomElement, DoctypeNode, Element, EmptyNode, ExternalScriptElement, HtmlNode,
    ScriptJsonNode, ScriptLdJsonNode, ShadowRootMode, ShadowRootNode, TextAreaElement,
    VoidElement, doctype,
};
use serde::Serialize;

/// Generate typed container element constructors returning `Element<NoAttrs, EmptyNode>`.
macro_rules! define_container_tags {
    ($($(#[$meta:meta])* $fn_name:ident => $tag:literal),* $(,)?) => {
        $(
            $(#[$meta])*
            #[must_use]
            #[inline]
            pub const fn $fn_name() -> Element<NoAttrs, EmptyNode> {
                Element::new_static($tag)
            }
        )*
    };
}

/// Generate typed void element constructors returning `VoidElement<NoAttrs>` (no children allowed).
macro_rules! define_void_tags {
    ($($(#[$meta:meta])* $fn_name:ident => $tag:literal),* $(,)?) => {
        $(
            $(#[$meta])*
            #[must_use]
            #[inline]
            pub const fn $fn_name() -> VoidElement<NoAttrs> {
                VoidElement::new_static($tag)
            }
        )*
    };
}

define_container_tags! {
    /// `<html>` root element.
    html_el => "html",
    /// `<head>` document metadata container.
    head => "head",
    /// `<body>` document body.
    body => "body",
    /// `<title>` document title (escaped text only; HTML5 RCDATA).
    title => "title",
    /// `<header>` landmark header.
    header => "header",
    /// `<footer>` landmark footer.
    footer => "footer",
    /// `<main>` primary document landmark.
    main_el => "main",
    /// `<nav>` navigation landmark.
    nav => "nav",
    /// `<section>` thematic section.
    section => "section",
    /// `<article>` self-contained article.
    article => "article",
    /// `<aside>` complementary aside.
    aside => "aside",
    /// `<hgroup>` heading group.
    hgroup => "hgroup",
    /// `<h1>` level-1 heading.
    h1 => "h1",
    /// `<h2>` level-2 heading.
    h2 => "h2",
    /// `<h3>` level-3 heading.
    h3 => "h3",
    /// `<h4>` level-4 heading.
    h4 => "h4",
    /// `<h5>` level-5 heading.
    h5 => "h5",
    /// `<h6>` level-6 heading.
    h6 => "h6",
    /// `<address>` contact information.
    address => "address",
    /// `<div>` generic block container.
    div => "div",
    /// `<span>` generic inline container.
    span => "span",
    /// `<p>` paragraph.
    p => "p",
    /// `<a>` hyperlink anchor.
    a => "a",
    /// `<ul>` unordered list.
    ul => "ul",
    /// `<ol>` ordered list.
    ol => "ol",
    /// `<li>` list item.
    li => "li",
    /// `<dl>` description list.
    dl => "dl",
    /// `<dt>` description term.
    dt => "dt",
    /// `<dd>` description details.
    dd => "dd",
    /// `<figure>` self-contained figure.
    figure => "figure",
    /// `<figcaption>` figure caption.
    figcaption => "figcaption",
    /// `<blockquote>` block quotation.
    blockquote => "blockquote",
    /// `<pre>` preformatted text.
    pre => "pre",
    /// `<code>` inline code.
    code => "code",
    /// `<kbd>` keyboard input.
    kbd => "kbd",
    /// `<samp>` sample output.
    samp => "samp",
    /// `<var>` variable.
    var => "var",
    /// `<strong>` strong importance.
    strong => "strong",
    /// `<em>` stress emphasis.
    em => "em",
    /// `<small>` side comment.
    small => "small",
    /// `<mark>` highlighted text.
    mark => "mark",
    /// `<del>` deleted text.
    del => "del",
    /// `<ins>` inserted text.
    ins => "ins",
    /// `<sub>` subscript.
    sub => "sub",
    /// `<sup>` superscript.
    sup => "sup",
    /// `<abbr>` abbreviation.
    abbr => "abbr",
    /// `<time>` machine-readable time.
    time_el => "time",
    /// `<q>` inline quotation.
    q => "q",
    /// `<cite>` cited work title.
    cite_el => "cite",
    /// `<dfn>` defining instance.
    dfn => "dfn",
    /// `<b>` bring attention.
    b => "b",
    /// `<i>` idiomatic text.
    i => "i",
    /// `<u>` unarticulated annotation.
    u => "u",
    /// `<s>` strikethrough.
    s => "s",
    /// `<bdi>` bidirectional isolate.
    bdi => "bdi",
    /// `<bdo>` bidirectional override.
    bdo => "bdo",
    /// `<form>` interactive form.
    form => "form",
    /// `<label>` form control label.
    label => "label",
    /// `<button>` clickable button.
    button => "button",
    /// `<select>` dropdown selector.
    select => "select",
    /// `<optgroup>` option group.
    optgroup => "optgroup",
    /// `<option>` select option.
    option => "option",
    /// `<datalist>` predefined option list.
    datalist => "datalist",
    /// `<fieldset>` form control group.
    fieldset => "fieldset",
    /// `<legend>` fieldset caption.
    legend => "legend",
    /// `<output>` calculation output.
    output => "output",
    /// `<progress>` completion progress bar.
    progress => "progress",
    /// `<meter>` scalar measurement gauge.
    meter => "meter",
    /// `<table>` data table.
    table => "table",
    /// `<caption>` table caption.
    caption => "caption",
    /// `<colgroup>` table column group.
    colgroup => "colgroup",
    /// `<thead>` table header group.
    thead => "thead",
    /// `<tbody>` table body group.
    tbody => "tbody",
    /// `<tfoot>` table footer group.
    tfoot => "tfoot",
    /// `<tr>` table row.
    tr => "tr",
    /// `<th>` table header cell.
    th => "th",
    /// `<td>` table data cell.
    td => "td",
    /// `<details>` disclosure widget.
    details => "details",
    /// `<summary>` disclosure summary.
    summary => "summary",
    /// `<dialog>` modal or non-modal dialog.
    dialog => "dialog",
    /// `<menu>` toolbar/context menu list.
    menu => "menu",
    /// `<template>` inert HTML template.
    template => "template",
    /// `<slot>` Shadow DOM slot placeholder.
    slot => "slot",
    /// `<picture>` responsive image container.
    picture => "picture",
    /// `<video>` video media element.
    video => "video",
    /// `<audio>` audio media element.
    audio => "audio",
    /// `<canvas>` graphics canvas.
    canvas => "canvas",
    /// `<iframe>` nested browsing context.
    iframe => "iframe",
    /// `<noscript>` fallback content when scripting is disabled.
    noscript => "noscript",
    /// `<search>` search landmark.
    search => "search",
    /// `<svg>` inline SVG container.
    svg => "svg",
    /// SVG `<g>` graphics group.
    svg_g => "g",
    /// SVG `<defs>` reusable definitions.
    svg_defs => "defs",
    /// SVG `<symbol>` graphic symbol.
    svg_symbol => "symbol",
    /// SVG `<use>` symbol reference.
    svg_use => "use",
    /// SVG `<path>` vector path.
    svg_path => "path",
    /// SVG `<circle>` vector circle.
    svg_circle => "circle",
    /// SVG `<ellipse>` vector ellipse.
    svg_ellipse => "ellipse",
    /// SVG `<rect>` vector rectangle.
    svg_rect => "rect",
    /// SVG `<line>` vector line.
    svg_line => "line",
    /// SVG `<polyline>` vector polyline.
    svg_polyline => "polyline",
    /// SVG `<polygon>` vector polygon.
    svg_polygon => "polygon",
    /// SVG `<text>` vector text.
    svg_text => "text",
    /// SVG `<title>` accessible SVG title.
    svg_title => "title",
}

define_void_tags! {
    /// `<area>` image-map area (void element).
    area => "area",
    /// `<base>` document base URL (void element).
    base => "base",
    /// `<br>` line break (void element).
    br => "br",
    /// `<col>` table column (void element).
    col => "col",
    /// `<embed>` external embed (void element).
    embed => "embed",
    /// `<hr>` thematic break (void element).
    hr => "hr",
    /// `<img>` embedded image (void element).
    img => "img",
    /// `<input>` form input control (void element).
    input => "input",
    /// `<link>` external resource link (void element).
    link => "link",
    /// `<meta>` document metadata (void element).
    meta => "meta",
    /// `<source>` media source (void element).
    source => "source",
    /// `<track>` timed text track (void element).
    track => "track",
    /// `<wbr>` word break opportunity (void element).
    wbr => "wbr",
}

/// Typed HTML5 document tree produced by [`document`].
pub type HtmlDocument<'a, H, B> = DoctypeNode<
    Element<
        crate::attrs::AttrPair<NoAttrs, crate::attrs::DynamicAttr<'a>>,
        (Element<NoAttrs, H>, Element<NoAttrs, B>),
    >,
>;

/// Construct a full HTML5 document `<!DOCTYPE html><html lang="..."><head>...</head><body>...</body></html>`.
#[must_use]
pub fn document<H: HtmlNode, B: HtmlNode>(
    lang_code: &str,
    head_children: H,
    body_children: B,
) -> HtmlDocument<'_, H, B> {
    doctype(
        html_el()
            .attr(crate::attrs::lang(lang_code))
            .children((head().children(head_children), body().children(body_children))),
    )
}

/// Controlled HTML5 `<textarea>` element accepting ONLY escaped text values (never arbitrary child nodes).
#[must_use]
#[inline]
pub const fn textarea() -> TextAreaElement<NoAttrs, ()> {
    TextAreaElement::new()
}

/// Validated Web Component / custom element `<my-tag>...</my-tag>`.
#[must_use]
#[inline]
pub const fn custom_element(tag: &str) -> CustomElement<'_, NoAttrs, EmptyNode> {
    CustomElement::new(tag)
}

/// Declarative Shadow DOM `<template shadowrootmode="open|closed">...</template>`.
#[must_use]
#[inline]
pub const fn shadow_root<C: HtmlNode>(mode: ShadowRootMode, children: C) -> ShadowRootNode<C> {
    ShadowRootNode::new(mode, children)
}

/// Safe streaming `<script type="application/json">` data block with zero intermediate `String`.
#[must_use]
#[inline]
pub const fn script_json<'a, T: Serialize>(
    id: Option<&'a str>,
    nonce: Option<&'a str>,
    value: &'a T,
) -> ScriptJsonNode<'a, T> {
    ScriptJsonNode::new(id, nonce, value)
}

/// Safe streaming `<script type="application/ld+json">` block from pre-serialized JSON-LD.
///
/// Neutralizes `<`, `>`, `&`, U+2028, and U+2029 so embedded JSON-LD can never break out
/// of `<script>` tags.
#[must_use]
#[inline]
pub fn script_ld_json<S: AsRef<str> + ?Sized>(json: &S) -> ScriptLdJsonNode<'_> {
    ScriptLdJsonNode::new(json.as_ref())
}

/// Childless external `<script src="..." ...></script>` element (forbids inline script bodies at compile time).
#[must_use]
#[inline]
pub const fn external_script() -> ExternalScriptElement<NoAttrs> {
    ExternalScriptElement::new()
}
