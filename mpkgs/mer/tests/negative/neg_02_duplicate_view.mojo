"""Negative proof #2: Duplicate view on identical (route, ContextType, view_name, phash) MUST fail to compile."""

from mer.config import MerConfig


struct ViewA:
    pass


struct ViewB:
    pass


def main():
    var cfg = (
        MerConfig()
        .add_route["home", "/"]()
        .add_view[ViewA, route="home", renderer="string"]()
        .add_view[ViewB, route="home", renderer="string"]()
        .commit()
    )
    _ = cfg
