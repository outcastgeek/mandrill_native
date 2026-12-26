//! Thin C-ABI root for `libmandrill_runtime` standing strictly on `crates/effect*`.

#![forbid(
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
mod c_api_html;
mod c_api_http;
mod c_api_identity;
mod c_api_otel;
mod c_api_sql;
mod c_api_web;
mod cms;
mod effect_ops;
mod event_ring;
mod ffi;
mod html;
mod http;
mod http_helpers;
mod identity;
pub mod memory;
mod otel;
mod rayon_ops;
mod runtime;
mod sql;
mod tokio_ops;
mod web;

pub use c_api_cms::*;
pub use c_api_core::*;
pub use c_api_html::*;
pub use c_api_http::*;
pub use c_api_identity::*;
pub use c_api_otel::*;
pub use c_api_sql::*;
pub use c_api_web::*;

pub use abi::{
    MANDRILL_ABI_VERSION, MandrillAbiInfo, MandrillBorrowedSlice, MandrillBudgetConfig,
    MandrillCmsCapabilityKind, MandrillCmsFormFieldSpec, MandrillCmsResourceSpec,
    MandrillCookieSameSite, MandrillDatastarMode, MandrillDemandReport, MandrillErrorDetail,
    MandrillEvent, MandrillEventKind, MandrillHeaderPair, MandrillHttpClientRequest,
    MandrillHttpRequestHead, MandrillHttpResponseHead, MandrillIdentityAuthCtx,
    MandrillIdentityConfig, MandrillIdentityGrantKind,
    MandrillMemoryStats, MandrillOtelSpanSpec, MandrillPipelinePhase, MandrillPipelineStageSpec,
    MandrillRayonJobKind, MandrillRouteSpec, MandrillRuntime, MandrillShutdownReport,
    MandrillSqlCell, MandrillSqlMigrationSpec, MandrillSqlParam, MandrillSqlParamKind,
    MandrillSqlTxMode, MandrillStatus, MandrillSubsystem, MandrillWebSecurityConfig,
};

use effect_server_web::diagnostics::{Measurement, OperationTracker, snapshot_process};
use ffi::{run_ffi, run_ffi_rt, write_out_scalar, write_out_str};
use memory::compute_foundation_demand;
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
