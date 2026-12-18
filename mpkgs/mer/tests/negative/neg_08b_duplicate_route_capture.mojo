# expected-error: ConfigurationError: invalid route pattern syntax, non-terminal wildcard, or duplicate capture name
"""Negative proof #8b: Duplicate route capture name (`/{id}/{id}`) MUST fail to compile."""

from mer import Configurator


def main():
    var cfg = (
        Configurator()
        .add_route["dup_capture", "/orgs/{id}/items/{id}"]()
        .commit()
    )
    _ = cfg
