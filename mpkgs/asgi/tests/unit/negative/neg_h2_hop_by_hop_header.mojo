"""Compile-fail test: RFC 9113 forbidden HTTP/2 hop-by-hop headers must not compile."""

from asgi import ASGI_PROTOCOL_HTTP1_AND_HTTP2, StaticHeader


def main():
    # Invalid: `connection` is forbidden on HTTP/2 responses.
    _ = StaticHeader[
        "connection", "keep-alive", ASGI_PROTOCOL_HTTP1_AND_HTTP2
    ]()
