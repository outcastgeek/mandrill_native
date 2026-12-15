#ifndef EFFECT_TRACING_BRIDGE_H
#define EFFECT_TRACING_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum EffectTracingStatus {
    EFFECT_TRACING_OK = 0,
    EFFECT_TRACING_PENDING = 1,
    EFFECT_TRACING_ERR_INVALID = 2,
    EFFECT_TRACING_ERR_MEMORY_NO_SLOT = 3,
    EFFECT_TRACING_ERR_MEMORY_TOO_LARGE = 4,
    EFFECT_TRACING_ERR_MEMORY_BUDGET = 5,
    EFFECT_TRACING_ERR_MEMORY_CLOSED = 6,
    EFFECT_TRACING_ERR_MEMORY_BUSY = 7,
    EFFECT_TRACING_ERR_DISCONNECTED = 8,
    EFFECT_TRACING_ERR_PROTOCOL = 9,
    EFFECT_TRACING_ERR_OUTPUT_LIMIT = 10,
    EFFECT_TRACING_ERR_CANCELLED = 11,
    EFFECT_TRACING_ERR_DEFECT = 12,
    EFFECT_TRACING_ERR_CONFIG = 13,
    EFFECT_TRACING_DONE_QUICK_REPLY = 14
} EffectTracingStatus;

typedef enum EffectTracingDispatchKind {
    EFFECT_TRACING_DISPATCH_NONE = 0,
    EFFECT_TRACING_DISPATCH_RECORDING_TEST = 1,
    EFFECT_TRACING_DISPATCH_CUSTOM = 2
} EffectTracingDispatchKind;

typedef enum EffectTracingSpanOutcome {
    EFFECT_TRACING_OUTCOME_SUCCEEDED = 0,
    EFFECT_TRACING_OUTCOME_FAILED = 1,
    EFFECT_TRACING_OUTCOME_DEFECTED = 2,
    EFFECT_TRACING_OUTCOME_INTERRUPTED = 3,
    EFFECT_TRACING_OUTCOME_ABANDONED = 4
} EffectTracingSpanOutcome;

typedef enum EffectTracingLogLevel {
    EFFECT_TRACING_LOG_DEBUG = 0,
    EFFECT_TRACING_LOG_INFO = 1,
    EFFECT_TRACING_LOG_WARN = 2,
    EFFECT_TRACING_LOG_ERROR = 3
} EffectTracingLogLevel;

typedef enum EffectTracingSpanLevel {
    EFFECT_TRACING_SPAN_LEVEL_TRACE = 1,
    EFFECT_TRACING_SPAN_LEVEL_DEBUG = 2,
    EFFECT_TRACING_SPAN_LEVEL_INFO = 3,
    EFFECT_TRACING_SPAN_LEVEL_WARN = 4,
    EFFECT_TRACING_SPAN_LEVEL_ERROR = 5
} EffectTracingSpanLevel;

typedef struct EffectTracingSlice {
    const uint8_t *data;
    size_t len;
} EffectTracingSlice;

typedef uint8_t *(*EffectTracingAllocFn)(void *ctx, size_t size, size_t align, int32_t *out_err);
typedef void (*EffectTracingDeallocFn)(void *ctx, uint8_t *ptr, size_t size, size_t align);
typedef void (*EffectTracingDropCtxFn)(void *ctx);

typedef struct EffectTracingAllocatorVTable {
    void *ctx;
    EffectTracingAllocFn allocate;
    EffectTracingDeallocFn deallocate;
    EffectTracingDropCtxFn drop_ctx;
} EffectTracingAllocatorVTable;

typedef struct EffectTracingRegionUsage {
    size_t capacity_bytes;
    size_t active_bytes;
    size_t peak_bytes;
    size_t refusals;
} EffectTracingRegionUsage;

/* Caller-explicit span, diagnostic, and metadata bounds (ZERO library defaults). */
typedef struct EffectTracingCapacity {
    size_t spans;
    size_t name_bytes;
    size_t annotations;
    size_t annotation_bytes;
    size_t controls_frames;
    size_t diagnostic_entries;
    size_t diagnostic_message_bytes;
    size_t diagnostic_snapshots;
    uint8_t span_level;
    uint8_t pad0;
    uint16_t pad1;
    uint32_t pad2;
} EffectTracingCapacity;

/* Exact checked lower-bound demand queried from crates/effect_tracing. */
typedef struct EffectTracingDemand {
    size_t min_total_bytes;
    size_t required_alignment;
    size_t min_spans_bytes;
    size_t min_controls_bytes;
} EffectTracingDemand;

/* Consumer-assigned dedicated Region[TracingSeg] budget split into disjoint partitions. */
typedef struct EffectTracingSegmentBudget {
    size_t total_segment_bytes;
    size_t alignment;
    size_t spans_bytes;
    size_t controls_bytes;
} EffectTracingSegmentBudget;

typedef struct EffectTracingMemoryReport {
    size_t committed_bytes;
    size_t root_control_bytes;
    size_t partition_storage_bytes;
    EffectTracingRegionUsage spans;
    EffectTracingRegionUsage controls;
    size_t active_spans;
    size_t active_control_frames;
} EffectTracingMemoryReport;

typedef struct EffectTracingRecordingStats {
    uint64_t spans_created;
    uint64_t spans_closed;
    uint64_t span_records;
    uint64_t events_emitted;
    uint64_t events_debug;
    uint64_t events_info;
    uint64_t events_warn;
    uint64_t events_error;
    uint64_t parent_links_observed;
} EffectTracingRecordingStats;

typedef struct EffectTracingBridgeHandle EffectTracingBridgeHandle;

int32_t effect_tracing_query_demand(
    const EffectTracingCapacity *capacity,
    EffectTracingDemand *out_demand
);

EffectTracingBridgeHandle *effect_tracing_backend_create(
    const EffectTracingAllocatorVTable *allocator,
    const EffectTracingSegmentBudget *budget,
    const EffectTracingCapacity *capacity,
    uint8_t dispatch_kind,
    const void *custom_dispatch,
    int32_t *out_status
);

void effect_tracing_backend_destroy(EffectTracingBridgeHandle *handle);

/* Packed annotation encoding: repeated [key_len: size_t][key bytes][val_len: size_t][val bytes]. */
int32_t effect_tracing_span_start(
    const EffectTracingBridgeHandle *handle,
    const EffectTracingSlice *name,
    uint64_t parent_span_id,
    const EffectTracingSlice *packed_annotations,
    uint64_t started_ns,
    uint64_t *out_span_id
);

int32_t effect_tracing_span_finish(
    const EffectTracingBridgeHandle *handle,
    uint64_t span_id,
    uint8_t outcome_code,
    uint8_t cleanup_failed,
    uint64_t finished_ns
);

int32_t effect_tracing_log_emit(
    const EffectTracingBridgeHandle *handle,
    uint8_t level_code,
    const EffectTracingSlice *message,
    uint64_t parent_span_id,
    const EffectTracingSlice *packed_annotations
);

size_t effect_tracing_active_spans(const EffectTracingBridgeHandle *handle);

int32_t effect_tracing_memory_usage(
    const EffectTracingBridgeHandle *handle,
    EffectTracingMemoryReport *out_report
);

int32_t effect_tracing_recording_stats(
    const EffectTracingBridgeHandle *handle,
    EffectTracingRecordingStats *out_stats
);

#ifdef __cplusplus
}
#endif

#endif /* EFFECT_TRACING_BRIDGE_H */
