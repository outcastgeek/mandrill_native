# expected-error: ConfigurationError: invalid route pattern syntax, non-terminal wildcard, or duplicate capture name
"""Negative proof #8c: Non-terminal wildcard (`/*rest/tail`) MUST fail to compile."""

from mer import Configurator


def main():
    var cfg = (
        Configurator().add_route["bad_star", "/files/*rest/tail"]().commit()
    )
    _ = cfg
