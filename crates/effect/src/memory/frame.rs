//! Stable-address initialized frames. The underlying mutable slot is private:
//! once placed, a pinned value can only be projected as Pin or dropped in place.
use super::pool::{ReturnSubscription, SharedSlotOwner, WeakSlotOwner};
use super::{
    Allocation, Bytes, MemoryError, PreparedMemory, RegionId, SlotLease, SlotPool, SlotPoolUsage,
};
use crate::internal::destruction::{DestructionNode, enqueue_prepared};
use std::alloc::Layout;
use std::cell::UnsafeCell;
use std::future::Future;
use std::marker::PhantomData;
use std::mem::{ManuallyDrop, MaybeUninit};
use std::pin::Pin;
use std::ptr::NonNull;
use std::task::{Context, Poll};

/// Private stable-address cell holding native payload backing and its destruction bookkeeping.
struct Cell<'a> {
    /// Physical allocation retaining aligned payload bytes at their stable address.
    storage: Allocation<'a>,
    /// Initialized payload state or initialized-prefix count used by destruction.
    initialized: UnsafeCell<bool>,
    /// Exact payload destructor installed when its concrete type is initialized.
    destroy: unsafe fn(NonNull<u8>),
    /// Whether a footer remains initialized after payload destruction.
    footer_live: UnsafeCell<bool>,
    /// Retained settlement value or exact destructor for the frame’s final retirement phase.
    footer: unsafe fn(NonNull<u8>),
    /// Intrusive destruction node kept stable until all retirement phases finish.
    node: UnsafeCell<DestructionNode>,
    /// Saved physical cell lease retained while intrusive destruction is queued.
    queued: UnsafeCell<MaybeUninit<SlotLease<'a, Self>>>,
}
// SAFETY: a live payload is installed only under a unique frame reservation for
// Send values. Queue metadata is accessed only by the intrusive drain protocol;
// no shared reference permits payload mutation or moving initialized values.
unsafe impl Send for Cell<'_> {}
/// No-op callback installed when this destruction phase has no live payload.
///
/// # Safety
/// This callback ignores its pointer and requires no initialized payload.
const unsafe fn empty(_: NonNull<u8>) {}
/// Run payload destruction for the exact retained frame cell installed in this queue node.
///
/// # Safety
/// The node must contain the exact retained Cell context and live queued lease installed by `RuntimeFrame`.
unsafe fn destroy_node(node: NonNull<DestructionNode>) {
    // SAFETY: RuntimeFrame installed a static Cell context and a retained lease;
    // shared Cell access mutates only the initialized flag through UnsafeCell.
    unsafe { (&*DestructionNode::context(node).cast::<Cell<'static>>()).clear() };
}
/// Retire the retained frame footer after its payload descendants complete.
///
/// # Safety
/// The node must retain its exact Cell after payload descendants have finished and before its footer is destroyed.
unsafe fn footer_node(node: NonNull<DestructionNode>) {
    // SAFETY: queued cell remains retained after its payload descendants.
    unsafe { (&*DestructionNode::context(node).cast::<Cell<'static>>()).clear_footer() };
}
/// Consume the queue’s saved frame lease after payload and footer destruction complete.
///
/// # Safety
/// The node must retain the exact initialized queued lease, consumed once after payload and footer retirement.
unsafe fn release_node(node: NonNull<DestructionNode>) {
    // SAFETY: queued owner was initialized once before enqueue, and this callback
    // consumes it only after payload destruction and unlinking the node.
    unsafe {
        let cell = &*DestructionNode::context(node).cast::<Cell<'static>>();
        let owner = (*cell.queued.get()).assume_init_read();
        drop(owner);
    }
}
/// Destroy the exact initialized payload at its retained aligned address.
///
/// # Safety
/// The pointer must identify an initialized T at suitable alignment with exclusive authority to destroy it exactly once.
unsafe fn destroy<T>(pointer: NonNull<u8>) {
    // SAFETY: initialized state records exactly this T at this aligned address;
    // the unique frame owner clears state before invoking destruction once.
    unsafe { std::ptr::drop_in_place(pointer.cast::<T>().as_ptr()) };
}
impl Cell<'_> {
    /// Clear footer-live state before invoking its type-specific destructor.
    fn clear_footer(&self) {
        // SAFETY: unique cell drain/final destruction only; clear before Drop.
        let live = unsafe { &mut *self.footer_live.get() };
        if *live {
            *live = false;
            unsafe { (self.footer)(self.storage.pointer) };
        }
    }
    /// Clear initialized state before destroying retained payload so unwinding cannot destroy it twice.
    fn clear(&self) {
        // SAFETY: only the unique live frame, its drain, or final pool destruction
        // accesses initialized state; none exposes Cell through a shared API.
        let initialized = unsafe { &mut *self.initialized.get() };
        if *initialized {
            *initialized = false;
            // SAFETY: unique private cell ownership, initialized type/drop function
            // and matching pointer. Clearing first also protects unwind/reentrancy.
            unsafe { (self.destroy)(self.storage.pointer) };
        }
    }
}
impl Drop for Cell<'_> {
    /// Release this capability’s ownership, completing its guarded retirement before backing can be reused.
    fn drop(&mut self) {
        let mut failures = crate::defect::CleanupUnwinds::new();
        failures.capture(|| self.clear());
        failures.capture(|| self.clear_footer());
        failures.finish();
    }
}

/// A physically prepared, finite set of stable-address frame payloads.
///
/// It may be used with borrowed backing directly, or owned backing for static
/// callbacks. This is storage, not a proof of an arbitrary Effect's complete
/// run demand.
pub struct FramePool<'a> {
    /// Fixed prepared cell storage retained by this pool or native reservation run.
    cells: SlotPool<'a, Cell<'a>>,
    /// Checked size and alignment used for matching payload placement and deallocation.
    layout: Layout,
}
impl<'a> FramePool<'a> {
    /// Actual fixed-cell bookkeeping plus payload backing (allocator control
    /// metadata remains charged by `PreparedMemory` itself).
    ///
    /// # Errors
    /// Returns an invalid-layout or arithmetic-overflow error if the requested backing cannot be represented.
    pub fn storage_bytes(count: usize, layout: Layout) -> Result<Bytes, MemoryError> {
        SlotPool::<Cell<'a>>::storage_bytes(count)?
            .checked_add(Bytes::new(layout.size()).checked_mul(count)?)
    }
    ///
    /// # Errors
    /// Returns an invalid-layout or arithmetic-overflow error if the requested backing cannot be represented.
    pub fn storage_bytes_with_return_listeners(
        count: usize,
        layout: Layout,
        listeners: usize,
    ) -> Result<Bytes, MemoryError> {
        SlotPool::<Cell<'a>>::storage_bytes_with_return_listeners(count, listeners)?
            .checked_add(Bytes::new(layout.size()).checked_mul(count)?)
    }
    /// Reserve a prepared observer for physical slot returns before registering its waker.
    pub(crate) fn subscribe_returns(&self) -> Result<FrameReturnSubscription<'a>, MemoryError> {
        Ok(FrameReturnSubscription {
            listener: self.cells.subscribe_returns()?,
        })
    }
    /// Read free physical slot capacity under the metadata gate, propagating gate refusal.
    pub(crate) fn available(&self) -> Result<usize, MemoryError> {
        self.cells.available()
    }
    /// Return fixed capacity excluding slots retired because their generations cannot advance.
    pub(crate) fn reusable_capacity(&self) -> usize {
        self.cells.reusable_capacity()
    }
    #[must_use]
    /// Return the number of physical frames currently checked out.
    pub fn active(&self) -> usize {
        self.cells.active()
    }

    /// Read-only physical SLOT checkout accounting, including refused checkouts.
    /// Typed layout rejections happen before checkout and are not counted.
    #[must_use]
    pub fn usage(&self) -> SlotPoolUsage {
        self.cells.usage()
    }

    /// Compare the retained physical pool owners.
    pub(crate) fn same_pool(&self, other: &Self) -> bool {
        self.cells.same_pool(&other.cells)
    }
    ///
    /// # Errors
    /// Returns `MemoryError::OwnerLimit` if the existing owner cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            cells: self.cells.try_clone()?,
            layout: self.layout,
        })
    }
    #[must_use]
    /// Return the size and alignment required by this frame storage shape.
    pub const fn layout(&self) -> Layout {
        self.layout
    }
    #[must_use]
    /// Return the fixed number of physical frame cells.
    pub const fn capacity(&self) -> usize {
        self.cells.capacity()
    }
    /// Close new frame admission while preserving outstanding owners.
    pub fn close(&self) {
        self.cells.close();
    }
    /// Check actual concrete layout and check out physical storage BEFORE
    /// constructing captures/futures or committing a broader admission bundle.
    /// Wait only for the short slot-metadata gate, never for free capacity.
    /// A full pool still returns `NoSlot` immediately after taking that gate.
    ///
    /// # Errors
    /// Returns unsupported size/alignment or actual slot checkout refusal before accepting a typed frame.
    pub fn reserve<T: Send>(&self) -> Result<FrameReservation<'a, T>, MemoryError> {
        let layout = Layout::new::<T>();
        validate_layout(layout, self.layout)?;
        Ok(FrameReservation {
            cell: self.cells.checkout()?,
            value: PhantomData,
        })
    }

    /// Validate the concrete layout before checking out a type-erased empty frame.
    pub(crate) fn reserve_layout(&self, layout: Layout) -> Result<FrameVacancy<'a>, MemoryError> {
        validate_layout(layout, self.layout)?;
        Ok(FrameVacancy {
            cell: self.cells.checkout()?,
            layout,
        })
    }
    /// Check payload size and alignment before waiting for the metadata gate and checking out a frame.
    pub(crate) fn reserve_blocking<T: Send>(&self) -> Result<FrameReservation<'a, T>, MemoryError> {
        let layout = Layout::new::<T>();
        if layout.align() > self.layout.align() {
            return Err(MemoryError::UnsupportedAlignment {
                requested: layout.align(),
                supported: self.layout.align(),
            });
        }
        if layout.size() > self.layout.size() {
            return Err(MemoryError::ValueTooLarge {
                requested: Bytes::new(layout.size()),
                capacity: Bytes::new(self.layout.size()),
            });
        }
        Ok(FrameReservation {
            cell: self.cells.checkout()?,
            value: PhantomData,
        })
    }
}

/// Reject payload alignment or size exceeding the selected frame layout before checkout.
const fn validate_layout(required: Layout, available: Layout) -> Result<(), MemoryError> {
    if required.align() > available.align() {
        return Err(MemoryError::UnsupportedAlignment {
            requested: required.align(),
            supported: available.align(),
        });
    }
    if required.size() > available.size() {
        return Err(MemoryError::ValueTooLarge {
            requested: Bytes::new(required.size()),
            capacity: Bytes::new(available.size()),
        });
    }
    Ok(())
}

// This empty lease retains an already checked region cell before the concrete
// future is made. Placement rechecks the same layout without another checkout.
/// Exclusive empty frame lease whose concrete payload type is not yet selected.
pub struct FrameVacancy<'a> {
    /// Retained physical slot lease or generation-aware cell owner.
    cell: SlotLease<'a, Cell<'a>>,
    /// Checked size and alignment used for matching payload placement and deallocation.
    layout: Layout,
}

impl<'a> FrameVacancy<'a> {
    /// Validate the requested concrete payload layout against the already admitted vacant frame.
    pub(crate) fn typed<T: Send>(self, _value: &T) -> Result<FrameReservation<'a, T>, MemoryError> {
        validate_layout(Layout::new::<T>(), self.layout)?;
        Ok(FrameReservation {
            cell: self.cell,
            value: PhantomData,
        })
    }
}
/// Prepared observer notified when a physical frame returns to its pool.
pub struct FrameReturnSubscription<'a> {
    /// Prepared notification record retained by this subscription.
    listener: ReturnSubscription<'a, Cell<'a>>,
}
impl FrameReturnSubscription<'_> {
    /// Register the task waker in the already admitted return-notification record.
    pub(crate) fn register(&self, waker: &std::task::Waker) {
        self.listener.register(waker);
    }
    /// Remove the registered waker from this admitted notification record.
    pub(crate) fn take_waker(&self) -> Option<std::task::Waker> {
        self.listener.take_waker()
    }
}

/// Concurrent physical pool snapshots for one explicit execution capability.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct RunFramesUsage {
    /// Physical checkout usage for work frames.
    pub work: SlotPoolUsage,
    /// Physical checkout usage for independently reserved cleanup frames.
    pub cleanup: SlotPoolUsage,
    /// Detached cancellation state slots; listener quotas remain independent.
    pub cancellations: Option<SlotPoolUsage>,
    /// Linked child states reserved for one native owner at a time.
    pub child_cancellations: Option<SlotPoolUsage>,
}
/// Separate physical work/cleanup frame capacity for one runtime storage policy.
///
/// Control frames cannot alias work frames, so saturation cannot consume the
/// cleanup reserve. This is not yet a complete prepared interpreter descriptor.
pub struct RunFrames {
    /// Work frame storage or admitted work-resource counters.
    pub(crate) work: FramePool<'static>,
    /// Independent frame pool reserved for finalization and cleanup work.
    pub(crate) cleanup: FramePool<'static>,
    /// Prepared bank funding run cancellation tokens and observers.
    cancellations: Option<crate::cancellation::PreparedCancellationBank>,
    /// Independent bank funding linked child cancellation tokens.
    child_cancellations: Option<crate::cancellation::PreparedCancellationBank>,
}
impl RunFrames {
    ///
    /// # Errors
    /// Returns `MemoryError::ControlPoolAlias` if work and cleanup refer to the same physical pool.
    pub fn new(work: FramePool<'static>, cleanup: FramePool<'static>) -> Result<Self, MemoryError> {
        if work.cells.same_pool(&cleanup.cells) {
            return Err(MemoryError::ControlPoolAlias);
        }
        Ok(Self {
            work,
            cleanup,
            cancellations: None,
            child_cancellations: None,
        })
    }
    /// Provision independent fresh cancellation states for ordinary region-backed
    /// runs. Each admitted run retains its state through complete settlement.
    ///
    /// # Errors
    /// Returns the actual layout, arithmetic, region-selection, allocation, or ownership refusal while preparing the selected backing.
    pub fn with_cancellation(
        mut self,
        memory: &PreparedMemory<'static>,
        region: RegionId,
        runs: usize,
        listeners_per_run: usize,
    ) -> Result<Self, MemoryError> {
        self.cancellations = Some(
            crate::cancellation::PreparedCancellationBank::prepare_detached(
                memory,
                region,
                runs,
                listeners_per_run,
            )?,
        );
        Ok(self)
    }
    /// Payload and metadata storage bytes for `with_cancellation`.
    ///
    /// # Errors
    /// Returns an invalid-layout or arithmetic-overflow error if the demand cannot be represented.
    pub fn cancellation_storage_bytes(
        runs: usize,
        listeners_per_run: usize,
    ) -> Result<Bytes, MemoryError> {
        crate::cancellation::PreparedCancellationBank::detached_storage_bytes(
            runs,
            listeners_per_run,
        )
    }
    /// Exact partition bytes (including region allocator headers/padding) for `with_cancellation`.
    ///
    /// # Errors
    /// Returns an invalid-layout or arithmetic-overflow error if the demand cannot be represented.
    pub fn cancellation_partition_bytes(
        runs: usize,
        listeners_per_run: usize,
    ) -> Result<Bytes, MemoryError> {
        crate::cancellation::PreparedCancellationBank::detached_partition_bytes(
            runs,
            listeners_per_run,
        )
    }
    /// Payload and metadata storage bytes for `with_child_cancellation`.
    ///
    /// # Errors
    /// Returns an invalid-layout or arithmetic-overflow error if the demand cannot be represented.
    pub fn child_cancellation_storage_bytes(
        children: usize,
        listeners_per_child: usize,
    ) -> Result<Bytes, MemoryError> {
        crate::cancellation::PreparedCancellationBank::storage_bytes(children, listeners_per_child)
    }
    /// Exact partition bytes (including region allocator headers/padding) for `with_child_cancellation`.
    ///
    /// # Errors
    /// Returns an invalid-layout or arithmetic-overflow error if the demand cannot be represented.
    pub fn child_cancellation_partition_bytes(
        children: usize,
        listeners_per_child: usize,
    ) -> Result<Bytes, MemoryError> {
        crate::cancellation::PreparedCancellationBank::partition_bytes(
            children,
            listeners_per_child,
        )
    }
    /// Payload and metadata storage bytes for `with_child_cancellation_groups`.
    ///
    /// # Errors
    /// Returns an invalid-layout or arithmetic-overflow error if the demand cannot be represented.
    pub fn child_cancellation_groups_storage_bytes(
        states: usize,
        listeners_per_child: usize,
        parent_groups: std::num::NonZeroUsize,
        links_per_parent: std::num::NonZeroUsize,
    ) -> Result<Bytes, MemoryError> {
        crate::cancellation::PreparedCancellationBank::group_storage_bytes(
            states,
            listeners_per_child,
            parent_groups.get(),
            links_per_parent.get(),
        )
    }
    /// Exact partition bytes (including region allocator headers/padding) for `with_child_cancellation_groups`.
    ///
    /// # Errors
    /// Returns an invalid-layout or arithmetic-overflow error if the demand cannot be represented.
    pub fn child_cancellation_groups_partition_bytes(
        states: usize,
        listeners_per_child: usize,
        parent_groups: std::num::NonZeroUsize,
        links_per_parent: std::num::NonZeroUsize,
    ) -> Result<Bytes, MemoryError> {
        crate::cancellation::PreparedCancellationBank::group_partition_bytes(
            states,
            listeners_per_child,
            parent_groups.get(),
            links_per_parent.get(),
        )
    }
    /// Provision linked children for native owners using the existing loader
    /// cancellation tree. One owner retains the physical link list until its
    /// last child retires; exhaustion never selects an ordinary child instead.
    ///
    /// # Errors
    /// Returns the actual layout, arithmetic, region-selection, allocation, or ownership refusal while preparing the selected backing.
    pub fn with_child_cancellation(
        mut self,
        memory: &PreparedMemory<'static>,
        region: RegionId,
        children: usize,
        listeners_per_child: usize,
    ) -> Result<Self, MemoryError> {
        self.child_cancellations = Some(crate::cancellation::PreparedCancellationBank::prepare(
            memory,
            region,
            children,
            listeners_per_child,
        )?);
        Ok(self)
    }
    /// Provision several independent parent link lists from the same child-state bank.
    /// Hosts track their request children while nested races can admit both contenders.
    ///
    /// # Errors
    /// Returns the actual layout, arithmetic, region-selection, allocation, or ownership refusal while preparing the selected backing.
    pub fn with_child_cancellation_groups(
        mut self,
        memory: &PreparedMemory<'static>,
        region: RegionId,
        states: usize,
        listeners_per_child: usize,
        parent_groups: std::num::NonZeroUsize,
        links_per_parent: std::num::NonZeroUsize,
    ) -> Result<Self, MemoryError> {
        self.child_cancellations = Some(
            crate::cancellation::PreparedCancellationBank::prepare_groups(
                memory,
                region,
                states,
                listeners_per_child,
                parent_groups.get(),
                links_per_parent.get(),
            )?,
        );
        Ok(self)
    }
    /// Borrow the independently prepared bank funding child cancellation tokens.
    pub(crate) fn cancellation_children(
        &self,
        parent: &crate::Cancellation,
    ) -> Result<Option<crate::PreparedCancellationTree>, MemoryError> {
        self.child_cancellations
            .as_ref()
            .map(|bank| bank.bind(parent).map(crate::PreparedCancellationTree))
            .transpose()
    }
    /// Reserve the child cancellation token and its parent link from independently prepared cancellation backing.
    pub(crate) fn reserve_linked_cancellation(
        &self,
        parent: &crate::Cancellation,
    ) -> Result<crate::Cancellation, MemoryError> {
        self.child_cancellations
            .as_ref()
            .ok_or(MemoryError::MissingRuntimeStorage)?
            .reserve_linked_ordinary(parent)
    }
    /// Reserve cancellation storage for a cache loader without borrowing unrelated work frames.
    pub(crate) fn reserve_loader_cancellation(
        &self,
        parent: &crate::Cancellation,
    ) -> Result<crate::cancellation::LoaderCancellation, MemoryError> {
        let bank = self
            .child_cancellations
            .as_ref()
            .ok_or(MemoryError::MissingRuntimeStorage)?;
        crate::cancellation::LoaderCancellation::linked(parent, bank)
    }
    /// Read existing pool counters without admitting a run or changing state.
    #[must_use]
    pub fn usage(&self) -> RunFramesUsage {
        RunFramesUsage {
            work: self.work.usage(),
            cleanup: self.cleanup.usage(),
            cancellations: self
                .cancellations
                .as_ref()
                .map(crate::cancellation::PreparedCancellationBank::usage),
            child_cancellations: self
                .child_cancellations
                .as_ref()
                .map(crate::cancellation::PreparedCancellationBank::usage),
        }
    }
    /// Reserve a fresh prepared cancellation token from this authority.
    /// Hosts can retain the token to request cancellation of a frame-backed run.
    ///
    /// # Errors
    /// Returns missing-runtime-storage refusal if no token pool is selected, or the actual detached-token admission refusal.
    pub fn reserve_cancellation(&self) -> Result<crate::Cancellation, MemoryError> {
        self.cancellations
            .as_ref()
            .ok_or(MemoryError::MissingRuntimeStorage)?
            .reserve_detached()
    }
    ///
    /// # Errors
    /// Returns the actual owner-limit refusal while retaining selected frame or cancellation pools.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            work: self.work.try_clone()?,
            cleanup: self.cleanup.try_clone()?,
            cancellations: self
                .cancellations
                .as_ref()
                .map(crate::cancellation::PreparedCancellationBank::try_clone)
                .transpose()?,
            child_cancellations: self
                .child_cancellations
                .as_ref()
                .map(crate::cancellation::PreparedCancellationBank::try_clone)
                .transpose()?,
        })
    }
}

/// A checked physical reservation for one concrete T. No payload exists yet;
/// dropping it returns the empty slot. Placement itself cannot fail later.
pub struct FrameReservation<'a, T: Send> {
    /// Retained physical slot lease or generation-aware cell owner.
    cell: SlotLease<'a, Cell<'a>>,
    /// Payload ownership marker, initialized native value, or test value retained by this record.
    value: PhantomData<T>,
}

/// An empty physical frame slot whose backing layout has already been checked
/// against its target type at reservation time. Dropping it returns the slot.
pub struct RecycledFrame<'a> {
    /// Retained physical slot lease or generation-aware cell owner.
    cell: SlotLease<'a, Cell<'a>>,
}
impl<'a> RecycledFrame<'a> {
    /// Re-type an already layout-validated empty slot without another pool checkout.
    ///
    /// # Safety
    /// The underlying pool's layout must already have been validated for `T`,
    /// and the slot must contain no initialized payload or live footer.
    pub(crate) unsafe fn into_reservation_unchecked<T: Send>(self) -> FrameReservation<'a, T> {
        debug_assert!(!unsafe { *self.cell.initialized.get() });
        debug_assert!(!unsafe { *self.cell.footer_live.get() });
        FrameReservation {
            cell: self.cell,
            value: PhantomData,
        }
    }
}

/// One vacant frame checked for either of two eventual payloads. Both layout
/// checks precede the single checkout; choosing a payload cannot fail later.
pub struct FrameAlternatives<'a, A: Send, B: Send> {
    /// Retained physical slot lease or generation-aware cell owner.
    cell: SlotLease<'a, Cell<'a>>,
    /// Payload ownership marker, initialized native value, or test value retained by this record.
    value: PhantomData<(A, B)>,
}

impl<'a, A: Send, B: Send> FrameAlternatives<'a, A, B> {
    /// Validate both possible payload layouts before taking the single physical frame reservation.
    pub(crate) fn reserve(pool: &FramePool<'a>) -> Result<Self, MemoryError> {
        validate_layout(Layout::new::<A>(), pool.layout)?;
        validate_layout(Layout::new::<B>(), pool.layout)?;
        Ok(Self {
            cell: pool.cells.checkout()?,
            value: PhantomData,
        })
    }

    /// Select the first prevalidated payload type without another physical checkout.
    pub(crate) fn first(self) -> FrameReservation<'a, A> {
        FrameReservation {
            cell: self.cell,
            value: PhantomData,
        }
    }

    /// Select the second prevalidated payload type without another physical checkout.
    pub(crate) fn second(self) -> FrameReservation<'a, B> {
        FrameReservation {
            cell: self.cell,
            value: PhantomData,
        }
    }
}
impl<'a, T: Send> FrameReservation<'a, T> {
    /// Initialize at the final address. Safe access afterwards is pinned only.
    #[must_use]
    pub fn initialize(self, value: T) -> PinnedValue<'a, T> {
        PinnedValue {
            frame: self.place(value),
            value: PhantomData,
        }
    }
    /// Initialize the exact reserved payload once and install its matching destructor before publication.
    fn write(&mut self, value: T) {
        let pointer = self.cell.storage.pointer;
        // SAFETY: reserve checked T size/alignment against this private cell;
        // no other lease/view can access it. T is moved once before any pin exists.
        unsafe { pointer.cast::<T>().as_ptr().write(value) };
        self.cell.destroy = if std::mem::needs_drop::<T>() {
            destroy::<T>
        } else {
            empty
        };
        self.cell.footer = empty;
        *self.cell.footer_live.get_mut() = false;
        *self.cell.initialized.get_mut() = true;
    }
    /// Erase the static type marker on an empty reservation for non-recursive reuse.
    pub(crate) fn into_recycled(self) -> RecycledFrame<'a> {
        RecycledFrame { cell: self.cell }
    }
    /// Initialize the concrete payload at its final address and transfer ownership to an erased frame.
    fn place(mut self, value: T) -> ErasedFrame<'a> {
        self.write(value);
        ErasedFrame { cell: self.cell }
    }
}
impl<T: Send + Sync + 'static> FrameReservation<'static, T> {
    /// Store an immutable value at this reserved address. The last counted
    /// owner destroys the value before the frame is returned.
    #[must_use]
    pub fn initialize_shared(self, value: T) -> SharedFrameValue<T> {
        SharedFrameValue {
            owner: self.share(value),
            value: PhantomData,
        }
    }

    /// Initialize the reserved immutable payload and transfer its lease to counted runtime ownership.
    pub(crate) fn share(mut self, value: T) -> SharedRuntimeFrame {
        self.write(value);
        SharedRuntimeFrame {
            cell: ManuallyDrop::new(self.cell.share_owner()),
        }
    }
}

/// An immutable typed value in a caller-reserved frame. Sharing never clones
/// the value and returns a capacity error if the owner count is exhausted.
pub struct SharedFrameValue<T: Send + Sync + 'static> {
    /// Retained ownership capability keeping control and backing live.
    owner: SharedRuntimeFrame,
    /// Payload ownership marker, initialized native value, or test value retained by this record.
    value: PhantomData<fn(T) -> T>,
}

/// Non-owning generation-aware link to an immutable region-frame payload.
pub struct WeakFrameValue<T: Send + Sync + 'static> {
    /// Retained physical slot lease or generation-aware cell owner.
    cell: WeakSlotOwner<'static, Cell<'static>>,
    /// Payload ownership marker, initialized native value, or test value retained by this record.
    value: PhantomData<fn(T) -> T>,
}

impl<T: Send + Sync + 'static> WeakFrameValue<T> {
    /// Retain another counted owner, returning `OwnerLimit` before publishing an alias if the reference count is exhausted.
    ///
    /// # Errors
    /// Returns `MemoryError::OwnerLimit` if the pool reference count cannot grow.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            cell: self.cell.try_clone()?,
            value: PhantomData,
        })
    }

    /// Retain a strong owner only if the exact slot generation is still live and shared.
    #[must_use]
    pub fn upgrade(&self) -> Option<SharedFrameValue<T>> {
        self.cell.upgrade().map(|cell| SharedFrameValue {
            owner: SharedRuntimeFrame {
                cell: ManuallyDrop::new(cell),
            },
            value: PhantomData,
        })
    }

    /// Compare backing identity, slot index, and generation with the supplied shared owner.
    #[must_use]
    pub fn matches_owner(&self, other: &SharedFrameValue<T>) -> bool {
        self.cell.matches_shared(&other.owner.cell)
    }

    /// Compare backing identity without relying on possibly identical zero-sized payload addresses.
    #[must_use]
    pub fn same_owner(&self, other: &Self) -> bool {
        self.cell.same_slot(&other.cell)
    }

    /// Check whether the weak owner still refers to the live published slot generation.
    #[must_use]
    pub fn is_live(&self) -> bool {
        self.cell.is_live()
    }
}

impl<T: Send + Sync + 'static> SharedFrameValue<T> {
    /// Create a generation-aware weak owner without extending the payload’s strong lifetime.
    ///
    /// # Errors
    /// Returns `MemoryError::OwnerLimit` if the pool reference count cannot retain a weak handle.
    pub fn downgrade(&self) -> Result<WeakFrameValue<T>, MemoryError> {
        Ok(WeakFrameValue {
            cell: self.owner.cell.downgrade()?,
            value: PhantomData,
        })
    }

    /// Check whether this is the sole strong owner under the pool’s metadata gate.
    pub(crate) fn is_unique(&self) -> bool {
        self.owner.cell.is_unique()
    }

    ///
    /// # Errors
    /// Returns `MemoryError::OwnerLimit` if the existing owner cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            owner: self.owner.try_clone()?,
            value: PhantomData,
        })
    }

    /// Compare the retained frame and generation, even when two zero-sized
    /// values have the same payload address.
    #[must_use]
    pub fn same_owner(&self, other: &Self) -> bool {
        self.owner.cell.same_slot(&other.owner.cell)
    }

    #[must_use]
    /// Borrow the immutable payload while retaining its actual frame owner.
    pub fn value(&self) -> &T {
        // SAFETY: the only constructor pairs this owner with an immutable T.
        // A counted owner keeps that frame live throughout the borrow.
        unsafe { self.owner.pointer().cast::<T>().as_ref() }
    }
}

/// Checked type-erased ownership of one immutable regional frame payload.
/// Type identity is fixed at initialization; aliases retain the same generation.
pub struct ErasedSharedFrame {
    /// Retained ownership capability keeping control and backing live.
    owner: SharedRuntimeFrame,
    /// Exact initialized `TypeId` retained for checked frame downcasting.
    payload_type: std::any::TypeId,
}
impl<T: Send + Sync + 'static> SharedFrameValue<T> {
    /// Erase the payload type without allocating or changing its physical owner.
    #[must_use]
    pub fn into_erased(self) -> ErasedSharedFrame {
        ErasedSharedFrame {
            owner: self.owner,
            payload_type: std::any::TypeId::of::<T>(),
        }
    }
}
impl ErasedSharedFrame {
    /// Recover typed shared ownership only when the retained type identifier exactly matches.
    pub(crate) fn into_typed<T: Send + Sync + 'static>(self) -> Option<SharedFrameValue<T>> {
        if self.payload_type != std::any::TypeId::of::<T>() {
            return None;
        }
        Some(SharedFrameValue {
            owner: self.owner,
            value: PhantomData,
        })
    }

    /// Borrow a payload whose exact initialized type is guaranteed by a private
    /// typed dispatch table retained with this owner.
    ///
    /// # Safety
    /// T must be the exact payload type used to initialize this frame.
    pub(crate) unsafe fn typed_ref_unchecked<T>(&self) -> &T {
        // SAFETY: caller proves the initialized type; this owner retains the
        // same live payload generation throughout the returned borrow.
        unsafe { self.owner.pointer().cast::<T>().as_ref() }
    }
    /// Retain the same payload with checked regional owner-count admission.
    ///
    /// # Errors
    /// Returns `MemoryError::OwnerLimit` if the existing owner cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            owner: self.owner.try_clone()?,
            payload_type: self.payload_type,
        })
    }
    /// Borrow only the exact initialized payload type while this owner is live.
    #[must_use]
    pub fn downcast_ref<T: Send + Sync + 'static>(&self) -> Option<&T> {
        if self.payload_type != std::any::TypeId::of::<T>() {
            return None;
        }
        // SAFETY: into_erased stamps the exact immutable initialized T; fields
        // are private and this counted owner retains that frame for the borrow.
        Some(unsafe { self.owner.pointer().cast::<T>().as_ref() })
    }
}

impl FramePool<'static> {
    /// Check whether a retained shared frame or slot belongs to this physical pool.
    pub(crate) fn owns_shared(&self, frame: &SharedRuntimeFrame) -> bool {
        self.cells.owns_shared_owner(&frame.cell)
    }
}

/// Immutable typed frame ownership. Last release enters the SAME intrusive
/// payload destruction lane and retains the unique cell until destruction ends.
/// Used by pre-provisioned graph environment/resource records, not ordinary Clone.
pub struct SharedRuntimeFrame {
    /// Retained physical slot lease or generation-aware cell owner.
    cell: ManuallyDrop<SharedSlotOwner<'static, Cell<'static>>>,
}
// Only typed share constructors create this owner, for Send + Sync payloads.
// The metadata owner exposes no Cell reference; projection requires the caller
// to prove its exact payload type. Cell metadata changes only after last-owner
// transfer or through the common queued drain.
impl SharedRuntimeFrame {
    /// Retain another counted owner, returning `OwnerLimit` before publishing an alias if the reference count is exhausted.
    pub(crate) fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            cell: ManuallyDrop::new(self.cell.try_clone()?),
        })
    }
    /// Return the payload address while this capability retains its initialized backing.
    pub(crate) fn pointer(&self) -> NonNull<u8> {
        // SAFETY: this owner retains the cell; its storage handle is immutable
        // for the entire slot lifetime, even while payload metadata changes.
        unsafe { (*self.cell.value_pointer()).storage.pointer }
    }
}
impl Drop for SharedRuntimeFrame {
    /// Release this capability’s ownership, completing its guarded retirement before backing can be reused.
    fn drop(&mut self) {
        // SAFETY: move this view once; no field access follows this transfer.
        let cell = unsafe { ManuallyDrop::take(&mut self.cell) };
        if let Some(cell) = cell.into_last() {
            drop(RuntimeFrame {
                cell: ManuallyDrop::new(cell),
            });
        }
    }
}

impl<T: Send + 'static> FrameReservation<'static, T> {
    /// Initialize the reserved payload and transfer its physical lease to runtime type-erased ownership.
    pub(crate) fn erase(mut self, value: T) -> RuntimeFrame {
        self.write(value);
        RuntimeFrame {
            cell: ManuallyDrop::new(self.cell),
        }
    }
}

/// An opaque unit future stored in one caller-prepared frame.
///
/// The frame owns the actual future until this owner is destroyed, including
/// after Ready. Its fixed inline layout does not bound allocations reachable
/// through the future's captures.
pub struct PreparedUnitFuture {
    /// Owned erased frame retaining the actual initialized payload.
    frame: RuntimeFrame,
    /// Type-specific function polling the exact future stored in its retained frame.
    poll: fn(&mut RuntimeFrame, &mut Context<'_>) -> Poll<()>,
    /// Whether the erased future has already reached its terminal poll state.
    complete: bool,
}
// Moving the owner only moves a frame handle; the stored future stays in place.
impl Unpin for PreparedUnitFuture {}
impl PreparedUnitFuture {
    /// Initialize an already reserved, exact-typed frame with its future.
    #[must_use]
    pub fn initialize<F: Future<Output = ()> + Send + 'static>(
        reservation: FrameReservation<'static, F>,
        future: F,
    ) -> Self {
        /// Poll the exact initialized future type at its pinned frame address under the selected worker context.
        fn poll_exact<F: Future<Output = ()> + Send + 'static>(
            frame: &mut RuntimeFrame,
            cx: &mut Context<'_>,
        ) -> Poll<()> {
            // SAFETY: initialize pairs this function with precisely F in the
            // unique frame. The frame's stable address is retained through poll
            // and destruction; this exclusive borrow prevents another projection.
            unsafe { Pin::new_unchecked(&mut *frame.pointer().cast::<F>().as_ptr()) }.poll(cx)
        }
        Self {
            frame: reservation.erase(future),
            poll: poll_exact::<F>,
            complete: false,
        }
    }
    /// Reserve an actual matching frame, returning the original future unchanged
    /// if admission is refused. No future is polled before successful admission.
    ///
    /// # Errors
    /// Returns the actual frame refusal with the original unpolled future.
    pub fn try_admit<F: Future<Output = ()> + Send + 'static>(
        pool: &FramePool<'static>,
        future: F,
    ) -> Result<Self, (MemoryError, F)> {
        match pool.reserve::<F>() {
            Ok(reservation) => Ok(Self::initialize(reservation, future)),
            Err(error) => Err((error, future)),
        }
    }
}
impl Future for PreparedUnitFuture {
    /// Terminal result produced by this future.
    type Output = ();
    /// Advance the admitted future or notification and preserve its retained backing until completion or withdrawal.
    fn poll(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<()> {
        let this = self.get_mut();
        if this.complete {
            return Poll::Ready(());
        }
        let result = (this.poll)(&mut this.frame, cx);
        if result.is_ready() {
            this.complete = true;
        }
        result
    }
}

// The context guard belongs to the exact in-place payload destructor, including
// when FlatDrop defers this payload beyond its outer owner's destruction.
/// Future paired with its worker context for scoped polling and ordered retirement.
struct ScopedUnitFuture<F, C: crate::prepared_provider::ProviderWorkerContext> {
    /// Actual future retained at a stable address for scoped polling.
    future: ManuallyDrop<F>,
    /// Worker context retained for scoped polling and destruction.
    context: ManuallyDrop<C>,
}
impl<F, C: crate::prepared_provider::ProviderWorkerContext> Drop for ScopedUnitFuture<F, C> {
    /// Release this capability’s ownership, completing its guarded retirement before backing can be reused.
    fn drop(&mut self) {
        let mut failures = crate::defect::CleanupUnwinds::new();
        let mut entered = None;
        let context = &*self.context;
        failures.capture(|| entered = Some(context.enter()));
        failures.capture(|| {
            // SAFETY: this is the one initialized future. Retire it once in
            // place, without moving it from its stable frame, even if entry failed.
            unsafe {
                ManuallyDrop::drop(&mut self.future);
            }
        });
        failures.capture(|| drop(entered));
        failures.capture(|| {
            // SAFETY: the entry guard has retired and its context borrow ended.
            // This is the one initialized context, retired exactly once here;
            // ManuallyDrop prevents automatic second teardown after an unwind.
            unsafe {
                ManuallyDrop::drop(&mut self.context);
            }
        });
        failures.finish();
    }
}
/// Exact pre-admission for a pinned unit future, worker context, and retained
/// footer. The footer outlives the future and all prepared destruction descendants.
pub struct PreparedScopedUnitFutureReservation<F, C, G>
where
    F: Future<Output = ()> + Send + 'static,
    C: crate::prepared_provider::ProviderWorkerContext,
    G: Send + 'static,
{
    /// Owned erased frame retaining the actual initialized payload.
    frame: FrameReservation<'static, RetainedFrameValue<ScopedUnitFuture<F, C>, G>>,
}
impl<F, C, G> PreparedScopedUnitFutureReservation<F, C, G>
where
    F: Future<Output = ()> + Send + 'static,
    C: crate::prepared_provider::ProviderWorkerContext,
    G: Send + 'static,
{
    /// Exact payload/footer frame layout; captured pointees remain separate.
    #[must_use]
    /// Return the size and alignment required by this frame storage shape.
    pub const fn layout() -> Layout {
        Layout::new::<RetainedFrameValue<ScopedUnitFuture<F, C>, G>>()
    }
    /// Reserve the actual frame before constructing or publishing the future.
    ///
    /// # Errors
    /// Returns the actual typed frame layout or checkout refusal before initializing the future.
    pub fn reserve(pool: &FramePool<'static>) -> Result<Self, MemoryError> {
        Ok(Self {
            frame: pool.reserve()?,
        })
    }
    /// Initialize the reserved frame without moving the future after placement.
    #[must_use]
    pub fn initialize(self, future: F, context: C, footer: G) -> PreparedUnitFuture {
        /// Poll the exact initialized future type at its pinned frame address under the selected worker context.
        fn poll_exact<F, C, G>(frame: &mut RuntimeFrame, cx: &mut Context<'_>) -> Poll<()>
        where
            F: Future<Output = ()> + Send + 'static,
            C: crate::prepared_provider::ProviderWorkerContext,
            G: Send + 'static,
        {
            // SAFETY: this private function is paired only with this exact
            // retained type; the unique frame keeps the payload pinned in place.
            let value = unsafe {
                RetainedFrameValue::<ScopedUnitFuture<F, C>, G>::value_pointer(
                    frame.pointer().cast(),
                )
            };
            // SAFETY: exclusive frame access owns this exact live payload.
            let value = unsafe { &mut *value.as_ptr() };
            let entered = value.context.enter();
            let outcome = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                // SAFETY: F is never moved from its stable initialized frame before
                // in-place destruction, and this poll has the unique projection.
                unsafe { Pin::new_unchecked(&mut *value.future) }.poll(cx)
            }));
            match outcome {
                Ok(outcome) => {
                    drop(entered);
                    outcome
                }
                Err(primary) => {
                    if let Err(secondary) =
                        std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| drop(entered)))
                    {
                        crate::defect::retire_panic_payload(secondary);
                    }
                    std::panic::resume_unwind(primary);
                }
            }
        }
        let frame = self.frame.retain_parts(
            ScopedUnitFuture {
                future: ManuallyDrop::new(future),
                context: ManuallyDrop::new(context),
            },
            footer,
        );
        PreparedUnitFuture {
            frame,
            poll: poll_exact::<F, C, G>,
            complete: false,
        }
    }
}

/// Two-phase payload: footer remains initialized through all prepared payload
/// descendants. It is private, never projected as a pinned aggregate.
pub struct RetainedFrameValue<T, G> {
    /// Payload ownership marker, initialized native value, or test value retained by this record.
    value: ManuallyDrop<T>,
    /// Retained settlement value or exact destructor for the frame’s final retirement phase.
    footer: ManuallyDrop<G>,
}
impl<T, G> RetainedFrameValue<T, G> {
    /// Project the footer address without exposing or moving the pinned retained aggregate.
    ///
    /// # Safety
    /// The pointer must identify a live `RetainedFrameValue` of these exact types whose owning frame remains retained.
    pub(crate) unsafe fn footer_pointer(pointer: NonNull<Self>) -> NonNull<G> {
        // SAFETY: caller proves exact live retained record and keeps its owner.
        // This does not expose the aggregate or project a pinned payload.
        unsafe {
            NonNull::new_unchecked(std::ptr::addr_of_mut!((*pointer.as_ptr()).footer).cast::<G>())
        }
    }
    /// Project the initialized payload address retained by this owner.
    ///
    /// # Safety
    /// The caller must retain the exact initialized payload or slot type and its live backing for every use of the returned pointer.
    pub(crate) unsafe fn value_pointer(pointer: NonNull<Self>) -> NonNull<T> {
        // SAFETY: caller proves exact live RetainedFrameValue and retains it.
        unsafe {
            NonNull::new_unchecked(std::ptr::addr_of_mut!((*pointer.as_ptr()).value).cast::<T>())
        }
    }
}
/// Destroy only the retained payload, leaving its footer live for the later destruction phase.
///
/// # Safety
/// The pointer must identify the exact initialized retained record, and only its payload destruction phase may run now.
unsafe fn retained_value<T, G>(pointer: NonNull<u8>) {
    // SAFETY: paired exact reservation; only payload is retired in this phase.
    unsafe {
        ManuallyDrop::drop(&mut (*pointer.cast::<RetainedFrameValue<T, G>>().as_ptr()).value);
    };
}
/// Destroy only the retained footer after all payload descendants have retired.
///
/// # Safety
/// The pointer must identify the exact retained record with a live footer after all payload descendants have retired.
unsafe fn retained_footer<T, G>(pointer: NonNull<u8>) {
    // SAFETY: same reservation, footer live until all payload descendants finish.
    unsafe {
        ManuallyDrop::drop(&mut (*pointer.cast::<RetainedFrameValue<T, G>>().as_ptr()).footer);
    };
}
impl<T: Send + 'static, G: Send + 'static> FrameReservation<'static, RetainedFrameValue<T, G>> {
    /// Initialize the retained payload and footer with separate destruction callbacks.
    fn write_parts(&mut self, value: T, footer: G) {
        self.write(RetainedFrameValue {
            value: ManuallyDrop::new(value),
            footer: ManuallyDrop::new(footer),
        });
        self.cell.destroy = retained_value::<T, G>;
        self.cell.footer = retained_footer::<T, G>;
        *self.cell.footer_live.get_mut() = true;
    }
    /// Initialize payload and footer and publish immutable counted frame ownership.
    pub(crate) fn share_parts(mut self, value: T, footer: G) -> SharedRuntimeFrame
    where
        T: Sync,
        G: Sync,
    {
        self.write_parts(value, footer);
        SharedRuntimeFrame {
            cell: ManuallyDrop::new(self.cell.share_owner()),
        }
    }
    /// Initialize payload and footer, mark backing retained, and transfer to runtime frame ownership.
    pub(crate) fn retain_parts(mut self, value: T, footer: G) -> RuntimeFrame {
        self.write_parts(value, footer);
        self.cell.mark_retained();
        RuntimeFrame {
            cell: ManuallyDrop::new(self.cell),
        }
    }
}

/// Static runtime erasure additionally participates in iterative destruction.
/// The reserved record retains its own physical lease until the drain releases it.
pub struct RuntimeFrame {
    /// Retained physical slot lease or generation-aware cell owner.
    cell: ManuallyDrop<SlotLease<'static, Cell<'static>>>,
}
impl RuntimeFrame {
    /// Return the payload address while this capability retains its initialized backing.
    pub(crate) fn pointer(&self) -> NonNull<u8> {
        self.cell.storage.pointer
    }
    /// Replace a moved-out, never-pinned callback payload with its settlement
    /// owner. Caller proves empty state and size/alignment against the original
    /// typed reservation; no other projection or pin may exist.
    pub(crate) unsafe fn replace_unpinned<T: Send + 'static>(&mut self, value: T) {
        // SAFETY: caller's typed enclosing-payload proof provides capacity and
        // alignment. The original payload was moved out once, never pinned.
        unsafe { self.pointer().cast::<T>().as_ptr().write(value) };
        self.cell.destroy = if std::mem::needs_drop::<T>() {
            destroy::<T>
        } else {
            empty
        };
        *self.cell.initialized.get_mut() = true;
    }
    /// Move out the exact never-pinned callback payload and clear its initialized flag before returning it.
    ///
    /// # Safety
    /// The frame must contain the exact initialized T; no pin or competing projection may exist, and extraction must occur only once.
    pub(crate) unsafe fn take<T>(&mut self) -> T {
        *self.cell.initialized.get_mut() = false;
        // SAFETY: caller proves exact T and that the callback was never pinned.
        unsafe { self.pointer().cast::<T>().as_ptr().read() }
    }
    /// Reclaim an already-emptied, never-pinned frame as a typed reservation without returning it to the pool.
    ///
    /// # Safety
    /// The frame must have no initialized payload or live footer, must never have been pinned,
    /// and its backing pool's layout must already have been validated for `T`.
    pub(crate) unsafe fn into_empty_reservation<T: Send + 'static>(
        self,
    ) -> FrameReservation<'static, T> {
        debug_assert!(!unsafe { *self.cell.initialized.get() });
        debug_assert!(!unsafe { *self.cell.footer_live.get() });
        let mut this = ManuallyDrop::new(self);
        // SAFETY: ManuallyDrop suppresses RuntimeFrame::drop so cell is moved out exactly once.
        let cell = unsafe { ManuallyDrop::take(&mut this.cell) };
        FrameReservation {
            cell,
            value: PhantomData,
        }
    }
}
impl Drop for RuntimeFrame {
    /// Release this capability’s ownership, completing its guarded retirement before backing can be reused.
    fn drop(&mut self) {
        // SAFETY: the context derives from shared Cell access, not a temporary
        // exclusive reborrow invalidated by subsequent whole-Cell shared access.
        // Only UnsafeCell metadata is mutated while that context is retained.
        // Moving the SlotLease handle into queued storage does not move its Cell:
        // the private pool owns the Cell at a fixed address and the moved lease
        // retains it until unlink/release. Payload drops outside registry locks,
        // before that physical lease returns to the pool.
        unsafe {
            let owner = ManuallyDrop::take(&mut self.cell);
            let cell = &*owner;
            let footer_live = *cell.footer_live.get();
            if !footer_live {
                let initialized = *cell.initialized.get();
                if !initialized
                    || std::ptr::fn_addr_eq(cell.destroy, empty as unsafe fn(NonNull<u8>))
                {
                    if initialized {
                        *cell.initialized.get() = false;
                    }
                    drop(owner);
                    return;
                }
            }
            owner.mark_retained();
            let cell = &*owner;
            let context = std::ptr::from_ref(cell).cast_mut().cast::<()>();
            let node = NonNull::new_unchecked(cell.node.get());
            let queued = cell.queued.get();
            (*node.as_ptr()).set_context(context);
            (*queued).write(owner);
            enqueue_prepared(node);
        }
    }
}

/// Unique private frame ownership for erased runtime adapters. No `DerefMut` or
/// public raw pointer escape can move a pinned future. Drop clears payload in
/// place BEFORE the `SlotLease` field returns the cell to its pool.
pub struct ErasedFrame<'a> {
    /// Retained physical slot lease or generation-aware cell owner.
    cell: SlotLease<'a, Cell<'a>>,
}
impl ErasedFrame<'_> {
    /// Return the payload address while this capability retains its initialized backing.
    pub(crate) fn pointer(&self) -> NonNull<u8> {
        self.cell.storage.pointer
    }
    /// Used only for never-pinned one-shot callbacks, not future frames.
    pub(crate) unsafe fn take<T>(&mut self) -> T {
        *self.cell.initialized.get_mut() = false;
        // SAFETY: caller proves exact concrete T and that it was never pinned.
        unsafe { self.pointer().cast::<T>().as_ptr().read() }
    }
}
impl Drop for ErasedFrame<'_> {
    /// Release this capability’s ownership, completing its guarded retirement before backing can be reused.
    fn drop(&mut self) {
        let mut failures = crate::defect::CleanupUnwinds::new();
        failures.capture(|| self.cell.clear());
        failures.finish();
    }
}

/// An initialized pinned value retaining backing through completion/destruction.
///
/// Moving this small handle never moves its payload. No mutable unpinned access
/// is exposed; extraction is available only for Unpin values.
pub struct PinnedValue<'a, T: Send> {
    /// Owned erased frame retaining the actual initialized payload.
    frame: ErasedFrame<'a>,
    /// Payload ownership marker, initialized native value, or test value retained by this record.
    value: PhantomData<T>,
}
// Moving the handle cannot move the independently allocated payload.
impl<T: Send> Unpin for PinnedValue<'_, T> {}
// SAFETY: T is accessed through pin projections; immutable sharing requires Sync.
unsafe impl<T: Send + Sync> Sync for PinnedValue<'_, T> {}
impl<'a, T: Send> PinnedValue<'a, T> {
    /// Erase the initialized payload’s static type while retaining the same physical frame.
    pub(crate) fn into_erased(self) -> ErasedFrame<'a> {
        self.frame
    }
    #[must_use]
    /// Project an immutable pinned borrow of the stable-address payload.
    pub fn as_pin_ref(&self) -> Pin<&T> {
        // SAFETY: frame is initialized as T and cannot be moved until it is dropped
        // in place (or extracted under T: Unpin). This borrow retains the owner.
        unsafe { Pin::new_unchecked(self.frame.pointer().cast::<T>().as_ref()) }
    }
    #[must_use]
    /// Project an exclusive pinned borrow without moving the payload.
    pub fn as_pin_mut(&mut self) -> Pin<&mut T> {
        // SAFETY: same stable initialized address, with unique owner access.
        unsafe { Pin::new_unchecked(self.frame.pointer().cast::<T>().as_mut()) }
    }
    #[must_use]
    /// Move an `Unpin` payload out and return its emptied frame backing.
    pub fn into_inner(mut self) -> T
    where
        T: Unpin,
    {
        // SAFETY: this is the initialized T and Unpin permits moving it. Clearing
        // state prevents double destruction when the empty frame owner drops.
        unsafe { self.frame.take::<T>() }
    }
}
impl<F: Future + Send> Future for PinnedValue<'_, F> {
    /// Terminal result produced by this future.
    type Output = F::Output;
    /// Advance the admitted future or notification and preserve its retained backing until completion or withdrawal.
    fn poll(self: Pin<&mut Self>, context: &mut Context<'_>) -> Poll<Self::Output> {
        self.get_mut().as_pin_mut().poll(context)
    }
}

/// Update retained accounting on the exact frame Cell backing installed for this pool.
///
/// # Safety
/// The pointer must identify the exact initialized payload type for which this tracking shim was installed; its owning lease must remain live.
unsafe fn track_cell(pointer: NonNull<u8>, retained: bool) {
    // SAFETY: installed only for Cell pools; live slot and its allocation are
    // retained by the pool lock. No payload code or destruction occurs here.
    unsafe {
        pointer
            .cast::<Cell<'_>>()
            .as_ref()
            .storage
            .set_retained(retained);
    };
}

impl<'a> PreparedMemory<'a> {
    ///
    /// # Errors
    /// Returns the actual layout, arithmetic, region-selection, allocation, or ownership refusal while preparing the selected backing.
    pub fn frames(
        &self,
        region: RegionId,
        count: usize,
        layout: Layout,
    ) -> Result<FramePool<'a>, MemoryError> {
        self.frames_with_return_listeners(region, count, layout, 0)
    }
    /// Prepare fixed frame cells with a caller-selected number of return listeners.
    ///
    /// # Errors
    /// Returns the actual layout, arithmetic, region-selection, allocation, or ownership refusal while preparing the selected backing.
    pub fn frames_with_return_listeners(
        &self,
        region: RegionId,
        count: usize,
        layout: Layout,
        listeners: usize,
    ) -> Result<FramePool<'a>, MemoryError> {
        let cells = SlotPool::prepare_tracked_with_listeners(
            self,
            region,
            count,
            listeners,
            |_| {
                Ok(Cell {
                    storage: self.allocate(region, layout)?,
                    initialized: UnsafeCell::new(false),
                    destroy: empty,
                    footer_live: UnsafeCell::new(false),
                    footer: empty,
                    node: UnsafeCell::new(DestructionNode::new(
                        destroy_node,
                        footer_node,
                        release_node,
                    )),
                    queued: UnsafeCell::new(MaybeUninit::uninit()),
                })
            },
            track_cell,
        )?;
        Ok(FramePool { cells, layout })
    }
}

/// Pre-admitted payload and footer storage. The footer retires only after the
/// payload and its prepared destruction descendants have retired.
pub struct RetainedValueReservation<T: Send + 'static, G: Send + 'static> {
    /// Owned erased frame retaining the actual initialized payload.
    frame: FrameReservation<'static, RetainedFrameValue<T, G>>,
}
impl<T: Send + 'static, G: Send + 'static> RetainedValueReservation<T, G> {
    #[must_use]
    /// Return the size and alignment required by this frame storage shape.
    pub const fn layout() -> Layout {
        Layout::new::<RetainedFrameValue<T, G>>()
    }
    ///
    /// # Errors
    /// Returns the actual typed frame layout or checkout refusal before publishing the retained value.
    pub fn reserve(frames: &FramePool<'static>) -> Result<Self, MemoryError> {
        Ok(Self {
            frame: frames.reserve()?,
        })
    }
    /// Install both owners without further allocation or admission.
    #[must_use]
    pub fn publish(self, value: T, footer: G) -> RetainedValue<T, G> {
        let frame = self.frame.retain_parts(value, footer);
        // SAFETY: this exact typed frame was initialized immediately above.
        let value = unsafe { RetainedFrameValue::<T, G>::value_pointer(frame.pointer().cast()) };
        RetainedValue {
            value,
            _frame: frame,
            marker: PhantomData,
        }
    }
}
/// Borrow-only payload owner with a destruction-ordered retained footer.
pub struct RetainedValue<T: Send + 'static, G: Send + 'static> {
    /// Payload ownership marker, initialized native value, or test value retained by this record.
    value: NonNull<T>,
    /// Lease retaining physical backing until this owner’s retirement completes.
    _frame: RuntimeFrame,
    /// Lifetime and type-ownership marker for the retained raw pointer.
    marker: PhantomData<(T, G)>,
}
// SAFETY: the frame and payload have unique owned lifetime; both T and G are Send.
unsafe impl<T: Send + 'static, G: Send + 'static> Send for RetainedValue<T, G> {}
// SAFETY: shared access exposes only &T; final frame destruction is exclusive.
unsafe impl<T: Send + Sync + 'static, G: Send + Sync + 'static> Sync for RetainedValue<T, G> {}
impl<T: Send + 'static, G: Send + 'static> std::ops::Deref for RetainedValue<T, G> {
    /// Initialized payload borrowed through the retained ownership capability.
    type Target = T;
    /// Borrow the initialized payload while its retained ownership capability remains live.
    fn deref(&self) -> &T {
        // SAFETY: frame retains the exact initialized payload throughout self.
        unsafe { self.value.as_ref() }
    }
}

#[cfg(test)]
/// Tests of checked frame erasure and exact payload retirement.
mod erased_tests;

#[cfg(test)]
/// Tests verifying worker entry and future/context retirement preserve primary failures.
mod scoped_future_retirement_tests {
    use super::*;
    use std::sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    };

    /// Borrow the indexed initialized slot record while holding the metadata gate.
    fn record(order: &AtomicUsize, stage: usize) {
        let _ = order.try_update(Ordering::Relaxed, Ordering::Relaxed, |previous| {
            Some(previous * 10 + stage)
        });
    }
    #[derive(Clone)]
    /// Test worker context deliberately panicking during entry or retirement.
    struct PanicWorker(
        #[doc = "Shared test observations retained through payload retirement."] Arc<AtomicUsize>,
    );
    impl crate::prepared_provider::ProviderWorkerContext for PanicWorker {
        /// Context-entry guard retained for the duration of one prepared operation.
        type Guard<'a> = ();
        /// Enter the test worker scope and return its restoration guard.
        fn enter(&self) {
            record(&self.0, 1);
            std::panic::resume_unwind(Box::new("worker entry panic"));
        }
        fn try_clone(&self) -> Result<Self, MemoryError> {
            Ok(self.clone())
        }
    }
    impl Drop for PanicWorker {
        /// Release this capability’s ownership, completing its guarded retirement before backing can be reused.
        fn drop(&mut self) {
            record(&self.0, 3);
            std::panic::resume_unwind(Box::new("worker context destructor panic"));
        }
    }
    /// Test future whose retirement panics to exercise cleanup ordering.
    struct PanicFuture(
        #[doc = "Shared test observations retained through payload retirement."] Arc<AtomicUsize>,
    );
    impl Future for PanicFuture {
        /// Terminal result produced by this future.
        type Output = ();
        /// Advance the admitted future or notification and preserve its retained backing until completion or withdrawal.
        fn poll(self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<()> {
            Poll::Ready(())
        }
    }
    impl Drop for PanicFuture {
        /// Release this capability’s ownership, completing its guarded retirement before backing can be reused.
        fn drop(&mut self) {
            record(&self.0, 2);
            std::panic::resume_unwind(Box::new("future destructor panic"));
        }
    }

    #[test]
    /// Verify that scoped future retirement keeps entry panic and attempts future then context.
    fn scoped_future_retirement_keeps_entry_panic_and_attempts_future_then_context() {
        let order = Arc::new(AtomicUsize::new(0));
        let future = ScopedUnitFuture {
            future: ManuallyDrop::new(PanicFuture(Arc::clone(&order))),
            context: ManuallyDrop::new(PanicWorker(Arc::clone(&order))),
        };
        let outcome = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| drop(future)));
        assert_eq!(
            outcome
                .err()
                .and_then(|payload| payload.downcast::<&str>().ok())
                .as_deref(),
            Some(&"worker entry panic")
        );
        assert_eq!(order.load(Ordering::Relaxed), 123);
    }

    #[test]
    /// Verify that prepared scoped future poll preserves primary when enter guard drop panics.
    fn prepared_scoped_future_poll_preserves_primary_when_enter_guard_drop_panics()
    -> Result<(), MemoryError> {
        use crate::memory::{Bytes, MemoryPlan, Partition};

        #[derive(Clone)]
        /// Test worker context entering a recorded scope for prepared-future polling.
        struct Worker(
            #[doc = "Shared test observations retained through payload retirement."]
            Arc<AtomicUsize>,
        );
        /// Scoped metadata lock or test context guard released on scope exit.
        struct Guard(
            #[doc = "Shared test observations retained through payload retirement."]
            Arc<AtomicUsize>,
        );
        impl Drop for Guard {
            /// Release this capability’s ownership, completing its guarded retirement before backing can be reused.
            fn drop(&mut self) {
                if self.0.fetch_add(1, Ordering::Relaxed) == 0 {
                    std::panic::resume_unwind(Box::new("poll guard destructor panic"));
                }
            }
        }
        impl crate::prepared_provider::ProviderWorkerContext for Worker {
            /// Context-entry guard retained for the duration of one prepared operation.
            type Guard<'a> = Guard;
            /// Enter the test worker scope and return its restoration guard.
            fn enter(&self) -> Guard {
                Guard(Arc::clone(&self.0))
            }
            fn try_clone(&self) -> Result<Self, MemoryError> {
                Ok(self.clone())
            }
        }
        /// Test future deliberately panicking from poll to preserve that primary failure during cleanup.
        struct PollPanic;
        impl Future for PollPanic {
            /// Terminal result produced by this future.
            type Output = ();
            /// Advance the admitted future or notification and preserve its retained backing until completion or withdrawal.
            fn poll(self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<()> {
                std::panic::resume_unwind(Box::new("future poll primary panic"));
            }
        }

        let region = RegionId(0);
        let bytes = Bytes::new(64 * 1024);
        let partitions = [Partition {
            id: region,
            capacity: bytes,
        }];
        let memory = MemoryPlan::new(bytes, &partitions)?
            .metadata(region)?
            .prepare()?;
        let frames = memory.frames(
            region,
            1,
            PreparedScopedUnitFutureReservation::<PollPanic, Worker, ()>::layout(),
        )?;
        let drops = Arc::new(AtomicUsize::new(0));
        let mut future = PreparedScopedUnitFutureReservation::reserve(&frames)?.initialize(
            PollPanic,
            Worker(Arc::clone(&drops)),
            (),
        );
        let mut context = Context::from_waker(std::task::Waker::noop());
        let outcome = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            Pin::new(&mut future).poll(&mut context)
        }));
        assert_eq!(
            outcome
                .err()
                .and_then(|payload| payload.downcast::<&str>().ok())
                .as_deref(),
            Some(&"future poll primary panic")
        );
        assert_eq!(drops.load(Ordering::Relaxed), 1);
        drop(future);
        assert_eq!(drops.load(Ordering::Relaxed), 2);
        drop(PreparedScopedUnitFutureReservation::<PollPanic, Worker, ()>::reserve(&frames)?);
        Ok(())
    }
}
