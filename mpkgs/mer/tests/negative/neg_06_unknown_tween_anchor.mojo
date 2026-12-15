"""Negative proof #6: Tween referencing an unknown `over=`/`under=` anchor MUST fail to compile."""

from mer.config import MerConfig


struct MetricsTween:
    pass


def main():
    var cfg = (
        MerConfig()
        .add_tween["metrics", MetricsTween, over="nonexistent_anchor"]()
        .commit()
    )
    _ = cfg
