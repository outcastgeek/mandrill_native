"""Startup-once compiled dispatch (`MerCompiledDispatch`) and unified zero-vtable `comptime`
monomorphized Pyramid request pipeline (`dispatch_configured_pipeline`, `dispatch_compiled_main`,
`dispatch_configured_main`, `dispatch_bound_view_by_id`, `dispatch_bound_exception_by_id`,
`dispatch_bound_ws`, `try_dispatch_bound_static_or_i18n`) for `@mpkgs/mer` (`mer.dispatch`).

Unifies EVERY Pyramid stage inside ONE `Effect[A, E, R]` pipeline (`R: HasMerRequest & Deinitable`):
- Explicit (`set_explicit_tweens[...]`) OR topologically sorted implicit tweens (`MerCallableTween`
  and `MerTweenFactory`) with hard compile-time conformance checking (Proof #54 — zero silent skips).
- Lossless live-env `EXCVIEW` running directly on `env.mer_request()` (preserving live `AsgiScope`,
  CSP nonce, `ScopeIdentityGrant`, cookies, headers, matchdict, and locale).
- Single `MAIN` executing: URL dispatch (O(1) `EXT_ASGI_ROUTE_MATCH` fallback `MerUrlDispatcher`)
  + route `PredType`, configured `ACTION_LOCALE_NEGOTIATOR`, `NewRequest` subscribers,
  `BeforeTraversal` subscribers, per-route `FactoryType` / global `ACTION_ROOT_FACTORY` traversal,
  `ContextFound` subscribers, `MerMultiView` selection (real `ContextType` + `PredType`),
  comptime-sorted Pyramid View Derivers (`predicated -> secured [fail-closed] -> csrf
  [ProtectedRequestGrant] -> owrapped -> http_cached -> decorated -> [custom MerViewDeriver] ->
  rendered [BeforeRender] -> mapped`), live FIFO `response_callbacks`, and `NewResponse` subscribers.
- Enforced WebSocket `permission=` (inheriting `ACTION_DEFAULT_PERMISSION` unless
  `NO_PERMISSION_REQUIRED`, fail-closed) evaluated BEFORE accepting any WebSocket upgrade.
"""

from std.builtin.rebind import rebind, rebind_var
from std.collections import Array
from effect import Effect, EffectConstruction, HasMemory
from effect.core.capture import UnsafeAuditedCapture, require_owned_capture
from asgi import (
    AsgiConnection,
    AsgiScope,
    HasAsgiPayloadMemory,
    HasAsgiRequest,
    WsPhase,
)
from effect_server_web import ascii_lower_eq
from .acl import MerAclAce
from .config import (
    ACTION_DEFAULT_CSRF,
    ACTION_DEFAULT_PERMISSION,
    ACTION_DERIVER,
    ACTION_EXCEPTION_VIEW,
    ACTION_FORBIDDEN_VIEW,
    ACTION_LOCALES,
    ACTION_LOCALE_NEGOTIATOR,
    ACTION_NOTFOUND_VIEW,
    ACTION_ROOT_FACTORY,
    ACTION_ROUTE,
    ACTION_SECURITY_POLICY,
    ACTION_SESSION_FACTORY,
    ACTION_STATIC_VIEW,
    ACTION_SUBSCRIBER,
    ACTION_TWEEN,
    ACTION_VIEW,
    ACTION_WEBSOCKET_VIEW,
    ACT_FLAG_EXEMPT_CSRF,
    ACT_FLAG_REQUIRE_CSRF,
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
    EXPLICIT_TWEEN_EXCVIEW_SENTINEL,
    HasMerRequest,
    MerActionSpec,
    MerConfigSpec,
    NO_PERMISSION_REQUIRED,
    NoTarget,
    TWEEN_EXCVIEW,
    TWEEN_INGRESS,
    TWEEN_MAIN,
    TopoItem,
    assert_valid_derivers,
    assert_valid_explicit_tweens,
    assert_valid_tweens,
    count_active_actions_of_kind,
    env_effect_construction,
    env_fail,
    env_succeed,
    has_active_subscribers_for_event,
    has_explicit_tweens,
    resolve_conflicts,
    resolve_explicit_tweens,
    static_str_eq,
    validate_committed_config,
)
from .events import (
    BeforeTraversalEvent,
    ContextFoundEvent,
    EVENT_BEFORE_RENDER,
    MerBeforeRenderSubscriber,
    MerSubscriberRegistry,
    NewRequestEvent,
    NewResponseEvent,
    notify_configured_before_traversal,
    notify_configured_context_found,
    notify_configured_new_request,
    notify_configured_new_response,
)
from .http import (
    HttpError,
    MER_ERR_CONFIG,
    MER_ERR_CSRF,
    MER_ERR_FORBIDDEN,
    MER_ERR_IDENTITY,
    MER_ERR_NOT_FOUND,
    MER_ERR_RENDERER,
    MER_ERR_SQL,
    MerError,
    MerRequest,
    MerResponse,
    MerResponseDraft,
)
from .http.response import _mer_on_memory
from .i18n import LocaleNegotiator
from .routing import (
    MerRouteMatchResult,
    MerUrlDispatcher,
    RoutePredicate,
    route_not_allowed_error,
)
from .security import (
    DEFAULT_CSRF_HEADER,
    DefaultCsrfOptions,
    MerPermissionResult,
    MerSecurityPolicy,
    check_csrf_origin,
    verify_csrf_or_raise,
)
from .session import MerSession, MerSessionFactory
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
    assert_configured_tweens_valid,
    default_negotiated_exception_response_effect,
    excview_tween_with_resolver,
)
from .views import (
    HTTP_CACHE_DISABLED,
    MerBeforeRenderCallable,
    MerCallableExceptionView,
    MerCallableTween,
    MerCallableWsView,
    MerEffectCallableView,
    MerEnvEffectCallableView,
    MerEnvHandler,
    MerExceptionDispatcher,
    MerExceptionMatch,
    MerLocaleBundleSource,
    MerMultiView,
    MerMultiViewSelection,
    MerStaticAssetSource,
    MerSyncCallableExceptionView,
    MerSyncCallableView,
    MerTweenFactory,
    MerViewDecorator,
    MerViewDeriver,
    MerWebSocketSession,
    ViewPredicate,
    apply_http_cache_headers,
    mer_deny_websocket,
)


# ---------------------------------------------------------------------------
# 1. Configured Subscriber Builder & Startup-Once `MerCompiledDispatch`
# ---------------------------------------------------------------------------


def build_configured_subscribers[
    Cfg: MerConfigSpec,
]() -> MerSubscriberRegistry:
    """Build a `MerSubscriberRegistry` from all active bound `EVENT_BEFORE_RENDER` subscribers.
    """
    validate_committed_config[Cfg.ActionsType, Cfg.ExtensionsMask]()
    comptime flat = TypeList[
        Trait=MerActionSpec, Cfg.ActionsType.flat_types()
    ]()
    comptime resolved = resolve_conflicts[Cfg.ActionsType]()
    var subs = MerSubscriberRegistry()
    comptime for i in range(len(flat)):
        comptime if flat[i].Kind == ACTION_SUBSCRIBER:
            comptime if resolved.is_active(i):
                comptime Target = flat[i].TargetType
                comptime if flat[i].Flags == UInt32(EVENT_BEFORE_RENDER):
                    comptime if conforms_to(Target, MerBeforeRenderCallable):
                        subs.add_before_render(Target.fire)
                    elif conforms_to(Target, MerBeforeRenderSubscriber):
                        subs.add_before_render(Target.subscriber_fn())
    return subs^


struct MerCompiledDispatch(Movable, UnsafeAuditedCapture):
    """Startup-once compiled dispatch state for a validated `MerConfigSpec`.

    Unparameterized on `R`: constructed ONCE at server startup via
    `MerCompiledDispatch.from_config[Cfg, E](...)` and shared read-only across requests.
    """

    var url_dispatcher: MerUrlDispatcher
    var multi_view: MerMultiView
    var exceptions: MerExceptionDispatcher
    var subscribers: MerSubscriberRegistry
    var max_render_bytes: Int
    var max_problem_bytes: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        MerUrlDispatcher.audit_capture()
        MerMultiView.audit_capture()
        MerExceptionDispatcher.audit_capture()
        MerSubscriberRegistry.audit_capture()

    def __init__(
        out self,
        var url_dispatcher: MerUrlDispatcher,
        var multi_view: MerMultiView,
        var exceptions: MerExceptionDispatcher,
        var subscribers: MerSubscriberRegistry,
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
        var subs = build_configured_subscribers[Cfg]()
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


def _invoke_view_action_at[
    Cfg: MerConfigSpec,
    ActionIdx: Int,
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
](
    mut env: R,
    max_render_bytes: Int,
    subs: MerSubscriberRegistry,
) -> Effect[MerResponse, MerError[E], R]:
    """Invoke the bound `ACTION_VIEW` at compile-time flat index `ActionIdx`."""
    comptime flat = TypeList[
        Trait=MerActionSpec, Cfg.ActionsType.flat_types()
    ]()
    comptime Target = flat[ActionIdx].TargetType
    comptime if conforms_to(Target, MerEnvEffectCallableView):
        comptime assert Target.Env == R, (
            "ViewConfigError: bound env effect view Env does not match"
            " application environment R"
        )
        comptime assert Target.Err == E, (
            "ViewConfigError: bound env effect view Err does not match"
            " application error E"
        )
        var eff = Target.invoke_env_effect(
            rebind[Target.Env](env),
            max_render_bytes,
            subs,
        )
        return rebind_var[Effect[MerResponse, MerError[E], R]](eff^)
    elif conforms_to(Target, MerEffectCallableView):
        comptime assert Target.Env == R, (
            "ViewConfigError: bound effect view Env does not match application"
            " environment R"
        )
        comptime assert Target.Err == E, (
            "ViewConfigError: bound effect view Err does not match application"
            " error E"
        )
        var req_copy: MerRequest
        try:
            req_copy = _clone_request_for_traversal(env.mer_request())
        except mem_err:
            return Effect[MerResponse, MerError[E], R].refused(
                mem_err^, _mer_on_memory[E]
            )
        var eff = Target.invoke_effect(
            req_copy,
            rebind[Target.Env](env),
            max_render_bytes,
            subs,
        )
        env.mer_request() = req_copy^
        return rebind_var[Effect[MerResponse, MerError[E], R]](eff^)
    elif conforms_to(Target, MerSyncCallableView):
        return Target.invoke_sync[E, R](
            env.mer_request(),
            max_render_bytes,
            subs,
        )
    else:
        return env_fail[MerResponse, E, R](
            env,
            MerError[E].config(
                String(
                    "view action target does not conform to a callable view"
                    " trait"
                )
            ),
        )


def dispatch_bound_view_by_id[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
](
    view_id: Int,
    mut env: R,
    max_render_bytes: Int,
    subs: MerSubscriberRegistry,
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
                    return _invoke_view_action_at[Cfg, i, E, R](
                        env, max_render_bytes, subs
                    )
                cur_id += 1
    return env_fail[MerResponse, E, R](
        env, MerError[E].http(HttpError.not_found())
    )


def dispatch_bound_exception_by_id[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
](
    handler_id: Int,
    mut env: R,
    var err: MerError[E],
    max_render_bytes: Int,
    subs: MerSubscriberRegistry,
) -> Effect[MerResponse, MerError[E], R]:
    """Invoke the active bound exception/notfound/forbidden view at `handler_id`
    directly against live `mut env` (preserving live `AsgiScope`, nonce, identity grant,
    cookies, headers, matchdict, and locale).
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
                            var req_copy: MerRequest
                            try:
                                req_copy = _clone_request_for_traversal(
                                    env.mer_request()
                                )
                            except mem_err:
                                return Effect[
                                    MerResponse, MerError[E], R
                                ].refused(mem_err^, _mer_on_memory[E])
                            var eff = Target.handle_exception(
                                req_copy,
                                rebind_var[MerError[Target.Err]](err^),
                                rebind[Target.Env](env),
                                max_render_bytes,
                                subs,
                            )
                            env.mer_request() = req_copy^
                            return rebind_var[
                                Effect[MerResponse, MerError[E], R]
                            ](eff^)
                        else:
                            return env_fail[MerResponse, E, R](env, err^)
                    elif conforms_to(Target, MerSyncCallableExceptionView):
                        return Target.handle_exception_sync[E, R](
                            env.mer_request(),
                            err^,
                            max_render_bytes,
                            subs,
                        )
                    else:
                        return env_fail[MerResponse, E, R](env, err^)
                cur_id += 1
    return env_fail[MerResponse, E, R](env, err^)


# ---------------------------------------------------------------------------
# 2b. Enforced WebSocket Dispatch (`permission=` Checked BEFORE Accept!)
# ---------------------------------------------------------------------------


struct _WsAuthGateCap(Movable, UnsafeAuditedCapture):
    var conn: AsgiConnection

    @staticmethod
    @inline(.always)
    def audit_capture():
        AsgiConnection.audit_capture()

    def __init__(out self, conn: AsgiConnection):
        self.conn = conn


def _after_ws_perm_check[
    Cfg: MerConfigSpec,
    WsActionIdx: Int,
    E: Movable & Deinitable,
    R: HasMerRequest & HasAsgiRequest & Deinitable,
](
    var cap: _WsAuthGateCap,
    var perm_res: MerPermissionResult,
    mut env: R,
) -> Effect[NoneType, MerError[E], R]:
    var c: EffectConstruction[MerError[E], R]
    try:
        c = env_effect_construction[E, R](env)
    except mem_err:
        return Effect[NoneType, MerError[E], R].refused(
            mem_err^, _mer_on_memory[E]
        )
    var session = MerWebSocketSession[WsPhase.connecting].begin(cap.conn)
    if perm_res.is_denied():
        return mer_deny_websocket[E, R](
            session^, c, code=UInt16(4403), reason=StaticString("Forbidden")
        )
    comptime flat = TypeList[
        Trait=MerActionSpec, Cfg.ActionsType.flat_types()
    ]()
    comptime Target = flat[WsActionIdx].TargetType
    comptime assert conforms_to(Target, MerCallableWsView), (
        "WebSocketConfigError: registered WebSocket view must conform to"
        " MerCallableWsView"
    )
    comptime assert Target.Env == R and Target.Err == E, (
        "WebSocketConfigError: registered WebSocket view (Env, Err) must match"
        " app (R, E)"
    )
    var req_copy: MerRequest
    try:
        req_copy = _clone_request_for_traversal(env.mer_request())
    except mem_err:
        session^.abort()
        return Effect[NoneType, MerError[E], R].refused(
            mem_err^, _mer_on_memory[E]
        )
    var eff = Target.invoke_ws(
        req_copy, rebind[Target.Env](env), session^
    )
    env.mer_request() = req_copy^
    return rebind_var[Effect[NoneType, MerError[E], R]](eff^)


def dispatch_bound_ws[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    R: HasMerRequest & HasAsgiRequest & Deinitable,
](mut env: R) -> Effect[NoneType, MerError[E], R]:
    """Dispatch a WebSocket scope to the matched route's bound `MerCallableWsView`,
    STRICTLY ENFORCING `permission=` (or `ACTION_DEFAULT_PERMISSION` unless
    `NO_PERMISSION_REQUIRED`, fail-closed!) BEFORE accepting any WebSocket upgrade.
    """
    validate_committed_config[Cfg.ActionsType, Cfg.ExtensionsMask]()
    var c: EffectConstruction[MerError[E], R]
    try:
        c = env_effect_construction[E, R](env)
    except mem_err:
        return Effect[NoneType, MerError[E], R].refused(
            mem_err^, _mer_on_memory[E]
        )
    var maybe_conn = env.asgi_connection()
    if not maybe_conn:
        return env_fail[NoneType, E, R](
            env, MerError[E].config(String("WebSocket dispatch without connection"))
        )
    var conn = maybe_conn.value()
    var matched_route = env.mer_request().matched_route_name()
    comptime flat = TypeList[
        Trait=MerActionSpec, Cfg.ActionsType.flat_types()
    ]()
    comptime resolved = resolve_conflicts[Cfg.ActionsType]()
    comptime default_perm = _active_default_permission[Cfg.ActionsType]()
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
                            comptime eff_perm = _effective_permission_static[
                                flat[i].Permission, default_perm
                            ]()
                            comptime if len(eff_perm.as_bytes()) > 0:
                                var perm_eff = _invoke_security_policy_permits[
                                    Cfg, E, R
                                ](env, String(eff_perm))
                                return perm_eff^.flat_map_once_with_storage[
                                    _WsAuthGateCap,
                                    NoneType,
                                    _after_ws_perm_check[Cfg, i, E, R],
                                ](c, _WsAuthGateCap(conn))
                            else:
                                var session = MerWebSocketSession[
                                    WsPhase.connecting
                                ].begin(conn)
                                var req_copy: MerRequest
                                try:
                                    req_copy = _clone_request_for_traversal(
                                        env.mer_request()
                                    )
                                except mem_err:
                                    session^.abort()
                                    return Effect[
                                        NoneType, MerError[E], R
                                    ].refused(mem_err^, _mer_on_memory[E])
                                var eff = Target.invoke_ws(
                                    req_copy,
                                    rebind[Target.Env](env),
                                    session^,
                                )
                                env.mer_request() = req_copy^
                                return rebind_var[
                                    Effect[NoneType, MerError[E], R]
                                ](eff^)
    var denied_session = MerWebSocketSession[WsPhase.connecting].begin(conn)
    return mer_deny_websocket[E, R](
        denied_session^, c, code=UInt16(4404), reason=StaticString("Not Found")
    )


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
# 3. Compile-Time Action Queries, Security (Fail-Closed), CSRF, Locale, & Predicates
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


def _active_default_permission[Actions: ActionList]() -> StaticString:
    """Return active `ACTION_DEFAULT_PERMISSION` string, or `""`."""
    comptime idx = _active_singleton_action_index[
        Actions, ACTION_DEFAULT_PERMISSION
    ]()
    comptime if idx < 0:
        return StaticString("")
    else:
        comptime flat = TypeList[Trait=MerActionSpec, Actions.flat_types()]()
        return flat[idx].Permission


def _effective_permission_static[
    ViewPerm: StaticString, DefaultPerm: StaticString
]() -> StaticString:
    """Resolve effective view/WS permission: explicit `ViewPerm` wins, `NO_PERMISSION_REQUIRED`
    opts out, empty inherits `DefaultPerm`."""
    comptime if static_str_eq(ViewPerm, NO_PERMISSION_REQUIRED):
        return StaticString("")
    elif len(ViewPerm.as_bytes()) > 0:
        return ViewPerm
    elif static_str_eq(DefaultPerm, NO_PERMISSION_REQUIRED):
        return StaticString("")
    else:
        return DefaultPerm


def _default_csrf_required[Actions: ActionList]() -> Bool:
    """Return True iff an active `ACTION_DEFAULT_CSRF` enables `ACT_FLAG_REQUIRE_CSRF`."""
    comptime idx = _active_singleton_action_index[
        Actions, ACTION_DEFAULT_CSRF
    ]()
    comptime if idx < 0:
        return False
    else:
        comptime flat = TypeList[Trait=MerActionSpec, Actions.flat_types()]()
        return (flat[idx].Flags & ACT_FLAG_REQUIRE_CSRF) != UInt32(0)


def _build_subs_if_configured[Cfg: MerConfigSpec]() -> MerSubscriberRegistry:
    comptime if has_active_subscribers_for_event[
        Cfg.ActionsType, EVENT_BEFORE_RENDER
    ]():
        return build_configured_subscribers[Cfg]()
    else:
        return MerSubscriberRegistry()


def _effective_context_kind(req: MerRequest) -> String:
    if req.context_type_name.byte_length() > 0:
        return req.context_type_name.copy()
    return String("*")


def _lift_traversal_error[
    E: Movable & Deinitable
](var err: MerError[NoneType]) -> MerError[E]:
    """Losslessly widen a `MerError[NoneType]` from `MerSyncCallableRootFactory` into `MerError[E]`."""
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
        if kind == MER_ERR_SQL:
            return MerError[E].config(detail)
        if kind == MER_ERR_IDENTITY:
            return MerError[E].forbidden(detail)
        return MerError[E].traversal_failed(detail)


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


def _enforce_csrf_for_flags[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    ViewFlags: UInt32,
](req: MerRequest) raises MerError[E]:
    """Enforce Pyramid CSRF verification honoring `ProtectedRequestGrant` first."""
    comptime default_csrf = _default_csrf_required[Cfg.ActionsType]()
    comptime requires_csrf = (
        (ViewFlags & ACT_FLAG_REQUIRE_CSRF) != UInt32(0) or default_csrf
    ) and ((ViewFlags & ACT_FLAG_EXEMPT_CSRF) == UInt32(0))
    comptime if not requires_csrf:
        _ = req.is_live()
        return
    else:
        if not _is_unsafe_csrf_method(req.method()):
            return
        # Honor unforgeable Rust `identity_rs` `ProtectedRequestGrant` directly!
        if req.antiforgery_verified():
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
                verify_csrf_or_raise[E](req, expected, opts)
            else:
                var origin_res = check_csrf_origin(req, opts)
                if not origin_res.ok:
                    raise MerError[E].csrf_rejected(origin_res.reason)
        else:
            var origin_res = check_csrf_origin(req, opts)
            if not origin_res.ok:
                raise MerError[E].csrf_rejected(origin_res.reason)


def _invoke_security_policy_permits[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
](
    mut env: R, permission: String
) -> Effect[MerPermissionResult, MerError[E], R]:
    """Evaluate active `ACTION_SECURITY_POLICY.permits(...)` — ALWAYS FAIL-CLOSED!

    Hard `comptime assert` rejects missing or non-conforming policies and `(Env, Err)`
    mismatches (eliminating every fail-OPEN path!).
    """
    comptime pol_idx = _active_singleton_action_index[
        Cfg.ActionsType, ACTION_SECURITY_POLICY
    ]()
    comptime assert pol_idx >= 0, (
        "SecurityPolicyError: view/WebSocket requires a permission, but no"
        " security policy was registered via set_security_policy[...]"
    )
    comptime flat = TypeList[
        Trait=MerActionSpec, Cfg.ActionsType.flat_types()
    ]()
    comptime PolTarget = flat[pol_idx].TargetType
    comptime assert conforms_to(PolTarget, MerSecurityPolicy), (
        "SecurityPolicyError: configured security policy must conform to"
        " MerSecurityPolicy"
    )
    comptime assert PolTarget.Env == R, (
        "SecurityPolicyError: configured MerSecurityPolicy.Env does not match"
        " application environment R"
    )
    comptime assert PolTarget.Err == E, (
        "SecurityPolicyError: configured MerSecurityPolicy.Err does not match"
        " application error E"
    )
    var acl_copy = env.mer_request().context_acl_lineage.copy()
    var eff = PolTarget.permits(
        rebind[PolTarget.Env](env),
        acl_copy,
        permission,
    )
    return rebind_var[Effect[MerPermissionResult, MerError[E], R]](eff^)


def _apply_configured_locale_negotiator[
    Cfg: MerConfigSpec
](mut req: MerRequest):
    """Run configured `ACTION_LOCALE_NEGOTIATOR` if registered and `req.locale_name` is unset."""
    comptime idx = _active_singleton_action_index[
        Cfg.ActionsType, ACTION_LOCALE_NEGOTIATOR
    ]()
    comptime if idx >= 0:
        comptime flat = TypeList[
            Trait=MerActionSpec, Cfg.ActionsType.flat_types()
        ]()
        comptime NegTarget = flat[idx].TargetType
        comptime if (
            conforms_to(NegTarget, LocaleNegotiator)
            and conforms_to(NegTarget, Defaultable)
            and conforms_to(NegTarget, Deinitable)
        ):
            if req.locale_name.byte_length() == 0:
                var neg = NegTarget()
                req.locale_name = neg.negotiate(req)


def _hydrate_configured_session[
    Cfg: MerConfigSpec,
    R: HasMerRequest & Deinitable,
](mut env: R):
    """Hydrate `env.mer_request_state()` from configured `ACTION_SESSION_FACTORY` if registered."""
    comptime idx = _active_singleton_action_index[
        Cfg.ActionsType, ACTION_SESSION_FACTORY
    ]()
    comptime if idx >= 0:
        comptime flat = TypeList[
            Trait=MerActionSpec, Cfg.ActionsType.flat_types()
        ]()
        comptime Fac = flat[idx].TargetType
        comptime if conforms_to(Fac, MerSessionFactory):
            var sess = Fac.load_session(env.mer_request())
            var count = len(sess._entries)
            for i in range(count):
                var entry = sess._entries[i].copy()
                env.mer_request_state().session_set(entry.key, entry.value)
            env.mer_request_state().session_dirty = False
            if sess.has_csrf_token() and not Bool(
                env.mer_request().expected_csrf_token
            ):
                env.mer_request().expected_csrf_token = sess.csrf_token()


def _save_configured_session[
    Cfg: MerConfigSpec,
    R: HasMerRequest & Deinitable,
](mut env: R, mut resp: MerResponse):
    """Persist dirty/invalidated session state via configured `ACTION_SESSION_FACTORY`."""
    comptime idx = _active_singleton_action_index[
        Cfg.ActionsType, ACTION_SESSION_FACTORY
    ]()
    comptime if idx >= 0:
        comptime flat = TypeList[
            Trait=MerActionSpec, Cfg.ActionsType.flat_types()
        ]()
        comptime Fac = flat[idx].TargetType
        comptime if conforms_to(Fac, MerSessionFactory):
            if env.has_request_state() and env.mer_request_state().session_dirty:
                var sess = MerSession(is_new=False)
                if env.mer_request_state().session_invalidated:
                    sess.invalidate()
                else:
                    var n = env.mer_request_state().session_entry_count()
                    for i in range(n):
                        var k, v = env.mer_request_state().session_entry_at(i)
                        sess.set(k, v)
                Fac.save_session(env.mer_request(), sess, resp)


def _eval_view_predicate_for_action[
    Cfg: MerConfigSpec
](action_index: Int, req: MerRequest) -> Bool:
    """Evaluate any custom `ViewPredicate` (`AuxType`) bound to `ACTION_VIEW` at `action_index`."""
    comptime flat = TypeList[
        Trait=MerActionSpec, Cfg.ActionsType.flat_types()
    ]()
    comptime resolved = resolve_conflicts[Cfg.ActionsType]()
    comptime for i in range(len(flat)):
        comptime if flat[i].Kind == ACTION_VIEW:
            comptime if resolved.is_active(i):
                comptime Pred = flat[i].AuxType
                comptime if (
                    Pred != NoTarget
                    and conforms_to(Pred, ViewPredicate)
                    and conforms_to(Pred, Defaultable)
                    and conforms_to(Pred, Deinitable)
                ):
                    if action_index == i:
                        return Pred().matches(req)
    _ = action_index
    _ = req.is_live()
    return True


def _route_predicate_matches[
    Cfg: MerConfigSpec
](matched_route: String, req: MerRequest, info: MerRouteMatchResult) -> Bool:
    """Evaluate any custom `RoutePredicate` (`AuxType`) bound to the matched `ACTION_ROUTE`."""
    comptime flat = TypeList[
        Trait=MerActionSpec, Cfg.ActionsType.flat_types()
    ]()
    comptime resolved = resolve_conflicts[Cfg.ActionsType]()
    comptime for i in range(len(flat)):
        comptime if flat[i].Kind == ACTION_ROUTE:
            comptime if resolved.is_active(i):
                comptime Pred = flat[i].AuxType
                comptime if (
                    Pred != NoTarget
                    and conforms_to(Pred, RoutePredicate)
                    and conforms_to(Pred, Defaultable)
                    and conforms_to(Pred, Deinitable)
                ):
                    if matched_route == String(flat[i].RouteName):
                        return Pred().matches(req, info)
    _ = matched_route
    _ = req.is_live()
    _ = info.matched
    return True


# ---------------------------------------------------------------------------
# 4. Comptime-Sorted Pyramid View Deriver Chain (Built-Ins + Custom `MerViewDeriver`)
# ---------------------------------------------------------------------------

comptime _DRV_PREDICATED: Int = -10
comptime _DRV_SECURED: Int = -11
comptime _DRV_CSRF: Int = -12
comptime _DRV_OWRAPPED: Int = -13
comptime _DRV_HTTP_CACHED: Int = -14
comptime _DRV_DECORATED: Int = -15
comptime _DRV_RENDERED: Int = -16
comptime _DRV_MAPPED: Int = -17


struct _DeriverPlan[N: Int](Copyable, Movable):
    """Exact compile-time step sequence interleaving `N` custom derivers with Pyramid's 8 built-ins."""

    comptime SlotCount: Int = Self.N + 8

    var step_count: Int
    var step_codes: Array[Int, Self.SlotCount]

    def __init__(
        out self,
        step_count: Int,
        var step_codes: Array[Int, Self.SlotCount],
    ):
        self.step_count = step_count
        self.step_codes = step_codes^

    def __init__(out self, *, copy: Self):
        self.step_count = copy.step_count
        self.step_codes = copy.step_codes.copy()


def _collect_active_derivers[
    Actions: ActionList, Count: Int
]() -> Array[TopoItem, Count]:
    comptime flat = TypeList[Trait=MerActionSpec, Actions.flat_types()]()
    comptime resolved = resolve_conflicts[Actions]()
    var items = Array[TopoItem, Count](
        fill=TopoItem(StaticString(""), StaticString(""), StaticString(""), -1)
    )
    var idx = 0
    comptime for i in range(len(flat)):
        comptime if flat[i].Kind == ACTION_DERIVER:
            comptime if resolved.is_active(i):
                items[idx] = TopoItem(
                    flat[i].Name, flat[i].OverAnchor, flat[i].UnderAnchor, i
                )
                idx += 1
    return items^


def _compute_deriver_plan[
    Actions: ActionList
]() -> _DeriverPlan[count_active_actions_of_kind[Actions, ACTION_DERIVER]()]:
    """Compute Pyramid's exact comptime topological deriver chain interleaving custom
    `ACTION_DERIVER`s with the 8 built-in Pyramid derivers (`PREDICATED..MAPPED`).
    """
    assert_valid_derivers[Actions]()
    comptime n = count_active_actions_of_kind[Actions, ACTION_DERIVER]()
    comptime SlotCount = n + 8
    comptime if n == 0:
        var steps = Array[Int, SlotCount](fill=0)
        steps[0] = _DRV_PREDICATED
        steps[1] = _DRV_SECURED
        steps[2] = _DRV_CSRF
        steps[3] = _DRV_OWRAPPED
        steps[4] = _DRV_HTTP_CACHED
        steps[5] = _DRV_DECORATED
        steps[6] = _DRV_RENDERED
        steps[7] = _DRV_MAPPED
        return _DeriverPlan[n](8, steps^)
    else:
        comptime M = 10
        comptime V = M + n
        var names = Array[StaticString, V](fill=StaticString(""))
        names[0] = DERIVER_INGRESS
        names[1] = DERIVER_PREDICATED
        names[2] = DERIVER_SECURED
        names[3] = DERIVER_CSRF
        names[4] = DERIVER_OWRAPPED
        names[5] = DERIVER_HTTP_CACHED
        names[6] = DERIVER_DECORATED
        names[7] = DERIVER_RENDERED
        names[8] = DERIVER_MAPPED
        names[9] = DERIVER_VIEW

        var items = _collect_active_derivers[Actions, n]()
        for i in range(n):
            names[M + i] = items[i].name

        var adj = Array[Bool, V * V](fill=False)
        for i in range(M - 1):
            adj[i * V + (i + 1)] = True

        for i in range(n):
            var u = M + i
            var has_over = len(items[i].over.as_bytes()) > 0
            var has_under = len(items[i].under.as_bytes()) > 0
            if not has_over and not has_under:
                # Default Pyramid position: under DECORATED, over RENDERED.
                adj[6 * V + u] = True
                adj[u * V + 7] = True
            else:
                if has_over:
                    _add_tween_edges[V](adj, names, u, items[i].over, True)
                if has_under:
                    _add_tween_edges[V](adj, names, u, items[i].under, False)
                if not has_under:
                    adj[0 * V + u] = True
                if not has_over:
                    adj[u * V + (M - 1)] = True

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

        var out_steps = Array[Int, SlotCount](fill=0)
        var step_count = 0
        while root_len > 0:
            var r = roots[0]
            for s in range(root_len - 1):
                roots[s] = roots[s + 1]
            root_len -= 1
            if r >= 1 and r <= 8:
                out_steps[step_count] = -9 - r
                step_count += 1
            elif r >= M:
                out_steps[step_count] = items[r - M].action_index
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

        return _DeriverPlan[n](step_count, out_steps^)


def _stamp_http_cache_response[
    HttpCacheSecs: Int
](cap: NoneType, var resp: MerResponse) -> MerResponse:
    _ = cap
    return apply_http_cache_headers(resp^, HttpCacheSecs)


def _merge_live_draft_response[
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
](
    var cap: NoneType, var resp: MerResponse, mut env: R
) -> Effect[MerResponse, MerError[E], R]:
    _ = cap
    if env.has_request_state():
        if not env.mer_request().response.is_empty():
            var draft = env.mer_request().response.copy()
            env.mer_request().response = MerResponseDraft()
            return env_succeed[MerResponse, E, R](env, resp^.merge_draft(draft))
    return env_succeed[MerResponse, E, R](env, resp^)


@fieldwise_init
struct _SecuredDynCap[
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
](Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture):
    var next_fn: MerEnvHandler[Self.E, Self.R]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


def _after_secured_deriver_dyn[
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
](
    var cap: _SecuredDynCap[E, R],
    var perm_res: MerPermissionResult,
    mut env: R,
) -> Effect[MerResponse, MerError[E], R]:
    if perm_res.is_denied():
        return env_fail[MerResponse, E, R](
            env, MerError[E].http(HttpError.forbidden(perm_res.msg))
        )
    return cap.next_fn(env)


@fieldwise_init
struct _ViewDeriverMeta(Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture):
    var action_index: Int
    var flags: UInt32
    var eff_perm: StaticString
    var wrapper_name: StaticString
    var http_cache_secs: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass


def _lookup_view_deriver_meta[
    Cfg: MerConfigSpec,
](action_index: Int) -> _ViewDeriverMeta:
    comptime flat = TypeList[
        Trait=MerActionSpec, Cfg.ActionsType.flat_types()
    ]()
    comptime resolved = resolve_conflicts[Cfg.ActionsType]()
    comptime default_perm = _active_default_permission[Cfg.ActionsType]()
    comptime for i in range(len(flat)):
        comptime if flat[i].Kind == ACTION_VIEW:
            comptime if resolved.is_active(i):
                if i == action_index:
                    comptime eff_perm = _effective_permission_static[
                        flat[i].Permission, default_perm
                    ]()
                    return _ViewDeriverMeta(
                        i,
                        flat[i].Flags,
                        eff_perm,
                        flat[i].WrapperName,
                        flat[i].HttpCacheSeconds,
                    )
    return _ViewDeriverMeta(
        action_index,
        UInt32(0),
        StaticString(""),
        StaticString(""),
        HTTP_CACHE_DISABLED,
    )


def _has_any_active_view_permission[Actions: ActionList]() -> Bool:
    comptime flat = TypeList[Trait=MerActionSpec, Actions.flat_types()]()
    comptime resolved = resolve_conflicts[Actions]()
    comptime default_perm = _active_default_permission[Actions]()
    comptime for i in range(len(flat)):
        comptime if flat[i].Kind == ACTION_VIEW:
            comptime if resolved.is_active(i):
                comptime eff_perm = _effective_permission_static[
                    flat[i].Permission, default_perm
                ]()
                comptime if len(eff_perm.as_bytes()) > 0:
                    return True
    return False


def _has_any_active_wrapper[Actions: ActionList]() -> Bool:
    comptime flat = TypeList[Trait=MerActionSpec, Actions.flat_types()]()
    comptime resolved = resolve_conflicts[Actions]()
    comptime for i in range(len(flat)):
        comptime if flat[i].Kind == ACTION_VIEW and len(
            flat[i].WrapperName.as_bytes()
        ) > 0:
            comptime if resolved.is_active(i):
                return True
    return False


def _enforce_csrf_runtime[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
](view_flags: UInt32, req: MerRequest) raises MerError[E]:
    comptime default_csrf = _default_csrf_required[Cfg.ActionsType]()
    var requires_csrf = (
        (view_flags & ACT_FLAG_REQUIRE_CSRF) != UInt32(0) or default_csrf
    ) and ((view_flags & ACT_FLAG_EXEMPT_CSRF) == UInt32(0))
    if not requires_csrf:
        return
    if not _is_unsafe_csrf_method(req.method()):
        return
    if req.antiforgery_verified():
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
            verify_csrf_or_raise[E](req, expected, opts)
        else:
            var origin_res = check_csrf_origin(req, opts)
            if not origin_res.ok:
                raise MerError[E].csrf_rejected(origin_res.reason)
    else:
        var origin_res = check_csrf_origin(req, opts)
        if not origin_res.ok:
            raise MerError[E].csrf_rejected(origin_res.reason)


def _invoke_view_with_mapped[
    Cfg: MerConfigSpec,
    ViewActionIdx: Int,
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    MaxRenderBytes: Int,
](mut env: R) -> Effect[MerResponse, MerError[E], R]:
    var max_rb = (
        MaxRenderBytes if MaxRenderBytes
        > 0 else env.mer_request().max_render_bytes
    )
    if max_rb <= 0:
        max_rb = env.max_render_bytes()
    var subs = _build_subs_if_configured[Cfg]()
    var c: EffectConstruction[MerError[E], R]
    try:
        c = env_effect_construction[E, R](env)
    except mem_err:
        return Effect[MerResponse, MerError[E], R].refused(
            mem_err^, _mer_on_memory[E]
        )
    return _invoke_view_action_at[Cfg, ViewActionIdx, E, R](
        env, max_rb, subs
    ).flat_map_once_with_storage[
        NoneType, MerResponse, _merge_live_draft_response[E, R]
    ](c, NoneType())


def _invoke_decorated_or_raw_view[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    MaxRenderBytes: Int,
](action_index: Int, mut env: R) -> Effect[MerResponse, MerError[E], R]:
    var max_rb = (
        MaxRenderBytes if MaxRenderBytes
        > 0 else env.mer_request().max_render_bytes
    )
    if max_rb <= 0:
        max_rb = env.max_render_bytes()
    var subs = _build_subs_if_configured[Cfg]()
    comptime flat = TypeList[
        Trait=MerActionSpec, Cfg.ActionsType.flat_types()
    ]()
    comptime resolved = resolve_conflicts[Cfg.ActionsType]()
    comptime for i in range(len(flat)):
        comptime if flat[i].Kind == ACTION_VIEW:
            comptime if resolved.is_active(i):
                if i == action_index:
                    comptime DecTarget = flat[i].DecoratorType
                    comptime if DecTarget != NoTarget:
                        comptime assert conforms_to(
                            DecTarget, MerViewDecorator
                        ), (
                            "ViewConfigError: add_view decorator must conform"
                            " to MerViewDecorator"
                        )
                        comptime assert (
                            DecTarget.Env == R and DecTarget.Err == E
                        ), (
                            "ViewConfigError: view decorator (Env, Err) must"
                            " match app (R, E)"
                        )
                        comptime InnerFn: MerEnvHandler[E, R] = (
                            _invoke_view_with_mapped[
                                Cfg, i, E, R, MaxRenderBytes
                            ]
                        )
                        var eff = DecTarget.decorate(
                            rebind[DecTarget.Env](env),
                            rebind[MerEnvHandler[DecTarget.Err, DecTarget.Env]](
                                InnerFn
                            ),
                        )
                        return rebind_var[Effect[MerResponse, MerError[E], R]](
                            eff^
                        )
                    else:
                        return _invoke_view_action_at[Cfg, i, E, R](
                            env, max_rb, subs
                        )
    return env_fail[MerResponse, E, R](
        env, MerError[E].http(HttpError.not_found())
    )


def _finalize_post_view_meta[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    MaxRenderBytes: Int,
](
    var meta: _ViewDeriverMeta, var resp: MerResponse, mut env: R
) -> Effect[MerResponse, MerError[E], R]:
    var out = resp^
    if env.has_request_state():
        if not env.mer_request().response.is_empty():
            var draft = env.mer_request().response.copy()
            env.mer_request().response = MerResponseDraft()
            out = out^.merge_draft(draft)
    if meta.http_cache_secs >= 0:
        out = apply_http_cache_headers(out^, meta.http_cache_secs)
    comptime if _has_any_active_wrapper[Cfg.ActionsType]():
        if len(meta.wrapper_name.as_bytes()) > 0:
            comptime flat = TypeList[
                Trait=MerActionSpec, Cfg.ActionsType.flat_types()
            ]()
            comptime resolved = resolve_conflicts[Cfg.ActionsType]()
            var max_rb = (
                MaxRenderBytes if MaxRenderBytes
                > 0 else env.mer_request().max_render_bytes
            )
            if max_rb <= 0:
                max_rb = env.max_render_bytes()
            var subs = _build_subs_if_configured[Cfg]()
            comptime for j in range(len(flat)):
                comptime if flat[j].Kind == ACTION_VIEW and len(
                    flat[j].ViewName.as_bytes()
                ) > 0:
                    comptime if resolved.is_active(j):
                        if meta.wrapper_name == flat[j].ViewName:
                            var c: EffectConstruction[MerError[E], R]
                            try:
                                c = env_effect_construction[E, R](env)
                            except mem_err:
                                _ = out^
                                return Effect[
                                    MerResponse, MerError[E], R
                                ].refused(mem_err^, _mer_on_memory[E])
                            _ = out^
                            return _invoke_view_action_at[Cfg, j, E, R](
                                env, max_rb, subs
                            ).flat_map_once_with_storage[
                                NoneType,
                                MerResponse,
                                _finalize_response_with_callbacks[Cfg, E, R],
                            ](c, NoneType())
    return _finalize_response_with_callbacks[Cfg, E, R](NoneType(), out^, env)


def _run_builtin_post_security[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    MaxRenderBytes: Int,
](
    meta: _ViewDeriverMeta,
    mut env: R,
) -> Effect[MerResponse, MerError[E], R]:
    try:
        _enforce_csrf_runtime[Cfg, E](meta.flags, env.mer_request())
    except csrf_err:
        return env_fail[MerResponse, E, R](env, csrf_err^)
    var c: EffectConstruction[MerError[E], R]
    try:
        c = env_effect_construction[E, R](env)
    except mem_err:
        return Effect[MerResponse, MerError[E], R].refused(
            mem_err^, _mer_on_memory[E]
        )
    var view_eff = _invoke_decorated_or_raw_view[Cfg, E, R, MaxRenderBytes](
        meta.action_index, env
    )
    return view_eff^.flat_map_once_with_storage[
        _ViewDeriverMeta,
        MerResponse,
        _finalize_post_view_meta[Cfg, E, R, MaxRenderBytes],
    ](c, meta)


def _after_builtin_secured[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    MaxRenderBytes: Int,
](
    var meta: _ViewDeriverMeta,
    var perm_res: MerPermissionResult,
    mut env: R,
) -> Effect[MerResponse, MerError[E], R]:
    if perm_res.is_denied():
        return env_fail[MerResponse, E, R](
            env, MerError[E].http(HttpError.forbidden(perm_res.msg))
        )
    return _run_builtin_post_security[Cfg, E, R, MaxRenderBytes](meta, env)


def _invoke_wrapper_view_step[
    Cfg: MerConfigSpec,
    WrapperName: StaticString,
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    MaxRenderBytes: Int,
](
    var cap: NoneType, var inner_resp: MerResponse, mut env: R
) -> Effect[MerResponse, MerError[E], R]:
    _ = cap
    comptime flat = TypeList[
        Trait=MerActionSpec, Cfg.ActionsType.flat_types()
    ]()
    comptime resolved = resolve_conflicts[Cfg.ActionsType]()
    comptime for j in range(len(flat)):
        comptime if flat[j].Kind == ACTION_VIEW and static_str_eq(
            flat[j].ViewName, WrapperName
        ):
            comptime if resolved.is_active(j):
                var max_rb = (
                    MaxRenderBytes if MaxRenderBytes
                    > 0 else env.mer_request().max_render_bytes
                )
                if max_rb <= 0:
                    max_rb = env.max_render_bytes()
                var subs = _build_subs_if_configured[Cfg]()
                _ = inner_resp^
                return _invoke_view_action_at[Cfg, j, E, R](env, max_rb, subs)
    return env_succeed[MerResponse, E, R](env, inner_resp^)


def _run_view_deriver_step[
    Cfg: MerConfigSpec,
    ViewActionIdx: Int,
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    MaxRenderBytes: Int,
    StepIdx: Int,
](mut env: R) -> Effect[MerResponse, MerError[E], R]:
    """Recursive `comptime` Pyramid View Deriver chain unroller used when custom `ACTION_DERIVER`s are registered."""
    comptime plan = _compute_deriver_plan[Cfg.ActionsType]()
    comptime flat = TypeList[
        Trait=MerActionSpec, Cfg.ActionsType.flat_types()
    ]()
    comptime if StepIdx >= plan.step_count:
        var max_rb = (
            MaxRenderBytes if MaxRenderBytes
            > 0 else env.mer_request().max_render_bytes
        )
        if max_rb <= 0:
            max_rb = env.max_render_bytes()
        var subs = _build_subs_if_configured[Cfg]()
        return _invoke_view_action_at[Cfg, ViewActionIdx, E, R](
            env, max_rb, subs
        )
    else:
        comptime code = plan.step_codes[StepIdx]
        comptime NextFn: MerEnvHandler[E, R] = _run_view_deriver_step[
            Cfg, ViewActionIdx, E, R, MaxRenderBytes, StepIdx + 1
        ]
        comptime if code == _DRV_PREDICATED:
            comptime Pred = flat[ViewActionIdx].AuxType
            comptime if (
                Pred != NoTarget
                and conforms_to(Pred, ViewPredicate)
                and conforms_to(Pred, Defaultable)
                and conforms_to(Pred, Deinitable)
            ):
                if not Pred().matches(env.mer_request()):
                    return env_fail[MerResponse, E, R](
                        env,
                        MerError[E].not_found(
                            String("view predicate mismatch")
                        ),
                    )
            return NextFn(env)
        elif code == _DRV_SECURED:
            comptime default_perm = _active_default_permission[
                Cfg.ActionsType
            ]()
            comptime eff_perm = _effective_permission_static[
                flat[ViewActionIdx].Permission, default_perm
            ]()
            comptime if len(eff_perm.as_bytes()) > 0:
                var c: EffectConstruction[MerError[E], R]
                try:
                    c = env_effect_construction[E, R](env)
                except mem_err:
                    return Effect[MerResponse, MerError[E], R].refused(
                        mem_err^, _mer_on_memory[E]
                    )
                var perm_eff = _invoke_security_policy_permits[Cfg, E, R](
                    env, String(eff_perm)
                )
                return perm_eff^.flat_map_once_with_storage[
                    _SecuredDynCap[E, R],
                    MerResponse,
                    _after_secured_deriver_dyn[E, R],
                ](c, _SecuredDynCap[E, R](NextFn))
            else:
                return NextFn(env)
        elif code == _DRV_CSRF:
            try:
                _enforce_csrf_for_flags[Cfg, E, flat[ViewActionIdx].Flags](
                    env.mer_request()
                )
            except csrf_err:
                return env_fail[MerResponse, E, R](env, csrf_err^)
            return NextFn(env)
        elif code == _DRV_OWRAPPED:
            comptime wname = flat[ViewActionIdx].WrapperName
            comptime if len(wname.as_bytes()) > 0:
                var c: EffectConstruction[MerError[E], R]
                try:
                    c = env_effect_construction[E, R](env)
                except mem_err:
                    return Effect[MerResponse, MerError[E], R].refused(
                        mem_err^, _mer_on_memory[E]
                    )
                var inner_eff = NextFn(env)
                return inner_eff^.flat_map_once_with_storage[
                    NoneType,
                    MerResponse,
                    _invoke_wrapper_view_step[
                        Cfg, wname, E, R, MaxRenderBytes
                    ],
                ](c, NoneType())
            else:
                return NextFn(env)
        elif code == _DRV_HTTP_CACHED:
            comptime cache_secs = flat[ViewActionIdx].HttpCacheSeconds
            comptime if cache_secs >= 0:
                var c: EffectConstruction[MerError[E], R]
                try:
                    c = env_effect_construction[E, R](env)
                except mem_err:
                    return Effect[MerResponse, MerError[E], R].refused(
                        mem_err^, _mer_on_memory[E]
                    )
                var inner_eff = NextFn(env)
                return inner_eff^.map_with_storage[
                    NoneType,
                    MerResponse,
                    _stamp_http_cache_response[cache_secs],
                ](c, NoneType())
            else:
                return NextFn(env)
        elif code == _DRV_DECORATED:
            comptime DecTarget = flat[ViewActionIdx].DecoratorType
            comptime if DecTarget != NoTarget:
                comptime assert conforms_to(DecTarget, MerViewDecorator), (
                    "ViewConfigError: add_view decorator must conform to"
                    " MerViewDecorator"
                )
                comptime assert (
                    DecTarget.Env == R and DecTarget.Err == E
                ), "ViewConfigError: view decorator (Env, Err) must match app (R, E)"
                var eff = DecTarget.decorate(
                    rebind[DecTarget.Env](env),
                    rebind[MerEnvHandler[DecTarget.Err, DecTarget.Env]](NextFn),
                )
                return rebind_var[Effect[MerResponse, MerError[E], R]](eff^)
            else:
                return NextFn(env)
        elif code == _DRV_RENDERED:
            return NextFn(env)
        elif code == _DRV_MAPPED:
            var c: EffectConstruction[MerError[E], R]
            try:
                c = env_effect_construction[E, R](env)
            except mem_err:
                return Effect[MerResponse, MerError[E], R].refused(
                    mem_err^, _mer_on_memory[E]
                )
            var inner_eff = NextFn(env)
            return inner_eff^.flat_map_once_with_storage[
                NoneType, MerResponse, _merge_live_draft_response[E, R]
            ](c, NoneType())
        else:
            comptime if code >= 0 and code < len(flat):
                comptime CustomDeriver = flat[code].TargetType
                comptime if conforms_to(CustomDeriver, MerViewDeriver):
                    return CustomDeriver.derive[
                        Cfg, ViewActionIdx, E, R, NextFn
                    ](env)
            return NextFn(env)


def _finalize_response_with_callbacks[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
](
    var cap: NoneType, var resp: MerResponse, mut env: R
) -> Effect[MerResponse, MerError[E], R]:
    """Post-view finalizer: merges any remaining `req.response` draft, drains live FIFO
    `response_callbacks`, and fires `NewResponse` subscribers.
    """
    _ = cap
    var out = resp^
    if env.has_request_state():
        if not env.mer_request().response.is_empty():
            var draft = env.mer_request().response.copy()
            env.mer_request().response = MerResponseDraft()
            out = out^.merge_draft(draft)
        env.drain_response_callbacks(out)
        _save_configured_session[Cfg, R](env, out)
        var route_name = env.mer_request().matched_route_name()
        var ev = NewResponseEvent.from_response(out, route_name)
        notify_configured_new_response[Cfg](ev, out)
    else:
        var ev = NewResponseEvent.from_response(out)
        notify_configured_new_response[Cfg](ev, out)
    return env_succeed[MerResponse, E, R](env, out^)


def _dispatch_custom_derived_view[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    MaxRenderBytes: Int,
](action_index: Int, mut env: R) -> Effect[MerResponse, MerError[E], R]:
    comptime flat = TypeList[
        Trait=MerActionSpec, Cfg.ActionsType.flat_types()
    ]()
    comptime resolved = resolve_conflicts[Cfg.ActionsType]()
    comptime for i in range(len(flat)):
        comptime if flat[i].Kind == ACTION_VIEW:
            comptime if resolved.is_active(i):
                if i == action_index:
                    return _run_view_deriver_step[
                        Cfg, i, E, R, MaxRenderBytes, 0
                    ](env)
    return env_fail[MerResponse, E, R](
        env, MerError[E].http(HttpError.not_found())
    )


def _dispatch_derived_view_by_action_index[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    MaxRenderBytes: Int,
](action_index: Int, mut env: R) -> Effect[MerResponse, MerError[E], R]:
    """Dispatch `ACTION_VIEW` at `action_index` through the complete comptime-sorted Pyramid
    View Deriver chain, followed by live FIFO `response_callbacks` and `NewResponse` subscribers.

    Uses a single O(1)-monomorphization pipeline when only the 8 built-in Pyramid derivers are
    active (eliminating O(Views * 8) duplicate Effect continuations), and falls back to the full
    comptime topological deriver unroller whenever custom `add_view_deriver`s are registered.
    """
    comptime custom_deriver_count = count_active_actions_of_kind[
        Cfg.ActionsType, ACTION_DERIVER
    ]()
    comptime if custom_deriver_count == 0:
        if not _eval_view_predicate_for_action[Cfg](
            action_index, env.mer_request()
        ):
            return env_fail[MerResponse, E, R](
                env, MerError[E].not_found(String("view predicate mismatch"))
            )
        var meta = _lookup_view_deriver_meta[Cfg](action_index)
        comptime if _has_any_active_view_permission[Cfg.ActionsType]():
            if len(meta.eff_perm.as_bytes()) > 0:
                var c: EffectConstruction[MerError[E], R]
                try:
                    c = env_effect_construction[E, R](env)
                except mem_err:
                    return Effect[MerResponse, MerError[E], R].refused(
                        mem_err^, _mer_on_memory[E]
                    )
                var perm_eff = _invoke_security_policy_permits[Cfg, E, R](
                    env, String(meta.eff_perm)
                )
                return perm_eff^.flat_map_once_with_storage[
                    _ViewDeriverMeta,
                    MerResponse,
                    _after_builtin_secured[Cfg, E, R, MaxRenderBytes],
                ](c, meta)
        return _run_builtin_post_security[Cfg, E, R, MaxRenderBytes](meta, env)
    else:
        var c: EffectConstruction[MerError[E], R]
        try:
            c = env_effect_construction[E, R](env)
        except mem_err:
            return Effect[MerResponse, MerError[E], R].refused(
                mem_err^, _mer_on_memory[E]
            )
        var view_eff = _dispatch_custom_derived_view[
            Cfg, E, R, MaxRenderBytes
        ](action_index, env)
        return view_eff^.flat_map_once_with_storage[
            NoneType,
            MerResponse,
            _finalize_response_with_callbacks[Cfg, E, R],
        ](c, NoneType())


# ---------------------------------------------------------------------------
# 5. Per-Route `FactoryType` & Global `ACTION_ROOT_FACTORY` Traversal
# ---------------------------------------------------------------------------


def _resolve_hybrid_traverse_path[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
](req: MerRequest) raises MerError[E] -> Optional[String]:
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
                    return extract_hybrid_traverse_path_from_request[E](
                        flat[i].TraverseTemplate, req
                    )
    return extract_hybrid_traverse_path_from_request[E](StaticString(""), req)


def _apply_traversal_result_to_req[
    Res: Movable & Deinitable
](result: TraversalResult[Res], mut req: MerRequest):
    req.view_name = result.view_name.copy()
    req.subpath = result.subpath.copy()
    req.traversed = result.traversed.copy()
    req.virtual_root_path = result.virtual_root_path_string()
    req.set_context_acl_lineage(result.acl_lineage_child_to_root())


def _attach_root_acl_to_req[Res: AclProvider](root_res: Res, mut req: MerRequest):
    var lineage = List[List[MerAclAce]]()
    lineage.append(root_res.resource_acl())
    req.set_context_acl_lineage(lineage^)


def _sync_traversed_fields(src: MerRequest, mut dst: MerRequest):
    dst.view_name = src.view_name.copy()
    dst.subpath = src.subpath.copy()
    dst.traversed = src.traversed.copy()
    dst.virtual_root_path = src.virtual_root_path.copy()
    dst.context_type_name = src.context_type_name.copy()
    dst._matchdict = src._matchdict.copy()
    dst.set_context_acl_lineage(src.context_acl_lineage.copy())
    if not src.response.is_empty():
        dst.response = src.response.copy()


def _select_and_dispatch_after_context[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    MaxRenderBytes: Int,
](mut env: R) -> Effect[MerResponse, MerError[E], R]:
    """Fire `ContextFound`, select winning view via `MerMultiView`, and execute derivers."""
    var ctx_kind = _effective_context_kind(env.mer_request())
    var ctx_ev = ContextFoundEvent.from_request(env.mer_request(), ctx_kind)
    notify_configured_context_found[Cfg](ctx_ev, env.mer_request())

    var mv = MerMultiView.from_config[Cfg]()
    var sel: MerMultiViewSelection
    try:
        sel = mv.select_view_filtered[_eval_view_predicate_for_action[Cfg]](
            env.mer_request(),
            env.mer_request().matched_route_name(),
            _effective_context_kind(env.mer_request()),
            env.mer_request().view_name,
        )
    except asgi_err:
        return env_fail[MerResponse, E, R](env, MerError[E].from_asgi(asgi_err))
    if not sel.matched:
        return env_fail[MerResponse, E, R](
            env, MerError[E].http(sel.to_http_error())
        )
    return _dispatch_derived_view_by_action_index[
        Cfg, E, R, MaxRenderBytes
    ](sel.action_index, env)


def _after_effect_callable_traversal[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    MaxRenderBytes: Int,
](
    var cap: NoneType, var traversed_req: MerRequest, mut env: R
) -> Effect[MerResponse, MerError[E], R]:
    _ = cap
    _sync_traversed_fields(traversed_req, env.mer_request())
    _ = traversed_req^
    return _select_and_dispatch_after_context[Cfg, E, R, MaxRenderBytes](env)


def _after_sync_made_root[
    Cfg: MerConfigSpec,
    Res: SyncTraversable & Locatable & AclProvider & Copyable,
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    MaxRenderBytes: Int,
](
    var cap: NoneType, var root_res: Res, mut env: R
) -> Effect[MerResponse, MerError[E], R]:
    _ = cap
    var maybe_path: Optional[String]
    try:
        maybe_path = _resolve_hybrid_traverse_path[Cfg, E](env.mer_request())
    except err:
        return env_fail[MerResponse, E, R](env, err^)

    if case .some(ref trav_path) = maybe_path:
        var vhm_root = String("")
        if case .some(ref vh) = env.mer_request().header(VH_ROOT_HEADER):
            vhm_root = vh.copy()
        try:
            var trav_res = traverse_sync[Res, E](
                root_res,
                trav_path,
                env.mer_request().construction_memory(),
                vhm_root,
            )
            _apply_traversal_result_to_req(trav_res, env.mer_request())
        except err:
            return env_fail[MerResponse, E, R](env, err^)
    else:
        _attach_root_acl_to_req(root_res, env.mer_request())
    return _select_and_dispatch_after_context[Cfg, E, R, MaxRenderBytes](env)


def _after_effect_traverse_pair[
    Cfg: MerConfigSpec,
    Res: EffectTraversable & Locatable & AclProvider & Copyable,
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    MaxRenderBytes: Int,
](
    var cap: NoneType,
    var pair: Tuple[TraversalResult[Res], MerRequest],
    mut env: R,
) -> Effect[MerResponse, MerError[E], R]:
    _ = cap
    var trav_res, traversed_req = pair^
    _ = trav_res^
    _sync_traversed_fields(traversed_req, env.mer_request())
    _ = traversed_req^
    return _select_and_dispatch_after_context[Cfg, E, R, MaxRenderBytes](env)


def _after_effect_made_root[
    Cfg: MerConfigSpec,
    Res: EffectTraversable & Locatable & AclProvider & Copyable,
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    MaxRenderBytes: Int,
](
    var cap: NoneType, var root_res: Res, mut env: R
) -> Effect[MerResponse, MerError[E], R]:
    _ = cap
    var maybe_path: Optional[String]
    try:
        maybe_path = _resolve_hybrid_traverse_path[Cfg, E](env.mer_request())
    except err:
        return env_fail[MerResponse, E, R](env, err^)

    if case .some(ref trav_path) = maybe_path:
        comptime if Res.Env == R and Res.Err == E:
            var owned_req: MerRequest
            var c: EffectConstruction[MerError[E], R]
            try:
                owned_req = _clone_request_for_traversal(env.mer_request())
                c = env_effect_construction[E, R](env)
            except mem_err:
                return Effect[MerResponse, MerError[E], R].refused(
                    mem_err^, _mer_on_memory[E]
                )
            var trav_eff_raw = traverse_effect_owned[Res](
                root_res, trav_path, owned_req^
            )
            var trav_eff = rebind_var[
                Effect[Tuple[TraversalResult[Res], MerRequest], MerError[E], R]
            ](trav_eff_raw^)
            return trav_eff^.flat_map_once_with_storage[
                NoneType,
                MerResponse,
                _after_effect_traverse_pair[Cfg, Res, E, R, MaxRenderBytes],
            ](c, NoneType())
        else:
            _attach_root_acl_to_req(root_res, env.mer_request())
            return _select_and_dispatch_after_context[
                Cfg, E, R, MaxRenderBytes
            ](env)
    else:
        _attach_root_acl_to_req(root_res, env.mer_request())
        return _select_and_dispatch_after_context[Cfg, E, R, MaxRenderBytes](
            env
        )


def _run_factory_target_and_dispatch[
    Cfg: MerConfigSpec,
    FactoryTarget: AnyType,
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    MaxRenderBytes: Int,
](mut env: R) -> Effect[MerResponse, MerError[E], R]:
    """Execute one concrete `FactoryTarget` (per-route `factory=` or global `set_root_factory`)
    and then run `ContextFound` + MultiView + View Derivers.
    """
    comptime if conforms_to(FactoryTarget, MerEffectCallableRootFactory):
        comptime if FactoryTarget.Env == R and FactoryTarget.Err == E:
            var owned_req: MerRequest
            var c: EffectConstruction[MerError[E], R]
            try:
                owned_req = _clone_request_for_traversal(env.mer_request())
                c = env_effect_construction[E, R](env)
            except mem_err:
                return Effect[MerResponse, MerError[E], R].refused(
                    mem_err^, _mer_on_memory[E]
                )
            var trav_eff_raw = FactoryTarget.traverse_request(owned_req^)
            var trav_eff = rebind_var[Effect[MerRequest, MerError[E], R]](
                trav_eff_raw^
            )
            return trav_eff^.flat_map_once_with_storage[
                NoneType,
                MerResponse,
                _after_effect_callable_traversal[Cfg, E, R, MaxRenderBytes],
            ](c, NoneType())
        else:
            return env_fail[MerResponse, E, R](
                env,
                MerError[E].config(
                    String("root factory (E, R) does not match app (E, R)")
                ),
            )
    elif conforms_to(FactoryTarget, MerSyncCallableRootFactory):
        try:
            FactoryTarget.traverse_request(env.mer_request())
        except err:
            return env_fail[MerResponse, E, R](
                env, _lift_traversal_error[E](err^)
            )
        return _select_and_dispatch_after_context[Cfg, E, R, MaxRenderBytes](
            env
        )
    elif conforms_to(FactoryTarget, RootFactory) and conforms_to(
        FactoryTarget, Defaultable
    ):
        comptime if FactoryTarget.Env == R and FactoryTarget.Err == E:
            comptime Res = FactoryTarget.Resource
            var c: EffectConstruction[MerError[E], R]
            try:
                c = env_effect_construction[E, R](env)
            except mem_err:
                return Effect[MerResponse, MerError[E], R].refused(
                    mem_err^, _mer_on_memory[E]
                )
            var factory = FactoryTarget()
            var root_eff_raw = factory.make_root(env.mer_request())
            var root_eff = rebind_var[Effect[Res, MerError[E], R]](
                root_eff_raw^
            )
            comptime if (
                conforms_to(Res, SyncTraversable)
                and conforms_to(Res, Locatable)
                and conforms_to(Res, AclProvider)
                and conforms_to(Res, Copyable)
            ):
                return root_eff^.flat_map_once_with_storage[
                    NoneType,
                    MerResponse,
                    _after_sync_made_root[Cfg, Res, E, R, MaxRenderBytes],
                ](c, NoneType())
            elif (
                conforms_to(Res, EffectTraversable)
                and conforms_to(Res, Locatable)
                and conforms_to(Res, AclProvider)
                and conforms_to(Res, Copyable)
            ):
                return root_eff^.flat_map_once_with_storage[
                    NoneType,
                    MerResponse,
                    _after_effect_made_root[Cfg, Res, E, R, MaxRenderBytes],
                ](c, NoneType())
            else:
                return env_fail[MerResponse, E, R](
                    env,
                    MerError[E].config(
                        String("root factory resource is not traversable")
                    ),
                )
        else:
            return env_fail[MerResponse, E, R](
                env,
                MerError[E].config(
                    String("root factory (E, R) does not match app (E, R)")
                ),
            )
    else:
        return _select_and_dispatch_after_context[Cfg, E, R, MaxRenderBytes](
            env
        )


# ---------------------------------------------------------------------------
# 6. Unified `MAIN` Dispatchers (`dispatch_compiled_main`, `dispatch_configured_main`)
# ---------------------------------------------------------------------------


def _run_main_after_url_match[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    MaxRenderBytes: Int,
](mut env: R) -> Effect[MerResponse, MerError[E], R]:
    """Run locale negotiation, `NewRequest`, `BeforeTraversal`, per-route/global traversal,
    `ContextFound`, `MerMultiView`, comptime-sorted View Derivers, `response_callbacks`,
    and `NewResponse` subscribers.
    """
    _apply_configured_locale_negotiator[Cfg](env.mer_request())
    _hydrate_configured_session[Cfg, R](env)

    var new_req_ev = NewRequestEvent.from_request(env.mer_request())
    notify_configured_new_request[Cfg](new_req_ev, env.mer_request())

    var before_trav_ev = BeforeTraversalEvent.from_request(env.mer_request())
    notify_configured_before_traversal[Cfg](before_trav_ev, env.mer_request())

    # 1. Per-route `add_route(..., FactoryType=...)` takes Pyramid precedence over global root factory.
    var matched_route = env.mer_request().matched_route_name()
    comptime flat = TypeList[
        Trait=MerActionSpec, Cfg.ActionsType.flat_types()
    ]()
    comptime resolved = resolve_conflicts[Cfg.ActionsType]()
    if matched_route.byte_length() > 0:
        comptime for i in range(len(flat)):
            comptime if flat[i].Kind == ACTION_ROUTE and flat[
                i
            ].TargetType != NoTarget:
                comptime if resolved.is_active(i):
                    if matched_route == String(flat[i].RouteName):
                        return _run_factory_target_and_dispatch[
                            Cfg, flat[i].TargetType, E, R, MaxRenderBytes
                        ](env)

    # 2. Global `set_root_factory[...]` fallback.
    comptime root_idx = _active_singleton_action_index[
        Cfg.ActionsType, ACTION_ROOT_FACTORY
    ]()
    comptime if root_idx >= 0:
        return _run_factory_target_and_dispatch[
            Cfg, flat[root_idx].TargetType, E, R, MaxRenderBytes
        ](env)
    else:
        return _select_and_dispatch_after_context[Cfg, E, R, MaxRenderBytes](
            env
        )


def dispatch_compiled_main[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
](
    dispatch: MerCompiledDispatch,
    mut env: R,
) -> Effect[
    MerResponse, MerError[E], R
]:
    """Dispatch live `env.mer_request()` through a startup-compiled `MerCompiledDispatch`."""
    validate_committed_config[Cfg.ActionsType, Cfg.ExtensionsMask]()
    if env.mer_request().max_render_bytes <= 0:
        env.mer_request().max_render_bytes = dispatch.max_render_bytes
    if env.mer_request().max_problem_bytes <= 0:
        env.mer_request().max_problem_bytes = dispatch.max_problem_bytes

    if env.mer_request().matched_route_name().byte_length() == 0 and not Bool(
        env.mer_request().matched_route_id()
    ):
        var match_res = dispatch.url_dispatcher.dispatch_request(
            env.mer_request()
        )
        if match_res.method_not_allowed:
            return env_fail[MerResponse, E, R](
                env, MerError[E].http(route_not_allowed_error(match_res))
            )
        if match_res.matched and not _route_predicate_matches[Cfg](
            match_res.route_name, env.mer_request(), match_res
        ):
            env.mer_request().clear_matched_route()

    return _run_main_after_url_match[Cfg, E, R, 0](env)


def dispatch_configured_main[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    MaxRenderBytes: Int = 0,
    MaxProblemBytes: Int = 0,
](mut env: R) -> Effect[MerResponse, MerError[E], R]:
    """Unified Pyramid `MAIN` `MerEnvHandler[E, R]` executing URL dispatch, route predicates,
    locale negotiation, `NewRequest`, `BeforeTraversal`, per-route/global traversal,
    `ContextFound`, `MerMultiView`, comptime-sorted View Derivers, `response_callbacks`,
    and `NewResponse` subscribers.
    """
    validate_committed_config[Cfg.ActionsType, Cfg.ExtensionsMask]()
    comptime assert (
        MaxRenderBytes >= 0
    ), "MaxRenderBytes must be >= 0 (0 reads runtime env/req bounds)"
    comptime assert (
        MaxProblemBytes >= 0
    ), "MaxProblemBytes must be >= 0 (0 reads runtime env/req bounds)"

    var effective_render_bytes = (
        MaxRenderBytes if MaxRenderBytes
        > 0 else env.mer_request().max_render_bytes
    )
    if effective_render_bytes <= 0:
        effective_render_bytes = env.max_render_bytes()
    if effective_render_bytes <= 0:
        return env_fail[MerResponse, E, R](
            env,
            MerError[E].config(
                String(
                    "dispatch_configured_main requires positive MaxRenderBytes"
                    " or env/req max_render_bytes"
                )
            ),
        )
    if env.mer_request().max_render_bytes <= 0:
        env.mer_request().max_render_bytes = effective_render_bytes

    if env.mer_request().matched_route_name().byte_length() == 0 and not Bool(
        env.mer_request().matched_route_id()
    ):
        try:
            var url_disp = MerUrlDispatcher.from_config[Cfg, E]()
            var match_res = url_disp.dispatch_request(env.mer_request())
            if match_res.method_not_allowed:
                return env_fail[MerResponse, E, R](
                    env, MerError[E].http(route_not_allowed_error(match_res))
                )
            if match_res.matched and not _route_predicate_matches[Cfg](
                match_res.route_name, env.mer_request(), match_res
            ):
                env.mer_request().clear_matched_route()
        except cfg_err:
            return env_fail[MerResponse, E, R](env, cfg_err^)

    return _run_main_after_url_match[Cfg, E, R, MaxRenderBytes](env)


# ---------------------------------------------------------------------------
# 7. Pure `comptime` Topological & Explicit Tween + Lossless `EXCVIEW` Plan
# ---------------------------------------------------------------------------

comptime _EXCVIEW_SENTINEL_IDX: Int = EXPLICIT_TWEEN_EXCVIEW_SENTINEL


struct _TweenPlan[N: Int](Copyable, Movable):
    """Exact compile-time step sequence interleaving `N` user tweens with `EXCVIEW`."""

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
    """Compute Pyramid's exact topological step sequence interleaving all active user
    tweens with `TWEEN_EXCVIEW`.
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
# 8. Monomorphized `comptime` Pipeline (`INGRESS -> Tweens + Lossless EXCVIEW -> MAIN`)
# ---------------------------------------------------------------------------


def _configured_exception_resolver[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    MaxRenderBytes: Int = 0,
    MaxProblemBytes: Int = 0,
](mut env: R, var err: MerError[E]) -> Effect[MerResponse, MerError[E], R]:
    """Lossless live-env `EXCVIEW` resolver running directly on `env.mer_request()`."""
    var effective_problem_bytes = (
        MaxProblemBytes if MaxProblemBytes
        > 0 else env.mer_request().max_problem_bytes
    )
    if effective_problem_bytes <= 0:
        effective_problem_bytes = env.max_problem_bytes()

    comptime has_custom_exc = (
        count_active_actions_of_kind[Cfg.ActionsType, ACTION_NOTFOUND_VIEW]()
        + count_active_actions_of_kind[Cfg.ActionsType, ACTION_FORBIDDEN_VIEW]()
        + count_active_actions_of_kind[Cfg.ActionsType, ACTION_EXCEPTION_VIEW]()
    ) > 0
    comptime if not has_custom_exc:
        return default_negotiated_exception_response_effect[E, R](
            env.mer_request(), err^, effective_problem_bytes
        )
    else:
        var exc_disp = MerExceptionDispatcher.from_config[Cfg]()
        var url_disp: MerUrlDispatcher
        try:
            url_disp = MerUrlDispatcher.from_config[Cfg, E]()
        except cfg_err:
            _ = err^
            return env_fail[MerResponse, E, R](env, cfg_err^)

        var match_res: MerExceptionMatch
        try:
            match_res = exc_disp.match_exception(
                err, env.mer_request(), url_disp
            )
        except asgi_err:
            _ = err^
            return env_fail[MerResponse, E, R](
                env, MerError[E].from_asgi(asgi_err)
            )

        if case .some(ref loc) = match_res.append_slash_redirect:
            _ = err^
            var redir = MerResponse.redirect(
                loc.copy(), status_code=UInt16(301)
            ).set_header(String("location"), loc.copy())
            return env_succeed[MerResponse, E, R](env, redir^)

        if match_res.matched:
            var effective_render_bytes = (
                MaxRenderBytes if MaxRenderBytes
                > 0 else env.mer_request().max_render_bytes
            )
            if effective_render_bytes <= 0:
                effective_render_bytes = env.max_render_bytes()
            if effective_render_bytes <= 0:
                _ = err^
                return env_fail[MerResponse, E, R](
                    env,
                    MerError[E].config(
                        String(
                            "EXCVIEW requires positive MaxRenderBytes or"
                            " env/req max_render_bytes"
                        )
                    ),
                )
            var subs = _build_subs_if_configured[Cfg]()
            return dispatch_bound_exception_by_id[Cfg, E, R](
                match_res.handler_id,
                env,
                err^,
                effective_render_bytes,
                subs,
            )

        return default_negotiated_exception_response_effect[E, R](
            env.mer_request(), err^, effective_problem_bytes
        )


def _invoke_tween_action_step[
    Cfg: MerConfigSpec,
    StepActIdx: Int,
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    MaxRenderBytes: Int,
    MaxProblemBytes: Int,
    NextStep: MerEnvHandler[E, R],
](mut env: R) -> Effect[MerResponse, MerError[E], R]:
    """Invoke one tween step (`EXCVIEW`, `MerCallableTween`, or `MerTweenFactory`) with
    hard compile-time conformance verification (Negative Proof #54 — zero silent skips!).
    """
    comptime if StepActIdx == _EXCVIEW_SENTINEL_IDX:
        return excview_tween_with_resolver[
            E,
            R,
            _configured_exception_resolver[
                Cfg, E, R, MaxRenderBytes, MaxProblemBytes
            ],
        ](env, NextStep)
    else:
        comptime flat = TypeList[
            Trait=MerActionSpec, Cfg.ActionsType.flat_types()
        ]()
        comptime Target = flat[StepActIdx].TargetType
        comptime if conforms_to(Target, MerCallableTween):
            comptime assert (
                Target.Env == R and Target.Err == E
            ), "TweenConfigError: MerCallableTween (Env, Err) must match app (R, E)"
            var eff = Target.apply(
                rebind[Target.Env](env),
                rebind[MerEnvHandler[Target.Err, Target.Env]](NextStep),
            )
            return rebind_var[Effect[MerResponse, MerError[E], R]](eff^)
        elif conforms_to(Target, MerTweenFactory):
            comptime assert (
                Target.Env == R and Target.Err == E
            ), "TweenConfigError: MerTweenFactory (Env, Err) must match app (R, E)"
            try:
                var state = Target.init_state(
                    rebind[Target.Env.ServicesType](env.services_ref())
                )
                var eff = Target.handle(
                    rebind[Target.Env](env),
                    state,
                    rebind[MerEnvHandler[Target.Err, Target.Env]](NextStep),
                )
                return rebind_var[Effect[MerResponse, MerError[E], R]](eff^)
            except init_err:
                return env_fail[MerResponse, E, R](
                    env, rebind_var[MerError[E]](init_err^)
                )
        else:
            comptime assert False, (
                "TweenConfigError: registered tween must conform to"
                " MerCallableTween or MerTweenFactory"
            )


def _run_implicit_tween_step[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    MaxRenderBytes: Int,
    MaxProblemBytes: Int,
    StepIdx: Int,
](mut env: R) -> Effect[MerResponse, MerError[E], R]:
    """Recursive `comptime` unroller over implicit topological `_compute_tween_plan`."""
    comptime plan = _compute_tween_plan[Cfg.ActionsType]()
    comptime if StepIdx >= plan.step_count:
        return dispatch_configured_main[
            Cfg, E, R, MaxRenderBytes, MaxProblemBytes
        ](env)
    else:
        comptime step_act_idx = plan.step_action_indices[StepIdx]
        return _invoke_tween_action_step[
            Cfg,
            step_act_idx,
            E,
            R,
            MaxRenderBytes,
            MaxProblemBytes,
            _run_implicit_tween_step[
                Cfg, E, R, MaxRenderBytes, MaxProblemBytes, StepIdx + 1
            ],
        ](env)


def _run_explicit_tween_step[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    MaxRenderBytes: Int,
    MaxProblemBytes: Int,
    StepIdx: Int,
](mut env: R) -> Effect[MerResponse, MerError[E], R]:
    """Recursive `comptime` unroller over explicit `set_explicit_tweens[...]` plan."""
    comptime plan = resolve_explicit_tweens[Cfg.ActionsType]()
    comptime if StepIdx >= plan.count:
        return dispatch_configured_main[
            Cfg, E, R, MaxRenderBytes, MaxProblemBytes
        ](env)
    else:
        comptime step_act_idx = plan.action_indices[StepIdx]
        return _invoke_tween_action_step[
            Cfg,
            step_act_idx,
            E,
            R,
            MaxRenderBytes,
            MaxProblemBytes,
            _run_explicit_tween_step[
                Cfg, E, R, MaxRenderBytes, MaxProblemBytes, StepIdx + 1
            ],
        ](env)


def dispatch_configured_pipeline[
    Cfg: MerConfigSpec,
    E: Movable & Deinitable,
    R: HasMerRequest & Deinitable,
    MaxRenderBytes: Int = 0,
    MaxProblemBytes: Int = 0,
](mut env: R) -> Effect[MerResponse, MerError[E], R]:
    """Complete `comptime`-monomorphized Pyramid request pipeline for `Cfg`.

    Enforces `assert_configured_tweens_valid[Cfg, E, R]()` (Negative Proof #54),
    executes either `set_explicit_tweens[...]` OR topologically sorted implicit tweens
    (supporting both `MerCallableTween` and `MerTweenFactory`) interleaved with lossless
    live-env `EXCVIEW`, and dispatches `MAIN` with zero vtables and zero silent skips.
    """
    validate_committed_config[Cfg.ActionsType, Cfg.ExtensionsMask]()
    assert_configured_tweens_valid[Cfg, E, R]()
    comptime assert (
        MaxRenderBytes >= 0
    ), "MaxRenderBytes must be >= 0 (0 reads runtime env/req bounds)"
    comptime assert (
        MaxProblemBytes >= 0
    ), "MaxProblemBytes must be >= 0 (0 reads runtime env/req bounds)"
    comptime if has_explicit_tweens[Cfg.ActionsType]():
        assert_valid_explicit_tweens[Cfg.ActionsType]()
        return _run_explicit_tween_step[
            Cfg, E, R, MaxRenderBytes, MaxProblemBytes, 0
        ](env)
    else:
        return _run_implicit_tween_step[
            Cfg, E, R, MaxRenderBytes, MaxProblemBytes, 0
        ](env)
