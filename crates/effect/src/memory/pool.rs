//! Typed prepared slots. Control, free-list records, generations and values all
//! occupy a single allocation charged to the selected memory partition.
use super::{Allocation, Bytes, MemoryError, PreparedMemory, RegionId};
use futures_util::task::AtomicWaker;
use std::alloc::Layout;
use std::cell::UnsafeCell;
use std::marker::PhantomData;
use std::mem::{ManuallyDrop, MaybeUninit};
use std::ops::{Deref, DerefMut};
use std::ptr::NonNull;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering, fence};
use std::task::Waker;

/// Sentinel marking the end of the free list.
const NONE: usize = usize::MAX;
// Default generic pools track their slab only, never arbitrary T pointees.
/// Default accounting shim tracking the pool slab without following arbitrary payload pointees.
///
/// # Safety
/// The callback is a no-op and never dereferences its argument.
const unsafe fn slab_only(_: NonNull<u8>, _: bool) {}
// Keep this helper non-generic in T/F: the zero-listener recursive case has
// one concrete monomorphization rather than nesting the caller's factory type.
/// Provision a nonrecursive pool of `AtomicWaker` records for physical slot-return notifications.
fn prepare_return_listeners<'a>(
    memory: &PreparedMemory<'a>,
    region: RegionId,
    count: usize,
) -> Result<SlotPool<'a, AtomicWaker>, MemoryError> {
    SlotPool::prepare(memory, region, count, |_| Ok(AtomicWaker::new()))
}
/// Per-slot free-list link, generation, alias count, and weak-publication state.
struct Record {
    /// Next free-list link or close-sweep cursor advanced before destruction.
    next: usize,
    /// Monotonic slot generation preventing weak aliases from reviving reused payloads.
    generation: usize,
    /// Counted owners retaining the initialized header or slot generation.
    references: usize,
    /// Whether this allocation’s full backing is charged as retained.
    retained: bool,
    /// Weak-access publication state controlling generation-safe shared and exclusive reuse.
    weak: WeakAccess,
}
#[derive(Clone, Copy, PartialEq, Eq)]
/// Slot publication state preventing weak aliases from observing unsafe exclusive reuse.
enum WeakAccess {
    /// No shared or weak access has been published for this checkout.
    Unshared,
    /// Strong shared ownership exists without published weak aliases.
    Shared,
    /// Weak ownership was published, restricting exclusive access until generation retirement.
    Published,
    /// Generation exhaustion permanently prevents this slot from being reused.
    Retired,
}
/// Allocation-free checkout accounting for one physical pool.
///
/// Counter samples are concurrent observations, not a linearizable transaction:
/// attempts and refusals may include in-flight calls while active/high-water
/// share one gate.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct SlotPoolUsage {
    /// Startup slot count, including any subsequently retired generations.
    /// Return the fixed number of prepared cells in this pool.
    pub capacity: usize,
    /// Physically checked-out slots, independent of their strong alias count.
    /// Return the number of physical cells currently checked out.
    pub active: usize,
    /// Maximum concurrent active slots observed by the pool's metadata gate.
    pub high_water_active: usize,
    /// Slots permanently retired rather than reusing an exhausted generation.
    pub retired: usize,
    /// Whether new checkouts have been closed.
    pub closed: bool,
    /// All `checkout/try_checkout` invocations, including pre-gate failures.
    pub attempts: usize,
    /// All failed checkout calls, including `OwnerLimit`, Busy, Closed and `NoSlot`.
    pub refusals: usize,
}
/// Record one checkout attempt or refusal with saturating atomic accounting.
fn count_checkout(counter: &AtomicUsize) {
    // One protocol event per call; saturation never changes admission behavior.
    let _ = counter.try_update(Ordering::Relaxed, Ordering::Relaxed, |value| {
        Some(value.saturating_add(1))
    });
}
/// Mutable allocation or notification state accessed only through its associated metadata gate.
struct State {
    /// Free-list head offset or index, with the sentinel representing no free entry.
    head: usize,
    /// Whether new admission has been closed while existing owners may still settle.
    closed: bool,
    /// Currently live allocation or slot ownership count.
    active: usize,
    /// Maximum simultaneously live backing or physical slots observed.
    high_water_active: usize,
    /// Whether this slot was permanently retired or its deferred notification should run.
    retired: usize,
    /// Number of retained physical slots keeping the pool slab charged.
    retained_slots: usize,
}
/// Shared ownership header retaining allocation layout, synchronization, and payload metadata.
struct Header<'a> {
    /// Retained ownership capability keeping control and backing live.
    owner: ManuallyDrop<Allocation<'a>>,
    /// Counted owners retaining the initialized header or slot generation.
    references: AtomicUsize,
    /// Atomic count of observed allocation or checkout attempts.
    attempts: AtomicUsize,
    /// Atomic count of allocation or checkout refusal observations.
    refusals: AtomicUsize,
    /// Atomic gate serializing mutable allocation and ownership metadata.
    locked: AtomicBool,
    /// Mutable allocator, pool, or run state protected by the corresponding gate.
    state: UnsafeCell<State>,
    /// Fixed initialized element or partition count in this backing.
    count: usize,
    /// Checked offset or retained pool of per-slot free-list and generation metadata.
    records: usize,
    /// Initialized values or their checked slab offset retained by the owner.
    values: usize,
    /// Exact private payload shim updating retained allocation accounting without running user code.
    track: unsafe fn(NonNull<u8>, bool),
    /// Bounded prepared observers notified when physical slots return.
    listeners: Option<SlotPool<'a, AtomicWaker>>,
}
/// Counted typed pool owner retaining initialized metadata and backing until all aliases retire.
struct Owner<'a, T> {
    /// Non-null pointer into backing retained by this ownership capability.
    pointer: NonNull<Header<'a>>,
    /// Payload ownership marker, initialized native value, or test value retained by this record.
    value: PhantomData<T>,
}
// SAFETY: each counted Owner retains its initialized header and backing for 'a.
// Atomic reference counts and the metadata gate serialize ownership, generations
// and free-list updates. Unique payload access belongs to one SlotLease; shared
// and weak handles additionally carry Arc<T>'s Send + Sync ownership marker.
// Moving Owner grants no payload access by itself, and T: Send permits the final
// owner to retire every initialized payload on its destination thread before
// releasing the backing allocation. NonNull deliberately keeps Owner !Sync.
unsafe impl<T: Send> Send for Owner<'_, T> {}
impl<'a, T> Owner<'a, T> {
    /// Borrow the initialized shared header retained by this counted owner.
    const fn header(&self) -> &Header<'a> {
        // SAFETY: each Owner is a counted reference retaining initialized header.
        unsafe { self.pointer.as_ref() }
    }
    /// Retain another counted owner, returning `OwnerLimit` before publishing an alias if the reference count is exhausted.
    fn try_clone(&self) -> Result<Self, MemoryError> {
        self.header()
            .references
            .try_update(Ordering::Relaxed, Ordering::Relaxed, |count| {
                if count < isize::MAX as usize {
                    Some(count + 1)
                } else {
                    None
                }
            })
            .map_err(|_| MemoryError::OwnerLimit)?;
        Ok(Self {
            pointer: self.pointer,
            value: PhantomData,
        })
    }
    /// Attempt the metadata gate once and return Busy if another operation holds it.
    fn try_lock(&self) -> Result<Locked<'_, '_, T>, MemoryError> {
        self.header()
            .locked
            .compare_exchange(false, true, Ordering::Acquire, Ordering::Relaxed)
            .map_err(|_| MemoryError::Busy)?;
        Ok(Locked { owner: self })
    }
    /// Wait for the short exclusive metadata gate; this does not wait for free payload capacity.
    fn lock(&self) -> Locked<'_, '_, T> {
        let locked = &self.header().locked;
        while locked
            .compare_exchange_weak(false, true, Ordering::Acquire, Ordering::Relaxed)
            .is_err()
        {
            while locked.load(Ordering::Relaxed) {
                std::hint::spin_loop();
            }
        }
        Locked { owner: self }
    }
    /// Project the initialized typed payload at its constructor-checked slot index.
    ///
    /// # Safety
    /// The index must be below the initialized slot count; the caller must retain its owner and uphold exclusive or shared payload access.
    const unsafe fn value(&self, index: usize) -> *mut T {
        // SAFETY: callers prove index < initialized count. Values layout/alignment
        // was checked before initialization, including inhabited ZST construction.
        unsafe {
            self.pointer
                .cast::<u8>()
                .as_ptr()
                .add(self.header().values)
                .cast::<T>()
                .add(index)
        }
    }
    /// Mark a live slot’s backing retained and publish shared access when requested.
    fn retain(&self, index: usize, shared: bool) {
        let mut lock = self.lock();
        // SAFETY: a unique live lease supplies this initialized slot index.
        let record = unsafe { lock.record(index) };
        if shared && record.weak == WeakAccess::Unshared {
            record.weak = WeakAccess::Shared;
        }
        if !record.retained {
            record.retained = true;
            lock.state().retained_slots += 1;
            self.header().owner.set_retained(true);
            // SAFETY: shim is selected at pool preparation for exactly T. It
            // changes only owned allocation metadata, never invokes user code.
            unsafe {
                (self.header().track)(NonNull::new_unchecked(self.value(index).cast()), true);
            };
        }
    }
    /// Release a retained slot reference or queue the native block for phased retirement.
    fn release(&self, index: usize) {
        let mut lock = self.lock();
        // SAFETY: each lease has a constructor-checked index and counted reference.
        let record = unsafe { lock.record(index) };
        record.references -= 1;
        let returned = record.references == 0;
        if returned {
            let retained = record.retained;
            record.retained = false;
            record.weak = WeakAccess::Unshared;
            if retained {
                // SAFETY: private tracking shims access only owned Allocation
                // metadata; last lease retains T and no payload destruction runs.
                unsafe {
                    (self.header().track)(NonNull::new_unchecked(self.value(index).cast()), false);
                };
                lock.state().retained_slots -= 1;
                if lock.state().retained_slots == 0 {
                    self.header().owner.set_retained(false);
                }
            }
            let state = lock.state();
            let head = state.head;
            state.head = index;
            state.active -= 1;
            // SAFETY: same checked index; mutable record borrow above has ended.
            unsafe { lock.record(index).next = head };
        }
        drop(lock);
        if returned {
            self.notify_returns();
        }
    }
    /// Wake every prepared return observer outside the slot gate while preserving the first panic.
    fn notify_returns(&self) {
        if let Some(listeners) = &self.header().listeners {
            // `listeners` is private to this header; its own handle holds 1
            // reference and each active `ReturnSubscription` holds 1 more.
            if listeners.owner.header().references.load(Ordering::Acquire) <= 1 {
                return;
            }
            let propagate = !std::thread::panicking();
            let mut first = None;
            for index in 0..listeners.capacity() {
                // SAFETY: index is below this retained pool's initialized count;
                // every AtomicWaker remains initialized throughout this scan and
                // wake is internally synchronized. The slot-return gate is free.
                let listener = unsafe { &*listeners.owner.value(index) };
                let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                    listener.wake();
                }));
                if let Err(payload) = result {
                    if propagate && first.is_none() {
                        first = Some(payload);
                    } else {
                        crate::defect::retire_panic_payload(payload);
                    }
                }
            }
            // The returned slot is already published. Finish the bounded
            // listener sweep before delivering its first ordinary wake failure;
            // during an existing unwind preserve that primary failure instead.
            if let Some(payload) = first {
                std::panic::resume_unwind(payload);
            }
        }
    }
}
/// Guard notifying return observers after a slot’s retirement is published.
struct NotifyRetirement<'s, 'a, T> {
    /// Retained ownership capability keeping control and backing live.
    owner: &'s Owner<'a, T>,
    /// Whether this slot was permanently retired or its deferred notification should run.
    retired: bool,
}
impl<T> Drop for NotifyRetirement<'_, '_, T> {
    /// Release this capability’s ownership, completing its guarded retirement before backing can be reused.
    fn drop(&mut self) {
        if self.retired {
            self.owner.notify_returns();
        }
    }
}
impl<T> Drop for Owner<'_, T> {
    /// Release this capability’s ownership, completing its guarded retirement before backing can be reused.
    fn drop(&mut self) {
        if self.header().references.fetch_sub(1, Ordering::Release) == 1 {
            fence(Ordering::Acquire);
            let count = self.header().count;
            // SAFETY: no handles, leases, views or metadata locks remain. Move
            // the backing owner out before any payload destructor can unwind.
            let (values, allocation) = unsafe {
                (
                    self.value(0),
                    ManuallyDrop::take(&mut self.pointer.as_mut().owner),
                )
            };
            let mut failures = crate::defect::CleanupUnwinds::new();
            if std::mem::needs_drop::<T>() {
                for index in 0..count {
                    failures.capture(|| {
                        // SAFETY: every index below count contains an initialized
                        // T, each is retired exactly once, and allocation remains
                        // live through this complete index-ordered sweep, even for ZSTs.
                        unsafe {
                            std::ptr::drop_in_place(values.add(index));
                        }
                    });
                }
            }
            failures.capture(|| {
                // SAFETY: all payloads have retired. The sole owner retires the
                // header exactly once; its allocation field is ManuallyDrop and
                // its extracted allocation remains live through header teardown.
                unsafe {
                    std::ptr::drop_in_place(self.pointer.as_ptr());
                }
            });
            failures.capture(|| drop(allocation));
            failures.finish();
        }
    }
}
/// Exclusive metadata access guard that releases its atomic gate when dropped.
struct Locked<'s, 'a, T> {
    /// Retained ownership capability keeping control and backing live.
    owner: &'s Owner<'a, T>,
}
impl<T> Drop for Locked<'_, '_, T> {
    /// Release this capability’s ownership, completing its guarded retirement before backing can be reused.
    fn drop(&mut self) {
        self.owner.header().locked.store(false, Ordering::Release);
    }
}
impl<T> Locked<'_, '_, T> {
    /// Borrow mutable state while this capability holds its exclusive metadata gate.
    fn state(&mut self) -> &mut State {
        // SAFETY: unique atomic metadata lock; this state never aliases payload.
        unsafe { &mut *self.owner.header().state.get() }
    }
    /// Borrow the indexed initialized slot record while holding the metadata gate.
    ///
    /// # Safety
    /// The index must be below the initialized slot count and the guard must hold the unique metadata gate.
    unsafe fn record(&mut self, index: usize) -> &mut Record {
        // SAFETY: caller proves valid index; lock exclusively owns record access.
        unsafe {
            &mut *(*self
                .owner
                .pointer
                .cast::<u8>()
                .add(self.owner.header().records)
                .cast::<UnsafeCell<Record>>()
                .add(index)
                .as_ptr())
            .get()
        }
    }
}

/// Partial pool-construction owner retiring only successfully initialized values on failure.
struct Initializing<'a, T> {
    /// Owned physical allocation retaining its original region allocator.
    allocation: Allocation<'a>,
    /// Initialized values or their checked slab offset retained by the owner.
    values: usize,
    /// Initialized payload state or initialized-prefix count used by destruction.
    initialized: usize,
    /// Payload ownership marker, initialized native value, or test value retained by this record.
    value: PhantomData<T>,
}
impl<T> Drop for Initializing<'_, T> {
    /// Release this capability’s ownership, completing its guarded retirement before backing can be reused.
    fn drop(&mut self) {
        let mut failures = crate::defect::CleanupUnwinds::new();
        if std::mem::needs_drop::<T>() {
            // SAFETY: preparation checked the values offset and layout. The
            // allocation field stays live until this Drop implementation exits.
            let values = unsafe {
                self.allocation
                    .pointer
                    .as_ptr()
                    .add(self.values)
                    .cast::<T>()
            };
            for index in 0..self.initialized {
                failures.capture(|| {
                    // SAFETY: only successful factory results increased
                    // initialized. Retire each such T once, in index order;
                    // uninitialized slots are never read, including for ZSTs.
                    unsafe {
                        std::ptr::drop_in_place(values.add(index));
                    }
                });
            }
        }
        // The allocation field drops automatically afterwards, also on unwind.
        failures.finish();
    }
}

/// A prepared fixed-capacity pool.
///
/// Values are constructed only at startup, never at checkout; returning a lease
/// preserves its value for the next borrower. Sharing pool handles is fallible
/// only at the representable owner-count limit.
pub struct SlotPool<'a, T> {
    /// Retained ownership capability keeping control and backing live.
    owner: Owner<'a, T>,
}
// SAFETY: lock serializes checkout; each unique lease requires T: Send to transfer.
unsafe impl<T: Send> Sync for SlotPool<'_, T> {}
impl<'a, T> SlotPool<'a, T> {
    /// Provision the typed pool, listeners, and initialized values before exposing runtime admission.
    pub(super) fn prepare<F>(
        memory: &PreparedMemory<'a>,
        region: RegionId,
        count: usize,
        mut factory: F,
    ) -> Result<Self, MemoryError>
    where
        F: FnMut(usize) -> Result<T, MemoryError>,
    {
        Self::prepare_tracked(memory, region, count, &mut factory, slab_only)
    }
    /// Private concrete-owner shims account for known separately allocated
    /// backing. They must not call user code, destroy payloads or acquire a pool
    /// lock; transitions run under this pool's lock before region metadata locks.
    pub(super) fn prepare_tracked<F>(
        memory: &PreparedMemory<'a>,
        region: RegionId,
        count: usize,
        factory: F,
        track: unsafe fn(NonNull<u8>, bool),
    ) -> Result<Self, MemoryError>
    where
        F: FnMut(usize) -> Result<T, MemoryError>,
    {
        Self::prepare_tracked_with_listeners(memory, region, count, 0, factory, track)
    }
    /// Prepare the typed pool and return listeners with the exact payload accounting callback supplied by its private caller.
    pub(super) fn prepare_tracked_with_listeners<F>(
        memory: &PreparedMemory<'a>,
        region: RegionId,
        count: usize,
        listener_count: usize,
        mut factory: F,
        track: unsafe fn(NonNull<u8>, bool),
    ) -> Result<Self, MemoryError>
    where
        F: FnMut(usize) -> Result<T, MemoryError>,
    {
        let listeners = if listener_count == 0 {
            None
        } else {
            Some(prepare_return_listeners(memory, region, listener_count)?)
        };
        let records =
            Layout::array::<UnsafeCell<Record>>(count).map_err(|_| MemoryError::InvalidLayout)?;
        let values = Layout::array::<T>(count).map_err(|_| MemoryError::InvalidLayout)?;
        let (layout, records_offset) = Layout::new::<Header<'a>>()
            .extend(records)
            .map_err(|_| MemoryError::InvalidLayout)?;
        let (layout, values_offset) = layout
            .extend(values)
            .map_err(|_| MemoryError::InvalidLayout)?;
        let allocation = memory.allocate(region, layout)?;
        let mut pending = Initializing::<T> {
            allocation,
            values: values_offset,
            initialized: 0,
            value: PhantomData,
        };
        for index in 0..count {
            let value = factory(index)?;
            // SAFETY: slot index is in checked layout and uninitialized. Factory
            // produces a real T even when zero-sized; no conjured capabilities.
            unsafe {
                pending
                    .allocation
                    .pointer
                    .as_ptr()
                    .add(values_offset)
                    .cast::<T>()
                    .add(index)
                    .write(value);
            };
            pending.initialized += 1;
        }
        let pending = ManuallyDrop::new(pending);
        // SAFETY: all slots initialized; no fallible/user code occurs before
        // publication. Moving allocation transfers its backing owner into header.
        unsafe {
            let allocation = std::ptr::read(&raw const pending.allocation);
            let base = allocation.pointer;
            for index in 0..count {
                base.add(records_offset)
                    .cast::<UnsafeCell<Record>>()
                    .add(index)
                    .as_ptr()
                    .write(UnsafeCell::new(Record {
                        next: if index + 1 == count { NONE } else { index + 1 },
                        generation: 0,
                        references: 0,
                        retained: false,
                        weak: WeakAccess::Unshared,
                    }));
            }
            base.cast::<Header<'a>>().as_ptr().write(Header {
                owner: ManuallyDrop::new(allocation),
                references: AtomicUsize::new(1),
                attempts: AtomicUsize::new(0),
                refusals: AtomicUsize::new(0),
                locked: AtomicBool::new(false),
                state: UnsafeCell::new(State {
                    head: if count == 0 { NONE } else { 0 },
                    closed: false,
                    active: 0,
                    high_water_active: 0,
                    retired: 0,
                    retained_slots: 0,
                }),
                count,
                records: records_offset,
                values: values_offset,
                track,
                listeners,
            });
            Ok(Self {
                owner: Owner {
                    pointer: base.cast(),
                    value: PhantomData,
                },
            })
        }
    }
    ///
    /// # Errors
    /// Returns `MemoryError::OwnerLimit` if the existing owner cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            owner: self.owner.try_clone()?,
        })
    }
    #[must_use]
    /// Return the fixed number of prepared cells in this pool.
    pub const fn capacity(&self) -> usize {
        self.owner.header().count
    }
    #[must_use]
    /// Compare whether both handles retain the same physical pool owner.
    pub fn same_pool(&self, other: &Self) -> bool {
        self.owner.pointer == other.owner.pointer
    }
    /// Check whether a retained shared frame or slot belongs to this physical pool.
    pub(super) fn owns_shared_owner(&self, slot: &SharedSlotOwner<'a, T>) -> bool {
        self.owner.pointer == slot.owner.pointer
    }
    #[must_use]
    /// Return the number of physical cells currently checked out.
    pub fn active(&self) -> usize {
        self.owner.lock().state().active
    }
    /// Observe the physical pool without retaining another owner or allocating.
    /// Busy/OwnerLimit are counted without taking or waiting for the gate.
    #[must_use]
    pub fn usage(&self) -> SlotPoolUsage {
        let mut lock = self.owner.lock();
        let state = lock.state();
        SlotPoolUsage {
            capacity: self.capacity(),
            active: state.active,
            high_water_active: state.high_water_active,
            retired: state.retired,
            closed: state.closed,
            attempts: self.owner.header().attempts.load(Ordering::Relaxed),
            refusals: self.owner.header().refusals.load(Ordering::Relaxed),
        }
    }
    /// Records retired at generation exhaustion are observable, never reused.
    #[must_use]
    pub fn retired(&self) -> usize {
        self.owner.lock().state().retired
    }
    /// Prevents new checkout across aliases. Outstanding leases/views retain
    /// their values and backing until actual last-owner release.
    pub fn close(&self) {
        self.owner.lock().state().closed = true;
        self.owner.notify_returns();
    }
    /// Acquire one startup-provisioned, unique return-listener slot.
    ///
    /// # Errors
    /// Returns owner-limit refusal, missing-listener capacity, or actual return-listener checkout refusal.
    pub fn subscribe_returns(&self) -> Result<ReturnSubscription<'a, T>, MemoryError> {
        let owner = self.owner.try_clone()?;
        let listeners = self
            .owner
            .header()
            .listeners
            .as_ref()
            .ok_or(MemoryError::NoSlot)?;
        // Listener admission is startup-only; wait for the short metadata gate
        // rather than reporting transient contention as missing capacity.
        let listener = listeners.checkout()?;
        Ok(ReturnSubscription {
            listener,
            _owner: owner,
        })
    }
    /// Available physical slots, excluding permanently retired generations.
    ///
    /// # Errors
    /// Returns `MemoryError::Closed` after pool closure or the actual metadata-lock refusal.
    pub fn available(&self) -> Result<usize, MemoryError> {
        let mut lock = self.owner.lock();
        let state = lock.state();
        if state.closed {
            return Err(MemoryError::Closed);
        }
        Ok(self.capacity() - state.active - state.retired)
    }
    /// Largest number of slots that can ever be concurrently checked out.
    #[must_use]
    pub fn reusable_capacity(&self) -> usize {
        self.capacity() - self.retired()
    }
    ///
    /// # Errors
    /// Returns the actual closed, busy, exhausted-capacity, or ownership refusal before accepting the reservation.
    pub fn checkout(&self) -> Result<SlotLease<'a, T>, MemoryError> {
        self.checkout_inner(false)
    }
    /// Nonblocking metadata admission for multi-resource reservation. Busy
    /// releases the temporary owner without retaining a partial resource wait.
    ///
    /// # Errors
    /// Returns the actual closed, busy, exhausted-capacity, or ownership refusal before accepting the reservation.
    pub fn try_checkout(&self) -> Result<SlotLease<'a, T>, MemoryError> {
        self.checkout_inner(true)
    }
    /// Retain the pool owner and perform checkout using the selected blocking or nonblocking gate policy.
    fn checkout_inner(&self, nonblocking: bool) -> Result<SlotLease<'a, T>, MemoryError> {
        count_checkout(&self.owner.header().attempts);
        let outcome = self.checkout_admitted(nonblocking);
        if outcome.is_err() {
            count_checkout(&self.owner.header().refusals);
        }
        outcome
    }
    /// Check out a physical slot after retaining the pool owner and recording the checkout attempt.
    fn checkout_admitted(&self, nonblocking: bool) -> Result<SlotLease<'a, T>, MemoryError> {
        let owner = self.owner.try_clone()?;
        // Declared before the metadata guard, so notification runs after unlock.
        let mut retirement = NotifyRetirement {
            owner: &self.owner,
            retired: false,
        };
        let mut lock = if nonblocking {
            self.owner.try_lock()?
        } else {
            self.owner.lock()
        };
        if lock.state().closed {
            return Err(MemoryError::Closed);
        }
        loop {
            let index = lock.state().head;
            if index == NONE {
                return Err(MemoryError::NoSlot);
            }
            // SAFETY: free-list links were initialized in range and only returned
            // by the unique final lease owner under this lock.
            let record = unsafe { lock.record(index) };
            let next = record.next;
            let generation = record.generation.checked_add(1);
            lock.state().head = next;
            if let Some(generation) = generation {
                // SAFETY: same valid index, previous record borrow has ended.
                let record = unsafe { lock.record(index) };
                record.generation = generation;
                record.references = 1;
                let state = lock.state();
                state.active += 1;
                state.high_water_active = state.high_water_active.max(state.active);
                return Ok(SlotLease {
                    owner,
                    id: SlotId { index, generation },
                });
            }
            lock.state().retired += 1;
            retirement.retired = true;
            // Never wrap generations. An exhausted record is retired, reducing
            // capacity rather than letting a stale identifier name a new lease.
        }
    }
    /// Identity-only query; identifiers cannot be used to forge storage access.
    #[must_use]
    pub fn is_leased(&self, id: SlotId) -> bool {
        if id.index >= self.capacity() {
            return false;
        }
        // SAFETY: index checked, lock serializes generation/reference updates.
        let mut lock = self.owner.lock();
        let record = unsafe { lock.record(id.index) };
        record.references != 0 && record.generation == id.generation
    }
    /// Bytes for pool control, records and T slots, excluding partition allocator
    /// headers/padding (those appear in `MemoryUsage::active_backing`).
    ///
    /// # Errors
    /// Returns an invalid-layout or arithmetic-overflow error if the requested backing cannot be represented.
    pub fn storage_bytes(count: usize) -> Result<Bytes, MemoryError> {
        Self::storage_layout(count).map(|layout| Bytes::new(layout.size()))
    }

    /// Compute checked slab offsets and layout for the header, slot records, and aligned payload values.
    pub(crate) fn storage_layout(count: usize) -> Result<Layout, MemoryError> {
        let (layout, _) = Layout::new::<Header<'a>>()
            .extend(
                Layout::array::<UnsafeCell<Record>>(count)
                    .map_err(|_| MemoryError::InvalidLayout)?,
            )
            .map_err(|_| MemoryError::InvalidLayout)?;
        layout
            .extend(Layout::array::<T>(count).map_err(|_| MemoryError::InvalidLayout)?)
            .map(|(layout, _)| layout)
            .map_err(|_| MemoryError::InvalidLayout)
    }
    /// Actual pool and separately prepared bounded return-listener storage.
    ///
    /// # Errors
    /// Returns an invalid-layout or arithmetic-overflow error if the requested backing cannot be represented.
    pub fn storage_bytes_with_return_listeners(
        count: usize,
        listeners: usize,
    ) -> Result<Bytes, MemoryError> {
        let base = Self::storage_bytes(count)?;
        if listeners == 0 {
            Ok(base)
        } else {
            base.checked_add(SlotPool::<AtomicWaker>::storage_bytes(listeners)?)
        }
    }
}
/// Cancellation-safe unique listener; its slot returns before the watched pool owner.
pub struct ReturnSubscription<'a, T> {
    /// Prepared notification record retained by this subscription.
    listener: SlotLease<'a, AtomicWaker>,
    /// Lease retaining physical backing until this owner’s retirement completes.
    _owner: Owner<'a, T>,
}
impl<T> ReturnSubscription<'_, T> {
    /// Install or replace the waker notified when a watched cell returns.
    pub fn register(&self, waker: &Waker) {
        self.listener.register(waker);
    }
    /// Remove the registered waker from this admitted notification record.
    pub(crate) fn take_waker(&self) -> Option<Waker> {
        self.listener.take()
    }
}
impl<T> Drop for ReturnSubscription<'_, T> {
    /// Release this capability’s ownership, completing its guarded retirement before backing can be reused.
    fn drop(&mut self) {
        drop(self.listener.take());
    }
}

/// Generation-bearing identity local to one pool, not a cross-pool address.
/// It never grants read/write access on its own.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct SlotId {
    /// Cell index local to the originating pool.
    pub index: usize,
    /// Reuse generation distinguishing successive occupants of the same cell.
    pub generation: usize,
}

/// Unique checkout of an already initialized value. Non-Clone; mutable references
/// cannot coexist with other leases to the same slot. No allocation at checkout.
pub struct SlotLease<'a, T> {
    /// Retained ownership capability keeping control and backing live.
    owner: Owner<'a, T>,
    /// Constructor-checked region or slot identity retained for indexed access.
    id: SlotId,
}
// SAFETY: shared access grants only &T; mutation requires an exclusive lease borrow.
unsafe impl<T: Sync> Sync for SlotLease<'_, T> {}
impl<'a, T> SlotLease<'a, T> {
    /// Compare the lease’s retained pool identity with the supplied pool.
    pub(crate) fn belongs_to(&self, pool: &SlotPool<'a, T>) -> bool {
        self.owner.pointer == pool.owner.pointer
    }
    #[must_use]
    /// Return the generation-bearing identity of this retained cell.
    pub const fn id(&self) -> SlotId {
        self.id
    }
    // Private queue/last-owner transfers retain the same slot through payload
    // destruction; final return clears this mark, not the pointer move itself.
    /// Charge the slot’s physical backing as retained while an escaped owner keeps it live.
    pub(super) fn mark_retained(&self) {
        self.owner.retain(self.id.index, false);
    }
    /// Convert unique ownership to immutable sharing without allocating metadata.
    #[must_use]
    pub fn share(self) -> SharedSlot<'a, T> {
        SharedSlot {
            owner: self.share_owner(),
            _shared: PhantomData,
        }
    }
    /// Convert exclusive slot ownership to counted immutable ownership while retaining its generation.
    pub(super) fn share_owner(self) -> SharedSlotOwner<'a, T> {
        self.owner.retain(self.id.index, true);
        let lease = ManuallyDrop::new(self);
        // SAFETY: consumed unique lease cannot be dropped/accessed afterwards;
        // its one counted owner/reference transfers unchanged to shared ownership.
        unsafe {
            SharedSlotOwner {
                owner: std::ptr::read(&raw const lease.owner),
                id: lease.id,
            }
        }
    }
}
impl<T> Deref for SlotLease<'_, T> {
    /// Initialized payload borrowed through the retained ownership capability.
    type Target = T;
    /// Borrow the initialized payload while its retained ownership capability remains live.
    fn deref(&self) -> &T {
        // SAFETY: unique checked-out slot is initialized and owner retains backing.
        unsafe { &*self.owner.value(self.id.index) }
    }
}
impl<T> DerefMut for SlotLease<'_, T> {
    /// Borrow the uniquely owned payload mutably while exclusive lease ownership prevents aliases.
    fn deref_mut(&mut self) -> &mut T {
        // SAFETY: lease is unique; no sharing exists before it is consumed by share.
        unsafe { &mut *self.owner.value(self.id.index) }
    }
}
impl<T> Drop for SlotLease<'_, T> {
    /// Release this capability’s ownership, completing its guarded retirement before backing can be reused.
    fn drop(&mut self) {
        self.owner.release(self.id.index);
    }
}

/// A privately initialized shared value whose last owner retires the payload
/// before returning its unique backing lease.
pub struct InitializedSharedSlot<'a, T> {
    /// Retained physical slot lease or generation-aware cell owner.
    slot: ManuallyDrop<SharedSlot<'a, MaybeUninit<T>>>,
}
impl<'a, T> InitializedSharedSlot<'a, T> {
    /// Initialize a unique empty lease before publishing its first shared owner.
    pub(crate) fn new(mut slot: SlotLease<'a, MaybeUninit<T>>, value: T) -> Self {
        slot.write(value);
        Self {
            slot: ManuallyDrop::new(slot.share()),
        }
    }

    /// # Errors
    /// Returns `MemoryError::OwnerLimit` if shared ownership cannot be retained.
    pub(crate) fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            slot: ManuallyDrop::new(self.slot.try_clone()?),
        })
    }

    /// Compare pool identity, slot index, and generation rather than only the payload address.
    pub(crate) fn same_slot(&self, other: &Self) -> bool {
        self.slot.same_slot(&other.slot)
    }
}
impl<T> Deref for InitializedSharedSlot<'_, T> {
    /// Initialized payload borrowed through the retained ownership capability.
    type Target = T;

    /// Borrow the initialized payload while its retained ownership capability remains live.
    fn deref(&self) -> &T {
        // SAFETY: new writes the unique lease before publishing any shared
        // owner. Only the last owner consumes T, after all borrows have ended.
        unsafe { self.slot.assume_init_ref() }
    }
}
impl<T> Drop for InitializedSharedSlot<'_, T> {
    /// Release this capability’s ownership, completing its guarded retirement before backing can be reused.
    fn drop(&mut self) {
        // SAFETY: this destructor takes its counted owner once; ManuallyDrop
        // prevents another field drop. No weak or raw slot access is exposed.
        let slot = unsafe { ManuallyDrop::take(&mut self.slot) };
        if let Some(slot) = slot.into_last() {
            // SAFETY: the last owner has exclusive access to the value written
            // by new. This is its only consuming read before the lease returns.
            let value = unsafe { slot.assume_init_read() };
            let mut failures = crate::defect::CleanupUnwinds::new();
            failures.capture(|| drop(value));
            failures.capture(|| drop(slot));
            failures.finish();
        }
    }
}

/// Immutable views share the entire backing owner; the last view, not the
/// handler or original lease, returns the slot. No per-view heap allocation.
pub struct SharedSlot<'a, T> {
    /// Retained ownership capability keeping control and backing live.
    owner: SharedSlotOwner<'a, T>,
    // Safe &T access requires T: Sync across threads; final retirement needs Send.
    /// Ownership marker imposing immutable shared-payload thread-safety constraints.
    _shared: PhantomData<Arc<T>>,
}
impl<'a, T> SharedSlot<'a, T> {
    /// Check whether this is the sole strong owner under the pool’s metadata gate.
    pub(crate) fn is_unique(&self) -> bool {
        self.owner.is_unique()
    }
    /// Recover exclusive slot ownership only when no conflicting strong or published weak access remains.
    pub(crate) fn try_into_exclusive(self) -> Result<SlotLease<'a, T>, Self> {
        self.owner.try_into_exclusive().map_err(|owner| Self {
            owner,
            _shared: PhantomData,
        })
    }
    /// Transfer the final shared owner to unique retirement without publishing
    /// the slot as free. Non-final owners release only their reference. This lets
    /// frame payload destructors finish outside metadata gates before reuse.
    #[must_use]
    pub fn into_last(self) -> Option<SlotLease<'a, T>> {
        self.owner.into_last()
    }
    /// Compare retained slot identity, including pool and generation; identifiers
    /// alone cannot prove that two contexts belong to the same owner.
    #[must_use]
    pub fn same_slot<U>(&self, other: &SharedSlot<'_, U>) -> bool {
        self.owner.same_slot(&other.owner)
    }
    #[must_use]
    /// Return the generation-bearing identity of this retained cell.
    pub const fn id(&self) -> SlotId {
        self.owner.id()
    }
    /// # Errors
    /// Returns `MemoryError::OwnerLimit` if the existing owner cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            owner: self.owner.try_clone()?,
            _shared: PhantomData,
        })
    }
    /// Create a generation-aware weak owner without extending the payload’s strong lifetime.
    pub(crate) fn downgrade(&self) -> Result<WeakSlot<'a, T>, MemoryError> {
        Ok(WeakSlot {
            owner: self.owner.downgrade()?,
            _shared: PhantomData,
        })
    }
}
impl<T> Deref for SharedSlot<'_, T> {
    /// Initialized payload borrowed through the retained ownership capability.
    type Target = T;
    /// Borrow the initialized payload while its retained ownership capability remains live.
    fn deref(&self) -> &T {
        // SAFETY: this counted view retains the initialized slot; the wrapper's
        // Arc<T> marker requires T: Sync whenever shared views cross threads.
        unsafe { &*self.owner.value_pointer() }
    }
}

/// Generation-bearing weak authority. It retains pool storage without keeping a
/// physical slot checked out.
pub struct WeakSlot<'a, T> {
    /// Retained ownership capability keeping control and backing live.
    owner: WeakSlotOwner<'a, T>,
    // An upgrade grants safe &T access, retaining the shared wrapper's bounds.
    /// Ownership marker imposing immutable shared-payload thread-safety constraints.
    _shared: PhantomData<Arc<T>>,
}
impl<'a, T> WeakSlot<'a, T> {
    /// Convert the retained weak slot owner into its shared-owner representation.
    pub(crate) fn into_shared(self) -> Option<SharedSlot<'a, T>> {
        self.owner.into_shared().map(|owner| SharedSlot {
            owner,
            _shared: PhantomData,
        })
    }
    /// Check whether the weak owner still refers to the live published slot generation.
    pub(crate) fn is_live(&self) -> bool {
        self.owner.is_live()
    }
    /// Compare pool identity, slot index, and generation rather than only the payload address.
    pub(crate) fn same_slot(&self, other: &Self) -> bool {
        self.owner.same_slot(&other.owner)
    }
    /// Compare backing identity, slot index, and generation with the supplied shared owner.
    pub(crate) fn matches_shared(&self, other: &SharedSlot<'_, T>) -> bool {
        self.owner.matches_shared(&other.owner)
    }
    /// Retain another counted weak owner, returning `OwnerLimit` if the pool reference count is exhausted.
    pub(crate) fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            owner: self.owner.try_clone()?,
            _shared: PhantomData,
        })
    }
    /// Retain a strong owner only if the exact slot generation is still live and shared.
    pub(crate) fn upgrade(&self) -> Option<SharedSlot<'a, T>> {
        self.owner.upgrade().map(|owner| SharedSlot {
            owner,
            _shared: PhantomData,
        })
    }
}

/// Counted shared ownership without safe access to the initialized value.
/// The last owner may transfer the slot to exclusive retirement.
pub(super) struct SharedSlotOwner<'a, T> {
    /// Retained ownership capability keeping control and backing live.
    owner: Owner<'a, T>,
    /// Constructor-checked region or slot identity retained for indexed access.
    id: SlotId,
}
// SAFETY: this owner exposes only serialized ownership metadata and a raw
// pointer, never &T. T: Send permits final pool destruction on another thread.
unsafe impl<T: Send> Sync for SharedSlotOwner<'_, T> {}
impl<'a, T> SharedSlotOwner<'a, T> {
    /// Internal exclusive-consumer check. A true result remains exclusive while
    /// the sole handle is owned by the caller and no weak authority is reachable.
    pub(crate) fn is_unique(&self) -> bool {
        let mut lock = self.owner.lock();
        // SAFETY: this counted view retains its checked live slot generation.
        let record = unsafe { lock.record(self.id.index) };
        record.references == 1 && record.weak != WeakAccess::Published
    }
    /// Transfer a sole owner with no published weak authority into a live lease.
    /// Refusal preserves this exact shared owner and its reference count.
    pub(crate) fn try_into_exclusive(self) -> Result<SlotLease<'a, T>, Self> {
        let exclusive = {
            let mut lock = self.owner.lock();
            // SAFETY: this counted view retains its checked live slot generation.
            let record = unsafe { lock.record(self.id.index) };
            if record.references != 1 || record.weak == WeakAccess::Published {
                false
            } else {
                record.weak = WeakAccess::Retired;
                true
            }
        };
        if !exclusive {
            return Err(self);
        }
        let this = ManuallyDrop::new(self);
        // SAFETY: the metadata gate established sole ownership and excluded
        // weak upgrades before unlocking. Transfer this one retained owner;
        // ManuallyDrop prevents a second release or a premature slot return.
        let owner = unsafe { std::ptr::read(&raw const this.owner) };
        Ok(SlotLease { owner, id: this.id })
    }
    /// Transfer the final shared owner to unique retirement without publishing
    /// the slot as free. Non-final owners release only their reference. This lets
    /// frame payload destructors finish outside metadata gates before reuse.
    #[must_use]
    pub fn into_last(self) -> Option<SlotLease<'a, T>> {
        let this = ManuallyDrop::new(self);
        // SAFETY: the consumed view will not drop; move its one owner exactly
        // once. The local owner remains live on every return/unwind path.
        let owner = unsafe { std::ptr::read(&raw const this.owner) };
        let last = {
            let mut lock = owner.lock();
            // SAFETY: this retained view has the constructor-checked live index.
            let record = unsafe { lock.record(this.id.index) };
            if record.references == 1 {
                // Invalidate every weak authority before granting mutable
                // access. Sharing this lease again must not revive them.
                record.weak = WeakAccess::Retired;
                true
            } else {
                record.references -= 1;
                false
            }
        };
        if last {
            Some(SlotLease { owner, id: this.id })
        } else {
            None
        }
    }

    /// Compare retained slot identity, including pool and generation; identifiers
    /// alone cannot prove that two contexts belong to the same owner.
    #[must_use]
    pub fn same_slot<U>(&self, other: &SharedSlotOwner<'_, U>) -> bool {
        self.owner.pointer.cast::<()>() == other.owner.pointer.cast::<()>() && self.id == other.id
    }
    #[must_use]
    /// Return the generation-bearing identity of this retained cell.
    pub const fn id(&self) -> SlotId {
        self.id
    }
    ///
    /// # Errors
    /// Returns `MemoryError::OwnerLimit` if the existing owner cannot be retained.
    pub fn try_clone(&self) -> Result<Self, MemoryError> {
        let owner = self.owner.try_clone()?;
        let mut lock = self.owner.lock();
        // SAFETY: this live view retains the checked-out slot with matching index.
        let record = unsafe { lock.record(self.id.index) };
        record.references = record
            .references
            .checked_add(1)
            .filter(|n| isize::try_from(*n).is_ok())
            .ok_or(MemoryError::OwnerLimit)?;
        Ok(Self { owner, id: self.id })
    }

    /// Create a generation-aware weak owner without extending the payload’s strong lifetime.
    pub(crate) fn downgrade(&self) -> Result<WeakSlotOwner<'a, T>, MemoryError> {
        let owner = self.owner.try_clone()?;
        let mut lock = self.owner.lock();
        // SAFETY: this retained view has the constructor-checked live index.
        let record = unsafe { lock.record(self.id.index) };
        if !matches!(record.weak, WeakAccess::Shared | WeakAccess::Published) {
            return Err(MemoryError::Closed);
        }
        record.weak = WeakAccess::Published;
        Ok(WeakSlotOwner { owner, id: self.id })
    }
}
impl<T> SharedSlotOwner<'_, T> {
    /// Project the initialized payload address retained by this owner.
    pub(super) const fn value_pointer(&self) -> *mut T {
        // SAFETY: this counted owner retains the initialized, checked live slot.
        // Returning a pointer grants no reference or permission to mutate T.
        unsafe { self.owner.value(self.id.index) }
    }
}
impl<T> Drop for SharedSlotOwner<'_, T> {
    /// Release this capability’s ownership, completing its guarded retirement before backing can be reused.
    fn drop(&mut self) {
        self.owner.release(self.id.index);
    }
}

/// Generation-bearing metadata authority without initialized-value access.
pub(super) struct WeakSlotOwner<'a, T> {
    /// Retained ownership capability keeping control and backing live.
    owner: Owner<'a, T>,
    /// Constructor-checked region or slot identity retained for indexed access.
    id: SlotId,
}
// SAFETY: weak operations access only gated generation/refcount metadata.
// Upgrade returns another metadata owner, never &T; final pool Drop needs T: Send.
unsafe impl<T: Send> Sync for WeakSlotOwner<'_, T> {}
impl<'a, T> WeakSlotOwner<'a, T> {
    /// Transfer this weak handle's counted pool owner into a live shared view.
    /// A stale or exclusively retired generation cannot be revived.
    pub(crate) fn into_shared(self) -> Option<SharedSlotOwner<'a, T>> {
        let Self { owner, id, .. } = self;
        {
            let mut lock = owner.lock();
            // SAFETY: the consumed weak handle retains its checked pool index.
            let record = unsafe { lock.record(id.index) };
            if record.generation != id.generation || record.weak != WeakAccess::Published {
                return None;
            }
            // Every slot reference owns a distinct counted pool Owner: checkout
            // creates both, shared clones acquire Owner first, and retirement
            // decrements the slot count before releasing Owner. This consumed
            // weak handle owns one more Owner but no slot reference. Therefore
            // references + 1 <= pool owners <= isize::MAX, even at saturation.
            record.references += 1;
        }
        Some(SharedSlotOwner { owner, id })
    }

    /// Retain another counted owner, returning `OwnerLimit` before publishing an alias if the reference count is exhausted.
    pub(crate) fn try_clone(&self) -> Result<Self, MemoryError> {
        Ok(Self {
            owner: self.owner.try_clone()?,
            id: self.id,
        })
    }

    /// Check whether the weak owner still refers to the live published slot generation.
    pub(crate) fn is_live(&self) -> bool {
        let mut lock = self.owner.lock();
        // SAFETY: the token retains its pool and constructor-checked index.
        let record = unsafe { lock.record(self.id.index) };
        record.generation == self.id.generation && record.weak == WeakAccess::Published
    }

    /// Compare pool identity, slot index, and generation rather than only the payload address.
    pub(crate) fn same_slot(&self, other: &Self) -> bool {
        self.owner.pointer == other.owner.pointer && self.id == other.id
    }

    /// Compare backing identity, slot index, and generation with the supplied shared owner.
    pub(crate) fn matches_shared(&self, other: &SharedSlotOwner<'_, T>) -> bool {
        self.owner.pointer.cast::<()>() == other.owner.pointer.cast::<()>() && self.id == other.id
    }

    /// Retain a strong owner only if the exact slot generation is still live and shared.
    pub(crate) fn upgrade(&self) -> Option<SharedSlotOwner<'a, T>> {
        let owner = self.owner.try_clone().ok()?;
        let mut lock = self.owner.lock();
        // SAFETY: the token retains its pool and constructor-checked index;
        // access checks and pool reference acquisition use the same gate.
        let record = unsafe { lock.record(self.id.index) };
        if record.generation != self.id.generation || record.weak != WeakAccess::Published {
            return None;
        }
        record.references = record
            .references
            .checked_add(1)
            .filter(|n| isize::try_from(*n).is_ok())?;
        Some(SharedSlotOwner { owner, id: self.id })
    }
}

impl<'a> PreparedMemory<'a> {
    ///
    /// # Errors
    /// Returns the actual layout, arithmetic, region-selection, allocation, or ownership refusal while preparing the selected backing.
    pub fn slots<T, F>(
        &self,
        region: RegionId,
        count: usize,
        factory: F,
    ) -> Result<SlotPool<'a, T>, MemoryError>
    where
        F: FnMut(usize) -> Result<T, MemoryError>,
    {
        SlotPool::prepare(self, region, count, factory)
    }
    /// Prepare physical listener slots alongside the ordinary typed pool.
    ///
    /// # Errors
    /// Returns the actual layout, arithmetic, region-selection, allocation, or ownership refusal while preparing the selected backing.
    pub fn slots_with_return_listeners<T, F>(
        &self,
        region: RegionId,
        count: usize,
        listener_count: usize,
        factory: F,
    ) -> Result<SlotPool<'a, T>, MemoryError>
    where
        F: FnMut(usize) -> Result<T, MemoryError>,
    {
        SlotPool::prepare_tracked_with_listeners(
            self,
            region,
            count,
            listener_count,
            factory,
            slab_only,
        )
    }
}

// A reserved broadcast control for prepared synchronization. Its listener pool
// is private: leases are never mutably dereferenced while a scan can occur.
#[allow(dead_code)] // Connected as prepared synchronization consumers are migrated.
/// Fixed-capacity broadcast notification controls and admitted listener registrations.
pub mod prepared_notification {
    use super::{Bytes, MemoryError, PreparedMemory, RegionId, SharedSlot, SlotLease, SlotPool};
    use crate::internal::destruction::MetadataLock;
    use futures_util::task::AtomicWaker;
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::task::{Context, Poll};

    /// Prepared notification record holding its pending state and registered waker.
    struct Listener {
        /// Whether a notification has been published for this listener.
        notified: AtomicBool,
        /// Admitted task waker awakened only after notification state is published.
        waker: AtomicWaker,
    }
    /// Mutable allocation or notification state accessed only through its associated metadata gate.
    struct State {
        /// Whether new admission has been closed while existing owners may still settle.
        closed: MetadataLock<bool>,
        /// Bounded prepared observers notified when physical slots return.
        listeners: SlotPool<'static, Listener>,
    }
    /// Prepared broadcast event retaining its own fixed listener inventory.
    pub struct Event {
        /// Mutable allocator, pool, or run state protected by the corresponding gate.
        state: SharedSlot<'static, State>,
    }
    /// Unique admitted event listener retaining its watched event owner.
    pub struct Registration {
        /// Prepared notification record retained by this subscription.
        listener: SlotLease<'static, Listener>,
        /// Mutable allocator, pool, or run state protected by the corresponding gate.
        state: SharedSlot<'static, State>,
    }
    impl Event {
        /// Provision the typed pool, listeners, and initialized values before exposing runtime admission.
        pub(crate) fn prepare(
            memory: &PreparedMemory<'static>,
            region: RegionId,
            capacity: usize,
        ) -> Result<Self, MemoryError> {
            let listeners = memory.slots(region, capacity, |_| {
                Ok(Listener {
                    notified: AtomicBool::new(false),
                    waker: AtomicWaker::new(),
                })
            })?;
            let mut listeners = Some(listeners);
            let owner = memory.slots(region, 1, |_| {
                Ok(State {
                    closed: MetadataLock::new(false),
                    listeners: listeners.take().ok_or(MemoryError::NoSlot)?,
                })
            })?;
            Ok(Self {
                state: owner.checkout()?.share(),
            })
        }
        /// Calculate the fixed physical backing required by this bootstrap or listener configuration.
        pub(crate) fn storage_bytes(capacity: usize) -> Result<Bytes, MemoryError> {
            SlotPool::<State>::storage_bytes(1)?
                .checked_add(SlotPool::<Listener>::storage_bytes(capacity)?)
        }
        /// Calculate exact partition bytes (including region allocator headers/padding) for this event.
        pub(crate) fn partition_bytes(capacity: usize) -> Result<Bytes, MemoryError> {
            crate::memory::RegionAllocator::fresh_partition_capacity(
                SlotPool::<State>::storage_layout(1)?,
            )?
            .checked_add(crate::memory::RegionAllocator::fresh_partition_capacity(
                SlotPool::<Listener>::storage_layout(capacity)?,
            )?)
        }
        /// Retain another counted owner, returning `OwnerLimit` before publishing an alias if the reference count is exhausted.
        pub(crate) fn try_clone(&self) -> Result<Self, MemoryError> {
            Ok(Self {
                state: self.state.try_clone()?,
            })
        }
        /// Reserve a prepared notification record and retain its shared state before publishing the listener.
        pub(crate) fn listen(&self) -> Result<Registration, MemoryError> {
            let state = self.state.try_clone()?;
            let listener = state.listeners.checkout()?;
            let closed = state.closed.lock();
            if *closed {
                drop(closed);
                return Err(MemoryError::Closed);
            }
            listener.notified.store(false, Ordering::Release);
            drop(closed);
            Ok(Registration { listener, state })
        }
        /// Publish a notification to all currently admitted listeners.
        pub(crate) fn notify_all(&self) {
            self.change(false);
        }
        /// Close new admission and retire unused backing while preserving outstanding owners.
        pub(crate) fn close(&self) {
            self.change(true);
        }
        /// Publish notification or close state, then wake admitted listeners outside the metadata gate.
        fn change(&self, close: bool) {
            let mut closed = self.state.closed.lock();
            *closed |= close;
            // `self.state.listeners` is private to this state; its own handle
            // holds 1 reference and each active `Registration` holds 1 more.
            if self
                .state
                .listeners
                .owner
                .header()
                .references
                .load(Ordering::Acquire)
                <= 1
            {
                return;
            }
            for index in 0..self.state.listeners.capacity() {
                // SAFETY: every slot is initialized for the pool lifetime; this
                // private pool never mutably dereferences a listener lease.
                let listener = unsafe { &*self.state.listeners.owner.value(index) };
                listener.notified.store(true, Ordering::Release);
            }
            drop(closed);
            let propagate = !std::thread::panicking();
            let mut first = None;
            for index in 0..self.state.listeners.capacity() {
                // SAFETY: the index is below this retained pool's capacity;
                // listener cells remain initialized for the pool lifetime and
                // this private module never mutably dereferences their leases.
                let listener = unsafe { &*self.state.listeners.owner.value(index) };
                let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                    listener.waker.wake();
                }));
                if let Err(payload) = result {
                    if propagate && first.is_none() {
                        first = Some(payload);
                    } else {
                        crate::defect::retire_panic_payload(payload);
                    }
                }
            }
            // A normal broadcast preserves its first diagnostic for the caller,
            // after every listener has had a wake attempt. Cleanup during an
            // existing unwind must preserve that primary panic instead.
            if let Some(payload) = first {
                std::panic::resume_unwind(payload);
            }
        }
    }
    impl Registration {
        /// Clear notification state before reusing the admitted listener.
        pub(crate) fn reset(&self) {
            let closed = self.state.closed.lock();
            self.listener.notified.store(false, Ordering::Release);
            drop(closed);
        }
        /// Advance the admitted future or notification and preserve its retained backing until completion or withdrawal.
        pub(crate) fn poll(&self, cx: &Context<'_>) -> Poll<()> {
            self.listener.waker.register(cx.waker());
            let closed = self.state.closed.lock();
            let result = if *closed || self.listener.notified.load(Ordering::Acquire) {
                Poll::Ready(())
            } else {
                Poll::Pending
            };
            drop(closed);
            result
        }
    }
    impl Drop for Registration {
        /// Release this capability’s ownership, completing its guarded retirement before backing can be reused.
        fn drop(&mut self) {
            crate::defect::drop_observer_waker(self.listener.waker.take());
        }
    }

    #[cfg(test)]
    /// Tests exercising finite allocator provenance and lifecycle invariants.
    mod tests {
        use super::*;
        use crate::memory::{MemoryPlan, Partition};
        use std::sync::{Arc, atomic::AtomicUsize};
        use std::task::{Wake, Waker};

        /// Test waker recording wake count and optionally panicking during notification.
        struct Observer {
            /// Atomic count of observed allocation or checkout attempts.
            calls: AtomicUsize,
            /// Whether the test observer deliberately panics from its callback.
            panic: Option<&'static str>,
        }
        impl Wake for Observer {
            /// Record or deliberately panic from a test notification callback.
            fn wake(self: Arc<Self>) {
                self.calls.fetch_add(1, Ordering::Relaxed);
                if let Some(message) = self.panic {
                    std::panic::resume_unwind(Box::new(message));
                }
            }
        }
        /// Test owner triggering notification during destructor execution.
        struct NotifyOnDrop<'a>(
            #[doc = "Typed value retained by this memory capability or diagnostic."] &'a Event,
        );
        impl Drop for NotifyOnDrop<'_> {
            /// Release this capability’s ownership, completing its guarded retirement before backing can be reused.
            fn drop(&mut self) {
                self.0.notify_all();
            }
        }

        /// Test waker whose destructor panics to exercise panic-preserving retirement.
        struct DropPanics {
            /// Shared test counter recording payload destructor calls.
            drops: Arc<AtomicUsize>,
        }
        impl Wake for DropPanics {
            /// Record or deliberately panic from a test notification callback.
            fn wake(self: Arc<Self>) {
                std::panic::resume_unwind(Box::new("unexpected observer wake"));
            }
        }
        impl Drop for DropPanics {
            /// Release this capability’s ownership, completing its guarded retirement before backing can be reused.
            fn drop(&mut self) {
                self.drops.fetch_add(1, Ordering::Relaxed);
                std::panic::resume_unwind(Box::new("observer destructor panic"));
            }
        }

        #[test]
        /// Verify that registration drop keeps primary unwind and readmits listener cell.
        fn registration_drop_keeps_primary_unwind_and_readmits_listener_cell()
        -> Result<(), MemoryError> {
            let region = RegionId::named("notification-waker-drop-panic");
            let bytes = Bytes::new(64 * 1024);
            let memory = MemoryPlan::new(
                bytes,
                &[Partition {
                    id: region,
                    capacity: bytes,
                }],
            )?
            .metadata(region)?
            .prepare()?;
            let event = Event::prepare(&memory, region, 1)?;
            let registration = event.listen()?;
            let identity = registration.listener.id();
            let drops = Arc::new(AtomicUsize::new(0));
            let primary = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                let registration = registration;
                let waker = Waker::from(Arc::new(DropPanics {
                    drops: Arc::clone(&drops),
                }));
                assert!(registration.poll(&Context::from_waker(&waker)).is_pending());
                // Leave the registration as the sole owner of the external waker.
                drop(waker);
                std::panic::resume_unwind(Box::new("primary registration unwind"));
            }));
            assert_eq!(
                primary
                    .err()
                    .and_then(|payload| payload.downcast::<&str>().ok())
                    .as_deref(),
                Some(&"primary registration unwind")
            );
            assert_eq!(drops.load(Ordering::Relaxed), 1);
            let replacement = event.listen()?;
            assert_eq!(replacement.listener.id().index, identity.index);
            assert_ne!(replacement.listener.id().generation, identity.generation);
            assert!(
                replacement
                    .poll(&Context::from_waker(Waker::noop()))
                    .is_pending()
            );
            Ok(())
        }

        #[test]
        /// Verify that broadcast preserves first panic after waking all and keeps primary unwind.
        fn broadcast_preserves_first_panic_after_waking_all_and_keeps_primary_unwind()
        -> Result<(), MemoryError> {
            let region = RegionId::named("notification-waker-panic");
            let bytes = Bytes::new(64 * 1024);
            let memory = MemoryPlan::new(
                bytes,
                &[Partition {
                    id: region,
                    capacity: bytes,
                }],
            )?
            .metadata(region)?
            .prepare()?;
            let event = Event::prepare(&memory, region, 3)?;
            let registrations = [event.listen()?, event.listen()?, event.listen()?];
            let observers = [Some("first wake"), Some("second wake"), None].map(|panic| {
                Arc::new(Observer {
                    calls: AtomicUsize::new(0),
                    panic,
                })
            });
            let register = || {
                for (registration, observer) in registrations.iter().zip(&observers) {
                    registration.reset();
                    let waker = Waker::from(Arc::clone(observer));
                    assert!(registration.poll(&Context::from_waker(&waker)).is_pending());
                }
            };
            register();
            let first =
                std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| event.notify_all()));
            assert_eq!(
                first
                    .err()
                    .and_then(|payload| payload.downcast::<&str>().ok())
                    .as_deref(),
                Some(&"first wake")
            );
            for (registration, observer) in registrations.iter().zip(&observers) {
                assert_eq!(observer.calls.load(Ordering::Relaxed), 1);
                assert!(
                    registration
                        .poll(&Context::from_waker(Waker::noop()))
                        .is_ready()
                );
            }

            register();
            let primary = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                let _notify = NotifyOnDrop(&event);
                std::panic::resume_unwind(Box::new("primary unwind"));
            }));
            assert_eq!(
                primary
                    .err()
                    .and_then(|payload| payload.downcast::<&str>().ok())
                    .as_deref(),
                Some(&"primary unwind")
            );
            for (registration, observer) in registrations.iter().zip(&observers) {
                assert_eq!(observer.calls.load(Ordering::Relaxed), 2);
                assert!(
                    registration
                        .poll(&Context::from_waker(Waker::noop()))
                        .is_ready()
                );
            }
            Ok(())
        }
    }
}

#[cfg(test)]
/// Tests of pool generation, checkout accounting, and payload retirement.
mod ownership_tests;

#[cfg(test)]
/// Tests verifying complete slot destruction after startup failure or panic.
mod payload_retirement_tests {
    use super::*;
    use crate::memory::{MemoryPlan, Partition};
    use std::cell::Cell;

    /// Test payload recording its value and number or order of destruction calls.
    struct Payload<'a> {
        /// Constructor-checked region or slot identity retained for indexed access.
        index: usize,
        /// Whether this slot was permanently retired or its deferred notification should run.
        retired: &'a Cell<usize>,
    }
    impl Drop for Payload<'_> {
        /// Release this capability’s ownership, completing its guarded retirement before backing can be reused.
        fn drop(&mut self) {
            self.retired.set(self.retired.get() * 10 + self.index + 1);
            match self.index {
                0 => std::panic::resume_unwind(Box::new("first payload panic")),
                1 => std::panic::resume_unwind(Box::new("second payload panic")),
                _ => {}
            }
        }
    }

    #[test]
    /// Verify that pool and partial startup retire all payloads without replacing primary panic.
    fn pool_and_partial_startup_retire_all_payloads_without_replacing_primary_panic()
    -> Result<(), MemoryError> {
        let region = RegionId::named("pool-payload-unwind");
        let bytes = Bytes::new(16 * 1024);
        let memory = MemoryPlan::new(
            bytes,
            &[Partition {
                id: region,
                capacity: bytes,
            }],
        )?
        .metadata(region)?
        .alignment(Layout::new::<Payload<'_>>().align())?
        .prepare()?;
        let before = memory.usage(region)?.active_backing;
        for startup_failure in [false, true] {
            let retired = Cell::new(0);
            let outcome = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                let pool = memory.slots(region, if startup_failure { 4 } else { 3 }, |index| {
                    if index == 3 {
                        std::panic::resume_unwind(Box::new("startup primary panic"));
                    }
                    Ok(Payload {
                        index,
                        retired: &retired,
                    })
                })?;
                drop(pool);
                Ok::<_, MemoryError>(())
            }));
            let expected = if startup_failure {
                "startup primary panic"
            } else {
                "first payload panic"
            };
            assert_eq!(
                outcome
                    .err()
                    .and_then(|payload| payload.downcast::<&str>().ok())
                    .as_deref(),
                Some(&expected)
            );
            assert_eq!(retired.get(), 123);
            assert_eq!(memory.usage(region)?.active_backing, before);
        }
        Ok(())
    }
}
