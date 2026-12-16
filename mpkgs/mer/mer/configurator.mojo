"""Ergonomic Pyramid `Configurator` and `CommittedConfigurator` for `@mpkgs/mer`
(`mer.configurator`).

Mirrors every method of `mer.config.MerConfig` while adding direct Mojo function bindings
(zero phantom marker structs) for `add_view`, `add_tween`, `add_notfound_view`,
`add_forbidden_view`, `add_exception_view`, `add_subscriber`, and `add_websocket_view`,
`ANY` default HTTP methods, and `CommittedConfigurator.make_asgi_app()`.
"""

from std.builtin.rebind import rebind_var
from effect import CACHE_LINE_ALIGNMENT, Effect, HasMemory
from effect.core.capture import require_owned_capture
from asgi import ASGI_PROTOCOL_HTTP1_AND_HTTP2, HasAsgiRequest
from effect_html import HtmlNode
from effect_server_identity import CAP_ALL, POL_ALL
from .app import MerApp
from .config import (
    ACTION_DEFAULT_CSRF,
    ACTION_EXCEPTION_VIEW,
    ACTION_FORBIDDEN_VIEW,
    ACTION_LOCALES,
    ACTION_LOCALE_NEGOTIATOR,
    ACTION_NOTFOUND_VIEW,
    ACTION_ROOT_FACTORY,
    ACTION_SECURITY_POLICY,
    ACTION_SESSION_FACTORY,
    ACT_FLAG_APPEND_SLASH,
    ACT_FLAG_EXEMPT_CSRF,
    ACT_FLAG_FAST_SYNC,
    ACT_FLAG_NONE,
    ACT_FLAG_REQUIRE_CSRF,
    ACT_FLAG_STATIC_VITE,
    ActionAppend,
    ActionEmpty,
    ActionInclude,
    ActionList,
    ActionPrefixScope,
    AnyContext,
    CommittedMerConfig,
    DISC_DEFAULT_CSRF,
    DISC_EXCEPTION_VIEW,
    DISC_FORBIDDEN_VIEW,
    DISC_LOCALES,
    DISC_LOCALE_NEGOTIATOR,
    DISC_NOTFOUND_VIEW,
    DISC_ROOT_FACTORY,
    DISC_SECURITY_POLICY,
    DISC_SESSION_FACTORY,
    DeriverAction,
    ExceptionViewAction,
    MER_EXT_NONE,
    MerConfigSpec,
    MerEnv,
    MerIntrospector,
    MergedAppState,
    NoTarget,
    OverrideRendererAction,
    PRED_KIND_ROUTE,
    PRED_KIND_SUBSCRIBER,
    PRED_KIND_VIEW,
    PathList,
    PredicateAction,
    RendererAction,
    RouteAction,
    SingletonAction,
    StaticViewAction,
    SubscriberAction,
    TweenAction,
    ViewAction,
    WebSocketViewAction,
    validate_committed_config,
    verify_route_url_captures,
)
from .events import BeforeRenderEvent
from .http import ANY, MerError, MerJsonWritable, MerRequest, MerResponse
from .limits import ServerLimits
from .routing import MerRoutes
from .traversal import (
    MerEffectCallableRootFactory,
    MerSyncCallableRootFactory,
    RootFactory,
)
from .tweens import MerTweenFn
from .views import (
    BeforeRenderBinding,
    EffectErrExceptionView,
    EffectExceptionView,
    EffectHandlerExceptionView,
    EffectHtmlView,
    EffectJsonWritableView,
    EffectView,
    MerHandler,
    MerWsHandler,
    SyncMutExceptionView,
    SyncMutHtmlExceptionView,
    SyncMutHtmlView,
    SyncMutJsonWritableExceptionView,
    SyncMutJsonWritableView,
    SyncMutStringView,
    SyncMutView,
    SyncRaisingHtmlView,
    SyncRaisingJsonWritableView,
    SyncRaisingView,
    TweenBinding,
    WsViewBinding,
)


# ---------------------------------------------------------------------------
# 1. Committed Pyramid Configurator (`CommittedConfigurator`)
# ---------------------------------------------------------------------------


struct CommittedConfigurator[
    Actions: ActionList,
    Extensions: UInt32 = MER_EXT_NONE,
    IdentityCaps: UInt32 = CAP_ALL,
    IdentityPolicies: UInt32 = POL_ALL,
    TaskWidth: Int = 4,
    AppState: Movable & Deinitable = NoneType,
](Copyable, ImplicitlyCopyable, MerConfigSpec, Movable):
    """Proof-carrying committed Pyramid configuration produced by `Configurator.commit()`.

    Supports `.make_asgi_app()` directly (mirroring Pyramid's `config.make_wsgi_app()`).
    """

    comptime ActionsType = Self.Actions
    comptime ExtensionsMask: UInt32 = Self.Extensions
    comptime IdentityCapsMask: UInt32 = Self.IdentityCaps
    comptime IdentityPoliciesMask: UInt32 = Self.IdentityPolicies
    comptime TaskWidthValue: Int = Self.TaskWidth
    comptime AppStateType = Self.AppState

    comptime Env = MerEnv[
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]
    comptime Introspector = MerIntrospector[Self.Actions, Self.Extensions]

    var _sealed_phases: UInt8

    def __init__(out self):
        validate_committed_config[Self.Actions, Self.Extensions]()
        self._sealed_phases = UInt8(4)

    @staticmethod
    def introspector() -> Self.Introspector:
        _ = Self()
        return Self.Introspector()

    @staticmethod
    def route_count() -> Int:
        _ = Self()
        return Self.Introspector.route_count()

    @staticmethod
    def view_count() -> Int:
        _ = Self()
        return Self.Introspector.view_count()

    @staticmethod
    def tween_count() -> Int:
        _ = Self()
        return Self.Introspector.tween_count()

    @staticmethod
    def deriver_count() -> Int:
        _ = Self()
        return Self.Introspector.deriver_count()

    @staticmethod
    def assert_route_url[RouteName: StaticString, ProvidedCaptures: PathList]():
        """Compile-time reverse-URL verification for `req.route_url[RouteName](...)`.
        """
        _ = Self()
        comptime status = verify_route_url_captures[
            Self.Actions, RouteName, ProvidedCaptures
        ]()
        comptime assert (
            status != 1
        ), "ReverseUrlError: route_url references an unregistered route name"
        comptime assert status != 2, (
            "ReverseUrlError: route_url omits one or more required route"
            " capture parameters"
        )
        comptime assert status != 3, (
            "ReverseUrlError: route_url supplied a capture parameter not"
            " declared by the route"
        )

    def to_committed_mer_config(
        self,
    ) -> CommittedMerConfig[
        Self.Actions,
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        """Convert to the underlying `mer.config.CommittedMerConfig` value."""
        return CommittedMerConfig[
            Self.Actions,
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def make_asgi_app[
        E: Movable & Deinitable = NoneType
    ](self) raises MerError[E] -> MerApp[Self, E]:
        """Create a compiled Pyramid `MerApp` from this committed configuration
        (mirrors Pyramid's `app = config.make_wsgi_app()`).
        """
        return MerApp[Self, E]()

    def routes(self) -> MerRoutes[Self]:
        """Return a zero-sized compile-time-verified `MerRoutes[Self]` helper.
        """
        return MerRoutes[Self]()

    def limits[
        memory: Int = 0,
        server_pct: Int = 0,
        app_pct: Int = 0,
        driver_pct: Int = 0,
        payload_pct: Int = 0,
        cleanup_pct: Int = 0,
        control_pct: Int = 0,
        tracing_pct: Int = 0,
        otel_pct: Int = 0,
        sql_pct: Int = 0,
        identity_pct: Int = 0,
        web_pct: Int = 0,
        cache_pct: Int = 0,
        process_alloc_pct: Int = 0,
        E: Movable & Deinitable = NoneType,
        root_alignment: Int = CACHE_LINE_ALIGNMENT,
        MemArg: Movable & Deinitable = NoneType,
        SqlArg: Movable & Deinitable = NoneType,
        IdentityArg: Movable & Deinitable = NoneType,
        OtelArg: Movable & Deinitable = NoneType,
        TracingArg: Movable & Deinitable = NoneType,
        WebArg: Movable & Deinitable = NoneType,
        CacheArg: Movable & Deinitable = NoneType,
        WsArg: Movable & Deinitable = NoneType,
    ](
        self,
        *,
        max_concurrency: Int,
        max_response_headers: Int,
        drain_timeout_ms: Int,
        var memory_bytes: MemArg = rebind_var[MemArg](NoneType()),
        max_connections: Int = 0,
        workers: Int = 0,
        max_request_body_bytes: Int = 0,
        max_response_header_bytes: Int = 0,
        max_render_bytes: Int = 0,
        max_problem_bytes: Int = 0,
        idle_timeout_ms: Int = 0,
        header_timeout_ms: Int = 0,
        max_queue: Int = 0,
        queue_wait_ms: Int = 0,
        protocols: UInt8 = ASGI_PROTOCOL_HTTP1_AND_HTTP2,
        extra_driver_slots_per_request: Int = 0,
        extra_cleanup_slots_per_request: Int = 0,
        diag_entries: Int = 0,
        diag_messages: Int = 0,
        diag_bytes_per_message: Int = 0,
        diag_snapshots: Int = 0,
        var sql: SqlArg = rebind_var[SqlArg](NoneType()),
        var identity: IdentityArg = rebind_var[IdentityArg](NoneType()),
        var otel: OtelArg = rebind_var[OtelArg](NoneType()),
        var tracing: TracingArg = rebind_var[TracingArg](NoneType()),
        var web: WebArg = rebind_var[WebArg](NoneType()),
        var cache: CacheArg = rebind_var[CacheArg](NoneType()),
        var ws: WsArg = rebind_var[WsArg](NoneType()),
    ) -> ServerLimits[
        Self,
        memory,
        server_pct,
        app_pct,
        driver_pct,
        payload_pct,
        cleanup_pct,
        control_pct,
        tracing_pct,
        otel_pct,
        sql_pct,
        identity_pct,
        web_pct,
        cache_pct,
        process_alloc_pct,
        E,
        root_alignment,
    ]:
        """Construct feature-gated `ServerLimits[Self, ...]` directly from this committed config.
        """
        return ServerLimits[
            Self,
            memory,
            server_pct,
            app_pct,
            driver_pct,
            payload_pct,
            cleanup_pct,
            control_pct,
            tracing_pct,
            otel_pct,
            sql_pct,
            identity_pct,
            web_pct,
            cache_pct,
            process_alloc_pct,
            E,
            root_alignment,
        ](
            max_concurrency=max_concurrency,
            max_response_headers=max_response_headers,
            drain_timeout_ms=drain_timeout_ms,
            memory_bytes=memory_bytes^,
            max_connections=max_connections,
            workers=workers,
            max_request_body_bytes=max_request_body_bytes,
            max_response_header_bytes=max_response_header_bytes,
            max_render_bytes=max_render_bytes,
            max_problem_bytes=max_problem_bytes,
            idle_timeout_ms=idle_timeout_ms,
            header_timeout_ms=header_timeout_ms,
            max_queue=max_queue,
            queue_wait_ms=queue_wait_ms,
            protocols=protocols,
            extra_driver_slots_per_request=extra_driver_slots_per_request,
            extra_cleanup_slots_per_request=extra_cleanup_slots_per_request,
            diag_entries=diag_entries,
            diag_messages=diag_messages,
            diag_bytes_per_message=diag_bytes_per_message,
            diag_snapshots=diag_snapshots,
            sql=sql^,
            identity=identity^,
            otel=otel^,
            tracing=tracing^,
            web=web^,
            cache=cache^,
            ws=ws^,
        )


# ---------------------------------------------------------------------------
# 2. Ergonomic Pyramid `Configurator` (Direct Function & Type Bindings)
# ---------------------------------------------------------------------------


struct Configurator[
    Actions: ActionList = ActionEmpty,
    Extensions: UInt32 = MER_EXT_NONE,
    IdentityCaps: UInt32 = CAP_ALL,
    IdentityPolicies: UInt32 = POL_ALL,
    TaskWidth: Int = 4,
    AppState: Movable & Deinitable = NoneType,
](Copyable, ImplicitlyCopyable, MerConfigSpec, Movable):
    """Immutable compile-time Pyramid `Configurator` with direct Mojo callable bindings.

    Accepts real Mojo functions directly in `.add_view[...]`, `.add_tween[...]`,
    `.add_notfound_view[...]`, `.add_forbidden_view[...]`, `.add_exception_view[...]`,
    `.add_subscriber[...]`, and `.add_websocket_view[...]` (as well as explicit type
    parameters for full backwards compatibility with `MerConfig`).
    """

    comptime ActionsType = Self.Actions
    comptime ExtensionsMask: UInt32 = Self.Extensions
    comptime IdentityCapsMask: UInt32 = Self.IdentityCaps
    comptime IdentityPoliciesMask: UInt32 = Self.IdentityPolicies
    comptime TaskWidthValue: Int = Self.TaskWidth
    comptime AppStateType = Self.AppState

    def __init__(out self):
        pass

    # -----------------------------------------------------------------------
    # Modular composition: `include`, `route_prefix_context`, extensions
    # -----------------------------------------------------------------------

    def include[
        Mod: MerConfigSpec,
        //,
        include_name: StaticString,
        route_prefix: StaticString = StaticString(""),
    ](self, mod: Mod) -> Configurator[
        ActionInclude[
            Self.Actions, Mod.ActionsType, include_name, route_prefix
        ],
        Self.Extensions | Mod.ExtensionsMask,
        Self.IdentityCaps | Mod.IdentityCapsMask,
        Self.IdentityPolicies | Mod.IdentityPoliciesMask,
        Self.TaskWidth,
        MergedAppState[Self.AppState, Mod.AppStateType],
    ]:
        """Include a reusable `Configurator` / `MerConfig` module with scoped
        `includepath` and optional `route_prefix`.
        """
        comptime assert (
            Self.AppState == NoneType
            or Mod.AppStateType == NoneType
            or Self.AppState == Mod.AppStateType
        ), (
            "ConfigurationError: included module declares conflicting"
            " AppStateType"
        )
        _ = mod
        return Configurator[
            ActionInclude[
                Self.Actions, Mod.ActionsType, include_name, route_prefix
            ],
            Self.Extensions | Mod.ExtensionsMask,
            Self.IdentityCaps | Mod.IdentityCapsMask,
            Self.IdentityPolicies | Mod.IdentityPoliciesMask,
            Self.TaskWidth,
            MergedAppState[Self.AppState, Mod.AppStateType],
        ]()

    def include_type[
        Mod: MerConfigSpec,
        include_name: StaticString,
        route_prefix: StaticString = StaticString(""),
    ](self) -> Configurator[
        ActionInclude[
            Self.Actions, Mod.ActionsType, include_name, route_prefix
        ],
        Self.Extensions | Mod.ExtensionsMask,
        Self.IdentityCaps | Mod.IdentityCapsMask,
        Self.IdentityPolicies | Mod.IdentityPoliciesMask,
        Self.TaskWidth,
        MergedAppState[Self.AppState, Mod.AppStateType],
    ]:
        """Type-parameter variant of `include` for pure `comptime` plugin types.
        """
        comptime assert (
            Self.AppState == NoneType
            or Mod.AppStateType == NoneType
            or Self.AppState == Mod.AppStateType
        ), (
            "ConfigurationError: included module declares conflicting"
            " AppStateType"
        )
        return Configurator[
            ActionInclude[
                Self.Actions, Mod.ActionsType, include_name, route_prefix
            ],
            Self.Extensions | Mod.ExtensionsMask,
            Self.IdentityCaps | Mod.IdentityCapsMask,
            Self.IdentityPolicies | Mod.IdentityPoliciesMask,
            Self.TaskWidth,
            MergedAppState[Self.AppState, Mod.AppStateType],
        ]()

    def route_prefix_context[
        Mod: MerConfigSpec,
        //,
        route_prefix: StaticString,
    ](self, mod: Mod) -> Configurator[
        ActionPrefixScope[Self.Actions, Mod.ActionsType, route_prefix],
        Self.Extensions | Mod.ExtensionsMask,
        Self.IdentityCaps | Mod.IdentityCapsMask,
        Self.IdentityPolicies | Mod.IdentityPoliciesMask,
        Self.TaskWidth,
        MergedAppState[Self.AppState, Mod.AppStateType],
    ]:
        """Apply `route_prefix` to a group of routes/views WITHOUT changing `includepath`.
        """
        comptime assert (
            Self.AppState == NoneType
            or Mod.AppStateType == NoneType
            or Self.AppState == Mod.AppStateType
        ), (
            "ConfigurationError: included module declares conflicting"
            " AppStateType"
        )
        _ = mod
        return Configurator[
            ActionPrefixScope[Self.Actions, Mod.ActionsType, route_prefix],
            Self.Extensions | Mod.ExtensionsMask,
            Self.IdentityCaps | Mod.IdentityCapsMask,
            Self.IdentityPolicies | Mod.IdentityPoliciesMask,
            Self.TaskWidth,
            MergedAppState[Self.AppState, Mod.AppStateType],
        ]()

    def enable_extension[
        ExtFlags: UInt32
    ](self) -> Configurator[
        Self.Actions,
        Self.Extensions | ExtFlags,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        """Enable one or more `MER_EXT_*` opt-in capability flags."""
        return Configurator[
            Self.Actions,
            Self.Extensions | ExtFlags,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def with_identity_capabilities[
        Caps: UInt32, Policies: UInt32
    ](self) -> Configurator[
        Self.Actions,
        Self.Extensions,
        Caps,
        Policies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        """Narrow or specify `IdentityHandle[Caps, Policies]` compile-time capability gates.
        """
        return Configurator[
            Self.Actions,
            Self.Extensions,
            Caps,
            Policies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def with_task_width[
        Width: Int
    ](self) -> Configurator[
        Self.Actions,
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Width,
        Self.AppState,
    ]:
        """Set `MAXCPUProvider[Width]` lane width when `MER_EXT_MAX_TASKS` is enabled.
        """
        comptime assert Width > 0, "TaskWidth must be strictly positive"
        return Configurator[
            Self.Actions,
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Width,
            Self.AppState,
        ]()

    def with_app_state[
        State: Movable & Deinitable
    ](self) -> Configurator[
        Self.Actions,
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        State,
    ]:
        """Attach an optional zero-cost application state type `State` to `MerServices` and `MerEnv`.
        """
        require_owned_capture[State]()
        return Configurator[
            Self.Actions,
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            State,
        ]()

    # -----------------------------------------------------------------------
    # Phase 0: SecurityPolicy, RootFactory, Session, Locale, CSRF defaults
    # -----------------------------------------------------------------------

    def set_security_policy[
        PolicyType: AnyType
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions,
            SingletonAction[
                ACTION_SECURITY_POLICY, DISC_SECURITY_POLICY, PolicyType
            ],
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        return Configurator[
            ActionAppend[
                Self.Actions,
                SingletonAction[
                    ACTION_SECURITY_POLICY, DISC_SECURITY_POLICY, PolicyType
                ],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def set_root_factory[
        FactoryType: AnyType
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions,
            SingletonAction[
                ACTION_ROOT_FACTORY, DISC_ROOT_FACTORY, FactoryType
            ],
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        comptime assert (
            conforms_to(FactoryType, RootFactory)
            or conforms_to(FactoryType, MerSyncCallableRootFactory)
            or conforms_to(FactoryType, MerEffectCallableRootFactory)
        ), (
            "ConfigurationError: set_root_factory requires a type conforming"
            " to RootFactory, MerSyncCallableRootFactory, or"
            " MerEffectCallableRootFactory"
        )
        return Configurator[
            ActionAppend[
                Self.Actions,
                SingletonAction[
                    ACTION_ROOT_FACTORY, DISC_ROOT_FACTORY, FactoryType
                ],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def set_session_factory[
        FactoryType: AnyType
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions,
            SingletonAction[
                ACTION_SESSION_FACTORY, DISC_SESSION_FACTORY, FactoryType
            ],
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        return Configurator[
            ActionAppend[
                Self.Actions,
                SingletonAction[
                    ACTION_SESSION_FACTORY, DISC_SESSION_FACTORY, FactoryType
                ],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def set_locale_negotiator[
        NegotiatorType: AnyType
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions,
            SingletonAction[
                ACTION_LOCALE_NEGOTIATOR,
                DISC_LOCALE_NEGOTIATOR,
                NegotiatorType,
            ],
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        return Configurator[
            ActionAppend[
                Self.Actions,
                SingletonAction[
                    ACTION_LOCALE_NEGOTIATOR,
                    DISC_LOCALE_NEGOTIATOR,
                    NegotiatorType,
                ],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def set_default_csrf_options[
        require_csrf: Bool = True
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions,
            SingletonAction[
                ACTION_DEFAULT_CSRF,
                DISC_DEFAULT_CSRF,
                NoTarget,
                StaticString(""),
                ACT_FLAG_REQUIRE_CSRF if require_csrf else ACT_FLAG_NONE,
            ],
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        return Configurator[
            ActionAppend[
                Self.Actions,
                SingletonAction[
                    ACTION_DEFAULT_CSRF,
                    DISC_DEFAULT_CSRF,
                    NoTarget,
                    StaticString(""),
                    ACT_FLAG_REQUIRE_CSRF if require_csrf else ACT_FLAG_NONE,
                ],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def add_locales[
        BundleType: AnyType = NoTarget,
        default_locale: StaticString = StaticString("en-US"),
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions,
            SingletonAction[
                ACTION_LOCALES, DISC_LOCALES, BundleType, default_locale
            ],
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        return Configurator[
            ActionAppend[
                Self.Actions,
                SingletonAction[
                    ACTION_LOCALES, DISC_LOCALES, BundleType, default_locale
                ],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    # -----------------------------------------------------------------------
    # Phase 1: Renderers, Predicates, Tweens, View Derivers
    # -----------------------------------------------------------------------

    def add_renderer[
        name: StaticString,
        RendererType: AnyType = NoTarget,
    ](self) -> Configurator[
        ActionAppend[Self.Actions, RendererAction[name, RendererType]],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        return Configurator[
            ActionAppend[Self.Actions, RendererAction[name, RendererType]],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def override_renderer[
        target_name: StaticString,
        replacement_name: StaticString,
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions, OverrideRendererAction[target_name, replacement_name]
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        return Configurator[
            ActionAppend[
                Self.Actions,
                OverrideRendererAction[target_name, replacement_name],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def add_route_predicate[
        name: StaticString,
        PredType: AnyType = NoTarget,
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions, PredicateAction[name, PRED_KIND_ROUTE, PredType]
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        return Configurator[
            ActionAppend[
                Self.Actions, PredicateAction[name, PRED_KIND_ROUTE, PredType]
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def add_view_predicate[
        name: StaticString,
        PredType: AnyType = NoTarget,
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions, PredicateAction[name, PRED_KIND_VIEW, PredType]
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        return Configurator[
            ActionAppend[
                Self.Actions, PredicateAction[name, PRED_KIND_VIEW, PredType]
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def add_subscriber_predicate[
        name: StaticString,
        PredType: AnyType = NoTarget,
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions, PredicateAction[name, PRED_KIND_SUBSCRIBER, PredType]
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        return Configurator[
            ActionAppend[
                Self.Actions,
                PredicateAction[name, PRED_KIND_SUBSCRIBER, PredType],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def add_tween[
        E: Movable & Deinitable,
        R: HasMemory & Deinitable,
        //,
        name: StaticString,
        tween_fn: MerTweenFn[E, R],
        over: StaticString = StaticString(""),
        under: StaticString = StaticString(""),
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions,
            TweenAction[name, TweenBinding[E, R, tween_fn], over, under],
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        """Bind a real `MerTweenFn[E, R]` function directly into the topological tween chain.
        """
        return Configurator[
            ActionAppend[
                Self.Actions,
                TweenAction[name, TweenBinding[E, R, tween_fn], over, under],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def add_tween[
        name: StaticString,
        TweenType: AnyType = NoTarget,
        over: StaticString = StaticString(""),
        under: StaticString = StaticString(""),
    ](self) -> Configurator[
        ActionAppend[Self.Actions, TweenAction[name, TweenType, over, under]],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        return Configurator[
            ActionAppend[
                Self.Actions, TweenAction[name, TweenType, over, under]
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def add_view_deriver[
        name: StaticString,
        DeriverType: AnyType = NoTarget,
        over: StaticString = StaticString(""),
        under: StaticString = StaticString(""),
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions, DeriverAction[name, DeriverType, over, under]
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        return Configurator[
            ActionAppend[
                Self.Actions, DeriverAction[name, DeriverType, over, under]
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    # -----------------------------------------------------------------------
    # Phase 2: Routes & Static Views (Default Method = `ANY`)
    # -----------------------------------------------------------------------

    def add_route[
        name: StaticString,
        pattern: StaticString,
        method_mask: UInt32 = ANY,
        FactoryType: AnyType = NoTarget,
        traverse: StaticString = StaticString(""),
        fast_sync: Bool = False,
        PredType: AnyType = NoTarget,
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions,
            RouteAction[
                name,
                pattern,
                method_mask,
                FactoryType,
                traverse,
                ACT_FLAG_FAST_SYNC if fast_sync else ACT_FLAG_NONE,
                PredType,
            ],
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        return Configurator[
            ActionAppend[
                Self.Actions,
                RouteAction[
                    name,
                    pattern,
                    method_mask,
                    FactoryType,
                    traverse,
                    ACT_FLAG_FAST_SYNC if fast_sync else ACT_FLAG_NONE,
                    PredType,
                ],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def add_static_view[
        name: StaticString,
        prefix: StaticString,
        AssetsType: AnyType = NoTarget,
        is_vite: Bool = False,
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions,
            StaticViewAction[
                name,
                prefix,
                AssetsType,
                ACT_FLAG_STATIC_VITE if is_vite else ACT_FLAG_NONE,
            ],
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        return Configurator[
            ActionAppend[
                Self.Actions,
                StaticViewAction[
                    name,
                    prefix,
                    AssetsType,
                    ACT_FLAG_STATIC_VITE if is_vite else ACT_FLAG_NONE,
                ],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    # -----------------------------------------------------------------------
    # Phase 3: Views (Direct Function Bindings + Type-Parameter Overload)
    # -----------------------------------------------------------------------

    def add_view[
        R: HasMemory & Deinitable,
        //,
        handler: def(mut MerRequest[R]) thin -> MerResponse,
        route: StaticString = StaticString(""),
        ContextType: AnyType = AnyContext,
        name: StaticString = StaticString(""),
        renderer: StaticString = StaticString(""),
        permission: StaticString = StaticString(""),
        wrapper: StaticString = StaticString(""),
        method_mask: UInt32 = ANY,
        accept: StaticString = StaticString(""),
        phash: StaticString = StaticString(""),
        predicate_weight: Int = 0,
        require_csrf: Bool = False,
        exempt_csrf: Bool = False,
        PredType: AnyType = NoTarget,
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions,
            ViewAction[
                SyncMutView[R, handler],
                route,
                ContextType,
                name,
                renderer,
                permission,
                wrapper,
                method_mask,
                accept,
                phash,
                predicate_weight,
                (ACT_FLAG_REQUIRE_CSRF if require_csrf else ACT_FLAG_NONE)
                | (ACT_FLAG_EXEMPT_CSRF if exempt_csrf else ACT_FLAG_NONE),
                PredType,
            ],
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        return Configurator[
            ActionAppend[
                Self.Actions,
                ViewAction[
                    SyncMutView[R, handler],
                    route,
                    ContextType,
                    name,
                    renderer,
                    permission,
                    wrapper,
                    method_mask,
                    accept,
                    phash,
                    predicate_weight,
                    (ACT_FLAG_REQUIRE_CSRF if require_csrf else ACT_FLAG_NONE)
                    | (ACT_FLAG_EXEMPT_CSRF if exempt_csrf else ACT_FLAG_NONE),
                    PredType,
                ],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def add_view[
        R: HasMemory & Deinitable,
        //,
        handler: def(mut MerRequest[R]) thin -> String,
        route: StaticString = StaticString(""),
        ContextType: AnyType = AnyContext,
        name: StaticString = StaticString(""),
        renderer: StaticString = StaticString(""),
        permission: StaticString = StaticString(""),
        wrapper: StaticString = StaticString(""),
        method_mask: UInt32 = ANY,
        accept: StaticString = StaticString(""),
        phash: StaticString = StaticString(""),
        predicate_weight: Int = 0,
        require_csrf: Bool = False,
        exempt_csrf: Bool = False,
        PredType: AnyType = NoTarget,
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions,
            ViewAction[
                SyncMutStringView[R, handler],
                route,
                ContextType,
                name,
                renderer,
                permission,
                wrapper,
                method_mask,
                accept,
                phash,
                predicate_weight,
                (ACT_FLAG_REQUIRE_CSRF if require_csrf else ACT_FLAG_NONE)
                | (ACT_FLAG_EXEMPT_CSRF if exempt_csrf else ACT_FLAG_NONE),
                PredType,
            ],
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        return Configurator[
            ActionAppend[
                Self.Actions,
                ViewAction[
                    SyncMutStringView[R, handler],
                    route,
                    ContextType,
                    name,
                    renderer,
                    permission,
                    wrapper,
                    method_mask,
                    accept,
                    phash,
                    predicate_weight,
                    (ACT_FLAG_REQUIRE_CSRF if require_csrf else ACT_FLAG_NONE)
                    | (ACT_FLAG_EXEMPT_CSRF if exempt_csrf else ACT_FLAG_NONE),
                    PredType,
                ],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def add_view[
        E: Movable & Deinitable,
        R: HasMemory & Deinitable,
        //,
        handler: MerHandler[E, R],
        route: StaticString = StaticString(""),
        ContextType: AnyType = AnyContext,
        name: StaticString = StaticString(""),
        renderer: StaticString = StaticString(""),
        permission: StaticString = StaticString(""),
        wrapper: StaticString = StaticString(""),
        method_mask: UInt32 = ANY,
        accept: StaticString = StaticString(""),
        phash: StaticString = StaticString(""),
        predicate_weight: Int = 0,
        require_csrf: Bool = False,
        exempt_csrf: Bool = False,
        PredType: AnyType = NoTarget,
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions,
            ViewAction[
                EffectView[E, R, handler],
                route,
                ContextType,
                name,
                renderer,
                permission,
                wrapper,
                method_mask,
                accept,
                phash,
                predicate_weight,
                (ACT_FLAG_REQUIRE_CSRF if require_csrf else ACT_FLAG_NONE)
                | (ACT_FLAG_EXEMPT_CSRF if exempt_csrf else ACT_FLAG_NONE),
                PredType,
            ],
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        return Configurator[
            ActionAppend[
                Self.Actions,
                ViewAction[
                    EffectView[E, R, handler],
                    route,
                    ContextType,
                    name,
                    renderer,
                    permission,
                    wrapper,
                    method_mask,
                    accept,
                    phash,
                    predicate_weight,
                    (ACT_FLAG_REQUIRE_CSRF if require_csrf else ACT_FLAG_NONE)
                    | (ACT_FLAG_EXEMPT_CSRF if exempt_csrf else ACT_FLAG_NONE),
                    PredType,
                ],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def add_view[
        E: Movable & Deinitable,
        R: HasMemory & Deinitable,
        //,
        handler: def(mut MerRequest[R]) thin raises MerError[E] -> MerResponse,
        route: StaticString = StaticString(""),
        ContextType: AnyType = AnyContext,
        name: StaticString = StaticString(""),
        renderer: StaticString = StaticString(""),
        permission: StaticString = StaticString(""),
        wrapper: StaticString = StaticString(""),
        method_mask: UInt32 = ANY,
        accept: StaticString = StaticString(""),
        phash: StaticString = StaticString(""),
        predicate_weight: Int = 0,
        require_csrf: Bool = False,
        exempt_csrf: Bool = False,
        PredType: AnyType = NoTarget,
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions,
            ViewAction[
                SyncRaisingView[E, R, handler],
                route,
                ContextType,
                name,
                renderer,
                permission,
                wrapper,
                method_mask,
                accept,
                phash,
                predicate_weight,
                (ACT_FLAG_REQUIRE_CSRF if require_csrf else ACT_FLAG_NONE)
                | (ACT_FLAG_EXEMPT_CSRF if exempt_csrf else ACT_FLAG_NONE),
                PredType,
            ],
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        return Configurator[
            ActionAppend[
                Self.Actions,
                ViewAction[
                    SyncRaisingView[E, R, handler],
                    route,
                    ContextType,
                    name,
                    renderer,
                    permission,
                    wrapper,
                    method_mask,
                    accept,
                    phash,
                    predicate_weight,
                    (ACT_FLAG_REQUIRE_CSRF if require_csrf else ACT_FLAG_NONE)
                    | (ACT_FLAG_EXEMPT_CSRF if exempt_csrf else ACT_FLAG_NONE),
                    PredType,
                ],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def add_view[
        R: HasMemory & Deinitable,
        Node: HtmlNode,
        //,
        handler: def(mut MerRequest[R]) thin -> Node,
        route: StaticString = StaticString(""),
        ContextType: AnyType = AnyContext,
        name: StaticString = StaticString(""),
        renderer: StaticString = StaticString(""),
        permission: StaticString = StaticString(""),
        wrapper: StaticString = StaticString(""),
        method_mask: UInt32 = ANY,
        accept: StaticString = StaticString(""),
        phash: StaticString = StaticString(""),
        predicate_weight: Int = 0,
        require_csrf: Bool = False,
        exempt_csrf: Bool = False,
        PredType: AnyType = NoTarget,
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions,
            ViewAction[
                SyncMutHtmlView[R, Node, handler],
                route,
                ContextType,
                name,
                renderer,
                permission,
                wrapper,
                method_mask,
                accept,
                phash,
                predicate_weight,
                (ACT_FLAG_REQUIRE_CSRF if require_csrf else ACT_FLAG_NONE)
                | (ACT_FLAG_EXEMPT_CSRF if exempt_csrf else ACT_FLAG_NONE),
                PredType,
            ],
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        """Bind a sync `HtmlNode` view (accepts both read-only and `mut` `MerRequest[R]`).
        """
        return Configurator[
            ActionAppend[
                Self.Actions,
                ViewAction[
                    SyncMutHtmlView[R, Node, handler],
                    route,
                    ContextType,
                    name,
                    renderer,
                    permission,
                    wrapper,
                    method_mask,
                    accept,
                    phash,
                    predicate_weight,
                    (ACT_FLAG_REQUIRE_CSRF if require_csrf else ACT_FLAG_NONE)
                    | (ACT_FLAG_EXEMPT_CSRF if exempt_csrf else ACT_FLAG_NONE),
                    PredType,
                ],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def add_view[
        E: Movable & Deinitable,
        R: HasMemory & Deinitable,
        Node: HtmlNode,
        //,
        handler: def(mut MerRequest[R]) thin raises MerError[E] -> Node,
        route: StaticString = StaticString(""),
        ContextType: AnyType = AnyContext,
        name: StaticString = StaticString(""),
        renderer: StaticString = StaticString(""),
        permission: StaticString = StaticString(""),
        wrapper: StaticString = StaticString(""),
        method_mask: UInt32 = ANY,
        accept: StaticString = StaticString(""),
        phash: StaticString = StaticString(""),
        predicate_weight: Int = 0,
        require_csrf: Bool = False,
        exempt_csrf: Bool = False,
        PredType: AnyType = NoTarget,
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions,
            ViewAction[
                SyncRaisingHtmlView[E, R, Node, handler],
                route,
                ContextType,
                name,
                renderer,
                permission,
                wrapper,
                method_mask,
                accept,
                phash,
                predicate_weight,
                (ACT_FLAG_REQUIRE_CSRF if require_csrf else ACT_FLAG_NONE)
                | (ACT_FLAG_EXEMPT_CSRF if exempt_csrf else ACT_FLAG_NONE),
                PredType,
            ],
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        """Bind a raising sync `HtmlNode` view rendered automatically through `HtmlRenderer[Node]`.
        """
        return Configurator[
            ActionAppend[
                Self.Actions,
                ViewAction[
                    SyncRaisingHtmlView[E, R, Node, handler],
                    route,
                    ContextType,
                    name,
                    renderer,
                    permission,
                    wrapper,
                    method_mask,
                    accept,
                    phash,
                    predicate_weight,
                    (ACT_FLAG_REQUIRE_CSRF if require_csrf else ACT_FLAG_NONE)
                    | (ACT_FLAG_EXEMPT_CSRF if exempt_csrf else ACT_FLAG_NONE),
                    PredType,
                ],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def add_view[
        E: Movable & Deinitable,
        R: HasMemory & Deinitable,
        Node: HtmlNode,
        //,
        handler: def(mut MerRequest[R]) thin -> Effect[Node, MerError[E], R],
        route: StaticString = StaticString(""),
        ContextType: AnyType = AnyContext,
        name: StaticString = StaticString(""),
        renderer: StaticString = StaticString(""),
        permission: StaticString = StaticString(""),
        wrapper: StaticString = StaticString(""),
        method_mask: UInt32 = ANY,
        accept: StaticString = StaticString(""),
        phash: StaticString = StaticString(""),
        predicate_weight: Int = 0,
        require_csrf: Bool = False,
        exempt_csrf: Bool = False,
        PredType: AnyType = NoTarget,
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions,
            ViewAction[
                EffectHtmlView[E, R, Node, handler],
                route,
                ContextType,
                name,
                renderer,
                permission,
                wrapper,
                method_mask,
                accept,
                phash,
                predicate_weight,
                (ACT_FLAG_REQUIRE_CSRF if require_csrf else ACT_FLAG_NONE)
                | (ACT_FLAG_EXEMPT_CSRF if exempt_csrf else ACT_FLAG_NONE),
                PredType,
            ],
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        """Bind an effectful `Effect[Node, MerError[E], R]` `HtmlNode` view."""
        return Configurator[
            ActionAppend[
                Self.Actions,
                ViewAction[
                    EffectHtmlView[E, R, Node, handler],
                    route,
                    ContextType,
                    name,
                    renderer,
                    permission,
                    wrapper,
                    method_mask,
                    accept,
                    phash,
                    predicate_weight,
                    (ACT_FLAG_REQUIRE_CSRF if require_csrf else ACT_FLAG_NONE)
                    | (ACT_FLAG_EXEMPT_CSRF if exempt_csrf else ACT_FLAG_NONE),
                    PredType,
                ],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def add_view[
        R: HasMemory & Deinitable,
        T: MerJsonWritable,
        //,
        handler: def(mut MerRequest[R]) thin -> T,
        route: StaticString = StaticString(""),
        ContextType: AnyType = AnyContext,
        name: StaticString = StaticString(""),
        renderer: StaticString = StaticString(""),
        permission: StaticString = StaticString(""),
        wrapper: StaticString = StaticString(""),
        method_mask: UInt32 = ANY,
        accept: StaticString = StaticString(""),
        phash: StaticString = StaticString(""),
        predicate_weight: Int = 0,
        require_csrf: Bool = False,
        exempt_csrf: Bool = False,
        PredType: AnyType = NoTarget,
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions,
            ViewAction[
                SyncMutJsonWritableView[R, T, handler],
                route,
                ContextType,
                name,
                renderer,
                permission,
                wrapper,
                method_mask,
                accept,
                phash,
                predicate_weight,
                (ACT_FLAG_REQUIRE_CSRF if require_csrf else ACT_FLAG_NONE)
                | (ACT_FLAG_EXEMPT_CSRF if exempt_csrf else ACT_FLAG_NONE),
                PredType,
            ],
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        """Bind a sync `MerJsonWritable` view (accepts both read-only and `mut` `MerRequest[R]`).
        """
        return Configurator[
            ActionAppend[
                Self.Actions,
                ViewAction[
                    SyncMutJsonWritableView[R, T, handler],
                    route,
                    ContextType,
                    name,
                    renderer,
                    permission,
                    wrapper,
                    method_mask,
                    accept,
                    phash,
                    predicate_weight,
                    (ACT_FLAG_REQUIRE_CSRF if require_csrf else ACT_FLAG_NONE)
                    | (ACT_FLAG_EXEMPT_CSRF if exempt_csrf else ACT_FLAG_NONE),
                    PredType,
                ],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def add_view[
        E: Movable & Deinitable,
        R: HasMemory & Deinitable,
        T: MerJsonWritable,
        //,
        handler: def(mut MerRequest[R]) thin raises MerError[E] -> T,
        route: StaticString = StaticString(""),
        ContextType: AnyType = AnyContext,
        name: StaticString = StaticString(""),
        renderer: StaticString = StaticString(""),
        permission: StaticString = StaticString(""),
        wrapper: StaticString = StaticString(""),
        method_mask: UInt32 = ANY,
        accept: StaticString = StaticString(""),
        phash: StaticString = StaticString(""),
        predicate_weight: Int = 0,
        require_csrf: Bool = False,
        exempt_csrf: Bool = False,
        PredType: AnyType = NoTarget,
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions,
            ViewAction[
                SyncRaisingJsonWritableView[E, R, T, handler],
                route,
                ContextType,
                name,
                renderer,
                permission,
                wrapper,
                method_mask,
                accept,
                phash,
                predicate_weight,
                (ACT_FLAG_REQUIRE_CSRF if require_csrf else ACT_FLAG_NONE)
                | (ACT_FLAG_EXEMPT_CSRF if exempt_csrf else ACT_FLAG_NONE),
                PredType,
            ],
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        """Bind a raising sync `MerJsonWritable` view rendered automatically via `JsonWriter`.
        """
        return Configurator[
            ActionAppend[
                Self.Actions,
                ViewAction[
                    SyncRaisingJsonWritableView[E, R, T, handler],
                    route,
                    ContextType,
                    name,
                    renderer,
                    permission,
                    wrapper,
                    method_mask,
                    accept,
                    phash,
                    predicate_weight,
                    (ACT_FLAG_REQUIRE_CSRF if require_csrf else ACT_FLAG_NONE)
                    | (ACT_FLAG_EXEMPT_CSRF if exempt_csrf else ACT_FLAG_NONE),
                    PredType,
                ],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def add_view[
        E: Movable & Deinitable,
        R: HasMemory & Deinitable,
        T: MerJsonWritable,
        //,
        handler: def(mut MerRequest[R]) thin -> Effect[T, MerError[E], R],
        route: StaticString = StaticString(""),
        ContextType: AnyType = AnyContext,
        name: StaticString = StaticString(""),
        renderer: StaticString = StaticString(""),
        permission: StaticString = StaticString(""),
        wrapper: StaticString = StaticString(""),
        method_mask: UInt32 = ANY,
        accept: StaticString = StaticString(""),
        phash: StaticString = StaticString(""),
        predicate_weight: Int = 0,
        require_csrf: Bool = False,
        exempt_csrf: Bool = False,
        PredType: AnyType = NoTarget,
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions,
            ViewAction[
                EffectJsonWritableView[E, R, T, handler],
                route,
                ContextType,
                name,
                renderer,
                permission,
                wrapper,
                method_mask,
                accept,
                phash,
                predicate_weight,
                (ACT_FLAG_REQUIRE_CSRF if require_csrf else ACT_FLAG_NONE)
                | (ACT_FLAG_EXEMPT_CSRF if exempt_csrf else ACT_FLAG_NONE),
                PredType,
            ],
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        """Bind an effectful `Effect[T, MerError[E], R]` `MerJsonWritable` view.
        """
        return Configurator[
            ActionAppend[
                Self.Actions,
                ViewAction[
                    EffectJsonWritableView[E, R, T, handler],
                    route,
                    ContextType,
                    name,
                    renderer,
                    permission,
                    wrapper,
                    method_mask,
                    accept,
                    phash,
                    predicate_weight,
                    (ACT_FLAG_REQUIRE_CSRF if require_csrf else ACT_FLAG_NONE)
                    | (ACT_FLAG_EXEMPT_CSRF if exempt_csrf else ACT_FLAG_NONE),
                    PredType,
                ],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def add_view[
        HandlerType: AnyType = NoTarget,
        route: StaticString = StaticString(""),
        ContextType: AnyType = AnyContext,
        name: StaticString = StaticString(""),
        renderer: StaticString = StaticString(""),
        permission: StaticString = StaticString(""),
        wrapper: StaticString = StaticString(""),
        method_mask: UInt32 = ANY,
        accept: StaticString = StaticString(""),
        phash: StaticString = StaticString(""),
        predicate_weight: Int = 0,
        require_csrf: Bool = False,
        exempt_csrf: Bool = False,
        PredType: AnyType = NoTarget,
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions,
            ViewAction[
                HandlerType,
                route,
                ContextType,
                name,
                renderer,
                permission,
                wrapper,
                method_mask,
                accept,
                phash,
                predicate_weight,
                (ACT_FLAG_REQUIRE_CSRF if require_csrf else ACT_FLAG_NONE)
                | (ACT_FLAG_EXEMPT_CSRF if exempt_csrf else ACT_FLAG_NONE),
                PredType,
            ],
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        return Configurator[
            ActionAppend[
                Self.Actions,
                ViewAction[
                    HandlerType,
                    route,
                    ContextType,
                    name,
                    renderer,
                    permission,
                    wrapper,
                    method_mask,
                    accept,
                    phash,
                    predicate_weight,
                    (ACT_FLAG_REQUIRE_CSRF if require_csrf else ACT_FLAG_NONE)
                    | (ACT_FLAG_EXEMPT_CSRF if exempt_csrf else ACT_FLAG_NONE),
                    PredType,
                ],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    # -----------------------------------------------------------------------
    # Phase 3: Exception Views (Direct Function Bindings + Type Overload)
    # -----------------------------------------------------------------------

    def add_exception_view[
        E: Movable & Deinitable,
        R: HasMemory & Deinitable,
        //,
        handler: def(mut MerRequest[R], var MerError[E], mut R) thin -> Effect[
            MerResponse, MerError[E], R
        ],
        ExcType: AnyType = AnyContext,
        route: StaticString = StaticString(""),
        renderer: StaticString = StaticString(""),
        method_mask: UInt32 = ANY,
        accept: StaticString = StaticString(""),
        phash: StaticString = StaticString(""),
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions,
            ExceptionViewAction[
                EffectExceptionView[E, R, handler],
                ExcType,
                ACTION_EXCEPTION_VIEW,
                DISC_EXCEPTION_VIEW,
                route,
                renderer,
                method_mask,
                accept,
                phash,
            ],
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        return Configurator[
            ActionAppend[
                Self.Actions,
                ExceptionViewAction[
                    EffectExceptionView[E, R, handler],
                    ExcType,
                    ACTION_EXCEPTION_VIEW,
                    DISC_EXCEPTION_VIEW,
                    route,
                    renderer,
                    method_mask,
                    accept,
                    phash,
                ],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def add_exception_view[
        E: Movable & Deinitable,
        R: HasMemory & Deinitable,
        //,
        handler: def(mut MerRequest[R], var MerError[E]) thin -> Effect[
            MerResponse, MerError[E], R
        ],
        ExcType: AnyType = AnyContext,
        route: StaticString = StaticString(""),
        renderer: StaticString = StaticString(""),
        method_mask: UInt32 = ANY,
        accept: StaticString = StaticString(""),
        phash: StaticString = StaticString(""),
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions,
            ExceptionViewAction[
                EffectErrExceptionView[E, R, handler],
                ExcType,
                ACTION_EXCEPTION_VIEW,
                DISC_EXCEPTION_VIEW,
                route,
                renderer,
                method_mask,
                accept,
                phash,
            ],
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        return Configurator[
            ActionAppend[
                Self.Actions,
                ExceptionViewAction[
                    EffectErrExceptionView[E, R, handler],
                    ExcType,
                    ACTION_EXCEPTION_VIEW,
                    DISC_EXCEPTION_VIEW,
                    route,
                    renderer,
                    method_mask,
                    accept,
                    phash,
                ],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def add_exception_view[
        E: Movable & Deinitable,
        R: HasMemory & Deinitable,
        //,
        handler: MerHandler[E, R],
        ExcType: AnyType = AnyContext,
        route: StaticString = StaticString(""),
        renderer: StaticString = StaticString(""),
        method_mask: UInt32 = ANY,
        accept: StaticString = StaticString(""),
        phash: StaticString = StaticString(""),
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions,
            ExceptionViewAction[
                EffectHandlerExceptionView[E, R, handler],
                ExcType,
                ACTION_EXCEPTION_VIEW,
                DISC_EXCEPTION_VIEW,
                route,
                renderer,
                method_mask,
                accept,
                phash,
            ],
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        return Configurator[
            ActionAppend[
                Self.Actions,
                ExceptionViewAction[
                    EffectHandlerExceptionView[E, R, handler],
                    ExcType,
                    ACTION_EXCEPTION_VIEW,
                    DISC_EXCEPTION_VIEW,
                    route,
                    renderer,
                    method_mask,
                    accept,
                    phash,
                ],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def add_exception_view[
        R: HasMemory & Deinitable,
        //,
        handler: def(mut MerRequest[R]) thin -> MerResponse,
        ExcType: AnyType = AnyContext,
        route: StaticString = StaticString(""),
        renderer: StaticString = StaticString(""),
        method_mask: UInt32 = ANY,
        accept: StaticString = StaticString(""),
        phash: StaticString = StaticString(""),
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions,
            ExceptionViewAction[
                SyncMutExceptionView[R, handler],
                ExcType,
                ACTION_EXCEPTION_VIEW,
                DISC_EXCEPTION_VIEW,
                route,
                renderer,
                method_mask,
                accept,
                phash,
            ],
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        return Configurator[
            ActionAppend[
                Self.Actions,
                ExceptionViewAction[
                    SyncMutExceptionView[R, handler],
                    ExcType,
                    ACTION_EXCEPTION_VIEW,
                    DISC_EXCEPTION_VIEW,
                    route,
                    renderer,
                    method_mask,
                    accept,
                    phash,
                ],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def add_exception_view[
        R: HasMemory & Deinitable,
        Node: HtmlNode,
        //,
        handler: def(mut MerRequest[R]) thin -> Node,
        ExcType: AnyType = AnyContext,
        route: StaticString = StaticString(""),
        renderer: StaticString = StaticString(""),
        method_mask: UInt32 = ANY,
        accept: StaticString = StaticString(""),
        phash: StaticString = StaticString(""),
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions,
            ExceptionViewAction[
                SyncMutHtmlExceptionView[R, Node, handler],
                ExcType,
                ACTION_EXCEPTION_VIEW,
                DISC_EXCEPTION_VIEW,
                route,
                renderer,
                method_mask,
                accept,
                phash,
            ],
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        """Bind a sync `HtmlNode` exception view (accepts both read-only and `mut` `MerRequest[R]`).
        """
        return Configurator[
            ActionAppend[
                Self.Actions,
                ExceptionViewAction[
                    SyncMutHtmlExceptionView[R, Node, handler],
                    ExcType,
                    ACTION_EXCEPTION_VIEW,
                    DISC_EXCEPTION_VIEW,
                    route,
                    renderer,
                    method_mask,
                    accept,
                    phash,
                ],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def add_exception_view[
        R: HasMemory & Deinitable,
        T: MerJsonWritable,
        //,
        handler: def(mut MerRequest[R]) thin -> T,
        ExcType: AnyType = AnyContext,
        route: StaticString = StaticString(""),
        renderer: StaticString = StaticString(""),
        method_mask: UInt32 = ANY,
        accept: StaticString = StaticString(""),
        phash: StaticString = StaticString(""),
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions,
            ExceptionViewAction[
                SyncMutJsonWritableExceptionView[R, T, handler],
                ExcType,
                ACTION_EXCEPTION_VIEW,
                DISC_EXCEPTION_VIEW,
                route,
                renderer,
                method_mask,
                accept,
                phash,
            ],
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        """Bind a sync `MerJsonWritable` exception view (accepts both read-only and `mut` `MerRequest[R]`).
        """
        return Configurator[
            ActionAppend[
                Self.Actions,
                ExceptionViewAction[
                    SyncMutJsonWritableExceptionView[R, T, handler],
                    ExcType,
                    ACTION_EXCEPTION_VIEW,
                    DISC_EXCEPTION_VIEW,
                    route,
                    renderer,
                    method_mask,
                    accept,
                    phash,
                ],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def add_exception_view[
        HandlerType: AnyType = NoTarget,
        ExcType: AnyType = AnyContext,
        route: StaticString = StaticString(""),
        renderer: StaticString = StaticString(""),
        method_mask: UInt32 = ANY,
        accept: StaticString = StaticString(""),
        phash: StaticString = StaticString(""),
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions,
            ExceptionViewAction[
                HandlerType,
                ExcType,
                ACTION_EXCEPTION_VIEW,
                DISC_EXCEPTION_VIEW,
                route,
                renderer,
                method_mask,
                accept,
                phash,
            ],
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        return Configurator[
            ActionAppend[
                Self.Actions,
                ExceptionViewAction[
                    HandlerType,
                    ExcType,
                    ACTION_EXCEPTION_VIEW,
                    DISC_EXCEPTION_VIEW,
                    route,
                    renderer,
                    method_mask,
                    accept,
                    phash,
                ],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    # -----------------------------------------------------------------------
    # Phase 3: NotFound Views (Direct Function Bindings + Type Overload)
    # -----------------------------------------------------------------------

    def add_notfound_view[
        E: Movable & Deinitable,
        R: HasMemory & Deinitable,
        //,
        handler: def(mut MerRequest[R], var MerError[E], mut R) thin -> Effect[
            MerResponse, MerError[E], R
        ],
        renderer: StaticString = StaticString(""),
        append_slash: Bool = False,
        accept: StaticString = StaticString(""),
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions,
            ExceptionViewAction[
                EffectExceptionView[E, R, handler],
                AnyContext,
                ACTION_NOTFOUND_VIEW,
                DISC_NOTFOUND_VIEW,
                StaticString(""),
                renderer,
                ANY,
                accept,
                StaticString(""),
                ACT_FLAG_APPEND_SLASH if append_slash else ACT_FLAG_NONE,
            ],
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        return Configurator[
            ActionAppend[
                Self.Actions,
                ExceptionViewAction[
                    EffectExceptionView[E, R, handler],
                    AnyContext,
                    ACTION_NOTFOUND_VIEW,
                    DISC_NOTFOUND_VIEW,
                    StaticString(""),
                    renderer,
                    ANY,
                    accept,
                    StaticString(""),
                    ACT_FLAG_APPEND_SLASH if append_slash else ACT_FLAG_NONE,
                ],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def add_notfound_view[
        E: Movable & Deinitable,
        R: HasMemory & Deinitable,
        //,
        handler: def(mut MerRequest[R], var MerError[E]) thin -> Effect[
            MerResponse, MerError[E], R
        ],
        renderer: StaticString = StaticString(""),
        append_slash: Bool = False,
        accept: StaticString = StaticString(""),
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions,
            ExceptionViewAction[
                EffectErrExceptionView[E, R, handler],
                AnyContext,
                ACTION_NOTFOUND_VIEW,
                DISC_NOTFOUND_VIEW,
                StaticString(""),
                renderer,
                ANY,
                accept,
                StaticString(""),
                ACT_FLAG_APPEND_SLASH if append_slash else ACT_FLAG_NONE,
            ],
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        return Configurator[
            ActionAppend[
                Self.Actions,
                ExceptionViewAction[
                    EffectErrExceptionView[E, R, handler],
                    AnyContext,
                    ACTION_NOTFOUND_VIEW,
                    DISC_NOTFOUND_VIEW,
                    StaticString(""),
                    renderer,
                    ANY,
                    accept,
                    StaticString(""),
                    ACT_FLAG_APPEND_SLASH if append_slash else ACT_FLAG_NONE,
                ],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def add_notfound_view[
        E: Movable & Deinitable,
        R: HasMemory & Deinitable,
        //,
        handler: MerHandler[E, R],
        renderer: StaticString = StaticString(""),
        append_slash: Bool = False,
        accept: StaticString = StaticString(""),
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions,
            ExceptionViewAction[
                EffectHandlerExceptionView[E, R, handler],
                AnyContext,
                ACTION_NOTFOUND_VIEW,
                DISC_NOTFOUND_VIEW,
                StaticString(""),
                renderer,
                ANY,
                accept,
                StaticString(""),
                ACT_FLAG_APPEND_SLASH if append_slash else ACT_FLAG_NONE,
            ],
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        return Configurator[
            ActionAppend[
                Self.Actions,
                ExceptionViewAction[
                    EffectHandlerExceptionView[E, R, handler],
                    AnyContext,
                    ACTION_NOTFOUND_VIEW,
                    DISC_NOTFOUND_VIEW,
                    StaticString(""),
                    renderer,
                    ANY,
                    accept,
                    StaticString(""),
                    ACT_FLAG_APPEND_SLASH if append_slash else ACT_FLAG_NONE,
                ],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def add_notfound_view[
        R: HasMemory & Deinitable,
        //,
        handler: def(mut MerRequest[R]) thin -> MerResponse,
        renderer: StaticString = StaticString(""),
        append_slash: Bool = False,
        accept: StaticString = StaticString(""),
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions,
            ExceptionViewAction[
                SyncMutExceptionView[R, handler],
                AnyContext,
                ACTION_NOTFOUND_VIEW,
                DISC_NOTFOUND_VIEW,
                StaticString(""),
                renderer,
                ANY,
                accept,
                StaticString(""),
                ACT_FLAG_APPEND_SLASH if append_slash else ACT_FLAG_NONE,
            ],
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        return Configurator[
            ActionAppend[
                Self.Actions,
                ExceptionViewAction[
                    SyncMutExceptionView[R, handler],
                    AnyContext,
                    ACTION_NOTFOUND_VIEW,
                    DISC_NOTFOUND_VIEW,
                    StaticString(""),
                    renderer,
                    ANY,
                    accept,
                    StaticString(""),
                    ACT_FLAG_APPEND_SLASH if append_slash else ACT_FLAG_NONE,
                ],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def add_notfound_view[
        R: HasMemory & Deinitable,
        Node: HtmlNode,
        //,
        handler: def(mut MerRequest[R]) thin -> Node,
        renderer: StaticString = StaticString(""),
        append_slash: Bool = False,
        accept: StaticString = StaticString(""),
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions,
            ExceptionViewAction[
                SyncMutHtmlExceptionView[R, Node, handler],
                AnyContext,
                ACTION_NOTFOUND_VIEW,
                DISC_NOTFOUND_VIEW,
                StaticString(""),
                renderer,
                ANY,
                accept,
                StaticString(""),
                ACT_FLAG_APPEND_SLASH if append_slash else ACT_FLAG_NONE,
            ],
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        """Bind a sync `HtmlNode` NotFound view (accepts both read-only and `mut` `MerRequest[R]`).
        """
        return Configurator[
            ActionAppend[
                Self.Actions,
                ExceptionViewAction[
                    SyncMutHtmlExceptionView[R, Node, handler],
                    AnyContext,
                    ACTION_NOTFOUND_VIEW,
                    DISC_NOTFOUND_VIEW,
                    StaticString(""),
                    renderer,
                    ANY,
                    accept,
                    StaticString(""),
                    ACT_FLAG_APPEND_SLASH if append_slash else ACT_FLAG_NONE,
                ],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def add_notfound_view[
        R: HasMemory & Deinitable,
        T: MerJsonWritable,
        //,
        handler: def(mut MerRequest[R]) thin -> T,
        renderer: StaticString = StaticString(""),
        append_slash: Bool = False,
        accept: StaticString = StaticString(""),
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions,
            ExceptionViewAction[
                SyncMutJsonWritableExceptionView[R, T, handler],
                AnyContext,
                ACTION_NOTFOUND_VIEW,
                DISC_NOTFOUND_VIEW,
                StaticString(""),
                renderer,
                ANY,
                accept,
                StaticString(""),
                ACT_FLAG_APPEND_SLASH if append_slash else ACT_FLAG_NONE,
            ],
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        """Bind a sync `MerJsonWritable` NotFound view (accepts both read-only and `mut` `MerRequest[R]`).
        """
        return Configurator[
            ActionAppend[
                Self.Actions,
                ExceptionViewAction[
                    SyncMutJsonWritableExceptionView[R, T, handler],
                    AnyContext,
                    ACTION_NOTFOUND_VIEW,
                    DISC_NOTFOUND_VIEW,
                    StaticString(""),
                    renderer,
                    ANY,
                    accept,
                    StaticString(""),
                    ACT_FLAG_APPEND_SLASH if append_slash else ACT_FLAG_NONE,
                ],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def add_notfound_view[
        HandlerType: AnyType = NoTarget,
        renderer: StaticString = StaticString(""),
        append_slash: Bool = False,
        accept: StaticString = StaticString(""),
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions,
            ExceptionViewAction[
                HandlerType,
                AnyContext,
                ACTION_NOTFOUND_VIEW,
                DISC_NOTFOUND_VIEW,
                StaticString(""),
                renderer,
                ANY,
                accept,
                StaticString(""),
                ACT_FLAG_APPEND_SLASH if append_slash else ACT_FLAG_NONE,
            ],
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        return Configurator[
            ActionAppend[
                Self.Actions,
                ExceptionViewAction[
                    HandlerType,
                    AnyContext,
                    ACTION_NOTFOUND_VIEW,
                    DISC_NOTFOUND_VIEW,
                    StaticString(""),
                    renderer,
                    ANY,
                    accept,
                    StaticString(""),
                    ACT_FLAG_APPEND_SLASH if append_slash else ACT_FLAG_NONE,
                ],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    # -----------------------------------------------------------------------
    # Phase 3: Forbidden Views (Direct Function Bindings + Type Overload)
    # -----------------------------------------------------------------------

    def add_forbidden_view[
        E: Movable & Deinitable,
        R: HasMemory & Deinitable,
        //,
        handler: def(mut MerRequest[R], var MerError[E], mut R) thin -> Effect[
            MerResponse, MerError[E], R
        ],
        renderer: StaticString = StaticString(""),
        accept: StaticString = StaticString(""),
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions,
            ExceptionViewAction[
                EffectExceptionView[E, R, handler],
                AnyContext,
                ACTION_FORBIDDEN_VIEW,
                DISC_FORBIDDEN_VIEW,
                StaticString(""),
                renderer,
                ANY,
                accept,
                StaticString(""),
            ],
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        return Configurator[
            ActionAppend[
                Self.Actions,
                ExceptionViewAction[
                    EffectExceptionView[E, R, handler],
                    AnyContext,
                    ACTION_FORBIDDEN_VIEW,
                    DISC_FORBIDDEN_VIEW,
                    StaticString(""),
                    renderer,
                    ANY,
                    accept,
                    StaticString(""),
                ],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def add_forbidden_view[
        E: Movable & Deinitable,
        R: HasMemory & Deinitable,
        //,
        handler: def(mut MerRequest[R], var MerError[E]) thin -> Effect[
            MerResponse, MerError[E], R
        ],
        renderer: StaticString = StaticString(""),
        accept: StaticString = StaticString(""),
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions,
            ExceptionViewAction[
                EffectErrExceptionView[E, R, handler],
                AnyContext,
                ACTION_FORBIDDEN_VIEW,
                DISC_FORBIDDEN_VIEW,
                StaticString(""),
                renderer,
                ANY,
                accept,
                StaticString(""),
            ],
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        return Configurator[
            ActionAppend[
                Self.Actions,
                ExceptionViewAction[
                    EffectErrExceptionView[E, R, handler],
                    AnyContext,
                    ACTION_FORBIDDEN_VIEW,
                    DISC_FORBIDDEN_VIEW,
                    StaticString(""),
                    renderer,
                    ANY,
                    accept,
                    StaticString(""),
                ],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def add_forbidden_view[
        E: Movable & Deinitable,
        R: HasMemory & Deinitable,
        //,
        handler: MerHandler[E, R],
        renderer: StaticString = StaticString(""),
        accept: StaticString = StaticString(""),
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions,
            ExceptionViewAction[
                EffectHandlerExceptionView[E, R, handler],
                AnyContext,
                ACTION_FORBIDDEN_VIEW,
                DISC_FORBIDDEN_VIEW,
                StaticString(""),
                renderer,
                ANY,
                accept,
                StaticString(""),
            ],
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        return Configurator[
            ActionAppend[
                Self.Actions,
                ExceptionViewAction[
                    EffectHandlerExceptionView[E, R, handler],
                    AnyContext,
                    ACTION_FORBIDDEN_VIEW,
                    DISC_FORBIDDEN_VIEW,
                    StaticString(""),
                    renderer,
                    ANY,
                    accept,
                    StaticString(""),
                ],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def add_forbidden_view[
        R: HasMemory & Deinitable,
        //,
        handler: def(mut MerRequest[R]) thin -> MerResponse,
        renderer: StaticString = StaticString(""),
        accept: StaticString = StaticString(""),
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions,
            ExceptionViewAction[
                SyncMutExceptionView[R, handler],
                AnyContext,
                ACTION_FORBIDDEN_VIEW,
                DISC_FORBIDDEN_VIEW,
                StaticString(""),
                renderer,
                ANY,
                accept,
                StaticString(""),
            ],
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        return Configurator[
            ActionAppend[
                Self.Actions,
                ExceptionViewAction[
                    SyncMutExceptionView[R, handler],
                    AnyContext,
                    ACTION_FORBIDDEN_VIEW,
                    DISC_FORBIDDEN_VIEW,
                    StaticString(""),
                    renderer,
                    ANY,
                    accept,
                    StaticString(""),
                ],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def add_forbidden_view[
        R: HasMemory & Deinitable,
        Node: HtmlNode,
        //,
        handler: def(mut MerRequest[R]) thin -> Node,
        renderer: StaticString = StaticString(""),
        accept: StaticString = StaticString(""),
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions,
            ExceptionViewAction[
                SyncMutHtmlExceptionView[R, Node, handler],
                AnyContext,
                ACTION_FORBIDDEN_VIEW,
                DISC_FORBIDDEN_VIEW,
                StaticString(""),
                renderer,
                ANY,
                accept,
                StaticString(""),
            ],
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        """Bind a sync `HtmlNode` Forbidden view (accepts both read-only and `mut` `MerRequest[R]`).
        """
        return Configurator[
            ActionAppend[
                Self.Actions,
                ExceptionViewAction[
                    SyncMutHtmlExceptionView[R, Node, handler],
                    AnyContext,
                    ACTION_FORBIDDEN_VIEW,
                    DISC_FORBIDDEN_VIEW,
                    StaticString(""),
                    renderer,
                    ANY,
                    accept,
                    StaticString(""),
                ],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def add_forbidden_view[
        R: HasMemory & Deinitable,
        T: MerJsonWritable,
        //,
        handler: def(mut MerRequest[R]) thin -> T,
        renderer: StaticString = StaticString(""),
        accept: StaticString = StaticString(""),
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions,
            ExceptionViewAction[
                SyncMutJsonWritableExceptionView[R, T, handler],
                AnyContext,
                ACTION_FORBIDDEN_VIEW,
                DISC_FORBIDDEN_VIEW,
                StaticString(""),
                renderer,
                ANY,
                accept,
                StaticString(""),
            ],
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        """Bind a sync `MerJsonWritable` Forbidden view (accepts both read-only and `mut` `MerRequest[R]`).
        """
        return Configurator[
            ActionAppend[
                Self.Actions,
                ExceptionViewAction[
                    SyncMutJsonWritableExceptionView[R, T, handler],
                    AnyContext,
                    ACTION_FORBIDDEN_VIEW,
                    DISC_FORBIDDEN_VIEW,
                    StaticString(""),
                    renderer,
                    ANY,
                    accept,
                    StaticString(""),
                ],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def add_forbidden_view[
        HandlerType: AnyType = NoTarget,
        renderer: StaticString = StaticString(""),
        accept: StaticString = StaticString(""),
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions,
            ExceptionViewAction[
                HandlerType,
                AnyContext,
                ACTION_FORBIDDEN_VIEW,
                DISC_FORBIDDEN_VIEW,
                StaticString(""),
                renderer,
                ANY,
                accept,
                StaticString(""),
            ],
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        return Configurator[
            ActionAppend[
                Self.Actions,
                ExceptionViewAction[
                    HandlerType,
                    AnyContext,
                    ACTION_FORBIDDEN_VIEW,
                    DISC_FORBIDDEN_VIEW,
                    StaticString(""),
                    renderer,
                    ANY,
                    accept,
                    StaticString(""),
                ],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    # -----------------------------------------------------------------------
    # Phase 3: WebSocket Views & Lifecycle Subscribers
    # -----------------------------------------------------------------------

    def add_websocket_view[
        E: Movable & Deinitable,
        R: HasAsgiRequest & Deinitable,
        //,
        handler: MerWsHandler[E, R],
        route: StaticString = StaticString(""),
        permission: StaticString = StaticString(""),
        phash: StaticString = StaticString(""),
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions,
            WebSocketViewAction[
                WsViewBinding[E, R, handler], route, permission, phash
            ],
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        return Configurator[
            ActionAppend[
                Self.Actions,
                WebSocketViewAction[
                    WsViewBinding[E, R, handler], route, permission, phash
                ],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def add_websocket_view[
        HandlerType: AnyType = NoTarget,
        route: StaticString = StaticString(""),
        permission: StaticString = StaticString(""),
        phash: StaticString = StaticString(""),
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions,
            WebSocketViewAction[HandlerType, route, permission, phash],
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        return Configurator[
            ActionAppend[
                Self.Actions,
                WebSocketViewAction[HandlerType, route, permission, phash],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def add_subscriber[
        EventKind: Int,
        subscriber_fn: def(mut BeforeRenderEvent) thin -> None,
        PredType: AnyType = NoTarget,
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions,
            SubscriberAction[
                EventKind, BeforeRenderBinding[subscriber_fn], PredType
            ],
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        return Configurator[
            ActionAppend[
                Self.Actions,
                SubscriberAction[
                    EventKind, BeforeRenderBinding[subscriber_fn], PredType
                ],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def add_subscriber[
        EventKind: Int,
        SubscriberType: AnyType = NoTarget,
        PredType: AnyType = NoTarget,
    ](self) -> Configurator[
        ActionAppend[
            Self.Actions, SubscriberAction[EventKind, SubscriberType, PredType]
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        return Configurator[
            ActionAppend[
                Self.Actions,
                SubscriberAction[EventKind, SubscriberType, PredType],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def routes(self) -> MerRoutes[Self]:
        """Return a zero-sized compile-time-verified `MerRoutes[Self]` helper.
        """
        return MerRoutes[Self]()

    # -----------------------------------------------------------------------
    # Seal & Validate at Compile Time (`commit()`)
    # -----------------------------------------------------------------------

    def commit(
        self,
    ) -> CommittedConfigurator[
        Self.Actions,
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        """Execute all 4 Pyramid configuration phases at compile time; invalid configs fail to compile.
        """
        validate_committed_config[Self.Actions, Self.Extensions]()
        return CommittedConfigurator[
            Self.Actions,
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()
