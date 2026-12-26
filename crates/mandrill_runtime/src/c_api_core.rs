//! Thin C-ABI exports for `crates/effect`, `crates/effect_tokio`, and `crates/effect_rayon`
//! matching `cl/mandrill_ffi/{effect-ops,tokio,rayon}.lisp` 1-for-1.

use crate::abi::{
    MandrillBorrowedSlice, MandrillHttpClientRequest, MandrillRuntime, MandrillStatus,
    MandrillSubsystem,
};
use crate::effect_ops::{
    EffectOpsState, finite_gauge_value, finite_histogram_value, parse_json_to_tlv,
};
use crate::ffi::{
    read_bytes, read_slice, read_utf8, run_ffi, run_ffi_rt, write_out_bytes, write_out_scalar,
    write_out_str,
};
use crate::{rayon_ops, tokio_ops};
use effect::{MetricKind, MetricValue};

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
            rt.effect_ops.cache_configure(rt, max_entries, max_total_bytes)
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
            let formatted = format!("{value}");
            rt.effect_ops.json_writer_mutate(writer_id, |w| {
                w.property(key)?;
                w.number(&formatted)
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

/// Strictly parse JSON via `effect::schema::internal::parser::parse_json` into compact TLV.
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

/// Outbound HTTP client submit — reports `SubsystemDisabled` until a concrete `effect::HttpTransport`
/// crate exists in `crates/effect*` (never reimplemented with raw `TcpStream` + `hyper`).
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_http_client_submit(
    runtime: *mut MandrillRuntime,
    _op_id: u64,
    _req: *const MandrillHttpClientRequest,
    _max_response_bytes: usize,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |_rt| {
            Err((
                MandrillStatus::SubsystemDisabled,
                "no concrete effect::HttpTransport configured in crates/effect*",
            ))
        })
    }
}

/// Outbound HTTP client `take_response` — reports `SubsystemDisabled`.
///
/// # Safety
/// `runtime` must be live.
#[allow(clippy::too_many_arguments)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_http_client_take_response(
    runtime: *mut MandrillRuntime,
    _handle_id: u64,
    _out_status: *mut u16,
    _out_headers_ptr: *mut u8,
    _out_headers_cap: usize,
    _out_headers_len: *mut usize,
    _out_body_ptr: *mut u8,
    _out_body_cap: usize,
    _out_body_len: *mut usize,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |_rt| {
            Err((
                MandrillStatus::SubsystemDisabled,
                "no concrete effect::HttpTransport configured in crates/effect*",
            ))
        })
    }
}

/// Outbound HTTP client release — reports `SubsystemDisabled`.
///
/// # Safety
/// `runtime` must be live.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_effect_http_client_release(
    runtime: *mut MandrillRuntime,
    _handle_id: u64,
) -> i32 {
    // SAFETY: `runtime` validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::EffectCore, |_rt| {
            Err((
                MandrillStatus::SubsystemDisabled,
                "no concrete effect::HttpTransport configured in crates/effect*",
            ))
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
        run_ffi_rt(runtime, MandrillSubsystem::Tokio, |_rt| {
            write_out_scalar(out_utc_ms, tokio_ops::clock_utc_ms())
                .map_err(|st| (st, "null out_utc_ms pointer"))
        })
    }
}

/// Submit an async `PreparedTokioClock` timer completing on `EventRing` as `TimerFired`.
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

/// Submit a bounded `TokioBlocking` file read completing as `BlockingOpComplete`.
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

// ===========================================================================
// `crates/effect_rayon`: RayonCpu parallel CPU jobs
// ===========================================================================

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
            let mut items = Vec::with_capacity(slice_count);
            if slice_count > 0 {
                if slices_ptr.is_null() {
                    return Err((MandrillStatus::InvalidArg, "null slices_ptr in hash batch"));
                }
                let raw_slices = core::slice::from_raw_parts(slices_ptr, slice_count);
                for &sl in raw_slices {
                    let bytes = read_slice(sl).map_err(|st| (st, "invalid batch slice"))?;
                    items.push(bytes.to_vec());
                }
            }
            rayon_ops::submit_hash_batch(rt, op_id, items)
        })
    }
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
