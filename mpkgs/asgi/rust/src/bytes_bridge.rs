//! Zero-copy byte ownership across Mojo `AsgiPayloadSegment` and Rust `bytes::Bytes`,
//! plus regional (`asgi.bridge`) backing for leased Rust `AsgiForeignBytes` handles.

use crate::abi::{AsgiDropCtxFn, AsgiForeignBytes, AsgiMojoOwnedBytes, AsgiSlice, AsgiStatus};
use crate::memory_bridge::REGION_BRIDGE;
use bytes::Bytes;
use effect::memory::{MemoryError, PreparedMemory, RegionAllocator};
use std::alloc::{Allocator, Layout};
use std::ffi::c_void;
use std::ptr::NonNull;
use std::sync::OnceLock;

/// Regional single-owner node stored directly inside a consumer-assigned Rust partition.
#[repr(C)]
struct RegionalNode<T> {
    value: T,
    allocator: RegionAllocator<'static>,
}

/// Allocate `value` directly inside `allocator`'s disjoint partition and return an opaque handle.
///
/// # Errors
/// Returns `MemoryError::BudgetExceeded` if the target partition cannot fit `RegionalNode<T>`.
pub fn regional_into_raw<T>(
    value: T,
    allocator: RegionAllocator<'static>,
) -> Result<*mut c_void, MemoryError> {
    let layout = Layout::new::<RegionalNode<T>>();
    let block = allocator
        .allocate(layout)
        .map_err(|_| MemoryError::Exhausted {
            region: REGION_BRIDGE,
            requested: effect::memory::Bytes::new(layout.size()),
        })?;
    let ptr = block.cast::<RegionalNode<T>>();
    // SAFETY: `block` is freshly allocated with `Layout::new::<RegionalNode<T>>()`.
    unsafe {
        ptr.as_ptr().write(RegionalNode { value, allocator });
    }
    Ok(ptr.as_ptr().cast::<c_void>())
}

/// Borrow `T` from a live regional raw pointer.
///
/// # Safety
/// `raw` must have been produced by `regional_into_raw::<T>` and not yet freed.
#[must_use]
pub unsafe fn regional_as_ref<'a, T>(raw: *const c_void) -> Option<&'a T> {
    let ptr = NonNull::new(raw.cast_mut().cast::<RegionalNode<T>>())?;
    // SAFETY: caller guarantees `ptr` is live and validly initialized.
    Some(unsafe { &ptr.as_ref().value })
}

/// Consume a regional raw pointer, freeing its partition slot and returning `T`.
///
/// # Safety
/// `raw` must have been produced by `regional_into_raw::<T>`, never aliased, and freed once.
#[must_use]
pub unsafe fn regional_from_raw<T>(raw: *mut c_void) -> Option<T> {
    let ptr = NonNull::new(raw.cast::<RegionalNode<T>>())?;
    // SAFETY: caller transfers sole ownership of the initialized `RegionalNode<T>`.
    let node = unsafe { ptr.as_ptr().read() };
    let layout = Layout::new::<RegionalNode<T>>();
    // SAFETY: `ptr` was allocated from `node.allocator` with `layout`.
    unsafe {
        node.allocator.deallocate(ptr.cast::<u8>(), layout);
    }
    Some(node.value)
}

/// Zero-copy `bytes::Bytes` owner backed by Mojo's `AsgiPayloadSegment` (`RegionAllocation`).
///
/// Dropping the last `Bytes` clone invokes Mojo's `release_fn(owner_ctx)` to return the
/// slot to `AsgiPayloadSegment`.
pub struct MojoBytesOwner {
    data: *const u8,
    len: usize,
    owner_ctx: *mut c_void,
    release_fn: AsgiDropCtxFn,
}

// SAFETY: Mojo's `AsgiPayloadSegment` allocation is immutable while leased to Rust and its
// release callback returns the allocation through a thread-safe `RegionAllocator`.
unsafe impl Send for MojoBytesOwner {}
unsafe impl Sync for MojoBytesOwner {}

impl AsRef<[u8]> for MojoBytesOwner {
    fn as_ref(&self) -> &[u8] {
        if self.len == 0 {
            return &[];
        }
        // SAFETY: `MojoBytesOwner::into_bytes` verified `data` is non-null when `len > 0`
        // and the backing region allocation remains live until `Drop`.
        unsafe { core::slice::from_raw_parts(self.data, self.len) }
    }
}

impl Drop for MojoBytesOwner {
    fn drop(&mut self) {
        if !self.owner_ctx.is_null() {
            // SAFETY: caller supplied a valid release callback paired with `owner_ctx`.
            unsafe { (self.release_fn)(self.owner_ctx) };
            self.owner_ctx = core::ptr::null_mut();
        }
    }
}

/// Convert Mojo-owned zero-copy bytes into a `bytes::Bytes` with guaranteed slot reclamation.
///
/// # Errors
/// Returns `AsgiStatus::Invalid` if `len > 0` with a null `data` pointer (releasing `owner_ctx`).
pub fn mojo_owned_to_bytes(raw: AsgiMojoOwnedBytes) -> Result<Bytes, AsgiStatus> {
    let owner = MojoBytesOwner {
        data: raw.data,
        len: raw.len,
        owner_ctx: raw.owner_ctx,
        release_fn: raw.release_fn,
    };
    if owner.len == 0 {
        drop(owner);
        return Ok(Bytes::new());
    }
    if owner.data.is_null() {
        drop(owner);
        return Err(AsgiStatus::Invalid);
    }
    Ok(Bytes::from_owner(owner))
}

/// Convert a static/const byte slice from Mojo into `Bytes::from_static` (zero copy).
///
/// # Errors
/// Returns `AsgiStatus::Invalid` if `len > 0` with a null pointer.
///
/// # Safety
/// Caller guarantees `slice` points to `'static` immutable memory (e.g. Mojo `StaticString`).
pub const unsafe fn mojo_static_to_bytes(slice: AsgiSlice) -> Result<Bytes, AsgiStatus> {
    if slice.len == 0 {
        return Ok(Bytes::new());
    }
    if slice.data.is_null() {
        return Err(AsgiStatus::Invalid);
    }
    // SAFETY: caller guarantees `'static` immutable backing for `slice.len` bytes.
    let bytes: &'static [u8] = unsafe { core::slice::from_raw_parts(slice.data, slice.len) };
    Ok(Bytes::from_static(bytes))
}

/// Lease a Rust `Bytes` buffer to Mojo using a pre-resolved `asgi.bridge` `RegionAllocator`,
/// avoiding per-chunk `REGION_BRIDGE` partition lookups.
///
/// # Errors
/// Returns `AsgiStatus::MemoryBudget` if the consumer's `asgi.bridge` partition cannot fit the lease.
pub fn lease_foreign_bytes_with_allocator(
    allocator: &RegionAllocator<'static>,
    bytes: Bytes,
) -> Result<AsgiForeignBytes, AsgiStatus> {
    if bytes.is_empty() {
        return Ok(AsgiForeignBytes::empty());
    }
    let data = bytes.as_ptr();
    let len = bytes.len();
    let cloned = allocator.try_clone().map_err(AsgiStatus::from_memory)?;
    let handle = regional_into_raw(bytes, cloned).map_err(AsgiStatus::from_memory)?;
    Ok(AsgiForeignBytes {
        data,
        len,
        lease_handle: handle,
    })
}

/// Lazily cached `asgi.bridge` `RegionAllocator` handle avoiding repeated `REGION_BRIDGE`
/// lookups across streaming HTTP chunks and WebSocket frames.
pub struct BridgeAllocatorCache {
    allocator: OnceLock<RegionAllocator<'static>>,
}

impl BridgeAllocatorCache {
    #[must_use]
    pub const fn new() -> Self {
        Self {
            allocator: OnceLock::new(),
        }
    }

    /// Lease a Rust `Bytes` buffer via the cached `asgi.bridge` allocator, resolving it once on first use.
    ///
    /// # Errors
    /// Returns `AsgiStatus` if `REGION_BRIDGE` lookup fails or the partition cannot fit the lease.
    pub fn lease(
        &self,
        memory: &PreparedMemory<'static>,
        bytes: Bytes,
    ) -> Result<AsgiForeignBytes, AsgiStatus> {
        if bytes.is_empty() {
            return Ok(AsgiForeignBytes::empty());
        }
        if let Some(allocator) = self.allocator.get() {
            return lease_foreign_bytes_with_allocator(allocator, bytes);
        }
        let allocator = memory
            .allocator(REGION_BRIDGE)
            .map_err(AsgiStatus::from_memory)?;
        let _ = self.allocator.set(allocator);
        let Some(cached) = self.allocator.get() else {
            return lease_foreign_bytes(memory, bytes);
        };
        lease_foreign_bytes_with_allocator(cached, bytes)
    }
}

impl Default for BridgeAllocatorCache {
    fn default() -> Self {
        Self::new()
    }
}

/// Lease a Rust `Bytes` buffer to Mojo without copying, storing the lease handle inside `asgi.bridge`.
///
/// # Errors
/// Returns `AsgiStatus::MemoryBudget` if the consumer's `asgi.bridge` partition cannot fit the lease.
pub fn lease_foreign_bytes(
    memory: &PreparedMemory<'static>,
    bytes: Bytes,
) -> Result<AsgiForeignBytes, AsgiStatus> {
    if bytes.is_empty() {
        return Ok(AsgiForeignBytes::empty());
    }
    let data = bytes.as_ptr();
    let len = bytes.len();
    let allocator = memory
        .allocator(REGION_BRIDGE)
        .map_err(AsgiStatus::from_memory)?;
    let handle = regional_into_raw(bytes, allocator).map_err(AsgiStatus::from_memory)?;
    Ok(AsgiForeignBytes {
        data,
        len,
        lease_handle: handle,
    })
}

/// Reclaim a Rust `Bytes` previously leased to Mojo (used for zero-copy passthrough echo/ws).
///
/// # Errors
/// Returns `AsgiStatus::Invalid` if `foreign.len > 0` with a null lease handle.
///
/// # Safety
/// `foreign.lease_handle` must be a live handle returned by `lease_foreign_bytes` and not yet freed.
pub unsafe fn take_foreign_bytes(foreign: AsgiForeignBytes) -> Result<Bytes, AsgiStatus> {
    if foreign.len == 0 && foreign.lease_handle.is_null() {
        return Ok(Bytes::new());
    }
    if foreign.lease_handle.is_null() {
        return Err(AsgiStatus::Invalid);
    }
    // SAFETY: caller transfers sole ownership of the regional `Bytes` handle.
    let bytes =
        unsafe { regional_from_raw::<Bytes>(foreign.lease_handle) }.ok_or(AsgiStatus::Invalid)?;
    Ok(bytes)
}

/// Release a Rust `Bytes` lease previously handed to Mojo, returning its `asgi.bridge` slot.
///
/// # Safety
/// `lease_handle` must be null or a live handle returned by `lease_foreign_bytes` freed at most once.
pub unsafe fn release_foreign_bytes(lease_handle: *mut c_void) {
    if lease_handle.is_null() {
        return;
    }
    // SAFETY: caller releases the sole remaining handle.
    let bytes = unsafe { regional_from_raw::<Bytes>(lease_handle) };
    drop(bytes);
}
