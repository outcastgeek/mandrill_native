"""Caller-explicit ASGI host, Tokio runtime, and dedicated Rust segment configs.

ZERO hidden capacity or memory defaults exist anywhere in this module: the consumer
program explicitly specifies every concurrency bound, timeout, and dedicated byte cap.
"""

from effect.core.capture import UnsafeAuditedCapture

comptime ASGI_PROTOCOL_HTTP1 = UInt8(1)
comptime ASGI_PROTOCOL_HTTP2 = UInt8(2)
comptime ASGI_PROTOCOL_HTTP1_AND_HTTP2 = UInt8(3)


@fieldwise_init
struct AsgiTokioConfig(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Caller-explicit Tokio runtime & admission configuration."""

    var worker_threads: UInt32
    var max_blocking_threads: UInt32
    var task_admission_limit: UInt32
    var blocking_admission_limit: UInt32
    var prepared_timers: UInt32
    var install_os_signal_cancel: Bool

    @staticmethod
    def audit_capture():
        pass


@fieldwise_init
struct AsgiHostCapacities(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Caller-explicit connection, body, header, WebSocket, and timeout bounds.
    """

    var max_connections: UInt32
    var max_concurrent_requests: UInt32
    var max_queued_requests: UInt32
    var queue_wait_ms: UInt32
    var body_frames_per_request: UInt32
    var max_body_chunk_bytes: UInt32
    var native_byte_buffers: UInt32
    var native_bytes_per_buffer: UInt32
    var max_response_header_fields: UInt32
    var max_response_header_bytes: UInt32
    var max_ws_connections: UInt32
    var ws_max_message_bytes: UInt32
    var ws_read_buffer_bytes: UInt32
    var ws_write_buffer_bytes: UInt32
    var ws_max_write_buffer_bytes: UInt32
    var ws_max_frame_bytes: UInt32
    var max_scope_extensions: UInt32
    var drain_timeout_ms: UInt32
    var http1_header_timeout_ms: UInt32
    var idle_timeout_ms: UInt32
    var protocols: UInt8
    var enable_websockets: Bool
    var enable_lifespan: Bool

    @staticmethod
    def audit_capture():
        pass


@fieldwise_init
struct AsgiRustSegmentBudget(
    Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Consumer-assigned dedicated Rust segment & 7 physically disjoint sub-partitions.

    Idle capacity in one partition NEVER satisfies allocations in another partition.
    """

    var total_segment_bytes: Int
    var alignment: Int
    var host_meta_bytes: Int
    var tokio_bytes: Int
    var requests_bytes: Int
    var bodies_bytes: Int
    var websocket_bytes: Int
    var bridge_bytes: Int
    var optional_process_bytes: Int

    @staticmethod
    def audit_capture():
        pass

    def sub_partition_sum(self) -> Int:
        return (
            self.host_meta_bytes
            + self.tokio_bytes
            + self.requests_bytes
            + self.bodies_bytes
            + self.websocket_bytes
            + self.bridge_bytes
            + self.optional_process_bytes
        )


@fieldwise_init
struct HostPolicy(Copyable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture):
    """Explicit shutdown drain and uncommitted-defect fallback policy."""

    var drain_timeout_ms: UInt32
    var send_default_500_on_defect: Bool
    var send_default_503_on_refusal: Bool

    @staticmethod
    def audit_capture():
        pass
