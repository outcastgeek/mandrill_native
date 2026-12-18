"""Unified `@mpkgs/mer` extension bitmask, 11+1 percentage budget, policies, metrics, and capacities."""

from effect_tracing import (
    TRACING_SPAN_LEVEL_INFO,
    StaticTracingCapacity,
    TracingCapacity,
)
from effect_otel import (
    LATENCY_UNIT_MILLISECONDS,
    NATIVE_COUNTER_U64,
    NATIVE_HISTOGRAM_U64,
    OTEL_LOG_ROUTING_EFFECT_ONLY,
    OTEL_PROVIDER_PREPARED_EXPORT,
    OTEL_PROVIDER_PREPARED_EXPORT_CONSOLE,
    OTEL_SPAN_LEVEL_INFO,
    OTEL_TEMPORALITY_CUMULATIVE,
    OtelCapacity,
    OtelExportLimits,
    StaticBatchLimits,
    StaticMetricSpec,
    StaticOtelCapacity,
)
from effect_sql import SqlCapacities
from effect_server_identity import IdentityCapacity, StaticGrantPolicy
from effect_server_web import (
    StaticCorsPolicy,
    StaticFiniteOutputPolicy,
    StaticHstsPolicy,
    WebCapacities,
)
from mer import (
    CacheLimits,
    IdentityLimits,
    KB,
    MB,
    MER_EXT_AVAILABILITY,
    MER_EXT_DASHBOARD,
    MER_EXT_IDENTITY,
    MER_EXT_IDENTITY_SQL,
    MER_EXT_LOCALE,
    MER_EXT_MAX_TASKS,
    MER_EXT_OTEL,
    MER_EXT_OUTPUT_CACHE,
    MER_EXT_PROMETHEUS,
    MER_EXT_RATE_LIMIT,
    MER_EXT_SQL,
    MER_EXT_TRACING,
    MER_EXT_WEB_SECURITY,
    MerConfigSpec,
    OtelLimits,
    ServerLimits,
    SqlLimits,
    TracingLimits,
    WebSecurityLimits,
    WsLimits,
)

# Exact 12-extension bitmask activating all 11 `@mpkgs/mer` application segments.
comptime CAFE_MER_EXTENSIONS: UInt32 = (
    MER_EXT_OTEL
    | MER_EXT_TRACING
    | MER_EXT_SQL
    | MER_EXT_IDENTITY
    | MER_EXT_IDENTITY_SQL
    | MER_EXT_WEB_SECURITY
    | MER_EXT_OUTPUT_CACHE
    | MER_EXT_AVAILABILITY
    | MER_EXT_PROMETHEUS
    | MER_EXT_RATE_LIMIT
    | MER_EXT_DASHBOARD
    | MER_EXT_LOCALE
    | MER_EXT_MAX_TASKS
)

comptime DEFAULT_MEMORY_MB: Int = 512
comptime DEFAULT_ROOT_BUDGET_BYTES: Int = DEFAULT_MEMORY_MB * MB

# OS page-size alignment for executable-root `ProgramAllocator` + AWS-LC native allocator callbacks.
comptime PROCESS_ALLOC_ALIGNMENT: Int = 4096

# Consumer-chosen 11+1 percentage split summing to exactly 100 (verified at comptime by `ServerLimits`).
comptime CAFE_SERVER_PCT: Int = 38
comptime CAFE_DRIVER_PCT: Int = 2
comptime CAFE_PAYLOAD_PCT: Int = 4
comptime CAFE_CLEANUP_PCT: Int = 1
comptime CAFE_CONTROL_PCT: Int = 1
comptime CAFE_TRACING_PCT: Int = 2
comptime CAFE_OTEL_PCT: Int = 8
comptime CAFE_SQL_PCT: Int = 9
comptime CAFE_IDENTITY_PCT: Int = 9
comptime CAFE_WEB_PCT: Int = 4
comptime CAFE_CACHE_PCT: Int = 2
comptime CAFE_PROCESS_ALLOC_PCT: Int = 20

# Explicit consumer HTTP/Tokio/Suspense workload limits (zero hidden defaults, zero silent clamps).
comptime CAFE_MAX_CONCURRENCY: Int = 32
comptime CAFE_MAX_CONNECTIONS: Int = 64
comptime CAFE_MAX_RESPONSE_HEADERS: Int = 64
comptime CAFE_MAX_RESPONSE_HEADER_BYTES: Int = 16 * KB
comptime CAFE_MAX_REQUEST_BODY_BYTES: Int = 128 * KB
comptime CAFE_DRAIN_TIMEOUT_MS: Int = 3000
comptime CAFE_IDLE_TIMEOUT_MS: Int = 30000
comptime CAFE_HEADER_TIMEOUT_MS: Int = 5000
comptime CAFE_MAX_QUEUE: Int = 16
comptime CAFE_QUEUE_WAIT_MS: Int = 1000
comptime CAFE_TOKIO_WORKERS: Int = 2
comptime CAFE_DIAG_ENTRIES: Int = 64
comptime CAFE_DIAG_MESSAGES: Int = 64
comptime CAFE_DIAG_BYTES_PER_MESSAGE: Int = 256
comptime CAFE_DIAG_SNAPSHOTS: Int = 2
comptime CAFE_SUSPENSE_BOUNDARIES: Int = 3

# Compile-time validated security, cache, identity, and OTel metric policies.
comptime CAFE_CORS_POLICY = StaticCorsPolicy[False, True, 600]
comptime CAFE_HSTS_POLICY = StaticHstsPolicy[31536000, True, False]
comptime CAFE_OUTPUT_CACHE_POLICY = StaticFiniteOutputPolicy[65536, 32, 120]
comptime CAFE_GRANT_POLICY = StaticGrantPolicy[3600, 600]

comptime METRIC_MENU_RENDERS = StaticMetricSpec[
    "cafe.menu.renders", NATIVE_COUNTER_U64, "{render}"
]
comptime METRIC_PICKUP_COLLECTED = StaticMetricSpec[
    "cafe.pickup.orders.collected", NATIVE_COUNTER_U64, "{order}"
]
comptime METRIC_ORDER_TRANSITIONS = StaticMetricSpec[
    "cafe.orders.transitions", NATIVE_COUNTER_U64, "{transition}"
]
comptime METRIC_REQUEST_LATENCY = StaticMetricSpec[
    "cafe.http.request.duration",
    NATIVE_HISTOGRAM_U64,
    "ms",
    LATENCY_UNIT_MILLISECONDS,
]


def build_ws_limits() -> WsLimits:
    return WsLimits(
        max_connections=16,
        max_message_bytes=65536,
        max_frame_bytes=16384,
        read_buffer_bytes=16384,
        write_buffer_bytes=16384,
        max_write_buffer_bytes=65536,
    )


def build_cache_limits() -> CacheLimits:
    return CacheLimits(max_entries=32, max_entry_bytes=65536)


def build_tracing_capacities() -> TracingCapacity:
    return StaticTracingCapacity[
        64, 128, 8, 512, 32, 16, 256, 2, TRACING_SPAN_LEVEL_INFO
    ]().to_capacity()


def build_otel_capacities() -> OtelCapacity:
    return StaticOtelCapacity[
        spans=64,
        name_bytes=128,
        annotations=8,
        annotation_bytes=512,
        signal_records=64,
        signal_record_bytes=2048,
        event_name_bytes=128,
        signal_attributes=16,
        signal_links=4,
        metric_descriptors=32,
        metric_series_per_descriptor=16,
        metric_drafts=8,
        metric_labels_per_series=8,
        metric_label_bytes_per_series=512,
        propagation_carriers=32,
        propagation_fields=64,
        propagation_values=128,
        propagation_bytes=16384,
        export_batches=16,
        export_bytes_per_batch=16384,
        controls_frames=128,
        diagnostic_entries=32,
        diagnostic_message_bytes=256,
        diagnostic_snapshots=2,
        lifecycle_additional_observers=4,
        shutdown_workers=1,
        shutdown_panic_bytes=256,
        shutdown_worker_stack_bytes=64 * 1024,
        parker_slots=8,
        run_frame_size=4096,
        blocking_queue_capacity=4,
        blocking_workers=1,
        context_slots=16,
    ]().to_capacity()


def build_otel_export_limits(
    otel_console: Bool = True,
) -> OtelExportLimits:
    var mode = (
        OTEL_PROVIDER_PREPARED_EXPORT_CONSOLE if otel_console else OTEL_PROVIDER_PREPARED_EXPORT
    )
    return OtelExportLimits(
        native_access=64,
        traces=StaticBatchLimits[128, 16, 4096, 100]().to_limits(),
        logs=StaticBatchLimits[128, 16, 4096, 100]().to_limits(),
        log_nesting=UInt8(4),
        metric_series_limit=128,
        metrics_per_export=64,
        metric_interval_ms=UInt64(60_000),
        temporality=OTEL_TEMPORALITY_CUMULATIVE,
        log_routing=OTEL_LOG_ROUTING_EFFECT_ONLY,
        shutdown_budget_ms=UInt64(5_000),
        max_export_timeout_ms=UInt64(5_000),
        max_concurrent_exports=2,
        flush_before_shutdown=True,
        provider_mode=mode,
        span_level=OTEL_SPAN_LEVEL_INFO,
        max_events_per_span=UInt32(64),
        max_attributes_per_span=UInt32(64),
        max_links_per_span=UInt32(16),
        max_attributes_per_event=UInt32(32),
        max_attributes_per_link=UInt32(32),
    )


def build_sql_capacities() -> SqlCapacities:
    return SqlCapacities(
        max_connections=UInt32(4),
        sessions=UInt32(8),
        frames_per_session=UInt32(8),
        row_lanes=UInt32(8),
        rows_per_lane=UInt32(64),
        max_columns_per_row=UInt32(16),
        bytes_per_row=UInt32(4096),
        column_name_bytes=UInt32(256),
        column_type_bytes=UInt32(256),
        prepared_statements=UInt32(16),
        statement_sql_bytes=UInt32(2048),
        statement_bindings=UInt32(16),
        statement_binding_bytes=UInt32(2048),
        prepared_batches=UInt32(4),
        statements_per_batch=UInt32(8),
        result_outputs=UInt32(16),
        rows_per_output=UInt32(64),
        cleanup_buffers=UInt32(16),
        cleanup_retained_entries=UInt32(16),
        panic_slots=UInt32(8),
        panic_bytes_per_message=UInt32(512),
        recipe_frames=UInt32(32),
    )


def build_identity_capacities() -> IdentityCapacity:
    return IdentityCapacity(
        workflow_admission=UInt32(16),
        password_workers=UInt32(2),
        password_managers=UInt32(8),
        max_blocking_threads=UInt32(4),
        invocations=UInt32(16),
        security_records_per_invocation=UInt32(4),
        security_record_bytes=UInt32(16384),
        record_operations=UInt32(16),
        record_bytes=UInt32(16384),
        challenge_capacity=UInt32(16),
        scope_payload_bytes=UInt32(4096),
        result_text_bytes=UInt32(4096),
        grants_per_admitted_lane=UInt32(4),
    )


def build_web_capacities() -> WebCapacities:
    return WebCapacities(
        method_override_form_bytes=UInt32(4096),
        method_override_form_fields=UInt32(16),
        prometheus_max_scrapes=UInt32(8),
        prometheus_output_bytes=UInt32(65536),
        prometheus_collector_capacity=UInt32(32),
        prometheus_metric_name_bytes=UInt32(128),
        prometheus_body_frames=UInt32(4),
        prometheus_body_chunk_bytes=UInt32(4096),
        prometheus_host_drain_timeout_ms=UInt32(2000),
        prometheus_panic_message_bytes=UInt32(256),
        max_csp_header_bytes=UInt32(2048),
        max_concurrent_requests=UInt32(32),
        diagnostics_concurrency=UInt32(4),
        sql_probe_concurrency=UInt32(4),
        prometheus_enabled=True,
    )


def verify_cafe_default_limits[
    CfgType: MerConfigSpec, //, cfg: CfgType, E: Movable & Deinitable
]():
    """Verify `ServerLimits` at `DEFAULT_ROOT_BUDGET_BYTES` (512 MiB) at compile time.

    Enforces exact `sum(11+1 pcts) == 100`, 1:1 feature gating for all 12 extensions + WS,
    and all Mojo + live `mandrill_comptime` Rust segment layout floors automatically inside `@mpkgs/mer`.
    """
    var proof_limits = ServerLimits[
        CfgType,
        memory=DEFAULT_ROOT_BUDGET_BYTES,
        server_pct=CAFE_SERVER_PCT,
        driver_pct=CAFE_DRIVER_PCT,
        payload_pct=CAFE_PAYLOAD_PCT,
        cleanup_pct=CAFE_CLEANUP_PCT,
        control_pct=CAFE_CONTROL_PCT,
        tracing_pct=CAFE_TRACING_PCT,
        otel_pct=CAFE_OTEL_PCT,
        sql_pct=CAFE_SQL_PCT,
        identity_pct=CAFE_IDENTITY_PCT,
        web_pct=CAFE_WEB_PCT,
        cache_pct=CAFE_CACHE_PCT,
        process_alloc_pct=CAFE_PROCESS_ALLOC_PCT,
        E=E,
        root_alignment=PROCESS_ALLOC_ALIGNMENT,
    ](
        max_concurrency=CAFE_MAX_CONCURRENCY,
        max_response_headers=CAFE_MAX_RESPONSE_HEADERS,
        drain_timeout_ms=CAFE_DRAIN_TIMEOUT_MS,
        max_connections=CAFE_MAX_CONNECTIONS,
        workers=CAFE_TOKIO_WORKERS,
        max_request_body_bytes=CAFE_MAX_REQUEST_BODY_BYTES,
        max_response_header_bytes=CAFE_MAX_RESPONSE_HEADER_BYTES,
        idle_timeout_ms=CAFE_IDLE_TIMEOUT_MS,
        header_timeout_ms=CAFE_HEADER_TIMEOUT_MS,
        max_queue=CAFE_MAX_QUEUE,
        queue_wait_ms=CAFE_QUEUE_WAIT_MS,
        diag_entries=CAFE_DIAG_ENTRIES,
        diag_messages=CAFE_DIAG_MESSAGES,
        diag_bytes_per_message=CAFE_DIAG_BYTES_PER_MESSAGE,
        diag_snapshots=CAFE_DIAG_SNAPSHOTS,
        ws=build_ws_limits(),
        tracing=TracingLimits.advanced(
            build_tracing_capacities(), recording=True
        ),
        otel=OtelLimits.advanced(
            String("full-stack-cafe"),
            String("full_stack_cafe"),
            build_otel_capacities(),
            build_otel_export_limits(True),
        ),
        sql=SqlLimits.advanced(
            String(":memory:"), build_sql_capacities(), mvcc=True
        ),
        identity=IdentityLimits.advanced(build_identity_capacities()),
        web=WebSecurityLimits.advanced(
            build_web_capacities(),
            metrics_bind=String("127.0.0.1:9091"),
            metrics_path=String("/metrics"),
        ),
        cache=build_cache_limits(),
    )
    _ = proof_limits^


def build_cafe_server_limits[
    CfgType: MerConfigSpec, //, cfg: CfgType, E: Movable & Deinitable
](
    memory_bytes: Int,
    db_path: String,
    metrics_port: Int,
    otel_console: Bool = True,
) -> ServerLimits[
    CfgType,
    server_pct=CAFE_SERVER_PCT,
    driver_pct=CAFE_DRIVER_PCT,
    payload_pct=CAFE_PAYLOAD_PCT,
    cleanup_pct=CAFE_CLEANUP_PCT,
    control_pct=CAFE_CONTROL_PCT,
    tracing_pct=CAFE_TRACING_PCT,
    otel_pct=CAFE_OTEL_PCT,
    sql_pct=CAFE_SQL_PCT,
    identity_pct=CAFE_IDENTITY_PCT,
    web_pct=CAFE_WEB_PCT,
    cache_pct=CAFE_CACHE_PCT,
    process_alloc_pct=CAFE_PROCESS_ALLOC_PCT,
    E=E,
    root_alignment=PROCESS_ALLOC_ALIGNMENT,
]:
    """Build runtime `ServerLimits` across all 11 application + executable-root segments."""
    return ServerLimits[
        CfgType,
        server_pct=CAFE_SERVER_PCT,
        driver_pct=CAFE_DRIVER_PCT,
        payload_pct=CAFE_PAYLOAD_PCT,
        cleanup_pct=CAFE_CLEANUP_PCT,
        control_pct=CAFE_CONTROL_PCT,
        tracing_pct=CAFE_TRACING_PCT,
        otel_pct=CAFE_OTEL_PCT,
        sql_pct=CAFE_SQL_PCT,
        identity_pct=CAFE_IDENTITY_PCT,
        web_pct=CAFE_WEB_PCT,
        cache_pct=CAFE_CACHE_PCT,
        process_alloc_pct=CAFE_PROCESS_ALLOC_PCT,
        E=E,
        root_alignment=PROCESS_ALLOC_ALIGNMENT,
    ](
        memory_bytes=memory_bytes,
        max_concurrency=CAFE_MAX_CONCURRENCY,
        max_response_headers=CAFE_MAX_RESPONSE_HEADERS,
        drain_timeout_ms=CAFE_DRAIN_TIMEOUT_MS,
        max_connections=CAFE_MAX_CONNECTIONS,
        workers=CAFE_TOKIO_WORKERS,
        max_request_body_bytes=CAFE_MAX_REQUEST_BODY_BYTES,
        max_response_header_bytes=CAFE_MAX_RESPONSE_HEADER_BYTES,
        idle_timeout_ms=CAFE_IDLE_TIMEOUT_MS,
        header_timeout_ms=CAFE_HEADER_TIMEOUT_MS,
        max_queue=CAFE_MAX_QUEUE,
        queue_wait_ms=CAFE_QUEUE_WAIT_MS,
        diag_entries=CAFE_DIAG_ENTRIES,
        diag_messages=CAFE_DIAG_MESSAGES,
        diag_bytes_per_message=CAFE_DIAG_BYTES_PER_MESSAGE,
        diag_snapshots=CAFE_DIAG_SNAPSHOTS,
        ws=build_ws_limits(),
        tracing=TracingLimits.advanced(
            build_tracing_capacities(), recording=True
        ),
        otel=OtelLimits.advanced(
            String("full-stack-cafe"),
            String("full_stack_cafe"),
            build_otel_capacities(),
            build_otel_export_limits(otel_console),
        ),
        sql=SqlLimits.advanced(db_path, build_sql_capacities(), mvcc=True),
        identity=IdentityLimits.advanced(build_identity_capacities()),
        web=WebSecurityLimits.advanced(
            build_web_capacities(),
            metrics_bind=String("127.0.0.1:") + String(metrics_port),
            metrics_path=String("/metrics"),
        ),
        cache=build_cache_limits(),
    )
