"""Consumer `WebSecurityConfig` and `IdentityAsgiHook` builders for `MerServer`."""

from effect_server_identity import IdentityAsgiHook, ProtectedRouteRule
from effect_server_web import (
    COMPRESS_GZIP,
    COMPRESS_ZSTD,
    CSP_DIR_CONNECT_SRC,
    CSP_DIR_DEFAULT_SRC,
    CSP_DIR_IMG_SRC,
    CSP_DIR_OBJECT_SRC,
    CSP_DIR_SCRIPT_SRC,
    CSP_DIR_STYLE_SRC,
    CSP_SRC_NATIVE,
    CSP_SRC_NONCE,
    CSP_SRC_NONE,
    CSP_SRC_SELF,
    WebCspSourceConfig,
    WebSecurityConfig,
)
from mer import param
from ..budget import (
    CAFE_CORS_POLICY,
    CAFE_HSTS_POLICY,
    CAFE_MAX_REQUEST_BODY_BYTES,
)
from ..env import CAFE_TRUSTED_ORIGIN
from ..i18n import CafeI18n
from ..routes import CAFE_ROUTES, CAFE_STATIC_VIEW_PREFIX


def build_cafe_web_security_config(
    static_dir: String, host: String, port: Int
) -> WebSecurityConfig:
    """Build Full-Stack Cafe's Layer-1 transport security config for `MerServer.with_web_security(...)`.
    """
    var sec_cfg = WebSecurityConfig()
    sec_cfg.with_compression(COMPRESS_ZSTD | COMPRESS_GZIP)

    var cors_origins = List[String]()
    cors_origins.append(String(CAFE_TRUSTED_ORIGIN))
    if port > 0:
        var p = String(port)
        cors_origins.append(String("http://127.0.0.1:") + p)
        cors_origins.append(String("http://localhost:") + p)
        if (
            host != "127.0.0.1"
            and host != "localhost"
            and host.byte_length() > 0
        ):
            cors_origins.append(String("http://") + host + ":" + p)
    var cors_methods = List[String]()
    cors_methods.append(String("GET"))
    cors_methods.append(String("POST"))
    cors_methods.append(String("OPTIONS"))
    var cors_hdrs = List[String]()
    cors_hdrs.append(String("Content-Type"))
    cors_hdrs.append(String("X-CSRF-Token"))
    cors_hdrs.append(String("X-Identity-CSRF"))
    cors_hdrs.append(String("Accept-Language"))
    cors_hdrs.append(String("Authorization"))
    sec_cfg.with_cors(
        CAFE_CORS_POLICY(), cors_origins^, cors_methods^, cors_hdrs^
    )
    sec_cfg.with_body_limit(CAFE_MAX_REQUEST_BODY_BYTES)

    var peers = List[String]()
    peers.append(String("127.0.0.1"))
    sec_cfg.with_trusted_forwarding(peers^, 2, False)
    sec_cfg.with_nonce(True)
    sec_cfg.with_browser_defaults(
        String("strict-origin-when-cross-origin"), String("DENY")
    )

    var default_srcs = List[WebCspSourceConfig]()
    default_srcs.append(WebCspSourceConfig(CSP_SRC_SELF))
    sec_cfg.add_csp_directive(CSP_DIR_DEFAULT_SRC, default_srcs^)

    var script_srcs = List[WebCspSourceConfig]()
    script_srcs.append(WebCspSourceConfig(CSP_SRC_SELF))
    script_srcs.append(WebCspSourceConfig(CSP_SRC_NONCE))
    sec_cfg.add_csp_directive(CSP_DIR_SCRIPT_SRC, script_srcs^)

    var style_srcs = List[WebCspSourceConfig]()
    style_srcs.append(WebCspSourceConfig(CSP_SRC_SELF))
    style_srcs.append(WebCspSourceConfig(CSP_SRC_NONCE))
    sec_cfg.add_csp_directive(CSP_DIR_STYLE_SRC, style_srcs^)

    var img_srcs = List[WebCspSourceConfig]()
    img_srcs.append(WebCspSourceConfig(CSP_SRC_SELF))
    img_srcs.append(WebCspSourceConfig(CSP_SRC_NATIVE, String("data:")))
    sec_cfg.add_csp_directive(CSP_DIR_IMG_SRC, img_srcs^)

    var connect_srcs = List[WebCspSourceConfig]()
    connect_srcs.append(WebCspSourceConfig(CSP_SRC_SELF))
    sec_cfg.add_csp_directive(CSP_DIR_CONNECT_SRC, connect_srcs^)

    var obj_srcs = List[WebCspSourceConfig]()
    obj_srcs.append(WebCspSourceConfig(CSP_SRC_NONE))
    sec_cfg.add_csp_directive(CSP_DIR_OBJECT_SRC, obj_srcs^)

    sec_cfg.with_hsts(CAFE_HSTS_POLICY())
    if static_dir.byte_length() > 0:
        sec_cfg.with_static_assets(
            String(CAFE_STATIC_VIEW_PREFIX), static_dir.copy(), False
        )
    return sec_cfg^


def build_cafe_identity_hook() -> IdentityAsgiHook:
    """Build Full-Stack Cafe's Layer-1 `IdentityAsgiHook` route protection rules for `MerServer`.
    """
    var id_hook = IdentityAsgiHook(
        enable_cookie_auth=True,
        enable_bearer_auth=True,
        enforce_global_csrf_on_unsafe=False,
    )
    comptime for i in range(CafeI18n.LOCALE_COUNT):
        comptime loc = CafeI18n.locale_at(i)
        id_hook.add_route(
            ProtectedRouteRule(
                CAFE_ROUTES.path["pickup_page"](param["lang"](loc)),
                require_auth=True,
                require_csrf=False,
                required_role=String("customer"),
            )
        )
        id_hook.add_route(
            ProtectedRouteRule(
                CAFE_ROUTES.path["pickup_stream"](param["lang"](loc)),
                require_auth=True,
                require_csrf=False,
                required_role=String("customer"),
            )
        )
        id_hook.add_route(
            ProtectedRouteRule(
                CAFE_ROUTES.path["dashboard_page"](param["lang"](loc)),
                require_auth=True,
                require_csrf=False,
                required_role=String("operator"),
            )
        )
    id_hook.add_route(
        ProtectedRouteRule(
            String(CAFE_ROUTES.path["pickup_collect"]()),
            require_auth=True,
            require_csrf=True,
            required_role=String("customer"),
        )
    )
    id_hook.add_route(
        ProtectedRouteRule(
            String(CAFE_ROUTES.path["orders"]()),
            require_auth=True,
            require_csrf=True,
            required_role=String("customer"),
        )
    )
    id_hook.add_route(
        ProtectedRouteRule(
            String(CAFE_ROUTES.path["orders_cancel"]()),
            require_auth=True,
            require_csrf=True,
            required_role=String("customer"),
        )
    )
    id_hook.add_route(
        ProtectedRouteRule(
            String(CAFE_ROUTES.path["dashboard_stream"]()),
            require_auth=True,
            require_csrf=False,
            required_role=String("operator"),
        )
    )
    id_hook.add_route(
        ProtectedRouteRule(
            String(CAFE_ROUTES.path["dashboard_advance"]()),
            require_auth=True,
            require_csrf=True,
            required_role=String("operator"),
        )
    )
    return id_hook^
