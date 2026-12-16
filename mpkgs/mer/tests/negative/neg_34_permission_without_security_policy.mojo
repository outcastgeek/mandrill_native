"""Negative proof #34: `Configurator.add_view[ok_view, route="home", permission="edit"]` with no `SecurityPolicy` configured MUST fail `validate_committed_config` at compile time."""

from mer import Configurator, GET, Request, Response


def ok_view(req: Request) -> Response:
    _ = req
    return Response("ok")


def main():
    var cfg = (
        Configurator()
        .add_route["home", "/", GET]()
        .add_view[ok_view, route="home", permission="edit"]()
        .commit()
    )
    _ = cfg
