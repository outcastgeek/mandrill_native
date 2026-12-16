"""Bridge between `@mpkgs/mer` security/config and `mpkgs/effect_server_identity` (`IdentitySecurityPolicy`,
`project_scope_grant_to_identity`, and `build_protected_route_rules`).

Zero wheel reinvention and zero magic cookie names or silent clamps:
- `IdentitySecurityPolicy[R]` projects `req.identity_grant()` (`ScopeIdentityGrant`) directly into
  `MerIdentity` (`Everyone`, plus `Authenticated`, `userid`, and `role:<r>` principals when
  authenticated) and evaluates `permits(...)` through `ACLHelper.permits`.
- `remember` / `forget` emit RFC 6265 cookies via `MerCookie` strictly using the consumer-supplied
  cookie name and policy attributes.
- `build_protected_route_rules[Cfg]` compiles active `ACTION_ROUTE` and `ACTION_VIEW` actions into
  Phase 0B `ProtectedRouteRule` entries (`METHOD_*`, `MATCH_EXACT` / `MATCH_ROUTE_ID`,
  `allow_anonymous`, and `AuthRequirement`) ready for `install_identity_hook`.
"""

from std.collections.string import StringSpan
from effect import HasMemory
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from asgi import (
    ASGI_METHOD_ALL_STANDARD_MASK,
    ASGI_METHOD_DELETE,
    ASGI_METHOD_GET,
    ASGI_METHOD_HEAD,
    ASGI_METHOD_OPTIONS,
    ASGI_METHOD_PATCH,
    ASGI_METHOD_POST,
    ASGI_METHOD_PUT,
    SameSite,
)
from effect_server_identity import (
    AuthRequirement,
    MATCH_EXACT,
    MATCH_ROUTE_ID,
    METHOD_ANY,
    METHOD_DELETE,
    METHOD_GET,
    METHOD_HEAD,
    METHOD_OPTIONS,
    METHOD_PATCH,
    METHOD_POST,
    METHOD_PUT,
    ProtectedRouteRule,
    ScopeIdentityGrant,
    Uuid16,
)
from ..config import (
    ACTION_DEFAULT_CSRF,
    ACTION_ROUTE,
    ACTION_VIEW,
    ACTION_WEBSOCKET_VIEW,
    ACT_FLAG_EXEMPT_CSRF,
    ACT_FLAG_REQUIRE_CSRF,
    MerActionSpec,
    MerConfigSpec,
    NO_PERMISSION_REQUIRED,
    join_route_prefix_pattern,
    resolve_conflicts,
    route_capture_count,
    static_str_eq,
)
from ..http import MerCookie, MerRequest, MerResponse, SAMESITE_LAX
from ..traversal import Authenticated, MerAclAce
from .acl import ACLHelper
from .policy import (
    MerIdentity,
    MerPermissionResult,
    MerSecurityPolicy,
    ROLE_PRINCIPAL_PREFIX,
)


comptime _ASCII_COMMA = UInt8(44)
comptime _HEX_DIGITS: StaticString = StaticString("0123456789abcdef")


# ---------------------------------------------------------------------------
# 1. Pure Helpers: RFC 4122 UUID Formatting, CSV Role Splitting, Method Mask Translation
# ---------------------------------------------------------------------------


def _utf8_from_bytes(raw: List[UInt8]) -> String:
    return String(StringSpan(unsafe_from_utf8=Span(raw)))


def format_uuid16_rfc4122(uid: Uuid16) -> String:
    """Format a 16-byte `Uuid16` as canonical lowercase RFC 4122 `8-4-4-4-12` text.
    """
    var hex_bytes = _HEX_DIGITS.as_bytes()
    var out = List[UInt8](capacity=36)
    for i in range(16):
        if i == 4 or i == 6 or i == 8 or i == 10:
            out.append(UInt8(ord("-")))
        var b = uid.bytes[i]
        out.append(hex_bytes[Int((b >> UInt8(4)) & UInt8(0x0F))])
        out.append(hex_bytes[Int(b & UInt8(0x0F))])
    return _utf8_from_bytes(out)


def _split_csv_tokens(csv: String) -> List[String]:
    """Split a comma-separated claim string into trimmed non-empty UTF-8 tokens.
    """
    var out = List[String]()
    var raw = csv.as_bytes()
    var n = len(raw)
    if n == 0:
        return out^
    var start = 0
    for i in range(n + 1):
        var at_end = i == n
        var is_sep = False
        if not at_end:
            is_sep = raw[i] == _ASCII_COMMA
        if at_end or is_sep:
            var s = start
            var e = i
            while s < e and (raw[s] == UInt8(32) or raw[s] == UInt8(9)):
                s += 1
            while e > s and (raw[e - 1] == UInt8(32) or raw[e - 1] == UInt8(9)):
                e -= 1
            if e > s:
                out.append(String(StringSpan(unsafe_from_utf8=raw[s:e])))
            start = i + 1
    return out^


def _upsert_response_cookie(mut resp: MerResponse, cookie: MerCookie):
    """Upsert `cookie` onto `resp.cookies` matching `(name, path, domain)`."""
    for i in range(len(resp.cookies)):
        if (
            resp.cookies[i].name() == cookie.name()
            and resp.cookies[i].path() == cookie.path()
            and resp.cookies[i].domain() == cookie.domain()
        ):
            resp.cookies[i] = cookie.copy()
            return
    resp.cookies.append(cookie.copy())


def _opt_i64_copy(src: Optional[Int64]) -> Optional[Int64]:
    var out: Optional[Int64] = None
    if case .some(val) = src:
        out = val
    return out^


def asgi_method_mask_to_identity_mask(asgi_mask: UInt32) -> UInt16:
    """Translate a Phase 0A `ASGI_METHOD_*` (`UInt32`) bitmask into a Phase 0B
    `effect_server_identity` `METHOD_*` (`UInt16`) bitmask.

    Translates every bit explicitly (`ASGI_METHOD_DELETE` vs `METHOD_DELETE` and
    `ASGI_METHOD_PATCH` vs `METHOD_PATCH` occupy distinct bit positions in the two ABIs).
    """
    if asgi_mask == UInt32(0) or (
        (asgi_mask & ASGI_METHOD_ALL_STANDARD_MASK)
        == ASGI_METHOD_ALL_STANDARD_MASK
    ):
        return METHOD_ANY
    var out = UInt16(0)
    if (asgi_mask & ASGI_METHOD_GET) != UInt32(0):
        out |= METHOD_GET
    if (asgi_mask & ASGI_METHOD_HEAD) != UInt32(0):
        out |= METHOD_HEAD
    if (asgi_mask & ASGI_METHOD_POST) != UInt32(0):
        out |= METHOD_POST
    if (asgi_mask & ASGI_METHOD_PUT) != UInt32(0):
        out |= METHOD_PUT
    if (asgi_mask & ASGI_METHOD_PATCH) != UInt32(0):
        out |= METHOD_PATCH
    if (asgi_mask & ASGI_METHOD_DELETE) != UInt32(0):
        out |= METHOD_DELETE
    if (asgi_mask & ASGI_METHOD_OPTIONS) != UInt32(0):
        out |= METHOD_OPTIONS
    return out


def project_scope_grant_to_identity(grant: ScopeIdentityGrant) -> MerIdentity:
    """Project an unforgeable `effect_server_identity.ScopeIdentityGrant` into `MerIdentity`.

    Returns `MerIdentity.anonymous()` when `grant.authenticated` is `False`; otherwise
    builds an authenticated identity containing `Everyone`, `Authenticated`, `userid`
    (`grant.username` or RFC 4122 `grant.user_id`), and `role:<r>` for every role in
    `grant.roles_csv`.
    """
    if not grant.authenticated:
        return MerIdentity.anonymous()

    var userid = grant.username.copy()
    if userid.byte_length() == 0 and not grant.user_id.is_nil():
        userid = format_uuid16_rfc4122(grant.user_id)

    var roles = _split_csv_tokens(grant.roles_csv)
    return MerIdentity.authenticated_user(userid, roles=roles^)


# ---------------------------------------------------------------------------
# 2. `IdentitySecurityPolicy[R]` (Over `mpkgs/effect_server_identity`)
# ---------------------------------------------------------------------------


struct IdentitySecurityPolicy[R: HasMemory & Deinitable](
    Copyable, Defaultable, MerSecurityPolicy, Movable, UnsafeAuditedCapture
):
    """Pyramid 2.0 `MerSecurityPolicy` backed by `mpkgs/effect_server_identity` grants
    and `ACLHelper` lineage authorization.

    `cookie_name` is consumer-supplied (default empty = no cookie emitted by `remember`/`forget`;
    never fabricates a hidden magic cookie name).
    """

    comptime Env = Self.R

    var cookie_name: String
    var cookie_path: String
    var cookie_domain: String
    var cookie_secure: Bool
    var cookie_http_only: Bool
    var cookie_same_site: SameSite
    var cookie_max_age_secs: Optional[Int64]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.R]()
        SameSite.audit_capture()

    def __init__(out self):
        self.cookie_name = String("")
        self.cookie_path = String("/")
        self.cookie_domain = String("")
        self.cookie_secure = True
        self.cookie_http_only = True
        self.cookie_same_site = SAMESITE_LAX
        self.cookie_max_age_secs = None

    def __init__(
        out self,
        cookie_name: String,
        cookie_path: String = String("/"),
        cookie_domain: String = String(""),
        cookie_secure: Bool = True,
        cookie_http_only: Bool = True,
        cookie_same_site: SameSite = SAMESITE_LAX,
        cookie_max_age_secs: Optional[Int64] = None,
    ):
        self.cookie_name = cookie_name.copy()
        self.cookie_path = cookie_path.copy()
        self.cookie_domain = cookie_domain.copy()
        self.cookie_secure = cookie_secure
        self.cookie_http_only = cookie_http_only
        self.cookie_same_site = cookie_same_site
        self.cookie_max_age_secs = _opt_i64_copy(cookie_max_age_secs)

    def __init__(out self, *, copy: Self):
        self.cookie_name = copy.cookie_name.copy()
        self.cookie_path = copy.cookie_path.copy()
        self.cookie_domain = copy.cookie_domain.copy()
        self.cookie_secure = copy.cookie_secure
        self.cookie_http_only = copy.cookie_http_only
        self.cookie_same_site = copy.cookie_same_site
        self.cookie_max_age_secs = _opt_i64_copy(copy.cookie_max_age_secs)

    def identity(self, req: MerRequest[Self.Env]) -> MerIdentity:
        """Project `req.identity_grant()` into `MerIdentity` (`Everyone`, plus `Authenticated`,
        `userid`, and `role:<r>` when authenticated).
        """
        var grant_opt = req.identity_grant()
        if case .some(ref grant) = grant_opt:
            return project_scope_grant_to_identity(grant)
        return MerIdentity.anonymous()

    def authenticated_userid(
        self, req: MerRequest[Self.Env]
    ) -> Optional[String]:
        """Return the authenticated user ID projected from `req.identity_grant()`, or `None`.
        """
        var ident = self.identity(req)
        if not ident.authenticated:
            return None
        if case .some(ref uid) = ident.userid:
            return uid.copy()
        return None

    def permits(
        self,
        req: MerRequest[Self.Env],
        acl_lineage: List[List[MerAclAce]],
        permission: String,
    ) -> MerPermissionResult:
        """Evaluate `ACLHelper.permits` over effective principals projected from `req.identity_grant()`.
        """
        var ident = self.identity(req)
        return ACLHelper.permits(acl_lineage, ident.principals, permission)

    def remember(self, mut resp: MerResponse, userid: String):
        """Attach a `Set-Cookie` directive via `MerCookie` when `cookie_name` is configured.
        """
        if self.cookie_name.byte_length() == 0:
            return
        var cookie = MerCookie(
            self.cookie_name,
            userid,
            path=self.cookie_path,
            domain=self.cookie_domain,
            secure=self.cookie_secure,
            http_only=self.cookie_http_only,
            same_site=self.cookie_same_site,
        )
        if case .some(max_age) = self.cookie_max_age_secs:
            cookie = cookie.with_max_age(max_age)
        _upsert_response_cookie(resp, cookie)

    def forget(self, mut resp: MerResponse):
        """Attach an RFC-compliant cookie deletion directive via `MerCookie.deletion`.
        """
        if self.cookie_name.byte_length() == 0:
            return
        var del_cookie = MerCookie.deletion(
            self.cookie_name,
            path=self.cookie_path,
            domain=self.cookie_domain,
        )
        _upsert_response_cookie(resp, del_cookie)


# ---------------------------------------------------------------------------
# 3. Compile-Time `MerConfigSpec` -> Phase 0B `ProtectedRouteRule` Builder
# ---------------------------------------------------------------------------


def _starts_with_static(value: String, prefix: StaticString) -> Bool:
    var vb = value.as_bytes()
    var pb = prefix.as_bytes()
    var pn = len(pb)
    if len(vb) < pn:
        return False
    for i in range(pn):
        if vb[i] != pb[i]:
            return False
    return True


def _permission_requirements(permission: StaticString) -> List[AuthRequirement]:
    """Translate a non-empty Pyramid view `permission` into conjunctive Phase 0B `AuthRequirement`s.
    """
    var reqs = List[AuthRequirement]()
    reqs.append(AuthRequirement.authenticated())

    if static_str_eq(permission, Authenticated) or static_str_eq(
        permission, StaticString("authenticated")
    ):
        return reqs^

    var perm_str = String(permission)
    var prefix_len = len(ROLE_PRINCIPAL_PREFIX.as_bytes())
    if _starts_with_static(perm_str, ROLE_PRINCIPAL_PREFIX):
        var pb = perm_str.as_bytes()
        if len(pb) > prefix_len:
            var role_name = String(
                StringSpan(unsafe_from_utf8=pb[prefix_len : len(pb)])
            )
            reqs.append(AuthRequirement.role(role_name^))
            return reqs^

    reqs.append(AuthRequirement.permission(perm_str^))
    return reqs^


def _make_rule(
    use_exact: Bool,
    exact_path: String,
    route_id: UInt32,
    method_mask: UInt16,
    allow_anonymous: Bool,
    require_csrf: Bool,
    var requirements: List[AuthRequirement],
) -> ProtectedRouteRule:
    """Build one validated `ProtectedRouteRule` upholding Rust `ParsedAsgiHookConfig` invariants.
    """
    if allow_anonymous:
        if use_exact:
            return ProtectedRouteRule.anonymous_exact(
                exact_path.copy(),
                method_mask=method_mask,
                require_csrf=require_csrf,
            )
        return ProtectedRouteRule.anonymous_route_id(
            route_id,
            method_mask=method_mask,
            require_csrf=require_csrf,
        )

    if use_exact:
        return ProtectedRouteRule.exact(
            exact_path.copy(),
            method_mask=method_mask,
            require_auth=True,
            require_csrf=require_csrf,
            requirements=requirements^,
        )
    return ProtectedRouteRule.for_route_id(
        route_id,
        method_mask=method_mask,
        require_auth=True,
        require_csrf=require_csrf,
        requirements=requirements^,
    )


def build_protected_route_rules[
    Cfg: MerConfigSpec
](default_allow_anonymous: Bool = True) -> List[ProtectedRouteRule]:
    """Inspect active `ACTION_ROUTE` and `ACTION_VIEW`/`ACTION_WEBSOCKET_VIEW` actions in `Cfg`
    to synthesize Phase 0B `ProtectedRouteRule` entries ready for `install_identity_hook`.

    - Static literal routes (zero captures, leading `/`) emit `MATCH_EXACT` rules.
    - Parameterized / wildcard routes emit `MATCH_ROUTE_ID` rules matching `MerUrlDispatcher`'s
      sequential `0..N-1` active route IDs.
    - Method masks translate explicitly from `ASGI_METHOD_*` to `effect_server_identity`'s `METHOD_*`.
    - Views declaring `NO_PERMISSION_REQUIRED` emit explicit `allow_anonymous=True` rules.
    - Views declaring a permission emit `allow_anonymous=False` rules with conjunctive
      `AuthRequirement`s (`authenticated`, `role` for `role:<name>`, or `permission`).
    """
    comptime flat = TypeList[
        Trait=MerActionSpec, Cfg.ActionsType.flat_types()
    ]()
    comptime resolved = resolve_conflicts[Cfg.ActionsType]()

    var default_csrf = False
    comptime for k in range(len(flat)):
        comptime if flat[k].Kind == ACTION_DEFAULT_CSRF:
            comptime if resolved.is_active(k):
                default_csrf = (
                    flat[k].Flags & ACT_FLAG_REQUIRE_CSRF
                ) != UInt32(0)

    var rules = List[ProtectedRouteRule]()
    var next_route_id = 0

    comptime for i in range(len(flat)):
        comptime if flat[i].Kind == ACTION_ROUTE:
            comptime if resolved.is_active(i):
                var rid = UInt32(next_route_id)
                next_route_id += 1
                var full_pattern = join_route_prefix_pattern[
                    flat[i].RoutePrefixType, flat[i].Pattern
                ]()
                comptime cap_count = route_capture_count[
                    flat[i].RoutePrefixType, flat[i].Pattern
                ]()
                var use_exact = (
                    cap_count == 0
                    and full_pattern.byte_length() > 0
                    and full_pattern.as_bytes()[0] == UInt8(ord("/"))
                )
                var route_asgi_mask = flat[i].MethodMask
                var bound_views = 0

                comptime for j in range(len(flat)):
                    comptime if (
                        flat[j].Kind == ACTION_VIEW
                        or flat[j].Kind == ACTION_WEBSOCKET_VIEW
                    ) and static_str_eq(flat[j].RouteName, flat[i].RouteName):
                        comptime if resolved.is_active(j):
                            bound_views += 1
                            var view_asgi_mask = flat[j].MethodMask
                            var eff_asgi_mask = route_asgi_mask
                            if view_asgi_mask != UInt32(0):
                                if route_asgi_mask != UInt32(0):
                                    eff_asgi_mask = (
                                        route_asgi_mask & view_asgi_mask
                                    )
                                else:
                                    eff_asgi_mask = view_asgi_mask
                            if (
                                eff_asgi_mask == UInt32(0)
                                and route_asgi_mask != UInt32(0)
                                and view_asgi_mask != UInt32(0)
                            ):
                                continue

                            var id_method_mask = (
                                asgi_method_mask_to_identity_mask(eff_asgi_mask)
                            )
                            var req_csrf = (
                                (flat[j].Flags & ACT_FLAG_REQUIRE_CSRF)
                                != UInt32(0)
                                or default_csrf
                            ) and (
                                (flat[j].Flags & ACT_FLAG_EXEMPT_CSRF)
                                == UInt32(0)
                            )

                            comptime perm = flat[j].Permission
                            comptime is_explicit_anon = static_str_eq(
                                perm, NO_PERMISSION_REQUIRED
                            )
                            comptime has_perm = len(
                                perm.as_bytes()
                            ) > 0 and not is_explicit_anon

                            comptime if is_explicit_anon:
                                rules.append(
                                    _make_rule(
                                        use_exact,
                                        full_pattern,
                                        rid,
                                        id_method_mask,
                                        True,
                                        req_csrf,
                                        List[AuthRequirement](),
                                    )
                                )
                            elif has_perm:
                                var reqs = _permission_requirements(perm)
                                rules.append(
                                    _make_rule(
                                        use_exact,
                                        full_pattern,
                                        rid,
                                        id_method_mask,
                                        False,
                                        req_csrf,
                                        reqs^,
                                    )
                                )
                            else:
                                if default_allow_anonymous:
                                    rules.append(
                                        _make_rule(
                                            use_exact,
                                            full_pattern,
                                            rid,
                                            id_method_mask,
                                            True,
                                            req_csrf,
                                            List[AuthRequirement](),
                                        )
                                    )
                                else:
                                    var reqs = List[AuthRequirement]()
                                    reqs.append(AuthRequirement.authenticated())
                                    rules.append(
                                        _make_rule(
                                            use_exact,
                                            full_pattern,
                                            rid,
                                            id_method_mask,
                                            False,
                                            req_csrf,
                                            reqs^,
                                        )
                                    )

                if bound_views == 0:
                    var id_method_mask = asgi_method_mask_to_identity_mask(
                        route_asgi_mask
                    )
                    if default_allow_anonymous:
                        rules.append(
                            _make_rule(
                                use_exact,
                                full_pattern,
                                rid,
                                id_method_mask,
                                True,
                                default_csrf,
                                List[AuthRequirement](),
                            )
                        )
                    else:
                        var reqs = List[AuthRequirement]()
                        reqs.append(AuthRequirement.authenticated())
                        rules.append(
                            _make_rule(
                                use_exact,
                                full_pattern,
                                rid,
                                id_method_mask,
                                False,
                                default_csrf,
                                reqs^,
                            )
                        )

    return rules^
