"""Hardened bridge between `@mpkgs/mer` Pyramid security and `mpkgs/effect_server_identity`
(`IdentitySecurityPolicy`, `LiveIdentitySecurityPolicy`, `remember`, `forget`,
`has_permission_effect`, `project_scope_grant_to_identity`, and `build_protected_route_rules`).

ZERO security shortcuts:
- `IdentitySecurityPolicy[E, R]` & `LiveIdentitySecurityPolicy[E, R]` NEVER emit unsigned
  plaintext cookies! `remember(env, completed_login^)` consumes a linear `CompletedLogin`
  and delegates directly to `env.identity().sign_in_cookie(...)` (+ `issue_antiforgery(...)`
  when `POL_BROWSER_CSRF` is enabled) backed by `identity_rs`'s Data Protection keyring.
- `forget(env)` delegates directly to `env.identity().logout_cookie(...)` revoking the session.
- `IdentitySecurityPolicy.permits` evaluates two-mode fail-closed authorization (Pyramid
  child-to-root `__acl__` lineage when `len(acl_lineage) > 0`, else RBAC/CBAC claims from
  `user_claims` + `effect_identity_role_claims`).
- `LiveIdentitySecurityPolicy.permits` and `has_permission_effect` re-evaluate against LIVE
  Turso DB state via `env.identity().authorize_policy(...)` (detecting concurrent revocations!).
- `build_protected_route_rules[Cfg]` compiles active `ACTION_ROUTE`, `ACTION_VIEW`,
  `ACTION_WEBSOCKET_VIEW`, `ACTION_DEFAULT_PERMISSION`, and `ACTION_DEFAULT_CSRF` into
  `effect_server_identity` `ProtectedRouteRule` entries — single source of truth!
"""

from std.builtin.rebind import rebind, rebind_var
from std.collections.string import StringSpan
from effect import Effect, EffectConstruction, HasMemory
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
)
from effect_server_identity import (
    AntiforgeryBundle,
    AuthRequirement,
    CompletedLogin,
    CookieSignInResult,
    HasIdentity,
    HttpHeader,
    IdentityAsgiHook,
    IdentityError,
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
    POL_BROWSER_CSRF,
    POL_COOKIES,
    ProtectedRouteRule,
    ScopeIdentityGrant,
    Uuid16,
)
from ..acl import Authenticated, Everyone, MerAclAce
from ..config import (
    ACTION_DEFAULT_CSRF,
    ACTION_DEFAULT_PERMISSION,
    ACTION_ROUTE,
    ACTION_SECURITY_POLICY,
    ACTION_VIEW,
    ACTION_WEBSOCKET_VIEW,
    ACT_FLAG_EXEMPT_CSRF,
    ACT_FLAG_REQUIRE_CSRF,
    HasMerRequest,
    MerActionSpec,
    MerConfigSpec,
    NO_PERMISSION_REQUIRED,
    env_effect_construction,
    env_fail,
    env_succeed,
    join_route_prefix_pattern,
    resolve_conflicts,
    route_capture_count,
    static_str_eq,
)
from ..http import MerError, MerRequest
from ..http.response import _mer_on_memory
from ..identity_types import (
    MerIdentity,
    MerPermissionResult,
    ROLE_PRINCIPAL_PREFIX,
    format_uuid16_rfc4122,
    mer_acl_permits,
    mer_evaluate_identity_permission,
    project_scope_grant_to_identity,
)
from .policy import MerAuthHeaders, MerSecurityPolicy


# ---------------------------------------------------------------------------
# 1. Method Mask Translation & Internal Identity Effect Helpers
# ---------------------------------------------------------------------------


def asgi_method_mask_to_identity_mask(asgi_mask: UInt32) -> UInt16:
    """Translate a Phase 0A `ASGI_METHOD_*` (`UInt32`) bitmask into an
    `effect_server_identity` `METHOD_*` (`UInt16`) bitmask.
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


def _map_identity_error[
    E: Movable & Deinitable
](cap: NoneType, var err: IdentityError) -> MerError[E]:
    _ = cap
    return MerError[E].from_identity(err)


def _identity_construction[
    R: HasMemory & Deinitable
](env: R) raises -> EffectConstruction[IdentityError, R]:
    return EffectConstruction[IdentityError, R](
        env.memory().try_clone(), IdentityError.from_memory
    )


def _extract_cookie_nv_pair(set_cookie_hdr: String) -> String:
    """Extract the leading `name=value` pair before `;` from a `Set-Cookie` header."""
    var raw = set_cookie_hdr.as_bytes()
    var end = len(raw)
    for i in range(len(raw)):
        if raw[i] == UInt8(ord(";")):
            end = i
            break
    var start = 0
    while start < end and (raw[start] == UInt8(32) or raw[start] == UInt8(9)):
        start += 1
    while end > start and (
        raw[end - 1] == UInt8(32) or raw[end - 1] == UInt8(9)
    ):
        end -= 1
    return String(StringSpan(unsafe_from_utf8=raw[start:end]))


def _request_cookie_headers(req: MerRequest) -> List[HttpHeader]:
    var headers = List[HttpHeader]()
    if case .some(ref cookie_val) = req.header("cookie"):
        if cookie_val.byte_length() > 0:
            headers.append(HttpHeader(String("cookie"), cookie_val.copy()))
    return headers^


def _sign_in_result_to_headers(
    cap: NoneType, var res: CookieSignInResult
) -> MerAuthHeaders:
    _ = cap
    var headers = MerAuthHeaders()
    headers.add_set_cookie(res.set_cookie_header.copy_to_string())
    _ = res^
    return headers^


def _combine_auth_and_csrf_headers(
    auth_set_cookie: String, var bundle: AntiforgeryBundle
) -> MerAuthHeaders:
    var headers = MerAuthHeaders()
    headers.add_set_cookie(auth_set_cookie)
    headers.add_set_cookie(bundle.set_cookie_header.copy_to_string())
    var tok = bundle.token.copy_to_string()
    if tok.byte_length() > 0:
        headers.csrf_token = tok^
    _ = bundle^
    return headers^


def _after_cookie_sign_in_issue_csrf[
    R: HasMerRequest & HasIdentity & Deinitable
](
    var cap: NoneType, var res: CookieSignInResult, mut env: R
) -> Effect[MerAuthHeaders, IdentityError, R]:
    _ = cap
    var auth_set_cookie = res.set_cookie_header.copy_to_string()
    _ = res^
    comptime if (R.IdentityPolicies & POL_BROWSER_CSRF) != UInt32(0):
        var id_c: EffectConstruction[IdentityError, R]
        try:
            id_c = EffectConstruction[IdentityError, R](
                env.memory().try_clone(), IdentityError.from_memory
            )
        except mem_err:
            return Effect[MerAuthHeaders, IdentityError, R].refused(
                mem_err^, IdentityError.from_memory
            )
        var req_headers = List[HttpHeader]()
        var cookie_pair = _extract_cookie_nv_pair(auth_set_cookie)
        if env.has_request_state():
            if case .some(ref existing) = env.mer_request().header("cookie"):
                if existing.byte_length() > 0:
                    var combined = existing + String("; ") + cookie_pair
                    cookie_pair = combined^
        if cookie_pair.byte_length() > 0:
            req_headers.append(HttpHeader(String("cookie"), cookie_pair^))
        var csrf_eff = env.identity().issue_antiforgery(id_c, req_headers^)
        return csrf_eff^.map_with_storage[
            String, MerAuthHeaders, _combine_auth_and_csrf_headers
        ](id_c, auth_set_cookie^)
    else:
        var out = MerAuthHeaders()
        out.add_set_cookie(auth_set_cookie)
        return Effect[MerAuthHeaders, IdentityError, R].succeed_once[
            IdentityError.from_memory
        ](out^, env.memory())


def _logout_cookie_to_headers(
    cap: NoneType, var set_cookie: String
) -> MerAuthHeaders:
    _ = cap
    var headers = MerAuthHeaders()
    headers.add_set_cookie(set_cookie)
    return headers^


def _identity_remember_effect[
    E: Movable & Deinitable,
    R: HasMerRequest & HasIdentity & Deinitable,
](
    mut env: R, var credential: CompletedLogin
) -> Effect[MerAuthHeaders, MerError[E], R]:
    comptime if (R.IdentityPolicies & POL_COOKIES) == UInt32(0):
        credential^.discard()
        return env_fail[MerAuthHeaders, E, R](
            env,
            MerError[E].config(
                String(
                    "IdentitySecurityPolicy.remember requires POL_COOKIES on"
                    " IdentityHandle"
                )
            ),
        )
    else:
        var mer_c: EffectConstruction[MerError[E], R]
        var id_c: EffectConstruction[IdentityError, R]
        try:
            mer_c = env_effect_construction[E, R](env)
            id_c = EffectConstruction[IdentityError, R](
                env.memory().try_clone(), IdentityError.from_memory
            )
        except mem_err:
            credential^.discard()
            return Effect[MerAuthHeaders, MerError[E], R].refused(
                mem_err^, _mer_on_memory[E]
            )
        var sign_eff = env.identity().sign_in_cookie(id_c, credential^)
        comptime if (R.IdentityPolicies & POL_BROWSER_CSRF) != UInt32(0):
            var with_csrf = sign_eff^.flat_map_once_with_storage[
                NoneType, MerAuthHeaders, _after_cookie_sign_in_issue_csrf[R]
            ](id_c, NoneType())
            return with_csrf^.map_error_with_storage[
                NoneType, MerError[E], _map_identity_error[E]
            ](mer_c, NoneType())
        else:
            var hdr_eff = sign_eff^.map_with_storage[
                NoneType, MerAuthHeaders, _sign_in_result_to_headers
            ](id_c, NoneType())
            return hdr_eff^.map_error_with_storage[
                NoneType, MerError[E], _map_identity_error[E]
            ](mer_c, NoneType())


def _identity_forget_effect[
    E: Movable & Deinitable,
    R: HasMerRequest & HasIdentity & Deinitable,
](mut env: R) -> Effect[MerAuthHeaders, MerError[E], R]:
    comptime if (R.IdentityPolicies & POL_COOKIES) == UInt32(0):
        return env_fail[MerAuthHeaders, E, R](
            env,
            MerError[E].config(
                String(
                    "IdentitySecurityPolicy.forget requires POL_COOKIES on"
                    " IdentityHandle"
                )
            ),
        )
    else:
        if not env.has_request_state():
            return env_succeed[MerAuthHeaders, E, R](env, MerAuthHeaders())
        var grant_opt = env.mer_request().identity_grant()
        if not grant_opt:
            return env_succeed[MerAuthHeaders, E, R](env, MerAuthHeaders())
        var grant = grant_opt.take()
        if not grant.authenticated:
            return env_succeed[MerAuthHeaders, E, R](env, MerAuthHeaders())
        var mer_c: EffectConstruction[MerError[E], R]
        var id_c: EffectConstruction[IdentityError, R]
        try:
            mer_c = env_effect_construction[E, R](env)
            id_c = EffectConstruction[IdentityError, R](
                env.memory().try_clone(), IdentityError.from_memory
            )
        except mem_err:
            return Effect[MerAuthHeaders, MerError[E], R].refused(
                mem_err^, _mer_on_memory[E]
            )
        var actor = grant.borrow_self_grant(env.identity().raw_handle())
        var req_headers = _request_cookie_headers(env.mer_request())
        var logout_eff = env.identity().logout_cookie(
            id_c, actor, req_headers^
        )
        var hdr_eff = logout_eff^.map_with_storage[
            NoneType, MerAuthHeaders, _logout_cookie_to_headers
        ](id_c, NoneType())
        return hdr_eff^.map_error_with_storage[
            NoneType, MerError[E], _map_identity_error[E]
        ](mer_c, NoneType())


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


def _permission_str_requirements(permission: String) -> List[AuthRequirement]:
    var reqs = List[AuthRequirement]()
    reqs.append(AuthRequirement.authenticated())
    if permission == String(Authenticated) or permission == String(
        "authenticated"
    ):
        return reqs^
    var prefix_len = len(ROLE_PRINCIPAL_PREFIX.as_bytes())
    if _starts_with_static(permission, ROLE_PRINCIPAL_PREFIX):
        var pb = permission.as_bytes()
        if len(pb) > prefix_len:
            var role_name = String(
                StringSpan(unsafe_from_utf8=pb[prefix_len : len(pb)])
            )
            reqs.append(AuthRequirement.role(role_name^))
            return reqs^
    reqs.append(AuthRequirement.permission(permission.copy()))
    return reqs^


def _bool_to_permission_result(
    permission: String, var allowed: Bool
) -> MerPermissionResult:
    if allowed:
        return MerPermissionResult.Allowed(
            String("LiveIdentityPolicy: permitted '") + permission + String("'")
        )
    return MerPermissionResult.Denied(
        String("LiveIdentityPolicy: denied '") + permission + String("'")
    )


def has_permission_effect[
    E: Movable & Deinitable,
    R: HasMerRequest & HasIdentity & Deinitable,
](
    mut env: R, permission: String
) -> Effect[MerPermissionResult, MerError[E], R]:
    """High-assurance live-DB Pyramid permission check via `env.identity().authorize_policy(...)`.

    Comptime-gated on `R: HasIdentity`: fails compilation on any `MerEnv` without `mer_identity()`
    / `mer_identity_sql()` (Negative Proof #62). Re-loads user, `user_roles`, `user_claims`,
    and `effect_identity_role_claims` from Turso to catch concurrent revocations immediately.
    """
    if permission == String(NO_PERMISSION_REQUIRED):
        return env_succeed[MerPermissionResult, E, R](
            env, MerPermissionResult.Allowed(String("NO_PERMISSION_REQUIRED"))
        )
    if permission == String(Everyone):
        return env_succeed[MerPermissionResult, E, R](
            env, MerPermissionResult.Allowed(String("Principal system.Everyone"))
        )
    if not env.has_request_state():
        return env_succeed[MerPermissionResult, E, R](
            env,
            MerPermissionResult.Denied(
                String("Denied: no active request for permission '")
                + permission
                + String("'")
            ),
        )
    var grant_opt = env.mer_request().identity_grant()
    if not grant_opt:
        return env_succeed[MerPermissionResult, E, R](
            env,
            MerPermissionResult.Denied(
                String("Denied: unauthenticated request for permission '")
                + permission
                + String("'")
            ),
        )
    var grant = grant_opt.take()
    if not grant.authenticated:
        return env_succeed[MerPermissionResult, E, R](
            env,
            MerPermissionResult.Denied(
                String("Denied: unauthenticated request for permission '")
                + permission
                + String("'")
            ),
        )
    var mer_c: EffectConstruction[MerError[E], R]
    var id_c: EffectConstruction[IdentityError, R]
    try:
        mer_c = env_effect_construction[E, R](env)
        id_c = EffectConstruction[IdentityError, R](
            env.memory().try_clone(), IdentityError.from_memory
        )
    except mem_err:
        return Effect[MerPermissionResult, MerError[E], R].refused(
            mem_err^, _mer_on_memory[E]
        )
    var actor = grant.borrow_self_grant(env.identity().raw_handle())
    var reqs = _permission_str_requirements(permission)
    var auth_eff = env.identity().authorize_policy(id_c, actor, reqs^)
    var perm_eff = auth_eff^.map_with_storage[
        String, MerPermissionResult, _bool_to_permission_result
    ](id_c, permission.copy())
    return perm_eff^.map_error_with_storage[
        NoneType, MerError[E], _map_identity_error[E]
    ](mer_c, NoneType())


# ---------------------------------------------------------------------------
# 2. Hardened `IdentitySecurityPolicy[E, R]` & `LiveIdentitySecurityPolicy[E, R]`
# ---------------------------------------------------------------------------


struct IdentitySecurityPolicy[
    E: Movable & Deinitable,
    R: HasMerRequest & HasIdentity & Deinitable,
](
    Copyable,
    Defaultable,
    ImplicitlyCopyable,
    MerSecurityPolicy,
    Movable,
    UnsafeAuditedCapture,
):
    """Canonical effectful Pyramid 2.0 `MerSecurityPolicy` standing directly on
    `mpkgs/effect_server_identity` + `identity_rs`:
    - `identity` / `authenticated_userid`: projects `EXT_IDENTITY_GRANT` (user + role claims).
    - `permits`: two-mode fail-closed (Pyramid ACL lineage if `len(acl_lineage) > 0`, else
      RBAC/CBAC role + permission claims projected from `effect_identity_role_claims`).
    - `remember`: consumes linear `CompletedLogin`, calls `sign_in_cookie` (+ `issue_antiforgery`).
    - `forget`: calls `logout_cookie` revoking the session cookie cleanly.
    """

    comptime Err = Self.E
    comptime Env = Self.R
    comptime RememberCredential = CompletedLogin

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.R]()

    def __init__(out self):
        pass

    @staticmethod
    def identity(req: MerRequest) -> MerIdentity:
        return req.identity()

    @staticmethod
    def authenticated_userid(req: MerRequest) -> Optional[String]:
        return req.authenticated_userid()

    @staticmethod
    def permits(
        mut env: Self.Env,
        acl_lineage: List[List[MerAclAce]],
        permission: String,
    ) -> Effect[MerPermissionResult, MerError[Self.Err], Self.Env]:
        var ident = env.mer_request().identity() if env.has_request_state() else MerIdentity.anonymous()
        return env_succeed[MerPermissionResult, Self.Err, Self.Env](
            env, mer_evaluate_identity_permission(ident, acl_lineage, permission)
        )

    @staticmethod
    def remember(
        mut env: Self.Env,
        var credential: CompletedLogin,
    ) -> Effect[MerAuthHeaders, MerError[Self.Err], Self.Env]:
        return _identity_remember_effect[Self.Err, Self.Env](env, credential^)

    @staticmethod
    def forget(
        mut env: Self.Env,
    ) -> Effect[MerAuthHeaders, MerError[Self.Err], Self.Env]:
        return _identity_forget_effect[Self.Err, Self.Env](env)


struct LiveIdentitySecurityPolicy[
    E: Movable & Deinitable,
    R: HasMerRequest & HasIdentity & Deinitable,
](
    Copyable,
    Defaultable,
    ImplicitlyCopyable,
    MerSecurityPolicy,
    Movable,
    UnsafeAuditedCapture,
):
    """High-assurance Pyramid 2.0 `MerSecurityPolicy` whose `permits(...)` re-evaluates
    non-ACL permissions against live Turso DB state via `env.identity().authorize_policy(...)`
    (catching concurrent role/claim revocations and TOCTOU changes on every request).
    """

    comptime Err = Self.E
    comptime Env = Self.R
    comptime RememberCredential = CompletedLogin

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.R]()

    def __init__(out self):
        pass

    @staticmethod
    def identity(req: MerRequest) -> MerIdentity:
        return req.identity()

    @staticmethod
    def authenticated_userid(req: MerRequest) -> Optional[String]:
        return req.authenticated_userid()

    @staticmethod
    def permits(
        mut env: Self.Env,
        acl_lineage: List[List[MerAclAce]],
        permission: String,
    ) -> Effect[MerPermissionResult, MerError[Self.Err], Self.Env]:
        if permission == String(NO_PERMISSION_REQUIRED):
            return env_succeed[MerPermissionResult, Self.Err, Self.Env](
                env, MerPermissionResult.Allowed(String("NO_PERMISSION_REQUIRED"))
            )
        if len(acl_lineage) > 0:
            var ident = env.mer_request().identity() if env.has_request_state() else MerIdentity.anonymous()
            return env_succeed[MerPermissionResult, Self.Err, Self.Env](
                env, mer_acl_permits(acl_lineage, ident.principals, permission)
            )
        return has_permission_effect[Self.Err, Self.Env](env, permission)

    @staticmethod
    def remember(
        mut env: Self.Env,
        var credential: CompletedLogin,
    ) -> Effect[MerAuthHeaders, MerError[Self.Err], Self.Env]:
        return _identity_remember_effect[Self.Err, Self.Env](env, credential^)

    @staticmethod
    def forget(
        mut env: Self.Env,
    ) -> Effect[MerAuthHeaders, MerError[Self.Err], Self.Env]:
        return _identity_forget_effect[Self.Err, Self.Env](env)


# ---------------------------------------------------------------------------
# 3. Top-Level Pyramid `remember` & `forget` Policy Dispatchers
# ---------------------------------------------------------------------------


def _active_security_policy_index[Cfg: MerConfigSpec]() -> Int:
    comptime flat = TypeList[
        Trait=MerActionSpec, Cfg.ActionsType.flat_types()
    ]()
    comptime resolved = resolve_conflicts[Cfg.ActionsType]()
    comptime for i in range(len(flat)):
        comptime if flat[i].Kind == ACTION_SECURITY_POLICY:
            comptime if resolved.is_active(i):
                return i
    return -1


def remember[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    Cred: Movable,
](
    mut env: R, var credential: Cred
) -> Effect[MerAuthHeaders, MerError[E], R]:
    """Pyramid top-level `remember(request, credential)` dispatching to `Cfg`'s configured
    `MerSecurityPolicy.remember` with compile-time credential type checking (Negative Proof #72).
    """
    comptime pol_idx = _active_security_policy_index[Cfg]()
    comptime assert pol_idx >= 0, (
        "SecurityPolicyError: remember() requires set_security_policy[...] on"
        " Configurator"
    )
    comptime flat = TypeList[
        Trait=MerActionSpec, Cfg.ActionsType.flat_types()
    ]()
    comptime PolTarget = flat[pol_idx].TargetType
    comptime assert conforms_to(PolTarget, MerSecurityPolicy), (
        "SecurityPolicyError: configured security policy must conform to"
        " MerSecurityPolicy"
    )
    comptime assert PolTarget.Env == R, (
        "SecurityPolicyError: remember() Env does not match configured"
        " MerSecurityPolicy.Env"
    )
    comptime assert PolTarget.Err == E, (
        "SecurityPolicyError: remember() Err does not match configured"
        " MerSecurityPolicy.Err"
    )
    comptime assert PolTarget.RememberCredential == Cred, (
        "SecurityPolicyError: remember() credential type must match"
        " MerSecurityPolicy.RememberCredential (e.g. linear CompletedLogin,"
        " never raw String)"
    )
    var eff = PolTarget.remember(
        rebind[PolTarget.Env](env),
        rebind_var[PolTarget.RememberCredential](credential^),
    )
    return rebind_var[Effect[MerAuthHeaders, MerError[E], R]](eff^)


def forget[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
](mut env: R) -> Effect[MerAuthHeaders, MerError[E], R]:
    """Pyramid top-level `forget(request)` dispatching to `Cfg`'s configured
    `MerSecurityPolicy.forget`.
    """
    comptime pol_idx = _active_security_policy_index[Cfg]()
    comptime assert pol_idx >= 0, (
        "SecurityPolicyError: forget() requires set_security_policy[...] on"
        " Configurator"
    )
    comptime flat = TypeList[
        Trait=MerActionSpec, Cfg.ActionsType.flat_types()
    ]()
    comptime PolTarget = flat[pol_idx].TargetType
    comptime assert conforms_to(PolTarget, MerSecurityPolicy), (
        "SecurityPolicyError: configured security policy must conform to"
        " MerSecurityPolicy"
    )
    comptime assert PolTarget.Env == R, (
        "SecurityPolicyError: forget() Env does not match configured"
        " MerSecurityPolicy.Env"
    )
    comptime assert PolTarget.Err == E, (
        "SecurityPolicyError: forget() Err does not match configured"
        " MerSecurityPolicy.Err"
    )
    var eff = PolTarget.forget(rebind[PolTarget.Env](env))
    return rebind_var[Effect[MerAuthHeaders, MerError[E], R]](eff^)


# ---------------------------------------------------------------------------
# 4. Compile-Time `MerConfigSpec` -> `ProtectedRouteRule` Builder
# ---------------------------------------------------------------------------


def _permission_requirements(permission: StaticString) -> List[AuthRequirement]:
    return _permission_str_requirements(String(permission))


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
    """Compile active `ACTION_ROUTE`, `ACTION_VIEW`, `ACTION_WEBSOCKET_VIEW`,
    `ACTION_DEFAULT_PERMISSION`, and `ACTION_DEFAULT_CSRF` actions in `Cfg` into
    `effect_server_identity` `ProtectedRouteRule` entries (single source of truth!).
    """
    comptime flat = TypeList[
        Trait=MerActionSpec, Cfg.ActionsType.flat_types()
    ]()
    comptime resolved = resolve_conflicts[Cfg.ActionsType]()

    var default_csrf = False
    var default_perm_str = String("")
    comptime for k in range(len(flat)):
        comptime if flat[k].Kind == ACTION_DEFAULT_CSRF:
            comptime if resolved.is_active(k):
                default_csrf = (
                    flat[k].Flags & ACT_FLAG_REQUIRE_CSRF
                ) != UInt32(0)
        elif flat[k].Kind == ACTION_DEFAULT_PERMISSION:
            comptime if resolved.is_active(k):
                default_perm_str = String(flat[k].Permission)

    var has_default_perm = (
        default_perm_str.byte_length() > 0
        and default_perm_str != String(NO_PERMISSION_REQUIRED)
    )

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
                                if has_default_perm:
                                    var reqs = _permission_str_requirements(
                                        default_perm_str
                                    )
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
                                elif default_allow_anonymous:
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
                    if has_default_perm:
                        var reqs = _permission_str_requirements(
                            default_perm_str
                        )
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
                    elif default_allow_anonymous:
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


def build_identity_asgi_hook[
    Cfg: MerConfigSpec
](
    enable_cookie_auth: Bool = True,
    enable_bearer_auth: Bool = True,
    edge_authz: Bool = False,
    default_allow_anonymous: Bool = True,
) -> IdentityAsgiHook:
    """Auto-compile Layer-1 `IdentityAsgiHook` directly from `Cfg` (single source of truth).

    - When `edge_authz == False` (Pyramid-faithful default): installs cookie/bearer projection
      and `ProtectedRequestGrant` antiforgery verification for every route requiring CSRF, while
      allowing anonymous requests through to Pyramid's `SECURED` deriver + `forbidden_view` so
      custom 403 views render with live CSP nonces and identity state.
    - When `edge_authz == True`: compiles every route's `permission=` and `set_default_permission`
      strictly into Layer-1 Rust `RoleClaimAuthorizationPolicy` enforcement as well; views with
      neither a route/view permission nor `set_default_permission` follow `default_allow_anonymous`.
    """
    var rules = build_protected_route_rules[Cfg](
        default_allow_anonymous=default_allow_anonymous
    )
    if not edge_authz:
        var proj_rules = List[ProtectedRouteRule]()
        for i in range(len(rules)):
            ref r = rules[i]
            if r.match_mode == MATCH_ROUTE_ID:
                proj_rules.append(
                    ProtectedRouteRule.anonymous_route_id(
                        r.route_id,
                        method_mask=r.method_mask,
                        require_csrf=r.require_csrf,
                    )
                )
            else:
                proj_rules.append(
                    ProtectedRouteRule.anonymous_exact(
                        r.path_prefix.copy(),
                        method_mask=r.method_mask,
                        require_csrf=r.require_csrf,
                    )
                )
        return IdentityAsgiHook(
            enable_cookie_auth=enable_cookie_auth,
            enable_bearer_auth=enable_bearer_auth,
            enforce_global_csrf_on_unsafe=False,
            routes=proj_rules^,
        )
    return IdentityAsgiHook(
        enable_cookie_auth=enable_cookie_auth,
        enable_bearer_auth=enable_bearer_auth,
        enforce_global_csrf_on_unsafe=False,
        routes=rules^,
    )
