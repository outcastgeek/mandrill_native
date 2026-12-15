"""Compile-fail negative test: empty/malformed SQL identifier MUST fail at comptime."""

from effect_sql import StaticIdentifier


def main():
    # Invalid: empty identifier must trigger `comptime assert` in `StaticIdentifier`.
    _ = StaticIdentifier[""]()
