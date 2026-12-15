"""Negative proof #13: `add_view(wrapper='missing_view')` referencing an unregistered wrapper view MUST fail to compile."""

from mer.config import MerConfig


struct InnerView:
    pass


def main():
    var cfg = (
        MerConfig()
        .add_route["home", "/"]()
        .add_view[
            InnerView,
            route="home",
            renderer="html",
            wrapper="missing_layout_view",
        ]()
        .commit()
    )
    _ = cfg
