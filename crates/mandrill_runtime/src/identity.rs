//! Thin C-ABI export of `crates/effect_server_identity` + `identity_rs`:
//! - `identity_store!` (`SqlxIdentityStore` + `_effect_identity_migrations` isolated journal)
//! - `identity!` (`IdentityDefinition` over `CombinedNativeComponents`) backed by `REGION_IDENTITY`
//!   regional `EffectConstruction` + `RunFrames`
//! - `PurposeProtector` (SP800-108 + AES-256-CBC + HMAC-SHA256) for encrypted session cookies,
//!   FIFO flash messages, and method+URI-bound `ProtectedRequestGrant` CSRF tokens
//! - Live DB `build_principal_with_role_claims_and_revision` + `RoleClaimAuthorizationPolicy`
//!   + TOCTOU `policy_revision` revalidation + `ConcurrencyStamp` optimistic locking.

use crate::abi::{
    MandrillCookieSameSite, MandrillEvent, MandrillEventKind, MandrillIdentityAuthCtx,
    MandrillIdentityConfig, MandrillIdentityGrantKind, MandrillStatus,
};
use crate::ffi::{BridgeResult, map_memory_status, read_slice_utf8};
use crate::http_helpers::cookie_get;
use crate::memory::REGION_IDENTITY;
use crate::runtime::{MandrillRuntimeEnv, MandrillRuntimeInner};
use crate::sql::is_conflict_in_chain;
use effect::memory::{MetadataLock, PreparedMemory, RunFrames};
use effect::{Effect, EffectConstruction, Exit, effect, effect_try_future};
use effect_server::partition_demand::{frame_pool_demand, run_frames_demand};
use effect_server_identity::authority::{GrantPolicy, IdentityClock};
use effect_server_identity::capabilities::{IdentityStores, Missing, Selected};
use effect_server_identity::components::NativePrincipalPolicy;
use effect_server_identity::definition::{
    IdentityDefinition, LoginInput, LoginOutcome, RegistrationInput,
};
use effect_server_identity::native::http::StatusCode;
use effect_server_identity::native::identity::models::NormalizedUserName;
use effect_server_identity::native::identity::store::RoleStore;
use effect_server_identity::policies::IdentityPolicies;
use effect_server_identity::presets::{
    AuthorizationDecision, AuthorizationPolicy, ClaimType, ClaimValue, ClaimsIdentityOptions,
    CombinedNativeComponents, ConcurrencyStamp, DEFAULT_PERMISSION_CLAIM_TYPE,
    DefaultIdentityErrorDescriber, EmailAddress, IdentityResult, NativeIdentityClaim,
    NativeIdentityOptions, NativeIdentityUser, NativeQueryableRoleStore, PurposeProtector,
    QueryableUserStore, RoleClaimAuthorizationPolicy, RoleId, UserId, UserName, UserStore,
    is_conflict_result, is_not_found_result, random_hex_token,
};
use effect_server_identity::{
    IdentityError, IdentityStoragePolicy, SqlxIdentityStore,
    build_principal_with_role_claims_and_revision, identity, identity_store,
};
use std::alloc::Layout;
use std::collections::{BTreeMap, BTreeSet};
use std::num::{NonZeroU16, NonZeroUsize};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use time::{Duration, OffsetDateTime};

const DEFAULT_AUTH_COOKIE_NAME: &str = "mandrill_auth";
const DEFAULT_FLASH_COOKIE_NAME: &str = "mandrill_session";
const DEFAULT_COOKIE_PATH: &str = "/";
const SESSION_PURPOSE: &[&str] = &["mandrill.session.v1"];
const FLASH_PURPOSE: &[&str] = &["mandrill.flash.v1"];
const SESSION_MAGIC: &[u8; 4] = b"MSES";
const DEFAULT_SELF_GRANT_LIFETIME_SECS: i64 = 86_400;
const DEFAULT_RECENT_GRANT_LIFETIME_SECS: i64 = 900;
const MIN_PBKDF2_ITERATIONS: u32 = 10_000;
const DEFAULT_PBKDF2_ITERATIONS: u32 = 10_000;
const IDENTITY_RECIPE_FRAME_BYTES: usize = 4 * 1024;
const IDENTITY_WORK_FRAME_BYTES: usize = 32 * 1024;
const IDENTITY_FRAME_ALIGN: usize = 64;
const IDENTITY_CANCEL_LISTENERS: usize = 4;
const IDENTITY_JOURNAL: &str = "_effect_identity_migrations";

/// Per-application identity cookie & policy configuration (overridable from `def-app` / CLI).
#[derive(Clone, Debug)]
pub struct IdentityPolicyConfig {
    pub auth_cookie_name: String,
    pub flash_cookie_name: String,
    pub cookie_path: String,
    pub cookie_secure: bool,
    pub cookie_same_site: MandrillCookieSameSite,
    pub session_ttl_secs: i64,
    pub recent_auth_window_secs: i64,
    pub pbkdf2_iterations: u32,
    pub lockout_on_failure: bool,
}

impl Default for IdentityPolicyConfig {
    fn default() -> Self {
        Self {
            auth_cookie_name: String::from(DEFAULT_AUTH_COOKIE_NAME),
            flash_cookie_name: String::from(DEFAULT_FLASH_COOKIE_NAME),
            cookie_path: String::from(DEFAULT_COOKIE_PATH),
            cookie_secure: false,
            cookie_same_site: MandrillCookieSameSite::Lax,
            session_ttl_secs: DEFAULT_SELF_GRANT_LIFETIME_SECS,
            recent_auth_window_secs: DEFAULT_RECENT_GRANT_LIFETIME_SECS,
            pbkdf2_iterations: DEFAULT_PBKDF2_ITERATIONS,
            lockout_on_failure: true,
        }
    }
}

impl IdentityPolicyConfig {
    /// Parse and strictly validate a C-ABI [`MandrillIdentityConfig`] (RFC 6265bis + NIST SP 800-132).
    ///
    /// # Safety
    /// Borrowed slices inside `raw` must be valid for the call duration.
    pub unsafe fn from_c_config(raw: &MandrillIdentityConfig) -> BridgeResult<Self> {
        // SAFETY: caller guarantees valid slices inside `raw`.
        let (auth_raw, flash_raw, path_raw) = unsafe {
            (
                read_slice_utf8(raw.auth_cookie_name)
                    .map_err(|st| (st, "invalid auth_cookie_name"))?,
                read_slice_utf8(raw.flash_cookie_name)
                    .map_err(|st| (st, "invalid flash_cookie_name"))?,
                read_slice_utf8(raw.cookie_path).map_err(|st| (st, "invalid cookie_path"))?,
            )
        };
        let auth_cookie_name = if auth_raw.trim().is_empty() {
            String::from(DEFAULT_AUTH_COOKIE_NAME)
        } else {
            auth_raw.trim().to_owned()
        };
        let flash_cookie_name = if flash_raw.trim().is_empty() {
            String::from(DEFAULT_FLASH_COOKIE_NAME)
        } else {
            flash_raw.trim().to_owned()
        };
        let cookie_path = if path_raw.trim().is_empty() {
            String::from(DEFAULT_COOKIE_PATH)
        } else {
            path_raw.trim().to_owned()
        };
        let cookie_secure = raw.cookie_secure != 0;
        let lockout_on_failure = raw.lockout_on_failure != 0;
        let cookie_same_site = match raw.cookie_same_site {
            0 => MandrillCookieSameSite::Lax,
            1 => MandrillCookieSameSite::Strict,
            2 => MandrillCookieSameSite::None,
            _ => return Err((MandrillStatus::InvalidConfig, "invalid cookie_same_site enum")),
        };
        let session_ttl_secs = match raw.session_ttl_secs.cmp(&0) {
            core::cmp::Ordering::Equal => DEFAULT_SELF_GRANT_LIFETIME_SECS,
            core::cmp::Ordering::Greater => raw.session_ttl_secs,
            core::cmp::Ordering::Less => {
                return Err((MandrillStatus::InvalidConfig, "session_ttl_secs must be > 0"));
            }
        };
        let recent_auth_window_secs = if raw.recent_auth_window_secs == 0 {
            DEFAULT_RECENT_GRANT_LIFETIME_SECS.min(session_ttl_secs)
        } else if raw.recent_auth_window_secs > 0 && raw.recent_auth_window_secs <= session_ttl_secs {
            raw.recent_auth_window_secs
        } else {
            return Err((
                MandrillStatus::InvalidConfig,
                "recent_auth_window_secs must be > 0 and <= session_ttl_secs",
            ));
        };
        let pbkdf2_iterations = if raw.pbkdf2_iterations == 0 {
            DEFAULT_PBKDF2_ITERATIONS
        } else if raw.pbkdf2_iterations >= MIN_PBKDF2_ITERATIONS {
            raw.pbkdf2_iterations
        } else {
            return Err((
                MandrillStatus::InvalidConfig,
                "pbkdf2_iterations must be >= 10000",
            ));
        };
        let cfg = Self {
            auth_cookie_name,
            flash_cookie_name,
            cookie_path,
            cookie_secure,
            cookie_same_site,
            session_ttl_secs,
            recent_auth_window_secs,
            pbkdf2_iterations,
            lockout_on_failure,
        };
        cfg.validate()?;
        Ok(cfg)
    }

    /// Enforce RFC 6265 / RFC 6265bis cookie invariants fail-closed.
    pub fn validate(&self) -> BridgeResult<()> {
        if !is_valid_rfc6265_cookie_name(&self.auth_cookie_name)
            || !is_valid_rfc6265_cookie_name(&self.flash_cookie_name)
        {
            return Err((MandrillStatus::InvalidConfig, "invalid RFC 6265 cookie name"));
        }
        if self.auth_cookie_name == self.flash_cookie_name {
            return Err((
                MandrillStatus::InvalidConfig,
                "auth_cookie_name and flash_cookie_name must be distinct",
            ));
        }
        if !self.cookie_path.starts_with('/')
            || self.cookie_path.contains([';', '\r', '\n'])
        {
            return Err((MandrillStatus::InvalidConfig, "invalid cookie_path"));
        }
        for name in [&self.auth_cookie_name, &self.flash_cookie_name] {
            if name.starts_with("__Host-") && (!self.cookie_secure || self.cookie_path != "/") {
                return Err((
                    MandrillStatus::InvalidConfig,
                    "__Host- cookies require cookie_secure=true and cookie_path=\"/\" (RFC 6265bis)",
                ));
            }
            if name.starts_with("__Secure-") && !self.cookie_secure {
                return Err((
                    MandrillStatus::InvalidConfig,
                    "__Secure- cookies require cookie_secure=true (RFC 6265bis)",
                ));
            }
        }
        if self.cookie_same_site == MandrillCookieSameSite::None && !self.cookie_secure {
            return Err((
                MandrillStatus::InvalidConfig,
                "SameSite=None requires cookie_secure=true (RFC 6265bis)",
            ));
        }
        Ok(())
    }

    const fn same_site_str(&self) -> &'static str {
        match self.cookie_same_site {
            MandrillCookieSameSite::Lax => "Lax",
            MandrillCookieSameSite::Strict => "Strict",
            MandrillCookieSameSite::None => "None",
        }
    }

    fn format_set_cookie(&self, name: &str, value: &str, clear: bool) -> String {
        let mut out = format!(
            "{name}={value}; Path={}; {}HttpOnly; SameSite={}",
            self.cookie_path,
            if clear { "Max-Age=0; " } else { "" },
            self.same_site_str(),
        );
        if self.cookie_secure {
            out.push_str("; Secure");
        }
        out
    }
}

fn is_valid_rfc6265_cookie_name(name: &str) -> bool {
    !name.is_empty()
        && name.bytes().all(|b| {
            b.is_ascii_graphic()
                && !matches!(
                    b,
                    b'(' | b')'
                        | b'<'
                        | b'>'
                        | b'@'
                        | b','
                        | b';'
                        | b':'
                        | b'\\'
                        | b'"'
                        | b'/'
                        | b'['
                        | b']'
                        | b'?'
                        | b'='
                        | b'{'
                        | b'}'
                )
        })
}

type RuntimeIdentityDef = IdentityDefinition<
    IdentityStores<SqlxIdentityStore>,
    CombinedNativeComponents,
    IdentityPolicies<
        Missing,
        Missing,
        Missing,
        Missing,
        Missing,
        Missing,
        Missing,
        Missing,
        Missing,
        Selected<NativePrincipalPolicy>,
        Missing,
        Missing,
        Missing,
    >,
    fn(IdentityError) -> MandrillStatus,
>;

struct IdentityRegionBacking {
    construction: EffectConstruction<MandrillRuntimeEnv, MandrillStatus>,
    run_frames: RunFrames,
}

impl IdentityRegionBacking {
    fn prepare(memory: &PreparedMemory<'static>) -> BridgeResult<Self> {
        let usage = memory
            .usage(REGION_IDENTITY)
            .map_err(|e| (map_memory_status(e), "REGION_IDENTITY is not configured"))?;
        let avail = usage.committed.get().saturating_sub(usage.active_backing.get());
        let recipe_layout = Layout::from_size_align(IDENTITY_RECIPE_FRAME_BYTES, IDENTITY_FRAME_ALIGN)
            .map_err(|_| (MandrillStatus::InternalDefect, "invalid identity recipe layout"))?;
        let work_layout = Layout::from_size_align(IDENTITY_WORK_FRAME_BYTES, IDENTITY_FRAME_ALIGN)
            .map_err(|_| (MandrillStatus::InternalDefect, "invalid identity work layout"))?;

        let mut chosen_slots: usize = 0;
        for &slots in &[32_usize, 16, 8, 4, 2] {
            let recipe_bytes = frame_pool_demand(slots * 2, recipe_layout)
                .map_err(|e| (map_memory_status(e), "identity recipe demand overflow"))?
                .bytes
                .get();
            let run_bytes = run_frames_demand(
                slots,
                work_layout,
                slots,
                work_layout,
                slots,
                IDENTITY_CANCEL_LISTENERS,
                0,
                0,
            )
            .map_err(|e| (map_memory_status(e), "identity run_frames demand overflow"))?
            .bytes
            .get();
            // Include modest alignment slack between independent region allocations.
            if recipe_bytes.saturating_add(run_bytes).saturating_add(4096) <= avail {
                chosen_slots = slots;
                break;
            }
        }
        if chosen_slots == 0 {
            return Err((
                MandrillStatus::MemoryUnderbudget,
                "REGION_IDENTITY byte budget insufficient for identity frame pools",
            ));
        }

        let recipes = memory
            .frames(REGION_IDENTITY, chosen_slots * 2, recipe_layout)
            .map_err(|e| (map_memory_status(e), "identity recipe FramePool allocation failed"))?;
        let construction: EffectConstruction<MandrillRuntimeEnv, MandrillStatus> = effect! {
            construction;
            pool: &recipes,
            on_capacity: map_memory_status,
        }
        .map_err(|e| (map_memory_status(e), "identity EffectConstruction failed"))?;

        let work = memory
            .frames(REGION_IDENTITY, chosen_slots, work_layout)
            .map_err(|e| (map_memory_status(e), "identity work FramePool allocation failed"))?;
        let cleanup = memory
            .frames(REGION_IDENTITY, chosen_slots, work_layout)
            .map_err(|e| (map_memory_status(e), "identity cleanup FramePool allocation failed"))?;
        let run_frames = RunFrames::new(work, cleanup)
            .and_then(|rf| {
                rf.with_cancellation(memory, REGION_IDENTITY, chosen_slots, IDENTITY_CANCEL_LISTENERS)
            })
            .map_err(|e| (map_memory_status(e), "identity RunFrames preparation failed"))?;
        Ok(Self {
            construction,
            run_frames,
        })
    }

    fn try_clone(&self) -> BridgeResult<Self> {
        let construction = self
            .construction
            .try_clone()
            .map_err(|e| (map_memory_status(e), "identity EffectConstruction clone refused"))?;
        let run_frames = self
            .run_frames
            .try_clone()
            .map_err(|e| (map_memory_status(e), "identity RunFrames clone refused"))?;
        Ok(Self {
            construction,
            run_frames,
        })
    }
}

struct IdentityEngine {
    backend: SqlxIdentityStore,
    definition: RuntimeIdentityDef,
    protector: PurposeProtector,
    claims_options: ClaimsIdentityOptions,
    policy: IdentityPolicyConfig,
    backing: IdentityRegionBacking,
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
}

impl RetainedAuthOutcome {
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

#[derive(Default)]
struct SessionEnvelope {
    session_id: String,
    user_id: String,
    issued_unix: i64,
    flash: Vec<String>,
}

/// Complete `effect_server_identity` state owned by `MandrillRuntimeInner`.
pub struct IdentityState {
    env: Arc<MandrillRuntimeEnv>,
    region_backing: MetadataLock<Option<IdentityRegionBacking>>,
    engine: MetadataLock<Option<Arc<IdentityEngine>>>,
    revoked_sessions: MetadataLock<BTreeSet<String>>,
    session_issued: MetadataLock<BTreeMap<String, i64>>,
    outcomes: MetadataLock<BTreeMap<u64, Arc<RetainedAuthOutcome>>>,
    last_sync_ctx: MetadataLock<Option<Arc<RetainedAuthOutcome>>>,
    next_id: AtomicU64,
}

impl IdentityState {
    #[must_use]
    pub const fn new(env: Arc<MandrillRuntimeEnv>) -> Self {
        Self {
            env,
            region_backing: MetadataLock::new(None),
            engine: MetadataLock::new(None),
            revoked_sessions: MetadataLock::new(BTreeSet::new()),
            session_issued: MetadataLock::new(BTreeMap::new()),
            outcomes: MetadataLock::new(BTreeMap::new()),
            last_sync_ctx: MetadataLock::new(None),
            next_id: AtomicU64::new(1),
        }
    }

    pub fn shutdown(&self) {
        self.last_sync_ctx.with(|slot| *slot = None);
        self.outcomes.with(BTreeMap::clear);
        self.session_issued.with(BTreeMap::clear);
        self.revoked_sessions.with(BTreeSet::clear);
        self.engine.with(|slot| *slot = None);
        self.region_backing.with(|slot| *slot = None);
    }

    fn require_engine(&self) -> BridgeResult<Arc<IdentityEngine>> {
        self.engine
            .with(|slot| slot.clone())
            .ok_or((MandrillStatus::SubsystemDisabled, "identity subsystem not initialized"))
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
        let exit = self.env.block_on_with_frames(program, frames);
        match exit {
            Exit::Success(val) => Ok(val),
            Exit::Fail(st) => Err((st, context)),
            Exit::Interrupted => Err((MandrillStatus::Cancelled, context)),
            Exit::Die(_) | Exit::FinalizationFailed(_) => {
                Err((MandrillStatus::InternalDefect, context))
            }
        }
    }

    /// Initialize `SqlxIdentityStore` + `IdentityDefinition` with default cookie/policy settings.
    pub fn init(
        &self,
        rt: &MandrillRuntimeInner,
        sql_pool_id: u64,
        cookie_key: &[u8],
    ) -> BridgeResult<()> {
        self.init_with_config(rt, sql_pool_id, cookie_key, IdentityPolicyConfig::default())
    }

    /// Initialize `SqlxIdentityStore` + `_effect_identity_migrations` + `IdentityDefinition` + `PurposeProtector`
    /// with validated per-application [`IdentityPolicyConfig`].
    pub fn init_with_config(
        &self,
        rt: &MandrillRuntimeInner,
        sql_pool_id: u64,
        cookie_key: &[u8],
        policy: IdentityPolicyConfig,
    ) -> BridgeResult<()> {
        policy.validate()?;
        let protector = PurposeProtector::from_raw_key(cookie_key)
            .map_err(|_| (MandrillStatus::InvalidConfig, "identity cookie key must be >= 32 bytes"))?;
        let backing = self.ensure_region_backing(&rt.memory)?;
        let kernel = rt.sql.pool_kernel(sql_pool_id)?;
        let pool = kernel.pool().clone();
        let eff = effect_try_future! {
            once;
            body: move |_cancel| async move {
                let backend = identity_store! {
                    sqlx;
                    pool: pool,
                    policy: IdentityStoragePolicy {
                        challenge_capacity: NonZeroUsize::MIN.saturating_add(31),
                        utc_now: OffsetDateTime::now_utc,
                    },
                }
                .map_err(|_| MandrillStatus::IoError)?;
                backend
                    .initialize_with_journal(IDENTITY_JOURNAL)
                    .await
                    .map_err(|_| MandrillStatus::IoError)?;
                Ok::<SqlxIdentityStore, MandrillStatus>(backend)
            },
            on_error: core::convert::identity,
        };
        let init_frames = backing
            .run_frames
            .try_clone()
            .map_err(|e| (map_memory_status(e), "identity init RunFrames clone refused"))?;
        let backend = match self.env.block_on_with_frames(&eff, init_frames) {
            Exit::Success(b) => b,
            Exit::Fail(st) => return Err((st, "identity store initialization failed")),
            Exit::Interrupted => {
                return Err((MandrillStatus::Cancelled, "identity store init interrupted"));
            }
            Exit::Die(_) | Exit::FinalizationFailed(_) => {
                return Err((MandrillStatus::InternalDefect, "identity store init defect"));
            }
        };

        let stores = identity_store! {
            backend: backend.clone(),
        }
        .map_err(|e| (map_identity_error_ref(&e), "identity_store assembly failed"))?;

        let components = CombinedNativeComponents::standard(
            String::from("Mandrill.Session"),
            NativeIdentityOptions::default(),
            policy.pbkdf2_iterations,
            NonZeroUsize::MIN.saturating_add(3),
        )
        .map_err(|e| (map_identity_error_ref(&e), "identity components setup failed"))?;

        let claims_options = ClaimsIdentityOptions::default();
        let error_mapper: fn(IdentityError) -> MandrillStatus = |e| map_identity_error_ref(&e);
        let definition = identity! {
            storage: stores,
            configure_native: components,
            grant_policy: GrantPolicy {
                self_lifetime: Duration::seconds(policy.session_ttl_secs),
                recent_lifetime: Duration::seconds(policy.recent_auth_window_secs),
            },
            clock: IdentityClock::new(OffsetDateTime::now_utc),
            errors: error_mapper,
            admission: NonZeroUsize::MIN.saturating_add(31),
            principal_factory: NativePrincipalPolicy::new(claims_options.clone()),
        }
        .map_err(|e| (map_identity_error_ref(&e), "IdentityDefinition assembly failed"))?;

        self.engine.with(|slot| {
            *slot = Some(Arc::new(IdentityEngine {
                backend,
                definition,
                protector,
                claims_options,
                policy,
                backing,
            }));
        });
        Ok(())
    }

    fn ensure_region_backing(
        &self,
        memory: &PreparedMemory<'static>,
    ) -> BridgeResult<IdentityRegionBacking> {
        let existing = self
            .region_backing
            .with(|slot| slot.as_ref().map(IdentityRegionBacking::try_clone));
        if let Some(res) = existing {
            return res;
        }
        let fresh = IdentityRegionBacking::prepare(memory)?;
        let clone = fresh.try_clone()?;
        self.region_backing.with(|slot| *slot = Some(fresh));
        Ok(clone)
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
        let mut user = NativeIdentityUser::with_user_name(uname);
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
                }
            },
        })
    }

    /// Password login via `identity! { login(...) }` + encrypted `PurposeProtector` session cookie.
    pub fn make_login_effect(
        self: &Arc<Self>,
        email_or_username: &str,
        password: &str,
        persistent: bool,
    ) -> BridgeResult<Effect<(String, RetainedAuthOutcome), MandrillStatus, MandrillRuntimeEnv>> {
        let uname = UserName::parse(email_or_username)
            .map_err(|_| (MandrillStatus::Unauthorized, "invalid username"))?;
        let login_eff = {
            let engine = self.require_engine()?;
            let eff = identity! {
                identity: &engine.definition,
                storage: &engine.backing.construction,
                login(LoginInput {
                    user_name: uname.to_string(),
                    password: password.to_owned(),
                    persistent,
                    lockout_on_failure: engine.policy.lockout_on_failure,
                }),
            };
            drop(engine);
            eff
        };
        let state = Arc::clone(self);
        let engine_after = self.require_engine()?;
        Ok(effect! {
            bind;
            program: login_eff,
            body: move |outcome: LoginOutcome| {
                let state = Arc::clone(&state);
                let engine = Arc::clone(&engine_after);
                effect_try_future! {
                    once;
                    body: move |_cancel| async move {
                        let LoginOutcome::Completed { actor, .. } = outcome else {
                            return Err(MandrillStatus::Unauthorized);
                        };
                        let sid = random_hex_token(16).map_err(|_| MandrillStatus::InternalDefect)?;
                        let now_unix = OffsetDateTime::now_utc().unix_timestamp();
                        state.session_issued.with(|m| {
                            let _ = m.insert(sid.clone(), now_unix);
                        });
                        let uid_str = actor.user_id().to_string();
                        let env_data = SessionEnvelope {
                            session_id: sid.clone(),
                            user_id: uid_str,
                            issued_unix: now_unix,
                            flash: Vec::new(),
                        };
                        let set_cookie =
                            protect_session_set_cookie(&engine.protector, &engine.policy, &env_data)
                                .map_err(|(st, _)| st)?;
                        let auth_out =
                            load_live_auth_outcome(&engine, actor.user_id(), now_unix, &sid, "", "")
                                .await?;
                        Ok::<(String, RetainedAuthOutcome), MandrillStatus>((set_cookie, auth_out))
                    },
                    on_error: core::convert::identity,
                }
            },
        })
    }

    /// Logout: revoke `session_id` from the encrypted cookie and return clearing `Set-Cookie`.
    pub fn logout(&self, cookie_header: &str) -> BridgeResult<String> {
        let engine = self.require_engine()?;
        let env_opt = unprotect_session_from_header(&engine.protector, &engine.policy, cookie_header).ok();
        let clear = engine
            .policy
            .format_set_cookie(&engine.policy.auth_cookie_name, "", true);
        drop(engine);
        if let Some(env_data) = env_opt
            && !env_data.session_id.is_empty()
        {
            self.revoked_sessions.with(|s| {
                let _ = s.insert(env_data.session_id.clone());
            });
            self.session_issued.with(|m| {
                let _ = m.remove(&env_data.session_id);
            });
        }
        Ok(clear)
    }

    fn unprotect_session(&self, cookie_header: &str) -> Result<SessionEnvelope, MandrillStatus> {
        let engine = self.require_engine().map_err(|(st, _)| st)?;
        unprotect_session_from_header(&engine.protector, &engine.policy, cookie_header)
    }

    /// Authenticate an encrypted session cookie and load live DB principal/claims/revision.
    pub fn make_authenticate_effect(
        self: &Arc<Self>,
        cookie_header: &str,
        method: &str,
        uri: &str,
    ) -> BridgeResult<Effect<RetainedAuthOutcome, MandrillStatus, MandrillRuntimeEnv>> {
        let (env_data, session_ttl_secs) = {
            let engine = self.require_engine()?;
            let data =
                unprotect_session_from_header(&engine.protector, &engine.policy, cookie_header)
                    .map_err(|_| (MandrillStatus::Unauthorized, "invalid or tampered session cookie"))?;
            let ttl = engine.policy.session_ttl_secs;
            drop(engine);
            (data, ttl)
        };
        if env_data.session_id.is_empty() || env_data.user_id.is_empty() {
            return Err((MandrillStatus::Unauthorized, "cookie carries no authenticated session"));
        }
        let revoked = self
            .revoked_sessions
            .with(|s| s.contains(&env_data.session_id));
        if revoked {
            return Err((MandrillStatus::Unauthorized, "session has been revoked"));
        }
        let uid = UserId::parse(&env_data.user_id)
            .map_err(|_| (MandrillStatus::Unauthorized, "malformed user_id in session"))?;
        let now_unix = OffsetDateTime::now_utc().unix_timestamp();
        if now_unix.saturating_sub(env_data.issued_unix) > session_ttl_secs {
            return Err((MandrillStatus::Unauthorized, "session expired"));
        }
        let engine = self.require_engine()?;
        let method_owned = method.to_owned();
        let uri_owned = uri.to_owned();
        Ok(effect_try_future! {
            once;
            body: move |_cancel| async move {
                load_live_auth_outcome(
                    &engine,
                    uid,
                    env_data.issued_unix,
                    &env_data.session_id,
                    &method_owned,
                    &uri_owned,
                )
                .await
            },
            on_error: core::convert::identity,
        })
    }

    /// Store sync auth outcome to keep `MandrillIdentityAuthCtx` borrowed slices alive.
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
        let env_data = unprotect_session_from_header(&engine.protector, &engine.policy, cookie_header)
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
        let env_data = unprotect_session_from_header(&engine.protector, &engine.policy, cookie_header)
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
        let env_data = self
            .unprotect_session(cookie_header)
            .map_err(|_| (MandrillStatus::Unauthorized, 0, "invalid session cookie"))?;
        if env_data.session_id.is_empty() || env_data.user_id.is_empty() {
            return Err((MandrillStatus::Unauthorized, 0, "unauthenticated session cookie"));
        }
        if self.revoked_sessions.with(|s| s.contains(&env_data.session_id)) {
            return Err((MandrillStatus::Unauthorized, 0, "revoked session"));
        }
        let uid = UserId::parse(&env_data.user_id)
            .map_err(|_| (MandrillStatus::Unauthorized, 0, "invalid user_id"))?;
        let engine = self
            .require_engine()
            .map_err(|(st, msg)| (st, 0, msg))?;
        let perm = permission.to_owned();
        let eff = effect_try_future! {
            once;
            body: move |_cancel| async move {
                let Some(user) = engine
                    .backend
                    .find_user_by_id(&uid)
                    .await
                    .map_err(|_| MandrillStatus::IoError)?
                else {
                    return Ok((MandrillStatus::Unauthorized, 0_u64));
                };
                let (principal, rev_uuid) = build_principal_with_role_claims_and_revision(
                    &engine.backend,
                    &user,
                    &engine.claims_options,
                )
                .await
                .map_err(|e| map_identity_error_ref(&e))?;
                let live_rev = uuid_bytes_to_u64(rev_uuid.as_bytes());
                let policy = RoleClaimAuthorizationPolicy::require_permission(perm);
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

    /// Unified async live DB RBAC + TOCTOU + recent-auth + CSRF authorization `Effect`.
    pub fn make_authorize_live_effect(
        self: &Arc<Self>,
        req: LiveAuthzRequest,
    ) -> BridgeResult<Effect<(MandrillStatus, u64), MandrillStatus, MandrillRuntimeEnv>> {
        let engine = self.require_engine()?;
        let uid = UserId::parse(&req.user_id)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid user_id"))?;
        let state = Arc::clone(self);
        Ok(effect_try_future! {
            once;
            body: move |_cancel| async move {
                if !req.session_id.is_empty()
                    && state.revoked_sessions.with(|s| s.contains(&req.session_id))
                {
                    return Ok((MandrillStatus::Unauthorized, 0));
                }
                if req.require_recent_auth && !req.session_id.is_empty() {
                    let now_unix = OffsetDateTime::now_utc().unix_timestamp();
                    let issued = state.session_issued.with(|m| m.get(&req.session_id).copied());
                    if issued.is_none_or(|t| now_unix.saturating_sub(t) > engine.policy.recent_auth_window_secs) {
                        return Ok((MandrillStatus::Unauthorized, 0));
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
                let Some(user) = engine
                    .backend
                    .find_user_by_id(&uid)
                    .await
                    .map_err(|_| MandrillStatus::IoError)?
                else {
                    return Ok((MandrillStatus::Unauthorized, 0));
                };
                let (principal, rev_uuid) = build_principal_with_role_claims_and_revision(
                    &engine.backend,
                    &user,
                    &engine.claims_options,
                )
                .await
                .map_err(|e| map_identity_error_ref(&e))?;
                let live_rev = uuid_bytes_to_u64(rev_uuid.as_bytes());
                if !req.permission.is_empty() {
                    let policy = RoleClaimAuthorizationPolicy::require_permission(req.permission);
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
                        let norm = RoleClaimAuthorizationPolicy::require_role(
                            req.role.to_ascii_uppercase(),
                        );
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
                Ok::<(MandrillStatus, u64), MandrillStatus>((MandrillStatus::Ok, live_rev))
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
    // RBAC Admin CRUD & Password Step-Up via `identity! { invoke_once(...) }`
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
        let eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            invoke_once((uid, rname, perm)),
            native |native, (uid, rname, perm), _authority, _policies| {
                let role = match native.roles.find_by_name(rname.clone()).await.map_err(IdentityError::Native)? {
                    Some(existing) => existing,
                    None => native.roles.create(rname.clone()).await.map_err(IdentityError::Native)?,
                };
                if !perm.is_empty() {
                    let claim = make_identity_claim(DEFAULT_PERMISSION_CLAIM_TYPE, &perm)?;
                    let existing = native.roles.get_claims(&role).await.map_err(IdentityError::Native)?;
                    if !existing.iter().any(|c| c == &claim) {
                        check_identity_result(native.roles.add_claim(&role, claim).await)?;
                    }
                }
                let user = native
                    .sign_in
                    .user_manager()
                    .find_by_id(&uid)
                    .await
                    .map_err(IdentityError::Native)?
                    .ok_or(IdentityError::Policy(StatusCode::NOT_FOUND))?;
                let in_role = native
                    .sign_in
                    .user_manager()
                    .is_in_role(&user, rname.as_str())
                    .await
                    .map_err(IdentityError::Native)?;
                if !in_role {
                    check_identity_result(
                        native.sign_in.user_manager().add_to_role(&user, rname.as_str()).await,
                    )?;
                }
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
        let eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            invoke_once((uid, rname, perm)),
            native |native, (uid, rname, perm), _authority, _policies| {
                let role = native
                    .roles
                    .find_by_name(rname.clone())
                    .await
                    .map_err(IdentityError::Native)?
                    .ok_or(IdentityError::Policy(StatusCode::NOT_FOUND))?;
                if perm.is_empty() {
                    let user = native
                        .sign_in
                        .user_manager()
                        .find_by_id(&uid)
                        .await
                        .map_err(IdentityError::Native)?
                        .ok_or(IdentityError::Policy(StatusCode::NOT_FOUND))?;
                    check_identity_result(
                        native
                            .sign_in
                            .user_manager()
                            .remove_from_role(&user, rname.as_str())
                            .await,
                    )?;
                } else {
                    let claim = make_identity_claim(DEFAULT_PERMISSION_CLAIM_TYPE, &perm)?;
                    check_identity_result(native.roles.remove_claim(&role, &claim).await)?;
                }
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
            native |native, rname, _authority, _policies| {
                let role = native.roles.create(rname).await.map_err(IdentityError::Native)?;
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
        let stamp = if expected_stamp.is_empty() {
            None
        } else {
            Some(
                ConcurrencyStamp::parse(expected_stamp)
                    .map_err(|_| (MandrillStatus::Conflict, "invalid concurrency stamp"))?,
            )
        };
        let next_name = UserName::parse(new_name)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid new role name"))?;
        let next_norm = NormalizedUserName::normalize(&next_name)
            .map_err(|_| (MandrillStatus::InvalidArg, "invalid normalized role name"))?;
        let eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            invoke_once((rid, stamp, next_name, next_norm)),
            native |native, (rid, stamp, next_name, next_norm), _authority, _policies| {
                let role = native
                    .roles
                    .find_by_id(&rid)
                    .await
                    .map_err(IdentityError::Native)?
                    .ok_or(IdentityError::Policy(StatusCode::NOT_FOUND))?;
                if let Some(expected) = stamp.as_ref()
                    && role.concurrency_stamp() != expected
                {
                    return Err(conflict_identity_err());
                }
                let updated_in = role.with_name_and_normalized_name(next_name, next_norm);
                let updated = native
                    .roles
                    .update(updated_in)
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
        let stamp = if expected_stamp.is_empty() {
            None
        } else {
            Some(
                ConcurrencyStamp::parse(expected_stamp)
                    .map_err(|_| (MandrillStatus::Conflict, "invalid concurrency stamp"))?,
            )
        };
        let eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            invoke_once((rid, stamp)),
            native |native, (rid, stamp), _authority, _policies| {
                let role = native
                    .roles
                    .find_by_id(&rid)
                    .await
                    .map_err(IdentityError::Native)?
                    .ok_or(IdentityError::Policy(StatusCode::NOT_FOUND))?;
                if let Some(expected) = stamp.as_ref()
                    && role.concurrency_stamp() != expected
                {
                    return Err(conflict_identity_err());
                }
                check_identity_result(native.roles.delete(&role).await)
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
        let stamp = if expected_stamp.is_empty() {
            None
        } else {
            Some(
                ConcurrencyStamp::parse(expected_stamp)
                    .map_err(|_| (MandrillStatus::Conflict, "invalid concurrency stamp"))?,
            )
        };
        let claim = make_identity_claim(claim_type, claim_value)
            .map_err(|e| (map_identity_error_ref(&e), "invalid role claim"))?;
        let eff = identity! {
            identity: &engine.definition,
            storage: &engine.backing.construction,
            invoke_once((rid, stamp, claim, add)),
            native |native, (rid, stamp, claim, add), _authority, _policies| {
                let role = native
                    .roles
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
                    native.roles.add_claim(&role, claim).await
                } else {
                    native.roles.remove_claim(&role, &claim).await
                };
                check_identity_result(res)?;
                let updated = native
                    .roles
                    .update(role)
                    .await
                    .map_err(IdentityError::Native)?;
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
            native |native, (uid, rname), _authority, _policies| {
                // Strictly verify role exists — NEVER auto-create!
                let _role = native
                    .roles
                    .find_by_name(rname.clone())
                    .await
                    .map_err(IdentityError::Native)?
                    .ok_or(IdentityError::Policy(StatusCode::NOT_FOUND))?;
                let user = native
                    .sign_in
                    .user_manager()
                    .find_by_id(&uid)
                    .await
                    .map_err(IdentityError::Native)?
                    .ok_or(IdentityError::Policy(StatusCode::NOT_FOUND))?;
                check_identity_result(
                    native.sign_in.user_manager().add_to_role(&user, rname.as_str()).await,
                )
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
            native |native, (uid, claim, add), _authority, _policies| {
                let user = native
                    .sign_in
                    .user_manager()
                    .find_by_id(&uid)
                    .await
                    .map_err(IdentityError::Native)?
                    .ok_or(IdentityError::Policy(StatusCode::NOT_FOUND))?;
                let res = if add {
                    native.sign_in.user_manager().add_claim(&user, claim).await
                } else {
                    native.sign_in.user_manager().remove_claim(&user, &claim).await
                };
                check_identity_result(res)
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
            native |native, (uname, pw), _authority, _policies| {
                let user = native
                    .sign_in
                    .user_manager()
                    .find_by_name(uname.as_str())
                    .await
                    .map_err(IdentityError::Native)?
                    .ok_or(IdentityError::Unauthorized)?;
                let valid = native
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

    pub fn insert_outcome(&self, outcome: RetainedAuthOutcome) -> u64 {
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        self.outcomes.with(|m| {
            let _ = m.insert(id, Arc::new(outcome));
        });
        id
    }

    pub fn get_outcome(&self, outcome_id: u64) -> BridgeResult<Arc<RetainedAuthOutcome>> {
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
// Internal Helpers (Live Principal, Session Envelope, CSRF, Error Mapping)
// ---------------------------------------------------------------------------

async fn load_live_auth_outcome(
    engine: &IdentityEngine,
    uid: UserId,
    issued_unix: i64,
    session_id: &str,
    method: &str,
    uri: &str,
) -> Result<RetainedAuthOutcome, MandrillStatus> {
    let Some(user) = engine
        .backend
        .find_user_by_id(&uid)
        .await
        .map_err(|_| MandrillStatus::IoError)?
    else {
        return Err(MandrillStatus::Unauthorized);
    };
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
                    _ => cv.to_owned(),
                },
                Err(_) => cv.to_owned(),
            };
            if !roles.iter().any(|r| r == &display) {
                roles.push(display);
            }
        } else if ct == DEFAULT_PERMISSION_CLAIM_TYPE && !perms.iter().any(|p| p == cv) {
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
    })
}

fn uuid_bytes_to_u64(bytes: &[u8; 16]) -> u64 {
    let arr = bytes.first_chunk::<8>().copied().unwrap_or([1; 8]);
    let val = u64::from_le_bytes(arr);
    if val == 0 { 1 } else { val }
}

fn mint_csrf_proof(
    protector: &PurposeProtector,
    session_id: &str,
    user_id: &str,
    method: &str,
    uri: &str,
) -> BridgeResult<String> {
    let m = method.trim().to_ascii_uppercase();
    let purposes = ["mandrill.csrf.v1", m.as_str(), uri, user_id, session_id];
    protector
        .protect(&purposes, b"csrf")
        .map_err(|_| (MandrillStatus::InternalDefect, "CSRF proof encryption failed"))
}

fn verify_csrf_proof(
    protector: &PurposeProtector,
    session_id: &str,
    user_id: &str,
    method: &str,
    uri: &str,
    token: &str,
) -> BridgeResult<()> {
    let m = method.trim().to_ascii_uppercase();
    let purposes = ["mandrill.csrf.v1", m.as_str(), uri, user_id, session_id];
    let plain = protector
        .unprotect(&purposes, token.trim())
        .map_err(|_| (MandrillStatus::Forbidden, "CSRF proof rejected for method/URI"))?;
    if plain == b"csrf" {
        Ok(())
    } else {
        Err((MandrillStatus::Forbidden, "invalid CSRF proof payload"))
    }
}

fn encode_session_envelope(env: &SessionEnvelope) -> Vec<u8> {
    let mut out = Vec::with_capacity(64);
    out.extend_from_slice(SESSION_MAGIC);
    push_str(&mut out, &env.session_id);
    push_str(&mut out, &env.user_id);
    out.extend_from_slice(&env.issued_unix.to_le_bytes());
    push_u32(&mut out, env.flash.len());
    for f in &env.flash {
        push_str(&mut out, f);
    }
    out
}

fn decode_session_envelope(bytes: &[u8]) -> Result<SessionEnvelope, MandrillStatus> {
    if bytes.get(..4) != Some(SESSION_MAGIC) {
        return Err(MandrillStatus::Unauthorized);
    }
    let mut pos = 4_usize;
    let session_id = take_str(bytes, &mut pos)?;
    let user_id = take_str(bytes, &mut pos)?;
    let ts_slice = bytes.get(pos..pos + 8).ok_or(MandrillStatus::Unauthorized)?;
    let ts_arr: [u8; 8] = ts_slice.try_into().map_err(|_| MandrillStatus::Unauthorized)?;
    let issued_unix = i64::from_le_bytes(ts_arr);
    pos += 8;
    let flash_cnt = usize::try_from(take_u32(bytes, &mut pos)?).map_err(|_| MandrillStatus::Unauthorized)?;
    let mut flash = Vec::with_capacity(flash_cnt);
    for _ in 0..flash_cnt {
        flash.push(take_str(bytes, &mut pos)?);
    }
    if pos != bytes.len() {
        return Err(MandrillStatus::Unauthorized);
    }
    Ok(SessionEnvelope {
        session_id,
        user_id,
        issued_unix,
        flash,
    })
}

fn protect_cookie_set_header(
    protector: &PurposeProtector,
    policy: &IdentityPolicyConfig,
    cookie_name: &str,
    purpose: &[&str],
    env: &SessionEnvelope,
) -> BridgeResult<String> {
    let plain = encode_session_envelope(env);
    let tok = protector
        .protect(purpose, &plain)
        .map_err(|_| (MandrillStatus::InternalDefect, "session encryption failed"))?;
    Ok(policy.format_set_cookie(cookie_name, &tok, false))
}

fn protect_session_set_cookie(
    protector: &PurposeProtector,
    policy: &IdentityPolicyConfig,
    env: &SessionEnvelope,
) -> BridgeResult<String> {
    protect_cookie_set_header(
        protector,
        policy,
        &policy.auth_cookie_name,
        SESSION_PURPOSE,
        env,
    )
}

fn extract_named_cookie_token(
    cookie_name: &str,
    raw_header: &str,
) -> Result<String, MandrillStatus> {
    let trimmed = raw_header.trim();
    if trimmed.is_empty() {
        return Err(MandrillStatus::Unauthorized);
    }
    // RFC 6265 Cookie header parsing via `effect_server::FieldSource::Cookie`.
    if let Ok(val) = cookie_get(trimmed, cookie_name)
        && !val.is_empty()
    {
        return Ok(val);
    }
    // Also accept a `Set-Cookie` string (`name=VAL; Path=/; ...`) directly.
    if let Some(first) = trimmed.split(';').next()
        && let Some((k, v)) = first.split_once('=')
        && k.trim() == cookie_name
        && !v.trim().is_empty()
    {
        return Ok(v.trim().to_owned());
    }
    Err(MandrillStatus::Unauthorized)
}

fn unprotect_cookie_from_header(
    protector: &PurposeProtector,
    cookie_name: &str,
    purpose: &[&str],
    raw_header: &str,
) -> Result<SessionEnvelope, MandrillStatus> {
    let tok = extract_named_cookie_token(cookie_name, raw_header)?;
    let plain = protector
        .unprotect(purpose, &tok)
        .map_err(|_| MandrillStatus::Unauthorized)?;
    decode_session_envelope(&plain)
}

fn unprotect_session_from_header(
    protector: &PurposeProtector,
    policy: &IdentityPolicyConfig,
    raw_header: &str,
) -> Result<SessionEnvelope, MandrillStatus> {
    unprotect_cookie_from_header(protector, &policy.auth_cookie_name, SESSION_PURPOSE, raw_header)
}

fn make_identity_claim(
    claim_type: &str,
    claim_value: &str,
) -> Result<NativeIdentityClaim, IdentityError> {
    let ct = ClaimType::parse(claim_type)
        .map_err(|_| IdentityError::Configuration("invalid claim type"))?;
    let cv = ClaimValue::parse(claim_value)
        .map_err(|_| IdentityError::Configuration("invalid claim value"))?;
    Ok(NativeIdentityClaim::new(ct, cv))
}

fn check_identity_result(res: IdentityResult) -> Result<(), IdentityError> {
    if res.succeeded() {
        Ok(())
    } else {
        Err(IdentityError::Native(res))
    }
}

fn conflict_identity_err() -> IdentityError {
    IdentityError::Native(IdentityResult::failed(vec![
        DefaultIdentityErrorDescriber::concurrency_failure(),
    ]))
}

fn map_identity_error_ref(err: &IdentityError) -> MandrillStatus {
    match err {
        IdentityError::Unauthorized
        | IdentityError::StaleGrant
        | IdentityError::Bearer(_)
        | IdentityError::Ticket(_) => MandrillStatus::Unauthorized,
        IdentityError::Policy(status) => match *status {
            StatusCode::UNAUTHORIZED => MandrillStatus::Unauthorized,
            StatusCode::FORBIDDEN => MandrillStatus::Forbidden,
            StatusCode::NOT_FOUND => MandrillStatus::NotFound,
            StatusCode::CONFLICT => MandrillStatus::Conflict,
            _ => MandrillStatus::InvalidArg,
        },
        IdentityError::Configuration(_)
        | IdentityError::MissingCapability(_)
        | IdentityError::MissingPolicy(_)
        | IdentityError::WrongConfiguration => MandrillStatus::InvalidArg,
        IdentityError::Native(res) => {
            if is_conflict_result(res) {
                MandrillStatus::Conflict
            } else if is_not_found_result(res) {
                MandrillStatus::NotFound
            } else {
                MandrillStatus::InvalidArg
            }
        }
        IdentityError::Store(se) => {
            if is_conflict_in_chain(se) {
                MandrillStatus::Conflict
            } else {
                MandrillStatus::IoError
            }
        }
        IdentityError::Sql(sql_e) => crate::sql::map_sql_error(sql_e),
        IdentityError::Admission(_) => MandrillStatus::NoSlot,
        IdentityError::Record(_) | IdentityError::Input(_) | IdentityError::Token(_) => {
            MandrillStatus::ProtocolError
        }
    }
}

fn push_u32(out: &mut Vec<u8>, n: usize) {
    let v = u32::try_from(n).unwrap_or(u32::MAX);
    out.extend_from_slice(&v.to_le_bytes());
}

fn push_str(out: &mut Vec<u8>, s: &str) {
    push_u32(out, s.len());
    out.extend_from_slice(s.as_bytes());
}

fn take_u32(bytes: &[u8], pos: &mut usize) -> Result<u32, MandrillStatus> {
    let sl = bytes
        .get(*pos..*pos + 4)
        .ok_or(MandrillStatus::Unauthorized)?;
    let arr: [u8; 4] = sl.try_into().map_err(|_| MandrillStatus::Unauthorized)?;
    *pos += 4;
    Ok(u32::from_le_bytes(arr))
}

fn take_str(bytes: &[u8], pos: &mut usize) -> Result<String, MandrillStatus> {
    let len = usize::try_from(take_u32(bytes, pos)?).map_err(|_| MandrillStatus::Unauthorized)?;
    let end = pos.checked_add(len).ok_or(MandrillStatus::Unauthorized)?;
    let sl = bytes.get(*pos..end).ok_or(MandrillStatus::Unauthorized)?;
    *pos = end;
    core::str::from_utf8(sl)
        .map(ToOwned::to_owned)
        .map_err(|_| MandrillStatus::Unauthorized)
}
