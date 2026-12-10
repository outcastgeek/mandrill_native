"""Compile-fail test: uppercase ASGI header names must be rejected at compile time."""

from asgi import StaticHeader


def main():
    # Invalid: ASGI 3.0 requires lowercase header names.
    _ = StaticHeader["Content-Type", "text/plain"]()
