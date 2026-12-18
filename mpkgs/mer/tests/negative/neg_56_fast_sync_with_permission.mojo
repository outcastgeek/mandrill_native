# expected-error: ConfigurationError: fast_sync=True route or view cannot combine with permission, require_csrf, wrapper, decorator, or http_cache
"""Negative proof #56: `add_view[..., permission="orders.read", fast_sync=True]()` MUST fail at `.commit()` (`fast_sync` cannot bypass auth/CSRF)."""

from mer import AllowAllSecurityPolicy, Configurator, CoreEnv, Request, Response


def orders_view(req: Request) -> Response:
    _ = req
    return Response("orders")


def main():
    var cfg = (
        Configurator()
        .set_security_policy[AllowAllSecurityPolicy[NoneType, CoreEnv]]()
        .add_permission["orders.read"]()
        .add_route["orders", "/orders"]()
        .add_view[
            orders_view,
            route="orders",
            permission="orders.read",
            fast_sync=True,
        ]()
        .commit()
    )
    _ = cfg
