//! Language-neutral prebuilt Rust `Effect<A, E, R>` server runtime (`libmandrill_runtime`).
//!
//! Exposes a 100% zero-JSON `#[repr(C)]` C ABI consumed by SBCL 2.6 + Coalton 0.2 via `cffi`
//! (and any other native host), standing strictly on untouched `crates/effect*` foundations:
//! - Pure-Rust root `PreparedMemory` + `ProgramAllocator` + AWS-LC + zstd (`with-rust-allocator`)
//! - Exact mathematical demand calculation with zero magic numbers and zero silent clamps
//! - Regional `PreparedQueue<MandrillEvent>` event/completion ring (ZERO Tokio/Rayon -> SBCL callbacks)
//! - Full Phase 2 C ABIs: `effect_ops`, `tokio_ops`, `rayon_ops`, `http`, `html`, `web`, `sql`,
//!   `identity`, `cms` (`maud`-free on `effect_html` + `@ui-sdk/web`), and `otel`
//! - Deterministic reverse-order shutdown auditing 0 leaked bytes / 0 unsettled handles

pub mod abi;
mod c_api_cms;
mod c_api_core;
mod c_api_data;
mod c_api_web_html;
mod cms;
mod effect_ops;
mod event_ring;
mod html;
mod http;
mod identity;
pub mod memory;
mod otel;
mod rayon_ops;
mod runtime;
mod sql;
mod tokio_ops;
mod web;

pub use abi::{
    MANDRILL_ABI_VERSION, MandrillAbiInfo, MandrillBorrowedSlice, MandrillBudgetConfig,
    MandrillCmsCapabilityKind, MandrillCmsFormFieldSpec, MandrillCmsResourceSpec,
    MandrillDatastarMode, MandrillDemandReport, MandrillErrorDetail, MandrillEvent,
    MandrillEventKind, MandrillHeaderPair, MandrillHttpClientRequest, MandrillHttpRequestHead,
    MandrillHttpResponseHead, MandrillIdentityAuthCtx, MandrillIdentityGrantKind,
    MandrillMemoryStats, MandrillOtelSpanSpec, MandrillPipelinePhase, MandrillPipelineStageSpec,
    MandrillRayonJobKind, MandrillRouteSpec, MandrillRuntime, MandrillShutdownReport,
    MandrillSqlCell, MandrillSqlMigrationSpec, MandrillSqlParam, MandrillSqlParamKind,
    MandrillSqlTxMode, MandrillStatus, MandrillSubsystem, MandrillWebSecurityConfig,
};
pub use c_api_cms::{
    mandrill_cms_build_authoring_sse_patch, mandrill_cms_build_canonical_url,
    mandrill_cms_build_json_ld, mandrill_cms_build_sitemap_entries_xml,
    mandrill_cms_build_sitemap_index_xml, mandrill_cms_build_sitemap_xml,
    mandrill_cms_clear_page_override, mandrill_cms_collect_localized_drafts,
    mandrill_cms_complete_capability_call, mandrill_cms_configure_resource_model,
    mandrill_cms_content_media_from_attachments, mandrill_cms_filter_toggle_url,
    mandrill_cms_filtered_list_seo, mandrill_cms_format_localized_date_short,
    mandrill_cms_format_localized_datetime, mandrill_cms_format_unix_timestamp,
    mandrill_cms_list_synced_permissions, mandrill_cms_media_shortcode,
    mandrill_cms_normalize_attachments, mandrill_cms_normalize_datetime,
    mandrill_cms_normalize_duration, mandrill_cms_parse_authoring_fields_json,
    mandrill_cms_parse_localized_descriptions, mandrill_cms_parse_relation_selection,
    mandrill_cms_pending_capability_details, mandrill_cms_register_resource,
    mandrill_cms_render_canonical_page, mandrill_cms_render_dashboard_page_with_data,
    mandrill_cms_render_detail_page_with_data, mandrill_cms_render_form_page_with_state,
    mandrill_cms_render_list_page_with_data, mandrill_cms_render_search_sse,
    mandrill_cms_render_seo_head, mandrill_cms_render_seo_head_full,
    mandrill_cms_render_shortcodes, mandrill_cms_request_detail_page,
    mandrill_cms_request_execute_command, mandrill_cms_request_list_page,
    mandrill_cms_request_media_resolve, mandrill_cms_resolve_actions,
    mandrill_cms_resolve_asset_url, mandrill_cms_sanitize_html,
    mandrill_cms_serialize_localized_descriptions, mandrill_cms_set_document_layout,
    mandrill_cms_set_field_typed_editor, mandrill_cms_set_page_override,
    mandrill_cms_set_resource_form_schema, mandrill_cms_set_translations, mandrill_cms_slugify,
    mandrill_cms_source_from_stored_fields, mandrill_cms_storage_columns_for_format,
    mandrill_cms_temporal_status, mandrill_cms_tokenize_search,
    mandrill_cms_validate_builtin_contract, mandrill_cms_validate_relation_rows,
    mandrill_cms_validate_timezone,
};
pub use c_api_core::{
    mandrill_effect_cache_clear, mandrill_effect_cache_configure, mandrill_effect_cache_get,
    mandrill_effect_cache_invalidate, mandrill_effect_cache_put, mandrill_effect_config_env_get,
    mandrill_effect_cron_next_utc, mandrill_effect_http_client_release,
    mandrill_effect_http_client_submit, mandrill_effect_http_client_take_response,
    mandrill_effect_json_parse, mandrill_effect_json_writer_begin,
    mandrill_effect_json_writer_begin_array, mandrill_effect_json_writer_begin_object,
    mandrill_effect_json_writer_end_array, mandrill_effect_json_writer_end_object,
    mandrill_effect_json_writer_field_bool, mandrill_effect_json_writer_field_f64,
    mandrill_effect_json_writer_field_i64, mandrill_effect_json_writer_field_null,
    mandrill_effect_json_writer_field_str, mandrill_effect_json_writer_finish,
    mandrill_effect_json_writer_key, mandrill_effect_json_writer_release,
    mandrill_effect_json_writer_value_bool, mandrill_effect_json_writer_value_f64,
    mandrill_effect_json_writer_value_i64, mandrill_effect_json_writer_value_null,
    mandrill_effect_json_writer_value_str, mandrill_effect_metric_counter_inc,
    mandrill_effect_metric_gauge_set, mandrill_effect_metric_histogram_observe,
    mandrill_effect_random_bytes, mandrill_effect_random_range, mandrill_effect_random_u64,
    mandrill_event_release_payload, mandrill_rayon_read_result, mandrill_rayon_submit_hash_batch,
    mandrill_rayon_submit_job, mandrill_runtime_process_stats, mandrill_tokio_clock_now_ns,
    mandrill_tokio_clock_utc_ms, mandrill_tokio_submit_blocking_file_read,
    mandrill_tokio_submit_timer,
};
pub use c_api_data::{
    mandrill_identity_add_role_claim, mandrill_identity_add_user_claim,
    mandrill_identity_assign_user_role, mandrill_identity_auth_outcome_ctx,
    mandrill_identity_auth_outcome_details, mandrill_identity_auth_outcome_release,
    mandrill_identity_authenticate_async, mandrill_identity_authenticate_cookie,
    mandrill_identity_authorize_live_async, mandrill_identity_check_permission,
    mandrill_identity_create_role, mandrill_identity_delete_role,
    mandrill_identity_grant_role_claim, mandrill_identity_init, mandrill_identity_list_roles,
    mandrill_identity_list_users, mandrill_identity_login, mandrill_identity_login_async,
    mandrill_identity_logout, mandrill_identity_mint_csrf, mandrill_identity_remove_role_claim,
    mandrill_identity_remove_user_claim, mandrill_identity_rename_role,
    mandrill_identity_revoke_role_claim, mandrill_identity_session_flash_peek,
    mandrill_identity_session_flash_pop, mandrill_identity_session_flash_push,
    mandrill_identity_signup, mandrill_identity_signup_async, mandrill_identity_verify_csrf,
    mandrill_identity_verify_password, mandrill_otel_log_emit,
    mandrill_otel_read_recent_logs, mandrill_otel_record_counter, mandrill_otel_record_latency_ms,
    mandrill_otel_span_add_event, mandrill_otel_span_end, mandrill_otel_span_set_attr,
    mandrill_otel_span_start, mandrill_otel_span_traceparent, mandrill_otel_submit_flush,
    mandrill_otel_validate_traceparent, mandrill_sql_migrate_down,
    mandrill_sql_migrate_down_async, mandrill_sql_migrate_plan_async,
    mandrill_sql_migrate_recover_async, mandrill_sql_migrate_up, mandrill_sql_migrate_up_async,
    mandrill_sql_pool_close, mandrill_sql_pool_exec_async, mandrill_sql_pool_open,
    mandrill_sql_pool_query_async, mandrill_sql_rowset_cell, mandrill_sql_rowset_col_name,
    mandrill_sql_rowset_dims, mandrill_sql_rowset_release, mandrill_sql_take_exec_summary,
    mandrill_sql_take_migration_plan, mandrill_sql_tx_begin, mandrill_sql_tx_begin_async,
    mandrill_sql_tx_commit, mandrill_sql_tx_commit_async, mandrill_sql_tx_exec,
    mandrill_sql_tx_exec_async, mandrill_sql_tx_query, mandrill_sql_tx_query_async,
    mandrill_sql_tx_release_savepoint_async, mandrill_sql_tx_rollback,
    mandrill_sql_tx_rollback_async, mandrill_sql_tx_rollback_to_savepoint_async,
    mandrill_sql_tx_savepoint_async,
};
pub use c_api_web_html::{
    mandrill_html_datastar_patch_elements, mandrill_html_datastar_patch_signals,
    mandrill_html_http_suspense_abort, mandrill_html_http_suspense_begin,
    mandrill_html_http_suspense_resolve_slot, mandrill_html_sink_attr,
    mandrill_html_sink_bool_attr, mandrill_html_sink_checkpoint, mandrill_html_sink_close_tag,
    mandrill_html_sink_create, mandrill_html_sink_finish, mandrill_html_sink_open_tag,
    mandrill_html_sink_raw_script_json, mandrill_html_sink_release, mandrill_html_sink_rollback,
    mandrill_html_sink_text, mandrill_html_sink_trusted, mandrill_html_sink_url_attr,
    mandrill_html_suspense_begin, mandrill_html_suspense_finish,
    mandrill_html_suspense_submit_slot, mandrill_http_request_body, mandrill_http_request_head,
    mandrill_http_request_header, mandrill_http_request_route_param,
    mandrill_http_request_snapshot, mandrill_http_respond_bytes, mandrill_http_stream_begin,
    mandrill_http_stream_finish, mandrill_http_stream_push_chunk,
    mandrill_server_accept_matches, mandrill_server_check_same_origin, mandrill_server_cookie_get,
    mandrill_server_encode_url_part, mandrill_server_form_param, mandrill_server_format_url,
    mandrill_server_inject_synthetic_request, mandrill_server_join_encoded_path,
    mandrill_server_negotiate_accept, mandrill_server_parse_set_cookie_pair,
    mandrill_server_parse_traversal_segments, mandrill_server_query_param,
    mandrill_server_read_synthetic_response, mandrill_server_read_synthetic_response_packed,
    mandrill_server_register_pipeline_stage, mandrill_server_register_route,
    mandrill_server_resolve_authority, mandrill_server_reverse_route,
    mandrill_server_reverse_route_full, mandrill_server_start_listener,
    mandrill_web_canonicalize_locale, mandrill_web_check_cors_origin, mandrill_web_compute_etag,
    mandrill_web_configure, mandrill_web_culture_primary_subtag, mandrill_web_generate_csp_header,
    mandrill_web_i18n_load_dir, mandrill_web_i18n_pin_request, mandrill_web_i18n_publish,
    mandrill_web_i18n_register, mandrill_web_i18n_stage, mandrill_web_i18n_translate,
    mandrill_web_i18n_translate_args, mandrill_web_i18n_write_html_sink,
    mandrill_web_i18n_write_html_sink_args, mandrill_web_if_none_match,
    mandrill_web_load_vite_manifest, mandrill_web_negotiate_locale,
    mandrill_web_prometheus_inc_counter, mandrill_web_prometheus_scrape,
    mandrill_web_read_static_file, mandrill_web_read_static_file_full,
    mandrill_web_read_static_file_meta, mandrill_web_resolve_vite_asset, mandrill_ws_close,
    mandrill_ws_send_text,
};

use core::time::Duration;
use native_interop::catch_ffi;
use runtime::MandrillRuntimeInner;

/// Populate `*out_info` with exact ABI version and `size_of`/`align_of` of every C-ABI struct.
///
/// # Safety
/// `out_info` must be non-null and writable for one [`MandrillAbiInfo`].
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_runtime_abi_info(out_info: *mut MandrillAbiInfo) -> i32 {
    catch_ffi(|| {
        if out_info.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        // SAFETY: caller guarantees `out_info` is non-null and properly aligned for write.
        unsafe {
            out_info.write(MandrillAbiInfo::current());
        }
        Ok(MandrillStatus::Ok.as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Compute exact mathematical minimum byte budgets for `config` without allocating any runtime.
///
/// # Safety
/// `config` must be readable for one [`MandrillBudgetConfig`]; `out_demand` must be writable
/// for one [`MandrillDemandReport`].
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_runtime_compute_demand(
    config: *const MandrillBudgetConfig,
    out_demand: *mut MandrillDemandReport,
) -> i32 {
    catch_ffi(|| {
        if config.is_null() || out_demand.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        // SAFETY: null pointers checked above; caller guarantees valid aligned structs.
        let cfg = unsafe { &*config };
        match memory::compute_foundation_demand(cfg) {
            Ok(report) => {
                // SAFETY: `out_demand` checked non-null above.
                unsafe {
                    out_demand.write(report);
                }
                Ok(MandrillStatus::Ok.as_i32())
            }
            Err((status, _)) => Ok(status.as_i32()),
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Validate caller-supplied budgets, prepare ONE pure-Rust `PreparedMemory`, and start the runtime.
///
/// # Safety
/// `config` must be readable for one [`MandrillBudgetConfig`]; `out_runtime` must be writable
/// for one `*mut MandrillRuntime` pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_runtime_create(
    config: *const MandrillBudgetConfig,
    out_runtime: *mut *mut MandrillRuntime,
) -> i32 {
    catch_ffi(|| {
        if config.is_null() || out_runtime.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        // SAFETY: `config` validated non-null above.
        let cfg = unsafe { &*config };
        match MandrillRuntimeInner::create(cfg) {
            Ok(inner) => {
                let raw = Box::into_raw(inner).cast::<MandrillRuntime>();
                // SAFETY: `out_runtime` validated non-null above.
                unsafe {
                    out_runtime.write(raw);
                }
                Ok(MandrillStatus::Ok.as_i32())
            }
            Err((status, _)) => {
                // SAFETY: `out_runtime` validated non-null above.
                unsafe {
                    out_runtime.write(core::ptr::null_mut());
                }
                Ok(status.as_i32())
            }
        }
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Wait on the calling host worker thread (`sb-thread`) until `1..=max_events` arrive on the
/// regional `PreparedQueue` event ring, `timeout_ms` expires, or the runtime shuts down.
///
/// # Safety
/// - `runtime` must be a live pointer returned by [`mandrill_runtime_create`].
/// - `out_events` must be writable for `max_events` elements in non-moving C memory.
/// - `out_count` must be non-null and writable for one `usize`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_runtime_wait_batch(
    runtime: *mut MandrillRuntime,
    out_events: *mut MandrillEvent,
    max_events: usize,
    timeout_ms: u32,
    out_count: *mut usize,
) -> i32 {
    catch_ffi(|| {
        if runtime.is_null() || out_events.is_null() || out_count.is_null() || max_events == 0 {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        // SAFETY: caller guarantees `out_events` is writable for `max_events` elements.
        let slice = unsafe { core::slice::from_raw_parts_mut(out_events, max_events) };
        // SAFETY: caller guarantees `runtime` is a live `MandrillRuntimeInner` pointer.
        let (status, count) = unsafe { &*runtime.cast::<MandrillRuntimeInner>() }
            .wait_batch(slice, Duration::from_millis(u64::from(timeout_ms)));
        // SAFETY: `out_count` validated non-null above.
        unsafe {
            out_count.write(count);
        }
        Ok(status.as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Submit an async ping executed on Tokio via `Effect<A, E, R>`, delivering
/// `MandrillEventKind::PingComplete` onto the regional event ring.
///
/// # Safety
/// `runtime` must be a live pointer returned by [`mandrill_runtime_create`].
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_runtime_submit_ping(
    runtime: *mut MandrillRuntime,
    op_id: u64,
    aux_id: u64,
) -> i32 {
    catch_ffi(|| {
        if runtime.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        // SAFETY: caller guarantees `runtime` is live.
        let inner = unsafe { &*runtime.cast::<MandrillRuntimeInner>() };
        Ok(inner.submit_ping(op_id, aux_id).as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Request graceful shutdown: cancels root `Cancellation` and emits `LifespanShutdown`.
///
/// # Safety
/// `runtime` must be a live pointer returned by [`mandrill_runtime_create`].
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_runtime_request_shutdown(runtime: *mut MandrillRuntime) -> i32 {
    catch_ffi(|| {
        if runtime.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        // SAFETY: caller guarantees `runtime` is live.
        let inner = unsafe { &*runtime.cast::<MandrillRuntimeInner>() };
        Ok(inner.request_shutdown().as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Copy live regional and process memory counters into `*out_stats`.
///
/// # Safety
/// `runtime` must be live; `out_stats` must be writable for one [`MandrillMemoryStats`].
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_runtime_memory_report(
    runtime: *mut MandrillRuntime,
    out_stats: *mut MandrillMemoryStats,
) -> i32 {
    catch_ffi(|| {
        if runtime.is_null() || out_stats.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        // SAFETY: caller guarantees `runtime` is live and `out_stats` is writable.
        let stats = unsafe { &*runtime.cast::<MandrillRuntimeInner>() }.memory_stats();
        unsafe {
            out_stats.write(stats);
        }
        Ok(MandrillStatus::Ok.as_i32())
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Read the latest structured error detail from the runtime's regional error buffer.
///
/// # Safety
/// `runtime` must be live; `out_detail` must be writable for one [`MandrillErrorDetail`].
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_runtime_last_error(
    runtime: *mut MandrillRuntime,
    out_detail: *mut MandrillErrorDetail,
) -> i32 {
    catch_ffi(|| {
        if runtime.is_null() || out_detail.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        // SAFETY: caller guarantees `runtime` is live and `out_detail` is writable.
        let inner = unsafe { &*runtime.cast::<MandrillRuntimeInner>() };
        inner.last_error_detail().map_or_else(
            || Ok(MandrillStatus::Closed.as_i32()),
            |detail| {
                unsafe {
                    out_detail.write(detail);
                }
                Ok(MandrillStatus::Ok.as_i32())
            },
        )
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Deterministically drain all providers, release all regional storage, audit 0-leak /
/// 0-unsettled-handle invariants, and destroy `runtime`.
///
/// # Safety
/// - `runtime` must be a live, uniquely owned pointer returned by [`mandrill_runtime_create`].
/// - `out_report` may be null or writable for one [`MandrillShutdownReport`].
/// - Calling this consumes `runtime`; it must never be dereferenced again.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_runtime_destroy(
    runtime: *mut MandrillRuntime,
    out_report: *mut MandrillShutdownReport,
) -> i32 {
    catch_ffi(|| {
        if runtime.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        // SAFETY: caller transfers unique ownership of the `Box<MandrillRuntimeInner>`.
        let report = unsafe { Box::from_raw(runtime.cast::<MandrillRuntimeInner>()) }.destroy();
        if !out_report.is_null() {
            // SAFETY: `out_report` checked non-null above.
            unsafe {
                out_report.write(report);
            }
        }
        Ok(report.status)
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}
