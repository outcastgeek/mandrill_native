"""Compile-time Pyramid `TopologicalSorter` for tweens and view derivers (zero magic caps).

Implements Kahn's algorithm with exact Pyramid tie-breaking (`roots.insert(0, child)` +
`roots.pop(0)`) over `M` built-in anchors plus `N` active user entries using exact
`V = M + N` stack arrays at `comptime`:
- Missing `over=` / `under=` anchor (when none of the comma-separated anchors exist) ->
  `comptime assert` failure (`UnsatisfiedDependency`).
- Any cycle (`A over B`, `B over A`, or `over=INGRESS` / `under=MAIN` inversion) ->
  `comptime assert` failure (`CyclicDependencyError`).
"""

from std.collections import Array
from .actions import (
    ACTION_DERIVER,
    ACTION_EXPLICIT_TWEENS,
    ACTION_TWEEN,
    ActionList,
    DERIVER_CSRF,
    DERIVER_DECORATED,
    DERIVER_HTTP_CACHED,
    DERIVER_INGRESS,
    DERIVER_MAPPED,
    DERIVER_OWRAPPED,
    DERIVER_PREDICATED,
    DERIVER_RENDERED,
    DERIVER_SECURED,
    DERIVER_VIEW,
    MerActionSpec,
    TWEEN_EXCVIEW,
    TWEEN_INGRESS,
    TWEEN_MAIN,
    static_str_eq,
)
from .conflicts import resolve_conflicts

comptime TOPO_OK: Int = 0
comptime TOPO_ERR_CYCLE: Int = 1
comptime TOPO_ERR_MISSING_OVER: Int = 2
comptime TOPO_ERR_MISSING_UNDER: Int = 3
comptime TOPO_ERR_UNDER_MAPPED: Int = 4
comptime TOPO_ERR_EXPLICIT_UNKNOWN: Int = 5
comptime TOPO_ERR_EXPLICIT_DUPLICATE: Int = 6


@fieldwise_init
struct TopoItem(Copyable, ImplicitlyCopyable, Movable):
    """One named node with optional comma-separated `over` (before) and `under` (after) anchors.
    """

    var name: StaticString
    var over: StaticString
    var under: StaticString
    var action_index: Int


struct TopoSortResult[N: Int](Copyable, Movable):
    """Exact compile-time topological ordering over `N` user nodes."""

    comptime SlotCount: Int = Self.N if Self.N > 0 else 1

    var status: Int
    var sorted_count: Int
    var sorted_action_indices: Array[Int, Self.SlotCount]

    def __init__(
        out self,
        status: Int,
        sorted_count: Int,
        var sorted_action_indices: Array[Int, Self.SlotCount],
    ):
        self.status = status
        self.sorted_count = sorted_count
        self.sorted_action_indices = sorted_action_indices^

    def __init__(out self, *, copy: Self):
        self.status = copy.status
        self.sorted_count = copy.sorted_count
        self.sorted_action_indices = copy.sorted_action_indices.copy()

    def is_ok(self) -> Bool:
        return self.status == TOPO_OK


def _slice_matches_static(
    src: StaticString, start: Int, end: Int, target: StaticString
) -> Bool:
    var tb = target.as_bytes()
    if (end - start) != len(tb):
        return False
    var sb = src.as_bytes()
    for i in range(end - start):
        if sb[start + i] != tb[i]:
            return False
    return True


def _find_node_by_slice[
    V: Int
](
    names: Array[StaticString, V], src: StaticString, start: Int, end: Int
) -> Int:
    for idx in range(V):
        if _slice_matches_static(src, start, end, names[idx]):
            return idx
    return -1


def _add_constraint_edges[
    V: Int
](
    mut adj: Array[Bool, V * V],
    names: Array[StaticString, V],
    user_node: Int,
    spec: StaticString,
    is_over: Bool,
) -> Bool:
    """Parse comma-separated anchors in `spec`, adding edges; return False if zero anchors matched.
    """
    var raw = spec.as_bytes()
    var n = len(raw)
    if n == 0:
        return True
    var matched_any = False
    var pos = 0
    while pos <= n:
        var comma = pos
        while comma < n and raw[comma] != UInt8(ord(",")):
            comma += 1
        var s = pos
        var e = comma
        while s < e and (
            raw[s] == UInt8(ord(" ")) or raw[s] == UInt8(ord("\t"))
        ):
            s += 1
        while e > s and (
            raw[e - 1] == UInt8(ord(" ")) or raw[e - 1] == UInt8(ord("\t"))
        ):
            e -= 1
        if s < e:
            var target = _find_node_by_slice[V](names, spec, s, e)
            if target >= 0:
                matched_any = True
                if is_over:
                    # `user_node` is OVER (runs BEFORE) `target` -> edge user_node -> target
                    adj[user_node * V + target] = True
                else:
                    # `user_node` is UNDER (runs AFTER) `target` -> edge target -> user_node
                    adj[target * V + user_node] = True
        pos = comma + 1
    return matched_any


def topological_sort[
    M: Int,
    N: Int,
](anchors: Array[StaticString, M], items: Array[TopoItem, N]) -> TopoSortResult[
    N
]:
    """Topologically sort `N` items against `M >= 2` ordered built-in anchors at compile time.
    """
    comptime V = M + N
    comptime SlotCount = N if N > 0 else 1

    var out_indices = Array[Int, SlotCount](fill=-1)
    comptime if N == 0:
        return TopoSortResult[N](TOPO_OK, 0, out_indices^)

    var names = Array[StaticString, V](fill=StaticString(""))
    for i in range(M):
        names[i] = anchors[i]
    for i in range(N):
        names[M + i] = items[i].name

    var adj = Array[Bool, V * V](fill=False)
    # Chain built-in anchors in canonical order: anchor[0] -> anchor[1] -> ... -> anchor[M-1].
    for i in range(M - 1):
        adj[i * V + (i + 1)] = True

    # Add edges for each user item.
    for i in range(N):
        var u = M + i
        var has_over = len(items[i].over.as_bytes()) > 0
        var has_under = len(items[i].under.as_bytes()) > 0
        if not has_over and not has_under:
            # Default Pyramid ordering: under first (`INGRESS`), over last (`MAIN`/`VIEW`).
            adj[0 * V + u] = True
            adj[u * V + (M - 1)] = True
        else:
            if has_over:
                if not _add_constraint_edges[V](
                    adj, names, u, items[i].over, True
                ):
                    return TopoSortResult[N](
                        TOPO_ERR_MISSING_OVER, 0, out_indices^
                    )
            if has_under:
                if not _add_constraint_edges[V](
                    adj, names, u, items[i].under, False
                ):
                    return TopoSortResult[N](
                        TOPO_ERR_MISSING_UNDER, 0, out_indices^
                    )
            # Every user item still sits strictly within [first, last] unless explicitly
            # constrained against them (if constrained backwards, cycle detection catches it).
            if not has_under:
                adj[0 * V + u] = True
            if not has_over:
                adj[u * V + (M - 1)] = True

    var indegree = Array[Int, V](fill=0)
    for a in range(V):
        for b in range(V):
            if adj[a * V + b]:
                indegree[b] += 1

    # Queue/stack matching Pyramid's `roots.pop(0)` + `roots.insert(0, child)`.
    var roots = Array[Int, V](fill=-1)
    var root_len = 0
    for v in range(V):
        if indegree[v] == 0:
            roots[root_len] = v
            root_len += 1

    var emitted = 0
    var user_emitted = 0
    while root_len > 0:
        var r = roots[0]
        for s in range(root_len - 1):
            roots[s] = roots[s + 1]
        root_len -= 1
        emitted += 1
        if r >= M:
            out_indices[user_emitted] = items[r - M].action_index
            user_emitted += 1

        # Push newly freed children to front (preserve child index order on front insert).
        for c in range(V):
            if adj[r * V + c]:
                indegree[c] -= 1
                if indegree[c] == 0:
                    var k = root_len
                    while k > 0:
                        roots[k] = roots[k - 1]
                        k -= 1
                    roots[0] = c
                    root_len += 1

    if emitted != V:
        return TopoSortResult[N](TOPO_ERR_CYCLE, 0, out_indices^)
    return TopoSortResult[N](TOPO_OK, user_emitted, out_indices^)


def count_active_actions_of_kind[Actions: ActionList, Kind: Int]() -> Int:
    """Count active (non-overridden) actions of `Kind` after conflict resolution.
    """
    comptime flat = TypeList[Trait=MerActionSpec, Actions.flat_types()]()
    comptime resolved = resolve_conflicts[Actions]()
    var count = 0
    comptime for i in range(len(flat)):
        comptime if flat[i].Kind == Kind:
            comptime if resolved.is_active(i):
                count += 1
    return count


def _collect_topo_items[
    Actions: ActionList, Kind: Int, Count: Int
]() -> Array[TopoItem, Count]:
    comptime flat = TypeList[Trait=MerActionSpec, Actions.flat_types()]()
    comptime resolved = resolve_conflicts[Actions]()
    var items = Array[TopoItem, Count](
        fill=TopoItem(StaticString(""), StaticString(""), StaticString(""), -1)
    )
    var idx = 0
    comptime for i in range(len(flat)):
        comptime if flat[i].Kind == Kind:
            comptime if resolved.is_active(i):
                items[idx] = TopoItem(
                    flat[i].Name, flat[i].OverAnchor, flat[i].UnderAnchor, i
                )
                idx += 1
    return items^


def sort_tweens[
    Actions: ActionList
]() -> TopoSortResult[count_active_actions_of_kind[Actions, ACTION_TWEEN]()]:
    """Topologically sort all active tweens relative to `(INGRESS, EXCVIEW, MAIN)`.
    """
    comptime n = count_active_actions_of_kind[Actions, ACTION_TWEEN]()
    comptime SlotCount = n if n > 0 else 1
    comptime if n == 0:
        return TopoSortResult[n](TOPO_OK, 0, Array[Int, SlotCount](fill=-1))
    else:
        var anchors: Array[StaticString, 3] = [
            TWEEN_INGRESS,
            TWEEN_EXCVIEW,
            TWEEN_MAIN,
        ]
        var items = _collect_topo_items[Actions, ACTION_TWEEN, n]()
        return topological_sort[3, n](anchors, items)


def tweens_valid[Actions: ActionList]() -> Bool:
    """Return True iff all active tweens topologically sort with valid anchors and no cycles.
    """
    comptime res = sort_tweens[Actions]()
    return res.status == TOPO_OK


def assert_valid_tweens[Actions: ActionList]():
    """Fail compilation if tweens contain a cycle or reference an unknown anchor.
    """
    comptime res = sort_tweens[Actions]()
    comptime assert (
        res.status != TOPO_ERR_MISSING_OVER
    ), "ConfigurationError: tween `over=` references an unknown tween or anchor"
    comptime assert res.status != TOPO_ERR_MISSING_UNDER, (
        "ConfigurationError: tween `under=` references an unknown tween or"
        " anchor"
    )
    comptime assert (
        res.status != TOPO_ERR_CYCLE
    ), "CyclicDependencyError: tween ordering constraints contain a cycle"


def _spec_contains_anchor(spec: StaticString, anchor: StaticString) -> Bool:
    """Return True iff comma-separated `spec` explicitly names `anchor`."""
    var raw = spec.as_bytes()
    var n = len(raw)
    if n == 0:
        return False
    var pos = 0
    while pos <= n:
        var comma = pos
        while comma < n and raw[comma] != UInt8(ord(",")):
            comma += 1
        var s = pos
        var e = comma
        while s < e and (
            raw[s] == UInt8(ord(" ")) or raw[s] == UInt8(ord("\t"))
        ):
            s += 1
        while e > s and (
            raw[e - 1] == UInt8(ord(" ")) or raw[e - 1] == UInt8(ord("\t"))
        ):
            e -= 1
        if s < e and _slice_matches_static(spec, s, e, anchor):
            return True
        pos = comma + 1
    return False


def sort_derivers[
    Actions: ActionList
]() -> TopoSortResult[count_active_actions_of_kind[Actions, ACTION_DERIVER]()]:
    """Topologically sort all active view derivers relative to Pyramid's built-in deriver stack.

    Enforces Pyramid's invariant that custom view derivers cannot sit `under=DERIVER_MAPPED`
    or `under=DERIVER_VIEW` (returned as `TOPO_ERR_UNDER_MAPPED`).
    """
    comptime n = count_active_actions_of_kind[Actions, ACTION_DERIVER]()
    comptime SlotCount = n if n > 0 else 1
    comptime if n == 0:
        return TopoSortResult[n](TOPO_OK, 0, Array[Int, SlotCount](fill=-1))
    else:
        var anchors: Array[StaticString, 10] = [
            DERIVER_INGRESS,
            DERIVER_PREDICATED,
            DERIVER_SECURED,
            DERIVER_CSRF,
            DERIVER_OWRAPPED,
            DERIVER_HTTP_CACHED,
            DERIVER_DECORATED,
            DERIVER_RENDERED,
            DERIVER_MAPPED,
            DERIVER_VIEW,
        ]
        var items = _collect_topo_items[Actions, ACTION_DERIVER, n]()
        for i in range(n):
            if _spec_contains_anchor(
                items[i].under, DERIVER_MAPPED
            ) or _spec_contains_anchor(items[i].under, DERIVER_VIEW):
                return TopoSortResult[n](
                    TOPO_ERR_UNDER_MAPPED,
                    0,
                    Array[Int, SlotCount](fill=-1),
                )
        return topological_sort[10, n](anchors, items)


def derivers_valid[Actions: ActionList]() -> Bool:
    """Return True iff all active view derivers topologically sort with valid anchors and no cycles.
    """
    comptime res = sort_derivers[Actions]()
    return res.status == TOPO_OK


def assert_valid_derivers[Actions: ActionList]():
    """Fail compilation if view derivers contain a cycle, unknown anchor, or `under=DERIVER_MAPPED`.
    """
    comptime res = sort_derivers[Actions]()
    comptime assert res.status != TOPO_ERR_UNDER_MAPPED, (
        "ConfigurationError: custom view deriver cannot be placed"
        " under=DERIVER_MAPPED or under=DERIVER_VIEW"
    )
    comptime assert res.status != TOPO_ERR_MISSING_OVER, (
        "ConfigurationError: view deriver `over=` references an unknown deriver"
        " or anchor"
    )
    comptime assert res.status != TOPO_ERR_MISSING_UNDER, (
        "ConfigurationError: view deriver `under=` references an unknown"
        " deriver or anchor"
    )
    comptime assert res.status != TOPO_ERR_CYCLE, (
        "CyclicDependencyError: view deriver ordering constraints contain a"
        " cycle"
    )


# ---------------------------------------------------------------------------
# Explicit Pyramid Tween List Validation (`set_explicit_tweens[...]`)
# ---------------------------------------------------------------------------


def has_explicit_tweens[Actions: ActionList]() -> Bool:
    """Return True iff an active `ACTION_EXPLICIT_TWEENS` overrides implicit tween sorting."""
    comptime flat = TypeList[Trait=MerActionSpec, Actions.flat_types()]()
    comptime resolved = resolve_conflicts[Actions]()
    comptime for i in range(len(flat)):
        comptime if flat[i].Kind == ACTION_EXPLICIT_TWEENS:
            comptime if resolved.is_active(i):
                return True
    return False


def explicit_tweens_spec[Actions: ActionList]() -> StaticString:
    """Return the active comma-separated explicit tween specification (empty if implicit)."""
    comptime flat = TypeList[Trait=MerActionSpec, Actions.flat_types()]()
    comptime resolved = resolve_conflicts[Actions]()
    comptime for i in range(len(flat)):
        comptime if flat[i].Kind == ACTION_EXPLICIT_TWEENS:
            comptime if resolved.is_active(i):
                return flat[i].Name
    return StaticString("")


def _count_csv_tokens(spec: StaticString) -> Int:
    var raw = spec.as_bytes()
    var n = len(raw)
    if n == 0:
        return 0
    var count = 0
    var pos = 0
    while pos <= n:
        var comma = pos
        while comma < n and raw[comma] != UInt8(ord(",")):
            comma += 1
        var s = pos
        var e = comma
        while s < e and (
            raw[s] == UInt8(ord(" ")) or raw[s] == UInt8(ord("\t"))
        ):
            s += 1
        while e > s and (
            raw[e - 1] == UInt8(ord(" ")) or raw[e - 1] == UInt8(ord("\t"))
        ):
            e -= 1
        if s < e:
            count += 1
        pos = comma + 1
    return count


def explicit_tween_count[Actions: ActionList]() -> Int:
    """Count explicit tween names declared via `set_explicit_tweens[...]`."""
    return _count_csv_tokens(explicit_tweens_spec[Actions]())


# Sentinel action index inside `ExplicitTweenPlan` for built-in `TWEEN_EXCVIEW`.
comptime EXPLICIT_TWEEN_EXCVIEW_SENTINEL: Int = -2


struct ExplicitTweenPlan[N: Int](Copyable, Movable):
    """Exact compile-time validated explicit tween execution order (`-2` = `EXCVIEW`, `>= 0` = action index)."""

    comptime SlotCount: Int = Self.N if Self.N > 0 else 1

    var status: Int
    var count: Int
    var action_indices: Array[Int, Self.SlotCount]

    def __init__(
        out self,
        status: Int,
        count: Int,
        var action_indices: Array[Int, Self.SlotCount],
    ):
        self.status = status
        self.count = count
        self.action_indices = action_indices^

    def __init__(out self, *, copy: Self):
        self.status = copy.status
        self.count = copy.count
        self.action_indices = copy.action_indices.copy()


def resolve_explicit_tweens[
    Actions: ActionList
]() -> ExplicitTweenPlan[explicit_tween_count[Actions]()]:
    """Validate and resolve `ACTION_EXPLICIT_TWEENS` into exact action indices (`-2` for `EXCVIEW`).

    Rejects unknown tween names (`TOPO_ERR_EXPLICIT_UNKNOWN`) and duplicate entries
    (`TOPO_ERR_EXPLICIT_DUPLICATE`).
    """
    comptime n = explicit_tween_count[Actions]()
    comptime SlotCount = n if n > 0 else 1
    var indices = Array[Int, SlotCount](fill=-1)
    comptime if not has_explicit_tweens[Actions]() or n == 0:
        return ExplicitTweenPlan[n](TOPO_OK, 0, indices^)

    comptime spec = explicit_tweens_spec[Actions]()
    comptime flat = TypeList[Trait=MerActionSpec, Actions.flat_types()]()
    comptime resolved = resolve_conflicts[Actions]()

    var raw = spec.as_bytes()
    var slen = len(raw)
    var pos = 0
    var emitted = 0
    var seen_ingress = False
    var seen_main = False

    while pos <= slen:
        var comma = pos
        while comma < slen and raw[comma] != UInt8(ord(",")):
            comma += 1
        var s = pos
        var e = comma
        while s < e and (
            raw[s] == UInt8(ord(" ")) or raw[s] == UInt8(ord("\t"))
        ):
            s += 1
        while e > s and (
            raw[e - 1] == UInt8(ord(" ")) or raw[e - 1] == UInt8(ord("\t"))
        ):
            e -= 1
        if s < e:
            if _slice_matches_static(spec, s, e, TWEEN_INGRESS):
                if seen_ingress:
                    return ExplicitTweenPlan[n](
                        TOPO_ERR_EXPLICIT_DUPLICATE, 0, indices^
                    )
                if emitted > 0 or seen_main:
                    return ExplicitTweenPlan[n](
                        TOPO_ERR_EXPLICIT_UNKNOWN, 0, indices^
                    )
                seen_ingress = True
            elif _slice_matches_static(spec, s, e, TWEEN_MAIN):
                if seen_main:
                    return ExplicitTweenPlan[n](
                        TOPO_ERR_EXPLICIT_DUPLICATE, 0, indices^
                    )
                seen_main = True
            else:
                if seen_main:
                    return ExplicitTweenPlan[n](
                        TOPO_ERR_EXPLICIT_UNKNOWN, 0, indices^
                    )
                var found_idx = -1
                if _slice_matches_static(spec, s, e, TWEEN_EXCVIEW):
                    found_idx = EXPLICIT_TWEEN_EXCVIEW_SENTINEL
                else:
                    comptime for k in range(len(flat)):
                        comptime if flat[k].Kind == ACTION_TWEEN:
                            comptime if resolved.is_active(k):
                                if _slice_matches_static(
                                    spec, s, e, flat[k].Name
                                ):
                                    found_idx = k
                if found_idx == -1:
                    return ExplicitTweenPlan[n](
                        TOPO_ERR_EXPLICIT_UNKNOWN, 0, indices^
                    )
                for prev in range(emitted):
                    if indices[prev] == found_idx:
                        return ExplicitTweenPlan[n](
                            TOPO_ERR_EXPLICIT_DUPLICATE, 0, indices^
                        )
                indices[emitted] = found_idx
                emitted += 1
        pos = comma + 1

    return ExplicitTweenPlan[n](TOPO_OK, emitted, indices^)


def assert_valid_explicit_tweens[Actions: ActionList]():
    """Fail compilation if `set_explicit_tweens[...]` names an unregistered tween or duplicate."""
    comptime plan = resolve_explicit_tweens[Actions]()
    comptime assert plan.status != TOPO_ERR_EXPLICIT_UNKNOWN, (
        "ConfigurationError: set_explicit_tweens references an unregistered"
        " tween name"
    )
    comptime assert plan.status != TOPO_ERR_EXPLICIT_DUPLICATE, (
        "ConfigurationError: set_explicit_tweens contains a duplicate tween"
        " name"
    )
