//! Regional `effect::PreparedQueue<MandrillEvent>` completion ring, bounded in-flight
//! operation tracker (`mandrill_runtime_inflight_ops`), and W3C trace correlation.

use crate::abi::{MandrillEvent, MandrillStatus};
use crate::ffi::{BridgeResult, map_memory_status};
use crate::memory::EventRingShape;
use crate::runtime::{MandrillRuntimeEnv, timeout_on_clock};
use core::fmt::Write as _;
use effect::memory::{FixedIndex, MemoryError, MetadataLock, PreparedMemory, RegionId};
use effect::{
    Cancellation, Effect, Exit, PreparedCleanupConfig, PreparedCleanupPool, PreparedPanicPool,
    PreparedQueue, QueueError, QueueShutdown, effect_future, effect_try_future,
};
use effect_tokio::PreparedTokioClock;
use std::future::Future;
use std::pin::Pin;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::task::{Context, Poll, Waker};
use std::time::{Duration, Instant};

/// Opt-in trace emitter strictly for `"mandrill_runtime::event_ring"` when `:trace-event-ring`
/// is explicitly enabled (`trace_enabled == true`), carrying W3C trace context `(hi, lo, span_id)`.
pub type RingTraceEmitter = Arc<dyn Fn(&str, u64, u64, u64) + Send + Sync>;

/// Fixed-capacity stack UTF-8 formatter (zero heap allocation, zero panics,
/// truncates cleanly at UTF-8 char boundaries when full).
pub struct StackFmt<const N: usize> {
    buf: [u8; N],
    len: usize,
}

impl<const N: usize> StackFmt<N> {
    /// Create an empty stack formatter.
    #[must_use]
    pub const fn new() -> Self {
        Self {
            buf: [0u8; N],
            len: 0,
        }
    }

    /// Borrow the formatted UTF-8 prefix.
    #[must_use]
    pub fn as_str(&self) -> &str {
        self.buf
            .get(..self.len)
            .and_then(|bytes| core::str::from_utf8(bytes).ok())
            .unwrap_or("")
    }
}

impl<const N: usize> core::fmt::Write for StackFmt<N> {
    fn write_str(&mut self, s: &str) -> core::fmt::Result {
        let rem = N.saturating_sub(self.len);
        if rem == 0 {
            return Ok(());
        }
        let mut take = s.len().min(rem);
        while take > 0 && !s.is_char_boundary(take) {
            take -= 1;
        }
        let end = self.len.saturating_add(take);
        if let Some(src) = s.as_bytes().get(..take)
            && let Some(dst) = self.buf.get_mut(self.len..end)
        {
            dst.copy_from_slice(src);
            self.len = end;
        }
        Ok(())
    }
}

/// Non-colliding internal in-flight operation ID namespaces for long-lived background actors
/// that do not carry a user-supplied `op_id`.
pub const SQL_TX_OP_BASE: u64 = 0x8000_0000_0000_0000;
pub const HTTP_SYNTH_OP_BASE: u64 = 0x9000_0000_0000_0000;
pub const HTTP_LIVE_OP_BASE: u64 = 0xA000_0000_0000_0000;
pub const CACHE_ACTOR_OP_BASE: u64 = 0xB000_0000_0000_0000;
pub const EFFECT_ACTOR_OP_BASE: u64 = 0xD000_0000_0000_0000;

/// Bounded regional record of an active asynchronous operation submitted to the runtime.
#[derive(Clone, Copy)]
pub struct InFlightOp {
    pub(crate) subsystem: &'static str,
    pub(crate) label: &'static str,
    pub(crate) resource_id: u64,
    pub(crate) started: Instant,
    pub(crate) trace_id_hi: u64,
    pub(crate) trace_id_lo: u64,
    pub(crate) span_id: u64,
}

type InFlightPayload = (Arc<MandrillRuntimeEnv>, u64);

/// RAII drop guard backed by `effect::effect_drop_guard!`, guaranteeing deterministic
/// `end_inflight(op_id)` on normal exit, cancellation, abort, or unwind.
pub struct InFlightGuard {
    _guard: core::mem::DropGuard<InFlightPayload, fn(InFlightPayload)>,
}

fn retire_inflight((env, op_id): (Arc<MandrillRuntimeEnv>, u64)) {
    env.event_ring.end_inflight(op_id);
    env.unregister_op_cancellation(op_id);
}

fn retire_inflight_no_cancel((env, op_id): (Arc<MandrillRuntimeEnv>, u64)) {
    env.event_ring.end_inflight(op_id);
}

/// Metadata describing an active in-flight asynchronous operation on `EventRing`.
#[derive(Clone, Copy)]
pub struct InFlightMeta {
    pub op_id: u64,
    pub subsystem: &'static str,
    pub label: &'static str,
    pub resource_id: u64,
    pub trace_id_hi: u64,
    pub trace_id_lo: u64,
    pub span_id: u64,
}

impl InFlightGuard {
    /// Register an active in-flight operation with trace correlation and return its drop guard.
    pub fn begin(env: Arc<MandrillRuntimeEnv>, meta: InFlightMeta) -> Self {
        env.event_ring.begin_inflight_with_trace(meta);
        Self {
            _guard: effect::effect_drop_guard! {
                value: (env, meta.op_id),
                cleanup: retire_inflight as fn((Arc<MandrillRuntimeEnv>, u64)),
            },
        }
    }

    /// Register a long-lived background actor in `EventRing::inflight` without touching
    /// per-op cancellation registration on drop.
    pub fn begin_actor(env: Arc<MandrillRuntimeEnv>, meta: InFlightMeta) -> Self {
        env.event_ring.begin_inflight_with_trace(meta);
        Self {
            _guard: effect::effect_drop_guard! {
                value: (env, meta.op_id),
                cleanup: retire_inflight_no_cancel as fn((Arc<MandrillRuntimeEnv>, u64)),
            },
        }
    }
}

/// Regional FIFO completion ring backed strictly by `effect::PreparedQueue<MandrillEvent>`.
pub struct EventRing {
    queue: PreparedQueue<MandrillEvent>,
    closed: AtomicBool,
    trace_enabled: AtomicBool,
    ring_depth: AtomicUsize,
    inflight: MetadataLock<FixedIndex<'static, u64, InFlightOp>>,
    trace_emitter: MetadataLock<Option<RingTraceEmitter>>,
}

impl EventRing {
    /// Prepare the completion queue, its panic/cleanup pools, and in-flight index in `region`.
    pub(crate) fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        shape: &EventRingShape,
    ) -> Result<Self, MemoryError> {
        let panics = PreparedPanicPool::prepare(memory, region, shape.panic_config)?;
        let cleanup_pool = PreparedCleanupPool::<QueueError>::prepare(
            memory,
            region,
            shape.cleanup_accumulators,
            shape.cleanup_entries,
        )?;
        let cleanup_frames = memory.frames(
            region,
            shape.cleanup_accumulators,
            PreparedCleanupPool::<QueueError>::frame_layout(),
        )?;
        let cleanup = PreparedCleanupConfig::new(cleanup_pool, cleanup_frames);
        let queue = PreparedQueue::prepare(
            memory,
            region,
            shape.logical,
            shape.capacity,
            &cleanup,
            &panics,
        )?;
        let inflight = FixedIndex::prepare(memory.allocator(region)?, shape.inflight_capacity)?;
        Ok(Self {
            queue,
            closed: AtomicBool::new(false),
            trace_enabled: AtomicBool::new(false),
            ring_depth: AtomicUsize::new(0),
            inflight: MetadataLock::new(inflight),
            trace_emitter: MetadataLock::new(None),
        })
    }

    /// Return whether opt-in `mandrill_runtime::event_ring` diagnostic tracing is enabled.
    #[must_use]
    pub(crate) fn is_trace_enabled(&self) -> bool {
        self.trace_enabled.load(Ordering::Relaxed)
    }

    /// Install the `OtelBackend`-backed opt-in trace emitter strictly for `mandrill_runtime::event_ring`.
    pub(crate) fn set_trace_emitter(&self, emitter: Option<RingTraceEmitter>) {
        self.trace_emitter.with(|slot| *slot = emitter);
    }

    /// Emit an opt-in `mandrill_runtime::event_ring` trace line from a borrowed `&str`
    /// ONLY when `trace_enabled` is true (zero heap allocation).
    pub(crate) fn emit_ring_trace_str(
        &self,
        trace_id_hi: u64,
        trace_id_lo: u64,
        span_id: u64,
        msg: &str,
    ) {
        if !self.trace_enabled.load(Ordering::Relaxed) {
            return;
        }
        let emitter = self.trace_emitter.with(|slot| slot.clone());
        if let Some(emit) = emitter {
            emit(msg, trace_id_hi, trace_id_lo, span_id);
        }
    }

    /// Emit a prebuilt opt-in `mandrill_runtime::event_ring` trace line ONLY when `trace_enabled` is true.
    pub(crate) fn emit_ring_debug(&self, message: &str) {
        self.emit_ring_trace_str(0, 0, 0, message);
    }

    /// Unified enqueue path conserving `ring_depth` and emitting opt-in enqueue tracing on push.
    async fn offer_and_track(&self, event: MandrillEvent) -> Exit<(), QueueError> {
        let trace = self.trace_enabled.load(Ordering::Relaxed);
        let op_id = event.op_id;
        let kind = event.kind;
        let trace_id_hi = event.trace_id_hi;
        let trace_id_lo = event.trace_id_lo;
        match self.queue.offer_native(move || event) {
            Ok(offer) => {
                let exit = offer.await;
                if matches!(exit, Exit::Success(())) {
                    let depth = self.ring_depth.fetch_add(1, Ordering::Relaxed) + 1;
                    if trace {
                        let mut buf = StackFmt::<256>::new();
                        let _ = write!(
                            buf,
                            "event_ring enqueue op_id={op_id} kind={kind} ring_depth={depth} trace_id_hi={trace_id_hi} trace_id_lo={trace_id_lo}"
                        );
                        self.emit_ring_trace_str(trace_id_hi, trace_id_lo, 0, buf.as_str());
                    }
                }
                exit
            }
            Err((MemoryError::Closed, _)) => Exit::Fail(QueueError::Shutdown),
            Err((err, _)) => Exit::Die(err.into()),
        }
    }

    /// Construct an `Effect` that enqueues `event` via the unified `EventRing` path,
    /// conserving `ring_depth` and emitting enqueue tracing identically to [`Self::push_async`].
    pub(crate) fn push_effect(event: MandrillEvent) -> Effect<(), QueueError, MandrillRuntimeEnv> {
        effect_future! {
            exit_with_context;
            body: move |env: Arc<MandrillRuntimeEnv>, _ctx| async move {
                env.event_ring.offer_and_track(event).await
            },
        }
    }

    /// Enqueue `event` from an async context, updating `ring_depth` and emitting enqueue tracing.
    pub(crate) async fn push_async(&self, event: MandrillEvent) -> Result<(), MandrillStatus> {
        match self.offer_and_track(event).await {
            Exit::Success(()) => Ok(()),
            Exit::Fail(QueueError::Shutdown) => Err(MandrillStatus::Closed),
            Exit::Interrupted => Err(MandrillStatus::Cancelled),
            Exit::Die(defect) => Err(defect
                .memory_error()
                .map_or(MandrillStatus::InternalDefect, map_memory_status)),
            Exit::FinalizationFailed(_) => Err(MandrillStatus::InternalDefect),
        }
    }

    fn decrement_depth_and_trace_dequeue(&self, ev: &MandrillEvent) {
        let prev = self
            .ring_depth
            .try_update(Ordering::Relaxed, Ordering::Relaxed, |n| {
                Some(n.saturating_sub(1))
            })
            .unwrap_or(0);
        let depth = prev.saturating_sub(1);
        if ev.op_id != 0
            && ev.kind != crate::abi::MandrillEventKind::CmsCapabilityCall as u32
            && ev.kind != crate::abi::MandrillEventKind::OtelExportRequest as u32
        {
            // Deterministically retire terminal op_id before `wait_batch` returns so callers
            // observing the drained queue never race with worker-thread guard teardown.
            self.end_inflight(ev.op_id);
        }
        if self.trace_enabled.load(Ordering::Relaxed) {
            let mut buf = StackFmt::<256>::new();
            let _ = write!(
                buf,
                "event_ring dequeue op_id={} kind={} ring_depth={depth} trace_id_hi={} trace_id_lo={}",
                ev.op_id, ev.kind, ev.trace_id_hi, ev.trace_id_lo
            );
            self.emit_ring_trace_str(ev.trace_id_hi, ev.trace_id_lo, 0, buf.as_str());
        }
    }

    async fn take_first_event(
        &self,
        clock: &PreparedTokioClock,
        cancel: Cancellation,
        timeout_ms: u32,
        trace: bool,
    ) -> BridgeResult<Option<MandrillEvent>> {
        if let Some(ev) = self.try_take_ready()? {
            return Ok(Some(ev));
        }
        if timeout_ms == 0 {
            return Ok(None);
        }
        let take = self
            .queue
            .take_native()
            .map_err(|e| (map_memory_status(e), "event ring take reservation refused"))?;
        match timeout_on_clock(clock, Duration::from_millis(u64::from(timeout_ms)), cancel, take)
            .await
        {
            Ok(Exit::Success(item)) => {
                let ev = item.into_inner();
                self.decrement_depth_and_trace_dequeue(&ev);
                Ok(Some(ev))
            }
            Ok(Exit::Fail(QueueError::Shutdown)) => {
                if trace {
                    self.emit_ring_debug("event_ring wait_batch closed");
                }
                Err((MandrillStatus::Closed, "event ring closed"))
            }
            Ok(Exit::Interrupted) => {
                Err((MandrillStatus::Cancelled, "event ring wait interrupted"))
            }
            Ok(Exit::Die(_) | Exit::FinalizationFailed(_)) => {
                Err((MandrillStatus::InternalDefect, "event ring take defect"))
            }
            Err(_) => Ok(None),
        }
    }

    fn drain_ready_into(&self, out: &mut [MandrillEvent]) -> BridgeResult<usize> {
        let mut count = 1usize;
        for slot in out.iter_mut().skip(1) {
            match self.try_take_ready() {
                Ok(Some(ev)) => {
                    *slot = ev;
                    count += 1;
                }
                Ok(None) | Err((MandrillStatus::Closed, _)) => break,
                Err(err) => return Err(err),
            }
        }
        Ok(count)
    }

    fn wait_batch_empty_err(&self, trace: bool) -> (MandrillStatus, &'static str) {
        if self.closed.load(Ordering::Acquire) {
            if trace {
                self.emit_ring_debug("event_ring wait_batch closed");
            }
            (MandrillStatus::Closed, "event ring closed")
        } else {
            (MandrillStatus::Timeout, "event ring wait timeout")
        }
    }

    fn trace_batch_delivered(&self, count: usize, trace: bool) {
        if trace {
            let mut buf = StackFmt::<256>::new();
            let _ = write!(
                buf,
                "event_ring wait_batch delivered count={count} ring_depth={}",
                self.ring_depth.load(Ordering::Relaxed)
            );
            self.emit_ring_trace_str(0, 0, 0, buf.as_str());
        }
    }

    /// Construct an `Effect` that waits up to `timeout_ms` for the first ready event from
    /// `EventRing` using `PreparedTokioClock` and `MandrillRuntimeEnv`'s cancellation.
    pub(crate) fn wait_batch_effect(
        timeout_ms: u32,
    ) -> Effect<MandrillEvent, (MandrillStatus, &'static str), MandrillRuntimeEnv> {
        effect_try_future! {
            with_env;
            body: move |env: Arc<MandrillRuntimeEnv>, _effect_cancel: Cancellation| async move {
                let cancel = env.cancellation.try_clone().map_err(|e| {
                    (
                        map_memory_status(e),
                        "wait_batch cancellation clone refused",
                    )
                })?;
                let trace = env.event_ring.is_trace_enabled();
                env.event_ring
                    .take_first_event(&env.prepared_clock, cancel, timeout_ms, trace)
                    .await?
                    .map_or_else(|| Err(env.event_ring.wait_batch_empty_err(trace)), Ok)
            },
        }
    }

    /// Place `first_ev` into `out[0]`, synchronously drain additional ready events into `out`,
    /// and emit opt-in batch-delivery tracing.
    pub(crate) fn finish_wait_batch(
        &self,
        first_ev: MandrillEvent,
        out: &mut [MandrillEvent],
    ) -> BridgeResult<usize> {
        if let Some(slot) = out.first_mut() {
            *slot = first_ev;
        }
        let count = self.drain_ready_into(out)?;
        let trace = self.trace_enabled.load(Ordering::Relaxed);
        self.trace_batch_delivered(count, trace);
        Ok(count)
    }

    /// Non-blocking single poll against `PreparedQueue::take_native()`.
    fn try_take_ready(&self) -> BridgeResult<Option<MandrillEvent>> {
        let mut take = self
            .queue
            .take_native()
            .map_err(|e| (map_memory_status(e), "event ring non-blocking take refused"))?;
        let waker = Waker::noop();
        let mut cx = Context::from_waker(waker);
        match Pin::new(&mut take).poll(&mut cx) {
            Poll::Ready(Exit::Success(item)) => {
                let ev = item.into_inner();
                self.decrement_depth_and_trace_dequeue(&ev);
                Ok(Some(ev))
            }
            Poll::Ready(Exit::Fail(QueueError::Shutdown)) => {
                if self.trace_enabled.load(Ordering::Relaxed) {
                    self.emit_ring_debug("event_ring try_take_ready closed");
                }
                Err((MandrillStatus::Closed, "event ring closed"))
            }
            Poll::Ready(Exit::Interrupted) => {
                Err((MandrillStatus::Cancelled, "event ring interrupted"))
            }
            Poll::Ready(Exit::Die(_) | Exit::FinalizationFailed(_)) => {
                Err((MandrillStatus::InternalDefect, "event ring take defect"))
            }
            Poll::Pending => Ok(None),
        }
    }

    /// Register an active async op with explicit W3C trace correlation for live observability.
    pub fn begin_inflight_with_trace(&self, meta: InFlightMeta) {
        if meta.op_id == 0 {
            return;
        }
        let op = InFlightOp {
            subsystem: meta.subsystem,
            label: meta.label,
            resource_id: meta.resource_id,
            started: Instant::now(),
            trace_id_hi: meta.trace_id_hi,
            trace_id_lo: meta.trace_id_lo,
            span_id: meta.span_id,
        };
        let _ = self.inflight.with(|idx| idx.insert(meta.op_id, op));
        if self.trace_enabled.load(Ordering::Relaxed) {
            let mut buf = StackFmt::<256>::new();
            let _ = write!(
                buf,
                "event_ring inflight start op_id={} subsystem={} label={} resource_id={} trace_id_hi={} trace_id_lo={} span_id={}",
                meta.op_id,
                meta.subsystem,
                meta.label,
                meta.resource_id,
                meta.trace_id_hi,
                meta.trace_id_lo,
                meta.span_id
            );
            self.emit_ring_trace_str(
                meta.trace_id_hi,
                meta.trace_id_lo,
                meta.span_id,
                buf.as_str(),
            );
        }
    }

    /// Mark an active async op completed and emit opt-in ring duration telemetry when enabled.
    pub(crate) fn end_inflight(&self, op_id: u64) {
        if op_id == 0 {
            return;
        }
        let removed = self.inflight.with(|idx| idx.remove(&op_id));
        if let Some((_, op)) = removed
            && self.trace_enabled.load(Ordering::Relaxed)
        {
            let duration_us = u64::try_from(op.started.elapsed().as_micros()).unwrap_or(u64::MAX);
            let mut buf = StackFmt::<256>::new();
            let _ = write!(
                buf,
                "event_ring inflight complete op_id={op_id} subsystem={} label={} resource_id={} duration_us={duration_us} trace_id_hi={} trace_id_lo={} span_id={}",
                op.subsystem,
                op.label,
                op.resource_id,
                op.trace_id_hi,
                op.trace_id_lo,
                op.span_id
            );
            self.emit_ring_trace_str(op.trace_id_hi, op.trace_id_lo, op.span_id, buf.as_str());
        }
    }

    /// Toggle `EventRing` enqueue/dequeue/in-flight tracing (`mandrill_otel_configure_tracing` bit 0).
    pub(crate) fn set_trace_enabled(&self, enabled: bool) {
        self.trace_enabled.store(enabled, Ordering::Release);
    }

    /// Render active in-flight ops as deterministic 7-column TSV preceded by a `ring_depth`/`in_flight` header.
    #[must_use]
    pub(crate) fn snapshot_inflight_tsv(&self) -> String {
        let now = Instant::now();
        let depth = self.ring_depth.load(Ordering::Relaxed);
        let mut out = String::new();
        self.inflight.with(|idx| {
            let active = idx.len();
            let _ = writeln!(out, "ring_depth={depth}\tin_flight={active}");
            for (op_id, op) in idx.entries() {
                let age_ms = now.saturating_duration_since(op.started).as_millis();
                let _ = writeln!(
                    out,
                    "{op_id}\t{}\t{}\t{}\t{age_ms}\t{:016x}{:016x}\t{:016x}",
                    op.subsystem,
                    op.label,
                    op.resource_id,
                    op.trace_id_hi,
                    op.trace_id_lo,
                    op.span_id
                );
            }
        });
        out
    }

    /// Clear remaining in-flight records and drain/close the queue during shutdown.
    pub(crate) fn shutdown(&self) {
        self.closed.store(true, Ordering::Release);
        self.ring_depth.store(0, Ordering::Release);
        self.inflight.with(FixedIndex::clear);
        let _ = self.queue.shutdown_now(QueueShutdown::Drain);
        let _ = self.queue.shutdown_now(QueueShutdown::Discard);
    }
}
