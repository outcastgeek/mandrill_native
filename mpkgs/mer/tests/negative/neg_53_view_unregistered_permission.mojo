# expected-error: ConfigurationError: permission referenced in view, websocket view, or set_default_permission is not registered via Configurator.add_permission[...]
"""Negative proof #53: `add_view[..., permission="orders.plce"]()` referencing a permission not registered via `add_permission` MUST fail at `.commit()`."""

from mer import AllowAllSecurityPolicy, Configurator, CoreEnv, Request, Response


def place_order(req: Request) -> Response:
    _ = req
    return Response("ok")


def main():
    var cfg = (
        Configurator()
        .set_security_policy[AllowAllSecurityPolicy[NoneType, CoreEnv]]()
        .add_permission["orders.read"]()
        .add_route["place", "/orders"]()
        .add_view[place_order, route="place", permission="orders.plce"]()
        .commit()
    )
    _ = cfg
