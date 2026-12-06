//! Physical native-allocation ownership and its fallible domain boundary.
use std::alloc::Layout;
use std::ptr::NonNull;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
/// Typed refusal from a native allocation domain without a fallback allocator.
pub enum NativeRefusal {
    /// The domain no longer admits allocations.
    Closed,
    /// No physical allocation cell is available.
    Capacity,
    /// The requested size or alignment is unsupported.
    Layout,
    /// The backing owner cannot admit another retention.
    OwnerLimit,
    /// A conflicting domain operation prevents admission.
    Busy,
    /// Actual backing storage acquisition failed.
    Backing,
    /// The domain cannot satisfy this allocation contract.
    Unsupported,
}

/// One exclusive initialized-byte allocation.
///
/// The owner callback retains the entire backing and its metadata until
/// physical retirement; no detached pointer is returned by a safe API.
/// Container integrations must keep this object until their values and queued
/// destruction descendants have finished.
pub struct NativeAllocation {
    /// Non-null pointer into backing retained by this ownership capability.
    pointer: NonNull<u8>,
    /// Checked size and alignment used for matching payload placement and deallocation.
    layout: Layout,
    /// Retained ownership capability keeping control and backing live.
    owner: NonNull<()>,
    /// Type-specific final release callback paired with the original owner.
    release: unsafe fn(NonNull<()>),
}
// SAFETY: from_owned_raw requires exclusive transferable payload storage and a
// thread-safe owner/release protocol. Shared access exposes only immutable bytes.
unsafe impl Send for NativeAllocation {}
unsafe impl Sync for NativeAllocation {}
impl NativeAllocation {
    /// # Safety
    /// pointer must denote exclusive, initialized storage for layout, valid until
    /// release(owner), with no other mutable aliases. owner must be an actual
    /// retained backing owner, not a copied identity/count. release is called
    /// exactly once, on any thread, and must defer physical reuse past queued
    /// payload descendants. Neither pointer nor owner may require a caller borrow.
    pub unsafe fn from_owned_raw(
        pointer: NonNull<u8>,
        layout: Layout,
        owner: NonNull<()>,
        release: unsafe fn(NonNull<()>),
    ) -> Self {
        Self {
            pointer,
            layout,
            owner,
            release,
        }
    }
    #[must_use]
    /// Return the size and alignment of this owned allocation.
    pub const fn layout(&self) -> Layout {
        self.layout
    }
    /// Raw address for a container's private typed initialization. It does not
    /// transfer ownership or permit access after this allocation is released.
    #[must_use]
    pub const fn pointer(&self) -> NonNull<u8> {
        self.pointer
    }
    #[must_use]
    /// Borrow all initialized bytes while retaining allocation ownership.
    pub const fn as_slice(&self) -> &[u8] {
        // SAFETY: initialized exclusive allocation, borrowed through live owner.
        unsafe { std::slice::from_raw_parts(self.pointer.as_ptr(), self.layout.size()) }
    }
    /// Mutably borrow all initialized bytes through the exclusive allocation owner.
    pub const fn as_mut_slice(&mut self) -> &mut [u8] {
        // SAFETY: unique allocation borrow; no mutable alias can escape it.
        unsafe { std::slice::from_raw_parts_mut(self.pointer.as_ptr(), self.layout.size()) }
    }
}
impl Drop for NativeAllocation {
    /// Release this capability’s ownership, completing its guarded retirement before backing can be reused.
    fn drop(&mut self) {
        unsafe { (self.release)(self.owner) }
    }
}

/// A fallible physical checkout before native construction. Ordinary native
/// allocations do not automatically become domain-owned by creating this trait.
/// # Safety
/// Each success must supply unique actual backing covering layout/alignment and
/// all allocation metadata, without fallback. Implementations must distinguish
/// closed/capacity/layout failure and keep accepted allocations valid after close.
pub unsafe trait NativeDomain: Send + Sync {
    ///
    /// # Errors
    /// Returns the actual closed, capacity, layout, busy, or backing refusal without falling back to another allocation domain.
    fn try_allocate(&self, layout: Layout) -> Result<NativeAllocation, NativeRefusal>;
}
