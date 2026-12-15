"""Negative proof #7: Cyclic view derivers (`D1 over D2`, `D2 over D1`) MUST fail to compile."""

from mer.config import MerConfig


struct Deriver1:
    pass


struct Deriver2:
    pass


def main():
    var cfg = (
        MerConfig()
        .add_view_deriver["d1", Deriver1, over="d2"]()
        .add_view_deriver["d2", Deriver2, over="d1"]()
        .commit()
    )
    _ = cfg
