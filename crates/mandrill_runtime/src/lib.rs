//! Thin C-ABI root for `libmandrill_runtime` standing strictly on `crates/effect*`.

#![forbid(
    clippy::panic,
    clippy::disallowed_types,
    clippy::disallowed_methods,
    clippy::disallowed_macros,
    clippy::too_many_lines,
    clippy::cognitive_complexity,
    clippy::allow_attributes,
    clippy::allow_attributes_without_reason,
)]

pub mod abi;
mod c_api_cms;
mod c_api_core;
mod c_api_effect_concurrency;
mod c_api_engines_a;
mod c_api_engines_b;
mod c_api_html;
mod c_api_http;
mod c_api_identity;
mod c_api_memory;
mod c_api_otel;
mod c_api_sql;
mod c_api_web;
mod cms;
pub mod cms_abi;
mod effect_concurrency;
mod effect_ops;
mod effect_transport;
mod engines_a;
pub mod engines_a_abi;
mod engines_b;
pub mod engines_b_abi;
mod event_ring;
mod ffi;
mod html;
pub mod html_abi;
mod http;
mod http_helpers;
mod identity;
mod identity_config;
mod identity_keyring;
mod identity_workflows;
pub mod memory;
mod memory_pools;
mod otel;
mod rayon_ops;
mod runtime;
mod sql;
mod sql_config;
mod sql_cursor;
mod sql_migrate;
mod sql_telemetry;
mod tokio_ops;
mod web;
mod web_i18n;
mod web_subsystems;

pub use c_api_cms::*;
pub use c_api_core::*;
pub use c_api_effect_concurrency::*;
pub use c_api_engines_a::*;
pub use c_api_engines_b::*;
pub use c_api_html::*;
pub use c_api_http::*;
pub use c_api_identity::*;
pub use c_api_memory::*;
pub use c_api_otel::*;
pub use c_api_sql::*;
pub use c_api_web::*;

pub use abi::{
    MANDRILL_ABI_VERSION, MANDRILL_EVENT_FLAG_SQL_CURSOR, MANDRILL_REGION_CMS,
    MANDRILL_REGION_EVENT_RING, MANDRILL_REGION_HTML, MANDRILL_REGION_IDENTITY,
    MANDRILL_REGION_OTEL, MANDRILL_REGION_PROCESS, MANDRILL_REGION_RAYON, MANDRILL_REGION_SERVER,
    MANDRILL_REGION_SQL, MANDRILL_REGION_TOKIO, MANDRILL_REGION_TRACING, MANDRILL_REGION_WEB,
    MANDRILL_SQL_EXP_ATTACH, MANDRILL_SQL_EXP_CUSTOM_TYPES, MANDRILL_SQL_EXP_GENERATED_COLUMNS,
    MANDRILL_SQL_EXP_INDEX_METHOD, MANDRILL_SQL_EXP_MATERIALIZED_VIEWS,
    MANDRILL_SQL_EXP_MULTIPROCESS_WAL, MANDRILL_SQL_EXP_MVCC_PASSIVE_CHECKPOINT,
    MANDRILL_SQL_EXP_VACUUM, MANDRILL_SQL_EXP_VALID_MASK, MANDRILL_SQL_EXP_WITHOUT_ROWID,
    MANDRILL_SQL_FLAG_CREATE_IF_MISSING, MANDRILL_SQL_FLAG_FOREIGN_KEYS,
    MANDRILL_SQL_FLAG_IMMUTABLE, MANDRILL_SQL_FLAG_LOG_SLOW_STATEMENTS,
    MANDRILL_SQL_FLAG_LOG_STATEMENTS, MANDRILL_SQL_FLAG_MVCC, MANDRILL_SQL_FLAG_READ_ONLY,
    MANDRILL_SQL_FLAG_SHARED_CACHE, MANDRILL_SQL_FLAG_TEST_BEFORE_ACQUIRE,
    MANDRILL_SQL_FLAGS_VALID_MASK, MANDRILL_SQL_SYNC_FLAG_BOOTSTRAP_IF_EMPTY,
    MANDRILL_SQL_SYNC_FLAG_LOGICAL_MVCC_PULL, MANDRILL_SQL_SYNC_FLAG_PAGE_STREAM_PULL,
    MANDRILL_SQL_SYNC_FLAGS_VALID_MASK, MandrillAbiInfo, MandrillAdmissionClass,
    MandrillAvailabilityConfig, MandrillAvailabilityProbeSpec, MandrillBorrowedSlice,
    MandrillBudgetConfig, MandrillCmsCapabilityKind, MandrillCmsFormFieldSpec,
    MandrillCmsResourceSpec, MandrillCookieSameSite, MandrillDatastarMode, MandrillDemandReport,
    MandrillDiagnosticOverflow, MandrillDiagnosticsSnapshot, MandrillErrorDetail, MandrillEvent,
    MandrillEventKind, MandrillForwardedHeaderKind, MandrillHeaderPair, MandrillHttpClientRequest,
    MandrillHttpRequestHead, MandrillHttpResponseHead, MandrillI18nLimitsConfig,
    MandrillIdentityAuthCtx, MandrillIdentityConfig, MandrillIdentityConfigV2,
    MandrillIdentityGrantKind, MandrillIdentityKeyringStatus, MandrillIdentityUiPage,
    MandrillMaintenanceMode, MandrillMemoryPolicy, MandrillMemoryReportFull, MandrillMemoryStats,
    MandrillMissingMessagePolicy, MandrillMultipartPolicy, MandrillOtelSpanSpec,
    MandrillOutputCacheConfig, MandrillOutputCacheStats, MandrillPanicOverflow,
    MandrillPipelinePhase, MandrillPipelineStageSpec, MandrillProbeRole,
    MandrillProgramAllocatorUsage, MandrillPrometheusHostConfig, MandrillRayonJobKind,
    MandrillRegionUsage, MandrillRouteSpec, MandrillRunFramesUsage, MandrillRuntime,
    MandrillRuntimePolicyConfig, MandrillServerConfig, MandrillShutdownReport,
    MandrillSignalState, MandrillSlotPoolUsage, MandrillSqlCell, MandrillSqlCursorOpenSpec,
    MandrillSqlDirtyMigrationInfo, MandrillSqlMigrateRequest, MandrillSqlMigrationDirection,
    MandrillSqlMigrationSpec, MandrillSqlMigrationSpecV2, MandrillSqlObservationSnapshot,
    MandrillSqlOperationKind, MandrillSqlParam, MandrillSqlParamKind, MandrillSqlPoolOpenConfig,
    MandrillSqlTxMode, MandrillSqlVerificationQuerySpec, MandrillSqlVerificationReport,
    MandrillSqlVerifyCatalogRequest, MandrillSsePolicy, MandrillStatus, MandrillSubsystem,
    MandrillWebPolicyConfig, MandrillWebSecurityConfig, MandrillWsOptions,
};
pub use cms_abi::{
    MANDRILL_CMS_ROUTE_MODE_DEFAULT, MandrillCmsAccessAction, MandrillCmsAccessCheckRequest,
    MandrillCmsAccessDecision, MandrillCmsAccessDecisionKind, MandrillCmsDashboardFilterRequest,
    MandrillCmsMediaPickerQuery, MandrillCmsMediaUploadSpec, MandrillCmsMemoryStats,
    MandrillCmsPlatformConfig, MandrillCmsRouteMode, MandrillCmsRouteResolveRequest,
};
pub use html_abi::{
    MANDRILL_HTML_DEFAULT_CHUNK_BYTES, MANDRILL_HTML_SLOT_FLAG_ERR_FALLBACK,
    MANDRILL_HTML_SLOT_FLAG_NONE, MANDRILL_HTML_SLOT_FLAG_TIMEOUT_FALLBACK,
    MANDRILL_HTML_UI_SDK_COMPONENT_COUNT, MandrillDatastarPatchOptions, MandrillHtmlRuntimeConfig,
    MandrillHtmlRuntimeStats, MandrillHtmlSlotFaultKind, MandrillHtmlSuspenseConfig,
    MandrillHtmlSuspenseSlotV2, MandrillShadowRootMode,
};
pub use engines_a_abi::{
    MandrillEnginesAStats, MandrillPersistKvConfig, MandrillQueueSettleAction,
    MandrillRateLimitSignal, MandrillStmConfig, MandrillStmReadEntry, MandrillStmWriteEntry,
    MandrillWorkflowRunStatus,
};
pub use engines_b_abi::{
    MANDRILL_RPC_META_BUF_LEN, MandrillEnginesBSlice, MandrillEnginesBStats,
    MandrillEventLogAppendSpec, MandrillHydrationPolicy, MandrillRpcEnvelopeKind,
    MandrillRpcEnvelopeMeta, MandrillScheduleDecision, MandrillServiceJobMode,
};

use effect_server_web::diagnostics::{Measurement, OperationTracker, snapshot_process};
use ffi::{
    read_slice_utf8, run_ffi, run_ffi_rt, write_out_scalar, write_out_str,
};
use memory::{RuntimePolicy, compute_foundation_demand, compute_foundation_demand_with_policy};
use native_interop::catch_ffi;
use runtime::MandrillRuntimeInner;

/// Populate `*out_info` with exact ABI version and `size_of`/`align_of` of every core struct.
///
/// # Safety
/// `out_info` must be non-null and writable for one [`MandrillAbiInfo`].
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_runtime_abi_info(out_info: *mut MandrillAbiInfo) -> i32 {
    run_ffi(|| {
        // SAFETY: forwarded from caller.
        unsafe { write_out_scalar(out_info, MandrillAbiInfo::current()) }
    })
}

/// Compute exact minimum foundation byte budgets using `effect_server::partition_demand`.
///
/// # Safety
/// `config` must be readable and `out_demand` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_runtime_compute_demand(
    config: *const MandrillBudgetConfig,
    out_demand: *mut MandrillDemandReport,
) -> i32 {
    run_ffi(|| {
        if config.is_null() || out_demand.is_null() {
            return Err(MandrillStatus::InvalidArg);
        }
        // SAFETY: non-null readable pointer guaranteed by caller.
        let cfg = unsafe { &*config };
        let demand = compute_foundation_demand(cfg).map_err(|(st, _)| st)?;
        // SAFETY: `out_demand` checked non-null and writable.
        unsafe { write_out_scalar(out_demand, demand) }
    })
}

/// Parse optional `*const MandrillRuntimePolicyConfig` into validated [`RuntimePolicy`].
///
/// # Safety
/// When non-null, `policy` and its `rayon_thread_name_prefix` slice must be readable.
unsafe fn parse_optional_policy(
    policy: *const MandrillRuntimePolicyConfig,
) -> Result<RuntimePolicy, MandrillStatus> {
    if policy.is_null() {
        return Ok(RuntimePolicy::default());
    }
    // SAFETY: caller guarantees `policy` is readable when non-null.
    let raw = unsafe { &*policy };
    // SAFETY: caller guarantees `rayon_thread_name_prefix` slice is valid for reads.
    let prefix = unsafe { read_slice_utf8(raw.rayon_thread_name_prefix) }?;
    RuntimePolicy::from_abi(raw, prefix).map_err(|(st, _)| st)
}

/// Compute exact minimum foundation byte budgets honoring optional [`MandrillRuntimePolicyConfig`].
///
/// # Safety
/// `config` must be readable, `policy` may be null or readable, and `out_demand` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_runtime_compute_demand_with_policy(
    config: *const MandrillBudgetConfig,
    policy: *const MandrillRuntimePolicyConfig,
    out_demand: *mut MandrillDemandReport,
) -> i32 {
    run_ffi(|| {
        if config.is_null() || out_demand.is_null() {
            return Err(MandrillStatus::InvalidArg);
        }
        // SAFETY: non-null readable pointer guaranteed by caller.
        let cfg = unsafe { &*config };
        // SAFETY: forwarded from caller.
        let parsed = unsafe { parse_optional_policy(policy)? };
        let demand = compute_foundation_demand_with_policy(cfg, &parsed).map_err(|(st, _)| st)?;
        // SAFETY: `out_demand` checked non-null and writable.
        unsafe { write_out_scalar(out_demand, demand) }
    })
}

/// Create a budgeted `MandrillRuntime` over `PreparedMemory`, `TokioTasks`, `RayonCpu`, and `EventRing`.
///
/// # Safety
/// `config` must be readable and `out_runtime` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_runtime_create(
    config: *const MandrillBudgetConfig,
    out_runtime: *mut *mut MandrillRuntime,
) -> i32 {
    run_ffi(|| {
        if config.is_null() || out_runtime.is_null() {
            return Err(MandrillStatus::InvalidArg);
        }
        // SAFETY: `out_runtime` initialized to null before fallible setup.
        unsafe { out_runtime.write(core::ptr::null_mut()) };
        // SAFETY: `config` checked non-null and readable.
        let cfg = unsafe { &*config };
        let raw = Box::into_raw(MandrillRuntimeInner::create(cfg).map_err(|(st, _)| st)?)
            .cast::<MandrillRuntime>();
        // SAFETY: `out_runtime` checked non-null and writable.
        unsafe { out_runtime.write(raw) };
        Ok(())
    })
}

/// Create a budgeted `MandrillRuntime` honoring an optional [`MandrillRuntimePolicyConfig`].
///
/// # Safety
/// `config` must be readable, `policy` may be null or readable, and `out_runtime` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_runtime_create_with_policy(
    config: *const MandrillBudgetConfig,
    policy: *const MandrillRuntimePolicyConfig,
    out_runtime: *mut *mut MandrillRuntime,
) -> i32 {
    run_ffi(|| {
        if config.is_null() || out_runtime.is_null() {
            return Err(MandrillStatus::InvalidArg);
        }
        // SAFETY: `out_runtime` initialized to null before fallible setup.
        unsafe { out_runtime.write(core::ptr::null_mut()) };
        // SAFETY: `config` checked non-null and readable.
        let cfg = unsafe { &*config };
        // SAFETY: forwarded from caller.
        let parsed = unsafe { parse_optional_policy(policy)? };
        let raw = Box::into_raw(
            MandrillRuntimeInner::create_with_policy(cfg, parsed).map_err(|(st, _)| st)?,
        )
        .cast::<MandrillRuntime>();
        // SAFETY: `out_runtime` checked non-null and writable.
        unsafe { out_runtime.write(raw) };
        Ok(())
    })
}

/// Cooperatively cancel an active asynchronous operation identified by `op_id`.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_op_cancel(
    runtime: *mut MandrillRuntime,
    op_id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            rt.env.cancel_op(op_id)
        })
    }
}

/// Pull a batch of completion events from the regional `PreparedQueue` event ring.
///
/// # Safety
/// `runtime` must be live; `out_events` must hold `max_events` writable slots; `out_count` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_runtime_wait_batch(
    runtime: *mut MandrillRuntime,
    out_events: *mut MandrillEvent,
    max_events: usize,
    timeout_ms: u32,
    out_count: *mut usize,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            if out_count.is_null() || (max_events > 0 && out_events.is_null()) {
                return Err((MandrillStatus::InvalidArg, "null output buffer in wait_batch"));
            }
            // SAFETY: `out_count` checked non-null.
            out_count.write(0);
            if max_events == 0 {
                return Ok(());
            }
            // SAFETY: caller guarantees `out_events` is writable for `max_events` elements.
            let slice = core::slice::from_raw_parts_mut(out_events, max_events);
            let count = rt.wait_batch(slice, timeout_ms)?;
            // SAFETY: `out_count` checked non-null.
            out_count.write(count);
            Ok(())
        })
    }
}

/// Submit an asynchronous `PingComplete` Effect through `MandrillRuntimeEnv` and `EventRing`.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_runtime_submit_ping(
    runtime: *mut MandrillRuntime,
    op_id: u64,
    aux_id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe { run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| rt.submit_ping(op_id, aux_id)) }
}

/// Request cooperative cancellation and emit `LifespanShutdown` on the event ring.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_runtime_request_shutdown(runtime: *mut MandrillRuntime) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe { run_ffi_rt(runtime, MandrillSubsystem::Runtime, MandrillRuntimeInner::request_shutdown) }
}

/// Snapshot regional memory, `ProgramAllocator`, and AWS-LC allocation statistics.
///
/// # Safety
/// `runtime` must be live and `out_stats` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_runtime_memory_report(
    runtime: *mut MandrillRuntime,
    out_stats: *mut MandrillMemoryStats,
) -> i32 {
    // SAFETY: `runtime` and `out_stats` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Memory, |rt| {
            write_out_scalar(out_stats, rt.memory_stats())
                .map_err(|st| (st, "null out_stats pointer"))
        })
    }
}

/// Read the latest recorded diagnostic error detail from `REGION_EVENT_RING`.
///
/// # Safety
/// `runtime` must be live and `out_detail` writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_runtime_last_error(
    runtime: *mut MandrillRuntime,
    out_detail: *mut MandrillErrorDetail,
) -> i32 {
    // SAFETY: `runtime` and `out_detail` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Runtime, |rt| {
            write_out_scalar(out_detail, rt.last_error_detail())
                .map_err(|st| (st, "null out_detail pointer"))
        })
    }
}

/// Drain providers, destroy `runtime`, and populate `*out_report` with leak-audit counters.
///
/// # Safety
/// `runtime` transfers unique ownership from `mandrill_runtime_create`; `out_report` may be null or writable.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_runtime_destroy(
    runtime: *mut MandrillRuntime,
    out_report: *mut MandrillShutdownReport,
) -> i32 {
    catch_ffi(|| {
        if runtime.is_null() {
            return Ok(MandrillStatus::InvalidArg.as_i32());
        }
        // SAFETY: unique ownership transferred back to Rust by caller.
        let report = unsafe { Box::from_raw(runtime.cast::<MandrillRuntimeInner>()) }.destroy();
        if !out_report.is_null() {
            // SAFETY: non-null writable pointer guaranteed by caller.
            unsafe { out_report.write(report) };
        }
        Ok(report.status)
    })
    .unwrap_or_else(|| MandrillStatus::InternalDefect.as_i32())
}

/// Release a pinned event payload buffer owned by `REGION_EVENT_RING`.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_event_release_payload(
    runtime: *mut MandrillRuntime,
    resource_id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Memory, |rt| {
            rt.env
                .payloads
                .release(resource_id)
                .map_err(|st| (st, "event payload handle not found"))
        })
    }
}

/// Observe real OS process telemetry (PID, peak RSS bytes, cumulative CPU microseconds)
/// strictly via `effect_server_web::diagnostics::snapshot_process`.
///
/// # Safety
/// `out_pid`, `out_rss_bytes`, and `out_cpu_us` must be non-null writable pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_runtime_process_stats(
    out_pid: *mut u32,
    out_rss_bytes: *mut u64,
    out_cpu_us: *mut u64,
) -> i32 {
    run_ffi(|| {
        let tracker = OperationTracker::new();
        let snap = snapshot_process(&tracker).map_err(|_| MandrillStatus::IoError)?;
        let rss = match snap.peak_resident_bytes {
            Measurement::Available(v) => v,
            Measurement::Unavailable(_) => 0,
        };
        let cpu_us = match snap.cpu {
            Measurement::Available(d) => u64::try_from(d.as_micros()).unwrap_or(u64::MAX),
            Measurement::Unavailable(_) => 0,
        };
        // SAFETY: pointers validated non-null by `write_out_scalar`.
        unsafe {
            write_out_scalar(out_pid, snap.process_id)?;
            write_out_scalar(out_rss_bytes, rss)?;
            write_out_scalar(out_cpu_us, cpu_us)?;
        }
        Ok(())
    })
}

/// Snapshot active in-flight asynchronous operations tracked on `EventRing` as TSV.
///
/// # Safety
/// `runtime` must be live; `out_ptr`/`out_cap`/`out_len` follow the two-phase output contract.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_runtime_inflight_ops(
    runtime: *mut MandrillRuntime,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: `runtime` and output buffers guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Telemetry, |rt| {
            let tsv = rt.env.event_ring.snapshot_inflight_tsv();
            write_out_str(&tsv, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "inflight_ops output buffer underbudget"))
        })
    }
}
