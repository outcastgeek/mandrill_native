"""Negative compile-fail test (#37): Void DSL tag `input` forbids bracket children."""

from effect_html import input


def main():
    _ = input["bad"]
