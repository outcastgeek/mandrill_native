# expected-error: ReverseUrlError: static_path / static_url references an unregistered static view name
"""Negative proof #44: `ROUTES.static_path["missing_static"]("a.js")` referencing an unregistered static view MUST fail `assert_valid_static_view` at compile time."""

from mer import Configurator, GET


def main() raises:
    comptime CFG = (
        Configurator()
        .add_static_view["static", "/static"]()
        .add_route["home", "/", GET]()
        .commit()
    )
    comptime ROUTES = CFG.routes()
    var p = ROUTES.static_path["missing_static"]("a.js")
    _ = p
