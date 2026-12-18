# expected-error: ConfigurationError: add_view, add_websocket_view, or set_default_permission declares a permission without a configured SecurityPolicy
"""Negative proof #14: `add_view(permission='admin')` with no `SecurityPolicy` configured MUST fail to compile."""

from mer import Configurator, Request, Response


def admin_view(req: Request) -> Response:
    _ = req
    return Response("admin")


def main():
    var cfg = (
        Configurator()
        .add_permission["admin"]()
        .add_route["admin", "/admin"]()
        .add_view[
            admin_view, route="admin", renderer="html", permission="admin"
        ]()
        .commit()
    )
    _ = cfg
