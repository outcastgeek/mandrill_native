//! A region-backed mutable reference with ordinary atomic callback semantics.
//! Callbacks invoked under its value gate must not reenter the same reference.
//! These synchronous helpers leave panic conversion to their prepared caller.
use crate::memory::{Bytes, MemoryError, PreparedMemory, RegionAllocator, RegionId, RegionalOwner};
use std::sync::Mutex;

/// A single prepared cell; handles share its actual backing without a new Arc.
pub struct PreparedAtomicRef<T: Send + 'static> {
    /// Actual regional backing for the synchronized value and shared-owner control.
    slot: RegionalOwner<Mutex<T>, RegionAllocator<'static>>,
}
impl<T: Send + 'static> PreparedAtomicRef<T> {
    /// Inline shared-owner control and cell; allocator overhead and T-owned pointees are additional.
    ///
    /// # Errors
    ///
    /// This layout-only query performs no admission and currently returns no error.
    pub const fn storage_bytes() -> Result<Bytes, MemoryError> {
        Ok(RegionalOwner::<Mutex<T>, RegionAllocator<'static>>::storage_bytes())
    }
    /// Provision the cell, returning the initial value unchanged on refusal.
    ///
    /// # Errors
    ///
    /// Returns selected-region allocator selection or allocation refusal
    /// together with the original input value.
    #[allow(clippy::result_large_err)]
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        initial: T,
    ) -> Result<Self, (MemoryError, T)> {
        let allocator = match memory.allocator(region) {
            Ok(allocator) => allocator,
            Err(error) => return Err((error, initial)),
        };
        RegionalOwner::try_new_in_retaining(Mutex::new(initial), allocator)
            .map(|slot| Self { slot })
            .map_err(|(error, value)| {
                (
                    error,
                    value
                        .into_inner()
                        .unwrap_or_else(std::sync::PoisonError::into_inner),
                )
            })
    }
    /// Fallibly retain the same cell.
    ///
    /// # Errors
    ///
    /// Returns checked regional ownership refusal. The original reference and
    /// its current value remain unchanged.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            slot: self.slot.try_clone()?,
        })
    }
    /// Borrow the value mutex for trusted atomic operations.
    fn value(&self) -> &Mutex<T> {
        &self.slot
    }
    /// Inspect under the value gate. The callback must not reenter this reference.
    ///
    /// # Panics
    ///
    /// Propagates a panic from `inspect`.
    pub fn with_now<B: Send + 'static>(&self, inspect: impl FnOnce(&T) -> B) -> B {
        let value = self
            .value()
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        inspect(&value)
    }
    /// Explicitly clone a snapshot. Cloning T can itself allocate.
    pub fn get_now(&self) -> T
    where
        T: Clone,
    {
        self.with_now(Clone::clone)
    }
    /// Atomically compute a replacement; callback unwind preserves the installed
    /// value and identity, though interior mutations are ordinary Rust effects.
    /// The replaced value is destroyed after releasing the value gate.
    ///
    /// # Panics
    ///
    /// Propagates an update or replaced-value destructor panic. The old value
    /// is retired after the value gate is released.
    pub fn modify_now<B: Send + 'static>(&self, update: impl FnOnce(&T) -> (B, T)) -> B {
        let (result, old) = {
            let mut value = self
                .value()
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            let (result, next) = update(&value);
            let old = std::mem::replace(&mut *value, next);
            drop(value);
            (result, old)
        };
        drop(old);
        result
    }
    /// Atomically replace using a callback under the gate.
    pub fn update_now(&self, update: impl FnOnce(&T) -> T) {
        self.modify_now(|value| ((), update(value)));
    }
    /// Mutate under the gate; unwind may leave partial mutations as in ordinary Rust.
    ///
    /// # Panics
    ///
    /// Propagates an update panic, preserving any partial in-place mutation.
    pub fn modify_in_place_now<B: Send + 'static>(&self, update: impl FnOnce(&mut T) -> B) -> B {
        let mut value = self
            .value()
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        update(&mut value)
    }
    /// Run the factory before locking, then replace and retire the old value outside the gate.
    pub fn set_with_now(&self, factory: impl FnOnce() -> T) {
        let next = factory();
        let old = {
            let mut value = self
                .value()
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            std::mem::replace(&mut *value, next)
        };
        drop(old);
    }
}
