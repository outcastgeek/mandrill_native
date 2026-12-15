//! The content sanitation policy and its sanitizer.
//!
//! Author-supplied HTML is filtered by a usage-oriented policy: `class` matching a
//! paragraph-safe pattern globally, `id` matching `^[A-Za-z][A-Za-z0-9_\-:.]*$` on
//! `h1`–`h6`, `style` on `span`, `code` and `pre`, and data attributes. This module
//! owns that policy as explicit data and applies it with token dispatch, attribute
//! filtering, URL validation and `rel="nofollow"` handling.
//!
//! # Policy behavior
//!
//! - The element/attribute allow list covers standard attributes, URLs, lists,
//!   tables and images plus the four additions above.
//! - Attribute values use explicit value rules. The `nowrap` rule is intentionally
//!   match-always (`(?i)|nowrap` has an empty alternative), and that behavior is kept.
//! - Attribute policies are element-specific first and global second, so a heading
//!   `id` that fails the heading rule still passes through the global `id` rule.
//! - A start tag whose attributes are all filtered out is dropped — including its
//!   closing tag — unless the element is in the seeded valid-without-attributes set.
//!   That set, not the allow list, decides this: `a`, `img` and `meter` are dropped
//!   without a surviving attribute while `tr`, `td` and `q` are not. Its text content
//!   is kept.
//! - Disallowed start/end tags are dropped; their text content is kept and escaped
//!   unless the element is in the skip-content set (`frame`, `frameset`, `iframe`,
//!   `noembed`, `noframes`, `noscript`, `nostyle`, `object`, `script`, `style`,
//!   `title`), which suppresses character content while open. Comments and doctypes
//!   are dropped; `script` and `style` tags and their raw text are dropped.
//! - Linkable elements have their URL attributes validated and replaced by the
//!   validated URL: `a`/`area`/`base`/`link` `href`, `blockquote`/`del`/`ins`/`q`
//!   `cite`, and `audio`/`embed`/`iframe`/`img`/`script`/`source`/`track`/`video`
//!   `src`. A `data:` value is never accepted because the policy allows only
//!   `mailto`, `http` and `https`.
//! - `rel="nofollow"` is appended to a link element that carries an `href`, and an
//!   existing `rel` value gains ` nofollow` when it does not already contain it.
//! - The surviving token stream is written by `html5ever`'s HTML serializer, not by
//!   this module: element delimiters, attribute values and character data are the
//!   serializer's output, so no tag, attribute or text is assembled here. Element
//!   names are normalized (`QuoteToASCII` then lowercasing) before the
//!   `script`/`style` guard.
//! - Raw-text tokenizer states are selected from a tag-name table: `script` is
//!   script data, `style`, `iframe`, `noembed`, `noframes`, `noscript` and `xmp` are
//!   raw text, `textarea` and `title` are RCDATA, and `plaintext` is the plaintext
//!   state. Raw text therefore never becomes active markup.
//! - No style policies are declared, so a `style` attribute is an ordinary allowed
//!   attribute value and no CSS parsing is involved.
//!
//! # Native parser and serializer boundaries
//!
//! URL components are validated and encoded with the source policy: allowed scheme
//! names normalize to lowercase, authority/port/IPv6 syntax is checked, valid raw
//! path/fragment escapes remain intact, and opaque data and raw queries stay raw.
//! No WHATWG host/path rewriting or new URL scheme policy is introduced.
//!
//! - **Serializer spelling.** The filtered content is serialized by `html5ever`, so
//!   its exact bytes differ from a token-preserving renderer where the two spell the
//!   same content differently: a self-closing non-void element is written
//!   `<name></name>` (the serializer has no self-closing form) and a self-closing void
//!   element `<name>` rather than `<name/>`; `"` in an attribute value is `&quot;` and
//!   a non-breaking space is `&nbsp;`; `'`, `"` and `\r` in character data are not
//!   escaped. Filtering decisions, attribute selection and text suppression are
//!   unaffected.
//! - **Tokenizer diagnostics.** HTML is tokenized with a WHATWG tokenizer, so
//!   character references, raw-text elements and error recovery do not need a
//!   hand-written replacement. Differences on malformed input are not enumerated.
//! - **NUL character data.** Default-data NUL tokens remain NUL character data;
//!   RCDATA/raw-text states replace NUL with U+FFFD in the native tokenizer,
//!   matching the source tokenizer's state-specific conversion.
//!
//! These native representation differences are disclosed; exact malformed-token
//! or serializer byte identity is not claimed and no renderer fork is introduced.

use std::borrow::Cow;
use std::cell::RefCell;
use std::fmt::Write as _;
use std::io;
use std::num::NonZeroUsize;

use crate::byte_text::BufferWriter;
use effect::memory::{
    Buffer, BufferView, Bytes, FixedVector, MemoryError, PreparedMemory, RegionId, SlotLease,
    SlotPool,
};
use html5ever::serialize::{HtmlSerializer, SerializeOpts, Serializer, TraversalScope};
use html5ever::tendril::StrTendril;
use html5ever::tokenizer::states::RawKind;
use html5ever::tokenizer::{
    BufferQueue, Tag, TagKind, Token, TokenSink, TokenSinkResult, Tokenizer, TokenizerOpts,
};
use html5ever::{LocalName, QualName, ns};

/// Filter one element's attributes under the content sanitation policy.
///
/// Order: data attributes, then element rules, then global rules; an empty
/// result returns before the URL policy; otherwise URL attributes are validated
/// and `rel="nofollow"` is applied to link elements.
fn sanitize_attributes<'a>(
    element: &str,
    attrs: &'a [html5ever::Attribute],
) -> CleanAttributes<'a> {
    if attrs.is_empty() {
        return CleanAttributes::default();
    }
    let mut clean = CleanAttributes {
        entries: Vec::with_capacity(attrs.len()),
    };
    for attribute in attrs {
        let key = attribute_key(attribute);
        let value: &'a str = &attribute.value;
        if is_data_attribute(&key)
            || element_rule_matches(element, &key, value)
            || global_rule_matches(&key, value)
        {
            clean.push_attribute(attribute, &key, value);
        }
    }
    if clean.is_empty() {
        return clean;
    }
    clean.retain_valid_urls(element);
    if is_link_element(element) {
        clean.add_nofollow();
    }
    clean
}

/// Validate one URL value against the content policy.
///
/// A value with a space, tab or newline is rejected: a `data:`
/// rescue path exists only to make a data URI parseable, and this policy allows
/// no `data` scheme, so it can never produce an accepted result here.
fn sanitize_url(raw: &str) -> Option<Cow<'_, str>> {
    let trimmed = raw.trim();
    if trimmed
        .bytes()
        .any(|byte| byte == b' ' || byte.is_ascii_control())
    {
        return None;
    }
    let parsed = parse_scheme(trimmed);
    let scheme = match &parsed {
        ParsedScheme::Invalid => return None,
        ParsedScheme::Relative => None,
        ParsedScheme::Absolute(scheme) => {
            if !matches!(scheme.as_ref(), "mailto" | "http" | "https") {
                return None;
            }
            Some(scheme.as_ref())
        }
    };
    let encoded = encode_content_url(trimmed, scheme)?;
    (!encoded.is_empty()).then_some(encoded)
}

/// The allowed attributes of one element, in their surviving source order.
#[derive(Debug, Default)]
struct CleanAttributes<'a> {
    /// The attribute name/value pairs.
    entries: Vec<(QualName, Cow<'a, str>)>,
}

impl<'a> CleanAttributes<'a> {
    /// Append one surviving attribute, reusing the tokenizer's `LocalName` atom when unprefixed.
    fn push_attribute(&mut self, attribute: &html5ever::Attribute, key: &str, value: &'a str) {
        let local = if attribute.name.prefix.is_none() {
            attribute.name.local.clone()
        } else {
            LocalName::from(key)
        };
        self.entries
            .push((QualName::new(None, ns!(), local), Cow::Borrowed(value)));
    }

    /// Append one static attribute.
    fn push_static(&mut self, key: &'static str, value: &'static str) {
        self.entries.push((
            QualName::new(None, ns!(), LocalName::from(key)),
            Cow::Borrowed(value),
        ));
    }

    /// Whether no attribute survived.
    const fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    /// Whether an attribute with this name survived.
    fn contains(&self, key: &str) -> bool {
        self.entries.iter().any(|(name, _)| &*name.local == key)
    }

    /// Drop or rewrite the URL attributes of a linkable element.
    fn retain_valid_urls(&mut self, element: &str) {
        self.entries.retain_mut(|(key, value)| {
            if is_url_attribute(element, key.local.as_ref()) {
                let Some(url) = sanitize_url(value.as_ref()) else {
                    return false;
                };
                match url {
                    Cow::Borrowed(borrowed) => {
                        if borrowed.len() != value.len() {
                            *value = Cow::Owned(borrowed.to_owned());
                        }
                    }
                    Cow::Owned(owned) => *value = Cow::Owned(owned),
                }
            }
            true
        });
    }

    /// Apply the `rel="nofollow"` rule for link elements with an `href`.
    fn add_nofollow(&mut self) {
        if !self.contains("href") {
            return;
        }
        let mut nofollow_found = false;
        for (key, value) in &mut self.entries {
            if &*key.local == "rel" {
                if !value.contains("nofollow") {
                    value.to_mut().push_str(" nofollow");
                }
                nofollow_found = true;
            }
        }
        if !nofollow_found {
            self.push_static("rel", "nofollow");
        }
    }
}

/// Lightweight tracking of whether the most recently started element is `script` or `style`.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
enum RecentTag {
    /// Any tag other than `script` or `style`, or no open tag.
    #[default]
    Other,
    /// An open `script` tag whose character data must be suppressed.
    Script,
    /// An open `style` tag whose character data must be suppressed.
    Style,
}

impl RecentTag {
    /// Classify a tag name with the ASCII-only unsafe-element check.
    ///
    /// Non-ASCII lookalikes (such as Cyrillic `і`) escape to `\uXXXX` under the
    /// policy's normalization and therefore never match `script` or `style`.
    const fn classify(name: &str) -> Self {
        if name.eq_ignore_ascii_case("script") {
            Self::Script
        } else if name.eq_ignore_ascii_case("style") {
            Self::Style
        } else {
            Self::Other
        }
    }

    /// Whether this tag suppresses character content and is dropped outright.
    const fn is_unsafe(self) -> bool {
        !matches!(self, Self::Other)
    }
}

/// The sanitizer state for one document.
struct SanitizeState<W: io::Write> {
    /// The serializer that writes the surviving tokens.
    ///
    /// The surviving tokens are written by the HTML serializer for the
    /// processed-content boundary. No markup is assembled by this module.
    serializer: HtmlSerializer<W>,
    /// Whether an unclosed dropped start tag still has to swallow its end tag.
    skip_closing_tag: bool,
    /// The dropped start tags whose end tags are swallowed.
    closing_tags_to_skip: SkipTags,
    /// The most recently started unsafe element class, used for the raw-text guard.
    recent_tag: RecentTag,
    /// Whether a dropped skip-content element is currently suppressing its content.
    skip_element_content: bool,
    /// How many dropped skip-content elements are currently open.
    skipping_elements_count: i64,
    selected: Option<SelectedLimits>,
    writer_failed: bool,
}

enum SkipTags {
    Ordinary(Vec<LocalName>),
    Prepared(SlotLease<'static, FixedVector<'static, LocalName>>),
}
impl SkipTags {
    fn push(&mut self, tag: LocalName) -> Result<(), MemoryError> {
        match self {
            Self::Ordinary(tags) => {
                tags.push(tag);
                Ok(())
            }
            Self::Prepared(tags) => tags.push(tag).map_err(|_| MemoryError::NoSlot),
        }
    }

    fn last(&self) -> Option<&LocalName> {
        match self {
            Self::Ordinary(tags) => tags.last(),
            Self::Prepared(tags) => tags.as_slice().last(),
        }
    }

    fn pop(&mut self) {
        match self {
            Self::Ordinary(tags) => {
                tags.pop();
            }
            Self::Prepared(tags) => {
                tags.pop();
            }
        }
    }
}
impl Drop for SkipTags {
    fn drop(&mut self) {
        if let Self::Prepared(tags) = self {
            tags.clear();
        }
    }
}

/// Limits for the native tokenizer boundary and filtered HTML publication.
#[derive(Clone, Copy)]
#[must_use]
pub struct HtmlSanitizeLimits {
    /// Input bytes accepted before constructing the tokenizer.
    pub input_bytes: NonZeroUsize,
    /// Maximum tag tokens, bounding the native serializer stack as well.
    pub tags: NonZeroUsize,
    /// Maximum tokenizer-provided attributes on one tag.
    pub attributes: NonZeroUsize,
    /// Maximum UTF-8 bytes retained in the sanitized HTML lease.
    pub output_bytes: NonZeroUsize,
}

struct SelectedLimits {
    limits: HtmlSanitizeLimits,
    tags: usize,
    failure: Option<MemoryError>,
}
impl SelectedLimits {
    fn check_tag(&mut self, attributes: usize) -> Result<(), MemoryError> {
        self.tags = self
            .tags
            .checked_add(1)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        if self.tags > self.limits.tags.get() || attributes > self.limits.attributes.get() {
            return Err(MemoryError::NoSlot);
        }
        Ok(())
    }
}

/// Startup-prepared output buffers and dropped-tag working tables.
pub struct PreparedHtmlSanitizer {
    output: SlotPool<'static, Buffer<'static>>,
    skipped: SlotPool<'static, FixedVector<'static, LocalName>>,
    limits: HtmlSanitizeLimits,
}
impl PreparedHtmlSanitizer {
    /// Compute exact fresh-partition byte budget, alignment, and allocation count
    /// (including `RegionAllocator` headers and rounding).
    ///
    /// # Errors
    /// Returns a memory error if sanitizer output or scratch layout demand overflows.
    pub fn partition_demand(
        calls: NonZeroUsize,
        limits: HtmlSanitizeLimits,
    ) -> Result<effect_server::PartitionDemand, MemoryError> {
        let output_pool = crate::memory::slot_pool_demand::<Buffer<'static>>(calls.get())?;
        let output_buffers = crate::memory::buffer_demand(Bytes::new(limits.output_bytes.get()))?
            .checked_mul(calls.get())?;
        let skipped_pool =
            crate::memory::slot_pool_demand::<FixedVector<'static, LocalName>>(calls.get())?;
        let skipped_vecs = crate::memory::fixed_vector_demand::<LocalName>(limits.tags.get())?
            .checked_mul(calls.get())?;
        output_pool
            .checked_add(output_buffers)?
            .checked_add(skipped_pool)?
            .checked_add(skipped_vecs)
    }

    /// Region payload sizing. Native tokenizer/tendril/serializer scratch is bounded
    /// by the selected input and tag limits and is supplied by html5ever.
    ///
    /// # Errors
    /// Returns a memory error if a sanitizer scratch layout or total storage demand overflows.
    pub fn storage_bytes(
        calls: NonZeroUsize,
        limits: HtmlSanitizeLimits,
    ) -> Result<Bytes, MemoryError> {
        let tags = std::alloc::Layout::array::<LocalName>(limits.tags.get())
            .map_err(|_| MemoryError::InvalidLayout)?;
        SlotPool::<Buffer<'static>>::storage_bytes(calls.get())?
            .checked_add(SlotPool::<FixedVector<'static, LocalName>>::storage_bytes(
                calls.get(),
            )?)?
            .checked_add(
                Bytes::new(tags.size())
                    .checked_add(Bytes::new(limits.output_bytes.get()))?
                    .checked_mul(calls.get())?,
            )
    }

    /// Prepare complete reusable workspaces before content parsing starts.
    ///
    /// # Errors
    /// Returns a memory error if the selected region cannot prepare sanitizer output and scratch storage.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        calls: NonZeroUsize,
        limits: HtmlSanitizeLimits,
    ) -> Result<Self, MemoryError> {
        Self::storage_bytes(calls, limits)?;
        Ok(Self {
            output: memory.buffers(region, calls.get(), Bytes::new(limits.output_bytes.get()))?,
            skipped: memory.slots(region, calls.get(), |_| {
                FixedVector::prepare(memory.allocator(region)?, limits.tags.get())
            })?,
            limits,
        })
    }

    /// Apply the same policy and return the complete regional UTF-8 owner.
    ///
    /// # Errors
    /// Returns an input/output limit or memory admission refusal while sanitizing with the fixed workspace.
    pub fn sanitize(&self, html: &str) -> Result<BufferView<'static>, MemoryError> {
        if html.len() > self.limits.input_bytes.get() {
            return Err(MemoryError::ValueTooLarge {
                requested: Bytes::new(html.len()),
                capacity: Bytes::new(self.limits.input_bytes.get()),
            });
        }
        let mut output = self.output.checkout()?;
        let skipped = SkipTags::Prepared(self.skipped.checkout()?);
        output.clear();
        if html.trim().is_empty() {
            output.extend_from_slice(html.as_bytes())?;
        } else {
            let mut state = SanitizeState::new(BufferWriter::new(&mut output), skipped);
            state.selected = Some(SelectedLimits {
                limits: self.limits,
                tags: 0,
                failure: None,
            });
            let state = tokenize(html, state);
            if let Some(error) = state
                .selected
                .as_ref()
                .and_then(|limits| limits.failure)
                .or_else(|| state.serializer.writer.memory_error())
            {
                return Err(error);
            }
        }
        Ok(BufferView::new(output.share()))
    }
}

impl<W: io::Write> SanitizeState<W> {
    /// A fresh state with no output.
    fn new(writer: W, skipped: SkipTags) -> Self {
        let options = SerializeOpts {
            // The filtered token stream is not a tree: a stray end tag must be
            // written, not panic, and it must not shift a real element's parent.
            create_missing_parent: true,
            traversal_scope: TraversalScope::ChildrenOnly(None),
            ..SerializeOpts::default()
        };
        Self {
            serializer: HtmlSerializer::new(writer, options),
            skip_closing_tag: false,
            closing_tags_to_skip: skipped,
            recent_tag: RecentTag::Other,
            skip_element_content: false,
            skipping_elements_count: 0,
            selected: None,
            writer_failed: false,
        }
    }

    /// Apply the policy to one token.
    fn process(&mut self, token: &Token) {
        if self.writer_failed
            || self
                .selected
                .as_ref()
                .is_some_and(|limits| limits.failure.is_some())
        {
            return;
        }
        match token {
            // Doctypes have no safe parsing mechanism and are dropped; comments are
            // dropped unless a policy allows them, and this policy does not.
            Token::DoctypeToken(_)
            | Token::CommentToken(_)
            | Token::EOFToken
            | Token::ParseError(_) => {}
            Token::TagToken(tag) => {
                if let Some(limits) = &mut self.selected
                    && let Err(error) = limits.check_tag(tag.attrs.len())
                {
                    limits.failure = Some(error);
                    return;
                }
                self.process_tag(tag);
            }
            Token::CharacterTokens(data) => self.write_text(data),
            Token::NullCharacterToken => self.write_text("\u{0}"),
        }
    }

    /// Write character data through the serializer unless raw or skipped content is
    /// suppressed.
    fn write_text(&mut self, data: &str) {
        if self.skip_element_content || self.recent_tag.is_unsafe() {
            return;
        }
        self.writer_failed = self.serializer.write_text(data).is_err();
    }

    /// Write one surviving start tag through the serializer.
    ///
    /// A void element is closed immediately: the serializer keeps an element stack
    /// for its child-suppression rule, and html5ever exposes no token-stream mode,
    /// so leaving a void element open would suppress the elements that follow it.
    /// A non-void self-closing token keeps its open element, because HTML parsing
    /// ignores the slash and the token is emitted unchanged.
    fn write_start_tag(&mut self, local: &LocalName, attributes: &CleanAttributes<'_>) {
        let name: &str = local.as_ref();
        let element = QualName::new(None, ns!(html), local.clone());
        let started = self.serializer.start_elem(
            element.clone(),
            attributes
                .entries
                .iter()
                .map(|(attr_name, value)| (attr_name, value.as_ref())),
        );
        self.writer_failed = started.is_err();
        if !self.writer_failed && is_void_element(name) {
            self.writer_failed = self.serializer.end_elem(element).is_err();
        }
    }

    /// Write one surviving end tag through the serializer.
    fn write_end_tag(&mut self, local: &LocalName) {
        self.writer_failed = self
            .serializer
            .end_elem(QualName::new(None, ns!(html), local.clone()))
            .is_err();
    }

    /// Apply the policy to one tag token.
    fn process_tag(&mut self, tag: &Tag) {
        let name: &str = tag.name.as_ref();
        if tag.kind == TagKind::EndTag {
            self.process_end_tag(&tag.name);
            return;
        }
        if tag.self_closing {
            self.process_self_closing_tag(name, tag);
            return;
        }

        self.recent_tag = RecentTag::classify(name);
        if self.recent_tag.is_unsafe() {
            return;
        }
        if !allows_element(name) {
            if skips_element_content(name) {
                self.skip_element_content = true;
                self.skipping_elements_count += 1;
            }
            return;
        }
        let attributes = sanitize_attributes(name, &tag.attrs);
        if attributes.is_empty() && !allows_element_without_attributes(name) {
            self.skip_closing_tag = true;
            if let Err(error) = self.closing_tags_to_skip.push(tag.name.clone())
                && let Some(limits) = &mut self.selected
            {
                limits.failure = Some(error);
            }
            return;
        }
        if self.skip_element_content {
            return;
        }
        self.write_start_tag(&tag.name, &attributes);
    }

    /// Apply the policy to a self-closing tag token.
    fn process_self_closing_tag(&mut self, name: &str, tag: &Tag) {
        if RecentTag::classify(name).is_unsafe() {
            return;
        }
        if !allows_element(name) {
            return;
        }
        let attributes = sanitize_attributes(name, &tag.attrs);
        if attributes.is_empty() && !allows_element_without_attributes(name) {
            return;
        }
        if self.skip_element_content {
            return;
        }
        self.write_start_tag(&tag.name, &attributes);
    }

    /// Apply the policy to an end tag token.
    fn process_end_tag(&mut self, local: &LocalName) {
        let name: &str = local.as_ref();
        let classified = RecentTag::classify(name);
        if self.recent_tag == classified {
            self.recent_tag = RecentTag::Other;
        }
        if classified.is_unsafe() {
            return;
        }
        if self.skip_closing_tag
            && self
                .closing_tags_to_skip
                .last()
                .is_some_and(|pending| pending == local)
        {
            self.closing_tags_to_skip.pop();
            if self.closing_tags_to_skip.last().is_none() {
                self.skip_closing_tag = false;
            }
            return;
        }
        if !allows_element(name) {
            // No element-name regex is declared by this policy, so a disallowed end
            // tag can never be an allowed element's closing tag.
            if skips_element_content(name) {
                self.skipping_elements_count -= 1;
                if self.skipping_elements_count == 0 {
                    self.skip_element_content = false;
                }
            }
            return;
        }
        if self.skip_element_content {
            return;
        }
        self.write_end_tag(local);
    }
}

/// The token sink that applies the sanitizer state to every token.
struct SanitizeSink<'state, W: io::Write> {
    /// The sanitizer state borrowed for this synchronous tokenizer run.
    state: &'state RefCell<SanitizeState<W>>,
}

impl<W: io::Write> TokenSink for SanitizeSink<'_, W> {
    type Handle = ();

    fn process_token(&self, token: Token, _line_number: u64) -> TokenSinkResult<()> {
        // The tokenizer switches itself into the raw-text state from a
        // fixed tag-name table; html5ever's tokenizer asks its sink to choose. The
        // sink therefore answers with the same transition, before the token is
        // processed, so the element's content is never tokenized as markup.
        let transition = match &token {
            Token::TagToken(tag) if tag.kind == TagKind::StartTag => {
                raw_text_transition(tag.name.as_ref())
            }
            Token::DoctypeToken(_)
            | Token::TagToken(_)
            | Token::CommentToken(_)
            | Token::CharacterTokens(_)
            | Token::NullCharacterToken
            | Token::EOFToken
            | Token::ParseError(_) => TokenSinkResult::Continue,
        };
        self.state.borrow_mut().process(&token);
        transition
    }
}

/// The tokenizer state a raw-text start tag selects.
///
/// The HTML tokenizer owns this table; the WHATWG tokenizer html5ever exposes
/// delegates the choice to the token sink. Matching the table is what keeps
/// `<script><img src="/leak"></script>` from emitting the inner image and its text.
fn raw_text_transition(name: &str) -> TokenSinkResult<()> {
    match name {
        "script" => TokenSinkResult::RawData(RawKind::ScriptData),
        "style" | "iframe" | "noembed" | "noframes" | "noscript" | "xmp" => {
            TokenSinkResult::RawData(RawKind::Rawtext)
        }
        "textarea" | "title" => TokenSinkResult::RawData(RawKind::Rcdata),
        "plaintext" => TokenSinkResult::Plaintext,
        _ => TokenSinkResult::Continue,
    }
}

/// Sanitize author-supplied HTML with the content policy.
///
/// Empty input and whitespace-only input both return unchanged, so blank input
/// short-circuits before tokenizing.
pub fn sanitize_html(html: &str) -> String {
    if html.is_empty() {
        return String::new();
    }
    if html.trim().is_empty() {
        return html.to_owned();
    }
    let state = SanitizeState::new(
        Vec::with_capacity(html.len()),
        SkipTags::Ordinary(Vec::new()),
    );
    let bytes = tokenize(html, state).serializer.writer;
    match String::from_utf8(bytes) {
        Ok(output) => output,
        Err(error) => String::from_utf8_lossy(error.as_bytes()).into_owned(),
    }
}

fn tokenize<W: io::Write>(html: &str, state: SanitizeState<W>) -> SanitizeState<W> {
    let state = RefCell::new(state);
    {
        let input = BufferQueue::default();
        input.push_back(StrTendril::from_slice(html));
        let tokenizer = Tokenizer::new(SanitizeSink { state: &state }, TokenizerOpts::default());
        let _ = tokenizer.feed(&input);
        tokenizer.end();
    }
    state.into_inner()
}

/// Whether the policy allows this element name.
fn allows_element(element: &str) -> bool {
    matches!(
        element,
        "a" | "abbr"
            | "acronym"
            | "area"
            | "article"
            | "aside"
            | "b"
            | "bdi"
            | "bdo"
            | "blockquote"
            | "br"
            | "caption"
            | "cite"
            | "code"
            | "col"
            | "colgroup"
            | "dd"
            | "del"
            | "details"
            | "dfn"
            | "div"
            | "dl"
            | "dt"
            | "em"
            | "figcaption"
            | "figure"
            | "h1"
            | "h2"
            | "h3"
            | "h4"
            | "h5"
            | "h6"
            | "hgroup"
            | "hr"
            | "i"
            | "img"
            | "ins"
            | "li"
            | "map"
            | "mark"
            | "meter"
            | "ol"
            | "p"
            | "pre"
            | "progress"
            | "q"
            | "rp"
            | "rt"
            | "ruby"
            | "s"
            | "samp"
            | "section"
            | "small"
            | "span"
            | "strike"
            | "strong"
            | "sub"
            | "summary"
            | "sup"
            | "table"
            | "tbody"
            | "td"
            | "tfoot"
            | "th"
            | "thead"
            | "time"
            | "tr"
            | "tt"
            | "u"
            | "ul"
            | "var"
            | "wbr"
    )
}

/// Whether the policy emits this element when no attribute survived.
fn allows_element_without_attributes(element: &str) -> bool {
    matches!(
        element,
        "abbr"
            | "acronym"
            | "address"
            | "article"
            | "aside"
            | "audio"
            | "b"
            | "bdi"
            | "blockquote"
            | "body"
            | "br"
            | "button"
            | "canvas"
            | "caption"
            | "center"
            | "cite"
            | "code"
            | "col"
            | "colgroup"
            | "datalist"
            | "dd"
            | "del"
            | "details"
            | "dfn"
            | "div"
            | "dl"
            | "dt"
            | "em"
            | "fieldset"
            | "figcaption"
            | "figure"
            | "footer"
            | "h1"
            | "h2"
            | "h3"
            | "h4"
            | "h5"
            | "h6"
            | "head"
            | "header"
            | "hgroup"
            | "hr"
            | "html"
            | "i"
            | "ins"
            | "kbd"
            | "li"
            | "mark"
            | "marquee"
            | "nav"
            | "ol"
            | "optgroup"
            | "option"
            | "p"
            | "picture"
            | "pre"
            | "q"
            | "rp"
            | "rt"
            | "ruby"
            | "s"
            | "samp"
            | "script"
            | "section"
            | "select"
            | "small"
            | "span"
            | "strike"
            | "strong"
            | "style"
            | "sub"
            | "summary"
            | "sup"
            | "svg"
            | "table"
            | "tbody"
            | "td"
            | "textarea"
            | "tfoot"
            | "th"
            | "thead"
            | "title"
            | "time"
            | "tr"
            | "tt"
            | "u"
            | "ul"
            | "var"
            | "video"
            | "wbr"
    )
}

/// Whether a disallowed element suppresses its character content until closed.
fn skips_element_content(element: &str) -> bool {
    matches!(
        element,
        "frame"
            | "frameset"
            | "iframe"
            | "noembed"
            | "noframes"
            | "noscript"
            | "nostyle"
            | "object"
            | "script"
            | "style"
            | "title"
    )
}

/// Whether an element-specific attribute rule allows `value`.
fn element_rule_matches(element: &str, attribute: &str, value: &str) -> bool {
    match (element, attribute) {
        ("blockquote" | "q", "cite")
        | ("a" | "area", "href")
        | ("img", "src")
        | ("td" | "th", "nowrap")
        | ("span" | "code" | "pre", "style") => true,
        ("details", "open") => is_details_open(value),
        ("map", "name") => is_map_name(value),
        ("area" | "img", "alt")
        | ("del" | "ins", "cite")
        | ("table", "summary")
        | ("td" | "th", "abbr") => is_paragraph(value),
        ("area", "coords") => is_area_coords(value),
        ("area", "rel") | ("td" | "th", "headers") => is_space_separated_tokens(value),
        ("area", "shape") => is_area_shape(value),
        ("img", "usemap") => is_usemap(value),
        ("img", "align") => is_image_align(value),
        ("img" | "table" | "col" | "colgroup" | "td" | "th", "height" | "width") => {
            is_number_or_percent(value)
        }
        ("time" | "del" | "ins", "datetime") => is_iso8601(value),
        ("bdi" | "bdo", "dir") => is_direction(value),
        ("ol" | "ul" | "li", "type") => is_list_type(value),
        ("li", "value") | ("col" | "colgroup", "span") | ("td" | "th", "colspan" | "rowspan") => {
            is_integer(value)
        }
        ("col" | "colgroup" | "thead" | "tr" | "td" | "th" | "tbody" | "tfoot", "align") => {
            is_cell_align(value)
        }
        ("col" | "colgroup" | "thead" | "tr" | "td" | "th" | "tbody" | "tfoot", "valign") => {
            is_cell_vertical_align(value)
        }
        ("td" | "th", "scope") => is_scope(value),
        ("meter", "value" | "min" | "max" | "low" | "high" | "optimum")
        | ("progress", "value" | "max") => is_number(value),
        ("h1" | "h2" | "h3" | "h4" | "h5" | "h6", "id") => is_html_id(value),
        _ => false,
    }
}

/// Whether a global attribute rule allows `value`.
fn global_rule_matches(attribute: &str, value: &str) -> bool {
    match attribute {
        "dir" => is_direction(value),
        "lang" => is_language(value),
        "id" => is_identifier(value),
        "title" | "class" => is_paragraph(value),
        _ => false,
    }
}

/// `(?i)^(rtl|ltr)$`
const fn is_direction(value: &str) -> bool {
    value.eq_ignore_ascii_case("rtl") || value.eq_ignore_ascii_case("ltr")
}

/// `[a-zA-Z]{2,20}` — unanchored.
fn is_language(value: &str) -> bool {
    let mut prev_alpha = false;
    for byte in value.bytes() {
        if byte.is_ascii_alphabetic() {
            if prev_alpha {
                return true;
            }
            prev_alpha = true;
        } else {
            prev_alpha = false;
        }
    }
    false
}

/// `[a-zA-Z0-9:._-]+` — unanchored.
fn is_identifier(value: &str) -> bool {
    value
        .bytes()
        .any(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b':' | b'.' | b'_' | b'-'))
}

/// `^[A-Za-z][A-Za-z0-9:._-]*$` — heading id rule.
fn is_html_id(value: &str) -> bool {
    let mut bytes = value.bytes();
    bytes
        .next()
        .is_some_and(|first| first.is_ascii_alphabetic())
        && bytes
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b':' | b'.' | b'_' | b'-'))
}

/// Paragraph-safe value using pure Rust `char` predicates.
fn is_paragraph(value: &str) -> bool {
    value.chars().all(|character| {
        character.is_alphanumeric()
            || matches!(
                character,
                '\t' | '\n'
                    | '\x0c'
                    | '\r'
                    | ' '
                    | '_'
                    | '\''
                    | ','
                    | '['
                    | ']'
                    | '!'
                    | '.'
                    | '/'
                    | '\\'
                    | '('
                    | ')'
                    | '-'
            )
    })
}

/// Space-separated tokens using pure Rust `char` predicates.
fn is_space_separated_tokens(value: &str) -> bool {
    !value.is_empty()
        && value.chars().all(|character| {
            character.is_alphanumeric()
                || matches!(character, '\t' | '\n' | '\x0c' | '\r' | ' ' | '_' | '-')
        })
}

/// `^[0-9]+$`
fn is_integer(value: &str) -> bool {
    !value.is_empty() && value.bytes().all(|byte| byte.is_ascii_digit())
}

/// `^[0-9]+[%]?$`
fn is_number_or_percent(value: &str) -> bool {
    is_integer(value) || value.strip_suffix('%').is_some_and(is_integer)
}

/// `^[-+]?[0-9]*\.?[0-9]+([eE][-+]?[0-9]+)?$`
fn is_number(value: &str) -> bool {
    let mut bytes = value.as_bytes();
    if let Some(rest) = bytes
        .strip_prefix(b"+")
        .or_else(|| bytes.strip_prefix(b"-"))
    {
        bytes = rest;
    }
    let before_dot = bytes.len();
    while let Some((&digit, rest)) = bytes.split_first() {
        if !digit.is_ascii_digit() {
            break;
        }
        bytes = rest;
    }
    let leading_digits = before_dot - bytes.len();
    let had_dot = bytes.strip_prefix(b".").is_some_and(|rest| {
        bytes = rest;
        true
    });
    let after_dot = bytes.len();
    while let Some((&digit, rest)) = bytes.split_first() {
        if !digit.is_ascii_digit() {
            break;
        }
        bytes = rest;
    }
    let trailing_digits = after_dot - bytes.len();
    if had_dot {
        if trailing_digits == 0 {
            return false;
        }
    } else if leading_digits == 0 {
        return false;
    }
    if let Some(mut exp) = bytes
        .strip_prefix(b"e")
        .or_else(|| bytes.strip_prefix(b"E"))
    {
        if let Some(rest) = exp.strip_prefix(b"+").or_else(|| exp.strip_prefix(b"-")) {
            exp = rest;
        }
        if exp.is_empty() || !exp.iter().all(u8::is_ascii_digit) {
            return false;
        }
        bytes = b"";
    }
    bytes.is_empty()
}

/// Take exactly `count` leading ASCII digits without panicking or splitting UTF-8.
fn take_ascii_digits(value: &str, count: usize) -> Option<(&str, &str)> {
    let (head, tail) = value.split_at_checked(count)?;
    head.bytes()
        .all(|byte| byte.is_ascii_digit())
        .then_some((head, tail))
}

/// Match `Z?([-+][0-9]{2}:[0-9]{2})?$` at the end of an ISO-8601 timestamp.
fn matches_iso8601_tz(mut tail: &str) -> bool {
    if let Some(rest) = tail.strip_prefix('Z') {
        tail = rest;
    }
    if tail.is_empty() {
        return true;
    }
    let Some(rest) = tail.strip_prefix('+').or_else(|| tail.strip_prefix('-')) else {
        return false;
    };
    let Some((_, rest)) = take_ascii_digits(rest, 2) else {
        return false;
    };
    let Some(rest) = rest.strip_prefix(':') else {
        return false;
    };
    let Some((_, rest)) = take_ascii_digits(rest, 2) else {
        return false;
    };
    rest.is_empty()
}

/// Match `(.[0-9]{1,6})?Z?([-+][0-9]{2}:[0-9]{2})?$` (preserving unescaped `.` matching any non-`\n` char).
fn matches_iso8601_fractional_and_tz(tail: &str) -> bool {
    if matches_iso8601_tz(tail) {
        return true;
    }
    let mut chars = tail.chars();
    let Some(separator) = chars.next() else {
        return false;
    };
    if separator == '\n' {
        return false;
    }
    let after_separator = chars.as_str();
    for width in 1..=6 {
        if let Some((_, rest)) = take_ascii_digits(after_separator, width)
            && matches_iso8601_tz(rest)
        {
            return true;
        }
    }
    false
}

/// `ISO8601` (`time`, `del` and `ins` `datetime`):
/// `^[0-9]{4}(-[0-9]{2}(-[0-9]{2}([ T][0-9]{2}(:[0-9]{2}){1,2}(.[0-9]{1,6})?Z?([-+][0-9]{2}:[0-9]{2})?)?)?)?$`
fn is_iso8601(value: &str) -> bool {
    let Some((_, rest)) = take_ascii_digits(value, 4) else {
        return false;
    };
    if rest.is_empty() {
        return true;
    }
    let Some(rest) = rest.strip_prefix('-') else {
        return false;
    };
    let Some((_, rest)) = take_ascii_digits(rest, 2) else {
        return false;
    };
    if rest.is_empty() {
        return true;
    }
    let Some(rest) = rest.strip_prefix('-') else {
        return false;
    };
    let Some((_, rest)) = take_ascii_digits(rest, 2) else {
        return false;
    };
    if rest.is_empty() {
        return true;
    }
    let Some(rest) = rest.strip_prefix(' ').or_else(|| rest.strip_prefix('T')) else {
        return false;
    };
    let Some((_, rest)) = take_ascii_digits(rest, 2) else {
        return false;
    };
    let Some(rest) = rest.strip_prefix(':') else {
        return false;
    };
    let Some((_, rest)) = take_ascii_digits(rest, 2) else {
        return false;
    };
    if matches_iso8601_fractional_and_tz(rest) {
        return true;
    }
    let Some(rest) = rest.strip_prefix(':') else {
        return false;
    };
    let Some((_, rest)) = take_ascii_digits(rest, 2) else {
        return false;
    };
    matches_iso8601_fractional_and_tz(rest)
}

/// `(?i)^(circle|disc|square|a|A|i|I|1)$`
fn is_list_type(value: &str) -> bool {
    value.eq_ignore_ascii_case("circle")
        || value.eq_ignore_ascii_case("disc")
        || value.eq_ignore_ascii_case("square")
        || value.eq_ignore_ascii_case("a")
        || value.eq_ignore_ascii_case("i")
        || value == "1"
}

/// `(?i)^(center|justify|left|right|char)$`
const fn is_cell_align(value: &str) -> bool {
    value.eq_ignore_ascii_case("center")
        || value.eq_ignore_ascii_case("justify")
        || value.eq_ignore_ascii_case("left")
        || value.eq_ignore_ascii_case("right")
        || value.eq_ignore_ascii_case("char")
}

/// `(?i)^(baseline|bottom|middle|top)$`
const fn is_cell_vertical_align(value: &str) -> bool {
    value.eq_ignore_ascii_case("baseline")
        || value.eq_ignore_ascii_case("bottom")
        || value.eq_ignore_ascii_case("middle")
        || value.eq_ignore_ascii_case("top")
}

/// `(?i)^(left|right|top|texttop|middle|absmiddle|baseline|bottom|absbottom)$`
const fn is_image_align(value: &str) -> bool {
    value.eq_ignore_ascii_case("left")
        || value.eq_ignore_ascii_case("right")
        || value.eq_ignore_ascii_case("top")
        || value.eq_ignore_ascii_case("texttop")
        || value.eq_ignore_ascii_case("middle")
        || value.eq_ignore_ascii_case("absmiddle")
        || value.eq_ignore_ascii_case("baseline")
        || value.eq_ignore_ascii_case("bottom")
        || value.eq_ignore_ascii_case("absbottom")
}

/// `^([\p{L}\p{N}_-]+)$` using pure Rust `char` predicates.
fn is_map_name(value: &str) -> bool {
    !value.is_empty()
        && value
            .chars()
            .all(|character| character.is_alphanumeric() || matches!(character, '_' | '-'))
}

/// `^([0-9]+,)+[0-9]+$`
fn is_area_coords(value: &str) -> bool {
    let mut count = 0usize;
    for part in value.split(',') {
        if part.is_empty() || !part.bytes().all(|byte| byte.is_ascii_digit()) {
            return false;
        }
        count += 1;
    }
    count >= 2
}

/// `(?i)^(default|circle|rect|poly)$`
const fn is_area_shape(value: &str) -> bool {
    value.eq_ignore_ascii_case("default")
        || value.eq_ignore_ascii_case("circle")
        || value.eq_ignore_ascii_case("rect")
        || value.eq_ignore_ascii_case("poly")
}

/// `(?i)^#[\p{L}\p{N}_-]+$`
fn is_usemap(value: &str) -> bool {
    value.strip_prefix('#').is_some_and(is_map_name)
}

/// `(?i)(?:row|col)(?:group)?` — unanchored.
fn is_scope(value: &str) -> bool {
    value
        .as_bytes()
        .windows(3)
        .any(|window| window.eq_ignore_ascii_case(b"row") || window.eq_ignore_ascii_case(b"col"))
}

/// `(?i)^(?:open)?$`
const fn is_details_open(value: &str) -> bool {
    value.is_empty() || value.eq_ignore_ascii_case("open")
}

/// Whether this element is a link element for the `rel="nofollow"` rule.
fn is_link_element(element: &str) -> bool {
    matches!(element, "a" | "area" | "base" | "link")
}

/// Whether this element/attribute pair carries a URL the policy validates.
fn is_url_attribute(element: &str, attribute: &str) -> bool {
    match element {
        "a" | "area" | "base" | "link" => attribute == "href",
        "blockquote" | "del" | "ins" | "q" => attribute == "cite",
        "audio" | "embed" | "iframe" | "img" | "script" | "source" | "track" | "video" => {
            attribute == "src"
        }
        _ => false,
    }
}

/// The attribute name the policy sees.
///
/// A single lowercased attribute name is kept, so a prefixed name is rendered as
/// `prefix:local` here.
fn attribute_key(attribute: &html5ever::Attribute) -> Cow<'_, str> {
    let local: &str = attribute.name.local.as_ref();
    attribute
        .name
        .prefix
        .as_ref()
        .map_or(Cow::Borrowed(local), |prefix| {
            let prefix: &str = prefix.as_ref();
            let mut key = String::with_capacity(prefix.len() + 1 + local.len());
            key.push_str(prefix);
            key.push(':');
            key.push_str(local);
            Cow::Owned(key)
        })
}

/// The data-attribute rule.
fn is_data_attribute(value: &str) -> bool {
    let Some(rest) = value.strip_prefix("data-") else {
        return false;
    };
    if rest.is_empty() {
        return false;
    }
    // `^xml.+` is rejected, so exactly `data-xml` is accepted and only a longer
    // `data-xml...` name is dropped.
    if rest.starts_with("xml") && rest.len() > 3 {
        return false;
    }
    !rest
        .bytes()
        .any(|byte| byte.is_ascii_uppercase() || byte == b';')
}

/// Whether the value contains a `%` that is not followed by two hex digits.
fn has_invalid_percent_escape(value: &str) -> bool {
    let bytes = value.as_bytes();
    let mut index = 0;
    while let Some(byte) = bytes.get(index) {
        if *byte == b'%' {
            let high = bytes.get(index + 1).copied();
            let low = bytes.get(index + 2).copied();
            if !high.is_some_and(|digit| digit.is_ascii_hexdigit())
                || !low.is_some_and(|digit| digit.is_ascii_hexdigit())
            {
                return true;
            }
            index += 3;
            continue;
        }
        index += 1;
    }
    false
}

/// The URL scheme classification, including a malformed absolute prefix.
enum ParsedScheme<'a> {
    Invalid,
    Relative,
    Absolute(Cow<'a, str>),
}

/// Classify a value's scheme, distinguishing an absolute location from a relative
/// one.
fn parse_scheme(value: &str) -> ParsedScheme<'_> {
    let Some(first_segment) = value.split(['/', '?', '#']).next() else {
        return ParsedScheme::Invalid;
    };
    match first_segment.split_once(':') {
        Some((prefix, _rest)) => {
            if is_valid_scheme(prefix) {
                if prefix.bytes().any(|byte| byte.is_ascii_uppercase()) {
                    ParsedScheme::Absolute(Cow::Owned(prefix.to_ascii_lowercase()))
                } else {
                    ParsedScheme::Absolute(Cow::Borrowed(prefix))
                }
            } else {
                ParsedScheme::Invalid
            }
        }
        None => ParsedScheme::Relative,
    }
}

/// Whether the prefix is a valid URL scheme: a letter followed by letters, digits,
/// `+`, `-` or `.`.
fn is_valid_scheme(prefix: &str) -> bool {
    let mut bytes = prefix.bytes();
    bytes
        .next()
        .is_some_and(|first| first.is_ascii_alphabetic())
        && bytes.all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'+' | b'-' | b'.'))
}

/// Serialize a syntactically admitted URL with its original escaped component hints.
pub fn encode_reference_url(raw: &str) -> Option<String> {
    match parse_scheme(raw) {
        ParsedScheme::Invalid => None,
        ParsedScheme::Relative => encode_content_url(raw, None).map(Cow::into_owned),
        ParsedScheme::Absolute(scheme) => {
            encode_content_url(raw, Some(scheme.as_ref())).map(Cow::into_owned)
        }
    }
}

/// Encode the URL components consumed by the sanitation policy. Raw query and
/// opaque data remain untouched; paths/fragments retain valid original escapes.
fn encode_content_url<'a>(raw: &'a str, scheme: Option<&str>) -> Option<Cow<'a, str>> {
    let (before_fragment, fragment) = raw
        .split_once('#')
        .map_or((raw, None), |(before, after)| (before, Some(after)));
    let (address, query) = before_fragment
        .split_once('?')
        .map_or((before_fragment, None), |(before, after)| {
            (before, Some(after))
        });
    let (scheme_unchanged, rest) = match scheme {
        Some(scheme) => (raw.starts_with(scheme), address.get(scheme.len() + 1..)?),
        None => (true, address),
    };
    let encoded_fragment = match fragment {
        Some(value) if !value.is_empty() => Some(encode_content_component(value, true)?),
        Some(_) | None => None,
    };
    let fragment_unchanged = match (fragment, &encoded_fragment) {
        (None, None) | (Some(_), Some(Cow::Borrowed(_))) => true,
        (None, Some(_)) | (Some(_), None | Some(Cow::Owned(_))) => false,
    };
    if scheme.is_some() && !rest.starts_with('/') {
        if scheme_unchanged && fragment_unchanged {
            return Some(Cow::Borrowed(raw));
        }
        let mut result = String::with_capacity(raw.len());
        if let Some(scheme) = scheme {
            result.push_str(scheme);
            result.push(':');
        }
        result.push_str(rest);
        if let Some(query) = query {
            result.push('?');
            result.push_str(query);
        }
        if let Some(fragment) = encoded_fragment {
            result.push('#');
            result.push_str(&fragment);
        }
        return Some(Cow::Owned(result));
    }
    let has_authority = rest.starts_with("//") && (scheme.is_some() || !rest.starts_with("///"));
    let (authority, path) = if has_authority {
        let tail = rest.strip_prefix("//")?;
        let (auth, path) = if let Some(end) = tail.find('/') {
            tail.split_at_checked(end)?
        } else {
            (tail, "")
        };
        (Some(auth), path)
    } else {
        (None, rest)
    };
    let encoded_authority = match authority {
        Some(authority) => Some(encode_content_authority(authority, scheme)?),
        None => None,
    };
    let emit_authority = encoded_authority
        .as_ref()
        .is_some_and(|auth| !auth.is_empty() || (scheme.is_some() && !path.is_empty()));
    let encoded_path = encode_content_component(path, false)?;
    let authority_unchanged = match &encoded_authority {
        None => true,
        Some(Cow::Borrowed(_)) => emit_authority,
        Some(Cow::Owned(_)) => false,
    };
    if scheme_unchanged
        && authority_unchanged
        && matches!(encoded_path, Cow::Borrowed(_))
        && fragment_unchanged
    {
        return Some(Cow::Borrowed(raw));
    }
    let mut result = String::with_capacity(raw.len());
    if let Some(scheme) = scheme {
        result.push_str(scheme);
        result.push(':');
    }
    if emit_authority && let Some(authority) = encoded_authority {
        result.push_str("//");
        result.push_str(&authority);
    }
    result.push_str(&encoded_path);
    if let Some(query) = query {
        result.push('?');
        result.push_str(query);
    }
    if let Some(fragment) = encoded_fragment {
        result.push('#');
        result.push_str(&fragment);
    }
    Some(Cow::Owned(result))
}

fn unescape_content_component(raw: &str) -> Option<Vec<u8>> {
    if has_invalid_percent_escape(raw) {
        return None;
    }
    Some(percent_encoding::percent_decode_str(raw).collect())
}
const fn content_path_safe(byte: u8, fragment: bool) -> bool {
    byte.is_ascii_alphanumeric()
        || matches!(
            byte,
            b'-' | b'_'
                | b'.'
                | b'~'
                | b'$'
                | b'&'
                | b'+'
                | b','
                | b'/'
                | b':'
                | b';'
                | b'='
                | b'@'
        )
        || (fragment && matches!(byte, b'?' | b'!' | b'(' | b')' | b'*'))
}
fn encode_content_component(raw: &str, fragment: bool) -> Option<Cow<'_, str>> {
    if has_invalid_percent_escape(raw) {
        return None;
    }
    if raw.bytes().all(|byte| {
        content_path_safe(byte, fragment)
            || matches!(byte, b'!' | b'\'' | b'(' | b')' | b'*' | b'[' | b']' | b'%')
    }) {
        return Some(Cow::Borrowed(raw));
    }
    let mut result = String::with_capacity(raw.len());
    for byte in percent_encoding::percent_decode_str(raw) {
        if content_path_safe(byte, fragment) {
            result.push(char::from(byte));
        } else {
            let _ = write!(result, "%{byte:02X}");
        }
    }
    Some(Cow::Owned(result))
}
const fn content_host_safe(byte: u8) -> bool {
    byte.is_ascii_alphanumeric()
        || matches!(
            byte,
            b'-' | b'_'
                | b'.'
                | b'~'
                | b'!'
                | b'$'
                | b'&'
                | b'\''
                | b'('
                | b')'
                | b'*'
                | b'+'
                | b','
                | b';'
                | b'='
                | b':'
                | b'['
                | b']'
                | b'<'
                | b'>'
                | b'"'
        )
}
/// Validate a host component and report whether it consists solely of safe ASCII bytes.
fn validate_content_host(host: &str, scheme: Option<&str>) -> Option<bool> {
    let port_valid = |port: &str| {
        port.is_empty()
            || port
                .strip_prefix(':')
                .is_some_and(|p| p.bytes().all(|b| b.is_ascii_digit()))
    };
    if host.rfind('[').is_some_and(|index| index != 0) {
        return None;
    }
    let bracketed = host.starts_with('[');
    if bracketed {
        let end = host.rfind(']')?;
        if !port_valid(host.get(end + 1..)?) {
            return None;
        }
        let decoded = unescape_content_component(host.get(1..end)?)?;
        let text = std::str::from_utf8(&decoded).ok()?;
        let address = match text.split_once('%') {
            Some((_, "")) => return None,
            Some((address, _)) => address,
            None => text,
        };
        address.parse::<std::net::Ipv6Addr>().ok()?;
    } else if let Some(colon) = host.find(':') {
        let index = if matches!(scheme, Some("http" | "https")) {
            colon
        } else {
            host.rfind(':')?
        };
        if !port_valid(host.get(index..)?) {
            return None;
        }
    }
    let bytes = host.as_bytes();
    let mut index = 0;
    let zone = if bracketed { host.find("%25") } else { None };
    let mut host_plain_ascii = true;
    while let Some(&byte) = bytes.get(index) {
        if byte == b'%' {
            host_plain_ascii = false;
            let end = index.checked_add(3)?;
            let escaped = host.get(index..end)?;
            let decoded = *unescape_content_component(escaped)?.first()?;
            if zone.is_some_and(|start| index >= start) {
                if decoded != b'%' && decoded != b' ' && !content_host_safe(decoded) {
                    return None;
                }
            } else if decoded < 128 && escaped != "%25" {
                return None;
            }
            index += 3;
        } else {
            if byte >= 128 {
                host_plain_ascii = false;
            } else if !content_host_safe(byte) {
                return None;
            }
            index += 1;
        }
    }
    Some(host_plain_ascii)
}

/// Validate and percent-encode an authority's userinfo prefix.
fn append_encoded_userinfo(user: &str, result: &mut String) -> Option<()> {
    if !crate::url_text::valid_raw_userinfo(user) {
        return None;
    }
    let (name, password) = user
        .split_once(':')
        .map_or((user, None), |(n, p)| (n, Some(p)));
    for (index, value) in std::iter::once(name).chain(password).enumerate() {
        if index != 0 {
            result.push(':');
        }
        for byte in unescape_content_component(value)? {
            if byte.is_ascii_alphanumeric()
                || matches!(
                    byte,
                    b'-' | b'_' | b'.' | b'~' | b'$' | b'&' | b'+' | b',' | b';' | b'='
                )
            {
                result.push(char::from(byte));
            } else {
                let _ = write!(result, "%{byte:02X}");
            }
        }
    }
    result.push('@');
    Some(())
}

fn encode_content_authority<'a>(authority: &'a str, scheme: Option<&str>) -> Option<Cow<'a, str>> {
    let (user, host) = authority
        .rsplit_once('@')
        .map_or((None, authority), |(u, h)| (Some(u), h));
    let host_plain_ascii = validate_content_host(host, scheme)?;
    if user.is_none() && host_plain_ascii {
        return Some(Cow::Borrowed(host));
    }
    let mut result = String::with_capacity(authority.len());
    if let Some(user) = user {
        append_encoded_userinfo(user, &mut result)?;
    }
    if host_plain_ascii {
        result.push_str(host);
    } else {
        for byte in unescape_content_component(host)? {
            if content_host_safe(byte) {
                result.push(char::from(byte));
            } else {
                let _ = write!(result, "%{byte:02X}");
            }
        }
    }
    Some(Cow::Owned(result))
}

/// Whether this element name is a void element for the serializer's element stack.
///
/// This is the serializer's own child-suppression set: it writes no end tag for
/// these names, so the sink must close the element it just opened to keep the stack
/// balanced.
fn is_void_element(name: &str) -> bool {
    matches!(
        name,
        "area"
            | "base"
            | "basefont"
            | "bgsound"
            | "br"
            | "col"
            | "embed"
            | "frame"
            | "hr"
            | "img"
            | "input"
            | "keygen"
            | "link"
            | "meta"
            | "param"
            | "source"
            | "track"
            | "wbr"
    )
}
