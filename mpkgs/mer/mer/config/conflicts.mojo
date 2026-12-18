"""Compile-time Pyramid `resolveConflicts` engine with strict-prefix `includepath` override rules.

Mirrors `pyramid.config.actions.resolveConflicts`:
- Actions with `DISC_NONE` never conflict.
- Among actions sharing the same non-empty discriminator, the single action with shortest
  `IncludePathType` (tie-broken by `(PhaseOrder, index)`) wins ONLY IF its `IncludePathType`
  is a strict prefix of EVERY other action in that discriminator class AND its `PhaseOrder`
  is `<=` every overridden action's `PhaseOrder`.
- Equal `includepath`, disjoint sibling `includepath`s without a common outer override, or
  backward-order overrides fail compilation via `comptime assert`.

Performance note: `resolve_conflicts[Actions]()` flattens `Actions.flat_types()` ONCE and
extracts plain value metadata in a single O(N) `comptime for`, then runs plain value loops
instead of O(N^2) comptime template instantiations (`same_discriminator[A, B]`).
"""

from std.collections import Array
from .actions import (
    ActionList,
    DISC_DERIVER,
    DISC_EXCEPTION_VIEW,
    DISC_FORBIDDEN_VIEW,
    DISC_NONE,
    DISC_NOTFOUND_VIEW,
    DISC_OVERRIDE_RENDERER,
    DISC_PERMISSION,
    DISC_PREDICATE,
    DISC_RENDERER,
    DISC_REQUEST_METHOD,
    DISC_ROUTE,
    DISC_STATIC_VIEW,
    DISC_TWEEN,
    DISC_VIEW,
    DISC_WEBSOCKET_VIEW,
    MerActionSpec,
    PathList,
    PathSegmentSpec,
    is_strict_include_prefix,
    static_str_eq,
)


def same_discriminator[A: MerActionSpec, B: MerActionSpec]() -> Bool:
    """Return True iff actions `A` and `B` share the same non-`DISC_NONE` conflict discriminator.
    """
    comptime if A.DiscriminatorKind == DISC_NONE or B.DiscriminatorKind == DISC_NONE:
        return False
    comptime if A.DiscriminatorKind != B.DiscriminatorKind:
        return False

    comptime kind = A.DiscriminatorKind
    comptime if (
        kind == DISC_ROUTE
        or kind == DISC_RENDERER
        or kind == DISC_TWEEN
        or kind == DISC_DERIVER
        or kind == DISC_STATIC_VIEW
        or kind == DISC_OVERRIDE_RENDERER
        or kind == DISC_PERMISSION
        or kind == DISC_REQUEST_METHOD
    ):
        return static_str_eq(A.Name, B.Name)
    elif kind == DISC_PREDICATE:
        return A.Flags == B.Flags and static_str_eq(A.Name, B.Name)
    elif kind == DISC_VIEW:
        return (
            static_str_eq(A.RouteName, B.RouteName)
            and A.ContextType == B.ContextType
            and static_str_eq(A.ViewName, B.ViewName)
            and A.MethodMask == B.MethodMask
            and static_str_eq(A.Accept, B.Accept)
            and static_str_eq(A.Phash, B.Phash)
        )
    elif (
        kind == DISC_EXCEPTION_VIEW
        or kind == DISC_NOTFOUND_VIEW
        or kind == DISC_FORBIDDEN_VIEW
    ):
        return (
            A.ContextType == B.ContextType
            and static_str_eq(A.RouteName, B.RouteName)
            and A.MethodMask == B.MethodMask
            and static_str_eq(A.Accept, B.Accept)
            and static_str_eq(A.Phash, B.Phash)
        )
    elif kind == DISC_WEBSOCKET_VIEW:
        return static_str_eq(A.RouteName, B.RouteName) and static_str_eq(
            A.Phash, B.Phash
        )
    else:
        # Singleton discriminators (SecurityPolicy, RootFactory, LocaleNegotiator,
        # SessionFactory, DefaultCsrf, Locales): all instances share one discriminator.
        return True


def _encode_include_path[P: PathList]() -> String:
    """Encode a `PathList` into a `\x1f`-terminated segment string for O(1) strict-prefix checks.
    """
    comptime segs = TypeList[Trait=PathSegmentSpec, P.segment_types()]()
    comptime n = len(segs)
    comptime if n == 0:
        return String("")
    var out = String("")
    comptime for i in range(n):
        out += String(segs[i].SegmentValue)
        out += "\x1f"
    return out^


def _str_eq(a: String, b: String) -> Bool:
    var ab = a.as_bytes()
    var bb = b.as_bytes()
    if len(ab) != len(bb):
        return False
    for i in range(len(ab)):
        if ab[i] != bb[i]:
            return False
    return True


def _str_is_prefix(prefix: String, full: String) -> Bool:
    var pb = prefix.as_bytes()
    var fb = full.as_bytes()
    if len(pb) > len(fb):
        return False
    for i in range(len(pb)):
        if pb[i] != fb[i]:
            return False
    return True


@fieldwise_init
struct _ConflictMeta(Copyable, Movable):
    var disc_kind: Int
    var flags: UInt32
    var method_mask: UInt32
    var depth: Int
    var phase: Int
    var name: StaticString
    var route_name: StaticString
    var view_name: StaticString
    var accept: StaticString
    var phash: StaticString
    var ctx_type_name: String
    var inc_path_key: String

    @staticmethod
    def empty() -> Self:
        return Self(
            DISC_NONE,
            UInt32(0),
            UInt32(0),
            0,
            0,
            StaticString(""),
            StaticString(""),
            StaticString(""),
            StaticString(""),
            StaticString(""),
            String(""),
            String(""),
        )


def _same_disc_meta(a: _ConflictMeta, b: _ConflictMeta) -> Bool:
    if a.disc_kind == DISC_NONE or b.disc_kind == DISC_NONE:
        return False
    if a.disc_kind != b.disc_kind:
        return False
    var kind = a.disc_kind
    if (
        kind == DISC_ROUTE
        or kind == DISC_RENDERER
        or kind == DISC_TWEEN
        or kind == DISC_DERIVER
        or kind == DISC_STATIC_VIEW
        or kind == DISC_OVERRIDE_RENDERER
        or kind == DISC_PERMISSION
        or kind == DISC_REQUEST_METHOD
    ):
        return static_str_eq(a.name, b.name)
    if kind == DISC_PREDICATE:
        return a.flags == b.flags and static_str_eq(a.name, b.name)
    if kind == DISC_VIEW:
        return (
            static_str_eq(a.route_name, b.route_name)
            and static_str_eq(a.view_name, b.view_name)
            and a.method_mask == b.method_mask
            and static_str_eq(a.accept, b.accept)
            and static_str_eq(a.phash, b.phash)
            and _str_eq(a.ctx_type_name, b.ctx_type_name)
        )
    if (
        kind == DISC_EXCEPTION_VIEW
        or kind == DISC_NOTFOUND_VIEW
        or kind == DISC_FORBIDDEN_VIEW
    ):
        return (
            static_str_eq(a.route_name, b.route_name)
            and a.method_mask == b.method_mask
            and static_str_eq(a.accept, b.accept)
            and static_str_eq(a.phash, b.phash)
            and _str_eq(a.ctx_type_name, b.ctx_type_name)
        )
    if kind == DISC_WEBSOCKET_VIEW:
        return static_str_eq(a.route_name, b.route_name) and static_str_eq(
            a.phash, b.phash
        )
    return True


struct ConflictResolution[N: Int](Copyable, Movable):
    """Exact compile-time result of conflict resolution over an `N`-action `ActionList`.
    """

    comptime SlotCount: Int = Self.N if Self.N > 0 else 1

    var ok: Bool
    var backward_order_conflict: Bool
    var conflict_a: Int
    var conflict_b: Int
    var active: Array[Bool, Self.SlotCount]
    var overridden_count: Int

    def __init__(
        out self,
        ok: Bool,
        backward_order_conflict: Bool,
        conflict_a: Int,
        conflict_b: Int,
        var active: Array[Bool, Self.SlotCount],
        overridden_count: Int,
    ):
        self.ok = ok
        self.backward_order_conflict = backward_order_conflict
        self.conflict_a = conflict_a
        self.conflict_b = conflict_b
        self.active = active^
        self.overridden_count = overridden_count

    def __init__(out self, *, copy: Self):
        self.ok = copy.ok
        self.backward_order_conflict = copy.backward_order_conflict
        self.conflict_a = copy.conflict_a
        self.conflict_b = copy.conflict_b
        self.active = copy.active.copy()
        self.overridden_count = copy.overridden_count

    def is_active(self, idx: Int) -> Bool:
        comptime if Self.N == 0:
            return False
        return self.active[idx]


def resolve_conflicts[
    Actions: ActionList
]() -> ConflictResolution[Actions.Count]:
    """Resolve all action discriminators at compile time with exact Pyramid override semantics.
    """
    comptime flat = TypeList[Trait=MerActionSpec, Actions.flat_types()]()
    comptime n = Actions.Count
    comptime assert len(flat) == n, "ActionList.Count mismatch"
    comptime SlotCount = n if n > 0 else 1

    var active = Array[Bool, SlotCount](fill=True)
    var ok = True
    var backward = False
    var conflict_a = -1
    var conflict_b = -1
    var overridden = 0

    comptime if n == 0:
        return ConflictResolution[Actions.Count](
            True, False, -1, -1, active^, 0
        )

    # Single O(N) extraction from comptime types into plain values (zero O(N^2) template instantiation).
    var meta = List[_ConflictMeta](capacity=n)
    comptime for i in range(n):
        comptime dk = flat[i].DiscriminatorKind
        comptime needs_ctx = (
            dk == DISC_VIEW
            or dk == DISC_EXCEPTION_VIEW
            or dk == DISC_NOTFOUND_VIEW
            or dk == DISC_FORBIDDEN_VIEW
        )
        var ctx_name = String("")
        comptime if needs_ctx:
            ctx_name = String(reflect[flat[i].ContextType].name())
        meta.append(
            _ConflictMeta(
                dk,
                flat[i].Flags,
                flat[i].MethodMask,
                flat[i].IncludePathType.Depth,
                flat[i].PhaseOrder,
                flat[i].Name,
                flat[i].RouteName,
                flat[i].ViewName,
                flat[i].Accept,
                flat[i].Phash,
                ctx_name^,
                _encode_include_path[flat[i].IncludePathType](),
            )
        )

    for i in range(n):
        if meta[i].disc_kind == DISC_NONE:
            continue
        var best_idx = i
        var best_depth = meta[i].depth
        var best_phase = meta[i].phase
        for j in range(n):
            if _same_disc_meta(meta[i], meta[j]):
                var d = meta[j].depth
                var p = meta[j].phase
                if (
                    d < best_depth
                    or (d == best_depth and p < best_phase)
                    or (d == best_depth and p == best_phase and j < best_idx)
                ):
                    best_depth = d
                    best_phase = p
                    best_idx = j
        if i != best_idx:
            var strict_prefix = (
                meta[best_idx].depth < meta[i].depth
                and _str_is_prefix(
                    meta[best_idx].inc_path_key, meta[i].inc_path_key
                )
            )
            if not strict_prefix:
                ok = False
                if conflict_a < 0:
                    conflict_a = best_idx
                    conflict_b = i
            elif meta[best_idx].phase > meta[i].phase:
                ok = False
                backward = True
                if conflict_a < 0:
                    conflict_a = best_idx
                    conflict_b = i
            else:
                active[i] = False
                overridden += 1

    return ConflictResolution[Actions.Count](
        ok, backward, conflict_a, conflict_b, active^, overridden
    )


def has_no_conflicts[Actions: ActionList]() -> Bool:
    """Return True iff every action discriminator resolves without conflict or backward override.
    """
    comptime res = resolve_conflicts[Actions]()
    return res.ok and not res.backward_order_conflict


def assert_no_conflicts[Actions: ActionList]():
    """Fail compilation with `ConfigurationConflictError` if any unresolved conflict exists.
    """
    comptime res = resolve_conflicts[Actions]()
    comptime assert not res.backward_order_conflict, (
        "ConfigurationConflictError: outer action overrides an inner action"
        " from an earlier commit phase order"
    )
    comptime assert res.ok, (
        "ConfigurationConflictError: conflicting actions share the same"
        " discriminator without a strict outer includepath override"
    )
