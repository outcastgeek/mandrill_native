//! Phase 2 full-subsystem integration tests for `crates/mandrill_runtime`.
//!
//! Exercises the zero-JSON `#[repr(C)]` C ABI across all workspace Rust Effect subsystems:
//! 1. `abi_v2_all_struct_sizes_match_rust`
//! 2. `effect_ops_cron_cache_random_json_writer`
//! 3. `tokio_timer_and_rayon_zstd_sha256_via_event_ring`
//! 4. `http_reversible_routes_pipeline_pre_post_and_synthetic_request`
//! 5. `html_sink_escaping_suspense_and_datastar_sse`
//! 6. `sql_turso_mvcc_concurrent_tx_and_reversible_migrations`
//! 7. `identity_signup_login_toctou_role_claims_csrf_and_encrypted_session`
//! 8. `web_csp_cors_pinned_catalog_i18n_and_prometheus`
//! 9. `cms_ui_sdk_default_page_override_and_capability_call_roundtrip`
//! 10. `otel_w3c_traceparent_spans_and_zero_leak_shutdown`

use core::mem::{align_of, size_of};
use mandrill_runtime::abi::{
    MANDRILL_ABI_VERSION, MANDRILL_EVENT_FLAG_SQL_ROWSET, MANDRILL_EVENT_FLAG_SQL_TX,
    MANDRILL_ROUTE_FLAG_TRAVERSE, MandrillAbiInfo, MandrillBorrowedSlice,
    MandrillBudgetConfig,
    MandrillCmsCapabilityKind, MandrillCmsResourceSpec, MandrillCookieSameSite,
    MandrillDatastarMode, MandrillDemandReport, MandrillErrorDetail, MandrillEvent,
    MandrillEventKind, MandrillHeaderPair, MandrillHttpClientRequest, MandrillHttpRequestHead,
    MandrillHttpResponseHead, MandrillIdentityAuthCtx, MandrillIdentityConfig,
    MandrillIdentityGrantKind, MandrillMemoryStats, MandrillOtelSpanSpec,
    MandrillPipelinePhase, MandrillPipelineStageSpec, MandrillRayonJobKind, MandrillRouteSpec,
    MandrillRuntime, MandrillShutdownReport, MandrillSqlCell, MandrillSqlMigrationSpec,
    MandrillSqlParam, MandrillSqlParamKind, MandrillSqlTxMode, MandrillStatus,
    MandrillWebSecurityConfig,
};
use mandrill_runtime::{
    mandrill_cms_complete_capability_call, mandrill_cms_register_resource,
    mandrill_cms_render_list_page_with_data, mandrill_cms_request_list_page,
    mandrill_cms_set_page_override, mandrill_effect_cache_get,
    mandrill_effect_cache_invalidate, mandrill_effect_cache_put, mandrill_effect_config_env_get,
    mandrill_effect_cron_next_utc, mandrill_effect_json_parse, mandrill_effect_json_writer_begin,
    mandrill_effect_json_writer_begin_array, mandrill_effect_json_writer_begin_object,
    mandrill_effect_json_writer_end_array, mandrill_effect_json_writer_end_object,
    mandrill_effect_json_writer_field_bool, mandrill_effect_json_writer_field_i64,
    mandrill_effect_json_writer_field_str, mandrill_effect_json_writer_finish,
    mandrill_effect_json_writer_key, mandrill_effect_json_writer_value_i64,
    mandrill_effect_json_writer_value_null, mandrill_effect_json_writer_value_str,
    mandrill_effect_random_bytes, mandrill_effect_random_range, mandrill_effect_random_u64,
    mandrill_event_release_payload, mandrill_html_datastar_patch_elements,
    mandrill_html_datastar_patch_signals, mandrill_html_sink_attr, mandrill_html_sink_close_tag,
    mandrill_html_sink_create, mandrill_html_sink_finish, mandrill_html_sink_open_tag,
    mandrill_html_sink_text, mandrill_html_sink_url_attr, mandrill_html_suspense_begin,
    mandrill_html_suspense_finish, mandrill_html_suspense_submit_slot,
    mandrill_http_request_head, mandrill_http_request_header, mandrill_http_request_route_param,
    mandrill_http_request_snapshot, mandrill_http_respond_bytes,
    mandrill_identity_add_role_claim, mandrill_identity_add_user_claim,
    mandrill_identity_assign_user_role, mandrill_identity_authenticate_cookie,
    mandrill_identity_check_permission, mandrill_identity_create_role,
    mandrill_identity_delete_role, mandrill_identity_grant_role_claim, mandrill_identity_init,
    mandrill_identity_init_with_config, mandrill_identity_list_roles, mandrill_identity_list_users,
    mandrill_identity_login,
    mandrill_identity_logout, mandrill_identity_mint_csrf, mandrill_identity_remove_role_claim,
    mandrill_identity_remove_user_claim, mandrill_identity_rename_role,
    mandrill_identity_revoke_role_claim, mandrill_identity_session_flash_peek,
    mandrill_identity_session_flash_pop, mandrill_identity_session_flash_push,
    mandrill_identity_signup, mandrill_identity_verify_csrf, mandrill_identity_verify_password,
    mandrill_otel_configure_runtime, mandrill_otel_configure_tracing,
    mandrill_otel_export_snapshot, mandrill_otel_log_emit, mandrill_otel_read_recent_logs,
    mandrill_otel_record_metric_labeled, mandrill_otel_shutdown_providers,
    mandrill_otel_span_add_event, mandrill_otel_span_add_link, mandrill_otel_span_end,
    mandrill_otel_span_set_attr, mandrill_otel_span_set_attr_typed, mandrill_otel_span_set_status,
    mandrill_otel_span_start, mandrill_otel_span_traceparent, mandrill_otel_submit_flush,
    mandrill_otel_validate_traceparent, mandrill_rayon_submit_hash_batch,
    mandrill_rayon_submit_job, mandrill_runtime_abi_info, mandrill_runtime_compute_demand,
    mandrill_runtime_create, mandrill_runtime_destroy, mandrill_runtime_inflight_ops,
    mandrill_runtime_last_error, mandrill_runtime_memory_report, mandrill_runtime_process_stats,
    mandrill_runtime_request_shutdown, mandrill_runtime_submit_ping, mandrill_runtime_wait_batch, mandrill_server_accept_matches,
    mandrill_server_check_same_origin, mandrill_server_cookie_get, mandrill_server_encode_url_part,
    mandrill_server_form_param, mandrill_server_format_url,
    mandrill_server_inject_synthetic_request, mandrill_server_join_encoded_path,
    mandrill_server_negotiate_accept, mandrill_server_parse_set_cookie_pair,
    mandrill_server_parse_traversal_segments, mandrill_server_query_param,
    mandrill_server_read_synthetic_response, mandrill_server_read_synthetic_response_packed,
    mandrill_server_register_pipeline_stage, mandrill_server_register_route,
    mandrill_server_resolve_authority, mandrill_server_reverse_route,
    mandrill_server_reverse_route_full, mandrill_server_start_listener, mandrill_sql_migrate_down,
    mandrill_sql_migrate_up, mandrill_sql_pool_close, mandrill_sql_pool_open,
    mandrill_sql_pool_query_async, mandrill_sql_rowset_cell, mandrill_sql_rowset_dims,
    mandrill_sql_rowset_release, mandrill_sql_tx_begin, mandrill_sql_tx_begin_async,
    mandrill_sql_tx_commit, mandrill_sql_tx_exec, mandrill_sql_tx_query,
    mandrill_sql_tx_rollback, mandrill_tokio_submit_timer, mandrill_web_canonicalize_locale,
    mandrill_web_check_cors_origin, mandrill_web_compute_etag, mandrill_web_configure,
    mandrill_web_culture_primary_subtag, mandrill_web_generate_csp_header,
    mandrill_web_i18n_load_dir, mandrill_web_i18n_pin_request, mandrill_web_i18n_publish,
    mandrill_web_i18n_register, mandrill_web_i18n_stage, mandrill_web_i18n_translate,
    mandrill_web_i18n_translate_args, mandrill_web_i18n_write_html_sink_args,
    mandrill_web_if_none_match, mandrill_web_negotiate_locale, mandrill_web_prometheus_inc_counter,
    mandrill_web_prometheus_scrape, mandrill_web_read_static_file_full, mandrill_ws_close,
    mandrill_ws_send_text,
};
use native_interop::BorrowedSlice;
use sha2::{Digest, Sha256};
use std::fs;
use std::io::{Read as _, Write as _};
use std::net::TcpStream;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

/// Monotonic test directory counter for unique temporary Turso database paths.
static TEMP_DIR_SEQ: AtomicU64 = AtomicU64::new(1);

/// Default partition budget supplied by this integration test suite for optional subsystems.
const SUBSYSTEM_PARTITION_BYTES: u64 = 4 * 1024 * 1024;
/// Process-region budget backing `ProgramAllocator`, AWS-LC, and zstd across this test binary.
const TEST_PROCESS_BYTES: u64 = 32 * 1024 * 1024;
/// Event ring wait timeout in milliseconds for async/CPU/CMS/OTel completions.
const WAIT_TIMEOUT_MS: u32 = 5_000;
/// Total active runtime partitions when all 9 optional partitions are enabled alongside
/// `REGION_EVENT_RING` and `REGION_TOKIO`.
const ALL_ENABLED_PARTITIONS: u32 = 11;

// ---------------------------------------------------------------------------
// Shared Test Helpers
// ---------------------------------------------------------------------------

struct TempTestDir {
    path: PathBuf,
}

impl TempTestDir {
    fn create(label: &str) -> Result<Self, String> {
        let id = TEMP_DIR_SEQ.fetch_add(1, Ordering::Relaxed);
        let pid = std::process::id();
        let path = std::env::temp_dir().join(format!("mandrill-runtime-{label}-{pid}-{id}"));
        fs::create_dir_all(&path)
            .map_err(|err| format!("failed to create temp dir {}: {err}", path.display()))?;
        Ok(Self { path })
    }

    fn file_path_string(&self, filename: &str) -> Result<String, String> {
        let joined = self.path.join(filename);
        joined
            .to_str()
            .map(ToOwned::to_owned)
            .ok_or_else(|| String::from("temp file path is not valid UTF-8"))
    }
}

impl Drop for TempTestDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.path);
    }
}

const fn bs(bytes: &[u8]) -> BorrowedSlice<u8> {
    BorrowedSlice::from_slice(bytes)
}

const fn bs_str(text: &str) -> BorrowedSlice<u8> {
    BorrowedSlice::from_slice(text.as_bytes())
}

const fn empty_pair() -> MandrillHeaderPair {
    MandrillHeaderPair {
        name: bs(&[]),
        value: bs(&[]),
    }
}

const fn header_pair(name: &str, value: &str) -> MandrillHeaderPair {
    MandrillHeaderPair {
        name: bs_str(name),
        value: bs_str(value),
    }
}

const fn empty_request_head() -> MandrillHttpRequestHead {
    MandrillHttpRequestHead {
        request_id: 0,
        route_id: 0,
        header_count: 0,
        method: bs(&[]),
        path: bs(&[]),
        query: bs(&[]),
        csp_nonce: bs(&[]),
        locale_tag: bs(&[]),
        trace_id_hi: 0,
        trace_id_lo: 0,
    }
}

const fn empty_sql_cell() -> MandrillSqlCell {
    MandrillSqlCell {
        kind: MandrillSqlParamKind::Null as u32,
        bool_val: 0,
        int_val: 0,
        float_val: 0.0,
        bytes: bs(&[]),
    }
}

const fn sql_param_i64(value: i64) -> MandrillSqlParam {
    MandrillSqlParam {
        kind: MandrillSqlParamKind::Int64 as u32,
        bool_val: 0,
        int_val: value,
        float_val: 0.0,
        bytes: bs(&[]),
    }
}

const fn sql_param_text(text: &str) -> MandrillSqlParam {
    MandrillSqlParam {
        kind: MandrillSqlParamKind::Text as u32,
        bool_val: 0,
        int_val: 0,
        float_val: 0.0,
        bytes: bs_str(text),
    }
}

const fn empty_auth_ctx() -> MandrillIdentityAuthCtx {
    MandrillIdentityAuthCtx {
        is_authenticated: 0,
        grant_mask: 0,
        policy_revision: 0,
        user_id: bs(&[]),
        concurrency_stamp: bs(&[]),
        csrf_token: bs(&[]),
    }
}

fn borrowed_utf8(slice: BorrowedSlice<u8>) -> Result<String, String> {
    // SAFETY: caller invokes this only while the owning runtime/handle is still live.
    let bytes = unsafe { slice.as_slice() }.map_err(String::from)?;
    core::str::from_utf8(bytes)
        .map(ToOwned::to_owned)
        .map_err(|err| format!("invalid UTF-8 in BorrowedSlice: {err}"))
}

fn slice_utf8(buf: &[u8], len: usize) -> Result<String, String> {
    let used = buf
        .get(..len)
        .ok_or_else(|| format!("length {len} exceeds buffer capacity {}", buf.len()))?;
    core::str::from_utf8(used)
        .map(ToOwned::to_owned)
        .map_err(|err| format!("invalid UTF-8 output: {err}"))
}

fn check_ok(status: i32, context: &str) -> Result<(), String> {
    if status == MandrillStatus::Ok.as_i32() {
        Ok(())
    } else {
        Err(format!("{context} failed with status={status}"))
    }
}

fn full_budget_config() -> Result<MandrillBudgetConfig, String> {
    let mut cfg = MandrillBudgetConfig {
        process_bytes: TEST_PROCESS_BYTES,
        event_ring_capacity: 64,
        event_ring_producers: 16,
        event_ring_takers: 4,
        panic_message_bytes: 256,
        event_ring_bytes: 0,
        tokio_workers: 2,
        tokio_task_admission: 64,
        tokio_blocking_admission: 16,
        tokio_timers: 64,
        tokio_bytes: 0,
        rayon_workers: 2,
        rayon_admission: 32,
        rayon_bytes: 0,
        server_bytes: SUBSYSTEM_PARTITION_BYTES,
        html_bytes: SUBSYSTEM_PARTITION_BYTES,
        cms_bytes: SUBSYSTEM_PARTITION_BYTES,
        sql_bytes: SUBSYSTEM_PARTITION_BYTES,
        identity_bytes: SUBSYSTEM_PARTITION_BYTES,
        web_bytes: SUBSYSTEM_PARTITION_BYTES,
        otel_bytes: SUBSYSTEM_PARTITION_BYTES,
        tracing_bytes: SUBSYSTEM_PARTITION_BYTES,
        error_detail_bytes: 1024,
        diagnostic_capacity: 64,
    };
    let mut demand = MandrillDemandReport::default();
    // SAFETY: valid stack pointers for demand query.
    let rc = unsafe { mandrill_runtime_compute_demand(&raw const cfg, &raw mut demand) };
    check_ok(rc, "mandrill_runtime_compute_demand")?;
    cfg.event_ring_bytes = demand.min_event_ring_bytes;
    cfg.tokio_bytes = demand.min_tokio_bytes;
    cfg.rayon_bytes = demand.min_rayon_bytes;
    Ok(cfg)
}

fn create_full_runtime() -> Result<*mut MandrillRuntime, String> {
    let cfg = full_budget_config()?;
    let mut rt: *mut MandrillRuntime = core::ptr::null_mut();
    // SAFETY: valid stack pointers for runtime creation.
    let rc = unsafe { mandrill_runtime_create(&raw const cfg, &raw mut rt) };
    check_ok(rc, "mandrill_runtime_create")?;
    if rt.is_null() {
        return Err(String::from("mandrill_runtime_create returned null runtime"));
    }
    Ok(rt)
}

fn destroy_expect_zero_leaks(
    rt: *mut MandrillRuntime,
    expected_partitions: u32,
) -> Result<(), String> {
    let mut report = MandrillShutdownReport::default();
    // SAFETY: transfers unique ownership of `rt` to `mandrill_runtime_destroy`.
    let rc = unsafe { mandrill_runtime_destroy(rt, &raw mut report) };
    check_ok(rc, "mandrill_runtime_destroy")?;
    assert_eq!(report.leaked_bytes, 0);
    assert_eq!(report.unsettled_handles, 0);
    assert_eq!(report.audited_partitions, expected_partitions);
    assert_eq!(report.status, MandrillStatus::Ok.as_i32());
    Ok(())
}

fn wait_one_event(rt: *mut MandrillRuntime) -> Result<MandrillEvent, String> {
    let mut batch = [MandrillEvent::empty(); 1];
    let mut count: usize = 0;
    // SAFETY: valid runtime and stack pointers for a single-event batch wait.
    let rc = unsafe {
        mandrill_runtime_wait_batch(
            rt,
            batch.as_mut_ptr(),
            batch.len(),
            WAIT_TIMEOUT_MS,
            &raw mut count,
        )
    };
    check_ok(rc, "mandrill_runtime_wait_batch")?;
    if count != 1 {
        return Err(format!("expected 1 event, got {count}"));
    }
    batch
        .first()
        .copied()
        .ok_or_else(|| String::from("event batch unexpectedly empty"))
}

fn copy_event_payload(ev: &MandrillEvent) -> Result<Vec<u8>, String> {
    let len = usize::try_from(ev.payload_len).map_err(|_| String::from("payload_len overflow"))?;
    if len == 0 {
        return Ok(Vec::new());
    }
    if ev.payload_ptr.is_null() {
        return Err(String::from("event has non-zero payload_len with null payload_ptr"));
    }
    // SAFETY: `payload_ptr` is valid immutable regional storage until `mandrill_event_release_payload`.
    let bytes = unsafe { core::slice::from_raw_parts(ev.payload_ptr, len) };
    Ok(bytes.to_vec())
}

fn build_json_object_with_count(
    rt: *mut MandrillRuntime,
    str_key: &str,
    str_val: &str,
    int_key: &str,
    int_val: i64,
) -> Result<Vec<u8>, String> {
    let mut writer_id: u64 = 0;
    // SAFETY: live runtime and valid output pointer.
    check_ok(
        unsafe { mandrill_effect_json_writer_begin(rt, 512, &raw mut writer_id) },
        "mandrill_effect_json_writer_begin",
    )?;
    // SAFETY: live runtime and valid writer handle.
    check_ok(
        unsafe { mandrill_effect_json_writer_begin_object(rt, writer_id) },
        "mandrill_effect_json_writer_begin_object",
    )?;
    // SAFETY: valid UTF-8 byte slices.
    check_ok(
        unsafe {
            mandrill_effect_json_writer_field_str(
                rt,
                writer_id,
                str_key.as_ptr(),
                str_key.len(),
                str_val.as_ptr(),
                str_val.len(),
            )
        },
        "mandrill_effect_json_writer_field_str",
    )?;
    // SAFETY: valid UTF-8 key slice.
    check_ok(
        unsafe {
            mandrill_effect_json_writer_field_i64(
                rt,
                writer_id,
                int_key.as_ptr(),
                int_key.len(),
                int_val,
            )
        },
        "mandrill_effect_json_writer_field_i64",
    )?;
    // SAFETY: live writer handle.
    check_ok(
        unsafe { mandrill_effect_json_writer_end_object(rt, writer_id) },
        "mandrill_effect_json_writer_end_object",
    )?;
    let mut out = [0_u8; 512];
    let mut out_len: usize = 0;
    // SAFETY: valid output buffer and length pointer.
    check_ok(
        unsafe {
            mandrill_effect_json_writer_finish(
                rt,
                writer_id,
                out.as_mut_ptr(),
                out.len(),
                &raw mut out_len,
            )
        },
        "mandrill_effect_json_writer_finish",
    )?;
    out.get(..out_len)
        .map(<[u8]>::to_vec)
        .ok_or_else(|| String::from("json writer out_len exceeded buffer"))
}

// ---------------------------------------------------------------------------
// (a) ABI v2 Struct Layout Verification
// ---------------------------------------------------------------------------

fn assert_core_abi_layouts(info: &MandrillAbiInfo) {
    assert_eq!(info.abi_version, MANDRILL_ABI_VERSION);
    assert_eq!(usize::try_from(info.pointer_size), Ok(size_of::<usize>()));
    assert_eq!(usize::try_from(info.abi_info_size), Ok(size_of::<MandrillAbiInfo>()));
    assert_eq!(usize::try_from(info.abi_info_align), Ok(align_of::<MandrillAbiInfo>()));
    assert_eq!(
        usize::try_from(info.budget_config_size),
        Ok(size_of::<MandrillBudgetConfig>())
    );
    assert_eq!(
        usize::try_from(info.budget_config_align),
        Ok(align_of::<MandrillBudgetConfig>())
    );
    assert_eq!(
        usize::try_from(info.demand_report_size),
        Ok(size_of::<MandrillDemandReport>())
    );
    assert_eq!(
        usize::try_from(info.demand_report_align),
        Ok(align_of::<MandrillDemandReport>())
    );
    assert_eq!(usize::try_from(info.event_size), Ok(size_of::<MandrillEvent>()));
    assert_eq!(usize::try_from(info.event_align), Ok(align_of::<MandrillEvent>()));
    assert_eq!(
        usize::try_from(info.error_detail_size),
        Ok(size_of::<MandrillErrorDetail>())
    );
    assert_eq!(
        usize::try_from(info.error_detail_align),
        Ok(align_of::<MandrillErrorDetail>())
    );
    assert_eq!(
        usize::try_from(info.memory_stats_size),
        Ok(size_of::<MandrillMemoryStats>())
    );
    assert_eq!(
        usize::try_from(info.memory_stats_align),
        Ok(align_of::<MandrillMemoryStats>())
    );
    assert_eq!(
        usize::try_from(info.shutdown_report_size),
        Ok(size_of::<MandrillShutdownReport>())
    );
    assert_eq!(
        usize::try_from(info.shutdown_report_align),
        Ok(align_of::<MandrillShutdownReport>())
    );
}

fn assert_subsystem_abi_layouts(info: &MandrillAbiInfo) {
    assert_eq!(
        usize::try_from(info.header_pair_size),
        Ok(size_of::<MandrillHeaderPair>())
    );
    assert_eq!(
        usize::try_from(info.http_request_head_size),
        Ok(size_of::<MandrillHttpRequestHead>())
    );
    assert_eq!(
        usize::try_from(info.http_response_head_size),
        Ok(size_of::<MandrillHttpResponseHead>())
    );
    assert_eq!(usize::try_from(info.sql_param_size), Ok(size_of::<MandrillSqlParam>()));
    assert_eq!(usize::try_from(info.sql_cell_size), Ok(size_of::<MandrillSqlCell>()));
    assert_eq!(
        usize::try_from(info.identity_auth_ctx_size),
        Ok(size_of::<MandrillIdentityAuthCtx>())
    );
    assert_eq!(
        usize::try_from(info.web_security_config_size),
        Ok(size_of::<MandrillWebSecurityConfig>())
    );
    assert_eq!(
        usize::try_from(info.otel_span_spec_size),
        Ok(size_of::<MandrillOtelSpanSpec>())
    );
    #[cfg(target_pointer_width = "64")]
    {
        assert_eq!(size_of::<MandrillHttpClientRequest>(), 64);
        assert_eq!(size_of::<MandrillRouteSpec>(), 56);
        assert_eq!(size_of::<MandrillPipelineStageSpec>(), 56);
        assert_eq!(size_of::<MandrillSqlMigrationSpec>(), 64);
        assert_eq!(size_of::<MandrillCmsResourceSpec>(), 72);
    }
}

#[test]
fn abi_v2_all_struct_sizes_match_rust() -> Result<(), String> {
    let mut info = MandrillAbiInfo::current();
    // SAFETY: valid stack pointer.
    check_ok(
        unsafe { mandrill_runtime_abi_info(&raw mut info) },
        "mandrill_runtime_abi_info",
    )?;
    assert_core_abi_layouts(&info);
    assert_subsystem_abi_layouts(&info);
    Ok(())
}

// ---------------------------------------------------------------------------
// (b) Effect Core: Cron, Cache, CSPRNG Random, Schema JsonWriter
// ---------------------------------------------------------------------------

fn verify_cron(rt: *mut MandrillRuntime) -> Result<(), String> {
    // Monday 2026-01-05T09:00:00Z -> next weekday 09:30:00Z (+30 min).
    let cron_expr = "0 30 9 * * 1-5";
    let start_ms: i64 = 1_767_603_600_000;
    let expected_ms: i64 = 1_767_605_400_000;
    let mut next_ms: i64 = 0;
    // SAFETY: live runtime and valid UTF-8 expression slice.
    check_ok(
        unsafe {
            mandrill_effect_cron_next_utc(
                rt,
                cron_expr.as_ptr(),
                cron_expr.len(),
                start_ms,
                &raw mut next_ms,
            )
        },
        "mandrill_effect_cron_next_utc",
    )?;
    assert_eq!(next_ms, expected_ms);

    let bad_cron = "not-a-cron";
    // SAFETY: invalid syntax must be rejected cleanly.
    let bad_rc = unsafe {
        mandrill_effect_cron_next_utc(
            rt,
            bad_cron.as_ptr(),
            bad_cron.len(),
            start_ms,
            &raw mut next_ms,
        )
    };
    assert_ne!(bad_rc, MandrillStatus::Ok.as_i32());
    Ok(())
}

fn verify_cache(rt: *mut MandrillRuntime) -> Result<(), String> {
    let key = b"menu:daily";
    let val = b"espresso-special-v2";
    // SAFETY: live runtime and valid slices.
    let put_rc = unsafe {
        mandrill_effect_cache_put(rt, key.as_ptr(), key.len(), val.as_ptr(), val.len(), 60_000)
    };
    if put_rc != MandrillStatus::Ok.as_i32() {
        let mut detail = mandrill_runtime::MandrillErrorDetail {
            subsystem: 0,
            status: 0,
            trace_id_hi: 0,
            trace_id_lo: 0,
            span_id: 0,
            message: bs(&[]),
        };
        // SAFETY: live runtime and valid detail out-pointer.
        let _ = unsafe { mandrill_runtime::mandrill_runtime_last_error(rt, &raw mut detail) };
        let msg = borrowed_utf8(detail.message).unwrap_or_else(|_| String::from("<none>"));
        return Err(format!("mandrill_effect_cache_put failed with status={put_rc}: {msg}"));
    }
    let mut cached = [0_u8; 64];
    let mut cached_len: usize = 0;
    // SAFETY: live runtime and valid output buffer.
    check_ok(
        unsafe {
            mandrill_effect_cache_get(
                rt,
                key.as_ptr(),
                key.len(),
                cached.as_mut_ptr(),
                cached.len(),
                &raw mut cached_len,
            )
        },
        "mandrill_effect_cache_get",
    )?;
    assert_eq!(cached.get(..cached_len), Some(val.as_slice()));
    // SAFETY: live runtime and valid key slice.
    check_ok(
        unsafe { mandrill_effect_cache_invalidate(rt, key.as_ptr(), key.len()) },
        "mandrill_effect_cache_invalidate",
    )?;
    // SAFETY: invalidated key must return NotFound.
    let miss_rc = unsafe {
        mandrill_effect_cache_get(
            rt,
            key.as_ptr(),
            key.len(),
            cached.as_mut_ptr(),
            cached.len(),
            &raw mut cached_len,
        )
    };
    assert_eq!(miss_rc, MandrillStatus::NotFound.as_i32());
    Ok(())
}

fn verify_random_and_json_writer(rt: *mut MandrillRuntime) -> Result<(), String> {
    let mut first_draw = [0_u8; 32];
    let mut second_draw = [0_u8; 32];
    // SAFETY: live runtime and valid mutable buffers.
    check_ok(
        unsafe { mandrill_effect_random_bytes(rt, first_draw.as_mut_ptr(), first_draw.len()) },
        "mandrill_effect_random_bytes first",
    )?;
    // SAFETY: live runtime and valid mutable buffers.
    check_ok(
        unsafe { mandrill_effect_random_bytes(rt, second_draw.as_mut_ptr(), second_draw.len()) },
        "mandrill_effect_random_bytes second",
    )?;
    assert_ne!(first_draw, [0_u8; 32]);
    assert_ne!(first_draw, second_draw);

    let mut writer_id: u64 = 0;
    // SAFETY: live runtime and valid pointer.
    check_ok(
        unsafe { mandrill_effect_json_writer_begin(rt, 512, &raw mut writer_id) },
        "json_writer_begin",
    )?;
    // SAFETY: live writer handle.
    check_ok(
        unsafe { mandrill_effect_json_writer_begin_object(rt, writer_id) },
        "json_writer_begin_object",
    )?;
    let (sk, sv, ik, bk) = ("service", "mandrill\"native", "version", "ready");
    // SAFETY: valid slices.
    check_ok(
        unsafe {
            mandrill_effect_json_writer_field_str(
                rt,
                writer_id,
                sk.as_ptr(),
                sk.len(),
                sv.as_ptr(),
                sv.len(),
            )
        },
        "json_writer_field_str",
    )?;
    // SAFETY: valid key slice.
    check_ok(
        unsafe { mandrill_effect_json_writer_field_i64(rt, writer_id, ik.as_ptr(), ik.len(), 2) },
        "json_writer_field_i64",
    )?;
    // SAFETY: valid key slice.
    check_ok(
        unsafe { mandrill_effect_json_writer_field_bool(rt, writer_id, bk.as_ptr(), bk.len(), 1) },
        "json_writer_field_bool",
    )?;
    // SAFETY: live writer handle.
    check_ok(
        unsafe { mandrill_effect_json_writer_end_object(rt, writer_id) },
        "json_writer_end_object",
    )?;
    let mut json_buf = [0_u8; 512];
    let mut json_len: usize = 0;
    // SAFETY: valid output buffer.
    check_ok(
        unsafe {
            mandrill_effect_json_writer_finish(
                rt,
                writer_id,
                json_buf.as_mut_ptr(),
                json_buf.len(),
                &raw mut json_len,
            )
        },
        "json_writer_finish",
    )?;
    let raw_json = slice_utf8(&json_buf, json_len)?;
    let policy = effect::ParsePolicy {
        limits: effect::ParseLimits {
            bytes: std::num::NonZeroUsize::MIN.saturating_add(raw_json.len().max(1) - 1),
            depth: std::num::NonZeroUsize::MIN.saturating_add(15),
            nodes: std::num::NonZeroUsize::MIN.saturating_add(raw_json.len().saturating_add(15)),
            collection: std::num::NonZeroUsize::MIN.saturating_add(63),
            issues: std::num::NonZeroUsize::MIN,
        },
        errors: effect::SchemaErrorMode::First,
        unknown_fields: effect::UnknownFields::Ignore,
        duplicate_fields: effect::DuplicateFields::Reject,
    };
    let json_codec = effect::codec! {
        pure;
        decode: |v: &effect::JsonValue| Ok(v.clone()),
        encode: |v: &effect::JsonValue| Ok(v.clone()),
    };
    let parsed = json_codec
        .parse_str(&raw_json, policy)
        .map_err(|err| format!("invalid JSON output: {err}"))?;
    assert_eq!(parsed.get("service").and_then(effect::JsonValue::as_str), Some(sv));
    assert_eq!(parsed.get("version").and_then(effect::JsonValue::as_i64), Some(2));
    assert_eq!(parsed.get("ready").and_then(effect::JsonValue::as_bool), Some(true));
    Ok(())
}

#[test]
fn effect_ops_cron_cache_random_json_writer() -> Result<(), String> {
    let rt = create_full_runtime()?;
    verify_cron(rt)?;
    verify_cache(rt)?;
    verify_random_and_json_writer(rt)?;
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

// ---------------------------------------------------------------------------
// (c) Tokio PreparedClock Timer & Rayon SHA-256 / Zstd via Event Ring
// ---------------------------------------------------------------------------

fn run_rayon_job(
    rt: *mut MandrillRuntime,
    op_id: u64,
    kind: MandrillRayonJobKind,
    input: &[u8],
) -> Result<Vec<u8>, String> {
    // SAFETY: live runtime and valid input slice.
    check_ok(
        unsafe {
            mandrill_rayon_submit_job(rt, op_id, kind as u32, input.as_ptr(), input.len())
        },
        "mandrill_rayon_submit_job",
    )?;
    let ev = wait_one_event(rt)?;
    assert_eq!(ev.kind, MandrillEventKind::RayonCpuComplete as u32);
    assert_eq!(ev.status, MandrillStatus::Ok.as_i32());
    assert_eq!(ev.op_id, op_id);
    let payload = copy_event_payload(&ev)?;
    // SAFETY: releases regional completion payload handle after copying.
    check_ok(
        unsafe { mandrill_event_release_payload(rt, ev.resource_id) },
        "mandrill_event_release_payload",
    )?;
    Ok(payload)
}

#[test]
fn tokio_timer_and_rayon_zstd_sha256_via_event_ring() -> Result<(), String> {
    let rt = create_full_runtime()?;

    // SAFETY: live runtime.
    check_ok(
        unsafe { mandrill_tokio_submit_timer(rt, 101, 15) },
        "mandrill_tokio_submit_timer",
    )?;
    let timer_ev = wait_one_event(rt)?;
    assert_eq!(timer_ev.kind, MandrillEventKind::TimerFired as u32);
    assert_eq!(timer_ev.status, MandrillStatus::Ok.as_i32());
    assert_eq!(timer_ev.op_id, 101);

    let sample = b"mandrill-native-regional-rayon-payload-mandrill-native-regional-rayon-payload";
    let expected_sha = Sha256::digest(sample);
    let sha_bytes = run_rayon_job(rt, 102, MandrillRayonJobKind::Sha256, sample)?;
    assert_eq!(sha_bytes.as_slice(), expected_sha.as_slice());

    let compressed = run_rayon_job(rt, 103, MandrillRayonJobKind::ZstdCompress, sample)?;
    assert_ne!(compressed.as_slice(), b"");

    let decompressed = run_rayon_job(rt, 104, MandrillRayonJobKind::ZstdDecompress, &compressed)?;
    assert_eq!(decompressed.as_slice(), sample.as_slice());

    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

// ---------------------------------------------------------------------------
// (d) HTTP Reversible Routes, Layer-1 Pipeline Before/After & Synthetic Request
// ---------------------------------------------------------------------------

fn setup_routes_and_pipeline(rt: *mut MandrillRuntime) -> Result<(), String> {
    let route = MandrillRouteSpec {
        route_id: 10,
        flags: 0,
        name: bs_str("menu-detail"),
        pattern: bs_str("/{lang}/menu/{slug}"),
        method: bs_str("GET"),
    };
    // SAFETY: live runtime and valid route spec.
    check_ok(
        unsafe { mandrill_server_register_route(rt, &raw const route) },
        "mandrill_server_register_route",
    )?;

    let reverse_params = [header_pair("lang", "fr"), header_pair("slug", "espresso")];
    let mut url_buf = [0_u8; 128];
    let mut url_len: usize = 0;
    let route_name = "menu-detail";
    // SAFETY: live runtime and valid param/output pointers.
    check_ok(
        unsafe {
            mandrill_server_reverse_route(
                rt,
                route_name.as_ptr(),
                route_name.len(),
                reverse_params.as_ptr(),
                reverse_params.len(),
                url_buf.as_mut_ptr(),
                url_buf.len(),
                &raw mut url_len,
            )
        },
        "mandrill_server_reverse_route",
    )?;
    assert_eq!(slice_utf8(&url_buf, url_len)?, "/fr/menu/espresso");

    let before_stage = MandrillPipelineStageSpec {
        phase: MandrillPipelinePhase::Before as u32,
        order: 1,
        stage_name: bs_str("inject-before-header"),
        key: bs_str("x-stage-before"),
        value: bs_str("yes"),
    };
    let after_stage = MandrillPipelineStageSpec {
        phase: MandrillPipelinePhase::After as u32,
        order: 1,
        stage_name: bs_str("inject-after-header"),
        key: bs_str("x-mandrill-pipeline"),
        value: bs_str("applied"),
    };
    // SAFETY: live runtime and valid pipeline stage specs.
    check_ok(
        unsafe { mandrill_server_register_pipeline_stage(rt, &raw const before_stage) },
        "register before stage",
    )?;
    // SAFETY: live runtime and valid pipeline stage specs.
    check_ok(
        unsafe { mandrill_server_register_pipeline_stage(rt, &raw const after_stage) },
        "register after stage",
    )
}

fn inspect_synthetic_request(rt: *mut MandrillRuntime, req_id: u64) -> Result<(), String> {
    let mut head = empty_request_head();
    // SAFETY: live request handle and valid output struct.
    check_ok(
        unsafe { mandrill_http_request_head(rt, req_id, &raw mut head) },
        "mandrill_http_request_head",
    )?;
    assert_eq!(head.route_id, 10);
    assert_eq!(borrowed_utf8(head.method)?, "GET");
    assert_eq!(borrowed_utf8(head.path)?, "/fr/menu/espresso");
    assert_eq!(borrowed_utf8(head.query)?, "size=double");

    let mut saw_before_header = false;
    for idx in 0..head.header_count {
        let mut pair = empty_pair();
        // SAFETY: valid header index `< head.header_count`.
        check_ok(
            unsafe { mandrill_http_request_header(rt, req_id, idx, &raw mut pair) },
            "mandrill_http_request_header",
        )?;
        if borrowed_utf8(pair.name)?.eq_ignore_ascii_case("x-stage-before")
            && borrowed_utf8(pair.value)? == "yes"
        {
            saw_before_header = true;
        }
    }
    assert!(saw_before_header);

    let mut param_buf = [0_u8; 64];
    let mut param_len: usize = 0;
    let slug_key = "slug";
    // SAFETY: live request handle and valid buffers.
    check_ok(
        unsafe {
            mandrill_http_request_route_param(
                rt,
                req_id,
                slug_key.as_ptr(),
                slug_key.len(),
                param_buf.as_mut_ptr(),
                param_buf.len(),
                &raw mut param_len,
            )
        },
        "mandrill_http_request_route_param",
    )?;
    assert_eq!(slice_utf8(&param_buf, param_len)?, "espresso");
    Ok(())
}

fn respond_and_verify_synthetic(rt: *mut MandrillRuntime, req_id: u64) -> Result<(), String> {
    let resp_head = MandrillHttpResponseHead {
        status_code: 200,
        flags: 0,
        header_count: 0,
        headers_ptr: core::ptr::null(),
        content_type: bs_str("text/plain; charset=utf-8"),
    };
    let resp_body = b"espresso-ready";
    // SAFETY: valid response head and body slice.
    check_ok(
        unsafe {
            mandrill_http_respond_bytes(
                rt,
                req_id,
                &raw const resp_head,
                resp_body.as_ptr(),
                resp_body.len(),
            )
        },
        "mandrill_http_respond_bytes",
    )?;
    // SAFETY: second settlement of the consumed linear handle MUST be rejected.
    let dup_rc = unsafe {
        mandrill_http_respond_bytes(
            rt,
            req_id,
            &raw const resp_head,
            resp_body.as_ptr(),
            resp_body.len(),
        )
    };
    assert_ne!(dup_rc, MandrillStatus::Ok.as_i32());

    let mut out_status: u16 = 0;
    let mut out_hdrs = [0_u8; 1024];
    let mut out_hdrs_len: usize = 0;
    let mut out_body = [0_u8; 256];
    let mut out_body_len: usize = 0;
    // SAFETY: valid output buffers.
    check_ok(
        unsafe {
            mandrill_server_read_synthetic_response(
                rt,
                req_id,
                &raw mut out_status,
                out_hdrs.as_mut_ptr(),
                out_hdrs.len(),
                &raw mut out_hdrs_len,
                out_body.as_mut_ptr(),
                out_body.len(),
                &raw mut out_body_len,
            )
        },
        "mandrill_server_read_synthetic_response",
    )?;
    assert_eq!(out_status, 200);
    assert!(slice_utf8(&out_hdrs, out_hdrs_len)?.contains("x-mandrill-pipeline: applied"));
    assert_eq!(out_body.get(..out_body_len), Some(resp_body.as_slice()));
    Ok(())
}

#[test]
fn http_reversible_routes_pipeline_pre_post_and_synthetic_request() -> Result<(), String> {
    let rt = create_full_runtime()?;
    setup_routes_and_pipeline(rt)?;

    let req_headers = [header_pair("x-client", "subsystems-test")];
    let (method, path, query) = ("GET", "/fr/menu/espresso", "size=double");
    let mut req_id: u64 = 0;
    // SAFETY: live runtime and valid request slices.
    check_ok(
        unsafe {
            mandrill_server_inject_synthetic_request(
                rt,
                method.as_ptr(),
                method.len(),
                path.as_ptr(),
                path.len(),
                query.as_ptr(),
                query.len(),
                req_headers.as_ptr(),
                req_headers.len(),
                core::ptr::null(),
                0,
                &raw mut req_id,
            )
        },
        "mandrill_server_inject_synthetic_request",
    )?;
    let req_ev = wait_one_event(rt)?;
    assert_eq!(req_ev.kind, MandrillEventKind::HttpRequest as u32);
    assert_eq!(req_ev.resource_id, req_id);
    assert_eq!(req_ev.aux_id, 10);

    inspect_synthetic_request(rt, req_id)?;
    respond_and_verify_synthetic(rt, req_id)?;
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

// ---------------------------------------------------------------------------
// (e) HTML Sink Escaping, DSD Suspense & Datastar v1 SSE
// ---------------------------------------------------------------------------

fn write_simple_div_sink(
    rt: *mut MandrillRuntime,
    id_attr: &str,
    text: &str,
) -> Result<u64, String> {
    let mut sink_id: u64 = 0;
    // SAFETY: live runtime and valid pointer.
    check_ok(
        unsafe { mandrill_html_sink_create(rt, 1024, &raw mut sink_id) },
        "mandrill_html_sink_create",
    )?;
    let (div, id_k) = ("div", "id");
    // SAFETY: valid UTF-8 slices.
    check_ok(
        unsafe { mandrill_html_sink_open_tag(rt, sink_id, div.as_ptr(), div.len(), 0) },
        "open div",
    )?;
    // SAFETY: valid UTF-8 slices.
    check_ok(
        unsafe {
            mandrill_html_sink_attr(
                rt,
                sink_id,
                id_k.as_ptr(),
                id_k.len(),
                id_attr.as_ptr(),
                id_attr.len(),
            )
        },
        "div id attr",
    )?;
    // SAFETY: valid UTF-8 slice.
    check_ok(
        unsafe { mandrill_html_sink_text(rt, sink_id, text.as_ptr(), text.len()) },
        "div text",
    )?;
    // SAFETY: valid UTF-8 slice.
    check_ok(
        unsafe { mandrill_html_sink_close_tag(rt, sink_id, div.as_ptr(), div.len()) },
        "close div",
    )?;
    Ok(sink_id)
}

fn verify_html_sink_security(rt: *mut MandrillRuntime) -> Result<(), String> {
    let mut sink_id: u64 = 0;
    // SAFETY: live runtime and valid pointer.
    check_ok(
        unsafe { mandrill_html_sink_create(rt, 1024, &raw mut sink_id) },
        "mandrill_html_sink_create",
    )?;
    let (a_tag, href_attr, bad_url, good_url) = ("a", "href", "javascript:alert(1)", "/menu");
    let xss_text = "<b>XSS & \"quote\"</b>";
    // SAFETY: valid UTF-8 slices.
    check_ok(
        unsafe { mandrill_html_sink_open_tag(rt, sink_id, a_tag.as_ptr(), a_tag.len(), 0) },
        "open a",
    )?;
    // SAFETY: unsafe URL scheme MUST be rejected with ProtocolError.
    let bad_url_rc = unsafe {
        mandrill_html_sink_url_attr(
            rt,
            sink_id,
            href_attr.as_ptr(),
            href_attr.len(),
            bad_url.as_ptr(),
            bad_url.len(),
        )
    };
    assert_eq!(bad_url_rc, MandrillStatus::ProtocolError.as_i32());
    // SAFETY: valid safe relative URL.
    check_ok(
        unsafe {
            mandrill_html_sink_url_attr(
                rt,
                sink_id,
                href_attr.as_ptr(),
                href_attr.len(),
                good_url.as_ptr(),
                good_url.len(),
            )
        },
        "safe href",
    )?;
    // SAFETY: valid text and tag slices.
    check_ok(
        unsafe { mandrill_html_sink_text(rt, sink_id, xss_text.as_ptr(), xss_text.len()) },
        "escaped text",
    )?;
    // SAFETY: valid tag slice.
    check_ok(
        unsafe { mandrill_html_sink_close_tag(rt, sink_id, a_tag.as_ptr(), a_tag.len()) },
        "close a",
    )?;
    let mut html_buf = [0_u8; 1024];
    let mut html_len: usize = 0;
    // SAFETY: valid output buffer.
    check_ok(
        unsafe {
            mandrill_html_sink_finish(
                rt,
                sink_id,
                html_buf.as_mut_ptr(),
                html_buf.len(),
                &raw mut html_len,
            )
        },
        "mandrill_html_sink_finish",
    )?;
    let rendered = slice_utf8(&html_buf, html_len)?;
    assert!(rendered.contains("href=\"/menu\""));
    assert!(rendered.contains("&lt;b&gt;XSS &amp; &quot;quote&quot;&lt;/b&gt;"));
    assert!(!rendered.contains("javascript:"));
    Ok(())
}

fn verify_html_suspense(rt: *mut MandrillRuntime) -> Result<(), String> {
    let mut stream_id: u64 = 0;
    // SAFETY: live runtime and valid pointer.
    check_ok(
        unsafe { mandrill_html_suspense_begin(rt, 2, &raw mut stream_id) },
        "mandrill_html_suspense_begin",
    )?;
    let (slow_slot, slow_val) = ("orders", "slow-orders");
    let (fast_slot, fast_val) = ("kpi", "fast-kpi");
    // SAFETY: valid slices.
    check_ok(
        unsafe {
            mandrill_html_suspense_submit_slot(
                rt,
                stream_id,
                201,
                0,
                slow_slot.as_ptr(),
                slow_slot.len(),
                60,
                slow_val.as_ptr(),
                slow_val.len(),
            )
        },
        "submit slow suspense slot",
    )?;
    // SAFETY: valid slices.
    check_ok(
        unsafe {
            mandrill_html_suspense_submit_slot(
                rt,
                stream_id,
                202,
                1,
                fast_slot.as_ptr(),
                fast_slot.len(),
                0,
                fast_val.as_ptr(),
                fast_val.len(),
            )
        },
        "submit fast suspense slot",
    )?;
    let first_ev = wait_one_event(rt)?;
    let second_ev = wait_one_event(rt)?;
    assert_eq!(first_ev.kind, MandrillEventKind::HtmlSuspenseSlotReady as u32);
    assert_eq!(second_ev.kind, MandrillEventKind::HtmlSuspenseSlotReady as u32);
    assert_eq!(first_ev.op_id.saturating_add(second_ev.op_id), 403);

    let mut suspense_buf = [0_u8; 4096];
    let mut suspense_len: usize = 0;
    // SAFETY: valid output buffer.
    check_ok(
        unsafe {
            mandrill_html_suspense_finish(
                rt,
                stream_id,
                suspense_buf.as_mut_ptr(),
                suspense_buf.len(),
                &raw mut suspense_len,
            )
        },
        "mandrill_html_suspense_finish",
    )?;
    let suspense_html = slice_utf8(&suspense_buf, suspense_len)?;
    assert!(suspense_html.contains("shadowrootmode=\"open\""));
    assert!(suspense_html.contains("fast-kpi"));
    assert!(suspense_html.contains("slow-orders"));
    Ok(())
}

fn verify_datastar_sse(rt: *mut MandrillRuntime) -> Result<(), String> {
    let patch_sink = write_simple_div_sink(rt, "kpi", "42")?;
    let selector = "#kpi";
    let mut sse_buf = [0_u8; 1024];
    let mut sse_len: usize = 0;
    // SAFETY: valid selector and output buffer.
    check_ok(
        unsafe {
            mandrill_html_datastar_patch_elements(
                rt,
                selector.as_ptr(),
                selector.len(),
                MandrillDatastarMode::Outer as u32,
                patch_sink,
                sse_buf.as_mut_ptr(),
                sse_buf.len(),
                &raw mut sse_len,
            )
        },
        "mandrill_html_datastar_patch_elements",
    )?;
    let elements_sse = slice_utf8(&sse_buf, sse_len)?;
    assert!(elements_sse.contains("event: datastar-patch-elements"));
    assert!(elements_sse.contains("data: selector #kpi"));

    let signals_json = build_json_object_with_count(rt, "status", "ok", "count", 42)?;
    let mut sig_buf = [0_u8; 1024];
    let mut sig_len: usize = 0;
    // SAFETY: valid JSON slice and output buffer.
    check_ok(
        unsafe {
            mandrill_html_datastar_patch_signals(
                rt,
                signals_json.as_ptr(),
                signals_json.len(),
                sig_buf.as_mut_ptr(),
                sig_buf.len(),
                &raw mut sig_len,
            )
        },
        "mandrill_html_datastar_patch_signals",
    )?;
    assert!(slice_utf8(&sig_buf, sig_len)?.contains("event: datastar-patch-signals"));
    Ok(())
}

#[test]
fn html_sink_escaping_suspense_and_datastar_sse() -> Result<(), String> {
    let rt = create_full_runtime()?;
    verify_html_sink_security(rt)?;
    verify_html_suspense(rt)?;
    verify_datastar_sse(rt)?;
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

// ---------------------------------------------------------------------------
// (f) Turso Native MVCC Concurrent Transactions & Reversible Migrations
// ---------------------------------------------------------------------------

fn verify_turso_migrations(rt: *mut MandrillRuntime, pool_id: u64) -> Result<(), String> {
    let migrations = [
        MandrillSqlMigrationSpec {
            version: 1,
            reversible: 1,
            pad: 0,
            description: bs_str("create_items"),
            up_sql: bs_str(
                "CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT NOT NULL, price_cents INTEGER NOT NULL)",
            ),
            down_sql: bs_str("DROP TABLE items"),
        },
        MandrillSqlMigrationSpec {
            version: 2,
            reversible: 1,
            pad: 0,
            description: bs_str("add_items_sku"),
            up_sql: bs_str("ALTER TABLE items ADD COLUMN sku TEXT NOT NULL DEFAULT ''"),
            down_sql: bs_str("ALTER TABLE items DROP COLUMN sku"),
        },
    ];
    // SAFETY: live pool and valid migration slice.
    check_ok(
        unsafe { mandrill_sql_migrate_up(rt, pool_id, migrations.as_ptr(), migrations.len()) },
        "migrate up v2",
    )?;
    // SAFETY: live pool and valid migration slice; down to v1 verifies native Turso DROP COLUMN.
    check_ok(
        unsafe { mandrill_sql_migrate_down(rt, pool_id, migrations.as_ptr(), migrations.len(), 1) },
        "migrate down to v1",
    )?;
    // SAFETY: re-apply up to v2.
    check_ok(
        unsafe { mandrill_sql_migrate_up(rt, pool_id, migrations.as_ptr(), migrations.len()) },
        "re-migrate up to v2",
    )
}

fn exec_item_insert(
    rt: *mut MandrillRuntime,
    tx_id: u64,
    id: i64,
    name: &str,
    price_cents: i64,
    sku: &str,
) -> Result<(), String> {
    let insert_sql = "INSERT INTO items (id, name, price_cents, sku) VALUES (?, ?, ?, ?)";
    let params = [
        sql_param_i64(id),
        sql_param_text(name),
        sql_param_i64(price_cents),
        sql_param_text(sku),
    ];
    let mut affected: u64 = 0;
    // SAFETY: valid SQL and typed parameter array.
    check_ok(
        unsafe {
            mandrill_sql_tx_exec(
                rt,
                tx_id,
                insert_sql.as_ptr(),
                insert_sql.len(),
                params.as_ptr(),
                params.len(),
                &raw mut affected,
            )
        },
        "mandrill_sql_tx_exec insert",
    )?;
    assert_eq!(affected, 1);
    Ok(())
}

fn verify_turso_mvcc_and_read(rt: *mut MandrillRuntime, pool_id: u64) -> Result<(), String> {
    let (mut tx1, mut tx2, mut tx_rb) = (0_u64, 0_u64, 0_u64);
    // SAFETY: open two simultaneous Turso MVCC `BEGIN CONCURRENT` transactions.
    check_ok(
        unsafe {
            mandrill_sql_tx_begin(rt, pool_id, MandrillSqlTxMode::Concurrent as u32, &raw mut tx1)
        },
        "begin concurrent tx1",
    )?;
    // SAFETY: open second simultaneous MVCC concurrent transaction.
    check_ok(
        unsafe {
            mandrill_sql_tx_begin(rt, pool_id, MandrillSqlTxMode::Concurrent as u32, &raw mut tx2)
        },
        "begin concurrent tx2",
    )?;
    exec_item_insert(rt, tx1, 1, "Latte", 450, "LAT-1")?;
    exec_item_insert(rt, tx2, 2, "Mocha", 500, "MOC-2")?;
    // SAFETY: commit both concurrent MVCC transactions.
    check_ok(unsafe { mandrill_sql_tx_commit(rt, tx1) }, "commit tx1")?;
    // SAFETY: commit second concurrent MVCC transaction.
    check_ok(unsafe { mandrill_sql_tx_commit(rt, tx2) }, "commit tx2")?;

    // SAFETY: verify rollback isolation.
    check_ok(
        unsafe {
            mandrill_sql_tx_begin(
                rt,
                pool_id,
                MandrillSqlTxMode::Concurrent as u32,
                &raw mut tx_rb,
            )
        },
        "begin rollback tx",
    )?;
    exec_item_insert(rt, tx_rb, 3, "Ghost", 999, "GHO-3")?;
    // SAFETY: roll back `tx_rb`.
    check_ok(unsafe { mandrill_sql_tx_rollback(rt, tx_rb) }, "rollback tx")?;

    let mut tx_read: u64 = 0;
    // SAFETY: open deferred read tx.
    check_ok(
        unsafe {
            mandrill_sql_tx_begin(
                rt,
                pool_id,
                MandrillSqlTxMode::Deferred as u32,
                &raw mut tx_read,
            )
        },
        "begin read tx",
    )?;
    let select_sql = "SELECT id, name, price_cents, sku FROM items ORDER BY id";
    let mut rowset_id: u64 = 0;
    // SAFETY: live tx and valid SQL slice.
    check_ok(
        unsafe {
            mandrill_sql_tx_query(
                rt,
                tx_read,
                select_sql.as_ptr(),
                select_sql.len(),
                core::ptr::null(),
                0,
                &raw mut rowset_id,
            )
        },
        "select items",
    )?;
    let (mut rows, mut cols) = (0_u32, 0_u32);
    // SAFETY: live rowset handle.
    check_ok(
        unsafe { mandrill_sql_rowset_dims(rt, rowset_id, &raw mut rows, &raw mut cols) },
        "rowset dims",
    )?;
    assert_eq!((rows, cols), (2, 4));

    let mut cell = empty_sql_cell();
    // SAFETY: valid cell indices.
    check_ok(unsafe { mandrill_sql_rowset_cell(rt, rowset_id, 0, 1, &raw mut cell) }, "cell 0,1")?;
    assert_eq!(cell.kind, MandrillSqlParamKind::Text as u32);
    assert_eq!(borrowed_utf8(cell.bytes)?, "Latte");
    // SAFETY: valid cell indices.
    check_ok(unsafe { mandrill_sql_rowset_cell(rt, rowset_id, 1, 3, &raw mut cell) }, "cell 1,3")?;
    assert_eq!(borrowed_utf8(cell.bytes)?, "MOC-2");
    // SAFETY: release rowset and commit read transaction.
    check_ok(unsafe { mandrill_sql_rowset_release(rt, rowset_id) }, "release rowset")?;
    // SAFETY: commit read tx.
    check_ok(unsafe { mandrill_sql_tx_commit(rt, tx_read) }, "commit read tx")
}

#[test]
fn sql_turso_mvcc_concurrent_tx_and_reversible_migrations() -> Result<(), String> {
    let rt = create_full_runtime()?;
    let tmp = TempTestDir::create("turso-mvcc")?;
    let db_path = tmp.file_path_string("mvcc.db")?;

    let mut pool_id: u64 = 0;
    // SAFETY: live runtime and valid UTF-8 path slice (`enable_mvcc = 1`).
    check_ok(
        unsafe { mandrill_sql_pool_open(rt, db_path.as_ptr(), db_path.len(), 4, 1, &raw mut pool_id) },
        "mandrill_sql_pool_open",
    )?;
    verify_turso_migrations(rt, pool_id)?;
    verify_turso_mvcc_and_read(rt, pool_id)?;
    // SAFETY: closes SQL pool cleanly before zero-leak audit.
    check_ok(unsafe { mandrill_sql_pool_close(rt, pool_id) }, "close sql pool")?;
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

#[test]
fn shared_turso_db_app_migrations_and_identity_init_both_orders() -> Result<(), String> {
    let rt = create_full_runtime()?;
    let tmp = TempTestDir::create("shared-sql-id")?;

    // Order A: app migrations (`_sqlx_migrations`) -> `identity_init` (`_effect_identity_migrations`) -> app down/up
    let db_a = tmp.file_path_string("order-a.db")?;
    let mut pool_a: u64 = 0;
    // SAFETY: live runtime and valid UTF-8 path slice (`enable_mvcc = 1`).
    check_ok(
        unsafe { mandrill_sql_pool_open(rt, db_a.as_ptr(), db_a.len(), 4, 1, &raw mut pool_a) },
        "open pool_a",
    )?;
    verify_turso_migrations(rt, pool_a)?;
    let (_uid_a, _cookie_a) = verify_identity_signup_and_login(rt, pool_a)?;
    // Re-running app reversible migration down/up must remain cleanly isolated from identity's journal.
    verify_turso_migrations(rt, pool_a)?;
    // SAFETY: close pool_a cleanly.
    check_ok(unsafe { mandrill_sql_pool_close(rt, pool_a) }, "close pool_a")?;

    // Order B: `identity_init` first -> app migrations (`_sqlx_migrations`) -> idempotent `identity_init`
    let db_b = tmp.file_path_string("order-b.db")?;
    let mut pool_b: u64 = 0;
    // SAFETY: live runtime and valid UTF-8 path slice (`enable_mvcc = 1`).
    check_ok(
        unsafe { mandrill_sql_pool_open(rt, db_b.as_ptr(), db_b.len(), 4, 1, &raw mut pool_b) },
        "open pool_b",
    )?;
    let (_uid_b, _cookie_b) = verify_identity_signup_and_login(rt, pool_b)?;
    verify_turso_migrations(rt, pool_b)?;
    let mut cookie_key = [0_u8; 32];
    // SAFETY: live runtime and valid 32-byte key buffer.
    check_ok(
        unsafe { mandrill_effect_random_bytes(rt, cookie_key.as_mut_ptr(), cookie_key.len()) },
        "generate key for idempotent re-init",
    )?;
    // SAFETY: idempotent re-init against shared DB with both journals present.
    check_ok(
        unsafe { mandrill_identity_init(rt, pool_b, cookie_key.as_ptr(), cookie_key.len()) },
        "idempotent mandrill_identity_init",
    )?;
    // SAFETY: close pool_b cleanly.
    check_ok(unsafe { mandrill_sql_pool_close(rt, pool_b) }, "close pool_b")?;

    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

// ---------------------------------------------------------------------------
// (g) Identity Signup, Login, TOCTOU Role Claims, CSRF & Encrypted Session
// ---------------------------------------------------------------------------

fn verify_identity_signup_and_login(
    rt: *mut MandrillRuntime,
    pool_id: u64,
) -> Result<(String, String), String> {
    let mut cookie_key = [0_u8; 32];
    // SAFETY: live runtime and valid 32-byte key buffer.
    check_ok(
        unsafe { mandrill_effect_random_bytes(rt, cookie_key.as_mut_ptr(), cookie_key.len()) },
        "generate cookie key",
    )?;
    // SAFETY: live runtime, open SQL pool, and 32-byte encryption key.
    check_ok(
        unsafe { mandrill_identity_init(rt, pool_id, cookie_key.as_ptr(), cookie_key.len()) },
        "mandrill_identity_init",
    )?;

    let (email, pass, bad_pass) = ("alice@example.com", "CorrectHorseBatteryStaple!9", "wrong");
    let (mut uid_buf, mut uid_len) = ([0_u8; 128], 0_usize);
    // SAFETY: valid credentials and output buffer.
    check_ok(
        unsafe {
            mandrill_identity_signup(
                rt,
                email.as_ptr(),
                email.len(),
                pass.as_ptr(),
                pass.len(),
                uid_buf.as_mut_ptr(),
                uid_buf.len(),
                &raw mut uid_len,
            )
        },
        "mandrill_identity_signup",
    )?;
    let user_id = slice_utf8(&uid_buf, uid_len)?;
    assert_ne!(user_id, "");

    let (mut cookie_buf, mut cookie_len) = ([0_u8; 512], 0_usize);
    // SAFETY: wrong password MUST fail with Unauthorized.
    let bad_rc = unsafe {
        mandrill_identity_login(
            rt,
            email.as_ptr(),
            email.len(),
            bad_pass.as_ptr(),
            bad_pass.len(),
            cookie_buf.as_mut_ptr(),
            cookie_buf.len(),
            &raw mut cookie_len,
        )
    };
    assert_eq!(bad_rc, MandrillStatus::Unauthorized.as_i32());

    // SAFETY: correct password issues encrypted session cookie.
    check_ok(
        unsafe {
            mandrill_identity_login(
                rt,
                email.as_ptr(),
                email.len(),
                pass.as_ptr(),
                pass.len(),
                cookie_buf.as_mut_ptr(),
                cookie_buf.len(),
                &raw mut cookie_len,
            )
        },
        "mandrill_identity_login",
    )?;
    let cookie = slice_utf8(&cookie_buf, cookie_len)?;
    assert!(!cookie.contains(email));
    Ok((user_id, cookie))
}

fn verify_identity_cookie_auth(
    rt: *mut MandrillRuntime,
    user_id: &str,
    cookie: &str,
) -> Result<(), String> {
    let mut ctx = empty_auth_ctx();
    // SAFETY: authenticate encrypted cookie.
    check_ok(
        unsafe {
            mandrill_identity_authenticate_cookie(rt, cookie.as_ptr(), cookie.len(), &raw mut ctx)
        },
        "authenticate cookie",
    )?;
    assert_eq!(ctx.is_authenticated, 1);
    assert_ne!(
        ctx.grant_mask & (1_u32 << (MandrillIdentityGrantKind::SelfGrant as u32)),
        0
    );
    assert_ne!(
        ctx.grant_mask & (1_u32 << (MandrillIdentityGrantKind::RecentSelfGrant as u32)),
        0
    );
    assert_eq!(borrowed_utf8(ctx.user_id)?, user_id);
    assert_ne!(borrowed_utf8(ctx.concurrency_stamp)?, "");

    // Extract the `name=value` cookie pair before any `Set-Cookie` attributes (`; Path=/; ...`)
    // so flipping the final byte tampers with the authenticated MAC token rather than `; Path=/`.
    let cookie_pair = cookie.split(';').next().unwrap_or(cookie);
    let mut tampered = cookie_pair.as_bytes().to_vec();
    if let Some(last) = tampered.last_mut() {
        *last ^= 0x01;
    }
    // SAFETY: tampered encrypted cookie MUST fail with Unauthorized.
    let tamper_rc = unsafe {
        mandrill_identity_authenticate_cookie(rt, tampered.as_ptr(), tampered.len(), &raw mut ctx)
    };
    assert_eq!(tamper_rc, MandrillStatus::Unauthorized.as_i32());
    Ok(())
}

fn verify_identity_toctou_claims(
    rt: *mut MandrillRuntime,
    user_id: &str,
    cookie: &str,
) -> Result<(), String> {
    let (role, perm) = ("editor", "cms:articles:publish");
    let mut rev_initial: u64 = 0;
    // SAFETY: unprivileged signup MUST NOT hold `cms:articles:publish`.
    let pre_rc = unsafe {
        mandrill_identity_check_permission(
            rt,
            cookie.as_ptr(),
            cookie.len(),
            perm.as_ptr(),
            perm.len(),
            0,
            &raw mut rev_initial,
        )
    };
    assert_eq!(pre_rc, MandrillStatus::Forbidden.as_i32());

    // SAFETY: grant role claim in DB.
    check_ok(
        unsafe {
            mandrill_identity_grant_role_claim(
                rt,
                user_id.as_ptr(),
                user_id.len(),
                role.as_ptr(),
                role.len(),
                perm.as_ptr(),
                perm.len(),
            )
        },
        "grant role claim",
    )?;
    let mut rev_granted: u64 = 0;
    // SAFETY: check live permission after grant.
    check_ok(
        unsafe {
            mandrill_identity_check_permission(
                rt,
                cookie.as_ptr(),
                cookie.len(),
                perm.as_ptr(),
                perm.len(),
                0,
                &raw mut rev_granted,
            )
        },
        "check granted permission",
    )?;
    assert!(rev_granted >= 1);

    // SAFETY: revoke role claim and confirm live TOCTOU revision bump immediately forbids access.
    check_ok(
        unsafe {
            mandrill_identity_revoke_role_claim(
                rt,
                user_id.as_ptr(),
                user_id.len(),
                role.as_ptr(),
                role.len(),
                perm.as_ptr(),
                perm.len(),
            )
        },
        "revoke role claim",
    )?;
    let mut rev_revoked: u64 = 0;
    // SAFETY: valid slices.
    let post_rc = unsafe {
        mandrill_identity_check_permission(
            rt,
            cookie.as_ptr(),
            cookie.len(),
            perm.as_ptr(),
            perm.len(),
            rev_granted,
            &raw mut rev_revoked,
        )
    };
    assert_eq!(post_rc, MandrillStatus::Forbidden.as_i32());
    assert_ne!(rev_revoked, rev_granted);
    Ok(())
}

fn verify_identity_csrf(rt: *mut MandrillRuntime, cookie: &str) -> Result<(), String> {
    let (post, delete, uri, wrong_uri) = ("POST", "DELETE", "/articles/publish", "/admin/users");
    let (mut csrf_buf, mut csrf_len) = ([0_u8; 256], 0_usize);
    // SAFETY: valid slices.
    check_ok(
        unsafe {
            mandrill_identity_mint_csrf(
                rt,
                cookie.as_ptr(),
                cookie.len(),
                post.as_ptr(),
                post.len(),
                uri.as_ptr(),
                uri.len(),
                csrf_buf.as_mut_ptr(),
                csrf_buf.len(),
                &raw mut csrf_len,
            )
        },
        "mint csrf",
    )?;
    let token = slice_utf8(&csrf_buf, csrf_len)?;
    // SAFETY: exact method + URI MUST succeed.
    check_ok(
        unsafe {
            mandrill_identity_verify_csrf(
                rt,
                cookie.as_ptr(),
                cookie.len(),
                post.as_ptr(),
                post.len(),
                uri.as_ptr(),
                uri.len(),
                token.as_ptr(),
                token.len(),
            )
        },
        "verify csrf matching method+uri",
    )?;
    // SAFETY: wrong HTTP method MUST fail with Forbidden.
    let bad_method = unsafe {
        mandrill_identity_verify_csrf(
            rt,
            cookie.as_ptr(),
            cookie.len(),
            delete.as_ptr(),
            delete.len(),
            uri.as_ptr(),
            uri.len(),
            token.as_ptr(),
            token.len(),
        )
    };
    assert_eq!(bad_method, MandrillStatus::Forbidden.as_i32());
    // SAFETY: wrong URI MUST fail with Forbidden.
    let bad_uri = unsafe {
        mandrill_identity_verify_csrf(
            rt,
            cookie.as_ptr(),
            cookie.len(),
            post.as_ptr(),
            post.len(),
            wrong_uri.as_ptr(),
            wrong_uri.len(),
            token.as_ptr(),
            token.len(),
        )
    };
    assert_eq!(bad_uri, MandrillStatus::Forbidden.as_i32());
    Ok(())
}

#[test]
fn identity_signup_login_toctou_role_claims_csrf_and_encrypted_session() -> Result<(), String> {
    let rt = create_full_runtime()?;
    let mem_url = ":memory:";
    let mut pool_id: u64 = 0;
    // SAFETY: live runtime and valid `:memory:` URL.
    check_ok(
        unsafe { mandrill_sql_pool_open(rt, mem_url.as_ptr(), mem_url.len(), 2, 0, &raw mut pool_id) },
        "open identity sql pool",
    )?;
    let (user_id, cookie) = verify_identity_signup_and_login(rt, pool_id)?;
    verify_identity_cookie_auth(rt, &user_id, &cookie)?;
    verify_identity_toctou_claims(rt, &user_id, &cookie)?;
    verify_identity_csrf(rt, &cookie)?;
    // SAFETY: close SQL pool cleanly.
    check_ok(unsafe { mandrill_sql_pool_close(rt, pool_id) }, "close identity sql pool")?;
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

// ---------------------------------------------------------------------------
// (h) Web CSP, CORS, PinnedCatalog i18n & Prometheus Metrics
// ---------------------------------------------------------------------------

fn verify_web_csp_and_cors(rt: *mut MandrillRuntime) -> Result<(), String> {
    let web_cfg = MandrillWebSecurityConfig {
        feature_flags: 0b0011_1111,
        hsts_max_age_secs: 31_536_000,
        max_body_bytes: 65_536,
        csp_policy: bs_str("default-src 'self'"),
        cors_origin: bs_str("https://app.mandrill.example"),
        static_dir: bs(&[]),
        default_locale: bs_str("en-US"),
    };
    // SAFETY: live runtime and valid security config.
    check_ok(
        unsafe { mandrill_web_configure(rt, &raw const web_cfg) },
        "mandrill_web_configure",
    )?;

    let (mut first_nonce_buf, mut first_nonce_len) = ([0_u8; 64], 0_usize);
    let (mut first_hdr_buf, mut first_hdr_len) = ([0_u8; 512], 0_usize);
    let (mut second_nonce_buf, mut second_nonce_len) = ([0_u8; 64], 0_usize);
    let (mut second_hdr_buf, mut second_hdr_len) = ([0_u8; 512], 0_usize);
    // SAFETY: valid output buffers.
    check_ok(
        unsafe {
            mandrill_web_generate_csp_header(
                rt,
                first_nonce_buf.as_mut_ptr(),
                first_nonce_buf.len(),
                &raw mut first_nonce_len,
                first_hdr_buf.as_mut_ptr(),
                first_hdr_buf.len(),
                &raw mut first_hdr_len,
            )
        },
        "generate csp header 1",
    )?;
    // SAFETY: valid output buffers.
    check_ok(
        unsafe {
            mandrill_web_generate_csp_header(
                rt,
                second_nonce_buf.as_mut_ptr(),
                second_nonce_buf.len(),
                &raw mut second_nonce_len,
                second_hdr_buf.as_mut_ptr(),
                second_hdr_buf.len(),
                &raw mut second_hdr_len,
            )
        },
        "generate csp header 2",
    )?;
    let first_nonce = slice_utf8(&first_nonce_buf, first_nonce_len)?;
    let second_nonce = slice_utf8(&second_nonce_buf, second_nonce_len)?;
    let first_hdr = slice_utf8(&first_hdr_buf, first_hdr_len)?;
    assert_ne!(first_nonce, "");
    assert_ne!(first_nonce, second_nonce);
    assert!(first_hdr.contains(&format!("'nonce-{first_nonce}'")));
    assert!(first_hdr.contains("default-src 'self'"));

    let (ok_origin, bad_origin) = ("https://app.mandrill.example", "https://evil.example");
    // SAFETY: allowed origin MUST succeed.
    check_ok(
        unsafe { mandrill_web_check_cors_origin(rt, ok_origin.as_ptr(), ok_origin.len()) },
        "allowed cors origin",
    )?;
    // SAFETY: disallowed origin MUST fail with Forbidden.
    let cors_rc =
        unsafe { mandrill_web_check_cors_origin(rt, bad_origin.as_ptr(), bad_origin.len()) };
    assert_eq!(cors_rc, MandrillStatus::Forbidden.as_i32());
    Ok(())
}

fn verify_web_i18n(rt: *mut MandrillRuntime) -> Result<(), String> {
    let entries = [
        ("en-US", "greeting", "Welcome"),
        ("fr-FR", "greeting", "Bienvenue"),
        ("en-US", "only_en", "Fallback English"),
    ];
    for (loc, key, msg) in entries {
        // SAFETY: valid UTF-8 slices.
        check_ok(
            unsafe {
                mandrill_web_i18n_register(
                    rt,
                    loc.as_ptr(),
                    loc.len(),
                    key.as_ptr(),
                    key.len(),
                    msg.as_ptr(),
                    msg.len(),
                )
            },
            "register i18n entry",
        )?;
    }
    let (mut loc_buf, mut loc_len) = ([0_u8; 32], 0_usize);
    let (mut txt_buf, mut txt_len) = ([0_u8; 128], 0_usize);
    let (accept_fr, key_greet) = ("fr-FR,fr;q=0.9,en;q=0.8", "greeting");
    // SAFETY: valid slices and output buffers.
    check_ok(
        unsafe {
            mandrill_web_i18n_translate(
                rt,
                accept_fr.as_ptr(),
                accept_fr.len(),
                key_greet.as_ptr(),
                key_greet.len(),
                loc_buf.as_mut_ptr(),
                loc_buf.len(),
                &raw mut loc_len,
                txt_buf.as_mut_ptr(),
                txt_buf.len(),
                &raw mut txt_len,
            )
        },
        "translate fr-FR greeting",
    )?;
    assert_eq!(slice_utf8(&loc_buf, loc_len)?, "fr-FR");
    assert_eq!(slice_utf8(&txt_buf, txt_len)?, "Bienvenue");

    let (accept_de, key_only_en) = ("de-DE", "only_en");
    // SAFETY: valid slices and output buffers.
    check_ok(
        unsafe {
            mandrill_web_i18n_translate(
                rt,
                accept_de.as_ptr(),
                accept_de.len(),
                key_only_en.as_ptr(),
                key_only_en.len(),
                loc_buf.as_mut_ptr(),
                loc_buf.len(),
                &raw mut loc_len,
                txt_buf.as_mut_ptr(),
                txt_buf.len(),
                &raw mut txt_len,
            )
        },
        "translate fallback en-US",
    )?;
    assert_eq!(slice_utf8(&loc_buf, loc_len)?, "en-US");
    assert_eq!(slice_utf8(&txt_buf, txt_len)?, "Fallback English");
    Ok(())
}

fn verify_web_prometheus(rt: *mut MandrillRuntime) -> Result<(), String> {
    let (metric_name, metric_help) = ("mandrill_orders_total", "Total cafe orders processed");
    // SAFETY: valid UTF-8 metric slices.
    check_ok(
        unsafe {
            mandrill_web_prometheus_inc_counter(
                rt,
                metric_name.as_ptr(),
                metric_name.len(),
                metric_help.as_ptr(),
                metric_help.len(),
                3,
            )
        },
        "prometheus inc counter",
    )?;
    let (mut prom_buf, mut prom_len) = ([0_u8; 4096], 0_usize);
    // SAFETY: valid output buffer.
    check_ok(
        unsafe {
            mandrill_web_prometheus_scrape(rt, prom_buf.as_mut_ptr(), prom_buf.len(), &raw mut prom_len)
        },
        "prometheus scrape",
    )?;
    let prom_text = slice_utf8(&prom_buf, prom_len)?;
    assert!(prom_text.contains("mandrill_orders_total"));
    assert!(prom_text.contains('3'));
    Ok(())
}

#[test]
fn web_csp_cors_pinned_catalog_i18n_and_prometheus() -> Result<(), String> {
    let rt = create_full_runtime()?;
    verify_web_csp_and_cors(rt)?;
    verify_web_i18n(rt)?;
    verify_web_prometheus(rt)?;
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

// ---------------------------------------------------------------------------
// (i) CMS `@ui-sdk/web` Default Page, Override & Reverse Capability Call
// ---------------------------------------------------------------------------

fn verify_cms_default_list_page(rt: *mut MandrillRuntime, list_json: &[u8]) -> Result<(), String> {
    let (kind, locale) = ("articles", "en-US");
    // SAFETY: valid slices.
    check_ok(
        unsafe {
            mandrill_cms_request_list_page(
                rt,
                501,
                kind.as_ptr(),
                kind.len(),
                locale.as_ptr(),
                locale.len(),
                core::ptr::null(),
                0,
                core::ptr::null(),
                0,
                1,
            )
        },
        "request default cms list page",
    )?;
    let cap_ev = wait_one_event(rt)?;
    assert_eq!(cap_ev.kind, MandrillEventKind::CmsCapabilityCall as u32);
    assert_eq!(
        cap_ev.aux_id,
        u64::from(MandrillCmsCapabilityKind::QueryList as u32)
    );
    // SAFETY: completes reverse consumer capability call with structured JSON.
    check_ok(
        unsafe {
            mandrill_cms_complete_capability_call(
                rt,
                cap_ev.resource_id,
                MandrillStatus::Ok.as_i32(),
                list_json.as_ptr(),
                list_json.len(),
            )
        },
        "complete cms capability call",
    )?;

    let reply_ev = wait_one_event(rt)?;
    assert_eq!(reply_ev.kind, MandrillEventKind::CmsReplyComplete as u32);
    assert_eq!(reply_ev.status, MandrillStatus::Ok.as_i32());
    assert_eq!(reply_ev.op_id, 501);
    let default_bytes = copy_event_payload(&reply_ev)?;
    let default_html = core::str::from_utf8(&default_bytes)
        .map_err(|err| format!("invalid CMS HTML UTF-8: {err}"))?;
    assert!(default_html.contains("Articles"));
    assert!(default_html.contains("data-cms-part"));
    // SAFETY: release regional payload handle.
    check_ok(
        unsafe { mandrill_event_release_payload(rt, reply_ev.resource_id) },
        "release default cms reply",
    )
}

fn verify_cms_page_override(rt: *mut MandrillRuntime, list_json: &[u8]) -> Result<(), String> {
    let (kind, locale) = ("articles", "en-US");
    let override_sink = write_simple_div_sink(rt, "custom-cms-override", "Custom Articles View")?;
    // SAFETY: live runtime, valid kind slice, and live sink handle.
    check_ok(
        unsafe { mandrill_cms_set_page_override(rt, kind.as_ptr(), kind.len(), 0, override_sink) },
        "mandrill_cms_set_page_override",
    )?;
    // SAFETY: request list page again; override takes precedence.
    check_ok(
        unsafe {
            mandrill_cms_request_list_page(
                rt,
                502,
                kind.as_ptr(),
                kind.len(),
                locale.as_ptr(),
                locale.len(),
                core::ptr::null(),
                0,
                core::ptr::null(),
                0,
                0,
            )
        },
        "request overridden cms list page",
    )?;
    let mut next_ev = wait_one_event(rt)?;
    if next_ev.kind == MandrillEventKind::CmsCapabilityCall as u32 {
        // SAFETY: satisfy reverse capability call if runtime invokes query before override render.
        check_ok(
            unsafe {
                mandrill_cms_complete_capability_call(
                    rt,
                    next_ev.resource_id,
                    MandrillStatus::Ok.as_i32(),
                    list_json.as_ptr(),
                    list_json.len(),
                )
            },
            "complete override cms capability call",
        )?;
        next_ev = wait_one_event(rt)?;
    }
    assert_eq!(next_ev.kind, MandrillEventKind::CmsReplyComplete as u32);
    assert_eq!(next_ev.status, MandrillStatus::Ok.as_i32());
    assert_eq!(next_ev.op_id, 502);
    let override_bytes = copy_event_payload(&next_ev)?;
    let override_html = core::str::from_utf8(&override_bytes)
        .map_err(|err| format!("invalid override HTML UTF-8: {err}"))?;
    assert!(override_html.contains("custom-cms-override"));
    assert!(override_html.contains("Custom Articles View"));
    // SAFETY: release regional payload handle.
    check_ok(
        unsafe { mandrill_event_release_payload(rt, next_ev.resource_id) },
        "release override cms reply",
    )
}

#[test]
fn cms_ui_sdk_default_page_override_and_capability_call_roundtrip() -> Result<(), String> {
    let rt = create_full_runtime()?;
    let spec = MandrillCmsResourceSpec {
        kind: bs_str("articles"),
        singular_label: bs_str("Article"),
        plural_label: bs_str("Articles"),
        permission_prefix: bs_str("cms:articles"),
        default_page_size: 20,
        flags: 0b0111,
    };
    // SAFETY: live runtime and valid resource spec.
    check_ok(
        unsafe { mandrill_cms_register_resource(rt, &raw const spec) },
        "mandrill_cms_register_resource",
    )?;
    let list_json = build_json_object_with_count(rt, "subtitle", "Hello CMS", "total", 1)?;
    verify_cms_default_list_page(rt, &list_json)?;
    verify_cms_page_override(rt, &list_json)?;
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

// ---------------------------------------------------------------------------
// (j) OpenTelemetry W3C `traceparent` Spans, Flush & Zero-Leak Shutdown
// ---------------------------------------------------------------------------

#[test]
fn otel_w3c_traceparent_spans_and_zero_leak_shutdown() -> Result<(), String> {
    let rt = create_full_runtime()?;

    let parent_tp = "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01";
    let span_spec = MandrillOtelSpanSpec {
        name: bs_str("http.request"),
        traceparent: bs_str(parent_tp),
        span_kind: 1,
        log_level: 2,
    };
    let (mut span_handle, mut trace_hi, mut trace_lo, mut span_id) = (0_u64, 0_u64, 0_u64, 0_u64);
    // SAFETY: live runtime and valid pointers.
    check_ok(
        unsafe {
            mandrill_otel_span_start(
                rt,
                &raw const span_spec,
                &raw mut span_handle,
                &raw mut trace_hi,
                &raw mut trace_lo,
                &raw mut span_id,
            )
        },
        "mandrill_otel_span_start",
    )?;
    assert_eq!(trace_hi, 0x4bf9_2f35_77b3_4da6);
    assert_eq!(trace_lo, 0xa3ce_929d_0e0e_4736);
    assert_ne!(span_id, 0);
    assert_ne!(span_id, 0x00f0_67aa_0ba9_02b7);

    let (ak, av) = ("http.route", "/menu");
    // SAFETY: live span handle and valid slices.
    check_ok(
        unsafe {
            mandrill_otel_span_set_attr(rt, span_handle, ak.as_ptr(), ak.len(), av.as_ptr(), av.len())
        },
        "mandrill_otel_span_set_attr",
    )?;
    let (mut tp_buf, mut tp_len) = ([0_u8; 64], 0_usize);
    // SAFETY: live span handle and valid output buffer.
    check_ok(
        unsafe {
            mandrill_otel_span_traceparent(
                rt,
                span_handle,
                tp_buf.as_mut_ptr(),
                tp_buf.len(),
                &raw mut tp_len,
            )
        },
        "mandrill_otel_span_traceparent",
    )?;
    let child_tp = slice_utf8(&tp_buf, tp_len)?;
    assert_eq!(child_tp.len(), 55);
    assert!(child_tp.starts_with("00-4bf92f3577b34da6a3ce929d0e0e4736-"));
    assert_ne!(child_tp, parent_tp);

    // SAFETY: closes live span.
    check_ok(
        unsafe { mandrill_otel_span_end(rt, span_handle, MandrillStatus::Ok.as_i32()) },
        "mandrill_otel_span_end",
    )?;
    // SAFETY: triggers async OTel flush delivered on event ring.
    check_ok(unsafe { mandrill_otel_submit_flush(rt, 901) }, "mandrill_otel_submit_flush")?;
    let flush_ev = wait_one_event(rt)?;
    assert_eq!(flush_ev.kind, MandrillEventKind::OtelFlushComplete as u32);
    assert_eq!(flush_ev.status, MandrillStatus::Ok.as_i32());
    assert_eq!(flush_ev.op_id, 901);

    let mut stats = MandrillMemoryStats::default();
    // SAFETY: live runtime and valid stats pointer.
    check_ok(
        unsafe { mandrill_runtime_memory_report(rt, &raw mut stats) },
        "mandrill_runtime_memory_report",
    )?;
    assert!(stats.root_committed_bytes > 0);
    assert_eq!(stats.rejected_allocations, 0);

    // SAFETY: request graceful shutdown -> observe `LifespanShutdown` -> audit 0 leaks.
    check_ok(unsafe { mandrill_runtime_request_shutdown(rt) }, "request shutdown")?;
    let shut_ev = wait_one_event(rt)?;
    assert_eq!(shut_ev.kind, MandrillEventKind::LifespanShutdown as u32);
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

#[test]
fn json_writer_and_tlv_parse_pushdown() -> Result<(), String> {
    let rt = create_full_runtime()?;

    // Nested JsonWriter (`_key`, `_begin_array`, `_value_*`) + `mandrill_effect_json_parse`
    let mut wid: u64 = 0;
    // SAFETY: live runtime and valid pointer.
    check_ok(unsafe { mandrill_effect_json_writer_begin(rt, 512, &raw mut wid) }, "json begin")?;
    // SAFETY: live writer handle.
    check_ok(unsafe { mandrill_effect_json_writer_begin_object(rt, wid) }, "begin obj")?;
    let k_tags = "tags";
    // SAFETY: live writer handle and valid slice.
    check_ok(
        unsafe { mandrill_effect_json_writer_key(rt, wid, k_tags.as_ptr(), k_tags.len()) },
        "key tags",
    )?;
    // SAFETY: live writer handle.
    check_ok(unsafe { mandrill_effect_json_writer_begin_array(rt, wid) }, "begin arr")?;
    let t0 = "espresso";
    // SAFETY: live writer handle and valid slice.
    check_ok(
        unsafe { mandrill_effect_json_writer_value_str(rt, wid, t0.as_ptr(), t0.len()) },
        "val str",
    )?;
    // SAFETY: live writer handle.
    check_ok(unsafe { mandrill_effect_json_writer_value_i64(rt, wid, 42) }, "val i64")?;
    // SAFETY: live writer handle.
    check_ok(unsafe { mandrill_effect_json_writer_value_null(rt, wid) }, "val null")?;
    // SAFETY: live writer handle.
    check_ok(unsafe { mandrill_effect_json_writer_end_array(rt, wid) }, "end arr")?;
    // SAFETY: live writer handle.
    check_ok(unsafe { mandrill_effect_json_writer_end_object(rt, wid) }, "end obj")?;
    let (mut jbuf, mut jlen) = ([0_u8; 256], 0_usize);
    // SAFETY: valid output buffer.
    check_ok(
        unsafe {
            mandrill_effect_json_writer_finish(rt, wid, jbuf.as_mut_ptr(), jbuf.len(), &raw mut jlen)
        },
        "json finish",
    )?;
    assert_eq!(slice_utf8(&jbuf, jlen)?, r#"{"tags":["espresso",42,null]}"#);

    let (mut tlv, mut tlv_len) = ([0_u8; 256], 0_usize);
    // SAFETY: valid input/output slices.
    check_ok(
        unsafe {
            mandrill_effect_json_parse(
                jbuf.as_ptr(),
                jlen,
                8,
                tlv.as_mut_ptr(),
                tlv.len(),
                &raw mut tlv_len,
            )
        },
        "json parse",
    )?;
    assert_eq!(tlv[0], 6); // Object tag
    assert!(tlv_len > 10);
    // Depth overflow (`max_depth = 1` on depth-2 doc) MUST fail cleanly.
    // SAFETY: valid slices.
    let too_deep = unsafe {
        mandrill_effect_json_parse(
            jbuf.as_ptr(),
            jlen,
            1,
            tlv.as_mut_ptr(),
            tlv.len(),
            &raw mut tlv_len,
        )
    };
    assert_eq!(too_deep, MandrillStatus::InvalidArg.as_i32());

    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

#[test]
fn url_query_and_traversal_pushdowns() -> Result<(), String> {
    // RFC 3986 encode, format_url, query_param, and traversal segment parsing
    let (mut ubuf, mut ulen) = ([0_u8; 256], 0_usize);
    let raw_seg = "oat milk/cortado";
    // SAFETY: valid slices.
    check_ok(
        unsafe {
            mandrill_server_encode_url_part(
                0,
                raw_seg.as_ptr(),
                raw_seg.len(),
                ubuf.as_mut_ptr(),
                ubuf.len(),
                &raw mut ulen,
            )
        },
        "encode_url_part",
    )?;
    assert_eq!(slice_utf8(&ubuf, ulen)?, "oat%20milk%2Fcortado");

    let qpairs = [header_pair("q", "oat milk")];
    let (base, anchor, scheme, host) = ("/en/menu", "top", "https", "cafe.test");
    // SAFETY: valid slices.
    check_ok(
        unsafe {
            mandrill_server_format_url(
                base.as_ptr(),
                base.len(),
                qpairs.as_ptr(),
                qpairs.len(),
                anchor.as_ptr(),
                anchor.len(),
                scheme.as_ptr(),
                scheme.len(),
                host.as_ptr(),
                host.len(),
                443,
                1,
                ubuf.as_mut_ptr(),
                ubuf.len(),
                &raw mut ulen,
            )
        },
        "format_url",
    )?;
    assert_eq!(slice_utf8(&ubuf, ulen)?, "https://cafe.test/en/menu?q=oat%20milk#top");

    let (raw_q, k_q) = ("a=1&note=oat+milk%21", "note");
    // SAFETY: valid slices.
    check_ok(
        unsafe {
            mandrill_server_query_param(
                raw_q.as_ptr(),
                raw_q.len(),
                k_q.as_ptr(),
                k_q.len(),
                ubuf.as_mut_ptr(),
                ubuf.len(),
                &raw mut ulen,
            )
        },
        "query_param",
    )?;
    assert_eq!(slice_utf8(&ubuf, ulen)?, "oat milk!");

    // RFC 3986 strict traversal segment splitting + percent-decoding (`+` literal, rejects `%00`)
    let trav_ok = "/news/hello%20world/a+b/@@summary";
    // SAFETY: valid slices.
    check_ok(
        unsafe {
            mandrill_server_parse_traversal_segments(
                trav_ok.as_ptr(),
                trav_ok.len(),
                ubuf.as_mut_ptr(),
                ubuf.len(),
                &raw mut ulen,
            )
        },
        "parse_traversal_segments valid",
    )?;
    assert_eq!(u32::from_le_bytes(ubuf[0..4].try_into().map_err(|_| "cnt")?), 4);
    let trav_bad = "/news/bad%00nul";
    // SAFETY: valid slices.
    let bad_st = unsafe {
        mandrill_server_parse_traversal_segments(
            trav_bad.as_ptr(),
            trav_bad.len(),
            ubuf.as_mut_ptr(),
            ubuf.len(),
            &raw mut ulen,
        )
    };
    assert_eq!(bad_st, MandrillStatus::InvalidArg.as_i32());
    Ok(())
}

#[test]
fn request_snapshot_pushdown() -> Result<(), String> {
    let rt = create_full_runtime()?;
    setup_routes_and_pipeline(rt)?;
    let req_headers = [header_pair("x-snap", "1")];
    let (method, path, query) = ("GET", "/fr/menu/espresso", "size=double");
    let mut req_id: u64 = 0;
    // SAFETY: live runtime and valid slices.
    check_ok(
        unsafe {
            mandrill_server_inject_synthetic_request(
                rt,
                method.as_ptr(),
                method.len(),
                path.as_ptr(),
                path.len(),
                query.as_ptr(),
                query.len(),
                req_headers.as_ptr(),
                req_headers.len(),
                core::ptr::null(),
                0,
                &raw mut req_id,
            )
        },
        "inject synthetic",
    )?;
    let _ = wait_one_event(rt)?;
    let (mut snap, mut snap_len) = ([0_u8; 1024], 0_usize);
    // SAFETY: live runtime and valid output buffer.
    check_ok(
        unsafe {
            mandrill_http_request_snapshot(rt, req_id, snap.as_mut_ptr(), snap.len(), &raw mut snap_len)
        },
        "request_snapshot",
    )?;
    assert!(snap_len > 28);
    assert_eq!(u64::from_le_bytes(snap[0..8].try_into().map_err(|_| "slice")?), req_id);
    assert_eq!(u32::from_le_bytes(snap[8..12].try_into().map_err(|_| "slice")?), 10);
    respond_and_verify_synthetic(rt, req_id)?;

    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

#[test]
fn accept_negotiation_and_cookie_pushdowns() -> Result<(), String> {
    let offers = [header_pair("text", "html"), header_pair("application", "json")];
    let accept_json = "text/html;q=0.5, application/json;q=0.9";
    let mut idx: i64 = -2;
    // SAFETY: valid slices and output pointer.
    check_ok(
        unsafe {
            mandrill_server_negotiate_accept(
                accept_json.as_ptr(),
                accept_json.len(),
                offers.as_ptr(),
                offers.len(),
                &raw mut idx,
            )
        },
        "negotiate_accept json",
    )?;
    assert_eq!(idx, 1);

    let accept_excl = "text/html;q=0, application/json;q=0";
    // SAFETY: valid slices and output pointer.
    check_ok(
        unsafe {
            mandrill_server_negotiate_accept(
                accept_excl.as_ptr(),
                accept_excl.len(),
                offers.as_ptr(),
                offers.len(),
                &raw mut idx,
            )
        },
        "negotiate_accept q=0",
    )?;
    assert_eq!(idx, -1);

    let hdr = "theme=dark; __Host-session=\"abc=123\"; lang=fr";
    let key = "__Host-session";
    let (mut buf, mut out_len) = ([0_u8; 64], 0_usize);
    // SAFETY: valid slices and output buffer.
    check_ok(
        unsafe {
            mandrill_server_cookie_get(
                hdr.as_ptr(),
                hdr.len(),
                key.as_ptr(),
                key.len(),
                buf.as_mut_ptr(),
                buf.len(),
                &raw mut out_len,
            )
        },
        "cookie_get",
    )?;
    assert_eq!(slice_utf8(&buf, out_len)?, "abc=123");

    let missing = "nope";
    // SAFETY: valid slices and output buffer.
    let miss_st = unsafe {
        mandrill_server_cookie_get(
            hdr.as_ptr(),
            hdr.len(),
            missing.as_ptr(),
            missing.len(),
            buf.as_mut_ptr(),
            buf.len(),
            &raw mut out_len,
        )
    };
    assert_eq!(miss_st, MandrillStatus::NotFound.as_i32());
    Ok(())
}

#[test]
fn same_origin_and_traceparent_pushdowns() -> Result<(), String> {
    let check_origin = |host: &str, origin: &str| -> i32 {
        // SAFETY: valid UTF-8 slices.
        unsafe {
            mandrill_server_check_same_origin(
                host.as_ptr(),
                host.len(),
                origin.as_ptr(),
                origin.len(),
            )
        }
    };
    assert_eq!(check_origin("cafe.test", "https://cafe.test:443"), MandrillStatus::Ok.as_i32());
    assert_eq!(check_origin("CAFE.TEST:80", "http://cafe.test/orders"), MandrillStatus::Ok.as_i32());
    assert_eq!(
        check_origin("[::1]:8443", "https://[::1]:8443/checkout"),
        MandrillStatus::Ok.as_i32()
    );
    assert_eq!(
        check_origin("cafe.test", "https://evil.test"),
        MandrillStatus::Forbidden.as_i32()
    );
    assert_eq!(
        check_origin("cafe.test:8080", "https://cafe.test:9090"),
        MandrillStatus::Forbidden.as_i32()
    );
    assert_eq!(
        check_origin("cafe.test", "https://user@cafe.test"),
        MandrillStatus::Forbidden.as_i32()
    );
    assert_eq!(
        check_origin("cafe.test", "ftp://cafe.test"),
        MandrillStatus::Forbidden.as_i32()
    );

    let (mut tp_buf, mut tp_len) = ([0_u8; 64], 0_usize);
    let good_tp = "  00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01  ";
    // SAFETY: valid UTF-8 slice and output buffer.
    check_ok(
        unsafe {
            mandrill_otel_validate_traceparent(
                good_tp.as_ptr(),
                good_tp.len(),
                tp_buf.as_mut_ptr(),
                tp_buf.len(),
                &raw mut tp_len,
            )
        },
        "validate_traceparent valid",
    )?;
    assert_eq!(
        slice_utf8(&tp_buf, tp_len)?,
        "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01"
    );
    for bad in [
        "00-4BF92F3577B34DA6A3CE929D0E0E4736-00f067aa0ba902b7-01",
        "00-00000000000000000000000000000000-00f067aa0ba902b7-01",
    ] {
        // SAFETY: valid UTF-8 slice and output buffer.
        let rc = unsafe {
            mandrill_otel_validate_traceparent(
                bad.as_ptr(),
                bad.len(),
                tp_buf.as_mut_ptr(),
                tp_buf.len(),
                &raw mut tp_len,
            )
        };
        assert_eq!(rc, MandrillStatus::InvalidArg.as_i32());
    }
    Ok(())
}

fn verify_i18n_args_and_sink(rt: *mut MandrillRuntime, gen_id: u64) -> Result<(), String> {
    let args = [header_pair("name", "Alice"), header_pair("count", "3")];
    let (mut loc_buf, mut loc_len) = ([0_u8; 32], 0_usize);
    let (mut txt_buf, mut txt_len) = ([0_u8; 256], 0_usize);
    let (loc, key) = ("fr-FR", "orders.summary");
    // SAFETY: live runtime and valid slices.
    check_ok(
        unsafe {
            mandrill_web_i18n_translate_args(
                rt,
                gen_id,
                loc.as_ptr(),
                loc.len(),
                key.as_ptr(),
                key.len(),
                args.as_ptr(),
                args.len(),
                loc_buf.as_mut_ptr(),
                loc_buf.len(),
                &raw mut loc_len,
                txt_buf.as_mut_ptr(),
                txt_buf.len(),
                &raw mut txt_len,
            )
        },
        "i18n_translate_args",
    )?;
    assert_eq!(slice_utf8(&loc_buf, loc_len)?, "fr-FR");
    assert_eq!(slice_utf8(&txt_buf, txt_len)?, "Alice : 3 commande(s)");

    let mut sink_id: u64 = 0;
    // SAFETY: live runtime and valid pointer.
    check_ok(
        unsafe { mandrill_html_sink_create(rt, 512, &raw mut sink_id) },
        "create i18n sink",
    )?;
    let xss_args = [header_pair("name", "<script>"), header_pair("count", "2")];
    // SAFETY: live runtime, sink, and valid slices.
    check_ok(
        unsafe {
            mandrill_web_i18n_write_html_sink_args(
                rt,
                gen_id,
                loc.as_ptr(),
                loc.len(),
                key.as_ptr(),
                key.len(),
                xss_args.as_ptr(),
                xss_args.len(),
                sink_id,
            )
        },
        "i18n_write_html_sink_args",
    )?;
    let (mut html_buf, mut html_len) = ([0_u8; 512], 0_usize);
    // SAFETY: live sink and valid output buffer.
    check_ok(
        unsafe {
            mandrill_html_sink_finish(
                rt,
                sink_id,
                html_buf.as_mut_ptr(),
                html_buf.len(),
                &raw mut html_len,
            )
        },
        "finish i18n sink",
    )?;
    assert_eq!(slice_utf8(&html_buf, html_len)?, "&lt;script&gt; : 2 commande(s)");
    Ok(())
}

#[test]
fn i18n_dir_batch_pin_and_args_pushdowns() -> Result<(), String> {
    let rt = create_full_runtime()?;
    let tmp = TempTestDir::create("i18n-dir")?;
    fs::write(
        tmp.path.join("en-US.json"),
        r#"{"title":"Cafe","orders":{"summary":"{name}: {count} order(s)"}}"#,
    )
    .map_err(|err| format!("write en-US.json: {err}"))?;
    fs::write(
        tmp.path.join("fr-FR.json"),
        r#"{"title":"Cafe FR","orders":{"summary":"{name} : {count} commande(s)"}}"#,
    )
    .map_err(|err| format!("write fr-FR.json: {err}"))?;
    let dir_str = tmp
        .path
        .to_str()
        .ok_or_else(|| String::from("temp dir not utf8"))?;

    let (mut gen_id, mut entry_count) = (0_u64, 0_usize);
    // SAFETY: live runtime and valid UTF-8 directory path.
    check_ok(
        unsafe {
            mandrill_web_i18n_load_dir(
                rt,
                dir_str.as_ptr(),
                dir_str.len(),
                &raw mut gen_id,
                &raw mut entry_count,
            )
        },
        "mandrill_web_i18n_load_dir",
    )?;
    assert_eq!(entry_count, 4);
    assert!(gen_id >= 1);

    let (mut pinned_generation, mut locale_buf, mut locale_len) = (0_u64, [0_u8; 32], 0_usize);
    let accept = "fr-FR,en;q=0.5";
    // SAFETY: live runtime and valid slices.
    check_ok(
        unsafe {
            mandrill_web_i18n_pin_request(
                rt,
                accept.as_ptr(),
                accept.len(),
                core::ptr::null(),
                0,
                &raw mut pinned_generation,
                locale_buf.as_mut_ptr(),
                locale_buf.len(),
                &raw mut locale_len,
            )
        },
        "mandrill_web_i18n_pin_request",
    )?;
    assert_eq!(pinned_generation, gen_id);
    assert_eq!(slice_utf8(&locale_buf, locale_len)?, "fr-FR");
    verify_i18n_args_and_sink(rt, pinned_generation)?;

    let (st_loc, st_key, st_msg) = ("en-US", "extra", "Added");
    // SAFETY: live runtime and valid slices.
    check_ok(
        unsafe {
            mandrill_web_i18n_stage(
                rt,
                st_loc.as_ptr(),
                st_loc.len(),
                st_key.as_ptr(),
                st_key.len(),
                st_msg.as_ptr(),
                st_msg.len(),
            )
        },
        "mandrill_web_i18n_stage",
    )?;
    let mut gen2: u64 = 0;
    // SAFETY: live runtime and valid pointer.
    check_ok(unsafe { mandrill_web_i18n_publish(rt, &raw mut gen2) }, "i18n_publish")?;
    assert!(gen2 > gen_id);

    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

// ---------------------------------------------------------------------------
// Feature 1A Pushdowns: Default Slot Caps, Two-Phase Sizing, HTTP/Web/Identity/Random/Rayon
// ---------------------------------------------------------------------------

/// Decode binary-packed `[count:u32_le]([klen:u32_le][k][vlen:u32_le][v])...` headers.
fn unpack_packed_headers(bytes: &[u8]) -> Result<Vec<(String, String)>, String> {
    let count_slice = bytes.get(0..4).ok_or_else(|| String::from("missing count"))?;
    let count_arr: [u8; 4] = count_slice
        .try_into()
        .map_err(|_| String::from("bad count slice"))?;
    let count = usize::try_from(u32::from_le_bytes(count_arr))
        .map_err(|_| String::from("count usize overflow"))?;
    let mut pos: usize = 4;
    let mut out = Vec::with_capacity(count);
    for _ in 0..count {
        let klen_slice = bytes
            .get(pos..pos + 4)
            .ok_or_else(|| String::from("missing klen"))?;
        let klen_arr: [u8; 4] = klen_slice
            .try_into()
            .map_err(|_| String::from("bad klen"))?;
        let klen = usize::try_from(u32::from_le_bytes(klen_arr))
            .map_err(|_| String::from("klen overflow"))?;
        pos += 4;
        let k_bytes = bytes
            .get(pos..pos + klen)
            .ok_or_else(|| String::from("missing key bytes"))?;
        let k = core::str::from_utf8(k_bytes)
            .map_err(|err| format!("bad key utf8: {err}"))?
            .to_owned();
        pos += klen;
        let vlen_slice = bytes
            .get(pos..pos + 4)
            .ok_or_else(|| String::from("missing vlen"))?;
        let vlen_arr: [u8; 4] = vlen_slice
            .try_into()
            .map_err(|_| String::from("bad vlen"))?;
        let vlen = usize::try_from(u32::from_le_bytes(vlen_arr))
            .map_err(|_| String::from("vlen overflow"))?;
        pos += 4;
        let v_bytes = bytes
            .get(pos..pos + vlen)
            .ok_or_else(|| String::from("missing val bytes"))?;
        let v = core::str::from_utf8(v_bytes)
            .map_err(|err| format!("bad val utf8: {err}"))?
            .to_owned();
        pos += vlen;
        out.push((k, v));
    }
    assert_eq!(pos, bytes.len());
    Ok(out)
}

fn verify_default_caps_html_and_datastar(rt: *mut MandrillRuntime) -> Result<(), String> {
    let mut sink_id: u64 = 0;
    // SAFETY: live runtime and valid pointer.
    check_ok(
        unsafe { mandrill_html_sink_create(rt, 0, &raw mut sink_id) },
        "html_sink_create max_bytes=0",
    )?;
    let (tag, body) = ("p", "Hello default cap");
    // SAFETY: live sink and valid slices.
    check_ok(
        unsafe { mandrill_html_sink_open_tag(rt, sink_id, tag.as_ptr(), tag.len(), 0) },
        "open p",
    )?;
    // SAFETY: live sink and valid slice.
    check_ok(
        unsafe { mandrill_html_sink_text(rt, sink_id, body.as_ptr(), body.len()) },
        "text p",
    )?;
    // SAFETY: live sink and valid slice.
    check_ok(
        unsafe { mandrill_html_sink_close_tag(rt, sink_id, tag.as_ptr(), tag.len()) },
        "close p",
    )?;

    let sel = "#notice";
    let mut needed: usize = 0;
    // SAFETY: probe with `out_cap = 0` must keep `sink_id` alive and report exact needed length.
    let probe_ds = unsafe {
        mandrill_html_datastar_patch_elements(
            rt,
            sel.as_ptr(),
            sel.len(),
            MandrillDatastarMode::Outer as u32,
            sink_id,
            core::ptr::null_mut(),
            0,
            &raw mut needed,
        )
    };
    assert_eq!(probe_ds, MandrillStatus::MemoryUnderbudget.as_i32());
    assert!(needed > 20);
    let mut ds_buf = vec![0_u8; needed];
    let mut ds_written: usize = 0;
    // SAFETY: exact buffer succeeds and consumes `sink_id`.
    check_ok(
        unsafe {
            mandrill_html_datastar_patch_elements(
                rt,
                sel.as_ptr(),
                sel.len(),
                MandrillDatastarMode::Outer as u32,
                sink_id,
                ds_buf.as_mut_ptr(),
                ds_buf.len(),
                &raw mut ds_written,
            )
        },
        "datastar_patch_elements retry",
    )?;
    assert_eq!(ds_written, needed);
    let ds_str = slice_utf8(&ds_buf, ds_written)?;
    assert!(ds_str.contains("event: datastar-patch-elements"));
    assert!(ds_str.contains("<p>Hello default cap</p>"));

    let sig_json = br#"{"count":7}"#;
    let mut sig_needed: usize = 0;
    // SAFETY: `out_cap = 0` probes exact SSE frame length.
    let probe_sig = unsafe {
        mandrill_html_datastar_patch_signals(
            rt,
            sig_json.as_ptr(),
            sig_json.len(),
            core::ptr::null_mut(),
            0,
            &raw mut sig_needed,
        )
    };
    assert_eq!(probe_sig, MandrillStatus::MemoryUnderbudget.as_i32());
    let mut sig_buf = vec![0_u8; sig_needed];
    let mut sig_written: usize = 0;
    // SAFETY: retry with exact buffer.
    check_ok(
        unsafe {
            mandrill_html_datastar_patch_signals(
                rt,
                sig_json.as_ptr(),
                sig_json.len(),
                sig_buf.as_mut_ptr(),
                sig_buf.len(),
                &raw mut sig_written,
            )
        },
        "datastar_patch_signals retry",
    )?;
    assert_eq!(sig_written, sig_needed);
    assert!(slice_utf8(&sig_buf, sig_written)?.contains(r#"{"count":7}"#));
    Ok(())
}

fn verify_suspense_and_json_two_phase(rt: *mut MandrillRuntime) -> Result<(), String> {
    let mut stream_id: u64 = 0;
    // SAFETY: live runtime and valid pointer.
    check_ok(
        unsafe { mandrill_html_suspense_begin(rt, 1, &raw mut stream_id) },
        "suspense_begin",
    )?;
    let (sname, sbody) = ("main", "Resolved slot");
    // SAFETY: live runtime and valid slices.
    check_ok(
        unsafe {
            mandrill_html_suspense_submit_slot(
                rt,
                stream_id,
                701,
                0,
                sname.as_ptr(),
                sname.len(),
                0,
                sbody.as_ptr(),
                sbody.len(),
            )
        },
        "suspense_submit_slot",
    )?;
    let _ = wait_one_event(rt)?;
    let mut sus_needed: usize = 0;
    // SAFETY: probe with `out_cap = 0` keeps session alive.
    let probe_sus = unsafe {
        mandrill_html_suspense_finish(rt, stream_id, core::ptr::null_mut(), 0, &raw mut sus_needed)
    };
    assert_eq!(probe_sus, MandrillStatus::MemoryUnderbudget.as_i32());
    let mut sus_buf = vec![0_u8; sus_needed];
    let mut sus_written: usize = 0;
    // SAFETY: retry succeeds and consumes session.
    check_ok(
        unsafe {
            mandrill_html_suspense_finish(
                rt,
                stream_id,
                sus_buf.as_mut_ptr(),
                sus_buf.len(),
                &raw mut sus_written,
            )
        },
        "suspense_finish retry",
    )?;
    assert_eq!(sus_written, sus_needed);
    let sus_html = slice_utf8(&sus_buf, sus_written)?;
    assert!(sus_html.contains("shadowrootmode=\"open\""));
    assert!(sus_html.contains("Resolved slot"));

    let mut wid: u64 = 0;
    // SAFETY: live runtime and valid pointer.
    check_ok(
        unsafe { mandrill_effect_json_writer_begin(rt, 0, &raw mut wid) },
        "json_writer_begin max_bytes=0",
    )?;
    // SAFETY: live writer handle.
    check_ok(unsafe { mandrill_effect_json_writer_begin_object(rt, wid) }, "json begin obj")?;
    let (jk, jv) = ("ok", "yes");
    // SAFETY: live writer handle and valid slices.
    check_ok(
        unsafe {
            mandrill_effect_json_writer_field_str(rt, wid, jk.as_ptr(), jk.len(), jv.as_ptr(), jv.len())
        },
        "json field_str",
    )?;
    // SAFETY: live writer handle.
    check_ok(unsafe { mandrill_effect_json_writer_end_object(rt, wid) }, "json end obj")?;
    let mut j_needed: usize = 0;
    // SAFETY: probe with `out_cap = 0`.
    let probe_j = unsafe {
        mandrill_effect_json_writer_finish(rt, wid, core::ptr::null_mut(), 0, &raw mut j_needed)
    };
    assert_eq!(probe_j, MandrillStatus::MemoryUnderbudget.as_i32());
    let mut j_buf = vec![0_u8; j_needed];
    let mut j_written: usize = 0;
    // SAFETY: retry succeeds and releases writer.
    check_ok(
        unsafe {
            mandrill_effect_json_writer_finish(
                rt,
                wid,
                j_buf.as_mut_ptr(),
                j_buf.len(),
                &raw mut j_written,
            )
        },
        "json finish retry",
    )?;
    assert_eq!(slice_utf8(&j_buf, j_written)?, r#"{"ok":"yes"}"#);
    Ok(())
}

fn verify_env_and_csp_two_phase(rt: *mut MandrillRuntime) -> Result<(), String> {
    let env_key = "PATH";
    let mut env_needed: usize = 0;
    // SAFETY: live runtime and valid key slice.
    let probe_env = unsafe {
        mandrill_effect_config_env_get(
            rt,
            env_key.as_ptr(),
            env_key.len(),
            core::ptr::null_mut(),
            0,
            &raw mut env_needed,
        )
    };
    assert_eq!(probe_env, MandrillStatus::MemoryUnderbudget.as_i32());
    assert!(env_needed > 0);
    let mut env_buf = vec![0_u8; env_needed];
    let mut env_written: usize = 0;
    // SAFETY: retry with exact buffer.
    check_ok(
        unsafe {
            mandrill_effect_config_env_get(
                rt,
                env_key.as_ptr(),
                env_key.len(),
                env_buf.as_mut_ptr(),
                env_buf.len(),
                &raw mut env_written,
            )
        },
        "config_env_get retry",
    )?;
    assert_eq!(env_written, env_needed);

    let web_cfg = MandrillWebSecurityConfig {
        feature_flags: 0b0001,
        hsts_max_age_secs: 0,
        max_body_bytes: 1024 * 1024,
        csp_policy: bs_str("default-src 'self'; script-src 'self' 'nonce-{nonce}'"),
        cors_origin: bs(&[]),
        static_dir: bs(&[]),
        default_locale: bs_str("en-US"),
    };
    // SAFETY: live runtime and valid config.
    check_ok(
        unsafe { mandrill_web_configure(rt, &raw const web_cfg) },
        "web_configure csp",
    )?;
    let (mut n_need, mut h_need) = (0_usize, 0_usize);
    // SAFETY: probe with 0 capacities must populate BOTH lengths cleanly.
    let probe_csp = unsafe {
        mandrill_web_generate_csp_header(
            rt,
            core::ptr::null_mut(),
            0,
            &raw mut n_need,
            core::ptr::null_mut(),
            0,
            &raw mut h_need,
        )
    };
    assert_eq!(probe_csp, MandrillStatus::MemoryUnderbudget.as_i32());
    assert_eq!(n_need, 32);
    assert!(h_need > 40);
    let (mut n_buf, mut h_buf) = (vec![0_u8; n_need], vec![0_u8; h_need]);
    let (mut n_out, mut h_out) = (0_usize, 0_usize);
    // SAFETY: retry with exact buffers.
    check_ok(
        unsafe {
            mandrill_web_generate_csp_header(
                rt,
                n_buf.as_mut_ptr(),
                n_buf.len(),
                &raw mut n_out,
                h_buf.as_mut_ptr(),
                h_buf.len(),
                &raw mut h_out,
            )
        },
        "generate_csp_header retry",
    )?;
    assert_eq!(n_out, n_need);
    assert_eq!(h_out, h_need);
    assert!(slice_utf8(&h_buf, h_out)?.contains(slice_utf8(&n_buf, n_out)?.as_str()));
    Ok(())
}

#[test]
fn feature_1a_default_slot_caps_and_two_phase_sizing() -> Result<(), String> {
    let rt = create_full_runtime()?;
    verify_default_caps_html_and_datastar(rt)?;
    verify_suspense_and_json_two_phase(rt)?;
    verify_env_and_csp_two_phase(rt)?;
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

fn verify_url_and_authority_helpers(rt: *mut MandrillRuntime) -> Result<(), String> {
    let (mut ubuf, mut ulen) = ([0_u8; 256], 0_usize);
    let rname = "item-detail";
    let params = [header_pair("lang", "fr"), header_pair("slug", "oat milk/1")];
    let query = [header_pair("sort", "price asc"), header_pair("page", "2")];
    let (anchor, scheme, host) = ("reviews", "https", "cafe.test");
    // SAFETY: live runtime and valid slices.
    check_ok(
        unsafe {
            mandrill_server_reverse_route_full(
                rt,
                rname.as_ptr(),
                rname.len(),
                params.as_ptr(),
                params.len(),
                query.as_ptr(),
                query.len(),
                anchor.as_ptr(),
                anchor.len(),
                scheme.as_ptr(),
                scheme.len(),
                host.as_ptr(),
                host.len(),
                8443,
                ubuf.as_mut_ptr(),
                ubuf.len(),
                &raw mut ulen,
            )
        },
        "reverse_route_full",
    )?;
    assert_eq!(
        slice_utf8(&ubuf, ulen)?,
        "https://cafe.test:8443/fr/items/oat%20milk%2F1?sort=price%20asc&page=2#reviews"
    );

    let q_extra = [header_pair("page", "3")];
    let base_with_q_and_hash = "/en/menu?sort=asc#top";
    // SAFETY: valid slices.
    check_ok(
        unsafe {
            mandrill_server_format_url(
                base_with_q_and_hash.as_ptr(),
                base_with_q_and_hash.len(),
                q_extra.as_ptr(),
                q_extra.len(),
                core::ptr::null(),
                0,
                core::ptr::null(),
                0,
                core::ptr::null(),
                0,
                0,
                0,
                ubuf.as_mut_ptr(),
                ubuf.len(),
                &raw mut ulen,
            )
        },
        "format_url existing ? and #",
    )?;
    assert_eq!(slice_utf8(&ubuf, ulen)?, "/en/menu?sort=asc&page=3#top");

    let lead_q = "?a=1&note=hello+world";
    let k_note = "note";
    // SAFETY: valid slices.
    check_ok(
        unsafe {
            mandrill_server_query_param(
                lead_q.as_ptr(),
                lead_q.len(),
                k_note.as_ptr(),
                k_note.len(),
                ubuf.as_mut_ptr(),
                ubuf.len(),
                &raw mut ulen,
            )
        },
        "query_param leading ?",
    )?;
    assert_eq!(slice_utf8(&ubuf, ulen)?, "hello world");
    Ok(())
}

fn verify_join_encoded_path_helper() -> Result<(), String> {
    let (mut ubuf, mut ulen) = ([0_u8; 256], 0_usize);
    let (scheme, host) = ("https", "cafe.test");
    let prefix = "/assets/v1/";
    let segs: [MandrillBorrowedSlice; 3] = [bs_str("docs"), bs_str(""), bs_str("a/b c.pdf")];
    let jq = [header_pair("dl", "1")];
    // SAFETY: valid slices.
    check_ok(
        unsafe {
            mandrill_server_join_encoded_path(
                prefix.as_ptr(),
                prefix.len(),
                segs.as_ptr(),
                segs.len(),
                jq.as_ptr(),
                jq.len(),
                core::ptr::null(),
                0,
                scheme.as_ptr(),
                scheme.len(),
                host.as_ptr(),
                host.len(),
                443,
                ubuf.as_mut_ptr(),
                ubuf.len(),
                &raw mut ulen,
            )
        },
        "join_encoded_path",
    )?;
    assert_eq!(
        slice_utf8(&ubuf, ulen)?,
        "https://cafe.test/assets/v1/docs/a%2Fb%20c.pdf?dl=1"
    );
    Ok(())
}

fn verify_resolve_authority_helper() -> Result<(), String> {
    let (mut ubuf, mut ulen) = ([0_u8; 256], 0_usize);
    let scheme = "https";
    let (xf_host, h_hdr, xf_proto) = ("public.cafe.test", "127.0.0.1:8080", "https");
    // SAFETY: valid slices.
    check_ok(
        unsafe {
            mandrill_server_resolve_authority(
                xf_host.as_ptr(),
                xf_host.len(),
                h_hdr.as_ptr(),
                h_hdr.len(),
                xf_proto.as_ptr(),
                xf_proto.len(),
                core::ptr::null(),
                0,
                core::ptr::null(),
                0,
                0,
                ubuf.as_mut_ptr(),
                ubuf.len(),
                &raw mut ulen,
            )
        },
        "resolve_authority forwarded",
    )?;
    assert_eq!(slice_utf8(&ubuf, ulen)?, "https://public.cafe.test");
    // SAFETY: explicit scheme without host must fail with `InvalidArg`.
    let bad_auth = unsafe {
        mandrill_server_resolve_authority(
            core::ptr::null(),
            0,
            core::ptr::null(),
            0,
            core::ptr::null(),
            0,
            scheme.as_ptr(),
            scheme.len(),
            core::ptr::null(),
            0,
            0,
            ubuf.as_mut_ptr(),
            ubuf.len(),
            &raw mut ulen,
        )
    };
    assert_eq!(bad_auth, MandrillStatus::InvalidArg.as_i32());
    // SAFETY: empty host and no overrides returns empty string.
    check_ok(
        unsafe {
            mandrill_server_resolve_authority(
                core::ptr::null(),
                0,
                core::ptr::null(),
                0,
                core::ptr::null(),
                0,
                core::ptr::null(),
                0,
                core::ptr::null(),
                0,
                0,
                ubuf.as_mut_ptr(),
                ubuf.len(),
                &raw mut ulen,
            )
        },
        "resolve_authority empty",
    )?;
    assert_eq!(ulen, 0);
    Ok(())
}

fn verify_form_accept_and_cookie_helpers() -> Result<(), String> {
    let (mut ubuf, mut ulen) = ([0_u8; 256], 0_usize);
    let ct_form = "Application/X-WWW-Form-UrlEncoded; charset=utf-8";
    let form_body = b"user=ada+lovelace&role=admin";
    let form_key = "user";
    // SAFETY: valid slices.
    check_ok(
        unsafe {
            mandrill_server_form_param(
                ct_form.as_ptr(),
                ct_form.len(),
                form_body.as_ptr(),
                form_body.len(),
                form_key.as_ptr(),
                form_key.len(),
                ubuf.as_mut_ptr(),
                ubuf.len(),
                &raw mut ulen,
            )
        },
        "form_param valid",
    )?;
    assert_eq!(slice_utf8(&ubuf, ulen)?, "ada lovelace");
    let ct_json = "application/json";
    // SAFETY: wrong Content-Type returns `NotFound`.
    let wrong_ct = unsafe {
        mandrill_server_form_param(
            ct_json.as_ptr(),
            ct_json.len(),
            form_body.as_ptr(),
            form_body.len(),
            form_key.as_ptr(),
            form_key.len(),
            ubuf.as_mut_ptr(),
            ubuf.len(),
            &raw mut ulen,
        )
    };
    assert_eq!(wrong_ct, MandrillStatus::NotFound.as_i32());

    let accept_hdr = "application/json;q=0.9, text/html;q=0.5";
    let mt_html = "text/html; charset=utf-8";
    let mt_xml = "application/xml";
    let mut matched: u8 = 0;
    // SAFETY: valid slices.
    check_ok(
        unsafe {
            mandrill_server_accept_matches(
                accept_hdr.as_ptr(),
                accept_hdr.len(),
                mt_html.as_ptr(),
                mt_html.len(),
                &raw mut matched,
            )
        },
        "accept_matches html",
    )?;
    assert_eq!(matched, 1);
    // SAFETY: valid slices.
    check_ok(
        unsafe {
            mandrill_server_accept_matches(
                accept_hdr.as_ptr(),
                accept_hdr.len(),
                mt_xml.as_ptr(),
                mt_xml.len(),
                &raw mut matched,
            )
        },
        "accept_matches xml",
    )?;
    assert_eq!(matched, 0);

    let sc = "__Host-sid=tok123.sig; Path=/; HttpOnly; SameSite=Lax";
    // SAFETY: valid slices.
    check_ok(
        unsafe {
            mandrill_server_parse_set_cookie_pair(
                sc.as_ptr(),
                sc.len(),
                ubuf.as_mut_ptr(),
                ubuf.len(),
                &raw mut ulen,
            )
        },
        "parse_set_cookie_pair",
    )?;
    assert_eq!(slice_utf8(&ubuf, ulen)?, "__Host-sid=tok123.sig");
    Ok(())
}

fn verify_synthetic_before_pipeline_and_packed_read(rt: *mut MandrillRuntime) -> Result<(), String> {
    let (m, p) = ("GET", "/en/items/latte");
    let mut req_id: u64 = 0;
    // SAFETY: live runtime and valid slices.
    check_ok(
        unsafe {
            mandrill_server_inject_synthetic_request(
                rt,
                m.as_ptr(),
                m.len(),
                p.as_ptr(),
                p.len(),
                core::ptr::null(),
                0,
                core::ptr::null(),
                0,
                core::ptr::null(),
                0,
                &raw mut req_id,
            )
        },
        "inject synthetic",
    )?;
    let _ = wait_one_event(rt)?;
    let mut head = empty_request_head();
    // SAFETY: live request handle.
    check_ok(
        unsafe { mandrill_http_request_head(rt, req_id, &raw mut head) },
        "request_head",
    )?;
    assert_eq!(borrowed_utf8(head.csp_nonce)?.len(), 32);
    assert_eq!(borrowed_utf8(head.locale_tag)?, "en-US");

    let resp_head = MandrillHttpResponseHead {
        status_code: 200,
        flags: 0,
        header_count: 0,
        headers_ptr: core::ptr::null(),
        content_type: bs_str("text/plain; charset=utf-8"),
    };
    let resp_body = b"packed-ok";
    assert_eq!(
        unsafe {
            mandrill_http_respond_bytes(
                rt,
                req_id,
                &raw const resp_head,
                resp_body.as_ptr(),
                resp_body.len(),
            )
        },
        MandrillStatus::Ok.as_i32()
    );
    verify_packed_synthetic_two_phase_read(rt, req_id, resp_body)
}

fn verify_packed_synthetic_two_phase_read(
    rt: *mut MandrillRuntime,
    req_id: u64,
    resp_body: &[u8],
) -> Result<(), String> {
    let (mut status_code, mut h_need, mut b_need) = (0_u16, 0_usize, 0_usize);
    // SAFETY: non-destructive probe on `mandrill_server_read_synthetic_response` keeps response alive.
    let probe_text = unsafe {
        mandrill_server_read_synthetic_response(
            rt,
            req_id,
            &raw mut status_code,
            core::ptr::null_mut(),
            0,
            &raw mut h_need,
            core::ptr::null_mut(),
            0,
            &raw mut b_need,
        )
    };
    assert_eq!(probe_text, MandrillStatus::MemoryUnderbudget.as_i32());
    assert_eq!(b_need, resp_body.len());

    // SAFETY: probe on packed variant keeps response alive too.
    let probe_syn = unsafe {
        mandrill_server_read_synthetic_response_packed(
            rt,
            req_id,
            &raw mut status_code,
            core::ptr::null_mut(),
            0,
            &raw mut h_need,
            core::ptr::null_mut(),
            0,
            &raw mut b_need,
        )
    };
    assert_eq!(probe_syn, MandrillStatus::MemoryUnderbudget.as_i32());
    assert_eq!(status_code, 200);
    assert!(h_need > 16);
    assert_eq!(b_need, resp_body.len());

    let (mut h_buf, mut b_buf) = (vec![0_u8; h_need], vec![0_u8; b_need]);
    let (mut h_out, mut b_out) = (0_usize, 0_usize);
    // SAFETY: exact retry succeeds and removes the synthetic response.
    check_ok(
        unsafe {
            mandrill_server_read_synthetic_response_packed(
                rt,
                req_id,
                &raw mut status_code,
                h_buf.as_mut_ptr(),
                h_buf.len(),
                &raw mut h_out,
                b_buf.as_mut_ptr(),
                b_buf.len(),
                &raw mut b_out,
            )
        },
        "read_synthetic_response_packed retry",
    )?;
    assert_eq!(slice_utf8(&b_buf, b_out)?, "packed-ok");
    let hdrs = unpack_packed_headers(h_buf.get(..h_out).ok_or_else(|| String::from("h slice"))?)?;
    assert!(
        hdrs.iter()
            .any(|(k, _)| k.eq_ignore_ascii_case("content-security-policy"))
    );
    // SAFETY: second read now returns `NotFound`.
    let second_read = unsafe {
        mandrill_server_read_synthetic_response_packed(
            rt,
            req_id,
            &raw mut status_code,
            h_buf.as_mut_ptr(),
            h_buf.len(),
            &raw mut h_out,
            b_buf.as_mut_ptr(),
            b_buf.len(),
            &raw mut b_out,
        )
    };
    assert_eq!(second_read, MandrillStatus::NotFound.as_i32());
    Ok(())
}

#[test]
fn feature_1a_http_url_pipeline_form_accept_cookie_and_packed_synthetic() -> Result<(), String> {
    let rt = create_full_runtime()?;

    let web_cfg = MandrillWebSecurityConfig {
        feature_flags: 0b0001,
        hsts_max_age_secs: 0,
        max_body_bytes: 1024 * 1024,
        csp_policy: bs_str("default-src 'self'; script-src 'self' 'nonce-{nonce}'"),
        cors_origin: bs(&[]),
        static_dir: bs(&[]),
        default_locale: bs_str("en-US"),
    };
    // SAFETY: live runtime and valid config.
    check_ok(unsafe { mandrill_web_configure(rt, &raw const web_cfg) }, "web_configure")?;
    let (loc_en, key_hi, msg_en) = ("en-US", "hi", "Hello");
    // SAFETY: live runtime and valid slices.
    check_ok(
        unsafe {
            mandrill_web_i18n_register(
                rt,
                loc_en.as_ptr(),
                loc_en.len(),
                key_hi.as_ptr(),
                key_hi.len(),
                msg_en.as_ptr(),
                msg_en.len(),
            )
        },
        "i18n_register",
    )?;
    let sec_before = MandrillPipelineStageSpec {
        phase: MandrillPipelinePhase::Before as u32,
        order: 10,
        stage_name: bs_str("security_headers"),
        key: bs(&[]),
        value: bs(&[]),
    };
    let loc_before = MandrillPipelineStageSpec {
        phase: MandrillPipelinePhase::Before as u32,
        order: 20,
        stage_name: bs_str("pinned_localization"),
        key: bs(&[]),
        value: bs(&[]),
    };
    // SAFETY: live runtime and valid stage specs.
    check_ok(
        unsafe { mandrill_server_register_pipeline_stage(rt, &raw const sec_before) },
        "register security_headers in Before",
    )?;
    // SAFETY: live runtime and valid stage spec.
    check_ok(
        unsafe { mandrill_server_register_pipeline_stage(rt, &raw const loc_before) },
        "register pinned_localization in Before",
    )?;
    let route = MandrillRouteSpec {
        route_id: 42,
        flags: 0,
        name: bs_str("item-detail"),
        pattern: bs_str("/{lang}/items/{slug}"),
        method: bs_str("GET"),
    };
    // SAFETY: live runtime and valid route spec.
    check_ok(
        unsafe { mandrill_server_register_route(rt, &raw const route) },
        "register route",
    )?;

    verify_url_and_authority_helpers(rt)?;
    verify_join_encoded_path_helper()?;
    verify_resolve_authority_helper()?;
    verify_form_accept_and_cookie_helpers()?;
    verify_synthetic_before_pipeline_and_packed_read(rt)?;
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

fn verify_locale_and_etag_helpers() -> Result<(), String> {
    let (mut buf, mut out_len) = ([0_u8; 256], 0_usize);
    for (raw, expected) in [
        ("zh-hant-tw", "zh-Hant-TW"),
        ("fr_FR", "fr-FR"),
        ("en-us", "en-US"),
        ("es-419", "es-419"),
    ] {
        // SAFETY: valid slices.
        check_ok(
            unsafe {
                mandrill_web_canonicalize_locale(
                    raw.as_ptr(),
                    raw.len(),
                    buf.as_mut_ptr(),
                    buf.len(),
                    &raw mut out_len,
                )
            },
            "canonicalize_locale",
        )?;
        assert_eq!(slice_utf8(&buf, out_len)?, expected);
    }

    let raw_zh = "zh-Hant-TW";
    // SAFETY: valid slices.
    check_ok(
        unsafe {
            mandrill_web_culture_primary_subtag(
                raw_zh.as_ptr(),
                raw_zh.len(),
                buf.as_mut_ptr(),
                buf.len(),
                &raw mut out_len,
            )
        },
        "culture_primary_subtag",
    )?;
    assert_eq!(slice_utf8(&buf, out_len)?, "zh");

    let accept_lang = "en-US;q=0.4, fr-CA;q=0.9";
    let supported = [header_pair("en", "en-US"), header_pair("fr", "fr-FR")];
    let def_loc = "en-US";
    // SAFETY: valid slices.
    check_ok(
        unsafe {
            mandrill_web_negotiate_locale(
                accept_lang.as_ptr(),
                accept_lang.len(),
                supported.as_ptr(),
                supported.len(),
                def_loc.as_ptr(),
                def_loc.len(),
                buf.as_mut_ptr(),
                buf.len(),
                &raw mut out_len,
            )
        },
        "negotiate_locale q-weights",
    )?;
    assert_eq!(slice_utf8(&buf, out_len)?, "fr-FR");

    let sample = b"mandrill-static-asset";
    // SAFETY: valid slices.
    check_ok(
        unsafe {
            mandrill_web_compute_etag(
                sample.as_ptr(),
                sample.len(),
                buf.as_mut_ptr(),
                buf.len(),
                &raw mut out_len,
            )
        },
        "compute_etag",
    )?;
    let etag = slice_utf8(&buf, out_len)?;
    assert!(etag.starts_with('"') && etag.ends_with('"') && etag.len() == 66);
    let weak_hdr = format!("W/{etag}");
    let mut inm_match: u8 = 0;
    // SAFETY: valid slices.
    check_ok(
        unsafe {
            mandrill_web_if_none_match(
                weak_hdr.as_ptr(),
                weak_hdr.len(),
                etag.as_ptr(),
                etag.len(),
                &raw mut inm_match,
            )
        },
        "if_none_match weak",
    )?;
    assert_eq!(inm_match, 1);
    Ok(())
}

fn verify_static_file_full_guards_and_range(
    rt: *mut MandrillRuntime,
    root_str: &str,
    file_etag: &str,
) -> Result<(), String> {
    let prefix = "/static";
    let req_ok = "/static/app.js";
    let (mut status_code, mut h_out, mut b_out) = (0_u16, 0_usize, 0_usize);
    let (mut h_buf, mut b_buf) = ([0_u8; 512], [0_u8; 128]);

    // SAFETY: conditional `If-None-Match` -> `304 Not Modified`.
    check_ok(
        unsafe {
            mandrill_web_read_static_file_full(
                rt,
                prefix.as_ptr(),
                prefix.len(),
                root_str.as_ptr(),
                root_str.len(),
                req_ok.as_ptr(),
                req_ok.len(),
                core::ptr::null(),
                0,
                file_etag.as_ptr(),
                file_etag.len(),
                3600,
                1,
                &raw mut status_code,
                h_buf.as_mut_ptr(),
                h_buf.len(),
                &raw mut h_out,
                b_buf.as_mut_ptr(),
                b_buf.len(),
                &raw mut b_out,
            )
        },
        "read_static_file_full 304",
    )?;
    assert_eq!(status_code, 304);
    assert_eq!(b_out, 0);

    let range_hdr = "bytes=0-6";
    // SAFETY: single byte range -> `206 Partial Content` with `Content-Range`.
    check_ok(
        unsafe {
            mandrill_web_read_static_file_full(
                rt,
                prefix.as_ptr(),
                prefix.len(),
                root_str.as_ptr(),
                root_str.len(),
                req_ok.as_ptr(),
                req_ok.len(),
                range_hdr.as_ptr(),
                range_hdr.len(),
                core::ptr::null(),
                0,
                60,
                0,
                &raw mut status_code,
                h_buf.as_mut_ptr(),
                h_buf.len(),
                &raw mut h_out,
                b_buf.as_mut_ptr(),
                b_buf.len(),
                &raw mut b_out,
            )
        },
        "read_static_file_full 206",
    )?;
    assert_eq!(status_code, 206);
    assert_eq!(slice_utf8(&b_buf, b_out)?, "console");
    let hdrs = unpack_packed_headers(h_buf.get(..h_out).ok_or_else(|| String::from("h slice"))?)?;
    assert!(
        hdrs.iter()
            .any(|(k, v)| k == "Content-Range" && v.starts_with("bytes 0-6/"))
    );
    assert!(
        hdrs.iter()
            .any(|(k, v)| k == "Cache-Control" && v == "public, max-age=60")
    );
    verify_static_file_full_guards(rt, root_str);
    Ok(())
}

fn verify_static_file_full_guards(rt: *mut MandrillRuntime, root_str: &str) {
    let prefix = "/static";
    let (mut status_code, mut h_out, mut b_out) = (0_u16, 0_usize, 0_usize);
    let (mut h_buf, mut b_buf) = ([0_u8; 512], [0_u8; 128]);
    let outside = "/static-evil/app.js";
    // SAFETY: path outside prefix -> `NotFound`.
    let rc_out = unsafe {
        mandrill_web_read_static_file_full(
            rt,
            prefix.as_ptr(),
            prefix.len(),
            root_str.as_ptr(),
            root_str.len(),
            outside.as_ptr(),
            outside.len(),
            core::ptr::null(),
            0,
            core::ptr::null(),
            0,
            0,
            0,
            &raw mut status_code,
            h_buf.as_mut_ptr(),
            h_buf.len(),
            &raw mut h_out,
            b_buf.as_mut_ptr(),
            b_buf.len(),
            &raw mut b_out,
        )
    };
    assert_eq!(rc_out, MandrillStatus::NotFound.as_i32());

    let manifest_req = "/static/manifest.json";
    // SAFETY: `manifest.json` -> `Forbidden`.
    let rc_man = unsafe {
        mandrill_web_read_static_file_full(
            rt,
            prefix.as_ptr(),
            prefix.len(),
            root_str.as_ptr(),
            root_str.len(),
            manifest_req.as_ptr(),
            manifest_req.len(),
            core::ptr::null(),
            0,
            core::ptr::null(),
            0,
            0,
            0,
            &raw mut status_code,
            h_buf.as_mut_ptr(),
            h_buf.len(),
            &raw mut h_out,
            b_buf.as_mut_ptr(),
            b_buf.len(),
            &raw mut b_out,
        )
    };
    assert_eq!(rc_man, MandrillStatus::Forbidden.as_i32());
}

#[test]
fn feature_1a_web_locale_etag_and_static_file_full() -> Result<(), String> {
    let rt = create_full_runtime()?;
    verify_locale_and_etag_helpers()?;

    let tmp = TempTestDir::create("static-full")?;
    let js_body = b"console.log('mandrill');";
    fs::write(tmp.path.join("app.js"), js_body)
        .map_err(|err| format!("write app.js: {err}"))?;
    fs::write(tmp.path.join("manifest.json"), b"{}")
        .map_err(|err| format!("write manifest.json: {err}"))?;
    let root_str = tmp
        .path
        .to_str()
        .ok_or_else(|| String::from("temp dir not utf8"))?;
    let prefix = "/static";
    let req_ok = "/static/app.js";

    let (mut status_code, mut h_need, mut b_need) = (0_u16, 0_usize, 0_usize);
    // SAFETY: probe with 0 capacities.
    let probe_st = unsafe {
        mandrill_web_read_static_file_full(
            rt,
            prefix.as_ptr(),
            prefix.len(),
            root_str.as_ptr(),
            root_str.len(),
            req_ok.as_ptr(),
            req_ok.len(),
            core::ptr::null(),
            0,
            core::ptr::null(),
            0,
            3600,
            1,
            &raw mut status_code,
            core::ptr::null_mut(),
            0,
            &raw mut h_need,
            core::ptr::null_mut(),
            0,
            &raw mut b_need,
        )
    };
    assert_eq!(probe_st, MandrillStatus::MemoryUnderbudget.as_i32());
    assert_eq!(status_code, 200);
    assert_eq!(b_need, js_body.len());

    let (mut h_buf, mut b_buf) = (vec![0_u8; h_need], vec![0_u8; b_need]);
    let (mut h_out, mut b_out) = (0_usize, 0_usize);
    // SAFETY: retry with exact buffers.
    check_ok(
        unsafe {
            mandrill_web_read_static_file_full(
                rt,
                prefix.as_ptr(),
                prefix.len(),
                root_str.as_ptr(),
                root_str.len(),
                req_ok.as_ptr(),
                req_ok.len(),
                core::ptr::null(),
                0,
                core::ptr::null(),
                0,
                3600,
                1,
                &raw mut status_code,
                h_buf.as_mut_ptr(),
                h_buf.len(),
                &raw mut h_out,
                b_buf.as_mut_ptr(),
                b_buf.len(),
                &raw mut b_out,
            )
        },
        "read_static_file_full retry",
    )?;
    assert_eq!(status_code, 200);
    assert_eq!(b_buf.get(..b_out), Some(&js_body[..]));
    let hdrs = unpack_packed_headers(h_buf.get(..h_out).ok_or_else(|| String::from("h slice"))?)?;
    assert!(
        hdrs.iter()
            .any(|(k, v)| k == "Cache-Control" && v == "public, max-age=3600, immutable")
    );
    assert!(hdrs.iter().any(|(k, v)| k == "Accept-Ranges" && v == "bytes"));
    let file_etag = hdrs
        .iter()
        .find(|(k, _)| k == "ETag")
        .map(|(_, v)| v.clone())
        .ok_or_else(|| String::from("missing ETag header"))?;

    verify_static_file_full_guards_and_range(rt, root_str, &file_etag)?;
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

fn verify_identity_flash_peek(rt: *mut MandrillRuntime) -> Result<(), String> {
    let tmp = TempTestDir::create("identity-flash-peek")?;
    let db_path = tmp.file_path_string("identity.db")?;
    let mut pool_id: u64 = 0;
    // SAFETY: live runtime and valid path.
    check_ok(
        unsafe { mandrill_sql_pool_open(rt, db_path.as_ptr(), db_path.len(), 4, 1, &raw mut pool_id) },
        "sql_pool_open",
    )?;
    let secret = "mandrill-feature-1a-test-secret-key-32bytes!!";
    // SAFETY: live runtime and valid secret.
    check_ok(
        unsafe { mandrill_identity_init(rt, pool_id, secret.as_ptr(), secret.len()) },
        "identity_init",
    )?;
    let flash_msg = "Saved successfully";
    let (mut cookie_buf, mut cookie_len) = ([0_u8; 512], 0_usize);
    // SAFETY: live runtime and valid buffers.
    check_ok(
        unsafe {
            mandrill_identity_session_flash_push(
                rt,
                core::ptr::null(),
                0,
                flash_msg.as_ptr(),
                flash_msg.len(),
                cookie_buf.as_mut_ptr(),
                cookie_buf.len(),
                &raw mut cookie_len,
            )
        },
        "flash_push",
    )?;
    let set_cookie = slice_utf8(&cookie_buf, cookie_len)?;
    let (mut pair_buf, mut pair_len) = ([0_u8; 512], 0_usize);
    // SAFETY: valid slices.
    check_ok(
        unsafe {
            mandrill_server_parse_set_cookie_pair(
                set_cookie.as_ptr(),
                set_cookie.len(),
                pair_buf.as_mut_ptr(),
                pair_buf.len(),
                &raw mut pair_len,
            )
        },
        "extract session cookie pair",
    )?;
    let cookie_pair = slice_utf8(&pair_buf, pair_len)?;

    let (mut peek_buf, mut peek_len) = ([0_u8; 128], 0_usize);
    for _ in 0..2 {
        // SAFETY: consecutive peeks MUST return the same message without consuming or re-encrypting.
        check_ok(
            unsafe {
                mandrill_identity_session_flash_peek(
                    rt,
                    cookie_pair.as_ptr(),
                    cookie_pair.len(),
                    peek_buf.as_mut_ptr(),
                    peek_buf.len(),
                    &raw mut peek_len,
                )
            },
            "flash_peek",
        )?;
        assert_eq!(slice_utf8(&peek_buf, peek_len)?, flash_msg);
    }
    let bad_cookie = "__Host-session=not-valid-ciphertext";
    // SAFETY: tampered cookie returns `NotFound`.
    let rc_bad = unsafe {
        mandrill_identity_session_flash_peek(
            rt,
            bad_cookie.as_ptr(),
            bad_cookie.len(),
            peek_buf.as_mut_ptr(),
            peek_buf.len(),
            &raw mut peek_len,
        )
    };
    assert_eq!(rc_bad, MandrillStatus::NotFound.as_i32());
    verify_identity_flash_pop_and_empty_peek(rt, &cookie_pair, flash_msg)?;
    // SAFETY: close SQL pool before shutdown.
    check_ok(unsafe { mandrill_sql_pool_close(rt, pool_id) }, "sql_pool_close")
}

fn verify_identity_flash_pop_and_empty_peek(
    rt: *mut MandrillRuntime,
    cookie_pair: &str,
    flash_msg: &str,
) -> Result<(), String> {
    let (mut pair_buf, mut pair_len) = ([0_u8; 512], 0_usize);
    let (mut peek_buf, mut peek_len) = ([0_u8; 128], 0_usize);
    let (mut popped_buf, mut popped_len) = ([0_u8; 128], 0_usize);
    let (mut updated_buf, mut updated_len) = ([0_u8; 512], 0_usize);
    // SAFETY: live runtime and valid buffers.
    check_ok(
        unsafe {
            mandrill_identity_session_flash_pop(
                rt,
                cookie_pair.as_ptr(),
                cookie_pair.len(),
                popped_buf.as_mut_ptr(),
                popped_buf.len(),
                &raw mut popped_len,
                updated_buf.as_mut_ptr(),
                updated_buf.len(),
                &raw mut updated_len,
            )
        },
        "flash_pop",
    )?;
    assert_eq!(slice_utf8(&popped_buf, popped_len)?, flash_msg);
    let updated_sc = slice_utf8(&updated_buf, updated_len)?;
    // SAFETY: valid slices.
    check_ok(
        unsafe {
            mandrill_server_parse_set_cookie_pair(
                updated_sc.as_ptr(),
                updated_sc.len(),
                pair_buf.as_mut_ptr(),
                pair_buf.len(),
                &raw mut pair_len,
            )
        },
        "extract emptied session cookie pair",
    )?;
    let empty_pair = slice_utf8(&pair_buf, pair_len)?;
    // SAFETY: empty flash queue returns `NotFound`.
    let rc_empty = unsafe {
        mandrill_identity_session_flash_peek(
            rt,
            empty_pair.as_ptr(),
            empty_pair.len(),
            peek_buf.as_mut_ptr(),
            peek_buf.len(),
            &raw mut peek_len,
        )
    };
    assert_eq!(rc_empty, MandrillStatus::NotFound.as_i32());
    Ok(())
}

fn verify_random_range_and_rayon_hash_batch(rt: *mut MandrillRuntime) -> Result<(), String> {
    let (mut r1, mut r2) = (0_u64, 0_u64);
    // SAFETY: live runtime and valid pointers.
    check_ok(unsafe { mandrill_effect_random_u64(rt, &raw mut r1) }, "random_u64 #1")?;
    // SAFETY: live runtime and valid pointers.
    check_ok(unsafe { mandrill_effect_random_u64(rt, &raw mut r2) }, "random_u64 #2")?;
    assert_ne!(r1, r2);
    for _ in 0..64 {
        let mut v: u64 = 0;
        // SAFETY: live runtime and valid pointer.
        check_ok(
            unsafe { mandrill_effect_random_range(rt, 10, 20, &raw mut v) },
            "random_range 10..20",
        )?;
        assert!((10..20).contains(&v));
    }
    let mut single: u64 = 0;
    // SAFETY: live runtime and valid pointer.
    check_ok(
        unsafe { mandrill_effect_random_range(rt, 7, 8, &raw mut single) },
        "random_range 7..8",
    )?;
    assert_eq!(single, 7);
    // SAFETY: `lo >= hi` MUST return `InvalidArg`.
    assert_eq!(
        unsafe { mandrill_effect_random_range(rt, 10, 10, &raw mut single) },
        MandrillStatus::InvalidArg.as_i32()
    );
    // SAFETY: `lo > hi` MUST return `InvalidArg`.
    assert_eq!(
        unsafe { mandrill_effect_random_range(rt, 20, 10, &raw mut single) },
        MandrillStatus::InvalidArg.as_i32()
    );

    let items: [&[u8]; 3] = [b"alpha", b"", b"gamma"];
    let slices: [MandrillBorrowedSlice; 3] = [bs(b"alpha"), bs(b""), bs(b"gamma")];
    // SAFETY: live runtime and valid slice descriptors.
    check_ok(
        unsafe { mandrill_rayon_submit_hash_batch(rt, 888, slices.as_ptr(), slices.len()) },
        "rayon_submit_hash_batch",
    )?;
    let ev = wait_one_event(rt)?;
    assert_eq!(ev.kind, MandrillEventKind::RayonCpuComplete as u32);
    assert_eq!(ev.status, MandrillStatus::Ok.as_i32());
    assert_eq!(ev.op_id, 888);
    assert_eq!(ev.payload_len, 96);
    let payload = copy_event_payload(&ev)?;
    assert_eq!(payload.len(), 96);
    for (idx, item) in items.iter().enumerate() {
        let expected = Sha256::digest(item);
        let actual = payload
            .get(idx * 32..(idx + 1) * 32)
            .ok_or_else(|| String::from("digest slice out of bounds"))?;
        assert_eq!(actual, expected.as_slice());
    }
    // SAFETY: release pinned Rayon payload handle.
    check_ok(
        unsafe { mandrill_event_release_payload(rt, ev.resource_id) },
        "release hash batch payload",
    )
}

#[test]
fn feature_1a_identity_flash_peek_random_range_and_rayon_hash_batch() -> Result<(), String> {
    let rt = create_full_runtime()?;
    verify_identity_flash_peek(rt)?;
    verify_random_range_and_rayon_hash_batch(rt)?;
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

// ---------------------------------------------------------------------------
// Feature 2A: Live TCP RFC 6455 WebSocket, Identity RBAC Admin & Process Stats
// ---------------------------------------------------------------------------

fn encode_masked_ws_frame(fin: bool, opcode: u8, mask: [u8; 4], payload: &[u8]) -> Vec<u8> {
    let mut frame = Vec::with_capacity(14 + payload.len());
    frame.push(if fin { 0x80 | (opcode & 0x0F) } else { opcode & 0x0F });
    if payload.len() <= 125 {
        let len_u8 = u8::try_from(payload.len()).unwrap_or(0);
        frame.push(0x80 | len_u8);
    } else if let Ok(len16) = u16::try_from(payload.len()) {
        frame.push(0x80 | 0x7E);
        frame.extend_from_slice(&len16.to_be_bytes());
    } else {
        let len64 = u64::try_from(payload.len()).unwrap_or(0);
        frame.push(0x80 | 0x7F);
        frame.extend_from_slice(&len64.to_be_bytes());
    }
    frame.extend_from_slice(&mask);
    for (idx, &byte) in payload.iter().enumerate() {
        let key = mask.get(idx % 4).copied().unwrap_or(0);
        frame.push(byte ^ key);
    }
    frame
}

fn read_unmasked_ws_frame(stream: &mut TcpStream) -> Result<(u8, Vec<u8>), String> {
    let mut hdr = [0_u8; 2];
    stream
        .read_exact(&mut hdr)
        .map_err(|err| format!("read ws header: {err}"))?;
    let opcode = hdr[0] & 0x0F;
    let masked = (hdr[1] & 0x80) != 0;
    if masked {
        return Err(String::from("server WebSocket frame MUST NOT be masked"));
    }
    let len7 = hdr[1] & 0x7F;
    let payload_len = match len7 {
        0..=125 => usize::from(len7),
        126 => {
            let mut ext = [0_u8; 2];
            stream
                .read_exact(&mut ext)
                .map_err(|err| format!("read ws ext16: {err}"))?;
            usize::from(u16::from_be_bytes(ext))
        }
        127 => {
            let mut ext = [0_u8; 8];
            stream
                .read_exact(&mut ext)
                .map_err(|err| format!("read ws ext64: {err}"))?;
            usize::try_from(u64::from_be_bytes(ext))
                .map_err(|_| String::from("ws ext64 overflow"))?
        }
        _ => return Err(String::from("invalid ws length")),
    };
    let mut payload = vec![0_u8; payload_len];
    if payload_len > 0 {
        stream
            .read_exact(&mut payload)
            .map_err(|err| format!("read ws payload: {err}"))?;
    }
    Ok((opcode, payload))
}

fn read_http_upgrade_head(stream: &mut TcpStream) -> Result<String, String> {
    let mut buf = Vec::new();
    let mut byte = [0_u8; 1];
    loop {
        stream
            .read_exact(&mut byte)
            .map_err(|err| format!("read 101 head: {err}"))?;
        buf.push(byte[0]);
        if buf.ends_with(b"\r\n\r\n") {
            break;
        }
        if buf.len() > 8192 {
            return Err(String::from("HTTP 101 response head too large"));
        }
    }
    String::from_utf8(buf).map_err(|err| format!("invalid UTF-8 101 head: {err}"))
}

fn verify_ws_frames_roundtrip(
    rt: *mut MandrillRuntime,
    conn_id: u64,
    client: &mut TcpStream,
) -> Result<(), String> {
    // 1. Single masked client text frame -> WsMessageText event
    let f1 = encode_masked_ws_frame(true, 0x1, [0x37, 0xFA, 0x21, 0x3D], b"hello-mandrill-ws");
    client
        .write_all(&f1)
        .map_err(|err| format!("write text frame: {err}"))?;
    let ev1 = wait_one_event(rt)?;
    assert_eq!(ev1.kind, MandrillEventKind::WsMessageText as u32);
    assert_eq!(ev1.resource_id, conn_id);
    assert_ne!(ev1.aux_id, 0);
    let msg1 = copy_event_payload(&ev1)?;
    assert_eq!(msg1, b"hello-mandrill-ws");
    // SAFETY: releases pinned WS payload via `ev.aux_id`.
    check_ok(
        unsafe { mandrill_event_release_payload(rt, ev1.aux_id) },
        "release ws text payload 1",
    )?;

    // 2. Fragmented masked text message (FIN=0 text + FIN=1 continuation) -> reassembled WsMessageText
    let f2a = encode_masked_ws_frame(false, 0x1, [0x11, 0x22, 0x33, 0x44], b"part1-");
    let f2b = encode_masked_ws_frame(true, 0x0, [0x55, 0x66, 0x77, 0x88], b"part2");
    client
        .write_all(&f2a)
        .and_then(|()| client.write_all(&f2b))
        .map_err(|err| format!("write fragmented frames: {err}"))?;
    let ev2 = wait_one_event(rt)?;
    assert_eq!(ev2.kind, MandrillEventKind::WsMessageText as u32);
    assert_eq!(ev2.resource_id, conn_id);
    assert_eq!(copy_event_payload(&ev2)?, b"part1-part2");
    // SAFETY: releases pinned WS payload via `ev.aux_id`.
    check_ok(
        unsafe { mandrill_event_release_payload(rt, ev2.aux_id) },
        "release ws text payload 2",
    )?;

    // 3. Masked Ping -> server echoes unmasked Pong
    let ping = encode_masked_ws_frame(true, 0x9, [0xAA, 0xBB, 0xCC, 0xDD], b"ping-42");
    client
        .write_all(&ping)
        .map_err(|err| format!("write ping: {err}"))?;
    let (pong_op, pong_payload) = read_unmasked_ws_frame(client)?;
    assert_eq!(pong_op, 0xA);
    assert_eq!(pong_payload, b"ping-42");

    // 4. Server -> Client outbound text frame via `mandrill_ws_send_text`
    let server_msg = "server-push-ok";
    // SAFETY: live runtime and valid UTF-8 text slice.
    check_ok(
        unsafe { mandrill_ws_send_text(rt, conn_id, server_msg.as_ptr(), server_msg.len()) },
        "mandrill_ws_send_text",
    )?;
    let (srv_op, srv_payload) = read_unmasked_ws_frame(client)?;
    assert_eq!(srv_op, 0x1);
    assert_eq!(srv_payload, server_msg.as_bytes());

    // 5. Server -> Client clean Close via `mandrill_ws_close` -> WsDisconnect
    let close_reason = "bye";
    // SAFETY: live runtime and valid UTF-8 reason slice.
    check_ok(
        unsafe {
            mandrill_ws_close(rt, conn_id, 1000, close_reason.as_ptr(), close_reason.len())
        },
        "mandrill_ws_close",
    )?;
    let (close_op, close_payload) = read_unmasked_ws_frame(client)?;
    assert_eq!(close_op, 0x8);
    assert_eq!(close_payload.get(..2), Some(&1000_u16.to_be_bytes()[..]));
    assert_eq!(close_payload.get(2..), Some(b"bye".as_slice()));

    let disc_ev = wait_one_event(rt)?;
    assert_eq!(disc_ev.kind, MandrillEventKind::WsDisconnect as u32);
    assert_eq!(disc_ev.resource_id, conn_id);
    Ok(())
}

#[test]
fn feature_2a_websocket_live_tcp_full_duplex_and_zero_leak_teardown() -> Result<(), String> {
    let rt = create_full_runtime()?;
    let ws_route = MandrillRouteSpec {
        route_id: 77,
        flags: 1 << 1, // ROUTE_FLAG_WEBSOCKET
        name: bs_str("live-ws"),
        pattern: bs_str("/ws/live"),
        method: bs_str("GET"),
    };
    // SAFETY: live runtime and valid route spec.
    check_ok(
        unsafe { mandrill_server_register_route(rt, &raw const ws_route) },
        "register ws route",
    )?;

    let bind_addr = "127.0.0.1:0";
    let mut port: u16 = 0;
    // SAFETY: live runtime and valid bind address slice.
    check_ok(
        unsafe {
            mandrill_server_start_listener(rt, bind_addr.as_ptr(), bind_addr.len(), &raw mut port)
        },
        "mandrill_server_start_listener",
    )?;
    assert_ne!(port, 0);

    let mut client = TcpStream::connect(("127.0.0.1", port))
        .map_err(|err| format!("connect ws client: {err}"))?;
    client
        .set_read_timeout(Some(Duration::from_secs(5)))
        .map_err(|err| format!("set_read_timeout: {err}"))?;
    client
        .set_write_timeout(Some(Duration::from_secs(5)))
        .map_err(|err| format!("set_write_timeout: {err}"))?;

    let handshake = format!(
        "GET /ws/live HTTP/1.1\r\n\
         Host: 127.0.0.1:{port}\r\n\
         Upgrade: websocket\r\n\
         Connection: Upgrade\r\n\
         Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\
         Sec-WebSocket-Version: 13\r\n\r\n"
    );
    client
        .write_all(handshake.as_bytes())
        .map_err(|err| format!("write ws handshake: {err}"))?;

    let conn_ev = match wait_one_event(rt) {
        Ok(ev) => ev,
        Err(err) => {
            let mut resp_buf = [0_u8; 512];
            let _ = client.set_read_timeout(Some(Duration::from_millis(500)));
            let n = client.read(&mut resp_buf).unwrap_or(0);
            let preview = String::from_utf8_lossy(resp_buf.get(..n).unwrap_or(&[]));
            return Err(format!("{err}; tcp response ({n} bytes): {preview:?}"));
        }
    };
    assert_eq!(conn_ev.kind, MandrillEventKind::WsConnect as u32);
    assert_eq!(conn_ev.aux_id, 77);
    let conn_id = conn_ev.resource_id;

    let resp_101 = MandrillHttpResponseHead {
        status_code: 101,
        flags: 0,
        header_count: 0,
        headers_ptr: core::ptr::null(),
        content_type: bs(&[]),
    };
    // SAFETY: upgrades the pending WS request to 101 Switching Protocols.
    check_ok(
        unsafe { mandrill_http_respond_bytes(rt, conn_id, &raw const resp_101, core::ptr::null(), 0) },
        "respond 101 Switching Protocols",
    )?;

    let upgrade_head = read_http_upgrade_head(&mut client)?;
    assert!(upgrade_head.starts_with("HTTP/1.1 101 Switching Protocols\r\n"));
    assert!(upgrade_head.contains("sec-websocket-accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo="));

    verify_ws_frames_roundtrip(rt, conn_id, &mut client)?;
    drop(client);
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

fn read_packed_u32(bytes: &[u8], pos: &mut usize) -> Result<u32, String> {
    let end = pos
        .checked_add(4)
        .ok_or_else(|| String::from("u32 offset overflow"))?;
    let slice = bytes
        .get(*pos..end)
        .ok_or_else(|| String::from("truncated u32"))?;
    let arr: [u8; 4] = slice.try_into().map_err(|_| String::from("u32 slice"))?;
    *pos = end;
    Ok(u32::from_le_bytes(arr))
}

fn read_packed_str(bytes: &[u8], pos: &mut usize) -> Result<String, String> {
    let len = usize::try_from(read_packed_u32(bytes, pos)?)
        .map_err(|_| String::from("len overflow"))?;
    let end = pos
        .checked_add(len)
        .ok_or_else(|| String::from("str offset overflow"))?;
    let slice = bytes
        .get(*pos..end)
        .ok_or_else(|| String::from("truncated str"))?;
    *pos = end;
    core::str::from_utf8(slice)
        .map(ToOwned::to_owned)
        .map_err(|err| format!("packed utf8: {err}"))
}

fn unpack_roles_list(bytes: &[u8]) -> Result<Vec<(String, String, String)>, String> {
    let mut pos = 0_usize;
    let count = usize::try_from(read_packed_u32(bytes, &mut pos)?)
        .map_err(|_| String::from("role count overflow"))?;
    let mut out = Vec::with_capacity(count);
    for _ in 0..count {
        let id = read_packed_str(bytes, &mut pos)?;
        let name = read_packed_str(bytes, &mut pos)?;
        let stamp = read_packed_str(bytes, &mut pos)?;
        out.push((id, name, stamp));
    }
    if pos != bytes.len() {
        return Err(String::from("trailing bytes in packed roles list"));
    }
    Ok(out)
}

fn unpack_users_list(bytes: &[u8]) -> Result<Vec<(String, String, bool, String)>, String> {
    let mut pos = 0_usize;
    let count = usize::try_from(read_packed_u32(bytes, &mut pos)?)
        .map_err(|_| String::from("user count overflow"))?;
    let mut out = Vec::with_capacity(count);
    for _ in 0..count {
        let id = read_packed_str(bytes, &mut pos)?;
        let uname = read_packed_str(bytes, &mut pos)?;
        let locked = bytes
            .get(pos)
            .copied()
            .ok_or_else(|| String::from("truncated locked byte"))?
            != 0;
        pos += 1;
        let stamp = read_packed_str(bytes, &mut pos)?;
        out.push((id, uname, locked, stamp));
    }
    if pos != bytes.len() {
        return Err(String::from("trailing bytes in packed users list"));
    }
    Ok(out)
}

fn list_roles_two_phase(rt: *mut MandrillRuntime) -> Result<Vec<(String, String, String)>, String> {
    let mut need: usize = 0;
    // SAFETY: two-phase sizing probe.
    let probe = unsafe { mandrill_identity_list_roles(rt, core::ptr::null_mut(), 0, &raw mut need) };
    assert_eq!(probe, MandrillStatus::MemoryUnderbudget.as_i32());
    assert!(need >= 4);
    let mut buf = vec![0_u8; need];
    let mut written: usize = 0;
    // SAFETY: exact retry buffer.
    check_ok(
        unsafe { mandrill_identity_list_roles(rt, buf.as_mut_ptr(), buf.len(), &raw mut written) },
        "mandrill_identity_list_roles",
    )?;
    unpack_roles_list(buf.get(..written).ok_or_else(|| String::from("roles slice"))?)
}

fn list_users_two_phase(
    rt: *mut MandrillRuntime,
) -> Result<Vec<(String, String, bool, String)>, String> {
    let mut need: usize = 0;
    // SAFETY: two-phase sizing probe.
    let probe = unsafe { mandrill_identity_list_users(rt, core::ptr::null_mut(), 0, &raw mut need) };
    assert_eq!(probe, MandrillStatus::MemoryUnderbudget.as_i32());
    assert!(need >= 4);
    let mut buf = vec![0_u8; need];
    let mut written: usize = 0;
    // SAFETY: exact retry buffer.
    check_ok(
        unsafe { mandrill_identity_list_users(rt, buf.as_mut_ptr(), buf.len(), &raw mut written) },
        "mandrill_identity_list_users",
    )?;
    unpack_users_list(buf.get(..written).ok_or_else(|| String::from("users slice"))?)
}

fn signup_plain_user(rt: *mut MandrillRuntime, uname: &str, pass: &str) -> Result<String, String> {
    let (mut buf, mut len) = ([0_u8; 128], 0_usize);
    // SAFETY: live runtime and valid slices.
    check_ok(
        unsafe {
            mandrill_identity_signup(
                rt,
                uname.as_ptr(),
                uname.len(),
                pass.as_ptr(),
                pass.len(),
                buf.as_mut_ptr(),
                buf.len(),
                &raw mut len,
            )
        },
        "signup plain username",
    )?;
    slice_utf8(&buf, len)
}

fn verify_rbac_role_create_and_rename(
    rt: *mut MandrillRuntime,
) -> Result<(String, String), String> {
    let (mut rid_buf, mut rid_len) = ([0_u8; 128], 0_usize);
    let (mut st_buf, mut st_len) = ([0_u8; 128], 0_usize);
    let initial_name = "barista";
    // SAFETY: create role.
    check_ok(
        unsafe {
            mandrill_identity_create_role(
                rt,
                initial_name.as_ptr(),
                initial_name.len(),
                rid_buf.as_mut_ptr(),
                rid_buf.len(),
                &raw mut rid_len,
                st_buf.as_mut_ptr(),
                st_buf.len(),
                &raw mut st_len,
            )
        },
        "create role barista",
    )?;
    let role_id = slice_utf8(&rid_buf, rid_len)?;
    let stamp_v1 = slice_utf8(&st_buf, st_len)?;

    let listed = list_roles_two_phase(rt)?;
    assert_eq!(listed.len(), 1);
    assert_eq!(
        listed.first(),
        Some(&(role_id.clone(), String::from("barista"), stamp_v1.clone()))
    );

    // Stale ConcurrencyStamp on rename MUST fail with Conflict!
    let (stale, renamed_name) = ("stale-stamp", "head_barista");
    // SAFETY: stale stamp check.
    let stale_rc = unsafe {
        mandrill_identity_rename_role(
            rt,
            role_id.as_ptr(),
            role_id.len(),
            stale.as_ptr(),
            stale.len(),
            renamed_name.as_ptr(),
            renamed_name.len(),
            st_buf.as_mut_ptr(),
            st_buf.len(),
            &raw mut st_len,
        )
    };
    assert_eq!(stale_rc, MandrillStatus::Conflict.as_i32());

    // Live stamp rename succeeds and rotates ConcurrencyStamp.
    // SAFETY: valid rename with live stamp.
    check_ok(
        unsafe {
            mandrill_identity_rename_role(
                rt,
                role_id.as_ptr(),
                role_id.len(),
                stamp_v1.as_ptr(),
                stamp_v1.len(),
                renamed_name.as_ptr(),
                renamed_name.len(),
                st_buf.as_mut_ptr(),
                st_buf.len(),
                &raw mut st_len,
            )
        },
        "rename role to head_barista",
    )?;
    let stamp_v2 = slice_utf8(&st_buf, st_len)?;
    assert_ne!(stamp_v2, stamp_v1);
    Ok((role_id, stamp_v2))
}

fn verify_rbac_role_assign_and_claim(
    rt: *mut MandrillRuntime,
    role_id: &str,
    stamp_v2: &str,
    operator_id: &str,
    cookie: &str,
) -> Result<String, String> {
    let (mut st_buf, mut st_len) = ([0_u8; 128], 0_usize);
    let (role_v2, ctype, cval) = ("head_barista", "permission", "orders:brew");
    // SAFETY: valid add_role_claim.
    check_ok(
        unsafe {
            mandrill_identity_add_role_claim(
                rt,
                role_id.as_ptr(),
                role_id.len(),
                stamp_v2.as_ptr(),
                stamp_v2.len(),
                ctype.as_ptr(),
                ctype.len(),
                cval.as_ptr(),
                cval.len(),
                st_buf.as_mut_ptr(),
                st_buf.len(),
                &raw mut st_len,
            )
        },
        "add role claim orders:brew",
    )?;
    let stamp_v3 = slice_utf8(&st_buf, st_len)?;
    assert_ne!(stamp_v3, stamp_v2);

    // Assigning a non-existent role MUST fail with NotFound (NEVER auto-create!).
    let missing_role = "nonexistent_role";
    // SAFETY: missing role assignment must return NotFound.
    let missing_rc = unsafe {
        mandrill_identity_assign_user_role(
            rt,
            operator_id.as_ptr(),
            operator_id.len(),
            missing_role.as_ptr(),
            missing_role.len(),
        )
    };
    assert_eq!(missing_rc, MandrillStatus::NotFound.as_i32());

    // Assigning the existing role succeeds and grants `orders:brew`.
    // SAFETY: assign existing role.
    check_ok(
        unsafe {
            mandrill_identity_assign_user_role(
                rt,
                operator_id.as_ptr(),
                operator_id.len(),
                role_v2.as_ptr(),
                role_v2.len(),
            )
        },
        "assign existing role head_barista",
    )?;
    let mut rev: u64 = 0;
    // SAFETY: verify live permission check succeeds via role claim.
    check_ok(
        unsafe {
            mandrill_identity_check_permission(
                rt,
                cookie.as_ptr(),
                cookie.len(),
                cval.as_ptr(),
                cval.len(),
                0,
                &raw mut rev,
            )
        },
        "check orders:brew permission",
    )?;
    Ok(stamp_v3)
}

fn verify_rbac_role_revoke_and_delete(
    rt: *mut MandrillRuntime,
    role_id: &str,
    stamp_v2: &str,
    stamp_v3: &str,
    cookie: &str,
) -> Result<(), String> {
    let (mut st_buf, mut st_len) = ([0_u8; 128], 0_usize);
    let (ctype, cval) = ("permission", "orders:brew");
    let mut rev: u64 = 0;

    // Remove role claim (stale stamp -> Conflict, live stamp -> Ok + revokes permission).
    // SAFETY: stale stamp must return Conflict.
    assert_eq!(
        unsafe {
            mandrill_identity_remove_role_claim(
                rt,
                role_id.as_ptr(),
                role_id.len(),
                stamp_v2.as_ptr(),
                stamp_v2.len(),
                ctype.as_ptr(),
                ctype.len(),
                cval.as_ptr(),
                cval.len(),
                st_buf.as_mut_ptr(),
                st_buf.len(),
                &raw mut st_len,
            )
        },
        MandrillStatus::Conflict.as_i32()
    );
    // SAFETY: live stamp removes role claim.
    check_ok(
        unsafe {
            mandrill_identity_remove_role_claim(
                rt,
                role_id.as_ptr(),
                role_id.len(),
                stamp_v3.as_ptr(),
                stamp_v3.len(),
                ctype.as_ptr(),
                ctype.len(),
                cval.as_ptr(),
                cval.len(),
                st_buf.as_mut_ptr(),
                st_buf.len(),
                &raw mut st_len,
            )
        },
        "remove role claim orders:brew",
    )?;
    let stamp_v4 = slice_utf8(&st_buf, st_len)?;

    // SAFETY: permission MUST now be Forbidden.
    assert_eq!(
        unsafe {
            mandrill_identity_check_permission(
                rt,
                cookie.as_ptr(),
                cookie.len(),
                cval.as_ptr(),
                cval.len(),
                0,
                &raw mut rev,
            )
        },
        MandrillStatus::Forbidden.as_i32()
    );

    // Delete role (stale stamp -> Conflict, live stamp -> Ok).
    // SAFETY: stale stamp delete must return Conflict.
    assert_eq!(
        unsafe {
            mandrill_identity_delete_role(
                rt,
                role_id.as_ptr(),
                role_id.len(),
                stamp_v3.as_ptr(),
                stamp_v3.len(),
            )
        },
        MandrillStatus::Conflict.as_i32()
    );
    // SAFETY: live stamp delete succeeds.
    check_ok(
        unsafe {
            mandrill_identity_delete_role(
                rt,
                role_id.as_ptr(),
                role_id.len(),
                stamp_v4.as_ptr(),
                stamp_v4.len(),
            )
        },
        "delete role head_barista",
    )?;
    assert_eq!(list_roles_two_phase(rt)?.len(), 0);
    Ok(())
}

fn verify_rbac_role_lifecycle(
    rt: *mut MandrillRuntime,
    operator_id: &str,
    cookie: &str,
) -> Result<(), String> {
    let (role_id, stamp_v2) = verify_rbac_role_create_and_rename(rt)?;
    let stamp_v3 = verify_rbac_role_assign_and_claim(rt, &role_id, &stamp_v2, operator_id, cookie)?;
    verify_rbac_role_revoke_and_delete(rt, &role_id, &stamp_v2, &stamp_v3, cookie)
}

fn verify_direct_user_claims_and_step_up(
    rt: *mut MandrillRuntime,
    operator_id: &str,
    cookie: &str,
    username: &str,
    password: &str,
) -> Result<(), String> {
    // Step-up password verification (valid -> Ok, wrong -> Unauthorized).
    // SAFETY: valid credentials.
    check_ok(
        unsafe {
            mandrill_identity_verify_password(
                rt,
                username.as_ptr(),
                username.len(),
                password.as_ptr(),
                password.len(),
            )
        },
        "verify_password valid",
    )?;
    let wrong_pw = "WrongPassword!99";
    // SAFETY: wrong password must return Unauthorized.
    assert_eq!(
        unsafe {
            mandrill_identity_verify_password(
                rt,
                username.as_ptr(),
                username.len(),
                wrong_pw.as_ptr(),
                wrong_pw.len(),
            )
        },
        MandrillStatus::Unauthorized.as_i32()
    );

    // Direct user claim add -> permission granted -> remove -> Forbidden.
    let (ctype, cval) = ("permission", "vault:inspect");
    // SAFETY: add direct user claim.
    check_ok(
        unsafe {
            mandrill_identity_add_user_claim(
                rt,
                operator_id.as_ptr(),
                operator_id.len(),
                ctype.as_ptr(),
                ctype.len(),
                cval.as_ptr(),
                cval.len(),
            )
        },
        "add_user_claim",
    )?;
    let mut rev: u64 = 0;
    // SAFETY: permission granted by direct user claim.
    check_ok(
        unsafe {
            mandrill_identity_check_permission(
                rt,
                cookie.as_ptr(),
                cookie.len(),
                cval.as_ptr(),
                cval.len(),
                0,
                &raw mut rev,
            )
        },
        "check direct user claim permission",
    )?;
    // SAFETY: remove direct user claim.
    check_ok(
        unsafe {
            mandrill_identity_remove_user_claim(
                rt,
                operator_id.as_ptr(),
                operator_id.len(),
                ctype.as_ptr(),
                ctype.len(),
                cval.as_ptr(),
                cval.len(),
            )
        },
        "remove_user_claim",
    )?;
    // SAFETY: permission now Forbidden.
    assert_eq!(
        unsafe {
            mandrill_identity_check_permission(
                rt,
                cookie.as_ptr(),
                cookie.len(),
                cval.as_ptr(),
                cval.len(),
                0,
                &raw mut rev,
            )
        },
        MandrillStatus::Forbidden.as_i32()
    );
    Ok(())
}

#[test]
fn feature_2a_identity_rbac_admin_plain_usernames_and_step_up() -> Result<(), String> {
    let rt = create_full_runtime()?;
    let mem_url = ":memory:";
    let mut pool_id: u64 = 0;
    // SAFETY: open in-memory Turso pool.
    check_ok(
        unsafe { mandrill_sql_pool_open(rt, mem_url.as_ptr(), mem_url.len(), 2, 0, &raw mut pool_id) },
        "open identity admin pool",
    )?;
    let secret = "mandrill-feature-2a-identity-rbac-32bytes!";
    // SAFETY: initialize identity subsystem.
    check_ok(
        unsafe { mandrill_identity_init(rt, pool_id, secret.as_ptr(), secret.len()) },
        "identity_init",
    )?;

    let pass = "CorrectHorseBatteryStaple!9";
    let viewer_id = signup_plain_user(rt, "viewer", pass)?;
    let operator_id = signup_plain_user(rt, "cafe_operator", pass)?;

    let users = list_users_two_phase(rt)?;
    assert_eq!(users.len(), 2);
    assert_eq!(users.first().map(|u| (u.0.as_str(), u.1.as_str(), u.2)), Some((operator_id.as_str(), "cafe_operator", false)));
    assert_eq!(users.get(1).map(|u| (u.0.as_str(), u.1.as_str(), u.2)), Some((viewer_id.as_str(), "viewer", false)));

    let (mut cookie_buf, mut cookie_len) = ([0_u8; 512], 0_usize);
    let op_uname = "cafe_operator";
    // SAFETY: login plain username.
    check_ok(
        unsafe {
            mandrill_identity_login(
                rt,
                op_uname.as_ptr(),
                op_uname.len(),
                pass.as_ptr(),
                pass.len(),
                cookie_buf.as_mut_ptr(),
                cookie_buf.len(),
                &raw mut cookie_len,
            )
        },
        "login plain username cafe_operator",
    )?;
    let cookie = slice_utf8(&cookie_buf, cookie_len)?;

    verify_rbac_role_lifecycle(rt, &operator_id, &cookie)?;
    verify_direct_user_claims_and_step_up(rt, &operator_id, &cookie, op_uname, pass)?;

    // SAFETY: close SQL pool before zero-leak audit.
    check_ok(unsafe { mandrill_sql_pool_close(rt, pool_id) }, "close identity admin pool")?;
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

#[test]
fn feature_2a_runtime_process_stats() -> Result<(), String> {
    let (mut pid, mut rss_bytes, mut cpu_us) = (0_u32, 0_u64, 0_u64);
    // SAFETY: valid output pointers.
    check_ok(
        unsafe { mandrill_runtime_process_stats(&raw mut pid, &raw mut rss_bytes, &raw mut cpu_us) },
        "mandrill_runtime_process_stats",
    )?;
    assert_eq!(pid, std::process::id());
    assert!(pid > 0);
    assert!(rss_bytes > 0);
    // SAFETY: all-null pointers MUST return InvalidArg.
    let null_rc = unsafe {
        mandrill_runtime_process_stats(
            core::ptr::null_mut(),
            core::ptr::null_mut(),
            core::ptr::null_mut(),
        )
    };
    assert_eq!(null_rc, MandrillStatus::InvalidArg.as_i32());
    Ok(())
}

fn send_http1_get(port: u16, path: &str) -> Result<String, String> {
    let mut stream = TcpStream::connect(("127.0.0.1", port))
        .map_err(|e| format!("connect 127.0.0.1:{port} failed: {e}"))?;
    stream
        .set_read_timeout(Some(Duration::from_secs(5)))
        .map_err(|e| format!("set_read_timeout failed: {e}"))?;
    let req = format!("GET {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n");
    stream
        .write_all(req.as_bytes())
        .map_err(|e| format!("write GET {path} failed: {e}"))?;
    let mut resp = String::new();
    let _ = stream
        .read_to_string(&mut resp)
        .map_err(|e| format!("read GET {path} failed: {e}"))?;
    Ok(resp)
}

fn verify_browser_cookie_and_cms_csrf_and_i18n(rt: *mut MandrillRuntime) -> Result<(), String> {
    // 1. Auth cookie MUST NOT emit RFC 6265bis-rejected `__Host-` without `Secure`.
    let mem_url = ":memory:";
    let mut pool_id: u64 = 0;
    // SAFETY: open in-memory Turso pool.
    check_ok(
        unsafe { mandrill_sql_pool_open(rt, mem_url.as_ptr(), mem_url.len(), 2, 0, &raw mut pool_id) },
        "open live contract pool",
    )?;
    let secret = "mandrill-live-browser-contract-key-32b!!";
    // SAFETY: initialize identity subsystem.
    check_ok(
        unsafe { mandrill_identity_init(rt, pool_id, secret.as_ptr(), secret.len()) },
        "identity_init live contract",
    )?;
    let pass = "BrowserContractPass!9";
    let _uid = signup_plain_user(rt, "browser_user", pass)?;
    let (mut cookie_buf, mut cookie_len) = ([0_u8; 512], 0_usize);
    let uname = "browser_user";
    // SAFETY: login emits RFC 6265-compliant non-__Host- HTTP auth cookie.
    check_ok(
        unsafe {
            mandrill_identity_login(
                rt,
                uname.as_ptr(),
                uname.len(),
                pass.as_ptr(),
                pass.len(),
                cookie_buf.as_mut_ptr(),
                cookie_buf.len(),
                &raw mut cookie_len,
            )
        },
        "identity_login live contract",
    )?;
    let set_cookie = slice_utf8(&cookie_buf, cookie_len)?;
    assert!(
        set_cookie.starts_with("mandrill_auth="),
        "auth cookie must use browser-accepted mandrill_auth prefix over HTTP, got: {set_cookie}"
    );
    assert!(
        !set_cookie.starts_with("__Host-"),
        "__Host- without Secure is silently dropped by browsers: {set_cookie}"
    );
    let (mut clear_buf, mut clear_len) = ([0_u8; 256], 0_usize);
    // SAFETY: logout clears the exact same auth cookie.
    check_ok(
        unsafe {
            mandrill_identity_logout(
                rt,
                set_cookie.as_ptr(),
                set_cookie.len(),
                clear_buf.as_mut_ptr(),
                clear_buf.len(),
                &raw mut clear_len,
            )
        },
        "identity_logout live contract",
    )?;
    let clear_hdr = slice_utf8(&clear_buf, clear_len)?;
    assert!(clear_hdr.starts_with("mandrill_auth=;"), "unexpected logout header: {clear_hdr}");
    assert!(clear_hdr.contains("Max-Age=0"), "missing Max-Age=0: {clear_hdr}");
    // SAFETY: close SQL pool before zero-leak audit.
    check_ok(unsafe { mandrill_sql_pool_close(rt, pool_id) }, "close live contract pool")?;
    verify_i18n_parent_fallback_and_cms_csrf(rt)
}

fn verify_i18n_parent_fallback_and_cms_csrf(rt: *mut MandrillRuntime) -> Result<(), String> {
    // 2. RFC 4647 parent-locale fallback: `fr-CA` missing key falls back to `fr` (NOT `en-US`).
    for (loc, key, val) in [
        ("en-US", "shared_only", "English fallback"),
        ("fr", "shared_only", "Texte français partagé"),
        ("fr-CA", "regional_only", "Texte québécois"),
    ] {
        // SAFETY: register test i18n entries.
        check_ok(
            unsafe {
                mandrill_web_i18n_register(
                    rt,
                    loc.as_ptr(),
                    loc.len(),
                    key.as_ptr(),
                    key.len(),
                    val.as_ptr(),
                    val.len(),
                )
            },
            "i18n register fallback",
        )?;
    }
    let (mut loc_buf, mut loc_len) = ([0_u8; 64], 0_usize);
    let (mut txt_buf, mut txt_len) = ([0_u8; 128], 0_usize);
    let req_loc = "fr-CA";
    let req_key = "shared_only";
    // SAFETY: translate `shared_only` under `fr-CA` must hit `fr` parent before `en-US`.
    check_ok(
        unsafe {
            mandrill_web_i18n_translate_args(
                rt,
                0,
                req_loc.as_ptr(),
                req_loc.len(),
                req_key.as_ptr(),
                req_key.len(),
                core::ptr::null(),
                0,
                loc_buf.as_mut_ptr(),
                loc_buf.len(),
                &raw mut loc_len,
                txt_buf.as_mut_ptr(),
                txt_buf.len(),
                &raw mut txt_len,
            )
        },
        "i18n parent fallback translate",
    )?;
    assert_eq!(slice_utf8(&loc_buf, loc_len)?, "fr");
    assert_eq!(slice_utf8(&txt_buf, txt_len)?, "Texte français partagé");

    // 3. CMS list page honors `csrf_field_name` ("csrf_token") and per-row `delete_csrf_token`.
    let res_spec = MandrillCmsResourceSpec {
        kind: BorrowedSlice::from_slice(b"pages"),
        singular_label: BorrowedSlice::from_slice(b"Page"),
        plural_label: BorrowedSlice::from_slice(b"Pages"),
        permission_prefix: BorrowedSlice::from_slice(b"cms:pages"),
        default_page_size: 20,
        flags: 0,
    };
    // SAFETY: register CMS resource.
    check_ok(
        unsafe { mandrill_cms_register_resource(rt, &raw const res_spec) },
        "register CMS pages",
    )?;
    let list_payload = r#"{"locale":"en-US","base_path":"/admin/cms","csrf_token":"list-tok","csrf_field_name":"csrf_token","manage_view":true,"items":[{"id":"7","title":"Intro","summary":"Start","status":"published","delete_csrf_token":"row-7-del-tok"}]}"#;
    let kind_s = "pages";
    let mut html_buf = vec![0_u8; 32 * 1024];
    let mut html_len = 0_usize;
    // SAFETY: render CMS list page with custom csrf_field_name and per-row delete CSRF token.
    check_ok(
        unsafe {
            mandrill_cms_render_list_page_with_data(
                rt,
                kind_s.as_ptr(),
                kind_s.len(),
                list_payload.as_ptr(),
                list_payload.len(),
                html_buf.as_mut_ptr(),
                html_buf.len(),
                &raw mut html_len,
            )
        },
        "render CMS list page",
    )?;
    let list_html = slice_utf8(&html_buf, html_len)?;
    assert!(
        list_html.contains("name=\"csrf_token\"") && list_html.contains("row-7-del-tok"),
        "CMS list delete form must use csrf_token and row delete_csrf_token, got: {list_html}"
    );
    assert!(
        !list_html.contains("name=\"_csrf\""),
        "CMS list must not hardcode _csrf when csrf_field_name is csrf_token"
    );
    Ok(())
}

#[test]
fn live_tcp_browser_contracts_cookies_traversal_i18n_cms_and_concurrency() -> Result<(), String> {
    let mut cfg = full_budget_config()?;
    cfg.server_bytes = 64 * 1024 * 1024;
    let mut rt: *mut MandrillRuntime = core::ptr::null_mut();
    // SAFETY: valid stack pointers for runtime creation with 64 MiB server budget (matching live apps).
    check_ok(unsafe { mandrill_runtime_create(&raw const cfg, &raw mut rt) }, "create live runtime")?;
    verify_browser_cookie_and_cms_csrf_and_i18n(rt)?;

    let web_cfg = MandrillWebSecurityConfig {
        feature_flags: 1, // CSP nonce enabled
        hsts_max_age_secs: 0,
        max_body_bytes: 1024 * 1024,
        csp_policy: BorrowedSlice::from_slice(b"default-src 'self'; script-src 'self' 'nonce'"),
        cors_origin: BorrowedSlice::from_slice(b""),
        static_dir: BorrowedSlice::from_slice(b""),
        default_locale: BorrowedSlice::from_slice(b"en-US"),
    };
    // SAFETY: configure CSP nonce hooks.
    check_ok(unsafe { mandrill_web_configure(rt, &raw const web_cfg) }, "web_configure")?;

    let wiki_route = MandrillRouteSpec {
        route_id: 1,
        flags: MANDRILL_ROUTE_FLAG_TRAVERSE,
        name: BorrowedSlice::from_slice(b"wiki-traverse"),
        pattern: BorrowedSlice::from_slice(b"/wiki/*traverse"),
        method: BorrowedSlice::from_slice(b"GET"),
    };
    let static_route = MandrillRouteSpec {
        route_id: 2,
        flags: 0,
        name: BorrowedSlice::from_slice(b"static"),
        pattern: BorrowedSlice::from_slice(b"/static/*subpath"),
        method: BorrowedSlice::from_slice(b"GET"),
    };
    // SAFETY: register traversal + static routes.
    check_ok(unsafe { mandrill_server_register_route(rt, &raw const wiki_route) }, "reg wiki")?;
    check_ok(unsafe { mandrill_server_register_route(rt, &raw const static_route) }, "reg static")?;

    let bind = "127.0.0.1:0";
    let mut port: u16 = 0;
    // SAFETY: start real `effect_server::Server` on ephemeral port.
    check_ok(
        unsafe { mandrill_server_start_listener(rt, bind.as_ptr(), bind.len(), &raw mut port) },
        "start live listener",
    )?;
    assert!(port > 0);

    let rt_addr = rt as usize;
    let stop = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
    let stop_worker = std::sync::Arc::clone(&stop);
    let worker = std::thread::spawn(move || {
        let rt_ptr = rt_addr as *mut MandrillRuntime;
        let mut batch = [MandrillEvent::empty(); 16];
        while !stop_worker.load(Ordering::Acquire) {
            let mut count: usize = 0;
            // SAFETY: poll EventRing while runtime is alive.
            let rc = unsafe {
                mandrill_runtime_wait_batch(rt_ptr, batch.as_mut_ptr(), batch.len(), 20, &raw mut count)
            };
            if rc != MandrillStatus::Ok.as_i32() && rc != MandrillStatus::Timeout.as_i32() {
                break;
            }
            for ev in batch.iter().take(count) {
                if ev.kind == MandrillEventKind::HttpRequest as u32 {
                    let req_id = ev.resource_id;
                    let mut head = MandrillHttpRequestHead {
                        request_id: 0,
                        route_id: 0,
                        header_count: 0,
                        method: BorrowedSlice::from_slice(b""),
                        path: BorrowedSlice::from_slice(b""),
                        query: BorrowedSlice::from_slice(b""),
                        csp_nonce: BorrowedSlice::from_slice(b""),
                        locale_tag: BorrowedSlice::from_slice(b""),
                        trace_id_hi: 0,
                        trace_id_lo: 0,
                    };
                    // SAFETY: read active request head.
                    let _ = unsafe { mandrill_http_request_head(rt_ptr, req_id, &raw mut head) };
                    let nonce = if head.csp_nonce.data.is_null() || head.csp_nonce.length == 0 {
                        String::new()
                    } else {
                        // SAFETY: slice valid while request is active.
                        let bytes = unsafe {
                            core::slice::from_raw_parts(head.csp_nonce.data, head.csp_nonce.length)
                        };
                        String::from_utf8_lossy(bytes).into_owned()
                    };
                    let mut cap_buf = [0_u8; 128];
                    let mut cap_len = 0_usize;
                    let cap_key = if head.route_id == 1 { "traverse" } else { "subpath" };
                    // SAFETY: read route capture.
                    let cap_rc = unsafe {
                        mandrill_http_request_route_param(
                            rt_ptr,
                            req_id,
                            cap_key.as_ptr(),
                            cap_key.len(),
                            cap_buf.as_mut_ptr(),
                            cap_buf.len(),
                            &raw mut cap_len,
                        )
                    };
                    let cap_val = if cap_rc == MandrillStatus::Ok.as_i32()
                        && let Some(slice) = cap_buf.get(..cap_len)
                    {
                        String::from_utf8_lossy(slice).into_owned()
                    } else {
                        String::from("<missing>")
                    };
                    let body = format!("route={} cap={} nonce={}", head.route_id, cap_val, nonce);
                    let ct = "text/plain; charset=utf-8";
                    let resp_head = MandrillHttpResponseHead {
                        status_code: 200,
                        flags: 0,
                        header_count: 0,
                        headers_ptr: core::ptr::null(),
                        content_type: BorrowedSlice::from_slice(ct.as_bytes()),
                    };
                    // SAFETY: linearly settle active HTTP request.
                    let _ = unsafe {
                        mandrill_http_respond_bytes(
                            rt_ptr,
                            req_id,
                            &raw const resp_head,
                            body.as_ptr(),
                            body.len(),
                        )
                    };
                }
            }
        }
    });

    // A. Traversal route MUST match `/wiki`, `/wiki/`, and `/wiki/docs/getting-started`.
    for (path, expected_cap) in [
        ("/wiki", ""),
        ("/wiki/", ""),
        ("/wiki/docs/getting-started", "docs/getting-started"),
    ] {
        let resp = send_http1_get(port, path)?;
        assert!(
            resp.starts_with("HTTP/1.1 200 OK"),
            "GET {path} expected 200 OK, got:\n{resp}"
        );
        let expected_prefix = format!("route=1 cap={expected_cap} nonce=");
        assert!(
            resp.contains(&expected_prefix),
            "GET {path} expected `{expected_prefix}`, got:\n{resp}"
        );
    }

    // B. 12 concurrent live HTTP/1.1 connections MUST all return 200 OK with matching CSP nonces.
    let mut handles = Vec::new();
    for i in 0..12_usize {
        handles.push(std::thread::spawn(move || {
            send_http1_get(port, &format!("/static/js/bundle_{i}.js"))
        }));
    }
    for (i, h) in handles.into_iter().enumerate() {
        let resp = h
            .join()
            .map_err(|_| format!("client thread {i} panicked"))??;
        assert!(
            resp.starts_with("HTTP/1.1 200 OK"),
            "concurrent static request {i} expected 200 OK (no 500!), got:\n{resp}"
        );
        let body = resp.split("\r\n\r\n").nth(1).unwrap_or("");
        let nonce = body.split("nonce=").nth(1).unwrap_or("").trim();
        assert!(!nonce.is_empty(), "missing CSP nonce on concurrent request {i}");
        assert!(
            resp.contains(&format!("'nonce-{nonce}'")),
            "response CSP header must match request nonce on request {i}:\n{resp}"
        );
    }

    stop.store(true, Ordering::Release);
    let _ = worker.join();
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

fn send_http1_post(port: u16, path: &str, body: &str) -> Result<String, String> {
    let mut stream = TcpStream::connect(("127.0.0.1", port))
        .map_err(|e| format!("connect 127.0.0.1:{port} failed: {e}"))?;
    stream
        .set_read_timeout(Some(Duration::from_secs(5)))
        .map_err(|e| format!("set_read_timeout failed: {e}"))?;
    let req = format!(
        "POST {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nContent-Type: text/plain\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    );
    stream
        .write_all(req.as_bytes())
        .map_err(|e| format!("write POST {path} failed: {e}"))?;
    let mut resp = String::new();
    let _ = stream
        .read_to_string(&mut resp)
        .map_err(|e| format!("read POST {path} failed: {e}"))?;
    Ok(resp)
}

fn verify_bad_identity_configs(rt: *mut MandrillRuntime, pool_id: u64, secret: &str) {
    let bad_configs = [
        // __Host- without Secure
        MandrillIdentityConfig {
            auth_cookie_name: BorrowedSlice::from_slice(b"__Host-auth"),
            flash_cookie_name: BorrowedSlice::from_slice(b"app_flash"),
            cookie_path: BorrowedSlice::from_slice(b"/"),
            session_ttl_secs: 3600,
            recent_auth_window_secs: 300,
            pbkdf2_iterations: 10_000,
            cookie_same_site: MandrillCookieSameSite::Lax as u32,
            cookie_secure: 0,
            lockout_on_failure: 1,
        },
        // __Host- with non-"/" path
        MandrillIdentityConfig {
            auth_cookie_name: BorrowedSlice::from_slice(b"__Host-auth"),
            flash_cookie_name: BorrowedSlice::from_slice(b"app_flash"),
            cookie_path: BorrowedSlice::from_slice(b"/app"),
            session_ttl_secs: 3600,
            recent_auth_window_secs: 300,
            pbkdf2_iterations: 10_000,
            cookie_same_site: MandrillCookieSameSite::Strict as u32,
            cookie_secure: 1,
            lockout_on_failure: 1,
        },
        // SameSite=None without Secure
        MandrillIdentityConfig {
            auth_cookie_name: BorrowedSlice::from_slice(b"app_auth"),
            flash_cookie_name: BorrowedSlice::from_slice(b"app_flash"),
            cookie_path: BorrowedSlice::from_slice(b"/"),
            session_ttl_secs: 3600,
            recent_auth_window_secs: 300,
            pbkdf2_iterations: 10_000,
            cookie_same_site: MandrillCookieSameSite::None as u32,
            cookie_secure: 0,
            lockout_on_failure: 1,
        },
        // Duplicate auth & flash cookie names
        MandrillIdentityConfig {
            auth_cookie_name: BorrowedSlice::from_slice(b"same_cookie"),
            flash_cookie_name: BorrowedSlice::from_slice(b"same_cookie"),
            cookie_path: BorrowedSlice::from_slice(b"/"),
            session_ttl_secs: 3600,
            recent_auth_window_secs: 300,
            pbkdf2_iterations: 10_000,
            cookie_same_site: MandrillCookieSameSite::Lax as u32,
            cookie_secure: 0,
            lockout_on_failure: 1,
        },
        // pbkdf2_iterations below floor
        MandrillIdentityConfig {
            auth_cookie_name: BorrowedSlice::from_slice(b"app_auth"),
            flash_cookie_name: BorrowedSlice::from_slice(b"app_flash"),
            cookie_path: BorrowedSlice::from_slice(b"/"),
            session_ttl_secs: 3600,
            recent_auth_window_secs: 300,
            pbkdf2_iterations: 9_999,
            cookie_same_site: MandrillCookieSameSite::Lax as u32,
            cookie_secure: 0,
            lockout_on_failure: 1,
        },
        // recent_auth_window > session_ttl
        MandrillIdentityConfig {
            auth_cookie_name: BorrowedSlice::from_slice(b"app_auth"),
            flash_cookie_name: BorrowedSlice::from_slice(b"app_flash"),
            cookie_path: BorrowedSlice::from_slice(b"/"),
            session_ttl_secs: 600,
            recent_auth_window_secs: 900,
            pbkdf2_iterations: 10_000,
            cookie_same_site: MandrillCookieSameSite::Lax as u32,
            cookie_secure: 0,
            lockout_on_failure: 1,
        },
    ];
    for (idx, bad) in bad_configs.iter().enumerate() {
        // SAFETY: valid pointers; invalid config MUST be rejected with InvalidConfig.
        let rc = unsafe {
            mandrill_identity_init_with_config(rt, pool_id, secret.as_ptr(), secret.len(), bad)
        };
        assert_eq!(
            rc,
            MandrillStatus::InvalidConfig.as_i32(),
            "bad identity config #{idx} must fail with InvalidConfig"
        );
    }
}

fn verify_prod_override_flash_and_logout(
    rt: *mut MandrillRuntime,
    login_cookie: &str,
) -> Result<(), String> {
    let flash_msg = "saved";
    let (mut fbuf, mut flen) = ([0_u8; 512], 0_usize);
    // SAFETY: flash push emits overridden `__Host-flash` cookie.
    check_ok(
        unsafe {
            mandrill_identity_session_flash_push(
                rt,
                core::ptr::null(),
                0,
                flash_msg.as_ptr(),
                flash_msg.len(),
                fbuf.as_mut_ptr(),
                fbuf.len(),
                &raw mut flen,
            )
        },
        "flash push prod override",
    )?;
    let flash_cookie = slice_utf8(&fbuf, flen)?;
    assert!(flash_cookie.starts_with("__Host-flash="), "got: {flash_cookie}");
    assert!(flash_cookie.contains("SameSite=Strict; Secure"), "got: {flash_cookie}");

    let (mut cbuf, mut clen) = ([0_u8; 256], 0_usize);
    // SAFETY: logout emits clearing Set-Cookie.
    check_ok(
        unsafe {
            mandrill_identity_logout(
                rt,
                login_cookie.as_ptr(),
                login_cookie.len(),
                cbuf.as_mut_ptr(),
                cbuf.len(),
                &raw mut clen,
            )
        },
        "logout prod override",
    )?;
    let clear_cookie = slice_utf8(&cbuf, clen)?;
    assert!(clear_cookie.starts_with("__Host-myapp=;"), "got: {clear_cookie}");
    assert!(clear_cookie.contains("SameSite=Strict; Secure"), "got: {clear_cookie}");
    Ok(())
}

#[test]
fn identity_config_overrides_rfc6265bis_validation_and_web_limits() -> Result<(), String> {
    let mut cfg = full_budget_config()?;
    cfg.server_bytes = 32 * 1024 * 1024;
    let mut rt: *mut MandrillRuntime = core::ptr::null_mut();
    // SAFETY: valid stack pointers for runtime creation.
    check_ok(unsafe { mandrill_runtime_create(&raw const cfg, &raw mut rt) }, "create cfg test rt")?;

    let mem_url = ":memory:";
    let mut pool_id: u64 = 0;
    // SAFETY: open in-memory Turso pool.
    check_ok(
        unsafe { mandrill_sql_pool_open(rt, mem_url.as_ptr(), mem_url.len(), 2, 0, &raw mut pool_id) },
        "open cfg test pool",
    )?;
    let secret = "mandrill-identity-config-override-32b!!";
    verify_bad_identity_configs(rt, pool_id, secret);

    // Valid production HTTPS override (`__Host-` + `Secure` + `SameSite=Strict`).
    let prod_cfg = MandrillIdentityConfig {
        auth_cookie_name: BorrowedSlice::from_slice(b"__Host-myapp"),
        flash_cookie_name: BorrowedSlice::from_slice(b"__Host-flash"),
        cookie_path: BorrowedSlice::from_slice(b"/"),
        session_ttl_secs: 3600,
        recent_auth_window_secs: 300,
        pbkdf2_iterations: 12_000,
        cookie_same_site: MandrillCookieSameSite::Strict as u32,
        cookie_secure: 1,
        lockout_on_failure: 0,
    };
    // SAFETY: valid production HTTPS identity config.
    check_ok(
        unsafe {
            mandrill_identity_init_with_config(
                rt,
                pool_id,
                secret.as_ptr(),
                secret.len(),
                &raw const prod_cfg,
            )
        },
        "identity_init_with_config prod",
    )?;
    let pass = "ProdOverridePass!9";
    let _uid = signup_plain_user(rt, "prod_user", pass)?;
    let (mut cookie_buf, mut cookie_len) = ([0_u8; 512], 0_usize);
    let uname = "prod_user";
    // SAFETY: login emits overridden `__Host-myapp` cookie with `SameSite=Strict; Secure`.
    check_ok(
        unsafe {
            mandrill_identity_login(
                rt,
                uname.as_ptr(),
                uname.len(),
                pass.as_ptr(),
                pass.len(),
                cookie_buf.as_mut_ptr(),
                cookie_buf.len(),
                &raw mut cookie_len,
            )
        },
        "login prod override",
    )?;
    let login_cookie = slice_utf8(&cookie_buf, cookie_len)?;
    assert!(login_cookie.starts_with("__Host-myapp="), "got: {login_cookie}");
    assert!(login_cookie.contains("SameSite=Strict; Secure"), "got: {login_cookie}");
    verify_prod_override_flash_and_logout(rt, &login_cookie)?;

    // SAFETY: close SQL pool before shutdown.
    check_ok(unsafe { mandrill_sql_pool_close(rt, pool_id) }, "close cfg test pool")?;
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

fn spawn_echo_responder_thread(
    rt: *mut MandrillRuntime,
    stop: std::sync::Arc<std::sync::atomic::AtomicBool>,
) -> std::thread::JoinHandle<()> {
    let rt_addr = rt as usize;
    std::thread::spawn(move || {
        let rt_ptr = rt_addr as *mut MandrillRuntime;
        let mut batch = [MandrillEvent::empty(); 8];
        while !stop.load(Ordering::Acquire) {
            let mut count = 0_usize;
            // SAFETY: poll EventRing.
            let rc = unsafe {
                mandrill_runtime_wait_batch(rt_ptr, batch.as_mut_ptr(), batch.len(), 20, &raw mut count)
            };
            if rc != MandrillStatus::Ok.as_i32() && rc != MandrillStatus::Timeout.as_i32() {
                break;
            }
            for ev in batch.iter().take(count) {
                if ev.kind == MandrillEventKind::HttpRequest as u32 {
                    let body = b"ok";
                    let ct = "text/plain";
                    let resp_head = MandrillHttpResponseHead {
                        status_code: 200,
                        flags: 0,
                        header_count: 0,
                        headers_ptr: core::ptr::null(),
                        content_type: BorrowedSlice::from_slice(ct.as_bytes()),
                    };
                    // SAFETY: settle active request.
                    let _ = unsafe {
                        mandrill_http_respond_bytes(
                            rt_ptr,
                            ev.resource_id,
                            &raw const resp_head,
                            body.as_ptr(),
                            body.len(),
                        )
                    };
                }
            }
        }
    })
}

#[test]
fn live_tcp_max_body_bytes_and_after_header_override() -> Result<(), String> {
    let mut cfg = full_budget_config()?;
    cfg.server_bytes = 32 * 1024 * 1024;
    let mut rt: *mut MandrillRuntime = core::ptr::null_mut();
    // SAFETY: valid stack pointers for runtime creation.
    check_ok(unsafe { mandrill_runtime_create(&raw const cfg, &raw mut rt) }, "create body cap rt")?;

    let web_cfg = MandrillWebSecurityConfig {
        feature_flags: 1,
        hsts_max_age_secs: 0,
        max_body_bytes: 64,
        csp_policy: BorrowedSlice::from_slice(b"default-src 'self'"),
        cors_origin: BorrowedSlice::from_slice(b""),
        static_dir: BorrowedSlice::from_slice(b""),
        default_locale: BorrowedSlice::from_slice(b"en-US"),
    };
    // SAFETY: configure strict 64-byte request body cap.
    check_ok(unsafe { mandrill_web_configure(rt, &raw const web_cfg) }, "web_configure 64B")?;

    let stage = MandrillPipelineStageSpec {
        phase: MandrillPipelinePhase::After as u32,
        order: 1,
        stage_name: BorrowedSlice::from_slice(b"set-header"),
        key: BorrowedSlice::from_slice(b"X-Frame-Options"),
        value: BorrowedSlice::from_slice(b"SAMEORIGIN"),
    };
    // SAFETY: register After-phase header override over BrowserDefaults DENY.
    check_ok(
        unsafe { mandrill_server_register_pipeline_stage(rt, &raw const stage) },
        "register After header override",
    )?;

    let route = MandrillRouteSpec {
        route_id: 1,
        flags: 0,
        name: BorrowedSlice::from_slice(b"echo"),
        pattern: BorrowedSlice::from_slice(b"/echo"),
        method: BorrowedSlice::from_slice(b"*"),
    };
    // SAFETY: register echo route.
    check_ok(unsafe { mandrill_server_register_route(rt, &raw const route) }, "reg echo")?;

    let bind = "127.0.0.1:0";
    let mut port: u16 = 0;
    // SAFETY: start live TCP listener.
    check_ok(
        unsafe { mandrill_server_start_listener(rt, bind.as_ptr(), bind.len(), &raw mut port) },
        "start body cap listener",
    )?;

    let stop = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
    let worker = spawn_echo_responder_thread(rt, std::sync::Arc::clone(&stop));

    // 1. Small GET succeeds with app-overridden `x-frame-options: SAMEORIGIN` (NOT hardcoded DENY!).
    let ok_resp = send_http1_get(port, "/echo")?;
    assert!(ok_resp.starts_with("HTTP/1.1 200 OK"), "GET /echo failed:\n{ok_resp}");
    assert!(
        ok_resp.to_ascii_lowercase().contains("x-frame-options: sameorigin"),
        "After stage must override BrowserDefaults X-Frame-Options:\n{ok_resp}"
    );

    // 2. Oversized POST (> 64 bytes) MUST return 413 Payload Too Large!
    let big_body = "x".repeat(128);
    let big_resp = send_http1_post(port, "/echo", &big_body)?;
    assert!(
        big_resp.starts_with("HTTP/1.1 413"),
        "POST exceeding max_body_bytes=64 must return 413, got:\n{big_resp}"
    );

    stop.store(true, Ordering::Release);
    let _ = worker.join();
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

fn verify_domain9_zero_cap_signup_precheck(rt: *mut MandrillRuntime) -> Result<(), String> {
    let email = "precheck@mandrill.test";
    let pass = "Str0ng!Pass#2026";
    let (mut uid_buf, mut uid_len) = ([0_u8; 64], 0_usize);
    // SAFETY: intentional cap == 0 probe must fail InvalidArg with 0 DB insert.
    let zero_rc = unsafe {
        mandrill_identity_signup(
            rt,
            email.as_ptr(),
            email.len(),
            pass.as_ptr(),
            pass.len(),
            uid_buf.as_mut_ptr(),
            0,
            &raw mut uid_len,
        )
    };
    assert_eq!(zero_rc, MandrillStatus::InvalidArg.as_i32());
    // Follow-up valid signup MUST succeed (proves zero-cap probe did NOT insert user!).
    // SAFETY: valid writable buffer.
    check_ok(
        unsafe {
            mandrill_identity_signup(
                rt,
                email.as_ptr(),
                email.len(),
                pass.as_ptr(),
                pass.len(),
                uid_buf.as_mut_ptr(),
                uid_buf.len(),
                &raw mut uid_len,
            )
        },
        "signup after zero-cap rejection",
    )
}

#[test]
fn formal_domains_7_to_12_cross_ffi_contracts() -> Result<(), String> {
    let rt = create_full_runtime()?;
    let db_path = std::env::temp_dir().join(format!(
        "mandrill_formal_d7_d12_{}.db",
        std::process::id()
    ));
    let _ = fs::remove_file(&db_path);
    let db_str = db_path.to_string_lossy();
    let mut pool_id: u64 = 0;
    // SAFETY: open live MVCC pool.
    check_ok(
        unsafe { mandrill_sql_pool_open(rt, db_str.as_ptr(), db_str.len(), 4, 1, &raw mut pool_id) },
        "sql_pool_open",
    )?;
    let key = b"0123456789abcdef0123456789abcdef";
    // SAFETY: init identity on pool.
    check_ok(
        unsafe { mandrill_identity_init(rt, pool_id, key.as_ptr(), key.len()) },
        "identity_init",
    )?;

    // Domain 9: mutating identity endpoints reject cap == 0 / null BEFORE mutating DB!
    verify_domain9_zero_cap_signup_precheck(rt)?;

    // Domain 7: async SQL completions carry exact `MANDRILL_EVENT_FLAG_SQL_*` tags.
    // SAFETY: submit async tx_begin.
    check_ok(
        unsafe { mandrill_sql_tx_begin_async(rt, pool_id, MandrillSqlTxMode::Concurrent as u32, 701) },
        "sql_tx_begin_async",
    )?;
    let tx_ev = wait_one_event(rt)?;
    assert_eq!(tx_ev.op_id, 701);
    assert_eq!(tx_ev.kind, MandrillEventKind::SqlOpComplete as u32);
    assert_eq!(tx_ev.status, MandrillStatus::Ok.as_i32());
    assert_eq!(tx_ev.flags, MANDRILL_EVENT_FLAG_SQL_TX);
    let async_tx_id = tx_ev.resource_id;
    assert!(async_tx_id > 0);
    // SAFETY: roll back tx cleanly.
    check_ok(unsafe { mandrill_sql_tx_rollback(rt, async_tx_id) }, "rollback async_tx_id")?;

    let q_sql = "SELECT 1 AS one";
    // SAFETY: submit async pool query.
    check_ok(
        unsafe {
            mandrill_sql_pool_query_async(
                rt,
                pool_id,
                q_sql.as_ptr(),
                q_sql.len(),
                core::ptr::null(),
                0,
                702,
            )
        },
        "sql_pool_query_async",
    )?;
    let q_ev = wait_one_event(rt)?;
    assert_eq!(q_ev.op_id, 702);
    assert_eq!(q_ev.kind, MandrillEventKind::SqlOpComplete as u32);
    assert_eq!(q_ev.status, MandrillStatus::Ok.as_i32());
    assert_eq!(q_ev.flags, MANDRILL_EVENT_FLAG_SQL_ROWSET);
    assert!(q_ev.resource_id > 0);
    // SAFETY: release rowset.
    check_ok(unsafe { mandrill_sql_rowset_release(rt, q_ev.resource_id) }, "release rowset")?;

    // Domain 11: `sql_pool_close` with an open uncommitted tx MUST NOT deadlock & MUST roll back!
    let mut open_tx: u64 = 0;
    // SAFETY: open live tx and leave uncommitted when closing pool.
    check_ok(
        unsafe {
            mandrill_sql_tx_begin(
                rt,
                pool_id,
                MandrillSqlTxMode::Concurrent as u32,
                &raw mut open_tx,
            )
        },
        "open uncommitted tx",
    )?;
    // SAFETY: pool_close must drop open_tx sender first and finish without deadlocking.
    check_ok(unsafe { mandrill_sql_pool_close(rt, pool_id) }, "pool_close with open tx")?;

    let _ = fs::remove_file(&db_path);
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

fn read_recent_logs_str(rt: *mut MandrillRuntime) -> Result<String, String> {
    let mut buf = vec![0_u8; 65_536];
    let mut len: usize = 0;
    // SAFETY: live runtime and valid output buffer.
    check_ok(
        unsafe { mandrill_otel_read_recent_logs(rt, buf.as_mut_ptr(), buf.len(), &raw mut len) },
        "mandrill_otel_read_recent_logs",
    )?;
    slice_utf8(&buf, len)
}

fn read_export_snapshot_json(rt: *mut MandrillRuntime) -> Result<effect::JsonValue, String> {
    let mut buf = vec![0_u8; 65_536];
    let mut len: usize = 0;
    // SAFETY: live runtime and valid output buffer.
    check_ok(
        unsafe { mandrill_otel_export_snapshot(rt, buf.as_mut_ptr(), buf.len(), &raw mut len) },
        "mandrill_otel_export_snapshot",
    )?;
    let raw = slice_utf8(&buf, len)?;
    let policy = effect::ParsePolicy {
        limits: effect::ParseLimits {
            bytes: std::num::NonZeroUsize::MIN.saturating_add(raw.len().max(1) - 1),
            depth: std::num::NonZeroUsize::MIN.saturating_add(15),
            nodes: std::num::NonZeroUsize::MIN.saturating_add(raw.len().saturating_add(32)),
            collection: std::num::NonZeroUsize::MIN.saturating_add(128),
            issues: std::num::NonZeroUsize::MIN,
        },
        errors: effect::SchemaErrorMode::First,
        unknown_fields: effect::UnknownFields::Ignore,
        duplicate_fields: effect::DuplicateFields::Reject,
    };
    let codec = effect::codec! {
        pure;
        decode: |v: &effect::JsonValue| Ok(v.clone()),
        encode: |v: &effect::JsonValue| Ok(v.clone()),
    };
    codec
        .parse_str(&raw, policy)
        .map_err(|err| format!("invalid export snapshot JSON ({raw}): {err}"))
}

fn encode_metric_labels_bin(pairs: &[(&str, &str)]) -> Vec<u8> {
    let mut out = Vec::new();
    let count = u32::try_from(pairs.len()).unwrap_or(0);
    out.extend_from_slice(&count.to_le_bytes());
    for (k, v) in pairs {
        let klen = u32::try_from(k.len()).unwrap_or(0);
        let vlen = u32::try_from(v.len()).unwrap_or(0);
        out.extend_from_slice(&klen.to_le_bytes());
        out.extend_from_slice(k.as_bytes());
        out.extend_from_slice(&vlen.to_le_bytes());
        out.extend_from_slice(v.as_bytes());
    }
    out
}

fn verify_domain_13_filter_and_atomic_reload(rt: *mut MandrillRuntime) -> Result<(), String> {
    let dir = "a=info,a::b=debug";
    // SAFETY: live runtime and valid UTF-8 filter string.
    check_ok(
        unsafe { mandrill_otel_configure_tracing(rt, dir.as_ptr(), dir.len(), 0) },
        "configure_tracing a=info,a::b=debug",
    )?;
    for bad in ["=info", "a:b=debug", "a::=debug", "a=notalevel"] {
        // SAFETY: malformed filter must return InvalidArg without mutating active rules.
        let rc = unsafe { mandrill_otel_configure_tracing(rt, bad.as_ptr(), bad.len(), 0) };
        assert_eq!(rc, MandrillStatus::InvalidArg.as_i32(), "expected InvalidArg for {bad}");
    }

    let cases: &[(u32, &str, &str)] = &[
        (1, "a::b::c", "allow_longest_prefix"),
        (1, "a::bc", "reject_non_boundary"),
        (2, "a::bc", "allow_parent_info"),
        (2, "a:b", "reject_single_colon"),
    ];
    for &(lvl, target, msg) in cases {
        // SAFETY: live runtime and valid slices.
        check_ok(
            unsafe {
                mandrill_otel_log_emit(rt, lvl, target.as_ptr(), target.len(), msg.as_ptr(), msg.len(), 0, 0)
            },
            "mandrill_otel_log_emit",
        )?;
    }
    let logs = read_recent_logs_str(rt)?;
    assert_eq!(logs.matches("allow_longest_prefix").count(), 1, "expected exactly 1 line:\n{logs}");
    assert_eq!(logs.matches("reject_non_boundary").count(), 0, "a::bc must NOT match a::b:\n{logs}");
    assert_eq!(logs.matches("allow_parent_info").count(), 1, "expected exactly 1 line:\n{logs}");
    assert_eq!(logs.matches("reject_single_colon").count(), 0, "a:b must NOT match a:\n{logs}");

    // Switch to JSON output (flags bit 2 = 4) and verify single structured JSON line.
    let json_dir = "json_target=info";
    // SAFETY: live runtime and valid filter string.
    check_ok(
        unsafe { mandrill_otel_configure_tracing(rt, json_dir.as_ptr(), json_dir.len(), 4) },
        "configure_tracing json_format",
    )?;
    let (jt, jm) = ("json_target", "structured_json_line");
    // SAFETY: live runtime and valid slices.
    check_ok(
        unsafe {
            mandrill_otel_log_emit(rt, 2, jt.as_ptr(), jt.len(), jm.as_ptr(), jm.len(), 0, 0)
        },
        "log_emit json",
    )?;
    let json_logs = read_recent_logs_str(rt)?;
    assert_eq!(json_logs.matches("structured_json_line").count(), 1);
    assert!(json_logs.contains("\"target\":\"json_target\""), "expected JSON log:\n{json_logs}");
    Ok(())
}

fn verify_domain_14_configure_and_start_span(
    rt: *mut MandrillRuntime,
) -> Result<(u64, u64, u64, u64), String> {
    let svc = "mandrill-d14-test";
    let filter = "mandrill_runtime::event_ring=debug,info";
    // SAFETY: zero shutdown budget rejected with InvalidConfig.
    let bad_rc = unsafe {
        mandrill_otel_configure_runtime(
            rt, svc.as_ptr(), svc.len(), filter.as_ptr(), filter.len(),
            core::ptr::null(), 0, 0, 0, 0, 128, 32, 1 | 8,
        )
    };
    assert_eq!(bad_rc, MandrillStatus::InvalidConfig.as_i32());

    // SAFETY: batch_size > batch_queue rejected with InvalidConfig.
    let bad_batch_rc = unsafe {
        mandrill_otel_configure_runtime(
            rt, svc.as_ptr(), svc.len(), filter.as_ptr(), filter.len(),
            core::ptr::null(), 0, 0, 0, 3_000, 16, 64, 1 | 8,
        )
    };
    assert_eq!(bad_batch_rc, MandrillStatus::InvalidConfig.as_i32());

    // SAFETY: valid runtime reconfiguration enabling EventRing tracing + flush_before_shutdown.
    check_ok(
        unsafe {
            mandrill_otel_configure_runtime(
                rt, svc.as_ptr(), svc.len(), filter.as_ptr(), filter.len(),
                core::ptr::null(), 0, 0, 0, 3_000, 128, 32, 1 | 8,
            )
        },
        "mandrill_otel_configure_runtime",
    )?;

    let parent_tp = "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01";
    let spec = MandrillOtelSpanSpec {
        name: bs_str("d14.checkout"),
        traceparent: bs_str(parent_tp),
        span_kind: 1,
        log_level: 2,
    };
    let (mut sh, mut thi, mut tlo, mut sid) = (0_u64, 0_u64, 0_u64, 0_u64);
    // SAFETY: live runtime and valid pointers.
    check_ok(
        unsafe {
            mandrill_otel_span_start(
                rt, &raw const spec, &raw mut sh, &raw mut thi, &raw mut tlo, &raw mut sid,
            )
        },
        "d14 span_start",
    )?;
    assert_eq!(thi, 0x4bf9_2f35_77b3_4da6);
    assert_eq!(tlo, 0xa3ce_929d_0e0e_4736);
    assert_ne!(sid, 0);
    Ok((sh, thi, tlo, sid))
}

fn verify_domain_14_span_ops_and_error_trace(
    rt: *mut MandrillRuntime,
    sh: u64,
    thi: u64,
    tlo: u64,
    sid: u64,
) -> Result<(), String> {
    let (k_str, v_str) = ("http.method", "POST");
    let (k_bool, k_status, k_total) = ("cache.hit", "http.status_code", "cart.total");
    // SAFETY: live span handle and valid slices.
    check_ok(
        unsafe {
            mandrill_otel_span_set_attr_typed(
                rt, sh, k_str.as_ptr(), k_str.len(), 0, 0, 0.0, v_str.as_ptr(), v_str.len(),
            )
        },
        "attr string",
    )?;
    // SAFETY: live span handle and valid keys.
    check_ok(
        unsafe {
            mandrill_otel_span_set_attr_typed(
                rt, sh, k_bool.as_ptr(), k_bool.len(), 1, 1, 0.0, core::ptr::null(), 0,
            )
        },
        "attr bool",
    )?;
    // SAFETY: live span handle and valid keys.
    check_ok(
        unsafe {
            mandrill_otel_span_set_attr_typed(
                rt, sh, k_status.as_ptr(), k_status.len(), 2, 201, 0.0, core::ptr::null(), 0,
            )
        },
        "attr i64",
    )?;
    // SAFETY: live span handle and valid keys.
    check_ok(
        unsafe {
            mandrill_otel_span_set_attr_typed(
                rt, sh, k_total.as_ptr(), k_total.len(), 3, 0, 42.5, core::ptr::null(), 0,
            )
        },
        "attr f64",
    )?;
    let (ev_name, status_msg) = ("payment.authorized", "transient_retry");
    let link_tp = "00-11111111111111112222222222222222-3333333333333333-01";
    // SAFETY: live span handle and valid slices.
    check_ok(
        unsafe { mandrill_otel_span_add_event(rt, sh, ev_name.as_ptr(), ev_name.len()) },
        "span_add_event",
    )?;
    // SAFETY: live span handle and valid message slice.
    check_ok(
        unsafe { mandrill_otel_span_set_status(rt, sh, 1, status_msg.as_ptr(), status_msg.len()) },
        "span_set_status",
    )?;
    // SAFETY: live span handle and valid W3C link traceparent.
    check_ok(
        unsafe { mandrill_otel_span_add_link(rt, sh, link_tp.as_ptr(), link_tp.len()) },
        "span_add_link",
    )?;

    // SAFETY: intentionally query unknown span handle while `sh` is active.
    assert_eq!(unsafe { mandrill_otel_span_end(rt, 999_999, 0) }, MandrillStatus::NotFound.as_i32());
    let mut err_detail = MandrillErrorDetail {
        subsystem: 0,
        status: 0,
        trace_id_hi: 0,
        trace_id_lo: 0,
        span_id: 0,
        message: bs(&[]),
    };
    // SAFETY: live runtime and valid detail out-pointer.
    check_ok(unsafe { mandrill_runtime_last_error(rt, &raw mut err_detail) }, "last_error")?;
    assert_eq!(err_detail.trace_id_hi, thi);
    assert_eq!(err_detail.trace_id_lo, tlo);
    assert_eq!(err_detail.span_id, sid);
    Ok(())
}

fn verify_domain_14_metrics_and_flush(rt: *mut MandrillRuntime, sh: u64) -> Result<(), String> {
    let labels = encode_metric_labels_bin(&[("route", "/checkout"), ("authorization", "secret")]);
    let (m_cnt, m_ud, m_lat) = ("orders.count", "orders.inflight", "orders.latency");
    // SAFETY: live runtime and valid slices.
    check_ok(
        unsafe {
            mandrill_otel_record_metric_labeled(
                rt, m_cnt.as_ptr(), m_cnt.len(), 0, 0, 3, 0.0, labels.as_ptr(), labels.len(),
            )
        },
        "metric CounterU64",
    )?;
    // SAFETY: conflicting kind on existing CounterU64 name must return Conflict.
    let conflict_rc = unsafe {
        mandrill_otel_record_metric_labeled(
            rt, m_cnt.as_ptr(), m_cnt.len(), 2, 0, 1, 0.0, labels.as_ptr(), labels.len(),
        )
    };
    assert_eq!(conflict_rc, MandrillStatus::Conflict.as_i32());
    // SAFETY: UpDownI64 with signed delta.
    check_ok(
        unsafe {
            mandrill_otel_record_metric_labeled(
                rt, m_ud.as_ptr(), m_ud.len(), 1, 0, -2, 0.0, labels.as_ptr(), labels.len(),
            )
        },
        "metric UpDownI64",
    )?;
    // SAFETY: exact 12.0ms with LatencyUnit::Milliseconds (2) succeeds.
    check_ok(
        unsafe {
            mandrill_otel_record_metric_labeled(
                rt, m_lat.as_ptr(), m_lat.len(), 5, 2, 0, 12.0, labels.as_ptr(), labels.len(),
            )
        },
        "metric LatencyMs exact",
    )?;
    // SAFETY: fractional 12.5ms with LatencyUnit::Milliseconds (2) fails with PrecisionLoss.
    let loss_rc = unsafe {
        mandrill_otel_record_metric_labeled(
            rt, m_lat.as_ptr(), m_lat.len(), 5, 2, 0, 12.5, labels.as_ptr(), labels.len(),
        )
    };
    assert_eq!(loss_rc, MandrillStatus::InvalidArg.as_i32());

    // SAFETY: end span and trigger real OTel flush.
    check_ok(unsafe { mandrill_otel_span_end(rt, sh, 0) }, "d14 span_end")?;
    // SAFETY: live runtime.
    check_ok(unsafe { mandrill_otel_submit_flush(rt, 1401) }, "d14 submit_flush")?;
    let flush_ev = wait_one_event(rt)?;
    assert_eq!(flush_ev.kind, MandrillEventKind::OtelFlushComplete as u32);
    assert_eq!(flush_ev.status, MandrillStatus::Ok.as_i32());
    assert_eq!(flush_ev.op_id, 1401);

    let snap = read_export_snapshot_json(rt)?;
    assert_eq!(snap.get("provider_status").and_then(effect::JsonValue::as_str), Some("active"));
    assert_eq!(
        snap.get("service_name").and_then(effect::JsonValue::as_str),
        Some("mandrill-d14-test")
    );
    assert!(
        snap.get("exported_spans").and_then(effect::JsonValue::as_i64).unwrap_or(0) >= 1,
        "expected >= 1 real exported span: {snap:?}"
    );
    assert_eq!(snap.get("discarded_trace_batches").and_then(effect::JsonValue::as_i64), Some(0));
    Ok(())
}

fn verify_domain_14_real_otel_lifecycle(rt: *mut MandrillRuntime) -> Result<(), String> {
    let (sh, thi, tlo, sid) = verify_domain_14_configure_and_start_span(rt)?;
    verify_domain_14_span_ops_and_error_trace(rt, sh, thi, tlo, sid)?;
    verify_domain_14_metrics_and_flush(rt, sh)
}

fn drain_domain_15_events(
    rt: *mut MandrillRuntime,
    thi: u64,
    tlo: u64,
    synth_req_id: u64,
) -> Result<(), String> {
    let (mut saw_ping, mut saw_timer, mut saw_http) = (false, false, false);
    for _ in 0..8 {
        if saw_ping && saw_timer && saw_http {
            break;
        }
        let ev = wait_one_event(rt)?;
        if ev.kind == MandrillEventKind::PingComplete as u32 && ev.op_id == 1502 {
            assert_eq!(ev.trace_id_hi, thi);
            assert_eq!(ev.trace_id_lo, tlo);
            saw_ping = true;
        } else if ev.kind == MandrillEventKind::TimerFired as u32 && ev.op_id == 1501 {
            saw_timer = true;
        } else if ev.kind == MandrillEventKind::HttpRequest as u32 && ev.resource_id == synth_req_id
        {
            assert_eq!(ev.trace_id_hi, 0xbbbb_bbbb_bbbb_bbbb);
            assert_eq!(ev.trace_id_lo, 0x3333_3333_3333_3333);
            let resp_head = MandrillHttpResponseHead {
                status_code: 200,
                flags: 0,
                header_count: 0,
                headers_ptr: core::ptr::null(),
                content_type: bs_str("text/plain"),
            };
            let body = b"ok";
            // SAFETY: settle synthetic request cleanly.
            check_ok(
                unsafe {
                    mandrill_http_respond_bytes(
                        rt, synth_req_id, &raw const resp_head, body.as_ptr(), body.len(),
                    )
                },
                "d15 respond_bytes",
            )?;
            saw_http = true;
        }
    }
    assert!(saw_ping && saw_timer && saw_http);
    Ok(())
}

fn verify_domain_15_event_ring_and_shutdown(rt: *mut MandrillRuntime) -> Result<(), String> {
    let span_tp = "00-aaaaaaaaaaaaaaaa1111111111111111-2222222222222222-01";
    let spec = MandrillOtelSpanSpec {
        name: bs_str("d15.inflight.parent"),
        traceparent: bs_str(span_tp),
        span_kind: 0,
        log_level: 2,
    };
    let (mut sh, mut thi, mut tlo, mut sid) = (0_u64, 0_u64, 0_u64, 0_u64);
    // SAFETY: live runtime and valid pointers.
    check_ok(
        unsafe {
            mandrill_otel_span_start(
                rt, &raw const spec, &raw mut sh, &raw mut thi, &raw mut tlo, &raw mut sid,
            )
        },
        "d15 span_start",
    )?;
    let expected_trace_hex = format!("{thi:016x}{tlo:016x}\t{sid:016x}");

    // SAFETY: live runtime.
    check_ok(unsafe { mandrill_tokio_submit_timer(rt, 1501, 80) }, "d15 submit_timer")?;
    // SAFETY: live runtime.
    check_ok(unsafe { mandrill_runtime_submit_ping(rt, 1502, 77) }, "d15 submit_ping")?;

    let http_tp = "00-bbbbbbbbbbbbbbbb3333333333333333-4444444444444444-01";
    let hdrs = [header_pair("traceparent", http_tp)];
    let (m, p) = ("GET", "/d15-probe");
    let mut synth_req_id: u64 = 0;
    // SAFETY: live runtime and valid header pair slice.
    check_ok(
        unsafe {
            mandrill_server_inject_synthetic_request(
                rt, m.as_ptr(), m.len(), p.as_ptr(), p.len(), core::ptr::null(), 0,
                hdrs.as_ptr(), hdrs.len(), core::ptr::null(), 0, &raw mut synth_req_id,
            )
        },
        "d15 inject_synthetic_request",
    )?;

    let mut tsv_buf = vec![0_u8; 16_384];
    let mut tsv_len: usize = 0;
    // SAFETY: live runtime and valid output buffer.
    check_ok(
        unsafe {
            mandrill_runtime_inflight_ops(rt, tsv_buf.as_mut_ptr(), tsv_buf.len(), &raw mut tsv_len)
        },
        "d15 inflight_ops",
    )?;
    let tsv = slice_utf8(&tsv_buf, tsv_len)?;
    assert!(tsv.contains("ring_depth="), "missing ring_depth header:\n{tsv}");
    assert!(
        tsv.contains("1501\ttokio\ttimer\t0\t") && tsv.contains(&expected_trace_hex),
        "expected timer op 1501 with correlated W3C trace+span IDs in TSV:\n{tsv}"
    );
    assert!(
        tsv.contains("http\tsynthetic_request")
            && tsv.contains("bbbbbbbbbbbbbbbb3333333333333333\t4444444444444444"),
        "expected synthetic HTTP op with its own traceparent in TSV:\n{tsv}"
    );

    drain_domain_15_events(rt, thi, tlo, synth_req_id)?;
    let ring_logs = read_recent_logs_str(rt)?;
    assert!(
        ring_logs.contains("mandrill_runtime::event_ring"),
        "expected live EventRing tracing events:\n{ring_logs}"
    );

    // SAFETY: end span and perform idempotent ordered provider shutdown.
    check_ok(unsafe { mandrill_otel_span_end(rt, sh, 0) }, "d15 span_end")?;
    // SAFETY: live runtime.
    check_ok(unsafe { mandrill_otel_shutdown_providers(rt) }, "shutdown_providers first")?;
    // SAFETY: idempotent second shutdown call succeeds cleanly.
    check_ok(unsafe { mandrill_otel_shutdown_providers(rt) }, "shutdown_providers second")?;

    let post_snap = read_export_snapshot_json(rt)?;
    assert_eq!(
        post_snap.get("provider_status").and_then(effect::JsonValue::as_str),
        Some("shutdown")
    );
    // SAFETY: live runtime; flush after provider shutdown must return Closed.
    assert_eq!(unsafe { mandrill_otel_submit_flush(rt, 1599) }, MandrillStatus::Closed.as_i32());
    Ok(())
}

#[test]
fn formal_domains_13_to_15_otel_tracing_event_ring() -> Result<(), String> {
    let rt = create_full_runtime()?;
    verify_domain_13_filter_and_atomic_reload(rt)?;
    verify_domain_14_real_otel_lifecycle(rt)?;
    verify_domain_15_event_ring_and_shutdown(rt)?;
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}
