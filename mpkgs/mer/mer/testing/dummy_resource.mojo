"""Cycle-free, owned Pyramid `testing.DummyResource` tree builder for traversal and ACL unit
testing in `@mpkgs/mer` (`mer.testing.dummy_resource`).

Mirrors `pyramid.testing.DummyResource` idiomatically in pure owned Mojo 1.3:
- Implements `Locatable`, `AclProvider`, `SyncTraversable`, `Copyable`, `Equatable`, `Movable`,
  `UnsafeAuditedCapture`, and `Writable`.
- Fluent `.add_child(var child)` automatically propagates canonical `parent_segments` across
  the entire attached subtree (supporting both top-down and bottom-up tree construction).
- Integrates directly with `mer.traversal.{traverse_sync, find_resource, lineage, find_root,
  inside, resource_path}` and `mer.security.ACLHelper`.
"""

from effect.core.capture import UnsafeAuditedCapture
from ..traversal import (
    AclProvider,
    Locatable,
    MerAclAce,
    SyncTraversable,
)


# ---------------------------------------------------------------------------
# Internal Pure Comparison & Recursive Subtree Rebasing Helpers
# ---------------------------------------------------------------------------


def _str_list_eq(a: List[String], b: List[String]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def _ace_list_eq(a: List[MerAclAce], b: List[MerAclAce]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def _attr_list_eq(
    a: List[Tuple[String, String]], b: List[Tuple[String, String]]
) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i][0] != b[i][0] or a[i][1] != b[i][1]:
            return False
    return True


def _child_list_eq(a: List[DummyResource], b: List[DummyResource]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def _rebase_subtree(
    mut node: DummyResource,
    new_parent_segments: List[String],
    attached: Bool,
):
    """Propagate canonical `parent_segments` and attachment status across `node` and descendants.
    """
    node.parent_segments = new_parent_segments.copy()
    node._has_parent = attached or len(new_parent_segments) > 0

    var child_parent_segments = new_parent_segments.copy()
    if node.name.byte_length() > 0:
        child_parent_segments.append(node.name.copy())

    for i in range(len(node.children)):
        _rebase_subtree(node.children[i], child_parent_segments, True)


# ---------------------------------------------------------------------------
# Pyramid `DummyResource` (`Locatable` + `AclProvider` + `SyncTraversable`)
# ---------------------------------------------------------------------------


struct DummyResource(
    AclProvider,
    Copyable,
    Equatable,
    Locatable,
    Movable,
    SyncTraversable,
    UnsafeAuditedCapture,
    Writable,
):
    """Cycle-free owned Pyramid `testing.DummyResource` for traversal and ACL unit tests.
    """

    var name: String
    var kind: String
    var parent_segments: List[String]
    var acl: List[MerAclAce]
    var children: List[Self]
    var attrs: List[Tuple[String, String]]
    var _has_parent: Bool

    @staticmethod
    @inline(.always)
    def audit_capture():
        # SAFETY: Recursive `children: List[Self]` owns every descendant by value;
        # auditing leaf payload types once prevents compile-time infinite recursion.
        MerAclAce.audit_capture()

    def __init__(
        out self,
        name: String = String(""),
        kind: String = String("resource"),
        var parent_segments: List[String] = List[String](),
        has_parent: Bool = False,
    ):
        self.name = name.copy()
        self.kind = kind.copy()
        self.parent_segments = parent_segments^
        self.acl = List[MerAclAce]()
        self.children = List[Self]()
        self.attrs = List[Tuple[String, String]]()
        self._has_parent = has_parent or len(self.parent_segments) > 0

    def __init__(out self, *, copy: Self):
        self.name = copy.name.copy()
        self.kind = copy.kind.copy()
        self.parent_segments = copy.parent_segments.copy()
        self.acl = copy.acl.copy()

        var children_copy = List[Self](capacity=len(copy.children))
        for i in range(len(copy.children)):
            children_copy.append(copy.children[i].copy())
        self.children = children_copy^

        var attrs_copy = List[Tuple[String, String]](capacity=len(copy.attrs))
        for i in range(len(copy.attrs)):
            attrs_copy.append(
                (copy.attrs[i][0].copy(), copy.attrs[i][1].copy())
            )
        self.attrs = attrs_copy^
        self._has_parent = copy._has_parent

    @staticmethod
    def root(kind: String = String("root")) -> Self:
        """Create a root `DummyResource` (`name = ""`, `has_parent() == False`, `parent_segments = []`).
        """
        return Self(
            name=String(""),
            kind=kind,
            parent_segments=List[String](),
            has_parent=False,
        )

    # -----------------------------------------------------------------------
    # Canonical Path Computation
    # -----------------------------------------------------------------------

    def full_path_segments(self) -> List[String]:
        """Return canonical segments from root down to this resource (`[]` for root).
        """
        var out = self.parent_segments.copy()
        if self.name.byte_length() > 0:
            out.append(self.name.copy())
        return out^

    # -----------------------------------------------------------------------
    # In-Place Mutators
    # -----------------------------------------------------------------------

    def push_child(mut self, var child: Self):
        """Attach `child` under `self`, rebasing `parent_segments` across its entire subtree.

        Replaces any existing direct child with the same `name` (mirroring Pyramid
        `DummyResource.__setitem__`).
        """
        var child_parent = self.full_path_segments()
        _rebase_subtree(child, child_parent, True)
        for i in range(len(self.children)):
            if self.children[i].name == child.name:
                self.children[i] = child^
                return
        self.children.append(child^)

    def push_ace(mut self, ace: MerAclAce):
        """Append an Access Control Entry to this resource's `__acl__`."""
        self.acl.append(ace.copy())

    def put_attr(mut self, key: String, value: String):
        """Set or overwrite a string attribute on this resource."""
        for i in range(len(self.attrs)):
            if self.attrs[i][0] == key:
                self.attrs[i] = (key.copy(), value.copy())
                return
        self.attrs.append((key.copy(), value.copy()))

    def remove_child(mut self, segment: String) -> Bool:
        """Remove a direct child matching `segment`; return True iff removed."""
        var removed = False
        var kept = List[Self]()
        for i in range(len(self.children)):
            if self.children[i].name == segment:
                removed = True
            else:
                kept.append(self.children[i].copy())
        if removed:
            self.children = kept^
        return removed

    # -----------------------------------------------------------------------
    # Fluent Builders (`var self -> Self`)
    # -----------------------------------------------------------------------

    def add_child(var self, var child: Self) -> Self:
        """Fluently attach `child` under `self`, automatically propagating `parent_segments`.
        """
        self.push_child(child^)
        return self^

    def add_child_named(var self, segment: String, var child: Self) -> Self:
        """Assign `child.name = segment` and attach under `self` (like `parent[segment] = child`).
        """
        child.name = segment.copy()
        self.push_child(child^)
        return self^

    def add_ace(var self, ace: MerAclAce) -> Self:
        """Fluently append `ace` to this resource's ACL."""
        self.push_ace(ace)
        return self^

    def set_attr(var self, key: String, value: String) -> Self:
        """Fluently set or overwrite `(key, value)` on `self.attrs`."""
        self.put_attr(key, value)
        return self^

    # -----------------------------------------------------------------------
    # Attribute & Child Queries
    # -----------------------------------------------------------------------

    def get_attr(self, key: String) -> Optional[String]:
        """Look up attribute `key`, returning `None` if absent."""
        for i in range(len(self.attrs)):
            if self.attrs[i][0] == key:
                return self.attrs[i][1].copy()
        return None

    def has_attr(self, key: String) -> Bool:
        for i in range(len(self.attrs)):
            if self.attrs[i][0] == key:
                return True
        return False

    def child_count(self) -> Int:
        return len(self.children)

    def has_child(self, segment: String) -> Bool:
        for i in range(len(self.children)):
            if self.children[i].name == segment:
                return True
        return False

    # -----------------------------------------------------------------------
    # `Locatable`, `AclProvider`, and `SyncTraversable` Implementations
    # -----------------------------------------------------------------------

    def resource_name(self) -> String:
        return self.name.copy()

    def has_parent(self) -> Bool:
        return self._has_parent or len(self.parent_segments) > 0

    def parent_path(self) -> List[String]:
        return self.parent_segments.copy()

    def resource_acl(self) -> List[MerAclAce]:
        return self.acl.copy()

    def lookup_child(self, segment: String) -> Optional[Self]:
        for i in range(len(self.children)):
            if self.children[i].name == segment:
                return self.children[i].copy()
        return None

    # -----------------------------------------------------------------------
    # `Equatable` & `Writable`
    # -----------------------------------------------------------------------

    def __eq__(self, other: Self) -> Bool:
        return (
            self.name == other.name
            and self.kind == other.kind
            and self._has_parent == other._has_parent
            and _str_list_eq(self.parent_segments, other.parent_segments)
            and _ace_list_eq(self.acl, other.acl)
            and _attr_list_eq(self.attrs, other.attrs)
            and _child_list_eq(self.children, other.children)
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "DummyResource(name=",
            self.name,
            ", kind=",
            self.kind,
            ", children=",
            len(self.children),
            ", aces=",
            len(self.acl),
            ", attrs=",
            len(self.attrs),
            ")",
        )

    def write_repr_to(self, mut writer: Some[Writer]):
        self.write_to(writer)
