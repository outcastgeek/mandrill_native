"""Negative proof #8c: Non-terminal wildcard (`/*rest/tail`) MUST fail to compile."""

from mer.config import MerConfig


def main():
    var cfg = MerConfig().add_route["bad_star", "/files/*rest/tail"]().commit()
    _ = cfg
