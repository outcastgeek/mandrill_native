"""Compile-fail negative test: LatencyUnit mismatched with CounterU64 or wrong UCUM unit spelling."""

from effect_otel import (
    LATENCY_UNIT_MILLISECONDS,
    NATIVE_HISTOGRAM_U64,
    StaticMetricSpec,
)


def main():
    # LATENCY_UNIT_MILLISECONDS requires exact UCUM spelling "ms", not "milliseconds"!
    _ = StaticMetricSpec[
        "http.server.duration",
        NATIVE_HISTOGRAM_U64,
        "milliseconds",
        LATENCY_UNIT_MILLISECONDS,
    ]()
