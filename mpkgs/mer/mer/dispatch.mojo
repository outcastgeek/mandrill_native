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
from effect_server_web import ascii_lower_eq
from .acl import MerAclAce
from .config import (
    ACTION_DEFAULT_CSRF,
    ACTION_EXCEPTION_VIEW,
    ACTION_FORBIDDEN_VIEW,
    ACTION_LOCALES,
    ACTION_NOTFOUND_VIEW,
    ACTION_ROOT_FACTORY,
    ACTION_ROUTE,
    ACTION_SECURITY_POLICY,
    ACTION_STATIC_VIEW,
    ACTION_SUBSCRIBER,
    ACTION_TWEEN,
    ACTION_VIEW,
    ACTION_WEBSOCKET_VIEW,
    ACT_FLAG_EXEMPT_CSRF,
    ACT_FLAG_REQUIRE_CSRF,
    ActionList,
    MerActionSpec,
    MerConfigSpec,
    NO_PERMISSION_REQUIRED,
    TWEEN_EXCVIEW,
    TWEEN_INGRESS,
    TWEEN_MAIN,
    TopoItem,
    assert_valid_tweens,
    count_active_actions_of_kind,
    has_active_subscribers_for_event,
    resolve_conflicts,
    static_str_eq,
    validate_committed_config,
)
from .events import EVENT_BEFORE_RENDER, MerSubscriberRegistry
from .http import (
    HttpError,
    MER_ERR_CONFIG,
    MER_ERR_CSRF,
    MER_ERR_FORBIDDEN,
    MER_ERR_NOT_FOUND,
    MER_ERR_RENDERER,
    MerError,
    MerRequest,
    MerResponse,
    MerResponseDraft,
)
from .http.response import _mer_on_memory
from .routing import MerUrlDispatcher, route_not_allowed_error
from .security import (
    DEFAULT_CSRF_HEADER,
    DefaultCsrfOptions,
    IdentitySecurityPolicy,
    MerCallableSecurityPolicy,
    MerPermissionResult,
    MerSecurityPolicy,
    check_csrf_origin,
    verify_csrf_or_raise,
)
from .traversal import (
    AclProvider,
    EffectTraversable,
    Locatable,
    MerEffectCallableRootFactory,
    MerSyncCallableRootFactory,
    RootFactory,
    SyncTraversable,
    TraversalResult,
    VH_ROOT_HEADER,
    extract_hybrid_traverse_path_from_request,
    traverse_effect_owned,
    traverse_sync,
)
from .traversal.traverser import _clone_request_for_traversal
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
    @inline(.always)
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
# 3. Automatic RootFactory Traversal, SecurityPolicy ACL, and CSRF Helpers
# ---------------------------------------------------------------------------


def _active_singleton_action_index[
    Actions: ActionList, TargetKind: Int
]() -> Int:
    """Return the flat index of the single active action with `Kind == TargetKind`, or `-1`.
    """
    comptime flat = TypeList[Trait=MerActionSpec, Actions.flat_types()]()
    comptime resolved = resolve_conflicts[Actions]()
    comptime for i in range(len(flat)):
        comptime if flat[i].Kind == TargetKind:
            comptime if resolved.is_active(i):
                return i
    return -1


def _default_csrf_required[Actions: ActionList]() -> Bool:
    """Return True iff an active `ACTION_DEFAULT_CSRF` enables `ACT_FLAG_REQUIRE_CSRF`.
    """
    comptime idx = _active_singleton_action_index[
        Actions, ACTION_DEFAULT_CSRF
    ]()
    comptime if idx < 0:
        return False
    else:
        comptime flat = TypeList[Trait=MerActionSpec, Actions.flat_types()]()
        return (flat[idx].Flags & ACT_FLAG_REQUIRE_CSRF) != UInt32(0)


def _has_any_active_view_permission[Actions: ActionList]() -> Bool:
    """Return True iff any active `ACTION_VIEW` declares an effective permission.
    """
    comptime flat = TypeList[Trait=MerActionSpec, Actions.flat_types()]()
    comptime resolved = resolve_conflicts[Actions]()
    comptime for i in range(len(flat)):
        comptime if flat[i].Kind == ACTION_VIEW:
            comptime if resolved.is_active(i):
                comptime perm = flat[i].Permission
                comptime if len(perm.as_bytes()) > 0 and not static_str_eq(
                    perm, NO_PERMISSION_REQUIRED
                ):
                    return True
    return False


def _has_any_active_view_csrf[Actions: ActionList]() -> Bool:
    """Return True iff any active `ACTION_VIEW` has CSRF enforcement enabled."""
    comptime default_csrf = _default_csrf_required[Actions]()
    comptime flat = TypeList[Trait=MerActionSpec, Actions.flat_types()]()
    comptime resolved = resolve_conflicts[Actions]()
    comptime for i in range(len(flat)):
        comptime if flat[i].Kind == ACTION_VIEW:
            comptime if resolved.is_active(i):
                comptime req_csrf = (
                    (flat[i].Flags & ACT_FLAG_REQUIRE_CSRF) != UInt32(0)
                    or default_csrf
                ) and ((flat[i].Flags & ACT_FLAG_EXEMPT_CSRF) == UInt32(0))
                comptime if req_csrf:
                    return True
    return False


def _build_subs_if_configured[
    Cfg: MerConfigSpec,
    R: HasMemory & Deinitable,
]() -> MerSubscriberRegistry[R]:
    comptime if has_active_subscribers_for_event[
        Cfg.ActionsType, EVENT_BEFORE_RENDER
    ]():
        return build_configured_subscribers[Cfg, R]()
    else:
        return MerSubscriberRegistry[R]()


def _effective_context_kind[
    R: HasMemory & Deinitable
](req: MerRequest[R]) -> String:
    if req.context_type_name.byte_length() > 0:
        return req.context_type_name.copy()
    return String("*")


def _lift_traversal_error[
    E: Movable & Deinitable
](var err: MerError[NoneType]) -> MerError[E]:
    """Losslessly widen a `MerError[NoneType]` from `MerSyncCallableRootFactory` into `MerError[E]`.
    """
    comptime if E == NoneType:
        return rebind_var[MerError[E]](err^)
    else:
        if err.is_http():
            var opt_http = err^.take_http_error()
            if opt_http:
                return MerError[E].http(opt_http.take())
            return MerError[E].traversal_failed(
                String("missing HttpError payload")
            )
        if err.is_asgi():
            if case .some(asgi_err) = err.asgi_error():
                return MerError[E].from_asgi(asgi_err)
        if err.is_memory():
            if case .some(mem_err) = err.memory_error():
                return MerError[E].from_memory(mem_err)
        if err.is_budget():
            if case .some(bud_err) = err.budget_error():
                return MerError[E].from_budget(bud_err)
        if err.is_web():
            if case .some(web_err) = err.web_error():
                return MerError[E].from_web(web_err)
        var kind = err.kind()
        var detail = err.detail_message()
        if kind == MER_ERR_CONFIG:
            return MerError[E].config(detail)
        if kind == MER_ERR_CSRF:
            return MerError[E].csrf_rejected(detail)
        if kind == MER_ERR_FORBIDDEN:
            return MerError[E].forbidden(detail)
        if kind == MER_ERR_NOT_FOUND:
            return MerError[E].not_found(detail)
        if kind == MER_ERR_RENDERER:
            return MerError[E].renderer_failed(detail)
        return MerError[E].traversal_failed(detail)


def _active_view_permission[Cfg: MerConfigSpec](view_id: Int) -> String:
    """Return the effective permission string for the active `ACTION_VIEW` at `view_id`, or `""`.
    """
    comptime flat = TypeList[
        Trait=MerActionSpec, Cfg.ActionsType.flat_types()
    ]()
    comptime resolved = resolve_conflicts[Cfg.ActionsType]()
    var cur_id = 0
    comptime for i in range(len(flat)):
        comptime if flat[i].Kind == ACTION_VIEW:
            comptime if resolved.is_active(i):
                if cur_id == view_id:
                    comptime perm = flat[i].Permission
                    comptime if len(perm.as_bytes()) > 0 and not static_str_eq(
                        perm, NO_PERMISSION_REQUIRED
                    ):
                        return String(perm)
                    return String("")
                cur_id += 1
    return String("")


def _active_view_flags[Cfg: MerConfigSpec](view_id: Int) -> UInt32:
    """Return `Flags` for the active `ACTION_VIEW` at `view_id`."""
    comptime flat = TypeList[
        Trait=MerActionSpec, Cfg.ActionsType.flat_types()
    ]()
    comptime resolved = resolve_conflicts[Cfg.ActionsType]()
    var cur_id = 0
    comptime for i in range(len(flat)):
        comptime if flat[i].Kind == ACTION_VIEW:
            comptime if resolved.is_active(i):
                if cur_id == view_id:
                    return flat[i].Flags
                cur_id += 1
    return UInt32(0)


def _is_unsafe_csrf_method(method: String) -> Bool:
    var b = method.as_bytes()
    return (
        ascii_lower_eq(b, "post")
        or ascii_lower_eq(b, "put")
        or ascii_lower_eq(b, "patch")
        or ascii_lower_eq(b, "delete")
    )


def _is_form_urlencoded_content_type(ct: Optional[String]) -> Bool:
    if case .some(ref raw_ct) = ct:
        var b = raw_ct.as_bytes()
        var s = 0
        var e = len(b)
        for i in range(e):
            if b[i] == UInt8(ord(";")):
                e = i
                break
        while s < e and (b[s] == UInt8(32) or b[s] == UInt8(9)):
            s += 1
        while e > s and (b[e - 1] == UInt8(32) or b[e - 1] == UInt8(9)):
            e -= 1
        return ascii_lower_eq(b[s:e], "application/x-www-form-urlencoded")
    return False


def _enforce_csrf_if_required[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](req: MerRequest[R], view_flags: UInt32) raises MerError[E]:
    """Enforce automatic Pyramid CSRF checks on unsafe HTTP methods without consuming live
    `application/x-www-form-urlencoded` ASGI bodies prior to view execution.
    """
    comptime if not _has_any_active_view_csrf[Cfg.ActionsType]():
        _ = req.is_live()
        _ = view_flags
        return
    else:
        comptime default_csrf = _default_csrf_required[Cfg.ActionsType]()
        var requires_csrf = (
            (view_flags & ACT_FLAG_REQUIRE_CSRF) != UInt32(0) or default_csrf
        ) and ((view_flags & ACT_FLAG_EXEMPT_CSRF) == UInt32(0))
        if not requires_csrf:
            return
        if not _is_unsafe_csrf_method(req.method()):
            return
        var opts = DefaultCsrfOptions()
        if case .some(ref expected) = req.expected_csrf_token:
            var has_csrf_header = False
            if case .some(ref hdr_val) = req.header(DEFAULT_CSRF_HEADER):
                if hdr_val.byte_length() > 0:
                    has_csrf_header = True
            if has_csrf_header or not _is_form_urlencoded_content_type(
                req.content_type()
            ):
                verify_csrf_or_raise[E, R](req, expected, opts)
            else:
                var origin_res = check_csrf_origin(req, opts)
                if not origin_res.ok:
                    raise MerError[E].csrf_rejected(origin_res.reason)
        else:
            var origin_res = check_csrf_origin(req, opts)
            if not origin_res.ok:
                raise MerError[E].csrf_rejected(origin_res.reason)


def _has_callable_security_policy[
    Cfg: MerConfigSpec,
    R: HasMemory & Deinitable,
]() -> Bool:
    comptime pol_idx = _active_singleton_action_index[
        Cfg.ActionsType, ACTION_SECURITY_POLICY
    ]()
    comptime if pol_idx >= 0:
        comptime flat = TypeList[
            Trait=MerActionSpec, Cfg.ActionsType.flat_types()
        ]()
        comptime PolTarget = flat[pol_idx].TargetType
        comptime if conforms_to(PolTarget, MerCallableSecurityPolicy):
            comptime if PolTarget.Env == R:
                return True
    return False


def _invoke_callable_security_policy[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](mut req: MerRequest[R], permission: String) -> Effect[
    MerPermissionResult, MerError[E], R
]:
    comptime pol_idx = _active_singleton_action_index[
        Cfg.ActionsType, ACTION_SECURITY_POLICY
    ]()
    comptime if pol_idx >= 0:
        comptime flat = TypeList[
            Trait=MerActionSpec, Cfg.ActionsType.flat_types()
        ]()
        comptime PolTarget = flat[pol_idx].TargetType
        comptime if conforms_to(PolTarget, MerCallableSecurityPolicy):
            comptime if PolTarget.Env == R:
                var eff = PolTarget.check_permission[E](
                    rebind[MerRequest[PolTarget.Env]](req),
                    permission,
                )
                return rebind_var[Effect[MerPermissionResult, MerError[E], R]](
                    eff^
                )
    return req.succeed[MerPermissionResult, E](MerPermissionResult.Allowed())


def _check_sync_security_policy[
    Cfg: MerConfigSpec,
    R: HasMemory & Deinitable,
](req: MerRequest[R], permission: String) -> Optional[HttpError]:
    """Evaluate an active synchronous `ACTION_SECURITY_POLICY` (`IdentitySecurityPolicy` or
    `Defaultable` `MerSecurityPolicy`) against `req.context_acl_lineage`.
    """
    comptime pol_idx = _active_singleton_action_index[
        Cfg.ActionsType, ACTION_SECURITY_POLICY
    ]()
    comptime if pol_idx >= 0:
        comptime flat = TypeList[
            Trait=MerActionSpec, Cfg.ActionsType.flat_types()
        ]()
        comptime PolTarget = flat[pol_idx].TargetType
        comptime if conforms_to(PolTarget, MerCallableSecurityPolicy):
            return HttpError.forbidden(
                String("security policy Env does not match app R")
            )
        elif PolTarget == IdentitySecurityPolicy[R]:
            var pol = IdentitySecurityPolicy[R]()
            var res = pol.permits(req, req.context_acl_lineage, permission)
            if res.is_denied():
                return HttpError.forbidden(res.msg)
        elif conforms_to(PolTarget, MerSecurityPolicy) and conforms_to(
            PolTarget, Defaultable
        ):
            comptime if PolTarget.Env == R:
                var pol = PolTarget()
                var res = pol.permits(
                    rebind[MerRequest[PolTarget.Env]](req),
                    req.context_acl_lineage,
                    permission,
                )
                if res.is_denied():
                    return HttpError.forbidden(res.msg)
            else:
                return HttpError.forbidden(
                    String("security policy Env does not match app R")
                )
    return None


def _merge_response_draft_cap(
    draft: MerResponseDraft, var resp: MerResponse
) -> MerResponse:
    if draft.is_empty():
        return resp^
    return resp^.merge_draft(draft)


def _invoke_view_and_merge_draft[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](
    view_id: Int,
    mut owned_req: MerRequest[R],
    max_render_bytes: Int,
    subs: MerSubscriberRegistry[R],
) -> Effect[MerResponse, MerError[E], R]:
    """Invoke the bound view at `view_id` on an owned `MerRequest[R]` and merge any staged
    `owned_req.response` draft onto the resulting `MerResponse`.
    """
    var view_eff = dispatch_bound_view_by_id[Cfg, E, R](
        view_id, owned_req, max_render_bytes, subs
    )
    if owned_req.response.is_empty():
        return view_eff^
    var draft = owned_req.response.copy()
    var c: EffectConstruction[MerError[E], R]
    try:
        c = owned_req.effect_construction[E]()
    except mem_err:
        _ = view_eff^
        return Effect[MerResponse, MerError[E], R].refused(
            mem_err^, _mer_on_memory[E]
        )
    return view_eff^.map_with_storage[
        MerResponseDraft, MerResponse, _merge_response_draft_cap
    ](c, draft^)


struct _PostTraversalCap[R: HasMemory & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var max_render_bytes: Int
    var subs: MerSubscriberRegistry[Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        require_owned_capture[Self.R]()
        MerSubscriberRegistry[Self.R].audit_capture()

    def __init__(
        out self,
        max_render_bytes: Int,
        var subs: MerSubscriberRegistry[Self.R],
    ):
        self.max_render_bytes = max_render_bytes
        self.subs = subs^

    def into_parts(deinit self) -> Tuple[Int, MerSubscriberRegistry[Self.R]]:
        return (self.max_render_bytes, self.subs^)


struct _RootTraverseCap[R: HasMemory & Deinitable](
    Movable, UnsafeAuditedCapture
):
    var req: MerRequest[Self.R]
    var max_render_bytes: Int
    var subs: MerSubscriberRegistry[Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        MerRequest[Self.R].audit_capture()
        MerSubscriberRegistry[Self.R].audit_capture()

    def __init__(
        out self,
        var req: MerRequest[Self.R],
        max_render_bytes: Int,
        var subs: MerSubscriberRegistry[Self.R],
    ):
        self.req = req^
        self.max_render_bytes = max_render_bytes
        self.subs = subs^

    def into_parts(
        deinit self,
    ) -> Tuple[MerRequest[Self.R], Int, MerSubscriberRegistry[Self.R]]:
        return (self.req^, self.max_render_bytes, self.subs^)


struct _PostPermCap[R: HasMemory & Deinitable](Movable, UnsafeAuditedCapture):
    var req: MerRequest[Self.R]
    var view_id: Int
    var view_flags: UInt32
    var max_render_bytes: Int
    var subs: MerSubscriberRegistry[Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        MerRequest[Self.R].audit_capture()
        MerSubscriberRegistry[Self.R].audit_capture()

    def __init__(
        out self,
        var req: MerRequest[Self.R],
        view_id: Int,
        view_flags: UInt32,
        max_render_bytes: Int,
        var subs: MerSubscriberRegistry[Self.R],
    ):
        self.req = req^
        self.view_id = view_id
        self.view_flags = view_flags
        self.max_render_bytes = max_render_bytes
        self.subs = subs^

    def into_parts(
        deinit self,
    ) -> Tuple[
        MerRequest[Self.R], Int, UInt32, Int, MerSubscriberRegistry[Self.R]
    ]:
        return (
            self.req^,
            self.view_id,
            self.view_flags,
            self.max_render_bytes,
            self.subs^,
        )


def _after_perm_check[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](
    var cap: _PostPermCap[R],
    var perm_res: MerPermissionResult,
    mut env: R,
) -> Effect[MerResponse, MerError[E], R]:
    _ = env
    var owned_req, view_id, view_flags, max_render_bytes, subs = (
        cap^.into_parts()
    )
    if perm_res.is_denied():
        return owned_req.http_error[MerResponse, E](
            HttpError.forbidden(perm_res.msg)
        )
    comptime if _has_any_active_view_csrf[Cfg.ActionsType]():
        try:
            _enforce_csrf_if_required[Cfg, E, R](owned_req, view_flags)
        except csrf_err:
            return owned_req.fail[MerResponse, E](csrf_err^)
    else:
        _ = view_flags
    return _invoke_view_and_merge_draft[Cfg, E, R](
        view_id, owned_req, max_render_bytes, subs
    )


def _dispatch_selected_borrowed[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](
    view_id: Int,
    mut req: MerRequest[R],
    max_render_bytes: Int,
    subs: MerSubscriberRegistry[R],
) -> Effect[MerResponse, MerError[E], R]:
    comptime has_perms = _has_any_active_view_permission[Cfg.ActionsType]()
    comptime has_csrf = _has_any_active_view_csrf[Cfg.ActionsType]()

    comptime if has_perms:
        var perm = _active_view_permission[Cfg](view_id)
        if perm.byte_length() > 0:
            comptime if _has_callable_security_policy[Cfg, R]():
                var owned_req: MerRequest[R]
                var c: EffectConstruction[MerError[E], R]
                try:
                    owned_req = _clone_request_for_traversal(req)
                    c = owned_req.effect_construction[E]()
                except mem_err:
                    return Effect[MerResponse, MerError[E], R].refused(
                        mem_err^, _mer_on_memory[E]
                    )
                var perm_eff = _invoke_callable_security_policy[Cfg, E, R](
                    owned_req, perm
                )
                var view_flags: UInt32
                comptime if has_csrf:
                    view_flags = _active_view_flags[Cfg](view_id)
                else:
                    view_flags = UInt32(0)
                var cap = _PostPermCap[R](
                    owned_req^,
                    view_id,
                    view_flags,
                    max_render_bytes,
                    subs.copy(),
                )
                return perm_eff^.flat_map_once_with_storage[
                    _PostPermCap[R],
                    MerResponse,
                    _after_perm_check[Cfg, E, R],
                ](c, cap^)
            else:
                var maybe_denied = _check_sync_security_policy[Cfg, R](
                    req, perm
                )
                if case .some(ref http_err) = maybe_denied:
                    return req.http_error[MerResponse, E](http_err.copy())

    comptime if has_csrf:
        var view_flags = _active_view_flags[Cfg](view_id)
        try:
            _enforce_csrf_if_required[Cfg, E, R](req, view_flags)
        except csrf_err:
            return req.fail[MerResponse, E](csrf_err^)

    return dispatch_bound_view_by_id[Cfg, E, R](
        view_id, req, max_render_bytes, subs
    )


def _dispatch_selected_owned[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](
    view_id: Int,
    var owned_req: MerRequest[R],
    max_render_bytes: Int,
    var subs: MerSubscriberRegistry[R],
) -> Effect[MerResponse, MerError[E], R]:
    comptime has_perms = _has_any_active_view_permission[Cfg.ActionsType]()
    comptime has_csrf = _has_any_active_view_csrf[Cfg.ActionsType]()

    comptime if has_perms:
        var perm = _active_view_permission[Cfg](view_id)
        if perm.byte_length() > 0:
            comptime if _has_callable_security_policy[Cfg, R]():
                var c: EffectConstruction[MerError[E], R]
                try:
                    c = owned_req.effect_construction[E]()
                except mem_err:
                    return Effect[MerResponse, MerError[E], R].refused(
                        mem_err^, _mer_on_memory[E]
                    )
                var perm_eff = _invoke_callable_security_policy[Cfg, E, R](
                    owned_req, perm
                )
                var view_flags: UInt32
                comptime if has_csrf:
                    view_flags = _active_view_flags[Cfg](view_id)
                else:
                    view_flags = UInt32(0)
                var cap = _PostPermCap[R](
                    owned_req^,
                    view_id,
                    view_flags,
                    max_render_bytes,
                    subs^,
                )
                return perm_eff^.flat_map_once_with_storage[
                    _PostPermCap[R],
                    MerResponse,
                    _after_perm_check[Cfg, E, R],
                ](c, cap^)
            else:
                var maybe_denied = _check_sync_security_policy[Cfg, R](
                    owned_req, perm
                )
                if case .some(ref http_err) = maybe_denied:
                    return owned_req.http_error[MerResponse, E](http_err.copy())

    comptime if has_csrf:
        var view_flags = _active_view_flags[Cfg](view_id)
        try:
            _enforce_csrf_if_required[Cfg, E, R](owned_req, view_flags)
        except csrf_err:
            return owned_req.fail[MerResponse, E](csrf_err^)

    return _invoke_view_and_merge_draft[Cfg, E, R](
        view_id, owned_req, max_render_bytes, subs
    )


def _dispatch_owned_after_traversal[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](
    var traversed_req: MerRequest[R],
    max_render_bytes: Int,
    var subs: MerSubscriberRegistry[R],
) -> Effect[MerResponse, MerError[E], R]:
    var mv = MerMultiView.from_config[Cfg]()
    var sel: MerMultiViewSelection
    try:
        sel = mv.select_view(
            traversed_req,
            traversed_req.matched_route_name(),
            _effective_context_kind(traversed_req),
            traversed_req.view_name,
        )
    except asgi_err:
        return traversed_req.fail[MerResponse, E](
            MerError[E].from_asgi(asgi_err)
        )
    if not sel.matched:
        return traversed_req.http_error[MerResponse, E](sel.to_http_error())
    return _dispatch_selected_owned[Cfg, E, R](
        sel.view_id, traversed_req^, max_render_bytes, subs^
    )


def _after_traversal_dispatch[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](
    var cap: _PostTraversalCap[R],
    var traversed_req: MerRequest[R],
    mut env: R,
) -> Effect[MerResponse, MerError[E], R]:
    _ = env
    var max_render_bytes, subs = cap^.into_parts()
    return _dispatch_owned_after_traversal[Cfg, E, R](
        traversed_req^, max_render_bytes, subs^
    )


def _resolve_hybrid_traverse_path[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](req: MerRequest[R]) raises MerError[E] -> Optional[String]:
    var matched_route = req.matched_route_name()
    if matched_route.byte_length() == 0:
        return Optional[String](req.path())

    comptime flat = TypeList[
        Trait=MerActionSpec, Cfg.ActionsType.flat_types()
    ]()
    comptime resolved = resolve_conflicts[Cfg.ActionsType]()
    comptime for i in range(len(flat)):
        comptime if flat[i].Kind == ACTION_ROUTE:
            comptime if resolved.is_active(i):
                if matched_route == String(flat[i].RouteName):
                    return extract_hybrid_traverse_path_from_request[R, E](
                        flat[i].TraverseTemplate, req
                    )
    return extract_hybrid_traverse_path_from_request[R, E](
        StaticString(""), req
    )


def _apply_traversal_result_to_req[
    Res: Movable & Deinitable,
    R: HasMemory & Deinitable,
](result: TraversalResult[Res], mut req: MerRequest[R]):
    req.view_name = result.view_name.copy()
    req.subpath = result.subpath.copy()
    req.traversed = result.traversed.copy()
    req.virtual_root_path = result.virtual_root_path_string()
    req.set_context_acl_lineage(result.acl_lineage_child_to_root())


def _attach_root_acl_to_req[
    Res: AclProvider,
    R: HasMemory & Deinitable,
](root_res: Res, mut req: MerRequest[R]):
    var lineage = List[List[MerAclAce]]()
    lineage.append(root_res.resource_acl())
    req.set_context_acl_lineage(lineage^)


def _traverse_sync_made_root[
    Cfg: MerConfigSpec,
    Res: SyncTraversable & Locatable & AclProvider & Copyable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](
    var cap: _RootTraverseCap[R],
    var root_res: Res,
    mut env: R,
) -> Effect[
    MerResponse, MerError[E], R
]:
    _ = env
    var owned_req, max_render_bytes, subs = cap^.into_parts()
    var maybe_path: Optional[String]
    try:
        maybe_path = _resolve_hybrid_traverse_path[Cfg, E, R](owned_req)
    except err:
        return owned_req.fail[MerResponse, E](err^)

    if case .some(ref trav_path) = maybe_path:
        var vhm_root = String("")
        if case .some(ref vh) = owned_req.header(VH_ROOT_HEADER):
            vhm_root = vh.copy()
        try:
            var trav_res = traverse_sync[Res, E](
                root_res,
                trav_path,
                owned_req.construction_memory(),
                vhm_root,
            )
            _apply_traversal_result_to_req(trav_res, owned_req)
        except err:
            return owned_req.fail[MerResponse, E](err^)
    else:
        _attach_root_acl_to_req(root_res, owned_req)
    return _dispatch_owned_after_traversal[Cfg, E, R](
        owned_req^, max_render_bytes, subs^
    )


def _after_effect_traverse_pair[
    Cfg: MerConfigSpec,
    Res: EffectTraversable & Locatable & AclProvider & Copyable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](
    var cap: _PostTraversalCap[R],
    var pair: Tuple[TraversalResult[Res], MerRequest[Res.Env]],
    mut env: R,
) -> Effect[MerResponse, MerError[E], R]:
    _ = env
    var max_render_bytes, subs = cap^.into_parts()
    var trav_res, traversed_req = pair^
    _ = trav_res^
    return _dispatch_owned_after_traversal[Cfg, E, R](
        rebind_var[MerRequest[R]](traversed_req^),
        max_render_bytes,
        subs^,
    )


def _traverse_effect_made_root[
    Cfg: MerConfigSpec,
    Res: EffectTraversable & Locatable & AclProvider & Copyable,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](
    var cap: _RootTraverseCap[R],
    var root_res: Res,
    mut env: R,
) -> Effect[
    MerResponse, MerError[E], R
]:
    _ = env
    var owned_req, max_render_bytes, subs = cap^.into_parts()
    var maybe_path: Optional[String]
    try:
        maybe_path = _resolve_hybrid_traverse_path[Cfg, E, R](owned_req)
    except err:
        return owned_req.fail[MerResponse, E](err^)

    if case .some(ref trav_path) = maybe_path:
        comptime if Res.Env == R and Res.Err == E:
            var c: EffectConstruction[MerError[E], R]
            try:
                c = owned_req.effect_construction[E]()
            except mem_err:
                return Effect[MerResponse, MerError[E], R].refused(
                    mem_err^, _mer_on_memory[E]
                )
            var trav_eff_raw = traverse_effect_owned[Res](
                root_res,
                trav_path,
                rebind_var[MerRequest[Res.Env]](owned_req^),
            )
            var trav_eff = rebind_var[
                Effect[
                    Tuple[TraversalResult[Res], MerRequest[Res.Env]],
                    MerError[E],
                    R,
                ]
            ](trav_eff_raw^)
            var post_cap = _PostTraversalCap[R](max_render_bytes, subs^)
            return trav_eff^.flat_map_once_with_storage[
                _PostTraversalCap[R],
                MerResponse,
                _after_effect_traverse_pair[Cfg, Res, E, R],
            ](c, post_cap^)
        else:
            _attach_root_acl_to_req(root_res, owned_req)
            return _dispatch_owned_after_traversal[Cfg, E, R](
                owned_req^, max_render_bytes, subs^
            )
    else:
        _attach_root_acl_to_req(root_res, owned_req)
        return _dispatch_owned_after_traversal[Cfg, E, R](
            owned_req^, max_render_bytes, subs^
        )


def _has_async_root_factory[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
]() -> Bool:
    comptime idx = _active_singleton_action_index[
        Cfg.ActionsType, ACTION_ROOT_FACTORY
    ]()
    comptime if idx < 0:
        return False
    else:
        comptime flat = TypeList[
            Trait=MerActionSpec, Cfg.ActionsType.flat_types()
        ]()
        comptime FactoryTarget = flat[idx].TargetType
        comptime if conforms_to(FactoryTarget, MerEffectCallableRootFactory):
            comptime if FactoryTarget.Env == R and FactoryTarget.Err == E:
                return True
        elif conforms_to(FactoryTarget, MerSyncCallableRootFactory):
            return False
        elif conforms_to(FactoryTarget, RootFactory) and conforms_to(
            FactoryTarget, Defaultable
        ):
            comptime if FactoryTarget.Env == R and FactoryTarget.Err == E:
                comptime Res = FactoryTarget.Resource
                comptime if (
                    conforms_to(Res, SyncTraversable)
                    and conforms_to(Res, Locatable)
                    and conforms_to(Res, AclProvider)
                    and conforms_to(Res, Copyable)
                ):
                    return True
                elif (
                    conforms_to(Res, EffectTraversable)
                    and conforms_to(Res, Locatable)
                    and conforms_to(Res, AclProvider)
                    and conforms_to(Res, Copyable)
                ):
                    comptime if Res.Env == R and Res.Err == E:
                        return True
        return False


def _has_sync_root_factory[
    Cfg: MerConfigSpec,
    R: HasMemory & Deinitable,
]() -> Bool:
    comptime idx = _active_singleton_action_index[
        Cfg.ActionsType, ACTION_ROOT_FACTORY
    ]()
    comptime if idx < 0:
        return False
    else:
        comptime flat = TypeList[
            Trait=MerActionSpec, Cfg.ActionsType.flat_types()
        ]()
        comptime FactoryTarget = flat[idx].TargetType
        comptime if not conforms_to(
            FactoryTarget, MerEffectCallableRootFactory
        ) and conforms_to(FactoryTarget, MerSyncCallableRootFactory):
            comptime if FactoryTarget.Env == R:
                return True
        return False


def _run_sync_root_factory_if_configured[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](mut req: MerRequest[R]) raises MerError[E]:
    comptime idx = _active_singleton_action_index[
        Cfg.ActionsType, ACTION_ROOT_FACTORY
    ]()
    comptime if idx >= 0:
        comptime flat = TypeList[
            Trait=MerActionSpec, Cfg.ActionsType.flat_types()
        ]()
        comptime FactoryTarget = flat[idx].TargetType
        comptime if not conforms_to(
            FactoryTarget, MerEffectCallableRootFactory
        ) and conforms_to(FactoryTarget, MerSyncCallableRootFactory):
            comptime if FactoryTarget.Env == R:
                try:
                    FactoryTarget.traverse_request(
                        rebind[MerRequest[FactoryTarget.Env]](req)
                    )
                except err:
                    raise _lift_traversal_error[E](err^)


def _dispatch_via_async_root_factory[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
](
    req: MerRequest[R],
    max_render_bytes: Int,
    var subs: MerSubscriberRegistry[R],
) -> Effect[MerResponse, MerError[E], R]:
    comptime idx = _active_singleton_action_index[
        Cfg.ActionsType, ACTION_ROOT_FACTORY
    ]()
    comptime if idx < 0:
        return req.fail[MerResponse, E](
            MerError[E].config(String("no active root factory configured"))
        )
    else:
        comptime flat = TypeList[
            Trait=MerActionSpec, Cfg.ActionsType.flat_types()
        ]()
        comptime FactoryTarget = flat[idx].TargetType
        comptime if conforms_to(FactoryTarget, MerEffectCallableRootFactory):
            comptime if FactoryTarget.Env == R and FactoryTarget.Err == E:
                var owned_req: MerRequest[R]
                var c: EffectConstruction[MerError[E], R]
                try:
                    owned_req = _clone_request_for_traversal(req)
                    c = owned_req.effect_construction[E]()
                except mem_err:
                    return Effect[MerResponse, MerError[E], R].refused(
                        mem_err^, _mer_on_memory[E]
                    )
                var trav_eff_raw = FactoryTarget.traverse_request(
                    rebind_var[MerRequest[FactoryTarget.Env]](owned_req^)
                )
                var trav_eff = rebind_var[
                    Effect[MerRequest[R], MerError[E], R]
                ](trav_eff_raw^)
                var cap = _PostTraversalCap[R](max_render_bytes, subs^)
                return trav_eff^.flat_map_once_with_storage[
                    _PostTraversalCap[R],
                    MerResponse,
                    _after_traversal_dispatch[Cfg, E, R],
                ](c, cap^)
            else:
                return req.fail[MerResponse, E](
                    MerError[E].config(
                        String("root factory (E, R) does not match app (E, R)")
                    )
                )
        elif conforms_to(FactoryTarget, RootFactory) and conforms_to(
            FactoryTarget, Defaultable
        ):
            comptime if FactoryTarget.Env == R and FactoryTarget.Err == E:
                comptime Res = FactoryTarget.Resource
                comptime if (
                    conforms_to(Res, SyncTraversable)
                    and conforms_to(Res, Locatable)
                    and conforms_to(Res, AclProvider)
                    and conforms_to(Res, Copyable)
                ):
                    var owned_req: MerRequest[R]
                    var c: EffectConstruction[MerError[E], R]
                    try:
                        owned_req = _clone_request_for_traversal(req)
                        c = owned_req.effect_construction[E]()
                    except mem_err:
                        return Effect[MerResponse, MerError[E], R].refused(
                            mem_err^, _mer_on_memory[E]
                        )
                    var factory = FactoryTarget()
                    var root_eff_raw = factory.make_root(
                        rebind[MerRequest[FactoryTarget.Env]](owned_req)
                    )
                    var root_eff = rebind_var[Effect[Res, MerError[E], R]](
                        root_eff_raw^
                    )
                    var cap = _RootTraverseCap[R](
                        owned_req^, max_render_bytes, subs^
                    )
                    return root_eff^.flat_map_once_with_storage[
                        _RootTraverseCap[R],
                        MerResponse,
                        _traverse_sync_made_root[Cfg, Res, E, R],
                    ](c, cap^)
                elif (
                    conforms_to(Res, EffectTraversable)
                    and conforms_to(Res, Locatable)
                    and conforms_to(Res, AclProvider)
                    and conforms_to(Res, Copyable)
                ):
                    comptime if Res.Env == R and Res.Err == E:
                        var owned_req: MerRequest[R]
                        var c: EffectConstruction[MerError[E], R]
                        try:
                            owned_req = _clone_request_for_traversal(req)
                            c = owned_req.effect_construction[E]()
                        except mem_err:
                            return Effect[MerResponse, MerError[E], R].refused(
                                mem_err^, _mer_on_memory[E]
                            )
                        var factory = FactoryTarget()
                        var root_eff_raw = factory.make_root(
                            rebind[MerRequest[FactoryTarget.Env]](owned_req)
                        )
                        var root_eff = rebind_var[Effect[Res, MerError[E], R]](
                            root_eff_raw^
                        )
                        var cap = _RootTraverseCap[R](
                            owned_req^, max_render_bytes, subs^
                        )
                        return root_eff^.flat_map_once_with_storage[
                            _RootTraverseCap[R],
                            MerResponse,
                            _traverse_effect_made_root[Cfg, Res, E, R],
                        ](c, cap^)
                    else:
                        return req.fail[MerResponse, E](
                            MerError[E].config(
                                String(
                                    "traversable resource (E, R) does not"
                                    " match app (E, R)"
                                )
                            )
                        )
                else:
                    return req.fail[MerResponse, E](
                        MerError[E].config(
                            String("root factory resource is not traversable")
                        )
                    )
            else:
                return req.fail[MerResponse, E](
                    MerError[E].config(
                        String("root factory (E, R) does not match app (E, R)")
                    )
                )
        else:
            return req.fail[MerResponse, E](
                MerError[E].config(
                    String(
                        "root factory target does not conform to an async root"
                        " factory trait"
                    )
                )
            )


# ---------------------------------------------------------------------------
# 4. Core Compiled & Configured View Dispatchers (`MAIN`)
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
    """Dispatch `req` through a startup-compiled `MerCompiledDispatch[R]` executing URL
    dispatch, automatic `RootFactory` traversal, `MerMultiView` selection (with
    `req.context_type_name`), `SecurityPolicy` + ACL enforcement, CSRF validation, and
    bound view invocation (all `comptime if`-gated to 0 overhead when unconfigured).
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

    comptime if _has_async_root_factory[Cfg, E, R]():
        return _dispatch_via_async_root_factory[Cfg, E, R](
            req, dispatch.max_render_bytes, dispatch.subscribers.copy()
        )
    else:
        comptime if _has_sync_root_factory[Cfg, R]():
            try:
                _run_sync_root_factory_if_configured[Cfg, E, R](req)
            except trav_err:
                return req.fail[MerResponse, E](trav_err^)
        var sel: MerMultiViewSelection
        try:
            sel = dispatch.multi_view.select_view(
                req,
                req.matched_route_name(),
                _effective_context_kind(req),
                req.view_name,
            )
        except asgi_err:
            return req.fail[MerResponse, E](MerError[E].from_asgi(asgi_err))
        if not sel.matched:
            return req.http_error[MerResponse, E](sel.to_http_error())
        return _dispatch_selected_borrowed[Cfg, E, R](
            sel.view_id, req, dispatch.max_render_bytes, dispatch.subscribers
        )


def dispatch_configured_main[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    R: HasMemory & Deinitable,
    MaxRenderBytes: Int = 0,
    MaxProblemBytes: Int = 0,
](mut req: MerRequest[R]) -> Effect[MerResponse, MerError[E], R]:
    """Core `MerHandler[E, R]` view dispatcher: runs URL dispatch, automatic `RootFactory`
    traversal, `MerMultiView` selection on `(req.matched_route_name(), context_kind,
    req.view_name)` (handling `405` + `Allow`, `406`, `404`), automatic `SecurityPolicy` +
    ACL and CSRF enforcement, and invokes `dispatch_bound_view_by_id[Cfg, E, R]`.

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

    comptime if _has_async_root_factory[Cfg, E, R]():
        var subs = _build_subs_if_configured[Cfg, R]()
        return _dispatch_via_async_root_factory[Cfg, E, R](
            req, effective_render_bytes, subs^
        )
    else:
        comptime if _has_sync_root_factory[Cfg, R]():
            try:
                _run_sync_root_factory_if_configured[Cfg, E, R](req)
            except trav_err:
                return req.fail[MerResponse, E](trav_err^)

        var mv = MerMultiView.from_config[Cfg]()
        var sel: MerMultiViewSelection
        try:
            sel = mv.select_view(
                req,
                req.matched_route_name(),
                _effective_context_kind(req),
                req.view_name,
            )
        except asgi_err:
            return req.fail[MerResponse, E](MerError[E].from_asgi(asgi_err))
        if not sel.matched:
            return req.http_error[MerResponse, E](sel.to_http_error())

        var subs = _build_subs_if_configured[Cfg, R]()
        return _dispatch_selected_borrowed[Cfg, E, R](
            sel.view_id, req, effective_render_bytes, subs
        )


# ---------------------------------------------------------------------------
# 5. Pure `comptime` Topological Tween + `EXCVIEW` Execution Plan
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
# 6. Monomorphized `comptime` Pipeline (`INGRESS -> Tweens + EXCVIEW -> MAIN`)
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
