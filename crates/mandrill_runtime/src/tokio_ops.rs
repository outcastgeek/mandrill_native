//! Thin C-ABI operations for `crates/effect_tokio`:
//! `PreparedTokioClock`, `PreparedTokioDeadline`, `TestWallClock`, `PreparedTestClock`,
//! `TokioTasks`, and cancel-aware `TokioBlocking` filesystem operations.

use crate::abi::{MandrillEvent, MandrillEventKind, MandrillStatus};
use crate::event_ring::EventRing;
use crate::ffi::{BridgeResult, map_memory_status};
use crate::memory::{BASE_ALIGNMENT, REGION_TOKIO, prepare_subregion_exact_bytes};
use crate::runtime::{
    Either, MandrillRuntimeEnv, MandrillRuntimeInner, OpEnv, race_futures, u64_to_i64_sat,
    usize_to_i64_sat,
};
use core::fmt::Write as _;
use effect::memory::{FixedIndex, Memory, MemoryPolicy, MetadataLock, RegionId};
use effect::{
    Cancellation, ClockError, Effect, Exit, LogLevel, PreparedClockCapacity, PreparedClockError,
    PreparedTestClock, effect_try_blocking, effect_try_future,
};
use effect_tracing::SinkFieldValue;
use effect_tokio::{PreparedTokioClockError, PreparedTokioSleep};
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
const TMP_PATH_STACK_BYTES: usize = 1024;
const TMP_PATH_EXTRA_BYTES: usize = 80;
const METADATA_STACK_BYTES: usize = 128;
static ATOMIC_TMP_SEQ: AtomicU64 = AtomicU64::new(1);

struct StackBuf<const N: usize> {
    buf: [u8; N],
    len: usize,
}

impl<const N: usize> StackBuf<N> {
    const fn new() -> Self {
        Self {
            buf: [0_u8; N],
            len: 0,
        }
    }

    fn as_bytes(&self) -> &[u8] {
        self.buf.get(..self.len).unwrap_or(&[])
    }

    fn as_str(&self) -> Result<&str, MandrillStatus> {
        core::str::from_utf8(self.as_bytes()).map_err(|_| MandrillStatus::InternalDefect)
    }
}

impl<const N: usize> core::fmt::Write for StackBuf<N> {
    fn write_str(&mut self, s: &str) -> core::fmt::Result {
        let src = s.as_bytes();
        let end = self.len.checked_add(src.len()).ok_or(core::fmt::Error)?;
        let dst = self.buf.get_mut(self.len..end).ok_or(core::fmt::Error)?;
        dst.copy_from_slice(src);
        self.len = end;
        Ok(())
    }
}

struct TmpPath {
    stack: StackBuf<TMP_PATH_STACK_BYTES>,
    overflow: Option<String>,
}

impl TmpPath {
    fn as_str(&self) -> Result<&str, MandrillStatus> {
        self.overflow.as_deref().map_or_else(|| self.stack.as_str(), Ok)
    }
}

enum BlockingPayload {
    Empty,
    Inline(StackBuf<METADATA_STACK_BYTES>),
    Bytes(Vec<u8>),
}

impl BlockingPayload {
    fn as_slice(&self) -> &[u8] {
        match self {
            Self::Empty => &[],
            Self::Inline(buf) => buf.as_bytes(),
            Self::Bytes(vec) => vec.as_slice(),
        }
    }
}

struct ManagedTestClock {
    clock: PreparedTestClock,
    sealed_memory: Memory<'static>,
}

fn close_managed_test_clock(entry: ManagedTestClock) {
    drop(entry.clock);
    entry.sealed_memory.close();
    drop(entry.sealed_memory);
}

fn ensure_clocks_index<'a>(
    slot: &'a mut Option<FixedIndex<'static, u64, ManagedTestClock>>,
    rt: &MandrillRuntimeInner,
) -> BridgeResult<&'a mut FixedIndex<'static, u64, ManagedTestClock>> {
    if slot.is_none() {
        let capacity = usize::try_from(rt.config.tokio_timers)
            .ok()
            .filter(|&n| n > 0)
            .ok_or((MandrillStatus::InvalidConfig, "tokio_timers must be > 0"))?;
        let alloc = rt
            .memory
            .allocator(REGION_TOKIO)
            .map_err(|e| (map_memory_status(e), "PreparedTestClock index allocator refused"))?;
        let idx = FixedIndex::prepare(alloc, capacity)
            .map_err(|e| (map_memory_status(e), "PreparedTestClock index refused"))?;
        *slot = Some(idx);
    }
    slot.as_mut()
        .ok_or((MandrillStatus::InternalDefect, "PreparedTestClock index missing"))
}

/// Owned `effect::PreparedTestClock` handles stored lazily in `REGION_TOKIO` and released before seal.
pub struct PreparedTestClockState {
    next_id: AtomicU64,
    clocks: MetadataLock<Option<FixedIndex<'static, u64, ManagedTestClock>>>,
}

impl PreparedTestClockState {
    #[must_use]
    pub const fn new() -> Self {
        Self {
            next_id: AtomicU64::new(1),
            clocks: MetadataLock::new(None),
        }
    }

    pub fn shutdown(&self) {
        let Some(mut idx) = self.clocks.with(Option::take) else {
            return;
        };
        while let Some(id) = idx.entries().last().map(|(k, _)| *k) {
            if let Some((_, entry)) = idx.remove(&id) {
                close_managed_test_clock(entry);
            }
        }
        drop(idx);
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

pub const fn map_clock_err(err: &PreparedTokioClockError) -> MandrillStatus {
    match err {
        PreparedTokioClockError::Memory(m) => map_memory_status(*m),
        PreparedTokioClockError::Clock(ClockError::Interrupted) => MandrillStatus::Cancelled,
        PreparedTokioClockError::Clock(ClockError::Overflow) => MandrillStatus::InvalidArg,
        PreparedTokioClockError::Clock(ClockError::Defect(_)) => MandrillStatus::InternalDefect,
    }
}

/// Race `future` against a regional `PreparedTokioSleep` and cooperative `Cancellation`.
pub async fn await_with_prepared_timeout<F: Future>(
    future: F,
    sleep: PreparedTokioSleep,
    cancel: Cancellation,
) -> Result<F::Output, MandrillStatus> {
    match race_futures(future, await_prepared_sleep_cancellable(sleep, &cancel)).await {
        Either::Left(val) => Ok(val),
        Either::Right(MandrillStatus::Ok) => Err(MandrillStatus::Timeout),
        Either::Right(st) => Err(st),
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

async fn run_timer_effect_and_emit(
    env: Arc<MandrillRuntimeEnv>,
    op_cancel: Cancellation,
    program: Effect<(), MandrillStatus, OpEnv>,
    op_id: u64,
    aux_id: u64,
    trace_id_hi: u64,
    trace_id_lo: u64,
) {
    let status = match env.run_cancellable_framed(op_cancel, program).await {
        Ok(Exit::Success(())) => MandrillStatus::Ok,
        Ok(Exit::Fail(st)) => st,
        Ok(Exit::Interrupted) => MandrillStatus::Cancelled,
        Ok(Exit::Die(_)) => {
            env.otel_emit_borrowed(
                LogLevel::Error,
                "effect_tokio::task",
                "tokio.task.defect",
                &[
                    ("op_id", SinkFieldValue::U64(op_id)),
                    ("kind", SinkFieldValue::Str("timer_die")),
                ],
            );
            MandrillStatus::InternalDefect
        }
        Ok(Exit::FinalizationFailed(_)) => {
            env.otel_emit_borrowed(
                LogLevel::Error,
                "effect_tokio::task",
                "tokio.task.defect",
                &[
                    ("op_id", SinkFieldValue::U64(op_id)),
                    ("kind", SinkFieldValue::Str("timer_finalization_failed")),
                ],
            );
            MandrillStatus::InternalDefect
        }
        Err(mem) => map_memory_status(mem),
    };
    if matches!(status, MandrillStatus::Ok | MandrillStatus::Timeout) {
        env.otel_emit_borrowed(
            LogLevel::Debug,
            "effect_tokio::timer",
            "tokio.timeout.fired",
            &[
                ("op_id", SinkFieldValue::U64(op_id)),
                ("aux_id", SinkFieldValue::I64(u64_to_i64_sat(aux_id))),
            ],
        );
    }
    let event = MandrillEvent {
        kind: MandrillEventKind::TimerFired as u32,
        status: status.as_i32(),
        op_id,
        aux_id,
        trace_id_hi,
        trace_id_lo,
        ..MandrillEvent::empty()
    };
    let _ = env.run_framed(EventRing::push_effect(event)).await;
}

fn submit_prepared_sleep(
    rt: &MandrillRuntimeInner,
    op_id: u64,
    sleep: PreparedTokioSleep,
    label: &'static str,
) -> BridgeResult<()> {
    let (trace_id_hi, trace_id_lo, _) = crate::otel::call_trace_triplet();
    let program: Effect<(), MandrillStatus, OpEnv> = effect_try_future! {
        once;
        body: move |cancel| async move {
            let status = await_prepared_sleep_cancellable(sleep, &cancel).await;
            if status == MandrillStatus::Ok {
                Ok(())
            } else {
                Err(status)
            }
        },
        on_error: core::convert::identity,
    };
    rt.spawn_cancellable_driver(op_id, "tokio", label, 0, move |env, op_cancel| {
        run_timer_effect_and_emit(env, op_cancel, program, op_id, 0, trace_id_hi, trace_id_lo)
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
                let timers_cap = rt.config.tokio_timers;
                rt.env.otel_emit_borrowed(
                    LogLevel::Warn,
                    "effect_tokio::timer",
                    "tokio.timer.exhausted",
                    &[
                        ("op_id", SinkFieldValue::U64(op_id)),
                        ("timers_cap", SinkFieldValue::I64(i64::from(timers_cap))),
                    ],
                );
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
        .map_err(|err| {
            if matches!(err, PreparedTokioClockError::Memory(_)) {
                let (active, max) = rt.env.deadlines.with(|idx| (idx.len(), idx.capacity()));
                rt.env.otel_emit_borrowed(
                    LogLevel::Warn,
                    "mandrill_runtime::cancel",
                    "deadline.exhausted",
                    &[
                        ("active", SinkFieldValue::I64(usize_to_i64_sat(active))),
                        ("max", SinkFieldValue::I64(usize_to_i64_sat(max))),
                    ],
                );
            }
            (map_clock_err(&err), "deadline_after refused")
        })?;
    let seq = rt.env.next_deadline_seq.fetch_add(1, Ordering::Relaxed);
    if seq == 0 || seq > u64::from(u32::MAX) {
        let (active, max) = rt.env.deadlines.with(|idx| (idx.len(), idx.capacity()));
        rt.env.otel_emit_borrowed(
            LogLevel::Warn,
            "mandrill_runtime::cancel",
            "deadline.exhausted",
            &[
                ("active", SinkFieldValue::I64(usize_to_i64_sat(active))),
                ("max", SinkFieldValue::I64(usize_to_i64_sat(max))),
            ],
        );
        return Err((MandrillStatus::NoSlot, "deadline sequence exhausted"));
    }
    let id = (rt.env.runtime_instance_id << 32) | seq;
    let inserted = rt.env.deadlines.with(|idx| idx.insert(id, deadline));
    match inserted {
        Ok(_) => Ok(id),
        Err((_, dropped)) => {
            drop(dropped);
            let (active, max) = rt.env.deadlines.with(|idx| (idx.len(), idx.capacity()));
            rt.env.otel_emit_borrowed(
                LogLevel::Warn,
                "mandrill_runtime::cancel",
                "deadline.exhausted",
                &[
                    ("active", SinkFieldValue::I64(usize_to_i64_sat(active))),
                    ("max", SinkFieldValue::I64(usize_to_i64_sat(max))),
                ],
            );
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
            .map_err(|err| {
                if matches!(err, PreparedTokioClockError::Memory(_)) {
                    let timers_cap = rt.config.tokio_timers;
                    rt.env.otel_emit_borrowed(
                        LogLevel::Warn,
                        "effect_tokio::timer",
                        "tokio.timer.exhausted",
                        &[
                            ("op_id", SinkFieldValue::U64(op_id)),
                            ("timers_cap", SinkFieldValue::I64(i64::from(timers_cap))),
                        ],
                    );
                }
                (map_clock_err(&err), "reserve_sleep_until refused")
            })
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
    rt.test_clocks.clocks.with(|slot| {
        let idx = ensure_clocks_index(slot, rt)?;
        if idx.len() >= idx.capacity() {
            return Err((
                MandrillStatus::NoSlot,
                "PreparedTestClock index capacity exhausted",
            ));
        }
        Ok(())
    })?;
    let map_mem = |e| (map_memory_status(e), "PreparedTestClock memory refused");
    let raw_bytes = cap.storage_bytes().map_err(map_mem)?.get();
    let part_cap = raw_bytes.saturating_mul(2).saturating_add(16 * 1024);
    let mem = prepare_subregion_exact_bytes(
        &rt.memory,
        REGION_TOKIO,
        REGION_TEST_CLOCK,
        part_cap,
        BASE_ALIGNMENT,
        MemoryPolicy::PreparedReuse,
        "PreparedTestClock memory refused",
    )?;
    let clock =
        PreparedTestClock::prepare(&mem, REGION_TEST_CLOCK, Duration::from_nanos(initial_ns), cap)
            .map_err(map_mem)?;
    let sealed_memory = mem.seal();
    let id = rt.test_clocks.next_id.fetch_add(1, Ordering::Relaxed);
    let inserted = rt.test_clocks.clocks.with(|slot| {
        let idx = ensure_clocks_index(slot, rt)?;
        idx.insert(id, ManagedTestClock { clock, sealed_memory })
            .map_err(|(_, dropped)| {
                close_managed_test_clock(dropped);
                (
                    MandrillStatus::NoSlot,
                    "PreparedTestClock index capacity exhausted",
                )
            })
    });
    inserted.map(|_| id)
}

/// Observe current virtual time (ns) of `PreparedTestClock`.
pub fn test_clock_now_ns(rt: &MandrillRuntimeInner, clock_id: u64) -> BridgeResult<u64> {
    rt.test_clocks.clocks.with(|m| {
        let entry = m
            .as_ref()
            .and_then(|idx| idx.get(&clock_id))
            .ok_or((MandrillStatus::NotFound, "PreparedTestClock not found"))?;
        Ok(u64::try_from(entry.clock.now().as_nanos()).unwrap_or(u64::MAX))
    })
}

/// Count currently pending timers registered on `PreparedTestClock`.
pub fn test_clock_pending(rt: &MandrillRuntimeInner, clock_id: u64) -> BridgeResult<usize> {
    rt.test_clocks.clocks.with(|m| {
        let entry = m
            .as_ref()
            .and_then(|idx| idx.get(&clock_id))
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
            .as_ref()
            .and_then(|idx| idx.get(&clock_id))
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
    let sleep = rt
        .env
        .prepared_clock
        .reserve_sleep(timeout)
        .map_err(|err| (map_clock_err(&err), "PreparedTestClock timeout sleep refused"))?;
    let eff: Effect<u64, MandrillStatus, MandrillRuntimeEnv> = effect_try_future! {
        once;
        body: move |cancel| async move {
            let outcome = await_with_prepared_timeout(advance, sleep, cancel).await?;
            outcome.map_err(|e| map_prepared_test_clock_err(&e).0)?;
            Ok(u64::try_from(clock.now().as_nanos()).unwrap_or(u64::MAX))
        },
        on_error: core::convert::identity,
    };
    rt.run_sync_effect(&eff, "PreparedTestClock advance failed")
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
            .as_ref()
            .and_then(|idx| idx.get(&clock_id))
            .ok_or((MandrillStatus::NotFound, "PreparedTestClock not found"))?;
        entry
            .clock
            .sleep(Duration::from_nanos(delay_ns))
            .map_err(|e| map_prepared_test_clock_err(&e))
    })?;
    let (trace_id_hi, trace_id_lo, _) = crate::otel::call_trace_triplet();
    let program: Effect<(), MandrillStatus, OpEnv> = effect_try_future! {
        once;
        body: move |cancel| async move {
            let tick = wait
                .with_cancellation(cancel)
                .await
                .map_err(|err| map_prepared_test_clock_err(&err).0)?;
            drop(tick);
            Ok(())
        },
        on_error: core::convert::identity,
    };
    rt.spawn_cancellable_driver(
        op_id,
        "tokio",
        "test_clock_sleep",
        clock_id,
        move |env, op_cancel| {
            run_timer_effect_and_emit(
                env,
                op_cancel,
                program,
                op_id,
                clock_id,
                trace_id_hi,
                trace_id_lo,
            )
        },
    )
}

/// Destroy a `PreparedTestClock` handle and release its sealed memory.
pub fn test_clock_destroy(rt: &MandrillRuntimeInner, clock_id: u64) -> BridgeResult<()> {
    let (_, entry) = rt
        .test_clocks
        .clocks
        .with(|m| m.as_mut().and_then(|idx| idx.remove(&clock_id)))
        .ok_or((MandrillStatus::NotFound, "PreparedTestClock not found"))?;
    close_managed_test_clock(entry);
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

fn format_tmp_path(path: &str, pid: u32, op_id: u64, seq: u64) -> Result<TmpPath, MandrillStatus> {
    let mut stack = StackBuf::<TMP_PATH_STACK_BYTES>::new();
    if write!(stack, "{path}.mandrill-tmp-{pid}-{op_id}-{seq}").is_ok() {
        return Ok(TmpPath {
            stack,
            overflow: None,
        });
    }
    let cap = path
        .len()
        .checked_add(TMP_PATH_EXTRA_BYTES)
        .ok_or(MandrillStatus::InvalidArg)?;
    let mut heap = String::new();
    heap.try_reserve_exact(cap)
        .map_err(|_| MandrillStatus::MemoryUnderbudget)?;
    write!(heap, "{path}.mandrill-tmp-{pid}-{op_id}-{seq}")
        .map_err(|_| MandrillStatus::InternalDefect)?;
    Ok(TmpPath {
        stack: StackBuf::<TMP_PATH_STACK_BYTES>::new(),
        overflow: Some(heap),
    })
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
    let tmp_path = format_tmp_path(path, pid, op_id, seq)?;
    let tmp_str = tmp_path.as_str()?;
    let write_res = (|| -> Result<(), MandrillStatus> {
        let mut file = File::create(tmp_str).map_err(|e| map_io_err(&e))?;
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
        fs::rename(tmp_str, path).map_err(|e| map_io_err(&e))
    })();
    if write_res.is_err() {
        let _ = fs::remove_file(tmp_str);
    }
    write_res?;
    Ok(u64::try_from(data.len()).unwrap_or(u64::MAX))
}

fn read_metadata_cancellable(
    path: &str,
    cancel: &Cancellation,
) -> Result<(u64, BlockingPayload), MandrillStatus> {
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
    let mut payload = StackBuf::<METADATA_STACK_BYTES>::new();
    write!(
        payload,
        "size={size}\tis_file={is_file}\tis_dir={is_dir}\treadonly={readonly}\tmodified_ms={modified_ms}"
    )
    .map_err(|_| MandrillStatus::InternalDefect)?;
    Ok((size, BlockingPayload::Inline(payload)))
}

async fn run_blocking_effect_and_emit(
    env: Arc<MandrillRuntimeEnv>,
    op_cancel: Cancellation,
    program: Effect<(u64, BlockingPayload), MandrillStatus, OpEnv>,
    op_id: u64,
    trace_id_hi: u64,
    trace_id_lo: u64,
) {
    let outcome = env.run_cancellable_framed(op_cancel, program).await;
    push_blocking_bytes_event(&env, op_id, 0, trace_id_hi, trace_id_lo, outcome).await;
}

fn observe_blocking_defect(env: &MandrillRuntimeEnv, op_id: u64, kind: &'static str) {
    env.otel_emit_borrowed(
        LogLevel::Error,
        "effect_tokio::task",
        "tokio.task.defect",
        &[
            ("op_id", SinkFieldValue::U64(op_id)),
            ("kind", SinkFieldValue::Str(kind)),
        ],
    );
}

fn observe_blocking_no_slot(env: &MandrillRuntimeEnv, op_id: u64) {
    let active = env.blocking.active();
    env.otel_emit_borrowed(
        LogLevel::Warn,
        "effect_tokio::blocking",
        "tokio.blocking.saturated",
        &[
            ("op_id", SinkFieldValue::U64(op_id)),
            ("active", SinkFieldValue::I64(usize_to_i64_sat(active))),
        ],
    );
}

fn build_blocking_bytes_event(
    env: &MandrillRuntimeEnv,
    op_id: u64,
    aux_id: u64,
    outcome: Result<Exit<(u64, BlockingPayload), MandrillStatus>, effect::memory::MemoryError>,
) -> MandrillEvent {
    let make_err = |st: MandrillStatus| MandrillEvent {
        kind: MandrillEventKind::BlockingOpComplete as u32,
        status: st.as_i32(),
        op_id,
        ..MandrillEvent::empty()
    };
    match outcome {
        Ok(Exit::Success((resolved_aux, payload))) => {
            let eff_aux = if resolved_aux > 0 { resolved_aux } else { aux_id };
            let bytes = payload.as_slice();
            if bytes.is_empty() {
                return MandrillEvent {
                    kind: MandrillEventKind::BlockingOpComplete as u32,
                    status: MandrillStatus::Ok.as_i32(),
                    op_id,
                    aux_id: eff_aux,
                    ..MandrillEvent::empty()
                };
            }
            match env.payloads.pin(bytes) {
                Ok((resource_id, payload_ptr, payload_len)) => MandrillEvent {
                    kind: MandrillEventKind::BlockingOpComplete as u32,
                    status: MandrillStatus::Ok.as_i32(),
                    op_id,
                    resource_id,
                    aux_id: eff_aux,
                    payload_len,
                    payload_ptr,
                    ..MandrillEvent::empty()
                },
                Err(st) => make_err(st),
            }
        }
        Ok(Exit::Fail(st)) => make_err(st),
        Ok(Exit::Interrupted) => make_err(MandrillStatus::Cancelled),
        Ok(Exit::Die(_)) => {
            observe_blocking_defect(env, op_id, "blocking_die");
            make_err(MandrillStatus::InternalDefect)
        }
        Ok(Exit::FinalizationFailed(_)) => {
            observe_blocking_defect(env, op_id, "blocking_finalization_failed");
            make_err(MandrillStatus::InternalDefect)
        }
        Err(mem) => {
            let st = map_memory_status(mem);
            if st == MandrillStatus::NoSlot {
                observe_blocking_no_slot(env, op_id);
            }
            make_err(st)
        }
    }
}

async fn push_blocking_bytes_event(
    env: &Arc<MandrillRuntimeEnv>,
    op_id: u64,
    aux_id: u64,
    trace_id_hi: u64,
    trace_id_lo: u64,
    outcome: Result<Exit<(u64, BlockingPayload), MandrillStatus>, effect::memory::MemoryError>,
) {
    let mut event = build_blocking_bytes_event(env, op_id, aux_id, outcome);
    event.trace_id_hi = trace_id_hi;
    event.trace_id_lo = trace_id_lo;
    let pinned_id = if event.status == MandrillStatus::Ok.as_i32() {
        event.resource_id
    } else {
        0
    };
    let pushed = matches!(
        env.run_framed(EventRing::push_effect(event)).await,
        Ok(Exit::Success(()))
    );
    if !pushed && pinned_id > 0 {
        let _ = env.payloads.release(pinned_id);
    }
}

fn observe_blocking_saturation(rt: &MandrillRuntimeInner, op_id: u64) {
    let active = rt.env.blocking.active();
    let cap = usize::try_from(rt.config.tokio_blocking_admission).unwrap_or(usize::MAX);
    if active >= cap {
        rt.env.otel_emit_borrowed(
            LogLevel::Warn,
            "effect_tokio::blocking",
            "tokio.blocking.saturated",
            &[
                ("op_id", SinkFieldValue::U64(op_id)),
                ("active", SinkFieldValue::I64(usize_to_i64_sat(active))),
                ("cap", SinkFieldValue::I64(usize_to_i64_sat(cap))),
            ],
        );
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
    observe_blocking_saturation(rt, op_id);
    let (trace_id_hi, trace_id_lo, _) = crate::otel::call_trace_triplet();
    let path_owned = path.to_owned();
    let read_eff = effect_try_blocking! {
        body: move |cancel| {
            read_bounded_file_cancellable(&path_owned, max_bytes, &cancel)
                .map(|b| (0, BlockingPayload::Bytes(b)))
        },
        on_error: core::convert::identity,
    };
    rt.spawn_cancellable_driver(
        op_id,
        "tokio",
        "blocking_file_read",
        0,
        move |env, op_cancel| {
            run_blocking_effect_and_emit(env, op_cancel, read_eff, op_id, trace_id_hi, trace_id_lo)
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
    observe_blocking_saturation(rt, op_id);
    let (trace_id_hi, trace_id_lo, _) = crate::otel::call_trace_triplet();
    let path_owned = path.to_owned();
    let data: Arc<[u8]> = Arc::from(bytes);
    let write_eff = effect_try_blocking! {
        body: move |cancel| {
            write_atomic_file_cancellable(&path_owned, &data, op_id, &cancel)
                .map(|written| (written, BlockingPayload::Empty))
        },
        on_error: core::convert::identity,
    };
    rt.spawn_cancellable_driver(
        op_id,
        "tokio",
        "blocking_file_write_atomic",
        0,
        move |env, op_cancel| {
            run_blocking_effect_and_emit(env, op_cancel, write_eff, op_id, trace_id_hi, trace_id_lo)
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
    observe_blocking_saturation(rt, op_id);
    let (trace_id_hi, trace_id_lo, _) = crate::otel::call_trace_triplet();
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
        move |env, op_cancel| {
            run_blocking_effect_and_emit(env, op_cancel, meta_eff, op_id, trace_id_hi, trace_id_lo)
        },
    )
}
