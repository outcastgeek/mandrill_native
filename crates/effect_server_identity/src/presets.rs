//! Host-neutral standard User+Role component composition, audited `identity_rs`
//! Data Protection helpers, and curated re-exports for consumers of `effect-server-identity`.

use crate::IdentityError;
use crate::authority::IdentityClock;
use crate::capabilities::NativeBackend;
use crate::components::{
    NativeRoleComponents, NativeUserComponents, PlainUserStore, PreparedIdentityCrypto,
    PreparedPasswordWork, Retained,
};
use crate::definition::IdentityComponents;
use base64::Engine as _;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use identity_rs::identity::manager::{
    PasswordSignInManager, RoleClaimManager, RoleLifecycleManager, RoleManager,
    RoleQueryableManager, SignInManager, SignInPolicy, SignInService, SignInSession, UserManager,
};
use identity_rs::identity::models::{AuthenticatorKey, IdentityClaim, IdentityRole, IdentityUser};
use identity_rs::identity::options::IdentityOptions;
use identity_rs::identity::password::{
    DefaultPasswordHasher, DefaultPasswordValidator, OsRandomBytes, PasswordHasherOptions,
    RandomBytes,
};
use identity_rs::identity::store::{
    QueryableRoleStore, RoleClaimStore, RolePage, UserAuthenticatorKeyStore, UserEmailStore,
    UserLockoutStore, UserTwoFactorStore,
};
use identity_rs::identity::tokens::AuthenticatorTokenProvider;
use identity_rs::identity::tokens::data_protection::{
    Aes256CbcHmacSha256, build_aad, parse_header, write_header,
};
use sha2::{Digest, Sha256};
use std::num::{NonZeroU16, NonZeroUsize};
use std::sync::Arc;
use subtle::ConstantTimeEq;
use uuid::Uuid;
use zeroize::Zeroize;

// ---------------------------------------------------------------------------
// Curated Host-Neutral Re-Exports
// ---------------------------------------------------------------------------

pub use identity_rs::identity::axum::{
    AuthorizationDecision, AuthorizationPolicy, AuthorizationRequirement,
    DEFAULT_PERMISSION_CLAIM_TYPE, RoleClaimAuthorizationPolicy,
};
pub use identity_rs::identity::error::DefaultIdentityErrorDescriber;
pub use identity_rs::identity::manager::{
    RoleClaimManager as NativeRoleClaimManager, RoleLifecycleManager as NativeRoleLifecycleManager,
    RoleQueryableManager as NativeRoleQueryableManager, UserClaimManager, UserLifecycleManager,
    UserRoleManager,
};
pub use identity_rs::identity::models::{
    ClaimType, ClaimValue, ConcurrencyStamp, EmailAddress, IdentityClaim as NativeIdentityClaim,
    IdentityRole as NativeIdentityRole, IdentityUser as NativeIdentityUser, RoleId, UserId,
    UserName,
};
pub use identity_rs::identity::normalization::{LookupNormalizer, UpperInvariantLookupNormalizer};
pub use identity_rs::identity::options::IdentityOptions as NativeIdentityOptions;
pub use identity_rs::identity::password::{
    DefaultPasswordValidator as NativeDefaultPasswordValidator,
    OsRandomBytes as NativeOsRandomBytes, PasswordHasherOptions as NativePasswordHasherOptions,
    RandomBytes as NativeRandomBytes,
};
pub use identity_rs::identity::principal::ClaimsIdentityOptions;
pub use identity_rs::identity::store::{
    QueryableRoleStore as NativeQueryableRoleStore, QueryableUserStore, UserClaimStore,
    UserRoleStore, UserStore,
};
pub use identity_rs::identity::validation::{DefaultRoleValidator, DefaultUserValidator};
pub use identity_rs::identity::{IdentityResult, StoreError};

/// Minimum accepted raw key length (256 bits) for [`PurposeProtector`].
pub const MIN_RAW_PROTECTION_KEY_BYTES: usize = 32;

/// Admission policy admitting any named account while preserving full native credential checks.
#[derive(Clone, Copy, Debug, Default)]
pub struct NamedAccountAdmission;

impl SignInPolicy for NamedAccountAdmission {
    fn allows(&self, user: &IdentityUser) -> Result<bool, IdentityResult> {
        Ok(user.user_name().is_some())
    }
}

/// Standard `UserManager` over any [`NativeBackend`] using `identity_rs` defaults and PBKDF2.
pub type StandardUserManager<B> = UserManager<
    B,
    Retained<DefaultUserValidator>,
    Retained<DefaultPasswordHasher<OsRandomBytes>>,
    Retained<DefaultPasswordValidator>,
    Retained<UpperInvariantLookupNormalizer>,
    DefaultIdentityErrorDescriber,
>;

/// Standard `SignInManager` over [`StandardUserManager`].
pub type StandardSignInManager<B> =
    SignInManager<StandardUserManager<B>, Retained<AuthenticatorTokenProvider>>;

/// Standard `RoleManager` over any [`NativeBackend`].
pub type StandardRoleManager<B> = RoleManager<
    B,
    Retained<DefaultRoleValidator>,
    DefaultIdentityErrorDescriber,
    Retained<UpperInvariantLookupNormalizer>,
>;

/// Combined native manager uniting `SignInManager` and `RoleManager` under ONE `IdentityDefinition`
/// and ONE `IdentityAuthority`.
pub struct CombinedNativeManager<B: NativeBackend> {
    /// Sign-in and user lifecycle manager sharing the invocation backend.
    pub sign_in: StandardSignInManager<B>,
    /// Role and role-claim lifecycle manager sharing the invocation backend.
    pub roles: StandardRoleManager<B>,
}

impl<B: NativeBackend> SignInService for CombinedNativeManager<B> {
    type UserManager = StandardUserManager<B>;

    fn user_manager(&self) -> &Self::UserManager {
        self.sign_in.user_manager()
    }

    fn authentication_scheme(&self) -> &str {
        self.sign_in.authentication_scheme()
    }
}

impl<B> PasswordSignInManager for CombinedNativeManager<B>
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
        self.sign_in
            .check_password_sign_in_session(user, password, is_persistent, lockout_on_failure)
            .await
    }

    async fn password_sign_in_session_by_name(
        &self,
        user_name: &str,
        password: &str,
        is_persistent: bool,
        lockout_on_failure: bool,
    ) -> Result<SignInSession, IdentityResult> {
        self.sign_in
            .password_sign_in_session_by_name(
                user_name,
                password,
                is_persistent,
                lockout_on_failure,
            )
            .await
    }
}

impl<B: NativeBackend> RoleLifecycleManager for CombinedNativeManager<B> {
    async fn create(&self, role_name: UserName) -> Result<IdentityRole, IdentityResult> {
        self.roles.create(role_name).await
    }

    async fn update(&self, role: IdentityRole) -> Result<IdentityRole, IdentityResult> {
        self.roles.update(role).await
    }

    async fn delete(&self, role: &IdentityRole) -> IdentityResult {
        self.roles.delete(role).await
    }

    async fn role_exists(&self, role_name: UserName) -> Result<bool, IdentityResult> {
        self.roles.role_exists(role_name).await
    }

    async fn find_by_id(&self, role_id: &RoleId) -> Result<Option<IdentityRole>, IdentityResult> {
        self.roles.find_by_id(role_id).await
    }

    async fn find_by_name(
        &self,
        role_name: UserName,
    ) -> Result<Option<IdentityRole>, IdentityResult> {
        self.roles.find_by_name(role_name).await
    }
}

impl<B: NativeBackend + QueryableRoleStore> RoleQueryableManager for CombinedNativeManager<B> {
    async fn roles_page(
        &self,
        after: Option<RoleId>,
        limit: NonZeroU16,
    ) -> Result<RolePage, IdentityResult> {
        self.roles.roles_page(after, limit).await
    }
}

impl<B: NativeBackend + RoleClaimStore> RoleClaimManager for CombinedNativeManager<B> {
    async fn get_claims(&self, role: &IdentityRole) -> Result<Vec<IdentityClaim>, IdentityResult> {
        self.roles.get_claims(role).await
    }

    async fn add_claim(&self, role: &IdentityRole, claim: IdentityClaim) -> IdentityResult {
        self.roles.add_claim(role, claim).await
    }

    async fn remove_claim(&self, role: &IdentityRole, claim: &IdentityClaim) -> IdentityResult {
        self.roles.remove_claim(role, claim).await
    }
}

/// Standard `NativeUserComponents` alias used inside [`CombinedNativeComponents`].
type StandardUserComponents = NativeUserComponents<
    PlainUserStore,
    DefaultUserValidator,
    DefaultPasswordHasher<OsRandomBytes>,
    DefaultPasswordValidator,
    UpperInvariantLookupNormalizer,
    DefaultIdentityErrorDescriber,
    AuthenticatorTokenProvider,
    NamedAccountAdmission,
>;

/// Standard `NativeRoleComponents` alias used inside [`CombinedNativeComponents`].
type StandardRoleComponents = NativeRoleComponents<
    DefaultRoleValidator,
    DefaultIdentityErrorDescriber,
    UpperInvariantLookupNormalizer,
>;

/// Generate a 32-character Base32 TOTP authenticator key using OS CSPRNG entropy.
fn generate_base32_authenticator_key() -> Result<AuthenticatorKey, ()> {
    const ALPHABET: &[u8; 32] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZ234567";
    let mut raw = [0_u8; 32];
    OsRandomBytes.fill_bytes(&mut raw).map_err(|_| ())?;
    let mut out = String::with_capacity(32);
    for b in raw {
        let idx = usize::from(b & 0x1F);
        let ch = ALPHABET.get(idx).copied().ok_or(())?;
        out.push(char::from(ch));
    }
    raw.zeroize();
    AuthenticatorKey::parse(out).map_err(|_| ())
}

/// Reusable [`IdentityComponents`] composition pairing [`NativeUserComponents`] and
/// [`NativeRoleComponents`] under one shared `IdentityDefinition`.
pub struct CombinedNativeComponents {
    users: StandardUserComponents,
    roles: StandardRoleComponents,
}

impl CombinedNativeComponents {
    /// Construct standard PBKDF2 + validator + normalizer components for one `IdentityDefinition`.
    ///
    /// # Errors
    /// Returns [`IdentityError::Configuration`] if `pbkdf2_iterations` or `scheme` is invalid.
    pub fn standard(
        scheme: String,
        options: IdentityOptions,
        pbkdf2_iterations: u32,
        password_concurrency: NonZeroUsize,
    ) -> Result<Self, IdentityError> {
        let hasher_opts = PasswordHasherOptions::new(pbkdf2_iterations)
            .map_err(|_| IdentityError::Configuration("password hasher iterations"))?;
        let hasher = DefaultPasswordHasher::with_options_and_random(hasher_opts, OsRandomBytes);
        let users = NativeUserComponents::new(
            (
                PlainUserStore,
                DefaultUserValidator::new(),
                hasher,
                DefaultPasswordValidator::new(),
                UpperInvariantLookupNormalizer::new(),
                DefaultIdentityErrorDescriber,
            ),
            options,
            generate_base32_authenticator_key,
            password_concurrency,
            AuthenticatorTokenProvider::new(),
            NamedAccountAdmission,
            scheme,
        )?;
        let roles = NativeRoleComponents::new(
            DefaultRoleValidator::new(),
            DefaultIdentityErrorDescriber,
            UpperInvariantLookupNormalizer::new(),
        );
        Ok(Self { users, roles })
    }

    /// Attach a startup-prepared regional [`PreparedIdentityCrypto`] budget to password hashing.
    ///
    /// # Errors
    /// Rejects a manager concurrency exceeding `crypto`'s prepared maximum.
    pub fn with_prepared_crypto(
        mut self,
        crypto: Arc<PreparedIdentityCrypto>,
    ) -> Result<Self, IdentityError> {
        self.users = self.users.with_prepared_crypto(crypto)?;
        Ok(self)
    }
}

impl<B: NativeBackend, P: Send + Sync + 'static> IdentityComponents<B, P>
    for CombinedNativeComponents
{
    type Native = CombinedNativeManager<B>;

    fn construct(
        &self,
        backend: B,
        clock: IdentityClock,
        policies: Arc<P>,
    ) -> Result<Self::Native, IdentityError> {
        let work = <Self as IdentityComponents<B, P>>::reserve_password_work(self)?;
        self.construct_with_password_work(backend, clock, policies, work)
    }

    fn reserve_password_work(&self) -> Result<Option<PreparedPasswordWork>, IdentityError> {
        <StandardUserComponents as IdentityComponents<B, P>>::reserve_password_work(&self.users)
    }

    fn construct_with_password_work(
        &self,
        backend: B,
        clock: IdentityClock,
        policies: Arc<P>,
        work: Option<PreparedPasswordWork>,
    ) -> Result<Self::Native, IdentityError> {
        let sign_in = self.users.construct_with_password_work(
            backend.clone(),
            clock,
            Arc::clone(&policies),
            work,
        )?;
        let roles = self.roles.construct(backend, clock, policies)?;
        Ok(CombinedNativeManager { sign_in, roles })
    }
}

/// Purpose-isolated authenticated encryption protector backed strictly by `identity_rs`
/// `Aes256CbcHmacSha256` (SP800-108 KDF + AES-256-CBC + HMAC-SHA256 + `Zeroizing` key material).
pub struct PurposeProtector {
    key_id: Uuid,
    cipher: Aes256CbcHmacSha256,
}

impl PurposeProtector {
    /// Construct a [`PurposeProtector`] from raw caller-supplied key material (`>= 32` bytes).
    ///
    /// # Errors
    /// Returns [`IdentityError::Configuration`] if `raw_key` is shorter than 32 bytes.
    pub fn from_raw_key(raw_key: &[u8]) -> Result<Self, IdentityError> {
        if raw_key.len() < MIN_RAW_PROTECTION_KEY_BYTES {
            return Err(IdentityError::Configuration(
                "data protection key must be at least 32 bytes",
            ));
        }
        let mut hasher = Sha256::new();
        hasher.update(b"effect-server-identity:raw-key-id:v1");
        hasher.update(raw_key);
        let digest = hasher.finalize();
        let mut id_bytes = [0_u8; 16];
        if let Some(src) = digest.as_slice().get(..16) {
            id_bytes.copy_from_slice(src);
        }
        let key_id = Uuid::from_bytes(id_bytes);
        let cipher = Aes256CbcHmacSha256::new(raw_key)
            .map_err(|_| IdentityError::Configuration("data protection key"))?;
        Ok(Self { key_id, cipher })
    }

    /// Authenticate and encrypt `plaintext` bound strictly to `purposes`, encoding as unpadded base64url.
    ///
    /// # Errors
    /// Returns [`IdentityError::Configuration`] if purpose AAD construction or encryption fails.
    pub fn protect(&self, purposes: &[&str], plaintext: &[u8]) -> Result<String, IdentityError> {
        let aad = build_aad(self.key_id, purposes)
            .map_err(|_| IdentityError::Configuration("data protection purpose"))?;
        let protected = self
            .cipher
            .protect(plaintext, &aad)
            .map_err(|_| IdentityError::Configuration("data protection encrypt"))?;
        let mut envelope = write_header(self.key_id);
        envelope.extend_from_slice(&protected);
        Ok(URL_SAFE_NO_PAD.encode(envelope))
    }

    /// Decode, authenticate, and decrypt a base64url token strictly under `purposes`.
    ///
    /// # Errors
    /// Returns [`IdentityError::Unauthorized`] on malformed base64url, mismatched key ID, wrong
    /// purpose chain, or tampered ciphertext/MAC.
    pub fn unprotect(&self, purposes: &[&str], token: &str) -> Result<Vec<u8>, IdentityError> {
        let blob = URL_SAFE_NO_PAD
            .decode(token.as_bytes())
            .map_err(|_| IdentityError::Unauthorized)?;
        let (key_id, payload) = parse_header(&blob).map_err(|_| IdentityError::Unauthorized)?;
        if key_id != self.key_id {
            return Err(IdentityError::Unauthorized);
        }
        let aad = build_aad(key_id, purposes).map_err(|_| IdentityError::Unauthorized)?;
        self.cipher
            .unprotect(payload, &aad)
            .map_err(|_| IdentityError::Unauthorized)
    }
}

/// Constant-time byte-slice comparison delegating strictly to `subtle::ConstantTimeEq`.
#[must_use]
pub fn constant_time_eq(left: &[u8], right: &[u8]) -> bool {
    bool::from(left.ct_eq(right))
}

/// Volatile secret byte scrubbing delegating strictly to `zeroize::Zeroize`.
pub fn scrub_bytes(bytes: &mut [u8]) {
    bytes.zeroize();
}

/// Generate `byte_len` OS-CSPRNG bytes encoded as lowercase hexadecimal (`2 * byte_len` chars).
///
/// # Errors
/// Returns [`IdentityError::Configuration`] if `byte_len == 0` or OS entropy is unavailable.
pub fn random_hex_token(byte_len: usize) -> Result<String, IdentityError> {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    if byte_len == 0 {
        return Err(IdentityError::Configuration("token byte length"));
    }
    let mut raw = vec![0_u8; byte_len];
    OsRandomBytes
        .fill_bytes(&mut raw)
        .map_err(|_| IdentityError::Configuration("os random bytes"))?;
    let mut out = String::with_capacity(byte_len.saturating_mul(2));
    for &byte in &raw {
        if let Some(&hi) = HEX.get(usize::from(byte >> 4)) {
            out.push(char::from(hi));
        }
        if let Some(&lo) = HEX.get(usize::from(byte & 0x0F)) {
            out.push(char::from(lo));
        }
    }
    raw.zeroize();
    Ok(out)
}

/// Inspect structured `IdentityResult` error codes to classify optimistic-concurrency or duplicate conflicts.
#[must_use]
pub fn is_conflict_result(result: &IdentityResult) -> bool {
    result.errors().iter().any(|err| {
        matches!(
            err.code(),
            "ConcurrencyFailure"
                | "DuplicateUserName"
                | "DuplicateEmail"
                | "DuplicateRoleName"
                | "UserAlreadyInRole"
                | "LoginAlreadyAssociated"
                | "UserAlreadyHasPassword"
        )
    })
}

/// Inspect structured `IdentityResult` error codes to classify missing-entity errors.
#[must_use]
pub fn is_not_found_result(result: &IdentityResult) -> bool {
    result
        .errors()
        .iter()
        .any(|err| err.code() == "UserNotInRole" || err.code().ends_with("NotFound"))
}
