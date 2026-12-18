"""Phase 7 runtime + unit tests for `@mpkgs/mer` Security (Pyramid 2.0 + ACL + Identity + CSRF),
Sessions & Flash (HMAC-SHA256 SignedCookie over `asgi.cookies`), Static Assets & Vite Manifest,
i18n (`DefaultLocaleNegotiator` + `MerLocalizer`), opt-in `mer.includes.*`, and `MerApp`.
"""

from std.collections import Array, List
from std.testing import assert_equal, assert_false, assert_true
from effect import (
    CACHE_LINE_ALIGNMENT,
    MemoryPlan,
    Partition,
    RegionAllocator,
    RegionKey,
)
from asgi import ASGI_METHOD_GET, ASGI_METHOD_POST
from effect_server_identity import (
    AUTH_REQ_AUTHENTICATED,
    AUTH_REQ_ROLE,
    MATCH_EXACT,
    MATCH_ROUTE_ID,
)
from mer import (
    ACLHelper,
    ALL_PERMISSIONS,
    Allow,
    AllowAllSecurityPolicy,
    Authenticated,
    Configurator,
    DefaultCsrfOptions,
    Deny,
    DenyAllSecurityPolicy,
    Everyone,
    FixedLocaleNegotiator,
    IdentitySecurityPolicy,
    MER_EXT_AVAILABILITY,
    MER_EXT_IDENTITY,
    MER_EXT_IDENTITY_SQL,
    MER_EXT_OTEL,
    MER_EXT_SQL,
    MER_EXT_WEB_SECURITY,
    MerAclAce,
    MerAuthHeaders,
    MerEnv,
    MerLocalizer,
    MerRequest,
    MerResponse,
    MerResponseDraft,
    MerSession,
    QueryStringCacheBuster,
    SAMESITE_LAX,
    SignedCookieSessionCodec,
    SignedCookieSessionConfig,
    ViteAssetManifest,
    ViteManifestEntry,
    build_identity_asgi_hook,
    build_protected_route_rules,
    make_asgi_app,
    mer_availability,
    mer_identity_sql,
    mer_otel,
    mer_sql,
    mer_web_security,
    principals_allowed_by_permission,
    static_path_busted,
    verify_csrf_token,
)
from mer.security import (
    NO_PERMISSION_REQUIRED,
    check_csrf_origin,
    forget,
    remember,
    verify_csrf_or_raise,
)
from mer.testing import (
    DummyTestEnv,
    MerDummyMemory,
    expect_exit_ok,
    run_test_effect_exit,
)


struct _SegCtrl:
    pass


struct _SegPay:
    pass


comptime _SecAppEnv = MerEnv[
    MER_EXT_OTEL
    | MER_EXT_SQL
    | MER_EXT_IDENTITY
    | MER_EXT_IDENTITY_SQL
    | MER_EXT_WEB_SECURITY
    | MER_EXT_AVAILABILITY
]


struct _AdminView:
    pass


struct _PublicView:
    pass


def _contains_str(items: List[String], target: String) -> Bool:
    for i in range(len(items)):
        if items[i] == target:
            return True
    return False


def test_acl_helper_lineage_and_deny_all() raises:
    # Child (admin leaf) denies Everyone except role:admin; parent (root) allows Everyone to view.
    var child_acl = List[MerAclAce]()
    child_acl.append(
        MerAclAce(Allow, String("role:admin"), String(ALL_PERMISSIONS))
    )
    child_acl.append(MerAclAce.deny_all())

    var root_acl = List[MerAclAce]()
    root_acl.append(MerAclAce(Allow, String(Everyone), String("view")))

    var lineage_acls = List[List[MerAclAce]]()
    lineage_acls.append(child_acl^)
    lineage_acls.append(root_acl^)

    var anon = List[String]()
    anon.append(String(Everyone))
    var r_anon = ACLHelper.permits(lineage_acls, anon, String("view"))
    assert_false(Bool(r_anon))

    var admin = List[String]()
    admin.append(String(Everyone))
    admin.append(String(Authenticated))
    admin.append(String("role:admin"))
    var r_admin = ACLHelper.permits(lineage_acls, admin, String("delete"))
    assert_true(Bool(r_admin))

    # Root-only lineage allows anonymous view
    var root_only = List[List[MerAclAce]]()
    var r2 = List[MerAclAce]()
    r2.append(MerAclAce(Allow, String(Everyone), String("view")))
    root_only.append(r2^)
    assert_true(Bool(ACLHelper.permits(root_only, anon, String("view"))))
    assert_false(Bool(ACLHelper.permits(root_only, anon, String("edit"))))


def test_csrf_verification_and_origin_check() raises:
    var plan = MemoryPlan(256 * 1024, alignment=CACHE_LINE_ALIGNMENT)
    var ctrl_reg = plan.partition(
        Partition[_SegCtrl](16, 4096, alignment=CACHE_LINE_ALIGNMENT)
    )
    var pay_reg = plan.partition(
        Partition[_SegPay](16, 4096, alignment=CACHE_LINE_ALIGNMENT)
    )
    var sealed = plan^.seal()
    var ctrl = ctrl_reg.select(RegionKey[_SegCtrl]()).try_clone()
    var pay = RegionAllocator(pay_reg.select(RegionKey[_SegPay]()).try_clone())

    var trusted = List[String]()
    trusted.append(String("https://cafe.example"))
    var opts = DefaultCsrfOptions(
        header_name=String("X-CSRF-Token"),
        param_name=String("csrf_token"),
        check_origin=True,
        trusted_origins=trusted^,
        require_csrf=True,
    )

    var req = MerRequest.dummy(
        String("POST"),
        String("/orders"),
        ctrl.try_clone(),
        pay.try_clone(),
        scheme=String("https"),
        host=String("cafe.example"),
    )
    req.set_dummy_header(String("Origin"), String("https://cafe.example"))
    req.set_dummy_header(String("X-CSRF-Token"), String("tok-secret-123"))

    var ok = verify_csrf_token(req, String("tok-secret-123"), opts)
    assert_true(Bool(ok))
    assert_true(Bool(check_csrf_origin(req, opts)))

    var bad_tok = verify_csrf_token(req, String("wrong-token"), opts)
    assert_false(Bool(bad_tok))

    req.set_dummy_header(String("Origin"), String("https://evil.attacker"))
    var bad_origin = check_csrf_origin(req, opts)
    assert_false(Bool(bad_origin))
    var origin_rejected = False
    try:
        verify_csrf_or_raise[NoneType](req, String("tok-secret-123"), opts)
    except err:
        assert_true(err.is_csrf())
        origin_rejected = True
    assert_true(origin_rejected)

    _ = sealed^


def test_session_flash_and_signed_cookie_hmac() raises:
    var plan = MemoryPlan(256 * 1024, alignment=CACHE_LINE_ALIGNMENT)
    var ctrl_reg = plan.partition(
        Partition[_SegCtrl](16, 4096, alignment=CACHE_LINE_ALIGNMENT)
    )
    var pay_reg = plan.partition(
        Partition[_SegPay](16, 4096, alignment=CACHE_LINE_ALIGNMENT)
    )
    var sealed = plan^.seal()
    _ = ctrl_reg.select(RegionKey[_SegCtrl]())
    var pay = RegionAllocator(pay_reg.select(RegionKey[_SegPay]()).try_clone())

    var sess = MerSession.empty(created_at_secs=1700000000)
    sess.set(String("user"), String("ada"))
    sess.set_csrf_token(String("csrf-xyz"))
    sess.flash(String("Order placed!"))
    sess.flash(String("Order placed!"), allow_duplicate=False)
    sess.flash(String("Low milk"), queue=String("alerts"))

    assert_equal(sess.get(String("user")).value(), "ada")
    var peeked = sess.peek_flash()
    assert_equal(len(peeked), 1)
    assert_equal(peeked[0], "Order placed!")
    var popped = sess.pop_flash()
    assert_equal(len(popped), 1)
    assert_equal(len(sess.peek_flash()), 0)
    assert_equal(len(sess.pop_flash(queue=String("alerts"))), 1)

    var secret = List[UInt8]()
    var secret_str = StaticString("super-secret-hmac-key-32-bytes!!")
    var sb = secret_str.as_bytes()
    for i in range(len(sb)):
        secret.append(sb[i])

    var cfg = SignedCookieSessionConfig(
        cookie_name=String("mer_sess"),
        secret_key=secret^,
        max_cookie_bytes=4096,
        path=String("/"),
        domain=String(""),
        max_age_secs=Optional(Int64(3600)),
        timeout_secs=None,
        secure=True,
        http_only=True,
        same_site=SAMESITE_LAX,
    )
    var codec = SignedCookieSessionCodec.create(cfg^)
    var token = codec.encode_value(sess)
    var decoded = codec.decode_value(token)
    assert_equal(decoded.get(String("user")).value(), "ada")
    assert_equal(decoded.csrf_token(), "csrf-xyz")

    # Tampered signature MUST fail verification
    var tampered = token + String("X")
    var maybe_tampered = codec.try_decode_value(tampered)
    assert_false(Bool(maybe_tampered))

    # Format Set-Cookie through mapped `asgi.cookies` with 0 leaks!
    var set_cookie_hdr = codec.format_set_cookie(sess, pay)
    assert_true("mer_sess=" in set_cookie_hdr)
    assert_true("HttpOnly" in set_cookie_hdr)
    assert_true("Secure" in set_cookie_hdr)
    assert_equal(pay.memory().usage().active, 0)

    _ = sealed^


def test_vite_manifest_cache_buster_and_i18n() raises:
    comptime ENTRIES: Array[ViteManifestEntry, 2] = [
        ViteManifestEntry(
            StaticString("css/styles.css"),
            StaticString("/static/css/styles.DVnnjMk2.css"),
        ),
        ViteManifestEntry(
            StaticString("js/home.js"),
            StaticString("/static/js/home.K7zSkPUU.js"),
        ),
    ]
    comptime MANIFEST = ViteAssetManifest[2, ENTRIES]
    assert_equal(
        String(MANIFEST.url_for["css/styles.css"]()),
        "/static/css/styles.DVnnjMk2.css",
    )
    assert_equal(
        String(MANIFEST.url_for["js/home.js"]()),
        "/static/js/home.K7zSkPUU.js",
    )

    var qb = QueryStringCacheBuster(String("v"), String("42"))
    var busted = static_path_busted(
        String("/static"), String("img/logo.svg"), qb
    )
    assert_equal(busted, "/static/img/logo.svg?v=42")

    var plan = MemoryPlan(256 * 1024, alignment=CACHE_LINE_ALIGNMENT)
    var ctrl_reg = plan.partition(
        Partition[_SegCtrl](16, 4096, alignment=CACHE_LINE_ALIGNMENT)
    )
    var pay_reg = plan.partition(
        Partition[_SegPay](16, 4096, alignment=CACHE_LINE_ALIGNMENT)
    )
    var sealed = plan^.seal()
    var ctrl = ctrl_reg.select(RegionKey[_SegCtrl]()).try_clone()
    var pay = RegionAllocator(pay_reg.select(RegionKey[_SegPay]()).try_clone())

    var req = MerRequest.dummy(
        String("GET"), String("/"), ctrl.try_clone(), pay.try_clone()
    )
    req.set_dummy_header(
        String("Accept-Language"), String("fr-CA, en-US;q=0.8")
    )
    var neg = FixedLocaleNegotiator.from_static["fr-CA"]()
    assert_equal(neg.negotiate(req), "fr-CA")

    var loc = MerLocalizer.fallback(String("fr-CA"))
    assert_equal(loc.locale_name(), "fr-CA")
    assert_equal(loc.t(StaticString("greeting")), "greeting")

    _ = sealed^


def test_principals_allowed_by_permission() raises:
    # Root grants view to Everyone, edit to role:editor + user:bob, ALL_PERMISSIONS to role:admin.
    var root_acl = List[MerAclAce]()
    root_acl.append(MerAclAce(Allow, String(Everyone), String("view")))
    root_acl.append(MerAclAce(Allow, String("role:editor"), String("edit")))
    root_acl.append(MerAclAce(Allow, String("user:bob"), String("edit")))
    root_acl.append(
        MerAclAce(Allow, String("role:admin"), String(ALL_PERMISSIONS))
    )

    # Child revokes edit for user:bob and grants edit to user:carol.
    var child_acl = List[MerAclAce]()
    child_acl.append(MerAclAce(Deny, String("user:bob"), String("edit")))
    child_acl.append(MerAclAce(Allow, String("user:carol"), String("edit")))

    var lineage_acls = List[List[MerAclAce]]()
    lineage_acls.append(child_acl^)
    lineage_acls.append(root_acl^)

    var editors = principals_allowed_by_permission(lineage_acls, String("edit"))
    assert_true(_contains_str(editors, String("role:editor")))
    assert_true(_contains_str(editors, String("role:admin")))
    assert_true(_contains_str(editors, String("user:carol")))
    assert_false(_contains_str(editors, String("user:bob")))

    var viewers = ACLHelper.principals_allowed_by_permission(
        lineage_acls, String("view")
    )
    assert_true(_contains_str(viewers, String(Everyone)))
    assert_true(_contains_str(viewers, String("role:admin")))

    # Child ACL with (Allow, role:superadmin, view) followed by DENY_ALL clears inherited grants.
    var locked_child = List[MerAclAce]()
    locked_child.append(
        MerAclAce(Allow, String("role:superadmin"), String("view"))
    )
    locked_child.append(MerAclAce.deny_all())

    var locked_root = List[MerAclAce]()
    locked_root.append(MerAclAce(Allow, String(Everyone), String("view")))
    locked_root.append(
        MerAclAce(Allow, String("role:admin"), String(ALL_PERMISSIONS))
    )

    var locked_lineage = List[List[MerAclAce]]()
    locked_lineage.append(locked_child^)
    locked_lineage.append(locked_root^)

    var locked_viewers = principals_allowed_by_permission(
        locked_lineage, String("view")
    )
    assert_equal(len(locked_viewers), 1)
    assert_equal(locked_viewers[0], "role:superadmin")


def test_effectful_baseline_security_policies_and_auth_headers() raises:
    var mem = MerDummyMemory(
        control_slots=64,
        control_slot_bytes=4096,
        payload_slots=32,
        payload_slot_bytes=4096,
    )

    # 1. MerAuthHeaders construction, equality, apply_to, and apply_to_draft.
    var hdrs = MerAuthHeaders()
    hdrs.add_set_cookie(String("sid=opaque-sealed; Path=/; HttpOnly; Secure"))
    hdrs.add_set_cookie(String("csrf=tok-sealed; Path=/; SameSite=Lax"))
    hdrs.csrf_token = String("csrf-header-val")
    assert_equal(hdrs.header_count(), 2)
    assert_equal(hdrs.csrf_token.value(), "csrf-header-val")
    var hdrs_copy = hdrs.copy()
    assert_true(hdrs == hdrs_copy)
    assert_true("set_cookies=2" in String(hdrs))

    var resp = hdrs.apply_to(MerResponse.text(String("ok")))
    var resp_cookie_count = 0
    for i in range(len(resp.headers)):
        if resp.headers[i].name_equals_str(String("set-cookie")):
            resp_cookie_count += 1
    assert_equal(resp_cookie_count, 2)

    var draft = MerResponseDraft()
    hdrs.apply_to_draft(draft)
    assert_equal(len(draft.headers), 2)
    assert_equal(draft.headers[0].value, "sid=opaque-sealed; Path=/; HttpOnly; Secure")

    # 2. Effectful AllowAllSecurityPolicy[NoneType, DummyTestEnv].
    var req_allow = MerRequest.dummy(
        String("GET"),
        String("/open"),
        mem.control_memory(),
        mem.payload_allocator(),
    )
    req_allow.principal_id = String("user:ada")
    assert_equal(
        AllowAllSecurityPolicy[NoneType, DummyTestEnv]
        .authenticated_userid(req_allow)
        .value(),
        "user:ada",
    )
    assert_true(
        AllowAllSecurityPolicy[NoneType, DummyTestEnv]
        .identity(req_allow)
        .authenticated
    )

    var env_allow = mem.make_env()
    var prev_allow = env_allow.attach_request(req_allow^)
    _ = prev_allow^
    var empty_acl = List[List[MerAclAce]]()
    var allow_perm_eff = AllowAllSecurityPolicy[NoneType, DummyTestEnv].permits(
        env_allow, empty_acl, String("admin:delete")
    )
    var allow_perm = expect_exit_ok(
        run_test_effect_exit(allow_perm_eff^, env_allow^)
    )
    assert_true(allow_perm.is_allowed())

    var env_allow_rem = mem.make_env()
    var allow_rem_eff = AllowAllSecurityPolicy[NoneType, DummyTestEnv].remember(
        env_allow_rem, NoneType()
    )
    var allow_rem_hdrs = expect_exit_ok(
        run_test_effect_exit(allow_rem_eff^, env_allow_rem^)
    )
    assert_equal(allow_rem_hdrs.header_count(), 0)

    var env_allow_fgt = mem.make_env()
    var allow_fgt_eff = AllowAllSecurityPolicy[NoneType, DummyTestEnv].forget(
        env_allow_fgt
    )
    var allow_fgt_hdrs = expect_exit_ok(
        run_test_effect_exit(allow_fgt_eff^, env_allow_fgt^)
    )
    assert_equal(allow_fgt_hdrs.header_count(), 0)

    # 3. Effectful DenyAllSecurityPolicy[NoneType, DummyTestEnv] (fail-closed).
    var req_deny = MerRequest.dummy(
        String("GET"),
        String("/locked"),
        mem.control_memory(),
        mem.payload_allocator(),
    )
    req_deny.principal_id = String("user:ada")
    assert_false(
        Bool(
            DenyAllSecurityPolicy[NoneType, DummyTestEnv].authenticated_userid(
                req_deny
            )
        )
    )
    assert_false(
        DenyAllSecurityPolicy[NoneType, DummyTestEnv]
        .identity(req_deny)
        .authenticated
    )

    var env_deny = mem.make_env()
    var prev_deny = env_deny.attach_request(req_deny^)
    _ = prev_deny^
    var deny_perm_eff = DenyAllSecurityPolicy[NoneType, DummyTestEnv].permits(
        env_deny, empty_acl, String("view")
    )
    var deny_perm = expect_exit_ok(
        run_test_effect_exit(deny_perm_eff^, env_deny^)
    )
    assert_true(deny_perm.is_denied())

    var env_deny_rem = mem.make_env()
    var deny_rem_eff = DenyAllSecurityPolicy[NoneType, DummyTestEnv].remember(
        env_deny_rem, NoneType()
    )
    var deny_rem_hdrs = expect_exit_ok(
        run_test_effect_exit(deny_rem_eff^, env_deny_rem^)
    )
    assert_equal(deny_rem_hdrs.header_count(), 0)

    var env_deny_fgt = mem.make_env()
    var deny_fgt_eff = DenyAllSecurityPolicy[NoneType, DummyTestEnv].forget(
        env_deny_fgt
    )
    var deny_fgt_hdrs = expect_exit_ok(
        run_test_effect_exit(deny_fgt_eff^, env_deny_fgt^)
    )
    assert_equal(deny_fgt_hdrs.header_count(), 0)

    # 4. Top-level Pyramid `remember[Cfg, ...]` and `forget[Cfg, ...]` policy dispatchers.
    comptime PolicyCfg = (
        Configurator()
        .set_security_policy[AllowAllSecurityPolicy[NoneType, DummyTestEnv]]()
        .add_permission["articles.read"]()
        .set_default_permission["articles.read"]()
        .add_route["open", "/open", ASGI_METHOD_GET]()
        .add_view[
            _PublicView,
            route="open",
            permission=NO_PERMISSION_REQUIRED,
        ]()
        .commit()
    )
    var env_top_rem = mem.make_env()
    var top_rem_eff = remember[
        type_of(PolicyCfg), NoneType, DummyTestEnv, NoneType
    ](env_top_rem, NoneType())
    var top_rem_hdrs = expect_exit_ok(
        run_test_effect_exit(top_rem_eff^, env_top_rem^)
    )
    assert_equal(top_rem_hdrs.header_count(), 0)

    var env_top_fgt = mem.make_env()
    var top_fgt_eff = forget[type_of(PolicyCfg), NoneType, DummyTestEnv](
        env_top_fgt
    )
    var top_fgt_hdrs = expect_exit_ok(
        run_test_effect_exit(top_fgt_eff^, env_top_fgt^)
    )
    assert_equal(top_fgt_hdrs.header_count(), 0)

    assert_equal(mem.assert_zero_leaks(), 0)


def test_includes_protected_rules_and_mer_app() raises:
    comptime CFG = (
        Configurator()
        .include["otel"](mer_otel())
        .include["sql"](mer_sql())
        .include["identity"](mer_identity_sql())
        .include["web_security"](mer_web_security())
        .include["availability"](mer_availability())
        .add_permission["role:admin"]()
        .set_security_policy[IdentitySecurityPolicy[NoneType, _SecAppEnv]]()
        .add_route["home", "/", ASGI_METHOD_GET]()
        .add_route[
            "admin_item", "/admin/{id}", ASGI_METHOD_GET | ASGI_METHOD_POST
        ]()
        .add_view[_PublicView, route="home", renderer="html"]()
        .add_view[
            _AdminView,
            route="admin_item",
            renderer="html",
            permission="role:admin",
            require_csrf=True,
        ]()
        .commit()
    )

    _ = make_asgi_app(CFG)
    comptime Intro = type_of(CFG).Introspector
    assert_equal(Intro.route_count(), 2)
    assert_equal(Intro.view_count(), 2)
    assert_equal(Intro.permission_count(), 1)

    var rules = build_protected_route_rules[type_of(CFG)]()
    assert_equal(len(rules), 2)
    assert_true(rules[0].allow_anonymous)
    assert_equal(rules[0].match_mode, MATCH_EXACT)
    assert_false(rules[1].allow_anonymous)
    assert_equal(rules[1].match_mode, MATCH_ROUTE_ID)
    assert_true(rules[1].require_csrf)
    assert_equal(len(rules[1].requirements), 2)
    assert_equal(rules[1].requirements[0].kind, AUTH_REQ_AUTHENTICATED)
    assert_equal(rules[1].requirements[1].kind, AUTH_REQ_ROLE)
    assert_equal(rules[1].requirements[1].primary, "admin")

    # Derive Tier-1 IdentityAsgiHook directly from Configurator (edge_authz=True).
    var edge_hook = build_identity_asgi_hook[type_of(CFG)](
        enable_cookie_auth=True,
        enable_bearer_auth=False,
        edge_authz=True,
    )
    assert_true(edge_hook.enable_cookie_auth)
    assert_false(edge_hook.enable_bearer_auth)
    assert_false(edge_hook.enforce_global_csrf_on_unsafe)
    assert_equal(len(edge_hook.routes), 2)
    assert_true(edge_hook.routes[0].allow_anonymous)
    assert_false(edge_hook.routes[1].allow_anonymous)
    assert_true(edge_hook.routes[1].require_csrf)
    assert_equal(len(edge_hook.routes[1].requirements), 2)
    assert_equal(
        edge_hook.routes[1].requirements[0].kind, AUTH_REQ_AUTHENTICATED
    )
    assert_equal(edge_hook.routes[1].requirements[1].kind, AUTH_REQ_ROLE)

    # Derive Tier-1 IdentityAsgiHook in Pyramid projection mode (edge_authz=False).
    var proj_hook = build_identity_asgi_hook[type_of(CFG)](
        enable_cookie_auth=True,
        enable_bearer_auth=True,
        edge_authz=False,
    )
    assert_true(proj_hook.enable_cookie_auth)
    assert_true(proj_hook.enable_bearer_auth)
    assert_equal(len(proj_hook.routes), 2)
    assert_true(proj_hook.routes[0].allow_anonymous)
    assert_true(proj_hook.routes[1].allow_anonymous)
    assert_true(proj_hook.routes[1].require_csrf)
    assert_equal(len(proj_hook.routes[1].requirements), 0)


def main() raises:
    test_acl_helper_lineage_and_deny_all()
    test_principals_allowed_by_permission()
    test_csrf_verification_and_origin_check()
    test_session_flash_and_signed_cookie_hmac()
    test_vite_manifest_cache_buster_and_i18n()
    test_effectful_baseline_security_policies_and_auth_headers()
    test_includes_protected_rules_and_mer_app()
    print("test_mer_security_assets_i18n: ALL PASSED")
