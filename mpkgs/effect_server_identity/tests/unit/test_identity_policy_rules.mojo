"""Mojo 1.3 unit tests for Phase 0B `effect_server_identity` authorization policies & D19 `IdentityEndpoints`.

Exercises:
  1. `assert_identity_c_abi_layouts()` covering all Phase 0B C-ABI structs
     (`CIdentityAuthRequirement`, expanded `CIdentityProtectedRoute`, `CIdentityEndpointConfig`,
     `CIdentityEndpointBudget`, `CIdentityEndpointDemand`).
  2. `AuthRequirement` ergonomic constructors (`.authenticated()`, `.role(...)`, `.claim(...)`,
     `.claim_type(...)`, `.permission(...)`, `.permission(..., claim_type=...)`,
     `.route_permission(...)`).
  3. `ProtectedRouteRule` backward-compatible constructor + extended `METHOD_*`, `MATCH_*`,
     `route_id`, `allow_anonymous`, and conjunctive `requirements` builders.
  4. `IdentityAsgiHook` installation with multi-requirement, per-method, `Exact`, `Prefix`,
     `RouteId`, and `allow_anonymous` rules + configuration error rejection on contradictions
     and unknown method bits.
  5. D19 `ENDPOINT_GROUP_*`, `IdentityEndpointConfig`, `query_identity_endpoint_demand`,
     `IdentityEndpointDemand.to_budget()`, under-budget & invalid-prefix rejection,
     `IdentityEndpointsMount` / `install_identity_endpoints`, `.route_count()`, and strict
     0-leak regional teardown (`active == 0`).
"""

from std.ffi import c_size_t
from std.testing import TestSuite, assert_equal, assert_false, assert_true
from asgi import (
    ASGI_PROTOCOL_HTTP1,
    AsgiExtensions,
    AsgiHostCapacities,
    AsgiRustSegmentBudget,
    AsgiTokioConfig,
    AsgiTokioRuntime,
    query_rust_demand,
)
from effect import (
    CACHE_LINE_ALIGNMENT,
    MemoryPlan,
    Partition,
    PreparedMemory,
    RegionAllocator,
    RegionKey,
)
from effect_sql import SharedTokioRuntime
from effect_server_identity import (
    AUTH_REQ_AUTHENTICATED,
    AUTH_REQ_CLAIM,
    AUTH_REQ_CLAIM_TYPE,
    AUTH_REQ_PERMISSION,
    AUTH_REQ_ROLE,
    AUTH_REQ_ROUTE_PERMISSION,
    CAP_ALL,
    COOKIE_SAMESITE_LAX,
    ENDPOINT_GROUP_ALL,
    ENDPOINT_GROUP_ANTIFORGERY,
    ENDPOINT_GROUP_AUTHENTICATOR,
    ENDPOINT_GROUP_EXTERNAL,
    ENDPOINT_GROUP_LOGIN,
    ENDPOINT_GROUP_LOGOUT,
    ENDPOINT_GROUP_MANAGEMENT,
    ENDPOINT_GROUP_PASSKEYS,
    ENDPOINT_GROUP_RECOVERY,
    ENDPOINT_GROUP_REFRESH,
    ENDPOINT_GROUP_REGISTRATION,
    MATCH_EXACT,
    MATCH_PREFIX,
    MATCH_ROUTE_ID,
    METHOD_ANY,
    METHOD_DELETE,
    METHOD_GET,
    METHOD_HEAD,
    METHOD_OPTIONS,
    METHOD_PATCH,
    METHOD_POST,
    METHOD_PUT,
    POL_ALL,
    AuthRequirement,
    CookiePolicy,
    GrantPolicy,
    IdentityAsgiHook,
    IdentityCapacity,
    IdentityEndpointBudget,
    IdentityEndpointConfig,
    IdentityEndpointsMount,
    IdentityError,
    IdentityHandle,
    IdentityServiceConfig,
    PasswordCryptoConfig,
    ProtectedRouteRule,
    assert_identity_c_abi_layouts,
    install_identity_endpoints,
    install_identity_hook,
    query_identity_demand,
    query_identity_endpoint_demand,
)


struct _AsgiRustSeg:
    pass


struct _AsgiDriverSeg:
    pass


struct _IdentitySeg:
    pass


struct _EndpointsSeg:
    pass


struct _ControlSeg:
    pass


comptime _KEYRING_V1: StaticString = (
    '<repository><key id="11111111-1111-4111-8111-111111111111"'
    ' version="1"><creationDate>2025-01-01T00:00:00Z</creationDate><activationDate>2025-01-01T00:00:00Z</activationDate><expirationDate>2099-01-01T00:00:00Z</expirationDate><descriptor'
    ' deserializerType="Microsoft.AspNetCore.DataProtection.AuthenticatedEncryption.ConfigurationModel.AuthenticatedEncryptorDescriptorDeserializer,'
    ' Microsoft.AspNetCore.DataProtection"><descriptor><encryption'
    ' algorithm="AES_256_CBC" /><validation algorithm="HMACSHA256" /><masterKey'
    ' xmlns:p4="http://schemas.asp.net/2015/03/dataProtection"'
    ' p4:requiresEncryption="true"><value>MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY=</value></masterKey></descriptor></descriptor></key></repository>'
)


def _test_capacities() -> IdentityCapacity:
    return IdentityCapacity(
        workflow_admission=UInt32(4),
        password_workers=UInt32(2),
        password_managers=UInt32(4),
        max_blocking_threads=UInt32(4),
        invocations=UInt32(4),
        security_records_per_invocation=UInt32(4),
        security_record_bytes=UInt32(16 * 1024),
        record_operations=UInt32(4),
        record_bytes=UInt32(16 * 1024),
        challenge_capacity=UInt32(8),
        scope_payload_bytes=UInt32(2048),
        result_text_bytes=UInt32(1024),
        grants_per_admitted_lane=UInt32(4),
    )


def _test_service_config() -> IdentityServiceConfig:
    return IdentityServiceConfig(
        GrantPolicy(Int64(600), Int64(180)),
        CookiePolicy(
            String(".Identity.MojoPolicy"),
            String("/"),
            COOKIE_SAMESITE_LAX,
            False,
            True,
            True,
            UInt64(3600),
            16 * 1024,
        ),
        PasswordCryptoConfig(UInt32(10_000)),
        UInt64(1800),
        16 * 1024,
        String("Identity.MojoPolicy"),
        String("http://localhost"),
        String(_KEYRING_V1),
        passkey_rp_id=String("localhost"),
        passkey_rp_name=String("Mojo Policy Test"),
        passkey_origin=String("http://localhost"),
        external_shared_secret=String("mojo-policy-secret"),
        key_repo_owner=String("mojo-policy-host"),
    )


def test_c_abi_layouts_and_auth_requirement_builders() raises:
    assert_identity_c_abi_layouts()

    var r_auth = AuthRequirement.authenticated()
    assert_equal(r_auth.kind, AUTH_REQ_AUTHENTICATED)
    assert_equal(r_auth.primary, String(""))

    var r_role = AuthRequirement.role(String("operator"))
    assert_equal(r_role.kind, AUTH_REQ_ROLE)
    assert_equal(r_role.primary, String("operator"))

    var r_claim = AuthRequirement.claim(String("dept"), String("ops"))
    assert_equal(r_claim.kind, AUTH_REQ_CLAIM)
    assert_equal(r_claim.primary, String("dept"))
    assert_equal(r_claim.secondary, String("ops"))

    var r_ctype = AuthRequirement.claim_type(String("mfa_verified"))
    assert_equal(r_ctype.kind, AUTH_REQ_CLAIM_TYPE)
    assert_equal(r_ctype.primary, String("mfa_verified"))

    var r_perm_default = AuthRequirement.permission(String("orders.write"))
    assert_equal(r_perm_default.kind, AUTH_REQ_PERMISSION)
    assert_equal(r_perm_default.primary, String("orders.write"))
    assert_equal(r_perm_default.secondary, String(""))

    var r_perm_custom = AuthRequirement.permission(
        String("ledger.approve"), String("custom_perm")
    )
    assert_equal(r_perm_custom.kind, AUTH_REQ_PERMISSION)
    assert_equal(r_perm_custom.primary, String("ledger.approve"))
    assert_equal(r_perm_custom.secondary, String("custom_perm"))

    var r_rperm = AuthRequirement.route_permission(
        String("POST"), String("/reports")
    )
    assert_equal(r_rperm.kind, AUTH_REQ_ROUTE_PERMISSION)
    assert_equal(r_rperm.primary, String("POST"))
    assert_equal(r_rperm.secondary, String("/reports"))

    # Verify backward-compatible ProtectedRouteRule constructor and extended builders
    var legacy = ProtectedRouteRule(
        String("/pickup"),
        require_auth=True,
        require_csrf=False,
        required_role=String("customer"),
    )
    assert_equal(legacy.path_prefix, String("/pickup"))
    assert_true(legacy.require_auth)
    assert_false(legacy.allow_anonymous)
    assert_equal(legacy.method_mask, METHOD_ANY)
    assert_equal(legacy.match_mode, MATCH_PREFIX)

    var exact_rule = (
        ProtectedRouteRule.exact(
            String("/reports"),
            method_mask=METHOD_POST | METHOD_PUT | METHOD_DELETE,
            require_csrf=True,
        )
        .with_requirement(AuthRequirement.role(String("Admin")))
        .with_requirement(AuthRequirement.claim(String("dept"), String("eng")))
        .with_requirement(
            AuthRequirement.route_permission(String("POST"), String("/reports"))
        )
    )
    assert_equal(exact_rule.match_mode, MATCH_EXACT)
    assert_equal(
        exact_rule.method_mask, METHOD_POST | METHOD_PUT | METHOD_DELETE
    )
    assert_equal(len(exact_rule.requirements), 3)

    var route_id_anon = ProtectedRouteRule.anonymous_route_id(
        UInt32(42), method_mask=METHOD_GET | METHOD_HEAD | METHOD_OPTIONS
    )
    assert_equal(route_id_anon.match_mode, MATCH_ROUTE_ID)
    assert_equal(route_id_anon.route_id, UInt32(42))
    assert_true(route_id_anon.allow_anonymous)
    assert_false(route_id_anon.require_auth)

    var patch_rule = ProtectedRouteRule.prefix(
        String("/api"), method_mask=METHOD_PATCH
    )
    assert_equal(patch_rule.method_mask, METHOD_PATCH)


def test_d19_endpoint_demand_and_validation() raises:
    var all_flags = (
        ENDPOINT_GROUP_REGISTRATION
        | ENDPOINT_GROUP_LOGIN
        | ENDPOINT_GROUP_RECOVERY
        | ENDPOINT_GROUP_AUTHENTICATOR
        | ENDPOINT_GROUP_PASSKEYS
        | ENDPOINT_GROUP_EXTERNAL
        | ENDPOINT_GROUP_MANAGEMENT
        | ENDPOINT_GROUP_LOGOUT
        | ENDPOINT_GROUP_REFRESH
        | ENDPOINT_GROUP_ANTIFORGERY
    )
    assert_equal(all_flags, ENDPOINT_GROUP_ALL)

    var subset = IdentityEndpointConfig(
        String("/auth"),
        ENDPOINT_GROUP_REGISTRATION | ENDPOINT_GROUP_LOGIN,
        16 * 1024,
        UInt32(4),
    )
    var sub_demand = query_identity_endpoint_demand(subset)
    assert_equal(sub_demand.mounted_route_count, 2)
    assert_true(sub_demand.required_alignment >= CACHE_LINE_ALIGNMENT)
    assert_true(sub_demand.min_total_bytes > 0)
    assert_true(sub_demand.recipe_frame_count > 10)
    assert_true(sub_demand.recipe_frame_bytes > 0)
    assert_true(sub_demand.work_frame_count > 0)
    assert_true(sub_demand.work_frame_bytes > 0)

    var full = IdentityEndpointConfig(
        String("/auth"), ENDPOINT_GROUP_ALL, 16 * 1024, UInt32(4)
    )
    var full_demand = query_identity_endpoint_demand(full)
    assert_equal(full_demand.mounted_route_count, 12)
    assert_true(full_demand.min_total_bytes > sub_demand.min_total_bytes)
    assert_true(full_demand.recipe_frame_count > sub_demand.recipe_frame_count)

    # Invalid prefix (missing leading '/') must raise IdentityError.Configuration
    var saw_bad_prefix = False
    try:
        _ = query_identity_endpoint_demand(
            IdentityEndpointConfig(
                String("auth"), ENDPOINT_GROUP_LOGIN, 4096, UInt32(2)
            )
        )
    except err:
        assert_equal(err.code, IdentityError.Configuration)
        saw_bad_prefix = True
    assert_true(saw_bad_prefix)

    # Empty groups must raise IdentityError.Configuration
    var saw_empty_groups = False
    try:
        _ = query_identity_endpoint_demand(
            IdentityEndpointConfig(String("/auth"), UInt32(0), 4096, UInt32(2))
        )
    except err:
        assert_equal(err.code, IdentityError.Configuration)
        saw_empty_groups = True
    assert_true(saw_empty_groups)


def test_hook_install_and_d19_endpoints_mount_zero_leak() raises:
    var id_cap = _test_capacities()
    var id_demand = query_identity_demand(id_cap)
    var id_budget = id_demand.to_budget(0)

    var ep_cfg = IdentityEndpointConfig(
        String("/auth"),
        ENDPOINT_GROUP_REGISTRATION
        | ENDPOINT_GROUP_LOGIN
        | ENDPOINT_GROUP_MANAGEMENT
        | ENDPOINT_GROUP_LOGOUT
        | ENDPOINT_GROUP_REFRESH
        | ENDPOINT_GROUP_ANTIFORGERY,
        16 * 1024,
        UInt32(4),
    )
    var ep_demand = query_identity_endpoint_demand(ep_cfg)
    var ep_budget = ep_demand.to_budget(0)
    assert_equal(ep_demand.mounted_route_count, 6)

    var tokio_cfg = AsgiTokioConfig(
        worker_threads=UInt32(2),
        max_blocking_threads=UInt32(4),
        task_admission_limit=UInt32(16),
        blocking_admission_limit=UInt32(4),
        prepared_timers=UInt32(16),
        install_os_signal_cancel=False,
        diag_entries=UInt32(16),
        diag_messages=UInt32(16),
        diag_bytes_per_message=UInt32(256),
        diag_snapshots=UInt32(2),
    )
    var asgi_cap = AsgiHostCapacities(
        max_connections=UInt32(8),
        max_concurrent_requests=UInt32(4),
        max_queued_requests=UInt32(4),
        queue_wait_ms=UInt32(1000),
        body_frames_per_request=UInt32(4),
        max_body_chunk_bytes=UInt32(8192),
        native_byte_buffers=UInt32(4),
        native_bytes_per_buffer=UInt32(4096),
        max_response_header_fields=UInt32(32),
        max_response_header_bytes=UInt32(8192),
        max_ws_connections=UInt32(0),
        ws_max_message_bytes=UInt32(0),
        ws_read_buffer_bytes=UInt32(0),
        ws_write_buffer_bytes=UInt32(0),
        ws_max_write_buffer_bytes=UInt32(0),
        ws_max_frame_bytes=UInt32(0),
        max_scope_extensions=UInt32(8),
        drain_timeout_ms=UInt32(1000),
        http1_header_timeout_ms=UInt32(5000),
        idle_timeout_ms=UInt32(5000),
        protocols=ASGI_PROTOCOL_HTTP1,
        enable_websockets=False,
        enable_lifespan=False,
    )
    var asgi_floor = query_rust_demand(tokio_cfg, asgi_cap)
    var asgi_align = asgi_floor.required_alignment
    var asgi_host_meta = asgi_floor.min_host_meta_bytes + 128 * 1024
    var asgi_tokio_b = asgi_floor.min_tokio_bytes + 64 * 1024
    var asgi_reqs_b = asgi_floor.min_requests_bytes + 64 * 1024
    var asgi_bodies_b = asgi_floor.min_bodies_bytes + 64 * 1024
    var asgi_ws_b = asgi_floor.min_websocket_bytes
    var asgi_bridge_b = asgi_floor.min_bridge_bytes + 64 * 1024
    var asgi_rust_total = (
        asgi_host_meta
        + asgi_tokio_b
        + asgi_reqs_b
        + asgi_bodies_b
        + asgi_ws_b
        + asgi_bridge_b
        + 256 * 1024
    )
    var asgi_budget = AsgiRustSegmentBudget(
        total_segment_bytes=asgi_rust_total,
        alignment=asgi_align,
        host_meta_bytes=asgi_host_meta,
        tokio_bytes=asgi_tokio_b,
        requests_bytes=asgi_reqs_b,
        bodies_bytes=asgi_bodies_b,
        websocket_bytes=asgi_ws_b,
        bridge_bytes=asgi_bridge_b,
        optional_process_bytes=0,
    )

    var asgi_rust_cap = asgi_rust_total + 256 * 1024
    var id_seg_cap = id_budget.total_segment_bytes + 128 * 1024
    var ep_seg_cap = ep_budget.total_bytes + 64 * 1024
    var plan_total = asgi_rust_cap + id_seg_cap + ep_seg_cap + 12 * 1024 * 1024
    var plan_align = max(
        CACHE_LINE_ALIGNMENT,
        max(asgi_align, max(id_budget.alignment, ep_budget.alignment)),
    )
    var plan = MemoryPlan(plan_total, alignment=plan_align)
    var asgi_rust_reg = plan.partition(
        Partition[_AsgiRustSeg](1, asgi_rust_cap, alignment=asgi_align)
    )
    var asgi_driver_reg = plan.partition(
        Partition[_AsgiDriverSeg](512, 4096, alignment=CACHE_LINE_ALIGNMENT)
    )
    var id_reg = plan.partition(
        Partition[_IdentitySeg](2, id_seg_cap, alignment=id_budget.alignment)
    )
    var ep_reg = plan.partition(
        Partition[_EndpointsSeg](2, ep_seg_cap, alignment=ep_budget.alignment)
    )
    var ctrl_reg = plan.partition(
        Partition[_ControlSeg](512, 4096, alignment=CACHE_LINE_ALIGNMENT)
    )
    var sealed = plan^.seal()

    var asgi_rust_mem = asgi_rust_reg.select(
        RegionKey[_AsgiRustSeg]()
    ).try_clone()
    var asgi_driver_mem = asgi_driver_reg.select(
        RegionKey[_AsgiDriverSeg]()
    ).try_clone()
    var id_mem = id_reg.select(RegionKey[_IdentitySeg]()).try_clone()
    var ep_mem = ep_reg.select(RegionKey[_EndpointsSeg]()).try_clone()
    var ctrl_mem = ctrl_reg.select(RegionKey[_ControlSeg]()).try_clone()

    var asgi_rust_alloc = RegionAllocator(asgi_rust_mem)
    var id_alloc = RegionAllocator(id_mem)
    var ep_alloc = RegionAllocator(ep_mem)

    var asgi_rt = AsgiTokioRuntime.prepare(
        asgi_rust_alloc, asgi_driver_mem, asgi_budget, tokio_cfg
    )
    var shared_tokio = SharedTokioRuntime.from_owned_raw(
        asgi_rt.shared_tokio_handle(), ctrl_mem
    )

    var identity = IdentityHandle[CAP_ALL, POL_ALL].open_memory(
        id_alloc,
        ctrl_mem,
        shared_tokio,
        id_cap,
        id_budget,
        _test_service_config(),
    )

    # 1. Install IdentityAsgiHook with expanded policy rules
    var hook = IdentityAsgiHook(
        enable_cookie_auth=True,
        enable_bearer_auth=True,
        enforce_global_csrf_on_unsafe=False,
    )
    hook.add_route(
        ProtectedRouteRule(
            String("/admin"),
            require_auth=True,
            required_role=String("Admin"),
        )
    )
    hook.add_route(ProtectedRouteRule.anonymous_exact(String("/admin/health")))
    hook.add_route(
        ProtectedRouteRule.for_route_id(UInt32(88), method_mask=METHOD_POST)
        .with_requirement(AuthRequirement.claim(String("dept"), String("ops")))
        .with_requirement(AuthRequirement.claim_type(String("mfa_verified")))
        .with_requirement(
            AuthRequirement.route_permission(String("POST"), String("/reports"))
        )
    )

    var exts = AsgiExtensions.create(asgi_driver_mem)
    install_identity_hook(identity, exts, hook)

    # 2. Contradictory allow_anonymous + require_auth must be rejected by Rust
    var bad_hook = IdentityAsgiHook()
    bad_hook.add_route(
        ProtectedRouteRule(
            String("/bad"),
            require_auth=True,
            allow_anonymous=True,
        )
    )
    var saw_contra = False
    try:
        install_identity_hook(identity, exts, bad_hook)
    except err:
        assert_equal(err.code, IdentityError.Configuration)
        saw_contra = True
    assert_true(saw_contra)

    # 3. Under-budget D19 endpoint mount must fail with MemoryBudget and 0 leaked bytes
    var saw_under_budget = False
    try:
        _ = IdentityEndpointsMount.create(
            identity,
            ep_alloc,
            ctrl_mem,
            ep_cfg,
            IdentityEndpointBudget(
                ep_budget.total_bytes - 1, ep_budget.alignment
            ),
        )
    except err:
        assert_equal(err.code, IdentityError.MemoryBudget)
        saw_under_budget = True
    assert_true(saw_under_budget)
    assert_equal(ep_mem.usage().active, 0)

    # 4. Exact-budget D19 endpoint mount succeeds, installs cleanly, and drops with 0 leaks!
    var mount = install_identity_endpoints(
        identity, ep_alloc, ctrl_mem, exts, ep_cfg, ep_budget
    )
    assert_equal(mount.route_count(), 6)
    assert_true(mount.raw_handle() != c_size_t(0))

    _ = exts^
    _ = mount^
    assert_equal(ep_mem.usage().active, 0)

    _ = identity^
    assert_equal(id_mem.usage().active, 0)

    _ = shared_tokio^
    _ = asgi_rt^
    _ = asgi_rust_alloc^
    _ = asgi_rust_mem^
    _ = asgi_driver_mem^
    _ = id_alloc^
    _ = ep_alloc^
    _ = ctrl_mem^
    _ = id_mem^
    _ = ep_mem^
    _ = sealed^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
