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
use crate::ffi::{BridgeResult, map_memory_status};
pub use crate::identity_config::IdentityPolicyConfig;
use crate::identity_config::{
    FLASH_PURPOSE, SessionEnvelope, check_identity_result,
    conflict_identity_err, make_identity_claim, map_identity_error_ref, mint_csrf_proof,
    protect_cookie_set_header, protect_session_set_cookie, push_str, push_u32,
    unprotect_cookie_from_header, unprotect_session_from_header, uuid_bytes_to_u64,
    verify_csrf_proof,
};
use crate::identity_keyring::{
    KeyRingSource, MandrillExternalVerifier, MandrillNativeComponents, MandrillPasskeyPolicy,
    MandrillProtectedStore, PersonalDataJobCodec, PersonalDataJobDoc, RotatingTicketFormat,
    RotatingTokenProvider, SharedKeyRepository, bind_protected_user_store,
    bootstrap_or_reload_keyring, open_key_repository,
};
use crate::memory::REGION_IDENTITY;
use crate::runtime::{MandrillRuntimeEnv, MandrillRuntimeInner};
use effect::memory::{Bytes, FramePool, MetadataLock, PreparedMemory, RunFrames};
use effect::{
    Effect, EffectConstruction, Exit, PreparedProviderAdmission, effect, effect_try_future,
};
use effect_server::partition_demand::{frame_pool_demand, run_frames_demand};
use effect_server_identity::authority::{GrantPolicy, IdentityAuthority, IdentityClock, PendingLoginGrant, SelfGrant};
use effect_server_identity::capabilities::{IdentityStores, Missing, Selected};
use effect_server_identity::components::{
    NativeCookiePolicy, NativePrincipalPolicy, PreparedIdentityCrypto, PrincipalComponents,
};
use effect_server_identity::definition::{
    IdentityDefinition, LoginInput, LoginOutcome, RegistrationInput,
};
use effect_server_identity::native::http::StatusCode;
use effect_server_identity::native::identity::manager::{
    RoleClaimManager, RoleLifecycleManager,
};
use effect_server_identity::native::identity::models::{IdentityUser, NormalizedUserName};
use effect_server_identity::native::identity::store::RoleStore;
use effect_server_identity::native::identity::ticket::{CookieSessionManager, CookieSessionOptions};
use effect_server_identity::native::identity::tokens::{
    AuthenticatorTokenProvider, UserTokenProvider,
};
use effect_server_identity::native::time::{Duration, OffsetDateTime};
use effect_server_identity::policies::{IdentityPolicies, PrincipalSelection, TokenSelection};
use effect_server_identity::presets::{
    AuthorizationDecision, AuthorizationPolicy, ClaimsIdentityOptions, ConcurrencyStamp,
    EmailAddress, PurposeProtector, QueryableUserStore, RoleClaimAuthorizationPolicy, RoleId,
    UserId, UserName, UserStore, NativeQueryableRoleStore, random_hex_token,
};
use effect_server_identity::store::auxiliary::{RequestKind, RequestRepository};
use effect_server_identity::store::components::SessionRepository;
use effect_server_identity::store::invocation::PreparedIdentityInvocations;
use effect_server_identity::store::records::RecordPolicy;
use effect_server_identity::store::schema::PreparedSecurityRecords;
use effect_server_identity::{
    IdentityError, IdentityStoragePolicy, SqlxIdentityStore,
    build_principal_with_role_claims_and_revision, identity, identity_store,
    prepared_provider_admission_partition_demand,
};
use std::alloc::Layout;
use std::collections::BTreeMap;
use std::num::{NonZeroU16, NonZeroU64, NonZeroUsize};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration as StdDuration;

const IDENTITY_RECIPE_FRAME_BYTES: usize = 8 * 1024;
const IDENTITY_WORK_FRAME_BYTES: usize = 4 * 1024;
const IDENTITY_CLEANUP_FRAME_BYTES: usize = 32 * 1024;
const IDENTITY_FRAME_ALIGN: usize = 64;
const IDENTITY_CANCEL_LISTENERS: usize = 4;
const IDENTITY_JOURNAL: &str = "_effect_identity_migrations";
const SESSION_RECORD_MAX_BYTES: usize = 32 * 1024;
const JOB_RECORD_MAX_BYTES: usize = 256 * 1024;
const SECURITY_RECORD_BYTES: usize = 8 * 1024;
const SECURITY_RECORDS_PER_LANE: usize = 16;
const DEFAULT_BEARER_ACCESS_SECS: u64 = 3600;
const MAX_PENDING_LOGINS: usize = 512;

pub type RuntimeIdentityStores = IdentityStores<
    SqlxIdentityStore,
    Missing,
    Selected<SessionRepository<RotatingTicketFormat>>,
    Selected<SharedKeyRepository>,
    Missing,
    Missing,
    Missing,
    Missing,
    Missing,
    Missing,
    Missing,
    Missing,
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
    Missing,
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

    let shape = select_pool_shape(avail, recipe_layout, work_layout, cleanup_layout, policy)?;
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
            .saturating_add(16 * 1024);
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
    pub jobs: RequestRepository<PersonalDataJobDoc, PersonalDataJobCodec>,
    pub token_provider: RotatingTokenProvider,
    pub protected_store: MandrillProtectedStore,
    pub protector: PurposeProtector,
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
/// All session and revocation state lives durably in SQL `SessionRepository`.
pub struct IdentityState {
    pub env: Arc<MandrillRuntimeEnv>,
    pub engine: MetadataLock<Option<Arc<IdentityEngine>>>,
    pub pending_logins: MetadataLock<BTreeMap<String, PendingLoginGrant>>,
    pub outcomes: MetadataLock<BTreeMap<u64, Arc<RetainedAuthOutcome>>>,
    pub last_sync_ctx: MetadataLock<Option<Arc<RetainedAuthOutcome>>>,
    pub next_id: AtomicU64,
}

impl IdentityState {
    #[must_use]
    pub const fn new(env: Arc<MandrillRuntimeEnv>) -> Self {
        Self {
            env,
            engine: MetadataLock::new(None),
            pending_logins: MetadataLock::new(BTreeMap::new()),
            outcomes: MetadataLock::new(BTreeMap::new()),
            last_sync_ctx: MetadataLock::new(None),
            next_id: AtomicU64::new(1),
        }
    }

    pub fn shutdown(&self) {
        self.last_sync_ctx.with(|slot| *slot = None);
        self.outcomes.with(BTreeMap::clear);
        self.pending_logins.with(BTreeMap::clear);
        self.engine.with(|slot| *slot = None);
    }

    pub fn require_engine(&self) -> BridgeResult<Arc<IdentityEngine>> {
        self.engine
            .with(|slot| slot.clone())
            .ok_or((MandrillStatus::SubsystemDisabled, "identity subsystem not initialized"))
    }

    pub fn retain_pending_login(&self, pending: PendingLoginGrant) -> BridgeResult<String> {
        let token = random_hex_token(24)
            .map_err(|_| (MandrillStatus::InternalDefect, "pending 2FA token entropy failed"))?;
        let inserted = self.pending_logins.with(|map| {
            if map.len() >= MAX_PENDING_LOGINS {
                return false;
            }
            let _ = map.insert(token.clone(), pending);
            true
        });
        if inserted {
            Ok(token)
        } else {
            Err((MandrillStatus::NoSlot, "pending 2FA table full"))
        }
    }

    pub fn take_pending_login(&self, token: &str) -> BridgeResult<PendingLoginGrant> {
        self.pending_logins
            .with(|map| map.remove(token.trim()))
            .ok_or((MandrillStatus::Unauthorized, "invalid or expired pending 2FA token"))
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
        run_effect_with_frames(&self.env, program, frames, context)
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
        policy: IdentityPolicyConfig,
    ) -> BridgeResult<()> {
        policy.validate()?;
        let native_options = policy.build_native_identity_options()?;
        let protector = PurposeProtector::from_raw_key(cookie_key)
            .map_err(|_| (MandrillStatus::InvalidConfig, "identity cookie key must be >= 32 bytes"))?;
        let kernel = rt.sql.pool_kernel(sql_pool_id)?;
        let pool = kernel.pool().clone();

        // Release any prior engine so its `REGION_IDENTITY` backing returns before re-preparing.
        self.pending_logins.with(BTreeMap::clear);
        let prior = self.engine.with(Option::take);
        drop(prior);

        let pools = prepare_identity_pools(&rt.memory, &policy)?;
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
                let initial_snap = bootstrap_or_reload_keyring(key_repo.repo(), &seed_key).await?;
                Ok::<(SqlxIdentityStore, SharedKeyRepository, effect_server_identity::store::components::KeyRingSnapshot), MandrillStatus>((
                    backend,
                    key_repo,
                    initial_snap,
                ))
            },
            on_error: core::convert::identity,
        };
        let (backend, key_repo, initial_snap) =
            run_effect_with_frames(&self.env, &init_eff, init_frames, "identity store init failed")?;

        let engine = assemble_identity_engine(
            rt,
            EngineInitParts {
                backend,
                key_repo,
                initial_snap,
                protector,
                native_options,
                policy,
                pools,
            },
        )?;
        self.engine.with(|slot| *slot = Some(Arc::new(engine)));
        Ok(())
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
        Ok(effect::effect_map! {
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
        let bound = effect! {
            bind;
            storage: &engine.backing.construction,
            program: login_eff,
            body: move |outcome: LoginOutcome| {
                finish_login_outcome_effect(&state, Arc::clone(&eng_for_body), outcome)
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
            && let (Ok(sid), Ok(rev)) = (
                UserId::parse(&env_data.session_id),
                UserId::parse(&env_data.session_rev),
            )
        {
            let eng = Arc::clone(&engine);
            let owner = env_data.user_id;
            let eff = effect_try_future! {
                once;
                body: move |_cancel| async move {
                    let _ = eng
                        .sessions
                        .revoke(&owner, sid.as_uuid(), rev.as_uuid())
                        .await
                        .map_err(|_| MandrillStatus::IoError)?;
                    Ok::<(), MandrillStatus>(())
                },
                on_error: core::convert::identity,
            };
            drop(engine);
            self.run_sync(&eff, "durable session revoke failed")?;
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
        let cookie_owned = cookie_header.to_owned();
        let method_owned = method.to_owned();
        let uri_owned = uri.to_owned();
        let state = Arc::clone(self);
        Ok(effect_try_future! {
            once;
            body: move |_cancel| async move {
                let (_actor, user, env_data) =
                    authenticate_cookie_session(&state.env, &engine, &cookie_owned).await?;
                load_live_auth_outcome(
                    &engine,
                    user,
                    env_data.issued_unix,
                    &env_data.session_id,
                    &method_owned,
                    &uri_owned,
                    None,
                )
                .await
            },
            on_error: core::convert::identity,
        })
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
                .map_err(|_| (MandrillStatus::Unauthorized, "invalid session cookie for CSRF"))?;
        if env_data.session_id.is_empty() || env_data.user_id.is_empty() {
            return Err((MandrillStatus::Forbidden, "missing session for CSRF check"));
        }
        verify_csrf_proof(
            &engine.protector,
            &env_data.session_id,
            &env_data.user_id,
            method,
            uri,
            token,
        )
    }

    /// Live DB `RoleClaimAuthorizationPolicy` + TOCTOU revision check over a session cookie.
    pub fn check_permission_cookie(
        &self,
        cookie_header: &str,
        permission: &str,
        expected_min_revision: u64,
    ) -> Result<u64, (MandrillStatus, u64, &'static str)> {
        let engine = self.require_engine().map_err(|(st, msg)| (st, 0, msg))?;
        let env = Arc::clone(&self.env);
        let cookie_owned = cookie_header.to_owned();
        let perm = permission.to_owned();
        let eff = effect_try_future! {
            once;
            body: move |_cancel| async move {
                let (_actor, user, _env_data) = match authenticate_cookie_session(&env, &engine, &cookie_owned).await {
                    Ok(v) => v,
                    Err(st) => return Ok((st, 0_u64)),
                };
                let (principal, rev_uuid) = build_principal_with_role_claims_and_revision(
                    &engine.backend,
                    &user,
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
                    return Ok((MandrillStatus::Forbidden, live_rev));
                }
                if expected_min_revision > 0 && live_rev != expected_min_revision {
                    return Ok((MandrillStatus::Conflict, live_rev));
                }
                Ok::<(MandrillStatus, u64), MandrillStatus>((MandrillStatus::Ok, live_rev))
            },
            on_error: core::convert::identity,
        };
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
        Ok(effect_try_future! {
            once;
            body: move |_cancel| async move {
                authorize_live_async_inner(&engine, uid, req).await
            },
            on_error: core::convert::identity,
        })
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
        let eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            invoke_once((uname, pw)),
            native |native, (uname, pw), authority, policies| {
                let _ = validate_invocation_policies(&authority, &policies)?;
                let now = authority.clock().now();
                let user = native
                    .inner
                    .sign_in
                    .user_manager()
                    .find_by_name(uname.as_str())
                    .await
                    .map_err(IdentityError::Native)?
                    .ok_or(IdentityError::Unauthorized)?;
                if user.lockout_end().is_some_and(|end| end > now) {
                    return Err(IdentityError::Unauthorized);
                }
                let valid = native
                    .inner
                    .sign_in
                    .user_manager()
                    .check_password_bounded(&user, &pw)
                    .await
                    .map_err(IdentityError::Native)?;
                if valid {
                    Ok(())
                } else {
                    Err(IdentityError::Unauthorized)
                }
            },
        };
        drop(engine);
        self.run_sync(&eff, "verify_password failed")
    }

    /// Pack all `identity_rs` roles ordered by `normalized_name ASC`.
    pub fn list_roles_packed(&self) -> BridgeResult<Vec<u8>> {
        let engine = self.require_engine()?;
        let eff = effect_try_future! {
            once;
            body: move |_cancel| async move {
                let mut rows: Vec<(String, String, String, String)> = Vec::new();
                let mut cursor = None;
                let limit = NonZeroU16::MIN.saturating_add(99);
                loop {
                    let page = engine
                        .backend
                        .list_roles_page(cursor, limit)
                        .await
                        .map_err(|_| MandrillStatus::IoError)?;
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
                Ok::<Vec<u8>, MandrillStatus>(out)
            },
            on_error: core::convert::identity,
        };
        self.run_sync(&eff, "list_roles failed")
    }

    /// Pack all `identity_rs` users ordered by `normalized_user_name ASC`.
    pub fn list_users_packed(&self) -> BridgeResult<Vec<u8>> {
        let engine = self.require_engine()?;
        let eff = effect_try_future! {
            once;
            body: move |_cancel| async move {
                let now = OffsetDateTime::now_utc();
                let mut rows: Vec<(String, String, String, bool, String)> = Vec::new();
                let mut cursor = None;
                let limit = NonZeroU16::MIN.saturating_add(99);
                loop {
                    let page = engine
                        .backend
                        .list_users_page(cursor, limit)
                        .await
                        .map_err(|_| MandrillStatus::IoError)?;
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
                Ok::<Vec<u8>, MandrillStatus>(out)
            },
            on_error: core::convert::identity,
        };
        self.run_sync(&eff, "list_users failed")
    }

    // -----------------------------------------------------------------------
    // Async Outcome Storage & Unified Framed Dispatcher
    // -----------------------------------------------------------------------

    #[must_use]
    pub fn insert_outcome(&self, outcome: RetainedAuthOutcome) -> u64 {
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        self.outcomes.with(|m| {
            let _ = m.insert(id, Arc::new(outcome));
        });
        id
    }

    pub fn get_outcome(&self, outcome_id: u64) -> BridgeResult<Arc<RetainedAuthOutcome>> {
        if outcome_id == 0 {
            return self
                .last_sync_ctx
                .with(|slot| slot.clone())
                .ok_or((MandrillStatus::NotFound, "no retained sync identity outcome"));
        }
        self.outcomes.with(|m| {
            m.get(&outcome_id)
                .cloned()
                .ok_or((MandrillStatus::NotFound, "identity auth outcome not found"))
        })
    }

    pub fn release_outcome(&self, outcome_id: u64) -> BridgeResult<()> {
        let existed = self.outcomes.with(|m| m.remove(&outcome_id).is_some());
        if existed {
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
        let engine = self.require_engine()?;
        let env = Arc::clone(&self.env);
        let state = Arc::clone(self);
        let frames = engine
            .backing
            .run_frames
            .try_clone()
            .map_err(|e| (map_memory_status(e), "identity RunFrames clone refused"))?;
        drop(engine);
        let (trace_hi, trace_lo, span_id) = self.env.current_trace_ids();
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
                    Exit::Fail(st) => (st, 0),
                    Exit::Interrupted => (MandrillStatus::Cancelled, 0),
                    Exit::Die(_) | Exit::FinalizationFailed(_) => (MandrillStatus::InternalDefect, 0),
                };
                let _ = env
                    .event_ring
                    .push_async(MandrillEvent {
                        kind: MandrillEventKind::IdentityOpComplete as u32,
                        status: status.as_i32(),
                        op_id,
                        resource_id,
                        trace_id_hi: trace_hi,
                        trace_id_lo: trace_lo,
                        ..MandrillEvent::empty()
                    })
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
    protector: PurposeProtector,
    native_options: effect_server_identity::presets::NativeIdentityOptions,
    policy: IdentityPolicyConfig,
    pools: PreparedPools,
}

fn build_cookie_and_token_policies(
    key_source: &KeyRingSource,
    ticket_format: RotatingTicketFormat,
    policy: &IdentityPolicyConfig,
) -> BridgeResult<(RotatingTokenProvider, RuntimeCookiePolicy)> {
    let access_secs = NonZeroU64::new(DEFAULT_BEARER_ACCESS_SECS)
        .ok_or((MandrillStatus::InternalDefect, "bearer lifetime"))?;
    let token_provider = RotatingTokenProvider::new(
        key_source.clone(),
        "Mandrill.Tokens",
        access_secs,
        OffsetDateTime::now_utc,
    )
    .map_err(|e| (map_identity_error_ref(&e), "token provider setup failed"))?;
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
    jobs: RequestRepository<PersonalDataJobDoc, PersonalDataJobCodec>,
    token_provider: RotatingTokenProvider,
    cookie_policy: RuntimeCookiePolicy,
    key_source: KeyRingSource,
}

fn build_stores_and_policies(
    backend: &SqlxIdentityStore,
    key_repo: &SharedKeyRepository,
    policy: &IdentityPolicyConfig,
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
        let (tp, cp) = build_cookie_and_token_policies(&key_source, ticket_format, policy)?;
        (s_store, s_direct, tp, cp)
    };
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
    let jobs_direct = RequestRepository::new(
        backend.clone(),
        RequestKind::Job,
        job_policy,
        PersonalDataJobCodec,
    );
    let stores = identity_store! {
        backend: backend.clone(),
        sessions: sessions_for_store,
        keys: key_repo.clone(),
        jobs: jobs_for_store,
    }
    .map_err(|e| (map_identity_error_ref(&e), "identity_store assembly failed"))?;
    Ok(BuiltStoresAndPolicies {
        stores,
        sessions: sessions_direct,
        jobs: jobs_direct,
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
    } = parts;
    let BuiltStoresAndPolicies {
        stores,
        sessions,
        jobs,
        token_provider,
        cookie_policy,
        key_source,
    } = build_stores_and_policies(&backend, &key_repo, &policy)?;
    let components = MandrillNativeComponents::build(
        String::from("Mandrill.Session"),
        native_options,
        policy.pbkdf2_iterations,
        pools.crypto,
    )
    .map_err(|e| (map_identity_error_ref(&e), "identity components setup failed"))?;
    let passkey_policy = MandrillPasskeyPolicy::localhost_default()
        .map_err(|e| (map_identity_error_ref(&e), "passkey policy setup failed"))?;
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
        external: MandrillExternalVerifier,
        passkeys: passkey_policy,
        email_confirmation: token_provider.clone(),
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
        jobs,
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

/// Complete a `LoginOutcome` into either durable session + `Set-Cookie` (`Ok`) or
/// retained `PendingLoginGrant` (`RequiresTwoFactor`). NEVER mints a cookie on `Pending`.
pub fn finish_login_outcome_effect(
    state: &IdentityState,
    engine: Arc<IdentityEngine>,
    outcome: LoginOutcome,
) -> Effect<(MandrillStatus, RetainedAuthOutcome), MandrillStatus, MandrillRuntimeEnv> {
    match outcome {
        LoginOutcome::Rejected(_) => effect::effect_fail! { error: MandrillStatus::Unauthorized, },
        LoginOutcome::Pending(pending) => {
            let res = state
                .retain_pending_login(pending)
                .map(|tok| (MandrillStatus::RequiresTwoFactor, RetainedAuthOutcome::pending_2fa(tok)))
                .map_err(|(st, _)| st);
            effect::effect_from_result! { once; result: res, }
        }
        LoginOutcome::Completed { session, actor, recent } => {
            let uid = actor.user_id();
            let sid_id = UserId::new();
            let sid_uuid = sid_id.as_uuid();
            let sid_str = sid_id.to_string();
            if !engine.policy.enable_durable_sessions {
                let eng = Arc::clone(&engine);
                return effect_try_future! {
                    once;
                    body: move |_cancel| async move {
                        finalize_completed_login(eng, uid, sid_str, String::new()).await
                    },
                    on_error: core::convert::identity,
                };
            }
            let completed = LoginOutcome::Completed { session, actor, recent };
            let store_eff = identity! {
                identity: &engine.definition,
                storage: &engine.backing.construction,
                store_session(completed, sid_uuid),
            };
            let eng_for_bind = Arc::clone(&engine);
            let bound = effect! {
                bind;
                storage: &engine.backing.construction,
                program: store_eff,
                body: move |rev_uuid| {
                    let eng = Arc::clone(&eng_for_bind);
                    let sid_str = sid_str.clone();
                    effect_try_future! {
                        once;
                        body: move |_cancel| async move {
                            finalize_completed_login(eng, uid, sid_str, rev_uuid.to_string()).await
                        },
                        on_error: core::convert::identity,
                    }
                },
            };
            drop(engine);
            bound
        }
    }
}

async fn finalize_completed_login(
    eng: Arc<IdentityEngine>,
    uid: UserId,
    sid_str: String,
    rev_str: String,
) -> Result<(MandrillStatus, RetainedAuthOutcome), MandrillStatus> {
    let Some(user) = eng
        .backend
        .find_user_by_id(&uid)
        .await
        .map_err(|_| MandrillStatus::IoError)?
    else {
        return Err(MandrillStatus::Unauthorized);
    };
    let now_unix = OffsetDateTime::now_utc().unix_timestamp();
    let env_data = SessionEnvelope {
        session_id: sid_str.clone(),
        session_rev: rev_str,
        user_id: uid.to_string(),
        security_stamp: user.security_stamp().as_str().to_owned(),
        issued_unix: now_unix,
        flash: Vec::new(),
    };
    let set_cookie = protect_session_set_cookie(&eng.protector, &eng.policy, &env_data)
        .map_err(|(st, _)| st)?;
    let auth_out =
        load_live_auth_outcome(&eng, user, now_unix, &sid_str, "", "", Some(set_cookie)).await?;
    Ok((MandrillStatus::Ok, auth_out))
}

/// Authenticate a session cookie against durable SQL `SessionRepository` and live DB `security_stamp`,
/// returning `(SelfGrant, IdentityUser, SessionEnvelope)` or `Unauthorized` / `StaleGrant (23)`.
pub async fn authenticate_cookie_session(
    env: &Arc<MandrillRuntimeEnv>,
    engine: &IdentityEngine,
    cookie_header: &str,
) -> Result<(SelfGrant, IdentityUser, SessionEnvelope), MandrillStatus> {
    let env_data = unprotect_session_from_header(&engine.protector, &engine.policy, cookie_header)?;
    if env_data.session_id.is_empty() || env_data.user_id.is_empty() {
        return Err(MandrillStatus::Unauthorized);
    }
    let uid = UserId::parse(&env_data.user_id).map_err(|_| MandrillStatus::Unauthorized)?;
    let sid_id = UserId::parse(&env_data.session_id).map_err(|_| MandrillStatus::Unauthorized)?;
    let now = OffsetDateTime::now_utc();
    if now.unix_timestamp().saturating_sub(env_data.issued_unix) > engine.policy.session_ttl_secs {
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
    let actor = if engine.policy.enable_durable_sessions {
        authenticate_durable_session(env, engine, &user, uid, sid_id, &env_data.user_id, now)
            .await?
    } else {
        authenticate_stateless_session(engine, &user, uid, &env_data.security_stamp).await?
    };
    Ok((actor, user, env_data))
}

async fn authenticate_durable_session(
    env: &Arc<MandrillRuntimeEnv>,
    engine: &IdentityEngine,
    user: &IdentityUser,
    uid: UserId,
    sid_id: UserId,
    owner: &str,
    now: OffsetDateTime,
) -> Result<SelfGrant, MandrillStatus> {
    let sid_uuid = sid_id.as_uuid();
    let stored_ticket = engine
        .sessions
        .load(owner, sid_uuid, now)
        .await
        .map_err(|_| MandrillStatus::Unauthorized)?
        .ok_or(MandrillStatus::Unauthorized)?;
    let stored_stamp = stored_ticket
        .principal()
        .find_first_value(&engine.claims_options.security_stamp_claim_type);
    if stored_stamp != Some(user.security_stamp().as_str()) {
        return Err(MandrillStatus::StaleGrant);
    }
    let auth_eff = identity! {
        identity: &engine.definition,
        storage: &engine.backing.construction,
        authenticate_stored_session(uid, sid_uuid),
    };
    let frames = engine
        .backing
        .run_frames
        .try_clone()
        .map_err(map_memory_status)?;
    let actor_opt = match effect! {
        run_with_frames;
        program: auth_eff,
        environment: Arc::clone(env),
        frames: frames,
    }
    .await
    {
        Exit::Success(v) => v,
        Exit::Fail(st) => return Err(st),
        Exit::Interrupted => return Err(MandrillStatus::Cancelled),
        Exit::Die(_) | Exit::FinalizationFailed(_) => return Err(MandrillStatus::InternalDefect),
    };
    actor_opt.ok_or(MandrillStatus::Unauthorized)
}

async fn authenticate_stateless_session(
    engine: &IdentityEngine,
    user: &IdentityUser,
    uid: UserId,
    envelope_stamp: &str,
) -> Result<SelfGrant, MandrillStatus> {
    if !envelope_stamp.is_empty() && envelope_stamp != user.security_stamp().as_str() {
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
    let bearer = format!("v1.{uid}.{tok_body}");
    engine
        .definition
        .authority()
        .bearer(&engine.token_provider, &bearer)
        .await
        .map_err(|e| map_identity_error_ref(&e))?
        .ok_or(MandrillStatus::Unauthorized)
}

async fn authorize_live_async_inner(
    engine: &IdentityEngine,
    uid: UserId,
    req: LiveAuthzRequest,
) -> Result<(MandrillStatus, u64), MandrillStatus> {
    let now = OffsetDateTime::now_utc();
    let Some(user) = engine
        .backend
        .find_user_by_id(&uid)
        .await
        .map_err(|_| MandrillStatus::IoError)?
    else {
        return Ok((MandrillStatus::Unauthorized, 0));
    };
    if !req.session_id.is_empty() && engine.policy.enable_durable_sessions {
        let Ok(sid_parsed) = UserId::parse(&req.session_id) else {
            return Ok((MandrillStatus::Unauthorized, 0));
        };
        let ticket_opt = engine
            .sessions
            .load(&req.user_id, sid_parsed.as_uuid(), now)
            .await
            .map_err(|_| MandrillStatus::Unauthorized)?;
        let Some(ticket) = ticket_opt else {
            return Ok((MandrillStatus::Unauthorized, 0));
        };
        let stored_stamp = ticket
            .principal()
            .find_first_value(&engine.claims_options.security_stamp_claim_type);
        if stored_stamp != Some(user.security_stamp().as_str()) {
            return Ok((MandrillStatus::StaleGrant, 0));
        }
        if req.require_recent_auth {
            let recent_ok = ticket.properties().issued_utc().is_some_and(|issued| {
                now.unix_timestamp().saturating_sub(issued.unix_timestamp())
                    <= engine.policy.recent_auth_window_secs
            });
            if !recent_ok {
                return Ok((MandrillStatus::Unauthorized, 0));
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
        return Ok((MandrillStatus::Forbidden, 0));
    }
    evaluate_live_rbac(engine, &user, &req).await
}

async fn evaluate_live_rbac(
    engine: &IdentityEngine,
    user: &IdentityUser,
    req: &LiveAuthzRequest,
) -> Result<(MandrillStatus, u64), MandrillStatus> {
    let (principal, rev_uuid) =
        build_principal_with_role_claims_and_revision(&engine.backend, user, &engine.claims_options)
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
            let norm = RoleClaimAuthorizationPolicy::require_role(req.role.to_ascii_uppercase());
            matches!(
                norm.authorize(Some(&principal)).await,
                AuthorizationDecision::Allowed
            )
        };
        if !allowed {
            return Ok((MandrillStatus::Forbidden, live_rev));
        }
    }
    if req.expected_revision > 0 && live_rev != req.expected_revision {
        return Ok((MandrillStatus::Conflict, live_rev));
    }
    Ok((MandrillStatus::Ok, live_rev))
}

pub async fn load_live_auth_outcome(
    engine: &IdentityEngine,
    user: IdentityUser,
    issued_unix: i64,
    session_id: &str,
    method: &str,
    uri: &str,
    set_cookie: Option<String>,
) -> Result<RetainedAuthOutcome, MandrillStatus> {
    let uid = user.id();
    let (principal, rev_uuid) =
        build_principal_with_role_claims_and_revision(&engine.backend, &user, &engine.claims_options)
            .await
            .map_err(|e| map_identity_error_ref(&e))?;
    let rev = uuid_bytes_to_u64(rev_uuid.as_bytes());
    let now_unix = OffsetDateTime::now_utc().unix_timestamp();
    let mut mask = 1_u32 << (MandrillIdentityGrantKind::SelfGrant as u32);
    if now_unix.saturating_sub(issued_unix) <= engine.policy.recent_auth_window_secs {
        mask |= 1_u32 << (MandrillIdentityGrantKind::RecentSelfGrant as u32);
    }
    let csrf = if !method.is_empty() && !uri.is_empty() {
        mint_csrf_proof(&engine.protector, session_id, &uid.to_string(), method, uri)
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
        } else if ct == engine.policy.permission_claim_type && !perms.iter().any(|p| p == cv) {
            perms.push(cv.to_owned());
        }
    }
    roles.sort();
    perms.sort();
    Ok(RetainedAuthOutcome {
        is_authenticated: true,
        grant_mask: mask,
        policy_revision: rev,
        user_id: uid.to_string().into_bytes().into_boxed_slice(),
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
}
