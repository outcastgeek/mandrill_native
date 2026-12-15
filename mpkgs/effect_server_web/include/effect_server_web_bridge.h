#ifndef EFFECT_SERVER_WEB_BRIDGE_H
#define EFFECT_SERVER_WEB_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Status codes matching Rust `WebStatus` and Mojo `effect_server_web/ffi.mojo`. */
enum EffectWebStatus {
    EFFECT_WEB_OK = 0,
    EFFECT_WEB_INVALID = 1,
    EFFECT_WEB_CONFIGURATION = 2,
    EFFECT_WEB_METADATA = 3,
    EFFECT_WEB_REJECTED = 4,
    EFFECT_WEB_MEMORY_NO_SLOT = 5,
    EFFECT_WEB_MEMORY_TOO_LARGE = 6,
    EFFECT_WEB_MEMORY_BUDGET = 7,
    EFFECT_WEB_MEMORY_CLOSED = 8,
    EFFECT_WEB_MEMORY_BUSY = 9,
    EFFECT_WEB_LOCALIZATION = 10,
    EFFECT_WEB_AVAILABILITY = 11,
    EFFECT_WEB_RESPONSE_LIMIT = 12,
    EFFECT_WEB_NATIVE_IO = 13,
    EFFECT_WEB_SQL_FAILED = 14,
    EFFECT_WEB_PROMETHEUS_FAILED = 15,
    EFFECT_WEB_UNSUPPORTED_FEATURE = 16,
    EFFECT_WEB_DEFECT = 17
};

/* Compression codec flags */
#define EFFECT_WEB_COMPRESS_GZIP    ((uint8_t)(1u << 0))
#define EFFECT_WEB_COMPRESS_BR      ((uint8_t)(1u << 1))
#define EFFECT_WEB_COMPRESS_DEFLATE ((uint8_t)(1u << 2))
#define EFFECT_WEB_COMPRESS_ZSTD    ((uint8_t)(1u << 3))

/* CSP Level 3 §4.2 128-bit hexadecimal ResponseNonce byte length */
#define EFFECT_WEB_HEX_NONCE_BYTES 32u

typedef struct EffectWebSlice {
    const uint8_t *data;
    size_t len;
} EffectWebSlice;

typedef struct EffectWebAllocatorVTable {
    void *ctx;
    uint8_t *(*allocate)(void *ctx, size_t size, size_t align, int32_t *out_status);
    void (*deallocate)(void *ctx, uint8_t *ptr, size_t size, size_t align);
    void (*drop_ctx)(void *ctx);
} EffectWebAllocatorVTable;

typedef struct EffectWebRegionUsage {
    size_t capacity_bytes;
    size_t active_bytes;
    size_t peak_bytes;
    size_t refusals;
} EffectWebRegionUsage;

typedef struct EffectWebAuthAdmissionConfig {
    uint32_t auth_max_in_flight;
    uint32_t auth_queue_limit;
} EffectWebAuthAdmissionConfig;

typedef struct EffectWebCapacities {
    uint32_t method_override_form_bytes;
    uint32_t method_override_form_fields;
    uint32_t prometheus_max_scrapes;
    uint32_t prometheus_output_bytes;
    uint32_t prometheus_collector_capacity;
    uint32_t prometheus_metric_name_bytes;
    uint32_t prometheus_body_frames;
    uint32_t prometheus_body_chunk_bytes;
    uint32_t prometheus_host_drain_timeout_ms;
    uint32_t prometheus_panic_message_bytes;
    uint32_t max_csp_header_bytes;
    uint32_t max_concurrent_requests;
    uint32_t diagnostics_concurrency;
    uint32_t sql_probe_concurrency;
    uint8_t prometheus_enabled;
    uint8_t pad0[3];
    uint32_t reserved_flags;
    uint32_t auth_max_in_flight;
    uint32_t auth_queue_limit;
} EffectWebCapacities;

typedef struct EffectWebPrometheusConfig {
    EffectWebSlice bind_addr;
    EffectWebSlice scrape_path;
    size_t max_scrapes;
    size_t max_output_bytes;
    size_t collector_capacity;
    size_t max_metric_name_bytes;
    size_t body_frames;
    size_t body_chunk_bytes;
    uint64_t host_drain_timeout_ms;
    size_t panic_message_bytes;
} EffectWebPrometheusConfig;

typedef struct EffectWebDemand {
    size_t min_total_segment_bytes;
    size_t required_alignment;
    size_t min_host_ext_bytes;
    size_t min_prometheus_out_bytes;
    size_t method_override_form_bytes;
    size_t prometheus_metrics_bytes;
    size_t hook_startup_recipe_frames;
    size_t hook_per_request_recipe_frames;
    size_t hook_recipe_frame_bytes;
    size_t hook_recipe_frame_align;
    size_t hook_work_frame_bytes;
    size_t hook_work_frame_align;
    size_t csp_response_header_bytes;
    size_t csp_response_header_pool_bytes;
    size_t auth_admission_bytes;
} EffectWebDemand;

typedef struct EffectWebSegmentBudget {
    size_t total_segment_bytes;
    size_t alignment;
    size_t host_ext_bytes;
    size_t prometheus_out_bytes;
} EffectWebSegmentBudget;

typedef struct EffectWebMemoryReport {
    size_t committed_bytes;
    size_t root_control_bytes;
    size_t partition_storage_bytes;
    EffectWebRegionUsage host_ext;
    EffectWebRegionUsage prometheus_out;
} EffectWebMemoryReport;

typedef struct EffectWebProcessDiagnostics {
    uint64_t user_cpu_micros;
    uint64_t system_cpu_micros;
    uint64_t peak_resident_bytes;
    uint64_t voluntary_ctx_switches;
    uint64_t involuntary_ctx_switches;
    uint64_t unix_timestamp_ms;
    uint32_t process_id;
    uint8_t cpu_available;
    uint8_t rss_available;
    uint8_t pad0[2];
} EffectWebProcessDiagnostics;

typedef struct EffectWebSqlSyncObservation {
    int64_t cdc_operations;
    uint64_t main_wal_bytes;
    uint64_t revert_wal_bytes;
    size_t network_sent_bytes;
    size_t network_received_bytes;
    int64_t last_pull_unix_seconds;
    int64_t last_push_unix_seconds;
    uint8_t has_last_pull;
    uint8_t has_last_push;
    uint8_t pad0[6];
} EffectWebSqlSyncObservation;

typedef struct EffectWebHeaderPair {
    EffectWebSlice name;
    EffectWebSlice value;
} EffectWebHeaderPair;

typedef struct EffectWebCspSource {
    EffectWebSlice value;
    uint8_t kind;
    uint8_t pad0[7];
} EffectWebCspSource;

typedef struct EffectWebCspDirective {
    const EffectWebCspSource *sources;
    size_t source_count;
    uint8_t directive_id;
    uint8_t pad0[7];
} EffectWebCspDirective;

typedef struct EffectWebSecurityConfig {
    EffectWebSlice static_prefix;
    EffectWebSlice static_directory;
    const EffectWebSlice *cors_origins;
    size_t cors_origin_count;
    const EffectWebSlice *cors_methods;
    size_t cors_method_count;
    const EffectWebSlice *cors_headers;
    size_t cors_header_count;
    const EffectWebSlice *cors_expose_headers;
    size_t cors_expose_header_count;
    uint64_t cors_max_age_seconds;
    size_t body_limit_bytes;
    const EffectWebSlice *trusted_peers;
    size_t trusted_peer_count;
    size_t trusted_max_hops;
    EffectWebSlice method_override_header;
    EffectWebSlice method_override_form_field;
    const EffectWebSlice *method_override_allowed;
    size_t method_override_allowed_count;
    size_t method_override_form_body_bytes;
    size_t method_override_form_max_fields;
    EffectWebSlice referrer_policy;
    EffectWebSlice frame_options;
    const EffectWebCspDirective *csp_directives;
    size_t csp_directive_count;
    uint64_t hsts_max_age_seconds;
    const EffectWebHeaderPair *custom_headers;
    size_t custom_header_count;
    uint8_t static_enabled;
    uint8_t static_append_index;
    uint8_t compression_flags;
    uint8_t cors_enabled;
    uint8_t cors_allow_any_origin;
    uint8_t cors_allow_credentials;
    uint8_t forwarding_enabled;
    uint8_t forwarding_standard_header;
    uint8_t nonce_enabled;
    uint8_t method_override_enabled;
    uint8_t browser_defaults_enabled;
    uint8_t csp_enabled;
    uint8_t csp_report_only;
    uint8_t hsts_enabled;
    uint8_t hsts_include_subdomains;
    uint8_t hsts_preload;
    EffectWebAuthAdmissionConfig auth_admission;
} EffectWebSecurityConfig;

typedef struct EffectWebBoundAddr {
    uint8_t ip_bytes[16];
    uint16_t port;
    uint8_t is_ipv6;
    uint8_t pad0;
} EffectWebBoundAddr;

typedef struct WebRuntimeHandle WebRuntimeHandle;
typedef struct WebPrometheusHost WebPrometheusHost;

int32_t effect_web_query_demand(
    const EffectWebCapacities *capacities,
    EffectWebDemand *out_demand
);

WebRuntimeHandle *effect_web_runtime_create(
    const EffectWebAllocatorVTable *vtable,
    const EffectWebCapacities *capacities,
    const EffectWebSegmentBudget *budget,
    int32_t *out_status
);

int32_t effect_web_memory_report(
    const WebRuntimeHandle *handle,
    EffectWebMemoryReport *out_report
);

void effect_web_runtime_destroy(WebRuntimeHandle *handle);

int32_t effect_web_install_asgi_hook(
    void *extensions_ptr,
    const EffectWebSecurityConfig *config
);

int32_t effect_web_install_asgi_hook_with_runtime(
    const WebRuntimeHandle *runtime,
    void *extensions_ptr,
    const EffectWebSecurityConfig *config
);

int32_t effect_web_csp_prepared_header_bytes(
    const EffectWebCspDirective *directives,
    size_t directive_count,
    size_t nonce_bytes,
    size_t *out_bytes
);

int32_t effect_web_ensure_otel_backend(
    const void *runtime_handle,
    void *extensions_ptr
);

int32_t effect_web_diagnostics_process(
    const WebRuntimeHandle *runtime,
    EffectWebProcessDiagnostics *out_diag
);

WebPrometheusHost *effect_web_prometheus_start(
    const WebRuntimeHandle *runtime,
    const void *shared_tokio,
    const EffectWebPrometheusConfig *config,
    EffectWebBoundAddr *out_bound_addr,
    int32_t *out_status
);

int32_t effect_web_prometheus_inc_counter(
    const WebPrometheusHost *host,
    const EffectWebSlice *name,
    const EffectWebSlice *help,
    uint64_t delta
);

int32_t effect_web_prometheus_set_gauge(
    const WebPrometheusHost *host,
    const EffectWebSlice *name,
    const EffectWebSlice *help,
    double value
);

int32_t effect_web_prometheus_observe_histogram(
    const WebPrometheusHost *host,
    const EffectWebSlice *name,
    const EffectWebSlice *help,
    double value
);

void effect_web_prometheus_stop(WebPrometheusHost *host);
void effect_web_prometheus_destroy(WebPrometheusHost *host);

int32_t effect_web_sql_readiness(
    const WebRuntimeHandle *runtime,
    const void *shared_tokio,
    const void *sql_client_ptr,
    uint8_t *out_ready
);

int32_t effect_web_sql_readiness_kernel(
    const WebRuntimeHandle *runtime,
    const void *shared_tokio,
    const void *sql_kernel_ptr,
    uint8_t *out_ready
);

int32_t effect_web_sql_sync_observation(
    const WebRuntimeHandle *runtime,
    const void *shared_tokio,
    const void *sql_client_ptr,
    EffectWebSqlSyncObservation *out_obs
);

#ifdef __cplusplus
}
#endif

#endif /* EFFECT_SERVER_WEB_BRIDGE_H */
