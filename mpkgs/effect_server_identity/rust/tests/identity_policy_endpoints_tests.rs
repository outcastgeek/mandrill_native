//! Rust integration tests for Phase 0B `effect_server_identity` expansions:
//! - Per-method filtering (`METHOD_GET`..`METHOD_OPTIONS`, `METHOD_ANY`, unknown bit rejection)
//! - `MATCH_PREFIX` vs `MATCH_EXACT` vs `MATCH_ROUTE_ID` (`MatchedRouteId(u32)`)
//! - `allow_anonymous` override precedence (`RouteId` > `Exact` > longest `Prefix`,
//!   method-specific > wildcard, fail-closed on equal-precedence ties)
//! - Conjunctive multi-requirement `RoleClaimAuthorizationPolicy` (`Authenticated`, `Role`,
//!   `Claim`, `ClaimType`, `Permission` with default & custom claim types, `RoutePermission`)
//! - D19 `EndpointGroup` bitmask validation, `PreparedWorkflowGroup::frame_demand` accounting,
//!   live HTTP/1.1 mounted D19 endpoints under `route_prefix="/auth"`, and 0-leak teardown.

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
    AsgiHeaderPair, AsgiHostCapacities, AsgiQuickReply, AsgiRustSegmentBudget, AsgiScopeHeaderView,
    AsgiSlice, AsgiStatus, AsgiTokioConfig, AsgiWakeFn,
};
use asgi_server::demand::compute_rust_demand;
use asgi_server::extension_hooks::{
    AsgiBridgeEnv, AsgiBridgeError, AsgiExtensionHook, AsgiExtensionList, MatchedRouteId,
    OwnedExtensionEntry,
};
use asgi_server::{
    asgi_extensions_destroy, asgi_extensions_new, asgi_host_destroy, asgi_host_poll_ready,
    asgi_host_poll_shutdown, asgi_host_request_shutdown, asgi_host_start,
    asgi_tokio_runtime_create, asgi_tokio_runtime_destroy, asgi_tokio_runtime_shared_handle,
};
use effect::effect_sync;
use effect_server::native::http;
use effect_server::{Request, Server, server};
use effect_server_identity_bridge::abi::{
    AUTH_REQ_AUTHENTICATED, AUTH_REQ_CLAIM, AUTH_REQ_CLAIM_TYPE, AUTH_REQ_PERMISSION,
    AUTH_REQ_ROLE, AUTH_REQ_ROUTE_PERMISSION, CAP_ADMIN, CAP_CONSENT, CAP_CONTACT, CAP_EXTERNAL,
    CAP_KEYRING, CAP_PASSWORD, CAP_REQUESTS, CAP_SESSIONS, CAP_SNAPSHOTS, COOKIE_SAMESITE_LAX,
    ENDPOINT_GROUP_ALL, ENDPOINT_GROUP_ANTIFORGERY, ENDPOINT_GROUP_AUTHENTICATOR,
    ENDPOINT_GROUP_EXTERNAL, ENDPOINT_GROUP_LOGIN, ENDPOINT_GROUP_LOGOUT,
    ENDPOINT_GROUP_MANAGEMENT, ENDPOINT_GROUP_PASSKEYS, ENDPOINT_GROUP_RECOVERY,
    ENDPOINT_GROUP_REFRESH, ENDPOINT_GROUP_REGISTRATION, IdentityAsgiHookConfig,
    IdentityAuthRequirement, IdentityCapacities, IdentityConfig, IdentityDemand,
    IdentityEndpointBudget, IdentityEndpointConfig, IdentityEndpointDemand, IdentityProtectedRoute,
    IdentitySegmentBudget, IdentityStatus, MATCH_EXACT, MATCH_PREFIX, MATCH_ROUTE_ID, METHOD_ANY,
    METHOD_DELETE, METHOD_GET, METHOD_POST, METHOD_PUT, POL_BEARER, POL_BROWSER_CSRF, POL_COOKIES,
    POL_MFA, POL_PASSKEYS,
};
use effect_server_identity_bridge::asgi_hook::ParsedAsgiHookConfig;
use effect_server_identity_bridge::endpoints_bridge::{
    ALL_ENDPOINT_GROUPS, count_group_routes, endpoint_group_flag, validate_group_prerequisites,
};
use effect_server_identity_bridge::service::IdentityBridgeHandle;
use effect_server_identity_bridge::{
    effect_identity_create_memory, effect_identity_destroy, effect_identity_endpoints_create,
    effect_identity_endpoints_destroy, effect_identity_endpoints_install_asgi_hook,
    effect_identity_endpoints_route_count, effect_identity_grant_active_count,
    effect_identity_grant_release, effect_identity_install_asgi_hook, effect_identity_query_demand,
    effect_identity_query_endpoint_demand, effect_identity_result_destroy,
    effect_identity_result_field,
};
use http_body_util::{BodyExt, Full};
use hyper::body::Bytes;
use hyper_util::rt::TokioIo;
use mojo_effect_bridge::abi::{BridgeStatus, MojoAllocatorVTable, MojoSlice};
use mojo_effect_bridge::allocator::regional_as_ref;
use mojo_effect_bridge::mojo_bridge_shared_tokio_destroy;
use std::alloc::{Global, Layout};
use std::ffi::c_void;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, Instant};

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

const KEY_ID_1: &str = "11111111-1111-4111-8111-111111111111";
const KEY_MASTER_1: &str = "MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY=";

fn keyring_xml_v1() -> String {
    format!(
        r#"<repository><key id="{KEY_ID_1}" version="1"><creationDate>2025-01-01T00:00:00Z</creationDate><activationDate>2025-01-01T00:00:00Z</activationDate><expirationDate>2099-01-01T00:00:00Z</expirationDate><descriptor deserializerType="Microsoft.AspNetCore.DataProtection.AuthenticatedEncryption.ConfigurationModel.AuthenticatedEncryptorDescriptorDeserializer, Microsoft.AspNetCore.DataProtection"><descriptor><encryption algorithm="AES_256_CBC" /><validation algorithm="HMACSHA256" /><masterKey xmlns:p4="http://schemas.asp.net/2015/03/dataProtection" p4:requiresEncryption="true"><value>{KEY_MASTER_1}</value></masterKey></descriptor></descriptor></key></repository>"#
    )
}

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

const fn default_capacities() -> IdentityCapacities {
    IdentityCapacities {
        workflow_admission: 8,
        password_workers: 2,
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

const fn make_identity_config(
    xml: &str,
    policies: u32,
    capabilities: u32,
    admin_rules: &[effect_server_identity_bridge::abi::IdentityAdminPolicyRule],
) -> IdentityConfig {
    IdentityConfig {
        self_lifetime_secs: 600,
        recent_lifetime_secs: 180,
        session_lifetime_secs: 3600,
        bearer_lifetime_secs: 1800,
        cookie_header_limit_bytes: 16 * 1024,
        bearer_header_limit_bytes: 16 * 1024,
        password_hash_iterations: 10_000,
        enabled_policies: policies,
        enabled_capabilities: capabilities,
        cookie_same_site: COOKIE_SAMESITE_LAX,
        cookie_secure: 0,
        cookie_http_only: 1,
        cookie_allow_refresh: 1,
        auth_scheme: MojoSlice::from_bytes(b"Identity.PolicyTest"),
        cookie_name: MojoSlice::from_bytes(b".Identity.PolicyTest"),
        cookie_path: MojoSlice::from_bytes(b"/"),
        trusted_origin: MojoSlice::from_bytes(b"http://localhost"),
        initial_keyring_xml: MojoSlice::from_bytes(xml.as_bytes()),
        passkey_rp_id: MojoSlice::from_bytes(b"localhost"),
        passkey_rp_name: MojoSlice::from_bytes(b"Identity Policy Test"),
        passkey_origin: MojoSlice::from_bytes(b"http://localhost"),
        external_shared_secret: MojoSlice::from_bytes(b"policy-test-ext-secret"),
        key_repo_owner: MojoSlice::from_bytes(b"policy-test-host"),
        default_registration_roles: MojoSlice::empty(),
        admin_policies_ptr: if admin_rules.is_empty() {
            core::ptr::null()
        } else {
            admin_rules.as_ptr()
        },
        admin_policies_len: admin_rules.len(),
    }
}

const fn default_asgi_tokio_cfg() -> AsgiTokioConfig {
    AsgiTokioConfig {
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
    }
}

const fn default_asgi_capacities() -> AsgiHostCapacities {
    AsgiHostCapacities {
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
    }
}

fn build_asgi_budget(
    tokio_cfg: &AsgiTokioConfig,
    cap: &AsgiHostCapacities,
) -> TestResult<AsgiRustSegmentBudget> {
    let demand = compute_rust_demand(tokio_cfg, cap).map_err(|e| format!("asgi demand: {e:?}"))?;
    Ok(AsgiRustSegmentBudget {
        total_segment_bytes: demand.min_total_bytes + 256 * 1024,
        alignment: demand.required_alignment,
        host_meta_bytes: demand.min_host_meta_bytes + 32 * 1024,
        tokio_bytes: demand.min_tokio_bytes + 64 * 1024,
        requests_bytes: demand.min_requests_bytes + 32 * 1024,
        bodies_bytes: demand.min_bodies_bytes + 32 * 1024,
        websocket_bytes: demand.min_websocket_bytes,
        bridge_bytes: demand.min_bridge_bytes + 32 * 1024,
        optional_process_bytes: 0,
    })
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

const fn make_req(kind: u8, primary: &[u8], secondary: &[u8]) -> IdentityAuthRequirement {
    IdentityAuthRequirement {
        kind,
        pad: [0; 7],
        primary: MojoSlice::from_bytes(primary),
        secondary: MojoSlice::from_bytes(secondary),
    }
}

const fn empty_route() -> IdentityProtectedRoute {
    IdentityProtectedRoute {
        path_prefix: MojoSlice::empty(),
        required_role: MojoSlice::empty(),
        required_permission: MojoSlice::empty(),
        requirements_ptr: core::ptr::null(),
        requirements_len: 0,
        route_id: 0,
        method_mask: METHOD_ANY,
        require_auth: 0,
        require_csrf: 0,
        match_mode: MATCH_PREFIX,
        allow_anonymous: 0,
        pad: [0; 6],
    }
}

/// Test-only `AsgiExtensionHook` injecting `MatchedRouteId(u32)` based on an `X-Test-Route-Id`
/// request header so `MATCH_ROUTE_ID` precedence can be tested end-to-end over live HTTP/1.1.
struct InjectMatchedRouteIdHook;

impl AsgiExtensionHook for InjectMatchedRouteIdHook {
    fn apply_to_server(
        &self,
        srv: Server<AsgiBridgeError, AsgiBridgeEnv>,
    ) -> Result<Server<AsgiBridgeError, AsgiBridgeEnv>, AsgiBridgeError> {
        Ok(server! {
            source: srv,
            before_environment: move |request: Request| {
                if let Some(val) = request.headers().get("x-test-route-id")
                    && let Ok(s) = val.to_str()
                    && let Ok(id) = s.trim().parse::<u32>()
                {
                    request.insert_extension(MatchedRouteId(id));
                }
                effect_sync! { body: || (), }
            },
        })
    }

    fn project_scope_extensions(&self, _request: &Request, _out: &mut Vec<OwnedExtensionEntry>) {}
}

unsafe extern "C" fn simple_ok_start(
    _app_ctx: *mut c_void,
    _rust_invocation: *mut c_void,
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
    let mut reply = AsgiQuickReply::empty();
    reply.status = 200;
    reply.body_kind = ASGI_QUICK_BODY_STATIC;
    reply.header_count = 1;
    reply.headers[0] = AsgiHeaderPair {
        name: AsgiSlice::from_bytes(b"content-type"),
        value: AsgiSlice::from_bytes(b"text/plain; charset=utf-8"),
    };
    reply.static_body = AsgiSlice::from_bytes(b"ALLOWED");
    if !out_quick_reply.is_null() {
        unsafe { out_quick_reply.write(reply) };
    }
    AsgiStatus::DoneQuickReply.as_i32()
}

const unsafe extern "C" fn noop_poll(_: *mut c_void) -> i32 {
    AsgiStatus::Ok.as_i32()
}
const unsafe extern "C" fn noop_cancel(_: *mut c_void) {}
const unsafe extern "C" fn noop_destroy(_: *mut c_void) {}
const unsafe extern "C" fn noop_wake(_: *mut c_void) {}

async fn send_http1_with_body(
    port: u16,
    method: http::Method,
    path: &str,
    headers: &[(&str, &str)],
    body_bytes: &[u8],
) -> TestResult<(u16, Vec<(String, String)>, String)> {
    let stream = tokio::net::TcpStream::connect(("127.0.0.1", port))
        .await
        .map_err(|e| format!("tcp connect: {e}"))?;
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
        .body(Full::new(Bytes::copy_from_slice(body_bytes)))
        .map_err(|e| format!("build req: {e}"))?;
    let resp = sender
        .send_request(req)
        .await
        .map_err(|e| format!("send req: {e}"))?;
    let status = resp.status().as_u16();
    let resp_headers: Vec<(String, String)> = resp
        .headers()
        .iter()
        .map(|(k, v)| {
            (
                k.as_str().to_owned(),
                v.to_str().unwrap_or_default().to_owned(),
            )
        })
        .collect();
    let body = resp
        .into_body()
        .collect()
        .await
        .map_err(|e| format!("read body: {e}"))?
        .to_bytes();
    let text = String::from_utf8(body.to_vec()).map_err(|e| format!("utf8 body: {e}"))?;
    Ok((status, resp_headers, text))
}

// ---------------------------------------------------------------------------
// 1. Validation Tests: Route Rules, Requirements & D19 EndpointGroup Demand
// ---------------------------------------------------------------------------

#[test]
fn route_policy_validation_rejects_invalid_masks_modes_and_contradictions() {
    // Unknown method bit (bit 7 = 128) rejected with Configuration
    let mut r_bad_method = empty_route();
    r_bad_method.path_prefix = MojoSlice::from_bytes(b"/api");
    r_bad_method.method_mask = 1 << 7;
    r_bad_method.require_auth = 1;
    let cfg = IdentityAsgiHookConfig {
        enable_cookie_auth: 1,
        enable_bearer_auth: 0,
        enforce_global_csrf_on_unsafe: 0,
        pad: [0; 5],
        routes: &raw const r_bad_method,
        route_count: 1,
    };
    assert_eq!(
        ParsedAsgiHookConfig::from_abi(&cfg).err(),
        Some(IdentityStatus::Configuration)
    );

    // Unknown match_mode rejected with Configuration
    let mut r_bad_mode = empty_route();
    r_bad_mode.path_prefix = MojoSlice::from_bytes(b"/api");
    r_bad_mode.match_mode = 9;
    let cfg2 = IdentityAsgiHookConfig {
        routes: &raw const r_bad_mode,
        route_count: 1,
        ..cfg
    };
    assert_eq!(
        ParsedAsgiHookConfig::from_abi(&cfg2).err(),
        Some(IdentityStatus::Configuration)
    );

    // MATCH_EXACT missing leading '/' rejected
    let mut r_bad_exact = empty_route();
    r_bad_exact.path_prefix = MojoSlice::from_bytes(b"relative/path");
    r_bad_exact.match_mode = MATCH_EXACT;
    r_bad_exact.require_auth = 1;
    let cfg3 = IdentityAsgiHookConfig {
        routes: &raw const r_bad_exact,
        route_count: 1,
        ..cfg
    };
    assert_eq!(
        ParsedAsgiHookConfig::from_abi(&cfg3).err(),
        Some(IdentityStatus::Configuration)
    );

    // Contradictory allow_anonymous=1 + require_auth=1 rejected
    let mut r_contra = empty_route();
    r_contra.path_prefix = MojoSlice::from_bytes(b"/public");
    r_contra.allow_anonymous = 1;
    r_contra.require_auth = 1;
    let cfg4 = IdentityAsgiHookConfig {
        routes: &raw const r_contra,
        route_count: 1,
        ..cfg
    };
    assert_eq!(
        ParsedAsgiHookConfig::from_abi(&cfg4).err(),
        Some(IdentityStatus::Configuration)
    );

    // Contradictory allow_anonymous=1 + requirements rejected
    let reqs = [make_req(AUTH_REQ_ROLE, b"Admin", b"")];
    let mut r_contra_req = empty_route();
    r_contra_req.path_prefix = MojoSlice::from_bytes(b"/public");
    r_contra_req.allow_anonymous = 1;
    r_contra_req.requirements_ptr = reqs.as_ptr();
    r_contra_req.requirements_len = reqs.len();
    let cfg5 = IdentityAsgiHookConfig {
        routes: &raw const r_contra_req,
        route_count: 1,
        ..cfg
    };
    assert_eq!(
        ParsedAsgiHookConfig::from_abi(&cfg5).err(),
        Some(IdentityStatus::Configuration)
    );

    // Unknown requirement kind rejected
    let bad_req = [make_req(99, b"foo", b"")];
    let mut r_bad_req = empty_route();
    r_bad_req.path_prefix = MojoSlice::from_bytes(b"/api");
    r_bad_req.requirements_ptr = bad_req.as_ptr();
    r_bad_req.requirements_len = bad_req.len();
    let cfg6 = IdentityAsgiHookConfig {
        routes: &raw const r_bad_req,
        route_count: 1,
        ..cfg
    };
    assert_eq!(
        ParsedAsgiHookConfig::from_abi(&cfg6).err(),
        Some(IdentityStatus::Configuration)
    );

    // Null requirements_ptr with requirements_len > 0 rejected with Invalid
    let mut r_null_req = empty_route();
    r_null_req.path_prefix = MojoSlice::from_bytes(b"/api");
    r_null_req.requirements_len = 1;
    let cfg7 = IdentityAsgiHookConfig {
        routes: &raw const r_null_req,
        route_count: 1,
        ..cfg
    };
    assert_eq!(
        ParsedAsgiHookConfig::from_abi(&cfg7).err(),
        Some(IdentityStatus::Invalid)
    );
}

#[test]
fn d19_endpoint_group_config_and_prepared_workflow_demand_validation() {
    // All 10 EndpointGroup variants map 1-for-1 onto ENDPOINT_GROUP_ALL
    let mut combined_flags = 0u32;
    for (flag, group) in ALL_ENDPOINT_GROUPS {
        assert_eq!(endpoint_group_flag(group), flag);
        combined_flags |= flag;
    }
    assert_eq!(combined_flags, ENDPOINT_GROUP_ALL);

    let (unguarded_all, guarded_all) = count_group_routes(ENDPOINT_GROUP_ALL);
    assert_eq!(unguarded_all, 10);
    assert_eq!(guarded_all, 2);

    // Prerequisite checks reject missing capability/policy cleanly
    assert_eq!(
        validate_group_prerequisites(ENDPOINT_GROUP_LOGIN, POL_ALL, 0),
        Err(IdentityStatus::MissingCapability)
    );
    assert_eq!(
        validate_group_prerequisites(ENDPOINT_GROUP_RECOVERY, POL_ALL, 0),
        Err(IdentityStatus::MissingCapability)
    );
    assert_eq!(
        validate_group_prerequisites(ENDPOINT_GROUP_EXTERNAL, POL_ALL, CAP_PASSWORD),
        Err(IdentityStatus::MissingCapability)
    );
    assert_eq!(
        validate_group_prerequisites(ENDPOINT_GROUP_AUTHENTICATOR, POL_COOKIES, CAP_ALL),
        Err(IdentityStatus::MissingPolicy)
    );
    assert_eq!(
        validate_group_prerequisites(ENDPOINT_GROUP_PASSKEYS, POL_COOKIES, CAP_ALL),
        Err(IdentityStatus::MissingPolicy)
    );
    assert_eq!(
        validate_group_prerequisites(ENDPOINT_GROUP_REFRESH, POL_COOKIES, CAP_ALL),
        Err(IdentityStatus::MissingPolicy)
    );
    assert_eq!(
        validate_group_prerequisites(ENDPOINT_GROUP_ANTIFORGERY, POL_COOKIES, CAP_ALL),
        Err(IdentityStatus::MissingPolicy)
    );
    assert_eq!(
        validate_group_prerequisites(ENDPOINT_GROUP_LOGOUT, 0, CAP_ALL),
        Err(IdentityStatus::MissingPolicy)
    );
    assert_eq!(
        validate_group_prerequisites(ENDPOINT_GROUP_ALL, POL_ALL, CAP_ALL),
        Ok(())
    );

    // Demand query rejects invalid prefix, zero groups, unknown group bit, zero bounds
    let mut demand = IdentityEndpointDemand::default();
    let bad_prefix = IdentityEndpointConfig {
        route_prefix: MojoSlice::from_bytes(b"auth-without-slash"),
        max_body_bytes: 8192,
        enabled_groups: ENDPOINT_GROUP_LOGIN,
        concurrent_requests: 4,
    };
    assert_eq!(
        unsafe { effect_identity_query_endpoint_demand(&raw const bad_prefix, &raw mut demand) },
        IdentityStatus::Configuration.as_i32()
    );

    let empty_groups = IdentityEndpointConfig {
        route_prefix: MojoSlice::from_bytes(b"/auth"),
        max_body_bytes: 8192,
        enabled_groups: 0,
        concurrent_requests: 4,
    };
    assert_eq!(
        unsafe { effect_identity_query_endpoint_demand(&raw const empty_groups, &raw mut demand) },
        IdentityStatus::Configuration.as_i32()
    );

    let unknown_group = IdentityEndpointConfig {
        route_prefix: MojoSlice::from_bytes(b"/auth"),
        max_body_bytes: 8192,
        enabled_groups: 1 << 15,
        concurrent_requests: 4,
    };
    assert_eq!(
        unsafe { effect_identity_query_endpoint_demand(&raw const unknown_group, &raw mut demand) },
        IdentityStatus::Configuration.as_i32()
    );

    // Valid demand query for subset vs all 10 groups scales strictly and reports exact fields
    let subset_cfg = IdentityEndpointConfig {
        route_prefix: MojoSlice::from_bytes(b"/auth"),
        max_body_bytes: 8192,
        enabled_groups: ENDPOINT_GROUP_REGISTRATION | ENDPOINT_GROUP_LOGIN,
        concurrent_requests: 4,
    };
    let mut subset_demand = IdentityEndpointDemand::default();
    assert_eq!(
        unsafe {
            effect_identity_query_endpoint_demand(&raw const subset_cfg, &raw mut subset_demand)
        },
        IdentityStatus::Ok.as_i32()
    );
    assert_eq!(subset_demand.mounted_route_count, 2);
    assert!(subset_demand.required_alignment >= 64);
    assert!(subset_demand.min_total_bytes > 0);
    assert!(subset_demand.recipe_frame_count > 10);
    assert!(subset_demand.recipe_frame_bytes > 0);
    assert!(subset_demand.work_frame_count > 0);
    assert!(subset_demand.work_frame_bytes > 0);

    let all_cfg = IdentityEndpointConfig {
        route_prefix: MojoSlice::from_bytes(b"/auth"),
        max_body_bytes: 8192,
        enabled_groups: ENDPOINT_GROUP_ALL,
        concurrent_requests: 4,
    };
    let mut all_demand = IdentityEndpointDemand::default();
    assert_eq!(
        unsafe { effect_identity_query_endpoint_demand(&raw const all_cfg, &raw mut all_demand) },
        IdentityStatus::Ok.as_i32()
    );
    assert_eq!(all_demand.mounted_route_count, 12);
    assert!(all_demand.recipe_frame_count > subset_demand.recipe_frame_count);
    assert!(all_demand.min_total_bytes > subset_demand.min_total_bytes);
}

// ---------------------------------------------------------------------------
// 2. Live HTTP/1.1 End-to-End: Method Masks, Exact/Prefix/RouteId,
//    allow_anonymous Precedence, and Multi-Requirement RoleClaimAuthorizationPolicy
// ---------------------------------------------------------------------------

#[test]
fn live_asgi_method_exact_route_id_allow_anonymous_and_multi_requirements() -> TestResult<()> {
    let asgi_tokio_cfg = default_asgi_tokio_cfg();
    let asgi_cap = default_asgi_capacities();
    let asgi_budget = build_asgi_budget(&asgi_tokio_cfg, &asgi_cap)?;
    let asgi_alloc = TrackedAllocState::new(asgi_budget.total_segment_bytes + 1024 * 1024);
    let asgi_vt = TrackedAllocState::asgi_vtable(&asgi_alloc);
    let mut rt_st = -1;
    let asgi_rt = unsafe {
        asgi_tokio_runtime_create(
            &raw const asgi_vt,
            &raw const asgi_budget,
            &raw const asgi_tokio_cfg,
            &raw mut rt_st,
        )
    };
    assert_eq!(rt_st, AsgiStatus::Ok.as_i32());
    let shared_tokio_ptr = unsafe { asgi_tokio_runtime_shared_handle(asgi_rt) };
    assert!(!shared_tokio_ptr.is_null());
    let shared_tokio = unsafe { &*shared_tokio_ptr };

    let id_cap = default_capacities();
    let mut id_demand = IdentityDemand::default();
    assert_eq!(
        unsafe { effect_identity_query_demand(&raw const id_cap, &raw mut id_demand) },
        IdentityStatus::Ok.as_i32()
    );
    let id_budget = demand_to_budget(&id_demand, 0);
    let id_alloc = TrackedAllocState::new(id_budget.total_segment_bytes);
    let id_vt = TrackedAllocState::vtable(&id_alloc);
    let xml = keyring_xml_v1();
    let admin_rules = [
        effect_server_identity_bridge::abi::IdentityAdminPolicyRule {
            op_kind: effect_server_identity_bridge::abi::PERM_OP_ROLE_CREATE,
            req_kind: effect_server_identity_bridge::abi::AUTH_REQ_ROLE,
            require_recent: 0,
            pad: [0; 5],
            primary: MojoSlice::from_bytes(b"SuperAdmin"),
            secondary: MojoSlice::empty(),
        },
        effect_server_identity_bridge::abi::IdentityAdminPolicyRule {
            op_kind: effect_server_identity_bridge::abi::PERM_OP_MEMBERSHIP_ADD,
            req_kind: effect_server_identity_bridge::abi::AUTH_REQ_ROLE,
            require_recent: 0,
            pad: [0; 5],
            primary: MojoSlice::from_bytes(b"SuperAdmin"),
            secondary: MojoSlice::empty(),
        },
        effect_server_identity_bridge::abi::IdentityAdminPolicyRule {
            op_kind: effect_server_identity_bridge::abi::PERM_OP_ACCOUNT_MUTATION,
            req_kind: effect_server_identity_bridge::abi::AUTH_REQ_ROLE,
            require_recent: 0,
            pad: [0; 5],
            primary: MojoSlice::from_bytes(b"SuperAdmin"),
            secondary: MojoSlice::empty(),
        },
    ];
    let id_cfg = make_identity_config(&xml, POL_ALL, CAP_ALL, &admin_rules);
    let mut id_st = -1;
    let id_handle_ptr = unsafe {
        effect_identity_create_memory(
            &raw const id_vt,
            shared_tokio_ptr,
            &raw const id_cap,
            &raw const id_budget,
            &raw const id_cfg,
            &raw mut id_st,
        )
    };
    assert_eq!(id_st, IdentityStatus::Ok.as_i32());
    assert!(!id_handle_ptr.is_null());

    // Create 2 users:
    // - `rich_user`: Admin role + claims (department=engineering, tier=gold, custom_perm=ledger.approve, permission=POST /reports)
    // - `plain_user`: no roles, no extra claims
    let (rich_cookie, plain_cookie) = {
        let bridge = unsafe { regional_as_ref::<IdentityBridgeHandle>(id_handle_ptr.cast()) }
            .ok_or("live bridge handle")?;
        let inner = Arc::clone(bridge.inner());
        shared_tokio.block_on_safe(async move {
            let r1 = inner
                .run_identity_effect(
                    inner.effect_register("rich_user".to_owned(), "RichPass-123!".to_owned()),
                )
                .await;
            assert_eq!(r1.status, IdentityStatus::Ok.as_i32());
            unsafe { effect_identity_result_destroy(r1.result_handle) };
            let rich_uid = r1.user_id;

            let r2 = inner
                .run_identity_effect(
                    inner.effect_register("plain_user".to_owned(), "PlainPass-123!".to_owned()),
                )
                .await;
            assert_eq!(r2.status, IdentityStatus::Ok.as_i32());
            unsafe { effect_identity_result_destroy(r2.result_handle) };

            let l_r = inner
                .run_identity_effect(inner.effect_login(
                    "rich_user".to_owned(),
                    "RichPass-123!".to_owned(),
                    true,
                    true,
                ))
                .await;
            assert_eq!(l_r.status, IdentityStatus::Ok.as_i32());
            let split = inner.split_completed_login(l_r.primary_grant_id);
            let self_g = split.primary_grant_id;
            unsafe { effect_identity_grant_release(id_handle_ptr, split.secondary_grant_id) };

            // Bootstrap SuperAdmin onto rich_user via the single-use startup bootstrap gate.
            let boot_gid = inner
                .acquire_bootstrap_grant()
                .map_err(|e| format!("acquire bootstrap: {e:?}"))?;
            let boot = inner
                .op_bootstrap_apply(
                    boot_gid,
                    effect_server_identity_bridge::service::ParsedBootstrapPlan {
                        roles: vec!["SuperAdmin".to_owned()],
                        role_claims: Vec::new(),
                        accounts: vec![(
                            "rich_user".to_owned(),
                            "RichPass-123!".to_owned(),
                            vec!["SuperAdmin".to_owned()],
                        )],
                    },
                )
                .await;
            assert_eq!(boot.status, IdentityStatus::Ok.as_i32());

            // Create Admin role and assign to rich_user
            let auth_role = inner
                .run_identity_effect(inner.effect_authorize_once(
                    self_g,
                    "role:create".to_owned(),
                    "roles".to_owned(),
                    effect_server_identity_bridge::abi::PERM_TARGET_ROLES,
                    [0; 16],
                    effect_server_identity_bridge::abi::PERM_OP_ROLE_CREATE,
                    false,
                ))
                .await;
            assert_eq!(auth_role.status, IdentityStatus::Ok.as_i32());
            let cr = inner
                .run_identity_effect(
                    inner.effect_create_role(auth_role.primary_grant_id, "Admin".to_owned()),
                )
                .await;
            assert_eq!(cr.status, IdentityStatus::Ok.as_i32());
            unsafe {
                effect_identity_result_destroy(cr.result_handle);
                effect_identity_grant_release(id_handle_ptr, auth_role.primary_grant_id);
            }

            let auth_mem = inner
                .run_identity_effect(inner.effect_authorize_once(
                    self_g,
                    "role:assign".to_owned(),
                    "account".to_owned(),
                    effect_server_identity_bridge::abi::PERM_TARGET_ACCOUNT,
                    rich_uid,
                    effect_server_identity_bridge::abi::PERM_OP_MEMBERSHIP_ADD,
                    false,
                ))
                .await;
            assert_eq!(auth_mem.status, IdentityStatus::Ok.as_i32());
            let assign = inner
                .run_identity_effect(
                    inner.effect_mutate_account_role(
                        auth_mem.primary_grant_id,
                        effect_server_identity::native::identity::models::UserId::parse(
                            uuid::Uuid::from_bytes(rich_uid).to_string(),
                        )
                        .map_err(|e| format!("{e:?}"))?,
                        "Admin".to_owned(),
                        true,
                    ),
                )
                .await;
            assert_eq!(assign.status, IdentityStatus::Ok.as_i32());
            unsafe { effect_identity_grant_release(id_handle_ptr, auth_mem.primary_grant_id) };

            // Add user claims: department=engineering, tier=gold, custom_perm=ledger.approve, permission=POST /reports
            let uid_obj = effect_server_identity::native::identity::models::UserId::parse(
                uuid::Uuid::from_bytes(rich_uid).to_string(),
            )
            .map_err(|e| format!("{e:?}"))?;
            for (ct, cv) in [
                ("department", "engineering"),
                ("tier", "gold"),
                ("custom_perm", "ledger.approve"),
                ("permission", "POST /reports"),
            ] {
                let auth_uc = inner
                    .run_identity_effect(inner.effect_authorize_once(
                        self_g,
                        "accounts.claim.add".to_owned(),
                        "account".to_owned(),
                        effect_server_identity_bridge::abi::PERM_TARGET_ACCOUNT,
                        rich_uid,
                        effect_server_identity_bridge::abi::PERM_OP_ACCOUNT_MUTATION,
                        false,
                    ))
                    .await;
                assert_eq!(auth_uc.status, IdentityStatus::Ok.as_i32());
                let mut_c = inner
                    .run_identity_effect(inner.effect_mutate_user_claim(
                        auth_uc.primary_grant_id,
                        uid_obj,
                        ct.to_owned(),
                        cv.to_owned(),
                        true,
                    ))
                    .await;
                assert_eq!(mut_c.status, IdentityStatus::Ok.as_i32());
            }
            unsafe { effect_identity_grant_release(id_handle_ptr, self_g) };

            // Sign in both users for fresh cookie tickets
            let l_r2 = inner
                .run_identity_effect(inner.effect_login(
                    "rich_user".to_owned(),
                    "RichPass-123!".to_owned(),
                    true,
                    true,
                ))
                .await;
            let c_r = inner
                .run_identity_effect(inner.effect_sign_in_cookie(l_r2.primary_grant_id))
                .await;
            let rich_c = extract_cookie_pair(&read_result_field_string(c_r.result_handle, 0)?);
            unsafe {
                effect_identity_result_destroy(c_r.result_handle);
                effect_identity_grant_release(id_handle_ptr, c_r.primary_grant_id);
            }

            let l_p = inner
                .run_identity_effect(inner.effect_login(
                    "plain_user".to_owned(),
                    "PlainPass-123!".to_owned(),
                    true,
                    true,
                ))
                .await;
            let c_p = inner
                .run_identity_effect(inner.effect_sign_in_cookie(l_p.primary_grant_id))
                .await;
            let plain_c = extract_cookie_pair(&read_result_field_string(c_p.result_handle, 0)?);
            unsafe {
                effect_identity_result_destroy(c_p.result_handle);
                effect_identity_grant_release(id_handle_ptr, c_p.primary_grant_id);
            }
            Ok::<_, String>((rich_c, plain_c))
        })?
    };

    // Build extension list: inject MatchedRouteId BEFORE IdentityAsgiHook
    let ext_list = asgi_extensions_new();
    unsafe {
        (&mut *ext_list.cast::<AsgiExtensionList>()).push(Arc::new(InjectMatchedRouteIdHook));
    }

    let reqs_multi = [
        make_req(AUTH_REQ_AUTHENTICATED, b"", b""),
        make_req(AUTH_REQ_ROLE, b"Admin", b""),
        make_req(AUTH_REQ_CLAIM, b"department", b"engineering"),
        make_req(AUTH_REQ_CLAIM_TYPE, b"tier", b""),
        make_req(AUTH_REQ_PERMISSION, b"ledger.approve", b"custom_perm"),
        make_req(AUTH_REQ_ROUTE_PERMISSION, b" post ", b" /reports "),
    ];
    let reqs_auth_only = [make_req(AUTH_REQ_AUTHENTICATED, b"", b"")];
    let reqs_admin = [make_req(AUTH_REQ_ROLE, b"Admin", b"")];

    let routes = [
        // 1. Broad prefix /admin requires Admin role (any method)
        {
            let mut r = empty_route();
            r.path_prefix = MojoSlice::from_bytes(b"/admin");
            r.require_auth = 1;
            r.requirements_ptr = reqs_admin.as_ptr();
            r.requirements_len = reqs_admin.len();
            r
        },
        // 2. Exact /admin/health allows anonymous (Exact > Prefix)
        {
            let mut r = empty_route();
            r.path_prefix = MojoSlice::from_bytes(b"/admin/health");
            r.match_mode = MATCH_EXACT;
            r.allow_anonymous = 1;
            r
        },
        // 3. Longer prefix /admin/public allows anonymous (Prefix len 13 > len 6)
        {
            let mut r = empty_route();
            r.path_prefix = MojoSlice::from_bytes(b"/admin/public");
            r.match_mode = MATCH_PREFIX;
            r.allow_anonymous = 1;
            r
        },
        // 4. Even longer prefix /admin/public/secret requires auth (Prefix len 20 > len 13)
        {
            let mut r = empty_route();
            r.path_prefix = MojoSlice::from_bytes(b"/admin/public/secret");
            r.match_mode = MATCH_PREFIX;
            r.require_auth = 1;
            r.requirements_ptr = reqs_auth_only.as_ptr();
            r.requirements_len = reqs_auth_only.len();
            r
        },
        // 5. RouteId 77 allows anonymous (RouteId > Exact & Prefix)
        {
            let mut r = empty_route();
            r.match_mode = MATCH_ROUTE_ID;
            r.route_id = 77;
            r.allow_anonymous = 1;
            r
        },
        // 6. RouteId 88 requires Admin (RouteId > Exact anonymous /admin/health)
        {
            let mut r = empty_route();
            r.match_mode = MATCH_ROUTE_ID;
            r.route_id = 88;
            r.require_auth = 1;
            r.requirements_ptr = reqs_admin.as_ptr();
            r.requirements_len = reqs_admin.len();
            r
        },
        // 7. Per-method exact /items: ANY protected, GET anonymous (method-specific > wildcard)
        {
            let mut r = empty_route();
            r.path_prefix = MojoSlice::from_bytes(b"/items");
            r.match_mode = MATCH_EXACT;
            r.method_mask = METHOD_ANY;
            r.require_auth = 1;
            r
        },
        {
            let mut r = empty_route();
            r.path_prefix = MojoSlice::from_bytes(b"/items");
            r.match_mode = MATCH_EXACT;
            r.method_mask = METHOD_GET;
            r.allow_anonymous = 1;
            r
        },
        // 8. Multi-method POST|PUT|DELETE on /reports requires ALL 6 conjunctive requirements
        {
            let mut r = empty_route();
            r.path_prefix = MojoSlice::from_bytes(b"/reports");
            r.match_mode = MATCH_EXACT;
            r.method_mask = METHOD_POST | METHOD_PUT | METHOD_DELETE;
            r.require_auth = 1;
            r.requirements_ptr = reqs_multi.as_ptr();
            r.requirements_len = reqs_multi.len();
            r
        },
        // 9. Equal-precedence tie on Exact /tie (GET): protective + anonymous -> fail-closed (401)
        {
            let mut r = empty_route();
            r.path_prefix = MojoSlice::from_bytes(b"/tie");
            r.match_mode = MATCH_EXACT;
            r.method_mask = METHOD_GET;
            r.require_auth = 1;
            r
        },
        {
            let mut r = empty_route();
            r.path_prefix = MojoSlice::from_bytes(b"/tie");
            r.match_mode = MATCH_EXACT;
            r.method_mask = METHOD_GET;
            r.allow_anonymous = 1;
            r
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
    assert_eq!(
        unsafe {
            effect_identity_install_asgi_hook(id_handle_ptr, ext_list.cast(), &raw const hook_cfg)
        },
        IdentityStatus::Ok.as_i32()
    );

    // Start live ASGI server
    let app_vtable = AsgiAppVTable {
        app_ctx: core::ptr::null_mut(),
        start: simple_ok_start,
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
    assert_eq!(host_st, AsgiStatus::Ok.as_i32());

    let mut bound = AsgiBoundAddr::default();
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        if unsafe { asgi_host_poll_ready(host, &raw mut bound) } == AsgiStatus::Ok.as_i32() {
            break;
        }
        assert!(Instant::now() < deadline, "host bind timeout");
        std::thread::sleep(Duration::from_millis(5));
    }
    let port = bound.port;

    shared_tokio.block_on_safe(async {
        // Prefix /admin -> 401 anonymous, 403 plain_user, 200 rich_user
        let (st, _, _) =
            send_http1_with_body(port, http::Method::GET, "/admin/panel", &[], b"").await?;
        assert_eq!(st, 401);
        let (st, _, _) = send_http1_with_body(
            port,
            http::Method::GET,
            "/admin/panel",
            &[("cookie", &plain_cookie)],
            b"",
        )
        .await?;
        assert_eq!(st, 403);
        let (st, _, _) = send_http1_with_body(
            port,
            http::Method::GET,
            "/admin/panel",
            &[("cookie", &rich_cookie)],
            b"",
        )
        .await?;
        assert_eq!(st, 200);

        // Exact anonymous /admin/health overrides Prefix /admin -> 200 anonymous!
        let (st, _, _) =
            send_http1_with_body(port, http::Method::GET, "/admin/health", &[], b"").await?;
        assert_eq!(st, 200);

        // RouteId 88 overrides Exact anonymous /admin/health -> 401 anonymous, 200 rich_user!
        let (st, _, _) = send_http1_with_body(
            port,
            http::Method::GET,
            "/admin/health",
            &[("x-test-route-id", "88")],
            b"",
        )
        .await?;
        assert_eq!(st, 401);
        let (st, _, _) = send_http1_with_body(
            port,
            http::Method::GET,
            "/admin/health",
            &[("x-test-route-id", "88"), ("cookie", &rich_cookie)],
            b"",
        )
        .await?;
        assert_eq!(st, 200);

        // Longer Prefix /admin/public allows anonymous -> 200
        let (st, _, _) =
            send_http1_with_body(port, http::Method::GET, "/admin/public/info", &[], b"").await?;
        assert_eq!(st, 200);

        // Even longer Prefix /admin/public/secret re-protects -> 401 anonymous, 200 plain_user!
        let (st, _, _) =
            send_http1_with_body(port, http::Method::GET, "/admin/public/secret/x", &[], b"")
                .await?;
        assert_eq!(st, 401);
        let (st, _, _) = send_http1_with_body(
            port,
            http::Method::GET,
            "/admin/public/secret/x",
            &[("cookie", &plain_cookie)],
            b"",
        )
        .await?;
        assert_eq!(st, 200);

        // RouteId 77 anonymous overrides Prefix /admin -> 200 anonymous!
        let (st, _, _) = send_http1_with_body(
            port,
            http::Method::GET,
            "/admin/panel",
            &[("x-test-route-id", "77")],
            b"",
        )
        .await?;
        assert_eq!(st, 200);

        // Per-method Exact /items: GET anonymous -> 200, POST protected -> 401
        let (st, _, _) = send_http1_with_body(port, http::Method::GET, "/items", &[], b"").await?;
        assert_eq!(st, 200);
        let (st, _, _) = send_http1_with_body(port, http::Method::POST, "/items", &[], b"").await?;
        assert_eq!(st, 401);

        // Multi-requirement /reports: GET not matched -> 200; POST anonymous -> 401;
        // POST plain_user (missing role/claims/custom_perm/route_perm) -> 403; POST rich_user -> 200!
        let (st, _, _) =
            send_http1_with_body(port, http::Method::GET, "/reports", &[], b"").await?;
        assert_eq!(st, 200);
        let (st, _, _) =
            send_http1_with_body(port, http::Method::POST, "/reports", &[], b"").await?;
        assert_eq!(st, 401);
        let (st, _, _) = send_http1_with_body(
            port,
            http::Method::POST,
            "/reports",
            &[("cookie", &plain_cookie)],
            b"",
        )
        .await?;
        assert_eq!(st, 403);
        let (st, _, _) = send_http1_with_body(
            port,
            http::Method::POST,
            "/reports",
            &[("cookie", &rich_cookie)],
            b"",
        )
        .await?;
        assert_eq!(st, 200);

        // Equal-precedence tie on GET /tie -> fail-closed 401!
        let (st, _, _) = send_http1_with_body(port, http::Method::GET, "/tie", &[], b"").await?;
        assert_eq!(st, 401);

        Ok::<_, String>(())
    })?;

    // Graceful shutdown & 0-leak teardown
    unsafe { asgi_host_request_shutdown(host) };
    let stop_deadline = Instant::now() + Duration::from_secs(5);
    loop {
        if unsafe { asgi_host_poll_shutdown(host, core::ptr::null_mut(), noop_wake) }
            == AsgiStatus::Ok.as_i32()
        {
            break;
        }
        assert!(Instant::now() < stop_deadline, "host shutdown timeout");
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
    unsafe {
        effect_identity_destroy(id_handle_ptr);
        mojo_bridge_shared_tokio_destroy(shared_tokio_ptr);
        asgi_tokio_runtime_destroy(asgi_rt);
    }
    assert_eq!(id_alloc.active_bytes.load(Ordering::SeqCst), 0);
    assert_eq!(asgi_alloc.active_bytes.load(Ordering::SeqCst), 0);
    Ok(())
}

// ---------------------------------------------------------------------------
// 3. Live HTTP/1.1 End-to-End: D19 `IdentityEndpoints` Mounted Under `/auth`
// ---------------------------------------------------------------------------

#[test]
fn live_d19_identity_endpoints_mount_under_auth_prefix_and_zero_leak() -> TestResult<()> {
    let asgi_tokio_cfg = default_asgi_tokio_cfg();
    let asgi_cap = default_asgi_capacities();
    let asgi_budget = build_asgi_budget(&asgi_tokio_cfg, &asgi_cap)?;
    let asgi_alloc = TrackedAllocState::new(asgi_budget.total_segment_bytes + 1024 * 1024);
    let asgi_vt = TrackedAllocState::asgi_vtable(&asgi_alloc);
    let mut rt_st = -1;
    let asgi_rt = unsafe {
        asgi_tokio_runtime_create(
            &raw const asgi_vt,
            &raw const asgi_budget,
            &raw const asgi_tokio_cfg,
            &raw mut rt_st,
        )
    };
    assert_eq!(rt_st, AsgiStatus::Ok.as_i32());
    let shared_tokio = unsafe { asgi_tokio_runtime_shared_handle(asgi_rt) };

    let id_cap = default_capacities();
    let mut id_demand = IdentityDemand::default();
    assert_eq!(
        unsafe { effect_identity_query_demand(&raw const id_cap, &raw mut id_demand) },
        IdentityStatus::Ok.as_i32()
    );
    let id_budget = demand_to_budget(&id_demand, 0);
    let id_alloc = TrackedAllocState::new(id_budget.total_segment_bytes);
    let id_vt = TrackedAllocState::vtable(&id_alloc);
    let xml = keyring_xml_v1();
    let id_cfg = make_identity_config(&xml, POL_ALL, CAP_ALL, &[]);
    let mut id_st = -1;
    let id_handle_ptr = unsafe {
        effect_identity_create_memory(
            &raw const id_vt,
            shared_tokio,
            &raw const id_cap,
            &raw const id_budget,
            &raw const id_cfg,
            &raw mut id_st,
        )
    };
    assert_eq!(id_st, IdentityStatus::Ok.as_i32());

    // Query exact D19 endpoint demand for Registration | Login | Management | Logout | Refresh | Antiforgery
    let groups = ENDPOINT_GROUP_REGISTRATION
        | ENDPOINT_GROUP_LOGIN
        | ENDPOINT_GROUP_MANAGEMENT
        | ENDPOINT_GROUP_LOGOUT
        | ENDPOINT_GROUP_REFRESH
        | ENDPOINT_GROUP_ANTIFORGERY;
    let ep_cfg = IdentityEndpointConfig {
        route_prefix: MojoSlice::from_bytes(b"/auth"),
        max_body_bytes: 16 * 1024,
        enabled_groups: groups,
        concurrent_requests: 4,
    };
    let mut ep_demand = IdentityEndpointDemand::default();
    assert_eq!(
        unsafe { effect_identity_query_endpoint_demand(&raw const ep_cfg, &raw mut ep_demand) },
        IdentityStatus::Ok.as_i32()
    );
    assert_eq!(ep_demand.mounted_route_count, 6);

    // Under-budget mount is strictly refused with MemoryBudget and 0 leaked bytes
    let tiny_alloc = TrackedAllocState::new(ep_demand.min_total_bytes);
    let tiny_vt = TrackedAllocState::vtable(&tiny_alloc);
    let tiny_budget = IdentityEndpointBudget {
        total_bytes: ep_demand.min_total_bytes.saturating_sub(1),
        alignment: ep_demand.required_alignment,
    };
    let mut bad_st = -1;
    let bad_mount = unsafe {
        effect_identity_endpoints_create(
            id_handle_ptr,
            &raw const tiny_vt,
            &raw const ep_cfg,
            &raw const tiny_budget,
            &raw mut bad_st,
        )
    };
    assert!(bad_mount.is_null());
    assert_eq!(bad_st, IdentityStatus::MemoryBudget.as_i32());
    assert_eq!(tiny_alloc.active_bytes.load(Ordering::SeqCst), 0);
    assert_eq!(tiny_alloc.dropped.load(Ordering::SeqCst), 1);

    // Exact-budget mount succeeds!
    let ep_budget = IdentityEndpointBudget {
        total_bytes: ep_demand.min_total_bytes,
        alignment: ep_demand.required_alignment,
    };
    let ep_alloc = TrackedAllocState::new(ep_budget.total_bytes);
    let ep_vt = TrackedAllocState::vtable(&ep_alloc);
    let mut ep_st = -1;
    let ep_handle = unsafe {
        effect_identity_endpoints_create(
            id_handle_ptr,
            &raw const ep_vt,
            &raw const ep_cfg,
            &raw const ep_budget,
            &raw mut ep_st,
        )
    };
    assert_eq!(ep_st, IdentityStatus::Ok.as_i32());
    assert!(!ep_handle.is_null());
    assert_eq!(
        unsafe { effect_identity_endpoints_route_count(ep_handle) },
        6
    );

    // Install BOTH IdentityAsgiHook (cookie+bearer auth extraction) AND D19 IdentityEndpoints
    let ext_list = asgi_extensions_new();
    let hook_cfg = IdentityAsgiHookConfig {
        enable_cookie_auth: 1,
        enable_bearer_auth: 1,
        enforce_global_csrf_on_unsafe: 0,
        pad: [0; 5],
        routes: core::ptr::null(),
        route_count: 0,
    };
    assert_eq!(
        unsafe {
            effect_identity_install_asgi_hook(id_handle_ptr, ext_list.cast(), &raw const hook_cfg)
        },
        IdentityStatus::Ok.as_i32()
    );
    assert_eq!(
        unsafe { effect_identity_endpoints_install_asgi_hook(ep_handle, ext_list.cast()) },
        IdentityStatus::Ok.as_i32()
    );

    let app_vtable = AsgiAppVTable {
        app_ctx: core::ptr::null_mut(),
        start: simple_ok_start,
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
    assert_eq!(host_st, AsgiStatus::Ok.as_i32());

    let mut bound = AsgiBoundAddr::default();
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        if unsafe { asgi_host_poll_ready(host, &raw mut bound) } == AsgiStatus::Ok.as_i32() {
            break;
        }
        assert!(Instant::now() < deadline, "host bind timeout");
        std::thread::sleep(Duration::from_millis(5));
    }
    let port = bound.port;

    let client_rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| format!("{e}"))?;
    client_rt.block_on(async {
        // 1. Unmatched path falls through to ASGI fallback -> 200 ALLOWED
        let (st, _, body) =
            send_http1_with_body(port, http::Method::GET, "/hello", &[], b"").await?;
        assert_eq!(st, 200);
        assert_eq!(body, "ALLOWED");

        // 2. Guarded GET /auth/account anonymous -> 401
        let (st, _, _) =
            send_http1_with_body(port, http::Method::GET, "/auth/account", &[], b"").await?;
        assert_eq!(st, 401);

        // 3. POST /auth/register -> 201 Created
        let (st, _, body) = send_http1_with_body(
            port,
            http::Method::POST,
            "/auth/register",
            &[("content-type", "application/json")],
            br#"{"username":"maya_d19","password":"MayaPassword-123!"}"#,
        )
        .await?;
        assert_eq!(st, 201, "register body={body}");
        assert!(body.contains("maya_d19"), "body={body}");

        // 4. POST /auth/login (cookie mode) -> 200 + Set-Cookie
        let (st, hdrs, body) = send_http1_with_body(
            port,
            http::Method::POST,
            "/auth/login",
            &[("content-type", "application/json")],
            br#"{"username":"maya_d19","password":"MayaPassword-123!","mode":"cookie"}"#,
        )
        .await?;
        assert_eq!(st, 200, "login body={body}");
        let set_cookie = hdrs
            .iter()
            .find(|(k, _)| k.eq_ignore_ascii_case("set-cookie"))
            .map(|(_, v)| extract_cookie_pair(v))
            .ok_or("missing Set-Cookie from /auth/login")?;

        // 5. GET /auth/account with session cookie -> 200 JSON with maya_d19
        let (st, _, body) = send_http1_with_body(
            port,
            http::Method::GET,
            "/auth/account",
            &[("cookie", &set_cookie)],
            b"",
        )
        .await?;
        assert_eq!(st, 200, "account body={body}");
        assert!(body.contains("maya_d19"), "body={body}");

        // 6. GET /auth/antiforgery with trusted Origin -> 200 token + Set-Cookie
        let (st, csrf_hdrs, body) = send_http1_with_body(
            port,
            http::Method::GET,
            "/auth/antiforgery",
            &[("origin", "http://localhost"), ("cookie", &set_cookie)],
            b"",
        )
        .await?;
        assert_eq!(st, 200, "antiforgery body={body}");
        assert!(body.contains("token"), "body={body}");
        let csrf_parsed: serde_json::Value =
            serde_json::from_str(&body).map_err(|e| format!("parse antiforgery json: {e}"))?;
        let csrf_token = csrf_parsed
            .get("token")
            .and_then(serde_json::Value::as_str)
            .ok_or("missing csrf token")?
            .to_owned();
        let csrf_cookie = csrf_hdrs
            .iter()
            .find(|(k, _)| k.eq_ignore_ascii_case("set-cookie"))
            .map(|(_, v)| extract_cookie_pair(v))
            .ok_or("missing Set-Cookie from /auth/antiforgery")?;
        let combined_cookies = format!("{set_cookie}; {csrf_cookie}");

        // 7. POST /auth/login (bearer mode) -> 200 access_token + refresh_token, then POST /auth/refresh
        let (st, _, body) = send_http1_with_body(
            port,
            http::Method::POST,
            "/auth/login",
            &[("content-type", "application/json")],
            br#"{"username":"maya_d19","password":"MayaPassword-123!","mode":"bearer"}"#,
        )
        .await?;
        assert_eq!(st, 200, "bearer login body={body}");
        let parsed: serde_json::Value =
            serde_json::from_str(&body).map_err(|e| format!("parse login json: {e}"))?;
        let refresh_tok = parsed
            .get("refresh_token")
            .and_then(serde_json::Value::as_str)
            .ok_or("missing refresh_token")?;
        let refresh_body = serde_json::json!({ "refresh_token": refresh_tok }).to_string();
        let (st, _, body) = send_http1_with_body(
            port,
            http::Method::POST,
            "/auth/refresh",
            &[("content-type", "application/json")],
            refresh_body.as_bytes(),
        )
        .await?;
        assert_eq!(st, 200, "refresh body={body}");
        assert!(body.contains("access_token"), "body={body}");

        // 8a. POST /auth/logout without CSRF proof -> 403 Forbidden (browser CSRF enforced!)
        let (st, _, body) = send_http1_with_body(
            port,
            http::Method::POST,
            "/auth/logout",
            &[("cookie", &set_cookie)],
            b"",
        )
        .await?;
        assert_eq!(st, 403, "logout without csrf body={body}");

        // 8b. POST /auth/logout with session + CSRF cookie, Origin, and X-CSRF-Token -> 200 signed_out
        let (st, _, body) = send_http1_with_body(
            port,
            http::Method::POST,
            "/auth/logout",
            &[
                ("origin", "http://localhost"),
                ("cookie", &combined_cookies),
                ("x-csrf-token", &csrf_token),
            ],
            b"",
        )
        .await?;
        assert_eq!(st, 200, "logout body={body}");
        assert!(body.contains("signed_out"), "body={body}");

        Ok::<_, String>(())
    })?;

    // Shutdown server FIRST, then destroy IdentityEndpointsHandle & IdentityBridgeHandle -> 0 leaks!
    unsafe { asgi_host_request_shutdown(host) };
    let stop_deadline = Instant::now() + Duration::from_secs(5);
    loop {
        if unsafe { asgi_host_poll_shutdown(host, core::ptr::null_mut(), noop_wake) }
            == AsgiStatus::Ok.as_i32()
        {
            break;
        }
        assert!(Instant::now() < stop_deadline, "host shutdown timeout");
        std::thread::sleep(Duration::from_millis(5));
    }
    unsafe {
        asgi_host_destroy(host);
        asgi_extensions_destroy(ext_list);
        effect_identity_endpoints_destroy(ep_handle);
    }
    assert_eq!(ep_alloc.active_bytes.load(Ordering::SeqCst), 0);
    assert_eq!(
        ep_alloc.allocs.load(Ordering::SeqCst),
        ep_alloc.deallocs.load(Ordering::SeqCst)
    );
    assert_eq!(ep_alloc.dropped.load(Ordering::SeqCst), 1);

    assert_eq!(
        unsafe { effect_identity_grant_active_count(id_handle_ptr) },
        0
    );
    unsafe {
        effect_identity_destroy(id_handle_ptr);
        mojo_bridge_shared_tokio_destroy(shared_tokio);
        asgi_tokio_runtime_destroy(asgi_rt);
    }
    assert_eq!(id_alloc.active_bytes.load(Ordering::SeqCst), 0);
    assert_eq!(asgi_alloc.active_bytes.load(Ordering::SeqCst), 0);
    Ok(())
}
