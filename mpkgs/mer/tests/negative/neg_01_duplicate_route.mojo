# expected-error: ConfigurationConflictError: conflicting actions share the same discriminator without a strict outer includepath override
"""Negative proof #1: Duplicate route name in the same includepath MUST fail to compile."""

from mer import Configurator


def main():
    var cfg = (
        Configurator()
        .add_route["orders", "/orders"]()
        .add_route["orders", "/orders-duplicate"]()
        .commit()
    )
    _ = cfg
