"""Negative compile-fail test: invalid HTML attribute name with space/delimiter fails at comptime."""

from std.collections.string import StringSpan
from effect_html import StaticAttr


def main():
    _ = StaticAttr["bad attr=name", ImmStaticOrigin](StringSpan("x"))
