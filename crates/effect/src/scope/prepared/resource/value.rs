//! Counted invalidatable resource cell; no payload cloning or escaping borrow.
use crate::memory::{MemoryError, SharedSlot};
use crate::{Defect, LibraryDefect};
use std::sync::RwLock;

/// Stable backing grouping the payload with the synchronization or ownership needed to retain it.
pub(super) struct Cell<T> {
    /// Present resource value guarded against concurrent checked borrows and invalidation.
    pub(super) value: RwLock<Option<T>>,
}
/// Checked resource observer. Closed observers retain their generation's cell
/// and reduce available capacity; they can never observe a later resource.
pub struct PreparedResourceValue<T: Send + Sync + 'static> {
    /// Counted backing retaining this specific signal or resource generation.
    pub(super) cell: SharedSlot<'static, Cell<T>>,
}
impl<T: Send + Sync + 'static> PreparedResourceValue<T> {
    ///
    /// # Errors
    ///
    /// Returns a memory refusal if any retained ownership handle cannot be copied.
    /// The original owner and its stored state remain unchanged.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            cell: self.cell.try_clone()?,
        })
    }
    /// Synchronous checked access. The reference cannot escape into returned
    /// owned asynchronous work; invalidation takes the value under the same gate.
    ///
    /// # Errors
    ///
    /// Returns `ResourceScopeEnded` if this generation has been invalidated.
    /// The access callback is invoked only while the resource is present.
    pub fn with<A>(&self, access: impl FnOnce(&T) -> A) -> Result<A, Defect> {
        let value = self
            .cell
            .value
            .read()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        value
            .as_ref()
            .map(access)
            .ok_or_else(|| Defect::from(LibraryDefect::ResourceScopeEnded))
    }
    /// Replaces the generation's value under the write gate and drops any displaced value after releasing the gate.
    pub(super) fn install(&self, value: T) {
        let old = self
            .cell
            .value
            .write()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .replace(value);
        // User destructors never run under the resource gate. Safe construction
        // installs once per exclusive checked-out generation, initially empty.
        drop(old);
    }
    /// Takes the resource under the write gate so no later checked access can borrow it.
    pub(super) fn invalidate(&self) -> Option<T> {
        self.cell
            .value
            .write()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take()
    }
}
/// Ownership adapter retaining the scope or checked resource through its lifecycle boundary.
pub(super) struct Owner<T: Send + Sync + 'static> {
    /// Checked resource ownership invalidated before release or synchronous abandonment.
    pub(super) value: PreparedResourceValue<T>,
}
impl<T: Send + Sync + 'static> Drop for Owner<T> {
    /// Invalidates the resource synchronously and destroys the taken value after the write gate is released.
    fn drop(&mut self) {
        drop(self.value.invalidate());
    }
}
