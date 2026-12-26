//! Regional `effect::PreparedQueue<MandrillEvent>` completion ring and bounded in-flight
//! operation tracker (`mandrill_runtime_inflight_ops`).

use crate::abi::{MandrillEvent, MandrillStatus};
use crate::ffi::{BridgeResult, map_memory_status};
use crate::memory::{EVENT_RING_CLEANUP_ENTRIES, EventRingShape};
use effect::memory::{FixedIndex, MemoryError, MetadataLock, PreparedMemory, RegionId};
use effect::{
    Effect, Exit, PreparedCleanupConfig, PreparedCleanupPool, PreparedPanicPool, PreparedQueue,
    QueueError, QueueShutdown, effect_future,
};
use std::future::Future;
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::task::{Context, Poll, Waker};
use std::time::{Duration, Instant};

/// Bounded regional record of an active asynchronous operation submitted to the runtime.
#[derive(Clone, Copy)]
pub struct InFlightOp {
    pub(crate) subsystem: &'static str,
    pub(crate) label: &'static str,
    pub(crate) resource_id: u64,
    pub(crate) started: Instant,
}

/// Regional FIFO completion ring backed strictly by `effect::PreparedQueue<MandrillEvent>`.
pub struct EventRing {
    queue: PreparedQueue<MandrillEvent>,
    closed: AtomicBool,
    trace_enabled: AtomicBool,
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
            EVENT_RING_CLEANUP_ENTRIES,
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
        })
    }

    pub(crate) fn try_clone_queue(&self) -> Result<PreparedQueue<MandrillEvent>, MemoryError> {
        self.queue.try_clone()
    }

    /// Construct an `Effect` that enqueues `event` into `queue` with typed `QueueError`.
    pub(crate) fn push_effect<R: Send + Sync + 'static>(
        queue: PreparedQueue<MandrillEvent>,
        event: MandrillEvent,
    ) -> Effect<(), QueueError, R> {
        effect_future! {
            exit_with_context;
            body: move |_env, _ctx| {
                let cloned = queue.try_clone();
                async move {
                    let queue = match cloned {
                        Ok(q) => q,
                        Err(MemoryError::Closed) => return Exit::Fail(QueueError::Shutdown),
                        Err(err) => return Exit::Die(err.into()),
                    };
                    match queue.offer_native(move || event) {
                        Ok(offer) => offer.await,
                        Err((MemoryError::Closed, _)) => Exit::Fail(QueueError::Shutdown),
                        Err((err, _)) => Exit::Die(err.into()),
                    }
                }
            },
        }
    }

    /// Enqueue `event` from an async context, returning `Exit`.
    pub(crate) async fn push_async(&self, event: MandrillEvent) -> Result<(), MandrillStatus> {
        let trace = self.trace_enabled.load(Ordering::Relaxed);
        let op_id = event.op_id;
        let kind = event.kind;
        match self.queue.offer_native(move || event) {
            Ok(offer) => match offer.await {
                Exit::Success(()) => {
                    let depth = self.ring_depth.fetch_add(1, Ordering::Relaxed) + 1;
                    if trace {
                        tracing::debug!(
                            target: "mandrill_runtime::event_ring",
                            op_id,
                            kind,
                            ring_depth = depth,
                            "event_ring enqueue"
                        );
                    }
                    Ok(())
                }
                Exit::Fail(QueueError::Shutdown) => Err(MandrillStatus::Closed),
                Exit::Interrupted => Err(MandrillStatus::Cancelled),
                Exit::Die(_) | Exit::FinalizationFailed(_) => Err(MandrillStatus::InternalDefect),
            },
            Err((err, _)) => Err(map_memory_status(err)),
        }
    }

    /// Wait up to `timeout_ms` for at least one event, then drain ready events into `out`.
    pub(crate) async fn wait_batch(
        &self,
        out: &mut [MandrillEvent],
        timeout_ms: u32,
    ) -> BridgeResult<usize> {
        if out.is_empty() {
            return Ok(0);
        }
        let first = if timeout_ms == 0 {
            self.try_take_ready()?
        } else {
            let take = self
                .queue
                .take_native()
                .map_err(|e| (map_memory_status(e), "event ring take reservation refused"))?;
            match tokio::time::timeout(Duration::from_millis(u64::from(timeout_ms)), take).await {
                Ok(Exit::Success(item)) => {
                    let _ = self
                        .ring_depth
                        .try_update(Ordering::Relaxed, Ordering::Relaxed, |n| {
                            Some(n.saturating_sub(1))
                        });
                    Some(item.into_inner())
                }
                Ok(Exit::Fail(QueueError::Shutdown)) => {
                    return Err((MandrillStatus::Closed, "event ring closed"));
                }
                Ok(Exit::Interrupted) => {
                    return Err((MandrillStatus::Cancelled, "event ring wait interrupted"));
                }
                Ok(Exit::Die(_) | Exit::FinalizationFailed(_)) => {
                    return Err((MandrillStatus::InternalDefect, "event ring take defect"));
                }
                Err(_) => None,
            }
        };

        let Some(first_ev) = first else {
            return if self.closed.load(Ordering::Acquire) {
                Err((MandrillStatus::Closed, "event ring closed"))
            } else {
                Err((MandrillStatus::Timeout, "event ring wait timeout"))
            };
        };

        if let Some(slot) = out.first_mut() {
            *slot = first_ev;
        }
        let mut count = 1usize;
        while count < out.len() {
            match self.try_take_ready() {
                Ok(Some(ev)) => {
                    if let Some(slot) = out.get_mut(count) {
                        *slot = ev;
                        count += 1;
                    } else {
                        break;
                    }
                }
                Ok(None) | Err((MandrillStatus::Closed, _)) => break,
                Err(err) => return Err(err),
            }
        }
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
                let _ = self
                    .ring_depth
                    .try_update(Ordering::Relaxed, Ordering::Relaxed, |n| {
                        Some(n.saturating_sub(1))
                    });
                Ok(Some(item.into_inner()))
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

    /// Register an active async op for live observability (`mandrill_runtime_inflight_ops`).
    pub(crate) fn begin_inflight(
        &self,
        op_id: u64,
        subsystem: &'static str,
        label: &'static str,
        resource_id: u64,
    ) {
        if op_id == 0 {
            return;
        }
        let op = InFlightOp {
            subsystem,
            label,
            resource_id,
            started: Instant::now(),
        };
        let _ = self.inflight.with(|idx| idx.insert(op_id, op));
    }

    /// Mark an active async op completed.
    pub(crate) fn end_inflight(&self, op_id: u64) {
        if op_id != 0 {
            let _ = self.inflight.with(|idx| idx.remove(&op_id));
        }
    }

    /// Toggle `EventRing` enqueue/dequeue tracing (`mandrill_otel_configure_tracing` bit 0).
    pub(crate) fn set_trace_enabled(&self, enabled: bool) {
        self.trace_enabled.store(enabled, Ordering::Release);
    }

    /// Render active in-flight ops as deterministic TSV preceded by a `ring_depth`/`in_flight` header.
    #[must_use]
    pub(crate) fn snapshot_inflight_tsv(&self) -> String {
        use std::fmt::Write as _;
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
                    "{op_id}\t{}\t{}\t{}\t{age_ms}",
                    op.subsystem, op.label, op.resource_id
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
