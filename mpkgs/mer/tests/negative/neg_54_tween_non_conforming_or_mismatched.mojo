# expected-error: ConfigurationError: add_tween TweenType must conform to MerCallableTween or MerTweenFactory
"""Negative proof #54: `Configurator.add_tween["bad", NonConformingTween]()` MUST fail at compile time (eliminates silent skip)."""

from mer import Configurator


struct NonConformingTween:
    pass


def main():
    var cfg = (
        Configurator()
        .add_tween["bad", NonConformingTween]()
        .commit()
    )
    _ = cfg
