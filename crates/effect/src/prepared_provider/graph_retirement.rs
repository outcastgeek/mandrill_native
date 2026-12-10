//! Opt-in retirement observation for a graph that consumes its own result.

use super::{
    Context, Mutex, Poll, PreparedDiagnosticLease, PreparedExecutionLease, ProviderDiagnosticSite,
    Waker, lock,
};
use crate::memory::{MemoryError, PreparedMemory, RegionId, SharedSlot, SlotPool};
use std::panic::{AssertUnwindSafe, catch_unwind};

/// Independent backing for the retirement wake. The working-set owner
/// must cover the selected executor waker (including clone/drop/wake) and
/// remain live after the provider's ordinary working set is gone.
struct RetirementNotification {
    /// Pre-admitted event ownership used if the final waiter wake or drop unwinds.
    diagnostic: PreparedDiagnosticLease,
    /// Independent execution lease retaining the storage used by the notification waker.
    waker_backing: PreparedExecutionLease,
}

impl RetirementNotification {
    /// Wakes or drops the selected waiter outside the gate, reports any synchronous unwind, then retires its independent waker backing.
    fn finish(self, waiter: Option<Waker>, wake: bool) {
        let Self {
            diagnostic,
            waker_backing,
        } = self;
        match catch_unwind(AssertUnwindSafe(move || {
            if let Some(waiter) = waiter {
                if wake {
                    waiter.wake();
                } else {
                    drop(waiter);
                }
            }
        })) {
            Ok(()) => drop(diagnostic),
            Err(payload) => diagnostic.report(ProviderDiagnosticSite::Notification, payload),
        }
        drop(waker_backing);
    }
}

/// One generation's ticket count, observer presence, and final-notification ownership.
struct RetirementState {
    /// Number of provider retirement tickets that have not yet arrived.
    remaining: u8,
    /// Whether an observer still retains this retirement generation.
    observed: bool,
    /// Pre-held close observer or waiter state retained until readiness or abandonment.
    waiter: Option<Waker>,
    /// Pre-admitted diagnostic ownership for the completion-waiter notification.
    notification: Option<RetirementNotification>,
}

/// Mutex-protected state for one retirement generation.
type Cell = Mutex<RetirementState>;

/// A caller-provisioned reusable pool. Each checked-out slot is a separate
/// generation. Abandonment cannot recycle a slot while a ticket still owns it.
pub struct GraphRetirementPool(
    /** Owned payload whose lifetime is retained by this variant or adapter. */
    SlotPool<'static, Cell>,
);

/// Observer that becomes ready only after both admitted provider retirement tickets arrive.
pub struct GraphRetirement {
    /// Counted ownership of this checked-out retirement generation.
    slot: SharedSlot<'static, Cell>,
    // Poll may clone/replace a waker while an arriving ticket takes the
    // notification, so those operations require their own retained owner.
    /// Independent backing retained while polling clones or replaces executor wakers.
    _poll_waker_backing: PreparedExecutionLease,
}

/// Affine retirement ticket whose drop records one arrival for its own generation.
pub struct RetirementPart(
    /** Owned payload whose lifetime is retained by this variant or adapter. */
    Option<SharedSlot<'static, Cell>>,
);

/// One admitted retirement generation. Only the provider can split and
/// install its two tickets, so arrivals cannot be paired across reservations.
pub struct GraphRetirementReservation {
    /// Observation handle paired with this admission's two retirement tickets.
    observer: GraphRetirement,
    /// Pre-admitted entry ownership or transition storage consumed by this operation.
    entry: RetirementPart,
    /// Retirement ticket held until the admitted worker ownership is retired.
    worker: RetirementPart,
}

impl GraphRetirementReservation {
    /// Transfers the matched observer, entry ticket, and worker ticket without acquiring new storage.
    pub(super) fn into_parts(self) -> (GraphRetirement, RetirementPart, RetirementPart) {
        (self.observer, self.entry, self.worker)
    }
}

impl GraphRetirementPool {
    /// Provision the configured number of retirement slots in `region`.
    ///
    /// # Errors
    /// Returns the actual layout, arithmetic, region-selection, allocation, or ownership refusal while preparing the selected backing.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: usize,
    ) -> Result<Self, MemoryError> {
        Ok(Self(memory.slots(region, capacity, |_| {
            Ok(Mutex::new(RetirementState {
                remaining: 0,
                observed: false,
                waiter: None,
                notification: None,
            }))
        })?))
    }

    /// Pool bytes before region allocator bookkeeping and padding. Does not
    /// include either waker backing owner or the notification diagnostic.
    ///
    /// # Errors
    /// Returns an invalid-layout or arithmetic-overflow error if the requested backing cannot be represented.
    pub fn storage_bytes(capacity: usize) -> Result<crate::memory::Bytes, MemoryError> {
        SlotPool::<Cell>::storage_bytes(capacity)
    }

    /// Reserve one generation and transfer its already-admitted waker owners.
    /// Notification backing can remain live after the slot is ready for reuse.
    ///
    /// # Safety
    /// The two backing leases must cover actual storage for the selected
    /// executor waker: clone/replacement and their destructors for the poll
    /// lease, and final wake or abandonment for the notification lease.
    /// Neither may rely on the provider's normal working set remaining live.
    /// Both backing leases must retire without panicking, including any
    /// descendants whose destruction is deferred. The diagnostic reports only
    /// a synchronous unwind from the final waker wake or drop. It does not
    /// report deferred destructor panics or backing-owner destruction.
    ///
    /// # Errors
    /// Returns actual retirement slot or owner-limit refusal before publishing either retirement owner.
    pub unsafe fn reserve(
        &self,
        poll_waker_backing: PreparedExecutionLease,
        notification_waker_backing: PreparedExecutionLease,
        diagnostic: PreparedDiagnosticLease,
    ) -> Result<GraphRetirementReservation, MemoryError> {
        let slot = self.0.checkout()?.share();
        let entry = slot.try_clone()?;
        let worker = slot.try_clone()?;
        {
            let mut state = lock(&slot);
            state.remaining = 2;
            state.observed = true;
            state.notification = Some(RetirementNotification {
                diagnostic,
                waker_backing: notification_waker_backing,
            });
        }
        Ok(GraphRetirementReservation {
            observer: GraphRetirement {
                slot,
                _poll_waker_backing: poll_waker_backing,
            },
            entry: RetirementPart(Some(entry)),
            worker: RetirementPart(Some(worker)),
        })
    }
}

impl Drop for GraphRetirement {
    /// Retires this affine owner, withdrawing observation or invalidating abandoned state before its backing is released.
    fn drop(&mut self) {
        let (waiter, notification) = {
            let mut state = lock(&self.slot);
            state.observed = false;
            (state.waiter.take(), state.notification.take())
        };
        if let Some(notification) = notification {
            notification.finish(waiter, false);
        } else {
            crate::defect::drop_observer_waker(waiter);
        }
    }
}

impl GraphRetirement {
    /// Returns ready after both tickets arrive; otherwise clones/replaces the waiter outside the state lock and rechecks readiness before installing it.
    pub(crate) fn poll(&self, cx: &Context<'_>) -> Poll<()> {
        {
            let state = lock(&self.slot);
            if state.remaining == 0 {
                return Poll::Ready(());
            }
            if state
                .waiter
                .as_ref()
                .is_some_and(|w| w.will_wake(cx.waker()))
            {
                return Poll::Pending;
            }
        }
        let waiter = cx.waker().clone();
        let mut state = lock(&self.slot);
        if state.remaining == 0 {
            drop(state);
            drop(waiter);
            return Poll::Ready(());
        }
        let previous = state.waiter.replace(waiter);
        drop(state);
        drop(previous);
        Poll::Pending
    }
}

impl Drop for RetirementPart {
    /// Retires this affine owner, withdrawing observation or invalidating abandoned state before its backing is released.
    fn drop(&mut self) {
        let Some(owner) = self.0.take() else {
            return;
        };
        let cell = std::ptr::from_ref::<Cell>(&*owner);
        let (waiter, notification) = {
            // SAFETY: `owner` initially retains the cell. While this guard
            // sees `observed`, the observer must acquire the same lock to
            // clear it before releasing its own lease. In that branch we
            // may drop this non-final share while still holding the lock.
            let mut state = lock(unsafe { &*cell });
            if !state.observed {
                drop(state);
                drop(owner);
                return;
            }
            drop(owner);
            state.remaining -= 1;
            if state.remaining == 0 {
                (state.waiter.take(), state.notification.take())
            } else {
                (None, None)
            }
        };
        if let Some(notification) = notification {
            notification.finish(waiter, true);
        } else {
            crate::defect::drop_observer_waker(waiter);
        }
    }
}
