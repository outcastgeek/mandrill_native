"""Negative compile-fail test: ShadowRootNode rejects modes other than 'open' and 'closed'."""

from effect_html import inert_html


def main():
    var h = inert_html()
    _ = h.shadow_root["invalid"]((), ())
