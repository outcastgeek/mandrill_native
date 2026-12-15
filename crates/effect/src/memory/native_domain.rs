//! Native transport allocation classes use actual startup-owned byte blocks.
//! Returning a raw native allocation enters the same phased destruction lane;
//! no allocation/metadata is acquired after startup, and close cannot free live
//! blocks. This is a backing primitive, NOT certification of a native consumer.
use super::{
    Admission, AdmissionBundle, Allocation, Bytes, CapacityUnit, FixedVector, Layout, MaybeUninit,
    MemoryError, NonNull, PreparedMemory, RegionId, SlotLease, SlotPool,
};
use super::{NativeAllocation, NativeDomain as Domain, NativeRefusal as Refusal};
use crate::internal::destruction::{DestructionNode, enqueue_prepared};
use std::cell::UnsafeCell;
use std::sync::atomic::{AtomicBool, Ordering};

#[derive(Clone, Copy)]
/// Startup-provisioned class of equal-layout native allocation cells.
pub struct NativeAllocationClass {
    /// Memory-plan region supplying the actual class backing.
    pub region: RegionId,
    /// Size and alignment required by every allocation in this class.
    pub layout: Layout,
    /// Number of simultaneously live native allocations in this class.
    pub slots: usize,
}
/// Startup-owned native byte block whose lease survives phased allocation retirement.
struct Block {
    /// Retained byte backing charged to the selected memory region.
    bytes: Allocation<'static>,
    /// Retained ownership capability keeping control and backing live.
    owner: UnsafeCell<MaybeUninit<BlockOwner>>,
    /// Intrusive destruction node kept stable until all retirement phases finish.
    node: UnsafeCell<DestructionNode>,
}
/// Slot and optional admission lease retained until a native block’s queued return completes.
struct BlockOwner {
    /// Lease retaining physical backing until this owner’s retirement completes.
    _lease: SlotLease<'static, Block>,
    /// Admitted capacity bundle retained until the corresponding physical operation settles.
    _quota: Option<AdmissionBundle<'static, 2>>,
}
// SAFETY: pool values are private. A checkout moves its sole lease into owner,
// and only that allocation accesses bytes until its one release queues the node.
// The queue retains the lease through descendants before returning the slot.
unsafe impl Send for Block {}
unsafe impl Sync for Block {}
/// No-op callback installed when this destruction phase has no live payload.
///
/// # Safety
/// This callback ignores its pointer and requires no initialized payload.
const unsafe fn empty(_: NonNull<DestructionNode>) {}
/// Return the saved native block lease after queued descendant retirement has finished.
///
/// # Safety
/// The node must identify the exact native Block and saved lease installed during checkout, queued and returned only once.
unsafe fn return_block(node: NonNull<DestructionNode>) {
    // SAFETY: exact block pointer installed on checkout, queued once, not reused
    // until this release callback after payload/footer descendants have finished.
    let block = unsafe { &*DestructionNode::context(node).cast::<Block>() };
    let owner = unsafe { (*block.owner.get()).assume_init_read() };
    drop(owner);
}
/// Release a retained slot reference or queue the native block for phased retirement.
///
/// # Safety
/// The pointer must identify the exact live native Block installed by its private allocation constructor and be released only once.
unsafe fn release(pointer: NonNull<()>) {
    // SAFETY: NativeAllocation's exact private constructor owns this live block;
    // it calls release once. The saved lease remains present until return_block.
    let block = unsafe { pointer.cast::<Block>().as_ref() };
    let node = unsafe { NonNull::new_unchecked(block.node.get()) };
    // SAFETY: this initialized node owns its saved lease and is not already queued.
    unsafe { enqueue_prepared(node) };
}
/// Update retained accounting on the exact native Block payload installed for this pool.
///
/// # Safety
/// The pointer must identify the exact initialized payload type for which this tracking shim was installed; its owning lease must remain live.
unsafe fn track_block(pointer: NonNull<u8>, retained: bool) {
    // SAFETY: only the matching private Block pool installs this callback.
    unsafe { pointer.cast::<Block>().as_ref() }
        .bytes
        .set_retained(retained);
}
/// One native allocation size class paired with its prepared block pool.
struct Class {
    /// Checked size and alignment used for matching payload placement and deallocation.
    layout: Layout,
    /// Prepared physical slot pool for this native allocation class.
    pool: SlotPool<'static, Block>,
}
/// Reusable physical byte and allocation-control storage for native containers.
///
/// No Global allocator interception or default native allocation is performed.
/// Applications select class sizes/counts; the transport must explicitly opt in.
pub struct NativeAllocationDomain {
    /// Prepared native allocation classes checked in configured order.
    classes: FixedVector<'static, Class>,
    /// Whether new admission has been closed while existing owners may still settle.
    closed: AtomicBool,
    /// Optional shared coordinator charging native slots and bytes in addition to physical backing.
    admission: Option<Admission<'static, 2>>,
}
impl NativeAllocationDomain {
    /// Checked metadata-region storage demand for `classes`, excluding allocator headers and padding.
    ///
    /// # Errors
    /// Returns a layout or arithmetic-overflow error if the class table or block pools cannot be sized.
    pub fn metadata_storage_bytes(classes: &[NativeAllocationClass]) -> Result<Bytes, MemoryError> {
        let mut total = FixedVector::<'_, Class>::storage_bytes(classes.len())?;
        for class in classes {
            total = total.checked_add(SlotPool::<Block>::storage_bytes(class.slots)?)?;
        }
        Ok(total)
    }
    /// Checked payload-region storage demand summed across all `classes`, excluding allocator headers and padding.
    ///
    /// # Errors
    /// Returns an arithmetic-overflow error if the combined payload footprint overflows.
    pub fn payload_storage_bytes(classes: &[NativeAllocationClass]) -> Result<Bytes, MemoryError> {
        let mut total = Bytes::new(0);
        for class in classes {
            let bytes = Bytes::new(class.layout.size()).checked_mul(class.slots)?;
            total = total.checked_add(bytes)?;
        }
        Ok(total)
    }
    /// Checked combined metadata and payload storage demand for `classes` when sharing one region,
    /// excluding allocator headers and padding.
    ///
    /// # Errors
    /// Returns a layout or arithmetic-overflow error if the combined storage demand cannot be represented.
    pub fn storage_bytes(classes: &[NativeAllocationClass]) -> Result<Bytes, MemoryError> {
        Self::metadata_storage_bytes(classes)?.checked_add(Self::payload_storage_bytes(classes)?)
    }
    ///
    /// # Errors
    /// Returns the actual layout, arithmetic, region-selection, allocation, or ownership refusal while preparing the selected backing. Returns `MemoryError::NoSlot` if the prepared class table cannot accept a record.
    pub fn prepare(
        memory: &PreparedMemory<'static>,
        metadata: RegionId,
        classes: &[NativeAllocationClass],
    ) -> Result<Self, MemoryError> {
        let mut prepared = FixedVector::prepare(memory.allocator(metadata)?, classes.len())?;
        for class in classes {
            let allocator = memory.allocator(class.region)?;
            let pool = SlotPool::prepare_tracked(
                memory,
                metadata,
                class.slots,
                |_| {
                    Ok::<_, MemoryError>(Block {
                        bytes: allocator.allocate_bytes(class.layout)?,
                        owner: UnsafeCell::new(MaybeUninit::uninit()),
                        node: UnsafeCell::new(DestructionNode::new(empty, empty, return_block)),
                    })
                },
                track_block,
            )?;
            // Destination capacity was physically provisioned for every class.
            if prepared
                .push(Class {
                    layout: class.layout,
                    pool,
                })
                .is_err()
            {
                return Err(MemoryError::NoSlot);
            }
        }
        Ok(Self {
            classes: prepared,
            closed: AtomicBool::new(false),
            admission: None,
        })
    }
    /// Couple each class slot and its full class payload size to ordered Slots
    /// and Bytes admission. Metadata and allocator rounding are separate. Using
    /// the same coordinator for a nested reservation charges both layers.
    ///
    /// # Errors
    /// Returns unsupported-contract refusal unless the admission resources use slots followed by bytes.
    pub fn with_admission(mut self, admission: Admission<'static, 2>) -> Result<Self, MemoryError> {
        let capacities = admission.capacities();
        if capacities[0].unit != CapacityUnit::Slots || capacities[1].unit != CapacityUnit::Bytes {
            return Err(MemoryError::UnsupportedRunContract);
        }
        self.admission = Some(admission);
        Ok(self)
    }
    /// Close new native allocation admission while preserving live allocation owners.
    pub fn close(&self) {
        self.closed.store(true, Ordering::Release);
        for class in self.classes.as_slice() {
            class.pool.close();
        }
    }
}
// SAFETY: successful allocations use exclusive live pool slots and initialized
// backing with requested alignment. Both control and bytes are startup-owned;
// the lease travels with the native allocation and release is phased, not quota.
unsafe impl Domain for NativeAllocationDomain {
    /// Select an available native allocation with sufficient size and alignment, preserving closed, busy, capacity, and backing refusal.
    fn try_allocate(&self, layout: Layout) -> Result<NativeAllocation, Refusal> {
        if self.closed.load(Ordering::Acquire) {
            return Err(Refusal::Closed);
        }
        let mut suitable = false;
        for class in self.classes.as_slice() {
            if class.layout.size() < layout.size() || class.layout.align() < layout.align() {
                continue;
            }
            suitable = true;
            let lease = match class.pool.try_checkout() {
                Ok(lease) => lease,
                Err(MemoryError::NoSlot) => continue,
                Err(MemoryError::Closed) => return Err(Refusal::Closed),
                Err(MemoryError::OwnerLimit) => return Err(Refusal::OwnerLimit),
                Err(MemoryError::Busy) => return Err(Refusal::Busy),
                Err(_) => return Err(Refusal::Backing),
            };
            // Linearize admission against whole-domain close, including a
            // class not yet visited by close's pool loop. No native construction
            // has run, so this rollback returns only the acquired physical slot.
            if self.closed.load(Ordering::Acquire) {
                return Err(Refusal::Closed);
            }
            let quota = if let Some(admission) = &self.admission {
                Some(
                    admission
                        .reserve([1, class.layout.size()], [0, 0])
                        .map_err(|error| {
                            if matches!(error, MemoryError::Closed) {
                                Refusal::Closed
                            } else if matches!(error, MemoryError::OwnerLimit) {
                                Refusal::OwnerLimit
                            } else if matches!(error, MemoryError::Busy) {
                                Refusal::Busy
                            } else if matches!(
                                error,
                                MemoryError::NoSlot | MemoryError::CapacityExceeded { .. }
                            ) {
                                Refusal::Capacity
                            } else {
                                Refusal::Backing
                            }
                        })?,
                )
            } else {
                None
            };
            let pointer = NonNull::from(&*lease);
            // SAFETY: exclusive checkout; no earlier allocation/queued owner is
            // live. Data is zeroed before publication, including reused blocks.
            unsafe {
                let block = pointer.as_ref();
                let bytes = block.bytes.pointer;
                bytes.as_ptr().write_bytes(0, layout.size());
                (*block.node.get()).set_context(pointer.as_ptr().cast());
                (*block.owner.get()).write(BlockOwner {
                    _lease: lease,
                    _quota: quota,
                });
                return Ok(NativeAllocation::from_owned_raw(
                    bytes,
                    layout,
                    pointer.cast(),
                    release,
                ));
            }
        }
        Err(if suitable {
            Refusal::Capacity
        } else {
            Refusal::Layout
        })
    }
}
