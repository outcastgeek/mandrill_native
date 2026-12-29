//! Strong ownership whose control and payload use an explicit allocator.
use super::{Bytes, MemoryError};
use std::alloc::{Allocator, Layout};
use std::fmt;
use std::marker::PhantomData;
use std::ops::Deref;
use std::ptr::NonNull;
use std::sync::atomic::{AtomicUsize, Ordering, fence};

/// Shared ownership header retaining allocation layout, synchronization, and payload metadata.
struct Header<T, A> {
    /// Counted owners retaining the initialized header or slot generation.
    references: AtomicUsize,
    /// Original allocator retained for matching final deallocation.
    allocator: A,
    /// Payload ownership marker, initialized native value, or test value retained by this record.
    value: T,
}
/// Immutable shared ownership allocated fallibly from the caller's authority.
///
/// The owned allocator survives final payload destruction and frees the exact
/// original layout even when destruction unwinds. `try_clone` does not allocate
/// and reports `MemoryError::OwnerLimit` when the reference count cannot grow. No Weak handles
/// exist. `get_mut` requires an exclusive owner borrow and excludes all aliases.
pub struct RegionalOwner<T, A: Allocator> {
    /// Non-null pointer into backing retained by this ownership capability.
    pointer: NonNull<Header<T, A>>,
    /// Lifetime and type-ownership marker for the retained raw pointer.
    marker: PhantomData<Header<T, A>>,
}
// SAFETY: synchronized strong ownership retains immutable T and its allocator;
// mutable access additionally requires an exclusive, sole-owner reference.
unsafe impl<T: Send + Sync, A: Allocator + Send + Sync> Send for RegionalOwner<T, A> {}
unsafe impl<T: Send + Sync, A: Allocator + Send + Sync> Sync for RegionalOwner<T, A> {}
impl<T, A: Allocator> RegionalOwner<T, A> {
    /// Complete control, allocator and payload layout; allocator rounding is extra.
    #[must_use]
    pub const fn layout() -> Layout {
        Layout::new::<Header<T, A>>()
    }
    #[must_use]
    /// Compute storage for the shared owner control and its inline payload.
    pub const fn storage_bytes() -> Bytes {
        Bytes::new(Self::layout().size())
    }
    ///
    /// # Errors
    /// Returns `MemoryError::CollectionReservationFailed` if the selected allocator refuses shared-owner backing.
    pub fn try_new_in(value: T, allocator: A) -> Result<Self, MemoryError> {
        let block = allocator
            .allocate(Self::layout())
            .map_err(|_| MemoryError::CollectionReservationFailed)?;
        // SAFETY: this unique live block was just allocated by this allocator
        // for Self::layout; both allocation and allocator transfer to the owner.
        Ok(unsafe { Self::initialize_block(value, allocator, block) })
    }
    /// # Safety
    /// `block` must be a live unique allocation from `allocator` with exactly
    /// `Self::layout()`. Ownership of that allocation transfers to this owner.
    const unsafe fn initialize_block(value: T, allocator: A, block: NonNull<[u8]>) -> Self {
        let pointer = block.cast::<Header<T, A>>();
        // SAFETY: the exact Header allocation is unique, aligned and initialized
        // before any counted owner can be observed.
        unsafe {
            pointer.as_ptr().write(Header {
                references: AtomicUsize::new(1),
                allocator,
                value,
            });
        }
        Self {
            pointer,
            marker: PhantomData,
        }
    }
    /// Retain the same allocation before committing work. Refusal leaves the
    /// exact owner count unchanged, so retirement can make a later retry succeed.
    ///
    /// # Errors
    /// Returns `MemoryError::OwnerLimit` if the existing owner cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        // SAFETY: this live owner retains the initialized atomic header.
        unsafe { self.pointer.as_ref() }
            .references
            .try_update(Ordering::Relaxed, Ordering::Relaxed, |count| {
                count
                    .checked_add(1)
                    .filter(|next| *next <= isize::MAX.unsigned_abs())
            })
            .map_err(|_| MemoryError::OwnerLimit)?;
        Ok(Self {
            pointer: self.pointer,
            marker: PhantomData,
        })
    }

    /// Borrow the payload mutably only when this handle is the unique owner.
    pub fn get_mut(&mut self) -> Option<&mut T> {
        // SAFETY: this exclusive owner borrow prevents cloning this handle;
        // observing one strong owner with no Weak excludes every other handle.
        if unsafe { self.pointer.as_ref() }
            .references
            .load(Ordering::Acquire)
            != 1
        {
            return None;
        }
        Some(unsafe { &mut (*self.pointer.as_ptr()).value })
    }
}
impl<'a, T> RegionalOwner<T, super::RegionAllocator<'a>> {
    /// Preserve the original payload and exact regional allocation refusal.
    pub(crate) fn try_new_in_retaining(
        value: T,
        allocator: super::RegionAllocator<'a>,
    ) -> Result<Self, (MemoryError, T)> {
        let block =
            match allocator
                .shared
                .allocate(allocator.index, Self::layout(), allocator.preparation)
            {
                Ok(block) => block,
                Err(error) => return Err((error, value)),
            };
        // SAFETY: shared.allocate returned this unique live block from the
        // same allocator for Self::layout; ownership transfers with allocator.
        Ok(unsafe { Self::initialize_block(value, allocator, block) })
    }
}
impl<T, A: Allocator> Deref for RegionalOwner<T, A> {
    /// Initialized payload borrowed through the retained ownership capability.
    type Target = T;
    /// Borrow the initialized payload while its retained ownership capability remains live.
    fn deref(&self) -> &T {
        // SAFETY: counted immutable ownership retains T throughout the borrow.
        unsafe { &self.pointer.as_ref().value }
    }
}
impl<T: fmt::Debug, A: Allocator> fmt::Debug for RegionalOwner<T, A> {
    /// Format the retained memory error or ownership value through its typed representation.
    fn fmt(&self, output: &mut fmt::Formatter<'_>) -> fmt::Result {
        fmt::Debug::fmt(&**self, output)
    }
}
impl<T, A: Allocator> Drop for RegionalOwner<T, A> {
    /// Release this capability’s ownership, completing its guarded retirement before backing can be reused.
    fn drop(&mut self) {
        // SAFETY: this is one counted owner of this exact initialized header.
        if unsafe { self.pointer.as_ref() }
            .references
            .fetch_sub(1, Ordering::Release)
            != 1
        {
            return;
        }
        fence(Ordering::Acquire);
        let pointer = self.pointer;
        // SAFETY: the last owner uniquely moves A out. Never drop the whole
        // Header after this move; only T remains to be destroyed.
        let allocator = unsafe { std::ptr::addr_of!((*pointer.as_ptr()).allocator).read() };
        let mut failures = crate::defect::CleanupUnwinds::new();
        failures.capture(|| {
            // SAFETY: last-owner retirement destroys this exact T exactly once.
            unsafe {
                std::ptr::addr_of_mut!((*pointer.as_ptr()).value).drop_in_place();
            }
        });
        failures.capture(|| {
            // SAFETY: all payload borrows ended, and original allocator/layout
            // are retained through both successful and unwinding destruction.
            unsafe {
                allocator.deallocate(pointer.cast(), Self::layout());
            }
        });
        failures.capture(|| drop(allocator));
        failures.finish();
    }
}

#[cfg(test)]
/// Tests exercising finite allocator provenance and lifecycle invariants.
mod tests {
    use super::*;
    use crate::memory::{MemoryPlan, Partition, RegionId};
    use std::sync::Arc;

    #[test]
    /// Verify that regional owner payload drop preserves existing unwind.
    fn regional_owner_payload_drop_preserves_existing_unwind() -> Result<(), MemoryError> {
        /// Test payload deliberately panicking during destruction.
        struct PanicValue;
        impl Drop for PanicValue {
            /// Release this capability’s ownership, completing its guarded retirement before backing can be reused.
            fn drop(&mut self) {
                std::panic::resume_unwind(Box::new("payload"));
            }
        }
        let region = RegionId(0);
        let bytes = Bytes::new(64 * 1024);
        let memory = MemoryPlan::new(
            bytes,
            &[Partition {
                id: region,
                capacity: bytes,
            }],
        )?
        .metadata(region)?
        .alignment(128)?
        .prepare()?;
        let owner = RegionalOwner::try_new_in(PanicValue, memory.allocator(region)?)?;
        let outcome = std::panic::catch_unwind(std::panic::AssertUnwindSafe(move || {
            let _owner = owner;
            std::panic::resume_unwind(Box::new("primary"));
        }));
        assert_eq!(
            outcome
                .err()
                .and_then(|payload| payload.downcast::<&str>().ok())
                .as_deref(),
            Some(&"primary")
        );
        Ok(())
    }

    #[test]
    /// Verify that owned allocator retains backing and unique mutation excludes aliases.
    fn owned_allocator_retains_backing_and_unique_mutation_excludes_aliases()
    -> Result<(), Box<dyn std::error::Error>> {
        #[repr(align(128))]
        /// Test value retaining its observable destruction counter.
        struct Value {
            /// Payload ownership marker, initialized native value, or test value retained by this record.
            value: usize,
            /// Shared test counter recording payload destructor calls.
            drops: Arc<AtomicUsize>,
        }
        impl Drop for Value {
            /// Release this capability’s ownership, completing its guarded retirement before backing can be reused.
            fn drop(&mut self) {
                self.drops.fetch_add(1, Ordering::SeqCst);
            }
        }
        let region = RegionId(0);
        let bytes = Bytes::new(64 * 1024);
        let memory = MemoryPlan::new(
            bytes,
            &[Partition {
                id: region,
                capacity: bytes,
            }],
        )?
        .metadata(region)?
        .alignment(128)?
        .prepare()?;
        let drops = Arc::new(AtomicUsize::new(0));
        let allocator = memory.allocator(region)?;
        let (owner, allocations) = crate::telemetry::counted_test_allocations(|| {
            RegionalOwner::try_new_in(
                Value {
                    value: 7,
                    drops: drops.clone(),
                },
                allocator,
            )
        });
        assert_eq!(allocations, 0);
        let mut owner = owner?;
        assert_eq!(((&raw const *owner) as usize) % 128, 0);
        let alias = owner.try_clone()?;
        assert!(owner.get_mut().is_none());
        drop(alias);
        owner.get_mut().ok_or(MemoryError::Busy)?.value = 8;
        let memory = memory.seal();
        drop(memory);
        std::thread::spawn(move || {
            assert_eq!(owner.value, 8);
            drop(owner);
        })
        .join()
        .map_err(|_| "regional owner drop thread panicked")?;
        assert_eq!(drops.load(Ordering::SeqCst), 1);
        Ok(())
    }
}
