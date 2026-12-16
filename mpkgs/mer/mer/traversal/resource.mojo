"""Cycle-free, value-semantic Pyramid resource tree traits, ACL entries, and metadata records
for `@mpkgs/mer` (`mer.traversal.resource`).

Models Pyramid `2.2.dev0`'s `__name__` / `__parent__` (`Locatable`), `__acl__` (`AclProvider`),
`__getitem__` (`SyncTraversable` and async/effectful `EffectTraversable`), and `RootFactory`
cleanly in owned Mojo 1.3 without reference cycles or raw pointers.
"""

from effect import Effect, HasMemory
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from ..acl import (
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
    MerStaticAclAce,
)
from ..http import MerError, MerRequest


# ---------------------------------------------------------------------------
# 1. Internal List Comparison & Copy Helpers (Zero Implicit Copy Assumptions)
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


def _acl_chain_copy(src: List[List[MerAclAce]]) -> List[List[MerAclAce]]:
    var out = List[List[MerAclAce]]()
    for i in range(len(src)):
        out.append(src[i].copy())
    return out^


def _acl_chain_eq(a: List[List[MerAclAce]], b: List[List[MerAclAce]]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if not _ace_list_eq(a[i], b[i]):
            return False
    return True


# ---------------------------------------------------------------------------
# 4. Core Traversal & Resource Traits (Pyramid `__name__`, `__parent__`,
#    `__acl__`, `__getitem__`, and `RootFactory`)
# ---------------------------------------------------------------------------


trait Locatable:
    """Pyramid `__name__` / `__parent__` location-awareness in cycle-free owned Mojo.

    Root resources have `has_parent() == False` and `parent_path() == []`.
    Every descendant exposes its segment `resource_name()` and its parent's canonical
    segment path `parent_path()`.
    """

    def resource_name(self) -> String:
        ...

    def has_parent(self) -> Bool:
        ...

    def parent_path(self) -> List[String]:
        ...


trait AclProvider:
    """Pyramid `__acl__` provider returning owned ACE entries for a resource."""

    def resource_acl(self) -> List[MerAclAce]:
        ...


trait SyncTraversable(Deinitable, Movable):
    """Synchronous pure-value resource-tree child lookup (Pyramid `__getitem__`).
    """

    def lookup_child(self, segment: String) -> Optional[Self]:
        ...


trait EffectTraversable(Deinitable, Movable):
    """Effectful async resource-tree child lookup capable of querying SQL, Cache, or Identity.

    Implementors declare their required environment `Env` and domain error `Err` via
    associated `comptime` types (Mojo 1.3 trait convention).
    """

    comptime Env: HasMemory & Deinitable
    comptime Err: Movable & Deinitable

    def traverse_child(
        self, segment: String, mut req: MerRequest[Self.Env]
    ) -> Effect[Optional[Self], MerError[Self.Err], Self.Env]:
        ...


trait RootFactory(Deinitable, Movable):
    """Effectful Pyramid root factory building the traversal root from `MerRequest`.
    """

    comptime Resource: Movable & Deinitable
    comptime Env: HasMemory & Deinitable
    comptime Err: Movable & Deinitable

    def make_root(
        self, mut req: MerRequest[Self.Env]
    ) -> Effect[Self.Resource, MerError[Self.Err], Self.Env]:
        ...


trait MerSyncCallableRootFactory:
    """Zero-vtable `comptime` trait for synchronous auto-traversal root factories invoked
    by `dispatch_compiled_main` / `dispatch_configured_main`.
    """

    comptime Env: HasMemory & Deinitable

    @staticmethod
    def traverse_request(
        mut req: MerRequest[Self.Env],
    ) raises MerError[NoneType]:
        ...


trait MerEffectCallableRootFactory:
    """Zero-vtable `comptime` trait for effectful async auto-traversal root factories
    (e.g., SQL/Cache traversal) invoked by `dispatch_compiled_main` / `dispatch_configured_main`.

    Takes ownership of `var req` and returns the traversed `MerRequest[Self.Env]` so async
    traversal executes with zero borrowed stack pointers or `MutUntrackedOrigin` escapes.
    """

    comptime Err: Movable & Deinitable
    comptime Env: HasMemory & Deinitable

    @staticmethod
    def traverse_request(
        var req: MerRequest[Self.Env],
    ) -> Effect[MerRequest[Self.Env], MerError[Self.Err], Self.Env]:
        ...


# ---------------------------------------------------------------------------
# 5. Owned Resource Attributes & Metadata Snapshot (`MerResourceRecord`)
# ---------------------------------------------------------------------------


struct MerResourceAttribute(
    Copyable, Equatable, Movable, UnsafeAuditedCapture, Writable
):
    """Owned `(key, value)` attribute attached to a `MerResourceRecord`."""

    var key: String
    var value: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self, key: String, value: String):
        self.key = key.copy()
        self.value = value.copy()

    def __init__(out self, *, copy: Self):
        self.key = copy.key.copy()
        self.value = copy.value.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.key == other.key and self.value == other.value

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.key, "=", self.value)

    def write_repr_to(self, mut writer: Some[Writer]):
        writer.write(
            "MerResourceAttribute(key=",
            self.key,
            ", value=",
            self.value,
            ")",
        )


def _attr_list_eq(
    a: List[MerResourceAttribute], b: List[MerResourceAttribute]
) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


struct MerResourceRecord(
    AclProvider,
    Copyable,
    Equatable,
    Locatable,
    Movable,
    UnsafeAuditedCapture,
    Writable,
):
    """Owned, cycle-free resource metadata snapshot usable across `DummyResource`,
    CMS trees, and Pyramid `ACLHelper` lineage walks.

    `lineage_names` stores the canonical path segments from the root's child down to this
    resource (`[]` for root; `["docs"]` for `/docs`; `["docs", "intro"]` for `/docs/intro`).
    `lineage_acls` stores every resource's ACL from root to this resource (`[root_acl, ..., self_acl]`).
    """

    var name: String
    var kind: String
    var lineage_names: List[String]
    var acl: List[MerAclAce]
    var lineage_acls: List[List[MerAclAce]]
    var attributes: List[MerResourceAttribute]

    @staticmethod
    @inline(.always)
    def audit_capture():
        MerAclAce.audit_capture()
        MerResourceAttribute.audit_capture()

    def __init__(
        out self,
        name: String = String(""),
        kind: String = String("resource"),
        var lineage_names: List[String] = List[String](),
        var acl: List[MerAclAce] = List[MerAclAce](),
        var lineage_acls: List[List[MerAclAce]] = List[List[MerAclAce]](),
        var attributes: List[MerResourceAttribute] = List[
            MerResourceAttribute
        ](),
    ):
        self.name = name.copy()
        self.kind = kind.copy()
        self.lineage_names = lineage_names^
        self.acl = acl^
        self.lineage_acls = lineage_acls^
        self.attributes = attributes^

    def __init__(out self, *, copy: Self):
        self.name = copy.name.copy()
        self.kind = copy.kind.copy()
        self.lineage_names = copy.lineage_names.copy()
        self.acl = copy.acl.copy()
        self.lineage_acls = _acl_chain_copy(copy.lineage_acls)
        self.attributes = copy.attributes.copy()

    @staticmethod
    def root(
        kind: String = String("root"),
        var acl: List[MerAclAce] = List[MerAclAce](),
    ) -> Self:
        """Create a root resource record (`name = ""`, `lineage_names = []`)."""
        var chain = List[List[MerAclAce]]()
        chain.append(acl.copy())
        return Self(
            name=String(""),
            kind=kind,
            lineage_names=List[String](),
            acl=acl^,
            lineage_acls=chain^,
            attributes=List[MerResourceAttribute](),
        )

    def child(
        self,
        name: String,
        kind: String = String("resource"),
        var acl: List[MerAclAce] = List[MerAclAce](),
    ) -> Self:
        """Derive an owned child resource record extending this node's lineage and ACL chain.
        """
        var next_names = self.lineage_names.copy()
        next_names.append(name.copy())
        var next_acls = _acl_chain_copy(self.lineage_acls)
        if len(next_acls) == 0:
            next_acls.append(self.acl.copy())
        next_acls.append(acl.copy())
        return Self(
            name=name,
            kind=kind,
            lineage_names=next_names^,
            acl=acl^,
            lineage_acls=next_acls^,
            attributes=List[MerResourceAttribute](),
        )

    # -----------------------------------------------------------------------
    # `Locatable` & `AclProvider` Implementations
    # -----------------------------------------------------------------------

    def resource_name(self) -> String:
        return self.name.copy()

    def has_parent(self) -> Bool:
        return len(self.lineage_names) > 0

    def parent_path(self) -> List[String]:
        var out = List[String]()
        var n = len(self.lineage_names)
        if n <= 1:
            return out^
        for i in range(n - 1):
            out.append(self.lineage_names[i].copy())
        return out^

    def resource_acl(self) -> List[MerAclAce]:
        return self.acl.copy()

    def acl_lineage_child_to_root(self) -> List[List[MerAclAce]]:
        """Return ACL lists in Pyramid child-to-root order (`[context_acl, parent_acl, ..., root_acl]`).
        """
        var out = List[List[MerAclAce]]()
        var n = len(self.lineage_acls)
        if n == 0:
            out.append(self.acl.copy())
            return out^
        for i in range(n):
            var idx = n - 1 - i
            out.append(self.lineage_acls[idx].copy())
        return out^

    # -----------------------------------------------------------------------
    # Attributes & Fluent Modifiers
    # -----------------------------------------------------------------------

    def attribute(self, key: String) -> Optional[String]:
        for i in range(len(self.attributes)):
            if self.attributes[i].key == key:
                return self.attributes[i].value.copy()
        return None

    def set_attribute(mut self, key: String, value: String):
        for i in range(len(self.attributes)):
            if self.attributes[i].key == key:
                self.attributes[i].value = value.copy()
                return
        self.attributes.append(MerResourceAttribute(key, value))

    def with_attribute(var self, key: String, value: String) -> Self:
        self.set_attribute(key, value)
        return self^

    def with_ace(var self, ace: MerAclAce) -> Self:
        self.acl.append(ace.copy())
        var n = len(self.lineage_acls)
        if n > 0:
            self.lineage_acls[n - 1].append(ace.copy())
        else:
            self.lineage_acls.append(self.acl.copy())
        return self^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.name == other.name
            and self.kind == other.kind
            and _str_list_eq(self.lineage_names, other.lineage_names)
            and _ace_list_eq(self.acl, other.acl)
            and _acl_chain_eq(self.lineage_acls, other.lineage_acls)
            and _attr_list_eq(self.attributes, other.attributes)
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "MerResourceRecord(name=",
            self.name,
            ", kind=",
            self.kind,
            ", depth=",
            len(self.lineage_names),
            ", aces=",
            len(self.acl),
            ")",
        )

    def write_repr_to(self, mut writer: Some[Writer]):
        self.write_to(writer)


# ---------------------------------------------------------------------------
# 6. Default Pyramid Root Resource & RootFactory (`DefaultRootFactory`)
# ---------------------------------------------------------------------------


struct DefaultRootResource(
    AclProvider,
    Copyable,
    Defaultable,
    Equatable,
    Locatable,
    Movable,
    SyncTraversable,
    UnsafeAuditedCapture,
    Writable,
):
    """Leaf default root resource matching Pyramid's `DefaultRootFactory` (`__name__ = ""`, no children).
    """

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(out self):
        pass

    def __init__(out self, *, copy: Self):
        pass

    def resource_name(self) -> String:
        return String("")

    def has_parent(self) -> Bool:
        return False

    def parent_path(self) -> List[String]:
        return List[String]()

    def resource_acl(self) -> List[MerAclAce]:
        return List[MerAclAce]()

    def lookup_child(self, segment: String) -> Optional[Self]:
        _ = segment
        return None

    def __eq__(self, other: Self) -> Bool:
        _ = other
        return True

    def write_to(self, mut writer: Some[Writer]):
        writer.write("DefaultRootResource()")

    def write_repr_to(self, mut writer: Some[Writer]):
        writer.write("DefaultRootResource()")


struct DefaultEffectRootResource[
    R: HasMemory & Deinitable, E: Movable & Deinitable = NoneType
](
    AclProvider,
    Copyable,
    Defaultable,
    EffectTraversable,
    Equatable,
    Locatable,
    Movable,
    SyncTraversable,
    UnsafeAuditedCapture,
    Writable,
):
    """Effectful default root resource matching Pyramid's `DefaultRootFactory`.
    """

    comptime Env = Self.R
    comptime Err = Self.E

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.R]()
        require_owned_capture[Self.E]()

    def __init__(out self):
        pass

    def __init__(out self, *, copy: Self):
        pass

    def resource_name(self) -> String:
        return String("")

    def has_parent(self) -> Bool:
        return False

    def parent_path(self) -> List[String]:
        return List[String]()

    def resource_acl(self) -> List[MerAclAce]:
        return List[MerAclAce]()

    def lookup_child(self, segment: String) -> Optional[Self]:
        _ = segment
        return None

    def traverse_child(
        self, segment: String, mut req: MerRequest[Self.Env]
    ) -> Effect[Optional[Self], MerError[Self.Err], Self.Env]:
        _ = segment
        return req.succeed[Optional[Self], Self.Err](Optional[Self](None))

    def __eq__(self, other: Self) -> Bool:
        _ = other
        return True

    def write_to(self, mut writer: Some[Writer]):
        writer.write("DefaultEffectRootResource()")

    def write_repr_to(self, mut writer: Some[Writer]):
        writer.write("DefaultEffectRootResource()")


struct DefaultRootFactory[
    R: HasMemory & Deinitable, E: Movable & Deinitable = NoneType
](Copyable, Defaultable, Movable, RootFactory, UnsafeAuditedCapture):
    """Default Pyramid root factory producing `DefaultEffectRootResource[R, E]`.
    """

    comptime Resource = DefaultEffectRootResource[Self.R, Self.E]
    comptime Env = Self.R
    comptime Err = Self.E

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.R]()
        require_owned_capture[Self.E]()

    def __init__(out self):
        pass

    def __init__(out self, *, copy: Self):
        pass

    def make_root(
        self, mut req: MerRequest[Self.Env]
    ) -> Effect[Self.Resource, MerError[Self.Err], Self.Env]:
        return req.succeed[Self.Resource, Self.Err](Self.Resource())
