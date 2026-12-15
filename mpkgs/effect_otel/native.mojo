"""Concrete C-ABI export verifying Mojo `effect_otel` + Rust bridge linkage."""

from effect import CACHE_LINE_ALIGNMENT
from effect_otel import (
    OtelCapacity,
    assert_otel_c_abi_layouts,
    query_otel_demand,
)


@export("effect_otel_native_demand_smoke")
def native_otel_demand_smoke(spans: Int32) abi("C") -> Int32:
    """Return 1 when C-ABI layout locks and Rust OTel demand query succeed, 0 on error.
    """
    assert_otel_c_abi_layouts()
    if spans <= Int32(0):
        return Int32(0)
    var cap = OtelCapacity(
        spans=Int(spans),
        name_bytes=64,
        annotations=4,
        annotation_bytes=128,
        signal_records=8,
        signal_record_bytes=256,
        event_name_bytes=64,
        signal_attributes=8,
        signal_links=2,
        metric_descriptors=8,
        metric_series_per_descriptor=8,
        metric_drafts=8,
        metric_labels_per_series=4,
        metric_label_bytes_per_series=128,
        propagation_carriers=4,
        propagation_fields=8,
        propagation_values=8,
        propagation_bytes=512,
        export_batches=4,
        export_bytes_per_batch=1024,
        controls_frames=16,
        diagnostic_entries=8,
        diagnostic_message_bytes=128,
        diagnostic_snapshots=2,
        lifecycle_additional_observers=0,
        shutdown_workers=2,
        shutdown_panic_bytes=128,
        shutdown_worker_stack_bytes=64 * 1024,
        parker_slots=8,
        run_frame_size=4096,
        blocking_queue_capacity=4,
        blocking_workers=1,
        context_slots=8,
    )
    try:
        var demand = query_otel_demand(cap)
        if (
            demand.min_total_bytes > 0
            and demand.required_alignment >= CACHE_LINE_ALIGNMENT
        ):
            return Int32(1)
        return Int32(0)
    except:
        return Int32(0)
