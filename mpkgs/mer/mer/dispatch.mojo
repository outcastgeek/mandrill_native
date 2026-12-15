"""Startup-once compiled dispatch (`MerCompiledDispatch`) and zero-vtable `comptime`
monomorphized request pipeline (`dispatch_configured_pipeline`, `dispatch_configured_main`,
`dispatch_bound_view_by_id`, `dispatch_bound_exception_by_id`, `dispatch_bound_ws`,
`try_dispatch_bound_static_or_i18n`) for `@mpkgs/mer` (`mer.dispatch`).

Eliminates phantom marker structs, manual `if route_name == ...` dispatch switches, and
per-request dispatcher rebuilds:
- Walks `Cfg.ActionsType.flat_types()` with `comptime for` + `conforms_to(...)`.
- Topologically sorts active `ACTION_TWEEN` bindings relative to `(INGRESS, EXCVIEW, MAIN)`
  at `comptime` and monomorphizes the entire chain recursively with zero vtables.
- Automatically wires `EXCVIEW` exception / notfound / forbidden views (`append_slash=True`
  301 redirects preserving query strings + RFC 9110 `Accept`-negotiated RFC 9457 fallback).
- Zero magic numbers, zero silent clamps, and zero allocations outside consumer `R` budgets.
"""

from std.builtin.rebind import rebind, rebind_var
from std.collections import Array
from effect import Effect, EffectConstruction, HasMemory
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from asgi import (
    AsgiScope,
    HasAsgiPayloadMemory,
    HasAsgiRequest,
    WS_CONNECTING,
)
from .config import (
    ACTION_EXCEPTION_VIEW,
    ACTION_FORBIDDEN_VIEW,
    ACTION_LOCALES,
    ACTION_NOTFOUND_VIEW,
    ACTION_STATIC_VIEW,
    ACTION_SUBSCRIBER,
    ACTION_TWEEN,
    ACTION_VIEW,
    ACTION_WEBSOCKET_VIEW,
    ActionList,
    MerActionSpec,
    MerConfigSpec,
    TWEEN_EXCVIEW,
    TWEEN_INGRESS,
    TWEEN_MAIN,
    TopoItem,
    assert_valid_tweens,
    count_active_actions_of_kind,
    has_active_subscribers_for_event,
    resolve_conflicts,
    validate_committed_config,
)
from .events import EVENT_BEFORE_RENDER, MerSubscriberRegistry
from .http import HttpError, MerError, MerRequest, MerResponse
from .http.response import _mer_on_memory
from .routing import MerUrlDispatcher, route_not_allowed_error
from .tweens import (
    default_negotiated_exception_resolver,
    default_negotiated_exception_response_effect,
    excview_tween_with_resolver,
)
from .views import (
    MerBeforeRenderCallable,
    MerCallableExceptionView,
    MerCallableTween,
    MerCallableWsView,
    MerEffectCallableView,
    MerExceptionDispatcher,
    MerExceptionMatch,
    MerHandler,
    MerLocaleBundleSource,
    MerMultiView,
    MerMultiViewSelection,
    MerStaticAssetSource,
    MerSyncCallableExceptionView,
    MerSyncCallableView,
    MerWebSocketSession,
    mer_deny_websocket,
)


# ---------------------------------------------------------------------------
# 1. Configured Subscriber Builder & Startup-Once `MerCompiledDispatch`
# ---------------------------------------------------------------------------


def build_configured_subscribers[
    Cfg: MerConfigSpec,
    R: HasMemory & Deinitable,
]() -> MerSubscriberRegistry[R]:
    """Build a `MerSubscriberRegistry[R]` from all active bound `ACTION_SUBSCRIBER` actions.
    """
    validate_committed_config[Cfg.ActionsType, Cfg.ExtensionsMask]()
    comptime flat = TypeList[
        Trait=MerActionSpec, Cfg.ActionsType.flat_types()
    ]()
    comptime resolved = resolve_conflicts[Cfg.ActionsType]()
    var subs = MerSubscriberRegistry[R]()
    comptime for i in range(len(flat)):
        comptime if flat[i].Kind == ACTION_SUBSCRIBER:
            comptime if resolved.is_active(i):
                comptime Target = flat[i].TargetType
                comptime if flat[i].Flags == UInt32(EVENT_BEFORE_RENDER):
                    comptime if conforms_to(Target, MerBeforeRenderCallable):
                        subs.add_before_render(Target.fire)
    return subs^


struct MerCompiledDispatch[R: HasMemory & Deinitable](
    Movable, UnsafeAuditedCapture
):
    """Startup-once compiled dispatch state for a validated `MerConfigSpec`.

    Constructed ONCE at server startup via `MerCompiledDispatch[R].from_config[Cfg, E](...)`
    (never rebuilt per request) and shared read-only through `SharedSlot` in consumer `R`.
    """

    var url_dispatcher: MerUrlDispatcher
    var multi_view: MerMultiView
    var exceptions: MerExceptionDispatcher
    var subscribers: MerSubscriberRegistry[Self.R]
    var max_render_bytes: Int
    var max_problem_bytes: Int

    @staticmethod
    def audit_capture():
        require_owned_capture[Self.R]()
        MerUrlDispatcher.audit_capture()
        MerMultiView.audit_capture()
        MerExceptionDispatcher.audit_capture()
        MerSubscriberRegistry[Self.R].audit_capture()

    def __init__(
        out self,
        var url_dispatcher: MerUrlDispatcher,
        var multi_view: MerMultiView,
        var exceptions: MerExceptionDispatcher,
        var subscribers: MerSubscriberRegistry[Self.R],
        max_render_bytes: Int,
        max_problem_bytes: Int,
    ):
        self.url_dispatcher = url_dispatcher^
        self.multi_view = multi_view^
        self.exceptions = exceptions^
        self.subscribers = subscribers^
        self.max_render_bytes = max_render_bytes
        self.max_problem_bytes = max_problem_bytes

    @staticmethod
    def from_config[
        Cfg: MerConfigSpec,
        E: Movable & Deinitable = NoneType,
    ](
        max_render_bytes: Int,
        max_problem_bytes: Int,
    ) raises MerError[
        E
    ] -> Self:
        """Compile URL dispatcher, MultiView selector, exception dispatcher, and
        bound subscribers ONCE from `Cfg` (enforcing strictly positive bounds).
        """
        if max_render_bytes <= 0:
            raise MerError[E].config(
                String(
                    "MerCompiledDispatch max_render_bytes must be strictly"
                    " positive"
                )
            )
        if max_problem_bytes <= 0:
            raise MerError[E].config(
                String(
                    "MerCompiledDispatch max_problem_bytes must be strictly"
                    " positive"
                )
            )
        validate_committed_config[Cfg.ActionsType, Cfg.ExtensionsMask]()
        var url_disp = MerUrlDispatcher.from_config[Cfg, E]()
        var mv = MerMultiView.from_config[Cfg]()
        var exc = MerExceptionDispatcher.from_config[Cfg]()
        var subs = build_configured_subscribers[Cfg, Self.R]()
        return Self(
            url_disp^,
            mv^,
            exc^,
            subs^,
            max_render_bytes,
            max_problem_bytes,
        )


# ---------------------------------------------------------------------------
# 2. Zero-Vtable `comptime` Bound View, Exception, WS, and Static/i18n Dispatch
# ---------------------------------------------------------------------------


def dispatch_bound_view_by_id[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](
    view_id: Int,
    mut req: MerRequest[R],
    max_render_bytes: Int,
    subs: MerSubscriberRegistry[R],
) -> Effect[MerResponse, MerError[E], R]:
    """Invoke the active bound view at `view_id` (matching `MerMultiView.from_config` order)
    with zero vtables and zero manual route switches.
    """
    validate_committed_config[Cfg.ActionsType, Cfg.ExtensionsMask]()
    comptime flat = TypeList[
        Trait=MerActionSpec, Cfg.ActionsType.flat_types()
    ]()
    comptime resolved = resolve_conflicts[Cfg.ActionsType]()
    var cur_id = 0
    comptime for i in range(len(flat)):
        comptime if flat[i].Kind == ACTION_VIEW:
            comptime if resolved.is_active(i):
                if cur_id == view_id:
                    comptime Target = flat[i].TargetType
                    comptime if conforms_to(Target, MerEffectCallableView):
                        comptime if Target.Env == R and Target.Err == E:
                            var eff = Target.invoke_effect(
                                rebind[MerRequest[Target.Env]](req),
                                max_render_bytes,
                                rebind[MerSubscriberRegistry[Target.Env]](subs),
                            )
                            return rebind_var[
                                Effect[MerResponse, MerError[E], R]
                            ](eff^)
                        else:
                            return req.fail[MerResponse, E](
                                MerError[E].config(
                                    String(
                                        "bound effect view (E, R) does not"
                                        " match app (E, R)"
                                    )
                                )
                            )
                    elif conforms_to(Target, MerSyncCallableView):
                        comptime if Target.Env == R:
                            var eff = Target.invoke_sync[E](
                                rebind[MerRequest[Target.Env]](req),
                                max_render_bytes,
                                rebind[MerSubscriberRegistry[Target.Env]](subs),
                            )
                            return rebind_var[
                                Effect[MerResponse, MerError[E], R]
                            ](eff^)
                        else:
                            return req.fail[MerResponse, E](
                                MerError[E].config(
                                    String(
                                        "bound sync view R does not match app R"
                                    )
                                )
                            )
                    else:
                        return req.fail[MerResponse, E](
                            MerError[E].config(
                                String(
                                    "view action target does not conform to a"
                                    " callable view trait"
                                )
                            )
                        )
                cur_id += 1
    return req.http_error[MerResponse, E](HttpError.not_found())


def dispatch_bound_exception_by_id[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](
    handler_id: Int,
    mut req: MerRequest[R],
    var err: MerError[E],
    mut env: R,
    max_render_bytes: Int,
    subs: MerSubscriberRegistry[R],
) -> Effect[MerResponse, MerError[E], R]:
    """Invoke the active bound exception/notfound/forbidden view at `handler_id`
    (matching `MerExceptionDispatcher.from_config` order) with zero vtables.
    """
    validate_committed_config[Cfg.ActionsType, Cfg.ExtensionsMask]()
    comptime flat = TypeList[
        Trait=MerActionSpec, Cfg.ActionsType.flat_types()
    ]()
    comptime resolved = resolve_conflicts[Cfg.ActionsType]()
    var cur_id = 0
    comptime for i in range(len(flat)):
        comptime if (
            flat[i].Kind == ACTION_NOTFOUND_VIEW
            or flat[i].Kind == ACTION_FORBIDDEN_VIEW
            or flat[i].Kind == ACTION_EXCEPTION_VIEW
        ):
            comptime if resolved.is_active(i):
                if cur_id == handler_id:
                    comptime Target = flat[i].TargetType
                    comptime if conforms_to(Target, MerCallableExceptionView):
                        comptime if Target.Env == R and Target.Err == E:
                            var eff = Target.handle_exception(
                                rebind[MerRequest[Target.Env]](req),
                                rebind_var[MerError[Target.Err]](err^),
                                rebind[Target.Env](env),
                                max_render_bytes,
                                rebind[MerSubscriberRegistry[Target.Env]](subs),
                            )
                            return rebind_var[
                                Effect[MerResponse, MerError[E], R]
                            ](eff^)
                        else:
                            return req.fail[MerResponse, E](err^)
                    elif conforms_to(Target, MerSyncCallableExceptionView):
                        comptime if Target.Env == R:
                            var eff = Target.handle_exception_sync[E](
                                rebind[MerRequest[Target.Env]](req),
                                err^,
                                max_render_bytes,
                                rebind[MerSubscriberRegistry[Target.Env]](subs),
                            )
                            return rebind_var[
                                Effect[MerResponse, MerError[E], R]
                            ](eff^)
                        else:
                            return req.fail[MerResponse, E](err^)
                    else:
                        return req.fail[MerResponse, E](err^)
                cur_id += 1
    return req.fail[MerResponse, E](err^)


def dispatch_bound_ws[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    R: HasAsgiRequest & Deinitable,
](
    mut req: MerRequest[R],
    var session: MerWebSocketSession[WS_CONNECTING],
) -> Effect[NoneType, MerError[E], R]:
    """Dispatch a WebSocket scope to the matched route's bound `MerCallableWsView`,
    denying cleanly via `mer_deny_websocket` when no route matches.
    """
    validate_committed_config[Cfg.ActionsType, Cfg.ExtensionsMask]()
    var matched_route = req.matched_route_name()
    comptime flat = TypeList[
        Trait=MerActionSpec, Cfg.ActionsType.flat_types()
    ]()
    comptime resolved = resolve_conflicts[Cfg.ActionsType]()
    comptime for i in range(len(flat)):
        comptime if flat[i].Kind == ACTION_WEBSOCKET_VIEW:
            comptime if resolved.is_active(i):
                comptime Target = flat[i].TargetType
                comptime if conforms_to(Target, MerCallableWsView):
                    comptime if Target.Env == R and Target.Err == E:
                        comptime rname = flat[i].RouteName
                        var route_matches = len(
                            rname.as_bytes()
                        ) == 0 or matched_route == String(rname)
                        if route_matches:
                            var eff = Target.invoke_ws(
                                rebind[MerRequest[Target.Env]](req),
                                session^,
                            )
                            return rebind_var[Effect[NoneType, MerError[E], R]](
                                eff^
                            )
    _ = session^
    var c: EffectConstruction[MerError[E], R]
    try:
        c = req.effect_construction[E]()
    except mem_err:
        return Effect[NoneType, MerError[E], R].refused(
            mem_err^, _mer_on_memory[E]
        )
    return mer_deny_websocket[E, R](c)


def try_dispatch_bound_static_or_i18n[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    R: HasAsgiRequest & HasAsgiPayloadMemory & Deinitable,
](
    scope: AsgiScope,
    c: EffectConstruction[MerError[E], R],
) -> Optional[
    Effect[NoneType, MerError[E], R]
]:
    """Auto-dispatch active `ACTION_STATIC_VIEW` / `ACTION_LOCALES` targets conforming to
    `MerStaticAssetSource` / `MerLocaleBundleSource`. Compiles to a no-op when none exist.
    """
    validate_committed_config[Cfg.ActionsType, Cfg.ExtensionsMask]()
    comptime flat = TypeList[
        Trait=MerActionSpec, Cfg.ActionsType.flat_types()
    ]()
    comptime resolved = resolve_conflicts[Cfg.ActionsType]()
    comptime for i in range(len(flat)):
        comptime if flat[i].Kind == ACTION_STATIC_VIEW:
            comptime if resolved.is_active(i):
                comptime Target = flat[i].TargetType
                comptime if conforms_to(Target, MerStaticAssetSource):
                    var maybe = Target.try_serve[E, R](scope, c)
                    if maybe:
                        return maybe^
        elif flat[i].Kind == ACTION_LOCALES:
            comptime if resolved.is_active(i):
                comptime Target = flat[i].TargetType
                comptime if conforms_to(Target, MerLocaleBundleSource):
                    var maybe = Target.try_serve[E, R](scope, c)
                    if maybe:
                        return maybe^
    return None


# ---------------------------------------------------------------------------
# 3. Core Compiled & Configured View Dispatchers (`MAIN`)
# ---------------------------------------------------------------------------


def dispatch_compiled_main[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](
    dispatch: MerCompiledDispatch[R],
    mut req: MerRequest[R],
) -> Effect[
    MerResponse, MerError[E], R
]:
    """Dispatch `req` through a startup-compiled `MerCompiledDispatch[R]` without rebuilding
    `MerUrlDispatcher`, `MerMultiView`, or `MerSubscriberRegistry`.
    """
    validate_committed_config[Cfg.ActionsType, Cfg.ExtensionsMask]()
    if req.matched_route_name().byte_length() == 0 and not Bool(
        req.matched_route_id()
    ):
        var match_res = dispatch.url_dispatcher.dispatch_request(req)
        if match_res.method_not_allowed:
            return req.http_error[MerResponse, E](
                route_not_allowed_error(match_res)
            )
    var sel: MerMultiViewSelection
    try:
        sel = dispatch.multi_view.select_view(
            req, req.matched_route_name(), String("*"), req.view_name
        )
    except asgi_err:
        return req.fail[MerResponse, E](MerError[E].from_asgi(asgi_err))
    if not sel.matched:
        return req.http_error[MerResponse, E](sel.to_http_error())
    return dispatch_bound_view_by_id[Cfg, E, R](
        sel.view_id, req, dispatch.max_render_bytes, dispatch.subscribers
    )


def dispatch_configured_main[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    MaxRenderBytes: Int = 0,
    MaxProblemBytes: Int = 0,
](mut req: MerRequest[R]) -> Effect[MerResponse, MerError[E], R]:
    """Core `MerHandler[E, R]` view dispatcher: runs `MerMultiView` selection on
    `(req.matched_route_name(), "*", req.view_name)` (handling `405` + `Allow`, `406`, `404`)
    and invokes `dispatch_bound_view_by_id[Cfg, E, R]`.

    Pass `MaxRenderBytes == 0` / `MaxProblemBytes == 0` to read exact runtime limits
    from `req.max_render_bytes` / `req.max_problem_bytes` (validated strictly `> 0`).
    """
    validate_committed_config[Cfg.ActionsType, Cfg.ExtensionsMask]()
    comptime assert (
        MaxRenderBytes >= 0
    ), "MaxRenderBytes must be >= 0 (0 reads runtime req.max_render_bytes)"
    comptime assert (
        MaxProblemBytes >= 0
    ), "MaxProblemBytes must be >= 0 (0 reads runtime req.max_problem_bytes)"
    var effective_render_bytes = (
        MaxRenderBytes if MaxRenderBytes > 0 else req.max_render_bytes
    )
    if effective_render_bytes <= 0:
        return req.fail[MerResponse, E](
            MerError[E].config(
                String(
                    "dispatch_configured_main requires positive MaxRenderBytes"
                    " or req.max_render_bytes"
                )
            )
        )

    if req.matched_route_name().byte_length() == 0 and not Bool(
        req.matched_route_id()
    ):
        try:
            var url_disp = MerUrlDispatcher.from_config[Cfg, E]()
            var match_res = url_disp.dispatch_request(req)
            if match_res.method_not_allowed:
                return req.http_error[MerResponse, E](
                    route_not_allowed_error(match_res)
                )
        except cfg_err:
            return req.fail[MerResponse, E](cfg_err^)

    var mv = MerMultiView.from_config[Cfg]()
    var sel: MerMultiViewSelection
    try:
        sel = mv.select_view(
            req, req.matched_route_name(), String("*"), req.view_name
        )
    except asgi_err:
        return req.fail[MerResponse, E](MerError[E].from_asgi(asgi_err))
    if not sel.matched:
        return req.http_error[MerResponse, E](sel.to_http_error())

    var subs: MerSubscriberRegistry[R]
    comptime if has_active_subscribers_for_event[
        Cfg.ActionsType, EVENT_BEFORE_RENDER
    ]():
        subs = build_configured_subscribers[Cfg, R]()
    else:
        subs = MerSubscriberRegistry[R]()
    return dispatch_bound_view_by_id[Cfg, E, R](
        sel.view_id, req, effective_render_bytes, subs
    )


# ---------------------------------------------------------------------------
# 4. Pure `comptime` Topological Tween + `EXCVIEW` Execution Plan
# ---------------------------------------------------------------------------

# Sentinel emitted at `TWEEN_EXCVIEW`'s exact topological position in `_TweenPlan`.
comptime _EXCVIEW_SENTINEL_IDX: Int = -2


struct _TweenPlan[N: Int](Copyable, Movable):
    """Exact compile-time step sequence interleaving `N` user tweens with `EXCVIEW`.
    """

    comptime SlotCount: Int = Self.N + 1

    var step_count: Int
    var step_action_indices: Array[Int, Self.SlotCount]

    def __init__(
        out self,
        step_count: Int,
        var step_action_indices: Array[Int, Self.SlotCount],
    ):
        self.step_count = step_count
        self.step_action_indices = step_action_indices^

    def __init__(out self, *, copy: Self):
        self.step_count = copy.step_count
        self.step_action_indices = copy.step_action_indices.copy()


def _tween_slice_matches(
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


def _find_tween_node[
    V: Int
](
    names: Array[StaticString, V], src: StaticString, start: Int, end: Int
) -> Int:
    for idx in range(V):
        if _tween_slice_matches(src, start, end, names[idx]):
            return idx
    return -1


def _add_tween_edges[
    V: Int
](
    mut adj: Array[Bool, V * V],
    names: Array[StaticString, V],
    user_node: Int,
    spec: StaticString,
    is_over: Bool,
):
    var raw = spec.as_bytes()
    var n = len(raw)
    if n == 0:
        return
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
            var target = _find_tween_node[V](names, spec, s, e)
            if target >= 0:
                if is_over:
                    adj[user_node * V + target] = True
                else:
                    adj[target * V + user_node] = True
        pos = comma + 1


def _collect_active_tweens[
    Actions: ActionList, Count: Int
]() -> Array[TopoItem, Count]:
    comptime flat = TypeList[Trait=MerActionSpec, Actions.flat_types()]()
    comptime resolved = resolve_conflicts[Actions]()
    var items = Array[TopoItem, Count](
        fill=TopoItem(StaticString(""), StaticString(""), StaticString(""), -1)
    )
    var idx = 0
    comptime for i in range(len(flat)):
        comptime if flat[i].Kind == ACTION_TWEEN:
            comptime if resolved.is_active(i):
                items[idx] = TopoItem(
                    flat[i].Name, flat[i].OverAnchor, flat[i].UnderAnchor, i
                )
                idx += 1
    return items^


def _compute_tween_plan[
    Actions: ActionList
]() -> _TweenPlan[count_active_actions_of_kind[Actions, ACTION_TWEEN]()]:
    """Compute the exact Pyramid topological step sequence interleaving all active user
    tweens with `TWEEN_EXCVIEW` using Kahn's algorithm with Pyramid front-insert tie-breaking.
    """
    assert_valid_tweens[Actions]()
    comptime n = count_active_actions_of_kind[Actions, ACTION_TWEEN]()
    comptime SlotCount = n + 1
    comptime if n == 0:
        return _TweenPlan[n](
            1, Array[Int, SlotCount](fill=_EXCVIEW_SENTINEL_IDX)
        )
    else:
        comptime V = 3 + n
        var names = Array[StaticString, V](fill=StaticString(""))
        names[0] = TWEEN_INGRESS
        names[1] = TWEEN_EXCVIEW
        names[2] = TWEEN_MAIN

        var items = _collect_active_tweens[Actions, n]()
        for i in range(n):
            names[3 + i] = items[i].name

        var adj = Array[Bool, V * V](fill=False)
        adj[0 * V + 1] = True
        adj[1 * V + 2] = True

        for i in range(n):
            var u = 3 + i
            var has_over = len(items[i].over.as_bytes()) > 0
            var has_under = len(items[i].under.as_bytes()) > 0
            if not has_over and not has_under:
                adj[0 * V + u] = True
                adj[u * V + 2] = True
            else:
                if has_over:
                    _add_tween_edges[V](adj, names, u, items[i].over, True)
                if has_under:
                    _add_tween_edges[V](adj, names, u, items[i].under, False)
                if not has_under:
                    adj[0 * V + u] = True
                if not has_over:
                    adj[u * V + 2] = True

        var indegree = Array[Int, V](fill=0)
        for a in range(V):
            for b in range(V):
                if adj[a * V + b]:
                    indegree[b] += 1

        var roots = Array[Int, V](fill=-1)
        var root_len = 0
        for v in range(V):
            if indegree[v] == 0:
                roots[root_len] = v
                root_len += 1

        var out_steps = Array[Int, SlotCount](fill=-1)
        var step_count = 0
        while root_len > 0:
            var r = roots[0]
            for s in range(root_len - 1):
                roots[s] = roots[s + 1]
            root_len -= 1
            if r == 1:
                out_steps[step_count] = _EXCVIEW_SENTINEL_IDX
                step_count += 1
            elif r >= 3:
                out_steps[step_count] = items[r - 3].action_index
                step_count += 1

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

        return _TweenPlan[n](step_count, out_steps^)


# ---------------------------------------------------------------------------
# 5. Monomorphized `comptime` Pipeline (`INGRESS -> Tweens + EXCVIEW -> MAIN`)
# ---------------------------------------------------------------------------


def _configured_exception_resolver[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    MaxRenderBytes: Int = 0,
    MaxProblemBytes: Int = 0,
](mut exc_req: MerRequest[R], var err: MerError[E], mut env: R) -> Effect[
    MerResponse, MerError[E], R
]:
    """Error-path `EXCVIEW` resolver invoked ONLY when downstream fails with expected `MerError[E]`.

    Evaluates `MerExceptionDispatcher` (`append_slash=True` 301 redirect + bound custom
    exception/notfound/forbidden views) and falls back to RFC 9110 `Accept`-negotiated
    `default_negotiated_exception_response_effect` (redacting HTTP 500 details).
    """
    var effective_problem_bytes = (
        MaxProblemBytes if MaxProblemBytes > 0 else exc_req.max_problem_bytes
    )
    comptime has_custom_exc = (
        count_active_actions_of_kind[Cfg.ActionsType, ACTION_NOTFOUND_VIEW]()
        + count_active_actions_of_kind[Cfg.ActionsType, ACTION_FORBIDDEN_VIEW]()
        + count_active_actions_of_kind[Cfg.ActionsType, ACTION_EXCEPTION_VIEW]()
    ) > 0
    comptime if not has_custom_exc:
        return default_negotiated_exception_response_effect[E, R](
            exc_req, err^, effective_problem_bytes
        )
    else:
        var exc_disp = MerExceptionDispatcher.from_config[Cfg]()
        var url_disp: MerUrlDispatcher
        try:
            url_disp = MerUrlDispatcher.from_config[Cfg, E]()
        except cfg_err:
            _ = err^
            return exc_req.fail[MerResponse, E](cfg_err^)

        var match_res: MerExceptionMatch
        try:
            match_res = exc_disp.match_exception(err, exc_req, url_disp)
        except asgi_err:
            _ = err^
            return exc_req.fail[MerResponse, E](MerError[E].from_asgi(asgi_err))

        if case .some(ref loc) = match_res.append_slash_redirect:
            _ = err^
            var redir = MerResponse.redirect(
                loc.copy(), status_code=UInt16(301)
            ).set_header(String("location"), loc.copy())
            return exc_req.succeed[MerResponse, E](redir^)

        if match_res.matched:
            var effective_render_bytes = (
                MaxRenderBytes if MaxRenderBytes
                > 0 else exc_req.max_render_bytes
            )
            if effective_render_bytes <= 0:
                _ = err^
                return exc_req.fail[MerResponse, E](
                    MerError[E].config(
                        String(
                            "EXCVIEW requires positive MaxRenderBytes or"
                            " req.max_render_bytes"
                        )
                    )
                )
            var subs: MerSubscriberRegistry[R]
            comptime if has_active_subscribers_for_event[
                Cfg.ActionsType, EVENT_BEFORE_RENDER
            ]():
                subs = build_configured_subscribers[Cfg, R]()
            else:
                subs = MerSubscriberRegistry[R]()
            return dispatch_bound_exception_by_id[Cfg, E, R](
                match_res.handler_id,
                exc_req,
                err^,
                env,
                effective_render_bytes,
                subs,
            )

        return default_negotiated_exception_response_effect[E, R](
            exc_req, err^, effective_problem_bytes
        )


def _run_tween_step[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    MaxRenderBytes: Int,
    MaxProblemBytes: Int,
    StepIdx: Int,
](mut req: MerRequest[R]) -> Effect[MerResponse, MerError[E], R]:
    """Recursive `comptime` step unroller over `_compute_tween_plan[Cfg.ActionsType]()`.
    """
    comptime plan = _compute_tween_plan[Cfg.ActionsType]()
    comptime if StepIdx >= plan.step_count:
        return dispatch_configured_main[
            Cfg, E, R, MaxRenderBytes, MaxProblemBytes
        ](req)
    else:
        comptime step_act_idx = plan.step_action_indices[StepIdx]
        comptime if step_act_idx == _EXCVIEW_SENTINEL_IDX:
            return excview_tween_with_resolver[
                E,
                R,
                _configured_exception_resolver[
                    Cfg, E, R, MaxRenderBytes, MaxProblemBytes
                ],
            ](
                req,
                _run_tween_step[
                    Cfg, E, R, MaxRenderBytes, MaxProblemBytes, StepIdx + 1
                ],
            )
        else:
            comptime flat = TypeList[
                Trait=MerActionSpec, Cfg.ActionsType.flat_types()
            ]()
            comptime if step_act_idx >= 0 and step_act_idx < len(flat):
                comptime Target = flat[step_act_idx].TargetType
                comptime if conforms_to(Target, MerCallableTween):
                    comptime if Target.Env == R and Target.Err == E:
                        var next_fn: MerHandler[E, R] = _run_tween_step[
                            Cfg,
                            E,
                            R,
                            MaxRenderBytes,
                            MaxProblemBytes,
                            StepIdx + 1,
                        ]
                        var eff = Target.apply(
                            rebind[MerRequest[Target.Env]](req),
                            rebind[MerHandler[Target.Err, Target.Env]](next_fn),
                        )
                        return rebind_var[Effect[MerResponse, MerError[E], R]](
                            eff^
                        )
                    else:
                        return _run_tween_step[
                            Cfg,
                            E,
                            R,
                            MaxRenderBytes,
                            MaxProblemBytes,
                            StepIdx + 1,
                        ](req)
                else:
                    return _run_tween_step[
                        Cfg,
                        E,
                        R,
                        MaxRenderBytes,
                        MaxProblemBytes,
                        StepIdx + 1,
                    ](req)
            else:
                return _run_tween_step[
                    Cfg,
                    E,
                    R,
                    MaxRenderBytes,
                    MaxProblemBytes,
                    StepIdx + 1,
                ](req)


def dispatch_configured_pipeline[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    MaxRenderBytes: Int = 0,
    MaxProblemBytes: Int = 0,
](mut req: MerRequest[R]) -> Effect[MerResponse, MerError[E], R]:
    """Complete `comptime`-monomorphized Pyramid request pipeline for `Cfg`.

    Composes every topologically sorted `MerCallableTween` at its exact position relative
    to `EXCVIEW` (automatic `append_slash=True` + bound exception/notfound/forbidden views
    + RFC 9457 fallback) around `dispatch_configured_main` with zero vtables.

    Pass `MaxRenderBytes == 0` / `MaxProblemBytes == 0` to use exact runtime bounds carried
    on `req.max_render_bytes` / `req.max_problem_bytes` (e.g. from `MerResolvedPlan`).
    """
    validate_committed_config[Cfg.ActionsType, Cfg.ExtensionsMask]()
    comptime assert (
        MaxRenderBytes >= 0
    ), "MaxRenderBytes must be >= 0 (0 reads runtime req.max_render_bytes)"
    comptime assert (
        MaxProblemBytes >= 0
    ), "MaxProblemBytes must be >= 0 (0 reads runtime req.max_problem_bytes)"
    return _run_tween_step[Cfg, E, R, MaxRenderBytes, MaxProblemBytes, 0](req)
