//! Reusable admitted union diagnostic builders for one binary operation.
use super::BinaryError;
use crate::memory::{
    Bytes, FixedVector, MemoryError, PreparedMemory, RegionId, SharedSlot, SlotLease, SlotPool,
};
use crate::schema::{PreparedJsonArrayBuilder, PreparedJsonArrayPool};
use std::sync::Mutex;

/// One admitted array builder collecting the failures of a union branch.
type Builder = PreparedJsonArrayBuilder<BinaryError>;
/// Fixed-capacity inventory of builders available to a single bank.
type List = FixedVector<'static, Builder>;
/// Locked inventory temporarily removed while its builders are drained.
type Cell = Mutex<Option<List>>;
/// Explicit simultaneous banks and builders admitted into each bank.
#[derive(Clone, Copy, Debug)]
pub struct PreparedBinaryUnionCapacity {
    /// Number of concurrent encoding bundles.
    pub banks: usize,
    /// Actual diagnostic array builders held per bundle.
    pub builders_per_bank: usize,
}
impl PreparedBinaryUnionCapacity {
    /// Region controls and vector slots. Error arrays and their frame backing are separate.
    ///
    /// # Errors
    /// Returns a memory error if bank descriptor or combined storage demand overflows.
    pub fn storage_bytes(self) -> Result<Bytes, MemoryError> {
        let layout = std::alloc::Layout::array::<Builder>(self.builders_per_bank)
            .map_err(|_| MemoryError::InvalidLayout)?;
        SlotPool::<Cell>::storage_bytes(self.banks)?
            .checked_add(Bytes::new(layout.size()).checked_mul(self.banks)?)
    }
}
/// Region-backed banks; each admission also claims its real error-array builders.
pub struct PreparedBinaryUnionPool {
    /// Startup-prepared cells providing independent builder banks.
    cells: SlotPool<'static, Cell>,
}
impl PreparedBinaryUnionPool {
    /// Prepare bank control cells and fixed builder storage.
    ///
    /// # Errors
    /// Returns a memory error if the selected region cannot prepare every bank and its fixed builder vector.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: PreparedBinaryUnionCapacity,
    ) -> Result<Self, MemoryError> {
        let _ = capacity.storage_bytes()?;
        let cells = memory.slots(region, capacity.banks, |_| {
            Ok(Mutex::new(Some(FixedVector::prepare(
                memory.allocator(region)?,
                capacity.builders_per_bank,
            )?)))
        })?;
        Ok(Self { cells })
    }
    /// Claim a bank and populate it with admitted shared diagnostic builders.
    pub(super) fn admit(
        &self,
        errors: &PreparedJsonArrayPool<BinaryError>,
    ) -> Result<Bank, MemoryError> {
        let slot = self.cells.checkout()?;
        let mut cleanup = Drain::take(slot)?;
        drain_builders(cleanup.values.as_mut().ok_or(MemoryError::Closed)?);
        let count = cleanup
            .values
            .as_ref()
            .ok_or(MemoryError::Closed)?
            .capacity();
        let slot = cleanup.restore()?;
        let bank = Bank {
            slot: Some(slot.share()),
        };
        for _ in 0..count {
            let builder = errors.reserve_shared()?;
            let rejected = {
                let slot = bank.slot.as_ref().ok_or(MemoryError::Closed)?;
                let mut guard = slot
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                match guard.as_mut() {
                    Some(values) => values.push(builder).err(),
                    None => Some(builder),
                }
            };
            if let Some(builder) = rejected {
                drop(builder);
                return Err(MemoryError::NoSlot);
            }
        }
        Ok(bank)
    }
}
// On unwind, return the emptied actual fixed vector before returning its slot.
/// Drop every builder while keeping the remaining drain active across unwind.
fn drain_builders(values: &mut List) {
    let mut continuation = std::mem::DropGuard::new(values, |values| {
        while let Some(builder) = values.pop() {
            drop(builder);
        }
    });
    while let Some(builder) = continuation.pop() {
        drop(builder);
    }
    let _ = std::mem::DropGuard::dismiss(continuation);
}
/// Temporarily extracted bank inventory restored before its cell is released.
struct Drain {
    /// Exclusive cell owner awaiting restoration of its inventory.
    slot: Option<SlotLease<'static, Cell>>,
    /// Extracted builder inventory restored explicitly or during drop.
    values: Option<List>,
}
impl Drain {
    /// Extract a cell inventory under its lock, retaining exclusive ownership.
    fn take(slot: SlotLease<'static, Cell>) -> Result<Self, MemoryError> {
        let values = slot
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .take()
            .ok_or(MemoryError::Closed)?;
        Ok(Self {
            slot: Some(slot),
            values: Some(values),
        })
    }
    /// Put the inventory back before returning the exclusive cell owner.
    fn restore(mut self) -> Result<SlotLease<'static, Cell>, MemoryError> {
        let slot = self.slot.take().ok_or(MemoryError::Closed)?;
        let values = self.values.take().ok_or(MemoryError::Closed)?;
        *slot
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(values);
        Ok(slot)
    }
}
impl Drop for Drain {
    /// Clear the byte payload before returning its prepared slot to the reusable pool.
    fn drop(&mut self) {
        if let (Some(slot), Some(values)) = (self.slot.take(), self.values.take()) {
            *slot
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner) = Some(values);
            drop(slot);
        }
    }
}
/// Shared ownership of one admitted bank until all checked-out builders return.
pub(super) struct Bank {
    /// Shared cell retaining the builder inventory and its physical storage.
    slot: Option<SharedSlot<'static, Cell>>,
}
impl Bank {
    /// Retain this bank before handing one of its builders to a caller.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            slot: Some(self.slot.as_ref().ok_or(MemoryError::Closed)?.try_clone()?),
        })
    }
    /// Remove an available builder while retaining its return destination.
    pub(super) fn checkout(&self) -> Result<BankBuilder, MemoryError> {
        let bank = self.try_clone()?;
        let builder = {
            let slot = self.slot.as_ref().ok_or(MemoryError::Closed)?;
            let mut guard = slot
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            guard
                .as_mut()
                .ok_or(MemoryError::Closed)?
                .pop()
                .ok_or(MemoryError::NoSlot)?
        };
        Ok(BankBuilder {
            builder: Some(builder),
            bank,
        })
    }
}
impl Drop for Bank {
    /// Clear the byte payload before returning its prepared slot to the reusable pool.
    fn drop(&mut self) {
        if let Some(slot) = self.slot.take()
            && let Some(slot) = slot.into_last()
            && let Ok(mut drain) = Drain::take(slot)
            && let Some(values) = drain.values.as_mut()
        {
            drain_builders(values);
        }
    }
}
/// Checked-out diagnostic builder returned to its bank unless published.
pub(super) struct BankBuilder {
    /// Builder still owned by this checkout; absent after publication.
    builder: Option<Builder>,
    /// Return destination retained for the duration of the checkout.
    bank: Bank,
}
impl BankBuilder {
    /// Report diagnostic slots in the checked-out builder.
    pub(super) fn capacity(&self) -> usize {
        self.builder.as_ref().map_or(0, Builder::capacity)
    }
    /// Append a failure or return it unchanged when the builder is full.
    pub(super) fn try_push(&mut self, error: BinaryError) -> Result<(), BinaryError> {
        match &mut self.builder {
            Some(builder) => builder.try_push(error),
            None => Err(error),
        }
    }
    /// Transfer the builder into a shared immutable diagnostic array.
    pub(super) fn publish(
        mut self,
    ) -> Result<crate::schema::SharedPreparedJsonArray<BinaryError>, MemoryError> {
        Ok(self.builder.take().ok_or(MemoryError::Closed)?.publish())
    }
}
impl Drop for BankBuilder {
    /// Clear the byte payload before returning its prepared slot to the reusable pool.
    fn drop(&mut self) {
        if let Some(mut builder) = self.builder.take() {
            builder.clear();
            let remaining = if let Some(slot) = &self.bank.slot {
                let mut guard = slot
                    .lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner);
                match guard.as_mut() {
                    Some(list) => list.push(builder).err(),
                    None => Some(builder),
                }
            } else {
                Some(builder)
            };
            drop(remaining);
        }
    }
}
