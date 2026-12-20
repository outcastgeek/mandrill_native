//! Integration tests for `mandrill_comptime_v1` covering all 4 C-ABI entry points:
//! 1. `mandrill_comptime_query_demand_v1` across all 6 workspace Rust bridges.
//! 2. `mandrill_comptime_turso_verify_v1` with reversible native Turso `ALTER TABLE ... DROP COLUMN`
//!    migrations, CTE `describe()`, and negative error diagnostics.
//! 3. `mandrill_comptime_vite_resolve_url_v1` for manifest resolution and error codes.
//! 4. `mandrill_comptime_vite_read_asset_v1` for deterministic asset + alias `.rodata` packing.

use asgi_server::abi::{ASGI_PROTO_HTTP1, AsgiHostCapacities, AsgiTokioConfig};
use core::mem::size_of;
use effect_otel_bridge::abi::COtelCapacity;
use effect_otel_bridge::demand::{MIN_CONTROL_FRAMES as OTEL_MIN_CONTROL_FRAMES, min_run_frame_bytes};
use effect_server_identity_bridge::abi::IdentityCapacities;
use effect_server_web_bridge::abi::WebCapacities;
use effect_sql_bridge::abi::SqlCapacities;
use effect_tracing_bridge::abi::{CTracingCapacity, TRACING_SPAN_LEVEL_INFO};
use mandrill_comptime_v1::{
    AsgiComptimeDemandInput, BRIDGE_ASGI, BRIDGE_IDENTITY, BRIDGE_OTEL, BRIDGE_SQL, BRIDGE_TRACING,
    BRIDGE_WEB, COMPTIME_ERR_BAD_MANIFEST, COMPTIME_ERR_BUFFER_TOO_SMALL, COMPTIME_ERR_CONFLICT,
    COMPTIME_ERR_INVALID_ARG, COMPTIME_ERR_MISSING_KEY, COMPTIME_ERR_NOT_FOUND,
    COMPTIME_HTML_IDENT_ATTR, COMPTIME_HTML_IDENT_TAG, COMPTIME_OK, COMPTIME_PIPELINE_PHASE_AFTER,
    COMPTIME_PIPELINE_PHASE_BEFORE, COMPTIME_PIPELINE_PHASE_ON_EXIT,
    COMPTIME_PIPELINE_PHASE_PRECONDITIONS, COMPTIME_ROUTE_FLAG_WILDCARD,
    TURSO_FLAG_CHECK_EXPECTED_PARAMS, TURSO_FLAG_VERIFY_REVERSIBILITY, VITE_ERR_BAD_JSON,
    VITE_ERR_BUFFER_TOO_SMALL, VITE_ERR_INVALID_ARGS, VITE_ERR_MISSING_FILE, VITE_ERR_MISSING_KEY,
    VITE_KIND_CONTENT_TYPE, VITE_KIND_COUNT, VITE_KIND_IS_IMMUTABLE, VITE_KIND_RAW_BYTES,
    VITE_KIND_TOTAL_MIME_BYTES, VITE_KIND_TOTAL_RAW_BYTES, VITE_KIND_TOTAL_URL_BYTES,
    VITE_KIND_URL_PATH, mandrill_comptime_canonicalize_bcp47_v1,
    mandrill_comptime_parse_route_pattern_v1, mandrill_comptime_query_demand_v1,
    mandrill_comptime_turso_verify_v1, mandrill_comptime_validate_html_ident_v1,
    mandrill_comptime_validate_pipeline_stage_v1, mandrill_comptime_vite_read_asset_v1,
    mandrill_comptime_vite_resolve_full_url_v1, mandrill_comptime_vite_resolve_url_v1,
};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

// ---------------------------------------------------------------------------
// Test Helpers
// ---------------------------------------------------------------------------

struct TempTestDir {
    path: PathBuf,
}

impl TempTestDir {
    fn create(label: &str) -> Result<Self, String> {
        static SEQ: AtomicU64 = AtomicU64::new(1);
        let id = SEQ.fetch_add(1, Ordering::Relaxed);
        let pid = std::process::id();
        let path = std::env::temp_dir().join(format!("mandrill-comptime-{label}-{pid}-{id}"));
        fs::create_dir_all(&path)
            .map_err(|err| format!("failed to create temp dir {}: {err}", path.display()))?;
        Ok(Self { path })
    }

    fn path(&self) -> &Path {
        &self.path
    }

    fn path_str(&self) -> Result<&str, String> {
        self.path
            .to_str()
            .ok_or_else(|| String::from("temp dir path is not valid UTF-8"))
    }
}

impl Drop for TempTestDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.path);
    }
}

const fn valid_asgi_input() -> AsgiComptimeDemandInput {
    AsgiComptimeDemandInput {
        tokio: AsgiTokioConfig {
            worker_threads: 2,
            max_blocking_threads: 1,
            task_admission_limit: 8,
            blocking_admission_limit: 2,
            prepared_timers: 0,
            install_os_signal_cancel: 0,
            pad: [0; 3],
            diag_entries: 16,
            diag_messages: 16,
            diag_bytes_per_message: 128,
            diag_snapshots: 2,
        },
        host: AsgiHostCapacities {
            max_connections: 4,
            max_concurrent_requests: 4,
            max_queued_requests: 0,
            queue_wait_ms: 0,
            body_frames_per_request: 2,
            max_body_chunk_bytes: 8192,
            native_byte_buffers: 0,
            native_bytes_per_buffer: 0,
            max_response_header_fields: 16,
            max_response_header_bytes: 4096,
            max_ws_connections: 0,
            ws_max_message_bytes: 0,
            ws_read_buffer_bytes: 0,
            ws_write_buffer_bytes: 0,
            ws_max_write_buffer_bytes: 0,
            ws_max_frame_bytes: 0,
            max_scope_extensions: 0,
            drain_timeout_ms: 1000,
            http1_header_timeout_ms: 0,
            idle_timeout_ms: 0,
            protocols: ASGI_PROTO_HTTP1,
            enable_websockets: 0,
            enable_lifespan: 0,
            pad: 0,
        },
    }
}

const fn valid_tracing_cap() -> CTracingCapacity {
    CTracingCapacity {
        spans: 4,
        name_bytes: 64,
        annotations: 4,
        annotation_bytes: 128,
        controls_frames: 2,
        diagnostic_entries: 8,
        diagnostic_message_bytes: 128,
        diagnostic_snapshots: 2,
        span_level: TRACING_SPAN_LEVEL_INFO,
        pad0: 0,
        pad1: 0,
        pad2: 0,
    }
}

fn valid_otel_cap() -> COtelCapacity {
    COtelCapacity {
        spans: 4,
        name_bytes: 64,
        annotations: 4,
        annotation_bytes: 128,
        signal_records: 4,
        signal_record_bytes: 512,
        event_name_bytes: 64,
        signal_attributes: 4,
        signal_links: 2,
        metric_descriptors: 4,
        metric_series_per_descriptor: 4,
        metric_drafts: 2,
        metric_labels_per_series: 4,
        metric_label_bytes_per_series: 128,
        propagation_carriers: 2,
        propagation_fields: 8,
        propagation_values: 8,
        propagation_bytes: 512,
        export_batches: 2,
        export_bytes_per_batch: 4096,
        controls_frames: OTEL_MIN_CONTROL_FRAMES,
        diagnostic_entries: 8,
        diagnostic_message_bytes: 128,
        diagnostic_snapshots: 2,
        lifecycle_additional_observers: 0,
        shutdown_workers: 1,
        shutdown_panic_bytes: 128,
        shutdown_worker_stack_bytes: 256 * 1024,
        parker_slots: 2,
        run_frame_size: min_run_frame_bytes(),
        blocking_queue_capacity: 2,
        blocking_workers: 1,
        context_slots: 4,
    }
}

const fn valid_sql_cap() -> SqlCapacities {
    SqlCapacities {
        max_connections: 2,
        sessions: 2,
        frames_per_session: 2,
        row_lanes: 2,
        rows_per_lane: 8,
        max_columns_per_row: 8,
        bytes_per_row: 256,
        column_name_bytes: 64,
        column_type_bytes: 32,
        prepared_statements: 4,
        statement_sql_bytes: 256,
        statement_bindings: 4,
        statement_binding_bytes: 128,
        prepared_batches: 2,
        statements_per_batch: 4,
        result_outputs: 2,
        rows_per_output: 16,
        cleanup_buffers: 2,
        cleanup_retained_entries: 4,
        panic_slots: 2,
        panic_bytes_per_message: 128,
        recipe_frames: 8,
    }
}

const fn valid_identity_cap() -> IdentityCapacities {
    IdentityCapacities {
        workflow_admission: 2,
        password_workers: 1,
        password_managers: 1,
        max_blocking_threads: 2,
        invocations: 2,
        security_records_per_invocation: 4,
        security_record_bytes: 256,
        record_operations: 2,
        record_bytes: 256,
        challenge_capacity: 4,
        scope_payload_bytes: 256,
        result_text_bytes: 256,
        grants_per_admitted_lane: 4,
    }
}

const fn valid_web_cap() -> WebCapacities {
    WebCapacities {
        method_override_form_bytes: 1024,
        method_override_form_fields: 8,
        prometheus_max_scrapes: 2,
        prometheus_output_bytes: 4096,
        prometheus_collector_capacity: 16,
        prometheus_metric_name_bytes: 64,
        prometheus_body_frames: 2,
        prometheus_body_chunk_bytes: 8192,
        prometheus_host_drain_timeout_ms: 1000,
        prometheus_panic_message_bytes: 128,
        max_csp_header_bytes: 512,
        max_concurrent_requests: 4,
        diagnostics_concurrency: 2,
        sql_probe_concurrency: 2,
        prometheus_enabled: 1,
        pad0: [0; 3],
        reserved_flags: 0,
        auth_max_in_flight: 4,
        auth_queue_limit: 2,
    }
}

fn call_demand<T: Copy>(bridge_id: u64, cap: &T) -> Result<(u64, u64), String> {
    let mut out = [0_u64; 2];
    let mut err_buf = [0_u8; 512];
    let cap_len = u64::try_from(size_of::<T>()).map_err(|_| String::from("size overflow"))?;
    let err_cap = u64::try_from(err_buf.len()).map_err(|_| String::from("err_cap overflow"))?;
    // SAFETY: stack buffers are valid for their exact declared lengths.
    let rc = unsafe {
        mandrill_comptime_query_demand_v1(
            bridge_id,
            core::ptr::from_ref(cap).cast::<u8>(),
            cap_len,
            out.as_mut_ptr(),
            err_buf.as_mut_ptr(),
            err_cap,
        )
    };
    if rc == 0 {
        return Ok(out.into());
    }
    if rc < 0 {
        return Err(format!("negative error rc={rc}"));
    }
    let len = usize::try_from(rc).map_err(|_| format!("invalid rc={rc}"))?;
    let slice = err_buf
        .get(..len)
        .ok_or_else(|| format!("error length {len} exceeded buffer"))?;
    let msg = core::str::from_utf8(slice).map_err(|err| format!("invalid UTF-8: {err}"))?;
    Err(msg.to_owned())
}

struct TestMigration<'a> {
    version: i64,
    reversible: u8,
    no_tx: u8,
    desc: &'a str,
    up_sql: &'a str,
    down_sql: &'a str,
}

fn encode_turso_request(
    flags: u32,
    expected_params: u32,
    migrations: &[TestMigration<'_>],
    query_sql: &str,
) -> Result<Vec<u8>, String> {
    let mut buf = Vec::new();
    buf.extend_from_slice(&flags.to_le_bytes());
    buf.extend_from_slice(&expected_params.to_le_bytes());
    let mig_count =
        u32::try_from(migrations.len()).map_err(|_| String::from("mig_count overflow"))?;
    buf.extend_from_slice(&mig_count.to_le_bytes());

    for mig in migrations {
        buf.extend_from_slice(&mig.version.to_le_bytes());
        buf.push(mig.reversible);
        buf.push(mig.no_tx);
        buf.extend_from_slice(&0_u16.to_le_bytes());
        let desc_len =
            u32::try_from(mig.desc.len()).map_err(|_| String::from("desc_len overflow"))?;
        let up_len =
            u32::try_from(mig.up_sql.len()).map_err(|_| String::from("up_len overflow"))?;
        let down_len =
            u32::try_from(mig.down_sql.len()).map_err(|_| String::from("down_len overflow"))?;
        buf.extend_from_slice(&desc_len.to_le_bytes());
        buf.extend_from_slice(&up_len.to_le_bytes());
        buf.extend_from_slice(&down_len.to_le_bytes());
        buf.extend_from_slice(mig.desc.as_bytes());
        buf.extend_from_slice(mig.up_sql.as_bytes());
        buf.extend_from_slice(mig.down_sql.as_bytes());
    }

    let query_len =
        u32::try_from(query_sql.len()).map_err(|_| String::from("query_len overflow"))?;
    buf.extend_from_slice(&query_len.to_le_bytes());
    buf.extend_from_slice(query_sql.as_bytes());
    Ok(buf)
}

fn call_turso_verify(req: &[u8]) -> Result<[u64; 3], String> {
    let mut out_meta = [0_u64; 3];
    let mut err_buf = [0_u8; 1024];
    let req_len = u64::try_from(req.len()).map_err(|_| String::from("req_len overflow"))?;
    let meta_cap =
        u64::try_from(out_meta.len()).map_err(|_| String::from("meta_cap overflow"))?;
    let err_cap = u64::try_from(err_buf.len()).map_err(|_| String::from("err_cap overflow"))?;
    // SAFETY: request and output stack buffers are valid for their exact lengths.
    let rc = unsafe {
        mandrill_comptime_turso_verify_v1(
            req.as_ptr(),
            req_len,
            out_meta.as_mut_ptr(),
            meta_cap,
            err_buf.as_mut_ptr(),
            err_cap,
        )
    };
    if rc == 0 {
        return Ok(out_meta);
    }
    if rc < 0 {
        return Err(format!("negative error rc={rc}"));
    }
    let len = usize::try_from(rc).map_err(|_| format!("invalid rc={rc}"))?;
    let slice = err_buf
        .get(..len)
        .ok_or_else(|| format!("error length {len} exceeded buffer"))?;
    let msg = core::str::from_utf8(slice).map_err(|err| format!("invalid UTF-8: {err}"))?;
    Err(msg.to_owned())
}

fn call_vite_resolve(static_dir: &str, key: &str, out: &mut [u8]) -> Result<i64, String> {
    let dir_len = u64::try_from(static_dir.len()).map_err(|_| String::from("dir_len overflow"))?;
    let key_len = u64::try_from(key.len()).map_err(|_| String::from("key_len overflow"))?;
    let out_cap = u64::try_from(out.len()).map_err(|_| String::from("out_cap overflow"))?;
    // SAFETY: slices are valid for their lengths.
    Ok(unsafe {
        mandrill_comptime_vite_resolve_url_v1(
            static_dir.as_ptr(),
            dir_len,
            key.as_ptr(),
            key_len,
            out.as_mut_ptr(),
            out_cap,
        )
    })
}

fn call_vite_read(static_dir: &str, index: u64, kind: u64, out: &mut [u8]) -> Result<i64, String> {
    let dir_len = u64::try_from(static_dir.len()).map_err(|_| String::from("dir_len overflow"))?;
    let out_cap = u64::try_from(out.len()).map_err(|_| String::from("out_cap overflow"))?;
    // SAFETY: slices are valid for their lengths.
    Ok(unsafe {
        mandrill_comptime_vite_read_asset_v1(
            static_dir.as_ptr(),
            dir_len,
            index,
            kind,
            out.as_mut_ptr(),
            out_cap,
        )
    })
}

fn read_vite_bytes(static_dir: &str, index: u64, kind: u64) -> Result<Vec<u8>, String> {
    let needed = call_vite_read(static_dir, index, kind, &mut [])?;
    if needed < 0 {
        return Err(format!("vite probe failed for kind={kind} index={index}: rc={needed}"));
    }
    let len = usize::try_from(needed).map_err(|_| format!("invalid len {needed}"))?;
    let mut buf = vec![0_u8; len];
    let written = call_vite_read(static_dir, index, kind, &mut buf)?;
    if written != needed {
        return Err(format!("vite read length mismatch: expected {needed}, got {written}"));
    }
    Ok(buf)
}

// ---------------------------------------------------------------------------
// 1. Bridge Demand Tests (All 6 Bridges)
// ---------------------------------------------------------------------------

#[test]
fn demand_accepts_all_six_bridges_with_valid_capacities() -> Result<(), String> {
    let results = [
        ("ASGI", call_demand(BRIDGE_ASGI, &valid_asgi_input())?),
        ("TRACING", call_demand(BRIDGE_TRACING, &valid_tracing_cap())?),
        ("OTEL", call_demand(BRIDGE_OTEL, &valid_otel_cap())?),
        ("SQL", call_demand(BRIDGE_SQL, &valid_sql_cap())?),
        ("IDENTITY", call_demand(BRIDGE_IDENTITY, &valid_identity_cap())?),
        ("WEB", call_demand(BRIDGE_WEB, &valid_web_cap())?),
    ];

    for (name, (min_bytes, align)) in results {
        assert!(
            min_bytes > 0,
            "{name} min_bytes should be > 0, got {min_bytes}"
        );
        assert!(
            align.is_power_of_two() && align >= 8,
            "{name} alignment should be a valid power of two >= 8, got {align}"
        );
    }
    Ok(())
}

#[test]
fn demand_rejects_invalid_and_zero_capacities_across_all_six_bridges() {
    let mut bad_asgi = valid_asgi_input();
    bad_asgi.host.max_concurrent_requests = 0;
    assert!(call_demand(BRIDGE_ASGI, &bad_asgi).is_err());

    let mut bad_tracing = valid_tracing_cap();
    bad_tracing.span_level = 0;
    assert!(call_demand(BRIDGE_TRACING, &bad_tracing).is_err());

    let mut bad_otel = valid_otel_cap();
    bad_otel.spans = 0;
    assert!(call_demand(BRIDGE_OTEL, &bad_otel).is_err());

    let mut bad_sql = valid_sql_cap();
    bad_sql.max_connections = 0;
    assert!(call_demand(BRIDGE_SQL, &bad_sql).is_err());

    let mut bad_identity = valid_identity_cap();
    bad_identity.workflow_admission = 0;
    assert!(call_demand(BRIDGE_IDENTITY, &bad_identity).is_err());

    let mut bad_web = valid_web_cap();
    bad_web.prometheus_enabled = 1;
    bad_web.prometheus_max_scrapes = 0;
    assert!(call_demand(BRIDGE_WEB, &bad_web).is_err());
}

#[test]
fn demand_rejects_size_mismatch_unknown_bridge_and_null_pointers() -> Result<(), String> {
    let sql_cap = valid_sql_cap();
    // Passing SqlCapacities (88 bytes) to BRIDGE_IDENTITY (expects 52 bytes) must fail.
    let err = match call_demand(BRIDGE_IDENTITY, &sql_cap) {
        Ok(pair) => return Err(format!("expected size mismatch error, got {pair:?}")),
        Err(msg) => msg,
    };
    assert!(err.contains("size mismatch"), "unexpected diagnostic: {err}");

    // Unknown bridge ID must fail with a descriptive diagnostic.
    let err = match call_demand(99, &sql_cap) {
        Ok(pair) => return Err(format!("expected unknown bridge error, got {pair:?}")),
        Err(msg) => msg,
    };
    assert!(err.contains("unknown bridge_id"), "unexpected diagnostic: {err}");

    // Null error buffer returns -1 on error (never 0).
    let mut out = [0_u64; 2];
    // SAFETY: null pointers are deliberately passed to validate boundary checks.
    let rc = unsafe {
        mandrill_comptime_query_demand_v1(
            BRIDGE_SQL,
            core::ptr::null(),
            0,
            out.as_mut_ptr(),
            core::ptr::null_mut(),
            0,
        )
    };
    assert_eq!(rc, -1);

    Ok(())
}

// ---------------------------------------------------------------------------
// 2. Turso Migration & SQL Verification Tests
// ---------------------------------------------------------------------------

#[test]
fn turso_verifies_ddl_reversible_alter_drop_column_and_cte_describe() -> Result<(), String> {
    let migrations = [
        TestMigration {
            version: 1,
            reversible: 0,
            no_tx: 0,
            desc: "auth_core",
            up_sql: "CREATE TABLE auth_accounts (id INTEGER PRIMARY KEY, username TEXT NOT NULL UNIQUE);",
            down_sql: "",
        },
        TestMigration {
            version: 2,
            reversible: 1,
            no_tx: 0,
            desc: "cafe_orders",
            up_sql: "CREATE TABLE cafe_orders (id INTEGER PRIMARY KEY, account_id INTEGER NOT NULL, status TEXT NOT NULL);",
            down_sql: "DROP TABLE cafe_orders;",
        },
        TestMigration {
            version: 3,
            reversible: 1,
            no_tx: 0,
            desc: "order_totals_native_turso_drop_col",
            up_sql: "ALTER TABLE cafe_orders ADD COLUMN quantity INTEGER NOT NULL DEFAULT 1; \
                     ALTER TABLE cafe_orders ADD COLUMN total_cents INTEGER NOT NULL DEFAULT 0;",
            down_sql: "ALTER TABLE cafe_orders DROP COLUMN total_cents; \
                       ALTER TABLE cafe_orders DROP COLUMN quantity;",
        },
    ];

    // 1. Migration-only verification with reversibility round-trip (steps 3 -> 2 -> 2 -> 3).
    let mig_only_req = encode_turso_request(TURSO_FLAG_VERIFY_REVERSIBILITY, 0, &migrations, "")?;
    let [params, cols, mask] = call_turso_verify(&mig_only_req)?;
    assert_eq!(params, 0);
    assert_eq!(cols, 0);
    assert_eq!(mask, 0);

    // 2. SELECT with 2 parameters against the cached migrated `:memory:` DB.
    let select_req = encode_turso_request(
        TURSO_FLAG_VERIFY_REVERSIBILITY | TURSO_FLAG_CHECK_EXPECTED_PARAMS,
        2,
        &migrations,
        "SELECT o.id, a.username, o.quantity, o.total_cents \
         FROM cafe_orders o \
         JOIN auth_accounts a ON a.id = o.account_id \
         WHERE o.status = ? AND o.quantity >= ?",
    )?;
    let [params, cols, _mask] = call_turso_verify(&select_req)?;
    assert_eq!(params, 2);
    assert_eq!(cols, 4);

    // 3. CTE query with 1 parameter hitting the exact same cached migrated DB.
    let cte_req = encode_turso_request(
        TURSO_FLAG_CHECK_EXPECTED_PARAMS,
        1,
        &migrations,
        "WITH paid AS (SELECT id, total_cents FROM cafe_orders WHERE status = ?) \
         SELECT COUNT(*) AS order_count, COALESCE(SUM(total_cents), 0) AS revenue_cents FROM paid",
    )?;
    let [cte_params, cte_cols, _cte_mask] = call_turso_verify(&cte_req)?;
    assert_eq!(cte_params, 1);
    assert_eq!(cte_cols, 2);

    Ok(())
}

#[test]
fn turso_rejects_bad_column_missing_table_and_param_mismatch() -> Result<(), String> {
    let migrations = [TestMigration {
        version: 1,
        reversible: 1,
        no_tx: 0,
        desc: "items",
        up_sql: "CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT NOT NULL);",
        down_sql: "DROP TABLE items;",
    }];

    // Bad column name.
    let bad_col_req = encode_turso_request(
        TURSO_FLAG_VERIFY_REVERSIBILITY,
        0,
        &migrations,
        "SELECT nonexistent_column FROM items",
    )?;
    let bad_col_err = match call_turso_verify(&bad_col_req) {
        Ok(meta) => return Err(format!("expected bad column failure, got {meta:?}")),
        Err(msg) => msg,
    };
    assert!(
        bad_col_err.starts_with("Turso migration/SQL verification failed:"),
        "unexpected prefix: {bad_col_err}"
    );

    // Missing table name.
    let bad_table_req = encode_turso_request(
        0,
        0,
        &migrations,
        "SELECT id FROM completely_missing_table",
    )?;
    assert!(call_turso_verify(&bad_table_req).is_err());

    // Parameter count mismatch when FLAG_CHECK_EXPECTED_PARAMS is set.
    let bad_params_req = encode_turso_request(
        TURSO_FLAG_CHECK_EXPECTED_PARAMS,
        3,
        &migrations,
        "SELECT id, name FROM items WHERE id = ?",
    )?;
    let mismatch_err = match call_turso_verify(&bad_params_req) {
        Ok(meta) => return Err(format!("expected param mismatch, got {meta:?}")),
        Err(msg) => msg,
    };
    assert!(
        mismatch_err.contains("parameter count mismatch"),
        "unexpected mismatch diagnostic: {mismatch_err}"
    );

    Ok(())
}

#[test]
fn turso_rejects_broken_down_sql_and_non_monotonic_versions() -> Result<(), String> {
    let broken_down = [TestMigration {
        version: 1,
        reversible: 1,
        no_tx: 0,
        desc: "broken_down_step",
        up_sql: "CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL);",
        down_sql: "DROP TABLE wrong_table_name;",
    }];
    let req = encode_turso_request(TURSO_FLAG_VERIFY_REVERSIBILITY, 0, &broken_down, "")?;
    let err = match call_turso_verify(&req) {
        Ok(meta) => return Err(format!("expected broken down_sql failure, got {meta:?}")),
        Err(msg) => msg,
    };
    assert!(
        err.starts_with("Turso migration/SQL verification failed:"),
        "unexpected error: {err}"
    );

    let out_of_order = [
        TestMigration {
            version: 2,
            reversible: 1,
            no_tx: 0,
            desc: "second_first",
            up_sql: "CREATE TABLE t_a (id INTEGER PRIMARY KEY);",
            down_sql: "DROP TABLE t_a;",
        },
        TestMigration {
            version: 1,
            reversible: 1,
            no_tx: 0,
            desc: "first_second",
            up_sql: "CREATE TABLE t_b (id INTEGER PRIMARY KEY);",
            down_sql: "DROP TABLE t_b;",
        },
    ];
    let order_req = encode_turso_request(0, 0, &out_of_order, "")?;
    let order_err = match call_turso_verify(&order_req) {
        Ok(meta) => return Err(format!("expected non-monotonic failure, got {meta:?}")),
        Err(msg) => msg,
    };
    assert!(
        order_err.contains("strictly increasing"),
        "unexpected order diagnostic: {order_err}"
    );

    Ok(())
}

// ---------------------------------------------------------------------------
// 3. Vite Manifest Resolution & Static Asset Enumeration Tests
// ---------------------------------------------------------------------------

#[test]
fn vite_resolves_manifest_urls_and_handles_errors() -> Result<(), String> {
    let temp = TempTestDir::create("vite-resolve")?;
    let dir = temp.path_str()?;

    // Missing manifest returns -1.
    assert_eq!(
        call_vite_resolve(dir, "assets/styles/app.css", &mut [])?,
        VITE_ERR_MISSING_FILE
    );

    let manifest = r#"{
        "assets/styles/app.css": {
            "file": "css/app.Ab12Cd34.css",
            "src": "assets/styles/app.css",
            "isEntry": true
        },
        "assets/js/main.ts": {
            "file": "js/main.Xy98Zw76.js",
            "name": "main",
            "src": "assets/js/main.ts",
            "isEntry": true
        }
    }"#;
    fs::write(temp.path().join("manifest.json"), manifest)
        .map_err(|err| format!("failed to write manifest.json: {err}"))?;

    // Probe length (out_cap == 0) then read full path.
    let expected = "css/app.Ab12Cd34.css";
    let expected_len = i64::try_from(expected.len()).map_err(|_| String::from("len overflow"))?;
    assert_eq!(
        call_vite_resolve(dir, "assets/styles/app.css", &mut [])?,
        expected_len
    );

    // Undersized buffer returns -4.
    let mut tiny = [0_u8; 4];
    assert_eq!(
        call_vite_resolve(dir, "assets/styles/app.css", &mut tiny)?,
        VITE_ERR_BUFFER_TOO_SMALL
    );

    // Full buffer returns exact bytes.
    let mut out = [0_u8; 64];
    let written = call_vite_resolve(dir, "assets/styles/app.css", &mut out)?;
    assert_eq!(written, expected_len);
    let written_usize = usize::try_from(written).map_err(|_| String::from("written overflow"))?;
    let resolved_slice = out
        .get(..written_usize)
        .ok_or_else(|| String::from("slice out of bounds"))?;
    assert_eq!(resolved_slice, expected.as_bytes());

    // Vite `name` alias also resolves.
    let name_len = call_vite_resolve(dir, "main", &mut out)?;
    let name_usize = usize::try_from(name_len).map_err(|_| String::from("name_len overflow"))?;
    let name_slice = out
        .get(..name_usize)
        .ok_or_else(|| String::from("slice out of bounds"))?;
    assert_eq!(name_slice, b"js/main.Xy98Zw76.js");

    // Missing key returns -3.
    assert_eq!(
        call_vite_resolve(dir, "assets/does-not-exist.js", &mut [])?,
        VITE_ERR_MISSING_KEY
    );

    // Invalid empty key returns -5.
    assert_eq!(call_vite_resolve(dir, "", &mut [])?, VITE_ERR_INVALID_ARGS);

    Ok(())
}

struct ObservedAsset {
    url: String,
    mime: String,
    raw: Vec<u8>,
    immutable: i64,
}

fn setup_sample_vite_dir(
    css_bytes: &[u8],
    js_bytes: &[u8],
    txt_bytes: &[u8],
) -> Result<TempTestDir, String> {
    let temp = TempTestDir::create("vite-read")?;
    fs::create_dir_all(temp.path().join("css"))
        .map_err(|err| format!("mkdir css failed: {err}"))?;
    fs::create_dir_all(temp.path().join("js"))
        .map_err(|err| format!("mkdir js failed: {err}"))?;
    fs::write(temp.path().join("css/styles.H1.css"), css_bytes)
        .map_err(|err| format!("write css failed: {err}"))?;
    fs::write(temp.path().join("js/app.H2.js"), js_bytes)
        .map_err(|err| format!("write js failed: {err}"))?;
    fs::write(temp.path().join("robots.txt"), txt_bytes)
        .map_err(|err| format!("write txt failed: {err}"))?;

    let manifest = r#"{
        "assets/styles/main.css": { "file": "css/styles.H1.css", "isEntry": true },
        "assets/js/app.ts": { "file": "js/app.H2.js", "isEntry": true }
    }"#;
    fs::write(temp.path().join("manifest.json"), manifest)
        .map_err(|err| format!("write manifest failed: {err}"))?;
    Ok(temp)
}

fn collect_vite_entries(dir: &str, count: u64) -> Result<(Vec<ObservedAsset>, [i64; 3]), String> {
    let mut sums = [0_i64; 3];
    let mut prev_url = String::new();
    let mut observed = Vec::new();

    for idx in 0..count {
        let url_bytes = read_vite_bytes(dir, idx, VITE_KIND_URL_PATH)?;
        let url = String::from_utf8(url_bytes).map_err(|err| format!("utf8 url: {err}"))?;
        let mime_bytes = read_vite_bytes(dir, idx, VITE_KIND_CONTENT_TYPE)?;
        let mime = String::from_utf8(mime_bytes).map_err(|err| format!("utf8 mime: {err}"))?;
        let raw = read_vite_bytes(dir, idx, VITE_KIND_RAW_BYTES)?;
        let immutable = call_vite_read(dir, idx, VITE_KIND_IS_IMMUTABLE, &mut [])?;

        assert_ne!(
            url, "manifest.json",
            "manifest.json must be excluded from asset table"
        );
        assert!(
            prev_url < url,
            "entries must be sorted lexicographically: {prev_url:?} < {url:?}"
        );
        prev_url.clone_from(&url);

        let raw_len = i64::try_from(raw.len()).map_err(|_| String::from("raw len overflow"))?;
        let url_len = i64::try_from(url.len()).map_err(|_| String::from("url len overflow"))?;
        let mime_len = i64::try_from(mime.len()).map_err(|_| String::from("mime len overflow"))?;
        let [sum_raw, sum_url, sum_mime] = &mut sums;
        *sum_raw += raw_len;
        *sum_url += url_len;
        *sum_mime += mime_len;
        observed.push(ObservedAsset {
            url,
            mime,
            raw,
            immutable,
        });
    }
    Ok((observed, sums))
}

#[test]
fn vite_enumerates_assets_aliases_mimes_and_flat_rodata_totals() -> Result<(), String> {
    let css_bytes = b"body{margin:0}";
    let js_bytes = b"export const ok=1;";
    let txt_bytes = b"robots";
    let temp = setup_sample_vite_dir(css_bytes, js_bytes, txt_bytes)?;
    let dir = temp.path_str()?;

    // 3 physical files (excluding manifest.json) + 2 logical aliases = 5 entries.
    let count = call_vite_read(dir, 0, VITE_KIND_COUNT, &mut [])?;
    assert_eq!(count, 5);

    let total_raw = call_vite_read(dir, 0, VITE_KIND_TOTAL_RAW_BYTES, &mut [])?;
    let total_url = call_vite_read(dir, 0, VITE_KIND_TOTAL_URL_BYTES, &mut [])?;
    let total_mime = call_vite_read(dir, 0, VITE_KIND_TOTAL_MIME_BYTES, &mut [])?;

    let count_u64 = u64::try_from(count).map_err(|_| String::from("count overflow"))?;
    let (observed, [sum_raw, sum_url, sum_mime]) = collect_vite_entries(dir, count_u64)?;
    assert_eq!(total_raw, sum_raw);
    assert_eq!(total_url, sum_url);
    assert_eq!(total_mime, sum_mime);

    // Check hashed files are immutable (`1`), aliases & unhashed files are mutable (`0`).
    assert!(observed.iter().any(|entry| {
        entry.url == "css/styles.H1.css"
            && entry.mime == "text/css; charset=utf-8"
            && entry.raw == css_bytes
            && entry.immutable == 1
    }));
    assert!(observed.iter().any(|entry| {
        entry.url == "assets/styles/main.css"
            && entry.mime == "text/css; charset=utf-8"
            && entry.raw == css_bytes
            && entry.immutable == 0
    }));
    assert!(observed.iter().any(|entry| {
        entry.url == "assets/js/app.ts"
            && entry.mime == "application/javascript; charset=utf-8"
            && entry.raw == js_bytes
            && entry.immutable == 0
    }));
    assert!(observed.iter().any(|entry| {
        entry.url == "robots.txt"
            && entry.mime == "text/plain; charset=utf-8"
            && entry.raw == txt_bytes
            && entry.immutable == 0
    }));

    // Out-of-bounds index returns -3; unknown kind returns -5.
    assert_eq!(
        call_vite_read(dir, count_u64, VITE_KIND_URL_PATH, &mut [])?,
        VITE_ERR_MISSING_KEY
    );
    assert_eq!(
        call_vite_read(dir, 0, 99, &mut [])?,
        VITE_ERR_INVALID_ARGS
    );

    Ok(())
}

#[test]
fn vite_rejects_bad_json_unsafe_paths_and_symlinks() -> Result<(), String> {
    // 1. Traversal `..` in manifest `"file"` -> -2.
    let bad_traversal = TempTestDir::create("vite-bad-traversal")?;
    fs::write(
        bad_traversal.path().join("manifest.json"),
        r#"{ "a.js": { "file": "../escape.js" } }"#,
    )
    .map_err(|err| format!("write failed: {err}"))?;
    assert_eq!(
        call_vite_resolve(bad_traversal.path_str()?, "a.js", &mut [])?,
        VITE_ERR_BAD_JSON
    );

    // 2. Leading `/` in manifest `"file"` -> -2.
    let bad_abs = TempTestDir::create("vite-bad-abs")?;
    fs::write(
        bad_abs.path().join("manifest.json"),
        r#"{ "a.js": { "file": "/etc/passwd" } }"#,
    )
    .map_err(|err| format!("write failed: {err}"))?;
    assert_eq!(
        call_vite_resolve(bad_abs.path_str()?, "a.js", &mut [])?,
        VITE_ERR_BAD_JSON
    );

    // 3. Malformed JSON -> -2.
    let bad_json = TempTestDir::create("vite-bad-json")?;
    fs::write(bad_json.path().join("manifest.json"), "{not-valid-json")
        .map_err(|err| format!("write failed: {err}"))?;
    assert_eq!(
        call_vite_resolve(bad_json.path_str()?, "a.js", &mut [])?,
        VITE_ERR_BAD_JSON
    );

    // 4. Symlink inside static directory rejected by read_asset -> -2.
    #[cfg(unix)]
    {
        let sym_dir = TempTestDir::create("vite-symlink")?;
        let target = sym_dir.path().join("real.txt");
        fs::write(&target, b"ok").map_err(|err| format!("write failed: {err}"))?;
        std::os::unix::fs::symlink(&target, sym_dir.path().join("link.txt"))
            .map_err(|err| format!("symlink failed: {err}"))?;
        assert_eq!(
            call_vite_read(sym_dir.path_str()?, 0, VITE_KIND_COUNT, &mut [])?,
            VITE_ERR_BAD_JSON
        );
    }

    Ok(())
}

// ---------------------------------------------------------------------------
// Feature 1B: Authoritative Compile-Time Validators & Resolvers
// ---------------------------------------------------------------------------

fn decode_utf8_slice(buf: &[u8], len: usize) -> Result<String, String> {
    let slice = buf
        .get(..len)
        .ok_or_else(|| format!("length {len} exceeds buffer capacity {}", buf.len()))?;
    core::str::from_utf8(slice)
        .map(str::to_owned)
        .map_err(|err| format!("invalid UTF-8 output: {err}"))
}

fn call_vite_full_url(
    static_dir: &str,
    prefix: &str,
    key: &str,
) -> Result<Result<String, (i32, String)>, String> {
    let mut out_buf = [0_u8; 512];
    let mut out_len = 0_usize;
    let mut err_buf = [0_u8; 512];
    let mut err_len = 0_usize;
    // SAFETY: stack buffers match declared lengths and capacities.
    let rc = unsafe {
        mandrill_comptime_vite_resolve_full_url_v1(
            static_dir.as_ptr(),
            static_dir.len(),
            prefix.as_ptr(),
            prefix.len(),
            key.as_ptr(),
            key.len(),
            out_buf.as_mut_ptr(),
            out_buf.len(),
            &raw mut out_len,
            err_buf.as_mut_ptr(),
            err_buf.len(),
            &raw mut err_len,
        )
    };
    if rc == COMPTIME_OK {
        assert_eq!(err_len, 0);
        Ok(Ok(decode_utf8_slice(&out_buf, out_len)?))
    } else {
        Ok(Err((rc, decode_utf8_slice(&err_buf, err_len)?)))
    }
}

type RouteParseOutcome = Result<(String, String, u32), (i32, String)>;

fn call_parse_route(prefix: &str, pattern: &str) -> Result<RouteParseOutcome, String> {
    let mut sig_buf = [0_u8; 512];
    let mut sig_len = 0_usize;
    let mut params_buf = [0_u8; 512];
    let mut params_len = 0_usize;
    let mut flags = u32::MAX;
    let mut err_buf = [0_u8; 512];
    let mut err_len = 0_usize;
    // SAFETY: stack buffers match declared lengths and capacities.
    let rc = unsafe {
        mandrill_comptime_parse_route_pattern_v1(
            prefix.as_ptr(),
            prefix.len(),
            pattern.as_ptr(),
            pattern.len(),
            sig_buf.as_mut_ptr(),
            sig_buf.len(),
            &raw mut sig_len,
            params_buf.as_mut_ptr(),
            params_buf.len(),
            &raw mut params_len,
            &raw mut flags,
            err_buf.as_mut_ptr(),
            err_buf.len(),
            &raw mut err_len,
        )
    };
    if rc == COMPTIME_OK {
        assert_eq!(err_len, 0);
        let sig = decode_utf8_slice(&sig_buf, sig_len)?;
        let params = decode_utf8_slice(&params_buf, params_len)?;
        Ok(Ok((sig, params, flags)))
    } else {
        Ok(Err((rc, decode_utf8_slice(&err_buf, err_len)?)))
    }
}

fn call_validate_pipeline(
    phase: u32,
    name: &str,
    key: &str,
    val: &str,
) -> Result<Result<(), (i32, String)>, String> {
    let mut err_buf = [0_u8; 512];
    let mut err_len = 0_usize;
    // SAFETY: stack buffers match declared lengths and capacities.
    let rc = unsafe {
        mandrill_comptime_validate_pipeline_stage_v1(
            phase,
            name.as_ptr(),
            name.len(),
            key.as_ptr(),
            key.len(),
            val.as_ptr(),
            val.len(),
            err_buf.as_mut_ptr(),
            err_buf.len(),
            &raw mut err_len,
        )
    };
    if rc == COMPTIME_OK {
        assert_eq!(err_len, 0);
        Ok(Ok(()))
    } else {
        Ok(Err((rc, decode_utf8_slice(&err_buf, err_len)?)))
    }
}

fn call_canonicalize_bcp47(raw: &str) -> Result<Result<String, (i32, String)>, String> {
    let mut out_buf = [0_u8; 256];
    let mut out_len = 0_usize;
    let mut err_buf = [0_u8; 512];
    let mut err_len = 0_usize;
    // SAFETY: stack buffers match declared lengths and capacities.
    let rc = unsafe {
        mandrill_comptime_canonicalize_bcp47_v1(
            raw.as_ptr(),
            raw.len(),
            out_buf.as_mut_ptr(),
            out_buf.len(),
            &raw mut out_len,
            err_buf.as_mut_ptr(),
            err_buf.len(),
            &raw mut err_len,
        )
    };
    if rc == COMPTIME_OK {
        assert_eq!(err_len, 0);
        Ok(Ok(decode_utf8_slice(&out_buf, out_len)?))
    } else {
        Ok(Err((rc, decode_utf8_slice(&err_buf, err_len)?)))
    }
}

fn call_validate_html_ident(
    kind: u32,
    ident: &str,
) -> Result<Result<u8, (i32, String)>, String> {
    let mut is_void = 0xFF_u8;
    let mut err_buf = [0_u8; 512];
    let mut err_len = 0_usize;
    // SAFETY: stack buffers match declared lengths and capacities.
    let rc = unsafe {
        mandrill_comptime_validate_html_ident_v1(
            kind,
            ident.as_ptr(),
            ident.len(),
            &raw mut is_void,
            err_buf.as_mut_ptr(),
            err_buf.len(),
            &raw mut err_len,
        )
    };
    if rc == COMPTIME_OK {
        assert_eq!(err_len, 0);
        Ok(Ok(is_void))
    } else {
        Ok(Err((rc, decode_utf8_slice(&err_buf, err_len)?)))
    }
}

#[test]
fn vite_resolve_full_url_joins_prefixes_validates_rfc3986_and_probes_size() -> Result<(), String> {
    let tmp = TempTestDir::create("vite-full-url")?;
    let manifest = r#"{
        "src/main.ts": { "file": "assets/app-deadbeef.js", "name": "app" },
        "src/bad.ts": { "file": "assets/bad space.js" }
    }"#;
    fs::write(tmp.path().join("manifest.json"), manifest)
        .map_err(|err| format!("write manifest failed: {err}"))?;
    let dir = tmp.path_str()?;

    assert_eq!(
        call_vite_full_url(dir, "", "src/main.ts")?,
        Ok(String::from("assets/app-deadbeef.js"))
    );
    assert_eq!(
        call_vite_full_url(dir, "/", "src/main.ts")?,
        Ok(String::from("/assets/app-deadbeef.js"))
    );
    assert_eq!(
        call_vite_full_url(dir, "/static", "src/main.ts")?,
        Ok(String::from("/static/assets/app-deadbeef.js"))
    );
    assert_eq!(
        call_vite_full_url(dir, "/static/", "src/main.ts")?,
        Ok(String::from("/static/assets/app-deadbeef.js"))
    );
    assert_eq!(
        call_vite_full_url(dir, "static/", "app")?,
        Ok(String::from("static/assets/app-deadbeef.js"))
    );
    assert_eq!(
        call_vite_full_url(dir, "https://cdn.example.com", "src/main.ts")?,
        Ok(String::from("https://cdn.example.com/assets/app-deadbeef.js"))
    );
    assert_eq!(
        call_vite_full_url(dir, "https://cdn.example.com/v1/", "src/main.ts")?,
        Ok(String::from("https://cdn.example.com/v1/assets/app-deadbeef.js"))
    );

    // Two-pass size probe (`out_cap == 0`, null `out_ptr`).
    let mut probed_len = 0_usize;
    let mut err_buf = [0_u8; 256];
    let mut err_len = 0_usize;
    let expected = "/static/assets/app-deadbeef.js";
    // SAFETY: null `out_ptr` with `out_cap == 0` is explicitly supported for size probing.
    let probe_rc = unsafe {
        mandrill_comptime_vite_resolve_full_url_v1(
            dir.as_ptr(),
            dir.len(),
            "/static".as_ptr(),
            "/static".len(),
            "src/main.ts".as_ptr(),
            "src/main.ts".len(),
            core::ptr::null_mut(),
            0,
            &raw mut probed_len,
            err_buf.as_mut_ptr(),
            err_buf.len(),
            &raw mut err_len,
        )
    };
    assert_eq!(probe_rc, COMPTIME_ERR_BUFFER_TOO_SMALL);
    assert_eq!(probed_len, expected.len());
    assert!(err_len > 0);

    // Reject missing key, missing directory, unsafe/malformed prefixes, and bad RFC 3986 manifest file.
    let missing_key = call_vite_full_url(dir, "/static", "src/missing.ts")?;
    assert!(matches!(missing_key, Err((COMPTIME_ERR_MISSING_KEY, _))));

    let missing_dir = call_vite_full_url("/nonexistent/vite/dir", "/static", "src/main.ts")?;
    assert!(matches!(missing_dir, Err((COMPTIME_ERR_NOT_FOUND, _))));

    let bad_manifest_seg = call_vite_full_url(dir, "/static", "src/bad.ts")?;
    assert!(matches!(bad_manifest_seg, Err((COMPTIME_ERR_BAD_MANIFEST, _))));

    for bad_prefix in [
        "//evil.com/static",
        "/static//v1",
        "/static//",
        "/static/../secret",
        "/static/./assets",
        "/static?v=1",
        "/static#frag",
        "javascript:alert(1)",
        "/static/bad space",
        "/static/%ZZ",
        "https://user:pass@cdn.example.com/static",
    ] {
        let res = call_vite_full_url(dir, bad_prefix, "src/main.ts")?;
        assert!(
            matches!(res, Err((COMPTIME_ERR_INVALID_ARG, ref msg)) if !msg.is_empty()),
            "expected prefix '{bad_prefix}' to be rejected, got {res:?}"
        );
    }

    Ok(())
}

#[test]
fn parse_route_pattern_validates_normalizes_and_rejects_malformed_patterns() -> Result<(), String> {
    assert_eq!(
        call_parse_route("", "/")?,
        Ok((String::from("/"), String::new(), 0))
    );
    assert_eq!(
        call_parse_route("/api/", "/")?,
        Ok((String::from("/api"), String::new(), 0))
    );
    assert_eq!(
        call_parse_route("/", "/users/{id}")?,
        Ok((String::from("/users/{}"), String::from("id"), 0))
    );
    assert_eq!(
        call_parse_route("/{lang}", "/menu/{slug}")?,
        Ok((String::from("/{}/menu/{}"), String::from("lang\nslug"), 0))
    );
    assert_eq!(
        call_parse_route("/api/", "/orders/{order_id}")?,
        Ok((String::from("/api/orders/{}"), String::from("order_id"), 0))
    );
    assert_eq!(
        call_parse_route("", "/editorial/*traverse")?,
        Ok((
            String::from("/editorial/{*}"),
            String::from("traverse"),
            COMPTIME_ROUTE_FLAG_WILDCARD
        ))
    );
    assert_eq!(
        call_parse_route("/cms", "/files/{*subpath}")?,
        Ok((
            String::from("/cms/files/{*}"),
            String::from("subpath"),
            COMPTIME_ROUTE_FLAG_WILDCARD
        ))
    );

    // Two-pass size probe populates BOTH `out_sig_len` and `out_params_len` + `out_flags`.
    let mut sig_len = 0_usize;
    let mut params_len = 0_usize;
    let mut flags = 0_u32;
    let mut err_buf = [0_u8; 256];
    let mut err_len = 0_usize;
    // SAFETY: null output pointers with zero capacities are valid for probing exact lengths.
    let probe_rc = unsafe {
        mandrill_comptime_parse_route_pattern_v1(
            "/{lang}".as_ptr(),
            "/{lang}".len(),
            "/docs/*traverse".as_ptr(),
            "/docs/*traverse".len(),
            core::ptr::null_mut(),
            0,
            &raw mut sig_len,
            core::ptr::null_mut(),
            0,
            &raw mut params_len,
            &raw mut flags,
            err_buf.as_mut_ptr(),
            err_buf.len(),
            &raw mut err_len,
        )
    };
    assert_eq!(probe_rc, COMPTIME_ERR_BUFFER_TOO_SMALL);
    assert_eq!(sig_len, "/{}/docs/{*}".len());
    assert_eq!(params_len, "lang\ntraverse".len());
    assert_eq!(flags, COMPTIME_ROUTE_FLAG_WILDCARD);

    // Reject empty pattern, missing leading '/', unclosed '{', stray '}', empty '{}',
    // duplicate captures, invalid capture chars, non-terminal wildcards, '?', '#', empty segments.
    for (prefix, pattern) in [
        ("", ""),
        ("", "users"),
        ("api", "/users"),
        ("", "/users/{id"),
        ("", "/users/id}"),
        ("", "/users/{}"),
        ("", "/users/{*}"),
        ("", "/users/*"),
        ("", "/users/{bad-name}"),
        ("", "/users/{a}{b}"),
        ("", "/users/{id}/posts/{id}"),
        ("/{id}", "/posts/{id}"),
        ("", "/files/*rest/more"),
        ("", "/files/{*rest}/more"),
        ("/files/*rest", "/more"),
        ("", "/items?x=1"),
        ("", "/items#top"),
        ("", "/items/bad seg"),
        ("", "/items//sub"),
        ("", "/items/"),
        ("/api//", "/users"),
    ] {
        let res = call_parse_route(prefix, pattern)?;
        assert!(
            matches!(res, Err((COMPTIME_ERR_INVALID_ARG, ref msg)) if !msg.is_empty()),
            "expected ({prefix:?}, {pattern:?}) to fail, got {res:?}"
        );
    }

    Ok(())
}

#[test]
fn validate_pipeline_stage_accepts_valid_phases_and_aliases() -> Result<(), String> {
    // Valid stages across all 4 phases (both snake_case and kebab-case aliases).
    for (phase, name, key, val) in [
        (COMPTIME_PIPELINE_PHASE_BEFORE, "security_headers", "", ""),
        (COMPTIME_PIPELINE_PHASE_BEFORE, "security-headers", "", ""),
        (COMPTIME_PIPELINE_PHASE_AFTER, "security_headers", "", ""),
        (COMPTIME_PIPELINE_PHASE_AFTER, "security-headers", "", ""),
        (
            COMPTIME_PIPELINE_PHASE_BEFORE,
            "pinned_localization",
            "catalog",
            "cafe",
        ),
        (
            COMPTIME_PIPELINE_PHASE_BEFORE,
            "pinned-localization",
            "catalog",
            "cafe",
        ),
        (COMPTIME_PIPELINE_PHASE_BEFORE, "csp_nonce", "", ""),
        (COMPTIME_PIPELINE_PHASE_BEFORE, "csp-nonce", "", ""),
        (COMPTIME_PIPELINE_PHASE_BEFORE, "locale_extract", "", ""),
        (COMPTIME_PIPELINE_PHASE_BEFORE, "body_limit", "", "1048576"),
        (COMPTIME_PIPELINE_PHASE_BEFORE, "body-limit", "", "65536"),
        (
            COMPTIME_PIPELINE_PHASE_PRECONDITIONS,
            "etag_preconditions",
            "",
            "",
        ),
        (
            COMPTIME_PIPELINE_PHASE_PRECONDITIONS,
            "etag-preconditions",
            "",
            "",
        ),
        (COMPTIME_PIPELINE_PHASE_AFTER, "etag", "", ""),
        (
            COMPTIME_PIPELINE_PHASE_AFTER,
            "compression",
            "encoding",
            "zstd",
        ),
        (
            COMPTIME_PIPELINE_PHASE_AFTER,
            "output_cache",
            "policy",
            "menu",
        ),
        (
            COMPTIME_PIPELINE_PHASE_AFTER,
            "output-cache",
            "policy",
            "menu",
        ),
        (
            COMPTIME_PIPELINE_PHASE_AFTER,
            "cache_control",
            "",
            "public, max-age=60",
        ),
        (
            COMPTIME_PIPELINE_PHASE_AFTER,
            "cache-control",
            "",
            "no-store",
        ),
        (
            COMPTIME_PIPELINE_PHASE_AFTER,
            "set_header",
            "x-frame-options",
            "DENY",
        ),
        (
            COMPTIME_PIPELINE_PHASE_AFTER,
            "set-header",
            "x-app",
            "mandrill",
        ),
        (
            COMPTIME_PIPELINE_PHASE_ON_EXIT,
            "metrics",
            "namespace",
            "cafe",
        ),
        (COMPTIME_PIPELINE_PHASE_ON_EXIT, "audit", "", ""),
        (COMPTIME_PIPELINE_PHASE_ON_EXIT, "access_log", "", ""),
        (COMPTIME_PIPELINE_PHASE_ON_EXIT, "access-log", "", ""),
        (
            COMPTIME_PIPELINE_PHASE_AFTER,
            "custom-stage",
            "x-custom",
            "ok",
        ),
    ] {
        let res = call_validate_pipeline(phase, name, key, val)?;
        assert_eq!(res, Ok(()), "expected ({phase}, {name}) to succeed");
    }

    Ok(())
}

#[test]
fn validate_pipeline_stage_rejects_conflicts_and_invalid_parameters() -> Result<(), String> {
    // Incompatible phase placements return `COMPTIME_ERR_CONFLICT` with "Invalid pipeline stage".
    for (phase, name) in [
        (COMPTIME_PIPELINE_PHASE_BEFORE, "compression"),
        (COMPTIME_PIPELINE_PHASE_BEFORE, "output-cache"),
        (COMPTIME_PIPELINE_PHASE_BEFORE, "set_header"),
        (COMPTIME_PIPELINE_PHASE_BEFORE, "etag"),
        (COMPTIME_PIPELINE_PHASE_BEFORE, "metrics"),
        (COMPTIME_PIPELINE_PHASE_PRECONDITIONS, "security_headers"),
        (COMPTIME_PIPELINE_PHASE_ON_EXIT, "security-headers"),
        (COMPTIME_PIPELINE_PHASE_AFTER, "pinned_localization"),
        (COMPTIME_PIPELINE_PHASE_AFTER, "body_limit"),
        (COMPTIME_PIPELINE_PHASE_AFTER, "etag_preconditions"),
        (COMPTIME_PIPELINE_PHASE_AFTER, "access-log"),
    ] {
        let res = call_validate_pipeline(phase, name, "", "")?;
        assert!(
            matches!(res, Err((COMPTIME_ERR_CONFLICT, ref msg)) if msg.contains("Invalid pipeline stage")),
            "expected phase conflict for ({phase}, {name}), got {res:?}"
        );
    }

    // Invalid phase codes, names, CTL/CR/LF headers, empty set_header/cache_control, bad body_limit.
    for (phase, name, key, val) in [
        (4, "compression", "", ""),
        (COMPTIME_PIPELINE_PHASE_BEFORE, "", "", ""),
        (COMPTIME_PIPELINE_PHASE_BEFORE, "bad stage", "", ""),
        (COMPTIME_PIPELINE_PHASE_AFTER, "set_header", "", "val"),
        (
            COMPTIME_PIPELINE_PHASE_AFTER,
            "set_header",
            "bad header",
            "val",
        ),
        (
            COMPTIME_PIPELINE_PHASE_AFTER,
            "set_header",
            "x-ok",
            "bad\r\nvalue",
        ),
        (
            COMPTIME_PIPELINE_PHASE_AFTER,
            "set_header",
            "x-bad\n",
            "val",
        ),
        (COMPTIME_PIPELINE_PHASE_AFTER, "cache_control", "", ""),
        (COMPTIME_PIPELINE_PHASE_BEFORE, "body_limit", "", ""),
        (COMPTIME_PIPELINE_PHASE_BEFORE, "body_limit", "", "0"),
        (COMPTIME_PIPELINE_PHASE_BEFORE, "body_limit", "", "-10"),
        (COMPTIME_PIPELINE_PHASE_BEFORE, "body_limit", "", "abc"),
        (
            COMPTIME_PIPELINE_PHASE_ON_EXIT,
            "metrics",
            "namespace",
            "bad\nval",
        ),
    ] {
        let res = call_validate_pipeline(phase, name, key, val)?;
        assert!(
            matches!(res, Err((COMPTIME_ERR_INVALID_ARG, ref msg)) if !msg.is_empty()),
            "expected invalid arg for ({phase}, {name}, {key:?}, {val:?}), got {res:?}"
        );
    }

    Ok(())
}

#[test]
fn canonicalize_bcp47_normalizes_subtags_and_rejects_invalid_tags() -> Result<(), String> {
    for (raw, expected) in [
        ("en", "en"),
        ("en-us", "en-US"),
        ("EN_US", "en-US"),
        ("fr-fr", "fr-FR"),
        ("FR_fr", "fr-FR"),
        ("zh-hant-tw", "zh-Hant-TW"),
        ("ZH_HANT_TW", "zh-Hant-TW"),
        ("es-419", "es-419"),
        ("ES_419", "es-419"),
        ("sr-cyrl-rs", "sr-Cyrl-RS"),
        ("de-de-u-co-phonebk", "de-DE-u-co-phonebk"),
        ("en-ca-x-ca", "en-CA-x-ca"),
        ("az-latn-x-latn", "az-Latn-x-latn"),
        ("zh-yue-hant-hk", "zh-yue-Hant-HK"),
        ("en-gb-oed", "en-GB-oed"),
    ] {
        assert_eq!(
            call_canonicalize_bcp47(raw)?,
            Ok(String::from(expected)),
            "failed canonicalizing '{raw}'"
        );
    }

    // Two-pass size probe.
    let mut probed_len = 0_usize;
    let mut err_buf = [0_u8; 256];
    let mut err_len = 0_usize;
    // SAFETY: null `out_ptr` with `out_cap == 0` probes exact output length.
    let probe_rc = unsafe {
        mandrill_comptime_canonicalize_bcp47_v1(
            "zh_hant_tw".as_ptr(),
            "zh_hant_tw".len(),
            core::ptr::null_mut(),
            0,
            &raw mut probed_len,
            err_buf.as_mut_ptr(),
            err_buf.len(),
            &raw mut err_len,
        )
    };
    assert_eq!(probe_rc, COMPTIME_ERR_BUFFER_TOO_SMALL);
    assert_eq!(probed_len, "zh-Hant-TW".len());

    for invalid in [
        "",
        " en-US",
        "-en",
        "en-",
        "_en",
        "en_",
        "en--US",
        "en__US",
        "en-_US",
        "e",
        "123-US",
        "abcdefghi",
        "en-US-a",
        "en-US-u-ca-u-co",
        "en-US-1994-1994",
        "en/US",
        "en.US",
    ] {
        let res = call_canonicalize_bcp47(invalid)?;
        assert!(
            matches!(res, Err((COMPTIME_ERR_INVALID_ARG, ref msg)) if !msg.is_empty()),
            "expected BCP-47 tag '{invalid}' to be rejected, got {res:?}"
        );
    }

    Ok(())
}

#[test]
fn validate_html_ident_checks_tags_void_elements_and_rejects_inline_handlers() -> Result<(), String>
{
    // All 14 HTML5 void elements must report `out_is_void == 1` (case-insensitive).
    for void_tag in [
        "area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "param",
        "source", "track", "wbr", "BR", "IMG", "Input",
    ] {
        assert_eq!(
            call_validate_html_ident(COMPTIME_HTML_IDENT_TAG, void_tag)?,
            Ok(1),
            "expected void tag '{void_tag}' to set is_void=1"
        );
    }

    // Standard, SVG, and custom elements report `out_is_void == 0`.
    for non_void_tag in ["div", "span", "section", "h1", "svg", "ui-dialog", "my-card"] {
        assert_eq!(
            call_validate_html_ident(COMPTIME_HTML_IDENT_TAG, non_void_tag)?,
            Ok(0),
            "expected non-void tag '{non_void_tag}' to set is_void=0"
        );
    }

    // Invalid tags rejected.
    for bad_tag in [
        "",
        "1div",
        "-div",
        "div onclick=1",
        "div>script",
        "div_bad",
        "div:ns",
        "div/x",
        "<div",
    ] {
        let res = call_validate_html_ident(COMPTIME_HTML_IDENT_TAG, bad_tag)?;
        assert!(
            matches!(res, Err((COMPTIME_ERR_INVALID_ARG, ref msg)) if !msg.is_empty()),
            "expected tag '{bad_tag}' to be rejected, got {res:?}"
        );
    }

    // Valid HTML5, ARIA, SVG, and Datastar attributes succeed with `out_is_void == 0`.
    for good_attr in [
        "id",
        "class",
        "href",
        "aria-label",
        "data-on:click",
        "data-on:keydown__window",
        "data-attr:aria-expanded",
        "xlink:href",
        "shadowrootmode",
    ] {
        assert_eq!(
            call_validate_html_ident(COMPTIME_HTML_IDENT_ATTR, good_attr)?,
            Ok(0),
            "expected attribute '{good_attr}' to be accepted"
        );
    }

    // Inline `on*` handlers and malformed attributes rejected.
    for bad_attr in [
        "",
        "on",
        "onclick",
        "ONCLICK",
        "onLoad",
        "onerror",
        "onmouseover",
        "bad attr",
        "a=b",
        "a>b",
        "a<b",
        "a/b",
        "a\"b",
        "a'b",
        "a\nb",
        "a\tb",
        "a\x7fb",
    ] {
        let res = call_validate_html_ident(COMPTIME_HTML_IDENT_ATTR, bad_attr)?;
        assert!(
            matches!(res, Err((COMPTIME_ERR_INVALID_ARG, ref msg)) if !msg.is_empty()),
            "expected attribute '{bad_attr}' to be rejected, got {res:?}"
        );
    }

    // Unknown kind rejected.
    let bad_kind = call_validate_html_ident(2, "div")?;
    assert!(matches!(bad_kind, Err((COMPTIME_ERR_INVALID_ARG, _))));

    // Nullable `out_is_void` works cleanly for attribute validation.
    let mut err_buf = [0_u8; 128];
    let mut err_len = 0_usize;
    // SAFETY: `out_is_void` is explicitly nullable; `err_buf` matches `err_buf.len()`.
    let rc_null_void = unsafe {
        mandrill_comptime_validate_html_ident_v1(
            COMPTIME_HTML_IDENT_ATTR,
            "data-on:click".as_ptr(),
            "data-on:click".len(),
            core::ptr::null_mut(),
            err_buf.as_mut_ptr(),
            err_buf.len(),
            &raw mut err_len,
        )
    };
    assert_eq!(rc_null_void, COMPTIME_OK);
    assert_eq!(err_len, 0);

    Ok(())
}
