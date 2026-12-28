#ifndef MANDRILL_RUNTIME_H
#define MANDRILL_RUNTIME_H

/* Authoritative zero-JSON C ABI header for crates/mandrill_runtime (`libmandrill_runtime`).
 * Mirrors crates/mandrill_runtime/src/abi.rs and c_api_*.rs with compile-time layout checks. */

#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

#define MANDRILL_ABI_VERSION 2u

typedef struct MandrillRuntime MandrillRuntime;

typedef struct MandrillBorrowedSlice {
    const uint8_t *ptr;
    size_t len;
} MandrillBorrowedSlice;

typedef enum MandrillStatus {
    MANDRILL_STATUS_OK = 0,
    MANDRILL_STATUS_INVALID_ARG = 1,
    MANDRILL_STATUS_INVALID_CONFIG = 2,
    MANDRILL_STATUS_MEMORY_UNDERBUDGET = 3,
    MANDRILL_STATUS_NO_SLOT = 4,
    MANDRILL_STATUS_CLOSED = 5,
    MANDRILL_STATUS_TIMEOUT = 6,
    MANDRILL_STATUS_CANCELLED = 7,
    MANDRILL_STATUS_NOT_FOUND = 8,
    MANDRILL_STATUS_CONFLICT = 9,
    MANDRILL_STATUS_UNAUTHORIZED = 10,
    MANDRILL_STATUS_FORBIDDEN = 11,
    MANDRILL_STATUS_COMMIT_OUTCOME_UNKNOWN = 12,
    MANDRILL_STATUS_IO_ERROR = 13,
    MANDRILL_STATUS_PROTOCOL_ERROR = 14,
    MANDRILL_STATUS_INTERNAL_DEFECT = 15,
    MANDRILL_STATUS_ABI_MISMATCH = 16,
    MANDRILL_STATUS_SUBSYSTEM_DISABLED = 17
} MandrillStatus;

typedef enum MandrillEventKind {
    MANDRILL_EVENT_NONE = 0,
    MANDRILL_EVENT_LIFESPAN_STARTUP = 1,
    MANDRILL_EVENT_LIFESPAN_SHUTDOWN = 2,
    MANDRILL_EVENT_HTTP_REQUEST = 3,
    MANDRILL_EVENT_HTTP_BODY_CHUNK = 4,
    MANDRILL_EVENT_HTTP_CLIENT_DISCONNECT = 5,
    MANDRILL_EVENT_WS_CONNECT = 6,
    MANDRILL_EVENT_WS_MESSAGE_TEXT = 7,
    MANDRILL_EVENT_WS_MESSAGE_BYTES = 8,
    MANDRILL_EVENT_WS_DISCONNECT = 9,
    MANDRILL_EVENT_TIMER_FIRED = 10,
    MANDRILL_EVENT_BLOCKING_OP_COMPLETE = 11,
    MANDRILL_EVENT_RAYON_CPU_COMPLETE = 12,
    MANDRILL_EVENT_HTTP_CLIENT_COMPLETE = 13,
    MANDRILL_EVENT_WS_CLIENT_EVENT = 14,
    MANDRILL_EVENT_CACHE_OP_COMPLETE = 15,
    MANDRILL_EVENT_SQL_OP_COMPLETE = 16,
    MANDRILL_EVENT_IDENTITY_OP_COMPLETE = 17,
    MANDRILL_EVENT_HTML_SUSPENSE_SLOT_READY = 18,
    MANDRILL_EVENT_CMS_REPLY_COMPLETE = 19,
    MANDRILL_EVENT_CMS_CAPABILITY_CALL = 20,
    MANDRILL_EVENT_OTEL_FLUSH_COMPLETE = 21,
    MANDRILL_EVENT_PING_COMPLETE = 22,
    MANDRILL_EVENT_WS_PING = 23,
    MANDRILL_EVENT_WS_PONG = 24,
    MANDRILL_EVENT_OTEL_EXPORT_REQUEST = 25
} MandrillEventKind;

typedef struct MandrillAbiInfo {
    uint32_t abi_version;
    uint32_t pointer_size;
    uint32_t abi_info_size;
    uint32_t abi_info_align;
    uint32_t budget_config_size;
    uint32_t budget_config_align;
    uint32_t demand_report_size;
    uint32_t demand_report_align;
    uint32_t event_size;
    uint32_t event_align;
    uint32_t error_detail_size;
    uint32_t error_detail_align;
    uint32_t memory_stats_size;
    uint32_t memory_stats_align;
    uint32_t shutdown_report_size;
    uint32_t shutdown_report_align;
    uint32_t header_pair_size;
    uint32_t http_request_head_size;
    uint32_t http_response_head_size;
    uint32_t sql_param_size;
    uint32_t sql_cell_size;
    uint32_t identity_auth_ctx_size;
    uint32_t web_security_config_size;
    uint32_t otel_span_spec_size;
} MandrillAbiInfo;

typedef struct MandrillBudgetConfig {
    uint64_t process_bytes;
    uint32_t event_ring_capacity;
    uint32_t event_ring_producers;
    uint32_t event_ring_takers;
    uint32_t panic_message_bytes;
    uint64_t event_ring_bytes;
    uint32_t tokio_workers;
    uint32_t tokio_task_admission;
    uint32_t tokio_blocking_admission;
    uint32_t tokio_timers;
    uint64_t tokio_bytes;
    uint32_t rayon_workers;
    uint32_t rayon_admission;
    uint64_t rayon_bytes;
    uint64_t server_bytes;
    uint64_t html_bytes;
    uint64_t cms_bytes;
    uint64_t sql_bytes;
    uint64_t identity_bytes;
    uint64_t web_bytes;
    uint64_t otel_bytes;
    uint64_t tracing_bytes;
    uint32_t error_detail_bytes;
    uint32_t diagnostic_capacity;
} MandrillBudgetConfig;

typedef struct MandrillDemandReport {
    uint64_t min_process_bytes;
    uint64_t min_event_ring_bytes;
    uint64_t min_tokio_bytes;
    uint64_t min_rayon_bytes;
    uint64_t min_total_root_bytes;
    uint64_t required_alignment;
} MandrillDemandReport;

typedef struct MandrillEvent {
    uint32_t kind;
    int32_t status;
    uint64_t op_id;
    uint64_t resource_id;
    uint64_t aux_id;
    uint32_t flags;
    uint32_t payload_len;
    const uint8_t *payload_ptr;
    uint64_t trace_id_hi;
    uint64_t trace_id_lo;
} MandrillEvent;

typedef struct MandrillErrorDetail {
    uint32_t subsystem;
    int32_t status;
    uint64_t trace_id_hi;
    uint64_t trace_id_lo;
    uint64_t span_id;
    MandrillBorrowedSlice message;
} MandrillErrorDetail;

typedef struct MandrillMemoryStats {
    uint64_t root_committed_bytes;
    uint64_t active_payload_bytes;
    uint64_t active_backing_bytes;
    uint64_t active_allocations;
    uint64_t rejected_allocations;
    uint64_t program_live_payload_bytes;
    uint64_t aws_lc_allocation_calls;
} MandrillMemoryStats;

typedef struct MandrillShutdownReport {
    uint64_t leaked_bytes;
    uint64_t unsettled_handles;
    uint32_t audited_partitions;
    int32_t status;
} MandrillShutdownReport;

typedef struct MandrillHeaderPair {
    MandrillBorrowedSlice name;
    MandrillBorrowedSlice value;
} MandrillHeaderPair;

typedef struct MandrillHttpRequestHead {
    uint64_t request_id;
    uint32_t route_id;
    uint32_t header_count;
    MandrillBorrowedSlice method;
    MandrillBorrowedSlice path;
    MandrillBorrowedSlice query;
    MandrillBorrowedSlice csp_nonce;
    MandrillBorrowedSlice locale_tag;
    uint64_t trace_id_hi;
    uint64_t trace_id_lo;
} MandrillHttpRequestHead;

typedef struct MandrillHttpResponseHead {
    uint16_t status_code;
    uint16_t flags;
    uint32_t header_count;
    const MandrillHeaderPair *headers_ptr;
    MandrillBorrowedSlice content_type;
} MandrillHttpResponseHead;

typedef struct MandrillHttpClientRequest {
    MandrillBorrowedSlice method;
    MandrillBorrowedSlice url;
    const MandrillHeaderPair *headers_ptr;
    uint32_t header_count;
    uint32_t timeout_ms;
    MandrillBorrowedSlice body;
} MandrillHttpClientRequest;

typedef struct MandrillRouteSpec {
    uint32_t route_id;
    uint32_t flags;
    MandrillBorrowedSlice name;
    MandrillBorrowedSlice pattern;
    MandrillBorrowedSlice method;
} MandrillRouteSpec;

typedef struct MandrillPipelineStageSpec {
    uint32_t phase;
    uint32_t order;
    MandrillBorrowedSlice stage_name;
    MandrillBorrowedSlice key;
    MandrillBorrowedSlice value;
} MandrillPipelineStageSpec;

typedef struct MandrillSqlParam {
    uint32_t kind;
    uint32_t bool_val;
    int64_t int_val;
    double float_val;
    MandrillBorrowedSlice bytes;
} MandrillSqlParam;

typedef struct MandrillSqlCell {
    uint32_t kind;
    uint32_t bool_val;
    int64_t int_val;
    double float_val;
    MandrillBorrowedSlice bytes;
} MandrillSqlCell;

typedef struct MandrillSqlMigrationSpec {
    int64_t version;
    uint32_t reversible;
    uint32_t pad;
    MandrillBorrowedSlice description;
    MandrillBorrowedSlice up_sql;
    MandrillBorrowedSlice down_sql;
} MandrillSqlMigrationSpec;

typedef struct MandrillIdentityAuthCtx {
    uint32_t is_authenticated;
    uint32_t grant_mask;
    uint64_t policy_revision;
    MandrillBorrowedSlice user_id;
    MandrillBorrowedSlice concurrency_stamp;
    MandrillBorrowedSlice csrf_token;
} MandrillIdentityAuthCtx;

typedef struct MandrillWebSecurityConfig {
    uint32_t feature_flags;
    uint32_t hsts_max_age_secs;
    uint64_t max_body_bytes;
    MandrillBorrowedSlice csp_policy;
    MandrillBorrowedSlice cors_origin;
    MandrillBorrowedSlice static_dir;
    MandrillBorrowedSlice default_locale;
} MandrillWebSecurityConfig;

typedef struct MandrillCmsResourceSpec {
    MandrillBorrowedSlice kind;
    MandrillBorrowedSlice singular_label;
    MandrillBorrowedSlice plural_label;
    MandrillBorrowedSlice permission_prefix;
    uint32_t default_page_size;
    uint32_t flags;
} MandrillCmsResourceSpec;

typedef struct MandrillOtelSpanSpec {
    MandrillBorrowedSlice name;
    MandrillBorrowedSlice traceparent;
    uint32_t span_kind;
    uint32_t log_level;
} MandrillOtelSpanSpec;

/* Core runtime lifecycle & regional PreparedQueue event ring */
int32_t mandrill_runtime_abi_info(MandrillAbiInfo *out_info);
int32_t mandrill_runtime_compute_demand(const MandrillBudgetConfig *config, MandrillDemandReport *out_demand);
int32_t mandrill_runtime_create(const MandrillBudgetConfig *config, MandrillRuntime **out_runtime);
int32_t mandrill_runtime_wait_batch(MandrillRuntime *runtime, MandrillEvent *out_events, size_t max_events, uint32_t timeout_ms, size_t *out_count);
int32_t mandrill_runtime_submit_ping(MandrillRuntime *runtime, uint64_t op_id, uint64_t aux_id);
int32_t mandrill_runtime_memory_report(MandrillRuntime *runtime, MandrillMemoryStats *out_stats);
int32_t mandrill_runtime_last_error(MandrillRuntime *runtime, MandrillErrorDetail *out_detail);
int32_t mandrill_runtime_request_shutdown(MandrillRuntime *runtime);
int32_t mandrill_runtime_destroy(MandrillRuntime *runtime, MandrillShutdownReport *out_report);
int32_t mandrill_event_release_payload(MandrillRuntime *runtime, uint64_t resource_id);

#ifdef __cplusplus
}
#endif

#endif /* MANDRILL_RUNTIME_H */
