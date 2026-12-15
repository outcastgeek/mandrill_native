#ifndef ASGI_BRIDGE_H
#define ASGI_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum AsgiStatus {
    ASGI_OK = 0,
    ASGI_PENDING = 1,
    ASGI_ERR_INVALID = 2,
    ASGI_ERR_MEMORY_NO_SLOT = 3,
    ASGI_ERR_MEMORY_TOO_LARGE = 4,
    ASGI_ERR_MEMORY_BUDGET = 5,
    ASGI_ERR_MEMORY_CLOSED = 6,
    ASGI_ERR_MEMORY_BUSY = 7,
    ASGI_ERR_DISCONNECTED = 8,
    ASGI_ERR_PROTOCOL = 9,
    ASGI_ERR_OUTPUT_LIMIT = 10,
    ASGI_ERR_CANCELLED = 11,
    ASGI_ERR_DEFECT = 12,
    ASGI_ERR_CONFIG = 13,
    ASGI_DONE_QUICK_REPLY = 14
} AsgiStatus;

#define ASGI_QUICK_BODY_NONE       0
#define ASGI_QUICK_BODY_STATIC     1
#define ASGI_QUICK_BODY_MOJO_OWNED 2
#define ASGI_QUICK_MAX_HEADERS     16

typedef enum AsgiScopeKind {
    ASGI_SCOPE_HTTP = 1,
    ASGI_SCOPE_WEBSOCKET = 2,
    ASGI_SCOPE_LIFESPAN = 3
} AsgiScopeKind;

typedef enum AsgiEventKind {
    ASGI_EVENT_NONE = 0,
    ASGI_EVENT_HTTP_REQUEST = 1,
    ASGI_EVENT_HTTP_DISCONNECT = 2,
    ASGI_EVENT_WS_CONNECT = 3,
    ASGI_EVENT_WS_RECEIVE_BYTES = 4,
    ASGI_EVENT_WS_RECEIVE_TEXT = 5,
    ASGI_EVENT_WS_DISCONNECT = 6,
    ASGI_EVENT_LIFESPAN_STARTUP = 7,
    ASGI_EVENT_LIFESPAN_SHUTDOWN = 8
} AsgiEventKind;

typedef enum AsgiLifespanReplyKind {
    ASGI_LIFESPAN_STARTUP_COMPLETE = 1,
    ASGI_LIFESPAN_STARTUP_FAILED = 2,
    ASGI_LIFESPAN_SHUTDOWN_COMPLETE = 3,
    ASGI_LIFESPAN_SHUTDOWN_FAILED = 4
} AsgiLifespanReplyKind;

typedef struct AsgiSlice {
    const uint8_t *data;
    size_t len;
} AsgiSlice;

/* 1) Consumer Mojo dedicated RustServerSegment -> Rust MemoryPlan::prepare_in */
typedef uint8_t *(*AsgiAllocFn)(void *ctx, size_t size, size_t align, int32_t *out_err);
typedef void (*AsgiDeallocFn)(void *ctx, uint8_t *ptr, size_t size, size_t align);
typedef void (*AsgiDropCtxFn)(void *ctx);

typedef struct AsgiAllocatorVTable {
    void *ctx;
    AsgiAllocFn allocate;
    AsgiDeallocFn deallocate;
    AsgiDropCtxFn drop_ctx;
} AsgiAllocatorVTable;

/* 2) Caller-explicit Tokio & Host capacities (ZERO library defaults) */
typedef struct AsgiTokioConfig {
    uint32_t worker_threads;
    uint32_t max_blocking_threads;
    uint32_t task_admission_limit;
    uint32_t blocking_admission_limit;
    uint32_t prepared_timers;
    uint8_t install_os_signal_cancel; /* 1=wire SIGINT/SIGTERM into host Cancellation */
    uint8_t _pad[3];
    uint32_t diag_entries;
    uint32_t diag_messages;
    uint32_t diag_bytes_per_message;
    uint32_t diag_snapshots;
} AsgiTokioConfig;

typedef struct AsgiHostCapacities {
    uint32_t max_connections;
    uint32_t max_concurrent_requests;
    uint32_t max_queued_requests;
    uint32_t queue_wait_ms;
    uint32_t body_frames_per_request;
    uint32_t max_body_chunk_bytes;
    uint32_t native_byte_buffers;
    uint32_t native_bytes_per_buffer;
    uint32_t max_response_header_fields;
    uint32_t max_response_header_bytes;
    uint32_t max_ws_connections;
    uint32_t ws_max_message_bytes;
    uint32_t ws_read_buffer_bytes;
    uint32_t ws_write_buffer_bytes;
    uint32_t ws_max_write_buffer_bytes;
    uint32_t ws_max_frame_bytes;
    uint32_t max_scope_extensions;
    uint32_t drain_timeout_ms;
    uint32_t http1_header_timeout_ms;
    uint32_t idle_timeout_ms;
    uint8_t protocols;           /* 1=HTTP1, 2=HTTP2, 3=HTTP1+2 */
    uint8_t enable_websockets;
    uint8_t enable_lifespan;
    uint8_t _pad;
} AsgiHostCapacities;

/* Exact lower-bound demand queried from untouched crates/effect_server & effect_tokio */
typedef struct AsgiRustDemand {
    size_t min_total_bytes;
    size_t required_alignment;
    size_t min_host_meta_bytes;
    size_t min_tokio_bytes;
    size_t min_requests_bytes;
    size_t min_bodies_bytes;
    size_t min_websocket_bytes;
    size_t min_bridge_bytes;
} AsgiRustDemand;

/* Consumer-assigned dedicated segment & disjoint sub-partition caps (e.g. 128 MB split).
 * Every field MUST be >= the corresponding AsgiRustDemand floor; idle bytes in one
 * partition NEVER satisfy allocations in another partition. */
typedef struct AsgiRustSegmentBudget {
    size_t total_segment_bytes;
    size_t alignment;
    size_t host_meta_bytes;
    size_t tokio_bytes;
    size_t requests_bytes;
    size_t bodies_bytes;
    size_t websocket_bytes;
    size_t bridge_bytes;
    size_t optional_process_bytes; /* 0 unless consumer exe opts into rust_program_allocator */
} AsgiRustSegmentBudget;

typedef struct AsgiRegionUsage {
    size_t capacity_bytes;
    size_t active_bytes;
    size_t peak_bytes;
    size_t refusals;
} AsgiRegionUsage;

typedef struct AsgiRustMemoryReport {
    size_t committed_bytes;
    size_t root_control_bytes;
    size_t partition_storage_bytes;
    AsgiRegionUsage host_meta;
    AsgiRegionUsage tokio;
    AsgiRegionUsage requests;
    AsgiRegionUsage bodies;
    AsgiRegionUsage websocket;
    AsgiRegionUsage bridge;
    AsgiRegionUsage process;
} AsgiRustMemoryReport;

int32_t asgi_rust_demand(
    const AsgiTokioConfig *tokio_cfg,
    const AsgiHostCapacities *cap,
    AsgiRustDemand *out_demand
);

/* 3) Zero-copy Mojo AsgiPayloadSegment owned bytes -> Rust bytes::Bytes::from_owner */
typedef struct AsgiMojoOwnedBytes {
    const uint8_t *data;
    size_t len;
    void *owner_ctx;
    AsgiDropCtxFn release_fn;
} AsgiMojoOwnedBytes;

/* 4) Zero-copy Rust host.bodies / asgi.bridge lease -> Mojo AsgiBytes */
typedef struct AsgiForeignBytes {
    const uint8_t *data;
    size_t len;
    void *lease_handle;
} AsgiForeignBytes;

/* 5) Cross-runtime wake callback (Mojo ReturnWaker <-> Rust std::task::Waker) */
typedef void (*AsgiWakeFn)(void *wake_ctx);

typedef struct AsgiHeaderPair {
    AsgiSlice name;
    AsgiSlice value;
} AsgiHeaderPair;

typedef struct AsgiExtensionEntry {
    uint64_t extension_id;
    AsgiSlice data;
    void *opaque_handle;
} AsgiExtensionEntry;

/* 5b) Stack-allocated single-shot HTTP quick reply (1 FFI crossing, 0 bridge heap allocs) */
typedef struct AsgiQuickReply {
    uint16_t status;
    uint8_t body_kind;
    uint8_t header_count;
    uint32_t _pad;
    AsgiHeaderPair headers[16];
    AsgiSlice static_body;
    AsgiMojoOwnedBytes owned_body;
} AsgiQuickReply;

/* 5c) Request-lifetime zero-copy Scope header view (passed directly into vtable.start / fast_sync) */
typedef struct AsgiScopeHeaderView {
    uint8_t kind;
    uint8_t http_version_code;
    uint8_t is_tls;
    uint8_t _pad;
    uint16_t client_port;
    uint16_t server_port;
    AsgiSlice method;
    AsgiSlice scheme;
    AsgiSlice path;
    AsgiSlice raw_path;
    AsgiSlice root_path;
    AsgiSlice query_string;
    AsgiSlice client_host;
    AsgiSlice server_host;
    size_t header_count;
    size_t extension_count;
} AsgiScopeHeaderView;

/* 6) Monomorphized Mojo Effect driver vtable */
typedef int32_t (*AsgiAppStartFn)(
    void *app_ctx,
    void *rust_invocation,
    uint8_t scope_kind,
    const AsgiScopeHeaderView *scope_view,
    void *rust_wake_ctx,
    AsgiWakeFn rust_wake_fn,
    AsgiQuickReply *out_quick_reply,
    void **out_mojo_driver
);
/* Optional synchronous fast-path invoked BEFORE allocating HttpInvocation/WakeBridge/MojoEffectFuture.
 * Returns ASGI_DONE_QUICK_REPLY when out_quick_reply was populated synchronously, or ASGI_PENDING to
 * fall through to the full async Effect vtable.start path. */
typedef int32_t (*AsgiAppFastSyncFn)(
    void *app_ctx,
    void *rust_invocation,
    const AsgiScopeHeaderView *scope_view,
    AsgiQuickReply *out_quick_reply
);
typedef int32_t (*AsgiDriverPollFn)(void *mojo_driver);
typedef void (*AsgiDriverCancelFn)(void *mojo_driver);
typedef void (*AsgiDriverDestroyFn)(void *mojo_driver);
typedef void (*AsgiDriverInstallWakerFn)(
    void *mojo_driver,
    void *rust_wake_ctx,
    AsgiWakeFn rust_wake_fn
);

typedef struct AsgiAppVTable {
    void *app_ctx;
    AsgiAppStartFn start;
    AsgiDriverPollFn poll;
    AsgiDriverCancelFn cancel;
    AsgiDriverDestroyFn destroy;
    AsgiAppFastSyncFn fast_sync; /* nullable */
} AsgiAppVTable;

/* 7) Caller-owned effect_tokio runtime + dedicated Rust memory root (lives in R) */
typedef struct AsgiRustRuntime AsgiRustRuntime;

AsgiRustRuntime *asgi_tokio_runtime_create(
    const AsgiAllocatorVTable *rust_segment_allocator,
    const AsgiRustSegmentBudget *budget,
    const AsgiTokioConfig *tokio_cfg,
    int32_t *out_status
);
int32_t asgi_tokio_runtime_memory_report(
    const AsgiRustRuntime *rt,
    AsgiRustMemoryReport *out_report
);
void asgi_tokio_runtime_request_cancel(AsgiRustRuntime *rt);
int32_t asgi_tokio_runtime_is_cancelled(const AsgiRustRuntime *rt);
void asgi_tokio_runtime_destroy(AsgiRustRuntime *rt);

/* Drive ANY outer Mojo Effect[A, E, R] on effect_tokio::RuntimeOwner::block_on (0% idle CPU) */
int32_t asgi_run_mojo_effect_blocking(
    AsgiRustRuntime *rt,
    void *mojo_driver,
    AsgiDriverPollFn poll_fn,
    AsgiDriverCancelFn cancel_fn,
    AsgiDriverDestroyFn destroy_fn,
    AsgiDriverInstallWakerFn install_waker_fn
);

/* Optional effect_tokio timer & blocking bridges exposed into Mojo Effect[A, E, R] */
typedef struct AsgiRustTimer AsgiRustTimer;
AsgiRustTimer *asgi_tokio_sleep_start(
    AsgiRustRuntime *rt,
    uint64_t duration_ms,
    void *mojo_wake_ctx,
    AsgiWakeFn mojo_wake_fn,
    int32_t *out_status
);
int32_t asgi_tokio_sleep_poll(AsgiRustTimer *timer);
void asgi_tokio_sleep_cancel(AsgiRustTimer *timer);
void asgi_tokio_sleep_destroy(AsgiRustTimer *timer);

typedef int32_t (*AsgiBlockingJobFn)(void *job_ctx);
typedef struct AsgiRustBlocking AsgiRustBlocking;
AsgiRustBlocking *asgi_tokio_blocking_start(
    AsgiRustRuntime *rt,
    void *job_ctx,
    AsgiBlockingJobFn job_fn,
    void *mojo_wake_ctx,
    AsgiWakeFn mojo_wake_fn,
    int32_t *out_status
);
int32_t asgi_tokio_blocking_poll(AsgiRustBlocking *job, int32_t *out_job_result);
void asgi_tokio_blocking_destroy(AsgiRustBlocking *job);

/* 8) Non-blocking with_host lifecycle (backed by effect::owned_run + PreparedServer::with_host) */
typedef struct AsgiRustHost AsgiRustHost;

typedef struct AsgiBoundAddr {
    uint8_t ip_bytes[64];
    size_t ip_len;
    uint16_t port;
    uint16_t _pad[3];
} AsgiBoundAddr;

/* Optional Rust-side extension hook registry handle (opaque, zero changes to mpkgs/asgi) */
typedef struct AsgiExtensionList AsgiExtensionList;
AsgiExtensionList *asgi_extensions_new(void);
void asgi_extensions_add_demo_tag(
    AsgiExtensionList *list,
    uint64_t extension_id,
    const AsgiSlice *header_name,
    const AsgiSlice *static_tag
);
void asgi_extensions_destroy(AsgiExtensionList *list);

AsgiRustHost *asgi_host_start(
    AsgiRustRuntime *rt,
    const AsgiHostCapacities *capacities,
    const AsgiAppVTable *app,
    const AsgiSlice *bind_addr,
    const AsgiSlice *root_path,
    const AsgiExtensionList *extensions,
    void *mojo_wake_ctx,
    AsgiWakeFn mojo_wake_fn,
    int32_t *out_status
);
int32_t asgi_host_poll_ready(AsgiRustHost *host, AsgiBoundAddr *out_addr);
void asgi_host_request_shutdown(AsgiRustHost *host);
int32_t asgi_host_poll_shutdown(
    AsgiRustHost *host,
    void *mojo_wake_ctx,
    AsgiWakeFn mojo_wake_fn
);
void asgi_host_destroy(AsgiRustHost *host);

/* 9) Request-lifetime zero-copy Scope inspection (capture-safe: request lives until driver settles) */
int32_t asgi_invocation_scope_info(void *rust_invocation, AsgiScopeHeaderView *out_info);
int32_t asgi_invocation_header_at(void *rust_invocation, size_t idx, AsgiHeaderPair *out_pair);
int32_t asgi_invocation_extension_find(
    void *rust_invocation,
    uint64_t extension_id,
    AsgiExtensionEntry *out_entry
);
int32_t asgi_invocation_is_committed(void *rust_invocation);

/* 10) ASGI receive/send & single-shot fast-path operations */
typedef struct AsgiReceiveEvent {
    uint8_t kind;
    uint8_t more_body;
    uint16_t close_code;
    uint32_t _pad;
    AsgiForeignBytes payload;
} AsgiReceiveEvent;

int32_t asgi_bridge_try_receive(void *rust_invocation, AsgiReceiveEvent *out_event);
int32_t asgi_bridge_send_http_start(
    void *rust_invocation,
    uint16_t status,
    const AsgiHeaderPair *headers,
    size_t header_count,
    uint8_t has_trailers
);
int32_t asgi_bridge_send_http_body_owned(
    void *rust_invocation,
    const AsgiMojoOwnedBytes *bytes,
    uint8_t more_body
);
int32_t asgi_bridge_send_http_body_static(
    void *rust_invocation,
    const AsgiSlice *static_bytes,
    uint8_t more_body
);
int32_t asgi_bridge_send_http_body_foreign(
    void *rust_invocation,
    const AsgiForeignBytes *foreign_bytes,
    uint8_t more_body
);
int32_t asgi_bridge_send_http_trailers(
    void *rust_invocation,
    const AsgiHeaderPair *headers,
    size_t header_count,
    uint8_t more_trailers
);
/* Atomic single-shot fast path: validates headers + commits 0-copy final body in 1 FFI call */
int32_t asgi_bridge_send_http_complete_owned(
    void *rust_invocation,
    uint16_t status,
    const AsgiHeaderPair *headers,
    size_t header_count,
    const AsgiMojoOwnedBytes *bytes
);
int32_t asgi_bridge_send_http_complete_static(
    void *rust_invocation,
    uint16_t status,
    const AsgiHeaderPair *headers,
    size_t header_count,
    const AsgiSlice *static_bytes
);
int32_t asgi_bridge_send_ws_accept(
    void *rust_invocation,
    const AsgiSlice *subprotocol,
    const AsgiHeaderPair *headers,
    size_t header_count
);
int32_t asgi_bridge_send_ws_frame_owned(
    void *rust_invocation,
    uint8_t is_text,
    const AsgiMojoOwnedBytes *bytes
);
int32_t asgi_bridge_send_ws_frame_static(
    void *rust_invocation,
    uint8_t is_text,
    const AsgiSlice *static_bytes
);
int32_t asgi_bridge_send_ws_frame_foreign(
    void *rust_invocation,
    uint8_t is_text,
    const AsgiForeignBytes *foreign_bytes
);
int32_t asgi_bridge_send_ws_close(void *rust_invocation, uint16_t code, const AsgiSlice *reason);
int32_t asgi_bridge_send_lifespan(void *rust_invocation, uint8_t event_kind, const AsgiSlice *message);
void asgi_foreign_bytes_release(void *lease_handle);

/* 10b) Phase 0A: Typed Reversible Routing (effect_server::Route / Router) */
#define ASGI_METHOD_GET               (1u << 0)
#define ASGI_METHOD_HEAD              (1u << 1)
#define ASGI_METHOD_POST              (1u << 2)
#define ASGI_METHOD_PUT               (1u << 3)
#define ASGI_METHOD_DELETE            (1u << 4)
#define ASGI_METHOD_PATCH             (1u << 5)
#define ASGI_METHOD_OPTIONS           (1u << 6)
#define ASGI_METHOD_TRACE             (1u << 7)
#define ASGI_METHOD_CONNECT           (1u << 8)
#define ASGI_METHOD_ALL_STANDARD_MASK ((1u << 9) - 1u)

#define ASGI_ROUTE_SEG_LITERAL          0
#define ASGI_ROUTE_SEG_SEGMENT          1
#define ASGI_ROUTE_SEG_CAPTURE          2
#define ASGI_ROUTE_SEG_OPTIONAL_CAPTURE 3
#define ASGI_ROUTE_SEG_DEFAULT_CAPTURE  4
#define ASGI_ROUTE_SEG_CATCH_ALL        5

#define ASGI_ROUTE_SCALAR_STRING      0
#define ASGI_ROUTE_SCALAR_U64         1
#define ASGI_ROUTE_SCALAR_I64         2
#define ASGI_ROUTE_SCALAR_UUID        3
#define ASGI_ROUTE_SCALAR_NON_EMPTY   4
#define ASGI_ROUTE_SCALAR_ASCII_ALNUM 5

#define ASGI_TEXT_UNIT_BYTES   0
#define ASGI_TEXT_UNIT_SCALARS 1

#define ASGI_FIELD_SOURCE_QUERY  0
#define ASGI_FIELD_SOURCE_HEADER 1
#define ASGI_FIELD_SOURCE_COOKIE 2

#define ASGI_FIELD_REQUIRED 0
#define ASGI_FIELD_OPTIONAL 1
#define ASGI_FIELD_MANY     2
#define ASGI_FIELD_NONEMPTY 3
#define ASGI_FIELD_FLAG     4

#define ASGI_INPUT_ERR_NONE                 0
#define ASGI_INPUT_ERR_MISSING              1
#define ASGI_INPUT_ERR_DUPLICATE            2
#define ASGI_INPUT_ERR_INVALID              3
#define ASGI_INPUT_ERR_LIMIT                4
#define ASGI_INPUT_ERR_BODY_CLAIMED         5
#define ASGI_INPUT_ERR_FORM_POLICY_CONFLICT 6
#define ASGI_INPUT_ERR_MULTIPART            7
#define ASGI_INPUT_ERR_DISCONNECTED         8
#define ASGI_INPUT_ERR_MEMORY               9
#define ASGI_INPUT_ERR_CONFIG               10

#define ASGI_MULTIPART_EVT_NONE       0
#define ASGI_MULTIPART_EVT_PART_START 1
#define ASGI_MULTIPART_EVT_CHUNK      2
#define ASGI_MULTIPART_EVT_PART_END   3
#define ASGI_MULTIPART_EVT_EOF        4

#define ASGI_COND_PROCEED             0
#define ASGI_COND_NOT_MODIFIED        1
#define ASGI_COND_PRECONDITION_FAILED 2

#define ASGI_SAMESITE_UNSET  0
#define ASGI_SAMESITE_LAX    1
#define ASGI_SAMESITE_STRICT 2
#define ASGI_SAMESITE_NONE   3

typedef struct CAsgiRouteSegment {
    uint8_t kind;
    uint8_t scalar_kind;
    uint8_t _pad[6];
    AsgiSlice text;
    AsgiSlice pattern;
    AsgiSlice default_val;
} CAsgiRouteSegment;

typedef struct CAsgiRouteSpec {
    uint32_t route_id;
    uint32_t method_mask;
    const CAsgiRouteSegment *segments;
    size_t segment_count;
    const AsgiSlice *custom_methods;
    size_t custom_method_count;
    AsgiSlice name;
    AsgiSlice authorization;
    uint8_t allow_anonymous;
    uint8_t _pad[7];
} CAsgiRouteSpec;

typedef struct CAsgiParamPair {
    AsgiSlice name;
    AsgiSlice value;
} CAsgiParamPair;

typedef struct AsgiRouteTable AsgiRouteTable;
AsgiRouteTable *asgi_route_table_new(uint8_t enable_asgi_fallback);
int32_t asgi_route_table_add(AsgiRouteTable *table, const CAsgiRouteSpec *spec);
size_t asgi_route_table_count(const AsgiRouteTable *table);
void asgi_route_table_destroy(AsgiRouteTable *table);
int32_t asgi_extensions_set_route_table(AsgiExtensionList *list, const AsgiRouteTable *table);
int32_t asgi_route_build_path(
    const AsgiRouteTable *table,
    uint32_t route_id,
    const CAsgiParamPair *params_ptr,
    size_t params_len,
    uint8_t *out_ptr,
    size_t out_cap,
    size_t *out_len
);
int32_t asgi_invocation_path_capture(
    void *rust_invocation,
    const AsgiSlice *name,
    uint8_t *out_ptr,
    size_t out_cap,
    size_t *out_len
);

/* 10c) Phase 0A: Structured Form, Field & Streaming Multipart */
typedef struct CAsgiFormPolicy {
    size_t max_body_bytes;
    size_t max_fields;
    size_t max_values_per_field;
    size_t max_value_len;
    uint8_t text_unit;
    uint8_t reject_raw_semicolons;
    uint8_t _pad[6];
} CAsgiFormPolicy;

typedef struct CAsgiMultipartPolicy {
    size_t max_body_bytes;
    size_t max_part_bytes;
    size_t max_header_bytes;
    size_t max_headers;
    size_t max_parts;
    size_t max_field_bytes;
    size_t memory_bytes;
} CAsgiMultipartPolicy;

typedef struct CAsgiAccountedMultipartPolicy {
    CAsgiMultipartPolicy multipart;
    size_t max_fields;
    size_t max_values_per_field;
    size_t max_value_bytes;
    size_t file_memory_bytes;
} CAsgiAccountedMultipartPolicy;

typedef struct CAsgiMultipartPartInfo {
    uint8_t has_name;
    uint8_t has_file_name;
    uint8_t _pad[6];
    AsgiSlice name;
    AsgiSlice file_name;
} CAsgiMultipartPartInfo;

typedef struct MultipartStreamHandle MultipartStreamHandle;

int32_t asgi_form_prepared_storage_bytes(const CAsgiFormPolicy *policy, size_t *out_bytes);
int32_t asgi_bridge_decode_url_encoded(
    const AsgiSlice *encoded,
    uint8_t reject_raw_semicolons,
    uint8_t *out_ptr,
    size_t out_cap,
    size_t *out_len,
    uint8_t *out_detail
);
int32_t asgi_bridge_extract_field(
    void *rust_invocation,
    uint8_t source_code,
    uint8_t cardinality_code,
    const AsgiSlice *name,
    size_t max_count,
    size_t max_len,
    uint8_t text_unit_code,
    uint8_t *out_ptr,
    size_t out_cap,
    size_t *out_len,
    uint8_t *out_present,
    uint8_t *out_detail
);
int32_t asgi_bridge_read_form(
    void *rust_invocation,
    const CAsgiFormPolicy *policy,
    uint8_t *out_ptr,
    size_t out_cap,
    size_t *out_len,
    uint8_t *out_detail
);
int32_t asgi_bridge_read_accounted_multipart_fields(
    void *rust_invocation,
    const CAsgiAccountedMultipartPolicy *policy,
    uint8_t *out_ptr,
    size_t out_cap,
    size_t *out_len,
    uint8_t *out_detail
);
MultipartStreamHandle *asgi_bridge_multipart_open(
    void *rust_invocation,
    const CAsgiMultipartPolicy *policy,
    int32_t *out_status,
    uint8_t *out_detail
);
int32_t asgi_bridge_multipart_poll_open(MultipartStreamHandle *reader, uint8_t *out_detail);
int32_t asgi_bridge_multipart_next_part(
    MultipartStreamHandle *reader,
    uint8_t *out_has_part,
    CAsgiMultipartPartInfo *out_info,
    uint8_t *out_detail
);
int32_t asgi_bridge_multipart_read_chunk(
    MultipartStreamHandle *reader,
    uint8_t *out_has_chunk,
    AsgiForeignBytes *out_chunk,
    uint8_t *out_detail
);
int32_t asgi_bridge_multipart_finish_part(MultipartStreamHandle *reader, uint8_t *out_detail);
void asgi_bridge_multipart_close(MultipartStreamHandle *reader);

/* 10d) Phase 0A: Validators, Content Negotiation, Cookies, RFC 9457 Problems, File Range & SSE */
typedef struct CAsgiValidators {
    uint8_t exists;
    uint8_t has_etag;
    uint8_t has_last_modified;
    uint8_t _pad[5];
    AsgiSlice etag;
    int64_t last_modified_unix_secs;
} CAsgiValidators;

typedef struct CAsgiMediaOffer {
    AsgiSlice media;
    AsgiSlice language;
} CAsgiMediaOffer;

typedef struct CAsgiCookieSpec {
    AsgiSlice name;
    AsgiSlice value;
    AsgiSlice path;
    AsgiSlice domain;
    int64_t max_age_secs;
    int64_t expires_unix_secs;
    uint8_t has_max_age;
    uint8_t has_expires;
    uint8_t secure;
    uint8_t http_only;
    uint8_t partitioned;
    uint8_t same_site;
    uint8_t is_deletion;
    uint8_t _pad;
} CAsgiCookieSpec;

typedef struct CAsgiProblemSpec {
    uint16_t status;
    uint8_t has_detail;
    uint8_t has_instance;
    uint32_t _pad;
    AsgiSlice type_uri;
    AsgiSlice title;
    AsgiSlice detail;
    AsgiSlice instance;
} CAsgiProblemSpec;

typedef struct CAsgiValidationErrorEntry {
    AsgiSlice field;
    AsgiSlice message;
} CAsgiValidationErrorEntry;

typedef struct CAsgiValidationProblemSpec {
    uint16_t status;
    uint16_t _pad[3];
    AsgiSlice title;
    const CAsgiValidationErrorEntry *entries;
    size_t entry_count;
} CAsgiValidationProblemSpec;

typedef struct CAsgiSsePolicy {
    size_t frame_bytes;
    size_t cursor_bytes;
} CAsgiSsePolicy;

typedef struct CAsgiSseRecord {
    uint8_t has_event;
    uint8_t has_id;
    uint8_t has_retry;
    uint8_t _pad[5];
    uint64_t retry_ms;
    AsgiSlice event;
    AsgiSlice id;
    AsgiSlice data;
} CAsgiSseRecord;

typedef struct CAsgiFileRangeSpec {
    AsgiSlice path;
    AsgiSlice content_type;
    const AsgiHeaderPair *headers;
    size_t header_count;
    const CAsgiValidators *validators;
} CAsgiFileRangeSpec;

int32_t asgi_bridge_evaluate_validators(
    void *rust_invocation,
    const CAsgiValidators *validators,
    uint8_t *out_outcome,
    uint8_t *out_etag_ptr,
    size_t out_etag_cap,
    size_t *out_etag_len,
    uint8_t *out_last_mod_ptr,
    size_t out_last_mod_cap,
    size_t *out_last_mod_len,
    uint8_t *out_detail
);
int32_t asgi_bridge_evaluate_validators_raw(
    const AsgiSlice *method,
    const AsgiHeaderPair *headers,
    size_t header_count,
    const CAsgiValidators *validators,
    uint8_t *out_outcome,
    uint8_t *out_etag_ptr,
    size_t out_etag_cap,
    size_t *out_etag_len,
    uint8_t *out_last_mod_ptr,
    size_t out_last_mod_cap,
    size_t *out_last_mod_len,
    uint8_t *out_detail
);
int32_t asgi_bridge_negotiate_accept(
    void *rust_invocation,
    const CAsgiMediaOffer *offers,
    size_t offers_len,
    uint8_t *out_matched,
    size_t *out_selected_idx,
    uint8_t *out_detail
);
int32_t asgi_bridge_negotiate_accept_headers(
    const AsgiHeaderPair *headers,
    size_t header_count,
    const CAsgiMediaOffer *offers,
    size_t offers_len,
    uint8_t *out_matched,
    size_t *out_selected_idx,
    uint8_t *out_detail
);
int32_t asgi_bridge_validate_media_type(const AsgiSlice *media, uint8_t *out_detail);
int32_t asgi_bridge_format_cookie(
    const CAsgiCookieSpec *spec,
    uint8_t *out_ptr,
    size_t out_cap,
    size_t *out_len
);
int32_t asgi_bridge_render_problem(
    const CAsgiProblemSpec *spec,
    uint8_t *out_ptr,
    size_t out_cap,
    size_t *out_len
);
int32_t asgi_bridge_render_validation_problem(
    const CAsgiValidationProblemSpec *spec,
    uint8_t *out_ptr,
    size_t out_cap,
    size_t *out_len
);
int32_t asgi_bridge_send_file_range(void *rust_invocation, const CAsgiFileRangeSpec *spec);
int32_t asgi_bridge_sse_cursor(
    void *rust_invocation,
    const CAsgiSsePolicy *policy,
    uint8_t *out_ptr,
    size_t out_cap,
    size_t *out_len,
    uint8_t *out_present,
    uint8_t *out_detail
);
int32_t asgi_bridge_encode_sse_record(
    const CAsgiSseRecord *record,
    const CAsgiSsePolicy *policy,
    uint8_t *out_ptr,
    size_t out_cap,
    size_t *out_len,
    uint8_t *out_detail
);
int32_t asgi_bridge_send_http_sse(
    void *rust_invocation,
    const CAsgiSseRecord *record,
    const CAsgiSsePolicy *policy,
    uint8_t more_body,
    uint8_t *out_detail
);

/* 11) Optional executable-root ProgramAllocator shim (libasgi_rust_program_allocator.a)
 * NEVER linked by library artifacts; only final consumer executables link it. */
typedef struct AsgiProgramAllocatorUsage {
    size_t allocation_calls;
    size_t refused_calls;
    size_t deallocation_calls;
    size_t live_payload_bytes;
    size_t high_water_payload_bytes;
    size_t bootstrap_reserved_bytes;
    size_t process_reserved_bytes;
} AsgiProgramAllocatorUsage;

int32_t asgi_activate_rust_global_allocator(
    const AsgiAllocatorVTable *vtable,
    size_t total_bytes,
    size_t alignment
);
int32_t asgi_rust_global_allocator_usage(AsgiProgramAllocatorUsage *out_usage);
/* Available when libasgi_rust_program_allocator.a is built with `--features aws-lc-allocator`. */
int32_t asgi_install_aws_lc_on_active_allocator(void);

#ifdef __cplusplus
}
#endif
#endif
