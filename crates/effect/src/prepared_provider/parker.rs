//! A caller-region synchronous boundary, not a scheduler or interpreter.

use super::wake_signal::{WakeOwner, WakeTarget};
use super::{lock, wait};
use crate::memory::{Bytes, MemoryError, PreparedMemory, RegionId};
use std::future::Future;
use std::pin::pin;
use std::sync::{Condvar, Mutex};
use std::task::{Context, Poll, Waker};

/// Sticky mutex/condition-variable predicate used by the synchronous future driver.
struct ParkSignal {
    /// Sticky wake predicate protected by the same mutex used for the wait transition.
    notified: Mutex<bool>,
    /// Condition variable notified after the protected wait predicate changes.
    changed: Condvar,
}

impl WakeTarget for ParkSignal {
    /// Publishes the sticky readiness predicate before notifying the waiting driver or worker.
    fn notify(&self) {
        // The predicate and wait transition share this gate. Notifications
        // remain sticky until the driving thread consumes them.
        *lock(&self.notified) = true;
        self.changed.notify_one();
    }
}

/// An independently retained owner of the parker's actual region-backed cell.
/// It may outlive the parker; notifying it then is harmless.
pub struct PreparedParkWake {
    /// Canonical ownership retained until this operation settles or is abandoned.
    owner: WakeOwner<ParkSignal>,
}

impl PreparedParkWake {
    /// Retain the same allocation, refusing at the counted-owner hard limit.
    /// This does not call `Waker::clone` or allocate replacement storage.
    ///
    /// # Errors
    /// Returns `MemoryError::OwnerLimit` if the existing owner cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            owner: self.owner.try_clone()?,
        })
    }

    /// Set the sticky predicate and notify the synchronous driver.
    pub fn wake(&self) {
        self.owner.signal().notify();
    }
}

/// Drives one future at a time synchronously on the calling thread.
///
/// Only the notification cell is region-backed. The future is stack-pinned;
/// its pointees and native mutex/condvar internals are not covered by region
/// payload sizing. No thread, queue, scheduler, or interpreter is created.
pub struct PreparedParker {
    /// Retained region-backed signal shared by the synchronous driver and wake handles.
    wake: PreparedParkWake,
    // Prepared once, reused for every poll/drive without another retain.
    /// Already-created waker reused by the driver without a new retain for each poll.
    waker: Waker,
}

impl PreparedParker {
    /// Exact region payload layout size for the single counted wake cell.
    /// Allocator headers/alignment padding and opaque native controls are extra.
    #[must_use]
    pub const fn storage_bytes() -> Bytes {
        Bytes::new(WakeOwner::<ParkSignal>::LAYOUT.size())
    }

    ///
    /// # Errors
    /// Returns the actual layout, regional allocation, or wake-owner admission refusal.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
    ) -> Result<Self, MemoryError> {
        let owner = WakeOwner::prepare(
            memory,
            region,
            ParkSignal {
                notified: Mutex::new(false),
                changed: Condvar::new(),
            },
        )?;
        let waker = owner.try_waker()?;
        Ok(Self {
            wake: PreparedParkWake { owner },
            waker,
        })
    }

    ///
    /// # Errors
    /// Returns `MemoryError::OwnerLimit` if the existing owner cannot be retained.
    pub fn try_wake_owner(&self) -> Result<PreparedParkWake, MemoryError> {
        self.wake.try_clone()
    }

    /// Poll on this thread, sleeping only while no notification is pending.
    /// Panics propagate; the stack-pinned future is dropped during unwinding.
    /// Use outside poll workers and prepared destruction drains: driving a
    /// future that needs the blocked thread to make progress can deadlock.
    pub fn drive<F: Future>(&mut self, future: F) -> F::Output {
        let mut future = pin!(future);
        let mut context = Context::from_waker(&self.waker);
        let signal = self.wake.owner.signal();
        loop {
            // Never hold the notification gate while polling user code.
            match future.as_mut().poll(&mut context) {
                Poll::Ready(output) => return output,
                Poll::Pending => {}
            }
            let mut notified = lock(&signal.notified);
            while !*notified {
                notified = wait(&signal.changed, notified);
            }
            *notified = false;
            drop(notified);
        }
    }
}
