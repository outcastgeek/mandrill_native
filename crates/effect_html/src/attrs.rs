//! Zero-allocation HTML5, ARIA, SVG, DSD, and Datastar attribute engine.
//!
//! All attributes emit directly into [`HtmlSink`] with zero heap allocations:
//! - `class` attributes merge with ASCII space (`" "`).
//! - `style` attributes merge with `"; "` (preserving trailing semicolons without doubling).
//! - Datastar `data-on:*` attributes merge per case-insensitive event suffix with `"; "`
//!   using O(1)-stack deduplication (zero fixed-size cap and zero heap allocation).
//! - URL attributes (`href`, `src`, `action`, `formaction`, `xlink:href`, `poster`, `cite`)
//!   are validated via [`crate::security::is_safe_url`] even when passed through generic `attr(...)`.

use crate::error::HtmlError;
use crate::security::{eq_ascii_ci, is_valid_html_attr};
use crate::sink::HtmlSink;
use std::fmt;

/// Attribute classification for fixed-capacity [`AttrBag`] entries.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AttrEntryKind {
    /// Standard escaped `name="value"` attribute (also auto-routes `class`, `style`, URLs, `data-on:*`).
    Standard,
    /// Explicit URL attribute validated via [`crate::security::is_safe_url`].
    Url,
    /// HTML5 boolean presence attribute (`disabled`, `checked`, `hidden`, `open`, etc.).
    Bool,
    /// `class` token contribution merged with ASCII space.
    Class,
    /// `style` declaration contribution merged with `"; "`.
    Style,
    /// Datastar `data-on:<name>` expression merged per event suffix with `"; "`.
    DatastarEvent,
}

/// One borrowed attribute entry stored inline inside a fixed-capacity [`AttrBag`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct AttrEntry<'a> {
    /// Attribute name (or Datastar event suffix when `kind == AttrEntryKind::DatastarEvent`).
    pub name: &'a str,
    /// Attribute value (ignored for `Bool` entries).
    pub value: &'a str,
    /// Emission and merge classification.
    pub kind: AttrEntryKind,
    /// Whether this entry is emitted (inactive entries are skipped without branching).
    pub active: bool,
}

impl<'a> AttrEntry<'a> {
    /// Inactive placeholder entry used to initialize fixed-capacity [`AttrBag`] arrays.
    pub const INACTIVE: Self = Self {
        name: "",
        value: "",
        kind: AttrEntryKind::Standard,
        active: false,
    };

    /// Construct a standard escaped attribute entry.
    #[must_use]
    pub const fn new(name: &'a str, value: &'a str) -> Self {
        Self {
            name,
            value,
            kind: AttrEntryKind::Standard,
            active: true,
        }
    }

    /// Construct a URL-sanitized attribute entry.
    #[must_use]
    pub const fn url(name: &'a str, value: &'a str) -> Self {
        Self {
            name,
            value,
            kind: AttrEntryKind::Url,
            active: true,
        }
    }

    /// Construct a boolean HTML5 attribute entry emitted only when `enabled` is `true`.
    #[must_use]
    pub const fn boolean(name: &'a str, enabled: bool) -> Self {
        Self {
            name,
            value: "",
            kind: AttrEntryKind::Bool,
            active: enabled,
        }
    }

    /// Construct a `class` token contribution.
    #[must_use]
    pub const fn class(tokens: &'a str) -> Self {
        Self {
            name: "class",
            value: tokens,
            kind: AttrEntryKind::Class,
            active: !tokens.is_empty(),
        }
    }

    /// Construct a `style` declaration contribution.
    #[must_use]
    pub const fn style(declaration: &'a str) -> Self {
        Self {
            name: "style",
            value: declaration,
            kind: AttrEntryKind::Style,
            active: !declaration.is_empty(),
        }
    }

    /// Construct a Datastar `data-on:<event>` handler contribution.
    #[must_use]
    pub const fn datastar_event(event: &'a str, expr: &'a str) -> Self {
        Self {
            name: event,
            value: expr,
            kind: AttrEntryKind::DatastarEvent,
            active: !expr.is_empty(),
        }
    }
}

/// Fixed-capacity stack-allocated attribute bag (zero heap allocations, zero silent truncation).
#[derive(Clone, Copy, Debug)]
pub struct AttrBag<'a, const N: usize> {
    entries: [AttrEntry<'a>; N],
    len: usize,
    overflow_requested: Option<usize>,
}

impl<'a, const N: usize> AttrBag<'a, N> {
    /// Create an empty attribute bag with exact stack capacity `N`.
    #[must_use]
    pub const fn new() -> Self {
        Self {
            entries: [AttrEntry::INACTIVE; N],
            len: 0,
            overflow_requested: None,
        }
    }

    /// Number of active/recorded entries currently stored.
    #[must_use]
    pub const fn len(&self) -> usize {
        self.len
    }

    /// Whether the bag holds zero entries.
    #[must_use]
    pub const fn is_empty(&self) -> bool {
        self.len == 0
    }

    /// Fixed compile-time capacity `N`.
    #[must_use]
    pub const fn capacity(&self) -> usize {
        N
    }

    /// Borrow stored entries as a slice.
    #[must_use]
    pub fn as_slice(&self) -> &[AttrEntry<'a>] {
        self.entries.get(..self.len).unwrap_or(&[])
    }

    /// Fallibly append one attribute entry; returns [`HtmlError::BudgetExceeded`] instead of truncating.
    ///
    /// # Errors
    /// Returns [`HtmlError::BudgetExceeded`] if `self.len >= N`.
    pub fn try_push(&mut self, entry: AttrEntry<'a>) -> Result<(), HtmlError> {
        if !entry.active {
            return Ok(());
        }
        if let Some(slot) = self.entries.get_mut(self.len) {
            *slot = entry;
            self.len += 1;
            Ok(())
        } else {
            let requested = self.len.saturating_add(1);
            Err(HtmlError::budget_exceeded(requested, N))
        }
    }

    /// Append one attribute entry; if capacity `N` is exceeded, latches an overflow refusal
    /// that is reported deterministically when rendered into an [`HtmlSink`].
    pub fn push(&mut self, entry: AttrEntry<'a>) {
        if let Err(HtmlError::BudgetExceeded { requested, .. }) = self.try_push(entry)
            && self.overflow_requested.is_none()
        {
            self.overflow_requested = Some(requested.get());
        }
    }

    /// Fluent builder helper appending one attribute entry by value.
    #[must_use]
    pub fn with(mut self, entry: AttrEntry<'a>) -> Self {
        self.push(entry);
        self
    }

    /// Fluent helper pushing a standard `name="value"` entry.
    #[must_use]
    pub fn with_attr(self, name: &'a str, value: &'a str) -> Self {
        self.with(AttrEntry::new(name, value))
    }

    /// Fluent helper pushing an optional `name="value"` entry.
    #[must_use]
    pub fn with_opt_attr(self, name: &'a str, value: Option<&'a str>) -> Self {
        value.map_or(self, |v| self.with(AttrEntry::new(name, v)))
    }

    /// Fluent helper pushing a URL-sanitized entry.
    #[must_use]
    pub fn with_url(self, name: &'a str, value: &'a str) -> Self {
        self.with(AttrEntry::url(name, value))
    }

    /// Fluent helper pushing a boolean entry.
    #[must_use]
    pub fn with_bool(self, name: &'a str, enabled: bool) -> Self {
        self.with(AttrEntry::boolean(name, enabled))
    }

    /// Fluent helper pushing a `class` contribution.
    #[must_use]
    pub fn with_class(self, tokens: &'a str) -> Self {
        self.with(AttrEntry::class(tokens))
    }

    /// Fluent helper pushing a `style` contribution.
    #[must_use]
    pub fn with_style(self, declaration: &'a str) -> Self {
        self.with(AttrEntry::style(declaration))
    }

    /// Fluent helper pushing a Datastar `data-on:<event>` contribution.
    #[must_use]
    pub fn with_datastar_event(self, event: &'a str, expr: &'a str) -> Self {
        self.with(AttrEntry::datastar_event(event, expr))
    }
}

impl<const N: usize> Default for AttrBag<'_, N> {
    fn default() -> Self {
        Self::new()
    }
}

/// Returns `true` when `name` is an HTML/SVG URL-bearing attribute requiring scheme sanitization.
#[must_use]
#[inline]
pub const fn is_url_attr_name(name: &str) -> bool {
    eq_ascii_ci(name, "href")
        || eq_ascii_ci(name, "src")
        || eq_ascii_ci(name, "action")
        || eq_ascii_ci(name, "formaction")
        || eq_ascii_ci(name, "xlink:href")
        || eq_ascii_ci(name, "poster")
        || eq_ascii_ci(name, "cite")
}

/// Extract the Datastar event suffix from a `data-on:<suffix>` attribute name (case-insensitive).
#[must_use]
#[inline]
pub fn strip_datastar_on_prefix(name: &str) -> Option<&str> {
    const PREFIX: &[u8] = b"data-on:";
    let bytes = name.as_bytes();
    if bytes.len() <= PREFIX.len() {
        return None;
    }
    let head = bytes.get(..PREFIX.len())?;
    for (&a, &b) in head.iter().zip(PREFIX.iter()) {
        if a.to_ascii_lowercase() != b {
            return None;
        }
    }
    name.get(PREFIX.len()..)
}

/// Core trait for zero-allocation HTML attribute groups supporting `class`, `style`, and `data-on:*` merging.
pub trait HtmlAttr {
    /// Emit all non-merged attributes (`id`, `href`, `aria-*`, `data-*` other than `data-on:*`, etc.).
    fn emit_non_merged(&self, sink: &mut HtmlSink<'_>);

    /// Whether this attribute set contributes at least one non-empty `class` value.
    fn has_class(&self) -> bool {
        false
    }

    /// Emit `class` tokens separated by ASCII space.
    fn emit_class_parts(&self, _sink: &mut HtmlSink<'_>, _first: &mut bool) {}

    /// Whether this attribute set contributes at least one non-empty `style` value.
    fn has_style(&self) -> bool {
        false
    }

    /// Emit `style` declarations separated by `"; "`.
    fn emit_style_parts(&self, _sink: &mut HtmlSink<'_>, _first: &mut bool) {}

    /// Whether this attribute set contributes at least one Datastar `data-on:*` handler.
    fn has_datastar_events(&self) -> bool {
        false
    }

    /// Visit each Datastar `data-on:<event>` suffix contributed by this attribute set in source order.
    fn visit_event_names(&self, _visitor: &mut dyn FnMut(&str)) {}

    /// Emit all Datastar handler expressions matching `event` (case-insensitively), separated by `"; "`.
    fn emit_event_parts(&self, _event: &str, _sink: &mut HtmlSink<'_>, _first: &mut bool) {}
}

/// Emit one escaped ` name="value"` attribute (with URL check if `is_url` is true).
#[inline]
fn write_named_attr(sink: &mut HtmlSink<'_>, name: &str, value: &str, is_url: bool) {
    sink.write_raw_byte(b' ');
    sink.write_validated_attr_name(name);
    sink.write_static("=\"");
    if is_url || is_url_attr_name(name) {
        sink.write_sanitized_url(value);
    } else {
        sink.write_escaped_attr(value);
    }
    sink.write_raw_byte(b'"');
}

/// Emit one boolean HTML5 attribute (` name`).
#[inline]
fn write_bool_attr(sink: &mut HtmlSink<'_>, name: &str) {
    sink.write_raw_byte(b' ');
    sink.write_validated_attr_name(name);
}

/// Emit one merged `class` token chunk.
#[inline]
fn emit_class_chunk(value: &str, sink: &mut HtmlSink<'_>, first: &mut bool) {
    let trimmed = value.trim();
    if trimmed.is_empty() {
        return;
    }
    if !*first {
        sink.write_raw_byte(b' ');
    }
    sink.write_escaped_attr(trimmed);
    *first = false;
}

/// Emit one merged `style` declaration chunk, normalizing semicolon boundaries.
#[inline]
fn emit_style_chunk(value: &str, sink: &mut HtmlSink<'_>, first: &mut bool) {
    let trimmed = value.trim().trim_end_matches(';').trim();
    if trimmed.is_empty() {
        return;
    }
    if !*first {
        sink.write_static("; ");
    }
    sink.write_escaped_attr(trimmed);
    *first = false;
}

/// Emit one merged Datastar `data-on:*` expression chunk, normalizing semicolon boundaries.
#[inline]
fn emit_event_chunk(expr: &str, sink: &mut HtmlSink<'_>, first: &mut bool) {
    let trimmed = expr.trim().trim_end_matches(';').trim();
    if trimmed.is_empty() {
        return;
    }
    if !*first {
        sink.write_static("; ");
    }
    sink.write_escaped_attr(trimmed);
    *first = false;
}

/// Emit all attributes in `attrs` directly into `sink`, performing full zero-alloc merging
/// of `class`, `style`, and Datastar `data-on:*` handlers.
pub fn emit_attrs<A: HtmlAttr + ?Sized>(attrs: &A, sink: &mut HtmlSink<'_>) {
    if sink.has_error() {
        return;
    }
    attrs.emit_non_merged(sink);
    if sink.has_error() {
        return;
    }
    if attrs.has_class() {
        sink.write_static(" class=\"");
        let mut first = true;
        attrs.emit_class_parts(sink, &mut first);
        sink.write_raw_byte(b'"');
        if sink.has_error() {
            return;
        }
    }
    if attrs.has_style() {
        sink.write_static(" style=\"");
        let mut first = true;
        attrs.emit_style_parts(sink, &mut first);
        sink.write_raw_byte(b'"');
        if sink.has_error() {
            return;
        }
    }
    if attrs.has_datastar_events() {
        let mut current_index = 0usize;
        attrs.visit_event_names(&mut |event_name| {
            let idx = current_index;
            current_index = current_index.saturating_add(1);
            if sink.has_error() {
                return;
            }
            // Zero-alloc, zero-cap deduplication: check whether this event suffix appeared earlier.
            let mut seen_before = false;
            let mut probe_index = 0usize;
            attrs.visit_event_names(&mut |prior| {
                if probe_index < idx && eq_ascii_ci(prior, event_name) {
                    seen_before = true;
                }
                probe_index = probe_index.saturating_add(1);
            });
            if seen_before {
                return;
            }
            if event_name.is_empty() || !is_valid_html_attr(event_name) {
                sink.record_error(HtmlError::InvalidAttributeName);
                return;
            }
            sink.write_static(" data-on:");
            sink.write_raw_bytes(event_name.as_bytes());
            sink.write_static("=\"");
            let mut first = true;
            attrs.emit_event_parts(event_name, sink, &mut first);
            sink.write_raw_byte(b'"');
        });
    }
}

/// Empty attribute set (zero-sized).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct NoAttrs;

impl HtmlAttr for NoAttrs {
    #[inline]
    fn emit_non_merged(&self, _sink: &mut HtmlSink<'_>) {}
}

/// Pair composition of two attribute sets (enables unlimited fluent `.attr(...)` chaining).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct AttrPair<A, B>(pub A, pub B);

impl<A: HtmlAttr, B: HtmlAttr> HtmlAttr for AttrPair<A, B> {
    #[inline]
    fn emit_non_merged(&self, sink: &mut HtmlSink<'_>) {
        self.0.emit_non_merged(sink);
        self.1.emit_non_merged(sink);
    }

    #[inline]
    fn has_class(&self) -> bool {
        self.0.has_class() || self.1.has_class()
    }

    #[inline]
    fn emit_class_parts(&self, sink: &mut HtmlSink<'_>, first: &mut bool) {
        self.0.emit_class_parts(sink, first);
        self.1.emit_class_parts(sink, first);
    }

    #[inline]
    fn has_style(&self) -> bool {
        self.0.has_style() || self.1.has_style()
    }

    #[inline]
    fn emit_style_parts(&self, sink: &mut HtmlSink<'_>, first: &mut bool) {
        self.0.emit_style_parts(sink, first);
        self.1.emit_style_parts(sink, first);
    }

    #[inline]
    fn has_datastar_events(&self) -> bool {
        self.0.has_datastar_events() || self.1.has_datastar_events()
    }

    #[inline]
    fn visit_event_names(&self, visitor: &mut dyn FnMut(&str)) {
        self.0.visit_event_names(visitor);
        self.1.visit_event_names(visitor);
    }

    #[inline]
    fn emit_event_parts(&self, event: &str, sink: &mut HtmlSink<'_>, first: &mut bool) {
        self.0.emit_event_parts(event, sink, first);
        self.1.emit_event_parts(event, sink, first);
    }
}

/// Standard borrowed attribute (`name="value"`), automatically routing `class`, `style`,
/// URL attributes, and `data-on:*` through their security/merge rules.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct DynamicAttr<'a> {
    /// Attribute name.
    pub name: &'a str,
    /// Attribute value.
    pub value: &'a str,
}

impl HtmlAttr for DynamicAttr<'_> {
    fn emit_non_merged(&self, sink: &mut HtmlSink<'_>) {
        if eq_ascii_ci(self.name, "class")
            || eq_ascii_ci(self.name, "style")
            || strip_datastar_on_prefix(self.name).is_some()
        {
            return;
        }
        write_named_attr(sink, self.name, self.value, false);
    }

    fn has_class(&self) -> bool {
        eq_ascii_ci(self.name, "class") && !self.value.trim().is_empty()
    }

    fn emit_class_parts(&self, sink: &mut HtmlSink<'_>, first: &mut bool) {
        if eq_ascii_ci(self.name, "class") {
            emit_class_chunk(self.value, sink, first);
        }
    }

    fn has_style(&self) -> bool {
        eq_ascii_ci(self.name, "style") && !self.value.trim().trim_end_matches(';').trim().is_empty()
    }

    fn emit_style_parts(&self, sink: &mut HtmlSink<'_>, first: &mut bool) {
        if eq_ascii_ci(self.name, "style") {
            emit_style_chunk(self.value, sink, first);
        }
    }

    fn has_datastar_events(&self) -> bool {
        strip_datastar_on_prefix(self.name).is_some()
            && !self.value.trim().trim_end_matches(';').trim().is_empty()
    }

    fn visit_event_names(&self, visitor: &mut dyn FnMut(&str)) {
        if let Some(ev) = strip_datastar_on_prefix(self.name)
            && !self.value.trim().trim_end_matches(';').trim().is_empty()
        {
            visitor(ev);
        }
    }

    fn emit_event_parts(&self, event: &str, sink: &mut HtmlSink<'_>, first: &mut bool) {
        if let Some(ev) = strip_datastar_on_prefix(self.name)
            && eq_ascii_ci(ev, event)
        {
            emit_event_chunk(self.value, sink, first);
        }
    }
}

/// Static-lifetime HTML attribute (`name="value"`).
pub type StaticAttr = DynamicAttr<'static>;

/// Attribute whose value formats directly via `fmt::Display` (zero intermediate `String`).
#[derive(Clone, Copy, Debug)]
pub struct DisplayAttr<'a, D> {
    /// Attribute name.
    pub name: &'a str,
    /// Displayable attribute value.
    pub value: D,
}

impl<D: fmt::Display> HtmlAttr for DisplayAttr<'_, D> {
    fn emit_non_merged(&self, sink: &mut HtmlSink<'_>) {
        if eq_ascii_ci(self.name, "class")
            || eq_ascii_ci(self.name, "style")
            || strip_datastar_on_prefix(self.name).is_some()
            || is_url_attr_name(self.name)
        {
            // URL / merged attributes require inspectable `&str` slices rather than arbitrary Display.
            sink.record_error(HtmlError::InvalidAttributeName);
            return;
        }
        sink.write_raw_byte(b' ');
        sink.write_validated_attr_name(self.name);
        sink.write_static("=\"");
        sink.write_escaped_display(&self.value);
        sink.write_raw_byte(b'"');
    }
}

/// Integer-valued attribute formatted without heap allocation.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct IntAttr<'a> {
    /// Attribute name.
    pub name: &'a str,
    /// Signed integer value.
    pub value: i64,
}

impl HtmlAttr for IntAttr<'_> {
    fn emit_non_merged(&self, sink: &mut HtmlSink<'_>) {
        sink.write_raw_byte(b' ');
        sink.write_validated_attr_name(self.name);
        sink.write_static("=\"");
        sink.write_escaped_display(&self.value);
        sink.write_raw_byte(b'"');
    }
}

/// Boolean HTML5 attribute (`disabled`, `checked`, `open`, etc.).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct BoolAttr<'a> {
    /// Attribute name.
    pub name: &'a str,
    /// Emitted only when `true`.
    pub enabled: bool,
}

impl HtmlAttr for BoolAttr<'_> {
    fn emit_non_merged(&self, sink: &mut HtmlSink<'_>) {
        if self.enabled {
            write_bool_attr(sink, self.name);
        }
    }
}

/// Optional borrowed attribute emitted only when `Some`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct OptionalAttr<'a> {
    /// Attribute name.
    pub name: &'a str,
    /// Optional attribute value.
    pub value: Option<&'a str>,
}

impl HtmlAttr for OptionalAttr<'_> {
    fn emit_non_merged(&self, sink: &mut HtmlSink<'_>) {
        if let Some(value) = self.value {
            DynamicAttr {
                name: self.name,
                value,
            }
            .emit_non_merged(sink);
        }
    }

    fn has_class(&self) -> bool {
        self.value.is_some_and(|value| {
            DynamicAttr {
                name: self.name,
                value,
            }
            .has_class()
        })
    }

    fn emit_class_parts(&self, sink: &mut HtmlSink<'_>, first: &mut bool) {
        if let Some(value) = self.value {
            DynamicAttr {
                name: self.name,
                value,
            }
            .emit_class_parts(sink, first);
        }
    }

    fn has_style(&self) -> bool {
        self.value.is_some_and(|value| {
            DynamicAttr {
                name: self.name,
                value,
            }
            .has_style()
        })
    }

    fn emit_style_parts(&self, sink: &mut HtmlSink<'_>, first: &mut bool) {
        if let Some(value) = self.value {
            DynamicAttr {
                name: self.name,
                value,
            }
            .emit_style_parts(sink, first);
        }
    }

    fn has_datastar_events(&self) -> bool {
        self.value.is_some_and(|value| {
            DynamicAttr {
                name: self.name,
                value,
            }
            .has_datastar_events()
        })
    }

    fn visit_event_names(&self, visitor: &mut dyn FnMut(&str)) {
        if let Some(value) = self.value {
            DynamicAttr {
                name: self.name,
                value,
            }
            .visit_event_names(visitor);
        }
    }

    fn emit_event_parts(&self, event: &str, sink: &mut HtmlSink<'_>, first: &mut bool) {
        if let Some(value) = self.value {
            DynamicAttr {
                name: self.name,
                value,
            }
            .emit_event_parts(event, sink, first);
        }
    }
}

/// URL-sanitized attribute (`href`, `src`, `action`, `formaction`, etc.).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct UrlAttr<'a> {
    /// Attribute name.
    pub name: &'a str,
    /// URL value validated via [`crate::security::is_safe_url`].
    pub url: &'a str,
}

impl HtmlAttr for UrlAttr<'_> {
    fn emit_non_merged(&self, sink: &mut HtmlSink<'_>) {
        write_named_attr(sink, self.name, self.url, true);
    }
}

/// Mergeable `class` attribute contribution.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ClassAttr<'a>(pub &'a str);

impl HtmlAttr for ClassAttr<'_> {
    #[inline]
    fn emit_non_merged(&self, _sink: &mut HtmlSink<'_>) {}

    #[inline]
    fn has_class(&self) -> bool {
        !self.0.trim().is_empty()
    }

    #[inline]
    fn emit_class_parts(&self, sink: &mut HtmlSink<'_>, first: &mut bool) {
        emit_class_chunk(self.0, sink, first);
    }
}

/// Mergeable `style` attribute contribution.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct StyleAttr<'a>(pub &'a str);

impl HtmlAttr for StyleAttr<'_> {
    #[inline]
    fn emit_non_merged(&self, _sink: &mut HtmlSink<'_>) {}

    #[inline]
    fn has_style(&self) -> bool {
        !self.0.trim().trim_end_matches(';').trim().is_empty()
    }

    #[inline]
    fn emit_style_parts(&self, sink: &mut HtmlSink<'_>, first: &mut bool) {
        emit_style_chunk(self.0, sink, first);
    }
}

/// Mergeable Datastar `data-on:<event>` event handler contribution.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct DatastarEventAttr<'a> {
    /// Event suffix (e.g. `"click"`, `"submit__prevent"`, `"input__debounce.300ms"`).
    pub event: &'a str,
    /// Datastar expression.
    pub expr: &'a str,
}

impl HtmlAttr for DatastarEventAttr<'_> {
    #[inline]
    fn emit_non_merged(&self, _sink: &mut HtmlSink<'_>) {}

    #[inline]
    fn has_datastar_events(&self) -> bool {
        !self.expr.trim().trim_end_matches(';').trim().is_empty()
    }

    #[inline]
    fn visit_event_names(&self, visitor: &mut dyn FnMut(&str)) {
        if self.has_datastar_events() {
            visitor(self.event);
        }
    }

    #[inline]
    fn emit_event_parts(&self, event: &str, sink: &mut HtmlSink<'_>, first: &mut bool) {
        if eq_ascii_ci(self.event, event) {
            emit_event_chunk(self.expr, sink, first);
        }
    }
}

/// Prefixed attribute (e.g. `data-*`, `aria-*`, `data-bind:*`, `data-class:*`) formatted with zero heap allocation.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PrefixedAttr<'a> {
    /// Static prefix including delimiter (e.g. `"data-"`, `"aria-"`, `"data-bind:"`).
    pub prefix: &'static str,
    /// Validated suffix (e.g. `"testid"`, `"label"`, `"username"`).
    pub suffix: &'a str,
    /// Escaped attribute value.
    pub value: &'a str,
}

impl HtmlAttr for PrefixedAttr<'_> {
    fn emit_non_merged(&self, sink: &mut HtmlSink<'_>) {
        if self.suffix.is_empty() || !is_valid_html_attr(self.suffix) {
            sink.record_error(HtmlError::InvalidAttributeName);
            return;
        }
        sink.write_raw_byte(b' ');
        sink.write_static(self.prefix);
        sink.write_raw_bytes(self.suffix.as_bytes());
        sink.write_static("=\"");
        sink.write_escaped_attr(self.value);
        sink.write_raw_byte(b'"');
    }
}

/// Conditional wrapper emitting `inner` only when `cond` is `true`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ConditionalAttr<A> {
    /// Condition controlling emission.
    pub cond: bool,
    /// Inner attribute set.
    pub inner: A,
}

impl<A: HtmlAttr> HtmlAttr for ConditionalAttr<A> {
    fn emit_non_merged(&self, sink: &mut HtmlSink<'_>) {
        if self.cond {
            self.inner.emit_non_merged(sink);
        }
    }

    fn has_class(&self) -> bool {
        self.cond && self.inner.has_class()
    }

    fn emit_class_parts(&self, sink: &mut HtmlSink<'_>, first: &mut bool) {
        if self.cond {
            self.inner.emit_class_parts(sink, first);
        }
    }

    fn has_style(&self) -> bool {
        self.cond && self.inner.has_style()
    }

    fn emit_style_parts(&self, sink: &mut HtmlSink<'_>, first: &mut bool) {
        if self.cond {
            self.inner.emit_style_parts(sink, first);
        }
    }

    fn has_datastar_events(&self) -> bool {
        self.cond && self.inner.has_datastar_events()
    }

    fn visit_event_names(&self, visitor: &mut dyn FnMut(&str)) {
        if self.cond {
            self.inner.visit_event_names(visitor);
        }
    }

    fn emit_event_parts(&self, event: &str, sink: &mut HtmlSink<'_>, first: &mut bool) {
        if self.cond {
            self.inner.emit_event_parts(event, sink, first);
        }
    }
}

/// Attribute omitted automatically when `value` is empty.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct NonEmptyAttr<'a> {
    /// Attribute name.
    pub name: &'a str,
    /// Attribute value (omitted if empty).
    pub value: &'a str,
}

impl HtmlAttr for NonEmptyAttr<'_> {
    fn emit_non_merged(&self, sink: &mut HtmlSink<'_>) {
        if !self.value.is_empty() {
            DynamicAttr {
                name: self.name,
                value: self.value,
            }
            .emit_non_merged(sink);
        }
    }

    fn has_class(&self) -> bool {
        !self.value.is_empty()
            && DynamicAttr {
                name: self.name,
                value: self.value,
            }
            .has_class()
    }

    fn emit_class_parts(&self, sink: &mut HtmlSink<'_>, first: &mut bool) {
        if !self.value.is_empty() {
            DynamicAttr {
                name: self.name,
                value: self.value,
            }
            .emit_class_parts(sink, first);
        }
    }

    fn has_style(&self) -> bool {
        !self.value.is_empty()
            && DynamicAttr {
                name: self.name,
                value: self.value,
            }
            .has_style()
    }

    fn emit_style_parts(&self, sink: &mut HtmlSink<'_>, first: &mut bool) {
        if !self.value.is_empty() {
            DynamicAttr {
                name: self.name,
                value: self.value,
            }
            .emit_style_parts(sink, first);
        }
    }

    fn has_datastar_events(&self) -> bool {
        !self.value.is_empty()
            && DynamicAttr {
                name: self.name,
                value: self.value,
            }
            .has_datastar_events()
    }

    fn visit_event_names(&self, visitor: &mut dyn FnMut(&str)) {
        if !self.value.is_empty() {
            DynamicAttr {
                name: self.name,
                value: self.value,
            }
            .visit_event_names(visitor);
        }
    }

    fn emit_event_parts(&self, event: &str, sink: &mut HtmlSink<'_>, first: &mut bool) {
        if !self.value.is_empty() {
            DynamicAttr {
                name: self.name,
                value: self.value,
            }
            .emit_event_parts(event, sink, first);
        }
    }
}

/// URL attribute omitted when `url` is empty, otherwise validated via [`crate::security::is_safe_url`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct NonEmptyUrlAttr<'a> {
    /// Attribute name.
    pub name: &'a str,
    /// URL value (omitted if empty).
    pub url: &'a str,
}

impl HtmlAttr for NonEmptyUrlAttr<'_> {
    fn emit_non_merged(&self, sink: &mut HtmlSink<'_>) {
        if !self.url.is_empty() {
            write_named_attr(sink, self.name, self.url, true);
        }
    }
}

impl<const N: usize> HtmlAttr for AttrBag<'_, N> {
    fn emit_non_merged(&self, sink: &mut HtmlSink<'_>) {
        if let Some(requested) = self.overflow_requested {
            sink.record_error(HtmlError::budget_exceeded(requested, N));
            return;
        }
        for entry in self.as_slice() {
            if !entry.active {
                continue;
            }
            match entry.kind {
                AttrEntryKind::Standard => {
                    DynamicAttr {
                        name: entry.name,
                        value: entry.value,
                    }
                    .emit_non_merged(sink);
                }
                AttrEntryKind::Url => {
                    write_named_attr(sink, entry.name, entry.value, true);
                }
                AttrEntryKind::Bool => {
                    write_bool_attr(sink, entry.name);
                }
                AttrEntryKind::Class | AttrEntryKind::Style | AttrEntryKind::DatastarEvent => {}
            }
        }
    }

    fn has_class(&self) -> bool {
        self.as_slice().iter().any(|entry| {
            entry.active
                && match entry.kind {
                    AttrEntryKind::Class => !entry.value.trim().is_empty(),
                    AttrEntryKind::Standard => DynamicAttr {
                        name: entry.name,
                        value: entry.value,
                    }
                    .has_class(),
                    AttrEntryKind::Url
                    | AttrEntryKind::Bool
                    | AttrEntryKind::Style
                    | AttrEntryKind::DatastarEvent => false,
                }
        })
    }

    fn emit_class_parts(&self, sink: &mut HtmlSink<'_>, first: &mut bool) {
        for entry in self.as_slice() {
            if !entry.active {
                continue;
            }
            match entry.kind {
                AttrEntryKind::Class => emit_class_chunk(entry.value, sink, first),
                AttrEntryKind::Standard => {
                    DynamicAttr {
                        name: entry.name,
                        value: entry.value,
                    }
                    .emit_class_parts(sink, first);
                }
                AttrEntryKind::Url
                | AttrEntryKind::Bool
                | AttrEntryKind::Style
                | AttrEntryKind::DatastarEvent => {}
            }
        }
    }

    fn has_style(&self) -> bool {
        self.as_slice().iter().any(|entry| {
            entry.active
                && match entry.kind {
                    AttrEntryKind::Style => !entry.value.trim().trim_end_matches(';').trim().is_empty(),
                    AttrEntryKind::Standard => DynamicAttr {
                        name: entry.name,
                        value: entry.value,
                    }
                    .has_style(),
                    AttrEntryKind::Url
                    | AttrEntryKind::Bool
                    | AttrEntryKind::Class
                    | AttrEntryKind::DatastarEvent => false,
                }
        })
    }

    fn emit_style_parts(&self, sink: &mut HtmlSink<'_>, first: &mut bool) {
        for entry in self.as_slice() {
            if !entry.active {
                continue;
            }
            match entry.kind {
                AttrEntryKind::Style => emit_style_chunk(entry.value, sink, first),
                AttrEntryKind::Standard => {
                    DynamicAttr {
                        name: entry.name,
                        value: entry.value,
                    }
                    .emit_style_parts(sink, first);
                }
                AttrEntryKind::Url
                | AttrEntryKind::Bool
                | AttrEntryKind::Class
                | AttrEntryKind::DatastarEvent => {}
            }
        }
    }

    fn has_datastar_events(&self) -> bool {
        self.as_slice().iter().any(|entry| {
            entry.active
                && match entry.kind {
                    AttrEntryKind::DatastarEvent => {
                        !entry.value.trim().trim_end_matches(';').trim().is_empty()
                    }
                    AttrEntryKind::Standard => DynamicAttr {
                        name: entry.name,
                        value: entry.value,
                    }
                    .has_datastar_events(),
                    AttrEntryKind::Url
                    | AttrEntryKind::Bool
                    | AttrEntryKind::Class
                    | AttrEntryKind::Style => false,
                }
        })
    }

    fn visit_event_names(&self, visitor: &mut dyn FnMut(&str)) {
        for entry in self.as_slice() {
            if !entry.active {
                continue;
            }
            match entry.kind {
                AttrEntryKind::DatastarEvent => {
                    if !entry.value.trim().trim_end_matches(';').trim().is_empty() {
                        visitor(entry.name);
                    }
                }
                AttrEntryKind::Standard => {
                    DynamicAttr {
                        name: entry.name,
                        value: entry.value,
                    }
                    .visit_event_names(visitor);
                }
                AttrEntryKind::Url
                | AttrEntryKind::Bool
                | AttrEntryKind::Class
                | AttrEntryKind::Style => {}
            }
        }
    }

    fn emit_event_parts(&self, event: &str, sink: &mut HtmlSink<'_>, first: &mut bool) {
        for entry in self.as_slice() {
            if !entry.active {
                continue;
            }
            match entry.kind {
                AttrEntryKind::DatastarEvent => {
                    if eq_ascii_ci(entry.name, event) {
                        emit_event_chunk(entry.value, sink, first);
                    }
                }
                AttrEntryKind::Standard => {
                    DynamicAttr {
                        name: entry.name,
                        value: entry.value,
                    }
                    .emit_event_parts(event, sink, first);
                }
                AttrEntryKind::Url
                | AttrEntryKind::Bool
                | AttrEntryKind::Class
                | AttrEntryKind::Style => {}
            }
        }
    }
}

impl<A: HtmlAttr + ?Sized> HtmlAttr for &A {
    #[inline]
    fn emit_non_merged(&self, sink: &mut HtmlSink<'_>) {
        (**self).emit_non_merged(sink);
    }

    #[inline]
    fn has_class(&self) -> bool {
        (**self).has_class()
    }

    #[inline]
    fn emit_class_parts(&self, sink: &mut HtmlSink<'_>, first: &mut bool) {
        (**self).emit_class_parts(sink, first);
    }

    #[inline]
    fn has_style(&self) -> bool {
        (**self).has_style()
    }

    #[inline]
    fn emit_style_parts(&self, sink: &mut HtmlSink<'_>, first: &mut bool) {
        (**self).emit_style_parts(sink, first);
    }

    #[inline]
    fn has_datastar_events(&self) -> bool {
        (**self).has_datastar_events()
    }

    #[inline]
    fn visit_event_names(&self, visitor: &mut dyn FnMut(&str)) {
        (**self).visit_event_names(visitor);
    }

    #[inline]
    fn emit_event_parts(&self, event: &str, sink: &mut HtmlSink<'_>, first: &mut bool) {
        (**self).emit_event_parts(event, sink, first);
    }
}

impl<A: HtmlAttr> HtmlAttr for Option<A> {
    fn emit_non_merged(&self, sink: &mut HtmlSink<'_>) {
        if let Some(inner) = self {
            inner.emit_non_merged(sink);
        }
    }

    fn has_class(&self) -> bool {
        self.as_ref().is_some_and(HtmlAttr::has_class)
    }

    fn emit_class_parts(&self, sink: &mut HtmlSink<'_>, first: &mut bool) {
        if let Some(inner) = self {
            inner.emit_class_parts(sink, first);
        }
    }

    fn has_style(&self) -> bool {
        self.as_ref().is_some_and(HtmlAttr::has_style)
    }

    fn emit_style_parts(&self, sink: &mut HtmlSink<'_>, first: &mut bool) {
        if let Some(inner) = self {
            inner.emit_style_parts(sink, first);
        }
    }

    fn has_datastar_events(&self) -> bool {
        self.as_ref().is_some_and(HtmlAttr::has_datastar_events)
    }

    fn visit_event_names(&self, visitor: &mut dyn FnMut(&str)) {
        if let Some(inner) = self {
            inner.visit_event_names(visitor);
        }
    }

    fn emit_event_parts(&self, event: &str, sink: &mut HtmlSink<'_>, first: &mut bool) {
        if let Some(inner) = self {
            inner.emit_event_parts(event, sink, first);
        }
    }
}

impl HtmlAttr for () {
    #[inline]
    fn emit_non_merged(&self, _sink: &mut HtmlSink<'_>) {}
}

/// Generate zero-overhead `HtmlAttr` tuple implementations for tuples of arity 1..=12.
macro_rules! impl_html_attr_tuples {
    ($($($name:ident : $idx:tt),+);+ $(;)?) => {
        $(
            impl<$($name: HtmlAttr),+> HtmlAttr for ($($name,)+) {
                #[inline]
                fn emit_non_merged(&self, sink: &mut HtmlSink<'_>) {
                    $(self.$idx.emit_non_merged(sink);)+
                }

                #[inline]
                fn has_class(&self) -> bool {
                    false $(|| self.$idx.has_class())+
                }

                #[inline]
                fn emit_class_parts(&self, sink: &mut HtmlSink<'_>, first: &mut bool) {
                    $(self.$idx.emit_class_parts(sink, first);)+
                }

                #[inline]
                fn has_style(&self) -> bool {
                    false $(|| self.$idx.has_style())+
                }

                #[inline]
                fn emit_style_parts(&self, sink: &mut HtmlSink<'_>, first: &mut bool) {
                    $(self.$idx.emit_style_parts(sink, first);)+
                }

                #[inline]
                fn has_datastar_events(&self) -> bool {
                    false $(|| self.$idx.has_datastar_events())+
                }

                #[inline]
                fn visit_event_names(&self, visitor: &mut dyn FnMut(&str)) {
                    $(self.$idx.visit_event_names(visitor);)+
                }

                #[inline]
                fn emit_event_parts(&self, event: &str, sink: &mut HtmlSink<'_>, first: &mut bool) {
                    $(self.$idx.emit_event_parts(event, sink, first);)+
                }
            }
        )+
    };
}

impl_html_attr_tuples! {
    A0: 0;
    A0: 0, A1: 1;
    A0: 0, A1: 1, A2: 2;
    A0: 0, A1: 1, A2: 2, A3: 3;
    A0: 0, A1: 1, A2: 2, A3: 3, A4: 4;
    A0: 0, A1: 1, A2: 2, A3: 3, A4: 4, A5: 5;
    A0: 0, A1: 1, A2: 2, A3: 3, A4: 4, A5: 5, A6: 6;
    A0: 0, A1: 1, A2: 2, A3: 3, A4: 4, A5: 5, A6: 6, A7: 7;
    A0: 0, A1: 1, A2: 2, A3: 3, A4: 4, A5: 5, A6: 6, A7: 7, A8: 8;
    A0: 0, A1: 1, A2: 2, A3: 3, A4: 4, A5: 5, A6: 6, A7: 7, A8: 8, A9: 9;
    A0: 0, A1: 1, A2: 2, A3: 3, A4: 4, A5: 5, A6: 6, A7: 7, A8: 8, A9: 9, A10: 10;
    A0: 0, A1: 1, A2: 2, A3: 3, A4: 4, A5: 5, A6: 6, A7: 7, A8: 8, A9: 9, A10: 10, A11: 11;
}

// ---------------------------------------------------------------------------
// Ergonomic attribute constructors
// ---------------------------------------------------------------------------

/// Construct a generic escaped attribute (`name="value"`).
#[must_use]
#[inline]
pub const fn attr<'a>(name: &'a str, value: &'a str) -> DynamicAttr<'a> {
    DynamicAttr { name, value }
}

/// Construct a `fmt::Display`-backed attribute (zero intermediate `String`).
#[must_use]
#[inline]
pub const fn attr_display<D: fmt::Display>(name: &str, value: D) -> DisplayAttr<'_, D> {
    DisplayAttr { name, value }
}

/// Construct an integer-valued attribute.
#[must_use]
#[inline]
pub const fn attr_int(name: &str, value: i64) -> IntAttr<'_> {
    IntAttr { name, value }
}

/// Construct a boolean HTML5 attribute emitted only when `enabled` is `true`.
#[must_use]
#[inline]
pub const fn bool_attr(name: &str, enabled: bool) -> BoolAttr<'_> {
    BoolAttr { name, enabled }
}

/// Construct an optional attribute emitted only when `value` is `Some`.
#[must_use]
#[inline]
pub const fn opt_attr<'a>(name: &'a str, value: Option<&'a str>) -> OptionalAttr<'a> {
    OptionalAttr { name, value }
}

/// Construct an attribute emitted only when `value` is non-empty.
#[must_use]
#[inline]
pub const fn non_empty_attr<'a>(name: &'a str, value: &'a str) -> NonEmptyAttr<'a> {
    NonEmptyAttr { name, value }
}

/// Construct a URL-sanitized attribute (`href`, `src`, `action`, `formaction`, etc.).
#[must_use]
#[inline]
pub const fn url_attr<'a>(name: &'a str, url: &'a str) -> UrlAttr<'a> {
    UrlAttr { name, url }
}

/// Construct a URL-sanitized attribute omitted when `url` is empty.
#[must_use]
#[inline]
pub const fn non_empty_url_attr<'a>(name: &'a str, url: &'a str) -> NonEmptyUrlAttr<'a> {
    NonEmptyUrlAttr { name, url }
}

/// Conditionally include an attribute or attribute tuple when `cond` is `true`.
#[must_use]
#[inline]
pub const fn when_attr<A: HtmlAttr>(cond: bool, inner: A) -> ConditionalAttr<A> {
    ConditionalAttr { cond, inner }
}

/// Mergeable `class="..."` attribute.
#[must_use]
#[inline]
pub const fn cls(tokens: &str) -> ClassAttr<'_> {
    ClassAttr(tokens)
}

/// Mergeable `style="..."` attribute.
#[must_use]
#[inline]
pub const fn style(declaration: &str) -> StyleAttr<'_> {
    StyleAttr(declaration)
}

/// `data-<suffix>="..."` attribute (zero heap allocation).
#[must_use]
#[inline]
pub const fn data<'a>(suffix: &'a str, value: &'a str) -> PrefixedAttr<'a> {
    PrefixedAttr {
        prefix: "data-",
        suffix,
        value,
    }
}

/// `aria-<suffix>="..."` attribute (zero heap allocation).
#[must_use]
#[inline]
pub const fn aria<'a>(suffix: &'a str, value: &'a str) -> PrefixedAttr<'a> {
    PrefixedAttr {
        prefix: "aria-",
        suffix,
        value,
    }
}

/// Mergeable Datastar `data-on:<event>="..."` attribute.
#[must_use]
#[inline]
pub const fn datastar_event<'a>(event: &'a str, expr: &'a str) -> DatastarEventAttr<'a> {
    DatastarEventAttr { event, expr }
}

/// Alias for [`datastar_event`].
#[must_use]
#[inline]
pub const fn datastar_on<'a>(event: &'a str, expr: &'a str) -> DatastarEventAttr<'a> {
    DatastarEventAttr { event, expr }
}

/// Datastar `data-on:click="..."` attribute.
#[must_use]
#[inline]
pub const fn datastar_on_click(expr: &str) -> DatastarEventAttr<'_> {
    DatastarEventAttr {
        event: "click",
        expr,
    }
}

/// Datastar `data-on:submit__prevent="..."` attribute.
#[must_use]
#[inline]
pub const fn datastar_on_submit(expr: &str) -> DatastarEventAttr<'_> {
    DatastarEventAttr {
        event: "submit__prevent",
        expr,
    }
}

/// Datastar `data-on:input="..."` attribute.
#[must_use]
#[inline]
pub const fn datastar_on_input(expr: &str) -> DatastarEventAttr<'_> {
    DatastarEventAttr {
        event: "input",
        expr,
    }
}

/// Datastar `data-on:change="..."` attribute.
#[must_use]
#[inline]
pub const fn datastar_on_change(expr: &str) -> DatastarEventAttr<'_> {
    DatastarEventAttr {
        event: "change",
        expr,
    }
}

/// Datastar `data-on:keydown="..."` attribute.
#[must_use]
#[inline]
pub const fn datastar_on_keydown(expr: &str) -> DatastarEventAttr<'_> {
    DatastarEventAttr {
        event: "keydown",
        expr,
    }
}

/// Datastar `data-bind:<signal>=""` (or `data-bind="..."` when `signal` is empty).
#[must_use]
#[inline]
pub const fn datastar_bind(signal: &str) -> DynamicAttr<'_> {
    DynamicAttr {
        name: "data-bind",
        value: signal,
    }
}

/// Datastar `data-bind:<signal>="..."` two-way binding attribute.
#[must_use]
#[inline]
pub const fn datastar_bind_key<'a>(signal: &'a str, value: &'a str) -> PrefixedAttr<'a> {
    PrefixedAttr {
        prefix: "data-bind:",
        suffix: signal,
        value,
    }
}

/// Datastar `data-class:<name>="<expr>"` attribute.
#[must_use]
#[inline]
pub const fn datastar_class<'a>(class_name: &'a str, expr: &'a str) -> PrefixedAttr<'a> {
    PrefixedAttr {
        prefix: "data-class:",
        suffix: class_name,
        value: expr,
    }
}

/// Datastar `data-attr:<name>="<expr>"` attribute.
#[must_use]
#[inline]
pub const fn datastar_attr<'a>(attr_name: &'a str, expr: &'a str) -> PrefixedAttr<'a> {
    PrefixedAttr {
        prefix: "data-attr:",
        suffix: attr_name,
        value: expr,
    }
}

/// Datastar `data-style:<prop>="<expr>"` attribute.
#[must_use]
#[inline]
pub const fn datastar_style<'a>(prop: &'a str, expr: &'a str) -> PrefixedAttr<'a> {
    PrefixedAttr {
        prefix: "data-style:",
        suffix: prop,
        value: expr,
    }
}

/// Datastar `data-computed:<name>="<expr>"` attribute.
#[must_use]
#[inline]
pub const fn datastar_computed<'a>(name: &'a str, expr: &'a str) -> PrefixedAttr<'a> {
    PrefixedAttr {
        prefix: "data-computed:",
        suffix: name,
        value: expr,
    }
}

/// Datastar `data-signals="<json>"` attribute.
#[must_use]
#[inline]
pub const fn datastar_signals(json: &str) -> DynamicAttr<'_> {
    DynamicAttr {
        name: "data-signals",
        value: json,
    }
}

/// Datastar `data-text="<expr>"` attribute.
#[must_use]
#[inline]
pub const fn datastar_text(expr: &str) -> DynamicAttr<'_> {
    DynamicAttr {
        name: "data-text",
        value: expr,
    }
}

/// Datastar `data-show="<expr>"` attribute.
#[must_use]
#[inline]
pub const fn datastar_show(expr: &str) -> DynamicAttr<'_> {
    DynamicAttr {
        name: "data-show",
        value: expr,
    }
}

/// Datastar `data-indicator="<signal>"` attribute.
#[must_use]
#[inline]
pub const fn datastar_indicator(signal: &str) -> DynamicAttr<'_> {
    DynamicAttr {
        name: "data-indicator",
        value: signal,
    }
}

/// Datastar `data-ref="<name>"` attribute.
#[must_use]
#[inline]
pub const fn datastar_ref(name: &str) -> DynamicAttr<'_> {
    DynamicAttr {
        name: "data-ref",
        value: name,
    }
}

/// Datastar `data-init="<expr>"` attribute.
#[must_use]
#[inline]
pub const fn datastar_init(expr: &str) -> DynamicAttr<'_> {
    DynamicAttr {
        name: "data-init",
        value: expr,
    }
}

/// Datastar `data-effect="<expr>"` attribute.
#[must_use]
#[inline]
pub const fn datastar_effect(expr: &str) -> DynamicAttr<'_> {
    DynamicAttr {
        name: "data-effect",
        value: expr,
    }
}

/// Datastar `data-ignore` boolean attribute.
#[must_use]
#[inline]
pub const fn datastar_ignore(enabled: bool) -> BoolAttr<'static> {
    BoolAttr {
        name: "data-ignore",
        enabled,
    }
}

/// Datastar `data-preserve-attr="<attrs>"` attribute.
#[must_use]
#[inline]
pub const fn datastar_preserve_attr(attrs: &str) -> DynamicAttr<'_> {
    DynamicAttr {
        name: "data-preserve-attr",
        value: attrs,
    }
}

/// Generate concise typed constructors for standard string, URL, boolean, and integer attributes.
macro_rules! define_string_attrs {
    ($($(#[$meta:meta])* $fn_name:ident => $attr_name:literal),* $(,)?) => {
        $(
            $(#[$meta])*
            #[must_use]
            #[inline]
            pub const fn $fn_name(value: &str) -> DynamicAttr<'_> {
                DynamicAttr { name: $attr_name, value }
            }
        )*
    };
}

macro_rules! define_url_attrs {
    ($($(#[$meta:meta])* $fn_name:ident => $attr_name:literal),* $(,)?) => {
        $(
            $(#[$meta])*
            #[must_use]
            #[inline]
            pub const fn $fn_name(url: &str) -> UrlAttr<'_> {
                UrlAttr { name: $attr_name, url }
            }
        )*
    };
}

macro_rules! define_bool_attrs {
    ($($(#[$meta:meta])* $fn_name:ident => $attr_name:literal),* $(,)?) => {
        $(
            $(#[$meta])*
            #[must_use]
            #[inline]
            pub const fn $fn_name(enabled: bool) -> BoolAttr<'static> {
                BoolAttr { name: $attr_name, enabled }
            }
        )*
    };
}

define_url_attrs! {
    /// Sanitized `href="..."` attribute.
    href => "href",
    /// Sanitized `src="..."` attribute.
    src => "src",
    /// Sanitized `action="..."` attribute.
    action => "action",
    /// Sanitized `formaction="..."` attribute.
    formaction => "formaction",
    /// Sanitized `poster="..."` attribute.
    poster => "poster",
    /// Sanitized `cite="..."` attribute.
    cite => "cite",
}

define_string_attrs! {
    /// `id="..."` attribute.
    id_attr => "id",
    /// `name="..."` attribute.
    name_attr => "name",
    /// `value="..."` attribute.
    value_attr => "value",
    /// `type="..."` attribute.
    type_attr => "type",
    /// `for="..."` attribute.
    for_attr => "for",
    /// `method="..."` attribute.
    method => "method",
    /// `enctype="..."` attribute.
    enctype => "enctype",
    /// `placeholder="..."` attribute.
    placeholder => "placeholder",
    /// `title="..."` attribute.
    title_attr => "title",
    /// `alt="..."` attribute.
    alt => "alt",
    /// `rel="..."` attribute.
    rel => "rel",
    /// `target="..."` attribute.
    target => "target",
    /// `lang="..."` attribute.
    lang => "lang",
    /// `dir="..."` attribute.
    dir => "dir",
    /// `charset="..."` attribute.
    charset => "charset",
    /// `content="..."` attribute.
    content => "content",
    /// `http-equiv="..."` attribute.
    http_equiv => "http-equiv",
    /// `role="..."` attribute.
    role => "role",
    /// `slot="..."` attribute (HTML5 Shadow DOM slot assignment).
    slot_attr => "slot",
    /// `autocomplete="..."` attribute.
    autocomplete => "autocomplete",
    /// `min="..."` attribute.
    min => "min",
    /// `max="..."` attribute.
    max => "max",
    /// `step="..."` attribute.
    step => "step",
    /// `pattern="..."` attribute.
    pattern => "pattern",
    /// `accept="..."` attribute.
    accept => "accept",
    /// `width="..."` attribute.
    width => "width",
    /// `height="..."` attribute.
    height => "height",
    /// `scope="..."` attribute.
    scope_attr => "scope",
    /// `headers="..."` attribute.
    headers_attr => "headers",
    /// `download="..."` attribute.
    download => "download",
    /// `integrity="..."` attribute.
    integrity => "integrity",
    /// `crossorigin="..."` attribute.
    crossorigin => "crossorigin",
    /// `referrerpolicy="..."` attribute.
    referrerpolicy => "referrerpolicy",
    /// `loading="..."` attribute.
    loading => "loading",
    /// `decoding="..."` attribute.
    decoding => "decoding",
    /// `fetchpriority="..."` attribute.
    fetchpriority => "fetchpriority",
    /// `datetime="..."` attribute.
    datetime => "datetime",
    /// `media="..."` attribute.
    media => "media",
    /// `as="..."` attribute.
    as_attr => "as",
    /// `nonce="..."` attribute.
    nonce_attr => "nonce",
    /// `aria-label="..."` attribute.
    aria_label => "aria-label",
    /// `aria-labelledby="..."` attribute.
    aria_labelledby => "aria-labelledby",
    /// `aria-describedby="..."` attribute.
    aria_describedby => "aria-describedby",
    /// `aria-hidden="..."` attribute.
    aria_hidden => "aria-hidden",
    /// `aria-expanded="..."` attribute.
    aria_expanded => "aria-expanded",
    /// `aria-controls="..."` attribute.
    aria_controls => "aria-controls",
    /// `aria-current="..."` attribute.
    aria_current => "aria-current",
    /// `aria-live="..."` attribute.
    aria_live => "aria-live",
    /// `aria-atomic="..."` attribute.
    aria_atomic => "aria-atomic",
    /// `aria-busy="..."` attribute.
    aria_busy => "aria-busy",
    /// `aria-invalid="..."` attribute.
    aria_invalid => "aria-invalid",
    /// `aria-required="..."` attribute.
    aria_required => "aria-required",
    /// `aria-disabled="..."` attribute.
    aria_disabled => "aria-disabled",
    /// `aria-selected="..."` attribute.
    aria_selected => "aria-selected",
    /// `aria-checked="..."` attribute.
    aria_checked => "aria-checked",
    /// `aria-pressed="..."` attribute.
    aria_pressed => "aria-pressed",
    /// `aria-modal="..."` attribute.
    aria_modal => "aria-modal",
    /// `aria-haspopup="..."` attribute.
    aria_haspopup => "aria-haspopup",
    /// `aria-owns="..."` attribute.
    aria_owns => "aria-owns",
    /// `aria-errormessage="..."` attribute.
    aria_errormessage => "aria-errormessage",
    /// SVG `xmlns="..."` attribute.
    xmlns => "xmlns",
    /// SVG `viewBox="..."` attribute.
    view_box => "viewBox",
    /// SVG `d="..."` attribute.
    d => "d",
    /// SVG `fill="..."` attribute.
    fill => "fill",
    /// SVG `stroke="..."` attribute.
    stroke => "stroke",
    /// SVG `stroke-width="..."` attribute.
    stroke_width => "stroke-width",
    /// SVG `stroke-linecap="..."` attribute.
    stroke_linecap => "stroke-linecap",
    /// SVG `stroke-linejoin="..."` attribute.
    stroke_linejoin => "stroke-linejoin",
    /// SVG `cx="..."` attribute.
    cx => "cx",
    /// SVG `cy="..."` attribute.
    cy => "cy",
    /// SVG `r="..."` attribute.
    r => "r",
    /// SVG `rx="..."` attribute.
    rx => "rx",
    /// SVG `ry="..."` attribute.
    ry => "ry",
    /// SVG `x="..."` attribute.
    x => "x",
    /// SVG `y="..."` attribute.
    y => "y",
    /// SVG `x1="..."` attribute.
    x1 => "x1",
    /// SVG `y1="..."` attribute.
    y1 => "y1",
    /// SVG `x2="..."` attribute.
    x2 => "x2",
    /// SVG `y2="..."` attribute.
    y2 => "y2",
    /// SVG `points="..."` attribute.
    points => "points",
    /// SVG `transform="..."` attribute.
    transform => "transform",
    /// SVG `opacity="..."` attribute.
    opacity => "opacity",
    /// SVG `preserveAspectRatio="..."` attribute.
    preserve_aspect_ratio => "preserveAspectRatio",
    /// Declarative Shadow DOM `shadowrootmode="..."` attribute.
    shadowrootmode => "shadowrootmode",
}

define_bool_attrs! {
    /// `disabled` boolean attribute.
    disabled => "disabled",
    /// `checked` boolean attribute.
    checked => "checked",
    /// `selected` boolean attribute.
    selected => "selected",
    /// `required` boolean attribute.
    required => "required",
    /// `readonly` boolean attribute.
    readonly => "readonly",
    /// `hidden` boolean attribute.
    hidden => "hidden",
    /// `open` boolean attribute.
    open => "open",
    /// `autofocus` boolean attribute.
    autofocus => "autofocus",
    /// `multiple` boolean attribute.
    multiple => "multiple",
    /// `novalidate` boolean attribute.
    novalidate => "novalidate",
    /// `defer` boolean attribute.
    defer_attr => "defer",
    /// `async` boolean attribute.
    async_attr => "async",
    /// Declarative Shadow DOM `shadowrootdelegatesfocus` boolean attribute.
    shadowrootdelegatesfocus => "shadowrootdelegatesfocus",
    /// Declarative Shadow DOM `shadowrootclonable` boolean attribute.
    shadowrootclonable => "shadowrootclonable",
    /// Declarative Shadow DOM `shadowrootserializable` boolean attribute.
    shadowrootserializable => "shadowrootserializable",
}

/// `tabindex="..."` integer attribute.
#[must_use]
#[inline]
pub const fn tabindex(value: i64) -> IntAttr<'static> {
    IntAttr {
        name: "tabindex",
        value,
    }
}

/// `rows="..."` integer attribute.
#[must_use]
#[inline]
pub const fn rows(value: i64) -> IntAttr<'static> {
    IntAttr {
        name: "rows",
        value,
    }
}

/// `cols="..."` integer attribute.
#[must_use]
#[inline]
pub const fn cols(value: i64) -> IntAttr<'static> {
    IntAttr {
        name: "cols",
        value,
    }
}

/// `colspan="..."` integer attribute.
#[must_use]
#[inline]
pub const fn colspan(value: i64) -> IntAttr<'static> {
    IntAttr {
        name: "colspan",
        value,
    }
}

/// `rowspan="..."` integer attribute.
#[must_use]
#[inline]
pub const fn rowspan(value: i64) -> IntAttr<'static> {
    IntAttr {
        name: "rowspan",
        value,
    }
}

// ---------------------------------------------------------------------------
// Non-generic stack-erased HtmlAttrs, typed dynamic AttrValue, and component routing helpers
// ---------------------------------------------------------------------------

const EMPTY_HTML_ATTR: &dyn HtmlAttr = &NoAttrs;

/// Zero-heap, borrow-checked, type-erased HTML attribute bundle (2 machine words on stack).
///
/// Components declared with `#[html_component]` accept `#[attrs] attrs: HtmlAttrs<'a>` and spread
/// them onto inner tags with `..attrs` so every component compiles **once** (no generic
/// monomorphization bloat) while preserving deterministic `class`, `style`, and Datastar
/// `data-on:*` merging with zero fixed attribute cap.
#[derive(Clone, Copy)]
pub struct HtmlAttrs<'a> {
    inner: &'a dyn HtmlAttr,
}

impl<'a> HtmlAttrs<'a> {
    /// Empty attribute bundle backed by a zero-sized static reference.
    #[must_use]
    #[inline]
    pub const fn empty() -> Self {
        Self {
            inner: EMPTY_HTML_ATTR,
        }
    }

    /// Erase any borrowed [`HtmlAttr`] into a 2-word stack reference with zero heap allocation.
    #[must_use]
    #[inline]
    pub fn from_attr<A: HtmlAttr>(attr: &'a A) -> Self {
        Self { inner: attr }
    }
}

impl Default for HtmlAttrs<'_> {
    #[inline]
    fn default() -> Self {
        Self::empty()
    }
}

impl fmt::Debug for HtmlAttrs<'_> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("HtmlAttrs(..)")
    }
}

impl HtmlAttr for HtmlAttrs<'_> {
    #[inline]
    fn emit_non_merged(&self, sink: &mut HtmlSink<'_>) {
        self.inner.emit_non_merged(sink);
    }

    #[inline]
    fn has_class(&self) -> bool {
        self.inner.has_class()
    }

    #[inline]
    fn emit_class_parts(&self, sink: &mut HtmlSink<'_>, first: &mut bool) {
        self.inner.emit_class_parts(sink, first);
    }

    #[inline]
    fn has_style(&self) -> bool {
        self.inner.has_style()
    }

    #[inline]
    fn emit_style_parts(&self, sink: &mut HtmlSink<'_>, first: &mut bool) {
        self.inner.emit_style_parts(sink, first);
    }

    #[inline]
    fn has_datastar_events(&self) -> bool {
        self.inner.has_datastar_events()
    }

    #[inline]
    fn visit_event_names(&self, visitor: &mut dyn FnMut(&str)) {
        self.inner.visit_event_names(visitor);
    }

    #[inline]
    fn emit_event_parts(&self, event: &str, sink: &mut HtmlSink<'_>, first: &mut bool) {
        self.inner.emit_event_parts(event, sink, first);
    }
}

/// Zero-allocation attribute value trait powering `html!` `name=(expr)` and `name=[opt]`.
///
/// String-backed values (`&str`, `String`, `Cow<'_, str>`) expose [`Self::as_attr_str`] so URL
/// sanitization and `class` / `style` / `data-on:*` merging work seamlessly, while numeric and
/// primitive types format directly into [`HtmlSink`] without allocating a `String`.
pub trait AttrValue {
    /// Borrow as `&str` when inspectable (enables URL validation and `class`/`style`/`data-on:*` merging).
    fn as_attr_str(&self) -> Option<&str> {
        None
    }

    /// Write HTML-attribute-escaped bytes directly into `sink`.
    fn write_escaped_attr_into(&self, sink: &mut HtmlSink<'_>);
}

impl AttrValue for str {
    #[inline]
    fn as_attr_str(&self) -> Option<&str> {
        Some(self)
    }

    #[inline]
    fn write_escaped_attr_into(&self, sink: &mut HtmlSink<'_>) {
        sink.write_escaped_attr(self);
    }
}

impl AttrValue for String {
    #[inline]
    fn as_attr_str(&self) -> Option<&str> {
        Some(self.as_str())
    }

    #[inline]
    fn write_escaped_attr_into(&self, sink: &mut HtmlSink<'_>) {
        sink.write_escaped_attr(self.as_str());
    }
}

impl AttrValue for std::borrow::Cow<'_, str> {
    #[inline]
    fn as_attr_str(&self) -> Option<&str> {
        Some(self.as_ref())
    }

    #[inline]
    fn write_escaped_attr_into(&self, sink: &mut HtmlSink<'_>) {
        sink.write_escaped_attr(self.as_ref());
    }
}

impl AttrValue for std::sync::Arc<str> {
    #[inline]
    fn as_attr_str(&self) -> Option<&str> {
        Some(self.as_ref())
    }

    #[inline]
    fn write_escaped_attr_into(&self, sink: &mut HtmlSink<'_>) {
        sink.write_escaped_attr(self.as_ref());
    }
}

macro_rules! impl_display_attr_values {
    ($($ty:ty),* $(,)?) => {
        $(
            impl AttrValue for $ty {
                #[inline]
                fn write_escaped_attr_into(&self, sink: &mut HtmlSink<'_>) {
                    sink.write_escaped_display(self);
                }
            }
        )*
    };
}

impl_display_attr_values!(bool, char, u8, u16, u32, u64, u128, usize, i8, i16, i32, i64, i128, isize);

impl<T: AttrValue + ?Sized> AttrValue for &T {
    #[inline]
    fn as_attr_str(&self) -> Option<&str> {
        (**self).as_attr_str()
    }

    #[inline]
    fn write_escaped_attr_into(&self, sink: &mut HtmlSink<'_>) {
        (**self).write_escaped_attr_into(sink);
    }
}

/// Typed value-backed HTML attribute (`name=(expr)`) preserving URL validation and `class`/`style`/`data-on:*` merging.
#[derive(Clone, Copy, Debug)]
pub struct ValueAttr<'a, V> {
    /// Attribute name.
    pub name: &'a str,
    /// Attribute value implementing [`AttrValue`].
    pub value: V,
}

impl<V: AttrValue> HtmlAttr for ValueAttr<'_, V> {
    fn emit_non_merged(&self, sink: &mut HtmlSink<'_>) {
        if eq_ascii_ci(self.name, "class")
            || eq_ascii_ci(self.name, "style")
            || strip_datastar_on_prefix(self.name).is_some()
        {
            if self.value.as_attr_str().is_none() {
                sink.record_error(HtmlError::InvalidAttributeName);
            }
            return;
        }
        if is_url_attr_name(self.name) {
            if let Some(url) = self.value.as_attr_str() {
                write_named_attr(sink, self.name, url, true);
            } else {
                sink.record_error(HtmlError::UnsafeUrl);
            }
            return;
        }
        sink.write_raw_byte(b' ');
        sink.write_validated_attr_name(self.name);
        sink.write_static("=\"");
        self.value.write_escaped_attr_into(sink);
        sink.write_raw_byte(b'"');
    }

    fn has_class(&self) -> bool {
        self.value.as_attr_str().is_some_and(|value| {
            DynamicAttr {
                name: self.name,
                value,
            }
            .has_class()
        })
    }

    fn emit_class_parts(&self, sink: &mut HtmlSink<'_>, first: &mut bool) {
        if let Some(value) = self.value.as_attr_str() {
            DynamicAttr {
                name: self.name,
                value,
            }
            .emit_class_parts(sink, first);
        }
    }

    fn has_style(&self) -> bool {
        self.value.as_attr_str().is_some_and(|value| {
            DynamicAttr {
                name: self.name,
                value,
            }
            .has_style()
        })
    }

    fn emit_style_parts(&self, sink: &mut HtmlSink<'_>, first: &mut bool) {
        if let Some(value) = self.value.as_attr_str() {
            DynamicAttr {
                name: self.name,
                value,
            }
            .emit_style_parts(sink, first);
        }
    }

    fn has_datastar_events(&self) -> bool {
        self.value.as_attr_str().is_some_and(|value| {
            DynamicAttr {
                name: self.name,
                value,
            }
            .has_datastar_events()
        })
    }

    fn visit_event_names(&self, visitor: &mut dyn FnMut(&str)) {
        if let Some(value) = self.value.as_attr_str() {
            DynamicAttr {
                name: self.name,
                value,
            }
            .visit_event_names(visitor);
        }
    }

    fn emit_event_parts(&self, event: &str, sink: &mut HtmlSink<'_>, first: &mut bool) {
        if let Some(value) = self.value.as_attr_str() {
            DynamicAttr {
                name: self.name,
                value,
            }
            .emit_event_parts(event, sink, first);
        }
    }
}

/// Optional attribute value trait powering `html!` `name=[opt]` for `Option<&str>`, `Option<String>`, `&Option<T>`, etc.
pub trait OptAttrValue {
    /// Borrowed inner value type implementing [`AttrValue`].
    type Item: AttrValue + ?Sized;

    /// Borrow the inner value when `Some`.
    fn as_opt_attr_value(&self) -> Option<&Self::Item>;
}

impl<T: AttrValue> OptAttrValue for Option<T> {
    type Item = T;

    #[inline]
    fn as_opt_attr_value(&self) -> Option<&T> {
        self.as_ref()
    }
}

impl<T: OptAttrValue + ?Sized> OptAttrValue for &T {
    type Item = T::Item;

    #[inline]
    fn as_opt_attr_value(&self) -> Option<&Self::Item> {
        (**self).as_opt_attr_value()
    }
}

/// Optional typed attribute (`name=[opt]`) emitted only when `Some`.
#[derive(Clone, Copy, Debug)]
pub struct OptValueAttr<'a, V> {
    /// Attribute name.
    pub name: &'a str,
    /// Optional value implementing [`OptAttrValue`].
    pub value: V,
}

impl<V: OptAttrValue> HtmlAttr for OptValueAttr<'_, V> {
    fn emit_non_merged(&self, sink: &mut HtmlSink<'_>) {
        if let Some(value) = self.value.as_opt_attr_value() {
            ValueAttr {
                name: self.name,
                value,
            }
            .emit_non_merged(sink);
        }
    }

    fn has_class(&self) -> bool {
        self.value.as_opt_attr_value().is_some_and(|value| {
            ValueAttr {
                name: self.name,
                value,
            }
            .has_class()
        })
    }

    fn emit_class_parts(&self, sink: &mut HtmlSink<'_>, first: &mut bool) {
        if let Some(value) = self.value.as_opt_attr_value() {
            ValueAttr {
                name: self.name,
                value,
            }
            .emit_class_parts(sink, first);
        }
    }

    fn has_style(&self) -> bool {
        self.value.as_opt_attr_value().is_some_and(|value| {
            ValueAttr {
                name: self.name,
                value,
            }
            .has_style()
        })
    }

    fn emit_style_parts(&self, sink: &mut HtmlSink<'_>, first: &mut bool) {
        if let Some(value) = self.value.as_opt_attr_value() {
            ValueAttr {
                name: self.name,
                value,
            }
            .emit_style_parts(sink, first);
        }
    }

    fn has_datastar_events(&self) -> bool {
        self.value.as_opt_attr_value().is_some_and(|value| {
            ValueAttr {
                name: self.name,
                value,
            }
            .has_datastar_events()
        })
    }

    fn visit_event_names(&self, visitor: &mut dyn FnMut(&str)) {
        if let Some(value) = self.value.as_opt_attr_value() {
            ValueAttr {
                name: self.name,
                value,
            }
            .visit_event_names(visitor);
        }
    }

    fn emit_event_parts(&self, event: &str, sink: &mut HtmlSink<'_>, first: &mut bool) {
        if let Some(value) = self.value.as_opt_attr_value() {
            ValueAttr {
                name: self.name,
                value,
            }
            .emit_event_parts(event, sink, first);
        }
    }
}

/// Construct a value-backed HTML attribute (`name=(expr)`).
#[must_use]
#[inline]
pub const fn attr_value<V: AttrValue>(name: &str, value: V) -> ValueAttr<'_, V> {
    ValueAttr { name, value }
}

/// Construct an optional value-backed HTML attribute (`name=[opt]`).
#[must_use]
#[inline]
pub const fn opt_attr_value<V: OptAttrValue>(name: &str, value: V) -> OptValueAttr<'_, V> {
    OptValueAttr { name, value }
}

/// Zero-allocation concatenated attribute emitting `name="<prefix><suffix>"` directly into [`HtmlSink`].
///
/// Used by accessible inline components (`TextField`, `Dialog`) to wire `aria-labelledby`,
/// `aria-describedby`, and paired element IDs without allocating any `String`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ConcatAttr<'a> {
    /// Attribute name (e.g. `"id"`, `"aria-labelledby"`, `"aria-describedby"`).
    pub name: &'a str,
    /// Escaped prefix portion (e.g. component `id`).
    pub prefix: &'a str,
    /// Escaped suffix portion (e.g. `"-title"`, `"-desc"`).
    pub suffix: &'a str,
}

impl HtmlAttr for ConcatAttr<'_> {
    fn emit_non_merged(&self, sink: &mut HtmlSink<'_>) {
        sink.write_raw_byte(b' ');
        sink.write_validated_attr_name(self.name);
        sink.write_static("=\"");
        sink.write_escaped_attr(self.prefix);
        sink.write_escaped_attr(self.suffix);
        sink.write_raw_byte(b'"');
    }
}

/// Attribute adapter forwarding all attributes from `inner` EXCEPT Datastar `data-on:<excluded_event>`.
#[derive(Clone, Copy, Debug)]
pub struct ExcludeDatastarEventAttr<'a, A> {
    /// Underlying attribute group.
    pub inner: A,
    /// Datastar event suffix to exclude (matched case-insensitively).
    pub excluded_event: &'a str,
}

impl<A: HtmlAttr> HtmlAttr for ExcludeDatastarEventAttr<'_, A> {
    fn emit_non_merged(&self, sink: &mut HtmlSink<'_>) {
        self.inner.emit_non_merged(sink);
    }

    fn has_class(&self) -> bool {
        self.inner.has_class()
    }

    fn emit_class_parts(&self, sink: &mut HtmlSink<'_>, first: &mut bool) {
        self.inner.emit_class_parts(sink, first);
    }

    fn has_style(&self) -> bool {
        self.inner.has_style()
    }

    fn emit_style_parts(&self, sink: &mut HtmlSink<'_>, first: &mut bool) {
        self.inner.emit_style_parts(sink, first);
    }

    fn has_datastar_events(&self) -> bool {
        let mut found = false;
        self.inner.visit_event_names(&mut |ev| {
            if !eq_ascii_ci(ev, self.excluded_event) {
                found = true;
            }
        });
        found
    }

    fn visit_event_names(&self, visitor: &mut dyn FnMut(&str)) {
        self.inner.visit_event_names(&mut |ev| {
            if !eq_ascii_ci(ev, self.excluded_event) {
                visitor(ev);
            }
        });
    }

    fn emit_event_parts(&self, event: &str, sink: &mut HtmlSink<'_>, first: &mut bool) {
        if !eq_ascii_ci(event, self.excluded_event) {
            self.inner.emit_event_parts(event, sink, first);
        }
    }
}

/// Attribute adapter extracting ONLY `data-on:<from_event>` handlers from `inner` and emitting
/// them as `data-on:<to_event>` (enabling deterministic `Dialog` `data-on:close` -> close-button `data-on:click` routing).
#[derive(Clone, Copy, Debug)]
pub struct RemapDatastarEventAttr<'a, A> {
    /// Underlying attribute group.
    pub inner: A,
    /// Source Datastar event suffix to extract (matched case-insensitively).
    pub from_event: &'a str,
    /// Target Datastar event suffix to emit.
    pub to_event: &'a str,
}

impl<A: HtmlAttr> HtmlAttr for RemapDatastarEventAttr<'_, A> {
    fn emit_non_merged(&self, _sink: &mut HtmlSink<'_>) {}

    fn has_datastar_events(&self) -> bool {
        let mut found = false;
        self.inner.visit_event_names(&mut |ev| {
            if eq_ascii_ci(ev, self.from_event) {
                found = true;
            }
        });
        found
    }

    fn visit_event_names(&self, visitor: &mut dyn FnMut(&str)) {
        if self.has_datastar_events() {
            visitor(self.to_event);
        }
    }

    fn emit_event_parts(&self, event: &str, sink: &mut HtmlSink<'_>, first: &mut bool) {
        if eq_ascii_ci(event, self.to_event) {
            self.inner.emit_event_parts(self.from_event, sink, first);
        }
    }
}

/// Emit/merge helpers shared by ordered attribute-pair collections (`BTreeMap`, slices, `Vec`).
fn emit_pair_non_merged(name: &str, value: &str, sink: &mut HtmlSink<'_>) {
    DynamicAttr { name, value }.emit_non_merged(sink);
}

impl<K: AsRef<str>, V: AsRef<str>> HtmlAttr for std::collections::BTreeMap<K, V> {
    fn emit_non_merged(&self, sink: &mut HtmlSink<'_>) {
        for (name, value) in self {
            emit_pair_non_merged(name.as_ref(), value.as_ref(), sink);
        }
    }

    fn has_class(&self) -> bool {
        self.iter().any(|(k, v)| {
            DynamicAttr {
                name: k.as_ref(),
                value: v.as_ref(),
            }
            .has_class()
        })
    }

    fn emit_class_parts(&self, sink: &mut HtmlSink<'_>, first: &mut bool) {
        for (k, v) in self {
            DynamicAttr {
                name: k.as_ref(),
                value: v.as_ref(),
            }
            .emit_class_parts(sink, first);
        }
    }

    fn has_style(&self) -> bool {
        self.iter().any(|(k, v)| {
            DynamicAttr {
                name: k.as_ref(),
                value: v.as_ref(),
            }
            .has_style()
        })
    }

    fn emit_style_parts(&self, sink: &mut HtmlSink<'_>, first: &mut bool) {
        for (k, v) in self {
            DynamicAttr {
                name: k.as_ref(),
                value: v.as_ref(),
            }
            .emit_style_parts(sink, first);
        }
    }

    fn has_datastar_events(&self) -> bool {
        self.iter().any(|(k, v)| {
            DynamicAttr {
                name: k.as_ref(),
                value: v.as_ref(),
            }
            .has_datastar_events()
        })
    }

    fn visit_event_names(&self, visitor: &mut dyn FnMut(&str)) {
        for (k, v) in self {
            DynamicAttr {
                name: k.as_ref(),
                value: v.as_ref(),
            }
            .visit_event_names(visitor);
        }
    }

    fn emit_event_parts(&self, event: &str, sink: &mut HtmlSink<'_>, first: &mut bool) {
        for (k, v) in self {
            DynamicAttr {
                name: k.as_ref(),
                value: v.as_ref(),
            }
            .emit_event_parts(event, sink, first);
        }
    }
}

impl<K: AsRef<str>, V: AsRef<str>> HtmlAttr for [(K, V)] {
    fn emit_non_merged(&self, sink: &mut HtmlSink<'_>) {
        for (name, value) in self {
            emit_pair_non_merged(name.as_ref(), value.as_ref(), sink);
        }
    }

    fn has_class(&self) -> bool {
        self.iter().any(|(k, v)| {
            DynamicAttr {
                name: k.as_ref(),
                value: v.as_ref(),
            }
            .has_class()
        })
    }

    fn emit_class_parts(&self, sink: &mut HtmlSink<'_>, first: &mut bool) {
        for (k, v) in self {
            DynamicAttr {
                name: k.as_ref(),
                value: v.as_ref(),
            }
            .emit_class_parts(sink, first);
        }
    }

    fn has_style(&self) -> bool {
        self.iter().any(|(k, v)| {
            DynamicAttr {
                name: k.as_ref(),
                value: v.as_ref(),
            }
            .has_style()
        })
    }

    fn emit_style_parts(&self, sink: &mut HtmlSink<'_>, first: &mut bool) {
        for (k, v) in self {
            DynamicAttr {
                name: k.as_ref(),
                value: v.as_ref(),
            }
            .emit_style_parts(sink, first);
        }
    }

    fn has_datastar_events(&self) -> bool {
        self.iter().any(|(k, v)| {
            DynamicAttr {
                name: k.as_ref(),
                value: v.as_ref(),
            }
            .has_datastar_events()
        })
    }

    fn visit_event_names(&self, visitor: &mut dyn FnMut(&str)) {
        for (k, v) in self {
            DynamicAttr {
                name: k.as_ref(),
                value: v.as_ref(),
            }
            .visit_event_names(visitor);
        }
    }

    fn emit_event_parts(&self, event: &str, sink: &mut HtmlSink<'_>, first: &mut bool) {
        for (k, v) in self {
            DynamicAttr {
                name: k.as_ref(),
                value: v.as_ref(),
            }
            .emit_event_parts(event, sink, first);
        }
    }
}

impl<K: AsRef<str>, V: AsRef<str>> HtmlAttr for Vec<(K, V)> {
    fn emit_non_merged(&self, sink: &mut HtmlSink<'_>) {
        self.as_slice().emit_non_merged(sink);
    }

    fn has_class(&self) -> bool {
        self.as_slice().has_class()
    }

    fn emit_class_parts(&self, sink: &mut HtmlSink<'_>, first: &mut bool) {
        self.as_slice().emit_class_parts(sink, first);
    }

    fn has_style(&self) -> bool {
        self.as_slice().has_style()
    }

    fn emit_style_parts(&self, sink: &mut HtmlSink<'_>, first: &mut bool) {
        self.as_slice().emit_style_parts(sink, first);
    }

    fn has_datastar_events(&self) -> bool {
        self.as_slice().has_datastar_events()
    }

    fn visit_event_names(&self, visitor: &mut dyn FnMut(&str)) {
        self.as_slice().visit_event_names(visitor);
    }

    fn emit_event_parts(&self, event: &str, sink: &mut HtmlSink<'_>, first: &mut bool) {
        self.as_slice().emit_event_parts(event, sink, first);
    }
}
