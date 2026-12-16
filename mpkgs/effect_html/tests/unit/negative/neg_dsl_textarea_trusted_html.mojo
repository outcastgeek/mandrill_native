"""Negative compile-fail test (#38): Controlled DSL `textarea` forbids `TrustedHtml`."""

from effect_html import TrustedHtml, textarea


def main():
    _ = textarea(TrustedHtml.from_static("<b>x</b>"))
