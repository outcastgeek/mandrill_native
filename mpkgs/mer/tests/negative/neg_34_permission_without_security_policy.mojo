# expected-error: ConfigurationError: add_view, add_websocket_view, or set_default_permission declares a permission without a configured SecurityPolicy
"""Negative proof #34: `Configurator.add_view[ok_view, route="home", permission="edit"]` with no `SecurityPolicy` configured MUST fail `validate_committed_config` at compile time."""

from mer import Configurator, GET, Request, Response


def ok_view(req: Request) -> Response:
    _ = req
    return Response("ok")


def main():
    var cfg = (
        Configurator()
        .add_permission["edit"]()
        .add_route["home", "/", GET]()
        .add_view[ok_view, route="home", permission="edit"]()
        .commit()
    )
    _ = cfg
