"""Exact Pyramid `ACLHelper` lineage authorization engine for `@mpkgs/mer` (`mer.security.acl`).

Mirrors `pyramid.authorization.ACLHelper` 1-for-1:
- `permits(acl_lineage_child_to_root, principals, permission)` walks ACLs strictly from
  child (`index 0`) up to root (`index len - 1`); the first matching ACE
  (`ace.principal in principals` AND `ace.matches_permission(permission)`) immediately
  decides `Allowed` (`ACL_ALLOW`) or `Denied` (`ACL_DENY`). Exhausting the lineage without
  a match fails closed (`Denied("ACLDenied: no matching ACE")`).
- `principals_allowed_by_permission(acl_lineage_child_to_root, permission)` walks from
  root down to child, accumulating allowed principals, revoking denied principals, and
  clearing inherited allows whenever `(Deny, Everyone, ...)` matches `permission`.
"""

from effect.core.capture import UnsafeAuditedCapture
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
from .policy import (
    MerPermissionResult,
    _str_list_append_unique,
    _str_list_contains,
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
        """Evaluate Pyramid child-to-root ACL lineage authorization for `principals` and `permission`.

        Returns `MerPermissionResult.Allowed(...)` immediately on the first matching `ACL_ALLOW`
        ACE, `MerPermissionResult.Denied(...)` immediately on the first matching `ACL_DENY` ACE,
        and default-deny `MerPermissionResult.Denied("ACLDenied: no matching ACE")` if no ACE
        matches across the entire lineage.
        """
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
        """Compute principals allowed `permission` directly from a `MerResourceRecord`.
        """
        return Self.principals_allowed_by_permission(
            record.acl_lineage_child_to_root(), permission
        )
