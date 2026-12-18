# expected-error: ConfigurationConflictError: conflicting actions share the same discriminator without a strict outer includepath override
"""Negative proof #2: Duplicate view on identical (route, ContextType, view_name, phash) MUST fail to compile."""

from mer import Configurator, Request, Response


def view_a(req: Request) -> Response:
    _ = req
    return Response("a")


def view_b(req: Request) -> Response:
    _ = req
    return Response("b")


def main():
    var cfg = (
        Configurator()
        .add_route["home", "/"]()
        .add_view[view_a, route="home", renderer="string"]()
        .add_view[view_b, route="home", renderer="string"]()
        .commit()
    )
    _ = cfg
