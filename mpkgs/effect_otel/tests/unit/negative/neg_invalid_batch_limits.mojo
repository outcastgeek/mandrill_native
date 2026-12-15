"""Compile-fail negative test: StaticBatchLimits rejects batch > queue."""

from effect_otel import StaticBatchLimits


def main():
    # batch (16) > queue (8) must fail at compile time!
    _ = StaticBatchLimits[8, 16, 4096, 100]()
