"""Single source of truth for compile-time-verified routes, route prefixes, and
static asset prefixes in `examples/full_stack_cafe`.

Uses authentic Pyramid `.route_prefix_context["/{lang}"](CAFE_SITE_ROUTES_MOD)` to mount
all HTML storefront & application pages under `/{lang}` with zero per-route flags, while
keeping root redirect (`/`), operational probes, API endpoints, RBAC admin endpoints, SSE,
WebSocket, and static asset routes unprefixed.

Both `wiring/mer_config.mojo` (which binds HTTP/WebSocket views onto these exact
route modules), `i18n/` (`CafeTranslator`), and `pages/**` import from this leaf module
with zero circular dependencies.
"""

from std.collections.string.string_span import get_static_string
from mer import (
    Configurator,
    GET,
    HEAD,
    MerConfigSpec,
    POST,
    active_static_view_prefix,
)

# ---------------------------------------------------------------------------
# 1. Modular Include & Context Route Prefixes
# ---------------------------------------------------------------------------

comptime CAFE_LANG_PREFIX: StaticString = "/{lang}"
comptime CAFE_IDENTITY_PREFIX: StaticString = "/identity"
comptime CAFE_ORDERS_PREFIX: StaticString = "/orders"
comptime CAFE_PICKUP_PREFIX: StaticString = "/pickup"
comptime CAFE_DASHBOARD_PREFIX: StaticString = "/dashboard"
comptime CAFE_ADMIN_PREFIX: StaticString = "/admin"

# ---------------------------------------------------------------------------
# 2. Route-Only Pyramid Feature Modules (35 Canonical Routes)
# ---------------------------------------------------------------------------

comptime CAFE_OPS_ROUTES_MOD = (
    Configurator()
    .add_route["live", "/live", GET | HEAD, fast_sync=True]()
    .add_route["livez", "/livez", GET | HEAD, fast_sync=True]()
    .add_route["ready", "/ready", GET | HEAD]()
    .add_route["readyz", "/readyz", GET | HEAD]()
    .add_route["health", "/health", GET | HEAD]()
    .add_route["healthz", "/healthz", GET | HEAD]()
)

comptime CAFE_SITE_ROUTES_MOD = (
    Configurator()
    .add_route["home", "/", GET | HEAD]()
    .add_route["menu", "/menu", GET | HEAD, fast_sync=True]()
    .add_route["login_page", "/login", GET]()
    .add_route["pickup_page", "/pickup", GET]()
    .add_route["pickup_stream", "/pickup/stream", GET]()
    .add_route["dashboard_page", "/dashboard", GET]()
    .add_route["admin_roles_page", "/admin/roles", GET]()
    .add_route["admin_accounts_page", "/admin/accounts", GET]()
)

comptime CAFE_IDENTITY_ROUTES_MOD = (
    Configurator()
    .add_route["register", "/register", POST]()
    .add_route["login", "/login", POST]()
    .add_route["csrf", "/csrf", GET]()
    .add_route["logout", "/logout", POST]()
)

comptime CAFE_ORDERS_ROUTES_MOD = (
    Configurator()
    .add_route["orders", "/", GET | POST]()
    .add_route["orders_cancel", "/cancel", POST]()
)

comptime CAFE_PICKUP_API_ROUTES_MOD = (
    Configurator().add_route["pickup_collect", "/collect", POST]()
)

comptime CAFE_DASHBOARD_API_ROUTES_MOD = (
    Configurator()
    .add_route["dashboard_stream", "/stream", GET]()
    .add_route["dashboard_advance", "/orders/advance", POST]()
)

comptime CAFE_ADMIN_API_ROUTES_MOD = (
    Configurator()
    .add_route["admin_roles", "/roles", GET | POST]()
    .add_route["admin_roles_rename", "/roles/rename", POST]()
    .add_route["admin_roles_delete", "/roles/delete", POST]()
    .add_route["admin_roles_claims_add", "/roles/claims/add", POST]()
    .add_route["admin_roles_claims_remove", "/roles/claims/remove", POST]()
    .add_route["admin_accounts", "/accounts", GET]()
    .add_route["admin_accounts_roles_assign", "/accounts/roles/assign", POST]()
    .add_route["admin_accounts_roles_revoke", "/accounts/roles/revoke", POST]()
    .add_route["admin_accounts_claims_add", "/accounts/claims/add", POST]()
    .add_route[
        "admin_accounts_claims_remove", "/accounts/claims/remove", POST
    ]()
)

comptime CAFE_WS_ROUTES_MOD = (
    Configurator().add_route["ws_orders", "/ws/orders", GET]()
)

# ---------------------------------------------------------------------------
# 3. Committed Route-Only Config (`CAFE_ROUTE_CFG`) & Reverse-URL Facade
# ---------------------------------------------------------------------------

comptime CAFE_ROUTE_CFG = (
    Configurator()
    .add_static_view["static", "/static", is_vite=True]()
    .add_route["root_redirect", "/", GET | HEAD]()
    .include["ops"](CAFE_OPS_ROUTES_MOD)
    .include["identity", CAFE_IDENTITY_PREFIX](CAFE_IDENTITY_ROUTES_MOD)
    .include["orders", CAFE_ORDERS_PREFIX](CAFE_ORDERS_ROUTES_MOD)
    .include["pickup_api", CAFE_PICKUP_PREFIX](CAFE_PICKUP_API_ROUTES_MOD)
    .include["dashboard_api", CAFE_DASHBOARD_PREFIX](
        CAFE_DASHBOARD_API_ROUTES_MOD
    )
    .include["admin_api", CAFE_ADMIN_PREFIX](CAFE_ADMIN_API_ROUTES_MOD)
    .include["ws"](CAFE_WS_ROUTES_MOD)
    .route_prefix_context[CAFE_LANG_PREFIX](CAFE_SITE_ROUTES_MOD)
    .commit()
)

comptime _CafeRouteCfgInner = type_of(CAFE_ROUTE_CFG)


struct CafeRouteCfg(Copyable, ImplicitlyCopyable, MerConfigSpec, Movable):
    """Nominal `MerConfigSpec` wrapper around `CAFE_ROUTE_CFG` preventing recursive symbol mangling.
    """

    comptime ActionsType = _CafeRouteCfgInner.ActionsType
    comptime ExtensionsMask: UInt32 = _CafeRouteCfgInner.ExtensionsMask
    comptime IdentityCapsMask: UInt32 = _CafeRouteCfgInner.IdentityCapsMask
    comptime IdentityPoliciesMask: UInt32 = (
        _CafeRouteCfgInner.IdentityPoliciesMask
    )
    comptime TaskWidthValue: Int = _CafeRouteCfgInner.TaskWidthValue
    comptime AppStateType = _CafeRouteCfgInner.AppStateType


comptime CAFE_ROUTES = CAFE_ROUTE_CFG.routes()

comptime CAFE_STATIC_VIEW_PREFIX: StaticString = active_static_view_prefix[
    CafeRouteCfg.ActionsType, "static"
]()


def _append_trailing_slash(prefix: StaticString) -> String:
    var out = String(prefix)
    var raw = prefix.as_bytes()
    if len(raw) == 0 or raw[len(raw) - 1] != UInt8(ord("/")):
        out += "/"
    return out^


def _static_prefix_with_slash[Prefix: StaticString]() -> StaticString:
    comptime joined = _append_trailing_slash(Prefix)
    return get_static_string[joined]()


comptime CAFE_STATIC_PREFIX: StaticString = _static_prefix_with_slash[
    CAFE_STATIC_VIEW_PREFIX
]()
