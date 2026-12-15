"""Negative compile-fail test: invalid HTML tag name with delimiter fails at comptime."""

from effect_html import Element


def main():
    _ = Element["div><script", Tuple[], Tuple[]]((), ())
