"""Compile-time and runtime Pyramid `Introspector` over a `MerConfig` / `ActionList`.

Provides both zero-cost compile-time queries (`has_route`, `route_pattern_exists`,
`route_captures_valid`, `has_renderer`, `has_wrapper_view`, `has_security_policy`,
`resolved_renderer_name`) and structured runtime inspection descriptors mirroring
Pyramid's `config.introspector` / `proutes` / `ptweens` / `pviews`.
"""

from std.collections import Array, List
from std.collections.string.string_span import get_static_string
from .actions import (
    ACTION_DEFAULT_PERMISSION,
    ACTION_DERIVER,
    ACTION_EXCEPTION_VIEW,
    ACTION_EXPLICIT_TWEENS,
    ACTION_FORBIDDEN_VIEW,
    ACTION_LOCALES,
    ACTION_NOTFOUND_VIEW,
    ACTION_OVERRIDE_RENDERER,
    ACTION_PERMISSION,
    ACTION_PREDICATE,
    ACTION_RENDERER,
    ACTION_REQUEST_METHOD,
    ACTION_ROOT_FACTORY,
    ACTION_ROUTE,
    ACTION_SECURITY_POLICY,
    ACTION_STATIC_VIEW,
    ACTION_SUBSCRIBER,
    ACTION_TWEEN,
    ACTION_VIEW,
    ACTION_WEBSOCKET_VIEW,
    ACT_FLAG_FAST_SYNC,
    ACT_FLAG_REQUIRE_CSRF,
    ActionList,
    MerActionSpec,
    NO_PERMISSION_REQUIRED,
    NoTarget,
    PathList,
    TWEEN_EXCVIEW,
    format_include_path,
    is_builtin_renderer,
    join_route_prefix_pattern,
    route_all_captures_provided,
    route_capture_count,
    route_has_unknown_provided_capture,
    static_str_eq,
    validate_route_pattern_with_prefix,
)
from .conflicts import resolve_conflicts
from .extensions import (
    MER_EXT_AVAILABILITY,
    MER_EXT_CACHE,
    MER_EXT_DASHBOARD,
    MER_EXT_IDENTITY,
    MER_EXT_IDENTITY_ENDPOINTS,
    MER_EXT_IDENTITY_SQL,
    MER_EXT_LOCALE,
    MER_EXT_MAX_TASKS,
    MER_EXT_OTEL,
    MER_EXT_OUTPUT_CACHE,
    MER_EXT_PROMETHEUS,
    MER_EXT_RATE_LIMIT,
    MER_EXT_SQL,
    MER_EXT_TRACING,
    MER_EXT_WEB_SECURITY,
    ext_active_segment_count,
    ext_flag_name,
    ext_has,
)
from .toposort import (
    EXPLICIT_TWEEN_EXCVIEW_SENTINEL,
    count_active_actions_of_kind,
    has_explicit_tweens,
    resolve_explicit_tweens,
    sort_derivers,
    sort_tweens,
)

# ---------------------------------------------------------------------------
# Pure comptime queries over resolved actions (used by commit() & reverse_url)
# ---------------------------------------------------------------------------


def has_active_route[Actions: ActionList, RouteName: StaticString]() -> Bool:
    """Return True iff `RouteName` is registered as an active route or static view.
    """
    comptime flat = TypeList[Trait=MerActionSpec, Actions.flat_types()]()
    comptime resolved = resolve_conflicts[Actions]()
    comptime for i in range(len(flat)):
        comptime if (
            flat[i].Kind == ACTION_ROUTE or flat[i].Kind == ACTION_STATIC_VIEW
        ) and static_str_eq(flat[i].RouteName, RouteName):
            comptime if resolved.is_active(i):
                return True
    return False


def has_active_renderer[
    Actions: ActionList, RendererName: StaticString
]() -> Bool:
    """Return True iff `RendererName` is a built-in renderer or an active `add_renderer`.
    """
    comptime if is_builtin_renderer(RendererName):
        return True
    comptime flat = TypeList[Trait=MerActionSpec, Actions.flat_types()]()
    comptime resolved = resolve_conflicts[Actions]()
    comptime for i in range(len(flat)):
        comptime if flat[i].Kind == ACTION_RENDERER and static_str_eq(
            flat[i].Name, RendererName
        ):
            comptime if resolved.is_active(i):
                return True
    return False


def has_active_wrapper_view[
    Actions: ActionList, WrapperName: StaticString
]() -> Bool:
    """Return True iff an active view with `ViewName == WrapperName` exists."""
    comptime if len(WrapperName.as_bytes()) == 0:
        return True
    comptime flat = TypeList[Trait=MerActionSpec, Actions.flat_types()]()
    comptime resolved = resolve_conflicts[Actions]()
    comptime for i in range(len(flat)):
        comptime if flat[i].Kind == ACTION_VIEW and static_str_eq(
            flat[i].ViewName, WrapperName
        ):
            comptime if resolved.is_active(i):
                return True
    return False


def has_active_security_policy[Actions: ActionList]() -> Bool:
    """Return True iff at least one active `SecurityPolicy` is registered."""
    return count_active_actions_of_kind[Actions, ACTION_SECURITY_POLICY]() > 0


def has_active_root_factory[Actions: ActionList]() -> Bool:
    """Return True iff at least one active `RootFactory` is registered."""
    return count_active_actions_of_kind[Actions, ACTION_ROOT_FACTORY]() > 0


def has_active_subscribers_for_event[
    Actions: ActionList, EventKind: Int
]() -> Bool:
    """Return True iff at least one subscriber is registered for `EventKind`."""
    comptime flat = TypeList[Trait=MerActionSpec, Actions.flat_types()]()
    comptime resolved = resolve_conflicts[Actions]()
    comptime for i in range(len(flat)):
        comptime if flat[i].Kind == ACTION_SUBSCRIBER and flat[
            i
        ].Flags == UInt32(EventKind):
            comptime if resolved.is_active(i):
                return True
    return False


def all_active_routes_valid[Actions: ActionList]() -> Bool:
    """Validate pattern syntax and capture uniqueness for every active route & static view.
    """
    comptime flat = TypeList[Trait=MerActionSpec, Actions.flat_types()]()
    comptime resolved = resolve_conflicts[Actions]()
    comptime for i in range(len(flat)):
        comptime if (
            flat[i].Kind == ACTION_ROUTE or flat[i].Kind == ACTION_STATIC_VIEW
        ):
            comptime if resolved.is_active(i):
                comptime if not validate_route_pattern_with_prefix[
                    flat[i].RoutePrefixType, flat[i].Pattern
                ]():
                    return False
    return True


def all_active_views_have_valid_routes[Actions: ActionList]() -> Bool:
    """Verify every active view/websocket/exception view referencing `route != ''` targets an active route.
    """
    comptime flat = TypeList[Trait=MerActionSpec, Actions.flat_types()]()
    comptime resolved = resolve_conflicts[Actions]()
    var routes = List[StaticString](capacity=len(flat))
    comptime for i in range(len(flat)):
        comptime if (
            flat[i].Kind == ACTION_ROUTE or flat[i].Kind == ACTION_STATIC_VIEW
        ):
            comptime if resolved.is_active(i):
                routes.append(flat[i].RouteName)
    comptime for i in range(len(flat)):
        comptime if (
            flat[i].Kind == ACTION_VIEW
            or flat[i].Kind == ACTION_WEBSOCKET_VIEW
            or flat[i].Kind == ACTION_EXCEPTION_VIEW
        ):
            comptime if resolved.is_active(i):
                comptime rname = flat[i].RouteName
                comptime if len(rname.as_bytes()) > 0:
                    var found = False
                    for j in range(len(routes)):
                        if static_str_eq(routes[j], rname):
                            found = True
                            break
                    if not found:
                        return False
    return True


def all_active_views_have_valid_renderers[Actions: ActionList]() -> Bool:
    """Verify every active view/exception/notfound/forbidden view and renderer override targets a known renderer.
    """
    comptime flat = TypeList[Trait=MerActionSpec, Actions.flat_types()]()
    comptime resolved = resolve_conflicts[Actions]()
    var renderers = List[StaticString](capacity=len(flat))
    comptime for i in range(len(flat)):
        comptime if flat[i].Kind == ACTION_RENDERER:
            comptime if resolved.is_active(i):
                renderers.append(flat[i].Name)
    comptime for i in range(len(flat)):
        comptime if (
            flat[i].Kind == ACTION_VIEW
            or flat[i].Kind == ACTION_EXCEPTION_VIEW
            or flat[i].Kind == ACTION_NOTFOUND_VIEW
            or flat[i].Kind == ACTION_FORBIDDEN_VIEW
            or flat[i].Kind == ACTION_OVERRIDE_RENDERER
        ):
            comptime if resolved.is_active(i):
                comptime rend = flat[i].RendererName
                comptime if not is_builtin_renderer(rend):
                    var found = False
                    for j in range(len(renderers)):
                        if static_str_eq(renderers[j], rend):
                            found = True
                            break
                    if not found:
                        return False
    return True


def all_active_views_have_valid_wrappers[Actions: ActionList]() -> Bool:
    """Verify every active view specifying `wrapper != ''` targets an existing active view name.
    """
    comptime flat = TypeList[Trait=MerActionSpec, Actions.flat_types()]()
    comptime resolved = resolve_conflicts[Actions]()
    var view_names = List[StaticString](capacity=len(flat))
    comptime for i in range(len(flat)):
        comptime if flat[i].Kind == ACTION_VIEW:
            comptime if resolved.is_active(i):
                view_names.append(flat[i].ViewName)
    comptime for i in range(len(flat)):
        comptime if flat[i].Kind == ACTION_VIEW:
            comptime if resolved.is_active(i):
                comptime wrap = flat[i].WrapperName
                comptime if len(wrap.as_bytes()) > 0:
                    var found = False
                    for j in range(len(view_names)):
                        if static_str_eq(view_names[j], wrap):
                            found = True
                            break
                    if not found:
                        return False
    return True


def has_active_default_permission[Actions: ActionList]() -> Bool:
    """Return True iff an active `set_default_permission[...]` is registered."""
    return count_active_actions_of_kind[Actions, ACTION_DEFAULT_PERMISSION]() > 0


def active_default_permission[Actions: ActionList]() -> StaticString:
    """Return the active default permission registered via `set_default_permission`, or `""`."""
    comptime flat = TypeList[Trait=MerActionSpec, Actions.flat_types()]()
    comptime resolved = resolve_conflicts[Actions]()
    comptime for i in range(len(flat)):
        comptime if flat[i].Kind == ACTION_DEFAULT_PERMISSION:
            comptime if resolved.is_active(i):
                return flat[i].Permission
    return StaticString("")


def has_registered_permissions[Actions: ActionList]() -> Bool:
    """Return True iff at least one permission was declared via `add_permission[...]`."""
    return count_active_actions_of_kind[Actions, ACTION_PERMISSION]() > 0


def is_registered_permission[
    Actions: ActionList, Permission: StaticString
]() -> Bool:
    """Return True iff `Permission` is a built-in sentinel or declared via `add_permission[...]`."""
    comptime if len(Permission.as_bytes()) == 0:
        return True
    comptime if static_str_eq(Permission, NO_PERMISSION_REQUIRED):
        return True
    comptime if static_str_eq(
        Permission, StaticString("system.Everyone")
    ) or static_str_eq(
        Permission, StaticString("system.Authenticated")
    ) or static_str_eq(
        Permission, StaticString("authenticated")
    ):
        return True
    comptime if not has_registered_permissions[Actions]():
        return True
    comptime flat = TypeList[Trait=MerActionSpec, Actions.flat_types()]()
    comptime resolved = resolve_conflicts[Actions]()
    comptime for i in range(len(flat)):
        comptime if flat[i].Kind == ACTION_PERMISSION and static_str_eq(
            flat[i].Name, Permission
        ):
            comptime if resolved.is_active(i):
                return True
    return False


def assert_permission_registered[
    Actions: ActionList, Permission: StaticString
]():
    """Fail compilation if `Actions` declares registered permissions and `Permission` is unregistered."""
    comptime assert is_registered_permission[Actions, Permission](), (
        "ConfigurationError: permission is not registered via"
        " Configurator.add_permission[...]"
    )


def all_active_permissions_registered[Actions: ActionList]() -> Bool:
    """Verify every view, websocket view, and default permission is registered via `add_permission`
    whenever `Actions` declares any registered permissions.
    """
    comptime flat = TypeList[Trait=MerActionSpec, Actions.flat_types()]()
    comptime resolved = resolve_conflicts[Actions]()
    var perms = List[StaticString](capacity=len(flat))
    comptime for i in range(len(flat)):
        comptime if flat[i].Kind == ACTION_PERMISSION:
            comptime if resolved.is_active(i):
                perms.append(flat[i].Name)
    if len(perms) == 0:
        return True
    comptime for i in range(len(flat)):
        comptime if (
            flat[i].Kind == ACTION_VIEW
            or flat[i].Kind == ACTION_WEBSOCKET_VIEW
            or flat[i].Kind == ACTION_DEFAULT_PERMISSION
        ):
            comptime if resolved.is_active(i):
                comptime perm = flat[i].Permission
                comptime is_builtin = (
                    len(perm.as_bytes()) == 0
                    or static_str_eq(perm, NO_PERMISSION_REQUIRED)
                    or static_str_eq(perm, StaticString("system.Everyone"))
                    or static_str_eq(perm, StaticString("system.Authenticated"))
                    or static_str_eq(perm, StaticString("authenticated"))
                )
                comptime if not is_builtin:
                    var found = False
                    for j in range(len(perms)):
                        if static_str_eq(perms[j], perm):
                            found = True
                            break
                    if not found:
                        return False
    return True


def all_active_permissions_have_policy[Actions: ActionList]() -> Bool:
    """Verify no view, websocket view, or `set_default_permission` declares a permission
    without a configured `SecurityPolicy`.
    """
    comptime has_pol = has_active_security_policy[Actions]()
    comptime if has_pol:
        return True
    comptime flat = TypeList[Trait=MerActionSpec, Actions.flat_types()]()
    comptime resolved = resolve_conflicts[Actions]()
    comptime for i in range(len(flat)):
        comptime if (
            flat[i].Kind == ACTION_VIEW
            or flat[i].Kind == ACTION_WEBSOCKET_VIEW
            or flat[i].Kind == ACTION_DEFAULT_PERMISSION
        ):
            comptime if resolved.is_active(i):
                comptime perm = flat[i].Permission
                comptime if len(perm.as_bytes()) > 0 and not static_str_eq(
                    perm, NO_PERMISSION_REQUIRED
                ):
                    return False
    return True


def _route_is_fast_sync[Actions: ActionList, RouteName: StaticString]() -> Bool:
    """Return True iff active route `RouteName` sets `ACT_FLAG_FAST_SYNC`."""
    comptime if len(RouteName.as_bytes()) == 0:
        return False
    comptime flat = TypeList[Trait=MerActionSpec, Actions.flat_types()]()
    comptime resolved = resolve_conflicts[Actions]()
    comptime for i in range(len(flat)):
        comptime if flat[i].Kind == ACTION_ROUTE and static_str_eq(
            flat[i].RouteName, RouteName
        ):
            comptime if resolved.is_active(i):
                return (flat[i].Flags & ACT_FLAG_FAST_SYNC) != 0
    return False


def all_active_fast_sync_views_valid[Actions: ActionList]() -> Bool:
    """Verify no `fast_sync=True` view or view bound to a `fast_sync=True` route combines
    with `permission`, `require_csrf`, `wrapper`, `decorator`, or `http_cache >= 0`
    (Negative Proof #56).
    """
    comptime flat = TypeList[Trait=MerActionSpec, Actions.flat_types()]()
    comptime resolved = resolve_conflicts[Actions]()
    comptime def_perm = active_default_permission[Actions]()
    comptime has_def_perm = (
        len(def_perm.as_bytes()) > 0
        and not static_str_eq(def_perm, NO_PERMISSION_REQUIRED)
    )
    var fs_routes = List[StaticString](capacity=len(flat))
    comptime for i in range(len(flat)):
        comptime if flat[i].Kind == ACTION_ROUTE and (
            (flat[i].Flags & ACT_FLAG_FAST_SYNC) != 0
        ):
            comptime if resolved.is_active(i):
                fs_routes.append(flat[i].RouteName)
    comptime for i in range(len(flat)):
        comptime if flat[i].Kind == ACTION_VIEW:
            comptime if resolved.is_active(i):
                var is_fs = (flat[i].Flags & ACT_FLAG_FAST_SYNC) != 0
                if not is_fs and len(flat[i].RouteName.as_bytes()) > 0:
                    for j in range(len(fs_routes)):
                        if static_str_eq(fs_routes[j], flat[i].RouteName):
                            is_fs = True
                            break
                if is_fs:
                    comptime perm = flat[i].Permission
                    comptime has_explicit_perm = (
                        len(perm.as_bytes()) > 0
                        and not static_str_eq(perm, NO_PERMISSION_REQUIRED)
                    )
                    comptime inherits_def_perm = (
                        len(perm.as_bytes()) == 0 and has_def_perm
                    )
                    comptime if (
                        has_explicit_perm
                        or inherits_def_perm
                        or (flat[i].Flags & ACT_FLAG_REQUIRE_CSRF) != 0
                        or len(flat[i].WrapperName.as_bytes()) > 0
                        or flat[i].DecoratorType != NoTarget
                        or flat[i].HttpCacheSeconds >= 0
                    ):
                        return False
    return True


def resolve_effective_renderer_name[
    Actions: ActionList, Name: StaticString
]() -> StaticString:
    """Resolve `override_renderer` redirections at compile time (single-hop or pass-through).
    """
    comptime flat = TypeList[Trait=MerActionSpec, Actions.flat_types()]()
    comptime resolved = resolve_conflicts[Actions]()
    comptime for i in range(len(flat)):
        comptime if flat[i].Kind == ACTION_OVERRIDE_RENDERER and static_str_eq(
            flat[i].Name, Name
        ):
            comptime if resolved.is_active(i):
                return flat[i].RendererName
    return Name


def verify_route_url_captures[
    Actions: ActionList, RouteName: StaticString, Provided: PathList
]() -> Int:
    """Compile-time reverse-URL check returning 0=ok, 1=missing route, 2=missing capture, 3=unknown capture.
    """
    comptime flat = TypeList[Trait=MerActionSpec, Actions.flat_types()]()
    comptime resolved = resolve_conflicts[Actions]()
    comptime for i in range(len(flat)):
        comptime if flat[i].Kind == ACTION_ROUTE and static_str_eq(
            flat[i].RouteName, RouteName
        ):
            comptime if resolved.is_active(i):
                comptime if not route_all_captures_provided[
                    flat[i].RoutePrefixType, flat[i].Pattern, Provided
                ]():
                    return 2
                comptime if route_has_unknown_provided_capture[
                    flat[i].RoutePrefixType, flat[i].Pattern, Provided
                ]():
                    return 3
                return 0
    return 1


def active_route_capture_count[
    Actions: ActionList, RouteName: StaticString
]() -> Int:
    """Return exact capture count for active route `RouteName`, or -1 if unregistered.
    """
    comptime flat = TypeList[Trait=MerActionSpec, Actions.flat_types()]()
    comptime resolved = resolve_conflicts[Actions]()
    comptime for i in range(len(flat)):
        comptime if flat[i].Kind == ACTION_ROUTE and static_str_eq(
            flat[i].RouteName, RouteName
        ):
            comptime if resolved.is_active(i):
                return route_capture_count[
                    flat[i].RoutePrefixType, flat[i].Pattern
                ]()
    return -1


def active_route_index[Actions: ActionList, RouteName: StaticString]() -> Int:
    """Return exact 0-based `route_id` matching `MerUrlDispatcher.from_config`
    iteration order (counting active `ACTION_ROUTE` entries), or -1 if unregistered.
    """
    comptime flat = TypeList[Trait=MerActionSpec, Actions.flat_types()]()
    comptime resolved = resolve_conflicts[Actions]()
    var idx = 0
    comptime for i in range(len(flat)):
        comptime if flat[i].Kind == ACTION_ROUTE:
            comptime if resolved.is_active(i):
                comptime if static_str_eq(flat[i].RouteName, RouteName):
                    return idx
                idx += 1
    return -1


def active_route_full_pattern[
    Actions: ActionList, RouteName: StaticString
]() -> StaticString:
    """Return the active route's full pattern (including nested `.include[..., route_prefix=...]`
    prefixes) as a `StaticString` at `comptime`, or `StaticString("")` if unregistered.
    """
    comptime flat = TypeList[Trait=MerActionSpec, Actions.flat_types()]()
    comptime resolved = resolve_conflicts[Actions]()
    comptime for i in range(len(flat)):
        comptime if flat[i].Kind == ACTION_ROUTE and static_str_eq(
            flat[i].RouteName, RouteName
        ):
            comptime if resolved.is_active(i):
                comptime if flat[i].RoutePrefixType.Depth == 0:
                    return flat[i].Pattern
                else:
                    comptime full = join_route_prefix_pattern[
                        flat[i].RoutePrefixType, flat[i].Pattern
                    ]()
                    comptime if full.byte_length() == 0:
                        return StaticString("")
                    return get_static_string[full]()
    return StaticString("")


def has_active_static_view[Actions: ActionList, Name: StaticString]() -> Bool:
    """Return True iff an active `ACTION_STATIC_VIEW` has `RouteName == Name`.
    """
    comptime flat = TypeList[Trait=MerActionSpec, Actions.flat_types()]()
    comptime resolved = resolve_conflicts[Actions]()
    comptime for i in range(len(flat)):
        comptime if flat[i].Kind == ACTION_STATIC_VIEW and static_str_eq(
            flat[i].RouteName, Name
        ):
            comptime if resolved.is_active(i):
                return True
    return False


def active_static_view_prefix[
    Actions: ActionList, Name: StaticString
]() -> StaticString:
    """Return the active `ACTION_STATIC_VIEW`'s prefix (`Pattern`) at `comptime`,
    including any enclosing `route_prefix`, or `StaticString("")` if unregistered.
    """
    comptime flat = TypeList[Trait=MerActionSpec, Actions.flat_types()]()
    comptime resolved = resolve_conflicts[Actions]()
    comptime for i in range(len(flat)):
        comptime if flat[i].Kind == ACTION_STATIC_VIEW and static_str_eq(
            flat[i].RouteName, Name
        ):
            comptime if resolved.is_active(i):
                comptime if flat[i].RoutePrefixType.Depth == 0:
                    return flat[i].Pattern
                else:
                    comptime full = join_route_prefix_pattern[
                        flat[i].RoutePrefixType, flat[i].Pattern
                    ]()
                    comptime if full.byte_length() == 0:
                        return StaticString("")
                    return get_static_string[full]()
    return StaticString("")


# ---------------------------------------------------------------------------
# Runtime Introspection Descriptors (mirrors Pyramid `proutes` / `ptweens`)
# ---------------------------------------------------------------------------


@fieldwise_init
struct RouteIntrospectable(Copyable, Movable):
    var name: String
    var pattern: String
    var method_mask: UInt32
    var include_path: String
    var fast_sync: Bool
    var capture_count: Int


@fieldwise_init
struct ViewIntrospectable(Copyable, Movable):
    var route_name: String
    var view_name: String
    var renderer: String
    var permission: String
    var accept: String
    var method_mask: UInt32
    var include_path: String


@fieldwise_init
struct TweenIntrospectable(Copyable, Movable):
    var name: String
    var over_anchor: String
    var under_anchor: String
    var include_path: String


@fieldwise_init
struct MerIntrospector[Actions: ActionList, Extensions: UInt32](
    Copyable, ImplicitlyCopyable, Movable
):
    """Typed Pyramid `Introspector` over a resolved `MerConfig`."""

    @staticmethod
    def route_count() -> Int:
        return count_active_actions_of_kind[Self.Actions, ACTION_ROUTE]()

    @staticmethod
    def static_view_count() -> Int:
        return count_active_actions_of_kind[Self.Actions, ACTION_STATIC_VIEW]()

    @staticmethod
    def view_count() -> Int:
        return count_active_actions_of_kind[Self.Actions, ACTION_VIEW]()

    @staticmethod
    def exception_view_count() -> Int:
        return (
            count_active_actions_of_kind[Self.Actions, ACTION_EXCEPTION_VIEW]()
            + count_active_actions_of_kind[Self.Actions, ACTION_NOTFOUND_VIEW]()
            + count_active_actions_of_kind[
                Self.Actions, ACTION_FORBIDDEN_VIEW
            ]()
        )

    @staticmethod
    def websocket_view_count() -> Int:
        return count_active_actions_of_kind[
            Self.Actions, ACTION_WEBSOCKET_VIEW
        ]()

    @staticmethod
    def tween_count() -> Int:
        return count_active_actions_of_kind[Self.Actions, ACTION_TWEEN]()

    @staticmethod
    def deriver_count() -> Int:
        return count_active_actions_of_kind[Self.Actions, ACTION_DERIVER]()

    @staticmethod
    def renderer_count() -> Int:
        return count_active_actions_of_kind[Self.Actions, ACTION_RENDERER]()

    @staticmethod
    def predicate_count() -> Int:
        return count_active_actions_of_kind[Self.Actions, ACTION_PREDICATE]()

    @staticmethod
    def subscriber_count() -> Int:
        return count_active_actions_of_kind[Self.Actions, ACTION_SUBSCRIBER]()

    @staticmethod
    def permission_count() -> Int:
        return count_active_actions_of_kind[Self.Actions, ACTION_PERMISSION]()

    @staticmethod
    def request_method_count() -> Int:
        return count_active_actions_of_kind[
            Self.Actions, ACTION_REQUEST_METHOD
        ]()

    @staticmethod
    def default_permission() -> StaticString:
        return active_default_permission[Self.Actions]()

    @staticmethod
    def uses_explicit_tweens() -> Bool:
        return has_explicit_tweens[Self.Actions]()

    @staticmethod
    def effective_tween_names() -> List[String]:
        """Return effective tween names in execution order (explicit list or implicit topo sort)."""
        comptime flat = TypeList[
            Trait=MerActionSpec, Self.Actions.flat_types()
        ]()
        comptime if has_explicit_tweens[Self.Actions]():
            comptime plan = resolve_explicit_tweens[Self.Actions]()
            var out = List[String]()
            comptime for k in range(plan.count):
                comptime act_idx = plan.action_indices[k]
                comptime if act_idx == EXPLICIT_TWEEN_EXCVIEW_SENTINEL:
                    out.append(String(TWEEN_EXCVIEW))
                elif act_idx >= 0 and act_idx < len(flat):
                    out.append(String(flat[act_idx].Name))
            return out^
        return Self.sorted_tween_names()

    @staticmethod
    def overridden_action_count() -> Int:
        comptime resolved = resolve_conflicts[Self.Actions]()
        return resolved.overridden_count

    @staticmethod
    def active_segment_count() -> Int:
        return ext_active_segment_count(Self.Extensions)

    @staticmethod
    def routes() -> List[RouteIntrospectable]:
        """Materialize all active routes in registration order with resolved prefixes.
        """
        comptime flat = TypeList[
            Trait=MerActionSpec, Self.Actions.flat_types()
        ]()
        comptime resolved = resolve_conflicts[Self.Actions]()
        var out = List[RouteIntrospectable]()
        comptime for i in range(len(flat)):
            comptime if flat[i].Kind == ACTION_ROUTE:
                comptime if resolved.is_active(i):
                    out.append(
                        RouteIntrospectable(
                            String(flat[i].RouteName),
                            join_route_prefix_pattern[
                                flat[i].RoutePrefixType, flat[i].Pattern
                            ](),
                            flat[i].MethodMask,
                            format_include_path[flat[i].IncludePathType](),
                            (flat[i].Flags & ACT_FLAG_FAST_SYNC) != 0,
                            route_capture_count[
                                flat[i].RoutePrefixType, flat[i].Pattern
                            ](),
                        )
                    )
        return out^

    @staticmethod
    def views() -> List[ViewIntrospectable]:
        """Materialize all active views with effective resolved renderer names.
        """
        comptime flat = TypeList[
            Trait=MerActionSpec, Self.Actions.flat_types()
        ]()
        comptime resolved = resolve_conflicts[Self.Actions]()
        var out = List[ViewIntrospectable]()
        comptime for i in range(len(flat)):
            comptime if flat[i].Kind == ACTION_VIEW:
                comptime if resolved.is_active(i):
                    comptime eff_rend = resolve_effective_renderer_name[
                        Self.Actions, flat[i].RendererName
                    ]()
                    out.append(
                        ViewIntrospectable(
                            String(flat[i].RouteName),
                            String(flat[i].ViewName),
                            String(eff_rend),
                            String(flat[i].Permission),
                            String(flat[i].Accept),
                            flat[i].MethodMask,
                            format_include_path[flat[i].IncludePathType](),
                        )
                    )
        return out^

    @staticmethod
    def sorted_tween_names() -> List[String]:
        """Return active user tween names in exact resolved topological execution order.
        """
        comptime flat = TypeList[
            Trait=MerActionSpec, Self.Actions.flat_types()
        ]()
        comptime sorted = sort_tweens[Self.Actions]()
        var out = List[String]()
        comptime for k in range(sorted.sorted_count):
            comptime act_idx = sorted.sorted_action_indices[k]
            comptime if act_idx >= 0 and act_idx < len(flat):
                out.append(String(flat[act_idx].Name))
        return out^

    @staticmethod
    def sorted_deriver_names() -> List[String]:
        """Return active custom view deriver names in exact resolved topological order.
        """
        comptime flat = TypeList[
            Trait=MerActionSpec, Self.Actions.flat_types()
        ]()
        comptime sorted = sort_derivers[Self.Actions]()
        var out = List[String]()
        comptime for k in range(sorted.sorted_count):
            comptime act_idx = sorted.sorted_action_indices[k]
            comptime if act_idx >= 0 and act_idx < len(flat):
                out.append(String(flat[act_idx].Name))
        return out^

    @staticmethod
    def enabled_extensions() -> List[String]:
        """Return human-readable names of all enabled `MER_EXT_*` extensions."""
        var out = List[String]()
        comptime flags: Array[UInt32, 15] = [
            MER_EXT_TRACING,
            MER_EXT_OTEL,
            MER_EXT_SQL,
            MER_EXT_IDENTITY,
            MER_EXT_IDENTITY_SQL,
            MER_EXT_IDENTITY_ENDPOINTS,
            MER_EXT_WEB_SECURITY,
            MER_EXT_OUTPUT_CACHE,
            MER_EXT_AVAILABILITY,
            MER_EXT_PROMETHEUS,
            MER_EXT_RATE_LIMIT,
            MER_EXT_DASHBOARD,
            MER_EXT_MAX_TASKS,
            MER_EXT_LOCALE,
            MER_EXT_CACHE,
        ]
        comptime for i in range(15):
            comptime flag = flags[i]
            comptime if ext_has(Self.Extensions, flag):
                out.append(String(ext_flag_name(flag)))
        return out^
