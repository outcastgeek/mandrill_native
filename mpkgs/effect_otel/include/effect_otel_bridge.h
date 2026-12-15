#ifndef EFFECT_OTEL_BRIDGE_H
#define EFFECT_OTEL_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum EffectOtelStatus {
    EFFECT_OTEL_OK = 0,
    EFFECT_OTEL_PENDING = 1,
    EFFECT_OTEL_ERR_INVALID = 2,
    EFFECT_OTEL_ERR_MEMORY_NO_SLOT = 3,
    EFFECT_OTEL_ERR_MEMORY_TOO_LARGE = 4,
    EFFECT_OTEL_ERR_MEMORY_BUDGET = 5,
    EFFECT_OTEL_ERR_MEMORY_CLOSED = 6,
    EFFECT_OTEL_ERR_MEMORY_BUSY = 7,
    EFFECT_OTEL_ERR_DEFECT = 12,
    EFFECT_OTEL_ERR_CONFIG = 13,

    EFFECT_OTEL_ERR_PROVIDER_CLOSED = 100,
    EFFECT_OTEL_ERR_NO_ACTIVE_SPAN = 101,
    EFFECT_OTEL_ERR_PARENT = 102,
    EFFECT_OTEL_ERR_INVALID_METRIC_DEF = 103,
    EFFECT_OTEL_ERR_CONFLICTING_METRIC_DEF = 104,
    EFFECT_OTEL_ERR_METRIC_CAPACITY = 105,
    EFFECT_OTEL_ERR_METRIC_WRONG_KIND = 106,
    EFFECT_OTEL_ERR_METRIC_PRECISION_LOSS = 107,
    EFFECT_OTEL_ERR_EXPORT_CONFIG_BATCH = 108,
    EFFECT_OTEL_ERR_EXPORT_CONFIG_METRICS = 109,
    EFFECT_OTEL_ERR_LIFECYCLE_ACQUIRE = 110,
    EFFECT_OTEL_ERR_LIFECYCLE_CLOSE = 111,
    EFFECT_OTEL_ERR_LIFECYCLE_OBSERVE = 112,
    EFFECT_OTEL_ERR_SHUTDOWN_REFUSAL = 113,
    EFFECT_OTEL_ERR_BUFFER_TOO_SMALL = 114
} EffectOtelStatus;

typedef enum EffectOtelProviderMode {
    EFFECT_OTEL_PROVIDER_NOOP = 0,
    EFFECT_OTEL_PROVIDER_IN_MEMORY = 1,
    EFFECT_OTEL_PROVIDER_PREPARED_EXPORT = 2,
    EFFECT_OTEL_PROVIDER_PREPARED_EXPORT_CONSOLE = 3
} EffectOtelProviderMode;

typedef enum EffectOtelSpanKind {
    EFFECT_OTEL_SPAN_INTERNAL = 0,
    EFFECT_OTEL_SPAN_SERVER = 1,
    EFFECT_OTEL_SPAN_CLIENT = 2,
    EFFECT_OTEL_SPAN_PRODUCER = 3,
    EFFECT_OTEL_SPAN_CONSUMER = 4
} EffectOtelSpanKind;

typedef enum EffectOtelSpanLevel {
    EFFECT_OTEL_SPAN_LEVEL_TRACE = 1,
    EFFECT_OTEL_SPAN_LEVEL_DEBUG = 2,
    EFFECT_OTEL_SPAN_LEVEL_INFO = 3,
    EFFECT_OTEL_SPAN_LEVEL_WARN = 4,
    EFFECT_OTEL_SPAN_LEVEL_ERROR = 5
} EffectOtelSpanLevel;

typedef enum EffectOtelInstrumentKind {
    EFFECT_OTEL_COUNTER_U64 = 0,
    EFFECT_OTEL_COUNTER_F64 = 1,
    EFFECT_OTEL_UP_DOWN_I64 = 2,
    EFFECT_OTEL_UP_DOWN_F64 = 3,
    EFFECT_OTEL_GAUGE_I64 = 4,
    EFFECT_OTEL_GAUGE_U64 = 5,
    EFFECT_OTEL_GAUGE_F64 = 6,
    EFFECT_OTEL_HISTOGRAM_U64 = 7,
    EFFECT_OTEL_HISTOGRAM_F64 = 8
} EffectOtelInstrumentKind;

typedef enum EffectOtelLatencyUnit {
    EFFECT_OTEL_LATENCY_NONE = 0,
    EFFECT_OTEL_LATENCY_NS = 1,
    EFFECT_OTEL_LATENCY_US = 2,
    EFFECT_OTEL_LATENCY_MS = 3,
    EFFECT_OTEL_LATENCY_S = 4
} EffectOtelLatencyUnit;

typedef struct EffectOtelSlice {
    const uint8_t *data;
    size_t len;
} EffectOtelSlice;

typedef uint8_t *(*EffectOtelAllocFn)(void *ctx, size_t size, size_t align, int32_t *out_err);
typedef void (*EffectOtelDeallocFn)(void *ctx, uint8_t *ptr, size_t size, size_t align);
typedef void (*EffectOtelDropCtxFn)(void *ctx);

typedef struct EffectOtelAllocatorVTable {
    void *ctx;
    EffectOtelAllocFn allocate;
    EffectOtelDeallocFn deallocate;
    EffectOtelDropCtxFn drop_ctx;
} EffectOtelAllocatorVTable;

typedef struct EffectOtelRegionUsage {
    size_t capacity_bytes;
    size_t active_bytes;
    size_t peak_bytes;
    size_t refusals;
} EffectOtelRegionUsage;

/* Caller-explicit OpenTelemetry subsystem capacities (ZERO library defaults). */
typedef struct EffectOtelCapacity {
    size_t spans;
    size_t name_bytes;
    size_t annotations;
    size_t annotation_bytes;
    size_t signal_records;
    size_t signal_record_bytes;
    size_t event_name_bytes;
    size_t signal_attributes;
    size_t signal_links;
    size_t metric_descriptors;
    size_t metric_series_per_descriptor;
    size_t metric_drafts;
    size_t metric_labels_per_series;
    size_t metric_label_bytes_per_series;
    size_t propagation_carriers;
    size_t propagation_fields;
    size_t propagation_values;
    size_t propagation_bytes;
    size_t export_batches;
    size_t export_bytes_per_batch;
    size_t controls_frames;
    size_t diagnostic_entries;
    size_t diagnostic_message_bytes;
    size_t diagnostic_snapshots;
    size_t lifecycle_additional_observers;
    size_t shutdown_workers;
    size_t shutdown_panic_bytes;
    size_t shutdown_worker_stack_bytes;
    size_t parker_slots;
    size_t run_frame_size;
    size_t blocking_queue_capacity;
    size_t blocking_workers;
    size_t context_slots;
} EffectOtelCapacity;

/* Caller-explicit SDK processor, reader, and shutdown limits (ZERO library defaults). */
typedef struct EffectOtelExportLimits {
    uint64_t trace_interval_ms;
    uint64_t log_interval_ms;
    uint64_t metric_interval_ms;
    uint64_t shutdown_budget_ms;
    uint64_t max_export_timeout_ms;
    size_t native_access;
    size_t trace_queue;
    size_t trace_batch;
    size_t trace_record_bytes;
    size_t log_queue;
    size_t log_batch;
    size_t log_record_bytes;
    size_t metric_series_limit;
    size_t metrics_per_export;
    size_t max_concurrent_exports;
    uint32_t max_events_per_span;
    uint32_t max_attributes_per_span;
    uint32_t max_links_per_span;
    uint32_t max_attributes_per_event;
    uint32_t max_attributes_per_link;
    uint32_t reserved_u32;
    uint8_t log_nesting;
    uint8_t temporality;
    uint8_t log_routing;
    uint8_t flush_before_shutdown;
    uint8_t provider_mode;
    uint8_t span_level;
    uint8_t pad0;
    uint8_t pad1;
} EffectOtelExportLimits;

/* Exact checked lower-bound memory demand queried from crates/effect_otel. */
typedef struct EffectOtelDemand {
    size_t min_total_bytes;
    size_t required_alignment;
    size_t min_signals_bytes;
    size_t min_metrics_bytes;
    size_t min_carriers_bytes;
    size_t min_export_bytes;
    size_t min_lifecycle_bytes;
    size_t min_shutdown_bytes;
} EffectOtelDemand;

/* Consumer-assigned dedicated Region[OtelSeg] budget split into 6 disjoint partitions. */
typedef struct EffectOtelSegmentBudget {
    size_t total_segment_bytes;
    size_t alignment;
    size_t signals_bytes;
    size_t metrics_bytes;
    size_t carriers_bytes;
    size_t export_bytes;
    size_t lifecycle_bytes;
    size_t shutdown_bytes;
} EffectOtelSegmentBudget;

typedef struct EffectOtelMemoryReport {
    size_t committed_bytes;
    size_t root_control_bytes;
    size_t partition_storage_bytes;
    EffectOtelRegionUsage signals;
    EffectOtelRegionUsage metrics;
    EffectOtelRegionUsage carriers;
    EffectOtelRegionUsage export_part;
    EffectOtelRegionUsage lifecycle;
    EffectOtelRegionUsage shutdown;
    size_t active_spans;
    size_t active_control_frames;
} EffectOtelMemoryReport;

typedef struct EffectOtelLifecycleReport {
    int32_t outcome_code;
    uint32_t failure_count;
    uint32_t discarded_failures;
    uint32_t worker_panics;
    uint32_t diagnostic_deliveries;
    uint8_t closed;
    uint8_t first_signal;
    uint8_t first_phase;
    uint8_t first_cause;
    uint8_t flush_order[4];
    uint8_t shutdown_order[4];
} EffectOtelLifecycleReport;

typedef struct EffectOtelSpanContext {
    uint8_t trace_id[16];
    uint8_t span_id[8];
    uint8_t trace_flags;
    uint8_t is_remote;
    uint8_t is_valid;
    uint8_t pad;
    uint32_t baggage_count;
} EffectOtelSpanContext;

typedef struct EffectOtelInMemoryStats {
    uint64_t finished_spans;
    uint64_t exported_log_records;
    uint64_t exported_metric_batches;
    uint64_t exported_metric_points;
    uint64_t span_events_total;
    uint64_t span_links_total;
    uint64_t span_attributes_total;
    uint64_t error_spans_total;
    uint64_t ok_spans_total;
    uint64_t logs_with_trace_id;
    uint8_t trace_shutdown_called;
    uint8_t metric_shutdown_called;
    uint8_t log_shutdown_called;
    uint8_t pad[5];
} EffectOtelInMemoryStats;

typedef struct EffectOtelExportStats {
    uint64_t trace_batches_sent;
    uint64_t log_batches_sent;
    uint64_t metric_batches_sent;
    uint64_t trace_bytes_sent;
    uint64_t log_bytes_sent;
    uint64_t metric_bytes_sent;
    uint64_t discarded_trace_records;
    uint64_t discarded_trace_batches;
    uint64_t discarded_log_records;
    uint64_t discarded_log_batches;
    uint64_t discarded_metric_records;
    uint64_t discarded_metric_batches;
} EffectOtelExportStats;

typedef struct EffectOtelAsgiStats {
    uint64_t requests_traced;
    uint64_t completions_observed;
    uint64_t committed_completions;
    uint64_t failed_completions;
    uint64_t cleanup_failed_completions;
    uint64_t elapsed_observed;
    uint8_t last_trace_id[16];
    uint8_t last_span_id[8];
} EffectOtelAsgiStats;

typedef struct EffectOtelBridgeHandle EffectOtelBridgeHandle;
typedef struct EffectOtelContext EffectOtelContext;
typedef struct EffectOtelAsgiHookStatsHandle EffectOtelAsgiHookStatsHandle;

/* Demand & Lifecycle */
int32_t effect_otel_query_demand(
    const EffectOtelCapacity *capacity,
    EffectOtelDemand *out_demand
);

EffectOtelBridgeHandle *effect_otel_create(
    const EffectOtelAllocatorVTable *allocator,
    const EffectOtelSegmentBudget *budget,
    const EffectOtelCapacity *capacity,
    const EffectOtelExportLimits *limits,
    const EffectOtelSlice *scope_name,
    const EffectOtelSlice *service_name,
    int32_t *out_status
);

void effect_otel_destroy(EffectOtelBridgeHandle *handle);

int32_t effect_otel_providers_ensure_open(const EffectOtelBridgeHandle *handle);
int32_t effect_otel_providers_flush(const EffectOtelBridgeHandle *handle);
int32_t effect_otel_providers_close(
    const EffectOtelBridgeHandle *handle,
    uint8_t fail_if_active_spans,
    EffectOtelLifecycleReport *out_report
);

/* Spans & Logs */
int32_t effect_otel_span_start(
    const EffectOtelBridgeHandle *handle,
    const EffectOtelSlice *name,
    uint8_t span_kind,
    uint64_t parent_span_handle,
    const EffectOtelContext *parent_ctx,
    const EffectOtelSlice *packed_annotations,
    const EffectOtelSlice *packed_attributes,
    const EffectOtelSlice *packed_links,
    uint64_t *out_span_handle,
    EffectOtelSpanContext *out_context
);

int32_t effect_otel_span_finish(
    const EffectOtelBridgeHandle *handle,
    uint64_t span_handle,
    uint8_t outcome_code,
    uint8_t cleanup_failed
);

int32_t effect_otel_span_attribute(
    const EffectOtelBridgeHandle *handle,
    uint64_t span_handle,
    const EffectOtelSlice *key,
    uint8_t value_tag,
    uint8_t bool_val,
    int64_t i64_val,
    double f64_val,
    const EffectOtelSlice *str_val
);

int32_t effect_otel_span_event(
    const EffectOtelBridgeHandle *handle,
    uint64_t span_handle,
    const EffectOtelSlice *event_name,
    const EffectOtelSlice *packed_attributes
);

int32_t effect_otel_span_status(
    const EffectOtelBridgeHandle *handle,
    uint64_t span_handle,
    uint8_t status_code,
    const EffectOtelSlice *description
);

int32_t effect_otel_span_link(
    const EffectOtelBridgeHandle *handle,
    uint64_t span_handle,
    const uint8_t *trace_id_ptr,
    const uint8_t *span_id_ptr,
    uint8_t trace_flags,
    uint8_t is_remote,
    const EffectOtelSlice *packed_attributes
);

EffectOtelContext *effect_otel_span_current_context(
    const EffectOtelBridgeHandle *handle,
    uint64_t span_handle,
    int32_t *out_status
);

int32_t effect_otel_log_emit(
    const EffectOtelBridgeHandle *handle,
    uint8_t level_code,
    const EffectOtelSlice *message,
    uint64_t span_handle,
    const EffectOtelContext *envelope_ctx,
    const EffectOtelSlice *packed_annotations
);

/* Metrics */
int32_t effect_otel_metric_register(
    const EffectOtelBridgeHandle *handle,
    const EffectOtelSlice *name,
    uint8_t instrument_kind,
    const EffectOtelSlice *unit,
    uint8_t latency_unit_code
);

int32_t effect_otel_metric_record_portable(
    const EffectOtelBridgeHandle *handle,
    const EffectOtelSlice *name,
    uint8_t metric_kind_code,
    uint8_t metric_domain_code,
    const EffectOtelSlice *packed_labels,
    uint8_t gauge_is_float,
    uint64_t counter_u64,
    int64_t gauge_i64,
    double gauge_f64,
    uint64_t latency_secs,
    uint32_t latency_subsec_nanos
);

int32_t effect_otel_metric_record_native(
    const EffectOtelBridgeHandle *handle,
    const EffectOtelSlice *name,
    uint8_t instrument_kind,
    const EffectOtelSlice *unit,
    uint8_t latency_unit_code,
    const EffectOtelSlice *packed_labels,
    uint64_t u64_val,
    int64_t i64_val,
    double f64_val
);

/* Context & W3C Propagation (regional handles from handle's otel.carriers context pool) */
size_t effect_otel_swap_thread_envelope(size_t next);
size_t effect_otel_current_thread_envelope(void);
EffectOtelContext *effect_otel_context_empty(
    const EffectOtelBridgeHandle *handle,
    int32_t *out_status
);
EffectOtelContext *effect_otel_context_clone(
    const EffectOtelBridgeHandle *handle,
    const EffectOtelContext *ctx,
    int32_t *out_status
);
void effect_otel_context_destroy(
    const EffectOtelBridgeHandle *handle,
    EffectOtelContext *ctx
);

int32_t effect_otel_context_inspect(
    const EffectOtelContext *ctx,
    EffectOtelSpanContext *out_ctx
);

EffectOtelContext *effect_otel_context_with_baggage(
    const EffectOtelBridgeHandle *handle,
    const EffectOtelContext *base_ctx,
    const EffectOtelSlice *packed_entries,
    int32_t *out_status
);

int32_t effect_otel_context_baggage_get(
    const EffectOtelContext *ctx,
    const EffectOtelSlice *key,
    uint8_t *out_buf,
    size_t out_cap,
    size_t *out_len,
    uint8_t *out_found
);

EffectOtelContext *effect_otel_propagation_extract(
    const EffectOtelBridgeHandle *handle,
    const EffectOtelContext *base_ctx,
    const EffectOtelSlice *packed_headers,
    int32_t *out_status
);

int32_t effect_otel_propagation_inject(
    const EffectOtelBridgeHandle *handle,
    const EffectOtelContext *ctx,
    uint8_t *out_buf,
    size_t out_cap,
    size_t *out_len
);

/* Telemetry & Inspection */
size_t effect_otel_active_spans(const EffectOtelBridgeHandle *handle);
int32_t effect_otel_memory_usage(
    const EffectOtelBridgeHandle *handle,
    EffectOtelMemoryReport *out_report
);
int32_t effect_otel_in_memory_stats(
    const EffectOtelBridgeHandle *handle,
    EffectOtelInMemoryStats *out_stats
);
uint8_t effect_otel_in_memory_has_span(
    const EffectOtelBridgeHandle *handle,
    const EffectOtelSlice *name
);
uint8_t effect_otel_in_memory_has_metric(
    const EffectOtelBridgeHandle *handle,
    const EffectOtelSlice *name
);
int32_t effect_otel_export_stats(
    const EffectOtelBridgeHandle *handle,
    EffectOtelExportStats *out_stats
);

/* Optional ASGI Integration (requires `server` Cargo feature) */
int32_t effect_otel_install_asgi_hook(
    void *extensions_ptr,
    const EffectOtelBridgeHandle *otel_handle_ptr,
    const EffectOtelSlice *span_prefix,
    uint8_t emit_completion_logs,
    EffectOtelAsgiHookStatsHandle **out_stats_handle
);
int32_t effect_otel_asgi_stats(
    const EffectOtelAsgiHookStatsHandle *stats_handle,
    EffectOtelAsgiStats *out_stats
);
void effect_otel_asgi_stats_destroy(
    const EffectOtelBridgeHandle *otel_handle_ptr,
    EffectOtelAsgiHookStatsHandle *stats_handle
);

#ifdef __cplusplus
}
#endif

#endif /* EFFECT_OTEL_BRIDGE_H */
