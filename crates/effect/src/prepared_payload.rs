//! Physically prepared immutable payload ownership for bounded fanout.
use crate::memory::{
    Bytes, FixedVector, MemoryError, PreparedMemory, RegionId, SharedSlot, SlotPool,
};
use std::cell::UnsafeCell;
use std::mem::MaybeUninit;
use std::ops::Deref;
use std::sync::atomic::{AtomicBool, Ordering};

/// One affine reservation initializes the cell; shared owners only observe it.
struct PayloadCell<T> {
    /// Release-published initialization flag checked before shared reads.
    ready: AtomicBool,
    /// Inline payload written only by the affine publication authority.
    value: UnsafeCell<MaybeUninit<T>>,
}
// SAFETY: only the affine reservation writes, before Release publication. Readers
// first observe publication with Acquire and cannot coexist with exclusive reset.
// SharedSlot retains backing and grants reset access only to its final owner.
unsafe impl<T: Send + Sync> Sync for PayloadCell<T> {}
impl<T> PayloadCell<T> {
    /// Create an unpublished cell without initializing a payload.
    const fn new() -> Self {
        Self {
            ready: AtomicBool::new(false),
            value: UnsafeCell::new(MaybeUninit::uninit()),
        }
    }
    /// Publish through the single affine reservation for this cell generation.
    ///
    /// # Safety
    /// The caller must hold the only publication authority for this cell and
    /// exclude every other writer until this call returns.
    unsafe fn set(&self, value: T) -> Result<(), T> {
        if self.ready.load(Ordering::Acquire) {
            return Err(value);
        }
        // SAFETY: the affine reservation is the only writer. Before publication
        // links expose no payload reference; no initialized value is overwritten.
        unsafe { (*self.value.get()).write(value) };
        self.ready.store(true, Ordering::Release);
        Ok(())
    }
    /// Borrow a payload only after observing completed publication.
    fn get(&self) -> Option<&T> {
        if self.ready.load(Ordering::Acquire) {
            // SAFETY: Acquire observes the writer's complete initialization, and
            // this shared borrow prevents an exclusive reset while it survives.
            Some(unsafe { self.published() })
        } else {
            None
        }
    }
    /// The caller must retain this cell and have established its publication.
    unsafe fn published(&self) -> &T {
        // SAFETY: the caller proves initialization and excludes exclusive reset
        // throughout the returned reference's borrow of this cell.
        unsafe { (&*self.value.get()).assume_init_ref() }
    }
    /// Clear publication before moving the payload under exclusive cell ownership.
    fn take(&mut self) -> Option<T> {
        if std::mem::replace(self.ready.get_mut(), false) {
            // SAFETY: exclusive access excludes readers and publication; ready
            // was true and is reset before transferring this one initialized T.
            Some(unsafe { self.value.get_mut().assume_init_read() })
        } else {
            None
        }
    }
}
impl<T> Drop for PayloadCell<T> {
    /// Clear publication before destroying any still-initialized inline value.
    fn drop(&mut self) {
        drop(self.take());
    }
}

/// Counted shared owner of one physical payload cell.
type PayloadSlot<T> = SharedSlot<'static, PayloadCell<T>>;
/// Payload owner whose final release retires the inline value before cell reuse.
struct Owner<T: Send + Sync + 'static> {
    /// Counted cell owner with phased final-payload retirement.
    slot: std::mem::DropGuard<PayloadSlot<T>, fn(PayloadSlot<T>)>,
}
/// Destroy the payload only for the last owner and retain the cell until destruction ends.
fn retire_payload<T: Send + Sync + 'static>(slot: PayloadSlot<T>) {
    if let Some(mut lease) = slot.into_last() {
        // Clear before user destruction, outside pool metadata, while the
        // unique lease prevents the physical slot from returning early.
        let value = lease.take();
        if std::thread::panicking() {
            if let Err(payload) =
                std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| drop(value)))
            {
                crate::defect::retire_panic_payload(payload);
            }
        } else {
            drop(value);
        }
        drop(lease);
    }
}
impl<T: Send + Sync + 'static> Owner<T> {
    /// Wrap a counted cell owner with the payload retirement callback.
    fn new(slot: PayloadSlot<T>) -> Self {
        Self {
            slot: std::mem::DropGuard::new(slot, retire_payload::<T> as fn(PayloadSlot<T>)),
        }
    }
    /// Retain the actual payload cell or return its owner-count refusal.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self::new(self.slot.try_clone()?))
    }
    /// Borrow the payload cell through its retained physical owner.
    fn cell(&self) -> &PayloadCell<T> {
        &self.slot
    }
}
/// A caller-prepared finite pool of inline immutable payload cells.
pub struct PreparedPayloadPool<T: Send + Sync + 'static> {
    /// Fixed inventory of inline payload cells prepared before fanout.
    slots: SlotPool<'static, PayloadCell<T>>,
}
/// The one affine writer for a reserved, not-yet-published cell.
pub struct PreparedPayloadReservation<T: Send + Sync + 'static> {
    /// Actual cell owner retained by this affine publication reservation.
    owner: Owner<T>,
}
/// A preclaimed fanout owner that cannot read before publication.
pub struct PreparedPayloadLink<T: Send + Sync + 'static> {
    /// Preclaimed cell owner that survives until publication or rollback.
    owner: Owner<T>,
}
/// An immutable view retaining the actual published payload and pool backing.
pub struct PreparedPayloadView<T: Send + Sync + 'static> {
    /// Immutable published payload owner retaining its physical cell.
    owner: Owner<T>,
}

/// A checked suffix whose owners all retain the same published cell and generation.
pub struct PublishedLinks<'a, T: Send + Sync + 'static> {
    /// Exclusively borrowed fanout links whose checked suffix is published.
    links: &'a mut FixedVector<'static, PreparedPayloadLink<T>>,
    /// Number of published suffix owners still available to transfer.
    remaining: usize,
}
impl<T: Send + Sync + 'static> Iterator for PublishedLinks<'_, T> {
    /// Immutable payload owner transferred from one published fanout link.
    type Item = PreparedPayloadView<T>;

    /// Transfer the next checked published link into a readable payload view.
    fn next(&mut self) -> Option<Self::Item> {
        if self.remaining == 0 {
            return None;
        }
        // The constructor checks this suffix and exclusively borrows its vector.
        // Each pop reduces both lengths, preserving remaining <= links.len().
        let link = self.links.pop()?;
        self.remaining -= 1;
        Some(PreparedPayloadView { owner: link.owner })
    }

    /// Report the exact number of checked published links still owned.
    fn size_hint(&self) -> (usize, Option<usize>) {
        (self.remaining, Some(self.remaining))
    }
}

impl<T: Send + Sync + 'static> PreparedPayloadPool<T> {
    /// Inline payload and pool metadata bytes; allocator headers, padding, and
    /// storage separately owned by `T` are additional.
    /// # Errors
    /// Returns layout or arithmetic overflow errors if the selected cell capacity cannot be represented.
    pub fn storage_bytes(capacity: usize) -> Result<Bytes, MemoryError> {
        SlotPool::<PayloadCell<T>>::storage_bytes(capacity)
    }
    /// Initialize the caller-selected number of empty payload cells at startup.
    /// # Errors
    /// Returns actual regional storage or pool preparation errors.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: usize,
    ) -> Result<Self, MemoryError> {
        Ok(Self {
            slots: memory.slots(region, capacity, |_| Ok(PayloadCell::new()))?,
        })
    }
    /// Fallibly retain the existing pool.
    /// # Errors
    /// Returns ownership admission refusal if the pool or exact payload cell cannot retain another owner.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            slots: self.slots.try_clone()?,
        })
    }
    /// Acquire the physical cell before constructing its candidate.
    /// # Errors
    /// Returns physical slot or ownership admission refusal before a candidate is constructed.
    pub fn reserve(&self) -> Result<PreparedPayloadReservation<T>, MemoryError> {
        // Startup initializes empty cells; final-owner retirement clears each
        // cell before its physical slot can return to this pool.
        let lease = self.slots.checkout()?;
        Ok(PreparedPayloadReservation {
            owner: Owner::new(lease.share()),
        })
    }
}
impl<T: Send + Sync + 'static> PreparedPayloadReservation<T> {
    /// Preclaim one actual fanout owner before candidate construction.
    /// # Errors
    /// Returns ownership admission refusal before creating another fanout owner.
    pub fn try_link(&self) -> Result<PreparedPayloadLink<T>, MemoryError> {
        Ok(PreparedPayloadLink {
            owner: self.owner.try_clone()?,
        })
    }
    /// Publish exactly once. A failed invariant returns both authority and value.
    #[allow(clippy::result_large_err)]
    /// # Errors
    /// Returns the unchanged writer and original value if the cell was already published.
    pub fn publish(self, value: T) -> Result<PreparedPayloadView<T>, (Self, T)> {
        // SAFETY: this consumed affine reservation is the only publication
        // authority. Its preclaimed links can only read after Acquire sees ready.
        // Successful initialization completes on this thread before moving the
        // same retained owner into the published view.
        match unsafe { self.owner.cell().set(value) } {
            Ok(()) => Ok(PreparedPayloadView { owner: self.owner }),
            Err(value) => Err((self, value)),
        }
    }
}
impl<T: Send + Sync + 'static> PreparedPayloadLink<T> {
    /// Preclaim another actual owner, without exposing the unpublished payload.
    /// # Errors
    /// Returns ownership admission refusal if the pool or exact payload cell cannot retain another owner.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            owner: self.owner.try_clone()?,
        })
    }
    /// Convert only after the writer has published; failure returns the link.
    /// # Errors
    /// Returns the original link if its writer has not published a value.
    pub fn into_view(self) -> Result<PreparedPayloadView<T>, Self> {
        if self.owner.cell().get().is_some() {
            Ok(PreparedPayloadView { owner: self.owner })
        } else {
            Err(self)
        }
    }
}
impl<T: Send + Sync + 'static> PreparedPayloadView<T> {
    /// Verify every needed fanout owner before a trusted commit can run.
    /// Exclusive suffix access prevents ownership or generation changes while draining.
    pub(crate) fn validate_links<'a>(
        &self,
        links: &'a mut FixedVector<'static, PreparedPayloadLink<T>>,
        count: usize,
    ) -> Result<PublishedLinks<'a, T>, MemoryError> {
        let source: &PayloadSlot<T> = &self.owner.slot;
        let start = links
            .len()
            .checked_sub(count)
            .ok_or(MemoryError::UnsupportedRunContract)?;
        let suffix = links
            .as_slice()
            .get(start..)
            .ok_or(MemoryError::UnsupportedRunContract)?;
        if source.get().is_none() || !suffix.iter().all(|link| source.same_slot(&link.owner.slot)) {
            return Err(MemoryError::UnsupportedRunContract);
        }
        Ok(PublishedLinks {
            links,
            remaining: count,
        })
    }

    /// Fallibly retain this exact cell and its generation.
    /// # Errors
    /// Returns ownership admission refusal if the pool or exact payload cell cannot retain another owner.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            owner: self.owner.try_clone()?,
        })
    }
    /// Compare actual pool and generation identity.
    #[must_use]
    pub fn same_payload(&self, other: &Self) -> bool {
        self.owner.slot.same_slot(&other.owner.slot)
    }
}
impl<T: Send + Sync + 'static> Deref for PreparedPayloadView<T> {
    /// Published application payload retained by the view.
    type Target = T;
    /// Borrow the payload whose publication was checked when this view was formed.
    fn deref(&self) -> &T {
        // SAFETY: direct publish initializes before constructing a view;
        // into_view observes Acquire publication; validate_links observes the
        // same published slot/generation before PublishedLinks yields views.
        // Clones retain that exact cell. Every view keeps a shared owner alive,
        // preventing exclusive reset for the lifetime of this borrow.
        unsafe { self.owner.cell().published() }
    }
}

#[cfg(test)]
/// Payload retirement tests covering unwinding and physical cell reuse.
mod retirement_tests {
    use super::*;
    use crate::memory::{MemoryPlan, Partition};
    use std::sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    };

    /// Counts destruction attempts before deliberately panicking.
    struct Payload(/** Shared counter for observed destruction attempts. */ Arc<AtomicUsize>);
    impl Drop for Payload {
        /// Record one destruction attempt and raise the cleanup panic under test.
        fn drop(&mut self) {
            self.0.fetch_add(1, Ordering::Relaxed);
            std::panic::resume_unwind(Box::new("payload destructor panic"));
        }
    }

    #[test]
    /// Verify cleanup keeps the primary unwind and returns the emptied payload cell for reuse.
    fn payload_drop_keeps_primary_unwind_and_readmits_empty_cell() -> Result<(), MemoryError> {
        let region = RegionId::named("payload-drop-panic");
        let bytes =
            PreparedPayloadPool::<Payload>::storage_bytes(1)?.checked_add(Bytes::new(16 * 1024))?;
        let memory = MemoryPlan::new(
            bytes,
            &[Partition {
                id: region,
                capacity: bytes,
            }],
        )?
        .metadata(region)?
        .alignment(std::alloc::Layout::new::<PayloadCell<Payload>>().align())?
        .prepare()?;
        let pool = PreparedPayloadPool::<Payload>::prepare(&memory, region, 1)?;
        let drops = Arc::new(AtomicUsize::new(0));
        let view = pool
            .reserve()?
            .publish(Payload(Arc::clone(&drops)))
            .map_err(|_| MemoryError::ConstructionUnbound)?;
        assert!(matches!(pool.reserve(), Err(MemoryError::NoSlot)));
        let primary = std::panic::catch_unwind(std::panic::AssertUnwindSafe(move || {
            let _view = view;
            std::panic::resume_unwind(Box::new("primary payload unwind"));
        }));
        assert_eq!(
            primary
                .err()
                .and_then(|payload| payload.downcast::<&str>().ok())
                .as_deref(),
            Some(&"primary payload unwind")
        );
        assert_eq!(drops.load(Ordering::Relaxed), 1);
        let replacement = pool.reserve()?;
        assert!(replacement.owner.cell().get().is_none());
        drop(replacement);
        assert_eq!(pool.slots.available()?, 1);
        Ok(())
    }
}
