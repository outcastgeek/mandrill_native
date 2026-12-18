# expected-error: ConfigurationError: view or override_renderer references an unregistered renderer name
"""Negative proof #12: `add_view(renderer='unknown')` referencing an unregistered renderer MUST fail to compile."""

from mer import Configurator, Request, Response


def bad_renderer_view(req: Request) -> Response:
    _ = req
    return Response("bad")


def main():
    var cfg = (
        Configurator()
        .add_route["home", "/"]()
        .add_view[
            bad_renderer_view, route="home", renderer="unknown_engine"
        ]()
        .commit()
    )
    _ = cfg
