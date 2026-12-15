"""Compile-fail negative test: Zero max entry bytes in `StaticFiniteOutputPolicy` rejected at compile time."""

from effect_server_web import StaticFiniteOutputPolicy


def main():
    _ = StaticFiniteOutputPolicy[0, 16, 60]()
