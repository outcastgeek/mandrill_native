//! Regional `effect::PreparedQueue<MandrillEvent>` completion ring, bounded in-flight
//! operation tracker (`mandrill_runtime_inflight_ops`), and W3C trace correlation.

use crate::abi::{MandrillEvent, MandrillStatus};
use crate::ffi::{BridgeResult, map_memory_status};
use crate::memory::EventRingShape;
use crate::runtime::{MandrillRuntimeEnv, timeout_on_clock, usize_to_i64_sat};
use core::fmt::Write as _;
use effect::memory::{FixedIndex, MemoryError, MetadataLock, PreparedMemory, RegionId};
use effect::{
    Cancellation, Effect, Exit, GaugeValue, JsonWriter, LogLevel, MetricKind, MetricValue,
    PreparedCleanupConfig, PreparedCleanupPool, PreparedPanicPool, PreparedQueue, QueueError,
    QueueShutdown, effect_future, effect_try_future,
};
use effect_otel::Value;
use effect_tokio::PreparedTokioClock;
use effect_tracing::SinkFieldValue;
use std::future::Future;
use std::pin::Pin;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::task::{Context, Poll, Waker};
use std::time::{Duration, Instant};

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

impl<const N: usize> From<StackFmt<N>> for Value {
    fn from(val: StackFmt<N>) -> Self {
        Self::String(val.as_str().to_owned().into())
    }
}

/// Non-colliding internal in-flight operation ID namespaces for long-lived background actors
/// that do not carry a user-supplied `op_id`.
pub const SQL_TX_OP_BASE: u64 = 0x8000_0000_0000_0000;
pub const HTTP_SYNTH_OP_BASE: u64 = 0x9000_0000_0000_0000;
pub const HTTP_LIVE_OP_BASE: u64 = 0xA000_0000_0000_0000;
pub const CACHE_ACTOR_OP_BASE: u64 = 0xB000_0000_0000_0000;
pub const EFFECT_ACTOR_OP_BASE: u64 = 0xD000_0000_0000_0000;

/// Explicit 3-leg lifecycle state of an active asynchronous operation on `EventRing`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum InFlightState {
    /// Submitted to the runtime; awaiting worker poll pickup.
    PendingWorker,
    /// Actively executing on a Rust Tokio/Rayon worker.
    Running,
    /// Awaiting Common Lisp reverse-callback or response settlement.
    AwaitingClReverse,
    /// Completed on the Rust worker; completion event awaiting CL `wait_batch` pickup.
    CompletedUnclaimed,
    /// Cooperative cancellation requested; awaiting unwind and drain.
    Cancelling,
}

impl InFlightState {
    /// Canonical lowercase `snake_case` wire label for TSV/JSON snapshots.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::PendingWorker => "pending_worker",
            Self::Running => "running",
            Self::AwaitingClReverse => "awaiting_cl_reverse",
            Self::CompletedUnclaimed => "completed_unclaimed",
            Self::Cancelling => "cancelling",
        }
    }
}

/// Bounded regional record of an active asynchronous operation submitted to the runtime.
#[derive(Clone, Copy)]
pub struct InFlightOp {
    pub(crate) subsystem: &'static str,
    pub(crate) label: &'static str,
    pub(crate) op_kind: &'static str,
    pub(crate) resource_id: u64,
    pub(crate) enqueued_at: Instant,
    pub(crate) started_at: Option<Instant>,
    pub(crate) completed_at: Option<Instant>,
    pub(crate) state: InFlightState,
    pub(crate) cancel_requested: bool,
    pub(crate) trace_id_hi: u64,
    pub(crate) trace_id_lo: u64,
    pub(crate) span_id: u64,
    pub(crate) parent_span_id: u64,
}

impl InFlightOp {
    /// Compute `(age_ms, queue_wait_ms, exec_ms, pickup_wait_ms)` at `now`.
    #[must_use]
    pub(crate) fn timings_ms(&self, now: Instant) -> (u64, u64, u64, u64) {
        let to_ms = |dur: Duration| u64::try_from(dur.as_millis()).unwrap_or(u64::MAX);
        let age_ms = to_ms(now.saturating_duration_since(self.enqueued_at));
        let queue_wait_ms = to_ms(
            self.started_at
                .unwrap_or(now)
                .saturating_duration_since(self.enqueued_at),
        );
        let exec_ms = self.started_at.map_or(0, |started| {
            to_ms(
                self.completed_at
                    .unwrap_or(now)
                    .saturating_duration_since(started),
            )
        });
        let pickup_wait_ms = self
            .completed_at
            .map_or(0, |done| to_ms(now.saturating_duration_since(done)));
        (age_ms, queue_wait_ms, exec_ms, pickup_wait_ms)
    }
}

/// Terminal 3-leg timing snapshot captured when an active `InFlightOp` retires.
#[derive(Clone, Copy)]
pub struct InFlightCompletion {
    pub(crate) op_id: u64,
    pub(crate) subsystem: &'static str,
    pub(crate) label: &'static str,
    pub(crate) op_kind: &'static str,
    pub(crate) queue_wait_ms: u64,
    pub(crate) exec_ms: u64,
    pub(crate) pickup_wait_ms: u64,
    pub(crate) remaining: usize,
}

type InFlightPayload = (Arc<MandrillRuntimeEnv>, u64);

/// RAII drop guard backed by `effect::effect_drop_guard!`, guaranteeing deterministic
/// `end_inflight(op_id)` on normal exit, cancellation, abort, or unwind.
pub struct InFlightGuard {
    _guard: core::mem::DropGuard<InFlightPayload, fn(InFlightPayload)>,
}

fn retire_inflight((env, op_id): (Arc<MandrillRuntimeEnv>, u64)) {
    if let Some(comp) = env.event_ring.take_inflight_completion(op_id) {
        env.observe_inflight_completion(&comp, false);
    }
    env.unregister_op_cancellation(op_id);
}

fn retire_inflight_no_cancel((env, op_id): (Arc<MandrillRuntimeEnv>, u64)) {
    if let Some(comp) = env.event_ring.take_inflight_completion(op_id) {
        env.observe_inflight_completion(&comp, false);
    }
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

fn emit_inflight_start(env: &MandrillRuntimeEnv, meta: &InFlightMeta, op_kind: &'static str) {
    if meta.op_id == 0 || !env.event_ring.is_trace_enabled() {
        return;
    }
    env.otel_emit_borrowed(
        LogLevel::Debug,
        "mandrill_runtime::event_ring",
        "event_ring.inflight.start",
        &[
            ("op_id", SinkFieldValue::U64(meta.op_id)),
            ("subsystem", SinkFieldValue::Str(meta.subsystem)),
            ("label", SinkFieldValue::Str(meta.label)),
            ("op_kind", SinkFieldValue::Str(op_kind)),
        ],
    );
}

impl InFlightGuard {
    /// Register an active in-flight operation with trace correlation and return its drop guard.
    pub fn begin(env: Arc<MandrillRuntimeEnv>, meta: InFlightMeta) -> Self {
        env.event_ring.begin_inflight_with_trace(meta);
        emit_inflight_start(&env, &meta, meta.label);
        Self {
            _guard: effect::effect_drop_guard! {
                value: (env, meta.op_id),
                cleanup: retire_inflight as fn((Arc<MandrillRuntimeEnv>, u64)),
            },
        }
    }

    /// Register an active in-flight operation with explicit `parent_span_id` and `op_kind`.
    pub fn begin_with_parent(
        env: Arc<MandrillRuntimeEnv>,
        meta: InFlightMeta,
        parent_span_id: u64,
        op_kind: &'static str,
    ) -> Self {
        env.event_ring
            .begin_inflight_with_parent(meta, parent_span_id, op_kind);
        emit_inflight_start(&env, &meta, op_kind);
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
        let (_, _, _, parent_span_id) = crate::otel::call_trace_quad();
        env.event_ring
            .begin_inflight_with_parent(meta, parent_span_id, "actor");
        env.event_ring.mark_inflight_running(meta.op_id);
        emit_inflight_start(&env, &meta, "actor");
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
    capacity: usize,
    closed: AtomicBool,
    trace_enabled: AtomicBool,
    high_water_warned: AtomicBool,
    ring_depth: AtomicUsize,
    inflight: MetadataLock<FixedIndex<'static, u64, InFlightOp>>,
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
        let capacity = shape.capacity.payloads;
        if capacity == 0 {
            return Err(MemoryError::InvalidLayout);
        }
        let inflight = FixedIndex::prepare(memory.allocator(region)?, shape.inflight_capacity)?;
        Ok(Self {
            queue,
            capacity,
            closed: AtomicBool::new(false),
            trace_enabled: AtomicBool::new(false),
            high_water_warned: AtomicBool::new(false),
            ring_depth: AtomicUsize::new(0),
            inflight: MetadataLock::new(inflight),
        })
    }

    fn observe_depth_after_push(&self, env: &MandrillRuntimeEnv, op_id: u64, depth: usize) {
        env.otel_record_metric_once(
            "mandrill_event_ring_depth",
            MetricKind::Gauge,
            &[],
            MetricValue::Gauge(GaugeValue::Integer(i128::from(
                u64::try_from(depth).unwrap_or(u64::MAX),
            ))),
        );
        if self.trace_enabled.load(Ordering::Relaxed) {
            env.otel_emit_borrowed(
                LogLevel::Debug,
                "mandrill_runtime::event_ring",
                "event_ring.enqueued",
                &[
                    ("op_id", SinkFieldValue::U64(op_id)),
                    ("depth", SinkFieldValue::I64(usize_to_i64_sat(depth))),
                    ("capacity", SinkFieldValue::I64(usize_to_i64_sat(self.capacity))),
                ],
            );
        }
        let pct = depth.saturating_mul(100) / self.capacity;
        if pct >= 85 && !self.high_water_warned.swap(true, Ordering::AcqRel) {
            env.otel_emit_borrowed(
                LogLevel::Warn,
                "mandrill_runtime::event_ring",
                "event_ring.high_watermark",
                &[
                    ("depth", SinkFieldValue::I64(usize_to_i64_sat(depth))),
                    ("capacity", SinkFieldValue::I64(usize_to_i64_sat(self.capacity))),
                    ("pct", SinkFieldValue::I64(usize_to_i64_sat(pct))),
                ],
            );
        }
        if depth >= self.capacity {
            env.otel_emit_borrowed(
                LogLevel::Warn,
                "mandrill_runtime::event_ring",
                "event_ring.saturated",
                &[
                    ("depth", SinkFieldValue::I64(usize_to_i64_sat(depth))),
                    ("capacity", SinkFieldValue::I64(usize_to_i64_sat(self.capacity))),
                    ("op_id", SinkFieldValue::U64(op_id)),
                ],
            );
        }
    }

    /// Emit `event_ring.orphan_cleaned` and increment `mandrill_event_ring_orphans_total`.
    pub(crate) fn observe_orphans(&self, env: &MandrillRuntimeEnv, orphaned_ops: usize) {
        if orphaned_ops == 0 {
            return;
        }
        let depth = self.ring_depth.load(Ordering::Relaxed);
        env.otel_emit_borrowed(
            LogLevel::Warn,
            "mandrill_runtime::event_ring",
            "event_ring.orphan_cleaned",
            &[
                ("orphaned_ops", SinkFieldValue::I64(usize_to_i64_sat(orphaned_ops))),
                ("ring_depth", SinkFieldValue::I64(usize_to_i64_sat(depth))),
            ],
        );
        env.otel_record_metric_once(
            "mandrill_event_ring_orphans_total",
            MetricKind::Counter,
            &[],
            MetricValue::Counter(u64::try_from(orphaned_ops).unwrap_or(u64::MAX)),
        );
    }

    /// Unified enqueue path conserving `ring_depth` and advancing terminal ops to `CompletedUnclaimed`.
    async fn offer_and_track(
        &self,
        env: Option<&MandrillRuntimeEnv>,
        event: MandrillEvent,
    ) -> Exit<(), QueueError> {
        let op_id = event.op_id;
        let kind = event.kind;
        match self.queue.offer_native(move || event) {
            Ok(offer) => {
                let exit = offer.await;
                if matches!(exit, Exit::Success(())) {
                    let depth = self.ring_depth.fetch_add(1, Ordering::Relaxed).saturating_add(1);
                    if op_id != 0
                        && kind != crate::abi::MandrillEventKind::CmsCapabilityCall as u32
                        && kind != crate::abi::MandrillEventKind::OtelExportRequest as u32
                    {
                        self.mark_inflight_completed(op_id);
                    }
                    if let Some(rt_env) = env {
                        self.observe_depth_after_push(rt_env, op_id, depth);
                    }
                }
                exit
            }
            Err((MemoryError::Closed, _)) => Exit::Fail(QueueError::Shutdown),
            Err((err, _)) => {
                if let Some(rt_env) = env {
                    let depth = self.ring_depth.load(Ordering::Relaxed);
                    rt_env.otel_emit_borrowed(
                        LogLevel::Warn,
                        "mandrill_runtime::event_ring",
                        "event_ring.saturated",
                        &[
                            ("depth", SinkFieldValue::I64(usize_to_i64_sat(depth))),
                            ("capacity", SinkFieldValue::I64(usize_to_i64_sat(self.capacity))),
                            ("op_id", SinkFieldValue::U64(op_id)),
                        ],
                    );
                }
                Exit::Die(err.into())
            }
        }
    }

    /// Construct an `Effect` that enqueues `event` via the unified `EventRing` path,
    /// conserving `ring_depth` and emitting enqueue tracing identically to [`Self::push_async`].
    pub(crate) fn push_effect(event: MandrillEvent) -> Effect<(), QueueError, MandrillRuntimeEnv> {
        effect_future! {
            exit_with_context;
            body: move |env: Arc<MandrillRuntimeEnv>, _ctx| async move {
                env.event_ring.offer_and_track(Some(env.as_ref()), event).await
            },
        }
    }

    /// Enqueue `event` from an async context, updating `ring_depth` and emitting enqueue tracing.
    pub(crate) async fn push_async(
        &self,
        env: &MandrillRuntimeEnv,
        event: MandrillEvent,
    ) -> Result<(), MandrillStatus> {
        match self.offer_and_track(Some(env), event).await {
            Exit::Success(()) => Ok(()),
            Exit::Fail(QueueError::Shutdown) => Err(MandrillStatus::Closed),
            Exit::Interrupted => Err(MandrillStatus::Cancelled),
            Exit::Die(defect) => Err(defect
                .memory_error()
                .map_or(MandrillStatus::InternalDefect, map_memory_status)),
            Exit::FinalizationFailed(_) => Err(MandrillStatus::InternalDefect),
        }
    }

    fn decrement_depth_and_retire(&self, env: Option<&MandrillRuntimeEnv>, ev: &MandrillEvent) {
        let prev = self
            .ring_depth
            .try_update(Ordering::Relaxed, Ordering::Relaxed, |n| {
                Some(n.saturating_sub(1))
            })
            .unwrap_or(0);
        let depth = prev.saturating_sub(1);
        if depth.saturating_mul(100) < self.capacity.saturating_mul(75) {
            self.high_water_warned.store(false, Ordering::Release);
        }
        if let Some(rt_env) = env {
            if self.trace_enabled.load(Ordering::Relaxed) {
                rt_env.otel_emit_borrowed(
                    LogLevel::Debug,
                    "mandrill_runtime::event_ring",
                    "event_ring.dequeued",
                    &[
                        ("op_id", SinkFieldValue::U64(ev.op_id)),
                        ("kind", SinkFieldValue::I64(i64::from(ev.kind))),
                        ("depth", SinkFieldValue::I64(usize_to_i64_sat(depth))),
                    ],
                );
            }
            rt_env.otel_record_metric_once(
                "mandrill_event_ring_depth",
                MetricKind::Gauge,
                &[],
                MetricValue::Gauge(GaugeValue::Integer(i128::from(
                    u64::try_from(depth).unwrap_or(u64::MAX),
                ))),
            );
        }
        if ev.op_id != 0
            && ev.kind != crate::abi::MandrillEventKind::CmsCapabilityCall as u32
            && ev.kind != crate::abi::MandrillEventKind::OtelExportRequest as u32
        {
            // Deterministically retire terminal op_id before `wait_batch` returns so callers
            // observing the drained queue never race with worker-thread guard teardown.
            if let Some(comp) = self.take_inflight_completion(ev.op_id)
                && let Some(rt_env) = env
            {
                rt_env.observe_inflight_completion(&comp, true);
            }
        }
    }

    async fn take_first_event(
        &self,
        env: &MandrillRuntimeEnv,
        clock: &PreparedTokioClock,
        cancel: Cancellation,
        timeout_ms: u32,
    ) -> BridgeResult<Option<MandrillEvent>> {
        if let Some(ev) = self.try_take_ready(Some(env))? {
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
                self.decrement_depth_and_retire(Some(env), &ev);
                Ok(Some(ev))
            }
            Ok(Exit::Fail(QueueError::Shutdown)) => {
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

    fn drain_ready_into(
        &self,
        env: Option<&MandrillRuntimeEnv>,
        out: &mut [MandrillEvent],
    ) -> BridgeResult<usize> {
        let mut count = 1usize;
        for slot in out.iter_mut().skip(1) {
            match self.try_take_ready(env) {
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

    fn wait_batch_empty_err(&self) -> (MandrillStatus, &'static str) {
        if self.closed.load(Ordering::Acquire) {
            (MandrillStatus::Closed, "event ring closed")
        } else {
            (MandrillStatus::Timeout, "event ring wait timeout")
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
                env.event_ring
                    .take_first_event(&env, &env.prepared_clock, cancel, timeout_ms)
                    .await?
                    .map_or_else(|| Err(env.event_ring.wait_batch_empty_err()), Ok)
            },
        }
    }

    /// Place `first_ev` into `out[0]` and drain additional ready events while emitting
    /// 3-leg pickup/task telemetry via `env`.
    pub(crate) fn finish_wait_batch_observed(
        &self,
        env: &MandrillRuntimeEnv,
        first_ev: MandrillEvent,
        out: &mut [MandrillEvent],
    ) -> BridgeResult<usize> {
        if let Some(slot) = out.first_mut() {
            *slot = first_ev;
        }
        self.drain_ready_into(Some(env), out)
    }

    /// Non-blocking single poll against `PreparedQueue::take_native()`.
    fn try_take_ready(
        &self,
        env: Option<&MandrillRuntimeEnv>,
    ) -> BridgeResult<Option<MandrillEvent>> {
        let mut take = self
            .queue
            .take_native()
            .map_err(|e| (map_memory_status(e), "event ring non-blocking take refused"))?;
        let waker = Waker::noop();
        let mut cx = Context::from_waker(waker);
        match Pin::new(&mut take).poll(&mut cx) {
            Poll::Ready(Exit::Success(item)) => {
                let ev = item.into_inner();
                self.decrement_depth_and_retire(env, &ev);
                Ok(Some(ev))
            }
            Poll::Ready(Exit::Fail(QueueError::Shutdown)) => {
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

    /// Register an active async op with explicit W3C trace correlation for live observability,
    /// capturing the calling thread's active `parent_span_id` automatically.
    pub fn begin_inflight_with_trace(&self, meta: InFlightMeta) {
        let (_, _, _, parent_span_id) = crate::otel::call_trace_quad();
        self.begin_inflight_with_parent(meta, parent_span_id, meta.label);
    }

    /// Register an active async op with explicit W3C trace correlation, `parent_span_id`,
    /// and `op_kind`, starting in [`InFlightState::PendingWorker`].
    pub fn begin_inflight_with_parent(
        &self,
        meta: InFlightMeta,
        parent_span_id: u64,
        op_kind: &'static str,
    ) {
        if meta.op_id == 0 {
            return;
        }
        let op = InFlightOp {
            subsystem: meta.subsystem,
            label: meta.label,
            op_kind,
            resource_id: meta.resource_id,
            enqueued_at: Instant::now(),
            started_at: None,
            completed_at: None,
            state: InFlightState::PendingWorker,
            cancel_requested: false,
            trace_id_hi: meta.trace_id_hi,
            trace_id_lo: meta.trace_id_lo,
            span_id: meta.span_id,
            parent_span_id,
        };
        self.inflight.with(|idx| {
            let _ = idx.insert(meta.op_id, op);
        });
    }

    /// Transition an active operation to [`InFlightState::Running`] and stamp `started_at`.
    pub fn mark_inflight_running(&self, op_id: u64) {
        if op_id == 0 {
            return;
        }
        self.inflight.with(|idx| {
            if let Some(op) = idx.get_mut(&op_id) {
                let _ = op.started_at.get_or_insert_with(Instant::now);
                if !op.cancel_requested
                    && matches!(
                        op.state,
                        InFlightState::PendingWorker | InFlightState::AwaitingClReverse
                    )
                {
                    op.state = InFlightState::Running;
                }
            }
        });
    }

    /// Transition an active operation to [`InFlightState::AwaitingClReverse`].
    pub fn mark_inflight_awaiting_cl(&self, op_id: u64) {
        if op_id == 0 {
            return;
        }
        self.inflight.with(|idx| {
            if let Some(op) = idx.get_mut(&op_id) {
                let _ = op.started_at.get_or_insert_with(Instant::now);
                if !op.cancel_requested && op.state != InFlightState::CompletedUnclaimed {
                    op.state = InFlightState::AwaitingClReverse;
                }
            }
        });
    }

    /// Transition an active operation to [`InFlightState::CompletedUnclaimed`] and stamp `completed_at`.
    pub fn mark_inflight_completed(&self, op_id: u64) {
        if op_id == 0 {
            return;
        }
        self.inflight.with(|idx| {
            if let Some(op) = idx.get_mut(&op_id) {
                let now = Instant::now();
                let _ = op.started_at.get_or_insert(now);
                let _ = op.completed_at.get_or_insert(now);
                op.state = InFlightState::CompletedUnclaimed;
            }
        });
    }

    /// Mark cooperative cancellation requested on an active operation ([`InFlightState::Cancelling`]).
    pub fn mark_inflight_cancelling(&self, op_id: u64) {
        if op_id == 0 {
            return;
        }
        self.inflight.with(|idx| {
            if let Some(op) = idx.get_mut(&op_id) {
                op.cancel_requested = true;
                if op.state != InFlightState::CompletedUnclaimed {
                    op.state = InFlightState::Cancelling;
                }
            }
        });
    }

    /// Mark an active async op completed, remove it from `inflight`, and return its 3-leg timings.
    pub(crate) fn take_inflight_completion(&self, op_id: u64) -> Option<InFlightCompletion> {
        if op_id == 0 {
            return None;
        }
        let now = Instant::now();
        self.inflight.with(|idx| {
            let (_, op) = idx.remove(&op_id)?;
            let (_, queue_wait_ms, exec_ms, pickup_wait_ms) = op.timings_ms(now);
            Some(InFlightCompletion {
                op_id,
                subsystem: op.subsystem,
                label: op.label,
                op_kind: op.op_kind,
                queue_wait_ms,
                exec_ms,
                pickup_wait_ms,
                remaining: idx.len(),
            })
        })
    }

    /// Mark an active async op completed and remove it from `inflight`.
    pub(crate) fn end_inflight(&self, op_id: u64) {
        let _ = self.take_inflight_completion(op_id);
    }

    /// Toggle `EventRing` enqueue/dequeue/in-flight tracing (`mandrill_otel_configure_tracing` bit 0).
    pub(crate) fn set_trace_enabled(&self, enabled: bool) {
        self.trace_enabled.store(enabled, Ordering::Release);
    }

    /// Return whether opt-in `EventRing` tracing is currently enabled.
    pub(crate) fn is_trace_enabled(&self) -> bool {
        self.trace_enabled.load(Ordering::Relaxed)
    }

    /// Render active in-flight ops as backwards-compatible 14-column TSV preceded by
    /// `ring_depth`/`in_flight` header (columns 0..6 preserved identically; columns 7..13 carry
    /// `parent_span_id`, `state`, `queue_wait_ms`, `exec_ms`, `pickup_wait_ms`, `cancel_requested`, `op_kind`).
    #[must_use]
    pub(crate) fn snapshot_inflight_tsv(&self) -> String {
        let now = Instant::now();
        let depth = self.ring_depth.load(Ordering::Relaxed);
        let mut out = String::new();
        self.inflight.with(|idx| {
            let active = idx.len();
            let _ = writeln!(out, "ring_depth={depth}\tin_flight={active}");
            for (op_id, op) in idx.entries() {
                let (age_ms, queue_wait_ms, exec_ms, pickup_wait_ms) = op.timings_ms(now);
                let cancel_flag = u8::from(op.cancel_requested);
                let _ = writeln!(
                    out,
                    "{op_id}\t{}\t{}\t{}\t{age_ms}\t{:016x}{:016x}\t{:016x}\t{:016x}\t{}\t{queue_wait_ms}\t{exec_ms}\t{pickup_wait_ms}\t{cancel_flag}\t{}",
                    op.subsystem,
                    op.label,
                    op.resource_id,
                    op.trace_id_hi,
                    op.trace_id_lo,
                    op.span_id,
                    op.parent_span_id,
                    op.state.as_str(),
                    op.op_kind,
                );
            }
        });
        out
    }

    /// Return the current number of active tracked in-flight operations.
    #[must_use]
    pub(crate) fn inflight_len(&self) -> usize {
        self.inflight.with(|idx| idx.len())
    }

    /// Encode active in-flight ops directly into `w` as a structured JSON object containing
    /// `ring_depth`, `in_flight`, and `ops` (with 3-leg timings, `parent_span_id`, `op_kind`,
    /// and `cancel_requested`).
    pub(crate) fn write_inflight_json_into(
        &self,
        w: &mut JsonWriter,
    ) -> Result<(), effect::SchemaIssue> {
        let now = Instant::now();
        let depth = u64::try_from(self.ring_depth.load(Ordering::Relaxed)).unwrap_or(u64::MAX);
        self.inflight.with(|idx| {
            let active = idx.len();
            w.begin_object()?;
            w.property("ring_depth")?;
            w.u64(depth)?;
            w.property("in_flight")?;
            w.u64(u64::try_from(active).unwrap_or(u64::MAX))?;
            w.property("ops")?;
            w.begin_array()?;
            for (op_id, op) in idx.entries() {
                let (age_ms, queue_wait_ms, exec_ms, pickup_wait_ms) = op.timings_ms(now);
                let mut trace_hex = StackFmt::<32>::new();
                let _ = write!(trace_hex, "{:016x}{:016x}", op.trace_id_hi, op.trace_id_lo);
                let mut span_hex = StackFmt::<16>::new();
                let _ = write!(span_hex, "{:016x}", op.span_id);
                let mut parent_hex = StackFmt::<16>::new();
                let _ = write!(parent_hex, "{:016x}", op.parent_span_id);
                w.begin_object()?;
                w.property("op_id")?;
                w.u64(*op_id)?;
                w.property("subsystem")?;
                w.string(op.subsystem)?;
                w.property("label")?;
                w.string(op.label)?;
                w.property("op_kind")?;
                w.string(op.op_kind)?;
                w.property("resource_id")?;
                w.u64(op.resource_id)?;
                w.property("trace_id")?;
                w.string(trace_hex.as_str())?;
                w.property("span_id")?;
                w.string(span_hex.as_str())?;
                w.property("parent_span_id")?;
                w.string(parent_hex.as_str())?;
                w.property("state")?;
                w.string(op.state.as_str())?;
                w.property("age_ms")?;
                w.u64(age_ms)?;
                w.property("queue_wait_ms")?;
                w.u64(queue_wait_ms)?;
                w.property("exec_ms")?;
                w.u64(exec_ms)?;
                w.property("pickup_wait_ms")?;
                w.u64(pickup_wait_ms)?;
                w.property("cancel_requested")?;
                w.boolean(op.cancel_requested)?;
                w.end_object()?;
            }
            w.end_array()?;
            w.end_object()?;
            Ok(())
        })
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
