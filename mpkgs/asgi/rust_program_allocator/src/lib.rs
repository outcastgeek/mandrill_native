//! Optional standalone executable-root `#[global_allocator]` shim for Mojo ASGI consumers.
//!
//! NEVER linked by `mpkgs/asgi` library artifacts (`libasgi_server.a` or `asgi.mojoc`).
//! Only a final consumer executable that explicitly chooses to route Rust's residual
//! global heap allocations into its dedicated `host.process` region links this archive.

use effect::memory::{
    Bytes, MemoryError, MemoryPlan, MemoryPolicy, Partition, ProgramAllocator,
    ProgramAllocatorUsage, RegionId, StaticBootstrap,
};
use native_interop::catch_ffi;
use std::alloc::{AllocError, Allocator, Layout};
use std::ffi::c_void;
use std::ptr::NonNull;

const PROCESS_REGION: RegionId = RegionId::named("asgi.host.process");
const BOOTSTRAP_BYTES: usize = 256 * 1024;

static BOOTSTRAP: StaticBootstrap<BOOTSTRAP_BYTES> = StaticBootstrap::new();

#[global_allocator]
static GLOBAL: ProgramAllocator = ProgramAllocator::with_bootstrap(&BOOTSTRAP);

/// Callback vtable matching `AsgiAllocatorVTable` in `include/asgi_bridge.h`.
#[repr(C)]
pub struct ProgramRegionVTable {
    pub ctx: *mut c_void,
    pub allocate: unsafe extern "C" fn(*mut c_void, usize, usize, *mut i32) -> *mut u8,
    pub deallocate: unsafe extern "C" fn(*mut c_void, *mut u8, usize, usize),
    pub drop_ctx: unsafe extern "C" fn(*mut c_void),
}

struct ConsumerRegionAllocator {
    vtable: ProgramRegionVTable,
}

// SAFETY: Mojo's `RegionAllocator` synchronizes metadata under `BlockingSpinLock`.
#[allow(clippy::non_send_fields_in_send_ty)]
unsafe impl Send for ConsumerRegionAllocator {}
unsafe impl Sync for ConsumerRegionAllocator {}

unsafe impl Allocator for ConsumerRegionAllocator {
    fn allocate(&self, layout: Layout) -> Result<NonNull<[u8]>, AllocError> {
        if layout.size() == 0 {
            let align = core::num::NonZeroUsize::new(layout.align()).ok_or(AllocError)?;
            return Ok(NonNull::slice_from_raw_parts(
                NonNull::without_provenance(align),
                0,
            ));
        }
        let mut err: i32 = 0;
        let ptr = unsafe {
            (self.vtable.allocate)(self.vtable.ctx, layout.size(), layout.align(), &raw mut err)
        };
        let non_null = NonNull::new(ptr).ok_or(AllocError)?;
        Ok(NonNull::slice_from_raw_parts(non_null, layout.size()))
    }

    unsafe fn deallocate(&self, ptr: NonNull<u8>, layout: Layout) {
        if layout.size() == 0 {
            return;
        }
        unsafe {
            (self.vtable.deallocate)(self.vtable.ctx, ptr.as_ptr(), layout.size(), layout.align());
        }
    }
}

impl Drop for ConsumerRegionAllocator {
    fn drop(&mut self) {
        unsafe { (self.vtable.drop_ctx)(self.vtable.ctx) };
    }
}

/// C-ABI usage snapshot for the optional executable-root `ProgramAllocator`.
#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct AsgiProgramAllocatorUsage {
    pub allocation_calls: usize,
    pub refused_calls: usize,
    pub deallocation_calls: usize,
    pub live_payload_bytes: usize,
    pub high_water_payload_bytes: usize,
    pub bootstrap_reserved_bytes: usize,
    pub process_reserved_bytes: usize,
}

/// Activate the executable-root `ProgramAllocator` inside a consumer-funded Mojo `R` segment.
///
/// Returns `0` on success, or a non-zero error code on refusal / double-activation.
///
/// # Safety
/// `vtable` must be a valid non-null pointer to an initialized `ProgramRegionVTable`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_activate_rust_global_allocator(
    vtable: *const ProgramRegionVTable,
    total_bytes: usize,
    alignment: usize,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: caller guarantees `vtable` is readable if non-null.
        let Some(vtable_ref) = (unsafe { vtable.as_ref() }) else {
            return Ok(2);
        };
        if total_bytes == 0 || !alignment.is_power_of_two() {
            return Ok(2);
        }
        let allocator = ConsumerRegionAllocator {
            vtable: ProgramRegionVTable {
                ctx: vtable_ref.ctx,
                allocate: vtable_ref.allocate,
                deallocate: vtable_ref.deallocate,
                drop_ctx: vtable_ref.drop_ctx,
            },
        };
        let partitions = [Partition {
            id: PROCESS_REGION,
            capacity: Bytes::new(total_bytes),
        }];
        let prepared = MemoryPlan::new(Bytes::new(total_bytes), &partitions)
            .and_then(|plan| {
                plan.policy(MemoryPolicy::BoundedAllocation)
                    .alignment(alignment)
            })
            .and_then(|plan| plan.metadata(PROCESS_REGION))
            .and_then(|plan| plan.prepare_in(allocator));
        let memory = match prepared {
            Ok(prepared) => prepared.seal(),
            Err(MemoryError::BudgetExceeded { .. }) => return Ok(5),
            Err(_) => return Ok(3),
        };
        match GLOBAL.activate(&memory, PROCESS_REGION) {
            Ok(()) => Ok(0),
            Err(_) => Ok(2),
        }
    })
    .unwrap_or(12)
}

/// Snapshot global allocator counters for unified memory reporting.
///
/// # Safety
/// `out_usage` must be a valid writable pointer to `AsgiProgramAllocatorUsage`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn asgi_rust_global_allocator_usage(
    out_usage: *mut AsgiProgramAllocatorUsage,
) -> i32 {
    catch_ffi(|| {
        // SAFETY: caller guarantees `out_usage` is writable if non-null.
        let Some(out) = (unsafe { out_usage.as_mut() }) else {
            return Ok(2);
        };
        let usage: ProgramAllocatorUsage = GLOBAL.usage();
        *out = AsgiProgramAllocatorUsage {
            allocation_calls: usage.allocation_calls,
            refused_calls: usage.refused_calls,
            deallocation_calls: usage.deallocation_calls,
            live_payload_bytes: usage.live_payload.get(),
            high_water_payload_bytes: usage.high_water_payload.get(),
            bootstrap_reserved_bytes: usage.bootstrap_reserved.get(),
            process_reserved_bytes: usage.process_reserved.get(),
        };
        Ok(0)
    })
    .unwrap_or(12)
}
