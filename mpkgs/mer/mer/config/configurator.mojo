"""Immutable chained compile-time Pyramid `Configurator` (`MerConfig` -> `CommittedMerConfig`).

Every configuration mutation returns a new `MerConfig[...]` type accumulating typed
`ActionList` nodes and `Extensions: UInt32` bitmasks with zero runtime state. Calling
`.commit()` executes all 4 Pyramid configuration phases at compile time:
  - Extension dependency validation (`MER_EXT_IDENTITY_SQL` -> `MER_EXT_SQL`, etc.)
  - Pyramid `resolveConflicts` (strict-prefix outer `includepath` overrides; equal/disjoint -> compile error)
  - `TopologicalSorter` for tweens & view derivers (cycles / unknown anchors -> compile error)
  - Phase 2 route pattern & capture syntax verification
  - Phase 3 cross-reference verification (route existence, renderer existence, wrapper view existence,
    permission requires `SecurityPolicy`)
"""

from effect.core.capture import require_owned_capture
from asgi import ASGI_METHOD_ALL_STANDARD_MASK
from effect_server_identity import CAP_ALL, POL_ALL
from .actions import (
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
    MerActionSpec,
    NoTarget,
    OverrideRendererAction,
    PHASE0_CONFIG,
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
)
from .conflicts import assert_no_conflicts, has_no_conflicts
from .env import MerEnv
from .extensions import (
    MER_EXT_NONE,
    extension_dependencies_valid,
    validate_extension_dependencies,
)
from .introspector import (
    MerIntrospector,
    all_active_permissions_have_policy,
    all_active_routes_valid,
    all_active_views_have_valid_renderers,
    all_active_views_have_valid_routes,
    all_active_views_have_valid_wrappers,
    verify_route_url_captures,
)
from .toposort import (
    assert_valid_derivers,
    assert_valid_tweens,
    derivers_valid,
    tweens_valid,
)


trait MerConfigSpec:
    """Structural compile-time configuration interface satisfied by every `MerConfig`.
    """

    comptime ActionsType: ActionList
    comptime ExtensionsMask: UInt32
    comptime IdentityCapsMask: UInt32
    comptime IdentityPoliciesMask: UInt32
    comptime TaskWidthValue: Int
    comptime AppStateType: Movable & Deinitable


comptime MergedAppState[
    Left: Movable & Deinitable,
    Right: Movable & Deinitable,
]: Movable & Deinitable = (
    Right if Left == NoneType else Left
)


def validate_committed_config[Actions: ActionList, Extensions: UInt32]():
    """Run all 4 Pyramid compile-time commit phases; fail fast with exact `comptime assert` diagnostics.
    """
    # Phase 0: Extension graph consistency (e.g. MER_EXT_IDENTITY_SQL requires MER_EXT_SQL).
    validate_extension_dependencies[Extensions]()

    # Conflict resolution across all phases (outer strict-prefix includepath wins).
    assert_no_conflicts[Actions]()

    # Phase 1: Topological ordering of tweens and view derivers.
    assert_valid_tweens[Actions]()
    assert_valid_derivers[Actions]()

    # Phase 2: Route and static-view pattern syntax & unique capture names.
    comptime assert all_active_routes_valid[Actions](), (
        "ConfigurationError: invalid route pattern syntax, non-terminal"
        " wildcard, or duplicate capture name"
    )

    # Phase 3: Cross-reference integrity for views, renderers, wrappers, and permissions.
    comptime assert all_active_views_have_valid_routes[Actions](), (
        "ConfigurationError: add_view / add_websocket_view references an"
        " unregistered route name"
    )
    comptime assert all_active_views_have_valid_renderers[Actions](), (
        "ConfigurationError: view or override_renderer references an"
        " unregistered renderer name"
    )
    comptime assert all_active_views_have_valid_wrappers[Actions](), (
        "ConfigurationError: add_view `wrapper=` references an unregistered"
        " wrapper view name"
    )
    comptime assert all_active_permissions_have_policy[Actions](), (
        "ConfigurationError: add_view declares `permission=` without a"
        " configured SecurityPolicy"
    )


struct CommittedMerConfig[
    Actions: ActionList,
    Extensions: UInt32 = MER_EXT_NONE,
    IdentityCaps: UInt32 = CAP_ALL,
    IdentityPolicies: UInt32 = POL_ALL,
    TaskWidth: Int = 4,
    AppState: Movable & Deinitable = NoneType,
](Copyable, ImplicitlyCopyable, MerConfigSpec, Movable):
    """Proof-carrying committed Pyramid configuration; cannot be constructed if any invariant fails.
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


struct MerConfig[
    Actions: ActionList = ActionEmpty,
    Extensions: UInt32 = MER_EXT_NONE,
    IdentityCaps: UInt32 = CAP_ALL,
    IdentityPolicies: UInt32 = POL_ALL,
    TaskWidth: Int = 4,
    AppState: Movable & Deinitable = NoneType,
](Copyable, ImplicitlyCopyable, MerConfigSpec, Movable):
    """Immutable compile-time Pyramid `Configurator`.

    Chain `.include[...]`, `.add_route[...]`, `.add_view[...]`, `.add_tween[...]`,
    `.add_renderer[...]`, `.set_security_policy[...]`, etc., then seal with `.commit()`.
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
    ](self, mod: Mod) -> MerConfig[
        ActionInclude[
            Self.Actions, Mod.ActionsType, include_name, route_prefix
        ],
        Self.Extensions | Mod.ExtensionsMask,
        Self.IdentityCaps | Mod.IdentityCapsMask,
        Self.IdentityPolicies | Mod.IdentityPoliciesMask,
        Self.TaskWidth,
        MergedAppState[Self.AppState, Mod.AppStateType],
    ]:
        """Include a reusable `MerConfig` module with scoped `includepath` and optional `route_prefix`.
        """
        comptime assert (
            Self.AppState == NoneType
            or Mod.AppStateType == NoneType
            or Self.AppState == Mod.AppStateType
        ), (
            "ConfigurationError: cannot include a MerConfig with a conflicting"
            " AppState type"
        )
        _ = mod
        return MerConfig[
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
    ](self) -> MerConfig[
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
            "ConfigurationError: cannot include a MerConfig with a conflicting"
            " AppState type"
        )
        return MerConfig[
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
    ](self, mod: Mod) -> MerConfig[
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
            "ConfigurationError: cannot include a MerConfig with a conflicting"
            " AppState type"
        )
        _ = mod
        return MerConfig[
            ActionPrefixScope[Self.Actions, Mod.ActionsType, route_prefix],
            Self.Extensions | Mod.ExtensionsMask,
            Self.IdentityCaps | Mod.IdentityCapsMask,
            Self.IdentityPolicies | Mod.IdentityPoliciesMask,
            Self.TaskWidth,
            MergedAppState[Self.AppState, Mod.AppStateType],
        ]()

    def enable_extension[
        ExtFlags: UInt32
    ](self) -> MerConfig[
        Self.Actions,
        Self.Extensions | ExtFlags,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        """Enable one or more `MER_EXT_*` opt-in capability flags."""
        return MerConfig[
            Self.Actions,
            Self.Extensions | ExtFlags,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def with_identity_capabilities[
        Caps: UInt32, Policies: UInt32
    ](self) -> MerConfig[
        Self.Actions,
        Self.Extensions,
        Caps,
        Policies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        """Narrow or specify `IdentityHandle[Caps, Policies]` compile-time capability gates.
        """
        return MerConfig[
            Self.Actions,
            Self.Extensions,
            Caps,
            Policies,
            Self.TaskWidth,
            Self.AppState,
        ]()

    def with_task_width[
        Width: Int
    ](self) -> MerConfig[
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
        return MerConfig[
            Self.Actions,
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Width,
            Self.AppState,
        ]()

    def with_app_state[
        State: Movable & Deinitable
    ](self) -> MerConfig[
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
        return MerConfig[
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
    ](self) -> MerConfig[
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
        return MerConfig[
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
    ](self) -> MerConfig[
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
        return MerConfig[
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
    ](self) -> MerConfig[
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
        return MerConfig[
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
    ](self) -> MerConfig[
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
        return MerConfig[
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
    ](self) -> MerConfig[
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
        return MerConfig[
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
    ](self) -> MerConfig[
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
        return MerConfig[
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
    ](self) -> MerConfig[
        ActionAppend[Self.Actions, RendererAction[name, RendererType]],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        return MerConfig[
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
    ](self) -> MerConfig[
        ActionAppend[
            Self.Actions, OverrideRendererAction[target_name, replacement_name]
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        return MerConfig[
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
    ](self) -> MerConfig[
        ActionAppend[
            Self.Actions, PredicateAction[name, PRED_KIND_ROUTE, PredType]
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        return MerConfig[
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
    ](self) -> MerConfig[
        ActionAppend[
            Self.Actions, PredicateAction[name, PRED_KIND_VIEW, PredType]
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        return MerConfig[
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
    ](self) -> MerConfig[
        ActionAppend[
            Self.Actions, PredicateAction[name, PRED_KIND_SUBSCRIBER, PredType]
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        return MerConfig[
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
        name: StaticString,
        TweenType: AnyType = NoTarget,
        over: StaticString = StaticString(""),
        under: StaticString = StaticString(""),
    ](self) -> MerConfig[
        ActionAppend[Self.Actions, TweenAction[name, TweenType, over, under]],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        return MerConfig[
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
    ](self) -> MerConfig[
        ActionAppend[
            Self.Actions, DeriverAction[name, DeriverType, over, under]
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        return MerConfig[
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
    # Phase 2: Routes & Static Views
    # -----------------------------------------------------------------------

    def add_route[
        name: StaticString,
        pattern: StaticString,
        method_mask: UInt32 = ASGI_METHOD_ALL_STANDARD_MASK,
        FactoryType: AnyType = NoTarget,
        traverse: StaticString = StaticString(""),
        fast_sync: Bool = False,
        PredType: AnyType = NoTarget,
    ](self) -> MerConfig[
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
        return MerConfig[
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
    ](self) -> MerConfig[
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
        return MerConfig[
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
    # Phase 3: Views, Exception/NotFound/Forbidden Views, WebSockets, Subscribers
    # -----------------------------------------------------------------------

    def add_view[
        HandlerType: AnyType = NoTarget,
        route: StaticString = StaticString(""),
        ContextType: AnyType = AnyContext,
        name: StaticString = StaticString(""),
        renderer: StaticString = StaticString(""),
        permission: StaticString = StaticString(""),
        wrapper: StaticString = StaticString(""),
        method_mask: UInt32 = ASGI_METHOD_ALL_STANDARD_MASK,
        accept: StaticString = StaticString(""),
        phash: StaticString = StaticString(""),
        predicate_weight: Int = 0,
        require_csrf: Bool = False,
        exempt_csrf: Bool = False,
        PredType: AnyType = NoTarget,
    ](self) -> MerConfig[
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
        return MerConfig[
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

    def add_exception_view[
        HandlerType: AnyType = NoTarget,
        ExcType: AnyType = AnyContext,
        route: StaticString = StaticString(""),
        renderer: StaticString = StaticString(""),
        method_mask: UInt32 = ASGI_METHOD_ALL_STANDARD_MASK,
        accept: StaticString = StaticString(""),
        phash: StaticString = StaticString(""),
    ](self) -> MerConfig[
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
        return MerConfig[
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

    def add_notfound_view[
        HandlerType: AnyType = NoTarget,
        renderer: StaticString = StaticString(""),
        append_slash: Bool = False,
        accept: StaticString = StaticString(""),
    ](self) -> MerConfig[
        ActionAppend[
            Self.Actions,
            ExceptionViewAction[
                HandlerType,
                AnyContext,
                ACTION_NOTFOUND_VIEW,
                DISC_NOTFOUND_VIEW,
                StaticString(""),
                renderer,
                ASGI_METHOD_ALL_STANDARD_MASK,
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
        return MerConfig[
            ActionAppend[
                Self.Actions,
                ExceptionViewAction[
                    HandlerType,
                    AnyContext,
                    ACTION_NOTFOUND_VIEW,
                    DISC_NOTFOUND_VIEW,
                    StaticString(""),
                    renderer,
                    ASGI_METHOD_ALL_STANDARD_MASK,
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

    def add_forbidden_view[
        HandlerType: AnyType = NoTarget,
        renderer: StaticString = StaticString(""),
        accept: StaticString = StaticString(""),
    ](self) -> MerConfig[
        ActionAppend[
            Self.Actions,
            ExceptionViewAction[
                HandlerType,
                AnyContext,
                ACTION_FORBIDDEN_VIEW,
                DISC_FORBIDDEN_VIEW,
                StaticString(""),
                renderer,
                ASGI_METHOD_ALL_STANDARD_MASK,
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
        return MerConfig[
            ActionAppend[
                Self.Actions,
                ExceptionViewAction[
                    HandlerType,
                    AnyContext,
                    ACTION_FORBIDDEN_VIEW,
                    DISC_FORBIDDEN_VIEW,
                    StaticString(""),
                    renderer,
                    ASGI_METHOD_ALL_STANDARD_MASK,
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

    def add_websocket_view[
        HandlerType: AnyType = NoTarget,
        route: StaticString = StaticString(""),
        permission: StaticString = StaticString(""),
        phash: StaticString = StaticString(""),
    ](self) -> MerConfig[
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
        return MerConfig[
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
        SubscriberType: AnyType = NoTarget,
        PredType: AnyType = NoTarget,
    ](self) -> MerConfig[
        ActionAppend[
            Self.Actions, SubscriberAction[EventKind, SubscriberType, PredType]
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        Self.AppState,
    ]:
        return MerConfig[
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

    # -----------------------------------------------------------------------
    # Seal & Validate at Compile Time (`commit()`)
    # -----------------------------------------------------------------------

    def commit(
        self,
    ) -> CommittedMerConfig[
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
        return CommittedMerConfig[
            Self.Actions,
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            Self.AppState,
        ]()
