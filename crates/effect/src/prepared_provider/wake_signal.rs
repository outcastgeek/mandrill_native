//! One pointer-sized Waker owner over separately region-backed provider state.

use super::{Control, lock};
use crate::memory::{Allocation, MemoryError, PreparedMemory, RegionId, SharedSlot};
use std::alloc::Layout;
use std::mem::ManuallyDrop;
use std::ptr::{self, NonNull};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering, fence};
use std::task::{RawWaker, RawWakerVTable, Waker};

/// Permanent per-entry wake state retaining provider control without owning an entry generation.
struct Signal<F: 'static, T: 'static, D: 'static> {
    /// Wake flag consumed by workers when deciding whether an entry needs another poll.
    ready: AtomicBool,
    /// Counted provider queue/control backing retained by the signal.
    control: SharedSlot<'static, Control<F, T, D>>,
}

/// Stable backing grouping the payload with the synchronization or ownership needed to retain it.
struct Cell<S> {
    /// Atomic strong-owner count governing final signal destruction and backing return.
    strong: AtomicUsize,
    /// Notification payload kept alive by every counted wake owner.
    signal: S,
    /// Allocation token moved out before destroying the signal, then returned even on unwind.
    backing: ManuallyDrop<Allocation<'static>>,
}

/// Internal notification contract for the shared counted `RawWaker` protocol.
pub(super) trait WakeTarget: Send + Sync + 'static {
    /// Publishes the sticky readiness predicate before notifying the waiting driver or worker.
    fn notify(&self);
}

/// One independently counted owner of an actual, self-owned region allocation.
pub(super) struct WakeOwner<S>(
    /** Stable pointer carrying one strong reference to this signal allocation. */ NonNull<Cell<S>>,
);

// SAFETY: owners share only S and atomic ownership state; the final owner
// destroys S and releases its allocation, so S must also be Send.
unsafe impl<S: Send + Sync> Send for WakeOwner<S> {}
// SAFETY: shared access exposes only &S and atomic ownership operations.
unsafe impl<S: Send + Sync> Sync for WakeOwner<S> {}

impl<S> WakeOwner<S> {
    /// Exact layout of the counted wake cell including its ownership and allocation metadata.
    pub(super) const LAYOUT: Layout = Layout::new::<Cell<S>>();

    /// Provisions the selected typed backing and ownership before any operation is admitted.
    pub(super) fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        signal: S,
    ) -> Result<Self, MemoryError> {
        let backing = memory.allocate(region, Self::LAYOUT)?;
        let cell = backing.payload_ptr().cast::<Cell<S>>();
        // SAFETY: allocation has this exact size and alignment and a non-null
        // address. The cell takes ownership in place; no byte slice of the
        // payload is created while the typed cell lives.
        unsafe {
            cell.as_ptr().write(Cell {
                strong: AtomicUsize::new(1),
                signal,
                backing: ManuallyDrop::new(backing),
            });
        }
        Ok(Self(cell))
    }

    /// Borrows initialized wake-cell storage while this strong owner keeps its allocation live.
    const fn cell(&self) -> &Cell<S> {
        // SAFETY: this handle retains one strong reference, so the initialized
        // cell remains live for the entire borrow.
        unsafe { self.0.as_ref() }
    }

    /// Borrows the notification payload without creating another counted owner.
    pub(super) const fn signal(&self) -> &S {
        &self.cell().signal
    }

    /// Increments the same allocation's strong count, refusing overflow before publishing another owner.
    fn try_retain(&self) -> Result<(), MemoryError> {
        self.cell()
            .strong
            .try_update(Ordering::Relaxed, Ordering::Relaxed, |count| {
                count
                    .checked_add(1)
                    .filter(|next| isize::try_from(*next).is_ok())
            })
            .map(|_| ())
            .map_err(|_| MemoryError::OwnerLimit)
    }

    /// Fallibly retains the same backing owners without creating a new scope or resource generation.
    pub(super) fn try_clone(&self) -> Result<Self, MemoryError> {
        self.try_retain()?;
        Ok(Self(self.0))
    }
}

impl<S> Drop for WakeOwner<S> {
    /// Releases one strong reference; the last owner drops the signal before returning its region allocation, preserving backing through unwind.
    fn drop(&mut self) {
        if self.cell().strong.fetch_sub(1, Ordering::Release) != 1 {
            return;
        }
        fence(Ordering::Acquire);
        let cell = self.0.as_ptr();
        // SAFETY: the last strong reference has exclusive access. Move the
        // allocation token out before dropping the signal, keeping the bytes
        // live during that destructor and returning them even if it unwinds.
        let backing =
            unsafe { ManuallyDrop::into_inner(ptr::read(ptr::addr_of!((*cell).backing))) };
        let mut failures = crate::defect::CleanupUnwinds::new();
        failures.capture(|| {
            // SAFETY: the last strong owner exclusively retires the signal;
            // the extracted backing remains live until this capture completes.
            unsafe {
                ptr::drop_in_place(ptr::addr_of_mut!((*cell).signal));
            }
        });
        failures.capture(move || drop(backing));
        failures.finish();
    }
}

impl<S: WakeTarget> WakeOwner<S> {
    /// Raw-waker callbacks paired with this signal type and its counted ownership protocol.
    const VTABLE: RawWakerVTable = RawWakerVTable::new(
        Self::clone_raw,
        Self::wake_raw,
        Self::wake_by_ref_raw,
        Self::drop_raw,
    );

    /// Fallibly retains one owner of the same signal allocation, then transfers it into a native waker.
    pub(super) fn try_waker(&self) -> Result<Waker, MemoryError> {
        Ok(self.try_clone()?.into_waker())
    }

    /// Transfers the existing counted wake owner into a native waker without allocating or retaining again.
    fn into_waker(self) -> Waker {
        let owner = ManuallyDrop::new(self);
        // SAFETY: transfer this existing counted owner to the thread-safe vtable.
        // No retain, allocation or fallible admission occurs at this boundary.
        unsafe { Waker::from_raw(Self::raw(owner.0)) }
    }

    /// Creates a raw waker paired with the type-specific vtable and its existing strong reference.
    const fn raw(cell: NonNull<Cell<S>>) -> RawWaker {
        RawWaker::new(cell.as_ptr().cast(), &Self::VTABLE)
    }

    // Each data pointer issued by raw() carries one live strong reference.
    // Only a consuming callback can drop that reference.
    /// Reconstitutes the counted owner carried by this vtable's raw pointer.
    const unsafe fn owner(data: *const ()) -> Self {
        // SAFETY: this vtable is paired only with data from Self::raw.
        Self(unsafe { NonNull::new_unchecked(data.cast_mut().cast()) })
    }

    #[expect(
        clippy::panic,
        reason = "RawWaker clone cannot return owner-limit refusal; retain its typed MemoryError panic payload"
    )]
    /// Retains one strong reference for a cloned waker; owner-limit refusal panics with the typed error.
    unsafe fn clone_raw(data: *const ()) -> RawWaker {
        let original = ManuallyDrop::new(unsafe { Self::owner(data) });
        // Waker::clone cannot return a typed refusal. Preserve the provider's
        // unwind behavior at the hard limit, without publishing another owner.
        if let Err(error) = original.try_retain() {
            std::panic::panic_any(error);
        }
        Self::raw(original.0)
    }

    /// Notifies the target and consumes the raw waker's counted strong reference.
    unsafe fn wake_raw(data: *const ()) {
        let owner = unsafe { Self::owner(data) };
        owner.signal().notify();
    }

    /// Notifies the target while leaving the borrowed raw waker's strong reference intact.
    unsafe fn wake_by_ref_raw(data: *const ()) {
        let owner = ManuallyDrop::new(unsafe { Self::owner(data) });
        owner.signal().notify();
    }

    /// Releases exactly the strong reference transferred into this raw waker.
    unsafe fn drop_raw(data: *const ()) {
        drop(unsafe { Self::owner(data) });
    }
}

/// A permanent signal per physical entry, not an owner of the entry or of
/// any future generation. The entry and each Waker own one counted reference.
pub(super) struct WakeSignal<F: 'static, T: 'static, D: 'static>(
    /** Counted permanent entry signal retaining readiness and provider-control backing. */
    WakeOwner<Signal<F, T, D>>,
);

impl<F, T, D> WakeSignal<F, T, D> {
    /// Exact layout of the counted wake cell including its ownership and allocation metadata.
    pub(super) const LAYOUT: Layout = WakeOwner::<Signal<F, T, D>>::LAYOUT;

    /// Provisions the selected typed backing and ownership before any operation is admitted.
    pub(super) fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        control: SharedSlot<'static, Control<F, T, D>>,
    ) -> Result<Self, MemoryError> {
        WakeOwner::prepare(
            memory,
            region,
            Signal {
                ready: AtomicBool::new(false),
                control,
            },
        )
        .map(Self)
    }

    /// Admit one native wake owner while provider reservation can still refuse.
    pub(super) fn try_clone(&self) -> Result<Self, MemoryError> {
        self.0.try_clone().map(Self)
    }

    #[must_use]
    /// Borrows the atomic readiness flag shared by this physical entry's wake owners.
    pub(super) const fn ready(&self) -> &AtomicBool {
        &self.0.signal().ready
    }
}

impl<F: Send, T: Send, D: Send> WakeTarget for Signal<F, T, D> {
    /// Publishes the sticky readiness predicate before notifying the waiting driver or worker.
    fn notify(&self) {
        // Fast-return if readiness was already published; workers clear `ready`
        // with `swap(false, AcqRel)` so any `AcqRel` store sequenced before that
        // clear is observed by the polling worker, and any later swap sees `false`.
        if self.ready.swap(true, Ordering::AcqRel) {
            return;
        }
        // Keep the existing worker queue synchronization and notification.
        drop(lock(&self.control.queue));
        self.control.changed.notify_one();
    }
}

impl<F: Send, T: Send, D: Send> WakeSignal<F, T, D> {
    #[must_use]
    /// Transfers the existing counted wake owner into a native waker without allocating or retaining again.
    pub(super) fn into_waker(self) -> Waker {
        self.0.into_waker()
    }
}
