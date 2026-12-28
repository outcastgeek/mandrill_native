//! Thin C-ABI exports for `crates/effect`, `crates/effect_tokio`, and `crates/effect_rayon`
//! matching `cl/mandrill_ffi/{effect-ops,tokio,rayon}.lisp` 1-for-1.

use crate::abi::{
    MandrillBorrowedSlice, MandrillHeaderPair, MandrillHttpClientRequest, MandrillRuntime,
    MandrillStatus, MandrillSubsystem,
};
use crate::effect_ops::data::{
    self as effect_data, CronEvalRequest, DstWindowRequest, JsonParseExRequest,
    MetricRecordRequest, SchemaBinaryRequest,
};
use crate::effect_ops::{
    ComputeBeginOutcome, EffectOpsState, finite_gauge_value, finite_histogram_value,
    parse_json_to_tlv,
};
use crate::effect_transport::HttpClientRequestSpec;
use crate::event_ring::StackFmt;
use crate::ffi::{
    read_bytes, read_slice, read_slice_utf8, read_utf8, run_ffi, run_ffi_rt, write_out_bytes,
    write_out_scalar, write_out_str,
};
use crate::{rayon_ops, tokio_ops};
use effect::{CacheObservation, KeySegmentRef, MetricKind, MetricValue, memory_write};

// ===========================================================================
// `crates/effect`: Cron, Cache, CSPRNG, Metrics, Config, JsonWriter, JsonParse
// ===========================================================================

/// Evaluate next UTC cron occurrence after `after_epoch_ms` via `effect::Cron`.
///
/// # Safety
/// `runtime`, `expr_ptr..expr_len`, and `out_next_epoch_ms` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_cron_next_utc(
    runtime: *mut MandrillRuntime,
    expr_ptr: *const u8,
    expr_len: usize,
    after_epoch_ms: i64,
    out_next_epoch_ms: *mut i64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |_rt| {
            let expr = read_utf8(expr_ptr, expr_len)
                .map_err(|st| (st, "invalid UTF-8 cron expression"))?;
            let next = EffectOpsState::cron_next_utc(expr, after_epoch_ms)?;
            write_out_scalar(out_next_epoch_ms, next)
                .map_err(|st| (st, "null out_next_epoch_ms pointer"))
        })
    }
}

/// Enumerate `CalendarOccurrence` JSON array in `(after_ms, through_ms]` via `effect::Cron`.
///
/// # Safety
/// `runtime`, `expr_ptr..expr_len`, and output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_cron_occurrences_between(
    runtime: *mut MandrillRuntime,
    expr_ptr: *const u8,
    expr_len: usize,
    day_match: u32,
    offset_secs: i32,
    gap_policy: u32,
    overlap_policy: u32,
    max_days: usize,
    max_candidates: usize,
    after_ms: i64,
    through_ms: i64,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |_rt| {
            let expr = read_utf8(expr_ptr, expr_len)
                .map_err(|st| (st, "invalid UTF-8 cron expression"))?;
            let json = effect_data::cron_occurrences_between(&CronEvalRequest {
                expr,
                day_match,
                offset_secs,
                gap_policy,
                overlap_policy,
                max_days,
                max_candidates,
                after_ms,
                through_ms,
            })?;
            write_out_bytes(&json, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "cron_occurrences_between output underbudget"))
        })
    }
}

/// Evaluate due/missed `CalendarOccurrence` JSON array in `(after_ms, now_ms]` via `effect::Cron::due`.
///
/// # Safety
/// `runtime`, `expr_ptr..expr_len`, and output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_cron_due(
    runtime: *mut MandrillRuntime,
    expr_ptr: *const u8,
    expr_len: usize,
    day_match: u32,
    offset_secs: i32,
    gap_policy: u32,
    overlap_policy: u32,
    missed_policy: u32,
    max_days: usize,
    max_candidates: usize,
    after_ms: i64,
    now_ms: i64,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |_rt| {
            let expr = read_utf8(expr_ptr, expr_len)
                .map_err(|st| (st, "invalid UTF-8 cron expression"))?;
            let json = effect_data::cron_due(
                &CronEvalRequest {
                    expr,
                    day_match,
                    offset_secs,
                    gap_policy,
                    overlap_policy,
                    max_days,
                    max_candidates,
                    after_ms,
                    through_ms: now_ms,
                },
                missed_policy,
            )?;
            write_out_bytes(&json, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "cron_due output underbudget"))
        })
    }
}

/// Evaluate `effect::Cron` across a synthetic DST transition `CalendarZone` exercising
/// `GapPolicy::{Skip, Reject}` and `OverlapPolicy::{Earlier, Later, Both, Reject}`.
///
/// # Safety
/// `runtime`, `expr_ptr..expr_len`, and output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_cron_eval_dst_window(
    runtime: *mut MandrillRuntime,
    expr_ptr: *const u8,
    expr_len: usize,
    day_match: u32,
    before_offset_secs: i32,
    after_offset_secs: i32,
    transition_utc_ms: i64,
    gap_policy: u32,
    overlap_policy: u32,
    max_days: usize,
    max_candidates: usize,
    after_ms: i64,
    through_ms: i64,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |_rt| {
            let expr = read_utf8(expr_ptr, expr_len)
                .map_err(|st| (st, "invalid UTF-8 cron expression"))?;
            let json = effect_data::cron_eval_dst_window(&DstWindowRequest {
                expr,
                day_match,
                before_offset_secs,
                after_offset_secs,
                transition_utc_ms,
                gap_policy,
                overlap_policy,
                max_days,
                max_candidates,
                after_ms,
                through_ms,
            })?;
            write_out_bytes(&json, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "cron_eval_dst_window output underbudget"))
        })
    }
}

const fn cache_observation_code(obs: CacheObservation) -> u32 {
    match obs {
        CacheObservation::Retained => 0,
        CacheObservation::Shared => 1,
        CacheObservation::Loaded => 2,
    }
}

/// Configure `effect::Cache` with explicit entry and total-byte caps.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_cache_configure(
    runtime: *mut MandrillRuntime,
    max_entries: usize,
    max_total_bytes: usize,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            rt.effect_ops
                .cache_configure(rt, max_entries, max_total_bytes)
        })
    }
}

/// Configure `effect::Cache` with explicit entry, byte, default TTL, and active-loader bounds.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_cache_configure_ex(
    runtime: *mut MandrillRuntime,
    max_entries: usize,
    max_total_bytes: usize,
    default_ttl_ms: u64,
    max_active: usize,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            rt.effect_ops.cache_configure_ex(
                rt,
                max_entries,
                max_total_bytes,
                default_ttl_ms,
                max_active,
            )
        })
    }
}

/// Store a byte slice into `effect::Cache` with optional TTL in milliseconds.
///
/// # Safety
/// `runtime`, `key_ptr..key_len`, and `val_ptr..val_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_cache_put(
    runtime: *mut MandrillRuntime,
    key_ptr: *const u8,
    key_len: usize,
    val_ptr: *const u8,
    val_len: usize,
    ttl_ms: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let key = read_bytes(key_ptr, key_len).map_err(|st| (st, "invalid cache key"))?;
            let val = read_bytes(val_ptr, val_len).map_err(|st| (st, "invalid cache value"))?;
            rt.effect_ops.cache_put(rt, key, val, ttl_ms)
        })
    }
}

/// Read a cached byte slice from `effect::Cache` via two-phase resizable output.
///
/// # Safety
/// `runtime`, key slice, and output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_cache_get(
    runtime: *mut MandrillRuntime,
    key_ptr: *const u8,
    key_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let key = read_bytes(key_ptr, key_len).map_err(|st| (st, "invalid cache key"))?;
            let bytes = rt.effect_ops.cache_get(rt, key)?;
            write_out_bytes(&bytes, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "cache_get output buffer underbudget"))
        })
    }
}

/// Read a cached byte slice and its `CacheObservation` (`0=Retained`, `1=Shared`, `2=Loaded`).
///
/// # Safety
/// `runtime`, key slice, output buffer, and `out_observation` pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_cache_get_observed(
    runtime: *mut MandrillRuntime,
    key_ptr: *const u8,
    key_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
    out_observation: *mut u32,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            if out_observation.is_null() {
                return Err((MandrillStatus::InvalidArg, "null out_observation pointer"));
            }
            let key = read_bytes(key_ptr, key_len).map_err(|st| (st, "invalid cache key"))?;
            let (bytes, obs) = rt.effect_ops.cache_get_observed(rt, key)?;
            write_out_scalar(out_observation, cache_observation_code(obs))
                .map_err(|st| (st, "null out_observation pointer"))?;
            write_out_bytes(&bytes, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "cache_get_observed output buffer underbudget"))
        })
    }
}

/// Non-loading lookup via `effect::Cache::try_get`; writes `*out_found = 1` on hit, `0` on miss.
///
/// # Safety
/// `runtime`, key slice, output buffer, and `out_found` pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_cache_try_get(
    runtime: *mut MandrillRuntime,
    key_ptr: *const u8,
    key_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
    out_found: *mut u32,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            if out_found.is_null() || out_len.is_null() {
                return Err((MandrillStatus::InvalidArg, "null output pointer in cache_try_get"));
            }
            let key = read_bytes(key_ptr, key_len).map_err(|st| (st, "invalid cache key"))?;
            if let Some(bytes) = rt.effect_ops.cache_try_get(rt, key)? {
                write_out_scalar(out_found, 1)
                    .map_err(|st| (st, "null out_found pointer"))?;
                write_out_bytes(&bytes, out_ptr, out_cap, out_len)
                    .map_err(|st| (st, "cache_try_get output buffer underbudget"))
            } else {
                write_out_scalar(out_found, 0)
                    .map_err(|st| (st, "null out_found pointer"))?;
                write_out_scalar(out_len, 0).map_err(|st| (st, "null out_len pointer"))
            }
        })
    }
}

/// Check non-loading membership via `effect::Cache::try_get` + TTL check (`0` or `1`).
///
/// # Safety
/// `runtime`, key slice, and `out_present` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_cache_contains(
    runtime: *mut MandrillRuntime,
    key_ptr: *const u8,
    key_len: usize,
    out_present: *mut u32,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let key = read_bytes(key_ptr, key_len).map_err(|st| (st, "invalid cache key"))?;
            let present = rt.effect_ops.cache_try_get(rt, key)?.is_some();
            write_out_scalar(out_present, u32::from(present))
                .map_err(|st| (st, "null out_present pointer"))
        })
    }
}

/// Report exact live entry count and total byte accounting after purging expired entries.
///
/// # Safety
/// `runtime`, `out_entries`, and `out_total_bytes` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_cache_stats(
    runtime: *mut MandrillRuntime,
    out_entries: *mut usize,
    out_total_bytes: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let (entries, total_bytes) = rt.effect_ops.cache_stats(rt);
            write_out_scalar(out_entries, entries)
                .map_err(|st| (st, "null out_entries pointer"))?;
            write_out_scalar(out_total_bytes, total_bytes)
                .map_err(|st| (st, "null out_total_bytes pointer"))
        })
    }
}

/// Atomically refresh/replace a cache entry with updated bytes and TTL.
///
/// # Safety
/// `runtime`, key slice, and value slice must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_cache_refresh(
    runtime: *mut MandrillRuntime,
    key_ptr: *const u8,
    key_len: usize,
    val_ptr: *const u8,
    val_len: usize,
    ttl_ms: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let key = read_bytes(key_ptr, key_len).map_err(|st| (st, "invalid cache key"))?;
            let val = read_bytes(val_ptr, val_len).map_err(|st| (st, "invalid cache value"))?;
            rt.effect_ops.cache_put(rt, key, val, ttl_ms)
        })
    }
}

/// Begin single-flight coalesced lookup/compute backed by `effect::Cache` + `Deferred`.
///
/// - On retained/shared hit: writes bytes, `*out_observation` (`0=Retained`, `1=Shared`), `*out_token = 0`.
/// - On leader miss: writes `*out_observation = 2` (`Loaded`), `*out_token > 0`, `*out_len = 0`.
///
/// # Safety
/// `runtime`, key slice, output buffer, `out_observation`, and `out_token` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_cache_get_or_compute_begin(
    runtime: *mut MandrillRuntime,
    key_ptr: *const u8,
    key_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
    out_observation: *mut u32,
    out_token: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            if out_observation.is_null() || out_token.is_null() || out_len.is_null() {
                return Err((MandrillStatus::InvalidArg, "null output pointer in compute_begin"));
            }
            let key = read_bytes(key_ptr, key_len).map_err(|st| (st, "invalid cache key"))?;
            match rt.effect_ops.cache_get_or_compute_begin(rt, key)? {
                ComputeBeginOutcome::Hit { bytes, observation } => {
                    write_out_scalar(out_observation, cache_observation_code(observation))
                        .map_err(|st| (st, "null out_observation pointer"))?;
                    write_out_scalar(out_token, 0)
                        .map_err(|st| (st, "null out_token pointer"))?;
                    write_out_bytes(&bytes, out_ptr, out_cap, out_len)
                        .map_err(|st| (st, "compute_begin output buffer underbudget"))
                }
                ComputeBeginOutcome::Leader { token } => {
                    write_out_scalar(out_observation, cache_observation_code(CacheObservation::Loaded))
                        .map_err(|st| (st, "null out_observation pointer"))?;
                    write_out_scalar(out_token, token)
                        .map_err(|st| (st, "null out_token pointer"))?;
                    write_out_scalar(out_len, 0).map_err(|st| (st, "null out_len pointer"))
                }
            }
        })
    }
}

/// Complete or abort a single-flight compute token, waking all coalesced waiters.
///
/// # Safety
/// `runtime` and `val_ptr..val_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_cache_get_or_compute_complete(
    runtime: *mut MandrillRuntime,
    token: u64,
    val_ptr: *const u8,
    val_len: usize,
    ttl_ms: u64,
    failed: u32,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let val = read_bytes(val_ptr, val_len).map_err(|st| (st, "invalid cache value"))?;
            rt.effect_ops
                .cache_get_or_compute_complete(rt, token, val, ttl_ms, failed != 0)
        })
    }
}

/// Invalidate a single key in `effect::Cache`.
///
/// # Safety
/// `runtime` and key slice must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_cache_invalidate(
    runtime: *mut MandrillRuntime,
    key_ptr: *const u8,
    key_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let key = read_bytes(key_ptr, key_len).map_err(|st| (st, "invalid cache key"))?;
            rt.effect_ops.cache_invalidate(rt, key)
        })
    }
}

/// Evict all entries from `effect::Cache`.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_cache_clear(runtime: *mut MandrillRuntime) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            rt.effect_ops.cache_clear(rt)
        })
    }
}

/// Create a regional `effect::WeakCache` backed by `PreparedWeakCacheStorage`.
///
/// # Safety
/// `runtime` and `out_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_weak_cache_create(
    runtime: *mut MandrillRuntime,
    associations: usize,
    active: usize,
    out_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let id = rt
                .effect_ops
                .weak_cache_create(rt, associations, active)?;
            write_out_scalar(out_id, id).map_err(|st| (st, "null out_id pointer"))
        })
    }
}

/// Get existing weak-cached value or insert `val` in `partition` for `key`.
///
/// # Safety
/// `runtime`, partition/key/val slices, and output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_weak_cache_put_or_get(
    runtime: *mut MandrillRuntime,
    id: u64,
    partition_ptr: *const u8,
    partition_len: usize,
    key_ptr: *const u8,
    key_len: usize,
    val_ptr: *const u8,
    val_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let partition = read_utf8(partition_ptr, partition_len)
                .map_err(|st| (st, "invalid weak_cache partition"))?;
            let key = read_bytes(key_ptr, key_len).map_err(|st| (st, "invalid weak_cache key"))?;
            let val = read_bytes(val_ptr, val_len).map_err(|st| (st, "invalid weak_cache val"))?;
            let bytes = rt
                .effect_ops
                .weak_cache_put_or_get(rt, id, partition, key, val)?;
            write_out_bytes(&bytes, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "weak_cache_put_or_get output underbudget"))
        })
    }
}

/// Invalidate all partitioned associations for `key` in `WeakCache`.
///
/// # Safety
/// `runtime` and key slice must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_weak_cache_invalidate(
    runtime: *mut MandrillRuntime,
    id: u64,
    key_ptr: *const u8,
    key_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let key = read_bytes(key_ptr, key_len).map_err(|st| (st, "invalid weak_cache key"))?;
            rt.effect_ops.weak_cache_invalidate(rt, id, key)
        })
    }
}

/// Destroy a regional `WeakCache` handle and release its sealed memory.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_weak_cache_destroy(
    runtime: *mut MandrillRuntime,
    id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            rt.effect_ops.weak_cache_destroy(rt, id)
        })
    }
}

/// Create a regional `PreparedDependencyCache` backed by `PreparedDependencyStorage` + `PreparedDependencyPool`.
///
/// # Safety
/// `runtime` and `out_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_dep_cache_create(
    runtime: *mut MandrillRuntime,
    max_entries: usize,
    max_active: usize,
    max_deps: usize,
    out_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let id = rt
                .effect_ops
                .dep_cache_create(rt, max_entries, max_active, max_deps)?;
            write_out_scalar(out_id, id).map_err(|st| (st, "null out_id pointer"))
        })
    }
}

/// Set `key -> val` with explicit dependency identities in `PreparedDependencyCache`.
///
/// # Safety
/// `runtime`, key/val slices, and `dep_slices..dep_count` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_dep_cache_set(
    runtime: *mut MandrillRuntime,
    id: u64,
    key_ptr: *const u8,
    key_len: usize,
    val_ptr: *const u8,
    val_len: usize,
    dep_slices: *const MandrillBorrowedSlice,
    dep_count: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let key = read_bytes(key_ptr, key_len).map_err(|st| (st, "invalid dep_cache key"))?;
            let val = read_bytes(val_ptr, val_len).map_err(|st| (st, "invalid dep_cache val"))?;
            let deps = read_borrowed_items(dep_slices, dep_count)?;
            rt.effect_ops.dep_cache_set(rt, id, key, val, &deps)
        })
    }
}

/// Read a cached value by `key` from `PreparedDependencyCache`.
///
/// # Safety
/// `runtime`, key slice, and output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_dep_cache_get(
    runtime: *mut MandrillRuntime,
    id: u64,
    key_ptr: *const u8,
    key_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let key = read_bytes(key_ptr, key_len).map_err(|st| (st, "invalid dep_cache key"))?;
            let bytes = rt.effect_ops.dep_cache_get(rt, id, key)?;
            write_out_bytes(&bytes, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "dep_cache_get output underbudget"))
        })
    }
}

/// Invalidate a single key in `PreparedDependencyCache`.
///
/// # Safety
/// `runtime` and key slice must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_dep_cache_invalidate_key(
    runtime: *mut MandrillRuntime,
    id: u64,
    key_ptr: *const u8,
    key_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let key = read_bytes(key_ptr, key_len).map_err(|st| (st, "invalid dep_cache key"))?;
            rt.effect_ops.dep_cache_invalidate_key(rt, id, key)
        })
    }
}

/// Invalidate every entry depending on `dep` in `PreparedDependencyCache`.
///
/// # Safety
/// `runtime` and dependency slice must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_dep_cache_invalidate_dep(
    runtime: *mut MandrillRuntime,
    id: u64,
    dep_ptr: *const u8,
    dep_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let dep = read_bytes(dep_ptr, dep_len).map_err(|st| (st, "invalid dep_cache dep"))?;
            rt.effect_ops.dep_cache_invalidate_dep(rt, id, dep)
        })
    }
}

/// Clear all entries in `PreparedDependencyCache`.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_dep_cache_clear(
    runtime: *mut MandrillRuntime,
    id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            rt.effect_ops.dep_cache_clear(rt, id)
        })
    }
}

/// Destroy a regional `PreparedDependencyCache` handle and release its sealed memory.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_dep_cache_destroy(
    runtime: *mut MandrillRuntime,
    id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            rt.effect_ops.dep_cache_destroy(rt, id)
        })
    }
}

/// Fill `out_ptr..out_len` with OS CSPRNG bytes via `NativeOsRandomBytes`.
///
/// # Safety
/// `runtime` must be live; `out_ptr` must be writable for `out_len` bytes when `out_len > 0`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_random_bytes(
    runtime: *mut MandrillRuntime,
    out_ptr: *mut u8,
    out_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |_rt| {
            if out_len == 0 {
                return Ok(());
            }
            if out_ptr.is_null() {
                return Err((MandrillStatus::InvalidArg, "null random output buffer"));
            }
            let slice = core::slice::from_raw_parts_mut(out_ptr, out_len);
            EffectOpsState::random_bytes(slice)
        })
    }
}

/// Generate a uniform CSPRNG `u64`.
///
/// # Safety
/// `runtime` and `out` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_random_u64(
    runtime: *mut MandrillRuntime,
    out: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |_rt| {
            let val = EffectOpsState::random_u64()?;
            write_out_scalar(out, val).map_err(|st| (st, "null random_u64 output pointer"))
        })
    }
}

/// Generate an unbiased CSPRNG `u64` in `[lo, hi)`.
///
/// # Safety
/// `runtime` and `out` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_random_range(
    runtime: *mut MandrillRuntime,
    lo: u64,
    hi: u64,
    out: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |_rt| {
            let val = EffectOpsState::random_range(lo, hi)?;
            write_out_scalar(out, val).map_err(|st| (st, "null random_range output pointer"))
        })
    }
}

/// Increment a counter via `effect::MemoryMetricRecorder`.
///
/// # Safety
/// `runtime` and name slice must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_metric_counter_inc(
    runtime: *mut MandrillRuntime,
    name_ptr: *const u8,
    name_len: usize,
    delta: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let name = read_utf8(name_ptr, name_len).map_err(|st| (st, "invalid metric name"))?;
            EffectOpsState::record_metric(rt, name, MetricKind::Counter, MetricValue::Counter(delta))
        })
    }
}

/// Record a finite floating-point gauge via `effect::MemoryMetricRecorder`.
///
/// # Safety
/// `runtime` and name slice must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_metric_gauge_set(
    runtime: *mut MandrillRuntime,
    name_ptr: *const u8,
    name_len: usize,
    value: f64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let name = read_utf8(name_ptr, name_len).map_err(|st| (st, "invalid metric name"))?;
            let sample = finite_gauge_value(value)?;
            EffectOpsState::record_metric(rt, name, MetricKind::Gauge, sample)
        })
    }
}

/// Observe a finite non-negative latency/histogram sample via `effect::MemoryMetricRecorder`.
///
/// # Safety
/// `runtime` and name slice must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_metric_histogram_observe(
    runtime: *mut MandrillRuntime,
    name_ptr: *const u8,
    name_len: usize,
    value: f64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let name = read_utf8(name_ptr, name_len).map_err(|st| (st, "invalid metric name"))?;
            let sample = finite_histogram_value(value)?;
            EffectOpsState::record_metric(rt, name, MetricKind::Latency, sample)
        })
    }
}

/// Create a regional `PreparedMetricRecorder` with explicit series, label, and text bounds.
///
/// # Safety
/// `runtime` and `out_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_metric_recorder_create(
    runtime: *mut MandrillRuntime,
    series_cap: usize,
    labels_per_series: usize,
    bytes_per_series: usize,
    out_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let id = rt.effect_ops.metric_recorders.create(
                series_cap,
                labels_per_series,
                bytes_per_series,
            )?;
            write_out_scalar(out_id, id).map_err(|st| (st, "null out_id pointer"))
        })
    }
}

/// Record a labeled metric sample on `recorder_id` (`0` = runtime `MemoryMetricRecorder`,
/// `> 0` = regional `PreparedMetricRecorder`).
///
/// `kind_raw`: `0=Counter`, `1=GaugeInt`, `2=GaugeFloat`, `3=Latency`.
/// `domain_raw`: `0=General`, `1=Queue`, `2=Retry`, `3=Commit`.
///
/// # Safety
/// `runtime`, name slice, and `label_pairs..label_count` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_metric_record_labeled(
    runtime: *mut MandrillRuntime,
    recorder_id: u64,
    name_ptr: *const u8,
    name_len: usize,
    kind_raw: u32,
    domain_raw: u32,
    label_pairs: *const MandrillHeaderPair,
    label_count: usize,
    i128_lo: u64,
    i128_hi: i64,
    f64_val: f64,
    latency_ns: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let name = read_utf8(name_ptr, name_len).map_err(|st| (st, "invalid metric name"))?;
            let labels = read_header_pairs_utf8(label_pairs, label_count)?;
            rt.effect_ops.metric_recorders.record_labeled(
                rt,
                &MetricRecordRequest {
                    recorder_id,
                    name,
                    kind_raw,
                    domain_raw,
                    labels: &labels,
                    i128_lo,
                    i128_hi,
                    f64_val,
                    latency_ns,
                },
            )
        })
    }
}

/// Query distinct metric series count on `recorder_id` (`0` = runtime recorder).
///
/// # Safety
/// `runtime` and `out_count` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_metric_series_count(
    runtime: *mut MandrillRuntime,
    recorder_id: u64,
    out_count: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let count = rt.effect_ops.metric_recorders.series_count(rt, recorder_id)?;
            write_out_scalar(out_count, count).map_err(|st| (st, "null out_count pointer"))
        })
    }
}

/// Snapshot recorded metric series as canonical JSON via `effect::JsonWriter`.
///
/// # Safety
/// `runtime` and output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_metric_snapshot_json(
    runtime: *mut MandrillRuntime,
    recorder_id: u64,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let json = rt.effect_ops.metric_recorders.snapshot_json(rt, recorder_id)?;
            write_out_bytes(&json, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "metric_snapshot_json output underbudget"))
        })
    }
}

/// Destroy a regional `PreparedMetricRecorder` handle and release its sealed memory.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_metric_recorder_destroy(
    runtime: *mut MandrillRuntime,
    recorder_id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            rt.effect_ops.metric_recorders.destroy(recorder_id)
        })
    }
}

/// Read an environment variable via `effect::Config` + `EnvConfigSource`.
///
/// # Safety
/// `runtime`, key slice, and output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_config_env_get(
    runtime: *mut MandrillRuntime,
    key_ptr: *const u8,
    key_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let key = read_utf8(key_ptr, key_len).map_err(|st| (st, "invalid config key"))?;
            let val = EffectOpsState::config_env_get(rt, key)?;
            write_out_str(&val, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "config_env_get output buffer underbudget"))
        })
    }
}

/// Create a regional `PreparedMemoryConfigSource` + `PreparedJsonParserPool` config store.
///
/// # Safety
/// `runtime` and `out_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_config_store_create(
    runtime: *mut MandrillRuntime,
    entries: usize,
    max_segments: usize,
    key_bytes: usize,
    out_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let id = rt
                .effect_ops
                .config_stores
                .create(entries, max_segments, key_bytes)?;
            write_out_scalar(out_id, id).map_err(|st| (st, "null out_id pointer"))
        })
    }
}

/// Parse JSON into `PreparedJsonParserPool` and store under `ConfigPath` in `PreparedMemoryConfigSource`.
///
/// # Safety
/// `runtime`, `path_slices..path_count`, and `json_ptr..json_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_config_store_set_json(
    runtime: *mut MandrillRuntime,
    id: u64,
    path_slices: *const MandrillBorrowedSlice,
    path_count: usize,
    json_ptr: *const u8,
    json_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let segments = read_borrowed_utf8_items(path_slices, path_count)?;
            let json = read_utf8(json_ptr, json_len)
                .map_err(|st| (st, "invalid UTF-8 config JSON value"))?;
            rt.effect_ops.config_stores.set_json(id, &segments, json)
        })
    }
}

/// Remove a `ConfigPath` entry from `PreparedMemoryConfigSource`.
///
/// # Safety
/// `runtime` and `path_slices..path_count` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_config_store_remove(
    runtime: *mut MandrillRuntime,
    id: u64,
    path_slices: *const MandrillBorrowedSlice,
    path_count: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let segments = read_borrowed_utf8_items(path_slices, path_count)?;
            rt.effect_ops.config_stores.remove(id, &segments)
        })
    }
}

/// Load a JSON value from `PreparedMemoryConfigSource` via `PreparedConfig` / `with_default`.
///
/// # Safety
/// `runtime`, `path_slices..path_count`, optional `default_json_ptr..default_json_len`, and output buffers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_config_store_get(
    runtime: *mut MandrillRuntime,
    id: u64,
    path_slices: *const MandrillBorrowedSlice,
    path_count: usize,
    default_json_ptr: *const u8,
    default_json_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let segments = read_borrowed_utf8_items(path_slices, path_count)?;
            let default_json = if default_json_ptr.is_null() && default_json_len == 0 {
                None
            } else {
                Some(
                    read_utf8(default_json_ptr, default_json_len)
                        .map_err(|st| (st, "invalid UTF-8 default config JSON"))?,
                )
            };
            let bytes = rt
                .effect_ops
                .config_stores
                .get(id, &segments, default_json)?;
            write_out_bytes(&bytes, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "config_store_get output underbudget"))
        })
    }
}

/// Destroy a regional `PreparedMemoryConfigSource` store and release its sealed memory.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_config_store_destroy(
    runtime: *mut MandrillRuntime,
    id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            rt.effect_ops.config_stores.destroy(id)
        })
    }
}

/// Begin a bounded `effect::JsonWriter`.
///
/// # Safety
/// `runtime` and `out_writer_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_json_writer_begin(
    runtime: *mut MandrillRuntime,
    max_bytes: usize,
    out_writer_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let id = rt.effect_ops.json_writer_begin(rt, max_bytes)?;
            write_out_scalar(out_writer_id, id)
                .map_err(|st| (st, "null out_writer_id pointer"))
        })
    }
}

/// Begin a regional `PreparedJsonWriterPool`-backed `JsonWriter` with explicit `max_bytes` and `max_depth`.
///
/// # Safety
/// `runtime` and `out_writer_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_json_writer_begin_with_depth(
    runtime: *mut MandrillRuntime,
    max_bytes: usize,
    max_depth: usize,
    out_writer_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let id = rt
                .effect_ops
                .json_writer_begin_with_depth(max_bytes, max_depth)?;
            write_out_scalar(out_writer_id, id)
                .map_err(|st| (st, "null out_writer_id pointer"))
        })
    }
}

/// Begin a JSON object on `writer_id`.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_json_writer_begin_object(
    runtime: *mut MandrillRuntime,
    writer_id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            rt.effect_ops
                .json_writer_mutate(writer_id, effect::JsonWriter::begin_object)
        })
    }
}

/// End a JSON object on `writer_id`.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_json_writer_end_object(
    runtime: *mut MandrillRuntime,
    writer_id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            rt.effect_ops
                .json_writer_mutate(writer_id, effect::JsonWriter::end_object)
        })
    }
}

/// Begin a JSON array on `writer_id`.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_json_writer_begin_array(
    runtime: *mut MandrillRuntime,
    writer_id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            rt.effect_ops
                .json_writer_mutate(writer_id, effect::JsonWriter::begin_array)
        })
    }
}

/// End a JSON array on `writer_id`.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_json_writer_end_array(
    runtime: *mut MandrillRuntime,
    writer_id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            rt.effect_ops
                .json_writer_mutate(writer_id, effect::JsonWriter::end_array)
        })
    }
}

/// Emit a JSON object string property on `writer_id`.
///
/// # Safety
/// `runtime`, key, and value slices must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_json_writer_field_str(
    runtime: *mut MandrillRuntime,
    writer_id: u64,
    key_ptr: *const u8,
    key_len: usize,
    val_ptr: *const u8,
    val_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let key = read_utf8(key_ptr, key_len).map_err(|st| (st, "invalid json key"))?;
            let val = read_utf8(val_ptr, val_len).map_err(|st| (st, "invalid json string"))?;
            rt.effect_ops.json_writer_mutate(writer_id, |w| {
                w.property(key)?;
                w.string(val)
            })
        })
    }
}

/// Emit a JSON object i64 property on `writer_id`.
///
/// # Safety
/// `runtime` and key slice must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_json_writer_field_i64(
    runtime: *mut MandrillRuntime,
    writer_id: u64,
    key_ptr: *const u8,
    key_len: usize,
    value: i64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let key = read_utf8(key_ptr, key_len).map_err(|st| (st, "invalid json key"))?;
            rt.effect_ops.json_writer_mutate(writer_id, |w| {
                w.property(key)?;
                w.i64(value)
            })
        })
    }
}

/// Emit a JSON object unsigned u64 property on `writer_id` via `JsonWriter::u64`.
///
/// # Safety
/// `runtime` and key slice must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_json_writer_field_u64(
    runtime: *mut MandrillRuntime,
    writer_id: u64,
    key_ptr: *const u8,
    key_len: usize,
    value: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let key = read_utf8(key_ptr, key_len).map_err(|st| (st, "invalid json key"))?;
            rt.effect_ops.json_writer_mutate(writer_id, |w| {
                w.property(key)?;
                w.u64(value)
            })
        })
    }
}

/// Emit a JSON object boolean property on `writer_id`.
///
/// # Safety
/// `runtime` and key slice must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_json_writer_field_bool(
    runtime: *mut MandrillRuntime,
    writer_id: u64,
    key_ptr: *const u8,
    key_len: usize,
    value: u32,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let key = read_utf8(key_ptr, key_len).map_err(|st| (st, "invalid json key"))?;
            rt.effect_ops.json_writer_mutate(writer_id, |w| {
                w.property(key)?;
                w.boolean(value != 0)
            })
        })
    }
}

/// Emit a JSON object finite f64 property on `writer_id`.
///
/// # Safety
/// `runtime` and key slice must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_json_writer_field_f64(
    runtime: *mut MandrillRuntime,
    writer_id: u64,
    key_ptr: *const u8,
    key_len: usize,
    value: f64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            if !value.is_finite() {
                return Err((MandrillStatus::InvalidArg, "JSON number must be finite"));
            }
            let key = read_utf8(key_ptr, key_len).map_err(|st| (st, "invalid json key"))?;
            let mut formatted = StackFmt::<384>::new();
            let _ = memory_write! { into: formatted, format: format_args!("{value}"), };
            rt.effect_ops.json_writer_mutate(writer_id, |w| {
                w.property(key)?;
                w.number(formatted.as_str())
            })
        })
    }
}

/// Emit a JSON object null property on `writer_id`.
///
/// # Safety
/// `runtime` and key slice must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_json_writer_field_null(
    runtime: *mut MandrillRuntime,
    writer_id: u64,
    key_ptr: *const u8,
    key_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let key = read_utf8(key_ptr, key_len).map_err(|st| (st, "invalid json key"))?;
            rt.effect_ops.json_writer_mutate(writer_id, |w| {
                w.property(key)?;
                w.null()
            })
        })
    }
}

/// Emit a standalone JSON object property key on `writer_id`.
///
/// # Safety
/// `runtime` and key slice must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_json_writer_key(
    runtime: *mut MandrillRuntime,
    writer_id: u64,
    key_ptr: *const u8,
    key_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let key = read_utf8(key_ptr, key_len).map_err(|st| (st, "invalid json key"))?;
            rt.effect_ops.json_writer_mutate(writer_id, |w| w.property(key))
        })
    }
}

/// Emit a JSON string value on `writer_id`.
///
/// # Safety
/// `runtime` and value slice must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_json_writer_value_str(
    runtime: *mut MandrillRuntime,
    writer_id: u64,
    val_ptr: *const u8,
    val_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let val = read_utf8(val_ptr, val_len).map_err(|st| (st, "invalid json string"))?;
            rt.effect_ops.json_writer_mutate(writer_id, |w| w.string(val))
        })
    }
}

/// Emit a JSON i64 value on `writer_id`.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_json_writer_value_i64(
    runtime: *mut MandrillRuntime,
    writer_id: u64,
    value: i64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            rt.effect_ops.json_writer_mutate(writer_id, |w| w.i64(value))
        })
    }
}

/// Emit a JSON unsigned u64 value on `writer_id` via `JsonWriter::u64`.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_json_writer_value_u64(
    runtime: *mut MandrillRuntime,
    writer_id: u64,
    value: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            rt.effect_ops.json_writer_mutate(writer_id, |w| w.u64(value))
        })
    }
}

/// Emit a normalized exact JSON number token on `writer_id` via `JsonWriter::number`.
///
/// # Safety
/// `runtime` and token slice must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_json_writer_value_number_token(
    runtime: *mut MandrillRuntime,
    writer_id: u64,
    token_ptr: *const u8,
    token_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let tok = read_utf8(token_ptr, token_len)
                .map_err(|st| (st, "invalid UTF-8 JSON number token"))?;
            rt.effect_ops
                .json_writer_mutate(writer_id, |w| w.number(tok))
        })
    }
}

/// Emit a finite JSON f64 value on `writer_id`.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_json_writer_value_f64(
    runtime: *mut MandrillRuntime,
    writer_id: u64,
    value: f64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            rt.effect_ops.json_writer_f64(writer_id, value)
        })
    }
}

/// Emit a JSON boolean value on `writer_id`.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_json_writer_value_bool(
    runtime: *mut MandrillRuntime,
    writer_id: u64,
    value: u8,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            rt.effect_ops
                .json_writer_mutate(writer_id, |w| w.boolean(value != 0))
        })
    }
}

/// Emit a JSON null value on `writer_id`.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_json_writer_value_null(
    runtime: *mut MandrillRuntime,
    writer_id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            rt.effect_ops
                .json_writer_mutate(writer_id, effect::JsonWriter::null)
        })
    }
}

/// Release a JSON writer handle without reading output.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_json_writer_release(
    runtime: *mut MandrillRuntime,
    writer_id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            rt.effect_ops.json_writer_release(writer_id)
        })
    }
}

/// Finalize `writer_id` into caller output buffer with non-destructive two-phase sizing.
///
/// # Safety
/// `runtime` and output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_json_writer_finish(
    runtime: *mut MandrillRuntime,
    writer_id: u64,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let (bytes, _consumed) = rt.effect_ops.json_writer_finish(writer_id, out_cap)?;
            write_out_bytes(&bytes, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "json_writer_finish output buffer underbudget"))
        })
    }
}

/// Strictly parse JSON via `effect::PureCodec::parse_str` into compact TLV.
///
/// # Safety
/// Input JSON slice and output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_json_parse(
    json_ptr: *const u8,
    json_len: usize,
    max_depth: u32,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    run_ffi(|| {
        // SAFETY: pointer validity guaranteed by caller.
        let raw = unsafe { read_utf8(json_ptr, json_len)? };
        let tlv = parse_json_to_tlv(raw, max_depth)?;
        // SAFETY: pointer validity guaranteed by caller.
        unsafe { write_out_bytes(&tlv, out_ptr, out_cap, out_len) }
    })
}

/// Strictly parse JSON via regional `PreparedJsonParserPool` + `ParsePolicy` into compact TLV.
///
/// `error_mode`: `0=First`, `1=Accumulate`.
/// `unknown_fields`: `0=Ignore`, `1=Reject`.
/// `dup_fields`: `0=Reject`, `1=KeepFirst`, `2=KeepLast`.
///
/// # Safety
/// `runtime`, input JSON slice, and output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_json_parse_ex(
    runtime: *mut MandrillRuntime,
    json_ptr: *const u8,
    json_len: usize,
    max_bytes: usize,
    max_depth: u32,
    error_mode: u32,
    unknown_fields: u32,
    dup_fields: u32,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let raw = read_utf8(json_ptr, json_len).map_err(|st| (st, "invalid UTF-8 JSON"))?;
            let alloc = crate::memory::clone_region_alloc(
                &rt.effect_ops.alloc,
                "json parse allocator clone refused",
            )?;
            let tlv = effect_data::parse_json_ex_to_tlv(
                alloc,
                &JsonParseExRequest {
                    raw,
                    max_bytes,
                    max_depth,
                    error_mode,
                    unknown_fields,
                    dup_fields,
                },
            )?;
            write_out_bytes(&tlv, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "json_parse_ex output underbudget"))
        })
    }
}

/// Validate and canonically normalize an exact decimal via `effect::Decimal::parse`.
///
/// # Safety
/// `runtime`, text slice, and output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_decimal_validate(
    runtime: *mut MandrillRuntime,
    text_ptr: *const u8,
    text_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |_rt| {
            let text = read_utf8(text_ptr, text_len)
                .map_err(|st| (st, "invalid UTF-8 decimal text"))?;
            let normalized = effect_data::decimal_validate(text)?;
            write_out_str(&normalized, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "decimal_validate output underbudget"))
        })
    }
}

/// Compare two exact JSON numbers via `effect::JsonExactNumber::compare` (`-1`, `0`, `1`).
///
/// # Safety
/// `runtime`, number slices, and `out_ord` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_exact_number_compare(
    runtime: *mut MandrillRuntime,
    a_ptr: *const u8,
    a_len: usize,
    b_ptr: *const u8,
    b_len: usize,
    max_digits: usize,
    out_ord: *mut i32,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |_rt| {
            let a = read_utf8(a_ptr, a_len).map_err(|st| (st, "invalid UTF-8 exact number a"))?;
            let b = read_utf8(b_ptr, b_len).map_err(|st| (st, "invalid UTF-8 exact number b"))?;
            let ord = effect_data::exact_number_compare(a, b, max_digits)?;
            write_out_scalar(out_ord, ord).map_err(|st| (st, "null out_ord pointer"))
        })
    }
}

/// Check exact decimal divisibility via `effect::JsonExactNumber::multiple_of` (`0` or `1`).
///
/// # Safety
/// `runtime`, number slices, and `out_bool` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_exact_number_multiple_of(
    runtime: *mut MandrillRuntime,
    val_ptr: *const u8,
    val_len: usize,
    div_ptr: *const u8,
    div_len: usize,
    max_digits: usize,
    out_bool: *mut u32,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |_rt| {
            let val = read_utf8(val_ptr, val_len)
                .map_err(|st| (st, "invalid UTF-8 exact number value"))?;
            let div = read_utf8(div_ptr, div_len)
                .map_err(|st| (st, "invalid UTF-8 exact number divisor"))?;
            let is_mult = effect_data::exact_number_multiple_of(val, div, max_digits)?;
            write_out_scalar(out_bool, u32::from(is_mult))
                .map_err(|st| (st, "null out_bool pointer"))
        })
    }
}

/// Export Draft 2020-12 JSON Schema from a `SchemaAst` spec JSON via `effect::export_json_schema`.
///
/// # Safety
/// `runtime`, spec slice, and output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_schema_export_json_schema(
    runtime: *mut MandrillRuntime,
    kind_spec_ptr: *const u8,
    kind_spec_len: usize,
    max_depth: usize,
    max_nodes: usize,
    max_defs: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |_rt| {
            let spec = read_utf8(kind_spec_ptr, kind_spec_len)
                .map_err(|st| (st, "invalid UTF-8 schema spec"))?;
            let json = effect_data::schema_export_json_schema(spec, max_depth, max_nodes, max_defs)?;
            write_out_bytes(&json, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "export_json_schema output underbudget"))
        })
    }
}

/// Match `text` against a step- and size-bounded `effect::CheckedPattern` (`0` or `1`).
///
/// # Safety
/// `runtime`, pattern/text slices, and `out_bool` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_pattern_matches(
    runtime: *mut MandrillRuntime,
    pattern_ptr: *const u8,
    pattern_len: usize,
    text_ptr: *const u8,
    text_len: usize,
    max_bytes: usize,
    max_depth: usize,
    max_steps: usize,
    out_bool: *mut u32,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |_rt| {
            let pattern = read_utf8(pattern_ptr, pattern_len)
                .map_err(|st| (st, "invalid UTF-8 regex pattern"))?;
            let text = read_utf8(text_ptr, text_len)
                .map_err(|st| (st, "invalid UTF-8 match text"))?;
            let matched =
                effect_data::pattern_matches(pattern, text, max_bytes, max_depth, max_steps)?;
            write_out_scalar(out_bool, u32::from(matched))
                .map_err(|st| (st, "null out_bool pointer"))
        })
    }
}

/// Encode one length-prefixed frame via regional `Buffer` + `effect::encoding::encode_frame_into`.
///
/// # Safety
/// `runtime`, payload slice, and output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_frame_encode(
    runtime: *mut MandrillRuntime,
    payload_ptr: *const u8,
    payload_len: usize,
    max_payload: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let payload = read_bytes(payload_ptr, payload_len)
                .map_err(|st| (st, "invalid frame payload"))?;
            let alloc = crate::memory::clone_region_alloc(
                &rt.effect_ops.alloc,
                "frame encode allocator clone refused",
            )?;
            let encoded = effect_data::frame_encode(
                alloc,
                payload,
                max_payload,
            )?;
            write_out_bytes(&encoded, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "frame_encode output underbudget"))
        })
    }
}

/// Decode frames via `effect::encoding::FrameDecoder` into packed `[count:u32 LE][len:u32 LE][bytes]...`.
///
/// # Safety
/// `runtime`, bytes slice, and output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_frame_decode(
    runtime: *mut MandrillRuntime,
    bytes_ptr: *const u8,
    bytes_len: usize,
    max_payload: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |_rt| {
            let bytes = read_bytes(bytes_ptr, bytes_len)
                .map_err(|st| (st, "invalid framed bytes"))?;
            let packed = effect_data::frame_decode(bytes, max_payload)?;
            write_out_bytes(&packed, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "frame_decode output underbudget"))
        })
    }
}

/// Decode NDJSON lines via `effect::encoding::NdjsonDecoder` into packed `[count:u32 LE][len:u32 LE][bytes]...`.
///
/// `flags`: bit 0 = `AcceptCrLf`, bit 1 = `SkipBlankLines`, bit 2 = `AcceptEof`.
///
/// # Safety
/// `runtime`, bytes slice, and output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_ndjson_decode(
    runtime: *mut MandrillRuntime,
    bytes_ptr: *const u8,
    bytes_len: usize,
    max_line: usize,
    flags: u32,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |_rt| {
            let bytes = read_bytes(bytes_ptr, bytes_len)
                .map_err(|st| (st, "invalid NDJSON bytes"))?;
            let packed = effect_data::ndjson_decode(bytes, max_line, flags)?;
            write_out_bytes(&packed, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "ndjson_decode output underbudget"))
        })
    }
}

/// Encode JSON into canonical `effect::encoding::SchemaBinary` bytes.
///
/// # Safety
/// `runtime`, schema spec/name/json slices, and output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_schema_binary_encode(
    runtime: *mut MandrillRuntime,
    schema_spec_ptr: *const u8,
    schema_spec_len: usize,
    schema_name_ptr: *const u8,
    schema_name_len: usize,
    schema_version: u64,
    json_ptr: *const u8,
    json_len: usize,
    max_bytes: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |_rt| {
            let spec = read_utf8(schema_spec_ptr, schema_spec_len)
                .map_err(|st| (st, "invalid schema_spec"))?;
            let name = read_utf8(schema_name_ptr, schema_name_len)
                .map_err(|st| (st, "invalid schema_name"))?;
            let payload = read_bytes(json_ptr, json_len)
                .map_err(|st| (st, "invalid json input"))?;
            let encoded = effect_data::schema_binary_encode(&SchemaBinaryRequest {
                schema_spec_json: spec,
                schema_name: name,
                schema_version,
                payload,
                max_bytes,
            })?;
            write_out_bytes(&encoded, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "schema_binary_encode output underbudget"))
        })
    }
}

/// Decode `effect::encoding::SchemaBinary` bytes into canonical JSON via `effect::JsonWriter::tree`.
///
/// # Safety
/// `runtime`, schema spec/name/binary slices, and output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_schema_binary_decode(
    runtime: *mut MandrillRuntime,
    schema_spec_ptr: *const u8,
    schema_spec_len: usize,
    schema_name_ptr: *const u8,
    schema_name_len: usize,
    schema_version: u64,
    bin_ptr: *const u8,
    bin_len: usize,
    max_bytes: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |_rt| {
            let spec = read_utf8(schema_spec_ptr, schema_spec_len)
                .map_err(|st| (st, "invalid schema_spec"))?;
            let name = read_utf8(schema_name_ptr, schema_name_len)
                .map_err(|st| (st, "invalid schema_name"))?;
            let payload = read_bytes(bin_ptr, bin_len)
                .map_err(|st| (st, "invalid binary input"))?;
            let decoded = effect_data::schema_binary_decode(&SchemaBinaryRequest {
                schema_spec_json: spec,
                schema_name: name,
                schema_version,
                payload,
                max_bytes,
            })?;
            write_out_bytes(&decoded, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "schema_binary_decode output underbudget"))
        })
    }
}

/// Round-trip JSON -> `SchemaBinary` -> JSON via `effect::encoding::SchemaBinary`.
///
/// # Safety
/// `runtime`, schema spec/name/json slices, and output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_schema_binary_roundtrip(
    runtime: *mut MandrillRuntime,
    schema_spec_ptr: *const u8,
    schema_spec_len: usize,
    schema_name_ptr: *const u8,
    schema_name_len: usize,
    schema_version: u64,
    json_ptr: *const u8,
    json_len: usize,
    max_bytes: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |_rt| {
            let spec = read_utf8(schema_spec_ptr, schema_spec_len)
                .map_err(|st| (st, "invalid schema_spec"))?;
            let name = read_utf8(schema_name_ptr, schema_name_len)
                .map_err(|st| (st, "invalid schema_name"))?;
            let payload = read_bytes(json_ptr, json_len)
                .map_err(|st| (st, "invalid json input"))?;
            let decoded = effect_data::schema_binary_roundtrip(&SchemaBinaryRequest {
                schema_spec_json: spec,
                schema_name: name,
                schema_version,
                payload,
                max_bytes,
            })?;
            write_out_bytes(&decoded, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "schema_binary_roundtrip output underbudget"))
        })
    }
}

/// Encode a canonical stable primary key via regional `PreparedKeyPool` / `StableKey`.
///
/// `seg_kinds[i]`: `0=Text`, `1=Binary`, `2=Unsigned`.
///
/// # Safety
/// `runtime`, domain/namespace slices, segment arrays (`seg_count`), and output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_primary_key_encode(
    runtime: *mut MandrillRuntime,
    domain_ptr: *const u8,
    domain_len: usize,
    namespace_ptr: *const u8,
    namespace_len: usize,
    seg_kinds: *const u32,
    seg_slices: *const MandrillBorrowedSlice,
    seg_u64s: *const u64,
    seg_count: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let domain = read_utf8(domain_ptr, domain_len)
                .map_err(|st| (st, "invalid primary key domain"))?;
            let namespace = read_utf8(namespace_ptr, namespace_len)
                .map_err(|st| (st, "invalid primary key namespace"))?;
            let owned = read_key_segments(seg_kinds, seg_slices, seg_u64s, seg_count)?;
            let refs: Vec<KeySegmentRef<'_>> = owned
                .iter()
                .map(|s| match s {
                    OwnedKeySegment::Text(t) => KeySegmentRef::Text(t.as_str()),
                    OwnedKeySegment::Binary(b) => KeySegmentRef::Binary(b.as_slice()),
                    OwnedKeySegment::Unsigned(u) => KeySegmentRef::Unsigned(*u),
                })
                .collect();
            let alloc = crate::memory::clone_region_alloc(
                &rt.effect_ops.alloc,
                "primary key encode allocator clone refused",
            )?;
            let encoded = effect_data::primary_key_encode(
                alloc,
                domain,
                namespace,
                &refs,
            )?;
            write_out_bytes(&encoded, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "primary_key_encode output underbudget"))
        })
    }
}

/// Validate encoded primary-key bytes against `domain_tag` via `StableKey::from_encoded`.
///
/// # Safety
/// `runtime`, domain slice, and encoded bytes slice must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_primary_key_validate(
    runtime: *mut MandrillRuntime,
    domain_ptr: *const u8,
    domain_len: usize,
    encoded_ptr: *const u8,
    encoded_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |_rt| {
            let domain = read_utf8(domain_ptr, domain_len)
                .map_err(|st| (st, "invalid primary key domain"))?;
            let encoded = read_bytes(encoded_ptr, encoded_len)
                .map_err(|st| (st, "invalid primary key bytes"))?;
            effect_data::primary_key_validate(domain, encoded)
        })
    }
}

/// Submit an outbound HTTP request through `effect_otel::PropagatingTransport` wrapping
/// `effect::http::HttpTransport` (pluggable CL/`EventRing` or loopback `rt.server` settlement).
///
/// # Safety
/// `runtime` and `req` (plus its header and body slices) must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_http_client_submit(
    runtime: *mut MandrillRuntime,
    op_id: u64,
    req: *const MandrillHttpClientRequest,
    max_response_bytes: usize,
) -> i32 {
    // SAFETY: `runtime` and `req` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            if req.is_null() {
                return Err((MandrillStatus::InvalidArg, "null http client request"));
            }
            let raw = &*req;
            let method = read_slice_utf8(raw.method)
                .map_err(|st| (st, "invalid UTF-8 http client method"))?;
            let url =
                read_slice_utf8(raw.url).map_err(|st| (st, "invalid UTF-8 http client url"))?;
            let header_count = usize::try_from(raw.header_count)
                .map_err(|_| (MandrillStatus::InvalidArg, "header_count overflow"))?;
            let owned_headers = read_header_pairs_utf8(raw.headers_ptr, header_count)?;
            let header_refs: Vec<(&str, &str)> = owned_headers
                .iter()
                .map(|(k, v)| (k.as_str(), v.as_str()))
                .collect();
            let body = read_slice(raw.body).map_err(|st| (st, "invalid http client body"))?;
            rt.effect_transport.http_client_submit(
                rt,
                op_id,
                &HttpClientRequestSpec {
                    method,
                    url,
                    headers: &header_refs,
                    body,
                    timeout_ms: raw.timeout_ms,
                    max_response_bytes,
                },
            )
        })
    }
}

/// Take a completed outbound `HttpTransport` response via non-destructive two-phase sizing.
///
/// # Safety
/// `runtime`, `out_status`, and header/body output buffers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_http_client_take_response(
    runtime: *mut MandrillRuntime,
    handle_id: u64,
    out_status: *mut u16,
    out_headers_ptr: *mut u8,
    out_headers_cap: usize,
    out_headers_len: *mut usize,
    out_body_ptr: *mut u8,
    out_body_cap: usize,
    out_body_len: *mut usize,
) -> i32 {
    // SAFETY: `runtime` and output buffers guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            let (status_code, headers_text, body_bytes) =
                rt.effect_transport.http_client_take_response(handle_id)?;
            write_out_scalar(out_status, status_code)
                .map_err(|st| (st, "null out_status pointer"))?;
            let h_res = write_out_bytes(
                headers_text.as_bytes(),
                out_headers_ptr,
                out_headers_cap,
                out_headers_len,
            );
            let b_res = write_out_bytes(&body_bytes, out_body_ptr, out_body_cap, out_body_len);
            h_res.map_err(|st| (st, "http_client headers output buffer underbudget"))?;
            b_res.map_err(|st| (st, "http_client body output buffer underbudget"))?;
            Ok(())
        })
    }
}

/// Release a completed outbound `HttpTransport` response handle.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_http_client_release(
    runtime: *mut MandrillRuntime,
    handle_id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |rt| {
            rt.effect_transport.http_client_release(handle_id)
        })
    }
}

// ===========================================================================
// `crates/effect_tokio`: PreparedTokioClock & TokioBlocking
// ===========================================================================

/// Query monotonic nanoseconds elapsed on `PreparedTokioClock`.
///
/// # Safety
/// `runtime` and `out_ns` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_tokio_clock_now_ns(
    runtime: *mut MandrillRuntime,
    out_ns: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Tokio, |rt| {
            write_out_scalar(out_ns, tokio_ops::clock_now_ns(rt))
                .map_err(|st| (st, "null out_ns pointer"))
        })
    }
}

/// Query wall-clock UTC time in Unix epoch milliseconds via `effect::UtcMillis`.
///
/// # Safety
/// `runtime` and `out_utc_ms` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_tokio_clock_utc_ms(
    runtime: *mut MandrillRuntime,
    out_utc_ms: *mut i64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Tokio, |rt| {
            write_out_scalar(out_utc_ms, tokio_ops::clock_utc_ms(rt))
                .map_err(|st| (st, "null out_utc_ms pointer"))
        })
    }
}

/// Submit an async `PreparedTokioClock` timer (ms) completing on `EventRing` as `TimerFired`.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_tokio_submit_timer(
    runtime: *mut MandrillRuntime,
    op_id: u64,
    delay_ms: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Tokio, |rt| {
            tokio_ops::submit_timer(rt, op_id, delay_ms)
        })
    }
}

/// Submit an async `PreparedTokioClock` timer (ns) completing on `EventRing` as `TimerFired`.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_tokio_submit_timer_ns(
    runtime: *mut MandrillRuntime,
    op_id: u64,
    delay_ns: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Tokio, |rt| {
            tokio_ops::submit_timer_ns(rt, op_id, delay_ns)
        })
    }
}

/// Create a `PreparedTokioDeadline` `delay_ns` from now bound to this runtime's time domain.
///
/// # Safety
/// `runtime` and `out_deadline_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_tokio_deadline_after_ns(
    runtime: *mut MandrillRuntime,
    delay_ns: u64,
    out_deadline_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Tokio, |rt| {
            let id = tokio_ops::deadline_after_ns(rt, delay_ns)?;
            write_out_scalar(out_deadline_id, id)
                .map_err(|st| (st, "null out_deadline_id pointer"))
        })
    }
}

/// Query whether `deadline_id` has elapsed (`0 = false`, `1 = true`).
///
/// # Safety
/// `runtime` and `out_elapsed` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_tokio_deadline_has_elapsed(
    runtime: *mut MandrillRuntime,
    deadline_id: u64,
    out_elapsed: *mut u32,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Tokio, |rt| {
            let elapsed = tokio_ops::deadline_has_elapsed(rt, deadline_id)?;
            write_out_scalar(out_elapsed, u32::from(elapsed))
                .map_err(|st| (st, "null out_elapsed pointer"))
        })
    }
}

/// Release a `PreparedTokioDeadline` handle.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_tokio_deadline_release(
    runtime: *mut MandrillRuntime,
    deadline_id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Tokio, |rt| {
            tokio_ops::deadline_release(rt, deadline_id)
        })
    }
}

/// Submit a regional `PreparedTokioClock` timer sleeping until `deadline_id`.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_tokio_submit_sleep_until(
    runtime: *mut MandrillRuntime,
    op_id: u64,
    deadline_id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Tokio, |rt| {
            tokio_ops::submit_sleep_until(rt, op_id, deadline_id)
        })
    }
}

/// Install or set `effect::TestWallClock` at `epoch_ms`.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_tokio_test_wall_clock_set_ms(
    runtime: *mut MandrillRuntime,
    epoch_ms: i64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Tokio, |rt| {
            tokio_ops::test_wall_clock_set_ms(rt, epoch_ms);
            Ok(())
        })
    }
}

/// Advance installed `effect::TestWallClock` by `delta_ms` and return the new epoch ms.
///
/// # Safety
/// `runtime` and `out_epoch_ms` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_tokio_test_wall_clock_advance_ms(
    runtime: *mut MandrillRuntime,
    delta_ms: u64,
    out_epoch_ms: *mut i64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Tokio, |rt| {
            let next = tokio_ops::test_wall_clock_advance_ms(rt, delta_ms)?;
            write_out_scalar(out_epoch_ms, next).map_err(|st| (st, "null out_epoch_ms pointer"))
        })
    }
}

/// Clear any installed `effect::TestWallClock`, restoring real UTC wall time.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_tokio_test_wall_clock_clear(
    runtime: *mut MandrillRuntime,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Tokio, |rt| {
            tokio_ops::test_wall_clock_clear(rt);
            Ok(())
        })
    }
}

/// Create a regional deterministic `effect::PreparedTestClock`.
///
/// # Safety
/// `runtime` and `out_clock_id` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_tokio_test_clock_create(
    runtime: *mut MandrillRuntime,
    initial_ns: u64,
    timers: u32,
    advances: u32,
    out_clock_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Tokio, |rt| {
            let id = tokio_ops::test_clock_create(rt, initial_ns, timers, advances)?;
            write_out_scalar(out_clock_id, id).map_err(|st| (st, "null out_clock_id pointer"))
        })
    }
}

/// Query current virtual nanoseconds of `PreparedTestClock` `clock_id`.
///
/// # Safety
/// `runtime` and `out_ns` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_tokio_test_clock_now_ns(
    runtime: *mut MandrillRuntime,
    clock_id: u64,
    out_ns: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Tokio, |rt| {
            let ns = tokio_ops::test_clock_now_ns(rt, clock_id)?;
            write_out_scalar(out_ns, ns).map_err(|st| (st, "null out_ns pointer"))
        })
    }
}

/// Query pending timer count on `PreparedTestClock` `clock_id`.
///
/// # Safety
/// `runtime` and `out_pending` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_tokio_test_clock_pending(
    runtime: *mut MandrillRuntime,
    clock_id: u64,
    out_pending: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Tokio, |rt| {
            let pending = tokio_ops::test_clock_pending(rt, clock_id)?;
            write_out_scalar(out_pending, pending).map_err(|st| (st, "null out_pending pointer"))
        })
    }
}

/// Advance `PreparedTestClock` `clock_id` by `delta_ns` and write new virtual time to `out_ns`.
///
/// # Safety
/// `runtime` and `out_ns` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_tokio_test_clock_advance_ns(
    runtime: *mut MandrillRuntime,
    clock_id: u64,
    delta_ns: u64,
    out_ns: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Tokio, |rt| {
            let ns = tokio_ops::test_clock_advance_ns(rt, clock_id, delta_ns)?;
            write_out_scalar(out_ns, ns).map_err(|st| (st, "null out_ns pointer"))
        })
    }
}

/// Register a virtual sleep on `PreparedTestClock` completing as `TimerFired` on `EventRing`.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_tokio_test_clock_submit_sleep_ns(
    runtime: *mut MandrillRuntime,
    clock_id: u64,
    op_id: u64,
    delay_ns: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Tokio, |rt| {
            tokio_ops::test_clock_submit_sleep_ns(rt, clock_id, op_id, delay_ns)
        })
    }
}

/// Destroy a `PreparedTestClock` handle and release its sealed backing.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_tokio_test_clock_destroy(
    runtime: *mut MandrillRuntime,
    clock_id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Tokio, |rt| {
            tokio_ops::test_clock_destroy(rt, clock_id)
        })
    }
}

/// Query currently active admitted tasks on `TokioTasks`.
///
/// # Safety
/// `runtime` and `out_active` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_tokio_tasks_active(
    runtime: *mut MandrillRuntime,
    out_active: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Tokio, |rt| {
            write_out_scalar(out_active, tokio_ops::tasks_active(rt))
                .map_err(|st| (st, "null out_active pointer"))
        })
    }
}

/// Query currently active admitted jobs on `TokioBlocking`.
///
/// # Safety
/// `runtime` and `out_active` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_tokio_blocking_active(
    runtime: *mut MandrillRuntime,
    out_active: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Tokio, |rt| {
            write_out_scalar(out_active, tokio_ops::blocking_active(rt))
                .map_err(|st| (st, "null out_active pointer"))
        })
    }
}

/// Submit a bounded, cancel-aware `TokioBlocking` file read completing as `BlockingOpComplete`.
///
/// # Safety
/// `runtime` and path slice must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_tokio_submit_blocking_file_read(
    runtime: *mut MandrillRuntime,
    op_id: u64,
    path_ptr: *const u8,
    path_len: usize,
    max_bytes: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Tokio, |rt| {
            let path = read_utf8(path_ptr, path_len).map_err(|st| (st, "invalid file path"))?;
            tokio_ops::submit_blocking_file_read(rt, op_id, path, max_bytes)
        })
    }
}

/// Submit a cancel-aware atomic file write (temp file + fsync + rename) via `TokioBlocking`.
///
/// # Safety
/// `runtime`, path slice, and data slice must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_tokio_submit_blocking_file_write_atomic(
    runtime: *mut MandrillRuntime,
    op_id: u64,
    path_ptr: *const u8,
    path_len: usize,
    data_ptr: *const u8,
    data_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Tokio, |rt| {
            let path = read_utf8(path_ptr, path_len).map_err(|st| (st, "invalid file path"))?;
            let data = read_bytes(data_ptr, data_len).map_err(|st| (st, "invalid file data"))?;
            tokio_ops::submit_blocking_file_write_atomic(rt, op_id, path, data)
        })
    }
}

/// Submit a cancel-aware file metadata query via `TokioBlocking`.
///
/// # Safety
/// `runtime` and path slice must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_tokio_submit_blocking_file_metadata(
    runtime: *mut MandrillRuntime,
    op_id: u64,
    path_ptr: *const u8,
    path_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Tokio, |rt| {
            let path = read_utf8(path_ptr, path_len).map_err(|st| (st, "invalid file path"))?;
            tokio_ops::submit_blocking_file_metadata(rt, op_id, path)
        })
    }
}

// ===========================================================================
// `crates/effect_rayon`: RayonCpu parallel CPU jobs
// ===========================================================================

/// Query configured `RayonCpu` worker thread count (`0` when disabled).
///
/// # Safety
/// `runtime` and `out_workers` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_rayon_worker_count(
    runtime: *mut MandrillRuntime,
    out_workers: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Rayon, |rt| {
            write_out_scalar(out_workers, rayon_ops::worker_count(rt))
                .map_err(|st| (st, "null out_workers pointer"))
        })
    }
}

/// Query currently active jobs admitted to `RayonCpu`.
///
/// # Safety
/// `runtime` and `out_active` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_rayon_active(
    runtime: *mut MandrillRuntime,
    out_active: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Rayon, |rt| {
            write_out_scalar(out_active, rayon_ops::active(rt))
                .map_err(|st| (st, "null out_active pointer"))
        })
    }
}

/// Submit a parallel CPU job (`Sha256`, `ZstdCompress`, `ZstdDecompress`) via `RayonCpu`.
///
/// # Safety
/// `runtime` and input byte slice must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_rayon_submit_job(
    runtime: *mut MandrillRuntime,
    op_id: u64,
    job_kind: u32,
    input_ptr: *const u8,
    input_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Rayon, |rt| {
            let input = read_bytes(input_ptr, input_len).map_err(|st| (st, "invalid input slice"))?;
            rayon_ops::submit_job(rt, op_id, job_kind, input)
        })
    }
}

/// Submit a Zstd compression job with explicit level (`-7..=22`) and optional dictionary.
///
/// # Safety
/// `runtime`, input slice, and dictionary slice must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_rayon_submit_zstd_compress_ex(
    runtime: *mut MandrillRuntime,
    op_id: u64,
    input_ptr: *const u8,
    input_len: usize,
    level: i32,
    dict_ptr: *const u8,
    dict_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Rayon, |rt| {
            let input = read_bytes(input_ptr, input_len).map_err(|st| (st, "invalid input slice"))?;
            let dict = read_bytes(dict_ptr, dict_len).map_err(|st| (st, "invalid dict slice"))?;
            rayon_ops::submit_zstd_compress_ex(rt, op_id, input, level, dict)
        })
    }
}

/// Submit a bounded Zstd decompression job with strict `max_output_bytes` and optional dictionary.
///
/// # Safety
/// `runtime`, input slice, and dictionary slice must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_rayon_submit_zstd_decompress_ex(
    runtime: *mut MandrillRuntime,
    op_id: u64,
    input_ptr: *const u8,
    input_len: usize,
    max_output_bytes: usize,
    dict_ptr: *const u8,
    dict_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Rayon, |rt| {
            let input = read_bytes(input_ptr, input_len).map_err(|st| (st, "invalid input slice"))?;
            let dict = read_bytes(dict_ptr, dict_len).map_err(|st| (st, "invalid dict slice"))?;
            rayon_ops::submit_zstd_decompress_ex(rt, op_id, input, max_output_bytes, dict)
        })
    }
}

/// Submit a parallel SHA-256 hash batch over multiple slices via `RayonCpu`.
///
/// # Safety
/// `runtime` and `slices_ptr..slice_count` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_rayon_submit_hash_batch(
    runtime: *mut MandrillRuntime,
    op_id: u64,
    slices_ptr: *const MandrillBorrowedSlice,
    slice_count: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Rayon, |rt| {
            let items = read_borrowed_items(slices_ptr, slice_count)?;
            rayon_ops::submit_hash_batch(rt, op_id, items)
        })
    }
}

/// Submit a parallel Zstd compression batch over multiple slices via `RayonCpu`.
///
/// # Safety
/// `runtime` and `slices_ptr..slice_count` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_rayon_submit_compress_batch(
    runtime: *mut MandrillRuntime,
    op_id: u64,
    slices_ptr: *const MandrillBorrowedSlice,
    slice_count: usize,
    level: i32,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Rayon, |rt| {
            let items = read_borrowed_items(slices_ptr, slice_count)?;
            rayon_ops::submit_compress_batch(rt, op_id, items, level)
        })
    }
}

/// Run a single fixed-worker regional CPU job through `effect_rayon::RayonCpu::prepare`.
///
/// # Safety
/// `runtime` and `out_result` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_rayon_prepared_run(
    runtime: *mut MandrillRuntime,
    input: u64,
    out_result: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Rayon, |rt| {
            let val = rayon_ops::prepared_rayon_run(rt, input)?;
            write_out_scalar(out_result, val).map_err(|st| (st, "null out_result pointer"))
        })
    }
}

unsafe fn read_borrowed_items(
    slices_ptr: *const MandrillBorrowedSlice,
    slice_count: usize,
) -> crate::ffi::BridgeResult<Vec<Vec<u8>>> {
    let mut items = Vec::with_capacity(slice_count);
    if slice_count > 0 {
        if slices_ptr.is_null() {
            return Err((MandrillStatus::InvalidArg, "null slices_ptr in batch"));
        }
        // SAFETY: caller guarantees `slices_ptr` points to `slice_count` initialized descriptors.
        let raw_slices = unsafe { core::slice::from_raw_parts(slices_ptr, slice_count) };
        for &sl in raw_slices {
            // SAFETY: caller guarantees each slice descriptor is valid for reads.
            let bytes = unsafe { read_slice(sl) }.map_err(|st| (st, "invalid batch slice"))?;
            items.push(bytes.to_vec());
        }
    }
    Ok(items)
}

unsafe fn read_borrowed_utf8_items(
    slices_ptr: *const MandrillBorrowedSlice,
    slice_count: usize,
) -> crate::ffi::BridgeResult<Vec<String>> {
    let mut items = Vec::with_capacity(slice_count);
    if slice_count > 0 {
        if slices_ptr.is_null() {
            return Err((MandrillStatus::InvalidArg, "null UTF-8 slices_ptr"));
        }
        // SAFETY: caller guarantees `slices_ptr` points to `slice_count` initialized descriptors.
        let raw_slices = unsafe { core::slice::from_raw_parts(slices_ptr, slice_count) };
        for &sl in raw_slices {
            // SAFETY: caller guarantees each slice descriptor is valid for reads.
            let text = unsafe { read_slice_utf8(sl) }.map_err(|st| (st, "invalid UTF-8 slice"))?;
            items.push(text.to_owned());
        }
    }
    Ok(items)
}

unsafe fn read_header_pairs_utf8(
    pairs_ptr: *const MandrillHeaderPair,
    pair_count: usize,
) -> crate::ffi::BridgeResult<Vec<(String, String)>> {
    let mut out = Vec::with_capacity(pair_count);
    if pair_count > 0 {
        if pairs_ptr.is_null() {
            return Err((MandrillStatus::InvalidArg, "null label_pairs pointer"));
        }
        // SAFETY: caller guarantees `pairs_ptr` points to `pair_count` initialized descriptors.
        let pairs = unsafe { core::slice::from_raw_parts(pairs_ptr, pair_count) };
        for &pair in pairs {
            // SAFETY: caller guarantees pair name/value slices are valid for reads.
            let k = unsafe { read_slice_utf8(pair.name) }
                .map_err(|st| (st, "invalid UTF-8 label name"))?;
            // SAFETY: caller guarantees pair value slice is valid for reads.
            let v = unsafe { read_slice_utf8(pair.value) }
                .map_err(|st| (st, "invalid UTF-8 label value"))?;
            out.push((k.to_owned(), v.to_owned()));
        }
    }
    Ok(out)
}

enum OwnedKeySegment {
    Text(String),
    Binary(Vec<u8>),
    Unsigned(u64),
}

unsafe fn read_key_segments(
    seg_kinds: *const u32,
    seg_slices: *const MandrillBorrowedSlice,
    seg_u64s: *const u64,
    seg_count: usize,
) -> crate::ffi::BridgeResult<Vec<OwnedKeySegment>> {
    let mut out = Vec::with_capacity(seg_count);
    if seg_count == 0 {
        return Ok(out);
    }
    if seg_kinds.is_null() {
        return Err((MandrillStatus::InvalidArg, "null seg_kinds pointer"));
    }
    // SAFETY: caller guarantees `seg_kinds` has `seg_count` readable entries.
    let kinds = unsafe { core::slice::from_raw_parts(seg_kinds, seg_count) };
    for (idx, &kind) in kinds.iter().enumerate() {
        match kind {
            0 => {
                if seg_slices.is_null() {
                    return Err((MandrillStatus::InvalidArg, "null seg_slices for Text segment"));
                }
                // SAFETY: caller guarantees `seg_slices` has `seg_count` entries.
                let slice = unsafe { *seg_slices.add(idx) };
                // SAFETY: slice descriptor validated by caller.
                let s = unsafe { read_slice_utf8(slice) }
                    .map_err(|st| (st, "invalid UTF-8 key text segment"))?;
                out.push(OwnedKeySegment::Text(s.to_owned()));
            }
            1 => {
                if seg_slices.is_null() {
                    return Err((
                        MandrillStatus::InvalidArg,
                        "null seg_slices for Binary segment",
                    ));
                }
                // SAFETY: caller guarantees `seg_slices` has `seg_count` entries.
                let slice = unsafe { *seg_slices.add(idx) };
                // SAFETY: slice descriptor validated by caller.
                let b = unsafe { read_slice(slice) }
                    .map_err(|st| (st, "invalid binary key segment"))?;
                out.push(OwnedKeySegment::Binary(b.to_vec()));
            }
            2 => {
                if seg_u64s.is_null() {
                    return Err((
                        MandrillStatus::InvalidArg,
                        "null seg_u64s for Unsigned segment",
                    ));
                }
                // SAFETY: caller guarantees `seg_u64s` has `seg_count` entries.
                let val = unsafe { *seg_u64s.add(idx) };
                out.push(OwnedKeySegment::Unsigned(val));
            }
            _ => return Err((MandrillStatus::InvalidArg, "invalid primary key segment kind")),
        }
    }
    Ok(out)
}

/// Read a completed `RayonCpu` payload from `RegionalByteStore` by `handle_id`.
///
/// # Safety
/// `runtime` and output buffer pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_rayon_read_result(
    runtime: *mut MandrillRuntime,
    handle_id: u64,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Rayon, |rt| {
            let copy = rt.env.payloads.with_bytes(handle_id, |bytes| {
                write_out_bytes(bytes, out_ptr, out_cap, out_len)
            });
            match copy {
                Some(Ok(())) => Ok(()),
                Some(Err(st)) => Err((st, "rayon_read_result output buffer underbudget")),
                None => Err((MandrillStatus::NotFound, "rayon result handle not found")),
            }
        })
    }
}
