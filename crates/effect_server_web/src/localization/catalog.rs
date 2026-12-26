//! Validated culture identities and bounded JSON catalogue resources.

use super::message::{
    PreparedPart, parse_prepared_template, template_from_prepared, write_prepared_parts,
};
use super::{ArgumentList, LocalizationError, MessageContract, Template};
use crate::{effect_future, effect_try_blocking};
use bytes::Bytes;
use effect::memory::{
    Buffer, BufferView, Bytes as MemoryBytes, FixedVector, FramePool, MemoryError, PreparedMemory,
    RegionId, SlotLease, SlotPool,
};
use effect::{
    Effect, EffectConstruction, Exit, ParseLimits, PreparedIssueMemory,
    PreparedIssueMemoryCapacity, PreparedJsonArrayCapacity, PreparedJsonKind,
    PreparedJsonParserCapacity, PreparedJsonParserPool, PreparedJsonReaderPool, PreparedJsonValue,
    SchemaIssue, SchemaIssueKind, SchemaResource,
};
use serde::de::{DeserializeSeed, MapAccess, SeqAccess, Visitor};
use std::collections::{BTreeMap, BTreeSet};
use std::fmt;
use std::marker::PhantomData;
use std::num::NonZeroUsize;
use std::ops::Range;
use std::sync::Arc;

/// Syntactically validated BCP 47 culture identity. Selection additionally checks
/// the application's supported culture set; no process-global locale is consulted.
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord)]
#[must_use]
pub struct CultureId(Arc<str>);
impl CultureId {
    /// Validate a language tag and normalize case for stable equality. Actual
    /// culture parents are declared explicitly by `CultureSet`, not guessed by truncation.
    ///
    /// # Errors
    /// Returns a definition error if the supplied culture does not have valid language-tag syntax.
    pub fn new(value: &str) -> Result<Self, LocalizationError> {
        let normalized = value.to_ascii_lowercase();
        if !valid_language_tag(&normalized) {
            return Err(LocalizationError::Definition("culture".into()));
        }
        Ok(Self(normalized.into()))
    }

    /// Validate a BCP 47 tag accepting either `-` or `_` subtag separators (trimming outer whitespace).
    ///
    /// # Errors
    /// Returns `LocalizationError::Definition` on empty or malformed tags.
    pub fn parse_flexible(value: &str) -> Result<Self, LocalizationError> {
        let trimmed = value.trim();
        if trimmed.is_empty() {
            return Err(LocalizationError::Definition("culture".into()));
        }
        let hyphenated = trimmed.replace('_', "-");
        Self::new(&hyphenated)
    }

    /// Borrow normalized lowercase culture metadata for native formatting/response headers.
    #[must_use]
    pub fn as_str(&self) -> &str {
        &self.0
    }

    /// Return the lowercase primary language subtag (e.g., `"fr"` for `"fr-CA"`, `"en"` for `"en-US"`).
    #[must_use]
    pub fn primary_subtag(&self) -> &str {
        self.0.split('-').next().unwrap_or(&self.0)
    }

    /// Format this culture tag with canonical RFC 5646 §2.1.1 subtag casing
    /// (e.g., `en-US`, `fr-CA`, `zh-Hant-TW`, `es-419`).
    #[must_use]
    pub fn canonical_bcp47(&self) -> String {
        let mut out = String::with_capacity(self.0.len());
        let mut in_extension = false;
        for (idx, subtag) in self.0.split('-').enumerate() {
            if idx > 0 {
                out.push('-');
            }
            if idx == 0 {
                out.push_str(subtag);
            } else if in_extension {
                out.push_str(subtag);
            } else if subtag.len() == 1 {
                in_extension = true;
                out.push_str(subtag);
            } else if subtag.len() == 4 && subtag.bytes().all(|b| b.is_ascii_alphabetic()) {
                let mut chars = subtag.chars();
                if let Some(first) = chars.next() {
                    out.push(first.to_ascii_uppercase());
                    for ch in chars {
                        out.push(ch.to_ascii_lowercase());
                    }
                }
            } else if subtag.len() == 2 && subtag.bytes().all(|b| b.is_ascii_alphabetic()) {
                out.push_str(&subtag.to_ascii_uppercase());
            } else {
                out.push_str(subtag);
            }
        }
        out
    }
}

/// Parse an RFC 9110 §12.4.2 quality value (`0..=1`, up to 3 fractional digits) into `0..=1000`.
fn parse_lang_qvalue(raw: &str) -> Option<u16> {
    let s = raw.trim().as_bytes();
    match *s {
        [b'1'] => Some(1_000),
        [b'1', b'.', ref rest @ ..] if !rest.is_empty() && rest.len() <= 3 => {
            rest.iter().all(|&b| b == b'0').then_some(1_000)
        }
        [b'0'] => Some(0),
        [b'0', b'.', ref rest @ ..] if !rest.is_empty() && rest.len() <= 3 => {
            let mut acc = 0_u16;
            let mut scale = 100_u16;
            for &b in rest {
                if !b.is_ascii_digit() {
                    return None;
                }
                acc += u16::from(b - b'0') * scale;
                scale /= 10;
            }
            Some(acc)
        }
        _ => None,
    }
}

/// Negotiate the winning canonical BCP 47 locale tag from an HTTP `Accept-Language` header
/// against `supported` (`(normalized_lower, canonical_display)` pairs) using RFC 9110 `q`-weights
/// and RFC 4647 Lookup fallback, returning `default_locale` when nothing matches.
#[must_use]
pub fn negotiate_accept_language(
    accept_header: &str,
    supported: &[(&str, &str)],
    default_locale: &str,
) -> String {
    if supported.is_empty() {
        return default_locale.to_owned();
    }
    let mut prefs: Vec<(String, u16, usize)> = Vec::new();
    for (idx, item) in accept_header.split(',').enumerate() {
        let mut parts = item.split(';');
        let Some(raw_tag) = parts.next().map(str::trim) else {
            continue;
        };
        if raw_tag.is_empty() {
            continue;
        }
        let mut q: u16 = 1_000;
        let mut valid_params = true;
        for param in parts {
            let p = param.trim();
            if p.is_empty() {
                continue;
            }
            if let Some((k, v)) = p.split_once('=')
                && k.trim().eq_ignore_ascii_case("q")
            {
                if let Some(parsed_q) = parse_lang_qvalue(v) {
                    q = parsed_q;
                } else {
                    valid_params = false;
                    break;
                }
            }
        }
        if !valid_params || q == 0 {
            continue;
        }
        if raw_tag == "*" {
            prefs.push(("*".to_owned(), q, idx));
        } else if let Ok(cid) = CultureId::parse_flexible(raw_tag) {
            prefs.push((cid.as_str().to_owned(), q, idx));
        }
    }
    // Sort by descending qvalue, preserving declaration order on ties.
    prefs.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.2.cmp(&b.2)));

    for (tag, _, _) in &prefs {
        if tag == "*" {
            return supported
                .first()
                .map_or_else(|| default_locale.to_owned(), |(_, disp)| (*disp).to_owned());
        }
        // 1. Exact case-insensitive match.
        if let Some((_, disp)) = supported
            .iter()
            .find(|(norm, _)| norm.eq_ignore_ascii_case(tag))
        {
            return (*disp).to_owned();
        }
        // 2. RFC 4647 progressive subtag truncation lookup (`fr-ca` -> `fr`).
        let mut prefix = tag.as_str();
        while let Some((head, _)) = prefix.rsplit_once('-') {
            if let Some((_, disp)) = supported
                .iter()
                .find(|(norm, _)| norm.eq_ignore_ascii_case(head))
            {
                return (*disp).to_owned();
            }
            prefix = head;
        }
        // 3. Primary language match (`fr` matching offered `fr-FR`).
        let primary = tag.split('-').next().unwrap_or(tag.as_str());
        if let Some((_, disp)) = supported.iter().find(|(norm, _)| {
            norm.split('-')
                .next()
                .is_some_and(|p| p.eq_ignore_ascii_case(primary))
        }) {
            return (*disp).to_owned();
        }
    }
    default_locale.to_owned()
}

/// Flatten a nested JSON locale resource object into dot-separated `(key, template_text)` entries
/// matching `CatalogDefinition`'s dot-key contract (rejecting empty keys and non-string leaves).
///
/// # Errors
/// Returns `LocalizationError::Resource` on invalid JSON structure or non-string leaf values.
pub fn flatten_json_catalog(
    value: &serde_json::Value,
    prefix: &str,
    out: &mut Vec<(String, String)>,
) -> Result<(), LocalizationError> {
    let Some(obj) = value.as_object() else {
        return Err(LocalizationError::Resource("expected JSON object".into()));
    };
    for (k, v) in obj {
        let key = if prefix.is_empty() {
            k.clone()
        } else {
            format!("{prefix}.{k}")
        };
        match v {
            serde_json::Value::String(text) => {
                if key.trim().is_empty() {
                    return Err(LocalizationError::Key("empty key".into()));
                }
                out.push((key, text.clone()));
            }
            serde_json::Value::Object(_) => {
                flatten_json_catalog(v, &key, out)?;
            }
            serde_json::Value::Null
            | serde_json::Value::Bool(_)
            | serde_json::Value::Number(_)
            | serde_json::Value::Array(_) => {
                return Err(LocalizationError::Resource(
                    "translation leaf must be a JSON string".into(),
                ));
            }
        }
    }
    Ok(())
}
/// Registered grandfathered tags use their complete identity rather than ordinary subtags.
fn grandfathered_language_tag(value: &str) -> bool {
    matches!(
        value,
        "art-lojban"
            | "cel-gaulish"
            | "en-gb-oed"
            | "i-ami"
            | "i-bnn"
            | "i-default"
            | "i-enochian"
            | "i-hak"
            | "i-klingon"
            | "i-lux"
            | "i-mingo"
            | "i-navajo"
            | "i-pwn"
            | "i-tao"
            | "i-tay"
            | "i-tsu"
            | "no-bok"
            | "no-nyn"
            | "sgn-be-fr"
            | "sgn-be-nl"
            | "sgn-ch-de"
            | "zh-guoyu"
            | "zh-hakka"
            | "zh-min"
            | "zh-min-nan"
            | "zh-xiang"
    )
}

/// Validate RFC 5646 subtag structure without claiming registry membership or
/// guessing a culture's parent. Applications explicitly select supported tags.
fn valid_language_tag(value: &str) -> bool {
    // Grandfathered registered syntax has no ordinary language-tag decomposition.
    if grandfathered_language_tag(value) {
        return true;
    }
    let mut parts = value.split('-').peekable();
    let Some(language) = parts.next() else {
        return false;
    };
    if language == "x" {
        let mut count = 0usize;
        for part in parts {
            if !(1..=8).contains(&part.len())
                || !part.bytes().all(|byte| byte.is_ascii_alphanumeric())
            {
                return false;
            }
            count += 1;
        }
        return count != 0;
    }
    if !(2..=8).contains(&language.len())
        || !language.bytes().all(|byte| byte.is_ascii_alphabetic())
    {
        return false;
    }
    if language.len() <= 3 {
        for _ in 0..3 {
            if parts.peek().is_some_and(|part| {
                part.len() == 3 && part.bytes().all(|byte| byte.is_ascii_alphabetic())
            }) {
                parts.next();
            } else {
                break;
            }
        }
    }
    if parts
        .peek()
        .is_some_and(|part| part.len() == 4 && part.bytes().all(|byte| byte.is_ascii_alphabetic()))
    {
        parts.next();
    }
    if parts.peek().is_some_and(|part| {
        (part.len() == 2 && part.bytes().all(|byte| byte.is_ascii_alphabetic()))
            || (part.len() == 3 && part.bytes().all(|byte| byte.is_ascii_digit()))
    }) {
        parts.next();
    }
    let mut variants = BTreeSet::new();
    while let Some(part) = parts.peek().copied() {
        if ((5..=8).contains(&part.len())
            || (part.len() == 4 && part.as_bytes().first().is_some_and(u8::is_ascii_digit)))
            && part.bytes().all(|byte| byte.is_ascii_alphanumeric())
        {
            if !variants.insert(part) {
                return false;
            }
            parts.next();
        } else {
            break;
        }
    }
    let mut extensions = BTreeSet::new();
    while let Some(part) = parts.next() {
        if part == "x" {
            let mut count = 0usize;
            for part in parts {
                if !(1..=8).contains(&part.len())
                    || !part.bytes().all(|byte| byte.is_ascii_alphanumeric())
                {
                    return false;
                }
                count += 1;
            }
            return count != 0;
        }
        if part.len() != 1
            || !part.bytes().all(|byte| byte.is_ascii_alphanumeric())
            || !extensions.insert(part)
        {
            return false;
        }
        let mut count = 0usize;
        while let Some(part) = parts.peek() {
            if !(2..=8).contains(&part.len())
                || !part.bytes().all(|byte| byte.is_ascii_alphanumeric())
            {
                break;
            }
            parts.next();
            count += 1;
        }
        if count == 0 {
            return false;
        }
    }
    true
}
/// Explicit supported cultures, their actual declared parents and default fallback.
#[derive(Clone)]
#[must_use]
pub struct CultureSet {
    /// Exact declared parent relation and allowlist; cycles/missing parents are rejected.
    metadata: Arc<BTreeMap<CultureId, CultureMetadata>>,
    /// Last lookup fallback selected by the application.
    fallback: CultureId,
}

#[derive(Clone)]
/// Prevalidated lookup precedence and native language header for one supported culture.
pub(super) struct CultureMetadata {
    /// Prevalidated ordered culture and parent fallback chain.
    pub(super) precedence: Arc<[CultureId]>,
    /// Validated native Content-Language value for the selected culture.
    pub(super) content_language: http::HeaderValue,
}

impl CultureSet {
    /// Prepare a nonempty culture set. The parent relation is explicit because
    /// locale inheritance can differ from blindly removing a hyphen segment.
    ///
    /// # Errors
    /// Returns a definition error for empty or duplicate supported cultures, an unsupported fallback or parent, duplicate parents, parent cycles, or invalid language header metadata.
    pub fn new(
        supported: Vec<CultureId>,
        parents: Vec<(CultureId, CultureId)>,
        fallback: CultureId,
    ) -> Result<Self, LocalizationError> {
        if supported.is_empty() {
            return Err(LocalizationError::Definition(
                "supported cultures/default".into(),
            ));
        }
        let mut supported_set = BTreeSet::new();
        for culture in supported {
            if !supported_set.insert(culture) {
                return Err(LocalizationError::Definition(
                    "supported cultures/default".into(),
                ));
            }
        }
        if !supported_set.contains(&fallback) {
            return Err(LocalizationError::Definition(
                "supported cultures/default".into(),
            ));
        }
        let mut relation = BTreeMap::new();
        for (child, parent) in parents {
            if !supported_set.contains(&child)
                || !supported_set.contains(&parent)
                || relation.insert(child, parent).is_some()
            {
                return Err(LocalizationError::Definition("culture parents".into()));
            }
        }
        let mut metadata = BTreeMap::new();
        for culture in supported_set {
            let mut seen = BTreeSet::new();
            let mut current = &culture;
            let mut chain = vec![culture.clone()];
            while let Some(parent) = relation.get(current) {
                if !seen.insert(current) {
                    return Err(LocalizationError::Definition("culture parent cycle".into()));
                }
                chain.push(parent.clone());
                current = parent;
            }
            if !chain.contains(&fallback) {
                chain.push(fallback.clone());
            }
            let content_language = http::HeaderValue::from_str(culture.as_str())
                .map_err(|_| LocalizationError::Definition("content language".into()))?;
            metadata.insert(
                culture,
                CultureMetadata {
                    precedence: chain.into(),
                    content_language,
                },
            );
        }
        Ok(Self {
            metadata: Arc::new(metadata),
            fallback,
        })
    }
    /// Whether this UI/formatting culture is explicitly selectable.
    #[must_use]
    pub fn contains(&self, culture: &CultureId) -> bool {
        self.metadata.contains_key(culture)
    }
    /// Borrow the application's default culture.
    #[must_use]
    pub const fn fallback(&self) -> &CultureId {
        &self.fallback
    }
    /// Return exact/actual-parent/default precedence without duplicate fallback entries.
    ///
    /// # Errors
    /// Returns a definition error if the requested culture is not supported.
    pub fn precedence(&self, culture: &CultureId) -> Result<Vec<CultureId>, LocalizationError> {
        Ok(self.metadata(culture)?.precedence.to_vec())
    }

    /// Retain the prevalidated precedence and language metadata for a supported culture; reject unknown cultures.
    pub(super) fn metadata(
        &self,
        culture: &CultureId,
    ) -> Result<CultureMetadata, LocalizationError> {
        self.metadata
            .get(culture)
            .cloned()
            .ok_or_else(|| LocalizationError::Definition("unsupported culture".into()))
    }
}
/// Explicit resource and formatted-output limits, with no hidden catalogue defaults.
#[derive(Clone, Copy)]
#[must_use]
pub struct CatalogLimits {
    /// Maximum complete encoded resource bytes before parsing.
    pub bytes: NonZeroUsize,
    /// Maximum nested object/array depth, checked by the seed before descent.
    pub depth: NonZeroUsize,
    /// Maximum object keys and array positions examined per resource.
    pub keys: NonZeroUsize,
    /// Maximum encoded bytes in one flattened key.
    pub key_bytes: NonZeroUsize,
    /// Maximum encoded bytes in one string template.
    pub value_bytes: NonZeroUsize,
    /// Maximum encoded bytes in one formatted message result.
    pub message_bytes: NonZeroUsize,
}
/// Missing-message behavior is explicit; Key returns the typed contract identity,
/// never an unvalidated raw template or substitute English text.
#[derive(Clone, Copy)]
#[must_use]
pub enum MissingMessage {
    /// Missing lookup is a typed failure.
    Fail,
    /// Return the known message key for intentionally selected diagnostic UI.
    Key,
}
/// Catalogue resource loader. The Effect acquires/reads its real owner when run;
/// no filesystem/network source is queried by definition construction.
#[must_use]
pub struct CatalogResource<R: Send + Sync + 'static> {
    /// Safe resource identity used by protected status.
    pub identity: Arc<str>,
    /// Culture whose entries this resource supplies.
    pub culture: CultureId,
    /// Owned finite source callback, retaining typed loader failures.
    pub load: Arc<dyn Fn() -> Effect<Bytes, LocalizationError, R> + Send + Sync>,
}
impl<R: effect::HasBlockingExecutor + Send + Sync + 'static> CatalogResource<R> {
    /// Select a real file whose native owner closes on the blocking provider before
    /// publication. Read at most maximum + one sentinel byte; reload never first
    /// allocates an unbounded complete file and then discovers the selected limit.
    pub fn file(
        identity: impl Into<Arc<str>>,
        culture: CultureId,
        path: std::path::PathBuf,
        maximum: NonZeroUsize,
    ) -> Self {
        let identity = identity.into();
        let source_identity = identity.clone();
        Self {
            identity,
            culture,
            load: Arc::new(move || {
                let path = path.clone();
                let identity = source_identity.clone();
                effect_try_blocking! {
                body: move |_| {
                    use std::io::Read;
                    let length = maximum
                        .get()
                        .checked_add(1)
                        .and_then(|length| u64::try_from(length).ok())
                        .ok_or_else(|| LocalizationError::Limit("file read bytes".into()))?;
                    let file = std::fs::File::open(&path)
                        .map_err(|_| LocalizationError::Load(identity.to_string()))?;
                    let mut bytes = Vec::new();
                    file.take(length)
                        .read_to_end(&mut bytes)
                        .map_err(|_| LocalizationError::Load(identity.to_string()))?;
                    if bytes.len() > maximum.get() {
                        return Err(LocalizationError::Limit("resource bytes".into()));
                    }
                    Ok(Bytes::from(bytes))
                }, on_error: |error| error, }
            }),
        }
    }

    /// Describe a deferred bounded file read using the selected prepared scratch pool.
    pub(super) fn prepared_file(
        identity: impl Into<Arc<str>>,
        culture: CultureId,
        path: std::path::PathBuf,
        maximum: NonZeroUsize,
        buffers: SlotPool<'static, Buffer<'static>>,
    ) -> Self {
        let identity = identity.into();
        let source_identity = identity.clone();
        let path = Arc::new(path);
        Self {
            identity,
            culture,
            load: Arc::new(move || {
                let path = path.clone();
                let identity = source_identity.clone();
                let buffers = buffers.try_clone();
                effect_try_blocking! {
                    body: move |_| {
                        let buffers = buffers.as_ref().map_err(|error| LocalizationError::Memory(*error))?;
                        read_prepared_file(&path, &identity, maximum, buffers)
                    },
                    on_error: |error| error,
                }
            }),
        }
    }
}

/// Read at most the selected byte ceiling directly into admitted buffer backing,
/// then verify EOF with a single sentinel byte so oversize files fail without
/// any hardcoded intermediate stack buffer.
fn read_prepared_file(
    path: &std::path::Path,
    identity: &str,
    maximum: NonZeroUsize,
    buffers: &SlotPool<'static, Buffer<'static>>,
) -> Result<Bytes, LocalizationError> {
    use std::io::Read;
    let mut output = buffers.checkout().map_err(LocalizationError::Memory)?;
    let maximum = maximum.get();
    let capacity = output.capacity();
    if maximum > capacity.get() {
        return Err(LocalizationError::Memory(MemoryError::ValueTooLarge {
            requested: MemoryBytes::new(maximum),
            capacity,
        }));
    }
    let mut file =
        std::fs::File::open(path).map_err(|_| LocalizationError::Load(identity.into()))?;
    output.clear();
    while output.len() < maximum {
        let remaining = maximum - output.len();
        match output.read_append(&mut file, remaining) {
            Ok(0) => return Ok(Bytes::from_owner(BufferView::new(output.share()))),
            Ok(_) => {}
            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => {}
            Err(_) => return Err(LocalizationError::Load(identity.into())),
        }
    }
    let mut sentinel = [0u8; 1];
    loop {
        match file.read(&mut sentinel) {
            Ok(0) => return Ok(Bytes::from_owner(BufferView::new(output.share()))),
            Ok(_) => return Err(LocalizationError::Limit("resource bytes".into())),
            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => {}
            Err(_) => return Err(LocalizationError::Load(identity.into())),
        }
    }
}
/// Static message metadata registered for resource validation.
#[derive(Clone)]
#[must_use]
pub struct Contract {
    /// Catalogue family identity supplied by `MessageContract`.
    pub catalogue: &'static str,
    /// Flattened message key.
    pub key: &'static str,
    /// Exact named field contract.
    pub fields: &'static [&'static str],
}
impl Contract {
    /// Extract compile-time catalogue/key/argument names without constructing payloads.
    pub const fn of<M: MessageContract>() -> Self {
        Self {
            catalogue: M::CATALOGUE,
            key: M::KEY,
            fields: M::FIELDS,
        }
    }
}
/// Typed reusable resource description and complete message contracts.
#[must_use]
pub struct CatalogDefinition<C: Send + Sync + 'static, R: Send + Sync + 'static> {
    /// Safe identity checked against each `MessageContract` family.
    pub(crate) identity: Arc<str>,
    /// Explicit parser/output resource limits.
    pub(crate) limits: CatalogLimits,
    /// Shared immutable source callbacks.
    resources: Arc<[CatalogResource<R>]>,
    /// Complete key-to-field contract map.
    contracts: Arc<BTreeMap<&'static str, &'static [&'static str]>>,
    /// Catalogue family relationship, without an instance/global lookup.
    marker: PhantomData<fn() -> C>,
}
impl<C: Send + Sync + 'static, R: Send + Sync + 'static> Clone for CatalogDefinition<C, R> {
    /// Share resource/contract metadata only, never loaded bytes or request state.
    fn clone(&self) -> Self {
        Self {
            identity: self.identity.clone(),
            limits: self.limits,
            resources: self.resources.clone(),
            contracts: self.contracts.clone(),
            marker: PhantomData,
        }
    }
}
impl<C: Send + Sync + 'static, R: Send + Sync + 'static> CatalogDefinition<C, R> {
    /// Validate static identities and contracts before acquiring any source. Empty
    /// resources deliberately represent a valid empty replacement catalogue.
    ///
    /// # Errors
    /// Returns a definition or limit error for invalid catalogue, message-contract, resource identities, or contract key lengths.
    pub fn new(
        identity: impl Into<Arc<str>>,
        limits: CatalogLimits,
        resources: Vec<CatalogResource<R>>,
        contracts: Vec<Contract>,
    ) -> Result<Self, LocalizationError> {
        let identity = identity.into();
        if identity.is_empty() {
            return Err(LocalizationError::Definition("catalogue identity".into()));
        }
        let mut entries = BTreeMap::new();
        for contract in contracts {
            if contract.key.len() > limits.key_bytes.get() {
                return Err(LocalizationError::Limit(
                    "catalogue contract key bytes".into(),
                ));
            }
            if contract.catalogue != identity.as_ref()
                || contract.key.is_empty()
                || contract.fields.iter().collect::<BTreeSet<_>>().len() != contract.fields.len()
                || entries.insert(contract.key, contract.fields).is_some()
            {
                return Err(LocalizationError::Definition("message contracts".into()));
            }
        }
        let mut sources = BTreeSet::new();
        for resource in &resources {
            if resource.identity.is_empty() || !sources.insert(resource.identity.clone()) {
                return Err(LocalizationError::Definition("resource identities".into()));
            }
        }
        Ok(Self {
            identity,
            limits,
            resources: resources.into(),
            contracts: Arc::new(entries),
            marker: PhantomData,
        })
    }
    /// Validate every source's UI language against the actual supported set before
    /// any loader runs. Unsupported resource languages cannot silently become dead entries.
    pub(crate) fn validate_cultures(&self, cultures: &CultureSet) -> Result<(), LocalizationError> {
        if self
            .resources
            .iter()
            .any(|resource| !cultures.contains(&resource.culture))
        {
            return Err(LocalizationError::Definition("resource culture".into()));
        }
        Ok(())
    }

    /// Return the number of configured resources without invoking their loaders.
    pub(super) fn resource_count(&self) -> usize {
        self.resources.len()
    }
    /// Read and validate every source before returning one replacement. No partial
    /// catalogue is published; ownership/cleanup failures remain Effect outcomes.
    pub fn load(&self) -> Effect<Catalog<C>, LocalizationError, R> {
        self.load_with(None, None)
    }

    /// Load every resource into one ordinary or admitted prepared catalog generation,
    /// framing the loader effect in `storage` when supplied and preserving Effect failure,
    /// interruption, and cleanup channels.
    pub(super) fn load_with(
        &self,
        storage: Option<&EffectConstruction<R, LocalizationError>>,
        prepared: Option<SlotPool<'static, PreparedCatalogData>>,
    ) -> Effect<Catalog<C>, LocalizationError, R> {
        let definition = self.clone();
        if let Some(storage) = storage {
            effect_future! {
                exit_with_context;
                storage: storage,
                body: move |env: Arc<R>, context| {
                    let definition = definition.clone();
                    let prepared = prepared.as_ref().map(SlotPool::try_clone).transpose();
                    load_catalog_entries(definition, prepared, env, context)
                },
            }
        } else {
            effect_future! {
                exit_with_context;
                body: move |env: Arc<R>, context| {
                    let definition = definition.clone();
                    let prepared = prepared.as_ref().map(SlotPool::try_clone).transpose();
                    load_catalog_entries(definition, prepared, env, context)
                },
            }
        }
    }
}

/// Execute every configured resource loader into one ordinary or prepared catalog generation.
async fn load_catalog_entries<C: Send + Sync + 'static, R: Send + Sync + 'static>(
    definition: CatalogDefinition<C, R>,
    prepared: Result<Option<SlotPool<'static, PreparedCatalogData>>, MemoryError>,
    env: Arc<R>,
    context: effect::NativeContext,
) -> Exit<Catalog<C>, LocalizationError> {
    let prepared = match prepared {
        Ok(prepared) => prepared,
        Err(error) => return Exit::Fail(LocalizationError::Memory(error)),
    };
    let mut entries = match prepared {
        Some(pool) => match pool.checkout() {
            Ok(slot) => CatalogEntries::Prepared(PreparedCatalogLease(slot)),
            Err(error) => return Exit::Fail(LocalizationError::Memory(error)),
        },
        None => CatalogEntries::Ordinary(BTreeMap::new()),
    };
    for resource in definition.resources.iter() {
        let bytes = match effect::effect! {
            run_in_context;
            context: context,
            program: (resource.load)(),
            environment: env.clone(),
        }
        .await
        {
            Exit::Success(bytes) => bytes,
            Exit::Fail(error) => return Exit::Fail(error),
            Exit::Die(defect) => return Exit::Die(defect),
            Exit::Interrupted => return Exit::Interrupted,
            Exit::FinalizationFailed(failure) => return Exit::FinalizationFailed(failure),
        };
        if let Err(error) = entries.parse(
            &resource.culture,
            &bytes,
            definition.limits,
            &definition.contracts,
        ) {
            return Exit::Fail(error);
        }
    }
    Exit::Success(Catalog {
        identity: definition.identity.clone(),
        entries,
        limits: definition.limits,
        marker: PhantomData,
    })
}
/// Complete immutable prepared catalogue generation. Equality compares content,
/// permitting unchanged reloads to retain their generation counter.
#[must_use]
pub struct Catalog<C: Send + Sync + 'static> {
    /// Prepared family identity, retained in each generation.
    pub(crate) identity: Arc<str>,
    /// Checked exact culture/key templates.
    entries: CatalogEntries,
    /// Explicit formatted-output byte limit.
    pub(crate) limits: CatalogLimits,
    /// Compile-time catalogue family marker.
    marker: PhantomData<fn() -> C>,
}

/// Validated culture/key contract paired with its regional pre-parsed template parts and raw source range.
struct PreparedCatalogEntry {
    /// Exact supported culture owning this template entry.
    culture: CultureId,
    /// Static flattened message key validated against the catalog contract.
    key: &'static str,
    /// Half-open range into generation backing's regional pre-parsed template parts.
    parts: Range<usize>,
    /// Immutable template source bytes range within generation backing.
    source: Range<usize>,
}

/// Derived regional capacities for one prepared catalog generation.
struct PreparedCatalogCapacities {
    /// Maximum indexed entries across all resources.
    entries: usize,
    /// Maximum aggregate template source bytes across all resources.
    source_bytes: MemoryBytes,
    /// Maximum pre-parsed template parts across all resources.
    parts: usize,
    /// Flattened key scratch bytes per resource.
    key_bytes: MemoryBytes,
    /// Managed JSON reader document capacity for syntax-only parsing.
    parser: PreparedJsonParserCapacity,
    /// Managed diagnostic storage capacity for the JSON reader.
    issues: PreparedIssueMemoryCapacity,
}

/// Bounded template source storage, pre-parsed template parts, zero-heap JSON reader,
/// and sorted culture/key index for one generation.
pub(super) struct PreparedCatalogData {
    /// Immutable validated UTF-8 template source bytes retained by this generation.
    source: Buffer<'static>,
    /// Pre-parsed regional template parts referencing `source` and static contract field names.
    parts: FixedVector<'static, PreparedPart>,
    /// Sorted finite culture/key template index for this generation.
    entries: FixedVector<'static, PreparedCatalogEntry>,
    /// Reusable regional flattened-key scratch buffer bounded by `CatalogLimits.key_bytes`.
    path: Buffer<'static>,
    /// Regional syntax-only JSON reader pool for zero-heap catalog parsing.
    reader: PreparedJsonReaderPool,
    /// Regional diagnostic backing paired with `reader`.
    issues: PreparedIssueMemory,
}
impl PreparedCatalogData {
    /// Derive exact entry, source, template-part, key-scratch, and JSON parser capacities
    /// purely from caller-selected [`CatalogLimits`] and resource count.
    fn capacities(
        limits: CatalogLimits,
        resources: NonZeroUsize,
    ) -> Result<PreparedCatalogCapacities, MemoryError> {
        let entries = limits
            .keys
            .get()
            .checked_mul(resources.get())
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let source_bytes = MemoryBytes::new(limits.bytes.get()).checked_mul(resources.get())?;
        // Each PreparedPart maps to a pairwise-disjoint non-empty subrange of its template source
        // (>= 1 byte for Literal, >= 3 bytes for Field), and total template bytes per resource
        // cannot exceed either `limits.bytes` or `limits.keys * limits.value_bytes`.
        let max_template_bytes_per_resource =
            match limits.keys.get().checked_mul(limits.value_bytes.get()) {
                Some(bound) if bound < limits.bytes.get() => bound,
                Some(_) | None => limits.bytes.get(),
            };
        let parts = max_template_bytes_per_resource
            .checked_mul(resources.get())
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let parser_depth = limits
            .depth
            .get()
            .checked_add(1)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let nodes_per_document = limits
            .keys
            .get()
            .checked_add(1)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let parser = PreparedJsonParserCapacity {
            documents: 1,
            nodes_per_document,
            text_bytes_per_document: limits.bytes.get(),
            depth_per_document: parser_depth,
        };
        let diagnostic_bytes =
            PreparedJsonParserPool::diagnostic_text_bytes(limits.bytes).max(limits.key_bytes.get());
        let text_slots = parser_depth
            .checked_add(1)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let issues = PreparedIssueMemoryCapacity {
            paths: PreparedJsonArrayCapacity {
                arrays: 1,
                elements: parser_depth,
            },
            children: PreparedJsonArrayCapacity {
                arrays: 0,
                elements: 0,
            },
            text: PreparedJsonArrayCapacity {
                arrays: text_slots,
                elements: diagnostic_bytes,
            },
            match_lists: 0,
            matches_per_list: 0,
            records: 1,
        };
        Ok(PreparedCatalogCapacities {
            entries,
            source_bytes,
            parts,
            key_bytes: MemoryBytes::new(limits.key_bytes.get()),
            parser,
            issues,
        })
    }

    /// Compute fixed catalog index, template parts, source, key-scratch, and JSON parser backing
    /// with checked layout arithmetic.
    pub(super) fn storage_bytes(
        limits: CatalogLimits,
        resources: NonZeroUsize,
    ) -> Result<MemoryBytes, MemoryError> {
        let cap = Self::capacities(limits, resources)?;
        let parser_demand = cap.parser.demand()?;
        let issue_demand = cap.issues.demand()?;
        FixedVector::<PreparedCatalogEntry>::storage_bytes(cap.entries)?
            .checked_add(FixedVector::<PreparedPart>::storage_bytes(cap.parts)?)?
            .checked_add(cap.source_bytes)?
            .checked_add(cap.key_bytes)?
            .checked_add(parser_demand.region_bytes)?
            .checked_add(issue_demand.region_bytes)?
            .checked_add(FramePool::storage_bytes(
                issue_demand.paths.frames,
                issue_demand.paths.frame_layout,
            )?)?
            .checked_add(FramePool::storage_bytes(
                issue_demand.children.frames,
                issue_demand.children.frame_layout,
            )?)?
            .checked_add(FramePool::storage_bytes(
                issue_demand.text.frames,
                issue_demand.text.frame_layout,
            )?)
    }

    /// Compute exact fresh-partition demand for one prepared catalog generation,
    /// including `RegionAllocator` headers and alignment padding.
    pub(super) fn partition_demand(
        limits: CatalogLimits,
        resources: NonZeroUsize,
    ) -> Result<crate::PartitionDemand, MemoryError> {
        let cap = Self::capacities(limits, resources)?;
        let parser_demand = cap.parser.demand()?;
        let issue_demand = cap.issues.demand()?;
        let word_align = std::mem::align_of::<usize>();
        let word_overhead = crate::word_allocation_overhead()?;
        let source_layout = std::alloc::Layout::array::<u8>(cap.source_bytes.get())
            .map_err(|_| MemoryError::InvalidLayout)?;
        let path_layout = std::alloc::Layout::array::<u8>(cap.key_bytes.get())
            .map_err(|_| MemoryError::InvalidLayout)?;
        let parser_slots =
            std::alloc::Layout::from_size_align(parser_demand.slot_bytes.get(), word_align)
                .map_err(|_| MemoryError::InvalidLayout)?;
        let parser_nodes =
            std::alloc::Layout::from_size_align(parser_demand.node_bytes.get(), word_align)
                .map_err(|_| MemoryError::InvalidLayout)?;
        let parser_text = std::alloc::Layout::array::<u8>(parser_demand.text_bytes.get())
            .map_err(|_| MemoryError::InvalidLayout)?;
        let parser_stack =
            std::alloc::Layout::from_size_align(parser_demand.stack_bytes.get(), word_align)
                .map_err(|_| MemoryError::InvalidLayout)?;
        let text_array_slots =
            crate::slot_pool_partition_demand::<FixedVector<'static, u8>>(cap.issues.text.arrays)?;
        let text_element_layout = std::alloc::Layout::array::<u8>(cap.issues.text.elements)
            .map_err(|_| MemoryError::InvalidLayout)?;
        let text_arrays =
            text_array_slots.checked_add(crate::PartitionDemand::for_repeated_layout(
                text_element_layout,
                cap.issues.text.arrays,
            )?)?;
        // Remaining PreparedIssueMemory pools: `paths` (slot pool + 1 element vector),
        // `children` (empty slot pool), `records` (1-slot pool), and `matches` (empty slot pool).
        // All 5 are word-aligned slabs.
        let other_issue_payload = issue_demand
            .region_bytes
            .get()
            .checked_sub(issue_demand.text.region_bytes.get())
            .ok_or(MemoryError::InvalidLayout)?;
        let other_issue_allocs = 5_usize;
        let other_issue_rounding = (word_align - 1)
            .checked_mul(other_issue_allocs)
            .ok_or(MemoryError::ArithmeticOverflow)?;
        let other_issue_bytes = MemoryBytes::new(other_issue_payload)
            .checked_add(word_overhead.checked_mul(other_issue_allocs)?)?
            .checked_add(MemoryBytes::new(other_issue_rounding))?;
        let other_issues = crate::PartitionDemand {
            bytes: other_issue_bytes,
            alignment: word_align,
            allocations: other_issue_allocs,
        };
        crate::fixed_vector_partition_demand::<PreparedCatalogEntry>(cap.entries)?
            .checked_add(crate::fixed_vector_partition_demand::<PreparedPart>(
                cap.parts,
            )?)?
            .checked_add(crate::PartitionDemand::for_layout(source_layout)?)?
            .checked_add(crate::PartitionDemand::for_layout(path_layout)?)?
            .checked_add(crate::PartitionDemand::for_layout(parser_slots)?)?
            .checked_add(crate::PartitionDemand::for_layout(parser_nodes)?)?
            .checked_add(crate::PartitionDemand::for_layout(parser_text)?)?
            .checked_add(crate::PartitionDemand::for_layout(parser_stack)?)?
            .checked_add(text_arrays)?
            .checked_add(other_issues)?
            .checked_add(crate::frame_pool_partition_demand(
                issue_demand.paths.frames,
                issue_demand.paths.frame_layout,
            )?)?
            .checked_add(crate::frame_pool_partition_demand(
                issue_demand.children.frames,
                issue_demand.children.frame_layout,
            )?)?
            .checked_add(crate::frame_pool_partition_demand(
                issue_demand.text.frames,
                issue_demand.text.frame_layout,
            )?)
    }

    /// Prepare empty bounded source bytes, template parts, JSON parser scratch, and catalog index
    /// in the selected region.
    pub(super) fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        limits: CatalogLimits,
        resources: NonZeroUsize,
    ) -> Result<Self, MemoryError> {
        let cap = Self::capacities(limits, resources)?;
        let issue_demand = cap.issues.demand()?;
        let path_frames = memory.frames(
            region,
            issue_demand.paths.frames,
            issue_demand.paths.frame_layout,
        )?;
        let child_frames = memory.frames(
            region,
            issue_demand.children.frames,
            issue_demand.children.frame_layout,
        )?;
        let text_frames = memory.frames(
            region,
            issue_demand.text.frames,
            issue_demand.text.frame_layout,
        )?;
        Ok(Self {
            source: memory.buffer(region, cap.source_bytes)?,
            parts: FixedVector::prepare(memory.allocator(region)?, cap.parts)?,
            entries: FixedVector::prepare(memory.allocator(region)?, cap.entries)?,
            path: memory.buffer(region, cap.key_bytes)?,
            reader: PreparedJsonReaderPool::prepare(memory, region, cap.parser)?,
            issues: effect::memory! {
                issues;
                memory: memory,
                region: region,
                capacity: cap.issues,
                path_frames: path_frames,
                child_frames: child_frames,
                text_frames: text_frames,
            }?,
        })
    }

    /// Borrow the indexed raw source bytes without re-validating UTF-8.
    fn raw_source(&self, entry: &PreparedCatalogEntry) -> Result<&[u8], LocalizationError> {
        self.source
            .as_slice()
            .get(entry.source.clone())
            .ok_or(LocalizationError::Memory(MemoryError::InvalidRange))
    }

    /// Borrow the pre-parsed regional template parts for an indexed entry.
    fn entry_parts(
        &self,
        entry: &PreparedCatalogEntry,
    ) -> Result<&[PreparedPart], LocalizationError> {
        self.parts
            .as_slice()
            .get(entry.parts.clone())
            .ok_or(LocalizationError::Memory(MemoryError::InvalidRange))
    }

    /// Binary-search the immutable index for the exact culture and static contract key.
    fn find(&self, culture: &CultureId, key: &'static str) -> Option<&PreparedCatalogEntry> {
        let entries = self.entries.as_slice();
        let index = entries
            .binary_search_by(|entry| (&entry.culture, entry.key).cmp(&(culture, key)))
            .ok()?;
        entries.get(index)
    }
}

/// Generation data lease returned only after all readers of that generation retire.
struct PreparedCatalogLease(SlotLease<'static, PreparedCatalogData>);
impl Drop for PreparedCatalogLease {
    /// Clear indexed entries, template parts, path scratch, and source bytes before returning the slot.
    fn drop(&mut self) {
        self.0.entries.clear();
        self.0.parts.clear();
        self.0.source.clear();
        self.0.path.clear();
    }
}

/// Ordinary parsed templates or one retained prepared generation data lease.
enum CatalogEntries {
    Ordinary(BTreeMap<CultureId, BTreeMap<&'static str, Template>>),
    Prepared(PreparedCatalogLease),
}
impl CatalogEntries {
    /// Validate a resource against finite parser limits and exact field contracts before inserting its culture/key templates.
    fn parse(
        &mut self,
        culture: &CultureId,
        bytes: &[u8],
        limits: CatalogLimits,
        contracts: &BTreeMap<&'static str, &'static [&'static str]>,
    ) -> Result<(), LocalizationError> {
        match self {
            Self::Ordinary(entries) => {
                let mut parsed = BTreeMap::new();
                parse_resource(bytes, limits, contracts, |key, fields, source| {
                    let template = Template::parse(source, fields)?;
                    if parsed.insert(key, template).is_some() {
                        return Err(LocalizationError::Key(key.into()));
                    }
                    Ok(())
                })?;
                if !parsed.is_empty() {
                    let target = entries.entry(culture.clone()).or_default();
                    for (key, template) in parsed {
                        if target.insert(key, template).is_some() {
                            return Err(LocalizationError::Key(key.into()));
                        }
                    }
                }
            }
            Self::Prepared(PreparedCatalogLease(data)) => {
                parse_prepared_resource(culture, bytes, limits, contracts, data)?;
                let entries = data.entries.as_mut_slice();
                entries.sort_unstable_by(|left, right| {
                    (&left.culture, left.key).cmp(&(&right.culture, right.key))
                });
                if let Some(duplicate) = entries.windows(2).find_map(|pair| match pair {
                    [left, right] if left.culture == right.culture && left.key == right.key => {
                        Some(left.key)
                    }
                    [_left, _right] => None,
                    _ => None,
                }) {
                    return Err(LocalizationError::Key(duplicate.into()));
                }
            }
        }
        Ok(())
    }
}

impl<C: Send + Sync + 'static> Catalog<C> {
    /// Compare prepared content without cloning templates or argument payloads.
    pub(crate) fn same(&self, other: &Self) -> Result<bool, LocalizationError> {
        if self.identity != other.identity {
            return Ok(false);
        }
        match (&self.entries, &other.entries) {
            (CatalogEntries::Ordinary(left), CatalogEntries::Ordinary(right)) => Ok(left == right),
            (
                CatalogEntries::Prepared(PreparedCatalogLease(left)),
                CatalogEntries::Prepared(PreparedCatalogLease(right)),
            ) => {
                let left_entries = left.entries.as_slice();
                let right_entries = right.entries.as_slice();
                if left_entries.len() != right_entries.len() {
                    return Ok(false);
                }
                for (entry, candidate) in left_entries.iter().zip(right_entries) {
                    if entry.culture != candidate.culture || entry.key != candidate.key {
                        return Ok(false);
                    }
                    let original = left.raw_source(entry)?;
                    let replacement = right.raw_source(candidate)?;
                    if original != replacement {
                        return Ok(false);
                    }
                }
                Ok(true)
            }
            (CatalogEntries::Ordinary(_), CatalogEntries::Prepared(_))
            | (CatalogEntries::Prepared(_), CatalogEntries::Ordinary(_)) => Ok(false),
        }
    }

    /// Resolve and write the selected validated template with bounded typed arguments.
    pub(super) fn write(
        &self,
        culture: &CultureId,
        key: &'static str,
        arguments: &impl ArgumentList,
        formatting: &CultureId,
        emit: impl FnMut(&str) -> Result<(), LocalizationError>,
    ) -> Result<bool, LocalizationError> {
        let maximum = self.limits.message_bytes.get();
        match &self.entries {
            CatalogEntries::Ordinary(entries) => {
                let Some(template) = entries
                    .get(culture)
                    .and_then(|culture_entries| culture_entries.get(key))
                else {
                    return Ok(false);
                };
                template.write(arguments, formatting, maximum, emit)?;
            }
            CatalogEntries::Prepared(PreparedCatalogLease(data)) => {
                let Some(entry) = data.find(culture, key) else {
                    return Ok(false);
                };
                let parts = data.entry_parts(entry)?;
                write_prepared_parts(
                    data.source.as_slice(),
                    parts,
                    arguments,
                    formatting,
                    maximum,
                    emit,
                )?;
            }
        }
        Ok(true)
    }

    /// Populate the selected culture's templates from the same immutable checked generation.
    pub(super) fn enumerate(&self, culture: &CultureId, output: &mut BTreeMap<String, Template>) {
        match &self.entries {
            CatalogEntries::Ordinary(entries) => {
                if let Some(culture_entries) = entries.get(culture) {
                    for (&key, template) in culture_entries {
                        output.insert(key.into(), template.clone());
                    }
                }
            }
            CatalogEntries::Prepared(PreparedCatalogLease(data)) => {
                let entries = data.entries.as_slice();
                let start = entries.partition_point(|entry| entry.culture < *culture);
                if let Some(tail) = entries.get(start..) {
                    for entry in tail.iter().take_while(|entry| entry.culture == *culture) {
                        if let Ok(parts) = data.entry_parts(entry)
                            && let Ok(template) =
                                template_from_prepared(data.source.as_slice(), parts)
                        {
                            output.insert(entry.key.into(), template);
                        }
                    }
                }
            }
        }
    }
}

/// Parse one finite catalog resource directly through `effect::PreparedJsonReaderPool`,
/// flattening keys into `data.path` and storing pre-parsed template parts inside regional storage.
fn parse_prepared_resource(
    culture: &CultureId,
    bytes: &[u8],
    limits: CatalogLimits,
    contracts: &BTreeMap<&'static str, &'static [&'static str]>,
    data: &mut PreparedCatalogData,
) -> Result<(), LocalizationError> {
    if bytes.len() > limits.bytes.get() {
        return Err(LocalizationError::Limit("resource bytes".into()));
    }
    let parser_depth = limits
        .depth
        .get()
        .checked_add(1)
        .and_then(NonZeroUsize::new)
        .ok_or_else(|| LocalizationError::Limit("catalogue depth".into()))?;
    let max_nodes = limits
        .keys
        .get()
        .checked_add(1)
        .and_then(NonZeroUsize::new)
        .ok_or_else(|| LocalizationError::Limit("catalogue key count".into()))?;
    let parse_limits = ParseLimits {
        bytes: limits.bytes,
        depth: parser_depth,
        nodes: max_nodes,
        collection: limits.keys,
        issues: NonZeroUsize::MIN,
    };
    let document = data
        .reader
        .read_bytes(bytes, parse_limits, &data.issues)
        .map_err(|issue| map_schema_issue(&issue))?;
    data.path.clear();
    let mut keys_used = 0_usize;
    let result = walk_prepared_json(
        document.root(),
        0,
        &mut keys_used,
        culture,
        limits,
        contracts,
        data,
    );
    data.path.clear();
    result
}

/// Traverse one managed JSON node under caller-selected depth/key/value bounds without heap allocation.
fn walk_prepared_json(
    node: PreparedJsonValue<'_>,
    depth: usize,
    keys_used: &mut usize,
    culture: &CultureId,
    limits: CatalogLimits,
    contracts: &BTreeMap<&'static str, &'static [&'static str]>,
    data: &mut PreparedCatalogData,
) -> Result<(), LocalizationError> {
    if depth > limits.depth.get() {
        return Err(LocalizationError::Limit("catalogue depth".into()));
    }
    match node.kind() {
        Some(PreparedJsonKind::String) => {
            let value = node
                .as_str()
                .ok_or_else(|| LocalizationError::Resource("JSON syntax/leaf type".into()))?;
            store_prepared_leaf(value, culture, limits, contracts, data)
        }
        Some(PreparedJsonKind::Object) => {
            walk_prepared_object(node, depth, keys_used, culture, limits, contracts, data)
        }
        Some(PreparedJsonKind::Array) => {
            walk_prepared_array(node, depth, keys_used, culture, limits, contracts, data)
        }
        Some(PreparedJsonKind::Null | PreparedJsonKind::Bool(_) | PreparedJsonKind::Number)
        | None => Err(LocalizationError::Resource("JSON syntax/leaf type".into())),
    }
}

/// Validate a flattened string leaf and append its source bytes and regional template parts.
fn store_prepared_leaf(
    value: &str,
    culture: &CultureId,
    limits: CatalogLimits,
    contracts: &BTreeMap<&'static str, &'static [&'static str]>,
    data: &mut PreparedCatalogData,
) -> Result<(), LocalizationError> {
    if value.len() > limits.value_bytes.get() || data.path.len() > limits.key_bytes.get() {
        return Err(LocalizationError::Limit("catalogue key/value bytes".into()));
    }
    let path = std::str::from_utf8(data.path.as_slice())
        .map_err(|_| LocalizationError::Memory(MemoryError::InvalidUtf8Boundary))?;
    let Some((&key, &fields)) = contracts.get_key_value(path) else {
        return Err(LocalizationError::Template(path.into()));
    };
    let source_start = data.source.len();
    data.source
        .extend_from_slice(value.as_bytes())
        .map_err(LocalizationError::Memory)?;
    let source_end = data.source.len();
    let parts_start = data.parts.len();
    parse_prepared_template(value, source_start, fields, &mut data.parts)?;
    let parts_end = data.parts.len();
    data.entries
        .push(PreparedCatalogEntry {
            culture: culture.clone(),
            key,
            parts: parts_start..parts_end,
            source: source_start..source_end,
        })
        .map_err(|_| LocalizationError::Memory(MemoryError::NoSlot))
}

/// Flatten object keys into regional `data.path` while rejecting duplicate or ambiguous keys.
fn walk_prepared_object(
    node: PreparedJsonValue<'_>,
    depth: usize,
    keys_used: &mut usize,
    culture: &CultureId,
    limits: CatalogLimits,
    contracts: &BTreeMap<&'static str, &'static [&'static str]>,
    data: &mut PreparedCatalogData,
) -> Result<(), LocalizationError> {
    let next_depth = depth
        .checked_add(1)
        .ok_or_else(|| LocalizationError::Limit("catalogue depth".into()))?;
    let mut seen_count = 0_usize;
    let mut child = node.first_child();
    while let Some(member) = child {
        let name = member
            .property_name()
            .ok_or_else(|| LocalizationError::Resource("JSON syntax/leaf type".into()))?;
        let current_path = std::str::from_utf8(data.path.as_slice())
            .map_err(|_| LocalizationError::Memory(MemoryError::InvalidUtf8Boundary))?;
        if name.is_empty()
            || name.contains(['.', '[', ']', '\\'])
            || has_earlier_sibling_name(node, seen_count, name)
        {
            return Err(LocalizationError::Key(current_path.into()));
        }
        *keys_used = keys_used
            .checked_add(1)
            .ok_or_else(|| LocalizationError::Limit("catalogue key count".into()))?;
        let saved_len = data.path.len();
        let next_len = saved_len
            .checked_add(name.len())
            .and_then(|length| length.checked_add(usize::from(saved_len > 0)));
        if *keys_used > limits.keys.get()
            || next_len.is_none_or(|length| length > limits.key_bytes.get())
        {
            return Err(LocalizationError::Limit("catalogue key bound".into()));
        }
        if saved_len > 0 {
            data.path
                .extend_from_slice(b".")
                .map_err(LocalizationError::Memory)?;
        }
        data.path
            .extend_from_slice(name.as_bytes())
            .map_err(LocalizationError::Memory)?;
        let step = walk_prepared_json(
            member, next_depth, keys_used, culture, limits, contracts, data,
        );
        data.path.truncate(saved_len);
        step?;
        seen_count = seen_count
            .checked_add(1)
            .ok_or_else(|| LocalizationError::Limit("catalogue key count".into()))?;
        child = member.next_sibling();
    }
    Ok(())
}

/// Check whether `name` already appeared among the first `seen_count` siblings of `object`.
fn has_earlier_sibling_name(object: PreparedJsonValue<'_>, seen_count: usize, name: &str) -> bool {
    let mut earlier = object.first_child();
    for _ in 0..seen_count {
        let Some(candidate) = earlier else {
            return false;
        };
        if candidate.property_name() == Some(name) {
            return true;
        }
        earlier = candidate.next_sibling();
    }
    false
}

/// Flatten array elements as `[index]` into regional `data.path` without intermediate Strings.
fn walk_prepared_array(
    node: PreparedJsonValue<'_>,
    depth: usize,
    keys_used: &mut usize,
    culture: &CultureId,
    limits: CatalogLimits,
    contracts: &BTreeMap<&'static str, &'static [&'static str]>,
    data: &mut PreparedCatalogData,
) -> Result<(), LocalizationError> {
    let next_depth = depth
        .checked_add(1)
        .ok_or_else(|| LocalizationError::Limit("catalogue depth".into()))?;
    let mut index = 0_usize;
    let mut child = node.first_child();
    while let Some(element) = child {
        let mut digits_buffer = std::fmt::NumBuffer::new();
        let digits = index.format_into(&mut digits_buffer);
        let saved_len = data.path.len();
        let next_len = saved_len
            .checked_add(digits.len())
            .and_then(|length| length.checked_add(2));
        if next_len.is_none_or(|length| length > limits.key_bytes.get()) {
            return Err(LocalizationError::Limit("catalogue key bytes".into()));
        }
        *keys_used = keys_used
            .checked_add(1)
            .ok_or_else(|| LocalizationError::Limit("catalogue key count".into()))?;
        if *keys_used > limits.keys.get() {
            return Err(LocalizationError::Limit("catalogue key count".into()));
        }
        data.path
            .extend_from_slice(b"[")
            .map_err(LocalizationError::Memory)?;
        data.path
            .extend_from_slice(digits.as_bytes())
            .map_err(LocalizationError::Memory)?;
        data.path
            .extend_from_slice(b"]")
            .map_err(LocalizationError::Memory)?;
        let step = walk_prepared_json(
            element, next_depth, keys_used, culture, limits, contracts, data,
        );
        data.path.truncate(saved_len);
        step?;
        index = index
            .checked_add(1)
            .ok_or_else(|| LocalizationError::Limit("catalogue array index".into()))?;
        child = element.next_sibling();
    }
    Ok(())
}

/// Map `effect::PreparedJsonReaderPool` issues onto the existing safe localization error categories.
fn map_schema_issue(issue: &SchemaIssue) -> LocalizationError {
    match issue.kind() {
        SchemaIssueKind::Memory(error) => LocalizationError::Memory(*error),
        SchemaIssueKind::LimitExceeded { resource } => match resource {
            SchemaResource::Bytes => LocalizationError::Limit("resource bytes".into()),
            SchemaResource::Depth | SchemaResource::JsonDepth => {
                LocalizationError::Limit("catalogue depth".into())
            }
            SchemaResource::Steps | SchemaResource::Width => {
                LocalizationError::Limit("catalogue key count".into())
            }
            SchemaResource::JsonDocuments
            | SchemaResource::IssueTraversals
            | SchemaResource::RepresentationChecks
            | SchemaResource::ContextPaths
            | SchemaResource::WriterBoundaries
            | SchemaResource::Issues
            | SchemaResource::IntegerDigits
            | SchemaResource::StringLength
            | SchemaResource::PatternSteps => {
                LocalizationError::Limit("catalogue parser limit".into())
            }
        },
        SchemaIssueKind::ResourceDemand { .. } => {
            LocalizationError::Limit("catalogue parser limit".into())
        }
        SchemaIssueKind::TypeMismatch { .. }
        | SchemaIssueKind::MissingField(_)
        | SchemaIssueKind::StaticMissingField(_)
        | SchemaIssueKind::UnknownField(_)
        | SchemaIssueKind::PreparedUnknownField(_)
        | SchemaIssueKind::DuplicateField(_)
        | SchemaIssueKind::PreparedDuplicateField(_)
        | SchemaIssueKind::LiteralMismatch
        | SchemaIssueKind::PatternMismatch
        | SchemaIssueKind::InvalidTag
        | SchemaIssueKind::VersionMismatch { .. }
        | SchemaIssueKind::LengthMismatch { .. }
        | SchemaIssueKind::OutOfRange
        | SchemaIssueKind::NonFinite
        | SchemaIssueKind::InvalidValue { .. }
        | SchemaIssueKind::JsonSyntax { .. }
        | SchemaIssueKind::PreparedJsonSyntax { .. }
        | SchemaIssueKind::JsonEncoding { .. }
        | SchemaIssueKind::PreparedJsonEncoding { .. }
        | SchemaIssueKind::UnsupportedRepresentation { .. }
        | SchemaIssueKind::InvalidDefinition
        | SchemaIssueKind::Multiple
        | SchemaIssueKind::InputConsumed
        | SchemaIssueKind::MissingValidator
        | SchemaIssueKind::MissingWriter
        | SchemaIssueKind::NoAlternative
        | SchemaIssueKind::AmbiguousAlternatives { .. }
        | SchemaIssueKind::Constraint { .. }
        | SchemaIssueKind::PatternBudget
        | SchemaIssueKind::MergeConflict => {
            LocalizationError::Resource("JSON syntax/leaf type".into())
        }
    }
}

/// Borrowed template sink used during finite resource parsing and contract validation.
type StoreTemplate<'a> =
    dyn FnMut(&'static str, &'static [&'static str], &str) -> Result<(), LocalizationError> + 'a;
/// One bounded parse budget shared by recursive serde seeds.
struct Budget<'a> {
    /// Explicit caller parser limits.
    limits: CatalogLimits,
    /// Number of key/array positions consumed.
    keys: usize,
    /// Complete contract map; unknown resource messages fail validation.
    contracts: &'a BTreeMap<&'static str, &'static [&'static str]>,
    /// Checked flattened output; all leaves must be string templates.
    store: &'a mut StoreTemplate<'a>,
    /// Original safe domain category, retained instead of serde's parser text.
    failure: Option<LocalizationError>,
}
/// Recursive deserialization seed validates depth before visiting descendants.
struct Node<'a, 'b> {
    /// Shared budget/output borrowed during this parse only.
    budget: &'a mut Budget<'b>,
    /// Current flattened path, rejecting ambiguous source keys.
    path: String,
    /// Explicit object/array nesting depth.
    depth: usize,
    /// A real array member consumes its budget before parsing descendants.
    array_member: bool,
}
impl<'de> DeserializeSeed<'de> for Node<'_, '_> {
    /// Parsing contributes only checked entries to the borrowed budget.
    type Value = ();
    /// Dispatch checked string/object/array nodes only; no intermediate JSON DOM.
    fn deserialize<D: serde::Deserializer<'de>>(self, deserializer: D) -> Result<(), D::Error> {
        if self.array_member {
            let next = self.budget.keys.checked_add(1);
            if next.is_none_or(|next| next > self.budget.limits.keys.get()) {
                self.budget.failure = Some(LocalizationError::Limit("catalogue key count".into()));
                return Err(serde::de::Error::custom("catalogue key count"));
            }
            if let Some(next) = next {
                self.budget.keys = next;
            }
        }
        if self.depth > self.budget.limits.depth.get() {
            self.budget.failure = Some(LocalizationError::Limit("catalogue depth".into()));
            return Err(serde::de::Error::custom("catalogue depth"));
        }
        deserializer.deserialize_any(self)
    }
}
impl<'de> Visitor<'de> for Node<'_, '_> {
    /// Parsing contributes only checked entries to the borrowed budget.
    type Value = ();
    /// Describe the source contract to serde without reproducing resource data.
    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("bounded catalogue string/object/array")
    }
    /// Validate a finite string leaf against its declared named message contract.
    fn visit_str<E: serde::de::Error>(self, value: &str) -> Result<(), E> {
        if value.len() > self.budget.limits.value_bytes.get()
            || self.path.len() > self.budget.limits.key_bytes.get()
        {
            self.budget.failure =
                Some(LocalizationError::Limit("catalogue key/value bytes".into()));
            return Err(E::custom("catalogue key/value bytes"));
        }
        let Some((&key, fields)) = self.budget.contracts.get_key_value(self.path.as_str()) else {
            self.budget.failure = Some(LocalizationError::Template(self.path.clone()));
            return Err(E::custom("unknown message contract"));
        };
        if let Err(error) = (self.budget.store)(key, fields, value) {
            self.budget.failure = Some(error);
            return Err(E::custom("message template"));
        }
        Ok(())
    }
    /// Owned strings use exactly the same contract as borrowed serde strings.
    fn visit_string<E: serde::de::Error>(self, value: String) -> Result<(), E> {
        self.visit_str(&value)
    }
    /// Reject duplicate/ambiguous object keys before child processing.
    fn visit_map<M: MapAccess<'de>>(self, mut map: M) -> Result<(), M::Error> {
        let mut seen = BTreeSet::new();
        while let Some(key) = map.next_key::<String>()? {
            if key.is_empty() || key.contains(['.', '[', ']', '\\']) || !seen.insert(key.clone()) {
                self.budget.failure = Some(LocalizationError::Key(self.path.clone()));
                return Err(serde::de::Error::custom(
                    "ambiguous/duplicate catalogue key",
                ));
            }
            self.budget.keys = self
                .budget
                .keys
                .checked_add(1)
                .ok_or_else(|| serde::de::Error::custom("catalogue key count"))?;
            let length = self
                .path
                .len()
                .checked_add(key.len())
                .and_then(|length| length.checked_add(usize::from(!self.path.is_empty())));
            if self.budget.keys > self.budget.limits.keys.get()
                || length.is_none_or(|length| length > self.budget.limits.key_bytes.get())
            {
                self.budget.failure = Some(LocalizationError::Limit("catalogue key bound".into()));
                return Err(serde::de::Error::custom("catalogue key bound"));
            }
            let path = if self.path.is_empty() {
                key
            } else {
                format!("{}.{}", self.path, key)
            };
            map.next_value_seed(Node {
                budget: self.budget,
                path,
                depth: self.depth + 1,
                array_member: false,
            })?;
        }
        Ok(())
    }
    /// Arrays flatten as `[index]` and consume the same explicit node/key budget.
    fn visit_seq<S: SeqAccess<'de>>(self, mut seq: S) -> Result<(), S::Error> {
        let mut index = 0usize;
        loop {
            let path = format!("{}[{index}]", self.path);
            if path.len() > self.budget.limits.key_bytes.get() {
                self.budget.failure = Some(LocalizationError::Limit("catalogue key bytes".into()));
                return Err(serde::de::Error::custom("catalogue key bytes"));
            }
            if seq
                .next_element_seed(Node {
                    budget: self.budget,
                    path,
                    depth: self.depth + 1,
                    array_member: true,
                })?
                .is_none()
            {
                break;
            }
            index = index
                .checked_add(1)
                .ok_or_else(|| serde::de::Error::custom("catalogue array index"))?;
        }
        Ok(())
    }
}
/// Parse one bounded finite source directly, rejecting duplicate JSON keys and
/// non-string leaves rather than converting an already-lossy `serde_json` Value.
fn parse_resource(
    bytes: &[u8],
    limits: CatalogLimits,
    contracts: &BTreeMap<&'static str, &'static [&'static str]>,
    mut store: impl FnMut(&'static str, &'static [&'static str], &str) -> Result<(), LocalizationError>,
) -> Result<(), LocalizationError> {
    if bytes.len() > limits.bytes.get() {
        return Err(LocalizationError::Limit("resource bytes".into()));
    }
    let mut budget = Budget {
        limits,
        keys: 0,
        contracts,
        store: &mut store,
        failure: None,
    };
    let mut parser = serde_json::Deserializer::from_slice(bytes);
    parser.disable_recursion_limit();
    if (Node {
        budget: &mut budget,
        path: String::new(),
        depth: 0,
        array_member: false,
    })
    .deserialize(&mut parser)
    .is_err()
    {
        return Err(budget
            .failure
            .unwrap_or_else(|| LocalizationError::Resource("JSON syntax/leaf type".into())));
    }
    parser
        .end()
        .map_err(|_| LocalizationError::Resource("trailing JSON".into()))
}
