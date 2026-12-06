//! Startup-owned graph control and leased ordered metadata for the shared engine.
use super::{AtomId, Graph, Map, Node, Set};
use crate::internal::destruction::{MetadataGuard, MetadataLock};
use crate::memory::{
    Bytes, FixedVector, FramePool, MemoryError, PreparedMemory, RegionId, SharedFrameValue,
    SlotLease, SlotPool,
};
use std::alloc::Layout;
use std::num::NonZeroU64;
use std::sync::Arc;

/// Complete physical graph-instance and ordered-set capacities.
///
/// An edge set is
/// needed for each node and its reverse dependencies, plus caller-selected
/// temporary/snapshot reservations; exhaustion is an explicit `NoSlot` refusal.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct AtomRegistryMemoryCapacity {
    /// Maximum graph instances constructed from this prepared memory.
    pub instances: usize,
    /// Maximum atom registrations retained per graph instance.
    pub atoms: usize,
    /// Maximum atom identities retained in one dependency or change set.
    pub members_per_set: usize,
    /// Maximum separately retained graph sets per instance.
    pub sets_per_instance: usize,
}

pub(super) struct GraphLeaseOwner {
    graph: SlotLease<'static, MetadataLock<Graph>>,
}
impl Drop for GraphLeaseOwner {
    fn drop(&mut self) {
        // Last shared frame retirement owns the unique graph lease. No escaped
        // Atom/AtomRef/read-context handle exists: each retains this frame owner.
        let graph = self.graph.get_mut();
        graph.nodes.clear();
        graph.dependents.clear();
        graph.disposed = false;
        graph.next_generation = Some(NonZeroU64::MIN);
        graph.next_stamp = Some(NonZeroU64::MIN);
    }
}

pub(super) enum GraphOwner {
    Ordinary(Arc<MetadataLock<Graph>>),
    Regional(SharedFrameValue<GraphLeaseOwner>),
}
impl GraphOwner {
    pub(super) fn try_clone(&self) -> Result<Self, MemoryError> {
        match self {
            Self::Ordinary(owner) => Ok(Self::Ordinary(Arc::clone(owner))),
            Self::Regional(owner) => owner.try_clone().map(Self::Regional),
        }
    }
    pub(super) fn same_owner(&self, other: &Self) -> bool {
        match (self, other) {
            (Self::Ordinary(left), Self::Ordinary(right)) => Arc::ptr_eq(left, right),
            (Self::Regional(left), Self::Regional(right)) => left.same_owner(right),
            _ => false,
        }
    }
    pub(super) fn lock(&self) -> MetadataGuard<'_, Graph> {
        match self {
            Self::Ordinary(owner) => owner.lock(),
            Self::Regional(owner) => owner.value().graph.lock(),
        }
    }
}

/// Reusable startup construction authority. Runtime checkout does not allocate;
/// every live registry alias, atom and context retains the actual graph lease.
pub struct AtomRegistryMemory {
    graphs: SlotPool<'static, MetadataLock<Graph>>,
    owners: FramePool<'static>,
    pub(super) recipes: FramePool<'static>,
}
impl AtomRegistryMemory {
    ///
    /// # Errors
    ///
    /// Propagates selected-region layout, allocation or pool-construction failures,
    /// and refusal to retain the supplied recipe storage.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        region: RegionId,
        capacity: AtomRegistryMemoryCapacity,
        recipes: &FramePool<'static>,
    ) -> Result<Self, MemoryError> {
        let graphs = memory.slots(region, capacity.instances, |_| {
            let sets = memory.slots(region, capacity.sets_per_instance, |_| {
                FixedVector::prepare(memory.allocator(region)?, capacity.members_per_set)
            })?;
            Ok(MetadataLock::new(Graph {
                disposed: false,
                next_generation: Some(NonZeroU64::MIN),
                next_stamp: Some(NonZeroU64::MIN),
                nodes: Map::Regional(FixedVector::prepare(
                    memory.allocator(region)?,
                    capacity.atoms,
                )?),
                dependents: Map::Regional(FixedVector::prepare(
                    memory.allocator(region)?,
                    capacity.atoms,
                )?),
                sets: Some(sets),
            }))
        })?;
        Ok(Self {
            graphs,
            owners: memory.frames(region, capacity.instances, Layout::new::<GraphLeaseOwner>())?,
            recipes: recipes.try_clone()?,
        })
    }
    ///
    /// # Errors
    ///
    /// Returns a memory refusal if any retained ownership handle cannot be copied.
    /// The original owner and its stored state remain unchanged.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            graphs: self.graphs.try_clone()?,
            owners: self.owners.try_clone()?,
            recipes: self.recipes.try_clone()?,
        })
    }
    /// Payload/control demand, excluding region allocator headers and padding.
    ///
    /// # Errors
    ///
    /// Returns arithmetic overflow or invalid layout when the selected capacities
    /// cannot be represented.
    pub fn storage_bytes(capacity: AtomRegistryMemoryCapacity) -> Result<Bytes, MemoryError> {
        let array = |item: Layout, count: usize| {
            let size = item
                .size()
                .checked_mul(count)
                .ok_or(MemoryError::ArithmeticOverflow)?;
            Layout::from_size_align(size, item.align())
                .map(|layout| Bytes::new(layout.size()))
                .map_err(|_| MemoryError::InvalidLayout)
        };
        let sets =
            SlotPool::<FixedVector<'static, AtomId>>::storage_bytes(capacity.sets_per_instance)?
                .checked_add(
                    array(Layout::new::<AtomId>(), capacity.members_per_set)?
                        .checked_mul(capacity.sets_per_instance)?,
                )?;
        let graph = sets
            .checked_add(array(Layout::new::<(AtomId, Node)>(), capacity.atoms)?)?
            .checked_add(array(
                Layout::new::<(AtomId, Set<AtomId>)>(),
                capacity.atoms,
            )?)?;
        SlotPool::<MetadataLock<Graph>>::storage_bytes(capacity.instances)?
            .checked_add(graph.checked_mul(capacity.instances)?)?
            .checked_add(FramePool::storage_bytes(
                capacity.instances,
                Layout::new::<GraphLeaseOwner>(),
            )?)
    }
    pub(super) fn checkout(&self) -> Result<GraphOwner, MemoryError> {
        let owner = self.owners.reserve::<GraphLeaseOwner>()?;
        let graph = self.graphs.try_checkout()?;
        Ok(GraphOwner::Regional(
            owner.initialize_shared(GraphLeaseOwner { graph }),
        ))
    }
}
