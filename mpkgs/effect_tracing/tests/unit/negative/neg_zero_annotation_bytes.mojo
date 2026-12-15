"""Compile-fail test: StaticTracingCapacity with annotations > 0 and annotation_bytes == 0 must fail."""

from effect_tracing import StaticTracingCapacity, TRACING_SPAN_LEVEL_INFO


def main():
    _ = StaticTracingCapacity[
        16, 64, 4, 0, 4, 16, 256, 1, TRACING_SPAN_LEVEL_INFO
    ]()
