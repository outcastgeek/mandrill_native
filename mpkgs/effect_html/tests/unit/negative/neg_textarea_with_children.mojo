"""Negative compile-fail test: <textarea> forbids child elements via Element."""

from effect_html import Element, StaticTextNode


def main():
    _ = Element["textarea", Tuple[], Tuple[StaticTextNode["bad"]]](
        (), (StaticTextNode["bad"](),)
    )
