"""Negative proof #1: Duplicate route name in the same includepath MUST fail to compile."""

from mer.config import MerConfig


def main():
    var cfg = (
        MerConfig()
        .add_route["orders", "/orders"]()
        .add_route["orders", "/orders-duplicate"]()
        .commit()
    )
    _ = cfg
