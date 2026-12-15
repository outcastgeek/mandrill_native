"""Negative proof #5: Cyclic tweens (`A over B`, `B over A`) MUST fail to compile."""

from mer.config import MerConfig


struct TweenA:
    pass


struct TweenB:
    pass


def main():
    var cfg = (
        MerConfig()
        .add_tween["tween_a", TweenA, over="tween_b"]()
        .add_tween["tween_b", TweenB, over="tween_a"]()
        .commit()
    )
    _ = cfg
