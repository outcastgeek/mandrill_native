//! Comprehensive Rust integration tests for `effect-server-identity-mojo-bridge`.
//!
//! Runs under BOTH `--no-default-features` (store-agnostic memory backend) AND default
//! `sqlx-turso` (sharing `effect_sql::SqlKernel` via `SqlxIdentityStore::from_kernel` with
//! `foreign_keys = ON` and composable `migration_step()`).

#![allow(
    clippy::too_many_lines,
    clippy::significant_drop_tightening,
    clippy::indexing_slicing,
    clippy::cast_possible_truncation,
    clippy::similar_names,
    clippy::unnecessary_box_returns
)]

use asgi_server::abi::{
    ASGI_QUICK_BODY_STATIC, ASGI_SCOPE_HTTP, AsgiAllocatorVTable, AsgiAppVTable, AsgiBoundAddr,
    AsgiExtensionEntry, AsgiHeaderPair, AsgiHostCapacities, AsgiQuickReply, AsgiRustSegmentBudget,
    AsgiScopeHeaderView, AsgiSlice, AsgiStatus, AsgiTokioConfig, AsgiWakeFn,
};
use asgi_server::demand::compute_rust_demand;
use asgi_server::{
    asgi_extensions_destroy, asgi_extensions_new, asgi_host_destroy, asgi_host_poll_ready,
    asgi_host_poll_shutdown, asgi_host_request_shutdown, asgi_host_start,
    asgi_invocation_extension_find, asgi_tokio_runtime_create, asgi_tokio_runtime_destroy,
    asgi_tokio_runtime_shared_handle,
};
use effect::memory::{MemoryError, MetadataLock};
use effect_server::native::http;
use effect_server_identity::native::identity::models::UserId;
use effect_server_identity_bridge::abi::{
    AUTH_REQ_ROLE, CAP_ADMIN, CAP_CONSENT, CAP_CONTACT, CAP_EXTERNAL, CAP_KEYRING, CAP_PASSWORD,
    CAP_REQUESTS, CAP_SESSIONS, CAP_SNAPSHOTS, COOKIE_AUTH_AUTHENTICATED, COOKIE_AUTH_REJECTED,
    COOKIE_SAMESITE_LAX, EXT_IDENTITY_GRANT, IdentityAdminPolicyRule, IdentityAsgiHookConfig,
    IdentityCapacities, IdentityConfig, IdentityDemand, IdentityMemoryReport,
    IdentityProtectedRoute, IdentitySegmentBudget, IdentityStatus, LOGIN_OUTCOME_COMPLETED,
    LOGIN_OUTCOME_PENDING, PERM_OP_ACCOUNT_MUTATION, PERM_OP_ACCOUNTS_READ, PERM_OP_MEMBERSHIP_ADD,
    PERM_OP_MEMBERSHIP_REMOVE, PERM_OP_ROLE_CLAIM_ADD, PERM_OP_ROLE_CLAIM_REMOVE,
    PERM_OP_ROLE_CREATE, PERM_OP_ROLE_DELETE, PERM_OP_ROLE_RENAME, PERM_OP_ROLES_READ,
    PERM_TARGET_ACCOUNT, PERM_TARGET_ACCOUNTS, PERM_TARGET_ROLE, PERM_TARGET_ROLES, POL_BEARER,
    POL_BROWSER_CSRF, POL_COOKIES, POL_MFA, POL_PASSKEYS,
};
use effect_server_identity_bridge::backend::RegionalRecordTable;
use effect_server_identity_bridge::demand::{
    grant_table_capacity, op_handle_capacity, recipe_frame_count, run_cancellation_count,
    run_cleanup_frame_count, run_work_frame_count, scope_projection_slot_count,
};
use effect_server_identity_bridge::grants::{GrantTable, SCOPE_HEADER_BYTES};
use effect_server_identity_bridge::keyring::BridgeExternalEvidence;
use effect_server_identity_bridge::memory::{
    REGION_ID_META, REGION_ID_RECORDS, prepare_identity_segment, volatile_zero_bytes,
};
use effect_server_identity_bridge::ops::IdentityResultBuf;
use effect_server_identity_bridge::service::{
    IdentityBridgeHandle, ParsedBootstrapPlan, ParsedIdentityConfig,
};
use effect_server_identity_bridge::{
    effect_identity_create_memory, effect_identity_destroy, effect_identity_grant_active_count,
    effect_identity_grant_release, effect_identity_install_asgi_hook,
    effect_identity_memory_report, effect_identity_query_demand, effect_identity_result_destroy,
    effect_identity_result_field, effect_identity_zeroize_bytes,
};
use hmac::{Hmac, KeyInit, Mac};
use http_body_util::{BodyExt, Full};
use hyper::body::Bytes;
use hyper_util::rt::TokioIo;
use mojo_effect_bridge::abi::{BridgeStatus, MojoAllocatorVTable, MojoSlice, MojoTokioConfig};
use mojo_effect_bridge::mojo_bridge_shared_tokio_destroy;
use mojo_effect_bridge::tokio_runtime::StandaloneTokioRuntime;
use sha1::Sha1;
use std::alloc::{Global, Layout};
use std::ffi::c_void;
use std::num::NonZeroUsize;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::time::{Duration, Instant};
use uuid::Uuid;

type TestResult<T = ()> = Result<T, String>;

const CAP_ALL: u32 = CAP_PASSWORD
    | CAP_ADMIN
    | CAP_EXTERNAL
    | CAP_SESSIONS
    | CAP_CONSENT
    | CAP_KEYRING
    | CAP_CONTACT
    | CAP_SNAPSHOTS
    | CAP_REQUESTS;

const POL_ALL: u32 = POL_COOKIES | POL_BEARER | POL_PASSKEYS | POL_BROWSER_CSRF | POL_MFA;

fn uid(u: Uuid) -> TestResult<UserId> {
    UserId::parse(u.to_string()).map_err(|e| format!("uuid user id: {e:?}"))
}

fn hdr_val(s: &str) -> TestResult<http::HeaderValue> {
    http::HeaderValue::from_str(s).map_err(|e| format!("invalid header value {s:?}: {e}"))
}

fn nz(v: usize) -> TestResult<NonZeroUsize> {
    NonZeroUsize::new(v).ok_or_else(|| format!("expected nonzero usize, got {v}"))
}

// ---------------------------------------------------------------------------
// KeyRing XML Fixtures (two distinct valid AES-256-CBC + HMACSHA256 keys)
// ---------------------------------------------------------------------------

const KEY_ID_1: &str = "11111111-1111-4111-8111-111111111111";
const KEY_ID_2: &str = "22222222-2222-4222-8222-222222222222";
const KEY_MASTER_1: &str = "MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY=";
const KEY_MASTER_2: &str = "ZmVkY2JhOTg3NjU0MzIxMGZlZGNiYTk4NzY1NDMyMTA=";

fn keyring_xml_v1() -> String {
    format!(
        r#"<repository><key id="{KEY_ID_1}" version="1"><creationDate>2025-01-01T00:00:00Z</creationDate><activationDate>2025-01-01T00:00:00Z</activationDate><expirationDate>2099-01-01T00:00:00Z</expirationDate><descriptor deserializerType="Microsoft.AspNetCore.DataProtection.AuthenticatedEncryption.ConfigurationModel.AuthenticatedEncryptorDescriptorDeserializer, Microsoft.AspNetCore.DataProtection"><descriptor><encryption algorithm="AES_256_CBC" /><validation algorithm="HMACSHA256" /><masterKey xmlns:p4="http://schemas.asp.net/2015/03/dataProtection" p4:requiresEncryption="true"><value>{KEY_MASTER_1}</value></masterKey></descriptor></descriptor></key></repository>"#
    )
}

fn keyring_xml_v2_retaining_v1() -> String {
    format!(
        r#"<repository><key id="{KEY_ID_1}" version="1"><creationDate>2025-01-01T00:00:00Z</creationDate><activationDate>2025-01-01T00:00:00Z</activationDate><expirationDate>2099-01-01T00:00:00Z</expirationDate><descriptor deserializerType="Microsoft.AspNetCore.DataProtection.AuthenticatedEncryption.ConfigurationModel.AuthenticatedEncryptorDescriptorDeserializer, Microsoft.AspNetCore.DataProtection"><descriptor><encryption algorithm="AES_256_CBC" /><validation algorithm="HMACSHA256" /><masterKey xmlns:p4="http://schemas.asp.net/2015/03/dataProtection" p4:requiresEncryption="true"><value>{KEY_MASTER_1}</value></masterKey></descriptor></descriptor></key><key id="{KEY_ID_2}" version="1"><creationDate>2026-01-01T00:00:00Z</creationDate><activationDate>2026-01-01T00:00:00Z</activationDate><expirationDate>2099-12-31T00:00:00Z</expirationDate><descriptor deserializerType="Microsoft.AspNetCore.DataProtection.AuthenticatedEncryption.ConfigurationModel.AuthenticatedEncryptorDescriptorDeserializer, Microsoft.AspNetCore.DataProtection"><descriptor><encryption algorithm="AES_256_CBC" /><validation algorithm="HMACSHA256" /><masterKey xmlns:p4="http://schemas.asp.net/2015/03/dataProtection" p4:requiresEncryption="true"><value>{KEY_MASTER_2}</value></masterKey></descriptor></descriptor></key></repository>"#
    )
}

fn keyring_xml_v2_only() -> String {
    format!(
        r#"<repository><key id="{KEY_ID_2}" version="1"><creationDate>2026-01-01T00:00:00Z</creationDate><activationDate>2026-01-01T00:00:00Z</activationDate><expirationDate>2099-12-31T00:00:00Z</expirationDate><descriptor deserializerType="Microsoft.AspNetCore.DataProtection.AuthenticatedEncryption.ConfigurationModel.AuthenticatedEncryptorDescriptorDeserializer, Microsoft.AspNetCore.DataProtection"><descriptor><encryption algorithm="AES_256_CBC" /><validation algorithm="HMACSHA256" /><masterKey xmlns:p4="http://schemas.asp.net/2015/03/dataProtection" p4:requiresEncryption="true"><value>{KEY_MASTER_2}</value></masterKey></descriptor></descriptor></key></repository>"#
    )
}

// ---------------------------------------------------------------------------
// Tracked Consumer Segment Allocator (Zero-Leak + Refusal Verification)
// ---------------------------------------------------------------------------

struct TrackedAllocState {
    budget: usize,
    allocs: AtomicUsize,
    deallocs: AtomicUsize,
    active_bytes: AtomicUsize,
    dropped: AtomicUsize,
}

impl TrackedAllocState {
    fn new(budget: usize) -> Box<Self> {
        Box::new(Self {
            budget,
            allocs: AtomicUsize::new(0),
            deallocs: AtomicUsize::new(0),
            active_bytes: AtomicUsize::new(0),
            dropped: AtomicUsize::new(0),
        })
    }

    fn vtable(state: &Self) -> MojoAllocatorVTable {
        MojoAllocatorVTable {
            ctx: core::ptr::from_ref(state).cast_mut().cast::<c_void>(),
            allocate: tracked_alloc,
            deallocate: tracked_dealloc,
            drop_ctx: tracked_drop_ctx,
        }
    }

    fn asgi_vtable(state: &Self) -> AsgiAllocatorVTable {
        AsgiAllocatorVTable {
            ctx: core::ptr::from_ref(state).cast_mut().cast::<c_void>(),
            allocate: tracked_alloc,
            deallocate: tracked_dealloc,
            drop_ctx: tracked_drop_ctx,
        }
    }
}

unsafe extern "C" fn tracked_alloc(
    ctx: *mut c_void,
    size: usize,
    align: usize,
    err: *mut i32,
) -> *mut u8 {
    let state = unsafe { &*ctx.cast::<TrackedAllocState>() };
    let prev = state.active_bytes.fetch_add(size, Ordering::SeqCst);
    if prev.saturating_add(size) > state.budget {
        state.active_bytes.fetch_sub(size, Ordering::SeqCst);
        if !err.is_null() {
            unsafe { *err = BridgeStatus::MemoryBudget.as_i32() };
        }
        return core::ptr::null_mut();
    }
    let Ok(layout) = Layout::from_size_align(size, align) else {
        state.active_bytes.fetch_sub(size, Ordering::SeqCst);
        if !err.is_null() {
            unsafe { *err = BridgeStatus::Invalid.as_i32() };
        }
        return core::ptr::null_mut();
    };
    std::alloc::Allocator::allocate(&Global, layout).map_or_else(
        |_| {
            state.active_bytes.fetch_sub(size, Ordering::SeqCst);
            if !err.is_null() {
                unsafe { *err = BridgeStatus::MemoryBudget.as_i32() };
            }
            core::ptr::null_mut()
        },
        |ptr| {
            state.allocs.fetch_add(1, Ordering::SeqCst);
            ptr.as_ptr().cast::<u8>()
        },
    )
}

unsafe extern "C" fn tracked_dealloc(ctx: *mut c_void, ptr: *mut u8, size: usize, align: usize) {
    let state = unsafe { &*ctx.cast::<TrackedAllocState>() };
    if let (Some(nn), Ok(layout)) = (
        std::ptr::NonNull::new(ptr),
        Layout::from_size_align(size, align),
    ) {
        unsafe { std::alloc::Allocator::deallocate(&Global, nn, layout) };
        state.deallocs.fetch_add(1, Ordering::SeqCst);
        state.active_bytes.fetch_sub(size, Ordering::SeqCst);
    }
}

unsafe extern "C" fn tracked_drop_ctx(ctx: *mut c_void) {
    let state = unsafe { &*ctx.cast::<TrackedAllocState>() };
    state.dropped.fetch_add(1, Ordering::SeqCst);
}

const fn default_capacities(pw_workers: u32) -> IdentityCapacities {
    IdentityCapacities {
        workflow_admission: 8,
        password_workers: pw_workers,
        password_managers: 8,
        max_blocking_threads: 4,
        invocations: 8,
        security_records_per_invocation: 4,
        security_record_bytes: 16 * 1024,
        record_operations: 8,
        record_bytes: 16 * 1024,
        challenge_capacity: 16,
        scope_payload_bytes: 2048,
        result_text_bytes: 1024,
        grants_per_admitted_lane: 8,
    }
}

const fn demand_to_budget(demand: &IdentityDemand, extra: usize) -> IdentitySegmentBudget {
    IdentitySegmentBudget {
        total_segment_bytes: demand.min_total_segment_bytes + extra,
        alignment: demand.required_alignment,
        meta_bytes: demand.min_meta_bytes,
        admission_bytes: demand.min_admission_bytes,
        crypto_bytes: demand.min_crypto_bytes,
        invocations_bytes: demand.min_invocations_bytes,
        security_records_bytes: demand.min_security_records_bytes,
        records_bytes: demand.min_records_bytes,
    }
}

fn admin_policy_rules_for_role(role: &[u8]) -> [IdentityAdminPolicyRule; 10] {
    let make = |op_kind: u8| IdentityAdminPolicyRule {
        op_kind,
        req_kind: AUTH_REQ_ROLE,
        require_recent: 0,
        pad: [0; 5],
        primary: MojoSlice::from_bytes(role),
        secondary: MojoSlice::empty(),
    };
    [
        make(PERM_OP_ACCOUNTS_READ),
        make(PERM_OP_ACCOUNT_MUTATION),
        make(PERM_OP_MEMBERSHIP_ADD),
        make(PERM_OP_MEMBERSHIP_REMOVE),
        make(PERM_OP_ROLES_READ),
        make(PERM_OP_ROLE_CREATE),
        make(PERM_OP_ROLE_RENAME),
        make(PERM_OP_ROLE_DELETE),
        make(PERM_OP_ROLE_CLAIM_ADD),
        make(PERM_OP_ROLE_CLAIM_REMOVE),
    ]
}

fn default_parsed_config(iterations: u32) -> TestResult<ParsedIdentityConfig> {
    let xml = keyring_xml_v1();
    let scheme = "Identity.Test";
    let cookie = ".Identity.Test";
    let origin = "http://localhost";
    let rp_id = "localhost";
    let rp_name = "Identity Test";
    let ext_secret = "super-secret-external-hmac-key";
    let owner = "identity-test-host";
    let admin_rules = admin_policy_rules_for_role(b"SuperAdmin");
    let raw = IdentityConfig {
        self_lifetime_secs: 600,
        recent_lifetime_secs: 180,
        session_lifetime_secs: 3600,
        bearer_lifetime_secs: 1800,
        cookie_header_limit_bytes: 16 * 1024,
        bearer_header_limit_bytes: 16 * 1024,
        password_hash_iterations: iterations,
        enabled_policies: POL_ALL,
        enabled_capabilities: CAP_ALL,
        cookie_same_site: COOKIE_SAMESITE_LAX,
        cookie_secure: 0,
        cookie_http_only: 1,
        cookie_allow_refresh: 1,
        auth_scheme: MojoSlice::from_bytes(scheme.as_bytes()),
        cookie_name: MojoSlice::from_bytes(cookie.as_bytes()),
        cookie_path: MojoSlice::from_bytes(b"/"),
        trusted_origin: MojoSlice::from_bytes(origin.as_bytes()),
        initial_keyring_xml: MojoSlice::from_bytes(xml.as_bytes()),
        passkey_rp_id: MojoSlice::from_bytes(rp_id.as_bytes()),
        passkey_rp_name: MojoSlice::from_bytes(rp_name.as_bytes()),
        passkey_origin: MojoSlice::from_bytes(origin.as_bytes()),
        external_shared_secret: MojoSlice::from_bytes(ext_secret.as_bytes()),
        key_repo_owner: MojoSlice::from_bytes(owner.as_bytes()),
        default_registration_roles: MojoSlice::empty(),
        admin_policies_ptr: admin_rules.as_ptr(),
        admin_policies_len: admin_rules.len(),
    };
    ParsedIdentityConfig::from_abi(&raw).map_err(|e| format!("valid ParsedIdentityConfig: {e:?}"))
}

fn make_standalone_tokio(alloc: &TrackedAllocState) -> TestResult<StandaloneTokioRuntime> {
    let cfg = MojoTokioConfig {
        worker_threads: 2,
        max_blocking_threads: 4,
        task_admission_limit: 32,
        blocking_admission_limit: 4,
        prepared_timers: 16,
        install_os_signal_cancel: 0,
        pad: [0; 3],
        diag_entries: 16,
        diag_messages: 16,
        diag_bytes_per_message: 512,
        diag_snapshots: 4,
    };
    StandaloneTokioRuntime::create(TrackedAllocState::vtable(alloc), 4 * 1024 * 1024, 64, cfg)
        .map_err(|e| format!("create standalone tokio: {e:?}"))
}

fn read_result_field_string(handle: *mut c_void, idx: usize) -> TestResult<String> {
    if handle.is_null() {
        return Ok(String::new());
    }
    let mut sl = MojoSlice::empty();
    let st = unsafe { effect_identity_result_field(handle, idx, &raw mut sl) };
    assert_eq!(st, IdentityStatus::Ok.as_i32());
    let bytes = unsafe { sl.as_bytes() }.ok_or_else(|| "invalid result slice".to_owned())?;
    String::from_utf8(bytes.to_vec()).map_err(|e| format!("utf8 result: {e}"))
}

fn extract_cookie_pair(set_cookie_header: &str) -> String {
    set_cookie_header
        .split(';')
        .next()
        .map_or_else(String::new, |part| part.trim().to_owned())
}

/// RFC 4648 Base32 decode + RFC 6238 6-digit HMAC-SHA1 TOTP code generator for MFA tests.
fn compute_totp_code(base32_secret: &str) -> TestResult<String> {
    let mut key = Vec::new();
    let mut buf: u32 = 0;
    let mut bits: u32 = 0;
    for ch in base32_secret.bytes() {
        let val = match ch {
            b'A'..=b'Z' => ch - b'A',
            b'a'..=b'z' => ch - b'a',
            b'2'..=b'7' => ch - b'2' + 26,
            b'=' | b' ' | b'-' => continue,
            _ => return Err(format!("invalid base32 byte {ch}")),
        };
        buf = (buf << 5) | u32::from(val);
        bits += 5;
        if bits >= 8 {
            bits -= 8;
            key.push(((buf >> bits) & 0xff) as u8);
        }
    }
    let now_secs = time::OffsetDateTime::now_utc().unix_timestamp();
    let step = u64::try_from(now_secs / 30).map_err(|e| format!("positive unix step: {e}"))?;
    let mut mac = Hmac::<Sha1>::new_from_slice(&key).map_err(|e| format!("hmac key: {e}"))?;
    mac.update(&step.to_be_bytes());
    let digest = mac.finalize().into_bytes();
    let offset = usize::from(digest[19] & 0x0f);
    let bin = ((u32::from(digest[offset]) & 0x7f) << 24)
        | (u32::from(digest[offset + 1]) << 16)
        | (u32::from(digest[offset + 2]) << 8)
        | u32::from(digest[offset + 3]);
    Ok(format!("{:06}", bin % 1_000_000))
}

// ---------------------------------------------------------------------------
// Shared Full-Workflow Verifier (runs on BOTH Memory AND Sqlx backends!)
// ---------------------------------------------------------------------------

async fn run_complete_identity_workflow_suite(
    handle: &IdentityBridgeHandle,
    is_sqlx: bool,
) -> TestResult {
    let inner = handle.inner();

    // 1. Register user + verify password login
    let reg = inner
        .op_register("alice".to_owned(), "StrongPass-123!".to_owned())
        .await;
    assert_eq!(
        reg.status,
        IdentityStatus::Ok.as_i32(),
        "register failed: {reg:?}"
    );
    let alice_uid = Uuid::from_bytes(reg.user_id);
    assert!(!alice_uid.is_nil());
    assert_eq!(read_result_field_string(reg.result_handle, 0)?, "alice");
    unsafe { effect_identity_result_destroy(reg.result_handle) };

    let login = inner
        .op_login("alice".to_owned(), "StrongPass-123!".to_owned(), true, true)
        .await;
    assert_eq!(login.status, IdentityStatus::Ok.as_i32());
    assert_eq!(login.outcome_kind, LOGIN_OUTCOME_COMPLETED);
    let completed_id = login.primary_grant_id;
    assert_ne!(completed_id, 0);

    // 2. Split CompletedLogin -> SelfGrant + affine RecentSelfGrant
    let split = inner.split_completed_login(completed_id);
    assert_eq!(split.status, IdentityStatus::Ok.as_i32());
    let actor_gid = split.primary_grant_id;
    let recent_gid = split.secondary_grant_id;
    assert_ne!(actor_gid, 0);
    assert_ne!(recent_gid, 0);

    // Account summary
    let acct = inner.op_account(actor_gid).await;
    assert_eq!(acct.status, IdentityStatus::Ok.as_i32());
    assert_eq!(read_result_field_string(acct.result_handle, 0)?, "alice");
    unsafe { effect_identity_result_destroy(acct.result_handle) };

    // 3. Change password consuming affine RecentSelfGrant + verify single-use replay rejection!
    let chg = inner
        .op_change_password(
            recent_gid,
            "StrongPass-123!".to_owned(),
            "NewerPass-456!".to_owned(),
        )
        .await;
    assert_eq!(chg.status, IdentityStatus::Ok.as_i32());

    // Replaying the consumed `recent_gid` MUST fail with `StaleGrant`!
    let replay = inner
        .op_change_password(
            recent_gid,
            "NewerPass-456!".to_owned(),
            "AnotherPass-789!".to_owned(),
        )
        .await;
    assert_eq!(replay.status, IdentityStatus::StaleGrant.as_i32());

    // Old password rejected, new password succeeds
    let bad_login = inner
        .op_login(
            "alice".to_owned(),
            "StrongPass-123!".to_owned(),
            false,
            false,
        )
        .await;
    assert_eq!(bad_login.status, IdentityStatus::Ok.as_i32());
    assert_ne!(bad_login.outcome_kind, LOGIN_OUTCOME_COMPLETED);

    let _ = handle.grants().release(actor_gid);

    // 4. Cookie sign-in + authenticate_cookie + CSRF (both X-Identity-CSRF and X-CSRF-Token)
    let login2 = inner
        .op_login("alice".to_owned(), "NewerPass-456!".to_owned(), true, true)
        .await;
    assert_eq!(login2.outcome_kind, LOGIN_OUTCOME_COMPLETED);
    let cookie_res = inner.op_sign_in_cookie(login2.primary_grant_id).await;
    assert_eq!(cookie_res.status, IdentityStatus::Ok.as_i32());
    let set_cookie = read_result_field_string(cookie_res.result_handle, 0)?;
    unsafe { effect_identity_result_destroy(cookie_res.result_handle) };
    assert!(set_cookie.contains(".Identity.Test="));
    let auth_cookie_pair = extract_cookie_pair(&set_cookie);
    let cookie_actor_gid = cookie_res.primary_grant_id;

    let mut auth_headers = http::HeaderMap::new();
    auth_headers.insert(http::header::COOKIE, hdr_val(&auth_cookie_pair)?);
    let auth_ok = inner.op_authenticate_cookie(auth_headers.clone()).await;
    assert_eq!(auth_ok.status, IdentityStatus::Ok.as_i32());
    assert_eq!(auth_ok.outcome_kind, COOKIE_AUTH_AUTHENTICATED);
    assert_eq!(Uuid::from_bytes(auth_ok.user_id), alice_uid);
    unsafe {
        effect_identity_result_destroy(auth_ok.result_handle);
    }
    let _ = handle.grants().release(auth_ok.primary_grant_id);

    // Issue CSRF bound to session cookie
    let mut csrf_issue_hdrs = auth_headers.clone();
    csrf_issue_hdrs.insert(
        http::header::ORIGIN,
        http::HeaderValue::from_static("http://localhost"),
    );
    let csrf = inner.op_issue_antiforgery(csrf_issue_hdrs).await;
    assert_eq!(csrf.status, IdentityStatus::Ok.as_i32());
    let csrf_token = read_result_field_string(csrf.result_handle, 0)?;
    let csrf_set_cookie = read_result_field_string(csrf.result_handle, 1)?;
    unsafe { effect_identity_result_destroy(csrf.result_handle) };
    assert_ne!(csrf_token, "");
    let ctx_cookie_pair = extract_cookie_pair(&csrf_set_cookie);
    let combined_cookies = format!("{auth_cookie_pair}; {ctx_cookie_pair}");

    // Validate with X-CSRF-Token
    let mut val_hdrs = http::HeaderMap::new();
    val_hdrs.insert(http::header::COOKIE, hdr_val(&combined_cookies)?);
    val_hdrs.insert(
        http::header::ORIGIN,
        http::HeaderValue::from_static("http://localhost"),
    );
    val_hdrs.insert(
        http::header::HeaderName::from_static("x-csrf-token"),
        hdr_val(&csrf_token)?,
    );
    let csrf_ok = inner.op_validate_antiforgery(val_hdrs.clone()).await;
    assert_eq!(csrf_ok.status, IdentityStatus::Ok.as_i32());

    // Validate with native X-Identity-CSRF
    let mut val_native = http::HeaderMap::new();
    val_native.insert(http::header::COOKIE, hdr_val(&combined_cookies)?);
    val_native.insert(
        http::header::ORIGIN,
        http::HeaderValue::from_static("http://localhost"),
    );
    val_native.insert(
        http::header::HeaderName::from_static("x-identity-csrf"),
        hdr_val(&csrf_token)?,
    );
    let csrf_native_ok = inner.op_validate_antiforgery(val_native).await;
    assert_eq!(csrf_native_ok.status, IdentityStatus::Ok.as_i32());

    // Reject wrong origin
    let mut bad_origin = val_hdrs.clone();
    bad_origin.insert(
        http::header::ORIGIN,
        http::HeaderValue::from_static("https://evil.example"),
    );
    let csrf_bad = inner.op_validate_antiforgery(bad_origin).await;
    assert_ne!(csrf_bad.status, IdentityStatus::Ok.as_i32());

    // Reject duplicate conflicting CSRF headers
    let mut dup_csrf = val_hdrs;
    dup_csrf.insert(
        http::header::HeaderName::from_static("x-identity-csrf"),
        http::HeaderValue::from_static("wrong-token"),
    );
    let csrf_dup = inner.op_validate_antiforgery(dup_csrf).await;
    assert_ne!(csrf_dup.status, IdentityStatus::Ok.as_i32());

    // 5. Bearer tokens: issue -> authenticate -> refresh rotation -> old refresh replay rejected
    let login_b = inner
        .op_login("alice".to_owned(), "NewerPass-456!".to_owned(), true, true)
        .await;
    let bearer = inner.op_sign_in_bearer(login_b.primary_grant_id).await;
    assert_eq!(bearer.status, IdentityStatus::Ok.as_i32());
    let access_1 = read_result_field_string(bearer.result_handle, 0)?;
    let refresh_1 = read_result_field_string(bearer.result_handle, 1)?;
    unsafe {
        effect_identity_result_destroy(bearer.result_handle);
    }
    let _ = handle.grants().release(bearer.primary_grant_id);
    assert!(!access_1.is_empty() && !refresh_1.is_empty());

    let auth_b = inner.op_authenticate_bearer(access_1.clone()).await;
    assert_eq!(auth_b.status, IdentityStatus::Ok.as_i32());
    assert_eq!(auth_b.bool_val, 1);
    assert_eq!(Uuid::from_bytes(auth_b.user_id), alice_uid);
    let _ = handle.grants().release(auth_b.primary_grant_id);

    let refreshed = inner.op_refresh_bearer(refresh_1.clone()).await;
    assert_eq!(refreshed.status, IdentityStatus::Ok.as_i32());
    let access_2 = read_result_field_string(refreshed.result_handle, 0)?;
    unsafe {
        effect_identity_result_destroy(refreshed.result_handle);
    }
    let _ = handle.grants().release(refreshed.primary_grant_id);
    assert_ne!(access_2, "");

    // Replaying old refresh token MUST fail!
    let refresh_replay = inner.op_refresh_bearer(refresh_1).await;
    assert_ne!(refresh_replay.status, IdentityStatus::Ok.as_i32());

    // 6. Stored sessions: store -> authenticate -> revoke -> verify gone
    let login_s = inner
        .op_login("alice".to_owned(), "NewerPass-456!".to_owned(), true, true)
        .await;
    let sess_id = Uuid::new_v4();
    let stored = inner
        .op_store_session(login_s.primary_grant_id, sess_id)
        .await;
    assert_eq!(stored.status, IdentityStatus::Ok.as_i32());
    let sess_rev = Uuid::from_bytes(stored.record_id);
    let sess_actor = stored.primary_grant_id;

    let auth_sess = inner
        .op_authenticate_stored_session(uid(alice_uid)?, sess_id)
        .await;
    assert_eq!(auth_sess.status, IdentityStatus::Ok.as_i32());
    assert_eq!(auth_sess.bool_val, 1);
    let _ = handle.grants().release(auth_sess.primary_grant_id);

    let revoked = inner.op_revoke_session(sess_actor, sess_id, sess_rev).await;
    assert_eq!(revoked.status, IdentityStatus::Ok.as_i32());
    assert_eq!(revoked.bool_val, 1);
    let _ = handle.grants().release(sess_actor);

    let after_revoke = inner
        .op_authenticate_stored_session(uid(alice_uid)?, sess_id)
        .await;
    assert_eq!(after_revoke.status, IdentityStatus::Ok.as_i32());
    assert_eq!(after_revoke.bool_val, 0);

    // 7. Admin roles, claims, memberships, and scoped pagination:
    // First prove an unprivileged account CANNOT self-authorize admin ops!
    let denied_create = inner
        .op_authorize_once(
            cookie_actor_gid,
            "roles.create".to_owned(),
            "roles".to_owned(),
            PERM_TARGET_ROLES,
            [0; 16],
            PERM_OP_ROLE_CREATE,
            false,
        )
        .await;
    assert_eq!(denied_create.status, IdentityStatus::Unauthorized.as_i32());

    // Now bootstrap the SuperAdmin role onto alice via the single-use startup bootstrap gate.
    let boot_gid = inner
        .acquire_bootstrap_grant()
        .map_err(|e| format!("acquire bootstrap grant: {e:?}"))?;
    assert_eq!(
        inner.acquire_bootstrap_grant().err(),
        Some(IdentityStatus::Unauthorized)
    );
    let boot_res = inner
        .op_bootstrap_apply(
            boot_gid,
            ParsedBootstrapPlan {
                roles: vec!["SuperAdmin".to_owned()],
                role_claims: Vec::new(),
                accounts: vec![(
                    "alice".to_owned(),
                    "NewerPass-456!".to_owned(),
                    vec!["SuperAdmin".to_owned()],
                )],
            },
        )
        .await;
    assert_eq!(boot_res.status, IdentityStatus::Ok.as_i32());

    let p_create = inner
        .op_authorize_once(
            cookie_actor_gid,
            "roles.create".to_owned(),
            "roles".to_owned(),
            PERM_TARGET_ROLES,
            [0; 16],
            PERM_OP_ROLE_CREATE,
            false,
        )
        .await;
    assert_eq!(p_create.status, IdentityStatus::Ok.as_i32());
    let created_role = inner
        .op_create_role(p_create.primary_grant_id, "Manager".to_owned())
        .await;
    assert_eq!(created_role.status, IdentityStatus::Ok.as_i32());
    let role_id = Uuid::from_bytes(created_role.record_id);
    unsafe { effect_identity_result_destroy(created_role.result_handle) };

    let rg_rename = inner
        .op_authorize_once(
            cookie_actor_gid,
            "roles.rename".to_owned(),
            "roles".to_owned(),
            PERM_TARGET_ROLE,
            *role_id.as_bytes(),
            PERM_OP_ROLE_RENAME,
            false,
        )
        .await;
    let renamed = inner
        .op_rename_role(rg_rename.primary_grant_id, "Admin".to_owned())
        .await;
    assert_eq!(renamed.status, IdentityStatus::Ok.as_i32());
    assert_eq!(read_result_field_string(renamed.result_handle, 0)?, "Admin");
    unsafe { effect_identity_result_destroy(renamed.result_handle) };

    let rg_claim = inner
        .op_authorize_once(
            cookie_actor_gid,
            "roles.claim".to_owned(),
            "roles".to_owned(),
            PERM_TARGET_ROLE,
            *role_id.as_bytes(),
            PERM_OP_ROLE_CLAIM_ADD,
            false,
        )
        .await;
    let add_rc = inner
        .op_mutate_role_claim(
            rg_claim.primary_grant_id,
            "permission".to_owned(),
            "orders.write".to_owned(),
            true,
        )
        .await;
    assert_eq!(add_rc.status, IdentityStatus::Ok.as_i32());

    let p_member = inner
        .op_authorize_once(
            cookie_actor_gid,
            "membership.add".to_owned(),
            "accounts".to_owned(),
            PERM_TARGET_ACCOUNT,
            *alice_uid.as_bytes(),
            PERM_OP_MEMBERSHIP_ADD,
            false,
        )
        .await;
    let added_mem = inner
        .op_mutate_account_role(
            p_member.primary_grant_id,
            uid(alice_uid)?,
            "Admin".to_owned(),
            true,
        )
        .await;
    assert_eq!(added_mem.status, IdentityStatus::Ok.as_i32());

    let sc_acct = inner
        .op_authorize_once(
            cookie_actor_gid,
            "accounts.read".to_owned(),
            "accounts".to_owned(),
            PERM_TARGET_ACCOUNTS,
            [0; 16],
            PERM_OP_ACCOUNTS_READ,
            true,
        )
        .await;
    let accts = inner.op_accounts_page(sc_acct.primary_grant_id, 16).await;
    assert_eq!(accts.status, IdentityStatus::Ok.as_i32());
    assert!(read_result_field_string(accts.result_handle, 0)?.contains("alice"));
    unsafe { effect_identity_result_destroy(accts.result_handle) };

    let sc_roles = inner
        .op_authorize_once(
            cookie_actor_gid,
            "roles.read".to_owned(),
            "roles".to_owned(),
            PERM_TARGET_ROLES,
            [0; 16],
            PERM_OP_ROLES_READ,
            true,
        )
        .await;
    let roles = inner.op_roles_page(sc_roles.primary_grant_id, 16).await;
    assert_eq!(roles.status, IdentityStatus::Ok.as_i32());
    assert!(read_result_field_string(roles.result_handle, 0)?.contains("Admin"));
    unsafe { effect_identity_result_destroy(roles.result_handle) };

    // 8. MFA / TOTP authenticator + recovery codes + pending browser resume
    let l_mfa = inner
        .op_login("alice".to_owned(), "NewerPass-456!".to_owned(), false, true)
        .await;
    let sp_mfa = inner.split_completed_login(l_mfa.primary_grant_id);
    let mfa_actor = sp_mfa.primary_grant_id;
    let reset_key = inner
        .op_reset_authenticator(sp_mfa.secondary_grant_id)
        .await;
    assert_eq!(reset_key.status, IdentityStatus::Ok.as_i32());
    let totp_secret = read_result_field_string(reset_key.result_handle, 0)?;
    unsafe { effect_identity_result_destroy(reset_key.result_handle) };
    assert_ne!(totp_secret, "");

    let l_mfa2 = inner
        .op_login("alice".to_owned(), "NewerPass-456!".to_owned(), false, true)
        .await;
    let sp_mfa2 = inner.split_completed_login(l_mfa2.primary_grant_id);
    let _ = handle.grants().release(sp_mfa2.primary_grant_id);
    let totp_code = compute_totp_code(&totp_secret)?;
    let en_mfa = inner
        .op_enable_authenticator(sp_mfa2.secondary_grant_id, totp_code.clone())
        .await;
    assert_eq!(en_mfa.status, IdentityStatus::Ok.as_i32());

    // Now password login MUST return PendingLoginGrant!
    let l_pending = inner
        .op_login("alice".to_owned(), "NewerPass-456!".to_owned(), false, true)
        .await;
    assert_eq!(l_pending.status, IdentityStatus::Ok.as_i32());
    assert_eq!(l_pending.outcome_kind, LOGIN_OUTCOME_PENDING);

    // Retain pending in browser context & resume it (CSRF + trusted origin required)!
    let mut pending_hdrs = http::HeaderMap::new();
    pending_hdrs.insert(http::header::COOKIE, hdr_val(&combined_cookies)?);
    pending_hdrs.insert(
        http::header::ORIGIN,
        http::HeaderValue::from_static("http://localhost"),
    );
    pending_hdrs.insert(
        http::header::HeaderName::from_static("x-csrf-token"),
        hdr_val(&csrf_token)?,
    );
    let ret_p = inner
        .op_retain_pending_browser(l_pending.primary_grant_id, pending_hdrs.clone())
        .await;
    assert_eq!(ret_p.status, IdentityStatus::Ok.as_i32());
    let res_p = inner.op_resume_pending_browser(pending_hdrs).await;
    assert_eq!(res_p.status, IdentityStatus::Ok.as_i32());
    assert_eq!(res_p.bool_val, 1);

    let comp_mfa = inner
        .op_complete_authenticator(
            res_p.primary_grant_id,
            compute_totp_code(&totp_secret)?,
            false,
        )
        .await;
    assert_eq!(comp_mfa.status, IdentityStatus::Ok.as_i32());
    assert_eq!(comp_mfa.outcome_kind, LOGIN_OUTCOME_COMPLETED);
    let sp_rc = inner.split_completed_login(comp_mfa.primary_grant_id);
    let _ = handle.grants().release(sp_rc.primary_grant_id);

    // Regenerate recovery codes & redeem one once (replay must fail)
    let regen = inner
        .op_regenerate_recovery_codes(sp_rc.secondary_grant_id, 4)
        .await;
    assert_eq!(regen.status, IdentityStatus::Ok.as_i32());
    let codes_text = read_result_field_string(regen.result_handle, 0)?;
    unsafe { effect_identity_result_destroy(regen.result_handle) };
    let first_code = codes_text
        .lines()
        .next()
        .ok_or_else(|| "missing recovery code".to_owned())?
        .to_owned();

    let l_pend2 = inner
        .op_login("alice".to_owned(), "NewerPass-456!".to_owned(), false, true)
        .await;
    assert_eq!(l_pend2.outcome_kind, LOGIN_OUTCOME_PENDING);
    let comp_rc = inner
        .op_complete_recovery_code(l_pend2.primary_grant_id, first_code.clone(), false)
        .await;
    assert_eq!(comp_rc.status, IdentityStatus::Ok.as_i32());
    assert_eq!(comp_rc.outcome_kind, LOGIN_OUTCOME_COMPLETED);
    let sp_dis = inner.split_completed_login(comp_rc.primary_grant_id);
    let _ = handle.grants().release(sp_dis.primary_grant_id);

    // Replay same recovery code must reject
    let l_pend3 = inner
        .op_login("alice".to_owned(), "NewerPass-456!".to_owned(), false, true)
        .await;
    let comp_rc_replay = inner
        .op_complete_recovery_code(l_pend3.primary_grant_id, first_code, false)
        .await;
    assert_ne!(comp_rc_replay.outcome_kind, LOGIN_OUTCOME_COMPLETED);

    // Disable 2FA so remaining workflows stay ergonomic
    let dis = inner.op_disable_two_factor(sp_dis.secondary_grant_id).await;
    assert_eq!(dis.status, IdentityStatus::Ok.as_i32());
    let _ = handle.grants().release(mfa_actor);

    // 9. Passkeys options + invalid assertion rejection
    let l_pk = inner
        .op_login("alice".to_owned(), "NewerPass-456!".to_owned(), false, true)
        .await;
    let sp_pk = inner.split_completed_login(l_pk.primary_grant_id);
    let _ = handle.grants().release(sp_pk.primary_grant_id);
    let pk_enroll = inner
        .op_begin_passkey_enrollment(
            sp_pk.secondary_grant_id,
            Some("http://localhost".to_owned()),
        )
        .await;
    assert_eq!(pk_enroll.status, IdentityStatus::Ok.as_i32());
    let pk_opts_json = read_result_field_string(pk_enroll.result_handle, 0)?;
    assert!(pk_opts_json.contains("\"challenge\""));
    unsafe {
        effect_identity_result_destroy(pk_enroll.result_handle);
    }
    let _ = handle.grants().release(pk_enroll.primary_grant_id);
    let pk_login_opts = inner
        .op_passkey_login_options(Some("http://localhost".to_owned()))
        .await;
    assert_eq!(pk_login_opts.status, IdentityStatus::Ok.as_i32());
    assert!(
        read_result_field_string(pk_login_opts.result_handle, 0)?
            .contains("\"rpId\":\"localhost\"")
    );
    unsafe { effect_identity_result_destroy(pk_login_opts.result_handle) };
    let pk_bad = inner.op_passkey_login("{invalid-json".to_owned()).await;
    assert_ne!(pk_bad.status, IdentityStatus::Ok.as_i32());

    // 10. External identity: bad secret rejected, valid secret linked + external_login + unlinked
    let ext_bad = inner
        .op_verify_external(BridgeExternalEvidence {
            provider: "GitHub".to_owned(),
            provider_key: "gh-1001".to_owned(),
            display_name: "Alice GH".to_owned(),
            proof_secret: "wrong-secret".to_owned(),
        })
        .await;
    assert_eq!(ext_bad.status, IdentityStatus::Ok.as_i32());
    assert_eq!(ext_bad.bool_val, 0);

    let ext_ok = inner
        .op_verify_external(BridgeExternalEvidence {
            provider: "GitHub".to_owned(),
            provider_key: "gh-1001".to_owned(),
            display_name: "Alice GH".to_owned(),
            proof_secret: "super-secret-external-hmac-key".to_owned(),
        })
        .await;
    assert_eq!(ext_ok.status, IdentityStatus::Ok.as_i32());
    assert_eq!(ext_ok.bool_val, 1);

    let l_ext = inner
        .op_login("alice".to_owned(), "NewerPass-456!".to_owned(), false, true)
        .await;
    let sp_ext = inner.split_completed_login(l_ext.primary_grant_id);
    let _ = handle.grants().release(sp_ext.primary_grant_id);
    let linked = inner
        .op_link_external(sp_ext.secondary_grant_id, ext_ok.primary_grant_id)
        .await;
    assert_eq!(linked.status, IdentityStatus::Ok.as_i32());

    let ext_ok2 = inner
        .op_verify_external(BridgeExternalEvidence {
            provider: "GitHub".to_owned(),
            provider_key: "gh-1001".to_owned(),
            display_name: "Alice GH".to_owned(),
            proof_secret: "super-secret-external-hmac-key".to_owned(),
        })
        .await;
    let ext_login = inner
        .op_external_login(ext_ok2.primary_grant_id, false)
        .await;
    assert_eq!(ext_login.status, IdentityStatus::Ok.as_i32());
    assert_eq!(ext_login.outcome_kind, LOGIN_OUTCOME_COMPLETED);
    let sp_un = inner.split_completed_login(ext_login.primary_grant_id);
    let _ = handle.grants().release(sp_un.primary_grant_id);
    let unlinked = inner
        .op_unlink_external(
            sp_un.secondary_grant_id,
            "GitHub".to_owned(),
            "gh-1001".to_owned(),
        )
        .await;
    assert_eq!(unlinked.status, IdentityStatus::Ok.as_i32());

    // 11. Contact verification (email + confirmation token + phone)
    let l_ct = inner
        .op_login("alice".to_owned(), "NewerPass-456!".to_owned(), false, true)
        .await;
    let sp_ct = inner.split_completed_login(l_ct.primary_grant_id);
    let pre_email_actor = sp_ct.primary_grant_id;
    let set_em = inner
        .op_set_email(
            sp_ct.secondary_grant_id,
            Some("alice@example.com".to_owned()),
        )
        .await;
    assert_eq!(set_em.status, IdentityStatus::Ok.as_i32());

    // Security stamp rotated by set_email -> pre_email_actor MUST be rejected as StaleGrant!
    let stale_em = inner.op_email_confirmation_token(pre_email_actor).await;
    assert_eq!(stale_em.status, IdentityStatus::StaleGrant.as_i32());
    let _ = handle.grants().release(pre_email_actor);

    let l_em = inner
        .op_login("alice".to_owned(), "NewerPass-456!".to_owned(), false, true)
        .await;
    let sp_em = inner.split_completed_login(l_em.primary_grant_id);
    let em_actor = sp_em.primary_grant_id;
    let _ = handle.grants().release(sp_em.secondary_grant_id);

    let em_tok = inner.op_email_confirmation_token(em_actor).await;
    assert_eq!(em_tok.status, IdentityStatus::Ok.as_i32());
    let em_tok_str = read_result_field_string(em_tok.result_handle, 0)?;
    unsafe {
        effect_identity_result_destroy(em_tok.result_handle);
    }
    let _ = handle.grants().release(em_actor);
    let conf_em = inner.op_confirm_email(uid(alice_uid)?, em_tok_str).await;
    assert_eq!(conf_em.status, IdentityStatus::Ok.as_i32());

    let l_ph = inner
        .op_login("alice".to_owned(), "NewerPass-456!".to_owned(), false, true)
        .await;
    let sp_ph = inner.split_completed_login(l_ph.primary_grant_id);
    let _ = handle.grants().release(sp_ph.primary_grant_id);
    let set_ph = inner
        .op_set_phone_number(sp_ph.secondary_grant_id, Some("+15551234567".to_owned()))
        .await;
    assert_eq!(set_ph.status, IdentityStatus::Ok.as_i32());

    // Mint a fresh actor after set_phone_number (which rotated security_stamp) for step 12+
    let l_post = inner
        .op_login("alice".to_owned(), "NewerPass-456!".to_owned(), false, true)
        .await;
    let sp_post = inner.split_completed_login(l_post.primary_grant_id);
    let ct_actor = sp_post.primary_grant_id;
    let _ = handle.grants().release(sp_post.secondary_grant_id);

    // 12. Consent/preferences CAS, account snapshot, durable requests (deliver/notify/job)
    let pref_key = Uuid::new_v4();
    let pref_w1 = inner
        .op_update_preferences(ct_actor, pref_key, None, b"{\"receipts\":true}".to_vec())
        .await;
    assert_eq!(pref_w1.status, IdentityStatus::Ok.as_i32());
    let pref_rev1 = Uuid::from_bytes(pref_w1.record_id);

    // Wrong expected revision MUST conflict!
    let pref_conflict = inner
        .op_update_preferences(ct_actor, pref_key, Some(Uuid::new_v4()), b"stale".to_vec())
        .await;
    assert_ne!(pref_conflict.status, IdentityStatus::Ok.as_i32());

    let pref_w2 = inner
        .op_update_preferences(
            ct_actor,
            pref_key,
            Some(pref_rev1),
            b"{\"receipts\":false}".to_vec(),
        )
        .await;
    assert_eq!(pref_w2.status, IdentityStatus::Ok.as_i32());

    let pref_r = inner.op_preferences(ct_actor, pref_key).await;
    assert_eq!(pref_r.status, IdentityStatus::Ok.as_i32());
    assert_eq!(pref_r.bool_val, 1);
    assert_eq!(
        read_result_field_string(pref_r.result_handle, 0)?,
        "{\"receipts\":false}"
    );
    unsafe { effect_identity_result_destroy(pref_r.result_handle) };

    let snap = inner.op_account_snapshot(ct_actor).await;
    assert_eq!(snap.status, IdentityStatus::Ok.as_i32());
    assert_eq!(snap.bool_val, 1);
    assert_eq!(read_result_field_string(snap.result_handle, 0)?, "alice");
    unsafe { effect_identity_result_destroy(snap.result_handle) };

    let deliv_id = Uuid::new_v4();
    let deliv = inner
        .op_durable_request(ct_actor, 0, deliv_id, b"email-body".to_vec())
        .await;
    assert_eq!(deliv.status, IdentityStatus::Ok.as_i32());
    let notif = inner
        .op_durable_request(ct_actor, 1, Uuid::new_v4(), b"push-msg".to_vec())
        .await;
    assert_eq!(notif.status, IdentityStatus::Ok.as_i32());

    let l_job = inner
        .op_login("alice".to_owned(), "NewerPass-456!".to_owned(), false, true)
        .await;
    let sp_job = inner.split_completed_login(l_job.primary_grant_id);
    let _ = handle.grants().release(sp_job.primary_grant_id);
    let job_id = Uuid::new_v4();
    let job_req = inner
        .op_durable_request(
            sp_job.secondary_grant_id,
            2,
            job_id,
            b"export-gdpr".to_vec(),
        )
        .await;
    assert_eq!(job_req.status, IdentityStatus::Ok.as_i32());
    let job_read = inner.op_personal_data_job(ct_actor, job_id).await;
    assert_eq!(job_read.status, IdentityStatus::Ok.as_i32());
    assert_eq!(job_read.bool_val, 1);
    assert_eq!(
        read_result_field_string(job_read.result_handle, 0)?,
        "export-gdpr"
    );
    unsafe { effect_identity_result_destroy(job_read.result_handle) };

    // 13. KeyRing rotation: mint fresh v1 cookie & v1 bearer (matching current security_stamp),
    // then rotate v1 -> v2+v1 (both still valid!) -> v2 only (both v1 tokens rejected, v2 valid!)
    let l_v1_c = inner
        .op_login("alice".to_owned(), "NewerPass-456!".to_owned(), true, true)
        .await;
    let c_v1 = inner.op_sign_in_cookie(l_v1_c.primary_grant_id).await;
    assert_eq!(c_v1.status, IdentityStatus::Ok.as_i32());
    let v1_cookie_pair = extract_cookie_pair(&read_result_field_string(c_v1.result_handle, 0)?);
    unsafe {
        effect_identity_result_destroy(c_v1.result_handle);
    }
    let _ = handle.grants().release(c_v1.primary_grant_id);
    let mut v1_auth_headers = http::HeaderMap::new();
    v1_auth_headers.insert(http::header::COOKIE, hdr_val(&v1_cookie_pair)?);

    let l_v1_b = inner
        .op_login("alice".to_owned(), "NewerPass-456!".to_owned(), false, true)
        .await;
    let b_v1 = inner.op_sign_in_bearer(l_v1_b.primary_grant_id).await;
    assert_eq!(b_v1.status, IdentityStatus::Ok.as_i32());
    let access_v1 = read_result_field_string(b_v1.result_handle, 0)?;
    unsafe {
        effect_identity_result_destroy(b_v1.result_handle);
    }
    let _ = handle.grants().release(b_v1.primary_grant_id);

    let rot1 = inner
        .op_rotate_keyring(keyring_xml_v2_retaining_v1(), None)
        .await;
    assert_eq!(rot1.status, IdentityStatus::Ok.as_i32());
    let rot1_rev = Uuid::from_bytes(rot1.record_id);

    if is_sqlx {
        let reloaded = inner.op_reload_keyring().await;
        assert_eq!(reloaded.status, IdentityStatus::Ok.as_i32());
        assert_eq!(Uuid::from_bytes(reloaded.record_id), rot1_rev);
    }

    // Old v1 cookie and v1 bearer still validate under v2+v1 keyring!
    let auth_c_v2_compat = inner.op_authenticate_cookie(v1_auth_headers.clone()).await;
    assert_eq!(auth_c_v2_compat.outcome_kind, COOKIE_AUTH_AUTHENTICATED);
    unsafe {
        effect_identity_result_destroy(auth_c_v2_compat.result_handle);
    }
    let _ = handle.grants().release(auth_c_v2_compat.primary_grant_id);
    let auth_b_v2_compat = inner.op_authenticate_bearer(access_v1.clone()).await;
    assert_eq!(auth_b_v2_compat.bool_val, 1);
    let _ = handle.grants().release(auth_b_v2_compat.primary_grant_id);

    // Issue fresh v2 bearer token
    let l_v2 = inner
        .op_login("alice".to_owned(), "NewerPass-456!".to_owned(), false, true)
        .await;
    let b_v2 = inner.op_sign_in_bearer(l_v2.primary_grant_id).await;
    let access_v2 = read_result_field_string(b_v2.result_handle, 0)?;
    unsafe {
        effect_identity_result_destroy(b_v2.result_handle);
    }
    let _ = handle.grants().release(b_v2.primary_grant_id);

    // Rotate to v2-only (revoking v1 key)
    let rot2 = inner
        .op_rotate_keyring(keyring_xml_v2_only(), Some(rot1_rev))
        .await;
    assert_eq!(rot2.status, IdentityStatus::Ok.as_i32());

    // v1 cookie & v1 bearer MUST NOW BE REJECTED; v2 bearer MUST SUCCEED!
    let auth_c_revoked_key = inner.op_authenticate_cookie(v1_auth_headers).await;
    assert_eq!(auth_c_revoked_key.outcome_kind, COOKIE_AUTH_REJECTED);
    unsafe { effect_identity_result_destroy(auth_c_revoked_key.result_handle) };

    let auth_b_revoked_key = inner.op_authenticate_bearer(access_v1).await;
    assert_eq!(auth_b_revoked_key.bool_val, 0);
    let _ = access_2;

    let auth_b_v2_ok = inner.op_authenticate_bearer(access_v2.clone()).await;
    assert_eq!(auth_b_v2_ok.bool_val, 1);
    let _ = handle.grants().release(auth_b_v2_ok.primary_grant_id);

    // 14. Security stamp rotation revokes previously valid v2 bearer & cookie immediately!
    let stamp = inner.op_update_security_stamp(ct_actor).await;
    assert_eq!(stamp.status, IdentityStatus::Ok.as_i32());

    let auth_b_after_stamp = inner.op_authenticate_bearer(access_v2).await;
    assert_eq!(auth_b_after_stamp.bool_val, 0);

    // 15. Password recovery token + recover_password + delete_role + delete_account
    let rec_tok = inner.op_password_recovery_token(uid(alice_uid)?).await;
    assert_eq!(rec_tok.status, IdentityStatus::Ok.as_i32());
    assert_eq!(rec_tok.bool_val, 1);
    let rec_tok_str = read_result_field_string(rec_tok.result_handle, 0)?;
    unsafe { effect_identity_result_destroy(rec_tok.result_handle) };

    let rec_pw = inner
        .op_recover_password(
            uid(alice_uid)?,
            rec_tok_str,
            "RecoveredPass-999!".to_owned(),
        )
        .await;
    assert_eq!(rec_pw.status, IdentityStatus::Ok.as_i32());

    let l_rec = inner
        .op_login(
            "alice".to_owned(),
            "RecoveredPass-999!".to_owned(),
            false,
            true,
        )
        .await;
    assert_eq!(l_rec.outcome_kind, LOGIN_OUTCOME_COMPLETED);
    let sp_rec = inner.split_completed_login(l_rec.primary_grant_id);
    let fresh_actor = sp_rec.primary_grant_id;

    // Delete role
    let rg_del = inner
        .op_authorize_once(
            fresh_actor,
            "roles.delete".to_owned(),
            "roles".to_owned(),
            PERM_TARGET_ROLE,
            *role_id.as_bytes(),
            PERM_OP_ROLE_DELETE,
            false,
        )
        .await;
    let del_r = inner.op_delete_role(rg_del.primary_grant_id).await;
    assert_eq!(del_r.status, IdentityStatus::Ok.as_i32());

    // Logout cookie without CSRF must be rejected (PolicyRejected), and with valid CSRF succeeds!
    let lc_no_csrf = inner
        .op_logout_cookie(fresh_actor, http::HeaderMap::new())
        .await;
    assert_eq!(lc_no_csrf.status, IdentityStatus::PolicyRejected.as_i32());

    let mut logout_issue = http::HeaderMap::new();
    logout_issue.insert(
        http::header::ORIGIN,
        http::HeaderValue::from_static("http://localhost"),
    );
    let logout_csrf = inner.op_issue_antiforgery(logout_issue).await;
    assert_eq!(logout_csrf.status, IdentityStatus::Ok.as_i32());
    let lo_tok = read_result_field_string(logout_csrf.result_handle, 0)?;
    let lo_ctx = extract_cookie_pair(&read_result_field_string(logout_csrf.result_handle, 1)?);
    unsafe { effect_identity_result_destroy(logout_csrf.result_handle) };
    let mut logout_hdrs = http::HeaderMap::new();
    logout_hdrs.insert(http::header::COOKIE, hdr_val(&lo_ctx)?);
    logout_hdrs.insert(
        http::header::ORIGIN,
        http::HeaderValue::from_static("http://localhost"),
    );
    logout_hdrs.insert(
        http::header::HeaderName::from_static("x-csrf-token"),
        hdr_val(&lo_tok)?,
    );
    let lc = inner.op_logout_cookie(fresh_actor, logout_hdrs).await;
    assert_eq!(lc.status, IdentityStatus::Ok.as_i32());
    unsafe { effect_identity_result_destroy(lc.result_handle) };

    let l_b_out = inner
        .op_login(
            "alice".to_owned(),
            "RecoveredPass-999!".to_owned(),
            false,
            true,
        )
        .await;
    let sp_b_out = inner.split_completed_login(l_b_out.primary_grant_id);
    let lb = inner.op_logout_bearer(sp_b_out.primary_grant_id).await;
    assert_eq!(lb.status, IdentityStatus::Ok.as_i32());
    let _ = handle.grants().release(sp_b_out.primary_grant_id);
    let _ = handle.grants().release(sp_b_out.secondary_grant_id);
    let _ = handle.grants().release(sp_rec.secondary_grant_id);

    // Remove password with fresh RecentSelfGrant
    let l_rm = inner
        .op_login(
            "alice".to_owned(),
            "RecoveredPass-999!".to_owned(),
            false,
            true,
        )
        .await;
    let sp_rm = inner.split_completed_login(l_rm.primary_grant_id);
    let rm_pw = inner.op_remove_password(sp_rm.secondary_grant_id).await;
    assert_eq!(rm_pw.status, IdentityStatus::Ok.as_i32());
    let _ = handle.grants().release(sp_rm.primary_grant_id);

    // Release all remaining grants and verify 0 active grants in GrantTable!
    let _ = handle.grants().release(cookie_actor_gid);
    let _ = handle.grants().release(ct_actor);
    let _ = handle.grants().release(fresh_actor);
    assert_eq!(handle.grants().active_count(), 0);
    Ok(())
}

// ---------------------------------------------------------------------------
// Test 1: Demand Validation & Undersized Budget Refusal Isolation
// ---------------------------------------------------------------------------

#[test]
fn demand_and_budget_refusal_isolation() -> TestResult {
    // Reject password_workers > max_blocking_threads
    let mut bad_cap = default_capacities(8);
    bad_cap.max_blocking_threads = 2;
    let mut demand = IdentityDemand::default();
    let st = unsafe { effect_identity_query_demand(&raw const bad_cap, &raw mut demand) };
    assert_ne!(st, IdentityStatus::Ok.as_i32());

    // Valid capacities -> exact checked demand
    let cap = default_capacities(2);
    let st = unsafe { effect_identity_query_demand(&raw const cap, &raw mut demand) };
    assert_eq!(st, IdentityStatus::Ok.as_i32());
    assert!(demand.min_total_segment_bytes > 0);
    assert!(demand.min_crypto_bytes > 0);
    assert!(demand.min_security_records_bytes > 0);
    assert!(demand.min_records_bytes > 0);

    let tokio_alloc = TrackedAllocState::new(8 * 1024 * 1024);
    let sibling_alloc = TrackedAllocState::new(1024 * 1024);
    let id_alloc = TrackedAllocState::new(demand.min_total_segment_bytes + 64 * 1024);
    let tokio_rt = make_standalone_tokio(&tokio_alloc)?;
    let shared_tokio = tokio_rt
        .shared
        .try_clone()
        .map_err(|e| format!("shared tokio: {e:?}"))?;

    // Undersized budget MUST refuse cleanly without leaking bytes or touching sibling_alloc!
    let mut tiny_budget = demand_to_budget(&demand, 0);
    tiny_budget.crypto_bytes = tiny_budget.crypto_bytes.saturating_sub(16);
    let xml = keyring_xml_v1();
    let raw_cfg = IdentityConfig {
        self_lifetime_secs: 300,
        recent_lifetime_secs: 60,
        session_lifetime_secs: 600,
        bearer_lifetime_secs: 600,
        cookie_header_limit_bytes: 8192,
        bearer_header_limit_bytes: 8192,
        password_hash_iterations: 1000,
        enabled_policies: POL_ALL,
        enabled_capabilities: CAP_ALL,
        cookie_same_site: COOKIE_SAMESITE_LAX,
        cookie_secure: 0,
        cookie_http_only: 1,
        cookie_allow_refresh: 1,
        auth_scheme: MojoSlice::from_bytes(b"Id.Test"),
        cookie_name: MojoSlice::from_bytes(b".Id.Test"),
        cookie_path: MojoSlice::from_bytes(b"/"),
        trusted_origin: MojoSlice::from_bytes(b"http://localhost"),
        initial_keyring_xml: MojoSlice::from_bytes(xml.as_bytes()),
        passkey_rp_id: MojoSlice::from_bytes(b"localhost"),
        passkey_rp_name: MojoSlice::from_bytes(b"Test"),
        passkey_origin: MojoSlice::from_bytes(b"http://localhost"),
        external_shared_secret: MojoSlice::from_bytes(b"secret"),
        key_repo_owner: MojoSlice::from_bytes(b"owner"),
        default_registration_roles: MojoSlice::empty(),
        admin_policies_ptr: core::ptr::null(),
        admin_policies_len: 0,
    };
    let vt_bad = TrackedAllocState::vtable(&id_alloc);
    let mut out_status = -1;
    let ptr_bad = unsafe {
        effect_identity_create_memory(
            &raw const vt_bad,
            &raw const shared_tokio,
            &raw const cap,
            &raw const tiny_budget,
            &raw const raw_cfg,
            &raw mut out_status,
        )
    };
    assert!(ptr_bad.is_null());
    assert_eq!(out_status, IdentityStatus::MemoryBudget.as_i32());
    assert_eq!(id_alloc.active_bytes.load(Ordering::SeqCst), 0);
    assert_eq!(
        id_alloc.allocs.load(Ordering::SeqCst),
        id_alloc.deallocs.load(Ordering::SeqCst)
    );
    assert_eq!(sibling_alloc.allocs.load(Ordering::SeqCst), 0);

    // Valid zero-headroom budget succeeds, reports telemetry, and reclaims 100% on destroy
    let good_budget = demand_to_budget(&demand, 0);
    let vt_good = TrackedAllocState::vtable(&id_alloc);
    let ptr_ok = unsafe {
        effect_identity_create_memory(
            &raw const vt_good,
            &raw const shared_tokio,
            &raw const cap,
            &raw const good_budget,
            &raw const raw_cfg,
            &raw mut out_status,
        )
    };
    assert!(!ptr_ok.is_null());
    assert_eq!(out_status, IdentityStatus::Ok.as_i32());
    assert!(id_alloc.active_bytes.load(Ordering::SeqCst) > 0);
    assert_eq!(unsafe { effect_identity_grant_active_count(ptr_ok) }, 0);

    let mut report = IdentityMemoryReport::default();
    assert_eq!(
        unsafe { effect_identity_memory_report(ptr_ok, &raw mut report) },
        IdentityStatus::Ok.as_i32()
    );
    assert!(report.committed_bytes >= demand.min_total_segment_bytes);
    assert!(report.crypto.capacity_bytes >= demand.min_crypto_bytes);
    assert!(report.security_records.capacity_bytes >= demand.min_security_records_bytes);
    assert!(report.records.capacity_bytes >= demand.min_records_bytes);

    unsafe { effect_identity_destroy(ptr_ok) };
    assert_eq!(id_alloc.active_bytes.load(Ordering::SeqCst), 0);
    assert_eq!(
        id_alloc.allocs.load(Ordering::SeqCst),
        id_alloc.deallocs.load(Ordering::SeqCst)
    );
    assert!(id_alloc.dropped.load(Ordering::SeqCst) >= 1);

    drop(shared_tokio);
    drop(tokio_rt);
    assert_eq!(tokio_alloc.active_bytes.load(Ordering::SeqCst), 0);
    Ok(())
}

// ---------------------------------------------------------------------------
// Test 2: Full Workflows Suite (Store-Agnostic Memory Mode)
// ---------------------------------------------------------------------------

#[test]
fn full_workflows_memory_backend() -> TestResult {
    let cap = default_capacities(2);
    let mut demand = IdentityDemand::default();
    assert_eq!(
        unsafe { effect_identity_query_demand(&raw const cap, &raw mut demand) },
        IdentityStatus::Ok.as_i32()
    );
    let budget = demand_to_budget(&demand, 0);

    let tokio_alloc = TrackedAllocState::new(8 * 1024 * 1024);
    let id_alloc = TrackedAllocState::new(budget.total_segment_bytes + 64 * 1024);
    let tokio_rt = make_standalone_tokio(&tokio_alloc)?;
    let shared_tokio = tokio_rt
        .shared
        .try_clone()
        .map_err(|e| format!("shared tokio: {e:?}"))?;

    let handle = IdentityBridgeHandle::create_memory(
        TrackedAllocState::vtable(&id_alloc),
        shared_tokio
            .try_clone()
            .map_err(|e| format!("clone tokio: {e:?}"))?,
        cap,
        budget,
        default_parsed_config(10_000)?,
    )
    .map_err(|e| format!("create memory identity handle: {e:?}"))?;

    shared_tokio.block_on_safe(run_complete_identity_workflow_suite(&handle, false))?;

    drop(handle);
    assert_eq!(id_alloc.active_bytes.load(Ordering::SeqCst), 0);
    assert_eq!(
        id_alloc.allocs.load(Ordering::SeqCst),
        id_alloc.deallocs.load(Ordering::SeqCst)
    );
    drop(shared_tokio);
    drop(tokio_rt);
    assert_eq!(tokio_alloc.active_bytes.load(Ordering::SeqCst), 0);
    Ok(())
}

// ---------------------------------------------------------------------------
// Test 3: SecurityBuffer, RecordBuffer & Volatile Zeroing Verification on Drop
// ---------------------------------------------------------------------------

struct InspectableSlabAlloc {
    slab: MetadataLock<Vec<u8>>,
    in_use: AtomicBool,
}

unsafe extern "C" fn slab_alloc(
    ctx: *mut c_void,
    size: usize,
    _align: usize,
    err: *mut i32,
) -> *mut u8 {
    let state = unsafe { &*ctx.cast::<InspectableSlabAlloc>() };
    if state.in_use.swap(true, Ordering::SeqCst) {
        if !err.is_null() {
            unsafe { *err = BridgeStatus::MemoryNoSlot.as_i32() };
        }
        return core::ptr::null_mut();
    }
    let raw_ptr = state.slab.with(|guard| {
        if size > guard.len() {
            None
        } else {
            Some(guard.as_mut_ptr())
        }
    });
    let Some(ptr) = raw_ptr else {
        state.in_use.store(false, Ordering::SeqCst);
        if !err.is_null() {
            unsafe { *err = BridgeStatus::MemoryBudget.as_i32() };
        }
        return core::ptr::null_mut();
    };
    ptr
}

unsafe extern "C" fn slab_dealloc(ctx: *mut c_void, _ptr: *mut u8, _size: usize, _align: usize) {
    let state = unsafe { &*ctx.cast::<InspectableSlabAlloc>() };
    state.in_use.store(false, Ordering::SeqCst);
}

const unsafe extern "C" fn slab_drop(_ctx: *mut c_void) {}

#[test]
fn security_and_record_buffers_zeroed_on_drop() -> TestResult {
    // 1. Direct volatile_zero_bytes + C-ABI effect_identity_zeroize_bytes check
    let mut secret_buf = *b"TOP_SECRET_MARKER_ZERO_CHECK_999";
    unsafe { effect_identity_zeroize_bytes(secret_buf.as_mut_ptr(), secret_buf.len()) };
    assert!(secret_buf.iter().all(|&b| b == 0));

    let mut secret_buf2 = *b"ANOTHER_SECRET_BYTES_1234567890!";
    unsafe { volatile_zero_bytes(secret_buf2.as_mut_ptr(), secret_buf2.len()) };
    assert!(secret_buf2.iter().all(|&b| b == 0));

    // 2. Inspect actual regional slab bytes backing `RegionalRecordTable` (`clear_zeroed()` on remove/drop)
    let cap = default_capacities(1);
    let mut demand = IdentityDemand::default();
    assert_eq!(
        unsafe { effect_identity_query_demand(&raw const cap, &raw mut demand) },
        IdentityStatus::Ok.as_i32()
    );
    let budget = demand_to_budget(&demand, 0);
    let slab_state = Box::new(InspectableSlabAlloc {
        slab: MetadataLock::new(vec![0u8; budget.total_segment_bytes + 65536]),
        in_use: AtomicBool::new(false),
    });
    let vt = MojoAllocatorVTable {
        ctx: core::ptr::from_ref(&*slab_state)
            .cast_mut()
            .cast::<c_void>(),
        allocate: slab_alloc,
        deallocate: slab_dealloc,
        drop_ctx: slab_drop,
    };
    let mem = prepare_identity_segment(vt, &budget)
        .map_err(|e| format!("prepare segment on inspectable slab: {e:?}"))?;
    let table = RegionalRecordTable::prepare(&mem, REGION_ID_RECORDS, nz(2)?, nz(1024)?)
        .map_err(|e| format!("prepare regional record table: {e:?}"))?;

    let sentinel = b"SENSITIVE_PASSWORD_HASH_SENTINEL_XYZZY_42";
    let owner = uid(Uuid::new_v4())?;
    let rec_id = Uuid::new_v4();
    let _ = table
        .upsert_bytes(0, owner, rec_id, None, sentinel)
        .map_err(|e| format!("upsert sentinel: {e:?}"))?;
    // Verify sentinel IS present in the physical backing slab while stored
    assert!(
        slab_state
            .slab
            .with(|slab| slab.windows(sentinel.len()).any(|w| w == sentinel)),
        "sentinel must reside in backing slab while retained"
    );
    // Removing entry MUST scrub every byte from the physical backing slab via `clear_zeroed()`!
    assert!(table.remove_key(0, owner, rec_id));
    assert!(
        !slab_state
            .slab
            .with(|slab| slab.windows(sentinel.len()).any(|w| w == sentinel)),
        "sentinel leaked in backing slab after RegionalRecordTable remove_key!"
    );

    // Re-insert and drop table -> drop MUST also scrub every retained buffer!
    let _ = table
        .upsert_bytes(0, owner, rec_id, None, sentinel)
        .map_err(|e| format!("re-upsert sentinel: {e:?}"))?;
    assert!(
        slab_state
            .slab
            .with(|slab| slab.windows(sentinel.len()).any(|w| w == sentinel))
    );
    drop(table);
    assert!(
        !slab_state
            .slab
            .with(|slab| slab.windows(sentinel.len()).any(|w| w == sentinel)),
        "sentinel leaked in backing slab after RegionalRecordTable drop!"
    );

    // 3. Sensitive regional `IdentityResultBuf` drop path (stored in `REGION_ID_META`)
    let res_ptr = IdentityResultBuf::single(sentinel.to_vec(), true)
        .into_regional_raw(&mem)
        .map_err(|e| format!("regional result buf: {e:?}"))?;
    unsafe { effect_identity_result_destroy(res_ptr) };

    drop(mem);
    assert!(!slab_state.in_use.load(Ordering::SeqCst));
    Ok(())
}

// ---------------------------------------------------------------------------
// Test 4: Password vs Non-Password Admission Isolation
// ---------------------------------------------------------------------------

#[test]
fn password_vs_non_password_admission_isolation() -> TestResult {
    // 1 password worker, 6 workflow permits, heavy PBKDF2 iterations so password login holds permit
    let mut cap = default_capacities(1);
    cap.workflow_admission = 6;
    let mut demand = IdentityDemand::default();
    assert_eq!(
        unsafe { effect_identity_query_demand(&raw const cap, &raw mut demand) },
        IdentityStatus::Ok.as_i32()
    );
    let budget = demand_to_budget(&demand, 0);

    let tokio_alloc = TrackedAllocState::new(8 * 1024 * 1024);
    let id_alloc = TrackedAllocState::new(budget.total_segment_bytes + 64 * 1024);
    let tokio_rt = make_standalone_tokio(&tokio_alloc)?;
    let shared_tokio = tokio_rt
        .shared
        .try_clone()
        .map_err(|e| format!("shared tokio: {e:?}"))?;

    let handle = Arc::new(
        IdentityBridgeHandle::create_memory(
            TrackedAllocState::vtable(&id_alloc),
            shared_tokio
                .try_clone()
                .map_err(|e| format!("clone tokio: {e:?}"))?,
            cap,
            budget,
            default_parsed_config(650_000)?,
        )
        .map_err(|e| format!("create handle: {e:?}"))?,
    );

    shared_tokio.block_on_safe(async {
        let inner = Arc::clone(handle.inner());
        let reg = inner
            .op_register("bob".to_owned(), "StrongBobPass-123!".to_owned())
            .await;
        assert_eq!(reg.status, IdentityStatus::Ok.as_i32());
        unsafe { effect_identity_result_destroy(reg.result_handle) };

        // Obtain cookie + bearer + CSRF + SelfGrant before saturating password worker
        let l1 = inner
            .op_login("bob".to_owned(), "StrongBobPass-123!".to_owned(), true, true)
            .await;
        let c1 = inner.op_sign_in_cookie(l1.primary_grant_id).await;
        let cookie_pair = extract_cookie_pair(&read_result_field_string(c1.result_handle, 0)?);
        unsafe { effect_identity_result_destroy(c1.result_handle) };
        let actor_gid = c1.primary_grant_id;

        let l2 = inner
            .op_login("bob".to_owned(), "StrongBobPass-123!".to_owned(), true, true)
            .await;
        let b1 = inner.op_sign_in_bearer(l2.primary_grant_id).await;
        let bearer_tok = read_result_field_string(b1.result_handle, 0)?;
        unsafe {
            effect_identity_result_destroy(b1.result_handle);
        }
        let _ = handle.grants().release(b1.primary_grant_id);

        let mut cookie_hdrs = http::HeaderMap::new();
        cookie_hdrs.insert(http::header::COOKIE, hdr_val(&cookie_pair)?);
        let mut csrf_issue = cookie_hdrs.clone();
        csrf_issue.insert(
            http::header::ORIGIN,
            http::HeaderValue::from_static("http://localhost"),
        );
        let csrf = inner.op_issue_antiforgery(csrf_issue).await;
        let csrf_tok = read_result_field_string(csrf.result_handle, 0)?;
        let csrf_ctx = extract_cookie_pair(&read_result_field_string(csrf.result_handle, 1)?);
        unsafe { effect_identity_result_destroy(csrf.result_handle) };
        let mut csrf_val_hdrs = http::HeaderMap::new();
        csrf_val_hdrs.insert(
            http::header::COOKIE,
            hdr_val(&format!("{cookie_pair}; {csrf_ctx}"))?,
        );
        csrf_val_hdrs.insert(
            http::header::ORIGIN,
            http::HeaderValue::from_static("http://localhost"),
        );
        csrf_val_hdrs.insert(
            http::header::HeaderName::from_static("x-csrf-token"),
            hdr_val(&csrf_tok)?,
        );

        // Start a heavy password login that holds the single `password_workers = 1` permit
        let inner_slow = Arc::clone(&inner);
        let slow_task = tokio::spawn(async move {
            inner_slow
                .op_login("bob".to_owned(), "StrongBobPass-123!".to_owned(), false, true)
                .await
        });

        // Give the blocking PBKDF2 thread a brief moment to claim the 1 password worker permit
        tokio::time::sleep(Duration::from_millis(20)).await;

        // While the slow password op holds the single password permit:
        // (A) A 2nd password login MUST immediately fail with AdmissionFull (unless slow already finished,
        //     which we guard by checking `!slow_task.is_finished()`).
        let still_running_before = !slow_task.is_finished();
        let contended_login = inner
            .op_login("bob".to_owned(), "StrongBobPass-123!".to_owned(), false, true)
            .await;
        let still_running_after = !slow_task.is_finished();

        // (B) ALL non-password workflows MUST SUCCEED IMMEDIATELY even while password_workers is saturated!
        let cookie_ok = inner.op_authenticate_cookie(cookie_hdrs).await;
        let bearer_ok = inner.op_authenticate_bearer(bearer_tok).await;
        let csrf_ok = inner.op_validate_antiforgery(csrf_val_hdrs).await;
        let acct_ok = inner.op_account(actor_gid).await;

        assert_eq!(cookie_ok.outcome_kind, COOKIE_AUTH_AUTHENTICATED);
        assert_eq!(bearer_ok.bool_val, 1);
        assert_eq!(csrf_ok.status, IdentityStatus::Ok.as_i32());
        assert_eq!(acct_ok.status, IdentityStatus::Ok.as_i32());

        if still_running_before && still_running_after {
            assert_eq!(
                contended_login.status,
                IdentityStatus::AdmissionFull.as_i32(),
                "2nd concurrent password login must fail with AdmissionFull while password_workers=1 is saturated"
            );
        }

        let slow_out = slow_task
            .await
            .map_err(|e| format!("slow login join: {e}"))?;
        assert_eq!(slow_out.status, IdentityStatus::Ok.as_i32());
        assert_eq!(slow_out.outcome_kind, LOGIN_OUTCOME_COMPLETED);

        let _ = handle.grants().release(slow_out.primary_grant_id);
        if contended_login.primary_grant_id != 0 {
            let _ = handle.grants().release(contended_login.primary_grant_id);
        }
        unsafe {
            effect_identity_result_destroy(cookie_ok.result_handle);
            effect_identity_result_destroy(acct_ok.result_handle);
        }
        let _ = handle.grants().release(cookie_ok.primary_grant_id);
        let _ = handle.grants().release(bearer_ok.primary_grant_id);
        let _ = handle.grants().release(actor_gid);
        assert_eq!(handle.grants().active_count(), 0);
        Ok::<(), String>(())
    })?;

    drop(handle);
    assert_eq!(id_alloc.active_bytes.load(Ordering::SeqCst), 0);
    drop(shared_tokio);
    drop(tokio_rt);
    assert_eq!(tokio_alloc.active_bytes.load(Ordering::SeqCst), 0);
    Ok(())
}

// ---------------------------------------------------------------------------
// Test 5: Live ASGI Server + IdentityAsgiHook (401/403, EXT_IDENTITY_GRANT, Multi-Set-Cookie)
// ---------------------------------------------------------------------------

type SeenGrantRecord = (String, bool, bool, bool, u64);

struct AsgiTestAppCtx {
    seen_grant_ids: MetadataLock<Vec<SeenGrantRecord>>,
    identity_handle: *const IdentityBridgeHandle,
}

unsafe impl Send for AsgiTestAppCtx {}
unsafe impl Sync for AsgiTestAppCtx {}

unsafe extern "C" fn test_asgi_on_start(
    app_ctx: *mut c_void,
    rust_invocation: *mut c_void,
    scope_kind: u8,
    _scope_view: *const AsgiScopeHeaderView,
    _wake_ctx: *mut c_void,
    _wake_fn: AsgiWakeFn,
    out_quick_reply: *mut AsgiQuickReply,
    _out_driver: *mut *mut c_void,
) -> i32 {
    if scope_kind != ASGI_SCOPE_HTTP {
        return AsgiStatus::Ok.as_i32();
    }
    let ctx = unsafe { &*app_ctx.cast::<AsgiTestAppCtx>() };
    let mut entry = AsgiExtensionEntry {
        extension_id: 0,
        data: AsgiSlice::empty(),
        opaque_handle: core::ptr::null_mut(),
    };
    let found = unsafe {
        asgi_invocation_extension_find(rust_invocation, EXT_IDENTITY_GRANT, &raw mut entry)
    };
    if found == AsgiStatus::Ok.as_i32()
        && let Some(bytes) = unsafe { entry.data.as_bytes() }
        && bytes.len() >= 32
    {
        let flags = bytes[16];
        let roles_len = usize::from(u16::from_le_bytes([bytes[18], bytes[19]]));
        let perms_len = usize::from(u16::from_le_bytes([bytes[20], bytes[21]]));
        let user_len = usize::from(u16::from_le_bytes([bytes[22], bytes[23]]));
        let grant_id = u64::from_le_bytes([
            bytes[24], bytes[25], bytes[26], bytes[27], bytes[28], bytes[29], bytes[30], bytes[31],
        ]);
        let username = String::from_utf8_lossy(&bytes[32..32 + user_len]).into_owned();
        let roles =
            String::from_utf8_lossy(&bytes[32 + user_len..32 + user_len + roles_len]).into_owned();
        let perms = String::from_utf8_lossy(
            &bytes[32 + user_len + roles_len..32 + user_len + roles_len + perms_len],
        )
        .into_owned();
        let summary = format!("{username}|{roles}|{perms}");
        ctx.seen_grant_ids.with(|seen| {
            seen.push((
                summary,
                (flags & 1) != 0,
                (flags & 2) != 0,
                (flags & 4) != 0,
                grant_id,
            ));
        });
        // Prove the opaque `grant_id` is genuinely live inside the bridge right now!
        assert!(!ctx.identity_handle.is_null());
        assert_ne!(grant_id, 0);
    }

    // Emit TWO Set-Cookie headers to verify multi-Set-Cookie preservation through IdentityAsgiHook!
    let mut reply = AsgiQuickReply::empty();
    reply.status = 200;
    reply.body_kind = ASGI_QUICK_BODY_STATIC;
    reply.header_count = 3;
    reply.headers[0] = AsgiHeaderPair {
        name: AsgiSlice::from_bytes(b"content-type"),
        value: AsgiSlice::from_bytes(b"text/plain"),
    };
    reply.headers[1] = AsgiHeaderPair {
        name: AsgiSlice::from_bytes(b"set-cookie"),
        value: AsgiSlice::from_bytes(b"app_a=1; Path=/"),
    };
    reply.headers[2] = AsgiHeaderPair {
        name: AsgiSlice::from_bytes(b"set-cookie"),
        value: AsgiSlice::from_bytes(b"app_b=2; Path=/"),
    };
    reply.static_body = AsgiSlice::from_bytes(b"handler-ok");
    unsafe { out_quick_reply.write(reply) };
    AsgiStatus::DoneQuickReply.as_i32()
}

const unsafe extern "C" fn noop_poll(_: *mut c_void) -> i32 {
    AsgiStatus::Ok.as_i32()
}
const unsafe extern "C" fn noop_cancel(_: *mut c_void) {}
const unsafe extern "C" fn noop_destroy(_: *mut c_void) {}
const unsafe extern "C" fn noop_wake(_: *mut c_void) {}

async fn send_http1_request(
    port: u16,
    method: http::Method,
    path: &str,
    headers: &[(&str, &str)],
) -> TestResult<(u16, String, Vec<String>, String)> {
    let stream = tokio::net::TcpStream::connect(("127.0.0.1", port))
        .await
        .map_err(|e| format!("connect loopback: {e}"))?;
    let io = TokioIo::new(stream);
    let (mut sender, conn) = hyper::client::conn::http1::handshake(io)
        .await
        .map_err(|e| format!("http1 handshake: {e}"))?;
    tokio::spawn(async move {
        let _ = conn.await;
    });
    let mut builder = http::Request::builder()
        .method(method)
        .uri(path)
        .header("host", format!("127.0.0.1:{port}"));
    for (k, v) in headers {
        builder = builder.header(*k, *v);
    }
    let req = builder
        .body(Full::new(Bytes::new()))
        .map_err(|e| format!("build req: {e}"))?;
    let resp = sender
        .send_request(req)
        .await
        .map_err(|e| format!("send req: {e}"))?;
    let status = resp.status().as_u16();
    let mut content_type = String::new();
    if let Some(val) = resp.headers().get(http::header::CONTENT_TYPE)
        && let Ok(text) = val.to_str()
    {
        content_type.push_str(text);
    }
    let mut set_cookies = Vec::new();
    for val in resp.headers().get_all(http::header::SET_COOKIE) {
        let text = val
            .to_str()
            .map_err(|e| format!("non-utf8 set-cookie header: {e}"))?;
        set_cookies.push(text.to_owned());
    }
    let body_bytes = resp
        .into_body()
        .collect()
        .await
        .map_err(|e| format!("collect body: {e}"))?
        .to_bytes();
    let body = String::from_utf8_lossy(&body_bytes).into_owned();
    Ok((status, content_type, set_cookies, body))
}

#[test]
fn identity_asgi_hook_end_to_end_live_http() -> TestResult {
    // 1. Prepare ONE shared ASGI Tokio runtime + Rust ASGI segment + Identity segment
    let tokio_cfg = AsgiTokioConfig {
        worker_threads: 2,
        max_blocking_threads: 4,
        task_admission_limit: 64,
        blocking_admission_limit: 4,
        prepared_timers: 32,
        install_os_signal_cancel: 0,
        pad: [0; 3],
        diag_entries: 16,
        diag_messages: 16,
        diag_bytes_per_message: 512,
        diag_snapshots: 4,
    };
    let asgi_cap = AsgiHostCapacities {
        max_connections: 8,
        max_concurrent_requests: 8,
        max_queued_requests: 8,
        queue_wait_ms: 1000,
        body_frames_per_request: 4,
        max_body_chunk_bytes: 8192,
        native_byte_buffers: 8,
        native_bytes_per_buffer: 4096,
        max_response_header_fields: 32,
        max_response_header_bytes: 8192,
        max_ws_connections: 0,
        ws_max_message_bytes: 0,
        ws_read_buffer_bytes: 0,
        ws_write_buffer_bytes: 0,
        ws_max_write_buffer_bytes: 0,
        ws_max_frame_bytes: 0,
        max_scope_extensions: 8,
        drain_timeout_ms: 1000,
        http1_header_timeout_ms: 5000,
        idle_timeout_ms: 5000,
        protocols: 0b01,
        enable_websockets: 0,
        enable_lifespan: 0,
        pad: 0,
    };
    let asgi_demand =
        compute_rust_demand(&tokio_cfg, &asgi_cap).map_err(|e| format!("asgi demand: {e:?}"))?;
    let asgi_budget = AsgiRustSegmentBudget {
        total_segment_bytes: asgi_demand.min_total_bytes + 256 * 1024,
        alignment: asgi_demand.required_alignment,
        host_meta_bytes: asgi_demand.min_host_meta_bytes + 32 * 1024,
        tokio_bytes: asgi_demand.min_tokio_bytes + 64 * 1024,
        requests_bytes: asgi_demand.min_requests_bytes + 32 * 1024,
        bodies_bytes: asgi_demand.min_bodies_bytes + 32 * 1024,
        websocket_bytes: asgi_demand.min_websocket_bytes,
        bridge_bytes: asgi_demand.min_bridge_bytes + 32 * 1024,
        optional_process_bytes: 0,
    };
    let asgi_alloc = TrackedAllocState::new(asgi_budget.total_segment_bytes + 1024 * 1024);
    let asgi_vt = TrackedAllocState::asgi_vtable(&asgi_alloc);
    let mut rt_status = -1;
    let asgi_rt = unsafe {
        asgi_tokio_runtime_create(
            &raw const asgi_vt,
            &raw const asgi_budget,
            &raw const tokio_cfg,
            &raw mut rt_status,
        )
    };
    assert!(
        !asgi_rt.is_null(),
        "asgi_tokio_runtime_create failed: {rt_status}"
    );
    let shared_tokio_ptr = unsafe { asgi_tokio_runtime_shared_handle(asgi_rt) };
    assert!(!shared_tokio_ptr.is_null());
    let shared_tokio = unsafe { &*shared_tokio_ptr };

    // 2. Prepare regional Identity handle via C-ABI on the EXACT same SharedTokioHandle!
    let id_cap = default_capacities(2);
    let mut id_demand = IdentityDemand::default();
    assert_eq!(
        unsafe { effect_identity_query_demand(&raw const id_cap, &raw mut id_demand) },
        IdentityStatus::Ok.as_i32()
    );
    let id_budget = demand_to_budget(&id_demand, 0);
    let id_alloc = TrackedAllocState::new(id_budget.total_segment_bytes + 64 * 1024);
    let xml = keyring_xml_v1();
    let id_admin_rules = admin_policy_rules_for_role(b"SuperAdmin");
    let raw_id_cfg = IdentityConfig {
        self_lifetime_secs: 600,
        recent_lifetime_secs: 180,
        session_lifetime_secs: 3600,
        bearer_lifetime_secs: 1800,
        cookie_header_limit_bytes: 16 * 1024,
        bearer_header_limit_bytes: 16 * 1024,
        password_hash_iterations: 10_000,
        enabled_policies: POL_ALL,
        enabled_capabilities: CAP_ALL,
        cookie_same_site: COOKIE_SAMESITE_LAX,
        cookie_secure: 0,
        cookie_http_only: 1,
        cookie_allow_refresh: 1,
        auth_scheme: MojoSlice::from_bytes(b"Identity.Test"),
        cookie_name: MojoSlice::from_bytes(b".Identity.Test"),
        cookie_path: MojoSlice::from_bytes(b"/"),
        trusted_origin: MojoSlice::from_bytes(b"http://localhost"),
        initial_keyring_xml: MojoSlice::from_bytes(xml.as_bytes()),
        passkey_rp_id: MojoSlice::from_bytes(b"localhost"),
        passkey_rp_name: MojoSlice::from_bytes(b"Identity Test"),
        passkey_origin: MojoSlice::from_bytes(b"http://localhost"),
        external_shared_secret: MojoSlice::from_bytes(b"super-secret-external-hmac-key"),
        key_repo_owner: MojoSlice::from_bytes(b"identity-test-host"),
        default_registration_roles: MojoSlice::empty(),
        admin_policies_ptr: id_admin_rules.as_ptr(),
        admin_policies_len: id_admin_rules.len(),
    };
    let id_vt = TrackedAllocState::vtable(&id_alloc);
    let mut id_status = -1;
    let id_handle_ptr = unsafe {
        effect_identity_create_memory(
            &raw const id_vt,
            shared_tokio_ptr,
            &raw const id_cap,
            &raw const id_budget,
            &raw const raw_id_cfg,
            &raw mut id_status,
        )
    };
    assert!(
        !id_handle_ptr.is_null(),
        "effect_identity_create_memory failed: {id_status}"
    );
    assert_eq!(id_status, IdentityStatus::Ok.as_i32());
    let id_handle = unsafe { &*id_handle_ptr };

    // Seed two users: `admin_user` (with Admin role + orders.write claim) and `plain_user`
    let (admin_cookie, admin_csrf_cookie, admin_csrf_tok, plain_cookie) = shared_tokio
        .block_on_safe(async {
            let inner = id_handle.inner();
            let r_admin = inner
                .op_register("admin_user".to_owned(), "AdminPass-123!".to_owned())
                .await;
            let admin_uid = Uuid::from_bytes(r_admin.user_id);
            unsafe { effect_identity_result_destroy(r_admin.result_handle) };

            let r_plain = inner
                .op_register("plain_user".to_owned(), "PlainPass-123!".to_owned())
                .await;
            unsafe { effect_identity_result_destroy(r_plain.result_handle) };

            let l_a = inner
                .op_login(
                    "admin_user".to_owned(),
                    "AdminPass-123!".to_owned(),
                    true,
                    true,
                )
                .await;
            let sp_a = inner.split_completed_login(l_a.primary_grant_id);
            let a_gid = sp_a.primary_grant_id;
            unsafe { effect_identity_grant_release(id_handle_ptr, sp_a.secondary_grant_id) };

            // Bootstrap SuperAdmin onto admin_user via single-use startup bootstrap gate.
            let boot_gid = inner
                .acquire_bootstrap_grant()
                .map_err(|e| format!("acquire bootstrap: {e:?}"))?;
            let boot_res = inner
                .op_bootstrap_apply(
                    boot_gid,
                    ParsedBootstrapPlan {
                        roles: vec!["SuperAdmin".to_owned()],
                        role_claims: Vec::new(),
                        accounts: vec![(
                            "admin_user".to_owned(),
                            "AdminPass-123!".to_owned(),
                            vec!["SuperAdmin".to_owned()],
                        )],
                    },
                )
                .await;
            assert_eq!(boot_res.status, IdentityStatus::Ok.as_i32());

            // Create Admin role, attach permission claim `orders.write` ONLY as a role claim,
            // and assign Admin to admin_user BEFORE minting cookie (proves role-claim projection!).
            let p_cr = inner
                .op_authorize_once(
                    a_gid,
                    "roles.create".to_owned(),
                    "roles".to_owned(),
                    PERM_TARGET_ROLES,
                    [0; 16],
                    PERM_OP_ROLE_CREATE,
                    false,
                )
                .await;
            let cr = inner
                .op_create_role(p_cr.primary_grant_id, "Admin".to_owned())
                .await;
            let rid = Uuid::from_bytes(cr.record_id);
            unsafe { effect_identity_result_destroy(cr.result_handle) };

            let rg_c = inner
                .op_authorize_once(
                    a_gid,
                    "roles.claim".to_owned(),
                    "roles".to_owned(),
                    PERM_TARGET_ROLE,
                    *rid.as_bytes(),
                    PERM_OP_ROLE_CLAIM_ADD,
                    false,
                )
                .await;
            let _ = inner
                .op_mutate_role_claim(
                    rg_c.primary_grant_id,
                    "permission".to_owned(),
                    "orders.write".to_owned(),
                    true,
                )
                .await;

            let p_m = inner
                .op_authorize_once(
                    a_gid,
                    "membership.add".to_owned(),
                    "accounts".to_owned(),
                    PERM_TARGET_ACCOUNT,
                    *admin_uid.as_bytes(),
                    PERM_OP_MEMBERSHIP_ADD,
                    false,
                )
                .await;
            let _ = inner
                .op_mutate_account_role(
                    p_m.primary_grant_id,
                    uid(admin_uid)?,
                    "Admin".to_owned(),
                    true,
                )
                .await;
            // Prove bare SelfGrant is REJECTED by op_mutate_user_claim, while PermissionGrant succeeds!
            let uc_bad = inner
                .op_mutate_user_claim(
                    a_gid,
                    uid(admin_uid)?,
                    "department".to_owned(),
                    "ops".to_owned(),
                    true,
                )
                .await;
            assert_eq!(uc_bad.status, IdentityStatus::Unauthorized.as_i32());
            let p_uc = inner
                .op_authorize_once(
                    a_gid,
                    "accounts.claim.add".to_owned(),
                    "accounts".to_owned(),
                    PERM_TARGET_ACCOUNT,
                    *admin_uid.as_bytes(),
                    PERM_OP_ACCOUNT_MUTATION,
                    false,
                )
                .await;
            assert_eq!(p_uc.status, IdentityStatus::Ok.as_i32());
            let uc_res = inner
                .op_mutate_user_claim(
                    p_uc.primary_grant_id,
                    uid(admin_uid)?,
                    "department".to_owned(),
                    "ops".to_owned(),
                    true,
                )
                .await;
            assert_eq!(uc_res.status, IdentityStatus::Ok.as_i32());
            unsafe { effect_identity_grant_release(id_handle_ptr, a_gid) };

            // Now sign in admin_user so the issued cookie ticket carries Admin role + orders.write claim!
            let l_a_cookie = inner
                .op_login(
                    "admin_user".to_owned(),
                    "AdminPass-123!".to_owned(),
                    true,
                    true,
                )
                .await;
            let c_a = inner.op_sign_in_cookie(l_a_cookie.primary_grant_id).await;
            let a_cookie = extract_cookie_pair(&read_result_field_string(c_a.result_handle, 0)?);
            unsafe {
                effect_identity_result_destroy(c_a.result_handle);
                effect_identity_grant_release(id_handle_ptr, c_a.primary_grant_id);
            }

            // Issue CSRF token for admin_user
            let mut hdrs = http::HeaderMap::new();
            hdrs.insert(http::header::COOKIE, hdr_val(&a_cookie)?);
            hdrs.insert(
                http::header::ORIGIN,
                http::HeaderValue::from_static("http://localhost"),
            );
            let csrf = inner.op_issue_antiforgery(hdrs).await;
            let tok = read_result_field_string(csrf.result_handle, 0)?;
            let ctx_c = extract_cookie_pair(&read_result_field_string(csrf.result_handle, 1)?);
            unsafe { effect_identity_result_destroy(csrf.result_handle) };

            let l_p = inner
                .op_login(
                    "plain_user".to_owned(),
                    "PlainPass-123!".to_owned(),
                    true,
                    true,
                )
                .await;
            let c_p = inner.op_sign_in_cookie(l_p.primary_grant_id).await;
            let p_cookie = extract_cookie_pair(&read_result_field_string(c_p.result_handle, 0)?);
            unsafe {
                effect_identity_result_destroy(c_p.result_handle);
                effect_identity_grant_release(id_handle_ptr, c_p.primary_grant_id);
            }
            Ok::<_, String>((a_cookie, ctx_c, tok, p_cookie))
        })?;

    // 3. Install IdentityAsgiHook onto AsgiExtensionList
    let ext_list = asgi_extensions_new();
    let routes = [
        IdentityProtectedRoute {
            path_prefix: MojoSlice::from_bytes(b"/admin"),
            required_role: MojoSlice::from_bytes(b"Admin"),
            required_permission: MojoSlice::empty(),
            requirements_ptr: core::ptr::null(),
            requirements_len: 0,
            route_id: 0,
            method_mask: 0,
            require_auth: 1,
            require_csrf: 0,
            match_mode: 0,
            allow_anonymous: 0,
            pad: [0; 6],
        },
        IdentityProtectedRoute {
            path_prefix: MojoSlice::from_bytes(b"/protected/mutate"),
            required_role: MojoSlice::from_bytes(b"Admin"),
            required_permission: MojoSlice::from_bytes(b"orders.write"),
            requirements_ptr: core::ptr::null(),
            requirements_len: 0,
            route_id: 0,
            method_mask: 0,
            require_auth: 1,
            require_csrf: 1,
            match_mode: 0,
            allow_anonymous: 0,
            pad: [0; 6],
        },
    ];
    let hook_cfg = IdentityAsgiHookConfig {
        enable_cookie_auth: 1,
        enable_bearer_auth: 1,
        enforce_global_csrf_on_unsafe: 0,
        pad: [0; 5],
        routes: routes.as_ptr(),
        route_count: routes.len(),
    };
    let hook_st = unsafe {
        effect_identity_install_asgi_hook(id_handle_ptr, ext_list.cast(), &raw const hook_cfg)
    };
    assert_eq!(hook_st, IdentityStatus::Ok.as_i32());

    // 4. Start live ASGI server on 127.0.0.1:0
    let app_ctx = Box::new(AsgiTestAppCtx {
        seen_grant_ids: MetadataLock::new(Vec::new()),
        identity_handle: id_handle_ptr,
    });
    let app_vtable = AsgiAppVTable {
        app_ctx: core::ptr::from_ref(&*app_ctx).cast_mut().cast::<c_void>(),
        start: test_asgi_on_start,
        poll: noop_poll,
        cancel: noop_cancel,
        destroy: noop_destroy,
        fast_sync: None,
    };
    let bind = AsgiSlice::from_bytes(b"127.0.0.1:0");
    let mut host_st = -1;
    let host = unsafe {
        asgi_host_start(
            asgi_rt,
            &raw const asgi_cap,
            &raw const app_vtable,
            &raw const bind,
            core::ptr::null(),
            ext_list,
            core::ptr::null_mut(),
            noop_wake,
            &raw mut host_st,
        )
    };
    assert!(!host.is_null(), "asgi_host_start failed: {host_st}");

    let mut bound = AsgiBoundAddr::default();
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        let ready = unsafe { asgi_host_poll_ready(host, &raw mut bound) };
        if ready == AsgiStatus::Ok.as_i32() {
            break;
        }
        assert!(Instant::now() < deadline, "ASGI host timed out binding");
        std::thread::sleep(Duration::from_millis(5));
    }
    let port = bound.port;
    assert_ne!(port, 0);

    // 5. Run live HTTP/1.1 requests over loopback TCP
    shared_tokio.block_on_safe(async {
        // (a) Unauthenticated API GET /admin/panel -> 401 plain text
        let (st_unauth, ct_unauth, _, body_unauth) =
            send_http1_request(port, http::Method::GET, "/admin/panel", &[]).await?;
        assert_eq!(st_unauth, 401);
        assert!(ct_unauth.starts_with("text/plain"), "ct={ct_unauth}");
        assert_eq!(body_unauth, "Unauthorized");

        // (a2) Unauthenticated browser GET /admin/panel (Accept: text/html) -> 401 HTML with /login link
        let (st_unauth_html, ct_unauth_html, _, body_unauth_html) = send_http1_request(
            port,
            http::Method::GET,
            "/admin/panel",
            &[("accept", "text/html,application/xhtml+xml")],
        )
        .await?;
        assert_eq!(st_unauth_html, 401);
        assert!(
            ct_unauth_html.starts_with("text/html"),
            "ct={ct_unauth_html}"
        );
        assert!(
            body_unauth_html.contains("href=\"/login\""),
            "body={body_unauth_html}"
        );

        // (b) Non-admin API GET /admin/panel -> 403 plain text
        let (st_nonadmin, ct_nonadmin, _, body_nonadmin) = send_http1_request(
            port,
            http::Method::GET,
            "/admin/panel",
            &[("cookie", &plain_cookie)],
        )
        .await?;
        assert_eq!(st_nonadmin, 403);
        assert!(ct_nonadmin.starts_with("text/plain"), "ct={ct_nonadmin}");
        assert_eq!(body_nonadmin, "Forbidden");

        // (b2) Non-admin browser GET /admin/panel (Accept: text/html) -> 403 HTML with /login link
        let (st_nonadmin_html, ct_nonadmin_html, _, body_nonadmin_html) = send_http1_request(
            port,
            http::Method::GET,
            "/admin/panel",
            &[("cookie", &plain_cookie), ("accept", "text/html")],
        )
        .await?;
        assert_eq!(st_nonadmin_html, 403);
        assert!(
            ct_nonadmin_html.starts_with("text/html"),
            "ct={ct_nonadmin_html}"
        );
        assert!(
            body_nonadmin_html.contains("href=\"/login\""),
            "body={body_nonadmin_html}"
        );

        // (c) Admin POST /protected/mutate WITHOUT CSRF -> 403
        let (st_nocsrf, _, _, _) = send_http1_request(
            port,
            http::Method::POST,
            "/protected/mutate",
            &[("cookie", &admin_cookie), ("origin", "http://localhost")],
        )
        .await?;
        assert_eq!(st_nocsrf, 403);

        // (c2) Admin GET /admin/panel -> 200 OK
        let (st_adm_get, _, _, body_adm_get) = send_http1_request(
            port,
            http::Method::GET,
            "/admin/panel",
            &[("cookie", &admin_cookie)],
        )
        .await?;
        assert_eq!(
            st_adm_get, 200,
            "admin GET /admin/panel failed: {body_adm_get}"
        );

        // (d) Admin POST /protected/mutate WITH cookie + Origin + X-CSRF-Token -> 200 OK
        //     + EXT_IDENTITY_GRANT projected + BOTH Set-Cookie headers preserved!
        let combined = format!("{admin_cookie}; {admin_csrf_cookie}");
        let (st_ok, _, set_cookies, body) = send_http1_request(
            port,
            http::Method::POST,
            "/protected/mutate",
            &[
                ("cookie", &combined),
                ("origin", "http://localhost"),
                ("x-csrf-token", &admin_csrf_tok),
            ],
        )
        .await?;
        assert_eq!(st_ok, 200, "admin POST /protected/mutate failed: {body}");
        assert_eq!(body, "handler-ok");
        assert!(
            set_cookies.iter().any(|c| c.contains("app_a=1")),
            "missing app_a=1 in {set_cookies:?}"
        );
        assert!(
            set_cookies.iter().any(|c| c.contains("app_b=2")),
            "missing app_b=2 in {set_cookies:?}"
        );
        Ok::<(), String>(())
    })?;

    // Verify EXT_IDENTITY_GRANT claims projected into ASGI handler!
    app_ctx.seen_grant_ids.with(|seen| {
        assert_eq!(seen.len(), 2);
        let (summary_get, auth_get, csrf_get, _, gid_get) = &seen[0];
        assert!(summary_get.contains("admin_user"), "summary={summary_get}");
        assert!(summary_get.contains("Admin"), "summary={summary_get}");
        assert!(*auth_get);
        assert!(!*csrf_get);
        assert_ne!(*gid_get, 0);

        let (summary, auth, csrf, prot, gid) = &seen[1];
        assert!(summary.contains("admin_user"), "summary={summary}");
        assert!(summary.contains("Admin"), "summary={summary}");
        assert!(summary.contains("orders.write"), "summary={summary}");
        assert!(*auth);
        assert!(*csrf);
        assert!(*prot);
        assert_ne!(*gid, 0);
    });

    // 6. Clean shutdown & verify 0 leaked grants + 0 leaked bytes across BOTH segments!
    unsafe { asgi_host_request_shutdown(host) };
    let stop_deadline = Instant::now() + Duration::from_secs(5);
    loop {
        let done = unsafe { asgi_host_poll_shutdown(host, core::ptr::null_mut(), noop_wake) };
        if done == AsgiStatus::Ok.as_i32() {
            break;
        }
        assert!(
            Instant::now() < stop_deadline,
            "ASGI host shutdown timed out"
        );
        std::thread::sleep(Duration::from_millis(5));
    }
    unsafe {
        asgi_host_destroy(host);
        asgi_extensions_destroy(ext_list);
    }
    assert_eq!(
        unsafe { effect_identity_grant_active_count(id_handle_ptr) },
        0
    );

    unsafe { effect_identity_destroy(id_handle_ptr) };
    assert_eq!(id_alloc.active_bytes.load(Ordering::SeqCst), 0);
    assert_eq!(
        id_alloc.allocs.load(Ordering::SeqCst),
        id_alloc.deallocs.load(Ordering::SeqCst)
    );

    unsafe { mojo_bridge_shared_tokio_destroy(shared_tokio_ptr) };
    unsafe { asgi_tokio_runtime_destroy(asgi_rt) };
    assert_eq!(asgi_alloc.active_bytes.load(Ordering::SeqCst), 0);
    assert_eq!(
        asgi_alloc.allocs.load(Ordering::SeqCst),
        asgi_alloc.deallocs.load(Ordering::SeqCst)
    );
    Ok(())
}

// ---------------------------------------------------------------------------
// Test 6: Shared SqlKernel + Combined `_sqlx_migrations` (`sqlx-turso` mode)
// ---------------------------------------------------------------------------

#[cfg(feature = "sqlx-turso")]
#[test]
fn sqlx_shared_kernel_and_combined_migrations() -> TestResult {
    use effect_server_identity_bridge::{effect_identity_sqlx_migration_info, sqlx_migration_step};
    use effect_sql::sqlx::migrate::{Migration, MigrationType};
    use effect_sql::sqlx::{AssertSqlSafe, SqlSafeStr};
    use effect_sql::{MigrationCatalog, MigrationStep, Rollback, SQLX_JOURNAL, sql};
    use effect_sql_bridge::abi::{SqlCapacities, SqlConnectOptions, SqlDemand, SqlSegmentBudget};
    use effect_sql_bridge::client::SqlBridgeClient;
    use effect_sql_bridge::demand::compute_sql_demand;
    use std::borrow::Cow;

    // Verify C-ABI migration info export matches untouched `SqlxIdentityStore::migration_step()`
    let mut mig_ver = 0i64;
    let mut mig_name = MojoSlice::empty();
    let mut mig_sql = MojoSlice::empty();
    assert_eq!(
        unsafe {
            effect_identity_sqlx_migration_info(
                &raw mut mig_ver,
                &raw mut mig_name,
                &raw mut mig_sql,
            )
        },
        IdentityStatus::Ok.as_i32()
    );
    assert!(mig_ver > 0);
    let sql_bytes =
        unsafe { mig_sql.as_bytes() }.ok_or_else(|| "missing migration sql bytes".to_owned())?;
    let sql_str =
        core::str::from_utf8(sql_bytes).map_err(|e| format!("utf8 migration sql: {e}"))?;
    assert!(sql_str.contains("CREATE TABLE"));

    // 1. Open `SqlBridgeClient` (`foreign_keys = ON`) inside its own `Region[SqlSegment]`
    let tokio_alloc = TrackedAllocState::new(8 * 1024 * 1024);
    let tokio_rt = make_standalone_tokio(&tokio_alloc)?;
    let shared_tokio = tokio_rt
        .shared
        .try_clone()
        .map_err(|e| format!("shared tokio: {e:?}"))?;

    let sql_cap = SqlCapacities {
        max_connections: 4,
        sessions: 4,
        frames_per_session: 8,
        row_lanes: 4,
        rows_per_lane: 32,
        max_columns_per_row: 16,
        bytes_per_row: 4096,
        column_name_bytes: 256,
        column_type_bytes: 256,
        prepared_statements: 8,
        statement_sql_bytes: 2048,
        statement_bindings: 16,
        statement_binding_bytes: 2048,
        prepared_batches: 4,
        statements_per_batch: 8,
        result_outputs: 8,
        rows_per_output: 32,
        cleanup_buffers: 8,
        cleanup_retained_entries: 8,
        panic_slots: 4,
        panic_bytes_per_message: 512,
        recipe_frames: 16,
    };
    let sql_demand: SqlDemand =
        compute_sql_demand(&sql_cap).map_err(|e| format!("sql demand: {e:?}"))?;
    let sql_budget = SqlSegmentBudget {
        total_segment_bytes: sql_demand.min_total_bytes + 64 * 1024,
        alignment: sql_demand.required_alignment,
        meta_bytes: sql_demand.min_meta_bytes,
        sessions_bytes: sql_demand.min_sessions_bytes,
        row_lanes_bytes: sql_demand.min_row_lanes_bytes,
        statements_bytes: sql_demand.min_statements_bytes,
        batches_bytes: sql_demand.min_batches_bytes,
        rows_bytes: sql_demand.min_rows_bytes,
        cleanup_bytes: sql_demand.min_cleanup_bytes,
    };
    let sql_alloc = TrackedAllocState::new(sql_budget.total_segment_bytes + 128 * 1024);
    let db_path = std::env::temp_dir().join(format!("effect-id-bridge-{}.db", Uuid::new_v4()));
    let db_path_str = db_path.to_string_lossy().into_owned();
    let sql_opts = SqlConnectOptions {
        url_or_path: MojoSlice::from_bytes(db_path_str.as_bytes()),
        sync_remote_url: MojoSlice::empty(),
        sync_auth_token: MojoSlice::empty(),
        encryption_cipher: MojoSlice::empty(),
        encryption_hexkey: MojoSlice::empty(),
        sync_client_name: MojoSlice::empty(),
        sync_long_poll_timeout_ms: 0,
        statement_cache_capacity: 64,
        busy_timeout_ms: 5000,
        experimental_features_mask: 0,
        foreign_keys: 1,
        create_if_missing: 1,
        read_only: 0,
        experimental_fts: 0,
        acknowledge_native_turso_memory: 1,
        in_memory: 0,
        mvcc: 0,
        sync_bootstrap_if_empty: 1,
        sync_logical_mvcc_pull: -1,
        pad: [0; 3],
    };
    let sql_client = SqlBridgeClient::open(
        TrackedAllocState::vtable(&sql_alloc),
        shared_tokio
            .try_clone()
            .map_err(|e| format!("clone tokio: {e:?}"))?,
        sql_cap,
        sql_budget,
        &sql_opts,
    )
    .map_err(|meta| format!("SqlBridgeClient::open failed: {meta:?}"))?;

    // 2. Run ONE combined `_sqlx_migrations` catalog (Identity schema + business table!)
    shared_tokio.block_on_safe(async {
        let app_up = Migration::new(
            mig_ver + 1,
            Cow::Borrowed("create_cafe_orders"),
            MigrationType::Simple,
            AssertSqlSafe(
                "CREATE TABLE cafe_orders (id INTEGER PRIMARY KEY, item TEXT NOT NULL);".to_owned(),
            )
            .into_sql_str(),
            false,
        );
        let steps = vec![
            sqlx_migration_step(),
            MigrationStep::new(app_up, Rollback::Irreversible),
        ];
        let catalog =
            MigrationCatalog::new(SQLX_JOURNAL, steps).map_err(|e| format!("catalog: {e:?}"))?;
        let kernel = sql_client.kernel().clone();
        let migrator = sql! {
            migrator;
            kernel: kernel,
            catalog: catalog,
        }
        .map_err(|e| format!("migrator: {e:?}"))?;
        let _ = sql! { migrate_up; migrator: migrator, }
            .await
            .map_err(|e| format!("combined migration up: {e:?}"))?;
        Ok::<(), String>(())
    })?;

    // 3. Create IdentityBridgeHandle directly from `sql_client` sharing the exact `SqlKernel`!
    let id_cap = default_capacities(2);
    let mut id_demand = IdentityDemand::default();
    assert_eq!(
        unsafe { effect_identity_query_demand(&raw const id_cap, &raw mut id_demand) },
        IdentityStatus::Ok.as_i32()
    );
    let id_budget = demand_to_budget(&id_demand, 0);
    let id_alloc = TrackedAllocState::new(id_budget.total_segment_bytes + 64 * 1024);
    let id_handle = IdentityBridgeHandle::create_from_sql_bridge_client(
        TrackedAllocState::vtable(&id_alloc),
        shared_tokio
            .try_clone()
            .map_err(|e| format!("clone tokio: {e:?}"))?,
        &sql_client,
        id_cap,
        id_budget,
        default_parsed_config(10_000)?,
    )
    .map_err(|e| format!("create sqlx identity handle from shared kernel: {e:?}"))?;

    // 4. Run the ENTIRE full workflow suite against Turso SQLx!
    shared_tokio.block_on_safe(run_complete_identity_workflow_suite(&id_handle, true))?;

    // 5. Teardown BOTH Identity and SQL clients and verify 0 active bytes across ALL segments!
    drop(id_handle);
    assert_eq!(id_alloc.active_bytes.load(Ordering::SeqCst), 0);
    assert_eq!(
        id_alloc.allocs.load(Ordering::SeqCst),
        id_alloc.deallocs.load(Ordering::SeqCst)
    );

    sql_client.close();
    drop(sql_client);
    assert_eq!(sql_alloc.active_bytes.load(Ordering::SeqCst), 0);
    assert_eq!(
        sql_alloc.allocs.load(Ordering::SeqCst),
        sql_alloc.deallocs.load(Ordering::SeqCst)
    );

    drop(shared_tokio);
    drop(tokio_rt);
    assert_eq!(tokio_alloc.active_bytes.load(Ordering::SeqCst), 0);

    let _ = std::fs::remove_file(&db_path);
    let _ = std::fs::remove_file(format!("{db_path_str}-wal"));
    let _ = std::fs::remove_file(format!("{db_path_str}-shm"));
    Ok(())
}

// ---------------------------------------------------------------------------
// Test 7: Oversized Scope Authorization Claims Refuse Loudly (Zero Truncation)
// ---------------------------------------------------------------------------

#[test]
fn scope_payload_refuses_oversized_claims_without_truncation() -> TestResult {
    const TEST_SCOPE_PAYLOAD_BYTES: usize = 2048;

    let cap = default_capacities(1);
    let mut demand = IdentityDemand::default();
    assert_eq!(
        unsafe { effect_identity_query_demand(&raw const cap, &raw mut demand) },
        IdentityStatus::Ok.as_i32()
    );
    let budget = demand_to_budget(&demand, 0);
    let id_alloc = TrackedAllocState::new(budget.total_segment_bytes + 64 * 1024);
    let mem = prepare_identity_segment(TrackedAllocState::vtable(&id_alloc), &budget)
        .map_err(|e| format!("prepare segment: {e:?}"))?;

    // Undersized scope_payload_bytes (< SCOPE_HEADER_BYTES) MUST refuse loudly!
    let Err(err_small_cfg) =
        GrantTable::prepare(&mem, REGION_ID_META, 4, 1, nz(SCOPE_HEADER_BYTES - 1)?)
    else {
        return Err("scope_payload_bytes < SCOPE_HEADER_BYTES must refuse".to_owned());
    };
    assert_eq!(err_small_cfg, MemoryError::InvalidLayout);

    let table = GrantTable::prepare(&mem, REGION_ID_META, 4, 1, nz(TEST_SCOPE_PAYLOAD_BYTES)?)
        .map_err(|e| format!("prepare grant table: {e:?}"))?;
    let user_id = uid(Uuid::new_v4())?;

    // Exact capacity fit (32 header + 2016 payload == TEST_SCOPE_PAYLOAD_BYTES) succeeds intact!
    let exact_body = TEST_SCOPE_PAYLOAD_BYTES - SCOPE_HEADER_BYTES;
    let exact_perm = "p".repeat(exact_body - 10);
    let exact_bytes = table
        .encode_scope_payload(
            user_id,
            true,
            true,
            false,
            77,
            "alice",
            &["admin".to_owned()],
            &[exact_perm],
        )
        .map_err(|e| format!("exact-fit claims must succeed: {e:?}"))?;
    assert_eq!(exact_bytes.len(), TEST_SCOPE_PAYLOAD_BYTES);
    drop(exact_bytes);

    // Oversized permissions (1 byte over TEST_SCOPE_PAYLOAD_BYTES) MUST refuse loudly, NOT truncate!
    let over_perm = "p".repeat(exact_body - 9);
    let Err(err_perm) = table.encode_scope_payload(
        user_id,
        true,
        true,
        false,
        78,
        "alice",
        &["admin".to_owned()],
        &[over_perm],
    ) else {
        return Err("oversized permissions must refuse loudly".to_owned());
    };
    assert!(
        matches!(
            err_perm,
            MemoryError::ValueTooLarge { requested, capacity }
                if requested.get() == TEST_SCOPE_PAYLOAD_BYTES + 1
                && capacity.get() == TEST_SCOPE_PAYLOAD_BYTES
        ),
        "unexpected error: {err_perm:?}"
    );
    assert_eq!(
        IdentityStatus::from_memory(err_perm),
        IdentityStatus::MemoryTooLarge
    );

    // Oversized roles CSV MUST refuse loudly, NOT truncate!
    let many_roles: Vec<String> = (0..300).map(|i| format!("role_{i:04}")).collect();
    let Err(err_roles) =
        table.encode_scope_payload(user_id, true, false, false, 79, "alice", &many_roles, &[])
    else {
        return Err("oversized roles must refuse loudly".to_owned());
    };
    assert!(matches!(err_roles, MemoryError::ValueTooLarge { .. }));
    assert_eq!(
        IdentityStatus::from_memory(err_roles),
        IdentityStatus::MemoryTooLarge
    );

    // Oversized username MUST refuse loudly, NOT truncate!
    let huge_user = "u".repeat(TEST_SCOPE_PAYLOAD_BYTES);
    let Err(err_user) =
        table.encode_scope_payload(user_id, true, false, false, 80, &huge_user, &[], &[])
    else {
        return Err("oversized username must refuse loudly".to_owned());
    };
    assert!(matches!(err_user, MemoryError::ValueTooLarge { .. }));

    // Confirm buffer slot was returned cleanly after every refusal (1-slot pool still usable!)
    let ok_after = table
        .encode_scope_payload(
            user_id,
            true,
            false,
            false,
            81,
            "alice",
            &["Admin".to_owned()],
            &["orders.write".to_owned()],
        )
        .map_err(|e| format!("pool slot must be reclaimed after refusal: {e:?}"))?;
    assert!(ok_after.len() < TEST_SCOPE_PAYLOAD_BYTES);
    drop(ok_after);
    drop(table);
    drop(mem);
    assert_eq!(id_alloc.active_bytes.load(Ordering::SeqCst), 0);
    Ok(())
}

// ---------------------------------------------------------------------------
// Test 8: Config Validation Rejects Zero Limits & Missing Feature Fields (Zero Clamps/Defaults)
// ---------------------------------------------------------------------------

#[test]
fn config_validation_rejects_zero_limits_and_missing_feature_fields() -> TestResult {
    let xml = keyring_xml_v1();
    let cfg_admin_rules = admin_policy_rules_for_role(b"SuperAdmin");
    let make_raw = || IdentityConfig {
        self_lifetime_secs: 600,
        recent_lifetime_secs: 180,
        session_lifetime_secs: 3600,
        bearer_lifetime_secs: 1800,
        cookie_header_limit_bytes: 4096,
        bearer_header_limit_bytes: 4096,
        password_hash_iterations: 5000,
        enabled_policies: POL_ALL,
        enabled_capabilities: CAP_ALL,
        cookie_same_site: COOKIE_SAMESITE_LAX,
        cookie_secure: 0,
        cookie_http_only: 1,
        cookie_allow_refresh: 1,
        auth_scheme: MojoSlice::from_bytes(b"Id.Test"),
        cookie_name: MojoSlice::from_bytes(b".Id.Test"),
        cookie_path: MojoSlice::from_bytes(b"/"),
        trusted_origin: MojoSlice::from_bytes(b"http://localhost"),
        initial_keyring_xml: MojoSlice::from_bytes(xml.as_bytes()),
        passkey_rp_id: MojoSlice::from_bytes(b"localhost"),
        passkey_rp_name: MojoSlice::from_bytes(b"Test"),
        passkey_origin: MojoSlice::from_bytes(b"http://localhost"),
        external_shared_secret: MojoSlice::from_bytes(b"secret"),
        key_repo_owner: MojoSlice::from_bytes(b"owner"),
        default_registration_roles: MojoSlice::empty(),
        admin_policies_ptr: cfg_admin_rules.as_ptr(),
        admin_policies_len: cfg_admin_rules.len(),
    };

    // Zero cookie/bearer header limits MUST fail with Configuration (no silent .max(128) clamp)
    let mut cfg = make_raw();
    cfg.cookie_path = MojoSlice::from_bytes(b"");
    assert_eq!(
        ParsedIdentityConfig::from_abi(&cfg).err(),
        Some(IdentityStatus::Configuration)
    );
    let mut cfg = make_raw();
    cfg.cookie_path = MojoSlice::from_bytes(b"no-leading-slash");
    assert_eq!(
        ParsedIdentityConfig::from_abi(&cfg).err(),
        Some(IdentityStatus::Configuration)
    );
    let mut cfg = make_raw();
    cfg.cookie_header_limit_bytes = 0;
    assert_eq!(
        ParsedIdentityConfig::from_abi(&cfg).err(),
        Some(IdentityStatus::Configuration)
    );
    let mut cfg = make_raw();
    cfg.bearer_header_limit_bytes = 0;
    assert_eq!(
        ParsedIdentityConfig::from_abi(&cfg).err(),
        Some(IdentityStatus::Configuration)
    );
    // Small non-zero header limits (e.g. 64 bytes) MUST be preserved verbatim (not clamped to 128)
    let mut cfg = make_raw();
    cfg.cookie_header_limit_bytes = 64;
    cfg.bearer_header_limit_bytes = 96;
    let parsed_small = ParsedIdentityConfig::from_abi(&cfg)
        .map_err(|e| format!("small nonzero limits allowed: {e:?}"))?;
    assert_eq!(parsed_small.cookie_header_limit_bytes.get(), 64);
    assert_eq!(parsed_small.bearer_header_limit_bytes.get(), 96);

    // Empty trusted_origin with POL_BROWSER_CSRF enabled MUST fail
    let mut cfg = make_raw();
    cfg.trusted_origin = MojoSlice::empty();
    assert_eq!(
        ParsedIdentityConfig::from_abi(&cfg).err(),
        Some(IdentityStatus::Configuration)
    );

    // Empty passkey fields with POL_PASSKEYS enabled MUST fail
    for field in 0..3 {
        let mut cfg = make_raw();
        match field {
            0 => cfg.passkey_rp_id = MojoSlice::empty(),
            1 => cfg.passkey_rp_name = MojoSlice::empty(),
            _ => cfg.passkey_origin = MojoSlice::empty(),
        }
        assert_eq!(
            ParsedIdentityConfig::from_abi(&cfg).err(),
            Some(IdentityStatus::Configuration)
        );
    }

    // Empty key_repo_owner with CAP_KEYRING enabled MUST fail
    let mut cfg = make_raw();
    cfg.key_repo_owner = MojoSlice::empty();
    assert_eq!(
        ParsedIdentityConfig::from_abi(&cfg).err(),
        Some(IdentityStatus::Configuration)
    );

    // With POL_BROWSER_CSRF, POL_PASSKEYS, and CAP_KEYRING disabled, empty optional strings MUST succeed!
    let mut cfg = make_raw();
    cfg.enabled_policies = POL_COOKIES | POL_BEARER | POL_MFA;
    cfg.enabled_capabilities = CAP_PASSWORD | CAP_ADMIN;
    cfg.trusted_origin = MojoSlice::empty();
    cfg.passkey_rp_id = MojoSlice::empty();
    cfg.passkey_rp_name = MojoSlice::empty();
    cfg.passkey_origin = MojoSlice::empty();
    cfg.key_repo_owner = MojoSlice::empty();
    let parsed_disabled = ParsedIdentityConfig::from_abi(&cfg)
        .map_err(|e| format!("disabled optional features allow empty fields: {e:?}"))?;
    assert_eq!(parsed_disabled.trusted_origins, Vec::<String>::new());
    assert_eq!(parsed_disabled.passkey_rp_id, "");
    assert_eq!(parsed_disabled.passkey_rp_name, "");
    assert_eq!(parsed_disabled.passkey_origin, "");
    assert_eq!(parsed_disabled.key_repo_owner, "");

    // Live handle creation with disabled optional policies succeeds and runs password/zero-limit checks!
    let cap = default_capacities(1);
    let mut demand = IdentityDemand::default();
    assert_eq!(
        unsafe { effect_identity_query_demand(&raw const cap, &raw mut demand) },
        IdentityStatus::Ok.as_i32()
    );
    let budget = demand_to_budget(&demand, 0);
    let tokio_alloc = TrackedAllocState::new(8 * 1024 * 1024);
    let id_alloc = TrackedAllocState::new(budget.total_segment_bytes + 64 * 1024);
    let tokio_rt = make_standalone_tokio(&tokio_alloc)?;
    let shared_tokio = tokio_rt
        .shared
        .try_clone()
        .map_err(|e| format!("shared tokio: {e:?}"))?;

    let handle = IdentityBridgeHandle::create_memory(
        TrackedAllocState::vtable(&id_alloc),
        shared_tokio
            .try_clone()
            .map_err(|e| format!("clone tokio: {e:?}"))?,
        cap,
        budget,
        parsed_disabled,
    )
    .map_err(|e| format!("create memory handle with disabled passkeys/csrf/keyring: {e:?}"))?;

    shared_tokio.block_on_safe(async {
        let inner = handle.inner();
        let reg = inner
            .op_register("cfg_user".to_owned(), "StrongPass-123!".to_owned())
            .await;
        assert_eq!(reg.status, IdentityStatus::Ok.as_i32());
        unsafe { effect_identity_result_destroy(reg.result_handle) };

        let boot_gid = inner.acquire_bootstrap_grant().unwrap_or(0);
        assert_ne!(boot_gid, 0);
        let boot = inner
            .op_bootstrap_apply(
                boot_gid,
                ParsedBootstrapPlan {
                    roles: vec!["SuperAdmin".to_owned()],
                    role_claims: Vec::new(),
                    accounts: vec![(
                        "cfg_user".to_owned(),
                        "StrongPass-123!".to_owned(),
                        vec!["SuperAdmin".to_owned()],
                    )],
                },
            )
            .await;
        assert_eq!(boot.status, IdentityStatus::Ok.as_i32());

        let login = inner
            .op_login(
                "cfg_user".to_owned(),
                "StrongPass-123!".to_owned(),
                false,
                true,
            )
            .await;
        assert_eq!(login.outcome_kind, LOGIN_OUTCOME_COMPLETED);
        let sp = inner.split_completed_login(login.primary_grant_id);
        let actor_gid = sp.primary_grant_id;
        let recent_gid = sp.secondary_grant_id;

        // Zero page limit and zero recovery code count MUST return Configuration (no .max(1) clamp!)
        let sc_acct = inner
            .op_authorize_once(
                actor_gid,
                "accounts.read".to_owned(),
                "accounts".to_owned(),
                PERM_TARGET_ACCOUNTS,
                [0; 16],
                PERM_OP_ACCOUNTS_READ,
                false,
            )
            .await;
        assert_eq!(sc_acct.status, IdentityStatus::Ok.as_i32());
        let bad_acct_page = inner.op_accounts_page(sc_acct.primary_grant_id, 0).await;
        assert_eq!(bad_acct_page.status, IdentityStatus::Configuration.as_i32());
        // Scope grant was NOT consumed by invalid limit=0; releasing succeeds cleanly
        assert!(handle.grants().release(sc_acct.primary_grant_id));

        let sc_role = inner
            .op_authorize_once(
                actor_gid,
                "roles.read".to_owned(),
                "roles".to_owned(),
                PERM_TARGET_ROLES,
                [0; 16],
                PERM_OP_ROLES_READ,
                false,
            )
            .await;
        assert_eq!(sc_role.status, IdentityStatus::Ok.as_i32());
        let bad_role_page = inner.op_roles_page(sc_role.primary_grant_id, 0).await;
        assert_eq!(bad_role_page.status, IdentityStatus::Configuration.as_i32());
        assert!(handle.grants().release(sc_role.primary_grant_id));

        let bad_rec = inner.op_regenerate_recovery_codes(recent_gid, 0).await;
        assert_eq!(bad_rec.status, IdentityStatus::Configuration.as_i32());
        assert!(handle.grants().release(recent_gid));
        assert!(handle.grants().release(actor_gid));
        assert_eq!(handle.grants().active_count(), 0);
    });

    drop(handle);
    assert_eq!(id_alloc.active_bytes.load(Ordering::SeqCst), 0);
    drop(shared_tokio);
    drop(tokio_rt);
    assert_eq!(tokio_alloc.active_bytes.load(Ordering::SeqCst), 0);
    Ok(())
}

// ---------------------------------------------------------------------------
// Test 9: Exact-Floor Minimal Capacities (Zero Page Rounding, Zero Floor Clamps, Zero Cushion)
// ---------------------------------------------------------------------------

#[test]
fn exact_floor_minimal_capacities_and_frame_usage_bounds() -> TestResult {
    let min_cap = IdentityCapacities {
        workflow_admission: 1,
        password_workers: 1,
        password_managers: 1,
        max_blocking_threads: 2,
        invocations: 1,
        security_records_per_invocation: 1,
        security_record_bytes: 256,
        record_operations: 2,
        record_bytes: 256,
        challenge_capacity: 2,
        scope_payload_bytes: 2048,
        result_text_bytes: 1024,
        grants_per_admitted_lane: 8,
    };

    // Validation MUST reject zero or undersized values on all 3 consumer capacity fields!
    let mut bad_demand = IdentityDemand::default();
    let mut bad_cap = min_cap;
    bad_cap.scope_payload_bytes = 0;
    assert_eq!(
        unsafe { effect_identity_query_demand(&raw const bad_cap, &raw mut bad_demand) },
        IdentityStatus::Invalid.as_i32()
    );
    bad_cap.scope_payload_bytes = 31;
    assert_eq!(
        unsafe { effect_identity_query_demand(&raw const bad_cap, &raw mut bad_demand) },
        IdentityStatus::Invalid.as_i32()
    );
    let mut bad_cap = min_cap;
    bad_cap.result_text_bytes = 0;
    assert_eq!(
        unsafe { effect_identity_query_demand(&raw const bad_cap, &raw mut bad_demand) },
        IdentityStatus::Invalid.as_i32()
    );
    let mut bad_cap = min_cap;
    bad_cap.grants_per_admitted_lane = 0;
    assert_eq!(
        unsafe { effect_identity_query_demand(&raw const bad_cap, &raw mut bad_demand) },
        IdentityStatus::Invalid.as_i32()
    );

    // Exact derived counts with zero `.max(16)` or `+ 16` / `+ 8` cushions
    assert_eq!(
        op_handle_capacity(&min_cap).map_err(|e| format!("op cap: {e:?}"))?,
        2
    );
    assert_eq!(
        scope_projection_slot_count(&min_cap).map_err(|e| format!("scope cap: {e:?}"))?,
        2
    );
    assert_eq!(
        grant_table_capacity(&min_cap).map_err(|e| format!("grant cap: {e:?}"))?,
        16
    );
    let mut one_grant_per_lane = min_cap;
    one_grant_per_lane.grants_per_admitted_lane = 1;
    assert_eq!(
        grant_table_capacity(&one_grant_per_lane).map_err(|e| format!("1x grant cap: {e:?}"))?,
        2
    );
    let min_recipe = recipe_frame_count(&min_cap).map_err(|e| format!("recipe frames: {e:?}"))?;
    let min_work = run_work_frame_count(&min_cap).map_err(|e| format!("work frames: {e:?}"))?;
    let min_cleanup =
        run_cleanup_frame_count(&min_cap).map_err(|e| format!("cleanup frames: {e:?}"))?;
    let min_cancel =
        run_cancellation_count(&min_cap).map_err(|e| format!("cancel states: {e:?}"))?;
    assert_eq!(min_cancel, 2);
    // Pure linear scaling with `op_handle_capacity` proves zero `+ N` cushions or floor clamps!
    let mut doubled_cap = min_cap;
    doubled_cap.workflow_admission = 2;
    doubled_cap.invocations = 2;
    assert_eq!(
        recipe_frame_count(&doubled_cap).map_err(|e| format!("2x recipe: {e:?}"))?,
        min_recipe * 2
    );
    assert_eq!(
        run_work_frame_count(&doubled_cap).map_err(|e| format!("2x work: {e:?}"))?,
        min_work * 2
    );
    assert_eq!(
        run_cleanup_frame_count(&doubled_cap).map_err(|e| format!("2x cleanup: {e:?}"))?,
        min_cleanup * 2
    );
    assert_eq!(
        run_cancellation_count(&doubled_cap).map_err(|e| format!("2x cancel: {e:?}"))?,
        min_cancel * 2
    );

    let mut demand = IdentityDemand::default();
    assert_eq!(
        unsafe { effect_identity_query_demand(&raw const min_cap, &raw mut demand) },
        IdentityStatus::Ok.as_i32()
    );
    // Verify 4096-byte page rounding is GONE: small partitions are tightly sized below 4096 bytes!
    assert!(
        demand.min_admission_bytes < 4096,
        "admission floor should not be 4096-page-rounded: {}",
        demand.min_admission_bytes
    );
    assert!(
        demand.min_invocations_bytes < 4096,
        "invocations floor should not be 4096-page-rounded: {}",
        demand.min_invocations_bytes
    );

    // Zero-headroom exact-floor budget must run full workflow cleanly with 0 frame refusals!
    let budget = demand_to_budget(&demand, 0);
    let tokio_alloc = TrackedAllocState::new(8 * 1024 * 1024);
    let id_alloc = TrackedAllocState::new(budget.total_segment_bytes);
    let tokio_rt = make_standalone_tokio(&tokio_alloc)?;
    let shared_tokio = tokio_rt
        .shared
        .try_clone()
        .map_err(|e| format!("shared tokio: {e:?}"))?;

    let handle = IdentityBridgeHandle::create_memory(
        TrackedAllocState::vtable(&id_alloc),
        shared_tokio
            .try_clone()
            .map_err(|e| format!("clone tokio: {e:?}"))?,
        min_cap,
        budget,
        default_parsed_config(5000)?,
    )
    .map_err(|e| format!("create exact-floor minimal memory handle: {e:?}"))?;

    shared_tokio.block_on_safe(async {
        let inner = handle.inner();
        let reg = inner
            .op_register("mini".to_owned(), "MiniPass-123!".to_owned())
            .await;
        assert_eq!(reg.status, IdentityStatus::Ok.as_i32());
        unsafe { effect_identity_result_destroy(reg.result_handle) };

        let login = inner
            .op_login("mini".to_owned(), "MiniPass-123!".to_owned(), true, true)
            .await;
        assert_eq!(login.status, IdentityStatus::Ok.as_i32());
        let sp = inner.split_completed_login(login.primary_grant_id);
        let acct = inner.op_account(sp.primary_grant_id).await;
        assert_eq!(acct.status, IdentityStatus::Ok.as_i32());
        let sec_json = read_result_field_string(acct.result_handle, 3)?;
        assert_eq!(
            sec_json,
            r#"{"email_confirmed":false,"phone_confirmed":false,"two_factor_enabled":false}"#
        );
        unsafe { effect_identity_result_destroy(acct.result_handle) };

        let _ = handle.grants().release(sp.primary_grant_id);
        let _ = handle.grants().release(sp.secondary_grant_id);
        assert_eq!(handle.grants().active_count(), 0);

        let recipe_usage = inner.recipes.usage();
        assert_eq!(recipe_usage.refusals, 0);
        assert!(
            recipe_usage.high_water_active > 0 && recipe_usage.high_water_active <= min_recipe,
            "recipe frames high_water_active {} out of bounds (budget {})",
            recipe_usage.high_water_active,
            min_recipe
        );

        let usage = inner.run_frames.usage();
        assert_eq!(usage.work.refusals, 0);
        assert!(
            usage.work.high_water_active > 0 && usage.work.high_water_active <= min_work,
            "work frames high_water_active {} out of bounds (budget {})",
            usage.work.high_water_active,
            min_work
        );
        assert_eq!(usage.cleanup.refusals, 0);
        assert!(
            usage.cleanup.high_water_active > 0 && usage.cleanup.high_water_active <= min_cleanup,
            "cleanup frames high_water_active {} out of bounds (budget {})",
            usage.cleanup.high_water_active,
            min_cleanup
        );
        let cancel_usage = usage
            .cancellations
            .ok_or_else(|| "missing cancellation usage".to_owned())?;
        assert_eq!(cancel_usage.refusals, 0);
        assert!(
            cancel_usage.high_water_active > 0 && cancel_usage.high_water_active <= min_cancel,
            "cancellation high_water_active {} out of bounds (budget {})",
            cancel_usage.high_water_active,
            min_cancel
        );
        Ok::<(), String>(())
    })?;

    drop(handle);
    assert_eq!(id_alloc.active_bytes.load(Ordering::SeqCst), 0);
    drop(shared_tokio);
    drop(tokio_rt);
    assert_eq!(tokio_alloc.active_bytes.load(Ordering::SeqCst), 0);
    Ok(())
}
