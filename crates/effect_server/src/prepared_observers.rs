//! Startup-backed per-request observer batches.
use effect::Effect;
use effect::memory::{
    Admission, AdmissionBundle, Bytes, CapacityUnit, FixedVector, MemoryError, PreparedMemory,
    RegionAllocator, RegionId, RegionalOwner, SlotLease, SlotPool,
};

/// Regional strong owner of the startup observer-batch pool.
pub type ObserverBatchPoolOwner<E, R> =
    RegionalOwner<ObserverBatchPool<E, R>, RegionAllocator<'static>>;

/// Startup-prepared fixed observer lists with an optional per-batch slot quota.
pub struct ObserverBatchPool<E: Send + 'static, R: Send + Sync + 'static> {
    slots: SlotPool<'static, FixedVector<'static, Effect<(), E, R>>>,
    admission: Option<Admission<'static, 1>>,
}
/// One exclusive observer list and its admission quota.
/// Dropping the batch clears remaining Effects before returning its slot.
pub struct ObserverBatch<E: Send + 'static, R: Send + Sync + 'static> {
    slot: SlotLease<'static, FixedVector<'static, Effect<(), E, R>>>,
    _quota: Option<AdmissionBundle<'static, 1>>,
    reversed: bool,
}
impl<E: Send + 'static, R: Send + Sync + 'static> ObserverBatchPool<E, R> {
    /// Return the complete regional owner layout used to account for this pool.
    pub(crate) const fn arc_payload_layout() -> std::alloc::Layout {
        ObserverBatchPoolOwner::<E, R>::layout()
    }
    /// Compute exact fresh-partition bytes, alignment, and allocation count for preparing
    /// an `ObserverBatchPoolOwner`.
    pub(crate) fn partition_demand(
        batches: usize,
        observers: usize,
    ) -> Result<crate::PartitionDemand, MemoryError> {
        use crate::partition_demand::{
            fixed_vector_demand, regional_owner_demand, slot_pool_demand,
        };
        let _ = Self::storage_bytes(batches, observers)?;
        let vec_demand =
            fixed_vector_demand::<Effect<(), E, R>>(observers)?.checked_mul(batches)?;
        slot_pool_demand::<FixedVector<'static, Effect<(), E, R>>>(batches)?
            .checked_add(vec_demand)?
            .checked_add(regional_owner_demand::<Self>()?)
    }
    /// Compute slot, Effect-element, and regional-owner backing, rejecting layout or overflow.
    pub(crate) fn storage_bytes(batches: usize, observers: usize) -> Result<Bytes, MemoryError> {
        let values = std::alloc::Layout::array::<Effect<(), E, R>>(observers)
            .map_err(|_| MemoryError::InvalidLayout)?;
        SlotPool::<FixedVector<'static, Effect<(), E, R>>>::storage_bytes(batches)?
            .checked_add(Bytes::new(values.size()).checked_mul(batches)?)?
            .checked_add(ObserverBatchPoolOwner::<E, R>::storage_bytes())
    }
    /// Allocate fixed lists and their regional pool owner in the selected region.
    pub(crate) fn prepare_owner(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        batches: usize,
        observers: usize,
    ) -> Result<ObserverBatchPoolOwner<E, R>, MemoryError> {
        let pool = Self::prepare(memory, region, batches, observers)?;
        RegionalOwner::try_new_in(pool, memory.allocator(region)?)
    }
    /// Allocate fixed lists in the selected region without running observer Effects.
    pub(crate) fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        batches: usize,
        observers: usize,
    ) -> Result<Self, MemoryError> {
        let _ = Self::storage_bytes(batches, observers)?;
        let slots = memory.slots(region, batches, |_| {
            FixedVector::prepare(memory.allocator(region)?, observers)
        })?;
        Ok(Self {
            slots,
            admission: None,
        })
    }
    /// Install a slot-denominated quota; other capacity units are unsupported.
    pub(crate) fn install_admission(
        &mut self,
        admission: Admission<'static, 1>,
    ) -> Result<(), MemoryError> {
        if admission.capacities()[0].unit != CapacityUnit::Slots {
            return Err(MemoryError::UnsupportedRunContract);
        }
        self.admission = Some(admission);
        Ok(())
    }
    /// Reserve one list and, when configured, one quota slot.
    /// Quota refusal drops the checked-out list before returning the memory error.
    pub(crate) fn reserve(&self) -> Result<ObserverBatch<E, R>, MemoryError> {
        let slot = self.slots.checkout()?;
        let quota = self
            .admission
            .as_ref()
            .map(|admission| admission.reserve([1], [0]))
            .transpose()?;
        Ok(ObserverBatch {
            slot,
            _quota: quota,
            reversed: false,
        })
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> ObserverBatch<E, R> {
    /// Return the maximum number of Effects held by this admitted list.
    pub(crate) fn capacity(&self) -> usize {
        self.slot.capacity()
    }
    /// Append an owned Effect or return that same Effect when the list is full.
    pub(crate) fn push(&mut self, effect: Effect<(), E, R>) -> Result<(), Effect<(), E, R>> {
        if self.reversed {
            self.slot.as_mut_slice().reverse();
            self.reversed = false;
        }
        self.slot.push(effect)
    }
    /// Remove the earliest observer Effect, preserving registration order.
    pub(crate) fn pop_front(&mut self) -> Option<Effect<(), E, R>> {
        if !self.reversed {
            self.slot.as_mut_slice().reverse();
            self.reversed = true;
        }
        self.slot.pop()
    }
}
impl<E: Send + 'static, R: Send + Sync + 'static> Drop for ObserverBatch<E, R> {
    /// Destroy unconsumed observer Effects before the list slot becomes reusable.
    fn drop(&mut self) {
        if self.reversed {
            self.slot.as_mut_slice().reverse();
            self.reversed = false;
        }
        self.slot.clear();
    }
}
