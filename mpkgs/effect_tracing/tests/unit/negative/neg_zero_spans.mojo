"""Compile-fail test: StaticTracingCapacity with zero spans must be rejected at compile time."""

from effect_tracing import StaticTracingCapacity, TRACING_SPAN_LEVEL_INFO


def main():
    _ = StaticTracingCapacity[
        0, 64, 4, 256, 4, 16, 256, 1, TRACING_SPAN_LEVEL_INFO
    ]()
