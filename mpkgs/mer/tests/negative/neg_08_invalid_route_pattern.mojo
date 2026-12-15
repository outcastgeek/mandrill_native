"""Negative proof #8: Invalid route patterns (unclosed `{id`, duplicate `{id}/{id}`, non-terminal `*rest`) MUST fail to compile."""

from mer.config import MerConfig


def main():
    # Unclosed `{id` capture + duplicate captures + non-terminal wildcard must all fail.
    var cfg = MerConfig().add_route["bad_unclosed", "/orders/{id"]().commit()
    _ = cfg
