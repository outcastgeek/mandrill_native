"""Negative compile-fail test: csrf_hidden_input requires HTML_CAP_CSRF on HtmlBuilder."""

from effect_html import inert_html


def main():
    var h = inert_html()
    _ = h.csrf_hidden_input()
