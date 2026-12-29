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
    MANDRILL_ABI_VERSION, MANDRILL_EVENT_FLAG_SQL_CURSOR, MANDRILL_EVENT_FLAG_SQL_ROWSET,
    MANDRILL_EVENT_FLAG_SQL_TX, MANDRILL_REGION_EVENT_RING, MANDRILL_REGION_PROCESS,
    MANDRILL_REGION_RAYON, MANDRILL_REGION_TOKIO, MANDRILL_ROUTE_FLAG_TRAVERSE,
    MANDRILL_SQL_FLAG_CREATE_IF_MISSING, MANDRILL_SQL_FLAG_FOREIGN_KEYS, MANDRILL_SQL_FLAG_MVCC,
    MANDRILL_SQL_FLAG_READ_ONLY, MANDRILL_WEB_FLAG_COMPRESSION, MANDRILL_WEB_FLAG_CORS,
    MANDRILL_WEB_FLAG_CSP_NONCE, MANDRILL_WEB_FLAG_ETAG, MANDRILL_WEB_FLAG_HSTS,
    MANDRILL_WEB_FLAG_OUTPUT_CACHE, MandrillAbiInfo, MandrillAdmissionClass,
    MandrillAvailabilityConfig, MandrillAvailabilityProbeSpec, MandrillBorrowedSlice,
    MandrillBudgetConfig, MandrillCmsCapabilityKind, MandrillCmsFormFieldSpec,
    MandrillCmsResourceSpec,
    MandrillCookieSameSite, MandrillDatastarMode, MandrillDemandReport, MandrillDiagnosticOverflow,
    MandrillDiagnosticsSnapshot, MandrillErrorDetail, MandrillEvent, MandrillEventKind,
    MandrillForwardedHeaderKind, MandrillHeaderPair, MandrillHttpClientRequest,
    MandrillHttpRequestHead, MandrillHttpResponseHead, MandrillI18nLimitsConfig,
    MandrillIdentityAuthCtx, MandrillIdentityConfig, MandrillIdentityConfigV2,
    MandrillIdentityGrantKind, MandrillIdentityKeyringStatus, MandrillIdentityUiPage,
    MandrillMaintenanceMode, MandrillMemoryPolicy, MandrillMemoryReportFull, MandrillMemoryStats,
    MandrillMissingMessagePolicy, MandrillMultipartPolicy, MandrillOtelSpanSpec,
    MandrillOutputCacheConfig, MandrillOutputCacheStats, MandrillPipelinePhase,
    MandrillPipelineStageSpec, MandrillProbeRole, MandrillProgramAllocatorUsage,
    MandrillPrometheusHostConfig, MandrillRayonJobKind, MandrillRegionUsage, MandrillRouteSpec,
    MandrillRunFramesUsage, MandrillRuntime, MandrillRuntimePolicyConfig, MandrillServerConfig,
    MandrillShutdownReport, MandrillSignalState, MandrillSlotPoolUsage, MandrillSqlCell,
    MandrillSqlCursorOpenSpec, MandrillSqlDirtyMigrationInfo, MandrillSqlMigrateRequest,
    MandrillSqlMigrationSpec, MandrillSqlMigrationSpecV2, MandrillSqlObservationSnapshot,
    MandrillSqlParam, MandrillSqlParamKind, MandrillSqlPoolOpenConfig, MandrillSqlTxMode,
    MandrillSqlVerificationQuerySpec, MandrillSqlVerificationReport,
    MandrillSqlVerifyCatalogRequest, MandrillSsePolicy, MandrillStatus, MandrillWebPolicyConfig,
    MandrillWebSecurityConfig, MandrillWsOptions,
};
use mandrill_runtime::cms_abi::{
    MANDRILL_CMS_ROUTE_MODE_DEFAULT, MandrillCmsAccessAction, MandrillCmsAccessCheckRequest,
    MandrillCmsAccessDecision, MandrillCmsAccessDecisionKind, MandrillCmsDashboardFilterRequest,
    MandrillCmsMediaPickerQuery, MandrillCmsMediaUploadSpec, MandrillCmsMemoryStats,
    MandrillCmsPlatformConfig, MandrillCmsRouteMode, MandrillCmsRouteResolveRequest,
};
use mandrill_runtime::html_abi::{
    MANDRILL_HTML_UI_SDK_COMPONENT_COUNT, MandrillDatastarPatchOptions, MandrillHtmlRuntimeConfig,
    MandrillHtmlRuntimeStats, MandrillHtmlSlotFaultKind, MandrillHtmlSuspenseConfig,
    MandrillHtmlSuspenseSlotV2, MandrillShadowRootMode,
};
use mandrill_runtime::engines_a_abi::{
    MandrillEnginesAStats, MandrillPersistKvConfig, MandrillQueueSettleAction,
    MandrillRateLimitSignal, MandrillStmConfig, MandrillStmReadEntry, MandrillStmWriteEntry,
    MandrillWorkflowRunStatus,
};
use mandrill_runtime::engines_b_abi::{
    MandrillEnginesBStats, MandrillHydrationPolicy, MandrillRpcEnvelopeKind,
    MandrillRpcEnvelopeMeta, MandrillServiceJobMode,
};
use mandrill_runtime::{
    mandrill_cluster_create, mandrill_cluster_destroy, mandrill_cluster_dispatch,
    mandrill_cluster_lease_acquire, mandrill_cluster_lease_check, mandrill_engines_a_stats,
    mandrill_engines_b_stats, mandrill_eventlog_append, mandrill_eventlog_compact,
    mandrill_eventlog_create, mandrill_eventlog_destroy, mandrill_eventlog_projection_advance,
    mandrill_eventlog_read_from, mandrill_persist_kv_cas, mandrill_persist_kv_cleanup_expired,
    mandrill_persist_kv_create, mandrill_persist_kv_destroy, mandrill_persist_kv_get,
    mandrill_persist_kv_put, mandrill_persist_kv_remove, mandrill_persist_queue_claim,
    mandrill_persist_queue_create, mandrill_persist_queue_destroy, mandrill_persist_queue_offer,
    mandrill_persist_queue_settle, mandrill_ratelimit_check, mandrill_ratelimit_create,
    mandrill_ratelimit_destroy, mandrill_ratelimit_feedback, mandrill_reactivity_atom_get,
    mandrill_reactivity_atom_set, mandrill_reactivity_create, mandrill_reactivity_destroy,
    mandrill_reactivity_hydrate, mandrill_reactivity_invalidate, mandrill_resolver_batch_dedup,
    mandrill_rpc_call_inprocess, mandrill_rpc_create, mandrill_rpc_decode_envelope,
    mandrill_rpc_destroy, mandrill_rpc_encode_envelope, mandrill_rpc_stream_cancel,
    mandrill_schedule_eval, mandrill_service_job_exec, mandrill_stm_create, mandrill_stm_destroy,
    mandrill_stm_queue_offer, mandrill_stm_queue_take, mandrill_stm_ref_create,
    mandrill_stm_ref_get, mandrill_stm_tx_commit, mandrill_workflow_engine_create,
    mandrill_workflow_engine_destroy, mandrill_workflow_run,
};
use mandrill_runtime::{
    mandrill_cms_access_check_resource, mandrill_cms_authoring_translate_key,
    mandrill_cms_complete_capability_call, mandrill_cms_configure_resource_model,
    mandrill_cms_dashboard_filter_resources, mandrill_cms_dashboard_summary,
    mandrill_cms_execute_command_checked, mandrill_cms_filtered_list_seo,
    mandrill_cms_form_evaluate,
    mandrill_cms_media_picker_query, mandrill_cms_media_promote_hero,
    mandrill_cms_media_validate_upload, mandrill_cms_memory_stats, mandrill_cms_mutate_relations,
    mandrill_cms_normalize_duration, mandrill_cms_platform_configure,
    mandrill_cms_register_resource,
    mandrill_cms_render_list_page_with_data, mandrill_cms_render_shortcodes_prepared,
    mandrill_cms_request_list_page, mandrill_cms_route_set_resolve, mandrill_cms_set_page_override,
    mandrill_cms_set_resource_form_schema, mandrill_cms_set_translations,
    mandrill_cms_temporal_status, mandrill_cms_validate_action_multi,
    mandrill_cms_validate_relations_v2, mandrill_effect_atomic_ref_create,
    mandrill_effect_atomic_ref_destroy, mandrill_effect_atomic_ref_get,
    mandrill_effect_atomic_ref_set, mandrill_effect_atomic_ref_swap, mandrill_effect_cache_clear,
    mandrill_effect_cache_configure_ex, mandrill_effect_cache_contains, mandrill_effect_cache_get,
    mandrill_effect_cache_get_observed, mandrill_effect_cache_get_or_compute_begin,
    mandrill_effect_cache_get_or_compute_complete, mandrill_effect_cache_invalidate,
    mandrill_effect_cache_put, mandrill_effect_cache_refresh, mandrill_effect_cache_stats,
    mandrill_effect_cache_try_get, mandrill_effect_callback_pubsub_create,
    mandrill_effect_callback_pubsub_destroy, mandrill_effect_callback_pubsub_subscribe,
    mandrill_effect_callback_pubsub_try_publish, mandrill_effect_config_env_get,
    mandrill_effect_config_store_create, mandrill_effect_config_store_destroy,
    mandrill_effect_config_store_get, mandrill_effect_config_store_remove,
    mandrill_effect_config_store_set_json, mandrill_effect_console_write, mandrill_effect_cron_due,
    mandrill_effect_cron_eval_dst_window, mandrill_effect_cron_next_utc,
    mandrill_effect_cron_occurrences_between, mandrill_effect_decimal_validate,
    mandrill_effect_deferred_create, mandrill_effect_deferred_destroy,
    mandrill_effect_deferred_publish, mandrill_effect_deferred_try_take,
    mandrill_effect_deferred_wait, mandrill_effect_dep_cache_clear,
    mandrill_effect_dep_cache_create, mandrill_effect_dep_cache_destroy,
    mandrill_effect_dep_cache_get, mandrill_effect_dep_cache_invalidate_dep,
    mandrill_effect_dep_cache_invalidate_key, mandrill_effect_dep_cache_set,
    mandrill_effect_diagnostics_discarded, mandrill_effect_diagnostics_drain,
    mandrill_effect_diagnostics_record, mandrill_effect_exact_number_compare,
    mandrill_effect_exact_number_multiple_of, mandrill_effect_frame_decode,
    mandrill_effect_frame_encode, mandrill_effect_gate_close, mandrill_effect_gate_create,
    mandrill_effect_gate_destroy, mandrill_effect_gate_enter, mandrill_effect_http_client_release,
    mandrill_effect_http_client_submit, mandrill_effect_http_client_take_response,
    mandrill_effect_http_transport_complete_loopback,
    mandrill_effect_http_transport_pending_inspect, mandrill_effect_http_transport_settle_pending,
    mandrill_effect_json_parse, mandrill_effect_json_parse_ex, mandrill_effect_json_writer_begin,
    mandrill_effect_json_writer_begin_array, mandrill_effect_json_writer_begin_object,
    mandrill_effect_json_writer_begin_with_depth, mandrill_effect_json_writer_end_array,
    mandrill_effect_json_writer_end_object, mandrill_effect_json_writer_field_bool,
    mandrill_effect_json_writer_field_i64, mandrill_effect_json_writer_field_str,
    mandrill_effect_json_writer_field_u64, mandrill_effect_json_writer_finish,
    mandrill_effect_json_writer_key, mandrill_effect_json_writer_release,
    mandrill_effect_json_writer_value_i64, mandrill_effect_json_writer_value_null,
    mandrill_effect_json_writer_value_number_token, mandrill_effect_json_writer_value_str,
    mandrill_effect_json_writer_value_u64, mandrill_effect_latch_create,
    mandrill_effect_latch_destroy, mandrill_effect_latch_open, mandrill_effect_latch_reset,
    mandrill_effect_latch_wait, mandrill_effect_metric_record_labeled,
    mandrill_effect_metric_recorder_create, mandrill_effect_metric_recorder_destroy,
    mandrill_effect_metric_series_count, mandrill_effect_metric_snapshot_json,
    mandrill_effect_ndjson_decode, mandrill_effect_part_sem_close, mandrill_effect_part_sem_create,
    mandrill_effect_part_sem_destroy, mandrill_effect_part_sem_prune_idle,
    mandrill_effect_part_sem_try_acquire, mandrill_effect_pattern_matches,
    mandrill_effect_pool_acquire, mandrill_effect_pool_create, mandrill_effect_pool_destroy,
    mandrill_effect_pool_lease_discard, mandrill_effect_pool_lease_release,
    mandrill_effect_pool_shutdown, mandrill_effect_primary_key_encode,
    mandrill_effect_primary_key_validate, mandrill_effect_pubsub_create,
    mandrill_effect_pubsub_destroy, mandrill_effect_pubsub_publish,
    mandrill_effect_pubsub_shutdown, mandrill_effect_pubsub_sub_close,
    mandrill_effect_pubsub_sub_take, mandrill_effect_pubsub_subscribe,
    mandrill_effect_pubsub_subscribe_current, mandrill_effect_queue_create,
    mandrill_effect_queue_destroy, mandrill_effect_queue_offer, mandrill_effect_queue_rearm,
    mandrill_effect_queue_shutdown, mandrill_effect_queue_size, mandrill_effect_queue_take,
    mandrill_effect_random_bytes, mandrill_effect_random_range, mandrill_effect_random_u64,
    mandrill_effect_schema_binary_decode, mandrill_effect_schema_binary_encode,
    mandrill_effect_schema_binary_roundtrip, mandrill_effect_schema_export_json_schema,
    mandrill_effect_semaphore_acquire, mandrill_effect_semaphore_add_permits,
    mandrill_effect_semaphore_available, mandrill_effect_semaphore_close,
    mandrill_effect_semaphore_create, mandrill_effect_semaphore_destroy,
    mandrill_effect_semaphore_permit_release, mandrill_effect_semaphore_try_acquire,
    mandrill_effect_stream_rechunk_and_fold, mandrill_effect_sub_ref_create,
    mandrill_effect_sub_ref_destroy, mandrill_effect_sub_ref_read, mandrill_effect_sub_ref_set,
    mandrill_effect_sub_ref_subscribe, mandrill_effect_sync_ref_create,
    mandrill_effect_sync_ref_destroy, mandrill_effect_sync_ref_read,
    mandrill_effect_sync_ref_update, mandrill_effect_watch_borrow, mandrill_effect_watch_changed,
    mandrill_effect_watch_create, mandrill_effect_watch_destroy, mandrill_effect_watch_publish,
    mandrill_effect_weak_cache_create, mandrill_effect_weak_cache_destroy,
    mandrill_effect_weak_cache_invalidate, mandrill_effect_weak_cache_put_or_get,
    mandrill_effect_ws_client_close, mandrill_effect_ws_client_connect,
    mandrill_effect_ws_client_peer_push, mandrill_effect_ws_client_recv,
    mandrill_effect_ws_client_release, mandrill_effect_ws_client_send,
    mandrill_effect_ws_client_subprotocol, mandrill_event_release_payload,
    mandrill_html_check_safe_url, mandrill_html_datastar_patch_elements,
    mandrill_html_datastar_patch_elements_v2, mandrill_html_datastar_patch_signals,
    mandrill_html_datastar_patch_signals_v2, mandrill_html_datastar_remove_elements,
    mandrill_html_http_suspense_abort, mandrill_html_http_suspense_begin_v2,
    mandrill_html_http_suspense_resolve_slot_v2, mandrill_html_is_url_attr,
    mandrill_html_progressive_abort, mandrill_html_progressive_begin,
    mandrill_html_progressive_emit_outlet, mandrill_html_progressive_finish,
    mandrill_html_runtime_configure, mandrill_html_runtime_stats, mandrill_html_sink_attr,
    mandrill_html_sink_close_tag, mandrill_html_sink_create, mandrill_html_sink_finish,
    mandrill_html_sink_open_tag, mandrill_html_sink_release, mandrill_html_sink_stream_outlet,
    mandrill_html_sink_text,
    mandrill_html_sink_url_attr, mandrill_html_sink_write_comment,
    mandrill_html_sink_write_ld_json, mandrill_html_sink_write_localized,
    mandrill_html_sink_write_raw_text, mandrill_html_sink_write_shadow_root,
    mandrill_html_sink_write_ui_sdk_csp_meta, mandrill_html_suspense_abort,
    mandrill_html_suspense_begin, mandrill_html_suspense_begin_v2, mandrill_html_suspense_finish,
    mandrill_html_suspense_submit_slot, mandrill_html_suspense_submit_slot_v2,
    mandrill_html_ui_sdk_component_count, mandrill_html_ui_sdk_component_name, mandrill_http_request_head, mandrill_http_request_header,
    mandrill_http_request_route_param, mandrill_http_request_snapshot, mandrill_http_respond_bytes,
    mandrill_http_respond_file_path, mandrill_http_respond_with_trailers,
    mandrill_http_stream_begin, mandrill_http_stream_finish_with_trailers,
    mandrill_http_stream_push_chunk,
    mandrill_identity_accounts_page_scoped, mandrill_identity_add_role_claim,
    mandrill_identity_add_user_claim, mandrill_identity_assign_user_role,
    mandrill_identity_auth_outcome_cookie, mandrill_identity_auth_outcome_pending_2fa,
    mandrill_identity_auth_outcome_release, mandrill_identity_authenticate_cookie,
    mandrill_identity_bearer_issue, mandrill_identity_bearer_logout,
    mandrill_identity_bearer_refresh, mandrill_identity_change_password,
    mandrill_identity_check_permission, mandrill_identity_confirm_email,
    mandrill_identity_create_role, mandrill_identity_delete_role,
    mandrill_identity_external_login, mandrill_identity_generate_email_token,
    mandrill_identity_grant_role_claim, mandrill_identity_init,
    mandrill_identity_init_with_config, mandrill_identity_init_with_config_v2,
    mandrill_identity_keyring_protect, mandrill_identity_keyring_revoke,
    mandrill_identity_keyring_rotate, mandrill_identity_keyring_status,
    mandrill_identity_keyring_unprotect, mandrill_identity_list_roles,
    mandrill_identity_list_users, mandrill_identity_login, mandrill_identity_login_async,
    mandrill_identity_logout, mandrill_identity_mfa_consume_recovery_code,
    mandrill_identity_mfa_enable_totp, mandrill_identity_mfa_verify_totp,
    mandrill_identity_mint_csrf, mandrill_identity_passkey_login,
    mandrill_identity_passkey_login_options, mandrill_identity_personal_data_job,
    mandrill_identity_remove_role_claim, mandrill_identity_remove_user_claim,
    mandrill_identity_rename_role, mandrill_identity_render_ui_page,
    mandrill_identity_revoke_role_claim, mandrill_identity_roles_page_scoped,
    mandrill_identity_session_flash_peek, mandrill_identity_session_flash_pop,
    mandrill_identity_session_flash_push, mandrill_identity_signup, mandrill_identity_verify_csrf,
    mandrill_identity_verify_password, mandrill_memory_buffer_alloc, mandrill_memory_buffer_read,
    mandrill_memory_buffer_release, mandrill_memory_buffer_share,
    mandrill_memory_buffer_share_clone, mandrill_memory_buffer_write,
    mandrill_memory_frame_pool_close, mandrill_memory_frame_pool_create,
    mandrill_memory_frame_pool_destroy, mandrill_memory_frame_pool_reserve,
    mandrill_memory_frame_pool_usage, mandrill_memory_frame_read, mandrill_memory_frame_release,
    mandrill_memory_frame_write, mandrill_memory_native_alloc_read,
    mandrill_memory_native_alloc_release, mandrill_memory_native_alloc_write,
    mandrill_memory_native_domain_alloc, mandrill_memory_native_domain_close,
    mandrill_memory_native_domain_create, mandrill_memory_native_domain_destroy,
    mandrill_memory_scope_close, mandrill_memory_scope_create, mandrill_memory_scope_destroy,
    mandrill_memory_scope_report, mandrill_memory_scope_seal, mandrill_memory_scope_usage,
    mandrill_memory_slot_pool_checkout, mandrill_memory_slot_pool_close,
    mandrill_memory_slot_pool_create, mandrill_memory_slot_pool_destroy,
    mandrill_memory_slot_pool_usage, mandrill_memory_text_alloc, mandrill_memory_text_push,
    mandrill_memory_text_read, mandrill_memory_text_release,
    mandrill_op_cancel, mandrill_otel_configure_runtime, mandrill_otel_configure_tracing,
    mandrill_otel_export_snapshot, mandrill_otel_filter_allows, mandrill_otel_log_emit,
    mandrill_otel_log_structured, mandrill_otel_read_recent_logs, mandrill_otel_read_recent_spans,
    mandrill_otel_record_metric_labeled, mandrill_otel_shutdown_providers,
    mandrill_otel_span_add_event, mandrill_otel_span_add_link, mandrill_otel_span_end,
    mandrill_otel_span_set_attr, mandrill_otel_span_set_attr_typed, mandrill_otel_span_set_status,
    mandrill_otel_span_start, mandrill_otel_span_start_child, mandrill_otel_span_traceparent,
    mandrill_otel_submit_flush, mandrill_otel_validate_traceparent, mandrill_rayon_active,
    mandrill_rayon_prepared_run,
    mandrill_rayon_submit_compress_batch, mandrill_rayon_submit_hash_batch,
    mandrill_rayon_submit_job, mandrill_rayon_submit_zstd_compress_ex,
    mandrill_rayon_submit_zstd_decompress_ex, mandrill_rayon_worker_count,
    mandrill_runtime_abi_info, mandrill_runtime_compute_demand,
    mandrill_runtime_compute_demand_with_policy, mandrill_runtime_create,
    mandrill_runtime_create_with_policy, mandrill_runtime_destroy, mandrill_runtime_inflight_ops,
    mandrill_runtime_last_error, mandrill_runtime_memory_report,
    mandrill_runtime_memory_report_full, mandrill_runtime_process_stats,
    mandrill_runtime_program_allocator_usage, mandrill_runtime_region_usage,
    mandrill_runtime_request_shutdown, mandrill_runtime_run_frames_usage,
    mandrill_runtime_submit_ping, mandrill_runtime_wait_batch, mandrill_server_accept_matches,
    mandrill_server_check_same_origin, mandrill_server_configure,
    mandrill_server_configure_multipart_policy, mandrill_server_configure_sse_policy,
    mandrill_server_configure_ws_options, mandrill_server_cookie_get,
    mandrill_server_current_config, mandrill_server_drain_on_exit_log,
    mandrill_server_encode_sse_record, mandrill_server_encode_url_part,
    mandrill_server_evaluate_validators, mandrill_server_extract_sse_cursor,
    mandrill_server_form_param, mandrill_server_format_deletion_cookie,
    mandrill_server_format_http_problem, mandrill_server_format_url,
    mandrill_server_format_validation_problem, mandrill_server_inject_synthetic_request,
    mandrill_server_join_encoded_path, mandrill_server_negotiate_accept,
    mandrill_server_negotiate_representation, mandrill_server_on_exit_count,
    mandrill_server_parse_multipart, mandrill_server_parse_set_cookie_pair,
    mandrill_server_parse_traversal_segments, mandrill_server_query_param,
    mandrill_server_read_synthetic_response, mandrill_server_read_synthetic_response_packed,
    mandrill_server_register_pipeline_stage, mandrill_server_register_route,
    mandrill_server_register_route_validators, mandrill_server_resolve_authority,
    mandrill_server_resolve_byte_range, mandrill_server_reverse_route,
    mandrill_server_reverse_route_full, mandrill_server_start_listener,
    mandrill_server_validate_set_cookie, mandrill_server_validate_status, mandrill_sql_cursor_close,
    mandrill_sql_cursor_next_async, mandrill_sql_cursor_open_async, mandrill_sql_migrate_down,
    mandrill_sql_migrate_down_v2_async, mandrill_sql_migrate_plan_v2_async,
    mandrill_sql_migrate_recover_v2_async, mandrill_sql_migrate_up,
    mandrill_sql_migrate_up_v2_async, mandrill_sql_pool_close, mandrill_sql_pool_open,
    mandrill_sql_pool_open_with_config, mandrill_sql_pool_query_async, mandrill_sql_rowset_cell,
    mandrill_sql_rowset_dims, mandrill_sql_rowset_release, mandrill_sql_take_migration_plan_detail,
    mandrill_sql_telemetry_snapshot, mandrill_sql_tx_begin, mandrill_sql_tx_begin_async,
    mandrill_sql_tx_commit, mandrill_sql_tx_exec, mandrill_sql_tx_query,
    mandrill_sql_tx_rollback, mandrill_sql_verify_catalog, mandrill_tokio_blocking_active,
    mandrill_tokio_clock_utc_ms,
    mandrill_tokio_deadline_after_ns, mandrill_tokio_deadline_has_elapsed,
    mandrill_tokio_deadline_release, mandrill_tokio_submit_blocking_file_metadata,
    mandrill_tokio_submit_blocking_file_read, mandrill_tokio_submit_blocking_file_write_atomic,
    mandrill_tokio_submit_sleep_until, mandrill_tokio_submit_timer,
    mandrill_tokio_submit_timer_ns, mandrill_tokio_tasks_active,
    mandrill_tokio_test_clock_advance_ns, mandrill_tokio_test_clock_create,
    mandrill_tokio_test_clock_destroy, mandrill_tokio_test_clock_now_ns,
    mandrill_tokio_test_clock_pending, mandrill_tokio_test_clock_submit_sleep_ns,
    mandrill_tokio_test_wall_clock_advance_ms, mandrill_tokio_test_wall_clock_clear,
    mandrill_tokio_test_wall_clock_set_ms, mandrill_web_availability_configure,
    mandrill_web_availability_report, mandrill_web_cache_invalidate_dependency,
    mandrill_web_canonicalize_locale, mandrill_web_check_cors_origin,
    mandrill_web_check_cors_preflight, mandrill_web_compute_etag, mandrill_web_configure,
    mandrill_web_configure_policy, mandrill_web_culture_primary_subtag,
    mandrill_web_diagnostics_snapshot, mandrill_web_generate_csp_header,
    mandrill_web_i18n_configure_limits, mandrill_web_i18n_load_dir, mandrill_web_i18n_pin_request,
    mandrill_web_i18n_publish, mandrill_web_i18n_register, mandrill_web_i18n_reload,
    mandrill_web_i18n_stage, mandrill_web_i18n_translate, mandrill_web_i18n_translate_args,
    mandrill_web_i18n_write_html_sink_args, mandrill_web_if_none_match,
    mandrill_web_maintenance_check, mandrill_web_maintenance_get_mode,
    mandrill_web_maintenance_init, mandrill_web_maintenance_set_mode,
    mandrill_web_negotiate_locale, mandrill_web_output_cache_configure,
    mandrill_web_output_cache_stats, mandrill_web_prometheus_inc_counter,
    mandrill_web_prometheus_inc_counter_labeled, mandrill_web_prometheus_observe_histogram,
    mandrill_web_prometheus_scrape, mandrill_web_prometheus_set_gauge,
    mandrill_web_prometheus_start_loopback, mandrill_web_prometheus_stop_loopback,
    mandrill_web_read_static_file_full, mandrill_web_resolve_forwarding, mandrill_ws_close,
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
    cfg.event_ring_bytes = demand.min_event_ring_bytes + 24 * 1024 * 1024;
    cfg.tokio_bytes = demand.min_tokio_bytes + 2 * 1024 * 1024;
    cfg.rayon_bytes = demand.min_rayon_bytes + 1024 * 1024;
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
    assert!(
        close_payload.is_empty()
            || (close_payload.get(..2) == Some(&1000_u16.to_be_bytes()[..])
                && close_payload.get(2..) == Some(b"bye".as_slice()))
    );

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

// ===========================================================================
// Formal Domain 16 (Phase R9): Policy, Regional Memory Scopes/Pools,
// NativeTasks, Bidirectional Cancellation, Tokio Clocks/Deadlines/IO, Rayon
// ===========================================================================

fn verify_d16_policy_validation() -> Result<(), String> {
    let cfg = full_budget_config()?;
    let mut demand = MandrillDemandReport::default();
    let bad_policies = [
        MandrillRuntimePolicyConfig {
            custom_alignment: 100,
            ..MandrillRuntimePolicyConfig::defaults()
        },
        MandrillRuntimePolicyConfig {
            custom_alignment: 16,
            ..MandrillRuntimePolicyConfig::defaults()
        },
        MandrillRuntimePolicyConfig {
            provider_drain_observers: 0,
            ..MandrillRuntimePolicyConfig::defaults()
        },
        MandrillRuntimePolicyConfig {
            memory_policy: 99,
            ..MandrillRuntimePolicyConfig::defaults()
        },
        MandrillRuntimePolicyConfig {
            diagnostic_overflow: 7,
            ..MandrillRuntimePolicyConfig::defaults()
        },
        MandrillRuntimePolicyConfig {
            tokio_worker_stack_bytes: 1024,
            ..MandrillRuntimePolicyConfig::defaults()
        },
        MandrillRuntimePolicyConfig {
            rayon_stack_bytes: 4096,
            ..MandrillRuntimePolicyConfig::defaults()
        },
    ];
    for pol in &bad_policies {
        // SAFETY: valid stack pointers for fail-closed policy validation.
        let rc = unsafe {
            mandrill_runtime_compute_demand_with_policy(
                &raw const cfg,
                core::ptr::from_ref(pol),
                &raw mut demand,
            )
        };
        assert_eq!(rc, MandrillStatus::InvalidConfig.as_i32());
    }
    Ok(())
}

fn create_d16_runtime() -> Result<*mut MandrillRuntime, String> {
    let mut cfg = MandrillBudgetConfig {
        process_bytes: TEST_PROCESS_BYTES,
        event_ring_capacity: 32,
        event_ring_producers: 8,
        event_ring_takers: 2,
        panic_message_bytes: 128,
        event_ring_bytes: 0,
        tokio_workers: 2,
        tokio_task_admission: 32,
        tokio_blocking_admission: 8,
        tokio_timers: 2,
        tokio_bytes: 0,
        rayon_workers: 2,
        rayon_admission: 16,
        rayon_bytes: 0,
        server_bytes: 0,
        html_bytes: 0,
        cms_bytes: 0,
        sql_bytes: 0,
        identity_bytes: 0,
        web_bytes: 0,
        otel_bytes: 0,
        tracing_bytes: 0,
        error_detail_bytes: 256,
        diagnostic_capacity: 2,
    };
    let prefix = "mnd-d16";
    let pol = MandrillRuntimePolicyConfig {
        custom_alignment: 256,
        diagnostic_overflow: MandrillDiagnosticOverflow::DiscardNewest as u32,
        install_os_signal_cancel: 1,
        rayon_thread_name_prefix: bs_str(prefix),
        ..MandrillRuntimePolicyConfig::defaults()
    };
    let mut demand = MandrillDemandReport::default();
    // SAFETY: valid stack pointers.
    check_ok(
        unsafe {
            mandrill_runtime_compute_demand_with_policy(
                &raw const cfg,
                &raw const pol,
                &raw mut demand,
            )
        },
        "d16 compute_demand_with_policy",
    )?;
    assert!(demand.required_alignment >= 256);
    cfg.event_ring_bytes = demand.min_event_ring_bytes + 4 * 1024 * 1024;
    cfg.tokio_bytes = demand.min_tokio_bytes + 2 * 1024 * 1024;
    cfg.rayon_bytes = demand.min_rayon_bytes + 1024 * 1024;

    let mut rt: *mut MandrillRuntime = core::ptr::null_mut();
    // SAFETY: valid stack pointers.
    check_ok(
        unsafe { mandrill_runtime_create_with_policy(&raw const cfg, &raw const pol, &raw mut rt) },
        "d16 create_with_policy",
    )?;
    Ok(rt)
}

fn verify_d16_telemetry(rt: *mut MandrillRuntime) -> Result<(), String> {
    let mut full = MandrillMemoryReportFull::default();
    // SAFETY: live runtime and writable report struct.
    check_ok(
        unsafe { mandrill_runtime_memory_report_full(rt, &raw mut full) },
        "d16 memory_report_full",
    )?;
    assert!(full.committed > 0 && full.alignment >= 256);

    for region_idx in [
        MANDRILL_REGION_EVENT_RING,
        MANDRILL_REGION_TOKIO,
        MANDRILL_REGION_RAYON,
        MANDRILL_REGION_PROCESS,
    ] {
        let mut usage = MandrillRegionUsage::default();
        // SAFETY: live runtime and writable usage struct.
        check_ok(
            unsafe { mandrill_runtime_region_usage(rt, region_idx, &raw mut usage) },
            "d16 region_usage",
        )?;
        assert!(usage.committed > 0);
    }

    let mut rf = MandrillRunFramesUsage::default();
    // SAFETY: live runtime and writable usage struct.
    check_ok(
        unsafe { mandrill_runtime_run_frames_usage(rt, &raw mut rf) },
        "d16 run_frames_usage",
    )?;
    assert!(rf.work.capacity > 0 && rf.has_cancellations == 1 && rf.has_child_cancellations == 1);

    let mut pa = MandrillProgramAllocatorUsage::default();
    // SAFETY: live runtime and writable usage struct.
    check_ok(
        unsafe { mandrill_runtime_program_allocator_usage(rt, &raw mut pa) },
        "d16 program_allocator_usage",
    )?;
    assert!(pa.process_reserved > 0);
    Ok(())
}

fn verify_d16_diagnostics_and_console(rt: *mut MandrillRuntime) -> Result<(), String> {
    for msg in ["diag-first", "diag-second", "diag-third-dropped"] {
        // SAFETY: live runtime and valid UTF-8 message slice.
        check_ok(
            unsafe { mandrill_effect_diagnostics_record(rt, msg.as_ptr(), msg.len()) },
            "d16 diagnostics_record",
        )?;
    }
    let mut discarded: u64 = 0;
    // SAFETY: live runtime.
    check_ok(
        unsafe { mandrill_effect_diagnostics_discarded(rt, &raw mut discarded) },
        "d16 diagnostics_discarded",
    )?;
    assert_eq!(discarded, 1);

    let mut needed: usize = 0;
    // SAFETY: two-phase size probe must preserve buffered diagnostics.
    assert_eq!(
        unsafe { mandrill_effect_diagnostics_drain(rt, core::ptr::null_mut(), 0, &raw mut needed) },
        MandrillStatus::MemoryUnderbudget.as_i32()
    );
    let mut drain_buf = vec![0_u8; needed];
    let mut actual: usize = 0;
    // SAFETY: live runtime and properly sized buffer.
    check_ok(
        unsafe {
            mandrill_effect_diagnostics_drain(
                rt,
                drain_buf.as_mut_ptr(),
                drain_buf.len(),
                &raw mut actual,
            )
        },
        "d16 diagnostics_drain",
    )?;
    let drained = slice_utf8(&drain_buf, actual)?;
    assert!(drained.contains("diag-first") && drained.contains("diag-second"));
    assert!(!drained.contains("diag-third-dropped"));

    let ok_msg = "d16-console-ok";
    // SAFETY: bounded message fits PreparedConsole (256 B).
    check_ok(
        unsafe { mandrill_effect_console_write(rt, 0, ok_msg.as_ptr(), ok_msg.len()) },
        "d16 console_write ok",
    )?;
    let oversized = "x".repeat(512);
    // SAFETY: exceeds error_detail_bytes=256 so PreparedConsole rejects fail-closed.
    assert_eq!(
        unsafe { mandrill_effect_console_write(rt, 1, oversized.as_ptr(), oversized.len()) },
        MandrillStatus::MemoryUnderbudget.as_i32()
    );
    Ok(())
}

fn verify_d16_post_seal_buffer_and_text(
    rt: *mut MandrillRuntime,
    scope_id: u64,
    buf_id: u64,
    txt_id: u64,
) -> Result<(), String> {
    let mut denied_buf: u64 = 0;
    // SAFETY: post-seal allocate under PreparedReuse is refused.
    assert_eq!(
        unsafe { mandrill_memory_buffer_alloc(rt, scope_id, 32, &raw mut denied_buf) },
        MandrillStatus::Closed.as_i32()
    );

    let sample = b"hello-regional";
    // SAFETY: live pre-seal buffer remains writable/readable/releasable after seal.
    check_ok(
        unsafe { mandrill_memory_buffer_write(rt, buf_id, sample.as_ptr(), sample.len()) },
        "d16 buffer_write",
    )?;
    let mut out = [0_u8; 64];
    let mut out_len: usize = 0;
    // SAFETY: live buffer handle.
    check_ok(
        unsafe { mandrill_memory_buffer_read(rt, buf_id, out.as_mut_ptr(), out.len(), &raw mut out_len) },
        "d16 buffer_read",
    )?;
    assert_eq!(out.get(..out_len), Some(sample.as_slice()));
    // SAFETY: release buffer post-seal succeeds.
    check_ok(unsafe { mandrill_memory_buffer_release(rt, buf_id) }, "d16 buffer_release")?;

    let txt = "hello-utf8";
    // SAFETY: live text handle.
    check_ok(
        unsafe { mandrill_memory_text_push(rt, txt_id, txt.as_ptr(), txt.len()) },
        "d16 text_push",
    )?;
    // SAFETY: live text handle.
    check_ok(
        unsafe { mandrill_memory_text_read(rt, txt_id, out.as_mut_ptr(), out.len(), &raw mut out_len) },
        "d16 text_read",
    )?;
    assert_eq!(slice_utf8(&out, out_len)?, txt);
    // SAFETY: release text handle.
    check_ok(unsafe { mandrill_memory_text_release(rt, txt_id) }, "d16 text_release")
}

fn verify_d16_memory_scopes_and_pools(rt: *mut MandrillRuntime) -> Result<(), String> {
    let mut scope_id: u64 = 0;
    // SAFETY: create PreparedReuse scope with 256 KiB and 128-byte alignment.
    check_ok(
        unsafe {
            mandrill_memory_scope_create(
                rt,
                256 * 1024,
                MandrillMemoryPolicy::PreparedReuse as u32,
                128,
                &raw mut scope_id,
            )
        },
        "d16 scope_create",
    )?;
    let mut rep = MandrillMemoryReportFull::default();
    // SAFETY: live scope.
    check_ok(
        unsafe { mandrill_memory_scope_report(rt, scope_id, &raw mut rep) },
        "d16 scope_report",
    )?;
    assert_eq!(rep.alignment, 128);

    let (mut buf_id, mut txt_id, mut pool_id, mut fpool_id, mut dom_id) = (0, 0, 0, 0, 0);
    // SAFETY: allocate pre-seal resources inside PreparedReuse scope.
    check_ok(
        unsafe { mandrill_memory_buffer_alloc(rt, scope_id, 64, &raw mut buf_id) },
        "d16 buffer_alloc pre-seal",
    )?;
    // SAFETY: allocate Text pre-seal.
    check_ok(
        unsafe { mandrill_memory_text_alloc(rt, scope_id, 32, &raw mut txt_id) },
        "d16 text_alloc pre-seal",
    )?;
    // SAFETY: prepare SlotPool<Buffer>, FramePool, NativeAllocationDomain pre-seal.
    check_ok(
        unsafe { mandrill_memory_slot_pool_create(rt, scope_id, 1, 64, &raw mut pool_id) },
        "d16 slot_pool_create",
    )?;
    // SAFETY: live unsealed scope.
    check_ok(
        unsafe { mandrill_memory_frame_pool_create(rt, scope_id, 1, 64, 8, &raw mut fpool_id) },
        "d16 frame_pool_create",
    )?;
    // SAFETY: live unsealed scope.
    check_ok(
        unsafe { mandrill_memory_native_domain_create(rt, scope_id, 64, 8, 1, &raw mut dom_id) },
        "d16 native_domain_create",
    )?;
    // SAFETY: seal scope -> post-seal direct allocation must fail with Closed (PreparedOnly).
    check_ok(unsafe { mandrill_memory_scope_seal(rt, scope_id) }, "d16 scope_seal")?;

    verify_d16_post_seal_buffer_and_text(rt, scope_id, buf_id, txt_id)?;
    verify_d16_slot_pool(rt, pool_id)?;
    verify_d16_frame_pool(rt, fpool_id)?;
    verify_d16_native_domain(rt, dom_id)?;

    let mut u = MandrillRegionUsage::default();
    // SAFETY: live scope.
    check_ok(
        unsafe { mandrill_memory_scope_usage(rt, scope_id, 0, &raw mut u) },
        "d16 scope_usage",
    )?;
    // SAFETY: close and destroy scope cleanly.
    check_ok(unsafe { mandrill_memory_scope_close(rt, scope_id) }, "d16 scope_close")?;
    // SAFETY: destroy scope.
    check_ok(unsafe { mandrill_memory_scope_destroy(rt, scope_id) }, "d16 scope_destroy")
}

fn verify_d16_slot_pool(rt: *mut MandrillRuntime, pool_id: u64) -> Result<(), String> {
    let (mut lease_id, mut extra_id, mut shared_id, mut clone_id) = (0, 0, 0, 0);
    // SAFETY: checkout sole slot, verify exhaustion, share + clone + release.
    check_ok(
        unsafe { mandrill_memory_slot_pool_checkout(rt, pool_id, &raw mut lease_id) },
        "d16 slot_pool_checkout",
    )?;
    // SAFETY: pool exhausted (count=1) returns NoSlot.
    assert_eq!(
        unsafe { mandrill_memory_slot_pool_checkout(rt, pool_id, &raw mut extra_id) },
        MandrillStatus::NoSlot.as_i32()
    );
    let data = b"shared-payload";
    // SAFETY: write through unique lease before sharing.
    check_ok(
        unsafe { mandrill_memory_buffer_write(rt, lease_id, data.as_ptr(), data.len()) },
        "d16 lease write",
    )?;
    // SAFETY: convert lease to SharedBuffer and clone without copy.
    check_ok(
        unsafe { mandrill_memory_buffer_share(rt, lease_id, &raw mut shared_id) },
        "d16 buffer_share",
    )?;
    // SAFETY: clone SharedBuffer.
    check_ok(
        unsafe { mandrill_memory_buffer_share_clone(rt, shared_id, &raw mut clone_id) },
        "d16 buffer_share_clone",
    )?;
    // SAFETY: release both shared handles.
    check_ok(unsafe { mandrill_memory_buffer_release(rt, shared_id) }, "d16 release shared")?;
    // SAFETY: release clone.
    check_ok(unsafe { mandrill_memory_buffer_release(rt, clone_id) }, "d16 release clone")?;
    let mut sp_usage = MandrillSlotPoolUsage::default();
    // SAFETY: inspect usage after release.
    check_ok(
        unsafe { mandrill_memory_slot_pool_usage(rt, pool_id, &raw mut sp_usage) },
        "d16 slot_pool_usage",
    )?;
    assert_eq!(sp_usage.active, 0);
    assert!(sp_usage.refusals >= 1);
    // SAFETY: close and destroy slot pool.
    check_ok(unsafe { mandrill_memory_slot_pool_close(rt, pool_id) }, "d16 slot_pool_close")?;
    // SAFETY: destroy slot pool.
    check_ok(unsafe { mandrill_memory_slot_pool_destroy(rt, pool_id) }, "d16 slot_pool_destroy")
}

fn verify_d16_frame_pool(rt: *mut MandrillRuntime, fpool_id: u64) -> Result<(), String> {
    let data = b"frame-payload";
    let (mut frame_id, mut fp_extra) = (0, 0);
    // SAFETY: reserve pinned frame, write/read, verify NoSlot, release, destroy.
    check_ok(
        unsafe { mandrill_memory_frame_pool_reserve(rt, fpool_id, &raw mut frame_id) },
        "d16 frame_pool_reserve",
    )?;
    // SAFETY: exhausted frame pool returns NoSlot.
    assert_eq!(
        unsafe { mandrill_memory_frame_pool_reserve(rt, fpool_id, &raw mut fp_extra) },
        MandrillStatus::NoSlot.as_i32()
    );
    // SAFETY: write/read/release frame.
    check_ok(
        unsafe { mandrill_memory_frame_write(rt, frame_id, data.as_ptr(), data.len()) },
        "d16 frame_write",
    )?;
    let mut out = [0_u8; 64];
    let mut out_len: usize = 0;
    // SAFETY: read frame.
    check_ok(
        unsafe { mandrill_memory_frame_read(rt, frame_id, out.as_mut_ptr(), out.len(), &raw mut out_len) },
        "d16 frame_read",
    )?;
    assert_eq!(out.get(..out_len), Some(data.as_slice()));
    // SAFETY: release frame.
    check_ok(unsafe { mandrill_memory_frame_release(rt, frame_id) }, "d16 frame_release")?;
    let mut fp_usage = MandrillSlotPoolUsage::default();
    // SAFETY: check frame pool usage.
    check_ok(
        unsafe { mandrill_memory_frame_pool_usage(rt, fpool_id, &raw mut fp_usage) },
        "d16 frame_pool_usage",
    )?;
    assert_eq!(fp_usage.active, 0);
    // SAFETY: close and destroy frame pool.
    check_ok(unsafe { mandrill_memory_frame_pool_close(rt, fpool_id) }, "d16 frame_pool_close")?;
    // SAFETY: destroy frame pool.
    check_ok(unsafe { mandrill_memory_frame_pool_destroy(rt, fpool_id) }, "d16 frame_pool_destroy")
}

fn verify_d16_native_domain(rt: *mut MandrillRuntime, dom_id: u64) -> Result<(), String> {
    let data = b"native-domain";
    let (mut alloc_id, mut alloc_denied) = (0, 0);
    // SAFETY: allocate from NativeAllocationDomain, write, close, read, release.
    check_ok(
        unsafe { mandrill_memory_native_domain_alloc(rt, dom_id, 32, 8, &raw mut alloc_id) },
        "d16 native_domain_alloc",
    )?;
    // SAFETY: write into native allocation.
    check_ok(
        unsafe { mandrill_memory_native_alloc_write(rt, alloc_id, data.as_ptr(), data.len()) },
        "d16 native_alloc_write",
    )?;
    // SAFETY: close domain -> further alloc refused, existing alloc readable & releasable.
    check_ok(unsafe { mandrill_memory_native_domain_close(rt, dom_id) }, "d16 native_domain_close")?;
    // SAFETY: closed domain returns Closed.
    assert_eq!(
        unsafe { mandrill_memory_native_domain_alloc(rt, dom_id, 32, 8, &raw mut alloc_denied) },
        MandrillStatus::Closed.as_i32()
    );
    let mut out = [0_u8; 64];
    let mut out_len: usize = 0;
    // SAFETY: read live native allocation after close.
    check_ok(
        unsafe {
            mandrill_memory_native_alloc_read(rt, alloc_id, out.as_mut_ptr(), out.len(), &raw mut out_len)
        },
        "d16 native_alloc_read",
    )?;
    assert_eq!(out.get(..data.len()), Some(data.as_slice()));
    // SAFETY: release native allocation and destroy domain.
    check_ok(unsafe { mandrill_memory_native_alloc_release(rt, alloc_id) }, "d16 native_alloc_release")?;
    // SAFETY: destroy domain.
    check_ok(unsafe { mandrill_memory_native_domain_destroy(rt, dom_id) }, "d16 native_domain_destroy")
}

fn verify_d16_tokio_clocks_and_deadlines(rt: *mut MandrillRuntime) -> Result<(), String> {
    // SAFETY: submit 2 long timers occupying both PreparedTokioClock slots (tokio_timers == 2).
    check_ok(unsafe { mandrill_tokio_submit_timer(rt, 1620, 30_000) }, "d16 timer 1")?;
    // SAFETY: second timer fills pool.
    check_ok(unsafe { mandrill_tokio_submit_timer(rt, 1621, 30_000) }, "d16 timer 2")?;
    // SAFETY: 3rd timer must fail with NoSlot.
    assert_eq!(
        unsafe { mandrill_tokio_submit_timer(rt, 1622, 10) },
        MandrillStatus::NoSlot.as_i32()
    );
    // SAFETY: cancel both timers mid-flight; timer frames return immediately.
    check_ok(unsafe { mandrill_op_cancel(rt, 1620) }, "d16 cancel timer 1")?;
    // SAFETY: cancel second timer.
    check_ok(unsafe { mandrill_op_cancel(rt, 1621) }, "d16 cancel timer 2")?;
    assert_eq!(wait_one_event(rt)?.status, MandrillStatus::Cancelled.as_i32());
    assert_eq!(wait_one_event(rt)?.status, MandrillStatus::Cancelled.as_i32());

    // SAFETY: fresh timer_ns succeeds immediately after frames returned.
    check_ok(unsafe { mandrill_tokio_submit_timer_ns(rt, 1623, 1_000_000) }, "d16 timer_ns")?;
    let e3 = wait_one_event(rt)?;
    assert_eq!(e3.op_id, 1623);
    assert_eq!(e3.status, MandrillStatus::Ok.as_i32());

    let mut dl_id: u64 = 0;
    // SAFETY: create deadline 2ms in the future.
    check_ok(
        unsafe { mandrill_tokio_deadline_after_ns(rt, 2_000_000, &raw mut dl_id) },
        "d16 deadline_after_ns",
    )?;
    let rt2 = create_full_runtime()?;
    let mut elapsed_foreign: u32 = 0;
    // SAFETY: foreign runtime must reject rt's deadline with InvalidConfig.
    assert_eq!(
        unsafe { mandrill_tokio_deadline_has_elapsed(rt2, dl_id, &raw mut elapsed_foreign) },
        MandrillStatus::InvalidConfig.as_i32()
    );
    // SAFETY: foreign runtime submit_sleep_until must also reject with InvalidConfig.
    assert_eq!(
        unsafe { mandrill_tokio_submit_sleep_until(rt2, 1629, dl_id) },
        MandrillStatus::InvalidConfig.as_i32()
    );
    destroy_expect_zero_leaks(rt2, ALL_ENABLED_PARTITIONS)?;

    // SAFETY: sleep until own deadline succeeds and fires TimerFired(Ok).
    check_ok(unsafe { mandrill_tokio_submit_sleep_until(rt, 1624, dl_id) }, "d16 sleep_until")?;
    let e4 = wait_one_event(rt)?;
    assert_eq!(e4.op_id, 1624);
    assert_eq!(e4.status, MandrillStatus::Ok.as_i32());
    let mut elapsed_own: u32 = 0;
    // SAFETY: deadline has elapsed after sleep_until fired.
    check_ok(
        unsafe { mandrill_tokio_deadline_has_elapsed(rt, dl_id, &raw mut elapsed_own) },
        "d16 deadline_has_elapsed",
    )?;
    assert_eq!(elapsed_own, 1);
    // SAFETY: release deadline.
    check_ok(unsafe { mandrill_tokio_deadline_release(rt, dl_id) }, "d16 deadline_release")
}

fn verify_d16_wall_and_test_clocks(rt: *mut MandrillRuntime) -> Result<(), String> {
    let base_ms: i64 = 1_700_000_000_000;
    // SAFETY: live runtime.
    check_ok(unsafe { mandrill_tokio_test_wall_clock_set_ms(rt, base_ms) }, "d16 wall set")?;
    let (mut utc_ms, mut advanced_ms) = (0_i64, 0_i64);
    // SAFETY: live runtime.
    check_ok(unsafe { mandrill_tokio_clock_utc_ms(rt, &raw mut utc_ms) }, "d16 wall read")?;
    assert_eq!(utc_ms, base_ms);
    // SAFETY: advance TestWallClock by 5000ms.
    check_ok(
        unsafe { mandrill_tokio_test_wall_clock_advance_ms(rt, 5_000, &raw mut advanced_ms) },
        "d16 wall advance",
    )?;
    assert_eq!(advanced_ms, base_ms + 5_000);
    // SAFETY: clear TestWallClock.
    check_ok(unsafe { mandrill_tokio_test_wall_clock_clear(rt) }, "d16 wall clear")?;

    let (mut clk_id, mut now_ns, mut pending) = (0_u64, 0_u64, 0_usize);
    // SAFETY: create PreparedTestClock starting at 100ns.
    check_ok(
        unsafe { mandrill_tokio_test_clock_create(rt, 100, 4, 4, &raw mut clk_id) },
        "d16 test_clock_create",
    )?;
    // SAFETY: submit virtual sleep of 500ns.
    check_ok(
        unsafe { mandrill_tokio_test_clock_submit_sleep_ns(rt, clk_id, 1630, 500) },
        "d16 test_clock_submit_sleep_ns",
    )?;
    // SAFETY: verify pending == 1.
    check_ok(
        unsafe { mandrill_tokio_test_clock_pending(rt, clk_id, &raw mut pending) },
        "d16 test_clock_pending",
    )?;
    assert_eq!(pending, 1);
    // SAFETY: advance virtual clock by 500ns -> fires op 1630 and advances to 600ns.
    check_ok(
        unsafe { mandrill_tokio_test_clock_advance_ns(rt, clk_id, 500, &raw mut now_ns) },
        "d16 test_clock_advance_ns",
    )?;
    assert_eq!(now_ns, 600);
    // SAFETY: read current virtual time.
    check_ok(
        unsafe { mandrill_tokio_test_clock_now_ns(rt, clk_id, &raw mut now_ns) },
        "d16 test_clock_now_ns",
    )?;
    assert_eq!(now_ns, 600);
    let tc_ev = wait_one_event(rt)?;
    assert_eq!(tc_ev.op_id, 1630);
    assert_eq!(tc_ev.status, MandrillStatus::Ok.as_i32());
    // SAFETY: destroy virtual clock.
    check_ok(unsafe { mandrill_tokio_test_clock_destroy(rt, clk_id) }, "d16 test_clock_destroy")
}

fn verify_d16_blocking_io(rt: *mut MandrillRuntime) -> Result<(), String> {
    let (mut t_act, mut b_act) = (0_usize, 0_usize);
    // SAFETY: live runtime.
    check_ok(unsafe { mandrill_tokio_tasks_active(rt, &raw mut t_act) }, "d16 tasks_active")?;
    // SAFETY: live runtime.
    check_ok(unsafe { mandrill_tokio_blocking_active(rt, &raw mut b_act) }, "d16 blocking_active")?;

    let tmp = TempTestDir::create("d16-io")?;
    let file_path = tmp.file_path_string("atomic.txt")?;
    let content = b"atomic-blocking-payload";
    // SAFETY: atomic write via TokioBlocking.
    check_ok(
        unsafe {
            mandrill_tokio_submit_blocking_file_write_atomic(
                rt, 1631, file_path.as_ptr(), file_path.len(), content.as_ptr(), content.len(),
            )
        },
        "d16 write_atomic",
    )?;
    let w_ev = wait_one_event(rt)?;
    assert_eq!(w_ev.op_id, 1631);
    assert_eq!(w_ev.status, MandrillStatus::Ok.as_i32());
    assert_eq!(w_ev.aux_id, u64::try_from(content.len()).unwrap_or(0));

    // SAFETY: metadata query via TokioBlocking.
    check_ok(
        unsafe {
            mandrill_tokio_submit_blocking_file_metadata(
                rt, 1632, file_path.as_ptr(), file_path.len(),
            )
        },
        "d16 file_metadata",
    )?;
    let m_ev = wait_one_event(rt)?;
    assert_eq!(m_ev.op_id, 1632);
    assert_eq!(m_ev.status, MandrillStatus::Ok.as_i32());
    let meta_str = String::from_utf8(copy_event_payload(&m_ev)?)
        .map_err(|e| format!("metadata UTF-8 error: {e}"))?;
    assert!(meta_str.contains("is_file=1"));
    // SAFETY: release metadata payload.
    check_ok(unsafe { mandrill_event_release_payload(rt, m_ev.resource_id) }, "d16 rel meta")?;

    // SAFETY: bounded read via TokioBlocking.
    check_ok(
        unsafe {
            mandrill_tokio_submit_blocking_file_read(
                rt, 1633, file_path.as_ptr(), file_path.len(), 1024,
            )
        },
        "d16 file_read",
    )?;
    let r_ev = wait_one_event(rt)?;
    assert_eq!(r_ev.op_id, 1633);
    assert_eq!(r_ev.status, MandrillStatus::Ok.as_i32());
    assert_eq!(copy_event_payload(&r_ev)?, content);
    // SAFETY: release read payload.
    check_ok(unsafe { mandrill_event_release_payload(rt, r_ev.resource_id) }, "d16 rel read")
}

fn verify_d16_rayon_zstd_ex(rt: *mut MandrillRuntime) -> Result<(), String> {
    let (mut workers, mut active) = (0_usize, 99_usize);
    // SAFETY: live runtime.
    check_ok(unsafe { mandrill_rayon_worker_count(rt, &raw mut workers) }, "d16 rayon workers")?;
    assert_eq!(workers, 2);
    // SAFETY: live runtime.
    check_ok(unsafe { mandrill_rayon_active(rt, &raw mut active) }, "d16 rayon active")?;
    assert_eq!(active, 0);

    let input = b"mandrill-zstd-dictionary-payload-repeated-repeated-repeated-1234567890";
    let dict = b"mandrill-zstd-dictionary-payload-repeated-shared-prefix-vocabulary";
    // SAFETY: invalid level 99 must fail closed with InvalidArg.
    assert_eq!(
        unsafe {
            mandrill_rayon_submit_zstd_compress_ex(
                rt, 1640, input.as_ptr(), input.len(), 99, core::ptr::null(), 0,
            )
        },
        MandrillStatus::InvalidArg.as_i32()
    );
    // SAFETY: valid input + dict slices.
    check_ok(
        unsafe {
            mandrill_rayon_submit_zstd_compress_ex(
                rt, 1641, input.as_ptr(), input.len(), 3, dict.as_ptr(), dict.len(),
            )
        },
        "d16 zstd_compress_ex",
    )?;
    let c_ev = wait_one_event(rt)?;
    assert_eq!(c_ev.op_id, 1641);
    assert_eq!(c_ev.status, MandrillStatus::Ok.as_i32());
    let compressed = copy_event_payload(&c_ev)?;
    // SAFETY: release compressed payload.
    check_ok(unsafe { mandrill_event_release_payload(rt, c_ev.resource_id) }, "d16 rel comp")?;

    // SAFETY: undersized max_output_bytes returns MemoryUnderbudget.
    check_ok(
        unsafe {
            mandrill_rayon_submit_zstd_decompress_ex(
                rt, 1642, compressed.as_ptr(), compressed.len(), 8, dict.as_ptr(), dict.len(),
            )
        },
        "d16 zstd_decompress_ex underbudget",
    )?;
    let u_ev = wait_one_event(rt)?;
    assert_eq!(u_ev.op_id, 1642);
    assert_eq!(u_ev.status, MandrillStatus::MemoryUnderbudget.as_i32());

    // SAFETY: sufficient bound + matching dictionary succeeds.
    check_ok(
        unsafe {
            mandrill_rayon_submit_zstd_decompress_ex(
                rt, 1643, compressed.as_ptr(), compressed.len(), 256, dict.as_ptr(), dict.len(),
            )
        },
        "d16 zstd_decompress_ex ok",
    )?;
    let d_ev = wait_one_event(rt)?;
    assert_eq!(d_ev.op_id, 1643);
    assert_eq!(d_ev.status, MandrillStatus::Ok.as_i32());
    assert_eq!(copy_event_payload(&d_ev)?, input);
    // SAFETY: release decompressed payload.
    check_ok(unsafe { mandrill_event_release_payload(rt, d_ev.resource_id) }, "d16 rel decomp")
}

fn verify_d16_rayon_batch_and_prepared(rt: *mut MandrillRuntime) -> Result<(), String> {
    let items = [bs(b"alpha-item"), bs(b"beta-item"), bs(b"gamma-item")];
    // SAFETY: valid slice array.
    check_ok(
        unsafe { mandrill_rayon_submit_compress_batch(rt, 1644, items.as_ptr(), items.len(), 3) },
        "d16 compress_batch",
    )?;
    let b_ev = wait_one_event(rt)?;
    assert_eq!(b_ev.op_id, 1644);
    assert_eq!(b_ev.status, MandrillStatus::Ok.as_i32());
    let framed = copy_event_payload(&b_ev)?;
    // SAFETY: release batch payload.
    check_ok(unsafe { mandrill_event_release_payload(rt, b_ev.resource_id) }, "d16 rel batch")?;
    let cnt_bytes: [u8; 4] = framed
        .get(0..4)
        .and_then(|s| s.try_into().ok())
        .ok_or_else(|| String::from("compress batch output missing header"))?;
    assert_eq!(u32::from_le_bytes(cnt_bytes), 3);

    let many_items = [bs(b"cancel-probe"); 16];
    // SAFETY: valid slice array.
    check_ok(
        unsafe { mandrill_rayon_submit_hash_batch(rt, 1645, many_items.as_ptr(), many_items.len()) },
        "d16 hash_batch cancel probe",
    )?;
    // SAFETY: cancel immediately; racing completion returns NotFound or Ok.
    let _ = unsafe { mandrill_op_cancel(rt, 1645) };
    let cb_ev = wait_one_event(rt)?;
    assert_eq!(cb_ev.op_id, 1645);
    assert!(
        cb_ev.status == MandrillStatus::Cancelled.as_i32()
            || cb_ev.status == MandrillStatus::Ok.as_i32()
    );
    if cb_ev.resource_id > 0 {
        // SAFETY: release pinned payload if job won race before cancel.
        check_ok(unsafe { mandrill_event_release_payload(rt, cb_ev.resource_id) }, "d16 rel cb")?;
    }

    let mut prep_out: u64 = 0;
    // SAFETY: live runtime.
    check_ok(
        unsafe { mandrill_rayon_prepared_run(rt, 99, &raw mut prep_out) },
        "d16 rayon_prepared_run",
    )?;
    assert_eq!(prep_out, 99);
    Ok(())
}

#[test]
fn formal_domain_16_memory_cancel_tokio_rayon() -> Result<(), String> {
    verify_d16_policy_validation()?;
    let rt = create_d16_runtime()?;
    verify_d16_telemetry(rt)?;
    verify_d16_diagnostics_and_console(rt)?;
    verify_d16_memory_scopes_and_pools(rt)?;
    verify_d16_tokio_clocks_and_deadlines(rt)?;
    verify_d16_wall_and_test_clocks(rt)?;
    verify_d16_blocking_io(rt)?;
    verify_d16_rayon_zstd_ex(rt)?;
    verify_d16_rayon_batch_and_prepared(rt)?;
    destroy_expect_zero_leaks(rt, 3)
}

// ===========================================================================
// Phase R10 Integration Tests (`crates/effect` Full Surface Coverage)
// ===========================================================================

fn parse_r10_json(bytes: &[u8]) -> Result<effect::JsonValue, String> {
    let raw = core::str::from_utf8(bytes).map_err(|err| format!("r10 utf8: {err}"))?;
    let max_b = raw.len().max(1);
    let policy = effect::ParsePolicy {
        limits: effect::ParseLimits {
            bytes: std::num::NonZeroUsize::MIN.saturating_add(max_b - 1),
            depth: std::num::NonZeroUsize::MIN.saturating_add(31),
            nodes: std::num::NonZeroUsize::MIN.saturating_add(max_b.saturating_add(64)),
            collection: std::num::NonZeroUsize::MIN.saturating_add(256),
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
    json_codec
        .parse_str(raw, policy)
        .map_err(|err| format!("r10 json parse failed: {err}"))
}

fn unpack_r10_byte_frames(bytes: &[u8]) -> Result<Vec<Vec<u8>>, String> {
    let mut pos = 0_usize;
    let count = usize::try_from(read_packed_u32(bytes, &mut pos)?)
        .map_err(|_| String::from("frame count overflow"))?;
    let mut out = Vec::with_capacity(count);
    for _ in 0..count {
        let len = usize::try_from(read_packed_u32(bytes, &mut pos)?)
            .map_err(|_| String::from("frame len overflow"))?;
        let end = pos
            .checked_add(len)
            .ok_or_else(|| String::from("frame end overflow"))?;
        let slice = bytes
            .get(pos..end)
            .ok_or_else(|| String::from("truncated frame payload"))?;
        pos = end;
        out.push(slice.to_vec());
    }
    assert_eq!(pos, bytes.len());
    Ok(out)
}

// ---------------------------------------------------------------------------
// R10-1: Regional Cache (LRU/bytes/overwrite/refresh/single-flight),
//        WeakCache, and DependencyCache
// ---------------------------------------------------------------------------

fn verify_r10_cache_lru_bytes_and_refresh(rt: *mut MandrillRuntime) -> Result<(), String> {
    // SAFETY: live runtime; max_entries=2, max_total_bytes=24, default_ttl=60s, max_active=4.
    check_ok(unsafe { mandrill_effect_cache_configure_ex(rt, 2, 24, 60_000, 4) }, "cache cfg_ex")?;
    // SAFETY: insert k1 (2+4=6 bytes) and k2 (2+6=8 bytes) -> total 14.
    check_ok(unsafe { mandrill_effect_cache_put(rt, b"k1".as_ptr(), 2, b"1111".as_ptr(), 4, 0) }, "put k1")?;
    // SAFETY: insert k2.
    check_ok(unsafe { mandrill_effect_cache_put(rt, b"k2".as_ptr(), 2, b"222222".as_ptr(), 6, 0) }, "put k2")?;
    let (mut entries, mut total_bytes) = (0_usize, 0_usize);
    // SAFETY: query stats.
    check_ok(unsafe { mandrill_effect_cache_stats(rt, &raw mut entries, &raw mut total_bytes) }, "stats 1")?;
    assert_eq!((entries, total_bytes), (2, 14));

    let (mut buf, mut len, mut obs, mut found, mut present) = ([0_u8; 64], 0_usize, 99_u32, 0_u32, 0_u32);
    // SAFETY: get_observed touches k1 (Retained=0), making k2 LRU.
    check_ok(
        unsafe {
            mandrill_effect_cache_get_observed(rt, b"k1".as_ptr(), 2, buf.as_mut_ptr(), buf.len(), &raw mut len, &raw mut obs)
        },
        "get_observed k1",
    )?;
    assert_eq!(obs, 0);
    assert_eq!(buf.get(..len), Some(b"1111".as_slice()));

    // SAFETY: overwrite delta on k1 (6 -> 12 bytes, total 20 <= 24).
    check_ok(unsafe { mandrill_effect_cache_put(rt, b"k1".as_ptr(), 2, b"1111111111".as_ptr(), 10, 0) }, "overwrite k1")?;
    // SAFETY: verify overwrite delta accounting.
    check_ok(unsafe { mandrill_effect_cache_stats(rt, &raw mut entries, &raw mut total_bytes) }, "stats 2")?;
    assert_eq!((entries, total_bytes), (2, 20));
    // SAFETY: try_get hit and miss.
    check_ok(
        unsafe { mandrill_effect_cache_try_get(rt, b"k1".as_ptr(), 2, buf.as_mut_ptr(), buf.len(), &raw mut len, &raw mut found) },
        "try_get k1",
    )?;
    assert_eq!(found, 1);
    assert_eq!(buf.get(..len), Some(b"1111111111".as_slice()));
    // SAFETY: try_get miss.
    check_ok(
        unsafe { mandrill_effect_cache_try_get(rt, b"zz".as_ptr(), 2, buf.as_mut_ptr(), buf.len(), &raw mut len, &raw mut found) },
        "try_get miss",
    )?;
    assert_eq!((found, len), (0, 0));

    // SAFETY: entry-cap LRU eviction of k2 on inserting k3 (6 bytes -> total 18).
    check_ok(unsafe { mandrill_effect_cache_put(rt, b"k3".as_ptr(), 2, b"3333".as_ptr(), 4, 0) }, "put k3")?;
    // SAFETY: k2 must be evicted.
    check_ok(unsafe { mandrill_effect_cache_contains(rt, b"k2".as_ptr(), 2, &raw mut present) }, "contains k2")?;
    assert_eq!(present, 0);
    // SAFETY: byte-cap eviction of k1 (12 bytes) on inserting k4 (16 bytes -> total 22).
    check_ok(unsafe { mandrill_effect_cache_put(rt, b"k4".as_ptr(), 2, b"44444444444444".as_ptr(), 14, 0) }, "put k4")?;
    // SAFETY: verify byte-cap accounting and oversized rejection.
    check_ok(unsafe { mandrill_effect_cache_stats(rt, &raw mut entries, &raw mut total_bytes) }, "stats 3")?;
    assert_eq!((entries, total_bytes), (2, 22));
    let oversized = [b'x'; 25];
    // SAFETY: entry larger than max_total_bytes rejected.
    assert_eq!(
        unsafe { mandrill_effect_cache_put(rt, b"bg".as_ptr(), 2, oversized.as_ptr(), oversized.len(), 0) },
        MandrillStatus::MemoryUnderbudget.as_i32()
    );
    // SAFETY: refresh k3 (6 -> 4 bytes, total 20) then clear -> (0, 0).
    check_ok(unsafe { mandrill_effect_cache_refresh(rt, b"k3".as_ptr(), 2, b"33".as_ptr(), 2, 60_000) }, "refresh k3")?;
    // SAFETY: verify stats after refresh.
    check_ok(unsafe { mandrill_effect_cache_stats(rt, &raw mut entries, &raw mut total_bytes) }, "stats 4")?;
    assert_eq!((entries, total_bytes), (2, 20));
    // SAFETY: clear cache.
    check_ok(unsafe { mandrill_effect_cache_clear(rt) }, "cache clear")?;
    // SAFETY: verify empty stats after clear.
    check_ok(unsafe { mandrill_effect_cache_stats(rt, &raw mut entries, &raw mut total_bytes) }, "stats 5")?;
    assert_eq!((entries, total_bytes), (0, 0));
    Ok(())
}

fn verify_r10_cache_single_flight(rt: *mut MandrillRuntime) -> Result<(), String> {
    // SAFETY: live runtime; spacious budget for single-flight coalescing.
    check_ok(unsafe { mandrill_effect_cache_configure_ex(rt, 8, 512, 60_000, 4) }, "sf cfg_ex")?;
    let key = b"sf:item";
    let (mut buf, mut len, mut obs, mut tok) = ([0_u8; 64], 0_usize, 99_u32, 0_u64);
    // SAFETY: first caller becomes leader (Loaded=2, tok>0).
    check_ok(
        unsafe {
            mandrill_effect_cache_get_or_compute_begin(
                rt, key.as_ptr(), key.len(), buf.as_mut_ptr(), buf.len(), &raw mut len, &raw mut obs, &raw mut tok,
            )
        },
        "sf begin leader",
    )?;
    assert_eq!(obs, 2);
    assert!(tok > 0);

    let entered = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
    let entered_bg = std::sync::Arc::clone(&entered);
    let rt_addr = rt as usize;
    let waiter = std::thread::spawn(move || -> (i32, u32, Vec<u8>) {
        let rt_ptr = rt_addr as *mut MandrillRuntime;
        let (mut wbuf, mut wlen, mut wobs) = ([0_u8; 64], 0_usize, 99_u32);
        entered_bg.store(true, Ordering::Release);
        // SAFETY: joins leader's in-flight load via `effect::Cache::get_observed`.
        let rc = unsafe {
            mandrill_effect_cache_get_observed(
                rt_ptr, key.as_ptr(), key.len(), wbuf.as_mut_ptr(), wbuf.len(), &raw mut wlen, &raw mut wobs,
            )
        };
        let bytes = wbuf.get(..wlen).map_or_else(Vec::new, <[u8]>::to_vec);
        (rc, wobs, bytes)
    });
    while !entered.load(Ordering::Acquire) {
        std::thread::yield_now();
    }
    std::thread::sleep(Duration::from_millis(25));
    let val = b"coalesced-value";
    // SAFETY: leader publishes result, waking coalesced waiter.
    check_ok(
        unsafe { mandrill_effect_cache_get_or_compute_complete(rt, tok, val.as_ptr(), val.len(), 60_000, 0) },
        "sf complete",
    )?;
    let (w_rc, w_obs, w_bytes) = waiter
        .join()
        .map_err(|_| String::from("single-flight waiter thread panicked"))?;
    check_ok(w_rc, "sf waiter get_observed")?;
    assert_eq!(w_obs, 1);
    assert_eq!(w_bytes.as_slice(), val.as_slice());

    // SAFETY: subsequent compute_begin returns Retained=0 with tok==0.
    check_ok(
        unsafe {
            mandrill_effect_cache_get_or_compute_begin(
                rt, key.as_ptr(), key.len(), buf.as_mut_ptr(), buf.len(), &raw mut len, &raw mut obs, &raw mut tok,
            )
        },
        "sf begin retained",
    )?;
    assert_eq!((obs, tok), (0, 0));
    assert_eq!(buf.get(..len), Some(val.as_slice()));

    let fail_key = b"sf:abort";
    // SAFETY: leader abort (failed=1) leaves key absent.
    check_ok(
        unsafe {
            mandrill_effect_cache_get_or_compute_begin(
                rt, fail_key.as_ptr(), fail_key.len(), buf.as_mut_ptr(), buf.len(), &raw mut len, &raw mut obs, &raw mut tok,
            )
        },
        "sf abort begin",
    )?;
    // SAFETY: abort flight.
    check_ok(
        unsafe { mandrill_effect_cache_get_or_compute_complete(rt, tok, core::ptr::null(), 0, 0, 1) },
        "sf abort complete",
    )?;
    let mut present = 99_u32;
    // SAFETY: aborted key must not be retained.
    check_ok(unsafe { mandrill_effect_cache_contains(rt, fail_key.as_ptr(), fail_key.len(), &raw mut present) }, "sf abort contains")?;
    assert_eq!(present, 0);
    Ok(())
}

fn verify_r10_weak_cache_and_dep_cache(rt: *mut MandrillRuntime) -> Result<(), String> {
    let mut wc_id = 0_u64;
    // SAFETY: create WeakCache.
    check_ok(unsafe { mandrill_effect_weak_cache_create(rt, 8, 4, &raw mut wc_id) }, "wc create")?;
    let (mut buf, mut len) = ([0_u8; 64], 0_usize);
    // SAFETY: populate partition A and verify reuse of retained value.
    check_ok(
        unsafe {
            mandrill_effect_weak_cache_put_or_get(
                rt, wc_id, b"partA".as_ptr(), 5, b"wk".as_ptr(), 2, b"val-a1".as_ptr(), 6, buf.as_mut_ptr(), buf.len(), &raw mut len,
            )
        },
        "wc put_or_get 1",
    )?;
    assert_eq!(buf.get(..len), Some(b"val-a1".as_slice()));
    // SAFETY: second call with different candidate value returns original retained val-a1.
    check_ok(
        unsafe {
            mandrill_effect_weak_cache_put_or_get(
                rt, wc_id, b"partA".as_ptr(), 5, b"wk".as_ptr(), 2, b"val-a2".as_ptr(), 6, buf.as_mut_ptr(), buf.len(), &raw mut len,
            )
        },
        "wc put_or_get hit",
    )?;
    assert_eq!(buf.get(..len), Some(b"val-a1".as_slice()));
    // SAFETY: invalidate key across partitions then insert fresh value.
    check_ok(unsafe { mandrill_effect_weak_cache_invalidate(rt, wc_id, b"wk".as_ptr(), 2) }, "wc invalidate")?;
    // SAFETY: fresh load after invalidation returns val-a2.
    check_ok(
        unsafe {
            mandrill_effect_weak_cache_put_or_get(
                rt, wc_id, b"partA".as_ptr(), 5, b"wk".as_ptr(), 2, b"val-a2".as_ptr(), 6, buf.as_mut_ptr(), buf.len(), &raw mut len,
            )
        },
        "wc put_or_get reload",
    )?;
    assert_eq!(buf.get(..len), Some(b"val-a2".as_slice()));
    // SAFETY: destroy WeakCache.
    check_ok(unsafe { mandrill_effect_weak_cache_destroy(rt, wc_id) }, "wc destroy")?;

    let mut dc_id = 0_u64;
    // SAFETY: create DependencyCache.
    check_ok(unsafe { mandrill_effect_dep_cache_create(rt, 8, 4, 4, &raw mut dc_id) }, "dc create")?;
    let deps_1 = [bs(b"dep:user:1"), bs(b"dep:org:9")];
    let deps_2 = [bs(b"dep:org:9")];
    let deps_3 = [bs(b"dep:other")];
    // SAFETY: store 3 keys with shared and disjoint dependencies.
    check_ok(unsafe { mandrill_effect_dep_cache_set(rt, dc_id, b"p1".as_ptr(), 2, b"v1".as_ptr(), 2, deps_1.as_ptr(), deps_1.len()) }, "dc set p1")?;
    // SAFETY: store p2.
    check_ok(unsafe { mandrill_effect_dep_cache_set(rt, dc_id, b"p2".as_ptr(), 2, b"v2".as_ptr(), 2, deps_2.as_ptr(), deps_2.len()) }, "dc set p2")?;
    // SAFETY: store p3.
    check_ok(unsafe { mandrill_effect_dep_cache_set(rt, dc_id, b"p3".as_ptr(), 2, b"v3".as_ptr(), 2, deps_3.as_ptr(), deps_3.len()) }, "dc set p3")?;
    // SAFETY: verify p1 hit.
    check_ok(unsafe { mandrill_effect_dep_cache_get(rt, dc_id, b"p1".as_ptr(), 2, buf.as_mut_ptr(), buf.len(), &raw mut len) }, "dc get p1")?;
    assert_eq!(buf.get(..len), Some(b"v1".as_slice()));
    // SAFETY: invalidate dep:org:9 -> evicts p1 and p2, preserves p3.
    check_ok(unsafe { mandrill_effect_dep_cache_invalidate_dep(rt, dc_id, b"dep:org:9".as_ptr(), 9) }, "dc inv_dep")?;
    // SAFETY: p1 and p2 are gone; p3 remains.
    assert_eq!(unsafe { mandrill_effect_dep_cache_get(rt, dc_id, b"p1".as_ptr(), 2, buf.as_mut_ptr(), buf.len(), &raw mut len) }, MandrillStatus::NotFound.as_i32());
    // SAFETY: p2 is gone.
    assert_eq!(unsafe { mandrill_effect_dep_cache_get(rt, dc_id, b"p2".as_ptr(), 2, buf.as_mut_ptr(), buf.len(), &raw mut len) }, MandrillStatus::NotFound.as_i32());
    // SAFETY: p3 remains live.
    check_ok(unsafe { mandrill_effect_dep_cache_get(rt, dc_id, b"p3".as_ptr(), 2, buf.as_mut_ptr(), buf.len(), &raw mut len) }, "dc get p3")?;
    assert_eq!(buf.get(..len), Some(b"v3".as_slice()));
    // SAFETY: invalidate_key + clear + destroy.
    check_ok(unsafe { mandrill_effect_dep_cache_invalidate_key(rt, dc_id, b"p3".as_ptr(), 2) }, "dc inv_key")?;
    // SAFETY: clear cache.
    check_ok(unsafe { mandrill_effect_dep_cache_clear(rt, dc_id) }, "dc clear")?;
    // SAFETY: p3 gone after invalidate_key/clear.
    assert_eq!(unsafe { mandrill_effect_dep_cache_get(rt, dc_id, b"p3".as_ptr(), 2, buf.as_mut_ptr(), buf.len(), &raw mut len) }, MandrillStatus::NotFound.as_i32());
    // SAFETY: destroy DependencyCache.
    check_ok(unsafe { mandrill_effect_dep_cache_destroy(rt, dc_id) }, "dc destroy")
}

#[test]
fn phase_r10_cache_weak_cache_and_dep_cache() -> Result<(), String> {
    let rt = create_full_runtime()?;
    verify_r10_cache_lru_bytes_and_refresh(rt)?;
    verify_r10_cache_single_flight(rt)?;
    verify_r10_weak_cache_and_dep_cache(rt)?;
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

// ---------------------------------------------------------------------------
// R10-2: Full Cron (`occurrences_between`, `due`, synthetic DST windows)
// ---------------------------------------------------------------------------

fn verify_r10_cron_occurrences_and_due(rt: *mut MandrillRuntime) -> Result<(), String> {
    let expr = "0 */15 9 * * *";
    let base_0900: i64 = 1_767_603_600_000;
    let t_0915: i64 = base_0900 + 15 * 60_000;
    let t_0930: i64 = base_0900 + 30 * 60_000;
    let t_0945: i64 = base_0900 + 45 * 60_000;
    let t_0950: i64 = base_0900 + 50 * 60_000;
    let (mut buf, mut len) = ([0_u8; 2048], 0_usize);

    // SAFETY: occurrences_between in (09:00Z, 09:45Z] returns 3 occurrences.
    check_ok(
        unsafe {
            mandrill_effect_cron_occurrences_between(
                rt, expr.as_ptr(), expr.len(), 0, 0, 0, 0, 10, 256, base_0900, t_0945,
                buf.as_mut_ptr(), buf.len(), &raw mut len,
            )
        },
        "cron occurrences_between",
    )?;
    let parsed = parse_r10_json(buf.get(..len).ok_or_else(|| String::from("cron slice"))?)?;
    let arr = parsed.as_array().ok_or_else(|| String::from("cron occurrences not array"))?;
    assert_eq!(arr.len(), 3);
    assert_eq!(arr.first().and_then(|o| o.get("instant_ms")).and_then(effect::JsonValue::as_i64), Some(t_0915));
    assert_eq!(arr.get(1).and_then(|o| o.get("instant_ms")).and_then(effect::JsonValue::as_i64), Some(t_0930));
    assert_eq!(arr.get(2).and_then(|o| o.get("instant_ms")).and_then(effect::JsonValue::as_i64), Some(t_0945));

    // SAFETY: due with MissedOccurrencePolicy::Skip(0) at 09:50Z returns [].
    check_ok(
        unsafe {
            mandrill_effect_cron_due(
                rt, expr.as_ptr(), expr.len(), 0, 0, 0, 0, 0, 10, 256, base_0900, t_0950,
                buf.as_mut_ptr(), buf.len(), &raw mut len,
            )
        },
        "cron due skip",
    )?;
    let skip_val = parse_r10_json(buf.get(..len).ok_or_else(|| String::from("skip slice"))?)?;
    assert_eq!(skip_val.as_array().map(Vec::len), Some(0));

    // SAFETY: due with MissedOccurrencePolicy::Latest(1) at 09:50Z returns [09:45Z].
    check_ok(
        unsafe {
            mandrill_effect_cron_due(
                rt, expr.as_ptr(), expr.len(), 0, 0, 0, 0, 1, 10, 256, base_0900, t_0950,
                buf.as_mut_ptr(), buf.len(), &raw mut len,
            )
        },
        "cron due latest",
    )?;
    let latest_val = parse_r10_json(buf.get(..len).ok_or_else(|| String::from("latest slice"))?)?;
    let latest_arr = latest_val.as_array().ok_or_else(|| String::from("latest not array"))?;
    assert_eq!(latest_arr.len(), 1);
    assert_eq!(latest_arr.first().and_then(|o| o.get("instant_ms")).and_then(effect::JsonValue::as_i64), Some(t_0945));

    // SAFETY: due with MissedOccurrencePolicy::All(2) at 09:50Z returns all 3 occurrences.
    check_ok(
        unsafe {
            mandrill_effect_cron_due(
                rt, expr.as_ptr(), expr.len(), 0, 0, 0, 0, 2, 10, 256, base_0900, t_0950,
                buf.as_mut_ptr(), buf.len(), &raw mut len,
            )
        },
        "cron due all",
    )?;
    let all_val = parse_r10_json(buf.get(..len).ok_or_else(|| String::from("all slice"))?)?;
    assert_eq!(all_val.as_array().map(Vec::len), Some(3));
    Ok(())
}

fn verify_r10_cron_dst_gap_and_overlap(rt: *mut MandrillRuntime) -> Result<(), String> {
    let expr = "0 30 2 * * *";
    let day_0000: i64 = 1_767_571_200_000;
    let trans_0200: i64 = day_0000 + 2 * 3_600_000;
    let day_0600: i64 = day_0000 + 6 * 3_600_000;
    let earlier_0130: i64 = day_0000 + 90 * 60_000;
    let later_0230: i64 = day_0000 + 150 * 60_000;
    let (mut buf, mut len) = ([0_u8; 2048], 0_usize);

    // SAFETY: spring-forward gap (0 -> +3600) with GapPolicy::Skip(0) returns [].
    check_ok(
        unsafe {
            mandrill_effect_cron_eval_dst_window(
                rt, expr.as_ptr(), expr.len(), 0, 0, 3600, trans_0200, 0, 0, 10, 256, day_0000, day_0600,
                buf.as_mut_ptr(), buf.len(), &raw mut len,
            )
        },
        "dst gap skip",
    )?;
    assert_eq!(parse_r10_json(buf.get(..len).ok_or_else(|| String::from("gap slice"))?)?.as_array().map(Vec::len), Some(0));

    // SAFETY: spring-forward gap with GapPolicy::Reject(1) returns Conflict.
    assert_eq!(
        unsafe {
            mandrill_effect_cron_eval_dst_window(
                rt, expr.as_ptr(), expr.len(), 0, 0, 3600, trans_0200, 1, 0, 10, 256, day_0000, day_0600,
                buf.as_mut_ptr(), buf.len(), &raw mut len,
            )
        },
        MandrillStatus::Conflict.as_i32()
    );

    // SAFETY: fall-back overlap (+3600 -> 0) with OverlapPolicy::Earlier(0).
    check_ok(
        unsafe {
            mandrill_effect_cron_eval_dst_window(
                rt, expr.as_ptr(), expr.len(), 0, 3600, 0, trans_0200, 0, 0, 10, 256, day_0000, day_0600,
                buf.as_mut_ptr(), buf.len(), &raw mut len,
            )
        },
        "dst overlap earlier",
    )?;
    let e_val = parse_r10_json(buf.get(..len).ok_or_else(|| String::from("earlier slice"))?)?;
    let e_arr = e_val.as_array().ok_or_else(|| String::from("earlier not array"))?;
    assert_eq!(e_arr.len(), 1);
    assert_eq!(e_arr.first().and_then(|o| o.get("instant_ms")).and_then(effect::JsonValue::as_i64), Some(earlier_0130));
    assert_eq!(e_arr.first().and_then(|o| o.get("phase")).and_then(effect::JsonValue::as_str), Some("earlier"));

    // SAFETY: fall-back overlap with OverlapPolicy::Later(1).
    check_ok(
        unsafe {
            mandrill_effect_cron_eval_dst_window(
                rt, expr.as_ptr(), expr.len(), 0, 3600, 0, trans_0200, 0, 1, 10, 256, day_0000, day_0600,
                buf.as_mut_ptr(), buf.len(), &raw mut len,
            )
        },
        "dst overlap later",
    )?;
    let l_val = parse_r10_json(buf.get(..len).ok_or_else(|| String::from("later slice"))?)?;
    let l_arr = l_val.as_array().ok_or_else(|| String::from("later not array"))?;
    assert_eq!(l_arr.len(), 1);
    assert_eq!(l_arr.first().and_then(|o| o.get("instant_ms")).and_then(effect::JsonValue::as_i64), Some(later_0230));
    assert_eq!(l_arr.first().and_then(|o| o.get("phase")).and_then(effect::JsonValue::as_str), Some("later"));

    // SAFETY: fall-back overlap with OverlapPolicy::Both(2) yields earlier then later.
    check_ok(
        unsafe {
            mandrill_effect_cron_eval_dst_window(
                rt, expr.as_ptr(), expr.len(), 0, 3600, 0, trans_0200, 0, 2, 10, 256, day_0000, day_0600,
                buf.as_mut_ptr(), buf.len(), &raw mut len,
            )
        },
        "dst overlap both",
    )?;
    let b_val = parse_r10_json(buf.get(..len).ok_or_else(|| String::from("both slice"))?)?;
    let b_arr = b_val.as_array().ok_or_else(|| String::from("both not array"))?;
    assert_eq!(b_arr.len(), 2);
    assert_eq!(b_arr.first().and_then(|o| o.get("instant_ms")).and_then(effect::JsonValue::as_i64), Some(earlier_0130));
    assert_eq!(b_arr.get(1).and_then(|o| o.get("instant_ms")).and_then(effect::JsonValue::as_i64), Some(later_0230));
    Ok(())
}

#[test]
fn phase_r10_cron_occurrences_due_and_dst_windows() -> Result<(), String> {
    let rt = create_full_runtime()?;
    verify_r10_cron_occurrences_and_due(rt)?;
    verify_r10_cron_dst_gap_and_overlap(rt)?;
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

// ---------------------------------------------------------------------------
// R10-3: ConfigStore, MetricRecorder, JsonWriter/ParseEx, Decimal/ExactNumber,
//        Schema Export, CheckedPattern, Encoding, PrimaryKey
// ---------------------------------------------------------------------------

fn verify_r10_config_store_and_metrics(rt: *mut MandrillRuntime) -> Result<(), String> {
    let mut store_id = 0_u64;
    // SAFETY: create regional ConfigStore.
    check_ok(unsafe { mandrill_effect_config_store_create(rt, 8, 4, 64, &raw mut store_id) }, "cfg create")?;
    let path = [bs_str("db"), bs_str("pool_size")];
    let missing = [bs_str("db"), bs_str("timeout")];
    // SAFETY: set JSON value.
    check_ok(unsafe { mandrill_effect_config_store_set_json(rt, store_id, path.as_ptr(), path.len(), b"16".as_ptr(), 2) }, "cfg set")?;
    let (mut buf, mut len) = ([0_u8; 2048], 0_usize);
    // SAFETY: read stored value.
    check_ok(
        unsafe {
            mandrill_effect_config_store_get(rt, store_id, path.as_ptr(), path.len(), core::ptr::null(), 0, buf.as_mut_ptr(), buf.len(), &raw mut len)
        },
        "cfg get",
    )?;
    assert_eq!(slice_utf8(&buf, len)?, "16");
    // SAFETY: read missing path with fallback default.
    check_ok(
        unsafe {
            mandrill_effect_config_store_get(rt, store_id, missing.as_ptr(), missing.len(), b"30".as_ptr(), 2, buf.as_mut_ptr(), buf.len(), &raw mut len)
        },
        "cfg get default",
    )?;
    assert_eq!(slice_utf8(&buf, len)?, "30");
    // SAFETY: remove key and confirm NotFound.
    check_ok(unsafe { mandrill_effect_config_store_remove(rt, store_id, path.as_ptr(), path.len()) }, "cfg remove")?;
    // SAFETY: removed key returns NotFound without default.
    assert_eq!(
        unsafe {
            mandrill_effect_config_store_get(rt, store_id, path.as_ptr(), path.len(), core::ptr::null(), 0, buf.as_mut_ptr(), buf.len(), &raw mut len)
        },
        MandrillStatus::NotFound.as_i32()
    );
    // SAFETY: destroy ConfigStore.
    check_ok(unsafe { mandrill_effect_config_store_destroy(rt, store_id) }, "cfg destroy")?;

    let mut rec_id = 0_u64;
    // SAFETY: create regional PreparedMetricRecorder.
    check_ok(unsafe { mandrill_effect_metric_recorder_create(rt, 8, 4, 128, &raw mut rec_id) }, "metric create")?;
    let labels = [header_pair("route", "/orders"), header_pair("method", "POST")];
    // SAFETY: record Counter(0), GaugeInt(1), GaugeFloat(2), Latency(3).
    check_ok(unsafe { mandrill_effect_metric_record_labeled(rt, rec_id, b"req.cnt".as_ptr(), 7, 0, 0, labels.as_ptr(), labels.len(), 5, 0, 0.0, 0) }, "rec cnt")?;
    // SAFETY: record GaugeInt.
    check_ok(unsafe { mandrill_effect_metric_record_labeled(rt, rec_id, b"q.depth".as_ptr(), 7, 1, 1, labels.as_ptr(), labels.len(), 42, 0, 0.0, 0) }, "rec gi")?;
    // SAFETY: record GaugeFloat.
    check_ok(unsafe { mandrill_effect_metric_record_labeled(rt, rec_id, b"r.ratio".as_ptr(), 7, 2, 2, labels.as_ptr(), labels.len(), 0, 0, 0.25, 0) }, "rec gf")?;
    // SAFETY: record Latency.
    check_ok(unsafe { mandrill_effect_metric_record_labeled(rt, rec_id, b"c.lat".as_ptr(), 5, 3, 3, labels.as_ptr(), labels.len(), 0, 0, 0.0, 1_500_000) }, "rec lat")?;
    let mut series_cnt = 0_usize;
    // SAFETY: verify series_count == 4 and snapshot JSON array length == 4.
    check_ok(unsafe { mandrill_effect_metric_series_count(rt, rec_id, &raw mut series_cnt) }, "series count")?;
    assert_eq!(series_cnt, 4);
    // SAFETY: snapshot recorded series as JSON.
    check_ok(unsafe { mandrill_effect_metric_snapshot_json(rt, rec_id, buf.as_mut_ptr(), buf.len(), &raw mut len) }, "metric snap")?;
    let snap = parse_r10_json(buf.get(..len).ok_or_else(|| String::from("snap slice"))?)?;
    assert_eq!(snap.as_array().map(Vec::len), Some(4));
    // SAFETY: destroy metric recorder.
    check_ok(unsafe { mandrill_effect_metric_recorder_destroy(rt, rec_id) }, "metric destroy")
}

fn verify_r10_json_numbers_schema_and_pattern(rt: *mut MandrillRuntime) -> Result<(), String> {
    let (mut wid, mut wid2) = (0_u64, 0_u64);
    // SAFETY: begin prepared JsonWriter with explicit depth=4.
    check_ok(unsafe { mandrill_effect_json_writer_begin_with_depth(rt, 512, 4, &raw mut wid) }, "jw depth")?;
    // SAFETY: emit object with u64 field, array with u64 and exact number token.
    check_ok(unsafe { mandrill_effect_json_writer_begin_object(rt, wid) }, "jw obj")?;
    // SAFETY: field_u64.
    check_ok(unsafe { mandrill_effect_json_writer_field_u64(rt, wid, b"big".as_ptr(), 3, u64::MAX) }, "jw fu64")?;
    // SAFETY: key.
    check_ok(unsafe { mandrill_effect_json_writer_key(rt, wid, b"nums".as_ptr(), 4) }, "jw key")?;
    // SAFETY: begin_array.
    check_ok(unsafe { mandrill_effect_json_writer_begin_array(rt, wid) }, "jw arr")?;
    // SAFETY: value_u64.
    check_ok(unsafe { mandrill_effect_json_writer_value_u64(rt, wid, 42) }, "jw vu64")?;
    // SAFETY: value_number_token.
    check_ok(unsafe { mandrill_effect_json_writer_value_number_token(rt, wid, b"123.4500".as_ptr(), 8) }, "jw numtok")?;
    // SAFETY: close array and object.
    check_ok(unsafe { mandrill_effect_json_writer_end_array(rt, wid) }, "jw end arr")?;
    // SAFETY: close object.
    check_ok(unsafe { mandrill_effect_json_writer_end_object(rt, wid) }, "jw end obj")?;
    let (mut buf, mut len) = ([0_u8; 2048], 0_usize);
    // SAFETY: finish writer.
    check_ok(unsafe { mandrill_effect_json_writer_finish(rt, wid, buf.as_mut_ptr(), buf.len(), &raw mut len) }, "jw fin")?;
    let jtxt = slice_utf8(&buf, len)?;
    assert!(jtxt.contains("18446744073709551615") && jtxt.contains("123.4500"));

    // SAFETY: depth=1 rejects nested array and releases cleanly.
    check_ok(unsafe { mandrill_effect_json_writer_begin_with_depth(rt, 256, 1, &raw mut wid2) }, "jw d1")?;
    // SAFETY: first array at depth 1 succeeds.
    check_ok(unsafe { mandrill_effect_json_writer_begin_array(rt, wid2) }, "jw d1 arr")?;
    // SAFETY: nested array at depth 2 fails with MemoryUnderbudget.
    assert_eq!(unsafe { mandrill_effect_json_writer_begin_array(rt, wid2) }, MandrillStatus::MemoryUnderbudget.as_i32());
    // SAFETY: release writer.
    check_ok(unsafe { mandrill_effect_json_writer_release(rt, wid2) }, "jw release")?;

    let dup_json = br#"{"a":1,"a":2}"#;
    // SAFETY: json_parse_ex Reject(0) rejects duplicate keys; KeepLast(2) accepts.
    assert_eq!(
        unsafe { mandrill_effect_json_parse_ex(rt, dup_json.as_ptr(), dup_json.len(), 256, 8, 0, 0, 0, buf.as_mut_ptr(), buf.len(), &raw mut len) },
        MandrillStatus::ProtocolError.as_i32()
    );
    // SAFETY: KeepLast accepts and returns TLV object tag 6.
    check_ok(
        unsafe { mandrill_effect_json_parse_ex(rt, dup_json.as_ptr(), dup_json.len(), 256, 8, 0, 0, 2, buf.as_mut_ptr(), buf.len(), &raw mut len) },
        "json_parse_ex keep_last",
    )?;
    assert_eq!(buf.first().copied(), Some(6));

    // SAFETY: decimal_validate normalizes "-00123.4500" -> "-123.45".
    check_ok(unsafe { mandrill_effect_decimal_validate(rt, b"-00123.4500".as_ptr(), 11, buf.as_mut_ptr(), buf.len(), &raw mut len) }, "dec ok")?;
    assert_eq!(slice_utf8(&buf, len)?, "-123.45");
    // SAFETY: invalid decimal rejected.
    assert_eq!(unsafe { mandrill_effect_decimal_validate(rt, b"1e5".as_ptr(), 3, buf.as_mut_ptr(), buf.len(), &raw mut len) }, MandrillStatus::InvalidArg.as_i32());

    let (mut ord, mut is_mult, mut matched) = (99_i32, 99_u32, 99_u32);
    // SAFETY: exact_number_compare & exact_number_multiple_of.
    check_ok(unsafe { mandrill_effect_exact_number_compare(rt, b"1.20".as_ptr(), 4, b"1.2".as_ptr(), 3, 32, &raw mut ord) }, "num cmp eq")?;
    assert_eq!(ord, 0);
    // SAFETY: 0.3 is an exact multiple of 0.1.
    check_ok(unsafe { mandrill_effect_exact_number_multiple_of(rt, b"0.3".as_ptr(), 3, b"0.1".as_ptr(), 3, 32, &raw mut is_mult) }, "num mult")?;
    assert_eq!(is_mult, 1);

    let spec = r#"{"kind":"object","unknown_fields":"reject","title":"Order","properties":[{"name":"id","schema":{"kind":"unsigned_range","minimum":1,"maximum":9999},"required":true}]}"#;
    // SAFETY: export Draft 2020-12 JSON Schema.
    check_ok(unsafe { mandrill_effect_schema_export_json_schema(rt, spec.as_ptr(), spec.len(), 16, 64, 8, buf.as_mut_ptr(), buf.len(), &raw mut len) }, "export schema")?;
    let sch = parse_r10_json(buf.get(..len).ok_or_else(|| String::from("schema slice"))?)?;
    assert_eq!(sch.get("title").and_then(effect::JsonValue::as_str), Some("Order"));

    let pat = r"^[a-z]+-[0-9]{2,4}$";
    // SAFETY: pattern_matches positive and negative.
    check_ok(unsafe { mandrill_effect_pattern_matches(rt, pat.as_ptr(), pat.len(), b"order-2026".as_ptr(), 10, 4096, 16, 1024, &raw mut matched) }, "pat match")?;
    assert_eq!(matched, 1);
    // SAFETY: pattern mismatch.
    check_ok(unsafe { mandrill_effect_pattern_matches(rt, pat.as_ptr(), pat.len(), b"BAD".as_ptr(), 3, 4096, 16, 1024, &raw mut matched) }, "pat miss")?;
    assert_eq!(matched, 0);
    Ok(())
}

fn verify_r10_encoding(rt: *mut MandrillRuntime) -> Result<(), String> {
    let (mut f1, mut f1_len, mut f2, mut f2_len) = ([0_u8; 64], 0_usize, [0_u8; 64], 0_usize);
    // SAFETY: encode two length-prefixed frames.
    check_ok(unsafe { mandrill_effect_frame_encode(rt, b"alpha".as_ptr(), 5, 256, f1.as_mut_ptr(), f1.len(), &raw mut f1_len) }, "frame enc 1")?;
    // SAFETY: encode second frame.
    check_ok(unsafe { mandrill_effect_frame_encode(rt, b"beta".as_ptr(), 4, 256, f2.as_mut_ptr(), f2.len(), &raw mut f2_len) }, "frame enc 2")?;
    let mut wire = Vec::with_capacity(f1_len + f2_len);
    wire.extend_from_slice(f1.get(..f1_len).ok_or_else(|| String::from("f1 slice"))?);
    wire.extend_from_slice(f2.get(..f2_len).ok_or_else(|| String::from("f2 slice"))?);
    let (mut buf, mut len) = ([0_u8; 1024], 0_usize);
    // SAFETY: decode concatenated frames.
    check_ok(unsafe { mandrill_effect_frame_decode(rt, wire.as_ptr(), wire.len(), 256, buf.as_mut_ptr(), buf.len(), &raw mut len) }, "frame dec")?;
    let frames = unpack_r10_byte_frames(buf.get(..len).ok_or_else(|| String::from("dec slice"))?)?;
    assert_eq!(frames, vec![b"alpha".to_vec(), b"beta".to_vec()]);

    let ndjson = b"{\"x\":1}\r\n\r\n{\"x\":2}";
    // SAFETY: ndjson_decode with AcceptCrLf|SkipBlankLines|AcceptEof (0x7).
    check_ok(unsafe { mandrill_effect_ndjson_decode(rt, ndjson.as_ptr(), ndjson.len(), 256, 0x7, buf.as_mut_ptr(), buf.len(), &raw mut len) }, "ndjson ok")?;
    let lines = unpack_r10_byte_frames(buf.get(..len).ok_or_else(|| String::from("ndjson slice"))?)?;
    assert_eq!(lines, vec![b"{\"x\":1}".to_vec(), b"{\"x\":2}".to_vec()]);
    // SAFETY: strict flags=0 rejects CRLF/blank/missing trailing LF.
    assert_eq!(
        unsafe { mandrill_effect_ndjson_decode(rt, ndjson.as_ptr(), ndjson.len(), 256, 0, buf.as_mut_ptr(), buf.len(), &raw mut len) },
        MandrillStatus::ProtocolError.as_i32()
    );

    let bin_spec = r#"{"kind":"object","unknown_fields":"reject","properties":[{"name":"sku","schema":{"kind":"string"},"required":true},{"name":"qty","schema":{"kind":"integer"},"required":true}]}"#;
    let bin_in = br#"{"sku":"espresso","qty":3}"#;
    let (mut bin_buf, mut bin_len) = ([0_u8; 512], 0_usize);
    // SAFETY: schema_binary_encode -> decode -> roundtrip.
    check_ok(
        unsafe {
            mandrill_effect_schema_binary_encode(
                rt, bin_spec.as_ptr(), bin_spec.len(), b"order.item".as_ptr(), 10, 1,
                bin_in.as_ptr(), bin_in.len(), 1024, bin_buf.as_mut_ptr(), bin_buf.len(), &raw mut bin_len,
            )
        },
        "sb encode",
    )?;
    // SAFETY: decode binary back to JSON.
    check_ok(
        unsafe {
            mandrill_effect_schema_binary_decode(
                rt, bin_spec.as_ptr(), bin_spec.len(), b"order.item".as_ptr(), 10, 1,
                bin_buf.as_ptr(), bin_len, 1024, buf.as_mut_ptr(), buf.len(), &raw mut len,
            )
        },
        "sb decode",
    )?;
    let decoded = parse_r10_json(buf.get(..len).ok_or_else(|| String::from("sb dec slice"))?)?;
    assert_eq!(decoded.get("sku").and_then(effect::JsonValue::as_str), Some("espresso"));
    assert_eq!(decoded.get("qty").and_then(effect::JsonValue::as_i64), Some(3));
    // SAFETY: roundtrip convenience export.
    check_ok(
        unsafe {
            mandrill_effect_schema_binary_roundtrip(
                rt, bin_spec.as_ptr(), bin_spec.len(), b"order.item".as_ptr(), 10, 1,
                bin_in.as_ptr(), bin_in.len(), 1024, buf.as_mut_ptr(), buf.len(), &raw mut len,
            )
        },
        "sb roundtrip",
    )?;
    let rt_val = parse_r10_json(buf.get(..len).ok_or_else(|| String::from("sb rt slice"))?)?;
    assert_eq!(rt_val.get("qty").and_then(effect::JsonValue::as_i64), Some(3));
    Ok(())
}

fn verify_r10_primary_key(rt: *mut MandrillRuntime) -> Result<(), String> {
    let (mut buf, mut len) = ([0_u8; 512], 0_usize);
    let seg_kinds = [0_u32, 1, 2];
    let seg_slices = [bs_str("tenant-a"), bs(b"\xde\xad"), bs(&[])];
    let seg_u64s = [0_u64, 0, 42];
    // SAFETY: primary_key_encode + primary_key_validate (match & mismatch).
    check_ok(
        unsafe {
            mandrill_effect_primary_key_encode(
                rt, b"orders".as_ptr(), 6, b"v1".as_ptr(), 2,
                seg_kinds.as_ptr(), seg_slices.as_ptr(), seg_u64s.as_ptr(), 3,
                buf.as_mut_ptr(), buf.len(), &raw mut len,
            )
        },
        "pk encode",
    )?;
    assert!(len > 0);
    // SAFETY: matching domain validates.
    check_ok(unsafe { mandrill_effect_primary_key_validate(rt, b"orders".as_ptr(), 6, buf.as_ptr(), len) }, "pk validate ok")?;
    // SAFETY: mismatched domain rejected with InvalidArg.
    assert_eq!(
        unsafe { mandrill_effect_primary_key_validate(rt, b"users".as_ptr(), 5, buf.as_ptr(), len) },
        MandrillStatus::InvalidArg.as_i32()
    );
    // SAFETY: custom domain roundtrip and cross-domain rejection.
    check_ok(
        unsafe {
            mandrill_effect_primary_key_encode(
                rt, b"custom.billing".as_ptr(), 14, b"inv".as_ptr(), 3,
                seg_kinds.as_ptr(), seg_slices.as_ptr(), seg_u64s.as_ptr(), 3,
                buf.as_mut_ptr(), buf.len(), &raw mut len,
            )
        },
        "pk custom encode",
    )?;
    // SAFETY: matching custom domain validates.
    check_ok(unsafe { mandrill_effect_primary_key_validate(rt, b"custom.billing".as_ptr(), 14, buf.as_ptr(), len) }, "pk custom ok")?;
    // SAFETY: mismatched custom domain rejected.
    assert_eq!(
        unsafe { mandrill_effect_primary_key_validate(rt, b"custom.other".as_ptr(), 12, buf.as_ptr(), len) },
        MandrillStatus::InvalidArg.as_i32()
    );
    Ok(())
}

#[test]
fn phase_r10_config_metrics_json_schema_encoding_and_primary_key() -> Result<(), String> {
    let rt = create_full_runtime()?;
    verify_r10_config_store_and_metrics(rt)?;
    verify_r10_json_numbers_schema_and_pattern(rt)?;
    verify_r10_encoding(rt)?;
    verify_r10_primary_key(rt)?;
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

// ---------------------------------------------------------------------------
// R10-4: PreparedQueue, PreparedPubSub, PreparedCallbackPubSub, PreparedWatch
// ---------------------------------------------------------------------------

fn verify_r10_prepared_queues(rt: *mut MandrillRuntime) -> Result<(), String> {
    let mut q_id = 0_u64;
    // SAFETY: bounded PreparedQueue (cap=2).
    check_ok(unsafe { mandrill_effect_queue_create(rt, 2, 2, 2, &raw mut q_id) }, "q create")?;
    // SAFETY: offer 2 items; 3rd times out non-blocking.
    check_ok(unsafe { mandrill_effect_queue_offer(rt, q_id, b"msg-1".as_ptr(), 5, 0) }, "q offer 1")?;
    // SAFETY: offer 2nd item.
    check_ok(unsafe { mandrill_effect_queue_offer(rt, q_id, b"msg-2".as_ptr(), 5, 0) }, "q offer 2")?;
    let mut sz = 0_usize;
    // SAFETY: size == 2.
    check_ok(unsafe { mandrill_effect_queue_size(rt, q_id, &raw mut sz) }, "q size")?;
    assert_eq!(sz, 2);
    // SAFETY: full non-blocking offer returns Timeout.
    assert_eq!(unsafe { mandrill_effect_queue_offer(rt, q_id, b"msg-3".as_ptr(), 5, 0) }, MandrillStatus::Timeout.as_i32());

    let (mut small, mut buf, mut len) = ([0_u8; 2], [0_u8; 64], 0_usize);
    // SAFETY: lossless two-phase take probe + retry.
    assert_eq!(
        unsafe { mandrill_effect_queue_take(rt, q_id, 0, small.as_mut_ptr(), small.len(), &raw mut len) },
        MandrillStatus::MemoryUnderbudget.as_i32()
    );
    assert_eq!(len, 5);
    // SAFETY: retry with full buffer receives msg-1 without loss.
    check_ok(unsafe { mandrill_effect_queue_take(rt, q_id, 0, buf.as_mut_ptr(), buf.len(), &raw mut len) }, "q take 1")?;
    assert_eq!(buf.get(..len), Some(b"msg-1".as_slice()));

    // SAFETY: shutdown Drain(0), drain msg-2, verify Closed, then rearm and reuse.
    check_ok(unsafe { mandrill_effect_queue_shutdown(rt, q_id, 0) }, "q shutdown")?;
    // SAFETY: drain remaining item.
    check_ok(unsafe { mandrill_effect_queue_take(rt, q_id, 0, buf.as_mut_ptr(), buf.len(), &raw mut len) }, "q take 2")?;
    assert_eq!(buf.get(..len), Some(b"msg-2".as_slice()));
    // SAFETY: empty closed queue returns Closed.
    assert_eq!(unsafe { mandrill_effect_queue_take(rt, q_id, 0, buf.as_mut_ptr(), buf.len(), &raw mut len) }, MandrillStatus::Closed.as_i32());
    // SAFETY: rearm quiescent queue and roundtrip one item.
    check_ok(unsafe { mandrill_effect_queue_rearm(rt, q_id) }, "q rearm")?;
    // SAFETY: offer after rearm.
    check_ok(unsafe { mandrill_effect_queue_offer(rt, q_id, b"rearmed".as_ptr(), 7, 0) }, "q offer rearm")?;
    // SAFETY: take after rearm.
    check_ok(unsafe { mandrill_effect_queue_take(rt, q_id, 0, buf.as_mut_ptr(), buf.len(), &raw mut len) }, "q take rearm")?;
    assert_eq!(buf.get(..len), Some(b"rearmed".as_slice()));
    // SAFETY: destroy bounded queue.
    check_ok(unsafe { mandrill_effect_queue_destroy(rt, q_id) }, "q destroy")?;

    let mut rv_id = 0_u64;
    // SAFETY: rendezvous PreparedQueue (capacity=0).
    check_ok(unsafe { mandrill_effect_queue_create(rt, 0, 2, 2, &raw mut rv_id) }, "rv create")?;
    // SAFETY: non-blocking offer with no taker returns Timeout.
    assert_eq!(unsafe { mandrill_effect_queue_offer(rt, rv_id, b"hi".as_ptr(), 2, 0) }, MandrillStatus::Timeout.as_i32());
    let rt_addr = rt as usize;
    let producer = std::thread::spawn(move || -> i32 {
        let rt_ptr = rt_addr as *mut MandrillRuntime;
        // SAFETY: concurrent rendezvous handoff to main-thread taker.
        unsafe { mandrill_effect_queue_offer(rt_ptr, rv_id, b"handoff".as_ptr(), 7, 2_000) }
    });
    // SAFETY: main-thread taker completes rendezvous handoff.
    check_ok(unsafe { mandrill_effect_queue_take(rt, rv_id, 2_000, buf.as_mut_ptr(), buf.len(), &raw mut len) }, "rv take")?;
    assert_eq!(buf.get(..len), Some(b"handoff".as_slice()));
    check_ok(producer.join().map_err(|_| String::from("rv thread panicked"))?, "rv offer")?;
    // SAFETY: destroy rendezvous queue.
    check_ok(unsafe { mandrill_effect_queue_destroy(rt, rv_id) }, "rv destroy")
}

fn verify_r10_pubsub_callback_and_watch(rt: *mut MandrillRuntime) -> Result<(), String> {
    let (mut ps_id, mut sub1, mut sub2) = (0_u64, 0_u64, 0_u64);
    // SAFETY: PreparedPubSub cap=2, DropOldest(2), replay=1, retain_current=1.
    check_ok(unsafe { mandrill_effect_pubsub_create(rt, 2, 2, 1, 1, 2, 4, &raw mut ps_id) }, "ps create")?;
    // SAFETY: subscribe before publishing.
    check_ok(unsafe { mandrill_effect_pubsub_subscribe(rt, ps_id, &raw mut sub1) }, "ps sub1")?;
    let (mut del, mut drp) = (0_usize, 0_usize);
    // SAFETY: publish p1, p2, p3 -> causes 1 lagged drop on sub1.
    check_ok(unsafe { mandrill_effect_pubsub_publish(rt, ps_id, b"p1".as_ptr(), 2, 100, &raw mut del, &raw mut drp) }, "ps pub 1")?;
    // SAFETY: publish p2.
    check_ok(unsafe { mandrill_effect_pubsub_publish(rt, ps_id, b"p2".as_ptr(), 2, 100, &raw mut del, &raw mut drp) }, "ps pub 2")?;
    // SAFETY: publish p3.
    check_ok(unsafe { mandrill_effect_pubsub_publish(rt, ps_id, b"p3".as_ptr(), 2, 100, &raw mut del, &raw mut drp) }, "ps pub 3")?;
    assert_eq!(drp, 1);

    let (mut kind, mut lagged, mut buf, mut len, mut first) = (99_u32, 0_usize, [0_u8; 64], 0_usize, 0_u32);
    // SAFETY: first take reports Lagged(kind=1, lagged=1), then p2, then p3.
    check_ok(unsafe { mandrill_effect_pubsub_sub_take(rt, sub1, 0, &raw mut kind, &raw mut lagged, buf.as_mut_ptr(), buf.len(), &raw mut len) }, "ps lag")?;
    assert_eq!((kind, lagged), (1, 1));
    // SAFETY: take p2.
    check_ok(unsafe { mandrill_effect_pubsub_sub_take(rt, sub1, 0, &raw mut kind, &raw mut lagged, buf.as_mut_ptr(), buf.len(), &raw mut len) }, "ps item 2")?;
    assert_eq!((kind, buf.get(..len)), (0, Some(b"p2".as_slice())));
    // SAFETY: take p3.
    check_ok(unsafe { mandrill_effect_pubsub_sub_take(rt, sub1, 0, &raw mut kind, &raw mut lagged, buf.as_mut_ptr(), buf.len(), &raw mut len) }, "ps item 3")?;
    assert_eq!((kind, buf.get(..len)), (0, Some(b"p3".as_slice())));
    // SAFETY: subscribe_current snapshots retained p3.
    check_ok(unsafe { mandrill_effect_pubsub_subscribe_current(rt, ps_id, buf.as_mut_ptr(), buf.len(), &raw mut len, &raw mut sub2) }, "ps sub_curr")?;
    assert_eq!(buf.get(..len), Some(b"p3".as_slice()));
    // SAFETY: close sub2, shutdown pubsub Drain(0), observe End(2) on sub1, close & destroy.
    check_ok(unsafe { mandrill_effect_pubsub_sub_close(rt, sub2) }, "ps close sub2")?;
    // SAFETY: shutdown hub.
    check_ok(unsafe { mandrill_effect_pubsub_shutdown(rt, ps_id, 0, &raw mut first) }, "ps shutdown")?;
    assert_eq!(first, 1);
    // SAFETY: sub1 observes End(2).
    check_ok(unsafe { mandrill_effect_pubsub_sub_take(rt, sub1, 0, &raw mut kind, &raw mut lagged, buf.as_mut_ptr(), buf.len(), &raw mut len) }, "ps end")?;
    assert_eq!(kind, 2);
    // SAFETY: close sub1 and destroy hub.
    check_ok(unsafe { mandrill_effect_pubsub_sub_close(rt, sub1) }, "ps close sub1")?;
    // SAFETY: destroy pubsub.
    check_ok(unsafe { mandrill_effect_pubsub_destroy(rt, ps_id) }, "ps destroy")?;

    let (mut cb_id, mut cb_sub, mut cb_st) = (0_u64, 0_u64, 99_u32);
    // SAFETY: CallbackPubSub cap=1, DropNewest(0), contention=DropNewest(0).
    check_ok(unsafe { mandrill_effect_callback_pubsub_create(rt, 1, 0, 0, 0, 2, &raw mut cb_id) }, "cb create")?;
    // SAFETY: subscribe to CallbackPubSub.
    check_ok(unsafe { mandrill_effect_callback_pubsub_subscribe(rt, cb_id, &raw mut cb_sub) }, "cb sub")?;
    // SAFETY: first publish Accepted(0), second DroppedFull(1).
    check_ok(unsafe { mandrill_effect_callback_pubsub_try_publish(rt, cb_id, b"cb-1".as_ptr(), 4, &raw mut cb_st, &raw mut del, &raw mut drp) }, "cb pub 1")?;
    assert_eq!((cb_st, del, drp), (0, 1, 0));
    // SAFETY: second publish overflows cap=1 -> DroppedFull(1).
    check_ok(unsafe { mandrill_effect_callback_pubsub_try_publish(rt, cb_id, b"cb-2".as_ptr(), 4, &raw mut cb_st, &raw mut del, &raw mut drp) }, "cb pub 2")?;
    assert_eq!((cb_st, drp), (1, 1));
    // SAFETY: drain cb-1, close sub, destroy CallbackPubSub.
    check_ok(unsafe { mandrill_effect_pubsub_sub_take(rt, cb_sub, 0, &raw mut kind, &raw mut lagged, buf.as_mut_ptr(), buf.len(), &raw mut len) }, "cb take")?;
    assert_eq!((kind, buf.get(..len)), (0, Some(b"cb-1".as_slice())));
    // SAFETY: close cb_sub and destroy cb_id.
    check_ok(unsafe { mandrill_effect_pubsub_sub_close(rt, cb_sub) }, "cb sub close")?;
    // SAFETY: destroy CallbackPubSub.
    check_ok(unsafe { mandrill_effect_callback_pubsub_destroy(rt, cb_id) }, "cb destroy")?;

    let mut w_id = 0_u64;
    // SAFETY: PreparedWatch create, borrow, changed timeout, publish, changed ok, borrow, destroy.
    check_ok(unsafe { mandrill_effect_watch_create(rt, 2, 4, b"v0".as_ptr(), 2, &raw mut w_id) }, "w create")?;
    // SAFETY: borrow initial v0 (marks seen).
    check_ok(unsafe { mandrill_effect_watch_borrow(rt, w_id, buf.as_mut_ptr(), buf.len(), &raw mut len) }, "w borrow 0")?;
    assert_eq!(buf.get(..len), Some(b"v0".as_slice()));
    // SAFETY: changed(0) times out before next publish.
    assert_eq!(unsafe { mandrill_effect_watch_changed(rt, w_id, 0) }, MandrillStatus::Timeout.as_i32());
    // SAFETY: publish v1 and observe changed + borrow.
    check_ok(unsafe { mandrill_effect_watch_publish(rt, w_id, b"v1".as_ptr(), 2) }, "w pub 1")?;
    // SAFETY: changed succeeds immediately.
    check_ok(unsafe { mandrill_effect_watch_changed(rt, w_id, 100) }, "w changed")?;
    // SAFETY: borrow v1.
    check_ok(unsafe { mandrill_effect_watch_borrow(rt, w_id, buf.as_mut_ptr(), buf.len(), &raw mut len) }, "w borrow 1")?;
    assert_eq!(buf.get(..len), Some(b"v1".as_slice()));
    // SAFETY: destroy watch.
    check_ok(unsafe { mandrill_effect_watch_destroy(rt, w_id) }, "w destroy")
}

#[test]
fn phase_r10_prepared_queue_pubsub_and_watch() -> Result<(), String> {
    let rt = create_full_runtime()?;
    verify_r10_prepared_queues(rt)?;
    verify_r10_pubsub_callback_and_watch(rt)?;
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

// ---------------------------------------------------------------------------
// R10-5: PreparedSemaphore, PreparedGate, PreparedPartitionedSemaphore,
//        PreparedDeferred, PreparedLatch
// ---------------------------------------------------------------------------

fn verify_r10_semaphore_gate_and_part_sem(rt: *mut MandrillRuntime) -> Result<(), String> {
    let (mut sem_id, mut p1, mut p2, mut p_none) = (0_u64, 0_u64, 0_u64, 99_u64);
    let (mut avail, mut first) = (0_usize, 0_u32);
    // SAFETY: PreparedSemaphore cap=3, initial=1, waiters=4.
    check_ok(unsafe { mandrill_effect_semaphore_create(rt, 3, 1, 4, &raw mut sem_id) }, "sem create")?;
    // SAFETY: add 1 permit -> available == 2.
    check_ok(unsafe { mandrill_effect_semaphore_add_permits(rt, sem_id, 1) }, "sem add")?;
    // SAFETY: check available.
    check_ok(unsafe { mandrill_effect_semaphore_available(rt, sem_id, &raw mut avail) }, "sem avail 1")?;
    assert_eq!(avail, 2);
    // SAFETY: try_acquire 2 permits succeeds; next returns 0; acquire(0) times out.
    check_ok(unsafe { mandrill_effect_semaphore_try_acquire(rt, sem_id, 2, &raw mut p1) }, "sem try 1")?;
    assert!(p1 > 0);
    // SAFETY: unavailable try_acquire yields 0.
    check_ok(unsafe { mandrill_effect_semaphore_try_acquire(rt, sem_id, 1, &raw mut p_none) }, "sem try 0")?;
    assert_eq!(p_none, 0);
    // SAFETY: non-blocking acquire returns Timeout.
    assert_eq!(unsafe { mandrill_effect_semaphore_acquire(rt, sem_id, 1, 0, &raw mut p_none) }, MandrillStatus::Timeout.as_i32());
    // SAFETY: release p1, acquire 1, release p2, close, verify Closed, destroy.
    check_ok(unsafe { mandrill_effect_semaphore_permit_release(rt, p1) }, "sem rel p1")?;
    // SAFETY: acquire 1 permit with timeout.
    check_ok(unsafe { mandrill_effect_semaphore_acquire(rt, sem_id, 1, 100, &raw mut p2) }, "sem acq p2")?;
    assert!(p2 > 0);
    // SAFETY: release p2.
    check_ok(unsafe { mandrill_effect_semaphore_permit_release(rt, p2) }, "sem rel p2")?;
    // SAFETY: close semaphore.
    check_ok(unsafe { mandrill_effect_semaphore_close(rt, sem_id, &raw mut first) }, "sem close")?;
    assert_eq!(first, 1);
    // SAFETY: try_acquire after close returns Closed.
    assert_eq!(unsafe { mandrill_effect_semaphore_try_acquire(rt, sem_id, 1, &raw mut p_none) }, MandrillStatus::Closed.as_i32());
    // SAFETY: destroy semaphore.
    check_ok(unsafe { mandrill_effect_semaphore_destroy(rt, sem_id) }, "sem destroy")?;

    let (mut g_id, mut gp, mut gp2) = (0_u64, 0_u64, 0_u64);
    // SAFETY: PreparedGate create, enter, contended timeout, release, close, destroy.
    check_ok(unsafe { mandrill_effect_gate_create(rt, 4, &raw mut g_id) }, "gate create")?;
    // SAFETY: enter gate.
    check_ok(unsafe { mandrill_effect_gate_enter(rt, g_id, 100, &raw mut gp) }, "gate enter")?;
    assert!(gp > 0);
    // SAFETY: second enter times out while gate held.
    assert_eq!(unsafe { mandrill_effect_gate_enter(rt, g_id, 0, &raw mut gp2) }, MandrillStatus::Timeout.as_i32());
    // SAFETY: release gate permit, close, verify Closed, destroy.
    check_ok(unsafe { mandrill_effect_semaphore_permit_release(rt, gp) }, "gate rel")?;
    // SAFETY: close gate.
    check_ok(unsafe { mandrill_effect_gate_close(rt, g_id, &raw mut first) }, "gate close")?;
    assert_eq!(first, 1);
    // SAFETY: enter closed gate returns Closed.
    assert_eq!(unsafe { mandrill_effect_gate_enter(rt, g_id, 0, &raw mut gp2) }, MandrillStatus::Closed.as_i32());
    // SAFETY: destroy gate.
    check_ok(unsafe { mandrill_effect_gate_destroy(rt, g_id) }, "gate destroy")?;

    let (mut psem_id, mut pa, mut pb, mut pruned) = (0_u64, 0_u64, 0_u64, 0_usize);
    // SAFETY: PreparedPartitionedSemaphore cap=2, partitions=4, waiters=2.
    check_ok(unsafe { mandrill_effect_part_sem_create(rt, 2, 4, 2, &raw mut psem_id) }, "psem create")?;
    // SAFETY: acquire full partition A and 1 permit on partition B.
    check_ok(unsafe { mandrill_effect_part_sem_try_acquire(rt, psem_id, b"t-a".as_ptr(), 3, 2, &raw mut pa) }, "psem acq a")?;
    // SAFETY: partition A exhausted yields 0.
    check_ok(unsafe { mandrill_effect_part_sem_try_acquire(rt, psem_id, b"t-a".as_ptr(), 3, 1, &raw mut p_none) }, "psem acq a0")?;
    assert_eq!(p_none, 0);
    // SAFETY: independent partition B succeeds.
    check_ok(unsafe { mandrill_effect_part_sem_try_acquire(rt, psem_id, b"t-b".as_ptr(), 3, 1, &raw mut pb) }, "psem acq b")?;
    assert!(pa > 0 && pb > 0);
    // SAFETY: release A -> prune_idle prunes exactly 1 idle partition.
    check_ok(unsafe { mandrill_effect_semaphore_permit_release(rt, pa) }, "psem rel a")?;
    // SAFETY: prune idle partition A while B stays active.
    check_ok(unsafe { mandrill_effect_part_sem_prune_idle(rt, psem_id, &raw mut pruned) }, "psem prune 1")?;
    assert_eq!(pruned, 1);
    // SAFETY: release B, close, destroy.
    check_ok(unsafe { mandrill_effect_semaphore_permit_release(rt, pb) }, "psem rel b")?;
    // SAFETY: close partitioned semaphore.
    check_ok(unsafe { mandrill_effect_part_sem_close(rt, psem_id, &raw mut first) }, "psem close")?;
    assert_eq!(first, 1);
    // SAFETY: destroy partitioned semaphore.
    check_ok(unsafe { mandrill_effect_part_sem_destroy(rt, psem_id) }, "psem destroy")
}

fn verify_r10_deferred_and_latch(rt: *mut MandrillRuntime) -> Result<(), String> {
    let (mut d_id, mut ready, mut st, mut len) = (0_u64, 99_u32, 99_i32, 0_usize);
    let mut buf = [0_u8; 64];
    // SAFETY: create PreparedDeferred.
    check_ok(unsafe { mandrill_effect_deferred_create(rt, 4, &raw mut d_id) }, "def create")?;
    // SAFETY: try_take before publish reports ready==0.
    check_ok(unsafe { mandrill_effect_deferred_try_take(rt, d_id, &raw mut ready, &raw mut st, buf.as_mut_ptr(), buf.len(), &raw mut len) }, "def pending")?;
    assert_eq!(ready, 0);
    // SAFETY: publish once; duplicate publish returns Conflict.
    check_ok(unsafe { mandrill_effect_deferred_publish(rt, d_id, 0, b"def-ok".as_ptr(), 6) }, "def pub")?;
    // SAFETY: duplicate publish rejected.
    assert_eq!(unsafe { mandrill_effect_deferred_publish(rt, d_id, 0, b"dup".as_ptr(), 3) }, MandrillStatus::Conflict.as_i32());
    // SAFETY: wait (non-destructive via try_share) then try_take.
    check_ok(unsafe { mandrill_effect_deferred_wait(rt, d_id, 100, &raw mut st, buf.as_mut_ptr(), buf.len(), &raw mut len) }, "def wait")?;
    assert_eq!((st, buf.get(..len)), (0, Some(b"def-ok".as_slice())));
    // SAFETY: try_take consumes outcome.
    check_ok(unsafe { mandrill_effect_deferred_try_take(rt, d_id, &raw mut ready, &raw mut st, buf.as_mut_ptr(), buf.len(), &raw mut len) }, "def take")?;
    assert_eq!((ready, st, buf.get(..len)), (1, 0, Some(b"def-ok".as_slice())));
    // SAFETY: destroy deferred.
    check_ok(unsafe { mandrill_effect_deferred_destroy(rt, d_id) }, "def destroy")?;

    let (mut l_id, mut first) = (0_u64, 0_u32);
    // SAFETY: create PreparedLatch, verify closed timeout, open, wait ok, reset, timeout, destroy.
    check_ok(unsafe { mandrill_effect_latch_create(rt, 4, &raw mut l_id) }, "latch create")?;
    // SAFETY: closed latch times out on immediate poll.
    assert_eq!(unsafe { mandrill_effect_latch_wait(rt, l_id, 0) }, MandrillStatus::Timeout.as_i32());
    // SAFETY: open latch.
    check_ok(unsafe { mandrill_effect_latch_open(rt, l_id, &raw mut first) }, "latch open")?;
    assert_eq!(first, 1);
    // SAFETY: wait succeeds immediately when open.
    check_ok(unsafe { mandrill_effect_latch_wait(rt, l_id, 0) }, "latch wait open")?;
    // SAFETY: reset quiescent latch back to closed.
    check_ok(unsafe { mandrill_effect_latch_reset(rt, l_id) }, "latch reset")?;
    // SAFETY: reset latch times out again.
    assert_eq!(unsafe { mandrill_effect_latch_wait(rt, l_id, 0) }, MandrillStatus::Timeout.as_i32());
    // SAFETY: destroy latch.
    check_ok(unsafe { mandrill_effect_latch_destroy(rt, l_id) }, "latch destroy")
}

#[test]
fn phase_r10_semaphore_gate_part_sem_deferred_and_latch() -> Result<(), String> {
    let rt = create_full_runtime()?;
    verify_r10_semaphore_gate_and_part_sem(rt)?;
    verify_r10_deferred_and_latch(rt)?;
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

// ---------------------------------------------------------------------------
// R10-6: AtomicRef, SynchronizedRef, SubscriptionRef, Scoped Pool, Stream
// ---------------------------------------------------------------------------

fn verify_r10_refs(rt: *mut MandrillRuntime) -> Result<(), String> {
    let (mut ar_id, mut sr_id, mut sref_id, mut listener_id) = (0_u64, 0_u64, 0_u64, 0_u64);
    let (mut buf, mut len) = ([0_u8; 64], 0_usize);
    // SAFETY: PreparedAtomicRef create/get/set/swap/destroy.
    check_ok(unsafe { mandrill_effect_atomic_ref_create(rt, b"a0".as_ptr(), 2, &raw mut ar_id) }, "ar create")?;
    // SAFETY: set a1 then swap to a2 returning previous a1.
    check_ok(unsafe { mandrill_effect_atomic_ref_set(rt, ar_id, b"a1".as_ptr(), 2) }, "ar set")?;
    // SAFETY: swap a1 -> a2.
    check_ok(unsafe { mandrill_effect_atomic_ref_swap(rt, ar_id, b"a2".as_ptr(), 2, buf.as_mut_ptr(), buf.len(), &raw mut len) }, "ar swap")?;
    assert_eq!(buf.get(..len), Some(b"a1".as_slice()));
    // SAFETY: get confirms a2.
    check_ok(unsafe { mandrill_effect_atomic_ref_get(rt, ar_id, buf.as_mut_ptr(), buf.len(), &raw mut len) }, "ar get")?;
    assert_eq!(buf.get(..len), Some(b"a2".as_slice()));
    // SAFETY: destroy AtomicRef.
    check_ok(unsafe { mandrill_effect_atomic_ref_destroy(rt, ar_id) }, "ar destroy")?;

    // SAFETY: PreparedSynchronizedRef create/read/update/destroy.
    check_ok(unsafe { mandrill_effect_sync_ref_create(rt, 4, 2, b"s0".as_ptr(), 2, &raw mut sr_id) }, "sr create")?;
    // SAFETY: update s0 -> s1 returns previous s0.
    check_ok(unsafe { mandrill_effect_sync_ref_update(rt, sr_id, b"s1".as_ptr(), 2, 100, buf.as_mut_ptr(), buf.len(), &raw mut len) }, "sr upd")?;
    assert_eq!(buf.get(..len), Some(b"s0".as_slice()));
    // SAFETY: read confirms s1.
    check_ok(unsafe { mandrill_effect_sync_ref_read(rt, sr_id, buf.as_mut_ptr(), buf.len(), &raw mut len) }, "sr read")?;
    assert_eq!(buf.get(..len), Some(b"s1".as_slice()));
    // SAFETY: destroy SynchronizedRef.
    check_ok(unsafe { mandrill_effect_sync_ref_destroy(rt, sr_id) }, "sr destroy")?;

    // SAFETY: PreparedSubscriptionRef create/read/subscribe/set/sub_take/destroy.
    check_ok(unsafe { mandrill_effect_sub_ref_create(rt, 4, 2, 2, b"r0".as_ptr(), 2, &raw mut sref_id) }, "sref create")?;
    // SAFETY: read initial r0.
    check_ok(unsafe { mandrill_effect_sub_ref_read(rt, sref_id, buf.as_mut_ptr(), buf.len(), &raw mut len) }, "sref read")?;
    assert_eq!(buf.get(..len), Some(b"r0".as_slice()));
    // SAFETY: subscribe snapshots r0 and attaches live subscription.
    check_ok(unsafe { mandrill_effect_sub_ref_subscribe(rt, sref_id, buf.as_mut_ptr(), buf.len(), &raw mut len, &raw mut listener_id) }, "sref sub")?;
    assert_eq!(buf.get(..len), Some(b"r0".as_slice()));
    let (mut del, mut drp, mut kind, mut lag) = (0_usize, 0_usize, 99_u32, 0_usize);
    // SAFETY: set r1 publishes to subscriber.
    check_ok(unsafe { mandrill_effect_sub_ref_set(rt, sref_id, b"r1".as_ptr(), 2, 100, &raw mut del, &raw mut drp) }, "sref set")?;
    assert_eq!((del, drp), (1, 0));
    // SAFETY: subscriber receives r1.
    check_ok(unsafe { mandrill_effect_pubsub_sub_take(rt, listener_id, 100, &raw mut kind, &raw mut lag, buf.as_mut_ptr(), buf.len(), &raw mut len) }, "sref take")?;
    assert_eq!((kind, buf.get(..len)), (0, Some(b"r1".as_slice())));
    // SAFETY: close sub and destroy SubscriptionRef.
    check_ok(unsafe { mandrill_effect_pubsub_sub_close(rt, listener_id) }, "sref sub close")?;
    // SAFETY: destroy SubscriptionRef.
    check_ok(unsafe { mandrill_effect_sub_ref_destroy(rt, sref_id) }, "sref destroy")
}

fn verify_r10_pool_and_stream(rt: *mut MandrillRuntime) -> Result<(), String> {
    let (mut pool_id, mut l1, mut t1, mut l2, mut t2) = (0_u64, 0_u64, 0_u64, 0_u64, 0_u64);
    let (mut l3, mut t3, mut l4, mut t4) = (0_u64, 0_u64, 0_u64, 0_u64);
    // SAFETY: create scoped regional Pool (cap=2, idle_ttl=60s).
    check_ok(unsafe { mandrill_effect_pool_create(rt, 2, 60_000, &raw mut pool_id) }, "pool create")?;
    // SAFETY: acquire l1, release back to idle pool, re-acquire l2 -> same token t1.
    check_ok(unsafe { mandrill_effect_pool_acquire(rt, pool_id, &raw mut l1, &raw mut t1) }, "pool acq 1")?;
    // SAFETY: release l1 for reuse.
    check_ok(unsafe { mandrill_effect_pool_lease_release(rt, l1) }, "pool rel 1")?;
    // SAFETY: acquire reuses t1.
    check_ok(unsafe { mandrill_effect_pool_acquire(rt, pool_id, &raw mut l2, &raw mut t2) }, "pool acq 2")?;
    assert_eq!(t2, t1);
    // SAFETY: discard l2 permanently -> next acquire allocates fresh token != t1.
    check_ok(unsafe { mandrill_effect_pool_lease_discard(rt, l2) }, "pool discard 2")?;
    // SAFETY: acquire fresh token.
    check_ok(unsafe { mandrill_effect_pool_acquire(rt, pool_id, &raw mut l3, &raw mut t3) }, "pool acq 3")?;
    assert_ne!(t3, t1);
    // SAFETY: release l3, shutdown pool, verify acquire rejected, destroy.
    check_ok(unsafe { mandrill_effect_pool_lease_release(rt, l3) }, "pool rel 3")?;
    // SAFETY: shutdown pool.
    check_ok(unsafe { mandrill_effect_pool_shutdown(rt, pool_id) }, "pool shutdown")?;
    // SAFETY: acquire after shutdown returns Closed.
    assert_eq!(unsafe { mandrill_effect_pool_acquire(rt, pool_id, &raw mut l4, &raw mut t4) }, MandrillStatus::Closed.as_i32());
    // SAFETY: destroy pool.
    check_ok(unsafe { mandrill_effect_pool_destroy(rt, pool_id) }, "pool destroy")?;

    let chunks = [bs(b"hello "), bs(b"regional "), bs(b"stream!")];
    let (mut buf, mut len) = ([0_u8; 128], 0_usize);
    // SAFETY: PreparedStream rechunk(batch_size=4) + fold.
    check_ok(
        unsafe { mandrill_effect_stream_rechunk_and_fold(rt, chunks.as_ptr(), chunks.len(), 4, buf.as_mut_ptr(), buf.len(), &raw mut len) },
        "stream rechunk_and_fold",
    )?;
    assert_eq!(buf.get(..len), Some(b"hello regional stream!".as_slice()));
    Ok(())
}

#[test]
fn phase_r10_refs_scoped_pool_and_prepared_stream() -> Result<(), String> {
    let rt = create_full_runtime()?;
    verify_r10_refs(rt)?;
    verify_r10_pool_and_stream(rt)?;
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

// ---------------------------------------------------------------------------
// R10-7: Outbound HttpTransport (traceparent, settle, loopback) & WebSocket
// ---------------------------------------------------------------------------

struct UnpackedPendingHttp {
    method: String,
    url: String,
    headers: Vec<(String, String)>,
    body: Vec<u8>,
    synth_req_id: u64,
}

fn unpack_r10_pending_http(bytes: &[u8]) -> Result<UnpackedPendingHttp, String> {
    let mut pos = 0_usize;
    let method = read_packed_str(bytes, &mut pos)?;
    let url = read_packed_str(bytes, &mut pos)?;
    let hdr_count = usize::try_from(read_packed_u32(bytes, &mut pos)?)
        .map_err(|_| String::from("hdr_count overflow"))?;
    let mut headers = Vec::with_capacity(hdr_count);
    for _ in 0..hdr_count {
        let k = read_packed_str(bytes, &mut pos)?;
        let v = read_packed_str(bytes, &mut pos)?;
        headers.push((k, v));
    }
    let body_len = usize::try_from(read_packed_u32(bytes, &mut pos)?)
        .map_err(|_| String::from("body_len overflow"))?;
    let body_end = pos
        .checked_add(body_len)
        .ok_or_else(|| String::from("body end overflow"))?;
    let body = bytes
        .get(pos..body_end)
        .ok_or_else(|| String::from("truncated pending body"))?
        .to_vec();
    pos = body_end;
    let id_end = pos
        .checked_add(8)
        .ok_or_else(|| String::from("synth_req_id overflow"))?;
    let id_arr: [u8; 8] = bytes
        .get(pos..id_end)
        .and_then(|s| s.try_into().ok())
        .ok_or_else(|| String::from("truncated synth_req_id"))?;
    assert_eq!(id_end, bytes.len());
    Ok(UnpackedPendingHttp {
        method,
        url,
        headers,
        body,
        synth_req_id: u64::from_le_bytes(id_arr),
    })
}

fn verify_r10_http_transport_cl_settle(rt: *mut MandrillRuntime) -> Result<(), String> {
    let parent_tp = "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01";
    let span_spec = MandrillOtelSpanSpec {
        name: bs_str("r10.http.client"),
        traceparent: bs_str(parent_tp),
        span_kind: 2,
        log_level: 2,
    };
    let (mut span_h, mut t_hi, mut t_lo, mut s_id) = (0_u64, 0_u64, 0_u64, 0_u64);
    // SAFETY: start active span so PropagatingTransport injects W3C traceparent.
    check_ok(unsafe { mandrill_otel_span_start(rt, &raw const span_spec, &raw mut span_h, &raw mut t_hi, &raw mut t_lo, &raw mut s_id) }, "span start")?;
    let (mut tp_buf, mut tp_len) = ([0_u8; 64], 0_usize);
    // SAFETY: read active span traceparent.
    check_ok(unsafe { mandrill_otel_span_traceparent(rt, span_h, tp_buf.as_mut_ptr(), tp_buf.len(), &raw mut tp_len) }, "span tp")?;
    let expected_tp = slice_utf8(&tp_buf, tp_len)?;

    let req_hdrs = [header_pair("x-req", "r10")];
    let req = MandrillHttpClientRequest {
        method: bs_str("POST"),
        url: bs_str("https://api.example.test/v1/orders"),
        headers_ptr: req_hdrs.as_ptr(),
        header_count: 1,
        timeout_ms: 5_000,
        body: bs(b"{\"item\":\"latte\"}"),
    };
    // SAFETY: submit outbound request through PropagatingTransport.
    check_ok(unsafe { mandrill_effect_http_client_submit(rt, 1701, &raw const req, 4096) }, "http submit")?;
    let (mut p_buf, mut p_len) = ([0_u8; 1024], 0_usize);
    // SAFETY: inspect pending request and verify injected W3C traceparent.
    check_ok(unsafe { mandrill_effect_http_transport_pending_inspect(rt, 1701, p_buf.as_mut_ptr(), p_buf.len(), &raw mut p_len) }, "http inspect")?;
    let pending = unpack_r10_pending_http(p_buf.get(..p_len).ok_or_else(|| String::from("pending slice"))?)?;
    assert_eq!((pending.method.as_str(), pending.url.as_str(), pending.synth_req_id), ("POST", "https://api.example.test/v1/orders", 0));
    assert_eq!(pending.body.as_slice(), b"{\"item\":\"latte\"}");
    let injected_tp = pending
        .headers
        .iter()
        .find(|(k, _)| k.eq_ignore_ascii_case("traceparent"))
        .map(|(_, v)| v.as_str());
    assert_eq!(injected_tp, Some(expected_tp.as_str()));

    let resp_hdrs = [header_pair("x-settled", "yes")];
    // SAFETY: settle pending op with 201 Created.
    check_ok(unsafe { mandrill_effect_http_transport_settle_pending(rt, 1701, 201, resp_hdrs.as_ptr(), resp_hdrs.len(), b"created-ok".as_ptr(), 10) }, "http settle")?;
    let ev = wait_one_event(rt)?;
    assert_eq!((ev.kind, ev.status, ev.op_id, ev.aux_id), (MandrillEventKind::HttpClientComplete as u32, MandrillStatus::Ok.as_i32(), 1701, 201));

    let (mut st, mut h_buf, mut h_len, mut b_buf, mut b_len) = (0_u16, [0_u8; 512], 0_usize, [0_u8; 256], 0_usize);
    // SAFETY: take settled response and release handle.
    check_ok(
        unsafe {
            mandrill_effect_http_client_take_response(
                rt, ev.resource_id, &raw mut st, h_buf.as_mut_ptr(), h_buf.len(), &raw mut h_len, b_buf.as_mut_ptr(), b_buf.len(), &raw mut b_len,
            )
        },
        "http take",
    )?;
    assert_eq!(st, 201);
    assert!(slice_utf8(&h_buf, h_len)?.contains("x-settled: yes"));
    assert_eq!(b_buf.get(..b_len), Some(b"created-ok".as_slice()));
    // SAFETY: release response handle and end span.
    check_ok(unsafe { mandrill_effect_http_client_release(rt, ev.resource_id) }, "http release")?;
    // SAFETY: end span so zero handles remain unsettled.
    check_ok(unsafe { mandrill_otel_span_end(rt, span_h, MandrillStatus::Ok.as_i32()) }, "span end")
}

fn verify_r10_http_transport_loopback(rt: *mut MandrillRuntime) -> Result<(), String> {
    let route = MandrillRouteSpec {
        route_id: 170,
        flags: 0,
        name: bs_str("r10_loopback"),
        pattern: bs_str("/r10/loopback"),
        method: bs_str("GET"),
    };
    // SAFETY: register loopback route.
    check_ok(unsafe { mandrill_server_register_route(rt, &raw const route) }, "reg loopback route")?;
    let req = MandrillHttpClientRequest {
        method: bs_str("GET"),
        url: bs_str("http://loopback/r10/loopback?k=v"),
        headers_ptr: core::ptr::null(),
        header_count: 0,
        timeout_ms: 5_000,
        body: bs(&[]),
    };
    // SAFETY: submit loopback HTTP request.
    check_ok(unsafe { mandrill_effect_http_client_submit(rt, 1702, &raw const req, 4096) }, "lb submit")?;
    let (mut p_buf, mut p_len) = ([0_u8; 1024], 0_usize);
    // SAFETY: inspect pending loopback op to obtain synth_req_id.
    check_ok(unsafe { mandrill_effect_http_transport_pending_inspect(rt, 1702, p_buf.as_mut_ptr(), p_buf.len(), &raw mut p_len) }, "lb inspect")?;
    let pending = unpack_r10_pending_http(p_buf.get(..p_len).ok_or_else(|| String::from("lb slice"))?)?;
    assert!(pending.synth_req_id > 0);

    let req_ev = wait_one_event(rt)?;
    assert_eq!((req_ev.kind, req_ev.resource_id), (MandrillEventKind::HttpRequest as u32, pending.synth_req_id));
    let resp_head = MandrillHttpResponseHead {
        status_code: 200,
        flags: 0,
        header_count: 0,
        headers_ptr: core::ptr::null(),
        content_type: bs_str("text/plain"),
    };
    // SAFETY: respond to synthetic request then complete loopback op.
    check_ok(unsafe { mandrill_http_respond_bytes(rt, pending.synth_req_id, &raw const resp_head, b"lb-echo".as_ptr(), 7) }, "lb respond")?;
    // SAFETY: settle loopback op from synthetic response.
    check_ok(unsafe { mandrill_effect_http_transport_complete_loopback(rt, 1702) }, "lb complete")?;
    let done_ev = wait_one_event(rt)?;
    assert_eq!((done_ev.kind, done_ev.status, done_ev.op_id, done_ev.aux_id), (MandrillEventKind::HttpClientComplete as u32, MandrillStatus::Ok.as_i32(), 1702, 200));

    let (mut st, mut h_buf, mut h_len, mut b_buf, mut b_len) = (0_u16, [0_u8; 512], 0_usize, [0_u8; 256], 0_usize);
    // SAFETY: take loopback response and release.
    check_ok(
        unsafe {
            mandrill_effect_http_client_take_response(
                rt, done_ev.resource_id, &raw mut st, h_buf.as_mut_ptr(), h_buf.len(), &raw mut h_len, b_buf.as_mut_ptr(), b_buf.len(), &raw mut b_len,
            )
        },
        "lb take",
    )?;
    assert_eq!((st, b_buf.get(..b_len)), (200, Some(b"lb-echo".as_slice())));
    // SAFETY: release loopback response handle.
    check_ok(unsafe { mandrill_effect_http_client_release(rt, done_ev.resource_id) }, "lb release")
}

fn verify_r10_ws_transport(rt: *mut MandrillRuntime) -> Result<(), String> {
    let protos = [bs_str("mandrill.v1"), bs_str("chat")];
    let uri = "ws://loopback/r10/ws";
    let mut conn_id = 0_u64;
    // SAFETY: connect loopback WS client with subprotocols.
    check_ok(
        unsafe { mandrill_effect_ws_client_connect(rt, 1703, uri.as_ptr(), uri.len(), protos.as_ptr(), protos.len(), 4096, 4096, 2_000, &raw mut conn_id) },
        "ws connect",
    )?;
    let open_ev = wait_one_event(rt)?;
    assert_eq!((open_ev.kind, open_ev.op_id, open_ev.resource_id, open_ev.aux_id), (MandrillEventKind::WsClientEvent as u32, 1703, conn_id, 1));

    let (mut has_p, mut buf, mut len, mut kind, mut close_code) = (0_u32, [0_u8; 128], 0_usize, 99_u32, 0_u16);
    // SAFETY: verify negotiated subprotocol.
    check_ok(unsafe { mandrill_effect_ws_client_subprotocol(rt, conn_id, &raw mut has_p, buf.as_mut_ptr(), buf.len(), &raw mut len) }, "ws subproto")?;
    assert_eq!((has_p, slice_utf8(&buf, len)?.as_str()), (1, "mandrill.v1"));

    // SAFETY: loopback text + binary echo.
    check_ok(unsafe { mandrill_effect_ws_client_send(rt, conn_id, 0, b"hi-ws".as_ptr(), 5) }, "ws send text")?;
    // SAFETY: recv echoed text.
    check_ok(unsafe { mandrill_effect_ws_client_recv(rt, conn_id, 1_000, &raw mut kind, &raw mut close_code, buf.as_mut_ptr(), buf.len(), &raw mut len) }, "ws recv text")?;
    assert_eq!((kind, buf.get(..len)), (0, Some(b"hi-ws".as_slice())));
    // SAFETY: send binary frame.
    check_ok(unsafe { mandrill_effect_ws_client_send(rt, conn_id, 1, b"\x01\x02\x03".as_ptr(), 3) }, "ws send bin")?;
    // SAFETY: recv echoed binary.
    check_ok(unsafe { mandrill_effect_ws_client_recv(rt, conn_id, 1_000, &raw mut kind, &raw mut close_code, buf.as_mut_ptr(), buf.len(), &raw mut len) }, "ws recv bin")?;
    assert_eq!((kind, buf.get(..len)), (1, Some(b"\x01\x02\x03".as_slice())));

    // SAFETY: peer_push fragmented text (Text is_end=0 + Continuation is_end=1) + lossless 2-phase recv.
    check_ok(unsafe { mandrill_effect_ws_client_peer_push(rt, conn_id, 0, 0, 0, b"part1-".as_ptr(), 6) }, "ws push frag1")?;
    // SAFETY: push final continuation fragment.
    check_ok(unsafe { mandrill_effect_ws_client_peer_push(rt, conn_id, 2, 1, 0, b"part2".as_ptr(), 5) }, "ws push frag2")?;
    let mut tiny = [0_u8; 3];
    // SAFETY: undersized recv returns MemoryUnderbudget with exact length 11.
    assert_eq!(
        unsafe { mandrill_effect_ws_client_recv(rt, conn_id, 1_000, &raw mut kind, &raw mut close_code, tiny.as_mut_ptr(), tiny.len(), &raw mut len) },
        MandrillStatus::MemoryUnderbudget.as_i32()
    );
    assert_eq!(len, 11);
    // SAFETY: retry recv with full buffer receives reassembled message.
    check_ok(unsafe { mandrill_effect_ws_client_recv(rt, conn_id, 1_000, &raw mut kind, &raw mut close_code, buf.as_mut_ptr(), buf.len(), &raw mut len) }, "ws recv frag")?;
    assert_eq!((kind, buf.get(..len)), (0, Some(b"part1-part2".as_slice())));

    // SAFETY: graceful close + release + drain WsClientEvent(aux_id=0).
    check_ok(unsafe { mandrill_effect_ws_client_close(rt, conn_id, 1000, b"bye".as_ptr(), 3) }, "ws close")?;
    // SAFETY: release connection.
    check_ok(unsafe { mandrill_effect_ws_client_release(rt, conn_id) }, "ws release")?;
    let rel_ev = wait_one_event(rt)?;
    assert_eq!((rel_ev.kind, rel_ev.resource_id, rel_ev.aux_id), (MandrillEventKind::WsClientEvent as u32, conn_id, 0));

    let peer_uri = "wss://peer.example.test/ws";
    let mut conn2 = 0_u64;
    // SAFETY: non-loopback WS client verifies peer Close frame delivery.
    check_ok(unsafe { mandrill_effect_ws_client_connect(rt, 1704, peer_uri.as_ptr(), peer_uri.len(), core::ptr::null(), 0, 4096, 4096, 2_000, &raw mut conn2) }, "ws connect 2")?;
    let _ = wait_one_event(rt)?;
    // SAFETY: push peer Close(1001, "away").
    check_ok(unsafe { mandrill_effect_ws_client_peer_push(rt, conn2, 3, 1, 1001, b"away".as_ptr(), 4) }, "ws push close")?;
    // SAFETY: recv observes Closed(kind=2, code=1001, "away").
    check_ok(unsafe { mandrill_effect_ws_client_recv(rt, conn2, 1_000, &raw mut kind, &raw mut close_code, buf.as_mut_ptr(), buf.len(), &raw mut len) }, "ws recv close")?;
    assert_eq!((kind, close_code, slice_utf8(&buf, len)?.as_str()), (2, 1001, "away"));
    // SAFETY: release second WS connection and drain close event.
    check_ok(unsafe { mandrill_effect_ws_client_release(rt, conn2) }, "ws release 2")?;
    let _ = wait_one_event(rt)?;
    Ok(())
}

#[test]
fn phase_r10_http_and_websocket_transports() -> Result<(), String> {
    let rt = create_full_runtime()?;
    verify_r10_http_transport_cl_settle(rt)?;
    verify_r10_http_transport_loopback(rt)?;
    verify_r10_ws_transport(rt)?;
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

#[test]
fn phase_r11_server_config_ws_options_and_status_validators() -> Result<(), String> {
    let rt = create_full_runtime()?;
    let mut cfg = MandrillServerConfig::defaults();
    cfg.protocols = 2;
    cfg.has_http1_limits = 1;
    cfg.http1_max_headers = 64;
    cfg.http1_read_buffer_bytes = 16_384;
    cfg.has_overload_reply = 1;
    cfg.overload_status = 503;
    cfg.overload_body_preset = 0;
    cfg.has_request_queue = 1;
    cfg.queue_capacity = 16;
    cfg.queue_waiters = 8;
    cfg.queue_wait_ms = 500;
    // SAFETY: live runtime and valid config struct.
    check_ok(unsafe { mandrill_server_configure(rt, &raw const cfg) }, "configure valid")?;
    let mut current = MandrillServerConfig::defaults();
    // SAFETY: live runtime and valid out_config pointer.
    check_ok(unsafe { mandrill_server_current_config(rt, &raw mut current) }, "current_config")?;
    assert_eq!((current.http1_max_headers, current.http1_read_buffer_bytes), (64, 16_384));
    assert_eq!((current.queue_capacity, current.queue_wait_ms), (16, 500));

    let mut bad = cfg;
    bad.protocols = 1; // HTTP/2 only with HTTP/1 limits
    // SAFETY: live runtime and invalid config must be rejected.
    assert_ne!(unsafe { mandrill_server_configure(rt, &raw const bad) }, MandrillStatus::Ok.as_i32());
    let mut bad = cfg;
    bad.http1_read_buffer_bytes = 4096; // < 8192
    assert_ne!(unsafe { mandrill_server_configure(rt, &raw const bad) }, MandrillStatus::Ok.as_i32());
    let mut bad = MandrillServerConfig::defaults();
    bad.has_http2_limits = 1;
    bad.http2_max_frame_bytes = 1024; // invalid HTTP/2 frame size
    assert_ne!(unsafe { mandrill_server_configure(rt, &raw const bad) }, MandrillStatus::Ok.as_i32());
    let mut bad = cfg;
    bad.overload_status = 204; // invalid BodyStatus
    assert_ne!(unsafe { mandrill_server_configure(rt, &raw const bad) }, MandrillStatus::Ok.as_i32());
    let mut bad = cfg;
    bad.queue_wait_ms = 0; // invalid queue wait
    assert_ne!(unsafe { mandrill_server_configure(rt, &raw const bad) }, MandrillStatus::Ok.as_i32());

    let protos = [bs_str("mandrill.v1")];
    let mut ws = MandrillWsOptions::defaults();
    ws.protocols_ptr = protos.as_ptr();
    ws.protocol_count = 1;
    // SAFETY: valid ws options and subprotocol slice.
    check_ok(unsafe { mandrill_server_configure_ws_options(rt, &raw const ws) }, "ws opts valid")?;
    let mut bad_ws = ws;
    bad_ws.max_write_buffer_bytes = bad_ws.write_buffer_bytes;
    assert_ne!(unsafe { mandrill_server_configure_ws_options(rt, &raw const bad_ws) }, MandrillStatus::Ok.as_i32());
    let bad_protos = [bs_str("bad proto")];
    let mut bad_ws = ws;
    bad_ws.protocols_ptr = bad_protos.as_ptr();
    assert_ne!(unsafe { mandrill_server_configure_ws_options(rt, &raw const bad_ws) }, MandrillStatus::Ok.as_i32());

    let mp = MandrillMultipartPolicy {
        body_bytes: 65_536, part_bytes: 32_768, header_bytes: 4096,
        max_headers: 16, parts: 8, field_bytes: 16_384, memory_bytes: 65_536,
    };
    let sp = MandrillSsePolicy { frame_bytes: 4096, cursor_bytes: 128 };
    // SAFETY: valid multipart and SSE policy structs.
    check_ok(unsafe { mandrill_server_configure_multipart_policy(rt, &raw const mp) }, "mp policy")?;
    check_ok(unsafe { mandrill_server_configure_sse_policy(rt, &raw const sp) }, "sse policy")?;

    assert_eq!(mandrill_server_validate_status(0, 200), MandrillStatus::Ok.as_i32());
    assert_ne!(mandrill_server_validate_status(0, 204), MandrillStatus::Ok.as_i32());
    assert_eq!(mandrill_server_validate_status(1, 422), MandrillStatus::Ok.as_i32());
    assert_ne!(mandrill_server_validate_status(1, 200), MandrillStatus::Ok.as_i32());
    assert_eq!(mandrill_server_validate_status(2, 303), MandrillStatus::Ok.as_i32());
    assert_ne!(mandrill_server_validate_status(2, 200), MandrillStatus::Ok.as_i32());
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

fn verify_r11_validators_and_representations() -> Result<(), String> {
    let (etag, lm) = ("\"abc\"", 1_700_000_000_i64);
    let (mut dec, mut st, mut hbuf, mut hlen) = (0_u32, 0_u16, [0_u8; 512], 0_usize);
    let if_match_fail = [header_pair("if-match", "\"other\"")];
    // SAFETY: valid slices and output pointers.
    check_ok(
        unsafe {
            mandrill_server_evaluate_validators(
                b"PUT".as_ptr(), 3, 1, etag.as_ptr(), etag.len(), 1, lm,
                if_match_fail.as_ptr(), if_match_fail.len(),
                &raw mut dec, &raw mut st, hbuf.as_mut_ptr(), hbuf.len(), &raw mut hlen,
            )
        },
        "if-match 412",
    )?;
    assert_eq!((dec, st), (2, 412));

    let inm = [header_pair("if-none-match", "\"abc\"")];
    // SAFETY: valid slices and output pointers.
    check_ok(
        unsafe {
            mandrill_server_evaluate_validators(
                b"GET".as_ptr(), 3, 1, etag.as_ptr(), etag.len(), 1, lm,
                inm.as_ptr(), inm.len(),
                &raw mut dec, &raw mut st, hbuf.as_mut_ptr(), hbuf.len(), &raw mut hlen,
            )
        },
        "if-none-match 304",
    )?;
    assert_eq!((dec, st), (1, 304));
    // SAFETY: PUT with matching If-None-Match yields 412.
    check_ok(
        unsafe {
            mandrill_server_evaluate_validators(
                b"PUT".as_ptr(), 3, 1, etag.as_ptr(), etag.len(), 1, lm,
                inm.as_ptr(), inm.len(),
                &raw mut dec, &raw mut st, hbuf.as_mut_ptr(), hbuf.len(), &raw mut hlen,
            )
        },
        "if-none-match put 412",
    )?;
    assert_eq!((dec, st), (2, 412));

    let offers = [header_pair("application/json", "en"), header_pair("text/html", "fr")];
    let req_h = [header_pair("accept", "text/html"), header_pair("accept-language", "fr")];
    let (mut matched, mut idx, mut sup) = (0_u32, 0_usize, 0_u32);
    let (mut ctb, mut ctl, mut lgb, mut lgl) = ([0_u8; 64], 0_usize, [0_u8; 32], 0_usize);
    // SAFETY: valid slices and output pointers.
    check_ok(
        unsafe {
            mandrill_server_negotiate_representation(
                b"HEAD".as_ptr(), 4, offers.as_ptr(), offers.len(), req_h.as_ptr(), req_h.len(),
                &raw mut matched, &raw mut idx, &raw mut sup,
                ctb.as_mut_ptr(), ctb.len(), &raw mut ctl, lgb.as_mut_ptr(), lgb.len(), &raw mut lgl,
            )
        },
        "negotiate head",
    )?;
    assert_eq!((matched, idx, sup), (1, 1, 1));
    assert_eq!((slice_utf8(&ctb, ctl)?.as_str(), slice_utf8(&lgb, lgl)?.as_str()), ("text/html", "fr"));
    let bad_h = [header_pair("accept", "application/xml")];
    // SAFETY: valid slices yielding 406 unmatched.
    check_ok(
        unsafe {
            mandrill_server_negotiate_representation(
                b"GET".as_ptr(), 3, offers.as_ptr(), offers.len(), bad_h.as_ptr(), bad_h.len(),
                &raw mut matched, &raw mut idx, &raw mut sup,
                ctb.as_mut_ptr(), ctb.len(), &raw mut ctl, lgb.as_mut_ptr(), lgb.len(), &raw mut lgl,
            )
        },
        "negotiate 406",
    )?;
    assert_eq!(matched, 0);
    Ok(())
}

#[test]
fn phase_r11_validators_representations_sse_problems_cookies_and_ranges() -> Result<(), String> {
    verify_r11_validators_and_representations()?;
    let sp = MandrillSsePolicy { frame_bytes: 1024, cursor_bytes: 64 };
    let (mut buf, mut len, mut found) = ([0_u8; 1024], 0_usize, 0_u32);
    // SAFETY: valid SSE policy and slices.
    check_ok(
        unsafe {
            mandrill_server_encode_sse_record(
                &raw const sp, 1, b"tick".as_ptr(), 4, 1, b"42".as_ptr(), 2,
                1, 1500, b"hello".as_ptr(), 5, buf.as_mut_ptr(), buf.len(), &raw mut len,
            )
        },
        "encode_sse_record",
    )?;
    assert!(slice_utf8(&buf, len)?.contains("id: 42"));
    let sse_h = [header_pair("last-event-id", "42")];
    // SAFETY: valid SSE cursor extraction.
    check_ok(
        unsafe {
            mandrill_server_extract_sse_cursor(
                &raw const sp, sse_h.as_ptr(), sse_h.len(),
                &raw mut found, buf.as_mut_ptr(), buf.len(), &raw mut len,
            )
        },
        "extract_sse_cursor",
    )?;
    assert_eq!((found, slice_utf8(&buf, len)?.as_str()), (1, "42"));

    // SAFETY: valid HTTP problem and validation problem JSON formatting.
    check_ok(
        unsafe {
            mandrill_server_format_http_problem(
                404, b"https://example.test/not-found".as_ptr(), 30, b"Not Found".as_ptr(), 9,
                1, b"missing".as_ptr(), 7, 1, b"/items/1".as_ptr(), 8,
                buf.as_mut_ptr(), buf.len(), &raw mut len,
            )
        },
        "format_http_problem",
    )?;
    assert!(slice_utf8(&buf, len)?.contains("\"status\":404"));
    let errs = [header_pair("email", "invalid")];
    check_ok(
        unsafe {
            mandrill_server_format_validation_problem(
                422, b"Bad Input".as_ptr(), 9, errs.as_ptr(), errs.len(),
                buf.as_mut_ptr(), buf.len(), &raw mut len,
            )
        },
        "format_validation_problem",
    )?;
    assert!(slice_utf8(&buf, len)?.contains("\"email\""));

    let cookie = "sid=abc; Path=/; HttpOnly";
    // SAFETY: valid set-cookie validation and deletion cookie formatting.
    check_ok(
        unsafe { mandrill_server_validate_set_cookie(cookie.as_ptr(), cookie.len(), buf.as_mut_ptr(), buf.len(), &raw mut len) },
        "validate_set_cookie",
    )?;
    check_ok(
        unsafe {
            mandrill_server_format_deletion_cookie(
                b"sid".as_ptr(), 3, b"/".as_ptr(), 1, 0, core::ptr::null(), 0,
                1, 1, 1, b"Lax".as_ptr(), 3, buf.as_mut_ptr(), buf.len(), &raw mut len,
            )
        },
        "format_deletion_cookie",
    )?;
    assert!(slice_utf8(&buf, len)?.contains("Max-Age=0"));

    let (mut kind, mut start, mut end) = (99_u32, 0_u64, 0_u64);
    // SAFETY: Full, Partial (206), and Unsatisfiable (416) byte-range checks.
    check_ok(unsafe { mandrill_server_resolve_byte_range(0, core::ptr::null(), 0, 0, core::ptr::null(), 0, 0, core::ptr::null(), 0, 0, 0, 100, &raw mut kind, &raw mut start, &raw mut end, buf.as_mut_ptr(), buf.len(), &raw mut len) }, "range full")?;
    assert_eq!(kind, 0);
    check_ok(unsafe { mandrill_server_resolve_byte_range(1, b"bytes=2-5".as_ptr(), 9, 0, core::ptr::null(), 0, 0, core::ptr::null(), 0, 0, 0, 100, &raw mut kind, &raw mut start, &raw mut end, buf.as_mut_ptr(), buf.len(), &raw mut len) }, "range 206")?;
    assert_eq!((kind, start, end, slice_utf8(&buf, len)?.as_str()), (1, 2, 5, "bytes 2-5/100"));
    check_ok(unsafe { mandrill_server_resolve_byte_range(1, b"bytes=200-300".as_ptr(), 13, 0, core::ptr::null(), 0, 0, core::ptr::null(), 0, 0, 0, 100, &raw mut kind, &raw mut start, &raw mut end, buf.as_mut_ptr(), buf.len(), &raw mut len) }, "range 416")?;
    assert_eq!(kind, 2);
    Ok(())
}

#[test]
fn phase_r11_multipart_and_synthetic_router_parity_with_preconditions_and_on_exit() -> Result<(), String> {
    let rt = create_full_runtime()?;
    let mp = MandrillMultipartPolicy {
        body_bytes: 1024, part_bytes: 512, header_bytes: 256,
        max_headers: 8, parts: 4, field_bytes: 256, memory_bytes: 1024,
    };
    let ct = "multipart/form-data; boundary=BND";
    let body = "--BND\r\nContent-Disposition: form-data; name=\"k\"\r\n\r\nval\r\n--BND--\r\n";
    let (mut buf, mut len) = ([0_u8; 512], 0_usize);
    // SAFETY: valid multipart payload and policy.
    check_ok(
        unsafe { mandrill_server_parse_multipart(rt, &raw const mp, ct.as_ptr(), ct.len(), body.as_ptr(), body.len(), buf.as_mut_ptr(), buf.len(), &raw mut len) },
        "parse_multipart valid",
    )?;
    let count_bytes: [u8; 4] = buf.get(..4).ok_or_else(|| String::from("mp len"))?.try_into().map_err(|_| String::from("mp bytes"))?;
    assert_eq!(u32::from_le_bytes(count_bytes), 1);
    let tiny = MandrillMultipartPolicy { body_bytes: 8, ..mp };
    // SAFETY: oversize multipart body must be rejected.
    assert_ne!(
        unsafe { mandrill_server_parse_multipart(rt, &raw const tiny, ct.as_ptr(), ct.len(), body.as_ptr(), body.len(), buf.as_mut_ptr(), buf.len(), &raw mut len) },
        MandrillStatus::Ok.as_i32()
    );

    let route = MandrillRouteSpec {
        route_id: 1101,
        name: bs_str("r11-item"),
        method: bs_str("GET"),
        pattern: bs_str("/r11/item"),
        flags: 0,
    };
    // SAFETY: valid route registration and validator binding.
    check_ok(unsafe { mandrill_server_register_route(rt, &raw const route) }, "reg r11 route")?;
    check_ok(unsafe { mandrill_server_register_route_validators(rt, 1101, 1, b"\"v1\"".as_ptr(), 4, 0, 0) }, "reg validators")?;

    let mut req_id = 0_u64;
    // Wrong method -> 405 Allow: GET, HEAD
    let rc_405 = unsafe { mandrill_server_inject_synthetic_request(rt, b"DELETE".as_ptr(), 6, b"/r11/item".as_ptr(), 9, core::ptr::null(), 0, core::ptr::null(), 0, core::ptr::null(), 0, &raw mut req_id) };
    check_ok(rc_405, "inject 405")?;
    let (mut st, mut hbuf, mut hlen, mut body_buf, mut blen) = (0_u16, [0_u8; 512], 0_usize, [0_u8; 128], 0_usize);
    check_ok(unsafe { mandrill_server_read_synthetic_response(rt, req_id, &raw mut st, hbuf.as_mut_ptr(), hbuf.len(), &raw mut hlen, body_buf.as_mut_ptr(), body_buf.len(), &raw mut blen) }, "read 405")?;
    assert_eq!(st, 405);
    assert!(slice_utf8(&hbuf, hlen)?.to_ascii_lowercase().contains("allow:"));

    // Preconditions 304 short-circuit via If-None-Match
    let inm = [header_pair("if-none-match", "\"v1\"")];
    check_ok(unsafe { mandrill_server_inject_synthetic_request(rt, b"GET".as_ptr(), 3, b"/r11/item".as_ptr(), 9, core::ptr::null(), 0, inm.as_ptr(), inm.len(), core::ptr::null(), 0, &raw mut req_id) }, "inject 304")?;
    check_ok(unsafe { mandrill_server_read_synthetic_response(rt, req_id, &raw mut st, hbuf.as_mut_ptr(), hbuf.len(), &raw mut hlen, body_buf.as_mut_ptr(), body_buf.len(), &raw mut blen) }, "read 304")?;
    assert_eq!(st, 304);

    // HEAD-over-GET body suppression
    check_ok(unsafe { mandrill_server_inject_synthetic_request(rt, b"HEAD".as_ptr(), 4, b"/r11/item".as_ptr(), 9, core::ptr::null(), 0, core::ptr::null(), 0, core::ptr::null(), 0, &raw mut req_id) }, "inject head")?;
    let _ = wait_one_event(rt)?;
    let head = MandrillHttpResponseHead { status_code: 200, flags: 0, header_count: 0, headers_ptr: core::ptr::null(), content_type: bs_str("text/plain") };
    check_ok(unsafe { mandrill_http_respond_bytes(rt, req_id, &raw const head, b"secret-body".as_ptr(), 11) }, "respond head")?;
    check_ok(unsafe { mandrill_server_read_synthetic_response(rt, req_id, &raw mut st, hbuf.as_mut_ptr(), hbuf.len(), &raw mut hlen, body_buf.as_mut_ptr(), body_buf.len(), &raw mut blen) }, "read head")?;
    assert_eq!((st, blen), (200, 0));

    let mut exit_count = 0_u64;
    let (mut log_buf, mut log_len) = ([0_u8; 1024], 0_usize);
    check_ok(unsafe { mandrill_server_on_exit_count(rt, &raw mut exit_count) }, "on_exit_count")?;
    assert!(exit_count >= 1);
    check_ok(unsafe { mandrill_server_drain_on_exit_log(rt, log_buf.as_mut_ptr(), log_buf.len(), &raw mut log_len) }, "drain_on_exit_log")?;
    assert!(log_len > 0);
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

#[test]
fn phase_r11_prepared_server_trailers_and_file_path_delivery() -> Result<(), String> {
    let rt = create_full_runtime()?;
    let route = MandrillRouteSpec {
        route_id: 1102,
        name: bs_str("r11-deliver"),
        method: bs_str("GET"),
        pattern: bs_str("/r11/deliver"),
        flags: 0,
    };
    // SAFETY: live runtime and valid route spec.
    check_ok(unsafe { mandrill_server_register_route(rt, &raw const route) }, "reg deliver route")?;
    let head = MandrillHttpResponseHead {
        status_code: 200, flags: 0, header_count: 0,
        headers_ptr: core::ptr::null(), content_type: bs_str("text/plain"),
    };
    let trailers = [header_pair("x-digest", "ok")];
    let (mut st, mut hbuf, mut hlen, mut bbuf, mut blen) = (0_u16, [0_u8; 512], 0_usize, [0_u8; 256], 0_usize);

    // 1. Finite response with trailers
    let mut req1 = 0_u64;
    check_ok(unsafe { mandrill_server_inject_synthetic_request(rt, b"GET".as_ptr(), 3, b"/r11/deliver".as_ptr(), 12, core::ptr::null(), 0, core::ptr::null(), 0, core::ptr::null(), 0, &raw mut req1) }, "inject t1")?;
    let _ = wait_one_event(rt)?;
    check_ok(unsafe { mandrill_http_respond_with_trailers(rt, req1, &raw const head, b"finite".as_ptr(), 6, trailers.as_ptr(), trailers.len()) }, "respond_with_trailers")?;
    check_ok(unsafe { mandrill_server_read_synthetic_response(rt, req1, &raw mut st, hbuf.as_mut_ptr(), hbuf.len(), &raw mut hlen, bbuf.as_mut_ptr(), bbuf.len(), &raw mut blen) }, "read t1")?;
    assert_eq!((st, bbuf.get(..blen)), (200, Some(b"finite".as_slice())));

    // 2. Streaming response with trailers
    let mut req2 = 0_u64;
    check_ok(unsafe { mandrill_server_inject_synthetic_request(rt, b"GET".as_ptr(), 3, b"/r11/deliver".as_ptr(), 12, core::ptr::null(), 0, core::ptr::null(), 0, core::ptr::null(), 0, &raw mut req2) }, "inject t2")?;
    let _ = wait_one_event(rt)?;
    check_ok(unsafe { mandrill_http_stream_begin(rt, req2, &raw const head) }, "stream_begin")?;
    check_ok(unsafe { mandrill_http_stream_push_chunk(rt, req2, b"chunk".as_ptr(), 5) }, "stream_push")?;
    check_ok(unsafe { mandrill_http_stream_finish_with_trailers(rt, req2, trailers.as_ptr(), trailers.len()) }, "stream_finish_with_trailers")?;
    check_ok(unsafe { mandrill_server_read_synthetic_response(rt, req2, &raw mut st, hbuf.as_mut_ptr(), hbuf.len(), &raw mut hlen, bbuf.as_mut_ptr(), bbuf.len(), &raw mut blen) }, "read t2")?;
    assert_eq!((st, bbuf.get(..blen)), (200, Some(b"chunk".as_slice())));

    // 3. File path delivery from temporary file
    let tmp = PathBuf::from(format!("/tmp/mandrill-r11-{}.txt", TEMP_DIR_SEQ.fetch_add(1, Ordering::Relaxed)));
    fs::write(&tmp, b"from-disk").map_err(|e| e.to_string())?;
    let tmp_s = tmp.to_string_lossy();
    let mut req3 = 0_u64;
    check_ok(unsafe { mandrill_server_inject_synthetic_request(rt, b"GET".as_ptr(), 3, b"/r11/deliver".as_ptr(), 12, core::ptr::null(), 0, core::ptr::null(), 0, core::ptr::null(), 0, &raw mut req3) }, "inject t3")?;
    let _ = wait_one_event(rt)?;
    let rc_fp = unsafe { mandrill_http_respond_file_path(rt, req3, tmp_s.as_ptr(), tmp_s.len(), b"text/plain".as_ptr(), 10, core::ptr::null(), 0) };
    let _ = fs::remove_file(&tmp);
    check_ok(rc_fp, "respond_file_path")?;
    check_ok(unsafe { mandrill_server_read_synthetic_response(rt, req3, &raw mut st, hbuf.as_mut_ptr(), hbuf.len(), &raw mut hlen, bbuf.as_mut_ptr(), bbuf.len(), &raw mut blen) }, "read t3")?;
    assert_eq!((st, bbuf.get(..blen)), (200, Some(b"from-disk".as_slice())));
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

fn assert_r12_policy_rejections(rt: *mut MandrillRuntime) {
    let ok_i32 = MandrillStatus::Ok.as_i32();
    let bad_hsts = MandrillWebPolicyConfig {
        feature_flags: MANDRILL_WEB_FLAG_HSTS,
        hsts_max_age_secs: 31_536_000,
        hsts_include_subdomains: 0,
        hsts_preload: 1,
        ..MandrillWebPolicyConfig::defaults()
    };
    // SAFETY: live runtime and stack-local policy config.
    assert_ne!(unsafe { mandrill_web_configure_policy(rt, &raw const bad_hsts) }, ok_i32);

    let bad_cors = MandrillWebPolicyConfig {
        feature_flags: MANDRILL_WEB_FLAG_CORS,
        cors_credentials: 1,
        cors_origins: bs_str("*"),
        cors_methods: bs_str("GET,POST"),
        ..MandrillWebPolicyConfig::defaults()
    };
    // SAFETY: live runtime and stack-local policy config.
    assert_ne!(unsafe { mandrill_web_configure_policy(rt, &raw const bad_cors) }, ok_i32);

    let bad_override_safe = MandrillWebPolicyConfig {
        max_body_bytes: 1024,
        method_override_methods: bs_str("GET"),
        method_override_header: bs_str("X-HTTP-Method-Override"),
        ..MandrillWebPolicyConfig::defaults()
    };
    // SAFETY: live runtime and stack-local policy config.
    assert_ne!(unsafe { mandrill_web_configure_policy(rt, &raw const bad_override_safe) }, ok_i32);

    let bad_override_size = MandrillWebPolicyConfig {
        max_body_bytes: 1024,
        method_override_form_max_bytes: 2048,
        method_override_methods: bs_str("PATCH,DELETE"),
        method_override_form_field: bs_str("_method"),
        ..MandrillWebPolicyConfig::defaults()
    };
    // SAFETY: live runtime and stack-local policy config.
    assert_ne!(unsafe { mandrill_web_configure_policy(rt, &raw const bad_override_size) }, ok_i32);
}

#[test]
fn phase_r12_web_policy_hsts_cors_forwarding_and_method_override() -> Result<(), String> {
    let rt = create_full_runtime()?;
    assert_r12_policy_rejections(rt);
    let full = MandrillWebPolicyConfig {
        feature_flags: MANDRILL_WEB_FLAG_CSP_NONCE | MANDRILL_WEB_FLAG_HSTS | MANDRILL_WEB_FLAG_COMPRESSION
            | MANDRILL_WEB_FLAG_CORS | MANDRILL_WEB_FLAG_ETAG | MANDRILL_WEB_FLAG_OUTPUT_CACHE,
        hsts_include_subdomains: 1,
        hsts_preload: 1,
        hsts_max_age_secs: 31_536_000,
        max_body_bytes: 4096,
        cors_credentials: 1,
        cors_max_age_secs: 600,
        cors_origins: bs_str("https://app.example"),
        cors_methods: bs_str("GET,POST,PATCH,DELETE"),
        cors_headers: bs_str("Content-Type,X-CSRF-Token"),
        cors_expose_headers: bs_str("ETag"),
        forwarded_header_kind: MandrillForwardedHeaderKind::Standard as u32,
        forwarded_max_hops: 1,
        forwarded_peers: bs_str("127.0.0.1/32"),
        method_override_methods: bs_str("PATCH,DELETE"),
        method_override_header: bs_str("X-HTTP-Method-Override"),
        method_override_form_field: bs_str("_method"),
        method_override_form_max_bytes: 1024,
        default_locale: bs_str("en-US"),
        ..MandrillWebPolicyConfig::defaults()
    };
    // SAFETY: live runtime and valid policy slices.
    check_ok(unsafe { mandrill_web_configure_policy(rt, &raw const full) }, "configure_policy full")?;

    let fwd = [header_pair("forwarded", "for=203.0.113.9;proto=https;host=app.example")];
    let (mut cb, mut cl, mut sb, mut sl, mut ab, mut al) = ([0_u8; 64], 0_usize, [0_u8; 16], 0_usize, [0_u8; 64], 0_usize);
    let trusted = "127.0.0.1:4444";
    // SAFETY: valid forwarding slices and output buffers.
    check_ok(unsafe { mandrill_web_resolve_forwarding(rt, trusted.as_ptr(), trusted.len(), fwd.as_ptr(), fwd.len(), cb.as_mut_ptr(), cb.len(), &raw mut cl, sb.as_mut_ptr(), sb.len(), &raw mut sl, ab.as_mut_ptr(), ab.len(), &raw mut al) }, "resolve_forwarding trusted")?;
    assert_eq!((slice_utf8(&cb, cl)?.as_str(), slice_utf8(&sb, sl)?.as_str()), ("203.0.113.9", "https"));

    let untrusted = "198.51.100.2:4444";
    check_ok(unsafe { mandrill_web_resolve_forwarding(rt, untrusted.as_ptr(), untrusted.len(), fwd.as_ptr(), fwd.len(), cb.as_mut_ptr(), cb.len(), &raw mut cl, sb.as_mut_ptr(), sb.len(), &raw mut sl, ab.as_mut_ptr(), ab.len(), &raw mut al) }, "resolve_forwarding untrusted")?;
    assert_ne!(slice_utf8(&sb, sl)?.as_str(), "https");

    let (mut allowed, mut hbuf, mut hlen) = (0_u8, [0_u8; 1024], 0_usize);
    let ok_origin = "https://app.example";
    check_ok(unsafe { mandrill_web_check_cors_preflight(rt, ok_origin.as_ptr(), ok_origin.len(), b"POST".as_ptr(), 4, b"Content-Type".as_ptr(), 12, &raw mut allowed, hbuf.as_mut_ptr(), hbuf.len(), &raw mut hlen) }, "cors preflight allowed")?;
    assert_eq!(allowed, 1);
    let hdrs = unpack_packed_headers(hbuf.get(..hlen).ok_or_else(|| String::from("cors hdr slice"))?)?;
    assert!(hdrs.iter().any(|(k, v)| k.eq_ignore_ascii_case("access-control-allow-origin") && v == ok_origin));

    let bad_origin = "https://evil.example";
    check_ok(unsafe { mandrill_web_check_cors_preflight(rt, bad_origin.as_ptr(), bad_origin.len(), b"POST".as_ptr(), 4, b"Content-Type".as_ptr(), 12, &raw mut allowed, hbuf.as_mut_ptr(), hbuf.len(), &raw mut hlen) }, "cors preflight disallowed")?;
    assert_eq!(allowed, 0);
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

#[test]
fn phase_r12_i18n_limits_reload_output_cache_and_invalidation() -> Result<(), String> {
    let rt = create_full_runtime()?;
    let bad_limits = MandrillI18nLimitsConfig { max_keys: 0, ..MandrillI18nLimitsConfig::defaults() };
    // SAFETY: live runtime and stack-local limits struct.
    assert_ne!(unsafe { mandrill_web_i18n_configure_limits(rt, &raw const bad_limits) }, MandrillStatus::Ok.as_i32());

    let ok_limits = MandrillI18nLimitsConfig {
        missing_policy: MandrillMissingMessagePolicy::Key as u32,
        ..MandrillI18nLimitsConfig::defaults()
    };
    check_ok(unsafe { mandrill_web_i18n_configure_limits(rt, &raw const ok_limits) }, "i18n_configure_limits")?;

    let dir = PathBuf::from(format!("/tmp/mandrill-r12-i18n-{}", TEMP_DIR_SEQ.fetch_add(1, Ordering::Relaxed)));
    fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
    fs::write(dir.join("en-US.json"), r#"{"hello":"Hello"}"#).map_err(|e| e.to_string())?;
    let dir_s = dir.to_string_lossy();
    let (mut gen1, mut cnt1, mut gen2, mut cnt2) = (0_u64, 0_usize, 0_u64, 0_usize);
    check_ok(
        unsafe { mandrill_web_i18n_load_dir(rt, dir_s.as_ptr(), dir_s.len(), &raw mut gen1, &raw mut cnt1) },
        "i18n_load_dir",
    )?;
    check_ok(
        unsafe { mandrill_web_i18n_register(rt, b"en-US".as_ptr(), 5, b"bye".as_ptr(), 3, b"Bye".as_ptr(), 3) },
        "i18n_register",
    )?;
    let rc_reload = unsafe { mandrill_web_i18n_reload(rt, &raw mut gen2, &raw mut cnt2) };
    let _ = fs::remove_dir_all(&dir);
    check_ok(rc_reload, "i18n_reload")?;
    assert!(gen2 > gen1 && cnt2 == cnt1);

    let base_cache = MandrillOutputCacheConfig {
        name: bs_str("r12-pages"),
        vary_headers: bs_str("Accept-Language"),
        response_bytes: 4096,
        key_bytes: 256,
        entries: 16,
        maximum_active: 4,
        retain_ms: 5_000,
        vary_query: 1,
        max_dependencies: 8,
    };
    let bad_auth = MandrillOutputCacheConfig { vary_headers: bs_str("Authorization"), ..base_cache };
    let bad_cookie = MandrillOutputCacheConfig { vary_headers: bs_str("Cookie"), ..base_cache };
    let bad_retain = MandrillOutputCacheConfig { retain_ms: 0, ..base_cache };
    // SAFETY: live runtime and stack-local output cache configs.
    assert_ne!(unsafe { mandrill_web_output_cache_configure(rt, &raw const bad_auth) }, MandrillStatus::Ok.as_i32());
    assert_ne!(unsafe { mandrill_web_output_cache_configure(rt, &raw const bad_cookie) }, MandrillStatus::Ok.as_i32());
    assert_ne!(unsafe { mandrill_web_output_cache_configure(rt, &raw const bad_retain) }, MandrillStatus::Ok.as_i32());
    check_ok(unsafe { mandrill_web_output_cache_configure(rt, &raw const base_cache) }, "output_cache_configure")?;

    let mut before = MandrillOutputCacheStats::default();
    let mut after = MandrillOutputCacheStats::default();
    check_ok(unsafe { mandrill_web_output_cache_stats(rt, &raw mut before) }, "cache stats before")?;
    check_ok(unsafe { mandrill_web_cache_invalidate_dependency(rt, b"product:1".as_ptr(), 9) }, "invalidate_dependency")?;
    check_ok(unsafe { mandrill_web_output_cache_stats(rt, &raw mut after) }, "cache stats after")?;
    assert!(after.invalidations > before.invalidations);
    assert!(after.generation >= before.generation);
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

fn verify_r12_maintenance_modes(rt: *mut MandrillRuntime) -> Result<(), String> {
    let (mut mode, mut admitted, mut hbuf, mut hlen) = (99_u32, 0_u8, [0_u8; 512], 0_usize);
    // SAFETY: live runtime and valid output pointers.
    assert_ne!(unsafe { mandrill_web_maintenance_init(rt, MandrillMaintenanceMode::Open as u32, 0) }, MandrillStatus::Ok.as_i32());
    check_ok(unsafe { mandrill_web_maintenance_init(rt, MandrillMaintenanceMode::Open as u32, 30) }, "maintenance_init")?;
    check_ok(unsafe { mandrill_web_maintenance_get_mode(rt, &raw mut mode) }, "get mode open")?;
    assert_eq!(mode, MandrillMaintenanceMode::Open as u32);
    for cls in [
        MandrillAdmissionClass::Read,
        MandrillAdmissionClass::Mutation,
        MandrillAdmissionClass::NewSession,
        MandrillAdmissionClass::Operational,
    ] {
        check_ok(unsafe { mandrill_web_maintenance_check(rt, cls as u32, &raw mut admitted, hbuf.as_mut_ptr(), hbuf.len(), &raw mut hlen) }, "check open")?;
        assert_eq!(admitted, 1);
    }

    check_ok(unsafe { mandrill_web_maintenance_set_mode(rt, MandrillMaintenanceMode::ReadOnly as u32) }, "set readonly")?;
    for cls in [MandrillAdmissionClass::Read, MandrillAdmissionClass::Operational] {
        check_ok(unsafe { mandrill_web_maintenance_check(rt, cls as u32, &raw mut admitted, hbuf.as_mut_ptr(), hbuf.len(), &raw mut hlen) }, "check readonly ok")?;
        assert_eq!(admitted, 1);
    }
    for cls in [MandrillAdmissionClass::Mutation, MandrillAdmissionClass::NewSession] {
        check_ok(unsafe { mandrill_web_maintenance_check(rt, cls as u32, &raw mut admitted, hbuf.as_mut_ptr(), hbuf.len(), &raw mut hlen) }, "check readonly deny")?;
        assert_eq!(admitted, 0);
        let hdrs = unpack_packed_headers(hbuf.get(..hlen).ok_or_else(|| String::from("ro hdr slice"))?)?;
        assert!(hdrs.iter().any(|(k, _)| k.eq_ignore_ascii_case("retry-after")));
        assert!(hdrs.iter().any(|(k, v)| k.eq_ignore_ascii_case("x-write-hold") && v == "active"));
    }

    check_ok(unsafe { mandrill_web_maintenance_set_mode(rt, MandrillMaintenanceMode::Draining as u32) }, "set draining")?;
    check_ok(unsafe { mandrill_web_maintenance_check(rt, MandrillAdmissionClass::Operational as u32, &raw mut admitted, hbuf.as_mut_ptr(), hbuf.len(), &raw mut hlen) }, "check draining op")?;
    assert_eq!(admitted, 1);
    for cls in [MandrillAdmissionClass::Read, MandrillAdmissionClass::Mutation, MandrillAdmissionClass::NewSession] {
        check_ok(unsafe { mandrill_web_maintenance_check(rt, cls as u32, &raw mut admitted, hbuf.as_mut_ptr(), hbuf.len(), &raw mut hlen) }, "check draining deny")?;
        assert_eq!(admitted, 0);
        let hdrs = unpack_packed_headers(hbuf.get(..hlen).ok_or_else(|| String::from("dr hdr slice"))?)?;
        assert!(hdrs.iter().any(|(k, _)| k.eq_ignore_ascii_case("retry-after")));
    }
    check_ok(unsafe { mandrill_web_maintenance_set_mode(rt, MandrillMaintenanceMode::Open as u32) }, "reset open")?;
    Ok(())
}

#[test]
fn phase_r12_maintenance_availability_and_diagnostics() -> Result<(), String> {
    let rt = create_full_runtime()?;
    verify_r12_maintenance_modes(rt)?;

    let down_probe = [MandrillAvailabilityProbeSpec {
        name: bs_str("db"),
        role: MandrillProbeRole::Readiness as u32,
        required: 1,
        initial_state: MandrillSignalState::Unavailable as u32,
        simulated_delay_ms: 0,
    }];
    let bad_avail = MandrillAvailabilityConfig {
        service: bs_str("mandrill-r12"),
        probes_ptr: down_probe.as_ptr(),
        probes_len: down_probe.len(),
        per_probe_timeout_ms: 0,
        overall_timeout_ms: 1000,
        parallelism: 2,
        use_maintenance_traffic_ready: 1,
    };
    // SAFETY: live runtime and valid probe slice.
    assert_ne!(unsafe { mandrill_web_availability_configure(rt, &raw const bad_avail) }, MandrillStatus::Ok.as_i32());

    let down_cfg = MandrillAvailabilityConfig { per_probe_timeout_ms: 500, ..bad_avail };
    check_ok(unsafe { mandrill_web_availability_configure(rt, &raw const down_cfg) }, "avail down cfg")?;
    let (mut status, mut accepting, mut degraded, mut jbuf, mut jlen) = (0_u16, 0_u8, 0_u8, [0_u8; 2048], 0_usize);
    check_ok(
        unsafe {
            mandrill_web_availability_report(
                rt, MandrillProbeRole::Readiness as u32, &raw mut status, &raw mut accepting,
                &raw mut degraded, jbuf.as_mut_ptr(), jbuf.len(), &raw mut jlen,
            )
        },
        "avail report down",
    )?;
    assert_eq!(status, 503);

    let up_probe = [MandrillAvailabilityProbeSpec {
        initial_state: MandrillSignalState::Available as u32,
        ..down_probe[0]
    }];
    let up_cfg = MandrillAvailabilityConfig { probes_ptr: up_probe.as_ptr(), probes_len: up_probe.len(), ..down_cfg };
    check_ok(unsafe { mandrill_web_availability_configure(rt, &raw const up_cfg) }, "avail up cfg")?;
    check_ok(
        unsafe {
            mandrill_web_availability_report(
                rt, MandrillProbeRole::Readiness as u32, &raw mut status, &raw mut accepting,
                &raw mut degraded, jbuf.as_mut_ptr(), jbuf.len(), &raw mut jlen,
            )
        },
        "avail report up",
    )?;
    assert_eq!((status, accepting), (200, 1));
    assert!(slice_utf8(&jbuf, jlen)?.starts_with('{'));

    let mut snap = MandrillDiagnosticsSnapshot::default();
    check_ok(unsafe { mandrill_web_diagnostics_snapshot(rt, &raw mut snap) }, "diagnostics_snapshot")?;
    assert!(snap.process_id > 0 && snap.timestamp_unix_ms > 0);
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

#[test]
fn phase_r12_prometheus_labeled_metrics_and_loopback_host() -> Result<(), String> {
    let rt = create_full_runtime()?;
    let route_lbl = [header_pair("route", "/health")];
    let buckets = [0.01_f64, 0.1_f64, 1.0_f64];
    // SAFETY: live runtime and valid UTF-8 metric names/labels/buckets.
    check_ok(
        unsafe {
            mandrill_web_prometheus_inc_counter_labeled(
                rt, b"r12_requests_total".as_ptr(), 18, b"Total requests".as_ptr(), 14,
                route_lbl.as_ptr(), route_lbl.len(), 3,
            )
        },
        "inc_counter_labeled",
    )?;
    check_ok(
        unsafe {
            mandrill_web_prometheus_set_gauge(
                rt, b"r12_queue_depth".as_ptr(), 15, b"Queue depth".as_ptr(), 11,
                route_lbl.as_ptr(), route_lbl.len(), 7.5,
            )
        },
        "set_gauge",
    )?;
    check_ok(
        unsafe {
            mandrill_web_prometheus_observe_histogram(
                rt, b"r12_latency_seconds".as_ptr(), 19, b"Latency".as_ptr(), 7,
                route_lbl.as_ptr(), route_lbl.len(), buckets.as_ptr(), buckets.len(), 0.05,
            )
        },
        "observe_histogram",
    )?;

    let (mut buf, mut len) = ([0_u8; 8192], 0_usize);
    check_ok(unsafe { mandrill_web_prometheus_scrape(rt, buf.as_mut_ptr(), buf.len(), &raw mut len) }, "prom scrape")?;
    let scraped = slice_utf8(&buf, len)?;
    assert!(scraped.contains("r12_requests_total") && scraped.contains("route=\"/health\""));
    assert!(scraped.contains("r12_queue_depth"));
    assert!(scraped.contains("r12_latency_seconds"));

    let bad_host = MandrillPrometheusHostConfig {
        bind_addr: bs_str("0.0.0.0:0"),
        scrape_path: bs_str("/metrics"),
        max_output_bytes: 65_536,
        concurrent_scrapes: 2,
        protocols: 0,
    };
    let mut port = 0_u16;
    assert_ne!(
        unsafe { mandrill_web_prometheus_start_loopback(rt, &raw const bad_host, &raw mut port) },
        MandrillStatus::Ok.as_i32(),
    );

    let ok_host = MandrillPrometheusHostConfig { bind_addr: bs_str("127.0.0.1:0"), ..bad_host };
    check_ok(unsafe { mandrill_web_prometheus_start_loopback(rt, &raw const ok_host, &raw mut port) }, "start_loopback")?;
    assert!(port > 0);
    check_ok(unsafe { mandrill_web_prometheus_stop_loopback(rt) }, "stop_loopback")?;
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

// ---------------------------------------------------------------------------
// Phase R13: Full `crates/effect_sql` Integration Tests
// ---------------------------------------------------------------------------

fn open_r13_memory_pool(rt: *mut MandrillRuntime) -> Result<u64, String> {
    let pragmas = [header_pair("cache_size", "-2000")];
    let cfg = MandrillSqlPoolOpenConfig {
        url: bs_str(":memory:"),
        pragmas_ptr: pragmas.as_ptr(),
        pragmas_len: pragmas.len(),
        max_connections: 4,
        min_connections: 1,
        flags: MANDRILL_SQL_FLAG_MVCC | MANDRILL_SQL_FLAG_CREATE_IF_MISSING | MANDRILL_SQL_FLAG_FOREIGN_KEYS,
        prepared_sessions: 4,
        prepared_row_lanes: 4,
        prepared_rows_per_lane: 8,
        max_rows_limit: 16,
        ..MandrillSqlPoolOpenConfig::defaults()
    };
    let mut pool_id = 0_u64;
    // SAFETY: live runtime and stack-local pool config with valid pragma slice.
    check_ok(
        unsafe { mandrill_sql_pool_open_with_config(rt, &raw const cfg, &raw mut pool_id) },
        "open_r13_memory_pool",
    )?;
    assert!(pool_id > 0);
    Ok(pool_id)
}

fn seed_r13_cursor_rows(rt: *mut MandrillRuntime, pool_id: u64) -> Result<(), String> {
    let mut tx_id = 0_u64;
    // SAFETY: live runtime and pool.
    check_ok(
        unsafe { mandrill_sql_tx_begin(rt, pool_id, MandrillSqlTxMode::Deferred as u32, &raw mut tx_id) },
        "seed tx_begin",
    )?;
    let ddl = "CREATE TABLE r13_rows (id INTEGER PRIMARY KEY, label TEXT NOT NULL)";
    let mut affected = 0_u64;
    check_ok(
        unsafe { mandrill_sql_tx_exec(rt, tx_id, ddl.as_ptr(), ddl.len(), core::ptr::null(), 0, &raw mut affected) },
        "seed ddl",
    )?;
    let ins = "INSERT INTO r13_rows (id, label) VALUES (?1, ?2)";
    for (idx, lbl) in [(1_i64, "one"), (2_i64, "two"), (3_i64, "three"), (4_i64, "four")] {
        let params = [sql_param_i64(idx), sql_param_text(lbl)];
        check_ok(
            unsafe { mandrill_sql_tx_exec(rt, tx_id, ins.as_ptr(), ins.len(), params.as_ptr(), params.len(), &raw mut affected) },
            "seed insert",
        )?;
    }
    check_ok(unsafe { mandrill_sql_tx_commit(rt, tx_id) }, "seed tx_commit")
}

fn open_r13_cursor(
    rt: *mut MandrillRuntime,
    pool_id: u64,
    tx_id: u64,
    sql: &str,
    max_rows: u64,
    op_id: u64,
) -> Result<u64, String> {
    let spec = MandrillSqlCursorOpenSpec {
        pool_id,
        tx_id,
        sql: bs_str(sql),
        params_ptr: core::ptr::null(),
        param_count: 0,
        max_rows,
    };
    // SAFETY: live runtime and stack-local cursor spec.
    check_ok(unsafe { mandrill_sql_cursor_open_async(rt, &raw const spec, op_id) }, "cursor_open_async")?;
    let ev = wait_one_event(rt)?;
    assert_eq!((ev.op_id, ev.status, ev.flags), (op_id, MandrillStatus::Ok.as_i32(), MANDRILL_EVENT_FLAG_SQL_CURSOR));
    assert!(ev.resource_id > 0);
    Ok(ev.resource_id)
}

#[test]
fn phase_r13_sql_pool_open_config_validation_and_region_budget() -> Result<(), String> {
    let rt = create_full_runtime()?;
    let base = MandrillSqlPoolOpenConfig {
        url: bs_str(":memory:"),
        max_connections: 2,
        min_connections: 0,
        ..MandrillSqlPoolOpenConfig::defaults()
    };
    let rejected = [
        MandrillSqlPoolOpenConfig { max_connections: 0, ..base },
        MandrillSqlPoolOpenConfig { min_connections: 3, max_connections: 2, ..base },
        MandrillSqlPoolOpenConfig { idle_timeout_ms: 5_000, max_lifetime_ms: 1_000, ..base },
        MandrillSqlPoolOpenConfig { flags: MANDRILL_SQL_FLAG_READ_ONLY | MANDRILL_SQL_FLAG_CREATE_IF_MISSING, ..base },
        MandrillSqlPoolOpenConfig { experimental_features_mask: 512, ..base },
        MandrillSqlPoolOpenConfig { encryption_cipher: bs_str("aegis256"), ..base },
        MandrillSqlPoolOpenConfig {
            encryption_cipher: bs_str("aegis256"),
            encryption_hexkey: bs_str("deadbeef"),
            ..base
        },
        MandrillSqlPoolOpenConfig { sync_remote_url: bs_str("https://sync.example.test"), ..base },
    ];
    let mut rejected_pool_id = 0_u64;
    for cfg in &rejected {
        // SAFETY: live runtime and stack-local invalid pool config.
        let rc = unsafe { mandrill_sql_pool_open_with_config(rt, cfg, &raw mut rejected_pool_id) };
        assert_ne!(rc, MandrillStatus::Ok.as_i32());
    }
    let pool_id = open_r13_memory_pool(rt)?;
    // SAFETY: close valid pool cleanly.
    check_ok(unsafe { mandrill_sql_pool_close(rt, pool_id) }, "close valid r13 pool")?;
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

#[test]
fn phase_r13_streaming_native_cursor_row_limit_and_linearity() -> Result<(), String> {
    let rt = create_full_runtime()?;
    let pool_id = open_r13_memory_pool(rt)?;
    seed_r13_cursor_rows(rt, pool_id)?;

    let sql = "SELECT id, label FROM r13_rows ORDER BY id";
    let pool_cursor = open_r13_cursor(rt, pool_id, 0, sql, 2, 1301)?;
    // SAFETY: pull rows 1 and 2, verify cell content, release rowsets.
    for (op_id, expected_id) in [(1302_u64, 1_i64), (1303_u64, 2_i64)] {
        check_ok(unsafe { mandrill_sql_cursor_next_async(rt, pool_cursor, op_id) }, "cursor_next ok")?;
        let ev = wait_one_event(rt)?;
        assert_eq!((ev.op_id, ev.status, ev.aux_id), (op_id, MandrillStatus::Ok.as_i32(), 1));
        assert_eq!(ev.flags, MANDRILL_EVENT_FLAG_SQL_ROWSET);
        let mut cell = empty_sql_cell();
        check_ok(unsafe { mandrill_sql_rowset_cell(rt, ev.resource_id, 0, 0, &raw mut cell) }, "cursor cell")?;
        assert_eq!((cell.kind, cell.int_val), (MandrillSqlParamKind::Int64 as u32, expected_id));
        check_ok(unsafe { mandrill_sql_rowset_release(rt, ev.resource_id) }, "cursor rowset release")?;
    }
    check_ok(unsafe { mandrill_sql_cursor_next_async(rt, pool_cursor, 1304) }, "cursor_next limit")?;
    let limit_ev = wait_one_event(rt)?;
    assert_eq!((limit_ev.op_id, limit_ev.status), (1304, MandrillStatus::RowLimit.as_i32()));
    assert_eq!(unsafe { mandrill_sql_pool_close(rt, pool_id) }, MandrillStatus::Conflict.as_i32());
    check_ok(unsafe { mandrill_sql_cursor_close(rt, pool_cursor) }, "close pool cursor")?;

    let mut tx_id = 0_u64;
    check_ok(
        unsafe { mandrill_sql_tx_begin(rt, pool_id, MandrillSqlTxMode::Deferred as u32, &raw mut tx_id) },
        "cursor tx_begin",
    )?;
    let tx_cursor = open_r13_cursor(rt, pool_id, tx_id, sql, 8, 1305)?;
    assert_eq!(unsafe { mandrill_sql_tx_commit(rt, tx_id) }, MandrillStatus::Conflict.as_i32());
    check_ok(unsafe { mandrill_sql_cursor_close(rt, tx_cursor) }, "close tx cursor")?;
    check_ok(unsafe { mandrill_sql_tx_commit(rt, tx_id) }, "commit tx after cursor close")?;
    check_ok(unsafe { mandrill_sql_pool_close(rt, pool_id) }, "close pool after cursors")?;
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

fn verify_r13_replica_migration_rejected(rt: *mut MandrillRuntime, req_base: MandrillSqlMigrateRequest) -> Result<(), String> {
    let tmp = TempTestDir::create("r13-ro-sql")?;
    let db_path = tmp.file_path_string("readonly.db")?;
    let mut writer_pool = 0_u64;
    let writer_cfg = MandrillSqlPoolOpenConfig { url: bs_str(&db_path), max_connections: 2, ..MandrillSqlPoolOpenConfig::defaults() };
    // SAFETY: create file DB via writable pool, then reopen read-only.
    check_ok(unsafe { mandrill_sql_pool_open_with_config(rt, &raw const writer_cfg, &raw mut writer_pool) }, "open writer db")?;
    check_ok(unsafe { mandrill_sql_pool_close(rt, writer_pool) }, "close writer db")?;
    let mut reader_pool = 0_u64;
    let reader_cfg = MandrillSqlPoolOpenConfig {
        url: bs_str(&db_path),
        max_connections: 2,
        flags: MANDRILL_SQL_FLAG_READ_ONLY | MANDRILL_SQL_FLAG_FOREIGN_KEYS,
        ..MandrillSqlPoolOpenConfig::defaults()
    };
    check_ok(unsafe { mandrill_sql_pool_open_with_config(rt, &raw const reader_cfg, &raw mut reader_pool) }, "open reader db")?;
    let ro_req = MandrillSqlMigrateRequest { pool_id: reader_pool, allow_maintenance: 1, ..req_base };
    let submit_rc = unsafe { mandrill_sql_migrate_up_v2_async(rt, &raw const ro_req, 1326) };
    if submit_rc == MandrillStatus::Ok.as_i32() {
        let ev = wait_one_event(rt)?;
        assert_eq!(ev.status, MandrillStatus::ReplicaNotAuthoritative.as_i32());
    } else {
        assert_eq!(submit_rc, MandrillStatus::ReplicaNotAuthoritative.as_i32());
    }
    check_ok(unsafe { mandrill_sql_pool_close(rt, reader_pool) }, "close reader db")
}

#[test]
fn phase_r13_migrations_v2_no_tx_maintenance_plan_detail_and_replica() -> Result<(), String> {
    let rt = create_full_runtime()?;
    let pool_id = open_r13_memory_pool(rt)?;
    let migrations = [MandrillSqlMigrationSpecV2 {
        version: 1,
        reversible: 1,
        no_tx: 1,
        description: bs_str("create r13_mig"),
        up_sql: bs_str("CREATE TABLE r13_mig (id INTEGER PRIMARY KEY, name TEXT NOT NULL)"),
        down_sql: bs_str("DROP TABLE r13_mig"),
    }];
    let base_req = MandrillSqlMigrateRequest {
        pool_id,
        journal: bs_str("_custom_journal"),
        migrations_ptr: migrations.as_ptr(),
        migration_count: migrations.len(),
        count: 1,
        allow_maintenance: 0,
        step_applied: 0,
    };
    // SAFETY: live runtime and stack-local v2 migration request.
    let deny_rc = unsafe { mandrill_sql_migrate_up_v2_async(rt, &raw const base_req, 1321) };
    if deny_rc == MandrillStatus::Ok.as_i32() {
        assert_eq!(wait_one_event(rt)?.status, MandrillStatus::MaintenanceRequired.as_i32());
    } else {
        assert_eq!(deny_rc, MandrillStatus::MaintenanceRequired.as_i32());
    }
    let allow_req = MandrillSqlMigrateRequest { allow_maintenance: 1, ..base_req };
    check_ok(unsafe { mandrill_sql_migrate_up_v2_async(rt, &raw const allow_req, 1322) }, "migrate_up_v2 allow")?;
    assert_eq!(wait_one_event(rt)?.status, MandrillStatus::Ok.as_i32());

    check_ok(unsafe { mandrill_sql_migrate_plan_v2_async(rt, &raw const allow_req, 1323) }, "migrate_plan_v2")?;
    let plan_ev = wait_one_event(rt)?;
    assert_eq!(plan_ev.status, MandrillStatus::Ok.as_i32());
    let (mut pending, mut down_len, mut down_vers) = (99_usize, 0_usize, [0_i64; 4]);
    let mut dirty = MandrillSqlDirtyMigrationInfo::empty();
    check_ok(
        unsafe {
            mandrill_sql_take_migration_plan_detail(
                rt, plan_ev.resource_id, &raw mut pending, &raw mut dirty,
                down_vers.as_mut_ptr(), down_vers.len(), &raw mut down_len,
            )
        },
        "take_migration_plan_detail",
    )?;
    assert_eq!((pending, dirty.has_dirty, down_len, down_vers[0]), (0, 0, 1, 1));

    check_ok(unsafe { mandrill_sql_migrate_down_v2_async(rt, &raw const allow_req, 1324) }, "migrate_down_v2")?;
    assert_eq!(wait_one_event(rt)?.status, MandrillStatus::Ok.as_i32());
    let recover_rc = unsafe { mandrill_sql_migrate_recover_v2_async(rt, &raw const allow_req, 1325) };
    if recover_rc == MandrillStatus::Ok.as_i32() {
        let _ = wait_one_event(rt)?;
    }
    check_ok(unsafe { mandrill_sql_pool_close(rt, pool_id) }, "close mig pool")?;
    verify_r13_replica_migration_rejected(rt, base_req)?;
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

#[test]
fn phase_r13_telemetry_observation_snapshot_and_sql_verifier() -> Result<(), String> {
    let rt = create_full_runtime()?;
    let pool_id = open_r13_memory_pool(rt)?;
    seed_r13_cursor_rows(rt, pool_id)?;

    let mut snap = MandrillSqlObservationSnapshot::default();
    // SAFETY: live runtime and stack-local snapshot out-pointer.
    check_ok(unsafe { mandrill_sql_telemetry_snapshot(rt, &raw mut snap) }, "telemetry_snapshot")?;
    assert!(snap.completed > 0);
    assert_eq!(snap.completed, snap.succeeded + snap.failed + snap.defected + snap.interrupted);
    assert!(snap.cleanup_failed <= snap.completed);
    let op_sum: u64 = snap.op_counts.iter().sum();
    assert!(op_sum > 0);
    check_ok(unsafe { mandrill_sql_pool_close(rt, pool_id) }, "close telemetry pool")?;

    let migrations = [MandrillSqlMigrationSpecV2 {
        version: 1,
        reversible: 1,
        no_tx: 0,
        description: bs_str("verify items"),
        up_sql: bs_str("CREATE TABLE r13_verify (id INTEGER PRIMARY KEY, label TEXT NOT NULL)"),
        down_sql: bs_str("DROP TABLE r13_verify"),
    }];
    let queries = [MandrillSqlVerificationQuerySpec {
        name: bs_str("find_by_id"),
        sql: bs_str("SELECT label FROM r13_verify WHERE id = ?1"),
        check_expected_params: 1,
        expected_params: 1,
    }];
    let req = MandrillSqlVerifyCatalogRequest {
        journal: bs_str("_verify_journal"),
        migrations_ptr: migrations.as_ptr(),
        migration_count: migrations.len(),
        queries_ptr: queries.as_ptr(),
        query_count: queries.len(),
        verify_reversibility: 1,
        pad: 0,
    };
    let mut report = MandrillSqlVerificationReport::default();
    check_ok(unsafe { mandrill_sql_verify_catalog(rt, &raw const req, &raw mut report) }, "verify_catalog")?;
    assert_eq!((report.migrations_applied, report.queries_verified, report.reversibility_verified), (1, 1, 1));
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

// ---------------------------------------------------------------------------
// Phase R14: Full `crates/effect_server_identity` Integration Tests
// ---------------------------------------------------------------------------

const R14_COOKIE_KEY: &[u8; 32] = b"0123456789abcdef0123456789abcdef";
const R14_VALID_PASSWORD: &str = "ValidPass#2026";
const R14_ROTATED_PASSWORD: &str = "RotatedPass#2027";

fn r14_open_sql_file_pool(rt: *mut MandrillRuntime, url: &str) -> Result<u64, String> {
    let mut pool_id = 0_u64;
    let cfg = MandrillSqlPoolOpenConfig {
        url: bs_str(url),
        max_connections: 2,
        flags: MANDRILL_SQL_FLAG_CREATE_IF_MISSING | MANDRILL_SQL_FLAG_FOREIGN_KEYS,
        ..MandrillSqlPoolOpenConfig::defaults()
    };
    // SAFETY: live runtime and stack-local pool config.
    check_ok(
        unsafe { mandrill_sql_pool_open_with_config(rt, &raw const cfg, &raw mut pool_id) },
        "r14 open sql file pool",
    )?;
    Ok(pool_id)
}

fn r14_init_v2(rt: *mut MandrillRuntime, pool_id: u64) -> Result<(), String> {
    let cfg = MandrillIdentityConfigV2::defaults();
    // SAFETY: live runtime, static 32-byte key, and stack-local default V2 config.
    check_ok(
        unsafe {
            mandrill_identity_init_with_config_v2(
                rt,
                pool_id,
                R14_COOKIE_KEY.as_ptr(),
                R14_COOKIE_KEY.len(),
                &raw const cfg,
            )
        },
        "r14 init_with_config_v2",
    )
}

fn r14_signup_user(rt: *mut MandrillRuntime, email: &str, password: &str) -> Result<String, String> {
    let (mut buf, mut out_len) = ([0_u8; 128], 0_usize);
    // SAFETY: live runtime and valid input/output buffers.
    check_ok(
        unsafe {
            mandrill_identity_signup(
                rt,
                email.as_ptr(),
                email.len(),
                password.as_ptr(),
                password.len(),
                buf.as_mut_ptr(),
                buf.len(),
                &raw mut out_len,
            )
        },
        "r14 signup",
    )?;
    let bytes = buf.get(..out_len).ok_or_else(|| "r14 signup length out of bounds".to_owned())?;
    String::from_utf8(bytes.to_vec()).map_err(|err| err.to_string())
}

fn r14_login_async_cookie(
    rt: *mut MandrillRuntime,
    email: &str,
    password: &str,
    op_id: u64,
) -> Result<String, String> {
    // SAFETY: live runtime and valid credential slices.
    check_ok(
        unsafe {
            mandrill_identity_login_async(
                rt,
                email.as_ptr(),
                email.len(),
                password.as_ptr(),
                password.len(),
                0,
                op_id,
            )
        },
        "r14 login_async",
    )?;
    let ev = wait_one_event(rt)?;
    assert_eq!((ev.op_id, ev.status), (op_id, MandrillStatus::Ok.as_i32()));
    let (mut buf, mut out_len) = ([0_u8; 4096], 0_usize);
    // SAFETY: valid outcome id returned by login_async event.
    let cookie_rc = unsafe {
        mandrill_identity_auth_outcome_cookie(
            rt,
            ev.resource_id,
            buf.as_mut_ptr(),
            buf.len(),
            &raw mut out_len,
        )
    };
    let release_rc = unsafe { mandrill_identity_auth_outcome_release(rt, ev.resource_id) };
    check_ok(cookie_rc, "r14 auth_outcome_cookie")?;
    check_ok(release_rc, "r14 auth_outcome_release")?;
    let bytes = buf.get(..out_len).ok_or_else(|| "r14 cookie length out of bounds".to_owned())?;
    String::from_utf8(bytes.to_vec()).map_err(|err| err.to_string())
}

fn r14_keyring_status(rt: *mut MandrillRuntime) -> Result<MandrillIdentityKeyringStatus, String> {
    let mut status = MandrillIdentityKeyringStatus::empty();
    // SAFETY: live runtime and stack-local status output struct.
    check_ok(
        unsafe { mandrill_identity_keyring_status(rt, &raw mut status) },
        "r14 keyring_status",
    )?;
    Ok(status)
}

fn r14_keyring_protect(rt: *mut MandrillRuntime, plain: &[u8]) -> Result<String, String> {
    let (mut buf, mut out_len) = ([0_u8; 2048], 0_usize);
    // SAFETY: live runtime and valid input/output buffers.
    check_ok(
        unsafe {
            mandrill_identity_keyring_protect(
                rt,
                plain.as_ptr(),
                plain.len(),
                buf.as_mut_ptr(),
                buf.len(),
                &raw mut out_len,
            )
        },
        "r14 keyring_protect",
    )?;
    let bytes = buf.get(..out_len).ok_or_else(|| "r14 cipher length out of bounds".to_owned())?;
    String::from_utf8(bytes.to_vec()).map_err(|err| err.to_string())
}

fn r14_verify_invalid_configs_v2(rt: *mut MandrillRuntime, pool_id: u64) {
    let base = MandrillIdentityConfigV2::defaults();
    let invalid_configs = [
        MandrillIdentityConfigV2 { password_min_length: 4, ..base },
        MandrillIdentityConfigV2 { lockout_max_failed_attempts: 0, ..base },
        MandrillIdentityConfigV2 { challenge_capacity: 0, ..base },
        MandrillIdentityConfigV2 {
            base: MandrillIdentityConfig {
                cookie_same_site: MandrillCookieSameSite::None as u32,
                cookie_secure: 0,
                ..base.base
            },
            ..base
        },
    ];
    for cfg in &invalid_configs {
        // SAFETY: live runtime, valid cookie key, and stack-local invalid V2 config.
        let rc = unsafe {
            mandrill_identity_init_with_config_v2(
                rt,
                pool_id,
                R14_COOKIE_KEY.as_ptr(),
                R14_COOKIE_KEY.len(),
                cfg,
            )
        };
        assert_ne!(rc, MandrillStatus::Ok.as_i32());
    }
}

#[test]
fn phase_r14_config_v2_validation_durable_sessions_and_stamp_rotation() -> Result<(), String> {
    let tmp = TempTestDir::create("r14-identity-durable")?;
    let db_path = tmp.file_path_string("identity.db")?;
    let rt_first = create_full_runtime()?;
    let pool_first = r14_open_sql_file_pool(rt_first, &db_path)?;
    r14_verify_invalid_configs_v2(rt_first, pool_first);
    r14_init_v2(rt_first, pool_first)?;

    let email = "durable-r14@example.test";
    let _user_id = r14_signup_user(rt_first, email, R14_VALID_PASSWORD)?;
    let initial_cookie = r14_login_async_cookie(rt_first, email, R14_VALID_PASSWORD, 1401)?;
    let mut auth_ctx = empty_auth_ctx();
    // SAFETY: authenticate active session cookie.
    check_ok(
        unsafe {
            mandrill_identity_authenticate_cookie(
                rt_first,
                initial_cookie.as_ptr(),
                initial_cookie.len(),
                &raw mut auth_ctx,
            )
        },
        "r14 auth before logout",
    )?;
    assert_eq!(auth_ctx.is_authenticated, 1);

    let (mut clear_buf, mut clear_len) = ([0_u8; 2048], 0_usize);
    check_ok(
        unsafe {
            mandrill_identity_logout(
                rt_first,
                initial_cookie.as_ptr(),
                initial_cookie.len(),
                clear_buf.as_mut_ptr(),
                clear_buf.len(),
                &raw mut clear_len,
            )
        },
        "r14 logout",
    )?;
    check_ok(unsafe { mandrill_sql_pool_close(rt_first, pool_first) }, "r14 close pool first")?;
    destroy_expect_zero_leaks(rt_first, ALL_ENABLED_PARTITIONS)?;

    let rt_second = create_full_runtime()?;
    let pool_second = r14_open_sql_file_pool(rt_second, &db_path)?;
    r14_init_v2(rt_second, pool_second)?;
    let revoked_rc = unsafe {
        mandrill_identity_authenticate_cookie(
            rt_second,
            initial_cookie.as_ptr(),
            initial_cookie.len(),
            &raw mut auth_ctx,
        )
    };
    assert_ne!(revoked_rc, MandrillStatus::Ok.as_i32());

    let fresh_cookie = r14_login_async_cookie(rt_second, email, R14_VALID_PASSWORD, 1402)?;
    check_ok(
        unsafe {
            mandrill_identity_change_password(
                rt_second,
                fresh_cookie.as_ptr(),
                fresh_cookie.len(),
                R14_VALID_PASSWORD.as_ptr(),
                R14_VALID_PASSWORD.len(),
                R14_ROTATED_PASSWORD.as_ptr(),
                R14_ROTATED_PASSWORD.len(),
            )
        },
        "r14 change_password",
    )?;
    let stale_rc = unsafe {
        mandrill_identity_authenticate_cookie(
            rt_second,
            fresh_cookie.as_ptr(),
            fresh_cookie.len(),
            &raw mut auth_ctx,
        )
    };
    assert_eq!(stale_rc, MandrillStatus::StaleGrant.as_i32());
    check_ok(unsafe { mandrill_sql_pool_close(rt_second, pool_second) }, "r14 close pool second")?;
    destroy_expect_zero_leaks(rt_second, ALL_ENABLED_PARTITIONS)
}

fn r14_keyring_unprotect_rc(
    rt: *mut MandrillRuntime,
    cipher: &str,
    plain_buf: &mut [u8],
    plain_len: &mut usize,
) -> i32 {
    // SAFETY: live runtime and valid input/output slices.
    unsafe {
        mandrill_identity_keyring_unprotect(
            rt, cipher.as_ptr(), cipher.len(),
            plain_buf.as_mut_ptr(), plain_buf.len(), plain_len,
        )
    }
}

#[test]
fn phase_r14_keyring_rotation_protect_unprotect_and_revocation() -> Result<(), String> {
    let rt = create_full_runtime()?;
    let pool_id = open_r13_memory_pool(rt)?;
    r14_init_v2(rt, pool_id)?;

    let initial_status = r14_keyring_status(rt)?;
    assert_eq!(
        (initial_status.active_count, initial_status.decrypt_only_count, initial_status.revoked_count),
        (1, 0, 0),
    );
    let initial_key_len = initial_status.active_key_id_len as usize;
    let initial_key_bytes = initial_status
        .active_key_id
        .get(..initial_key_len)
        .ok_or_else(|| "invalid initial_key_id length".to_owned())?;
    let initial_key_id = core::str::from_utf8(initial_key_bytes)
        .map_err(|err| err.to_string())?
        .to_owned();

    let plaintext = b"mandrill-r14-keyring-secret";
    let cipher_initial = r14_keyring_protect(rt, plaintext)?;
    let (mut rotated_buf, mut rotated_len) = ([0_u8; 64], 0_usize);
    // SAFETY: live runtime and valid active key output buffer.
    check_ok(
        unsafe {
            mandrill_identity_keyring_rotate(rt, rotated_buf.as_mut_ptr(), rotated_buf.len(), &raw mut rotated_len)
        },
        "r14 keyring_rotate",
    )?;
    let rotated_bytes = rotated_buf.get(..rotated_len).ok_or_else(|| "invalid rotated key length".to_owned())?;
    assert_ne!(core::str::from_utf8(rotated_bytes).map_err(|err| err.to_string())?, initial_key_id.as_str());

    let rotated_status = r14_keyring_status(rt)?;
    assert_eq!((rotated_status.active_count, rotated_status.decrypt_only_count), (1, 1));
    assert!(rotated_status.total_rotations >= 1);

    let (mut plain_buf, mut plain_len) = ([0_u8; 256], 0_usize);
    check_ok(r14_keyring_unprotect_rc(rt, &cipher_initial, &mut plain_buf, &mut plain_len), "r14 unprotect retained")?;
    assert_eq!(plain_buf.get(..plain_len), Some(plaintext.as_slice()));

    let cipher_rotated = r14_keyring_protect(rt, plaintext)?;
    check_ok(
        unsafe { mandrill_identity_keyring_revoke(rt, initial_key_id.as_ptr(), initial_key_id.len()) },
        "r14 keyring_revoke",
    )?;
    assert!(r14_keyring_status(rt)?.revoked_count >= 1);
    assert_ne!(r14_keyring_unprotect_rc(rt, &cipher_initial, &mut plain_buf, &mut plain_len), MandrillStatus::Ok.as_i32());
    check_ok(r14_keyring_unprotect_rc(rt, &cipher_rotated, &mut plain_buf, &mut plain_len), "r14 unprotect active")?;
    check_ok(unsafe { mandrill_sql_pool_close(rt, pool_id) }, "r14 close keyring pool")?;
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

fn r14_login_expect_pending_2fa(
    rt: *mut MandrillRuntime,
    email: &str,
    password: &str,
) -> Result<String, String> {
    let (mut cookie_buf, mut cookie_len) = ([0_u8; 4096], 0_usize);
    // SAFETY: live runtime and valid login buffers.
    let login_rc = unsafe {
        mandrill_identity_login(
            rt,
            email.as_ptr(),
            email.len(),
            password.as_ptr(),
            password.len(),
            cookie_buf.as_mut_ptr(),
            cookie_buf.len(),
            &raw mut cookie_len,
        )
    };
    assert_eq!(login_rc, MandrillStatus::RequiresTwoFactor.as_i32());
    let (mut is_pending, mut pending_buf, mut pending_len) = (0_u32, [0_u8; 512], 0_usize);
    // SAFETY: outcome slot 0 holds last synchronous outcome.
    check_ok(
        unsafe {
            mandrill_identity_auth_outcome_pending_2fa(
                rt,
                0,
                &raw mut is_pending,
                pending_buf.as_mut_ptr(),
                pending_buf.len(),
                &raw mut pending_len,
            )
        },
        "r14 auth_outcome_pending_2fa",
    )?;
    assert_eq!(is_pending, 1);
    assert!(pending_len > 0);
    let bytes = pending_buf
        .get(..pending_len)
        .ok_or_else(|| "invalid pending token length".to_owned())?;
    String::from_utf8(bytes.to_vec()).map_err(|err| err.to_string())
}

fn r14_confirm_email_and_enable_totp(
    rt: *mut MandrillRuntime,
    user_id: &str,
    session_cookie: &str,
) -> Result<String, String> {
    let (mut email_tok_buf, mut email_tok_len) = ([0_u8; 1024], 0_usize);
    // SAFETY: generate and confirm email token.
    check_ok(
        unsafe {
            mandrill_identity_generate_email_token(
                rt, user_id.as_ptr(), user_id.len(),
                email_tok_buf.as_mut_ptr(), email_tok_buf.len(), &raw mut email_tok_len,
            )
        },
        "r14 generate_email_token",
    )?;
    check_ok(
        unsafe {
            mandrill_identity_confirm_email(rt, user_id.as_ptr(), user_id.len(), email_tok_buf.as_ptr(), email_tok_len)
        },
        "r14 confirm_email",
    )?;
    let (mut shared_key_buf, mut shared_key_len) = ([0_u8; 256], 0_usize);
    let (mut codes_buf, mut codes_len) = ([0_u8; 2048], 0_usize);
    check_ok(
        unsafe {
            mandrill_identity_mfa_enable_totp(
                rt, session_cookie.as_ptr(), session_cookie.len(),
                shared_key_buf.as_mut_ptr(), shared_key_buf.len(), &raw mut shared_key_len,
                codes_buf.as_mut_ptr(), codes_buf.len(), &raw mut codes_len,
            )
        },
        "r14 mfa_enable_totp",
    )?;
    assert!(shared_key_len > 0);
    let codes_slice = codes_buf.get(..codes_len).ok_or_else(|| "invalid recovery codes len".to_owned())?;
    let codes_text = core::str::from_utf8(codes_slice).map_err(|err| err.to_string())?;
    codes_text
        .split(['\n', ','])
        .map(str::trim)
        .find(|entry| !entry.is_empty())
        .map(str::to_owned)
        .ok_or_else(|| "missing recovery code".to_owned())
}

#[test]
fn phase_r14_mfa_non_bypass_recovery_codes_and_email_confirm() -> Result<(), String> {
    let rt = create_full_runtime()?;
    let pool_id = open_r13_memory_pool(rt)?;
    r14_init_v2(rt, pool_id)?;

    let email = "mfa-r14@example.test";
    let user_id = r14_signup_user(rt, email, R14_VALID_PASSWORD)?;
    let session_cookie = r14_login_async_cookie(rt, email, R14_VALID_PASSWORD, 1411)?;
    let first_recovery = r14_confirm_email_and_enable_totp(rt, &user_id, &session_cookie)?;

    let pending_first = r14_login_expect_pending_2fa(rt, email, R14_VALID_PASSWORD)?;
    let (mut mfa_cookie_buf, mut mfa_cookie_len) = ([0_u8; 4096], 0_usize);
    let bogus_totp = "000000";
    // SAFETY: bogus TOTP code must be rejected.
    let bogus_rc = unsafe {
        mandrill_identity_mfa_verify_totp(
            rt, pending_first.as_ptr(), pending_first.len(), bogus_totp.as_ptr(), bogus_totp.len(),
            mfa_cookie_buf.as_mut_ptr(), mfa_cookie_buf.len(), &raw mut mfa_cookie_len,
        )
    };
    assert_ne!(bogus_rc, MandrillStatus::Ok.as_i32());

    let pending_second = r14_login_expect_pending_2fa(rt, email, R14_VALID_PASSWORD)?;
    check_ok(
        unsafe {
            mandrill_identity_mfa_consume_recovery_code(
                rt, pending_second.as_ptr(), pending_second.len(),
                first_recovery.as_ptr(), first_recovery.len(),
                mfa_cookie_buf.as_mut_ptr(), mfa_cookie_buf.len(), &raw mut mfa_cookie_len,
            )
        },
        "r14 mfa_consume_recovery_code",
    )?;
    let mut auth_ctx = empty_auth_ctx();
    check_ok(
        unsafe { mandrill_identity_authenticate_cookie(rt, mfa_cookie_buf.as_ptr(), mfa_cookie_len, &raw mut auth_ctx) },
        "r14 authenticate mfa cookie",
    )?;
    assert_eq!(auth_ctx.is_authenticated, 1);

    let pending_replay = r14_login_expect_pending_2fa(rt, email, R14_VALID_PASSWORD)?;
    let replay_rc = unsafe {
        mandrill_identity_mfa_consume_recovery_code(
            rt, pending_replay.as_ptr(), pending_replay.len(),
            first_recovery.as_ptr(), first_recovery.len(),
            mfa_cookie_buf.as_mut_ptr(), mfa_cookie_buf.len(), &raw mut mfa_cookie_len,
        )
    };
    assert_ne!(replay_rc, MandrillStatus::Ok.as_i32());
    check_ok(unsafe { mandrill_sql_pool_close(rt, pool_id) }, "r14 close mfa pool")?;
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

fn r14_verify_bearer_lifecycle(
    rt: *mut MandrillRuntime,
    email: &str,
    password: &str,
) -> Result<(), String> {
    let (mut access_buf, mut access_len) = ([0_u8; 2048], 0_usize);
    let (mut refresh_buf, mut refresh_len) = ([0_u8; 2048], 0_usize);
    // SAFETY: issue bearer tokens.
    check_ok(
        unsafe {
            mandrill_identity_bearer_issue(
                rt,
                email.as_ptr(),
                email.len(),
                password.as_ptr(),
                password.len(),
                access_buf.as_mut_ptr(),
                access_buf.len(),
                &raw mut access_len,
                refresh_buf.as_mut_ptr(),
                refresh_buf.len(),
                &raw mut refresh_len,
            )
        },
        "r14 bearer_issue",
    )?;
    assert!(access_len > 0 && refresh_len > 0);
    let initial_refresh = refresh_buf
        .get(..refresh_len)
        .ok_or_else(|| "invalid refresh len".to_owned())?
        .to_vec();

    let (mut next_access_buf, mut next_access_len) = ([0_u8; 2048], 0_usize);
    let (mut next_refresh_buf, mut next_refresh_len) = ([0_u8; 2048], 0_usize);
    check_ok(
        unsafe {
            mandrill_identity_bearer_refresh(
                rt,
                initial_refresh.as_ptr(),
                initial_refresh.len(),
                next_access_buf.as_mut_ptr(),
                next_access_buf.len(),
                &raw mut next_access_len,
                next_refresh_buf.as_mut_ptr(),
                next_refresh_buf.len(),
                &raw mut next_refresh_len,
            )
        },
        "r14 bearer_refresh",
    )?;
    assert!(next_access_len > 0 && next_refresh_len > 0);
    let next_refresh = next_refresh_buf
        .get(..next_refresh_len)
        .ok_or_else(|| "invalid next refresh len".to_owned())?
        .to_vec();

    check_ok(
        unsafe { mandrill_identity_bearer_logout(rt, next_refresh.as_ptr(), next_refresh.len()) },
        "r14 bearer_logout",
    )?;
    let revoked_rc = unsafe {
        mandrill_identity_bearer_refresh(
            rt,
            next_refresh.as_ptr(),
            next_refresh.len(),
            next_access_buf.as_mut_ptr(),
            next_access_buf.len(),
            &raw mut next_access_len,
            next_refresh_buf.as_mut_ptr(),
            next_refresh_buf.len(),
            &raw mut next_refresh_len,
        )
    };
    assert_ne!(revoked_rc, MandrillStatus::Ok.as_i32());
    Ok(())
}

fn r14_verify_render_ui_page(rt: *mut MandrillRuntime) -> Result<(), String> {
    let csrf_tok = "r14-csrf-token-xyz";
    let ui_msg = "Sign in to continue";
    let (mut html_buf, mut html_len) = ([0_u8; 16_384], 0_usize);
    // SAFETY: live runtime and valid UI rendering output buffer.
    check_ok(
        unsafe {
            mandrill_identity_render_ui_page(
                rt,
                MandrillIdentityUiPage::Login as u32,
                csrf_tok.as_ptr(),
                csrf_tok.len(),
                ui_msg.as_ptr(),
                ui_msg.len(),
                html_buf.as_mut_ptr(),
                html_buf.len(),
                &raw mut html_len,
            )
        },
        "r14 render_ui_page",
    )?;
    let html_bytes = html_buf.get(..html_len).ok_or_else(|| "invalid html len".to_owned())?;
    let html_text = core::str::from_utf8(html_bytes).map_err(|err| err.to_string())?;
    assert!(html_text.contains(csrf_tok) && html_text.contains("<form"));
    Ok(())
}

fn r14_verify_scoped_pages(
    rt: *mut MandrillRuntime,
    user_id: &str,
    actor_cookie: &str,
) -> Result<(), String> {
    let perm = "identity.admin";
    let (mut page_buf, mut page_len) = ([0_u8; 8192], 0_usize);
    for invalid_limit in [0_u32, 201_u32] {
        // SAFETY: verify limit bounds enforced on both scoped pagination endpoints.
        assert_ne!(
            unsafe {
                mandrill_identity_accounts_page_scoped(
                    rt, actor_cookie.as_ptr(), actor_cookie.len(), b"".as_ptr(), 0,
                    invalid_limit, perm.as_ptr(), perm.len(),
                    page_buf.as_mut_ptr(), page_buf.len(), &raw mut page_len,
                )
            },
            MandrillStatus::Ok.as_i32(),
        );
        assert_ne!(
            unsafe {
                mandrill_identity_roles_page_scoped(
                    rt, actor_cookie.as_ptr(), actor_cookie.len(), b"".as_ptr(), 0,
                    invalid_limit, perm.as_ptr(), perm.len(),
                    page_buf.as_mut_ptr(), page_buf.len(), &raw mut page_len,
                )
            },
            MandrillStatus::Ok.as_i32(),
        );
    }
    assert_ne!(
        unsafe {
            mandrill_identity_accounts_page_scoped(
                rt, actor_cookie.as_ptr(), actor_cookie.len(), b"".as_ptr(), 0,
                20, perm.as_ptr(), perm.len(),
                page_buf.as_mut_ptr(), page_buf.len(), &raw mut page_len,
            )
        },
        MandrillStatus::Ok.as_i32(),
    );
    check_ok(
        unsafe {
            mandrill_identity_grant_role_claim(
                rt, user_id.as_ptr(), user_id.len(),
                b"r14-admin".as_ptr(), 9, perm.as_ptr(), perm.len(),
            )
        },
        "r14 grant admin claim",
    )?;
    check_ok(
        unsafe {
            mandrill_identity_accounts_page_scoped(
                rt, actor_cookie.as_ptr(), actor_cookie.len(), b"".as_ptr(), 0,
                20, perm.as_ptr(), perm.len(),
                page_buf.as_mut_ptr(), page_buf.len(), &raw mut page_len,
            )
        },
        "r14 accounts_page_scoped authorized",
    )?;
    assert!(page_len >= 4);
    check_ok(
        unsafe {
            mandrill_identity_roles_page_scoped(
                rt, actor_cookie.as_ptr(), actor_cookie.len(), b"".as_ptr(), 0,
                20, perm.as_ptr(), perm.len(),
                page_buf.as_mut_ptr(), page_buf.len(), &raw mut page_len,
            )
        },
        "r14 roles_page_scoped authorized",
    )?;
    assert!(page_len >= 4);
    r14_verify_render_ui_page(rt)
}

fn r14_verify_external_and_passkey(
    rt: *mut MandrillRuntime,
    email: &str,
    actor_cookie: &[u8],
) -> Result<(), String> {
    let (mut ext_cookie_buf, mut ext_cookie_len) = ([0_u8; 4096], 0_usize);
    // SAFETY: fail-closed rejection BEFORE configuring external provider.
    let unconfigured_ext_rc = unsafe {
        mandrill_identity_external_login(
            rt, b"oidc".as_ptr(), 4, b"ext-key-14".as_ptr(), 10,
            email.as_ptr(), email.len(),
            ext_cookie_buf.as_mut_ptr(), ext_cookie_buf.len(), &raw mut ext_cookie_len,
        )
    };
    assert_ne!(unconfigured_ext_rc, MandrillStatus::Ok.as_i32());

    let (mut json_buf, mut json_len) = ([0_u8; 8192], 0_usize);
    // SAFETY: fail-closed rejection BEFORE configuring Passkey RP.
    let unconfigured_pk_rc = unsafe {
        mandrill_identity_passkey_login_options(
            rt, email.as_ptr(), email.len(),
            json_buf.as_mut_ptr(), json_buf.len(), &raw mut json_len,
        )
    };
    assert_ne!(unconfigured_pk_rc, MandrillStatus::Ok.as_i32());

    let ext_signing_key = b"r14-external-signing-key-32bytes";
    check_ok(
        unsafe {
            mandrill_runtime::mandrill_identity_configure_external_provider(
                rt, b"oidc".as_ptr(), 4, ext_signing_key.as_ptr(), ext_signing_key.len(),
            )
        },
        "r14 configure_external_provider",
    )?;
    let (mut assertion_buf, mut assertion_len) = ([0_u8; 4096], 0_usize);
    check_ok(
        unsafe {
            mandrill_runtime::mandrill_identity_sign_external_assertion(
                rt, b"oidc".as_ptr(), 4, b"ext-key-14".as_ptr(), 10,
                email.as_ptr(), email.len(), 300,
                assertion_buf.as_mut_ptr(), assertion_buf.len(), &raw mut assertion_len,
            )
        },
        "r14 sign_external_assertion",
    )?;
    assert!(assertion_len > 0);
    check_ok(
        unsafe {
            mandrill_runtime::mandrill_identity_external_link(
                rt, actor_cookie.as_ptr(), actor_cookie.len(),
                b"oidc".as_ptr(), 4, assertion_buf.as_ptr(), assertion_len,
            )
        },
        "r14 external_link",
    )?;
    // SAFETY: verified signed external login issues valid session cookie.
    check_ok(
        unsafe {
            mandrill_identity_external_login(
                rt, b"oidc".as_ptr(), 4, assertion_buf.as_ptr(), assertion_len,
                email.as_ptr(), email.len(),
                ext_cookie_buf.as_mut_ptr(), ext_cookie_buf.len(), &raw mut ext_cookie_len,
            )
        },
        "r14 external_login",
    )?;
    assert!(ext_cookie_len > 0);
    Ok(())
}

fn r14_verify_passkey_and_gdpr(
    rt: *mut MandrillRuntime,
    email: &str,
    actor_cookie: &[u8],
) -> Result<(), String> {
    let (mut json_buf, mut json_len) = ([0_u8; 8192], 0_usize);
    check_ok(
        unsafe {
            mandrill_runtime::mandrill_identity_configure_passkeys(
                rt, b"example.test".as_ptr(), 12, b"R14 Example".as_ptr(), 11,
                b"https://example.test".as_ptr(), 20, 1,
            )
        },
        "r14 configure_passkeys",
    )?;
    check_ok(
        unsafe {
            mandrill_identity_passkey_login_options(
                rt, email.as_ptr(), email.len(),
                json_buf.as_mut_ptr(), json_buf.len(), &raw mut json_len,
            )
        },
        "r14 passkey_login_options",
    )?;
    assert!(json_len > 2);
    let bogus_assertion = "{}";
    let (mut passkey_cookie_buf, mut passkey_cookie_len) = ([0_u8; 4096], 0_usize);
    let passkey_rc = unsafe {
        mandrill_identity_passkey_login(
            rt, bogus_assertion.as_ptr(), bogus_assertion.len(),
            passkey_cookie_buf.as_mut_ptr(), passkey_cookie_buf.len(), &raw mut passkey_cookie_len,
        )
    };
    assert_ne!(passkey_rc, MandrillStatus::Ok.as_i32());

    check_ok(
        unsafe {
            mandrill_identity_personal_data_job(
                rt, actor_cookie.as_ptr(), actor_cookie.len(),
                json_buf.as_mut_ptr(), json_buf.len(), &raw mut json_len,
            )
        },
        "r14 personal_data_job",
    )?;
    assert!(json_len > 2);
    Ok(())
}

#[test]
fn phase_r14_bearer_external_passkey_gdpr_scoped_pages_and_ui() -> Result<(), String> {
    let rt = create_full_runtime()?;
    let pool_id = open_r13_memory_pool(rt)?;
    r14_init_v2(rt, pool_id)?;

    let email = "flows-r14@example.test";
    let user_id = r14_signup_user(rt, email, R14_VALID_PASSWORD)?;
    let actor_cookie = r14_login_async_cookie(rt, email, R14_VALID_PASSWORD, 1421)?;
    r14_verify_bearer_lifecycle(rt, email, R14_VALID_PASSWORD)?;
    r14_verify_external_and_passkey(rt, email, actor_cookie.as_bytes())?;
    r14_verify_passkey_and_gdpr(rt, email, actor_cookie.as_bytes())?;

    r14_verify_scoped_pages(rt, &user_id, &actor_cookie)?;
    check_ok(unsafe { mandrill_sql_pool_close(rt, pool_id) }, "r14 close flows pool")?;
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

// ===========================================================================
// Phase R15: Full `crates/effect_html` (25+) & `crates/effect_cms` (16) Tests
// ===========================================================================

fn r15_make_sink_with_markup(
    rt: *mut MandrillRuntime,
    tag: &str,
    text: &str,
) -> Result<u64, String> {
    let mut sid: u64 = 0;
    // SAFETY: live runtime and valid sink id out-pointer.
    check_ok(unsafe { mandrill_html_sink_create(rt, 4096, &raw mut sid) }, "r15 sink_create")?;
    check_ok(
        unsafe { mandrill_html_sink_open_tag(rt, sid, tag.as_ptr(), tag.len(), 0) },
        "r15 open_tag",
    )?;
    check_ok(
        unsafe { mandrill_html_sink_text(rt, sid, text.as_ptr(), text.len()) },
        "r15 sink_text",
    )?;
    check_ok(
        unsafe { mandrill_html_sink_close_tag(rt, sid, tag.as_ptr(), tag.len()) },
        "r15 close_tag",
    )?;
    Ok(sid)
}

fn r15_finish_sink_utf8(rt: *mut MandrillRuntime, sid: u64) -> Result<String, String> {
    let (mut buf, mut out_len) = ([0_u8; 8192], 0_usize);
    // SAFETY: live runtime and valid output buffer.
    check_ok(
        unsafe { mandrill_html_sink_finish(rt, sid, buf.as_mut_ptr(), buf.len(), &raw mut out_len) },
        "r15 sink_finish",
    )?;
    slice_utf8(&buf, out_len)
}

fn r15_inject_get(rt: *mut MandrillRuntime, path: &str) -> Result<u64, String> {
    let mut req_id: u64 = 0;
    let method = "GET";
    // SAFETY: live runtime and valid slices.
    check_ok(
        unsafe {
            mandrill_server_inject_synthetic_request(
                rt,
                method.as_ptr(),
                method.len(),
                path.as_ptr(),
                path.len(),
                b"".as_ptr(),
                0,
                core::ptr::null(),
                0,
                core::ptr::null(),
                0,
                &raw mut req_id,
            )
        },
        "r15 inject GET",
    )?;
    let _ev = wait_one_event(rt)?;
    Ok(req_id)
}

fn r15_read_syn_resp(rt: *mut MandrillRuntime, req_id: u64) -> Result<(u16, String, String), String> {
    let mut status: u16 = 0;
    let (mut hdrs, mut hdrs_len) = ([0_u8; 4096], 0_usize);
    let (mut body, mut body_len) = ([0_u8; 8192], 0_usize);
    // SAFETY: live runtime and valid output buffers.
    check_ok(
        unsafe {
            mandrill_server_read_synthetic_response(
                rt,
                req_id,
                &raw mut status,
                hdrs.as_mut_ptr(),
                hdrs.len(),
                &raw mut hdrs_len,
                body.as_mut_ptr(),
                body.len(),
                &raw mut body_len,
            )
        },
        "r15 read synthetic response",
    )?;
    Ok((
        status,
        slice_utf8(&hdrs, hdrs_len)?,
        slice_utf8(&body, body_len)?,
    ))
}

fn r15_html_configure_and_stats(rt: *mut MandrillRuntime) -> Result<(), String> {
    let cfg = MandrillHtmlRuntimeConfig {
        max_concurrent_streams: 3,
        max_concurrent_suspense: 2,
        max_boundaries_per_suspense: 4,
        max_prefix_bytes: 8192,
        max_suffix_bytes: 4096,
        max_chunk_bytes: 16_384,
        max_sse_frame_bytes: 8192,
        panic_message_bytes: 256,
    };
    // SAFETY: live runtime and valid config pointer.
    check_ok(
        unsafe { mandrill_html_runtime_configure(rt, &raw const cfg) },
        "r15 html_runtime_configure",
    )?;
    let mut stats = MandrillHtmlRuntimeStats::default();
    check_ok(
        unsafe { mandrill_html_runtime_stats(rt, &raw mut stats) },
        "r15 html_runtime_stats",
    )?;
    assert_eq!(stats.configured, 1);
    assert_eq!(stats.chunk_pool_capacity, 2 * 3 + 2 * (4 + 2));
    assert_eq!(stats.suspense_lanes_capacity, 2);
    assert!(stats.total_partition_bytes > 0);
    Ok(())
}

fn r15_html_security_and_ui_sdk() -> Result<(), String> {
    let mut is_safe: u32 = 0;
    let good_url = "https://ok";
    // SAFETY: valid slices and output scalar pointer.
    check_ok(
        unsafe { mandrill_html_check_safe_url(good_url.as_ptr(), good_url.len(), &raw mut is_safe) },
        "r15 check_safe_url ok",
    )?;
    assert_eq!(is_safe, 1);
    let bad_url = "javascript:alert(1)";
    check_ok(
        unsafe { mandrill_html_check_safe_url(bad_url.as_ptr(), bad_url.len(), &raw mut is_safe) },
        "r15 check_safe_url bad",
    )?;
    assert_eq!(is_safe, 0);

    let mut is_url_attr: u32 = 0;
    let xlink = "xlink:href";
    check_ok(
        unsafe { mandrill_html_is_url_attr(xlink.as_ptr(), xlink.len(), &raw mut is_url_attr) },
        "r15 is_url_attr xlink",
    )?;
    assert_eq!(is_url_attr, 1);
    let data_x = "data-x";
    check_ok(
        unsafe { mandrill_html_is_url_attr(data_x.as_ptr(), data_x.len(), &raw mut is_url_attr) },
        "r15 is_url_attr data-x",
    )?;
    assert_eq!(is_url_attr, 0);

    let mut count: u32 = 0;
    check_ok(
        unsafe { mandrill_html_ui_sdk_component_count(&raw mut count) },
        "r15 ui_sdk_component_count",
    )?;
    assert_eq!(count, MANDRILL_HTML_UI_SDK_COMPONENT_COUNT);
    assert_eq!(count, 34);
    let (mut nbuf, mut nlen) = ([0_u8; 128], 0_usize);
    check_ok(
        unsafe { mandrill_html_ui_sdk_component_name(0, nbuf.as_mut_ptr(), nbuf.len(), &raw mut nlen) },
        "r15 ui_sdk name 0",
    )?;
    assert!(nlen > 0);
    check_ok(
        unsafe { mandrill_html_ui_sdk_component_name(33, nbuf.as_mut_ptr(), nbuf.len(), &raw mut nlen) },
        "r15 ui_sdk name 33",
    )?;
    assert!(nlen > 0);
    let oob_rc =
        unsafe { mandrill_html_ui_sdk_component_name(34, nbuf.as_mut_ptr(), nbuf.len(), &raw mut nlen) };
    assert_ne!(oob_rc, MandrillStatus::Ok.as_i32());
    Ok(())
}

fn r15_html_sink_checked_writes(rt: *mut MandrillRuntime) -> Result<(), String> {
    let (loc, key, msg) = ("en", "r15.hello", "Hello R15");
    // SAFETY: register and pin i18n message for localized sink write.
    check_ok(
        unsafe {
            mandrill_web_i18n_register(
                rt, loc.as_ptr(), loc.len(), key.as_ptr(), key.len(), msg.as_ptr(), msg.len(),
            )
        },
        "r15 i18n_register",
    )?;
    let mut gen_id: u64 = 0;
    check_ok(unsafe { mandrill_web_i18n_publish(rt, &raw mut gen_id) }, "r15 i18n_publish")?;

    let mut sid: u64 = 0;
    check_ok(unsafe { mandrill_html_sink_create(rt, 8192, &raw mut sid) }, "r15 checked sink")?;
    let cmt_ok = "safe comment";
    check_ok(
        unsafe { mandrill_html_sink_write_comment(rt, sid, cmt_ok.as_ptr(), cmt_ok.len()) },
        "r15 comment ok",
    )?;
    let cmt_bad = "bad --> breakout";
    assert_ne!(
        unsafe { mandrill_html_sink_write_comment(rt, sid, cmt_bad.as_ptr(), cmt_bad.len()) },
        MandrillStatus::Ok.as_i32(),
    );
    let (stag, sbody_ok, sbody_bad) = ("script", "var x = 1;", "a</script>b");
    check_ok(
        unsafe {
            mandrill_html_sink_write_raw_text(
                rt, sid, stag.as_ptr(), stag.len(), sbody_ok.as_ptr(), sbody_ok.len(),
            )
        },
        "r15 raw_text ok",
    )?;
    assert_ne!(
        unsafe {
            mandrill_html_sink_write_raw_text(
                rt, sid, stag.as_ptr(), stag.len(), sbody_bad.as_ptr(), sbody_bad.len(),
            )
        },
        MandrillStatus::Ok.as_i32(),
    );
    let ld = r#"{"@type":"WebPage","name":"R15"}"#;
    check_ok(
        unsafe { mandrill_html_sink_write_ld_json(rt, sid, ld.as_ptr(), ld.len()) },
        "r15 ld_json",
    )?;
    let inner_sid = r15_make_sink_with_markup(rt, "span", "shadow")?;
    let sd_cfg = MandrillHtmlSuspenseConfig {
        shadow_mode: MandrillShadowRootMode::Closed as u32,
        delegates_focus: 1,
        ..MandrillHtmlSuspenseConfig::defaults()
    };
    check_ok(
        unsafe { mandrill_html_sink_write_shadow_root(rt, sid, &raw const sd_cfg, inner_sid) },
        "r15 shadow_root",
    )?;
    check_ok(
        unsafe {
            mandrill_html_sink_write_localized(
                rt, sid, gen_id, loc.as_ptr(), loc.len(), key.as_ptr(), key.len(),
                core::ptr::null(), 0,
            )
        },
        "r15 sink_write_localized",
    )?;
    let nonce = "r15-nonce-abc";
    check_ok(
        unsafe { mandrill_html_sink_write_ui_sdk_csp_meta(rt, sid, nonce.as_ptr(), nonce.len()) },
        "r15 ui_sdk_csp_meta",
    )?;
    let html = r15_finish_sink_utf8(rt, sid)?;
    assert!(html.contains("<!--safe comment-->") || html.contains("safe comment"));
    assert!(html.contains("application/ld+json"));
    assert!(html.contains("shadowrootmode=\"closed\""));
    assert!(html.contains("Hello R15"));
    assert!(html.contains("r15-nonce-abc"));
    Ok(())
}

fn r15_html_datastar_v2(rt: *mut MandrillRuntime) -> Result<(), String> {
    let sid = r15_make_sink_with_markup(rt, "div", "hi")?;
    let opts_ok = MandrillDatastarPatchOptions {
        mode: MandrillDatastarMode::Outer as u32,
        use_view_transition: 1,
        only_if_missing: 0,
        pad: 0,
        selector: bs_str("#panel"),
        event_id: bs_str("ev-1"),
        if_missing_policy: bs_str(""),
    };
    let (mut buf, mut out_len) = ([0_u8; 4096], 0_usize);
    // SAFETY: live runtime, valid options struct, valid output buffer.
    check_ok(
        unsafe {
            mandrill_html_datastar_patch_elements_v2(
                rt, &raw const opts_ok, sid, buf.as_mut_ptr(), buf.len(), &raw mut out_len,
            )
        },
        "r15 datastar_patch_elements_v2",
    )?;
    let frame_text = slice_utf8(&buf, out_len)?;
    assert!(frame_text.contains("id: ev-1"));
    assert!(frame_text.contains("useViewTransition true"));

    let bad_sid = r15_make_sink_with_markup(rt, "div", "bad")?;
    let opts_bad = MandrillDatastarPatchOptions {
        event_id: bs_str("bad\nid"),
        ..opts_ok
    };
    let bad_rc = unsafe {
        mandrill_html_datastar_patch_elements_v2(
            rt, &raw const opts_bad, bad_sid, buf.as_mut_ptr(), buf.len(), &raw mut out_len,
        )
    };
    assert_ne!(bad_rc, MandrillStatus::Ok.as_i32());

    let (sig_json, sig_ev) = (r#"{"count":1}"#, "sig-1");
    check_ok(
        unsafe {
            mandrill_html_datastar_patch_signals_v2(
                rt, sig_json.as_ptr(), sig_json.len(), 1,
                sig_ev.as_ptr(), sig_ev.len(),
                buf.as_mut_ptr(), buf.len(), &raw mut out_len,
            )
        },
        "r15 datastar_patch_signals_v2",
    )?;
    let sig_text = slice_utf8(&buf, out_len)?;
    assert!(sig_text.contains("id: sig-1"));
    assert!(sig_text.contains("onlyIfMissing true"));

    let (rem_sel, rem_ev) = ("#gone", "rem-1");
    check_ok(
        unsafe {
            mandrill_html_datastar_remove_elements(
                rt, rem_sel.as_ptr(), rem_sel.len(), rem_ev.as_ptr(), rem_ev.len(),
                buf.as_mut_ptr(), buf.len(), &raw mut out_len,
            )
        },
        "r15 datastar_remove_elements",
    )?;
    let rem_text = slice_utf8(&buf, out_len)?;
    assert!(rem_text.contains("id: rem-1"));
    assert!(rem_text.contains("mode remove"));
    assert!(rem_text.contains("selector #gone"));
    Ok(())
}

#[test]
fn phase_r15_html_runtime_security_ui_sdk_and_datastar_v2() -> Result<(), String> {
    let rt = create_full_runtime()?;
    r15_html_configure_and_stats(rt)?;
    r15_html_security_and_ui_sdk()?;
    r15_html_sink_checked_writes(rt)?;
    r15_html_datastar_v2(rt)?;
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

fn r15_html_suspense_v2_and_abort(rt: *mut MandrillRuntime) -> Result<(), String> {
    let cfg = MandrillHtmlSuspenseConfig {
        shadow_mode: MandrillShadowRootMode::Closed as u32,
        delegates_focus: 1,
        max_boundaries: 2,
        ..MandrillHtmlSuspenseConfig::defaults()
    };
    let mut stream_id: u64 = 0;
    // SAFETY: live runtime and valid config.
    check_ok(
        unsafe { mandrill_html_suspense_begin_v2(rt, &raw const cfg, &raw mut stream_id) },
        "r15 suspense_begin_v2",
    )?;
    let slot_ok = MandrillHtmlSuspenseSlotV2 {
        slot_index: 0,
        fault_kind: MandrillHtmlSlotFaultKind::Ok as u32,
        delay_ms: 1,
        timeout_ms: 0,
        slot_name: bs_str("s0"),
        ok_markup: bs_str("ok-markup"),
        err_markup: bs_str("unused-err"),
        timeout_markup: bs_str("unused-to"),
    };
    let slot_err = MandrillHtmlSuspenseSlotV2 {
        slot_index: 1,
        fault_kind: MandrillHtmlSlotFaultKind::ExpectedError as u32,
        delay_ms: 1,
        timeout_ms: 0,
        slot_name: bs_str("s1"),
        ok_markup: bs_str("unused-ok"),
        err_markup: bs_str("err-markup"),
        timeout_markup: bs_str("unused-to"),
    };
    check_ok(
        unsafe { mandrill_html_suspense_submit_slot_v2(rt, stream_id, 1501, &raw const slot_ok) },
        "r15 submit slot 0",
    )?;
    check_ok(
        unsafe { mandrill_html_suspense_submit_slot_v2(rt, stream_id, 1502, &raw const slot_err) },
        "r15 submit slot 1",
    )?;
    let _e1 = wait_one_event(rt)?;
    let _e2 = wait_one_event(rt)?;
    let (mut buf, mut out_len) = ([0_u8; 8192], 0_usize);
    check_ok(
        unsafe { mandrill_html_suspense_finish(rt, stream_id, buf.as_mut_ptr(), buf.len(), &raw mut out_len) },
        "r15 suspense_finish",
    )?;
    let html = slice_utf8(&buf, out_len)?;
    assert!(html.contains("shadowrootmode=\"closed\""));
    assert!(html.contains("ok-markup"));
    assert!(html.contains("err-markup"));

    let mut abort_id: u64 = 0;
    check_ok(
        unsafe { mandrill_html_suspense_begin_v2(rt, &raw const cfg, &raw mut abort_id) },
        "r15 suspense_begin_v2 abort",
    )?;
    check_ok(unsafe { mandrill_html_suspense_abort(rt, abort_id) }, "r15 suspense_abort")?;
    Ok(())
}

fn r15_html_http_suspense_v2(rt: *mut MandrillRuntime) -> Result<(), String> {
    let cfg = MandrillHtmlSuspenseConfig {
        shadow_mode: MandrillShadowRootMode::Closed as u32,
        delegates_focus: 1,
        ..MandrillHtmlSuspenseConfig::defaults()
    };
    let req_id = r15_inject_get(rt, "/r15-suspense")?;
    let p_sid = r15_make_sink_with_markup(rt, "div", "prefix")?;
    let s_sid = r15_make_sink_with_markup(rt, "footer", "suffix")?;
    // SAFETY: live runtime, valid request id, valid sink ids and config.
    check_ok(
        unsafe { mandrill_html_http_suspense_begin_v2(rt, req_id, p_sid, s_sid, 2, &raw const cfg) },
        "r15 http_suspense_begin_v2",
    )?;
    let c0 = r15_make_sink_with_markup(rt, "p", "slot0")?;
    let c1 = r15_make_sink_with_markup(rt, "p", "err1")?;
    let (mut done0, mut done1) = (0_u32, 0_u32);
    check_ok(
        unsafe {
            mandrill_html_http_suspense_resolve_slot_v2(
                rt, req_id, b"s0".as_ptr(), 2, c0,
                MandrillHtmlSlotFaultKind::Ok as u32, &raw mut done0,
            )
        },
        "r15 resolve slot 0",
    )?;
    assert_eq!(done0, 0);
    check_ok(
        unsafe {
            mandrill_html_http_suspense_resolve_slot_v2(
                rt, req_id, b"s1".as_ptr(), 2, c1,
                MandrillHtmlSlotFaultKind::ExpectedError as u32, &raw mut done1,
            )
        },
        "r15 resolve slot 1",
    )?;
    assert_eq!(done1, 1);
    let (status, hdrs, body) = r15_read_syn_resp(rt, req_id)?;
    assert_eq!(status, 200);
    assert!(hdrs.to_ascii_lowercase().contains("cache-control: no-cache"));
    assert!(body.contains("slot0") && body.contains("err1"));

    let req_abort = r15_inject_get(rt, "/r15-suspense-abort")?;
    let ap = r15_make_sink_with_markup(rt, "div", "p")?;
    let as_sid = r15_make_sink_with_markup(rt, "div", "s")?;
    check_ok(
        unsafe { mandrill_html_http_suspense_begin_v2(rt, req_abort, ap, as_sid, 1, &raw const cfg) },
        "r15 http_suspense_begin_v2 abort",
    )?;
    check_ok(unsafe { mandrill_html_http_suspense_abort(rt, req_abort) }, "r15 http_suspense_abort")?;
    Ok(())
}

fn r15_make_progressive_shell(rt: *mut MandrillRuntime) -> Result<u64, String> {
    let mut sid: u64 = 0;
    // SAFETY: live runtime and valid sink id pointer.
    check_ok(unsafe { mandrill_html_sink_create(rt, 4096, &raw mut sid) }, "r15 prog shell")?;
    check_ok(
        unsafe { mandrill_html_sink_open_tag(rt, sid, b"main".as_ptr(), 4, 0) },
        "r15 prog open",
    )?;
    check_ok(unsafe { mandrill_html_sink_stream_outlet(rt, sid) }, "r15 prog outlet")?;
    check_ok(
        unsafe { mandrill_html_sink_close_tag(rt, sid, b"main".as_ptr(), 4) },
        "r15 prog close",
    )?;
    Ok(sid)
}

fn r15_html_progressive_stream_outlet(rt: *mut MandrillRuntime) -> Result<(), String> {
    let req_id = r15_inject_get(rt, "/r15-progressive")?;
    let shell_sid = r15_make_progressive_shell(rt)?;
    let mut prog_id: u64 = 0;
    // SAFETY: live runtime and valid request/shell sink ids.
    check_ok(
        unsafe { mandrill_html_progressive_begin(rt, req_id, shell_sid, &raw mut prog_id) },
        "r15 progressive_begin",
    )?;
    let chunk_sid = r15_make_sink_with_markup(rt, "p", "streamed-item")?;
    check_ok(
        unsafe { mandrill_html_progressive_emit_outlet(rt, prog_id, chunk_sid) },
        "r15 progressive_emit_outlet",
    )?;
    check_ok(unsafe { mandrill_html_progressive_finish(rt, prog_id) }, "r15 progressive_finish")?;
    let (status, _hdrs, body) = r15_read_syn_resp(rt, req_id)?;
    assert_eq!(status, 200);
    assert!(body.contains("<main>") && body.contains("streamed-item") && body.contains("</main>"));

    let req_abort = r15_inject_get(rt, "/r15-progressive-abort")?;
    let shell_abort = r15_make_progressive_shell(rt)?;
    let mut abort_id: u64 = 0;
    check_ok(
        unsafe { mandrill_html_progressive_begin(rt, req_abort, shell_abort, &raw mut abort_id) },
        "r15 progressive_begin abort",
    )?;
    check_ok(unsafe { mandrill_html_progressive_abort(rt, abort_id) }, "r15 progressive_abort")?;
    Ok(())
}

#[test]
fn phase_r15_html_suspense_v2_and_progressive_stream_outlet() -> Result<(), String> {
    let rt = create_full_runtime()?;
    r15_html_configure_and_stats(rt)?;
    r15_html_suspense_v2_and_abort(rt)?;
    r15_html_http_suspense_v2(rt)?;
    r15_html_progressive_stream_outlet(rt)?;
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

fn r15_register_cms_resource(
    rt: *mut MandrillRuntime,
    kind: &str,
    prefix: &str,
) -> Result<(), String> {
    let spec = MandrillCmsResourceSpec {
        kind: bs_str(kind),
        singular_label: bs_str(kind),
        plural_label: bs_str(kind),
        permission_prefix: bs_str(prefix),
        default_page_size: 20,
        flags: 0b0111,
    };
    // SAFETY: live runtime and valid resource spec.
    check_ok(
        unsafe { mandrill_cms_register_resource(rt, &raw const spec) },
        "r15 cms_register_resource",
    )
}

fn r15_cms_access_check_matrix(rt: *mut MandrillRuntime) -> Result<(), String> {
    let cases = [
        (0_u32, "", "", "", "", 1_u64, 1_u64, MandrillCmsAccessAction::View,
         MandrillCmsAccessDecisionKind::Unauthorized, 401_u32, 0_u32),
        (1, "u1", "posts:view", "", "", 1, 1, MandrillCmsAccessAction::Edit,
         MandrillCmsAccessDecisionKind::ForbiddenRbac, 403, 0),
        (1, "u1", "posts:edit", "", "tok", 1, 1, MandrillCmsAccessAction::Edit,
         MandrillCmsAccessDecisionKind::ForbiddenCsrf, 403, 0),
        (1, "u1", "posts:edit", "tok", "tok", 2, 1, MandrillCmsAccessAction::Edit,
         MandrillCmsAccessDecisionKind::StaleRevision, 409, 0),
        (1, "u1", "posts:edit", "tok", "tok", 2, 2, MandrillCmsAccessAction::Edit,
         MandrillCmsAccessDecisionKind::Allowed, 200, 1),
    ];
    for (auth, uid, perms, sub_csrf, exp_csrf, exp_rev, obs_rev, act, want_dec, want_st, want_ok)
        in cases
    {
        let req = MandrillCmsAccessCheckRequest {
            kind: bs_str("posts"),
            user_id: bs_str(uid),
            granted_permissions: bs_str(perms),
            submitted_csrf: bs_str(sub_csrf),
            expected_csrf: bs_str(exp_csrf),
            expected_revision: exp_rev,
            observed_revision: obs_rev,
            action: act as u32,
            is_authenticated: auth,
            is_managed: 1,
            require_csrf: 1,
            flags: 0,
            pad: 0,
        };
        let mut dec = MandrillCmsAccessDecision::default();
        // SAFETY: live runtime and valid pointers.
        check_ok(
            unsafe { mandrill_cms_access_check_resource(rt, &raw const req, &raw mut dec) },
            "r15 access_check_resource",
        )?;
        assert_eq!(dec.decision, want_dec as u32);
        assert_eq!(dec.http_status, want_st);
        assert_eq!(dec.allowed, want_ok);
    }
    Ok(())
}

fn r15_cms_dashboard_rbac_filter(rt: *mut MandrillRuntime) -> Result<(), String> {
    let req = MandrillCmsDashboardFilterRequest {
        user_id: bs_str("viewer-1"),
        granted_permissions: bs_str("posts:view"),
        locale: bs_str("en"),
        base_path: bs_str("/studio"),
        now_unix_secs: 1_750_000_000,
        is_authenticated: 1,
        pad: 0,
    };
    let (mut buf, mut out_len) = ([0_u8; 8192], 0_usize);
    // SAFETY: live runtime, valid request and output buffer.
    check_ok(
        unsafe {
            mandrill_cms_dashboard_filter_resources(
                rt, &raw const req, buf.as_mut_ptr(), buf.len(), &raw mut out_len,
            )
        },
        "r15 dashboard_filter_resources",
    )?;
    let filtered = slice_utf8(&buf, out_len)?;
    assert!(filtered.contains("posts") && !filtered.contains("pages"));

    check_ok(
        unsafe {
            mandrill_cms_dashboard_summary(
                rt, &raw const req, buf.as_mut_ptr(), buf.len(), &raw mut out_len,
            )
        },
        "r15 dashboard_summary",
    )?;
    let summary = slice_utf8(&buf, out_len)?;
    assert!(summary.contains("posts") && !summary.contains("pages"));
    Ok(())
}

fn r15_cms_routing_and_temporal(rt: *mut MandrillRuntime) -> Result<(), String> {
    let (mut buf, mut out_len) = ([0_u8; 4096], 0_usize);
    let ok_route = MandrillCmsRouteResolveRequest {
        kind: bs_str("posts"),
        surface: bs_str("detail"),
        record_id: bs_str("hello-42"),
        base_path: bs_str("/studio"),
        locale: bs_str("en"),
        route_mode: MANDRILL_CMS_ROUTE_MODE_DEFAULT,
        manage_view: 1,
    };
    // SAFETY: live runtime and valid pointers.
    check_ok(
        unsafe {
            mandrill_cms_route_set_resolve(
                rt, &raw const ok_route, buf.as_mut_ptr(), buf.len(), &raw mut out_len,
            )
        },
        "r15 route_set_resolve ok",
    )?;
    assert!(slice_utf8(&buf, out_len)?.contains("hello-42"));
    for bad_id in ["../evil", "a/b"] {
        let bad_route = MandrillCmsRouteResolveRequest {
            record_id: bs_str(bad_id),
            ..ok_route
        };
        let rc = unsafe {
            mandrill_cms_route_set_resolve(
                rt, &raw const bad_route, buf.as_mut_ptr(), buf.len(), &raw mut out_len,
            )
        };
        assert_ne!(rc, MandrillStatus::Ok.as_i32());
    }

    let start = "2026-06-01T12:00:00Z";
    let start_unix: i64 = 1_780_315_200;
    let temp_cases = [
        (start, "2h", start_unix - 60, "upcoming"),
        (start, "2h", start_unix + 3600, "active"),
        (start, "120m", start_unix + 7200, "ended"),
        ("", "2h", start_unix, "unscheduled"),
    ];
    for (s, dur, now, expected) in temp_cases {
        check_ok(
            unsafe {
                mandrill_cms_temporal_status(
                    rt, s.as_ptr(), s.len(), dur.as_ptr(), dur.len(), now,
                    buf.as_mut_ptr(), buf.len(), &raw mut out_len,
                )
            },
            "r15 temporal_status",
        )?;
        assert_eq!(slice_utf8(&buf, out_len)?, expected);
    }
    Ok(())
}

#[test]
fn phase_r15_cms_memory_platform_access_rbac_and_routing() -> Result<(), String> {
    let rt = create_full_runtime()?;
    let mut mem_stats = MandrillCmsMemoryStats::default();
    // SAFETY: live runtime and valid stats pointer.
    check_ok(
        unsafe { mandrill_cms_memory_stats(rt, &raw mut mem_stats) },
        "r15 cms_memory_stats",
    )?;
    assert_eq!(mem_stats.prepared, 1);
    assert!(mem_stats.reserved_bytes > 0);
    assert!(mem_stats.cms_prepared_demand_bytes > 0);
    assert!(mem_stats.shortcode_demand_bytes > 0);

    let cfg = MandrillCmsPlatformConfig {
        csrf_field_name: bs_str("_custom_csrf"),
        default_base_path: bs_str("/studio"),
        default_dashboard_title: bs_str("Studio"),
        unauthorized_message_key: bs_str("auth.unauth"),
        forbidden_message_key: bs_str("auth.forbid"),
        freshness_week_secs: 7 * 24 * 3600,
        freshness_month_secs: 30 * 24 * 3600,
        route_mode: MandrillCmsRouteMode::Split as u32,
        default_page_size: 25,
        max_filter_values: 8,
        max_query_segments: 8,
    };
    check_ok(
        unsafe { mandrill_cms_platform_configure(rt, &raw const cfg) },
        "r15 cms_platform_configure",
    )?;
    r15_register_cms_resource(rt, "posts", "posts")?;
    r15_register_cms_resource(rt, "pages", "pages")?;
    r15_cms_access_check_matrix(rt)?;
    r15_cms_dashboard_rbac_filter(rt)?;
    r15_cms_routing_and_temporal(rt)?;
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

const fn r15_cms_field_spec(key: &str, name: &str) -> MandrillCmsFormFieldSpec {
    MandrillCmsFormFieldSpec {
        section_key: bs_str("main"),
        section_title: bs_str("Main"),
        section_description: bs_str(""),
        key: bs_str(key),
        field_kind: bs_str("text"),
        name: bs_str(name),
        input_id: bs_str(name),
        label: bs_str(name),
        placeholder: bs_str(""),
        help_text: bs_str(""),
        description: bs_str(""),
        secondary_name: bs_str(""),
        secondary_id: bs_str(""),
        default_value: bs_str(""),
        secondary_value: bs_str(""),
        options_ptr: core::ptr::null(),
        options_len: 0,
        rows: 0,
        required: 1,
        reserved: 0,
        editor_sink_id: 0,
    }
}

fn r15_cms_validation_commands_and_forms(rt: *mut MandrillRuntime) -> Result<(), String> {
    let fields = [r15_cms_field_spec("title", "title"), r15_cms_field_spec("slug", "slug")];
    let kind = "articles";
    // SAFETY: live runtime and valid field specs.
    check_ok(
        unsafe {
            mandrill_cms_set_resource_form_schema(
                rt, kind.as_ptr(), kind.len(), fields.as_ptr(), fields.len(),
            )
        },
        "r15 set_resource_form_schema",
    )?;
    let (action, payload) = ("create", r#"{"values":{"title":"","slug":""}}"#);
    let (mut buf, mut out_len) = ([0_u8; 8192], 0_usize);
    check_ok(
        unsafe {
            mandrill_cms_validate_action_multi(
                rt, kind.as_ptr(), kind.len(), action.as_ptr(), action.len(),
                payload.as_ptr(), payload.len(), buf.as_mut_ptr(), buf.len(), &raw mut out_len,
            )
        },
        "r15 validate_action_multi",
    )?;
    let val_json = slice_utf8(&buf, out_len)?;
    assert!(val_json.contains("\"valid\":false"));
    assert!(val_json.contains("\"title\"") && val_json.contains("\"slug\""));

    check_ok(
        unsafe {
            mandrill_cms_execute_command_checked(
                rt, kind.as_ptr(), kind.len(), action.as_ptr(), action.len(),
                payload.as_ptr(), payload.len(), buf.as_mut_ptr(), buf.len(), &raw mut out_len,
            )
        },
        "r15 execute_command_checked",
    )?;
    let cmd_json = slice_utf8(&buf, out_len)?;
    assert!(cmd_json.contains("\"command_calls\":0"));

    check_ok(
        unsafe {
            mandrill_cms_form_evaluate(
                rt, kind.as_ptr(), kind.len(), payload.as_ptr(), payload.len(),
                buf.as_mut_ptr(), buf.len(), &raw mut out_len,
            )
        },
        "r15 form_evaluate",
    )?;
    let form_json = slice_utf8(&buf, out_len)?;
    assert!(form_json.contains("\"title\"") && form_json.contains("\"slug\""));
    Ok(())
}

fn r15_cms_relations_v2_and_mutate(rt: *mut MandrillRuntime) -> Result<(), String> {
    let (kind, rel) = ("articles", "tags");
    let model = r#"{"relations":[{"name":"tags","target_kind":"tags","editor":{"save_mode":"replace"}}]}"#;
    // SAFETY: live runtime and valid model JSON.
    check_ok(
        unsafe {
            mandrill_cms_configure_resource_model(
                rt, kind.as_ptr(), kind.len(), model.as_ptr(), model.len(),
            )
        },
        "r15 configure_resource_model",
    )?;
    let rel_ok = r#"{"rows":[{"key":"r1","selection":"tag-1"}]}"#;
    let (mut buf, mut out_len) = ([0_u8; 8192], 0_usize);
    check_ok(
        unsafe {
            mandrill_cms_validate_relations_v2(
                rt, kind.as_ptr(), kind.len(), rel.as_ptr(), rel.len(),
                rel_ok.as_ptr(), rel_ok.len(), buf.as_mut_ptr(), buf.len(), &raw mut out_len,
            )
        },
        "r15 validate_relations_v2",
    )?;
    assert_ne!(slice_utf8(&buf, out_len)?, "");

    check_ok(
        unsafe {
            mandrill_cms_mutate_relations(
                rt, kind.as_ptr(), kind.len(), rel.as_ptr(), rel.len(),
                rel_ok.as_ptr(), rel_ok.len(), buf.as_mut_ptr(), buf.len(), &raw mut out_len,
            )
        },
        "r15 mutate_relations",
    )?;
    assert_ne!(slice_utf8(&buf, out_len)?, "");
    Ok(())
}

fn r15_cms_media_and_authoring(rt: *mut MandrillRuntime) -> Result<(), String> {
    let (mut buf, mut out_len) = ([0_u8; 8192], 0_usize);
    let atts = r#"[{"asset_id":"m1","role":"hero"},{"asset_id":"m2","role":"gallery"}]"#;
    // SAFETY: live runtime and valid slices.
    check_ok(
        unsafe {
            mandrill_cms_media_promote_hero(
                rt, atts.as_ptr(), atts.len(), b"m2".as_ptr(), 2,
                buf.as_mut_ptr(), buf.len(), &raw mut out_len,
            )
        },
        "r15 media_promote_hero",
    )?;
    let hero_json = slice_utf8(&buf, out_len)?;
    assert!(hero_json.contains("\"hero_count\":1") && hero_json.contains("\"hero_asset_id\":\"m2\""));

    let bad_upload = MandrillCmsMediaUploadSpec {
        filename: bs_str("big.png"),
        content_type: bs_str("image/png"),
        url: bs_str("https://cdn.example/big.png"),
        kind: bs_str("image"),
        source_kind: bs_str("upload"),
        provider: bs_str("local"),
        size_bytes: 2048,
        max_bytes: 1024,
    };
    check_ok(
        unsafe {
            mandrill_cms_media_validate_upload(
                rt, &raw const bad_upload, buf.as_mut_ptr(), buf.len(), &raw mut out_len,
            )
        },
        "r15 media_validate_upload",
    )?;
    assert!(slice_utf8(&buf, out_len)?.contains("\"valid\":false"));

    let pq = MandrillCmsMediaPickerQuery {
        search: bs_str("  banner "),
        kind: bs_str("image"),
        status: bs_str("ready"),
        sort: bs_str("newest"),
        limit: 12,
        offset: 0,
    };
    check_ok(
        unsafe {
            mandrill_cms_media_picker_query(
                rt, &raw const pq, buf.as_mut_ptr(), buf.len(), &raw mut out_len,
            )
        },
        "r15 media_picker_query",
    )?;
    assert!(slice_utf8(&buf, out_len)?.contains("banner"));
    Ok(())
}

fn r15_cms_authoring_and_shortcodes(rt: *mut MandrillRuntime) -> Result<(), String> {
    let (mut buf, mut out_len) = ([0_u8; 8192], 0_usize);
    let entries = [header_pair("nav.home", "Home")];
    // SAFETY: live runtime and valid slices.
    check_ok(
        unsafe {
            mandrill_cms_set_translations(rt, b"en".as_ptr(), 2, entries.as_ptr(), entries.len())
        },
        "r15 set_translations",
    )?;
    check_ok(
        unsafe {
            mandrill_cms_authoring_translate_key(
                rt, 0, b"articles".as_ptr(), 8, b"en".as_ptr(), 2,
                b"nav.home".as_ptr(), 8, buf.as_mut_ptr(), buf.len(), &raw mut out_len,
            )
        },
        "r15 authoring_translate_key",
    )?;
    assert_eq!(slice_utf8(&buf, out_len)?, "Home");

    let sc = r#"{"text":"See {{link id=\"a1\" label=\"Read\"}}","targets":[{"id":"a1","url":"/articles/a1","label":"Read"}]}"#;
    check_ok(
        unsafe {
            mandrill_cms_render_shortcodes_prepared(
                rt, sc.as_ptr(), sc.len(), buf.as_mut_ptr(), buf.len(), &raw mut out_len,
            )
        },
        "r15 render_shortcodes_prepared",
    )?;
    assert!(slice_utf8(&buf, out_len)?.contains("rendered"));
    Ok(())
}

#[test]
fn phase_r15_cms_validation_commands_relations_media_forms_and_shortcodes() -> Result<(), String> {
    let rt = create_full_runtime()?;
    r15_register_cms_resource(rt, "articles", "articles")?;
    r15_cms_validation_commands_and_forms(rt)?;
    r15_cms_relations_v2_and_mutate(rt)?;
    r15_cms_media_and_authoring(rt)?;
    r15_cms_authoring_and_shortcodes(rt)?;
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

// ===========================================================================
// Phase R16: All 8 Opt-In Zero-Cost `crates/effect` Engines (54 C-ABI exports)
// ===========================================================================

fn r16_stm_roundtrip(rt: *mut MandrillRuntime) -> Result<(), String> {
    let cfg = MandrillStmConfig::defaults();
    let (mut stm_handle, mut ref_alpha, mut ref_beta) = (0_u64, 0_u64, 0_u64);
    // SAFETY: live runtime and valid local pointers.
    check_ok(
        unsafe { mandrill_stm_create(rt, &raw const cfg, &raw mut stm_handle) },
        "r16 stm_create",
    )?;
    check_ok(
        unsafe {
            mandrill_stm_ref_create(rt, stm_handle, b"init-a".as_ptr(), 6, &raw mut ref_alpha)
        },
        "r16 stm_ref_create alpha",
    )?;
    check_ok(
        unsafe {
            mandrill_stm_ref_create(rt, stm_handle, b"init-b".as_ptr(), 6, &raw mut ref_beta)
        },
        "r16 stm_ref_create beta",
    )?;
    let (mut ver_alpha, mut buf, mut out_len) = (0_u64, [0_u8; 64], 0_usize);
    check_ok(
        unsafe {
            mandrill_stm_ref_get(
                rt, stm_handle, ref_alpha, &raw mut ver_alpha,
                buf.as_mut_ptr(), buf.len(), &raw mut out_len,
            )
        },
        "r16 stm_ref_get initial",
    )?;
    assert_eq!((ver_alpha, slice_utf8(&buf, out_len)?), (1, "init-a".to_owned()));

    let good_reads = [
        MandrillStmReadEntry { ref_id: ref_alpha, expected_ver: 1 },
        MandrillStmReadEntry { ref_id: ref_beta, expected_ver: 1 },
    ];
    let good_writes = [
        MandrillStmWriteEntry { ref_id: ref_alpha, value: BorrowedSlice::from_slice(b"next-a") },
        MandrillStmWriteEntry { ref_id: ref_beta, value: BorrowedSlice::from_slice(b"next-b") },
    ];
    let mut committed = 0_u32;
    check_ok(
        unsafe {
            mandrill_stm_tx_commit(
                rt, stm_handle, good_reads.as_ptr(), good_reads.len(),
                good_writes.as_ptr(), good_writes.len(), &raw mut committed,
            )
        },
        "r16 stm_tx_commit valid",
    )?;
    assert_eq!(committed, 1);

    let stale_reads = [MandrillStmReadEntry { ref_id: ref_alpha, expected_ver: 1 }];
    let stale_writes = [MandrillStmWriteEntry {
        ref_id: ref_beta,
        value: BorrowedSlice::from_slice(b"torn-b"),
    }];
    check_ok(
        unsafe {
            mandrill_stm_tx_commit(
                rt, stm_handle, stale_reads.as_ptr(), stale_reads.len(),
                stale_writes.as_ptr(), stale_writes.len(), &raw mut committed,
            )
        },
        "r16 stm_tx_commit stale",
    )?;
    assert_eq!(committed, 0);
    r16_stm_verify_and_queue(rt, stm_handle, ref_beta)
}

fn r16_stm_verify_and_queue(
    rt: *mut MandrillRuntime,
    stm_handle: u64,
    ref_beta: u64,
) -> Result<(), String> {
    let (mut ver_beta, mut buf, mut out_len) = (0_u64, [0_u8; 64], 0_usize);
    // SAFETY: live runtime and valid local pointers.
    check_ok(
        unsafe {
            mandrill_stm_ref_get(
                rt, stm_handle, ref_beta, &raw mut ver_beta,
                buf.as_mut_ptr(), buf.len(), &raw mut out_len,
            )
        },
        "r16 stm_ref_get beta after stale",
    )?;
    assert_eq!((ver_beta, slice_utf8(&buf, out_len)?), (2, "next-b".to_owned()));

    check_ok(
        unsafe { mandrill_stm_queue_offer(rt, stm_handle, b"tx-item".as_ptr(), 7) },
        "r16 stm_queue_offer",
    )?;
    check_ok(
        unsafe {
            mandrill_stm_queue_take(rt, stm_handle, buf.as_mut_ptr(), buf.len(), &raw mut out_len)
        },
        "r16 stm_queue_take",
    )?;
    assert_eq!(slice_utf8(&buf, out_len)?, "tx-item");
    check_ok(unsafe { mandrill_stm_destroy(rt, stm_handle) }, "r16 stm_destroy")
}

fn r16_persist_kv_roundtrip(rt: *mut MandrillRuntime) -> Result<(), String> {
    let cfg = MandrillPersistKvConfig::defaults();
    let (mut kv_handle, mut put_rev, mut read_rev) = (0_u64, 0_u64, 0_u64);
    let (mut buf, mut out_len) = ([0_u8; 64], 0_usize);
    // SAFETY: live runtime and valid local pointers.
    check_ok(
        unsafe { mandrill_persist_kv_create(rt, &raw const cfg, &raw mut kv_handle) },
        "r16 persist_kv_create",
    )?;
    check_ok(
        unsafe {
            mandrill_persist_kv_put(
                rt, kv_handle, b"k1".as_ptr(), 2, b"v1".as_ptr(), 2, 0, &raw mut put_rev,
            )
        },
        "r16 persist_kv_put",
    )?;
    check_ok(
        unsafe {
            mandrill_persist_kv_get(
                rt, kv_handle, b"k1".as_ptr(), 2, &raw mut read_rev,
                buf.as_mut_ptr(), buf.len(), &raw mut out_len,
            )
        },
        "r16 persist_kv_get",
    )?;
    assert_eq!((read_rev, slice_utf8(&buf, out_len)?), (put_rev, "v1".to_owned()));

    let (mut cas_rev, mut swapped) = (0_u64, 0_u32);
    check_ok(
        unsafe {
            mandrill_persist_kv_cas(
                rt, kv_handle, b"k1".as_ptr(), 2, put_rev, b"v2".as_ptr(), 2, 0,
                &raw mut cas_rev, &raw mut swapped,
            )
        },
        "r16 persist_kv_cas match",
    )?;
    assert_eq!(swapped, 1);
    assert!(cas_rev > put_rev);

    check_ok(
        unsafe {
            mandrill_persist_kv_cas(
                rt, kv_handle, b"k1".as_ptr(), 2, put_rev, b"v3".as_ptr(), 2, 0,
                &raw mut cas_rev, &raw mut swapped,
            )
        },
        "r16 persist_kv_cas stale",
    )?;
    assert_eq!(swapped, 0);

    check_ok(
        unsafe { mandrill_persist_kv_remove(rt, kv_handle, b"k1".as_ptr(), 2) },
        "r16 persist_kv_remove",
    )?;
    let mut removed_count = 0_u64;
    check_ok(
        unsafe { mandrill_persist_kv_cleanup_expired(rt, kv_handle, &raw mut removed_count) },
        "r16 persist_kv_cleanup_expired",
    )?;
    check_ok(
        unsafe { mandrill_persist_kv_destroy(rt, kv_handle) },
        "r16 persist_kv_destroy",
    )
}

#[test]
fn phase_r16_zero_cost_optin_stm_and_persistence_kv() -> Result<(), String> {
    let rt = create_full_runtime()?;
    let mut stats_a = MandrillEnginesAStats::default();
    let mut stats_b = MandrillEnginesBStats::default();
    // SAFETY: live runtime and valid stats out-pointers.
    check_ok(unsafe { mandrill_engines_a_stats(rt, &raw mut stats_a) }, "r16 stats_a")?;
    check_ok(unsafe { mandrill_engines_b_stats(rt, &raw mut stats_b) }, "r16 stats_b")?;
    assert_eq!((stats_a.active_handles, stats_a.total_reserved_bytes), (0, 0));
    assert_eq!((stats_b.active_handles, stats_b.total_reserved_bytes), (0, 0));

    r16_stm_roundtrip(rt)?;
    r16_persist_kv_roundtrip(rt)?;
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

fn r16_persisted_queue_roundtrip(rt: *mut MandrillRuntime) -> Result<(), String> {
    let (mut q_handle, mut msg_id, mut claim_id) = (0_u64, 0_u64, 0_u64);
    let (mut first_gen, mut second_gen) = (0_u64, 0_u64);
    let (mut buf, mut out_len) = ([0_u8; 64], 0_usize);
    // SAFETY: live runtime and valid local pointers.
    check_ok(
        unsafe { mandrill_persist_queue_create(rt, 8, &raw mut q_handle) },
        "r16 queue_create",
    )?;
    check_ok(
        unsafe { mandrill_persist_queue_offer(rt, q_handle, b"job-1".as_ptr(), 5, &raw mut msg_id) },
        "r16 queue_offer",
    )?;
    check_ok(
        unsafe {
            mandrill_persist_queue_claim(
                rt, q_handle, &raw mut claim_id, &raw mut first_gen,
                buf.as_mut_ptr(), buf.len(), &raw mut out_len,
            )
        },
        "r16 queue_claim first",
    )?;
    assert_eq!(slice_utf8(&buf, out_len)?, "job-1");

    let stale_rc = unsafe {
        mandrill_persist_queue_settle(
            rt, q_handle, claim_id, first_gen.saturating_sub(1),
            MandrillQueueSettleAction::Ack as u32,
        )
    };
    assert_ne!(stale_rc, MandrillStatus::Ok.as_i32());

    check_ok(
        unsafe {
            mandrill_persist_queue_settle(
                rt, q_handle, claim_id, first_gen, MandrillQueueSettleAction::Requeue as u32,
            )
        },
        "r16 queue_settle requeue",
    )?;
    check_ok(
        unsafe {
            mandrill_persist_queue_claim(
                rt, q_handle, &raw mut claim_id, &raw mut second_gen,
                buf.as_mut_ptr(), buf.len(), &raw mut out_len,
            )
        },
        "r16 queue_claim second",
    )?;
    assert!(second_gen > first_gen);
    check_ok(
        unsafe {
            mandrill_persist_queue_settle(
                rt, q_handle, claim_id, second_gen, MandrillQueueSettleAction::Ack as u32,
            )
        },
        "r16 queue_settle ack",
    )?;

    check_ok(
        unsafe { mandrill_persist_queue_offer(rt, q_handle, b"job-2".as_ptr(), 5, &raw mut msg_id) },
        "r16 queue_offer deadletter",
    )?;
    check_ok(
        unsafe {
            mandrill_persist_queue_claim(
                rt, q_handle, &raw mut claim_id, &raw mut second_gen,
                buf.as_mut_ptr(), buf.len(), &raw mut out_len,
            )
        },
        "r16 queue_claim deadletter",
    )?;
    check_ok(
        unsafe {
            mandrill_persist_queue_settle(
                rt, q_handle, claim_id, second_gen, MandrillQueueSettleAction::DeadLetter as u32,
            )
        },
        "r16 queue_settle deadletter",
    )?;
    check_ok(unsafe { mandrill_persist_queue_destroy(rt, q_handle) }, "r16 queue_destroy")
}

fn r16_ratelimit_roundtrip(rt: *mut MandrillRuntime) -> Result<(), String> {
    let (mut rl_handle, mut allowed, mut remaining, mut updated_limit) = (0_u64, 0_u32, 0_u64, 0_u64);
    // SAFETY: live runtime and valid local pointers.
    check_ok(
        unsafe { mandrill_ratelimit_create(rt, 2, 60_000, 1, 4, &raw mut rl_handle) },
        "r16 ratelimit_create",
    )?;
    for _ in 0..2 {
        check_ok(
            unsafe {
                mandrill_ratelimit_check(
                    rt, rl_handle, b"tenant".as_ptr(), 6, &raw mut allowed, &raw mut remaining,
                )
            },
            "r16 ratelimit_check allow",
        )?;
        assert_eq!(allowed, 1);
    }
    check_ok(
        unsafe {
            mandrill_ratelimit_check(
                rt, rl_handle, b"tenant".as_ptr(), 6, &raw mut allowed, &raw mut remaining,
            )
        },
        "r16 ratelimit_check deny",
    )?;
    assert_eq!(allowed, 0);

    check_ok(
        unsafe {
            mandrill_ratelimit_feedback(
                rt, rl_handle, b"tenant".as_ptr(), 6,
                MandrillRateLimitSignal::Overloaded as u32, &raw mut updated_limit,
            )
        },
        "r16 ratelimit_feedback overloaded",
    )?;
    assert!((1..=4).contains(&updated_limit));
    assert!(updated_limit < 2);

    check_ok(
        unsafe {
            mandrill_ratelimit_feedback(
                rt, rl_handle, b"tenant".as_ptr(), 6,
                MandrillRateLimitSignal::Healthy as u32, &raw mut updated_limit,
            )
        },
        "r16 ratelimit_feedback healthy",
    )?;
    assert!((1..=4).contains(&updated_limit));
    check_ok(unsafe { mandrill_ratelimit_destroy(rt, rl_handle) }, "r16 ratelimit_destroy")
}

fn r16_workflow_and_cluster_roundtrip(rt: *mut MandrillRuntime) -> Result<(), String> {
    let (mut wf_handle, mut wf_status, mut exec_count) = (0_u64, 0_u32, 0_u32);
    let (mut buf, mut out_len) = ([0_u8; 256], 0_usize);
    // SAFETY: live runtime and valid local pointers.
    check_ok(
        unsafe { mandrill_workflow_engine_create(rt, 4, 32, &raw mut wf_handle) },
        "r16 workflow_create",
    )?;
    check_ok(
        unsafe {
            mandrill_workflow_run(
                rt, wf_handle, b"run-ok".as_ptr(), 6, b"seed".as_ptr(), 4, 0,
                &raw mut wf_status, &raw mut exec_count,
                buf.as_mut_ptr(), buf.len(), &raw mut out_len,
            )
        },
        "r16 workflow_run initial",
    )?;
    assert_eq!(wf_status, MandrillWorkflowRunStatus::CompletedOk as u32);
    assert!(exec_count > 0);
    check_ok(
        unsafe {
            mandrill_workflow_run(
                rt, wf_handle, b"run-ok".as_ptr(), 6, b"seed".as_ptr(), 4, 0,
                &raw mut wf_status, &raw mut exec_count,
                buf.as_mut_ptr(), buf.len(), &raw mut out_len,
            )
        },
        "r16 workflow_run replay",
    )?;
    assert_eq!(wf_status, MandrillWorkflowRunStatus::CompletedOk as u32);
    assert_eq!(exec_count, 0);
    check_ok(
        unsafe {
            mandrill_workflow_run(
                rt, wf_handle, b"run-fail".as_ptr(), 8, b"seed".as_ptr(), 4, 2,
                &raw mut wf_status, &raw mut exec_count,
                buf.as_mut_ptr(), buf.len(), &raw mut out_len,
            )
        },
        "r16 workflow_run fail",
    )?;
    assert_eq!(wf_status, MandrillWorkflowRunStatus::CompletedErr as u32);
    assert!(slice_utf8(&buf, out_len)?.contains("compensated="));
    check_ok(unsafe { mandrill_workflow_engine_destroy(rt, wf_handle) }, "r16 workflow_destroy")?;

    r16_cluster_fencing_roundtrip(rt)
}

fn r16_cluster_fencing_roundtrip(rt: *mut MandrillRuntime) -> Result<(), String> {
    let (mut cl_handle, mut first_gen, mut second_gen, mut is_valid) = (0_u64, 0_u64, 0_u64, 0_u32);
    let (mut buf, mut out_len) = ([0_u8; 256], 0_usize);
    // SAFETY: live runtime and valid local pointers.
    check_ok(unsafe { mandrill_cluster_create(rt, 8, &raw mut cl_handle) }, "r16 cluster_create")?;
    check_ok(
        unsafe {
            mandrill_cluster_lease_acquire(
                rt, cl_handle, b"order".as_ptr(), 5, b"ord-1".as_ptr(), 5,
                b"node-a".as_ptr(), 6, 1, &raw mut first_gen,
            )
        },
        "r16 cluster_lease_acquire first",
    )?;
    check_ok(
        unsafe {
            mandrill_cluster_lease_check(
                rt, cl_handle, b"order".as_ptr(), 5, b"ord-1".as_ptr(), 5,
                first_gen, 0, &raw mut is_valid,
            )
        },
        "r16 cluster_lease_check first",
    )?;
    std::thread::sleep(std::time::Duration::from_millis(5));
    check_ok(
        unsafe {
            mandrill_cluster_lease_acquire(
                rt, cl_handle, b"order".as_ptr(), 5, b"ord-1".as_ptr(), 5,
                b"node-b".as_ptr(), 6, 60_000, &raw mut second_gen,
            )
        },
        "r16 cluster_lease_acquire second",
    )?;
    assert!(second_gen > first_gen);
    check_ok(
        unsafe {
            mandrill_cluster_lease_check(
                rt, cl_handle, b"order".as_ptr(), 5, b"ord-1".as_ptr(), 5,
                first_gen, 0, &raw mut is_valid,
            )
        },
        "r16 cluster_lease_check stale",
    )?;
    assert_eq!(is_valid, 0);
    let fenced_rc = unsafe {
        mandrill_cluster_dispatch(
            rt, cl_handle, b"order".as_ptr(), 5, b"ord-1".as_ptr(), 5,
            first_gen, b"hi".as_ptr(), 2, buf.as_mut_ptr(), buf.len(), &raw mut out_len,
        )
    };
    assert_eq!(fenced_rc, MandrillStatus::Conflict.as_i32());
    check_ok(
        unsafe {
            mandrill_cluster_dispatch(
                rt, cl_handle, b"order".as_ptr(), 5, b"ord-1".as_ptr(), 5,
                second_gen, b"hi".as_ptr(), 2, buf.as_mut_ptr(), buf.len(), &raw mut out_len,
            )
        },
        "r16 cluster_dispatch valid",
    )?;
    assert!(slice_utf8(&buf, out_len)?.contains("hi"));
    check_ok(unsafe { mandrill_cluster_destroy(rt, cl_handle) }, "r16 cluster_destroy")
}

#[test]
fn phase_r16_persisted_queue_ratelimiter_workflow_and_cluster() -> Result<(), String> {
    let rt = create_full_runtime()?;
    r16_persisted_queue_roundtrip(rt)?;
    r16_ratelimit_roundtrip(rt)?;
    r16_workflow_and_cluster_roundtrip(rt)?;
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

fn r16_unpack_eventlog_count(packed: &[u8]) -> Result<u32, String> {
    let Some((head, _)) = packed.split_first_chunk::<4>() else {
        return Err("eventlog packed buffer missing u32 count".to_owned());
    };
    Ok(u32::from_le_bytes(*head))
}

fn r16_eventlog_roundtrip(rt: *mut MandrillRuntime) -> Result<(), String> {
    let (mut log_handle, mut seq, mut dedup) = (0_u64, 0_u64, 0_u32);
    // SAFETY: live runtime and valid local pointers.
    check_ok(
        unsafe { mandrill_eventlog_create(rt, 16, &raw mut log_handle) },
        "r16 eventlog_create",
    )?;
    check_ok(
        unsafe {
            mandrill_eventlog_append(
                rt, log_handle, b"ev-1".as_ptr(), 4, b"created".as_ptr(), 7,
                b"p1".as_ptr(), 2, &raw mut seq, &raw mut dedup,
            )
        },
        "r16 eventlog_append ev-1",
    )?;
    assert_eq!((seq, dedup), (1, 0));
    check_ok(
        unsafe {
            mandrill_eventlog_append(
                rt, log_handle, b"ev-1".as_ptr(), 4, b"created".as_ptr(), 7,
                b"p1".as_ptr(), 2, &raw mut seq, &raw mut dedup,
            )
        },
        "r16 eventlog_append ev-1 dup",
    )?;
    assert_eq!((seq, dedup), (1, 1));
    check_ok(
        unsafe {
            mandrill_eventlog_append(
                rt, log_handle, b"ev-2".as_ptr(), 4, b"updated".as_ptr(), 7,
                b"p2".as_ptr(), 2, &raw mut seq, &raw mut dedup,
            )
        },
        "r16 eventlog_append ev-2",
    )?;
    assert_eq!((seq, dedup), (2, 0));

    let (mut buf, mut out_len) = ([0_u8; 512], 0_usize);
    check_ok(
        unsafe {
            mandrill_eventlog_read_from(
                rt, log_handle, 1, 10, buf.as_mut_ptr(), buf.len(), &raw mut out_len,
            )
        },
        "r16 eventlog_read_from",
    )?;
    assert_eq!(r16_unpack_eventlog_count(buf.get(..out_len).unwrap_or(&[]))?, 2);

    let mut checkpoint = 0_u64;
    check_ok(
        unsafe {
            mandrill_eventlog_projection_advance(
                rt, log_handle, b"proj".as_ptr(), 4, 2, &raw mut checkpoint,
            )
        },
        "r16 projection_advance valid",
    )?;
    assert_eq!(checkpoint, 2);
    let past_head = unsafe {
        mandrill_eventlog_projection_advance(
            rt, log_handle, b"proj".as_ptr(), 4, 9, &raw mut checkpoint,
        )
    };
    assert_ne!(past_head, MandrillStatus::Ok.as_i32());

    let mut compacted = 0_usize;
    let no_permit =
        unsafe { mandrill_eventlog_compact(rt, log_handle, 1, 1, 0, &raw mut compacted) };
    assert_ne!(no_permit, MandrillStatus::Ok.as_i32());
    let beyond_floor =
        unsafe { mandrill_eventlog_compact(rt, log_handle, 2, 1, 1, &raw mut compacted) };
    assert_ne!(beyond_floor, MandrillStatus::Ok.as_i32());
    check_ok(
        unsafe { mandrill_eventlog_compact(rt, log_handle, 1, 1, 1, &raw mut compacted) },
        "r16 eventlog_compact valid",
    )?;
    check_ok(unsafe { mandrill_eventlog_destroy(rt, log_handle) }, "r16 eventlog_destroy")
}

fn r16_rpc_roundtrip(rt: *mut MandrillRuntime) -> Result<(), String> {
    let mut rpc_handle = 0_u64;
    let (mut wire, mut wire_len) = ([0_u8; 1024], 0_usize);
    let (mut payload_buf, mut payload_len) = ([0_u8; 512], 0_usize);
    // SAFETY: live runtime and valid local pointers.
    check_ok(
        unsafe { mandrill_rpc_create(rt, 256, 4, &raw mut rpc_handle) },
        "r16 rpc_create",
    )?;
    check_ok(
        unsafe {
            mandrill_rpc_encode_envelope(
                rt, rpc_handle, MandrillRpcEnvelopeKind::Request as u32, 1,
                b"c-1".as_ptr(), 3, b"echo".as_ptr(), 4, b"hello".as_ptr(), 5,
                wire.as_mut_ptr(), wire.len(), &raw mut wire_len,
            )
        },
        "r16 rpc_encode_envelope",
    )?;
    let mut meta = MandrillRpcEnvelopeMeta::default();
    check_ok(
        unsafe {
            mandrill_rpc_decode_envelope(
                rt, rpc_handle, wire.as_ptr(), wire_len, &raw mut meta,
                payload_buf.as_mut_ptr(), payload_buf.len(), &raw mut payload_len,
            )
        },
        "r16 rpc_decode_envelope",
    )?;
    assert_eq!(meta.kind, MandrillRpcEnvelopeKind::Request as u32);
    assert_eq!(slice_utf8(&payload_buf, payload_len)?, "hello");

    let oversized = [b'x'; 260];
    let over_rc = unsafe {
        mandrill_rpc_encode_envelope(
            rt, rpc_handle, MandrillRpcEnvelopeKind::Request as u32, 1,
            b"c-2".as_ptr(), 3, b"echo".as_ptr(), 4, oversized.as_ptr(), oversized.len(),
            wire.as_mut_ptr(), wire.len(), &raw mut wire_len,
        )
    };
    assert_ne!(over_rc, MandrillStatus::Ok.as_i32());

    check_ok(
        unsafe {
            mandrill_rpc_call_inprocess(
                rt, rpc_handle, b"echo".as_ptr(), 4, b"ping".as_ptr(), 4,
                payload_buf.as_mut_ptr(), payload_buf.len(), &raw mut payload_len,
            )
        },
        "r16 rpc_call_inprocess",
    )?;
    assert_eq!(slice_utf8(&payload_buf, payload_len)?, "ping");

    let mut cancelled = 0_u32;
    check_ok(
        unsafe { mandrill_rpc_stream_cancel(rt, rpc_handle, b"c-1".as_ptr(), 3, &raw mut cancelled) },
        "r16 rpc_stream_cancel",
    )?;
    assert_eq!(cancelled, 1);
    check_ok(unsafe { mandrill_rpc_destroy(rt, rpc_handle) }, "r16 rpc_destroy")
}

#[test]
fn phase_r16_eventlog_projections_and_typed_rpc() -> Result<(), String> {
    let rt = create_full_runtime()?;
    r16_eventlog_roundtrip(rt)?;
    r16_rpc_roundtrip(rt)?;
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

fn r16_reactivity_roundtrip(rt: *mut MandrillRuntime) -> Result<(), String> {
    let (mut react_handle, mut set_rev, mut get_rev, mut inv_rev) = (0_u64, 0_u64, 0_u64, 0_u64);
    let (mut buf, mut out_len) = ([0_u8; 64], 0_usize);
    // SAFETY: live runtime and valid local pointers.
    check_ok(
        unsafe { mandrill_reactivity_create(rt, 16, 4, &raw mut react_handle) },
        "r16 reactivity_create",
    )?;
    check_ok(
        unsafe {
            mandrill_reactivity_atom_set(
                rt, react_handle, b"theme".as_ptr(), 5, b"dark".as_ptr(), 4, &raw mut set_rev,
            )
        },
        "r16 reactivity_atom_set",
    )?;
    check_ok(
        unsafe {
            mandrill_reactivity_atom_get(
                rt, react_handle, b"theme".as_ptr(), 5, &raw mut get_rev,
                buf.as_mut_ptr(), buf.len(), &raw mut out_len,
            )
        },
        "r16 reactivity_atom_get",
    )?;
    assert_eq!((get_rev, slice_utf8(&buf, out_len)?), (set_rev, "dark".to_owned()));
    check_ok(
        unsafe {
            mandrill_reactivity_invalidate(rt, react_handle, b"theme".as_ptr(), 5, &raw mut inv_rev)
        },
        "r16 reactivity_invalidate",
    )?;
    assert!(inv_rev > set_rev);

    check_ok(
        unsafe {
            mandrill_reactivity_hydrate(
                rt, react_handle, b"theme".as_ptr(), 5, b"light".as_ptr(), 5,
                MandrillHydrationPolicy::KeepLocal as u32,
                buf.as_mut_ptr(), buf.len(), &raw mut out_len,
            )
        },
        "r16 hydrate KeepLocal",
    )?;
    assert_eq!(slice_utf8(&buf, out_len)?, "dark");

    let conflict_rc = unsafe {
        mandrill_reactivity_hydrate(
            rt, react_handle, b"theme".as_ptr(), 5, b"light".as_ptr(), 5,
            MandrillHydrationPolicy::FailOnConflict as u32,
            buf.as_mut_ptr(), buf.len(), &raw mut out_len,
        )
    };
    assert_eq!(conflict_rc, MandrillStatus::Conflict.as_i32());

    check_ok(
        unsafe {
            mandrill_reactivity_hydrate(
                rt, react_handle, b"theme".as_ptr(), 5, b"light".as_ptr(), 5,
                MandrillHydrationPolicy::PreferHydrated as u32,
                buf.as_mut_ptr(), buf.len(), &raw mut out_len,
            )
        },
        "r16 hydrate PreferHydrated",
    )?;
    assert_eq!(slice_utf8(&buf, out_len)?, "light");
    check_ok(unsafe { mandrill_reactivity_destroy(rt, react_handle) }, "r16 reactivity_destroy")
}

fn r16_pack_keys(items: &[&[u8]]) -> Result<Vec<u8>, String> {
    let count = u32::try_from(items.len()).map_err(|_| "key count overflow".to_owned())?;
    let mut out = Vec::new();
    out.extend_from_slice(&count.to_le_bytes());
    for item in items {
        let len = u32::try_from(item.len()).map_err(|_| "key len overflow".to_owned())?;
        out.extend_from_slice(&len.to_le_bytes());
        out.extend_from_slice(item);
    }
    Ok(out)
}

#[test]
fn phase_r16_reactivity_schedule_resolver_and_service_job() -> Result<(), String> {
    let rt = create_full_runtime()?;
    r16_reactivity_roundtrip(rt)?;

    let (mut allowed, mut delay_ms) = (0_u32, 0_u64);
    // SAFETY: live runtime and valid local pointers.
    check_ok(
        unsafe { mandrill_schedule_eval(rt, 1, 3, 100, &raw mut allowed, &raw mut delay_ms) },
        "r16 schedule_eval allow",
    )?;
    assert_eq!(allowed, 1);
    assert!(delay_ms > 0);
    check_ok(
        unsafe { mandrill_schedule_eval(rt, 3, 3, 100, &raw mut allowed, &raw mut delay_ms) },
        "r16 schedule_eval stop",
    )?;
    assert_eq!(allowed, 0);

    let packed = r16_pack_keys(&[b"k1", b"k2", b"k1", b"k3", b"k2"])?;
    let (mut unique_count, mut dedup_buf, mut dedup_len) = (0_usize, [0_u8; 256], 0_usize);
    check_ok(
        unsafe {
            mandrill_resolver_batch_dedup(
                rt, packed.as_ptr(), packed.len(), &raw mut unique_count,
                dedup_buf.as_mut_ptr(), dedup_buf.len(), &raw mut dedup_len,
            )
        },
        "r16 resolver_batch_dedup",
    )?;
    assert_eq!(unique_count, 3);

    for mode in [
        MandrillServiceJobMode::ServiceSync,
        MandrillServiceJobMode::BlockingJob,
        MandrillServiceJobMode::CpuJob,
    ] {
        let (mut out_buf, mut out_len) = ([0_u8; 64], 0_usize);
        check_ok(
            unsafe {
                mandrill_service_job_exec(
                    rt, mode as u32, b"task".as_ptr(), 4,
                    out_buf.as_mut_ptr(), out_buf.len(), &raw mut out_len,
                )
            },
            "r16 service_job_exec",
        )?;
        assert_eq!(slice_utf8(&out_buf, out_len)?, "task");
    }
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

// ===========================================================================
// Formal Conformance Domains 17–23 (Addendum 14 §14.13 Gate #3)
//
// Live Rust C-ABI conformance against ACL2 certified kernels & models in
// `cl/formal/kernels/` and `cl/formal/models/`. Every test tears down via
// `destroy_expect_zero_leaks` (0 leaked bytes, 0 unsettled handles).
// ===========================================================================

fn create_minimal_disabled_runtime() -> Result<*mut MandrillRuntime, String> {
    let mut cfg = MandrillBudgetConfig {
        process_bytes: TEST_PROCESS_BYTES,
        event_ring_capacity: 16,
        event_ring_producers: 4,
        event_ring_takers: 2,
        panic_message_bytes: 128,
        event_ring_bytes: 0,
        tokio_workers: 2,
        tokio_task_admission: 16,
        tokio_blocking_admission: 4,
        tokio_timers: 8,
        tokio_bytes: 0,
        rayon_workers: 1,
        rayon_admission: 8,
        rayon_bytes: 0,
        server_bytes: 0,
        html_bytes: 0,
        cms_bytes: 0,
        sql_bytes: 0,
        identity_bytes: 0,
        web_bytes: 0,
        otel_bytes: 0,
        tracing_bytes: 0,
        error_detail_bytes: 256,
        diagnostic_capacity: 8,
    };
    let mut demand = MandrillDemandReport::default();
    // SAFETY: valid stack pointers for demand query.
    check_ok(
        unsafe { mandrill_runtime_compute_demand(&raw const cfg, &raw mut demand) },
        "disabled runtime compute_demand",
    )?;
    cfg.event_ring_bytes = demand.min_event_ring_bytes;
    cfg.tokio_bytes = demand.min_tokio_bytes;
    cfg.rayon_bytes = demand.min_rayon_bytes;
    let mut rt: *mut MandrillRuntime = core::ptr::null_mut();
    // SAFETY: valid stack pointers for runtime creation.
    check_ok(
        unsafe { mandrill_runtime_create(&raw const cfg, &raw mut rt) },
        "disabled runtime create",
    )?;
    if rt.is_null() {
        return Err(String::from("minimal disabled runtime returned null"));
    }
    Ok(rt)
}

// ---------------------------------------------------------------------------
// Domain 17: Core Primitives (`cache-accounting`, `cron-policy`, `json-codec`,
//            `effect-core-primitives` queues/permits & outbound HTTP/WS)
// ---------------------------------------------------------------------------

fn verify_d17_cache(rt: *mut MandrillRuntime) -> Result<(), String> {
    // Cache reconfigure rejects zero bounds.
    // SAFETY: live runtime; zero bounds must fail with InvalidConfig.
    assert_eq!(
        unsafe { mandrill_effect_cache_configure_ex(rt, 0, 64, 1_000, 1) },
        MandrillStatus::InvalidConfig.as_i32()
    );
    // SAFETY: live runtime; zero total bytes must fail with InvalidConfig.
    assert_eq!(
        unsafe { mandrill_effect_cache_configure_ex(rt, 4, 0, 1_000, 1) },
        MandrillStatus::InvalidConfig.as_i32()
    );
    // SAFETY: live runtime; zero active limit must fail with InvalidConfig.
    assert_eq!(
        unsafe { mandrill_effect_cache_configure_ex(rt, 4, 64, 1_000, 0) },
        MandrillStatus::InvalidConfig.as_i32()
    );
    // Cache LRU & byte conservation (`k1`=6, `k2`=6, overwrite `k1`=10, evict `k2` on `k3`=6).
    // SAFETY: live runtime with bounded 2-entry / 18-byte budget.
    check_ok(unsafe { mandrill_effect_cache_configure_ex(rt, 2, 18, 60_000, 2) }, "d17 cache cfg")?;
    // SAFETY: insert k1 (6 B) and k2 (6 B).
    check_ok(unsafe { mandrill_effect_cache_put(rt, b"k1".as_ptr(), 2, b"aaaa".as_ptr(), 4, 0) }, "d17 k1")?;
    // SAFETY: insert k2.
    check_ok(unsafe { mandrill_effect_cache_put(rt, b"k2".as_ptr(), 2, b"bbbb".as_ptr(), 4, 0) }, "d17 k2")?;
    let (mut entries, mut total_bytes, mut present) = (0_usize, 0_usize, 9_u32);
    // SAFETY: stats must conserve exact sum (2, 12).
    check_ok(unsafe { mandrill_effect_cache_stats(rt, &raw mut entries, &raw mut total_bytes) }, "d17 stats 1")?;
    assert_eq!((entries, total_bytes), (2, 12));
    // SAFETY: overwrite k1 (6 -> 10 B, total 16 <= 18) and keep it MRU.
    check_ok(unsafe { mandrill_effect_cache_put(rt, b"k1".as_ptr(), 2, b"aaaaaaaa".as_ptr(), 8, 0) }, "d17 k1 ow")?;
    // SAFETY: stats must conserve exact delta (2, 16).
    check_ok(unsafe { mandrill_effect_cache_stats(rt, &raw mut entries, &raw mut total_bytes) }, "d17 stats 2")?;
    assert_eq!((entries, total_bytes), (2, 16));
    // SAFETY: insert k3 (6 B) must evict LRU k2, leaving k1 (10 B) + k3 (6 B) = 16 B.
    check_ok(unsafe { mandrill_effect_cache_put(rt, b"k3".as_ptr(), 2, b"cccc".as_ptr(), 4, 0) }, "d17 k3")?;
    // SAFETY: verify k2 evicted and byte accounting conserved.
    check_ok(unsafe { mandrill_effect_cache_contains(rt, b"k2".as_ptr(), 2, &raw mut present) }, "d17 k2 gone")?;
    assert_eq!(present, 0);
    // SAFETY: verify exact final counts.
    check_ok(unsafe { mandrill_effect_cache_stats(rt, &raw mut entries, &raw mut total_bytes) }, "d17 stats 3")?;
    assert_eq!((entries, total_bytes), (2, 16));
    // SAFETY: entry exceeding max_total_bytes (18) rejected fail-closed.
    assert_eq!(
        unsafe { mandrill_effect_cache_put(rt, b"bg".as_ptr(), 2, [b'z'; 19].as_ptr(), 19, 0) },
        MandrillStatus::MemoryUnderbudget.as_i32()
    );
    // SAFETY: clear cache -> (0, 0).
    check_ok(unsafe { mandrill_effect_cache_clear(rt) }, "d17 cache clear")?;
    // SAFETY: verify zero stats after clear.
    check_ok(unsafe { mandrill_effect_cache_stats(rt, &raw mut entries, &raw mut total_bytes) }, "d17 stats 4")?;
    assert_eq!((entries, total_bytes), (0, 0));
    Ok(())
}

fn verify_d17_cron(rt: *mut MandrillRuntime) -> Result<(), String> {
    // Cron offset / search-budget / reversed-window / DST gap & overlap bounds.
    let expr = "0 30 2 * * *";
    let day0: i64 = 1_767_571_200_000;
    let trans: i64 = day0 + 2 * 3_600_000;
    let day6h: i64 = day0 + 6 * 3_600_000;
    let (mut buf, mut len) = ([0_u8; 2048], 0_usize);
    // SAFETY: invalid fixed UTC offset (> +86400s) rejected.
    assert_eq!(
        unsafe {
            mandrill_effect_cron_occurrences_between(
                rt, expr.as_ptr(), expr.len(), 0, 90_000, 0, 0, 10, 64, day0, day6h,
                buf.as_mut_ptr(), buf.len(), &raw mut len,
            )
        },
        MandrillStatus::InvalidArg.as_i32()
    );
    // SAFETY: zero max_days search budget rejected.
    assert_eq!(
        unsafe {
            mandrill_effect_cron_occurrences_between(
                rt, expr.as_ptr(), expr.len(), 0, 0, 0, 0, 0, 64, day0, day6h,
                buf.as_mut_ptr(), buf.len(), &raw mut len,
            )
        },
        MandrillStatus::InvalidArg.as_i32()
    );
    // SAFETY: zero max_candidates search budget rejected.
    assert_eq!(
        unsafe {
            mandrill_effect_cron_occurrences_between(
                rt, expr.as_ptr(), expr.len(), 0, 0, 0, 0, 10, 0, day0, day6h,
                buf.as_mut_ptr(), buf.len(), &raw mut len,
            )
        },
        MandrillStatus::InvalidArg.as_i32()
    );
    // SAFETY: reversed window (after_ms > through_ms) rejected.
    assert_eq!(
        unsafe {
            mandrill_effect_cron_occurrences_between(
                rt, expr.as_ptr(), expr.len(), 0, 0, 0, 0, 10, 64, day6h, day0,
                buf.as_mut_ptr(), buf.len(), &raw mut len,
            )
        },
        MandrillStatus::InvalidArg.as_i32()
    );
    // SAFETY: DST spring-forward gap with GapPolicy::Reject(1) returns Conflict.
    assert_eq!(
        unsafe {
            mandrill_effect_cron_eval_dst_window(
                rt, expr.as_ptr(), expr.len(), 0, 0, 3_600, trans, 1, 0, 10, 64, day0, day6h,
                buf.as_mut_ptr(), buf.len(), &raw mut len,
            )
        },
        MandrillStatus::Conflict.as_i32()
    );
    // SAFETY: DST fall-back overlap with OverlapPolicy::Both(2) yields 2 occurrences.
    check_ok(
        unsafe {
            mandrill_effect_cron_eval_dst_window(
                rt, expr.as_ptr(), expr.len(), 0, 3_600, 0, trans, 0, 2, 10, 64, day0, day6h,
                buf.as_mut_ptr(), buf.len(), &raw mut len,
            )
        },
        "d17 cron overlap both",
    )?;
    let val = parse_r10_json(buf.get(..len).ok_or_else(|| String::from("d17 cron slice"))?)?;
    assert_eq!(val.as_array().map(Vec::len), Some(2));
    Ok(())
}

fn verify_d17_json_and_queue(rt: *mut MandrillRuntime) -> Result<(), String> {
    // JsonWriter zero bounds, depth overflow, closed-handle rejection, & TLV duplicate-key policy.
    let (mut wid, mut buf, mut len) = (0_u64, [0_u8; 512], 0_usize);
    // SAFETY: zero max_bytes rejected.
    assert_eq!(
        unsafe { mandrill_effect_json_writer_begin_with_depth(rt, 0, 4, &raw mut wid) },
        MandrillStatus::InvalidConfig.as_i32()
    );
    // SAFETY: zero max_depth rejected.
    assert_eq!(
        unsafe { mandrill_effect_json_writer_begin_with_depth(rt, 128, 0, &raw mut wid) },
        MandrillStatus::InvalidConfig.as_i32()
    );
    // SAFETY: depth=1 rejects nested array and closed handle rejects further writes.
    check_ok(unsafe { mandrill_effect_json_writer_begin_with_depth(rt, 128, 1, &raw mut wid) }, "d17 jw begin")?;
    // SAFETY: depth 1 array succeeds.
    check_ok(unsafe { mandrill_effect_json_writer_begin_array(rt, wid) }, "d17 jw arr1")?;
    // SAFETY: depth 2 exceeds max_depth=1.
    assert_eq!(
        unsafe { mandrill_effect_json_writer_begin_array(rt, wid) },
        MandrillStatus::MemoryUnderbudget.as_i32()
    );
    // SAFETY: release writer and verify subsequent ops fail with NotFound.
    check_ok(unsafe { mandrill_effect_json_writer_release(rt, wid) }, "d17 jw release")?;
    // SAFETY: released handle rejected.
    assert_eq!(
        unsafe { mandrill_effect_json_writer_end_array(rt, wid) },
        MandrillStatus::NotFound.as_i32()
    );
    let dup = br#"{"a":1,"a":2}"#;
    // SAFETY: DuplicateFields::Reject(0) returns ProtocolError.
    assert_eq!(
        unsafe { mandrill_effect_json_parse_ex(rt, dup.as_ptr(), dup.len(), 256, 8, 0, 0, 0, buf.as_mut_ptr(), buf.len(), &raw mut len) },
        MandrillStatus::ProtocolError.as_i32()
    );
    // SAFETY: DuplicateFields::KeepLast(2) emits TLV object tag 6.
    check_ok(
        unsafe { mandrill_effect_json_parse_ex(rt, dup.as_ptr(), dup.len(), 256, 8, 0, 0, 2, buf.as_mut_ptr(), buf.len(), &raw mut len) },
        "d17 json parse keep_last",
    )?;
    assert_eq!(buf.first().copied(), Some(6));

    // PreparedQueue capacity & closed-drain invariants.
    let mut qid = 0_u64;
    // SAFETY: zero producers rejected.
    assert_eq!(
        unsafe { mandrill_effect_queue_create(rt, 2, 0, 1, &raw mut qid) },
        MandrillStatus::InvalidConfig.as_i32()
    );
    // SAFETY: zero takers rejected.
    assert_eq!(
        unsafe { mandrill_effect_queue_create(rt, 2, 1, 0, &raw mut qid) },
        MandrillStatus::InvalidConfig.as_i32()
    );
    // SAFETY: bounded queue cap=1 rejects second offer with Timeout, closes cleanly.
    check_ok(unsafe { mandrill_effect_queue_create(rt, 1, 1, 1, &raw mut qid) }, "d17 q create")?;
    // SAFETY: fill sole slot.
    check_ok(unsafe { mandrill_effect_queue_offer(rt, qid, b"x".as_ptr(), 1, 0) }, "d17 q offer 1")?;
    // SAFETY: overflow slot returns Timeout.
    assert_eq!(
        unsafe { mandrill_effect_queue_offer(rt, qid, b"y".as_ptr(), 1, 0) },
        MandrillStatus::Timeout.as_i32()
    );
    // SAFETY: drain shutdown and verify Closed after taking sole item.
    check_ok(unsafe { mandrill_effect_queue_shutdown(rt, qid, 0) }, "d17 q shutdown")?;
    // SAFETY: take sole item.
    check_ok(unsafe { mandrill_effect_queue_take(rt, qid, 0, buf.as_mut_ptr(), buf.len(), &raw mut len) }, "d17 q take")?;
    // SAFETY: closed empty queue returns Closed.
    assert_eq!(
        unsafe { mandrill_effect_queue_take(rt, qid, 0, buf.as_mut_ptr(), buf.len(), &raw mut len) },
        MandrillStatus::Closed.as_i32()
    );
    // SAFETY: destroy queue.
    check_ok(unsafe { mandrill_effect_queue_destroy(rt, qid) }, "d17 q destroy")
}

fn verify_d17_permits_and_transport(rt: *mut MandrillRuntime) -> Result<(), String> {
    // PreparedSemaphore permit conservation invariants.
    let (mut sem_id, mut p1, mut p_none, mut avail) = (0_u64, 0_u64, 99_u64, 0_usize);
    // SAFETY: zero semaphore capacity rejected.
    assert_eq!(
        unsafe { mandrill_effect_semaphore_create(rt, 0, 0, 1, &raw mut sem_id) },
        MandrillStatus::InvalidConfig.as_i32()
    );
    // SAFETY: permit conservation (cap=2, initial=2 -> acquire 2 -> 0 available -> release -> 2).
    check_ok(unsafe { mandrill_effect_semaphore_create(rt, 2, 2, 2, &raw mut sem_id) }, "d17 sem create")?;
    // SAFETY: acquire all 2 permits.
    check_ok(unsafe { mandrill_effect_semaphore_try_acquire(rt, sem_id, 2, &raw mut p1) }, "d17 sem acq")?;
    assert!(p1 > 0);
    // SAFETY: exhausted try_acquire yields 0.
    check_ok(unsafe { mandrill_effect_semaphore_try_acquire(rt, sem_id, 1, &raw mut p_none) }, "d17 sem none")?;
    assert_eq!(p_none, 0);
    // SAFETY: release restores both permits.
    check_ok(unsafe { mandrill_effect_semaphore_permit_release(rt, p1) }, "d17 sem rel")?;
    // SAFETY: check available == 2.
    check_ok(unsafe { mandrill_effect_semaphore_available(rt, sem_id, &raw mut avail) }, "d17 sem avail")?;
    assert_eq!(avail, 2);
    // SAFETY: destroy semaphore.
    check_ok(unsafe { mandrill_effect_semaphore_destroy(rt, sem_id) }, "d17 sem destroy")?;

    // Outbound HTTP/WS invalid-arg & closed-handle rejections.
    // SAFETY: null HTTP request pointer rejected.
    assert_eq!(
        unsafe { mandrill_effect_http_client_submit(rt, 17_001, core::ptr::null(), 1024) },
        MandrillStatus::InvalidArg.as_i32()
    );
    let ws_uri = "wss://peer.example.test/d17";
    let mut conn_id = 0_u64;
    // SAFETY: zero max_message_bytes rejected.
    assert_eq!(
        unsafe {
            mandrill_effect_ws_client_connect(
                rt, 17_002, ws_uri.as_ptr(), ws_uri.len(), core::ptr::null(), 0,
                0, 1024, 1_000, &raw mut conn_id,
            )
        },
        MandrillStatus::InvalidConfig.as_i32()
    );
    // SAFETY: zero close_timeout_ms rejected.
    assert_eq!(
        unsafe {
            mandrill_effect_ws_client_connect(
                rt, 17_003, ws_uri.as_ptr(), ws_uri.len(), core::ptr::null(), 0,
                1024, 1024, 0, &raw mut conn_id,
            )
        },
        MandrillStatus::InvalidConfig.as_i32()
    );
    // SAFETY: connect valid WS handle, reject invalid UTF-8 text frame, release, reject closed send.
    check_ok(
        unsafe {
            mandrill_effect_ws_client_connect(
                rt, 17_004, ws_uri.as_ptr(), ws_uri.len(), core::ptr::null(), 0,
                1024, 1024, 1_000, &raw mut conn_id,
            )
        },
        "d17 ws connect",
    )?;
    let _ = wait_one_event(rt)?;
    let bad_utf8: [u8; 2] = [0xff, 0xfe];
    // SAFETY: invalid UTF-8 text frame rejected with InvalidArg.
    assert_eq!(
        unsafe { mandrill_effect_ws_client_send(rt, conn_id, 0, bad_utf8.as_ptr(), bad_utf8.len()) },
        MandrillStatus::InvalidArg.as_i32()
    );
    // SAFETY: close and release WS handle and drain event.
    check_ok(unsafe { mandrill_effect_ws_client_close(rt, conn_id, 1000, b"done".as_ptr(), 4) }, "d17 ws close")?;
    // SAFETY: release WS handle.
    check_ok(unsafe { mandrill_effect_ws_client_release(rt, conn_id) }, "d17 ws release")?;
    let _ = wait_one_event(rt)?;
    // SAFETY: send on closed/released handle rejected.
    assert_ne!(
        unsafe { mandrill_effect_ws_client_send(rt, conn_id, 0, b"hi".as_ptr(), 2) },
        MandrillStatus::Ok.as_i32()
    );
    Ok(())
}

#[test]
fn formal_domain_17_core_primitives_conformance() -> Result<(), String> {
    let rt = create_full_runtime()?;
    verify_d17_cache(rt)?;
    verify_d17_cron(rt)?;
    verify_d17_json_and_queue(rt)?;
    verify_d17_permits_and_transport(rt)?;
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

// ---------------------------------------------------------------------------
// Domain 18: `PreparedServer`, HTTP/1 & HTTP/2 limits, WS options,
//            `BodyStatus`, RFC 9110 validator precedence, Preconditions & OnExit
// ---------------------------------------------------------------------------

fn verify_d18_limits_and_status(rt: *mut MandrillRuntime) {
    let mut cfg = MandrillServerConfig::defaults();
    cfg.protocols = 2;
    cfg.has_http1_limits = 1;
    cfg.http1_read_buffer_bytes = 8191;
    // SAFETY: HTTP/1 read_buffer_bytes < 8192 must be rejected.
    assert_ne!(unsafe { mandrill_server_configure(rt, &raw const cfg) }, MandrillStatus::Ok.as_i32());

    let mut bad_h2_low = MandrillServerConfig::defaults();
    bad_h2_low.has_http2_limits = 1;
    bad_h2_low.http2_max_frame_bytes = 16_383;
    // SAFETY: HTTP/2 max_frame_bytes < 16384 must be rejected.
    assert_ne!(unsafe { mandrill_server_configure(rt, &raw const bad_h2_low) }, MandrillStatus::Ok.as_i32());

    let mut bad_h2_high = bad_h2_low;
    bad_h2_high.http2_max_frame_bytes = 16_777_216;
    // SAFETY: HTTP/2 max_frame_bytes > 16777215 must be rejected.
    assert_ne!(unsafe { mandrill_server_configure(rt, &raw const bad_h2_high) }, MandrillStatus::Ok.as_i32());

    let mut bad_ws = MandrillWsOptions::defaults();
    bad_ws.max_write_buffer_bytes = bad_ws.write_buffer_bytes;
    // SAFETY: WS max_write_buffer_bytes <= write_buffer_bytes must be rejected.
    assert_ne!(unsafe { mandrill_server_configure_ws_options(rt, &raw const bad_ws) }, MandrillStatus::Ok.as_i32());

    // BodyStatus contract: 204/205/304/199/1000 rejected; 200/201/503/999 accepted.
    for rejected in [199_u16, 204, 205, 304, 1000] {
        assert_ne!(mandrill_server_validate_status(0, rejected), MandrillStatus::Ok.as_i32());
    }
    for accepted in [200_u16, 201, 503, 999] {
        assert_eq!(mandrill_server_validate_status(0, accepted), MandrillStatus::Ok.as_i32());
    }
}

fn verify_d18_validators_and_on_exit(rt: *mut MandrillRuntime) -> Result<(), String> {
    // RFC 9110 Section 13.2.2 validator precedence: If-Match failure (412) beats If-None-Match (304).
    let (etag, lm) = ("\"v1\"", 1_700_000_000_i64);
    let (mut dec, mut st, mut hbuf, mut hlen) = (0_u32, 0_u16, [0_u8; 512], 0_usize);
    let both = [
        header_pair("if-match", "\"stale\""),
        header_pair("if-none-match", "\"v1\""),
    ];
    // SAFETY: valid slices and stack output buffers.
    check_ok(
        unsafe {
            mandrill_server_evaluate_validators(
                b"GET".as_ptr(), 3, 1, etag.as_ptr(), etag.len(), 1, lm,
                both.as_ptr(), both.len(),
                &raw mut dec, &raw mut st, hbuf.as_mut_ptr(), hbuf.len(), &raw mut hlen,
            )
        },
        "d18 precedence if-match over inm",
    )?;
    assert_eq!((dec, st), (2, 412));

    let inm = [header_pair("if-none-match", "\"v1\"")];
    // SAFETY: GET with matching If-None-Match yields 304 Not Modified.
    check_ok(
        unsafe {
            mandrill_server_evaluate_validators(
                b"GET".as_ptr(), 3, 1, etag.as_ptr(), etag.len(), 1, lm,
                inm.as_ptr(), inm.len(),
                &raw mut dec, &raw mut st, hbuf.as_mut_ptr(), hbuf.len(), &raw mut hlen,
            )
        },
        "d18 inm get 304",
    )?;
    assert_eq!((dec, st), (1, 304));

    // Preconditions short-circuit + OnExit post-commit immutability on synthetic route.
    let route = MandrillRouteSpec {
        route_id: 1801,
        name: bs_str("d18-item"),
        method: bs_str("GET"),
        pattern: bs_str("/d18/item"),
        flags: 0,
    };
    // SAFETY: register route and validator binding.
    check_ok(unsafe { mandrill_server_register_route(rt, &raw const route) }, "d18 reg route")?;
    // SAFETY: bind ETag validator `"v1"`.
    check_ok(unsafe { mandrill_server_register_route_validators(rt, 1801, 1, etag.as_ptr(), etag.len(), 0, 0) }, "d18 reg val")?;
    let mut req_id = 0_u64;
    // SAFETY: matching If-None-Match short-circuits to 304 without queuing handler work.
    check_ok(
        unsafe {
            mandrill_server_inject_synthetic_request(
                rt, b"GET".as_ptr(), 3, b"/d18/item".as_ptr(), 9, core::ptr::null(), 0,
                inm.as_ptr(), inm.len(), core::ptr::null(), 0, &raw mut req_id,
            )
        },
        "d18 inject 304",
    )?;
    let (mut bbuf, mut blen) = ([0_u8; 128], 0_usize);
    // SAFETY: read short-circuited 304 response.
    check_ok(
        unsafe {
            mandrill_server_read_synthetic_response(
                rt, req_id, &raw mut st, hbuf.as_mut_ptr(), hbuf.len(), &raw mut hlen,
                bbuf.as_mut_ptr(), bbuf.len(), &raw mut blen,
            )
        },
        "d18 read 304",
    )?;
    assert_eq!((st, blen), (304, 0));
    let mut exit_count = 0_u64;
    // SAFETY: query OnExit count after committed 304.
    check_ok(unsafe { mandrill_server_on_exit_count(rt, &raw mut exit_count) }, "d18 on_exit_count")?;
    assert!(exit_count >= 1);
    let mut log_buf = [0_u8; 1024];
    // SAFETY: drain OnExit log confirming post-commit record.
    check_ok(unsafe { mandrill_server_drain_on_exit_log(rt, log_buf.as_mut_ptr(), log_buf.len(), &raw mut hlen) }, "d18 drain log")?;
    assert!(hlen > 0);
    // SAFETY: attempting to overwrite an already-committed response must fail (post-commit immutability).
    let late_head = MandrillHttpResponseHead {
        status_code: 200,
        flags: 0,
        header_count: 0,
        headers_ptr: core::ptr::null(),
        content_type: bs_str("text/plain"),
    };
    assert_ne!(
        unsafe { mandrill_http_respond_bytes(rt, req_id, &raw const late_head, b"late".as_ptr(), 4) },
        MandrillStatus::Ok.as_i32()
    );
    Ok(())
}

#[test]
fn formal_domain_18_server_prepared_host_conformance() -> Result<(), String> {
    let rt = create_full_runtime()?;
    verify_d18_limits_and_status(rt);
    verify_d18_validators_and_on_exit(rt)?;
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

// ---------------------------------------------------------------------------
// Domain 19: Web Policy (HSTS preload, CORS, OutputCache, Maintenance,
//            `/readyz` availability, LoopbackExposure)
// ---------------------------------------------------------------------------

fn verify_d19_hsts_cors_and_cache(rt: *mut MandrillRuntime) -> Result<(), String> {
    let bad_hsts_preload = MandrillWebPolicyConfig {
        feature_flags: MANDRILL_WEB_FLAG_HSTS,
        hsts_max_age_secs: 31_536_000,
        hsts_include_subdomains: 0,
        hsts_preload: 1,
        ..MandrillWebPolicyConfig::defaults()
    };
    // SAFETY: HSTS preload without include_subdomains must be rejected.
    assert_ne!(unsafe { mandrill_web_configure_policy(rt, &raw const bad_hsts_preload) }, MandrillStatus::Ok.as_i32());

    let bad_hsts_age = MandrillWebPolicyConfig {
        feature_flags: MANDRILL_WEB_FLAG_HSTS,
        hsts_max_age_secs: 0,
        hsts_include_subdomains: 1,
        hsts_preload: 1,
        ..MandrillWebPolicyConfig::defaults()
    };
    // SAFETY: HSTS preload with zero max-age must be rejected.
    assert_ne!(unsafe { mandrill_web_configure_policy(rt, &raw const bad_hsts_age) }, MandrillStatus::Ok.as_i32());

    let bad_cors = MandrillWebPolicyConfig {
        feature_flags: MANDRILL_WEB_FLAG_CORS,
        cors_credentials: 1,
        cors_origins: bs_str("*"),
        cors_methods: bs_str("GET,POST"),
        ..MandrillWebPolicyConfig::defaults()
    };
    // SAFETY: CORS wildcard origin + credentials must be rejected.
    assert_ne!(unsafe { mandrill_web_configure_policy(rt, &raw const bad_cors) }, MandrillStatus::Ok.as_i32());

    let base_cache = MandrillOutputCacheConfig {
        name: bs_str("d19-cache"),
        vary_headers: bs_str("Accept-Language"),
        response_bytes: 4096,
        key_bytes: 256,
        entries: 8,
        maximum_active: 2,
        retain_ms: 5_000,
        vary_query: 1,
        max_dependencies: 4,
    };
    for forbidden_hdr in ["Authorization", "Cookie", "Accept-Language,Accept-Language"] {
        let bad_cache = MandrillOutputCacheConfig {
            vary_headers: bs_str(forbidden_hdr),
            ..base_cache
        };
        // SAFETY: OutputCache must reject auth/cookie/duplicate headers in vary partition key.
        assert_ne!(
            unsafe { mandrill_web_output_cache_configure(rt, &raw const bad_cache) },
            MandrillStatus::Ok.as_i32()
        );
    }
    // SAFETY: valid OutputCache config succeeds.
    check_ok(unsafe { mandrill_web_output_cache_configure(rt, &raw const base_cache) }, "d19 cache ok")
}

fn verify_d19_maintenance_readyz_and_loopback(rt: *mut MandrillRuntime) -> Result<(), String> {
    // MaintenanceMode: Draining denies reads/mutations/new-sessions with Retry-After header.
    // SAFETY: zero Retry-After rejected.
    assert_ne!(
        unsafe { mandrill_web_maintenance_init(rt, MandrillMaintenanceMode::Open as u32, 0) },
        MandrillStatus::Ok.as_i32()
    );
    // SAFETY: valid maintenance init + switch to Draining.
    check_ok(unsafe { mandrill_web_maintenance_init(rt, MandrillMaintenanceMode::Open as u32, 30) }, "d19 maint init")?;
    // SAFETY: transition to Draining.
    check_ok(unsafe { mandrill_web_maintenance_set_mode(rt, MandrillMaintenanceMode::Draining as u32) }, "d19 maint drain")?;
    let (mut admitted, mut hbuf, mut hlen) = (1_u8, [0_u8; 512], 0_usize);
    // SAFETY: mutation under Draining denied with Retry-After.
    check_ok(
        unsafe {
            mandrill_web_maintenance_check(
                rt, MandrillAdmissionClass::Mutation as u32,
                &raw mut admitted, hbuf.as_mut_ptr(), hbuf.len(), &raw mut hlen,
            )
        },
        "d19 maint check mutation",
    )?;
    assert_eq!(admitted, 0);
    let hdrs = unpack_packed_headers(hbuf.get(..hlen).ok_or_else(|| String::from("d19 hdr slice"))?)?;
    assert!(hdrs.iter().any(|(k, _)| k.eq_ignore_ascii_case("retry-after")));

    // Availability /readyz: probe failure -> 503.
    let down_probe = [MandrillAvailabilityProbeSpec {
        name: bs_str("db"),
        role: MandrillProbeRole::Readiness as u32,
        required: 1,
        initial_state: MandrillSignalState::Unavailable as u32,
        simulated_delay_ms: 0,
    }];
    let avail_cfg = MandrillAvailabilityConfig {
        service: bs_str("mandrill-d19"),
        probes_ptr: down_probe.as_ptr(),
        probes_len: down_probe.len(),
        per_probe_timeout_ms: 500,
        overall_timeout_ms: 1_000,
        parallelism: 2,
        use_maintenance_traffic_ready: 1,
    };
    // SAFETY: configure availability with failing required probe.
    check_ok(unsafe { mandrill_web_availability_configure(rt, &raw const avail_cfg) }, "d19 avail down")?;
    let (mut st, mut acc, mut deg, mut jbuf, mut jlen) = (0_u16, 1_u8, 0_u8, [0_u8; 2048], 0_usize);
    // SAFETY: report readiness with failed probe -> 503.
    check_ok(
        unsafe {
            mandrill_web_availability_report(
                rt, MandrillProbeRole::Readiness as u32,
                &raw mut st, &raw mut acc, &raw mut deg, jbuf.as_mut_ptr(), jbuf.len(), &raw mut jlen,
            )
        },
        "d19 readyz 503",
    )?;
    assert_eq!(st, 503);

    // LoopbackExposure: non-loopback rejected, loopback accepted and cleanly stopped
    // (use a fresh runtime so REGION_WEB is not already occupied by OutputCache/Availability).
    let lb_rt = create_full_runtime()?;
    let bad_host = MandrillPrometheusHostConfig {
        bind_addr: bs_str("0.0.0.0:0"),
        scrape_path: bs_str("/metrics"),
        max_output_bytes: 65_536,
        concurrent_scrapes: 1,
        protocols: 0,
    };
    let mut port = 0_u16;
    // SAFETY: non-loopback bind address must be rejected.
    assert_ne!(
        unsafe { mandrill_web_prometheus_start_loopback(lb_rt, &raw const bad_host, &raw mut port) },
        MandrillStatus::Ok.as_i32()
    );
    let ok_host = MandrillPrometheusHostConfig { bind_addr: bs_str("127.0.0.1:0"), ..bad_host };
    // SAFETY: loopback bind succeeds and stops cleanly.
    check_ok(unsafe { mandrill_web_prometheus_start_loopback(lb_rt, &raw const ok_host, &raw mut port) }, "d19 loopback start")?;
    assert!(port > 0);
    // SAFETY: stop loopback metrics listener.
    check_ok(unsafe { mandrill_web_prometheus_stop_loopback(lb_rt) }, "d19 loopback stop")?;
    destroy_expect_zero_leaks(lb_rt, ALL_ENABLED_PARTITIONS)
}

#[test]
fn formal_domain_19_web_policy_conformance() -> Result<(), String> {
    let rt = create_full_runtime()?;
    verify_d19_hsts_cors_and_cache(rt)?;
    verify_d19_maintenance_readyz_and_loopback(rt)?;
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

// ---------------------------------------------------------------------------
// Domain 20: SQL Pool Config, `no_tx` / Dirty Migrations, Redacted Telemetry
//            & Count Conservation, Cursor Closure Before Pool Close
// ---------------------------------------------------------------------------

fn verify_d20_migrations(rt: *mut MandrillRuntime, pool_id: u64) -> Result<(), String> {
    // `no_tx` migration requires `allow_maintenance == 1`.
    let good_mig = [MandrillSqlMigrationSpecV2 {
        version: 1,
        reversible: 1,
        no_tx: 1,
        description: bs_str("d20 table"),
        up_sql: bs_str("CREATE TABLE d20_mig (id INTEGER PRIMARY KEY)"),
        down_sql: bs_str("DROP TABLE d20_mig"),
    }];
    let no_maint = MandrillSqlMigrateRequest {
        pool_id,
        journal: bs_str("_d20_journal"),
        migrations_ptr: good_mig.as_ptr(),
        migration_count: good_mig.len(),
        count: 1,
        allow_maintenance: 0,
        step_applied: 0,
    };
    // SAFETY: `no_tx` without maintenance must fail with MaintenanceRequired.
    let rc_no_maint = unsafe { mandrill_sql_migrate_up_v2_async(rt, &raw const no_maint, 2001) };
    if rc_no_maint == MandrillStatus::Ok.as_i32() {
        assert_eq!(wait_one_event(rt)?.status, MandrillStatus::MaintenanceRequired.as_i32());
    } else {
        assert_eq!(rc_no_maint, MandrillStatus::MaintenanceRequired.as_i32());
    }
    let with_maint = MandrillSqlMigrateRequest { allow_maintenance: 1, ..no_maint };
    // SAFETY: `no_tx` with maintenance succeeds.
    check_ok(unsafe { mandrill_sql_migrate_up_v2_async(rt, &raw const with_maint, 2002) }, "d20 migrate ok")?;
    assert_eq!(wait_one_event(rt)?.status, MandrillStatus::Ok.as_i32());

    // Dirty-migration blocking until `recover`: failing `no_tx` step marks dirty, blocks retry, clears on recover.
    let dirty_mig = [
        good_mig[0],
        MandrillSqlMigrationSpecV2 {
            version: 2,
            reversible: 1,
            no_tx: 1,
            description: bs_str("d20 dirty step"),
            up_sql: bs_str("SELECT * FROM nonexistent_d20_table"),
            down_sql: bs_str("SELECT 1"),
        },
    ];
    let dirty_req = MandrillSqlMigrateRequest {
        migrations_ptr: dirty_mig.as_ptr(),
        migration_count: dirty_mig.len(),
        ..with_maint
    };
    // SAFETY: step 2 fails intentionally inside `no_tx`, recording a dirty marker.
    if unsafe { mandrill_sql_migrate_up_v2_async(rt, &raw const dirty_req, 2003) } == MandrillStatus::Ok.as_i32() {
        assert_ne!(wait_one_event(rt)?.status, MandrillStatus::Ok.as_i32());
    }
    // SAFETY: inspect plan to observe dirty flag if recorded, then recover cleanly.
    check_ok(unsafe { mandrill_sql_migrate_plan_v2_async(rt, &raw const dirty_req, 2004) }, "d20 plan dirty")?;
    let plan_ev = wait_one_event(rt)?;
    assert_eq!(plan_ev.status, MandrillStatus::Ok.as_i32());
    let (mut pending, mut down_len, mut down_vers) = (0_usize, 0_usize, [0_i64; 4]);
    let mut dirty = MandrillSqlDirtyMigrationInfo::empty();
    // SAFETY: drain migration plan detail.
    check_ok(
        unsafe {
            mandrill_sql_take_migration_plan_detail(
                rt, plan_ev.resource_id, &raw mut pending, &raw mut dirty,
                down_vers.as_mut_ptr(), down_vers.len(), &raw mut down_len,
            )
        },
        "d20 take plan detail",
    )?;
    if dirty.has_dirty == 1 {
        // SAFETY: subsequent up must remain blocked while dirty marker is unresolved.
        let blocked_rc = unsafe { mandrill_sql_migrate_up_v2_async(rt, &raw const dirty_req, 2005) };
        if blocked_rc == MandrillStatus::Ok.as_i32() {
            assert_ne!(wait_one_event(rt)?.status, MandrillStatus::Ok.as_i32());
        }
        // SAFETY: explicit recover clears the dirty marker.
        check_ok(unsafe { mandrill_sql_migrate_recover_v2_async(rt, &raw const dirty_req, 2006) }, "d20 recover")?;
        assert_eq!(wait_one_event(rt)?.status, MandrillStatus::Ok.as_i32());
    }
    Ok(())
}

#[test]
fn formal_domain_20_sql_config_telemetry_conformance() -> Result<(), String> {
    let rt = create_full_runtime()?;
    let base = MandrillSqlPoolOpenConfig {
        url: bs_str(":memory:"),
        max_connections: 2,
        min_connections: 0,
        ..MandrillSqlPoolOpenConfig::defaults()
    };
    let rejected = [
        MandrillSqlPoolOpenConfig { min_connections: 3, max_connections: 2, ..base },
        MandrillSqlPoolOpenConfig { flags: MANDRILL_SQL_FLAG_READ_ONLY | MANDRILL_SQL_FLAG_CREATE_IF_MISSING, ..base },
        MandrillSqlPoolOpenConfig { encryption_cipher: bs_str("aegis256"), encryption_hexkey: bs_str("abcd"), ..base },
        MandrillSqlPoolOpenConfig { sync_remote_url: bs_str("https://sync.example.test"), ..base },
    ];
    let mut bad_pool = 0_u64;
    for cfg in &rejected {
        // SAFETY: invalid pool configs must be rejected.
        assert_ne!(unsafe { mandrill_sql_pool_open_with_config(rt, cfg, &raw mut bad_pool) }, MandrillStatus::Ok.as_i32());
    }

    let pool_id = open_r13_memory_pool(rt)?;
    seed_r13_cursor_rows(rt, pool_id)?;
    verify_d20_migrations(rt, pool_id)?;

    // Telemetry observation: strictly numeric redacted snapshot + count conservation.
    let mut snap = MandrillSqlObservationSnapshot::default();
    // SAFETY: live runtime and stack snapshot out-pointer.
    check_ok(unsafe { mandrill_sql_telemetry_snapshot(rt, &raw mut snap) }, "d20 telemetry")?;
    assert!(snap.completed > 0);
    assert_eq!(snap.completed, snap.succeeded + snap.failed + snap.defected + snap.interrupted);
    assert!(snap.cleanup_failed <= snap.completed);
    assert!(snap.op_counts.iter().sum::<u64>() > 0);
    assert_eq!(size_of::<MandrillSqlObservationSnapshot>(), 152);

    // Cursor closure must precede pool close.
    let cursor_id = open_r13_cursor(rt, pool_id, 0, "SELECT id FROM r13_rows ORDER BY id", 4, 2007)?;
    // SAFETY: pool_close with open cursor must fail with Conflict.
    assert_eq!(unsafe { mandrill_sql_pool_close(rt, pool_id) }, MandrillStatus::Conflict.as_i32());
    // SAFETY: close cursor then close pool cleanly.
    check_ok(unsafe { mandrill_sql_cursor_close(rt, cursor_id) }, "d20 cursor close")?;
    // SAFETY: close pool after cursor closed.
    check_ok(unsafe { mandrill_sql_pool_close(rt, pool_id) }, "d20 pool close")?;
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

// ---------------------------------------------------------------------------
// Domain 21: Identity Workflows (options bounds, MFA non-bypass, keyring
//            rotation, durable revocation, ConcurrencyStamp, scoped pagination)
// ---------------------------------------------------------------------------

fn verify_d21_stamp_and_keyring(rt1: *mut MandrillRuntime) -> Result<(), String> {
    // ConcurrencyStamp conflict rejection on role rename/delete.
    let (mut rid_buf, mut rid_len, mut st_buf, mut st_len) = ([0_u8; 128], 0_usize, [0_u8; 128], 0_usize);
    // SAFETY: create role capturing initial ConcurrencyStamp.
    check_ok(
        unsafe {
            mandrill_identity_create_role(
                rt1, b"editor".as_ptr(), 6,
                rid_buf.as_mut_ptr(), rid_buf.len(), &raw mut rid_len,
                st_buf.as_mut_ptr(), st_buf.len(), &raw mut st_len,
            )
        },
        "d21 create_role",
    )?;
    let role_id = slice_utf8(&rid_buf, rid_len)?;
    let good_stamp = slice_utf8(&st_buf, st_len)?;
    let stale_stamp = "00000000-0000-0000-0000-000000000000";
    // SAFETY: stale ConcurrencyStamp must fail rename.
    assert_ne!(
        unsafe {
            mandrill_identity_rename_role(
                rt1, role_id.as_ptr(), role_id.len(),
                stale_stamp.as_ptr(), stale_stamp.len(),
                b"chief-editor".as_ptr(), 12,
                st_buf.as_mut_ptr(), st_buf.len(), &raw mut st_len,
            )
        },
        MandrillStatus::Ok.as_i32()
    );
    // SAFETY: valid ConcurrencyStamp succeeds and rotates stamp.
    check_ok(
        unsafe {
            mandrill_identity_rename_role(
                rt1, role_id.as_ptr(), role_id.len(),
                good_stamp.as_ptr(), good_stamp.len(),
                b"chief-editor".as_ptr(), 12,
                st_buf.as_mut_ptr(), st_buf.len(), &raw mut st_len,
            )
        },
        "d21 rename_role ok",
    )?;
    let next_stamp = slice_utf8(&st_buf, st_len)?;
    // SAFETY: deleting with old stamp must fail; deleting with rotated stamp succeeds.
    assert_ne!(
        unsafe { mandrill_identity_delete_role(rt1, role_id.as_ptr(), role_id.len(), good_stamp.as_ptr(), good_stamp.len()) },
        MandrillStatus::Ok.as_i32()
    );
    // SAFETY: delete with fresh stamp succeeds.
    check_ok(
        unsafe { mandrill_identity_delete_role(rt1, role_id.as_ptr(), role_id.len(), next_stamp.as_ptr(), next_stamp.len()) },
        "d21 delete_role ok",
    )?;

    // Keyring rotation: Active encrypts, DecryptOnly decrypts old, Revoked rejects old.
    let initial_status = r14_keyring_status(rt1)?;
    let old_key_len = initial_status.active_key_id_len as usize;
    let old_key_id = core::str::from_utf8(
        initial_status.active_key_id.get(..old_key_len).ok_or_else(|| String::from("d21 key id"))?,
    )
    .map_err(|e| e.to_string())?
    .to_owned();
    let plain = b"d21-secret";
    let old_ct = r14_keyring_protect(rt1, plain)?;
    let (mut rot_buf, mut rot_len, mut out_buf, mut out_len) = ([0_u8; 64], 0_usize, [0_u8; 256], 0_usize);
    // SAFETY: rotate active key so previous key transitions to DecryptOnly.
    check_ok(
        unsafe { mandrill_identity_keyring_rotate(rt1, rot_buf.as_mut_ptr(), rot_buf.len(), &raw mut rot_len) },
        "d21 keyring_rotate",
    )?;
    check_ok(r14_keyring_unprotect_rc(rt1, &old_ct, &mut out_buf, &mut out_len), "d21 decrypt_only ok")?;
    assert_eq!(out_buf.get(..out_len), Some(plain.as_slice()));
    let new_ct = r14_keyring_protect(rt1, plain)?;
    // SAFETY: revoke old key -> old ciphertext rejected, new active key ciphertext still decrypts.
    check_ok(unsafe { mandrill_identity_keyring_revoke(rt1, old_key_id.as_ptr(), old_key_id.len()) }, "d21 revoke")?;
    assert_ne!(r14_keyring_unprotect_rc(rt1, &old_ct, &mut out_buf, &mut out_len), MandrillStatus::Ok.as_i32());
    check_ok(r14_keyring_unprotect_rc(rt1, &new_ct, &mut out_buf, &mut out_len), "d21 active ok")
}

#[test]
fn formal_domain_21_identity_workflows_conformance() -> Result<(), String> {
    let tmp = TempTestDir::create("formal-d21-identity")?;
    let db_path = tmp.file_path_string("d21_identity.db")?;
    let rt1 = create_full_runtime()?;
    let pool1 = r14_open_sql_file_pool(rt1, &db_path)?;
    // NativeIdentityOptions password/lockout/challenge/SameSite bounds.
    r14_verify_invalid_configs_v2(rt1, pool1);
    r14_init_v2(rt1, pool1)?;
    verify_d21_stamp_and_keyring(rt1)?;

    // MFA non-bypass + durable session revocation + scoped pagination limits (0 / 201 rejected).
    let email = "d21@example.test";
    let user_id = r14_signup_user(rt1, email, R14_VALID_PASSWORD)?;
    let cookie = r14_login_async_cookie(rt1, email, R14_VALID_PASSWORD, 2101)?;
    r14_verify_scoped_pages(rt1, &user_id, &cookie)?;
    let _recovery = r14_confirm_email_and_enable_totp(rt1, &user_id, &cookie)?;
    let _pending = r14_login_expect_pending_2fa(rt1, email, R14_VALID_PASSWORD)?;
    let (mut clr_buf, mut clr_len) = ([0_u8; 2048], 0_usize);
    // SAFETY: logout revokes session durably in SQLite/Turso.
    check_ok(
        unsafe { mandrill_identity_logout(rt1, cookie.as_ptr(), cookie.len(), clr_buf.as_mut_ptr(), clr_buf.len(), &raw mut clr_len) },
        "d21 logout",
    )?;
    // SAFETY: close pool before reopening in fresh runtime.
    check_ok(unsafe { mandrill_sql_pool_close(rt1, pool1) }, "d21 close pool1")?;
    destroy_expect_zero_leaks(rt1, ALL_ENABLED_PARTITIONS)?;

    let rt2 = create_full_runtime()?;
    let pool2 = r14_open_sql_file_pool(rt2, &db_path)?;
    r14_init_v2(rt2, pool2)?;
    let mut auth_ctx = empty_auth_ctx();
    // SAFETY: logged-out cookie remains rejected after runtime restart.
    assert_ne!(
        unsafe { mandrill_identity_authenticate_cookie(rt2, cookie.as_ptr(), cookie.len(), &raw mut auth_ctx) },
        MandrillStatus::Ok.as_i32()
    );
    // SAFETY: close reopened pool cleanly.
    check_ok(unsafe { mandrill_sql_pool_close(rt2, pool2) }, "d21 close pool2")?;
    destroy_expect_zero_leaks(rt2, ALL_ENABLED_PARTITIONS)
}

// ---------------------------------------------------------------------------
// Domain 22: HTML5 Security / Runtime / DSD Suspense / ProgressivePage &
//            CMS Routing / Access / Validation / Hero / Temporal / SEO
// ---------------------------------------------------------------------------

fn verify_d22_html_conformance(rt: *mut MandrillRuntime) -> Result<(), String> {
    // URL scheme safety: reject javascript: & executable/image data:, accept inert `data:,` & https://.
    let mut is_safe = 0_u32;
    for (url, want) in [
        ("https://ok.example", 1_u32),
        ("data:,", 1_u32),
        ("javascript:alert(1)", 0_u32),
        ("data:image/png;base64,AA==", 0_u32),
    ] {
        // SAFETY: valid UTF-8 URL slice and scalar pointer.
        check_ok(unsafe { mandrill_html_check_safe_url(url.as_ptr(), url.len(), &raw mut is_safe) }, "d22 safe_url")?;
        assert_eq!(is_safe, want, "unexpected URL safety result for {url}");
    }

    // HtmlRuntimeConfig zero bounds rejected.
    let bad_cfg = MandrillHtmlRuntimeConfig {
        max_concurrent_streams: 0,
        max_concurrent_suspense: 2,
        max_boundaries_per_suspense: 2,
        max_prefix_bytes: 1024,
        max_suffix_bytes: 1024,
        max_chunk_bytes: 1024,
        max_sse_frame_bytes: 1024,
        panic_message_bytes: 128,
    };
    // SAFETY: zero max_concurrent_streams must be rejected.
    assert_ne!(unsafe { mandrill_html_runtime_configure(rt, &raw const bad_cfg) }, MandrillStatus::Ok.as_i32());
    r15_html_configure_and_stats(rt)?;

    // Ident, comment, raw-text, and SSE CR/LF injection rejections.
    let mut sid = 0_u64;
    // SAFETY: create sink for injection rejection checks.
    check_ok(unsafe { mandrill_html_sink_create(rt, 4096, &raw mut sid) }, "d22 sink_create")?;
    // SAFETY: invalid HTML ident rejected.
    assert_ne!(unsafe { mandrill_html_sink_open_tag(rt, sid, b"bad<tag".as_ptr(), 7, 0) }, MandrillStatus::Ok.as_i32());
    // SAFETY: comment breakout rejected.
    assert_ne!(unsafe { mandrill_html_sink_write_comment(rt, sid, b"bad --> comment".as_ptr(), 15) }, MandrillStatus::Ok.as_i32());
    // SAFETY: raw-text </script breakout rejected.
    assert_ne!(
        unsafe { mandrill_html_sink_write_raw_text(rt, sid, b"script".as_ptr(), 6, b"x</script>y".as_ptr(), 11) },
        MandrillStatus::Ok.as_i32()
    );
    // SAFETY: release sink cleanly after rejections.
    check_ok(unsafe { mandrill_html_sink_release(rt, sid) }, "d22 sink_release")?;

    let sse_sid = r15_make_sink_with_markup(rt, "div", "sse")?;
    let bad_opts = MandrillDatastarPatchOptions {
        mode: MandrillDatastarMode::Outer as u32,
        use_view_transition: 0,
        only_if_missing: 0,
        pad: 0,
        selector: bs_str("#panel"),
        event_id: bs_str("ev\r\nbad"),
        if_missing_policy: bs_str(""),
    };
    let (mut buf, mut out_len) = ([0_u8; 1024], 0_usize);
    // SAFETY: CR/LF in SSE event_id rejected.
    assert_ne!(
        unsafe { mandrill_html_datastar_patch_elements_v2(rt, &raw const bad_opts, sse_sid, buf.as_mut_ptr(), buf.len(), &raw mut out_len) },
        MandrillStatus::Ok.as_i32()
    );
    // SAFETY: release unused SSE sink cleanly.
    check_ok(unsafe { mandrill_html_sink_release(rt, sse_sid) }, "d22 sse sink release")?;

    // DSD Suspense + ProgressivePage 0-leak finish/abort lifecycles.
    r15_html_suspense_v2_and_abort(rt)?;
    r15_html_progressive_stream_outlet(rt)
}

#[test]
fn formal_domain_22_html_cms_conformance() -> Result<(), String> {
    let rt = create_full_runtime()?;
    verify_d22_html_conformance(rt)?;

    r15_register_cms_resource(rt, "posts", "posts")?;
    r15_register_cms_resource(rt, "articles", "articles")?;
    r15_cms_access_check_matrix(rt)?;
    r15_cms_routing_and_temporal(rt)?;
    r15_cms_validation_commands_and_forms(rt)?;
    r15_cms_relations_v2_and_mutate(rt)?;
    r15_cms_media_and_authoring(rt)?;

    // Temporal duration normalization & SEO filtered-list invariants.
    let (mut buf, mut out_len) = ([0_u8; 2048], 0_usize);
    // SAFETY: valid duration `120m` normalizes to JSON containing canonical/minutes.
    check_ok(
        unsafe { mandrill_cms_normalize_duration(rt, b"120m".as_ptr(), 4, buf.as_mut_ptr(), buf.len(), &raw mut out_len) },
        "d22 normalize_duration ok",
    )?;
    assert!(slice_utf8(&buf, out_len)?.contains("\"minutes\":120"));
    // SAFETY: invalid duration rejected.
    assert_ne!(
        unsafe { mandrill_cms_normalize_duration(rt, b"not-a-duration".as_ptr(), 14, buf.as_mut_ptr(), buf.len(), &raw mut out_len) },
        MandrillStatus::Ok.as_i32()
    );

    let seo_payload = r#"{"origin":"https://example.test","path":"/posts?tag=news","has_filters":true}"#;
    // SAFETY: filtered list defaults to `noindex,follow` when `indexable_filtered_list` is false.
    check_ok(
        unsafe {
            mandrill_cms_filtered_list_seo(
                rt, b"posts".as_ptr(), 5, seo_payload.as_ptr(), seo_payload.len(),
                buf.as_mut_ptr(), buf.len(), &raw mut out_len,
            )
        },
        "d22 filtered_list_seo",
    )?;
    let seo_json = slice_utf8(&buf, out_len)?;
    assert!(seo_json.contains("\"indexable\":false") && seo_json.contains("noindex,follow"));
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

// ---------------------------------------------------------------------------
// Domain 23: All 8 Opt-In Zero-Cost `crates/effect` Engines + Disabled Region
// ---------------------------------------------------------------------------

#[test]
fn formal_domain_23_effect_engines_conformance() -> Result<(), String> {
    let rt = create_full_runtime()?;
    // Zero-cost opt-in invariant: both engine groups reserve 0 bytes & 0 handles before creation.
    let mut stats_a = MandrillEnginesAStats::default();
    let mut stats_b = MandrillEnginesBStats::default();
    // SAFETY: live runtime and valid stats out-pointers.
    check_ok(unsafe { mandrill_engines_a_stats(rt, &raw mut stats_a) }, "d23 stats_a")?;
    // SAFETY: live runtime and valid stats out-pointers.
    check_ok(unsafe { mandrill_engines_b_stats(rt, &raw mut stats_b) }, "d23 stats_b")?;
    assert_eq!((stats_a.active_handles, stats_a.total_reserved_bytes), (0, 0));
    assert_eq!((stats_b.active_handles, stats_b.total_reserved_bytes), (0, 0));

    // All 8 engines: STM, Persistence KV CAS, PersistedQueue, RateLimiter,
    // Workflow, Cluster ActivationLease, EventLog, RPC, Reactivity.
    r16_stm_roundtrip(rt)?;
    r16_persist_kv_roundtrip(rt)?;
    r16_persisted_queue_roundtrip(rt)?;
    r16_ratelimit_roundtrip(rt)?;
    r16_workflow_and_cluster_roundtrip(rt)?;
    r16_eventlog_roundtrip(rt)?;
    r16_rpc_roundtrip(rt)?;
    r16_reactivity_roundtrip(rt)?;
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)?;

    // Disabled optional partitions reject fail-closed with `SubsystemDisabled`.
    // (Note: `MandrillBudgetConfig` has no separate `engines_a_bytes`/`engines_b_bytes` fields;
    // engine groups are zero-cost opt-in at 0 bytes until handle creation, verified above.)
    let disabled_rt = create_minimal_disabled_runtime()?;
    let mut sid = 0_u64;
    // SAFETY: `html_bytes == 0` must return SubsystemDisabled.
    assert_eq!(
        unsafe { mandrill_html_sink_create(disabled_rt, 128, &raw mut sid) },
        MandrillStatus::SubsystemDisabled.as_i32()
    );
    let mut stats = MandrillCmsMemoryStats::default();
    // SAFETY: `cms_bytes == 0` returns SubsystemDisabled on CMS stats & registration.
    assert_eq!(
        unsafe { mandrill_cms_memory_stats(disabled_rt, &raw mut stats) },
        MandrillStatus::SubsystemDisabled.as_i32()
    );
    let cms_spec = MandrillCmsResourceSpec {
        kind: bs_str("posts"),
        singular_label: bs_str("post"),
        plural_label: bs_str("posts"),
        permission_prefix: bs_str("posts"),
        default_page_size: 10,
        flags: 0,
    };
    // SAFETY: `cms_bytes == 0` must return SubsystemDisabled.
    assert_eq!(
        unsafe { mandrill_cms_register_resource(disabled_rt, &raw const cms_spec) },
        MandrillStatus::SubsystemDisabled.as_i32()
    );
    let cache_cfg = MandrillOutputCacheConfig {
        name: bs_str("disabled-web"),
        vary_headers: bs_str(""),
        response_bytes: 4096,
        key_bytes: 256,
        entries: 4,
        maximum_active: 1,
        retain_ms: 1_000,
        vary_query: 0,
        max_dependencies: 2,
    };
    // SAFETY: `web_bytes == 0` must return SubsystemDisabled when configuring regional OutputCache.
    assert_eq!(
        unsafe { mandrill_web_output_cache_configure(disabled_rt, &raw const cache_cfg) },
        MandrillStatus::SubsystemDisabled.as_i32()
    );
    destroy_expect_zero_leaks(disabled_rt, 3)
}

// ---------------------------------------------------------------------------
// Domain 14 OTLP Exporter over `effect::http::HttpTransport` + Honest Budget Proof
// ---------------------------------------------------------------------------

fn otlp_configure_and_check_invalid(rt: *mut MandrillRuntime) -> Result<(), String> {
    let (svc, filter) = ("mandrill-otlp-test", "info");
    for bad_ep in ["", "ftp://bad.example", "http://", "https:///missing-host", "http://bad host"] {
        // SAFETY: live runtime and valid UTF-8 slices.
        let rc = unsafe {
            mandrill_otel_configure_runtime(
                rt, svc.as_ptr(), svc.len(), filter.as_ptr(), filter.len(),
                bad_ep.as_ptr(), bad_ep.len(), 0, 3, 3_000, 64, 16, 8,
            )
        };
        assert_eq!(rc, MandrillStatus::InvalidConfig.as_i32(), "bad OTLP endpoint {bad_ep:?}");
    }
    let endpoint = "https://collector.mandrill.test:4318/";
    // SAFETY: live runtime and valid UTF-8 slices.
    check_ok(
        unsafe {
            mandrill_otel_configure_runtime(
                rt, svc.as_ptr(), svc.len(), filter.as_ptr(), filter.len(),
                endpoint.as_ptr(), endpoint.len(), 0, 3, 3_000, 64, 16, 8,
            )
        },
        "configure OTLP exporter",
    )
}

fn otlp_inspect_and_settle_200(
    rt: *mut MandrillRuntime,
    ev: &MandrillEvent,
    flags: &mut (bool, bool, bool),
) -> Result<(), String> {
    let mut buf = vec![0_u8; 65_536];
    let mut out_len: usize = 0;
    // SAFETY: live runtime and valid output buffer.
    check_ok(
        unsafe {
            mandrill_effect_http_transport_pending_inspect(
                rt, ev.op_id, buf.as_mut_ptr(), buf.len(), &raw mut out_len,
            )
        },
        "otlp pending_inspect",
    )?;
    let inspected = String::from_utf8_lossy(
        buf.get(..out_len).ok_or_else(|| String::from("inspect slice oob"))?,
    );
    assert!(inspected.contains("POST") && inspected.contains("application/json"));
    assert!(inspected.contains("mandrill-otlp-test"));
    match ev.resource_id {
        0 => {
            assert!(inspected.contains("https://collector.mandrill.test:4318/v1/traces"));
            assert!(inspected.contains("resourceSpans"));
            flags.0 = true;
        }
        1 => {
            assert!(inspected.contains("https://collector.mandrill.test:4318/v1/logs"));
            assert!(inspected.contains("resourceLogs"));
            flags.1 = true;
        }
        2 => {
            assert!(inspected.contains("https://collector.mandrill.test:4318/v1/metrics"));
            assert!(inspected.contains("resourceMetrics"));
            flags.2 = true;
        }
        other => return Err(format!("unexpected OTLP signal code {other}")),
    }
    let reply_hdrs = [header_pair("content-type", "application/json")];
    let reply_body = b"{}";
    // SAFETY: settle pending OTLP batch with HTTP 200 OK.
    check_ok(
        unsafe {
            mandrill_effect_http_transport_settle_pending(
                rt, ev.op_id, 200, reply_hdrs.as_ptr(), reply_hdrs.len(),
                reply_body.as_ptr(), reply_body.len(),
            )
        },
        "otlp settle_pending 200",
    )
}

fn otlp_verify_503_failure(rt: *mut MandrillRuntime) -> Result<(), String> {
    let spec2 = MandrillOtelSpanSpec {
        name: bs_str("otlp.failing"),
        traceparent: bs_str(""),
        span_kind: 0,
        log_level: 2,
    };
    let (mut sh2, mut hi2, mut lo2, mut sid2) = (0_u64, 0_u64, 0_u64, 0_u64);
    // SAFETY: live runtime and valid pointers.
    check_ok(
        unsafe {
            mandrill_otel_span_start(
                rt, &raw const spec2, &raw mut sh2, &raw mut hi2, &raw mut lo2, &raw mut sid2,
            )
        },
        "otlp span2_start",
    )?;
    // SAFETY: live runtime.
    check_ok(unsafe { mandrill_otel_span_end(rt, sh2, 0) }, "otlp span2_end")?;
    // SAFETY: live runtime.
    check_ok(unsafe { mandrill_otel_submit_flush(rt, 14_902) }, "otlp submit_flush 503")?;
    let mut saw_503_flush = false;
    for _ in 0..16 {
        if saw_503_flush {
            break;
        }
        let ev = wait_one_event(rt)?;
        if ev.kind == MandrillEventKind::OtelExportRequest as u32 {
            let reply_body = b"unavailable";
            // SAFETY: settle pending OTLP batch with HTTP 503.
            check_ok(
                unsafe {
                    mandrill_effect_http_transport_settle_pending(
                        rt, ev.op_id, 503, core::ptr::null(), 0,
                        reply_body.as_ptr(), reply_body.len(),
                    )
                },
                "otlp settle_pending 503",
            )?;
        } else if ev.kind == MandrillEventKind::OtelFlushComplete as u32 && ev.op_id == 14_902 {
            assert_eq!(ev.status, MandrillStatus::IoError.as_i32());
            saw_503_flush = true;
        }
    }
    assert!(saw_503_flush, "503 OTLP flush did not complete");
    let mut snap_buf = vec![0_u8; 8192];
    let mut snap_len: usize = 0;
    // SAFETY: live runtime and valid output buffer.
    check_ok(
        unsafe {
            mandrill_otel_export_snapshot(rt, snap_buf.as_mut_ptr(), snap_buf.len(), &raw mut snap_len)
        },
        "otlp export_snapshot after 503",
    )?;
    let snap = slice_utf8(&snap_buf, snap_len)?;
    assert!(snap.contains("\"exported_trace_batches\":1"), "503 must not bump count: {snap}");
    Ok(())
}

#[test]
fn formal_domain_14_otlp_exporter_via_http_transport() -> Result<(), String> {
    let rt = create_full_runtime()?;
    otlp_configure_and_check_invalid(rt)?;

    let spec = MandrillOtelSpanSpec {
        name: bs_str("otlp.checkout"),
        traceparent: bs_str("00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01"),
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
        "otlp span_start",
    )?;
    let (target, msg, metric) = ("otlp_test", "hello_otlp", "otlp.orders");
    // SAFETY: live runtime and valid slices.
    check_ok(
        unsafe {
            mandrill_otel_log_emit(
                rt, 2, target.as_ptr(), target.len(), msg.as_ptr(), msg.len(), thi, tlo,
            )
        },
        "otlp log_emit",
    )?;
    // SAFETY: live runtime and valid metric name.
    check_ok(
        unsafe {
            mandrill_otel_record_metric_labeled(
                rt, metric.as_ptr(), metric.len(), 0, 0, 1, 0.0, core::ptr::null(), 0,
            )
        },
        "otlp record_counter",
    )?;
    // SAFETY: live runtime and span handle.
    check_ok(unsafe { mandrill_otel_span_end(rt, sh, 0) }, "otlp span_end")?;
    // SAFETY: live runtime.
    check_ok(unsafe { mandrill_otel_submit_flush(rt, 14_901) }, "otlp submit_flush")?;

    let mut flags = (false, false, false);
    let mut flush_done = false;
    for _ in 0..32 {
        if flush_done {
            break;
        }
        let ev = wait_one_event(rt)?;
        if ev.kind == MandrillEventKind::OtelExportRequest as u32 {
            otlp_inspect_and_settle_200(rt, &ev, &mut flags)?;
        } else if ev.kind == MandrillEventKind::OtelFlushComplete as u32 && ev.op_id == 14_901 {
            assert_eq!(ev.status, MandrillStatus::Ok.as_i32());
            flush_done = true;
        }
    }
    assert!(flush_done && flags.0 && flags.1 && flags.2, "OTLP signals missing: {flags:?}");

    let mut snap_buf = vec![0_u8; 8192];
    let mut snap_len: usize = 0;
    // SAFETY: live runtime and valid output buffer.
    check_ok(
        unsafe {
            mandrill_otel_export_snapshot(rt, snap_buf.as_mut_ptr(), snap_buf.len(), &raw mut snap_len)
        },
        "otlp export_snapshot",
    )?;
    let snap = slice_utf8(&snap_buf, snap_len)?;
    assert!(
        snap.contains("\"exporter_kind\":\"otlp\"") && snap.contains("\"exported_trace_batches\":1"),
        "unexpected OTLP export snapshot:\n{snap}"
    );
    assert!(
        snap.contains("\"exported_log_batches\":1") && snap.contains("\"exported_metric_batches\":1"),
        "unexpected OTLP export snapshot:\n{snap}"
    );

    otlp_verify_503_failure(rt)?;
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

#[test]
fn honest_regional_budget_enforced_no_system_sidecar() -> Result<(), String> {
    // Provision a runtime with ZERO headroom above `min_*_bytes`: every sub-region carved
    // from `REGION_EVENT_RING` / `REGION_TOKIO` / `REGION_RAYON` MUST fail closed with
    // `MemoryUnderbudget` (proving zero `std::alloc::System` / `GLOBAL` sidecars exist).
    let mut cfg = MandrillBudgetConfig {
        process_bytes: TEST_PROCESS_BYTES,
        event_ring_capacity: 16,
        event_ring_producers: 4,
        event_ring_takers: 2,
        panic_message_bytes: 128,
        event_ring_bytes: 0,
        tokio_workers: 2,
        tokio_task_admission: 8,
        tokio_blocking_admission: 2,
        tokio_timers: 4,
        tokio_bytes: 0,
        rayon_workers: 1,
        rayon_admission: 4,
        rayon_bytes: 0,
        server_bytes: 0,
        html_bytes: 0,
        cms_bytes: 0,
        sql_bytes: 0,
        identity_bytes: 0,
        web_bytes: 0,
        otel_bytes: 0,
        tracing_bytes: 0,
        error_detail_bytes: 256,
        diagnostic_capacity: 4,
    };
    let mut demand = MandrillDemandReport::default();
    // SAFETY: valid stack pointers.
    check_ok(
        unsafe { mandrill_runtime_compute_demand(&raw const cfg, &raw mut demand) },
        "tight compute_demand",
    )?;
    cfg.event_ring_bytes = demand.min_event_ring_bytes;
    cfg.tokio_bytes = demand.min_tokio_bytes;
    cfg.rayon_bytes = demand.min_rayon_bytes;

    let mut rt: *mut MandrillRuntime = core::ptr::null_mut();
    // SAFETY: valid stack pointers.
    check_ok(
        unsafe { mandrill_runtime_create(&raw const cfg, &raw mut rt) },
        "tight runtime create",
    )?;

    let mut scope_id: u64 = 0;
    // SAFETY: 256 KiB regional scope must NOT bypass tight `event_ring_bytes` via `System`.
    assert_eq!(
        unsafe { mandrill_memory_scope_create(rt, 256 * 1024, 0, 64, &raw mut scope_id) },
        MandrillStatus::MemoryUnderbudget.as_i32()
    );

    let mut queue_id: u64 = 0;
    // SAFETY: 64-slot regional PreparedQueue must NOT bypass tight `event_ring_bytes` via `System`.
    assert_eq!(
        unsafe { mandrill_effect_queue_create(rt, 64, 4, 4, &raw mut queue_id) },
        MandrillStatus::MemoryUnderbudget.as_i32()
    );

    let mut clock_id: u64 = 0;
    // SAFETY: PreparedTestClock must NOT bypass tight `tokio_bytes` via `System`.
    assert_eq!(
        unsafe { mandrill_tokio_test_clock_create(rt, 100, 8, 8, &raw mut clock_id) },
        MandrillStatus::MemoryUnderbudget.as_i32()
    );

    let mut prep_out: u64 = 0;
    // SAFETY: PreparedRayon scratch region must NOT bypass tight `rayon_bytes` via `System`.
    assert_eq!(
        unsafe { mandrill_rayon_prepared_run(rt, 7, &raw mut prep_out) },
        MandrillStatus::MemoryUnderbudget.as_i32()
    );

    destroy_expect_zero_leaks(rt, 3)
}

fn verify_quiet_sync_ffi_and_selective_target_filtering(
    rt: *mut MandrillRuntime,
    trace_hi: u64,
    trace_lo: u64,
) -> Result<u64, String> {
    // Under quiet default (trace_enabled=0, warn + app=info), sync FFI leaf calls must emit
    // ZERO debug/event_ring firehose logs and zero spoofed crate logs.
    let quiet = "warn,roast_probe=info";
    // SAFETY: live runtime and valid filter UTF-8 slice; bit 0 = 0 (EventRing trace OFF).
    check_ok(
        unsafe { mandrill_otel_configure_tracing(rt, quiet.as_ptr(), quiet.len(), 0) },
        "configure quiet SRE filter",
    )?;
    let mut pool_id: u64 = 0;
    let url = ":memory:";
    // SAFETY: live runtime and valid pointers.
    check_ok(
        unsafe { mandrill_sql_pool_open(rt, url.as_ptr(), url.len(), 2, 1, &raw mut pool_id) },
        "sql_pool_open",
    )?;
    let mut sink_id: u64 = 0;
    // SAFETY: live runtime and valid pointer.
    check_ok(unsafe { mandrill_html_sink_create(rt, 4096, &raw mut sink_id) }, "html_sink_create")?;
    // SAFETY: live runtime.
    check_ok(unsafe { mandrill_html_sink_release(rt, sink_id) }, "html_sink_release")?;

    // Emit two real OTel correlated logs: one on selected target, one on unselected target.
    let allowed_target = "roast_probe";
    let allowed_msg = "sre_high_signal_event";
    let blocked_target = "unselected_subsystem";
    let blocked_msg = "should_not_appear";
    // SAFETY: live runtime and valid UTF-8 slices.
    check_ok(
        unsafe {
            mandrill_otel_log_emit(
                rt,
                2,
                allowed_target.as_ptr(),
                allowed_target.len(),
                allowed_msg.as_ptr(),
                allowed_msg.len(),
                trace_hi,
                trace_lo,
            )
        },
        "emit allowed target log",
    )?;
    // SAFETY: live runtime and valid UTF-8 slices.
    check_ok(
        unsafe {
            mandrill_otel_log_emit(
                rt,
                1,
                blocked_target.as_ptr(),
                blocked_target.len(),
                blocked_msg.as_ptr(),
                blocked_msg.len(),
                trace_hi,
                trace_lo,
            )
        },
        "emit blocked target log",
    )?;

    let logs1 = read_recent_logs_str(rt)?;
    assert!(
        logs1.contains("sre_high_signal_event") && logs1.contains("112233445566778899aabbccddeeff00"),
        "expected W3C trace-correlated allowed log:\n{logs1}"
    );
    assert!(
        !logs1.contains("should_not_appear")
            && !logs1.contains("ffi_call enter")
            && !logs1.contains("mandrill_runtime::event_ring"),
        "quiet SRE mode must not leak unselected targets or hot-loop sync FFI/ring spam:\n{logs1}"
    );

    // Dynamically enable real per-crate Rust tracing (`effect_sql=debug,effect_server_web=debug`)
    // from outside Rust with EventRing trace OFF (bit 0 = 0): real `crates/effect*` events must fire.
    let per_crate = "off,effect_sql=debug,effect_server_web=debug";
    // SAFETY: live runtime and valid UTF-8 filter slice.
    check_ok(
        unsafe { mandrill_otel_configure_tracing(rt, per_crate.as_ptr(), per_crate.len(), 0) },
        "configure real per-crate Rust filter",
    )?;
    let mut obs_pool_id: u64 = 0;
    // SAFETY: live runtime and valid pointers.
    check_ok(
        unsafe { mandrill_sql_pool_open(rt, url.as_ptr(), url.len(), 2, 1, &raw mut obs_pool_id) },
        "sql_pool_open for real effect_sql::client log",
    )?;
    // SAFETY: close second SQL pool cleanly.
    check_ok(unsafe { mandrill_sql_pool_close(rt, obs_pool_id) }, "sql_pool_close 2")?;
    let bad_origin = "http://bad origin";
    // SAFETY: live runtime; invalid origin triggers real `effect_server_web::security` debug log.
    let _ = unsafe { mandrill_web_check_cors_origin(rt, bad_origin.as_ptr(), bad_origin.len()) };

    let logs_crate = read_recent_logs_str(rt)?;
    assert!(
        logs_crate.contains("effect_sql::client")
            && logs_crate.contains("sql.pool.opened"),
        "expected genuine effect_sql::client tracing event under `{per_crate}`:\n{logs_crate}"
    );
    assert!(
        logs_crate.contains("effect_server_web::security")
            && logs_crate.contains("web.cors.rejected"),
        "expected genuine effect_server_web::security tracing event under `{per_crate}`:\n{logs_crate}"
    );
    Ok(pool_id)
}

fn verify_opt_in_async_inflight_tracking(rt: *mut MandrillRuntime) -> Result<(), String> {
    let f2 = "warn,mandrill_runtime::event_ring=debug";
    // SAFETY: live runtime and valid filter UTF-8 slice; bit 0 = 1 enables opt-in EventRing trace.
    check_ok(
        unsafe { mandrill_otel_configure_tracing(rt, f2.as_ptr(), f2.len(), 1) },
        "configure opt-in event_ring trace",
    )?;
    // SAFETY: live runtime.
    check_ok(unsafe { mandrill_tokio_submit_timer(rt, 7701, 40) }, "submit timer 7701")?;
    let payload = "rayon-trace-check";
    // SAFETY: live runtime.
    check_ok(
        unsafe {
            mandrill_rayon_submit_job(
                rt,
                7702,
                MandrillRayonJobKind::Sha256 as u32,
                payload.as_ptr(),
                payload.len(),
            )
        },
        "submit rayon 7702",
    )?;
    // Snapshot live in-flight async ops while timer 7701 is active.
    let mut snap_buf = [0u8; 4096];
    let mut snap_len: usize = 0;
    // SAFETY: valid output buffer.
    check_ok(
        unsafe {
            mandrill_runtime_inflight_ops(rt, snap_buf.as_mut_ptr(), snap_buf.len(), &raw mut snap_len)
        },
        "inflight snapshot while timer active",
    )?;
    let snap_live = std::str::from_utf8(snap_buf.get(..snap_len).unwrap_or(&[])).unwrap_or("");
    assert!(
        snap_live.contains("7701\ttokio\t"),
        "expected active async timer 7701 in EventRing inflight snapshot:\n{snap_live}"
    );

    let (mut got_timer, mut got_rayon) = (false, false);
    let mut batch = [MandrillEvent::empty(); 8];
    for _ in 0..40 {
        if got_timer && got_rayon {
            break;
        }
        let mut count: usize = 0;
        // SAFETY: valid batch slice.
        let st = unsafe {
            mandrill_runtime_wait_batch(rt, batch.as_mut_ptr(), batch.len(), 100, &raw mut count)
        };
        if st == MandrillStatus::Ok.as_i32() {
            for ev in batch.iter().take(count) {
                if ev.op_id == 7701 {
                    got_timer = true;
                } else if ev.op_id == 7702 {
                    got_rayon = true;
                    if ev.resource_id != 0 {
                        // SAFETY: release pinned SHA-256 payload.
                        check_ok(
                            unsafe { mandrill_event_release_payload(rt, ev.resource_id) },
                            "release rayon payload",
                        )?;
                    }
                }
            }
        }
    }
    assert!(got_timer && got_rayon, "expected timer 7701 and rayon 7702 completions");
    let logs2 = read_recent_logs_str(rt)?;
    assert!(
        logs2.contains("mandrill_runtime::event_ring")
            && logs2.contains("event_ring.inflight.start")
            && logs2.contains("event_ring.inflight.complete")
            && logs2.contains("subsystem=tokio")
            && logs2.contains("subsystem=rayon"),
        "expected opt-in EventRing async inflight traces for tokio and rayon:\n{logs2}"
    );
    Ok(())
}

#[test]
fn cross_ffi_sre_observability_and_async_inflight_tracking() -> Result<(), String> {
    let rt = create_full_runtime()?;
    let span_name = "ffi.sre.probe";
    let tp = "00-112233445566778899aabbccddeeff00-0102030405060708-01";
    let spec = MandrillOtelSpanSpec {
        name: bs_str(span_name),
        traceparent: bs_str(tp),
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
        "span_start for SRE observability test",
    )?;
    let pool_id = verify_quiet_sync_ffi_and_selective_target_filtering(rt, thi, tlo)?;
    verify_opt_in_async_inflight_tracking(rt)?;
    // SAFETY: close SQL pool and span cleanly, verify 0 leaked bytes & 0 unsettled handles.
    check_ok(unsafe { mandrill_sql_pool_close(rt, pool_id) }, "sql_pool_close")?;
    check_ok(unsafe { mandrill_otel_span_end(rt, sh, 0) }, "span_end")?;
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

fn assert_a15_filter_gate_behavior(
    rt: *mut MandrillRuntime,
    filter: &str,
    console_enabled: u32,
    expected_fiber_debug: u32,
    expected_probe_info: u32,
) -> Result<(), String> {
    // SAFETY: live runtime and valid UTF-8 filter slice.
    check_ok(
        unsafe { mandrill_otel_configure_tracing(rt, filter.as_ptr(), filter.len(), console_enabled) },
        "configure a15 filter",
    )?;
    let mut allowed: u32 = 1 - expected_fiber_debug;
    let fib_target = "effect::fiber";
    // SAFETY: live runtime and valid pointers (level 1 = DEBUG).
    check_ok(
        unsafe {
            mandrill_otel_filter_allows(
                rt,
                fib_target.as_ptr(),
                fib_target.len(),
                1,
                &raw mut allowed,
            )
        },
        "filter_allows effect::fiber debug",
    )?;
    assert_eq!(allowed, expected_fiber_debug, "unexpected effect::fiber DEBUG gate for {filter}");

    let app_target = "a15_probe";
    // SAFETY: live runtime and valid pointers (level 2 = INFO).
    check_ok(
        unsafe {
            mandrill_otel_filter_allows(
                rt,
                app_target.as_ptr(),
                app_target.len(),
                2,
                &raw mut allowed,
            )
        },
        "filter_allows a15_probe info",
    )?;
    assert_eq!(allowed, expected_probe_info, "unexpected a15_probe INFO gate for {filter}");
    Ok(())
}

fn assert_a15_nested_spans_and_structured_log(
    rt: *mut MandrillRuntime,
) -> Result<(u64, u64), String> {
    let parent_tp = "00-2233445566778899aabbccddeeff0011-0102030405060708-01";
    let parent_spec = MandrillOtelSpanSpec {
        name: bs_str("a15.parent"),
        traceparent: bs_str(parent_tp),
        span_kind: 0,
        log_level: 2,
    };
    let (mut p_handle, mut p_hi, mut p_lo, mut p_sid) = (0_u64, 0_u64, 0_u64, 0_u64);
    // SAFETY: live runtime and valid pointers.
    check_ok(
        unsafe {
            mandrill_otel_span_start(
                rt,
                &raw const parent_spec,
                &raw mut p_handle,
                &raw mut p_hi,
                &raw mut p_lo,
                &raw mut p_sid,
            )
        },
        "span_start a15.parent",
    )?;

    let mut tp_buf = [0_u8; 64];
    let mut tp_len: usize = 0;
    // SAFETY: live span handle and output buffer.
    check_ok(
        unsafe {
            mandrill_otel_span_traceparent(rt, p_handle, tp_buf.as_mut_ptr(), tp_buf.len(), &raw mut tp_len)
        },
        "parent traceparent",
    )?;
    let resolved_tp = slice_utf8(&tp_buf, tp_len)?;

    let child_spec = MandrillOtelSpanSpec {
        name: bs_str("a15.child"),
        traceparent: bs_str(&resolved_tp),
        span_kind: 0,
        log_level: 2,
    };
    let (mut c_handle, mut c_hi, mut c_lo, mut c_sid) = (0_u64, 0_u64, 0_u64, 0_u64);
    // SAFETY: live runtime and valid child span spec with explicit parent_span_id.
    check_ok(
        unsafe {
            mandrill_otel_span_start_child(
                rt,
                &raw const child_spec,
                p_sid,
                &raw mut c_handle,
                &raw mut c_hi,
                &raw mut c_lo,
                &raw mut c_sid,
            )
        },
        "span_start_child a15.child",
    )?;
    assert_eq!((c_hi, c_lo), (p_hi, p_lo), "child span must inherit trace ID");
    assert_ne!(c_sid, p_sid, "child span must allocate distinct span ID");

    let app_target = "a15_probe";
    let ev_name = "a15.structured_event";
    let ev_msg = "op=verify_correlation ok=true";
    // SAFETY: live runtime and valid UTF-8 slices.
    check_ok(
        unsafe {
            mandrill_otel_log_structured(
                rt,
                2,
                app_target.as_ptr(),
                app_target.len(),
                ev_name.as_ptr(),
                ev_name.len(),
                ev_msg.as_ptr(),
                ev_msg.len(),
                c_hi,
                c_lo,
                c_sid,
                p_sid,
            )
        },
        "mandrill_otel_log_structured",
    )?;
    let logs = read_recent_logs_str(rt)?;
    assert!(
        logs.contains("a15.structured_event") && logs.contains("op=verify_correlation ok=true"),
        "expected structured event log in recent logs:\n{logs}"
    );
    Ok((c_handle, p_handle))
}

fn assert_a15_inflight_tsv_and_snapshot_json(rt: *mut MandrillRuntime) -> Result<(), String> {
    // SAFETY: submit timer to inspect 3-leg InFlightOp TSV columns 7..13 and export_snapshot JSON.
    check_ok(unsafe { mandrill_tokio_submit_timer(rt, 8801, 60) }, "submit timer 8801")?;
    let mut tsv_buf = [0_u8; 8192];
    let mut tsv_len: usize = 0;
    // SAFETY: valid output buffer.
    check_ok(
        unsafe {
            mandrill_runtime_inflight_ops(rt, tsv_buf.as_mut_ptr(), tsv_buf.len(), &raw mut tsv_len)
        },
        "inflight TSV snapshot",
    )?;
    let tsv = slice_utf8(&tsv_buf, tsv_len)?;
    let timer_row = tsv
        .lines()
        .find(|line| line.starts_with("8801\ttokio\t"))
        .ok_or_else(|| format!("missing timer 8801 row in TSV:\n{tsv}"))?;
    let cols: Vec<&str> = timer_row.split('\t').collect();
    assert_eq!(cols.len(), 14, "expected 14 TSV columns (0..13), got {cols:?}");
    assert_eq!(cols.get(12).copied(), Some("0"), "cancel_flag must start at 0");
    assert!(
        cols.get(13).is_some_and(|k| !k.is_empty()),
        "op_kind column 13 must be non-empty"
    );

    let mut snap_buf = [0_u8; 8192];
    let mut snap_len: usize = 0;
    // SAFETY: valid output buffer.
    check_ok(
        unsafe {
            mandrill_otel_export_snapshot(rt, snap_buf.as_mut_ptr(), snap_buf.len(), &raw mut snap_len)
        },
        "mandrill_otel_export_snapshot with inflight",
    )?;
    let snap = slice_utf8(&snap_buf, snap_len)?;
    assert!(
        snap.contains("\"inflight\"")
            && snap.contains("\"ring_depth\"")
            && snap.contains("\"in_flight\"")
            && snap.contains("\"ops\""),
        "expected inflight JSON fields in export_snapshot:\n{snap}"
    );

    let mut batch = [MandrillEvent::empty(); 8];
    let mut got_timer = false;
    for _ in 0..40 {
        if got_timer {
            break;
        }
        let mut count: usize = 0;
        // SAFETY: valid batch slice.
        let st = unsafe {
            mandrill_runtime_wait_batch(rt, batch.as_mut_ptr(), batch.len(), 100, &raw mut count)
        };
        if st == MandrillStatus::Ok.as_i32() {
            got_timer = batch.iter().take(count).any(|ev| ev.op_id == 8801);
        }
    }
    assert!(got_timer, "expected timer 8801 completion before shutdown");
    Ok(())
}

fn assert_a15_recent_spans_and_cleanup(
    rt: *mut MandrillRuntime,
    c_handle: u64,
    p_handle: u64,
) -> Result<(), String> {
    // SAFETY: end child before parent and read recent span waterfall.
    check_ok(unsafe { mandrill_otel_span_end(rt, c_handle, 0) }, "span_end child")?;
    check_ok(unsafe { mandrill_otel_span_end(rt, p_handle, 0) }, "span_end parent")?;

    let mut span_buf = [0_u8; 8192];
    let mut span_len: usize = 0;
    // SAFETY: valid output buffer.
    check_ok(
        unsafe {
            mandrill_otel_read_recent_spans(rt, span_buf.as_mut_ptr(), span_buf.len(), &raw mut span_len)
        },
        "mandrill_otel_read_recent_spans",
    )?;
    let spans = slice_utf8(&span_buf, span_len)?;
    assert!(
        spans.contains("a15.child") && spans.contains("a15.parent"),
        "expected child and parent spans in read_recent_spans:\n{spans}"
    );
    Ok(())
}

#[test]
fn observability_a15_structured_logs_spans_inflight_and_filter() -> Result<(), String> {
    let rt = create_full_runtime()?;
    assert_a15_filter_gate_behavior(rt, "warn,a15_probe=info,effect_otel=info", 0, 0, 1)?;
    let (c_handle, p_handle) = assert_a15_nested_spans_and_structured_log(rt)?;
    assert_a15_inflight_tsv_and_snapshot_json(rt)?;
    assert_a15_recent_spans_and_cleanup(rt, c_handle, p_handle)?;
    assert_a15_filter_gate_behavior(
        rt,
        "warn,effect::fiber=debug,a15_probe=info,effect_otel=info",
        1,
        1,
        1,
    )?;
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}

fn read_inflight_tsv_str(rt: *mut MandrillRuntime) -> Result<String, String> {
    let mut tsv_buf = [0_u8; 8192];
    let mut tsv_len: usize = 0;
    // SAFETY: valid output buffer.
    check_ok(
        unsafe {
            mandrill_runtime_inflight_ops(rt, tsv_buf.as_mut_ptr(), tsv_buf.len(), &raw mut tsv_len)
        },
        "mandrill_runtime_inflight_ops",
    )?;
    slice_utf8(&tsv_buf, tsv_len)
}

fn start_child_span_for(
    rt: *mut MandrillRuntime,
    name: &str,
    parent_handle: u64,
    parent_sid: u64,
) -> Result<(u64, u64, u64, u64), String> {
    let mut tp_buf = [0_u8; 64];
    let mut tp_len: usize = 0;
    // SAFETY: valid live span handle and buffer.
    check_ok(
        unsafe {
            mandrill_otel_span_traceparent(
                rt,
                parent_handle,
                tp_buf.as_mut_ptr(),
                tp_buf.len(),
                &raw mut tp_len,
            )
        },
        "span_traceparent",
    )?;
    let tp = slice_utf8(&tp_buf, tp_len)?;
    let spec = MandrillOtelSpanSpec {
        name: bs_str(name),
        traceparent: bs_str(&tp),
        span_kind: 0,
        log_level: 2,
    };
    let (mut h, mut hi, mut lo, mut sid) = (0_u64, 0_u64, 0_u64, 0_u64);
    // SAFETY: live runtime and valid child span spec.
    check_ok(
        unsafe {
            mandrill_otel_span_start_child(
                rt,
                &raw const spec,
                parent_sid,
                &raw mut h,
                &raw mut hi,
                &raw mut lo,
                &raw mut sid,
            )
        },
        "span_start_child",
    )?;
    Ok((h, hi, lo, sid))
}

fn submit_timer_and_read_parent(
    rt: *mut MandrillRuntime,
    op_id: u64,
) -> Result<(String, String, String), String> {
    // SAFETY: valid runtime handle and timer op_id.
    check_ok(unsafe { mandrill_tokio_submit_timer(rt, op_id, 60) }, "submit timer")?;
    let tsv = read_inflight_tsv_str(rt)?;
    let prefix = format!("{op_id}\ttokio\t");
    let row = tsv
        .lines()
        .find(|line| line.starts_with(&prefix))
        .ok_or_else(|| format!("missing timer {op_id} in TSV:\n{tsv}"))?;
    let cols: Vec<&str> = row.split('\t').collect();
    assert_eq!(cols.len(), 14, "expected 14 TSV columns, got {cols:?}");
    let col = |idx: usize| {
        cols.get(idx)
            .copied()
            .ok_or_else(|| format!("missing TSV column {idx} in {row}"))
            .map(str::to_owned)
    };
    let out = (col(5)?, col(6)?, col(7)?);
    let mut batch = [MandrillEvent::empty(); 8];
    for _ in 0..40 {
        let mut count: usize = 0;
        // SAFETY: valid batch buffer.
        let st = unsafe {
            mandrill_runtime_wait_batch(rt, batch.as_mut_ptr(), batch.len(), 100, &raw mut count)
        };
        if st == MandrillStatus::Ok.as_i32()
            && batch.iter().take(count).any(|ev| ev.op_id == op_id)
        {
            return Ok(out);
        }
    }
    Err(format!("timer {op_id} did not complete in time"))
}

fn assert_lifo_span_restore(rt: *mut MandrillRuntime, root_spec: &MandrillOtelSpanSpec) -> Result<(), String> {
    let (mut root_handle, mut root_hi, mut root_lo, mut root_span_id) = (0_u64, 0_u64, 0_u64, 0_u64);
    // SAFETY: live runtime and valid root span spec.
    check_ok(
        unsafe {
            mandrill_otel_span_start(
                rt,
                core::ptr::from_ref(root_spec),
                &raw mut root_handle,
                &raw mut root_hi,
                &raw mut root_lo,
                &raw mut root_span_id,
            )
        },
        "span_start root2",
    )?;
    let (mid_handle, _, _, mid_span_id) = start_child_span_for(rt, "zombie.mid", root_handle, root_span_id)?;
    let (leaf_handle, _, _, _) = start_child_span_for(rt, "zombie.leaf", mid_handle, mid_span_id)?;
    // SAFETY: LIFO close leaf -> check mid(parent=root) -> close mid -> check root(parent=0) -> close root.
    check_ok(unsafe { mandrill_otel_span_end(rt, leaf_handle, 0) }, "span_end leaf")?;
    let (_, after_leaf_span, after_leaf_parent) = submit_timer_and_read_parent(rt, 9903)?;
    assert_eq!(after_leaf_span, format!("{mid_span_id:016x}"));
    assert_eq!(after_leaf_parent, format!("{root_span_id:016x}"));
    check_ok(unsafe { mandrill_otel_span_end(rt, mid_handle, 0) }, "span_end mid")?;
    let (_, after_mid_span, after_mid_parent) = submit_timer_and_read_parent(rt, 9904)?;
    assert_eq!(after_mid_span, format!("{root_span_id:016x}"));
    assert_eq!(after_mid_parent, "0000000000000000");
    check_ok(unsafe { mandrill_otel_span_end(rt, root_handle, 0) }, "span_end root2")?;
    let (after_root_trace, _, after_root_parent) = submit_timer_and_read_parent(rt, 9905)?;
    assert_eq!(after_root_trace, "00000000000000000000000000000000");
    assert_eq!(after_root_parent, "0000000000000000");
    Ok(())
}

#[test]
fn observability_call_trace_no_zombie_parent_and_actor_running() -> Result<(), String> {
    let rt = create_full_runtime()?;
    assert_a15_filter_gate_behavior(rt, "warn,a15_probe=info,effect_otel=info", 0, 0, 1)?;

    // 1. Long-lived background actor (`cache_actor` via `begin_actor`) must immediately report `running`.
    // SAFETY: valid live runtime and bounded cache configuration.
    check_ok(unsafe { mandrill_effect_cache_configure_ex(rt, 2, 24, 60_000, 4) }, "cache cfg_ex")?;
    let actor_tsv = read_inflight_tsv_str(rt)?;
    let actor_row = actor_tsv
        .lines()
        .find(|line| line.contains("\tcache\t"))
        .ok_or_else(|| format!("missing cache actor row:\n{actor_tsv}"))?;
    let actor_cols: Vec<&str> = actor_row.split('\t').collect();
    assert_eq!(actor_cols.get(8).copied(), Some("running"), "actor row: {actor_row}");
    assert_eq!(actor_cols.get(13).copied(), Some("actor"), "actor op_kind: {actor_row}");

    // 2. Out-of-order 3-level close (outer -> middle -> inner; end outer, inner, middle), then fresh root.
    let spec_outer = MandrillOtelSpanSpec {
        name: bs_str("zombie.outer"),
        traceparent: bs_str(""),
        span_kind: 1,
        log_level: 2,
    };
    let (mut outer_h, mut outer_hi, mut outer_lo, mut outer_sid) = (0_u64, 0_u64, 0_u64, 0_u64);
    // SAFETY: live runtime and valid root span spec.
    check_ok(
        unsafe {
            mandrill_otel_span_start(
                rt,
                &raw const spec_outer,
                &raw mut outer_h,
                &raw mut outer_hi,
                &raw mut outer_lo,
                &raw mut outer_sid,
            )
        },
        "span_start zombie.outer",
    )?;
    let (mid_h, _, _, mid_sid) = start_child_span_for(rt, "zombie.middle", outer_h, outer_sid)?;
    let (inner_h, _, _, _) = start_child_span_for(rt, "zombie.inner", mid_h, mid_sid)?;
    // SAFETY: end outer out-of-order while inner is active, then end inner, then middle.
    check_ok(unsafe { mandrill_otel_span_end(rt, outer_h, 0) }, "span_end outer out of order")?;
    check_ok(unsafe { mandrill_otel_span_end(rt, inner_h, 0) }, "span_end inner")?;
    let (_, _, parent_after_inner) = submit_timer_and_read_parent(rt, 9901)?;
    assert_eq!(parent_after_inner, "0000000000000000", "closed outer must not resurrect as parent of middle");
    check_ok(unsafe { mandrill_otel_span_end(rt, mid_h, 0) }, "span_end middle")?;

    let spec_fresh = MandrillOtelSpanSpec {
        name: bs_str("zombie.fresh"),
        traceparent: bs_str(""),
        span_kind: 1,
        log_level: 2,
    };
    let (mut fresh_h, mut fresh_hi, mut fresh_lo, mut fresh_sid) = (0_u64, 0_u64, 0_u64, 0_u64);
    // SAFETY: live runtime and valid fresh root span spec.
    check_ok(
        unsafe {
            mandrill_otel_span_start(
                rt,
                &raw const spec_fresh,
                &raw mut fresh_h,
                &raw mut fresh_hi,
                &raw mut fresh_lo,
                &raw mut fresh_sid,
            )
        },
        "span_start zombie.fresh",
    )?;
    let (fresh_trace, fresh_span_hex, fresh_parent) = submit_timer_and_read_parent(rt, 9902)?;
    assert_eq!(fresh_trace, format!("{fresh_hi:016x}{fresh_lo:016x}"));
    assert_eq!(fresh_span_hex, format!("{fresh_sid:016x}"));
    assert_eq!(fresh_parent, "0000000000000000", "fresh root must not inherit stale parent");
    // SAFETY: end fresh root.
    check_ok(unsafe { mandrill_otel_span_end(rt, fresh_h, 0) }, "span_end fresh")?;

    assert_lifo_span_restore(rt, &spec_outer)?;
    destroy_expect_zero_leaks(rt, ALL_ENABLED_PARTITIONS)
}
