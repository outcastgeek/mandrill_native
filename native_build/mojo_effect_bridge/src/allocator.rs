//! Consumer-owned dedicated Mojo `Region[Tag]` allocator bridge (`MojoRegionAllocator`)
//! and zero-copy byte ownership utilities.
//!
//! ZERO `#[global_allocator]` lives here.

use crate::abi::{BridgeStatus, MojoAllocatorVTable, MojoOwnedBytes, MojoRegionUsage, MojoSlice};
use bytes::Bytes;
use core::fmt;
use core::mem::DropGuard;
use core::net::IpAddr;
use effect::memory::{
    Bytes as MemBytes, MemoryError, MemoryPolicy, MemoryUsage, Partition, PreparedMemory,
    RegionAllocator, RegionId, RegionalOwner,
};
use std::alloc::{AllocError, Allocator, Layout};
use std::ffi::c_void;
use std::ptr::NonNull;

/// Synchronous cleanup callback passed to `effect_drop_guard!` for `MojoAllocatorVTable`.
pub fn drop_vtable_ctx(vtable: MojoAllocatorVTable) {
    // SAFETY: caller transferred vtable ownership to this guard; drop runs once on early exit.
    unsafe { (vtable.drop_ctx)(vtable.ctx) };
}

/// Type alias for the `effect_drop_guard!`-constructed `MojoAllocatorVTable` guard.
pub type VTableGuard = DropGuard<MojoAllocatorVTable, fn(MojoAllocatorVTable)>;

/// Construct an `effect_drop_guard!` ensuring `vtable.drop_ctx` runs on early validation/setup
/// errors before `MojoRegionAllocator` takes ownership of the consumer's region vtable.
#[must_use]
pub fn vtable_drop_guard(vtable: MojoAllocatorVTable) -> VTableGuard {
    effect::effect_drop_guard! {
        value: vtable,
        cleanup: drop_vtable_ctx as fn(MojoAllocatorVTable),
    }
}

/// Thin ergonomic wrapper around `effect_drop_guard!` (`DropGuard`) for `MojoAllocatorVTable`
/// (ZERO manual `impl Drop`).
pub struct VTableDropGuard(VTableGuard);

impl VTableDropGuard {
    #[must_use]
    pub fn new(vtable: MojoAllocatorVTable) -> Self {
        Self(vtable_drop_guard(vtable))
    }

    #[must_use]
    pub fn disarm(self) -> MojoAllocatorVTable {
        DropGuard::dismiss(self.0)
    }
}

/// Maximum textual IPv6 address length including NUL (`INET6_ADDRSTRLEN`, RFC 4291).
pub const MAX_IP_ADDR_TEXT_BYTES: usize = 46;

/// Standard 64-bit FNV-1a offset basis and prime.
const FNV1A_64_OFFSET_BASIS: u64 = 0xcbf2_9ce4_8422_2325;
const FNV1A_64_PRIME: u64 = 0x0100_0000_01b3;

/// Fixed stack buffer for zero-allocation IP address formatting using `effect::memory_write!`
/// (shared across `mpkgs/asgi` and `mpkgs/effect_server_web`, ZERO `std::io` or heap `String`).
#[derive(Clone, Copy)]
pub struct StackIpBuf {
    buf: [u8; MAX_IP_ADDR_TEXT_BYTES],
    len: usize,
}

impl StackIpBuf {
    /// Format any IPv4 or IPv6 address onto the stack with zero heap allocations.
    #[must_use]
    pub fn format_ip(ip: IpAddr) -> Self {
        let mut out = Self {
            buf: [0u8; MAX_IP_ADDR_TEXT_BYTES],
            len: 0,
        };
        let _ = effect::memory_write! {
            into: out,
            format: format_args!("{ip}"),
        };
        out
    }

    #[must_use]
    pub fn as_bytes(&self) -> &[u8] {
        self.buf.get(..self.len).unwrap_or(&[])
    }

    #[must_use]
    pub fn as_str(&self) -> &str {
        core::str::from_utf8(self.as_bytes()).unwrap_or("")
    }
}

impl fmt::Write for StackIpBuf {
    fn write_str(&mut self, s: &str) -> fmt::Result {
        let src = s.as_bytes();
        let end = self.len.checked_add(src.len()).ok_or(fmt::Error)?;
        let dst = self.buf.get_mut(self.len..end).ok_or(fmt::Error)?;
        dst.copy_from_slice(src);
        self.len = end;
        Ok(())
    }
}

/// Deterministic FNV-1a 64-bit extension/hook identifier shared across all bridges.
#[must_use]
pub const fn extension_id_fnv1a(mut name: &[u8]) -> u64 {
    let mut hash: u64 = FNV1A_64_OFFSET_BASIS;
    while let Some((&byte, rest)) = name.split_first() {
        hash ^= byte as u64;
        hash = hash.wrapping_mul(FNV1A_64_PRIME);
        name = rest;
    }
    hash
}

/// Rust `Allocator` backed by a consumer-owned dedicated Mojo `Region[Tag]`.
pub struct MojoRegionAllocator {
    vtable: MojoAllocatorVTable,
}

impl MojoRegionAllocator {
    #[must_use]
    pub const fn new(vtable: MojoAllocatorVTable) -> Self {
        Self { vtable }
    }
}

// SAFETY: Mojo's `RegionAllocator` / `PreparedMemory` synchronizes metadata under
// `BlockingSpinLock` and yields disjoint aligned byte spans across threads.
#[allow(clippy::non_send_fields_in_send_ty)]
unsafe impl Send for MojoRegionAllocator {}
unsafe impl Sync for MojoRegionAllocator {}

unsafe impl Allocator for MojoRegionAllocator {
    fn allocate(&self, layout: Layout) -> Result<NonNull<[u8]>, AllocError> {
        if layout.size() == 0 {
            let align = core::num::NonZeroUsize::new(layout.align()).ok_or(AllocError)?;
            return Ok(NonNull::slice_from_raw_parts(
                NonNull::without_provenance(align),
                0,
            ));
        }
        let mut err_code: i32 = 0;
        // SAFETY: `self.vtable` was supplied by Mojo for this region's lifetime.
        let raw = unsafe {
            (self.vtable.allocate)(
                self.vtable.ctx,
                layout.size(),
                layout.align(),
                &raw mut err_code,
            )
        };
        let ptr = NonNull::new(raw).ok_or(AllocError)?;
        Ok(NonNull::slice_from_raw_parts(ptr, layout.size()))
    }

    unsafe fn deallocate(&self, ptr: NonNull<u8>, layout: Layout) {
        if layout.size() == 0 {
            return;
        }
        // SAFETY: `ptr` was allocated by `self.vtable.allocate` with `layout`.
        unsafe {
            (self.vtable.deallocate)(self.vtable.ctx, ptr.as_ptr(), layout.size(), layout.align());
        }
    }
}

impl Drop for MojoRegionAllocator {
    fn drop(&mut self) {
        // SAFETY: `drop_ctx` runs exactly once when `MojoRegionAllocator` drops.
        unsafe { (self.vtable.drop_ctx)(self.vtable.ctx) };
    }
}

/// Convert `effect::memory::MemoryUsage` into C-ABI `MojoRegionUsage`.
#[must_use]
pub const fn to_abi_usage(usage: MemoryUsage) -> MojoRegionUsage {
    MojoRegionUsage {
        capacity_bytes: usage.reserved.get(),
        active_bytes: usage.active_backing.get(),
        peak_bytes: usage.high_water_backing.get(),
        refusals: usage.rejected_allocations,
    }
}

/// Prepare a partitioned `PreparedMemory<'static>` backed strictly by the consumer's Mojo segment.
///
/// # Errors
/// Propagates layout, budget, or consumer-allocator refusal errors.
pub fn prepare_partitioned_segment(
    vtable: MojoAllocatorVTable,
    total_bytes: usize,
    alignment: usize,
    partitions: &[Partition],
    metadata_region: RegionId,
    policy: MemoryPolicy,
) -> Result<PreparedMemory<'static>, MemoryError> {
    if !alignment.is_power_of_two() || total_bytes == 0 {
        return Err(MemoryError::InvalidLayout);
    }
    effect::memory! {
        plan;
        total: MemBytes::new(total_bytes),
        partitions: partitions,
        metadata: metadata_region,
        policy: policy,
    }?
    .alignment(alignment)?
    .prepare_in(MojoRegionAllocator::new(vtable))
}

/// Compute exact minimum backing layout for a `MemoryPlan` hosted in `MojoRegionAllocator`.
///
/// # Errors
/// Propagates layout or arithmetic overflow errors from `MemoryPlan`.
pub fn plan_layout_in_mojo(
    total_bytes: usize,
    alignment: usize,
    partitions: &[Partition],
    metadata_region: RegionId,
    policy: MemoryPolicy,
) -> Result<Layout, MemoryError> {
    effect::memory! {
        plan;
        total: MemBytes::new(total_bytes),
        partitions: partitions,
        metadata: metadata_region,
        policy: policy,
    }?
    .alignment(alignment)?
    .allocation_layout_in::<MojoRegionAllocator>()
}

/// Compute exact `MemoryPlan` control-table layout inside `MojoRegionAllocator` (zero guesswork).
///
/// # Errors
/// Propagates layout or arithmetic overflow errors from `MemoryPlan`.
pub fn plan_control_layout_in_mojo(
    alignment: usize,
    partitions: &[Partition],
    metadata_region: RegionId,
    policy: MemoryPolicy,
) -> Result<Layout, MemoryError> {
    effect::memory! {
        plan;
        total: MemBytes::new(0),
        partitions: partitions,
        metadata: metadata_region,
        policy: policy,
    }?
    .alignment(alignment)?
    .control_layout_in::<MojoRegionAllocator>()
}

/// Exact worst-case regional backing bytes for one allocation of `layout` at any `BLOCK_ALIGN`-
/// aligned free-list offset, derived directly from `RegionAllocator::fresh_partition_capacity`.
///
/// # Errors
/// Propagates layout or arithmetic overflow errors.
pub fn allocation_charge(layout: Layout) -> Result<MemBytes, MemoryError> {
    if layout.size() == 0 {
        return Ok(MemBytes::new(0));
    }
    let fresh = RegionAllocator::fresh_partition_capacity(layout)?;
    let align_slack = layout
        .align()
        .saturating_sub(core::mem::align_of::<usize>());
    fresh.checked_add(MemBytes::new(align_slack))
}

/// Exact worst-case allocator header + alignment + tail padding beyond `layout.size()`,
/// derived directly from `RegionAllocator::fresh_partition_capacity`.
///
/// # Errors
/// Propagates layout or arithmetic overflow errors.
pub fn allocation_overhead(layout: Layout) -> Result<MemBytes, MemoryError> {
    if layout.size() == 0 {
        return Ok(MemBytes::new(0));
    }
    let charge = allocation_charge(layout)?;
    Ok(MemBytes::new(charge.get().saturating_sub(layout.size())))
}

/// Worst-case allocator overhead beyond payload size for one fundamental-aligned allocation.
///
/// Uses `align_of::<u128>()` (`max_align_t`) via `RegionAllocator::fresh_partition_capacity`.
///
/// # Errors
/// Propagates layout or arithmetic overflow errors.
pub fn word_allocation_overhead() -> Result<MemBytes, MemoryError> {
    let align = core::mem::align_of::<u128>().max(core::mem::align_of::<usize>());
    let probe = Layout::from_size_align(1, align).map_err(|_| MemoryError::InvalidLayout)?;
    allocation_overhead(probe)
}

/// Checked alignment rounding helper (`align` must be a power of two).
#[must_use]
pub const fn align_up(bytes: usize, align: usize) -> Option<usize> {
    if !align.is_power_of_two() {
        return None;
    }
    let mask = align - 1;
    match bytes.checked_add(mask) {
        Some(v) => Some(v & !mask),
        None => None,
    }
}

/// Regional single-owner node stored directly inside a consumer-assigned Rust partition.
///
/// `#[repr(C)]` places `value` at offset 0 so `*const T` borrows work safely when needed.
#[repr(C)]
struct RegionalNode<T> {
    value: T,
    allocator: RegionAllocator<'static>,
}

/// Exact layout of a regional FFI handle allocation for demand planning.
#[must_use]
pub const fn regional_node_layout<T>() -> Layout {
    Layout::new::<RegionalNode<T>>()
}

/// Construct a shared `effect::memory::RegionalOwner<T, RegionAllocator<'static>>` inside
/// a consumer-assigned Rust partition (zero global-heap `Arc`).
///
/// # Errors
/// Propagates `MemoryError` if the partition cannot admit the owner header + payload.
pub fn regional_owner_in<T>(
    value: T,
    allocator: RegionAllocator<'static>,
) -> Result<RegionalOwner<T, RegionAllocator<'static>>, MemoryError> {
    RegionalOwner::try_new_in(value, allocator)
}

/// Allocate `value` directly inside `allocator`'s disjoint partition and return an opaque handle.
///
/// # Errors
/// Returns `MemoryError::Exhausted` if the target partition cannot fit `RegionalNode<T>`.
pub fn regional_into_raw<T>(
    value: T,
    allocator: RegionAllocator<'static>,
    region: RegionId,
) -> Result<*mut c_void, MemoryError> {
    let layout = regional_node_layout::<T>();
    let block = allocator
        .allocate(layout)
        .map_err(|_| MemoryError::Exhausted {
            region,
            requested: MemBytes::new(layout.size()),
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

/// Borrow `T` mutably from a unique live regional raw pointer.
///
/// # Safety
/// `raw` must have been produced by `regional_into_raw::<T>`, not aliased, and not yet freed.
#[must_use]
pub unsafe fn regional_as_mut<'a, T>(raw: *mut c_void) -> Option<&'a mut T> {
    let mut ptr = NonNull::new(raw.cast::<RegionalNode<T>>())?;
    // SAFETY: caller guarantees unique mutable access to initialized `RegionalNode<T>`.
    Some(unsafe { &mut ptr.as_mut().value })
}

/// Consume a regional raw pointer, freeing its partition slot and returning `T`.
///
/// Drops `node.allocator` immediately after deallocation so `allocator` never outlives
/// `node.value` (critical when `T` itself owns the backing `Memory<'static>`).
///
/// # Safety
/// `raw` must have been produced by `regional_into_raw::<T>`, never aliased, and freed once.
#[must_use]
pub unsafe fn regional_from_raw<T>(raw: *mut c_void) -> Option<T> {
    let ptr = NonNull::new(raw.cast::<RegionalNode<T>>())?;
    // SAFETY: caller transfers sole ownership of the initialized `RegionalNode<T>`.
    let node = unsafe { ptr.as_ptr().read() };
    let layout = regional_node_layout::<T>();
    // SAFETY: `ptr` was allocated from `node.allocator` with `layout`.
    unsafe {
        node.allocator.deallocate(ptr.cast::<u8>(), layout);
    }
    drop(node.allocator);
    Some(node.value)
}

/// Zero-copy `bytes::Bytes` owner backed by a consumer Mojo `RegionAllocation`.
pub struct MojoBytesOwner {
    data: *const u8,
    len: usize,
    owner_ctx: *mut c_void,
    release_fn: crate::abi::MojoDropCtxFn,
}

// SAFETY: Mojo region allocations handed to Rust are immutable until `release_fn` runs.
unsafe impl Send for MojoBytesOwner {}
unsafe impl Sync for MojoBytesOwner {}

impl AsRef<[u8]> for MojoBytesOwner {
    fn as_ref(&self) -> &[u8] {
        if self.len == 0 {
            return &[];
        }
        // SAFETY: `mojo_owned_to_bytes` verified `data` is non-null when `len > 0`.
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

/// Convert Mojo-owned zero-copy bytes into `bytes::Bytes` with guaranteed slot reclamation.
///
/// # Errors
/// Returns `BridgeStatus::Invalid` if `len > 0` with a null `data` pointer (releasing `owner_ctx`).
pub fn mojo_owned_to_bytes(raw: MojoOwnedBytes) -> Result<Bytes, BridgeStatus> {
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
        return Err(BridgeStatus::Invalid);
    }
    Ok(Bytes::from_owner(owner))
}

/// Convert a static/const byte slice from Mojo into `Bytes::from_static` (zero copy).
///
/// # Errors
/// Returns `BridgeStatus::Invalid` if `len > 0` with a null pointer.
///
/// # Safety
/// Caller guarantees `slice` points to `'static` immutable memory.
pub const unsafe fn mojo_static_to_bytes(slice: MojoSlice) -> Result<Bytes, BridgeStatus> {
    if slice.len == 0 {
        return Ok(Bytes::new());
    }
    if slice.data.is_null() {
        return Err(BridgeStatus::Invalid);
    }
    // SAFETY: caller guarantees `'static` immutable backing for `slice.len` bytes.
    let bytes: &'static [u8] = unsafe { core::slice::from_raw_parts(slice.data, slice.len) };
    Ok(Bytes::from_static(bytes))
}
