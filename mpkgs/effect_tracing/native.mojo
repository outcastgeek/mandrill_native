"""Concrete C-ABI export verifying Mojo `effect_tracing` + Rust bridge linkage."""

from effect import CACHE_LINE_ALIGNMENT
from effect_tracing import (
    TRACING_SPAN_LEVEL_INFO,
    TracingCapacity,
    assert_tracing_c_abi_layouts,
    query_tracing_demand,
)


@export("effect_tracing_native_demand_smoke")
def native_tracing_demand_smoke(spans: Int32) abi("C") -> Int32:
    """Return 1 when C-ABI layout locks and Rust Tracing demand query succeed, 0 on error.
    """
    assert_tracing_c_abi_layouts()
    if spans <= Int32(0):
        return Int32(0)
    var cap = TracingCapacity(
        spans=Int(spans),
        name_bytes=64,
        annotations=4,
        annotation_bytes=128,
        controls_frames=4,
        diagnostic_entries=8,
        diagnostic_message_bytes=128,
        diagnostic_snapshots=2,
        span_level=TRACING_SPAN_LEVEL_INFO,
    )
    try:
        var demand = query_tracing_demand(cap)
        if (
            demand.min_total_bytes > 0
            and demand.required_alignment >= CACHE_LINE_ALIGNMENT
        ):
            return Int32(1)
        return Int32(0)
    except:
        return Int32(0)
