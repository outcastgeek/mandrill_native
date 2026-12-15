"""Negative proof #4: Duplicate custom predicate name in the same includepath MUST fail to compile."""

from mer.config import MerConfig


struct PredA:
    pass


struct PredB:
    pass


def main():
    var cfg = (
        MerConfig()
        .add_view_predicate["custom_flag", PredA]()
        .add_view_predicate["custom_flag", PredB]()
        .commit()
    )
    _ = cfg
