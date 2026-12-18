# expected-error: ConfigurationError: set_security_policy requires a type conforming to MerSecurityPolicy
"""Negative proof #51: `Configurator.set_security_policy[NonConformingType]()` MUST fail at compile time."""

from mer import Configurator


struct NonConformingPolicy:
    pass


def main():
    var cfg = (
        Configurator()
        .set_security_policy[NonConformingPolicy]()
        .commit()
    )
    _ = cfg
