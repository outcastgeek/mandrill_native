"""Negative compile-fail test: <textarea> forbids TrustedHtml at compile time."""

from effect_html import TrustedHtml, inert_html


def main():
    var h = inert_html()
    _ = h.textarea((), TrustedHtml.from_static("<b>bad</b>"))
