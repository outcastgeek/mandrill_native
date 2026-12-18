# expected-error: ConfigurationError: add_view `wrapper=` references an unregistered wrapper view name
"""Negative proof #13: `add_view(wrapper='missing_layout_view')` referencing an unregistered wrapper view MUST fail to compile."""

from mer import Configurator, Request, Response


def inner_view(req: Request) -> Response:
    _ = req
    return Response("inner")


def main():
    var cfg = (
        Configurator()
        .add_route["home", "/"]()
        .add_view[
            inner_view,
            route="home",
            renderer="html",
            wrapper="missing_layout_view",
        ]()
        .commit()
    )
    _ = cfg
