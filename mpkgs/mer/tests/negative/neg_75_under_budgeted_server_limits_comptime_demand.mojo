# expected-error: ServerLimits: server_pct slice is below exact ASGI Rust demand for consumer capacities
"""Negative proof #75: Under-budgeted `ServerLimits` for consumer's exact capacities MUST be rejected inside `mojo build` via `--interpreter-libs` real Rust `demand.rs`."""

from asgi import (
    ASGI_PROTOCOL_HTTP1_AND_HTTP2,
    ASGI_TOKIO_MIN_WORKER_THREADS,
    AsgiHostCapacities,
    AsgiTokioConfig,
)
from mer import (
    Configurator,
    GET,
    MB,
    RFC9113_HTTP2_HEADER_TABLE_BYTES,
    RFC9113_HTTP2_MIN_FRAME_BYTES,
    ServerLimits,
)


comptime _CFG = Configurator().add_route["home", "/", GET]().commit()

comptime _HIGH_CONCURRENCY_TOKIO = AsgiTokioConfig(
    worker_threads=ASGI_TOKIO_MIN_WORKER_THREADS,
    max_blocking_threads=ASGI_TOKIO_MIN_WORKER_THREADS,
    task_admission_limit=UInt32(514),
    blocking_admission_limit=ASGI_TOKIO_MIN_WORKER_THREADS,
    prepared_timers=UInt32(0),
    install_os_signal_cancel=False,
    diag_entries=UInt32(0),
    diag_messages=UInt32(0),
    diag_bytes_per_message=UInt32(0),
    diag_snapshots=UInt32(0),
)

comptime _HIGH_CONCURRENCY_HOST = AsgiHostCapacities(
    max_connections=UInt32(256),
    max_concurrent_requests=UInt32(256),
    max_queued_requests=UInt32(0),
    queue_wait_ms=UInt32(0),
    body_frames_per_request=UInt32(16),
    max_body_chunk_bytes=UInt32(RFC9113_HTTP2_MIN_FRAME_BYTES),
    native_byte_buffers=UInt32(0),
    native_bytes_per_buffer=UInt32(0),
    max_response_header_fields=UInt32(32),
    max_response_header_bytes=UInt32(RFC9113_HTTP2_HEADER_TABLE_BYTES),
    max_ws_connections=UInt32(0),
    ws_max_message_bytes=UInt32(0),
    ws_read_buffer_bytes=UInt32(0),
    ws_write_buffer_bytes=UInt32(0),
    ws_max_write_buffer_bytes=UInt32(0),
    ws_max_frame_bytes=UInt32(0),
    max_scope_extensions=UInt32(1),
    drain_timeout_ms=UInt32(3000),
    http1_header_timeout_ms=UInt32(0),
    idle_timeout_ms=UInt32(0),
    protocols=ASGI_PROTOCOL_HTTP1_AND_HTTP2,
    enable_websockets=False,
    enable_lifespan=True,
)


def main():
    # `memory=32 * MB` with `server_pct=50` (~16 MiB server slice) comfortably satisfies the
    # 1-request baseline floor inside `ServerLimits.__init__`, so construction passes — while
    # exact consumer demand for 256 concurrent HTTP/2 requests x 16 x 16 KiB body frames
    # (> 64 MiB body channels alone) MUST fail `assert_comptime_asgi_demand` inside `mojo build`
    # via `--interpreter-libs` (`mandrill_comptime_query_demand_v1`)!
    var limits = ServerLimits[
        type_of(_CFG),
        memory=32 * MB,
        server_pct=50,
        app_pct=50,
    ](
        max_concurrency=256,
        max_response_headers=32,
        drain_timeout_ms=3000,
    )
    type_of(limits).assert_comptime_asgi_demand[
        _HIGH_CONCURRENCY_TOKIO, _HIGH_CONCURRENCY_HOST
    ]()
    _ = limits^
