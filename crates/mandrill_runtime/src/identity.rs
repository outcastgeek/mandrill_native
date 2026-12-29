//! Core `crates/effect_server_identity` runtime bridge backed by `REGION_IDENTITY`:
//! - `identity_store!` (`SqlxIdentityStore` + `PreparedIdentityInvocations` +
//!   `PreparedSecurityRecords` + durable `SessionRepository` + `KeyRepository` + `RequestRepository`)
//! - `identity!` (prepared regional definition over `MandrillNativeComponents` wrapping
//!   `CombinedNativeComponents::with_prepared_crypto` + `PreparedIdentityCrypto` + `ProtectedUserStore`)
//! - Durable SQL-backed sessions & revocations persisted across runtime restarts
//! - Active `IdentityAuthority` + `IdentityPolicies` validation across every invocation.

use crate::abi::{
    MandrillEvent, MandrillEventKind, MandrillIdentityAuthCtx, MandrillIdentityGrantKind,
    MandrillStatus,
};
use crate::event_ring::StackFmt;
use crate::ffi::{BridgeResult, RegionalHandleTable, RegionalMap, map_memory_status};
pub use crate::identity_config::{IdentityExtConfig, IdentityPolicyConfig};
use crate::identity_config::{
    FLASH_PURPOSE, SessionEnvelope, check_identity_result, conflict_identity_err,
    log_identity_access_denied_sync, log_identity_capability_missing,
    log_identity_csrf_rejected_sync, log_identity_grant_stale_sync,
    log_identity_login_failed_sync, log_identity_mfa_failed_sync,
    log_identity_session_revoked_sync, make_identity_claim, map_identity_error_ref,
    mint_csrf_proof, protect_cookie_set_header, protect_session_set_cookie, push_str, push_u32,
    record_identity_login_metric_sync, unprotect_cookie_from_header,
    unprotect_session_from_header, uuid_bytes_to_u64, verify_csrf_proof,
};
use crate::identity_keyring::{
    DurableRequestCodec, DurableRequestDoc, IdentityComponentOtel, KeyRingSource,
    MandrillBrowserPolicy, MandrillExternalVerifier, MandrillNativeComponents,
    MandrillPasskeyPolicy, MandrillProtectedStore, PersonalDataJobCodec, PersonalDataJobDoc,
    PreferenceCodec, PreferenceDoc, RotatingTicketFormat, RotatingTokenProvider,
    SharedKeyRepository, bind_protected_user_store, bootstrap_or_reload_keyring_effect,
    open_key_repository, validate_browser_origins,
};
use crate::memory::REGION_IDENTITY;
use crate::runtime::{MandrillRuntimeEnv, MandrillRuntimeInner};
use effect::memory::{Bytes, FramePool, MetadataLock, PreparedMemory, RegionAllocator, RunFrames};
use effect::{
    Effect, EffectConstruction, Exit, LogLevel, PreparedProviderAdmission, effect, effect_fail,
    effect_from_result, effect_map, effect_try_future, memory_write,
};
use effect_tracing::SinkFieldValue;
use effect_server::partition_demand::{fixed_index_demand, frame_pool_demand, run_frames_demand};
use effect_server_identity::authority::{
    EnrollmentGrant, GrantPolicy, IdentityAuthority, IdentityClock, PendingLoginGrant,
    RecentSelfGrant, SelfGrant,
};
use effect_server_identity::capabilities::{IdentityStores, Missing, Selected};
use effect_server_identity::components::{
    BackendRoleClaimsSource, NativeCookiePolicy, NativePrincipalPolicy, PreparedIdentityCrypto,
    PrincipalComponents, SessionIssuance,
};
use effect_server_identity::definition::{
    IdentityDefinition, LoginInput, LoginOutcome, RegistrationInput,
};
use effect_server_identity::native::http::StatusCode;
use effect_server_identity::native::identity::manager::{
    RoleClaimManager, RoleLifecycleManager, SignInService,
};
use effect_server_identity::native::identity::models::{IdentityUser, NormalizedUserName};
use effect_server_identity::native::identity::passkeys::PasskeyUserVerificationRequirement;
use effect_server_identity::native::identity::store::RoleStore;
use effect_server_identity::native::identity::ticket::{
    AuthenticationProperties, AuthenticationTicket, CookieSessionManager, CookieSessionOptions,
};
use effect_server_identity::native::identity::tokens::{
    AuthenticatorTokenProvider, UserTokenProvider,
};
use effect_server_identity::native::time::{Duration, OffsetDateTime};
use effect_server_identity::policies::{
    IdentityPolicies, PrincipalSelection, TicketSelection, TokenSelection,
};
use effect_server_identity::presets::{
    AuthorizationDecision, AuthorizationPolicy, ClaimsIdentityOptions, ConcurrencyStamp,
    EmailAddress, NativeQueryableRoleStore, PurposeProtector, QueryableUserStore,
    RoleClaimAuthorizationPolicy, RoleId, UserId, UserName, UserStore, random_hex_token,
};
use effect_server_identity::store::accounts::AtomicAccounts;
use effect_server_identity::store::auxiliary::{RequestKind, RequestRepository};
use effect_server_identity::store::components::{SessionError, SessionRepository};
use effect_server_identity::store::invocation::PreparedIdentityInvocations;
use effect_server_identity::store::records::{RecordCategory, RecordPolicy, SqlRecordAdapter};
use effect_server_identity::store::schema::PreparedSecurityRecords;
use effect_server_identity::{
    IdentityError, IdentityStoragePolicy, SqlxIdentityStore,
    build_principal_with_role_claims_and_revision, identity, identity_store,
    prepared_provider_admission_partition_demand,
};
use std::alloc::Layout;
use std::num::{NonZeroU16, NonZeroU64, NonZeroUsize};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration as StdDuration, Instant};

const IDENTITY_RECIPE_FRAME_BYTES: usize = 8 * 1024;
const IDENTITY_WORK_FRAME_BYTES: usize = 4 * 1024;
const IDENTITY_CLEANUP_FRAME_BYTES: usize = 32 * 1024;
const IDENTITY_FRAME_ALIGN: usize = 64;
const IDENTITY_CANCEL_LISTENERS: usize = 4;
const IDENTITY_JOURNAL: &str = "_effect_identity_migrations";
const SESSION_RECORD_MAX_BYTES: usize = 32 * 1024;
const PREFERENCE_RECORD_MAX_BYTES: usize = 64 * 1024;
const DURABLE_REQUEST_MAX_BYTES: usize = 64 * 1024;
const JOB_RECORD_MAX_BYTES: usize = 256 * 1024;
const ATOMIC_ACCOUNTS_TOKEN_CAP: usize = 64;
const SECURITY_RECORD_BYTES: usize = 8 * 1024;
const SECURITY_RECORDS_PER_LANE: usize = 16;
const DEFAULT_BEARER_ACCESS_SECS: u64 = 3600;
const MAX_PENDING_LOGINS: usize = 512;
const MAX_PENDING_ENROLLMENTS: usize = 256;

pub type RuntimeIdentityStores = IdentityStores<
    SqlxIdentityStore,
    Selected<AtomicAccounts>,
    Selected<SessionRepository<RotatingTicketFormat>>,
    Selected<SharedKeyRepository>,
    Missing,
    Missing,
    Missing,
    Missing,
    Missing,
    Selected<SqlRecordAdapter<PreferenceDoc, PreferenceCodec>>,
    Selected<RequestRepository<DurableRequestDoc, DurableRequestCodec>>,
    Selected<RequestRepository<DurableRequestDoc, DurableRequestCodec>>,
    Selected<RequestRepository<PersonalDataJobDoc, PersonalDataJobCodec>>,
    Missing,
    Missing,
    Missing,
>;

pub type RuntimeCookiePolicy = NativeCookiePolicy<CookieSessionManager<RotatingTicketFormat>>;

pub type RuntimeIdentityPolicies = IdentityPolicies<
    Missing,
    Selected<AuthenticatorTokenProvider>,
    Selected<MandrillExternalVerifier>,
    Selected<MandrillPasskeyPolicy>,
    Selected<RotatingTokenProvider>,
    Selected<MandrillBrowserPolicy>,
    Missing,
    Missing,
    Missing,
    Selected<NativePrincipalPolicy>,
    Selected<RotatingTokenProvider>,
    Selected<RuntimeCookiePolicy>,
    Selected<KeyRingSource>,
>;

pub type RuntimeIdentityDef = IdentityDefinition<
    RuntimeIdentityStores,
    MandrillNativeComponents,
    RuntimeIdentityPolicies,
    fn(IdentityError) -> MandrillStatus,
>;

pub struct IdentityRegionBacking {
    pub construction: EffectConstruction<MandrillRuntimeEnv, MandrillStatus>,
    pub run_frames: RunFrames,
}

struct PreparedPools {
    recipes: FramePool<'static>,
    run_frames: RunFrames,
    crypto: Arc<PreparedIdentityCrypto>,
    invocations: Arc<PreparedIdentityInvocations>,
    security: Arc<PreparedSecurityRecords>,
    admission: PreparedProviderAdmission,
}

#[derive(Clone, Copy)]
struct IdentityPoolShape {
    invocations: usize,
    recipes: usize,
    work_frames: usize,
    cleanup_frames: usize,
    cancellations: usize,
    sec_lanes: NonZeroUsize,
}

fn prepare_identity_pools(
    memory: &PreparedMemory<'static>,
    policy: &IdentityPolicyConfig,
    pending_cap: usize,
    enrollment_cap: usize,
    outcome_cap: usize,
) -> BridgeResult<PreparedPools> {
    let usage = memory
        .usage(REGION_IDENTITY)
        .map_err(|e| (map_memory_status(e), "REGION_IDENTITY is not configured"))?;
    let avail = usage.committed.get().saturating_sub(usage.active_backing.get());
    let recipe_layout = Layout::from_size_align(IDENTITY_RECIPE_FRAME_BYTES, IDENTITY_FRAME_ALIGN)
        .map_err(|_| (MandrillStatus::InternalDefect, "invalid identity recipe layout"))?;
    let work_layout = Layout::from_size_align(IDENTITY_WORK_FRAME_BYTES, IDENTITY_FRAME_ALIGN)
        .map_err(|_| (MandrillStatus::InternalDefect, "invalid identity work layout"))?;
    let cleanup_layout =
        Layout::from_size_align(IDENTITY_CLEANUP_FRAME_BYTES, IDENTITY_FRAME_ALIGN)
            .map_err(|_| (MandrillStatus::InternalDefect, "invalid identity cleanup layout"))?;
    let table_bytes = fixed_index_demand::<String, PendingLoginGrant>(pending_cap)
        .and_then(|d| d.checked_add(fixed_index_demand::<String, RecentSelfGrant>(pending_cap)?))
        .and_then(|d| {
            d.checked_add(fixed_index_demand::<String, EnrollmentGrant>(
                enrollment_cap,
            )?)
        })
        .and_then(|d| {
            d.checked_add(fixed_index_demand::<u64, Arc<RetainedAuthOutcome>>(outcome_cap)?)
        })
        .map_err(|e| (map_memory_status(e), "identity regional table demand overflow"))?
        .bytes
        .get();

    let shape = select_pool_shape(
        avail,
        recipe_layout,
        work_layout,
        cleanup_layout,
        policy,
        table_bytes,
    )?;
    let sec_records = NonZeroUsize::MIN.saturating_add(SECURITY_RECORDS_PER_LANE - 1);
    let crypto_managers = policy.admission_limit.max(policy.crypto_workers);

    let crypto = Arc::new(
        PreparedIdentityCrypto::prepare(
            memory,
            REGION_IDENTITY,
            policy.crypto_workers,
            crypto_managers,
        )
        .map_err(|e| (map_identity_error_ref(&e), "PreparedIdentityCrypto setup failed"))?,
    );
    let invocations = Arc::new(
        identity_store! {
            invocation_pool;
            memory: memory,
            region: REGION_IDENTITY,
            capacity: shape.invocations,
        }
        .map_err(|e| (map_memory_status(e), "PreparedIdentityInvocations setup failed"))?,
    );
    let security = Arc::new(
        PreparedSecurityRecords::prepare(
            memory,
            REGION_IDENTITY,
            shape.sec_lanes,
            sec_records,
            Bytes::new(SECURITY_RECORD_BYTES),
        )
        .map_err(|e| (map_memory_status(e), "PreparedSecurityRecords setup failed"))?,
    );
    let admission = PreparedProviderAdmission::prepare(
        memory,
        REGION_IDENTITY,
        policy.admission_limit,
        0,
    )
    .map_err(|e| (map_memory_status(e), "PreparedProviderAdmission setup failed"))?;
    let recipes = memory
        .frames(REGION_IDENTITY, shape.recipes, recipe_layout)
        .map_err(|e| (map_memory_status(e), "identity recipe FramePool allocation failed"))?;
    let work = memory
        .frames(REGION_IDENTITY, shape.work_frames, work_layout)
        .map_err(|e| (map_memory_status(e), "identity work FramePool allocation failed"))?;
    let cleanup = memory
        .frames(REGION_IDENTITY, shape.cleanup_frames, cleanup_layout)
        .map_err(|e| (map_memory_status(e), "identity cleanup FramePool allocation failed"))?;
    let run_frames = RunFrames::new(work, cleanup)
        .and_then(|rf| {
            rf.with_cancellation(memory, REGION_IDENTITY, shape.cancellations, IDENTITY_CANCEL_LISTENERS)
        })
        .map_err(|e| (map_memory_status(e), "identity RunFrames preparation failed"))?;
    Ok(PreparedPools { recipes, run_frames, crypto, invocations, security, admission })
}

fn select_pool_shape(
    avail: usize,
    recipe_layout: Layout,
    work_layout: Layout,
    cleanup_layout: Layout,
    policy: &IdentityPolicyConfig,
    table_bytes: usize,
) -> BridgeResult<IdentityPoolShape> {
    const TIERS: &[(usize, usize, usize, usize, usize, usize)] = &[
        (16, 48, 96, 32, 32, 4),
        (8, 32, 48, 16, 16, 4),
        (4, 24, 32, 12, 8, 2),
        (2, 16, 24, 8, 8, 1),
    ];
    let crypto_managers = policy.admission_limit.max(policy.crypto_workers);
    let fixed_bytes = PreparedIdentityCrypto::partition_demand(crypto_managers)
        .and_then(|d| {
            d.checked_add(prepared_provider_admission_partition_demand(0)?)
        })
        .and_then(|d| d.checked_add(RuntimeIdentityDef::prepared_partition_demand()?))
        .map_err(|e| (map_memory_status(e), "identity fixed demand overflow"))?
        .bytes
        .get();
    let sec_records = NonZeroUsize::MIN.saturating_add(SECURITY_RECORDS_PER_LANE - 1);
    for &(invocations, recipes, work_frames, cleanup_frames, cancellations, lane_count) in TIERS {
        let Some(sec_lanes) = NonZeroUsize::new(lane_count) else {
            continue;
        };
        let recipe_bytes = frame_pool_demand(recipes, recipe_layout)
            .map_err(|e| (map_memory_status(e), "identity recipe demand overflow"))?
            .bytes
            .get();
        let run_bytes = run_frames_demand(
            work_frames,
            work_layout,
            cleanup_frames,
            cleanup_layout,
            cancellations,
            IDENTITY_CANCEL_LISTENERS,
            0,
            0,
        )
        .map_err(|e| (map_memory_status(e), "identity run_frames demand overflow"))?
        .bytes
        .get();
        let inv_bytes = PreparedIdentityInvocations::partition_demand(invocations)
            .map_err(|e| (map_memory_status(e), "identity invocation demand overflow"))?
            .bytes
            .get();
        let sec_bytes = PreparedSecurityRecords::partition_demand(
            sec_lanes,
            sec_records,
            Bytes::new(SECURITY_RECORD_BYTES),
        )
        .map_err(|e| (map_memory_status(e), "identity security demand overflow"))?
        .bytes
        .get();
        let total = fixed_bytes
            .saturating_add(recipe_bytes)
            .saturating_add(run_bytes)
            .saturating_add(inv_bytes)
            .saturating_add(sec_bytes)
            .saturating_add(table_bytes);
        if total <= avail {
            return Ok(IdentityPoolShape {
                invocations,
                recipes,
                work_frames,
                cleanup_frames,
                cancellations,
                sec_lanes,
            });
        }
    }
    Err((
        MandrillStatus::MemoryUnderbudget,
        "REGION_IDENTITY byte budget insufficient for prepared identity pools",
    ))
}

pub struct IdentityEngine {
    pub backend: SqlxIdentityStore,
    pub definition: RuntimeIdentityDef,
    pub key_repo: SharedKeyRepository,
    pub sessions: SessionRepository<RotatingTicketFormat>,
    pub token_provider: RotatingTokenProvider,
    pub protected_store: MandrillProtectedStore,
    pub protector: Arc<PurposeProtector>,
    pub claims_options: ClaimsIdentityOptions,
    pub policy: IdentityPolicyConfig,
    pub backing: IdentityRegionBacking,
}

/// Retained authentication context backing stable `BorrowedSlice` pointers for C-ABI callers.
pub struct RetainedAuthOutcome {
    pub is_authenticated: bool,
    pub grant_mask: u32,
    pub policy_revision: u64,
    pub user_id: Box<[u8]>,
    pub concurrency_stamp: Box<[u8]>,
    pub csrf_token: Box<[u8]>,
    pub username: String,
    pub roles_nl: String,
    pub perms_nl: String,
    pub set_cookie: Option<String>,
    pub pending_2fa_token: Option<String>,
}

impl RetainedAuthOutcome {
    #[must_use]
    pub fn as_abi_ctx(&self) -> MandrillIdentityAuthCtx {
        MandrillIdentityAuthCtx {
            is_authenticated: u32::from(self.is_authenticated),
            grant_mask: self.grant_mask,
            policy_revision: self.policy_revision,
            user_id: native_interop::BorrowedSlice::from_slice(&self.user_id),
            concurrency_stamp: native_interop::BorrowedSlice::from_slice(&self.concurrency_stamp),
            csrf_token: native_interop::BorrowedSlice::from_slice(&self.csrf_token),
        }
    }

    #[must_use]
    pub fn pending_2fa(token: String) -> Self {
        Self {
            is_authenticated: false,
            grant_mask: 0,
            policy_revision: 0,
            user_id: Box::new([]),
            concurrency_stamp: Box::new([]),
            csrf_token: Box::new([]),
            username: String::new(),
            roles_nl: String::new(),
            perms_nl: String::new(),
            set_cookie: None,
            pending_2fa_token: Some(token),
        }
    }
}

/// Live authorization check parameters shared by sync & async C-ABI entrypoints.
pub struct LiveAuthzRequest {
    pub user_id: String,
    pub expected_revision: u64,
    pub permission: String,
    pub role: String,
    pub require_recent_auth: bool,
    pub method: String,
    pub uri: String,
    pub session_id: String,
    pub csrf_token: String,
}

/// Complete `effect_server_identity` state owned by `MandrillRuntimeInner`.
/// All session and revocation state lives durably in SQL `SessionRepository`;
/// pending 2FA grants, recent-auth grants, passkey enrollments, and retained async outcomes
/// live strictly inside `REGION_IDENTITY`.
pub struct IdentityState {
    pub env: Arc<MandrillRuntimeEnv>,
    alloc: Option<RegionAllocator<'static>>,
    pub engine: MetadataLock<Option<Arc<IdentityEngine>>>,
    pub pending_logins: RegionalMap<String, PendingLoginGrant>,
    pub recent_grants: RegionalMap<String, RecentSelfGrant>,
    pub pending_enrollments: RegionalMap<String, EnrollmentGrant>,
    pub outcomes: RegionalHandleTable<Arc<RetainedAuthOutcome>>,
    pub last_sync_ctx: MetadataLock<Option<Arc<RetainedAuthOutcome>>>,
    pub passkey_policy: MandrillPasskeyPolicy,
    pub external_verifier: MandrillExternalVerifier,
    pub browser_origins: Arc<MetadataLock<Option<Arc<[String]>>>>,
    pub ext_config: MetadataLock<IdentityExtConfig>,
    pub next_id: AtomicU64,
}

impl IdentityState {
    #[must_use]
    pub fn new(env: Arc<MandrillRuntimeEnv>, alloc: Option<RegionAllocator<'static>>) -> Self {
        Self {
            env,
            alloc,
            engine: MetadataLock::new(None),
            pending_logins: RegionalMap::new(),
            recent_grants: RegionalMap::new(),
            pending_enrollments: RegionalMap::new(),
            outcomes: RegionalHandleTable::new(),
            last_sync_ctx: MetadataLock::new(None),
            passkey_policy: MandrillPasskeyPolicy::unconfigured(),
            external_verifier: MandrillExternalVerifier::empty(),
            browser_origins: Arc::new(MetadataLock::new(None)),
            ext_config: MetadataLock::new(IdentityExtConfig::default()),
            next_id: AtomicU64::new(1),
        }
    }

    const fn require_alloc(&self) -> BridgeResult<&RegionAllocator<'static>> {
        match self.alloc.as_ref() {
            Some(alloc) => Ok(alloc),
            None => Err((MandrillStatus::SubsystemDisabled, "identity partition disabled")),
        }
    }

    #[must_use]
    fn pending_login_capacity(&self) -> usize {
        MAX_PENDING_LOGINS.min(self.env.handle_capacity())
    }

    #[must_use]
    fn pending_enrollment_capacity(&self) -> usize {
        MAX_PENDING_ENROLLMENTS.min(self.env.handle_capacity())
    }

    pub fn shutdown(&self) {
        self.last_sync_ctx.with(|slot| *slot = None);
        self.outcomes.clear_and_release();
        self.pending_logins.clear_and_release();
        self.recent_grants.clear_and_release();
        self.pending_enrollments.clear_and_release();
        self.passkey_policy.clear();
        self.external_verifier.clear();
        self.browser_origins.with(|slot| *slot = None);
        self.ext_config
            .with(|slot| *slot = IdentityExtConfig::default());
        self.engine.with(|slot| *slot = None);
    }

    pub fn require_engine(&self) -> BridgeResult<Arc<IdentityEngine>> {
        self.engine
            .with(|slot| slot.clone())
            .ok_or((MandrillStatus::SubsystemDisabled, "identity subsystem not initialized"))
    }

    pub fn retain_pending_login(&self, pending: PendingLoginGrant) -> BridgeResult<String> {
        let alloc = self.require_alloc()?;
        let token = random_hex_token(24)
            .map_err(|_| (MandrillStatus::InternalDefect, "pending 2FA token entropy failed"))?;
        let _ = self.pending_logins.insert_in(
            alloc,
            self.pending_login_capacity(),
            token.clone(),
            pending,
            "pending 2FA table full",
        )?;
        Ok(token)
    }

    pub fn retain_pending_login_with_token(
        &self,
        token: &str,
        pending: PendingLoginGrant,
    ) -> BridgeResult<()> {
        let alloc = self.require_alloc()?;
        let _ = self.pending_logins.insert_in(
            alloc,
            self.pending_login_capacity(),
            token.trim().to_owned(),
            pending,
            "pending 2FA table full",
        )?;
        Ok(())
    }

    pub fn take_pending_login(&self, token: &str) -> BridgeResult<PendingLoginGrant> {
        self.pending_logins
            .remove(&token.trim().to_owned())
            .ok_or_else(|| {
                log_identity_mfa_failed_sync(
                    &self.env,
                    "pending_token",
                    "invalid_or_expired_token",
                );
                (MandrillStatus::Unauthorized, "invalid or expired pending 2FA token")
            })
    }

    pub fn retain_recent_grant(
        &self,
        session_id: &str,
        recent: RecentSelfGrant,
    ) -> BridgeResult<()> {
        let alloc = self.require_alloc()?;
        let _ = self.recent_grants.insert_in(
            alloc,
            self.pending_login_capacity(),
            session_id.to_owned(),
            recent,
            "recent auth grant table full",
        )?;
        Ok(())
    }

    pub fn take_recent_grant_for_cookie(
        &self,
        cookie_header: &str,
    ) -> BridgeResult<(Arc<IdentityEngine>, String, RecentSelfGrant)> {
        let engine = self.require_engine()?;
        let env_data =
            unprotect_session_from_header(&engine.protector, &engine.policy, cookie_header)
                .map_err(|_| (MandrillStatus::Unauthorized, "invalid session cookie"))?;
        if env_data.session_id.is_empty() || env_data.user_id.is_empty() {
            return Err((MandrillStatus::Unauthorized, "anonymous session cookie"));
        }
        let sid = env_data.session_id;
        let recent = self.recent_grants.remove(&sid).ok_or_else(|| {
            log_identity_grant_stale_sync(
                &self.env,
                "recent_required",
                "missing",
                "recent_grant_missing",
            );
            (
                MandrillStatus::StaleGrant,
                "recent authentication required (call step-up or re-login)",
            )
        })?;
        Ok((engine, sid, recent))
    }

    pub fn retain_enrollment_grant(&self, grant: EnrollmentGrant) -> BridgeResult<String> {
        let alloc = self.require_alloc()?;
        let token = random_hex_token(24).map_err(|_| {
            (
                MandrillStatus::InternalDefect,
                "passkey enrollment token entropy failed",
            )
        })?;
        let _ = self.pending_enrollments.insert_in(
            alloc,
            self.pending_enrollment_capacity(),
            token.clone(),
            grant,
            "passkey enrollment table full",
        )?;
        Ok(token)
    }

    pub fn take_enrollment_grant(&self, token: &str) -> BridgeResult<EnrollmentGrant> {
        self.pending_enrollments
            .remove(&token.trim().to_owned())
            .ok_or((
                MandrillStatus::Unauthorized,
                "invalid or expired passkey enrollment token",
            ))
    }

    /// Configure strictly additive extended options (`TokenOptions`, `UserOptions`, extra claims).
    /// Applies cleanly both before and after `init` / `init_with_config_v2`.
    pub fn configure_ext(
        &self,
        rt: &MandrillRuntimeInner,
        ext: IdentityExtConfig,
    ) -> BridgeResult<()> {
        let _ = self.require_alloc()?;
        let mut candidate = self.engine.with(|slot| {
            slot.as_ref()
                .map_or_else(IdentityPolicyConfig::default, |eng| eng.policy.clone())
        });
        candidate.apply_ext_config(&ext)?;
        candidate.validate()?;
        let native_options = candidate.build_native_identity_options()?;
        self.ext_config.with(|slot| *slot = ext);

        let Some((backend, key_repo, protector)) = self.engine.with(|slot| {
            slot.as_ref().map(|eng| {
                (
                    eng.backend.clone(),
                    eng.key_repo.clone(),
                    Arc::clone(&eng.protector),
                )
            })
        }) else {
            return Ok(());
        };
        let initial_snap = key_repo
            .repo()
            .snapshot()
            .map_err(|_| (MandrillStatus::InternalDefect, "identity keyring snapshot missing"))?;

        self.pending_logins.clear_and_release();
        self.recent_grants.clear_and_release();
        self.pending_enrollments.clear_and_release();
        let old = self.engine.with(Option::take);
        drop(old);

        let pools = prepare_identity_pools(
            &rt.memory,
            &candidate,
            self.pending_login_capacity(),
            self.pending_enrollment_capacity(),
            self.env.handle_capacity(),
        )?;
        let engine = Arc::new(assemble_identity_engine(
            rt,
            EngineInitParts {
                backend,
                key_repo,
                initial_snap,
                protector,
                native_options,
                policy: candidate,
                pools,
                passkey_policy: self.passkey_policy.clone(),
                external_verifier: self.external_verifier.clone(),
                browser_origins: Arc::clone(&self.browser_origins),
            },
        )?);
        self.engine.with(|slot| *slot = Some(Arc::clone(&engine)));
        self.log_identity_initialized(&engine);
        drop(engine);
        Ok(())
    }

    fn log_identity_initialized(&self, engine: &IdentityEngine) {
        let durable_sessions = engine.policy.enable_durable_sessions;
        let cookie_secure = engine.policy.cookie_secure;
        let same_site = engine.policy.same_site_str();
        let lockout_enabled = engine.policy.lockout.on_failure;
        let max_failed_attempts = engine.policy.lockout.max_failed_attempts;
        let pbkdf2_iterations = engine.policy.pbkdf2_iterations;
        self.env.otel_emit_borrowed(
            LogLevel::Info,
            "effect_server_identity::init",
            "identity.initialized",
            &[
                ("durable_sessions", SinkFieldValue::Bool(durable_sessions)),
                ("cookie_secure", SinkFieldValue::Bool(cookie_secure)),
                ("same_site", SinkFieldValue::Str(same_site)),
                ("lockout_enabled", SinkFieldValue::Bool(lockout_enabled)),
                (
                    "max_failed_attempts",
                    SinkFieldValue::I64(i64::from(max_failed_attempts)),
                ),
                (
                    "pbkdf2_iterations",
                    SinkFieldValue::I64(i64::from(pbkdf2_iterations)),
                ),
            ],
        );
    }

    /// Configure explicit `WebAuthn`/Passkey relying-party ID, display name, trusted origins,
    /// and user verification policy (`0` = Required, `1` = Preferred, `2` = Discouraged).
    pub fn configure_passkeys(
        &self,
        rp_id: &str,
        rp_name: &str,
        origins_nl: &str,
        user_verification: u32,
    ) -> BridgeResult<()> {
        let uv = match user_verification {
            0 => PasskeyUserVerificationRequirement::Required,
            1 => PasskeyUserVerificationRequirement::Preferred,
            2 => PasskeyUserVerificationRequirement::Discouraged,
            _ => {
                return Err((
                    MandrillStatus::InvalidConfig,
                    "invalid passkey user_verification enum (0=Required, 1=Preferred, 2=Discouraged)",
                ));
            }
        };
        let origins: Vec<String> = origins_nl
            .lines()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned)
            .collect();
        self.passkey_policy
            .configure(rp_id.trim(), rp_name.trim(), origins, uv)
            .map_err(|_| (MandrillStatus::InvalidConfig, "invalid passkey relying-party config"))
    }

    /// Register or rotate an allowlisted external identity provider with a `>= 32`-byte signing key.
    pub fn configure_external_provider(
        &self,
        provider: &str,
        signing_key: &[u8],
    ) -> BridgeResult<()> {
        let alloc = self.require_alloc()?;
        let cap = self.env.handle_capacity().max(16);
        self.external_verifier
            .configure_provider(alloc, cap, provider, signing_key)
            .map_err(|st| (st, "invalid external provider configuration"))
    }

    /// Mint a cryptographically signed, time-bounded external assertion for an allowlisted provider.
    pub fn sign_external_assertion(
        &self,
        provider: &str,
        provider_key: &str,
        email: &str,
        ttl_secs: i64,
    ) -> BridgeResult<String> {
        self.external_verifier
            .sign_assertion(provider, provider_key, email, ttl_secs)
            .map_err(|st| (st, "external assertion signing failed"))
    }

    /// Configure explicit trusted browser origins (`\n`-separated) for `MandrillBrowserPolicy`.
    pub fn configure_browser(&self, origins_nl: &str) -> BridgeResult<()> {
        let origins: Vec<String> = origins_nl
            .lines()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToOwned::to_owned)
            .collect();
        if origins.is_empty() || origins.len() > 16 {
            return Err((
                MandrillStatus::InvalidConfig,
                "browser origins must contain 1..=16 trusted origin URLs",
            ));
        }
        let validated = if let Some(engine) = self.engine.with(|slot| slot.clone()) {
            validate_browser_origins(&engine.backend, origins, &engine.policy.auth_cookie_name)
                .map_err(|_| (MandrillStatus::InvalidConfig, "invalid trusted browser origin"))?
        } else {
            validate_browser_origin_syntax(&origins)?;
            origins
        };
        self.browser_origins
            .with(|slot| *slot = Some(Arc::from(validated)));
        Ok(())
    }

    /// Run a typed Identity `Effect` synchronously on `REGION_IDENTITY`'s dedicated `RunFrames`.
    pub fn run_sync<A: Send + 'static>(
        &self,
        program: &Effect<A, MandrillStatus, MandrillRuntimeEnv>,
        context: &'static str,
    ) -> BridgeResult<A> {
        let engine = self.require_engine()?;
        let frames = engine
            .backing
            .run_frames
            .try_clone()
            .map_err(|e| (map_memory_status(e), "identity RunFrames clone refused"))?;
        drop(engine);
        let res = run_effect_with_frames(&self.env, program, frames, context);
        if let Err((MandrillStatus::MissingCapability, _)) = res {
            log_identity_capability_missing(&self.env, "policy_or_capability", context);
        }
        res
    }

    /// Initialize `SqlxIdentityStore` and prepared `identity!` definition with default policy.
    pub fn init(
        &self,
        rt: &MandrillRuntimeInner,
        sql_pool_id: u64,
        cookie_key: &[u8],
    ) -> BridgeResult<()> {
        self.init_with_config(rt, sql_pool_id, cookie_key, IdentityPolicyConfig::default())
    }

    /// Initialize full prepared `effect_server_identity` engine with validated V1 or V2 policy.
    pub fn init_with_config(
        &self,
        rt: &MandrillRuntimeInner,
        sql_pool_id: u64,
        cookie_key: &[u8],
        mut policy: IdentityPolicyConfig,
    ) -> BridgeResult<()> {
        let _ = self.require_alloc()?;
        let ext = self.ext_config.with(|c| c.clone());
        policy.apply_ext_config(&ext)?;
        policy.validate()?;
        let native_options = policy.build_native_identity_options()?;
        let protector = Arc::new(PurposeProtector::from_raw_key(cookie_key).map_err(|_| {
            (MandrillStatus::InvalidConfig, "identity cookie key must be >= 32 bytes")
        })?);
        drop(rt.sql.pool_kernel(sql_pool_id)?);

        // Release any prior engine and regional tables so their `REGION_IDENTITY` backing returns before re-preparing.
        self.pending_logins.clear_and_release();
        self.recent_grants.clear_and_release();
        self.pending_enrollments.clear_and_release();
        let prior = self.engine.with(Option::take);
        drop(prior);

        let pools = prepare_identity_pools(
            &rt.memory,
            &policy,
            self.pending_login_capacity(),
            self.pending_enrollment_capacity(),
            self.env.handle_capacity(),
        )?;
        let (backend, key_repo, initial_snap) = {
            let pool = rt.sql.pool_kernel(sql_pool_id)?.pool().clone();
            self.bootstrap_backend_and_keyring(pool, &policy, &pools, cookie_key)?
        };
        let engine = Arc::new(assemble_identity_engine(
            rt,
            EngineInitParts {
                backend,
                key_repo,
                initial_snap,
                protector,
                native_options,
                policy,
                pools,
                passkey_policy: self.passkey_policy.clone(),
                external_verifier: self.external_verifier.clone(),
                browser_origins: Arc::clone(&self.browser_origins),
            },
        )?);
        self.engine.with(|slot| *slot = Some(Arc::clone(&engine)));
        self.log_identity_initialized(&engine);
        drop(engine);
        Ok(())
    }

    fn bootstrap_backend_and_keyring(
        &self,
        pool: effect_sql::sqlx::TursoPool,
        policy: &IdentityPolicyConfig,
        pools: &PreparedPools,
        cookie_key: &[u8],
    ) -> BridgeResult<(
        SqlxIdentityStore,
        SharedKeyRepository,
        effect_server_identity::store::components::KeyRingSnapshot,
    )> {
        let challenge_cap = policy.challenge_capacity;
        let inv_pool = Arc::clone(&pools.invocations);
        let sec_pool = Arc::clone(&pools.security);
        let seed_key = cookie_key.to_vec();
        let init_frames = pools
            .run_frames
            .try_clone()
            .map_err(|e| (map_memory_status(e), "identity init RunFrames clone refused"))?;
        let init_eff = effect_try_future! {
            once;
            body: move |_cancel| async move {
                let raw_backend = identity_store! {
                    sqlx;
                    pool: pool,
                    policy: IdentityStoragePolicy {
                        challenge_capacity: challenge_cap,
                        utc_now: OffsetDateTime::now_utc,
                    },
                }
                .map_err(|_| MandrillStatus::IoError)?;
                let backend = identity_store! {
                    prepare_invocations;
                    source: raw_backend,
                    invocations: inv_pool,
                }
                .with_prepared_security_records(sec_pool);
                backend
                    .initialize_with_journal(IDENTITY_JOURNAL)
                    .await
                    .map_err(|_| MandrillStatus::IoError)?;
                let key_repo = open_key_repository(backend.clone())?;
                Ok::<(SqlxIdentityStore, SharedKeyRepository), MandrillStatus>((backend, key_repo))
            },
            on_error: core::convert::identity,
        };
        let (backend, key_repo) =
            run_effect_with_frames(&self.env, &init_eff, init_frames, "identity store init failed")?;
        let keyring_frames = pools
            .run_frames
            .try_clone()
            .map_err(|e| (map_memory_status(e), "identity keyring RunFrames clone refused"))?;
        let keyring_eff =
            bootstrap_or_reload_keyring_effect(key_repo.clone(), seed_key, Arc::clone(&self.env));
        let initial_snap = run_effect_with_frames(
            &self.env,
            &keyring_eff,
            keyring_frames,
            "identity keyring bootstrap failed",
        )?;
        Ok((backend, key_repo, initial_snap))
    }

    // -----------------------------------------------------------------------
    // Unified Framed `Effect` Builders (Shared 1-for-1 by Sync & Async C-ABI)
    // -----------------------------------------------------------------------

    /// Unprivileged user signup via `identity! { register(...) }`. Never mints admin/role grants.
    pub fn make_signup_effect(
        &self,
        email_or_username: &str,
        password: &str,
    ) -> BridgeResult<Effect<RetainedAuthOutcome, MandrillStatus, MandrillRuntimeEnv>> {
        let engine = self.require_engine()?;
        let uname = UserName::parse(email_or_username)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid username/email"))?;
        let mut user = IdentityUser::with_user_name(uname);
        if email_or_username.contains('@') {
            let parsed_email = EmailAddress::parse(email_or_username)
                .map_err(|_| (MandrillStatus::InvalidArg, "invalid email address"))?;
            user = user.with_email(Some(parsed_email));
        }
        let reg = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            register(RegistrationInput {
                user,
                password: password.to_owned(),
            }),
        };
        drop(engine);
        Ok(effect_map! {
            program: reg,
            map: |acc| {
                let uid = acc.id.to_string();
                let username = acc.user_name.unwrap_or_default();
                RetainedAuthOutcome {
                    is_authenticated: false,
                    grant_mask: 0,
                    policy_revision: 0,
                    user_id: uid.into_bytes().into_boxed_slice(),
                    concurrency_stamp: Box::new([]),
                    csrf_token: Box::new([]),
                    username,
                    roles_nl: String::new(),
                    perms_nl: String::new(),
                    set_cookie: None,
                    pending_2fa_token: None,
                }
            },
        })
    }

    /// Password login via `identity! { login(...) }` + durable `SessionRepository` storage.
    /// Returns `(MandrillStatus::Ok, outcome)` on completion or `(MandrillStatus::RequiresTwoFactor, outcome)` on 2FA pending.
    pub fn make_login_effect(
        self: &Arc<Self>,
        email_or_username: &str,
        password: &str,
        persistent: bool,
    ) -> BridgeResult<Effect<(MandrillStatus, RetainedAuthOutcome), MandrillStatus, MandrillRuntimeEnv>>
    {
        let uname = UserName::parse(email_or_username)
            .map_err(|_| (MandrillStatus::Unauthorized, "invalid username"))?;
        let engine = self.require_engine()?;
        let login_eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            login(LoginInput {
                user_name: uname.to_string(),
                password: password.to_owned(),
                persistent,
                lockout_on_failure: engine.policy.lockout.on_failure,
            }),
        };
        let eng_for_body = Arc::clone(&engine);
        let state = Arc::clone(self);
        let subject_for_log = uname.to_string();
        let bound = effect! {
            bind;
            storage: &engine.backing.construction,
            program: login_eff,
            body: move |outcome: LoginOutcome| {
                finish_login_outcome_effect(
                    &state,
                    Arc::clone(&eng_for_body),
                    outcome,
                    subject_for_log.clone(),
                )
            },
        };
        drop(engine);
        Ok(bound)
    }

    /// Logout: revoke durable `SessionRepository` entry in SQL and return clearing `Set-Cookie`.
    pub fn logout(&self, cookie_header: &str) -> BridgeResult<String> {
        let engine = self.require_engine()?;
        let env_opt =
            unprotect_session_from_header(&engine.protector, &engine.policy, cookie_header).ok();
        let clear = engine
            .policy
            .format_set_cookie(&engine.policy.auth_cookie_name, "", true);
        if let Some(env_data) = env_opt
            && !env_data.session_id.is_empty()
            && !env_data.user_id.is_empty()
        {
            let sid_str = env_data.session_id.clone();
            let owner_str = env_data.user_id.clone();
            let _ = self.recent_grants.remove(&env_data.session_id);
            if let (Ok(sid), Ok(rev)) = (
                UserId::parse(&env_data.session_id),
                UserId::parse(&env_data.session_rev),
            ) {
                let owner = env_data.user_id;
                let eff = identity! {
                    identity: &engine.definition,
                    storage: &engine.backing.construction,
                    invoke_capability_once((owner, sid, rev)),
                    native |storage, _native, (owner, sid, rev), authority, policies| {
                        let _ = validate_invocation_policies(&authority, &policies)?;
                        let _ = storage
                            .sessions()?
                            .revoke(&owner, sid.as_uuid(), rev.as_uuid())
                            .await
                            .map_err(|err| match err {
                                SessionError::Ticket(t) => IdentityError::Ticket(t),
                                SessionError::Storage(r) => IdentityError::Record(Box::new(r)),
                            })?;
                        Ok(())
                    },
                };
                drop(engine);
                self.run_sync(&eff, "durable session revoke failed")?;
            }
            log_identity_session_revoked_sync(&self.env, &sid_str, &owner_str, "logout");
        }
        Ok(clear)
    }

    /// Authenticate an encrypted session cookie against durable SQL `SessionRepository`
    /// and load live DB principal/claims/revision.
    pub fn make_authenticate_effect(
        self: &Arc<Self>,
        cookie_header: &str,
        method: &str,
        uri: &str,
    ) -> BridgeResult<Effect<RetainedAuthOutcome, MandrillStatus, MandrillRuntimeEnv>> {
        let engine = self.require_engine()?;
        let method_owned = method.to_owned();
        let uri_owned = uri.to_owned();
        let auth_eff = authenticate_cookie_session_effect(
            Arc::clone(&self.env),
            Arc::clone(&engine),
            cookie_header.to_owned(),
        );
        let eng_live = Arc::clone(&engine);
        let bound = effect! {
            bind;
            storage: &engine.backing.construction,
            program: auth_eff,
            body: move |(_actor, session): (SelfGrant, Arc<(IdentityUser, SessionEnvelope)>)| {
                let issued = session.1.issued_unix;
                let sid = session.1.session_id.clone();
                load_live_auth_outcome_effect(
                    Arc::clone(&eng_live),
                    AuthUserSource::Shared(session),
                    issued,
                    sid,
                    method_owned.clone(),
                    uri_owned.clone(),
                    None,
                )
            },
        };
        drop(engine);
        Ok(bound)
    }

    /// Store sync auth outcome to keep `MandrillIdentityAuthCtx` borrowed slices alive.
    #[must_use]
    pub fn store_sync_auth_ctx(&self, outcome: RetainedAuthOutcome) -> MandrillIdentityAuthCtx {
        let arc = Arc::new(outcome);
        let ctx = arc.as_abi_ctx();
        self.last_sync_ctx.with(|slot| *slot = Some(arc));
        ctx
    }

    /// Mint a method+URI+session-bound `ProtectedRequestGrant` CSRF proof via `PurposeProtector`.
    pub fn mint_csrf(&self, cookie_header: &str, method: &str, uri: &str) -> BridgeResult<String> {
        if method.trim().is_empty() || uri.trim().is_empty() {
            return Err((MandrillStatus::InvalidArg, "CSRF method and URI must be non-empty"));
        }
        let engine = self.require_engine()?;
        let env_data =
            unprotect_session_from_header(&engine.protector, &engine.policy, cookie_header)
                .map_err(|_| (MandrillStatus::Unauthorized, "invalid session cookie for CSRF mint"))?;
        if env_data.session_id.is_empty() || env_data.user_id.is_empty() {
            return Err((MandrillStatus::Unauthorized, "anonymous cookie cannot mint CSRF"));
        }
        mint_csrf_proof(
            &engine.protector,
            &env_data.session_id,
            &env_data.user_id,
            method,
            uri,
        )
    }

    /// Verify a method+URI+session-bound `ProtectedRequestGrant` CSRF proof.
    pub fn verify_csrf(
        &self,
        cookie_header: &str,
        method: &str,
        uri: &str,
        token: &str,
    ) -> BridgeResult<()> {
        let engine = self.require_engine()?;
        let env_data =
            unprotect_session_from_header(&engine.protector, &engine.policy, cookie_header)
                .map_err(|_| {
                    log_identity_csrf_rejected_sync(&self.env, "invalid_session_cookie", method);
                    (MandrillStatus::Unauthorized, "invalid session cookie for CSRF")
                })?;
        if env_data.session_id.is_empty() || env_data.user_id.is_empty() {
            log_identity_csrf_rejected_sync(&self.env, "missing_session", method);
            return Err((MandrillStatus::Forbidden, "missing session for CSRF check"));
        }
        let res = verify_csrf_proof(
            &engine.protector,
            &env_data.session_id,
            &env_data.user_id,
            method,
            uri,
            token,
        );
        drop(engine);
        if res.is_err() {
            log_identity_csrf_rejected_sync(&self.env, "proof_mismatch", method);
        }
        res
    }

    /// Live DB `RoleClaimAuthorizationPolicy` + TOCTOU revision check over a session cookie.
    pub fn check_permission_cookie(
        &self,
        cookie_header: &str,
        permission: &str,
        expected_min_revision: u64,
    ) -> Result<u64, (MandrillStatus, u64, &'static str)> {
        let engine = self.require_engine().map_err(|(st, msg)| (st, 0, msg))?;
        let auth_eff = authenticate_cookie_session_effect(
            Arc::clone(&self.env),
            Arc::clone(&engine),
            cookie_header.to_owned(),
        );
        let engine_ref = Arc::clone(&engine);
        let rt_env = Arc::clone(&self.env);
        let perm = permission.to_owned();
        let eff = effect! {
            bind;
            storage: &engine.backing.construction,
            program: auth_eff,
            body: move |(_actor, session): (SelfGrant, Arc<(IdentityUser, SessionEnvelope)>)| {
                check_user_permission_live_effect(
                    Arc::clone(&rt_env),
                    Arc::clone(&engine_ref),
                    session,
                    perm.clone(),
                    expected_min_revision,
                )
            },
        };
        drop(engine);
        let (st, live_rev) = self
            .run_sync(&eff, "identity check_permission failed")
            .map_err(|(s, m)| (s, 0, m))?;
        if st == MandrillStatus::Ok {
            Ok(live_rev)
        } else {
            Err((st, live_rev, "identity permission check denied"))
        }
    }

    /// Unified async live DB RBAC + TOCTOU + durable recent-auth + CSRF authorization `Effect`.
    pub fn make_authorize_live_effect(
        self: &Arc<Self>,
        req: LiveAuthzRequest,
    ) -> BridgeResult<Effect<(MandrillStatus, u64), MandrillStatus, MandrillRuntimeEnv>> {
        let engine = self.require_engine()?;
        let uid = UserId::parse(&req.user_id)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid user_id"))?;
        Ok(authorize_live_effect(Arc::clone(&self.env), engine, uid, req))
    }

    // -----------------------------------------------------------------------
    // Encrypted Session Flash Queue (FIFO via `PurposeProtector`)
    // -----------------------------------------------------------------------

    pub fn session_flash_push(&self, cookie_header: &str, message: &str) -> BridgeResult<String> {
        if message.is_empty() {
            return Err((MandrillStatus::InvalidArg, "flash message must not be empty"));
        }
        let engine = self.require_engine()?;
        let mut env_data = unprotect_cookie_from_header(
            &engine.protector,
            &engine.policy.flash_cookie_name,
            FLASH_PURPOSE,
            cookie_header,
        )
        .unwrap_or_default();
        env_data.flash.push(message.to_owned());
        protect_cookie_set_header(
            &engine.protector,
            &engine.policy,
            &engine.policy.flash_cookie_name,
            FLASH_PURPOSE,
            &env_data,
        )
    }

    pub fn session_flash_pop(&self, cookie_header: &str) -> BridgeResult<(String, String)> {
        let engine = self.require_engine()?;
        let mut env_data = unprotect_cookie_from_header(
            &engine.protector,
            &engine.policy.flash_cookie_name,
            FLASH_PURPOSE,
            cookie_header,
        )
        .map_err(|_| (MandrillStatus::Unauthorized, "no valid session cookie for flash pop"))?;
        let msg = if env_data.flash.is_empty() {
            String::new()
        } else {
            env_data.flash.remove(0)
        };
        let updated = protect_cookie_set_header(
            &engine.protector,
            &engine.policy,
            &engine.policy.flash_cookie_name,
            FLASH_PURPOSE,
            &env_data,
        )?;
        drop(engine);
        Ok((msg, updated))
    }

    pub fn session_flash_peek(&self, cookie_header: &str) -> BridgeResult<String> {
        let engine = self.require_engine()?;
        let env_data = unprotect_cookie_from_header(
            &engine.protector,
            &engine.policy.flash_cookie_name,
            FLASH_PURPOSE,
            cookie_header,
        )
        .map_err(|_| (MandrillStatus::NotFound, "no valid session cookie for flash peek"))?;
        drop(engine);
        env_data
            .flash
            .first()
            .cloned()
            .ok_or((MandrillStatus::NotFound, "session flash queue is empty"))
    }

    // -----------------------------------------------------------------------
    // RBAC Admin CRUD & Password Step-Up (Active `authority` + `policies`)
    // -----------------------------------------------------------------------

    pub fn grant_role_claim(
        &self,
        user_id: &str,
        role_name: &str,
        permission: &str,
    ) -> BridgeResult<()> {
        let engine = self.require_engine()?;
        let uid = UserId::parse(user_id)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid user_id"))?;
        let rname = UserName::parse(role_name)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid role_name"))?;
        let perm = permission.to_owned();
        let perm_claim_type = engine.policy.permission_claim_type.clone();
        let eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            invoke_once((uid, rname, perm, perm_claim_type)),
            native |native, (uid, rname, perm, perm_claim_type), authority, policies| {
                let claims_opts = validate_invocation_policies(&authority, &policies)?;
                let role = match native.find_by_name(rname.clone()).await.map_err(IdentityError::Native)? {
                    Some(existing) => existing,
                    None => native.create(rname.clone()).await.map_err(IdentityError::Native)?,
                };
                if !perm.is_empty() {
                    let claim = make_identity_claim(&perm_claim_type, &perm)?;
                    let existing = native.get_claims(&role).await.map_err(IdentityError::Native)?;
                    if !existing.iter().any(|c| c == &claim) {
                        check_identity_result(native.add_claim(&role, claim).await)?;
                    }
                }
                let user = native
                    .inner
                    .sign_in
                    .user_manager()
                    .find_by_id(&uid)
                    .await
                    .map_err(IdentityError::Native)?
                    .ok_or(IdentityError::Policy(StatusCode::NOT_FOUND))?;
                let in_role = native
                    .inner
                    .sign_in
                    .user_manager()
                    .is_in_role(&user, rname.as_str())
                    .await
                    .map_err(IdentityError::Native)?;
                if !in_role {
                    check_identity_result(
                        native.inner.sign_in.user_manager().add_to_role(&user, rname.as_str()).await,
                    )?;
                }
                let _ = build_principal_with_role_claims_and_revision(
                    authority.backend(),
                    &user,
                    &claims_opts,
                )
                .await?;
                Ok(())
            },
        };
        drop(engine);
        self.run_sync(&eff, "grant_role_claim failed")
    }

    pub fn revoke_role_claim(
        &self,
        user_id: &str,
        role_name: &str,
        permission: &str,
    ) -> BridgeResult<()> {
        let engine = self.require_engine()?;
        let uid = UserId::parse(user_id)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid user_id"))?;
        let rname = UserName::parse(role_name)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid role_name"))?;
        let perm = permission.to_owned();
        let perm_claim_type = engine.policy.permission_claim_type.clone();
        let eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            invoke_once((uid, rname, perm, perm_claim_type)),
            native |native, (uid, rname, perm, perm_claim_type), authority, policies| {
                let claims_opts = validate_invocation_policies(&authority, &policies)?;
                let role = native
                    .find_by_name(rname.clone())
                    .await
                    .map_err(IdentityError::Native)?
                    .ok_or(IdentityError::Policy(StatusCode::NOT_FOUND))?;
                let user = native
                    .inner
                    .sign_in
                    .user_manager()
                    .find_by_id(&uid)
                    .await
                    .map_err(IdentityError::Native)?
                    .ok_or(IdentityError::Policy(StatusCode::NOT_FOUND))?;
                if perm.is_empty() {
                    check_identity_result(
                        native
                            .inner
                            .sign_in
                            .user_manager()
                            .remove_from_role(&user, rname.as_str())
                            .await,
                    )?;
                } else {
                    let claim = make_identity_claim(&perm_claim_type, &perm)?;
                    check_identity_result(native.remove_claim(&role, &claim).await)?;
                }
                let _ = build_principal_with_role_claims_and_revision(
                    authority.backend(),
                    &user,
                    &claims_opts,
                )
                .await?;
                Ok(())
            },
        };
        drop(engine);
        self.run_sync(&eff, "revoke_role_claim failed")
    }

    pub fn create_role(&self, role_name: &str) -> BridgeResult<(String, String)> {
        let engine = self.require_engine()?;
        let rname = UserName::parse(role_name)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid role name"))?;
        let eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            invoke_once(rname),
            native |native, rname, authority, policies| {
                let _ = validate_invocation_policies(&authority, &policies)?;
                let role = native.create(rname).await.map_err(IdentityError::Native)?;
                Ok((role.id().to_string(), role.concurrency_stamp().as_str().to_owned()))
            },
        };
        drop(engine);
        self.run_sync(&eff, "create_role failed")
    }

    pub fn rename_role(
        &self,
        role_id: &str,
        expected_stamp: &str,
        new_name: &str,
    ) -> BridgeResult<String> {
        let engine = self.require_engine()?;
        let rid = RoleId::parse(role_id)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid role_id"))?;
        let stamp = parse_optional_stamp(expected_stamp)?;
        let next_name = UserName::parse(new_name)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid new role name"))?;
        let next_norm = NormalizedUserName::normalize(&next_name)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid normalized role name"))?;
        let eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            invoke_once((rid, stamp, next_name, next_norm)),
            native |native, (rid, stamp, next_name, next_norm), authority, policies| {
                let _ = validate_invocation_policies(&authority, &policies)?;
                let role = native
                    .find_by_id(&rid)
                    .await
                    .map_err(IdentityError::Native)?
                    .ok_or(IdentityError::Policy(StatusCode::NOT_FOUND))?;
                if let Some(expected) = stamp.as_ref()
                    && role.concurrency_stamp() != expected
                {
                    return Err(conflict_identity_err());
                }
                let updated = native
                    .update(role.with_name_and_normalized_name(next_name, next_norm))
                    .await
                    .map_err(IdentityError::Native)?;
                Ok(updated.concurrency_stamp().as_str().to_owned())
            },
        };
        drop(engine);
        self.run_sync(&eff, "rename_role failed")
    }

    pub fn delete_role(&self, role_id: &str, expected_stamp: &str) -> BridgeResult<()> {
        let engine = self.require_engine()?;
        let rid = RoleId::parse(role_id)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid role_id"))?;
        let stamp = parse_optional_stamp(expected_stamp)?;
        let eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            invoke_once((rid, stamp)),
            native |native, (rid, stamp), authority, policies| {
                let _ = validate_invocation_policies(&authority, &policies)?;
                let role = native
                    .find_by_id(&rid)
                    .await
                    .map_err(IdentityError::Native)?
                    .ok_or(IdentityError::Policy(StatusCode::NOT_FOUND))?;
                if let Some(expected) = stamp.as_ref()
                    && role.concurrency_stamp() != expected
                {
                    return Err(conflict_identity_err());
                }
                check_identity_result(native.delete(&role).await)
            },
        };
        drop(engine);
        self.run_sync(&eff, "delete_role failed")
    }

    pub fn mutate_role_claim(
        &self,
        role_id: &str,
        expected_stamp: &str,
        claim_type: &str,
        claim_value: &str,
        add: bool,
    ) -> BridgeResult<String> {
        let engine = self.require_engine()?;
        let rid = RoleId::parse(role_id)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid role_id"))?;
        let stamp = parse_optional_stamp(expected_stamp)?;
        let claim = make_identity_claim(claim_type, claim_value)
            .map_err(|e| (map_identity_error_ref(&e), "invalid role claim"))?;
        let eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            invoke_once((rid, stamp, claim, add)),
            native |native, (rid, stamp, claim, add), authority, policies| {
                let _ = validate_invocation_policies(&authority, &policies)?;
                let role = native
                    .find_by_id(&rid)
                    .await
                    .map_err(IdentityError::Native)?
                    .ok_or(IdentityError::Policy(StatusCode::NOT_FOUND))?;
                if let Some(expected) = stamp.as_ref()
                    && role.concurrency_stamp() != expected
                {
                    return Err(conflict_identity_err());
                }
                let res = if add {
                    native.add_claim(&role, claim).await
                } else {
                    native.remove_claim(&role, &claim).await
                };
                check_identity_result(res)?;
                let updated = native.update(role).await.map_err(IdentityError::Native)?;
                Ok(updated.concurrency_stamp().as_str().to_owned())
            },
        };
        drop(engine);
        self.run_sync(&eff, "mutate_role_claim failed")
    }

    pub fn assign_user_role(&self, user_id: &str, role_name: &str) -> BridgeResult<()> {
        let engine = self.require_engine()?;
        let uid = UserId::parse(user_id)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid user_id"))?;
        let rname = UserName::parse(role_name)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid role name"))?;
        let eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            invoke_once((uid, rname)),
            native |native, (uid, rname), authority, policies| {
                let claims_opts = validate_invocation_policies(&authority, &policies)?;
                let _role = native
                    .find_by_name(rname.clone())
                    .await
                    .map_err(IdentityError::Native)?
                    .ok_or(IdentityError::Policy(StatusCode::NOT_FOUND))?;
                let user = native
                    .inner
                    .sign_in
                    .user_manager()
                    .find_by_id(&uid)
                    .await
                    .map_err(IdentityError::Native)?
                    .ok_or(IdentityError::Policy(StatusCode::NOT_FOUND))?;
                check_identity_result(
                    native.inner.sign_in.user_manager().add_to_role(&user, rname.as_str()).await,
                )?;
                let _ = build_principal_with_role_claims_and_revision(
                    authority.backend(),
                    &user,
                    &claims_opts,
                )
                .await?;
                Ok(())
            },
        };
        drop(engine);
        self.run_sync(&eff, "assign_user_role failed")
    }

    pub fn mutate_user_claim(
        &self,
        user_id: &str,
        claim_type: &str,
        claim_value: &str,
        add: bool,
    ) -> BridgeResult<()> {
        let engine = self.require_engine()?;
        let uid = UserId::parse(user_id)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid user_id"))?;
        let claim = make_identity_claim(claim_type, claim_value)
            .map_err(|e| (map_identity_error_ref(&e), "invalid user claim"))?;
        let eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            invoke_once((uid, claim, add)),
            native |native, (uid, claim, add), authority, policies| {
                let claims_opts = validate_invocation_policies(&authority, &policies)?;
                let user = native
                    .inner
                    .sign_in
                    .user_manager()
                    .find_by_id(&uid)
                    .await
                    .map_err(IdentityError::Native)?
                    .ok_or(IdentityError::Policy(StatusCode::NOT_FOUND))?;
                let res = if add {
                    native.inner.sign_in.user_manager().add_claim(&user, claim).await
                } else {
                    native.inner.sign_in.user_manager().remove_claim(&user, &claim).await
                };
                check_identity_result(res)?;
                let _ = build_principal_with_role_claims_and_revision(
                    authority.backend(),
                    &user,
                    &claims_opts,
                )
                .await?;
                Ok(())
            },
        };
        drop(engine);
        self.run_sync(&eff, "mutate_user_claim failed")
    }

    pub fn verify_password(&self, username: &str, password: &str) -> BridgeResult<()> {
        let engine = self.require_engine()?;
        let uname = UserName::parse(username)
            .map_err(|_| (MandrillStatus::Unauthorized, "invalid username"))?;
        let pw = password.to_owned();
        let rt_env = Arc::clone(&self.env);
        let eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            invoke_once((uname, pw, rt_env)),
            native |native, (uname, pw, rt_env), authority, policies| {
                verify_password_native(&native, &uname, &pw, &rt_env, &authority, &policies).await
            },
        };
        drop(engine);
        let res = self.run_sync(&eff, "verify_password failed");
        if res.is_ok() {
            record_identity_login_metric_sync(&self.env, "succeeded", "verify_password");
        }
        res
    }

    /// Pack all `identity_rs` roles ordered by `normalized_name ASC`.
    pub fn list_roles_packed(&self) -> BridgeResult<Vec<u8>> {
        let engine = self.require_engine()?;
        let eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            invoke_once(()),
            native |_native, (), authority, policies| {
                let _ = validate_invocation_policies(&authority, &policies)?;
                let mut rows: Vec<(String, String, String, String)> = Vec::new();
                let mut cursor = None;
                let limit = NonZeroU16::MIN.saturating_add(99);
                loop {
                    let page = authority
                        .backend()
                        .list_roles_page(cursor, limit)
                        .await
                        .map_err(IdentityError::Store)?;
                    let next = page.next();
                    for role in page.into_roles() {
                        let name = role.name().map_or_else(String::new, ToString::to_string);
                        let norm = role
                            .normalized_name()
                            .map_or_else(|| name.to_ascii_uppercase(), |n| n.as_str().to_owned());
                        rows.push((
                            norm,
                            role.id().to_string(),
                            name,
                            role.concurrency_stamp().as_str().to_owned(),
                        ));
                    }
                    match next {
                        Some(n) => cursor = Some(n),
                        None => break,
                    }
                }
                rows.sort_by(|a, b| a.0.cmp(&b.0));
                let mut out = Vec::new();
                push_u32(&mut out, rows.len());
                for (_, id, name, stamp) in rows {
                    push_str(&mut out, &id);
                    push_str(&mut out, &name);
                    push_str(&mut out, &stamp);
                }
                Ok(out)
            },
        };
        drop(engine);
        self.run_sync(&eff, "list_roles failed")
    }

    /// Pack all `identity_rs` users ordered by `normalized_user_name ASC`.
    pub fn list_users_packed(&self) -> BridgeResult<Vec<u8>> {
        let engine = self.require_engine()?;
        let eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            invoke_once(()),
            native |_native, (), authority, policies| {
                let _ = validate_invocation_policies(&authority, &policies)?;
                let now = authority.clock().now();
                let mut rows: Vec<(String, String, String, bool, String)> = Vec::new();
                let mut cursor = None;
                let limit = NonZeroU16::MIN.saturating_add(99);
                loop {
                    let page = authority
                        .backend()
                        .list_users_page(cursor, limit)
                        .await
                        .map_err(IdentityError::Store)?;
                    let next = page.next();
                    for user in page.into_users() {
                        let uname = user
                            .user_name()
                            .map_or_else(String::new, ToString::to_string);
                        let norm = user
                            .normalized_user_name()
                            .map_or_else(|| uname.to_ascii_uppercase(), |n| n.as_str().to_owned());
                        let locked = user.lockout_end().is_some_and(|end| end > now);
                        rows.push((
                            norm,
                            user.id().to_string(),
                            uname,
                            locked,
                            user.concurrency_stamp().as_str().to_owned(),
                        ));
                    }
                    match next {
                        Some(n) => cursor = Some(n),
                        None => break,
                    }
                }
                rows.sort_by(|a, b| a.0.cmp(&b.0));
                let mut out = Vec::new();
                push_u32(&mut out, rows.len());
                for (_, id, uname, locked, stamp) in rows {
                    push_str(&mut out, &id);
                    push_str(&mut out, &uname);
                    out.push(u8::from(locked));
                    push_str(&mut out, &stamp);
                }
                Ok(out)
            },
        };
        drop(engine);
        self.run_sync(&eff, "list_users failed")
    }

    // -----------------------------------------------------------------------
    // Async Outcome Storage & Unified Framed Dispatcher
    // -----------------------------------------------------------------------

    pub fn try_insert_outcome(&self, outcome: RetainedAuthOutcome) -> BridgeResult<u64> {
        let alloc = self.require_alloc()?;
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let _ = self.outcomes.insert_in(
            alloc,
            self.env.handle_capacity(),
            id,
            Arc::new(outcome),
            "identity outcomes table full",
        )?;
        Ok(id)
    }

    #[must_use]
    pub fn insert_outcome(&self, outcome: RetainedAuthOutcome) -> u64 {
        self.try_insert_outcome(outcome).unwrap_or(0)
    }

    pub fn get_outcome(&self, outcome_id: u64) -> BridgeResult<Arc<RetainedAuthOutcome>> {
        if outcome_id == 0 {
            return self
                .last_sync_ctx
                .with(|slot| slot.clone())
                .ok_or((MandrillStatus::NotFound, "no retained sync identity outcome"));
        }
        self.outcomes
            .get_with(&outcome_id, Arc::clone)
            .ok_or((MandrillStatus::NotFound, "identity auth outcome not found"))
    }

    pub fn release_outcome(&self, outcome_id: u64) -> BridgeResult<()> {
        if self.outcomes.remove(&outcome_id).is_some() {
            Ok(())
        } else {
            Err((MandrillStatus::NotFound, "identity auth outcome not found"))
        }
    }

    /// Spawn ANY unified Identity `Effect` via `effect! { run_with_frames; ... }` on `REGION_IDENTITY`.
    pub fn spawn_identity_effect<A: Send + 'static>(
        self: &Arc<Self>,
        op_id: u64,
        program: Effect<A, MandrillStatus, MandrillRuntimeEnv>,
        on_success: impl FnOnce(&Self, A) -> (MandrillStatus, u64) + Send + 'static,
    ) -> BridgeResult<()> {
        let _ = self.require_alloc()?;
        let engine = self.require_engine()?;
        let env = Arc::clone(&self.env);
        let state = Arc::clone(self);
        let frames = engine
            .backing
            .run_frames
            .try_clone()
            .map_err(|e| (map_memory_status(e), "identity RunFrames clone refused"))?;
        drop(engine);
        let (trace_hi, trace_lo, span_id) = crate::otel::call_trace_triplet();
        self.env.spawn_tracked_async_op_with_trace(
            crate::event_ring::InFlightMeta {
                op_id,
                subsystem: "identity",
                label: "async_op",
                resource_id: 0,
                trace_id_hi: trace_hi,
                trace_id_lo: trace_lo,
                span_id,
            },
            async move {
                let exit = effect! {
                    run_with_frames;
                    program: program,
                    environment: Arc::clone(&env),
                    frames: frames,
                }
                .await;
                let (status, resource_id) = match exit {
                    Exit::Success(val) => on_success(&state, val),
                    Exit::Fail(st) => {
                        if st == MandrillStatus::MissingCapability {
                            log_identity_capability_missing(
                                &env,
                                "policy_or_capability",
                                "identity async_op failed",
                            );
                        }
                        (st, 0)
                    }
                    Exit::Interrupted => (MandrillStatus::Cancelled, 0),
                    Exit::Die(_) | Exit::FinalizationFailed(_) => (MandrillStatus::InternalDefect, 0),
                };
                let _ = env
                    .event_ring
                    .push_async(
                        &env,
                        MandrillEvent {
                            kind: MandrillEventKind::IdentityOpComplete as u32,
                            status: status.as_i32(),
                            op_id,
                            resource_id,
                            trace_id_hi: trace_hi,
                            trace_id_lo: trace_lo,
                            ..MandrillEvent::empty()
                        },
                    )
                    .await;
            },
        )
    }
}

// ---------------------------------------------------------------------------
// Internal Engine Assembly, Durable Session Persistence, & Policy Helpers
// ---------------------------------------------------------------------------

struct EngineInitParts {
    backend: SqlxIdentityStore,
    key_repo: SharedKeyRepository,
    initial_snap: effect_server_identity::store::components::KeyRingSnapshot,
    protector: Arc<PurposeProtector>,
    native_options: effect_server_identity::presets::NativeIdentityOptions,
    policy: IdentityPolicyConfig,
    pools: PreparedPools,
    passkey_policy: MandrillPasskeyPolicy,
    external_verifier: MandrillExternalVerifier,
    browser_origins: Arc<MetadataLock<Option<Arc<[String]>>>>,
}

fn validate_browser_origin_syntax(origins: &[String]) -> BridgeResult<()> {
    let mut saw_https = false;
    let mut saw_http = false;
    for value in origins {
        let uri: effect_server_identity::native::http::Uri = value
            .parse()
            .map_err(|_| (MandrillStatus::InvalidConfig, "invalid browser origin URI"))?;
        if value.len() > 2048
            || uri.authority().is_none()
            || uri.authority().is_some_and(|a| a.as_str().contains('@'))
            || uri.path() != "/"
            || uri.query().is_some()
        {
            return Err((MandrillStatus::InvalidConfig, "invalid browser origin format"));
        }
        match uri.scheme_str() {
            Some("https") => saw_https = true,
            Some("http") if matches!(uri.host(), Some("localhost" | "127.0.0.1" | "[::1]")) => {
                saw_http = true;
            }
            Some(_) | None => {
                return Err((
                    MandrillStatus::InvalidConfig,
                    "browser origin must be https or loopback http",
                ));
            }
        }
    }
    if saw_http && saw_https {
        return Err((
            MandrillStatus::InvalidConfig,
            "cannot mix http and https trusted browser origins",
        ));
    }
    Ok(())
}

fn build_cookie_and_token_policies(
    key_source: &KeyRingSource,
    ticket_format: RotatingTicketFormat,
    policy: &IdentityPolicyConfig,
    token_options: effect_server_identity::native::identity::options::TokenOptions,
) -> BridgeResult<(RotatingTokenProvider, RuntimeCookiePolicy)> {
    let access_secs = NonZeroU64::new(DEFAULT_BEARER_ACCESS_SECS)
        .ok_or((MandrillStatus::InternalDefect, "bearer lifetime"))?;
    let token_provider = RotatingTokenProvider::new(
        key_source.clone(),
        token_options,
        access_secs,
        OffsetDateTime::now_utc,
    );
    let cookie_manager = CookieSessionManager::with_options(
        ticket_format,
        CookieSessionOptions::new()
            .with_name(policy.auth_cookie_name.clone())
            .with_secure(policy.cookie_secure)
            .with_http_only(policy.cookie_http_only)
            .with_same_site(policy.cookie_same_site_native())
            .with_utc_now(OffsetDateTime::now_utc),
    );
    let cookie_policy = NativeCookiePolicy::new(
        cookie_manager,
        Duration::seconds(policy.session_ttl_secs),
        false,
    )
    .map_err(|e| (map_identity_error_ref(&e), "cookie policy setup failed"))?;
    Ok((token_provider, cookie_policy))
}

struct BuiltStoresAndPolicies {
    stores: RuntimeIdentityStores,
    sessions: SessionRepository<RotatingTicketFormat>,
    token_provider: RotatingTokenProvider,
    cookie_policy: RuntimeCookiePolicy,
    key_source: KeyRingSource,
}

fn build_stores_and_policies(
    backend: &SqlxIdentityStore,
    key_repo: &SharedKeyRepository,
    policy: &IdentityPolicyConfig,
    token_options: effect_server_identity::native::identity::options::TokenOptions,
) -> BridgeResult<BuiltStoresAndPolicies> {
    let key_source = KeyRingSource::new(key_repo.clone());
    let ttl_std = StdDuration::from_secs(u64::try_from(policy.session_ttl_secs).unwrap_or(86_400));
    let session_policy = RecordPolicy {
        max_bytes: NonZeroUsize::new(SESSION_RECORD_MAX_BYTES)
            .ok_or((MandrillStatus::InternalDefect, "invalid session record max_bytes"))?,
        page_limit: NonZeroU16::MIN,
    };
    let (sessions_for_store, sessions_direct, token_provider, cookie_policy) = {
        let ticket_format = RotatingTicketFormat::new(
            key_source.clone(),
            "Mandrill.Session",
            ttl_std,
            OffsetDateTime::now_utc,
        );
        let s_store =
            SessionRepository::new(backend.clone(), session_policy, ticket_format.clone());
        let s_direct =
            SessionRepository::new(backend.clone(), session_policy, ticket_format.clone());
        let (tp, cp) =
            build_cookie_and_token_policies(&key_source, ticket_format, policy, token_options)?;
        (s_store, s_direct, tp, cp)
    };
    let account_tokens_cap = NonZeroUsize::new(ATOMIC_ACCOUNTS_TOKEN_CAP)
        .ok_or((MandrillStatus::InternalDefect, "invalid atomic accounts token cap"))?;
    let accounts_for_store = identity_store! {
        atomic_accounts;
        backend: backend.clone(),
        token_capacity: account_tokens_cap,
    };
    let pref_policy = RecordPolicy {
        max_bytes: NonZeroUsize::new(PREFERENCE_RECORD_MAX_BYTES)
            .ok_or((MandrillStatus::InternalDefect, "invalid preference record max_bytes"))?,
        page_limit: NonZeroU16::MIN,
    };
    let consent_for_store = identity_store! {
        record_adapter;
        backend: backend.clone(),
        category: RecordCategory::Consent,
        policy: pref_policy,
        codec: PreferenceCodec,
    };
    let req_policy = RecordPolicy {
        max_bytes: NonZeroUsize::new(DURABLE_REQUEST_MAX_BYTES)
            .ok_or((MandrillStatus::InternalDefect, "invalid durable request max_bytes"))?,
        page_limit: NonZeroU16::MIN,
    };
    let delivery_for_store = RequestRepository::new(
        backend.clone(),
        RequestKind::Delivery,
        req_policy,
        DurableRequestCodec,
    );
    let notifications_for_store = RequestRepository::new(
        backend.clone(),
        RequestKind::Notification,
        req_policy,
        DurableRequestCodec,
    );
    let job_policy = RecordPolicy {
        max_bytes: NonZeroUsize::new(JOB_RECORD_MAX_BYTES)
            .ok_or((MandrillStatus::InternalDefect, "invalid job record max_bytes"))?,
        page_limit: NonZeroU16::MIN,
    };
    let jobs_for_store = RequestRepository::new(
        backend.clone(),
        RequestKind::Job,
        job_policy,
        PersonalDataJobCodec,
    );
    let stores = identity_store! {
        backend: backend.clone(),
        accounts: accounts_for_store,
        sessions: sessions_for_store,
        keys: key_repo.clone(),
        consent: consent_for_store,
        delivery: delivery_for_store,
        notifications: notifications_for_store,
        jobs: jobs_for_store,
    }
    .map_err(|e| (map_identity_error_ref(&e), "identity_store assembly failed"))?;
    Ok(BuiltStoresAndPolicies {
        stores,
        sessions: sessions_direct,
        token_provider,
        cookie_policy,
        key_source,
    })
}

fn assemble_identity_engine(
    rt: &MandrillRuntimeInner,
    parts: EngineInitParts,
) -> BridgeResult<IdentityEngine> {
    let EngineInitParts {
        backend,
        key_repo,
        initial_snap,
        protector,
        native_options,
        policy,
        pools,
        passkey_policy,
        external_verifier,
        browser_origins,
    } = parts;
    let BuiltStoresAndPolicies {
        stores,
        sessions,
        token_provider,
        cookie_policy,
        key_source,
    } = build_stores_and_policies(&backend, &key_repo, &policy, native_options.tokens.clone())?;
    let component_otel = Some(IdentityComponentOtel {
        env: Arc::clone(&rt.env),
    });
    let components = MandrillNativeComponents::build(
        String::from("Mandrill.Session"),
        native_options,
        policy.pbkdf2_iterations,
        pools.crypto,
        component_otel,
    )
    .map_err(|e| (map_identity_error_ref(&e), "identity components setup failed"))?;
    let browser_policy = MandrillBrowserPolicy::new(
        backend.configuration(),
        browser_origins,
        policy.auth_cookie_name.clone(),
    );
    let claims_options = policy.build_claims_options();
    let error_mapper: fn(IdentityError) -> MandrillStatus = |e| map_identity_error_ref(&e);
    let definition: RuntimeIdentityDef = identity! {
        storage: stores,
        configure_native: components,
        grant_policy: GrantPolicy {
            self_lifetime: Duration::seconds(policy.session_ttl_secs),
            recent_lifetime: Duration::seconds(policy.recent_auth_window_secs),
        },
        clock: IdentityClock::new(OffsetDateTime::now_utc),
        errors: error_mapper,
        memory: &rt.memory,
        region: REGION_IDENTITY,
        prepared_admission: pools.admission,
        recipes: pools.recipes,
        authenticator: AuthenticatorTokenProvider::new(),
        external: external_verifier,
        passkeys: passkey_policy,
        email_confirmation: token_provider.clone(),
        browser: browser_policy,
        principal_factory: NativePrincipalPolicy::new(claims_options.clone()),
        tokens: token_provider.clone(),
        tickets: cookie_policy,
        key_ring: key_source,
    }
    .map_err(|e| (map_identity_error_ref(&e), "prepared identity definition setup failed"))?;
    let construction = definition
        .construction(map_memory_status)
        .map_err(|e| (map_memory_status(e), "identity EffectConstruction failed"))?;
    let protected_store = bind_protected_user_store(backend.clone(), initial_snap);
    Ok(IdentityEngine {
        backend,
        definition,
        key_repo,
        sessions,
        token_provider,
        protected_store,
        protector,
        claims_options,
        policy,
        backing: IdentityRegionBacking {
            construction,
            run_frames: pools.run_frames,
        },
    })
}

pub fn run_effect_with_frames<A: Send + 'static>(
    env: &Arc<MandrillRuntimeEnv>,
    program: &Effect<A, MandrillStatus, MandrillRuntimeEnv>,
    frames: RunFrames,
    context: &'static str,
) -> BridgeResult<A> {
    match env.block_on_with_frames(program, frames) {
        Exit::Success(val) => Ok(val),
        Exit::Fail(st) => Err((st, context)),
        Exit::Interrupted => Err((MandrillStatus::Cancelled, context)),
        Exit::Die(_) | Exit::FinalizationFailed(_) => Err((MandrillStatus::InternalDefect, context)),
    }
}

async fn verify_password_native(
    native: &crate::identity_keyring::MandrillNativeManager<SqlxIdentityStore>,
    uname: &UserName,
    pw: &str,
    rt_env: &Arc<MandrillRuntimeEnv>,
    authority: &IdentityAuthority<SqlxIdentityStore>,
    policies: &Arc<RuntimeIdentityPolicies>,
) -> Result<(), IdentityError> {
    let _ = validate_invocation_policies(authority, policies)?;
    let now = authority.clock().now();
    let Some(user) = native
        .inner
        .sign_in
        .user_manager()
        .find_by_name(uname.as_str())
        .await
        .map_err(IdentityError::Native)?
    else {
        log_identity_login_failed_sync(rt_env, uname.as_str(), "user_not_found", 0, false);
        return Err(IdentityError::Unauthorized);
    };
    let attempts = user.access_failed_count();
    if user.lockout_end().is_some_and(|end| end > now) {
        log_identity_login_failed_sync(rt_env, uname.as_str(), "locked_out", attempts, true);
        return Err(IdentityError::Unauthorized);
    }
    let started = Instant::now();
    let valid = native
        .inner
        .sign_in
        .user_manager()
        .check_password_bounded(&user, pw)
        .await
        .map_err(IdentityError::Native)?;
    let dur_ms = started.elapsed().as_secs_f64() * 1_000.0;
    rt_env.otel_emit_borrowed(
        LogLevel::Debug,
        "effect_server_identity::components",
        "identity.crypto.argon2",
        &[
            ("op", SinkFieldValue::Str("verify_password")),
            (
                "outcome",
                SinkFieldValue::Str(if valid { "ok" } else { "mismatch" }),
            ),
            ("dur_ms", SinkFieldValue::F64(dur_ms)),
        ],
    );
    if valid {
        Ok(())
    } else {
        log_identity_login_failed_sync(rt_env, uname.as_str(), "invalid_credentials", attempts, false);
        Err(IdentityError::Unauthorized)
    }
}

pub fn validate_invocation_policies(
    authority: &IdentityAuthority<SqlxIdentityStore>,
    policies: &Arc<RuntimeIdentityPolicies>,
) -> Result<ClaimsIdentityOptions, IdentityError> {
    let _ = authority.clock().now();
    let _ = authority.backend().configuration();
    policies
        .token_provider()?
        .validate_configuration()
        .map_err(IdentityError::Token)?;
    let principal = policies.principal_policy()?;
    Ok(<NativePrincipalPolicy as PrincipalComponents<
        effect_server_identity::presets::StandardUserManager<SqlxIdentityStore>,
    >>::claims_options(principal)
    .clone())
}

fn parse_optional_stamp(expected_stamp: &str) -> BridgeResult<Option<ConcurrencyStamp>> {
    if expected_stamp.is_empty() {
        Ok(None)
    } else {
        ConcurrencyStamp::parse(expected_stamp)
            .map(Some)
            .map_err(|_| (MandrillStatus::Conflict, "invalid concurrency stamp"))
    }
}

fn store_completed_session_effect(
    engine: &IdentityEngine,
    session: Arc<effect_server_identity::native::identity::SignInSession>,
    actor: SelfGrant,
    uid: UserId,
    sid: UserId,
) -> Effect<String, MandrillStatus, MandrillRuntimeEnv> {
    let owner_str = uid.to_string();
    let sid_uuid = sid.as_uuid();
    identity! {
        identity: &engine.definition,
        storage: &engine.backing.construction,
        invoke_capability_once((session, actor, owner_str, sid_uuid)),
        native |storage, native, (session, actor, owner_str, sid_uuid), authority, policies| {
            let _ = validate_invocation_policies(&authority, &policies)?;
            let user = authority.revalidate(&actor).await?;
            let original = session.ticket().ok_or(IdentityError::Unauthorized)?;
            let role_source = BackendRoleClaimsSource::new(authority.backend());
            let claims = policies
                .principal_policy()?
                .create_with_roles(native.user_manager(), &role_source, &user)
                .await
                .map_err(IdentityError::Native)?;
            let (lifetime, allow_refresh) = {
                let service = policies.ticket_service()?;
                (service.lifetime(), service.allow_refresh())
            };
            drop(policies);
            let issued = authority.clock().now();
            let expires = issued
                .checked_add(lifetime)
                .ok_or(IdentityError::Configuration("session expiry overflow"))?;
            let ticket = AuthenticationTicket::with_scheme(
                claims,
                original.authentication_scheme(),
            )
            .with_properties(
                AuthenticationProperties::new()
                    .with_issued_utc(issued)
                    .with_expires_utc(expires)
                    .with_is_persistent(original.properties().is_persistent())
                    .with_allow_refresh(allow_refresh),
            );
            authority.revalidate(&actor).await?;
            let rev = storage
                .sessions()?
                .store(&owner_str, sid_uuid, expires, &ticket)
                .await
                .map_err(|err| match err {
                    SessionError::Ticket(t) => IdentityError::Ticket(t),
                    SessionError::Storage(r) => IdentityError::Record(Box::new(r)),
                })?;
            Ok(rev.to_string())
        },
    }
}

/// Inspect live user lockout state after a rejected login to emit accurate redacted telemetry.
pub async fn record_rejected_login_telemetry(
    env: &Arc<MandrillRuntimeEnv>,
    engine: &IdentityEngine,
    subject_name: &str,
) {
    let now = OffsetDateTime::now_utc();
    let (attempts, locked) = if let Ok(uname) = UserName::parse(subject_name)
        && let Ok(norm) = NormalizedUserName::normalize(&uname)
        && let Ok(Some(user)) = engine.backend.find_user_by_normalized_name(&norm).await
    {
        let is_locked = user.lockout_end().is_some_and(|end| end > now);
        (user.access_failed_count(), is_locked)
    } else {
        (0_u32, false)
    };
    let reason = if locked {
        "locked_out"
    } else {
        "invalid_credentials"
    };
    log_identity_login_failed_sync(env, subject_name, reason, attempts, locked);
}

/// Complete a `LoginOutcome` into either durable session + `Set-Cookie` (`Ok`) or
/// retained `PendingLoginGrant` (`RequiresTwoFactor`). NEVER mints a cookie on `Pending`.
pub fn finish_login_outcome_effect(
    state: &IdentityState,
    engine: Arc<IdentityEngine>,
    outcome: LoginOutcome,
    subject_name: String,
) -> Effect<(MandrillStatus, RetainedAuthOutcome), MandrillStatus, MandrillRuntimeEnv> {
    match outcome {
        LoginOutcome::Rejected(_) => {
            let rt_env = Arc::clone(&state.env);
            let engine_ref = Arc::clone(&engine);
            effect_try_future! {
                once;
                body: move |_cancel| async move {
                    record_rejected_login_telemetry(&rt_env, &engine_ref, &subject_name).await;
                    Err::<(MandrillStatus, RetainedAuthOutcome), MandrillStatus>(
                        MandrillStatus::Unauthorized,
                    )
                },
                on_error: core::convert::identity,
            }
        }
        LoginOutcome::Pending(pending) => {
            record_identity_login_metric_sync(
                &state.env,
                "pending_mfa",
                "requires_two_factor",
            );
            let res = state
                .retain_pending_login(pending)
                .map(|tok| (MandrillStatus::RequiresTwoFactor, RetainedAuthOutcome::pending_2fa(tok)))
                .map_err(|(st, _)| st);
            effect_from_result! { once; result: res, }
        }
        LoginOutcome::Completed { session, actor, recent } => {
            record_identity_login_metric_sync(&state.env, "succeeded", "ok");
            let uid = actor.user_id();
            let sid_id = UserId::new();
            let sid_str = sid_id.to_string();
            if let Err((st, _)) = state.retain_recent_grant(&sid_str, recent) {
                return effect_fail! { error: st, };
            }
            if !engine.policy.enable_durable_sessions {
                return finalize_completed_login_effect(
                    Arc::clone(&engine),
                    uid,
                    sid_str,
                    String::new(),
                );
            }
            let store_eff = store_completed_session_effect(&engine, session, actor, uid, sid_id);
            let eng_for_bind = Arc::clone(&engine);
            let bound = effect! {
                bind;
                storage: &engine.backing.construction,
                program: store_eff,
                body: move |rev_str| {
                    finalize_completed_login_effect(
                        Arc::clone(&eng_for_bind),
                        uid,
                        sid_str.clone(),
                        rev_str,
                    )
                },
            };
            drop(engine);
            bound
        }
    }
}

pub enum AuthUserSource {
    Owned(Box<IdentityUser>),
    Shared(Arc<(IdentityUser, SessionEnvelope)>),
}

impl AuthUserSource {
    fn as_user(&self) -> &IdentityUser {
        match self {
            Self::Owned(u) => u,
            Self::Shared(s) => &s.0,
        }
    }
}

fn finalize_completed_login_effect(
    eng: Arc<IdentityEngine>,
    uid: UserId,
    sid_str: String,
    rev_str: String,
) -> Effect<(MandrillStatus, RetainedAuthOutcome), MandrillStatus, MandrillRuntimeEnv> {
    let eng_load = Arc::clone(&eng);
    let sid_for_load = sid_str.clone();
    let load_user_eff = effect_try_future! {
        once;
        body: move |_cancel| async move {
            let Some(user) = eng_load
                .backend
                .find_user_by_id(&uid)
                .await
                .map_err(|_| MandrillStatus::IoError)?
            else {
                return Err(MandrillStatus::Unauthorized);
            };
            let now_unix = OffsetDateTime::now_utc().unix_timestamp();
            let env_data = SessionEnvelope {
                session_id: sid_for_load,
                session_rev: rev_str,
                user_id: uid.to_string(),
                security_stamp: user.security_stamp().as_str().to_owned(),
                issued_unix: now_unix,
                flash: Vec::new(),
            };
            let set_cookie =
                protect_session_set_cookie(&eng_load.protector, &eng_load.policy, &env_data)
                    .map_err(|(st, _)| st)?;
            Ok::<(IdentityUser, i64, String), MandrillStatus>((user, now_unix, set_cookie))
        },
        on_error: core::convert::identity,
    };
    let eng_bind = Arc::clone(&eng);
    let bound = effect! {
        bind;
        storage: &eng.backing.construction,
        program: load_user_eff,
        body: move |(user, now_unix, set_cookie): (IdentityUser, i64, String)| {
            let outcome_eff = load_live_auth_outcome_effect(
                Arc::clone(&eng_bind),
                AuthUserSource::Owned(Box::new(user)),
                now_unix,
                sid_str.clone(),
                String::new(),
                String::new(),
                Some(set_cookie),
            );
            effect_map! {
                program: outcome_eff,
                map: |auth_out| (MandrillStatus::Ok, auth_out),
            }
        },
    };
    drop(eng);
    bound
}

enum CookiePreflight {
    Stateless {
        uid: UserId,
        session: Arc<(IdentityUser, SessionEnvelope)>,
    },
    Durable {
        uid: UserId,
        sid_id: UserId,
        session: Arc<(IdentityUser, SessionEnvelope)>,
    },
}

type CookieAuthEffect =
    Effect<(SelfGrant, Arc<(IdentityUser, SessionEnvelope)>), MandrillStatus, MandrillRuntimeEnv>;

/// Composable framed `Effect` authenticating a session cookie against durable SQL
/// `SessionRepository` and live DB `security_stamp`, returning `(SelfGrant, Arc<(IdentityUser, SessionEnvelope)>)`.
pub fn authenticate_cookie_session_effect(
    env: Arc<MandrillRuntimeEnv>,
    engine: Arc<IdentityEngine>,
    cookie_header: String,
) -> CookieAuthEffect {
    let preflight = preflight_cookie_session_effect(Arc::clone(&env), Arc::clone(&engine), cookie_header);
    let eng_bind = Arc::clone(&engine);
    let bound = effect! {
        bind;
        storage: &engine.backing.construction,
        program: preflight,
        body: move |pre: CookiePreflight| {
            complete_cookie_preflight(Arc::clone(&env), Arc::clone(&eng_bind), pre)
        },
    };
    drop(engine);
    bound
}

fn complete_cookie_preflight(
    env: Arc<MandrillRuntimeEnv>,
    engine: Arc<IdentityEngine>,
    pre: CookiePreflight,
) -> CookieAuthEffect {
    match pre {
        CookiePreflight::Stateless { uid, session } => {
            authenticate_stateless_session_effect(env, engine, uid, session)
        }
        CookiePreflight::Durable {
            uid,
            sid_id,
            session,
        } => {
            let auth_eff = identity! {
                identity: &engine.definition,
                storage: &engine.backing.construction,
                authenticate_stored_session(uid, sid_id.as_uuid()),
            };
            let bound = effect! {
                bind;
                storage: &engine.backing.construction,
                program: auth_eff,
                body: move |actor_opt: Option<SelfGrant>| {
                    actor_opt.map_or_else(
                        || effect_fail! { error: MandrillStatus::Unauthorized, },
                        |actor| {
                            let sess = Arc::clone(&session);
                            effect_from_result! {
                                once;
                                result: Ok::<_, MandrillStatus>((actor, sess)),
                            }
                        },
                    )
                },
            };
            drop(engine);
            bound
        }
    }
}

fn preflight_cookie_session_effect(
    env: Arc<MandrillRuntimeEnv>,
    engine: Arc<IdentityEngine>,
    cookie_header: String,
) -> Effect<CookiePreflight, MandrillStatus, MandrillRuntimeEnv> {
    effect_try_future! {
        once;
        body: move |_cancel| async move {
            let env_data =
                unprotect_session_from_header(&engine.protector, &engine.policy, &cookie_header)?;
            if env_data.session_id.is_empty() || env_data.user_id.is_empty() {
                return Err(MandrillStatus::Unauthorized);
            }
            let uid =
                UserId::parse(&env_data.user_id).map_err(|_| MandrillStatus::Unauthorized)?;
            let sid_id =
                UserId::parse(&env_data.session_id).map_err(|_| MandrillStatus::Unauthorized)?;
            let now = OffsetDateTime::now_utc();
            if now.unix_timestamp().saturating_sub(env_data.issued_unix)
                > engine.policy.session_ttl_secs
            {
                return Err(MandrillStatus::Unauthorized);
            }
            let Some(user) = engine
                .backend
                .find_user_by_id(&uid)
                .await
                .map_err(|_| MandrillStatus::IoError)?
            else {
                return Err(MandrillStatus::Unauthorized);
            };
            if engine.policy.enable_durable_sessions {
                let stored_ticket = engine
                    .sessions
                    .load(&env_data.user_id, sid_id.as_uuid(), now)
                    .await
                    .map_err(|_| MandrillStatus::Unauthorized)?
                    .ok_or(MandrillStatus::Unauthorized)?;
                let stored_stamp = stored_ticket
                    .principal()
                    .find_first_value(&engine.claims_options.security_stamp_claim_type);
                let live_stamp = user.security_stamp().as_str();
                if stored_stamp != Some(live_stamp) {
                    log_identity_grant_stale_sync(
                        &env,
                        live_stamp,
                        stored_stamp.unwrap_or(""),
                        "security_stamp_mismatch",
                    );
                    return Err(MandrillStatus::StaleGrant);
                }
                Ok(CookiePreflight::Durable {
                    uid,
                    sid_id,
                    session: Arc::new((user, env_data)),
                })
            } else {
                Ok(CookiePreflight::Stateless {
                    uid,
                    session: Arc::new((user, env_data)),
                })
            }
        },
        on_error: core::convert::identity,
    }
}

fn authenticate_stateless_session_effect(
    env: Arc<MandrillRuntimeEnv>,
    engine: Arc<IdentityEngine>,
    uid: UserId,
    session: Arc<(IdentityUser, SessionEnvelope)>,
) -> CookieAuthEffect {
    effect_try_future! {
        once;
        body: move |_cancel| async move {
            let user = &session.0;
            let envelope_stamp = &session.1.security_stamp;
            let live_stamp = user.security_stamp().as_str();
            if !envelope_stamp.is_empty() && envelope_stamp != live_stamp {
                log_identity_grant_stale_sync(
                    &env,
                    live_stamp,
                    envelope_stamp,
                    "security_stamp_mismatch",
                );
                return Err(MandrillStatus::StaleGrant);
            }
            let tok_body = engine
                .token_provider
                .generate(
                    effect_server_identity::native::identity::tokens::ACCESS_TOKEN_PURPOSE,
                    user,
                )
                .await
                .map_err(|_| MandrillStatus::InternalDefect)?;
            if tok_body.len() > 460 {
                return Err(MandrillStatus::MemoryUnderbudget);
            }
            let mut bearer = StackFmt::<512>::new();
            memory_write! {
                into: bearer,
                format: format_args!("v1.{uid}.{tok_body}"),
            }
            .map_err(|_| MandrillStatus::InternalDefect)?;
            let actor = engine
                .definition
                .authority()
                .bearer(&engine.token_provider, bearer.as_str())
                .await
                .map_err(|e| map_identity_error_ref(&e))?
                .ok_or(MandrillStatus::Unauthorized)?;
            Ok((actor, session))
        },
        on_error: core::convert::identity,
    }
}

fn check_user_permission_live_effect(
    env: Arc<MandrillRuntimeEnv>,
    engine: Arc<IdentityEngine>,
    session: Arc<(IdentityUser, SessionEnvelope)>,
    perm: String,
    expected_min_revision: u64,
) -> Effect<(MandrillStatus, u64), MandrillStatus, MandrillRuntimeEnv> {
    effect_try_future! {
        once;
        body: move |_cancel| async move {
            let (principal, rev_uuid) = build_principal_with_role_claims_and_revision(
                &engine.backend,
                &session.0,
                &engine.claims_options,
            )
            .await
            .map_err(|e| map_identity_error_ref(&e))?;
            let live_rev = uuid_bytes_to_u64(rev_uuid.as_bytes());
            let policy = RoleClaimAuthorizationPolicy::require_claim(
                engine.policy.permission_claim_type.clone(),
                perm,
            );
            let allowed = matches!(
                policy.authorize(Some(&principal)).await,
                AuthorizationDecision::Allowed
            );
            if !allowed {
                let actor_id = session.0.id().to_string();
                log_identity_access_denied_sync(&env, "permission_denied", &actor_id);
                return Ok((MandrillStatus::Forbidden, live_rev));
            }
            if expected_min_revision > 0 && live_rev != expected_min_revision {
                return Ok((MandrillStatus::Conflict, live_rev));
            }
            Ok((MandrillStatus::Ok, live_rev))
        },
        on_error: core::convert::identity,
    }
}

enum LiveAuthzPreflight {
    Denied(MandrillStatus),
    Evaluate(Box<(IdentityUser, LiveAuthzRequest)>),
}

fn preflight_live_authz_effect(
    env: Arc<MandrillRuntimeEnv>,
    engine: Arc<IdentityEngine>,
    uid: UserId,
    req: LiveAuthzRequest,
) -> Effect<LiveAuthzPreflight, MandrillStatus, MandrillRuntimeEnv> {
    effect_try_future! {
        once;
        body: move |_cancel| async move {
            let now = OffsetDateTime::now_utc();
            let Some(user) = engine
                .backend
                .find_user_by_id(&uid)
                .await
                .map_err(|_| MandrillStatus::IoError)?
            else {
                return Ok(LiveAuthzPreflight::Denied(MandrillStatus::Unauthorized));
            };
            if !req.session_id.is_empty() && engine.policy.enable_durable_sessions {
                let Ok(sid_parsed) = UserId::parse(&req.session_id) else {
                    return Ok(LiveAuthzPreflight::Denied(MandrillStatus::Unauthorized));
                };
                let ticket_opt = engine
                    .sessions
                    .load(&req.user_id, sid_parsed.as_uuid(), now)
                    .await
                    .map_err(|_| MandrillStatus::Unauthorized)?;
                let Some(ticket) = ticket_opt else {
                    return Ok(LiveAuthzPreflight::Denied(MandrillStatus::Unauthorized));
                };
                let stored_stamp = ticket
                    .principal()
                    .find_first_value(&engine.claims_options.security_stamp_claim_type);
                let live_stamp = user.security_stamp().as_str();
                if stored_stamp != Some(live_stamp) {
                    log_identity_grant_stale_sync(
                        &env,
                        live_stamp,
                        stored_stamp.unwrap_or(""),
                        "security_stamp_mismatch",
                    );
                    return Ok(LiveAuthzPreflight::Denied(MandrillStatus::StaleGrant));
                }
                if req.require_recent_auth {
                    let recent_ok = ticket.properties().issued_utc().is_some_and(|issued| {
                        now.unix_timestamp().saturating_sub(issued.unix_timestamp())
                            <= engine.policy.recent_auth_window_secs
                    });
                    if !recent_ok {
                        return Ok(LiveAuthzPreflight::Denied(MandrillStatus::Unauthorized));
                    }
                }
            }
            if !req.csrf_token.is_empty()
                && verify_csrf_proof(
                    &engine.protector,
                    &req.session_id,
                    &req.user_id,
                    &req.method,
                    &req.uri,
                    &req.csrf_token,
                )
                .is_err()
            {
                log_identity_csrf_rejected_sync(
                    &env,
                    "live_authz_csrf_mismatch",
                    &req.method,
                );
                return Ok(LiveAuthzPreflight::Denied(MandrillStatus::Forbidden));
            }
            Ok(LiveAuthzPreflight::Evaluate(Box::new((user, req))))
        },
        on_error: core::convert::identity,
    }
}

fn authorize_live_effect(
    env: Arc<MandrillRuntimeEnv>,
    engine: Arc<IdentityEngine>,
    uid: UserId,
    req: LiveAuthzRequest,
) -> Effect<(MandrillStatus, u64), MandrillStatus, MandrillRuntimeEnv> {
    let preflight = preflight_live_authz_effect(Arc::clone(&env), Arc::clone(&engine), uid, req);
    let eng_eval = Arc::clone(&engine);
    let bound = effect! {
        bind;
        storage: &engine.backing.construction,
        program: preflight,
        body: move |step: LiveAuthzPreflight| match step {
            LiveAuthzPreflight::Denied(st) => {
                effect_from_result! { once; result: Ok::<_, MandrillStatus>((st, 0)), }
            }
            LiveAuthzPreflight::Evaluate(payload) => {
                let (user, req) = *payload;
                evaluate_live_rbac_effect(Arc::clone(&env), Arc::clone(&eng_eval), user, req)
            }
        },
    };
    drop(engine);
    bound
}

fn evaluate_live_rbac_effect(
    env: Arc<MandrillRuntimeEnv>,
    engine: Arc<IdentityEngine>,
    user: IdentityUser,
    req: LiveAuthzRequest,
) -> Effect<(MandrillStatus, u64), MandrillStatus, MandrillRuntimeEnv> {
    effect_try_future! {
        once;
        body: move |_cancel| async move {
            let (principal, rev_uuid) = build_principal_with_role_claims_and_revision(
                &engine.backend,
                &user,
                &engine.claims_options,
            )
            .await
            .map_err(|e| map_identity_error_ref(&e))?;
            let live_rev = uuid_bytes_to_u64(rev_uuid.as_bytes());
            if !req.permission.is_empty() {
                let policy = RoleClaimAuthorizationPolicy::require_claim(
                    engine.policy.permission_claim_type.clone(),
                    req.permission.clone(),
                );
                if !matches!(
                    policy.authorize(Some(&principal)).await,
                    AuthorizationDecision::Allowed
                ) {
                    log_identity_access_denied_sync(&env, "permission_denied", &req.user_id);
                    return Ok((MandrillStatus::Forbidden, live_rev));
                }
            }
            if !req.role.is_empty() {
                let exact = RoleClaimAuthorizationPolicy::require_role(req.role.clone());
                let allowed = if matches!(
                    exact.authorize(Some(&principal)).await,
                    AuthorizationDecision::Allowed
                ) {
                    true
                } else {
                    let norm = RoleClaimAuthorizationPolicy::require_role(
                        req.role.to_ascii_uppercase(),
                    );
                    matches!(
                        norm.authorize(Some(&principal)).await,
                        AuthorizationDecision::Allowed
                    )
                };
                if !allowed {
                    log_identity_access_denied_sync(&env, "role_denied", &req.user_id);
                    return Ok((MandrillStatus::Forbidden, live_rev));
                }
            }
            if req.expected_revision > 0 && live_rev != req.expected_revision {
                return Ok((MandrillStatus::Conflict, live_rev));
            }
            Ok((MandrillStatus::Ok, live_rev))
        },
        on_error: core::convert::identity,
    }
}

pub fn load_live_auth_outcome_effect(
    engine: Arc<IdentityEngine>,
    user_src: AuthUserSource,
    issued_unix: i64,
    session_id: String,
    method: String,
    uri: String,
    set_cookie: Option<String>,
) -> Effect<RetainedAuthOutcome, MandrillStatus, MandrillRuntimeEnv> {
    effect_try_future! {
        once;
        body: move |_cancel| async move {
            let user = user_src.as_user();
            let uid_str = user.id().to_string();
            let (principal, rev_uuid) = build_principal_with_role_claims_and_revision(
                &engine.backend,
                user,
                &engine.claims_options,
            )
            .await
            .map_err(|e| map_identity_error_ref(&e))?;
            let rev = uuid_bytes_to_u64(rev_uuid.as_bytes());
            let now_unix = OffsetDateTime::now_utc().unix_timestamp();
            let mut mask = 1_u32 << (MandrillIdentityGrantKind::SelfGrant as u32);
            if now_unix.saturating_sub(issued_unix) <= engine.policy.recent_auth_window_secs {
                mask |= 1_u32 << (MandrillIdentityGrantKind::RecentSelfGrant as u32);
            }
            let csrf = if !method.is_empty() && !uri.is_empty() {
                mint_csrf_proof(&engine.protector, &session_id, &uid_str, &method, &uri)
                    .map_err(|(st, _)| st)?
            } else {
                String::new()
            };
            let mut roles: Vec<String> = Vec::new();
            let mut perms: Vec<String> = Vec::new();
            for claim in principal.claims() {
                let ct = claim.claim_type().as_str();
                let cv = claim.claim_value().as_str();
                if ct == engine.claims_options.role_claim_type {
                    let display = match NormalizedUserName::parse(cv) {
                        Ok(norm) => match engine.backend.find_role_by_normalized_name(&norm).await {
                            Ok(Some(role)) => role
                                .name()
                                .map_or_else(|| cv.to_owned(), |n| n.as_str().to_owned()),
                            Ok(None) | Err(_) => cv.to_owned(),
                        },
                        Err(_) => cv.to_owned(),
                    };
                    if !roles.iter().any(|r| r == &display) {
                        roles.push(display);
                    }
                } else if ct == engine.policy.permission_claim_type
                    && !perms.iter().any(|p| p == cv)
                {
                    perms.push(cv.to_owned());
                }
            }
            roles.sort();
            perms.sort();
            Ok(RetainedAuthOutcome {
                is_authenticated: true,
                grant_mask: mask,
                policy_revision: rev,
                user_id: uid_str.into_bytes().into_boxed_slice(),
                concurrency_stamp: user
                    .concurrency_stamp()
                    .as_str()
                    .as_bytes()
                    .to_vec()
                    .into_boxed_slice(),
                csrf_token: csrf.into_bytes().into_boxed_slice(),
                username: user
                    .user_name()
                    .map_or_else(String::new, ToString::to_string),
                roles_nl: roles.join("\n"),
                perms_nl: perms.join("\n"),
                set_cookie,
                pending_2fa_token: None,
            })
        },
        on_error: core::convert::identity,
    }
}
