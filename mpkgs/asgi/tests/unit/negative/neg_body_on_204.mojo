"""Compile-fail test: attaching a response body to HTTP 204 must not compile."""

from asgi import BodyStatus


def main():
    # Invalid: 204 No Content cannot carry a response body.
    _ = BodyStatus[204]()
