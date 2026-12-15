"""Negative proof #1b: Disjoint sibling includes registering the same route name MUST fail to compile."""

from mer.config import MerConfig

comptime MOD_A = MerConfig().add_route["shared_route", "/a"]()
comptime MOD_B = MerConfig().add_route["shared_route", "/b"]()


def main():
    var cfg = (
        MerConfig().include["mod_a"](MOD_A).include["mod_b"](MOD_B).commit()
    )
    _ = cfg
