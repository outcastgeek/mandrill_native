//! Thin C-ABI exports for `crates/effect_otel` + `crates/effect_tracing` + `EventRing`
//! inflight observability, preserving all 13 original symbols plus the 7 Phase R8 additions.

use crate::abi::{MandrillOtelSpanSpec, MandrillRuntime, MandrillStatus, MandrillSubsystem};
use crate::ffi::{read_bytes, read_utf8, run_ffi_rt, write_out_scalar, write_out_str};
use crate::otel::OtelRuntimeConfig;

/// Start a W3C `TraceContext` span via `effect_tracing` + `effect_otel`.
///
/// # Safety
/// `runtime`, `spec`, and output pointers must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_otel_span_start(
    runtime: *mut MandrillRuntime,
    spec: *const MandrillOtelSpanSpec,
    out_span_handle: *mut u64,
    out_trace_id_hi: *mut u64,
    out_trace_id_lo: *mut u64,
    out_span_id: *mut u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Telemetry, |rt| {
            if spec.is_null() {
                return Err((MandrillStatus::InvalidArg, "null MandrillOtelSpanSpec"));
            }
            let s = &*spec;
            let name = read_utf8(s.name.data, s.name.length)
                .map_err(|st| (st, "invalid span name"))?;
            let tp = read_utf8(s.traceparent.data, s.traceparent.length)
                .map_err(|st| (st, "invalid traceparent"))?;
            let (handle, hi, lo, sid) =
                rt.otel.span_start(name, tp, s.span_kind, s.log_level)?;
            write_out_scalar(out_span_handle, handle).map_err(|st| (st, "null out_span_handle"))?;
            if !out_trace_id_hi.is_null() {
                out_trace_id_hi.write(hi);
            }
            if !out_trace_id_lo.is_null() {
                out_trace_id_lo.write(lo);
            }
            if !out_span_id.is_null() {
                out_span_id.write(sid);
            }
            Ok(())
        })
    }
}

/// Set a string attribute on a live span.
///
/// # Safety
/// All pointers and slice lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_otel_span_set_attr(
    runtime: *mut MandrillRuntime,
    span_handle: u64,
    key_ptr: *const u8,
    key_len: usize,
    val_ptr: *const u8,
    val_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Telemetry, |rt| {
            let key = read_utf8(key_ptr, key_len).map_err(|st| (st, "invalid attr key"))?;
            let val = read_utf8(val_ptr, val_len).map_err(|st| (st, "invalid attr value"))?;
            rt.otel.span_set_attr(span_handle, key, val)
        })
    }
}

/// Set a typed attribute (`0=string, 1=bool, 2=i64, 3=f64`) on a live span.
///
/// # Safety
/// All pointers and slice lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_otel_span_set_attr_typed(
    runtime: *mut MandrillRuntime,
    span_handle: u64,
    key_ptr: *const u8,
    key_len: usize,
    kind: u32,
    i64_val: i64,
    f64_val: f64,
    str_ptr: *const u8,
    str_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Telemetry, |rt| {
            let key = read_utf8(key_ptr, key_len).map_err(|st| (st, "invalid attr key"))?;
            let str_val = if kind == 0 {
                read_utf8(str_ptr, str_len).map_err(|st| (st, "invalid attr string value"))?
            } else {
                ""
            };
            rt.otel
                .span_set_attr_typed(span_handle, key, kind, i64_val, f64_val, str_val)
        })
    }
}

/// Set explicit OpenTelemetry `Status` (`is_error == 0 => Ok`, otherwise `Error(msg)`) on a live span.
///
/// # Safety
/// All pointers and slice lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_otel_span_set_status(
    runtime: *mut MandrillRuntime,
    span_handle: u64,
    is_error: u32,
    msg_ptr: *const u8,
    msg_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Telemetry, |rt| {
            let msg = read_utf8(msg_ptr, msg_len).map_err(|st| (st, "invalid status message"))?;
            rt.otel.span_set_status(span_handle, is_error, msg)
        })
    }
}

/// Record a named event on a live span.
///
/// # Safety
/// `runtime` and `name_ptr..name_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_otel_span_add_event(
    runtime: *mut MandrillRuntime,
    span_handle: u64,
    name_ptr: *const u8,
    name_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Telemetry, |rt| {
            let name = read_utf8(name_ptr, name_len).map_err(|st| (st, "invalid event name"))?;
            rt.otel.span_add_event(span_handle, name)
        })
    }
}

/// Attach a W3C distributed span `Link` parsed from `linked_tp` onto a live span.
///
/// # Safety
/// `runtime` and `linked_tp_ptr..linked_tp_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_otel_span_add_link(
    runtime: *mut MandrillRuntime,
    span_handle: u64,
    linked_tp_ptr: *const u8,
    linked_tp_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Telemetry, |rt| {
            let tp = read_utf8(linked_tp_ptr, linked_tp_len)
                .map_err(|st| (st, "invalid linked traceparent"))?;
            rt.otel.span_add_link(span_handle, tp)
        })
    }
}

/// Format the canonical 55-byte W3C `traceparent` for a live span.
///
/// # Safety
/// `runtime` and output buffer must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_otel_span_traceparent(
    runtime: *mut MandrillRuntime,
    span_handle: u64,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Telemetry, |rt| {
            let tp = rt.otel.span_traceparent(span_handle)?;
            write_out_str(&tp, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "traceparent output underbudget"))
        })
    }
}

/// End a live span with `status_code`.
///
/// # Safety
/// `runtime` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_otel_span_end(
    runtime: *mut MandrillRuntime,
    span_handle: u64,
    status_code: i32,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Telemetry, |rt| {
            rt.otel.span_end(span_handle, status_code)
        })
    }
}

/// Submit an async framed `OTel` flush onto `EventRing`.
///
/// # Safety
/// `runtime` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_otel_submit_flush(
    runtime: *mut MandrillRuntime,
    op_id: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Telemetry, |rt| {
            rt.otel.submit_flush(op_id)
        })
    }
}

/// Emit a trace-correlated structured log record.
///
/// # Safety
/// All pointers and slice lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_otel_log_emit(
    runtime: *mut MandrillRuntime,
    level: u32,
    target_ptr: *const u8,
    target_len: usize,
    msg_ptr: *const u8,
    msg_len: usize,
    trace_id_hi: u64,
    trace_id_lo: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Telemetry, |rt| {
            let target = read_utf8(target_ptr, target_len).map_err(|st| (st, "invalid target"))?;
            let msg = read_utf8(msg_ptr, msg_len).map_err(|st| (st, "invalid message"))?;
            rt.otel.log_emit(level, target, msg, trace_id_hi, trace_id_lo)
        })
    }
}

/// Validate a W3C Trace Context Level 1 `traceparent` header (stateless).
///
/// # Safety
/// All pointers and lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_otel_validate_traceparent(
    raw_ptr: *const u8,
    raw_len: usize,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        let Ok(raw) = read_utf8(raw_ptr, raw_len) else {
            return MandrillStatus::InvalidArg.as_i32();
        };
        let canonical = match crate::otel::validate_traceparent(raw) {
            Ok(c) => c,
            Err(st) => return st.as_i32(),
        };
        match write_out_str(&canonical, out_ptr, out_cap, out_len) {
            Ok(()) => MandrillStatus::Ok.as_i32(),
            Err(st) => st.as_i32(),
        }
    }
}

/// Record a monotonic counter delta in `OtelMetricRecorder` and `effect::MemoryMetricRecorder`.
///
/// # Safety
/// `runtime` and `name_ptr..name_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_otel_record_counter(
    runtime: *mut MandrillRuntime,
    name_ptr: *const u8,
    name_len: usize,
    delta: u64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Telemetry, |rt| {
            let name = read_utf8(name_ptr, name_len).map_err(|st| (st, "invalid metric name"))?;
            rt.otel.record_counter(name, delta)
        })
    }
}

/// Record a latency histogram sample (ms) in `OtelMetricRecorder` and `effect::MemoryMetricRecorder`.
///
/// # Safety
/// `runtime` and `name_ptr..name_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_otel_record_latency_ms(
    runtime: *mut MandrillRuntime,
    name_ptr: *const u8,
    name_len: usize,
    duration_ms: f64,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Telemetry, |rt| {
            let name = read_utf8(name_ptr, name_len).map_err(|st| (st, "invalid metric name"))?;
            rt.otel.record_latency_ms(name, duration_ms)
        })
    }
}

/// Record a typed, labeled OpenTelemetry metric sample (`0=CounterU64, 1=UpDownI64, 2=GaugeI64,
/// 3=GaugeF64, 4=HistogramF64, 5=LatencyMs`; `latency_unit`: `0=ns, 1=us, 2=ms, 3=s`).
///
/// # Safety
/// All pointers and slice lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_otel_record_metric_labeled(
    runtime: *mut MandrillRuntime,
    name_ptr: *const u8,
    name_len: usize,
    kind: u32,
    latency_unit: u32,
    i64_val: i64,
    f64_val: f64,
    labels_ptr: *const u8,
    labels_len: usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Telemetry, |rt| {
            let name = read_utf8(name_ptr, name_len).map_err(|st| (st, "invalid metric name"))?;
            let labels =
                read_bytes(labels_ptr, labels_len).map_err(|st| (st, "invalid metric labels"))?;
            rt.otel
                .record_metric_labeled(name, kind, latency_unit, i64_val, f64_val, labels)
        })
    }
}

/// Read recent correlated diagnostic logs from the bounded log ring.
///
/// # Safety
/// `runtime` and output buffer must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_otel_read_recent_logs(
    runtime: *mut MandrillRuntime,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Telemetry, |rt| {
            let logs = rt.otel.read_recent_logs();
            write_out_str(&logs, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "recent logs output underbudget"))
        })
    }
}

/// Dynamically reload target=level tracing directives and `EventRing` trace/output flags.
///
/// # Safety
/// `runtime` and `filter_ptr..filter_len` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_otel_configure_tracing(
    runtime: *mut MandrillRuntime,
    filter_ptr: *const u8,
    filter_len: usize,
    flags: u32,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Telemetry, |rt| {
            let filter =
                read_utf8(filter_ptr, filter_len).map_err(|st| (st, "invalid filter directives"))?;
            rt.otel.configure_tracing(filter, flags)
        })
    }
}

/// Configure (or reconfigure) the full live OpenTelemetry runtime stack, exporter,
/// `LogRouting`, batch limits, `ShutdownPolicy`, and tracing directives.
///
/// # Safety
/// All pointers and slice lengths must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_otel_configure_runtime(
    runtime: *mut MandrillRuntime,
    service_ptr: *const u8,
    service_len: usize,
    filter_ptr: *const u8,
    filter_len: usize,
    otlp_endpoint_ptr: *const u8,
    otlp_endpoint_len: usize,
    log_routing: u32,
    exporter_kind: u32,
    shutdown_budget_ms: u64,
    batch_queue: u32,
    batch_size: u32,
    flags: u32,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Telemetry, |rt| {
            let service_name =
                read_utf8(service_ptr, service_len).map_err(|st| (st, "invalid service_name"))?;
            let filter_directives = read_utf8(filter_ptr, filter_len)
                .map_err(|st| (st, "invalid filter directives"))?;
            let otlp_endpoint = read_utf8(otlp_endpoint_ptr, otlp_endpoint_len)
                .map_err(|st| (st, "invalid otlp_endpoint"))?;
            let cfg = OtelRuntimeConfig {
                service_name: service_name.to_owned(),
                filter_directives: filter_directives.to_owned(),
                otlp_endpoint: otlp_endpoint.to_owned(),
                log_routing,
                exporter_kind,
                shutdown_budget_ms,
                batch_queue,
                batch_size,
                flags,
            };
            rt.otel.configure_runtime(&rt.memory, &cfg)
        })
    }
}

/// Snapshot exported OpenTelemetry batches, discard counters, active spans, and provider status
/// as structured JSON encoded via `effect::JsonWriter`.
///
/// # Safety
/// `runtime` and output buffer must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_otel_export_snapshot(
    runtime: *mut MandrillRuntime,
    out_ptr: *mut u8,
    out_cap: usize,
    out_len: *mut usize,
) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Telemetry, |rt| {
            let snapshot = rt.otel.export_snapshot()?;
            write_out_str(&snapshot, out_ptr, out_cap, out_len)
                .map_err(|st| (st, "otel export snapshot underbudget"))
        })
    }
}

/// Explicitly perform ordered `Logs -> Traces -> Metrics` teardown of live OpenTelemetry providers.
///
/// # Safety
/// `runtime` must be valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mandrill_otel_shutdown_providers(runtime: *mut MandrillRuntime) -> i32 {
    // SAFETY: pointer validity guaranteed by caller.
    unsafe {
        run_ffi_rt(runtime, MandrillSubsystem::Telemetry, |rt| {
            rt.otel.shutdown_providers()
        })
    }
}
