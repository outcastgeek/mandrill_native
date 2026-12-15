//! Process-lifetime adapter for unavoidable Rust global allocation calls.
use super::{
    Bytes, Memory, MemoryError, MemoryPlan, MemoryPolicy, Partition, RegionAllocator, RegionId,
};
use std::alloc::{Allocator, GlobalAlloc, Layout};
use std::cell::UnsafeCell;
use std::mem::MaybeUninit;
use std::ptr::{self, NonNull};
use std::sync::atomic::{AtomicU8, AtomicUsize, Ordering};

/// Region identity used by the global process allocator.
const PROCESS_ROOT: RegionId = RegionId::named("program.process");
/// Allocator state before any process region has been claimed.
const STATE_INACTIVE: u8 = 0;
/// Allocator state while one caller holds the exclusive activation claim.
const STATE_ACTIVATING: u8 = 1;
/// Allocator state once the sealed process region has been published.
const STATE_ACTIVE: u8 = 2;
/// Allocator state after automatic startup process-root preparation failed permanently.
const STATE_FAILED: u8 = 3;
/// Static bootstrap state before first allocation triggers initialization.
const BOOTSTRAP_UNINITIALIZED: u8 = 0;
/// Static bootstrap state while one caller initializes the borrowed region.
const BOOTSTRAP_INITIALIZING: u8 = 1;
/// Static bootstrap state once initialization has published or permanently refused.
const BOOTSTRAP_READY: u8 = 2;

/// Query the host operating system's virtual-memory page alignment without allocating.
#[cfg(unix)]
fn os_page_alignment() -> Result<usize, MemoryError> {
    unsafe extern "C" {
        /// POSIX/BSD query returning the host system's memory page size in bytes.
        fn getpagesize() -> std::ffi::c_int;
    }
    // SAFETY: `getpagesize` is an allocation-free, thread-safe OS query taking no arguments.
    let size = unsafe { getpagesize() };
    usize::try_from(size)
        .ok()
        .filter(|value| value.is_power_of_two())
        .ok_or(MemoryError::InvalidLayout)
}

/// Fallback host alignment on non-Unix targets without a page-size syscall binding.
#[cfg(not(unix))]
const fn os_page_alignment() -> Result<usize, MemoryError> {
    Ok(std::mem::align_of::<usize>())
}

/// Activation is one-way. Independent composition roots must share the installed
/// memory owner rather than replacing it while global pointers remain live.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ProgramAllocatorError {
    /// The process allocator was already activated and cannot be replaced.
    AlreadyActivated,
    /// Preparing or retaining the selected process region failed.
    Memory(#[doc = "Original typed refusal retained by this failure."] MemoryError),
}

impl std::fmt::Display for ProgramAllocatorError {
    /// Format the retained memory error or ownership value through its typed representation.
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::AlreadyActivated => formatter.write_str("program allocator already activated"),
            Self::Memory(error) => std::fmt::Display::fmt(error, formatter),
        }
    }
}
impl std::error::Error for ProgramAllocatorError {}

/// Allocation-free global-interface counters.
///
/// Fields are sampled separately; concurrent callers can advance them during a
/// snapshot. Region usage additionally accounts for headers/padding and
/// explicit allocator clients.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct ProgramAllocatorUsage {
    /// `alloc/alloc_zeroed` calls and valid realloc replacement attempts. Invalid
    /// realloc sizes are rejected before making an allocation attempt.
    /// Allocation attempts attributed to this permanent owner.
    pub allocation_calls: usize,
    /// Number of allocation attempts refused by their selected backing owner.
    pub refused_calls: usize,
    /// Number of deallocation calls observed through the global interface.
    pub deallocation_calls: usize,
    /// Requested payload bytes still live through the global interface.
    pub live_payload: Bytes,
    /// Largest observed total of live requested payload bytes.
    pub high_water_payload: Bytes,
    /// Full static bootstrap object, including its control bytes and padding.
    pub bootstrap_reserved: Bytes,
    /// Selected process partition allowance (part of R's root backing).
    pub process_reserved: Bytes,
    /// Traffic attributed to the permanent static bootstrap owner.
    pub bootstrap: ProgramAllocatorTraffic,
    /// Traffic attributed to the activated process region owner.
    pub process: ProgramAllocatorTraffic,
}

/// Global-interface payload traffic attributed to its permanent memory owner.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct ProgramAllocatorTraffic {
    /// Allocation attempts attributed to this permanent owner.
    pub allocation_calls: usize,
    /// Number of allocation attempts refused by their selected backing owner.
    pub refused_calls: usize,
    /// Requested payload bytes still live through the global interface.
    pub live_payload: Bytes,
}
/// Atomic allocation calls, refusals, and live-byte counters for one allocator provenance domain.
struct Traffic {
    /// Atomic count of observed allocation or checkout attempts.
    calls: AtomicUsize,
    /// Atomic count of allocation or checkout refusal observations.
    refusals: AtomicUsize,
    /// Currently live allocation or slot ownership count.
    live: AtomicUsize,
}
impl Traffic {
    /// Initialize zeroed allocator traffic counters or the selected bounded buffer state.
    const fn new() -> Self {
        Self {
            calls: AtomicUsize::new(0),
            refusals: AtomicUsize::new(0),
            live: AtomicUsize::new(0),
        }
    }
    /// Read the atomic traffic counters for one allocator provenance domain.
    fn snapshot(&self) -> ProgramAllocatorTraffic {
        ProgramAllocatorTraffic {
            allocation_calls: self.calls.load(Ordering::Relaxed),
            refused_calls: self.refusals.load(Ordering::Relaxed),
            live_payload: Bytes::new(self.live.load(Ordering::Relaxed)),
        }
    }
}

/// Global allocator implementation; the final binary selects `#[global_allocator]`.
///
/// Activation retains a sealed bounded region forever, keeping its backing alive
/// through late destructors. No allocation ever falls back to System. Before
/// activation, requests use the optional bounded bootstrap or return null.
/// Harnesses without an owned entry point can select a fixed process root before
/// their first allocation. After activation, exhaustion returns null even when
/// bootstrap space remains free.
///
/// The configured whole-program budget must include the main backing plus
/// `size_of::<Self>()` and the complete optional `StaticBootstrap<N>` (including
/// metadata and padding). Select those capacities before main, so early requests
/// cannot exceed a subsequently selected, smaller budget. OS stacks/private heaps
/// are outside this allocator's accounting.
pub struct ProgramAllocator {
    /// Mutable allocator, pool, or run state protected by the corresponding gate.
    state: AtomicU8,
    /// Currently live allocation or slot ownership count.
    active: UnsafeCell<Option<RegionAllocator<'static>>>,
    /// Optional finite allocator serving requests before process-root activation.
    bootstrap: Option<&'static dyn Bootstrap>,
    /// Optional total budget used for exactly-once first-allocation process activation.
    startup_budget: Option<Bytes>,
    /// Optional explicit alignment for first-allocation process activation; `None` queries OS page alignment.
    startup_alignment: Option<usize>,
    /// Atomic count of observed allocation or checkout attempts.
    calls: AtomicUsize,
    /// Atomic count of allocation or checkout refusal observations.
    refusals: AtomicUsize,
    /// Number of matching global deallocations observed by this allocator.
    frees: AtomicUsize,
    /// Currently live allocation or slot ownership count.
    live: AtomicUsize,
    /// Maximum simultaneously live backing or physical slots observed.
    high_water: AtomicUsize,
    /// Allocation counters for pointers originating in bootstrap storage.
    bootstrap_traffic: Traffic,
    /// Allocation counters for pointers originating in the activated process region.
    process_traffic: Traffic,
}
// SAFETY: active is written once under the state CAS and published with Release;
// readers use Acquire. It is never replaced or dropped during process lifetime.
unsafe impl Sync for ProgramAllocator {}
impl ProgramAllocator {
    #[must_use]
    /// Construct an inactive allocator without bootstrap or automatic process backing.
    pub const fn new() -> Self {
        Self::configured(None, None, None)
    }

    #[must_use]
    /// Configure bounded startup backing used before the process region is activated.
    pub const fn with_bootstrap<const N: usize>(bootstrap: &'static StaticBootstrap<N>) -> Self {
        Self::configured(Some(bootstrap), None, None)
    }

    /// Select a fixed total before a harness or other framework owns startup.
    /// The first global allocation prepares the root using the host OS page
    /// alignment without using this adapter. A rejected root is permanent and
    /// all allocation requests then return null.
    #[must_use]
    pub const fn with_process_root(total: Bytes) -> Self {
        Self::configured(None, Some(total), None)
    }

    /// Select a fixed total and explicit alignment before a harness or other
    /// framework owns startup. The first global allocation prepares the root
    /// without using this adapter. A rejected root is permanent and all
    /// allocation requests then return null.
    #[must_use]
    pub const fn with_process_root_aligned(total: Bytes, alignment: usize) -> Self {
        Self::configured(None, Some(total), Some(alignment))
    }

    /// Construct inactive allocator state with the selected bootstrap source and optional first-allocation root budget.
    const fn configured(
        bootstrap: Option<&'static dyn Bootstrap>,
        startup_budget: Option<Bytes>,
        startup_alignment: Option<usize>,
    ) -> Self {
        Self {
            state: AtomicU8::new(STATE_INACTIVE),
            active: UnsafeCell::new(None),
            bootstrap,
            startup_budget,
            startup_alignment,
            calls: AtomicUsize::new(0),
            refusals: AtomicUsize::new(0),
            frees: AtomicUsize::new(0),
            live: AtomicUsize::new(0),
            high_water: AtomicUsize::new(0),
            bootstrap_traffic: Traffic::new(),
            process_traffic: Traffic::new(),
        }
    }

    /// Claim exactly-once process-root activation, publishing the allocator or permanent refusal before other callers proceed.
    fn start_on_first_allocation(&self, total: Bytes) {
        if self
            .state
            .compare_exchange(
                STATE_INACTIVE,
                STATE_ACTIVATING,
                Ordering::Acquire,
                Ordering::Acquire,
            )
            .is_ok()
        {
            let alignment = self.startup_alignment.map_or_else(os_page_alignment, Ok);
            match alignment
                .and_then(|align| self.prepare_process_root(total, align))
                .and_then(|root| root.allocator(PROCESS_ROOT))
            {
                Ok(allocator) => {
                    // SAFETY: this thread owns the exclusive activation claim.
                    unsafe { self.publish(allocator) };
                }
                Err(_) => self.state.store(STATE_FAILED, Ordering::Release),
            }
            return;
        }
        while self.state.load(Ordering::Acquire) == STATE_ACTIVATING {
            std::hint::spin_loop();
        }
    }
    /// Prepare a process-only root within a total that includes the static adapter
    /// and its bootstrap, using the host OS page alignment. The sealed region
    /// stays available for late global frees after the returned composition-root
    /// handle is dropped.
    ///
    /// # Errors
    /// Returns actual root-memory preparation or activation failure, including insufficient total budget, unsupported policy, or a prior activation.
    pub fn activate_process_root(
        &'static self,
        total: Bytes,
    ) -> Result<Memory<'static>, ProgramAllocatorError> {
        let alignment = os_page_alignment().map_err(ProgramAllocatorError::Memory)?;
        self.activate_process_root_aligned(total, alignment)
    }

    /// Prepare a process-only root with a consumer-selected alignment within a
    /// total that includes the static adapter and its bootstrap. The sealed
    /// region stays available for late global frees after the returned
    /// composition-root handle is dropped.
    ///
    /// # Errors
    /// Returns actual root-memory preparation or activation failure, including invalid alignment, insufficient total budget, unsupported policy, or a prior activation.
    pub fn activate_process_root_aligned(
        &'static self,
        total: Bytes,
        alignment: usize,
    ) -> Result<Memory<'static>, ProgramAllocatorError> {
        let root = self
            .prepare_process_root(total, alignment)
            .map_err(ProgramAllocatorError::Memory)?;
        self.activate(&root, PROCESS_ROOT)?;
        Ok(root)
    }

    /// Subtract static adapter and bootstrap demand, then prepare a bounded process region within the remaining total.
    fn prepare_process_root(
        &self,
        total: Bytes,
        alignment: usize,
    ) -> Result<Memory<'static>, MemoryError> {
        let static_bytes = Bytes::new(std::mem::size_of::<Self>()).checked_add(Bytes::new(
            self.bootstrap.map_or(0, Bootstrap::storage_bytes),
        ))?;
        let backing = Bytes::new(total.get().checked_sub(static_bytes.get()).ok_or(
            MemoryError::BudgetExceeded {
                required: static_bytes,
                available: total,
            },
        )?);
        let partitions = [Partition {
            id: PROCESS_ROOT,
            capacity: backing,
        }];
        let plan = MemoryPlan::new(backing, &partitions)?
            .policy(MemoryPolicy::BoundedAllocation)
            .alignment(alignment)?
            .metadata(PROCESS_ROOT)?;
        let control = super::storage::align_up(
            plan.control_layout_in::<std::alloc::System>()?.size(),
            alignment,
        )?;
        let required = static_bytes.checked_add(Bytes::new(control))?.checked_add(
            RegionAllocator::fresh_partition_capacity(Layout::new::<u8>())?,
        )?;
        if total < required {
            return Err(MemoryError::BudgetExceeded {
                required,
                available: total,
            });
        }
        Ok(plan.prepare()?.seal())
    }

    /// Obtain an execution allocator from the exact memory capability held by R.
    /// `PreparedReuse` and unsealed/preparation handles cannot bypass sealing.
    /// Concurrent activation has exactly one winner; failure leaves the installed
    /// owner unchanged. No allocation is needed to activate.
    ///
    /// # Errors
    /// Returns selected region, execution-policy, or ownership refusal, or `ProgramAllocatorError::AlreadyActivated` if activation was already claimed.
    pub fn activate(
        &'static self,
        memory: &Memory<'static>,
        region: RegionId,
    ) -> Result<(), ProgramAllocatorError> {
        let allocator = memory
            .allocator(region)
            .map_err(ProgramAllocatorError::Memory)?;
        self.state
            .compare_exchange(
                STATE_INACTIVE,
                STATE_ACTIVATING,
                Ordering::Acquire,
                Ordering::Relaxed,
            )
            .map_err(|_| ProgramAllocatorError::AlreadyActivated)?;
        // SAFETY: this thread owns the exclusive activation claim.
        unsafe { self.publish(allocator) };
        Ok(())
    }

    /// Requires exclusive ownership of the activation claim.
    unsafe fn publish(&self, allocator: RegionAllocator<'static>) {
        // SAFETY: no reader accesses active until the release publication.
        unsafe { *self.active.get() = Some(allocator) };
        self.state.store(STATE_ACTIVE, Ordering::Release);
    }
    /// Borrow the immutable, permanently retained execution allocator. Callers
    /// may carry this explicit capability in R for fallible allocator-aware
    /// controls; obtaining it does not select ambient storage inside an Effect.
    #[must_use]
    pub fn active_region_allocator(&'static self) -> Option<&'static RegionAllocator<'static>> {
        self.active()
    }

    /// Supported alignment of the permanently installed process region. None
    /// means activation has not completed; bootstrap capability is separate.
    #[must_use]
    pub fn active_alignment(&self) -> Option<usize> {
        self.active()
            .map(|allocator| allocator.shared.report().alignment)
    }
    #[must_use]
    /// Sample allocation traffic and the selected permanent backing allowances.
    pub fn usage(&self) -> ProgramAllocatorUsage {
        ProgramAllocatorUsage {
            allocation_calls: self.calls.load(Ordering::Relaxed),
            refused_calls: self.refusals.load(Ordering::Relaxed),
            deallocation_calls: self.frees.load(Ordering::Relaxed),
            live_payload: Bytes::new(self.live.load(Ordering::Relaxed)),
            high_water_payload: Bytes::new(self.high_water.load(Ordering::Relaxed)),
            bootstrap_reserved: Bytes::new(self.bootstrap.map_or(0, Bootstrap::storage_bytes)),
            process_reserved: self
                .active()
                .and_then(|a| a.shared.usage(a.index))
                .map_or(Bytes::new(0), |u| u.reserved),
            bootstrap: self.bootstrap_traffic.snapshot(),
            process: self.process_traffic.snapshot(),
        }
    }
    /// Borrow the activated process allocator only after its publication state is visible.
    fn active(&self) -> Option<&RegionAllocator<'static>> {
        if self.state.load(Ordering::Acquire) != STATE_ACTIVE {
            return None;
        }
        // SAFETY: published once and immutable thereafter; borrow retains self.
        unsafe { (&*self.active.get()).as_ref() }
    }
}
impl Default for ProgramAllocator {
    /// Construct the allocator with its default inactive startup configuration.
    fn default() -> Self {
        Self::new()
    }
}

// SAFETY: the selected region and bootstrap serialize their own free lists and
// provide disjoint aligned allocations. Selection uses permanent pointer
// provenance, never the thread or current activation phase. Methods neither
// allocate bookkeeping nor format diagnostics nor unwind.
unsafe impl GlobalAlloc for ProgramAllocator {
    /// Allocate through the selected bootstrap or activated process domain and update provenance counters.
    ///
    /// # Safety
    /// The layout must satisfy GlobalAlloc’s validity requirements and the returned allocation must follow its ownership contract.
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        increment(&self.calls);
        if let Some(total) = self.startup_budget
            && matches!(
                self.state.load(Ordering::Acquire),
                STATE_INACTIVE | STATE_ACTIVATING
            )
        {
            self.start_on_first_allocation(total);
        }
        let (pointer, traffic) = self.active().map_or_else(
            || {
                if self.startup_budget.is_some() {
                    (ptr::null_mut(), &self.process_traffic)
                } else {
                    (
                        self.bootstrap
                            .map_or(ptr::null_mut(), |b| b.allocate(layout)),
                        &self.bootstrap_traffic,
                    )
                }
            },
            |active| {
                (
                    active
                        .allocate(layout)
                        .map_or(ptr::null_mut(), |p| p.cast::<u8>().as_ptr()),
                    &self.process_traffic,
                )
            },
        );
        increment(&traffic.calls);
        if pointer.is_null() {
            increment(&self.refusals);
            increment(&traffic.refusals);
        } else {
            // Simultaneously live payloads fit in the disjoint backing ranges.
            let live = self.live.fetch_add(layout.size(), Ordering::Relaxed) + layout.size();
            self.high_water.fetch_max(live, Ordering::Relaxed);
            traffic.live.fetch_add(layout.size(), Ordering::Relaxed);
        }
        pointer
    }

    /// Allocate through the same provenance-aware route and zero the accepted payload.
    ///
    /// # Safety
    /// The layout must satisfy GlobalAlloc’s validity requirements; accepted backing must be returned through the matching allocator.
    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
        // SAFETY: forwarding the caller's valid layout.
        let pointer = unsafe { self.alloc(layout) };
        if !pointer.is_null() {
            // SAFETY: newly allocated exclusive payload is at least layout.size.
            unsafe { pointer.write_bytes(0, layout.size()) };
        }
        pointer
    }
    /// Route deallocation by the pointer’s original bootstrap or process provenance.
    ///
    /// # Safety
    /// The pointer must be a live allocation from this allocator with the original layout and no remaining client accesses.
    unsafe fn dealloc(&self, pointer: *mut u8, layout: Layout) {
        increment(&self.frees);
        self.live.fetch_sub(layout.size(), Ordering::Relaxed);
        if let Some(bootstrap) = self.bootstrap
            && bootstrap.contains(pointer)
        {
            self.bootstrap_traffic
                .live
                .fetch_sub(layout.size(), Ordering::Relaxed);
            // SAFETY: pointer is a bootstrap allocation with matching layout.
            unsafe { bootstrap.deallocate(pointer, layout) };
            return;
        }
        if let Some(active) = self.active() {
            self.process_traffic
                .live
                .fetch_sub(layout.size(), Ordering::Relaxed);
            // SAFETY: all remaining live pointers came from the immutable active
            // region. GlobalAlloc caller guarantees a live matching allocation.
            unsafe { active.deallocate(NonNull::new_unchecked(pointer), layout) };
        }
    }
    /// Resize through process or bootstrap provenance without freeing the original allocation on refusal.
    ///
    /// # Safety
    /// The pointer and layout must identify a live allocation from this allocator and `new_size` must satisfy `GlobalAlloc`’s requirements.
    unsafe fn realloc(&self, pointer: *mut u8, layout: Layout, new_size: usize) -> *mut u8 {
        let Ok(new_layout) = Layout::from_size_align(new_size, layout.align()) else {
            return ptr::null_mut();
        };
        if new_size == 0 {
            return ptr::null_mut();
        }
        // SAFETY: valid nonzero layout. Allocation failure leaves original live.
        let replacement = unsafe { self.alloc(new_layout) };
        if !replacement.is_null() {
            // SAFETY: two disjoint live blocks with the stated minimum sizes.
            unsafe {
                ptr::copy_nonoverlapping(pointer, replacement, layout.size().min(new_size));
                self.dealloc(pointer, layout);
            }
        }
        replacement
    }
}

/// Increment allocator traffic accounting with saturation on overflow.
fn increment(counter: &AtomicUsize) {
    let _ = counter.try_update(Ordering::Relaxed, Ordering::Relaxed, |count| {
        Some(count.saturating_add(1))
    });
}

/// Private provenance interface for allocations made before process-root activation.
trait Bootstrap: Sync {
    /// Calculate the fixed physical backing required by this bootstrap or listener configuration.
    fn storage_bytes(&self) -> usize;
    /// Allocate from the selected region or bootstrap domain while preserving its layout and lifecycle admission rules.
    fn allocate(&'static self, layout: Layout) -> *mut u8;
    /// Check whether the pointer belongs to the bootstrap storage for allocation-provenance routing.
    fn contains(&self, pointer: *mut u8) -> bool;
    /// Return the matching live allocation to its original allocator and update physical backing accounting.
    ///
    /// # Safety
    /// The pointer and layout must describe a live allocation from this exact region or allocator; it must no longer be accessed and must be returned exactly once.
    unsafe fn deallocate(&'static self, pointer: *mut u8, layout: Layout);
}

/// Caller-selected static startup capacity.
///
/// Its complete object size belongs to the configured program budget, including
/// control storage and alignment loss. Lazy initialization uses only these
/// bytes and never calls the global heap. Early allocations remain owned here
/// after activation and can be freed from any thread. Unsupported alignment
/// (exceeding the configured alignment or host OS page alignment), undersized
/// backing, or exhaustion returns null. This capability intentionally exposes
/// no reusable mutable slice.
pub struct StaticBootstrap<const N: usize> {
    /// One-way initialization state (`BOOTSTRAP_UNINITIALIZED` -> `BOOTSTRAP_INITIALIZING` -> `BOOTSTRAP_READY`).
    state: AtomicU8,
    /// Optional explicit alignment; `None` queries the host OS page alignment on initialization.
    alignment: Option<usize>,
    /// Original allocator retained for matching final deallocation.
    allocator: UnsafeCell<Option<RegionAllocator<'static>>>,
    /// Retained byte backing charged to the selected memory region.
    bytes: UnsafeCell<[MaybeUninit<u8>; N]>,
}
// SAFETY: `allocator` is written once under the `BOOTSTRAP_UNINITIALIZED -> BOOTSTRAP_INITIALIZING`
// `state` CAS and published with Release (`BOOTSTRAP_READY`); readers use Acquire. `bytes` is
// exclusively handed to borrowed storage once during initialization, then accessed through its
// synchronized `RegionAllocator`.
unsafe impl<const N: usize> Sync for StaticBootstrap<N> {}
impl<const N: usize> StaticBootstrap<N> {
    #[must_use]
    /// Create the fixed static bootstrap block using the host OS page alignment.
    pub const fn new() -> Self {
        Self::configured(None)
    }

    #[must_use]
    /// Create the fixed static bootstrap block with a consumer-selected alignment.
    pub const fn with_alignment(alignment: usize) -> Self {
        Self::configured(Some(alignment))
    }

    /// Construct an uninitialized static bootstrap block with the selected alignment mode.
    const fn configured(alignment: Option<usize>) -> Self {
        Self {
            state: AtomicU8::new(BOOTSTRAP_UNINITIALIZED),
            alignment,
            allocator: UnsafeCell::new(None),
            bytes: UnsafeCell::new([MaybeUninit::uninit(); N]),
        }
    }
    /// Return the published bootstrap allocator, initializing it once on first use.
    fn allocator(&'static self) -> Option<&'static RegionAllocator<'static>> {
        if self.state.load(Ordering::Acquire) != BOOTSTRAP_READY {
            self.initialize();
        }
        // SAFETY: `BOOTSTRAP_READY` is published with Release after writing
        // `allocator` once; it remains immutable for the process lifetime.
        unsafe { (&*self.allocator.get()).as_ref() }
    }
    /// Initialize the selected startup backing once before publishing the allocator capability.
    fn initialize(&'static self) {
        if self
            .state
            .compare_exchange(
                BOOTSTRAP_UNINITIALIZED,
                BOOTSTRAP_INITIALIZING,
                Ordering::Acquire,
                Ordering::Acquire,
            )
            .is_ok()
        {
            // SAFETY: this thread holds the exclusive initialization claim;
            // no reader accesses `allocator` or `bytes` until `BOOTSTRAP_READY`.
            unsafe {
                let region = RegionId(0);
                let partitions = [Partition {
                    id: region,
                    capacity: Bytes::new(N),
                }];
                let alignment = self.alignment.map_or_else(os_page_alignment, Ok);
                let prepared = alignment.and_then(|align| {
                    MemoryPlan::new(Bytes::new(N), &partitions)
                        .and_then(|plan| {
                            plan.policy(MemoryPolicy::BoundedAllocation)
                                .alignment(align)
                        })
                        .and_then(|plan| plan.metadata(region))
                        .and_then(|plan| plan.prepare_borrowed(&mut *self.bytes.get()))
                });
                if let Ok(prepared) = prepared {
                    *self.allocator.get() = prepared.seal().allocator(region).ok();
                }
            }
            self.state.store(BOOTSTRAP_READY, Ordering::Release);
            return;
        }
        while self.state.load(Ordering::Acquire) == BOOTSTRAP_INITIALIZING {
            std::hint::spin_loop();
        }
    }
}
impl<const N: usize> Default for StaticBootstrap<N> {
    /// Construct the allocator with its default inactive startup configuration.
    fn default() -> Self {
        Self::new()
    }
}
impl<const N: usize> Bootstrap for StaticBootstrap<N> {
    /// Calculate the fixed physical backing required by this bootstrap or listener configuration.
    fn storage_bytes(&self) -> usize {
        std::mem::size_of::<Self>()
    }
    /// Allocate from the selected region or bootstrap domain while preserving its layout and lifecycle admission rules.
    fn allocate(&'static self, layout: Layout) -> *mut u8 {
        self.allocator()
            .and_then(|allocator| allocator.allocate(layout).ok())
            .map_or(ptr::null_mut(), |p| p.cast::<u8>().as_ptr())
    }
    /// Check whether the pointer belongs to the bootstrap storage for allocation-provenance routing.
    fn contains(&self, pointer: *mut u8) -> bool {
        let start = self.bytes.get().cast::<u8>().addr();
        pointer.addr().wrapping_sub(start) < N
    }
    /// Return the matching live allocation to its original allocator and update physical backing accounting.
    ///
    /// # Safety
    /// The pointer and layout must describe a live allocation from this exact region or allocator; it must no longer be accessed and must be returned exactly once.
    unsafe fn deallocate(&'static self, pointer: *mut u8, layout: Layout) {
        if self.state.load(Ordering::Acquire) != BOOTSTRAP_READY {
            return;
        }
        // SAFETY: matching pointer implies successful initialization; retained
        // allocator and bootstrap backing remain alive for the process lifetime.
        if let Some(allocator) = unsafe { (&*self.allocator.get()).as_ref() } {
            unsafe { allocator.deallocate(NonNull::new_unchecked(pointer), layout) };
        }
    }
}

#[cfg(test)]
/// Tests exercising finite allocator provenance and lifecycle invariants.
mod tests;
