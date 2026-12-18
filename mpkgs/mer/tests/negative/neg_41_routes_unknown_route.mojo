# expected-error: ReverseUrlError: route references an unregistered route name
"""Negative proof #41: `ROUTES.path["missing_route"]()` referencing an unregistered route MUST fail `assert_valid_route_params` at compile time."""

from mer import Configurator, GET


def main():
    comptime CFG = Configurator().add_route["home", "/", GET]().commit()
    comptime ROUTES = CFG.routes()
    var p = ROUTES.path["missing_route"]()
    _ = p
