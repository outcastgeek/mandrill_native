//! Thin C-ABI exports for `crates/effect_tokio` (`PreparedTokioClock` & `TokioBlocking`).

use crate::abi::{MandrillEvent, MandrillEventKind, MandrillStatus};
use crate::ffi::{BridgeResult, map_memory_status};
use crate::runtime::{MandrillRuntimeEnv, MandrillRuntimeInner};
use effect::{Exit, UtcMillis, effect_future, effect_try_blocking};
use effect_tokio::PreparedTokioClockError;
use std::fs::File;
use std::io::Read as _;
use std::sync::Arc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

/// Elapsed monotonic nanoseconds from `PreparedTokioClock`.
#[must_use]
pub fn clock_now_ns(rt: &MandrillRuntimeInner) -> u64 {
    u64::try_from(rt.env.prepared_clock.now().as_nanos()).unwrap_or(u64::MAX)
}

/// Current UTC wall-clock time in signed Unix epoch milliseconds via `effect::UtcMillis`.
#[must_use]
pub fn clock_utc_ms() -> i64 {
    let truncated = match SystemTime::now().duration_since(UNIX_EPOCH) {
        Ok(d) => UNIX_EPOCH + Duration::from_millis(u64::try_from(d.as_millis()).unwrap_or(u64::MAX)),
        Err(e) => {
            let d = e.duration();
            UNIX_EPOCH
                .checked_sub(Duration::from_millis(u64::try_from(d.as_millis()).unwrap_or(0)))
                .unwrap_or(UNIX_EPOCH)
        }
    };
    UtcMillis::from_system_time(truncated).map_or(0, UtcMillis::value)
}

/// Schedule a regional `PreparedTokioClock` sleep completing on `EventRing` as `TimerFired`.
pub fn submit_timer(rt: &MandrillRuntimeInner, op_id: u64, delay_ms: u64) -> BridgeResult<()> {
    let sleep = rt
        .env
        .prepared_clock
        .reserve_sleep(Duration::from_millis(delay_ms))
        .map_err(|err| match err {
            PreparedTokioClockError::Memory(m) => {
                (map_memory_status(m), "PreparedTokioClock timer frame refused")
            }
            PreparedTokioClockError::Clock(_) => {
                (MandrillStatus::InvalidArg, "timer deadline overflow")
            }
        })?;
    let (trace_id_hi, trace_id_lo, _) = rt.env.current_trace_ids();
    let sleep_slot = Arc::new(effect::memory::MetadataLock::new(Some(sleep)));
    let program = effect_future! {
        exit_with_context;
        body: move |env: Arc<MandrillRuntimeEnv>, _ctx| {
            let sleep = sleep_slot.with(Option::take);
            async move {
                let status = match sleep {
                    None => MandrillStatus::InternalDefect,
                    Some(s) => {
                        if env.cancellation.is_requested() {
                            MandrillStatus::Cancelled
                        } else {
                            match s.await {
                                Ok(_) => MandrillStatus::Ok,
                                Err(PreparedTokioClockError::Memory(m)) => map_memory_status(m),
                                Err(PreparedTokioClockError::Clock(
                                    effect::ClockError::Interrupted,
                                )) => MandrillStatus::Cancelled,
                                Err(PreparedTokioClockError::Clock(
                                    effect::ClockError::Overflow,
                                )) => MandrillStatus::InvalidArg,
                                Err(PreparedTokioClockError::Clock(
                                    effect::ClockError::Defect(_),
                                )) => MandrillStatus::InternalDefect,
                            }
                        }
                    }
                };
                let event = MandrillEvent {
                    kind: MandrillEventKind::TimerFired as u32,
                    status: status.as_i32(),
                    op_id,
                    trace_id_hi,
                    trace_id_lo,
                    ..MandrillEvent::empty()
                };
                let _ = env.event_ring.push_async(event).await;
                Exit::Success(())
            }
        },
    };
    rt.spawn_tracked_effect::<MandrillStatus>(op_id, "tokio", "timer", 0, program)
}

fn read_bounded_file(path: &str, max_bytes: usize) -> Result<Vec<u8>, MandrillStatus> {
    let file = File::open(path).map_err(|e| {
        if e.kind() == std::io::ErrorKind::NotFound {
            MandrillStatus::NotFound
        } else if e.kind() == std::io::ErrorKind::PermissionDenied {
            MandrillStatus::Forbidden
        } else {
            MandrillStatus::IoError
        }
    })?;
    let meta_len = file
        .metadata()
        .ok()
        .and_then(|m| usize::try_from(m.len()).ok())
        .unwrap_or(0);
    if meta_len > max_bytes {
        return Err(MandrillStatus::MemoryUnderbudget);
    }
    let mut buf = Vec::with_capacity(meta_len.min(max_bytes));
    let limit = u64::try_from(max_bytes).unwrap_or(u64::MAX);
    let mut reader = file.take(limit.saturating_add(1));
    reader
        .read_to_end(&mut buf)
        .map_err(|_| MandrillStatus::IoError)?;
    if buf.len() > max_bytes {
        return Err(MandrillStatus::MemoryUnderbudget);
    }
    Ok(buf)
}

/// Submit a bounded `TokioBlocking` file read completing as `BlockingOpComplete`.
pub fn submit_blocking_file_read(
    rt: &MandrillRuntimeInner,
    op_id: u64,
    path: &str,
    max_bytes: usize,
) -> BridgeResult<()> {
    if path.is_empty() || max_bytes == 0 {
        return Err((
            MandrillStatus::InvalidArg,
            "file path and max_bytes must be non-empty",
        ));
    }
    let (trace_id_hi, trace_id_lo, _) = rt.env.current_trace_ids();
    let path_owned = path.to_owned();
    let read_eff = effect_try_blocking! {
        body: move |_cancel| read_bounded_file(&path_owned, max_bytes),
        on_error: core::convert::identity,
    };
    rt.spawn_tracked_driver(op_id, "tokio", "blocking_file_read", 0, move |env| async move {
        let outcome = env.run_framed(read_eff).await;
        let mut event = match outcome {
            Ok(Exit::Success(bytes)) => match env.payloads.pin(&bytes) {
                Ok((resource_id, payload_ptr, payload_len)) => MandrillEvent {
                    kind: MandrillEventKind::BlockingOpComplete as u32,
                    status: MandrillStatus::Ok.as_i32(),
                    op_id,
                    resource_id,
                    payload_len,
                    payload_ptr,
                    ..MandrillEvent::empty()
                },
                Err(st) => MandrillEvent {
                    kind: MandrillEventKind::BlockingOpComplete as u32,
                    status: st.as_i32(),
                    op_id,
                    ..MandrillEvent::empty()
                },
            },
            Ok(Exit::Fail(st)) => MandrillEvent {
                kind: MandrillEventKind::BlockingOpComplete as u32,
                status: st.as_i32(),
                op_id,
                ..MandrillEvent::empty()
            },
            Ok(Exit::Interrupted) => MandrillEvent {
                kind: MandrillEventKind::BlockingOpComplete as u32,
                status: MandrillStatus::Cancelled.as_i32(),
                op_id,
                ..MandrillEvent::empty()
            },
            Ok(Exit::Die(_) | Exit::FinalizationFailed(_)) => MandrillEvent {
                kind: MandrillEventKind::BlockingOpComplete as u32,
                status: MandrillStatus::InternalDefect.as_i32(),
                op_id,
                ..MandrillEvent::empty()
            },
            Err(mem) => MandrillEvent {
                kind: MandrillEventKind::BlockingOpComplete as u32,
                status: map_memory_status(mem).as_i32(),
                op_id,
                ..MandrillEvent::empty()
            },
        };
        event.trace_id_hi = trace_id_hi;
        event.trace_id_lo = trace_id_lo;
        let pinned_id = if event.status == MandrillStatus::Ok.as_i32() {
            event.resource_id
        } else {
            0
        };
        if env.event_ring.push_async(event).await.is_err() && pinned_id > 0 {
            let _ = env.payloads.release(pinned_id);
        }
    })
}
