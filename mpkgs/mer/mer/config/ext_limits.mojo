"""Compact domain-level extension limit configurations with `.advanced(...)` bridge escape hatches.

Defines the 7 feature-gated `*Limits` structs consumed by `ServerLimits[Cfg, ...]` and
`make_server(...)`:
- `WsLimits` (`MerAsgiRustSeg` WebSocket sub-partition)
- `TracingLimits` (`MerTracingSeg` -> `effect_tracing.TracingCapacity`)
- `OtelLimits` (`MerOtelSeg` -> `effect_otel.OtelCapacity` + `effect_otel.OtelExportLimits`)
- `SqlLimits` (`MerSqlSeg` -> `effect_sql.SqlCapacities`)
- `IdentityLimits` (`MerIdentitySeg` -> `effect_server_identity.IdentityCapacity`)
- `WebSecurityLimits` (`MerWebSeg` -> `effect_server_web.WebCapacities`)
- `CacheLimits` (`MerCacheSeg` pure-Mojo cache/rate-limit/availability/locale/dashboard bounds)

Zero magic numbers, zero arbitrary cushions, and zero silent clamps:
- Every compact field is strictly validated and mapped structurally into its underlying
  bridge capacity struct using only consumer inputs, upstream bridge constants, and
  authoritative protocol/specification/OS constants (named and cited below).
- `.advanced(...)` escape hatches accept exact raw bridge structs and validate them
  strictly against the same upstream bridge invariants before returning.
"""

from effect.core.capture import UnsafeAuditedCapture
from effect_tracing import (
    TRACING_MAX_ANNOTATION_PAIRS,
    TRACING_MIN_ANNOTATION_PAIR_BYTES,
    TRACING_MIN_CONTROL_FRAMES,
    TRACING_SPAN_LEVEL_ERROR,
    TRACING_SPAN_LEVEL_TRACE,
    TracingCapacity,
)
from effect_otel import (
    OTEL_ASGI_MIN_CONTROL_FRAMES,
    OTEL_LOG_ROUTING_EFFECT_ONLY,
    OTEL_MIN_CONTROL_FRAMES,
    OTEL_PROVIDER_PREPARED_EXPORT,
    OTEL_PROVIDER_PREPARED_EXPORT_CONSOLE,
    OTEL_SPAN_LEVEL_INFO,
    OTEL_TEMPORALITY_CUMULATIVE,
    OtelBatchLimits,
    OtelCapacity,
    OtelExportLimits,
)
from effect_sql import SqlCapacities
from effect_server_identity import (
    IDENTITY_SCOPE_HEADER_BYTES,
    IdentityCapacity,
)
from effect_server_web import WebCapacities
from .budget import MerBudgetError


# ---------------------------------------------------------------------------
# Authoritative Protocol, Specification, ABI, and Bridge Structural Constants
# ---------------------------------------------------------------------------

# Exact architectural maximum of an unsigned 32-bit C-ABI capacity (`2^32 - 1`).
comptime _MAX_U32_INT: Int = (Int(1) << 32) - 1

# Exact OpenTelemetry 0.32 specification maximum instrument/metric name byte length
# (mirrors `mpkgs/effect_otel/rust/src/lib.rs::MAX_METRIC_NAME_BYTES`).
comptime _OTEL_SPEC_MAX_INSTRUMENT_NAME_BYTES: Int = 255

# Exact OpenTelemetry SDK specification span/event/link attribute & event limits
# (`OTEL_SPAN_EVENT_COUNT_LIMIT`, `OTEL_SPAN_ATTRIBUTE_COUNT_LIMIT`,
# `OTEL_SPAN_LINK_COUNT_LIMIT`, `OTEL_EVENT_ATTRIBUTE_COUNT_LIMIT`,
# `OTEL_LINK_ATTRIBUTE_COUNT_LIMIT`).
comptime _OTEL_SPEC_SPAN_LIMIT: UInt32 = UInt32(128)

# Exact OpenTelemetry SDK specification schedule/export/shutdown intervals (milliseconds):
# `OTEL_BSP_SCHEDULE_DELAY = 5000`, `OTEL_BLRP_SCHEDULE_DELAY = 1000`,
# `OTEL_METRIC_EXPORT_INTERVAL = 60000`, `OTEL_BSP_EXPORT_TIMEOUT = 30000`.
comptime _OTEL_SPEC_BSP_SCHEDULE_DELAY_MS: UInt64 = UInt64(5_000)
comptime _OTEL_SPEC_BLRP_SCHEDULE_DELAY_MS: UInt64 = UInt64(1_000)
comptime _OTEL_SPEC_METRIC_EXPORT_INTERVAL_MS: UInt64 = UInt64(60_000)
comptime _OTEL_SPEC_EXPORT_TIMEOUT_MS: UInt64 = UInt64(30_000)

# Exact W3C Trace Context + Baggage propagation header count (`traceparent`,
# `tracestate`, `baggage`).
comptime _W3C_PROPAGATION_FIELDS: Int = 3

# Exact HTTP span attributes emitted by `OtelAsgiHook::make_metadata_callback`
# (`http.request.method`, `url.path`; `mpkgs/effect_otel/rust/src/asgi.rs`).
comptime _OTEL_ASGI_SPAN_ATTRIBUTES: Int = 2

# Exact transient control frames required per concurrent ASGI request by `OtelAsgiHook`
# (`OTEL_ASGI_MIN_CONTROL_FRAMES (13) - OTEL_MIN_CONTROL_FRAMES (5) == 8`).
comptime _OTEL_ASGI_TRANSIENT_CONTROL_FRAMES_PER_SPAN: Int = (
    OTEL_ASGI_MIN_CONTROL_FRAMES - OTEL_MIN_CONTROL_FRAMES
)

# RFC 9113 §6.5.2 HTTP/2 HPACK default header table size & POSIX architectural 4 KiB
# page floor (`4096` bytes). Also satisfies `effect_otel_bridge::demand::min_run_frame_bytes()`
# across supported targets without requiring an FFI probe inside pure `to_capacity()`.
comptime _RFC9113_HEADER_TABLE_AND_PAGE_BYTES: Int = 4096

# Cross-platform OS thread-stack allocation granularity (`64 KiB` = Windows virtual
# allocation granularity and safe POSIX `PTHREAD_STACK_MIN` multiple for OTel worker threads).
comptime _OS_WORKER_STACK_GRANULARITY_BYTES: Int = 64 * 1024

# Exact SI base time unit (1 second = 1000 milliseconds) used as compact loopback
# Prometheus host drain timeout.
comptime _SI_ONE_SECOND_MS: UInt32 = UInt32(1_000)


# ---------------------------------------------------------------------------
# Internal Strict Checked Narrowing & Bridge Validation Helpers
# ---------------------------------------------------------------------------


def _check_positive_u32(
    value: Int,
    detail: StaticString,
    segment_name: StaticString,
) raises MerBudgetError -> UInt32:
    if value <= 0 or value > _MAX_U32_INT:
        raise MerBudgetError.invalid_layout(detail, segment_name)
    return UInt32(value)


def _check_non_negative_u32(
    value: Int,
    detail: StaticString,
    segment_name: StaticString,
) raises MerBudgetError -> UInt32:
    if value < 0 or value > _MAX_U32_INT:
        raise MerBudgetError.invalid_layout(detail, segment_name)
    return UInt32(value)


def _validate_identity_capacity_fields(
    c: IdentityCapacity,
) raises MerBudgetError:
    """Validate `IdentityCapacity` matching `effect_server_identity` Mojo & Rust validators.
    """
    if (
        c.workflow_admission == UInt32(0)
        or c.password_workers == UInt32(0)
        or c.password_managers == UInt32(0)
        or c.invocations == UInt32(0)
        or c.security_records_per_invocation == UInt32(0)
        or c.security_record_bytes == UInt32(0)
        or c.record_operations == UInt32(0)
        or c.record_bytes == UInt32(0)
        or c.challenge_capacity == UInt32(0)
        or c.result_text_bytes == UInt32(0)
        or c.grants_per_admitted_lane == UInt32(0)
    ):
        raise MerBudgetError.invalid_layout(
            StaticString(
                "IdentityCapacity requires strictly positive counts and byte"
                " ceilings"
            ),
            StaticString("MerIdentitySeg"),
        )
    if c.scope_payload_bytes < UInt32(IDENTITY_SCOPE_HEADER_BYTES):
        raise MerBudgetError.invalid_layout(
            StaticString(
                "IdentityCapacity scope_payload_bytes must be >="
                " IDENTITY_SCOPE_HEADER_BYTES (32)"
            ),
            StaticString("MerIdentitySeg"),
        )
    if (
        c.max_blocking_threads > UInt32(0)
        and c.password_workers > c.max_blocking_threads
    ):
        raise MerBudgetError.invalid_layout(
            StaticString(
                "IdentityCapacity password_workers must be <="
                " max_blocking_threads"
            ),
            StaticString("MerIdentitySeg"),
        )


def _validate_web_capacities_fields(
    c: WebCapacities,
    metrics_path: String,
) raises MerBudgetError:
    """Validate `WebCapacities` matching `effect_server_web` Rust `compute_web_demand`.
    """
    if c.method_override_form_bytes > UInt32(
        0
    ) and c.method_override_form_fields == UInt32(0):
        raise MerBudgetError.invalid_layout(
            StaticString(
                "WebCapacities method_override_form_fields must be > 0 when"
                " method_override_form_bytes > 0"
            ),
            StaticString("MerWebSeg"),
        )
    if c.max_csp_header_bytes > UInt32(
        0
    ) and c.max_concurrent_requests == UInt32(0):
        raise MerBudgetError.invalid_layout(
            StaticString(
                "WebCapacities max_concurrent_requests must be > 0 when"
                " max_csp_header_bytes > 0"
            ),
            StaticString("MerWebSeg"),
        )
    if c.auth_max_in_flight == UInt32(0) and c.auth_queue_limit > UInt32(0):
        raise MerBudgetError.invalid_layout(
            StaticString(
                "WebCapacities auth_queue_limit must be 0 when"
                " auth_max_in_flight == 0"
            ),
            StaticString("MerWebSeg"),
        )
    if c.prometheus_enabled:
        var path_bytes = metrics_path.as_bytes()
        if len(path_bytes) == 0 or path_bytes[0] != UInt8(ord("/")):
            raise MerBudgetError.invalid_layout(
                StaticString(
                    "WebSecurityLimits metrics_path must start with '/' when"
                    " prometheus_enabled is True"
                ),
                StaticString("MerWebSeg"),
            )
        if (
            c.prometheus_max_scrapes == UInt32(0)
            or c.prometheus_output_bytes == UInt32(0)
            or c.prometheus_collector_capacity == UInt32(0)
            or c.prometheus_metric_name_bytes == UInt32(0)
            or c.prometheus_body_frames == UInt32(0)
            or c.prometheus_body_chunk_bytes == UInt32(0)
            or c.prometheus_host_drain_timeout_ms == UInt32(0)
            or c.prometheus_panic_message_bytes == UInt32(0)
        ):
            raise MerBudgetError.invalid_layout(
                StaticString(
                    "WebCapacities requires all Prometheus bounds > 0 when"
                    " prometheus_enabled is True"
                ),
                StaticString("MerWebSeg"),
            )


# ---------------------------------------------------------------------------
# 1. `WsLimits` — WebSocket Framing & Concurrency Bounds (`MerAsgiRustSeg`)
# ---------------------------------------------------------------------------


struct WsLimits(
    Copyable, Equatable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Domain-level WebSocket concurrency and framing limits for `ServerLimits`.

    Optional framing/buffer fields set to `0` derive structurally:
    - `max_frame_bytes == 0` -> `max_message_bytes`
    - `read_buffer_bytes == 0` -> `effective_frame_bytes()`
    - `write_buffer_bytes == 0` -> `effective_frame_bytes()`
    - `max_write_buffer_bytes == 0` -> `2 * effective_write_buffer_bytes()`
      (exact structural requirement `ws_max_write_buffer_bytes > ws_write_buffer_bytes`)
    """

    var max_connections: Int
    var max_message_bytes: Int
    var max_frame_bytes: Int
    var read_buffer_bytes: Int
    var write_buffer_bytes: Int
    var max_write_buffer_bytes: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        max_connections: Int,
        max_message_bytes: Int,
        max_frame_bytes: Int = 0,
        read_buffer_bytes: Int = 0,
        write_buffer_bytes: Int = 0,
        max_write_buffer_bytes: Int = 0,
    ):
        self.max_connections = max_connections
        self.max_message_bytes = max_message_bytes
        self.max_frame_bytes = max_frame_bytes
        self.read_buffer_bytes = read_buffer_bytes
        self.write_buffer_bytes = write_buffer_bytes
        self.max_write_buffer_bytes = max_write_buffer_bytes

    def effective_frame_bytes(self) -> Int:
        if self.max_frame_bytes == 0:
            return self.max_message_bytes
        return self.max_frame_bytes

    def effective_read_buffer_bytes(self) -> Int:
        if self.read_buffer_bytes == 0:
            return self.effective_frame_bytes()
        return self.read_buffer_bytes

    def effective_write_buffer_bytes(self) -> Int:
        if self.write_buffer_bytes == 0:
            return self.effective_frame_bytes()
        return self.write_buffer_bytes

    def effective_max_write_buffer_bytes(self) -> Int:
        if self.max_write_buffer_bytes == 0:
            return 2 * self.effective_write_buffer_bytes()
        return self.max_write_buffer_bytes

    def validate(self) raises MerBudgetError:
        """Strictly validate WebSocket limits matching `asgi_server::demand::validate_host_capacities`.
        """
        _ = _check_positive_u32(
            self.max_connections,
            StaticString("WsLimits max_connections must be in 1..=UInt32.max"),
            StaticString("MerAsgiRustSeg"),
        )
        _ = _check_positive_u32(
            self.max_message_bytes,
            StaticString(
                "WsLimits max_message_bytes must be in 1..=UInt32.max"
            ),
            StaticString("MerAsgiRustSeg"),
        )
        _ = _check_non_negative_u32(
            self.max_frame_bytes,
            StaticString("WsLimits max_frame_bytes must be in 0..=UInt32.max"),
            StaticString("MerAsgiRustSeg"),
        )
        _ = _check_non_negative_u32(
            self.read_buffer_bytes,
            StaticString(
                "WsLimits read_buffer_bytes must be in 0..=UInt32.max"
            ),
            StaticString("MerAsgiRustSeg"),
        )
        _ = _check_non_negative_u32(
            self.write_buffer_bytes,
            StaticString(
                "WsLimits write_buffer_bytes must be in 0..=UInt32.max"
            ),
            StaticString("MerAsgiRustSeg"),
        )
        _ = _check_non_negative_u32(
            self.max_write_buffer_bytes,
            StaticString(
                "WsLimits max_write_buffer_bytes must be in 0..=UInt32.max"
            ),
            StaticString("MerAsgiRustSeg"),
        )

        var eff_frame = self.effective_frame_bytes()
        var eff_read = self.effective_read_buffer_bytes()
        var eff_write = self.effective_write_buffer_bytes()
        _ = _check_positive_u32(
            eff_frame,
            StaticString(
                "WsLimits effective max_frame_bytes must be in 1..=UInt32.max"
            ),
            StaticString("MerAsgiRustSeg"),
        )
        _ = _check_positive_u32(
            eff_read,
            StaticString(
                "WsLimits effective read_buffer_bytes must be in 1..=UInt32.max"
            ),
            StaticString("MerAsgiRustSeg"),
        )
        _ = _check_positive_u32(
            eff_write,
            StaticString(
                "WsLimits effective write_buffer_bytes must be in"
                " 1..=UInt32.max"
            ),
            StaticString("MerAsgiRustSeg"),
        )
        if self.max_write_buffer_bytes == 0 and eff_write > _MAX_U32_INT // 2:
            raise MerBudgetError.invalid_layout(
                StaticString(
                    "WsLimits derived 2 * write_buffer_bytes exceeds UInt32.max"
                ),
                StaticString("MerAsgiRustSeg"),
            )
        var eff_max_write = self.effective_max_write_buffer_bytes()
        if eff_max_write <= eff_write or eff_max_write > _MAX_U32_INT:
            raise MerBudgetError.invalid_layout(
                StaticString(
                    "WsLimits max_write_buffer_bytes must be strictly >"
                    " write_buffer_bytes and <= UInt32.max"
                ),
                StaticString("MerAsgiRustSeg"),
            )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.max_connections == other.max_connections
            and self.max_message_bytes == other.max_message_bytes
            and self.max_frame_bytes == other.max_frame_bytes
            and self.read_buffer_bytes == other.read_buffer_bytes
            and self.write_buffer_bytes == other.write_buffer_bytes
            and self.max_write_buffer_bytes == other.max_write_buffer_bytes
        )


# ---------------------------------------------------------------------------
# 2. `TracingLimits` — Regional Tracing Bounds (`MerTracingSeg`)
# ---------------------------------------------------------------------------


struct TracingLimits(Copyable, Movable, UnsafeAuditedCapture):
    """Domain-level tracing limits mapping cleanly to `effect_tracing.TracingCapacity`.
    """

    var max_spans: Int
    var max_name_bytes: Int
    var max_annotations: Int
    var max_annotation_bytes: Int
    var span_level: UInt8
    var recording: Bool
    var raw_capacity: Optional[TracingCapacity]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        max_spans: Int,
        max_name_bytes: Int,
        max_annotations: Int,
        max_annotation_bytes: Int,
        span_level: UInt8,
        recording: Bool = False,
        raw_capacity: Optional[TracingCapacity] = None,
    ):
        self.max_spans = max_spans
        self.max_name_bytes = max_name_bytes
        self.max_annotations = max_annotations
        self.max_annotation_bytes = max_annotation_bytes
        self.span_level = span_level
        self.recording = recording
        var cap_copy: Optional[TracingCapacity] = None
        if case .some(ref raw) = raw_capacity:
            cap_copy = raw.copy()
        self.raw_capacity = cap_copy^

    def __init__(out self, *, copy: Self):
        self.max_spans = copy.max_spans
        self.max_name_bytes = copy.max_name_bytes
        self.max_annotations = copy.max_annotations
        self.max_annotation_bytes = copy.max_annotation_bytes
        self.span_level = copy.span_level
        self.recording = copy.recording
        var cap_copy: Optional[TracingCapacity] = None
        if case .some(ref raw) = copy.raw_capacity:
            cap_copy = raw.copy()
        self.raw_capacity = cap_copy^

    @staticmethod
    def advanced(capacity: TracingCapacity, recording: Bool = False) -> Self:
        """Supply an explicit low-level `effect_tracing.TracingCapacity` directly.
        """
        return Self(
            max_spans=capacity.spans,
            max_name_bytes=capacity.name_bytes,
            max_annotations=capacity.annotations,
            max_annotation_bytes=capacity.annotation_bytes,
            span_level=capacity.span_level,
            recording=recording,
            raw_capacity=Optional(capacity),
        )

    def validate(self) raises MerBudgetError:
        """Strictly validate compact or advanced tracing configuration (zero clamps).
        """
        _ = self.to_capacity()

    def to_capacity(self) raises MerBudgetError -> TracingCapacity:
        """Validate and derive exact `effect_tracing.TracingCapacity`."""
        if case .some(ref raw) = self.raw_capacity:
            try:
                raw.validate()
            except:
                raise MerBudgetError.invalid_layout(
                    StaticString(
                        "TracingLimits raw_capacity failed validation"
                    ),
                    StaticString("MerTracingSeg"),
                )
            return raw.copy()

        if (
            self.span_level < TRACING_SPAN_LEVEL_TRACE
            or self.span_level > TRACING_SPAN_LEVEL_ERROR
        ):
            raise MerBudgetError.invalid_layout(
                StaticString(
                    "TracingLimits span_level must be in"
                    " TRACING_SPAN_LEVEL_TRACE..=TRACING_SPAN_LEVEL_ERROR"
                ),
                StaticString("MerTracingSeg"),
            )
        if self.max_spans <= 0:
            raise MerBudgetError.invalid_layout(
                StaticString("TracingLimits max_spans must be > 0"),
                StaticString("MerTracingSeg"),
            )
        if self.max_name_bytes <= 0:
            raise MerBudgetError.invalid_layout(
                StaticString("TracingLimits max_name_bytes must be > 0"),
                StaticString("MerTracingSeg"),
            )
        if (
            self.max_annotations < 0
            or self.max_annotations > TRACING_MAX_ANNOTATION_PAIRS
        ):
            raise MerBudgetError.invalid_layout(
                StaticString(
                    "TracingLimits max_annotations must be in"
                    " 0..=TRACING_MAX_ANNOTATION_PAIRS"
                ),
                StaticString("MerTracingSeg"),
            )
        if self.max_annotation_bytes < 0:
            raise MerBudgetError.invalid_layout(
                StaticString("TracingLimits max_annotation_bytes must be >= 0"),
                StaticString("MerTracingSeg"),
            )
        if (
            self.max_annotations > 0
            and self.max_annotation_bytes < TRACING_MIN_ANNOTATION_PAIR_BYTES
        ):
            raise MerBudgetError.invalid_layout(
                StaticString(
                    "TracingLimits max_annotation_bytes must be >="
                    " TRACING_MIN_ANNOTATION_PAIR_BYTES when max_annotations"
                    " > 0"
                ),
                StaticString("MerTracingSeg"),
            )

        var cap = TracingCapacity(
            spans=self.max_spans,
            name_bytes=self.max_name_bytes,
            annotations=self.max_annotations,
            annotation_bytes=self.max_annotation_bytes,
            controls_frames=TRACING_MIN_CONTROL_FRAMES,
            diagnostic_entries=1,
            diagnostic_message_bytes=self.max_name_bytes,
            diagnostic_snapshots=1,
            span_level=self.span_level,
        )
        try:
            cap.validate()
        except:
            raise MerBudgetError.invalid_layout(
                StaticString(
                    "TracingLimits derived TracingCapacity failed validation"
                ),
                StaticString("MerTracingSeg"),
            )
        return cap


# ---------------------------------------------------------------------------
# 3. `OtelLimits` — OpenTelemetry Capacity & Export Bounds (`MerOtelSeg`)
# ---------------------------------------------------------------------------


struct OtelLimits(Copyable, Movable, UnsafeAuditedCapture):
    """Domain-level OpenTelemetry limits mapping cleanly to `OtelCapacity` and `OtelExportLimits`.
    """

    var service_name: String
    var scope_name: String
    var console: Bool
    var max_spans: Int
    var max_metrics: Int
    var export_batches: Int
    var export_bytes_per_batch: Int
    var raw_capacity: Optional[OtelCapacity]
    var raw_export_limits: Optional[OtelExportLimits]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        service_name: String,
        scope_name: String,
        console: Bool = True,
        max_spans: Int = 0,
        max_metrics: Int = 0,
        export_batches: Int = 0,
        export_bytes_per_batch: Int = 0,
        raw_capacity: Optional[OtelCapacity] = None,
        raw_export_limits: Optional[OtelExportLimits] = None,
    ):
        self.service_name = service_name.copy()
        self.scope_name = scope_name.copy()
        self.console = console
        self.max_spans = max_spans
        self.max_metrics = max_metrics
        self.export_batches = export_batches
        self.export_bytes_per_batch = export_bytes_per_batch
        var cap_copy: Optional[OtelCapacity] = None
        if case .some(ref raw_cap) = raw_capacity:
            cap_copy = raw_cap.copy()
        self.raw_capacity = cap_copy^
        var lim_copy: Optional[OtelExportLimits] = None
        if case .some(ref raw_lim) = raw_export_limits:
            lim_copy = raw_lim.copy()
        self.raw_export_limits = lim_copy^

    def __init__(out self, *, copy: Self):
        self.service_name = copy.service_name.copy()
        self.scope_name = copy.scope_name.copy()
        self.console = copy.console
        self.max_spans = copy.max_spans
        self.max_metrics = copy.max_metrics
        self.export_batches = copy.export_batches
        self.export_bytes_per_batch = copy.export_bytes_per_batch
        var cap_copy: Optional[OtelCapacity] = None
        if case .some(ref raw_cap) = copy.raw_capacity:
            cap_copy = raw_cap.copy()
        self.raw_capacity = cap_copy^
        var lim_copy: Optional[OtelExportLimits] = None
        if case .some(ref raw_lim) = copy.raw_export_limits:
            lim_copy = raw_lim.copy()
        self.raw_export_limits = lim_copy^

    @staticmethod
    def advanced(
        service_name: String,
        scope_name: String,
        capacity: OtelCapacity,
        export_limits: OtelExportLimits,
    ) -> Self:
        """Supply explicit low-level `OtelCapacity` and `OtelExportLimits` directly.
        """
        return Self(
            service_name=service_name,
            scope_name=scope_name,
            console=(
                export_limits.provider_mode
                == OTEL_PROVIDER_PREPARED_EXPORT_CONSOLE
            ),
            max_spans=capacity.spans,
            max_metrics=capacity.metric_descriptors,
            export_batches=capacity.export_batches,
            export_bytes_per_batch=capacity.export_bytes_per_batch,
            raw_capacity=Optional(capacity),
            raw_export_limits=Optional(export_limits),
        )

    def _validate_identity_strings(self) raises MerBudgetError:
        if len(self.service_name.as_bytes()) == 0:
            raise MerBudgetError.invalid_layout(
                StaticString("OtelLimits service_name must be non-empty"),
                StaticString("MerOtelSeg"),
            )
        if len(self.scope_name.as_bytes()) == 0:
            raise MerBudgetError.invalid_layout(
                StaticString("OtelLimits scope_name must be non-empty"),
                StaticString("MerOtelSeg"),
            )

    def _validate_compact_fields(self) raises MerBudgetError:
        if self.max_spans <= 0:
            raise MerBudgetError.invalid_layout(
                StaticString("OtelLimits max_spans must be > 0"),
                StaticString("MerOtelSeg"),
            )
        if self.max_metrics <= 0:
            raise MerBudgetError.invalid_layout(
                StaticString("OtelLimits max_metrics must be > 0"),
                StaticString("MerOtelSeg"),
            )
        if self.export_batches <= 0:
            raise MerBudgetError.invalid_layout(
                StaticString("OtelLimits export_batches must be > 0"),
                StaticString("MerOtelSeg"),
            )
        if self.export_bytes_per_batch <= 0:
            raise MerBudgetError.invalid_layout(
                StaticString("OtelLimits export_bytes_per_batch must be > 0"),
                StaticString("MerOtelSeg"),
            )

    def validate(self) raises MerBudgetError:
        """Strictly validate both `OtelCapacity` and `OtelExportLimits` (zero clamps).
        """
        _ = self.to_capacity()
        _ = self.to_export_limits()

    def to_capacity(self) raises MerBudgetError -> OtelCapacity:
        """Validate and derive exact `effect_otel.OtelCapacity`."""
        self._validate_identity_strings()
        if case .some(ref raw) = self.raw_capacity:
            try:
                raw.validate()
            except:
                raise MerBudgetError.invalid_layout(
                    StaticString("OtelLimits raw_capacity failed validation"),
                    StaticString("MerOtelSeg"),
                )
            return raw.copy()

        self._validate_compact_fields()
        if (
            self.max_spans
            > (Int.max - OTEL_MIN_CONTROL_FRAMES)
            // _OTEL_ASGI_TRANSIENT_CONTROL_FRAMES_PER_SPAN
        ):
            raise MerBudgetError.invalid_layout(
                StaticString("OtelLimits max_spans overflows controls_frames"),
                StaticString("MerOtelSeg"),
            )
        var controls_frames = (
            OTEL_MIN_CONTROL_FRAMES
            + _OTEL_ASGI_TRANSIENT_CONTROL_FRAMES_PER_SPAN * self.max_spans
        )
        var cap = OtelCapacity(
            spans=self.max_spans,
            name_bytes=_OTEL_SPEC_MAX_INSTRUMENT_NAME_BYTES,
            annotations=0,
            annotation_bytes=0,
            signal_records=self.max_spans,
            signal_record_bytes=self.export_bytes_per_batch,
            event_name_bytes=_OTEL_SPEC_MAX_INSTRUMENT_NAME_BYTES,
            signal_attributes=_OTEL_ASGI_SPAN_ATTRIBUTES,
            signal_links=0,
            metric_descriptors=self.max_metrics,
            metric_series_per_descriptor=1,
            metric_drafts=1,
            metric_labels_per_series=1,
            metric_label_bytes_per_series=_OTEL_SPEC_MAX_INSTRUMENT_NAME_BYTES,
            propagation_carriers=self.max_spans,
            propagation_fields=_W3C_PROPAGATION_FIELDS,
            propagation_values=_W3C_PROPAGATION_FIELDS,
            propagation_bytes=_RFC9113_HEADER_TABLE_AND_PAGE_BYTES,
            export_batches=self.export_batches,
            export_bytes_per_batch=self.export_bytes_per_batch,
            controls_frames=controls_frames,
            diagnostic_entries=1,
            diagnostic_message_bytes=_OTEL_SPEC_MAX_INSTRUMENT_NAME_BYTES,
            diagnostic_snapshots=1,
            lifecycle_additional_observers=0,
            shutdown_workers=1,
            shutdown_panic_bytes=_OTEL_SPEC_MAX_INSTRUMENT_NAME_BYTES,
            shutdown_worker_stack_bytes=_OS_WORKER_STACK_GRANULARITY_BYTES,
            parker_slots=1,
            run_frame_size=_RFC9113_HEADER_TABLE_AND_PAGE_BYTES,
            blocking_queue_capacity=1,
            blocking_workers=1,
            context_slots=self.max_spans,
        )
        try:
            cap.validate()
        except:
            raise MerBudgetError.invalid_layout(
                StaticString(
                    "OtelLimits derived OtelCapacity failed validation"
                ),
                StaticString("MerOtelSeg"),
            )
        return cap

    def to_export_limits(self) raises MerBudgetError -> OtelExportLimits:
        """Validate and derive exact `effect_otel.OtelExportLimits`."""
        self._validate_identity_strings()
        if case .some(ref raw) = self.raw_export_limits:
            try:
                raw.validate()
            except:
                raise MerBudgetError.invalid_layout(
                    StaticString(
                        "OtelLimits raw_export_limits failed validation"
                    ),
                    StaticString("MerOtelSeg"),
                )
            return raw.copy()

        self._validate_compact_fields()
        if self.export_batches > Int.max // self.max_spans:
            raise MerBudgetError.invalid_layout(
                StaticString(
                    "OtelLimits export_batches * max_spans overflows Int"
                ),
                StaticString("MerOtelSeg"),
            )
        var batch_queue = self.export_batches * self.max_spans
        var mode = (
            OTEL_PROVIDER_PREPARED_EXPORT_CONSOLE if self.console else OTEL_PROVIDER_PREPARED_EXPORT
        )
        var limits = OtelExportLimits(
            native_access=self.max_spans,
            traces=OtelBatchLimits(
                queue=batch_queue,
                batch=self.max_spans,
                record_bytes=self.export_bytes_per_batch,
                interval_ms=_OTEL_SPEC_BSP_SCHEDULE_DELAY_MS,
            ),
            logs=OtelBatchLimits(
                queue=batch_queue,
                batch=self.max_spans,
                record_bytes=self.export_bytes_per_batch,
                interval_ms=_OTEL_SPEC_BLRP_SCHEDULE_DELAY_MS,
            ),
            log_nesting=UInt8(1),
            metric_series_limit=self.max_metrics,
            metrics_per_export=self.max_metrics,
            metric_interval_ms=_OTEL_SPEC_METRIC_EXPORT_INTERVAL_MS,
            temporality=OTEL_TEMPORALITY_CUMULATIVE,
            log_routing=OTEL_LOG_ROUTING_EFFECT_ONLY,
            shutdown_budget_ms=_OTEL_SPEC_EXPORT_TIMEOUT_MS,
            max_export_timeout_ms=_OTEL_SPEC_EXPORT_TIMEOUT_MS,
            max_concurrent_exports=1,
            flush_before_shutdown=True,
            provider_mode=mode,
            span_level=OTEL_SPAN_LEVEL_INFO,
            max_events_per_span=_OTEL_SPEC_SPAN_LIMIT,
            max_attributes_per_span=_OTEL_SPEC_SPAN_LIMIT,
            max_links_per_span=_OTEL_SPEC_SPAN_LIMIT,
            max_attributes_per_event=_OTEL_SPEC_SPAN_LIMIT,
            max_attributes_per_link=_OTEL_SPEC_SPAN_LIMIT,
        )
        try:
            limits.validate()
        except:
            raise MerBudgetError.invalid_layout(
                StaticString(
                    "OtelLimits derived OtelExportLimits failed validation"
                ),
                StaticString("MerOtelSeg"),
            )
        return limits


# ---------------------------------------------------------------------------
# 4. `SqlLimits` — Regional SQL Bounds (`MerSqlSeg`)
# ---------------------------------------------------------------------------


struct SqlLimits(Copyable, Movable, UnsafeAuditedCapture):
    """Domain-level Turso SQL database path, MVCC mode, and pool limits mapping cleanly to `effect_sql.SqlCapacities`.
    """

    var db_path: String
    var max_connections: Int
    var max_sessions: Int
    var max_rows_per_query: Int
    var max_row_bytes: Int
    var max_prepared_statements: Int
    var max_columns_per_row: Int
    var max_params_per_statement: Int
    var mvcc: Bool
    var raw_capacities: Optional[SqlCapacities]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        db_path: String,
        max_connections: Int = 0,
        max_sessions: Int = 0,
        max_rows_per_query: Int = 0,
        max_row_bytes: Int = 0,
        max_prepared_statements: Int = 0,
        max_columns_per_row: Int = 1,
        max_params_per_statement: Int = 1,
        mvcc: Bool = False,
        raw_capacities: Optional[SqlCapacities] = None,
    ):
        self.db_path = db_path.copy()
        self.max_connections = max_connections
        self.max_sessions = max_sessions
        self.max_rows_per_query = max_rows_per_query
        self.max_row_bytes = max_row_bytes
        self.max_prepared_statements = max_prepared_statements
        self.max_columns_per_row = max_columns_per_row
        self.max_params_per_statement = max_params_per_statement
        self.mvcc = mvcc
        var cap_copy: Optional[SqlCapacities] = None
        if case .some(ref raw) = raw_capacities:
            cap_copy = raw.copy()
        self.raw_capacities = cap_copy^

    def __init__(out self, *, copy: Self):
        self.db_path = copy.db_path.copy()
        self.max_connections = copy.max_connections
        self.max_sessions = copy.max_sessions
        self.max_rows_per_query = copy.max_rows_per_query
        self.max_row_bytes = copy.max_row_bytes
        self.max_prepared_statements = copy.max_prepared_statements
        self.max_columns_per_row = copy.max_columns_per_row
        self.max_params_per_statement = copy.max_params_per_statement
        self.mvcc = copy.mvcc
        var cap_copy: Optional[SqlCapacities] = None
        if case .some(ref raw) = copy.raw_capacities:
            cap_copy = raw.copy()
        self.raw_capacities = cap_copy^

    @staticmethod
    def advanced(
        db_path: String,
        capacities: SqlCapacities,
        mvcc: Bool = False,
    ) -> Self:
        """Supply an explicit low-level `effect_sql.SqlCapacities` directly."""
        return Self(
            db_path=db_path,
            max_connections=Int(capacities.max_connections),
            max_sessions=Int(capacities.sessions),
            max_rows_per_query=Int(capacities.rows_per_lane),
            max_row_bytes=Int(capacities.bytes_per_row),
            max_prepared_statements=Int(capacities.prepared_statements),
            max_columns_per_row=Int(capacities.max_columns_per_row),
            max_params_per_statement=Int(capacities.statement_bindings),
            mvcc=mvcc,
            raw_capacities=Optional(capacities),
        )

    def validate(self) raises MerBudgetError:
        """Strictly validate database path and SQL capacities (zero clamps)."""
        _ = self.to_capacities()

    def to_capacities(self) raises MerBudgetError -> SqlCapacities:
        """Validate and derive exact `effect_sql.SqlCapacities`."""
        if len(self.db_path.as_bytes()) == 0:
            raise MerBudgetError.invalid_layout(
                StaticString("SqlLimits db_path must be non-empty"),
                StaticString("MerSqlSeg"),
            )
        if case .some(ref raw) = self.raw_capacities:
            try:
                raw.validate()
            except:
                raise MerBudgetError.invalid_layout(
                    StaticString("SqlLimits raw_capacities failed validation"),
                    StaticString("MerSqlSeg"),
                )
            return raw.copy()

        var conns = _check_positive_u32(
            self.max_connections,
            StaticString("SqlLimits max_connections must be in 1..=UInt32.max"),
            StaticString("MerSqlSeg"),
        )
        var sess = _check_positive_u32(
            self.max_sessions,
            StaticString("SqlLimits max_sessions must be in 1..=UInt32.max"),
            StaticString("MerSqlSeg"),
        )
        var rows = _check_positive_u32(
            self.max_rows_per_query,
            StaticString(
                "SqlLimits max_rows_per_query must be in 1..=UInt32.max"
            ),
            StaticString("MerSqlSeg"),
        )
        var row_bytes = _check_positive_u32(
            self.max_row_bytes,
            StaticString("SqlLimits max_row_bytes must be in 1..=UInt32.max"),
            StaticString("MerSqlSeg"),
        )
        var stmts = _check_positive_u32(
            self.max_prepared_statements,
            StaticString(
                "SqlLimits max_prepared_statements must be in 1..=UInt32.max"
            ),
            StaticString("MerSqlSeg"),
        )
        var max_cols = _check_positive_u32(
            self.max_columns_per_row,
            StaticString(
                "SqlLimits max_columns_per_row must be in 1..=UInt32.max"
            ),
            StaticString("MerSqlSeg"),
        )
        var max_params = _check_positive_u32(
            self.max_params_per_statement,
            StaticString(
                "SqlLimits max_params_per_statement must be in 1..=UInt32.max"
            ),
            StaticString("MerSqlSeg"),
        )
        if self.max_sessions > _MAX_U32_INT - self.max_prepared_statements:
            raise MerBudgetError.invalid_layout(
                StaticString(
                    "SqlLimits max_sessions + max_prepared_statements exceeds"
                    " UInt32.max"
                ),
                StaticString("MerSqlSeg"),
            )
        var recipe_frames = UInt32(
            self.max_sessions + self.max_prepared_statements
        )
        var cap = SqlCapacities(
            max_connections=conns,
            sessions=sess,
            frames_per_session=UInt32(1),
            row_lanes=sess,
            rows_per_lane=rows,
            max_columns_per_row=max_cols,
            bytes_per_row=row_bytes,
            column_name_bytes=row_bytes,
            column_type_bytes=row_bytes,
            prepared_statements=stmts,
            statement_sql_bytes=row_bytes,
            statement_bindings=max_params,
            statement_binding_bytes=row_bytes,
            prepared_batches=conns,
            statements_per_batch=stmts,
            result_outputs=sess,
            rows_per_output=rows,
            cleanup_buffers=sess,
            cleanup_retained_entries=UInt32(0),
            panic_slots=UInt32(0),
            panic_bytes_per_message=UInt32(0),
            recipe_frames=recipe_frames,
        )
        try:
            cap.validate()
        except:
            raise MerBudgetError.invalid_layout(
                StaticString(
                    "SqlLimits derived SqlCapacities failed validation"
                ),
                StaticString("MerSqlSeg"),
            )
        return cap


# ---------------------------------------------------------------------------
# 5. `IdentityLimits` — Regional Identity Bounds (`MerIdentitySeg`)
# ---------------------------------------------------------------------------


struct IdentityLimits(Copyable, Movable, UnsafeAuditedCapture):
    """Domain-level Identity concurrency, password-hashing, and record-size limits.

    Compact mode strictly enforces `max_record_bytes >= IDENTITY_SCOPE_HEADER_BYTES (32)`
    and sets `max_blocking_threads = password_workers` so `password_workers <= max_blocking_threads`
    always holds without silent clamping.
    """

    var max_in_flight: Int
    var password_workers: Int
    var max_record_bytes: Int
    var raw_capacity: Optional[IdentityCapacity]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        max_in_flight: Int = 0,
        password_workers: Int = 0,
        max_record_bytes: Int = 0,
        raw_capacity: Optional[IdentityCapacity] = None,
    ):
        self.max_in_flight = max_in_flight
        self.password_workers = password_workers
        self.max_record_bytes = max_record_bytes
        var cap_copy: Optional[IdentityCapacity] = None
        if case .some(ref raw) = raw_capacity:
            cap_copy = raw.copy()
        self.raw_capacity = cap_copy^

    def __init__(out self, *, copy: Self):
        self.max_in_flight = copy.max_in_flight
        self.password_workers = copy.password_workers
        self.max_record_bytes = copy.max_record_bytes
        var cap_copy: Optional[IdentityCapacity] = None
        if case .some(ref raw) = copy.raw_capacity:
            cap_copy = raw.copy()
        self.raw_capacity = cap_copy^

    @staticmethod
    def advanced(capacity: IdentityCapacity) -> Self:
        """Supply an explicit low-level `effect_server_identity.IdentityCapacity` directly.
        """
        return Self(
            max_in_flight=Int(capacity.workflow_admission),
            password_workers=Int(capacity.password_workers),
            max_record_bytes=Int(capacity.record_bytes),
            raw_capacity=Optional(capacity),
        )

    def validate(self) raises MerBudgetError:
        """Strictly validate compact or advanced Identity limits (zero clamps).
        """
        _ = self.to_capacity()

    def to_capacity(self) raises MerBudgetError -> IdentityCapacity:
        """Validate and derive exact `effect_server_identity.IdentityCapacity`.
        """
        if case .some(ref raw) = self.raw_capacity:
            _validate_identity_capacity_fields(raw)
            return raw.copy()

        var in_flight = _check_positive_u32(
            self.max_in_flight,
            StaticString(
                "IdentityLimits max_in_flight must be in 1..=UInt32.max"
            ),
            StaticString("MerIdentitySeg"),
        )
        var pw_workers = _check_positive_u32(
            self.password_workers,
            StaticString(
                "IdentityLimits password_workers must be in 1..=UInt32.max"
            ),
            StaticString("MerIdentitySeg"),
        )
        if (
            self.max_record_bytes < IDENTITY_SCOPE_HEADER_BYTES
            or self.max_record_bytes > _MAX_U32_INT
        ):
            raise MerBudgetError.invalid_layout(
                StaticString(
                    "IdentityLimits max_record_bytes must be >="
                    " IDENTITY_SCOPE_HEADER_BYTES (32) and <= UInt32.max"
                ),
                StaticString("MerIdentitySeg"),
            )
        var rec_bytes = UInt32(self.max_record_bytes)
        var cap = IdentityCapacity(
            workflow_admission=in_flight,
            password_workers=pw_workers,
            password_managers=pw_workers,
            max_blocking_threads=pw_workers,
            invocations=in_flight,
            security_records_per_invocation=UInt32(1),
            security_record_bytes=rec_bytes,
            record_operations=in_flight,
            record_bytes=rec_bytes,
            challenge_capacity=in_flight,
            scope_payload_bytes=rec_bytes,
            result_text_bytes=rec_bytes,
            grants_per_admitted_lane=UInt32(1),
        )
        _validate_identity_capacity_fields(cap)
        return cap


# ---------------------------------------------------------------------------
# 6. `WebSecurityLimits` — Web Security & Loopback Prometheus (`MerWebSeg`)
# ---------------------------------------------------------------------------


struct WebSecurityLimits(Copyable, Movable, UnsafeAuditedCapture):
    """Domain-level Web security header and optional loopback Prometheus limits.
    """

    var metrics_bind: String
    var metrics_path: String
    var prometheus_enabled: Bool
    var max_csp_header_bytes: Int
    var prometheus_output_bytes: Int
    var prometheus_collectors: Int
    var raw_capacities: Optional[WebCapacities]

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def __init__(
        out self,
        metrics_bind: String = String(""),
        metrics_path: String = String("/metrics"),
        prometheus_enabled: Bool = False,
        max_csp_header_bytes: Int = 0,
        prometheus_output_bytes: Int = 0,
        prometheus_collectors: Int = 0,
        raw_capacities: Optional[WebCapacities] = None,
    ):
        self.metrics_bind = metrics_bind.copy()
        self.metrics_path = metrics_path.copy()
        self.prometheus_enabled = prometheus_enabled
        self.max_csp_header_bytes = max_csp_header_bytes
        self.prometheus_output_bytes = prometheus_output_bytes
        self.prometheus_collectors = prometheus_collectors
        var cap_copy: Optional[WebCapacities] = None
        if case .some(ref raw) = raw_capacities:
            cap_copy = raw.copy()
        self.raw_capacities = cap_copy^

    def __init__(out self, *, copy: Self):
        self.metrics_bind = copy.metrics_bind.copy()
        self.metrics_path = copy.metrics_path.copy()
        self.prometheus_enabled = copy.prometheus_enabled
        self.max_csp_header_bytes = copy.max_csp_header_bytes
        self.prometheus_output_bytes = copy.prometheus_output_bytes
        self.prometheus_collectors = copy.prometheus_collectors
        var cap_copy: Optional[WebCapacities] = None
        if case .some(ref raw) = copy.raw_capacities:
            cap_copy = raw.copy()
        self.raw_capacities = cap_copy^

    @staticmethod
    def advanced(
        capacities: WebCapacities,
        metrics_bind: String = String(""),
        metrics_path: String = String("/metrics"),
    ) -> Self:
        """Supply an explicit low-level `effect_server_web.WebCapacities` directly.
        """
        return Self(
            metrics_bind=metrics_bind,
            metrics_path=metrics_path,
            prometheus_enabled=capacities.prometheus_enabled,
            max_csp_header_bytes=Int(capacities.max_csp_header_bytes),
            prometheus_output_bytes=Int(capacities.prometheus_output_bytes),
            prometheus_collectors=Int(capacities.prometheus_collector_capacity),
            raw_capacities=Optional(capacities),
        )

    def validate(self) raises MerBudgetError:
        """Strictly validate compact or advanced Web/Prometheus limits (zero clamps).
        """
        if case .some(ref raw) = self.raw_capacities:
            _validate_web_capacities_fields(raw, self.metrics_path)
            return

        _ = _check_non_negative_u32(
            self.max_csp_header_bytes,
            StaticString(
                "WebSecurityLimits max_csp_header_bytes must be in"
                " 0..=UInt32.max"
            ),
            StaticString("MerWebSeg"),
        )
        if self.prometheus_enabled:
            var path_bytes = self.metrics_path.as_bytes()
            if len(path_bytes) == 0 or path_bytes[0] != UInt8(ord("/")):
                raise MerBudgetError.invalid_layout(
                    StaticString(
                        "WebSecurityLimits metrics_path must start with '/'"
                        " when prometheus_enabled is True"
                    ),
                    StaticString("MerWebSeg"),
                )
            _ = _check_positive_u32(
                self.prometheus_output_bytes,
                StaticString(
                    "WebSecurityLimits prometheus_output_bytes must be in"
                    " 1..=UInt32.max when prometheus_enabled is True"
                ),
                StaticString("MerWebSeg"),
            )
            _ = _check_positive_u32(
                self.prometheus_collectors,
                StaticString(
                    "WebSecurityLimits prometheus_collectors must be in"
                    " 1..=UInt32.max when prometheus_enabled is True"
                ),
                StaticString("MerWebSeg"),
            )
        else:
            if (
                self.prometheus_output_bytes != 0
                or self.prometheus_collectors != 0
            ):
                raise MerBudgetError.invalid_layout(
                    StaticString(
                        "WebSecurityLimits prometheus_output_bytes and"
                        " prometheus_collectors must be 0 when"
                        " prometheus_enabled is False"
                    ),
                    StaticString("MerWebSeg"),
                )

    def to_capacities(
        self, max_concurrency: Int
    ) raises MerBudgetError -> WebCapacities:
        """Validate and derive exact `effect_server_web.WebCapacities` for `max_concurrency`.
        """
        var conc = _check_positive_u32(
            max_concurrency,
            StaticString(
                "WebSecurityLimits max_concurrency must be in 1..=UInt32.max"
            ),
            StaticString("MerWebSeg"),
        )
        self.validate()
        if case .some(ref raw) = self.raw_capacities:
            return raw.copy()

        var csp_bytes = UInt32(self.max_csp_header_bytes)
        var cap: WebCapacities
        if self.prometheus_enabled:
            cap = WebCapacities(
                method_override_form_bytes=UInt32(0),
                method_override_form_fields=UInt32(0),
                prometheus_max_scrapes=UInt32(1),
                prometheus_output_bytes=UInt32(self.prometheus_output_bytes),
                prometheus_collector_capacity=UInt32(
                    self.prometheus_collectors
                ),
                prometheus_metric_name_bytes=UInt32(
                    _OTEL_SPEC_MAX_INSTRUMENT_NAME_BYTES
                ),
                prometheus_body_frames=UInt32(1),
                prometheus_body_chunk_bytes=UInt32(
                    _RFC9113_HEADER_TABLE_AND_PAGE_BYTES
                ),
                prometheus_host_drain_timeout_ms=_SI_ONE_SECOND_MS,
                prometheus_panic_message_bytes=UInt32(
                    _OTEL_SPEC_MAX_INSTRUMENT_NAME_BYTES
                ),
                max_csp_header_bytes=csp_bytes,
                max_concurrent_requests=conc,
                diagnostics_concurrency=UInt32(0),
                sql_probe_concurrency=UInt32(0),
                prometheus_enabled=True,
                auth_max_in_flight=UInt32(0),
                auth_queue_limit=UInt32(0),
            )
        else:
            cap = WebCapacities(
                method_override_form_bytes=UInt32(0),
                method_override_form_fields=UInt32(0),
                prometheus_max_scrapes=UInt32(0),
                prometheus_output_bytes=UInt32(0),
                prometheus_collector_capacity=UInt32(0),
                prometheus_metric_name_bytes=UInt32(0),
                prometheus_body_frames=UInt32(0),
                prometheus_body_chunk_bytes=UInt32(0),
                prometheus_host_drain_timeout_ms=UInt32(0),
                prometheus_panic_message_bytes=UInt32(0),
                max_csp_header_bytes=csp_bytes,
                max_concurrent_requests=conc,
                diagnostics_concurrency=UInt32(0),
                sql_probe_concurrency=UInt32(0),
                prometheus_enabled=False,
                auth_max_in_flight=UInt32(0),
                auth_queue_limit=UInt32(0),
            )
        _validate_web_capacities_fields(cap, self.metrics_path)
        return cap


# ---------------------------------------------------------------------------
# 7. `CacheLimits` — Pure-Mojo Cache Segment Bounds (`MerCacheSeg`)
# ---------------------------------------------------------------------------


@fieldwise_init
struct CacheLimits(
    Copyable, Equatable, ImplicitlyCopyable, Movable, UnsafeAuditedCapture
):
    """Domain-level entry count and entry byte limits for `MerCacheSeg`."""

    var max_entries: Int
    var max_entry_bytes: Int

    @staticmethod
    @inline(.always)
    def audit_capture():
        pass

    def validate(self) raises MerBudgetError:
        """Strictly enforce `max_entries > 0`, `max_entry_bytes > 0`, and non-overflowing product.
        """
        if self.max_entries <= 0:
            raise MerBudgetError.invalid_layout(
                StaticString("CacheLimits max_entries must be > 0"),
                StaticString("MerCacheSeg"),
            )
        if self.max_entry_bytes <= 0:
            raise MerBudgetError.invalid_layout(
                StaticString("CacheLimits max_entry_bytes must be > 0"),
                StaticString("MerCacheSeg"),
            )
        if self.max_entries > Int.max // self.max_entry_bytes:
            raise MerBudgetError.invalid_layout(
                StaticString(
                    "CacheLimits max_entries * max_entry_bytes overflows Int"
                ),
                StaticString("MerCacheSeg"),
            )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.max_entries == other.max_entries
            and self.max_entry_bytes == other.max_entry_bytes
        )
