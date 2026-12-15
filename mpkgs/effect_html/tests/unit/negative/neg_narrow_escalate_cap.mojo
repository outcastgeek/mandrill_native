"""Negative compile-fail test: HtmlBuilder.narrow cannot escalate capabilities."""

from effect_html import HTML_CAP_NONCE, inert_html


def main():
    var h = inert_html()
    _ = h.narrow[HTML_CAP_NONCE]()
