//! Prepared provider admission controls with separate settlement authorities.
use crate::AdmissionError;
use crate::internal::destruction::MetadataLock;
use crate::memory::{
    Bytes, MemoryError, PreparedMemory, RegionId, SharedSlot, SlotPool, prepared_notification,
};
use std::future::Future;
use std::num::NonZeroUsize;
use std::pin::Pin;
use std::task::{Context, Poll};

/// Independently tracked accepted capacity and still-live driver ownership.
struct Counts {
    /// Whether new provider operations are refused.
    closed: bool,
    /// Accepted operations whose capacity permits remain live.
    active: usize,
    /// Driver wrappers still retaining execution ownership.
    drivers: usize,
}
/// Prepared admission gate and the notification backing used by drain observers.
struct State {
    /// Serializes admission, shutdown, and settlement count changes.
    counts: MetadataLock<Counts>,
    /// Fixed maximum number of accepted operations.
    capacity: NonZeroUsize,
    /// Wakes drain observers after ownership counters change.
    changed: prepared_notification::Event,
}

/// An admission refusal, distinguishing physical control admission from the provider limit.
#[derive(Debug)]
pub enum PreparedAdmissionError {
    /// Actual storage or owner admission was refused.
    Memory(/** Exact physical admission-control refusal. */ MemoryError),
    /// Provider capacity or closed-state admission was refused.
    Admission(/** Provider closed, full, or count-overflow refusal. */ AdmissionError),
}
/// Physically prepared provider controls and caller-sized drain listener storage.
pub struct PreparedProviderAdmission {
    /// Retained physical admission control owner.
    state: SharedSlot<'static, State>,
}
/// The jointly admitted capacity and driver authorities.
pub struct PreparedAdmissionPermit {
    /// Capacity authority released when accepted work actually settles.
    capacity: PreparedCapacityPermit,
    /// Driver authority released only when its wrapper retires.
    driver: PreparedDriverPermit,
}
/// Capacity remains owned until the actual accepted job settles.
pub struct PreparedCapacityPermit {
    /// Live authority while this optional state owner remains present.
    state: Option<SharedSlot<'static, State>>,
}
/// Driver ownership remains until the actual driver wrapper retires.
pub struct PreparedDriverPermit {
    /// Driver authority retained until this optional owner is released.
    state: Option<SharedSlot<'static, State>>,
}
/// A physically admitted observer of driver retirement.
pub struct PreparedProviderDrain {
    /// Unique wake registration admitted before drain waiting begins.
    listener: prepared_notification::Registration,
    /// Actual control owner observed until all driver wrappers retire.
    state: SharedSlot<'static, State>,
}

impl PreparedProviderAdmission {
    /// Concrete payload/pool bytes, excluding allocator headers and padding.
    ///
    /// # Errors
    /// Returns a layout or arithmetic error if the admission control and
    /// selected drain-listener storage cannot be represented.
    pub fn storage_bytes(listeners: usize) -> Result<Bytes, MemoryError> {
        SlotPool::<State>::storage_bytes(1)?
            .checked_add(prepared_notification::Event::storage_bytes(listeners)?)
    }
    /// Prepare the selected admission and concurrent drain-listener limits.
    ///
    /// # Errors
    /// Returns a layout, regional allocation, notification-preparation, or
    /// slot-checkout error if the admission and drain backing cannot be prepared.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: NonZeroUsize,
        listeners: usize,
    ) -> Result<Self, MemoryError> {
        let _ = Self::storage_bytes(listeners)?;
        let mut changed = Some(prepared_notification::Event::prepare(
            memory, region, listeners,
        )?);
        let pool = memory.slots(region, 1, |_| {
            Ok(State {
                counts: MetadataLock::new(Counts {
                    closed: false,
                    active: 0,
                    drivers: 0,
                }),
                capacity,
                changed: changed.take().ok_or(MemoryError::NoSlot)?,
            })
        })?;
        Ok(Self {
            state: pool.checkout()?.share(),
        })
    }
    /// Fallibly retain the same controls.
    ///
    /// # Errors
    /// Returns the owner-retention error if the admission control cannot be shared.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            state: self.state.try_clone()?,
        })
    }
    /// Reuse only after every permit, drain and in-progress notifier has
    /// released its state owner. A unique outer lease supplies exclusive access;
    /// inner uniqueness also rejects observers retained outside that lease.
    pub(crate) fn reset_idle(&self) -> Result<(), MemoryError> {
        if !self.state.is_unique() {
            return Err(MemoryError::Busy);
        }
        let mut counts = self.state.counts.lock();
        if counts.active != 0 || counts.drivers != 0 {
            return Err(MemoryError::Busy);
        }
        counts.closed = false;
        Ok(())
    }
    /// Acquire both owners before committing either counter.
    ///
    /// # Errors
    /// Returns a memory error if the capacity or driver owner cannot be retained.
    /// Returns `Closed` after shutdown, `Full` at the configured active limit,
    /// or `Overflow` if either counter cannot be incremented. Refusal leaves
    /// both counters unchanged.
    pub fn admit(&self) -> Result<PreparedAdmissionPermit, PreparedAdmissionError> {
        let capacity = self
            .state
            .try_clone()
            .map_err(PreparedAdmissionError::Memory)?;
        let driver = self
            .state
            .try_clone()
            .map_err(PreparedAdmissionError::Memory)?;
        let mut counts = self.state.counts.lock();
        if counts.closed {
            return Err(PreparedAdmissionError::Admission(AdmissionError::Closed));
        }
        if counts.active == self.state.capacity.get() {
            return Err(PreparedAdmissionError::Admission(AdmissionError::Full));
        }
        let active = counts
            .active
            .checked_add(1)
            .ok_or(PreparedAdmissionError::Admission(AdmissionError::Overflow))?;
        let drivers = counts
            .drivers
            .checked_add(1)
            .ok_or(PreparedAdmissionError::Admission(AdmissionError::Overflow))?;
        counts.active = active;
        counts.drivers = drivers;
        drop(counts);
        Ok(PreparedAdmissionPermit {
            capacity: PreparedCapacityPermit {
                state: Some(capacity),
            },
            driver: PreparedDriverPermit {
                state: Some(driver),
            },
        })
    }
    /// Report whether this provider still accepts submissions.
    #[must_use]
    pub fn is_open(&self) -> bool {
        !self.state.counts.lock().closed
    }

    /// Close admission independently of listener availability.
    pub fn stop_now(&self) {
        let notify = {
            let mut counts = self.state.counts.lock();
            let first = !counts.closed;
            counts.closed = true;
            first && counts.drivers == 0
        };
        if notify {
            self.state.changed.notify_all();
        }
    }
    /// Reserve a drain observer before shutdown or business work requiring it.
    ///
    /// # Errors
    /// Returns a listener-reservation or owner-retention error if a drain
    /// observer cannot be admitted.
    pub fn admit_drain(&self) -> Result<PreparedProviderDrain, MemoryError> {
        let listener = self.state.changed.listen()?;
        let state = self.state.try_clone()?;
        Ok(PreparedProviderDrain { listener, state })
    }
    /// Accepted operations whose capacity has not yet settled.
    #[must_use]
    pub fn active(&self) -> usize {
        self.state.counts.lock().active
    }
}
impl PreparedAdmissionPermit {
    /// Move the capacity and driver authorities to their actual distinct owners.
    #[must_use]
    pub fn split(self) -> (PreparedCapacityPermit, PreparedDriverPermit) {
        (self.capacity, self.driver)
    }
}
impl Drop for PreparedCapacityPermit {
    /// Release one accepted-operation capacity unit.
    fn drop(&mut self) {
        if let Some(state) = self.state.take() {
            state.counts.lock().active -= 1;
        }
    }
}
impl Drop for PreparedDriverPermit {
    /// Release driver ownership and wake drain observers after the last driver retires.
    fn drop(&mut self) {
        if let Some(state) = self.state.take() {
            let drained = {
                let mut counts = state.counts.lock();
                counts.drivers -= 1;
                counts.closed && counts.drivers == 0
            };
            if drained {
                state.changed.notify_all();
            }
        }
    }
}
impl Future for PreparedProviderDrain {
    /// Readiness carries no payload once closed admission has no live drivers.
    type Output = ();
    /// Register readiness and require both closed admission and complete driver retirement.
    fn poll(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<()> {
        let this = self.get_mut();
        this.listener.reset();
        let _ = this.listener.poll(cx);
        let counts = this.state.counts.lock();
        if counts.closed && counts.drivers == 0 {
            Poll::Ready(())
        } else {
            Poll::Pending
        }
    }
}
