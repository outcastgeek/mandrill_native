//! Hardened `identity_rs` + `crates/effect_server_identity` authentication, live DB RBAC,
//! TOCTOU revision revalidation, antiforgery (`ProtectedRequestGrant`), and authenticated
//! encrypted cookie session/flash subsystem funded by `REGION_IDENTITY`.
//!
//! Security guarantees (ZERO shortcuts):
//! - Initializes the canonical `effect_server_identity` schema via `SqlxIdentityStore::initialize`
//!   (`effect_identity_users`, `effect_identity_roles`, `effect_identity_role_claims`,
//!   `effect_identity_user_roles`, etc.) plus `effect_identity_sessions` and
//!   `effect_identity_antiforgery`.
//! - PBKDF2-HMAC-SHA256 password hashing via `identity_rs::DefaultPasswordHasher` with CSPRNG
//!   (`OsRandomBytes`) and caller-configured iteration count (zero hidden defaults).
//! - ZERO self-minting admin grants: `signup_async` creates ONLY an unprivileged user account.
//!   Role seeding is restricted to the explicit CLI-only `seed_role_and_claims_async` gate.
//! - Live DB authorization via `effect_server_identity::build_principal_with_role_claims_and_revision`
//!   + `identity_rs::RoleClaimAuthorizationPolicy` (always loads `effect_identity_role_claims` +
//!     user roles + user claims, performs live TOCTOU `policy_revision` verification returning
//!     `MandrillStatus::Conflict` on staleness, checks `RecentSelfGrant` freshness when required,
//!     and verifies method+URI-bound `ProtectedRequestGrant` CSRF tokens on mutating requests).
//! - Optimistic locking (`ConcurrencyStamp`) enforced on every role/membership mutation.
//! - Authenticated Encrypt-then-MAC (SHA-256 CTR + RFC 2104 HMAC-SHA256 + 128-bit CSPRNG nonce +
//!   constant-time verification) cookie session & flash store formatted via `cookie::Cookie` so
//!   `cl/mer/session.ct` requires zero external cookie libraries and never emits plaintext cookies.

use crate::abi::{
    MandrillEvent, MandrillEventKind, MandrillIdentityAuthCtx, MandrillIdentityGrantKind,
    MandrillStatus,
};
use crate::event_ring::EventRing;
use crate::runtime::MandrillRuntimeEnv;
use cookie::{Cookie, SameSite};
use core::future::Future;
use core::num::NonZeroUsize;
use effect::memory::MemoryError;
use effect::{Effect, Exit, effect, effect_future};
use effect_server_identity::{
    IdentityStoragePolicy, SqlxIdentityStore, build_principal_with_role_claims_and_revision,
    identity_store,
};
use effect_sql::{MigrationCatalog, SqlKernel, sql};
use effect_tokio::RuntimeOwner;
use identity_rs::identity::axum::{
    AuthorizationDecision, AuthorizationPolicy, AuthorizationRequirement,
    DEFAULT_PERMISSION_CLAIM_TYPE, RoleClaimAuthorizationPolicy,
};
use identity_rs::identity::error::DefaultIdentityErrorDescriber;
use identity_rs::identity::manager::{RoleManager, SignInManager, SignInPolicy, UserManager};
use identity_rs::identity::models::{
    ClaimType, ClaimValue, EmailAddress, IdentityClaim, IdentityRole, IdentityUser, RoleId, UserId,
    UserName,
};
use identity_rs::identity::normalization::{LookupNormalizer, UpperInvariantLookupNormalizer};
use identity_rs::identity::password::{
    DefaultPasswordHasher, DefaultPasswordValidator, OsRandomBytes, PasswordHasherOptions,
    RandomBytes,
};
use identity_rs::identity::principal::ClaimsIdentityOptions;
use identity_rs::identity::store::{
    RoleClaimStore, RoleStore, UserClaimStore, UserEmailStore, UserRoleStore, UserStore,
};
use identity_rs::identity::tokens::AuthenticatorTokenProvider;
use identity_rs::identity::validation::{DefaultRoleValidator, DefaultUserValidator};
use identity_rs::identity::{IdentityOptions, IdentityResult, StoreError};
use native_interop::BorrowedSlice;
use sha2::{Digest, Sha256};
use sqlx::Row;
use sqlx_turso::TursoPool;
use std::collections::{BTreeMap, HashMap, VecDeque};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, PoisonError};
use time::OffsetDateTime;
use uuid::Uuid;

/// Minimum cryptographic key length in bytes (256 bits) required for HMAC-SHA256 / `EtM` cookies.
const MIN_SIGNING_KEY_BYTES: usize = 32;
/// RFC 2104 SHA-256 block size in bytes.
const SHA256_BLOCK_BYTES: usize = 64;
/// SHA-256 output digest size in bytes.
const SHA256_DIGEST_BYTES: usize = 32;
/// CSPRNG nonce size in bytes for Encrypt-then-MAC session/flash cookies (128 bits).
const COOKIE_NONCE_BYTES: usize = 16;
/// Wire format version byte for signed/encrypted cookies and CSRF tokens.
const WIRE_VERSION_V1: u8 = 1;
/// Domain separation tag for Encrypt-then-MAC session cookie encryption key derivation.
const HKDF_ENC_LABEL: &[u8] = b"mandrill.identity.cookie.enc.v1";
/// Domain separation tag for Encrypt-then-MAC session cookie MAC key derivation.
const HKDF_MAC_LABEL: &[u8] = b"mandrill.identity.cookie.mac.v1";
/// Domain separation tag for auth session cookie signing key derivation.
const HKDF_AUTH_LABEL: &[u8] = b"mandrill.identity.auth.session.v1";
/// Domain separation tag for method+URI-bound CSRF antiforgery proof derivation.
const HKDF_CSRF_LABEL: &[u8] = b"mandrill.identity.csrf.protected_request.v1";
/// Explicit schema-contract migration journal for `SqlxIdentityStore::migration_step()` so
/// applications sharing a Turso database can freely apply, revert, and recover business SQL
/// migrations in `_sqlx_migrations` without colliding on identity's canonical schema step.
const IDENTITY_MIGRATION_JOURNAL: &str = "_effect_identity_migrations";

/// SQL DDL statements creating durable session and antiforgery binding tables alongside `effect_identity_*`.
const AUXILIARY_IDENTITY_DDL_STATEMENTS: &[&str] = &[
    "CREATE TABLE IF NOT EXISTS effect_identity_sessions (
        session_id TEXT PRIMARY KEY NOT NULL,
        user_id TEXT NOT NULL,
        token_hash TEXT NOT NULL UNIQUE,
        security_stamp TEXT NOT NULL,
        issued_at INTEGER NOT NULL,
        recent_auth_at INTEGER NOT NULL,
        expires_at INTEGER NOT NULL,
        revoked INTEGER NOT NULL DEFAULT 0 CHECK(revoked IN (0, 1)),
        FOREIGN KEY (user_id) REFERENCES effect_identity_users(id) ON DELETE CASCADE
    )",
    "CREATE INDEX IF NOT EXISTS idx_effect_identity_sessions_user
        ON effect_identity_sessions(user_id)",
    "CREATE INDEX IF NOT EXISTS idx_effect_identity_sessions_expiry
        ON effect_identity_sessions(expires_at)",
    "CREATE TABLE IF NOT EXISTS effect_identity_antiforgery (
        session_id TEXT PRIMARY KEY NOT NULL,
        user_id TEXT NOT NULL,
        csrf_secret TEXT NOT NULL,
        issued_at INTEGER NOT NULL,
        expires_at INTEGER NOT NULL,
        FOREIGN KEY (session_id) REFERENCES effect_identity_sessions(session_id) ON DELETE CASCADE,
        FOREIGN KEY (user_id) REFERENCES effect_identity_users(id) ON DELETE CASCADE
    )",
];

/// Concrete `identity_rs` `UserManager` over `SqlxIdentityStore`.
type MandrillUserManager = UserManager<
    SqlxIdentityStore,
    DefaultUserValidator,
    DefaultPasswordHasher<OsRandomBytes>,
    DefaultPasswordValidator,
    UpperInvariantLookupNormalizer,
    DefaultIdentityErrorDescriber,
>;

/// Concrete `identity_rs` `SignInManager` over `MandrillUserManager`.
type MandrillSignInManager = SignInManager<MandrillUserManager, AuthenticatorTokenProvider>;

/// Concrete `identity_rs` `RoleManager` over `SqlxIdentityStore`.
type MandrillRoleManager = RoleManager<
    SqlxIdentityStore,
    DefaultRoleValidator,
    DefaultIdentityErrorDescriber,
    UpperInvariantLookupNormalizer,
>;

/// Admission policy admitting named accounts while preserving full native credential checks.
#[derive(Debug)]
struct NamedAccountAdmission;

impl SignInPolicy for NamedAccountAdmission {
    fn allows(&self, user: &IdentityUser) -> Result<bool, IdentityResult> {
        Ok(user.user_name().is_some())
    }
}

/// Explicit consumer configuration for `IdentitySubsystemState` (zero hidden defaults/clamps).
#[derive(Clone)]
pub struct IdentityRuntimeConfig {
    /// Master cryptographic signing/encryption key (MUST be `>= 32` bytes).
    pub(crate) signing_key: Vec<u8>,
    /// PBKDF2-HMAC-SHA256 iteration count (validated by `PasswordHasherOptions::new`).
    pub(crate) pbkdf2_iterations: u32,
    /// Bounded concurrent password hashing/verification operations (MUST be `>= 1`).
    pub(crate) password_concurrency: NonZeroUsize,
    /// Maximum concurrent unexpired passkey challenges for `IdentityStoragePolicy`.
    pub(crate) challenge_capacity: NonZeroUsize,
    /// Authenticated session lifetime in seconds (MUST be `> 0`).
    pub(crate) session_ttl_secs: i64,
    /// Tighter `RecentSelfGrant` re-authentication window in seconds (MUST be `> 0` and `<= session_ttl_secs`).
    pub(crate) recent_auth_window_secs: i64,
    /// Cookie name for the authenticated identity session cookie (MUST be non-empty).
    pub(crate) auth_cookie_name: String,
    /// Cookie name for the encrypted session & flash store cookie (MUST be non-empty).
    pub(crate) session_cookie_name: String,
    /// Whether emitted `Set-Cookie` headers include the `Secure` attribute.
    pub(crate) cookie_secure: bool,
    /// Whether failed password logins participate in lockout tracking.
    pub(crate) lockout_on_failure: bool,
    /// Whether explicit CLI-only role/claim seeding (`seed_role_and_claims_async`) is permitted.
    pub(crate) allow_cli_seed: bool,
}

impl IdentityRuntimeConfig {
    /// Validate every security parameter without silent clamping or fallback defaults.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidConfig`] if any key, duration, iteration count, or
    /// cookie name violates its security invariant.
    pub(crate) fn validate(&self) -> Result<(), MandrillStatus> {
        if self.signing_key.len() < MIN_SIGNING_KEY_BYTES {
            return Err(MandrillStatus::InvalidConfig);
        }
        if PasswordHasherOptions::new(self.pbkdf2_iterations).is_err() {
            return Err(MandrillStatus::InvalidConfig);
        }
        if self.session_ttl_secs <= 0
            || self.recent_auth_window_secs <= 0
            || self.recent_auth_window_secs > self.session_ttl_secs
        {
            return Err(MandrillStatus::InvalidConfig);
        }
        if !is_valid_cookie_name(&self.auth_cookie_name)
            || !is_valid_cookie_name(&self.session_cookie_name)
        {
            return Err(MandrillStatus::InvalidConfig);
        }
        Ok(())
    }
}

/// Owned authentication and live authorization context returned from signup/login/authenticate.
#[derive(Clone, Debug)]
pub struct IdentityAuthOutcome {
    /// Whether the principal is currently authenticated.
    pub(crate) is_authenticated: bool,
    /// Bitmask of `1 << MandrillIdentityGrantKind`.
    pub(crate) grant_mask: u32,
    /// Deterministic non-zero 64-bit live policy revision derived from user + roles + role claims.
    pub(crate) policy_revision: u64,
    /// Authenticated user UUID text.
    pub(crate) user_id: String,
    /// Username text.
    pub(crate) username: String,
    /// Current live `ConcurrencyStamp` from `effect_identity_users`.
    pub(crate) concurrency_stamp: String,
    /// Active session ID (empty for unauthenticated or signup-only results).
    pub(crate) session_id: String,
    /// Session-bound or request-bound CSRF antiforgery proof (`ProtectedRequestGrant`).
    pub(crate) csrf_token: String,
    /// Complete formatted `Set-Cookie` header value when issued or cleared.
    pub(crate) set_cookie: Option<String>,
    /// Live normalized roles loaded from `effect_identity_user_roles`.
    pub(crate) roles: Vec<String>,
    /// Live permission claim values loaded from `effect_identity_role_claims` + user claims.
    pub(crate) permissions: Vec<String>,
}

impl IdentityAuthOutcome {
    /// Borrow this outcome as a zero-JSON C-ABI [`MandrillIdentityAuthCtx`].
    #[must_use]
    pub(crate) fn as_abi_ctx(&self) -> MandrillIdentityAuthCtx {
        MandrillIdentityAuthCtx {
            is_authenticated: u32::from(self.is_authenticated),
            grant_mask: self.grant_mask,
            policy_revision: self.policy_revision,
            user_id: BorrowedSlice::from_slice(self.user_id.as_bytes()),
            concurrency_stamp: BorrowedSlice::from_slice(self.concurrency_stamp.as_bytes()),
            csrf_token: BorrowedSlice::from_slice(self.csrf_token.as_bytes()),
        }
    }
}

/// Owned result from role CRUD / claim / seed mutations.
#[derive(Clone, Debug)]
pub struct IdentityRoleOutcome {
    /// Stable role UUID text.
    pub(crate) role_id: String,
    /// Current `ConcurrencyStamp` after optimistic-lock update.
    pub(crate) concurrency_stamp: String,
}

/// Live DB authorization check request enforcing TOCTOU revision, RBAC role claims, and CSRF.
#[derive(Clone, Debug)]
pub struct IdentityAuthorizeRequest {
    /// Authenticated user UUID text.
    pub(crate) user_id: String,
    /// Expected `policy_revision` captured at authentication (revalidated against live DB!).
    pub(crate) expected_revision: u64,
    /// Optional required permission value checked against live `effect_identity_role_claims`.
    pub(crate) required_permission: Option<String>,
    /// Optional required role name checked against live `effect_identity_user_roles`.
    pub(crate) required_role: Option<String>,
    /// Whether the operation requires an unexpired `RecentSelfGrant` window.
    pub(crate) require_recent_auth: bool,
    /// HTTP method (`GET`, `POST`, `PUT`, `PATCH`, `DELETE`, etc.).
    pub(crate) method: String,
    /// Request URI path (bound into `ProtectedRequestGrant` CSRF proof on mutating methods).
    pub(crate) uri: String,
    /// Active session ID (required when validating `RecentSelfGrant` or `ProtectedRequestGrant`).
    pub(crate) session_id: Option<String>,
    /// Caller-supplied CSRF token (required on mutating HTTP methods!).
    pub(crate) csrf_token: Option<String>,
}

/// Decrypted authenticated session & flash cookie payload.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct SessionCookieData {
    /// Arbitrary authenticated key/value session entries.
    pub(crate) values: BTreeMap<String, String>,
    /// FIFO flash message queue.
    pub(crate) flashes: VecDeque<String>,
}

/// Active configured identity instance bound to one Turso pool and validated config.
struct ConfiguredIdentity {
    /// Underlying Turso pool shared with `SqlSubsystemState`.
    pool: TursoPool,
    /// Canonical `effect_server_identity::SqlxIdentityStore`.
    store: SqlxIdentityStore,
    /// Validated caller-supplied identity & crypto configuration.
    config: IdentityRuntimeConfig,
    /// Derived 32-byte encryption key for Encrypt-then-MAC session/flash cookies.
    cookie_enc_key: [u8; SHA256_DIGEST_BYTES],
    /// Derived 32-byte MAC key for Encrypt-then-MAC session/flash cookies.
    cookie_mac_key: [u8; SHA256_DIGEST_BYTES],
    /// Derived 32-byte HMAC key for auth session cookie tokens.
    auth_mac_key: [u8; SHA256_DIGEST_BYTES],
    /// Derived 32-byte HMAC key for method+URI-bound CSRF tokens.
    csrf_mac_key: [u8; SHA256_DIGEST_BYTES],
}

impl ConfiguredIdentity {
    /// Build a fresh `MandrillUserManager` over `self.store` using caller's PBKDF2 config.
    fn user_manager(&self) -> Result<MandrillUserManager, MandrillStatus> {
        let hasher_opts = PasswordHasherOptions::new(self.config.pbkdf2_iterations)
            .map_err(|_| MandrillStatus::InvalidConfig)?;
        let hasher = DefaultPasswordHasher::with_options_and_random(hasher_opts, OsRandomBytes);
        UserManager::with_components_and_error_describer(
            self.store.clone(),
            DefaultUserValidator::new(),
            hasher,
            DefaultPasswordValidator::new(),
            UpperInvariantLookupNormalizer::new(),
            DefaultIdentityErrorDescriber,
        )
        .with_utc_now(OffsetDateTime::now_utc)
        .with_password_work_limit(self.config.password_concurrency)
        .map_err(|_| MandrillStatus::InvalidConfig)?
        .with_options(IdentityOptions::default())
        .map_err(|_| MandrillStatus::InvalidConfig)
    }

    /// Build a fresh `MandrillSignInManager` over `self.user_manager()`.
    fn sign_in_manager(&self) -> Result<MandrillSignInManager, MandrillStatus> {
        let users = self.user_manager()?;
        Ok(SignInManager::new(users)
            .with_authenticator_token_provider(AuthenticatorTokenProvider::new())
            .with_sign_in_policy(NamedAccountAdmission)
            .with_authentication_scheme("Mandrill.Identity"))
    }

    /// Build a fresh `MandrillRoleManager` over `self.store`.
    fn role_manager(&self) -> MandrillRoleManager {
        RoleManager::with_components(
            self.store.clone(),
            DefaultRoleValidator::new(),
            DefaultIdentityErrorDescriber,
        )
        .with_lookup_normalizer(UpperInvariantLookupNormalizer::new())
    }
}

/// Hardened identity subsystem state funded by `REGION_IDENTITY`.
pub struct IdentitySubsystemState {
    /// Whether `REGION_IDENTITY` was budgeted (`identity_bytes > 0`).
    enabled: bool,
    /// Set during shutdown to reject new operations deterministically.
    closed: AtomicBool,
    /// Monotonic non-zero ID generator for retained async operation outcomes.
    next_id: AtomicU64,
    /// Active configured identity instance (initialized via `initialize_async`).
    active: Mutex<Option<Arc<ConfiguredIdentity>>>,
    /// Retained authentication outcomes keyed by `outcome_id` for zero-JSON C-ABI reads.
    auth_outcomes: Mutex<HashMap<u64, Arc<IdentityAuthOutcome>>>,
}

impl IdentitySubsystemState {
    /// Construct a new identity subsystem state (`enabled == (cfg.identity_bytes > 0)`).
    #[must_use]
    pub(crate) fn new(enabled: bool) -> Self {
        Self {
            enabled,
            closed: AtomicBool::new(false),
            next_id: AtomicU64::new(1),
            active: Mutex::new(None),
            auth_outcomes: Mutex::new(HashMap::new()),
        }
    }

    /// Check enabled and open invariants.
    fn check_active(&self) -> Result<(), MandrillStatus> {
        if !self.enabled {
            return Err(MandrillStatus::SubsystemDisabled);
        }
        if self.closed.load(Ordering::Acquire) {
            return Err(MandrillStatus::Closed);
        }
        Ok(())
    }

    /// Retrieve the initialized [`ConfiguredIdentity`] or return `InvalidConfig` / `Closed`.
    fn configured(&self) -> Result<Arc<ConfiguredIdentity>, MandrillStatus> {
        self.check_active()?;
        self.active
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .as_ref()
            .map(Arc::clone)
            .ok_or(MandrillStatus::InvalidConfig)
    }

    /// Allocate the next monotonic non-zero outcome ID.
    fn alloc_id(&self) -> u64 {
        self.next_id.fetch_add(1, Ordering::Relaxed)
    }

    /// Initialize `SqlxIdentityStore`, apply `effect_server_identity` migrations
    /// (`202610090001_identity.sql`) + session/antiforgery tables, and bind the subsystem.
    ///
    /// # Errors
    /// Returns [`MandrillStatus`] if disabled, config invalid, foreign keys disabled on `pool`,
    /// or migration execution fails.
    pub(crate) async fn initialize_async(
        &self,
        pool: TursoPool,
        config: IdentityRuntimeConfig,
    ) -> Result<(), MandrillStatus> {
        self.check_active()?;
        config.validate()?;

        let cookie_enc_key = hmac_sha256(&config.signing_key, HKDF_ENC_LABEL);
        let cookie_mac_key = hmac_sha256(&config.signing_key, HKDF_MAC_LABEL);
        let auth_mac_key = hmac_sha256(&config.signing_key, HKDF_AUTH_LABEL);
        let csrf_mac_key = hmac_sha256(&config.signing_key, HKDF_CSRF_LABEL);
        let store = initialize_identity_store(&pool, config.challenge_capacity).await?;

        let configured = Arc::new(ConfiguredIdentity {
            pool,
            store,
            config,
            cookie_enc_key,
            cookie_mac_key,
            auth_mac_key,
            csrf_mac_key,
        });

        let installed = {
            let mut guard = self.active.lock().unwrap_or_else(PoisonError::into_inner);
            let ok = if self.closed.load(Ordering::Acquire) {
                false
            } else {
                *guard = Some(configured);
                true
            };
            drop(guard);
            ok
        };
        if !installed {
            return Err(MandrillStatus::Closed);
        }
        Ok(())
    }

    /// Create ONLY an unprivileged user account via `identity_rs` (`UserManager::create_with_password`).
    ///
    /// NEVER assigns admin/privileged roles and NEVER mints an authenticated session cookie.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidArg`] on malformed username/email, [`MandrillStatus::Conflict`]
    /// on duplicate username/email or password policy rejection, or [`MandrillStatus::IoError`] /
    /// [`MandrillStatus::ProtocolError`] on persistence failure.
    pub(crate) async fn signup_async(
        &self,
        username: &str,
        email: Option<&str>,
        password: &str,
    ) -> Result<IdentityAuthOutcome, MandrillStatus> {
        let cfg = self.configured()?;
        let parsed_name = UserName::parse(username.trim()).map_err(|_| MandrillStatus::InvalidArg)?;
        let mut user = IdentityUser::with_user_name(parsed_name);
        if let Some(raw_email) = email {
            let trimmed = raw_email.trim();
            if !trimmed.is_empty() {
                let parsed_email =
                    EmailAddress::parse(trimmed).map_err(|_| MandrillStatus::InvalidArg)?;
                user = user.with_email(Some(parsed_email));
            }
        }

        let users = cfg.user_manager()?;
        let created = users
            .create_with_password(user, password)
            .await
            .map_err(|res| map_identity_result_error(&res))?;
        drop(users);

        let claims_options = ClaimsIdentityOptions::default();
        let (_principal, rev_uuid) =
            build_principal_with_role_claims_and_revision(&cfg.store, &created, &claims_options)
                .await
                .map_err(|_| MandrillStatus::InternalDefect)?;
        drop(cfg);

        Ok(IdentityAuthOutcome {
            is_authenticated: false,
            grant_mask: 0,
            policy_revision: policy_revision_from_uuid(rev_uuid),
            user_id: created.id().to_string(),
            username: created
                .user_name()
                .map_or_else(String::new, |u| u.as_str().to_owned()),
            concurrency_stamp: created.concurrency_stamp().as_str().to_owned(),
            session_id: String::new(),
            csrf_token: String::new(),
            set_cookie: None,
            roles: Vec::new(),
            permissions: Vec::new(),
        })
    }

    /// Authenticate username/password via `identity_rs` (`SignInManager`), persist a durable
    /// session + antiforgery secret in Turso, and mint signed `Set-Cookie` + `SelfGrant | RecentSelfGrant`.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::Unauthorized`] on invalid credentials or locked-out account.
    pub(crate) async fn login_async(
        &self,
        username: &str,
        password: &str,
        persistent: bool,
    ) -> Result<IdentityAuthOutcome, MandrillStatus> {
        let cfg = self.configured()?;
        if username.trim().is_empty() || password.is_empty() {
            return Err(MandrillStatus::Unauthorized);
        }

        let sign_in = cfg.sign_in_manager()?;
        let session_result = sign_in
            .password_sign_in_session_by_name(
                username.trim(),
                password,
                persistent,
                cfg.config.lockout_on_failure,
            )
            .await
            .map_err(|_| MandrillStatus::Unauthorized)?;
        drop(sign_in);

        let Some(completed) = session_result.completed() else {
            return Err(MandrillStatus::Unauthorized);
        };

        // Reload live user from authoritative store and verify stamps match completed proof.
        let user = cfg
            .store
            .find_user_by_id(&completed.user().id())
            .await
            .map_err(|err| map_store_error(&err))?
            .ok_or(MandrillStatus::Unauthorized)?;
        if user.security_stamp() != completed.user().security_stamp()
            || user.concurrency_stamp() != completed.user().concurrency_stamp()
        {
            return Err(MandrillStatus::Conflict);
        }

        let (session_id, set_cookie, csrf_token) =
            persist_login_session(&cfg, &user, persistent).await?;

        let outcome = build_live_auth_outcome(
            &cfg,
            &user,
            session_id,
            true,
            csrf_token,
            Some(set_cookie),
        )
        .await;
        drop(cfg);
        outcome
    }

    /// Revoke an active session in Turso and return a clearing `Set-Cookie` header.
    ///
    /// # Errors
    /// Returns [`MandrillStatus`] if the subsystem is disabled/uninitialized or database update fails.
    pub(crate) async fn logout_async(
        &self,
        cookie_header_or_token: &str,
    ) -> Result<String, MandrillStatus> {
        let cfg = self.configured()?;
        if let Some((session_id, raw_secret)) =
            extract_and_verify_session_token(&cfg, cookie_header_or_token)
        {
            let token_hash = sha256_hex(raw_secret.as_bytes());
            let _ = sqlx::query(
                "UPDATE effect_identity_sessions SET revoked = 1 \
                 WHERE session_id = ?1 AND token_hash = ?2",
            )
            .bind(&session_id)
            .bind(&token_hash)
            .execute(&cfg.pool)
            .await
            .map_err(|_| MandrillStatus::IoError)?;

            let _ = sqlx::query("DELETE FROM effect_identity_antiforgery WHERE session_id = ?1")
                .bind(&session_id)
                .execute(&cfg.pool)
                .await;
        }
        Ok(format_clear_cookie(&cfg.config.auth_cookie_name, cfg.config.cookie_secure))
    }

    /// Authenticate a request from its `Cookie` or `Authorization: Bearer` header against live DB
    /// sessions, reload `effect_identity_users` + `effect_identity_role_claims`, and return live
    /// `policy_revision`, `ConcurrencyStamp`, and grant bitmask.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::Unauthorized`] on missing, tampered, expired, revoked, or
    /// security-stamp-mismatched sessions.
    pub(crate) async fn authenticate_request_async(
        &self,
        cookie_or_bearer: &str,
        request_method: &str,
        request_uri: &str,
    ) -> Result<IdentityAuthOutcome, MandrillStatus> {
        let cfg = self.configured()?;
        let (session_id, raw_secret) = extract_and_verify_session_token(&cfg, cookie_or_bearer)
            .ok_or(MandrillStatus::Unauthorized)?;
        let token_hash = sha256_hex(raw_secret.as_bytes());
        let now_ts = OffsetDateTime::now_utc().unix_timestamp();

        let row = sqlx::query(
            "SELECT s.user_id, s.security_stamp, s.recent_auth_at, s.expires_at, s.revoked, a.csrf_secret \
             FROM effect_identity_sessions s \
             LEFT JOIN effect_identity_antiforgery a ON a.session_id = s.session_id \
             WHERE s.session_id = ?1 AND s.token_hash = ?2 LIMIT 1",
        )
        .bind(&session_id)
        .bind(&token_hash)
        .fetch_optional(&cfg.pool)
        .await
        .map_err(|_| MandrillStatus::IoError)?
        .ok_or(MandrillStatus::Unauthorized)?;

        let user_id_str: String = row.try_get(0).map_err(|_| MandrillStatus::ProtocolError)?;
        let recorded_stamp: String = row.try_get(1).map_err(|_| MandrillStatus::ProtocolError)?;
        let recent_auth_at: i64 = row.try_get(2).map_err(|_| MandrillStatus::ProtocolError)?;
        let expires_at: i64 = row.try_get(3).map_err(|_| MandrillStatus::ProtocolError)?;
        let revoked: i64 = row.try_get(4).map_err(|_| MandrillStatus::ProtocolError)?;
        let csrf_secret: Option<String> =
            row.try_get(5).map_err(|_| MandrillStatus::ProtocolError)?;

        if revoked != 0 || expires_at <= now_ts {
            return Err(MandrillStatus::Unauthorized);
        }

        let user_id = UserId::parse(&user_id_str).map_err(|_| MandrillStatus::Unauthorized)?;
        let user = cfg
            .store
            .find_user_by_id(&user_id)
            .await
            .map_err(|err| map_store_error(&err))?
            .ok_or(MandrillStatus::Unauthorized)?;

        // Fail closed immediately if SecurityStamp rotated since session creation.
        if !ct_eq(
            user.security_stamp().as_str().as_bytes(),
            recorded_stamp.as_bytes(),
        ) {
            return Err(MandrillStatus::Unauthorized);
        }

        let is_recent = now_ts.saturating_sub(recent_auth_at) <= cfg.config.recent_auth_window_secs
            && recent_auth_at <= now_ts;
        let csrf_token = csrf_secret.map_or_else(String::new, |secret| {
            compute_csrf_proof(
                &cfg.csrf_mac_key,
                &secret,
                &session_id,
                &user_id_str,
                request_method,
                request_uri,
            )
        });

        let outcome =
            build_live_auth_outcome(&cfg, &user, session_id, is_recent, csrf_token, None).await;
        drop(cfg);
        outcome
    }

    /// Mint a method+URI-bound `ProtectedRequestGrant` CSRF token for a live session and target.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::Unauthorized`] if the session is absent, revoked, or expired.
    pub(crate) async fn issue_csrf_token_async(
        &self,
        session_id: &str,
        user_id: &str,
        method: &str,
        uri: &str,
    ) -> Result<String, MandrillStatus> {
        let cfg = self.configured()?;
        let now_ts = OffsetDateTime::now_utc().unix_timestamp();
        let row = sqlx::query(
            "SELECT a.csrf_secret, s.revoked, s.expires_at \
             FROM effect_identity_antiforgery a \
             JOIN effect_identity_sessions s ON s.session_id = a.session_id \
             WHERE a.session_id = ?1 AND a.user_id = ?2 LIMIT 1",
        )
        .bind(session_id)
        .bind(user_id)
        .fetch_optional(&cfg.pool)
        .await
        .map_err(|_| MandrillStatus::IoError)?
        .ok_or(MandrillStatus::Unauthorized)?;

        let csrf_secret: String = row.try_get(0).map_err(|_| MandrillStatus::ProtocolError)?;
        let revoked: i64 = row.try_get(1).map_err(|_| MandrillStatus::ProtocolError)?;
        let expires_at: i64 = row.try_get(2).map_err(|_| MandrillStatus::ProtocolError)?;
        if revoked != 0 || expires_at <= now_ts {
            return Err(MandrillStatus::Unauthorized);
        }
        Ok(compute_csrf_proof(
            &cfg.csrf_mac_key,
            &csrf_secret,
            session_id,
            user_id,
            method,
            uri,
        ))
    }

    /// Perform live DB authorization with:
    /// - Live user + `effect_identity_user_roles` + `effect_identity_role_claims` reload
    /// - Strict TOCTOU `policy_revision` revalidation (`Conflict` on mismatch!)
    /// - Optional `RecentSelfGrant` freshness check
    /// - Mandatory method+URI-bound `ProtectedRequestGrant` CSRF verification on mutating methods
    /// - Real `identity_rs::RoleClaimAuthorizationPolicy` evaluation (`Ok`/`Unauthorized`/`Forbidden`).
    ///
    /// # Errors
    /// Returns `Unauthorized`, `Forbidden`, `Conflict` (stale revision), or storage error status.
    pub(crate) async fn authorize_live_async(
        &self,
        req: &IdentityAuthorizeRequest,
    ) -> Result<u64, MandrillStatus> {
        let cfg = self.configured()?;
        if req.expected_revision == 0 {
            return Err(MandrillStatus::Conflict);
        }
        let user_id = UserId::parse(req.user_id.trim()).map_err(|_| MandrillStatus::Unauthorized)?;
        let user = cfg
            .store
            .find_user_by_id(&user_id)
            .await
            .map_err(|err| map_store_error(&err))?
            .ok_or(MandrillStatus::Unauthorized)?;

        let claims_options = ClaimsIdentityOptions::default();
        let (principal, rev_uuid) =
            build_principal_with_role_claims_and_revision(&cfg.store, &user, &claims_options)
                .await
                .map_err(|_| MandrillStatus::InternalDefect)?;
        let live_revision = policy_revision_from_uuid(rev_uuid);

        let now_ts = OffsetDateTime::now_utc().unix_timestamp();

        // Enforce RecentSelfGrant freshness window when requested.
        if req.require_recent_auth {
            let sid = req
                .session_id
                .as_deref()
                .filter(|s| !s.is_empty())
                .ok_or(MandrillStatus::Unauthorized)?;
            verify_recent_auth_session(&cfg, sid, &user, now_ts).await?;
        }

        // Enforce method+URI-bound ProtectedRequestGrant CSRF check on all mutating HTTP methods.
        if is_mutating_http_method(&req.method) {
            let sid = req
                .session_id
                .as_deref()
                .filter(|s| !s.is_empty())
                .ok_or(MandrillStatus::Forbidden)?;
            let supplied_csrf = req
                .csrf_token
                .as_deref()
                .filter(|t| !t.is_empty())
                .ok_or(MandrillStatus::Forbidden)?;
            verify_protected_request_csrf(
                &cfg,
                sid,
                &user_id.to_string(),
                &req.method,
                &req.uri,
                supplied_csrf,
                now_ts,
            )
            .await?;
        }
        drop(cfg);

        // Evaluate real RoleClaimAuthorizationPolicy over live principal + effect_identity_role_claims.
        let mut policy = RoleClaimAuthorizationPolicy::require_authenticated_user();
        if let Some(perm) = req
            .required_permission
            .as_deref()
            .filter(|p| !p.trim().is_empty())
        {
            policy = policy.with_requirement(AuthorizationRequirement::Permission {
                claim_type: DEFAULT_PERMISSION_CLAIM_TYPE.to_owned(),
                permission: perm.to_owned(),
            });
        }
        if let Some(role) = req
            .required_role
            .as_deref()
            .filter(|r| !r.trim().is_empty())
        {
            let normalized = UpperInvariantLookupNormalizer::new()
                .normalize_name(Some(role.trim()))
                .ok_or(MandrillStatus::InvalidArg)?;
            policy = policy.with_requirement(AuthorizationRequirement::Role(normalized));
        }

        match policy.authorize(Some(&principal)).await {
            AuthorizationDecision::Allowed => {
                // Live DB TOCTOU revision check: fail with Conflict if role/claim/stamp drifted.
                if live_revision != req.expected_revision {
                    return Err(MandrillStatus::Conflict);
                }
                Ok(live_revision)
            }
            AuthorizationDecision::Challenged => Err(MandrillStatus::Unauthorized),
            AuthorizationDecision::Forbidden => Err(MandrillStatus::Forbidden),
        }
    }

    /// Create a new role via `identity_rs::RoleManager::create`.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidArg`] on empty/invalid name or [`MandrillStatus::Conflict`]
    /// if the role already exists.
    pub(crate) async fn create_role_async(
        &self,
        role_name: &str,
    ) -> Result<IdentityRoleOutcome, MandrillStatus> {
        let cfg = self.configured()?;
        let parsed = UserName::parse(role_name.trim()).map_err(|_| MandrillStatus::InvalidArg)?;
        let roles = cfg.role_manager();
        drop(cfg);
        let created = roles
            .create(parsed)
            .await
            .map_err(|res| map_identity_result_error(&res))?;
        drop(roles);
        Ok(role_to_outcome(&created))
    }

    /// Add a claim to an existing role in `effect_identity_role_claims` with `ConcurrencyStamp`
    /// optimistic locking and stamp refresh.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::NotFound`] if role is absent or [`MandrillStatus::Conflict`] on
    /// stale `expected_concurrency_stamp`.
    pub(crate) async fn add_role_claim_async(
        &self,
        role_id_str: &str,
        expected_concurrency_stamp: &str,
        claim_type: &str,
        claim_value: &str,
    ) -> Result<IdentityRoleOutcome, MandrillStatus> {
        let cfg = self.configured()?;
        let role_id = RoleId::parse(role_id_str.trim()).map_err(|_| MandrillStatus::InvalidArg)?;
        let parsed_type = ClaimType::parse(claim_type.trim()).map_err(|_| MandrillStatus::InvalidArg)?;
        let parsed_val = ClaimValue::parse(claim_value).map_err(|_| MandrillStatus::InvalidArg)?;
        let claim = IdentityClaim::new(parsed_type, parsed_val);

        let roles = cfg.role_manager();
        drop(cfg);
        let current = roles
            .find_by_id(&role_id)
            .await
            .map_err(|res| map_identity_result_error(&res))?
            .ok_or(MandrillStatus::NotFound)?;

        if !expected_concurrency_stamp.is_empty()
            && !ct_eq(
                current.concurrency_stamp().as_str().as_bytes(),
                expected_concurrency_stamp.as_bytes(),
            )
        {
            return Err(MandrillStatus::Conflict);
        }

        let res = roles.add_claim(&current, claim).await;
        if !res.succeeded() {
            return Err(map_identity_result_error(&res));
        }
        // Optimistic-lock stamp refresh via RoleManager::update (verifies stamp in SQL too).
        let refreshed = roles
            .update(current)
            .await
            .map_err(|res| map_identity_result_error(&res))?;
        drop(roles);
        Ok(role_to_outcome(&refreshed))
    }

    /// List all roles ordered by `normalized_name ASC` as `(role_id, name, concurrency_stamp)`.
    ///
    /// Loads every role aggregate strictly through `SqlxIdentityStore::find_role_by_id`.
    pub(crate) async fn list_roles_async(
        &self,
    ) -> Result<Vec<(String, String, String)>, MandrillStatus> {
        let cfg = self.configured()?;
        let rows = sqlx::query(
            "SELECT id FROM effect_identity_roles ORDER BY normalized_name ASC",
        )
        .fetch_all(&cfg.pool)
        .await
        .map_err(|_| MandrillStatus::IoError)?;

        let mut out = Vec::with_capacity(rows.len());
        for row in rows {
            let id_str: String = row.try_get(0).map_err(|_| MandrillStatus::ProtocolError)?;
            let role_id = RoleId::parse(&id_str).map_err(|_| MandrillStatus::ProtocolError)?;
            if let Some(role) = cfg
                .store
                .find_role_by_id(&role_id)
                .await
                .map_err(|err| map_store_error(&err))?
            {
                let name = role
                    .name()
                    .map_or_else(String::new, |n| n.as_str().to_owned());
                out.push((
                    role.id().to_string(),
                    name,
                    role.concurrency_stamp().as_str().to_owned(),
                ));
            }
        }
        drop(cfg);
        Ok(out)
    }

    /// List all users ordered by `normalized_user_name ASC` as
    /// `(user_id, username, locked_out, concurrency_stamp)`.
    ///
    /// Loads every user aggregate strictly through `SqlxIdentityStore::find_user_by_id`.
    pub(crate) async fn list_users_async(
        &self,
    ) -> Result<Vec<(String, String, bool, String)>, MandrillStatus> {
        let cfg = self.configured()?;
        let rows = sqlx::query(
            "SELECT id FROM effect_identity_users ORDER BY normalized_user_name ASC",
        )
        .fetch_all(&cfg.pool)
        .await
        .map_err(|_| MandrillStatus::IoError)?;

        let now = OffsetDateTime::now_utc();
        let mut out = Vec::with_capacity(rows.len());
        for row in rows {
            let id_str: String = row.try_get(0).map_err(|_| MandrillStatus::ProtocolError)?;
            let user_id = UserId::parse(&id_str).map_err(|_| MandrillStatus::ProtocolError)?;
            if let Some(user) = cfg
                .store
                .find_user_by_id(&user_id)
                .await
                .map_err(|err| map_store_error(&err))?
            {
                let username = user
                    .user_name()
                    .map_or_else(String::new, |u| u.as_str().to_owned());
                let locked_out = user.lockout_end().is_some_and(|end| end > now);
                out.push((
                    user.id().to_string(),
                    username,
                    locked_out,
                    user.concurrency_stamp().as_str().to_owned(),
                ));
            }
        }
        drop(cfg);
        Ok(out)
    }

    /// Rename an existing role via `RoleManager::set_role_name` + `RoleManager::update`
    /// with `ConcurrencyStamp` optimistic locking and stamp rotation.
    pub(crate) async fn rename_role_async(
        &self,
        role_id_str: &str,
        expected_stamp: &str,
        new_name: &str,
    ) -> Result<IdentityRoleOutcome, MandrillStatus> {
        let cfg = self.configured()?;
        let role_id = RoleId::parse(role_id_str.trim()).map_err(|_| MandrillStatus::InvalidArg)?;
        let parsed_name =
            UserName::parse(new_name.trim()).map_err(|_| MandrillStatus::InvalidArg)?;
        let roles = cfg.role_manager();
        drop(cfg);

        let current = roles
            .find_by_id(&role_id)
            .await
            .map_err(|res| map_identity_result_error(&res))?
            .ok_or(MandrillStatus::NotFound)?;

        if !expected_stamp.is_empty()
            && !ct_eq(
                current.concurrency_stamp().as_str().as_bytes(),
                expected_stamp.as_bytes(),
            )
        {
            return Err(MandrillStatus::Conflict);
        }

        let renamed = roles
            .set_role_name(current, parsed_name)
            .map_err(|res| map_identity_result_error(&res))?;
        let updated = roles
            .update(renamed)
            .await
            .map_err(|res| map_identity_result_error(&res))?;
        drop(roles);
        Ok(role_to_outcome(&updated))
    }

    /// Delete an existing role via `RoleManager::delete` with `ConcurrencyStamp` verification.
    pub(crate) async fn delete_role_async(
        &self,
        role_id_str: &str,
        expected_stamp: &str,
    ) -> Result<(), MandrillStatus> {
        let cfg = self.configured()?;
        let role_id = RoleId::parse(role_id_str.trim()).map_err(|_| MandrillStatus::InvalidArg)?;
        let roles = cfg.role_manager();
        drop(cfg);

        let current = roles
            .find_by_id(&role_id)
            .await
            .map_err(|res| map_identity_result_error(&res))?
            .ok_or(MandrillStatus::NotFound)?;

        if !expected_stamp.is_empty()
            && !ct_eq(
                current.concurrency_stamp().as_str().as_bytes(),
                expected_stamp.as_bytes(),
            )
        {
            return Err(MandrillStatus::Conflict);
        }

        let res = roles.delete(&current).await;
        if !res.succeeded() {
            return Err(map_identity_result_error(&res));
        }
        drop(roles);
        Ok(())
    }

    /// Remove a claim from an existing role in `effect_identity_role_claims` with
    /// `ConcurrencyStamp` optimistic locking and stamp refresh.
    pub(crate) async fn remove_role_claim_async(
        &self,
        role_id_str: &str,
        expected_stamp: &str,
        claim_type: &str,
        claim_value: &str,
    ) -> Result<IdentityRoleOutcome, MandrillStatus> {
        let cfg = self.configured()?;
        let role_id = RoleId::parse(role_id_str.trim()).map_err(|_| MandrillStatus::InvalidArg)?;
        let parsed_type =
            ClaimType::parse(claim_type.trim()).map_err(|_| MandrillStatus::InvalidArg)?;
        let parsed_val = ClaimValue::parse(claim_value).map_err(|_| MandrillStatus::InvalidArg)?;
        let claim = IdentityClaim::new(parsed_type, parsed_val);

        let roles = cfg.role_manager();
        drop(cfg);
        let current = roles
            .find_by_id(&role_id)
            .await
            .map_err(|res| map_identity_result_error(&res))?
            .ok_or(MandrillStatus::NotFound)?;

        if !expected_stamp.is_empty()
            && !ct_eq(
                current.concurrency_stamp().as_str().as_bytes(),
                expected_stamp.as_bytes(),
            )
        {
            return Err(MandrillStatus::Conflict);
        }

        let res = roles.remove_claim(&current, &claim).await;
        if !res.succeeded() {
            return Err(map_identity_result_error(&res));
        }
        let refreshed = roles
            .update(current)
            .await
            .map_err(|res| map_identity_result_error(&res))?;
        drop(roles);
        Ok(role_to_outcome(&refreshed))
    }

    /// Assign an ALREADY-EXISTING role to `user_id_str` without ever auto-creating missing roles.
    ///
    /// Verifies role existence via `RoleManager::find_by_name` (`NotFound` if absent), fetches
    /// the user's live `ConcurrencyStamp`, and delegates to [`Self::assign_user_role_async`].
    pub(crate) async fn assign_existing_user_role_async(
        &self,
        user_id_str: &str,
        role_name: &str,
    ) -> Result<(String, u64), MandrillStatus> {
        let trimmed_role = role_name.trim();
        let parsed_role = UserName::parse(trimmed_role).map_err(|_| MandrillStatus::InvalidArg)?;
        let role_exists = {
            let cfg = self.configured()?;
            let roles = cfg.role_manager();
            drop(cfg);
            roles
                .find_by_name(parsed_role)
                .await
                .map_err(|res| map_identity_result_error(&res))?
                .is_some()
        };
        if !role_exists {
            return Err(MandrillStatus::NotFound);
        }
        let stamp = self.user_concurrency_stamp_async(user_id_str).await?;
        self.assign_user_role_async(user_id_str, &stamp, trimmed_role)
            .await
    }

    /// Add a direct user claim in `effect_identity_user_claims` via `UserManager::add_claim`.
    pub(crate) async fn add_user_claim_async(
        &self,
        user_id_str: &str,
        claim_type: &str,
        claim_value: &str,
    ) -> Result<(), MandrillStatus> {
        let cfg = self.configured()?;
        let user_id = UserId::parse(user_id_str.trim()).map_err(|_| MandrillStatus::InvalidArg)?;
        let parsed_type =
            ClaimType::parse(claim_type.trim()).map_err(|_| MandrillStatus::InvalidArg)?;
        let parsed_val = ClaimValue::parse(claim_value).map_err(|_| MandrillStatus::InvalidArg)?;
        let claim = IdentityClaim::new(parsed_type, parsed_val);

        let users = cfg.user_manager()?;
        drop(cfg);
        let user = users
            .find_by_id(&user_id)
            .await
            .map_err(|res| map_identity_result_error(&res))?
            .ok_or(MandrillStatus::NotFound)?;
        let res = users.add_claim(&user, claim).await;
        if !res.succeeded() {
            return Err(map_identity_result_error(&res));
        }
        drop(users);
        Ok(())
    }

    /// Remove a direct user claim from `effect_identity_user_claims` via `UserManager::remove_claim`.
    pub(crate) async fn remove_user_claim_async(
        &self,
        user_id_str: &str,
        claim_type: &str,
        claim_value: &str,
    ) -> Result<(), MandrillStatus> {
        let cfg = self.configured()?;
        let user_id = UserId::parse(user_id_str.trim()).map_err(|_| MandrillStatus::InvalidArg)?;
        let parsed_type =
            ClaimType::parse(claim_type.trim()).map_err(|_| MandrillStatus::InvalidArg)?;
        let parsed_val = ClaimValue::parse(claim_value).map_err(|_| MandrillStatus::InvalidArg)?;
        let claim = IdentityClaim::new(parsed_type, parsed_val);

        let users = cfg.user_manager()?;
        drop(cfg);
        let user = users
            .find_by_id(&user_id)
            .await
            .map_err(|res| map_identity_result_error(&res))?
            .ok_or(MandrillStatus::NotFound)?;
        let res = users.remove_claim(&user, &claim).await;
        if !res.succeeded() {
            return Err(map_identity_result_error(&res));
        }
        drop(users);
        Ok(())
    }

    /// Verify username + password via `SignInManager::password_sign_in_session_by_name` without
    /// creating a new session or mutating cookies (for real step-up `RecentSelfGrant` checks).
    pub(crate) async fn verify_password_async(
        &self,
        username: &str,
        password: &str,
    ) -> Result<(), MandrillStatus> {
        let cfg = self.configured()?;
        if username.trim().is_empty() || password.is_empty() {
            return Err(MandrillStatus::Unauthorized);
        }
        let sign_in = cfg.sign_in_manager()?;
        let session_result = sign_in
            .password_sign_in_session_by_name(
                username.trim(),
                password,
                false,
                cfg.config.lockout_on_failure,
            )
            .await
            .map_err(|_| MandrillStatus::Unauthorized)?;
        drop(sign_in);
        drop(cfg);
        if session_result.completed().is_some() {
            Ok(())
        } else {
            Err(MandrillStatus::Unauthorized)
        }
    }

    /// Read the live `ConcurrencyStamp` for `user_id_str` from `SqlxIdentityStore`.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::NotFound`] if the user does not exist.
    pub(crate) async fn user_concurrency_stamp_async(
        &self,
        user_id_str: &str,
    ) -> Result<String, MandrillStatus> {
        let cfg = self.configured()?;
        let user_id = UserId::parse(user_id_str.trim()).map_err(|_| MandrillStatus::InvalidArg)?;
        let user = cfg
            .store
            .find_user_by_id(&user_id)
            .await
            .map_err(|err| map_store_error(&err))?
            .ok_or(MandrillStatus::NotFound)?;
        drop(cfg);
        Ok(user.concurrency_stamp().as_str().to_owned())
    }

    /// Assign a role to a user with `ConcurrencyStamp` optimistic locking & revision bump.
    ///
    /// Returns the refreshed `(concurrency_stamp, live_policy_revision)`.
    ///
    /// # Errors
    /// Returns `NotFound` if user/role absent or `Conflict` on stale `expected_concurrency_stamp`.
    pub(crate) async fn assign_user_role_async(
        &self,
        user_id_str: &str,
        expected_concurrency_stamp: &str,
        role_name: &str,
    ) -> Result<(String, u64), MandrillStatus> {
        self.mutate_user_role_async(user_id_str, expected_concurrency_stamp, role_name, true)
            .await
    }

    /// Ensure `user_id_str` holds `role_name`, assigning it (with optimistic locking & revision bump)
    /// only if not already a member so granting multiple permission claims on the same role is idempotent.
    pub(crate) async fn ensure_user_in_role_async(
        &self,
        user_id_str: &str,
        role_name: &str,
    ) -> Result<(), MandrillStatus> {
        let trimmed = role_name.trim();
        if trimmed.is_empty() {
            return Err(MandrillStatus::InvalidArg);
        }
        let user_id = UserId::parse(user_id_str.trim()).map_err(|_| MandrillStatus::InvalidArg)?;
        let (already_in_role, stamp) = {
            let cfg = self.configured()?;
            let user = cfg
                .store
                .find_user_by_id(&user_id)
                .await
                .map_err(|err| map_store_error(&err))?
                .ok_or(MandrillStatus::NotFound)?;
            let roles = cfg
                .store
                .get_user_roles(&user.id())
                .await
                .map_err(|err| map_store_error(&err))?;
            drop(cfg);
            let in_role = roles
                .iter()
                .any(|existing| existing.as_str().eq_ignore_ascii_case(trimmed));
            (in_role, user.concurrency_stamp().as_str().to_owned())
        };
        if already_in_role {
            return Ok(());
        }
        self.assign_user_role_async(user_id_str, &stamp, trimmed)
            .await
            .map(|_| ())
    }

    /// Revoke a role from a user with `ConcurrencyStamp` optimistic locking & revision bump.
    ///
    /// Returns the refreshed `(concurrency_stamp, live_policy_revision)`.
    ///
    /// # Errors
    /// Returns `NotFound` if user absent or `Conflict` on stale `expected_concurrency_stamp`.
    pub(crate) async fn revoke_user_role_async(
        &self,
        user_id_str: &str,
        expected_concurrency_stamp: &str,
        role_name: &str,
    ) -> Result<(String, u64), MandrillStatus> {
        self.mutate_user_role_async(user_id_str, expected_concurrency_stamp, role_name, false)
            .await
    }

    /// Shared optimistic-locked role assignment/revocation helper refreshing `ConcurrencyStamp`.
    async fn mutate_user_role_async(
        &self,
        user_id_str: &str,
        expected_concurrency_stamp: &str,
        role_name: &str,
        assign: bool,
    ) -> Result<(String, u64), MandrillStatus> {
        let cfg = self.configured()?;
        if role_name.trim().is_empty() {
            return Err(MandrillStatus::InvalidArg);
        }
        let user_id = UserId::parse(user_id_str.trim()).map_err(|_| MandrillStatus::InvalidArg)?;
        let users = cfg.user_manager()?;
        let user = users
            .find_by_id(&user_id)
            .await
            .map_err(|res| map_identity_result_error(&res))?
            .ok_or(MandrillStatus::NotFound)?;

        if !ct_eq(
            user.concurrency_stamp().as_str().as_bytes(),
            expected_concurrency_stamp.as_bytes(),
        ) {
            return Err(MandrillStatus::Conflict);
        }

        let res = if assign {
            users.add_to_role(&user, role_name.trim()).await
        } else {
            users.remove_from_role(&user, role_name.trim()).await
        };
        if !res.succeeded() {
            return Err(map_identity_result_error(&res));
        }

        // Atomically bump user ConcurrencyStamp (and validate SQL optimistic lock) via store.
        let refreshed = cfg
            .store
            .set_email(&user.id(), user.email().cloned())
            .await
            .map_err(|err| map_store_error(&err))?;

        let claims_options = ClaimsIdentityOptions::default();
        let (_principal, rev_uuid) =
            build_principal_with_role_claims_and_revision(&cfg.store, &refreshed, &claims_options)
                .await
                .map_err(|_| MandrillStatus::InternalDefect)?;
        drop(cfg);

        Ok((
            refreshed.concurrency_stamp().as_str().to_owned(),
            policy_revision_from_uuid(rev_uuid),
        ))
    }

    /// CLI-only explicit role & permission seed path (idempotent).
    ///
    /// Strictly refused with [`MandrillStatus::Forbidden`] unless `config.allow_cli_seed` is true
    /// (preventing unprivileged HTTP signup paths from ever minting roles or admin claims).
    ///
    /// # Errors
    /// Returns `Forbidden` when CLI seeding is disabled, `InvalidArg` on invalid names/claims,
    /// or persistence error status.
    pub(crate) async fn seed_role_and_claims_async(
        &self,
        role_name: &str,
        permission_claims: &[String],
    ) -> Result<IdentityRoleOutcome, MandrillStatus> {
        let cfg = self.configured()?;
        if !cfg.config.allow_cli_seed {
            return Err(MandrillStatus::Forbidden);
        }
        let parsed_name =
            UserName::parse(role_name.trim()).map_err(|_| MandrillStatus::InvalidArg)?;
        let roles = cfg.role_manager();
        drop(cfg);
        let role = match roles
            .find_by_name(parsed_name.clone())
            .await
            .map_err(|res| map_identity_result_error(&res))?
        {
            Some(existing) => existing,
            None => roles
                .create(parsed_name)
                .await
                .map_err(|res| map_identity_result_error(&res))?,
        };

        let existing_claims = roles
            .get_claims(&role)
            .await
            .map_err(|res| map_identity_result_error(&res))?;

        let perm_type = ClaimType::parse(DEFAULT_PERMISSION_CLAIM_TYPE)
            .map_err(|_| MandrillStatus::InternalDefect)?;
        for perm in permission_claims {
            let trimmed = perm.trim();
            if trimmed.is_empty() {
                return Err(MandrillStatus::InvalidArg);
            }
            let already_present = existing_claims.iter().any(|c| {
                c.claim_type().as_str() == DEFAULT_PERMISSION_CLAIM_TYPE
                    && c.claim_value().as_str() == trimmed
            });
            if !already_present {
                let claim_val = ClaimValue::parse(trimmed).map_err(|_| MandrillStatus::InvalidArg)?;
                let res = roles
                    .add_claim(&role, IdentityClaim::new(perm_type.clone(), claim_val))
                    .await;
                if !res.succeeded() {
                    return Err(map_identity_result_error(&res));
                }
            }
        }

        let refreshed = roles
            .update(role)
            .await
            .map_err(|res| map_identity_result_error(&res))?;
        drop(roles);
        Ok(role_to_outcome(&refreshed))
    }

    /// Decrypt and authenticate a session/flash cookie (`Cookie` header or raw value).
    ///
    /// # Errors
    /// Returns [`MandrillStatus::Unauthorized`] on tampered MAC, unknown version, or corrupt frame.
    pub(crate) fn session_read(
        &self,
        raw_cookie_header_or_value: &str,
    ) -> Result<SessionCookieData, MandrillStatus> {
        let cfg = self.configured()?;
        let cookie_val =
            extract_cookie_value(&cfg.config.session_cookie_name, raw_cookie_header_or_value)
                .ok_or(MandrillStatus::Unauthorized)?;
        let plaintext =
            decrypt_and_verify_cookie(&cfg.cookie_enc_key, &cfg.cookie_mac_key, &cookie_val)?;
        drop(cfg);
        decode_session_payload(&plaintext)
    }

    /// Encrypt and MAC `data` into a complete `Set-Cookie` header value (`HttpOnly; SameSite=Lax; Path=/`).
    ///
    /// # Errors
    /// Returns [`MandrillStatus`] if subsystem is disabled/uninitialized or CSPRNG fails.
    pub(crate) fn session_write(&self, data: &SessionCookieData) -> Result<String, MandrillStatus> {
        let cfg = self.configured()?;
        let plaintext = encode_session_payload(data)?;
        let token = encrypt_and_mac_cookie(&cfg.cookie_enc_key, &cfg.cookie_mac_key, &plaintext)?;
        Ok(format_session_set_cookie(&cfg.config, &token))
    }

    /// Push a flash message onto the encrypted cookie flash queue and return the updated `Set-Cookie`.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::InvalidArg`] on empty message or crypto/config error.
    pub(crate) fn session_flash_push(
        &self,
        raw_cookie: Option<&str>,
        message: &str,
    ) -> Result<String, MandrillStatus> {
        if message.is_empty() {
            return Err(MandrillStatus::InvalidArg);
        }
        let mut data = match raw_cookie {
            Some(raw) if !raw.trim().is_empty() => self.session_read(raw).unwrap_or_default(),
            Some(_) | None => SessionCookieData::default(),
        };
        data.flashes.push_back(message.to_owned());
        self.session_write(&data)
    }

    /// Pop the oldest flash message (FIFO) from the encrypted cookie and return `(flash, updated_set_cookie)`.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::Unauthorized`] if `raw_cookie` fails authentication.
    pub(crate) fn session_flash_pop(
        &self,
        raw_cookie: &str,
    ) -> Result<(Option<String>, String), MandrillStatus> {
        let mut data = self.session_read(raw_cookie)?;
        let popped = data.flashes.pop_front();
        let set_cookie = self.session_write(&data)?;
        Ok((popped, set_cookie))
    }

    /// Peek the oldest flash message (FIFO) from the encrypted session cookie without
    /// modifying or re-encrypting the cookie.
    ///
    /// Returns `Err(MandrillStatus::NotFound)` if `raw_cookie` is empty, fails authentication,
    /// or contains no queued flash messages.
    pub(crate) fn session_flash_peek(&self, raw_cookie: &str) -> Result<String, MandrillStatus> {
        let _ = self.configured()?;
        if raw_cookie.trim().is_empty() {
            return Err(MandrillStatus::NotFound);
        }
        let data = match self.session_read(raw_cookie) {
            Ok(decoded) => decoded,
            Err(MandrillStatus::Unauthorized) => return Err(MandrillStatus::NotFound),
            Err(other) => return Err(other),
        };
        data.flashes
            .front()
            .cloned()
            .ok_or(MandrillStatus::NotFound)
    }

    /// Submit `signup_async` onto Tokio as an `Effect` posting `MandrillEventKind::IdentityOpComplete`
    /// with `resource_id = outcome_id`.
    pub(crate) fn signup_submitted(
        self: &Arc<Self>,
        env: &Arc<MandrillRuntimeEnv>,
        rt_owner: &RuntimeOwner,
        username: String,
        email: Option<String>,
        password: String,
        op_id: u64,
    ) -> MandrillStatus {
        if let Err(status) = self.check_active() {
            return status;
        }
        let state = Arc::clone(self);
        spawn_identity_event_effect(env, rt_owner, async move {
            match state.signup_async(&username, email.as_deref(), &password).await {
                Ok(outcome) => state.store_auth_and_event(op_id, outcome),
                Err(status) => identity_complete_event(status, op_id, 0, 0),
            }
        })
    }

    /// Submit `login_async` onto Tokio as an `Effect` posting `MandrillEventKind::IdentityOpComplete`
    /// with `resource_id = outcome_id`.
    pub(crate) fn login_submitted(
        self: &Arc<Self>,
        env: &Arc<MandrillRuntimeEnv>,
        rt_owner: &RuntimeOwner,
        username: String,
        password: String,
        persistent: bool,
        op_id: u64,
    ) -> MandrillStatus {
        if let Err(status) = self.check_active() {
            return status;
        }
        let state = Arc::clone(self);
        spawn_identity_event_effect(env, rt_owner, async move {
            match state.login_async(&username, &password, persistent).await {
                Ok(outcome) => state.store_auth_and_event(op_id, outcome),
                Err(status) => identity_complete_event(status, op_id, 0, 0),
            }
        })
    }

    /// Submit `authenticate_request_async` onto Tokio as an `Effect` posting `IdentityOpComplete`.
    pub(crate) fn authenticate_request_submitted(
        self: &Arc<Self>,
        env: &Arc<MandrillRuntimeEnv>,
        rt_owner: &RuntimeOwner,
        cookie_or_bearer: String,
        method: String,
        uri: String,
        op_id: u64,
    ) -> MandrillStatus {
        if let Err(status) = self.check_active() {
            return status;
        }
        let state = Arc::clone(self);
        spawn_identity_event_effect(env, rt_owner, async move {
            match state
                .authenticate_request_async(&cookie_or_bearer, &method, &uri)
                .await
            {
                Ok(outcome) => state.store_auth_and_event(op_id, outcome),
                Err(status) => identity_complete_event(status, op_id, 0, 0),
            }
        })
    }

    /// Submit `authorize_live_async` onto Tokio as an `Effect` posting `IdentityOpComplete`
    /// with `resource_id = live_policy_revision`.
    pub(crate) fn authorize_live_submitted(
        self: &Arc<Self>,
        env: &Arc<MandrillRuntimeEnv>,
        rt_owner: &RuntimeOwner,
        req: IdentityAuthorizeRequest,
        op_id: u64,
    ) -> MandrillStatus {
        if let Err(status) = self.check_active() {
            return status;
        }
        let state = Arc::clone(self);
        spawn_identity_event_effect(env, rt_owner, async move {
            match state.authorize_live_async(&req).await {
                Ok(live_rev) => identity_complete_event(MandrillStatus::Ok, op_id, live_rev, 0),
                Err(status) => identity_complete_event(status, op_id, 0, 0),
            }
        })
    }

    /// Retain a shared reference to a stored [`IdentityAuthOutcome`] for zero-copy C-ABI access.
    ///
    /// # Errors
    /// Returns [`MandrillStatus::NotFound`] if `outcome_id` does not exist or was released.
    pub(crate) fn auth_outcome(
        &self,
        outcome_id: u64,
    ) -> Result<Arc<IdentityAuthOutcome>, MandrillStatus> {
        self.auth_outcomes
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .get(&outcome_id)
            .map(Arc::clone)
            .ok_or(MandrillStatus::NotFound)
    }

    /// Release a retained [`IdentityAuthOutcome`] handle.
    pub(crate) fn auth_outcome_release(&self, outcome_id: u64) -> MandrillStatus {
        let removed = self
            .auth_outcomes
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .remove(&outcome_id)
            .is_some();
        if removed {
            MandrillStatus::Ok
        } else {
            MandrillStatus::NotFound
        }
    }

    /// Deterministically clear all retained handles and release the active store on shutdown.
    pub(crate) fn clear_all(&self) {
        self.closed.store(true, Ordering::Release);
        self.auth_outcomes
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clear();
        *self.active.lock().unwrap_or_else(PoisonError::into_inner) = None;
    }

    /// Store `outcome` and construct its `IdentityOpComplete` event.
    fn store_auth_and_event(&self, op_id: u64, outcome: IdentityAuthOutcome) -> MandrillEvent {
        let rev = outcome.policy_revision;
        let outcome_id = self.alloc_id();
        let inserted = {
            let mut guard = self
                .auth_outcomes
                .lock()
                .unwrap_or_else(PoisonError::into_inner);
            if self.closed.load(Ordering::Acquire) {
                false
            } else {
                guard.insert(outcome_id, Arc::new(outcome));
                true
            }
        };
        if !inserted {
            return identity_complete_event(MandrillStatus::Closed, op_id, 0, 0);
        }
        identity_complete_event(MandrillStatus::Ok, op_id, outcome_id, rev)
    }
}

/// Construct `SqlxIdentityStore`, apply canonical `effect_server_identity` schema via
/// `effect_sql::SqlMigrator` (`SqlxIdentityStore::migration_step()`), and create auxiliary
/// session & antiforgery tables.
///
/// Honors applications that already composed `SqlxIdentityStore::migration_step()` into the
/// shared `_sqlx_migrations` journal (verifying `success = TRUE` and matching SHA-384 checksum),
/// and otherwise runs `effect_sql::SqlMigrator` against the explicit `_effect_identity_migrations`
/// schema journal so business migrations in `_sqlx_migrations` remain independently reversible.
async fn initialize_identity_store(
    pool: &TursoPool,
    challenge_capacity: NonZeroUsize,
) -> Result<SqlxIdentityStore, MandrillStatus> {
    let policy = IdentityStoragePolicy {
        challenge_capacity,
        utc_now: OffsetDateTime::now_utc,
    };
    let store = identity_store! {
        sqlx;
        pool: pool.clone(),
        policy: policy,
    }
    .map_err(|_| MandrillStatus::InvalidConfig)?;

    let identity_step = SqlxIdentityStore::migration_step();
    let shared_applied = check_identity_in_shared_sqlx_journal(
        pool,
        identity_step.up.version,
        identity_step.up.checksum.as_ref(),
    )
    .await?;

    if !shared_applied {
        let catalog = MigrationCatalog::new(IDENTITY_MIGRATION_JOURNAL, vec![identity_step])
            .map_err(|_| MandrillStatus::ProtocolError)?;
        let kernel = SqlKernel::new(pool.clone());
        let migrator = sql! { migrator; kernel: kernel, catalog: catalog, }
            .map_err(|_| MandrillStatus::ProtocolError)?;
        sql! { migrate_initialize; migrator: migrator, }
            .await
            .map_err(|_| MandrillStatus::ProtocolError)?;
        sql! { migrate_up; migrator: migrator, }
            .await
            .map_err(|_| MandrillStatus::ProtocolError)?;
        drop(migrator);
    }

    for stmt in AUXILIARY_IDENTITY_DDL_STATEMENTS {
        sqlx::query(*stmt)
            .execute(pool)
            .await
            .map_err(|_| MandrillStatus::ProtocolError)?;
    }
    Ok(store)
}

/// Check whether an application explicitly composed `SqlxIdentityStore::migration_step()`
/// (`version`, `expected_checksum`) into `_sqlx_migrations`.
///
/// Returns `Ok(true)` if cleanly applied with a matching SHA-384 checksum, `Ok(false)` if
/// `_sqlx_migrations` does not exist or does not contain `version`, and
/// `Err(MandrillStatus::ProtocolError)` if `version` is dirty (`success = FALSE`) or checksum-mismatched.
async fn check_identity_in_shared_sqlx_journal(
    pool: &TursoPool,
    version: i64,
    expected_checksum: &[u8],
) -> Result<bool, MandrillStatus> {
    let Ok(row_opt) = sqlx::query(
        "SELECT success, checksum FROM _sqlx_migrations WHERE version = ?1 LIMIT 1",
    )
    .bind(version)
    .fetch_optional(pool)
    .await
    else {
        // `_sqlx_migrations` has not been created on this database yet.
        return Ok(false);
    };
    let Some(row) = row_opt else {
        return Ok(false);
    };
    let success: bool = row.try_get(0).map_err(|_| MandrillStatus::ProtocolError)?;
    let checksum: Vec<u8> = row.try_get(1).map_err(|_| MandrillStatus::ProtocolError)?;
    if !success || checksum.as_slice() != expected_checksum {
        return Err(MandrillStatus::ProtocolError);
    }
    Ok(true)
}

/// Persist a newly authenticated session & antiforgery secret, returning `(session_id, set_cookie, csrf_token)`.
async fn persist_login_session(
    cfg: &ConfiguredIdentity,
    user: &IdentityUser,
    persistent: bool,
) -> Result<(String, String, String), MandrillStatus> {
    let now_ts = OffsetDateTime::now_utc().unix_timestamp();
    let expires_at = now_ts
        .checked_add(cfg.config.session_ttl_secs)
        .ok_or(MandrillStatus::InvalidConfig)?;

    let session_id = Uuid::new_v4().to_string();
    let raw_secret = random_hex_bytes(SHA256_DIGEST_BYTES)?;
    let csrf_secret = random_hex_bytes(SHA256_DIGEST_BYTES)?;
    let token_hash = sha256_hex(raw_secret.as_bytes());
    let user_id_str = user.id().to_string();

    sqlx::query(
        "INSERT INTO effect_identity_sessions \
         (session_id, user_id, token_hash, security_stamp, issued_at, recent_auth_at, expires_at, revoked) \
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, 0)",
    )
    .bind(&session_id)
    .bind(&user_id_str)
    .bind(&token_hash)
    .bind(user.security_stamp().as_str())
    .bind(now_ts)
    .bind(now_ts)
    .bind(expires_at)
    .execute(&cfg.pool)
    .await
    .map_err(|_| MandrillStatus::IoError)?;

    sqlx::query(
        "INSERT INTO effect_identity_antiforgery \
         (session_id, user_id, csrf_secret, issued_at, expires_at) \
         VALUES (?1, ?2, ?3, ?4, ?5)",
    )
    .bind(&session_id)
    .bind(&user_id_str)
    .bind(&csrf_secret)
    .bind(now_ts)
    .bind(expires_at)
    .execute(&cfg.pool)
    .await
    .map_err(|_| MandrillStatus::IoError)?;

    let signed_token = sign_session_token(&cfg.auth_mac_key, &session_id, &raw_secret);
    let set_cookie = format_auth_set_cookie(&cfg.config, &signed_token, persistent);
    let csrf_token =
        compute_csrf_proof(&cfg.csrf_mac_key, &csrf_secret, &session_id, &user_id_str, "*", "*");

    Ok((session_id, set_cookie, csrf_token))
}

/// Verify that `sid` holds an unrevoked, unexpired `RecentSelfGrant` matching `user.security_stamp()`.
async fn verify_recent_auth_session(
    cfg: &ConfiguredIdentity,
    sid: &str,
    user: &IdentityUser,
    now_ts: i64,
) -> Result<(), MandrillStatus> {
    let row = sqlx::query(
        "SELECT recent_auth_at, expires_at, revoked, security_stamp \
         FROM effect_identity_sessions WHERE session_id = ?1 AND user_id = ?2 LIMIT 1",
    )
    .bind(sid)
    .bind(user.id().to_string())
    .fetch_optional(&cfg.pool)
    .await
    .map_err(|_| MandrillStatus::IoError)?
    .ok_or(MandrillStatus::Unauthorized)?;

    let recent_auth_at: i64 = row.try_get(0).map_err(|_| MandrillStatus::ProtocolError)?;
    let expires_at: i64 = row.try_get(1).map_err(|_| MandrillStatus::ProtocolError)?;
    let revoked: i64 = row.try_get(2).map_err(|_| MandrillStatus::ProtocolError)?;
    let stamp: String = row.try_get(3).map_err(|_| MandrillStatus::ProtocolError)?;

    let fresh = revoked == 0
        && expires_at > now_ts
        && recent_auth_at <= now_ts
        && now_ts.saturating_sub(recent_auth_at) <= cfg.config.recent_auth_window_secs
        && ct_eq(user.security_stamp().as_str().as_bytes(), stamp.as_bytes());
    if !fresh {
        return Err(MandrillStatus::Unauthorized);
    }
    Ok(())
}

/// Verify method+URI-bound `ProtectedRequestGrant` CSRF proof against live DB session state.
async fn verify_protected_request_csrf(
    cfg: &ConfiguredIdentity,
    sid: &str,
    user_id_str: &str,
    method: &str,
    uri: &str,
    supplied_csrf: &str,
    now_ts: i64,
) -> Result<(), MandrillStatus> {
    let row = sqlx::query(
        "SELECT a.csrf_secret, s.revoked, s.expires_at \
         FROM effect_identity_antiforgery a \
         JOIN effect_identity_sessions s ON s.session_id = a.session_id \
         WHERE a.session_id = ?1 AND a.user_id = ?2 LIMIT 1",
    )
    .bind(sid)
    .bind(user_id_str)
    .fetch_optional(&cfg.pool)
    .await
    .map_err(|_| MandrillStatus::IoError)?
    .ok_or(MandrillStatus::Forbidden)?;

    let csrf_secret: String = row.try_get(0).map_err(|_| MandrillStatus::ProtocolError)?;
    let revoked: i64 = row.try_get(1).map_err(|_| MandrillStatus::ProtocolError)?;
    let expires_at: i64 = row.try_get(2).map_err(|_| MandrillStatus::ProtocolError)?;
    if revoked != 0 || expires_at <= now_ts {
        return Err(MandrillStatus::Unauthorized);
    }

    let expected_exact =
        compute_csrf_proof(&cfg.csrf_mac_key, &csrf_secret, sid, user_id_str, method, uri);
    if !ct_eq(supplied_csrf.as_bytes(), expected_exact.as_bytes()) {
        return Err(MandrillStatus::Forbidden);
    }
    Ok(())
}

/// Build an [`IdentityAuthOutcome`] from live DB user, roles, and `effect_identity_role_claims`.
async fn build_live_auth_outcome(
    cfg: &ConfiguredIdentity,
    user: &IdentityUser,
    session_id: String,
    is_recent: bool,
    csrf_token: String,
    set_cookie: Option<String>,
) -> Result<IdentityAuthOutcome, MandrillStatus> {
    let claims_options = ClaimsIdentityOptions::default();
    let (_principal, rev_uuid) =
        build_principal_with_role_claims_and_revision(&cfg.store, user, &claims_options)
            .await
            .map_err(|_| MandrillStatus::InternalDefect)?;

    let user_roles = cfg
        .store
        .get_user_roles(&user.id())
        .await
        .map_err(|err| map_store_error(&err))?;
    let mut roles: Vec<String> = user_roles.iter().map(|r| r.as_str().to_owned()).collect();
    roles.sort();

    let mut permissions: Vec<String> = Vec::new();
    let user_claims = cfg
        .store
        .get_user_claims(&user.id())
        .await
        .map_err(|err| map_store_error(&err))?;
    for claim in user_claims {
        if claim.claim_type().as_str() == DEFAULT_PERMISSION_CLAIM_TYPE {
            permissions.push(claim.claim_value().as_str().to_owned());
        }
    }
    for norm_role in &user_roles {
        if let Some(role) = cfg
            .store
            .find_role_by_normalized_name(norm_role)
            .await
            .map_err(|err| map_store_error(&err))?
        {
            let claims = cfg
                .store
                .get_role_claims(&role.id())
                .await
                .map_err(|err| map_store_error(&err))?;
            for claim in claims {
                if claim.claim_type().as_str() == DEFAULT_PERMISSION_CLAIM_TYPE {
                    permissions.push(claim.claim_value().as_str().to_owned());
                }
            }
        }
    }
    permissions.sort();
    permissions.dedup();

    let mut grant_mask: u32 = 1_u32 << (MandrillIdentityGrantKind::SelfGrant as u32);
    if is_recent {
        grant_mask |= 1_u32 << (MandrillIdentityGrantKind::RecentSelfGrant as u32);
    }
    if !csrf_token.is_empty() {
        grant_mask |= 1_u32 << (MandrillIdentityGrantKind::ProtectedRequestGrant as u32);
    }
    if !roles.is_empty() {
        grant_mask |= 1_u32 << (MandrillIdentityGrantKind::RoleGrant as u32);
    }
    if !permissions.is_empty() {
        grant_mask |= 1_u32 << (MandrillIdentityGrantKind::PermissionGrant as u32);
    }

    Ok(IdentityAuthOutcome {
        is_authenticated: true,
        grant_mask,
        policy_revision: policy_revision_from_uuid(rev_uuid),
        user_id: user.id().to_string(),
        username: user
            .user_name()
            .map_or_else(String::new, |u| u.as_str().to_owned()),
        concurrency_stamp: user.concurrency_stamp().as_str().to_owned(),
        session_id,
        csrf_token,
        set_cookie,
        roles,
        permissions,
    })
}

/// Convert an `IdentityRole` into an owned [`IdentityRoleOutcome`].
#[must_use]
fn role_to_outcome(role: &IdentityRole) -> IdentityRoleOutcome {
    IdentityRoleOutcome {
        role_id: role.id().to_string(),
        concurrency_stamp: role.concurrency_stamp().as_str().to_owned(),
    }
}

/// Derive a non-zero deterministic 64-bit `policy_revision` from `effect_server_identity`'s UUID revision.
#[must_use]
const fn policy_revision_from_uuid(rev: Uuid) -> u64 {
    let (hi, lo) = rev.as_u64_pair();
    let mixed = hi ^ lo;
    if mixed == 0 { 1 } else { mixed }
}

/// Whether `method` is a state-mutating HTTP verb requiring `ProtectedRequestGrant` CSRF validation.
#[must_use]
fn is_mutating_http_method(method: &str) -> bool {
    let upper = method.trim();
    !(upper.eq_ignore_ascii_case("GET")
        || upper.eq_ignore_ascii_case("HEAD")
        || upper.eq_ignore_ascii_case("OPTIONS")
        || upper.eq_ignore_ascii_case("TRACE"))
}

/// Validate RFC 6265 cookie name token characters.
#[must_use]
fn is_valid_cookie_name(name: &str) -> bool {
    !name.is_empty()
        && name.bytes().all(|b| {
            b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-' | b'.')
        })
}

/// Format an `HttpOnly; SameSite=Lax; Path=/` auth `Set-Cookie` header via `cookie::Cookie`.
#[must_use]
fn format_auth_set_cookie(cfg: &IdentityRuntimeConfig, value: &str, persistent: bool) -> String {
    let mut builder = Cookie::build((cfg.auth_cookie_name.clone(), value.to_owned()))
        .path("/")
        .http_only(true)
        .same_site(SameSite::Lax)
        .secure(cfg.cookie_secure);
    if persistent {
        builder = builder.max_age(cookie::time::Duration::seconds(cfg.session_ttl_secs));
    }
    builder.build().to_string()
}

/// Format an `HttpOnly; SameSite=Lax; Path=/` encrypted session/flash `Set-Cookie` header.
#[must_use]
fn format_session_set_cookie(cfg: &IdentityRuntimeConfig, value: &str) -> String {
    Cookie::build((cfg.session_cookie_name.clone(), value.to_owned()))
        .path("/")
        .http_only(true)
        .same_site(SameSite::Lax)
        .secure(cfg.cookie_secure)
        .max_age(cookie::time::Duration::seconds(cfg.session_ttl_secs))
        .build()
        .to_string()
}

/// Format a clearing `Set-Cookie` header with `Max-Age=0`.
#[must_use]
fn format_clear_cookie(cookie_name: &str, secure: bool) -> String {
    Cookie::build((cookie_name.to_owned(), String::new()))
        .path("/")
        .http_only(true)
        .same_site(SameSite::Lax)
        .secure(secure)
        .max_age(cookie::time::Duration::ZERO)
        .build()
        .to_string()
}

/// Extract a named cookie value from either a `Cookie:` request header or a raw token string.
fn extract_cookie_value(cookie_name: &str, raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    if trimmed.contains('=') {
        for parsed in Cookie::split_parse(trimmed).flatten() {
            if parsed.name() == cookie_name {
                return Some(parsed.value().to_owned());
            }
        }
        return None;
    }
    Some(trimmed.to_owned())
}

/// Extract and HMAC-verify a signed session token from `Authorization: Bearer ...` or `Cookie:` header.
fn extract_and_verify_session_token(
    cfg: &ConfiguredIdentity,
    header_or_token: &str,
) -> Option<(String, String)> {
    let trimmed = header_or_token.trim();
    let candidate = if let Some((scheme, rest)) = trimmed.split_once(' ')
        && scheme.eq_ignore_ascii_case("Bearer")
    {
        rest.trim().to_owned()
    } else {
        extract_cookie_value(&cfg.config.auth_cookie_name, trimmed)?
    };
    verify_session_token(&cfg.auth_mac_key, &candidate)
}

/// Sign a versioned session token `v1.<session_id>.<raw_secret>.<hmac_hex>`.
#[must_use]
fn sign_session_token(
    auth_mac_key: &[u8; SHA256_DIGEST_BYTES],
    session_id: &str,
    raw_secret: &str,
) -> String {
    let payload = format!("v1.{session_id}.{raw_secret}");
    let mac = hmac_sha256(auth_mac_key, payload.as_bytes());
    let mac_hex = hex_encode(&mac);
    format!("{payload}.{mac_hex}")
}

/// Verify a signed session token in constant time, returning `(session_id, raw_secret)`.
fn verify_session_token(
    auth_mac_key: &[u8; SHA256_DIGEST_BYTES],
    token: &str,
) -> Option<(String, String)> {
    let mut parts = token.split('.');
    let ver = parts.next()?;
    let session_id = parts.next()?;
    let raw_secret = parts.next()?;
    let mac_hex = parts.next()?;
    if ver != "v1" || parts.next().is_some() || session_id.is_empty() || raw_secret.is_empty() {
        return None;
    }
    let provided_mac = hex_decode(mac_hex)?;
    if provided_mac.len() != SHA256_DIGEST_BYTES {
        return None;
    }
    let payload = format!("v1.{session_id}.{raw_secret}");
    let expected_mac = hmac_sha256(auth_mac_key, payload.as_bytes());
    if !ct_eq(&provided_mac, &expected_mac) {
        return None;
    }
    Some((session_id.to_owned(), raw_secret.to_owned()))
}

/// Compute a method+URI-bound `ProtectedRequestGrant` CSRF proof via HMAC-SHA256.
#[must_use]
fn compute_csrf_proof(
    csrf_mac_key: &[u8; SHA256_DIGEST_BYTES],
    csrf_secret: &str,
    session_id: &str,
    user_id: &str,
    method: &str,
    uri: &str,
) -> String {
    let method_upper = method.trim().to_ascii_uppercase();
    let uri_clean = uri.trim();
    let framed_overhead = 1_usize + 5_usize * core::mem::size_of::<u32>();
    let mut msg = Vec::with_capacity(
        csrf_secret.len()
            + session_id.len()
            + user_id.len()
            + method_upper.len()
            + uri_clean.len()
            + framed_overhead,
    );
    msg.push(WIRE_VERSION_V1);
    append_len_prefixed(&mut msg, csrf_secret.as_bytes());
    append_len_prefixed(&mut msg, session_id.as_bytes());
    append_len_prefixed(&mut msg, user_id.as_bytes());
    append_len_prefixed(&mut msg, method_upper.as_bytes());
    append_len_prefixed(&mut msg, uri_clean.as_bytes());
    let digest = hmac_sha256(csrf_mac_key, &msg);
    base64url_encode(&digest)
}

/// Encrypt-then-MAC (`SHA-256 CTR + HMAC-SHA256`) cookie payload with a fresh 128-bit CSPRNG nonce.
fn encrypt_and_mac_cookie(
    enc_key: &[u8; SHA256_DIGEST_BYTES],
    mac_key: &[u8; SHA256_DIGEST_BYTES],
    plaintext: &[u8],
) -> Result<String, MandrillStatus> {
    let mut nonce = [0_u8; COOKIE_NONCE_BYTES];
    OsRandomBytes
        .fill_bytes(&mut nonce)
        .map_err(|_| MandrillStatus::InternalDefect)?;

    let ciphertext = sha256_ctr_xor(enc_key, &nonce, plaintext);

    let mut mac_input = Vec::with_capacity(1 + COOKIE_NONCE_BYTES + ciphertext.len());
    mac_input.push(WIRE_VERSION_V1);
    mac_input.extend_from_slice(&nonce);
    mac_input.extend_from_slice(&ciphertext);
    let tag = hmac_sha256(mac_key, &mac_input);

    let mut framed =
        Vec::with_capacity(1 + COOKIE_NONCE_BYTES + SHA256_DIGEST_BYTES + ciphertext.len());
    framed.push(WIRE_VERSION_V1);
    framed.extend_from_slice(&nonce);
    framed.extend_from_slice(&tag);
    framed.extend_from_slice(&ciphertext);
    Ok(base64url_encode(&framed))
}

/// Authenticate (constant-time HMAC-SHA256) and decrypt an `EtM` cookie token.
fn decrypt_and_verify_cookie(
    enc_key: &[u8; SHA256_DIGEST_BYTES],
    mac_key: &[u8; SHA256_DIGEST_BYTES],
    token: &str,
) -> Result<Vec<u8>, MandrillStatus> {
    let framed = base64url_decode(token).ok_or(MandrillStatus::Unauthorized)?;
    let header_len = 1 + COOKIE_NONCE_BYTES + SHA256_DIGEST_BYTES;
    if framed.len() < header_len {
        return Err(MandrillStatus::Unauthorized);
    }
    let version = framed.first().copied().ok_or(MandrillStatus::Unauthorized)?;
    if version != WIRE_VERSION_V1 {
        return Err(MandrillStatus::Unauthorized);
    }
    let nonce_slice = framed
        .get(1..1 + COOKIE_NONCE_BYTES)
        .ok_or(MandrillStatus::Unauthorized)?;
    let nonce: [u8; COOKIE_NONCE_BYTES] = nonce_slice
        .try_into()
        .map_err(|_| MandrillStatus::Unauthorized)?;
    let tag_slice = framed
        .get(1 + COOKIE_NONCE_BYTES..header_len)
        .ok_or(MandrillStatus::Unauthorized)?;
    let ciphertext = framed
        .get(header_len..)
        .ok_or(MandrillStatus::Unauthorized)?;

    let mut mac_input = Vec::with_capacity(1 + COOKIE_NONCE_BYTES + ciphertext.len());
    mac_input.push(WIRE_VERSION_V1);
    mac_input.extend_from_slice(&nonce);
    mac_input.extend_from_slice(ciphertext);
    let expected_tag = hmac_sha256(mac_key, &mac_input);
    if !ct_eq(tag_slice, &expected_tag) {
        return Err(MandrillStatus::Unauthorized);
    }

    Ok(sha256_ctr_xor(enc_key, &nonce, ciphertext))
}

/// SHA-256 CTR keystream XOR (symmetric encrypt/decrypt under unique 128-bit CSPRNG nonces).
fn sha256_ctr_xor(
    enc_key: &[u8; SHA256_DIGEST_BYTES],
    nonce: &[u8; COOKIE_NONCE_BYTES],
    input: &[u8],
) -> Vec<u8> {
    let mut output = Vec::with_capacity(input.len());
    let mut counter: u32 = 0;
    for chunk in input.chunks(SHA256_DIGEST_BYTES) {
        let mut hasher = Sha256::new();
        hasher.update(enc_key);
        hasher.update(nonce);
        hasher.update(counter.to_be_bytes());
        let block = hasher.finalize();
        for (plain_byte, key_byte) in chunk.iter().zip(block.iter()) {
            output.push(*plain_byte ^ *key_byte);
        }
        counter = counter.wrapping_add(1);
    }
    output
}

/// Binary length-prefixed encoding of [`SessionCookieData`] (zero hand-concatenated JSON).
fn encode_session_payload(data: &SessionCookieData) -> Result<Vec<u8>, MandrillStatus> {
    let mut out = Vec::new();
    let kv_len = u32::try_from(data.values.len()).map_err(|_| MandrillStatus::InvalidArg)?;
    out.extend_from_slice(&kv_len.to_le_bytes());
    for (k, v) in &data.values {
        write_u32_framed(&mut out, k.as_bytes())?;
        write_u32_framed(&mut out, v.as_bytes())?;
    }
    let flash_len = u32::try_from(data.flashes.len()).map_err(|_| MandrillStatus::InvalidArg)?;
    out.extend_from_slice(&flash_len.to_le_bytes());
    for msg in &data.flashes {
        write_u32_framed(&mut out, msg.as_bytes())?;
    }
    Ok(out)
}

/// Binary length-prefixed decoding of [`SessionCookieData`].
fn decode_session_payload(bytes: &[u8]) -> Result<SessionCookieData, MandrillStatus> {
    let mut pos: usize = 0;
    let kv_count = read_u32_le(bytes, &mut pos)?;
    let mut values = BTreeMap::new();
    for _ in 0..kv_count {
        let k = read_utf8_framed(bytes, &mut pos)?;
        let v = read_utf8_framed(bytes, &mut pos)?;
        values.insert(k, v);
    }
    let flash_count = read_u32_le(bytes, &mut pos)?;
    let mut flashes = VecDeque::new();
    for _ in 0..flash_count {
        flashes.push_back(read_utf8_framed(bytes, &mut pos)?);
    }
    if pos != bytes.len() {
        return Err(MandrillStatus::Unauthorized);
    }
    Ok(SessionCookieData { values, flashes })
}

/// Write a `u32` little-endian length prefix followed by `slice`.
fn write_u32_framed(out: &mut Vec<u8>, slice: &[u8]) -> Result<(), MandrillStatus> {
    let len = u32::try_from(slice.len()).map_err(|_| MandrillStatus::InvalidArg)?;
    out.extend_from_slice(&len.to_le_bytes());
    out.extend_from_slice(slice);
    Ok(())
}

/// Read a little-endian `u32` from `bytes` at `*pos`.
fn read_u32_le(bytes: &[u8], pos: &mut usize) -> Result<u32, MandrillStatus> {
    let end = pos
        .checked_add(core::mem::size_of::<u32>())
        .ok_or(MandrillStatus::Unauthorized)?;
    let slice = bytes.get(*pos..end).ok_or(MandrillStatus::Unauthorized)?;
    let arr: [u8; core::mem::size_of::<u32>()] =
        slice.try_into().map_err(|_| MandrillStatus::Unauthorized)?;
    *pos = end;
    Ok(u32::from_le_bytes(arr))
}

/// Read a `u32`-length-prefixed UTF-8 string from `bytes` at `*pos`.
fn read_utf8_framed(bytes: &[u8], pos: &mut usize) -> Result<String, MandrillStatus> {
    let len = usize::try_from(read_u32_le(bytes, pos)?).map_err(|_| MandrillStatus::Unauthorized)?;
    let end = pos.checked_add(len).ok_or(MandrillStatus::Unauthorized)?;
    let slice = bytes.get(*pos..end).ok_or(MandrillStatus::Unauthorized)?;
    let text = core::str::from_utf8(slice).map_err(|_| MandrillStatus::Unauthorized)?;
    *pos = end;
    Ok(text.to_owned())
}

/// Append a `u32` big-endian length prefix + bytes into `buf` for canonical domain-separated MACs.
fn append_len_prefixed(buf: &mut Vec<u8>, slice: &[u8]) {
    let len = u32::try_from(slice.len()).unwrap_or(u32::MAX);
    buf.extend_from_slice(&len.to_be_bytes());
    buf.extend_from_slice(slice);
}

/// RFC 2104 HMAC-SHA256 using `sha2::Sha256`.
#[must_use]
fn hmac_sha256(key: &[u8], data: &[u8]) -> [u8; SHA256_DIGEST_BYTES] {
    let mut key_block = [0_u8; SHA256_BLOCK_BYTES];
    if key.len() > SHA256_BLOCK_BYTES {
        let hashed = Sha256::digest(key);
        for (dst, src) in key_block.iter_mut().zip(hashed.iter()) {
            *dst = *src;
        }
    } else {
        for (dst, src) in key_block.iter_mut().zip(key.iter()) {
            *dst = *src;
        }
    }

    let mut ipad = [0x36_u8; SHA256_BLOCK_BYTES];
    let mut opad = [0x5c_u8; SHA256_BLOCK_BYTES];
    for (slot, kb) in ipad.iter_mut().zip(key_block.iter()) {
        *slot ^= *kb;
    }
    for (slot, kb) in opad.iter_mut().zip(key_block.iter()) {
        *slot ^= *kb;
    }

    let mut inner = Sha256::new();
    inner.update(ipad);
    inner.update(data);
    let inner_hash = inner.finalize();

    let mut outer = Sha256::new();
    outer.update(opad);
    outer.update(inner_hash);
    let outer_hash = outer.finalize();

    let mut out = [0_u8; SHA256_DIGEST_BYTES];
    for (dst, src) in out.iter_mut().zip(outer_hash.iter()) {
        *dst = *src;
    }
    out
}

/// Constant-time byte slice equality (never short-circuits on mismatched contents).
#[must_use]
fn ct_eq(left: &[u8], right: &[u8]) -> bool {
    if left.len() != right.len() {
        return false;
    }
    let mut diff: u8 = 0;
    for (a, b) in left.iter().zip(right.iter()) {
        diff |= *a ^ *b;
    }
    diff == 0
}

/// Generate `byte_len` CSPRNG bytes formatted as lowercase hex.
fn random_hex_bytes(byte_len: usize) -> Result<String, MandrillStatus> {
    let mut raw = vec![0_u8; byte_len];
    OsRandomBytes
        .fill_bytes(&mut raw)
        .map_err(|_| MandrillStatus::InternalDefect)?;
    Ok(hex_encode(&raw))
}

/// Compute lowercase hex SHA-256 digest of `data`.
#[must_use]
fn sha256_hex(data: &[u8]) -> String {
    let digest = Sha256::digest(data);
    hex_encode(digest.as_slice())
}

/// Lowercase hexadecimal encoder (zero unchecked indexing).
#[must_use]
fn hex_encode(bytes: &[u8]) -> String {
    const LUT: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len().saturating_mul(2));
    for &b in bytes {
        let hi = usize::from(b >> 4);
        let lo = usize::from(b & 0x0f);
        if let Some(&c) = LUT.get(hi) {
            out.push(char::from(c));
        }
        if let Some(&c) = LUT.get(lo) {
            out.push(char::from(c));
        }
    }
    out
}

/// Hexadecimal decoder returning `None` on odd length or invalid hex digit.
fn hex_decode(input: &str) -> Option<Vec<u8>> {
    let bytes = input.as_bytes();
    if !bytes.len().is_multiple_of(2) {
        return None;
    }
    let mut out = Vec::with_capacity(bytes.len() / 2);
    let (pairs, _rem) = bytes.as_chunks::<2>();
    for &[hi_b, lo_b] in pairs {
        let hi = hex_nibble(hi_b)?;
        let lo = hex_nibble(lo_b)?;
        out.push((hi << 4) | lo);
    }
    Some(out)
}

/// Decode one ASCII hex nibble.
const fn hex_nibble(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

/// RFC 4648 URL-safe base64 encoder without padding (zero unchecked indexing).
#[must_use]
fn base64url_encode(input: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    let mut out = String::with_capacity(input.len().saturating_mul(4).div_ceil(3));
    for chunk in input.chunks(3) {
        let b0 = chunk.first().copied().unwrap_or(0);
        let b1 = chunk.get(1).copied().unwrap_or(0);
        let b2 = chunk.get(2).copied().unwrap_or(0);
        let n = (u32::from(b0) << 16) | (u32::from(b1) << 8) | u32::from(b2);
        let idxs = [
            usize::try_from((n >> 18) & 0x3f).unwrap_or(0),
            usize::try_from((n >> 12) & 0x3f).unwrap_or(0),
            usize::try_from((n >> 6) & 0x3f).unwrap_or(0),
            usize::try_from(n & 0x3f).unwrap_or(0),
        ];
        let emit = match chunk.len() {
            1 => 2,
            2 => 3,
            _ => 4,
        };
        for idx in idxs.into_iter().take(emit) {
            if let Some(&ch) = TABLE.get(idx) {
                out.push(char::from(ch));
            }
        }
    }
    out
}

/// RFC 4648 URL-safe base64 decoder without padding (rejects invalid characters/lengths).
fn base64url_decode(input: &str) -> Option<Vec<u8>> {
    let bytes = input.as_bytes();
    if bytes.len() % 4 == 1 {
        return None;
    }
    let mut out = Vec::with_capacity(bytes.len().saturating_mul(3) / 4);
    for chunk in bytes.chunks(4) {
        let v0 = b64url_val(*chunk.first()?)?;
        let v1 = b64url_val(*chunk.get(1)?)?;
        out.push((v0 << 2) | (v1 >> 4));
        if let Some(&c2) = chunk.get(2) {
            let v2 = b64url_val(c2)?;
            out.push(((v1 & 0x0f) << 4) | (v2 >> 2));
            if let Some(&c3) = chunk.get(3) {
                let v3 = b64url_val(c3)?;
                out.push(((v2 & 0x03) << 6) | v3);
            } else if (v2 & 0x03) != 0 {
                // RFC 4648 section 3.5: reject non-zero trailing canonical padding bits.
                return None;
            }
        } else if (v1 & 0x0f) != 0 {
            // RFC 4648 section 3.5: reject non-zero trailing canonical padding bits.
            return None;
        }
    }
    Some(out)
}

/// Decode one URL-safe base64 sextet.
const fn b64url_val(b: u8) -> Option<u8> {
    match b {
        b'A'..=b'Z' => Some(b - b'A'),
        b'a'..=b'z' => Some(b - b'a' + 26),
        b'0'..=b'9' => Some(b - b'0' + 52),
        b'-' => Some(62),
        b'_' => Some(63),
        _ => None,
    }
}

/// Map `identity_rs::StoreError` into a stable [`MandrillStatus`].
const fn map_store_error(err: &StoreError) -> MandrillStatus {
    if matches!(err, StoreError::NotFound) {
        MandrillStatus::NotFound
    } else if matches!(
        err,
        StoreError::ConstraintViolation | StoreError::TransactionConflict
    ) {
        MandrillStatus::Conflict
    } else if matches!(err, StoreError::CommitOutcomeUnknown) {
        MandrillStatus::CommitOutcomeUnknown
    } else if matches!(err, StoreError::Timeout) {
        MandrillStatus::Timeout
    } else if matches!(err, StoreError::UnsupportedTopology) {
        MandrillStatus::InvalidConfig
    } else if matches!(err, StoreError::CorruptStoredData) {
        MandrillStatus::ProtocolError
    } else {
        MandrillStatus::IoError
    }
}

/// Map a failed `identity_rs::IdentityResult` into a stable [`MandrillStatus`].
fn map_identity_result_error(res: &IdentityResult) -> MandrillStatus {
    let diag = format!("{res:?}");
    if diag.contains("Concurrency")
        || diag.contains("Duplicate")
        || diag.contains("AlreadyInRole")
    {
        MandrillStatus::Conflict
    } else if diag.contains("NotFound") {
        MandrillStatus::NotFound
    } else {
        MandrillStatus::InvalidArg
    }
}

/// Build a `MandrillEventKind::IdentityOpComplete` record.
#[must_use]
const fn identity_complete_event(
    status: MandrillStatus,
    op_id: u64,
    resource_id: u64,
    aux_id: u64,
) -> MandrillEvent {
    MandrillEvent {
        kind: MandrillEventKind::IdentityOpComplete as u32,
        status: status.as_i32(),
        op_id,
        resource_id,
        aux_id,
        flags: 0,
        payload_len: 0,
        payload_ptr: core::ptr::null(),
        trace_id_hi: 0,
        trace_id_lo: 0,
    }
}

/// Exhaustively map a `MemoryError` from `EventRing::try_clone_queue` into [`MandrillStatus`].
#[must_use]
const fn map_ring_clone_error(err: MemoryError) -> MandrillStatus {
    match err {
        MemoryError::Closed => MandrillStatus::Closed,
        MemoryError::NoSlot
        | MemoryError::OwnerLimit
        | MemoryError::BudgetExceeded { .. }
        | MemoryError::Exhausted { .. } => MandrillStatus::NoSlot,
        MemoryError::ArithmeticOverflow
        | MemoryError::CollectionReservationFailed
        | MemoryError::Busy
        | MemoryError::InvalidUtf8Boundary
        | MemoryError::InvalidRange
        | MemoryError::MissingRuntimeStorage
        | MemoryError::UnsupportedRunContract
        | MemoryError::ConstructionAlreadyBound
        | MemoryError::ConstructionUnbound
        | MemoryError::ConstructionDuplicateKey(_)
        | MemoryError::ConstructionMissingKey(_)
        | MemoryError::ConstructionTypeMismatch(_)
        | MemoryError::ConstructionAlreadyClaimed(_)
        | MemoryError::ControlPoolAlias
        | MemoryError::ValueTooLarge { .. }
        | MemoryError::CapacityExceeded { .. }
        | MemoryError::InvalidLayout
        | MemoryError::DuplicateRegion(_)
        | MemoryError::UnknownRegion(_)
        | MemoryError::BackingAllocationFailed
        | MemoryError::BackingExceedsBudget { .. }
        | MemoryError::UnsupportedAlignment { .. }
        | MemoryError::Sealed
        | MemoryError::NotSealed
        | MemoryError::PreparedOnly => MandrillStatus::InternalDefect,
    }
}

/// Execute an async identity workflow as an `Effect` on `rt_owner` and post completion onto `EventRing`.
fn spawn_identity_event_effect<Fut>(
    env: &Arc<MandrillRuntimeEnv>,
    rt_owner: &RuntimeOwner,
    fut: Fut,
) -> MandrillStatus
where
    Fut: Future<Output = MandrillEvent> + Send + 'static,
{
    let queue = match env.event_ring.try_clone_queue() {
        Ok(q) => q,
        Err(err) => return map_ring_clone_error(err),
    };
    let program: Effect<(), core::convert::Infallible, MandrillRuntimeEnv> = effect_future! {
        once;
        body: move |_cancel| {
            async move {
                let event = fut.await;
                let _ = EventRing::push_async(queue, event).await;
            }
        },
    };
    let env_clone = Arc::clone(env);
    env.spawn_tracked(rt_owner, async move {
        let outcome = effect! { run; program: program, environment: env_clone, }.await;
        let _ = matches!(outcome, Exit::Success(()));
    })
}
