"""ASGI integration: `IdentityAsgiHook`, `ProtectedRouteRule`, `AuthRequirement`, `install_identity_hook`, and `read_scope_identity_grant`.

Connects `effect_server_identity` to `mpkgs/asgi`'s `AsgiExtensions` seam without modifying
`crates/*` or `mpkgs/asgi/*`, enforcing per-method, `Prefix`/`Exact`/`RouteId`, `allow_anonymous`
precedence, and full conjunctive `RoleClaimAuthorizationPolicy` rules while projecting unforgeable
`EXT_IDENTITY_GRANT` claims + grant IDs into Mojo ASGI handlers.
"""

from std.collections import Array
from std.ffi import c_size_t
from asgi import EXT_IDENTITY_GRANT, AsgiExtensions, AsgiScope
from effect import PreparedValues
from effect.core.capture import UnsafeAuditedCapture
from .config import IDENTITY_SCOPE_HEADER_BYTES
from .errors import IdentityError
from .ffi import (
    AUTH_REQ_AUTHENTICATED,
    AUTH_REQ_CLAIM,
    AUTH_REQ_CLAIM_TYPE,
    AUTH_REQ_PERMISSION,
    AUTH_REQ_ROLE,
    AUTH_REQ_ROUTE_PERMISSION,
    CIdentityAsgiHookConfig,
    CIdentityAuthRequirement,
    CIdentityProtectedRoute,
    CIdentitySlice,
    IDENTITY_OK,
    MATCH_EXACT,
    MATCH_PREFIX,
    MATCH_ROUTE_ID,
    METHOD_ANY,
    METHOD_DELETE,
    METHOD_GET,
    METHOD_HEAD,
    METHOD_MASK_ALL_KNOWN,
    METHOD_OPTIONS,
    METHOD_PATCH,
    METHOD_POST,
    METHOD_PUT,
    ffi_identity_install_asgi_hook,
)
from .grants import ScopeIdentityGrant, Uuid16
from .handle import IdentityHandle


struct AuthRequirement(Copyable, Movable, UnsafeAuditedCapture):
    """One conjunctive requirement compiled onto untouched `RoleClaimAuthorizationPolicy`.
    """

    var kind: UInt8
    var primary: String
    var secondary: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        kind: UInt8,
        var primary: String = String(""),
        var secondary: String = String(""),
    ):
        self.kind = kind
        self.primary = primary^
        self.secondary = secondary^

    def __init__(out self, *, copy: Self):
        self.kind = copy.kind
        self.primary = copy.primary.copy()
        self.secondary = copy.secondary.copy()

    @staticmethod
    def authenticated() -> Self:
        """Require an authenticated principal (`RoleClaimAuthorizationPolicy::require_authenticated_user`).
        """
        return Self(AUTH_REQ_AUTHENTICATED)

    @staticmethod
    def role(var role_name: String) -> Self:
        """Require an authenticated principal carrying `role_name` (`require_role`).
        """
        return Self(AUTH_REQ_ROLE, role_name^)

    @staticmethod
    def claim(var claim_type: String, var claim_value: String) -> Self:
        """Require an exact `(claim_type, claim_value)` claim match (`require_claim`).
        """
        return Self(AUTH_REQ_CLAIM, claim_type^, claim_value^)

    @staticmethod
    def claim_type(var claim_type: String) -> Self:
        """Require presence of `claim_type` with any value (`require_claim_type`).
        """
        return Self(AUTH_REQ_CLAIM_TYPE, claim_type^)

    @staticmethod
    def permission(
        var permission_value: String, var claim_type: String = String("")
    ) -> Self:
        """Require `permission_value` under default `"permission"` or custom `claim_type`.
        """
        return Self(AUTH_REQ_PERMISSION, permission_value^, claim_type^)

    @staticmethod
    def route_permission(var method: String, var route: String) -> Self:
        """Require exact normalized `"{METHOD} {route}"` permission (`require_route_permission`).
        """
        return Self(AUTH_REQ_ROUTE_PERMISSION, method^, route^)


struct ProtectedRouteRule(Copyable, Movable, UnsafeAuditedCapture):
    """One route protection or explicit anonymous-exemption rule enforced by `IdentityAsgiHook`.

    Supports per-method bitmasks (`METHOD_*`), `MATCH_PREFIX` / `MATCH_EXACT` / `MATCH_ROUTE_ID`
    (`MatchedRouteId`), explicit `allow_anonymous` override with deterministic specificity
    precedence (`RouteId` > `Exact` > longest `Prefix`), and arbitrary conjunctive
    `AuthRequirement` lists compiled onto untouched `RoleClaimAuthorizationPolicy`.
    """

    var path_prefix: String
    var require_auth: Bool
    var require_csrf: Bool
    var required_role: String
    var required_permission: String
    var method_mask: UInt16
    var match_mode: UInt8
    var route_id: UInt32
    var allow_anonymous: Bool
    var requirements: List[AuthRequirement]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var path_prefix: String,
        require_auth: Optional[Bool] = None,
        require_csrf: Bool = False,
        var required_role: String = String(""),
        var required_permission: String = String(""),
        method_mask: UInt16 = METHOD_ANY,
        match_mode: UInt8 = MATCH_PREFIX,
        route_id: UInt32 = UInt32(0),
        allow_anonymous: Bool = False,
        var requirements: List[AuthRequirement] = List[AuthRequirement](),
    ):
        self.path_prefix = path_prefix^
        if case .some(explicit_auth) = require_auth:
            self.require_auth = explicit_auth
        else:
            self.require_auth = not allow_anonymous
        self.require_csrf = require_csrf
        self.required_role = required_role^
        self.required_permission = required_permission^
        self.method_mask = method_mask
        self.match_mode = match_mode
        self.route_id = route_id
        self.allow_anonymous = allow_anonymous
        self.requirements = requirements^

    def __init__(out self, *, copy: Self):
        self.path_prefix = copy.path_prefix.copy()
        self.require_auth = copy.require_auth
        self.require_csrf = copy.require_csrf
        self.required_role = copy.required_role.copy()
        self.required_permission = copy.required_permission.copy()
        self.method_mask = copy.method_mask
        self.match_mode = copy.match_mode
        self.route_id = copy.route_id
        self.allow_anonymous = copy.allow_anonymous
        self.requirements = copy.requirements.copy()

    @staticmethod
    def prefix(
        var path_prefix: String,
        method_mask: UInt16 = METHOD_ANY,
        require_auth: Bool = True,
        require_csrf: Bool = False,
        var requirements: List[AuthRequirement] = List[AuthRequirement](),
    ) -> Self:
        """Build a segment-aware prefix protection rule."""
        return Self(
            path_prefix^,
            require_auth=require_auth,
            require_csrf=require_csrf,
            method_mask=method_mask,
            match_mode=MATCH_PREFIX,
            requirements=requirements^,
        )

    @staticmethod
    def exact(
        var path: String,
        method_mask: UInt16 = METHOD_ANY,
        require_auth: Bool = True,
        require_csrf: Bool = False,
        var requirements: List[AuthRequirement] = List[AuthRequirement](),
    ) -> Self:
        """Build an exact-path protection rule (outranks prefix rules)."""
        return Self(
            path^,
            require_auth=require_auth,
            require_csrf=require_csrf,
            method_mask=method_mask,
            match_mode=MATCH_EXACT,
            requirements=requirements^,
        )

    @staticmethod
    def for_route_id(
        route_id: UInt32,
        method_mask: UInt16 = METHOD_ANY,
        require_auth: Bool = True,
        require_csrf: Bool = False,
        var requirements: List[AuthRequirement] = List[AuthRequirement](),
    ) -> Self:
        """Build a `MatchedRouteId(route_id)` protection rule (highest specificity tier).
        """
        return Self(
            String(""),
            require_auth=require_auth,
            require_csrf=require_csrf,
            method_mask=method_mask,
            match_mode=MATCH_ROUTE_ID,
            route_id=route_id,
            requirements=requirements^,
        )

    @staticmethod
    def anonymous_prefix(
        var path_prefix: String,
        method_mask: UInt16 = METHOD_ANY,
        require_csrf: Bool = False,
    ) -> Self:
        """Explicitly exempt a path prefix from broader shorter-prefix protection.
        """
        return Self(
            path_prefix^,
            require_auth=False,
            require_csrf=require_csrf,
            method_mask=method_mask,
            match_mode=MATCH_PREFIX,
            allow_anonymous=True,
        )

    @staticmethod
    def anonymous_exact(
        var path: String,
        method_mask: UInt16 = METHOD_ANY,
        require_csrf: Bool = False,
    ) -> Self:
        """Explicitly exempt an exact path from broader prefix protection."""
        return Self(
            path^,
            require_auth=False,
            require_csrf=require_csrf,
            method_mask=method_mask,
            match_mode=MATCH_EXACT,
            allow_anonymous=True,
        )

    @staticmethod
    def anonymous_route_id(
        route_id: UInt32,
        method_mask: UInt16 = METHOD_ANY,
        require_csrf: Bool = False,
    ) -> Self:
        """Explicitly exempt a matched route ID from broader prefix/exact protection.
        """
        return Self(
            String(""),
            require_auth=False,
            require_csrf=require_csrf,
            method_mask=method_mask,
            match_mode=MATCH_ROUTE_ID,
            route_id=route_id,
            allow_anonymous=True,
        )

    def add_requirement(mut self, var req: AuthRequirement):
        """Append one conjunctive `AuthRequirement` to this rule."""
        self.requirements.append(req^)

    def with_requirement(var self, var req: AuthRequirement) -> Self:
        """Fluent builder appending one conjunctive `AuthRequirement`."""
        self.requirements.append(req^)
        return self^


struct IdentityAsgiHook(Copyable, Movable, UnsafeAuditedCapture):
    """Configuration bundle for installing `IdentityAsgiHook` onto `AsgiExtensions`.
    """

    var enable_cookie_auth: Bool
    var enable_bearer_auth: Bool
    var enforce_global_csrf_on_unsafe: Bool
    var routes: List[ProtectedRouteRule]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        enable_cookie_auth: Bool = True,
        enable_bearer_auth: Bool = True,
        enforce_global_csrf_on_unsafe: Bool = False,
        var routes: List[ProtectedRouteRule] = List[ProtectedRouteRule](),
    ):
        self.enable_cookie_auth = enable_cookie_auth
        self.enable_bearer_auth = enable_bearer_auth
        self.enforce_global_csrf_on_unsafe = enforce_global_csrf_on_unsafe
        self.routes = routes^

    def __init__(out self, *, copy: Self):
        self.enable_cookie_auth = copy.enable_cookie_auth
        self.enable_bearer_auth = copy.enable_bearer_auth
        self.enforce_global_csrf_on_unsafe = copy.enforce_global_csrf_on_unsafe
        self.routes = copy.routes.copy()

    def add_route(mut self, var rule: ProtectedRouteRule):
        self.routes.append(rule^)

    @inline(.always)
    def install[
        Caps: UInt32, Policies: UInt32
    ](
        self,
        identity: IdentityHandle[Caps, Policies],
        extensions: AsgiExtensions,
    ) raises IdentityError:
        install_identity_hook(identity, extensions, self)


def install_identity_hook[
    Caps: UInt32, Policies: UInt32
](
    identity: IdentityHandle[Caps, Policies],
    extensions: AsgiExtensions,
    hook: IdentityAsgiHook,
) raises IdentityError:
    """Install `IdentityAsgiHook` onto `AsgiExtensions` (`before_environment` + `middleware` + `EXT_IDENTITY_GRANT`).
    """
    var n = len(hook.routes)
    var total_reqs = 0
    for i in range(n):
        total_reqs += len(hook.routes[i].requirements)

    var c_reqs: PreparedValues[CIdentityAuthRequirement]
    var c_routes: PreparedValues[CIdentityProtectedRoute]
    try:
        c_reqs = PreparedValues[CIdentityAuthRequirement](
            identity._control_memory(), total_reqs
        )
        for i in range(n):
            var rcount = len(hook.routes[i].requirements)
            for j in range(rcount):
                c_reqs.append(
                    CIdentityAuthRequirement(
                        hook.routes[i].requirements[j].kind,
                        UInt8(0),
                        UInt8(0),
                        UInt8(0),
                        UInt8(0),
                        UInt8(0),
                        UInt8(0),
                        UInt8(0),
                        CIdentitySlice.from_span(
                            hook.routes[i].requirements[j].primary.as_bytes()
                        ),
                        CIdentitySlice.from_span(
                            hook.routes[i].requirements[j].secondary.as_bytes()
                        ),
                    )
                )

        c_routes = PreparedValues[CIdentityProtectedRoute](
            identity._control_memory(), n
        )
        var req_offset = 0
        for i in range(n):
            var rcount = len(hook.routes[i].requirements)
            var req_ptr = c_size_t(0)
            if rcount > 0:
                req_ptr = c_size_t(
                    Int(c_reqs.as_span().unsafe_ptr().unsafe_offset(req_offset))
                )
            req_offset += rcount
            c_routes.append(
                CIdentityProtectedRoute(
                    CIdentitySlice.from_span(
                        hook.routes[i].path_prefix.as_bytes()
                    ),
                    CIdentitySlice.from_span(
                        hook.routes[i].required_role.as_bytes()
                    ),
                    CIdentitySlice.from_span(
                        hook.routes[i].required_permission.as_bytes()
                    ),
                    req_ptr,
                    c_size_t(rcount),
                    hook.routes[i].route_id,
                    hook.routes[i].method_mask,
                    UInt8(1) if hook.routes[i].require_auth else UInt8(0),
                    UInt8(1) if hook.routes[i].require_csrf else UInt8(0),
                    hook.routes[i].match_mode,
                    UInt8(1) if hook.routes[i].allow_anonymous else UInt8(0),
                    UInt8(0),
                    UInt8(0),
                    UInt8(0),
                    UInt8(0),
                    UInt8(0),
                    UInt8(0),
                )
            )
    except err:
        raise IdentityError.from_memory(err)

    var routes_ptr = c_size_t(0)
    if n > 0:
        routes_ptr = c_size_t(Int(c_routes.as_span().unsafe_ptr()))
    var cfg = CIdentityAsgiHookConfig(
        UInt8(1) if hook.enable_cookie_auth else UInt8(0),
        UInt8(1) if hook.enable_bearer_auth else UInt8(0),
        UInt8(1) if hook.enforce_global_csrf_on_unsafe else UInt8(0),
        UInt8(0),
        UInt8(0),
        UInt8(0),
        UInt8(0),
        UInt8(0),
        routes_ptr,
        c_size_t(n),
    )
    var st = ffi_identity_install_asgi_hook(
        identity.raw_handle(), extensions.raw_handle(), cfg
    )
    _ = c_routes^
    _ = c_reqs^
    if st != IDENTITY_OK:
        raise IdentityError.from_status(st)


# Authoritative wire offsets and flag bitmasks matching `rust/src/grants.rs::encode_scope_payload`.
comptime _SCOPE_UUID_BYTES = 16
comptime _SCOPE_OFF_FLAGS = 16
comptime _SCOPE_OFF_ROLES_LEN = 18
comptime _SCOPE_OFF_PERMS_LEN = 20
comptime _SCOPE_OFF_USER_LEN = 22
comptime _SCOPE_OFF_GRANT_ID = 24
comptime _SCOPE_FLAG_AUTHENTICATED = UInt8(1) << UInt8(0)
comptime _SCOPE_FLAG_CSRF_VERIFIED = UInt8(1) << UInt8(1)
comptime _SCOPE_FLAG_HAS_PROTECTED_GRANT = UInt8(1) << UInt8(2)


def _read_u16_le(ptr: Pointer[UInt8, ImmUntrackedOrigin], offset: Int) -> Int:
    return Int(ptr[unsafe_offset=offset]) | (
        Int(ptr[unsafe_offset=offset + 1]) << 8
    )


def _read_u64_le(
    ptr: Pointer[UInt8, ImmUntrackedOrigin], offset: Int
) -> UInt64:
    var out = UInt64(0)
    for i in range(8):
        out = out | (UInt64(ptr[unsafe_offset=offset + i]) << UInt64(i * 8))
    return out


def _read_utf8_slice(
    ptr: Pointer[UInt8, ImmUntrackedOrigin], offset: Int, length: Int
) -> String:
    if length <= 0:
        return String("")
    var sp = Span[UInt8, ImmUntrackedOrigin](
        unsafe_ptr=ptr.unsafe_offset(offset), length=length
    )
    return String(StringSpan(unsafe_from_utf8=sp))


def read_scope_identity_grant(
    scope: AsgiScope,
) -> Optional[ScopeIdentityGrant]:
    """Decode read-only claims metadata + opaque unforgeable `grant_id` from `AsgiScope.find_extension(EXT_IDENTITY_GRANT)`.
    """
    var ext_opt = scope.find_extension(EXT_IDENTITY_GRANT)
    if case .some(ext) = ext_opt:
        var raw_len = Int(ext.data.len)
        if (
            ext.data.data == c_size_t(0)
            or raw_len < IDENTITY_SCOPE_HEADER_BYTES
        ):
            return None
        var ptr = Pointer[UInt8, ImmUntrackedOrigin](
            unsafe_from_address=Int(ext.data.data)
        )
        var uid = Array[UInt8, _SCOPE_UUID_BYTES](fill=UInt8(0))
        for i in range(_SCOPE_UUID_BYTES):
            uid[i] = ptr[unsafe_offset=i]
        var flags = ptr[unsafe_offset=_SCOPE_OFF_FLAGS]
        var roles_len = _read_u16_le(ptr, _SCOPE_OFF_ROLES_LEN)
        var perms_len = _read_u16_le(ptr, _SCOPE_OFF_PERMS_LEN)
        var user_len = _read_u16_le(ptr, _SCOPE_OFF_USER_LEN)
        var grant_id = _read_u64_le(ptr, _SCOPE_OFF_GRANT_ID)
        if (
            IDENTITY_SCOPE_HEADER_BYTES + user_len + roles_len + perms_len
            > raw_len
        ):
            return None
        var username = _read_utf8_slice(
            ptr, IDENTITY_SCOPE_HEADER_BYTES, user_len
        )
        var roles_csv = _read_utf8_slice(
            ptr, IDENTITY_SCOPE_HEADER_BYTES + user_len, roles_len
        )
        var perms_csv = _read_utf8_slice(
            ptr, IDENTITY_SCOPE_HEADER_BYTES + user_len + roles_len, perms_len
        )
        return ScopeIdentityGrant(
            Uuid16(uid^),
            (flags & _SCOPE_FLAG_AUTHENTICATED) != UInt8(0),
            (flags & _SCOPE_FLAG_CSRF_VERIFIED) != UInt8(0),
            (flags & _SCOPE_FLAG_HAS_PROTECTED_GRANT) != UInt8(0),
            grant_id,
            username^,
            roles_csv^,
            perms_csv^,
        )
    return None
