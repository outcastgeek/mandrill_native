"""Zero-cycle Pyramid ACL action discriminants, principal/permission sentinels, and
owned/static Access Control Entries (`MerStaticAclAce`, `DENY_ALL`, `MerAclAce`) for
`@mpkgs/mer` (`mer.acl`).

Leaf module with zero imports from `mer.http`, `mer.traversal`, `mer.security`, or
`mer.views` so `MerRequest`, `mer.traversal.resource`, and `mer.security.acl` can all
share the exact canonical ACL types without circular dependencies.
"""

from effect.core.capture import UnsafeAuditedCapture
from .config.actions import static_str_eq


# ---------------------------------------------------------------------------
# 1. Pyramid ACL Actions, Principals & Permission Sentinels
# ---------------------------------------------------------------------------

# Pyramid `pyramid.authorization` action discriminants (`Allow` / `Deny`).
comptime AclAction = Int
comptime ACL_DENY: AclAction = 0
comptime ACL_ALLOW: AclAction = 1

# Idiomatic Pyramid aliases matching `pyramid.authorization.{Allow, Deny}`.
comptime Deny: AclAction = ACL_DENY
comptime Allow: AclAction = ACL_ALLOW

# Authoritative Pyramid principal & wildcard-permission sentinel strings.
comptime Everyone: StaticString = StaticString("system.Everyone")
comptime Authenticated: StaticString = StaticString("system.Authenticated")
comptime ALL_PERMISSIONS: StaticString = StaticString("__all_permissions__")


# ---------------------------------------------------------------------------
# 2. Compile-Time Static ACE (`MerStaticAclAce` / `DENY_ALL`) & Owned `MerAclAce`
# ---------------------------------------------------------------------------


@fieldwise_init
struct MerStaticAclAce(
    Copyable,
    Equatable,
    ImplicitlyCopyable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """Zero-allocation compile-time ACL entry convertible implicitly to `MerAclAce`.
    """

    var action: AclAction
    var principal: StaticString
    var permission: StaticString

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def to_ace(self) -> MerAclAce:
        return MerAclAce(
            self.action, String(self.principal), String(self.permission)
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.action == other.action
            and static_str_eq(self.principal, other.principal)
            and static_str_eq(self.permission, other.permission)
        )

    def write_to(self, mut writer: Some[Writer]):
        var action_label = StaticString(
            "Allow"
        ) if self.action == ACL_ALLOW else StaticString("Deny")
        writer.write(
            "(",
            action_label,
            ", ",
            self.principal,
            ", ",
            self.permission,
            ")",
        )

    def write_repr_to(self, mut writer: Some[Writer]):
        writer.write("MerStaticAclAce")
        self.write_to(writer)


# Exact Pyramid `DENY_ALL = (Deny, Everyone, ALL_PERMISSIONS)` sentinel.
comptime DENY_ALL = MerStaticAclAce(ACL_DENY, Everyone, ALL_PERMISSIONS)


struct MerAclAce(Copyable, Equatable, Movable, UnsafeAuditedCapture, Writable):
    """Owned Pyramid Access Control Entry `(action, principal, permission)`.

    Supports `ACL_ALLOW`/`ACL_DENY`, `Everyone`, `Authenticated`, `ALL_PERMISSIONS`,
    and implicit conversion from `DENY_ALL` / `MerStaticAclAce`.
    """

    var action: AclAction
    var principal: String
    var permission: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        action: AclAction,
        principal: String,
        permission: String,
    ):
        self.action = action
        self.principal = principal.copy()
        self.permission = permission.copy()

    @implicit
    def __init__(out self, static_ace: MerStaticAclAce):
        self.action = static_ace.action
        self.principal = String(static_ace.principal)
        self.permission = String(static_ace.permission)

    def __init__(out self, *, copy: Self):
        self.action = copy.action
        self.principal = copy.principal.copy()
        self.permission = copy.permission.copy()

    @staticmethod
    def allow(principal: String, permission: String) -> Self:
        return Self(ACL_ALLOW, principal, permission)

    @staticmethod
    def deny(principal: String, permission: String) -> Self:
        return Self(ACL_DENY, principal, permission)

    @staticmethod
    def allow_static(principal: StaticString, permission: StaticString) -> Self:
        return Self(ACL_ALLOW, String(principal), String(permission))

    @staticmethod
    def deny_static(principal: StaticString, permission: StaticString) -> Self:
        return Self(ACL_DENY, String(principal), String(permission))

    @staticmethod
    def allow_all(principal: String) -> Self:
        """Grant `ALL_PERMISSIONS` to `principal`."""
        return Self(ACL_ALLOW, principal, String(ALL_PERMISSIONS))

    @staticmethod
    def deny_all() -> Self:
        """Construct Pyramid's `DENY_ALL = (Deny, Everyone, ALL_PERMISSIONS)` ACE.
        """
        return Self(ACL_DENY, String(Everyone), String(ALL_PERMISSIONS))

    def is_allow(self) -> Bool:
        return self.action == ACL_ALLOW

    def is_deny(self) -> Bool:
        return self.action == ACL_DENY

    def is_valid_action(self) -> Bool:
        return self.action == ACL_ALLOW or self.action == ACL_DENY

    def matches_permission(self, permission: String) -> Bool:
        """Return True iff this ACE covers `permission` (exact match or `ALL_PERMISSIONS`).
        """
        return (
            self.permission == String(ALL_PERMISSIONS)
            or self.permission == permission
        )

    def is_deny_all(self) -> Bool:
        return (
            self.action == ACL_DENY
            and self.principal == String(Everyone)
            and self.permission == String(ALL_PERMISSIONS)
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.action == other.action
            and self.principal == other.principal
            and self.permission == other.permission
        )

    def write_to(self, mut writer: Some[Writer]):
        var action_label = StaticString(
            "Allow"
        ) if self.action == ACL_ALLOW else StaticString("Deny")
        writer.write(
            "(",
            action_label,
            ", ",
            self.principal,
            ", ",
            self.permission,
            ")",
        )

    def write_repr_to(self, mut writer: Some[Writer]):
        writer.write("MerAclAce")
        self.write_to(writer)
