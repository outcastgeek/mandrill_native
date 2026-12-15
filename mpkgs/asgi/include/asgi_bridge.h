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
