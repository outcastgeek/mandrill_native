# expected-error: ConfigurationError: invalid route pattern syntax, non-terminal wildcard, or duplicate capture name
"""Negative proof #8: Invalid route pattern (unclosed `{id`) MUST fail to compile."""

from mer import Configurator


def main():
    var cfg = Configurator().add_route["bad_unclosed", "/orders/{id"]().commit()
    _ = cfg
