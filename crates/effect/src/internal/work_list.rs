//! Ordinary and startup-provisioned tables shared by cache and pool operations.
use crate::memory::{FixedVector, MemoryError, SlotLease, SlotPool};
use std::collections::VecDeque;

/// Checked-out prepared work-list backing returned to its pool after entries are cleared.
pub struct PreparedIndexLoan<T: Send + 'static>(
    /// Exclusive loan of the prepared work-list backing.
    SlotLease<'static, FixedVector<'static, T>>,
);
impl<T: Send + 'static> Drop for PreparedIndexLoan<T> {
    /// Retire any resources or registrations still held by this owner.
    fn drop(&mut self) {
        self.0.clear();
    }
}

/// Ordered work queue using ordinary storage or a checked-out fixed-capacity prepared table.
pub enum WorkList<T: Send + 'static> {
    /// Ordinary storage owned by this operation.
    Ordinary(#[doc = "Growable queue owned by this work list."] VecDeque<T>),
    /// Representation backed by explicitly prepared storage.
    Prepared(
        #[doc = "Fixed-capacity queue borrowed from the prepared slot pool."] PreparedIndexLoan<T>,
    ),
}
impl<T: Send + 'static> Default for WorkList<T> {
    /// Create an empty queue using ordinary storage.
    fn default() -> Self {
        Self::Ordinary(VecDeque::new())
    }
}
impl<T: Send + 'static> WorkList<T> {
    /// Acquire one entry from the provisioned backing.
    pub(crate) fn checkout(
        slots: &SlotPool<'static, FixedVector<'static, T>>,
    ) -> Result<Self, MemoryError> {
        Ok(Self::Prepared(PreparedIndexLoan(slots.checkout()?)))
    }

    /// Return the current number of retained entries.
    pub(crate) fn len(&self) -> usize {
        match self {
            Self::Ordinary(entries) => entries.len(),
            Self::Prepared(entries) => entries.0.len(),
        }
    }

    /// Borrow the queued entries in work-list order.
    pub(crate) fn iter(&self) -> impl Iterator<Item = &T> {
        let (first, second) = match self {
            Self::Ordinary(entries) => entries.as_slices(),
            Self::Prepared(entries) => (entries.0.as_slice(), &[][..]),
        };
        first.iter().chain(second)
    }

    /// Process the queued work and retire entries as they complete.
    pub(crate) fn drain(&mut self) -> impl Iterator<Item = T> + '_ {
        let (ordinary, prepared) = match self {
            Self::Ordinary(entries) => (Some(entries.drain(..)), None),
            Self::Prepared(entries) => (None, Some(entries.0.drain())),
        };
        ordinary
            .into_iter()
            .flatten()
            .chain(prepared.into_iter().flatten())
    }
    /// Borrow the queued entries mutably in work-list order.
    pub(crate) fn iter_mut(&mut self) -> impl Iterator<Item = &mut T> {
        let (first, second) = match self {
            Self::Ordinary(entries) => entries.as_mut_slices(),
            Self::Prepared(entries) => (entries.0.as_mut_slice(), &mut [][..]),
        };
        first.iter_mut().chain(second)
    }

    /// Access the value selected by the supplied handle.
    pub(crate) fn get(&self, index: usize) -> Option<&T> {
        match self {
            Self::Ordinary(entries) => entries.get(index),
            Self::Prepared(entries) => entries.0.as_slice().get(index),
        }
    }

    /// Remove the queued work item at the supplied position.
    pub(crate) fn remove(&mut self, index: usize) -> Option<T> {
        match self {
            Self::Ordinary(entries) => entries.remove(index),
            Self::Prepared(entries) => entries.0.remove_at(index),
        }
    }

    /// Acquire ownership that keeps the backing alive.
    pub(crate) fn retain(&mut self, keep: impl FnMut(&T) -> bool) {
        match self {
            Self::Ordinary(entries) => entries.retain(keep),
            Self::Prepared(entries) => entries.0.retain(keep),
        }
    }

    /// Report remaining slots for prepared backing or an unbounded limit for ordinary storage.
    pub(crate) fn remaining(&self) -> usize {
        match self {
            Self::Ordinary(_) => usize::MAX,
            Self::Prepared(entries) => entries.0.capacity() - entries.0.len(),
        }
    }

    /// Reserve additional queue capacity or check the existing prepared limit.
    pub(crate) fn try_reserve_additional(&mut self, count: usize) -> Result<(), MemoryError> {
        match self {
            Self::Ordinary(entries) => entries
                .try_reserve(count)
                .map_err(|_| MemoryError::BackingAllocationFailed),
            Self::Prepared(entries) if count <= entries.0.capacity() - entries.0.len() => Ok(()),
            Self::Prepared(_) => Err(MemoryError::NoSlot),
        }
    }

    /// Append a work item after its backing capacity has been admitted.
    pub(crate) fn push_reserved(&mut self, entry: T) {
        match self {
            Self::Ordinary(entries) => entries.push_back(entry),
            Self::Prepared(entries) => entries.0.push_reserved(entry),
        }
    }

    /// Remove and return the first queued work item.
    pub(crate) fn pop_front(&mut self) -> Option<T> {
        self.remove(0)
    }
}
