"""Negative proof #12: `add_view(renderer='unknown')` referencing an unregistered renderer MUST fail to compile."""

from mer.config import MerConfig


struct BadRendererView:
    pass


def main():
    var cfg = (
        MerConfig()
        .add_route["home", "/"]()
        .add_view[BadRendererView, route="home", renderer="unknown_engine"]()
        .commit()
    )
    _ = cfg
