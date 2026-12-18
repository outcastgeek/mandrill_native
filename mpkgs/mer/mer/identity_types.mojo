"""Zero-cycle Pyramid 2.0 identity & permission value types (`MerPermissionResult`, `MerIdentity`,
`project_scope_grant_to_identity`, `format_uuid16_rfc4122`, `mer_acl_permits`,
`mer_evaluate_identity_permission`) for `@mpkgs/mer` (`mer.identity_types`).

Leaf module shared by `mer.http.request`, `mer.security.policy`, `mer.security.acl`, and
`mer.security.identity_adapter` with zero circular imports and zero ambient state.
"""

from std.collections.string import StringSpan
from effect.core.capture import UnsafeAuditedCapture
from effect_server_identity import ScopeIdentityGrant, Uuid16
from .acl import (
    ACL_ALLOW,
    ACL_DENY,
    Authenticated,
    Everyone,
    MerAclAce,
)
from .config.actions import NO_PERMISSION_REQUIRED, static_str_eq


# Canonical principal prefix for role-derived principals (`role:<name>`).
comptime ROLE_PRINCIPAL_PREFIX: StaticString = StaticString("role:")
comptime _ASCII_COMMA = UInt8(44)
comptime _HEX_DIGITS: StaticString = StaticString("0123456789abcdef")


# ---------------------------------------------------------------------------
# 1. Deterministic String-List & CSV Helpers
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


def format_uuid16_rfc4122(uid: Uuid16) -> String:
    """Format a 16-byte `Uuid16` as canonical lowercase RFC 4122 `8-4-4-4-12` text."""
    var hex_bytes = _HEX_DIGITS.as_bytes()
    var out = List[UInt8](capacity=36)
    for i in range(16):
        if i == 4 or i == 6 or i == 8 or i == 10:
            out.append(UInt8(ord("-")))
        var b = uid.bytes[i]
        out.append(hex_bytes[Int((b >> UInt8(4)) & UInt8(0x0F))])
        out.append(hex_bytes[Int(b & UInt8(0x0F))])
    return String(StringSpan(unsafe_from_utf8=Span(out)))


def split_csv_tokens(csv: String) -> List[String]:
    """Split a comma-separated claim string into trimmed non-empty UTF-8 tokens."""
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


# ---------------------------------------------------------------------------
# 2. Permission Decision Result (`MerPermissionResult`: `Allowed` / `Denied`)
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
# 3. Projected Request Identity (`MerIdentity`)
# ---------------------------------------------------------------------------


struct MerIdentity(
    Copyable, Equatable, Movable, UnsafeAuditedCapture, Writable
):
    """Typed Pyramid 2.0 request identity carrying `userid`, `user_id` (UUID),
    effective `principals`, assigned `roles`, aggregated user + role `permissions`,
    and `authenticated` status.
    """

    var userid: Optional[String]
    var user_id: Uuid16
    var principals: List[String]
    var roles: List[String]
    var permissions: List[String]
    var authenticated: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        Uuid16.audit_capture()

    def __init__(
        out self,
        var userid: Optional[String] = None,
        var principals: List[String] = List[String](),
        var roles: List[String] = List[String](),
        authenticated: Bool = False,
        var permissions: List[String] = List[String](),
        user_id: Uuid16 = Uuid16.nil(),
    ):
        self.userid = userid^
        self.user_id = user_id.copy()
        self.principals = principals^
        self.roles = roles^
        self.permissions = permissions^
        self.authenticated = authenticated

    def __init__(out self, *, copy: Self):
        self.userid = _opt_str_copy(copy.userid)
        self.user_id = copy.user_id.copy()
        self.principals = copy.principals.copy()
        self.roles = copy.roles.copy()
        self.permissions = copy.permissions.copy()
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
            permissions=List[String](),
            user_id=Uuid16.nil(),
        )

    @staticmethod
    def authenticated_user(
        userid: String,
        var roles: List[String] = List[String](),
        var extra_principals: List[String] = List[String](),
        var permissions: List[String] = List[String](),
        user_id: Uuid16 = Uuid16.nil(),
    ) -> Self:
        """Build an authenticated identity carrying `[Everyone, Authenticated, userid, role:<r>, ...]`
        plus projected permission claims from both user_claims and `effect_identity_role_claims`.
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

        var clean_perms = List[String]()
        for i in range(len(permissions)):
            ref perm = permissions[i]
            if perm.byte_length() > 0:
                _str_list_append_unique(clean_perms, perm)

        for i in range(len(extra_principals)):
            _str_list_append_unique(principals, extra_principals[i])

        return Self(
            userid=uid^,
            principals=principals^,
            roles=clean_roles^,
            authenticated=True,
            permissions=clean_perms^,
            user_id=user_id,
        )

    def is_authenticated(self) -> Bool:
        return self.authenticated

    def effective_principals(self) -> List[String]:
        return self.principals.copy()

    def has_principal(self, principal: String) -> Bool:
        return _str_list_contains(self.principals, principal)

    def has_role(self, role: String) -> Bool:
        return _str_list_contains(self.roles, role)

    def has_permission(self, permission: String) -> Bool:
        return _str_list_contains(self.permissions, permission)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.authenticated == other.authenticated
            and self.user_id == other.user_id
            and _opt_str_eq(self.userid, other.userid)
            and _str_list_eq(self.principals, other.principals)
            and _str_list_eq(self.roles, other.roles)
            and _str_list_eq(self.permissions, other.permissions)
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write("MerIdentity(authenticated=", self.authenticated)
        if case .some(ref uid) = self.userid:
            writer.write(", userid=", uid)
        writer.write(
            ", roles=",
            len(self.roles),
            ", permissions=",
            len(self.permissions),
            ", principals=",
            len(self.principals),
            ")",
        )

    def write_repr_to(self, mut writer: Some[Writer]):
        self.write_to(writer)


# ---------------------------------------------------------------------------
# 4. Canonical Projection & Two-Mode Fail-Closed Evaluation
# ---------------------------------------------------------------------------


def project_scope_grant_to_identity(grant: ScopeIdentityGrant) -> MerIdentity:
    """Project an unforgeable `effect_server_identity.ScopeIdentityGrant` into `MerIdentity`.

    Projects `user_id`, `username`, `roles_csv`, and aggregated user + role permission claims
    (`permissions_csv`, populated by `BackendRoleClaimsSource` + `DefaultUserClaimsPrincipalFactoryWithRoles`).
    """
    if not grant.authenticated:
        return MerIdentity.anonymous()

    var userid = grant.username.copy()
    if userid.byte_length() == 0 and not grant.user_id.is_nil():
        userid = format_uuid16_rfc4122(grant.user_id)

    var roles = split_csv_tokens(grant.roles_csv)
    var perms = split_csv_tokens(grant.permissions_csv)
    return MerIdentity.authenticated_user(
        userid,
        roles=roles^,
        permissions=perms^,
        user_id=grant.user_id,
    )


def mer_acl_permits(
    acl_lineage_child_to_root: List[List[MerAclAce]],
    principals: List[String],
    permission: String,
) -> MerPermissionResult:
    """Exact Pyramid child-to-root ACL lineage authorization (always fail-closed)."""
    var flat_ace_index = 0
    var lineage_len = len(acl_lineage_child_to_root)

    for level in range(lineage_len):
        ref acl = acl_lineage_child_to_root[level]
        var ace_count = len(acl)
        for j in range(ace_count):
            ref ace = acl[j]
            if _str_list_contains(
                principals, ace.principal
            ) and ace.matches_permission(permission):
                if ace.action == ACL_ALLOW:
                    return MerPermissionResult.Allowed(
                        String("ACLAllowed: permission '")
                        + permission
                        + String("' matched principal '")
                        + ace.principal
                        + String("' at level ")
                        + String(level)
                        + String(", ace ")
                        + String(j),
                        matched_ace_index=flat_ace_index,
                    )
                return MerPermissionResult.Denied(
                    String("ACLDenied: permission '")
                    + permission
                    + String("' denied for principal '")
                    + ace.principal
                    + String("' at level ")
                    + String(level)
                    + String(", ace ")
                    + String(j),
                    matched_ace_index=flat_ace_index,
                )
            flat_ace_index += 1

    return MerPermissionResult.Denied(
        String("ACLDenied: no matching ACE"), matched_ace_index=-1
    )


def mer_evaluate_identity_permission(
    ident: MerIdentity,
    acl_lineage: List[List[MerAclAce]],
    permission: String,
) -> MerPermissionResult:
    """Two-mode fail-closed Pyramid authorization over `MerIdentity`:
    - `NO_PERMISSION_REQUIRED` -> immediately `Allowed`.
    - When `len(acl_lineage) > 0` (Traversal `__acl__` lineage or per-route `factory=`):
      evaluates `mer_acl_permits(acl_lineage, ident.principals, permission)`.
    - When `len(acl_lineage) == 0` (URL-dispatch RBAC/CBAC):
      - `Everyone` -> `Allowed`
      - Requires `ident.authenticated == True`
      - `Authenticated` or `"authenticated"` -> `Allowed`
      - `"role:<name>"` -> `Allowed` iff `ident.has_role(<name>)`
      - Any other permission string -> `Allowed` iff `ident.has_permission(permission)`
        (matching user_claims + `effect_identity_role_claims`).
      - Otherwise -> fail-closed `Denied`.
    """
    if permission == String(NO_PERMISSION_REQUIRED):
        return MerPermissionResult.Allowed(
            String("NO_PERMISSION_REQUIRED")
        )

    if len(acl_lineage) > 0:
        return mer_acl_permits(acl_lineage, ident.principals, permission)

    if permission == String(Everyone):
        return MerPermissionResult.Allowed(String("Principal system.Everyone"))

    if not ident.authenticated:
        return MerPermissionResult.Denied(
            String("Denied: unauthenticated request for permission '")
            + permission
            + String("'")
        )

    if permission == String(Authenticated) or permission == String(
        "authenticated"
    ):
        return MerPermissionResult.Allowed(
            String("Allowed: authenticated user")
        )

    var prefix_len = len(ROLE_PRINCIPAL_PREFIX.as_bytes())
    if _starts_with_static(permission, ROLE_PRINCIPAL_PREFIX):
        var pb = permission.as_bytes()
        if len(pb) > prefix_len:
            var role_name = String(
                StringSpan(unsafe_from_utf8=pb[prefix_len : len(pb)])
            )
            if ident.has_role(role_name):
                return MerPermissionResult.Allowed(
                    String("Allowed: matched role '") + role_name + String("'")
                )
        return MerPermissionResult.Denied(
            String("Denied: missing role '") + permission + String("'")
        )

    if ident.has_permission(permission):
        return MerPermissionResult.Allowed(
            String("Allowed: matched permission claim '")
            + permission
            + String("'")
        )

    return MerPermissionResult.Denied(
        String("Denied: missing permission claim '") + permission + String("'")
    )
