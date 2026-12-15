"""Concrete C-ABI export verifying Effect-based Mojo ASGI + Rust bridge linkage."""

from effect import CACHE_LINE_ALIGNMENT
from asgi import (
    ASGI_PROTOCOL_HTTP1_AND_HTTP2,
    AsgiHostCapacities,
    AsgiTokioConfig,
    assert_c_abi_layouts,
    query_rust_demand,
)


@export("asgi_native_demand_smoke")
def native_demand_smoke(max_connections: UInt32) abi("C") -> Int32:
    """Return 1 when C-ABI layout locks and Rust demand query succeed, 0 on error.
    """
    assert_c_abi_layouts()
    if max_connections == UInt32(0):
        return Int32(0)
    var tokio_cfg = AsgiTokioConfig(
        worker_threads=UInt32(2),
        max_blocking_threads=UInt32(2),
        task_admission_limit=UInt32(16),
        blocking_admission_limit=UInt32(4),
        prepared_timers=UInt32(16),
        install_os_signal_cancel=False,
        diag_entries=UInt32(64),
        diag_messages=UInt32(64),
        diag_bytes_per_message=UInt32(256),
        diag_snapshots=UInt32(2),
    )
    var cap = AsgiHostCapacities(
        max_connections=max_connections,
        max_concurrent_requests=max_connections,
        max_queued_requests=UInt32(4),
        queue_wait_ms=UInt32(1000),
        body_frames_per_request=UInt32(8),
        max_body_chunk_bytes=UInt32(16384),
        native_byte_buffers=UInt32(16),
        native_bytes_per_buffer=UInt32(16384),
        max_response_header_fields=UInt32(32),
        max_response_header_bytes=UInt32(4096),
        max_ws_connections=UInt32(4),
        ws_max_message_bytes=UInt32(65536),
        ws_read_buffer_bytes=UInt32(16384),
        ws_write_buffer_bytes=UInt32(16384),
        ws_max_write_buffer_bytes=UInt32(65536),
        ws_max_frame_bytes=UInt32(16384),
        max_scope_extensions=UInt32(4),
        drain_timeout_ms=UInt32(1000),
        http1_header_timeout_ms=UInt32(5000),
        idle_timeout_ms=UInt32(10000),
        protocols=ASGI_PROTOCOL_HTTP1_AND_HTTP2,
        enable_websockets=True,
        enable_lifespan=True,
    )
    try:
        var demand = query_rust_demand(tokio_cfg, cap)
        if (
            demand.min_total_bytes > 0
            and demand.required_alignment >= CACHE_LINE_ALIGNMENT
        ):
            return Int32(1)
        return Int32(0)
    except:
        return Int32(0)
