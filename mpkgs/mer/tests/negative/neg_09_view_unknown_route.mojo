"""Negative proof #9: `add_view(route='missing')` referencing an unregistered route MUST fail to compile."""

from mer.config import MerConfig


struct OrphanView:
    pass


def main():
    var cfg = (
        MerConfig()
        .add_route["home", "/"]()
        .add_view[OrphanView, route="missing", renderer="string"]()
        .commit()
    )
    _ = cfg
