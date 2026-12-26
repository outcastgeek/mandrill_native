//! Checked Content Security Policy descriptions and per-response nonce binding.
//!
//! Source spelling follows CSP Level 3. A nonce marker is resolved only for a
//! response, using the same validated nonce inserted into the request extensions
//! for its renderer. `none` is exclusive; append cannot silently replace it.

use crate::WebError;
use effect::memory::{BufferLease, BufferView};
use effect_server::native::bytes::Bytes;
use http::HeaderValue;
use std::collections::BTreeMap;
use std::sync::{Arc, OnceLock};

/// CSP Level 3 directive names; source lists and valueless flags remain distinct.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
#[must_use]
pub enum CspDirective {
    /// Default fetch source fallback.
    DefaultSrc,
    /// Script fetch and inline authorization.
    ScriptSrc,
    /// Stylesheet fetch and inline authorization.
    StyleSrc,
    /// Image fetch sources.
    ImgSrc,
    /// Font fetch sources.
    FontSrc,
    /// Fetch/XHR/WebSocket connection sources.
    ConnectSrc,
    /// Media fetch sources.
    MediaSrc,
    /// Object/embed fetch sources.
    ObjectSrc,
    /// Frame fetch sources.
    FrameSrc,
    /// Worker creation sources.
    WorkerSrc,
    /// Ancestors allowed to frame this document.
    FrameAncestors,
    /// Document base URL restriction.
    BaseUri,
    /// Form submission targets.
    FormAction,
    /// Upgrade insecure requests; requires an empty source list.
    UpgradeInsecureRequests,
    /// Block mixed content; requires an empty source list.
    BlockAllMixedContent,
    /// Named sandbox tokens, validated as native CSP sources.
    Sandbox,
    /// CSP violation reporting endpoint URI.
    ReportUri,
    /// CSP reporting group name.
    ReportTo,
}
impl CspDirective {
    /// Return the standardized wire spelling, never an application policy default.
    #[must_use]
    pub const fn name(self) -> &'static str {
        match self {
            Self::DefaultSrc => "default-src",
            Self::ScriptSrc => "script-src",
            Self::StyleSrc => "style-src",
            Self::ImgSrc => "img-src",
            Self::FontSrc => "font-src",
            Self::ConnectSrc => "connect-src",
            Self::MediaSrc => "media-src",
            Self::ObjectSrc => "object-src",
            Self::FrameSrc => "frame-src",
            Self::WorkerSrc => "worker-src",
            Self::FrameAncestors => "frame-ancestors",
            Self::BaseUri => "base-uri",
            Self::FormAction => "form-action",
            Self::UpgradeInsecureRequests => "upgrade-insecure-requests",
            Self::BlockAllMixedContent => "block-all-mixed-content",
            Self::Sandbox => "sandbox",
            Self::ReportUri => "report-uri",
            Self::ReportTo => "report-to",
        }
    }
    /// Parse a standardized CSP Level 3 directive name (ASCII case-insensitive).
    ///
    /// # Errors
    /// Returns `WebError::Configuration` for unrecognized directive names.
    pub fn from_name(name: &str) -> Result<Self, WebError> {
        match name.to_ascii_lowercase().as_str() {
            "default-src" => Ok(Self::DefaultSrc),
            "script-src" => Ok(Self::ScriptSrc),
            "style-src" => Ok(Self::StyleSrc),
            "img-src" => Ok(Self::ImgSrc),
            "font-src" => Ok(Self::FontSrc),
            "connect-src" => Ok(Self::ConnectSrc),
            "media-src" => Ok(Self::MediaSrc),
            "object-src" => Ok(Self::ObjectSrc),
            "frame-src" => Ok(Self::FrameSrc),
            "worker-src" => Ok(Self::WorkerSrc),
            "frame-ancestors" => Ok(Self::FrameAncestors),
            "base-uri" => Ok(Self::BaseUri),
            "form-action" => Ok(Self::FormAction),
            "upgrade-insecure-requests" => Ok(Self::UpgradeInsecureRequests),
            "block-all-mixed-content" => Ok(Self::BlockAllMixedContent),
            "sandbox" => Ok(Self::Sandbox),
            "report-uri" => Ok(Self::ReportUri),
            "report-to" => Ok(Self::ReportTo),
            _ => Err(WebError::Configuration("CSP directive".into())),
        }
    }

    /// Whether this protocol directive accepts no values.
    const fn flag(self) -> bool {
        matches!(
            self,
            Self::UpgradeInsecureRequests | Self::BlockAllMixedContent
        )
    }
}
/// One CSP source. Dynamic native source tokens are validated against delimiter injection.
#[derive(Clone, Debug, PartialEq, Eq)]
#[must_use]
pub enum CspSource {
    /// Exclusive prohibition of every source in this directive.
    None,
    /// Same origin source.
    SelfOrigin,
    /// Bind this directive to the current response nonce.
    Nonce,
    /// Explicit CSP unsafe-inline keyword; selected only by application policy.
    UnsafeInline,
    /// Explicit CSP unsafe-eval keyword.
    UnsafeEval,
    /// Explicit CSP strict-dynamic keyword.
    StrictDynamic,
    /// Validated native scheme/host/hash/sandbox/reporting token.
    Native(
        /// Token backed by the native CSP representation.
        CspToken,
    ),
}
impl CspSource {
    /// Validate one native token. Keywords/nonces use their typed variants so
    /// `none` cannot evade exclusion checks. No whitespace/semicolon is accepted.
    ///
    /// # Errors
    /// Returns a configuration error if the native source is empty, contains prohibited syntax, or cannot form a header value.
    pub fn native(value: impl Into<Arc<str>>) -> Result<Self, WebError> {
        let value = value.into();
        if value.is_empty()
            || value
                .chars()
                .any(|c| c.is_whitespace() || matches!(c, ';' | ',' | '\r' | '\n'))
            || matches!(
                value.as_ref(),
                "'none'" | "'self'" | "'unsafe-inline'" | "'unsafe-eval'" | "'strict-dynamic'"
            )
            || value.starts_with("'nonce-")
        {
            return Err(WebError::Configuration("CSP source".into()));
        }
        HeaderValue::from_str(&value).map_err(|_| WebError::Configuration("CSP source".into()))?;
        Ok(Self::Native(CspToken(value)))
    }

    /// Parse a single CSP Level 3 source token (`'none'`, `'self'`, `'nonce'`, `'unsafe-inline'`,
    /// `'unsafe-eval'`, `'strict-dynamic'`, or a validated native source token).
    ///
    /// # Errors
    /// Returns `WebError::Configuration` if the source token is invalid.
    pub fn parse(token: &str) -> Result<Self, WebError> {
        match token {
            "'none'" => Ok(Self::None),
            "'self'" => Ok(Self::SelfOrigin),
            "'nonce'" | "'nonce-{nonce}'" | "{nonce}" => Ok(Self::Nonce),
            "'unsafe-inline'" => Ok(Self::UnsafeInline),
            "'unsafe-eval'" => Ok(Self::UnsafeEval),
            "'strict-dynamic'" => Ok(Self::StrictDynamic),
            other => Self::native(other),
        }
    }
}
/// Validated native token. Its private payload prevents bypassing delimiter and
/// keyword checks through direct construction of the public source enum.
#[derive(Clone, Debug, PartialEq, Eq)]
#[must_use]
pub struct CspToken(Arc<str>);
/// Checked complete source list; `none` is never compatible with another source.
#[derive(Clone, Debug)]
#[must_use]
pub struct CspSources {
    /// Immutable source metadata shared by definitions.
    values: Arc<[CspSource]>,
}
impl CspSources {
    /// Validate a source list before native serving. Empty lists are reserved for flags.
    ///
    /// # Errors
    /// Returns a configuration error if the exclusive `none` source is combined with other sources.
    pub fn new(values: Vec<CspSource>) -> Result<Self, WebError> {
        if values.len() > 1 && values.contains(&CspSource::None) {
            return Err(WebError::Configuration("exclusive CSP none".into()));
        }
        Ok(Self {
            values: values.into(),
        })
    }
    /// Select the standardized same-origin keyword.
    pub fn self_origin() -> Self {
        Self {
            values: Arc::from([CspSource::SelfOrigin]),
        }
    }
    /// Select one per-response nonce source; no nonce is generated at construction.
    pub fn nonce() -> Self {
        Self {
            values: Arc::from([CspSource::Nonce]),
        }
    }
    /// Select the exclusive CSP none keyword.
    pub fn none() -> Self {
        Self {
            values: Arc::from([CspSource::None]),
        }
    }
    /// Empty values for a valueless protocol directive.
    pub fn flag() -> Self {
        Self {
            values: Arc::from([]),
        }
    }
}
/// A validated response nonce. The application supplies entropy through an Effect;
/// this type validates CSP base64-value syntax without claiming entropy strength.
#[derive(Clone)]
#[must_use]
pub struct ResponseNonce(NonceStorage);

#[derive(Clone)]
/// Validated nonce text or an inline hexadecimal nonce representation.
enum NonceStorage {
    Shared(Arc<str>),
    /// 128-bit (16-byte) CSP Level 3 §4.2 nonce encoded as 32 ASCII hexadecimal digits.
    Hex([u8; ResponseNonce::HEX_NONCE_BYTES]),
}
impl std::fmt::Debug for ResponseNonce {
    /// Never expose the current nonce through generic diagnostics.
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("ResponseNonce([redacted])")
    }
}
impl ResponseNonce {
    /// Fixed byte length of an inline hexadecimal nonce: 128-bit (16-byte)
    /// CSP Level 3 §4.2 minimum entropy encoded as 32 ASCII hex digits.
    pub const HEX_NONCE_BYTES: usize = 32;

    /// Accept CSP base64/base64url characters and trailing padding only.
    ///
    /// # Errors
    /// Returns a configuration error for empty or invalid base64/base64url characters or excessive trailing padding.
    pub fn new(value: impl Into<Arc<str>>) -> Result<Self, WebError> {
        let value = value.into();
        let unpadded = value.trim_end_matches('=');
        if unpadded.is_empty()
            || value.len() - unpadded.len() > 2
            || !unpadded
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'+' | b'/' | b'-' | b'_'))
        {
            return Err(WebError::Configuration("response nonce".into()));
        }
        Ok(Self(NonceStorage::Shared(value)))
    }

    /// Store an ASCII hexadecimal nonce in fixed inline storage. Callers
    /// supply the same entropy they would for a shared nonce string.
    ///
    /// # Errors
    /// Returns a configuration error if any supplied byte is not an ASCII hexadecimal digit.
    pub fn from_hex_bytes(value: [u8; Self::HEX_NONCE_BYTES]) -> Result<Self, WebError> {
        if value.iter().all(u8::is_ascii_hexdigit) {
            Ok(Self(NonceStorage::Hex(value)))
        } else {
            Err(WebError::Configuration("response nonce".into()))
        }
    }
    /// Borrow the nonce for an explicitly selected renderer, preserving header identity.
    #[must_use]
    pub fn as_str(&self) -> &str {
        match &self.0 {
            NonceStorage::Shared(value) => value,
            // The only constructor for this variant checks every octet for ASCII.
            NonceStorage::Hex(value) => std::str::from_utf8(value).unwrap_or_default(),
        }
    }
}
/// Reusable CSP metadata. No random values or headers are produced during construction.
#[derive(Clone)]
#[must_use]
pub struct Csp {
    /// Ordered validated directive map.
    directives: BTreeMap<CspDirective, CspSources>,
    /// Cached static header value when no directive requires a per-response nonce.
    cached_static: OnceLock<HeaderValue>,
}
impl Csp {
    /// Start an explicitly empty policy; applications add their intended directives.
    pub const fn new() -> Self {
        Self {
            directives: BTreeMap::new(),
            cached_static: OnceLock::new(),
        }
    }

    /// Parse a semicolon-separated CSP Level 3 policy string into a validated [`Csp`]
    /// (rejecting empty policies, unknown directives, invalid tokens, or duplicate directives).
    ///
    /// # Errors
    /// Returns `WebError::Configuration` on any invalid or duplicate directive/source.
    pub fn parse(raw: &str) -> Result<Self, WebError> {
        let mut directives = BTreeMap::new();
        let mut count = 0usize;
        for segment in raw.split(';') {
            let trimmed = segment.trim();
            if trimmed.is_empty() {
                continue;
            }
            let mut tokens = trimmed.split_ascii_whitespace();
            let Some(name_raw) = tokens.next() else {
                return Err(WebError::Configuration("CSP directive".into()));
            };
            let directive = CspDirective::from_name(name_raw)?;
            let mut sources = Vec::new();
            for tok in tokens {
                sources.push(CspSource::parse(tok)?);
            }
            let source_list = if sources.is_empty() {
                CspSources::flag()
            } else {
                CspSources::new(sources)?
            };
            Self::check(directive, &source_list)?;
            if directives.insert(directive, source_list).is_some() {
                return Err(WebError::Configuration("duplicate CSP directive".into()));
            }
            count += 1;
        }
        if count == 0 {
            return Err(WebError::Configuration("empty CSP".into()));
        }
        Ok(Self {
            directives,
            cached_static: OnceLock::new(),
        })
    }

    /// Return a cloned policy guaranteed to include `'self'` and `'nonce'` in `script-src`
    /// whenever the policy does not already bind a per-response nonce.
    ///
    /// # Errors
    /// Returns `WebError::Configuration` if `script-src` holds an exclusive `'none'` source.
    pub fn ensure_script_nonce(&self) -> Result<Self, WebError> {
        if self.needs_nonce() {
            return Ok(self.clone());
        }
        let mut combined = self
            .directives
            .get(&CspDirective::ScriptSrc)
            .map_or_default(|s| s.values.to_vec());
        if !combined.contains(&CspSource::SelfOrigin) {
            combined.push(CspSource::SelfOrigin);
        }
        combined.push(CspSource::Nonce);
        let sources = CspSources::new(combined)?;
        Self::check(CspDirective::ScriptSrc, &sources)?;
        let mut directives = self.directives.clone();
        directives.insert(CspDirective::ScriptSrc, sources);
        Ok(Self {
            directives,
            cached_static: OnceLock::new(),
        })
    }
    /// Insert a directive once. Replacing an existing directive must be explicit.
    ///
    /// # Errors
    /// Returns a configuration error for duplicate directives or incompatible directive/source combinations.
    pub fn directive(
        mut self,
        directive: CspDirective,
        sources: CspSources,
    ) -> Result<Self, WebError> {
        Self::check(directive, &sources)?;
        if self.directives.insert(directive, sources).is_some() {
            return Err(WebError::Configuration("duplicate CSP directive".into()));
        }
        self.cached_static = OnceLock::new();
        Ok(self)
    }
    /// Replace a complete directive explicitly, including replacement of `none`.
    ///
    /// # Errors
    /// Returns a configuration error for an incompatible directive/source combination.
    pub fn replace(
        mut self,
        directive: CspDirective,
        sources: CspSources,
    ) -> Result<Self, WebError> {
        Self::check(directive, &sources)?;
        self.directives.insert(directive, sources);
        self.cached_static = OnceLock::new();
        Ok(self)
    }
    /// Append sources without changing exclusivity or flag semantics.
    ///
    /// # Errors
    /// Returns a configuration error for incompatible directive/source combinations or combining `none` with other sources.
    pub fn append(
        mut self,
        directive: CspDirective,
        sources: CspSources,
    ) -> Result<Self, WebError> {
        Self::check(directive, &sources)?;
        let mut combined = self
            .directives
            .get(&directive)
            .map_or_default(|s| s.values.to_vec());
        combined.extend(sources.values.iter().cloned());
        let combined = CspSources::new(combined)?;
        Self::check(directive, &combined)?;
        self.directives.insert(directive, combined);
        self.cached_static = OnceLock::new();
        drop(sources);
        Ok(self)
    }
    /// Validate directive/value compatibility, including nonce-bearing directives.
    fn check(directive: CspDirective, sources: &CspSources) -> Result<(), WebError> {
        if (directive != CspDirective::Sandbox && directive.flag() != sources.values.is_empty())
            || (sources.values.contains(&CspSource::Nonce)
                && !matches!(directive, CspDirective::ScriptSrc | CspDirective::StyleSrc))
        {
            return Err(WebError::Configuration(format!(
                "CSP {} values",
                directive.name()
            )));
        }
        Ok(())
    }
    /// Whether response execution must acquire a nonce before emitting this policy.
    #[must_use]
    pub fn needs_nonce(&self) -> bool {
        self.directives
            .values()
            .any(|s| s.values.contains(&CspSource::Nonce))
    }
    /// Bind a validated nonce at response time; missing required nonce is typed failure.
    ///
    /// # Errors
    /// Returns a configuration error if a required nonce is absent or the rendered policy is not a valid header value.
    pub fn header(&self, nonce: Option<&ResponseNonce>) -> Result<HeaderValue, WebError> {
        if let Some(cached) = self.cached_static.get() {
            return Ok(cached.clone());
        }
        let (len, used_nonce) = self.encoded_len(nonce)?;
        let mut output = String::with_capacity(len);
        self.write_header(nonce, |text| {
            output.push_str(text);
            Ok(())
        })?;
        let header = HeaderValue::try_from(output)
            .map_err(|_| WebError::Configuration("CSP header".into()))?;
        if !used_nonce {
            let _ = self.cached_static.set(header.clone());
        }
        Ok(header)
    }

    /// Exact rendered header byte count for prepared buffer sizing when every
    /// nonce directive renders a nonce of `nonce_bytes` ASCII bytes.
    ///
    /// Pass `0` only when [`Self::needs_nonce`] is `false`; policies requiring a
    /// nonce reject a zero nonce length as a configuration error.
    ///
    /// # Errors
    /// Returns a configuration error if a nonce is required and `nonce_bytes` is
    /// zero, or a memory arithmetic overflow if the encoded header length cannot
    /// be represented.
    pub fn prepared_header_bytes(
        &self,
        nonce_bytes: usize,
    ) -> Result<effect::memory::Bytes, WebError> {
        let nonce_len = (nonce_bytes != 0).then_some(nonce_bytes);
        let (len, _) = self.encoded_len_for_nonce_bytes(nonce_len)?;
        Ok(effect::memory::Bytes::new(len))
    }

    /// Compute the exact rendered byte length and whether any directive consumed a nonce.
    fn encoded_len(&self, nonce: Option<&ResponseNonce>) -> Result<(usize, bool), WebError> {
        self.encoded_len_for_nonce_bytes(nonce.map(|value| value.as_str().len()))
    }

    /// Checked rendered byte length for an optional nonce length in ASCII bytes.
    fn encoded_len_for_nonce_bytes(
        &self,
        nonce_bytes: Option<usize>,
    ) -> Result<(usize, bool), WebError> {
        let mut len = 0_usize;
        let mut used_nonce = false;
        for (index, (directive, sources)) in self.directives.iter().enumerate() {
            if index != 0 {
                len = len.checked_add(2).ok_or(WebError::Memory(
                    effect::memory::MemoryError::ArithmeticOverflow,
                ))?;
            }
            len = len
                .checked_add(directive.name().len())
                .ok_or(WebError::Memory(
                    effect::memory::MemoryError::ArithmeticOverflow,
                ))?;
            for source in sources.values.iter() {
                len = len.checked_add(1).ok_or(WebError::Memory(
                    effect::memory::MemoryError::ArithmeticOverflow,
                ))?;
                let token_len = match source {
                    CspSource::None => "'none'".len(),
                    CspSource::SelfOrigin => "'self'".len(),
                    CspSource::Nonce => {
                        let nonce_len = nonce_bytes
                            .ok_or_else(|| WebError::Configuration("missing CSP nonce".into()))?;
                        used_nonce = true;
                        "'nonce-'"
                            .len()
                            .checked_add(nonce_len)
                            .ok_or(WebError::Memory(
                                effect::memory::MemoryError::ArithmeticOverflow,
                            ))?
                    }
                    CspSource::UnsafeInline => "'unsafe-inline'".len(),
                    CspSource::UnsafeEval => "'unsafe-eval'".len(),
                    CspSource::StrictDynamic => "'strict-dynamic'".len(),
                    CspSource::Native(value) => value.0.len(),
                };
                len = len.checked_add(token_len).ok_or(WebError::Memory(
                    effect::memory::MemoryError::ArithmeticOverflow,
                ))?;
            }
        }
        Ok((len, used_nonce))
    }

    /// Render the validated policy into an admitted buffer and transfer its byte
    /// owner to the native header value. Missing nonce and capacity errors propagate.
    ///
    /// # Errors
    ///
    /// Returns `WebError::Configuration` if a nonce source is configured without a nonce
    /// or the rendered header is invalid, or `WebError::Memory` if `output` lacks capacity.
    pub fn header_prepared(
        &self,
        nonce: Option<&ResponseNonce>,
        mut output: BufferLease<'static>,
    ) -> Result<HeaderValue, WebError> {
        self.write_header(nonce, |text| {
            output
                .extend_from_slice(text.as_bytes())
                .map_err(WebError::Memory)
        })?;
        let bytes = Bytes::from_owner(BufferView::new(output.share()));
        HeaderValue::from_maybe_shared(bytes)
            .map_err(|_| WebError::Configuration("CSP header".into()))
    }

    /// Append directives and sources in their configured order. A nonce source
    /// requires the response nonce before its quoted value can be completed.
    fn write_header(
        &self,
        nonce: Option<&ResponseNonce>,
        mut append: impl FnMut(&str) -> Result<(), WebError>,
    ) -> Result<(), WebError> {
        for (index, (directive, sources)) in self.directives.iter().enumerate() {
            if index != 0 {
                append("; ")?;
            }
            append(directive.name())?;
            for source in sources.values.iter() {
                append(" ")?;
                match source {
                    CspSource::None => append("'none'")?,
                    CspSource::SelfOrigin => append("'self'")?,
                    CspSource::Nonce => {
                        let nonce = nonce
                            .ok_or_else(|| WebError::Configuration("missing CSP nonce".into()))?;
                        append("'nonce-")?;
                        append(nonce.as_str())?;
                        append("'")?;
                    }
                    CspSource::UnsafeInline => append("'unsafe-inline'")?,
                    CspSource::UnsafeEval => append("'unsafe-eval'")?,
                    CspSource::StrictDynamic => append("'strict-dynamic'")?,
                    CspSource::Native(value) => append(&value.0)?,
                }
            }
        }
        Ok(())
    }
}
impl Default for Csp {
    /// An empty inert policy with no hidden browser defaults.
    fn default() -> Self {
        Self::new()
    }
}

/// Typed nesting conversion for prepared CSP and checked `csp!` results. No
/// string policy or unchecked conversion is accepted by the security DSL.
pub trait IntoCsp {
    /// Retain runtime validation while composing nested macro descriptions.
    ///
    /// # Errors
    /// Returns the selected CSP configuration failure; an already validated policy succeeds unchanged.
    fn into_csp(self) -> Result<Csp, WebError>;
}
impl IntoCsp for Csp {
    /// A prepared checked policy already has validated sources.
    fn into_csp(self) -> Result<Csp, WebError> {
        Ok(self)
    }
}
impl IntoCsp for Result<Csp, WebError> {
    /// Nested dynamic policy errors remain typed.
    fn into_csp(self) -> Result<Csp, WebError> {
        self
    }
}
