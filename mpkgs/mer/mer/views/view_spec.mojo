"""Compile-time Pyramid `@view_defaults`, `RouteGroup`, and runtime `MerViewOptions`
descriptors for `@mpkgs/mer` (`mer.views.view_spec`).

Provides zero-vtable, zero-heap compile-time view configuration helpers that forward directly
onto `MerConfig` with per-view overrides, preserving Pyramid's `NO_PERMISSION_REQUIRED`,
CSRF opt-out (`exempt_csrf`), `route_prefix` scoping (`ActionPrefixScope`), and `include()`
conflict-resolution semantics (`ActionInclude`).
"""

from asgi import ASGI_METHOD_ALL_STANDARD_MASK
from effect.core.capture import UnsafeAuditedCapture
from effect_server_identity import CAP_ALL, POL_ALL
from ..config import (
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
    CommittedMerConfig,
    DISC_EXCEPTION_VIEW,
    ExceptionViewAction,
    MER_EXT_NONE,
    MerConfig,
    MerConfigSpec,
    NO_PERMISSION_REQUIRED,
    NoTarget,
    RouteAction,
    ViewAction,
)
from ..routing import effective_route_method_mask


# Sentinel indicating HTTP cache headers are disabled (mirrors Pyramid `http_cache=None`).
comptime HTTP_CACHE_DISABLED: Int = -1


# ---------------------------------------------------------------------------
# 1. Runtime View Configuration Options (`MerViewOptions`)
# ---------------------------------------------------------------------------


struct MerViewOptions(
    Copyable, Equatable, Movable, UnsafeAuditedCapture, Writable
):
    """Owned view configuration options mirroring Pyramid's `add_view` option bag.
    """

    var route_name: String
    var view_name: String
    var renderer: String
    var permission: String
    var wrapper: String
    var method_mask: UInt32
    var accept: String
    var http_cache_secs: Int
    var require_csrf: Bool
    var exempt_csrf: Bool
    var predicate_weight: Int
    var phash: String

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        route_name: String = String(""),
        view_name: String = String(""),
        renderer: String = String(""),
        permission: String = String(""),
        wrapper: String = String(""),
        method_mask: UInt32 = ASGI_METHOD_ALL_STANDARD_MASK,
        accept: String = String(""),
        http_cache_secs: Int = HTTP_CACHE_DISABLED,
        require_csrf: Bool = False,
        exempt_csrf: Bool = False,
        predicate_weight: Int = 0,
        phash: String = String(""),
    ):
        self.route_name = route_name.copy()
        self.view_name = view_name.copy()
        self.renderer = renderer.copy()
        self.permission = permission.copy()
        self.wrapper = wrapper.copy()
        self.method_mask = method_mask
        self.accept = accept.copy()
        self.http_cache_secs = http_cache_secs
        self.require_csrf = require_csrf
        self.exempt_csrf = exempt_csrf
        self.predicate_weight = predicate_weight
        self.phash = phash.copy()

    def __init__(out self, *, copy: Self):
        self.route_name = copy.route_name.copy()
        self.view_name = copy.view_name.copy()
        self.renderer = copy.renderer.copy()
        self.permission = copy.permission.copy()
        self.wrapper = copy.wrapper.copy()
        self.method_mask = copy.method_mask
        self.accept = copy.accept.copy()
        self.http_cache_secs = copy.http_cache_secs
        self.require_csrf = copy.require_csrf
        self.exempt_csrf = copy.exempt_csrf
        self.predicate_weight = copy.predicate_weight
        self.phash = copy.phash.copy()

    def has_http_cache(self) -> Bool:
        """Return True when HTTP caching is enabled (`http_cache_secs >= 0`)."""
        return self.http_cache_secs >= 0

    def requires_permission(self) -> Bool:
        """Return True when an active permission other than `NO_PERMISSION_REQUIRED` is set.
        """
        return self.permission.byte_length() > 0 and self.permission != String(
            NO_PERMISSION_REQUIRED
        )

    def is_csrf_enforced(self) -> Bool:
        """Return True when CSRF verification is enabled and not explicitly exempted.
        """
        return self.require_csrf and not self.exempt_csrf

    def effective_method_mask(self) -> UInt32:
        """Return HTTP method mask with RFC 9110 `HEAD`-to-`GET` fallback applied.
        """
        return effective_route_method_mask(self.method_mask)

    def with_route(var self, route_name: String) -> Self:
        self.route_name = route_name.copy()
        return self^

    def with_view_name(var self, view_name: String) -> Self:
        self.view_name = view_name.copy()
        return self^

    def with_renderer(var self, renderer: String) -> Self:
        self.renderer = renderer.copy()
        return self^

    def with_permission(var self, permission: String) -> Self:
        self.permission = permission.copy()
        return self^

    def with_wrapper(var self, wrapper: String) -> Self:
        self.wrapper = wrapper.copy()
        return self^

    def with_method_mask(var self, method_mask: UInt32) -> Self:
        self.method_mask = method_mask
        return self^

    def with_accept(var self, accept: String) -> Self:
        self.accept = accept.copy()
        return self^

    def with_http_cache(var self, seconds: Int) -> Self:
        self.http_cache_secs = seconds
        return self^

    def with_csrf(
        var self, require_csrf: Bool, exempt_csrf: Bool = False
    ) -> Self:
        self.require_csrf = require_csrf
        self.exempt_csrf = exempt_csrf
        return self^

    def with_predicate_weight(var self, weight: Int) -> Self:
        self.predicate_weight = weight
        return self^

    def with_phash(var self, phash: String) -> Self:
        self.phash = phash.copy()
        return self^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.route_name == other.route_name
            and self.view_name == other.view_name
            and self.renderer == other.renderer
            and self.permission == other.permission
            and self.wrapper == other.wrapper
            and self.method_mask == other.method_mask
            and self.accept == other.accept
            and self.http_cache_secs == other.http_cache_secs
            and self.require_csrf == other.require_csrf
            and self.exempt_csrf == other.exempt_csrf
            and self.predicate_weight == other.predicate_weight
            and self.phash == other.phash
        )

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "MerViewOptions(route=",
            self.route_name,
            ", view=",
            self.view_name,
            ", renderer=",
            self.renderer,
            ", permission=",
            self.permission,
            ")",
        )

    def write_repr_to(self, mut writer: Some[Writer]):
        self.write_to(writer)


# ---------------------------------------------------------------------------
# 2. Compile-Time Pyramid `@view_defaults` Helper (`ViewDefaults`)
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

    Calling `.add_view[HandlerType, ...](cfg)` forwards onto `MerConfig` with every unset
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
    ](self, cfg: C) -> MerConfig[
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
                | (ACT_FLAG_EXEMPT_CSRF if exempt_csrf else ACT_FLAG_NONE),
                PredType,
            ],
        ],
        C.ExtensionsMask,
        C.IdentityCapsMask,
        C.IdentityPoliciesMask,
        C.TaskWidthValue,
    ]:
        """Forward a view registration onto `cfg`, inheriting `ViewDefaults` unless overridden.
        """
        _ = cfg
        return MerConfig[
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
                    | (ACT_FLAG_EXEMPT_CSRF if exempt_csrf else ACT_FLAG_NONE),
                    PredType,
                ],
            ],
            C.ExtensionsMask,
            C.IdentityCapsMask,
            C.IdentityPoliciesMask,
            C.TaskWidthValue,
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
    ](self, cfg: C) -> MerConfig[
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
    ]:
        """Forward an exception view registration onto `cfg`, inheriting route/renderer/method defaults.
        """
        _ = cfg
        return MerConfig[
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
        ]()


# ---------------------------------------------------------------------------
# 3. Compile-Time Prefixed Route + View Bundle (`RouteGroup`)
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
                | (ACT_FLAG_EXEMPT_CSRF if exempt_csrf else ACT_FLAG_NONE),
                PredType,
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
                    | (ACT_FLAG_EXEMPT_CSRF if exempt_csrf else ACT_FLAG_NONE),
                    PredType,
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
                | (ACT_FLAG_EXEMPT_CSRF if exempt_csrf else ACT_FLAG_NONE),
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
                    | (ACT_FLAG_EXEMPT_CSRF if exempt_csrf else ACT_FLAG_NONE),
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
    ](self, cfg: C) -> MerConfig[
        ActionPrefixScope[C.ActionsType, Self.Actions, Self.Prefix],
        C.ExtensionsMask | Self.Extensions,
        C.IdentityCapsMask | Self.IdentityCaps,
        C.IdentityPoliciesMask | Self.IdentityPolicies,
        C.TaskWidthValue,
    ]:
        """Mount this group's prefixed routes and views onto `cfg` without altering `includepath`.
        """
        _ = cfg
        return MerConfig[
            ActionPrefixScope[C.ActionsType, Self.Actions, Self.Prefix],
            C.ExtensionsMask | Self.Extensions,
            C.IdentityCapsMask | Self.IdentityCaps,
            C.IdentityPoliciesMask | Self.IdentityPolicies,
            C.TaskWidthValue,
        ]()

    def include_into[
        C: MerConfigSpec,
        //,
        include_name: StaticString,
    ](self, cfg: C) -> MerConfig[
        ActionInclude[C.ActionsType, Self.Actions, include_name, Self.Prefix],
        C.ExtensionsMask | Self.Extensions,
        C.IdentityCapsMask | Self.IdentityCaps,
        C.IdentityPoliciesMask | Self.IdentityPolicies,
        C.TaskWidthValue,
    ]:
        """Include this group onto `cfg` under `include_name` and `Self.Prefix` (outer overrides win).
        """
        _ = cfg
        return MerConfig[
            ActionInclude[
                C.ActionsType, Self.Actions, include_name, Self.Prefix
            ],
            C.ExtensionsMask | Self.Extensions,
            C.IdentityCapsMask | Self.IdentityCaps,
            C.IdentityPoliciesMask | Self.IdentityPolicies,
            C.TaskWidthValue,
        ]()

    def commit(
        self,
    ) -> CommittedMerConfig[
        Self.ActionsType,
        Self.Extensions,
        Self.IdentityCaps,
        Self.IdentityPolicies,
        Self.TaskWidth,
    ]:
        """Seal and validate this `RouteGroup` directly as a standalone `CommittedMerConfig`.
        """
        return CommittedMerConfig[
            Self.ActionsType,
            Self.Extensions,
            Self.IdentityCaps,
            Self.IdentityPolicies,
            Self.TaskWidth,
        ]()
