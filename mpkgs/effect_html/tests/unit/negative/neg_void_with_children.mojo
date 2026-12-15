"""Negative compile-fail test: HTML5 void element cannot accept children via Element."""

from effect_html import Element, StaticTextNode


def main():
    _ = Element["input", Tuple[], Tuple[StaticTextNode["bad"]]](
        (), (StaticTextNode["bad"](),)
    )
