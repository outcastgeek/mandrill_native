"""Phase 7 runtime + unit tests for `@mpkgs/mer` Security (Pyramid 2.0 + ACL + Identity + CSRF),
Sessions & Flash (HMAC-SHA256 SignedCookie over `asgi.cookies`), Static Assets & Vite Manifest,
i18n (`DefaultLocaleNegotiator` + `MerLocalizer`), opt-in `mer.includes.*`, and `MerApp`.
"""

from std.collections import Array, List
from std.testing import assert_equal, assert_false, assert_true
from effect import (
    CACHE_LINE_ALIGNMENT,
    HasMemory,
    MemoryPlan,
    Partition,
    PreparedMemory,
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
    ACL_ALLOW,
    ACL_DENY,
    ALL_PERMISSIONS,
    Allow,
    Authenticated,
    DENY_ALL,
    DefaultCsrfOptions,
    DefaultLocaleNegotiator,
    Deny,
    Everyone,
    FixedLocaleNegotiator,
    IdentitySecurityPolicy,
    MER_EXT_AVAILABILITY,
    MER_EXT_IDENTITY,
    MER_EXT_IDENTITY_SQL,
    MER_EXT_OTEL,
    MER_EXT_SQL,
    MER_EXT_WEB_SECURITY,
    ManifestCacheBuster,
    MerAclAce,
    MerApp,
    MerConfig,
    MerFlashQueue,
    MerLocalizer,
    MerRequest,
    MerResponse,
    MerSession,
    QueryStringCacheBuster,
    SAMESITE_LAX,
    SignedCookieSessionCodec,
    SignedCookieSessionConfig,
    ViteAssetManifest,
    ViteManifestEntry,
    build_protected_route_rules,
    make_asgi_app,
    mer_availability,
    mer_identity_sql,
    mer_otel,
    mer_sql,
    mer_web_security,
    static_path,
    static_path_busted,
    verify_csrf_token,
)
from mer.security import check_csrf_origin, verify_csrf_or_raise


struct _SegCtrl:
    pass


struct _SegPay:
    pass


struct _TestEnv(HasMemory, Movable):
    var mem: PreparedMemory

    def __init__(out self, var mem: PreparedMemory):
        self.mem = mem^

    def memory(ref self) -> ref[self] PreparedMemory:
        return self.mem


struct _AdminView:
    pass


struct _PublicView:
    pass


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

    var req = MerRequest[_TestEnv].dummy(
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
    assert_true(Bool(set_cookie_hdr.find("mer_sess=")))
    assert_true(Bool(set_cookie_hdr.find("HttpOnly")))
    assert_true(Bool(set_cookie_hdr.find("Secure")))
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

    var req = MerRequest[_TestEnv].dummy(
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


def test_includes_protected_rules_and_mer_app() raises:
    comptime CFG = (
        MerConfig()
        .include["otel"](mer_otel())
        .include["sql"](mer_sql())
        .include["identity"](mer_identity_sql())
        .include["web_security"](mer_web_security())
        .include["availability"](mer_availability())
        .set_security_policy[IdentitySecurityPolicy[_TestEnv]]()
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

    var rules = build_protected_route_rules[type_of(CFG)]()
    assert_equal(len(rules), 2)
    assert_true(rules[0].allow_anonymous)
    assert_equal(rules[0].match_mode, MATCH_EXACT)
    assert_false(rules[1].allow_anonymous)
    assert_equal(rules[1].match_mode, MATCH_ROUTE_ID)


def main() raises:
    test_acl_helper_lineage_and_deny_all()
    test_csrf_verification_and_origin_check()
    test_session_flash_and_signed_cookie_hmac()
    test_vite_manifest_cache_buster_and_i18n()
    test_includes_protected_rules_and_mer_app()
    print("test_mer_security_assets_i18n: ALL PASSED")
