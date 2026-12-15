//! Optional D19 `IdentityEndpoints` / `EndpointGroup` mounting seam over untouched
//! `crates/effect_server_identity::endpoints`.
//!
//! - Maps all 10 `EndpointGroup` variants (`Registration`, `Login`, `Recovery`,
//!   `Authenticator`, `Passkeys`, `External`, `Management`, `Logout`, `Refresh`,
//!   `Antiforgery`) to explicit `ENDPOINT_GROUP_*` bitmask flags with strict
//!   capability/policy prerequisite validation.
//! - Derives exact upfront demand purely from untouched `PreparedWorkflowGroup::frame_demand`,
//!   `PreparedWorkflowGroup::frame_demand_with`, `IdentityDefinition::authorization_stage_demand`,
//!   `IdentityDefinition::cookie_stage_demand`, concrete callback `Layout::new::<...>()`, and
//!   `mojo_effect_bridge::allocator` layout calculators (ZERO magic numbers, ZERO silent clamps).
//! - Allocates all D19 `WorkflowGroup` / `IdentityEndpoints` recipe frames strictly inside
//!   consumer's dedicated `MojoAllocatorVTable` (`REGION_ID_ENDPOINTS`), guaranteeing 0-leak
//!   teardown when `IdentityEndpointsHandle` drops after server shutdown.

use crate::abi::{
    CAP_EXTERNAL, CAP_PASSWORD, ENDPOINT_GROUP_ALL, ENDPOINT_GROUP_ANTIFORGERY,
    ENDPOINT_GROUP_AUTHENTICATOR, ENDPOINT_GROUP_EXTERNAL, ENDPOINT_GROUP_LOGIN,
    ENDPOINT_GROUP_LOGOUT, ENDPOINT_GROUP_MANAGEMENT, ENDPOINT_GROUP_PASSKEYS,
    ENDPOINT_GROUP_RECOVERY, ENDPOINT_GROUP_REFRESH, ENDPOINT_GROUP_REGISTRATION,
    IdentityEndpointBudget, IdentityEndpointConfig, IdentityEndpointDemand, IdentityOpOutcome,
    IdentityStatus, LOGIN_OUTCOME_COMPLETED, LOGIN_OUTCOME_PENDING, POL_BEARER, POL_BROWSER_CSRF,
    POL_COOKIES, POL_MFA, POL_PASSKEYS,
};
use crate::asgi_hook::{
    AuthzPolicyStage, PrebuiltShortCircuits, asgi_memory_error, build_authz_stage_for_inner,
};
use crate::backend::MemoryNativeBackend;
use crate::demand::{IDENTITY_CANCEL_LISTENERS, IDENTITY_REQUIRED_ALIGN};
use crate::grants::GrantEntry;
use crate::keyring::BridgeExternalEvidence;
use crate::ops::IdentityResultBuf;
#[cfg(feature = "sqlx-turso")]
use crate::service::SqlxBridgeDefinition;
use crate::service::{
    IdentityBridgeInner, IdentityStatusOrError, MemoryBridgeDefinition,
    authorization_and_cookie_stage_demand,
};
use asgi_server::extension_hooks::{
    AsgiBridgeEnv, AsgiBridgeError, AsgiExtensionHook, AsgiExtensionList, OwnedExtensionEntry,
};
use effect::memory::{
    Bytes, FramePool, MemoryError, MemoryPolicy, MetadataLock, Partition, PreparedMemory, RegionId,
};
use effect::{
    Defect, Effect, EffectConstruction, Exit, NativeContext, effect, effect_drop_guard,
    effect_future, effect_map_error, effect_sync,
};
use effect_server::native::bytes::Bytes as HttpBytes;
use effect_server::native::headers;
use effect_server::native::http;
use effect_server::{
    BodyLimit, BodyStatus, Reply, Request, Router, Server, ServerError, reply, route, router,
};
use effect_server_identity::authority::SelfGrant;
use effect_server_identity::endpoints::{
    EndpointError, EndpointGroup, PreparedWorkflowGroup, WorkflowGroup, WorkflowRoutes,
};
use effect_server_identity::native::identity::axum::RoleClaimAuthorizationPolicy;
use effect_server_identity::native::identity::models::UserId;
#[cfg(feature = "sqlx-turso")]
use effect_server_identity::store::SqlxIdentityStore;
use effect_server_identity::{IdentityOperationDemand, IdentityRecipeDemand, identity_endpoints};
use mojo_effect_bridge::abi::MojoAllocatorVTable;
use mojo_effect_bridge::allocator::{
    VTableDropGuard, align_up, allocation_charge, plan_control_layout_in_mojo, plan_layout_in_mojo,
    prepare_partitioned_segment, regional_from_raw, regional_into_raw, regional_node_layout,
    word_allocation_overhead,
};
use serde::{Deserialize, Serialize};
use std::alloc::Layout;
use std::mem::MaybeUninit;
use std::num::NonZeroUsize;
use std::sync::Arc;
use uuid::Uuid;

/// Partition inside consumer's regional backing dedicated to D19 `IdentityEndpoints` recipe frames.
pub const REGION_ID_ENDPOINTS: RegionId = RegionId::named("identity.endpoints");

/// Ordered mapping between C-ABI `ENDPOINT_GROUP_*` flags and untouched `EndpointGroup` variants.
pub const ALL_ENDPOINT_GROUPS: [(u32, EndpointGroup); 10] = [
    (ENDPOINT_GROUP_REGISTRATION, EndpointGroup::Registration),
    (ENDPOINT_GROUP_LOGIN, EndpointGroup::Login),
    (ENDPOINT_GROUP_RECOVERY, EndpointGroup::Recovery),
    (ENDPOINT_GROUP_AUTHENTICATOR, EndpointGroup::Authenticator),
    (ENDPOINT_GROUP_PASSKEYS, EndpointGroup::Passkeys),
    (ENDPOINT_GROUP_EXTERNAL, EndpointGroup::External),
    (ENDPOINT_GROUP_MANAGEMENT, EndpointGroup::Management),
    (ENDPOINT_GROUP_LOGOUT, EndpointGroup::Logout),
    (ENDPOINT_GROUP_REFRESH, EndpointGroup::Refresh),
    (ENDPOINT_GROUP_ANTIFORGERY, EndpointGroup::Antiforgery),
];

/// Map one untouched `EndpointGroup` to its C-ABI bitmask flag.
#[must_use]
pub const fn endpoint_group_flag(group: EndpointGroup) -> u32 {
    match group {
        EndpointGroup::Registration => ENDPOINT_GROUP_REGISTRATION,
        EndpointGroup::Login => ENDPOINT_GROUP_LOGIN,
        EndpointGroup::Recovery => ENDPOINT_GROUP_RECOVERY,
        EndpointGroup::Authenticator => ENDPOINT_GROUP_AUTHENTICATOR,
        EndpointGroup::Passkeys => ENDPOINT_GROUP_PASSKEYS,
        EndpointGroup::External => ENDPOINT_GROUP_EXTERNAL,
        EndpointGroup::Management => ENDPOINT_GROUP_MANAGEMENT,
        EndpointGroup::Logout => ENDPOINT_GROUP_LOGOUT,
        EndpointGroup::Refresh => ENDPOINT_GROUP_REFRESH,
        EndpointGroup::Antiforgery => ENDPOINT_GROUP_ANTIFORGERY,
    }
}

/// Exact `(unguarded_routes, guarded_routes)` counts mounted for one semantic `EndpointGroup`.
#[must_use]
pub const fn endpoint_group_route_counts(group: EndpointGroup) -> (usize, usize) {
    match group {
        // Single unguarded routes: POST /register, POST /login, POST /authenticator/complete,
        // POST /external/login, POST /refresh, GET /antiforgery
        EndpointGroup::Registration
        | EndpointGroup::Login
        | EndpointGroup::Authenticator
        | EndpointGroup::External
        | EndpointGroup::Refresh
        | EndpointGroup::Antiforgery => (1, 0),
        // Paired unguarded routes: Recovery (/token, /reset), Passkeys (/login/options, /login)
        EndpointGroup::Recovery | EndpointGroup::Passkeys => (2, 0),
        // Single authenticated-guarded routes: GET /account, POST /logout
        EndpointGroup::Management | EndpointGroup::Logout => (0, 1),
    }
}

/// Count `(unguarded_routes, guarded_routes)` across a validated `ENDPOINT_GROUP_*` bitmask.
#[must_use]
pub const fn count_group_routes(enabled_groups: u32) -> (usize, usize) {
    let mut unguarded = 0usize;
    let mut guarded = 0usize;
    if (enabled_groups & ENDPOINT_GROUP_REGISTRATION) != 0 {
        let (u, g) = endpoint_group_route_counts(EndpointGroup::Registration);
        unguarded += u;
        guarded += g;
    }
    if (enabled_groups & ENDPOINT_GROUP_LOGIN) != 0 {
        let (u, g) = endpoint_group_route_counts(EndpointGroup::Login);
        unguarded += u;
        guarded += g;
    }
    if (enabled_groups & ENDPOINT_GROUP_RECOVERY) != 0 {
        let (u, g) = endpoint_group_route_counts(EndpointGroup::Recovery);
        unguarded += u;
        guarded += g;
    }
    if (enabled_groups & ENDPOINT_GROUP_AUTHENTICATOR) != 0 {
        let (u, g) = endpoint_group_route_counts(EndpointGroup::Authenticator);
        unguarded += u;
        guarded += g;
    }
    if (enabled_groups & ENDPOINT_GROUP_PASSKEYS) != 0 {
        let (u, g) = endpoint_group_route_counts(EndpointGroup::Passkeys);
        unguarded += u;
        guarded += g;
    }
    if (enabled_groups & ENDPOINT_GROUP_EXTERNAL) != 0 {
        let (u, g) = endpoint_group_route_counts(EndpointGroup::External);
        unguarded += u;
        guarded += g;
    }
    if (enabled_groups & ENDPOINT_GROUP_MANAGEMENT) != 0 {
        let (u, g) = endpoint_group_route_counts(EndpointGroup::Management);
        unguarded += u;
        guarded += g;
    }
    if (enabled_groups & ENDPOINT_GROUP_LOGOUT) != 0 {
        let (u, g) = endpoint_group_route_counts(EndpointGroup::Logout);
        unguarded += u;
        guarded += g;
    }
    if (enabled_groups & ENDPOINT_GROUP_REFRESH) != 0 {
        let (u, g) = endpoint_group_route_counts(EndpointGroup::Refresh);
        unguarded += u;
        guarded += g;
    }
    if (enabled_groups & ENDPOINT_GROUP_ANTIFORGERY) != 0 {
        let (u, g) = endpoint_group_route_counts(EndpointGroup::Antiforgery);
        unguarded += u;
        guarded += g;
    }
    (unguarded, guarded)
}

/// Validated owned configuration for mounting D19 `IdentityEndpoints`.
#[derive(Clone, Debug)]
pub struct ParsedEndpointConfig {
    pub route_prefix: String,
    pub max_body_bytes: NonZeroUsize,
    pub enabled_groups: u32,
    pub concurrent_requests: NonZeroUsize,
}

impl ParsedEndpointConfig {
    /// Parse and validate `IdentityEndpointConfig` from C-ABI (no silent clamps or defaults).
    ///
    /// # Errors
    /// Returns `IdentityStatus::Invalid` or `IdentityStatus::Configuration` on invalid prefix,
    /// empty/unknown group flags, or zero capacity bounds.
    pub fn from_abi(raw: &IdentityEndpointConfig) -> Result<Self, IdentityStatus> {
        // SAFETY: caller guarantees `route_prefix` is readable during the call.
        let bytes = unsafe { raw.route_prefix.as_bytes() }.ok_or(IdentityStatus::Invalid)?;
        let prefix = core::str::from_utf8(bytes)
            .map(str::to_owned)
            .map_err(|_| IdentityStatus::Invalid)?;
        Self::new(
            prefix,
            raw.max_body_bytes,
            raw.enabled_groups,
            raw.concurrent_requests,
        )
    }

    /// Construct and validate a D19 endpoint-group configuration using untouched
    /// `effect_server::route! { literal: ... }` prefix validation.
    ///
    /// # Errors
    /// Returns `IdentityStatus::Configuration` if `route_prefix` is invalid, `enabled_groups` is
    /// empty or has unrecognized bits, or `max_body_bytes` / `concurrent_requests` is zero.
    pub fn new(
        route_prefix: String,
        max_body_bytes: usize,
        enabled_groups: u32,
        concurrent_requests: u32,
    ) -> Result<Self, IdentityStatus> {
        let prefix_str = route_prefix.as_str();
        if route! { literal: prefix_str }.is_err() {
            return Err(IdentityStatus::Configuration);
        }
        if enabled_groups == 0 || (enabled_groups & !ENDPOINT_GROUP_ALL) != 0 {
            return Err(IdentityStatus::Configuration);
        }
        let max_body_bytes =
            NonZeroUsize::new(max_body_bytes).ok_or(IdentityStatus::Configuration)?;
        let concurrent = usize::try_from(concurrent_requests)
            .ok()
            .and_then(NonZeroUsize::new)
            .ok_or(IdentityStatus::Configuration)?;
        Ok(Self {
            route_prefix,
            max_body_bytes,
            enabled_groups,
            concurrent_requests: concurrent,
        })
    }
}

/// Validate that `enabled_groups` only requests groups whose capabilities/policies are enabled
/// on the target `IdentityBridgeHandle` (no silent fallback or disabled-feature mounting).
///
/// # Errors
/// Returns `IdentityStatus::MissingCapability` or `IdentityStatus::MissingPolicy`.
pub const fn validate_group_prerequisites(
    enabled_groups: u32,
    enabled_policies: u32,
    enabled_capabilities: u32,
) -> Result<(), IdentityStatus> {
    if (enabled_groups
        & (ENDPOINT_GROUP_REGISTRATION | ENDPOINT_GROUP_LOGIN | ENDPOINT_GROUP_RECOVERY))
        != 0
        && (enabled_capabilities & CAP_PASSWORD) == 0
    {
        return Err(IdentityStatus::MissingCapability);
    }
    if (enabled_groups & ENDPOINT_GROUP_AUTHENTICATOR) != 0 && (enabled_policies & POL_MFA) == 0 {
        return Err(IdentityStatus::MissingPolicy);
    }
    if (enabled_groups & ENDPOINT_GROUP_PASSKEYS) != 0 && (enabled_policies & POL_PASSKEYS) == 0 {
        return Err(IdentityStatus::MissingPolicy);
    }
    if (enabled_groups & ENDPOINT_GROUP_EXTERNAL) != 0 && (enabled_capabilities & CAP_EXTERNAL) == 0
    {
        return Err(IdentityStatus::MissingCapability);
    }
    if (enabled_groups & ENDPOINT_GROUP_LOGOUT) != 0
        && (enabled_policies & (POL_COOKIES | POL_BEARER)) == 0
    {
        return Err(IdentityStatus::MissingPolicy);
    }
    if (enabled_groups & ENDPOINT_GROUP_REFRESH) != 0 && (enabled_policies & POL_BEARER) == 0 {
        return Err(IdentityStatus::MissingPolicy);
    }
    if (enabled_groups & ENDPOINT_GROUP_ANTIFORGERY) != 0
        && (enabled_policies & POL_BROWSER_CSRF) == 0
    {
        return Err(IdentityStatus::MissingPolicy);
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// Uniform D19 WorkflowGroup Input / Output & State
// ---------------------------------------------------------------------------

/// Uniform decoded request input passed from `WorkflowGroup::input` to `WorkflowGroup::workflow`.
struct EndpointInputPayload {
    headers: http::HeaderMap,
    body: HttpBytes,
    actor: Option<SelfGrant>,
}

/// Uniform rendered HTTP JSON output passed from `WorkflowGroup::workflow` to `WorkflowGroup::render`.
struct EndpointReplyPayload {
    status: http::StatusCode,
    json_body: HttpBytes,
    set_cookie: Option<http::HeaderValue>,
}

/// Concrete D19 route operation dispatched by the uniform `WorkflowGroup` callback.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum MountedRouteOp {
    Register,
    Login,
    RecoveryToken,
    RecoverPassword,
    AuthenticatorComplete,
    PasskeyLoginOptions,
    PasskeyLogin,
    ExternalLogin,
    Account,
    Logout,
    Refresh,
    Antiforgery,
}

/// Shared state retained by `IdentityEndpoints<MountedIdentityState, AsgiBridgeError, AsgiBridgeEnv>`.
#[derive(Clone)]
struct MountedIdentityState {
    inner: Arc<IdentityBridgeInner>,
    short_circuits: Arc<PrebuiltShortCircuits>,
    authz_stage: AuthzPolicyStage,
}

// ---------------------------------------------------------------------------
// JSON Request / Response DTOs (serde_json, ZERO hand-concatenated JSON)
// ---------------------------------------------------------------------------

#[derive(Deserialize)]
struct RegisterReq {
    username: String,
    password: String,
}

#[derive(Deserialize)]
struct LoginReq {
    username: String,
    password: String,
    #[serde(default)]
    persistent: bool,
    #[serde(default = "default_true")]
    lockout_on_failure: bool,
    #[serde(default)]
    mode: Option<String>,
}

const fn default_true() -> bool {
    true
}

#[derive(Deserialize)]
struct RecoveryTokenReq {
    user_id: String,
}

#[derive(Deserialize)]
struct RecoverPasswordReq {
    user_id: String,
    token: String,
    new_password: String,
}

#[derive(Deserialize)]
struct AuthenticatorCompleteReq {
    code: String,
    #[serde(default)]
    persistent: bool,
    #[serde(default)]
    recovery: bool,
}

#[derive(Deserialize)]
struct PasskeyOptionsReq {
    #[serde(default)]
    origin: Option<String>,
}

#[derive(Deserialize)]
struct PasskeyLoginReq {
    response_json: String,
}

#[derive(Deserialize)]
struct ExternalLoginReq {
    provider: String,
    provider_key: String,
    #[serde(default)]
    display_name: String,
    proof_secret: String,
    #[serde(default)]
    persistent: bool,
}

#[derive(Deserialize)]
struct RefreshReq {
    refresh_token: String,
}

#[derive(Serialize)]
struct RegisterResp {
    user_id: String,
    username: String,
}

#[derive(Serialize)]
struct LoginCompletedResp {
    status: &'static str,
    user_id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    access_token: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    refresh_token: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    expires_in: Option<u64>,
}

#[derive(Serialize)]
struct StatusResp {
    status: &'static str,
}

#[derive(Serialize)]
struct TokenResp {
    token: String,
}

#[derive(Serialize)]
struct AccountResp {
    user_id: String,
    username: String,
    email: String,
    two_factor_enabled: bool,
}

#[derive(Serialize)]
struct BearerResp {
    access_token: String,
    refresh_token: String,
    expires_in: u64,
}

#[derive(Serialize)]
struct ErrorResp<'a> {
    error: &'a str,
    status: u16,
}

// ---------------------------------------------------------------------------
// Result Extraction & Grant Cleanup Helpers
// ---------------------------------------------------------------------------

struct ScopedGrantReleaser {
    inner: Arc<IdentityBridgeInner>,
    grant_id: u64,
}

#[expect(
    clippy::needless_pass_by_value,
    reason = "effect_drop_guard! cleanup fn pointer requires by-value ScopedGrantReleaser"
)]
fn release_scoped_grant(guard: ScopedGrantReleaser) {
    if guard.grant_id != 0 {
        let _ = guard.inner.grants.release(guard.grant_id);
    }
}

/// Take ownership of `outcome.result_handle` into a stack-owned `Option<IdentityResultBuf>`
/// (automatically zeroizing & freeing back into `REGION_ID_META` on drop).
fn take_result_buf(outcome: &mut IdentityOpOutcome) -> Option<IdentityResultBuf> {
    let raw = core::mem::replace(&mut outcome.result_handle, core::ptr::null_mut());
    if raw.is_null() {
        return None;
    }
    // SAFETY: `raw` is a uniquely owned regional `IdentityResultBuf` produced by `run_identity_effect`.
    unsafe { regional_from_raw::<IdentityResultBuf>(raw) }
}

fn read_buf_utf8(buf: Option<&IdentityResultBuf>, idx: usize) -> String {
    let Some(buf) = buf else {
        return String::new();
    };
    let slice = buf.field_slice(idx);
    // SAFETY: `buf` is alive and immutable for the duration of this borrow.
    let Some(bytes) = (unsafe { slice.as_bytes() }) else {
        return String::new();
    };
    String::from_utf8_lossy(bytes).into_owned()
}

fn json_reply(
    status: http::StatusCode,
    value: &impl Serialize,
    set_cookie: Option<http::HeaderValue>,
) -> EndpointReplyPayload {
    let encoded = serde_json::to_vec(value).unwrap_or_else(|_| b"{}".to_vec());
    EndpointReplyPayload {
        status,
        json_body: HttpBytes::from(encoded),
        set_cookie,
    }
}

fn error_json_reply(status: http::StatusCode, label: &'static str) -> EndpointReplyPayload {
    json_reply(
        status,
        &ErrorResp {
            error: label,
            status: status.as_u16(),
        },
        None,
    )
}

fn outcome_error_reply(outcome: &IdentityOpOutcome) -> EndpointReplyPayload {
    let status = http::StatusCode::from_u16(outcome.http_status)
        .unwrap_or(http::StatusCode::INTERNAL_SERVER_ERROR);
    let label = match status {
        http::StatusCode::BAD_REQUEST => "bad_request",
        http::StatusCode::UNAUTHORIZED => "unauthorized",
        http::StatusCode::FORBIDDEN => "forbidden",
        http::StatusCode::CONFLICT => "conflict",
        http::StatusCode::PAYLOAD_TOO_LARGE => "payload_too_large",
        http::StatusCode::NOT_IMPLEMENTED => "not_implemented",
        http::StatusCode::SERVICE_UNAVAILABLE => "service_unavailable",
        _ => "identity_error",
    };
    error_json_reply(status, label)
}

fn parse_json_body<T: for<'de> Deserialize<'de>>(
    bytes: &HttpBytes,
) -> Result<T, EndpointReplyPayload> {
    serde_json::from_slice::<T>(bytes.as_ref())
        .map_err(|_| error_json_reply(http::StatusCode::BAD_REQUEST, "invalid_json"))
}

fn parse_user_id_str(raw: &str) -> Result<UserId, EndpointReplyPayload> {
    let parsed = Uuid::parse_str(raw.trim())
        .map_err(|_| error_json_reply(http::StatusCode::BAD_REQUEST, "invalid_user_id"))?;
    UserId::parse(parsed.to_string())
        .map_err(|_| error_json_reply(http::StatusCode::BAD_REQUEST, "invalid_user_id"))
}

async fn finish_completed_login(
    inner: &Arc<IdentityBridgeInner>,
    completed_grant_id: u64,
    user_id_bytes: [u8; 16],
    mode: Option<&str>,
) -> EndpointReplyPayload {
    let _completed_guard = effect_drop_guard! {
        value: ScopedGrantReleaser {
            inner: Arc::clone(inner),
            grant_id: completed_grant_id,
        },
        cleanup: release_scoped_grant as fn(ScopedGrantReleaser),
    };
    let uid = Uuid::from_bytes(user_id_bytes).to_string();
    let policies = inner.config.enabled_policies;
    let want_bearer = match mode {
        Some("bearer") => true,
        Some("cookie") => false,
        Some(_) => {
            return error_json_reply(http::StatusCode::BAD_REQUEST, "invalid_login_mode");
        }
        None => (policies & POL_COOKIES) == 0 && (policies & POL_BEARER) != 0,
    };

    if want_bearer && (policies & POL_BEARER) != 0 {
        let mut bearer_out = inner
            .run_identity_effect(inner.effect_sign_in_bearer(completed_grant_id))
            .await;
        let _self_guard = effect_drop_guard! {
            value: ScopedGrantReleaser {
                inner: Arc::clone(inner),
                grant_id: bearer_out.primary_grant_id,
            },
            cleanup: release_scoped_grant as fn(ScopedGrantReleaser),
        };
        let buf = take_result_buf(&mut bearer_out);
        if bearer_out.status != IdentityStatus::Ok.as_i32() {
            return outcome_error_reply(&bearer_out);
        }
        return json_reply(
            http::StatusCode::OK,
            &LoginCompletedResp {
                status: "completed",
                user_id: uid,
                access_token: Some(read_buf_utf8(buf.as_ref(), 0)),
                refresh_token: Some(read_buf_utf8(buf.as_ref(), 1)),
                expires_in: Some(bearer_out.aux_u64),
            },
            None,
        );
    }

    if (policies & POL_COOKIES) != 0 {
        let mut cookie_out = inner
            .run_identity_effect(inner.effect_sign_in_cookie(completed_grant_id))
            .await;
        let _self_guard = effect_drop_guard! {
            value: ScopedGrantReleaser {
                inner: Arc::clone(inner),
                grant_id: cookie_out.primary_grant_id,
            },
            cleanup: release_scoped_grant as fn(ScopedGrantReleaser),
        };
        let buf = take_result_buf(&mut cookie_out);
        if cookie_out.status != IdentityStatus::Ok.as_i32() {
            return outcome_error_reply(&cookie_out);
        }
        let cookie_hdr = http::HeaderValue::from_str(&read_buf_utf8(buf.as_ref(), 0)).ok();
        return json_reply(
            http::StatusCode::OK,
            &LoginCompletedResp {
                status: "completed",
                user_id: uid,
                access_token: None,
                refresh_token: None,
                expires_in: None,
            },
            cookie_hdr,
        );
    }

    json_reply(
        http::StatusCode::OK,
        &LoginCompletedResp {
            status: "completed",
            user_id: uid,
            access_token: None,
            refresh_token: None,
            expires_in: None,
        },
        None,
    )
}

async fn execute_register(
    inner: &Arc<IdentityBridgeInner>,
    body: &HttpBytes,
) -> EndpointReplyPayload {
    let req: RegisterReq = match parse_json_body(body) {
        Ok(r) => r,
        Err(resp) => return resp,
    };
    let mut out = inner
        .run_identity_effect(inner.effect_register(req.username, req.password))
        .await;
    let buf = take_result_buf(&mut out);
    if out.status != IdentityStatus::Ok.as_i32() {
        return outcome_error_reply(&out);
    }
    let uid = Uuid::from_bytes(out.user_id).to_string();
    json_reply(
        http::StatusCode::CREATED,
        &RegisterResp {
            user_id: uid,
            username: read_buf_utf8(buf.as_ref(), 0),
        },
        None,
    )
}

async fn execute_login(
    inner: &Arc<IdentityBridgeInner>,
    input: EndpointInputPayload,
) -> EndpointReplyPayload {
    let req: LoginReq = match parse_json_body(&input.body) {
        Ok(r) => r,
        Err(resp) => return resp,
    };
    let mut out = inner
        .run_identity_effect(inner.effect_login(
            req.username,
            req.password,
            req.persistent,
            req.lockout_on_failure,
        ))
        .await;
    let _buf = take_result_buf(&mut out);
    if out.status != IdentityStatus::Ok.as_i32() {
        return outcome_error_reply(&out);
    }
    if out.outcome_kind == LOGIN_OUTCOME_COMPLETED {
        return finish_completed_login(
            inner,
            out.primary_grant_id,
            out.user_id,
            req.mode.as_deref(),
        )
        .await;
    }
    if out.outcome_kind == LOGIN_OUTCOME_PENDING {
        let pending_id = out.primary_grant_id;
        let _pending_guard = effect_drop_guard! {
            value: ScopedGrantReleaser {
                inner: Arc::clone(inner),
                grant_id: pending_id,
            },
            cleanup: release_scoped_grant as fn(ScopedGrantReleaser),
        };
        if (inner.config.enabled_policies & POL_BROWSER_CSRF) != 0 {
            let mut retained = inner
                .run_identity_effect(inner.effect_retain_pending_browser(pending_id, input.headers))
                .await;
            let buf = take_result_buf(&mut retained);
            let cookie = if retained.status == IdentityStatus::Ok.as_i32() {
                http::HeaderValue::from_str(&read_buf_utf8(buf.as_ref(), 0)).ok()
            } else {
                None
            };
            return json_reply(
                http::StatusCode::ACCEPTED,
                &StatusResp { status: "pending" },
                cookie,
            );
        }
        return json_reply(
            http::StatusCode::ACCEPTED,
            &StatusResp { status: "pending" },
            None,
        );
    }
    error_json_reply(http::StatusCode::UNAUTHORIZED, "invalid_credentials")
}

async fn execute_recovery_token(
    inner: &Arc<IdentityBridgeInner>,
    body: &HttpBytes,
) -> EndpointReplyPayload {
    let req: RecoveryTokenReq = match parse_json_body(body) {
        Ok(r) => r,
        Err(resp) => return resp,
    };
    let uid = match parse_user_id_str(&req.user_id) {
        Ok(u) => u,
        Err(resp) => return resp,
    };
    let mut out = inner
        .run_identity_effect(inner.effect_password_recovery_token(uid))
        .await;
    let buf = take_result_buf(&mut out);
    if out.status != IdentityStatus::Ok.as_i32() {
        return outcome_error_reply(&out);
    }
    json_reply(
        http::StatusCode::OK,
        &TokenResp {
            token: read_buf_utf8(buf.as_ref(), 0),
        },
        None,
    )
}

async fn execute_recover_password(
    inner: &Arc<IdentityBridgeInner>,
    body: &HttpBytes,
) -> EndpointReplyPayload {
    let req: RecoverPasswordReq = match parse_json_body(body) {
        Ok(r) => r,
        Err(resp) => return resp,
    };
    let uid = match parse_user_id_str(&req.user_id) {
        Ok(u) => u,
        Err(resp) => return resp,
    };
    let mut out = inner
        .run_identity_effect(inner.effect_recover_password(uid, req.token, req.new_password))
        .await;
    let _buf = take_result_buf(&mut out);
    if out.status != IdentityStatus::Ok.as_i32() {
        return outcome_error_reply(&out);
    }
    json_reply(
        http::StatusCode::OK,
        &StatusResp {
            status: "recovered",
        },
        None,
    )
}

async fn execute_authenticator_complete(
    inner: &Arc<IdentityBridgeInner>,
    input: EndpointInputPayload,
) -> EndpointReplyPayload {
    let req: AuthenticatorCompleteReq = match parse_json_body(&input.body) {
        Ok(r) => r,
        Err(resp) => return resp,
    };
    let mut resumed = inner
        .run_identity_effect(inner.effect_resume_pending_browser(input.headers))
        .await;
    let _buf = take_result_buf(&mut resumed);
    if resumed.status != IdentityStatus::Ok.as_i32() || resumed.primary_grant_id == 0 {
        return error_json_reply(http::StatusCode::UNAUTHORIZED, "missing_pending_login");
    }
    let pending_id = resumed.primary_grant_id;
    let _pending_guard = effect_drop_guard! {
        value: ScopedGrantReleaser {
            inner: Arc::clone(inner),
            grant_id: pending_id,
        },
        cleanup: release_scoped_grant as fn(ScopedGrantReleaser),
    };
    let mut completed = if req.recovery {
        inner
            .run_identity_effect(inner.effect_complete_recovery_code(
                pending_id,
                req.code,
                req.persistent,
            ))
            .await
    } else {
        inner
            .run_identity_effect(inner.effect_complete_authenticator(
                pending_id,
                req.code,
                req.persistent,
            ))
            .await
    };
    let _buf2 = take_result_buf(&mut completed);
    if completed.status != IdentityStatus::Ok.as_i32()
        || completed.outcome_kind != LOGIN_OUTCOME_COMPLETED
    {
        return outcome_error_reply(&completed);
    }
    finish_completed_login(inner, completed.primary_grant_id, completed.user_id, None).await
}

async fn execute_passkey_options(
    inner: &Arc<IdentityBridgeInner>,
    body: &HttpBytes,
) -> EndpointReplyPayload {
    let origin = if body.is_empty() {
        None
    } else {
        match parse_json_body::<PasskeyOptionsReq>(body) {
            Ok(req) => req.origin,
            Err(resp) => return resp,
        }
    };
    let mut out = inner
        .run_identity_effect(inner.effect_passkey_login_options(origin))
        .await;
    let buf = take_result_buf(&mut out);
    if out.status != IdentityStatus::Ok.as_i32() {
        return outcome_error_reply(&out);
    }
    let raw_json = read_buf_utf8(buf.as_ref(), 0);
    EndpointReplyPayload {
        status: http::StatusCode::OK,
        json_body: HttpBytes::from(raw_json.into_bytes()),
        set_cookie: None,
    }
}

async fn execute_passkey_login(
    inner: &Arc<IdentityBridgeInner>,
    body: &HttpBytes,
) -> EndpointReplyPayload {
    let req: PasskeyLoginReq = match parse_json_body(body) {
        Ok(r) => r,
        Err(resp) => return resp,
    };
    let mut out = inner
        .run_identity_effect(inner.effect_passkey_login(req.response_json))
        .await;
    let _buf = take_result_buf(&mut out);
    if out.status != IdentityStatus::Ok.as_i32() || out.outcome_kind != LOGIN_OUTCOME_COMPLETED {
        return outcome_error_reply(&out);
    }
    finish_completed_login(inner, out.primary_grant_id, out.user_id, None).await
}

async fn execute_external_login(
    inner: &Arc<IdentityBridgeInner>,
    body: &HttpBytes,
) -> EndpointReplyPayload {
    let req: ExternalLoginReq = match parse_json_body(body) {
        Ok(r) => r,
        Err(resp) => return resp,
    };
    let evidence = BridgeExternalEvidence {
        provider: req.provider,
        provider_key: req.provider_key,
        display_name: req.display_name,
        proof_secret: req.proof_secret,
    };
    let mut verified = inner
        .run_identity_effect(inner.effect_verify_external(evidence))
        .await;
    let _buf = take_result_buf(&mut verified);
    if verified.status != IdentityStatus::Ok.as_i32() || verified.primary_grant_id == 0 {
        return outcome_error_reply(&verified);
    }
    let ext_grant_id = verified.primary_grant_id;
    let _ext_guard = effect_drop_guard! {
        value: ScopedGrantReleaser {
            inner: Arc::clone(inner),
            grant_id: ext_grant_id,
        },
        cleanup: release_scoped_grant as fn(ScopedGrantReleaser),
    };
    let mut login = inner
        .run_identity_effect(inner.effect_external_login(ext_grant_id, req.persistent))
        .await;
    let _buf2 = take_result_buf(&mut login);
    if login.status != IdentityStatus::Ok.as_i32() || login.outcome_kind != LOGIN_OUTCOME_COMPLETED
    {
        return outcome_error_reply(&login);
    }
    finish_completed_login(inner, login.primary_grant_id, login.user_id, None).await
}

async fn execute_account(
    inner: &Arc<IdentityBridgeInner>,
    input: EndpointInputPayload,
) -> EndpointReplyPayload {
    let Some(actor) = input.actor else {
        return error_json_reply(http::StatusCode::UNAUTHORIZED, "unauthorized");
    };
    let Ok(grant_id) = inner.grants.try_insert(GrantEntry::SelfGrant(actor)) else {
        return error_json_reply(http::StatusCode::SERVICE_UNAVAILABLE, "grant_capacity");
    };
    let _grant_guard = effect_drop_guard! {
        value: ScopedGrantReleaser {
            inner: Arc::clone(inner),
            grant_id,
        },
        cleanup: release_scoped_grant as fn(ScopedGrantReleaser),
    };
    let mut out = inner
        .run_identity_effect(inner.effect_account(grant_id))
        .await;
    let buf = take_result_buf(&mut out);
    if out.status != IdentityStatus::Ok.as_i32() {
        return outcome_error_reply(&out);
    }
    json_reply(
        http::StatusCode::OK,
        &AccountResp {
            user_id: Uuid::from_bytes(out.user_id).to_string(),
            username: read_buf_utf8(buf.as_ref(), 0),
            email: read_buf_utf8(buf.as_ref(), 1),
            two_factor_enabled: out.bool_val != 0,
        },
        None,
    )
}

async fn execute_logout(
    inner: &Arc<IdentityBridgeInner>,
    input: EndpointInputPayload,
) -> EndpointReplyPayload {
    let Some(actor) = input.actor else {
        return error_json_reply(http::StatusCode::UNAUTHORIZED, "unauthorized");
    };
    let Ok(grant_id) = inner.grants.try_insert(GrantEntry::SelfGrant(actor)) else {
        return error_json_reply(http::StatusCode::SERVICE_UNAVAILABLE, "grant_capacity");
    };
    let _grant_guard = effect_drop_guard! {
        value: ScopedGrantReleaser {
            inner: Arc::clone(inner),
            grant_id,
        },
        cleanup: release_scoped_grant as fn(ScopedGrantReleaser),
    };
    let policies = inner.config.enabled_policies;
    let mut set_cookie = None;
    if (policies & POL_COOKIES) != 0 {
        let mut out = inner
            .run_identity_effect(inner.effect_logout_cookie(grant_id, input.headers))
            .await;
        let buf = take_result_buf(&mut out);
        if out.status != IdentityStatus::Ok.as_i32() {
            return outcome_error_reply(&out);
        }
        let cookie_str = read_buf_utf8(buf.as_ref(), 0);
        if !cookie_str.is_empty() {
            set_cookie = http::HeaderValue::from_str(&cookie_str).ok();
        }
    }
    if (policies & POL_BEARER) != 0 {
        let mut out = inner
            .run_identity_effect(inner.effect_logout_bearer(grant_id))
            .await;
        let _buf = take_result_buf(&mut out);
        if out.status != IdentityStatus::Ok.as_i32() {
            return outcome_error_reply(&out);
        }
    }
    json_reply(
        http::StatusCode::OK,
        &StatusResp {
            status: "signed_out",
        },
        set_cookie,
    )
}

async fn execute_refresh(
    inner: &Arc<IdentityBridgeInner>,
    body: &HttpBytes,
) -> EndpointReplyPayload {
    let req: RefreshReq = match parse_json_body(body) {
        Ok(r) => r,
        Err(resp) => return resp,
    };
    let mut out = inner
        .run_identity_effect(inner.effect_refresh_bearer(req.refresh_token))
        .await;
    let _self_guard = effect_drop_guard! {
        value: ScopedGrantReleaser {
            inner: Arc::clone(inner),
            grant_id: out.primary_grant_id,
        },
        cleanup: release_scoped_grant as fn(ScopedGrantReleaser),
    };
    let buf = take_result_buf(&mut out);
    if out.status != IdentityStatus::Ok.as_i32() {
        return outcome_error_reply(&out);
    }
    json_reply(
        http::StatusCode::OK,
        &BearerResp {
            access_token: read_buf_utf8(buf.as_ref(), 0),
            refresh_token: read_buf_utf8(buf.as_ref(), 1),
            expires_in: out.aux_u64,
        },
        None,
    )
}

async fn execute_antiforgery(
    inner: &Arc<IdentityBridgeInner>,
    input: EndpointInputPayload,
) -> EndpointReplyPayload {
    let mut out = inner
        .run_identity_effect(inner.effect_issue_antiforgery(input.headers))
        .await;
    let buf = take_result_buf(&mut out);
    if out.status != IdentityStatus::Ok.as_i32() {
        return outcome_error_reply(&out);
    }
    let token = read_buf_utf8(buf.as_ref(), 0);
    let cookie_str = read_buf_utf8(buf.as_ref(), 1);
    let set_cookie = if cookie_str.is_empty() {
        None
    } else {
        http::HeaderValue::from_str(&cookie_str).ok()
    };
    json_reply(http::StatusCode::OK, &TokenResp { token }, set_cookie)
}

async fn dispatch_route_op(
    inner: Arc<IdentityBridgeInner>,
    op: MountedRouteOp,
    input: EndpointInputPayload,
) -> EndpointReplyPayload {
    match op {
        MountedRouteOp::Register => execute_register(&inner, &input.body).await,
        MountedRouteOp::Login => execute_login(&inner, input).await,
        MountedRouteOp::RecoveryToken => execute_recovery_token(&inner, &input.body).await,
        MountedRouteOp::RecoverPassword => execute_recover_password(&inner, &input.body).await,
        MountedRouteOp::AuthenticatorComplete => {
            execute_authenticator_complete(&inner, input).await
        }
        MountedRouteOp::PasskeyLoginOptions => execute_passkey_options(&inner, &input.body).await,
        MountedRouteOp::PasskeyLogin => execute_passkey_login(&inner, &input.body).await,
        MountedRouteOp::ExternalLogin => execute_external_login(&inner, &input.body).await,
        MountedRouteOp::Account => execute_account(&inner, input).await,
        MountedRouteOp::Logout => execute_logout(&inner, input).await,
        MountedRouteOp::Refresh => execute_refresh(&inner, &input.body).await,
        MountedRouteOp::Antiforgery => execute_antiforgery(&inner, input).await,
    }
}

#[expect(
    clippy::needless_pass_by_value,
    reason = "effect_drop_guard! cleanup fn pointer requires by-value AbortHandle"
)]
fn abort_endpoint_task(handle: tokio::task::AbortHandle) {
    handle.abort();
}

// ---------------------------------------------------------------------------
// Concrete Reusable WorkflowGroup Callback Factories (Exact Layout Witnesses)
// ---------------------------------------------------------------------------

fn make_input_cb(
    storage: EffectConstruction<AsgiBridgeEnv, AsgiBridgeError>,
    limit: BodyLimit,
    reads_body: bool,
) -> impl Fn(Request) -> Effect<EndpointInputPayload, AsgiBridgeError, AsgiBridgeEnv>
+ Send
+ Sync
+ 'static {
    move |request: Request| {
        let headers = request.headers().clone();
        let actor = request.with_extensions(|ext| ext.get::<SelfGrant>().cloned());
        if !reads_body {
            let payload = EndpointInputPayload {
                headers,
                body: HttpBytes::new(),
                actor,
            };
            return effect_sync! {
                once;
                storage: &storage,
                body: move || payload,
            };
        }
        let pending = MetadataLock::new(Some((request, headers, actor)));
        effect_future! {
            exit_with_context;
            storage: &storage,
            body: move |_env: Arc<AsgiBridgeEnv>, _ctx: NativeContext| {
                let taken = pending.with(Option::take);
                async move {
                    let Some((request, headers, actor)) = taken else {
                        return Exit::Die(Defect::from(effect::LibraryDefect::FutureFactoryConsumed));
                    };
                    match request.read_bytes(limit).await {
                        Ok(body) => Exit::Success(EndpointInputPayload {
                            headers,
                            body,
                            actor,
                        }),
                        Err(err) => Exit::Fail(AsgiBridgeError::Server(err)),
                    }
                }
            },
        }
    }
}

fn make_workflow_cb(
    storage: EffectConstruction<AsgiBridgeEnv, AsgiBridgeError>,
    op: MountedRouteOp,
) -> impl Fn(
    Arc<MountedIdentityState>,
    EndpointInputPayload,
) -> Effect<EndpointReplyPayload, AsgiBridgeError, AsgiBridgeEnv>
+ Send
+ Sync
+ 'static {
    move |state: Arc<MountedIdentityState>, input: EndpointInputPayload| {
        let pending = MetadataLock::new(Some((Arc::clone(&state.inner), input)));
        effect_future! {
            exit_with_context;
            storage: &storage,
            body: move |_env: Arc<AsgiBridgeEnv>, _ctx: NativeContext| {
                let taken = pending.with(Option::take);
                async move {
                    let Some((inner, input)) = taken else {
                        return Exit::Die(Defect::from(effect::LibraryDefect::FutureFactoryConsumed));
                    };
                    let join = inner
                        .tokio
                        .runtime
                        .spawn(dispatch_route_op(Arc::clone(&inner), op, input));
                    let _abort_guard = effect_drop_guard! {
                        value: join.abort_handle(),
                        cleanup: abort_endpoint_task as fn(tokio::task::AbortHandle),
                    };
                    join.await.map_or_else(
                        |_| {
                            Exit::Fail(AsgiBridgeError::Bridge(
                                "identity endpoint task cancelled",
                            ))
                        },
                        Exit::Success,
                    )
                }
            },
        }
    }
}

fn make_render_cb(
    storage: EffectConstruction<AsgiBridgeEnv, AsgiBridgeError>,
) -> impl Fn(
    EndpointReplyPayload,
) -> Effect<Reply<AsgiBridgeError, AsgiBridgeEnv>, AsgiBridgeError, AsgiBridgeEnv>
+ Send
+ Sync
+ 'static {
    move |output: EndpointReplyPayload| {
        effect_sync! {
            once;
            storage: &storage,
            body: move || {
                match (BodyStatus::new(output.status), output.set_cookie) {
                    (Ok(status), Some(cookie)) => reply! {
                        status(status);
                        cache_control(headers::CacheControl::new().with_no_store());
                        append_header(http::header::SET_COOKIE, cookie);
                        bytes(
                            output.json_body,
                            http::HeaderValue::from_static("application/json; charset=utf-8"),
                        );
                    },
                    (Ok(status), None) => reply! {
                        status(status);
                        cache_control(headers::CacheControl::new().with_no_store());
                        bytes(
                            output.json_body,
                            http::HeaderValue::from_static("application/json; charset=utf-8"),
                        );
                    },
                    (Err(_), Some(cookie)) => reply! {
                        cache_control(headers::CacheControl::new().with_no_store());
                        append_header(http::header::SET_COOKIE, cookie);
                        bytes(
                            output.json_body,
                            http::HeaderValue::from_static("application/json; charset=utf-8"),
                        );
                    },
                    (Err(_), None) => reply! {
                        cache_control(headers::CacheControl::new().with_no_store());
                        bytes(
                            output.json_body,
                            http::HeaderValue::from_static("application/json; charset=utf-8"),
                        );
                    },
                }
            },
        }
    }
}

fn make_authenticated_guard_cb()
-> impl Fn(Arc<MountedIdentityState>, Request) -> Effect<(), AsgiBridgeError, AsgiBridgeEnv>
+ Send
+ Sync
+ 'static {
    |state: Arc<MountedIdentityState>, request: Request| {
        let sc = Arc::clone(&state.short_circuits);
        let stage_eff = (state.authz_stage)(
            request,
            RoleClaimAuthorizationPolicy::require_authenticated_user(),
        );
        effect_map_error! {
            program: stage_eff,
            map |err| { sc.map_identity_error(false, &err) },
        }
    }
}

fn build_one_workflow_group(
    storage: &EffectConstruction<AsgiBridgeEnv, AsgiBridgeError>,
    method: http::Method,
    path: &str,
    limit: BodyLimit,
    reads_body: bool,
    op: MountedRouteOp,
    require_authenticated: bool,
) -> Result<
    WorkflowGroup<
        MountedIdentityState,
        EndpointInputPayload,
        EndpointReplyPayload,
        AsgiBridgeError,
        AsgiBridgeEnv,
    >,
    EndpointError,
> {
    let input_storage = storage.try_clone()?;
    let workflow_storage = storage.try_clone()?;
    let render_storage = storage.try_clone()?;
    let group = WorkflowGroup::new(
        storage,
        method,
        path.to_owned(),
        make_input_cb(input_storage, limit, reads_body),
        make_workflow_cb(workflow_storage, op),
        make_render_cb(render_storage),
    )?;
    if require_authenticated {
        group.with_guard(storage, make_authenticated_guard_cb())
    } else {
        Ok(group)
    }
}

// ---------------------------------------------------------------------------
// Exact Upfront Demand Calculation via `PreparedWorkflowGroup::frame_demand`
// ---------------------------------------------------------------------------

fn combine_layouts(layouts: &[Layout]) -> Result<Layout, MemoryError> {
    let mut size = 0usize;
    let mut align = 1usize;
    for l in layouts {
        if l.size() > size {
            size = l.size();
        }
        if l.align() > align {
            align = l.align();
        }
    }
    Layout::from_size_align(size, align)
        .map(|l| l.pad_to_align())
        .map_err(|_| MemoryError::InvalidLayout)
}

/// Exact compiler-derived callback and bind-closure `Layout` envelope for our concrete
/// `WorkflowGroup<MountedIdentityState, EndpointInputPayload, EndpointReplyPayload, AsgiBridgeError, AsgiBridgeEnv>`.
const fn workflow_group_callback_layouts() -> [Layout; 11] {
    type ErasedCb = (
        effect::memory::ErasedSharedFrame,
        fn(&effect::memory::ErasedSharedFrame, ()) -> Result<(), MemoryError>,
    );
    type EStorage = EffectConstruction<AsgiBridgeEnv, AsgiBridgeError>;
    type ErrMap = fn(MemoryError) -> AsgiBridgeError;

    // 1..4: Concrete captured callback closure layouts (`make_input_cb`, `make_workflow_cb`,
    // `make_render_cb`, `make_authenticated_guard_cb`).
    let input_cb_layout = Layout::new::<(EStorage, BodyLimit, bool)>();
    let workflow_cb_layout = Layout::new::<(EStorage, MountedRouteOp)>();
    let render_cb_layout = Layout::new::<(EStorage,)>();
    let guard_cb_layout = Layout::new::<()>();

    // 5..7: Exact `WorkflowGroup::build` / `run_workflow_after_guard` `bind` recipe frame layouts.
    let outer_bind_layout = Layout::new::<(
        Effect<Result<Request, MemoryError>, AsgiBridgeError, AsgiBridgeEnv>,
        (
            EStorage,
            (ErasedCb, ErasedCb, ErasedCb, Option<ErasedCb>),
            Arc<MountedIdentityState>,
        ),
        ErrMap,
    )>();
    let guard_bind_layout = Layout::new::<(
        Effect<(), AsgiBridgeError, AsgiBridgeEnv>,
        (
            EStorage,
            MetadataLock<
                Option<(
                    Arc<MountedIdentityState>,
                    Request,
                    ErasedCb,
                    ErasedCb,
                    ErasedCb,
                )>,
            >,
        ),
        ErrMap,
    )>();
    let decode_bind_layout = Layout::new::<(
        Effect<EndpointInputPayload, AsgiBridgeError, AsgiBridgeEnv>,
        (
            EStorage,
            MetadataLock<Option<(Arc<MountedIdentityState>, ErasedCb, ErasedCb)>>,
        ),
        ErrMap,
    )>();

    // 8..11: Exact `effect_future! { exit_with_context }` and `effect_sync! { once }` leaf recipe layouts.
    let input_future_recipe = Layout::new::<(
        (
            MetadataLock<Option<(Request, http::HeaderMap, Option<SelfGrant>)>>,
            BodyLimit,
        ),
        ErrMap,
    )>();
    let workflow_future_recipe = Layout::new::<(
        (
            MetadataLock<Option<(Arc<IdentityBridgeInner>, EndpointInputPayload)>>,
            MountedRouteOp,
        ),
        ErrMap,
    )>();
    let sync_input_recipe = Layout::new::<(
        MetadataLock<MaybeUninit<(EndpointInputPayload, fn(EndpointInputPayload))>>,
        ErrMap,
    )>();
    let sync_render_recipe = Layout::new::<(
        MetadataLock<MaybeUninit<(EndpointReplyPayload, fn(EndpointReplyPayload))>>,
        ErrMap,
    )>();

    [
        input_cb_layout,
        workflow_cb_layout,
        render_cb_layout,
        guard_cb_layout,
        outer_bind_layout,
        guard_bind_layout,
        decode_bind_layout,
        input_future_recipe,
        workflow_future_recipe,
        sync_input_recipe,
        sync_render_recipe,
    ]
}

/// Compute exact upfront `IdentityOperationDemand` for mounting & running D19 `EndpointGroup`s
/// by delegating directly to untouched `PreparedWorkflowGroup::frame_demand`,
/// `PreparedWorkflowGroup::frame_demand_with`, `IdentityDefinition::authorization_stage_demand`,
/// and `IdentityDefinition::cookie_stage_demand` (ZERO magic numbers).
fn compute_pwg_operation_demand(has_guard: bool) -> Result<IdentityOperationDemand, MemoryError> {
    let cb_layouts = workflow_group_callback_layouts();
    let stage_demand = authorization_and_cookie_stage_demand()?;

    let base = PreparedWorkflowGroup::<
        MemoryBridgeDefinition,
        MemoryNativeBackend,
        EndpointInputPayload,
        EndpointReplyPayload,
        IdentityStatusOrError,
        AsgiBridgeEnv,
    >::frame_demand()?;
    #[cfg(feature = "sqlx-turso")]
    let base = base.union(PreparedWorkflowGroup::<
        SqlxBridgeDefinition,
        SqlxIdentityStore,
        EndpointInputPayload,
        EndpointReplyPayload,
        IdentityStatusOrError,
        AsgiBridgeEnv,
    >::frame_demand()?)?;

    let input_leaf = IdentityOperationDemand {
        recipe: IdentityRecipeDemand::new(1, combine_layouts(&cb_layouts)?),
        work_frames: IdentityOperationDemand::CONTEXT_FUTURE_WORK_FRAMES,
        work_layout: Effect::<EndpointInputPayload, IdentityStatusOrError, AsgiBridgeEnv>::sync_execution_layout()?,
        cleanup_frames: 0,
        cleanup_layout: Layout::new::<()>(),
        detached_cancellations: 0,
    };
    let workflow_leaf = IdentityOperationDemand {
        recipe: IdentityRecipeDemand::new(1, combine_layouts(&cb_layouts)?),
        work_frames: IdentityOperationDemand::CONTEXT_FUTURE_WORK_FRAMES,
        work_layout: Effect::<EndpointReplyPayload, IdentityStatusOrError, AsgiBridgeEnv>::sync_execution_layout()?,
        cleanup_frames: 0,
        cleanup_layout: Layout::new::<()>(),
        detached_cancellations: 0,
    };
    let render_leaf = IdentityOperationDemand {
        recipe: IdentityRecipeDemand::new(1, combine_layouts(&cb_layouts)?),
        work_frames: IdentityOperationDemand::SYNC_LEAF_WORK_FRAMES,
        work_layout: Effect::<
            Reply<IdentityStatusOrError, AsgiBridgeEnv>,
            IdentityStatusOrError,
            AsgiBridgeEnv,
        >::sync_execution_layout()?,
        cleanup_frames: 0,
        cleanup_layout: Layout::new::<()>(),
        detached_cancellations: 0,
    };
    let guard_demand = has_guard.then_some(stage_demand);

    let with_callbacks = PreparedWorkflowGroup::<
        MemoryBridgeDefinition,
        MemoryNativeBackend,
        EndpointInputPayload,
        EndpointReplyPayload,
        IdentityStatusOrError,
        AsgiBridgeEnv,
    >::frame_demand_with(
        &cb_layouts,
        guard_demand,
        input_leaf,
        workflow_leaf,
        render_leaf,
    )?;
    #[cfg(feature = "sqlx-turso")]
    let with_callbacks = with_callbacks.union(PreparedWorkflowGroup::<
        SqlxBridgeDefinition,
        SqlxIdentityStore,
        EndpointInputPayload,
        EndpointReplyPayload,
        IdentityStatusOrError,
        AsgiBridgeEnv,
    >::frame_demand_with(
        &cb_layouts,
        guard_demand,
        input_leaf,
        workflow_leaf,
        render_leaf,
    )?)?;

    base.union(with_callbacks)?.union(stage_demand)
}

/// Internal exact sizing parameters derived from `ParsedEndpointConfig`.
struct EndpointSizing {
    mounted_route_count: usize,
    total_recipe_frames: usize,
    recipe_layout: Layout,
    op_demand: IdentityOperationDemand,
    required_alignment: usize,
    min_total_bytes: usize,
}

fn plan_endpoints_segment_bytes(
    total_recipe_frames: usize,
    recipe_layout: Layout,
) -> Result<(usize, usize), MemoryError> {
    // Exact 1-partition `MemoryPlan` backing size inside consumer's `MojoAllocatorVTable`:
    // root control table + FramePool cells slab + `total_recipe_frames` charged frames +
    // `RegionalNode<IdentityEndpointsHandle>`.
    let probe_partitions = [Partition {
        id: REGION_ID_ENDPOINTS,
        capacity: Bytes::new(0),
    }];
    let root_control_layout = plan_control_layout_in_mojo(
        IDENTITY_REQUIRED_ALIGN,
        &probe_partitions,
        REGION_ID_ENDPOINTS,
        MemoryPolicy::BoundedAllocation,
    )?;
    let root_control_bytes = align_up(root_control_layout.size(), IDENTITY_REQUIRED_ALIGN)
        .map(Bytes::new)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let word = word_allocation_overhead()?;
    let cells_bytes =
        FramePool::storage_bytes(total_recipe_frames, Layout::new::<()>())?.checked_add(word)?;
    let frames_bytes = allocation_charge(recipe_layout)?.checked_mul(total_recipe_frames)?;
    let handle_node_bytes = allocation_charge(regional_node_layout::<IdentityEndpointsHandle>())?;
    let partition_payload = root_control_bytes
        .checked_add(cells_bytes)?
        .checked_add(frames_bytes)?
        .checked_add(handle_node_bytes)?;
    let partition_capacity = align_up(partition_payload.get(), IDENTITY_REQUIRED_ALIGN)
        .ok_or(MemoryError::ArithmeticOverflow)?;

    let partitions = [Partition {
        id: REGION_ID_ENDPOINTS,
        capacity: Bytes::new(partition_capacity),
    }];
    let plan_layout = plan_layout_in_mojo(
        partition_capacity,
        IDENTITY_REQUIRED_ALIGN,
        &partitions,
        REGION_ID_ENDPOINTS,
        MemoryPolicy::BoundedAllocation,
    )?;
    let required_alignment = plan_layout.align().max(IDENTITY_REQUIRED_ALIGN);
    let raw_total = plan_layout.size().max(partition_capacity);
    let min_total_bytes =
        align_up(raw_total, required_alignment).ok_or(MemoryError::ArithmeticOverflow)?;
    Ok((required_alignment, min_total_bytes))
}

fn compute_endpoint_sizing(cfg: &ParsedEndpointConfig) -> Result<EndpointSizing, MemoryError> {
    let (unguarded_routes, guarded_routes) = count_group_routes(cfg.enabled_groups);
    let mounted_route_count = unguarded_routes
        .checked_add(guarded_routes)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    if mounted_route_count == 0 {
        return Err(MemoryError::InvalidLayout);
    }

    let has_guard = guarded_routes > 0;
    let op_demand = compute_pwg_operation_demand(has_guard)?;
    let single_route_static = 5usize + usize::from(has_guard);
    let dynamic_per_request = op_demand
        .recipe
        .frame_count
        .saturating_sub(single_route_static);
    let static_total = unguarded_routes
        .checked_mul(5)
        .and_then(|u| guarded_routes.checked_mul(6).and_then(|g| u.checked_add(g)))
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let dynamic_total = cfg
        .concurrent_requests
        .get()
        .checked_mul(dynamic_per_request)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let total_recipe_frames = static_total
        .checked_add(dynamic_total)
        .ok_or(MemoryError::ArithmeticOverflow)?;
    let recipe_layout = op_demand.recipe.frame_layout;
    let (required_alignment, min_total_bytes) =
        plan_endpoints_segment_bytes(total_recipe_frames, recipe_layout)?;

    Ok(EndpointSizing {
        mounted_route_count,
        total_recipe_frames,
        recipe_layout,
        op_demand,
        required_alignment,
        min_total_bytes,
    })
}

/// Compute exact checked D19 `IdentityEndpoints` demand using `PreparedWorkflowGroup::frame_demand`,
/// `PreparedWorkflowGroup::frame_demand_with`, `authorization_stage_demand`, and `cookie_stage_demand`.
///
/// # Errors
/// Returns `IdentityStatus::Invalid`, `Configuration`, or a mapped `MemoryError`.
pub fn compute_endpoint_demand(
    raw: &IdentityEndpointConfig,
) -> Result<IdentityEndpointDemand, IdentityStatus> {
    let cfg = ParsedEndpointConfig::from_abi(raw)?;
    let sizing = compute_endpoint_sizing(&cfg).map_err(IdentityStatus::from_memory)?;
    let work_frames = sizing
        .op_demand
        .work_frames
        .checked_mul(cfg.concurrent_requests.get())
        .ok_or(IdentityStatus::MemoryTooLarge)?;
    let cleanup_frames = sizing
        .op_demand
        .cleanup_frames
        .checked_mul(cfg.concurrent_requests.get())
        .ok_or(IdentityStatus::MemoryTooLarge)?;
    let detached_cancellations = sizing
        .op_demand
        .detached_cancellations
        .checked_mul(cfg.concurrent_requests.get())
        .and_then(|c| c.checked_mul(IDENTITY_CANCEL_LISTENERS))
        .ok_or(IdentityStatus::MemoryTooLarge)?;
    Ok(IdentityEndpointDemand {
        required_alignment: sizing.required_alignment,
        min_total_bytes: sizing.min_total_bytes,
        mounted_route_count: sizing.mounted_route_count,
        recipe_frame_count: sizing.total_recipe_frames,
        recipe_frame_bytes: sizing.recipe_layout.size(),
        recipe_frame_align: sizing.recipe_layout.align(),
        work_frame_count: work_frames,
        work_frame_bytes: sizing.op_demand.work_layout.size(),
        work_frame_align: sizing.op_demand.work_layout.align(),
        cleanup_frame_count: cleanup_frames,
        cleanup_frame_bytes: sizing.op_demand.cleanup_layout.size(),
        cleanup_frame_align: sizing.op_demand.cleanup_layout.align(),
        detached_cancellations,
    })
}

/// Validate consumer's supplied `IdentityEndpointBudget` against exact queried `IdentityEndpointDemand`.
///
/// # Errors
/// Returns `MemoryError::UnsupportedAlignment` or `MemoryError::BudgetExceeded`.
pub const fn validate_endpoint_budget(
    budget: &IdentityEndpointBudget,
    demand: &IdentityEndpointDemand,
) -> Result<(), MemoryError> {
    if !budget.alignment.is_power_of_two() || budget.alignment < demand.required_alignment {
        return Err(MemoryError::UnsupportedAlignment {
            requested: demand.required_alignment,
            supported: budget.alignment,
        });
    }
    if budget.total_bytes < demand.min_total_bytes {
        return Err(MemoryError::BudgetExceeded {
            required: Bytes::new(demand.min_total_bytes),
            available: Bytes::new(budget.total_bytes),
        });
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// D19 IdentityEndpoints Assembly & AsgiExtensionHook Seam
// ---------------------------------------------------------------------------

const fn map_endpoint_error(err: &EndpointError) -> IdentityStatus {
    match err {
        EndpointError::Server(server_err) => {
            if let ServerError::Memory(mem) = server_err {
                IdentityStatus::from_memory(*mem)
            } else {
                IdentityStatus::Configuration
            }
        }
        EndpointError::Native(_) | EndpointError::DuplicateGroup(_) => {
            IdentityStatus::Configuration
        }
    }
}

struct RouteDef {
    method: http::Method,
    path: &'static str,
    reads_body: bool,
    op: MountedRouteOp,
    require_authenticated: bool,
}

fn mount_single_group_router(
    storage: &EffectConstruction<AsgiBridgeEnv, AsgiBridgeError>,
    state: &MountedIdentityState,
    prefix: &str,
    kind: EndpointGroup,
    limit: BodyLimit,
    def: RouteDef,
) -> Result<Router<AsgiBridgeError, AsgiBridgeEnv>, IdentityStatus> {
    let group = build_one_workflow_group(
        storage,
        def.method,
        def.path,
        limit,
        def.reads_body,
        def.op,
        def.require_authenticated,
    )
    .map_err(|err| map_endpoint_error(&err))?;
    let st = storage.try_clone().map_err(IdentityStatus::from_memory)?;
    let mounted = match kind {
        EndpointGroup::Registration => identity_endpoints! {
            identity: state.clone(),
            storage: st,
            prefix: prefix,
            registration: group,
        },
        EndpointGroup::Login => identity_endpoints! {
            identity: state.clone(),
            storage: st,
            prefix: prefix,
            login: group,
        },
        EndpointGroup::Authenticator => identity_endpoints! {
            identity: state.clone(),
            storage: st,
            prefix: prefix,
            authenticator: group,
        },
        EndpointGroup::External => identity_endpoints! {
            identity: state.clone(),
            storage: st,
            prefix: prefix,
            external: group,
        },
        EndpointGroup::Management => identity_endpoints! {
            identity: state.clone(),
            storage: st,
            prefix: prefix,
            management: group,
        },
        EndpointGroup::Logout => identity_endpoints! {
            identity: state.clone(),
            storage: st,
            prefix: prefix,
            logout: group,
        },
        EndpointGroup::Refresh => identity_endpoints! {
            identity: state.clone(),
            storage: st,
            prefix: prefix,
            refresh: group,
        },
        EndpointGroup::Antiforgery => identity_endpoints! {
            identity: state.clone(),
            storage: st,
            prefix: prefix,
            antiforgery: group,
        },
        EndpointGroup::Recovery | EndpointGroup::Passkeys => {
            return Err(IdentityStatus::Configuration);
        }
    };
    mounted.map_err(|err| map_endpoint_error(&err))
}

fn mount_pair_group_router(
    storage: &EffectConstruction<AsgiBridgeEnv, AsgiBridgeError>,
    state: &MountedIdentityState,
    prefix: &str,
    kind: EndpointGroup,
    limit: BodyLimit,
    first: RouteDef,
    second: RouteDef,
) -> Result<Router<AsgiBridgeError, AsgiBridgeEnv>, IdentityStatus> {
    let r1 = build_one_workflow_group(
        storage,
        first.method,
        first.path,
        limit,
        first.reads_body,
        first.op,
        first.require_authenticated,
    )
    .map_err(|err| map_endpoint_error(&err))?;
    let r2 = build_one_workflow_group(
        storage,
        second.method,
        second.path,
        limit,
        second.reads_body,
        second.op,
        second.require_authenticated,
    )
    .map_err(|err| map_endpoint_error(&err))?;
    let pair = WorkflowRoutes::new(r1).route(r2);
    let st = storage.try_clone().map_err(IdentityStatus::from_memory)?;
    let mounted = match kind {
        EndpointGroup::Recovery => identity_endpoints! {
            identity: state.clone(),
            storage: st,
            prefix: prefix,
            recovery: pair,
        },
        EndpointGroup::Passkeys => identity_endpoints! {
            identity: state.clone(),
            storage: st,
            prefix: prefix,
            passkeys: pair,
        },
        EndpointGroup::Registration
        | EndpointGroup::Login
        | EndpointGroup::Authenticator
        | EndpointGroup::External
        | EndpointGroup::Management
        | EndpointGroup::Logout
        | EndpointGroup::Refresh
        | EndpointGroup::Antiforgery => return Err(IdentityStatus::Configuration),
    };
    mounted.map_err(|err| map_endpoint_error(&err))
}

const fn single_route_specs() -> [(u32, EndpointGroup, RouteDef); 8] {
    [
        (
            ENDPOINT_GROUP_REGISTRATION,
            EndpointGroup::Registration,
            RouteDef {
                method: http::Method::POST,
                path: "/register",
                reads_body: true,
                op: MountedRouteOp::Register,
                require_authenticated: false,
            },
        ),
        (
            ENDPOINT_GROUP_LOGIN,
            EndpointGroup::Login,
            RouteDef {
                method: http::Method::POST,
                path: "/login",
                reads_body: true,
                op: MountedRouteOp::Login,
                require_authenticated: false,
            },
        ),
        (
            ENDPOINT_GROUP_AUTHENTICATOR,
            EndpointGroup::Authenticator,
            RouteDef {
                method: http::Method::POST,
                path: "/authenticator/complete",
                reads_body: true,
                op: MountedRouteOp::AuthenticatorComplete,
                require_authenticated: false,
            },
        ),
        (
            ENDPOINT_GROUP_EXTERNAL,
            EndpointGroup::External,
            RouteDef {
                method: http::Method::POST,
                path: "/external/login",
                reads_body: true,
                op: MountedRouteOp::ExternalLogin,
                require_authenticated: false,
            },
        ),
        (
            ENDPOINT_GROUP_MANAGEMENT,
            EndpointGroup::Management,
            RouteDef {
                method: http::Method::GET,
                path: "/account",
                reads_body: false,
                op: MountedRouteOp::Account,
                require_authenticated: true,
            },
        ),
        (
            ENDPOINT_GROUP_LOGOUT,
            EndpointGroup::Logout,
            RouteDef {
                method: http::Method::POST,
                path: "/logout",
                reads_body: false,
                op: MountedRouteOp::Logout,
                require_authenticated: true,
            },
        ),
        (
            ENDPOINT_GROUP_REFRESH,
            EndpointGroup::Refresh,
            RouteDef {
                method: http::Method::POST,
                path: "/refresh",
                reads_body: true,
                op: MountedRouteOp::Refresh,
                require_authenticated: false,
            },
        ),
        (
            ENDPOINT_GROUP_ANTIFORGERY,
            EndpointGroup::Antiforgery,
            RouteDef {
                method: http::Method::GET,
                path: "/antiforgery",
                reads_body: false,
                op: MountedRouteOp::Antiforgery,
                require_authenticated: false,
            },
        ),
    ]
}

fn assemble_endpoints_router(
    storage: &EffectConstruction<AsgiBridgeEnv, AsgiBridgeError>,
    state: &MountedIdentityState,
    cfg: &ParsedEndpointConfig,
) -> Result<Router<AsgiBridgeError, AsgiBridgeEnv>, IdentityStatus> {
    let limit = BodyLimit::new(cfg.max_body_bytes);
    let prefix = cfg.route_prefix.as_str();
    let mut combined: Router<AsgiBridgeError, AsgiBridgeEnv> =
        router! {}.map_err(|_| IdentityStatus::Configuration)?;

    for (flag, kind, def) in single_route_specs() {
        if (cfg.enabled_groups & flag) != 0 {
            let sub = mount_single_group_router(storage, state, prefix, kind, limit, def)?;
            combined = router! {
                configure;
                source: combined,
                include(sub),
            };
        }
    }
    if (cfg.enabled_groups & ENDPOINT_GROUP_RECOVERY) != 0 {
        let sub = mount_pair_group_router(
            storage,
            state,
            prefix,
            EndpointGroup::Recovery,
            limit,
            RouteDef {
                method: http::Method::POST,
                path: "/recovery/token",
                reads_body: true,
                op: MountedRouteOp::RecoveryToken,
                require_authenticated: false,
            },
            RouteDef {
                method: http::Method::POST,
                path: "/recovery/reset",
                reads_body: true,
                op: MountedRouteOp::RecoverPassword,
                require_authenticated: false,
            },
        )?;
        combined = router! {
            configure;
            source: combined,
            include(sub),
        };
    }
    if (cfg.enabled_groups & ENDPOINT_GROUP_PASSKEYS) != 0 {
        let sub = mount_pair_group_router(
            storage,
            state,
            prefix,
            EndpointGroup::Passkeys,
            limit,
            RouteDef {
                method: http::Method::POST,
                path: "/passkeys/login/options",
                reads_body: true,
                op: MountedRouteOp::PasskeyLoginOptions,
                require_authenticated: false,
            },
            RouteDef {
                method: http::Method::POST,
                path: "/passkeys/login",
                reads_body: true,
                op: MountedRouteOp::PasskeyLogin,
                require_authenticated: false,
            },
        )?;
        combined = router! {
            configure;
            source: combined,
            include(sub),
        };
    }

    Ok(combined)
}

/// `AsgiExtensionHook` mounting a pre-assembled D19 `IdentityEndpoints` `Router` onto `Server.routes`.
struct IdentityEndpointsAsgiHook {
    router: Router<AsgiBridgeError, AsgiBridgeEnv>,
}

impl AsgiExtensionHook for IdentityEndpointsAsgiHook {
    fn apply_to_server(
        &self,
        mut srv: Server<AsgiBridgeError, AsgiBridgeEnv>,
    ) -> Result<Server<AsgiBridgeError, AsgiBridgeEnv>, AsgiBridgeError> {
        srv.routes = router! {
            configure;
            source: srv.routes,
            include(self.router.clone()),
        };
        Ok(srv)
    }

    fn project_scope_extensions(&self, _request: &Request, _out: &mut Vec<OwnedExtensionEntry>) {}
}

/// Consumer-owned handle for a mounted D19 `IdentityEndpoints` router backed strictly by
/// consumer's regional `MojoAllocatorVTable` (`REGION_ID_ENDPOINTS`).
///
/// Field drop order drops `router` and `recipes` BEFORE `memory` so 100% of consumer region
/// bytes return with zero leaks on shutdown.
pub struct IdentityEndpointsHandle {
    router: Router<AsgiBridgeError, AsgiBridgeEnv>,
    route_count: usize,
    // Declared after `router` so every `CapturedCallback` and `EffectConstruction` frame drops first.
    _recipes: FramePool<'static>,
    // Declared LAST so every regional allocation returns to `memory` before `memory` drops.
    memory: Arc<PreparedMemory<'static>>,
}

impl IdentityEndpointsHandle {
    /// Prepare a dedicated regional `REGION_ID_ENDPOINTS` partition inside consumer's
    /// `MojoAllocatorVTable` and assemble the selected D19 `EndpointGroup` routes.
    ///
    /// # Errors
    /// Returns `IdentityStatus` on invalid config, missing capability/policy prerequisite,
    /// undersized budget, or regional allocation refusal.
    pub fn create(
        inner: Arc<IdentityBridgeInner>,
        vtable: MojoAllocatorVTable,
        raw_cfg: &IdentityEndpointConfig,
        budget: &IdentityEndpointBudget,
    ) -> Result<Self, IdentityStatus> {
        let vtable_guard = VTableDropGuard::new(vtable);
        let demand = compute_endpoint_demand(raw_cfg)?;
        validate_endpoint_budget(budget, &demand).map_err(IdentityStatus::from_memory)?;
        let cfg = ParsedEndpointConfig::from_abi(raw_cfg)?;
        validate_group_prerequisites(
            cfg.enabled_groups,
            inner.config.enabled_policies,
            inner.config.enabled_capabilities,
        )?;
        let sizing = compute_endpoint_sizing(&cfg).map_err(IdentityStatus::from_memory)?;
        let authz_stage = build_authz_stage_for_inner(&inner)?;

        let partitions = [Partition {
            id: REGION_ID_ENDPOINTS,
            capacity: Bytes::new(budget.total_bytes),
        }];
        let memory = prepare_partitioned_segment(
            vtable_guard.disarm(),
            budget.total_bytes,
            budget.alignment,
            &partitions,
            REGION_ID_ENDPOINTS,
            MemoryPolicy::BoundedAllocation,
        )
        .map_err(IdentityStatus::from_memory)?;
        let recipes = memory
            .frames(
                REGION_ID_ENDPOINTS,
                sizing.total_recipe_frames,
                sizing.recipe_layout,
            )
            .map_err(IdentityStatus::from_memory)?;
        let storage = effect! {
            construction;
            pool: &recipes,
            on_capacity: asgi_memory_error,
        }
        .map_err(IdentityStatus::from_memory)?;
        let state = MountedIdentityState {
            inner,
            short_circuits: Arc::new(PrebuiltShortCircuits::new()),
            authz_stage,
        };
        let router = assemble_endpoints_router(&storage, &state, &cfg)?;

        Ok(Self {
            router,
            route_count: sizing.mounted_route_count,
            _recipes: recipes,
            memory: Arc::new(memory),
        })
    }

    /// Number of mounted D19 HTTP routes across the selected `EndpointGroup`s.
    #[must_use]
    pub const fn route_count(&self) -> usize {
        self.route_count
    }

    /// Install the assembled D19 `IdentityEndpoints` router onto an `AsgiExtensionList`.
    pub fn install_onto(&self, list: &mut AsgiExtensionList) {
        list.push(Arc::new(IdentityEndpointsAsgiHook {
            router: self.router.clone(),
        }));
    }

    /// Place this handle directly inside its own `REGION_ID_ENDPOINTS` via `regional_into_raw`
    /// (zero global-heap `Box` allocation).
    ///
    /// # Errors
    /// Returns `IdentityStatus` if `REGION_ID_ENDPOINTS` cannot accommodate `RegionalNode<Self>`.
    pub fn into_regional_raw(self) -> Result<*mut Self, IdentityStatus> {
        let memory = Arc::clone(&self.memory);
        let alloc = memory
            .allocator(REGION_ID_ENDPOINTS)
            .map_err(IdentityStatus::from_memory)?;
        let raw = regional_into_raw(self, alloc, REGION_ID_ENDPOINTS)
            .map_err(IdentityStatus::from_memory)?;
        Ok(raw.cast::<Self>())
    }
}
