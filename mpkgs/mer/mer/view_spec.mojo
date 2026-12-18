"""Compile-time Pyramid `@view_defaults` (`ViewDefaults`) and prefixed `RouteGroup`
helpers for `@mpkgs/mer` (`mer.view_spec`).

Forwards directly onto the ONE canonical `Configurator` / `CommittedConfigurator`,
preserving `AppState`, `NO_PERMISSION_REQUIRED`, CSRF opt-out (`exempt_csrf`),
`http_cache`, `decorator`, `route_prefix` scoping (`ActionPrefixScope`), and
`include()` conflict-resolution semantics (`ActionInclude`).
"""

from asgi import ASGI_METHOD_ALL_STANDARD_MASK
from effect_server_identity import CAP_ALL, POL_ALL
from .config import (
    ACTION_EXCEPTION_VIEW,
    ACT_FLAG_EXEMPT_CSRF,
    ACT_FLAG_FAST_SYNC,
    ACT_FLAG_NONE,
    ACT_FLAG_REQUIRE_CSRF,
    ActionAppend,
    ActionEmpty,
    ActionInclude,
    ActionList,
    ActionPrefixScope,
    AnyContext,
    DISC_EXCEPTION_VIEW,
    ExceptionViewAction,
    MER_EXT_NONE,
    MerConfigSpec,
    NoTarget,
    RouteAction,
    ViewAction,
)
from .configurator import CommittedConfigurator, Configurator
from .views.view_spec import HTTP_CACHE_DISABLED, MerViewOptions


# ---------------------------------------------------------------------------
# 1. Compile-Time Pyramid `@view_defaults` Helper (`ViewDefaults`)
# ---------------------------------------------------------------------------


struct ViewDefaults[
    DefaultRoute: StaticString = StaticString(""),
    DefaultContext: AnyType = AnyContext,
    DefaultRenderer: StaticString = StaticString(""),
    DefaultPermission: StaticString = StaticString(""),
    DefaultWrapper: StaticString = StaticString(""),
    DefaultMethodMask: UInt32 = ASGI_METHOD_ALL_STANDARD_MASK,
    DefaultRequireCsrf: Bool = False,
](Copyable, ImplicitlyCopyable, Movable):
    """Compile-time Pyramid `@view_defaults` helper binding shared view defaults.

    Calling `.add_view[HandlerType, ...](cfg)` forwards onto `Configurator` with every unset
    parameter filled from `Self`'s defaults while allowing per-view overrides (including
    `permission=NO_PERMISSION_REQUIRED` and `exempt_csrf=True`).
    """

    def __init__(out self):
        pass

    def to_options(self) -> MerViewOptions:
        """Materialize the bound compile-time defaults as a runtime `MerViewOptions`.
        """
        return MerViewOptions(
            route_name=String(Self.DefaultRoute),
            renderer=String(Self.DefaultRenderer),
            permission=String(Self.DefaultPermission),
            wrapper=String(Self.DefaultWrapper),
            method_mask=Self.DefaultMethodMask,
            require_csrf=Self.DefaultRequireCsrf,
        )

    def add_view[
        C: MerConfigSpec,
        //,
        HandlerType: AnyType = NoTarget,
        route: StaticString = Self.DefaultRoute,
        ContextType: AnyType = Self.DefaultContext,
        name: StaticString = StaticString(""),
        renderer: StaticString = Self.DefaultRenderer,
        permission: StaticString = Self.DefaultPermission,
        wrapper: StaticString = Self.DefaultWrapper,
        method_mask: UInt32 = Self.DefaultMethodMask,
        accept: StaticString = StaticString(""),
        phash: StaticString = StaticString(""),
        predicate_weight: Int = 0,
        require_csrf: Bool = Self.DefaultRequireCsrf,
        exempt_csrf: Bool = False,
        PredType: AnyType = NoTarget,
        http_cache: Int = HTTP_CACHE_DISABLED,
        DecoratorType: AnyType = NoTarget,
        fast_sync: Bool = False,
    ](self, cfg: C) -> Configurator[
        ActionAppend[
            C.ActionsType,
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
                | (ACT_FLAG_EXEMPT_CSRF if exempt_csrf else ACT_FLAG_NONE)
                | (ACT_FLAG_FAST_SYNC if fast_sync else ACT_FLAG_NONE),
                PredType,
                http_cache,
                DecoratorType,
            ],
        ],
        C.ExtensionsMask,
        C.IdentityCapsMask,
        C.IdentityPoliciesMask,
        C.TaskWidthValue,
        C.AppStateType,
    ]:
        """Forward a view registration onto `cfg`, inheriting `ViewDefaults` unless overridden.
        """
        _ = cfg
        return Configurator[
            ActionAppend[
                C.ActionsType,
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
                    | (ACT_FLAG_EXEMPT_CSRF if exempt_csrf else ACT_FLAG_NONE)
                    | (ACT_FLAG_FAST_SYNC if fast_sync else ACT_FLAG_NONE),
                    PredType,
                    http_cache,
                    DecoratorType,
                ],
            ],
            C.ExtensionsMask,
            C.IdentityCapsMask,
            C.IdentityPoliciesMask,
            C.TaskWidthValue,
            C.AppStateType,
        ]()

    def add_exception_view[
        C: MerConfigSpec,
        //,
        HandlerType: AnyType = NoTarget,
        ExcType: AnyType = AnyContext,
        route: StaticString = Self.DefaultRoute,
        renderer: StaticString = Self.DefaultRenderer,
        method_mask: UInt32 = Self.DefaultMethodMask,
        accept: StaticString = StaticString(""),
        phash: StaticString = StaticString(""),
    ](self, cfg: C) -> Configurator[
        ActionAppend[
            C.ActionsType,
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
        C.ExtensionsMask,
        C.IdentityCapsMask,
        C.IdentityPoliciesMask,
        C.TaskWidthValue,
        C.AppStateType,
    ]:
        """Forward an exception view registration onto `cfg`, inheriting route/renderer/method defaults.
        """
        _ = cfg
        return Configurator[
            ActionAppend[
                C.ActionsType,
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
            C.ExtensionsMask,
            C.IdentityCapsMask,
            C.IdentityPoliciesMask,
            C.TaskWidthValue,
            C.AppStateType,
        ]()


# ---------------------------------------------------------------------------
# 2. Compile-Time Prefixed Route + View Bundle (`RouteGroup`)
# ---------------------------------------------------------------------------


struct RouteGroup[
    Prefix: StaticString,
    DefaultRenderer: StaticString = StaticString(""),
    DefaultPermission: StaticString = StaticString(""),
    DefaultRequireCsrf: Bool = False,
    Actions: ActionList = ActionEmpty,
    Extensions: UInt32 = MER_EXT_NONE,
    IdentityCaps: UInt32 = CAP_ALL,
    IdentityPolicies: UInt32 = POL_ALL,
    TaskWidth: Int = 4,
](Copyable, ImplicitlyCopyable, MerConfigSpec, Movable):
    """Reusable compile-time bundle of `Prefix`-scoped routes and default-bound views.

    Conforms directly to `MerConfigSpec` so a `RouteGroup` can be mounted via `.mount_into(cfg)`
    (preserving `includepath`), included via `.include_into["name"](cfg)` or `cfg.include["name"](group)`
    (enabling outer conflict override semantics), or committed standalone with `.commit()`.
    """

    comptime PrefixValue: StaticString = Self.Prefix
    comptime ActionsType = ActionPrefixScope[
        ActionEmpty, Self.Actions, Self.Prefix
    ]
    comptime ExtensionsMask: UInt32 = Self.Extensions
    comptime IdentityCapsMask: UInt32 = Self.IdentityCaps
    comptime IdentityPoliciesMask: UInt32 = Self.IdentityPolicies
    comptime TaskWidthValue: Int = Self.TaskWidth
    comptime AppStateType = NoneType

    def __init__(out self):
        pass

    def enable_extension[
        ExtFlags: UInt32
    ](self) -> RouteGroup[
        Self.Prefix,
        Self.DefaultRenderer,
        Self.DefaultPermission,
        Self.DefaultRequireCsrf,
        Self.Actions,
        Self.Extensions | ExtFlags,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
    ]:
        """Declare an opt-in `MER_EXT_*` extension required by routes/views in this group.
        """
        return RouteGroup[
            Self.Prefix,
            Self.DefaultRenderer,
            Self.DefaultPermission,
            Self.DefaultRequireCsrf,
            Self.Actions,
            Self.Extensions | ExtFlags,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
        ]()

    def view_defaults[
        DefaultRoute: StaticString = StaticString(""),
        DefaultContext: AnyType = AnyContext,
        DefaultWrapper: StaticString = StaticString(""),
        DefaultMethodMask: UInt32 = ASGI_METHOD_ALL_STANDARD_MASK,
    ](self) -> ViewDefaults[
        DefaultRoute,
        DefaultContext,
        Self.DefaultRenderer,
        Self.DefaultPermission,
        DefaultWrapper,
        DefaultMethodMask,
        Self.DefaultRequireCsrf,
    ]:
        """Produce a `ViewDefaults` pre-bound with this group's renderer, permission, and CSRF defaults.
        """
        return ViewDefaults[
            DefaultRoute,
            DefaultContext,
            Self.DefaultRenderer,
            Self.DefaultPermission,
            DefaultWrapper,
            DefaultMethodMask,
            Self.DefaultRequireCsrf,
        ]()

    def add_route[
        name: StaticString,
        pattern: StaticString,
        method_mask: UInt32 = ASGI_METHOD_ALL_STANDARD_MASK,
        FactoryType: AnyType = NoTarget,
        traverse: StaticString = StaticString(""),
        fast_sync: Bool = False,
        PredType: AnyType = NoTarget,
    ](self) -> RouteGroup[
        Self.Prefix,
        Self.DefaultRenderer,
        Self.DefaultPermission,
        Self.DefaultRequireCsrf,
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
    ]:
        """Register a route inside this group (joined automatically with `Self.Prefix`).
        """
        return RouteGroup[
            Self.Prefix,
            Self.DefaultRenderer,
            Self.DefaultPermission,
            Self.DefaultRequireCsrf,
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
        ]()

    def add_view[
        HandlerType: AnyType = NoTarget,
        route: StaticString = StaticString(""),
        ContextType: AnyType = AnyContext,
        name: StaticString = StaticString(""),
        renderer: StaticString = Self.DefaultRenderer,
        permission: StaticString = Self.DefaultPermission,
        wrapper: StaticString = StaticString(""),
        method_mask: UInt32 = ASGI_METHOD_ALL_STANDARD_MASK,
        accept: StaticString = StaticString(""),
        phash: StaticString = StaticString(""),
        predicate_weight: Int = 0,
        require_csrf: Bool = Self.DefaultRequireCsrf,
        exempt_csrf: Bool = False,
        PredType: AnyType = NoTarget,
        http_cache: Int = HTTP_CACHE_DISABLED,
        DecoratorType: AnyType = NoTarget,
        fast_sync: Bool = False,
    ](self) -> RouteGroup[
        Self.Prefix,
        Self.DefaultRenderer,
        Self.DefaultPermission,
        Self.DefaultRequireCsrf,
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
                | (ACT_FLAG_EXEMPT_CSRF if exempt_csrf else ACT_FLAG_NONE)
                | (ACT_FLAG_FAST_SYNC if fast_sync else ACT_FLAG_NONE),
                PredType,
                http_cache,
                DecoratorType,
            ],
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
    ]:
        """Register a view inside this group inheriting renderer, permission, and CSRF defaults.
        """
        return RouteGroup[
            Self.Prefix,
            Self.DefaultRenderer,
            Self.DefaultPermission,
            Self.DefaultRequireCsrf,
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
                    | (ACT_FLAG_EXEMPT_CSRF if exempt_csrf else ACT_FLAG_NONE)
                    | (ACT_FLAG_FAST_SYNC if fast_sync else ACT_FLAG_NONE),
                    PredType,
                    http_cache,
                    DecoratorType,
                ],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
        ]()

    def add_route_view[
        route_name: StaticString,
        pattern: StaticString,
        HandlerType: AnyType = NoTarget,
        method_mask: UInt32 = ASGI_METHOD_ALL_STANDARD_MASK,
        ContextType: AnyType = AnyContext,
        view_name: StaticString = StaticString(""),
        renderer: StaticString = Self.DefaultRenderer,
        permission: StaticString = Self.DefaultPermission,
        wrapper: StaticString = StaticString(""),
        accept: StaticString = StaticString(""),
        phash: StaticString = StaticString(""),
        predicate_weight: Int = 0,
        require_csrf: Bool = Self.DefaultRequireCsrf,
        exempt_csrf: Bool = False,
        fast_sync: Bool = False,
    ](self) -> RouteGroup[
        Self.Prefix,
        Self.DefaultRenderer,
        Self.DefaultPermission,
        Self.DefaultRequireCsrf,
        ActionAppend[
            ActionAppend[
                Self.Actions,
                RouteAction[
                    route_name,
                    pattern,
                    method_mask,
                    NoTarget,
                    StaticString(""),
                    ACT_FLAG_FAST_SYNC if fast_sync else ACT_FLAG_NONE,
                    NoTarget,
                ],
            ],
            ViewAction[
                HandlerType,
                route_name,
                ContextType,
                view_name,
                renderer,
                permission,
                wrapper,
                method_mask,
                accept,
                phash,
                predicate_weight,
                (ACT_FLAG_REQUIRE_CSRF if require_csrf else ACT_FLAG_NONE)
                | (ACT_FLAG_EXEMPT_CSRF if exempt_csrf else ACT_FLAG_NONE)
                | (ACT_FLAG_FAST_SYNC if fast_sync else ACT_FLAG_NONE),
                NoTarget,
            ],
        ],
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
    ]:
        """Register both a prefixed route and its bound view in one compile-time step.
        """
        return RouteGroup[
            Self.Prefix,
            Self.DefaultRenderer,
            Self.DefaultPermission,
            Self.DefaultRequireCsrf,
            ActionAppend[
                ActionAppend[
                    Self.Actions,
                    RouteAction[
                        route_name,
                        pattern,
                        method_mask,
                        NoTarget,
                        StaticString(""),
                        ACT_FLAG_FAST_SYNC if fast_sync else ACT_FLAG_NONE,
                        NoTarget,
                    ],
                ],
                ViewAction[
                    HandlerType,
                    route_name,
                    ContextType,
                    view_name,
                    renderer,
                    permission,
                    wrapper,
                    method_mask,
                    accept,
                    phash,
                    predicate_weight,
                    (ACT_FLAG_REQUIRE_CSRF if require_csrf else ACT_FLAG_NONE)
                    | (ACT_FLAG_EXEMPT_CSRF if exempt_csrf else ACT_FLAG_NONE)
                    | (ACT_FLAG_FAST_SYNC if fast_sync else ACT_FLAG_NONE),
                    NoTarget,
                ],
            ],
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
        ]()

    def mount_into[
        C: MerConfigSpec
    ](self, cfg: C) -> Configurator[
        ActionPrefixScope[C.ActionsType, Self.Actions, Self.Prefix],
        C.ExtensionsMask | Self.Extensions,
        C.IdentityCapsMask | Self.IdentityCaps,
        C.IdentityPoliciesMask | Self.IdentityPolicies,
        C.TaskWidthValue,
        C.AppStateType,
    ]:
        """Mount this group's prefixed routes and views onto `cfg` without altering `includepath`.
        """
        _ = cfg
        return Configurator[
            ActionPrefixScope[C.ActionsType, Self.Actions, Self.Prefix],
            C.ExtensionsMask | Self.Extensions,
            C.IdentityCapsMask | Self.IdentityCaps,
            C.IdentityPoliciesMask | Self.IdentityPolicies,
            C.TaskWidthValue,
            C.AppStateType,
        ]()

    def include_into[
        C: MerConfigSpec,
        //,
        include_name: StaticString,
    ](self, cfg: C) -> Configurator[
        ActionInclude[C.ActionsType, Self.Actions, include_name, Self.Prefix],
        C.ExtensionsMask | Self.Extensions,
        C.IdentityCapsMask | Self.IdentityCaps,
        C.IdentityPoliciesMask | Self.IdentityPolicies,
        C.TaskWidthValue,
        C.AppStateType,
    ]:
        """Include this group onto `cfg` under `include_name` and `Self.Prefix` (outer overrides win).
        """
        _ = cfg
        return Configurator[
            ActionInclude[
                C.ActionsType, Self.Actions, include_name, Self.Prefix
            ],
            C.ExtensionsMask | Self.Extensions,
            C.IdentityCapsMask | Self.IdentityCaps,
            C.IdentityPoliciesMask | Self.IdentityPolicies,
            C.TaskWidthValue,
            C.AppStateType,
        ]()

    def commit(
        self,
    ) -> CommittedConfigurator[
        Self.ActionsType,
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
        NoneType,
    ]:
        """Seal and validate this `RouteGroup` directly as a standalone `CommittedConfigurator`.
        """
        return CommittedConfigurator[
            Self.ActionsType,
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
            NoneType,
        ]()
