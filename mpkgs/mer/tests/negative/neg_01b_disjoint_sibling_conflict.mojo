# expected-error: ConfigurationConflictError: conflicting actions share the same discriminator without a strict outer includepath override
"""Negative proof #1b: Disjoint sibling includes registering the same route name MUST fail to compile."""

from mer import Configurator

comptime MOD_A = Configurator().add_route["shared_route", "/a"]()
comptime MOD_B = Configurator().add_route["shared_route", "/b"]()


def main():
    var cfg = (
        Configurator()
        .include["mod_a"](MOD_A)
        .include["mod_b"](MOD_B)
        .commit()
    )
    _ = cfg
