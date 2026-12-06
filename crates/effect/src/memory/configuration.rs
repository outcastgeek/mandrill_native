use super::{Bytes, MemoryError, MemoryPlan, MemoryPolicy, Partition, PreparedMemory, RegionId};
use std::alloc::{Allocator, Layout};
use std::mem::MaybeUninit;

/// An owned, inert descriptor array for macro/configuration code.
///
/// It keeps all startup configuration on the caller's stack/owner, without
/// temporary-borrow escape or implicit heap allocation; preparation copies
/// descriptors to backing.
#[derive(Clone, Copy, Debug)]
pub struct MemoryConfiguration<const N: usize> {
    /// Whole-root byte budget including control, padding, and partition backing.
    total: Bytes,
    /// Retained partition descriptors or their checked offset in root storage.
    partitions: [Partition; N],
    /// Immutable allocation policy governing preparation and execution admission.
    policy: MemoryPolicy,
    /// Maximum requested alignment supported by this prepared backing.
    alignment: usize,
    /// Optional region identifier charged for root control and descriptor backing.
    metadata: Option<RegionId>,
}
impl<const N: usize> MemoryConfiguration<N> {
    ///
    /// # Errors
    /// Returns `MemoryError::DuplicateRegion` if partition identities repeat.
    pub fn new(total: Bytes, partitions: [Partition; N]) -> Result<Self, MemoryError> {
        MemoryPlan::new(total, &partitions)?;
        Ok(Self {
            total,
            partitions,
            policy: MemoryPolicy::PreparedReuse,
            alignment: std::mem::align_of::<usize>(),
            metadata: None,
        })
    }
    #[must_use]
    /// Return the explicit allocation policy selected by this configuration.
    pub const fn policy(mut self, policy: MemoryPolicy) -> Self {
        self.policy = policy;
        self
    }
    ///
    /// # Errors
    /// Returns `MemoryError::InvalidLayout` if the selected alignment cannot form the requested layout.
    pub fn alignment(mut self, alignment: usize) -> Result<Self, MemoryError> {
        Layout::from_size_align(self.total.get(), alignment)
            .map_err(|_| MemoryError::InvalidLayout)?;
        self.alignment = alignment;
        Ok(self)
    }
    ///
    /// # Errors
    /// Returns `MemoryError::UnknownRegion` if the metadata region is absent from the partitions.
    pub fn metadata(mut self, region: RegionId) -> Result<Self, MemoryError> {
        if !self.partitions.iter().any(|p| p.id == region) {
            return Err(MemoryError::UnknownRegion(region));
        }
        self.metadata = Some(region);
        Ok(self)
    }
    ///
    /// # Errors
    /// Returns actual region-selection or layout validation failure for this configuration.
    pub fn plan(&self) -> Result<MemoryPlan<'_>, MemoryError> {
        let mut plan = MemoryPlan::new(self.total, &self.partitions)?
            .policy(self.policy)
            .alignment(self.alignment)?;
        if let Some(region) = self.metadata {
            plan = plan.metadata(region)?;
        }
        Ok(plan)
    }
    ///
    /// # Errors
    /// Returns the actual layout, arithmetic, region-selection, allocation, or ownership refusal while preparing the selected backing.
    pub fn prepare(self) -> Result<PreparedMemory<'static>, MemoryError> {
        self.plan()?.prepare()
    }
    ///
    /// # Errors
    /// Returns the actual layout, arithmetic, region-selection, allocation, or ownership refusal while preparing the selected backing.
    pub fn prepare_in<A: Allocator + Send + Sync + 'static>(
        self,
        allocator: A,
    ) -> Result<PreparedMemory<'static>, MemoryError> {
        self.plan()?.prepare_in(allocator)
    }
    ///
    /// # Errors
    /// Returns the actual layout, region, alignment, or backing-size refusal for caller-supplied storage.
    pub fn prepare_borrowed(
        self,
        backing: &mut [MaybeUninit<u8>],
    ) -> Result<PreparedMemory<'_>, MemoryError> {
        self.plan()?.prepare_borrowed(backing)
    }
}

impl RegionId {
    /// Deterministic allocation-free name mapping. Colliding names are rejected
    /// as duplicate region IDs by plan validation; names are not retained.
    #[must_use]
    pub const fn named(name: &str) -> Self {
        let mut bytes = name.as_bytes();
        let mut hash = 0x811c_9dc5_u32;
        while let Some((byte, rest)) = bytes.split_first() {
            hash = (hash ^ (*byte as u32)).wrapping_mul(0x0100_0193);
            bytes = rest;
        }
        Self(hash)
    }
}
