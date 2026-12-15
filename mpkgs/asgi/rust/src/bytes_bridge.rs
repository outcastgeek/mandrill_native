//! Zero-copy byte ownership across Mojo `AsgiPayloadSegment` and Rust `bytes::Bytes`,
//! plus regional (`asgi.bridge`) backing for leased Rust `AsgiForeignBytes` handles.
//!
//! Core regional placement (`regional_into_raw`, `regional_as_ref`, `regional_as_mut`,
//! `regional_from_raw`) and Mojo-owned byte adapters (`MojoBytesOwner`,
//! `mojo_owned_to_bytes`, `mojo_static_to_bytes`) are re-exported directly from
//! `mojo_effect_bridge::allocator`.

use crate::abi::{AsgiForeignBytes, AsgiStatus};
use crate::memory_bridge::REGION_BRIDGE;
use effect::memory::{PreparedMemory, RegionAllocator};
use effect_server::native::bytes::Bytes;
use std::ffi::c_void;
use std::sync::OnceLock;

pub use mojo_effect_bridge::allocator::{
    MojoBytesOwner, mojo_owned_to_bytes, mojo_static_to_bytes, regional_as_mut, regional_as_ref,
    regional_from_raw, regional_into_raw, regional_node_layout,
};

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
    let handle =
        regional_into_raw(bytes, cloned, REGION_BRIDGE).map_err(AsgiStatus::from_memory)?;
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
    let handle =
        regional_into_raw(bytes, allocator, REGION_BRIDGE).map_err(AsgiStatus::from_memory)?;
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
