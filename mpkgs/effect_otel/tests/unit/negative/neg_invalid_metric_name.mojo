"""Compile-fail negative test: invalid OTel 0.32 metric name (starts with digit / bad char)."""

from effect_otel import NATIVE_COUNTER_U64, StaticMetricSpec


def main():
    _ = StaticMetricSpec["1invalid.metric!", NATIVE_COUNTER_U64]()
