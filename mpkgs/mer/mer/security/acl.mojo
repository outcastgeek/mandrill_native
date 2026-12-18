"""Exact Pyramid `ACLHelper` lineage authorization engine for `@mpkgs/mer` (`mer.security.acl`).

Mirrors `pyramid.authorization.ACLHelper` 1-for-1:
- `permits(acl_lineage_child_to_root, principals, permission)` walks ACLs strictly from
  child (`index 0`) up to root (`index len - 1`); the first matching ACE immediately decides
  `Allowed` or `Denied`. Exhausting the lineage fails closed.
- `principals_allowed_by_permission(acl_lineage_child_to_root, permission)` walks from
  root down to child, accumulating allowed principals, revoking denied principals, and
  clearing inherited allows whenever `(Deny, Everyone, ...)` matches `permission`.
"""

from effect.core.capture import UnsafeAuditedCapture
from ..identity_types import (
    MerPermissionResult,
    _str_list_append_unique,
    _str_list_contains,
    mer_acl_permits,
)
from ..traversal import (
    ACL_ALLOW,
    ACL_DENY,
    ALL_PERMISSIONS,
    AclAction,
    Allow,
    Authenticated,
    DENY_ALL,
    Deny,
    Everyone,
    MerAclAce,
    MerResourceRecord,
    MerStaticAclAce,
)


def _str_list_remove(mut items: List[String], target: String):
    var kept = List[String]()
    for i in range(len(items)):
        if items[i] != target:
            kept.append(items[i].copy())
    items = kept^


struct ACLHelper(Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture):
    """Exact Pyramid `ACLHelper` over child-to-root resource ACL lineages."""

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        pass

    @staticmethod
    def permits(
        acl_lineage_child_to_root: List[List[MerAclAce]],
        principals: List[String],
        permission: String,
    ) -> MerPermissionResult:
        """Evaluate Pyramid child-to-root ACL lineage authorization for `principals` and `permission`."""
        return mer_acl_permits(
            acl_lineage_child_to_root, principals, permission
        )

    @staticmethod
    def permits_record(
        record: MerResourceRecord,
        principals: List[String],
        permission: String,
    ) -> MerPermissionResult:
        """Evaluate `ACLHelper.permits` directly against a `MerResourceRecord`'s child-to-root ACLs.
        """
        return Self.permits(
            record.acl_lineage_child_to_root(), principals, permission
        )

    @staticmethod
    def principals_allowed_by_permission(
        acl_lineage_child_to_root: List[List[MerAclAce]],
        permission: String,
    ) -> List[String]:
        """Compute principals explicitly granted `permission` across `acl_lineage_child_to_root`.

        Mirrors `pyramid.authorization.ACLHelper.principals_allowed_by_permission` exactly:
        walks from root (`len - 1`) down to child (`0`), adding allowed principals not yet
        denied in the same ACL, removing explicitly denied principals, and clearing all
        previously accumulated principals on `(Deny, Everyone, ...)` matching `permission`.
        """
        var allowed = List[String]()
        var lineage_len = len(acl_lineage_child_to_root)
        var everyone_str = String(Everyone)

        for step in range(lineage_len):
            var level = lineage_len - 1 - step
            ref acl = acl_lineage_child_to_root[level]
            var allowed_here = List[String]()
            var denied_here = List[String]()

            for j in range(len(acl)):
                ref ace = acl[j]
                if not ace.matches_permission(permission):
                    continue
                if ace.action == ACL_ALLOW:
                    if not _str_list_contains(denied_here, ace.principal):
                        _str_list_append_unique(allowed_here, ace.principal)
                elif ace.action == ACL_DENY:
                    _str_list_append_unique(denied_here, ace.principal)
                    if ace.principal == everyone_str:
                        allowed = List[String]()
                        break
                    _str_list_remove(allowed, ace.principal)

            for k in range(len(allowed_here)):
                _str_list_append_unique(allowed, allowed_here[k])

        return allowed^

    @staticmethod
    def principals_allowed_by_permission_record(
        record: MerResourceRecord,
        permission: String,
    ) -> List[String]:
        """Compute principals allowed `permission` directly from a `MerResourceRecord`."""
        return Self.principals_allowed_by_permission(
            record.acl_lineage_child_to_root(), permission
        )


def principals_allowed_by_permission(
    acl_lineage_child_to_root: List[List[MerAclAce]],
    permission: String,
) -> List[String]:
    """Top-level Pyramid `principals_allowed_by_permission` helper."""
    return ACLHelper.principals_allowed_by_permission(
        acl_lineage_child_to_root, permission
    )
