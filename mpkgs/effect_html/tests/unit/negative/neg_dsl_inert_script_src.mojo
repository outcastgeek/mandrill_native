"""Negative compile-fail test (#40): `inert_html().script_src(...)` requires `HTML_CAP_NONCE`."""

from effect_html import inert_html


def main():
    _ = inert_html().script_src("/app.js")
