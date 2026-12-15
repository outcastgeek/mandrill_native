"""Negative compile-fail test: script_inline requires HTML_CAP_NONCE on HtmlBuilder."""

from std.collections.string import StringSpan
from effect_html import inert_html


def main():
    var h = inert_html()
    _ = h.script_inline((), StringSpan("console.log(1)"))
