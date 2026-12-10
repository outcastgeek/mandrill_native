"""Compile-fail test: CRLF header injection must be rejected at compile time."""

from asgi import StaticHeader


def main():
    # Invalid: CR/LF inside header value.
    _ = StaticHeader["x-custom", "ok\r\nset-cookie: evil=1"]()
