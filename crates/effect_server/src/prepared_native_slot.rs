//! Startup-owned native extension loan controls.
use crate::host::NativeSlot;
use crate::partition_demand::{
    PartitionDemand, fixed_vector_demand, regional_owner_demand, slot_pool_demand,
};
use effect::memory::{
    Bytes, FixedVector, MemoryError, PreparedMemory, RegionAllocator, RegionId, RegionalOwner,
    SharedSlot, SlotPool,
};
use std::cell::UnsafeCell;
use std::mem::MaybeUninit;
use std::ops::Deref;
use std::sync::atomic::{AtomicUsize, Ordering};

/// Uninitialized native slot storage with an atomic count of published loans.
/// Only the affine vacancy initializes it; the final loan removes its value.
struct Payload<E: Send + 'static, R: Send + Sync + 'static> {
    loans: AtomicUsize,
    slot: UnsafeCell<MaybeUninit<NativeSlot<E, R>>>,
}
// SAFETY: installation is exclusive to an affine vacancy; removal belongs to
// the final atomic loan. Counted control ownership excludes registry reuse.
// A frozen shared reference exists only through a live loan, so removal cannot
// overlap a borrow. RegionalOwner::get_mut synchronizes final loan retirement with reuse.
unsafe impl<E: Send + 'static, R: Send + Sync + 'static> Sync for Payload<E, R> where
    NativeSlot<E, R>: Send + Sync
{
}

/// Regional strong-control payload retaining the separately prepared native slot.
struct Control<E: Send + 'static, R: Send + Sync + 'static> {
    payload: SharedSlot<'static, Payload<E, R>>,
}
/// Per-slot nonblocking cell holding one regional control owner.
type Cell<E, R> = crate::TryCell<RegionalOwner<Control<E, R>, RegionAllocator<'static>>>;
/// Fixed registry of regional controls claimed per-slot without a global lock.
type Controls<E, R> = FixedVector<'static, Cell<E, R>>;

/// Regional strong owner of the startup native-extension registry.
pub type NativeSlotRegistryOwner<E, R> =
    RegionalOwner<NativeSlotRegistry<E, R>, RegionAllocator<'static>>;

/// Startup registry whose controls cannot be reused while external strong owners remain.
pub struct NativeSlotRegistry<E: Send + 'static, R: Send + Sync + 'static> {
    controls: SharedSlot<'static, Controls<E, R>>,
    cursor: AtomicUsize,
}
/// Counted immutable native-slot loan; the last loan destroys the installed slot.
pub struct NativeSlotRef<E: Send + 'static, R: Send + Sync + 'static> {
    control: RegionalOwner<Control<E, R>, RegionAllocator<'static>>,
}
/// Exclusive admission token allowed to initialize one native-extension slot.
pub struct NativeSlotVacancy<E: Send + 'static, R: Send + Sync + 'static> {
    control: RegionalOwner<Control<E, R>, RegionAllocator<'static>>,
}

impl<E: Send + 'static, R: Send + Sync + 'static> NativeSlotRegistry<E, R> {
    /// Return the alignment required by both inner controls and the registry owner.
    pub(crate) fn control_alignment() -> usize {
        RegionalOwner::<Control<E, R>, RegionAllocator<'static>>::layout()
            .align()
            .max(NativeSlotRegistryOwner::<E, R>::layout().align())
    }
    /// Region payload, index and complete allocator-owned control/header demand.
    pub(crate) fn storage_bytes(count: usize) -> Result<Bytes, MemoryError> {
        let entries = std::alloc::Layout::array::<Cell<E, R>>(count)
            .map_err(|_| MemoryError::InvalidLayout)?;
        SlotPool::<Payload<E, R>>::storage_bytes(count)?
            .checked_add(SlotPool::<Controls<E, R>>::storage_bytes(1)?)?
            .checked_add(Bytes::new(entries.size()))?
            .checked_add(
                RegionalOwner::<Control<E, R>, RegionAllocator<'static>>::storage_bytes()
                    .checked_mul(count)?,
            )
    }
    /// Exact fresh-partition demand (including allocator headers & alignment) for preparing
    /// `NativeSlotRegistryOwner`.
    pub(crate) fn partition_demand(count: usize) -> Result<PartitionDemand, MemoryError> {
        let _ = Self::storage_bytes(count)?;
        slot_pool_demand::<Payload<E, R>>(count)?
            .checked_add(fixed_vector_demand::<Cell<E, R>>(count)?)?
            .checked_add(regional_owner_demand::<Control<E, R>>()?.checked_mul(count)?)?
            .checked_add(slot_pool_demand::<Controls<E, R>>(1)?)?
            .checked_add(regional_owner_demand::<Self>()?)
    }
    /// Prepare slot payloads, regional controls and their fixed registry in the selected region.
    pub(crate) fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        count: usize,
    ) -> Result<Self, MemoryError> {
        let _ = Self::storage_bytes(count)?;
        let payloads = memory.slots(region, count, |_| {
            Ok(Payload {
                loans: AtomicUsize::new(0),
                slot: UnsafeCell::new(MaybeUninit::uninit()),
            })
        })?;
        let mut controls = FixedVector::prepare(memory.allocator(region)?, count)?;
        for _ in 0..count {
            let control = RegionalOwner::try_new_in(
                Control {
                    payload: payloads.checkout()?.share(),
                },
                memory.allocator(region)?,
            )?;
            if let Err(cell) = controls.push(crate::TryCell::new(control)) {
                drop(cell);
                return Err(MemoryError::NoSlot);
            }
        }
        let mut controls = Some(controls);
        let registry = memory.slots(region, 1, |_| controls.take().ok_or(MemoryError::NoSlot))?;
        Ok(Self {
            controls: registry.checkout()?.share(),
            cursor: AtomicUsize::new(0),
        })
    }
    /// Scan per-slot without waiting for a control with no external strong owners.
    ///
    /// Skips concurrently claimed slots; returns `Busy` only if all slots are mid-claim,
    /// and `NoSlot` when all controls are occupied.
    pub(crate) fn reserve(&self) -> Result<NativeSlotVacancy<E, R>, MemoryError> {
        let slice = self.controls.as_slice();
        if slice.is_empty() {
            return Err(MemoryError::NoSlot);
        }
        let start = self.cursor.fetch_add(1, Ordering::Relaxed) % slice.len();
        let mut busy = false;
        let mut selected = None;
        if let Some((head, tail)) = slice.split_at_checked(start) {
            for slot in tail.iter().chain(head.iter()) {
                let Some(mut cell) = slot.try_lock() else {
                    busy = true;
                    continue;
                };
                if RegionalOwner::get_mut(&mut *cell).is_some() {
                    selected = Some(cell.try_clone()?);
                    break;
                }
            }
        }
        let control = selected.ok_or(if busy {
            MemoryError::Busy
        } else {
            MemoryError::NoSlot
        })?;
        Ok(NativeSlotVacancy { control })
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> NativeSlotVacancy<E, R> {
    /// Initialize the reserved slot before publishing its first counted immutable loan.
    pub(crate) fn publish(self, slot: NativeSlot<E, R>) -> NativeSlotRef<E, R> {
        // SAFETY: this affine vacancy is the only external strong owner and no
        // loans exist. Publish initialized storage before exposing the first loan.
        unsafe {
            (*self.control.payload.slot.get()).write(slot);
        }
        self.control.payload.loans.store(1, Ordering::Release);
        NativeSlotRef {
            control: self.control,
        }
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> NativeSlotRef<E, R> {
    /// Retain the strong control before incrementing its corresponding loan count.
    pub(crate) fn try_clone(&self) -> Result<Self, MemoryError> {
        let control = self.control.try_clone()?;
        // The counted control is cloned first. Its Arc-like overflow bound is
        // reached before this loan count can overflow; &self retains one loan.
        control.payload.loans.fetch_add(1, Ordering::Relaxed);
        Ok(Self { control })
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> Deref for NativeSlotRef<E, R> {
    type Target = NativeSlot<E, R>;
    /// Borrow initialized slot data while this loan excludes final removal and registry reuse.
    fn deref(&self) -> &Self::Target {
        // SAFETY: publish initializes the slot before creating the first loan.
        // This counted loan prevents removal until its borrow has ended.
        unsafe { (&*self.control.payload.slot.get()).assume_init_ref() }
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> Drop for NativeSlotRef<E, R> {
    /// Destroy installed slot data on the final loan while its control still excludes reuse.
    fn drop(&mut self) {
        if self.control.payload.loans.fetch_sub(1, Ordering::AcqRel) == 1 {
            // SAFETY: publish initialized this slot, and this final loan is the
            // sole consuming reader. The control strong owner remains live
            // through payload destruction, excluding registry reuse even while
            // the count is zero and destruction runs outside the gate.
            let retired = unsafe { (&*self.control.payload.slot.get()).assume_init_read() };
            drop(retired);
        }
    }
}

#[cfg(test)]
/// Contracts for regional control allocation and vacancy reuse after external owners retire.
mod tests {
    use super::*;
    use effect::memory::{MemoryPlan, Partition};
    #[test]
    /// Verify preparation and vacancy reuse avoid global allocation and prevent reuse
    /// while an otherwise unpublished control remains retained.
    fn cold_controls_and_vacancy_reuse_have_no_global_allocations() -> Result<(), MemoryError> {
        let region = RegionId(0);
        let bytes = Bytes::new(256 * 1024);
        let memory = MemoryPlan::new(
            bytes,
            &[Partition {
                id: region,
                capacity: bytes,
            }],
        )?
        .metadata(region)?
        .alignment(64)?
        .prepare()?;
        let (registry, allocations) = crate::prepared_native_bytes::tests::counted(|| {
            RegionalOwner::try_new_in(
                NativeSlotRegistry::<(), ()>::prepare(&memory, region, 1)?,
                memory.allocator(region)?,
            )
        });
        assert_eq!(allocations, 0);
        let registry = registry?;
        assert!(NativeSlotRegistry::<(), ()>::control_alignment() <= 64);
        let _memory = memory.seal();
        let (result, allocations) = crate::prepared_native_bytes::tests::counted(|| {
            let vacancy = registry.reserve()?;
            assert!(matches!(registry.reserve(), Err(MemoryError::NoSlot)));
            // Even with no published loan, an external control owner excludes
            // reuse until its own retirement, as during payload destruction.
            let retiring = vacancy.control.try_clone()?;
            drop(vacancy);
            assert!(matches!(registry.reserve(), Err(MemoryError::NoSlot)));
            drop(retiring);
            drop(registry.reserve()?);
            Ok::<_, MemoryError>(())
        });
        result?;
        assert_eq!(allocations, 0);
        Ok(())
    }
}
