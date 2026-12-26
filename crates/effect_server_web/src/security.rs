//! Browser security metadata and native policy selection.
//!
//! Trusted forwarding is checked against the transport peer before accepting any
//! forwarded values. Native CORS/compression/static services are retained rather
//! than reimplemented. Executable stage ordering belongs to the Web/Server
//! composition boundary, not to an unordered collection of layers.

use crate::{
    WebError,
    csp::{Csp, ResponseNonce},
};
use effect::Effect;
use effect_server::{BodyLimit, FormPolicy, Request};
use http::{HeaderMap, HeaderName, HeaderValue, Method, Uri};
use std::net::{IpAddr, SocketAddr};
use std::num::{NonZeroU64, NonZeroUsize};
use std::path::PathBuf;
use std::sync::Arc;
use tower_http::cors::{AllowHeaders, AllowMethods, AllowOrigin, Any, CorsLayer, ExposeHeaders};

/// Standard RFC 7239 Forwarded header name.
static FORWARDED: HeaderName = http::header::FORWARDED;
/// Legacy X-Forwarded-For proxy chain header name.
static X_FORWARDED_FOR: HeaderName = HeaderName::from_static("x-forwarded-for");
/// Legacy X-Forwarded-Proto transport scheme header name.
static X_FORWARDED_PROTO: HeaderName = HeaderName::from_static("x-forwarded-proto");
/// Legacy X-Forwarded-Host authority header name.
static X_FORWARDED_HOST: HeaderName = HeaderName::from_static("x-forwarded-host");

/// Prepared absolute HTTP(S) origin without credentials, path, query or fragment.
#[derive(Clone, Debug, PartialEq, Eq)]
#[must_use]
pub struct CorsOrigin(HeaderValue);
impl CorsOrigin {
    /// Validate an origin once before native serving. Opaque `null` and wildcards
    /// are separate policy choices rather than credentialed explicit origins.
    ///
    /// # Errors
    /// Returns a configuration error for invalid origin syntax, authority, scheme, or header representation.
    pub fn new(value: &str) -> Result<Self, WebError> {
        let uri: Uri = value
            .parse()
            .map_err(|_| WebError::Configuration("CORS origin".into()))?;
        let authority = uri
            .authority()
            .ok_or_else(|| WebError::Configuration("CORS origin authority".into()))?;
        let Some(scheme @ ("http" | "https")) = uri.scheme_str() else {
            return Err(WebError::Configuration("CORS origin".into()));
        };
        if authority.as_str().contains('@')
            || uri
                .path_and_query()
                .is_some_and(|path| path.as_str() != "/")
            || value.contains(['*', '#'])
        {
            return Err(WebError::Configuration("CORS origin".into()));
        }
        let canonical = format!("{scheme}://{authority}");
        HeaderValue::try_from(canonical)
            .map(Self)
            .map_err(|_| WebError::Configuration("CORS origin".into()))
    }

    /// Borrow the canonical validated `{scheme}://{authority}` header value.
    #[must_use]
    pub const fn as_header_value(&self) -> &HeaderValue {
        &self.0
    }

    /// Borrow the canonical validated `{scheme}://{authority}` origin string.
    ///
    /// # Errors
    /// Returns `WebError::Metadata` if the header value is not valid UTF-8.
    pub fn as_str(&self) -> Result<&str, WebError> {
        self.0
            .to_str()
            .map_err(|_| WebError::Metadata("CORS origin".into()))
    }
}

/// Compute a strong RFC 9110 quoted `SHA-256` `ETag` (`"<64 lowercase hex>"`) over `bytes`.
///
/// # Errors
/// Returns `WebError::Metadata` only if `headers::ETag` rejects the formatted digest.
pub fn compute_strong_etag(bytes: &[u8]) -> Result<effect_server::native::headers::ETag, WebError> {
    use sha2::{Digest, Sha256};
    let digest = Sha256::digest(bytes);
    let mut out = String::with_capacity(digest.len() * 2 + 2);
    out.push('"');
    for &byte in digest.as_slice() {
        const HEX: &[u8; 16] = b"0123456789abcdef";
        out.push(char::from(HEX[usize::from(byte >> 4)]));
        out.push(char::from(HEX[usize::from(byte & 0x0F)]));
    }
    out.push('"');
    out.parse::<effect_server::native::headers::ETag>()
        .map_err(|_| WebError::Metadata("ETag".into()))
}
/// CORS origin policy. Credentialed requests require explicit origins.
#[derive(Clone)]
#[must_use]
pub enum CorsOrigins {
    /// Public wildcard; incompatible with credentialed browser requests.
    Any,
    /// Nonempty prepared origins, checked for duplicates.
    Explicit(
        /// Origins explicitly allowed by this policy.
        Vec<CorsOrigin>,
    ),
}
/// Validated native CORS selection; response/preflight handling uses Tower HTTP.
#[derive(Clone)]
#[must_use]
pub struct CorsPolicy {
    /// Selected origins retained without a request/global lookup.
    origins: CorsOrigins,
    /// Explicit native methods permitted by preflight.
    methods: Vec<Method>,
    /// Explicit native request headers permitted by preflight.
    headers: Vec<HeaderName>,
    /// Native exposed response headers.
    expose: Vec<HeaderName>,
    /// Whether credentials are allowed for explicit origins.
    credentials: bool,
    /// Caller-selected preflight retention in seconds, absent means no max-age.
    max_age: Option<std::time::Duration>,
}
impl CorsPolicy {
    /// Reject wildcard credentials and empty/duplicate explicit origins. Methods,
    /// headers and exposure remain caller supplied; no permissive defaults appear.
    ///
    /// # Errors
    /// Returns a configuration error for wildcard credentials, empty or duplicate explicit origins, empty methods, or invalid max-age.
    pub fn new(
        mut origins: CorsOrigins,
        methods: Vec<Method>,
        headers: Vec<HeaderName>,
        expose: Vec<HeaderName>,
        credentials: bool,
        max_age: Option<std::time::Duration>,
    ) -> Result<Self, WebError> {
        match &mut origins {
            CorsOrigins::Any if credentials => {
                return Err(WebError::Configuration("wildcard CORS credentials".into()));
            }
            CorsOrigins::Any => {}
            CorsOrigins::Explicit(values) => {
                if values.is_empty() {
                    return Err(WebError::Configuration("empty CORS origins".into()));
                }
                values.sort_unstable_by(|left, right| left.0.as_bytes().cmp(right.0.as_bytes()));
                if values
                    .windows(2)
                    .any(|pair| matches!(pair, [left, right] if left == right))
                {
                    return Err(WebError::Configuration("duplicate CORS origin".into()));
                }
            }
        }
        if methods.is_empty() || max_age.is_some_and(|d| d.is_zero() || d.subsec_nanos() != 0) {
            return Err(WebError::Configuration(
                "CORS methods/max-age seconds".into(),
            ));
        }
        if credentials
            && (matches!(methods.as_slice(), [method] if method.as_str() == "*")
                || matches!(headers.as_slice(), [header] if header.as_str() == "*")
                || matches!(expose.as_slice(), [header] if header.as_str() == "*"))
        {
            return Err(WebError::Configuration("wildcard CORS credentials".into()));
        }
        Ok(Self {
            origins,
            methods,
            headers,
            expose,
            credentials,
            max_age,
        })
    }
    /// Build the native layer without serving. The Web boundary positions it before
    /// route authentication so preflight follows the declared browser policy.
    pub fn native(&self) -> CorsLayer {
        let layer = CorsLayer::new()
            .allow_methods(AllowMethods::list(self.methods.iter().cloned()))
            .allow_headers(AllowHeaders::list(self.headers.iter().cloned()))
            .expose_headers(ExposeHeaders::list(self.expose.iter().cloned()))
            .allow_credentials(self.credentials);
        let layer = match &self.origins {
            CorsOrigins::Any => layer.allow_origin(Any),
            CorsOrigins::Explicit(origins) => layer.allow_origin(AllowOrigin::list(
                origins.iter().map(|origin| origin.0.clone()),
            )),
        };
        match self.max_age {
            Some(duration) => layer.max_age(duration),
            None => layer,
        }
    }
}
/// Which native forwarding header family the application trusts.
#[derive(Clone, Copy)]
#[must_use]
pub enum ForwardedHeader {
    /// RFC 7239 Forwarded values, selected explicitly.
    Standard,
    /// X-Forwarded-For/Proto/Host deployed by an explicitly selected proxy.
    Legacy,
}
/// Trusted transport peers and an explicit maximum forwarded-hop count.
#[derive(Clone)]
#[must_use]
pub struct TrustedForwarding {
    /// Prepared exact peers; matching arbitrary headers does not confer trust.
    peers: Arc<[IpAddr]>,
    /// Maximum values allowed before parsing transport metadata.
    hops: NonZeroUsize,
    /// Explicit deployed header family.
    header: ForwardedHeader,
}
/// Validated effective transport metadata from the trusted suffix of a proxy chain.
#[derive(Clone, Debug)]
#[must_use]
pub struct ForwardedTransport {
    /// First untrusted client at the edge of the verified proxy suffix.
    pub client: IpAddr,
    /// Checked HTTP(S) scheme, when supplied by the trusted proxy.
    pub scheme: Option<http::uri::Scheme>,
    /// Checked native host authority, when supplied by the trusted proxy.
    pub authority: Option<http::uri::Authority>,
}
impl TrustedForwarding {
    /// Require a nonempty explicit transport peer set and positive hop bound.
    ///
    /// # Errors
    /// Returns a configuration error if trusted peers are empty or duplicated.
    pub fn new(
        peers: Vec<IpAddr>,
        hops: NonZeroUsize,
        header: ForwardedHeader,
    ) -> Result<Self, WebError> {
        if peers.is_empty() {
            return Err(WebError::Configuration("trusted forwarding peers".into()));
        }
        Ok(Self {
            peers: peers.into(),
            hops,
            header,
        })
    }
    /// Accept forwarding only from a configured native socket peer. Parse from the
    /// right and stop at the first untrusted address, preventing forged left prefixes.
    ///
    /// # Errors
    /// Returns metadata errors for malformed, repeated, excessive, or untrusted forwarding chains, schemes, or hosts.
    pub fn resolve(
        &self,
        peer: SocketAddr,
        headers: &HeaderMap,
    ) -> Result<ForwardedTransport, WebError> {
        if !self.peers.contains(&peer.ip()) {
            return Ok(ForwardedTransport {
                client: peer.ip(),
                scheme: None,
                authority: None,
            });
        }
        let (client, scheme, authority) = match self.header {
            ForwardedHeader::Legacy => self.resolve_legacy(peer.ip(), headers)?,
            ForwardedHeader::Standard => self.resolve_standard(peer.ip(), headers)?,
        };
        let scheme = scheme
            .map(|value| match value {
                "http" => Ok(http::uri::Scheme::HTTP),
                "https" => Ok(http::uri::Scheme::HTTPS),
                _ => Err(WebError::Metadata("forwarded scheme".into())),
            })
            .transpose()?;
        let authority = authority
            .map(|value| {
                if value.contains('@') {
                    return Err(WebError::Metadata("forwarded host".into()));
                }
                value
                    .parse()
                    .map_err(|_| WebError::Metadata("forwarded host".into()))
            })
            .transpose()?;
        Ok(ForwardedTransport {
            client,
            scheme,
            authority,
        })
    }

    /// Single-pass parser for legacy `X-Forwarded-For` / `Proto` / `Host` headers.
    fn resolve_legacy<'a>(
        &self,
        peer: IpAddr,
        headers: &'a HeaderMap,
    ) -> Result<(IpAddr, Option<&'a str>, Option<&'a str>), WebError> {
        let mut client = peer;
        let mut count = 0_usize;
        let mut follow = true;
        let mut address_invalid = false;
        for header in headers.get_all(&X_FORWARDED_FOR).into_iter().rev() {
            let header = header
                .to_str()
                .map_err(|_| WebError::Metadata(X_FORWARDED_FOR.as_str().into()))?;
            for value in header.rsplit(',') {
                let value = value.trim();
                if count == self.hops.get() || value.is_empty() {
                    return Err(WebError::Metadata(X_FORWARDED_FOR.as_str().into()));
                }
                count += 1;
                if follow {
                    if !self.peers.contains(&client) {
                        follow = false;
                    } else if let Ok(next) = parse_forwarded_ip(value) {
                        client = next;
                    } else {
                        follow = false;
                        address_invalid = true;
                    }
                }
            }
        }
        let scheme = header_last(headers, &X_FORWARDED_PROTO, self.hops)?;
        let authority = header_last(headers, &X_FORWARDED_HOST, self.hops)?;
        if address_invalid {
            return Err(WebError::Metadata("forwarded client address".into()));
        }
        Ok((client, scheme, authority))
    }

    /// Single-pass reverse parser for RFC 7239 `Forwarded` headers.
    fn resolve_standard<'a>(
        &self,
        peer: IpAddr,
        headers: &'a HeaderMap,
    ) -> Result<(IpAddr, Option<&'a str>, Option<&'a str>), WebError> {
        let mut client = peer;
        let mut count = 0_usize;
        let mut follow = true;
        let mut address_invalid = false;
        let mut entry_error: Option<WebError> = None;
        let mut last_scheme = None;
        let mut last_authority = None;
        for header in headers.get_all(&FORWARDED).into_iter().rev() {
            let header = header
                .to_str()
                .map_err(|_| WebError::Metadata(FORWARDED.as_str().into()))?;
            for raw in header.rsplit(',') {
                let raw = raw.trim();
                if count == self.hops.get() || raw.is_empty() {
                    return Err(WebError::Metadata(FORWARDED.as_str().into()));
                }
                match forwarded_entry(raw) {
                    Ok(entry) => {
                        if count == 0 {
                            last_scheme = entry.scheme;
                            last_authority = entry.authority;
                        }
                        if follow {
                            if !self.peers.contains(&client) {
                                follow = false;
                            } else if let Ok(next) = parse_forwarded_ip(entry.client) {
                                client = next;
                            } else {
                                follow = false;
                                address_invalid = true;
                            }
                        }
                    }
                    Err(error) => {
                        entry_error = Some(error);
                        follow = false;
                    }
                }
                count += 1;
            }
        }
        if let Some(error) = entry_error {
            return Err(error);
        }
        if address_invalid {
            return Err(WebError::Metadata("forwarded client address".into()));
        }
        Ok((client, last_scheme, last_authority))
    }
}

/// Parse one forwarded IP or bracketed IPv6 / socket address into an `IpAddr`.
fn parse_forwarded_ip(address: &str) -> Result<IpAddr, WebError> {
    address
        .strip_prefix('[')
        .and_then(|value| value.strip_suffix(']'))
        .unwrap_or(address)
        .parse::<IpAddr>()
        .or_else(|_| address.parse::<SocketAddr>().map(|addr| addr.ip()))
        .map_err(|_| WebError::Metadata("forwarded client address".into()))
}

#[derive(Clone, Copy)]
/// Borrowed validated fields from one Forwarded hop; the client field is required.
struct ForwardedEntry<'a> {
    /// Required forwarded client field after strict value syntax validation.
    client: &'a str,
    /// Optional forwarded transport scheme supplied by this hop.
    scheme: Option<&'a str>,
    /// Optional forwarded host authority supplied by this hop.
    authority: Option<&'a str>,
}

/// Parse one Forwarded hop, rejecting missing client identity, malformed pairs
/// and duplicate recognized fields before returning borrowed values.
fn forwarded_entry(entry: &str) -> Result<ForwardedEntry<'_>, WebError> {
    let mut client = None;
    let mut scheme = None;
    let mut authority = None;
    for pair in entry.split(';') {
        let (name, value) = pair
            .trim()
            .split_once('=')
            .ok_or_else(|| WebError::Metadata("Forwarded pair".into()))?;
        let value = forwarded_value(value)?;
        let (target, duplicate) = if name.eq_ignore_ascii_case("for") {
            (&mut client, "duplicate Forwarded for")
        } else if name.eq_ignore_ascii_case("proto") {
            (&mut scheme, "duplicate Forwarded proto")
        } else if name.eq_ignore_ascii_case("host") {
            (&mut authority, "duplicate Forwarded host")
        } else {
            continue;
        };
        if target.replace(value).is_some() {
            return Err(WebError::Metadata(duplicate.into()));
        }
    }
    let client = client.ok_or_else(|| WebError::Metadata("Forwarded for".into()))?;
    Ok(ForwardedEntry {
        client,
        scheme,
        authority,
    })
}
/// Strict RFC token/quoted value handling. Supported address/host values never
/// need quoted escapes; rejecting them prevents ambiguous proxy-chain parsing.
fn forwarded_value(value: &str) -> Result<&str, WebError> {
    let value = value.trim();
    let value = if value.starts_with('"') {
        value
            .strip_prefix('"')
            .and_then(|value| value.strip_suffix('"'))
            .ok_or_else(|| WebError::Metadata("Forwarded quoted value".into()))?
    } else {
        value
    };
    if value.is_empty()
        || value.chars().any(|character| {
            character.is_ascii_control()
                || character.is_whitespace()
                || matches!(character, '"' | '\\' | ';' | ',')
        })
    {
        return Err(WebError::Metadata("Forwarded value".into()));
    }
    Ok(value)
}
/// Validate a bounded comma-separated native header list in one pass and return its last value.
fn header_last<'a>(
    headers: &'a HeaderMap,
    name: &'static HeaderName,
    maximum: NonZeroUsize,
) -> Result<Option<&'a str>, WebError> {
    let mut count = 0_usize;
    let mut last = None;
    for header in headers.get_all(name) {
        let header = header
            .to_str()
            .map_err(|_| WebError::Metadata(name.as_str().into()))?;
        for value in header.split(',') {
            let value = value.trim();
            if count == maximum.get() || value.is_empty() {
                return Err(WebError::Metadata(name.as_str().into()));
            }
            count += 1;
            last = Some(value);
        }
    }
    Ok(last)
}
/// Prepared HSTS policy. Max age is explicitly supplied in whole seconds.
#[derive(Clone, Copy)]
#[must_use]
pub struct HstsPolicy {
    /// Retention selected by application policy, not an extension default.
    seconds: NonZeroU64,
    /// Whether subordinate domains are included.
    include_subdomains: bool,
    /// Whether the application deliberately requests browser preload eligibility.
    preload: bool,
}
impl HstsPolicy {
    /// Select HSTS directives explicitly; preload requires includeSubDomains.
    ///
    /// # Errors
    /// Returns a configuration error if preload is selected without subdomains.
    pub fn new(
        seconds: NonZeroU64,
        include_subdomains: bool,
        preload: bool,
    ) -> Result<Self, WebError> {
        if preload && !include_subdomains {
            return Err(WebError::Configuration(
                "HSTS preload requires subdomains".into(),
            ));
        }
        Ok(Self {
            seconds,
            include_subdomains,
            preload,
        })
    }
    /// Produce a native validated protocol field; apply only to selected secure transport.
    ///
    /// # Errors
    /// Returns a configuration error if the rendered HSTS value cannot be represented as a native header.
    pub fn header(self) -> Result<HeaderValue, WebError> {
        use std::io::Write;

        const MAX_HEADER_BYTES: usize =
            "max-age=18446744073709551615; includeSubDomains; preload".len();
        let mut bytes = [0; MAX_HEADER_BYTES];
        let mut remaining = bytes.as_mut_slice();
        let subdomains = if self.include_subdomains {
            "; includeSubDomains"
        } else {
            ""
        };
        let preload = if self.preload { "; preload" } else { "" };
        write!(remaining, "max-age={}{subdomains}{preload}", self.seconds)
            .map_err(|_| WebError::Configuration("HSTS header".into()))?;
        let length = MAX_HEADER_BYTES - remaining.len();
        let bytes = bytes
            .get(..length)
            .ok_or_else(|| WebError::Configuration("HSTS header".into()))?;
        HeaderValue::from_bytes(bytes).map_err(|_| WebError::Configuration("HSTS header".into()))
    }
}
/// Explicit browser header defaults. Selecting this policy emits the standardized
/// nosniff value plus the caller's referrer and frame policies.
#[derive(Clone)]
#[must_use]
pub struct BrowserDefaults {
    /// Native Referrer-Policy supplied by application policy.
    pub referrer: HeaderValue,
    /// Native X-Frame-Options supplied by application policy.
    pub frame: HeaderValue,
}
/// POST override metadata; native request mutation happens before route selection.
#[derive(Clone)]
#[must_use]
pub struct MethodOverride {
    /// Explicit allowlist of target methods, excluding GET/HEAD/OPTIONS.
    allowed: Arc<[Method]>,
    /// Header checked before form fallback.
    header: HeaderName,
    /// Bounded compatible form fallback; None disables body parsing.
    form: Option<FormPolicy>,
    /// Caller-selected form field identity.
    field: Arc<str>,
}
impl MethodOverride {
    /// Validate mutation-only override policy before serving.
    ///
    /// # Errors
    /// Returns a configuration error for invalid override methods, header, or form field policy.
    pub fn new(
        allowed: Vec<Method>,
        header: HeaderName,
        form: Option<FormPolicy>,
        field: impl Into<Arc<str>>,
    ) -> Result<Self, WebError> {
        let field = field.into();
        if allowed.is_empty()
            || allowed.iter().any(|m| {
                matches!(
                    *m,
                    Method::GET | Method::HEAD | Method::OPTIONS | Method::TRACE | Method::CONNECT
                )
            })
            || field.is_empty()
        {
            return Err(WebError::Configuration("method override".into()));
        }
        Ok(Self {
            allowed: allowed.into(),
            header,
            form,
            field,
        })
    }
    /// Physical bytes for one complete prepared fallback form. Use this size
    /// for the decoded slots shared by prepared Web requests and endpoints.
    ///
    /// # Errors
    /// Returns the actual layout or arithmetic refusal if selected form storage cannot be represented.
    pub fn prepared_form_storage_bytes(
        &self,
    ) -> Result<Option<effect::memory::Bytes>, effect::memory::MemoryError> {
        self.form
            .map(FormPolicy::prepared_storage_bytes)
            .transpose()
    }
    /// Resolve the selected method with header precedence. Form fallback consumes
    /// only URL-encoded media through the existing compatible Request owner; other
    /// media remains unread, and duplicate/malformed native content types fail.
    ///
    /// # Errors
    /// Returns native Server header, method, form-decoding, body-limit, or memory failure for an invalid override request.
    pub async fn resolve(
        &self,
        request: &Request,
    ) -> Result<Option<Method>, effect_server::ServerError> {
        if request.method() != Method::POST {
            return Ok(None);
        }
        let headers = request.headers().get_all(&self.header);
        let mut values = headers.iter();
        if let Some(value) = values.next() {
            if values.next().is_some() {
                return Err(effect_server::ServerError::Duplicate(
                    "method override".into(),
                ));
            }
            let value = value
                .to_str()
                .map_err(|_| effect_server::ServerError::Invalid("method override".into()))?;
            return self.allowed_method(value).map(Some);
        }
        let Some(policy) = self.form else {
            return Ok(None);
        };
        let content_type =
            request.singleton_header::<effect_server::native::headers::ContentType>()?;
        if content_type.is_none()
            || !request
                .headers()
                .get(http::header::CONTENT_TYPE)
                .and_then(|value| value.to_str().ok())
                .and_then(|value| value.split(';').next())
                .is_some_and(|media| {
                    media
                        .trim()
                        .eq_ignore_ascii_case("application/x-www-form-urlencoded")
                })
        {
            return Ok(None);
        }
        request
            .with_form_value(policy, &self.field, |value| {
                value.map(|value| self.allowed_method(value)).transpose()
            })
            .await
    }

    /// Parse an override method and require membership in the selected mutation allowlist.
    fn allowed_method(&self, value: &str) -> Result<Method, effect_server::ServerError> {
        let method = Method::from_bytes(value.as_bytes())
            .map_err(|_| effect_server::ServerError::Invalid("method override".into()))?;
        if self.allowed.contains(&method) {
            Ok(method)
        } else {
            Err(effect_server::ServerError::Invalid(
                "method override allowlist".into(),
            ))
        }
    }
}
/// Application-owned request guard; `false` is an explicit rejection decision,
/// while native/uncertain failures stay in E and are never treated as denial.
pub type SecurityGuard<E, R> = Arc<dyn Fn(Request) -> Effect<bool, E, R> + Send + Sync>;
/// Native static asset selection; the native service retains file/range ownership.
#[derive(Clone)]
#[must_use]
pub struct StaticAssets {
    /// Native route prefix, validated by Server registration.
    pub prefix: Arc<str>,
    /// Root path supplied by the application.
    pub directory: PathBuf,
    /// Whether native directory index handling is deliberately enabled.
    pub append_index: bool,
}
impl StaticAssets {
    /// Obtain Tower's native static service without starting I/O or another server.
    #[must_use]
    pub fn native(&self) -> tower_http::services::ServeDir {
        tower_http::services::ServeDir::new(&self.directory)
            .append_index_html_on_directories(self.append_index)
    }
}
/// Retained environment-selected nonce callback; each invocation returns the original typed Effect.
pub type NonceFactory<E, R> = Arc<dyn Fn() -> Effect<ResponseNonce, E, R> + Send + Sync>;

/// Reusable security description. Callbacks are inert and execute in the selected
/// environment at their documented native stages; no Identity defaults are acquired.
#[must_use]
pub struct Security<E: Send + 'static, R: Send + Sync + 'static> {
    /// Explicitly selected standardized browser headers.
    pub browser_defaults: Option<BrowserDefaults>,
    /// Checked CSP metadata, bound to a response nonce at execution.
    pub csp: Option<Csp>,
    /// Environment-selected fresh nonce generation; shares one value with renderer.
    pub nonce: Option<NonceFactory<E, R>>,
    /// Transport peer/hop policy applied first.
    pub forwarded_from: Option<TrustedForwarding>,
    /// Native CORS/preflight policy applied before authentication.
    pub cors: Option<CorsPolicy>,
    /// Caller-owned matched-endpoint authentication before request projection.
    /// Native short circuits retain the selected CORS/static/native-layer policy.
    pub authentication: Option<SecurityGuard<E, R>>,
    /// Authorization stage executed before output-cache lookup.
    pub authorization: Option<SecurityGuard<E, R>>,
    /// Selected CSRF guard, following authentication and before application writes.
    pub antiforgery: Option<SecurityGuard<E, R>>,
    /// Native response compression layer; disabled unless deliberately selected.
    pub compression: Option<tower_http::compression::CompressionLayer>,
    /// Native static service selection, with outer response security intact.
    pub static_files: Option<StaticAssets>,
    /// Encoded request body limit shared with Server/native request decoding.
    pub body_limit: Option<BodyLimit>,
    /// POST-only checked mutation override before routing.
    pub method_override: Option<MethodOverride>,
    /// HSTS applied only on checked secure transport.
    pub hsts: Option<HstsPolicy>,
    /// Additional validated native response fields in declaration order.
    pub headers: HeaderMap,
}
impl<E: Send + 'static, R: Send + Sync + 'static> Security<E, R> {
    /// Construct an inert, explicitly empty policy; no hidden browser/runtime defaults.
    pub fn new() -> Self {
        Self {
            browser_defaults: None,
            csp: None,
            nonce: None,
            forwarded_from: None,
            cors: None,
            authentication: None,
            authorization: None,
            antiforgery: None,
            compression: None,
            static_files: None,
            body_limit: None,
            method_override: None,
            hsts: None,
            headers: HeaderMap::new(),
        }
    }
    /// Validate nonce capability, native static prefix and prereoute form/body-limit
    /// consistency before accepting traffic, without running request callbacks.
    ///
    /// # Errors
    /// Returns a configuration error for missing nonce capability, inconsistent form/body bounds, or an invalid static asset prefix.
    pub fn validate(self) -> Result<Self, WebError> {
        if self.csp.as_ref().is_some_and(Csp::needs_nonce) && self.nonce.is_none() {
            return Err(WebError::Configuration("CSP nonce capability".into()));
        }
        if let (Some(limit), Some(policy)) = (
            self.body_limit,
            self.method_override
                .as_ref()
                .and_then(|override_policy| override_policy.form),
        ) && policy.body.bytes() > limit.bytes()
        {
            return Err(WebError::Configuration(
                "method override form exceeds request body limit".into(),
            ));
        }
        if let Some(assets) = &self.static_files {
            if assets.prefix.as_ref() == "/" {
                return Err(WebError::Configuration("static asset prefix".into()));
            }
            effect_server::Route::validate_literal(&assets.prefix)
                .map_err(|_| WebError::Configuration("static asset prefix".into()))?;
        }
        Ok(self)
    }
    /// Apply outer response fields to finite and short-circuit replies alike. Native
    /// streaming response wrapping uses the same metadata at the Server boundary.
    ///
    /// # Errors
    /// Returns CSP nonce or header-rendering configuration failures while applying response policy.
    pub fn wrap_headers(
        &self,
        headers: &mut HeaderMap,
        nonce: Option<&ResponseNonce>,
        secure_transport: bool,
    ) -> Result<(), WebError> {
        self.wrap_headers_with(
            headers,
            secure_transport,
            |csp| csp.header(nonce),
            || self.hsts.map(HstsPolicy::header).transpose(),
        )
    }

    /// Apply selected outer response headers using caller-provided bounded renderers.
    /// Repeated custom values replace existing names; HSTS is rendered only for
    /// checked secure transport. Header capacity failures remain typed memory errors.
    ///
    /// # Errors
    /// Returns CSP/HSTS rendering errors or typed regional memory failures.
    pub fn wrap_headers_with(
        &self,
        headers: &mut HeaderMap,
        secure_transport: bool,
        bind_csp: impl FnOnce(&Csp) -> Result<HeaderValue, WebError>,
        bind_hsts: impl FnOnce() -> Result<Option<HeaderValue>, WebError>,
    ) -> Result<(), WebError> {
        for name in self.headers.keys() {
            headers.remove(name);
            for value in self.headers.get_all(name) {
                headers
                    .try_append(name.clone(), value.clone())
                    .map_err(|_| {
                        WebError::Memory(effect::memory::MemoryError::CollectionReservationFailed)
                    })?;
            }
        }
        if let Some(defaults) = &self.browser_defaults {
            headers
                .try_insert(
                    http::header::X_CONTENT_TYPE_OPTIONS,
                    HeaderValue::from_static("nosniff"),
                )
                .map_err(|_| {
                    WebError::Memory(effect::memory::MemoryError::CollectionReservationFailed)
                })?;
            headers
                .try_insert(http::header::REFERRER_POLICY, defaults.referrer.clone())
                .map_err(|_| {
                    WebError::Memory(effect::memory::MemoryError::CollectionReservationFailed)
                })?;
            headers
                .try_insert(http::header::X_FRAME_OPTIONS, defaults.frame.clone())
                .map_err(|_| {
                    WebError::Memory(effect::memory::MemoryError::CollectionReservationFailed)
                })?;
        }
        if let Some(csp) = &self.csp {
            headers
                .try_insert(http::header::CONTENT_SECURITY_POLICY, bind_csp(csp)?)
                .map_err(|_| {
                    WebError::Memory(effect::memory::MemoryError::CollectionReservationFailed)
                })?;
        }
        if secure_transport && let Some(hsts) = bind_hsts()? {
            headers
                .try_insert(http::header::STRICT_TRANSPORT_SECURITY, hsts)
                .map_err(|_| {
                    WebError::Memory(effect::memory::MemoryError::CollectionReservationFailed)
                })?;
        }
        Ok(())
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> Default for Security<E, R> {
    /// No policy is selected until the application supplies it.
    fn default() -> Self {
        Self::new()
    }
}
