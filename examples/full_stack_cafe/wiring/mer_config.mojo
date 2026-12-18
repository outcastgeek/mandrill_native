"""Single-source Pyramid `@mpkgs/mer` configuration (`CAFE_MER_CFG`) for Full-Stack Cafe.

Composes 12 opt-in `@mpkgs/mer` capability modules (activating all 11 application segments),
`mer_retry[CafeRetryPolicy, CafeEnv]` + `mer_tm[CafeTmPolicy, CafeError, CafeEnv]` (native
Turso MVCC `BEGIN CONCURRENT`), `IdentitySecurityPolicy[CafeError, CafeEnv]`, 8 compile-time
registered permissions, `MatchdictLocaleNegotiator`, pure-Mojo `.rodata` Vite static assets &
`CafeStaticI18nSource`, the lazy env-first `cafe_obs` tween (`over="mer.retry", under=INGRESS`),
unprefixed API/ops/admin/WS modules, and authentic Pyramid `.route_prefix_context["/{lang}"]`
localized site & admin pages — all verified at compile time via `.commit()`.
"""

from effect_sql import SqlTransactionMode
from mer import (
    Configurator,
    GET,
    HEAD,
    IdentitySecurityPolicy,
    MER_RETRY_TWEEN_NAME,
    MatchdictLocaleNegotiator,
    MerConfigSpec,
    MerError,
    MerRequest,
    MerResponse,
    MerRetryPolicy,
    MerTmPolicy,
    POST,
    TWEEN_INGRESS,
    active_route_full_pattern,
    assert_configured_tweens_valid,
    mer_availability,
    mer_dashboard,
    mer_identity_sql,
    mer_locale,
    mer_max_tasks,
    mer_otel,
    mer_output_cache,
    mer_prometheus,
    mer_rate_limit,
    mer_retry,
    mer_sql,
    mer_tm,
    mer_tracing,
    mer_web_security,
    route_has_capture,
)
from mer.tweens import assert_tween_pipeline_matches_config
from ..budget import CAFE_MER_EXTENSIONS
from ..env import CafeEnv, CafeState
from ..routes import (
    CAFE_ADMIN_API_ROUTES_MOD,
    CAFE_ADMIN_PREFIX,
    CAFE_DASHBOARD_API_ROUTES_MOD,
    CAFE_DASHBOARD_PREFIX,
    CAFE_IDENTITY_PREFIX,
    CAFE_IDENTITY_ROUTES_MOD,
    CAFE_LANG_PREFIX,
    CAFE_OPS_ROUTES_MOD,
    CAFE_ORDERS_PREFIX,
    CAFE_ORDERS_ROUTES_MOD,
    CAFE_PICKUP_API_ROUTES_MOD,
    CAFE_PICKUP_PREFIX,
    CAFE_ROUTES,
    CAFE_ROUTE_CFG,
    CAFE_SITE_ROUTES_MOD,
    CAFE_STATIC_PREFIX,
    CAFE_STATIC_VIEW_PREFIX,
    CAFE_WS_ROUTES_MOD,
    CafeRouteCfg,
)
from .admin import (
    admin_accounts_page_view,
    admin_add_account_claim_view,
    admin_add_role_claim_view,
    admin_assign_account_role_view,
    admin_create_role_view,
    admin_delete_role_view,
    admin_list_accounts_view,
    admin_list_roles_view,
    admin_remove_account_claim_view,
    admin_remove_role_claim_view,
    admin_rename_role_view,
    admin_revoke_account_role_view,
    admin_roles_page_view,
)
from .dashboard_sse import dashboard_stream_view
from .errors import CafeError
from .handlers_dashboard import dashboard_page_view
from .identity import csrf_view, login_view, logout_view, register_view
from .orders import (
    advance_order_view,
    cancel_order_view,
    list_orders_view,
    place_order_view,
)
from .pages import (
    home_view,
    login_page_view,
    menu_view,
    root_locale_redirect_view,
)
from .pickup import pickup_collect_view, pickup_page_view, pickup_stream_view
from .route_middleware import (
    CafeStaticI18nSource,
    CafeViteStaticAssets,
    cafe_exception_view,
    cafe_forbidden_view,
    cafe_notfound_view,
    cafe_observability_tween,
    op_probe_view,
)
from .websocket import cafe_ws_view


# ---------------------------------------------------------------------------
# 1. Pyramid Retry & Turso MVCC Transaction Policies (`mer_retry`, `mer_tm`)
# ---------------------------------------------------------------------------


struct CafeRetryPolicy(MerRetryPolicy):
    """Retry retryable Turso MVCC conflicts up to 3 attempts (never retrying `CommitOutcomeUnknown`)."""

    comptime Err = CafeError
    comptime ATTEMPTS: Int = 3

    @staticmethod
    def is_retryable(err: MerError[Self.Err]) -> Bool:
        return err.is_sql_retryable_conflict()


struct CafeTmPolicy(MerTmPolicy):
    """Per-request Pyramid `mer_tm` policy over native Turso MVCC `BEGIN CONCURRENT`."""

    comptime TX_MODE: SqlTransactionMode = SqlTransactionMode.concurrent

    @staticmethod
    def activate_hook(req: MerRequest) -> Bool:
        return req.method_is_unsafe()

    @staticmethod
    def commit_veto(req: MerRequest, resp: MerResponse) -> Bool:
        return resp.status_code >= UInt16(400) or req.dbsession_is_doomed()


# ---------------------------------------------------------------------------
# 2. Modular Pyramid Feature Modules (Unprefixed APIs/Ops/Admin/WS + `/{lang}` Site)
# ---------------------------------------------------------------------------

comptime CAFE_OPS_MODULE = (
    CAFE_OPS_ROUTES_MOD.add_view[
        op_probe_view, route="live", method_mask=GET | HEAD
    ]()
    .add_view[op_probe_view, route="livez", method_mask=GET | HEAD]()
    .add_view[op_probe_view, route="ready", method_mask=GET | HEAD]()
    .add_view[op_probe_view, route="readyz", method_mask=GET | HEAD]()
    .add_view[op_probe_view, route="health", method_mask=GET | HEAD]()
    .add_view[op_probe_view, route="healthz", method_mask=GET | HEAD]()
)

comptime CAFE_SITE_MODULE = (
    CAFE_SITE_ROUTES_MOD.add_view[
        home_view, route="home", method_mask=GET | HEAD
    ]()
    .add_view[menu_view, route="menu", method_mask=GET | HEAD]()
    .add_view[login_page_view, route="login_page", method_mask=GET]()
    .add_view[
        pickup_page_view,
        route="pickup_page",
        permission="orders.read",
        method_mask=GET,
    ]()
    .add_view[
        pickup_stream_view,
        route="pickup_stream",
        permission="orders.read",
        method_mask=GET,
    ]()
    .add_view[
        dashboard_page_view,
        route="dashboard_page",
        permission="dashboard.view",
        method_mask=GET,
    ]()
    .add_view[
        admin_roles_page_view,
        route="admin_roles_page",
        permission="admin.roles.manage",
        method_mask=GET,
    ]()
    .add_view[
        admin_accounts_page_view,
        route="admin_accounts_page",
        permission="admin.accounts.manage",
        method_mask=GET,
    ]()
)

comptime CAFE_IDENTITY_MODULE = (
    CAFE_IDENTITY_ROUTES_MOD.add_view[
        register_view,
        route="register",
        method_mask=POST,
        exempt_csrf=True,
    ]()
    .add_view[
        login_view,
        route="login",
        method_mask=POST,
        exempt_csrf=True,
    ]()
    .add_view[csrf_view, route="csrf", method_mask=GET]()
    .add_view[
        logout_view,
        route="logout",
        method_mask=POST,
        require_csrf=True,
    ]()
)

comptime CAFE_ORDERS_MODULE = (
    CAFE_ORDERS_ROUTES_MOD.add_view[
        list_orders_view,
        route="orders",
        permission="orders.read",
        method_mask=GET,
        exempt_csrf=True,
    ]()
    .add_view[
        place_order_view,
        route="orders",
        permission="orders.place",
        method_mask=POST,
        require_csrf=True,
    ]()
    .add_view[
        cancel_order_view,
        route="orders_cancel",
        permission="orders.cancel",
        method_mask=POST,
        require_csrf=True,
    ]()
)

comptime CAFE_PICKUP_API_MODULE = CAFE_PICKUP_API_ROUTES_MOD.add_view[
    pickup_collect_view,
    route="pickup_collect",
    permission="orders.collect",
    method_mask=POST,
    require_csrf=True,
]()

comptime CAFE_DASHBOARD_API_MODULE = (
    CAFE_DASHBOARD_API_ROUTES_MOD.add_view[
        dashboard_stream_view,
        route="dashboard_stream",
        permission="dashboard.view",
        method_mask=GET,
    ]().add_view[
        advance_order_view,
        route="dashboard_advance",
        permission="orders.advance",
        method_mask=POST,
        require_csrf=True,
    ]()
)

comptime CAFE_ADMIN_API_MODULE = (
    CAFE_ADMIN_API_ROUTES_MOD.add_view[
        admin_list_roles_view,
        route="admin_roles",
        permission="admin.roles.manage",
        method_mask=GET,
        exempt_csrf=True,
    ]()
    .add_view[
        admin_create_role_view,
        route="admin_roles",
        permission="admin.roles.manage",
        method_mask=POST,
        require_csrf=True,
    ]()
    .add_view[
        admin_rename_role_view,
        route="admin_roles_rename",
        permission="admin.roles.manage",
        method_mask=POST,
        require_csrf=True,
    ]()
    .add_view[
        admin_delete_role_view,
        route="admin_roles_delete",
        permission="admin.roles.manage",
        method_mask=POST,
        require_csrf=True,
    ]()
    .add_view[
        admin_add_role_claim_view,
        route="admin_roles_claims_add",
        permission="admin.roles.manage",
        method_mask=POST,
        require_csrf=True,
    ]()
    .add_view[
        admin_remove_role_claim_view,
        route="admin_roles_claims_remove",
        permission="admin.roles.manage",
        method_mask=POST,
        require_csrf=True,
    ]()
    .add_view[
        admin_list_accounts_view,
        route="admin_accounts",
        permission="admin.accounts.manage",
        method_mask=GET,
        exempt_csrf=True,
    ]()
    .add_view[
        admin_assign_account_role_view,
        route="admin_accounts_roles_assign",
        permission="admin.accounts.manage",
        method_mask=POST,
        require_csrf=True,
    ]()
    .add_view[
        admin_revoke_account_role_view,
        route="admin_accounts_roles_revoke",
        permission="admin.accounts.manage",
        method_mask=POST,
        require_csrf=True,
    ]()
    .add_view[
        admin_add_account_claim_view,
        route="admin_accounts_claims_add",
        permission="admin.accounts.manage",
        method_mask=POST,
        require_csrf=True,
    ]()
    .add_view[
        admin_remove_account_claim_view,
        route="admin_accounts_claims_remove",
        permission="admin.accounts.manage",
        method_mask=POST,
        require_csrf=True,
    ]()
)

comptime CAFE_WS_MODULE = CAFE_WS_ROUTES_MOD.add_websocket_view[
    cafe_ws_view, route="ws_orders", permission="orders.read"
]()


# ---------------------------------------------------------------------------
# 3. Sealed Compile-Time Application Config (`CAFE_MER_CFG`)
# ---------------------------------------------------------------------------

comptime CAFE_MER_CFG = (
    Configurator()
    .include["otel"](mer_otel())
    .include["tracing"](mer_tracing())
    .include["sql"](mer_sql())
    .include["retry"](mer_retry[CafeRetryPolicy, CafeEnv]())
    .include["tm"](mer_tm[CafeTmPolicy, CafeError, CafeEnv]())
    .include["identity"](mer_identity_sql())
    .include["web_security"](mer_web_security())
    .include["output_cache"](mer_output_cache())
    .include["availability"](mer_availability())
    .include["prometheus"](mer_prometheus())
    .include["rate_limit"](mer_rate_limit())
    .include["dashboard"](mer_dashboard())
    .include["locale"](mer_locale())
    .include["max_tasks"](mer_max_tasks[4]())
    .set_security_policy[IdentitySecurityPolicy[CafeError, CafeEnv]]()
    .add_permission["orders.read"]()
    .add_permission["orders.place"]()
    .add_permission["orders.cancel"]()
    .add_permission["orders.collect"]()
    .add_permission["dashboard.view"]()
    .add_permission["orders.advance"]()
    .add_permission["admin.roles.manage"]()
    .add_permission["admin.accounts.manage"]()
    .set_default_csrf_options[True]()
    .set_locale_negotiator[MatchdictLocaleNegotiator]()
    .add_static_view[
        "static", CAFE_STATIC_VIEW_PREFIX, CafeViteStaticAssets, is_vite=True
    ]()
    .add_locales[CafeStaticI18nSource, default_locale="en-US"]()
    .add_tween[
        "cafe_obs",
        cafe_observability_tween,
        over=MER_RETRY_TWEEN_NAME,
        under=TWEEN_INGRESS,
    ]()
    .add_route["root_redirect", "/", GET | HEAD]()
    .add_view[
        root_locale_redirect_view,
        route="root_redirect",
        method_mask=GET | HEAD,
    ]()
    .include["ops"](CAFE_OPS_MODULE)
    .include["identity", CAFE_IDENTITY_PREFIX](CAFE_IDENTITY_MODULE)
    .include["orders", CAFE_ORDERS_PREFIX](CAFE_ORDERS_MODULE)
    .include["pickup_api", CAFE_PICKUP_PREFIX](CAFE_PICKUP_API_MODULE)
    .include["dashboard_api", CAFE_DASHBOARD_PREFIX](CAFE_DASHBOARD_API_MODULE)
    .include["admin_api", CAFE_ADMIN_PREFIX](CAFE_ADMIN_API_MODULE)
    .include["ws"](CAFE_WS_MODULE)
    .route_prefix_context[CAFE_LANG_PREFIX](CAFE_SITE_MODULE)
    .add_exception_view[cafe_exception_view]()
    .add_notfound_view[cafe_notfound_view]()
    .add_forbidden_view[cafe_forbidden_view]()
    .with_app_state[CafeState]()
    .commit()
)

comptime _CafeMerCfgInner = type_of(CAFE_MER_CFG)


struct CafeAppCfg(Copyable, ImplicitlyCopyable, MerConfigSpec, Movable):
    """Nominal `MerConfigSpec` wrapper preventing recursive `ActionAppend` symbol bloat.
    """

    comptime ActionsType = _CafeMerCfgInner.ActionsType
    comptime ExtensionsMask: UInt32 = _CafeMerCfgInner.ExtensionsMask
    comptime IdentityCapsMask: UInt32 = _CafeMerCfgInner.IdentityCapsMask
    comptime IdentityPoliciesMask: UInt32 = (
        _CafeMerCfgInner.IdentityPoliciesMask
    )
    comptime TaskWidthValue: Int = _CafeMerCfgInner.TaskWidthValue
    comptime AppStateType = _CafeMerCfgInner.AppStateType

    def __init__(out self):
        pass


comptime CafeMerConfigType = CafeAppCfg


# ---------------------------------------------------------------------------
# 4. Compile-Time Invariants (`verify_cafe_mer_config`)
# ---------------------------------------------------------------------------


def verify_cafe_mer_config():
    """Verify `CAFE_MER_CFG` segments, AppState, permissions, bound routes/views/tweens, and zero overrides at comptime.
    """
    _ = CAFE_MER_CFG
    assert_configured_tweens_valid[CafeAppCfg, CafeError, CafeEnv]()
    assert_tween_pipeline_matches_config[CafeAppCfg]()
    comptime assert (
        CAFE_MER_CFG.ExtensionsMask == CAFE_MER_EXTENSIONS
    ), "CAFE_MER_CFG extensions must match CAFE_MER_EXTENSIONS"
    comptime assert (
        CAFE_MER_CFG.Env == CafeEnv
    ), "CAFE_MER_CFG.Env must match CafeEnv"
    comptime assert (
        CAFE_MER_CFG.introspector().active_segment_count() == 11
    ), "Full-Stack Cafe must activate all 11 application segments"
    comptime assert CAFE_MER_CFG.route_count() == 35, (
        "Full-Stack Cafe must register all 35 canonical routes (1 root"
        " redirect + 6 ops + 8 localized site/admin + 10 core API/SSE/WS +"
        " 10 admin API)"
    )
    comptime assert (
        CAFE_MER_CFG.view_count() == 36
    ), "Full-Stack Cafe must bind all 36 HTTP views"
    comptime assert (
        CAFE_MER_CFG.introspector().websocket_view_count() == 1
    ), "Full-Stack Cafe must bind 1 WebSocket view"
    comptime assert (
        CAFE_MER_CFG.introspector().static_view_count() == 1
    ), "Full-Stack Cafe must bind 1 Vite static view"
    comptime assert (
        CAFE_MER_CFG.introspector().tween_count() == 3
    ), "Full-Stack Cafe must bind 3 tweens (cafe_obs, mer.retry, mer.tm)"
    comptime assert (
        CAFE_MER_CFG.introspector().permission_count() == 8
    ), "Full-Stack Cafe must register all 8 canonical RBAC permissions"
    comptime assert (
        CAFE_MER_CFG.introspector().exception_view_count() == 3
    ), "Full-Stack Cafe must bind exception, notfound, and forbidden views"
    comptime assert (
        CAFE_MER_CFG.introspector().overridden_action_count() == 0
    ), "Full-Stack Cafe config must have zero unintended overrides"
    comptime assert (
        CAFE_MER_CFG.route_count() == CAFE_ROUTE_CFG.route_count()
    ), "CAFE_MER_CFG and CAFE_ROUTE_CFG must declare the exact same route count"
    comptime assert CAFE_ROUTES.path["root_redirect"]() == StaticString(
        "/"
    ), "CAFE_ROUTES root_redirect must resolve to /"
    comptime assert active_route_full_pattern[
        CafeRouteCfg.ActionsType, "home"
    ]() == StaticString("/{lang}"), "CAFE_ROUTES home must resolve to /{lang}"
    comptime assert active_route_full_pattern[
        CafeRouteCfg.ActionsType, "menu"
    ]() == StaticString(
        "/{lang}/menu"
    ), "CAFE_ROUTES menu must resolve to /{lang}/menu"
    comptime assert active_route_full_pattern[
        CafeRouteCfg.ActionsType, "login_page"
    ]() == StaticString(
        "/{lang}/login"
    ), "CAFE_ROUTES login_page must resolve to /{lang}/login"
    comptime assert active_route_full_pattern[
        CafeRouteCfg.ActionsType, "pickup_page"
    ]() == StaticString(
        "/{lang}/pickup"
    ), "CAFE_ROUTES pickup_page must resolve to /{lang}/pickup"
    comptime assert active_route_full_pattern[
        CafeRouteCfg.ActionsType, "pickup_stream"
    ]() == StaticString(
        "/{lang}/pickup/stream"
    ), "CAFE_ROUTES pickup_stream must resolve to /{lang}/pickup/stream"
    comptime assert active_route_full_pattern[
        CafeRouteCfg.ActionsType, "dashboard_page"
    ]() == StaticString(
        "/{lang}/dashboard"
    ), "CAFE_ROUTES dashboard_page must resolve to /{lang}/dashboard"
    comptime assert active_route_full_pattern[
        CafeRouteCfg.ActionsType, "admin_roles_page"
    ]() == StaticString(
        "/{lang}/admin/roles"
    ), "CAFE_ROUTES admin_roles_page must resolve to /{lang}/admin/roles"
    comptime assert active_route_full_pattern[
        CafeRouteCfg.ActionsType, "admin_accounts_page"
    ]() == StaticString(
        "/{lang}/admin/accounts"
    ), "CAFE_ROUTES admin_accounts_page must resolve to /{lang}/admin/accounts"
    comptime assert route_has_capture[
        CafeRouteCfg, "home", "lang"
    ](), "home route must capture {lang}"
    comptime assert route_has_capture[
        CafeRouteCfg, "menu", "lang"
    ](), "menu route must capture {lang}"
    comptime assert route_has_capture[
        CafeRouteCfg, "pickup_stream", "lang"
    ](), "pickup_stream route must capture {lang}"
    comptime assert route_has_capture[
        CafeRouteCfg, "admin_roles_page", "lang"
    ](), "admin_roles_page route must capture {lang}"
    comptime assert route_has_capture[
        CafeRouteCfg, "admin_accounts_page", "lang"
    ](), "admin_accounts_page route must capture {lang}"
    comptime assert not route_has_capture[
        CafeRouteCfg, "root_redirect", "lang"
    ](), "root_redirect must stay unprefixed"
    comptime assert not route_has_capture[
        CafeRouteCfg, "dashboard_stream", "lang"
    ](), "dashboard_stream must stay unprefixed"
    comptime assert not route_has_capture[
        CafeRouteCfg, "admin_roles", "lang"
    ](), "admin_roles must stay unprefixed"
    comptime assert not route_has_capture[
        CafeRouteCfg, "admin_accounts", "lang"
    ](), "admin_accounts must stay unprefixed"
    comptime assert CAFE_ROUTES.path["dashboard_stream"]() == StaticString(
        "/dashboard/stream"
    ), "CAFE_ROUTES dashboard_stream must resolve to /dashboard/stream"
    comptime assert CAFE_ROUTES.path["pickup_collect"]() == StaticString(
        "/pickup/collect"
    ), "CAFE_ROUTES pickup_collect must resolve to /pickup/collect"
    comptime assert CAFE_ROUTES.path["orders"]() == StaticString(
        "/orders"
    ), "CAFE_ROUTES orders must resolve to /orders"
    comptime assert CAFE_ROUTES.path["login"]() == StaticString(
        "/identity/login"
    ), "CAFE_ROUTES login must resolve to /identity/login"
    comptime assert CAFE_ROUTES.path["admin_roles"]() == StaticString(
        "/admin/roles"
    ), "CAFE_ROUTES admin_roles must resolve to /admin/roles"
    comptime assert CAFE_ROUTES.path["admin_accounts"]() == StaticString(
        "/admin/accounts"
    ), "CAFE_ROUTES admin_accounts must resolve to /admin/accounts"
    comptime assert CAFE_ROUTES.path["ws_orders"]() == StaticString(
        "/ws/orders"
    ), "CAFE_ROUTES ws_orders must resolve to /ws/orders"
    comptime assert CAFE_STATIC_VIEW_PREFIX == StaticString(
        "/static"
    ), "CAFE_STATIC_VIEW_PREFIX must resolve to /static"
    comptime assert CAFE_STATIC_PREFIX == StaticString(
        "/static/"
    ), "CAFE_STATIC_PREFIX must resolve to /static/"
