"""512 MB root MemoryPlan blueprint, 6 disjoint segment tags, and 7 Rust sub-partition caps."""

from effect import CACHE_LINE_ALIGNMENT, HasMemory
from asgi import (
    ASGI_PROTOCOL_HTTP1_AND_HTTP2,
    AsgiError,
    AsgiHostCapacities,
    AsgiRustSegmentBudget,
    AsgiTokioConfig,
    MemoryBudgetBlueprint,
    ProtocolSpec,
    assert_c_abi_layouts,
    query_rust_demand,
)


struct RustServerSegment:
    pass


struct AsgiDriverSegment:
    pass


struct AsgiPayloadSegment:
    pass


struct AsgiCleanupSegment:
    pass


struct ComputeSegment:
    pass


struct AppDomainSegment:
    pass


comptime MB = 1024 * 1024
comptime ROOT_BUDGET_BYTES = 512 * MB
comptime RUST_SEGMENT_BYTES = 128 * MB
comptime DRIVER_SEGMENT_BYTES = 64 * MB
comptime PAYLOAD_SEGMENT_BYTES = 128 * MB
comptime CLEANUP_SEGMENT_BYTES = 32 * MB
comptime COMPUTE_SEGMENT_BYTES = 64 * MB
comptime APP_SEGMENT_BYTES = 64 * MB

# 7 physically disjoint sub-partitions strictly inside the dedicated 128 MB Rust segment:
comptime RUST_HOST_META_BYTES = 86 * MB
comptime RUST_TOKIO_BYTES = 4 * MB
comptime RUST_REQUESTS_BYTES = 12 * MB
comptime RUST_BODIES_BYTES = 12 * MB
comptime RUST_WEBSOCKET_BYTES = 4 * MB
comptime RUST_BRIDGE_BYTES = 4 * MB
comptime RUST_PROCESS_BYTES = 0

# Consumer-selected stack scratch budget for `/memory` JSON telemetry formatting
# (158 literal JSON bytes + 7 * 20 max Int64 decimal digits = 298 B upper bound).
comptime MEMORY_JSON_STACK_BUF_BYTES = 384

comptime GatewayBlueprint = MemoryBudgetBlueprint[
    ROOT_BUDGET_BYTES,
    CACHE_LINE_ALIGNMENT,
    RustServerSegment,
    RUST_SEGMENT_BYTES,
    AsgiDriverSegment,
    DRIVER_SEGMENT_BYTES,
    AsgiPayloadSegment,
    PAYLOAD_SEGMENT_BYTES,
    AsgiCleanupSegment,
    CLEANUP_SEGMENT_BYTES,
    ComputeSegment,
    COMPUTE_SEGMENT_BYTES,
    AppDomainSegment,
    APP_SEGMENT_BYTES,
]


def verify_gateway_comptime_proofs[R: HasMemory & Deinitable]():
    """Verify C-ABI layouts, protocol specs, 512 MB blueprint, driver slot layout, and 7 Rust sub-partitions.
    """
    assert_c_abi_layouts()
    _ = ProtocolSpec[ASGI_PROTOCOL_HTTP1_AND_HTTP2, UInt32(5000), True, True]()
    _ = GatewayBlueprint()
    GatewayBlueprint.verify_driver_slot_layout[
        AsgiError, R, 4096, CACHE_LINE_ALIGNMENT
    ]()
    GatewayBlueprint.verify_rust_subpartitions[
        RUST_HOST_META_BYTES,
        RUST_TOKIO_BYTES,
        RUST_REQUESTS_BYTES,
        RUST_BODIES_BYTES,
        RUST_WEBSOCKET_BYTES,
        RUST_BRIDGE_BYTES,
        RUST_PROCESS_BYTES,
    ]()


def build_tokio_config(worker_threads: UInt32) -> AsgiTokioConfig:
    return AsgiTokioConfig(
        worker_threads=worker_threads,
        max_blocking_threads=UInt32(4),
        task_admission_limit=UInt32(256),
        blocking_admission_limit=UInt32(16),
        prepared_timers=UInt32(64),
        install_os_signal_cancel=True,
        diag_entries=UInt32(64),
        diag_messages=UInt32(64),
        diag_bytes_per_message=UInt32(256),
        diag_snapshots=UInt32(2),
    )


def build_host_capacities(
    max_conns: UInt32, max_reqs: UInt32
) -> AsgiHostCapacities:
    return AsgiHostCapacities(
        max_connections=max_conns,
        max_concurrent_requests=max_reqs,
        max_queued_requests=UInt32(16),
        queue_wait_ms=UInt32(500),
        body_frames_per_request=UInt32(8),
        max_body_chunk_bytes=UInt32(65536),
        native_byte_buffers=UInt32(32),
        native_bytes_per_buffer=UInt32(65536),
        max_response_header_fields=UInt32(32),
        max_response_header_bytes=UInt32(8192),
        max_ws_connections=UInt32(16),
        ws_max_message_bytes=UInt32(1024 * 1024),
        ws_read_buffer_bytes=UInt32(65536),
        ws_write_buffer_bytes=UInt32(65536),
        ws_max_write_buffer_bytes=UInt32(256 * 1024),
        ws_max_frame_bytes=UInt32(65536),
        max_scope_extensions=UInt32(4),
        drain_timeout_ms=UInt32(3000),
        http1_header_timeout_ms=UInt32(5000),
        idle_timeout_ms=UInt32(30000),
        protocols=ASGI_PROTOCOL_HTTP1_AND_HTTP2,
        enable_websockets=True,
        enable_lifespan=True,
    )


def build_validated_rust_budget(
    tokio_cfg: AsgiTokioConfig, cap: AsgiHostCapacities
) raises -> AsgiRustSegmentBudget:
    """Validate consumer's 128 MB Rust segment against exact untouched crate lower bounds.
    """
    var floor = query_rust_demand(tokio_cfg, cap)
    var align = max(CACHE_LINE_ALIGNMENT, floor.required_alignment)
    var rust_budget = AsgiRustSegmentBudget(
        total_segment_bytes=RUST_SEGMENT_BYTES - 1 * MB,
        alignment=align,
        host_meta_bytes=RUST_HOST_META_BYTES,
        tokio_bytes=RUST_TOKIO_BYTES,
        requests_bytes=RUST_REQUESTS_BYTES,
        bodies_bytes=RUST_BODIES_BYTES,
        websocket_bytes=RUST_WEBSOCKET_BYTES,
        bridge_bytes=RUST_BRIDGE_BYTES,
        optional_process_bytes=RUST_PROCESS_BYTES,
    )
    if case .some(err) = floor.validate_budget(rust_budget):
        raise Error("Rust segment budget below demand floor: " + String(err))
    return rust_budget
