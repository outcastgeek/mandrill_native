"""Pyramid 2.0 `MerSecurityPolicy` trait, `MerPermissionResult` (`Allowed` / `Denied`),
`MerIdentity`, and built-in `AllowAllSecurityPolicy` / `DenyAllSecurityPolicy` for `@mpkgs/mer`.

Mirrors `pyramid.security` (`ISecurityPolicy`, `PermitsResult`, `Allowed`, `Denied`,
`NO_PERMISSION_REQUIRED`) idiomatically in statically typed Mojo 1.3 with zero thread-locals,
zero ambient globals, and explicit `Env: HasMemory & Deinitable` association.
"""

from effect import Effect, HasMemory
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from ..acl import Authenticated, Everyone, MerAclAce
from ..config import NO_PERMISSION_REQUIRED
from ..http import MerError, MerRequest, MerResponse


# Canonical principal prefix for role-derived principals (`role:<name>`).
comptime ROLE_PRINCIPAL_PREFIX: StaticString = StaticString("role:")


# ---------------------------------------------------------------------------
# Internal String-List Value Helpers (Deterministic, Zero Implicit Copies)
# ---------------------------------------------------------------------------


def _str_list_eq(a: List[String], b: List[String]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def _str_list_contains(items: List[String], target: String) -> Bool:
    for i in range(len(items)):
        if items[i] == target:
            return True
    return False


def _str_list_append_unique(mut items: List[String], value: String):
    if value.byte_length() == 0:
        return
    if not _str_list_contains(items, value):
        items.append(value.copy())


def _opt_str_copy(src: Optional[String]) -> Optional[String]:
    var out: Optional[String] = None
    if case .some(ref val) = src:
        out = val.copy()
    return out^


def _opt_str_eq(a: Optional[String], b: Optional[String]) -> Bool:
    if case .some(ref av) = a:
        if case .some(ref bv) = b:
            return av == bv
        return False
    return not Bool(b)


# ---------------------------------------------------------------------------
# 1. Permission Decision Result (`MerPermissionResult`: `Allowed` / `Denied`)
# ---------------------------------------------------------------------------


struct MerPermissionResult(
    Boolable, Copyable, Equatable, Movable, UnsafeAuditedCapture, Writable
):
    """Typed Pyramid `PermitsResult` (`Allowed` / `Denied`) with diagnostic reason
    and matched ACE index (`-1` when no specific ACE matched).
    """

    var allowed: Bool
    var msg: String
    var matched_ace_index: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        allowed: Bool,
        msg: String = String(""),
        matched_ace_index: Int = -1,
    ):
        self.allowed = allowed
        self.msg = msg.copy()
        self.matched_ace_index = matched_ace_index

    def __init__(out self, *, copy: Self):
        self.allowed = copy.allowed
        self.msg = copy.msg.copy()
        self.matched_ace_index = copy.matched_ace_index

    @staticmethod
    def Allowed(msg: String = String(""), matched_ace_index: Int = -1) -> Self:
        """Construct an explicit `Allowed` permission decision (truthy)."""
        return Self(True, msg, matched_ace_index)

    @staticmethod
    def Denied(msg: String = String(""), matched_ace_index: Int = -1) -> Self:
        """Construct an explicit `Denied` permission decision (falsy)."""
        return Self(False, msg, matched_ace_index)

    def __bool__(self) -> Bool:
        return self.allowed

    def is_allowed(self) -> Bool:
        return self.allowed

    def is_denied(self) -> Bool:
        return not self.allowed

    def __eq__(self, other: Self) -> Bool:
        return (
            self.allowed == other.allowed
            and self.msg == other.msg
            and self.matched_ace_index == other.matched_ace_index
        )

    def write_to(self, mut writer: Some[Writer]):
        var tag = StaticString("Allowed") if self.allowed else StaticString(
            "Denied"
        )
        writer.write(tag, "(msg=", self.msg)
        if self.matched_ace_index >= 0:
            writer.write(", matched_ace_index=", self.matched_ace_index)
        writer.write(")")

    def write_repr_to(self, mut writer: Some[Writer]):
        writer.write("MerPermissionResult.")
        self.write_to(writer)


# ---------------------------------------------------------------------------
# 2. Projected Request Identity (`MerIdentity`)
# ---------------------------------------------------------------------------


struct MerIdentity(
    Copyable, Equatable, Movable, UnsafeAuditedCapture, Writable
):
    """Typed Pyramid 2.0 request identity carrying `userid`, effective `principals`,
    assigned `roles`, and `authenticated` status.
    """

    var userid: Optional[String]
    var principals: List[String]
    var roles: List[String]
    var authenticated: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var userid: Optional[String] = None,
        var principals: List[String] = List[String](),
        var roles: List[String] = List[String](),
        authenticated: Bool = False,
    ):
        self.userid = userid^
        self.principals = principals^
        self.roles = roles^
        self.authenticated = authenticated

    def __init__(out self, *, copy: Self):
        self.userid = _opt_str_copy(copy.userid)
        self.principals = copy.principals.copy()
        self.roles = copy.roles.copy()
        self.authenticated = copy.authenticated

    @staticmethod
    def anonymous() -> Self:
        """Build an unauthenticated anonymous identity carrying `[Everyone]`."""
        var principals = List[String]()
        principals.append(String(Everyone))
        return Self(
            userid=None,
            principals=principals^,
            roles=List[String](),
            authenticated=False,
        )

    @staticmethod
    def authenticated_user(
        userid: String,
        var roles: List[String] = List[String](),
        var extra_principals: List[String] = List[String](),
    ) -> Self:
        """Build an authenticated identity carrying `[Everyone, Authenticated, userid, role:<r>, ...]`.
        """
        var principals = List[String]()
        principals.append(String(Everyone))
        principals.append(String(Authenticated))

        var uid: Optional[String] = None
        if userid.byte_length() > 0:
            uid = userid.copy()
            _str_list_append_unique(principals, userid)

        var clean_roles = List[String]()
        for i in range(len(roles)):
            ref role = roles[i]
            if role.byte_length() > 0:
                _str_list_append_unique(clean_roles, role)
                _str_list_append_unique(
                    principals, String(ROLE_PRINCIPAL_PREFIX) + role
                )

        for i in range(len(extra_principals)):
            _str_list_append_unique(principals, extra_principals[i])

        return Self(
            userid=uid^,
            principals=principals^,
            roles=clean_roles^,
            authenticated=True,
        )

    def is_authenticated(self) -> Bool:
        return self.authenticated

    def effective_principals(self) -> List[String]:
        return self.principals.copy()

    def has_principal(self, principal: String) -> Bool:
        return _str_list_contains(self.principals, principal)

    def has_role(self, role: String) -> Bool:
        return _str_list_contains(self.roles, role)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.authenticated == other.authenticated
            and _opt_str_eq(self.userid, other.userid)
            and _str_list_eq(self.principals, other.principals)
            and _str_list_eq(self.roles, other.roles)
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write("MerIdentity(authenticated=", self.authenticated)
        if case .some(ref uid) = self.userid:
            writer.write(", userid=", uid)
        writer.write(
            ", roles=",
            len(self.roles),
            ", principals=",
            len(self.principals),
            ")",
        )

    def write_repr_to(self, mut writer: Some[Writer]):
        self.write_to(writer)


# ---------------------------------------------------------------------------
# 3. Pyramid 2.0 Security Policy Trait (`MerSecurityPolicy`)
# ---------------------------------------------------------------------------


trait MerSecurityPolicy(Deinitable, Movable):
    """Pyramid 2.0 `ISecurityPolicy` contract for `@mpkgs/mer`.

    Implementors bind their environment type via associated `comptime Env: HasMemory & Deinitable`
    and evaluate identity projection, ACL authorization, and credential remember/forget cookies.
    """

    comptime Env: HasMemory & Deinitable

    def identity(self, req: MerRequest[Self.Env]) -> MerIdentity:
        ...

    def authenticated_userid(
        self, req: MerRequest[Self.Env]
    ) -> Optional[String]:
        ...

    def permits(
        self,
        req: MerRequest[Self.Env],
        acl_lineage: List[List[MerAclAce]],
        permission: String,
    ) -> MerPermissionResult:
        ...

    def remember(self, mut resp: MerResponse, userid: String):
        ...

    def forget(self, mut resp: MerResponse):
        ...


trait MerCallableSecurityPolicy:
    """Zero-vtable `comptime` trait for effectful security policies invoked automatically
    by `dispatch_compiled_main` / `dispatch_configured_main`.
    """

    comptime Env: HasMemory & Deinitable

    @staticmethod
    def check_permission[
        E: Movable & Deinitable
    ](
        mut req: MerRequest[Self.Env],
        permission: String,
    ) -> Effect[
        MerPermissionResult, MerError[E], Self.Env
    ]:
        ...


# ---------------------------------------------------------------------------
# 4. Built-In Baseline Policies (`AllowAllSecurityPolicy`, `DenyAllSecurityPolicy`)
# ---------------------------------------------------------------------------


struct AllowAllSecurityPolicy[R: HasMemory & Deinitable](
    Copyable,
    Defaultable,
    ImplicitlyCopyable,
    MerSecurityPolicy,
    Movable,
    UnsafeAuditedCapture,
):
    """Permissive security policy permitting every permission check (useful for open apps/tests).
    """

    comptime Env = Self.R

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.R]()

    def __init__(out self):
        pass

    def identity(self, req: MerRequest[Self.Env]) -> MerIdentity:
        if case .some(ref uid) = req.principal_id:
            if uid.byte_length() > 0:
                return MerIdentity.authenticated_user(uid)
        return MerIdentity.anonymous()

    def authenticated_userid(
        self, req: MerRequest[Self.Env]
    ) -> Optional[String]:
        if case .some(ref uid) = req.principal_id:
            if uid.byte_length() > 0:
                return uid.copy()
        return None

    def permits(
        self,
        req: MerRequest[Self.Env],
        acl_lineage: List[List[MerAclAce]],
        permission: String,
    ) -> MerPermissionResult:
        _ = acl_lineage
        return MerPermissionResult.Allowed(
            String("AllowAllSecurityPolicy: permitted permission '")
            + permission
            + String("'")
        )

    def remember(self, mut resp: MerResponse, userid: String):
        _ = userid

    def forget(self, mut resp: MerResponse):
        pass


struct DenyAllSecurityPolicy[R: HasMemory & Deinitable](
    Copyable,
    Defaultable,
    ImplicitlyCopyable,
    MerSecurityPolicy,
    Movable,
    UnsafeAuditedCapture,
):
    """Fail-closed security policy rejecting every authentication and permission check.
    """

    comptime Env = Self.R

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.R]()

    def __init__(out self):
        pass

    def identity(self, req: MerRequest[Self.Env]) -> MerIdentity:
        return MerIdentity.anonymous()

    def authenticated_userid(
        self, req: MerRequest[Self.Env]
    ) -> Optional[String]:
        return None

    def permits(
        self,
        req: MerRequest[Self.Env],
        acl_lineage: List[List[MerAclAce]],
        permission: String,
    ) -> MerPermissionResult:
        _ = acl_lineage
        return MerPermissionResult.Denied(
            String("DenyAllSecurityPolicy: denied permission '")
            + permission
            + String("'")
        )

    def remember(self, mut resp: MerResponse, userid: String):
        _ = userid

    def forget(self, mut resp: MerResponse):
        pass
