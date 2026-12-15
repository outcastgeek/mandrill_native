"""ASGI integration: `IdentityAsgiHook`, `install_identity_hook`, and `read_scope_identity_grant`.

Connects `effect_server_identity` to `mpkgs/asgi`'s `AsgiExtensions` seam without modifying
`crates/*` or `mpkgs/asgi/*`, projecting unforgeable `EXT_IDENTITY_GRANT` claims + grant IDs
into Mojo ASGI handlers.
"""

from std.collections import Array
from std.ffi import c_size_t
from asgi import EXT_IDENTITY_GRANT, AsgiExtensions, AsgiScope
from effect import PreparedValues
from effect.core.capture import UnsafeAuditedCapture
from .config import IDENTITY_SCOPE_HEADER_BYTES
from .errors import IdentityError
from .ffi import (
    CIdentityAsgiHookConfig,
    CIdentityProtectedRoute,
    CIdentitySlice,
    IDENTITY_OK,
    ffi_identity_install_asgi_hook,
)
from .grants import ScopeIdentityGrant, Uuid16
from .handle import IdentityHandle


struct ProtectedRouteRule(Copyable, Movable, UnsafeAuditedCapture):
    """One path-prefix authentication, CSRF, and role/permission protection rule.
    """

    var path_prefix: String
    var require_auth: Bool
    var require_csrf: Bool
    var required_role: String
    var required_permission: String

    @staticmethod
    def audit_capture():
        pass

    def __init__(
        out self,
        var path_prefix: String,
        require_auth: Bool = True,
        require_csrf: Bool = False,
        var required_role: String = String(""),
        var required_permission: String = String(""),
    ):
        self.path_prefix = path_prefix^
        self.require_auth = require_auth
        self.require_csrf = require_csrf
        self.required_role = required_role^
        self.required_permission = required_permission^

    def __init__(out self, *, copy: Self):
        self.path_prefix = copy.path_prefix.copy()
        self.require_auth = copy.require_auth
        self.require_csrf = copy.require_csrf
        self.required_role = copy.required_role.copy()
        self.required_permission = copy.required_permission.copy()


struct IdentityAsgiHook(Copyable, Movable, UnsafeAuditedCapture):
    """Configuration bundle for installing `IdentityAsgiHook` onto `AsgiExtensions`.
    """

    var enable_cookie_auth: Bool
    var enable_bearer_auth: Bool
    var enforce_global_csrf_on_unsafe: Bool
    var routes: List[ProtectedRouteRule]

    @staticmethod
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
    var c_routes: PreparedValues[CIdentityProtectedRoute]
    try:
        c_routes = PreparedValues[CIdentityProtectedRoute](
            identity._control_memory(), n
        )
        for i in range(n):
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
                    UInt8(1) if hook.routes[i].require_auth else UInt8(0),
                    UInt8(1) if hook.routes[i].require_csrf else UInt8(0),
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
    if not ext_opt:
        return None
    var ext = ext_opt.value()
    var raw_len = Int(ext.data.len)
    if ext.data.data == c_size_t(0) or raw_len < IDENTITY_SCOPE_HEADER_BYTES:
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
    if IDENTITY_SCOPE_HEADER_BYTES + user_len + roles_len + perms_len > raw_len:
        return None
    var username = _read_utf8_slice(ptr, IDENTITY_SCOPE_HEADER_BYTES, user_len)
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
