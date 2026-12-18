# expected-error: ConfigurationError: add_route FactoryType must conform to RootFactory, MerSyncCallableRootFactory, or MerEffectCallableRootFactory
"""Negative proof #57: `Configurator.add_route[..., FactoryType=NonFactory]()` MUST fail at compile time."""

from mer import Configurator


struct NonFactory:
    pass


def main():
    var cfg = (
        Configurator()
        .add_route["item", "/items/{id}", FactoryType=NonFactory]()
        .commit()
    )
    _ = cfg
