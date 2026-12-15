"""Compile-fail negative test: OTel 0.32 metric unit exceeds 63 ASCII bytes."""

from effect_otel import NATIVE_COUNTER_U64, StaticMetricSpec


def main():
    _ = StaticMetricSpec[
        "orders.count",
        NATIVE_COUNTER_U64,
        "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    ]()
