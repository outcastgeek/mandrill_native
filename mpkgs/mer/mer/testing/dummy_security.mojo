"""Pyramid `testing.DummySecurityPolicy` stand-in (`DummySecurityPolicy[R]`) for `@mpkgs/mer`
(`mer.testing.dummy_security`).

Mirrors `pyramid.testing.DummySecurityPolicy` over `MerSecurityPolicy`:
- Configurable `userid: Optional[String]`, `principals: List[String]`, `roles: List[String]`,
  `permissive: Bool`, and `use_acl: Bool`.
- When `use_acl == True`, delegates authorization directly to `ACLHelper.permits` across
  child-to-root resource ACL lineages using the policy's effective principals.
- When `use_acl == False`, returns `MerPermissionResult.Allowed(...)` or
  `MerPermissionResult.Denied(...)` strictly according to `permissive`.
- `remember(mut resp, userid)` and `forget(mut resp)` stamp observable `X-Dummy-Remember`
  and `X-Dummy-Forget` headers directly on `MerResponse` for zero-socket test assertions.
"""

from effect import HasMemory
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from ..http import MerHeader, MerRequest, MerResponse
from ..security import (
    ACLHelper,
    Everyone,
    MerAclAce,
    MerIdentity,
    MerPermissionResult,
    MerSecurityPolicy,
)
from ..traversal import TraversalResult
from .dummy_request import DummyTestEnv
from .dummy_resource import DummyResource


# Canonical observable test headers stamped by `DummySecurityPolicy.{remember, forget}`.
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
# Pyramid `DummySecurityPolicy[R]`
# ---------------------------------------------------------------------------


struct DummySecurityPolicy[R: HasMemory & Deinitable = DummyTestEnv](
    Copyable, MerSecurityPolicy, Movable, UnsafeAuditedCapture
):
    """Configurable Pyramid 2.0 `MerSecurityPolicy` stand-in for pure-Mojo unit tests.
    """

    comptime Env = Self.R

    var userid: Optional[String]
    var principals: List[String]
    var roles: List[String]
    var permissive: Bool
    var use_acl: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.R]()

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
        """Create a permissive policy (`permissive=True, use_acl=False`) allowing all permissions.
        """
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
        """Create a restrictive policy (`permissive=False, use_acl=False`) denying all permissions.
        """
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
        """Create an ACL-enforcing policy (`use_acl=True`) delegating to `ACLHelper.permits`.
        """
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
    # `MerSecurityPolicy` Trait Implementation
    # -----------------------------------------------------------------------

    def identity(self, req: MerRequest[Self.Env]) -> MerIdentity:
        """Return the configured `MerIdentity` (`Everyone`, plus `Authenticated`, `userid`,
        `role:<r>`, and any extra configured `principals` when authenticated).
        """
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

    def authenticated_userid(
        self, req: MerRequest[Self.Env]
    ) -> Optional[String]:
        """Return the configured `userid` if non-empty, or `None` for anonymous users.
        """
        _ = req.is_live()
        if case .some(ref uid) = self.userid:
            if uid.byte_length() > 0:
                return uid.copy()
        return None

    def permits(
        self,
        req: MerRequest[Self.Env],
        acl_lineage: List[List[MerAclAce]],
        permission: String,
    ) -> MerPermissionResult:
        """Evaluate `permission`: delegates to `ACLHelper.permits` when `use_acl=True`,
        otherwise returns `Allowed`/`Denied` directly according to `permissive`.
        """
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
        """Stamp observable `X-Dummy-Remember: <userid>` header onto `resp` for assertions.
        """
        _set_response_header_in_place(
            resp, String(DUMMY_REMEMBER_HEADER), userid
        )

    def forget(self, mut resp: MerResponse):
        """Stamp observable `X-Dummy-Forget: true` header onto `resp` for assertions.
        """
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
        req: MerRequest[Self.Env],
        traversal: TraversalResult[Res],
        permission: String,
    ) -> MerPermissionResult:
        """Evaluate `self.permits` directly over `traversal.acl_lineage_child_to_root()`.
        """
        return self.permits(
            req, traversal.acl_lineage_child_to_root(), permission
        )

    def permits_resource(
        self,
        req: MerRequest[Self.Env],
        resource: DummyResource,
        permission: String,
    ) -> MerPermissionResult:
        """Evaluate `self.permits` against a single `DummyResource`'s local ACL.
        """
        var single = List[List[MerAclAce]]()
        single.append(resource.resource_acl())
        return self.permits(req, single, permission)
