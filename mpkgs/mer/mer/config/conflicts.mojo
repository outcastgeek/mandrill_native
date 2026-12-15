"""Compile-time Pyramid `resolveConflicts` engine with strict-prefix `includepath` override rules.

Mirrors `pyramid.config.actions.resolveConflicts`:
- Actions with `DISC_NONE` never conflict.
- Among actions sharing the same non-empty discriminator, the single action with shortest
  `IncludePathType` (tie-broken by `(PhaseOrder, index)`) wins ONLY IF its `IncludePathType`
  is a strict prefix of EVERY other action in that discriminator class AND its `PhaseOrder`
  is `<=` every overridden action's `PhaseOrder`.
- Equal `includepath`, disjoint sibling `includepath`s without a common outer override, or
  backward-order overrides fail compilation via `comptime assert`.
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
    DISC_PREDICATE,
    DISC_RENDERER,
    DISC_ROUTE,
    DISC_STATIC_VIEW,
    DISC_TWEEN,
    DISC_VIEW,
    DISC_WEBSOCKET_VIEW,
    MerActionSpec,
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


def _winner_index_for_class[Actions: ActionList, TargetIdx: Int]() -> Int:
    """Return index of the action in `TargetIdx`'s discriminator class with minimal `(Depth, PhaseOrder, idx)`.
    """
    comptime flat = TypeList[Trait=MerActionSpec, Actions.flat_types()]()
    comptime n = len(flat)
    comptime target = flat[TargetIdx]
    var best_idx = TargetIdx
    var best_depth = target.IncludePathType.Depth
    var best_phase = target.PhaseOrder
    comptime for j in range(n):
        comptime if same_discriminator[target, flat[j]]():
            comptime d = flat[j].IncludePathType.Depth
            comptime p = flat[j].PhaseOrder
            if (
                d < best_depth
                or (d == best_depth and p < best_phase)
                or (d == best_depth and p == best_phase and j < best_idx)
            ):
                best_depth = d
                best_phase = p
                best_idx = j
    return best_idx


def _verify_winner_overrides_other[
    Actions: ActionList, WinnerIdx: Int, OtherIdx: Int
]() -> Int:
    """Return 0 if Winner cleanly overrides Other, 1 on include-path conflict, 2 on backward-order conflict.
    """
    comptime flat = TypeList[Trait=MerActionSpec, Actions.flat_types()]()
    comptime winner = flat[WinnerIdx]
    comptime other = flat[OtherIdx]
    comptime if not is_strict_include_prefix[
        winner.IncludePathType, other.IncludePathType
    ]():
        return 1
    comptime if winner.PhaseOrder > other.PhaseOrder:
        return 2
    return 0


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

    comptime for i in range(n):
        comptime if flat[i].DiscriminatorKind != DISC_NONE:
            comptime winner_idx = _winner_index_for_class[Actions, i]()
            comptime if i != winner_idx:
                comptime status = _verify_winner_overrides_other[
                    Actions, winner_idx, i
                ]()
                comptime if status == 0:
                    active[i] = False
                    overridden += 1
                elif status == 2:
                    ok = False
                    backward = True
                    if conflict_a < 0:
                        conflict_a = winner_idx
                        conflict_b = i
                else:
                    ok = False
                    if conflict_a < 0:
                        conflict_a = winner_idx
                        conflict_b = i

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
