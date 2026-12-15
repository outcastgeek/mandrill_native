use super::{MemoryError, RegionAllocator};
use std::alloc::Layout;

/// Preserve the application's initialization error separately from capacity
/// refusal; a partial vector drops already initialized elements exactly once.
#[derive(Debug)]
pub enum InitializationError<E> {
    /// Fixed collection storage preparation was refused.
    Memory(#[doc = "Original typed refusal retained by this failure."] MemoryError),
    /// The caller initializer failed while preparing collection elements.
    Initialize(#[doc = "Typed value retained by this memory capability or diagnostic."] E),
}
impl<E: std::fmt::Display> std::fmt::Display for InitializationError<E> {
    /// Format the retained memory error or ownership value through its typed representation.
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Memory(error) => error.fmt(formatter),
            Self::Initialize(error) => error.fmt(formatter),
        }
    }
}
impl<E: std::error::Error + 'static> std::error::Error for InitializationError<E> {}
impl RegionAllocator<'_> {
    /// Empty vector with fallibly reserved element capacity in this allocator.
    /// It may grow only within bounded mode; preparation aliases deny growth
    /// after sealing. A prepared-only public writer must retain its fixed bound.
    ///
    /// # Errors
    /// Returns invalid-layout or collection-reservation refusal if the selected vector capacity cannot be provisioned.
    pub fn vector<T>(self, capacity: usize) -> Result<Vec<T, Self>, MemoryError> {
        Layout::array::<T>(capacity).map_err(|_| MemoryError::InvalidLayout)?;
        let mut values = Vec::new_in(self);
        values
            .try_reserve_exact(capacity)
            .map_err(|_| MemoryError::CollectionReservationFailed)?;
        Ok(values)
    }
    /// Ordered fallible initialization. Reservation occurs before user code;
    /// pushes cannot allocate again within the declared capacity.
    ///
    /// # Errors
    /// Returns vector memory refusal or the selected factory error; already initialized elements are dropped.
    pub fn initialize_vector<T, E, F>(
        self,
        count: usize,
        mut factory: F,
    ) -> Result<Vec<T, Self>, InitializationError<E>>
    where
        F: FnMut(usize) -> Result<T, E>,
    {
        let values = self.vector(count).map_err(InitializationError::Memory)?;
        let mut values = std::mem::DropGuard::new(values, |mut values| {
            retire_values(&mut values);
        });
        for index in 0..count {
            values.push(factory(index).map_err(InitializationError::Initialize)?);
        }
        Ok(std::mem::DropGuard::dismiss(values))
    }
}

/// A prepared, fixed maximum collection over allocator-backed storage. It never
/// exposes Vec growth methods, and rejects before inserting beyond its bound.
pub struct FixedVector<'a, T> {
    /// Initialized values or their checked slab offset retained by the owner.
    values: Vec<T, RegionAllocator<'a>>,
    /// Fixed logical element limit enforced before vector insertion.
    limit: usize,
}

impl<'a, T> FixedVector<'a, T> {
    /// Checked byte footprint of the backing array for `capacity` elements, excluding allocator headers and alignment.
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if the element array layout overflows.
    pub fn storage_bytes(capacity: usize) -> Result<super::Bytes, MemoryError> {
        Layout::array::<T>(capacity)
            .map(|layout| super::Bytes::new(layout.size()))
            .map_err(|_| MemoryError::InvalidLayout)
    }
    ///
    /// # Errors
    /// Returns the actual invalid-layout or collection-reservation refusal for the fixed capacity.
    pub fn prepare(allocator: RegionAllocator<'a>, limit: usize) -> Result<Self, MemoryError> {
        Ok(Self {
            values: allocator.vector(limit)?,
            limit,
        })
    }
    ///
    /// # Errors
    /// Returns the original value if the fixed vector has reached its selected limit.
    pub fn push(&mut self, value: T) -> Result<(), T> {
        self.push_mapped(value, core::convert::identity)
    }
    /// Convert and append an input only after admitting its fixed vector slot.
    ///
    /// # Errors
    /// Returns the original input unchanged when full, without invoking `convert`.
    pub fn push_mapped<U>(&mut self, value: U, convert: impl FnOnce(U) -> T) -> Result<(), U> {
        if self.values.len() == self.limit {
            return Err(value);
        }
        self.values.push(convert(value));
        Ok(())
    }
    /// Internal bulk transfer after a complete capacity check, with no user code
    /// or concurrent access between that check and these ordered placements.
    pub(crate) fn push_reserved(&mut self, value: T) {
        self.values.push(value);
    }
    /// Remove the oldest element without allocating. Remaining elements shift left.
    pub fn remove_first(&mut self) -> Option<T> {
        if self.values.is_empty() {
            None
        } else {
            Some(self.values.remove(0))
        }
    }
    /// Remove one indexed value while preserving the order of remaining values.
    pub(crate) fn remove_at(&mut self, index: usize) -> Option<T> {
        (index < self.values.len()).then(|| self.values.remove(index))
    }
    /// Remove one indexed value in O(1) by swapping with the last element.
    pub(crate) fn swap_remove(&mut self, index: usize) -> Option<T> {
        (index < self.values.len()).then(|| self.values.swap_remove(index))
    }
    /// Caller has proved a free slot and a final marker entry.
    pub(crate) fn insert_before_last_reserved(&mut self, value: T) {
        let index = self.values.len().saturating_sub(1);
        self.values.insert(index, value);
    }
    /// Remove and return the last initialized element, if any.
    pub fn pop(&mut self) -> Option<T> {
        self.values.pop()
    }
    /// Move the values in order, retaining the backing until iteration ends.
    pub fn into_items(mut self) -> impl Iterator<Item = T> {
        self.values.reverse();
        std::iter::from_fn(move || self.pop())
    }
    #[must_use]
    /// Return the number of initialized elements.
    pub const fn len(&self) -> usize {
        self.values.len()
    }
    #[must_use]
    /// Report whether there are no initialized elements.
    pub const fn is_empty(&self) -> bool {
        self.values.is_empty()
    }
    /// Drop initialized elements while retaining the fixed backing storage.
    pub fn clear(&mut self) {
        retire_values(&mut self.values);
    }
    /// Retire the selected values or unused native backing while advancing the cursor before each destructor.
    pub(crate) fn drain(&mut self) -> impl Iterator<Item = T> + '_ {
        self.values.reverse();
        let mut values = std::mem::DropGuard::new(&mut self.values, retire_values::<T>);
        std::iter::from_fn(move || values.pop())
    }
    /// Retire and remove the selected initialized prefix while keeping the remaining values owned.
    pub(crate) fn drain_prefix(&mut self, count: usize) -> impl Iterator<Item = T> + '_ {
        let count = count.min(self.values.len());
        let retained = self.values.len() - count;
        // Allocator-backed Vec::drain is unstable. Move the drained range
        // behind the retained suffix and pop it in its original order.
        if let Some(prefix) = self.values.get_mut(..count) {
            prefix.reverse();
        }
        self.values.rotate_left(count);
        let mut values = std::mem::DropGuard::new(&mut self.values, move |values| {
            if !std::mem::needs_drop::<T>() {
                values.truncate(retained);
                return;
            }
            let mut failures = crate::defect::CleanupUnwinds::new();
            // The unread drained suffix is already reversed: popping preserves
            // its original traversal order and leaves the retained prefix intact.
            while values.len() > retained {
                if let Some(value) = values.pop() {
                    failures.capture(|| drop(value));
                }
            }
            failures.finish();
        });
        (0..count).filter_map(move |_| values.pop())
    }
    /// Remove rejected values without growing backing or changing their order.
    pub(crate) fn retain(&mut self, keep: impl FnMut(&T) -> bool) {
        self.values.retain(keep);
    }
    #[must_use]
    /// Return the fixed maximum number of elements.
    pub const fn capacity(&self) -> usize {
        self.limit
    }
    #[must_use]
    /// Borrow the initialized elements in storage order.
    pub fn as_slice(&self) -> &[T] {
        &self.values
    }
    #[must_use]
    /// Mutably borrow the initialized elements in storage order.
    pub fn as_mut_slice(&mut self) -> &mut [T] {
        &mut self.values
    }
}

// Drop in the same forward order as Vec::clear while removing each owner
// before its callback can unwind. Reversal and popping never allocate.
/// Destroy every initialized vector element while preserving the first ordinary panic or an existing unwind.
fn retire_values<T>(values: &mut Vec<T, RegionAllocator<'_>>) {
    if !std::mem::needs_drop::<T>() {
        values.clear();
        return;
    }
    values.reverse();
    let mut failures = crate::defect::CleanupUnwinds::new();
    while let Some(value) = values.pop() {
        failures.capture(|| drop(value));
    }
    failures.finish();
}
impl<T> Drop for FixedVector<'_, T> {
    /// Release this capability’s ownership, completing its guarded retirement before backing can be reused.
    fn drop(&mut self) {
        self.clear();
    }
}

#[cfg(test)]
/// Tests of partial initialization and panic-preserving vector destruction.
mod cleanup_tests {
    use super::*;
    use crate::memory::{Bytes, MemoryPlan, Partition, RegionId};
    use std::sync::Arc;
    use std::sync::atomic::{AtomicUsize, Ordering};

    /// Test element recording destruction order before deliberately unwinding.
    struct PanickingElement {
        /// Constructor-checked region or slot identity retained for indexed access.
        id: usize,
        /// Shared test log recording deterministic payload retirement order.
        order: Arc<AtomicUsize>,
    }
    impl Drop for PanickingElement {
        /// Release this capability’s ownership, completing its guarded retirement before backing can be reused.
        fn drop(&mut self) {
            let prior = self.order.load(Ordering::SeqCst);
            self.order.store(prior * 10 + self.id, Ordering::SeqCst);
            std::panic::resume_unwind(Box::new(self.id));
        }
    }

    #[test]
    /// Verify that regional vector factory unwind retires partial values without replacing primary.
    fn regional_vector_factory_unwind_retires_partial_values_without_replacing_primary()
    -> Result<(), MemoryError> {
        let region = RegionId(0);
        let bytes = Bytes::new(64 * 1024);
        let partitions = [Partition {
            id: region,
            capacity: bytes,
        }];
        let memory = MemoryPlan::new(bytes, &partitions)?
            .metadata(region)?
            .prepare()?;
        let baseline = memory.usage(region)?.active_allocations;
        let order = Arc::new(AtomicUsize::new(0));
        let allocator = memory.allocator(region)?;
        let failure = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            let _ = allocator.initialize_vector::<PanickingElement, MemoryError, _>(3, |index| {
                if index == 2 {
                    std::panic::resume_unwind(Box::new(99_usize));
                }
                Ok(PanickingElement {
                    id: index + 1,
                    order: Arc::clone(&order),
                })
            });
        }));
        assert!(matches!(failure, Err(payload) if payload.downcast_ref::<usize>() == Some(&99)));
        assert_eq!(order.load(Ordering::SeqCst), 12);
        assert_eq!(memory.usage(region)?.active_allocations, baseline);
        Ok(())
    }

    #[test]
    /// Verify that regional vector clear and drop finish all destructors and preserve first panic.
    fn regional_vector_clear_and_drop_finish_all_destructors_and_preserve_first_panic()
    -> Result<(), MemoryError> {
        let region = RegionId(0);
        let bytes = Bytes::new(64 * 1024);
        let partitions = [Partition {
            id: region,
            capacity: bytes,
        }];
        let memory = MemoryPlan::new(bytes, &partitions)?
            .metadata(region)?
            .prepare()?;
        let baseline = memory.usage(region)?.active_allocations;
        for clear in [true, false] {
            let order = Arc::new(AtomicUsize::new(0));
            let mut values = FixedVector::prepare(memory.allocator(region)?, 3)?;
            for id in 1..=3 {
                values.push_reserved(PanickingElement {
                    id,
                    order: Arc::clone(&order),
                });
            }
            let mut values = Some(values);
            let failure = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                if clear {
                    if let Some(values) = &mut values {
                        values.clear();
                    }
                } else {
                    drop(values.take());
                }
            }));
            assert!(matches!(failure, Err(payload) if payload.downcast_ref::<usize>() == Some(&1)));
            assert_eq!(order.load(Ordering::SeqCst), 123);
            assert!(values.as_ref().is_none_or(FixedVector::is_empty));
            drop(values);
            assert_eq!(memory.usage(region)?.active_allocations, baseline);
        }
        Ok(())
    }
}
