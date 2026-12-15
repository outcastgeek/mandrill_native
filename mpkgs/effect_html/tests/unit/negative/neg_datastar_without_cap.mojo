"""Negative compile-fail test: Datastar helpers require HTML_CAP_DATASTAR on HtmlBuilder."""

from std.collections.string import StringSpan
from effect_html import inert_html


def main():
    var h = inert_html()
    _ = h.on_click(StringSpan("$open = true"))
