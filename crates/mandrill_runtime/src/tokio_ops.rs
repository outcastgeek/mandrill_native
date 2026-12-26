//! Thin C-ABI operations for `crates/effect_tokio`:
//! `PreparedTokioClock`, `PreparedTokioDeadline`, `TestWallClock`, `PreparedTestClock`,
//! `TokioTasks`, and cancel-aware `TokioBlocking` filesystem operations.

use crate::abi::{MandrillEvent, MandrillEventKind, MandrillStatus};
use crate::ffi::{BridgeResult, map_memory_status};
use crate::memory::{BASE_ALIGNMENT, align_up_usize, root_control_bytes};
use crate::runtime::{MandrillRuntimeEnv, MandrillRuntimeInner, OpEnv};
use effect::memory::{Bytes, Memory, MemoryPlan, MemoryPolicy, MetadataLock, Partition, RegionId};
use effect::{
    Cancellation, ClockError, Exit, PreparedClockCapacity, PreparedClockError, PreparedTestClock,
    effect_future, effect_try_blocking,
};
use effect_tokio::{PreparedTokioClockError, PreparedTokioSleep};
use std::alloc::System;
use std::collections::BTreeMap;
use std::fs::{self, File};
use std::future::Future;
use std::io::{Read as _, Write as _};
use std::num::NonZeroUsize;
use std::pin::Pin;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::task::Poll;
use std::time::{Duration, UNIX_EPOCH};

const REGION_TEST_CLOCK: RegionId = RegionId::named("mandrill.test_clock");
const BLOCKING_IO_CHUNK_BYTES: usize = 16 * 1024;
static ATOMIC_TMP_SEQ: AtomicU64 = AtomicU64::new(1);

struct ManagedTestClock {
    clock: PreparedTestClock,
    sealed_memory: Memory<'static>,
}

/// Owned `effect::PreparedTestClock` handles released cleanly before runtime memory seal.
pub struct PreparedTestClockState {
    next_id: AtomicU64,
    clocks: MetadataLock<BTreeMap<u64, ManagedTestClock>>,
}

impl PreparedTestClockState {
    #[must_use]
    pub const fn new() -> Self {
        Self {
            next_id: AtomicU64::new(1),
            clocks: MetadataLock::new(BTreeMap::new()),
        }
    }

    pub fn shutdown(&self) {
        let entries: Vec<ManagedTestClock> =
            self.clocks.with(|m| core::mem::take(m).into_values().collect());
        for entry in entries {
            drop(entry.clock);
            entry.sealed_memory.close();
            drop(entry.sealed_memory);
        }
    }
}

/// Elapsed monotonic nanoseconds from `PreparedTokioClock`.
#[must_use]
pub fn clock_now_ns(rt: &MandrillRuntimeInner) -> u64 {
    u64::try_from(rt.env.prepared_clock.now().as_nanos()).unwrap_or(u64::MAX)
}

/// Current UTC wall-clock time in signed Unix epoch milliseconds (honoring `TestWallClock`).
#[must_use]
pub fn clock_utc_ms(rt: &MandrillRuntimeInner) -> i64 {
    rt.env.wall_clock.now_utc_millis().value()
}

/// Install or update `TestWallClock` at `epoch_ms`.
pub fn test_wall_clock_set_ms(rt: &MandrillRuntimeInner, epoch_ms: i64) {
    rt.env.wall_clock.set_test_ms(epoch_ms);
}

/// Advance installed `TestWallClock` by `delta_ms` and return the new epoch milliseconds.
pub fn test_wall_clock_advance_ms(rt: &MandrillRuntimeInner, delta_ms: u64) -> BridgeResult<i64> {
    rt.env.wall_clock.advance_test_ms(delta_ms)
}

/// Clear any installed `TestWallClock`, restoring real UTC wall-clock reads.
pub fn test_wall_clock_clear(rt: &MandrillRuntimeInner) {
    rt.env.wall_clock.clear_test();
}

/// Active admitted async tasks on `TokioTasks`.
#[must_use]
pub fn tasks_active(rt: &MandrillRuntimeInner) -> usize {
    rt.env.tasks.active()
}

/// Active admitted blocking jobs on `TokioBlocking`.
#[must_use]
pub fn blocking_active(rt: &MandrillRuntimeInner) -> usize {
    rt.env.blocking.active()
}

const fn map_clock_err(err: &PreparedTokioClockError) -> MandrillStatus {
    match err {
        PreparedTokioClockError::Memory(m) => map_memory_status(*m),
        PreparedTokioClockError::Clock(ClockError::Interrupted) => MandrillStatus::Cancelled,
        PreparedTokioClockError::Clock(ClockError::Overflow) => MandrillStatus::InvalidArg,
        PreparedTokioClockError::Clock(ClockError::Defect(_)) => MandrillStatus::InternalDefect,
    }
}

/// Drive a pinned `PreparedTokioSleep` cooperatively against a per-op `Cancellation`,
/// dropping the timer frame immediately upon cancellation or completion.
pub async fn await_prepared_sleep_cancellable(
    mut sleep: PreparedTokioSleep,
    cancel: &Cancellation,
) -> MandrillStatus {
    if cancel.is_requested() {
        drop(sleep);
        return MandrillStatus::Cancelled;
    }
    let mut wait = match cancel.reserve_prepared_wait_owned() {
        Ok(w) => w,
        Err(mem) => {
            drop(sleep);
            return map_memory_status(mem);
        }
    };
    let outcome = core::future::poll_fn(|cx| {
        if cancel.is_requested() || wait.poll_wait(cx).is_ready() {
            return Poll::Ready(Err(PreparedTokioClockError::Clock(ClockError::Interrupted)));
        }
        match Pin::new(&mut sleep).poll(cx) {
            Poll::Pending => Poll::Pending,
            Poll::Ready(res) => {
                if res.is_ok() && cancel.is_requested() {
                    Poll::Ready(Err(PreparedTokioClockError::Clock(ClockError::Interrupted)))
                } else {
                    Poll::Ready(res)
                }
            }
        }
    })
    .await;
    drop(sleep);
    match outcome {
        Ok(_) => MandrillStatus::Ok,
        Err(ref err) => map_clock_err(err),
    }
}

fn submit_prepared_sleep(
    rt: &MandrillRuntimeInner,
    op_id: u64,
    sleep: PreparedTokioSleep,
    label: &'static str,
) -> BridgeResult<()> {
    let (trace_id_hi, trace_id_lo, _) = rt.env.current_trace_ids();
    let sleep_slot = Arc::new(MetadataLock::new(Some(sleep)));
    let program = effect_future! {
        exit_with_context;
        body: move |env: Arc<OpEnv>, _ctx| {
            let sleep = sleep_slot.with(Option::take);
            async move {
                let status = match sleep {
                    None => MandrillStatus::InternalDefect,
                    Some(s) => await_prepared_sleep_cancellable(s, &env.cancellation).await,
                };
                Exit::Success(status)
            }
        },
    };
    rt.spawn_cancellable_driver(op_id, "tokio", label, 0, move |env, op_cancel| async move {
        let status = match env.run_cancellable_framed(op_cancel, program).await {
            Ok(Exit::Success(st) | Exit::Fail(st)) => st,
            Ok(Exit::Interrupted) => MandrillStatus::Cancelled,
            Ok(Exit::Die(_) | Exit::FinalizationFailed(_)) => MandrillStatus::InternalDefect,
            Err(mem) => map_memory_status(mem),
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
    })
}

fn submit_timer_duration(
    rt: &MandrillRuntimeInner,
    op_id: u64,
    delay: Duration,
) -> BridgeResult<()> {
    let sleep = rt
        .env
        .prepared_clock
        .reserve_sleep(delay)
        .map_err(|err| match err {
            PreparedTokioClockError::Memory(m) => {
                (map_memory_status(m), "PreparedTokioClock timer frame refused")
            }
            PreparedTokioClockError::Clock(_) => {
                (MandrillStatus::InvalidArg, "timer deadline overflow")
            }
        })?;
    submit_prepared_sleep(rt, op_id, sleep, "timer")
}

/// Schedule a regional `PreparedTokioClock` sleep (ms) completing on `EventRing` as `TimerFired`.
pub fn submit_timer(rt: &MandrillRuntimeInner, op_id: u64, delay_ms: u64) -> BridgeResult<()> {
    submit_timer_duration(rt, op_id, Duration::from_millis(delay_ms))
}

/// Schedule a regional `PreparedTokioClock` sleep (ns) completing on `EventRing` as `TimerFired`.
pub fn submit_timer_ns(rt: &MandrillRuntimeInner, op_id: u64, delay_ns: u64) -> BridgeResult<()> {
    submit_timer_duration(rt, op_id, Duration::from_nanos(delay_ns))
}

// ---------------------------------------------------------------------------
// `PreparedTokioDeadline` handles with foreign-runtime rejection
// ---------------------------------------------------------------------------

fn validate_deadline_owner(rt: &MandrillRuntimeInner, deadline_id: u64) -> BridgeResult<()> {
    let owner_rt = deadline_id >> 32;
    if owner_rt == 0 {
        return Err((MandrillStatus::NotFound, "deadline handle not found"));
    }
    if owner_rt != rt.env.runtime_instance_id {
        return Err((
            MandrillStatus::InvalidConfig,
            "foreign runtime deadline rejected",
        ));
    }
    Ok(())
}

/// Fix a monotonic `PreparedTokioDeadline` `delay_ns` from now in this runtime's time domain.
pub fn deadline_after_ns(rt: &MandrillRuntimeInner, delay_ns: u64) -> BridgeResult<u64> {
    let deadline = rt
        .env
        .prepared_clock
        .deadline_after(Duration::from_nanos(delay_ns))
        .map_err(|err| (map_clock_err(&err), "deadline_after refused"))?;
    let seq = rt.env.next_deadline_seq.fetch_add(1, Ordering::Relaxed);
    if seq == 0 || seq > u64::from(u32::MAX) {
        return Err((MandrillStatus::NoSlot, "deadline sequence exhausted"));
    }
    let id = (rt.env.runtime_instance_id << 32) | seq;
    let inserted = rt.env.deadlines.with(|idx| idx.insert(id, deadline));
    match inserted {
        Ok(_) => Ok(id),
        Err((_, dropped)) => {
            drop(dropped);
            Err((MandrillStatus::NoSlot, "deadline index capacity exhausted"))
        }
    }
}

/// Observe whether `deadline_id` has elapsed in its owning Tokio runtime's time domain.
pub fn deadline_has_elapsed(rt: &MandrillRuntimeInner, deadline_id: u64) -> BridgeResult<bool> {
    validate_deadline_owner(rt, deadline_id)?;
    rt.env.deadlines.with(|idx| {
        let d = idx
            .get(&deadline_id)
            .ok_or((MandrillStatus::NotFound, "deadline handle not found"))?;
        d.has_elapsed()
            .ok_or((MandrillStatus::Closed, "deadline owning runtime closed"))
    })
}

/// Release `deadline_id` from the runtime's bounded deadline table.
pub fn deadline_release(rt: &MandrillRuntimeInner, deadline_id: u64) -> BridgeResult<()> {
    validate_deadline_owner(rt, deadline_id)?;
    let removed = rt.env.deadlines.with(|idx| idx.remove(&deadline_id));
    if removed.is_some() {
        Ok(())
    } else {
        Err((MandrillStatus::NotFound, "deadline handle not found"))
    }
}

/// Reserve a regional timer for `deadline_id` and complete as `TimerFired` on `EventRing`.
pub fn submit_sleep_until(
    rt: &MandrillRuntimeInner,
    op_id: u64,
    deadline_id: u64,
) -> BridgeResult<()> {
    validate_deadline_owner(rt, deadline_id)?;
    let sleep = rt.env.deadlines.with(|idx| {
        let d = idx
            .get(&deadline_id)
            .ok_or((MandrillStatus::NotFound, "deadline handle not found"))?;
        rt.env
            .prepared_clock
            .reserve_sleep_until(d)
            .map_err(|err| (map_clock_err(&err), "reserve_sleep_until refused"))
    })?;
    submit_prepared_sleep(rt, op_id, sleep, "sleep_until")
}

// ---------------------------------------------------------------------------
// `effect::PreparedTestClock` virtual deterministic clock handles
// ---------------------------------------------------------------------------

/// Create a regional deterministic `effect::PreparedTestClock`.
pub fn test_clock_create(
    rt: &MandrillRuntimeInner,
    initial_ns: u64,
    timers: u32,
    advances: u32,
) -> BridgeResult<u64> {
    let timers_nz = usize::try_from(timers)
        .ok()
        .and_then(NonZeroUsize::new)
        .ok_or((MandrillStatus::InvalidConfig, "test_clock timers must be > 0"))?;
    let advances_nz = usize::try_from(advances)
        .ok()
        .and_then(NonZeroUsize::new)
        .ok_or((MandrillStatus::InvalidConfig, "test_clock advances must be > 0"))?;
    let cap = PreparedClockCapacity {
        timers: timers_nz,
        advances: advances_nz,
    };
    let map_mem = |e| (map_memory_status(e), "PreparedTestClock memory refused");
    let raw_bytes = cap.storage_bytes().map_err(map_mem)?.get();
    let part_cap = align_up_usize(raw_bytes.saturating_mul(2).saturating_add(16 * 1024), BASE_ALIGNMENT)
        .map_err(map_mem)?;
    let ctrl = root_control_bytes(1, BASE_ALIGNMENT).map_err(map_mem)?;
    let total = align_up_usize(ctrl.saturating_add(part_cap), BASE_ALIGNMENT).map_err(map_mem)?;
    let partitions = [Partition {
        id: REGION_TEST_CLOCK,
        capacity: Bytes::new(part_cap),
    }];
    let mem = MemoryPlan::new(Bytes::new(total), &partitions)
        .and_then(|p| p.policy(MemoryPolicy::PreparedReuse).alignment(BASE_ALIGNMENT))
        .and_then(|p| p.prepare_in(System))
        .map_err(map_mem)?;
    let clock =
        PreparedTestClock::prepare(&mem, REGION_TEST_CLOCK, Duration::from_nanos(initial_ns), cap)
            .map_err(map_mem)?;
    let sealed_memory = mem.seal();
    let id = rt.test_clocks.next_id.fetch_add(1, Ordering::Relaxed);
    rt.test_clocks.clocks.with(|m| {
        let _ = m.insert(id, ManagedTestClock { clock, sealed_memory });
    });
    Ok(id)
}

/// Observe current virtual time (ns) of `PreparedTestClock`.
pub fn test_clock_now_ns(rt: &MandrillRuntimeInner, clock_id: u64) -> BridgeResult<u64> {
    rt.test_clocks.clocks.with(|m| {
        let entry = m
            .get(&clock_id)
            .ok_or((MandrillStatus::NotFound, "PreparedTestClock not found"))?;
        Ok(u64::try_from(entry.clock.now().as_nanos()).unwrap_or(u64::MAX))
    })
}

/// Count currently pending timers registered on `PreparedTestClock`.
pub fn test_clock_pending(rt: &MandrillRuntimeInner, clock_id: u64) -> BridgeResult<usize> {
    rt.test_clocks.clocks.with(|m| {
        let entry = m
            .get(&clock_id)
            .ok_or((MandrillStatus::NotFound, "PreparedTestClock not found"))?;
        Ok(entry.clock.pending())
    })
}

/// Advance `PreparedTestClock` by `delta_ns`, firing due waits and returning new virtual time.
pub fn test_clock_advance_ns(
    rt: &MandrillRuntimeInner,
    clock_id: u64,
    delta_ns: u64,
) -> BridgeResult<u64> {
    let clock = rt.test_clocks.clocks.with(|m| {
        let entry = m
            .get(&clock_id)
            .ok_or((MandrillStatus::NotFound, "PreparedTestClock not found"))?;
        entry
            .clock
            .try_clone()
            .map_err(|e| (map_memory_status(e), "PreparedTestClock clone refused"))
    })?;
    let advance = clock
        .advance(Duration::from_nanos(delta_ns))
        .map_err(|e| map_prepared_test_clock_err(&e))?;
    let timeout = Duration::from_millis(u64::from(rt.env.policy.teardown_drain_timeout_ms));
    let outcome = rt
        .env
        .block_on_timeout(timeout, advance)
        .map_err(|_| (MandrillStatus::Timeout, "PreparedTestClock advance timed out"))?;
    outcome.map_err(|e| map_prepared_test_clock_err(&e))?;
    Ok(u64::try_from(clock.now().as_nanos()).unwrap_or(u64::MAX))
}

const fn map_prepared_test_clock_err(err: &PreparedClockError) -> (MandrillStatus, &'static str) {
    match err {
        PreparedClockError::Memory(m) => (map_memory_status(*m), "PreparedTestClock memory refused"),
        PreparedClockError::Clock(ClockError::Interrupted) => {
            (MandrillStatus::Cancelled, "PreparedTestClock wait cancelled")
        }
        PreparedClockError::Clock(ClockError::Overflow) => {
            (MandrillStatus::InvalidArg, "PreparedTestClock duration overflow")
        }
        PreparedClockError::Clock(ClockError::Defect(_)) => {
            (MandrillStatus::InternalDefect, "PreparedTestClock internal defect")
        }
    }
}

/// Register a virtual timer on `PreparedTestClock` completing as `TimerFired` on `EventRing`.
pub fn test_clock_submit_sleep_ns(
    rt: &MandrillRuntimeInner,
    clock_id: u64,
    op_id: u64,
    delay_ns: u64,
) -> BridgeResult<()> {
    let wait = rt.test_clocks.clocks.with(|m| {
        let entry = m
            .get(&clock_id)
            .ok_or((MandrillStatus::NotFound, "PreparedTestClock not found"))?;
        entry
            .clock
            .sleep(Duration::from_nanos(delay_ns))
            .map_err(|e| map_prepared_test_clock_err(&e))
    })?;
    let (trace_id_hi, trace_id_lo, _) = rt.env.current_trace_ids();
    rt.spawn_cancellable_driver(
        op_id,
        "tokio",
        "test_clock_sleep",
        clock_id,
        move |env, op_cancel| async move {
            let status = match wait.with_cancellation(op_cancel).await {
                Ok(tick) => {
                    drop(tick);
                    MandrillStatus::Ok
                }
                Err(ref err) => map_prepared_test_clock_err(err).0,
            };
            let event = MandrillEvent {
                kind: MandrillEventKind::TimerFired as u32,
                status: status.as_i32(),
                op_id,
                aux_id: clock_id,
                trace_id_hi,
                trace_id_lo,
                ..MandrillEvent::empty()
            };
            let _ = env.event_ring.push_async(event).await;
        },
    )
}

/// Destroy a `PreparedTestClock` handle and release its sealed memory.
pub fn test_clock_destroy(rt: &MandrillRuntimeInner, clock_id: u64) -> BridgeResult<()> {
    let entry = rt
        .test_clocks
        .clocks
        .with(|m| m.remove(&clock_id))
        .ok_or((MandrillStatus::NotFound, "PreparedTestClock not found"))?;
    drop(entry.clock);
    entry.sealed_memory.close();
    drop(entry.sealed_memory);
    Ok(())
}

// ---------------------------------------------------------------------------
// Cancel-aware `TokioBlocking` filesystem operations
// ---------------------------------------------------------------------------

fn map_io_err(err: &std::io::Error) -> MandrillStatus {
    let kind = err.kind();
    if kind == std::io::ErrorKind::NotFound {
        MandrillStatus::NotFound
    } else if kind == std::io::ErrorKind::PermissionDenied {
        MandrillStatus::Forbidden
    } else {
        MandrillStatus::IoError
    }
}

fn read_bounded_file_cancellable(
    path: &str,
    max_bytes: usize,
    cancel: &Cancellation,
) -> Result<Vec<u8>, MandrillStatus> {
    if cancel.is_requested() {
        return Err(MandrillStatus::Cancelled);
    }
    let mut file = File::open(path).map_err(|e| map_io_err(&e))?;
    let meta_len = file
        .metadata()
        .ok()
        .and_then(|m| usize::try_from(m.len()).ok())
        .unwrap_or(0);
    if meta_len > max_bytes {
        return Err(MandrillStatus::MemoryUnderbudget);
    }
    let mut out = Vec::with_capacity(meta_len.min(max_bytes));
    let mut chunk = [0_u8; BLOCKING_IO_CHUNK_BYTES];
    loop {
        if cancel.is_requested() {
            return Err(MandrillStatus::Cancelled);
        }
        let n = file.read(&mut chunk).map_err(|e| map_io_err(&e))?;
        if n == 0 {
            break;
        }
        let next_len = out
            .len()
            .checked_add(n)
            .ok_or(MandrillStatus::MemoryUnderbudget)?;
        if next_len > max_bytes {
            return Err(MandrillStatus::MemoryUnderbudget);
        }
        let slice = chunk.get(..n).ok_or(MandrillStatus::InternalDefect)?;
        out.extend_from_slice(slice);
    }
    Ok(out)
}

fn write_atomic_file_cancellable(
    path: &str,
    data: &[u8],
    op_id: u64,
    cancel: &Cancellation,
) -> Result<u64, MandrillStatus> {
    if cancel.is_requested() {
        return Err(MandrillStatus::Cancelled);
    }
    let seq = ATOMIC_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let pid = std::process::id();
    let tmp_path = format!("{path}.mandrill-tmp-{pid}-{op_id}-{seq}");
    let write_res = (|| -> Result<(), MandrillStatus> {
        let mut file = File::create(&tmp_path).map_err(|e| map_io_err(&e))?;
        for chunk in data.chunks(BLOCKING_IO_CHUNK_BYTES) {
            if cancel.is_requested() {
                return Err(MandrillStatus::Cancelled);
            }
            file.write_all(chunk).map_err(|e| map_io_err(&e))?;
        }
        if cancel.is_requested() {
            return Err(MandrillStatus::Cancelled);
        }
        file.sync_all().map_err(|e| map_io_err(&e))?;
        drop(file);
        if cancel.is_requested() {
            return Err(MandrillStatus::Cancelled);
        }
        fs::rename(&tmp_path, path).map_err(|e| map_io_err(&e))
    })();
    if write_res.is_err() {
        let _ = fs::remove_file(&tmp_path);
    }
    write_res?;
    Ok(u64::try_from(data.len()).unwrap_or(u64::MAX))
}

fn read_metadata_cancellable(path: &str, cancel: &Cancellation) -> Result<(u64, Vec<u8>), MandrillStatus> {
    if cancel.is_requested() {
        return Err(MandrillStatus::Cancelled);
    }
    let meta = fs::metadata(path).map_err(|e| map_io_err(&e))?;
    let size = meta.len();
    let is_file = u32::from(meta.is_file());
    let is_dir = u32::from(meta.is_dir());
    let readonly = u32::from(meta.permissions().readonly());
    let modified_ms: i64 = meta
        .modified()
        .ok()
        .map_or(0, |t| match t.duration_since(UNIX_EPOCH) {
            Ok(d) => i64::try_from(d.as_millis()).unwrap_or(i64::MAX),
            Err(e) => -i64::try_from(e.duration().as_millis()).unwrap_or(i64::MAX),
        });
    let payload = format!(
        "size={size}\tis_file={is_file}\tis_dir={is_dir}\treadonly={readonly}\tmodified_ms={modified_ms}"
    );
    Ok((size, payload.into_bytes()))
}

async fn push_blocking_bytes_event(
    env: &Arc<MandrillRuntimeEnv>,
    op_id: u64,
    aux_id: u64,
    trace_id_hi: u64,
    trace_id_lo: u64,
    outcome: Result<Exit<(u64, Vec<u8>), MandrillStatus>, effect::memory::MemoryError>,
) {
    let mut event = match outcome {
        Ok(Exit::Success((resolved_aux, bytes))) => {
            if bytes.is_empty() {
                MandrillEvent {
                    kind: MandrillEventKind::BlockingOpComplete as u32,
                    status: MandrillStatus::Ok.as_i32(),
                    op_id,
                    aux_id: if resolved_aux > 0 { resolved_aux } else { aux_id },
                    ..MandrillEvent::empty()
                }
            } else {
                match env.payloads.pin(&bytes) {
                    Ok((resource_id, payload_ptr, payload_len)) => MandrillEvent {
                        kind: MandrillEventKind::BlockingOpComplete as u32,
                        status: MandrillStatus::Ok.as_i32(),
                        op_id,
                        resource_id,
                        aux_id: if resolved_aux > 0 { resolved_aux } else { aux_id },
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
                }
            }
        }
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
}

/// Submit a bounded, cancel-aware `TokioBlocking` file read completing as `BlockingOpComplete`.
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
        body: move |cancel| {
            read_bounded_file_cancellable(&path_owned, max_bytes, &cancel).map(|b| (0, b))
        },
        on_error: core::convert::identity,
    };
    rt.spawn_cancellable_driver(
        op_id,
        "tokio",
        "blocking_file_read",
        0,
        move |env, op_cancel| async move {
            let outcome = env.run_cancellable_framed(op_cancel, read_eff).await;
            push_blocking_bytes_event(&env, op_id, 0, trace_id_hi, trace_id_lo, outcome).await;
        },
    )
}

/// Submit a cancel-aware atomic file write (temp file + fsync + rename) via `TokioBlocking`.
pub fn submit_blocking_file_write_atomic(
    rt: &MandrillRuntimeInner,
    op_id: u64,
    path: &str,
    bytes: &[u8],
) -> BridgeResult<()> {
    if path.is_empty() {
        return Err((MandrillStatus::InvalidArg, "file path must be non-empty"));
    }
    let (trace_id_hi, trace_id_lo, _) = rt.env.current_trace_ids();
    let path_owned = path.to_owned();
    let data: Arc<[u8]> = Arc::from(bytes);
    let write_eff = effect_try_blocking! {
        body: move |cancel| {
            write_atomic_file_cancellable(&path_owned, &data, op_id, &cancel)
                .map(|written| (written, Vec::new()))
        },
        on_error: core::convert::identity,
    };
    rt.spawn_cancellable_driver(
        op_id,
        "tokio",
        "blocking_file_write_atomic",
        0,
        move |env, op_cancel| async move {
            let outcome = env.run_cancellable_framed(op_cancel, write_eff).await;
            push_blocking_bytes_event(&env, op_id, 0, trace_id_hi, trace_id_lo, outcome).await;
        },
    )
}

/// Submit a cancel-aware filesystem metadata query via `TokioBlocking`.
pub fn submit_blocking_file_metadata(
    rt: &MandrillRuntimeInner,
    op_id: u64,
    path: &str,
) -> BridgeResult<()> {
    if path.is_empty() {
        return Err((MandrillStatus::InvalidArg, "file path must be non-empty"));
    }
    let (trace_id_hi, trace_id_lo, _) = rt.env.current_trace_ids();
    let path_owned = path.to_owned();
    let meta_eff = effect_try_blocking! {
        body: move |cancel| read_metadata_cancellable(&path_owned, &cancel),
        on_error: core::convert::identity,
    };
    rt.spawn_cancellable_driver(
        op_id,
        "tokio",
        "blocking_file_metadata",
        0,
        move |env, op_cancel| async move {
            let outcome = env.run_cancellable_framed(op_cancel, meta_eff).await;
            push_blocking_bytes_event(&env, op_id, 0, trace_id_hi, trace_id_lo, outcome).await;
        },
    )
}
