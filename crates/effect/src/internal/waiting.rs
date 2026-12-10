//! Registration and cleanup of pending observers.

use crate::memory::{Bytes, FixedVector, MemoryError, PreparedMemory, RegionId};

/// The actual slot of one queued entry, not a counter or runtime-provider ID.
/// A caller must check its retained entry identity before removing a reused slot.
#[derive(Clone, Copy)]
pub struct Position(#[doc = "Index into the owning slot table."] usize);

/// Typed entry used by internal waiting.
///
/// # Type parameters
/// - `T`: Value or item type.
pub struct Entry<T> {
    /// Previous record in the linked sequence.
    previous: Option<Position>,
    /// Continuation or linked record reached after this state.
    next: Option<Position>,
    /// Owned value or retained view used by this state.
    value: T,
}

/// Variants of slot used by internal waiting.
///
/// # Type parameters
/// - `T`: Value or item type.
pub enum Slot<T> {
    /// A live waiting entry carrying its value and linked-list neighbors.
    Occupied(#[doc = "Entry owned by the waiting queue until removal."] Entry<T>),
    /// An unused slot carrying the next available position in the free list.
    Vacant(#[doc = "Next free position, if any."] Option<Position>),
}

impl<T> Slot<T> {
    ///
    /// # Type parameters
    /// - `T`: Value or item type.
    ///
    /// # Returns
    /// Type: `Option<&Entry<T>>`.
    /// Returns the value when present, or `None`.
    const fn entry(&self) -> Option<&Entry<T>> {
        match self {
            Self::Occupied(entry) => Some(entry),
            Self::Vacant(_) => None,
        }
    }

    ///
    /// # Type parameters
    /// - `T`: Value or item type.
    ///
    /// # Returns
    /// Type: `Option<&mut Entry<T>>`.
    /// Returns the value when present, or `None`.
    const fn entry_mut(&mut self) -> Option<&mut Entry<T>> {
        match self {
            Self::Occupied(entry) => Some(entry),
            Self::Vacant(_) => None,
        }
    }
}

/// Nominal storage keeps slot representation private to the waiter module.
pub struct OrdinarySlots<T>(#[doc = "Growable table of occupied and reusable slots."] Vec<Slot<T>>);
/// Fixed-capacity prepared backing for an indexed waiting queue.
pub struct PreparedSlots<T>(
    #[doc = "Fixed-capacity table admitted before the queue is used."]
    FixedVector<'static, Slot<T>>,
);
/// Borrowed access to the concrete slot table used by the indexed waiting queue.
pub trait SlotStorage<T> {
    /// Borrow the slot table without changing entry ownership or queue links.
    fn as_slice(&self) -> &[Slot<T>];
    /// Borrow the slot table exclusively to update entries and their queue links.
    fn as_mut_slice(&mut self) -> &mut [Slot<T>];
}
impl<T> SlotStorage<T> for OrdinarySlots<T> {
    /// Borrow the initialized entries as a slice.
    fn as_slice(&self) -> &[Slot<T>] {
        self.0.as_slice()
    }
    /// Borrow the initialized entries exclusively.
    fn as_mut_slice(&mut self) -> &mut [Slot<T>] {
        self.0.as_mut_slice()
    }
}
impl<T> SlotStorage<T> for PreparedSlots<T> {
    /// Borrow the initialized entries as a slice.
    fn as_slice(&self) -> &[Slot<T>] {
        self.0.as_slice()
    }
    /// Borrow the initialized entries exclusively.
    fn as_mut_slice(&mut self) -> &mut [Slot<T>] {
        self.0.as_mut_slice()
    }
}
/// Indexed FIFO links over either ordinary or caller-prepared storage.
/// Free positions come only from removed entries; cancellation never allocates.
pub struct Waiting<T, S = OrdinarySlots<T>> {
    /// Table storing queued or provisioned entries.
    entries: S,
    /// First free position, if one is available.
    free: Option<Position>,
    /// First admitted component in execution order.
    first: Option<Position>,
    /// Last position in the current linked sequence.
    last: Option<Position>,
    /// Number of currently occupied elements.
    len: usize,
    /// Tracks type relationships without storing an additional value.
    marker: std::marker::PhantomData<fn() -> T>,
}
/// Indexed FIFO waiting queue using explicitly prepared slot storage.
pub type PreparedWaiting<T> = Waiting<T, PreparedSlots<T>>;

impl<T> Default for Waiting<T> {
    /// Create an empty queue using ordinary storage.
    fn default() -> Self {
        Self {
            entries: OrdinarySlots(Vec::new()),
            free: None,
            first: None,
            last: None,
            len: 0,
            marker: std::marker::PhantomData,
        }
    }
}
impl<T> Waiting<T> {
    /// Append a waiter to the ordinary queue, reusing a vacant slot when possible.
    pub(crate) fn push_back(&mut self, value: T) -> Position {
        let position = self.vacant_position();
        self.insert(position, value, |entries, entry| entries.0.push(entry))
    }
}
impl<T> PreparedWaiting<T> {
    /// Prepare the backing needed by this operation before it starts.
    pub(crate) fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: usize,
    ) -> Result<Self, MemoryError> {
        Ok(Self {
            entries: PreparedSlots(FixedVector::prepare(memory.allocator(region)?, capacity)?),
            free: None,
            first: None,
            last: None,
            len: 0,
            marker: std::marker::PhantomData,
        })
    }
    /// Compute the bytes needed for the prepared waiting slots.
    pub(crate) fn payload_bytes(capacity: usize) -> Result<Bytes, MemoryError> {
        let layout = std::alloc::Layout::array::<Slot<T>>(capacity)
            .map_err(|_| MemoryError::InvalidLayout)?;
        Ok(Bytes::new(layout.size()))
    }
    /// Append to the prepared queue or return the original value on capacity refusal.
    pub(crate) fn try_push_back(&mut self, value: T) -> Result<Position, (MemoryError, T)> {
        let position = self.vacant_position();
        if position.0 == self.entries.0.len() && self.entries.0.len() == self.entries.0.capacity() {
            return Err((MemoryError::NoSlot, value));
        }
        Ok(self.insert(position, value, |entries, entry| {
            entries.0.push_reserved(entry);
        }))
    }
    /// Insert an entry whose separate physical admission guarantees a free slot.
    /// The resource pool retains one distinct admitted resource outside its idle
    /// queue until this transfer; both shutdown queues have that same width.
    pub(crate) fn push_reserved(&mut self, value: T) -> Position {
        let position = self.vacant_position();
        self.insert(position, value, |entries, entry| {
            entries.0.push_reserved(entry);
        })
    }
}
impl<T, S: SlotStorage<T>> Waiting<T, S> {
    /// Check whether the waiting queue has a live head entry.
    pub(crate) const fn is_empty(&self) -> bool {
        self.first.is_none()
    }
    /// Return the current number of retained entries.
    pub(crate) const fn len(&self) -> usize {
        self.len
    }
    /// Borrow the first live queue entry without removing it.
    pub(crate) fn front(&self) -> Option<&T> {
        self.first
            .and_then(|position| self.entries.as_slice().get(position.0))
            .and_then(Slot::entry)
            .map(|entry| &entry.value)
    }
    /// Borrow each occupied value in FIFO order, including after slot reuse.
    pub(crate) fn iter(&self) -> impl Iterator<Item = &T> {
        let mut next = self.first;
        std::iter::from_fn(move || {
            let entry = self.entries.as_slice().get(next?.0)?.entry()?;
            next = entry.next;
            Some(&entry.value)
        })
    }
    /// Choose the first reusable position or the next slot at the end of the table.
    fn vacant_position(&self) -> Position {
        match self.free {
            Some(position)
                if matches!(
                    self.entries.as_slice().get(position.0),
                    Some(Slot::Vacant(_))
                ) =>
            {
                position
            }
            _ => Position(self.entries.as_slice().len()),
        }
    }
    /// Link an entry at the queue tail, reusing a vacant slot when available.
    fn insert(
        &mut self,
        position: Position,
        value: T,
        append: impl FnOnce(&mut S, Slot<T>),
    ) -> Position {
        if let Some(Slot::Vacant(next)) = self.entries.as_slice().get(position.0) {
            self.free = *next;
        }
        let entry = Slot::Occupied(Entry {
            previous: self.last,
            next: None,
            value,
        });
        if let Some(slot) = self.entries.as_mut_slice().get_mut(position.0) {
            *slot = entry;
        } else {
            append(&mut self.entries, entry);
        }
        if let Some(last) = self
            .last
            .and_then(|last| self.entries.as_mut_slice().get_mut(last.0))
            .and_then(Slot::entry_mut)
        {
            last.next = Some(position);
        } else {
            self.first = Some(position);
        }
        self.last = Some(position);
        self.len += std::num::NonZeroUsize::MIN.get();
        position
    }
    /// # Type parameters
    /// - `T`: Value or item type.
    ///
    /// # Returns
    /// Type: `Option<T>`.
    /// Returns the value when present, or `None`.
    pub(crate) fn pop_front(&mut self) -> Option<T> {
        let position = self.first?;
        self.remove_where(position, |_| true)
    }

    /// # Type parameters
    /// - `T`: Value or item type.
    ///
    /// # Parameters
    /// - `position` (`Position`): The position supplied to this operation.
    /// - `matches` (`impl FnOnce(&T) -> bool`): The matches supplied to this operation.
    ///
    /// # Returns
    /// Type: `Option<T>`.
    /// Returns the value when present, or `None`.
    pub(crate) fn remove_where(
        &mut self,
        position: Position,
        matches: impl FnOnce(&T) -> bool,
    ) -> Option<T> {
        let entry = self.entries.as_slice().get(position.0)?.entry()?;
        if !matches(&entry.value) {
            return None;
        }
        let slot = self.entries.as_mut_slice().get_mut(position.0)?;
        let entry = match std::mem::replace(slot, Slot::Vacant(self.free)) {
            Slot::Occupied(entry) => entry,
            Slot::Vacant(next) => {
                *slot = Slot::Vacant(next);
                return None;
            }
        };
        if let Some(previous) = entry.previous {
            if let Some(previous) = self
                .entries
                .as_mut_slice()
                .get_mut(previous.0)
                .and_then(Slot::entry_mut)
            {
                previous.next = entry.next;
            }
        } else {
            self.first = entry.next;
        }
        if let Some(next) = entry.next {
            if let Some(next) = self
                .entries
                .as_mut_slice()
                .get_mut(next.0)
                .and_then(Slot::entry_mut)
            {
                next.previous = entry.previous;
            }
        } else {
            self.last = entry.previous;
        }
        // Vacant slots carry their own free link. Removing/cancelling never
        // allocates or copies a separate vector of free positions.
        self.free = Some(position);
        self.len -= std::num::NonZeroUsize::MIN.get(); // Exactly one removed entry.
        Some(entry.value)
    }
}

/// Queue invariants for removing and reusing occupied slots.
#[cfg(test)]
mod tests {
    use std::collections::VecDeque;
    use std::sync::Arc;

    /// Verify that removing a middle waiter and reusing its slot preserves FIFO order.
    #[test]
    fn indexed_waiting_links_preserve_order_through_middle_removal_and_slot_reuse() {
        /// Finite queue size used to exercise slot reuse.
        const ENTRIES: usize = 10_000; // A finite high-water/reuse workload, not a queue capacity default.
        let mut list = super::Waiting::default();
        assert!(list.is_empty());
        assert_eq!(list.len(), 0);
        let values: Vec<_> = (0..ENTRIES).map(Arc::new).collect();
        let positions: Vec<_> = values
            .iter()
            .map(|value| list.push_back(Arc::clone(value)))
            .collect();
        assert_eq!(list.len(), values.len());
        let mut expected = VecDeque::from(values.clone()); // Only fixture Arc handles are copied.
        // Remove alternate interior entries, then append the same number of fresh
        // entries. This exercises both neighbor directions and every reused hole.
        for (index, (position, value)) in positions.iter().zip(&values).enumerate() {
            if index % 2 != 0 {
                assert!(
                    list.remove_where(*position, |stored| Arc::ptr_eq(stored, value))
                        .is_some()
                );
                expected.retain(|stored| !Arc::ptr_eq(stored, value));
            }
        }
        let replacements: Vec<_> = (ENTRIES..ENTRIES + ENTRIES / 2).map(Arc::new).collect();
        for value in &replacements {
            let _ = list.push_back(Arc::clone(value));
            expected.push_back(Arc::clone(value));
        }
        for (position, old) in positions.iter().zip(&values) {
            // Matching by actual retained allocation distinguishes live originals
            // from later entries in reused slots, without a guessed generation ID.
            let removed = list.remove_where(*position, |stored| Arc::ptr_eq(stored, old));
            if removed.is_some() {
                expected.retain(|stored| !Arc::ptr_eq(stored, old));
            }
        }
        while let Some(value) = expected.pop_front() {
            assert_eq!(list.pop_front(), Some(value));
            assert_eq!(list.len(), expected.len());
        }
        assert!(list.pop_front().is_none());
        assert!(list.is_empty());
    }
}
