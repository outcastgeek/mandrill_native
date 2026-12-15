//! Dynamic key-ring rotation, rotating ticket/token providers, and browser CSRF adapter.
//!
//! - Wires `KeyRepository` (in `sqlx-turso` mode) and `MemoryKeyStore` (in store-agnostic mode)
//!   cleanly into `identity_store! { keys: ... }` and `identity! { key_ring: ... }` with zero
//!   duplicate key-ring shadow copies in `SQLx` mode.
//! - Uses `Cow<'_, http::HeaderMap>` in `normalize_csrf_headers` to avoid unconditional
//!   `HeaderMap::clone()` on native CSRF headers.
//! - Bridges passkey policy and external identity verification over untouched
//!   `effect_server_identity::native::identity` and `crates/effect_server_identity`.

use effect::memory::MetadataLock;
use effect_server::native::axum;
use effect_server_identity::IdentityError;
use effect_server_identity::authority::IdentityClock;
use effect_server_identity::capabilities::{NativeBackend, StorageBound, StorageConfiguration};
use effect_server_identity::components::{BearerIssuance, BrowserComponents};
use effect_server_identity::native::http;
use effect_server_identity::native::identity::IdentityResult;
use effect_server_identity::native::identity::axum::browser::{
    BrowserRequestSecurity, BrowserSecurityPolicy,
};
use effect_server_identity::native::identity::external::{
    ExternalAuthenticationProperties, ExternalIdentityVerifier, ExternalLoginInfo,
};
use effect_server_identity::native::identity::manager::SignInPolicy;
use effect_server_identity::native::identity::models::{
    AuthTokenValue, ClaimType, ClaimValue, IdentityClaim, IdentityUser, LoginProvider, ProviderKey,
    UserLoginInfo,
};
use effect_server_identity::native::identity::options::DataProtectionTokenProviderOptions;
use effect_server_identity::native::identity::passkeys::{
    PasskeyOptionsRequest, PasskeyPolicy, PasskeyPolicyError, PasskeyUserVerificationRequirement,
    StaticPasskeyPolicy,
};
use effect_server_identity::native::identity::principal::{
    ClaimsIdentity, ClaimsPrincipal, DEFAULT_ROLE_CLAIM_TYPE, DEFAULT_USER_ID_CLAIM_TYPE,
    DEFAULT_USER_NAME_CLAIM_TYPE,
};
use effect_server_identity::native::identity::store::BrowserContextStore;
use effect_server_identity::native::identity::ticket::{
    AuthenticationTicket, AuthenticationTicketFormat, DataProtectionTicketFormat,
    TicketDataFormatOptions, TicketError, default_ticket_purposes,
};
use effect_server_identity::native::identity::tokens::data_protection::{
    DataProtectionError, DataProtectionKeyRing, DataProtectionKeyRingSource,
    DataProtectorTokenProvider,
};
use effect_server_identity::native::identity::tokens::{
    TokenProviderError, TokenProviderName, UserTokenProvider,
};
#[cfg(feature = "sqlx-turso")]
use effect_server_identity::store::components::{KeyRepository, KeyRingSnapshot};
use std::borrow::Cow;
use std::num::NonZeroU64;
use std::sync::Arc;
use std::time::Duration;
use time::OffsetDateTime;
use uuid::Uuid;

/// Immutable Arc-backed key-ring snapshot implementing `DataProtectionKeyRingSource` without
/// holding any lock across `.await`.
#[derive(Clone)]
pub struct SharedKeyRing {
    pub ring: Arc<DataProtectionKeyRing>,
    pub revision: Uuid,
}

impl DataProtectionKeyRingSource for SharedKeyRing {
    fn key_ring(&self) -> Result<&DataProtectionKeyRing, DataProtectionError> {
        Ok(&self.ring)
    }
}

/// Active immutable key-ring snapshot returned by `KeyRingSource::snapshot`.
#[derive(Clone)]
pub enum ActiveKeyRingSnapshot {
    Shared(SharedKeyRing),
    #[cfg(feature = "sqlx-turso")]
    Sqlx(KeyRingSnapshot),
}

impl DataProtectionKeyRingSource for ActiveKeyRingSnapshot {
    fn key_ring(&self) -> Result<&DataProtectionKeyRing, DataProtectionError> {
        match self {
            Self::Shared(shared) => shared.key_ring(),
            #[cfg(feature = "sqlx-turso")]
            Self::Sqlx(snap) => snap.key_ring(),
        }
    }
}

/// Hot-rotatable in-memory key-ring slot for store-agnostic mode.
#[derive(Clone)]
pub struct KeyRingSlot {
    current: Arc<MetadataLock<Option<SharedKeyRing>>>,
}

impl KeyRingSlot {
    /// Construct an empty key-ring slot awaiting its first published generation.
    #[must_use]
    pub fn empty() -> Self {
        Self {
            current: Arc::new(MetadataLock::new(None)),
        }
    }

    /// Parse initial XML and install the first active snapshot.
    ///
    /// # Errors
    /// Returns `IdentityError::Configuration` on invalid XML or missing key material.
    pub fn from_xml(xml: &str, revision: Uuid) -> Result<Self, IdentityError> {
        let ring = DataProtectionKeyRing::parse_xml(xml)
            .map_err(|_| IdentityError::Configuration("invalid data protection keyring xml"))?;
        Ok(Self {
            current: Arc::new(MetadataLock::new(Some(SharedKeyRing {
                ring: Arc::new(ring),
                revision,
            }))),
        })
    }

    /// Atomically publish a new validated key-ring generation.
    pub fn publish(&self, ring: Arc<DataProtectionKeyRing>, revision: Uuid) {
        let previous = self
            .current
            .with(|slot| slot.replace(SharedKeyRing { ring, revision }));
        drop(previous);
    }

    /// Clone the current published snapshot (nanosecond lock, never held across `.await`).
    ///
    /// # Errors
    /// Returns `DataProtectionError::NoDefaultKey` if no key ring has been published yet.
    pub fn snapshot(&self) -> Result<SharedKeyRing, DataProtectionError> {
        self.current
            .with(|slot| slot.clone())
            .ok_or(DataProtectionError::NoDefaultKey)
    }

    /// Inspect the active key-ring revision identifier, if published.
    #[must_use]
    pub fn revision(&self) -> Option<Uuid> {
        self.current
            .with(|slot| slot.as_ref().map(|snap| snap.revision))
    }
}

/// Storage-fenced in-memory key repository wired directly into `identity_store! { keys: ... }`.
#[derive(Clone)]
pub struct MemoryKeyStore {
    configuration: StorageConfiguration,
    slot: KeyRingSlot,
}

impl MemoryKeyStore {
    #[must_use]
    pub const fn new(configuration: StorageConfiguration, slot: KeyRingSlot) -> Self {
        Self {
            configuration,
            slot,
        }
    }

    #[must_use]
    pub const fn slot(&self) -> &KeyRingSlot {
        &self.slot
    }
}

impl StorageBound for MemoryKeyStore {
    fn belongs_to(&self, configuration: &StorageConfiguration) -> bool {
        self.configuration.same_configuration(configuration)
    }
}

/// Shared handle to untouched `effect_server_identity::store::components::KeyRepository` wired
/// directly into `identity_store! { keys: ... }` and read directly by `KeyRingSource::Sqlx`.
#[cfg(feature = "sqlx-turso")]
#[derive(Clone)]
pub struct SharedSqlxKeyRepository(Arc<KeyRepository>);

#[cfg(feature = "sqlx-turso")]
impl SharedSqlxKeyRepository {
    #[must_use]
    pub fn new(repository: KeyRepository) -> Self {
        Self(Arc::new(repository))
    }

    #[must_use]
    pub fn repository(&self) -> &KeyRepository {
        &self.0
    }
}

#[cfg(feature = "sqlx-turso")]
impl StorageBound for SharedSqlxKeyRepository {
    fn belongs_to(&self, configuration: &StorageConfiguration) -> bool {
        self.0.belongs_to(configuration)
    }
}

/// Unified key-ring source retained in `identity! { key_ring: ... }` and shared by
/// `RotatingTicketFormat` and `RotatingTokenProvider`.
///
/// In `sqlx-turso` mode, reads directly from `KeyRepository::snapshot()` (zero shadow `KeyRingSlot`
/// duplication), falling back to the initial validated bootstrap snapshot only before the first
/// acknowledged SQL `persist`/`reload`.
#[derive(Clone)]
pub enum KeyRingSource {
    Memory(KeyRingSlot),
    #[cfg(feature = "sqlx-turso")]
    Sqlx {
        bootstrap: SharedKeyRing,
        repo: SharedSqlxKeyRepository,
    },
}

impl KeyRingSource {
    #[must_use]
    pub const fn from_memory(slot: KeyRingSlot) -> Self {
        Self::Memory(slot)
    }

    /// Build a SQLx-backed key-ring source with an initial validated bootstrap snapshot before
    /// the first SQL persist/reload.
    ///
    /// # Errors
    /// Returns `IdentityError::Configuration` on invalid initial XML.
    #[cfg(feature = "sqlx-turso")]
    pub fn from_sqlx(
        initial_xml: &str,
        bootstrap_revision: Uuid,
        repo: SharedSqlxKeyRepository,
    ) -> Result<Self, IdentityError> {
        let ring = DataProtectionKeyRing::parse_xml(initial_xml)
            .map_err(|_| IdentityError::Configuration("invalid data protection keyring xml"))?;
        Ok(Self::Sqlx {
            bootstrap: SharedKeyRing {
                ring: Arc::new(ring),
                revision: bootstrap_revision,
            },
            repo,
        })
    }

    /// Snapshot the latest active key-ring generation without holding any lock across `.await`.
    ///
    /// # Errors
    /// Returns `DataProtectionError::NoDefaultKey` if no key ring is available.
    pub fn snapshot(&self) -> Result<ActiveKeyRingSnapshot, DataProtectionError> {
        match self {
            Self::Memory(slot) => slot.snapshot().map(ActiveKeyRingSnapshot::Shared),
            #[cfg(feature = "sqlx-turso")]
            Self::Sqlx { bootstrap, repo } => Ok(repo.repository().snapshot().map_or_else(
                |_| ActiveKeyRingSnapshot::Shared(bootstrap.clone()),
                ActiveKeyRingSnapshot::Sqlx,
            )),
        }
    }

    #[must_use]
    pub fn revision(&self) -> Option<Uuid> {
        match self {
            Self::Memory(slot) => slot.revision(),
            #[cfg(feature = "sqlx-turso")]
            Self::Sqlx { bootstrap, repo } => repo
                .repository()
                .snapshot()
                .ok()
                .map(|snap| snap.revision())
                .or(Some(bootstrap.revision)),
        }
    }
}

/// Rotating native `AuthenticationTicketFormat` delegating 100% to untouched
/// `DataProtectionTicketFormat` over the latest acknowledged `ActiveKeyRingSnapshot`.
#[derive(Clone)]
pub struct RotatingTicketFormat {
    source: KeyRingSource,
    purposes: Vec<String>,
    lifespan: Duration,
    utc_now: fn() -> OffsetDateTime,
}

impl RotatingTicketFormat {
    #[must_use]
    pub fn new(
        source: KeyRingSource,
        scheme: &str,
        lifespan: Duration,
        utc_now: fn() -> OffsetDateTime,
    ) -> Self {
        Self {
            source,
            purposes: default_ticket_purposes(scheme),
            lifespan,
            utc_now,
        }
    }

    fn format_for(
        &self,
        snap: ActiveKeyRingSnapshot,
    ) -> DataProtectionTicketFormat<ActiveKeyRingSnapshot> {
        DataProtectionTicketFormat::with_options(
            snap,
            TicketDataFormatOptions::new()
                .with_purposes(self.purposes.clone())
                .with_ticket_lifespan(self.lifespan)
                .with_utc_now(self.utc_now),
        )
    }
}

impl AuthenticationTicketFormat for RotatingTicketFormat {
    fn validate_configuration(&self) -> Result<(), TicketError> {
        let snap = self
            .source
            .snapshot()
            .map_err(|_| TicketError::Unavailable)?;
        self.format_for(snap).validate_configuration()
    }

    async fn protect(&self, ticket: &AuthenticationTicket) -> Result<String, TicketError> {
        let snap = self
            .source
            .snapshot()
            .map_err(|_| TicketError::Unavailable)?;
        self.format_for(snap).protect(ticket).await
    }

    async fn unprotect(
        &self,
        protected_text: &str,
    ) -> Result<Option<AuthenticationTicket>, TicketError> {
        let snap = self
            .source
            .snapshot()
            .map_err(|_| TicketError::Unavailable)?;
        self.format_for(snap).unprotect(protected_text).await
    }
}

/// Rotating native `UserTokenProvider<IdentityUser>` + `BearerIssuance` delegating 100% to
/// untouched `DataProtectorTokenProvider` over the latest acknowledged `ActiveKeyRingSnapshot`.
#[derive(Clone)]
pub struct RotatingTokenProvider {
    source: KeyRingSource,
    options: DataProtectionTokenProviderOptions,
    utc_now: fn() -> OffsetDateTime,
    access_lifetime: NonZeroU64,
}

impl RotatingTokenProvider {
    /// Construct a rotating token provider with an explicit validated purpose name.
    ///
    /// # Errors
    /// Returns `IdentityError::Configuration` if `purpose_name` is rejected by `TokenProviderName::parse`.
    pub fn new(
        source: KeyRingSource,
        purpose_name: String,
        access_lifetime: NonZeroU64,
        utc_now: fn() -> OffsetDateTime,
    ) -> Result<Self, IdentityError> {
        let options = DataProtectionTokenProviderOptions {
            name: TokenProviderName::parse(purpose_name)
                .map_err(|_| IdentityError::Configuration("token provider purpose name"))?,
            ..DataProtectionTokenProviderOptions::default()
        };
        Ok(Self {
            source,
            options,
            utc_now,
            access_lifetime,
        })
    }

    fn provider_for(
        &self,
        snap: ActiveKeyRingSnapshot,
    ) -> DataProtectorTokenProvider<ActiveKeyRingSnapshot> {
        DataProtectorTokenProvider::with_utc_now(snap, self.options.clone(), self.utc_now)
    }
}

impl BearerIssuance for RotatingTokenProvider {
    fn access_lifetime_seconds(&self) -> NonZeroU64 {
        self.access_lifetime
    }
}

impl UserTokenProvider<IdentityUser> for RotatingTokenProvider {
    fn validate_configuration(&self) -> Result<(), TokenProviderError> {
        let snap = self
            .source
            .snapshot()
            .map_err(|_| TokenProviderError::Unavailable)?;
        self.provider_for(snap).validate_configuration()
    }

    async fn generate(
        &self,
        purpose: &str,
        user: &IdentityUser,
    ) -> Result<String, TokenProviderError> {
        let snap = self
            .source
            .snapshot()
            .map_err(|_| TokenProviderError::Unavailable)?;
        self.provider_for(snap).generate(purpose, user).await
    }

    async fn validate(
        &self,
        purpose: &str,
        token: &str,
        user: &IdentityUser,
    ) -> Result<bool, TokenProviderError> {
        let snap = self
            .source
            .snapshot()
            .map_err(|_| TokenProviderError::Unavailable)?;
        self.provider_for(snap).validate(purpose, token, user).await
    }

    async fn can_generate_two_factor_token(
        &self,
        user: &IdentityUser,
    ) -> Result<bool, TokenProviderError> {
        let snap = self
            .source
            .snapshot()
            .map_err(|_| TokenProviderError::Unavailable)?;
        self.provider_for(snap)
            .can_generate_two_factor_token(user)
            .await
    }
}

/// Normalize optional `X-CSRF-Token` alias into `X-Identity-CSRF` strictly when `X-Identity-CSRF`
/// is absent and `X-CSRF-Token` appears exactly once; conflicting or duplicate headers fail 403.
///
/// Borrows `headers` via `Cow::Borrowed` whenever no alias normalization is required (zero clone).
fn normalize_csrf_headers(
    headers: &http::HeaderMap,
) -> Result<Cow<'_, http::HeaderMap>, http::StatusCode> {
    let native_count = headers.get_all("x-identity-csrf").iter().count();
    let alias_count = headers.get_all("x-csrf-token").iter().count();
    if native_count > 1 || alias_count > 1 || (native_count > 0 && alias_count > 0) {
        return Err(http::StatusCode::FORBIDDEN);
    }
    if native_count == 0 && alias_count == 1 {
        let mut cloned = headers.clone();
        if let Some(val) = headers.get("x-csrf-token").cloned() {
            cloned.insert(http::HeaderName::from_static("x-identity-csrf"), val);
        }
        return Ok(Cow::Owned(cloned));
    }
    Ok(Cow::Borrowed(headers))
}

/// Wrapper over untouched `BrowserSecurityPolicy<B>` accepting native and `X-CSRF-Token` headers
/// and applying the consumer's explicitly configured cookie `Path` attribute via `cookie::Cookie`.
///
/// Preserves strict origin, context-cookie, SHA-256 session-binding, and constant-time token
/// verification while accepting either `X-Identity-CSRF` or a single non-conflicting `X-CSRF-Token`.
pub struct BridgeBrowserSecurity<B> {
    inner: BrowserSecurityPolicy<B>,
    cookie_path: String,
}

impl<B: BrowserContextStore> BrowserRequestSecurity for BridgeBrowserSecurity<B> {
    fn auth_cookie_name(&self) -> &str {
        self.inner.auth_cookie_name()
    }

    async fn issue(&self, headers: &http::HeaderMap) -> axum::response::Response {
        let mut resp = self.inner.issue(headers).await;
        if let Some(raw) = resp
            .headers()
            .get(http::header::SET_COOKIE)
            .and_then(|v| v.to_str().ok())
            && let Ok(mut parsed) = cookie::Cookie::parse(raw.to_owned())
        {
            parsed.set_path(self.cookie_path.clone());
            if let Ok(rewritten) = parsed.to_string().parse::<http::HeaderValue>() {
                resp.headers_mut()
                    .insert(http::header::SET_COOKIE, rewritten);
            }
        }
        resp
    }

    async fn authorize(&self, headers: &http::HeaderMap) -> Result<(), http::StatusCode> {
        let normalized = normalize_csrf_headers(headers)?;
        self.inner.authorize(normalized.as_ref()).await
    }

    async fn pending_binding(&self, headers: &http::HeaderMap) -> Result<String, http::StatusCode> {
        let normalized = normalize_csrf_headers(headers)?;
        self.inner.pending_binding(normalized.as_ref()).await
    }

    async fn retain_pending(
        &self,
        headers: &http::HeaderMap,
        value: AuthTokenValue,
    ) -> Result<(), http::StatusCode> {
        let normalized = normalize_csrf_headers(headers)?;
        self.inner.retain_pending(normalized.as_ref(), value).await
    }

    async fn take_pending(
        &self,
        headers: &http::HeaderMap,
    ) -> Result<Option<(String, AuthTokenValue)>, http::StatusCode> {
        let normalized = normalize_csrf_headers(headers)?;
        self.inner.take_pending(normalized.as_ref()).await
    }

    async fn invalidate(&self, headers: &http::HeaderMap) -> Result<(), http::StatusCode> {
        let normalized = normalize_csrf_headers(headers)?;
        self.inner.invalidate(normalized.as_ref()).await
    }
}

/// Storage-fenced browser policy factory constructing `BridgeBrowserSecurity<B>` per invocation,
/// or explicitly disabled when `POL_BROWSER_CSRF` is not enabled by the consumer.
pub enum BridgeBrowserPolicy {
    Disabled,
    Enabled {
        configuration: StorageConfiguration,
        origins: Vec<String>,
        cookie: String,
        cookie_path: String,
    },
}

impl BridgeBrowserPolicy {
    /// Explicit disabled browser CSRF policy (never fabricates a default origin).
    #[must_use]
    pub const fn disabled() -> Self {
        Self::Disabled
    }

    /// Validate exact trusted origins, cookie name, and explicit consumer cookie path.
    ///
    /// # Errors
    /// Returns `IdentityError::Policy` on invalid origin, cookie name, or cookie path.
    pub fn new<B: NativeBackend + BrowserContextStore>(
        backend: &B,
        origins: Vec<String>,
        cookie: String,
        cookie_path: String,
    ) -> Result<Self, IdentityError> {
        if cookie_path.is_empty()
            || !cookie_path.starts_with('/')
            || cookie_path
                .bytes()
                .any(|b| b.is_ascii_control() || b.is_ascii_whitespace() || b == b';')
        {
            return Err(IdentityError::Policy(http::StatusCode::BAD_REQUEST));
        }
        BrowserSecurityPolicy::new(origins.clone(), backend.clone(), cookie.clone())
            .map_err(IdentityError::Policy)?;
        Ok(Self::Enabled {
            configuration: backend.configuration(),
            origins,
            cookie,
            cookie_path,
        })
    }
}

impl<B: NativeBackend + BrowserContextStore> BrowserComponents<B> for BridgeBrowserPolicy {
    type Browser = BridgeBrowserSecurity<B>;

    fn bind_browser(
        &self,
        backend: B,
        clock: IdentityClock,
    ) -> Result<Self::Browser, IdentityError> {
        let Self::Enabled {
            configuration,
            origins,
            cookie,
            cookie_path,
        } = self
        else {
            return Err(IdentityError::MissingPolicy("browser"));
        };
        if !configuration.same_configuration(&backend.configuration()) {
            return Err(IdentityError::WrongConfiguration);
        }
        let inner = BrowserSecurityPolicy::new(origins.clone(), backend, cookie.clone())
            .map_err(IdentityError::Policy)?
            .with_utc_now(clock.callable());
        Ok(BridgeBrowserSecurity {
            inner,
            cookie_path: cookie_path.clone(),
        })
    }
}

/// Passkey policy wrapper supporting both explicitly configured `StaticPasskeyPolicy` (when
/// `POL_PASSKEYS` is enabled) and an explicitly disabled policy (zero fabricated RP defaults).
#[derive(Clone, Debug)]
pub struct BridgePasskeyPolicy(Option<StaticPasskeyPolicy>);

impl BridgePasskeyPolicy {
    /// Explicit disabled passkey policy when `POL_PASSKEYS` is not selected.
    #[must_use]
    pub const fn disabled() -> Self {
        Self(None)
    }

    /// Validate explicit relying-party ID, display name, and origin via `StaticPasskeyPolicy::new`.
    ///
    /// # Errors
    /// Returns `IdentityError::Configuration` if the relying-party settings or origin are invalid.
    pub fn enabled(rp_id: String, rp_name: String, origin: String) -> Result<Self, IdentityError> {
        let policy = StaticPasskeyPolicy::new(
            rp_id,
            rp_name,
            vec![origin],
            PasskeyUserVerificationRequirement::Preferred,
        )
        .map_err(|_| IdentityError::Configuration("passkey policy"))?;
        Ok(Self(Some(policy)))
    }
}

impl PasskeyPolicy for BridgePasskeyPolicy {
    fn resolve(&self, origin: Option<&str>) -> Result<PasskeyOptionsRequest, PasskeyPolicyError> {
        self.0.as_ref().ok_or(PasskeyPolicyError)?.resolve(origin)
    }
}

/// Named-account native sign-in admission policy (never waives password/factor verification).
#[derive(Debug)]
pub struct NamedAccountSignInPolicy;

impl SignInPolicy for NamedAccountSignInPolicy {
    fn allows(&self, user: &IdentityUser) -> Result<bool, IdentityResult> {
        Ok(user.user_name().is_some())
    }
}

/// Structured external evidence submitted to `BridgeExternalVerifier`.
#[derive(Clone, Debug)]
pub struct BridgeExternalEvidence {
    pub provider: String,
    pub provider_key: String,
    pub display_name: String,
    pub proof_secret: String,
}

/// Application-owned external identity verifier requiring exact constant-time proof matching
/// the configured shared secret; empty or invalid proofs return `Ok(None)` (never mint grants).
pub struct BridgeExternalVerifier {
    expected_secret: zeroize::Zeroizing<Vec<u8>>,
}

impl BridgeExternalVerifier {
    #[must_use]
    pub fn new(secret: Vec<u8>) -> Self {
        Self {
            expected_secret: zeroize::Zeroizing::new(secret),
        }
    }
}

impl ExternalIdentityVerifier<BridgeExternalEvidence> for BridgeExternalVerifier {
    #[allow(clippy::unused_async_trait_impl)]
    async fn verify(
        &self,
        evidence: &BridgeExternalEvidence,
    ) -> Result<Option<ExternalLoginInfo>, IdentityResult> {
        if self.expected_secret.is_empty() {
            return Ok(None);
        }
        let got = evidence.proof_secret.as_bytes();
        if got.len() != self.expected_secret.len() {
            return Ok(None);
        }
        let mut diff = 0u8;
        for (a, b) in got.iter().zip(self.expected_secret.iter()) {
            diff |= a ^ b;
        }
        if diff != 0 {
            return Ok(None);
        }
        let Ok(provider) = LoginProvider::parse(&evidence.provider) else {
            return Ok(None);
        };
        let Ok(provider_key) = ProviderKey::parse(&evidence.provider_key) else {
            return Ok(None);
        };
        let display = if evidence.display_name.is_empty() {
            None
        } else {
            Some(evidence.display_name.clone())
        };
        let Ok(claim_type) = ClaimType::parse(DEFAULT_USER_ID_CLAIM_TYPE) else {
            return Ok(None);
        };
        let Ok(claim_val) = ClaimValue::parse(&evidence.provider_key) else {
            return Ok(None);
        };
        let mut identity = ClaimsIdentity::new(
            evidence.provider.clone(),
            DEFAULT_USER_NAME_CLAIM_TYPE,
            DEFAULT_ROLE_CLAIM_TYPE,
        );
        identity.add_claim(IdentityClaim::new(claim_type, claim_val));
        let principal = ClaimsPrincipal::new(identity);
        let login = UserLoginInfo::new(provider, provider_key, display);
        Ok(Some(ExternalLoginInfo::new(
            principal,
            login,
            Vec::new(),
            ExternalAuthenticationProperties::new(),
        )))
    }
}
