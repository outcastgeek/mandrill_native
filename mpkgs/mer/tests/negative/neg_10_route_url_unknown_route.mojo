# expected-error: ReverseUrlError: route_url references an unregistered route name
"""Negative proof #10: `route_url['missing']` referencing an unregistered route MUST fail to compile."""

from mer import Configurator, EmptyPath


def main():
    comptime CFG = Configurator().add_route["home", "/"]().commit()
    CFG.assert_route_url["missing", EmptyPath]()
