//! Regional `PreparedQueue<MandrillEvent>` event & completion ring.
//!
//! Strictly enforces the Zero-Foreign-Thread-Callback invariant:
//! - Tokio and Rayon worker threads ONLY push `MandrillEvent` values into this regional
//!   `PreparedQueue` — they NEVER invoke SBCL/Coalton callbacks.
//! - SBCL's own `sb-thread` workers call `EventRing::wait_batch` (via `mandrill_runtime_wait_batch`)
//!   with caller-allocated non-moving foreign C memory (`cffi:with-foreign-object`).
//! - On teardown, `shutdown_drain` and `shutdown_discard` deterministically retire every
//!   buffered event and return 100% of regional slots to `REGION_EVENT_RING`.

use crate::abi::{MandrillBudgetConfig, MandrillEvent, MandrillStatus};
use crate::memory::{REGION_EVENT_RING, compute_event_ring_demand, prepare_ring_diagnostics};
use core::num::NonZeroUsize;
use core::time::Duration;
use effect::memory::{MemoryError, PreparedMemory};
use effect::{
    Effect, Exit, PreparedQueue, PreparedQueueCapacity, QueueCapacity, QueueError, QueueShutdown,
    effect_future,
};
use effect_tokio::RuntimeOwner;

/// Regional FIFO ring transferring transport events and async/CPU completions to SBCL workers.
pub struct EventRing {
    /// Regional `PreparedQueue` funded exclusively by `REGION_EVENT_RING`.
    queue: PreparedQueue<MandrillEvent>,
    /// Retained Tokio runtime owner used ONLY on SBCL worker threads inside `wait_batch`.
    runtime: RuntimeOwner,
}

impl EventRing {
    /// Prepare the event ring inside `REGION_EVENT_RING` using exact caller-configured bounds.
    pub(crate) fn prepare(
        prepared: &PreparedMemory<'static>,
        runtime: RuntimeOwner,
        cfg: &MandrillBudgetConfig,
    ) -> Result<Self, (MandrillStatus, &'static str)> {
        let (_, peak_panic_slots, peak_cleanup_buffers, entries_per_cleanup) =
            compute_event_ring_demand(cfg)?;
        let cap_payloads = usize::try_from(cfg.event_ring_capacity)
            .map_err(|_| (MandrillStatus::InvalidConfig, "event_ring_capacity overflow"))?;
        let producers = usize::try_from(cfg.event_ring_producers)
            .map_err(|_| (MandrillStatus::InvalidConfig, "event_ring_producers overflow"))?;
        let takers = usize::try_from(cfg.event_ring_takers)
            .map_err(|_| (MandrillStatus::InvalidConfig, "event_ring_takers overflow"))?;
        let panic_msg_bytes = usize::try_from(cfg.panic_message_bytes)
            .map_err(|_| (MandrillStatus::InvalidConfig, "panic_message_bytes overflow"))?;
        let logical_cap = NonZeroUsize::new(cap_payloads).ok_or((
            MandrillStatus::InvalidConfig,
            "event_ring_capacity must be >= 1",
        ))?;

        let (panics, cleanup) = prepare_ring_diagnostics(
            prepared,
            peak_panic_slots,
            panic_msg_bytes,
            peak_cleanup_buffers,
            entries_per_cleanup,
        )
        .map_err(map_memory_err)?;

        let queue = PreparedQueue::prepare(
            prepared,
            REGION_EVENT_RING,
            QueueCapacity::Bounded(logical_cap),
            PreparedQueueCapacity {
                payloads: cap_payloads,
                producers,
                takers,
            },
            &cleanup,
            &panics,
        )
        .map_err(map_memory_err)?;

        Ok(Self { queue, runtime })
    }

    /// Clone handle to the underlying regional `PreparedQueue` without heap allocation.
    pub(crate) fn try_clone_queue(&self) -> Result<PreparedQueue<MandrillEvent>, MemoryError> {
        self.queue.try_clone()
    }

    /// Construct a typed `Effect<(), QueueError, R>` that pushes `event` into the regional ring.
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

    /// Push one event asynchronously from a Tokio worker thread (zero SBCL callbacks).
    pub(crate) async fn push_async(
        queue: PreparedQueue<MandrillEvent>,
        event: MandrillEvent,
    ) -> MandrillStatus {
        match queue.offer_native(move || event) {
            Ok(offer) => match offer.await {
                Exit::Success(()) => MandrillStatus::Ok,
                Exit::Fail(QueueError::Shutdown) => MandrillStatus::Closed,
                Exit::Interrupted => MandrillStatus::Cancelled,
                Exit::Die(_) | Exit::FinalizationFailed(_) => MandrillStatus::InternalDefect,
            },
            Err((MemoryError::NoSlot, _)) => MandrillStatus::NoSlot,
            Err((MemoryError::Closed, _)) => MandrillStatus::Closed,
            Err((_, _)) => MandrillStatus::InternalDefect,
        }
    }

    /// Wait on the calling SBCL worker thread for `1..=out.len()` events or `timeout`.
    ///
    /// Returns `(status, events_written)`. Once the first event arrives, immediately drains
    /// any additional buffered events up to `out.len()` without blocking further.
    pub(crate) fn wait_batch(
        &self,
        out: &mut [MandrillEvent],
        timeout: Duration,
    ) -> (MandrillStatus, usize) {
        if out.is_empty() {
            return (MandrillStatus::InvalidArg, 0);
        }
        let queue = match self.queue.try_clone() {
            Ok(q) => q,
            Err(MemoryError::Closed) => return (MandrillStatus::Closed, 0),
            Err(_) => return (MandrillStatus::NoSlot, 0),
        };
        let max_events = out.len();
        let first_result = self.runtime.block_on(async move {
            let take = match queue.take_native() {
                Ok(t) => t,
                Err(MemoryError::Closed) => return Err(MandrillStatus::Closed),
                Err(MemoryError::NoSlot) => return Err(MandrillStatus::NoSlot),
                Err(_) => return Err(MandrillStatus::InternalDefect),
            };
            let first = if timeout.is_zero() {
                match tokio::time::timeout(Duration::ZERO, take).await {
                    Ok(exit) => exit,
                    Err(_) => return Err(MandrillStatus::Timeout),
                }
            } else {
                match tokio::time::timeout(timeout, take).await {
                    Ok(exit) => exit,
                    Err(_) => return Err(MandrillStatus::Timeout),
                }
            };
            match first {
                Exit::Success(item) => Ok(item.into_inner()),
                Exit::Fail(QueueError::Shutdown) => Err(MandrillStatus::Closed),
                Exit::Interrupted => Err(MandrillStatus::Cancelled),
                Exit::Die(_) | Exit::FinalizationFailed(_) => Err(MandrillStatus::InternalDefect),
            }
        });

        let first_event = match first_result {
            Ok(ev) => ev,
            Err(status) => return (status, 0),
        };
        let Some(first_slot) = out.first_mut() else {
            return (MandrillStatus::InvalidArg, 0);
        };
        *first_slot = first_event;
        let mut written: usize = 1;

        // Opportunistically drain already-buffered events into the remaining batch slots.
        while written < max_events && self.queue.size_now() > 0 {
            let Ok(take) = self.queue.take_native() else {
                break;
            };
            let next = self.runtime.block_on(async move {
                tokio::time::timeout(Duration::ZERO, take).await.ok()
            });
            match next {
                Some(Exit::Success(item)) => {
                    if let Some(slot) = out.get_mut(written) {
                        *slot = item.into_inner();
                        written += 1;
                    } else {
                        break;
                    }
                }
                Some(
                    Exit::Fail(QueueError::Shutdown)
                    | Exit::Interrupted
                    | Exit::Die(_)
                    | Exit::FinalizationFailed(_),
                )
                | None => break,
            }
        }

        (MandrillStatus::Ok, written)
    }

    /// Deterministically close the event ring and retire any remaining buffered payloads.
    pub(crate) fn shutdown(&self) {
        let _ = self.queue.shutdown_now(QueueShutdown::Drain);
        let _ = self.queue.shutdown_now(QueueShutdown::Discard);
    }
}

/// Map regional memory refusals during event-ring preparation into stable status codes.
const fn map_memory_err(err: MemoryError) -> (MandrillStatus, &'static str) {
    match err {
        MemoryError::BudgetExceeded { .. } | MemoryError::Exhausted { .. } => (
            MandrillStatus::MemoryUnderbudget,
            "event_ring_bytes insufficient while preparing PreparedQueue",
        ),
        MemoryError::NoSlot => (
            MandrillStatus::NoSlot,
            "event ring slot pool exhausted during preparation",
        ),
        MemoryError::ArithmeticOverflow
        | MemoryError::OwnerLimit
        | MemoryError::CollectionReservationFailed
        | MemoryError::Busy
        | MemoryError::InvalidUtf8Boundary
        | MemoryError::InvalidRange
        | MemoryError::MissingRuntimeStorage
        | MemoryError::UnsupportedRunContract
        | MemoryError::ConstructionAlreadyBound
        | MemoryError::ConstructionUnbound
        | MemoryError::ConstructionDuplicateKey(_)
        | MemoryError::ConstructionMissingKey(_)
        | MemoryError::ConstructionTypeMismatch(_)
        | MemoryError::ConstructionAlreadyClaimed(_)
        | MemoryError::ControlPoolAlias
        | MemoryError::ValueTooLarge { .. }
        | MemoryError::CapacityExceeded { .. }
        | MemoryError::InvalidLayout
        | MemoryError::DuplicateRegion(_)
        | MemoryError::UnknownRegion(_)
        | MemoryError::BackingAllocationFailed
        | MemoryError::BackingExceedsBudget { .. }
        | MemoryError::UnsupportedAlignment { .. }
        | MemoryError::Sealed
        | MemoryError::NotSealed
        | MemoryError::PreparedOnly
        | MemoryError::Closed => (
            MandrillStatus::InternalDefect,
            "event ring regional preparation failed",
        ),
    }
}
