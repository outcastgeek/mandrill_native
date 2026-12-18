//! Unified regional Identity bridge wrapping untouched `crates/effect_server_identity`.
//!
//! Supports both store-agnostic (`MemoryNativeBackend`) and `sqlx-turso`
//! (`SqlxIdentityStore::from_kernel`) modes with ZERO `#[global_allocator]` and ZERO
//! library-chosen default memory budgets.

use crate::abi::{
    CAP_ADMIN, CAP_CONSENT, CAP_CONTACT, CAP_EXTERNAL, CAP_KEYRING, CAP_PASSWORD, CAP_REQUESTS,
    CAP_SESSIONS, CAP_SNAPSHOTS, COOKIE_AUTH_AUTHENTICATED, COOKIE_AUTH_MISSING,
    COOKIE_AUTH_REJECTED, COOKIE_SAMESITE_LAX, COOKIE_SAMESITE_NONE, COOKIE_SAMESITE_STRICT,
    IdentityAdminPolicyRule, IdentityAuthRequirement, IdentityBootstrapPlan, IdentityCapacities,
    IdentityConfig, IdentityMemoryReport, IdentityOpOutcome, IdentityStatus,
    LOGIN_OUTCOME_COMPLETED, LOGIN_OUTCOME_PENDING, LOGIN_OUTCOME_REJECTED,
    PERM_OP_ACCOUNT_MUTATION, PERM_OP_ACCOUNTS_READ, PERM_OP_APPLICATION, PERM_OP_MEMBERSHIP_ADD,
    PERM_OP_MEMBERSHIP_REMOVE, PERM_OP_ROLE_CLAIM_ADD, PERM_OP_ROLE_CLAIM_REMOVE,
    PERM_OP_ROLE_CREATE, PERM_OP_ROLE_DELETE, PERM_OP_ROLE_RENAME, PERM_OP_ROLES_READ,
    PERM_TARGET_ACCOUNT, PERM_TARGET_ACCOUNTS, PERM_TARGET_APPLICATION, PERM_TARGET_ROLE,
    PERM_TARGET_ROLES, POL_BEARER, POL_BROWSER_CSRF, POL_COOKIES, POL_MFA, POL_PASSKEYS,
};
use crate::asgi_hook::{compile_parsed_requirement, parse_abi_requirement};
#[cfg(feature = "sqlx-turso")]
use crate::backend::RawBytesCodec;
use crate::backend::{
    MemoryAccountSnapshots, MemoryConsentStore, MemoryNativeBackend, MemoryRequestStore,
    MemorySessionStore, RegionalRecordTable,
};
use crate::demand::{
    IDENTITY_CANCEL_LISTENERS, compute_identity_demand, grant_table_capacity, recipe_frame_count,
    recipe_frame_layout, run_cancellation_count, run_cleanup_frame_count, run_cleanup_frame_layout,
    run_work_frame_count, run_work_frame_layout, scope_projection_slot_count,
    validate_identity_budget,
};
use crate::grants::{GrantEntry, GrantHandle, GrantTable};
#[cfg(feature = "sqlx-turso")]
use crate::keyring::SharedSqlxKeyRepository;
use crate::keyring::{
    BridgeBrowserPolicy, BridgeExternalEvidence, BridgeExternalVerifier, BridgePasskeyPolicy,
    KeyRingSlot, KeyRingSource, MemoryKeyStore, NamedAccountSignInPolicy, RotatingTicketFormat,
    RotatingTokenProvider,
};
use crate::memory::{
    REGION_ID_ADMISSION, REGION_ID_CRYPTO, REGION_ID_META, REGION_ID_RECORDS,
    prepare_identity_segment, snapshot_identity_memory,
};
#[cfg(feature = "sqlx-turso")]
use crate::memory::{REGION_ID_INVOCATIONS, REGION_ID_SECURITY_RECORDS};
use crate::ops::{IdentityResultBuf, ResultField};
use asgi_server::extension_hooks::{AsgiBridgeEnv, AsgiBridgeError};
use core::mem::DropGuard;
use effect::memory::{
    Bytes, FramePool, MemoryError, MetadataLock, PreparedMemory, RegionAllocator, RegionId,
    RegionalOwner, RunFrames, Text,
};
use effect::{
    Cancellation, Effect, EffectConstruction, EffectEnvironment, Exit, NativeContext,
    PreparedAdmissionError, PreparedProviderAdmission, effect, effect_drop_guard, effect_fail,
    effect_from_result, effect_future, effect_map, effect_try_sync, memory_write,
};
use effect_server::Request;
use effect_server::native::axum::body::Body;
#[cfg(feature = "sqlx-turso")]
use effect_server_identity::IdentityStoragePolicy;
use effect_server_identity::authority::{
    EnrollmentGrant, GrantPolicy, IdentityAuthority, IdentityClock, PendingLoginGrant,
    PermissionDecision, PermissionGrant, PermissionOperation, PermissionTarget, RecentSelfGrant,
    RoleGrant, ScopeGrant, SelfGrant, VerifiedExternalGrant,
};
use effect_server_identity::capabilities::{IdentityStores, Missing, NativeBackend, Selected};
use effect_server_identity::components::{
    BrowserComponents, NativeCookiePolicy, NativePrincipalPolicy, NativeRoleComponents,
    NativeUserComponents, PlainUserStore, PreparedIdentityCrypto, PreparedPasswordWork,
    PrincipalComponents, SessionIssuance,
};
use effect_server_identity::definition::{
    IdentityComponents, IdentityDefinition, LoginInput, LoginOutcome, RegistrationInput,
};
use effect_server_identity::native::http;
use effect_server_identity::native::identity::axum::{
    AuthorizationRequirement, RoleClaimAuthorizationPolicy,
};
use effect_server_identity::native::identity::axum::browser::BrowserRequestSecurity;
use effect_server_identity::native::identity::error::DefaultIdentityErrorDescriber;
use effect_server_identity::native::identity::external::{
    ExternalAuthenticationResult, ExternalAuthenticationSchemeProvider, ExternalLoginChallenge,
    ExternalLoginInfo, VerifiedExternalIdentity,
};
use effect_server_identity::native::identity::manager::{
    ExternalLoginSignInManager, PasskeySignInManager, PasswordSignInManager, RoleClaimManager,
    RoleLifecycleManager, RoleManager, RoleQueryableManager, SignInManager, SignInService,
    TwoFactorAuthenticatorSignInManager, TwoFactorRecoveryCodeSignInManager, UserLifecycleManager,
    UserManager, UserPasswordManager, UserRoleManager,
};
use effect_server_identity::native::identity::models::{
    AuthTokenValue, AuthenticatorKey, ClaimType, ClaimValue, EmailAddress, IdentityClaim,
    IdentityRole, IdentityUser, LoginProvider, NormalizedUserName, PasskeyCredentialId,
    PasskeyName, PasskeyTransport, PhoneNumber, ProviderKey, RecoveryCode, RoleId, UserId,
    UserName,
};
use effect_server_identity::native::identity::normalization::{
    LookupNormalizer, UpperInvariantLookupNormalizer,
};
use effect_server_identity::native::identity::passkeys::{
    PasskeyAssertionResponse, PasskeyPolicy, PasskeyRegistrationResponse,
    PublicKeyCredentialCreationOptions, PublicKeyCredentialRequestOptions,
};
use effect_server_identity::native::identity::password::{
    DefaultPasswordHasher, DefaultPasswordValidator, OsRandomBytes, PasswordHasherOptions,
    RandomBytes,
};
use effect_server_identity::native::identity::principal::ClaimsIdentityOptions;
use effect_server_identity::native::identity::store::{
    BrowserContextStore, PasskeyChallengeStore, QueryableRoleStore, QueryableUserStore,
    RoleClaimStore, RolePage, RoleStore, UserAuthenticationTokenStore, UserAuthenticatorKeyStore,
    UserClaimStore, UserEmailStore, UserLockoutStore, UserLoginStore, UserPasskeyStore,
    UserPhoneNumberStore, UserRoleStore, UserTwoFactorRecoveryCodeStore,
    UserTwoFactorStore,
};
use effect_server_identity::native::identity::ticket::{
    AuthenticationProperties, AuthenticationTicket, CookieSameSite, CookieSessionManager,
    CookieSessionOptions,
};
use effect_server_identity::native::identity::tokens::data_protection::DataProtectionKeyRing;
use effect_server_identity::native::identity::tokens::{
    AuthenticatorTokenProvider, UserTokenProvider,
};
use effect_server_identity::native::identity::validation::{
    DefaultRoleValidator, DefaultUserValidator,
};
use effect_server_identity::native::identity::{
    IdentityOptions, IdentityResult, PendingAuthentication, SignInSession,
};
use effect_server_identity::policies::{
    BrowserSelection, IdentityPolicies, PrincipalSelection, TicketSelection, TokenSelection,
};
use effect_server_identity::services::{
    AccountSnapshot, AccountSnapshots, ConsentStore, DurableRequests, RequestDomain,
    StoredSessions, VersionedDocument,
};
#[cfg(feature = "sqlx-turso")]
use effect_server_identity::store::{
    SqlxIdentityStore,
    accounts::AtomicAccounts,
    auxiliary::{RequestKind, RequestRepository},
    components::{KeyDocument, KeyRepository, SessionRepository},
    invocation::PreparedIdentityInvocations,
    records::{PreparedRecordMemory, RecordCategory, RecordPolicy, SqlRecordAdapter},
    schema::PreparedSecurityRecords,
};
use effect_server_identity::workflows::{
    AccountAction, AccountView, AccountViewPage, AuthenticatorCompletion, CookieAuthentication,
    IssuedBearer, PasskeyEnrollment, PasswordChange, PasswordRecovery, RecoveryCodeCompletion,
    RoleView, RoleViewPage,
};
use effect_server_identity::{
    IdentityError, IdentityOperationDemand, IdentityRecipeDemand, PartitionDemand,
    evaluate_actor_decision, evaluate_actor_policy, identity, identity_store,
};
#[cfg(feature = "sqlx-turso")]
use effect_sql::kernel::SqlKernel;
use http_body_util::BodyExt;
use mojo_effect_bridge::abi::MojoAllocatorVTable;
#[cfg(feature = "sqlx-turso")]
use mojo_effect_bridge::allocator::align_up;
use mojo_effect_bridge::allocator::{VTableDropGuard, regional_into_raw, regional_owner_in};
use mojo_effect_bridge::tokio_runtime::SharedTokioHandle;
use std::alloc::Layout;
use std::borrow::Cow;
use std::ffi::c_void;
use std::future::Future;
use std::num::{NonZeroU16, NonZeroU64, NonZeroUsize};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;
use time::OffsetDateTime;
use uuid::Uuid;
use zeroize::Zeroize;

// ---------------------------------------------------------------------------
// Combined User + Role Native Manager Composition
// ---------------------------------------------------------------------------

type NativeUserMgr<B> = UserManager<
    B,
    effect_server_identity::components::Retained<DefaultUserValidator>,
    effect_server_identity::components::Retained<DefaultPasswordHasher<OsRandomBytes>>,
    effect_server_identity::components::Retained<DefaultPasswordValidator>,
    effect_server_identity::components::Retained<UpperInvariantLookupNormalizer>,
    DefaultIdentityErrorDescriber,
>;

type NativeSignInMgr<B> = SignInManager<
    NativeUserMgr<B>,
    effect_server_identity::components::Retained<AuthenticatorTokenProvider>,
>;

type NativeRoleMgr<B> = RoleManager<
    B,
    effect_server_identity::components::Retained<DefaultRoleValidator>,
    DefaultIdentityErrorDescriber,
    effect_server_identity::components::Retained<UpperInvariantLookupNormalizer>,
>;

/// Composite native manager uniting `SignInManager` and `RoleManager` under ONE definition.
///
/// Shares ONE `IdentityAuthority` so user grants compose seamlessly with admin role workflows
/// without cross-authority mismatch.
pub struct CombinedNativeManager<B: NativeBackend> {
    pub sign_in: NativeSignInMgr<B>,
    pub roles: NativeRoleMgr<B>,
}

impl<B: NativeBackend> SignInService for CombinedNativeManager<B> {
    type UserManager = NativeUserMgr<B>;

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

impl<B> ExternalLoginSignInManager for CombinedNativeManager<B>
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
        self.sign_in
            .configure_external_authentication_properties(provider, redirect_uri, user_id)
    }

    async fn get_external_login_info<P: ExternalAuthenticationSchemeProvider + ?Sized>(
        &self,
        authentication: &ExternalAuthenticationResult,
        schemes: &P,
        expected_xsrf: Option<&UserId>,
    ) -> Option<ExternalLoginInfo> {
        self.sign_in
            .get_external_login_info(authentication, schemes, expected_xsrf)
            .await
    }

    async fn update_external_authentication_tokens(
        &self,
        info: &ExternalLoginInfo,
    ) -> IdentityResult {
        self.sign_in
            .update_external_authentication_tokens(info)
            .await
    }

    async fn resume_external_pending<TP: UserTokenProvider<IdentityUser>>(
        &self,
        provider: &TP,
        token: &AuthTokenValue,
        binding: &str,
    ) -> Result<Option<PendingAuthentication>, IdentityResult> {
        self.sign_in
            .resume_external_pending(provider, token, binding)
            .await
    }

    async fn external_login_sign_in_session(
        &self,
        evidence: &VerifiedExternalIdentity,
        is_persistent: bool,
    ) -> Result<SignInSession, IdentityResult> {
        self.sign_in
            .external_login_sign_in_session(evidence, is_persistent)
            .await
    }
}

impl<B> TwoFactorAuthenticatorSignInManager for CombinedNativeManager<B>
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
        self.sign_in
            .two_factor_authenticator_sign_in_session(pending, code, is_persistent)
            .await
    }
}

impl<B> TwoFactorRecoveryCodeSignInManager for CombinedNativeManager<B>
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
        self.sign_in
            .two_factor_recovery_code_sign_in_session(pending, recovery_code, is_persistent)
            .await
    }
}

impl<B> PasskeySignInManager for CombinedNativeManager<B>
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
        self.sign_in.passkey_sign_in(response, policy).await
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

type BridgeUserComponents = NativeUserComponents<
    PlainUserStore,
    DefaultUserValidator,
    DefaultPasswordHasher<OsRandomBytes>,
    DefaultPasswordValidator,
    UpperInvariantLookupNormalizer,
    DefaultIdentityErrorDescriber,
    AuthenticatorTokenProvider,
    NamedAccountSignInPolicy,
>;

type BridgeRoleComponents = NativeRoleComponents<
    DefaultRoleValidator,
    DefaultIdentityErrorDescriber,
    UpperInvariantLookupNormalizer,
>;

pub struct CombinedNativeComponents {
    users: BridgeUserComponents,
    roles: BridgeRoleComponents,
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
        <BridgeUserComponents as IdentityComponents<B, P>>::reserve_password_work(&self.users)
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

fn generate_base32_authenticator_key() -> Result<AuthenticatorKey, ()> {
    const ALPHABET: &[u8; 32] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZ234567";
    let mut raw = [0u8; 32];
    OsRandomBytes.fill_bytes(&mut raw).map_err(|_| ())?;
    let mut out = String::with_capacity(32);
    for b in raw {
        let idx = usize::from(b & 0x1F);
        let ch = ALPHABET.get(idx).copied().ok_or(())?;
        out.push(char::from(ch));
    }
    AuthenticatorKey::parse(out).map_err(|_| ())
}

// ---------------------------------------------------------------------------
// Concrete IdentityPolicies & IdentityStores Type Aliases
// ---------------------------------------------------------------------------

/// Concrete `IdentityPolicies` bundle shared by memory and `SQLx` bridge definitions.
pub(crate) type BridgePolicies = IdentityPolicies<
    Missing,
    Selected<AuthenticatorTokenProvider>,
    Selected<BridgeExternalVerifier>,
    Selected<BridgePasskeyPolicy>,
    Selected<RotatingTokenProvider>,
    Selected<BridgeBrowserPolicy>,
    Missing,
    Missing,
    Missing,
    Selected<NativePrincipalPolicy>,
    Selected<RotatingTokenProvider>,
    Selected<NativeCookiePolicy<CookieSessionManager<RotatingTicketFormat>>>,
    Selected<KeyRingSource>,
>;

type BridgeStores<B, Ac, Se, Ke, Co, De, No, Jo> = IdentityStores<
    B,
    Selected<Ac>,
    Selected<Se>,
    Selected<Ke>,
    Missing,
    Missing,
    Missing,
    Missing,
    Missing,
    Selected<Co>,
    Selected<De>,
    Selected<No>,
    Selected<Jo>,
    Missing,
    Missing,
    Missing,
>;

/// Typed error mapper lifting `IdentityError` directly into `IdentityStatusOrError`.
pub type BridgeErrorMap = fn(IdentityError) -> IdentityStatusOrError;

/// Prepared `IdentityDefinition` parameterized by concrete backend and store adapters.
pub type BridgeDefinition<B, Ac, Se, Ke, Co, De, No, Jo> = IdentityDefinition<
    BridgeStores<B, Ac, Se, Ke, Co, De, No, Jo>,
    CombinedNativeComponents,
    BridgePolicies,
    BridgeErrorMap,
>;

pub(crate) type MemoryBridgeDefinition = BridgeDefinition<
    MemoryNativeBackend,
    MemoryAccountSnapshots,
    MemorySessionStore,
    MemoryKeyStore,
    MemoryConsentStore,
    MemoryRequestStore,
    MemoryRequestStore,
    MemoryRequestStore,
>;

#[cfg(feature = "sqlx-turso")]
pub(crate) type SqlxBridgeDefinition = BridgeDefinition<
    SqlxIdentityStore,
    AtomicAccounts,
    SessionRepository<RotatingTicketFormat>,
    SharedSqlxKeyRepository,
    SqlRecordAdapter<Vec<u8>, RawBytesCodec>,
    RequestRepository<Vec<u8>, RawBytesCodec>,
    RequestRepository<Vec<u8>, RawBytesCodec>,
    RequestRepository<Vec<u8>, RawBytesCodec>,
>;

/// Regional `EffectConstruction` capability for bridge workflow `Effect`s.
pub(crate) type IdentityConstruction = EffectConstruction<IdentityEffectEnv, IdentityStatusOrError>;

fn slice_to_owned_string(s: mojo_effect_bridge::abi::MojoSlice) -> Result<String, IdentityStatus> {
    // SAFETY: caller guarantees slices are readable for the duration of `create`.
    let bytes = unsafe { s.as_bytes() }.ok_or(IdentityStatus::Invalid)?;
    core::str::from_utf8(bytes)
        .map(str::to_owned)
        .map_err(|_| IdentityStatus::Invalid)
}

fn slice_to_owned_bytes(s: mojo_effect_bridge::abi::MojoSlice) -> Result<Vec<u8>, IdentityStatus> {
    // SAFETY: caller guarantees slices are readable for the duration of `create`.
    let bytes = unsafe { s.as_bytes() }.ok_or(IdentityStatus::Invalid)?;
    Ok(bytes.to_vec())
}

/// One compiled administrative operation policy inside `AdminPolicyMap`.
#[derive(Clone)]
pub struct CompiledAdminPolicy {
    pub policy: RoleClaimAuthorizationPolicy,
    pub require_recent: bool,
}

/// Server-configured fail-closed policy map governing all `PERM_OP_*` operations.
///
/// Operations `0..=9` (all administrative RBAC/account operations) have NO default policy:
/// omitting an operation fails closed (`Unauthorized`). Multiple rules for the same `op_kind`
/// combine conjunctively into ONE `RoleClaimAuthorizationPolicy`.
#[derive(Clone, Default)]
pub struct AdminPolicyMap {
    by_op: [Option<CompiledAdminPolicy>; 11],
}

impl AdminPolicyMap {
    const fn index_for_op(op: &PermissionOperation) -> usize {
        match op {
            PermissionOperation::AccountsRead => 0,
            PermissionOperation::AccountMutation => 1,
            PermissionOperation::MembershipAdd => 2,
            PermissionOperation::MembershipRemove => 3,
            PermissionOperation::RolesRead => 4,
            PermissionOperation::RoleCreate => 5,
            PermissionOperation::RoleRename => 6,
            PermissionOperation::RoleDelete => 7,
            PermissionOperation::RoleClaimAdd => 8,
            PermissionOperation::RoleClaimRemove => 9,
            PermissionOperation::Application(_) => 10,
        }
    }

    /// Look up the explicitly configured policy for `op` (`None` => fail closed).
    #[must_use]
    pub fn policy_for(&self, op: &PermissionOperation) -> Option<&CompiledAdminPolicy> {
        self.by_op.get(Self::index_for_op(op)).and_then(Option::as_ref)
    }

    /// Resolve the live DB authorization policy and recent-auth requirement for `op`.
    ///
    /// - Administrative operations (`0..=9`) MUST be explicitly configured in `AdminPolicyMap`;
    ///   missing entries return `None` (fail closed).
    /// - `PermissionOperation::Application(_)` uses the explicit `PERM_OP_APPLICATION` rule when
    ///   configured, or requires the exact DB permission claim `("permission", action)` when
    ///   `action` is non-empty (still live DB-backed and fail-closed).
    #[must_use]
    pub fn resolve_policy(
        &self,
        op: &PermissionOperation,
        action: &str,
    ) -> Option<(RoleClaimAuthorizationPolicy, bool)> {
        if let Some(compiled) = self.policy_for(op) {
            return Some((compiled.policy.clone(), compiled.require_recent));
        }
        if matches!(op, PermissionOperation::Application(_)) && !action.trim().is_empty() {
            return Some((RoleClaimAuthorizationPolicy::require_permission(action), false));
        }
        None
    }

    /// Parse and compile server-configured `IdentityAdminPolicyRule` entries from C-ABI.
    ///
    /// # Safety
    /// When `len > 0`, `ptr` must point to `len` valid, readable `IdentityAdminPolicyRule` entries
    /// whose embedded `IdentitySlice` pointers remain readable for the duration of this call.
    ///
    /// # Errors
    /// Returns `IdentityStatus::Invalid` or `IdentityStatus::Configuration` on null pointers with
    /// non-zero count, unknown `op_kind`/`req_kind`, or empty operands.
    pub unsafe fn from_abi(
        ptr: *const IdentityAdminPolicyRule,
        len: usize,
    ) -> Result<Self, IdentityStatus> {
        let mut by_op: [Option<CompiledAdminPolicy>; 11] = Default::default();
        if len == 0 {
            return Ok(Self { by_op });
        }
        if ptr.is_null() {
            return Err(IdentityStatus::Invalid);
        }
        // SAFETY: caller guarantees `ptr` points to `len` readable `IdentityAdminPolicyRule` items.
        let rules = unsafe { core::slice::from_raw_parts(ptr, len) };
        for rule in rules {
            let slot_idx = usize::from(rule.op_kind);
            let Some(slot) = by_op.get_mut(slot_idx) else {
                return Err(IdentityStatus::Configuration);
            };
            let raw_req = IdentityAuthRequirement {
                kind: rule.req_kind,
                pad: [0u8; 7],
                primary: rule.primary,
                secondary: rule.secondary,
            };
            let parsed = parse_abi_requirement(&raw_req)?;
            let compiled = compile_parsed_requirement(&parsed)?;
            let req_recent = rule.require_recent != 0;
            if let Some(existing) = slot {
                if compiled != AuthorizationRequirement::Authenticated {
                    existing.policy = existing.policy.clone().with_requirement(compiled);
                }
                existing.require_recent |= req_recent;
            } else {
                let mut policy = RoleClaimAuthorizationPolicy::require_authenticated_user();
                if compiled != AuthorizationRequirement::Authenticated {
                    policy = policy.with_requirement(compiled);
                }
                *slot = Some(CompiledAdminPolicy {
                    policy,
                    require_recent: req_recent,
                });
            }
        }
        Ok(Self { by_op })
    }
}

/// Startup-only validated bootstrap plan executed once through an unspent `IdentityBootstrapHandle`.
pub struct ParsedBootstrapPlan {
    pub roles: Vec<String>,
    pub role_claims: Vec<(String, String, String)>,
    pub accounts: Vec<(String, String, Vec<String>)>,
}

impl ParsedBootstrapPlan {
    /// Parse a C-ABI `IdentityBootstrapPlan` without silent clamping or defaults.
    ///
    /// # Errors
    /// Returns `IdentityStatus::Invalid` or `IdentityStatus::Configuration` on malformed pointers
    /// or invalid UTF-8 / empty required fields.
    pub fn from_abi(raw: &IdentityBootstrapPlan) -> Result<Self, IdentityStatus> {
        let mut roles = Vec::with_capacity(raw.roles_len);
        if raw.roles_len > 0 {
            if raw.roles_ptr.is_null() {
                return Err(IdentityStatus::Invalid);
            }
            // SAFETY: caller guarantees `roles_ptr` points to `roles_len` readable slices.
            let slice = unsafe { core::slice::from_raw_parts(raw.roles_ptr, raw.roles_len) };
            for item in slice {
                let name = slice_to_owned_string(*item)?.trim().to_owned();
                if name.is_empty() {
                    return Err(IdentityStatus::Configuration);
                }
                roles.push(name);
            }
        }

        let mut role_claims = Vec::with_capacity(raw.role_claims_len);
        if raw.role_claims_len > 0 {
            if raw.role_claims_ptr.is_null() {
                return Err(IdentityStatus::Invalid);
            }
            // SAFETY: caller guarantees `role_claims_ptr` points to `role_claims_len` valid entries.
            let slice =
                unsafe { core::slice::from_raw_parts(raw.role_claims_ptr, raw.role_claims_len) };
            for entry in slice {
                let role_name = slice_to_owned_string(entry.role_name)?.trim().to_owned();
                let claim_type = slice_to_owned_string(entry.claim_type)?.trim().to_owned();
                let claim_value = slice_to_owned_string(entry.claim_value)?;
                if role_name.is_empty() || claim_type.is_empty() || claim_value.is_empty() {
                    return Err(IdentityStatus::Configuration);
                }
                role_claims.push((role_name, claim_type, claim_value));
            }
        }

        let mut accounts = Vec::with_capacity(raw.accounts_len);
        if raw.accounts_len > 0 {
            if raw.accounts_ptr.is_null() {
                return Err(IdentityStatus::Invalid);
            }
            // SAFETY: caller guarantees `accounts_ptr` points to `accounts_len` valid entries.
            let slice =
                unsafe { core::slice::from_raw_parts(raw.accounts_ptr, raw.accounts_len) };
            for entry in slice {
                let username = slice_to_owned_string(entry.username)?.trim().to_owned();
                let password = slice_to_owned_string(entry.password)?;
                let roles_csv = slice_to_owned_string(entry.roles_csv)?;
                if username.is_empty() || password.is_empty() {
                    return Err(IdentityStatus::Configuration);
                }
                let acct_roles: Vec<String> = roles_csv
                    .split(',')
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_owned)
                    .collect();
                accounts.push((username, password, acct_roles));
            }
        }

        Ok(Self {
            roles,
            role_claims,
            accounts,
        })
    }
}

/// Parsed owned configuration validated from C-ABI `IdentityConfig`.
#[derive(Clone)]
pub struct ParsedIdentityConfig {
    pub self_lifetime_secs: i64,
    pub recent_lifetime_secs: i64,
    pub session_lifetime_secs: u64,
    pub bearer_lifetime_secs: u64,
    pub cookie_header_limit_bytes: NonZeroUsize,
    pub bearer_header_limit_bytes: NonZeroUsize,
    pub password_hash_iterations: u32,
    pub enabled_policies: u32,
    pub enabled_capabilities: u32,
    pub cookie_same_site: CookieSameSite,
    pub cookie_secure: bool,
    pub cookie_http_only: bool,
    pub cookie_allow_refresh: bool,
    pub auth_scheme: String,
    pub cookie_name: String,
    pub cookie_path: String,
    pub trusted_origins: Vec<String>,
    pub initial_keyring_xml: String,
    pub passkey_rp_id: String,
    pub passkey_rp_name: String,
    pub passkey_origin: String,
    pub external_shared_secret: Vec<u8>,
    pub key_repo_owner: String,
    pub default_registration_roles: Vec<String>,
    pub admin_policies: Arc<AdminPolicyMap>,
}

fn parse_default_registration_roles(raw_csv: &str) -> Result<Vec<String>, IdentityStatus> {
    let roles: Vec<String> = raw_csv
        .split(',')
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
        .collect();
    for role_name in &roles {
        if UserName::parse(role_name).is_err() {
            return Err(IdentityStatus::Configuration);
        }
    }
    Ok(roles)
}

impl ParsedIdentityConfig {
    /// Parse and validate raw C-ABI `IdentityConfig` without inventing hidden defaults.
    ///
    /// # Errors
    /// Returns `IdentityStatus::Invalid` or `Configuration` on bad UTF-8, invalid lifetimes,
    /// invalid `SameSite`, or missing mandatory fields.
    pub fn from_abi(raw: &IdentityConfig) -> Result<Self, IdentityStatus> {
        if raw.self_lifetime_secs <= 0
            || raw.recent_lifetime_secs <= 0
            || raw.recent_lifetime_secs > raw.self_lifetime_secs
            || raw.session_lifetime_secs == 0
            || raw.bearer_lifetime_secs == 0
            || raw.password_hash_iterations == 0
        {
            return Err(IdentityStatus::Configuration);
        }

        let cookie_same_site = match raw.cookie_same_site {
            COOKIE_SAMESITE_STRICT => CookieSameSite::Strict,
            COOKIE_SAMESITE_LAX => CookieSameSite::Lax,
            COOKIE_SAMESITE_NONE => CookieSameSite::None,
            _ => return Err(IdentityStatus::Configuration),
        };

        let auth_scheme = slice_to_owned_string(raw.auth_scheme)?;
        let cookie_name = slice_to_owned_string(raw.cookie_name)?;
        let cookie_path = slice_to_owned_string(raw.cookie_path)?;
        let trusted_origin_csv = slice_to_owned_string(raw.trusted_origin)?;
        let initial_keyring_xml = slice_to_owned_string(raw.initial_keyring_xml)?;
        let passkey_rp_id = slice_to_owned_string(raw.passkey_rp_id)?.trim().to_owned();
        let passkey_rp_name = slice_to_owned_string(raw.passkey_rp_name)?
            .trim()
            .to_owned();
        let passkey_origin = slice_to_owned_string(raw.passkey_origin)?.trim().to_owned();
        let external_shared_secret = slice_to_owned_bytes(raw.external_shared_secret)?;
        let key_repo_owner = slice_to_owned_string(raw.key_repo_owner)?.trim().to_owned();
        let default_registration_roles = parse_default_registration_roles(
            &slice_to_owned_string(raw.default_registration_roles)?,
        )?;
        // SAFETY: `IdentityConfig` caller upholds the FFI contract for `admin_policies_ptr`/`len`.
        let admin_policies = Arc::new(unsafe {
            AdminPolicyMap::from_abi(raw.admin_policies_ptr, raw.admin_policies_len)?
        });

        if auth_scheme.trim().is_empty()
            || cookie_name.trim().is_empty()
            || cookie_path.is_empty()
            || !cookie_path.starts_with('/')
            || cookie_path
                .bytes()
                .any(|b| b.is_ascii_control() || b.is_ascii_whitespace() || b == b';')
            || initial_keyring_xml.trim().is_empty()
        {
            return Err(IdentityStatus::Configuration);
        }

        let cookie_header_limit_bytes = NonZeroUsize::new(raw.cookie_header_limit_bytes)
            .ok_or(IdentityStatus::Configuration)?;
        let bearer_header_limit_bytes = NonZeroUsize::new(raw.bearer_header_limit_bytes)
            .ok_or(IdentityStatus::Configuration)?;

        let trusted_origins: Vec<String> = trusted_origin_csv
            .split(',')
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned)
            .collect();
        if (raw.enabled_policies & POL_BROWSER_CSRF) != 0 && trusted_origins.is_empty() {
            return Err(IdentityStatus::Configuration);
        }
        if (raw.enabled_policies & POL_PASSKEYS) != 0
            && (passkey_rp_id.is_empty() || passkey_rp_name.is_empty() || passkey_origin.is_empty())
        {
            return Err(IdentityStatus::Configuration);
        }
        if (raw.enabled_capabilities & CAP_KEYRING) != 0 && key_repo_owner.is_empty() {
            return Err(IdentityStatus::Configuration);
        }

        Ok(Self {
            self_lifetime_secs: raw.self_lifetime_secs,
            recent_lifetime_secs: raw.recent_lifetime_secs,
            session_lifetime_secs: raw.session_lifetime_secs,
            bearer_lifetime_secs: raw.bearer_lifetime_secs,
            cookie_header_limit_bytes,
            bearer_header_limit_bytes,
            password_hash_iterations: raw.password_hash_iterations,
            enabled_policies: raw.enabled_policies,
            enabled_capabilities: raw.enabled_capabilities,
            cookie_same_site,
            cookie_secure: raw.cookie_secure != 0,
            cookie_http_only: raw.cookie_http_only != 0,
            cookie_allow_refresh: raw.cookie_allow_refresh != 0,
            auth_scheme,
            cookie_name,
            cookie_path,
            trusted_origins,
            initial_keyring_xml,
            passkey_rp_id,
            passkey_rp_name,
            passkey_origin,
            external_shared_secret,
            key_repo_owner,
            default_registration_roles,
            admin_policies,
        })
    }
}

/// Lightweight Effect environment forwarding host cancellation from `SharedTokioHandle`.
#[derive(EffectEnvironment)]
#[effect_environment(cancellation = cancellation)]
pub struct IdentityEffectEnv {
    cancellation: Cancellation,
}

impl IdentityEffectEnv {
    /// Wrap a host `Cancellation` handle as an `IdentityEffectEnv`.
    #[must_use]
    pub const fn new(cancellation: Cancellation) -> Self {
        Self { cancellation }
    }
}

/// Composed Effect type returned by every Identity workflow builder.
pub type IdentityEffect = Effect<IdentityOpOutcome, IdentityStatusOrError, IdentityEffectEnv>;

/// Shared regional handles (`GrantHandle`, `IdentityConstruction`, `PreparedMemory`) captured
/// by lazy `Effect` steps.
///
/// Field drop order releases `grants` and `storage` (both in `REGION_ID_META`) strictly before
/// `memory` can drop `PreparedMemory`.
pub(crate) struct EffectServices {
    grants: GrantHandle,
    storage: IdentityConstruction,
    max_result_text_bytes: usize,
    memory: Arc<PreparedMemory<'static>>,
}

impl EffectServices {
    fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            grants: self.grants.try_clone()?,
            storage: self.storage.try_clone()?,
            max_result_text_bytes: self.max_result_text_bytes,
            memory: Arc::clone(&self.memory),
        })
    }

    /// Place an `IdentityResultBuf` inside `REGION_ID_META` via `regional_into_raw`.
    fn alloc_result(&self, buf: IdentityResultBuf) -> Result<*mut c_void, IdentityStatusOrError> {
        buf.into_regional_raw(&self.memory)
            .map_err(IdentityStatusOrError::from_memory)
    }

    /// Insert an unforgeable grant entry into the regional `GrantTable`.
    fn insert_grant(&self, entry: GrantEntry) -> Result<u64, IdentityStatusOrError> {
        self.grants
            .try_insert(entry)
            .map_err(IdentityStatusOrError::Identity)
    }

    /// Allocate a regional result buffer and insert a paired grant without leaking either on failure.
    fn insert_grant_with_result(
        &self,
        entry: GrantEntry,
        buf: IdentityResultBuf,
    ) -> Result<(u64, *mut c_void), IdentityStatusOrError> {
        let gid = self.insert_grant(entry)?;
        match self.alloc_result(buf) {
            Ok(ptr) => Ok((gid, ptr)),
            Err(err) => {
                let _ = self.grants.release(gid);
                Err(err)
            }
        }
    }

    /// Format UTF-8 output directly into a regional `Text<'static>` in `REGION_ID_META` via
    /// `effect::memory_write!` (ZERO heap `String` / `format!` / `Vec::join`), enforcing
    /// consumer's explicit `result_text_bytes` budget ceiling.
    fn format_regional_text(
        &self,
        capacity: usize,
        write: impl FnOnce(&mut Text<'static>) -> core::fmt::Result,
    ) -> Result<ResultField, IdentityStatusOrError> {
        if capacity == 0 {
            return Ok(ResultField::empty());
        }
        if capacity > self.max_result_text_bytes {
            return Err(IdentityStatusOrError::from_memory(
                MemoryError::ValueTooLarge {
                    requested: Bytes::new(capacity),
                    capacity: Bytes::new(self.max_result_text_bytes),
                },
            ));
        }
        let mut text = self
            .memory
            .text(REGION_ID_META, Bytes::new(capacity))
            .map_err(IdentityStatusOrError::from_memory)?;
        write(&mut text).map_err(|_| {
            IdentityStatusOrError::from_memory(MemoryError::ValueTooLarge {
                requested: Bytes::new(capacity),
                capacity: text.capacity(),
            })
        })?;
        Ok(ResultField::regional(text.into_buffer()))
    }
}

fn format_joined_regional<'a, I>(
    svc: &EffectServices,
    items: I,
    sep: &str,
) -> Result<ResultField, IdentityStatusOrError>
where
    I: Iterator<Item = &'a str> + Clone,
{
    let mut total_len = 0usize;
    for (idx, item) in items.clone().enumerate() {
        if idx > 0 {
            total_len = total_len.checked_add(sep.len()).ok_or_else(|| {
                IdentityStatusOrError::from_memory(MemoryError::ArithmeticOverflow)
            })?;
        }
        total_len = total_len
            .checked_add(item.len())
            .ok_or_else(|| IdentityStatusOrError::from_memory(MemoryError::ArithmeticOverflow))?;
    }
    svc.format_regional_text(total_len, |text| {
        for (idx, item) in items.enumerate() {
            if idx > 0 {
                memory_write! {
                    into: *text,
                    format: format_args!("{sep}{item}"),
                }?;
            } else {
                memory_write! {
                    into: *text,
                    format: format_args!("{item}"),
                }?;
            }
        }
        Ok(())
    })
}

fn fail_memory<A: Send + 'static>(
    storage: &IdentityConstruction,
    mem: MemoryError,
) -> Effect<A, IdentityStatusOrError, IdentityEffectEnv> {
    Effect::construction_refused(storage, mem)
}

fn check_policy_bits(
    enabled_policies: u32,
    bit: u32,
    name: &'static str,
) -> Result<(), IdentityStatusOrError> {
    if (enabled_policies & bit) == 0 {
        return Err(IdentityError::MissingPolicy(name).into());
    }
    Ok(())
}

fn check_cap_bits(
    enabled_capabilities: u32,
    bit: u32,
    cap: effect_server_identity::CapabilityName,
) -> Result<(), IdentityStatusOrError> {
    if (enabled_capabilities & bit) == 0 {
        return Err(IdentityError::MissingCapability(cap).into());
    }
    Ok(())
}

fn then_ok(
    storage: &IdentityConstruction,
    program: Effect<(), IdentityStatusOrError, IdentityEffectEnv>,
) -> IdentityEffect {
    effect_map! {
        storage: storage,
        program: program,
        map: |()| IdentityOpOutcome::ok(),
    }
}

fn then_marshal<A, F>(
    program: Effect<A, IdentityStatusOrError, IdentityEffectEnv>,
    svc: EffectServices,
    marshal: F,
) -> IdentityEffect
where
    A: Send + 'static,
    F: Fn(A, &EffectServices) -> Result<IdentityOpOutcome, IdentityStatusOrError>
        + Copy
        + Send
        + Sync
        + 'static,
{
    let outer_storage = match svc.storage.try_clone() {
        Ok(s) => s,
        Err(mem) => return fail_memory(&svc.storage, mem),
    };
    effect! {
        bind;
        storage: &outer_storage,
        program: program,
        body: move |val| match svc.try_clone() {
            Ok(s) => {
                let step_storage = match s.storage.try_clone() {
                    Ok(st) => st,
                    Err(mem) => return fail_memory(&s.storage, mem),
                };
                effect_try_sync! {
                    once;
                    storage: &step_storage,
                    body: move || marshal(val, &s),
                }
            }
            Err(mem) => fail_memory(&svc.storage, mem),
        },
    }
}

/// Concrete typed Identity stack generic over the underlying backend (`MemoryNativeBackend`
/// or `SqlxIdentityStore`).
pub struct TypedIdentityStack<B, Ac, Se, Ke, Co, De, No, Jo>
where
    B: NativeBackend,
    Ac: Send + Sync + 'static,
    Se: Send + Sync + 'static,
    Ke: Send + Sync + 'static,
    Co: Send + Sync + 'static,
    De: Send + Sync + 'static,
    No: Send + Sync + 'static,
    Jo: Send + Sync + 'static,
{
    pub definition: BridgeDefinition<B, Ac, Se, Ke, Co, De, No, Jo>,
    pub backend: B,
}

#[cfg(feature = "sqlx-turso")]
pub type SqlxIdentityStack = TypedIdentityStack<
    SqlxIdentityStore,
    AtomicAccounts,
    SessionRepository<RotatingTicketFormat>,
    SharedSqlxKeyRepository,
    SqlRecordAdapter<Vec<u8>, RawBytesCodec>,
    RequestRepository<Vec<u8>, RawBytesCodec>,
    RequestRepository<Vec<u8>, RawBytesCodec>,
    RequestRepository<Vec<u8>, RawBytesCodec>,
>;

/// Concrete store-agnostic in-memory Identity stack.
pub type MemoryIdentityStack = TypedIdentityStack<
    MemoryNativeBackend,
    MemoryAccountSnapshots,
    MemorySessionStore,
    MemoryKeyStore,
    MemoryConsentStore,
    MemoryRequestStore,
    MemoryRequestStore,
    MemoryRequestStore,
>;

/// Exact `RegionalOwner` layout for the backend `TypedIdentityStack` stored in `REGION_ID_META`.
///
/// # Errors
/// Returns `MemoryError::ArithmeticOverflow` or `MemoryError::InvalidLayout` if the combined
/// backend layout cannot be represented.
pub const fn backend_stack_owner_layout() -> Result<Layout, MemoryError> {
    let mem = RegionalOwner::<MemoryIdentityStack, RegionAllocator<'static>>::layout();
    #[cfg(feature = "sqlx-turso")]
    {
        let sqlx = RegionalOwner::<SqlxIdentityStack, RegionAllocator<'static>>::layout();
        let size = if sqlx.size() > mem.size() {
            sqlx.size()
        } else {
            mem.size()
        };
        let align = if sqlx.align() > mem.align() {
            sqlx.align()
        } else {
            mem.align()
        };
        let Some(padded) = align_up(size, align) else {
            return Err(MemoryError::ArithmeticOverflow);
        };
        match Layout::from_size_align(padded, align) {
            Ok(layout) => Ok(layout),
            Err(_) => Err(MemoryError::InvalidLayout),
        }
    }
    #[cfg(not(feature = "sqlx-turso"))]
    {
        Ok(mem)
    }
}

/// Authorized grant produced inside `authorize_once_effect`.
enum AuthorizedGrant {
    Permission(PermissionGrant),
    Scope(ScopeGrant),
    Role(RoleGrant, RoleId),
}

/// Actor proof passed into `authorize_permission_effect` (ordinary `SelfGrant` vs fresh `RecentSelfGrant`).
enum AuthorizeActor {
    Ordinary(SelfGrant),
    Recent(RecentSelfGrant),
}

/// Owned input bundle for `run_authorize_permission`.
struct AuthorizePermissionInput {
    actor: AuthorizeActor,
    action: Arc<str>,
    resource: Arc<str>,
    target: PermissionTarget,
    operation: PermissionOperation,
    admin_policies: Arc<AdminPolicyMap>,
    self_lifetime_secs: i64,
    make_scope: bool,
}

/// Fail-closed denied `PermissionDecision`.
const fn denied_decision(
    expires_at: OffsetDateTime,
    target: PermissionTarget,
    operation: PermissionOperation,
) -> PermissionDecision {
    PermissionDecision {
        allowed: false,
        revision: Uuid::nil(),
        expires_at,
        target,
        operation,
    }
}

/// Evaluate a real DB-backed administrative authorization decision driven strictly by
/// server-configured `AdminPolicyMap`, reloading user + roles + user claims + `role_claims`
/// and computing the deterministic SHA-256 `revision` digest (ZERO tautological bypasses).
#[allow(clippy::too_many_arguments)]
async fn evaluate_bridge_admin_decision<B>(
    backend: &B,
    actor_id: UserId,
    admin_policies: &AdminPolicyMap,
    expected_action: &Arc<str>,
    expected_resource: &Arc<str>,
    actual_action: &Arc<str>,
    actual_resource: &Arc<str>,
    target: PermissionTarget,
    operation: PermissionOperation,
    expires_at: OffsetDateTime,
) -> Result<PermissionDecision, IdentityError>
where
    B: NativeBackend + UserClaimStore + UserRoleStore + RoleStore + RoleClaimStore + Send + Sync,
{
    if actual_action != expected_action || actual_resource != expected_resource {
        return Ok(denied_decision(expires_at, target, operation));
    }
    let Some((policy, _require_recent)) =
        admin_policies.resolve_policy(&operation, actual_action.as_ref())
    else {
        return Ok(denied_decision(expires_at, target, operation));
    };
    evaluate_actor_decision(
        backend,
        actor_id,
        &policy,
        &ClaimsIdentityOptions::default(),
        target,
        operation,
        expires_at,
    )
    .await
}

/// Evaluate real DB-backed per-record visibility policy for `accounts_page` / `roles_page`.
async fn evaluate_bridge_page_allow<B>(
    backend: &B,
    actor_id: UserId,
    admin_policies: &AdminPolicyMap,
    operation: PermissionOperation,
) -> Result<bool, IdentityError>
where
    B: NativeBackend + UserClaimStore + UserRoleStore + RoleStore + RoleClaimStore + Send + Sync,
{
    let Some(compiled) = admin_policies.policy_for(&operation) else {
        return Ok(false);
    };
    evaluate_actor_policy(
        backend,
        actor_id,
        &compiled.policy,
        &ClaimsIdentityOptions::default(),
    )
    .await
}

/// Prepared durable request payload for `durable_request_effect`.
enum DurablePrepared {
    Deliver(SelfGrant, Vec<u8>),
    Notify(SelfGrant, Vec<u8>),
    Job(RecentSelfGrant, Vec<u8>),
}

/// Trait alias pairing contextual future factory builders with
/// `Effect::stored_exit_future_with_context_layouts`.
trait BridgeContextFutureFactory<A, E, R>:
    Fn(Arc<R>, NativeContext) -> Self::Future + Send + Sync + 'static
{
    /// Concrete future returned on each invocation.
    type Future: Future<Output = Exit<A, E>> + Send + 'static;
}

impl<A, E, R, F, P> BridgeContextFutureFactory<A, E, R> for F
where
    F: Fn(Arc<R>, NativeContext) -> P + Send + Sync + 'static,
    P: Future<Output = Exit<A, E>> + Send + 'static,
{
    type Future = P;
}

async fn run_authenticate_bearer<B: NativeBackend>(
    token: String,
    authority: IdentityAuthority<B>,
    policies: Arc<BridgePolicies>,
) -> Result<Option<SelfGrant>, IdentityError> {
    let provider = policies.token_provider()?;
    authority.bearer(provider, &token).await
}

async fn run_validate_antiforgery<B: NativeBackend + BrowserContextStore>(
    headers: http::HeaderMap,
    authority: IdentityAuthority<B>,
    policies: Arc<BridgePolicies>,
) -> Result<(), IdentityError> {
    let browser = policies
        .browser_security()?
        .bind_browser(authority.backend().clone(), authority.clock())?;
    browser
        .authorize(&headers)
        .await
        .map_err(IdentityError::Policy)
}

async fn evaluate_bound_decision<B>(
    backend: B,
    uid: UserId,
    ok_binding: bool,
    policy: RoleClaimAuthorizationPolicy,
    target: PermissionTarget,
    operation: PermissionOperation,
    decision_expires: OffsetDateTime,
) -> Result<PermissionDecision, IdentityError>
where
    B: NativeBackend + UserClaimStore + UserRoleStore + RoleStore + RoleClaimStore + Send + Sync,
{
    if !ok_binding {
        return Ok(denied_decision(decision_expires, target, operation));
    }
    evaluate_actor_decision(
        &backend,
        uid,
        &policy,
        &ClaimsIdentityOptions::default(),
        target,
        operation,
        decision_expires,
    )
    .await
}

async fn run_authorize_permission<B>(
    input: AuthorizePermissionInput,
    authority: IdentityAuthority<B>,
    _policies: Arc<BridgePolicies>,
) -> Result<(AuthorizedGrant, Uuid, OffsetDateTime), IdentityError>
where
    B: NativeBackend + UserClaimStore + UserRoleStore + RoleStore + RoleClaimStore + Send + Sync,
{
    let AuthorizePermissionInput {
        actor,
        action,
        resource,
        target,
        operation,
        admin_policies,
        self_lifetime_secs,
        make_scope,
    } = input;
    let Some((policy, require_recent)) =
        admin_policies.resolve_policy(&operation, action.as_ref())
    else {
        return Err(IdentityError::Unauthorized);
    };
    if require_recent && matches!(actor, AuthorizeActor::Ordinary(_)) {
        return Err(IdentityError::Unauthorized);
    }
    let decision_expires = match &actor {
        AuthorizeActor::Ordinary(g) => g.expires_at(),
        AuthorizeActor::Recent(_) => authority
            .clock()
            .now()
            .checked_add(time::Duration::seconds(self_lifetime_secs))
            .ok_or(IdentityError::Configuration("permission expiry overflow"))?,
    };
    let decide_act = Arc::clone(&action);
    let decide_res = Arc::clone(&resource);
    let decide_tgt = target.clone();
    let decide_op = operation;
    let decide_backend = authority.backend().clone();
    let decide_policy = policy;
    let make_decision = move |uid: UserId, a: Arc<str>, r: Arc<str>| {
        evaluate_bound_decision(
            decide_backend.clone(),
            uid,
            a == decide_act && r == decide_res,
            decide_policy.clone(),
            decide_tgt.clone(),
            decide_op.clone(),
            decision_expires,
        )
    };
    let permission = match &actor {
        AuthorizeActor::Ordinary(ordinary) => {
            authority
                .permission(ordinary, Arc::clone(&action), Arc::clone(&resource), make_decision)
                .await?
        }
        AuthorizeActor::Recent(recent) => {
            authority
                .permission_recent(
                    recent,
                    Arc::clone(&action),
                    Arc::clone(&resource),
                    make_decision,
                )
                .await?
        }
    };
    let revision = permission.revision();
    let expires_at = permission.expires_at();
    if make_scope {
        let scope = authority.scope(permission)?;
        return Ok((AuthorizedGrant::Scope(scope), revision, expires_at));
    }
    if let PermissionTarget::Role(role_id) = target {
        let role_grant = authority.role(permission, role_id).await?;
        return Ok((AuthorizedGrant::Role(role_grant, role_id), revision, expires_at));
    }
    Ok((AuthorizedGrant::Permission(permission), revision, expires_at))
}

async fn run_authorize_policy<B>(
    (actor, policy): (SelfGrant, RoleClaimAuthorizationPolicy),
    authority: IdentityAuthority<B>,
    _policies: Arc<BridgePolicies>,
) -> Result<bool, IdentityError>
where
    B: NativeBackend + UserClaimStore + UserRoleStore + RoleStore + RoleClaimStore + Send + Sync,
{
    let user = authority.revalidate(&actor).await?;
    evaluate_actor_policy(
        authority.backend(),
        user.id(),
        &policy,
        &ClaimsIdentityOptions::default(),
    )
    .await
}

async fn run_mutate_user_claim_op<B: NativeBackend + UserClaimStore>(
    native: CombinedNativeManager<B>,
    user: IdentityUser,
    (claim, add): (IdentityClaim, bool),
) -> Result<(), IdentityError> {
    let res = if add {
        native.user_manager().add_claim(&user, claim).await
    } else {
        native.user_manager().remove_claim(&user, &claim).await
    };
    if res.succeeded() {
        Ok(())
    } else {
        Err(IdentityError::Native(res))
    }
}

async fn run_register_with_default_roles<B>(
    native: CombinedNativeManager<B>,
    (input, default_roles): (RegistrationInput, Vec<String>),
    _authority: IdentityAuthority<B>,
    _policies: Arc<BridgePolicies>,
) -> Result<AccountView, IdentityError>
where
    B: NativeBackend + UserRoleStore,
    CombinedNativeManager<B>: SignInService,
    <CombinedNativeManager<B> as SignInService>::UserManager:
        UserPasswordManager + UserRoleManager,
{
    let user = native
        .user_manager()
        .create_with_password(input.user, &input.password)
        .await
        .map_err(IdentityError::Native)?;
    for role_name in default_roles {
        let res = native.user_manager().add_to_role(&user, &role_name).await;
        if !res.succeeded() {
            return Err(IdentityError::Native(res));
        }
    }
    Ok(AccountView::from_user(&user))
}

async fn run_bootstrap_plan<B>(
    native: CombinedNativeManager<B>,
    plan: ParsedBootstrapPlan,
    authority: IdentityAuthority<B>,
    _policies: Arc<BridgePolicies>,
) -> Result<(), IdentityError>
where
    B: NativeBackend + UserRoleStore + RoleStore + RoleClaimStore,
    CombinedNativeManager<B>: SignInService + RoleLifecycleManager + RoleClaimManager,
    <CombinedNativeManager<B> as SignInService>::UserManager:
        UserLifecycleManager + UserPasswordManager + UserRoleManager,
{
    let lookup_norm = UpperInvariantLookupNormalizer::new();

    for role_name in plan.roles {
        let parsed = UserName::parse(&role_name)
            .map_err(|_| IdentityError::Configuration("invalid bootstrap role name"))?;
        let raw_norm = lookup_norm
            .normalize_name(Some(parsed.as_str()))
            .ok_or(IdentityError::Configuration("invalid bootstrap role normalization"))?;
        let normalized = NormalizedUserName::parse(raw_norm)
            .map_err(|_| IdentityError::Configuration("invalid bootstrap normalized role"))?;
        let existing = authority
            .backend()
            .find_role_by_normalized_name(&normalized)
            .await
            .map_err(IdentityError::Store)?;
        if existing.is_none() {
            let _ = native.create(parsed).await.map_err(IdentityError::Native)?;
        }
    }

    for (role_name, claim_type, claim_value) in plan.role_claims {
        let raw_norm = lookup_norm
            .normalize_name(Some(role_name.as_str()))
            .ok_or(IdentityError::Configuration("invalid bootstrap role claim target"))?;
        let normalized = NormalizedUserName::parse(raw_norm)
            .map_err(|_| IdentityError::Configuration("invalid bootstrap normalized role"))?;
        let role = authority
            .backend()
            .find_role_by_normalized_name(&normalized)
            .await
            .map_err(IdentityError::Store)?
            .ok_or(IdentityError::Configuration("bootstrap role missing"))?;
        let ct = ClaimType::parse(&claim_type)
            .map_err(|_| IdentityError::Configuration("invalid bootstrap claim type"))?;
        let cv = ClaimValue::parse(&claim_value)
            .map_err(|_| IdentityError::Configuration("invalid bootstrap claim value"))?;
        let claim = IdentityClaim::new(ct, cv);
        let existing = authority
            .backend()
            .get_role_claims(&role.id())
            .await
            .map_err(IdentityError::Store)?;
        if !existing
            .iter()
            .any(|c| c.claim_type() == claim.claim_type() && c.claim_value() == claim.claim_value())
        {
            let res = native.add_claim(&role, claim).await;
            if !res.succeeded() {
                return Err(IdentityError::Native(res));
            }
        }
    }

    for (username, password, roles) in plan.accounts {
        let parsed = UserName::parse(&username)
            .map_err(|_| IdentityError::Configuration("invalid bootstrap username"))?;
        let raw_norm = lookup_norm
            .normalize_name(Some(parsed.as_str()))
            .ok_or(IdentityError::Configuration("invalid bootstrap username normalization"))?;
        let norm_user = NormalizedUserName::parse(raw_norm)
            .map_err(|_| IdentityError::Configuration("invalid bootstrap normalized username"))?;
        let existing = authority
            .backend()
            .find_user_by_normalized_name(&norm_user)
            .await
            .map_err(IdentityError::Store)?;
        let user = if let Some(u) = existing {
            u
        } else {
            native
                .user_manager()
                .create_with_password(IdentityUser::with_user_name(parsed), &password)
                .await
                .map_err(IdentityError::Native)?
        };
        let current_roles = authority
            .backend()
            .get_user_roles(&user.id())
            .await
            .map_err(IdentityError::Store)?;
        for role_name in roles {
            let Some(norm_role) = lookup_norm.normalize_name(Some(role_name.as_str())) else {
                return Err(IdentityError::Configuration("invalid bootstrap account role"));
            };
            let already = current_roles.iter().any(|r| {
                lookup_norm
                    .normalize_name(Some(r.as_str()))
                    .is_some_and(|nr| nr == norm_role)
            });
            if !already {
                let res = native.user_manager().add_to_role(&user, &role_name).await;
                if !res.succeeded() {
                    return Err(IdentityError::Native(res));
                }
            }
        }
    }

    Ok(())
}

async fn run_update_security_stamp<B: NativeBackend>(
    native: CombinedNativeManager<B>,
    actor: SelfGrant,
    authority: IdentityAuthority<B>,
    _policies: Arc<BridgePolicies>,
) -> Result<(), IdentityError> {
    let user = authority.revalidate(&actor).await?;
    let current = native
        .user_manager()
        .find_by_id(&user.id())
        .await
        .map_err(IdentityError::Native)?
        .ok_or(IdentityError::Unauthorized)?;
    let _ = native
        .user_manager()
        .update_security_stamp(current)
        .await
        .map_err(IdentityError::Native)?;
    Ok(())
}

/// Exact workflow witness for `IdentityDefinition::register` (`create_with_password`).
async fn witness_register_workflow<B: NativeBackend>(
    native: CombinedNativeManager<B>,
    input: RegistrationInput,
    _authority: IdentityAuthority<B>,
    _policies: Arc<BridgePolicies>,
) -> Result<AccountView, IdentityError>
where
    CombinedNativeManager<B>: SignInService,
    <CombinedNativeManager<B> as SignInService>::UserManager: UserPasswordManager,
{
    let user = native
        .user_manager()
        .create_with_password(input.user, &input.password)
        .await
        .map_err(IdentityError::Native)?;
    Ok(AccountView::from_user(&user))
}

/// Exact workflow witness for `IdentityDefinition::login` (`password_sign_in_session_by_name`).
async fn witness_login_workflow<B: NativeBackend>(
    native: CombinedNativeManager<B>,
    input: LoginInput,
    _authority: IdentityAuthority<B>,
    _policies: Arc<BridgePolicies>,
) -> Result<LoginOutcome, IdentityError>
where
    CombinedNativeManager<B>: PasswordSignInManager,
{
    let session = native
        .password_sign_in_session_by_name(
            &input.user_name,
            &input.password,
            input.persistent,
            input.lockout_on_failure,
        )
        .await
        .map_err(IdentityError::Native)?;
    Ok(LoginOutcome::Rejected(Arc::new(session)))
}

/// Exact workflow witness for `IdentityDefinition::change_password`.
async fn witness_change_password_workflow<B: NativeBackend>(
    native: CombinedNativeManager<B>,
    (input, target_user): (PasswordChange, UserId),
    _authority: IdentityAuthority<B>,
    _policies: Arc<BridgePolicies>,
) -> Result<AccountView, IdentityError>
where
    CombinedNativeManager<B>: SignInService,
    <CombinedNativeManager<B> as SignInService>::UserManager:
        UserLifecycleManager + UserPasswordManager,
{
    let current = native
        .user_manager()
        .find_by_id(&target_user)
        .await
        .map_err(IdentityError::Native)?
        .ok_or(IdentityError::Unauthorized)?;
    let updated = native
        .user_manager()
        .change_password(current, &input.current_password, &input.new_password)
        .await
        .map_err(IdentityError::Native)?;
    Ok(AccountView::from_user(&updated))
}

/// Exact workflow witness for `IdentityDefinition::add_account_to_role` (`add_to_role`).
async fn witness_assign_role_workflow<B: NativeBackend + UserRoleStore>(
    native: CombinedNativeManager<B>,
    (actor, target_user, role_name): (SelfGrant, UserId, String),
    authority: IdentityAuthority<B>,
    _policies: Arc<BridgePolicies>,
) -> Result<(), IdentityError>
where
    CombinedNativeManager<B>: SignInService,
    <CombinedNativeManager<B> as SignInService>::UserManager:
        UserLifecycleManager + UserRoleManager,
{
    let _ = authority.revalidate(&actor).await?;
    let user = native
        .user_manager()
        .find_by_id(&target_user)
        .await
        .map_err(IdentityError::Native)?
        .ok_or(IdentityError::Unauthorized)?;
    let _ = native.user_manager().add_to_role(&user, &role_name).await;
    Ok(())
}

/// Exact workflow witness for `IdentityDefinition::verify_authenticator_login`.
async fn witness_two_factor_login_workflow<B: NativeBackend + UserTwoFactorStore>(
    native: CombinedNativeManager<B>,
    (pending, code, remember_client): (PendingAuthentication, String, bool),
    _authority: IdentityAuthority<B>,
    _policies: Arc<BridgePolicies>,
) -> Result<LoginOutcome, IdentityError>
where
    CombinedNativeManager<B>: TwoFactorAuthenticatorSignInManager,
{
    let session = native
        .two_factor_authenticator_sign_in_session(&pending, &code, remember_client)
        .await
        .map_err(IdentityError::Native)?;
    Ok(LoginOutcome::Rejected(Arc::new(session)))
}

/// Tuple payload matching `IdentityDefinition::store_session` for compiler-derived frame sizing.
type StoreSessionWitnessInput<B, Ac, Se, Ke, Co, De, No, Jo> = (
    Arc<BridgeStores<B, Ac, Se, Ke, Co, De, No, Jo>>,
    LoginOutcome,
    Uuid,
);

/// Exact workflow witness for `IdentityDefinition::store_session` (`invoke_non_password_once`
/// over `(Arc<BridgeStores>, LoginOutcome, Uuid)` including `session_ticket` and `StoredSessions::store`).
async fn witness_store_session_workflow<B, Ac, Se, Ke, Co, De, No, Jo>(
    native: CombinedNativeManager<B>,
    (bundle, outcome, id): StoreSessionWitnessInput<B, Ac, Se, Ke, Co, De, No, Jo>,
    authority: IdentityAuthority<B>,
    policies: Arc<BridgePolicies>,
) -> Result<Uuid, IdentityError>
where
    B: NativeBackend
        + BrowserContextStore
        + UserClaimStore
        + UserRoleStore
        + UserTwoFactorStore
        + UserAuthenticatorKeyStore
        + UserLockoutStore
        + UserEmailStore
        + UserPhoneNumberStore
        + QueryableRoleStore,
    Ac: AccountSnapshots + 'static,
    Se: StoredSessions + 'static,
    Ke: Send + Sync + 'static,
    Co: ConsentStore<Document = Vec<u8>> + 'static,
    De: DurableRequests<Request = Vec<u8>> + 'static,
    No: DurableRequests<Request = Vec<u8>> + 'static,
    Jo: DurableRequests<Request = Vec<u8>> + 'static,
    CombinedNativeManager<B>: SignInService,
    <CombinedNativeManager<B> as SignInService>::UserManager: UserLifecycleManager,
    NativePrincipalPolicy:
        PrincipalComponents<<CombinedNativeManager<B> as SignInService>::UserManager>,
{
    let LoginOutcome::Completed { session, actor, .. } = outcome else {
        return Err(IdentityError::Unauthorized);
    };
    let user = native
        .user_manager()
        .find_by_id(&actor.user_id())
        .await
        .map_err(IdentityError::Native)?
        .ok_or(IdentityError::Unauthorized)?;
    let original = session.ticket().ok_or(IdentityError::Unauthorized)?;
    let principal = policies.principal_policy()?;
    let settings = policies.ticket_service()?;
    let claims = principal
        .create(native.user_manager(), &user)
        .await
        .map_err(IdentityError::Native)?;
    let issued = authority.clock().now();
    let expires = issued
        .checked_add(settings.lifetime())
        .ok_or(IdentityError::Configuration("session expiry overflow"))?;
    let ticket = AuthenticationTicket::with_scheme(claims, original.authentication_scheme())
        .with_properties(
            AuthenticationProperties::new()
                .with_issued_utc(issued)
                .with_expires_utc(expires)
                .with_is_persistent(original.properties().is_persistent())
                .with_allow_refresh(settings.allow_refresh()),
        );
    authority.revalidate(&actor).await?;
    bundle
        .sessions()?
        .store(
            user.id(),
            id,
            ticket
                .properties()
                .expires_utc()
                .ok_or(IdentityError::Configuration("stored session expiry"))?,
            &ticket,
        )
        .await
}

/// Decision closure payload matching real DB-backed `evaluate_bridge_admin_decision` closures.
type BridgeDecisionPayload<B> = (
    B,
    Arc<AdminPolicyMap>,
    Arc<str>,
    Arc<str>,
    PermissionOperation,
    OffsetDateTime,
    PermissionTarget,
);

/// Tuple payload matching `IdentityDefinition::administer_role` (`add_role_claim`).
type AdministerRoleClaimInput<B> = (
    RoleGrant,
    PermissionOperation,
    IdentityClaim,
    BridgeDecisionPayload<B>,
);

/// Tuple payload matching `IdentityDefinition::administer_account_non_password` (`add_account_to_role`).
type AdministerAccountRoleInput<B> = (
    PermissionGrant,
    PermissionOperation,
    Arc<str>,
    Arc<str>,
    UserId,
    String,
    BridgeDecisionPayload<B>,
);

/// Tuple payload matching `IdentityDefinition::administer_account` (`mutate_user_claim_effect`).
type AdministerAccountClaimInput<B> = (
    PermissionGrant,
    PermissionOperation,
    Arc<str>,
    Arc<str>,
    UserId,
    (IdentityClaim, bool),
    BridgeDecisionPayload<B>,
);

/// Tuple payload matching `IdentityDefinition::accounts_page` / `roles_page` with real `decide` + `allow`.
type AdministerPageInput<B> = (
    ScopeGrant,
    Option<UserId>,
    NonZeroU16,
    BridgeDecisionPayload<B>,
    (B, Arc<AdminPolicyMap>),
);

/// Tuple payload matching `IdentityDefinition::deliver` (`DurableRequests::accept`).
type DeliverWitnessInput<B, Ac, Se, Ke, Co, De, No, Jo> = (
    Arc<BridgeStores<B, Ac, Se, Ke, Co, De, No, Jo>>,
    SelfGrant,
    Uuid,
    Option<OffsetDateTime>,
    Vec<u8>,
);

/// Exact workflow witness for `IdentityDefinition::add_role_claim` (`administer_role`).
async fn witness_administer_role_claim_workflow<B>(
    native: CombinedNativeManager<B>,
    (grant, op_kind, claim, dec): AdministerRoleClaimInput<B>,
    authority: IdentityAuthority<B>,
    _policies: Arc<BridgePolicies>,
) -> Result<(), IdentityError>
where
    B: NativeBackend + UserClaimStore + UserRoleStore + RoleStore + RoleClaimStore,
    CombinedNativeManager<B>: RoleClaimManager,
{
    let (backend, admin_policies, action, resource, op, exp, target) = dec;
    let role = authority
        .revalidate_role(&grant, &op_kind, move |actor_id, a, r| {
            let backend = backend.clone();
            let admin_policies = Arc::clone(&admin_policies);
            let exp_act = Arc::clone(&action);
            let exp_res = Arc::clone(&resource);
            let op_c = op.clone();
            let target_c = target.clone();
            async move {
                evaluate_bridge_admin_decision(
                    &backend,
                    actor_id,
                    &admin_policies,
                    &exp_act,
                    &exp_res,
                    &a,
                    &r,
                    target_c,
                    op_c,
                    exp,
                )
                .await
            }
        })
        .await?;
    let _ = native.add_claim(&role, claim).await;
    Ok(())
}

/// Exact workflow witness for `IdentityDefinition::add_account_to_role` (`administer_account_non_password`).
async fn witness_administer_account_role_workflow<B>(
    native: CombinedNativeManager<B>,
    (grant, op_kind, req_action, req_resource, target_user, role_name, dec): AdministerAccountRoleInput<B>,
    authority: IdentityAuthority<B>,
    _policies: Arc<BridgePolicies>,
) -> Result<(), IdentityError>
where
    B: NativeBackend + UserClaimStore + UserRoleStore + RoleStore + RoleClaimStore,
    CombinedNativeManager<B>: SignInService,
    <CombinedNativeManager<B> as SignInService>::UserManager:
        UserLifecycleManager + UserRoleManager,
{
    let (backend, admin_policies, action, resource, op, exp, target) = dec;
    let _ = authority
        .revalidate_permission(&grant, &req_action, &req_resource, move |actor_id, a, r| {
            let backend = backend.clone();
            let admin_policies = Arc::clone(&admin_policies);
            let exp_act = Arc::clone(&action);
            let exp_res = Arc::clone(&resource);
            let op_c = op.clone();
            let target_c = target.clone();
            async move {
                evaluate_bridge_admin_decision(
                    &backend,
                    actor_id,
                    &admin_policies,
                    &exp_act,
                    &exp_res,
                    &a,
                    &r,
                    target_c,
                    op_c,
                    exp,
                )
                .await
            }
        })
        .await?;
    if grant.operation() != &op_kind {
        return Err(IdentityError::Unauthorized);
    }
    let user = native
        .user_manager()
        .find_by_id(&target_user)
        .await
        .map_err(IdentityError::Native)?
        .ok_or(IdentityError::Unauthorized)?;
    let _ = native.user_manager().add_to_role(&user, &role_name).await;
    Ok(())
}

/// Exact workflow witness for `IdentityDefinition::administer_account` (`mutate_user_claim_effect`).
async fn witness_administer_account_claim_workflow<B>(
    native: CombinedNativeManager<B>,
    (grant, op_kind, req_action, req_resource, target_user, (claim, add), dec): AdministerAccountClaimInput<B>,
    authority: IdentityAuthority<B>,
    _policies: Arc<BridgePolicies>,
) -> Result<(), IdentityError>
where
    B: NativeBackend + UserClaimStore + UserRoleStore + RoleStore + RoleClaimStore,
    CombinedNativeManager<B>: SignInService,
    <CombinedNativeManager<B> as SignInService>::UserManager: UserLifecycleManager,
{
    let (backend, admin_policies, action, resource, op, exp, target) = dec;
    let _ = authority
        .revalidate_permission(&grant, &req_action, &req_resource, move |actor_id, a, r| {
            let backend = backend.clone();
            let admin_policies = Arc::clone(&admin_policies);
            let exp_act = Arc::clone(&action);
            let exp_res = Arc::clone(&resource);
            let op_c = op.clone();
            let target_c = target.clone();
            async move {
                evaluate_bridge_admin_decision(
                    &backend,
                    actor_id,
                    &admin_policies,
                    &exp_act,
                    &exp_res,
                    &a,
                    &r,
                    target_c,
                    op_c,
                    exp,
                )
                .await
            }
        })
        .await?;
    if grant.operation() != &op_kind {
        return Err(IdentityError::Unauthorized);
    }
    let user = native
        .user_manager()
        .find_by_id(&target_user)
        .await
        .map_err(IdentityError::Native)?
        .ok_or(IdentityError::Unauthorized)?;
    run_mutate_user_claim_op(native, user, (claim, add)).await
}

/// Exact workflow witness for `IdentityDefinition::accounts_page` / `roles_page` with real `decide` + `allow`.
async fn witness_administer_page_workflow<B>(
    _native: CombinedNativeManager<B>,
    (scope, _after, _limit, dec, (allow_backend, allow_policies)): AdministerPageInput<B>,
    authority: IdentityAuthority<B>,
    _policies: Arc<BridgePolicies>,
) -> Result<AccountViewPage, IdentityError>
where
    B: NativeBackend + UserClaimStore + UserRoleStore + RoleStore + RoleClaimStore,
{
    let (backend, admin_policies, action, resource, op, exp, target) = dec;
    let actor = authority
        .revalidate_scope(&scope, move |actor_id, a, r| {
            let backend = backend.clone();
            let admin_policies = Arc::clone(&admin_policies);
            let exp_act = Arc::clone(&action);
            let exp_res = Arc::clone(&resource);
            let op_c = op.clone();
            let target_c = target.clone();
            async move {
                evaluate_bridge_admin_decision(
                    &backend,
                    actor_id,
                    &admin_policies,
                    &exp_act,
                    &exp_res,
                    &a,
                    &r,
                    target_c,
                    op_c,
                    exp,
                )
                .await
            }
        })
        .await?;
    let _ = evaluate_bridge_page_allow(
        &allow_backend,
        actor.id(),
        &allow_policies,
        PermissionOperation::AccountsRead,
    )
    .await?;
    Ok(AccountViewPage {
        accounts: Vec::new(),
        next: None,
    })
}

/// Exact workflow witness for `IdentityDefinition::deliver` (`DurableRequests::accept`).
async fn witness_deliver_workflow<B, Ac, Se, Ke, Co, De, No, Jo>(
    _native: CombinedNativeManager<B>,
    (bundle, grant, id, expires_at, payload): DeliverWitnessInput<B, Ac, Se, Ke, Co, De, No, Jo>,
    authority: IdentityAuthority<B>,
    _policies: Arc<BridgePolicies>,
) -> Result<Uuid, IdentityError>
where
    B: NativeBackend,
    Ac: AccountSnapshots + 'static,
    Se: StoredSessions + 'static,
    Ke: Send + Sync + 'static,
    Co: ConsentStore<Document = Vec<u8>> + 'static,
    De: DurableRequests<Request = Vec<u8>> + 'static,
    No: DurableRequests<Request = Vec<u8>> + 'static,
    Jo: DurableRequests<Request = Vec<u8>> + 'static,
{
    let user = authority.revalidate(&grant).await?;
    let accepted = bundle
        .delivery()?
        .accept(user.id(), id, expires_at, payload)
        .await?;
    Ok(accepted.revision)
}

#[allow(clippy::needless_pass_by_value)]
fn run_rotate_memory_keyring(
    (keys, xml, expected_revision): (MemoryKeyStore, String, Option<Uuid>),
    _authority: IdentityAuthority<MemoryNativeBackend>,
    _policies: Arc<BridgePolicies>,
) -> std::future::Ready<Result<Option<Uuid>, IdentityError>> {
    let result = (|| {
        let ring = DataProtectionKeyRing::parse_xml(&xml)
            .map_err(|_| IdentityError::Configuration("invalid data protection keyring xml"))?;
        if let Some(exp) = expected_revision
            && keys.slot().revision() != Some(exp)
        {
            return Ok(None);
        }
        let rev = Uuid::new_v4();
        keys.slot().publish(Arc::new(ring), rev);
        Ok(Some(rev))
    })();
    std::future::ready(result)
}

#[allow(clippy::needless_pass_by_value)]
fn run_reload_memory_keyring(
    keys: MemoryKeyStore,
    _authority: IdentityAuthority<MemoryNativeBackend>,
    _policies: Arc<BridgePolicies>,
) -> std::future::Ready<Result<Option<Uuid>, IdentityError>> {
    std::future::ready(Ok(keys.slot().revision()))
}

#[cfg(feature = "sqlx-turso")]
async fn run_rotate_sqlx_keyring(
    (keys, doc, expected_revision): (SharedSqlxKeyRepository, KeyDocument, Option<Uuid>),
    _authority: IdentityAuthority<SqlxIdentityStore>,
    _policies: Arc<BridgePolicies>,
) -> Result<Uuid, IdentityError> {
    let snap = keys
        .repository()
        .persist(expected_revision, doc)
        .await
        .map_err(|rec_err| IdentityError::Record(Box::new(rec_err)))?;
    Ok(snap.revision())
}

#[cfg(feature = "sqlx-turso")]
async fn run_reload_sqlx_keyring(
    keys: SharedSqlxKeyRepository,
    authority: IdentityAuthority<SqlxIdentityStore>,
    _policies: Arc<BridgePolicies>,
) -> Result<Uuid, IdentityError> {
    let snap = keys
        .repository()
        .reload(authority.clock().now())
        .await
        .map_err(|rec_err| IdentityError::Record(Box::new(rec_err)))?;
    Ok(snap.revision())
}

async fn collect_antiforgery_response(
    svc: EffectServices,
    resp: http::Response<Body>,
) -> Result<IdentityOpOutcome, IdentityStatusOrError> {
    let status_u16 = resp.status().as_u16();
    let set_cookie = resp
        .headers()
        .get(http::header::SET_COOKIE)
        .map_or_default(|v| v.as_bytes().to_vec());
    let body_bytes = resp
        .into_body()
        .collect()
        .await
        .map_err(|_| IdentityStatusOrError::Status(IdentityStatus::InputFailed, 500))?
        .to_bytes();
    let token = serde_json::from_slice::<AntiforgeryTokenDto<'_>>(&body_bytes)
        .map_or_default(|dto| dto.token.into_owned());
    let mut out = if status_u16 == 200 {
        IdentityOpOutcome::ok()
    } else {
        IdentityOpOutcome::err(IdentityStatus::PolicyRejected, status_u16)
    };
    out.http_status = status_u16;
    out.result_handle = svc.alloc_result(IdentityResultBuf::new(
        [
            token.into_bytes(),
            set_cookie,
            body_bytes.to_vec(),
            Vec::new(),
        ],
        true,
    ))?;
    Ok(out)
}

fn build_antiforgery_collect_factory(
    state: Option<(EffectServices, http::Response<Body>)>,
) -> impl BridgeContextFutureFactory<IdentityOpOutcome, IdentityStatusOrError, IdentityEffectEnv> {
    let slot = MetadataLock::new(state);
    move |_env: Arc<IdentityEffectEnv>, _ctx: NativeContext| {
        let taken = slot.with(Option::take);
        async move {
            let Some((svc, resp)) = taken else {
                return Exit::Fail(IdentityStatusOrError::Status(IdentityStatus::Defect, 500));
            };
            match collect_antiforgery_response(svc, resp).await {
                Ok(outcome) => Exit::Success(outcome),
                Err(err) => Exit::Fail(err),
            }
        }
    }
}

fn combine_layouts(layouts: &[Layout]) -> Result<Layout, MemoryError> {
    let mut size = 0usize;
    let mut align = 1usize;
    for layout in layouts {
        if layout.size() > size {
            size = layout.size();
        }
        if layout.align() > align {
            align = layout.align();
        }
    }
    Layout::from_size_align(size, align)
        .map(|l| l.pad_to_align())
        .map_err(|_| MemoryError::InvalidLayout)
}

const fn context_future_recipe_layout<F, E>(_: &F) -> Layout {
    Layout::new::<(F, fn(MemoryError) -> E)>()
}

const fn try_sync_once_recipe_layout<F, E>() -> Layout {
    Layout::new::<(
        effect::memory::MetadataLock<core::mem::MaybeUninit<(F, fn(E) -> E)>>,
        fn(MemoryError) -> E,
    )>()
}

const fn composition_recipe_layout<A, E, R, F>() -> Layout
where
    A: Send + 'static,
    E: Send + 'static,
    R: Send + Sync + 'static,
{
    #[repr(C)]
    struct ReprComposition<Out: Send + 'static, Err: Send + 'static, Env: Send + Sync + 'static, Cb> {
        source: Effect<Out, Err, Env>,
        callback: Cb,
        on_capacity: fn(MemoryError) -> Err,
    }
    Layout::new::<ReprComposition<A, E, R, F>>()
}

fn antiforgery_collect_demand() -> Result<IdentityOperationDemand, MemoryError> {
    let factory = build_antiforgery_collect_factory(None);
    let sync_layout =
        Effect::<IdentityOpOutcome, IdentityStatusOrError, IdentityEffectEnv>::sync_execution_layout()?;
    let (pending, completion) =
        Effect::<IdentityOpOutcome, IdentityStatusOrError, IdentityEffectEnv>::stored_exit_future_with_context_layouts(
            &factory,
        );
    let work_layout = combine_layouts(&[sync_layout, pending, completion])?;
    let recipe_layout = context_future_recipe_layout::<_, IdentityStatusOrError>(&factory);
    Ok(IdentityOperationDemand {
        recipe: IdentityRecipeDemand::new(1, recipe_layout),
        work_frames: IdentityOperationDemand::CONTEXT_FUTURE_WORK_FRAMES,
        work_layout,
        cleanup_frames: 0,
        cleanup_layout: Layout::new::<()>(),
        detached_cancellations: 0,
    })
}

fn invoke_scoped_demand_for<B, Ac, Se, Ke, Co, De, No, Jo, I, A, R, F, Fut>(
    _: &F,
) -> Result<IdentityOperationDemand, MemoryError>
where
    B: NativeBackend,
    Ac: Send + Sync + 'static,
    Se: Send + Sync + 'static,
    Ke: Send + Sync + 'static,
    Co: Send + Sync + 'static,
    De: Send + Sync + 'static,
    No: Send + Sync + 'static,
    Jo: Send + Sync + 'static,
    I: Send + 'static,
    A: Send + 'static,
    R: Send + Sync + 'static,
    F: Fn(I, IdentityAuthority<B>, Arc<BridgePolicies>) -> Fut + Send + Sync + 'static,
    Fut: Future<Output = Result<A, IdentityError>> + Send + 'static,
{
    BridgeDefinition::<B, Ac, Se, Ke, Co, De, No, Jo>::invoke_scoped_once_frame_demand::<
        I,
        A,
        IdentityStatusOrError,
        R,
        F,
        Fut,
    >()
}

fn invoke_non_password_once_demand_for<B, Ac, Se, Ke, Co, De, No, Jo, I, A, R, F, Fut>(
    _: &F,
) -> Result<IdentityOperationDemand, MemoryError>
where
    B: NativeBackend,
    Ac: Send + Sync + 'static,
    Se: Send + Sync + 'static,
    Ke: Send + Sync + 'static,
    Co: Send + Sync + 'static,
    De: Send + Sync + 'static,
    No: Send + Sync + 'static,
    Jo: Send + Sync + 'static,
    I: Send + 'static,
    A: Send + 'static,
    R: Send + Sync + 'static,
    F: Fn(CombinedNativeManager<B>, I, IdentityAuthority<B>, Arc<BridgePolicies>) -> Fut
        + Send
        + Sync
        + 'static,
    Fut: Future<Output = Result<A, IdentityError>> + Send + 'static,
{
    BridgeDefinition::<B, Ac, Se, Ke, Co, De, No, Jo>::invoke_non_password_once_frame_demand::<
        I,
        A,
        IdentityStatusOrError,
        R,
        F,
        Fut,
    >()
}

fn invoke_once_demand_for<B, Ac, Se, Ke, Co, De, No, Jo, I, A, R, F, Fut>(
    _: &F,
) -> Result<IdentityOperationDemand, MemoryError>
where
    B: NativeBackend,
    Ac: Send + Sync + 'static,
    Se: Send + Sync + 'static,
    Ke: Send + Sync + 'static,
    Co: Send + Sync + 'static,
    De: Send + Sync + 'static,
    No: Send + Sync + 'static,
    Jo: Send + Sync + 'static,
    I: Send + 'static,
    A: Send + 'static,
    R: Send + Sync + 'static,
    F: Fn(CombinedNativeManager<B>, I, IdentityAuthority<B>, Arc<BridgePolicies>) -> Fut
        + Send
        + Sync
        + 'static,
    Fut: Future<Output = Result<A, IdentityError>> + Send + 'static,
{
    BridgeDefinition::<B, Ac, Se, Ke, Co, De, No, Jo>::invoke_once_frame_demand::<
        I,
        A,
        IdentityStatusOrError,
        R,
        F,
        Fut,
    >()
}

fn stack_asgi_stage_demand<B, Ac, Se, Ke, Co, De, No, Jo>()
-> Result<IdentityOperationDemand, MemoryError>
where
    B: NativeBackend
        + BrowserContextStore
        + UserEmailStore
        + UserLockoutStore
        + UserClaimStore
        + UserRoleStore
        + RoleStore
        + RoleClaimStore
        + UserTwoFactorStore
        + UserAuthenticatorKeyStore
        + QueryableRoleStore,
    Ac: AccountSnapshots + 'static,
    Se: StoredSessions + 'static,
    Ke: Send + Sync + 'static,
    Co: ConsentStore<Document = Vec<u8>> + 'static,
    De: DurableRequests<Request = Vec<u8>> + 'static,
    No: DurableRequests<Request = Vec<u8>> + 'static,
    Jo: DurableRequests<Request = Vec<u8>> + 'static,
{
    type Def<B, Ac, Se, Ke, Co, De, No, Jo> = BridgeDefinition<B, Ac, Se, Ke, Co, De, No, Jo>;

    Def::<B, Ac, Se, Ke, Co, De, No, Jo>::cookie_stage_demand::<
        IdentityStatusOrError,
        AsgiBridgeEnv,
    >()?
    .union(Def::<B, Ac, Se, Ke, Co, De, No, Jo>::prepared_bearer_stage_demand::<
        IdentityStatusOrError,
        AsgiBridgeEnv,
    >()?)?
    .union(Def::<B, Ac, Se, Ke, Co, De, No, Jo>::selected_antiforgery_stage_demand::<
        IdentityStatusOrError,
        AsgiBridgeEnv,
    >()?)?
    .union(Def::<B, Ac, Se, Ke, Co, De, No, Jo>::authorization_stage_demand::<
        IdentityStatusOrError,
        AsgiBridgeEnv,
        RoleClaimAuthorizationPolicy,
    >()?)?
    .union(
        invoke_scoped_demand_for::<B, Ac, Se, Ke, Co, De, No, Jo, _, _, AsgiBridgeEnv, _, _>(
            &crate::asgi_hook::run_principal_projection::<B>,
        )?,
    )
}

fn stack_custom_workflow_witness_demand<B, Ac, Se, Ke, Co, De, No, Jo>()
-> Result<IdentityOperationDemand, MemoryError>
where
    B: NativeBackend
        + BrowserContextStore
        + UserClaimStore
        + UserRoleStore
        + RoleStore
        + RoleClaimStore
        + UserTwoFactorStore
        + UserAuthenticatorKeyStore
        + UserLockoutStore
        + UserEmailStore
        + UserPhoneNumberStore
        + QueryableRoleStore,
    Ac: AccountSnapshots + 'static,
    Se: StoredSessions + 'static,
    Ke: Send + Sync + 'static,
    Co: ConsentStore<Document = Vec<u8>> + 'static,
    De: DurableRequests<Request = Vec<u8>> + 'static,
    No: DurableRequests<Request = Vec<u8>> + 'static,
    Jo: DurableRequests<Request = Vec<u8>> + 'static,
{
    let d1 = invoke_once_demand_for::<B, Ac, Se, Ke, Co, De, No, Jo, _, _, IdentityEffectEnv, _, _>(
        &witness_register_workflow::<B>,
    )?;
    let d2 = invoke_once_demand_for::<B, Ac, Se, Ke, Co, De, No, Jo, _, _, IdentityEffectEnv, _, _>(
        &witness_login_workflow::<B>,
    )?;
    let d3 = invoke_once_demand_for::<B, Ac, Se, Ke, Co, De, No, Jo, _, _, IdentityEffectEnv, _, _>(
        &witness_change_password_workflow::<B>,
    )?;
    let d4 = invoke_once_demand_for::<B, Ac, Se, Ke, Co, De, No, Jo, _, _, IdentityEffectEnv, _, _>(
        &witness_assign_role_workflow::<B>,
    )?;
    let d5 = invoke_once_demand_for::<B, Ac, Se, Ke, Co, De, No, Jo, _, _, IdentityEffectEnv, _, _>(
        &witness_two_factor_login_workflow::<B>,
    )?;
    let d6 = invoke_non_password_once_demand_for::<B, Ac, Se, Ke, Co, De, No, Jo, _, _, IdentityEffectEnv, _, _>(
        &witness_store_session_workflow::<B, Ac, Se, Ke, Co, De, No, Jo>,
    )?;
    let d7 = invoke_non_password_once_demand_for::<B, Ac, Se, Ke, Co, De, No, Jo, _, _, IdentityEffectEnv, _, _>(
        &witness_administer_role_claim_workflow::<B>,
    )?;
    let d8 = invoke_non_password_once_demand_for::<B, Ac, Se, Ke, Co, De, No, Jo, _, _, IdentityEffectEnv, _, _>(
        &witness_administer_account_role_workflow::<B>,
    )?;
    let d9 = invoke_non_password_once_demand_for::<B, Ac, Se, Ke, Co, De, No, Jo, _, _, IdentityEffectEnv, _, _>(
        &witness_deliver_workflow::<B, Ac, Se, Ke, Co, De, No, Jo>,
    )?;
    let d10 = invoke_once_demand_for::<B, Ac, Se, Ke, Co, De, No, Jo, _, _, IdentityEffectEnv, _, _>(
        &witness_administer_account_claim_workflow::<B>,
    )?;
    let d11 = invoke_non_password_once_demand_for::<B, Ac, Se, Ke, Co, De, No, Jo, _, _, IdentityEffectEnv, _, _>(
        &witness_administer_page_workflow::<B>,
    )?;
    d1.union(d2)?
        .union(d3)?
        .union(d4)?
        .union(d5)?
        .union(d6)?
        .union(d7)?
        .union(d8)?
        .union(d9)?
        .union(d10)?
        .union(d11)
}

fn stack_custom_operation_demand<B, Ac, Se, Ke, Co, De, No, Jo>()
-> Result<IdentityOperationDemand, MemoryError>
where
    B: NativeBackend
        + BrowserContextStore
        + UserClaimStore
        + UserRoleStore
        + RoleStore
        + RoleClaimStore
        + UserTwoFactorStore
        + UserAuthenticatorKeyStore
        + UserLockoutStore
        + UserEmailStore
        + UserPhoneNumberStore
        + QueryableRoleStore,
    Ac: AccountSnapshots + 'static,
    Se: StoredSessions + 'static,
    Ke: Send + Sync + 'static,
    Co: ConsentStore<Document = Vec<u8>> + 'static,
    De: DurableRequests<Request = Vec<u8>> + 'static,
    No: DurableRequests<Request = Vec<u8>> + 'static,
    Jo: DurableRequests<Request = Vec<u8>> + 'static,
{
    let d1 =
        invoke_scoped_demand_for::<B, Ac, Se, Ke, Co, De, No, Jo, _, _, IdentityEffectEnv, _, _>(
            &run_authenticate_bearer::<B>,
        )?;
    let d2 =
        invoke_scoped_demand_for::<B, Ac, Se, Ke, Co, De, No, Jo, _, _, IdentityEffectEnv, _, _>(
            &run_validate_antiforgery::<B>,
        )?;
    let d3 =
        invoke_scoped_demand_for::<B, Ac, Se, Ke, Co, De, No, Jo, _, _, IdentityEffectEnv, _, _>(
            &run_authorize_permission::<B>,
        )?;
    let d4 =
        invoke_scoped_demand_for::<B, Ac, Se, Ke, Co, De, No, Jo, _, _, IdentityEffectEnv, _, _>(
            &run_authorize_policy::<B>,
        )?;
    let d5 = invoke_once_demand_for::<B, Ac, Se, Ke, Co, De, No, Jo, _, _, IdentityEffectEnv, _, _>(
        &run_update_security_stamp::<B>,
    )?;
    let d6 = invoke_once_demand_for::<B, Ac, Se, Ke, Co, De, No, Jo, _, _, IdentityEffectEnv, _, _>(
        &run_register_with_default_roles::<B>,
    )?;
    let d7 = invoke_once_demand_for::<B, Ac, Se, Ke, Co, De, No, Jo, _, _, IdentityEffectEnv, _, _>(
        &run_bootstrap_plan::<B>,
    )?;
    let d8 = stack_custom_workflow_witness_demand::<B, Ac, Se, Ke, Co, De, No, Jo>()?;
    d1.union(d2)?
        .union(d3)?
        .union(d4)?
        .union(d5)?
        .union(d6)?
        .union(d7)?
        .union(d8)
}

fn memory_keyring_operation_demand() -> Result<IdentityOperationDemand, MemoryError> {
    invoke_scoped_demand_for::<
        MemoryNativeBackend,
        MemoryAccountSnapshots,
        MemorySessionStore,
        MemoryKeyStore,
        MemoryConsentStore,
        MemoryRequestStore,
        MemoryRequestStore,
        MemoryRequestStore,
        _,
        _,
        IdentityEffectEnv,
        _,
        _,
    >(&run_rotate_memory_keyring)?
    .union(invoke_scoped_demand_for::<
        MemoryNativeBackend,
        MemoryAccountSnapshots,
        MemorySessionStore,
        MemoryKeyStore,
        MemoryConsentStore,
        MemoryRequestStore,
        MemoryRequestStore,
        MemoryRequestStore,
        _,
        _,
        IdentityEffectEnv,
        _,
        _,
    >(&run_reload_memory_keyring)?)
}

#[cfg(feature = "sqlx-turso")]
fn sqlx_backend_operation_demand()
-> Result<(IdentityOperationDemand, IdentityOperationDemand), MemoryError> {
    let asgi = stack_asgi_stage_demand::<
        SqlxIdentityStore,
        AtomicAccounts,
        SessionRepository<RotatingTicketFormat>,
        SharedSqlxKeyRepository,
        SqlRecordAdapter<Vec<u8>, RawBytesCodec>,
        RequestRepository<Vec<u8>, RawBytesCodec>,
        RequestRepository<Vec<u8>, RawBytesCodec>,
        RequestRepository<Vec<u8>, RawBytesCodec>,
    >()?;
    let custom = stack_custom_operation_demand::<
        SqlxIdentityStore,
        AtomicAccounts,
        SessionRepository<RotatingTicketFormat>,
        SharedSqlxKeyRepository,
        SqlRecordAdapter<Vec<u8>, RawBytesCodec>,
        RequestRepository<Vec<u8>, RawBytesCodec>,
        RequestRepository<Vec<u8>, RawBytesCodec>,
        RequestRepository<Vec<u8>, RawBytesCodec>,
    >()?;
    let keyring = invoke_scoped_demand_for::<
        SqlxIdentityStore,
        AtomicAccounts,
        SessionRepository<RotatingTicketFormat>,
        SharedSqlxKeyRepository,
        SqlRecordAdapter<Vec<u8>, RawBytesCodec>,
        RequestRepository<Vec<u8>, RawBytesCodec>,
        RequestRepository<Vec<u8>, RawBytesCodec>,
        RequestRepository<Vec<u8>, RawBytesCodec>,
        _,
        _,
        IdentityEffectEnv,
        _,
        _,
    >(&run_rotate_sqlx_keyring)?
    .union(invoke_scoped_demand_for::<
        SqlxIdentityStore,
        AtomicAccounts,
        SessionRepository<RotatingTicketFormat>,
        SharedSqlxKeyRepository,
        SqlRecordAdapter<Vec<u8>, RawBytesCodec>,
        RequestRepository<Vec<u8>, RawBytesCodec>,
        RequestRepository<Vec<u8>, RawBytesCodec>,
        RequestRepository<Vec<u8>, RawBytesCodec>,
        _,
        _,
        IdentityEffectEnv,
        _,
        _,
    >(&run_reload_sqlx_keyring)?)?;
    Ok((asgi, custom.union(keyring)?))
}

/// Exact compiler-derived maximum `Effect::sync_execution_layout()` across every concrete
/// payload type crossing protected `Effect<A, IdentityStatusOrError, IdentityEffectEnv>` runs.
fn identity_cleanup_payload_layout() -> Result<Layout, MemoryError> {
    let base = [
        Effect::<(), IdentityStatusOrError, IdentityEffectEnv>::sync_execution_layout()?,
        Effect::<bool, IdentityStatusOrError, IdentityEffectEnv>::sync_execution_layout()?,
        Effect::<Option<Uuid>, IdentityStatusOrError, IdentityEffectEnv>::sync_execution_layout()?,
        Effect::<Option<String>, IdentityStatusOrError, IdentityEffectEnv>::sync_execution_layout()?,
        Effect::<AccountView, IdentityStatusOrError, IdentityEffectEnv>::sync_execution_layout()?,
        Effect::<AccountViewPage, IdentityStatusOrError, IdentityEffectEnv>::sync_execution_layout()?,
        Effect::<LoginOutcome, IdentityStatusOrError, IdentityEffectEnv>::sync_execution_layout()?,
        Effect::<RoleView, IdentityStatusOrError, IdentityEffectEnv>::sync_execution_layout()?,
        Effect::<RoleViewPage, IdentityStatusOrError, IdentityEffectEnv>::sync_execution_layout()?,
        Effect::<AuthenticatorKey, IdentityStatusOrError, IdentityEffectEnv>::sync_execution_layout()?,
        Effect::<Vec<RecoveryCode>, IdentityStatusOrError, IdentityEffectEnv>::sync_execution_layout()?,
        Effect::<(EnrollmentGrant, Arc<PublicKeyCredentialCreationOptions>), IdentityStatusOrError, IdentityEffectEnv>::sync_execution_layout()?,
        Effect::<PublicKeyCredentialRequestOptions, IdentityStatusOrError, IdentityEffectEnv>::sync_execution_layout()?,
        Effect::<Option<VerifiedExternalGrant>, IdentityStatusOrError, IdentityEffectEnv>::sync_execution_layout()?,
        Effect::<http::HeaderValue, IdentityStatusOrError, IdentityEffectEnv>::sync_execution_layout()?,
        Effect::<http::Response<Body>, IdentityStatusOrError, IdentityEffectEnv>::sync_execution_layout()?,
        Effect::<CookieAuthentication, IdentityStatusOrError, IdentityEffectEnv>::sync_execution_layout()?,
        Effect::<IssuedBearer, IdentityStatusOrError, IdentityEffectEnv>::sync_execution_layout()?,
        Effect::<(IssuedBearer, SelfGrant), IdentityStatusOrError, IdentityEffectEnv>::sync_execution_layout()?,
        Effect::<Option<SelfGrant>, IdentityStatusOrError, IdentityEffectEnv>::sync_execution_layout()?,
        Effect::<Option<PendingLoginGrant>, IdentityStatusOrError, IdentityEffectEnv>::sync_execution_layout()?,
        Effect::<Option<VersionedDocument<Vec<u8>>>, IdentityStatusOrError, IdentityEffectEnv>::sync_execution_layout()?,
        Effect::<AccountSnapshot<MemoryAccountSnapshots>, IdentityStatusOrError, IdentityEffectEnv>::sync_execution_layout()?,
        Effect::<(AuthorizedGrant, Uuid, OffsetDateTime), IdentityStatusOrError, IdentityEffectEnv>::sync_execution_layout()?,
    ];
    let combined = combine_layouts(&base)?;
    #[cfg(feature = "sqlx-turso")]
    {
        let sqlx_snap = Effect::<
            AccountSnapshot<AtomicAccounts>,
            IdentityStatusOrError,
            IdentityEffectEnv,
        >::sync_execution_layout()?;
        combine_layouts(&[combined, sqlx_snap])
    }
    #[cfg(not(feature = "sqlx-turso"))]
    {
        Ok(combined)
    }
}

/// Exact compiler-derived maximum `Effect::sync_execution_layout()` across every concrete
/// payload type crossing `Effect<A, IdentityStatusOrError, IdentityEffectEnv>` work frames.
fn identity_work_payload_layout() -> Result<Layout, MemoryError> {
    let base = [
        identity_cleanup_payload_layout()?,
        Effect::<IdentityOpOutcome, IdentityStatusOrError, IdentityEffectEnv>::sync_execution_layout()?,
        Effect::<(LoginOutcome, Option<SelfGrant>), IdentityStatusOrError, IdentityEffectEnv>::sync_execution_layout()?,
        Effect::<DurablePrepared, IdentityStatusOrError, IdentityEffectEnv>::sync_execution_layout()?,
        Effect::<(UserName, String, String), IdentityStatusOrError, IdentityEffectEnv>::sync_execution_layout()?,
        Effect::<(RecentSelfGrant, String, String), IdentityStatusOrError, IdentityEffectEnv>::sync_execution_layout()?,
        Effect::<(SelfGrant, http::HeaderMap), IdentityStatusOrError, IdentityEffectEnv>::sync_execution_layout()?,
        Effect::<(PendingLoginGrant, http::HeaderMap), IdentityStatusOrError, IdentityEffectEnv>::sync_execution_layout()?,
        Effect::<(AuthorizeActor, Arc<str>, Arc<str>, PermissionTarget, PermissionOperation), IdentityStatusOrError, IdentityEffectEnv>::sync_execution_layout()?,
        Effect::<(SelfGrant, RoleClaimAuthorizationPolicy), IdentityStatusOrError, IdentityEffectEnv>::sync_execution_layout()?,
        Effect::<ParsedBootstrapPlan, IdentityStatusOrError, IdentityEffectEnv>::sync_execution_layout()?,
        Effect::<(PermissionGrant, Arc<str>, Arc<str>, Uuid, OffsetDateTime, IdentityClaim), IdentityStatusOrError, IdentityEffectEnv>::sync_execution_layout()?,
        Effect::<(PermissionGrant, Arc<str>, Arc<str>, Uuid, OffsetDateTime, UserName, String), IdentityStatusOrError, IdentityEffectEnv>::sync_execution_layout()?,
        Effect::<(RoleGrant, RoleId, Arc<str>, Arc<str>, Uuid, OffsetDateTime, UserName, String), IdentityStatusOrError, IdentityEffectEnv>::sync_execution_layout()?,
        Effect::<(RoleGrant, RoleId, Arc<str>, Arc<str>, Uuid, OffsetDateTime, IdentityClaim), IdentityStatusOrError, IdentityEffectEnv>::sync_execution_layout()?,
        Effect::<(ScopeGrant, Arc<str>, Arc<str>, Uuid, OffsetDateTime, NonZeroU16), IdentityStatusOrError, IdentityEffectEnv>::sync_execution_layout()?,
        Effect::<(RecentSelfGrant, PasskeyRegistrationResponse, Option<PasskeyName>), IdentityStatusOrError, IdentityEffectEnv>::sync_execution_layout()?,
        Effect::<PasskeyAssertionResponse, IdentityStatusOrError, IdentityEffectEnv>::sync_execution_layout()?,
        Effect::<BridgeExternalEvidence, IdentityStatusOrError, IdentityEffectEnv>::sync_execution_layout()?,
        Effect::<(RecentSelfGrant, LoginProvider, ProviderKey), IdentityStatusOrError, IdentityEffectEnv>::sync_execution_layout()?,
        Effect::<(MemoryKeyStore, String), IdentityStatusOrError, IdentityEffectEnv>::sync_execution_layout()?,
    ];
    let combined = combine_layouts(&base)?;
    #[cfg(feature = "sqlx-turso")]
    {
        let sqlx_extra = [
            combined,
            Effect::<
                (SharedSqlxKeyRepository, KeyDocument),
                IdentityStatusOrError,
                IdentityEffectEnv,
            >::sync_execution_layout()?,
        ];
        combine_layouts(&sqlx_extra)
    }
    #[cfg(not(feature = "sqlx-turso"))]
    {
        Ok(combined)
    }
}

/// Exact compiler-derived recipe-frame layout covering every `try_sync_once`, `from_result_once`,
/// `map`, and `bind` wrapper constructed by `service.rs` and `asgi_hook.rs`.
#[allow(clippy::too_many_lines)]
fn bridge_wrapper_recipe_layout() -> Result<Layout, MemoryError> {
    type AsgiStageArc =
        Arc<dyn Fn(Request) -> Effect<bool, IdentityStatusOrError, AsgiBridgeEnv> + Send + Sync>;
    type AsgiAuthzStageArc = Arc<
        dyn Fn(
                Request,
                RoleClaimAuthorizationPolicy,
            ) -> Effect<(), IdentityStatusOrError, AsgiBridgeEnv>
            + Send
            + Sync,
    >;
    let base = [
        try_sync_once_recipe_layout::<
            (EffectServices, u64, String, String, u8, [u8; 16], u8),
            IdentityStatusOrError,
        >(),
        try_sync_once_recipe_layout::<
            (u32, EffectServices, u64, String, Option<String>),
            IdentityStatusOrError,
        >(),
        try_sync_once_recipe_layout::<
            (
                EffectServices,
                (AuthorizedGrant, Uuid, OffsetDateTime),
                Arc<str>,
                Arc<str>,
            ),
            IdentityStatusOrError,
        >(),
        try_sync_once_recipe_layout::<
            (EffectServices, u64, ParsedBootstrapPlan),
            IdentityStatusOrError,
        >(),
        try_sync_once_recipe_layout::<
            (EffectServices, u64, RoleClaimAuthorizationPolicy),
            IdentityStatusOrError,
        >(),
        try_sync_once_recipe_layout::<
            (EffectServices, SelfGrant, IssuedBearer),
            IdentityStatusOrError,
        >(),
        try_sync_once_recipe_layout::<(EffectServices, AccountView, String), IdentityStatusOrError>(
        ),
        try_sync_once_recipe_layout::<Result<(), AsgiBridgeError>, AsgiBridgeError>(),
        composition_recipe_layout::<
            (LoginOutcome, SelfGrant),
            IdentityStatusOrError,
            IdentityEffectEnv,
            (MemoryBridgeDefinition, EffectServices, Uuid),
        >(),
        composition_recipe_layout::<
            (
                RoleGrant,
                RoleId,
                Arc<str>,
                Arc<str>,
                Uuid,
                OffsetDateTime,
                IdentityClaim,
            ),
            IdentityStatusOrError,
            IdentityEffectEnv,
            (
                MemoryBridgeDefinition,
                MemoryNativeBackend,
                Arc<AdminPolicyMap>,
                EffectServices,
                bool,
            ),
        >(),
        composition_recipe_layout::<
            (
                AuthorizeActor,
                Arc<str>,
                Arc<str>,
                PermissionTarget,
                PermissionOperation,
            ),
            IdentityStatusOrError,
            IdentityEffectEnv,
            (
                MemoryBridgeDefinition,
                Arc<AdminPolicyMap>,
                EffectServices,
                i64,
                bool,
            ),
        >(),
        composition_recipe_layout::<
            (
                PermissionGrant,
                Arc<str>,
                Arc<str>,
                Uuid,
                OffsetDateTime,
                IdentityClaim,
            ),
            IdentityStatusOrError,
            IdentityEffectEnv,
            (
                MemoryBridgeDefinition,
                MemoryNativeBackend,
                Arc<AdminPolicyMap>,
                IdentityConstruction,
                UserId,
                bool,
            ),
        >(),
        composition_recipe_layout::<
            (
                RecentSelfGrant,
                PasskeyRegistrationResponse,
                Option<PasskeyName>,
            ),
            IdentityStatusOrError,
            IdentityEffectEnv,
            (
                MemoryBridgeDefinition,
                IdentityConstruction,
                Uuid,
                Option<Uuid>,
            ),
        >(),
        composition_recipe_layout::<
            (AuthorizedGrant, Uuid, OffsetDateTime),
            IdentityStatusOrError,
            IdentityEffectEnv,
            (EffectServices, Arc<str>, Arc<str>),
        >(),
        composition_recipe_layout::<
            IssuedBearer,
            IdentityStatusOrError,
            IdentityEffectEnv,
            (EffectServices, SelfGrant),
        >(),
        composition_recipe_layout::<
            bool,
            AsgiBridgeError,
            AsgiBridgeEnv,
            (
                EffectConstruction<AsgiBridgeEnv, AsgiBridgeError>,
                Request,
                AsgiStageArc,
                Arc<()>,
                bool,
            ),
        >(),
        composition_recipe_layout::<
            (),
            AsgiBridgeError,
            AsgiBridgeEnv,
            (
                EffectConstruction<AsgiBridgeEnv, AsgiBridgeError>,
                Request,
                AsgiAuthzStageArc,
                Arc<()>,
                RoleClaimAuthorizationPolicy,
                bool,
            ),
        >(),
    ];
    let combined = combine_layouts(&base)?;
    #[cfg(feature = "sqlx-turso")]
    {
        let sqlx_extra = [
            combined,
            composition_recipe_layout::<
                (LoginOutcome, SelfGrant),
                IdentityStatusOrError,
                IdentityEffectEnv,
                (SqlxBridgeDefinition, EffectServices, Uuid),
            >(),
            composition_recipe_layout::<
                (
                    RoleGrant,
                    RoleId,
                    Arc<str>,
                    Arc<str>,
                    Uuid,
                    OffsetDateTime,
                    IdentityClaim,
                ),
                IdentityStatusOrError,
                IdentityEffectEnv,
                (
                    SqlxBridgeDefinition,
                    SqlxIdentityStore,
                    Arc<AdminPolicyMap>,
                    EffectServices,
                    bool,
                ),
            >(),
            composition_recipe_layout::<
                (
                    AuthorizeActor,
                    Arc<str>,
                    Arc<str>,
                    PermissionTarget,
                    PermissionOperation,
                ),
                IdentityStatusOrError,
                IdentityEffectEnv,
                (
                    SqlxBridgeDefinition,
                    Arc<AdminPolicyMap>,
                    EffectServices,
                    i64,
                    bool,
                ),
            >(),
            composition_recipe_layout::<
                (
                    PermissionGrant,
                    Arc<str>,
                    Arc<str>,
                    Uuid,
                    OffsetDateTime,
                    IdentityClaim,
                ),
                IdentityStatusOrError,
                IdentityEffectEnv,
                (
                    SqlxBridgeDefinition,
                    SqlxIdentityStore,
                    Arc<AdminPolicyMap>,
                    IdentityConstruction,
                    UserId,
                    bool,
                ),
            >(),
            composition_recipe_layout::<
                (
                    RecentSelfGrant,
                    PasskeyRegistrationResponse,
                    Option<PasskeyName>,
                ),
                IdentityStatusOrError,
                IdentityEffectEnv,
                (
                    SqlxBridgeDefinition,
                    IdentityConstruction,
                    Uuid,
                    Option<Uuid>,
                ),
            >(),
        ];
        combine_layouts(&sqlx_extra)
    }
    #[cfg(not(feature = "sqlx-turso"))]
    {
        Ok(combined)
    }
}

/// Exact combined `IdentityDefinition::authorization_stage_demand` and `cookie_stage_demand`
/// across all enabled bridge backends (used by D19 `endpoints_bridge` demand calculation).
///
/// # Errors
/// Propagates `MemoryError` if any stage layout cannot be represented.
pub(crate) fn authorization_and_cookie_stage_demand() -> Result<IdentityOperationDemand, MemoryError>
{
    let demand =
        MemoryBridgeDefinition::cookie_stage_demand::<IdentityStatusOrError, AsgiBridgeEnv>()?
            .union(MemoryBridgeDefinition::authorization_stage_demand::<
                IdentityStatusOrError,
                AsgiBridgeEnv,
                RoleClaimAuthorizationPolicy,
            >()?)?;
    #[cfg(feature = "sqlx-turso")]
    let demand = demand
        .union(SqlxBridgeDefinition::cookie_stage_demand::<
            IdentityStatusOrError,
            AsgiBridgeEnv,
        >()?)?
        .union(SqlxBridgeDefinition::authorization_stage_demand::<
            IdentityStatusOrError,
            AsgiBridgeEnv,
            RoleClaimAuthorizationPolicy,
        >()?)?;
    Ok(demand)
}

/// Exact fresh-partition demand for `IdentityDefinition::new_prepared` across enabled backends.
///
/// # Errors
/// Propagates `MemoryError` if any layout cannot be represented.
pub(crate) fn definition_prepared_demand() -> Result<PartitionDemand, MemoryError> {
    let mem = MemoryBridgeDefinition::prepared_partition_demand()?;
    #[cfg(feature = "sqlx-turso")]
    {
        let sqlx = SqlxBridgeDefinition::prepared_partition_demand()?;
        Ok(PartitionDemand {
            bytes: Bytes::new(if sqlx.bytes.get() > mem.bytes.get() {
                sqlx.bytes.get()
            } else {
                mem.bytes.get()
            }),
            alignment: if sqlx.alignment > mem.alignment {
                sqlx.alignment
            } else {
                mem.alignment
            },
            allocations: if sqlx.allocations > mem.allocations {
                sqlx.allocations
            } else {
                mem.allocations
            },
        })
    }
    #[cfg(not(feature = "sqlx-turso"))]
    {
        Ok(mem)
    }
}

/// Pure upfront `IdentityOperationDemand` for one admitted bridge workflow or ASGI stage
/// (excluding root runner overhead, which `demand.rs` adds via `with_root_run(true)`).
///
/// # Errors
/// Propagates `MemoryError` if any layout or frame count overflows.
pub(crate) fn bridge_operation_demand() -> Result<IdentityOperationDemand, MemoryError> {
    let asgi_demand = stack_asgi_stage_demand::<
        MemoryNativeBackend,
        MemoryAccountSnapshots,
        MemorySessionStore,
        MemoryKeyStore,
        MemoryConsentStore,
        MemoryRequestStore,
        MemoryRequestStore,
        MemoryRequestStore,
    >()?;
    let custom_demand = stack_custom_operation_demand::<
        MemoryNativeBackend,
        MemoryAccountSnapshots,
        MemorySessionStore,
        MemoryKeyStore,
        MemoryConsentStore,
        MemoryRequestStore,
        MemoryRequestStore,
        MemoryRequestStore,
    >()?
    .union(memory_keyring_operation_demand()?)?;

    #[cfg(feature = "sqlx-turso")]
    let (asgi_demand, custom_demand) = {
        let (sqlx_asgi, sqlx_custom) = sqlx_backend_operation_demand()?;
        (
            asgi_demand.union(sqlx_asgi)?,
            custom_demand.union(sqlx_custom)?,
        )
    };

    let collect_demand = antiforgery_collect_demand()?;
    let wrapper_recipe = bridge_wrapper_recipe_layout()?;
    let asgi_recipe = asgi_demand.recipe.add_frames(2, wrapper_recipe)?;
    let workflow_recipe = custom_demand.recipe.add_frames(3, wrapper_recipe)?;
    let recipe = asgi_recipe
        .union(workflow_recipe)?
        .union(collect_demand.recipe)?;

    // Two-level `bind` (`outer` retained + `inner` active) around an uninterruptible core.
    let two_bind_work = IdentityOperationDemand::COMPOSE_RETAINED_WORK_FRAMES
        .checked_add(IdentityOperationDemand::COMPOSE_ACTIVE_WORK_FRAMES)
        .and_then(|n| n.checked_add(IdentityOperationDemand::UNINTERRUPTIBLE_WORK_FRAMES))
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let base = asgi_demand.union(custom_demand)?.union(collect_demand)?;
    let work_frames = if two_bind_work > base.work_frames {
        two_bind_work
    } else {
        base.work_frames
    };
    let work_layout = combine_layouts(&[base.work_layout, identity_work_payload_layout()?])?;
    let cleanup_layout =
        combine_layouts(&[base.cleanup_layout, identity_cleanup_payload_layout()?])?;

    Ok(IdentityOperationDemand {
        recipe,
        work_frames,
        work_layout,
        cleanup_frames: base.cleanup_frames,
        cleanup_layout,
        detached_cancellations: base.detached_cancellations,
    })
}

/// Dispatch enum uniting store-agnostic memory mode and `sqlx-turso` shared-`SqlKernel` mode.
///
/// Both variants reside in consumer's `REGION_ID_META` via `RegionalOwner` (zero global-heap `Box`).
pub enum IdentityBackendKind {
    /// Store-agnostic in-memory Identity stack owned inside `REGION_ID_META`.
    Memory(RegionalOwner<MemoryIdentityStack, RegionAllocator<'static>>),
    /// Shared-`SqlKernel` `SQLx` Identity stack owned inside `REGION_ID_META`.
    #[cfg(feature = "sqlx-turso")]
    Sqlx(RegionalOwner<SqlxIdentityStack, RegionAllocator<'static>>),
}

/// Shared Identity bridge core owned by Mojo (and shareable by Phase 6/7 Rust bundles).
///
/// Field drop order drops EVERY regional pool, index, `RunFrames`, and record table BEFORE
/// `memory` so `MojoRegionAllocator` observes 0 active allocations before releasing consumer's
/// `Region[IdentitySegment]`.
pub struct IdentityBridgeInner {
    pub backend: IdentityBackendKind,
    pub grants: GrantTable,
    pub keyring: KeyRingSource,
    pub recipes: FramePool<'static>,
    pub run_frames: RunFrames,
    pub effect_env: Arc<IdentityEffectEnv>,
    pub admission: PreparedProviderAdmission,
    pub crypto: Arc<PreparedIdentityCrypto>,
    #[cfg(feature = "sqlx-turso")]
    pub invocations: Option<Arc<PreparedIdentityInvocations>>,
    #[cfg(feature = "sqlx-turso")]
    pub security_records: Option<Arc<PreparedSecurityRecords>>,
    #[cfg(feature = "sqlx-turso")]
    pub record_memory: Option<Arc<PreparedRecordMemory>>,
    pub memory_records: Option<RegionalRecordTable>,
    pub config: ParsedIdentityConfig,
    pub capacities: IdentityCapacities,
    pub tokio: SharedTokioHandle,
    /// Single-use startup gate for `IdentityBootstrapHandle`; once claimed or sealed, bootstrap is impossible.
    pub bootstrap_claimed: AtomicBool,
    // Declared LAST so every regional slot/buffer/frame releases back to `memory` before `memory` drops.
    pub memory: Arc<PreparedMemory<'static>>,
}

/// Top-level opaque Identity handle owned by Mojo (`IdentityHandle[Caps, Policies]`) and
/// inspectable from Rust bundles (Phase 6 `effect_server_web` & Phase 7 `full_stack_cafe`).
pub struct IdentityBridgeHandle {
    inner: Arc<IdentityBridgeInner>,
}

/// Zero-DOM `serde::Serializer` payload extracting `(access_token, refresh_token, expires_in)`
/// directly from untouched `IssuedBearer::serialize` without allocating a `serde_json::Value` tree.
struct ExtractedBearerFields {
    access_token: Vec<u8>,
    refresh_token: Vec<u8>,
    expires_in: u64,
}

fn scrub_extracted_bearer(mut fields: ExtractedBearerFields) {
    fields.access_token.zeroize();
    fields.refresh_token.zeroize();
}

/// `effect_drop_guard!`-backed bearer extraction buffer (ZERO manual `impl Drop`).
struct ExtractedBearer(DropGuard<ExtractedBearerFields, fn(ExtractedBearerFields)>);

impl ExtractedBearer {
    fn empty() -> Self {
        Self(effect_drop_guard! {
            value: ExtractedBearerFields {
                access_token: Vec::new(),
                refresh_token: Vec::new(),
                expires_in: 0,
            },
            cleanup: scrub_extracted_bearer as fn(ExtractedBearerFields),
        })
    }
}

#[derive(Debug)]
struct ExtractSerError;

impl core::fmt::Display for ExtractSerError {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.write_str("bearer extraction error")
    }
}

impl std::error::Error for ExtractSerError {}

impl serde::ser::Error for ExtractSerError {
    fn custom<T: core::fmt::Display>(_msg: T) -> Self {
        Self
    }
}

enum FieldCapture {
    Ignore,
    Str(Vec<u8>),
    U64(u64),
}

struct FieldCaptureSer {
    target: FieldCapture,
}

impl serde::Serializer for FieldCaptureSer {
    type Ok = FieldCapture;
    type Error = ExtractSerError;
    type SerializeSeq = serde::ser::Impossible<Self::Ok, Self::Error>;
    type SerializeTuple = serde::ser::Impossible<Self::Ok, Self::Error>;
    type SerializeTupleStruct = serde::ser::Impossible<Self::Ok, Self::Error>;
    type SerializeTupleVariant = serde::ser::Impossible<Self::Ok, Self::Error>;
    type SerializeMap = serde::ser::Impossible<Self::Ok, Self::Error>;
    type SerializeStruct = serde::ser::Impossible<Self::Ok, Self::Error>;
    type SerializeStructVariant = serde::ser::Impossible<Self::Ok, Self::Error>;

    fn serialize_bool(self, _: bool) -> Result<Self::Ok, Self::Error> {
        Ok(FieldCapture::Ignore)
    }
    fn serialize_i8(self, _: i8) -> Result<Self::Ok, Self::Error> {
        Ok(FieldCapture::Ignore)
    }
    fn serialize_i16(self, _: i16) -> Result<Self::Ok, Self::Error> {
        Ok(FieldCapture::Ignore)
    }
    fn serialize_i32(self, _: i32) -> Result<Self::Ok, Self::Error> {
        Ok(FieldCapture::Ignore)
    }
    fn serialize_i64(self, _: i64) -> Result<Self::Ok, Self::Error> {
        Ok(FieldCapture::Ignore)
    }
    fn serialize_u8(self, _: u8) -> Result<Self::Ok, Self::Error> {
        Ok(FieldCapture::Ignore)
    }
    fn serialize_u16(self, _: u16) -> Result<Self::Ok, Self::Error> {
        Ok(FieldCapture::Ignore)
    }
    fn serialize_u32(self, _: u32) -> Result<Self::Ok, Self::Error> {
        Ok(FieldCapture::Ignore)
    }
    fn serialize_u64(self, v: u64) -> Result<Self::Ok, Self::Error> {
        Ok(match self.target {
            FieldCapture::U64(_) => FieldCapture::U64(v),
            FieldCapture::Ignore | FieldCapture::Str(_) => FieldCapture::Ignore,
        })
    }
    fn serialize_f32(self, _: f32) -> Result<Self::Ok, Self::Error> {
        Ok(FieldCapture::Ignore)
    }
    fn serialize_f64(self, _: f64) -> Result<Self::Ok, Self::Error> {
        Ok(FieldCapture::Ignore)
    }
    fn serialize_char(self, _: char) -> Result<Self::Ok, Self::Error> {
        Ok(FieldCapture::Ignore)
    }
    fn serialize_str(self, v: &str) -> Result<Self::Ok, Self::Error> {
        Ok(match self.target {
            FieldCapture::Str(_) => FieldCapture::Str(v.as_bytes().to_vec()),
            FieldCapture::Ignore | FieldCapture::U64(_) => FieldCapture::Ignore,
        })
    }
    fn serialize_bytes(self, _: &[u8]) -> Result<Self::Ok, Self::Error> {
        Ok(FieldCapture::Ignore)
    }
    fn serialize_none(self) -> Result<Self::Ok, Self::Error> {
        Ok(FieldCapture::Ignore)
    }
    fn serialize_some<T: serde::Serialize + ?Sized>(self, v: &T) -> Result<Self::Ok, Self::Error> {
        v.serialize(self)
    }
    fn serialize_unit(self) -> Result<Self::Ok, Self::Error> {
        Ok(FieldCapture::Ignore)
    }
    fn serialize_unit_struct(self, _: &'static str) -> Result<Self::Ok, Self::Error> {
        Ok(FieldCapture::Ignore)
    }
    fn serialize_unit_variant(
        self,
        _: &'static str,
        _: u32,
        _: &'static str,
    ) -> Result<Self::Ok, Self::Error> {
        Ok(FieldCapture::Ignore)
    }
    fn serialize_newtype_struct<T: serde::Serialize + ?Sized>(
        self,
        _: &'static str,
        v: &T,
    ) -> Result<Self::Ok, Self::Error> {
        v.serialize(self)
    }
    fn serialize_newtype_variant<T: serde::Serialize + ?Sized>(
        self,
        _: &'static str,
        _: u32,
        _: &'static str,
        _: &T,
    ) -> Result<Self::Ok, Self::Error> {
        Err(ExtractSerError)
    }
    fn serialize_seq(self, _: Option<usize>) -> Result<Self::SerializeSeq, Self::Error> {
        Err(ExtractSerError)
    }
    fn serialize_tuple(self, _: usize) -> Result<Self::SerializeTuple, Self::Error> {
        Err(ExtractSerError)
    }
    fn serialize_tuple_struct(
        self,
        _: &'static str,
        _: usize,
    ) -> Result<Self::SerializeTupleStruct, Self::Error> {
        Err(ExtractSerError)
    }
    fn serialize_tuple_variant(
        self,
        _: &'static str,
        _: u32,
        _: &'static str,
        _: usize,
    ) -> Result<Self::SerializeTupleVariant, Self::Error> {
        Err(ExtractSerError)
    }
    fn serialize_map(self, _: Option<usize>) -> Result<Self::SerializeMap, Self::Error> {
        Err(ExtractSerError)
    }
    fn serialize_struct(
        self,
        _: &'static str,
        _: usize,
    ) -> Result<Self::SerializeStruct, Self::Error> {
        Err(ExtractSerError)
    }
    fn serialize_struct_variant(
        self,
        _: &'static str,
        _: u32,
        _: &'static str,
        _: usize,
    ) -> Result<Self::SerializeStructVariant, Self::Error> {
        Err(ExtractSerError)
    }
}

struct BearerStructExtractor {
    out: ExtractedBearer,
}

impl serde::ser::SerializeStruct for BearerStructExtractor {
    type Ok = ExtractedBearer;
    type Error = ExtractSerError;

    fn serialize_field<T: serde::Serialize + ?Sized>(
        &mut self,
        key: &'static str,
        value: &T,
    ) -> Result<(), Self::Error> {
        match key {
            "access_token" => {
                if let FieldCapture::Str(bytes) = value.serialize(FieldCaptureSer {
                    target: FieldCapture::Str(Vec::new()),
                })? {
                    self.out.0.access_token = bytes;
                }
            }
            "refresh_token" => {
                if let FieldCapture::Str(bytes) = value.serialize(FieldCaptureSer {
                    target: FieldCapture::Str(Vec::new()),
                })? {
                    self.out.0.refresh_token = bytes;
                }
            }
            "expires_in" => {
                if let FieldCapture::U64(v) = value.serialize(FieldCaptureSer {
                    target: FieldCapture::U64(0),
                })? {
                    self.out.0.expires_in = v;
                }
            }
            _ => {}
        }
        Ok(())
    }

    fn end(self) -> Result<Self::Ok, Self::Error> {
        Ok(self.out)
    }
}

struct IssuedBearerExtractor;

impl serde::Serializer for IssuedBearerExtractor {
    type Ok = ExtractedBearer;
    type Error = ExtractSerError;
    type SerializeSeq = serde::ser::Impossible<Self::Ok, Self::Error>;
    type SerializeTuple = serde::ser::Impossible<Self::Ok, Self::Error>;
    type SerializeTupleStruct = serde::ser::Impossible<Self::Ok, Self::Error>;
    type SerializeTupleVariant = serde::ser::Impossible<Self::Ok, Self::Error>;
    type SerializeMap = serde::ser::Impossible<Self::Ok, Self::Error>;
    type SerializeStruct = BearerStructExtractor;
    type SerializeStructVariant = serde::ser::Impossible<Self::Ok, Self::Error>;

    fn serialize_bool(self, _: bool) -> Result<Self::Ok, Self::Error> {
        Err(ExtractSerError)
    }
    fn serialize_i8(self, _: i8) -> Result<Self::Ok, Self::Error> {
        Err(ExtractSerError)
    }
    fn serialize_i16(self, _: i16) -> Result<Self::Ok, Self::Error> {
        Err(ExtractSerError)
    }
    fn serialize_i32(self, _: i32) -> Result<Self::Ok, Self::Error> {
        Err(ExtractSerError)
    }
    fn serialize_i64(self, _: i64) -> Result<Self::Ok, Self::Error> {
        Err(ExtractSerError)
    }
    fn serialize_u8(self, _: u8) -> Result<Self::Ok, Self::Error> {
        Err(ExtractSerError)
    }
    fn serialize_u16(self, _: u16) -> Result<Self::Ok, Self::Error> {
        Err(ExtractSerError)
    }
    fn serialize_u32(self, _: u32) -> Result<Self::Ok, Self::Error> {
        Err(ExtractSerError)
    }
    fn serialize_u64(self, _: u64) -> Result<Self::Ok, Self::Error> {
        Err(ExtractSerError)
    }
    fn serialize_f32(self, _: f32) -> Result<Self::Ok, Self::Error> {
        Err(ExtractSerError)
    }
    fn serialize_f64(self, _: f64) -> Result<Self::Ok, Self::Error> {
        Err(ExtractSerError)
    }
    fn serialize_char(self, _: char) -> Result<Self::Ok, Self::Error> {
        Err(ExtractSerError)
    }
    fn serialize_str(self, _: &str) -> Result<Self::Ok, Self::Error> {
        Err(ExtractSerError)
    }
    fn serialize_bytes(self, _: &[u8]) -> Result<Self::Ok, Self::Error> {
        Err(ExtractSerError)
    }
    fn serialize_none(self) -> Result<Self::Ok, Self::Error> {
        Err(ExtractSerError)
    }
    fn serialize_some<T: serde::Serialize + ?Sized>(self, _: &T) -> Result<Self::Ok, Self::Error> {
        Err(ExtractSerError)
    }
    fn serialize_unit(self) -> Result<Self::Ok, Self::Error> {
        Err(ExtractSerError)
    }
    fn serialize_unit_struct(self, _: &'static str) -> Result<Self::Ok, Self::Error> {
        Err(ExtractSerError)
    }
    fn serialize_unit_variant(
        self,
        _: &'static str,
        _: u32,
        _: &'static str,
    ) -> Result<Self::Ok, Self::Error> {
        Err(ExtractSerError)
    }
    fn serialize_newtype_struct<T: serde::Serialize + ?Sized>(
        self,
        _: &'static str,
        _: &T,
    ) -> Result<Self::Ok, Self::Error> {
        Err(ExtractSerError)
    }
    fn serialize_newtype_variant<T: serde::Serialize + ?Sized>(
        self,
        _: &'static str,
        _: u32,
        _: &'static str,
        _: &T,
    ) -> Result<Self::Ok, Self::Error> {
        Err(ExtractSerError)
    }
    fn serialize_seq(self, _: Option<usize>) -> Result<Self::SerializeSeq, Self::Error> {
        Err(ExtractSerError)
    }
    fn serialize_tuple(self, _: usize) -> Result<Self::SerializeTuple, Self::Error> {
        Err(ExtractSerError)
    }
    fn serialize_tuple_struct(
        self,
        _: &'static str,
        _: usize,
    ) -> Result<Self::SerializeTupleStruct, Self::Error> {
        Err(ExtractSerError)
    }
    fn serialize_tuple_variant(
        self,
        _: &'static str,
        _: u32,
        _: &'static str,
        _: usize,
    ) -> Result<Self::SerializeTupleVariant, Self::Error> {
        Err(ExtractSerError)
    }
    fn serialize_map(self, _: Option<usize>) -> Result<Self::SerializeMap, Self::Error> {
        Err(ExtractSerError)
    }
    fn serialize_struct(
        self,
        _: &'static str,
        _: usize,
    ) -> Result<Self::SerializeStruct, Self::Error> {
        Ok(BearerStructExtractor {
            out: ExtractedBearer::empty(),
        })
    }
    fn serialize_struct_variant(
        self,
        _: &'static str,
        _: u32,
        _: &'static str,
        _: usize,
    ) -> Result<Self::SerializeStructVariant, Self::Error> {
        Err(ExtractSerError)
    }
}

fn extract_issued_bearer(issued: &IssuedBearer) -> Result<(Vec<u8>, Vec<u8>, u64), IdentityError> {
    let mut extracted = serde::Serialize::serialize(issued, IssuedBearerExtractor)
        .map_err(|_| IdentityError::Configuration("bearer serialization"))?;
    let access = core::mem::take(&mut extracted.0.access_token);
    let refresh = core::mem::take(&mut extracted.0.refresh_token);
    let expires_in = extracted.0.expires_in;
    Ok((access, refresh, expires_in))
}

#[derive(serde::Deserialize)]
struct AntiforgeryTokenDto<'a> {
    #[serde(default)]
    token: Cow<'a, str>,
}

/// Combined typed error carrier preserving both domain `IdentityError` and C-ABI status codes.
pub enum IdentityStatusOrError {
    /// Native domain `IdentityError` from `crates/effect_server_identity`.
    Identity(IdentityError),
    /// Explicit C-ABI status and HTTP status pair.
    Status(IdentityStatus, u16),
}

impl IdentityStatusOrError {
    /// Wrap a regional `MemoryError` as an admission `IdentityError`.
    #[must_use]
    pub const fn from_memory(mem: MemoryError) -> Self {
        Self::Identity(IdentityError::Admission(PreparedAdmissionError::Memory(
            mem,
        )))
    }

    /// Convert this error into a C-ABI `IdentityOpOutcome`.
    #[must_use]
    pub fn into_outcome(self) -> IdentityOpOutcome {
        match self {
            Self::Identity(err) => IdentityOpOutcome::from_identity_error(&err),
            Self::Status(st, code) => IdentityOpOutcome::err(st, code),
        }
    }
}

impl From<IdentityError> for IdentityStatusOrError {
    fn from(value: IdentityError) -> Self {
        Self::Identity(value)
    }
}

fn build_combined_components(
    cfg: &ParsedIdentityConfig,
    crypto: Arc<PreparedIdentityCrypto>,
) -> Result<CombinedNativeComponents, IdentityError> {
    let hasher_opts = PasswordHasherOptions::new(cfg.password_hash_iterations)
        .map_err(|_| IdentityError::Configuration("password hash iterations"))?;
    let hasher = DefaultPasswordHasher::with_options_and_random(hasher_opts, OsRandomBytes);
    // Each password invocation acquires 1 permit from the shared `PreparedIdentityCrypto`
    // semaphore sized to consumer's `password_workers` (`<= blocking_admission_limit`).
    let users = NativeUserComponents::new(
        (
            PlainUserStore,
            DefaultUserValidator::new(),
            hasher,
            DefaultPasswordValidator::new(),
            UpperInvariantLookupNormalizer::new(),
            DefaultIdentityErrorDescriber,
        ),
        IdentityOptions::default(),
        generate_base32_authenticator_key,
        NonZeroUsize::MIN,
        AuthenticatorTokenProvider::new(),
        NamedAccountSignInPolicy,
        cfg.auth_scheme.clone(),
    )?
    .with_prepared_crypto(crypto)?;

    let roles = NativeRoleComponents::new(
        DefaultRoleValidator::new(),
        DefaultIdentityErrorDescriber,
        UpperInvariantLookupNormalizer::new(),
    );

    Ok(CombinedNativeComponents { users, roles })
}

struct BridgePolicyParts {
    authenticator: AuthenticatorTokenProvider,
    external: BridgeExternalVerifier,
    passkeys: BridgePasskeyPolicy,
    email_confirmation: RotatingTokenProvider,
    browser: BridgeBrowserPolicy,
    principal_factory: NativePrincipalPolicy,
    tokens: RotatingTokenProvider,
    tickets: NativeCookiePolicy<CookieSessionManager<RotatingTicketFormat>>,
    key_ring: KeyRingSource,
}

fn build_policy_parts<B: NativeBackend + BrowserContextStore>(
    backend: &B,
    cfg: &ParsedIdentityConfig,
    keyring: &KeyRingSource,
    ticket_format: RotatingTicketFormat,
) -> Result<BridgePolicyParts, IdentityError> {
    let bearer_lifetime = NonZeroU64::new(cfg.bearer_lifetime_secs)
        .ok_or(IdentityError::Configuration("bearer lifetime"))?;
    let session_window = time::Duration::seconds(
        i64::try_from(cfg.session_lifetime_secs)
            .map_err(|_| IdentityError::Configuration("session lifetime overflow"))?,
    );

    let tokens = RotatingTokenProvider::new(
        keyring.clone(),
        format!("{}.Tokens", cfg.auth_scheme),
        bearer_lifetime,
        OffsetDateTime::now_utc,
    )?;
    let email_confirmation = RotatingTokenProvider::new(
        keyring.clone(),
        format!("{}.Email", cfg.auth_scheme),
        bearer_lifetime,
        OffsetDateTime::now_utc,
    )?;
    let cookie_mgr = CookieSessionManager::with_options(
        ticket_format,
        CookieSessionOptions::new()
            .with_name(cfg.cookie_name.clone())
            .with_path(cfg.cookie_path.clone())
            .with_secure(cfg.cookie_secure)
            .with_http_only(cfg.cookie_http_only)
            .with_same_site(cfg.cookie_same_site)
            .with_utc_now(OffsetDateTime::now_utc),
    );
    let tickets = NativeCookiePolicy::new(cookie_mgr, session_window, cfg.cookie_allow_refresh)?;
    let browser = if (cfg.enabled_policies & POL_BROWSER_CSRF) != 0 {
        BridgeBrowserPolicy::new(
            backend,
            cfg.trusted_origins.clone(),
            cfg.cookie_name.clone(),
            cfg.cookie_path.clone(),
        )?
    } else {
        BridgeBrowserPolicy::disabled()
    };
    let passkeys = if (cfg.enabled_policies & POL_PASSKEYS) != 0 {
        BridgePasskeyPolicy::enabled(
            cfg.passkey_rp_id.clone(),
            cfg.passkey_rp_name.clone(),
            cfg.passkey_origin.clone(),
        )?
    } else {
        BridgePasskeyPolicy::disabled()
    };
    let external = BridgeExternalVerifier::new(cfg.external_shared_secret.clone());

    Ok(BridgePolicyParts {
        authenticator: AuthenticatorTokenProvider::new(),
        external,
        passkeys,
        email_confirmation,
        browser,
        principal_factory: NativePrincipalPolicy::new(ClaimsIdentityOptions::default()),
        tokens,
        tickets,
        key_ring: keyring.clone(),
    })
}

#[allow(clippy::type_complexity)]
fn build_bridge_definition<B, Ac, Se, Ke, Co, De, No, Jo>(
    stores: BridgeStores<B, Ac, Se, Ke, Co, De, No, Jo>,
    components: CombinedNativeComponents,
    parts: BridgePolicyParts,
    grant_policy: GrantPolicy,
    memory: &PreparedMemory<'static>,
    admission: PreparedProviderAdmission,
    recipes: FramePool<'static>,
) -> Result<BridgeDefinition<B, Ac, Se, Ke, Co, De, No, Jo>, IdentityError>
where
    B: NativeBackend + BrowserContextStore,
    Ac: AccountSnapshots + 'static,
    Se: StoredSessions + 'static,
    Ke: Send + Sync + 'static,
    Co: ConsentStore<Document = Vec<u8>> + 'static,
    De: DurableRequests<Request = Vec<u8>> + 'static,
    No: DurableRequests<Request = Vec<u8>> + 'static,
    Jo: DurableRequests<Request = Vec<u8>> + 'static,
{
    identity! {
        storage: stores,
        configure_native: components,
        errors: IdentityStatusOrError::Identity as BridgeErrorMap,
        clock: IdentityClock::new(OffsetDateTime::now_utc),
        grant_policy: grant_policy,
        memory: memory,
        region: REGION_ID_META,
        prepared_admission: admission,
        recipes: recipes,
        authenticator: parts.authenticator,
        external: parts.external,
        passkeys: parts.passkeys,
        email_confirmation: parts.email_confirmation,
        browser: parts.browser,
        principal_factory: parts.principal_factory,
        tokens: parts.tokens,
        tickets: parts.tickets,
        key_ring: parts.key_ring,
    }
}

fn parse_permission_target(
    target_kind: u8,
    target_id: [u8; 16],
    resource: &Arc<str>,
) -> Result<PermissionTarget, IdentityStatusOrError> {
    match target_kind {
        PERM_TARGET_ACCOUNT => {
            let uid = UserId::parse(Uuid::from_bytes(target_id).to_string())
                .map_err(|_| IdentityError::Configuration("invalid target user id"))?;
            Ok(PermissionTarget::Account(uid))
        }
        PERM_TARGET_ROLE => {
            let rid = RoleId::parse(Uuid::from_bytes(target_id).to_string())
                .map_err(|_| IdentityError::Configuration("invalid target role id"))?;
            Ok(PermissionTarget::Role(rid))
        }
        PERM_TARGET_ACCOUNTS => Ok(PermissionTarget::Accounts),
        PERM_TARGET_ROLES => Ok(PermissionTarget::Roles),
        PERM_TARGET_APPLICATION => Ok(PermissionTarget::Application(Arc::clone(resource))),
        _ => Err(IdentityError::Configuration("permission target kind").into()),
    }
}

fn parse_permission_operation(
    op_kind: u8,
    action: &Arc<str>,
) -> Result<PermissionOperation, IdentityStatusOrError> {
    match op_kind {
        PERM_OP_ACCOUNTS_READ => Ok(PermissionOperation::AccountsRead),
        PERM_OP_ACCOUNT_MUTATION => Ok(PermissionOperation::AccountMutation),
        PERM_OP_MEMBERSHIP_ADD => Ok(PermissionOperation::MembershipAdd),
        PERM_OP_MEMBERSHIP_REMOVE => Ok(PermissionOperation::MembershipRemove),
        PERM_OP_ROLES_READ => Ok(PermissionOperation::RolesRead),
        PERM_OP_ROLE_CREATE => Ok(PermissionOperation::RoleCreate),
        PERM_OP_ROLE_RENAME => Ok(PermissionOperation::RoleRename),
        PERM_OP_ROLE_DELETE => Ok(PermissionOperation::RoleDelete),
        PERM_OP_ROLE_CLAIM_ADD => Ok(PermissionOperation::RoleClaimAdd),
        PERM_OP_ROLE_CLAIM_REMOVE => Ok(PermissionOperation::RoleClaimRemove),
        PERM_OP_APPLICATION => Ok(PermissionOperation::Application(Arc::clone(action))),
        _ => Err(IdentityError::Configuration("permission operation kind").into()),
    }
}

fn authorized_grant_to_entry(
    authorized: AuthorizedGrant,
    action: Arc<str>,
    resource: Arc<str>,
    revision: Uuid,
    expires_at: OffsetDateTime,
) -> GrantEntry {
    match authorized {
        AuthorizedGrant::Permission(grant) => GrantEntry::Permission {
            grant,
            action,
            resource,
            revision,
            expires_at,
        },
        AuthorizedGrant::Scope(grant) => GrantEntry::Scope {
            grant,
            action,
            resource,
            revision,
            expires_at,
        },
        AuthorizedGrant::Role(grant, role_id) => GrantEntry::Role {
            grant,
            role_id,
            action,
            resource,
            revision,
            expires_at,
        },
    }
}

/// Helper macro dispatching a uniform method call across both `Memory` and `Sqlx` backend variants.
macro_rules! dispatch_stack {
    ($self:expr, $stack:ident => $body:expr) => {
        match &$self.backend {
            IdentityBackendKind::Memory($stack) => $body,
            #[cfg(feature = "sqlx-turso")]
            IdentityBackendKind::Sqlx($stack) => $body,
        }
    };
}

impl<B, Ac, Se, Ke, Co, De, No, Jo> TypedIdentityStack<B, Ac, Se, Ke, Co, De, No, Jo>
where
    B: NativeBackend
        + BrowserContextStore
        + UserEmailStore
        + UserPhoneNumberStore
        + UserLockoutStore
        + UserClaimStore
        + UserRoleStore
        + UserLoginStore
        + UserAuthenticationTokenStore
        + UserAuthenticatorKeyStore
        + UserTwoFactorStore
        + UserTwoFactorRecoveryCodeStore
        + UserPasskeyStore
        + PasskeyChallengeStore
        + QueryableUserStore
        + RoleStore
        + RoleClaimStore
        + QueryableRoleStore,
    Ac: AccountSnapshots + 'static,
    Se: StoredSessions + 'static,
    Ke: Send + Sync + 'static,
    Co: ConsentStore<Document = Vec<u8>> + 'static,
    De: DurableRequests<Request = Vec<u8>> + 'static,
    No: DurableRequests<Request = Vec<u8>> + 'static,
    Jo: DurableRequests<Request = Vec<u8>> + 'static,
{
    fn register_effect(
        &self,
        svc: EffectServices,
        enabled_caps: u32,
        default_roles: Vec<String>,
        username: String,
        password: String,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_cap_bits(
                    enabled_caps,
                    CAP_PASSWORD,
                    effect_server_identity::CapabilityName::Accounts,
                )?;
                let parsed = UserName::parse(&username)
                    .map_err(|_| IdentityError::Configuration("invalid username"))?;
                Ok::<_, IdentityStatusOrError>((parsed, username, password))
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |(parsed, username, password)| {
                let reg_input = RegistrationInput {
                    user: IdentityUser::with_user_name(parsed),
                    password,
                };
                let core = identity! {
                    identity: &def,
                    storage: &svc.storage,
                    invoke_once((reg_input, default_roles.clone())),
                    native: run_register_with_default_roles::<B>,
                };
                match svc.try_clone() {
                    Ok(svc_out) => effect! {
                        bind;
                        storage: &svc.storage,
                        program: core,
                        body: move |view| {
                            let fallback = username.clone();
                            match svc_out.try_clone() {
                                Ok(s) => effect_try_sync! {
                                    once;
                                    storage: &svc_out.storage,
                                    body: move || {
                                        let mut out = IdentityOpOutcome::ok();
                                        out.user_id = *view.id.as_uuid().as_bytes();
                                        let name_bytes = view.user_name.map_or_else(
                                            || fallback.into_bytes(),
                                            String::into_bytes,
                                        );
                                        out.result_handle = s.alloc_result(
                                            IdentityResultBuf::single(name_bytes, false),
                                        )?;
                                        Ok(out)
                                    },
                                },
                                Err(mem) => fail_memory(&svc_out.storage, mem),
                            }
                        },
                    },
                    Err(mem) => fail_memory(&svc.storage, mem),
                }
            },
        }
    }

    fn login_effect(
        &self,
        svc: EffectServices,
        enabled_caps: u32,
        username: String,
        password: String,
        persistent: bool,
        lockout_on_failure: bool,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_cap_bits(
                    enabled_caps,
                    CAP_PASSWORD,
                    effect_server_identity::CapabilityName::Accounts,
                )?;
                Ok::<_, IdentityStatusOrError>((username, password))
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |(username, password)| {
                let core = identity! {
                    identity: &def,
                    storage: &svc.storage,
                    login(LoginInput {
                        user_name: username,
                        password,
                        persistent,
                        lockout_on_failure,
                    }),
                };
                match svc.try_clone() {
                    Ok(s) => then_marshal(core, s, |outcome, s| project_login_outcome(s, outcome)),
                    Err(mem) => fail_memory(&svc.storage, mem),
                }
            },
        }
    }

    fn account_effect(&self, svc: EffectServices, grant_id: u64) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let svc_prep = match svc.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&outer_storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                let actor = svc_prep.grants.clone_self_grant(grant_id)?;
                Ok::<_, IdentityStatusOrError>(actor)
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |actor| {
                let core = identity! {
                    identity: &def,
                    storage: &svc.storage,
                    account(actor),
                };
                match svc.try_clone() {
                    Ok(s) => then_marshal(core, s, |view, s| {
                        const MAX_SECURITY_STATE_JSON_LEN: usize =
                            r#"{"email_confirmed":false,"phone_confirmed":false,"two_factor_enabled":false}"#
                                .len();
                        let mut out = IdentityOpOutcome::ok();
                        out.user_id = *view.id.as_uuid().as_bytes();
                        out.bool_val = u8::from(view.two_factor_enabled);
                        let flags_field =
                            s.format_regional_text(MAX_SECURITY_STATE_JSON_LEN, |text| {
                            memory_write! {
                                into: *text,
                                format: format_args!(
                                    "{{\"email_confirmed\":{},\"phone_confirmed\":{},\"two_factor_enabled\":{}}}",
                                    view.email_confirmed,
                                    view.phone_number_confirmed,
                                    view.two_factor_enabled
                                ),
                            }
                        })?;
                        let buf = IdentityResultBuf::from_fields(
                            [
                                ResultField::owned(view.user_name.map_or_default(String::into_bytes)),
                                ResultField::owned(view.email.map_or_default(String::into_bytes)),
                                ResultField::owned(
                                    view.phone_number.map_or_default(String::into_bytes),
                                ),
                                flags_field,
                            ],
                            false,
                        );
                        out.result_handle = s.alloc_result(buf)?;
                        Ok(out)
                    }),
                    Err(mem) => fail_memory(&svc.storage, mem),
                }
            },
        }
    }

    fn change_password_effect(
        &self,
        svc: EffectServices,
        enabled_caps: u32,
        recent_grant_id: u64,
        current_password: String,
        new_password: String,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let step_storage = match outer_storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&outer_storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_cap_bits(
                    enabled_caps,
                    CAP_PASSWORD,
                    effect_server_identity::CapabilityName::Accounts,
                )?;
                let grant = svc.grants.take_recent_self(recent_grant_id)?;
                Ok::<_, IdentityStatusOrError>((grant, current_password, new_password))
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |(grant, current_password, new_password)| {
                let core = identity! {
                    identity: &def,
                    storage: &step_storage,
                    change_password(PasswordChange {
                        grant,
                        current_password,
                        new_password,
                    }),
                };
                effect_map! {
                    storage: &step_storage,
                    program: core,
                    map: |view| {
                        let mut out = IdentityOpOutcome::ok();
                        out.user_id = *view.id.as_uuid().as_bytes();
                        out
                    },
                }
            },
        }
    }

    fn remove_password_effect(
        &self,
        svc: EffectServices,
        enabled_caps: u32,
        recent_grant_id: u64,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let step_storage = match outer_storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&outer_storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_cap_bits(
                    enabled_caps,
                    CAP_PASSWORD,
                    effect_server_identity::CapabilityName::Accounts,
                )?;
                let grant = svc.grants.take_recent_self(recent_grant_id)?;
                Ok::<_, IdentityStatusOrError>(grant)
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |grant| {
                let core = identity! {
                    identity: &def,
                    storage: &step_storage,
                    remove_password(grant),
                };
                effect_map! {
                    storage: &step_storage,
                    program: core,
                    map: |view| {
                        let mut out = IdentityOpOutcome::ok();
                        out.user_id = *view.id.as_uuid().as_bytes();
                        out
                    },
                }
            },
        }
    }

    fn password_recovery_token_effect(
        &self,
        svc: EffectServices,
        enabled_caps: u32,
        user_id: UserId,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_cap_bits(
                    enabled_caps,
                    CAP_PASSWORD,
                    effect_server_identity::CapabilityName::Accounts,
                )?;
                Ok::<_, IdentityStatusOrError>(user_id)
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |user_id| {
                let core = identity! {
                    identity: &def,
                    storage: &svc.storage,
                    password_recovery_token(user_id),
                };
                match svc.try_clone() {
                    Ok(svc_out) => effect! {
                        bind;
                        storage: &svc.storage,
                        program: core,
                        body: move |token| match svc_out.try_clone() {
                            Ok(s) => effect_try_sync! {
                                once;
                                storage: &svc_out.storage,
                                body: move || {
                                    let mut out = IdentityOpOutcome::ok();
                                    out.user_id = *user_id.as_uuid().as_bytes();
                                    if let Some(tok) = token {
                                        out.bool_val = 1;
                                        out.result_handle = s.alloc_result(
                                            IdentityResultBuf::single(tok.into_bytes(), true),
                                        )?;
                                    }
                                    Ok(out)
                                },
                            },
                            Err(mem) => fail_memory(&svc_out.storage, mem),
                        },
                    },
                    Err(mem) => fail_memory(&svc.storage, mem),
                }
            },
        }
    }

    fn recover_password_effect(
        &self,
        storage: &IdentityConstruction,
        enabled_caps: u32,
        user_id: UserId,
        token: String,
        new_password: String,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(storage, mem),
        };
        let step_storage = match storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: storage,
            body: move || {
                check_cap_bits(
                    enabled_caps,
                    CAP_PASSWORD,
                    effect_server_identity::CapabilityName::Accounts,
                )?;
                Ok::<_, IdentityStatusOrError>((user_id, token, new_password))
            },
        };
        effect! {
            bind;
            storage: storage,
            program: prep,
            body: move |(user_id, token, new_password)| {
                let core = identity! {
                    identity: &def,
                    storage: &step_storage,
                    recover_password(PasswordRecovery {
                        user_id,
                        token,
                        new_password,
                    }),
                };
                effect_map! {
                    storage: &step_storage,
                    program: core,
                    map: |view| {
                        let mut out = IdentityOpOutcome::ok();
                        out.user_id = *view.id.as_uuid().as_bytes();
                        out
                    },
                }
            },
        }
    }

    fn sign_in_cookie_effect(
        &self,
        svc: EffectServices,
        enabled_policies: u32,
        completed_grant_id: u64,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let svc_prep = match svc.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&outer_storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_policy_bits(enabled_policies, POL_COOKIES, "tickets")?;
                let outcome = svc_prep.grants.take_completed_login(completed_grant_id)?;
                let actor_clone = match &outcome {
                    LoginOutcome::Completed { actor, .. } => actor.clone(),
                    LoginOutcome::Pending(_) | LoginOutcome::Rejected(_) => {
                        return Err(IdentityError::Unauthorized.into());
                    }
                };
                Ok::<_, IdentityStatusOrError>((outcome, actor_clone))
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |(outcome, actor_clone)| {
                let core = identity! {
                    identity: &def,
                    storage: &svc.storage,
                    sign_in_cookie(outcome),
                };
                match svc.try_clone() {
                    Ok(svc_out) => effect! {
                        bind;
                        storage: &svc.storage,
                        program: core,
                        body: move |header| {
                            let actor = actor_clone.clone();
                            match svc_out.try_clone() {
                                Ok(s) => effect_try_sync! {
                                    once;
                                    storage: &svc_out.storage,
                                    body: move || {
                                        let user_id = actor.user_id();
                                        let (actor_id, result_handle) = s.insert_grant_with_result(
                                            GrantEntry::SelfGrant(actor),
                                            IdentityResultBuf::single(
                                                header.as_bytes().to_vec(),
                                                true,
                                            ),
                                        )?;
                                        let mut out = IdentityOpOutcome::ok();
                                        out.primary_grant_id = actor_id;
                                        out.user_id = *user_id.as_uuid().as_bytes();
                                        out.result_handle = result_handle;
                                        Ok(out)
                                    },
                                },
                                Err(mem) => fail_memory(&svc_out.storage, mem),
                            }
                        },
                    },
                    Err(mem) => fail_memory(&svc.storage, mem),
                }
            },
        }
    }

    fn authenticate_cookie_effect(
        &self,
        svc: EffectServices,
        enabled_policies: u32,
        headers: http::HeaderMap,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_policy_bits(enabled_policies, POL_COOKIES, "tickets")?;
                Ok::<_, IdentityStatusOrError>(headers)
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |headers| {
                let core = identity! {
                    identity: &def,
                    storage: &svc.storage,
                    authenticate_cookie(headers),
                };
                match svc.try_clone() {
                    Ok(s) => then_marshal(core, s, |res, s| {
                        let mut out = IdentityOpOutcome::ok();
                        match res {
                            CookieAuthentication::Missing => {
                                out.outcome_kind = COOKIE_AUTH_MISSING;
                            }
                            CookieAuthentication::Rejected { removal } => {
                                out.outcome_kind = COOKIE_AUTH_REJECTED;
                                out.result_handle = s.alloc_result(IdentityResultBuf::single(
                                    removal.as_bytes().to_vec(),
                                    false,
                                ))?;
                            }
                            CookieAuthentication::Authenticated { actor, renewal, .. } => {
                                let uid = actor.user_id();
                                out.outcome_kind = COOKIE_AUTH_AUTHENTICATED;
                                out.user_id = *uid.as_uuid().as_bytes();
                                if let Some(ren) = renewal {
                                    let (gid, res_ptr) = s.insert_grant_with_result(
                                        GrantEntry::SelfGrant(actor),
                                        IdentityResultBuf::single(ren.as_bytes().to_vec(), true),
                                    )?;
                                    out.primary_grant_id = gid;
                                    out.bool_val = 1;
                                    out.result_handle = res_ptr;
                                } else {
                                    out.primary_grant_id =
                                        s.insert_grant(GrantEntry::SelfGrant(actor))?;
                                }
                            }
                        }
                        Ok(out)
                    }),
                    Err(mem) => fail_memory(&svc.storage, mem),
                }
            },
        }
    }

    fn logout_cookie_effect(
        &self,
        svc: EffectServices,
        enabled_policies: u32,
        grant_id: u64,
        headers: http::HeaderMap,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let svc_prep = match svc.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&outer_storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_policy_bits(enabled_policies, POL_COOKIES, "tickets")?;
                check_policy_bits(enabled_policies, POL_BROWSER_CSRF, "browser")?;
                let actor = svc_prep.grants.clone_self_grant(grant_id)?;
                Ok::<_, IdentityStatusOrError>((actor, headers))
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |(actor, headers)| {
                let core = identity! {
                    identity: &def,
                    storage: &svc.storage,
                    logout_cookie(actor, headers),
                };
                match svc.try_clone() {
                    Ok(s) => then_marshal(core, s, |removal, s| {
                        let mut out = IdentityOpOutcome::ok();
                        out.result_handle = s.alloc_result(IdentityResultBuf::single(
                            removal.as_bytes().to_vec(),
                            false,
                        ))?;
                        Ok(out)
                    }),
                    Err(mem) => fail_memory(&svc.storage, mem),
                }
            },
        }
    }

    fn sign_in_bearer_effect(
        &self,
        svc: EffectServices,
        enabled_policies: u32,
        completed_grant_id: u64,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let svc_prep = match svc.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&outer_storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_policy_bits(enabled_policies, POL_BEARER, "tokens")?;
                let outcome = svc_prep.grants.take_completed_login(completed_grant_id)?;
                let actor_clone = match &outcome {
                    LoginOutcome::Completed { actor, .. } => actor.clone(),
                    LoginOutcome::Pending(_) | LoginOutcome::Rejected(_) => {
                        return Err(IdentityError::Unauthorized.into());
                    }
                };
                Ok::<_, IdentityStatusOrError>((outcome, actor_clone))
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |(outcome, actor_clone)| {
                let core = identity! {
                    identity: &def,
                    storage: &svc.storage,
                    sign_in_bearer(outcome),
                };
                match svc.try_clone() {
                    Ok(svc_out) => effect! {
                        bind;
                        storage: &svc.storage,
                        program: core,
                        body: move |issued| {
                            let actor = actor_clone.clone();
                            match svc_out.try_clone() {
                                Ok(s) => effect_try_sync! {
                                    once;
                                    storage: &svc_out.storage,
                                    body: move || {
                                        let (access, refresh, expires_in) =
                                            extract_issued_bearer(&issued)?;
                                        let user_id = actor.user_id();
                                        let (actor_id, result_handle) = s.insert_grant_with_result(
                                            GrantEntry::SelfGrant(actor),
                                            IdentityResultBuf::pair(access, refresh, true),
                                        )?;
                                        let mut out = IdentityOpOutcome::ok();
                                        out.primary_grant_id = actor_id;
                                        out.user_id = *user_id.as_uuid().as_bytes();
                                        out.aux_u64 = expires_in;
                                        out.result_handle = result_handle;
                                        Ok(out)
                                    },
                                },
                                Err(mem) => fail_memory(&svc_out.storage, mem),
                            }
                        },
                    },
                    Err(mem) => fail_memory(&svc.storage, mem),
                }
            },
        }
    }

    fn refresh_bearer_effect(
        &self,
        svc: EffectServices,
        enabled_policies: u32,
        refresh_token: String,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_policy_bits(enabled_policies, POL_BEARER, "tokens")?;
                Ok::<_, IdentityStatusOrError>(refresh_token)
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |refresh_token| {
                let core = identity! {
                    identity: &def,
                    storage: &svc.storage,
                    refresh_bearer(refresh_token),
                };
                match svc.try_clone() {
                    Ok(s) => then_marshal(core, s, |(issued, actor), s| {
                        let (access, refresh, expires_in) = extract_issued_bearer(&issued)?;
                        let user_id = actor.user_id();
                        let (actor_id, result_handle) = s.insert_grant_with_result(
                            GrantEntry::SelfGrant(actor),
                            IdentityResultBuf::pair(access, refresh, true),
                        )?;
                        let mut out = IdentityOpOutcome::ok();
                        out.primary_grant_id = actor_id;
                        out.user_id = *user_id.as_uuid().as_bytes();
                        out.aux_u64 = expires_in;
                        out.result_handle = result_handle;
                        Ok(out)
                    }),
                    Err(mem) => fail_memory(&svc.storage, mem),
                }
            },
        }
    }

    fn logout_bearer_effect(
        &self,
        svc: EffectServices,
        enabled_policies: u32,
        grant_id: u64,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let step_storage = match outer_storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&outer_storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_policy_bits(enabled_policies, POL_BEARER, "tokens")?;
                let actor = svc.grants.clone_self_grant(grant_id)?;
                Ok::<_, IdentityStatusOrError>(actor)
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |actor| then_ok(
                &step_storage,
                identity! {
                    identity: &def,
                    storage: &step_storage,
                    logout_bearer(actor),
                },
            ),
        }
    }

    fn authenticate_bearer_effect(
        &self,
        svc: EffectServices,
        enabled_policies: u32,
        access_token: String,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_policy_bits(enabled_policies, POL_BEARER, "tokens")?;
                Ok::<_, IdentityStatusOrError>(access_token)
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |access_token| {
                let core = identity! {
                    identity: &def,
                    storage: &svc.storage,
                    authorize_once(access_token),
                    authorize: run_authenticate_bearer::<B>,
                };
                match svc.try_clone() {
                    Ok(s) => then_marshal(core, s, |verified, s| {
                        let mut out = IdentityOpOutcome::ok();
                        if let Some(actor) = verified {
                            let uid = actor.user_id();
                            let gid = s.insert_grant(GrantEntry::SelfGrant(actor))?;
                            out.bool_val = 1;
                            out.primary_grant_id = gid;
                            out.user_id = *uid.as_uuid().as_bytes();
                        }
                        Ok(out)
                    }),
                    Err(mem) => fail_memory(&svc.storage, mem),
                }
            },
        }
    }

    fn store_session_effect(
        &self,
        svc: EffectServices,
        enabled_caps: u32,
        completed_grant_id: u64,
        session_id: Uuid,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let svc_prep = match svc.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&outer_storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_cap_bits(
                    enabled_caps,
                    CAP_SESSIONS,
                    effect_server_identity::CapabilityName::Sessions,
                )?;
                let outcome = svc_prep.grants.take_completed_login(completed_grant_id)?;
                let actor_clone = match &outcome {
                    LoginOutcome::Completed { actor, .. } => actor.clone(),
                    LoginOutcome::Pending(_) | LoginOutcome::Rejected(_) => {
                        return Err(IdentityError::Unauthorized.into());
                    }
                };
                Ok::<_, IdentityStatusOrError>((outcome, actor_clone))
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |(outcome, actor_clone)| {
                let core = identity! {
                    identity: &def,
                    storage: &svc.storage,
                    store_session(outcome, session_id),
                };
                match svc.try_clone() {
                    Ok(svc_out) => effect! {
                        bind;
                        storage: &svc.storage,
                        program: core,
                        body: move |revision| {
                            let actor = actor_clone.clone();
                            match svc_out.try_clone() {
                                Ok(s) => effect_try_sync! {
                                    once;
                                    storage: &svc_out.storage,
                                    body: move || {
                                        let user_id = actor.user_id();
                                        let actor_id =
                                            s.insert_grant(GrantEntry::SelfGrant(actor))?;
                                        let mut out = IdentityOpOutcome::ok();
                                        out.primary_grant_id = actor_id;
                                        out.user_id = *user_id.as_uuid().as_bytes();
                                        out.record_id = *revision.as_bytes();
                                        Ok(out)
                                    },
                                },
                                Err(mem) => fail_memory(&svc_out.storage, mem),
                            }
                        },
                    },
                    Err(mem) => fail_memory(&svc.storage, mem),
                }
            },
        }
    }

    fn authenticate_stored_session_effect(
        &self,
        svc: EffectServices,
        enabled_caps: u32,
        owner: UserId,
        session_id: Uuid,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_cap_bits(
                    enabled_caps,
                    CAP_SESSIONS,
                    effect_server_identity::CapabilityName::Sessions,
                )?;
                Ok::<_, IdentityStatusOrError>((owner, session_id))
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |(owner, session_id)| {
                let core = identity! {
                    identity: &def,
                    storage: &svc.storage,
                    authenticate_stored_session(owner, session_id),
                };
                match svc.try_clone() {
                    Ok(s) => then_marshal(core, s, |maybe, s| {
                        let mut out = IdentityOpOutcome::ok();
                        if let Some(actor) = maybe {
                            let uid = actor.user_id();
                            let gid = s.insert_grant(GrantEntry::SelfGrant(actor))?;
                            out.bool_val = 1;
                            out.primary_grant_id = gid;
                            out.user_id = *uid.as_uuid().as_bytes();
                        }
                        Ok(out)
                    }),
                    Err(mem) => fail_memory(&svc.storage, mem),
                }
            },
        }
    }

    fn revoke_session_effect(
        &self,
        svc: EffectServices,
        enabled_caps: u32,
        grant_id: u64,
        session_id: Uuid,
        expected_revision: Uuid,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let step_storage = match outer_storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&outer_storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_cap_bits(
                    enabled_caps,
                    CAP_SESSIONS,
                    effect_server_identity::CapabilityName::Sessions,
                )?;
                let actor = svc.grants.clone_self_grant(grant_id)?;
                Ok::<_, IdentityStatusOrError>(actor)
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |actor| {
                let core = identity! {
                    identity: &def,
                    storage: &step_storage,
                    revoke_session(actor, session_id, expected_revision),
                };
                effect_map! {
                    storage: &step_storage,
                    program: core,
                    map: |removed| {
                        let mut out = IdentityOpOutcome::ok();
                        out.bool_val = u8::from(removed);
                        out
                    },
                }
            },
        }
    }

    fn issue_antiforgery_effect(
        &self,
        svc: EffectServices,
        enabled_policies: u32,
        headers: http::HeaderMap,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_policy_bits(enabled_policies, POL_BROWSER_CSRF, "browser")?;
                Ok::<_, IdentityStatusOrError>(headers)
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |headers| {
                let resp_eff = identity! {
                    identity: &def,
                    storage: &svc.storage,
                    issue_antiforgery(headers),
                };
                match svc.try_clone() {
                    Ok(svc_out) => effect! {
                        bind;
                        storage: &svc.storage,
                        program: resp_eff,
                        body: move |resp| match svc_out.try_clone() {
                            Ok(s) => {
                                let factory = build_antiforgery_collect_factory(Some((s, resp)));
                                effect_future! {
                                    exit_with_context;
                                    storage: &svc_out.storage,
                                    body: factory,
                                }
                            }
                            Err(mem) => fail_memory(&svc_out.storage, mem),
                        },
                    },
                    Err(mem) => fail_memory(&svc.storage, mem),
                }
            },
        }
    }

    fn validate_antiforgery_effect(
        &self,
        storage: &IdentityConstruction,
        enabled_policies: u32,
        headers: http::HeaderMap,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(storage, mem),
        };
        let step_storage = match storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: storage,
            body: move || {
                check_policy_bits(enabled_policies, POL_BROWSER_CSRF, "browser")?;
                Ok::<_, IdentityStatusOrError>(headers)
            },
        };
        effect! {
            bind;
            storage: storage,
            program: prep,
            body: move |headers| {
                let core = identity! {
                    identity: &def,
                    storage: &step_storage,
                    authorize_once(headers),
                    authorize: run_validate_antiforgery::<B>,
                };
                effect_map! {
                    storage: &step_storage,
                    program: core,
                    map: |()| {
                        let mut out = IdentityOpOutcome::ok();
                        out.bool_val = 1;
                        out
                    },
                }
            },
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn authorize_permission_effect(
        &self,
        svc: EffectServices,
        admin_policies: Arc<AdminPolicyMap>,
        self_lifetime_secs: i64,
        actor_grant_id: u64,
        action: String,
        resource: String,
        target_kind: u8,
        target_id: [u8; 16],
        op_kind: u8,
        make_scope: bool,
        use_recent: bool,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let svc_prep = match svc.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&outer_storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                let actor = if use_recent {
                    AuthorizeActor::Recent(svc_prep.grants.take_recent_self(actor_grant_id)?)
                } else {
                    AuthorizeActor::Ordinary(svc_prep.grants.clone_self_grant(actor_grant_id)?)
                };
                let action_arc: Arc<str> = Arc::from(action);
                let resource_arc: Arc<str> = Arc::from(resource);
                let target = parse_permission_target(target_kind, target_id, &resource_arc)?;
                let operation = parse_permission_operation(op_kind, &action_arc)?;
                Ok::<_, IdentityStatusOrError>((
                    actor,
                    action_arc,
                    resource_arc,
                    target,
                    operation,
                ))
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |(actor, action_arc, resource_arc, target, operation)| {
                let input = AuthorizePermissionInput {
                    actor,
                    action: Arc::clone(&action_arc),
                    resource: Arc::clone(&resource_arc),
                    target,
                    operation,
                    admin_policies: Arc::clone(&admin_policies),
                    self_lifetime_secs,
                    make_scope,
                };
                let core = identity! {
                    identity: &def,
                    storage: &svc.storage,
                    authorize_once(input),
                    authorize: run_authorize_permission::<B>,
                };
                match svc.try_clone() {
                    Ok(svc_out) => effect! {
                        bind;
                        storage: &svc.storage,
                        program: core,
                        body: move |(authorized, revision, expires_at)| {
                            let action_m = Arc::clone(&action_arc);
                            let resource_m = Arc::clone(&resource_arc);
                            match svc_out.try_clone() {
                                Ok(s) => effect_try_sync! {
                                    once;
                                    storage: &svc_out.storage,
                                    body: move || {
                                        let mut out = IdentityOpOutcome::ok();
                                        out.record_id = *revision.as_bytes();
                                        let entry = authorized_grant_to_entry(
                                            authorized,
                                            action_m,
                                            resource_m,
                                            revision,
                                            expires_at,
                                        );
                                        out.primary_grant_id = s.insert_grant(entry)?;
                                        Ok(out)
                                    },
                                },
                                Err(mem) => fail_memory(&svc_out.storage, mem),
                            }
                        },
                    },
                    Err(mem) => fail_memory(&svc.storage, mem),
                }
            },
        }
    }

    fn authorize_policy_effect(
        &self,
        svc: EffectServices,
        actor_grant_id: u64,
        policy: RoleClaimAuthorizationPolicy,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let step_storage = match outer_storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&outer_storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                let actor = svc.grants.clone_self_grant(actor_grant_id)?;
                Ok::<_, IdentityStatusOrError>((actor, policy))
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |(actor, policy)| {
                let core = identity! {
                    identity: &def,
                    storage: &step_storage,
                    authorize_once((actor, policy)),
                    authorize: run_authorize_policy::<B>,
                };
                effect_map! {
                    storage: &step_storage,
                    program: core,
                    map: |allowed| {
                        let mut out = IdentityOpOutcome::ok();
                        out.bool_val = u8::from(allowed);
                        out
                    },
                }
            },
        }
    }

    fn bootstrap_apply_effect(
        &self,
        svc: EffectServices,
        bootstrap_grant_id: u64,
        plan: ParsedBootstrapPlan,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let step_storage = match outer_storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&outer_storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                svc.grants.take_bootstrap(bootstrap_grant_id)?;
                Ok::<_, IdentityStatusOrError>(plan)
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |plan| then_ok(
                &step_storage,
                identity! {
                    identity: &def,
                    storage: &step_storage,
                    invoke_once(plan),
                    native: run_bootstrap_plan::<B>,
                },
            ),
        }
    }

    fn create_role_effect(
        &self,
        svc: EffectServices,
        enabled_caps: u32,
        admin_policies: Arc<AdminPolicyMap>,
        perm_grant_id: u64,
        role_name: String,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let backend = self.backend.clone();
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let svc_prep = match svc.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&outer_storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_cap_bits(
                    enabled_caps,
                    CAP_ADMIN,
                    effect_server_identity::CapabilityName::Roles,
                )?;
                let (grant, action, resource, _revision, expires_at) =
                    svc_prep.grants.take_permission(perm_grant_id)?;
                let parsed = UserName::parse(&role_name)
                    .map_err(|_| IdentityError::Configuration("invalid role name"))?;
                Ok::<_, IdentityStatusOrError>((
                    grant, action, resource, expires_at, parsed, role_name,
                ))
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |(grant, action, resource, expires_at, parsed, role_name)| {
                let exp_act = Arc::clone(&action);
                let exp_res = Arc::clone(&resource);
                let dec_backend = backend.clone();
                let dec_policies = Arc::clone(&admin_policies);
                let decide = move |actor_id: UserId, a: Arc<str>, r: Arc<str>| {
                    let dec_backend = dec_backend.clone();
                    let dec_policies = Arc::clone(&dec_policies);
                    let exp_act = Arc::clone(&exp_act);
                    let exp_res = Arc::clone(&exp_res);
                    async move {
                        evaluate_bridge_admin_decision(
                            &dec_backend,
                            actor_id,
                            &dec_policies,
                            &exp_act,
                            &exp_res,
                            &a,
                            &r,
                            PermissionTarget::Roles,
                            PermissionOperation::RoleCreate,
                            expires_at,
                        )
                        .await
                    }
                };
                let core = identity! {
                    identity: &def,
                    storage: &svc.storage,
                    create_role(grant, action, resource, parsed),
                    decide: decide,
                };
                match svc.try_clone() {
                    Ok(svc_out) => effect! {
                        bind;
                        storage: &svc.storage,
                        program: core,
                        body: move |view| {
                            let fallback = role_name.clone();
                            match svc_out.try_clone() {
                                Ok(s) => effect_try_sync! {
                                    once;
                                    storage: &svc_out.storage,
                                    body: move || {
                                        let mut out = IdentityOpOutcome::ok();
                                        out.record_id = *view.id.as_uuid().as_bytes();
                                        let name_bytes = view.name.map_or_else(
                                            || fallback.into_bytes(),
                                            String::into_bytes,
                                        );
                                        out.result_handle = s.alloc_result(
                                            IdentityResultBuf::single(name_bytes, false),
                                        )?;
                                        Ok(out)
                                    },
                                },
                                Err(mem) => fail_memory(&svc_out.storage, mem),
                            }
                        },
                    },
                    Err(mem) => fail_memory(&svc.storage, mem),
                }
            },
        }
    }

    fn rename_role_effect(
        &self,
        svc: EffectServices,
        enabled_caps: u32,
        admin_policies: Arc<AdminPolicyMap>,
        role_grant_id: u64,
        new_name: String,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let backend = self.backend.clone();
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let svc_prep = match svc.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&outer_storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_cap_bits(
                    enabled_caps,
                    CAP_ADMIN,
                    effect_server_identity::CapabilityName::Roles,
                )?;
                let (grant, role_id, action, resource, _revision, expires_at) =
                    svc_prep.grants.take_role(role_grant_id)?;
                let parsed = UserName::parse(&new_name)
                    .map_err(|_| IdentityError::Configuration("invalid role name"))?;
                Ok::<_, IdentityStatusOrError>((
                    grant, role_id, action, resource, expires_at, parsed, new_name,
                ))
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |(grant, role_id, action, resource, expires_at, parsed, new_name)| {
                let dec_backend = backend.clone();
                let dec_policies = Arc::clone(&admin_policies);
                let decide = move |actor_id: UserId, a: Arc<str>, r: Arc<str>| {
                    let dec_backend = dec_backend.clone();
                    let dec_policies = Arc::clone(&dec_policies);
                    let exp_act = Arc::clone(&action);
                    let exp_res = Arc::clone(&resource);
                    async move {
                        evaluate_bridge_admin_decision(
                            &dec_backend,
                            actor_id,
                            &dec_policies,
                            &exp_act,
                            &exp_res,
                            &a,
                            &r,
                            PermissionTarget::Role(role_id),
                            PermissionOperation::RoleRename,
                            expires_at,
                        )
                        .await
                    }
                };
                let core = identity! {
                    identity: &def,
                    storage: &svc.storage,
                    rename_role(grant, parsed),
                    decide: decide,
                };
                match svc.try_clone() {
                    Ok(svc_out) => effect! {
                        bind;
                        storage: &svc.storage,
                        program: core,
                        body: move |view| {
                            let fallback = new_name.clone();
                            match svc_out.try_clone() {
                                Ok(s) => effect_try_sync! {
                                    once;
                                    storage: &svc_out.storage,
                                    body: move || {
                                        let mut out = IdentityOpOutcome::ok();
                                        out.record_id = *view.id.as_uuid().as_bytes();
                                        let name_bytes = view.name.map_or_else(
                                            || fallback.into_bytes(),
                                            String::into_bytes,
                                        );
                                        out.result_handle = s.alloc_result(
                                            IdentityResultBuf::single(name_bytes, false),
                                        )?;
                                        Ok(out)
                                    },
                                },
                                Err(mem) => fail_memory(&svc_out.storage, mem),
                            }
                        },
                    },
                    Err(mem) => fail_memory(&svc.storage, mem),
                }
            },
        }
    }

    fn delete_role_effect(
        &self,
        svc: EffectServices,
        enabled_caps: u32,
        admin_policies: Arc<AdminPolicyMap>,
        role_grant_id: u64,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let backend = self.backend.clone();
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let step_storage = match outer_storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&outer_storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_cap_bits(
                    enabled_caps,
                    CAP_ADMIN,
                    effect_server_identity::CapabilityName::Roles,
                )?;
                let (grant, role_id, action, resource, _revision, expires_at) =
                    svc.grants.take_role(role_grant_id)?;
                Ok::<_, IdentityStatusOrError>((grant, role_id, action, resource, expires_at))
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |(grant, role_id, action, resource, expires_at)| {
                let dec_backend = backend.clone();
                let dec_policies = Arc::clone(&admin_policies);
                let decide = move |actor_id: UserId, a: Arc<str>, r: Arc<str>| {
                    let dec_backend = dec_backend.clone();
                    let dec_policies = Arc::clone(&dec_policies);
                    let exp_act = Arc::clone(&action);
                    let exp_res = Arc::clone(&resource);
                    async move {
                        evaluate_bridge_admin_decision(
                            &dec_backend,
                            actor_id,
                            &dec_policies,
                            &exp_act,
                            &exp_res,
                            &a,
                            &r,
                            PermissionTarget::Role(role_id),
                            PermissionOperation::RoleDelete,
                            expires_at,
                        )
                        .await
                    }
                };
                then_ok(
                    &step_storage,
                    identity! {
                        identity: &def,
                        storage: &step_storage,
                        delete_role(grant),
                        decide: decide,
                    },
                )
            },
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn mutate_role_claim_effect(
        &self,
        svc: EffectServices,
        enabled_caps: u32,
        admin_policies: Arc<AdminPolicyMap>,
        role_grant_id: u64,
        claim_type: String,
        claim_value: String,
        add: bool,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let backend = self.backend.clone();
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let step_storage = match outer_storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&outer_storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_cap_bits(
                    enabled_caps,
                    CAP_ADMIN,
                    effect_server_identity::CapabilityName::Roles,
                )?;
                let (grant, role_id, action, resource, _revision, expires_at) =
                    svc.grants.take_role(role_grant_id)?;
                let ct = ClaimType::parse(&claim_type)
                    .map_err(|_| IdentityError::Configuration("invalid claim type"))?;
                let cv = ClaimValue::parse(&claim_value)
                    .map_err(|_| IdentityError::Configuration("invalid claim value"))?;
                let claim = IdentityClaim::new(ct, cv);
                Ok::<_, IdentityStatusOrError>((
                    grant, role_id, action, resource, expires_at, claim,
                ))
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |(grant, role_id, action, resource, expires_at, claim)| {
                let op = if add {
                    PermissionOperation::RoleClaimAdd
                } else {
                    PermissionOperation::RoleClaimRemove
                };
                let dec_backend = backend.clone();
                let dec_policies = Arc::clone(&admin_policies);
                let decide = move |actor_id: UserId, a: Arc<str>, r: Arc<str>| {
                    let dec_backend = dec_backend.clone();
                    let dec_policies = Arc::clone(&dec_policies);
                    let exp_act = Arc::clone(&action);
                    let exp_res = Arc::clone(&resource);
                    let op_c = op.clone();
                    async move {
                        evaluate_bridge_admin_decision(
                            &dec_backend,
                            actor_id,
                            &dec_policies,
                            &exp_act,
                            &exp_res,
                            &a,
                            &r,
                            PermissionTarget::Role(role_id),
                            op_c,
                            expires_at,
                        )
                        .await
                    }
                };
                let core = if add {
                    identity! {
                        identity: &def,
                        storage: &step_storage,
                        add_role_claim(grant, claim),
                        decide: decide,
                    }
                } else {
                    identity! {
                        identity: &def,
                        storage: &step_storage,
                        remove_role_claim(grant, claim),
                        decide: decide,
                    }
                };
                then_ok(&step_storage, core)
            },
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn mutate_account_role_effect(
        &self,
        svc: EffectServices,
        enabled_caps: u32,
        admin_policies: Arc<AdminPolicyMap>,
        perm_grant_id: u64,
        target_user: UserId,
        role_name: String,
        add: bool,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let backend = self.backend.clone();
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let step_storage = match outer_storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&outer_storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_cap_bits(
                    enabled_caps,
                    CAP_ADMIN,
                    effect_server_identity::CapabilityName::Roles,
                )?;
                let (grant, action, resource, _revision, expires_at) =
                    svc.grants.take_permission(perm_grant_id)?;
                Ok::<_, IdentityStatusOrError>((grant, action, resource, expires_at, role_name))
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |(grant, action, resource, expires_at, role_name)| {
                let exp_act = Arc::clone(&action);
                let exp_res = Arc::clone(&resource);
                let op = if add {
                    PermissionOperation::MembershipAdd
                } else {
                    PermissionOperation::MembershipRemove
                };
                let dec_backend = backend.clone();
                let dec_policies = Arc::clone(&admin_policies);
                let decide = move |actor_id: UserId, a: Arc<str>, r: Arc<str>| {
                    let dec_backend = dec_backend.clone();
                    let dec_policies = Arc::clone(&dec_policies);
                    let exp_act = Arc::clone(&exp_act);
                    let exp_res = Arc::clone(&exp_res);
                    let op_c = op.clone();
                    async move {
                        evaluate_bridge_admin_decision(
                            &dec_backend,
                            actor_id,
                            &dec_policies,
                            &exp_act,
                            &exp_res,
                            &a,
                            &r,
                            PermissionTarget::Account(target_user),
                            op_c,
                            expires_at,
                        )
                        .await
                    }
                };
                let core = if add {
                    identity! {
                        identity: &def,
                        storage: &step_storage,
                        add_account_to_role(grant, action, resource, target_user, role_name),
                        decide: decide,
                    }
                } else {
                    identity! {
                        identity: &def,
                        storage: &step_storage,
                        remove_account_from_role(grant, action, resource, target_user, role_name),
                        decide: decide,
                    }
                };
                then_ok(&step_storage, core)
            },
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn mutate_user_claim_effect(
        &self,
        svc: EffectServices,
        enabled_caps: u32,
        admin_policies: Arc<AdminPolicyMap>,
        perm_grant_id: u64,
        target_user: UserId,
        claim_type: String,
        claim_value: String,
        add: bool,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let backend = self.backend.clone();
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let step_storage = match outer_storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&outer_storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_cap_bits(
                    enabled_caps,
                    CAP_ADMIN,
                    effect_server_identity::CapabilityName::Roles,
                )?;
                let (grant, action, resource, _revision, expires_at) =
                    svc.grants.take_permission(perm_grant_id)?;
                let ct = ClaimType::parse(&claim_type)
                    .map_err(|_| IdentityError::Configuration("invalid claim type"))?;
                let cv = ClaimValue::parse(&claim_value)
                    .map_err(|_| IdentityError::Configuration("invalid claim value"))?;
                let claim = IdentityClaim::new(ct, cv);
                Ok::<_, IdentityStatusOrError>((grant, action, resource, expires_at, claim))
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |(grant, action, resource, expires_at, claim)| {
                let exp_act = Arc::clone(&action);
                let exp_res = Arc::clone(&resource);
                let dec_backend = backend.clone();
                let dec_policies = Arc::clone(&admin_policies);
                let decide = move |actor_id: UserId, a: Arc<str>, r: Arc<str>| {
                    let dec_backend = dec_backend.clone();
                    let dec_policies = Arc::clone(&dec_policies);
                    let exp_act = Arc::clone(&exp_act);
                    let exp_res = Arc::clone(&exp_res);
                    async move {
                        evaluate_bridge_admin_decision(
                            &dec_backend,
                            actor_id,
                            &dec_policies,
                            &exp_act,
                            &exp_res,
                            &a,
                            &r,
                            PermissionTarget::Account(target_user),
                            PermissionOperation::AccountMutation,
                            expires_at,
                        )
                        .await
                    }
                };
                let account_action = AccountAction {
                    operation: PermissionOperation::AccountMutation,
                    action,
                    resource,
                };
                then_ok(
                    &step_storage,
                    identity! {
                        identity: &def,
                        storage: &step_storage,
                        administer_account(grant, account_action, target_user, (claim, add)),
                        decide: decide,
                        operation: run_mutate_user_claim_op::<B>,
                    },
                )
            },
        }
    }

    fn accounts_page_effect(
        &self,
        svc: EffectServices,
        enabled_caps: u32,
        admin_policies: Arc<AdminPolicyMap>,
        scope_grant_id: u64,
        limit: u16,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let backend = self.backend.clone();
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let svc_prep = match svc.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&outer_storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_cap_bits(
                    enabled_caps,
                    CAP_ADMIN,
                    effect_server_identity::CapabilityName::Queries,
                )?;
                let lim = NonZeroU16::new(limit)
                    .ok_or(IdentityError::Configuration("page limit"))?;
                let (scope, action, resource, _revision, expires_at) =
                    svc_prep.grants.take_scope(scope_grant_id)?;
                Ok::<_, IdentityStatusOrError>((scope, action, resource, expires_at, lim))
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |(scope, action, resource, expires_at, lim)| {
                let dec_backend = backend.clone();
                let dec_policies = Arc::clone(&admin_policies);
                let decide = move |actor_id: UserId, a: Arc<str>, r: Arc<str>| {
                    let dec_backend = dec_backend.clone();
                    let dec_policies = Arc::clone(&dec_policies);
                    let exp_act = Arc::clone(&action);
                    let exp_res = Arc::clone(&resource);
                    async move {
                        evaluate_bridge_admin_decision(
                            &dec_backend,
                            actor_id,
                            &dec_policies,
                            &exp_act,
                            &exp_res,
                            &a,
                            &r,
                            PermissionTarget::Accounts,
                            PermissionOperation::AccountsRead,
                            expires_at,
                        )
                        .await
                    }
                };
                let allow_backend = backend.clone();
                let allow_policies = Arc::clone(&admin_policies);
                let allow = move |actor_id: UserId, _target: UserId| {
                    let allow_backend = allow_backend.clone();
                    let allow_policies = Arc::clone(&allow_policies);
                    async move {
                        evaluate_bridge_page_allow(
                            &allow_backend,
                            actor_id,
                            &allow_policies,
                            PermissionOperation::AccountsRead,
                        )
                        .await
                    }
                };
                let core = identity! {
                    identity: &def,
                    storage: &svc.storage,
                    accounts_page(scope, None, lim),
                    decide: decide,
                    allow: allow,
                };
                match svc.try_clone() {
                    Ok(s) => then_marshal(core, s, |page, s| {
                        let names_field = format_joined_regional(
                            s,
                            page.accounts.iter().filter_map(|a| a.user_name.as_deref()),
                            ",",
                        )?;
                        let mut out = IdentityOpOutcome::ok();
                        out.aux_u64 = page.accounts.len() as u64;
                        out.result_handle =
                            s.alloc_result(IdentityResultBuf::single_field(names_field, false))?;
                        Ok(out)
                    }),
                    Err(mem) => fail_memory(&svc.storage, mem),
                }
            },
        }
    }

    fn roles_page_effect(
        &self,
        svc: EffectServices,
        enabled_caps: u32,
        admin_policies: Arc<AdminPolicyMap>,
        scope_grant_id: u64,
        limit: u16,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let backend = self.backend.clone();
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let svc_prep = match svc.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&outer_storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_cap_bits(
                    enabled_caps,
                    CAP_ADMIN,
                    effect_server_identity::CapabilityName::Roles,
                )?;
                let lim = NonZeroU16::new(limit)
                    .ok_or(IdentityError::Configuration("page limit"))?;
                let (scope, action, resource, _revision, expires_at) =
                    svc_prep.grants.take_scope(scope_grant_id)?;
                Ok::<_, IdentityStatusOrError>((scope, action, resource, expires_at, lim))
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |(scope, action, resource, expires_at, lim)| {
                let dec_backend = backend.clone();
                let dec_policies = Arc::clone(&admin_policies);
                let decide = move |actor_id: UserId, a: Arc<str>, r: Arc<str>| {
                    let dec_backend = dec_backend.clone();
                    let dec_policies = Arc::clone(&dec_policies);
                    let exp_act = Arc::clone(&action);
                    let exp_res = Arc::clone(&resource);
                    async move {
                        evaluate_bridge_admin_decision(
                            &dec_backend,
                            actor_id,
                            &dec_policies,
                            &exp_act,
                            &exp_res,
                            &a,
                            &r,
                            PermissionTarget::Roles,
                            PermissionOperation::RolesRead,
                            expires_at,
                        )
                        .await
                    }
                };
                let allow_backend = backend.clone();
                let allow_policies = Arc::clone(&admin_policies);
                let allow = move |actor_id: UserId, _role: RoleId| {
                    let allow_backend = allow_backend.clone();
                    let allow_policies = Arc::clone(&allow_policies);
                    async move {
                        evaluate_bridge_page_allow(
                            &allow_backend,
                            actor_id,
                            &allow_policies,
                            PermissionOperation::RolesRead,
                        )
                        .await
                    }
                };
                let core = identity! {
                    identity: &def,
                    storage: &svc.storage,
                    roles_page(scope, None, lim),
                    decide: decide,
                    allow: allow,
                };
                match svc.try_clone() {
                    Ok(s) => then_marshal(core, s, |page, s| {
                        let names_field = format_joined_regional(
                            s,
                            page.roles.iter().filter_map(|r| r.name.as_deref()),
                            ",",
                        )?;
                        let mut out = IdentityOpOutcome::ok();
                        out.aux_u64 = page.roles.len() as u64;
                        out.result_handle =
                            s.alloc_result(IdentityResultBuf::single_field(names_field, false))?;
                        Ok(out)
                    }),
                    Err(mem) => fail_memory(&svc.storage, mem),
                }
            },
        }
    }

    fn reset_authenticator_effect(
        &self,
        svc: EffectServices,
        enabled_policies: u32,
        recent_grant_id: u64,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let svc_prep = match svc.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&outer_storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_policy_bits(enabled_policies, POL_MFA, "authenticator")?;
                let grant = svc_prep.grants.take_recent_self(recent_grant_id)?;
                Ok::<_, IdentityStatusOrError>(grant)
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |grant| {
                let core = identity! {
                    identity: &def,
                    storage: &svc.storage,
                    reset_authenticator(grant),
                };
                match svc.try_clone() {
                    Ok(s) => then_marshal(core, s, |key, s| {
                        let mut out = IdentityOpOutcome::ok();
                        out.result_handle = s.alloc_result(IdentityResultBuf::single(
                            key.as_str().as_bytes().to_vec(),
                            true,
                        ))?;
                        Ok(out)
                    }),
                    Err(mem) => fail_memory(&svc.storage, mem),
                }
            },
        }
    }

    fn enable_authenticator_effect(
        &self,
        svc: EffectServices,
        enabled_policies: u32,
        recent_grant_id: u64,
        code: String,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let step_storage = match outer_storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&outer_storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_policy_bits(enabled_policies, POL_MFA, "authenticator")?;
                let grant = svc.grants.take_recent_self(recent_grant_id)?;
                Ok::<_, IdentityStatusOrError>((grant, code))
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |(grant, code)| then_ok(
                &step_storage,
                identity! {
                    identity: &def,
                    storage: &step_storage,
                    enable_authenticator(grant, code),
                },
            ),
        }
    }

    fn disable_two_factor_effect(
        &self,
        svc: EffectServices,
        enabled_policies: u32,
        recent_grant_id: u64,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let step_storage = match outer_storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&outer_storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_policy_bits(enabled_policies, POL_MFA, "authenticator")?;
                let grant = svc.grants.take_recent_self(recent_grant_id)?;
                Ok::<_, IdentityStatusOrError>(grant)
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |grant| then_ok(
                &step_storage,
                identity! {
                    identity: &def,
                    storage: &step_storage,
                    disable_two_factor(grant),
                },
            ),
        }
    }

    fn regenerate_recovery_codes_effect(
        &self,
        svc: EffectServices,
        enabled_policies: u32,
        recent_grant_id: u64,
        count: usize,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let svc_prep = match svc.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&outer_storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_policy_bits(enabled_policies, POL_MFA, "authenticator")?;
                let nz = NonZeroUsize::new(count)
                    .ok_or(IdentityError::Configuration("recovery code count"))?;
                let grant = svc_prep.grants.take_recent_self(recent_grant_id)?;
                Ok::<_, IdentityStatusOrError>((grant, nz))
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |(grant, nz)| {
                let core = identity! {
                    identity: &def,
                    storage: &svc.storage,
                    regenerate_recovery_codes(grant, nz),
                };
                match svc.try_clone() {
                    Ok(s) => then_marshal(core, s, |codes, s| {
                        let codes_field = format_joined_regional(
                            s,
                            codes.iter().map(RecoveryCode::as_str),
                            "\n",
                        )?;
                        let mut out = IdentityOpOutcome::ok();
                        out.aux_u64 = codes.len() as u64;
                        out.result_handle =
                            s.alloc_result(IdentityResultBuf::single_field(codes_field, true))?;
                        Ok(out)
                    }),
                    Err(mem) => fail_memory(&svc.storage, mem),
                }
            },
        }
    }

    fn complete_authenticator_effect(
        &self,
        svc: EffectServices,
        enabled_policies: u32,
        pending_grant_id: u64,
        code: String,
        persistent: bool,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let svc_prep = match svc.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&outer_storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_policy_bits(enabled_policies, POL_MFA, "authenticator")?;
                let pending = svc_prep.grants.take_pending_login(pending_grant_id)?;
                Ok::<_, IdentityStatusOrError>((pending, code))
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |(pending, code)| {
                let program = identity! {
                    identity: &def,
                    storage: &svc.storage,
                    complete_authenticator(AuthenticatorCompletion {
                        pending,
                        code,
                        persistent,
                    }),
                };
                match svc.try_clone() {
                    Ok(s) => {
                        then_marshal(program, s, |outcome, s| project_login_outcome(s, outcome))
                    }
                    Err(mem) => fail_memory(&svc.storage, mem),
                }
            },
        }
    }

    fn complete_recovery_code_effect(
        &self,
        svc: EffectServices,
        enabled_policies: u32,
        pending_grant_id: u64,
        recovery_code: String,
        persistent: bool,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let svc_prep = match svc.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&outer_storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_policy_bits(enabled_policies, POL_MFA, "authenticator")?;
                let pending = svc_prep.grants.take_pending_login(pending_grant_id)?;
                let code = RecoveryCode::parse(recovery_code)
                    .map_err(|_| IdentityError::Configuration("invalid recovery code"))?;
                Ok::<_, IdentityStatusOrError>((pending, code))
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |(pending, code)| {
                let core = identity! {
                    identity: &def,
                    storage: &svc.storage,
                    complete_recovery_code(RecoveryCodeCompletion {
                        pending,
                        code,
                        persistent,
                    }),
                };
                match svc.try_clone() {
                    Ok(s) => then_marshal(core, s, |outcome, s| project_login_outcome(s, outcome)),
                    Err(mem) => fail_memory(&svc.storage, mem),
                }
            },
        }
    }

    fn retain_pending_browser_effect(
        &self,
        svc: EffectServices,
        enabled_policies: u32,
        pending_grant_id: u64,
        headers: http::HeaderMap,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let step_storage = match outer_storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&outer_storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_policy_bits(enabled_policies, POL_BROWSER_CSRF, "browser")?;
                let pending = svc.grants.take_pending_login(pending_grant_id)?;
                Ok::<_, IdentityStatusOrError>((pending, headers))
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |(pending, headers)| then_ok(
                &step_storage,
                identity! {
                    identity: &def,
                    storage: &step_storage,
                    retain_pending_browser(pending, headers),
                },
            ),
        }
    }

    fn resume_pending_browser_effect(
        &self,
        svc: EffectServices,
        enabled_policies: u32,
        headers: http::HeaderMap,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_policy_bits(enabled_policies, POL_BROWSER_CSRF, "browser")?;
                Ok::<_, IdentityStatusOrError>(headers)
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |headers| {
                let core = identity! {
                    identity: &def,
                    storage: &svc.storage,
                    resume_pending_browser(headers),
                };
                match svc.try_clone() {
                    Ok(s) => then_marshal(core, s, |resumed, s| {
                        let mut out = IdentityOpOutcome::ok();
                        if let Some(pending) = resumed {
                            out.bool_val = 1;
                            out.primary_grant_id =
                                s.insert_grant(GrantEntry::PendingLogin(pending))?;
                        }
                        Ok(out)
                    }),
                    Err(mem) => fail_memory(&svc.storage, mem),
                }
            },
        }
    }

    fn begin_passkey_enrollment_effect(
        &self,
        svc: EffectServices,
        enabled_policies: u32,
        recent_grant_id: u64,
        origin: Option<String>,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let svc_prep = match svc.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&outer_storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_policy_bits(enabled_policies, POL_PASSKEYS, "passkeys")?;
                let grant = svc_prep.grants.take_recent_self(recent_grant_id)?;
                Ok::<_, IdentityStatusOrError>((grant, origin))
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |(grant, origin)| {
                let core = identity! {
                    identity: &def,
                    storage: &svc.storage,
                    begin_passkey_enrollment(grant, origin),
                };
                match svc.try_clone() {
                    Ok(s) => then_marshal(core, s, |(enrollment, options), s| {
                        let options_json = serialize_creation_options(options.as_ref()).map_err(
                            |st| {
                                let http = if st == IdentityStatus::Invalid {
                                    400
                                } else {
                                    500
                                };
                                IdentityStatusOrError::Status(st, http)
                            },
                        )?;
                        let (gid, res_ptr) = s.insert_grant_with_result(
                            GrantEntry::Enrollment {
                                grant: enrollment,
                                options_json: options_json.clone(),
                            },
                            IdentityResultBuf::single(options_json.into_bytes(), false),
                        )?;
                        let mut out = IdentityOpOutcome::ok();
                        out.primary_grant_id = gid;
                        out.result_handle = res_ptr;
                        Ok(out)
                    }),
                    Err(mem) => fail_memory(&svc.storage, mem),
                }
            },
        }
    }

    fn enroll_passkey_effect(
        &self,
        svc: EffectServices,
        enabled_policies: u32,
        enrollment_grant_id: u64,
        response_json: String,
        name: Option<String>,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let step_storage = match outer_storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&outer_storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_policy_bits(enabled_policies, POL_PASSKEYS, "passkeys")?;
                let grant = svc.grants.take_enrollment(enrollment_grant_id)?;
                let response = parse_registration_response(&response_json).ok_or(
                    IdentityError::Configuration("invalid passkey registration json"),
                )?;
                let passkey_name = match name {
                    Some(n) if !n.trim().is_empty() => Some(
                        PasskeyName::parse(n)
                            .map_err(|_| IdentityError::Configuration("invalid passkey name"))?,
                    ),
                    Some(_) | None => None,
                };
                Ok::<_, IdentityStatusOrError>((grant, response, passkey_name))
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |(grant, response, passkey_name)| then_ok(
                &step_storage,
                identity! {
                    identity: &def,
                    storage: &step_storage,
                    enroll_passkey(PasskeyEnrollment {
                        grant,
                        response,
                        name: passkey_name,
                    }),
                },
            ),
        }
    }

    fn passkey_login_options_effect(
        &self,
        svc: EffectServices,
        enabled_policies: u32,
        origin: Option<String>,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_policy_bits(enabled_policies, POL_PASSKEYS, "passkeys")?;
                Ok::<_, IdentityStatusOrError>(origin)
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |origin| {
                let core = identity! {
                    identity: &def,
                    storage: &svc.storage,
                    passkey_login_options(origin),
                };
                match svc.try_clone() {
                    Ok(s) => then_marshal(core, s, |options, s| {
                        let json = serialize_request_options(&options).map_err(|st| {
                            let http = if st == IdentityStatus::Invalid {
                                400
                            } else {
                                500
                            };
                            IdentityStatusOrError::Status(st, http)
                        })?;
                        let mut out = IdentityOpOutcome::ok();
                        out.result_handle =
                            s.alloc_result(IdentityResultBuf::single(json.into_bytes(), false))?;
                        Ok(out)
                    }),
                    Err(mem) => fail_memory(&svc.storage, mem),
                }
            },
        }
    }

    fn passkey_login_effect(
        &self,
        svc: EffectServices,
        enabled_policies: u32,
        response_json: String,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_policy_bits(enabled_policies, POL_PASSKEYS, "passkeys")?;
                let response = parse_assertion_response(&response_json).ok_or(
                    IdentityError::Configuration("invalid passkey assertion json"),
                )?;
                Ok::<_, IdentityStatusOrError>(response)
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |response| {
                let core = identity! {
                    identity: &def,
                    storage: &svc.storage,
                    passkey_login(response),
                };
                match svc.try_clone() {
                    Ok(s) => then_marshal(core, s, |outcome, s| project_login_outcome(s, outcome)),
                    Err(mem) => fail_memory(&svc.storage, mem),
                }
            },
        }
    }

    fn remove_passkey_effect(
        &self,
        svc: EffectServices,
        enabled_policies: u32,
        recent_grant_id: u64,
        credential_id_bytes: Vec<u8>,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let step_storage = match outer_storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&outer_storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_policy_bits(enabled_policies, POL_PASSKEYS, "passkeys")?;
                let grant = svc.grants.take_recent_self(recent_grant_id)?;
                let cred_id = PasskeyCredentialId::parse(credential_id_bytes)
                    .map_err(|_| IdentityError::Configuration("invalid passkey credential id"))?;
                Ok::<_, IdentityStatusOrError>((grant, cred_id))
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |(grant, cred_id)| then_ok(
                &step_storage,
                identity! {
                    identity: &def,
                    storage: &step_storage,
                    remove_passkey(grant, cred_id),
                },
            ),
        }
    }

    fn verify_external_effect(
        &self,
        svc: EffectServices,
        enabled_caps: u32,
        evidence: BridgeExternalEvidence,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_cap_bits(
                    enabled_caps,
                    CAP_EXTERNAL,
                    effect_server_identity::CapabilityName::Accounts,
                )?;
                Ok::<_, IdentityStatusOrError>(evidence)
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |evidence| {
                let core = identity! {
                    identity: &def,
                    storage: &svc.storage,
                    verify_external(evidence),
                };
                match svc.try_clone() {
                    Ok(s) => then_marshal(core, s, |verified, s| {
                        let mut out = IdentityOpOutcome::ok();
                        if let Some(grant) = verified {
                            out.bool_val = 1;
                            out.primary_grant_id =
                                s.insert_grant(GrantEntry::VerifiedExternal(grant))?;
                        }
                        Ok(out)
                    }),
                    Err(mem) => fail_memory(&svc.storage, mem),
                }
            },
        }
    }

    fn external_login_effect(
        &self,
        svc: EffectServices,
        enabled_caps: u32,
        external_grant_id: u64,
        persistent: bool,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let svc_prep = match svc.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&outer_storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_cap_bits(
                    enabled_caps,
                    CAP_EXTERNAL,
                    effect_server_identity::CapabilityName::Accounts,
                )?;
                let grant = svc_prep.grants.take_verified_external(external_grant_id)?;
                Ok::<_, IdentityStatusOrError>(grant)
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |grant| {
                let core = identity! {
                    identity: &def,
                    storage: &svc.storage,
                    external_login(grant, persistent),
                };
                match svc.try_clone() {
                    Ok(s) => then_marshal(core, s, |outcome, s| project_login_outcome(s, outcome)),
                    Err(mem) => fail_memory(&svc.storage, mem),
                }
            },
        }
    }

    fn link_external_effect(
        &self,
        svc: EffectServices,
        enabled_caps: u32,
        recent_grant_id: u64,
        external_grant_id: u64,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let step_storage = match outer_storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&outer_storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_cap_bits(
                    enabled_caps,
                    CAP_EXTERNAL,
                    effect_server_identity::CapabilityName::Accounts,
                )?;
                let recent = svc.grants.take_recent_self(recent_grant_id)?;
                let external = svc.grants.take_verified_external(external_grant_id)?;
                Ok::<_, IdentityStatusOrError>((recent, external))
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |(recent, external)| then_ok(
                &step_storage,
                identity! {
                    identity: &def,
                    storage: &step_storage,
                    link_external(recent, external),
                },
            ),
        }
    }

    fn unlink_external_effect(
        &self,
        svc: EffectServices,
        enabled_caps: u32,
        recent_grant_id: u64,
        provider: String,
        provider_key: String,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let step_storage = match outer_storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&outer_storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_cap_bits(
                    enabled_caps,
                    CAP_EXTERNAL,
                    effect_server_identity::CapabilityName::Accounts,
                )?;
                let recent = svc.grants.take_recent_self(recent_grant_id)?;
                let lp = LoginProvider::parse(provider)
                    .map_err(|_| IdentityError::Configuration("invalid login provider"))?;
                let pk = ProviderKey::parse(provider_key)
                    .map_err(|_| IdentityError::Configuration("invalid provider key"))?;
                Ok::<_, IdentityStatusOrError>((recent, lp, pk))
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |(recent, lp, pk)| then_ok(
                &step_storage,
                identity! {
                    identity: &def,
                    storage: &step_storage,
                    unlink_external(recent, lp, pk),
                },
            ),
        }
    }

    fn set_email_effect(
        &self,
        svc: EffectServices,
        enabled_caps: u32,
        recent_grant_id: u64,
        email: Option<String>,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let step_storage = match outer_storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&outer_storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_cap_bits(
                    enabled_caps,
                    CAP_CONTACT,
                    effect_server_identity::CapabilityName::Accounts,
                )?;
                let grant = svc.grants.take_recent_self(recent_grant_id)?;
                let parsed = match email {
                    Some(e) if !e.is_empty() => Some(
                        EmailAddress::parse(e)
                            .map_err(|_| IdentityError::Configuration("invalid email"))?,
                    ),
                    Some(_) | None => None,
                };
                Ok::<_, IdentityStatusOrError>((grant, parsed))
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |(grant, parsed)| {
                let core = identity! {
                    identity: &def,
                    storage: &step_storage,
                    set_email(grant, parsed),
                };
                effect_map! {
                    storage: &step_storage,
                    program: core,
                    map: |view| {
                        let mut out = IdentityOpOutcome::ok();
                        out.user_id = *view.id.as_uuid().as_bytes();
                        out
                    },
                }
            },
        }
    }

    fn email_confirmation_token_effect(
        &self,
        svc: EffectServices,
        enabled_caps: u32,
        grant_id: u64,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let svc_prep = match svc.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&outer_storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_cap_bits(
                    enabled_caps,
                    CAP_CONTACT,
                    effect_server_identity::CapabilityName::Accounts,
                )?;
                let actor = svc_prep.grants.clone_self_grant(grant_id)?;
                Ok::<_, IdentityStatusOrError>(actor)
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |actor| {
                let core = identity! {
                    identity: &def,
                    storage: &svc.storage,
                    email_confirmation_token(actor),
                };
                match svc.try_clone() {
                    Ok(s) => then_marshal(core, s, |token, s| {
                        let mut out = IdentityOpOutcome::ok();
                        out.result_handle =
                            s.alloc_result(IdentityResultBuf::single(token.into_bytes(), true))?;
                        Ok(out)
                    }),
                    Err(mem) => fail_memory(&svc.storage, mem),
                }
            },
        }
    }

    fn confirm_email_effect(
        &self,
        storage: &IdentityConstruction,
        enabled_caps: u32,
        user_id: UserId,
        token: String,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(storage, mem),
        };
        let step_storage = match storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: storage,
            body: move || {
                check_cap_bits(
                    enabled_caps,
                    CAP_CONTACT,
                    effect_server_identity::CapabilityName::Accounts,
                )?;
                Ok::<_, IdentityStatusOrError>((user_id, token))
            },
        };
        effect! {
            bind;
            storage: storage,
            program: prep,
            body: move |(user_id, token)| then_ok(
                &step_storage,
                identity! {
                    identity: &def,
                    storage: &step_storage,
                    confirm_email(user_id, token),
                },
            ),
        }
    }

    fn set_phone_number_effect(
        &self,
        svc: EffectServices,
        enabled_caps: u32,
        recent_grant_id: u64,
        phone: Option<String>,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let step_storage = match outer_storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&outer_storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_cap_bits(
                    enabled_caps,
                    CAP_CONTACT,
                    effect_server_identity::CapabilityName::Accounts,
                )?;
                let grant = svc.grants.take_recent_self(recent_grant_id)?;
                let parsed = match phone {
                    Some(p) if !p.is_empty() => Some(
                        PhoneNumber::parse(p)
                            .map_err(|_| IdentityError::Configuration("invalid phone number"))?,
                    ),
                    Some(_) | None => None,
                };
                Ok::<_, IdentityStatusOrError>((grant, parsed))
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |(grant, parsed)| {
                let core = identity! {
                    identity: &def,
                    storage: &step_storage,
                    set_phone_number(grant, parsed),
                };
                effect_map! {
                    storage: &step_storage,
                    program: core,
                    map: |view| {
                        let mut out = IdentityOpOutcome::ok();
                        out.user_id = *view.id.as_uuid().as_bytes();
                        out
                    },
                }
            },
        }
    }

    fn update_preferences_effect(
        &self,
        svc: EffectServices,
        enabled_caps: u32,
        grant_id: u64,
        key: Uuid,
        expected: Option<Uuid>,
        payload: Vec<u8>,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let step_storage = match outer_storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&outer_storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_cap_bits(
                    enabled_caps,
                    CAP_CONSENT,
                    effect_server_identity::CapabilityName::Consent,
                )?;
                let actor = svc.grants.clone_self_grant(grant_id)?;
                Ok::<_, IdentityStatusOrError>((actor, payload))
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |(actor, payload)| {
                let core = identity! {
                    identity: &def,
                    storage: &step_storage,
                    update_preferences(actor, key, expected, None, payload),
                };
                effect_map! {
                    storage: &step_storage,
                    program: core,
                    map: |rev| {
                        let mut out = IdentityOpOutcome::ok();
                        out.record_id = *rev.as_bytes();
                        out
                    },
                }
            },
        }
    }

    fn preferences_effect(
        &self,
        svc: EffectServices,
        enabled_caps: u32,
        grant_id: u64,
        key: Uuid,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let svc_prep = match svc.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&outer_storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_cap_bits(
                    enabled_caps,
                    CAP_CONSENT,
                    effect_server_identity::CapabilityName::Consent,
                )?;
                let actor = svc_prep.grants.clone_self_grant(grant_id)?;
                Ok::<_, IdentityStatusOrError>(actor)
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |actor| {
                let core = identity! {
                    identity: &def,
                    storage: &svc.storage,
                    preferences(actor, key),
                };
                match svc.try_clone() {
                    Ok(s) => then_marshal(core, s, |maybe, s| {
                        let mut out = IdentityOpOutcome::ok();
                        if let Some(doc) = maybe {
                            out.bool_val = 1;
                            out.record_id = *doc.revision.as_bytes();
                            out.result_handle =
                                s.alloc_result(IdentityResultBuf::single(doc.value, false))?;
                        }
                        Ok(out)
                    }),
                    Err(mem) => fail_memory(&svc.storage, mem),
                }
            },
        }
    }

    fn account_snapshot_effect(
        &self,
        svc: EffectServices,
        enabled_caps: u32,
        grant_id: u64,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let svc_prep = match svc.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&outer_storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_cap_bits(
                    enabled_caps,
                    CAP_SNAPSHOTS,
                    effect_server_identity::CapabilityName::Accounts,
                )?;
                let actor = svc_prep.grants.clone_self_grant(grant_id)?;
                Ok::<_, IdentityStatusOrError>(actor)
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |actor| {
                let core = identity! {
                    identity: &def,
                    storage: &svc.storage,
                    account_snapshot(actor),
                };
                match svc.try_clone() {
                    Ok(s) => then_marshal(core, s, |maybe, s| {
                        let mut out = IdentityOpOutcome::ok();
                        if let Some(snap) = maybe {
                            use effect_server_identity::services::AccountSnapshotMetadata;
                            let meta = snap.snapshot.metadata();
                            out.bool_val = 1;
                            out.user_id = *meta.id().as_uuid().as_bytes();
                            out.result_handle = s.alloc_result(IdentityResultBuf::single(
                                meta.user_name()
                                    .map_or_default(|u| u.as_str().as_bytes().to_vec()),
                                false,
                            ))?;
                        }
                        Ok(out)
                    }),
                    Err(mem) => fail_memory(&svc.storage, mem),
                }
            },
        }
    }

    fn delete_account_effect(
        &self,
        svc: EffectServices,
        enabled_caps: u32,
        recent_grant_id: u64,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let step_storage = match outer_storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&outer_storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_cap_bits(
                    enabled_caps,
                    CAP_SNAPSHOTS,
                    effect_server_identity::CapabilityName::Accounts,
                )?;
                let grant = svc.grants.take_recent_self(recent_grant_id)?;
                Ok::<_, IdentityStatusOrError>(grant)
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |grant| then_ok(
                &step_storage,
                identity! {
                    identity: &def,
                    storage: &step_storage,
                    delete_account(grant),
                },
            ),
        }
    }

    fn durable_request_effect(
        &self,
        svc: EffectServices,
        enabled_caps: u32,
        grant_id: u64,
        kind: u8,
        req_id: Uuid,
        payload: Vec<u8>,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let step_storage = match outer_storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&outer_storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                let cap = match kind {
                    0 => effect_server_identity::CapabilityName::Delivery,
                    1 => effect_server_identity::CapabilityName::Notifications,
                    _ => effect_server_identity::CapabilityName::Jobs,
                };
                check_cap_bits(enabled_caps, CAP_REQUESTS, cap)?;
                match kind {
                    0 => Ok::<_, IdentityStatusOrError>(DurablePrepared::Deliver(
                        svc.grants.clone_self_grant(grant_id)?,
                        payload,
                    )),
                    1 => Ok(DurablePrepared::Notify(
                        svc.grants.clone_self_grant(grant_id)?,
                        payload,
                    )),
                    2 => Ok(DurablePrepared::Job(
                        svc.grants.take_recent_self(grant_id)?,
                        payload,
                    )),
                    _ => Err(IdentityError::Configuration("durable request kind").into()),
                }
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |prepared| {
                let rev_eff = match prepared {
                    DurablePrepared::Deliver(actor, payload) => identity! {
                        identity: &def,
                        storage: &step_storage,
                        deliver(actor, req_id, None, payload),
                        transport |accepted| { Ok(accepted.revision) },
                    },
                    DurablePrepared::Notify(actor, payload) => identity! {
                        identity: &def,
                        storage: &step_storage,
                        notify(actor, req_id, None, payload),
                        dispatch |accepted| { Ok(accepted.revision) },
                    },
                    DurablePrepared::Job(actor, payload) => identity! {
                        identity: &def,
                        storage: &step_storage,
                        request_personal_data_job(actor, req_id, None, payload),
                        accept |accepted| { Ok(accepted.revision) },
                    },
                };
                effect_map! {
                    storage: &step_storage,
                    program: rev_eff,
                    map: |rev| {
                        let mut out = IdentityOpOutcome::ok();
                        out.record_id = *rev.as_bytes();
                        out
                    },
                }
            },
        }
    }

    fn personal_data_job_effect(
        &self,
        svc: EffectServices,
        enabled_caps: u32,
        grant_id: u64,
        req_id: Uuid,
    ) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let svc_prep = match svc.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&outer_storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                check_cap_bits(
                    enabled_caps,
                    CAP_REQUESTS,
                    effect_server_identity::CapabilityName::Jobs,
                )?;
                let actor = svc_prep.grants.clone_self_grant(grant_id)?;
                Ok::<_, IdentityStatusOrError>(actor)
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |actor| {
                let core = identity! {
                    identity: &def,
                    storage: &svc.storage,
                    personal_data_job(actor, req_id),
                };
                match svc.try_clone() {
                    Ok(s) => then_marshal(core, s, |maybe, s| {
                        let mut out = IdentityOpOutcome::ok();
                        if let Some(doc) = maybe {
                            out.bool_val = 1;
                            out.record_id = *doc.revision.as_bytes();
                            out.result_handle =
                                s.alloc_result(IdentityResultBuf::single(doc.value, false))?;
                        }
                        Ok(out)
                    }),
                    Err(mem) => fail_memory(&svc.storage, mem),
                }
            },
        }
    }

    fn update_security_stamp_effect(&self, svc: EffectServices, grant_id: u64) -> IdentityEffect {
        let def = match self.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let outer_storage = match svc.storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&svc.storage, mem),
        };
        let step_storage = match outer_storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(&outer_storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: &outer_storage,
            body: move || {
                let actor = svc.grants.clone_self_grant(grant_id)?;
                Ok::<_, IdentityStatusOrError>(actor)
            },
        };
        effect! {
            bind;
            storage: &outer_storage,
            program: prep,
            body: move |actor| then_ok(
                &step_storage,
                identity! {
                    identity: &def,
                    storage: &step_storage,
                    invoke_once(actor),
                    native: run_update_security_stamp::<B>,
                },
            ),
        }
    }
}

fn project_login_outcome(
    svc: &EffectServices,
    outcome: LoginOutcome,
) -> Result<IdentityOpOutcome, IdentityStatusOrError> {
    let mut out = IdentityOpOutcome::ok();
    match outcome {
        LoginOutcome::Completed {
            session,
            actor,
            recent,
        } => {
            let uid = actor.user_id();
            let completed_id =
                svc.insert_grant(GrantEntry::CompletedLogin(LoginOutcome::Completed {
                    session,
                    actor,
                    recent,
                }))?;
            out.outcome_kind = LOGIN_OUTCOME_COMPLETED;
            out.primary_grant_id = completed_id;
            out.user_id = *uid.as_uuid().as_bytes();
        }
        LoginOutcome::Pending(pending) => {
            let pid = svc.insert_grant(GrantEntry::PendingLogin(pending))?;
            out.outcome_kind = LOGIN_OUTCOME_PENDING;
            out.primary_grant_id = pid;
        }
        LoginOutcome::Rejected(_) => {
            out.outcome_kind = LOGIN_OUTCOME_REJECTED;
        }
    }
    Ok(out)
}

impl IdentityBridgeInner {
    fn construction(&self) -> Result<IdentityConstruction, MemoryError> {
        dispatch_stack!(
            self,
            s => s.definition.construction(IdentityStatusOrError::from_memory)
        )
    }

    fn refuse_effect(&self, mem: MemoryError) -> IdentityEffect {
        effect_fail! {
            pool: &self.recipes,
            error: mem,
            on_capacity: IdentityStatusOrError::from_memory,
        }
    }

    fn services(&self) -> Result<EffectServices, MemoryError> {
        let grants = self.grants.handle()?;
        let storage = self.construction()?;
        let max_result_text_bytes = usize::try_from(self.capacities.result_text_bytes)
            .map_err(|_| MemoryError::ArithmeticOverflow)?;
        Ok(EffectServices {
            grants,
            storage,
            max_result_text_bytes,
            memory: Arc::clone(&self.memory),
        })
    }

    /// Execute a single composed Identity workflow `Effect` on consumer's regional `RunFrames`
    /// via `effect! { run_cancellable_with_frames; ... }` with cooperative host cancellation.
    pub async fn run_identity_effect(&self, program: IdentityEffect) -> IdentityOpOutcome {
        let frames = match self.run_frames.try_clone() {
            Ok(f) => f,
            Err(mem) => return IdentityStatusOrError::from_memory(mem).into_outcome(),
        };
        let exit = effect! {
            run_cancellable_with_frames;
            program: program,
            environment: Arc::clone(&self.effect_env),
            frames: frames,
        }
        .await;
        match exit {
            Exit::Success(outcome) => outcome,
            Exit::Fail(err) => err.into_outcome(),
            Exit::Interrupted => IdentityOpOutcome::err(IdentityStatus::Cancelled, 499),
            Exit::Die(_) | Exit::FinalizationFailed(_) => {
                IdentityOpOutcome::err(IdentityStatus::Defect, 500)
            }
        }
    }

    /// Place a handle directly inside `region` via `regional_into_raw` (zero global-heap `Box`).
    ///
    /// # Errors
    /// Returns `IdentityStatus` if `region` cannot accommodate `RegionalNode<T>`.
    pub fn into_regional<T>(&self, value: T, region: RegionId) -> Result<*mut T, IdentityStatus> {
        let alloc = self
            .memory
            .allocator(region)
            .map_err(IdentityStatus::from_memory)?;
        let raw = regional_into_raw(value, alloc, region).map_err(IdentityStatus::from_memory)?;
        Ok(raw.cast::<T>())
    }

    /// Consume a `CompletedLogin` handle linearly and extract `(SelfGrant, RecentSelfGrant)`
    /// without forging or duplicating `RecentSelfGrant`.
    #[must_use]
    pub fn split_completed_login(&self, completed_grant_id: u64) -> IdentityOpOutcome {
        match self.grants.take_completed_login(completed_grant_id) {
            Ok(LoginOutcome::Completed { actor, recent, .. }) => {
                let uid = actor.user_id();
                let self_id = match self.grants.try_insert(GrantEntry::SelfGrant(actor)) {
                    Ok(id) => id,
                    Err(err) => return IdentityOpOutcome::from_identity_error(&err),
                };
                let recent_id = match self.grants.try_insert(GrantEntry::RecentSelf(recent)) {
                    Ok(id) => id,
                    Err(err) => {
                        let _ = self.grants.release(self_id);
                        return IdentityOpOutcome::from_identity_error(&err);
                    }
                };
                let mut out = IdentityOpOutcome::ok();
                out.primary_grant_id = self_id;
                out.secondary_grant_id = recent_id;
                out.user_id = *uid.as_uuid().as_bytes();
                out
            }
            Ok(LoginOutcome::Pending(_) | LoginOutcome::Rejected(_)) => {
                IdentityOpOutcome::err(IdentityStatus::Unauthorized, 401)
            }
            Err(err) => IdentityOpOutcome::from_identity_error(&err),
        }
    }

    // -----------------------------------------------------------------------
    // Pure Lazy `Effect<IdentityOpOutcome, IdentityStatusOrError, IdentityEffectEnv>` Builders
    // -----------------------------------------------------------------------

    pub fn effect_register(&self, username: String, password: String) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let caps = self.config.enabled_capabilities;
        let default_roles = self.config.default_registration_roles.clone();
        dispatch_stack!(self, s => s.register_effect(svc, caps, default_roles, username, password))
    }

    pub fn effect_login(
        &self,
        username: String,
        password: String,
        persistent: bool,
        lockout_on_failure: bool,
    ) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let caps = self.config.enabled_capabilities;
        dispatch_stack!(
            self,
            s => s.login_effect(svc, caps, username, password, persistent, lockout_on_failure)
        )
    }

    pub fn effect_account(&self, grant_id: u64) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        dispatch_stack!(self, s => s.account_effect(svc, grant_id))
    }

    pub fn effect_change_password(
        &self,
        recent_grant_id: u64,
        current_password: String,
        new_password: String,
    ) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let caps = self.config.enabled_capabilities;
        dispatch_stack!(
            self,
            s => s.change_password_effect(svc, caps, recent_grant_id, current_password, new_password)
        )
    }

    pub fn effect_remove_password(&self, recent_grant_id: u64) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let caps = self.config.enabled_capabilities;
        dispatch_stack!(self, s => s.remove_password_effect(svc, caps, recent_grant_id))
    }

    pub fn effect_password_recovery_token(&self, user_id: UserId) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let caps = self.config.enabled_capabilities;
        dispatch_stack!(self, s => s.password_recovery_token_effect(svc, caps, user_id))
    }

    pub fn effect_recover_password(
        &self,
        user_id: UserId,
        token: String,
        new_password: String,
    ) -> IdentityEffect {
        let storage = match self.construction() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let caps = self.config.enabled_capabilities;
        dispatch_stack!(
            self,
            s => s.recover_password_effect(&storage, caps, user_id, token, new_password)
        )
    }

    pub fn effect_sign_in_cookie(&self, completed_grant_id: u64) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let pol = self.config.enabled_policies;
        dispatch_stack!(self, s => s.sign_in_cookie_effect(svc, pol, completed_grant_id))
    }

    pub fn effect_authenticate_cookie(&self, headers: http::HeaderMap) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let pol = self.config.enabled_policies;
        dispatch_stack!(self, s => s.authenticate_cookie_effect(svc, pol, headers))
    }

    pub fn effect_logout_cookie(&self, grant_id: u64, headers: http::HeaderMap) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let pol = self.config.enabled_policies;
        dispatch_stack!(self, s => s.logout_cookie_effect(svc, pol, grant_id, headers))
    }

    pub fn effect_sign_in_bearer(&self, completed_grant_id: u64) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let pol = self.config.enabled_policies;
        dispatch_stack!(self, s => s.sign_in_bearer_effect(svc, pol, completed_grant_id))
    }

    pub fn effect_refresh_bearer(&self, refresh_token: String) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let pol = self.config.enabled_policies;
        dispatch_stack!(self, s => s.refresh_bearer_effect(svc, pol, refresh_token))
    }

    pub fn effect_logout_bearer(&self, grant_id: u64) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let pol = self.config.enabled_policies;
        dispatch_stack!(self, s => s.logout_bearer_effect(svc, pol, grant_id))
    }

    pub fn effect_authenticate_bearer(&self, access_token: String) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let pol = self.config.enabled_policies;
        dispatch_stack!(self, s => s.authenticate_bearer_effect(svc, pol, access_token))
    }

    pub fn effect_store_session(
        &self,
        completed_grant_id: u64,
        session_id: Uuid,
    ) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let caps = self.config.enabled_capabilities;
        dispatch_stack!(self, s => s.store_session_effect(svc, caps, completed_grant_id, session_id))
    }

    pub fn effect_authenticate_stored_session(
        &self,
        owner: UserId,
        session_id: Uuid,
    ) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let caps = self.config.enabled_capabilities;
        dispatch_stack!(self, s => s.authenticate_stored_session_effect(svc, caps, owner, session_id))
    }

    pub fn effect_revoke_session(
        &self,
        grant_id: u64,
        session_id: Uuid,
        expected_revision: Uuid,
    ) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let caps = self.config.enabled_capabilities;
        dispatch_stack!(
            self,
            s => s.revoke_session_effect(svc, caps, grant_id, session_id, expected_revision)
        )
    }

    pub fn effect_issue_antiforgery(&self, headers: http::HeaderMap) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let pol = self.config.enabled_policies;
        dispatch_stack!(self, s => s.issue_antiforgery_effect(svc, pol, headers))
    }

    pub fn effect_validate_antiforgery(&self, headers: http::HeaderMap) -> IdentityEffect {
        let storage = match self.construction() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let pol = self.config.enabled_policies;
        dispatch_stack!(self, s => s.validate_antiforgery_effect(&storage, pol, headers))
    }

    #[allow(clippy::too_many_arguments)]
    pub fn effect_authorize_once(
        &self,
        actor_grant_id: u64,
        action: String,
        resource: String,
        target_kind: u8,
        target_id: [u8; 16],
        op_kind: u8,
        make_scope: bool,
    ) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let admin_policies = Arc::clone(&self.config.admin_policies);
        let self_lifetime_secs = self.config.self_lifetime_secs;
        dispatch_stack!(
            self,
            s => s.authorize_permission_effect(
                svc,
                admin_policies,
                self_lifetime_secs,
                actor_grant_id,
                action,
                resource,
                target_kind,
                target_id,
                op_kind,
                make_scope,
                false,
            )
        )
    }

    #[allow(clippy::too_many_arguments)]
    pub fn effect_authorize_once_recent(
        &self,
        recent_grant_id: u64,
        action: String,
        resource: String,
        target_kind: u8,
        target_id: [u8; 16],
        op_kind: u8,
        make_scope: bool,
    ) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let admin_policies = Arc::clone(&self.config.admin_policies);
        let self_lifetime_secs = self.config.self_lifetime_secs;
        dispatch_stack!(
            self,
            s => s.authorize_permission_effect(
                svc,
                admin_policies,
                self_lifetime_secs,
                recent_grant_id,
                action,
                resource,
                target_kind,
                target_id,
                op_kind,
                make_scope,
                true,
            )
        )
    }

    pub fn effect_authorize_policy(
        &self,
        actor_grant_id: u64,
        policy: RoleClaimAuthorizationPolicy,
    ) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        dispatch_stack!(self, s => s.authorize_policy_effect(svc, actor_grant_id, policy))
    }

    /// Acquire the single-use startup `Bootstrap` grant handle.
    ///
    /// # Errors
    /// Returns `IdentityStatus::Unauthorized` if bootstrap was already claimed or sealed.
    pub fn acquire_bootstrap_grant(&self) -> Result<u64, IdentityStatus> {
        if self
            .bootstrap_claimed
            .compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire)
            .is_err()
        {
            return Err(IdentityStatus::Unauthorized);
        }
        self.grants
            .try_insert(GrantEntry::Bootstrap)
            .map_err(|e| IdentityStatus::from_identity_error(&e).0)
    }

    /// Permanently seal the startup bootstrap gate so no bootstrap handle can ever be acquired.
    pub fn seal_bootstrap(&self) {
        self.bootstrap_claimed.store(true, Ordering::Release);
    }

    pub fn effect_bootstrap_apply(
        &self,
        bootstrap_grant_id: u64,
        plan: ParsedBootstrapPlan,
    ) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        dispatch_stack!(self, s => s.bootstrap_apply_effect(svc, bootstrap_grant_id, plan))
    }

    pub fn effect_create_role(&self, perm_grant_id: u64, role_name: String) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let caps = self.config.enabled_capabilities;
        let admin_policies = Arc::clone(&self.config.admin_policies);
        dispatch_stack!(
            self,
            s => s.create_role_effect(svc, caps, admin_policies, perm_grant_id, role_name)
        )
    }

    pub fn effect_rename_role(&self, role_grant_id: u64, new_name: String) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let caps = self.config.enabled_capabilities;
        let admin_policies = Arc::clone(&self.config.admin_policies);
        dispatch_stack!(
            self,
            s => s.rename_role_effect(svc, caps, admin_policies, role_grant_id, new_name)
        )
    }

    pub fn effect_delete_role(&self, role_grant_id: u64) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let caps = self.config.enabled_capabilities;
        let admin_policies = Arc::clone(&self.config.admin_policies);
        dispatch_stack!(self, s => s.delete_role_effect(svc, caps, admin_policies, role_grant_id))
    }

    pub fn effect_mutate_role_claim(
        &self,
        role_grant_id: u64,
        claim_type: String,
        claim_value: String,
        add: bool,
    ) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let caps = self.config.enabled_capabilities;
        let admin_policies = Arc::clone(&self.config.admin_policies);
        dispatch_stack!(
            self,
            s => s.mutate_role_claim_effect(
                svc,
                caps,
                admin_policies,
                role_grant_id,
                claim_type,
                claim_value,
                add,
            )
        )
    }

    pub fn effect_mutate_account_role(
        &self,
        perm_grant_id: u64,
        target_user: UserId,
        role_name: String,
        add: bool,
    ) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let caps = self.config.enabled_capabilities;
        let admin_policies = Arc::clone(&self.config.admin_policies);
        dispatch_stack!(
            self,
            s => s.mutate_account_role_effect(
                svc,
                caps,
                admin_policies,
                perm_grant_id,
                target_user,
                role_name,
                add,
            )
        )
    }

    pub fn effect_mutate_user_claim(
        &self,
        perm_grant_id: u64,
        target_user: UserId,
        claim_type: String,
        claim_value: String,
        add: bool,
    ) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let caps = self.config.enabled_capabilities;
        let admin_policies = Arc::clone(&self.config.admin_policies);
        dispatch_stack!(
            self,
            s => s.mutate_user_claim_effect(
                svc,
                caps,
                admin_policies,
                perm_grant_id,
                target_user,
                claim_type,
                claim_value,
                add,
            )
        )
    }

    pub fn effect_accounts_page(&self, scope_grant_id: u64, limit: u16) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let caps = self.config.enabled_capabilities;
        let admin_policies = Arc::clone(&self.config.admin_policies);
        dispatch_stack!(
            self,
            s => s.accounts_page_effect(svc, caps, admin_policies, scope_grant_id, limit)
        )
    }

    pub fn effect_roles_page(&self, scope_grant_id: u64, limit: u16) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let caps = self.config.enabled_capabilities;
        let admin_policies = Arc::clone(&self.config.admin_policies);
        dispatch_stack!(
            self,
            s => s.roles_page_effect(svc, caps, admin_policies, scope_grant_id, limit)
        )
    }

    pub fn effect_reset_authenticator(&self, recent_grant_id: u64) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let pol = self.config.enabled_policies;
        dispatch_stack!(self, s => s.reset_authenticator_effect(svc, pol, recent_grant_id))
    }

    pub fn effect_enable_authenticator(
        &self,
        recent_grant_id: u64,
        code: String,
    ) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let pol = self.config.enabled_policies;
        dispatch_stack!(self, s => s.enable_authenticator_effect(svc, pol, recent_grant_id, code))
    }

    pub fn effect_disable_two_factor(&self, recent_grant_id: u64) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let pol = self.config.enabled_policies;
        dispatch_stack!(self, s => s.disable_two_factor_effect(svc, pol, recent_grant_id))
    }

    pub fn effect_regenerate_recovery_codes(
        &self,
        recent_grant_id: u64,
        count: usize,
    ) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let pol = self.config.enabled_policies;
        dispatch_stack!(
            self,
            s => s.regenerate_recovery_codes_effect(svc, pol, recent_grant_id, count)
        )
    }

    pub fn effect_complete_authenticator(
        &self,
        pending_grant_id: u64,
        code: String,
        persistent: bool,
    ) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let pol = self.config.enabled_policies;
        dispatch_stack!(
            self,
            s => s.complete_authenticator_effect(svc, pol, pending_grant_id, code, persistent)
        )
    }

    pub fn effect_complete_recovery_code(
        &self,
        pending_grant_id: u64,
        recovery_code: String,
        persistent: bool,
    ) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let pol = self.config.enabled_policies;
        dispatch_stack!(
            self,
            s => s.complete_recovery_code_effect(
                svc,
                pol,
                pending_grant_id,
                recovery_code,
                persistent,
            )
        )
    }

    pub fn effect_retain_pending_browser(
        &self,
        pending_grant_id: u64,
        headers: http::HeaderMap,
    ) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let pol = self.config.enabled_policies;
        dispatch_stack!(
            self,
            s => s.retain_pending_browser_effect(svc, pol, pending_grant_id, headers)
        )
    }

    pub fn effect_resume_pending_browser(&self, headers: http::HeaderMap) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let pol = self.config.enabled_policies;
        dispatch_stack!(self, s => s.resume_pending_browser_effect(svc, pol, headers))
    }

    pub fn effect_begin_passkey_enrollment(
        &self,
        recent_grant_id: u64,
        origin: Option<String>,
    ) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let pol = self.config.enabled_policies;
        dispatch_stack!(
            self,
            s => s.begin_passkey_enrollment_effect(svc, pol, recent_grant_id, origin)
        )
    }

    pub fn effect_enroll_passkey(
        &self,
        enrollment_grant_id: u64,
        response_json: String,
        name: Option<String>,
    ) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let pol = self.config.enabled_policies;
        dispatch_stack!(
            self,
            s => s.enroll_passkey_effect(svc, pol, enrollment_grant_id, response_json, name)
        )
    }

    pub fn effect_passkey_login_options(&self, origin: Option<String>) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let pol = self.config.enabled_policies;
        dispatch_stack!(self, s => s.passkey_login_options_effect(svc, pol, origin))
    }

    pub fn effect_passkey_login(&self, response_json: String) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let pol = self.config.enabled_policies;
        dispatch_stack!(self, s => s.passkey_login_effect(svc, pol, response_json))
    }

    pub fn effect_remove_passkey(
        &self,
        recent_grant_id: u64,
        credential_id_bytes: Vec<u8>,
    ) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let pol = self.config.enabled_policies;
        dispatch_stack!(
            self,
            s => s.remove_passkey_effect(svc, pol, recent_grant_id, credential_id_bytes)
        )
    }

    pub fn effect_verify_external(&self, evidence: BridgeExternalEvidence) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let caps = self.config.enabled_capabilities;
        dispatch_stack!(self, s => s.verify_external_effect(svc, caps, evidence))
    }

    pub fn effect_external_login(
        &self,
        external_grant_id: u64,
        persistent: bool,
    ) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let caps = self.config.enabled_capabilities;
        dispatch_stack!(
            self,
            s => s.external_login_effect(svc, caps, external_grant_id, persistent)
        )
    }

    pub fn effect_link_external(
        &self,
        recent_grant_id: u64,
        external_grant_id: u64,
    ) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let caps = self.config.enabled_capabilities;
        dispatch_stack!(
            self,
            s => s.link_external_effect(svc, caps, recent_grant_id, external_grant_id)
        )
    }

    pub fn effect_unlink_external(
        &self,
        recent_grant_id: u64,
        provider: String,
        provider_key: String,
    ) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let caps = self.config.enabled_capabilities;
        dispatch_stack!(
            self,
            s => s.unlink_external_effect(svc, caps, recent_grant_id, provider, provider_key)
        )
    }

    pub fn effect_set_email(&self, recent_grant_id: u64, email: Option<String>) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let caps = self.config.enabled_capabilities;
        dispatch_stack!(self, s => s.set_email_effect(svc, caps, recent_grant_id, email))
    }

    pub fn effect_email_confirmation_token(&self, grant_id: u64) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let caps = self.config.enabled_capabilities;
        dispatch_stack!(self, s => s.email_confirmation_token_effect(svc, caps, grant_id))
    }

    pub fn effect_confirm_email(&self, user_id: UserId, token: String) -> IdentityEffect {
        let storage = match self.construction() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let caps = self.config.enabled_capabilities;
        dispatch_stack!(self, s => s.confirm_email_effect(&storage, caps, user_id, token))
    }

    pub fn effect_set_phone_number(
        &self,
        recent_grant_id: u64,
        phone: Option<String>,
    ) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let caps = self.config.enabled_capabilities;
        dispatch_stack!(self, s => s.set_phone_number_effect(svc, caps, recent_grant_id, phone))
    }

    pub fn effect_update_preferences(
        &self,
        grant_id: u64,
        key: Uuid,
        expected: Option<Uuid>,
        payload: Vec<u8>,
    ) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let caps = self.config.enabled_capabilities;
        dispatch_stack!(
            self,
            s => s.update_preferences_effect(svc, caps, grant_id, key, expected, payload)
        )
    }

    pub fn effect_preferences(&self, grant_id: u64, key: Uuid) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let caps = self.config.enabled_capabilities;
        dispatch_stack!(self, s => s.preferences_effect(svc, caps, grant_id, key))
    }

    pub fn effect_account_snapshot(&self, grant_id: u64) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let caps = self.config.enabled_capabilities;
        dispatch_stack!(self, s => s.account_snapshot_effect(svc, caps, grant_id))
    }

    pub fn effect_delete_account(&self, recent_grant_id: u64) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let caps = self.config.enabled_capabilities;
        dispatch_stack!(self, s => s.delete_account_effect(svc, caps, recent_grant_id))
    }

    pub fn effect_durable_request(
        &self,
        grant_id: u64,
        kind: u8,
        req_id: Uuid,
        payload: Vec<u8>,
    ) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let caps = self.config.enabled_capabilities;
        dispatch_stack!(
            self,
            s => s.durable_request_effect(svc, caps, grant_id, kind, req_id, payload)
        )
    }

    pub fn effect_personal_data_job(&self, grant_id: u64, req_id: Uuid) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let caps = self.config.enabled_capabilities;
        dispatch_stack!(self, s => s.personal_data_job_effect(svc, caps, grant_id, req_id))
    }

    pub fn effect_update_security_stamp(&self, grant_id: u64) -> IdentityEffect {
        let svc = match self.services() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        dispatch_stack!(self, s => s.update_security_stamp_effect(svc, grant_id))
    }

    fn rotate_memory_keyring_effect(
        stack: &MemoryIdentityStack,
        storage: &IdentityConstruction,
        caps: u32,
        xml: String,
        expected_revision: Option<Uuid>,
    ) -> IdentityEffect {
        let def_prep = match stack.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(storage, mem),
        };
        let def = match stack.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(storage, mem),
        };
        let step_storage = match storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: storage,
            body: move || {
                check_cap_bits(
                    caps,
                    CAP_KEYRING,
                    effect_server_identity::CapabilityName::Keys,
                )?;
                let keys = def_prep.storage().keys()?.clone();
                Ok::<_, IdentityStatusOrError>((keys, xml))
            },
        };
        effect! {
            bind;
            storage: storage,
            program: prep,
            body: move |(keys, xml)| {
                let core = identity! {
                    identity: &def,
                    storage: &step_storage,
                    authorize_once((keys, xml, expected_revision)),
                    authorize: run_rotate_memory_keyring,
                };
                let inner_storage = match step_storage.try_clone() {
                    Ok(s) => s,
                    Err(mem) => return fail_memory(&step_storage, mem),
                };
                effect! {
                    bind;
                    storage: &step_storage,
                    program: core,
                    body: move |rev| effect_from_result! {
                        once;
                        storage: &inner_storage,
                        result: rev.map_or_else(
                            || Err(IdentityStatusOrError::Status(
                                IdentityStatus::RecordConflict,
                                409,
                            )),
                            |r| {
                                let mut out = IdentityOpOutcome::ok();
                                out.record_id = *r.as_bytes();
                                Ok(out)
                            },
                        ),
                    },
                }
            },
        }
    }

    #[cfg(feature = "sqlx-turso")]
    fn rotate_sqlx_keyring_effect(
        stack: &SqlxIdentityStack,
        storage: &IdentityConstruction,
        caps: u32,
        xml: String,
        expected_revision: Option<Uuid>,
    ) -> IdentityEffect {
        let def_prep = match stack.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(storage, mem),
        };
        let def = match stack.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(storage, mem),
        };
        let step_storage = match storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: storage,
            body: move || {
                check_cap_bits(
                    caps,
                    CAP_KEYRING,
                    effect_server_identity::CapabilityName::Keys,
                )?;
                let keys = def_prep.storage().keys()?.clone();
                let doc = KeyDocument::parse(xml).map_err(|_| {
                    IdentityStatusOrError::Status(IdentityStatus::Configuration, 400)
                })?;
                if DataProtectionKeyRing::parse_xml(doc.xml()).is_err() {
                    return Err(IdentityStatusOrError::Status(
                        IdentityStatus::Configuration,
                        400,
                    ));
                }
                Ok::<_, IdentityStatusOrError>((keys, doc))
            },
        };
        effect! {
            bind;
            storage: storage,
            program: prep,
            body: move |(keys, doc)| {
                let core = identity! {
                    identity: &def,
                    storage: &step_storage,
                    authorize_once((keys, doc, expected_revision)),
                    authorize: run_rotate_sqlx_keyring,
                };
                effect_map! {
                    storage: &step_storage,
                    program: core,
                    map: |rev| {
                        let mut out = IdentityOpOutcome::ok();
                        out.record_id = *rev.as_bytes();
                        out
                    },
                }
            },
        }
    }

    fn reload_memory_keyring_effect(
        stack: &MemoryIdentityStack,
        storage: &IdentityConstruction,
        caps: u32,
    ) -> IdentityEffect {
        let def_prep = match stack.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(storage, mem),
        };
        let def = match stack.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(storage, mem),
        };
        let step_storage = match storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: storage,
            body: move || {
                check_cap_bits(
                    caps,
                    CAP_KEYRING,
                    effect_server_identity::CapabilityName::Keys,
                )?;
                let keys = def_prep.storage().keys()?.clone();
                Ok::<_, IdentityStatusOrError>(keys)
            },
        };
        effect! {
            bind;
            storage: storage,
            program: prep,
            body: move |keys| {
                let core = identity! {
                    identity: &def,
                    storage: &step_storage,
                    authorize_once(keys),
                    authorize: run_reload_memory_keyring,
                };
                let inner_storage = match step_storage.try_clone() {
                    Ok(s) => s,
                    Err(mem) => return fail_memory(&step_storage, mem),
                };
                effect! {
                    bind;
                    storage: &step_storage,
                    program: core,
                    body: move |rev| effect_from_result! {
                        once;
                        storage: &inner_storage,
                        result: rev.map_or_else(
                            || Err(IdentityStatusOrError::Status(
                                IdentityStatus::RecordConflict,
                                404,
                            )),
                            |r| {
                                let mut out = IdentityOpOutcome::ok();
                                out.record_id = *r.as_bytes();
                                Ok(out)
                            },
                        ),
                    },
                }
            },
        }
    }

    #[cfg(feature = "sqlx-turso")]
    fn reload_sqlx_keyring_effect(
        stack: &SqlxIdentityStack,
        storage: &IdentityConstruction,
        caps: u32,
    ) -> IdentityEffect {
        let def_prep = match stack.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(storage, mem),
        };
        let def = match stack.definition.try_clone() {
            Ok(d) => d,
            Err(mem) => return fail_memory(storage, mem),
        };
        let step_storage = match storage.try_clone() {
            Ok(s) => s,
            Err(mem) => return fail_memory(storage, mem),
        };
        let prep = effect_try_sync! {
            once;
            storage: storage,
            body: move || {
                check_cap_bits(
                    caps,
                    CAP_KEYRING,
                    effect_server_identity::CapabilityName::Keys,
                )?;
                let keys = def_prep.storage().keys()?.clone();
                Ok::<_, IdentityStatusOrError>(keys)
            },
        };
        effect! {
            bind;
            storage: storage,
            program: prep,
            body: move |keys| {
                let core = identity! {
                    identity: &def,
                    storage: &step_storage,
                    authorize_once(keys),
                    authorize: run_reload_sqlx_keyring,
                };
                effect_map! {
                    storage: &step_storage,
                    program: core,
                    map: |rev| {
                        let mut out = IdentityOpOutcome::ok();
                        out.record_id = *rev.as_bytes();
                        out
                    },
                }
            },
        }
    }

    /// Build a pure `Effect` rotating the active data-protection key ring through admitted
    /// `ProviderAdmission` + `RunFrames` using the `keys` store wired into `identity_store!`.
    pub fn effect_rotate_keyring(
        &self,
        xml: String,
        expected_revision: Option<Uuid>,
    ) -> IdentityEffect {
        let storage = match self.construction() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let caps = self.config.enabled_capabilities;
        match &self.backend {
            IdentityBackendKind::Memory(stack) => {
                Self::rotate_memory_keyring_effect(stack, &storage, caps, xml, expected_revision)
            }
            #[cfg(feature = "sqlx-turso")]
            IdentityBackendKind::Sqlx(stack) => {
                Self::rotate_sqlx_keyring_effect(stack, &storage, caps, xml, expected_revision)
            }
        }
    }

    /// Build a pure `Effect` reloading the active data-protection key ring through admitted
    /// `ProviderAdmission` + `RunFrames` using the `keys` store wired into `identity_store!`.
    pub fn effect_reload_keyring(&self) -> IdentityEffect {
        let storage = match self.construction() {
            Ok(s) => s,
            Err(mem) => return self.refuse_effect(mem),
        };
        let caps = self.config.enabled_capabilities;
        match &self.backend {
            IdentityBackendKind::Memory(stack) => {
                Self::reload_memory_keyring_effect(stack, &storage, caps)
            }
            #[cfg(feature = "sqlx-turso")]
            IdentityBackendKind::Sqlx(stack) => {
                Self::reload_sqlx_keyring_effect(stack, &storage, caps)
            }
        }
    }

    // -----------------------------------------------------------------------
    // Async Rust Convenience Entrypoints (1-Line `run_identity_effect` Delegates)
    // -----------------------------------------------------------------------

    pub async fn op_register(&self, username: String, password: String) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_register(username, password))
            .await
    }

    pub async fn op_login(
        &self,
        username: String,
        password: String,
        persistent: bool,
        lockout_on_failure: bool,
    ) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_login(
            username,
            password,
            persistent,
            lockout_on_failure,
        ))
        .await
    }

    pub async fn op_account(&self, grant_id: u64) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_account(grant_id))
            .await
    }

    pub async fn op_change_password(
        &self,
        recent_grant_id: u64,
        current_password: String,
        new_password: String,
    ) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_change_password(
            recent_grant_id,
            current_password,
            new_password,
        ))
        .await
    }

    pub async fn op_remove_password(&self, recent_grant_id: u64) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_remove_password(recent_grant_id))
            .await
    }

    pub async fn op_password_recovery_token(&self, user_id: UserId) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_password_recovery_token(user_id))
            .await
    }

    pub async fn op_recover_password(
        &self,
        user_id: UserId,
        token: String,
        new_password: String,
    ) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_recover_password(user_id, token, new_password))
            .await
    }

    pub async fn op_sign_in_cookie(&self, completed_grant_id: u64) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_sign_in_cookie(completed_grant_id))
            .await
    }

    pub async fn op_authenticate_cookie(&self, headers: http::HeaderMap) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_authenticate_cookie(headers))
            .await
    }

    pub async fn op_logout_cookie(
        &self,
        grant_id: u64,
        headers: http::HeaderMap,
    ) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_logout_cookie(grant_id, headers))
            .await
    }

    pub async fn op_sign_in_bearer(&self, completed_grant_id: u64) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_sign_in_bearer(completed_grant_id))
            .await
    }

    pub async fn op_refresh_bearer(&self, refresh_token: String) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_refresh_bearer(refresh_token))
            .await
    }

    pub async fn op_logout_bearer(&self, grant_id: u64) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_logout_bearer(grant_id))
            .await
    }

    pub async fn op_authenticate_bearer(&self, access_token: String) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_authenticate_bearer(access_token))
            .await
    }

    pub async fn op_store_session(
        &self,
        completed_grant_id: u64,
        session_id: Uuid,
    ) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_store_session(completed_grant_id, session_id))
            .await
    }

    pub async fn op_authenticate_stored_session(
        &self,
        owner: UserId,
        session_id: Uuid,
    ) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_authenticate_stored_session(owner, session_id))
            .await
    }

    pub async fn op_revoke_session(
        &self,
        grant_id: u64,
        session_id: Uuid,
        expected_revision: Uuid,
    ) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_revoke_session(
            grant_id,
            session_id,
            expected_revision,
        ))
        .await
    }

    pub async fn op_issue_antiforgery(&self, headers: http::HeaderMap) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_issue_antiforgery(headers))
            .await
    }

    pub async fn op_validate_antiforgery(&self, headers: http::HeaderMap) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_validate_antiforgery(headers))
            .await
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn op_authorize_once(
        &self,
        actor_grant_id: u64,
        action: String,
        resource: String,
        target_kind: u8,
        target_id: [u8; 16],
        op_kind: u8,
        make_scope: bool,
    ) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_authorize_once(
            actor_grant_id,
            action,
            resource,
            target_kind,
            target_id,
            op_kind,
            make_scope,
        ))
        .await
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn op_authorize_once_recent(
        &self,
        recent_grant_id: u64,
        action: String,
        resource: String,
        target_kind: u8,
        target_id: [u8; 16],
        op_kind: u8,
        make_scope: bool,
    ) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_authorize_once_recent(
            recent_grant_id,
            action,
            resource,
            target_kind,
            target_id,
            op_kind,
            make_scope,
        ))
        .await
    }

    pub async fn op_authorize_policy(
        &self,
        actor_grant_id: u64,
        policy: RoleClaimAuthorizationPolicy,
    ) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_authorize_policy(actor_grant_id, policy))
            .await
    }

    pub async fn op_bootstrap_apply(
        &self,
        bootstrap_grant_id: u64,
        plan: ParsedBootstrapPlan,
    ) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_bootstrap_apply(bootstrap_grant_id, plan))
            .await
    }

    pub async fn op_create_role(&self, perm_grant_id: u64, role_name: String) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_create_role(perm_grant_id, role_name))
            .await
    }

    pub async fn op_rename_role(&self, role_grant_id: u64, new_name: String) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_rename_role(role_grant_id, new_name))
            .await
    }

    pub async fn op_delete_role(&self, role_grant_id: u64) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_delete_role(role_grant_id))
            .await
    }

    pub async fn op_mutate_role_claim(
        &self,
        role_grant_id: u64,
        claim_type: String,
        claim_value: String,
        add: bool,
    ) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_mutate_role_claim(
            role_grant_id,
            claim_type,
            claim_value,
            add,
        ))
        .await
    }

    pub async fn op_mutate_account_role(
        &self,
        perm_grant_id: u64,
        target_user: UserId,
        role_name: String,
        add: bool,
    ) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_mutate_account_role(
            perm_grant_id,
            target_user,
            role_name,
            add,
        ))
        .await
    }

    pub async fn op_mutate_user_claim(
        &self,
        perm_grant_id: u64,
        target_user: UserId,
        claim_type: String,
        claim_value: String,
        add: bool,
    ) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_mutate_user_claim(
            perm_grant_id,
            target_user,
            claim_type,
            claim_value,
            add,
        ))
        .await
    }

    pub async fn op_accounts_page(&self, scope_grant_id: u64, limit: u16) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_accounts_page(scope_grant_id, limit))
            .await
    }

    pub async fn op_roles_page(&self, scope_grant_id: u64, limit: u16) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_roles_page(scope_grant_id, limit))
            .await
    }

    pub async fn op_reset_authenticator(&self, recent_grant_id: u64) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_reset_authenticator(recent_grant_id))
            .await
    }

    pub async fn op_enable_authenticator(
        &self,
        recent_grant_id: u64,
        code: String,
    ) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_enable_authenticator(recent_grant_id, code))
            .await
    }

    pub async fn op_disable_two_factor(&self, recent_grant_id: u64) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_disable_two_factor(recent_grant_id))
            .await
    }

    pub async fn op_regenerate_recovery_codes(
        &self,
        recent_grant_id: u64,
        count: usize,
    ) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_regenerate_recovery_codes(recent_grant_id, count))
            .await
    }

    pub async fn op_complete_authenticator(
        &self,
        pending_grant_id: u64,
        code: String,
        persistent: bool,
    ) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_complete_authenticator(
            pending_grant_id,
            code,
            persistent,
        ))
        .await
    }

    pub async fn op_complete_recovery_code(
        &self,
        pending_grant_id: u64,
        recovery_code: String,
        persistent: bool,
    ) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_complete_recovery_code(
            pending_grant_id,
            recovery_code,
            persistent,
        ))
        .await
    }

    pub async fn op_retain_pending_browser(
        &self,
        pending_grant_id: u64,
        headers: http::HeaderMap,
    ) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_retain_pending_browser(pending_grant_id, headers))
            .await
    }

    pub async fn op_resume_pending_browser(&self, headers: http::HeaderMap) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_resume_pending_browser(headers))
            .await
    }

    pub async fn op_begin_passkey_enrollment(
        &self,
        recent_grant_id: u64,
        origin: Option<String>,
    ) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_begin_passkey_enrollment(recent_grant_id, origin))
            .await
    }

    pub async fn op_enroll_passkey(
        &self,
        enrollment_grant_id: u64,
        response_json: String,
        name: Option<String>,
    ) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_enroll_passkey(
            enrollment_grant_id,
            response_json,
            name,
        ))
        .await
    }

    pub async fn op_passkey_login_options(&self, origin: Option<String>) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_passkey_login_options(origin))
            .await
    }

    pub async fn op_passkey_login(&self, response_json: String) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_passkey_login(response_json))
            .await
    }

    pub async fn op_remove_passkey(
        &self,
        recent_grant_id: u64,
        credential_id_bytes: Vec<u8>,
    ) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_remove_passkey(recent_grant_id, credential_id_bytes))
            .await
    }

    pub async fn op_verify_external(&self, evidence: BridgeExternalEvidence) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_verify_external(evidence))
            .await
    }

    pub async fn op_external_login(
        &self,
        external_grant_id: u64,
        persistent: bool,
    ) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_external_login(external_grant_id, persistent))
            .await
    }

    pub async fn op_link_external(
        &self,
        recent_grant_id: u64,
        external_grant_id: u64,
    ) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_link_external(recent_grant_id, external_grant_id))
            .await
    }

    pub async fn op_unlink_external(
        &self,
        recent_grant_id: u64,
        provider: String,
        provider_key: String,
    ) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_unlink_external(
            recent_grant_id,
            provider,
            provider_key,
        ))
        .await
    }

    pub async fn op_set_email(
        &self,
        recent_grant_id: u64,
        email: Option<String>,
    ) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_set_email(recent_grant_id, email))
            .await
    }

    pub async fn op_email_confirmation_token(&self, grant_id: u64) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_email_confirmation_token(grant_id))
            .await
    }

    pub async fn op_confirm_email(&self, user_id: UserId, token: String) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_confirm_email(user_id, token))
            .await
    }

    pub async fn op_set_phone_number(
        &self,
        recent_grant_id: u64,
        phone: Option<String>,
    ) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_set_phone_number(recent_grant_id, phone))
            .await
    }

    pub async fn op_update_preferences(
        &self,
        grant_id: u64,
        key: Uuid,
        expected: Option<Uuid>,
        payload: Vec<u8>,
    ) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_update_preferences(grant_id, key, expected, payload))
            .await
    }

    pub async fn op_preferences(&self, grant_id: u64, key: Uuid) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_preferences(grant_id, key))
            .await
    }

    pub async fn op_account_snapshot(&self, grant_id: u64) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_account_snapshot(grant_id))
            .await
    }

    pub async fn op_delete_account(&self, recent_grant_id: u64) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_delete_account(recent_grant_id))
            .await
    }

    pub async fn op_durable_request(
        &self,
        grant_id: u64,
        kind: u8,
        req_id: Uuid,
        payload: Vec<u8>,
    ) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_durable_request(grant_id, kind, req_id, payload))
            .await
    }

    pub async fn op_personal_data_job(&self, grant_id: u64, req_id: Uuid) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_personal_data_job(grant_id, req_id))
            .await
    }

    pub async fn op_update_security_stamp(&self, grant_id: u64) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_update_security_stamp(grant_id))
            .await
    }

    /// Rotate the active data-protection key ring through admitted `ProviderAdmission` + `RunFrames`
    /// using the `keys` store wired into `identity_store! { keys: ... }`.
    pub async fn op_rotate_keyring(
        &self,
        xml: String,
        expected_revision: Option<Uuid>,
    ) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_rotate_keyring(xml, expected_revision))
            .await
    }

    /// Reload the active data-protection key ring through admitted `ProviderAdmission` + `RunFrames`
    /// using the `keys` store wired into `identity_store! { keys: ... }`.
    pub async fn op_reload_keyring(&self) -> IdentityOpOutcome {
        self.run_identity_effect(self.effect_reload_keyring()).await
    }

    /// Snapshot per-partition memory report across all 6 disjoint Identity partitions.
    ///
    /// # Errors
    /// Propagates `MemoryError`.
    pub fn memory_report(&self) -> Result<IdentityMemoryReport, MemoryError> {
        snapshot_identity_memory(&self.memory)
    }
}

fn parse_nonzero_u32(v: u32) -> Result<NonZeroUsize, IdentityStatus> {
    usize::try_from(v)
        .ok()
        .and_then(NonZeroUsize::new)
        .ok_or(IdentityStatus::Configuration)
}

fn prepare_meta_resources(
    memory: &PreparedMemory<'static>,
    capacities: &IdentityCapacities,
) -> Result<(FramePool<'static>, RunFrames, GrantTable), IdentityStatus> {
    let recipe_count = recipe_frame_count(capacities).map_err(IdentityStatus::from_memory)?;
    let recipe_layout = recipe_frame_layout().map_err(IdentityStatus::from_memory)?;
    let recipes = memory
        .frames(REGION_ID_META, recipe_count, recipe_layout)
        .map_err(IdentityStatus::from_memory)?;

    let work_count = run_work_frame_count(capacities).map_err(IdentityStatus::from_memory)?;
    let work_layout = run_work_frame_layout().map_err(IdentityStatus::from_memory)?;
    let cleanup_count = run_cleanup_frame_count(capacities).map_err(IdentityStatus::from_memory)?;
    let cleanup_layout = run_cleanup_frame_layout().map_err(IdentityStatus::from_memory)?;
    let work_frames = memory
        .frames(REGION_ID_META, work_count, work_layout)
        .map_err(IdentityStatus::from_memory)?;
    let cleanup_frames = memory
        .frames(REGION_ID_META, cleanup_count, cleanup_layout)
        .map_err(IdentityStatus::from_memory)?;
    let cancel_count = run_cancellation_count(capacities).map_err(IdentityStatus::from_memory)?;
    let run_frames = RunFrames::new(work_frames, cleanup_frames)
        .and_then(|rf| {
            rf.with_cancellation(
                memory,
                REGION_ID_META,
                cancel_count,
                IDENTITY_CANCEL_LISTENERS,
            )
        })
        .map_err(IdentityStatus::from_memory)?;

    let grant_cap = grant_table_capacity(capacities).map_err(IdentityStatus::from_memory)?;
    let scope_slots =
        scope_projection_slot_count(capacities).map_err(IdentityStatus::from_memory)?;
    let scope_payload_bytes = parse_nonzero_u32(capacities.scope_payload_bytes)?;
    let grants = GrantTable::prepare(
        memory,
        REGION_ID_META,
        grant_cap,
        scope_slots,
        scope_payload_bytes,
    )
    .map_err(IdentityStatus::from_memory)?;
    Ok((recipes, run_frames, grants))
}

#[allow(clippy::type_complexity)]
fn build_memory_stores(
    backend: &MemoryNativeBackend,
    ticket_format: &RotatingTicketFormat,
    keyring_slot: KeyRingSlot,
    memory_records: &RegionalRecordTable,
) -> Result<
    BridgeStores<
        MemoryNativeBackend,
        MemoryAccountSnapshots,
        MemorySessionStore,
        MemoryKeyStore,
        MemoryConsentStore,
        MemoryRequestStore,
        MemoryRequestStore,
        MemoryRequestStore,
    >,
    IdentityStatus,
> {
    let cfg_fence = backend.configuration();
    let accounts = MemoryAccountSnapshots::new(backend.clone());
    let sessions = MemorySessionStore::new(
        cfg_fence.clone(),
        ticket_format.clone(),
        memory_records
            .try_clone()
            .map_err(IdentityStatus::from_memory)?,
    );
    let keys = MemoryKeyStore::new(cfg_fence.clone(), keyring_slot);
    let consent = MemoryConsentStore::new(
        cfg_fence.clone(),
        memory_records
            .try_clone()
            .map_err(IdentityStatus::from_memory)?,
    );
    let delivery = MemoryRequestStore::new(
        cfg_fence.clone(),
        RequestDomain::Delivery,
        memory_records
            .try_clone()
            .map_err(IdentityStatus::from_memory)?,
    );
    let notifications = MemoryRequestStore::new(
        cfg_fence.clone(),
        RequestDomain::Notification,
        memory_records
            .try_clone()
            .map_err(IdentityStatus::from_memory)?,
    );
    let jobs = MemoryRequestStore::new(
        cfg_fence,
        RequestDomain::Job,
        memory_records
            .try_clone()
            .map_err(IdentityStatus::from_memory)?,
    );
    identity_store! {
        backend: backend.clone(),
        accounts: accounts,
        sessions: sessions,
        keys: keys,
        consent: consent,
        delivery: delivery,
        notifications: notifications,
        jobs: jobs,
    }
    .map_err(|e| IdentityStatus::from_identity_error(&e).0)
}

#[cfg(feature = "sqlx-turso")]
struct SqlxPreparedPools {
    invocations: Arc<PreparedIdentityInvocations>,
    security_records: Arc<PreparedSecurityRecords>,
    record_memory: Arc<PreparedRecordMemory>,
}

#[cfg(feature = "sqlx-turso")]
fn prepare_sqlx_pools(
    memory: &PreparedMemory<'static>,
    capacities: &IdentityCapacities,
) -> Result<SqlxPreparedPools, IdentityStatus> {
    let inv_cap = parse_nonzero_u32(capacities.invocations)?;
    let sec_recs = parse_nonzero_u32(capacities.security_records_per_invocation)?;
    let sec_bytes = parse_nonzero_u32(capacities.security_record_bytes)?;
    let rec_ops = parse_nonzero_u32(capacities.record_operations)?;
    let rec_bytes = parse_nonzero_u32(capacities.record_bytes)?;

    let invocations = Arc::new(
        identity_store! {
            invocation_pool;
            memory: memory,
            region: REGION_ID_INVOCATIONS,
            capacity: inv_cap.get(),
        }
        .map_err(IdentityStatus::from_memory)?,
    );
    let security_records = Arc::new(
        PreparedSecurityRecords::prepare(
            memory,
            REGION_ID_SECURITY_RECORDS,
            inv_cap,
            sec_recs,
            Bytes::new(sec_bytes.get()),
        )
        .map_err(IdentityStatus::from_memory)?,
    );
    let record_memory = Arc::new(
        PreparedRecordMemory::prepare(memory, REGION_ID_RECORDS, rec_ops, rec_bytes)
            .map_err(IdentityStatus::from_memory)?,
    );
    Ok(SqlxPreparedPools {
        invocations,
        security_records,
        record_memory,
    })
}

#[cfg(feature = "sqlx-turso")]
#[allow(clippy::type_complexity)]
fn build_sqlx_stores(
    backend: &SqlxIdentityStore,
    config: &ParsedIdentityConfig,
    record_memory: &Arc<PreparedRecordMemory>,
    rec_bytes: NonZeroUsize,
    challenge_cap: NonZeroUsize,
) -> Result<
    (
        BridgeStores<
            SqlxIdentityStore,
            AtomicAccounts,
            SessionRepository<RotatingTicketFormat>,
            SharedSqlxKeyRepository,
            SqlRecordAdapter<Vec<u8>, RawBytesCodec>,
            RequestRepository<Vec<u8>, RawBytesCodec>,
            RequestRepository<Vec<u8>, RawBytesCodec>,
            RequestRepository<Vec<u8>, RawBytesCodec>,
        >,
        KeyRingSource,
        RotatingTicketFormat,
    ),
    IdentityStatus,
> {
    let page_limit = u16::try_from(effect_server_identity::store::schema::NATIVE_COLLECTION_LIMIT)
        .ok()
        .and_then(NonZeroU16::new)
        .ok_or(IdentityStatus::Configuration)?;
    let record_policy = RecordPolicy {
        max_bytes: rec_bytes,
        page_limit,
    };
    let key_doc_id = Uuid::from_u128(0x4944_454E_5449_5459_4B45_5952_494E_4701);
    let keys = SharedSqlxKeyRepository::new(
        KeyRepository::new(
            backend.shared_backend(),
            config.key_repo_owner.clone(),
            key_doc_id,
            record_policy,
        )
        .with_prepared_memory(Arc::clone(record_memory))
        .map_err(IdentityStatus::from_memory)?,
    );

    let initial_rev = Uuid::new_v4();
    let keyring = KeyRingSource::from_sqlx(&config.initial_keyring_xml, initial_rev, keys.clone())
        .map_err(|e| IdentityStatus::from_identity_error(&e).0)?;

    let ticket_format = RotatingTicketFormat::new(
        keyring.clone(),
        &config.auth_scheme,
        Duration::from_secs(config.session_lifetime_secs),
        OffsetDateTime::now_utc,
    );

    let accounts = identity_store! {
        atomic_accounts;
        backend: backend.shared_backend(),
        token_capacity: challenge_cap,
    };
    let sessions = SessionRepository::new(
        backend.shared_backend(),
        record_policy,
        ticket_format.clone(),
    )
    .with_prepared_memory(Arc::clone(record_memory))
    .map_err(IdentityStatus::from_memory)?;
    let consent = identity_store! {
        record_adapter;
        backend: backend.shared_backend(),
        category: RecordCategory::Consent,
        policy: record_policy,
        codec: RawBytesCodec,
    }
    .with_prepared_memory(Arc::clone(record_memory))
    .map_err(IdentityStatus::from_memory)?;
    let delivery = RequestRepository::new(
        backend.shared_backend(),
        RequestKind::Delivery,
        record_policy,
        RawBytesCodec,
    );
    let notifications = RequestRepository::new(
        backend.shared_backend(),
        RequestKind::Notification,
        record_policy,
        RawBytesCodec,
    );
    let jobs = RequestRepository::new(
        backend.shared_backend(),
        RequestKind::Job,
        record_policy,
        RawBytesCodec,
    );
    let stores = identity_store! {
        backend: backend.clone(),
        accounts: accounts,
        sessions: sessions,
        keys: keys,
        consent: consent,
        delivery: delivery,
        notifications: notifications,
        jobs: jobs,
    }
    .map_err(|e| IdentityStatus::from_identity_error(&e).0)?;
    Ok((stores, keyring, ticket_format))
}

impl IdentityBridgeHandle {
    /// Create a store-agnostic in-memory `IdentityBridgeHandle` inside consumer's dedicated
    /// `Region[IdentitySegment]`.
    ///
    /// # Errors
    /// Returns `IdentityStatus` on undersized budget, invalid config, or allocation failure.
    pub fn create_memory(
        vtable: MojoAllocatorVTable,
        tokio: SharedTokioHandle,
        capacities: IdentityCapacities,
        budget: crate::abi::IdentitySegmentBudget,
        config: ParsedIdentityConfig,
    ) -> Result<Self, IdentityStatus> {
        let vtable_guard = VTableDropGuard::new(vtable);
        let demand = compute_identity_demand(&capacities).map_err(IdentityStatus::from_memory)?;
        validate_identity_budget(&budget, &demand).map_err(IdentityStatus::from_memory)?;
        let memory = Arc::new(
            prepare_identity_segment(vtable_guard.disarm(), &budget)
                .map_err(IdentityStatus::from_memory)?,
        );

        let wf_adm = parse_nonzero_u32(capacities.workflow_admission)?;
        let pw_workers = parse_nonzero_u32(capacities.password_workers)?;
        let pw_managers = parse_nonzero_u32(capacities.password_managers)?;
        let rec_ops = parse_nonzero_u32(capacities.record_operations)?;
        let rec_bytes = parse_nonzero_u32(capacities.record_bytes)?;

        let (recipes, run_frames, grants) = prepare_meta_resources(&memory, &capacities)?;
        let host_cancel = tokio
            .cancellation
            .try_clone()
            .map_err(IdentityStatus::from_memory)?;
        let effect_env = Arc::new(IdentityEffectEnv::new(host_cancel));

        let admission = PreparedProviderAdmission::prepare(
            &memory,
            REGION_ID_ADMISSION,
            wf_adm,
            IDENTITY_CANCEL_LISTENERS,
        )
        .map_err(IdentityStatus::from_memory)?;
        let crypto = Arc::new(
            PreparedIdentityCrypto::prepare(&memory, REGION_ID_CRYPTO, pw_workers, pw_managers)
                .map_err(|e| IdentityStatus::from_identity_error(&e).0)?,
        );
        let memory_records =
            RegionalRecordTable::prepare(&memory, REGION_ID_RECORDS, rec_ops, rec_bytes)
                .map_err(IdentityStatus::from_memory)?;

        let keyring_slot = KeyRingSlot::from_xml(&config.initial_keyring_xml, Uuid::new_v4())
            .map_err(|e| IdentityStatus::from_identity_error(&e).0)?;
        let keyring = KeyRingSource::from_memory(keyring_slot.clone());
        let backend = MemoryNativeBackend::new(OffsetDateTime::now_utc);
        let ticket_format = RotatingTicketFormat::new(
            keyring.clone(),
            &config.auth_scheme,
            Duration::from_secs(config.session_lifetime_secs),
            OffsetDateTime::now_utc,
        );
        let stores = build_memory_stores(&backend, &ticket_format, keyring_slot, &memory_records)?;
        let policy_parts = build_policy_parts(&backend, &config, &keyring, ticket_format)
            .map_err(|e| IdentityStatus::from_identity_error(&e).0)?;
        let components = build_combined_components(&config, Arc::clone(&crypto))
            .map_err(|e| IdentityStatus::from_identity_error(&e).0)?;
        let def_admission = admission.try_clone().map_err(IdentityStatus::from_memory)?;
        let def_recipes = recipes.try_clone().map_err(IdentityStatus::from_memory)?;
        let definition = build_bridge_definition(
            stores,
            components,
            policy_parts,
            GrantPolicy {
                self_lifetime: time::Duration::seconds(config.self_lifetime_secs),
                recent_lifetime: time::Duration::seconds(config.recent_lifetime_secs),
            },
            &memory,
            def_admission,
            def_recipes,
        )
        .map_err(|e| IdentityStatus::from_identity_error(&e).0)?;

        let backend_owner = regional_owner_in(
            TypedIdentityStack {
                definition,
                backend,
            },
            memory
                .allocator(REGION_ID_META)
                .map_err(IdentityStatus::from_memory)?,
        )
        .map_err(IdentityStatus::from_memory)?;
        let inner = Arc::new(IdentityBridgeInner {
            backend: IdentityBackendKind::Memory(backend_owner),
            grants,
            keyring,
            recipes,
            run_frames,
            effect_env,
            admission,
            crypto,
            #[cfg(feature = "sqlx-turso")]
            invocations: None,
            #[cfg(feature = "sqlx-turso")]
            security_records: None,
            #[cfg(feature = "sqlx-turso")]
            record_memory: None,
            memory_records: Some(memory_records),
            config,
            capacities,
            tokio,
            bootstrap_claimed: AtomicBool::new(false),
            memory,
        });
        Ok(Self { inner })
    }

    /// Create a SQLx-backed `IdentityBridgeHandle` sharing an existing `effect_sql::SqlKernel`
    /// (`foreign_keys = ON`) with zero duplicate SQL pools, preparing all 5 untouched regional
    /// pools (`PreparedProviderAdmission`, `PreparedIdentityCrypto`, `PreparedIdentityInvocations`,
    /// `PreparedSecurityRecords` (`clear_zeroed`), `PreparedRecordMemory` (`clear_zeroed`)).
    ///
    /// # Errors
    /// Returns `IdentityStatus` on undersized budget, invalid config, missing `foreign_keys = ON`,
    /// or allocation failure.
    #[cfg(feature = "sqlx-turso")]
    pub fn create_from_sql_kernel(
        vtable: MojoAllocatorVTable,
        tokio: SharedTokioHandle,
        kernel: SqlKernel,
        capacities: IdentityCapacities,
        budget: crate::abi::IdentitySegmentBudget,
        config: ParsedIdentityConfig,
    ) -> Result<Self, IdentityStatus> {
        let vtable_guard = VTableDropGuard::new(vtable);
        let demand = compute_identity_demand(&capacities).map_err(IdentityStatus::from_memory)?;
        validate_identity_budget(&budget, &demand).map_err(IdentityStatus::from_memory)?;
        let memory = Arc::new(
            prepare_identity_segment(vtable_guard.disarm(), &budget)
                .map_err(IdentityStatus::from_memory)?,
        );

        let wf_adm = parse_nonzero_u32(capacities.workflow_admission)?;
        let pw_workers = parse_nonzero_u32(capacities.password_workers)?;
        let pw_managers = parse_nonzero_u32(capacities.password_managers)?;
        let rec_bytes = parse_nonzero_u32(capacities.record_bytes)?;
        let challenge_cap = parse_nonzero_u32(capacities.challenge_capacity)?;

        let (recipes, run_frames, grants) = prepare_meta_resources(&memory, &capacities)?;
        let host_cancel = tokio.cancellation.try_clone().map_err(IdentityStatus::from_memory)?;
        let effect_env = Arc::new(IdentityEffectEnv::new(host_cancel));
        let admission = PreparedProviderAdmission::prepare(
            &memory, REGION_ID_ADMISSION, wf_adm, IDENTITY_CANCEL_LISTENERS,
        )
        .map_err(IdentityStatus::from_memory)?;
        let crypto = Arc::new(
            PreparedIdentityCrypto::prepare(&memory, REGION_ID_CRYPTO, pw_workers, pw_managers)
                .map_err(|e| IdentityStatus::from_identity_error(&e).0)?,
        );
        let pools = prepare_sqlx_pools(&memory, &capacities)?;

        let backend = identity_store! {
            sqlx_kernel;
            kernel: kernel,
            policy: IdentityStoragePolicy {
                challenge_capacity: challenge_cap,
                utc_now: OffsetDateTime::now_utc,
            },
        }
        .map_err(|_| IdentityStatus::SqlFailed)?;
        let backend = identity_store! {
            prepare_invocations;
            source: backend,
            invocations: Arc::clone(&pools.invocations),
        }
        .with_prepared_security_records(Arc::clone(&pools.security_records));

        let (stores, keyring, ticket_format) = build_sqlx_stores(
            &backend,
            &config,
            &pools.record_memory,
            rec_bytes,
            challenge_cap,
        )?;
        let policy_parts = build_policy_parts(&backend, &config, &keyring, ticket_format)
            .map_err(|e| IdentityStatus::from_identity_error(&e).0)?;
        let components = build_combined_components(&config, Arc::clone(&crypto))
            .map_err(|e| IdentityStatus::from_identity_error(&e).0)?;
        let def_admission = admission.try_clone().map_err(IdentityStatus::from_memory)?;
        let def_recipes = recipes.try_clone().map_err(IdentityStatus::from_memory)?;
        let definition = build_bridge_definition(
            stores,
            components,
            policy_parts,
            GrantPolicy {
                self_lifetime: time::Duration::seconds(config.self_lifetime_secs),
                recent_lifetime: time::Duration::seconds(config.recent_lifetime_secs),
            },
            &memory,
            def_admission,
            def_recipes,
        )
        .map_err(|e| IdentityStatus::from_identity_error(&e).0)?;

        let backend_owner = regional_owner_in(
            TypedIdentityStack {
                definition,
                backend,
            },
            memory
                .allocator(REGION_ID_META)
                .map_err(IdentityStatus::from_memory)?,
        )
        .map_err(IdentityStatus::from_memory)?;
        let inner = Arc::new(IdentityBridgeInner {
            backend: IdentityBackendKind::Sqlx(backend_owner),
            grants,
            keyring,
            recipes,
            run_frames,
            effect_env,
            admission,
            crypto,
            invocations: Some(pools.invocations),
            security_records: Some(pools.security_records),
            record_memory: Some(pools.record_memory),
            memory_records: None,
            config,
            capacities,
            tokio,
            bootstrap_claimed: AtomicBool::new(false),
            memory,
        });
        Ok(Self { inner })
    }

    /// Create a SQLx-backed `IdentityBridgeHandle` directly from a live `effect_sql_bridge::client::SqlBridgeClient`.
    ///
    /// Shares the exact underlying `SqlKernel` (`foreign_keys = ON`) with zero duplicate pools.
    ///
    /// # Errors
    /// Propagates `IdentityStatus` from `create_from_sql_kernel`.
    #[cfg(feature = "sqlx-turso")]
    pub fn create_from_sql_bridge_client(
        vtable: MojoAllocatorVTable,
        tokio: SharedTokioHandle,
        sql_client: &effect_sql_bridge::client::SqlBridgeClient,
        capacities: IdentityCapacities,
        budget: crate::abi::IdentitySegmentBudget,
        config: ParsedIdentityConfig,
    ) -> Result<Self, IdentityStatus> {
        Self::create_from_sql_kernel(
            vtable,
            tokio,
            sql_client.kernel().clone(),
            capacities,
            budget,
            config,
        )
    }

    // -----------------------------------------------------------------------
    // Clean Public Rust Accessors for Phase 6 (`effect_server_web`) & Phase 7
    // -----------------------------------------------------------------------

    /// Borrow the shared `IdentityBridgeInner` backing this handle.
    #[must_use]
    pub const fn inner(&self) -> &Arc<IdentityBridgeInner> {
        &self.inner
    }

    /// Borrow the regional `GrantTable` owning issued authentication and authorization grants.
    #[must_use]
    pub fn grants(&self) -> &GrantTable {
        &self.inner.grants
    }

    /// Borrow the regional `PreparedIdentityCrypto` password-hashing pool.
    #[must_use]
    pub fn prepared_crypto(&self) -> &Arc<PreparedIdentityCrypto> {
        &self.inner.crypto
    }

    /// Borrow the regional `PreparedProviderAdmission` workflow admission gate.
    #[must_use]
    pub fn prepared_admission(&self) -> &PreparedProviderAdmission {
        &self.inner.admission
    }

    /// Return the consumer's enabled policy bitmask.
    #[must_use]
    pub fn enabled_policies(&self) -> u32 {
        self.inner.config.enabled_policies
    }

    /// Return the consumer's enabled capability bitmask.
    #[must_use]
    pub fn enabled_capabilities(&self) -> u32 {
        self.inner.config.enabled_capabilities
    }

    /// Snapshot per-partition memory metrics across all 6 Identity partitions.
    ///
    /// # Errors
    /// Propagates `MemoryError`.
    pub fn memory_report(&self) -> Result<IdentityMemoryReport, MemoryError> {
        self.inner.memory_report()
    }
}

fn encode_base64url(bytes: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    let mut out = String::with_capacity(bytes.len().div_ceil(3).saturating_mul(4));
    let (chunks, rem) = bytes.as_chunks::<3>();
    for &[c0, c1, c2] in chunks {
        let b0 = usize::from(c0);
        let b1 = usize::from(c1);
        let b2 = usize::from(c2);
        let n = (b0 << 16) | (b1 << 8) | b2;
        for shift in [18usize, 12, 6, 0] {
            if let Some(&ch) = TABLE.get((n >> shift) & 0x3f) {
                out.push(char::from(ch));
            }
        }
    }
    match rem {
        [b0] => {
            let v0 = usize::from(*b0);
            if let Some(&ch) = TABLE.get(v0 >> 2) {
                out.push(char::from(ch));
            }
            if let Some(&ch) = TABLE.get((v0 & 0x03) << 4) {
                out.push(char::from(ch));
            }
        }
        [b0, b1] => {
            let v0 = usize::from(*b0);
            let v1 = usize::from(*b1);
            if let Some(&ch) = TABLE.get(v0 >> 2) {
                out.push(char::from(ch));
            }
            if let Some(&ch) = TABLE.get(((v0 & 0x03) << 4) | (v1 >> 4)) {
                out.push(char::from(ch));
            }
            if let Some(&ch) = TABLE.get((v1 & 0x0f) << 2) {
                out.push(char::from(ch));
            }
        }
        _ => {}
    }
    out
}

const fn decode_base64_char(b: u8) -> Option<u8> {
    match b {
        b'A'..=b'Z' => Some(b - b'A'),
        b'a'..=b'z' => Some(b - b'a' + 26),
        b'0'..=b'9' => Some(b - b'0' + 52),
        b'-' | b'+' => Some(62),
        b'_' | b'/' => Some(63),
        _ => None,
    }
}

fn decode_base64url(input: &str) -> Option<Vec<u8>> {
    let trimmed = input.trim_end_matches('=');
    let mut out = Vec::with_capacity((trimmed.len().saturating_mul(3)) / 4);
    let mut buf: u32 = 0;
    let mut bits: u32 = 0;
    for b in trimmed.bytes() {
        let val = decode_base64_char(b)?;
        buf = (buf << 6) | u32::from(val);
        bits += 6;
        if bits >= 8 {
            bits -= 8;
            let byte = u8::try_from((buf >> bits) & 0xff).ok()?;
            out.push(byte);
        }
    }
    Some(out)
}

#[derive(serde::Deserialize)]
#[serde(untagged)]
enum JsonBytes {
    Base64(String),
    Array(Vec<u8>),
}

impl JsonBytes {
    fn into_bytes(self) -> Option<Vec<u8>> {
        match self {
            Self::Base64(s) => decode_base64url(&s),
            Self::Array(v) => Some(v),
        }
    }
}

#[derive(serde::Serialize)]
struct PasskeyRpDto<'a> {
    id: &'a str,
    name: &'a str,
}

#[derive(serde::Serialize)]
struct PasskeyUserDto<'a> {
    id: String,
    name: &'a str,
    #[serde(rename = "displayName")]
    display_name: &'a str,
}

#[derive(serde::Serialize)]
struct PasskeyCredParamDto<'a> {
    #[serde(rename = "type")]
    credential_type: &'a str,
    alg: i32,
}

#[derive(serde::Serialize)]
struct PasskeyCredDescriptorDto<'a> {
    #[serde(rename = "type")]
    credential_type: &'a str,
    id: String,
    transports: Option<Vec<&'a str>>,
}

#[derive(serde::Serialize)]
struct PasskeyAuthSelectionDto<'a> {
    #[serde(rename = "residentKey")]
    resident_key: &'a str,
    #[serde(rename = "requireResidentKey")]
    require_resident_key: bool,
    #[serde(rename = "userVerification")]
    user_verification: &'a str,
}

#[derive(serde::Serialize)]
struct PasskeyCreationOptionsDto<'a> {
    rp: PasskeyRpDto<'a>,
    user: PasskeyUserDto<'a>,
    challenge: String,
    #[serde(rename = "pubKeyCredParams")]
    pub_key_cred_params: Vec<PasskeyCredParamDto<'a>>,
    timeout: u64,
    #[serde(rename = "excludeCredentials")]
    exclude_credentials: Vec<PasskeyCredDescriptorDto<'a>>,
    #[serde(rename = "authenticatorSelection")]
    authenticator_selection: PasskeyAuthSelectionDto<'a>,
    attestation: &'a str,
}

#[derive(serde::Serialize)]
struct PasskeyRequestOptionsDto<'a> {
    challenge: String,
    timeout: u64,
    #[serde(rename = "rpId")]
    rp_id: &'a str,
    #[serde(rename = "allowCredentials")]
    allow_credentials: Vec<PasskeyCredDescriptorDto<'a>>,
    #[serde(rename = "userVerification")]
    user_verification: &'a str,
}

fn serialize_creation_options(
    options: &PublicKeyCredentialCreationOptions,
) -> Result<String, IdentityStatus> {
    let params: Vec<PasskeyCredParamDto<'_>> = options
        .public_key_credential_parameters()
        .iter()
        .map(|p| PasskeyCredParamDto {
            credential_type: p.credential_type(),
            alg: p.algorithm(),
        })
        .collect();
    let excluded: Vec<PasskeyCredDescriptorDto<'_>> = options
        .exclude_credentials()
        .iter()
        .map(|d| PasskeyCredDescriptorDto {
            credential_type: d.credential_type(),
            id: encode_base64url(d.id().as_bytes()),
            transports: d
                .transports()
                .map(|ts| ts.iter().map(PasskeyTransport::as_str).collect()),
        })
        .collect();
    let timeout =
        u64::try_from(options.timeout().as_millis()).map_err(|_| IdentityStatus::Invalid)?;
    let sel = options.authenticator_selection();
    let dto = PasskeyCreationOptionsDto {
        rp: PasskeyRpDto {
            id: options.relying_party().id(),
            name: options.relying_party().name(),
        },
        user: PasskeyUserDto {
            id: encode_base64url(options.user().id()),
            name: options.user().name(),
            display_name: options.user().display_name(),
        },
        challenge: encode_base64url(options.challenge().as_bytes()),
        pub_key_cred_params: params,
        timeout,
        exclude_credentials: excluded,
        authenticator_selection: PasskeyAuthSelectionDto {
            resident_key: sel.resident_key(),
            require_resident_key: sel.require_resident_key(),
            user_verification: sel.user_verification().as_str(),
        },
        attestation: options.attestation(),
    };
    serde_json::to_string(&dto).map_err(|_| IdentityStatus::Defect)
}

fn serialize_request_options(
    options: &PublicKeyCredentialRequestOptions,
) -> Result<String, IdentityStatus> {
    let allowed: Vec<PasskeyCredDescriptorDto<'_>> = options
        .allow_credentials()
        .iter()
        .map(|d| PasskeyCredDescriptorDto {
            credential_type: d.credential_type(),
            id: encode_base64url(d.id().as_bytes()),
            transports: d
                .transports()
                .map(|ts| ts.iter().map(PasskeyTransport::as_str).collect()),
        })
        .collect();
    let timeout =
        u64::try_from(options.timeout().as_millis()).map_err(|_| IdentityStatus::Invalid)?;
    let dto = PasskeyRequestOptionsDto {
        challenge: encode_base64url(options.challenge().as_bytes()),
        timeout,
        rp_id: options.relying_party_id(),
        allow_credentials: allowed,
        user_verification: options.user_verification().as_str(),
    };
    serde_json::to_string(&dto).map_err(|_| IdentityStatus::Defect)
}

#[derive(serde::Deserialize)]
struct PasskeyRegistrationDto {
    #[serde(alias = "clientDataJSON")]
    client_data_json: JsonBytes,
    #[serde(alias = "attestationObject")]
    attestation_object: JsonBytes,
    #[serde(default)]
    transports: Option<Vec<String>>,
}

fn parse_registration_response(json: &str) -> Option<PasskeyRegistrationResponse> {
    let dto: PasskeyRegistrationDto = serde_json::from_str(json).ok()?;
    let client_data_json = dto.client_data_json.into_bytes()?;
    let attestation_object = dto.attestation_object.into_bytes()?;
    let transports = match dto.transports {
        Some(list) => {
            let mut out = Vec::with_capacity(list.len());
            for item in list {
                out.push(PasskeyTransport::parse(item).ok()?);
            }
            Some(out)
        }
        None => None,
    };
    Some(PasskeyRegistrationResponse::new(
        client_data_json,
        attestation_object,
        transports,
    ))
}

#[derive(serde::Deserialize)]
struct PasskeyAssertionDto {
    #[serde(alias = "credentialId", alias = "id")]
    credential_id: JsonBytes,
    #[serde(alias = "clientDataJSON")]
    client_data_json: JsonBytes,
    #[serde(alias = "authenticatorData")]
    authenticator_data: JsonBytes,
    signature: JsonBytes,
    #[serde(default, alias = "userHandle")]
    user_handle: Option<JsonBytes>,
}

fn parse_assertion_response(json: &str) -> Option<PasskeyAssertionResponse> {
    let dto: PasskeyAssertionDto = serde_json::from_str(json).ok()?;
    let cred_bytes = dto.credential_id.into_bytes()?;
    let credential_id = PasskeyCredentialId::parse(cred_bytes).ok()?;
    let client_data_json = dto.client_data_json.into_bytes()?;
    let authenticator_data = dto.authenticator_data.into_bytes()?;
    let signature = dto.signature.into_bytes()?;
    let user_handle = match dto.user_handle {
        Some(u) => Some(u.into_bytes()?),
        None => None,
    };
    Some(PasskeyAssertionResponse::new(
        credential_id,
        client_data_json,
        authenticator_data,
        signature,
        user_handle,
    ))
}
