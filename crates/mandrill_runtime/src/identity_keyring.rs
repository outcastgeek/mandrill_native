//! Durable `KeyRepository` / `DataProtectionKeyRing`, `ProtectedUserStore`, rotating
//! ticket/token providers, passkey/external policies, and full `MandrillNativeComponents`.

use crate::abi::{MandrillIdentityKeyringStatus, MandrillStatus};
use crate::event_ring::StackFmt;
use crate::ffi::RegionalMap;
use crate::identity_config::{
    base64_std_encode, base64_url_decode, base64_url_encode, map_record_error, push_str,
    redact_opaque_id, take_str,
};
use crate::runtime::MandrillRuntimeEnv;
use crate::sql_telemetry::mandrill_status_code_str;
use core::fmt::Write as _;
use effect::memory::{MetadataLock, RegionAllocator};
use effect::{Effect, LogLevel, effect_try_future, memory_write};
use effect_tracing::SinkFieldValue;
use effect_server_identity::authority::IdentityClock;
use effect_server_identity::capabilities::{NativeBackend, StorageBound, StorageConfiguration};
use effect_server_identity::components::{
    BearerIssuance, BrowserComponents, PreparedIdentityCrypto, PreparedPasswordWork,
    ProtectedUserStore, UserStoreSelection,
};
use effect_server_identity::definition::IdentityComponents;
use effect_server_identity::native::identity::axum::browser::BrowserSecurityPolicy;
use effect_server_identity::native::identity::external::{
    ExternalAuthenticationProperties, ExternalAuthenticationResult,
    ExternalAuthenticationSchemeProvider, ExternalIdentityVerifier, ExternalLoginChallenge,
    ExternalLoginInfo, VerifiedExternalIdentity,
};
use effect_server_identity::native::identity::manager::{
    ExternalLoginSignInManager, PasskeySignInManager, PasswordSignInManager, RoleClaimManager,
    RoleLifecycleManager, RoleQueryableManager, SignInService,
    TwoFactorAuthenticatorSignInManager, TwoFactorRecoveryCodeSignInManager,
    TwoFactorTokenSignInManager,
};
use effect_server_identity::native::identity::models::{
    AuthTokenValue, ClaimType, ClaimValue, EmailAddress, IdentityClaim, IdentityRole, IdentityUser,
    LoginProvider, ProviderKey, RoleId, UserId, UserLoginInfo, UserName,
};
use effect_server_identity::native::identity::options::TokenOptions;
use effect_server_identity::native::identity::passkeys::{
    PasskeyAssertionResponse, PasskeyOptionsRequest, PasskeyPolicy, PasskeyPolicyError,
    PasskeyUserVerificationRequirement, StaticPasskeyPolicy,
};
use effect_server_identity::native::identity::password::{OsRandomBytes, RandomBytes};
use effect_server_identity::native::identity::principal::{
    ClaimsIdentity, ClaimsPrincipal, DEFAULT_EMAIL_CLAIM_TYPE, DEFAULT_ROLE_CLAIM_TYPE,
    DEFAULT_USER_ID_CLAIM_TYPE, DEFAULT_USER_NAME_CLAIM_TYPE,
};
use effect_server_identity::native::identity::protection::{
    DataProtectionLookupProtector, DataProtectionLookupProtectorKeyRing,
    DefaultPersonalDataProtector, ProtectedPersonalDataStore,
};
use effect_server_identity::native::identity::store::{
    PasskeyChallengeStore, QueryableRoleStore, RoleClaimStore, RolePage,
    UserAuthenticationTokenStore, UserAuthenticatorKeyStore, UserEmailStore, UserLockoutStore,
    UserLoginStore, UserPasskeyStore, UserPhoneNumberStore, UserTwoFactorRecoveryCodeStore,
    UserTwoFactorStore,
};
use effect_server_identity::native::identity::ticket::{
    AuthenticationTicket, AuthenticationTicketFormat, DataProtectionTicketFormat,
    TicketDataFormatOptions, TicketError, default_ticket_purposes,
};
use effect_server_identity::native::identity::tokens::data_protection::{
    Aes256CbcHmacSha256, DataProtectionError, DataProtectionKey, DataProtectionKeyRingSource,
    DataProtectorTokenProvider, build_aad, parse_header, write_header,
};
use effect_server_identity::native::identity::tokens::{
    DefaultTokenProviderRegistry, TokenProviderError, TokenProviderName, UserTokenProvider,
    UserTokenProviderRegistry,
};
use effect_server_identity::native::identity::{
    IdentityResult, PendingAuthentication, SignInSession,
};
use effect_server_identity::native::time::format_description::well_known::Rfc3339;
use effect_server_identity::native::time::{Duration, OffsetDateTime};
use effect_server_identity::presets::{
    CombinedNativeComponents, CombinedNativeManager, NativeIdentityOptions, PurposeProtector,
    StandardUserManager, constant_time_eq, scrub_bytes,
};
use effect_server_identity::store::components::{KeyDocument, KeyRepository, KeyRingSnapshot};
use effect_server_identity::store::records::{RecordCodec, RecordError, RecordPolicy};
use effect_server_identity::{IdentityError, SqlxIdentityStore};
use std::num::{NonZeroU16, NonZeroU64, NonZeroUsize};
use std::sync::Arc;
use std::time::{Duration as StdDuration, Instant};

const KEYRING_OWNER: &str = "mandrill.keyring.v1";
const KEYRING_DOC_ID: &str = "11111111-1111-4111-8111-111111111111";
const KEYRING_PROTECT_PURPOSE: &[&str] = &["mandrill.keyring.protect.v1"];
const EXTERNAL_ASSERTION_PURPOSE: &str = "mandrill.external.assertion.v1";
const EXTERNAL_ASSERTION_MAGIC: &[u8; 4] = b"MEXT";
const MAX_EXTERNAL_ASSERTION_TTL_SECS: i64 = 3600;
const EXTERNAL_CLOCK_SKEW_SECS: i64 = 60;
const KEYRING_LIFETIME_DAYS: i64 = 3650;
const KEYRING_MAX_DOC_BYTES: usize = 65_536;

/// Concrete `PersonalDataStorageProtector` composed over an acknowledged `KeyRingSnapshot`.
pub type MandrillPersonalDataProtector = DefaultPersonalDataProtector<
    DataProtectionLookupProtectorKeyRing<KeyRingSnapshot>,
    DataProtectionLookupProtector<KeyRingSnapshot>,
>;

/// Concrete `ProtectedPersonalDataStore` produced by `ProtectedUserStore::bind`.
pub type MandrillProtectedStore = ProtectedPersonalDataStore<
    SqlxIdentityStore,
    effect_server_identity::components::Retained<MandrillPersonalDataProtector>,
>;

/// Shared handle to `KeyRepository` satisfying `StorageBound` for `identity_store! { keys: ... }`.
#[derive(Clone)]
pub struct SharedKeyRepository(Arc<KeyRepository>);

impl SharedKeyRepository {
    #[must_use]
    pub fn new(repo: KeyRepository) -> Self {
        Self(Arc::new(repo))
    }

    #[must_use]
    pub fn repo(&self) -> &KeyRepository {
        &self.0
    }
}

impl StorageBound for SharedKeyRepository {
    fn belongs_to(&self, configuration: &StorageConfiguration) -> bool {
        self.0.belongs_to(configuration)
    }
}

/// Live `DataProtectionKeyRingSource` reading directly from `KeyRepository::snapshot()`.
#[derive(Clone)]
pub struct KeyRingSource {
    repo: SharedKeyRepository,
}

impl KeyRingSource {
    #[must_use]
    pub const fn new(repo: SharedKeyRepository) -> Self {
        Self { repo }
    }

    pub fn snapshot(&self) -> Result<KeyRingSnapshot, DataProtectionError> {
        self.repo.repo().snapshot()
    }
}

/// Build the `ProtectedUserStore`-backed encrypted personal-data store wired to `snapshot`.
#[must_use]
pub fn bind_protected_user_store(
    backend: SqlxIdentityStore,
    snapshot: KeyRingSnapshot,
) -> MandrillProtectedStore {
    let key_ring = DataProtectionLookupProtectorKeyRing::new(snapshot.clone());
    let lookup = DataProtectionLookupProtector::new(snapshot);
    let protector = DefaultPersonalDataProtector::new(key_ring, lookup);
    let selection = ProtectedUserStore::new(protector);
    selection.bind(backend)
}

/// Rotating native `AuthenticationTicketFormat` delegating to `DataProtectionTicketFormat`.
#[derive(Clone)]
pub struct RotatingTicketFormat {
    source: KeyRingSource,
    purposes: Vec<String>,
    lifespan: StdDuration,
    utc_now: fn() -> OffsetDateTime,
}

impl RotatingTicketFormat {
    #[must_use]
    pub fn new(
        source: KeyRingSource,
        scheme: &str,
        lifespan: StdDuration,
        utc_now: fn() -> OffsetDateTime,
    ) -> Self {
        Self {
            source,
            purposes: default_ticket_purposes(scheme),
            lifespan,
            utc_now,
        }
    }

    fn format_for(&self, snap: KeyRingSnapshot) -> DataProtectionTicketFormat<KeyRingSnapshot> {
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
        let snap = self.source.snapshot().map_err(|_| TicketError::Unavailable)?;
        self.format_for(snap).validate_configuration()
    }

    async fn protect(&self, ticket: &AuthenticationTicket) -> Result<String, TicketError> {
        let snap = self.source.snapshot().map_err(|_| TicketError::Unavailable)?;
        self.format_for(snap).protect(ticket).await
    }

    async fn unprotect(
        &self,
        protected_text: &str,
    ) -> Result<Option<AuthenticationTicket>, TicketError> {
        let snap = self.source.snapshot().map_err(|_| TicketError::Unavailable)?;
        self.format_for(snap).unprotect(protected_text).await
    }
}

/// Rotating `UserTokenProvider<IdentityUser>` + `UserTokenProviderRegistry<IdentityUser>` +
/// `BearerIssuance` delegating to `DataProtectorTokenProvider` and `DefaultTokenProviderRegistry`
/// over the latest acknowledged `KeyRingSnapshot`.
#[derive(Clone)]
pub struct RotatingTokenProvider {
    source: KeyRingSource,
    token_options: TokenOptions,
    utc_now: fn() -> OffsetDateTime,
    access_lifetime: NonZeroU64,
}

impl RotatingTokenProvider {
    #[must_use]
    pub const fn new(
        source: KeyRingSource,
        token_options: TokenOptions,
        access_lifetime: NonZeroU64,
        utc_now: fn() -> OffsetDateTime,
    ) -> Self {
        Self {
            source,
            token_options,
            utc_now,
            access_lifetime,
        }
    }

    fn provider_for(&self, snap: KeyRingSnapshot) -> DataProtectorTokenProvider<KeyRingSnapshot> {
        DataProtectorTokenProvider::with_utc_now(
            snap,
            self.token_options.data_protection.clone(),
            self.utc_now,
        )
    }

    fn registry_for(
        &self,
        snap: KeyRingSnapshot,
    ) -> DefaultTokenProviderRegistry<KeyRingSnapshot> {
        DefaultTokenProviderRegistry::with_default_token_providers(snap, &self.token_options)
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

impl UserTokenProviderRegistry<IdentityUser> for RotatingTokenProvider {
    async fn generate(
        &self,
        provider_name: &TokenProviderName,
        purpose: &str,
        user: &IdentityUser,
    ) -> Result<String, TokenProviderError> {
        let snap = self
            .source
            .snapshot()
            .map_err(|_| TokenProviderError::Unavailable)?;
        self.registry_for(snap)
            .generate(provider_name, purpose, user)
            .await
    }

    async fn validate(
        &self,
        provider_name: &TokenProviderName,
        purpose: &str,
        token: &str,
        user: &IdentityUser,
    ) -> Result<bool, TokenProviderError> {
        let snap = self
            .source
            .snapshot()
            .map_err(|_| TokenProviderError::Unavailable)?;
        self.registry_for(snap)
            .validate(provider_name, purpose, token, user)
            .await
    }

    async fn can_generate_two_factor_token(
        &self,
        provider_name: &TokenProviderName,
        user: &IdentityUser,
    ) -> Result<bool, TokenProviderError> {
        let snap = self
            .source
            .snapshot()
            .map_err(|_| TokenProviderError::Unavailable)?;
        self.registry_for(snap)
            .can_generate_two_factor_token(provider_name, user)
            .await
    }
}

// ---------------------------------------------------------------------------
// Configurable Passkey Policy, Signed External Verifier, Browser Policy, & Codecs
// ---------------------------------------------------------------------------

/// Configurable `WebAuthn` relying-party policy backed by `StaticPasskeyPolicy`.
/// Fails closed until explicitly configured via `configure(...)`.
#[derive(Clone)]
pub struct MandrillPasskeyPolicy {
    inner: Arc<MetadataLock<Option<StaticPasskeyPolicy>>>,
}

impl MandrillPasskeyPolicy {
    #[must_use]
    pub fn unconfigured() -> Self {
        Self {
            inner: Arc::new(MetadataLock::new(None)),
        }
    }

    pub fn configure(
        &self,
        rp_id: &str,
        rp_name: &str,
        origins: Vec<String>,
        user_verification: PasskeyUserVerificationRequirement,
    ) -> Result<(), IdentityError> {
        let policy = StaticPasskeyPolicy::new(rp_id, rp_name, origins, user_verification)
            .map_err(|_| IdentityError::Configuration("invalid passkey relying-party policy"))?;
        self.inner.with(|slot| *slot = Some(policy));
        Ok(())
    }

    pub fn clear(&self) {
        self.inner.with(|slot| *slot = None);
    }
}

impl PasskeyPolicy for MandrillPasskeyPolicy {
    fn resolve(&self, origin: Option<&str>) -> Result<PasskeyOptionsRequest, PasskeyPolicyError> {
        self.inner.with(|slot| {
            slot.as_ref()
                .map_or(Err(PasskeyPolicyError), |policy| policy.resolve(origin))
        })
    }
}

/// Verified external login evidence forwarded from C-ABI into `workflows::verify_external`.
#[derive(Clone, Debug)]
pub struct MandrillExternalEvidence {
    pub provider: String,
    pub assertion: String,
    pub expected_key: Option<String>,
    pub expected_email: Option<String>,
}

/// Decoded cryptographically signed external assertion payload.
struct VerifiedAssertionPayload {
    provider_key: String,
    email: String,
    issued_unix: i64,
    expires_unix: i64,
}

fn encode_external_assertion(
    provider_key: &str,
    email: &str,
    issued_unix: i64,
    expires_unix: i64,
) -> Vec<u8> {
    let mut out = Vec::with_capacity(64);
    out.extend_from_slice(EXTERNAL_ASSERTION_MAGIC);
    push_str(&mut out, provider_key);
    push_str(&mut out, email);
    out.extend_from_slice(&issued_unix.to_le_bytes());
    out.extend_from_slice(&expires_unix.to_le_bytes());
    out
}

fn decode_external_assertion(bytes: &[u8]) -> Result<VerifiedAssertionPayload, MandrillStatus> {
    if bytes.get(..4) != Some(EXTERNAL_ASSERTION_MAGIC.as_slice()) {
        return Err(MandrillStatus::Unauthorized);
    }
    let mut pos = 4_usize;
    let provider_key = take_str(bytes, &mut pos)?;
    let email = take_str(bytes, &mut pos)?;
    let issued_sl = bytes
        .get(pos..pos + 8)
        .ok_or(MandrillStatus::Unauthorized)?;
    let issued_arr: [u8; 8] = issued_sl
        .try_into()
        .map_err(|_| MandrillStatus::Unauthorized)?;
    pos += 8;
    let expires_sl = bytes
        .get(pos..pos + 8)
        .ok_or(MandrillStatus::Unauthorized)?;
    let expires_arr: [u8; 8] = expires_sl
        .try_into()
        .map_err(|_| MandrillStatus::Unauthorized)?;
    pos += 8;
    if pos != bytes.len() {
        return Err(MandrillStatus::Unauthorized);
    }
    Ok(VerifiedAssertionPayload {
        provider_key,
        email,
        issued_unix: i64::from_le_bytes(issued_arr),
        expires_unix: i64::from_le_bytes(expires_arr),
    })
}

/// Explicit-allowlist external identity verifier requiring cryptographic `PurposeProtector`
/// assertion verification per configured provider. Fails closed when a provider is
/// unconfigured or signature/expiry/claim binding fails.
#[derive(Clone)]
pub struct MandrillExternalVerifier {
    providers: Arc<RegionalMap<String, Arc<PurposeProtector>>>,
}

impl MandrillExternalVerifier {
    #[must_use]
    pub fn empty() -> Self {
        Self {
            providers: Arc::new(RegionalMap::new()),
        }
    }

    pub fn configure_provider(
        &self,
        alloc: &RegionAllocator<'static>,
        capacity: usize,
        provider: &str,
        signing_key: &[u8],
    ) -> Result<(), MandrillStatus> {
        let parsed = LoginProvider::parse(provider.trim())
            .map_err(|_| MandrillStatus::InvalidConfig)?;
        let protector = PurposeProtector::from_raw_key(signing_key)
            .map_err(|_| MandrillStatus::InvalidConfig)?;
        let _ = self
            .providers
            .insert_in(
                alloc,
                capacity,
                parsed.as_str().to_owned(),
                Arc::new(protector),
                "external_providers",
            )
            .map_err(|(st, _)| st)?;
        Ok(())
    }

    pub fn sign_assertion(
        &self,
        provider: &str,
        provider_key: &str,
        email: &str,
        ttl_secs: i64,
    ) -> Result<String, MandrillStatus> {
        let parsed_provider =
            LoginProvider::parse(provider.trim()).map_err(|_| MandrillStatus::InvalidArg)?;
        let parsed_key =
            ProviderKey::parse(provider_key.trim()).map_err(|_| MandrillStatus::InvalidArg)?;
        let email_trimmed = email.trim();
        if !email_trimmed.is_empty() {
            let _ = EmailAddress::parse(email_trimmed).map_err(|_| MandrillStatus::InvalidArg)?;
        }
        if ttl_secs <= 0 || ttl_secs > MAX_EXTERNAL_ASSERTION_TTL_SECS {
            return Err(MandrillStatus::InvalidArg);
        }
        let protector = self
            .providers
            .get_with(&parsed_provider.as_str().to_owned(), Arc::clone)
            .ok_or(MandrillStatus::Forbidden)?;
        let now_unix = OffsetDateTime::now_utc().unix_timestamp();
        let expires_unix = now_unix.saturating_add(ttl_secs);
        let payload = encode_external_assertion(
            parsed_key.as_str(),
            email_trimmed,
            now_unix,
            expires_unix,
        );
        protector
            .protect(
                &[EXTERNAL_ASSERTION_PURPOSE, parsed_provider.as_str()],
                &payload,
            )
            .map_err(|_| MandrillStatus::InternalDefect)
    }

    pub fn clear(&self) {
        self.providers.clear_and_release();
    }

    fn verify_sync(&self, evidence: &MandrillExternalEvidence) -> Option<ExternalLoginInfo> {
        let provider = LoginProvider::parse(evidence.provider.trim()).ok()?;
        let protector = self
            .providers
            .get_with(&provider.as_str().to_owned(), Arc::clone)?;
        let assertion = evidence.assertion.trim();
        if assertion.is_empty() {
            return None;
        }
        let plain = protector
            .unprotect(&[EXTERNAL_ASSERTION_PURPOSE, provider.as_str()], assertion)
            .ok()?;
        let decoded = decode_external_assertion(&plain).ok()?;
        let now_unix = OffsetDateTime::now_utc().unix_timestamp();
        if now_unix > decoded.expires_unix
            || now_unix < decoded.issued_unix.saturating_sub(EXTERNAL_CLOCK_SKEW_SECS)
        {
            return None;
        }
        if let Some(ref exp_key) = evidence.expected_key
            && !constant_time_eq(exp_key.trim().as_bytes(), decoded.provider_key.as_bytes())
        {
            return None;
        }
        if let Some(ref exp_email) = evidence.expected_email
            && !exp_email.trim().is_empty()
            && !constant_time_eq(exp_email.trim().as_bytes(), decoded.email.as_bytes())
        {
            return None;
        }
        let provider_key = ProviderKey::parse(&decoded.provider_key).ok()?;
        let user_id_claim_type = ClaimType::parse(DEFAULT_USER_ID_CLAIM_TYPE).ok()?;
        let user_id_claim_val = ClaimValue::parse(provider_key.as_str()).ok()?;
        let mut identity = ClaimsIdentity::new(
            provider.as_str().to_owned(),
            DEFAULT_USER_NAME_CLAIM_TYPE,
            DEFAULT_ROLE_CLAIM_TYPE,
        );
        identity.add_claim(IdentityClaim::new(user_id_claim_type, user_id_claim_val));
        if !decoded.email.is_empty()
            && let (Ok(email_claim_type), Ok(email_claim_val)) = (
                ClaimType::parse(DEFAULT_EMAIL_CLAIM_TYPE),
                ClaimValue::parse(&decoded.email),
            )
        {
            identity.add_claim(IdentityClaim::new(email_claim_type, email_claim_val));
        }
        let principal = ClaimsPrincipal::new(identity);
        let display = Some(provider.as_str().to_owned());
        let login = UserLoginInfo::new(provider, provider_key, display);
        Some(ExternalLoginInfo::new(
            principal,
            login,
            Vec::new(),
            ExternalAuthenticationProperties::new(),
        ))
    }
}

impl ExternalIdentityVerifier<MandrillExternalEvidence> for MandrillExternalVerifier {
    fn verify(
        &self,
        evidence: &MandrillExternalEvidence,
    ) -> impl core::future::Future<Output = Result<Option<ExternalLoginInfo>, IdentityResult>> {
        core::future::ready(Ok(self.verify_sync(evidence)))
    }
}

/// Configurable server-backed browser security policy (`BrowserSelection` / `BrowserComponents`).
/// Fails closed (`MissingPolicy("browser")`) until trusted origins are explicitly configured.
#[derive(Clone)]
pub struct MandrillBrowserPolicy {
    configuration: StorageConfiguration,
    origins: Arc<MetadataLock<Option<Arc<[String]>>>>,
    cookie: String,
}

impl MandrillBrowserPolicy {
    #[must_use]
    pub const fn new(
        configuration: StorageConfiguration,
        origins: Arc<MetadataLock<Option<Arc<[String]>>>>,
        cookie: String,
    ) -> Self {
        Self {
            configuration,
            origins,
            cookie,
        }
    }
}

pub fn validate_browser_origins(
    backend: &SqlxIdentityStore,
    origins: Vec<String>,
    cookie: &str,
) -> Result<Vec<String>, IdentityError> {
    let _ = BrowserSecurityPolicy::new(origins.clone(), backend.clone(), cookie.to_owned())
        .map_err(IdentityError::Policy)?;
    Ok(origins)
}

impl BrowserComponents<SqlxIdentityStore> for MandrillBrowserPolicy {
    type Browser = BrowserSecurityPolicy<SqlxIdentityStore>;

    fn bind_browser(
        &self,
        backend: SqlxIdentityStore,
        clock: IdentityClock,
    ) -> Result<Self::Browser, IdentityError> {
        if !self
            .configuration
            .same_configuration(&backend.configuration())
        {
            return Err(IdentityError::WrongConfiguration);
        }
        let origins = self
            .origins
            .with(|o| o.as_ref().map(|s| s.to_vec()))
            .unwrap_or_default();
        if origins.is_empty() {
            return Err(IdentityError::MissingPolicy("browser"));
        }
        Ok(
            BrowserSecurityPolicy::new(origins, backend, self.cookie.clone())
                .map_err(IdentityError::Policy)?
                .with_utc_now(clock.callable()),
        )
    }
}

/// Durable user consent/preference document stored via `SqlRecordAdapter` (`RecordCategory::Consent`).
pub struct PreferenceDoc {
    pub payload_json: String,
}

/// Version-1 codec for `PreferenceDoc`.
pub struct PreferenceCodec;

impl RecordCodec<PreferenceDoc> for PreferenceCodec {
    fn version(&self) -> NonZeroU16 {
        NonZeroU16::MIN
    }

    fn encode(&self, value: &PreferenceDoc) -> Result<Vec<u8>, RecordError> {
        Ok(value.payload_json.as_bytes().to_vec())
    }

    fn decode(&self, version: NonZeroU16, bytes: &[u8]) -> Result<PreferenceDoc, RecordError> {
        if version != NonZeroU16::MIN {
            return Err(RecordError::Corrupt);
        }
        let payload_json = core::str::from_utf8(bytes)
            .map_err(|_| RecordError::Corrupt)?
            .to_owned();
        Ok(PreferenceDoc { payload_json })
    }
}

/// Durable delivery/notification acceptance payload stored via `RequestRepository`.
pub struct DurableRequestDoc {
    pub kind: String,
    pub payload_json: String,
}

/// Version-1 codec for `DurableRequestDoc`.
pub struct DurableRequestCodec;

impl RecordCodec<DurableRequestDoc> for DurableRequestCodec {
    fn version(&self) -> NonZeroU16 {
        NonZeroU16::MIN
    }

    fn encode(&self, value: &DurableRequestDoc) -> Result<Vec<u8>, RecordError> {
        let mut out = Vec::with_capacity(value.kind.len() + value.payload_json.len() + 8);
        push_str(&mut out, &value.kind);
        push_str(&mut out, &value.payload_json);
        Ok(out)
    }

    fn decode(&self, version: NonZeroU16, bytes: &[u8]) -> Result<DurableRequestDoc, RecordError> {
        if version != NonZeroU16::MIN {
            return Err(RecordError::Corrupt);
        }
        let mut pos = 0_usize;
        let kind = take_str(bytes, &mut pos).map_err(|_| RecordError::Corrupt)?;
        let payload_json = take_str(bytes, &mut pos).map_err(|_| RecordError::Corrupt)?;
        if pos != bytes.len() {
            return Err(RecordError::Corrupt);
        }
        Ok(DurableRequestDoc { kind, payload_json })
    }
}

/// Durable GDPR personal data export job document stored via `RequestRepository`.
pub struct PersonalDataJobDoc {
    pub export_json: String,
}

/// Version-1 codec for `PersonalDataJobDoc`.
pub struct PersonalDataJobCodec;

impl RecordCodec<PersonalDataJobDoc> for PersonalDataJobCodec {
    fn version(&self) -> NonZeroU16 {
        NonZeroU16::MIN
    }

    fn encode(&self, value: &PersonalDataJobDoc) -> Result<Vec<u8>, RecordError> {
        Ok(value.export_json.as_bytes().to_vec())
    }

    fn decode(&self, version: NonZeroU16, bytes: &[u8]) -> Result<PersonalDataJobDoc, RecordError> {
        if version != NonZeroU16::MIN {
            return Err(RecordError::Corrupt);
        }
        let export_json = core::str::from_utf8(bytes)
            .map_err(|_| RecordError::Corrupt)?
            .to_owned();
        Ok(PersonalDataJobDoc { export_json })
    }
}

// ---------------------------------------------------------------------------
// Full `MandrillNativeManager` + `MandrillNativeComponents` over `CombinedNativeComponents`
// ---------------------------------------------------------------------------

/// Optional Effect-native `OTel` context wired into `MandrillNativeComponents` / `MandrillNativeManager`.
pub struct IdentityComponentOtel {
    pub env: Arc<MandrillRuntimeEnv>,
}

/// Thin adapter around `CombinedNativeManager<B>` exposing ALL `identity_rs` sign-in traits
/// (2FA authenticator, 2FA recovery code, passkey, external login) alongside user & role managers.
pub struct MandrillNativeManager<B: NativeBackend> {
    pub inner: CombinedNativeManager<B>,
    otel: Option<IdentityComponentOtel>,
}

impl<B: NativeBackend> SignInService for MandrillNativeManager<B> {
    type UserManager = StandardUserManager<B>;

    fn user_manager(&self) -> &Self::UserManager {
        self.inner.sign_in.user_manager()
    }

    fn authentication_scheme(&self) -> &str {
        self.inner.sign_in.authentication_scheme()
    }
}

impl<B> PasswordSignInManager for MandrillNativeManager<B>
where
    B: NativeBackend
        + UserEmailStore
        + UserLockoutStore
        + UserTwoFactorStore
        + UserAuthenticatorKeyStore,
{
    async fn check_password_sign_in_session(
        &self,
        user: &IdentityUser,
        password: &str,
        is_persistent: bool,
        lockout_on_failure: bool,
    ) -> Result<SignInSession, IdentityResult> {
        let started = Instant::now();
        let res = self
            .inner
            .check_password_sign_in_session(user, password, is_persistent, lockout_on_failure)
            .await;
        if let Some(ref otel) = self.otel {
            let dur_ms = started.elapsed().as_secs_f64() * 1_000.0;
            let outcome = match &res {
                Ok(s) if s.completed().is_some() => "ok",
                Ok(s) if s.pending().is_some() => "pending_mfa",
                Ok(_) => "rejected",
                Err(_) => "error",
            };
            otel.env.otel_emit_borrowed(
                LogLevel::Debug,
                "effect_server_identity::components",
                "identity.crypto.argon2",
                &[
                    ("op", SinkFieldValue::Str("check_password_sign_in")),
                    ("outcome", SinkFieldValue::Str(outcome)),
                    ("dur_ms", SinkFieldValue::F64(dur_ms)),
                ],
            );
        }
        res
    }

    async fn password_sign_in_session_by_name(
        &self,
        user_name: &str,
        password: &str,
        is_persistent: bool,
        lockout_on_failure: bool,
    ) -> Result<SignInSession, IdentityResult> {
        let started = Instant::now();
        let res = self
            .inner
            .password_sign_in_session_by_name(
                user_name,
                password,
                is_persistent,
                lockout_on_failure,
            )
            .await;
        if let Some(ref otel) = self.otel {
            let dur_ms = started.elapsed().as_secs_f64() * 1_000.0;
            let outcome = match &res {
                Ok(s) if s.completed().is_some() => "ok",
                Ok(s) if s.pending().is_some() => "pending_mfa",
                Ok(_) => "rejected",
                Err(_) => "error",
            };
            otel.env.otel_emit_borrowed(
                LogLevel::Debug,
                "effect_server_identity::components",
                "identity.crypto.argon2",
                &[
                    ("op", SinkFieldValue::Str("password_sign_in")),
                    ("outcome", SinkFieldValue::Str(outcome)),
                    ("dur_ms", SinkFieldValue::F64(dur_ms)),
                ],
            );
        }
        res
    }
}

impl<B> TwoFactorAuthenticatorSignInManager for MandrillNativeManager<B>
where
    B: NativeBackend
        + UserEmailStore
        + UserLockoutStore
        + UserTwoFactorStore
        + UserAuthenticatorKeyStore
        + UserPhoneNumberStore,
{
    async fn two_factor_authenticator_sign_in_session(
        &self,
        pending: &PendingAuthentication,
        code: &str,
        is_persistent: bool,
    ) -> Result<SignInSession, IdentityResult> {
        self.inner
            .sign_in
            .two_factor_authenticator_sign_in_session(pending, code, is_persistent)
            .await
    }
}

impl<B> TwoFactorRecoveryCodeSignInManager for MandrillNativeManager<B>
where
    B: NativeBackend
        + UserEmailStore
        + UserLockoutStore
        + UserTwoFactorStore
        + UserAuthenticatorKeyStore
        + UserTwoFactorRecoveryCodeStore,
{
    async fn two_factor_recovery_code_sign_in_session(
        &self,
        pending: &PendingAuthentication,
        recovery_code: &str,
        is_persistent: bool,
    ) -> Result<SignInSession, IdentityResult> {
        self.inner
            .sign_in
            .two_factor_recovery_code_sign_in_session(pending, recovery_code, is_persistent)
            .await
    }
}

impl<B> TwoFactorTokenSignInManager for MandrillNativeManager<B>
where
    B: NativeBackend
        + UserEmailStore
        + UserLockoutStore
        + UserTwoFactorStore
        + UserAuthenticatorKeyStore
        + UserPhoneNumberStore,
{
    async fn two_factor_sign_in_session_from_registry<R>(
        &self,
        pending: &PendingAuthentication,
        registry: &R,
        provider_name: &TokenProviderName,
        code: &str,
        is_persistent: bool,
    ) -> Result<SignInSession, IdentityResult>
    where
        R: UserTokenProviderRegistry<IdentityUser>,
    {
        self.inner
            .sign_in
            .two_factor_sign_in_session_from_registry(
                pending,
                registry,
                provider_name,
                code,
                is_persistent,
            )
            .await
    }
}

impl<B> PasskeySignInManager for MandrillNativeManager<B>
where
    B: NativeBackend
        + UserEmailStore
        + UserLockoutStore
        + UserTwoFactorStore
        + UserAuthenticatorKeyStore
        + UserPasskeyStore
        + PasskeyChallengeStore,
{
    async fn passkey_sign_in(
        &self,
        response: &PasskeyAssertionResponse,
        policy: &dyn PasskeyPolicy,
    ) -> Result<SignInSession, IdentityResult> {
        self.inner.sign_in.passkey_sign_in(response, policy).await
    }
}

impl<B> ExternalLoginSignInManager for MandrillNativeManager<B>
where
    B: NativeBackend
        + UserEmailStore
        + UserLockoutStore
        + UserTwoFactorStore
        + UserAuthenticatorKeyStore
        + UserLoginStore
        + UserAuthenticationTokenStore,
{
    fn configure_external_authentication_properties(
        &self,
        provider: LoginProvider,
        redirect_uri: Option<String>,
        user_id: Option<&UserId>,
    ) -> ExternalLoginChallenge {
        self.inner
            .sign_in
            .configure_external_authentication_properties(provider, redirect_uri, user_id)
    }

    async fn get_external_login_info<P: ExternalAuthenticationSchemeProvider + ?Sized>(
        &self,
        authentication: &ExternalAuthenticationResult,
        schemes: &P,
        expected_xsrf: Option<&UserId>,
    ) -> Option<ExternalLoginInfo> {
        self.inner
            .sign_in
            .get_external_login_info(authentication, schemes, expected_xsrf)
            .await
    }

    async fn update_external_authentication_tokens(
        &self,
        info: &ExternalLoginInfo,
    ) -> IdentityResult {
        self.inner
            .sign_in
            .update_external_authentication_tokens(info)
            .await
    }

    async fn resume_external_pending<TP: UserTokenProvider<IdentityUser>>(
        &self,
        provider: &TP,
        token: &AuthTokenValue,
        binding: &str,
    ) -> Result<Option<PendingAuthentication>, IdentityResult> {
        self.inner
            .sign_in
            .resume_external_pending(provider, token, binding)
            .await
    }

    async fn external_login_sign_in_session(
        &self,
        evidence: &VerifiedExternalIdentity,
        is_persistent: bool,
    ) -> Result<SignInSession, IdentityResult> {
        self.inner
            .sign_in
            .external_login_sign_in_session(evidence, is_persistent)
            .await
    }
}

impl<B: NativeBackend> RoleLifecycleManager for MandrillNativeManager<B> {
    async fn create(&self, role_name: UserName) -> Result<IdentityRole, IdentityResult> {
        self.inner.roles.create(role_name).await
    }

    async fn update(&self, role: IdentityRole) -> Result<IdentityRole, IdentityResult> {
        self.inner.roles.update(role).await
    }

    async fn delete(&self, role: &IdentityRole) -> IdentityResult {
        self.inner.roles.delete(role).await
    }

    async fn role_exists(&self, role_name: UserName) -> Result<bool, IdentityResult> {
        self.inner.roles.role_exists(role_name).await
    }

    async fn find_by_id(&self, role_id: &RoleId) -> Result<Option<IdentityRole>, IdentityResult> {
        self.inner.roles.find_by_id(role_id).await
    }

    async fn find_by_name(
        &self,
        role_name: UserName,
    ) -> Result<Option<IdentityRole>, IdentityResult> {
        self.inner.roles.find_by_name(role_name).await
    }
}

impl<B: NativeBackend + QueryableRoleStore> RoleQueryableManager for MandrillNativeManager<B> {
    async fn roles_page(
        &self,
        after: Option<RoleId>,
        limit: NonZeroU16,
    ) -> Result<RolePage, IdentityResult> {
        self.inner.roles.roles_page(after, limit).await
    }
}

impl<B: NativeBackend + RoleClaimStore> RoleClaimManager for MandrillNativeManager<B> {
    async fn get_claims(&self, role: &IdentityRole) -> Result<Vec<IdentityClaim>, IdentityResult> {
        self.inner.roles.get_claims(role).await
    }

    async fn add_claim(&self, role: &IdentityRole, claim: IdentityClaim) -> IdentityResult {
        self.inner.roles.add_claim(role, claim).await
    }

    async fn remove_claim(&self, role: &IdentityRole, claim: &IdentityClaim) -> IdentityResult {
        self.inner.roles.remove_claim(role, claim).await
    }
}

/// Reusable `IdentityComponents` built strictly over `CombinedNativeComponents::with_prepared_crypto`.
pub struct MandrillNativeComponents {
    inner: CombinedNativeComponents,
    otel: Option<IdentityComponentOtel>,
}

impl MandrillNativeComponents {
    pub fn build(
        scheme: String,
        options: NativeIdentityOptions,
        pbkdf2_iterations: u32,
        crypto: Arc<PreparedIdentityCrypto>,
        otel: Option<IdentityComponentOtel>,
    ) -> Result<Self, IdentityError> {
        let combined = CombinedNativeComponents::standard(
            scheme,
            options,
            pbkdf2_iterations,
            NonZeroUsize::MIN,
        )?
        .with_prepared_crypto(crypto)?;
        Ok(Self {
            inner: combined,
            otel,
        })
    }
}

impl<B: NativeBackend, P: Send + Sync + 'static> IdentityComponents<B, P>
    for MandrillNativeComponents
{
    type Native = MandrillNativeManager<B>;

    fn construct(
        &self,
        backend: B,
        clock: IdentityClock,
        policies: Arc<P>,
    ) -> Result<Self::Native, IdentityError> {
        let inner = self.inner.construct(backend, clock, policies)?;
        Ok(MandrillNativeManager {
            inner,
            otel: self.otel.as_ref().map(|o| IdentityComponentOtel {
                env: Arc::clone(&o.env),
            }),
        })
    }

    fn reserve_password_work(&self) -> Result<Option<PreparedPasswordWork>, IdentityError> {
        <CombinedNativeComponents as IdentityComponents<B, P>>::reserve_password_work(&self.inner)
    }

    fn construct_with_password_work(
        &self,
        backend: B,
        clock: IdentityClock,
        policies: Arc<P>,
        work: Option<PreparedPasswordWork>,
    ) -> Result<Self::Native, IdentityError> {
        let inner = self
            .inner
            .construct_with_password_work(backend, clock, policies, work)?;
        Ok(MandrillNativeManager {
            inner,
            otel: self.otel.as_ref().map(|o| IdentityComponentOtel {
                env: Arc::clone(&o.env),
            }),
        })
    }
}

// ---------------------------------------------------------------------------
// Durable Keyring Lifecycle (`KeyRepository` + `DataProtectionKeyRing` XML)
// ---------------------------------------------------------------------------

pub fn open_key_repository(backend: SqlxIdentityStore) -> Result<SharedKeyRepository, MandrillStatus> {
    let doc_id = UserId::parse(KEYRING_DOC_ID)
        .map_err(|_| MandrillStatus::InternalDefect)?
        .as_uuid();
    let max_bytes = NonZeroUsize::new(KEYRING_MAX_DOC_BYTES).ok_or(MandrillStatus::InternalDefect)?;
    let policy = RecordPolicy {
        max_bytes,
        page_limit: NonZeroU16::MIN,
    };
    Ok(SharedKeyRepository::new(KeyRepository::new(
        backend,
        String::from(KEYRING_OWNER),
        doc_id,
        policy,
    )))
}

const KEYRING_XML_STACK_CAP: usize = 8192;

struct XmlEscaped<'a>(&'a str);

impl core::fmt::Display for XmlEscaped<'_> {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        if self.0.as_bytes().contains(&0) {
            return Err(core::fmt::Error);
        }
        for ch in self.0.chars() {
            match ch {
                '&' => f.write_str("&amp;")?,
                '<' => f.write_str("&lt;")?,
                '>' => f.write_str("&gt;")?,
                '"' => f.write_str("&quot;")?,
                '\'' => f.write_str("&#39;")?,
                other => f.write_char(other)?,
            }
        }
        Ok(())
    }
}

fn format_rfc3339(dt: OffsetDateTime) -> Result<String, MandrillStatus> {
    dt.format(&Rfc3339).map_err(|_| MandrillStatus::InternalDefect)
}

fn append_key_xml<const N: usize>(
    out: &mut StackFmt<N>,
    id: &str,
    creation: &str,
    activation: &str,
    expiration: &str,
    master_key_b64: &str,
) -> Result<(), MandrillStatus> {
    memory_write! {
        into: *out,
        format: format_args!(
            r#"<key id="{}" version="1"><creationDate>{}</creationDate><activationDate>{}</activationDate><expirationDate>{}</expirationDate><descriptor deserializerType="AuthenticatedEncryptorDescriptorDeserializer"><descriptor><encryption algorithm="AES_256_CBC"/><validation algorithm="HMACSHA256"/><masterKey><value>{}</value></masterKey></descriptor></descriptor></key>"#,
            XmlEscaped(id),
            XmlEscaped(creation),
            XmlEscaped(activation),
            XmlEscaped(expiration),
            XmlEscaped(master_key_b64),
        ),
    }
    .map_err(|_| MandrillStatus::InvalidArg)
}

fn append_revocation_xml<const N: usize>(
    out: &mut StackFmt<N>,
    id: &str,
    revoked_at: &str,
) -> Result<(), MandrillStatus> {
    memory_write! {
        into: *out,
        format: format_args!(
            r#"<revocation version="1"><revocationDate>{}</revocationDate><key id="{}"/></revocation>"#,
            XmlEscaped(revoked_at),
            XmlEscaped(id),
        ),
    }
    .map_err(|_| MandrillStatus::InvalidArg)
}

fn render_keyring_xml(
    existing: &[DataProtectionKey],
    demote_active_at: Option<OffsetDateTime>,
    revoke_id: Option<&str>,
    new_key: Option<(&str, &[u8], OffsetDateTime)>,
    now: OffsetDateTime,
) -> Result<String, MandrillStatus> {
    let mut xml = StackFmt::<KEYRING_XML_STACK_CAP>::new();
    memory_write! {
        into: xml,
        format: format_args!("<repository>"),
    }
    .map_err(|_| MandrillStatus::InternalDefect)?;
    let now_rfc = format_rfc3339(now)?;
    let demote_exp = demote_active_at
        .map(|t| format_rfc3339(t - Duration::seconds(1)))
        .transpose()?;
    let mut revoked_ids: Vec<String> = Vec::new();
    for key in existing {
        let id_str = key.id.to_string();
        let creation = format_rfc3339(key.creation_date.unwrap_or(now - Duration::seconds(2)))?;
        let activation = format_rfc3339(key.activation_date.unwrap_or(now - Duration::seconds(2)))?;
        let expiration = demote_exp.as_deref().map_or_else(
            || {
                format_rfc3339(
                    key.expiration_date
                        .unwrap_or(now + Duration::days(KEYRING_LIFETIME_DAYS)),
                )
            },
            |exp| Ok(exp.to_owned()),
        )?;
        let mk_b64 = base64_std_encode(&key.descriptor.master_key);
        append_key_xml(&mut xml, &id_str, &creation, &activation, &expiration, &mk_b64)?;
        if key.is_revoked || revoke_id.is_some_and(|r| r == id_str) {
            revoked_ids.push(id_str);
        }
    }
    if let Some((new_id, raw_key, ts)) = new_key {
        let created = format_rfc3339(ts - Duration::seconds(1))?;
        let expires = format_rfc3339(ts + Duration::days(KEYRING_LIFETIME_DAYS))?;
        let mk_b64 = base64_std_encode(raw_key);
        append_key_xml(&mut xml, new_id, &created, &created, &expires, &mk_b64)?;
    }
    for rid in &revoked_ids {
        append_revocation_xml(&mut xml, rid, &now_rfc)?;
    }
    memory_write! {
        into: xml,
        format: format_args!("</repository>"),
    }
    .map_err(|_| MandrillStatus::InternalDefect)?;
    let rendered = xml.as_str();
    if !rendered.ends_with("</repository>") {
        return Err(MandrillStatus::MemoryUnderbudget);
    }
    Ok(rendered.to_owned())
}

/// Lazy `Effect` reloading persisted keyring from SQL if present, or bootstrapping & persisting initial active key.
pub fn bootstrap_or_reload_keyring_effect(
    repo: SharedKeyRepository,
    seed_key: Vec<u8>,
    env: Arc<MandrillRuntimeEnv>,
) -> Effect<KeyRingSnapshot, MandrillStatus, MandrillRuntimeEnv> {
    effect_try_future! {
        once;
        body: move |_cancel| async move {
            let now = OffsetDateTime::now_utc();
            match repo.repo().reload(now).await {
                Ok(snap) => {
                    env.otel_emit_borrowed(
                        LogLevel::Debug,
                        "effect_server_identity::store",
                        "identity.store.keyring_loaded",
                        &[("bootstrapped", SinkFieldValue::Bool(false))],
                    );
                    Ok(snap)
                }
                Err(RecordError::Conflict) => {
                    let new_id = UserId::new().to_string();
                    let xml = render_keyring_xml(
                        &[],
                        None,
                        None,
                        Some((&new_id, &seed_key, now)),
                        now,
                    )?;
                    let doc = KeyDocument::parse(xml).map_err(|_| MandrillStatus::InternalDefect)?;
                    let snap = repo
                        .repo()
                        .persist(None, doc)
                        .await
                        .map_err(|e| map_record_error(&e))?;
                    env.otel_emit_borrowed(
                        LogLevel::Debug,
                        "effect_server_identity::store",
                        "identity.store.keyring_loaded",
                        &[("bootstrapped", SinkFieldValue::Bool(true))],
                    );
                    Ok(snap)
                }
                Err(other) => {
                    let st = map_record_error(&other);
                    env.otel_emit_borrowed(
                        LogLevel::Error,
                        "effect_server_identity::store",
                        "identity.store.keyring_error",
                        &[("err", SinkFieldValue::Str(mandrill_status_code_str(st)))],
                    );
                    Err(st)
                }
            }
        },
        on_error: core::convert::identity,
    }
}

/// Lazy `Effect` demoting active keys to `DecryptOnly` and generating & persisting a new CSPRNG `Active` key.
pub fn rotate_keyring_effect(
    repo: SharedKeyRepository,
    env: Arc<MandrillRuntimeEnv>,
) -> Effect<String, MandrillStatus, MandrillRuntimeEnv> {
    effect_try_future! {
        once;
        body: move |_cancel| async move {
            let now = OffsetDateTime::now_utc();
            let snap = repo
                .repo()
                .reload(now)
                .await
                .map_err(|e| map_record_error(&e))?;
            let prev_rev = snap.revision();
            let ring = snap.key_ring().map_err(|_| MandrillStatus::InternalDefect)?;
            let prev_kid = ring
                .default_key(now)
                .map_or_else(|_| String::from("none"), |k| k.id.to_string());
            let total_keys = i64::try_from(ring.keys().len().saturating_add(1)).unwrap_or(i64::MAX);
            let new_id = UserId::new().to_string();
            let mut raw_key = [0_u8; 64];
            OsRandomBytes
                .fill_bytes(&mut raw_key)
                .map_err(|_| MandrillStatus::InternalDefect)?;
            let xml = render_keyring_xml(
                ring.keys(),
                Some(now),
                None,
                Some((&new_id, &raw_key, now)),
                now,
            );
            scrub_bytes(&mut raw_key);
            let doc = KeyDocument::parse(xml?).map_err(|_| MandrillStatus::InternalDefect)?;
            let _ = repo
                .repo()
                .persist(Some(prev_rev), doc)
                .await
                .map_err(|e| map_record_error(&e))?;
            let prev_kid_redacted = redact_opaque_id(&prev_kid);
            let active_kid_redacted = redact_opaque_id(&new_id);
            env.otel_emit_borrowed(
                LogLevel::Info,
                "effect_server_identity::components",
                "identity.key.rotated",
                &[
                    ("prev_kid", SinkFieldValue::Str(prev_kid_redacted.as_str())),
                    ("active_kid", SinkFieldValue::Str(active_kid_redacted.as_str())),
                    ("total_keys", SinkFieldValue::I64(total_keys)),
                ],
            );
            Ok(new_id)
        },
        on_error: core::convert::identity,
    }
}

/// Lazy `Effect` transitioning `key_id` to terminal `Revoked` state in durable SQL `KeyRepository`.
pub fn revoke_keyring_key_effect(
    repo: SharedKeyRepository,
    key_id: String,
) -> Effect<(), MandrillStatus, MandrillRuntimeEnv> {
    effect_try_future! {
        once;
        body: move |_cancel| async move {
            let target_uuid = UserId::parse(&key_id)
                .map_err(|_| MandrillStatus::InvalidArg)?
                .as_uuid();
            let target_str = target_uuid.to_string();
            let now = OffsetDateTime::now_utc();
            let snap = repo
                .repo()
                .reload(now)
                .await
                .map_err(|e| map_record_error(&e))?;
            let prev_rev = snap.revision();
            let ring = snap.key_ring().map_err(|_| MandrillStatus::InternalDefect)?;
            if !ring.keys().iter().any(|k| k.id == target_uuid) {
                return Err(MandrillStatus::NotFound);
            }
            let xml = render_keyring_xml(ring.keys(), None, Some(&target_str), None, now)?;
            let doc = KeyDocument::parse(xml).map_err(|_| MandrillStatus::InternalDefect)?;
            let _ = repo
                .repo()
                .persist(Some(prev_rev), doc)
                .await
                .map_err(|e| map_record_error(&e))?;
            Ok(())
        },
        on_error: core::convert::identity,
    }
}

/// Lazy `Effect` inspecting durable keyring status (active key ID, counts by state, total rotations).
pub fn status_keyring_effect(
    repo: SharedKeyRepository,
) -> Effect<MandrillIdentityKeyringStatus, MandrillStatus, MandrillRuntimeEnv> {
    effect_try_future! {
        once;
        body: move |_cancel| async move {
            let now = OffsetDateTime::now_utc();
            let snap = repo
                .repo()
                .reload(now)
                .await
                .map_err(|e| map_record_error(&e))?;
            let ring = snap.key_ring().map_err(|_| MandrillStatus::InternalDefect)?;
            let mut out = MandrillIdentityKeyringStatus::empty();
            let mut active_count: u32 = 0;
            let mut decrypt_only_count: u32 = 0;
            let mut revoked_count: u32 = 0;
            for key in ring.keys() {
                if key.is_revoked {
                    revoked_count = revoked_count.saturating_add(1);
                } else if key.is_active_at(now) {
                    active_count = active_count.saturating_add(1);
                } else {
                    decrypt_only_count = decrypt_only_count.saturating_add(1);
                }
            }
            if let Ok(active_key) = ring.default_key(now) {
                let id_str = active_key.id.to_string();
                let id_bytes = id_str.as_bytes();
                let copy_len = id_bytes.len().min(out.active_key_id.len());
                if let (Some(dst), Some(src)) =
                    (out.active_key_id.get_mut(..copy_len), id_bytes.get(..copy_len))
                {
                    dst.copy_from_slice(src);
                    out.active_key_id_len = u32::try_from(copy_len).unwrap_or(0);
                }
            }
            out.active_count = active_count;
            out.decrypt_only_count = decrypt_only_count;
            out.revoked_count = revoked_count;
            out.total_rotations =
                u64::try_from(ring.keys().len().saturating_sub(1)).unwrap_or(0);
            Ok(out)
        },
        on_error: core::convert::identity,
    }
}

/// Encrypt `plaintext` strictly under the newest `Active` key in `DataProtectionKeyRing`.
pub fn protect_with_keyring(
    repo: &KeyRepository,
    plaintext: &[u8],
) -> Result<String, MandrillStatus> {
    let now = OffsetDateTime::now_utc();
    let snap = repo.snapshot().map_err(|_| MandrillStatus::Unauthorized)?;
    let ring = snap.key_ring().map_err(|_| MandrillStatus::Unauthorized)?;
    let active = ring.default_key(now).map_err(|_| MandrillStatus::Unauthorized)?;
    let aad = build_aad(active.id, KEYRING_PROTECT_PURPOSE)
        .map_err(|_| MandrillStatus::InternalDefect)?;
    let cipher = Aes256CbcHmacSha256::new(&active.descriptor.master_key)
        .map_err(|_| MandrillStatus::InternalDefect)?;
    let protected = cipher
        .protect(plaintext, &aad)
        .map_err(|_| MandrillStatus::InternalDefect)?;
    let mut envelope = write_header(active.id);
    envelope.extend_from_slice(&protected);
    Ok(base64_url_encode(&envelope))
}

/// Decrypt `ciphertext` under any `Active` or `DecryptOnly` key; rejects `Revoked` or unknown keys.
pub fn unprotect_with_keyring(
    repo: &KeyRepository,
    ciphertext: &str,
) -> Result<Vec<u8>, MandrillStatus> {
    let snap = repo.snapshot().map_err(|_| MandrillStatus::Unauthorized)?;
    let ring = snap.key_ring().map_err(|_| MandrillStatus::Unauthorized)?;
    let blob = base64_url_decode(ciphertext).map_err(|_| MandrillStatus::Unauthorized)?;
    let (key_id, payload) = parse_header(&blob).map_err(|_| MandrillStatus::Unauthorized)?;
    let key = ring
        .readable_key(key_id)
        .ok_or(MandrillStatus::Unauthorized)?;
    let aad = build_aad(key.id, KEYRING_PROTECT_PURPOSE).map_err(|_| MandrillStatus::Unauthorized)?;
    let cipher = Aes256CbcHmacSha256::new(&key.descriptor.master_key)
        .map_err(|_| MandrillStatus::InternalDefect)?;
    cipher
        .unprotect(payload, &aad)
        .map_err(|_| MandrillStatus::Unauthorized)
}
