"""Compile-fail negative test: Malformed BCP 47 culture tag (`en--US`) rejected at compile time."""

from effect_server_web import StaticCultureId


def main():
    _ = StaticCultureId["en--US"]()
