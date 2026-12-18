"""Pyramid `testing.DummySecurityPolicy` stand-ins for `@mpkgs/mer`
(`mer.testing.dummy_security`).

Provides:
- `DummyAclSecurityPolicy[E, R]`: zero-sized effectful Pyramid 2.0 `MerSecurityPolicy`
  suitable for `Configurator.set_security_policy[...]`, reading `req.identity()`, evaluating
  ACL lineages via `ACLHelper.permits`, and returning observable `X-Dummy-Remember` /
  `X-Dummy-Forget` headers in `MerAuthHeaders`.
- `DummySecurityPolicy`: stateful configurable Pyramid-style test helper (`permissive_policy`,
  `restrictive_policy`, `acl_policy`) for direct zero-socket authorization unit tests.
"""

from effect import Effect, HasMemory
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from ..config import HasMerRequest, NO_PERMISSION_REQUIRED, env_succeed
from ..http import MerError, MerHeader, MerRequest, MerResponse
from ..security import (
    ACLHelper,
    Everyone,
    MerAclAce,
    MerAuthHeaders,
    MerIdentity,
    MerPermissionResult,
    MerSecurityPolicy,
)
from ..traversal import TraversalResult
from .dummy_request import DummyTestEnv
from .dummy_resource import DummyResource


# Canonical observable test headers stamped by dummy security policies.
comptime DUMMY_REMEMBER_HEADER: StaticString = StaticString("X-Dummy-Remember")
comptime DUMMY_FORGET_HEADER: StaticString = StaticString("X-Dummy-Forget")
comptime DUMMY_FORGET_VALUE: StaticString = StaticString("true")


# ---------------------------------------------------------------------------
# Internal Helpers (In-Place Header Stamping & String-List Deduplication)
# ---------------------------------------------------------------------------


def _opt_str_copy(src: Optional[String]) -> Optional[String]:
    var out: Optional[String] = None
    if case .some(ref val) = src:
        out = val.copy()
    return out^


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


def _set_response_header_in_place(
    mut resp: MerResponse, name: String, value: String
):
    """Replace any header(s) matching `name` (case-insensitive) in place on `mut resp`.
    """
    var kept = List[MerHeader]()
    for i in range(len(resp.headers)):
        if not resp.headers[i].name_equals_str(name):
            kept.append(resp.headers[i].copy())
    kept.append(MerHeader(name, value))
    resp.headers = kept^


# ---------------------------------------------------------------------------
# 1. Effectful Pyramid 2.0 `DummyAclSecurityPolicy[E, R]` (`MerSecurityPolicy`)
# ---------------------------------------------------------------------------


struct DummyAclSecurityPolicy[
    E: Movable & Deinitable = NoneType,
    R: HasMerRequest & Deinitable = DummyTestEnv,
](
    Copyable,
    Defaultable,
    ImplicitlyCopyable,
    MerSecurityPolicy,
    Movable,
    UnsafeAuditedCapture,
):
    """Effectful zero-socket `MerSecurityPolicy` conforming to Pyramid 2.0 for
    `Configurator.set_security_policy[DummyAclSecurityPolicy[...]]()`.
    """

    comptime Err = Self.E
    comptime Env = Self.R
    comptime RememberCredential = String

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
                env,
                MerPermissionResult.Allowed(String("NO_PERMISSION_REQUIRED")),
            )
        var ident = (
            env.mer_request().identity() if env.has_request_state() else MerIdentity.anonymous()
        )
        var res = ACLHelper.permits(acl_lineage, ident.principals, permission)
        return env_succeed[MerPermissionResult, Self.Err, Self.Env](env, res^)

    @staticmethod
    def remember(
        mut env: Self.Env, var credential: String
    ) -> Effect[MerAuthHeaders, MerError[Self.Err], Self.Env]:
        var hdrs = MerAuthHeaders()
        hdrs.add_set_cookie(
            String(DUMMY_REMEMBER_HEADER) + String("=") + credential
        )
        return env_succeed[MerAuthHeaders, Self.Err, Self.Env](env, hdrs^)

    @staticmethod
    def forget(
        mut env: Self.Env,
    ) -> Effect[MerAuthHeaders, MerError[Self.Err], Self.Env]:
        var hdrs = MerAuthHeaders()
        hdrs.add_set_cookie(
            String(DUMMY_FORGET_HEADER)
            + String("=")
            + String(DUMMY_FORGET_VALUE)
        )
        return env_succeed[MerAuthHeaders, Self.Err, Self.Env](env, hdrs^)


# ---------------------------------------------------------------------------
# 2. Stateful Pyramid Test Helper (`DummySecurityPolicy`)
# ---------------------------------------------------------------------------


struct DummySecurityPolicy(Copyable, Movable, UnsafeAuditedCapture):
    """Configurable Pyramid-style security policy helper for pure-Mojo unit tests.
    """

    var userid: Optional[String]
    var principals: List[String]
    var roles: List[String]
    var permissive: Bool
    var use_acl: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        var userid: Optional[String] = None,
        var principals: List[String] = List[String](),
        var roles: List[String] = List[String](),
        permissive: Bool = True,
        use_acl: Bool = False,
    ):
        self.userid = userid^
        self.principals = principals^
        self.roles = roles^
        self.permissive = permissive
        self.use_acl = use_acl

    def __init__(out self, *, copy: Self):
        self.userid = _opt_str_copy(copy.userid)
        self.principals = copy.principals.copy()
        self.roles = copy.roles.copy()
        self.permissive = copy.permissive
        self.use_acl = copy.use_acl

    # -----------------------------------------------------------------------
    # Convenience Mode Constructors
    # -----------------------------------------------------------------------

    @staticmethod
    def permissive_policy(
        var userid: Optional[String] = None,
        var principals: List[String] = List[String](),
        var roles: List[String] = List[String](),
    ) -> Self:
        return Self(
            userid=userid^,
            principals=principals^,
            roles=roles^,
            permissive=True,
            use_acl=False,
        )

    @staticmethod
    def restrictive_policy(
        var userid: Optional[String] = None,
        var principals: List[String] = List[String](),
        var roles: List[String] = List[String](),
    ) -> Self:
        return Self(
            userid=userid^,
            principals=principals^,
            roles=roles^,
            permissive=False,
            use_acl=False,
        )

    @staticmethod
    def acl_policy(
        var userid: Optional[String] = None,
        var principals: List[String] = List[String](),
        var roles: List[String] = List[String](),
    ) -> Self:
        return Self(
            userid=userid^,
            principals=principals^,
            roles=roles^,
            permissive=False,
            use_acl=True,
        )

    # -----------------------------------------------------------------------
    # Fluent Builders (`var self -> Self`)
    # -----------------------------------------------------------------------

    def with_userid(var self, userid: String) -> Self:
        if userid.byte_length() > 0:
            self.userid = userid.copy()
        else:
            self.userid = None
        return self^

    def anonymous(var self) -> Self:
        self.userid = None
        return self^

    def with_principal(var self, principal: String) -> Self:
        _str_list_append_unique(self.principals, principal)
        return self^

    def with_role(var self, role: String) -> Self:
        _str_list_append_unique(self.roles, role)
        return self^

    def with_permissive(var self, permissive: Bool) -> Self:
        self.permissive = permissive
        return self^

    def with_use_acl(var self, use_acl: Bool) -> Self:
        self.use_acl = use_acl
        return self^

    # -----------------------------------------------------------------------
    # Stateful Evaluation & Response Header Helpers
    # -----------------------------------------------------------------------

    def identity(self, req: MerRequest) -> MerIdentity:
        _ = req.is_live()
        if case .some(ref uid) = self.userid:
            if uid.byte_length() > 0:
                return MerIdentity.authenticated_user(
                    uid,
                    roles=self.roles.copy(),
                    extra_principals=self.principals.copy(),
                )
        var effective = List[String]()
        effective.append(String(Everyone))
        for i in range(len(self.principals)):
            _str_list_append_unique(effective, self.principals[i])
        return MerIdentity(
            userid=None,
            principals=effective^,
            roles=self.roles.copy(),
            authenticated=False,
        )

    def authenticated_userid(self, req: MerRequest) -> Optional[String]:
        _ = req.is_live()
        if case .some(ref uid) = self.userid:
            if uid.byte_length() > 0:
                return uid.copy()
        return None

    def permits(
        self,
        req: MerRequest,
        acl_lineage: List[List[MerAclAce]],
        permission: String,
    ) -> MerPermissionResult:
        if self.use_acl:
            var ident = self.identity(req)
            return ACLHelper.permits(acl_lineage, ident.principals, permission)
        if self.permissive:
            return MerPermissionResult.Allowed(
                String("DummySecurityPolicy: permissive allowed '")
                + permission
                + String("'")
            )
        return MerPermissionResult.Denied(
            String("DummySecurityPolicy: restrictive denied '")
            + permission
            + String("'")
        )

    def remember(self, mut resp: MerResponse, userid: String):
        _set_response_header_in_place(
            resp, String(DUMMY_REMEMBER_HEADER), userid
        )

    def forget(self, mut resp: MerResponse):
        _set_response_header_in_place(
            resp, String(DUMMY_FORGET_HEADER), String(DUMMY_FORGET_VALUE)
        )

    # -----------------------------------------------------------------------
    # Traversal & Resource Convenience Helpers
    # -----------------------------------------------------------------------

    def permits_traversal[
        Res: Movable & Deinitable
    ](
        self,
        req: MerRequest,
        traversal: TraversalResult[Res],
        permission: String,
    ) -> MerPermissionResult:
        return self.permits(
            req, traversal.acl_lineage_child_to_root(), permission
        )

    def permits_resource(
        self,
        req: MerRequest,
        resource: DummyResource,
        permission: String,
    ) -> MerPermissionResult:
        var single = List[List[MerAclAce]]()
        single.append(resource.resource_acl())
        return self.permits(req, single, permission)
