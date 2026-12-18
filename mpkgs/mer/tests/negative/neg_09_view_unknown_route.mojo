# expected-error: ConfigurationError: add_view / add_websocket_view references an unregistered route name
"""Negative proof #9: `add_view(route='missing')` referencing an unregistered route MUST fail to compile."""

from mer import Configurator, Request, Response


def orphan_view(req: Request) -> Response:
    _ = req
    return Response("orphan")


def main():
    var cfg = (
        Configurator()
        .add_route["home", "/"]()
        .add_view[orphan_view, route="missing", renderer="string"]()
        .commit()
    )
    _ = cfg
