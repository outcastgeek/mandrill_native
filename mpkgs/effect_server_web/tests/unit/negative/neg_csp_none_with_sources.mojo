"""Compile-fail negative test: CSP exclusive `'none'` combined with another source."""

from effect_server_web import StaticCsp


def main():
    _ = StaticCsp[
        DefaultSrc="'self'",
        ScriptSrc="'none' 'self'",
        StyleSrc="'self'",
        ObjectSrc="'none'",
        FrameAncestors="'none'",
    ]()
