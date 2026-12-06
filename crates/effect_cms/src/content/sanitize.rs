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

use std::cell::RefCell;
use std::collections::{BTreeMap, BTreeSet};
use std::fmt::Write as _;
use std::io;
use std::num::NonZeroUsize;
use std::sync::LazyLock;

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
use regex::Regex;

/// The content policy value, built once.
///
/// An immutable, compiled allow list. It holds no service, provider or mutable state,
/// so it is a constant rather than a service locator.
static CONTENT_SANITIZE_POLICY: LazyLock<SanitizePolicy> =
    LazyLock::new(build_content_sanitize_policy);

/// One attribute value rule.
#[derive(Clone, Debug)]
enum AttributeValueRule {
    /// Any value is allowed.
    Any,
    /// The value must match the pattern with unanchored search.
    Pattern(Regex),
    /// No value is allowed; used only when a literal pattern cannot be compiled.
    Deny,
}

impl AttributeValueRule {
    /// Whether this rule allows `value`.
    fn matches(&self, value: &str) -> bool {
        match self {
            Self::Any => true,
            Self::Pattern(regex) => regex.is_match(value),
            Self::Deny => false,
        }
    }
}

/// The content sanitation policy.
#[derive(Debug)]
struct SanitizePolicy {
    /// Element-specific attribute rules.
    element_attributes: BTreeMap<&'static str, BTreeMap<&'static str, Vec<AttributeValueRule>>>,
    /// Elements the policy allows.
    allowed_elements: BTreeSet<&'static str>,
    /// Attribute rules that apply to every allowed element.
    global_attributes: BTreeMap<&'static str, Vec<AttributeValueRule>>,
    /// Whether `data-*` attributes are allowed.
    allow_data_attributes: bool,
    /// The URL parsing and scheme policy.
    urls: UrlPolicy,
    /// Whether link elements gain `rel="nofollow"`.
    require_nofollow_on_links: bool,
}

/// The URL-specific sanitation rules.
#[derive(Debug)]
struct UrlPolicy {
    /// Whether URLs must be parseable and allowed by this policy.
    require_parseable: bool,
    /// Whether relative URLs are allowed.
    allow_relative: bool,
    /// The allowed URL schemes.
    allowed_schemes: &'static [&'static str],
}

impl SanitizePolicy {
    /// An empty policy with the seeded element sets.
    const fn new() -> Self {
        Self {
            element_attributes: BTreeMap::new(),
            allowed_elements: BTreeSet::new(),
            global_attributes: BTreeMap::new(),
            allow_data_attributes: false,
            urls: UrlPolicy {
                require_parseable: false,
                allow_relative: false,
                allowed_schemes: &[],
            },
            require_nofollow_on_links: false,
        }
    }

    /// Allow these elements with no attributes of their own.
    fn allow_elements(&mut self, names: &[&'static str]) {
        for name in names {
            self.allowed_elements.insert(*name);
        }
    }

    /// Allow attributes on specific elements.
    fn allow_element_attributes(
        &mut self,
        elements: &[&'static str],
        attributes: &[&'static str],
        rule: &AttributeValueRule,
    ) {
        for element in elements {
            self.allowed_elements.insert(*element);
            let entry = self.element_attributes.entry(*element).or_default();
            for attribute in attributes {
                entry.entry(*attribute).or_default().push(rule.clone());
            }
        }
    }

    /// Allow attributes on every element.
    fn allow_global_attributes(&mut self, attributes: &[&'static str], rule: &AttributeValueRule) {
        for attribute in attributes {
            self.global_attributes
                .entry(*attribute)
                .or_default()
                .push(rule.clone());
        }
    }

    /// Whether the policy allows this element name.
    ///
    /// This policy declares no element-name regexes, so an element is allowed
    /// exactly when an element or attribute rule registered it.
    fn allows_element(&self, element: &str) -> bool {
        self.allowed_elements.contains(element)
    }

    /// Whether the policy emits this element when no attribute survived.
    ///
    /// The policy seeds [`ELEMENTS_WITHOUT_ATTRIBUTES`] with the elements
    /// it knows are valid without any attribute; an allowed element outside that set
    /// is dropped when its attributes are all filtered out.
    fn allows_element_without_attributes(element: &str) -> bool {
        ELEMENTS_WITHOUT_ATTRIBUTES.contains(&element)
    }

    /// Whether one element-specific attribute rule allows the value.
    fn element_rule_matches(&self, element: &str, attribute: &str, value: &str) -> bool {
        let Some(attributes) = self.element_attributes.get(element) else {
            return false;
        };
        let Some(rules) = attributes.get(attribute) else {
            return false;
        };
        rules.iter().any(|rule| rule.matches(value))
    }

    /// Whether one global attribute rule allows the value.
    fn global_rule_matches(&self, attribute: &str, value: &str) -> bool {
        let Some(rules) = self.global_attributes.get(attribute) else {
            return false;
        };
        rules.iter().any(|rule| rule.matches(value))
    }

    /// Filter one element's attributes.
    ///
    /// Order: data attributes, then element rules, then
    /// global rules; an empty result returns before the URL policy; otherwise URL
    /// attributes are validated and `rel="nofollow"` is applied to link elements.
    fn sanitize_attributes(
        &self,
        element: &str,
        attrs: &[html5ever::Attribute],
    ) -> CleanAttributes {
        let mut clean = CleanAttributes::default();
        for attribute in attrs {
            let key = attribute_key(attribute);
            let value: &str = &attribute.value;
            if self.allow_data_attributes && is_data_attribute(&key) {
                clean.push(&key, value);
                continue;
            }
            if self.element_rule_matches(element, &key, value) {
                clean.push(&key, value);
                continue;
            }
            if self.global_rule_matches(&key, value) {
                clean.push(&key, value);
            }
        }
        if !self.urls.require_parseable || clean.is_empty() {
            return clean;
        }
        clean.retain_valid_urls(self, element);
        if self.require_nofollow_on_links && is_link_element(element) {
            clean.add_nofollow();
        }
        clean
    }

    /// Validate one URL value against the policy.
    ///
    /// A value with a space, tab or newline is rejected: a `data:`
    /// rescue path exists only to make a data URI parseable, and this policy allows
    /// no `data` scheme, so it can never produce an accepted result here.
    fn sanitize_url(&self, raw: &str) -> Option<String> {
        let trimmed = raw.trim();
        if trimmed.contains(' ') || trimmed.contains('\t') || trimmed.contains('\n') {
            return None;
        }
        if has_control_characters(trimmed) {
            return None;
        }
        let parsed = parse_scheme(trimmed);
        let scheme = match &parsed {
            ParsedScheme::Invalid => return None,
            ParsedScheme::Relative => {
                if !self.urls.allow_relative {
                    return None;
                }
                None
            }
            ParsedScheme::Absolute(scheme) => {
                if !self
                    .urls
                    .allowed_schemes
                    .iter()
                    .any(|allowed| *allowed == scheme)
                {
                    return None;
                }
                Some(scheme.as_str())
            }
        };
        let encoded = encode_content_url(trimmed, scheme)?;
        (!encoded.is_empty()).then_some(encoded)
    }
}

/// The allowed attributes of one element, in their surviving source order.
#[derive(Debug, Default)]
struct CleanAttributes {
    /// The attribute name/value pairs.
    entries: Vec<(QualName, String)>,
}

impl CleanAttributes {
    /// Append one surviving attribute.
    fn push(&mut self, key: &str, value: &str) {
        self.entries.push((
            QualName::new(None, ns!(), LocalName::from(key)),
            value.to_owned(),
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
    fn retain_valid_urls(&mut self, policy: &SanitizePolicy, element: &str) {
        self.entries.retain_mut(|(key, value)| {
            if is_url_attribute(element, key.local.as_ref()) {
                let Some(url) = policy.sanitize_url(value) else {
                    return false;
                };
                *value = url;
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
                    value.push_str(" nofollow");
                }
                nofollow_found = true;
            }
        }
        if !nofollow_found {
            self.push("rel", "nofollow");
        }
    }
}

/// The sanitizer state for one document.
struct SanitizeState<'policy, W: io::Write> {
    /// The policy being applied.
    policy: &'policy SanitizePolicy,
    /// The serializer that writes the surviving tokens.
    ///
    /// The surviving tokens are written by the HTML serializer for the
    /// processed-content boundary. No markup is assembled by this module.
    serializer: HtmlSerializer<W>,
    /// Whether an unclosed dropped start tag still has to swallow its end tag.
    skip_closing_tag: bool,
    /// The dropped start tags whose end tags are swallowed.
    closing_tags_to_skip: SkipTags,
    /// The most recently started element name, used for the raw-text guard.
    most_recently_started_token: String,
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
        let mut output = self.output.try_checkout()?;
        let skipped = SkipTags::Prepared(self.skipped.try_checkout()?);
        output.clear();
        if html.trim().is_empty() {
            output.extend_from_slice(html.as_bytes())?;
        } else {
            let mut state = SanitizeState::new(
                &CONTENT_SANITIZE_POLICY,
                BufferWriter::new(&mut output),
                skipped,
            );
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

impl<'policy, W: io::Write> SanitizeState<'policy, W> {
    /// A fresh state with no output.
    fn new(policy: &'policy SanitizePolicy, writer: W, skipped: SkipTags) -> Self {
        let options = SerializeOpts {
            // The filtered token stream is not a tree: a stray end tag must be
            // written, not panic, and it must not shift a real element's parent.
            create_missing_parent: true,
            traversal_scope: TraversalScope::ChildrenOnly(None),
            ..SerializeOpts::default()
        };
        Self {
            policy,
            serializer: HtmlSerializer::new(writer, options),
            skip_closing_tag: false,
            closing_tags_to_skip: skipped,
            most_recently_started_token: String::new(),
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
        if self.skip_element_content || is_unsafe_element(&self.most_recently_started_token) {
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
    fn write_start_tag(&mut self, name: &str, attributes: &CleanAttributes) {
        let element = qualified_element_name(name);
        let started = self.serializer.start_elem(
            element.clone(),
            attributes
                .entries
                .iter()
                .map(|(name, value)| (name, value.as_str())),
        );
        self.writer_failed = started.is_err();
        if !self.writer_failed && is_void_element(name) {
            self.writer_failed = self.serializer.end_elem(element).is_err();
        }
    }

    /// Write one surviving end tag through the serializer.
    fn write_end_tag(&mut self, name: &str) {
        self.writer_failed = self
            .serializer
            .end_elem(qualified_element_name(name))
            .is_err();
    }

    /// Apply the policy to one tag token.
    fn process_tag(&mut self, tag: &Tag) {
        let name: &str = tag.name.as_ref();
        if tag.kind == TagKind::EndTag {
            self.process_end_tag(name);
            return;
        }
        if tag.self_closing {
            self.process_self_closing_tag(name, tag);
            return;
        }

        self.most_recently_started_token = normalise_element_name(name);
        if is_unsafe_element(&self.most_recently_started_token) {
            return;
        }
        if !self.policy.allows_element(name) {
            if ELEMENTS_SKIPPING_CONTENT.contains(&name) {
                self.skip_element_content = true;
                self.skipping_elements_count += 1;
            }
            return;
        }
        let attributes = self.policy.sanitize_attributes(name, &tag.attrs);
        if attributes.is_empty() && !SanitizePolicy::allows_element_without_attributes(name) {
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
        self.write_start_tag(name, &attributes);
    }

    /// Apply the policy to a self-closing tag token.
    fn process_self_closing_tag(&mut self, name: &str, tag: &Tag) {
        if is_unsafe_element(&normalise_element_name(name)) {
            return;
        }
        if !self.policy.allows_element(name) {
            return;
        }
        let attributes = self.policy.sanitize_attributes(name, &tag.attrs);
        if attributes.is_empty() && !SanitizePolicy::allows_element_without_attributes(name) {
            return;
        }
        if self.skip_element_content {
            return;
        }
        self.write_start_tag(name, &attributes);
    }

    /// Apply the policy to an end tag token.
    fn process_end_tag(&mut self, name: &str) {
        let normalised = normalise_element_name(name);
        if self.most_recently_started_token == normalised {
            self.most_recently_started_token.clear();
        }
        if is_unsafe_element(&normalised) {
            return;
        }
        if self.skip_closing_tag
            && self
                .closing_tags_to_skip
                .last()
                .is_some_and(|pending| &**pending == name)
        {
            self.closing_tags_to_skip.pop();
            if self.closing_tags_to_skip.last().is_none() {
                self.skip_closing_tag = false;
            }
            return;
        }
        if !self.policy.allows_element(name) {
            // No element-name regex is declared by this policy, so a disallowed end
            // tag can never be an allowed element's closing tag.
            if ELEMENTS_SKIPPING_CONTENT.contains(&name) {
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
        self.write_end_tag(name);
    }
}

/// The token sink that applies the sanitizer state to every token.
struct SanitizeSink<'state, 'policy, W: io::Write> {
    /// The sanitizer state borrowed for this synchronous tokenizer run.
    state: &'state RefCell<SanitizeState<'policy, W>>,
}

impl<W: io::Write> TokenSink for SanitizeSink<'_, '_, W> {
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
            | Token::ParseError(_) => None,
        };
        self.state.borrow_mut().process(&token);
        transition.unwrap_or(TokenSinkResult::Continue)
    }
}

/// The tokenizer state a raw-text start tag selects.
///
/// The HTML tokenizer owns this table; the WHATWG tokenizer html5ever exposes
/// delegates the choice to the token sink. Matching the table is what keeps
/// `<script><img src="/leak"></script>` from emitting the inner image and its text.
fn raw_text_transition(name: &str) -> Option<TokenSinkResult<()>> {
    match name {
        "script" => Some(TokenSinkResult::RawData(RawKind::ScriptData)),
        "style" | "iframe" | "noembed" | "noframes" | "noscript" | "xmp" => {
            Some(TokenSinkResult::RawData(RawKind::Rawtext))
        }
        "textarea" | "title" => Some(TokenSinkResult::RawData(RawKind::Rcdata)),
        "plaintext" => Some(TokenSinkResult::Plaintext),
        _ => None,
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
        &CONTENT_SANITIZE_POLICY,
        Vec::new(),
        SkipTags::Ordinary(Vec::new()),
    );
    let bytes = tokenize(html, state).serializer.writer;
    match String::from_utf8(bytes) {
        Ok(output) => output,
        Err(error) => String::from_utf8_lossy(error.as_bytes()).into_owned(),
    }
}

fn tokenize<'policy, W: io::Write>(
    html: &str,
    state: SanitizeState<'policy, W>,
) -> SanitizeState<'policy, W> {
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

fn allow_content_tables(policy: &mut SanitizePolicy) {
    // AllowTables.
    policy.allow_element_attributes(
        &["table"],
        &["height", "width"],
        &pattern(NUMBER_OR_PERCENT),
    );
    policy.allow_element_attributes(&["table"], &["summary"], &pattern(PARAGRAPH));
    policy.allow_elements(&["caption"]);
    policy.allow_element_attributes(&["col", "colgroup"], &["align"], &pattern(CELL_ALIGN));
    policy.allow_element_attributes(
        &["col", "colgroup"],
        &["height", "width"],
        &pattern(NUMBER_OR_PERCENT),
    );
    policy.allow_element_attributes(&["col", "colgroup"], &["span"], &pattern(INTEGER));
    policy.allow_element_attributes(
        &["col", "colgroup"],
        &["valign"],
        &pattern(CELL_VERTICAL_ALIGN),
    );
    policy.allow_element_attributes(&["thead", "tr"], &["align"], &pattern(CELL_ALIGN));
    policy.allow_element_attributes(&["thead", "tr"], &["valign"], &pattern(CELL_VERTICAL_ALIGN));
    policy.allow_element_attributes(&["td", "th"], &["abbr"], &pattern(PARAGRAPH));
    policy.allow_element_attributes(&["td", "th"], &["align"], &pattern(CELL_ALIGN));
    policy.allow_element_attributes(&["td", "th"], &["colspan", "rowspan"], &pattern(INTEGER));
    policy.allow_element_attributes(
        &["td", "th"],
        &["headers"],
        &pattern(SPACE_SEPARATED_TOKENS),
    );
    policy.allow_element_attributes(
        &["td", "th"],
        &["height", "width"],
        &pattern(NUMBER_OR_PERCENT),
    );
    policy.allow_element_attributes(&["td", "th"], &["scope"], &pattern(SCOPE));
    policy.allow_element_attributes(&["td", "th"], &["valign"], &pattern(CELL_VERTICAL_ALIGN));
    // The `(?i)|nowrap` rule has an empty alternative that matches every value; the
    // effective behavior is "any value", which is preserved.
    policy.allow_element_attributes(&["td", "th"], &["nowrap"], &AttributeValueRule::Any);
    policy.allow_element_attributes(&["tbody", "tfoot"], &["align"], &pattern(CELL_ALIGN));
    policy.allow_element_attributes(
        &["tbody", "tfoot"],
        &["valign"],
        &pattern(CELL_VERTICAL_ALIGN),
    );
}

/// Build the content policy plus its four additions.
fn build_content_sanitize_policy() -> SanitizePolicy {
    let mut policy = SanitizePolicy::new();

    // AllowStandardAttributes: language, direction, identity and title.
    policy.allow_global_attributes(&["dir"], &pattern(DIRECTION));
    policy.allow_global_attributes(&["lang"], &pattern(LANGUAGE));
    policy.allow_global_attributes(&["id"], &pattern(IDENTIFIER));
    policy.allow_global_attributes(&["title"], &pattern(PARAGRAPH));

    // AllowStandardURLs: parseable URLs that are relative or mailto/http/https,
    // with rel="nofollow" on link elements.
    policy.urls.require_parseable = true;
    policy.urls.allow_relative = true;
    policy.urls.allowed_schemes = &["mailto", "http", "https"];
    policy.require_nofollow_on_links = true;

    // Sectioning roots, headings and content grouping.
    policy.allow_elements(&["article", "aside", "figure", "section", "summary"]);
    policy.allow_elements(&["h1", "h2", "h3", "h4", "h5", "h6", "hgroup"]);
    policy.allow_elements(&["br", "div", "hr", "p", "span", "wbr"]);
    policy.allow_element_attributes(&["details"], &["open"], &pattern(DETAILS_OPEN));
    policy.allow_element_attributes(&["blockquote"], &["cite"], &AttributeValueRule::Any);

    // Links and image maps.
    policy.allow_element_attributes(&["a"], &["href"], &AttributeValueRule::Any);
    policy.allow_element_attributes(&["map"], &["name"], &pattern(MAP_NAME));
    policy.allow_element_attributes(&["area"], &["alt"], &pattern(PARAGRAPH));
    policy.allow_element_attributes(&["area"], &["coords"], &pattern(AREA_COORDS));
    policy.allow_element_attributes(&["area"], &["href"], &AttributeValueRule::Any);
    policy.allow_element_attributes(&["area"], &["rel"], &pattern(SPACE_SEPARATED_TOKENS));
    policy.allow_element_attributes(&["area"], &["shape"], &pattern(AREA_SHAPE));
    policy.allow_element_attributes(&["img"], &["usemap"], &pattern(USEMAP));

    // Phrase and style elements.
    policy.allow_elements(&[
        "abbr",
        "acronym",
        "cite",
        "code",
        "dfn",
        "em",
        "figcaption",
        "mark",
        "s",
        "samp",
        "strong",
        "sub",
        "sup",
        "var",
    ]);
    policy.allow_element_attributes(&["q"], &["cite"], &AttributeValueRule::Any);
    policy.allow_element_attributes(&["time"], &["datetime"], &pattern(ISO8601));
    policy.allow_elements(&["b", "i", "pre", "small", "strike", "tt", "u"]);

    // Bidirectional and ruby annotation elements.
    policy.allow_element_attributes(&["bdi", "bdo"], &["dir"], &pattern(DIRECTION));
    policy.allow_elements(&["rp", "rt", "ruby"]);

    // Change tracking.
    policy.allow_element_attributes(&["del", "ins"], &["cite"], &pattern(PARAGRAPH));
    policy.allow_element_attributes(&["del", "ins"], &["datetime"], &pattern(ISO8601));

    // AllowLists.
    policy.allow_element_attributes(&["ol", "ul"], &["type"], &pattern(LIST_TYPE));
    policy.allow_element_attributes(&["li"], &["type"], &pattern(LIST_TYPE));
    policy.allow_element_attributes(&["li"], &["value"], &pattern(INTEGER));
    policy.allow_elements(&["dl", "dt", "dd"]);

    allow_content_tables(&mut policy);

    // Presentation data: meter and progress values.
    policy.allow_element_attributes(
        &["meter"],
        &["value", "min", "max", "low", "high", "optimum"],
        &pattern(NUMBER),
    );
    policy.allow_element_attributes(&["progress"], &["value", "max"], &pattern(NUMBER));

    // AllowImages.
    policy.allow_element_attributes(&["img"], &["align"], &pattern(IMAGE_ALIGN));
    policy.allow_element_attributes(&["img"], &["alt"], &pattern(PARAGRAPH));
    policy.allow_element_attributes(&["img"], &["height", "width"], &pattern(NUMBER_OR_PERCENT));
    policy.allow_element_attributes(&["img"], &["src"], &AttributeValueRule::Any);

    // The content owner's own additions.
    policy.allow_global_attributes(&["class"], &pattern(PARAGRAPH));
    policy.allow_element_attributes(
        &["h1", "h2", "h3", "h4", "h5", "h6"],
        &["id"],
        &pattern(HTML_ID),
    );
    policy.allow_element_attributes(
        &["span", "code", "pre"],
        &["style"],
        &AttributeValueRule::Any,
    );
    policy.allow_data_attributes = true;

    policy
}

/// Compile one policy pattern, or deny the rule when the literal cannot compile.
///
/// Every pattern below is a literal policy pattern, so the denial branch is
/// unreachable in practice; it exists so a policy typo can never panic or admit a
/// value.
fn pattern(source: &str) -> AttributeValueRule {
    Regex::new(source).map_or_else(|_| AttributeValueRule::Deny, AttributeValueRule::Pattern)
}

// The policy's value patterns. `\s` is the ASCII set `[\t\n\f\r ]`, so it is
// spelled out instead of Rust's Unicode `\s`.

/// `(?i)^(rtl|ltr)$`
const DIRECTION: &str = r"(?i)^(rtl|ltr)$";
/// `[a-zA-Z]{2,20}` — unanchored.
const LANGUAGE: &str = r"[a-zA-Z]{2,20}";
/// `[a-zA-Z0-9\:\-_\.]+` — unanchored.
const IDENTIFIER: &str = r"[a-zA-Z0-9:._-]+";
/// `^[A-Za-z][A-Za-z0-9_\-:.]*$` — the content owner's heading id rule.
const HTML_ID: &str = r"^[A-Za-z][A-Za-z0-9:._-]*$";
/// Paragraph-safe value, with ASCII `\s`.
const PARAGRAPH: &str = r"^[\p{L}\p{N}\t\n\x0c\r _',\[\]!./\\()-]*$";
/// Space-separated tokens, with ASCII `\s`.
const SPACE_SEPARATED_TOKENS: &str = r"^([\t\n\x0c\r \p{L}\p{N}_-]+)$";
/// `Integer`
const INTEGER: &str = r"^[0-9]+$";
/// `Number`
const NUMBER: &str = r"^[-+]?[0-9]*\.?[0-9]+([eE][-+]?[0-9]+)?$";
/// `NumberOrPercent`
const NUMBER_OR_PERCENT: &str = r"^[0-9]+[%]?$";
/// `ISO8601` (`time`, `del` and `ins` `datetime`).
///
/// The `.` before the fractional digits is unescaped in the policy pattern, so it
/// matches any character: `1997-07-16T19:20:30x45` survives and is kept here rather
/// than silently narrowed.
const ISO8601: &str = r"^[0-9]{4}(-[0-9]{2}(-[0-9]{2}([ T][0-9]{2}(:[0-9]{2}){1,2}(.[0-9]{1,6})?Z?([-+][0-9]{2}:[0-9]{2})?)?)?)?$";
/// `ListType`
const LIST_TYPE: &str = r"(?i)^(circle|disc|square|a|A|i|I|1)$";
/// `CellAlign`
const CELL_ALIGN: &str = r"(?i)^(center|justify|left|right|char)$";
/// `CellVerticalAlign`
const CELL_VERTICAL_ALIGN: &str = r"(?i)^(baseline|bottom|middle|top)$";
/// `ImageAlign`
const IMAGE_ALIGN: &str =
    r"(?i)^(left|right|top|texttop|middle|absmiddle|baseline|bottom|absbottom)$";
/// The image-map `name` rule.
const MAP_NAME: &str = r"^([\p{L}\p{N}_-]+)$";
/// The image-map `coords` rule.
const AREA_COORDS: &str = r"^([0-9]+,)+[0-9]+$";
/// The image-map `shape` rule.
const AREA_SHAPE: &str = r"(?i)^(default|circle|rect|poly)$";
/// The image `usemap` rule.
const USEMAP: &str = r"(?i)^#[\p{L}\p{N}_-]+$";
/// The table-cell `scope` rule; unanchored.
const SCOPE: &str = r"(?i)(?:row|col)(?:group)?";
/// `(?i)^(|open)$` — the `details` `open` rule.
const DETAILS_OPEN: &str = r"(?i)^(?:open)?$";

/// Whether this normalized element name is one the policy refuses outright.
fn is_unsafe_element(normalised: &str) -> bool {
    normalised == "script" || normalised == "style"
}

/// The elements valid without any attribute.
///
/// It decides whether an allowed element survives after its attributes are filtered
/// out; it is not an allow list.
const ELEMENTS_WITHOUT_ATTRIBUTES: &[&str] = &[
    "abbr",
    "acronym",
    "address",
    "article",
    "aside",
    "audio",
    "b",
    "bdi",
    "blockquote",
    "body",
    "br",
    "button",
    "canvas",
    "caption",
    "center",
    "cite",
    "code",
    "col",
    "colgroup",
    "datalist",
    "dd",
    "del",
    "details",
    "dfn",
    "div",
    "dl",
    "dt",
    "em",
    "fieldset",
    "figcaption",
    "figure",
    "footer",
    "h1",
    "h2",
    "h3",
    "h4",
    "h5",
    "h6",
    "head",
    "header",
    "hgroup",
    "hr",
    "html",
    "i",
    "ins",
    "kbd",
    "li",
    "mark",
    "marquee",
    "nav",
    "ol",
    "optgroup",
    "option",
    "p",
    "picture",
    "pre",
    "q",
    "rp",
    "rt",
    "ruby",
    "s",
    "samp",
    "script",
    "section",
    "select",
    "small",
    "span",
    "strike",
    "strong",
    "style",
    "sub",
    "summary",
    "sup",
    "svg",
    "table",
    "tbody",
    "td",
    "textarea",
    "tfoot",
    "th",
    "thead",
    "title",
    "time",
    "tr",
    "tt",
    "u",
    "ul",
    "var",
    "video",
    "wbr",
];

/// The elements marked as skip-content.
///
/// When a disallowed element in this set is opened, its character content is not
/// emitted until its closing tag.
const ELEMENTS_SKIPPING_CONTENT: &[&str] = &[
    "frame", "frameset", "iframe", "noembed", "noframes", "noscript", "nostyle", "object",
    "script", "style", "title",
];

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

/// Normalize an element name: quote to ASCII and lowercase, escaping non-ASCII.
///
/// A lookalike such as a Cyrillic `і` in `scrіpt` becomes `scr\u0456pt` and can never
/// equal `script`.
fn normalise_element_name(value: &str) -> String {
    let mut normalised = String::with_capacity(value.len());
    for character in value.chars() {
        if character.is_ascii() {
            if character == '"' || character == '\\' {
                normalised.push('\\');
            }
            normalised.push(character.to_ascii_lowercase());
            continue;
        }
        let code = u32::from(character);
        if code <= 0xffff {
            let _ = write!(normalised, "\\u{code:04x}");
        } else {
            let _ = write!(normalised, "\\U{code:08x}");
        }
    }
    normalised
}

/// The attribute name the policy sees.
///
/// A single lowercased attribute name is kept, so a prefixed name is rendered as
/// `prefix:local` here.
fn attribute_key(attribute: &html5ever::Attribute) -> String {
    let local: &str = attribute.name.local.as_ref();
    attribute.name.prefix.as_ref().map_or_else(
        || local.to_owned(),
        |prefix| {
            let prefix: &str = prefix.as_ref();
            let mut key = String::with_capacity(prefix.len() + 1 + local.len());
            key.push_str(prefix);
            key.push(':');
            key.push_str(local);
            key
        },
    )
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
        .chars()
        .any(|character| character.is_ascii_uppercase() || character == ';')
}

/// Whether the value contains an ASCII control character.
fn has_control_characters(value: &str) -> bool {
    value.chars().any(|character| character.is_ascii_control())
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
enum ParsedScheme {
    Invalid,
    Relative,
    Absolute(String),
}

/// Classify a value's scheme, distinguishing an absolute location from a relative
/// one.
fn parse_scheme(value: &str) -> ParsedScheme {
    let first_segment_end = value
        .char_indices()
        .find_map(|(index, character)| {
            if character == '/' || character == '?' || character == '#' {
                Some(index)
            } else {
                None
            }
        })
        .unwrap_or(value.len());
    let Some(first_segment) = value.get(..first_segment_end) else {
        return ParsedScheme::Invalid;
    };
    match first_segment.split_once(':') {
        Some((prefix, _rest)) => {
            if is_valid_scheme(prefix) {
                ParsedScheme::Absolute(prefix.to_ascii_lowercase())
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
    let mut characters = prefix.chars();
    match characters.next() {
        Some(first) if first.is_ascii_alphabetic() => {}
        _ => return false,
    }
    characters
        .all(|character| character.is_ascii_alphanumeric() || matches!(character, '+' | '-' | '.'))
}

/// Serialize a syntactically admitted URL with its original escaped component hints.
pub fn encode_reference_url(raw: &str) -> Option<String> {
    match parse_scheme(raw) {
        ParsedScheme::Invalid => None,
        ParsedScheme::Relative => encode_content_url(raw, None),
        ParsedScheme::Absolute(scheme) => encode_content_url(raw, Some(&scheme)),
    }
}

/// Encode the URL components consumed by the sanitation policy. Raw query and
/// opaque data remain untouched; paths/fragments retain valid original escapes.
fn encode_content_url(raw: &str, scheme: Option<&str>) -> Option<String> {
    let (before_fragment, fragment) = raw
        .split_once('#')
        .map_or((raw, None), |(a, b)| (a, Some(b)));
    let (address, query) = before_fragment
        .split_once('?')
        .map_or((before_fragment, None), |(a, b)| (a, Some(b)));
    let mut result = String::new();
    let rest = if let Some(scheme) = scheme {
        result.push_str(scheme);
        result.push(':');
        address.get(scheme.len() + 1..)?
    } else {
        address
    };
    if scheme.is_some() && !rest.starts_with('/') {
        result.push_str(rest);
    } else {
        let has_authority =
            rest.starts_with("//") && (scheme.is_some() || !rest.starts_with("///"));
        let (authority, path) = if has_authority {
            let tail = &rest[2..];
            let end = tail.find('/').unwrap_or(tail.len());
            (Some(&tail[..end]), &tail[end..])
        } else {
            (None, rest)
        };
        if let Some(authority) = authority {
            let authority = encode_content_authority(authority, scheme)?;
            if !authority.is_empty() || (scheme.is_some() && !path.is_empty()) {
                result.push_str("//");
                result.push_str(&authority);
            }
        }
        result.push_str(&encode_content_component(path, false)?);
    }
    if let Some(query) = query {
        result.push('?');
        result.push_str(query);
    }
    if let Some(fragment) = fragment.filter(|v| !v.is_empty()) {
        result.push('#');
        result.push_str(&encode_content_component(fragment, true)?);
    }
    Some(result)
}

fn unescape_content_component(raw: &str) -> Option<Vec<u8>> {
    if has_invalid_percent_escape(raw) {
        return None;
    }
    Some(percent_encoding::percent_decode_str(raw).collect())
}
fn content_path_safe(byte: u8, fragment: bool) -> bool {
    byte.is_ascii_alphanumeric()
        || b"-_.~$&+,/:;=@".contains(&byte)
        || (fragment && b"?!()*".contains(&byte))
}
fn encode_content_component(raw: &str, fragment: bool) -> Option<String> {
    let decoded = unescape_content_component(raw)?;
    if raw
        .bytes()
        .all(|byte| content_path_safe(byte, fragment) || b"!'()*[]%".contains(&byte))
    {
        return Some(raw.to_owned());
    }
    let mut result = String::new();
    for byte in decoded {
        if content_path_safe(byte, fragment) {
            result.push(char::from(byte));
        } else {
            let _ = write!(result, "%{byte:02X}");
        }
    }
    Some(result)
}
fn content_host_safe(byte: u8) -> bool {
    byte.is_ascii_alphanumeric() || b"-_.~!$&'()*+,;=:[]<>\"".contains(&byte)
}
fn encode_content_authority(authority: &str, scheme: Option<&str>) -> Option<String> {
    let (user, host) = authority
        .rsplit_once('@')
        .map_or((None, authority), |(u, h)| (Some(u), h));
    let mut result = String::new();
    if let Some(user) = user {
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
                if byte.is_ascii_alphanumeric() || b"-_.~$&+,;=".contains(&byte) {
                    result.push(char::from(byte));
                } else {
                    let _ = write!(result, "%{byte:02X}");
                }
            }
        }
        result.push('@');
    }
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
        if !port_valid(&host[end + 1..]) {
            return None;
        }
        let decoded = unescape_content_component(&host[1..end])?;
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
        if !port_valid(&host[index..]) {
            return None;
        }
    }
    let bytes = host.as_bytes();
    let mut index = 0;
    let zone = if bracketed { host.find("%25") } else { None };
    while let Some(&byte) = bytes.get(index) {
        if byte == b'%' {
            let escaped = host.get(index..index + 3)?;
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
            if byte < 128 && !content_host_safe(byte) {
                return None;
            }
            index += 1;
        }
    }
    for byte in unescape_content_component(host)? {
        if content_host_safe(byte) {
            result.push(char::from(byte));
        } else {
            let _ = write!(result, "%{byte:02X}");
        }
    }
    Some(result)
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

/// One element name in the HTML namespace for the serializer.
fn qualified_element_name(name: &str) -> QualName {
    QualName::new(None, ns!(html), LocalName::from(name))
}
