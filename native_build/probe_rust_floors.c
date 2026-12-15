/* Build-time C11 probe querying exact Rust `.a` baseline memory floors directly
 * through all 6 authoritative C-ABI bridge headers and emitting `mer_rust_floors.mojo`.
 *
 * Zero duplicated struct layouts, zero arbitrary byte cushions, zero silent clamps. */
#include <errno.h>
#include <inttypes.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "asgi_bridge.h"
#include "effect_tracing_bridge.h"
#include "effect_otel_bridge.h"
#include "effect_sql_bridge.h"

/* Both `effect_sql_bridge.h` and `effect_server_identity_bridge.h` declare the shared
 * `mojo_effect_bridge` base typedefs without a common include guard. Scope those 8
 * identifiers around the identity header so both authoritative headers coexist in one
 * ISO C11 translation unit without modifying either header. */
#define MojoSlice            identity_hdr_MojoSlice
#define MojoAllocFn          identity_hdr_MojoAllocFn
#define MojoDeallocFn        identity_hdr_MojoDeallocFn
#define MojoDropCtxFn        identity_hdr_MojoDropCtxFn
#define MojoWakeFn           identity_hdr_MojoWakeFn
#define MojoAllocatorVTable  identity_hdr_MojoAllocatorVTable
#define MojoRegionUsage      identity_hdr_MojoRegionUsage
#define SharedTokioHandle    identity_hdr_SharedTokioHandle
#include "effect_server_identity_bridge.h"
#undef SharedTokioHandle
#undef MojoRegionUsage
#undef MojoAllocatorVTable
#undef MojoWakeFn
#undef MojoDropCtxFn
#undef MojoDeallocFn
#undef MojoAllocFn
#undef MojoSlice

#include "effect_server_web_bridge.h"

/* Authoritative protocol & bridge validator constants (ZERO arbitrary cushions): */
/* mpkgs/asgi/include/asgi_bridge.h:112 (`1=HTTP1, 2=HTTP2, 3=HTTP1+2`). */
#define PROBE_ASGI_PROTO_HTTP1_AND_HTTP2     ((uint8_t)3u)
/* mpkgs/asgi/rust/src/tokio_runtime.rs / mojo_effect_bridge::tokio_runtime::MIN_WORKER_THREADS. */
#define PROBE_TOKIO_MIN_WORKER_THREADS       2u
/* 1 connection + 1 request + 1 lifespan + 1 host task. */
#define PROBE_ASGI_MIN_TASK_ADMISSION        4u
/* RFC 9113 §4.2 minimum HTTP/2 max frame size (also >= HTTP/1.1 8192-byte read buffer floor). */
#define PROBE_RFC9113_MIN_FRAME_BYTES        16384u
/* RFC 9113 §6.5.2 HTTP/2 HPACK default header table byte floor. */
#define PROBE_RFC9113_HEADER_TABLE_BYTES     4096u
/* mpkgs/effect_tracing/rust/src/demand.rs:44 (`MIN_CONTROL_FRAMES`). */
#define PROBE_TRACING_MIN_CONTROL_FRAMES     ((size_t)2u)
/* mpkgs/effect_otel/rust/src/demand.rs (`MIN_CONTROL_FRAMES = 5`). */
#define PROBE_OTEL_MIN_CONTROL_FRAMES        ((size_t)5u)
/* mpkgs/effect_server_identity/rust/src/grants.rs:40 (`SCOPE_HEADER_BYTES`). */
#define PROBE_IDENTITY_MIN_SCOPE_PAYLOAD     32u

static int is_power_of_two(size_t value) {
    return value != 0u && (value & (value - 1u)) == 0u;
}

static int validate_demand_postconditions(
    const char *label,
    size_t min_bytes,
    size_t required_align
) {
    if (min_bytes == 0u || !is_power_of_two(required_align)) {
        fprintf(
            stderr,
            "probe_rust_floors: %s returned invalid demand (min_bytes=%zu, required_align=%zu)\n",
            label,
            min_bytes,
            required_align
        );
        return 0;
    }
    return 1;
}

/* Resolve the exact target-dependent `min_run_frame_bytes()` floor enforced by
 * `mpkgs/effect_otel/rust/src/demand.rs` (`validate_capacity`) without hardcoding
 * a magic `run_frame_size`. `effect_otel_query_demand` is pure, allocation-free on
 * rejection, and monotone in `run_frame_size` (`EFFECT_OTEL_ERR_INVALID` below the
 * floor, `EFFECT_OTEL_OK` at and above it). */
static int32_t query_min_otel_demand(
    const EffectOtelCapacity *base_cap,
    EffectOtelDemand *out_demand
) {
    EffectOtelCapacity probe = *base_cap;
    EffectOtelDemand demand = {0};
    size_t lo = 0u;
    size_t hi = 1u;
    int32_t rc = EFFECT_OTEL_ERR_INVALID;

    for (;;) {
        probe.run_frame_size = hi;
        rc = effect_otel_query_demand(&probe, &demand);
        if (rc == EFFECT_OTEL_OK) {
            break;
        }
        if (rc != EFFECT_OTEL_ERR_INVALID) {
            return rc;
        }
        lo = hi;
        if (hi > (SIZE_MAX / 2u)) {
            return rc;
        }
        hi *= 2u;
    }

    while ((lo + 1u) < hi) {
        size_t mid = lo + ((hi - lo) / 2u);
        EffectOtelDemand mid_demand = {0};
        probe.run_frame_size = mid;
        int32_t mid_rc = effect_otel_query_demand(&probe, &mid_demand);
        if (mid_rc == EFFECT_OTEL_OK) {
            hi = mid;
            demand = mid_demand;
        } else if (mid_rc == EFFECT_OTEL_ERR_INVALID) {
            lo = mid;
        } else {
            return mid_rc;
        }
    }

    *out_demand = demand;
    return EFFECT_OTEL_OK;
}

int main(int argc, char **argv) {
    if (argc != 2 || argv[1] == NULL || argv[1][0] == '\0') {
        const char *prog = (argc > 0 && argv[0] != NULL) ? argv[0] : "probe_rust_floors";
        fprintf(stderr, "usage: %s <output-mer_rust_floors.mojo>\n", prog);
        return 2;
    }

    /* 1. ASGI HTTP baseline (`asgi_rust_demand`, WebSockets disabled, diagnostics 0). */
    const AsgiTokioConfig tokio_cfg = {
        .worker_threads = PROBE_TOKIO_MIN_WORKER_THREADS,
        .max_blocking_threads = 1u,
        .task_admission_limit = PROBE_ASGI_MIN_TASK_ADMISSION,
        .blocking_admission_limit = 1u,
        .prepared_timers = 0u,
        .install_os_signal_cancel = 1u,
        .diag_entries = 0u,
        .diag_messages = 0u,
        .diag_bytes_per_message = 0u,
        .diag_snapshots = 0u,
    };

    const AsgiHostCapacities http_cap = {
        .max_connections = 1u,
        .max_concurrent_requests = 1u,
        .max_queued_requests = 0u,
        .queue_wait_ms = 0u,
        .body_frames_per_request = 1u,
        .max_body_chunk_bytes = PROBE_RFC9113_MIN_FRAME_BYTES,
        .native_byte_buffers = 0u,
        .native_bytes_per_buffer = 0u,
        .max_response_header_fields = 1u,
        .max_response_header_bytes = PROBE_RFC9113_HEADER_TABLE_BYTES,
        .max_ws_connections = 0u,
        .ws_max_message_bytes = 0u,
        .ws_read_buffer_bytes = 0u,
        .ws_write_buffer_bytes = 0u,
        .ws_max_write_buffer_bytes = 0u,
        .ws_max_frame_bytes = 0u,
        .max_scope_extensions = 1u,
        .drain_timeout_ms = 1u,
        .http1_header_timeout_ms = 0u,
        .idle_timeout_ms = 0u,
        .protocols = PROBE_ASGI_PROTO_HTTP1_AND_HTTP2,
        .enable_websockets = 0u,
        .enable_lifespan = 0u,
    };

    AsgiRustDemand base_demand = {0};
    int32_t rc = asgi_rust_demand(&tokio_cfg, &http_cap, &base_demand);
    if (rc != ASGI_OK) {
        fprintf(stderr, "probe_rust_floors: asgi_rust_demand (HTTP baseline) failed with status %" PRId32 "\n", rc);
        return 1;
    }
    if (!validate_demand_postconditions("asgi_rust_demand (HTTP baseline)", base_demand.min_total_bytes, base_demand.required_alignment)) {
        return 1;
    }

    /* 2. ASGI WebSocket delta (`asgi_rust_demand`, 1 WS connection at exact validator minimums). */
    AsgiHostCapacities ws_cap = http_cap;
    ws_cap.enable_websockets = 1u;
    ws_cap.max_ws_connections = 1u;
    ws_cap.ws_read_buffer_bytes = 1u;
    ws_cap.ws_write_buffer_bytes = 1u;
    ws_cap.ws_max_write_buffer_bytes = 2u; /* Validator requires strictly > ws_write_buffer_bytes. */
    ws_cap.ws_max_frame_bytes = 1u;
    ws_cap.ws_max_message_bytes = 1u;

    AsgiRustDemand ws_demand = {0};
    rc = asgi_rust_demand(&tokio_cfg, &ws_cap, &ws_demand);
    if (rc != ASGI_OK) {
        fprintf(stderr, "probe_rust_floors: asgi_rust_demand (WebSocket delta) failed with status %" PRId32 "\n", rc);
        return 1;
    }
    if (!validate_demand_postconditions("asgi_rust_demand (WebSocket delta)", ws_demand.min_total_bytes, ws_demand.required_alignment)) {
        return 1;
    }

    const size_t ws_delta = (ws_demand.min_total_bytes > base_demand.min_total_bytes)
        ? (ws_demand.min_total_bytes - base_demand.min_total_bytes)
        : (size_t)0u;
    const size_t server_align = (ws_demand.required_alignment > base_demand.required_alignment)
        ? ws_demand.required_alignment
        : base_demand.required_alignment;

    /* 3. Tracing baseline (`effect_tracing_query_demand`). */
    const EffectTracingCapacity tracing_cap = {
        .spans = 1u,
        .name_bytes = 1u,
        .annotations = 0u,
        .annotation_bytes = 0u,
        .controls_frames = PROBE_TRACING_MIN_CONTROL_FRAMES,
        .diagnostic_entries = 1u,
        .diagnostic_message_bytes = 1u,
        .diagnostic_snapshots = 1u,
        .span_level = (uint8_t)EFFECT_TRACING_SPAN_LEVEL_INFO,
        .pad0 = 0u,
        .pad1 = 0u,
        .pad2 = 0u,
    };

    EffectTracingDemand tracing_demand = {0};
    rc = effect_tracing_query_demand(&tracing_cap, &tracing_demand);
    if (rc != EFFECT_TRACING_OK) {
        fprintf(stderr, "probe_rust_floors: effect_tracing_query_demand failed with status %" PRId32 "\n", rc);
        return 1;
    }
    if (!validate_demand_postconditions("effect_tracing_query_demand", tracing_demand.min_total_bytes, tracing_demand.required_alignment)) {
        return 1;
    }

    /* 4. OTel baseline (`effect_otel_query_demand` with exact minimum `run_frame_size`). */
    const EffectOtelCapacity otel_cap = {
        .spans = 1u,
        .name_bytes = 1u,
        .annotations = 0u,
        .annotation_bytes = 0u,
        .signal_records = 1u,
        .signal_record_bytes = 1u,
        .event_name_bytes = 1u,
        .signal_attributes = 0u,
        .signal_links = 0u,
        .metric_descriptors = 1u,
        .metric_series_per_descriptor = 1u,
        .metric_drafts = 1u,
        .metric_labels_per_series = 1u,
        .metric_label_bytes_per_series = 1u,
        .propagation_carriers = 1u,
        .propagation_fields = 1u,
        .propagation_values = 1u,
        .propagation_bytes = 1u,
        .export_batches = 1u,
        .export_bytes_per_batch = 1u,
        .controls_frames = PROBE_OTEL_MIN_CONTROL_FRAMES,
        .diagnostic_entries = 1u,
        .diagnostic_message_bytes = 1u,
        .diagnostic_snapshots = 1u,
        .lifecycle_additional_observers = 0u,
        .shutdown_workers = 1u,
        .shutdown_panic_bytes = 1u,
        .shutdown_worker_stack_bytes = 1u,
        .parker_slots = 1u,
        .run_frame_size = 0u,
        .blocking_queue_capacity = 1u,
        .blocking_workers = 1u,
        .context_slots = 1u,
    };

    EffectOtelDemand otel_demand = {0};
    rc = query_min_otel_demand(&otel_cap, &otel_demand);
    if (rc != EFFECT_OTEL_OK) {
        fprintf(stderr, "probe_rust_floors: effect_otel_query_demand failed with status %" PRId32 "\n", rc);
        return 1;
    }
    if (!validate_demand_postconditions("effect_otel_query_demand", otel_demand.min_total_bytes, otel_demand.required_alignment)) {
        return 1;
    }

    /* 5. SQL baseline (`effect_sql_query_demand`). */
    const SqlCapacities sql_cap = {
        .max_connections = 1u,
        .sessions = 1u,
        .frames_per_session = 1u,
        .row_lanes = 1u,
        .rows_per_lane = 1u,
        .max_columns_per_row = 1u,
        .bytes_per_row = 0u,
        .column_name_bytes = 0u,
        .column_type_bytes = 0u,
        .prepared_statements = 1u,
        .statement_sql_bytes = 1u,
        .statement_bindings = 0u,
        .statement_binding_bytes = 0u,
        .prepared_batches = 1u,
        .statements_per_batch = 1u,
        .result_outputs = 1u,
        .rows_per_output = 1u,
        .cleanup_buffers = 1u,
        .cleanup_retained_entries = 0u,
        .panic_slots = 0u,
        .panic_bytes_per_message = 0u,
        .recipe_frames = 1u,
    };

    SqlDemand sql_demand = {0};
    rc = effect_sql_query_demand(&sql_cap, &sql_demand);
    if (rc != SQL_OK) {
        fprintf(stderr, "probe_rust_floors: effect_sql_query_demand failed with status %" PRId32 "\n", rc);
        return 1;
    }
    if (!validate_demand_postconditions("effect_sql_query_demand", sql_demand.min_total_bytes, sql_demand.required_alignment)) {
        return 1;
    }

    /* 6. Identity baseline (`effect_identity_query_demand`). */
    const IdentityCapacities identity_cap = {
        .workflow_admission = 1u,
        .password_workers = 1u,
        .password_managers = 1u,
        .max_blocking_threads = 1u,
        .invocations = 1u,
        .security_records_per_invocation = 1u,
        .security_record_bytes = 1u,
        .record_operations = 1u,
        .record_bytes = 1u,
        .challenge_capacity = 1u,
        .scope_payload_bytes = PROBE_IDENTITY_MIN_SCOPE_PAYLOAD,
        .result_text_bytes = 1u,
        .grants_per_admitted_lane = 1u,
    };

    IdentityDemand identity_demand = {0};
    rc = effect_identity_query_demand(&identity_cap, &identity_demand);
    if (rc != IDENTITY_OK) {
        fprintf(stderr, "probe_rust_floors: effect_identity_query_demand failed with status %" PRId32 "\n", rc);
        return 1;
    }
    if (!validate_demand_postconditions(
            "effect_identity_query_demand",
            identity_demand.min_total_segment_bytes,
            identity_demand.required_alignment
        )) {
        return 1;
    }

    /* 7. Web baseline (`effect_web_query_demand`, Prometheus disabled). */
    const EffectWebCapacities web_cap = {
        .method_override_form_bytes = 0u,
        .method_override_form_fields = 0u,
        .prometheus_max_scrapes = 0u,
        .prometheus_output_bytes = 0u,
        .prometheus_collector_capacity = 0u,
        .prometheus_metric_name_bytes = 0u,
        .prometheus_body_frames = 0u,
        .prometheus_body_chunk_bytes = 0u,
        .prometheus_host_drain_timeout_ms = 0u,
        .prometheus_panic_message_bytes = 0u,
        .max_csp_header_bytes = 0u,
        .max_concurrent_requests = 1u,
        .diagnostics_concurrency = 0u,
        .sql_probe_concurrency = 0u,
        .prometheus_enabled = 0u,
        .reserved_flags = 0u,
        .auth_max_in_flight = 0u,
        .auth_queue_limit = 0u,
    };

    EffectWebDemand web_demand = {0};
    rc = effect_web_query_demand(&web_cap, &web_demand);
    if (rc != EFFECT_WEB_OK) {
        fprintf(stderr, "probe_rust_floors: effect_web_query_demand failed with status %" PRId32 "\n", rc);
        return 1;
    }
    if (!validate_demand_postconditions(
            "effect_web_query_demand",
            web_demand.min_total_segment_bytes,
            web_demand.required_alignment
        )) {
        return 1;
    }

    const char *out_path = argv[1];
    FILE *fp = fopen(out_path, "wb");
    if (fp == NULL) {
        fprintf(stderr, "probe_rust_floors: failed to open '%s': %s\n", out_path, strerror(errno));
        return 1;
    }

    const int written = fprintf(
        fp,
        "\"\"\"Auto-generated exact native `.a` baseline memory floors probed at Zig build time.\"\"\"\n"
        "\n"
        "from .budget import MerRustFloors\n"
        "\n"
        "\n"
        "struct _NativeFloors(\n"
        "    Copyable, ImplicitlyCopyable, MerRustFloors, Movable\n"
        "):\n"
        "    comptime HAS_PROBED_FLOORS: Bool = True\n"
        "    comptime MIN_SERVER_BASE_BYTES: Int = %zu\n"
        "    comptime MIN_SERVER_WS_DELTA_BYTES: Int = %zu\n"
        "    comptime REQUIRED_SERVER_ALIGN: Int = %zu\n"
        "    comptime MIN_TRACING_BASE_BYTES: Int = %zu\n"
        "    comptime REQUIRED_TRACING_ALIGN: Int = %zu\n"
        "    comptime MIN_OTEL_BASE_BYTES: Int = %zu\n"
        "    comptime REQUIRED_OTEL_ALIGN: Int = %zu\n"
        "    comptime MIN_SQL_BASE_BYTES: Int = %zu\n"
        "    comptime REQUIRED_SQL_ALIGN: Int = %zu\n"
        "    comptime MIN_IDENTITY_BASE_BYTES: Int = %zu\n"
        "    comptime REQUIRED_IDENTITY_ALIGN: Int = %zu\n"
        "    comptime MIN_WEB_BASE_BYTES: Int = %zu\n"
        "    comptime REQUIRED_WEB_ALIGN: Int = %zu\n",
        base_demand.min_total_bytes,
        ws_delta,
        server_align,
        tracing_demand.min_total_bytes,
        tracing_demand.required_alignment,
        otel_demand.min_total_bytes,
        otel_demand.required_alignment,
        sql_demand.min_total_bytes,
        sql_demand.required_alignment,
        identity_demand.min_total_segment_bytes,
        identity_demand.required_alignment,
        web_demand.min_total_segment_bytes,
        web_demand.required_alignment
    );

    const int has_write_err = (written < 0) || (ferror(fp) != 0);
    const int write_errno = has_write_err ? errno : 0;
    const int close_err = fclose(fp);
    if (has_write_err || close_err != 0) {
        const int err_code = (write_errno != 0) ? write_errno : errno;
        fprintf(stderr, "probe_rust_floors: failed to write '%s': %s\n", out_path, strerror(err_code));
        (void)remove(out_path);
        return 1;
    }

    return 0;
}
