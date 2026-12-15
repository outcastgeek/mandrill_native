"""Concrete C-ABI export verifying Mojo `effect_server_web` + Rust bridge linkage."""

from effect_server_web import (
    WebCapacities,
    assert_web_c_abi_layouts,
    query_web_demand,
)


@export("effect_server_web_native_demand_smoke")
def native_web_demand_smoke(max_concurrent_requests: UInt32) abi("C") -> Int32:
    """Return 1 when C-ABI layout locks and Rust Web demand query succeed, 0 on error.
    """
    assert_web_c_abi_layouts()
    if max_concurrent_requests == UInt32(0):
        return Int32(0)
    var cap = WebCapacities(
        method_override_form_bytes=UInt32(4096),
        method_override_form_fields=UInt32(16),
        prometheus_max_scrapes=UInt32(4),
        prometheus_output_bytes=UInt32(65536),
        prometheus_collector_capacity=UInt32(64),
        prometheus_metric_name_bytes=UInt32(128),
        prometheus_body_frames=UInt32(4),
        prometheus_body_chunk_bytes=UInt32(16384),
        prometheus_host_drain_timeout_ms=UInt32(5000),
        prometheus_panic_message_bytes=UInt32(256),
        max_csp_header_bytes=UInt32(2048),
        max_concurrent_requests=max_concurrent_requests,
        diagnostics_concurrency=UInt32(2),
        sql_probe_concurrency=UInt32(2),
        prometheus_enabled=True,
    )
    try:
        var demand = query_web_demand(cap)
        if (
            demand.min_total_segment_bytes > 0
            and demand.required_alignment >= 8
            and (demand.required_alignment & (demand.required_alignment - 1))
            == 0
            and demand.min_host_ext_bytes > 0
            and demand.min_prometheus_out_bytes > 0
        ):
            return Int32(1)
        return Int32(0)
    except:
        return Int32(0)
